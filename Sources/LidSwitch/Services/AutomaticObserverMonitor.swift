import Darwin
import Foundation
import LidSwitchCore

/// The GUI revokes the ticket synchronously, including while the serialized
/// worker is waiting for an unregister call to return.
final class ObserverRepairTicket: @unchecked Sendable {
    private let lock = NSLock()
    private enum State { case active, cancelled, cancelledAfterRemoval }
    private var state = State.active
    private var didRemove = false
    var removed: Bool { lock.withLock { didRemove } }
    var isValid: Bool { lock.withLock { state == .active } }
    var cancelledAfterRemoval: Bool { lock.withLock { state == .cancelledAfterRemoval } }
    func cancel() {
        lock.withLock { if state == .active { state = .cancelled } }
    }

    func mayReplaceRemovedItem() -> Bool {
        lock.withLock {
            didRemove = true
            guard state == .active else { state = .cancelledAfterRemoval; return false }
            return true
        }
    }
}

/// Observe the login item by kernel process identity. The check runs during
/// setup and after an exit only. A healthy session has no polling timer.
@MainActor
final class AutomaticObserverMonitor {
    enum Result { case checking, running, missing, indeterminate }

    private var check: Task<Void, Never>?
    private var source: DispatchSourceProcess?
    private var generation = 0

    func cancel() {
        generation &+= 1
        check?.cancel()
        check = nil
        source?.cancel()
        source = nil
    }

    func start(_ observer: AutomaticResumeService.Observer, for policy: SessionPowerPolicy,
               clock: SessionAutoStopClock, report: @escaping @MainActor (Result) -> Void) {
        cancel()
        let revision = generation
        report(.checking)
        let now = clock.now()
        // Allow normal startup first, then the job's 15-second launchd
        // throttle plus scheduling slack before reporting a missing process.
        let deadlines = [Duration.zero, .milliseconds(350), .seconds(2), .seconds(16)]
            .filter { $0 < observer.grace } + [observer.grace]
        check = Task { [weak self] in
            var failure = Result.missing
            for delay in deadlines {
                do {
                    if delay > .zero { try await clock.sleepUntil(now.advanced(by: delay)) }
                    try Task.checkCancellation()
                    let pid = try await Task.detached { try observer.readPID(policy) }.value
                    guard let self, self.generation == revision else { return }
                    failure = .missing
                    guard let pid, pid > 1 else { continue }
                    let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
                    source.setEventHandler { [weak self] in
                        MainActor.assumeIsolated {
                            guard let self, self.generation == revision else { return }
                            self.start(observer, for: policy, clock: clock, report: report)
                        }
                    }
                    self.source = source
                    source.activate()
                    // Close the race between reading the lock and subscribing.
                    let current = try await Task.detached { try observer.readPID(policy) }.value
                    guard self.generation == revision else { return }
                    guard current == pid else {
                        source.cancel()
                        self.source = nil
                        continue
                    }
                    self.check = nil
                    report(.running)
                    return
                } catch {
                    guard let self, self.generation == revision, !Task.isCancelled else { return }
                    // An exit can race the executable lookup. Allow launchd
                    // the full grace period to replace the process.
                    self.source?.cancel()
                    self.source = nil
                    failure = .indeterminate
                }
            }
            guard let self, self.generation == revision else { return }
            self.check = nil
            report(failure)
        }
    }
}
