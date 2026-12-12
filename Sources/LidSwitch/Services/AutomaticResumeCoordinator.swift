import Foundation
import LidSwitchCore

/// Serializes the two pieces of opt-in state. Every operation has a ticket:
/// a late read or registration can never undo Off or launch a second BEGIN.
/// Neither disk I/O nor ServiceManagement runs on the main actor.
@MainActor
final class AutomaticResumeCoordinator {
    typealias State = AutomaticResumeService.State
    let service: AutomaticResumeService
    weak var controller: PowerController?
    private(set) var phase: AutomaticResumePhase = .loading {
        didSet {
            guard phase != oldValue else { return }
            controller?.publishAutomaticPhase(phase)
            if phase == .enabled { checkObserver() }
            else { stopCheckingObserver(cancelRepair: phase != .verifying) }
        }
    }
    private(set) var record: AutomaticResumeRecord?
    private var nextPolicy: SessionPowerPolicy?
    private var observedExclusion: UUID?
    private var revision = 0
    private var pending: Task<Void, Never>?
    private var retry: Task<Void, Never>?
    private var retryIndex = 0
    private let clock: SessionAutoStopClock
    private var terminating = false
    private let monitor = AutomaticObserverMonitor()
    private var repair: ObserverRepairTicket?
    private var interruptedRepair: ObserverRepairTicket?
    // Only the user's current enrollment or explicit source change may
    // finish replacing an obsolete job. Reading settings, logging in and
    // losing a healthy observer cannot grant a new registration.
    private var enrolling: SessionPowerPolicy?

    init(service: AutomaticResumeService, clock: SessionAutoStopClock) {
        self.service = service
        self.clock = clock
    }

    var needsDisarm: Bool {
        phase != .off && phase != .unavailable && !isStopped
    }

    private var isStopped: Bool {
        if case .stopped = phase { return true }
        return false
    }

    func load() {
        guard phase == .loading, pending == nil else { return }
        submit({ $0.inspect() }) { coordinator, state in
            coordinator.adopt(state)
        }
    }

    /// Re-read a system-level revocation when the user returns to the panel
    /// or the Mac wakes. Healthy renewals never fetch login-item status.
    func recheck() {
        guard pending == nil, !terminating,
              phase == .approval || phase == .enabled || phase == .incomplete else { return }
        submit({ $0.inspect() }) { coordinator, observed in
            if let record = coordinator.record, observed == .armed(record) { return }
            coordinator.adopt(observed)
        }
    }

    private func adopt(_ state: State) {
        cancelRetry()
        if state.armed == nil { enrolling = nil }
        if record != nil && state.armed == nil { controller?.withdrawAutomaticIntent() }
        record = nil
        nextPolicy = nil
        interruptedRepair = nil
        observedExclusion = nil
        switch state {
        case .unavailable: phase = .unavailable
        case .off: phase = .off
        case .incomplete: phase = .incomplete
        case .awaitingApproval: phase = .approval
        case let .armed(approved):
            record = approved
            phase = .verifying
            controller?.automaticSettingsReady()
        }
    }

    func enable(_ requested: AutomaticResumeRecord) {
        guard !terminating, phase == .off || isStopped else { return }
        phase = .enabling
        submit({ $0.enable(requested) }) { coordinator, observed in
            if observed == .armed(requested) {
                coordinator.enrolling = requested.policy
                coordinator.record = requested
                coordinator.phase = .verifying
                coordinator.controller?.automaticSettingsReady()
            } else {
                coordinator.adopt(observed.armed == nil ? observed : .incomplete)
            }
        }
    }

    /// Re-scope only after a deliberate source edit, a verified end and a
    /// durable save of the new preferences. No observation can broaden scope.
    func changingPolicy(to policy: SessionPowerPolicy?) {
        guard record != nil else { return }
        guard let policy else { disable(); return }
        enrolling = nil
        interruptedRepair = repair
        repair?.cancel()
        repair = nil
        nextPolicy = policy
        cancelRetry()
        phase = .verifying
    }

