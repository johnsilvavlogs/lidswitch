import Darwin
import Foundation
import LidSwitchCore

struct SessionHeartbeatObservation: Sendable {
    enum Power: Equatable, Sendable { case ac, battery, disconnected, unknown }
    enum Authority: Equatable, Sendable { case verified, indeterminate, terminal(String) }

    let power: Power
    let authority: Authority
    let helperStatus: HelperStatusRecord?

    // Compatibility initializer for isolated existing fixtures. Production
    // supplies the explicit authority state and never turns a transport miss
    // into terminal truth.
    init(power: Power, leaseIsValid: Bool, helperStatus: HelperStatusRecord?) {
        self.power = power
        authority = leaseIsValid ? .verified : .indeterminate
        self.helperStatus = helperStatus
    }

    init(power: Power, authority: Authority, helperStatus: HelperStatusRecord?) {
        self.power = power
        self.authority = authority
        self.helperStatus = helperStatus
    }
}

/// A heartbeat only records a renewal after the helper has durably extended
/// the lease. RECONNECT is transport recovery, not authority advancement.
enum SessionHeartbeatAdvance: Equatable, Sendable {
    case renewed(expiryMonotonic: TimeInterval)
    case reconnected(originalExpiryMonotonic: TimeInterval)
    /// RECONNECT authenticated the generation but did not bind its new
    /// transport, so the next logical renewal must reconnect before RENEW.
    case reconnectedButUnbound(reason: String)
    /// Authenticated helper acceptance without a durable lease extension.
    case indeterminateNoAdvance(reason: String)
}

/// Normal heartbeat recovery may use the one client-owned reconnect allowance.
/// The immediate post-reconnect renewal is direct-only so it cannot rebind
/// transport a second time for the same logical heartbeat recovery.
enum SessionHeartbeatRenewalMode: Equatable, Sendable {
    case rebindAfterRestart
    case recoverTransportOnce
    case directOnly
}

final class SessionHeartbeatCoordinator: @unchecked Sendable {
    private enum Phase { case starting(deadlineMonotonic: TimeInterval), active, terminal }
    private enum ObservationSchedule: Equatable {
        case polling
        case deadline(TimeInterval)
    }

    private struct StatusFileRevision: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int

        init(_ status: stat) {
            device = status.st_dev
            inode = status.st_ino
            size = status.st_size
            modifiedSeconds = status.st_mtimespec.tv_sec
            modifiedNanoseconds = status.st_mtimespec.tv_nsec
            changedSeconds = status.st_ctimespec.tv_sec
            changedNanoseconds = status.st_ctimespec.tv_nsec
        }

