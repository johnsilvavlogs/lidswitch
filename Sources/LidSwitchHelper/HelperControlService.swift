import Darwin
import Foundation
import LidSwitchCore
import LidSwitchXPCBridge

typealias HelperTimerHandler = @Sendable () -> Void
typealias HelperTimerStarter = (@escaping HelperTimerHandler) -> AnyObject?

/// Retain a single ready source for the daemon's lifetime without waking a
/// sleeping or idle Mac to discover that no session exists.
final class SessionReconciliationTimer {
    private let source = DispatchSource.makeTimerSource(
        queue: DispatchQueue(label: "com.johnsilva.lidswitch.helper.reconcile")
    )
    private(set) var monitoring = false

    init(handler: @escaping HelperTimerHandler) {
        source.setEventHandler(handler: handler)
        source.activate()
    }

    func setMonitoring(_ active: Bool) {
        guard monitoring != active else { return }
        monitoring = active
        if active {
            source.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(100))
        } else {
            source.schedule(deadline: .distantFuture)
        }
    }

    deinit { source.cancel() }
}

enum HelperDaemonPreparation: Equatable {
    case ready
    /// Durable recovery is fail-closed for autonomous activity, but the
    /// installed authenticated helper must keep its XPC listener available so
    /// the user can request a prompt-free, restore-only convergence.
    case recoveryListenerOnly
    /// Recovery reached a durable fail-closed state. Exiting successfully keeps
    /// launchd's SuccessfulExit=false policy from respawning a write loop.
    /// Kept for legacy callers that intentionally cannot expose a listener.
    case handledRecoveryRequired
    /// Store/lock/timer/preflight infrastructure failed without a durable stop.
    case transientFailure
}

struct HelperServiceConfiguration: Equatable, Sendable {
    enum Mode: Equatable, Sendable { case daemon, provisionRootStateLock, recoverOnce(RecoveryIntent) }
    let expectedOwnerUID: uid_t
    let qualifiedBuild: String
    let supportDirectory: String
    let appliedStatePath: String
    let statusPath: String
    let policyPath: String
    let mode: Mode

    init(
        expectedOwnerUID: uid_t,
        qualifiedBuild: String,
        supportDirectory: String,
        appliedStatePath: String,
        statusPath: String,
        policyPath: String,
        mode: Mode = .daemon
    ) {
        self.expectedOwnerUID = expectedOwnerUID
        self.qualifiedBuild = qualifiedBuild
        self.supportDirectory = supportDirectory
        self.appliedStatePath = appliedStatePath
        self.statusPath = statusPath
        self.policyPath = policyPath
        self.mode = mode
    }

    var terminalPath: String { supportDirectory + "/terminal-generations" }
    var recoveryReservationPath: String { supportDirectory + "/recovery-reservations" }

    static func parse(arguments: [String]) -> HelperServiceConfiguration? {
        var values: [String: String] = [:]
        var index = 1
        while index < arguments.count {
            guard arguments[index].hasPrefix("--"), index + 1 < arguments.count,
                  values.updateValue(arguments[index + 1], forKey: arguments[index]) == nil else { return nil }
            index += 2
        }
        let mode: Mode
        switch values.removeValue(forKey: "--mode") {
        case nil: mode = .daemon
        case .some("provision-root-state-lock"): mode = .provisionRootStateLock
        case .some("recover-once"):
            guard let rawIntent = values.removeValue(forKey: "--intent"), let intent = RecoveryIntent(rawValue: rawIntent) else { return nil }
            mode = .recoverOnce(intent)
        default: return nil
        }
        guard values.count == 6, let ownerRaw = values["--owner-uid"], let owner = uid_t(ownerRaw),
              owner > 0, String(owner) == ownerRaw,
              let build = values["--qualified-build"], let support = values["--support-directory"],
              let applied = values["--applied-state"], let status = values["--status-path"],
              let policy = values["--policy-path"],
              CompatibilityPolicy.isQualified(systemBuild: build),
              support == ReleaseIdentity.rootSupportDirectory,
              applied == ReleaseIdentity.rootAppliedStatePath,
              status == ReleaseIdentity.rootStatusPath,
              policy == ReleaseIdentity.rootEnrollmentPolicyPath
        else { return nil }
        return HelperServiceConfiguration(expectedOwnerUID: owner, qualifiedBuild: build,
                                          supportDirectory: support, appliedStatePath: applied,
                                          statusPath: status, policyPath: policy, mode: mode)
    }
}

final class HelperSessionAuthority: @unchecked Sendable {
    private static let leaseLifetime: TimeInterval = 30
    // Longer than the app's eight-second renewal cadence plus scheduling
    // slack, but always clipped to the original thirty-second lease.
    private static let reconnectGrace: TimeInterval = 12
    /// Rollback accounting is bounded. A failure proven to precede the durable
    /// terminal/setter boundary may revalidate and retry; once a setter result
    /// is uncertain, every later tick and request is observation-only.
    private static let rollbackAttemptLimit = 6
    private static let rollbackMaximumBackoff: TimeInterval = 60
    private struct Peer: Equatable, Sendable {
        let pid: Int32; let euid: UInt32; let asid: UInt32
        let startSeconds: UInt64; let startMicroseconds: UInt64

        init?(_ raw: ls_peer_identity_t?) {
            guard let raw, raw.pid > 0, raw.start_tvsec > 0, raw.start_tvusec < 1_000_000 else { return nil }
            pid = raw.pid; euid = raw.euid; asid = raw.asid
            startSeconds = raw.start_tvsec; startMicroseconds = raw.start_tvusec
        }

        init?(owner: AppliedState.Owner) {
            guard owner.isWellFormed else { return nil }
            pid = owner.pid; euid = owner.euid; asid = owner.asid
            startSeconds = owner.startSeconds; startMicroseconds = owner.startMicroseconds
        }

        func owner(bootID: String) -> AppliedState.Owner {
            .init(pid: pid, startSeconds: startSeconds, startMicroseconds: startMicroseconds,
                  asid: asid, euid: euid, bootID: bootID)
        }

        var cValue: ls_peer_identity_t {
            ls_peer_identity_t(pid: pid, euid: euid, asid: asid, start_tvsec: startSeconds, start_tvusec: startMicroseconds)
        }

    }
    private let lock = NSLock()
    private let configuration: HelperServiceConfiguration
    private let power: HelperPowerSystem
    // Compatibility never changes during this process, including after a
    // successful RESTORE clears its mutable recovery-required state.
    private let activationAllowed: Bool
    private let recoveryStoreFactory: (String) -> RecoveryAuthorityStore?
    private let statusProjectionWriter: StatusProjectionDispatcher.Writer
    typealias AppliedStatePublisher = (
        AppliedState,
        RecoveryAuthorityStore,
        VerifiedRootStateDirectory.Transaction,
        () -> Bool
    ) -> RecoveryPublicationOutcome
    private let appliedStatePublish: AppliedStatePublisher
    // These seams make the process-bound ownership state machine testable
    // without weakening production's public-kernel peer capture/recheck.
    private let monotonicNow: () -> TimeInterval
    private let peerIsLive: (Peer) -> Bool
    private let peerPIDIsAbsent: (pid_t) -> Bool
    private let bootIdentity: () -> String?
    // This witness is deliberately not reconstructed from an applied file.
    // BEGIN writes that file before any setter can run.
    private var confirmedActivation: ConfirmedActivation?
    private var activeSession: UUID? {
        didSet {
            if activeSession != oldValue { confirmedActivation = nil }
            (timerToken as? SessionReconciliationTimer)?.setMonitoring(activeSession != nil)
        }
    }
    private var activeConnection: UInt64?
    /// Bridge-issued IDs increase for one helper process. Keeping only the
    /// high-watermark rejects every old connection forever without an
    /// unbounded retired-ID set or an arbitrary reconnect ceiling.
    private var connectionHighWatermark: UInt64 = 0
    private var activePeer: Peer?
    private var activePowerPolicy: SessionPowerPolicy = .pluggedInOnly
    private var reconnectDeadline: TimeInterval?
    private var expiry: TimeInterval = 0
    /// An unbound owner can never use the remaining lease to outlive its
    /// shorter grace period. Missing grace means no reconnect authority.
    private var sessionDeadline: TimeInterval {
        activeConnection == nil ? min(expiry, reconnectDeadline ?? 0) : expiry
    }
    private var successfulOverrideRecoveries = 0
    private var timerToken: AnyObject?
    private let timerStarter: HelperTimerStarter
    private let recoveryCoordinatorFactory: () -> RecoveryCoordinator
    private var recoveryRequired = false
    private var lastTerminalSession: UUID?
    private var lastTerminalReason = "idle"
    private enum RollbackRetryKind {
        case noPowerMutationAttempted
        case mutationUncertain
    }
    private struct RollbackRetry {
        let kind: RollbackRetryKind
        let reason: String
        let attempts: Int
        let nextAttempt: TimeInterval
    }
    private var rollbackRetry: RollbackRetry?
#if DEBUG
    private var lastRollbackAssessment: RecoveryAssessment?
    private var lastPreparationAssessment: RecoveryAssessment?
    private var lastPreparationStage = "not-started"
#endif
    private var tickStoreAttempts = 0
    private enum NativePowerObservation: Equatable {
        case intact
        case overrideLost
        case timerDrift
        case excludedSource(HelperPowerSource)
        case indeterminate
    }
    private enum OverrideRecoveryResult {
        case intact
        case excludedSource(HelperPowerSource)
        case indeterminateBeforeMutation
        case unverified
    }
    private enum StartupBinding {
        case bind(Peer, TimeInterval, Bool)
        case pristineIdle
        case migratedIdle(String)
        case detachedIdle(String)
        case terminalIdle(UUID, String)
        case recoveryRequired(String)
    }

    init(configuration: HelperServiceConfiguration, power: HelperPowerSystem,
         appliedStatePublish: AppliedStatePublisher? = nil,
         recoveryStoreFactory: ((String) -> RecoveryAuthorityStore?)? = nil,
         statusProjectionWriter: StatusProjectionDispatcher.Writer? = nil,
         monotonicNow: @escaping () -> TimeInterval = MonotonicClock.seconds,
         peerIsLive: @escaping (ls_peer_identity_t) -> Bool = { raw in
            var value = raw
            return ls_peer_identity_is_live(&value)
         }, peerPIDIsAbsent: @escaping (pid_t) -> Bool = HelperSessionAuthority.systemPeerPIDIsAbsent,
         bootIdentity: @escaping () -> String? = BootIdentity.current,
         timerStarter: @escaping HelperTimerStarter = HelperSessionAuthority.startSystemTimer,
         recoveryCoordinatorFactory: (() -> RecoveryCoordinator)? = nil,
         activationAllowed: Bool = true) {
        self.configuration = configuration; self.power = power
        self.activationAllowed = activationAllowed
        let resolvedStoreFactory: (String) -> RecoveryAuthorityStore? = recoveryStoreFactory ?? {
            RecoveryAuthorityStore(supportDirectory: $0)
        }
        let resolvedStatusProjectionWriter: StatusProjectionDispatcher.Writer = statusProjectionWriter ?? {
            task, configuration in
            HelperStatusStore.writeOutcome(task: task, path: configuration.statusPath)
        }
        self.recoveryStoreFactory = resolvedStoreFactory
        self.statusProjectionWriter = resolvedStatusProjectionWriter
        self.appliedStatePublish = appliedStatePublish ?? { state, store, transaction, mayCommit in
            store.publishApplied(state, transaction, mayCommit: mayCommit)
        }
        self.monotonicNow = monotonicNow
        self.peerIsLive = { peer in peerIsLive(peer.cValue) }
        self.peerPIDIsAbsent = peerPIDIsAbsent
        self.bootIdentity = bootIdentity
        self.timerStarter = timerStarter
        self.recoveryCoordinatorFactory = recoveryCoordinatorFactory ?? {
            RecoveryCoordinator(
                configuration: configuration,
                power: power,
                bootIdentity: bootIdentity,
                storeFactory: resolvedStoreFactory,
                statusProjectionWriter: resolvedStatusProjectionWriter
            )
        }
    }