    func reconcile(_ snapshot: PowerSnapshot) -> AutomaticResumeDecision? {
        guard let record, !terminating else { return nil }
        if let nextPolicy {
            guard snapshot.preferences.sessionPowerPolicy == nextPolicy,
                  snapshot.helperStatus?.reason.hasPrefix("preserved-") != true,
                  snapshot.canStartSessionOnKnownSource,
                  let next = Self.detachedRecord(for: snapshot, policy: nextPolicy) else {
                stopForChangedSettings()
                return .stop
            }
            self.nextPolicy = nil
            let interrupted = interruptedRepair
            interruptedRepair = nil
            phase = .enabling
            submit({ $0.enable(next, replacing: record, interruptedRepair: interrupted) }) { coordinator, result in
                if result == .armed(next) {
                    coordinator.enrolling = next.policy
                    coordinator.adopt(result)
                }
                else { coordinator.adopt(result.armed == nil ? result : .incomplete) }
            }
            return .wait
        }
        guard phase == .verifying || phase == .enabled else { return .wait }
        // Only the live owner can recognize a safety RESTORE caused by a
        // power notification. An arbitrary peer-restore also occurs on a
        // cancelled start and cannot by itself be permission to reopen.
        if let session = observedExclusion, session == record.sessionID,
           snapshot.helperStatus?.sessionID == session, snapshot.helperStatus?.reason == "peer-restore",
           let next = record.allowingOrderlyEnd(of: session) {
            switch AutomaticResumeDecision.evaluate(next, snapshot: snapshot) {
            case .wait: waitForProof(); return .wait
            case .stop: stopForChangedSettings(); return .stop
            case .start, .pause:
                observedExclusion = nil
                phase = .enabling
                submit({ $0.advance(from: record, to: next) }) { coordinator, result in
                    coordinator.adopt(result == .armed(next) || result.armed == nil ? result : .incomplete)
                }
                return .wait
            }
        }
        let decision = AutomaticResumeDecision.evaluate(record, snapshot: snapshot)
        switch decision {
        case .wait: waitForProof()
        case .stop:
            if snapshot.helperStatus?.reason == "user-end" || snapshot.helperStatus?.reason == "peer-restore",
               snapshot.helperStatus?.sessionID != record.orderlyEndID {
                disable()
            } else {
                stopForChangedSettings()
            }
        case .pause:
            observedExclusion = nil
            cancelRetry()
            phase = .enabled
        case .start:
            observedExclusion = nil
            retry?.cancel()
            retry = nil
            phase = .verifying
        }
        return decision
    }

    static func detachedRecord(for snapshot: PowerSnapshot, policy: SessionPowerPolicy) -> AutomaticResumeRecord? {
        guard snapshot.canStartSessionOnKnownSource, let boot = BootIdentity.current() else { return nil }
        let last = snapshot.helperStatus
        return AutomaticResumeRecord(policy: policy, bootID: last?.bootID ?? boot, sessionID: last?.sessionID,
                                     ac: policy.pluggedIn ? snapshot.acIdleSleepMinutes : nil,
                                     battery: policy.onBattery ? snapshot.batteryIdleSleepMinutes : nil,
                                     orderlyEndID: last?.reason == "user-end" || last?.reason == "peer-restore"
                                        ? last?.sessionID : nil)
    }

    /// Commit the exact pending UUID before the first possible BEGIN. The
    /// serialized queue also orders Off after any already-running disk write.
    func reserve(_ candidate: UUID, replacing previous: AutomaticResumeRecord,
                 after status: HelperStatusRecord?) async -> Bool {
        guard !terminating, record == previous, phase == .verifying,
              let next = previous.reserving(candidate, after: status) else { return false }
        let work = submit({ $0.advance(from: previous, to: next) }) { coordinator, result in
            guard result == .armed(next) else {
                coordinator.adopt(result.armed == nil ? result : .incomplete)
                return
            }
            coordinator.record = next
        }
        await work.value
        return !terminating && phase == .verifying && record == next
    }

    func confirmed(_ current: AutomaticResumeRecord) {
        guard let previous = record, current.policy == previous.policy,
              nextPolicy == nil, !terminating else { return }
        guard current == previous || (current.sessionID != nil && previous.pendingID == current.sessionID
                && previous.ac == current.ac && previous.battery == current.battery) else {
            stopForChangedSettings()
            return
        }
        cancelRetry()
        phase = .enabled
        guard current != previous else { return }
        record = current
        submit({ $0.advance(from: previous, to: current) }) { coordinator, result in
            guard result == .armed(current) else {
                coordinator.adopt(result.armed == nil ? result : .incomplete)
                return
            }
        }
    }

    func interrupted(session: UUID, reason: String, wasVerified: Bool) {
        guard !terminating, let record else { return }
        guard wasVerified, record.sessionID == session,
              AutomaticResumeDecision.eligibleInterruption(reason) else {
            stopForChangedSettings()
            return
        }
        observedExclusion = (reason == "power-disconnected" || reason == "power-source-excluded")
            ? session : nil
        cancelRetry()
        phase = .verifying
    }

    func stopForChangedSettings() {
        guard record != nil || phase == .enabling else { return }
        disable(message: "Sleep settings changed. Automatic resume is off.")
    }

    func stopAfterFailedStart() {
        guard record != nil else { return }
        disable(message: "Automatic resume stopped after a failed start.")
    }