        func namesSameFile(as other: Self) -> Bool {
            device == other.device && inode == other.inode
        }
    }

    private struct StatusWatch {
        let generation: UInt64
        let file: StatusFileRevision
        let source: DispatchSourceFileSystemObject
        var registered = false
    }

    /// Captures the exact in-memory generation and hard deadline selected by a
    /// tick. The write-boundary observation must still match it before RENEW.
    private struct RenewalWritePermit: Sendable {
        let sessionID: UUID
        let generationVersion: UInt64
        let leaseExpiresMonotonic: TimeInterval
        let attempt: UInt64
        let restartHint: HelperStatusRecord?
    }

    private let queue: DispatchQueue
    private let queueIdentity = DispatchSpecificKey<UInt8>()
    private let observationInterval: TimeInterval
    private let renewalInterval: TimeInterval
    private let acknowledgementTimeout: TimeInterval
    private let powerPolicy: SessionPowerPolicy
    private let eventDrivenStatusPath: String?
    private let eventDrivenStatusDirectory: String?
    private let eventDrivenStatusOwner: uid_t
    private let now: @Sendable () -> Date
    private let monotonicNow: @Sendable () -> TimeInterval
    private let observe: @Sendable (UUID) -> SessionHeartbeatObservation
    private let renew: @Sendable (UUID, SessionHeartbeatRenewalMode, @escaping @Sendable () -> Bool) throws -> SessionHeartbeatAdvance
    private let revoke: @Sendable () -> Void
    private let endRemote: @Sendable (UUID, String) -> Void
    private let diagnostics: SessionDiagnosticStore
    private let onProjectionUnavailable: @Sendable (UUID) -> Void
    private let onAcknowledged: @Sendable (UUID) -> Void
    private let onEnded: @Sendable (UUID, String) -> Void
    // The serial queue can be inside a bounded helper exchange. Cancellation
    // must invalidate its write permits without waiting for that exchange.
    private let authorityLock = NSLock()
    private var renewalAuthorityInvalidated = true
    private var observationSignal: DispatchSourceUserDataAdd?

    private var timer: DispatchSourceTimer?
    private var observationSchedule: ObservationSchedule?
    private var eventDrivenObservation = false
    private var statusWatch: StatusWatch?
    private var statusWatchGeneration: UInt64 = 0
    private var lastObservedStatusFile: StatusFileRevision?
    private var hadStableProjection = false
    private var sessionID: UUID?
    private var timeLimit: SessionAutoStop?
    private var phase: Phase = .terminal
    private var nextRenewalMonotonic = TimeInterval.greatestFiniteMagnitude
    private var leaseExpiresMonotonic = TimeInterval.greatestFiniteMagnitude
    private var generationVersion: UInt64 = 0
    private var renewalAttempt: UInt64 = 0
    private var pendingRenewalAttempt: UInt64?
    private var renewalRetryPending = false
    private var awaitingOverrideCheck = false
    private var lastRestartHint: TimeInterval?
    private var lastRecoveryAcknowledgement: Date?
    private var projectionUnavailableIsRecorded = false
    private var firstProjectionExpectedBy: TimeInterval?

    init(
        observationInterval: TimeInterval = 1,
        renewalInterval: TimeInterval = 8,
        acknowledgementTimeout: TimeInterval = 20,
        powerPolicy: SessionPowerPolicy = .pluggedInOnly,
        eventDrivenStatusPath: String? = nil,
        eventDrivenStatusOwner: uid_t = 0,
        queueLabel: String = "com.johnsilva.lidswitch.session-heartbeat",
        now: @escaping @Sendable () -> Date = Date.init,
        monotonicNow: @escaping @Sendable () -> TimeInterval = MonotonicClock.seconds,
        observe: @escaping @Sendable (UUID) -> SessionHeartbeatObservation,
        renew: @escaping @Sendable (UUID, SessionHeartbeatRenewalMode, @escaping @Sendable () -> Bool) throws -> SessionHeartbeatAdvance,
        revoke: @escaping @Sendable () -> Void,
        endRemote: @escaping @Sendable (UUID, String) -> Void = { _, _ in },
        diagnostics: SessionDiagnosticStore = .shared,
        onProjectionUnavailable: @escaping @Sendable (UUID) -> Void = { _ in },
        onAcknowledged: @escaping @Sendable (UUID) -> Void,
        onEnded: @escaping @Sendable (UUID, String) -> Void
    ) {
        self.observationInterval = observationInterval
        self.renewalInterval = renewalInterval
        self.acknowledgementTimeout = acknowledgementTimeout
        self.powerPolicy = powerPolicy
        if let path = eventDrivenStatusPath, path.hasPrefix("/"), !path.contains("\0"),
           path != "/", URL(fileURLWithPath: path).standardizedFileURL.path == path {
            self.eventDrivenStatusPath = path
            eventDrivenStatusDirectory = URL(fileURLWithPath: path).deletingLastPathComponent().path
        } else {
            self.eventDrivenStatusPath = nil
            eventDrivenStatusDirectory = nil
        }
        self.eventDrivenStatusOwner = eventDrivenStatusOwner
        queue = DispatchQueue(label: queueLabel, qos: .userInitiated)
        self.now = now
        self.monotonicNow = monotonicNow
        self.observe = observe
        self.renew = renew
        self.revoke = revoke
        self.endRemote = endRemote
        self.diagnostics = diagnostics
        self.onProjectionUnavailable = onProjectionUnavailable
        self.onAcknowledged = onAcknowledged
        self.onEnded = onEnded
        queue.setSpecific(key: queueIdentity, value: 1)
    }

    /// Existing isolated fixtures do not model wire mode. Production uses the
    /// mode-aware initializer above; this adapter keeps their mock behavior
    /// stable while the coordinator still exercises its state transitions.
    convenience init(
        observationInterval: TimeInterval = 1,
        renewalInterval: TimeInterval = 8,
        acknowledgementTimeout: TimeInterval = 20,
        powerPolicy: SessionPowerPolicy = .pluggedInOnly,
        queueLabel: String = "com.johnsilva.lidswitch.session-heartbeat",
        now: @escaping @Sendable () -> Date = Date.init,
        monotonicNow: @escaping @Sendable () -> TimeInterval = MonotonicClock.seconds,
        observe: @escaping @Sendable (UUID) -> SessionHeartbeatObservation,
        renew: @escaping @Sendable (UUID, @escaping @Sendable () -> Bool) throws -> SessionHeartbeatAdvance,
        revoke: @escaping @Sendable () -> Void,
        endRemote: @escaping @Sendable (UUID, String) -> Void = { _, _ in },
        diagnostics: SessionDiagnosticStore = .shared,
        onAcknowledged: @escaping @Sendable (UUID) -> Void,
        onEnded: @escaping @Sendable (UUID, String) -> Void
    ) {
        self.init(
            observationInterval: observationInterval,
            renewalInterval: renewalInterval,
            acknowledgementTimeout: acknowledgementTimeout,
            powerPolicy: powerPolicy,
            queueLabel: queueLabel,
            now: now,
            monotonicNow: monotonicNow,
            observe: observe,
            renew: { sessionID, _, commitGuard in try renew(sessionID, commitGuard) },
            revoke: revoke,
            endRemote: endRemote,
            diagnostics: diagnostics,
            onAcknowledged: onAcknowledged,
            onEnded: onEnded
        )
    }

    /// Compatibility adapter for pre-v2 fixture callers. Production uses the
    /// typed initializer above; this adapter cannot manufacture reconnect
    /// truth and therefore maps fixture values only to real renewals.
    convenience init(
        observationInterval: TimeInterval = 1,
        renewalInterval: TimeInterval = 8,
        acknowledgementTimeout: TimeInterval = 20,
        powerPolicy: SessionPowerPolicy = .pluggedInOnly,
        queueLabel: String = "com.johnsilva.lidswitch.session-heartbeat",
        now: @escaping @Sendable () -> Date = Date.init,
        monotonicNow: @escaping @Sendable () -> TimeInterval = MonotonicClock.seconds,
        observe: @escaping @Sendable (UUID) -> SessionHeartbeatObservation,
        renew: @escaping @Sendable (UUID, @escaping @Sendable () -> Bool) throws -> TimeInterval,
        revoke: @escaping @Sendable () -> Void,
        endRemote: @escaping @Sendable (UUID, String) -> Void = { _, _ in },
        diagnostics: SessionDiagnosticStore = .shared,
        onAcknowledged: @escaping @Sendable (UUID) -> Void,
        onEnded: @escaping @Sendable (UUID, String) -> Void
    ) {
        self.init(observationInterval: observationInterval, renewalInterval: renewalInterval,
                  acknowledgementTimeout: acknowledgementTimeout, powerPolicy: powerPolicy, queueLabel: queueLabel,
                  now: now, monotonicNow: monotonicNow, observe: observe,
                  renew: { id, guardCommit in
                      .renewed(expiryMonotonic: try renew(id, guardCommit))
                  }, revoke: revoke, endRemote: endRemote, diagnostics: diagnostics,
                  onAcknowledged: onAcknowledged, onEnded: onEnded)
    }

    deinit { cancelObservationSources() }

    func start(
        sessionID: UUID,
        initialLeaseExpiresMonotonic: TimeInterval,
        initiallyAcknowledged: Bool = false,
        eventDrivenObservation: Bool = false,
        timeLimit: SessionAutoStop? = nil
    ) {
        queue.sync {
            cancelObservationSources()
            let startedMonotonic = monotonicNow()
            generationVersion &+= 1
            setRenewalAuthorityInvalidated(false)
            self.sessionID = sessionID
            self.timeLimit = timeLimit
            lastRecoveryAcknowledgement = nil
            projectionUnavailableIsRecorded = false
            hadStableProjection = false
            renewalRetryPending = false
            awaitingOverrideCheck = false
            lastRestartHint = nil
            self.eventDrivenObservation = eventDrivenObservation && eventDrivenStatusPath != nil
            // The authenticated reply can arrive before the asynchronous
            // public rename. Keep probing immediately, but give that first
            // publication the same diagnostic window as the polling path.
            firstProjectionExpectedBy = self.eventDrivenObservation && initiallyAcknowledged
                ? startedMonotonic + observationInterval : nil
            phase = initiallyAcknowledged ? .active : .starting(deadlineMonotonic: startedMonotonic + acknowledgementTimeout)
            nextRenewalMonotonic = startedMonotonic + renewalInterval
            leaseExpiresMonotonic = initialLeaseExpiresMonotonic
            diagnostics.record(event: "start", reason: "lease-issued", sessionID: sessionID)
            if initiallyAcknowledged { onAcknowledged(sessionID) }

            let generation = generationVersion
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.setEventHandler { [weak self] in
                guard let self, self.generationVersion == generation else { return }
                if case .deadline? = self.observationSchedule { self.observationSchedule = nil }
                self.evaluate()
            }
            self.timer = timer
            schedulePolling()
            timer.activate()

            if self.eventDrivenObservation {
                let signal = DispatchSource.makeUserDataAddSource(queue: queue)
                signal.setEventHandler { [weak self] in
                    guard let self, self.generationVersion == generation else { return }
                    self.evaluate()
                }
                signal.activate()
                authorityLock.withLock { observationSignal = signal }
                // The caller's queue never opens the status file or waits for a probe.
                requestObservation()
            }
        }
    }

    /// A native power-change or wake hint. Dispatch coalesces requests while
    /// an observation or a bounded helper exchange owns the heartbeat queue.
    func requestObservation() {
        authorityLock.withLock {
            guard !renewalAuthorityInvalidated else { return }
            observationSignal?.add(data: 1)
        }
    }

    @discardableResult
    func stop(reason: String) -> Bool {
        setRenewalAuthorityInvalidated(true)
        return queue.sync {
            guard let sessionID, !isTerminal else { return true }
            return finish(sessionID: sessionID, reason: reason, notify: false)
        }
    }

    /// Invalidates renewal authority before returning, then finishes the one
    /// terminal exchange and diagnostic barrier away from the caller's queue.
    func stopInBackground(reason: String) -> Task<Bool, Never> {
        setRenewalAuthorityInvalidated(true)
        let result = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))
        // Enqueue before returning so two caller-ordered Stops cannot race
        // their reasons merely because detached tasks start in another order.
        queue.async {
            let flushed: Bool
            if let sessionID = self.sessionID, !self.isTerminal {
                flushed = self.finish(sessionID: sessionID, reason: reason, notify: false)
            } else {
                flushed = true
            }
            result.continuation.yield(flushed)
            result.continuation.finish()
        }
        return Task.detached {
            for await flushed in result.stream { return flushed }
            return false
        }
    }

    private var renewalAuthorityIsValid: Bool {
        authorityLock.lock(); defer { authorityLock.unlock() }
        return !renewalAuthorityInvalidated
    }

    private func setRenewalAuthorityInvalidated(_ invalidated: Bool) {
        authorityLock.lock(); defer { authorityLock.unlock() }
        renewalAuthorityInvalidated = invalidated
    }

    func evaluateForTesting() {
        queue.sync { evaluate() }
    }

    #if DEBUG
    var observationDeadlineForTesting: TimeInterval? {
        queue.sync {
            if case let .deadline(deadline)? = observationSchedule { return deadline }
            return nil
        }
    }
    #endif

    private var isTerminal: Bool {
        if case .terminal = phase { return true }
        return false
    }

    private func evaluate() {
        guard let sessionID, !isTerminal, renewalAuthorityIsValid else { return }
        guard !finishIfTimerExpired(sessionID: sessionID) else { return }
        let fileBefore = eventDrivenObservation ? prepareStatusWatch() : nil
        let observation = observe(sessionID)
        guard renewalAuthorityIsValid else { return }
        if finishIfTerminalObservation(observation, sessionID: sessionID) {
            return
        }
        // A bounded observation can cross the renewal or expiry boundary.
        // Use its completion time so the next timer tick is not required.
        let checkedMonotonic = monotonicNow()
        let matchingStatus = matchingStatus(in: observation, sessionID: sessionID)

        let wallSample = matchingStatus?.state == "active" ? now() : nil
        let hasFreshActiveProjection = wallSample.map { matchingStatus?.isFresh(at: $0) == true } == true
        if eventDrivenObservation, !hasFreshActiveProjection, hadStableProjection {
            hadStableProjection = false
            onProjectionUnavailable(sessionID)
        }
        defer {
            if eventDrivenObservation, !isTerminal, renewalAuthorityIsValid {
                updateObservationSchedule(
                    fileBefore: fileBefore, observation: observation,
                    projection: hasFreshActiveProjection ? matchingStatus : nil,
                    monotonicSample: checkedMonotonic, wallSample: wallSample
                )
            }
        }
        if hasFreshActiveProjection {
            firstProjectionExpectedBy = nil
        } else if !projectionUnavailableIsRecorded,
                  firstProjectionExpectedBy.map({ checkedMonotonic >= $0 }) ?? true {
            // Projection loss is useful operator context, not renewal or
            // terminal authority. Record it once per in-memory generation so
            // it cannot turn a short-lived writer fault into diagnostic spam.
            diagnostics.record(event: "degraded", reason: "helper-projection-unavailable", sessionID: sessionID)
            projectionUnavailableIsRecorded = true
        }

        // Disconnect already took priority above. At hard expiry the helper
        // owns rollback, and the app must not send a late RESTORE.
        if finishIfHardExpiry(sessionID: sessionID, at: checkedMonotonic) {
            return
        }
        // Unknown app-side power withholds RENEW until a selected source is
        // observed or the helper-owned expiry is reached.
        guard allows(observation.power) else { return }
        if let matchingStatus,
           hasFreshActiveProjection,
           matchingStatus.reason == "override-recovered",
           lastRecoveryAcknowledgement != matchingStatus.updatedAt
        {
            lastRecoveryAcknowledgement = matchingStatus.updatedAt
            diagnostics.record(event: "recovered", reason: "override-recovered", sessionID: sessionID)
            onAcknowledged(sessionID)
        }

        switch phase {
        case let .starting(deadlineMonotonic):
            if hasFreshActiveProjection {
                phase = .active
                diagnostics.record(event: "acknowledged", reason: "helper-active", sessionID: sessionID)
                onAcknowledged(sessionID)
            } else if checkedMonotonic >= deadlineMonotonic {
                finish(sessionID: sessionID, reason: "acknowledgement-timeout", notify: true)
                return
            } else {
                // The initial lease remains valid until its own monotonic
                // expiry, but an unacknowledged generation is never renewed.
                return
            }
        case .active: break
        case .terminal:
            return
        }

        // A restarted helper has a bounded reconnect grace period. Waiting
        // for the next scheduled RENEW and a failed transport would spend
        // most of it. A fresh, exact-boot hint may request one RECONNECT.
        // It cannot create authority or move any deadline.
        var restartHint: HelperStatusRecord?
        if hasFreshActiveProjection, !renewalRetryPending,
           let matchingStatus, matchingStatus.reason == "reconnect-pending",
           let boot = matchingStatus.bootID, boot == BootIdentity.current(),
           let updated = matchingStatus.updatedMonotonic, updated.isFinite, updated >= 0,
           updated <= checkedMonotonic, updated > (lastRestartHint ?? -1),
           case .verified = observation.authority {
            restartHint = matchingStatus
        }
        let renewalDue = checkedMonotonic >= nextRenewalMonotonic
        guard renewalDue || restartHint != nil else { return }
        // Indeterminate transport/power truth never renews. It remains inside
        // the helper-chosen expiry instead of converting one missed probe into
        // a local RESTORE.
        guard case .verified = observation.authority else {
            scheduleRenewalRetry(attemptedAt: checkedMonotonic)
            return
        }
        do {
            if let restartHint { lastRestartHint = restartHint.updatedMonotonic }
            let mode: SessionHeartbeatRenewalMode = restartHint == nil ? .recoverTransportOnce : .rebindAfterRestart
            guard let advance = try attemptRenewal(sessionID: sessionID, mode: mode, restartHint: restartHint),
                  renewalAuthorityIsValid, !isTerminal else { return }
            if restartHint != nil {
                guard case let .reconnected(originalExpiry) = advance,
                      originalExpiry.isFinite, originalExpiry >= leaseExpiresMonotonic else {
                    if renewalDue { scheduleRenewalRetry(attemptedAt: checkedMonotonic) }
                    else { renewalRetryPending = true }
                    return
                }
                if !renewalDue {
                    // Rebinding early does not send RENEW. Preserve both the
                    // original local expiry and the ordinary renewal cadence.
                    _ = finishIfHardExpiry(sessionID: sessionID, at: monotonicNow())
                    return
                }
            }
            try applyLeaseAdvance(advance, sessionID: sessionID, attemptedAt: checkedMonotonic)
        } catch {
            // The client validates rejection binding before exposing its
            // reason; nevertheless a rejected transport response is not a
            // terminal fact until durable helper status or expiry confirms it.
            guard renewalAuthorityIsValid, !isTerminal else { return }
            if renewalDue { scheduleRenewalRetry(attemptedAt: checkedMonotonic) }
            else { renewalRetryPending = true }
        }
    }

    private func applyLeaseAdvance(_ advance: SessionHeartbeatAdvance, sessionID: UUID, attemptedAt: TimeInterval) throws {
        // A reply already in flight when Stop was requested cannot extend the
        // local deadline or publish a renewed session after cancellation.
        guard renewalAuthorityIsValid, !isTerminal else { return }
        switch advance {
        case let .renewed(expiryMonotonic):
            recordRenewal(expiryMonotonic: expiryMonotonic, sessionID: sessionID, attemptedAt: attemptedAt)
        case .indeterminateNoAdvance, .reconnectedButUnbound:
            // Preserve the existing helper deadline and defer recovery to the
            // next logical cycle. Neither reply authorizes a direct RENEW.
            deferRenewal(advance, sessionID: sessionID, attemptedAt: attemptedAt)
        case let .reconnected(originalExpiryMonotonic):
            // Never replace the in-memory hard deadline with a reconnect
            // baseline until it is proved non-regressing. A greater baseline
            // can represent a lost successful RENEW; equal is merely a rebind.
            guard originalExpiryMonotonic.isFinite, originalExpiryMonotonic >= leaseExpiresMonotonic else {
                scheduleRenewalRetry(attemptedAt: attemptedAt)
                return
            }
            // A strictly greater, exact-generation reconnect baseline is the
            // authenticated evidence of a reply-lost prior renewal. Retain it
            // as the hard deadline, but do not record a new local renewal: the
            // immediate direct RENEW still has to prove a further advancement.
            leaseExpiresMonotonic = originalExpiryMonotonic
            // Re-observe before exactly one direct-only RENEW. The raw client
            // already spent the single reconnect allowance to reach this case.
            let reobserved = observe(sessionID)
            guard renewalAuthorityIsValid else { return }
            if finishIfTerminalObservation(reobserved, sessionID: sessionID) {
                return
            }
            let reobservedMonotonic = monotonicNow()
            if finishIfHardExpiry(sessionID: sessionID, at: reobservedMonotonic) {
                return
            }
            guard allows(reobserved.power), case .verified = reobserved.authority else {
                scheduleRenewalRetry(attemptedAt: reobservedMonotonic)
                return
            }
            guard let immediate = try attemptRenewal(sessionID: sessionID, mode: .directOnly) else { return }
            guard renewalAuthorityIsValid, !isTerminal else { return }
            switch immediate {
            case let .renewed(expiryMonotonic):
                recordRenewal(expiryMonotonic: expiryMonotonic, sessionID: sessionID, attemptedAt: reobservedMonotonic)
            case .indeterminateNoAdvance, .reconnectedButUnbound, .reconnected:
                // Keep the authenticated reconnect baseline even if direct
                // RENEW failed to extend it. Direct-only never rebinds again.
                deferRenewal(immediate, sessionID: sessionID, attemptedAt: reobservedMonotonic)
            }
        }
    }

    private func deferRenewal(_ response: SessionHeartbeatAdvance, sessionID: UUID, attemptedAt: TimeInterval) {
        scheduleRenewalRetry(attemptedAt: attemptedAt)
        guard case let .indeterminateNoAdvance(reason) = response,
              reason == NoAdvanceRenewalReason.overrideCheckPending.rawValue,
              !awaitingOverrideCheck else { return }
        // The exact helper just saw a missing override. Request a fresh
        // native presentation instead of retaining a cached Awake. Repeated
        // no-advance replies must not turn into repeated inventory refreshes.
        awaitingOverrideCheck = true
        hadStableProjection = false
        onProjectionUnavailable(sessionID)
    }

    private func scheduleRenewalRetry(attemptedAt: TimeInterval) {
        // A slow exchange already spent its retry interval. Recover on the
        // next observation instead of subtracting another interval from the
        // helper's reconnect grace or the hard lease deadline.
        renewalRetryPending = true
        nextRenewalMonotonic = min(attemptedAt + observationInterval, leaseExpiresMonotonic)
    }

    private func recordRenewal(expiryMonotonic: TimeInterval, sessionID: UUID, attemptedAt: TimeInterval) {
        guard expiryMonotonic.isFinite, expiryMonotonic > leaseExpiresMonotonic else {
            scheduleRenewalRetry(attemptedAt: attemptedAt)
            return
        }
        // Keep the normal renewal cadence anchored to the attempt. Time
        // spent authenticating a reply cannot eat into the next lease window.
        renewalRetryPending = false
        awaitingOverrideCheck = false
        nextRenewalMonotonic = attemptedAt + renewalInterval
        leaseExpiresMonotonic = expiryMonotonic
        diagnostics.recordRenewal(reason: "safety-probes-valid", sessionID: sessionID)
    }

    private func attemptRenewal(
        sessionID: UUID,
        mode: SessionHeartbeatRenewalMode,
        restartHint: HelperStatusRecord? = nil
    ) throws -> SessionHeartbeatAdvance? {
        guard renewalAuthorityIsValid,
              self.sessionID == sessionID,
              !isTerminal
        else { return nil }
        renewalAttempt &+= 1
        let permit = RenewalWritePermit(
            sessionID: sessionID,
            generationVersion: generationVersion,
            leaseExpiresMonotonic: leaseExpiresMonotonic,
            attempt: renewalAttempt,
            restartHint: restartHint
        )
        pendingRenewalAttempt = permit.attempt
        defer { pendingRenewalAttempt = nil }
        return try renew(sessionID, mode) { [weak self] in
            self?.commitAllowed(permit) == true
        }
    }

    private func commitAllowed(_ permit: RenewalWritePermit) -> Bool {
        // The exchange must consume its permit synchronously on this queue.
        // An escaped closure returns before accessing any queue-owned state.
        guard DispatchQueue.getSpecific(key: queueIdentity) != nil,
              pendingRenewalAttempt == permit.attempt,
              generationCanRenew(permit) else { return false }
        pendingRenewalAttempt = nil
        // This is the sole per-write native observation. The permit prevents a
        // delayed closure from reusing a tick after a generation/expiry change.
        // Fresh terminal authority must resolve here, rather than becoming a
        // rejected RENEW that the caller merely schedules for another tick.
        let observation = observe(permit.sessionID)
        guard generationCanRenew(permit) else { return false }
        if finishIfTerminalObservation(observation, sessionID: permit.sessionID) {
            return false
        }
        guard allows(observation.power),
              case .verified = observation.authority
        else { return false }
        // One final clock sample owns the hard-expiry decision after the fresh
        // observation and exact permit revalidation. No later comparison may
        // silently turn this false into an unterminalized no-wire outcome.
        let finalBoundaryMonotonic = monotonicNow()
        if finishIfHardExpiry(sessionID: permit.sessionID, at: finalBoundaryMonotonic) {
            return false
        }
        if let hint = permit.restartHint {
            guard observation.helperStatus == hint, hint.isFresh(at: now()) else { return false }
        }
        guard !finishIfTimerExpired(sessionID: permit.sessionID) else { return false }
        return renewalAuthorityIsValid
    }

    // The app's main queue may be stalled or the timer wake still pending.
    // Never authorize a renewal after the user-selected duration.
    private func finishIfTimerExpired(sessionID: UUID) -> Bool {
        guard timeLimit?.isDue == true else { return false }
        finish(sessionID: sessionID, reason: "user-end", notify: true)
        return true
    }

    private func generationCanRenew(_ permit: RenewalWritePermit) -> Bool {
        renewalAuthorityIsValid && !isTerminal
            && sessionID == permit.sessionID
            && generationVersion == permit.generationVersion
            && leaseExpiresMonotonic == permit.leaseExpiresMonotonic
    }

    private func matchingStatus(
        in observation: SessionHeartbeatObservation,
        sessionID: UUID
    ) -> HelperStatusRecord? {
        observation.helperStatus.flatMap { status in
            status.sessionID == sessionID ? status : nil
        }
    }

    /// Terminal authority is the only status-file use that can end a live
    /// generation. Active and inactive projections remain diagnostic; they
    /// cannot veto an authenticated RENEW merely because a writer is delayed.
    @discardableResult
    private func finishIfTerminalObservation(
        _ observation: SessionHeartbeatObservation,
        sessionID: UUID
    ) -> Bool {
        if let matchingStatus = matchingStatus(in: observation, sessionID: sessionID),
           matchingStatus.state == "terminal",
           matchingStatus.isFresh(at: now())
        {
            finish(
                sessionID: sessionID,
                reason: "helper-\(normalized(matchingStatus.state))-\(normalized(matchingStatus.reason))",
                notify: true
            )
            return true
        }
        if case let .terminal(reason) = observation.authority {
            finish(sessionID: sessionID, reason: "helper-terminal-\(normalized(reason))", notify: true)
            return true
        }
        if observation.power == .disconnected || (observation.power == .battery && !powerPolicy.onBattery) {
            finish(sessionID: sessionID, reason: "power-disconnected", notify: true)
            return true
        }
        if observation.power == .ac && !powerPolicy.pluggedIn {
            finish(sessionID: sessionID, reason: "power-source-excluded", notify: true)
            return true
        }
        return false
    }

    private func allows(_ power: SessionHeartbeatObservation.Power) -> Bool {
        switch power {
        case .ac: return powerPolicy.pluggedIn
        case .battery: return powerPolicy.onBattery
        case .disconnected, .unknown: return false
        }
    }

    @discardableResult
    private func finishIfHardExpiry(sessionID: UUID, at sampledMonotonic: TimeInterval) -> Bool {
        guard sampledMonotonic >= leaseExpiresMonotonic else { return false }
        finish(
            sessionID: sessionID,
            reason: "lease-expired-before-renewal",
            notify: true,
            performRemoteEffect: false
        )
        return true
    }

    @discardableResult
    private func finish(
        sessionID: UUID,
        reason: String,
        notify: Bool,
        performRemoteEffect: Bool = true
    ) -> Bool {
        guard !isTerminal else { return true }
        // The terminal latch is deliberately first: it invalidates every
        // renewal commit before the authoritative END/RESTORE exchange.
        let mayFinish = authorityLock.withLock {
            // An explicit stop that invalidated authority during a probe owns
            // the queued terminal exchange and its reason.
            guard !notify || !renewalAuthorityInvalidated else { return false }
            renewalAuthorityInvalidated = true
            return true
        }
        guard mayFinish else { return true }
        phase = .terminal
        generationVersion &+= 1
        cancelObservationSources()
        // There is one authoritative remote termination per generation. END is
        // reserved for an explicit user stop; every safety-driven termination
        // is one RESTORE. Calling both overwrote terminal truth and could send a
        // second restore after the helper had already recorded the first cause.
        if performRemoteEffect {
            if reason == "user-end" {
                endRemote(sessionID, reason)
            } else {
                revoke()
            }
        }
        diagnostics.record(event: "end", reason: reason, sessionID: sessionID)
        // A terminal callback is a publication barrier, not merely a UI
        // notification. Failed diagnostics stay queued for retry and are
        // observable through this Bool, but never delay the safety rollback.
        let diagnosticsFlushed = diagnostics.flushStructuralSynchronously()
        // Do not release coordinator ownership before its start/end structural
        // evidence has either become durable or remained explicitly queued.
        self.sessionID = nil
        if notify { onEnded(sessionID, reason) }
        return diagnosticsFlushed
    }

    private func schedulePolling() {
        guard let timer, observationSchedule != .polling else { return }
        observationSchedule = .polling
        timer.schedule(
            deadline: .now() + observationInterval,
            repeating: observationInterval,
            leeway: .milliseconds(100)
        )
    }

    private func updateObservationSchedule(
        fileBefore: StatusFileRevision?, observation: SessionHeartbeatObservation,
        projection: HelperStatusRecord?, monotonicSample: TimeInterval, wallSample: Date?
    ) {
        let fileAfter = trustedStatusFileRevision()
        lastObservedStatusFile = fileBefore == fileAfter ? fileAfter : nil
        guard let timer, let statusWatch, statusWatch.registered,
              let lastObservedStatusFile, statusWatch.file.namesSameFile(as: lastObservedStatusFile),
              case .active = phase, !renewalRetryPending,
              allows(observation.power), case .verified = observation.authority,
              let projection, let wallSample
        else {
            schedulePolling()
            return
        }
        let projectedFreshnessEnd: TimeInterval
        if let bootID = projection.bootID, let updated = projection.updatedMonotonic,
           bootID == BootIdentity.current() {
            projectedFreshnessEnd = updated + HelperStatusRecord.maximumFreshnessAge
        } else {
            let age = wallSample.timeIntervalSince(projection.updatedAt)
            projectedFreshnessEnd = monotonicSample + HelperStatusRecord.maximumFreshnessAge - age
        }
        let current = monotonicNow()
        guard projectedFreshnessEnd.isFinite, projectedFreshnessEnd > current else {
            schedulePolling()
            return
        }
        let deadline = min(nextRenewalMonotonic, leaseExpiresMonotonic, projectedFreshnessEnd)
        hadStableProjection = true
        guard observationSchedule != .deadline(deadline) else { return }
        observationSchedule = .deadline(deadline)
        timer.schedule(deadline: .now() + max(0, deadline - current), leeway: .nanoseconds(0))
    }

    private func trustedStatusFileRevision() -> StatusFileRevision? {
        guard let path = eventDrivenStatusPath, let directory = eventDrivenStatusDirectory else { return nil }
        var parent = stat()
        guard lstat(directory, &parent) == 0,
              parent.st_mode & S_IFMT == S_IFDIR, parent.st_uid == eventDrivenStatusOwner,
              parent.st_mode & 0o022 == 0 else { return nil }
        var file = stat()
        guard lstat(path, &file) == 0 else { return nil }
        return trustedStatusFileRevision(file)
    }

    private func trustedStatusFileRevision(_ file: stat) -> StatusFileRevision? {
        guard file.st_mode & S_IFMT == S_IFREG, file.st_uid == eventDrivenStatusOwner,
              file.st_mode & 0o022 == 0, file.st_nlink == 1, (1...4_096).contains(file.st_size)
        else { return nil }
        return StatusFileRevision(file)
    }

    private func prepareStatusWatch() -> StatusFileRevision? {
        guard let path = eventDrivenStatusPath, let file = trustedStatusFileRevision() else {
            cancelStatusWatch()
            return nil
        }
        if statusWatch?.file.namesSameFile(as: file) == true { return file }
        cancelStatusWatch()

        let descriptor = open(path, O_EVTONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        var opened = stat()
        guard fstat(descriptor, &opened) == 0, trustedStatusFileRevision(opened) == file else {
            close(descriptor)
            return nil
        }
        // The old leaf reports deletion when a rename replaces it. Reopen the
        // current leaf on notification, preserving normal polling across gaps.
        // Status changes themselves are always sampled through `observe`.
        let invalidationEvents: DispatchSource.FileSystemEvent = [.delete, .rename, .revoke]
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor,
            eventMask: invalidationEvents.union([.write, .extend, .attrib, .link]),
            queue: queue
        )
        statusWatchGeneration &+= 1
        let generation = statusWatchGeneration
        source.setRegistrationHandler { [weak self] in
            guard let self, self.statusWatch?.generation == generation else { return }
            self.statusWatch?.registered = true
            // Reread after registration closes the open-to-registration gap.
            self.evaluate()
        }
        source.setEventHandler { [weak self] in
            guard let self, let watch = self.statusWatch, watch.generation == generation else { return }
            if !watch.source.data.intersection(invalidationEvents).isEmpty {
                self.cancelStatusWatch()
            } else if let last = self.lastObservedStatusFile, self.trustedStatusFileRevision() == last {
                // The timer or a power notification already read this revision.
                return
            }
            self.evaluate()
        }
        source.setCancelHandler { close(descriptor) }
        statusWatch = StatusWatch(generation: generation, file: file, source: source)
        source.activate()
        return file
    }

    private func cancelStatusWatch() {
        statusWatch?.source.cancel()
        statusWatch = nil
        lastObservedStatusFile = nil
    }

    private func cancelObservationSources() {
        timer?.cancel()
        timer = nil
        observationSchedule = nil
        cancelStatusWatch()
        authorityLock.withLock {
            observationSignal?.cancel()
            observationSignal = nil
        }
    }

    private func normalized(_ raw: String) -> String {
        let safe = raw.lowercased().map { character -> Character in
            character.isLetter || character.isNumber || character == "-" ? character : "-"
        }
        return String(safe.prefix(48))
    }
}