    func prepareBeforeListening() -> HelperDaemonPreparation {
        guard CompatibilityPolicy.isQualified(systemBuild: configuration.qualifiedBuild) else {
#if DEBUG
            lastPreparationStage = "compatibility-rejected"
#endif
            return .transientFailure
        }
        guard activationAllowed else {
            // An OS update is a permanent compatibility boundary, not a crash.
            // Keep authenticated restore available without reconnecting an old
            // generation, starting a timer, or changing durable state at launch.
            recoveryRequired = true
#if DEBUG
            lastPreparationStage = "unqualified-build-recovery-listener"
#endif
            return .recoveryListenerOnly
        }
        // Startup may require a second transaction to bind a reconnectable
        // authority. Wake the projection-only worker after the complete
        // preparation boundary so it cannot take the shared root lock between
        // recovery and that binding transaction.
        defer {
            StatusProjectionDispatcher.hydrate(
                configuration: configuration,
                storeFactory: recoveryStoreFactory,
                writer: statusProjectionWriter
            )
        }
        let coordinator = recoveryCoordinatorFactory()
        let preparationAssessment = coordinator.recover(
            intent: .startup,
            allowReconnect: true,
            terminalReason: "helper-restart",
            hydrateStatusProjection: false
        )
#if DEBUG
        lastPreparationAssessment = preparationAssessment
        lastPreparationStage = "assessment"
#endif
        switch preparationAssessment {
        case .pristineIdle:
            return startTimerOnly() ? .ready : .transientFailure
        case .migratedIdle, .detachedIdle:
            return startTimerOnly() ? .ready : .transientFailure
        case let .terminalIdle(session, reason):
            hydrateTerminal(session: session, reason: reason)
            return startTimerOnly() ? .ready : .transientFailure
        case let .reconnectCandidate(state):
            // The coordinator has proved the private process-bound artifact and
            // owned power plus terminal/reservation non-membership. Listener
            // startup re-reads both ledgers, then proves the exact live peer
            // tuple and unexpired same-boot owner before exposing RECONNECT.
            guard let store = recoveryStoreFactory(configuration.supportDirectory) else {
#if DEBUG
                lastPreparationStage = "binding-store-unavailable"
#endif
                return .transientFailure
            }
            guard let binding = store.withTransaction({ transaction -> StartupBinding in
                      let spentBudget = store.recoveryBudgetRecord() == .valid(
                        RecoveryBudgetState(sessionID: state.sessionID, phase: .spent)
                      )
                      if state.isReconnectable,
                         let owner = state.owner,
                         let peer = Peer(owner: owner),
                         owner.bootID == self.bootIdentity(),
                         self.peerIsLive(peer),
                         let deadline = state.leaseExpiryMonotonic,
                         self.monotonicNow() < deadline,
                         self.privateAuthorityMatches(
                            expected: state,
                            peer: peer,
                            expiry: deadline,
                            store: store,
                            expectsRecoveryReservation: spentBudget
                         ),
                         self.ownedStateIsIntact(policy: state.powerPolicy),
                         self.monotonicNow() < deadline {
                          return .bind(peer, deadline, spentBudget)
                      }
                      let recovered = coordinator.recoverWithinTransaction(
                        store: store,
                        transaction: transaction,
                        intent: .startup,
                        allowReconnect: false,
                        terminalReason: "helper-restart"
                      )
                      switch recovered {
                      case .pristineIdle: return .pristineIdle
                      case let .migratedIdle(reason): return .migratedIdle(reason)
                      case let .detachedIdle(reason): return .detachedIdle(reason)
                      case let .terminalIdle(session, reason): return .terminalIdle(session, reason)
                      case .legacyRestoreOnly, .reconnectCandidate:
                          return .recoveryRequired("startup-recovery-incomplete")
                      case let .recoveryRequired(reason):
                          return .recoveryRequired(reason)
                      }
                  }) else {
#if DEBUG
                lastPreparationStage = "binding-lock-unavailable"
#endif
                return .transientFailure
            }
            switch binding {
            case let .bind(peer, deadline, spentBudget):
                activeSession = state.sessionID; activePeer = peer; activeConnection = nil; expiry = deadline
                activePowerPolicy = state.powerPolicy
                successfulOverrideRecoveries = spentBudget ? 1 : 0
                reconnectDeadline = min(deadline, monotonicNow() + Self.reconnectGrace)
            case .pristineIdle:
                activeSession = nil; activePeer = nil; activeConnection = nil; expiry = 0; reconnectDeadline = nil
            case .migratedIdle, .detachedIdle:
                activeSession = nil; activePeer = nil; activeConnection = nil; expiry = 0; reconnectDeadline = nil
            case let .terminalIdle(session, reason):
                activeSession = nil; activePeer = nil; activeConnection = nil; expiry = 0; reconnectDeadline = nil
                hydrateTerminal(session: session, reason: reason)
            case let .recoveryRequired(reason):
                recoveryRequired = true
                return persistedRecoveryStop(expectedReason: reason)
            }
            // Status is projection-only; the private state and exact peer tuple
            // remain the reconnect authority.
            if case .bind(_, _, _) = binding {
                projectStatus(state: "active", reason: "reconnect-pending", sessionID: state.sessionID)
            }
            return startTimerOnly() ? .ready : .transientFailure
        case .legacyRestoreOnly:
            recoveryRequired = true
            return .transientFailure
        case let .recoveryRequired(reason):
            recoveryRequired = true
            return persistedRecoveryStop(expectedReason: reason)
        }
    }

    private func hydrateTerminal(session: UUID, reason: String) {
        lastTerminalSession = session
        lastTerminalReason = reason
    }

    private func adoptDurableTerminalForActiveSession(
        store: RecoveryAuthorityStore
    ) -> (sessionID: UUID, reason: String)? {
        guard let sessionID = activeSession,
              store.appliedRecord() == .missing,
              store.recoveryBudgetRecord() == .absent,
              case let .valid(proof) = store.proofRecord(),
              proof.kind == .terminal,
              proof.sessionID == sessionID,
              case let .privateAuthority(terminalEntries, _) = store.ledger(
                RecoveryAuthorityStore.terminalBasename
              ),
              terminalEntries.last == sessionID
        else { return nil }

        activeSession = nil
        activeConnection = nil
        activePeer = nil
        reconnectDeadline = nil
        expiry = 0
        successfulOverrideRecoveries = 0
        rollbackRetry = nil
        recoveryRequired = false
        hydrateTerminal(session: sessionID, reason: proof.reason)
        return (sessionID, proof.reason)
    }

    private func persistedRecoveryStop(expectedReason: String) -> HelperDaemonPreparation {
        guard let store = recoveryStoreFactory(configuration.supportDirectory),
              let persisted = store.withTransaction({ _ -> Bool in
                  guard case let .valid(proof) = store.proofRecord() else { return false }
                  return (proof.kind == .recoveryRequired || proof.kind == .detachedTransitionPending)
                    && proof.reason == expectedReason
              })
        else { return .transientFailure }
        return persisted ? .recoveryListenerOnly : .transientFailure
    }

    private func startTimerOnly() -> Bool {
        guard timerToken == nil else { return false }
        guard let token = timerStarter({ [weak self] in self?.tick() }) else { return false }
        timerToken = token
        // A restart can bind a still-live session before creating the source.
        (token as? SessionReconciliationTimer)?.setMonitoring(activeSession != nil)
        return true
    }

    /// Recovery-only startup deliberately keeps no timer while its durable
    /// recovery fence is still active.  A successful detached RESTORE must
    /// cross back into the ordinary helper lifecycle before it may clear that
    /// fence: one normal reconciler owns lease expiry, peer death, reconnect,
    /// and power-drift checks for every later BEGIN.
    private func ensureNormalReconciliationTimer() -> Bool {
        timerToken != nil || startTimerOnly()
    }

    private static func startSystemTimer(_ handler: @escaping HelperTimerHandler) -> AnyObject? {
        SessionReconciliationTimer(handler: handler)
    }

    private static func systemPeerPIDIsAbsent(_ pid: pid_t) -> Bool {
        guard pid > 0 else { return false }
        var info = proc_bsdinfo()
        errno = 0
        // Include zombies. Missing identity, a reused PID, and a failed
        // kernel read are all weaker evidence than an explicit ESRCH.
        let count = proc_pidinfo(pid, PROC_PIDTBSDINFO, 1, &info, Int32(MemoryLayout<proc_bsdinfo>.size))
        return count <= 0 && errno == ESRCH
    }