    /// A missing reading, an uncertain reply to a read or an old owner still
    /// restoring permits a read only. No repeated BEGIN, RESTORE or prompt.
    func waitForProof() {
        guard record != nil, !terminating else { return }
        phase = .verifying
        guard retry == nil else { return }
        let delays = [1, 2, 4, 8, 15, 30, 60]
        let delay = delays[min(retryIndex, delays.count - 1)]
        retryIndex = min(retryIndex + 1, delays.count - 1)
        let deadline = clock.now().advanced(by: .seconds(delay))
        retry = Task { [weak self, clock] in
            do { try await clock.sleepUntil(deadline) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.retry = nil
            guard self.phase == .verifying, !self.terminating else { return }
            self.controller?.automaticSettingsReady()
        }
    }

    private func cancelRetry() {
        retry?.cancel()
        retry = nil
        retryIndex = 0
    }

    @discardableResult
    func disable(message: String? = nil) -> Task<Void, Never>? {
        guard needsDisarm else { return nil }
        if phase == .disabling { return pending }
        cancelRetry()
        if record != nil { controller?.withdrawAutomaticIntent() }
        observedExclusion = nil
        nextPolicy = nil
        interruptedRepair = nil
        enrolling = nil
        record = nil
        let wasLoading = phase == .loading
        phase = .disabling
        return submit({ service in
            if wasLoading, service.inspect() == .off { return State.off }
            return service.disable()
        }) { coordinator, result in
            if result == .off {
                coordinator.phase = message.map(AutomaticResumePhase.stopped) ?? .off
            } else {
                coordinator.phase = .incomplete
            }
        }
    }

    func beginTermination(preserve: Bool, ending session: UUID?) -> Task<Void, Never>? {
        terminating = true
        stopCheckingObserver(cancelRepair: !preserve)
        cancelRetry()
        guard preserve else { return disable() }
        guard let session, let previous = record,
              let next = previous.allowingOrderlyEnd(of: session) else { return pending }
        return submit({ $0.advance(from: previous, to: next) }) { coordinator, result in
            if result == .armed(next) { coordinator.record = next }
            else { coordinator.adopt(result.armed == nil ? result : .incomplete) }
        }
    }

    func terminationCancelled() {
        terminating = false
        checkObserver()
    }

    private func stopCheckingObserver(cancelRepair: Bool) {
        // An ordinary interruption or logout preserves intent. Let an
        // approved refresh finish before the next serialized record write.
        if cancelRepair {
            repair?.cancel()
            repair = nil
        }
        monitor.cancel()
        if controller?.checkingAutomaticObserver == true { controller?.checkingAutomaticObserver = false }
    }

    private func checkObserver() {
        guard !terminating, phase == .enabled, let policy = record?.policy, let observer = service.observer else { return }
        monitor.start(observer, for: policy, clock: clock) { [weak self] result in
            guard let self, !self.terminating, self.phase == .enabled, self.record?.policy == policy else { return }
            switch result {
            case .checking: self.controller?.checkingAutomaticObserver = true
            case .running:
                self.enrolling = nil
                self.controller?.checkingAutomaticObserver = false
            case .missing, .indeterminate:
                self.resolveMissingObserver(canRefresh: result == .missing)
            }
        }
    }

    private func resolveMissingObserver(canRefresh: Bool) {
        guard !terminating, phase == .enabled, let current = record else { return }
        // A late health read must never supersede a record commit, a user
        // action or a recheck of the user's Login Items settings.
        if let pending {
            Task { [weak self] in
                await pending.value
                guard let self, self.record == current, self.repair == nil else { return }
                self.checkObserver()
            }
            return
        }
        let shouldRefresh = canRefresh && enrolling == current.policy
        enrolling = nil
        let ticket = ObserverRepairTicket()
        repair = ticket
        submit({ service in
            if shouldRefresh { return (service.refreshObserver(for: current, ticket: ticket), true) }
            let state = service.inspect()
            // The OS could have launched a replacement since our last read.
            let appeared = state == .armed(current) && (try? service.observer?.readPID(current.policy)) != nil
            return (state, appeared)
        }) { coordinator, result in
            let (observed, recheck) = result
            guard coordinator.repair === ticket, ticket.isValid else { return }
            coordinator.repair = nil
            guard !coordinator.terminating, coordinator.phase == .enabled,
                  coordinator.record == current else { return }
            guard observed == .armed(current) else {
                coordinator.adopt(observed.armed == nil ? observed : .incomplete)
                if observed == .off && ticket.removed {
                    coordinator.phase = .stopped("Login item didn’t start. Automatic resume is off.")
                }
                return
            }
            if recheck { coordinator.checkObserver() }
            else { coordinator.disable(message: "Login item didn’t start. Automatic resume is off.") }
        }
    }

    @discardableResult
    private func submit<Reply: Sendable>(_ work: @escaping @Sendable (AutomaticResumeService) -> Reply,
                        finish: @escaping @MainActor (AutomaticResumeCoordinator, Reply) -> Void) -> Task<Void, Never> {
        revision &+= 1
        let ticket = revision
        let previous = pending
        let task = Task { [weak self, service] in
            await previous?.value
            let result = await Task.detached(priority: .userInitiated) { work(service) }.value
            guard let self, self.revision == ticket else { return }
            self.pending = nil
            finish(self, result)
        }
        pending = task
        return task
    }
}