struct SessionDiagnosticEntry: Codable, Equatable, Sendable {
    /// Stable across retries. A post-rename durability error is ambiguous: the
    /// file may already contain this event even though publication returned an
    /// error, so retry merging keys on this identifier rather than appending.
    let id: String
    let schema: Int
    let timestamp: Date
    let sessionID: String
    let event: String
    let reason: String
    let appVersion: String
    let appBuild: String
    /// Present only for compact periodic renewal records; schema-1 structural
    /// entries remain backwards-decodable without it.
    let renewalCount: Int?

    private enum CodingKeys: String, CodingKey {
        case id, schema, timestamp, sessionID, event, reason, appVersion, appBuild, renewalCount
    }

    init(
        id: String = UUID().uuidString.lowercased(),
        schema: Int,
        timestamp: Date,
        sessionID: String,
        event: String,
        reason: String,
        appVersion: String,
        appBuild: String,
        renewalCount: Int?
    ) {
        self.id = id
        self.schema = schema
        self.timestamp = timestamp
        self.sessionID = sessionID
        self.event = event
        self.reason = reason
        self.appVersion = appVersion
        self.appBuild = appBuild
        self.renewalCount = renewalCount
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        schema = try values.decode(Int.self, forKey: .schema)
        timestamp = try values.decode(Date.self, forKey: .timestamp)
        sessionID = try values.decode(String.self, forKey: .sessionID)
        event = try values.decode(String.self, forKey: .event)
        reason = try values.decode(String.self, forKey: .reason)
        appVersion = try values.decode(String.self, forKey: .appVersion)
        appBuild = try values.decode(String.self, forKey: .appBuild)
        renewalCount = try values.decodeIfPresent(Int.self, forKey: .renewalCount)
        // Schema-1 artifacts predate explicit IDs. Give them a deterministic
        // legacy identity so a later retry does not duplicate their payload.
        id = try values.decodeIfPresent(String.self, forKey: .id)
            ?? "legacy:\(schema):\(timestamp.timeIntervalSince1970):\(sessionID):\(event):\(reason):\(renewalCount ?? 0)"
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id)
        try values.encode(schema, forKey: .schema)
        try values.encode(timestamp, forKey: .timestamp)
        try values.encode(sessionID, forKey: .sessionID)
        try values.encode(event, forKey: .event)
        try values.encode(reason, forKey: .reason)
        try values.encode(appVersion, forKey: .appVersion)
        try values.encode(appBuild, forKey: .appBuild)
        try values.encodeIfPresent(renewalCount, forKey: .renewalCount)
    }
}