    func handle(connection: UInt64, peer rawPeer: ls_peer_identity_t?, operation: UInt32, sessionID: UUID,
                powerPolicy: SessionPowerPolicy = .pluggedInOnly,
                beginPermitted: () -> Bool = { true }) -> AuthorityReply {
        lock.lock(); defer { lock.unlock() }
        // A malformed/unavailable tuple on another authenticated connection is
        // not evidence that the currently bound owner died. Only the helper
        // tick rechecks and terminalizes the original persisted owner.
        guard let peer = Peer(rawPeer), peer.euid == UInt32(configuration.expectedOwnerUID), peerIsLive(peer) else {
            return snapshot(result: 77, reason: "peer-process-unavailable", requested: sessionID)
        }
        if !activationAllowed,
           operation == UInt32(LS_OPERATION_BEGIN.rawValue)
            || operation == UInt32(LS_OPERATION_RECONNECT.rawValue)
            || operation == UInt32(LS_OPERATION_RENEW.rawValue) {
            return snapshot(result: 75, reason: "system-build-unqualified", requested: sessionID)
        }
        let beginOperation = operation == UInt32(LS_OPERATION_BEGIN.rawValue)
        let snapshotOperation = operation == UInt32(LS_OPERATION_SNAPSHOT.rawValue)
        let detachedRestoreOperation = operation == UInt32(LS_OPERATION_RESTORE.rawValue)
            && sessionID == Self.zeroUUID
        // A containment receipt is a hard mutation fence. Snapshot remains
        // responsive, and detached RESTORE can proceed only after exact
        // cleanup/extinction through the installed helper.
        if operation == UInt32(LS_OPERATION_RESTORE.rawValue) {
            guard sessionID == Self.zeroUUID else { return snapshot(result: 64, reason: "restore-session-forbidden", requested: sessionID) }
        } else if operation != UInt32(LS_OPERATION_SNAPSHOT.rawValue), sessionID == Self.zeroUUID {
            return snapshot(result: 64, reason: "zero-session-forbidden", requested: sessionID)
        }
        if beginOperation, !beginPermitted() { return withdrawnBeginReply(sessionID) }
        guard let store = recoveryStoreFactory(configuration.supportDirectory) else {
            if beginOperation, !beginPermitted() { return withdrawnBeginReply(sessionID) }
            registerAuthorityUnavailableIfActive()
            return snapshot(result: 75, reason: "unsafe-root-state-directory", requested: sessionID)
        }
        // Check exact extinction for an explicit RESTORE before entering the
        // root transaction. This attempt has no signal or power setter path.
        if detachedRestoreOperation {
            _ = RecoveryCoordinator.reconcileExtinctExpiredContainment(store: store)
        }
        guard !recoveryRequired || (snapshotOperation && activeSession != nil) || detachedRestoreOperation else {
            return snapshot(result: 75, reason: "recovery-required", requested: sessionID)
        }
        guard let reply = store.withTransaction({ transaction in
            // Copy the deadline before a RENEW can change the expiry or a
            // RECONNECT can clear its grace. Even the final native reads for
            // the reply can cross that deadline while this lock is held.
            let priorDeadline = self.sessionDeadline
            let response = self.handleLocked(
                connection: connection,
                peer: peer,
                operation: operation,
                sessionID: sessionID,
                powerPolicy: powerPolicy,
                beginPermitted: beginPermitted,
                store: store,
                transaction: transaction
            )
            guard response.result == 0, response.state == 1, self.activeSession == sessionID else { return response }
            // The reply is a second native observation. Do not discard a
            // competing edit seen after verification or during a renewal.
            let ac = response.acSleepMinutes == -1 ? nil : response.acSleepMinutes
            let battery = response.batterySleepMinutes == -1 ? nil : response.batterySleepMinutes
            if response.power != 0 && !response.sleepDisabled { self.confirmedActivation?.sawOverrideOff = true }
            if self.activePowerPolicy.selectedTimersAreZero(ac: ac, battery: battery) == false {
                if self.confirmedActivation?.observedDrift == nil {
                    self.confirmedActivation?.observedDrift = (ac, battery)
                }
                return self.restoreActive(reason: "drift", result: 75, store: store, transaction: transaction)
            }
            if self.monotonicNow() >= (beginOperation ? self.expiry : priorDeadline) {
                let reconnect = operation == UInt32(LS_OPERATION_RECONNECT.rawValue)
                return self.restoreActive(reason: reconnect ? "reconnect-expired" : "expired",
                                          result: 75, store: store, transaction: transaction)
            }
            return response
        }) else {
            if beginOperation, !beginPermitted() { return withdrawnBeginReply(sessionID) }
            registerAuthorityUnavailableIfActive()
            return snapshot(result: 75, reason: "root-state-lock-unavailable", requested: sessionID)
        }
        return reply
    }

    private func handleLocked(
        connection: UInt64,
        peer: Peer,
        operation: UInt32,
        sessionID: UUID,
        powerPolicy: SessionPowerPolicy,
        beginPermitted: () -> Bool,
        store: RecoveryAuthorityStore,
        transaction: VerifiedRootStateDirectory.Transaction
    ) -> AuthorityReply {
        if operation == UInt32(LS_OPERATION_BEGIN.rawValue), !beginPermitted() {
            return withdrawnBeginReply(sessionID)
        }
        if store.containmentReceiptRecord() != .absent {
            recoveryRequired = true
            let replySession = operation == UInt32(LS_OPERATION_RESTORE.rawValue) ? activeSession ?? sessionID : sessionID
            return snapshot(result: 75, reason: "containment-pending", requested: replySession)
        }
        // Administrator recovery can terminalize the durable generation while
        // this helper process still has its former owner cached in memory.
        // Adopt only the complete private terminal proof; never re-enter power
        // rollback after that proof has already removed the applied authority.
        if let terminal = adoptDurableTerminalForActiveSession(store: store) {
            let replySession = operation == UInt32(LS_OPERATION_RESTORE.rawValue) ? terminal.sessionID : sessionID
            return snapshot(result: 75, reason: terminal.reason, requested: replySession)
        }
        switch operation {
        case UInt32(LS_OPERATION_BEGIN.rawValue):
            return begin(connection: connection, peer: peer, sessionID: sessionID, powerPolicy: powerPolicy,
                         beginPermitted: beginPermitted, store: store, transaction: transaction)
        case UInt32(LS_OPERATION_RECONNECT.rawValue):
            return reconnect(connection: connection, peer: peer, sessionID: sessionID, store: store, transaction: transaction)
        case UInt32(LS_OPERATION_RENEW.rawValue):
            return renew(connection: connection, peer: peer, sessionID: sessionID, store: store, transaction: transaction)
        case UInt32(LS_OPERATION_END.rawValue):
            return end(connection: connection, peer: peer, sessionID: sessionID, reason: "user-end", store: store, transaction: transaction)
        case UInt32(LS_OPERATION_SNAPSHOT.rawValue):
            guard activeSession == nil || (activeConnection == connection && activePeer == peer) else {
                return snapshot(result: 77, reason: "second-connection", requested: sessionID)
            }
            guard activeSession == nil || activeSession == sessionID else {
                return snapshot(result: 78, reason: "protocol-session-mismatch", requested: sessionID)
            }
            guard let activeSession, let activePeer else {
                guard self.activeSession == nil, self.activePeer == nil, verifiedIdleAuthority(store: store) else {
                    return unverifiedIdleReply(sessionID)
                }
                return snapshot(result: 0, reason: "idle", requested: sessionID)
            }
            guard privateAuthorityMatches(
                expectedSession: activeSession,
                peer: activePeer,
                expiry: expiry,
                store: store
            ) else {
                return restoreActive(
                    reason: "snapshot-authority-mismatch",
                    result: 75,
                    store: store,
                    transaction: transaction
                )
            }
            switch nativePowerObservation() {
            case .intact:
                return snapshot(result: 0, reason: "verified", requested: sessionID)
            case .excludedSource(let source):
                return restoreActive(reason: excludedSourceReason(source), result: 75, store: store, transaction: transaction)
            case .indeterminate:
                return snapshot(result: 0, reason: "native-state-indeterminate", requested: sessionID)
            case .overrideLost, .timerDrift:
                return restoreActive(reason: "snapshot-authority-mismatch", result: 75, store: store, transaction: transaction)
            }
        case UInt32(LS_OPERATION_RESTORE.rawValue):
            if activeSession == nil {
                return restoreDetachedState(store: store, transaction: transaction)
            }
            return restore(connection: connection, peer: peer, store: store, transaction: transaction)
        default:
            return snapshot(result: 64, reason: "unknown-operation", requested: sessionID)
        }
    }

    /// Fixture-only compatibility entry point. Production reaches the overload
    /// above exclusively through the bridge's authenticated capture path.
    func handle(connection: UInt64, operation: UInt32, sessionID: UUID,
                powerPolicy: SessionPowerPolicy = .pluggedInOnly,
                beginPermitted: () -> Bool = { true }) -> AuthorityReply {
        var peer = ls_peer_identity_t()
        guard ls_peer_identity_for_current_process(&peer) else {
            return AuthorityReply(result: 75, reason: "peer-process-invalid", sessionID: sessionID,
                                  expiryMonotonic: 0, state: 2, power: 0, sleepDisabled: false, acSleepMinutes: -1)
        }
        return handle(connection: connection, peer: peer, operation: operation, sessionID: sessionID,
                      powerPolicy: powerPolicy, beginPermitted: beginPermitted)
    }

    func connectionInvalidated(_ connection: UInt64) {
        lock.lock(); defer { lock.unlock() }
        guard activeConnection == connection else { return }
        guard let store = recoveryStoreFactory(configuration.supportDirectory),
              store.withTransaction({ _ in
                  guard let session = self.activeSession,
                        let peer = self.activePeer,
                        self.privateAuthorityMatches(expectedSession: session, peer: peer, expiry: self.expiry, store: store)
                  else { return false }
                  return true
              }) == true
        else {
            registerAuthorityUnavailableIfActive()
            return
        }
        activeConnection = nil
        // Do not renew or extend. The original lease remains the hard upper
        // bound while the exact process gets one short reconnect opportunity.
        reconnectDeadline = min(expiry, monotonicNow() + Self.reconnectGrace)
    }

    private enum BeginWithdrawal: Error { case withdrawn }
    private static let beginWithdrawnReason = "begin-withdrawn"

    private func withdrawnBeginReply(_ sessionID: UUID) -> AuthorityReply {
        snapshot(result: ECANCELED, reason: Self.beginWithdrawnReason, requested: sessionID)
    }

