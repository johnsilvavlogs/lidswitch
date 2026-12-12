import Foundation

struct SessionAutoStopClock: Sendable {
    let now: @Sendable () -> ContinuousClock.Instant
    let sleepUntil: @Sendable (ContinuousClock.Instant) async throws -> Void

    static let continuous = Self(
        now: { ContinuousClock().now },
        sleepUntil: { try await ContinuousClock().sleep(until: $0, tolerance: .zero) }
    )
}

/// One editable deadline for a user's request. BEGIN and the serial heartbeat
/// must see expiry even if the main run loop is blocked. The alarm only ever
/// captures the current generation's window or coordinator, never a later one.
final class SessionAutoStop: @unchecked Sendable {
    struct Alarm: Sendable {
        let id = UUID()
        let deadline: ContinuousClock.Instant
    }

    private let lock = NSLock()
    private let clock: SessionAutoStopClock
    private var alarm: Alarm?
    private var stop: (@Sendable () -> Void)?

    init(clock: SessionAutoStopClock) { self.clock = clock }

    private var elapsed: Bool {
        guard let alarm else { return false }
        return clock.now() >= alarm.deadline
    }

    var isDue: Bool { lock.withLock { elapsed } }

    /// A late edit must not convert an expired request to an unlimited one.
    func replace(with next: Alarm?) -> Bool {
        lock.withLock {
            guard !elapsed else { return false }
            alarm = next
            return true
        }
    }

    func disarm() {
        lock.withLock { alarm = nil }
    }

    /// Never take the heartbeat or pipe lock while holding the deadline lock.
    func bind(_ action: @escaping @Sendable () -> Void) {
        let due = lock.withLock {
            stop = action
            return elapsed
        }
        if due { action() }
    }

    /// Exactly one sleep per edit. Both the detached alarm and the foreground
    /// check the deadline. A canceled alarm may already have been delivered.
    func wait(for ticket: Alarm) async -> Bool {
        do {
            try await clock.sleepUntil(ticket.deadline)
        } catch {
            return false
        }
        let result: (Bool, (@Sendable () -> Void)?) = lock.withLock {
            guard !Task.isCancelled, alarm?.id == ticket.id, elapsed else { return (false, nil) }
            return (true, stop)
        }
        result.1?()
        return result.0
    }
}