enum SessionDiagnosticRetryLifetimePolicy: Sendable {
    /// The app-owned singleton has an external process lifetime and may retain
    /// bounded backoff retries until diagnostics storage becomes available.
    case singletonPersistent
    /// Injected stores retain an accepted active attempt, but a delayed retry
    /// is weak/cancellable once their external owner releases them.
    case externalOwner
}

final class SessionDiagnosticStore: @unchecked Sendable {
    static let shared = SessionDiagnosticStore(
        file: AppPaths.sessionHistoryFile,
        retryLifetimePolicy: .singletonPersistent
    )

    private let lock = NSLock()
    private let file: URL
    private let maximumEntries: Int
    private let maximumBytes: Int
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private let now: @Sendable () -> Date
    private let writeObserver: @Sendable () -> Void
    private let publisher: (@Sendable (Data) throws -> Void)?
    private let renewalFlushInterval: TimeInterval
    private let retryLifetimePolicy: SessionDiagnosticRetryLifetimePolicy
    private let beforeDrain: @Sendable () -> Void
    private let onDeinit: @Sendable () -> Void
    private var pendingRenewals: [String: (sessionID: UUID, count: Int, reason: String)] = [:]
    private var pendingRenewalWindowStartedAt: Date?
    private let writerQueue = DispatchQueue(label: "com.johnsilva.lidswitch.session-diagnostics.writer", qos: .utility)
    private var scheduledWrite: DispatchWorkItem?
    private var structuralEvents: [SessionDiagnosticEntry] = []
    private let writerSpecific = DispatchSpecificKey<UInt8>()
    private var retryDelay: TimeInterval?
    // Only the serial writer reads or sets this. A queued immediate write
    // can already own the next attempt when a synchronous flush fails.
    private var publicationUnverified = false