    private func begin(
        connection: UInt64,
        peer: Peer,
        sessionID: UUID,
        powerPolicy: SessionPowerPolicy,
        beginPermitted: () -> Bool,
        store: RecoveryAuthorityStore,
        transaction: VerifiedRootStateDirectory.Transaction
    ) -> AuthorityReply {
        guard activeSession == nil, activeConnection == nil else { return snapshot(result: 77, reason: "second-session", requested: sessionID) }
        // BEGIN is never allowed to create root power authority unless the
        // normal reconciliation lifecycle is already alive.  This is defense
        // in depth for recovery-listener-only processes and direct bridge
        // entrypoints that bypass daemon preparation in fixtures.
        guard timerToken != nil else {
            guard beginPermitted() else { return withdrawnBeginReply(sessionID) }
            recoveryRequired = true
            guard store.markRecoveryRequired("reconciliation-timer-unavailable", transaction).isVerified,
                  projectStatus(
                    state: "recovery-required",
                    reason: "reconciliation-timer-unavailable",
                    sessionID: nil,
                    store: store,
                    transaction: transaction
                  )
            else {
                return snapshot(result: 75, reason: "recovery-proof-unverified", requested: sessionID)
            }
            return snapshot(result: 75, reason: "reconciliation-timer-unavailable", requested: sessionID)
        }
        // A lower bridge ID belongs to an earlier connection in this helper
        // process and can never start a new generation after being superseded.
        guard connection >= connectionHighWatermark else { return snapshot(result: 77, reason: "connection-replay", requested: sessionID) }
        guard verifiedIdleAuthority(store: store, excluding: sessionID) else {
            guard beginPermitted() else { return withdrawnBeginReply(sessionID) }
            lastTerminalSession = sessionID; lastTerminalReason = "replay-or-durability-denial"
            projectStatus(state: "terminal", reason: lastTerminalReason, sessionID: sessionID,
                          store: store, transaction: transaction)
            return snapshot(result: 79, reason: "replay-or-durability-denial", requested: sessionID)
        }
        guard policyAllows(power.powerSource(), policy: powerPolicy), power.sleepDisabled() == false else {
            return snapshot(result: 74, reason: "preflight-failed", requested: sessionID)
        }
        // Recovery requires a readable AC timer before restoring the global
        // override, even when this generation owns only the battery timer.
        let (observedAC, originalBattery) = powerPolicy.onBattery
            ? power.sleepTimers() : (power.acSleepMinutes(), nil)
        let originalAC = powerPolicy.pluggedIn ? observedAC : nil
        guard validTimerBaseline(observedAC),
              (!powerPolicy.onBattery || validTimerBaseline(originalBattery))
        else { return snapshot(result: 74, reason: "preflight-failed", requested: sessionID) }
        guard let boot = bootIdentity() else { return snapshot(result: 74, reason: "boot-identity-unavailable", requested: sessionID) }
        let deadline = monotonicNow() + Self.leaseLifetime
        let owner = AppliedState.Owner(pid: peer.pid, startSeconds: peer.startSeconds,
                                       startMicroseconds: peer.startMicroseconds, asid: peer.asid,
                                       euid: peer.euid, bootID: boot)
        // The complete owner tuple and original lease are durable before the
        // first power mutation, so restart/reconnect cannot adopt another PID.
        let state = AppliedState.currentAuthority(
            sessionID: sessionID,
            changedSleepDisabled: true,
            changedACSleep: powerPolicy.pluggedIn && originalAC != 0,
            originalACSleep: originalAC,
            changedBatterySleep: powerPolicy.onBattery && originalBattery != 0,
            originalBatterySleep: originalBattery,
            powerPolicy: powerPolicy,
            owner: owner,
            leaseExpiryMonotonic: deadline
        )
        // The process tuple was checked before waiting for RootStateLock. Check
        // it again while the transaction is held so a peer that exits during
        // the wait can never publish authority or reach a power mutation.
        guard peerIsLive(peer) else {
            return snapshot(result: 77, reason: "peer-process-unavailable", requested: sessionID)
        }
        guard beginPermitted() else { return withdrawnBeginReply(sessionID) }
        let publication = appliedStatePublish(state, store, transaction, beginPermitted)
        if case .notPublished(.withdrawn) = publication { return withdrawnBeginReply(sessionID) }
        func closeWithoutWritingPower(_ reason: String, result: Int32) -> AuthorityReply {
            let outcome = recoveryCoordinatorFactory().closeActivationWithoutWritingPower(
                state, store: store, transaction: transaction, reason: reason
            )
            if case let .terminalIdle(completed, cause) = outcome {
                return completeActiveRestore(session: completed, reason: cause, result: result)
            }
            let cause: String
            if case let .recoveryRequired(failure) = outcome { cause = failure }
            else { cause = "active-proof-conflict" }
            if activeSession != nil {
                registerRollbackFailure(reason: cause, kind: .mutationUncertain, publishStatus: false)
            } else {
                recoveryRequired = true
            }
            return snapshot(result: 75, reason: cause, requested: sessionID)
        }
        guard store.appliedRecord() == .privateAuthority(state) else {
            recoveryRequired = !verifiedIdleAuthority(store: store)
            return snapshot(result: 70, reason: "activation-publication-failed", requested: sessionID)
        }
        guard publication.isVerified else {
            return closeWithoutWritingPower("activation-publication-failed", result: 70)
        }
        // Once the private applied authority is durable, every failure follows
        // the one coordinator ordering: terminal -> restore -> proof -> remove.
        activeSession = sessionID; activeConnection = connection; activePeer = peer
        activePowerPolicy = powerPolicy
        connectionHighWatermark = max(connectionHighWatermark, connection)
        expiry = deadline; reconnectDeadline = nil; successfulOverrideRecoveries = 0

        func rollbackWithdrawnBegin() -> AuthorityReply {
            restoreActive(reason: Self.beginWithdrawnReason, result: ECANCELED, store: store, transaction: transaction)
        }
        var activationMutationIndeterminate = false
        var expectedAC = originalAC
        var expectedBattery = originalBattery
        var changedBeforeSetter = false
        func mayApply() -> Bool {
            // The baseline can change while the intent or the suspended
            // child's receipt is being persisted. Do not overwrite an edit
            // or adopt somebody else's transition to zero or override-on.
            let timers = power.sleepTimers()
            guard (!powerPolicy.pluggedIn || timers.ac == expectedAC),
                  (!powerPolicy.onBattery || timers.battery == expectedBattery),
                  power.sleepDisabled() == false
            else {
                changedBeforeSetter = true
                return false
            }
            return policyAllows(power.powerSource(), policy: powerPolicy)
                && peerIsLive(peer) && monotonicNow() < deadline && beginPermitted()
        }
        do {
            try withContainmentReceipt(store: store, transaction: transaction, beforeResume: mayApply) {
                if state.changedACSleep {
                    guard mayApply() else { throw BeginWithdrawal.withdrawn }
                    try power.setACSleepMinutes(0)
                    expectedAC = 0
                }
                if state.changedBatterySleep {
                    guard mayApply() else { throw BeginWithdrawal.withdrawn }
                    try power.setBatterySleepMinutes(0)
                    expectedBattery = 0
                }
                guard mayApply() else { throw BeginWithdrawal.withdrawn }
                try power.setSleepDisabled(true)
            }
        } catch BeginWithdrawal.withdrawn where !changedBeforeSetter {
            if expectedAC == originalAC && expectedBattery == originalBattery {
                return closeWithoutWritingPower(Self.beginWithdrawnReason, result: ECANCELED)
            }
            return rollbackWithdrawnBegin()
        } catch HelperPowerMutationError.containmentPending {
            recoveryRequired = true
            return snapshot(result: 75, reason: "containment-pending", requested: sessionID)
        } catch {
            // A contained runner failure may arrive after pmset has committed.
            // Reconcile once from native truth; do not issue another setter.
            activationMutationIndeterminate = true
        }
        if changedBeforeSetter {
            return closeWithoutWritingPower("activation-verification-failed", result: 70)
        }
        guard beginPermitted() else { return rollbackWithdrawnBegin() }
        let verifiedPower = nativePowerObservation()
        guard beginPermitted() else { return rollbackWithdrawnBegin() }
        guard verifiedPower == .intact else {
            return restoreActive(
                reason: activationMutationIndeterminate ? "activation-indeterminate" : "activation-verification-failed",
                result: 70,
                store: store,
                transaction: transaction
            )
        }
        if !activationMutationIndeterminate {
            confirmedActivation = ConfirmedActivation(state: state)
        }
        projectStatus(state: "active", reason: activationMutationIndeterminate ? "verified-after-indeterminate-runner" : "verified",
                      sessionID: sessionID, store: store, transaction: transaction)
        let reply = snapshot(result: 0, reason: "verified", requested: sessionID)
        guard beginPermitted() else { return rollbackWithdrawnBegin() }
        return reply
    }

    private func reconnect(
        connection: UInt64,
        peer: Peer,
        sessionID: UUID,
        store: RecoveryAuthorityStore,
        transaction: VerifiedRootStateDirectory.Transaction
    ) -> AuthorityReply {
        // An authenticated but different exact-code process is not authority
        // to terminate a live owner. Reject it and preserve the original
        // deadline; only the original owner/liveness or durable safety facts
        // below can terminalize this generation.
        guard activeSession == sessionID, activePeer == peer else {
            return snapshot(result: 77, reason: "reconnect-peer-mismatch", requested: sessionID)
        }
        guard activeConnection == connection || connection > connectionHighWatermark else {
            return snapshot(result: 77, reason: "reconnect-connection-replay", requested: sessionID)
        }
        // XPC invalidation is cross-connection ordered. The exact live owner
        // may prove an authenticated same-process replacement before the old
        // connection's invalidation arrives. That atomic rebind has no grace
        // dependency and keeps the original expiry; all other tuples reject.
        guard monotonicNow() < sessionDeadline else {
            return restoreActive(reason: "reconnect-expired", result: 75, store: store, transaction: transaction)
        }
        guard privateAuthorityMatches(expectedSession: sessionID, peer: peer, expiry: expiry, store: store) else {
            return restoreActive(reason: "reconnect-state-mismatch", result: 75, store: store, transaction: transaction)
        }
        switch nativePowerObservation() {
        case .intact: break
        case .excludedSource(let source):
            return restoreActive(reason: excludedSourceReason(source), result: 75, store: store, transaction: transaction)
        case .overrideLost, .timerDrift:
            return restoreActive(reason: "reconnect-power-unsafe", result: 75, store: store, transaction: transaction)
        case .indeterminate:
            return snapshot(result: 0, reason: "native-state-indeterminate", requested: sessionID)
        }
        guard monotonicNow() < sessionDeadline else {
            return restoreActive(reason: "reconnect-expired", result: 75, store: store, transaction: transaction)
        }
        projectStatus(state: "active", reason: "reconnected", sessionID: sessionID,
                      store: store, transaction: transaction)
        activeConnection = connection; connectionHighWatermark = connection; reconnectDeadline = nil
        return snapshot(result: 0, reason: "reconnected", requested: sessionID)
    }

    private func renew(
        connection: UInt64,
        peer: Peer,
        sessionID: UUID,
        store: RecoveryAuthorityStore,
        transaction: VerifiedRootStateDirectory.Transaction
    ) -> AuthorityReply {
        guard activeConnection == connection, activePeer == peer else { return snapshot(result: 77, reason: "connection-mismatch", requested: sessionID) }
        guard activeSession == sessionID else { return snapshot(result: 78, reason: "stale-renewal", requested: sessionID) }
        guard monotonicNow() < expiry else { return restoreActive(reason: "expired", result: 75, store: store, transaction: transaction) }
        guard privateAuthorityMatches(expectedSession: sessionID, peer: peer, expiry: expiry, store: store) else {
            return restoreActive(reason: "renewal-authority-mismatch", result: 75, store: store, transaction: transaction)
        }
        switch nativePowerObservation() {
        case .intact: break
        case .excludedSource(let source):
            return restoreActive(reason: excludedSourceReason(source), result: 75, store: store, transaction: transaction)
        case .indeterminate:
            // The existing helper-chosen expiry remains the hard upper bound.
            return snapshot(result: 0, reason: NoAdvanceRenewalReason.nativeStateIndeterminate.rawValue, requested: sessionID)
        case .overrideLost where successfulOverrideRecoveries == 0:
            // The exact connected owner and its unused budget were verified
            // above. RENEW can arrive just before the safety timer. Leave
            // that timer as the sole path that may recheck and correct the
            // override. No setter, status write, reservation or lease advance.
            return snapshot(result: 0, reason: NoAdvanceRenewalReason.overrideCheckPending.rawValue,
                            requested: sessionID)
        case .overrideLost, .timerDrift:
            return restoreActive(reason: "drift", result: 75, store: store, transaction: transaction)
        }
        let observedAt = monotonicNow()
        guard observedAt < expiry else {
            return restoreActive(reason: "expired", result: 75, store: store, transaction: transaction)
        }
        let renewedExpiry = observedAt + Self.leaseLifetime
        guard persistRenewedExpiry(sessionID: sessionID, peer: peer, renewedExpiry: renewedExpiry, store: store, transaction: transaction) else {
            let reason = monotonicNow() >= expiry ? "expired" : "renewal-publication-failed"
            return restoreActive(reason: reason, result: 75, store: store, transaction: transaction)
        }
        expiry = renewedExpiry
        return snapshot(result: 0, reason: successfulOverrideRecoveries == 0 ? "verified" : "override-recovered", requested: sessionID)
    }