    init(
        file: URL,
        maximumEntries: Int = 200,
        maximumBytes: Int = 128 * 1_024,
        renewalFlushInterval: TimeInterval = 300,
        now: @escaping @Sendable () -> Date = Date.init,
        writeObserver: @escaping @Sendable () -> Void = {},
        publisher: (@Sendable (Data) throws -> Void)? = nil,
        retryLifetimePolicy: SessionDiagnosticRetryLifetimePolicy = .externalOwner,
        beforeDrain: @escaping @Sendable () -> Void = {},
        onDeinit: @escaping @Sendable () -> Void = {}
    ) {
        self.file = file
        self.maximumEntries = max(1, maximumEntries)
        self.maximumBytes = max(1_024, maximumBytes)
        encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        self.renewalFlushInterval = max(1, renewalFlushInterval)
        self.now = now
        self.writeObserver = writeObserver
        self.publisher = publisher
        self.retryLifetimePolicy = retryLifetimePolicy
        self.beforeDrain = beforeDrain
        self.onDeinit = onDeinit
        writerQueue.setSpecific(key: writerSpecific, value: 1)
    }

    deinit {
        // No queue synchronization here: deinitialization may occur from the
        // writer itself. External-owner delayed retries use weak capture, so
        // this is a cancellation boundary rather than a queue teardown.
        onDeinit()
    }