    private func end(
        connection: UInt64,
        peer: Peer,
        sessionID: UUID,
        reason: String,
        store: RecoveryAuthorityStore,
        transaction: VerifiedRootStateDirectory.Transaction
    ) -> AuthorityReply {
        // A withdrawn message can be behind this END on another connection.
        // Its closed pipe prevents a later start. Prove current idle under
        // the root lock before returning evidence for the requested UUID.
        if activeSession == nil {
            guard activePeer == nil, verifiedIdleAuthority(store: store) else { return unverifiedIdleReply(sessionID) }
            return snapshot(result: 78, reason: "no-active-session", requested: sessionID)
        }
        guard activeSession == sessionID else { return snapshot(result: 78, reason: "protocol-session-mismatch", requested: sessionID) }
        guard activePeer == peer else { return snapshot(result: 77, reason: "terminal-peer-mismatch", requested: sessionID) }
        guard activeConnection == connection || connection > connectionHighWatermark else {
            return snapshot(result: 77, reason: "terminal-connection-replay", requested: sessionID)
        }
        return restoreActive(reason: reason, store: store, transaction: transaction)
    }

    private func restore(
        connection: UInt64,
        peer: Peer,
        store: RecoveryAuthorityStore,
        transaction: VerifiedRootStateDirectory.Transaction
    ) -> AuthorityReply {
        guard let activeSession else {
            return restoreActive(reason: "peer-restore", store: store, transaction: transaction)
        }
        guard let activePeer else {
            return snapshot(result: 77, reason: "terminal-peer-mismatch", requested: activeSession)
        }
        let samePeer = activePeer == peer
        let containmentProof = RecoveryProof.containmentExtinguished
        if !samePeer {
            guard monotonicNow() >= expiry,
                  !peerIsLive(activePeer),
                  store.proofRecord() == .valid(containmentProof)
            else { return snapshot(result: 77, reason: "terminal-peer-mismatch", requested: activeSession) }
        }
        guard connection > connectionHighWatermark || (samePeer && activeConnection == connection) else {
            return snapshot(result: 77, reason: "terminal-connection-replay", requested: activeSession)
        }
        if !samePeer, !peerPIDIsAbsent(activePeer.pid) {
            return snapshot(result: 75, reason: containmentProof.reason, requested: Self.zeroUUID)
        }
        if let outcome = verifyCompletedRollback(
            session: activeSession, peer: activePeer, reason: rollbackRetry?.reason ?? "peer-restore",
            store: store, transaction: transaction
        ) {
            if case let .terminalIdle(session, reason) = outcome {
                return completeActiveRestore(session: session, reason: reason, result: 0)
            }
            recoveryRequired = true
            if case let .recoveryRequired(reason) = outcome {
                return snapshot(result: 75, reason: reason, requested: Self.zeroUUID)
            }
            return snapshot(result: 75, reason: "rollback-unverified", requested: Self.zeroUUID)
        }
        // A relaunched app may verify a finished rollback. It cannot take
        // ownership of the old session or reach its ordinary setter path.
        guard samePeer else {
            return snapshot(result: 75, reason: containmentProof.reason, requested: Self.zeroUUID)
        }
        return restoreActive(reason: "peer-restore", store: store, transaction: transaction)
    }

    private func verifyCompletedRollback(
        session: UUID, peer: Peer, reason: String,
        store: RecoveryAuthorityStore, transaction: VerifiedRootStateDirectory.Transaction
    ) -> RecoveryAssessment? {
        recoveryCoordinatorFactory().finishVerifiedRollback(
            store: store,
            transaction: transaction,
            terminalReason: reason,
            activeSession: session,
            matchingActiveState: { state in
                guard let boot = self.bootIdentity() else { return false }
                return state.owner == peer.owner(bootID: boot)
                    && state.leaseExpiryMonotonic == self.expiry
                    && state.powerPolicy == self.activePowerPolicy
            }
        )
    }

    private func tick() {
        lock.lock(); defer { lock.unlock() }
        guard let session = activeSession else { return }
        // The retry latch is deliberately checked before store construction and
        // before RootStateLock. Pending and exhausted ticks are true no-ops.
        if let retry = rollbackRetry {
            guard retry.attempts < Self.rollbackAttemptLimit,
                  monotonicNow() >= retry.nextAttempt else { return }
        }
        tickStoreAttempts += 1
        guard let store = recoveryStoreFactory(configuration.supportDirectory) else {
            registerRollbackFailure(
                reason: rollbackRetry?.reason ?? "authority-unavailable",
                kind: .noPowerMutationAttempted,
                publishStatus: false
            )
            return
        }
        if case .mutationUncertain? = rollbackRetry?.kind {
            recoveryCoordinatorFactory().verifyTerminalContainment(store: store, allowExitedChildReap: true)
        }
        guard store.withTransaction({ transaction in
            self.tickLocked(session: session, store: store, transaction: transaction)
            return true
        }) == true else {
            registerRollbackFailure(
                reason: rollbackRetry?.reason ?? "authority-unavailable",
                kind: .noPowerMutationAttempted,
                publishStatus: false
            )
            return
        }
    }

    private func tickLocked(
        session: UUID,
        store: RecoveryAuthorityStore,
        transaction: VerifiedRootStateDirectory.Transaction
    ) {
        let revalidatingNoMutationRetry: Bool
        if let retry = rollbackRetry {
            switch retry.kind {
            case .noPowerMutationAttempted:
                // The exact terminal ledger proves no power mutation was
                // attempted before this retry. Retain that capability until the
                // authority and native state are both revalidated: a prior
                // pre-terminal failure may have published recovery-required
                // proof that only RecoveryCoordinator may consume on retry.
                revalidatingNoMutationRetry = true
            case .mutationUncertain:
                // Cleanup can finish after END or expiry returned. Retry only
                // verification, never a setter, for this exact cached owner.
                if let peer = activePeer,
                   case let .terminalIdle(completed, reason)? = verifyCompletedRollback(
                       session: session, peer: peer, reason: retry.reason,
                       store: store, transaction: transaction
                   ) {
                    _ = completeActiveRestore(session: completed, reason: reason, result: 0)
                    return
                }
                registerRollbackFailure(reason: retry.reason, kind: retry.kind, publishStatus: false)
                return
            }
        } else {
            revalidatingNoMutationRetry = false
        }
        guard let activePeer else {
            _ = restoreActive(reason: "peer-process-invalid", store: store, transaction: transaction)
            return
        }
        // Classify an unsolicited owner death before the composite private
        // authority predicate folds peer liveness into a generic state
        // mismatch. Recheck after a failed predicate to close the race where
        // the peer exits between this observation and the predicate's own
        // liveness fence.
        guard peerIsLive(activePeer) else {
            _ = restoreActive(reason: "peer-process-invalid", store: store, transaction: transaction)
            return
        }
        guard privateAuthorityMatches(expectedSession: session, peer: activePeer, expiry: expiry, store: store) else {
            let reason = peerIsLive(activePeer) ? "invalid-applied-state" : "peer-process-invalid"
            _ = restoreActive(reason: reason, store: store, transaction: transaction)
            return
        }
        if monotonicNow() >= expiry {
            _ = restoreActive(reason: "expired", store: store, transaction: transaction)
            return
        }
        guard peerIsLive(activePeer) else {
            _ = restoreActive(reason: "peer-process-invalid", store: store, transaction: transaction)
            return
        }
        let observation = nativePowerObservation()
        let observedAt = monotonicNow()
        guard observedAt < sessionDeadline else {
            _ = restoreActive(reason: observedAt >= expiry ? "expired" : "reconnect-expired",
                              store: store, transaction: transaction)
            return
        }
        switch observation {
        case .intact:
            if revalidatingNoMutationRetry { clearNoMutationRetryAfterExactRevalidation() }
        case .excludedSource(let source):
            _ = restoreActive(reason: excludedSourceReason(source), store: store, transaction: transaction)
        case .timerDrift:
            // A positive timer is an external edit, never a lost override to
            // re-enable. Preserve that first observation through rollback.
            _ = restoreActive(reason: "drift", store: store, transaction: transaction)
        case .overrideLost:
            // A disconnected transport never spends the repair budget.
            guard activeConnection != nil else {
                _ = restoreActive(reason: "reconnect-power-drift", store: store, transaction: transaction)
                return
            }
            // Verify fresh native state before consuming the repair budget.
            let outcome = verifyOrRecoverOwnedState(
                sessionID: session,
                peer: activePeer,
                store: store,
                transaction: transaction
            )
            guard monotonicNow() < expiry else {
                _ = restoreActive(reason: "expired", store: store, transaction: transaction)
                return
            }
            switch outcome {
            case .intact:
                if revalidatingNoMutationRetry { clearNoMutationRetryAfterExactRevalidation() }
            case .excludedSource(let source):
                _ = restoreActive(reason: excludedSourceReason(source), store: store, transaction: transaction)
            case .indeterminateBeforeMutation:
                return
            case .unverified:
                _ = restoreActive(reason: "drift", store: store, transaction: transaction)
            }
        case .indeterminate:
            return
        }
    }

    private func clearNoMutationRetryAfterExactRevalidation() {
        guard let retry = rollbackRetry,
              case .noPowerMutationAttempted = retry.kind
        else { return }
        rollbackRetry = nil
        recoveryRequired = false
    }

    private func ownedStateIsIntact(policy: SessionPowerPolicy? = nil) -> Bool {
        nativePowerObservation(policy: policy) == .intact
    }

    private func policyAllows(_ source: HelperPowerSource, policy: SessionPowerPolicy? = nil) -> Bool {
        let selected = policy ?? activePowerPolicy
        switch source {
        case .ac: return selected.pluggedIn
        case .battery: return selected.onBattery
        case .unknown: return false
        }
    }

    private func excludedSourceReason(_ source: HelperPowerSource) -> String {
        source == .battery ? "ac-disconnect" : "power-source-excluded"
    }

    private func validTimerBaseline(_ value: Int?) -> Bool {
        value.map { (0...1_440).contains($0) } == true
    }

    private func nativePowerObservation(policy: SessionPowerPolicy? = nil) -> NativePowerObservation {
        let source = power.powerSource()
        guard source != .unknown else { return .indeterminate }
        guard policyAllows(source, policy: policy) else { return .excludedSource(source) }
        guard let disabled = power.sleepDisabled() else { return .indeterminate }
        let selected = policy ?? activePowerPolicy
        let timers: (ac: Int?, battery: Int?)
        switch selected {
        case .pluggedInOnly: timers = (power.acSleepMinutes(), nil)
        case .batteryOnly: timers = (nil, power.batterySleepMinutes())
        default: timers = power.sleepTimers()
        }
        if !disabled { confirmedActivation?.sawOverrideOff = true }
        guard let zero = selected.selectedTimersAreZero(ac: timers.ac, battery: timers.battery) else {
            return .indeterminate
        }
        guard zero else {
            if confirmedActivation?.observedDrift == nil { confirmedActivation?.observedDrift = timers }
            return .timerDrift
        }
        return disabled ? .intact : .overrideLost
    }