    func record(event: String, reason: String, sessionID: UUID) {
        lock.lock()
        let timestamp = now()
        // A structural fact is a causal boundary: any preceding renewal
        // aggregate must be materialized before this start/ack/end event.
        materializePendingRenewalsUnlocked(at: timestamp)
        structuralEvents.append(makeEntry(event: event, reason: reason, sessionID: sessionID, timestamp: timestamp))
        scheduleWriteUnlocked()
        lock.unlock()
    }

    /// The heartbeat remains at its eight-second safety cadence; only its
    /// routine diagnostics are coalesced in memory and flushed at most every
    /// five minutes. Structural and terminal events still use `record`.
    func recordRenewal(reason: String, sessionID: UUID) {
        lock.lock()
        let timestamp = now()
        let key = sessionID.uuidString.lowercased()
        let pending = pendingRenewals[key]
        pendingRenewals[key] = (sessionID, (pending?.count ?? 0) + 1, sanitize(reason))
        if pendingRenewalWindowStartedAt == nil {
            pendingRenewalWindowStartedAt = timestamp
            lock.unlock()
            return
        }
        guard timestamp.timeIntervalSince(pendingRenewalWindowStartedAt!) >= renewalFlushInterval else {
            lock.unlock()
            return
        }
        // Interval-driven materialization is the only renewal path that
        // schedules a write without a following structural event.
        materializePendingRenewalsUnlocked(at: timestamp)
        scheduleWriteUnlocked()
        lock.unlock()
    }

    func entries() -> [SessionDiagnosticEntry] {
        if DispatchQueue.getSpecific(key: writerSpecific) != nil {
            return loadUnlocked()
        }
        return writerQueue.sync {
            drainPendingWrites()
            return loadUnlocked()
        }
    }

    @discardableResult
    func flushForTesting() -> Bool {
        if DispatchQueue.getSpecific(key: writerSpecific) != nil {
            return drainPendingWrites(materializingPendingRenewals: true)
        }
        return writerQueue.sync {
            return drainPendingWrites(materializingPendingRenewals: true)
        }
    }

    /// Drains structural events synchronously. `false` means publication
    /// failed and the exact drained structural entries remain queued for the
    /// independent retry writer; callers must not mistake it for a rollback
    /// failure.
    @discardableResult
    func flushStructuralSynchronously() -> Bool {
        flushSynchronously()
    }

    private func flushSynchronously() -> Bool {
        if DispatchQueue.getSpecific(key: writerSpecific) != nil {
            return drainPendingWrites()
        } else {
            return writerQueue.sync { self.drainPendingWrites() }
        }
    }

    #if DEBUG
    // Hold the serial writer for deterministic checks without racing a live
    // backoff timer or sleeping on the test runner.
    func onWriterForTesting(_ body: () -> Void) { writerQueue.sync(execute: body) }

    var scheduledRetryForTesting: DispatchWorkItem? {
        lock.lock(); defer { lock.unlock() }
        return retryDelay == nil ? nil : scheduledWrite
    }
    #endif

    private func scheduleWriteUnlocked() {
        guard scheduledWrite == nil else { return }
        if let retryDelay {
            let retry: DispatchWorkItem
            switch retryLifetimePolicy {
            case .singletonPersistent:
                retry = DispatchWorkItem { _ = self.drainPendingWrites(scheduled: true) }
            case .externalOwner:
                retry = DispatchWorkItem { [weak self] in _ = self?.drainPendingWrites(scheduled: true) }
            }
            scheduledWrite = retry
            writerQueue.asyncAfter(deadline: .now() + retryDelay, execute: retry)
            return
        }
        // Accepted writes intentionally retain this store. There is no
        // implicit cancellation policy for structural evidence: a store can
        // deallocate only after its accepted queue work has attempted publish.
        let write = DispatchWorkItem {
            self.beforeDrain()
            _ = self.drainPendingWrites(scheduled: true)
        }
        scheduledWrite = write
        writerQueue.async(execute: write)
    }

    @discardableResult
    private func drainPendingWrites(materializingPendingRenewals: Bool = false, scheduled: Bool = false) -> Bool {
        lock.lock()
        if materializingPendingRenewals {
            materializePendingRenewalsUnlocked(at: now())
        }
        let events = structuralEvents
        structuralEvents.removeAll(keepingCapacity: true)
        if scheduled, events.isEmpty { scheduledWrite = nil }
        lock.unlock()
        guard !events.isEmpty else { return true }
        // All filesystem reads, JSON decoding, compaction, and publication run
        // after releasing the handoff lock. The heartbeat only ever appends a
        // bounded in-memory event, even while a slow disk is unavailable.
        let previous = loadUnlocked()
        let entries = mergedEntries(previous, adding: events)
        let persisted = persist(entries, previous: previous, events: events)
        publicationUnverified = !persisted
        lock.lock()
        defer { lock.unlock() }
        if scheduled { scheduledWrite = nil }
        if persisted {
            // A successful explicit flush supersedes a sleeping retry.
            scheduledWrite?.cancel()
            scheduledWrite = nil
            retryDelay = nil
            if !structuralEvents.isEmpty { scheduleWriteUnlocked() }
            return true
        } else {
            // Publish failure is non-authoritative but lossless: retain the
            // drained structural and renewal summaries in their original
            // order and retry from the independent writer. Renewals are
            // coalesced before they reach this queue; structural events never
            // drop merely because a publisher is unavailable.
            structuralEvents = events + structuralEvents
            // A failed forced flush must not start a second retry chain or
            // increase the backoff for the already scheduled attempt.
            if scheduledWrite == nil {
                retryDelay = retryDelay.map { min($0 * 2, 5) } ?? 0.1
                scheduleWriteUnlocked()
            }
            return false
        }
    }

    private func loadUnlocked() -> [SessionDiagnosticEntry] {
        let policy = BoundedFileReadPolicy(
            maximumBytes: maximumBytes, expectedOwnerUID: getuid(), requireSingleLink: true,
            rejectGroupOrWorldWritable: true, requireNonEmpty: false, safeParentDepth: 1
        )
        guard case let .success(raw) = BoundedFileReader.readUTF8(path: file.path, policy: policy) else { return [] }
        let data = Data(raw.utf8)
        return (try? decoder.decode([SessionDiagnosticEntry].self, from: data)) ?? []
    }