    private func persistRenewedExpiry(
        sessionID: UUID,
        peer: Peer,
        renewedExpiry: TimeInterval,
        store: RecoveryAuthorityStore,
        transaction: VerifiedRootStateDirectory.Transaction
    ) -> Bool {
        guard case let .privateAuthority(current) = store.appliedRecord(),
              privateAuthorityMatches(expected: current, peer: peer, expiry: expiry, store: store),
              current.sessionID == sessionID
        else { return false }
        guard let renewed = current.replacingLeaseExpiry(renewedExpiry) else { return false }
        let publication = appliedStatePublish(renewed, store, transaction) {
            self.peerIsLive(peer) && self.monotonicNow() < self.expiry
        }
        guard publication.isVerified,
              privateAuthorityMatches(expected: renewed, peer: peer, expiry: renewedExpiry, store: store)
        else { return false }
        // Follow a verified rename even if the old lease expired during it.
        // The caller must then stop this exact generation without renewing it.
        if confirmedActivation?.state == current { confirmedActivation?.state = renewed }
        guard monotonicNow() < expiry else { return false }
        projectStatus(state: "active", reason: "renewed", sessionID: sessionID,
                      store: store, transaction: transaction)
        return true
    }

    /// The runner may return only after this exact transaction has accepted a
    /// root-private receipt.  The receipt itself becomes the cross-restart
    /// mutation fence; this closure never opens a nested RootStateLock.
    private func withContainmentReceipt<T>(
        store: RecoveryAuthorityStore,
        transaction: VerifiedRootStateDirectory.Transaction,
        beforeResume: () -> Bool = { true },
        _ body: () throws -> T
    ) rethrows -> T {
        try ContainedProcessRunner.withContainmentReceiptSink({ receipt in
            store.publishInitialContainmentReceipt(receipt, transaction)
        }, replace: { current, next in
            store.advanceContainmentReceipt(expected: current, next: next, transaction)
        }, release: { receipt in
            store.removeContainmentReceipt(expected: receipt, transaction) == .removed
        }, onAccepted: {
            transaction.afterUnlock {
                RecoveryCoordinator.scheduleContainmentCleanup(configuration: self.configuration)
            }
        }, beforeResume: beforeResume, body)
    }

    /// The public file is a status projection, never authority.  The dirty
    /// task is persisted before asynchronous I/O so a failed write cannot be
    /// mistaken for convergence or delay the caller's root transaction.
    @discardableResult
    private func projectStatus(
        state: String,
        reason: String,
        sessionID: UUID?,
        store: RecoveryAuthorityStore,
        transaction: VerifiedRootStateDirectory.Transaction,
        markRecoveryRequiredOnFailure: Bool = true
    ) -> Bool {
        guard StatusProjectionDispatcher.enqueue(state: state, reason: reason, sessionID: sessionID,
                                                 store: store, transaction: transaction, configuration: configuration,
                                                 storeFactory: recoveryStoreFactory,
                                                 writer: statusProjectionWriter) else {
            // A public write may fail later, but failure to persist the dirty
            // intent is an authority failure now and must not be silent.
            // Detached RESTORE has a stronger, typed retry fence that retains
            // the exact safe-idle/terminal authority class. Its caller must be
            // allowed to publish that proof before this helper returns.
            if markRecoveryRequiredOnFailure {
                _ = store.markRecoveryRequired("status-projection-enqueue-failed", transaction)
            }
            return false
        }
        return true
    }

    @discardableResult
    private func projectStatus(state: String, reason: String, sessionID: UUID?) -> Bool {
        guard let store = recoveryStoreFactory(configuration.supportDirectory) else { return false }
        return store.withTransaction { transaction in
            projectStatus(state: state, reason: reason, sessionID: sessionID, store: store, transaction: transaction)
        } ?? false
    }

    private func verifyOrRecoverOwnedState(
        sessionID: UUID,
        peer: Peer,
        store: RecoveryAuthorityStore,
        transaction: VerifiedRootStateDirectory.Transaction
    ) -> OverrideRecoveryResult {
        switch nativePowerObservation() {
        case .intact: return .intact
        case .excludedSource(let source): return .excludedSource(source)
        case .indeterminate: return .indeterminateBeforeMutation
        case .timerDrift: return .unverified
        case .overrideLost: break
        }
        guard successfulOverrideRecoveries == 0,
              privateAuthorityMatches(expectedSession: sessionID, peer: peer, expiry: expiry, store: store),
              store.recoveryBudgetRecord() == .absent,
              monotonicNow() < expiry,
              store.recordTerminal(
                sessionID,
                into: RecoveryAuthorityStore.reservationBasename,
                transaction: transaction
              ).isVerified,
              store.publishRecoveryBudget(
                RecoveryBudgetState(sessionID: sessionID, phase: .reserved),
                transaction
              ).isVerified,
              privateAuthorityMatches(
                expectedSession: sessionID,
                peer: peer,
                expiry: expiry,
                store: store,
                expectsRecoveryReservation: true
              )
        else { return .unverified }
        // Reserving the single correction and preparing the suspended child
        // both involve disk I/O. A stalled helper must not wake an expired
        // session or apply an override on behalf of a process that exited.
        func mayCorrect() -> Bool {
            peerIsLive(peer) && monotonicNow() < expiry
                && nativePowerObservation() == .overrideLost
                && peerIsLive(peer) && monotonicNow() < expiry
        }
        guard mayCorrect() else { return .unverified }
        let reason: String
        do {
            try withContainmentReceipt(store: store, transaction: transaction, beforeResume: mayCorrect) {
                try power.setSleepDisabled(true)
            }
            reason = "override-recovered"
        } catch HelperPowerMutationError.containmentPending {
            recoveryRequired = true
            return .unverified
        } catch {
            // A contained runner timeout, truncation, or containment failure
            // cannot prove that pmset did not commit.  Never issue a second
            // setter: accept this one attempt only when a fresh exact native
            // observation proves the requested owned postcondition.
            reason = "override-recovered-after-indeterminate-runner"
        }
        let after = nativePowerObservation()
        if case .excludedSource(let source) = after { return .excludedSource(source) }
        guard after == .intact,
              monotonicNow() < expiry,
              privateAuthorityMatches(
                expectedSession: sessionID,
                peer: peer,
                expiry: expiry,
                store: store,
                expectsRecoveryReservation: true
              ),
              store.publishRecoveryBudget(
                RecoveryBudgetState(sessionID: sessionID, phase: .spent),
                transaction
              ).isVerified
        else { return .unverified }
        guard monotonicNow() < expiry else { return .unverified }
        successfulOverrideRecoveries = 1
        confirmedActivation?.sawOverrideOff = false
        projectStatus(state: "active", reason: reason, sessionID: sessionID,
                      store: store, transaction: transaction)
        return .intact
    }

    private func restoreActive(
        reason: String,
        result terminalResult: Int32 = 0,
        store: RecoveryAuthorityStore,
        transaction: VerifiedRootStateDirectory.Transaction
    ) -> AuthorityReply {
        guard let session = activeSession else {
            // RESTORE is idempotent. A peer retry after an AC disconnect (or
            // after helper restart) must surface the durable terminal session
            // and reason, not overwrite it with peer-restore/session=nil.
            if let lastTerminalSession {
                return snapshot(result: terminalResult, reason: lastTerminalReason, requested: lastTerminalSession)
            }
            return snapshot(result: terminalResult, reason: "idle", requested: Self.zeroUUID)
        }
        let priorRetry = rollbackRetry
        if let priorRetry {
            guard priorRetry.attempts < Self.rollbackAttemptLimit, monotonicNow() >= priorRetry.nextAttempt else {
                return snapshot(result: 75, reason: "rollback-pending", requested: session)
            }
            if case .mutationUncertain = priorRetry.kind {
                // Snapshot and RESTORE share this path. Neither may bypass the
                // no-second-setter fence after an indeterminate mutation.
                registerRollbackFailure(
                    reason: priorRetry.reason,
                    kind: .mutationUncertain,
                    publishStatus: false
                )
                return snapshot(result: 75, reason: "rollback-unverified", requested: session)
            }
        }
        let outcome = recoveryCoordinatorFactory().recoverWithinTransaction(
            store: store,
            transaction: transaction,
            intent: .userRestore,
            allowReconnect: false,
            terminalReason: reason,
            permitRecoveryRequiredRetry: priorRetry != nil,
            confirmedActivation: confirmedActivation
        )
#if DEBUG
        lastRollbackAssessment = outcome
#endif
        guard case let .terminalIdle(terminalSession, terminalReason) = outcome, terminalSession == session else {
            // RecoveryCoordinator records this exact session in the private
            // terminal ledger before its first power setter. A valid ledger
            // that still excludes the session therefore proves retry safety;
            // an unreadable ledger or current terminal receipt cannot.
            let retryKind: RollbackRetryKind
            if let terminalEntries = store.privateLedger(RecoveryAuthorityStore.terminalBasename),
               !terminalEntries.contains(session) {
                retryKind = .noPowerMutationAttempted
            } else {
                retryKind = .mutationUncertain
            }
            // Keep the coordinator's precise recovery projection. Do not
            // immediately replace it with "user-end-rollback-unverified".
            let unresolved: String?
            switch outcome {
            case .recoveryRequired(let cause) where SleepRecoveryIssue(rawValue: cause) != nil:
                unresolved = cause
            default: unresolved = nil
            }
            registerRollbackFailure(reason: reason, kind: retryKind, publishStatus: unresolved == nil)
            return snapshot(result: 75, reason: unresolved ?? "rollback-unverified", requested: session)
        }
        return completeActiveRestore(session: session, reason: terminalReason, result: terminalResult)
    }

    private func completeActiveRestore(session: UUID, reason: String, result: Int32) -> AuthorityReply {
        activeSession = nil; activeConnection = nil; activePeer = nil; reconnectDeadline = nil; expiry = 0
        rollbackRetry = nil; recoveryRequired = false
        hydrateTerminal(session: session, reason: reason)
        return snapshot(result: result, reason: reason, requested: session)
    }