    private func makeEntry(event: String, reason: String, sessionID: UUID, timestamp: Date) -> SessionDiagnosticEntry {
        SessionDiagnosticEntry(
            schema: 1, timestamp: timestamp, sessionID: sessionID.uuidString.lowercased(),
            event: sanitize(event), reason: sanitize(reason), appVersion: AppPaths.appVersion,
            appBuild: AppPaths.appBuild, renewalCount: nil
        )
    }

    private func materializePendingRenewalsUnlocked(at timestamp: Date) {
        guard !pendingRenewals.isEmpty else { return }
        for pending in pendingRenewals.values.sorted(by: { $0.sessionID.uuidString < $1.sessionID.uuidString }) {
            structuralEvents.append(SessionDiagnosticEntry(
                schema: 2, timestamp: timestamp, sessionID: pending.sessionID.uuidString.lowercased(),
                event: "renew-summary", reason: pending.reason, appVersion: AppPaths.appVersion,
                appBuild: AppPaths.appBuild, renewalCount: pending.count
            ))
        }
        pendingRenewals.removeAll()
        pendingRenewalWindowStartedAt = nil
    }

    private func mergedEntries(
        _ persisted: [SessionDiagnosticEntry],
        adding pending: [SessionDiagnosticEntry]
    ) -> [SessionDiagnosticEntry] {
        var seenIDs = Set<String>()
        var merged: [SessionDiagnosticEntry] = []
        for entry in persisted + pending where seenIDs.insert(entry.id).inserted {
            merged.append(entry)
        }
        return merged
    }

    @discardableResult
    private func persist(
        _ rawEntries: [SessionDiagnosticEntry],
        previous: [SessionDiagnosticEntry],
        events: [SessionDiagnosticEntry]
    ) -> Bool {
        var entries = rawEntries
        while entries.count > maximumEntries { evictOne(from: &entries) }
        // A full structural history evicts the incoming summary immediately.
        // Skip only a fresh, fully discarded batch. An ambiguous rename or
        // a change in privacy still needs the complete publication barrier.
        if !publicationUnverified, entries.count == maximumEntries, entries == previous,
           events.allSatisfy({ $0.schema == 2 && $0.event == "renew-summary" }),
           !entries.contains(where: { $0.event == "renew-summary" }),
           hasPrivateHistory() { return true }
        guard var data = try? encoder.encode(entries) else { return false }
        while data.count > maximumBytes, entries.count > 1 {
            evictOne(from: &entries)
            guard let smaller = try? encoder.encode(entries) else { return false }
            data = smaller
        }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let publisher { try publisher(data) } else { try publishOwnerOnly(data) }
            BenchmarkProbe.record("diagnostic_write")
            writeObserver()
            return true
        } catch {
            // Diagnostics must never interfere with the safety state machine;
            // the caller requeues the exact drained event sequence.
            return false
        }
    }

    private func hasPrivateHistory() -> Bool {
        var info = stat()
        return lstat(file.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG
            && info.st_uid == getuid() && info.st_nlink == 1 && info.st_mode & 0o7777 == 0o600
            && info.st_size > 0 && info.st_size <= maximumBytes
    }

    private func evictOne(from entries: inout [SessionDiagnosticEntry]) {
        // Migration-era schema-1 `renew` rows are obsolete per-renewal noise.
        // Retire them before compact summaries so a cap-full legacy history
        // cannot immediately discard the first v0.2.10 summary. If no legacy
        // raw renewal remains, summaries are still the next eviction class.
        // Thus renewal-only histories retire raw rows then summaries; whenever
        // either renewal class exists, structural start/degraded/end evidence
        // is protected. With no renewal candidate, structural-only histories
        // retain the preexisting FIFO bound.
        if let legacyRenewal = entries.firstIndex(where: { $0.schema == 1 && $0.event == "renew" }) {
            entries.remove(at: legacyRenewal)
        } else if let summary = entries.firstIndex(where: { $0.event == "renew-summary" }) {
            entries.remove(at: summary)
        } else {
            entries.removeFirst()
        }
    }

    /// Diagnostics remain non-authoritative, but publication still never
    /// exposes a permissive replacement: a same-directory no-follow 0600 temp
    /// is fully written and verified before rename, then the final artifact is
    /// reopened through the bounded reader for owner/type/link/mode/content
    /// verification. Any failure is intentionally swallowed by `persist`.
    private func publishOwnerOnly(_ data: Data) throws {
        let directory = file.deletingLastPathComponent()
        let temporary = directory.appendingPathComponent(".session-diagnostics.\(UUID().uuidString)")
        let descriptor = open(
            temporary.path,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
            S_IRUSR | S_IWUSR
        )
        guard descriptor >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        var published = false
        defer {
            close(descriptor)
            if !published { unlink(temporary.path) }
        }
        var offset = 0
        let bytes = [UInt8](data)
        while offset < bytes.count {
            let count = bytes.withUnsafeBytes { buffer in
                Darwin.write(descriptor, buffer.baseAddress!.advanced(by: offset), bytes.count - offset)
            }
            if count > 0 { offset += count; continue }
            if count < 0, errno == EINTR { continue }
            throw POSIXError(.init(rawValue: errno == 0 ? EIO : errno) ?? .EIO)
        }
        guard fchmod(descriptor, S_IRUSR | S_IWUSR) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        var temporaryStatus = stat()
        guard fstat(descriptor, &temporaryStatus) == 0,
              (temporaryStatus.st_mode & S_IFMT) == S_IFREG,
              temporaryStatus.st_uid == getuid(),
              temporaryStatus.st_nlink == 1,
              temporaryStatus.st_mode & 0o777 == 0o600,
              fsync(descriptor) == 0,
              rename(temporary.path, file.path) == 0
        else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        published = true
        let directoryDescriptor = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directoryDescriptor >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { close(directoryDescriptor) }
        guard fsync(directoryDescriptor) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }

        let finalDescriptor = open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard finalDescriptor >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { close(finalDescriptor) }
        var finalStatus = stat()
        guard fstat(finalDescriptor, &finalStatus) == 0,
              (finalStatus.st_mode & S_IFMT) == S_IFREG,
              finalStatus.st_uid == getuid(),
              finalStatus.st_nlink == 1,
              finalStatus.st_mode & 0o777 == 0o600,
              finalStatus.st_size == off_t(data.count)
        else { throw POSIXError(.EIO) }
        var finalBytes = [UInt8](repeating: 0, count: data.count)
        var finalOffset = 0
        while finalOffset < finalBytes.count {
            let remaining = finalBytes.count - finalOffset
            let count = finalBytes.withUnsafeMutableBytes { buffer in
                Darwin.read(finalDescriptor, buffer.baseAddress!.advanced(by: finalOffset), remaining)
            }
            if count > 0 { finalOffset += count; continue }
            if count < 0, errno == EINTR { continue }
            throw POSIXError(.init(rawValue: errno == 0 ? EIO : errno) ?? .EIO)
        }
        var trailing: UInt8 = 0
        guard Darwin.read(finalDescriptor, &trailing, 1) == 0,
              Data(finalBytes) == data
        else { throw POSIXError(.EIO) }
    }

    private func sanitize(_ raw: String) -> String {
        let lowered = raw.lowercased()
        guard !lowered.isEmpty,
              lowered.count <= 96,
              lowered.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" })
        else { return "redacted" }
        return lowered
    }
}