    /// An authenticated app that has no bound generation can ask its installed
    /// helper to converge *only* durable, detached recovery state. This is not
    /// a second owner path: a live session remains protected by the existing
    /// connection/peer checks above, and every failed assessment stays
    /// recovery-required.
    private func restoreDetachedState(
        store: RecoveryAuthorityStore,
        transaction: VerifiedRootStateDirectory.Transaction
    ) -> AuthorityReply {
        let coordinator = recoveryCoordinatorFactory()
        let outcome = coordinator.finishVerifiedRollback(
            store: store,
            transaction: transaction,
            terminalReason: "detached-user-restore"
        ) ?? coordinator.recoverWithinTransaction(
            store: store,
            transaction: transaction,
            intent: .userRestore,
            allowReconnect: false,
            terminalReason: "detached-user-restore",
            permitRecoveryRequiredRetry: true
        )
        switch outcome {
        case let .terminalIdle(session, reason):
            guard completeDetachedRecoveryTransition(
                status: "terminal",
                reason: reason,
                sessionID: session,
                finalProof: .init(kind: .terminal, sessionID: session, reason: reason),
                store: store,
                transaction: transaction
            ) else {
                return detachedRecoveryTransitionFailure(
                    disposition: .terminal,
                    terminalSession: session,
                    store: store,
                    transaction: transaction
                )
            }
            recoveryRequired = false
            hydrateTerminal(session: session, reason: reason)
            return snapshot(result: 0, reason: reason, requested: session)
        case .pristineIdle:
            guard completeDetachedRecoveryTransition(
                status: "inactive",
                reason: "idle",
                sessionID: nil,
                finalProof: .init(kind: .pristine, sessionID: nil, reason: "bootstrap"),
                store: store,
                transaction: transaction
            ) else {
                return detachedRecoveryTransitionFailure(
                    disposition: .pristine,
                    store: store,
                    transaction: transaction
                )
            }
            recoveryRequired = false
            return snapshot(result: 0, reason: "idle", requested: Self.zeroUUID)
        case let .migratedIdle(reason):
            guard completeDetachedRecoveryTransition(
                status: "inactive",
                reason: reason,
                sessionID: nil,
                finalProof: .init(kind: .migrated, sessionID: nil, reason: reason),
                store: store,
                transaction: transaction
            ) else {
                return detachedRecoveryTransitionFailure(
                    disposition: .migrated,
                    store: store,
                    transaction: transaction
                )
            }
            recoveryRequired = false
            return snapshot(result: 0, reason: reason, requested: Self.zeroUUID)
        case let .detachedIdle(reason):
            guard completeDetachedRecoveryTransition(
                status: "inactive",
                reason: reason,
                sessionID: nil,
                finalProof: .init(kind: .detachedSafeIdle, sessionID: nil, reason: reason),
                store: store,
                transaction: transaction
            ) else {
                return detachedRecoveryTransitionFailure(
                    disposition: .detached,
                    store: store,
                    transaction: transaction
                )
            }
            recoveryRequired = false
            return snapshot(result: 0, reason: reason, requested: Self.zeroUUID)
        case let .recoveryRequired(reason):
            recoveryRequired = true
            return snapshot(result: 75, reason: reason, requested: Self.zeroUUID)
        case .legacyRestoreOnly, .reconnectCandidate:
            recoveryRequired = true
            return snapshot(result: 75, reason: "detached-recovery-unverified", requested: Self.zeroUUID)
        }
    }

    /// The detached-recovery proof is private authority.  Do not expose its
    /// safe-idle result to BEGIN until both ordinary reconciliation and a fresh
    /// public idle/terminal projection have been durably scheduled in this
    /// same root-state transaction.  The public write remains asynchronous,
    /// but enqueue failure is synchronous authority failure.
    private func completeDetachedRecoveryTransition(
        status: String,
        reason: String,
        sessionID: UUID?,
        finalProof: RecoveryProof,
        store: RecoveryAuthorityStore,
        transaction: VerifiedRootStateDirectory.Transaction
    ) -> Bool {
        guard ensureNormalReconciliationTimer() else { return false }
        guard projectStatus(
            state: status,
            reason: reason,
            sessionID: sessionID,
            store: store,
            transaction: transaction,
            markRecoveryRequiredOnFailure: false
        ) else { return false }
        // The root transaction serializes every durable authority write but
        // does not roll one back. Publish the safe proof only after the timer
        // exists and the fresh status task is durable, so every earlier crash
        // or write fault leaves the retry fence intact across relaunch.
        return store.publishProof(finalProof, transaction).isVerified
    }

    /// A failed post-recovery transition must replace the provisional
    /// safe-idle conclusion with a typed, root-only retry fence before
    /// replying. The disposition retains the exact authority class that was
    /// already proven; this is deliberately not a generic recovery-required
    /// proof. In-memory `recoveryRequired` additionally fences this live
    /// process if the root proof itself cannot be rewritten.
    private func detachedRecoveryTransitionFailure(
        disposition: RecoveryProof.DetachedTransitionDisposition,
        terminalSession: UUID? = nil,
        store: RecoveryAuthorityStore,
        transaction: VerifiedRootStateDirectory.Transaction
    ) -> AuthorityReply {
        recoveryRequired = true
        guard let pending = RecoveryProof.detachedTransitionPending(
            disposition,
            terminalSession: terminalSession
        ), store.publishDetachedTransitionPending(
            disposition,
            terminalSession: terminalSession,
            transaction
        ).isVerified else {
            return snapshot(result: 75, reason: "recovery-proof-unverified", requested: Self.zeroUUID)
        }
        return snapshot(result: 75, reason: pending.reason, requested: Self.zeroUUID)
    }

    private func registerAuthorityUnavailableIfActive() {
        guard activeSession != nil else { return }
        registerRollbackFailure(
            reason: rollbackRetry?.reason ?? "authority-unavailable",
            kind: .noPowerMutationAttempted,
            publishStatus: false
        )
    }

    private func registerRollbackFailure(
        reason: String,
        kind: RollbackRetryKind,
        publishStatus: Bool
    ) {
        recoveryRequired = true
        if let retry = rollbackRetry,
           retry.attempts >= Self.rollbackAttemptLimit || monotonicNow() < retry.nextAttempt {
            return
        }
        let attempt = min((rollbackRetry?.attempts ?? 0) + 1, Self.rollbackAttemptLimit)
        let delay = min(TimeInterval(1 << attempt), Self.rollbackMaximumBackoff)
        let effectiveKind: RollbackRetryKind
        switch (rollbackRetry?.kind, kind) {
        case (.some(.mutationUncertain), _), (_, .mutationUncertain):
            // Once any setter result is unproved, no earlier transient lock
            // classification may make the retry safe to re-enter. Mutation
            // uncertainty is an absorbing no-second-setter fence.
            effectiveKind = .mutationUncertain
        case (.some(.noPowerMutationAttempted), .noPowerMutationAttempted),
             (.none, .noPowerMutationAttempted):
            effectiveKind = .noPowerMutationAttempted
        }
        rollbackRetry = .init(
            kind: effectiveKind,
            reason: reason,
            attempts: attempt,
            nextAttempt: monotonicNow() + delay
        )
        if attempt == Self.rollbackAttemptLimit {
            (timerToken as? SessionReconciliationTimer)?.setMonitoring(false)
        }
        if publishStatus, let session = activeSession {
            projectStatus(state: "recovery-required", reason: "\(reason)-rollback-unverified", sessionID: session)
        }
    }

    /// Exact private authority validation. Callers invoke this only while the
    /// shared RootStateLock transaction is held, so the applied state, both
    /// ledgers, proof, and process tuple form one serialized decision.
    private func privateAuthorityMatches(
        expectedSession: UUID,
        peer: Peer,
        expiry: TimeInterval,
        store: RecoveryAuthorityStore,
        expectsRecoveryReservation: Bool? = nil
    ) -> Bool {
        guard case let .privateAuthority(state) = store.appliedRecord(),
              state.sessionID == expectedSession
        else { return false }
        return privateAuthorityMatches(
            expected: state,
            peer: peer,
            expiry: expiry,
            store: store,
            expectsRecoveryReservation: expectsRecoveryReservation
        )
    }

    private func privateAuthorityMatches(
        expected: AppliedState,
        peer: Peer,
        expiry: TimeInterval,
        store: RecoveryAuthorityStore,
        expectsRecoveryReservation: Bool? = nil
    ) -> Bool {
        // During one locked repair `reserved` is a mutation fence, not a
        // completion claim, so either phase may satisfy this local continuity
        // check. Startup passes only its separately derived `spentBudget`,
        // preventing a crash-left reserved record from reauthorizing a setter.
        let expectsReservation = expectsRecoveryReservation ?? (successfulOverrideRecoveries == 1)
        guard expected.isReconnectable,
              (activeSession == nil || expected.powerPolicy == activePowerPolicy),
              expected.leaseExpiryMonotonic == expiry,
              let boot = bootIdentity(),
              expected.owner == Optional(peer.owner(bootID: boot)),
              peerIsLive(peer),
              store.appliedRecord() == .privateAuthority(expected),
              case let .privateAuthority(terminalEntries, _) = store.ledger(RecoveryAuthorityStore.terminalBasename),
              case let .privateAuthority(reservationEntries, _) = store.ledger(RecoveryAuthorityStore.reservationBasename),
              !terminalEntries.contains(expected.sessionID),
              reservationEntries.contains(expected.sessionID) == expectsReservation,
              recoveryBudgetMatches(
                store.recoveryBudgetRecord(),
                session: expected.sessionID,
                expectsReservation: expectsReservation
              ),
              case let .valid(proof) = store.proofRecord(),
              proof.kind != .recoveryRequired
        else { return false }
        switch proof.kind {
        case .pristine:
            return terminalEntries.isEmpty
        case .migrated, .detachedSafeIdle:
            return terminalEntries.isEmpty && reservationEntries.isEmpty
        case .terminal:
            guard let prior = proof.sessionID, prior != expected.sessionID else { return false }
            return terminalEntries.last == prior
        case .detachedTransitionPending, .recoveryRequired:
            return false
        }
    }

    private func recoveryBudgetMatches(
        _ record: RecoveryAuthorityStore.BudgetRecord,
        session: UUID,
        expectsReservation: Bool
    ) -> Bool {
        switch record {
        case .absent:
            return !expectsReservation
        case let .valid(budget):
            guard budget.sessionID == session else { return false }
            if expectsReservation {
                return budget.phase == .reserved || budget.phase == .spent
            }
            return false
        case .invalid:
            return false
        }
    }

    private func unverifiedIdleReply(_ sessionID: UUID) -> AuthorityReply {
        AuthorityReply(result: 75, reason: "idle-authority-unverified", sessionID: sessionID,
                       expiryMonotonic: 0, state: 3, power: 0, sleepDisabled: false, acSleepMinutes: -1)
    }

    private func verifiedIdleAuthority(store: RecoveryAuthorityStore, excluding sessionID: UUID? = nil) -> Bool {
        guard activeConnection == nil, store.appliedRecord() == .missing,
              store.recoveryBudgetRecord() == .absent,
              case let .privateAuthority(terminalEntries, _) = store.ledger(RecoveryAuthorityStore.terminalBasename),
              case let .privateAuthority(reservationEntries, _) = store.ledger(RecoveryAuthorityStore.reservationBasename),
              case let .valid(proof) = store.proofRecord()
        else { return false }
        if let sessionID, terminalEntries.contains(sessionID) || reservationEntries.contains(sessionID) { return false }
        switch proof.kind {
        case .pristine:
            return terminalEntries.isEmpty && reservationEntries.isEmpty
        case .migrated, .detachedSafeIdle:
            return terminalEntries.isEmpty && reservationEntries.isEmpty
        case .terminal:
            guard let prior = proof.sessionID else { return false }
            return terminalEntries.last == prior
        case .detachedTransitionPending, .recoveryRequired:
            return false
        }
    }

    private func snapshot(result: Int32, reason: String, requested: UUID) -> AuthorityReply {
        let observedSource = power.powerSource()
        let disabled = power.sleepDisabled()
        let timers = power.sleepTimers()
        // The established wire format requires a Boolean. Mark the combined
        // evidence unknown when the live override is unreadable; terminal
        // consumers require known power before consulting the Boolean.
        let source: HelperPowerSource = disabled == nil ? .unknown : observedSource
        let isPriorTerminal = activeSession == nil && lastTerminalSession == requested
        // Only active authority carries a lease. A cached session awaiting
        // recovery must not override the request binding or expiry on the wire.
        let rejectedExpiredLease = result != 0 && activeSession != nil && monotonicNow() >= expiry
        let state: UInt32 = (recoveryRequired || rejectedExpiredLease) ? 3 : (activeSession == nil ? (isPriorTerminal ? 2 : 0) : 1)
        return AuthorityReply(result: result, reason: isPriorTerminal ? lastTerminalReason : reason,
                              sessionID: state == 1 ? activeSession ?? requested : requested,
                              expiryMonotonic: state == 1 ? expiry : 0,
                              state: state,
                              power: source == .ac ? 1 : (source == .battery ? 2 : 0),
                              sleepDisabled: disabled ?? false,
                              acSleepMinutes: timers.ac ?? -1,
                              batterySleepMinutes: timers.battery ?? -1)
    }

    private static let zeroUUID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))

    func reconcileForTesting() { tick() }
    var rollbackAttemptCountForTesting: Int {
        lock.lock(); defer { lock.unlock() }
        return rollbackRetry?.attempts ?? 0
    }
    var tickStoreAttemptCountForTesting: Int {
        lock.lock(); defer { lock.unlock() }
        return tickStoreAttempts
    }
    var rollbackNextAttemptForTesting: TimeInterval? {
        lock.lock(); defer { lock.unlock() }
        return rollbackRetry?.nextAttempt
    }
#if DEBUG
    var lastRollbackAssessmentForTesting: RecoveryAssessment? {
        lock.lock(); defer { lock.unlock() }
        return lastRollbackAssessment
    }
    var lastPreparationAssessmentForTesting: RecoveryAssessment? { lastPreparationAssessment }
    var lastPreparationStageForTesting: String { lastPreparationStage }
#endif
}

struct AuthorityReply {
    let result: Int32; let reason: String; let sessionID: UUID; let expiryMonotonic: TimeInterval
    let state: UInt32; let power: UInt32; let sleepDisabled: Bool; let acSleepMinutes: Int
    let batterySleepMinutes: Int

    init(result: Int32, reason: String, sessionID: UUID, expiryMonotonic: TimeInterval,
         state: UInt32, power: UInt32, sleepDisabled: Bool, acSleepMinutes: Int, batterySleepMinutes: Int = -1) {
        self.result = result; self.reason = reason; self.sessionID = sessionID
        self.expiryMonotonic = expiryMonotonic; self.state = state; self.power = power
        self.sleepDisabled = sleepDisabled; self.acSleepMinutes = acSleepMinutes
        self.batterySleepMinutes = batterySleepMinutes
    }
}

struct HelperControlServiceOperations: @unchecked Sendable {
    let provision: (HelperServiceConfiguration) -> RecoveryProvisionOutcome
    let recover: (HelperServiceConfiguration, RecoveryIntent) -> RecoveryAssessment
    let daemon: (HelperServiceConfiguration) -> Int32
    var finishOneShotProjection: (HelperServiceConfiguration) -> Bool = { _ in true }

    static let system = HelperControlServiceOperations(
        provision: { configuration in
            RecoveryCoordinator(configuration: configuration, power: SystemPowerSystem()).provision()
        },
        recover: { configuration, intent in
            RecoveryCoordinator(configuration: configuration, power: SystemPowerSystem())
                .recover(
                    intent: intent,
                    allowReconnect: false,
                    hydrateStatusProjection: intent != .uninstall
                )
        },
        daemon: { configuration in HelperControlService.runDaemon(configuration: configuration) },
        finishOneShotProjection: { configuration in
            StatusProjectionDispatcher.finishOneShot(configuration: configuration)
        }
    )
}

enum HelperControlService {
    static func activationAllowed(currentSystemBuild: String?, qualifiedBuild: String) -> Bool {
        currentSystemBuild == qualifiedBuild
            && CompatibilityPolicy.isQualified(systemBuild: qualifiedBuild)
    }

    static func run(configuration: HelperServiceConfiguration) -> Int32 {
        execute(configuration: configuration, operations: .system).exitCode
    }

    static func run(
        configuration: HelperServiceConfiguration,
        operations: HelperControlServiceOperations
    ) -> Int32 {
        execute(configuration: configuration, operations: operations).exitCode
    }

    static func execute(
        configuration: HelperServiceConfiguration,
        operations: HelperControlServiceOperations = .system
    ) -> HelperServiceExecution {
        switch configuration.mode {
        case .provisionRootStateLock:
            switch operations.provision(configuration) {
            case .ready:
                return .oneShot(.provisionReady)
            case let .recoveryRequired(reason):
                return .oneShot(.internalFailure(reason: reason))
            }
        case let .recoverOnce(intent):
            let result: HelperOneShotResult
            switch operations.recover(configuration, intent) {
            case .pristineIdle:
                result = .pristineIdle
            case let .migratedIdle(reason):
                result = .migratedIdle(reason: reason)
            case .detachedIdle:
                // This conclusion is produced only through the authenticated
                // daemon XPC restore path, never an administrator one-shot.
                result = .internalFailure(reason: "unexpected-detached-idle")
            case let .terminalIdle(session, reason):
                result = .terminalIdle(sessionID: session, reason: reason)
            case let .recoveryRequired(reason):
                result = .recoveryRequired(reason: reason)
            case .legacyRestoreOnly, .reconnectCandidate:
                result = .internalFailure(reason: "invalid-one-shot-outcome")
            }
            let projectionFinished = operations.finishOneShotProjection(configuration)
            guard result.exitCode != 0 || projectionFinished else {
                return .oneShot(.internalFailure(reason: "status-projection-unverified"))
            }
            return .oneShot(result)
        case .daemon:
            return .daemon(exitCode: operations.daemon(configuration))
        }
    }

    fileprivate static func runDaemon(configuration: HelperServiceConfiguration) -> Int32 {
        guard let policy = loadPolicy(configuration), let current = HelperCodeIdentity.current(),
              current.identifier == policy.helperIdentifier, current.cdhash == policy.helperCDHash,
              policy.ownerUID == configuration.expectedOwnerUID,
              policy.qualifiedBuild == configuration.qualifiedBuild else { return 78 }
        let authority = HelperSessionAuthority(
            configuration: configuration,
            power: SystemPowerSystem(),
            activationAllowed: activationAllowed(
                currentSystemBuild: SystemBuild.current(),
                qualifiedBuild: configuration.qualifiedBuild
            )
        )
        let clientPolicy = policy.appCDHash.withUnsafeBytes { buffer -> OpaquePointer? in
            if let team = policy.teamIdentifier {
                return team.withCString {
                    ls_identity_policy_create(policy.appIdentifier, buffer.bindMemory(to: UInt8.self).baseAddress,
                                              policy.appCDHash.count, uid_t(policy.ownerUID), LS_IDENTITY_DEVELOPER_ID_EXACT, $0)
                }
            }
            return ls_identity_policy_create(policy.appIdentifier, buffer.bindMemory(to: UInt8.self).baseAddress,
                                             policy.appCDHash.count, uid_t(policy.ownerUID), LS_IDENTITY_MANUAL_EXACT, nil)
        }
        guard let clientPolicy else { return 78 }
        defer { ls_identity_policy_release(clientPolicy) }
        let context = Unmanaged.passRetained(authority).toOpaque()
        defer { Unmanaged<HelperSessionAuthority>.fromOpaque(context).release() }
        return runPreparedDaemon(authority: authority) {
            Int32(ls_xpc_server_run(ReleaseIdentity.machService, clientPolicy, { context, connection, peer, operation, _, session, powerPolicyMask, writer in
                // `peer` is bridge-owned callback storage. Copy it synchronously
                // into the authority; nothing in Swift retains that pointer.
                guard let context, let peer, let session, let writer, let sessionID = UUID(uuidString: String(cString: session)) else { return }
                BenchmarkProbe.record("xpc_authenticated_request")
                BenchmarkProbe.record("xpc_identity_ns", count: Int(clamping: ls_xpc_last_identity_duration_ns()))
                let authority = Unmanaged<HelperSessionAuthority>.fromOpaque(context).takeUnretainedValue()
                let powerPolicy: SessionPowerPolicy
                if operation == UInt32(LS_OPERATION_BEGIN.rawValue) {
                    guard let selected = SessionPowerPolicy(rawValue: powerPolicyMask) else { return }
                    powerPolicy = selected
                } else {
                    guard powerPolicyMask == 0 else { return }
                    powerPolicy = .pluggedInOnly
                }
                let reply = authority.handle(connection: connection, peer: peer.pointee, operation: operation,
                                             sessionID: sessionID, powerPolicy: powerPolicy,
                                             beginPermitted: { ls_xpc_begin_permitted(writer) })
                ls_reply_writer_set(writer, reply.result, reply.reason, reply.sessionID.uuidString.lowercased(),
                                    reply.expiryMonotonic, reply.state, reply.power, reply.sleepDisabled,
                                    Int32(reply.acSleepMinutes), Int32(reply.batterySleepMinutes))
            }, { context, connection, invalidated in
                guard invalidated, let context else { return }
                Unmanaged<HelperSessionAuthority>.fromOpaque(context).takeUnretainedValue().connectionInvalidated(connection)
            }, context))
        }
    }

    static func runPreparedDaemon(
        authority: HelperSessionAuthority,
        listener: () -> Int32
    ) -> Int32 {
        switch authority.prepareBeforeListening() {
        case .ready, .recoveryListenerOnly:
            return listener() == 0 ? 0 : 78
        case .handledRecoveryRequired:
            return 0
        case .transientFailure:
            return 78
        }
    }

    private static func loadPolicy(_ configuration: HelperServiceConfiguration) -> EnrollmentPolicy? {
        let readPolicy = BoundedFileReadPolicy(maximumBytes: EnrollmentPolicy.maximumBytes, expectedOwnerUID: 0,
                                               requireSingleLink: true, rejectGroupOrWorldWritable: true,
                                               requireNonEmpty: true, safeParentDepth: 1)
        guard case let .success(raw) = BoundedFileReader.readUTF8(path: configuration.policyPath, policy: readPolicy) else { return nil }
        return EnrollmentPolicy.parse(raw)
    }
}

enum HelperServiceExecution: Equatable {
    case daemon(exitCode: Int32)
    case oneShot(HelperOneShotResult)

    var exitCode: Int32 {
        switch self {
        case let .daemon(exitCode): exitCode
        case let .oneShot(result): result.exitCode
        }
    }
}

private struct HelperCodeIdentity {
    let identifier: String; let cdhash: Data
    static func current() -> HelperCodeIdentity? {
        guard let raw = ls_copy_current_code_identity() else { return nil }
        defer { ls_code_identity_release(raw) }
        guard let identifier = ls_code_identity_identifier(raw), let bytes = ls_code_identity_cdhash(raw) else { return nil }
        let count = ls_code_identity_cdhash_length(raw)
        guard count == 20 else { return nil }
        return HelperCodeIdentity(identifier: String(cString: identifier), cdhash: Data(bytes: bytes, count: count))
    }
}
