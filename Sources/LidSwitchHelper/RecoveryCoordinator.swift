import Foundation
import LidSwitchCore

/// The single recovery state machine used by daemon startup and administrator
/// one-shots. It owns no listener or timer API, so an explicit recovery can
/// never accidentally start serving or rearm power policy.
final class RecoveryCoordinator {
    private static let containmentCleanupQueue = DispatchQueue(label: "com.johnsilva.lidswitch.containment-cleanup")
    private let configuration: HelperServiceConfiguration
    private let power: HelperPowerSystem
    private let bootIdentity: () -> String?
    private let storeFactory: (String) -> RecoveryAuthorityStore?
    private let quiescenceProbe: LegacyWriterQuiescenceProbe
    private let statusProjectionWriter: StatusProjectionDispatcher.Writer
    private let pendingQuarantineIsExtinct: (ContainedProcessReceipt) -> Bool

    private enum RecoveryExecution {
        case daemonStartup
        case administratorOneShot
        case currentHelperTransaction

        var requiresLegacyWriterQuiescence: Bool {
            self == .administratorOneShot
        }
    }

    init(
        configuration: HelperServiceConfiguration,
        power: HelperPowerSystem,
        bootIdentity: @escaping () -> String? = BootIdentity.current,
        storeFactory: ((String) -> RecoveryAuthorityStore?)? = nil,
        quiescenceProbe: LegacyWriterQuiescenceProbe? = nil,
        statusProjectionWriter: StatusProjectionDispatcher.Writer? = nil,
        pendingQuarantineIsExtinct: ((ContainedProcessReceipt) -> Bool)? = nil
    ) {
        self.configuration = configuration
        self.power = power
        self.bootIdentity = bootIdentity
        self.storeFactory = storeFactory ?? { RecoveryAuthorityStore(supportDirectory: $0) }
        self.quiescenceProbe = quiescenceProbe ?? .system(
            ownerUID: configuration.expectedOwnerUID,
            qualifiedBuild: configuration.qualifiedBuild
        )
        self.statusProjectionWriter = statusProjectionWriter ?? { task, configuration in
            HelperStatusStore.writeOutcome(task: task, path: configuration.statusPath)
        }
        self.pendingQuarantineIsExtinct = pendingQuarantineIsExtinct ?? Self.observePendingQuarantineExtinction
    }

    func provision() -> RecoveryProvisionOutcome {
        guard let store = storeFactory(configuration.supportDirectory) else {
            return .recoveryRequired("unsafe-root-state-directory")
        }
        return store.provisionLock()
    }

    /// `allowReconnect` is true only for normal daemon startup. Explicit
    /// install/uninstall/user-restore one-shots always terminalize and restore.
    func recover(
        intent: RecoveryIntent,
        allowReconnect: Bool,
        terminalReason: String? = nil,
        hydrateStatusProjection: Bool = true
    ) -> RecoveryAssessment {
        guard let store = storeFactory(configuration.supportDirectory) else {
            return projectRequired("unsafe-root-state-directory")
        }
        // An administrator one-shot may be the only live helper process when
        // launchd is disabled during install/recovery. Do not rely on its
        // asynchronous queue surviving process exit: synchronously retire only
        // a terminal/kill/ambiguous receipt whose previous owner lease has
        // expired and whose exact members and PGID/SID are stably absent. No
        // signal or second power mutation is reachable here. An exact exited
        // direct child may be reaped once before a fresh extinction check.
        if intent == .startup && allowReconnect {
            // launchd may stop this process before asynchronous cleanup runs.
            // Verify interrupted receipt removal and terminal work before XPC.
            verifyTerminalContainment(store: store)
        } else if intent != .startup && !allowReconnect {
            _ = Self.reconcileExtinctExpiredContainment(store: store)
        }
        guard let outcome = store.withTransaction({ transaction in
            self.withContainmentReceipt(store: store, transaction: transaction) {
                self.recoverLocked(
                    store,
                    transaction,
                    intent: intent,
                    allowReconnect: allowReconnect,
                    terminalReason: terminalReason,
                    permitRecoveryRequiredRetry: intent != .startup && !allowReconnect,
                    execution: intent == .startup && allowReconnect
                        ? .daemonStartup
                    : .administratorOneShot
                )
            }
        }) else {
            // Hydration is projection-only, but starting it before recovery
            // lets our own asynchronous status worker win the same root lock
            // and turn a safe helper restart into a transient startup stop.
            // Wake it only after this recovery attempt has released or failed
            // to acquire the lock; it cannot grant session or power authority.
            if hydrateStatusProjection {
                StatusProjectionDispatcher.hydrate(
                    configuration: configuration,
                    storeFactory: storeFactory,
                    writer: statusProjectionWriter
                )
            }
            return projectRequired("root-state-lock-unavailable")
        }
        if hydrateStatusProjection {
            StatusProjectionDispatcher.hydrate(
                configuration: configuration,
                storeFactory: storeFactory,
                writer: statusProjectionWriter
            )
        }
        return outcome
    }

    /// Runs only after an uninstall one-shot has returned exact safe-idle.
    /// This uses the same root lock and parser-bound store operations as normal
    /// recovery; it cannot turn a failed cleanup into a successful uninstall.
    func retireUninstallMutableResidue() -> Bool {
        guard let store = storeFactory(configuration.supportDirectory) else { return false }
        return store.withTransaction { transaction in
            store.retireUninstallMutableResidue(transaction)
        } ?? false
    }

    /// Finish an already applied rollback once the contained process is
    /// proved extinct, or resume a prior terminal cleanup. No setters here.
    /// Incomplete readback leaves the recovery evidence in place.
    func finishVerifiedRollback(
        store: RecoveryAuthorityStore,
        transaction: VerifiedRootStateDirectory.Transaction,
        terminalReason: String,
        activeSession: UUID? = nil,
        matchingActiveState: (AppliedState) -> Bool = { _ in true }
    ) -> RecoveryAssessment? {
        guard case let .valid(proof) = store.proofRecord() else { return nil }
        // A late native sample may settle the last command. Only the live
        // owner may verify this way. No lost reply ever authorizes a setter.
        let verifyLateResult = activeSession != nil && proof.kind == .recoveryRequired
            && SleepRecoveryIssue(rawValue: proof.reason) != nil
        guard verifyLateResult || proof == .containmentExtinguished
                || (proof.kind == .terminal && proof.sessionID == activeSession)
        else { return nil }
        let applied = store.appliedRecord()
        // The sessionless, no-applied case uses the existing detached idle
        // assessment, including its empty-ledger requirement.
        if applied == .missing, activeSession == nil { return nil }

        let unverified: RecoveryAssessment = .recoveryRequired(
            verifyLateResult ? proof.reason : RecoveryProof.containmentExtinguished.reason
        )
        let state: AppliedState
        switch applied {
        case let .privateAuthority(current): state = current
        // Interruption after terminal proof publication may have already moved
        // the applied record to its exact recovery quarantine.
        case let .quarantinedApplied(current) where proof.kind == .terminal: state = current
        default: return unverified
        }

        guard !verifyLateResult || state.payloadShape == .schemaFifteen,
              store.containmentReceiptRecord() == .absent,
              store.journalRecord() == .absent,
              state.isReconnectable,
              let owner = state.owner,
              owner.euid == configuration.expectedOwnerUID,
              let currentBoot = bootIdentity(), !currentBoot.isEmpty,
              // A previous boot is never reconnectable. Only the detached,
              // fully terminal schema-4 path may verify its saved baselines.
              owner.bootID == currentBoot || (activeSession == nil
                  && state.payloadShape == .schemaFifteen
                  && UUID(uuidString: owner.bootID) != nil
                  && UUID(uuidString: currentBoot) != nil),
              (activeSession == nil || state.sessionID == activeSession),
              matchingActiveState(state),
              case let .privateAuthority(terminalEntries, _) = store.ledger(RecoveryAuthorityStore.terminalBasename),
              terminalEntries.last == state.sessionID,
              case .privateAuthority = store.ledger(RecoveryAuthorityStore.reservationBasename),
              // Cleanup may have removed the budget before the applied leaf.
              // Reconnect eligibility is intentionally stricter than retirement.
              store.recoveryBudgetRecord() != .invalid,
              let snapshot = strictSnapshot(),
              !snapshot.sleepDisabled,
              snapshot.matches(state, reason: proof.kind == .terminal ? proof.reason : nil),
              // Under the same exclusive writer lock, a crash may have left
              // unpublished claims. They cannot prove extinction. Require the
              // independent proof and validate the whole inventory first.
              store.authorityRootInventoryIsSafe || (proof == .containmentExtinguished
                  && store.reconcileAbandonedPublicationTemporaries(
                    transaction, limitedTo: [RecoveryAuthorityStore.containmentReceiptBasename]
                  ) && store.authorityRootInventoryIsSafe)
        else { return unverified }

        let reason = proof.kind == .terminal ? proof.reason : terminalReason
        return finishTerminalRollback(state, store, transaction, reason: reason)
    }

    func recoverWithinTransaction(
        store: RecoveryAuthorityStore,
        transaction: VerifiedRootStateDirectory.Transaction,
        intent: RecoveryIntent,
        allowReconnect: Bool,
        terminalReason: String? = nil,
        permitRecoveryRequiredRetry: Bool = false,
        confirmedActivation: ConfirmedActivation? = nil
    ) -> RecoveryAssessment {
        guard !(permitRecoveryRequiredRetry && allowReconnect) else {
            return .recoveryRequired("invalid-recovery-retry-mode")
        }
        return withContainmentReceipt(store: store, transaction: transaction) {
            recoverLocked(
                store,
                transaction,
                intent: intent,
                allowReconnect: allowReconnect,
                terminalReason: terminalReason,
                permitRecoveryRequiredRetry: permitRecoveryRequiredRetry,
                confirmedActivation: confirmedActivation,
                execution: .currentHelperTransaction
            )
        }
    }

    private func withContainmentReceipt<T>(
        store: RecoveryAuthorityStore,
        transaction: VerifiedRootStateDirectory.Transaction,
        _ body: () -> T
    ) -> T {
        ContainedProcessRunner.withContainmentReceiptSink({ receipt in
            store.publishInitialContainmentReceipt(receipt, transaction)
        }, replace: { current, next in
            store.advanceContainmentReceipt(expected: current, next: next, transaction)
        }, release: { receipt in
            store.removeContainmentReceipt(expected: receipt, transaction) == .removed
        }, onAccepted: {
            transaction.afterUnlock {
                Self.scheduleContainmentCleanup(configuration: self.configuration)
            }
        }, body)
    }

    private func recoverLocked(
        _ store: RecoveryAuthorityStore,
        _ transaction: VerifiedRootStateDirectory.Transaction,
        intent: RecoveryIntent,
        allowReconnect: Bool,
        terminalReason: String?,
        permitRecoveryRequiredRetry: Bool = false,
        confirmedActivation: ConfirmedActivation? = nil,
        execution: RecoveryExecution
    ) -> RecoveryAssessment {
        switch store.containmentReceiptRecord() {
        case .absent: break
        case .valid, .invalid:
            // Do not open a second setter path while a command group is
            // unproved. This also fences proof/status mutations: the receipt
            // is the only durable authority until extinction is exact.
            Self.scheduleContainmentCleanup(configuration: configuration)
            return .recoveryRequired("containment-pending")
        }
        // The final command may have committed just before a crash. If the
        // exact terminal generation is already restored, complete only its
        // bookkeeping before opening the listener. Missing or conflicting
        // evidence stays fenced and never falls through to a setter.
        if execution == .daemonStartup,
           store.proofRecord() == .valid(.containmentExtinguished),
           let result = finishVerifiedRollback(
               store: store, transaction: transaction, terminalReason: terminalReason ?? "startup-recovery"
           ) {
            return result
        }
        let legacyWritersStopped: Bool
        if execution.requiresLegacyWriterQuiescence {
            switch quiescenceProbe.verify() {
            case .quiesced:
                legacyWritersStopped = true
            case let .indeterminate(reason):
                return .recoveryRequired(reason)
            }
            switch store.prepareAuthorityLocked(
                transaction,
                allowRecoveryRequiredLegacyRetry: permitRecoveryRequiredRetry,
                allowInstallPreparationRepair: intent == .install && !allowReconnect
            ) {
            case .ready:
                break
            case let .recoveryRequired(reason):
                return .recoveryRequired(reason)
            }
        } else {
            legacyWritersStopped = false
            // Recover only publication debris from a provable state. Rejoin
            // the ordinary startup path so source, expiry and replay checks
            // also run after a crash during diagnostic publication.
            guard store.authorityRootInventoryIsSafe || (
                execution == .daemonStartup
                && retireAbandonedStatusWritesIfVerified(store, transaction)
                && store.authorityRootInventoryIsSafe
            ) else {
                return .recoveryRequired("unsafe-authority-root-inventory")
            }
            let startupTerminal = store.ledger(RecoveryAuthorityStore.terminalBasename)
            let startupReservation = store.ledger(RecoveryAuthorityStore.reservationBasename)
            if startupTerminal == .invalid || startupReservation == .invalid {
                return .recoveryRequired("invalid-private-ledger")
            }
            guard case .privateAuthority = startupTerminal,
                  case .privateAuthority = startupReservation
            else { return .recoveryRequired("legacy-writers-not-quiesced") }
            switch store.journalRecord() {
            case .absent:
                break
            case .invalid:
                return .recoveryRequired("invalid-legacy-recovery-journal")
            case .valid:
                return .recoveryRequired("legacy-writers-not-quiesced")
            }
            switch store.proofRecord() {
            case .valid:
                break
            case .invalid:
                return .recoveryRequired("invalid-recovery-proof")
            case .absent:
                return .recoveryRequired("legacy-writers-not-quiesced")
            }
            switch store.appliedRecord() {
            case .missing, .privateAuthority, .quarantinedApplied:
                break
            case .invalid:
                return .recoveryRequired("invalid-applied-state")
            case .legacyRestoreOnly:
                return .recoveryRequired("legacy-writers-not-quiesced")
            }
        }
        guard case let .privateAuthority(terminalEntries, _) = store.ledger(RecoveryAuthorityStore.terminalBasename),
              case let .privateAuthority(reservationEntries, _) = store.ledger(RecoveryAuthorityStore.reservationBasename)
        else { return required(store, transaction, "invalid-private-ledger") }

        if case .invalid = store.recoveryBudgetRecord() {
            return required(store, transaction, "invalid-recovery-budget-state")
        }

        let priorProof = store.proofRecord()
        switch priorProof {
        case .invalid:
            return required(store, transaction, "invalid-recovery-proof")
        case let .valid(proof) where proof.kind == .recoveryRequired && !permitRecoveryRequiredRetry:
            return .recoveryRequired(proof.reason)
        case .absent, .valid:
            break
        }

        switch store.journalRecord() {
        case .invalid:
            return required(store, transaction, "invalid-legacy-recovery-journal")
        case let .valid(journal):
            guard legacyWritersStopped else {
                return required(store, transaction, "legacy-writers-not-quiesced")
            }
            return recoverLegacyJournal(journal, store, transaction)
        case .absent:
            break
        }

        switch store.appliedRecord() {
        case .missing:
            let idle = assessIdle(
                store,
                permitDetachedContainmentRecovery: permitRecoveryRequiredRetry
                    && execution == .currentHelperTransaction,
                onUnverified: { required(store, transaction, $0) }
            )
            if case let .terminalIdle(session, _) = idle,
               !retireHistoricalBudgetAtIdle(terminalSession: session, store, transaction) {
                return terminalCleanupPending("historical-recovery-budget-removal-unverified")
            }
            // An administrator one-shot is the only path allowed to quiesce
            // and migrate historical writers. Once that transaction has
            // proved exact safe idle, publish the corresponding canonical
            // diagnostic before returning. A pristine install needs this
            // public projection just as a migrated or terminal install does;
            // otherwise the app and release canary cannot distinguish proven
            // pristine idle from a missing/failed projection. Daemon startup
            // hydrates an existing diagnostic task without publishing one here.
            if legacyWritersStopped {
                let projection: (state: String, reason: String, session: UUID?)?
                switch idle {
                case .pristineIdle:
                    projection = ("inactive", "pristine", nil)
                case let .migratedIdle(reason):
                    projection = ("inactive", reason, nil)
                case let .detachedIdle(reason):
                    projection = ("inactive", reason, nil)
                case let .terminalIdle(session, reason):
                    projection = ("terminal", reason, session)
                case .legacyRestoreOnly, .reconnectCandidate, .recoveryRequired:
                    projection = nil
                }
                if let projection {
                    guard projectStatus(
                        state: projection.state,
                        reason: projection.reason,
                        sessionID: projection.session,
                        store: store,
                        transaction: transaction
                    ) else { return .recoveryRequired("status-projection-enqueue-failed") }
                }
            }
            return idle
        case .invalid:
            return required(store, transaction, "invalid-applied-state")
        case let .quarantinedApplied(state):
            return replayTerminalCleanup(
                state,
                store,
                transaction,
                terminalEntries: terminalEntries
            )
        case let .legacyRestoreOnly(state):
            // Legacy bytes are restore-only even on startup. They are never a
            // reconnect candidate and no explicit recovery can resume them.
            // The administrator transaction must first prove every historical
            // writer stopped; daemon startup cannot infer that from files.
            guard legacyWritersStopped else {
                return required(store, transaction, "legacy-writers-not-quiesced")
            }
            // Preparation must have replaced any public schema-2 bytes with a
            // canonical owner/lease-free projection. Recheck before the only
            // private publication in this branch so stale process identity can
            // never cross the authority boundary even if preparation regresses.
            guard state.owner == nil,
                  state.leaseExpiryMonotonic == nil,
                  !state.isProcessBound
            else { return .recoveryRequired("unsanitized-legacy-applied-state") }
            switch priorProof {
            case .absent:
                break
            case let .valid(proof) where proof.kind == .recoveryRequired && permitRecoveryRequiredRetry:
                break
            case let .valid(proof) where proof.kind == .terminal:
                guard proof.sessionID == state.sessionID,
                      terminalEntries.last == state.sessionID
                else { return .recoveryRequired("legacy-applied-proof-conflict") }
            case .invalid, .valid:
                return .recoveryRequired("legacy-applied-proof-conflict")
            }
            // Replace the exact descriptor-verified parsed payload with a
            // private 0600 authority inode before generic quarantine removal.
            _ = RecoveryAssessment.legacyRestoreOnly(state)
            let migration = store.publishApplied(state, transaction)
            guard migration.isVerified,
                  store.appliedRecord() == .legacyRestoreOnly(state)
            else { return required(store, transaction, publicationReason("legacy-applied-migration", migration)) }
            return terminalizeAndRestore(
                state,
                store,
                transaction,
                reason: "legacy-restore"
            )
        case let .privateAuthority(state):
            if case let .valid(proof) = priorProof,
               proof.kind == .terminal,
               proof.sessionID == state.sessionID,
               terminalEntries.last == state.sessionID {
                return replayTerminalCleanup(
                    state,
                    store,
                    transaction,
                    terminalEntries: terminalEntries
                )
            }
            if priorProof == .absent {
                // A private schema-2 record without matching proof is never a
                // reconnect authority. It is still exact restore-only evidence
                // after the administrator has quiesced historical writers.
                guard legacyWritersStopped else {
                    return required(store, transaction, "unproven-applied-state")
                }
                return terminalizeAndRestore(
                    state,
                    store,
                    transaction,
                    reason: "unproven-schema2-restore"
                )
            }
            // A durable recovery budget is a restart boundary, not merely a
            // reconnect hint. Reserved means one setter may have started but
            // did not durably finish; foreign/sessionless history is equally
            // ambiguous. Daemon startup must retain evidence for an explicit
            // administrator recovery, never restore/rearm on its own.
            if allowReconnect, intent == .startup {
                switch store.recoveryBudgetRecord() {
                case .absent:
                    guard !reservationEntries.contains(state.sessionID) else {
                        return required(store, transaction, "recovery-budget-reservation-without-phase")
                    }
                case let .valid(budget):
                    guard budget.sessionID == state.sessionID else {
                        return required(store, transaction, "recovery-budget-session-mismatch")
                    }
                    guard budget.phase == .spent,
                          reservationEntries.contains(state.sessionID)
                    else { return required(store, transaction, "recovery-budget-reserved") }
                case .invalid:
                    return required(store, transaction, "invalid-recovery-budget-state")
                }
            }
            let retryingRequired: Bool
            if permitRecoveryRequiredRetry,
               case let .valid(proof) = priorProof,
               proof.kind == .recoveryRequired {
                retryingRequired = true
            } else {
                retryingRequired = false
            }
            if retryingRequired,
               terminalEntries.contains(state.sessionID),
               terminalEntries.last != state.sessionID {
                return required(store, transaction, "active-proof-conflict")
            }
            guard priorProof != .absent,
                  retryingRequired || priorProofAllowsActiveState(
                      priorProof,
                      state: state,
                      terminalEntries: terminalEntries
                  )
            else { return required(store, transaction, "active-proof-conflict") }
            // A schema-4 generation already in the terminal ledger may have
            // attempted ANY setter. An explicit retry can confirm completion,
            // never reacquire a zero that another writer may now own.
            if state.payloadShape == .schemaFifteen, terminalEntries.last == state.sessionID {
                guard retryingRequired, let current = strictSnapshot(), !current.sleepDisabled,
                      current.matches(state, reason: nil)
                else { return required(store, transaction, "restore-postcondition-unknown") }
                return finishTerminalRollback(state, store, transaction,
                                              reason: terminalReason ?? "\(intent.rawValue)-recovery")
            }
            if let confirmedActivation {
                guard execution == .currentHelperTransaction,
                      state == confirmedActivation.state, state.payloadShape == .schemaFifteen,
                      state.isReconnectable, state.changedSleepDisabled,
                      state.owner?.euid == configuration.expectedOwnerUID,
                      state.owner?.bootID == bootIdentity()
                else { return required(store, transaction, "active-proof-conflict") }
            }
            let budgetSettled = recoveryBudgetAllowsReconnect(
                state, reservationEntries: reservationEntries, store: store
            )
            if allowReconnect,
               intent == .startup,
               !terminalEntries.contains(state.sessionID),
               budgetSettled,
               state.isReconnectable,
               state.owner?.bootID == bootIdentity(),
               strictOwnedSnapshot(state.powerPolicy) {
                // The daemon integration must still prove the exact live
                // PID/start/EUID/ASID tuple, expiry, build, and boot before it
                // binds a connection. This result alone grants no authority.
                return .reconnectCandidate(state)
            }
            return terminalizeAndRestore(
                state,
                store,
                transaction,
                reason: terminalReason ?? "\(intent.rawValue)-recovery",
                confirmedActivation: confirmedActivation,
                budgetSettled: budgetSettled
            )
        }
    }

    private func retireAbandonedStatusWritesIfVerified(
        _ store: RecoveryAuthorityStore,
        _ transaction: VerifiedRootStateDirectory.Transaction
    ) -> Bool {
        guard store.journalRecord() == .absent, store.recoveryBudgetRecord() != .invalid,
              case let .privateAuthority(terminal, _) = store.ledger(RecoveryAuthorityStore.terminalBasename),
              case let .privateAuthority(reservations, _) = store.ledger(RecoveryAuthorityStore.reservationBasename)
        else { return false }

        let applied = store.appliedRecord()
        switch applied {
        case .missing:
            let idle = assessIdle(store, onUnverified: { .recoveryRequired($0) })
            switch idle {
            case .pristineIdle, .migratedIdle, .detachedIdle, .terminalIdle: break
            case .legacyRestoreOnly, .reconnectCandidate, .recoveryRequired: return false
            }
        case let .privateAuthority(state), let .quarantinedApplied(state):
            guard state.isReconnectable, state.owner?.euid == configuration.expectedOwnerUID,
                  let snapshot = strictSnapshot(), case let .valid(proof) = store.proofRecord()
            else { return false }
            if proof.kind == .terminal, proof.sessionID == state.sessionID {
                guard terminal.last == state.sessionID, !snapshot.sleepDisabled,
                      state.originalACSleep == nil || snapshot.acSleepMinutes == state.originalACSleep,
                      state.originalBatterySleep == nil || snapshot.batterySleepMinutes == state.originalBatterySleep
                else { return false }
            } else {
                // The power source itself may have changed during the crash.
                // Require intact owned settings. Only the normal recovery path
                // may then decide whether to restore or consider a reconnect.
                guard case .privateAuthority = applied, state.owner?.bootID == bootIdentity(),
                      priorProofAllowsActiveState(.valid(proof), state: state, terminalEntries: terminal),
                      recoveryBudgetAllowsReconnect(state, reservationEntries: reservations, store: store),
                      state.changedSleepDisabled, snapshot.sleepDisabled,
                      !state.powerPolicy.pluggedIn || snapshot.acSleepMinutes == 0,
                      !state.powerPolicy.onBattery || snapshot.batterySleepMinutes == 0
                else { return false }
            }
        case .legacyRestoreOnly, .invalid:
            return false
        }
        return store.reconcileAbandonedStatusProjectionPublications(transaction)
    }

    /// A reservation is normally a one-way reconnect veto. The sole exception
    /// is an exact durable `spent` record for this still-current authority;
    /// that represents a completed first repair, not permission to spend a
    /// second one. Reserved, foreign, malformed, or missing-phase history
    /// remains restore-only.
    private func recoveryBudgetAllowsReconnect(
        _ state: AppliedState,
        reservationEntries: [UUID],
        store: RecoveryAuthorityStore
    ) -> Bool {
        switch store.recoveryBudgetRecord() {
        case .absent:
            return !reservationEntries.contains(state.sessionID)
        case let .valid(budget):
            return budget.sessionID == state.sessionID
                && budget.phase == .spent
                && reservationEntries.contains(state.sessionID)
        case .invalid:
            return false
        }
    }

    private func recoverLegacyJournal(
        _ journal: LegacyRecoveryJournal,
        _ store: RecoveryAuthorityStore,
        _ transaction: VerifiedRootStateDirectory.Transaction
    ) -> RecoveryAssessment {
        let priorProof = store.proofRecord()
        let migratedProof: RecoveryProof?
        switch priorProof {
        case .invalid:
            return required(store, transaction, "invalid-recovery-proof")
        case let .valid(proof) where proof.kind != .recoveryRequired && proof.kind != .migrated:
            return required(store, transaction, "legacy-proof-conflict")
        case let .valid(proof) where proof.kind == .migrated:
            migratedProof = proof
        case .absent, .valid:
            migratedProof = nil
        }

        if let migratedProof {
            // Proof publication precedes the proof-published journal update.
            // Therefore only native-safe/proof-published lineage can replay an
            // existing migrated proof; prepared+proof is an impossible state.
            guard migratedProof.sessionID == nil,
                  migratedProof.reason == journal.proofReason,
                  journal.phase == .nativeSafe || journal.phase == .proofPublished
            else { return required(store, transaction, "legacy-proof-journal-mismatch") }
        } else if journal.phase == .proofPublished {
            // This phase is written only after an exact migrated proof has
            // already been verified. Absence cannot be repaired by guessing.
            return required(store, transaction, "legacy-proof-missing")
        }

        // Read every required native field before the first setter. A nil,
        // negative, or out-of-contract value preserves all evidence and makes
        // no mutation at all.
        guard let sleepDisabled = power.sleepDisabled() else {
            return required(store, transaction, "legacy-sleep-disabled-unknown")
        }
        let proofAlreadyPublished = migratedProof != nil
        let effectivePhase: LegacyRecoveryJournal.Phase = proofAlreadyPublished ? .proofPublished : journal.phase
        let acCurrent = journal.acTarget == nil ? nil : power.acSleepMinutes()
        let batteryCurrent = journal.batteryTarget == nil ? nil : power.batterySleepMinutes()

        if let migratedProof {
            // Crash-after-proof replay is observation-only. The proof and the
            // journal's dispositions are immutable; exact native drift fails
            // closed and retains both artifacts for administrator review.
            guard sleepDisabled == false,
                  publishedLegacyDispositionMatches(
                    target: journal.acTarget,
                    current: acCurrent,
                    disposition: journal.acDisposition
                  ),
                  publishedLegacyDispositionMatches(
                    target: journal.batteryTarget,
                    current: batteryCurrent,
                    disposition: journal.batteryDisposition
                  )
            else { return required(store, transaction, "legacy-post-proof-native-drift") }

            let cleanupJournal: LegacyRecoveryJournal
            if journal.phase == .nativeSafe {
                cleanupJournal = LegacyRecoveryJournal(
                    phase: .proofPublished,
                    ownsSleepDisabled: journal.ownsSleepDisabled,
                    acTarget: journal.acTarget,
                    batteryTarget: journal.batteryTarget,
                    acDisposition: journal.acDisposition,
                    batteryDisposition: journal.batteryDisposition
                )
                guard store.publishJournal(cleanupJournal, transaction).isVerified else {
                    return required(store, transaction, "legacy-proof-journal-unverified")
                }
            } else {
                cleanupJournal = journal
            }

            guard store.removeLegacyPowerEvidence(
                expectedAC: cleanupJournal.acTarget,
                expectedBattery: cleanupJournal.batteryTarget,
                transaction
            ) else {
                return required(store, transaction, "legacy-evidence-removal-unverified")
            }
            switch store.removeJournal(expected: cleanupJournal, transaction) {
            case .removed:
                projectStatus(state: "inactive", reason: migratedProof.reason, sessionID: nil,
                              store: store, transaction: transaction)
                return .migratedIdle(migratedProof.reason)
            case .alreadyAbsent:
                return required(store, transaction, "legacy-journal-disappeared")
            case .removalUnverified:
                return required(store, transaction, "legacy-journal-removal-unverified")
            case .unsafeEntry, .recoveryRequired, .transactionInactive, .reentrant:
                return required(store, transaction, "legacy-journal-removal-unsafe")
            }
        }

        guard let acPlan = legacyTimerPlan(
                target: journal.acTarget,
                current: acCurrent,
                prior: journal.acDisposition,
                phase: effectivePhase
              ),
              let batteryPlan = legacyTimerPlan(
                target: journal.batteryTarget,
                current: batteryCurrent,
                prior: journal.batteryDisposition,
                phase: effectivePhase
              )
        else { return required(store, transaction, "legacy-timer-state-unknown") }

        if sleepDisabled {
            guard journal.ownsSleepDisabled,
                  journal.phase == .prepared,
                  !proofAlreadyPublished
            else {
                // Helper/plist/history presence alone never owns a global
                // override, and completed migration never consumes ownership a
                // second time after another actor changes native state.
                return required(store, transaction, "legacy-sleep-override-ambiguous")
            }
            do {
                try power.setSleepDisabled(false)
            } catch HelperPowerMutationError.containmentPending {
                return required(store, transaction, "containment-pending")
            } catch {
                // A contained pmset error is completion-indeterminate. The
                // live property is the sole reconciliation evidence; never
                // retry this global setter.
                guard power.sleepDisabled() == false else {
                    return required(store, transaction, "legacy-sleep-restore-failed")
                }
            }
            guard power.sleepDisabled() == false else {
                return required(store, transaction, "legacy-sleep-postcondition-unknown")
            }
        }

        let preliminaryACDisposition: LegacyRecoveryJournal.TimerDisposition
        switch applyLegacyTimerPlan(acPlan, setter: power.setACSleepMinutes, reread: power.acSleepMinutes) {
        case let .success(disposition): preliminaryACDisposition = disposition
        case let .failure(reason): return required(store, transaction, reason)
        }
        guard store.containmentReceiptRecord() == .absent else {
            return required(store, transaction, "containment-pending")
        }
        let preliminaryBatteryDisposition: LegacyRecoveryJournal.TimerDisposition
        switch applyLegacyTimerPlan(
            batteryPlan,
            setter: power.setBatterySleepMinutes,
            reread: power.batterySleepMinutes
        ) {
        case let .success(disposition): preliminaryBatteryDisposition = disposition
        case let .failure(reason): return required(store, transaction, reason)
        }
        guard store.containmentReceiptRecord() == .absent else {
            return required(store, transaction, "containment-pending")
        }

        // Bind the journal to one final observation even for equal/satisfied
        // plans that needed no setter. This records a late positive value as
        // superseding evidence instead of incorrectly calling it satisfied.
        guard let acDisposition = verifiedLegacyTimerDisposition(
                target: journal.acTarget,
                current: journal.acTarget == nil ? nil : power.acSleepMinutes(),
                preliminary: preliminaryACDisposition
              ),
              let batteryDisposition = verifiedLegacyTimerDisposition(
                target: journal.batteryTarget,
                current: journal.batteryTarget == nil ? nil : power.batterySleepMinutes(),
                preliminary: preliminaryBatteryDisposition
              )
        else { return required(store, transaction, "legacy-timer-final-state-unknown") }

        guard power.sleepDisabled() == false else {
            return required(store, transaction, "legacy-native-idle-unverified")
        }
        let safe = LegacyRecoveryJournal(
            phase: .nativeSafe,
            ownsSleepDisabled: journal.ownsSleepDisabled,
            acTarget: journal.acTarget,
            batteryTarget: journal.batteryTarget,
            acDisposition: acDisposition,
            batteryDisposition: batteryDisposition
        )
        let cleanupJournal: LegacyRecoveryJournal
        if journal.phase == .proofPublished {
            guard safe.acDisposition == journal.acDisposition,
                  safe.batteryDisposition == journal.batteryDisposition
            else { return required(store, transaction, "legacy-post-proof-native-drift") }
            cleanupJournal = journal
        } else {
            guard store.publishJournal(safe, transaction).isVerified else {
                return required(store, transaction, "legacy-safe-journal-unverified")
            }
            cleanupJournal = LegacyRecoveryJournal(
                phase: .proofPublished,
                ownsSleepDisabled: safe.ownsSleepDisabled,
                acTarget: safe.acTarget,
                batteryTarget: safe.batteryTarget,
                acDisposition: safe.acDisposition,
                batteryDisposition: safe.batteryDisposition
            )
        }

        let proof = RecoveryProof(kind: .migrated, sessionID: nil, reason: cleanupJournal.proofReason)
        let proofOutcome = store.publishProof(proof, transaction)
        guard proofOutcome.isVerified else {
            return required(store, transaction, publicationReason("legacy-proof", proofOutcome))
        }
        if journal.phase != .proofPublished {
            guard store.publishJournal(cleanupJournal, transaction).isVerified else {
                return required(store, transaction, "legacy-proof-journal-unverified")
            }
        }
        guard store.removeLegacyPowerEvidence(
            expectedAC: cleanupJournal.acTarget,
            expectedBattery: cleanupJournal.batteryTarget,
            transaction
        ) else {
            return required(store, transaction, "legacy-evidence-removal-unverified")
        }
        switch store.removeJournal(expected: cleanupJournal, transaction) {
        case .removed:
            projectStatus(state: "inactive", reason: proof.reason, sessionID: nil,
                          store: store, transaction: transaction)
            return .migratedIdle(proof.reason)
        case .alreadyAbsent:
            return required(store, transaction, "legacy-journal-disappeared")
        case .removalUnverified:
            return required(store, transaction, "legacy-journal-removal-unverified")
        case .unsafeEntry, .recoveryRequired, .transactionInactive, .reentrant:
            return required(store, transaction, "legacy-journal-removal-unsafe")
        }
    }

    private enum LegacyTimerPlan {
        case notRequired
        case retain(LegacyRecoveryJournal.TimerDisposition)
        case restore(Int)
    }

    private enum LegacyTimerApplication {
        case success(LegacyRecoveryJournal.TimerDisposition)
        case failure(String)
    }

    private func legacyTimerPlan(
        target: Int?,
        current: Int?,
        prior: LegacyRecoveryJournal.TimerDisposition,
        phase: LegacyRecoveryJournal.Phase
    ) -> LegacyTimerPlan? {
        guard let target else { return prior == .notRequired ? .notRequired : nil }
        guard target >= 0, target <= 1_440,
              let current, current >= 0, current <= 1_440
        else { return nil }

        // Once a durable safe/proof phase or superseded disposition exists,
        // migration is observation-only forever. This is the no-rearm rule.
        if phase != .prepared || prior != .pending {
            if current == target { return .retain(prior == .restored ? .restored : .satisfied) }
            if current > 0 { return .retain(.superseded(current)) }
            return nil
        }
        if current == target { return .retain(.satisfied) }
        if current == 0, target > 0 { return .restore(target) }
        if current > 0 { return .retain(.superseded(current)) }
        // target == 0/current == 0 was handled by equality.
        return nil
    }

    private func applyLegacyTimerPlan(
        _ plan: LegacyTimerPlan,
        setter: (Int) throws -> Void,
        reread: () -> Int?
    ) -> LegacyTimerApplication {
        switch plan {
        case .notRequired:
            return .success(.notRequired)
        case let .retain(disposition):
            return .success(disposition)
        case let .restore(target):
            // Close the read/plan/set race. Another power-management actor may
            // have installed a positive timer after the initial all-fields
            // snapshot; preserve that value instead of overwriting it.
            guard let boundary = reread(), boundary >= 0, boundary <= 1_440 else {
                return .failure("legacy-timer-postcondition-unknown")
            }
            if boundary == target { return .success(.satisfied) }
            // A positive value that appeared between planning and mutation is
            // externally owned state. Preserve it and keep the recovery
            // record actionable; completing this migration would falsely
            // attest that our planned rollback reached a stable conclusion.
            if boundary > 0 { return .failure("legacy-timer-superseded") }
            guard boundary == 0, target > 0 else {
                return .failure("legacy-timer-restore-unverified")
            }
            do {
                try setter(target)
            } catch {
                // Contained pmset may have completed before reporting an
                // ambiguous result. Re-read below and accept only an exact
                // target or an externally superseding positive value.
            }
            guard let current = reread(), current >= 0, current <= 1_440 else {
                return .failure("legacy-timer-postcondition-unknown")
            }
            if current == target { return .success(.restored) }
            if current > 0 { return .failure("legacy-timer-superseded") }
            return .failure("legacy-timer-restore-unverified")
        }
    }

    private func verifiedLegacyTimerDisposition(
        target: Int?,
        current: Int?,
        preliminary: LegacyRecoveryJournal.TimerDisposition
    ) -> LegacyRecoveryJournal.TimerDisposition? {
        guard let target else { return preliminary == .notRequired ? .notRequired : nil }
        guard target >= 0, target <= 1_440,
              let current, current >= 0, current <= 1_440
        else { return nil }
        if current == target {
            return preliminary == .restored ? .restored : .satisfied
        }
        if current > 0 { return .superseded(current) }
        return nil
    }

    private func publishedLegacyDispositionMatches(
        target: Int?,
        current: Int?,
        disposition: LegacyRecoveryJournal.TimerDisposition
    ) -> Bool {
        guard let target else { return current == nil && disposition == .notRequired }
        guard target >= 0, target <= 1_440,
              let current, current >= 0, current <= 1_440
        else { return false }
        switch disposition {
        case .satisfied, .restored:
            return current == target
        case let .superseded(value):
            return value > 0 && current == value && value != target
        case .notRequired, .pending:
            return false
        }
    }

    /// A failed publication or withdrawn BEGIN may leave a plan for settings
    /// we never changed. Close it only on independent proof of the original
    /// state. A new zero or override-on can belong to a different writer.
    func closeActivationWithoutWritingPower(
        _ state: AppliedState, store: RecoveryAuthorityStore,
        transaction: VerifiedRootStateDirectory.Transaction, reason: String
    ) -> RecoveryAssessment {
        guard state.payloadShape == .schemaFifteen, store.appliedRecord() == .privateAuthority(state),
              store.containmentReceiptRecord() == .absent, store.journalRecord() == .absent,
              store.recoveryBudgetRecord() == .absent,
              case let .privateAuthority(entries, _) = store.ledger(RecoveryAuthorityStore.terminalBasename),
              priorProofAllowsActiveState(store.proofRecord(), state: state, terminalEntries: entries),
              store.recordTerminal(state.sessionID, into: RecoveryAuthorityStore.terminalBasename,
                                   transaction: transaction).isVerified
        else { return required(store, transaction, "active-proof-conflict") }
        guard let current = strictSnapshot(), !current.sleepDisabled, current.matches(state, reason: nil) else {
            return requiredAfterCurrentTerminal(state, store, transaction, "activation-precondition-changed")
        }
        return finishTerminalRollback(state, store, transaction, reason: reason)
    }

    private func terminalizeAndRestore(
        _ state: AppliedState,
        _ store: RecoveryAuthorityStore,
        _ transaction: VerifiedRootStateDirectory.Transaction,
        reason: String,
        confirmedActivation: ConfirmedActivation? = nil,
        budgetSettled: Bool = true
    ) -> RecoveryAssessment {
        // Ordering is an authority invariant: terminal record first, then the
        // exact restore, a fresh postcondition, proof, applied removal, and only
        // then the non-authoritative status projection.
        // A terminal receipt is global safe-idle evidence, never merely a
        // statement about changes this record owned.  In particular a legacy
        // no-op/AC-only record must not erase itself while an unrelated actor
        // still owns the global SleepDisabled override.
        let sample = strictSnapshot()
        // An earlier competing edit permanently relinquished this timer.
        // Fence it even if the next native observation is missing. An
        // automatic retry must never treat a later zero as ours again.
        guard sample != nil || confirmedActivation?.observedDrift != nil else {
            return required(store, transaction, "power-precondition-unknown")
        }
        if !state.changedSleepDisabled && sample?.sleepDisabled == true {
            return required(store, transaction, "unowned-sleep-override-active")
        }
        let terminal = store.recordTerminal(
            state.sessionID,
            into: RecoveryAuthorityStore.terminalBasename,
            transaction: transaction
        )
        guard terminal.isVerified else {
            return required(store, transaction, publicationReason("terminal-publication", terminal))
        }

        guard let before = sample else {
            return requiredAfterCurrentTerminal(state, store, transaction, "restore-precondition-changed")
        }
        if let confirmedActivation {
            // An interrupted correction might own the current override or
            // might have yielded to an external writer. Dropping the witness
            // here would also lose an earlier observation of a changed timer.
            guard budgetSettled else {
                return requiredAfterCurrentTerminal(state, store, transaction, "restore-precondition-changed")
            }
            return restoreConfirmedSession(confirmedActivation, before: before, store: store,
                                           transaction: transaction, reason: reason)
        }

        if state.changedACSleep {
            guard let original = state.originalACSleep,
                  before.acSleepMinutes == 0 || before.acSleepMinutes == original
            else { return requiredAfterCurrentTerminal(state, store, transaction, "power-precondition-conflict") }
        }
        if state.changedBatterySleep {
            guard let original = state.originalBatterySleep,
                  let current = before.batterySleepMinutes,
                  current == 0 || current == original
            else { return requiredAfterCurrentTerminal(state, store, transaction, "battery-precondition-conflict") }
        }

        var mutationResultIndeterminate = false
        do {
            if state.changedSleepDisabled, before.sleepDisabled {
                try power.setSleepDisabled(false)
            }
            if state.changedACSleep, before.acSleepMinutes == 0, let original = state.originalACSleep {
                guard let boundary = power.acSleepMinutes() else {
                    return requiredAfterCurrentTerminal(state, store, transaction, "ac-setter-boundary-unknown")
                }
                if boundary == 0 {
                    try power.setACSleepMinutes(original)
                } else if boundary != original {
                    return requiredAfterCurrentTerminal(state, store, transaction, "ac-setter-boundary-conflict")
                }
            }
            if state.changedBatterySleep, before.batterySleepMinutes == 0, let original = state.originalBatterySleep {
                guard let boundary = power.batterySleepMinutes() else {
                    return requiredAfterCurrentTerminal(state, store, transaction, "battery-setter-boundary-unknown")
                }
                if boundary == 0 {
                    try power.setBatterySleepMinutes(original)
                } else if boundary != original {
                    return requiredAfterCurrentTerminal(state, store, transaction, "battery-setter-boundary-conflict")
                }
            }
        } catch HelperPowerMutationError.containmentPending {
            return requiredAfterCurrentTerminal(state, store, transaction, "containment-pending")
        } catch {
            // The contained pmset runner can fail after the direct command has
            // committed. Do not retry a restore setter: the exact full native
            // snapshot below is the sole reconciliation authority.
            mutationResultIndeterminate = true
        }

        guard let after = strictSnapshot(),
              after.sleepDisabled == false,
              (!state.changedACSleep || after.acSleepMinutes == state.originalACSleep),
              (!state.changedBatterySleep || after.batterySleepMinutes == state.originalBatterySleep)
        else {
            return requiredAfterCurrentTerminal(
                state,
                store,
                transaction,
                mutationResultIndeterminate ? "owned-restore-indeterminate" : "restore-postcondition-unknown"
            )
        }

        return finishTerminalRollback(state, store, transaction, reason: reason)
    }

    /// Only reached on the first terminal transition of a verified, live
    /// generation. Startup, migration and operator retries cannot opt in.
    private func restoreConfirmedSession(
        _ activation: ConfirmedActivation,
        before: Snapshot,
        store: RecoveryAuthorityStore,
        transaction: VerifiedRootStateDirectory.Transaction,
        reason: String
    ) -> RecoveryAssessment {
        let state = activation.state
        func unresolved(_ issue: SleepRecoveryIssue) -> RecoveryAssessment {
            requiredAfterCurrentTerminal(state, store, transaction, issue.rawValue)
        }
        guard !(activation.sawOverrideOff && before.sleepDisabled),
              var timers = SleepTimerRestoration(activation: activation,
                                                 ac: before.acSleepMinutes, battery: before.batterySleepMinutes)
        else { return unresolved(.restorationChanged) }

        var indeterminate = false
        do {
            if before.sleepDisabled {
                guard let stillDisabled = power.sleepDisabled() else { return unresolved(.restorationChanged) }
                if stillDisabled { try power.setSleepDisabled(false) }
            }
            try timers.restore(using: power)
        } catch HelperPowerMutationError.containmentPending {
            return requiredAfterCurrentTerminal(state, store, transaction, "containment-pending")
        } catch is SleepTimerRestoration.ChangedReading {
            return unresolved(.timerChanged)
        } catch {
            // A command can throw after committing. Only a complete fresh
            // observation can settle it. Never issue another setter here.
            indeterminate = true
        }
        guard let after = strictSnapshot(), !after.sleepDisabled,
              timers.matches(ac: after.acSleepMinutes, battery: after.batterySleepMinutes)
        else { return unresolved(indeterminate ? .resultIndeterminate : .resultUnknown) }
        return finishTerminalRollback(state, store, transaction, reason: timers.preserved?.rawValue ?? reason)
    }

    private func finishTerminalRollback(
        _ state: AppliedState,
        _ store: RecoveryAuthorityStore,
        _ transaction: VerifiedRootStateDirectory.Transaction,
        reason: String
    ) -> RecoveryAssessment {
        let proof = RecoveryProof(kind: .terminal, sessionID: state.sessionID, reason: reason)
        let proofOutcome: RecoveryPublicationOutcome
        if case let .valid(prior) = store.proofRecord(), prior.kind == .migrated {
            proofOutcome = store.publishCurrentTerminalProof(state: state, reason: reason, transaction)
        } else {
            proofOutcome = store.publishProof(proof, transaction)
        }
        guard proofOutcome.isVerified else {
            return requiredAfterCurrentTerminal(state, store, transaction, publicationReason("recovery-proof", proofOutcome))
        }

        guard store.removeLegacyPowerEvidence(transaction) else {
            return terminalCleanupPending("legacy-evidence-removal-unverified")
        }
        guard removeRecoveryBudgetAtTerminal(state, store, transaction) else {
            return terminalCleanupPending("recovery-budget-removal-unverified")
        }

        switch store.removeApplied(expected: state, transaction) {
        case .removed:
            // A verified rollback stands even if retiring an older audit leaf
            // needs to be retried during the next idle recovery.
            _ = retireHistoricalBudgetAtIdle(terminalSession: state.sessionID, store, transaction)
            // Projection failure cannot change the already-durable authority
            // result. The next reader reconstructs state from proof + ledger.
            projectStatus(state: "terminal", reason: reason, sessionID: state.sessionID,
                          store: store, transaction: transaction)
            return .terminalIdle(state.sessionID, reason)
        case .alreadyAbsent:
            // We read this exact public leaf under the same cooperative lock;
            // disappearance is a bypass/uncertainty, not clean idempotence.
            return terminalCleanupPending("applied-disappeared-during-recovery")
        case .removalUnverified:
            return terminalCleanupPending("applied-removal-unverified")
        case .unsafeEntry, .recoveryRequired, .transactionInactive, .reentrant:
            return terminalCleanupPending("applied-removal-unsafe")
        }
    }

    /// A terminal proof can be durable before the applied leaf is removed. This
    /// replay path is intentionally mutation-free for power: exact terminal
    /// proof/latest-ledger/native-safe facts may resume only descriptor-checked
    /// cleanup, including an orphaned quarantine from a prior remove attempt.
    private func replayTerminalCleanup(
        _ state: AppliedState,
        _ store: RecoveryAuthorityStore,
        _ transaction: VerifiedRootStateDirectory.Transaction,
        terminalEntries: [UUID]
    ) -> RecoveryAssessment {
        guard case let .valid(proof) = store.proofRecord(),
              proof.kind == .terminal,
              proof.sessionID == state.sessionID,
              terminalEntries.last == state.sessionID,
              let snapshot = strictSnapshot(),
              snapshot.sleepDisabled == false,
              snapshot.matches(state, reason: proof.reason)
        else { return required(store, transaction, "terminal-replay-proof-or-native-mismatch") }
        guard store.removeLegacyPowerEvidence(transaction) else {
            return terminalCleanupPending("legacy-evidence-removal-unverified")
        }
        guard removeRecoveryBudgetAtTerminal(state, store, transaction) else {
            return terminalCleanupPending("recovery-budget-removal-unverified")
        }
        switch store.removeApplied(expected: state, transaction) {
        case .removed:
            _ = retireHistoricalBudgetAtIdle(terminalSession: state.sessionID, store, transaction)
            projectStatus(state: "terminal", reason: proof.reason, sessionID: state.sessionID,
                          store: store, transaction: transaction)
            return .terminalIdle(state.sessionID, proof.reason)
        case .alreadyAbsent:
            return terminalCleanupPending("applied-disappeared-during-recovery")
        case .removalUnverified:
            return terminalCleanupPending("applied-removal-unverified")
        case .unsafeEntry, .recoveryRequired, .transactionInactive, .reentrant:
            return terminalCleanupPending("applied-removal-unsafe")
        }
    }

    /// Once terminal proof is verified, an uncertain cleanup boundary must not
    /// overwrite it with recovery-required: that would erase the sole exact
    /// authorization needed to resume no-power-mutation cleanup after a crash.
    private func terminalCleanupPending(_ reason: String) -> RecoveryAssessment {
        .recoveryRequired(reason)
    }

    @discardableResult
    private func projectStatus(
        state: String,
        reason: String,
        sessionID: UUID?,
        store: RecoveryAuthorityStore,
        transaction: VerifiedRootStateDirectory.Transaction
    ) -> Bool {
        guard StatusProjectionDispatcher.enqueue(state: state, reason: reason, sessionID: sessionID,
                                                 store: store, transaction: transaction, configuration: configuration,
                                                 storeFactory: storeFactory,
                                                 writer: statusProjectionWriter) else {
            // The diagnostic queue can be reconstructed. Never destroy the
            // only proof that an already removed applied record is terminal.
            if state != "terminal" {
                _ = store.markRecoveryRequired("status-projection-enqueue-failed", transaction)
            }
            return false
        }
        return true
    }

    /// Budget evidence is retained through terminal proof and the verified
    /// native-safe snapshot, then removed only as part of cleanup. This keeps
    /// a crash before proof fail-closed and lets post-proof cleanup replay
    /// safely tolerate an already-removed exact budget inode.
    private func removeRecoveryBudgetAtTerminal(
        _ state: AppliedState,
        _ store: RecoveryAuthorityStore,
        _ transaction: VerifiedRootStateDirectory.Transaction
    ) -> Bool {
        switch store.recoveryBudgetRecord() {
        case .absent:
            return true
        case let .valid(budget):
            // An older generation's budget can only retire after the current
            // applied state has been removed and both histories agree.
            guard budget.sessionID == state.sessionID else { return true }
            switch store.removeRecoveryBudget(expected: budget, transaction) {
            case .removed: return true
            case .alreadyAbsent, .removalUnverified, .unsafeEntry, .recoveryRequired,
                 .transactionInactive, .reentrant: return false
            }
        case .invalid:
            return false
        }
    }

    /// The private ledgers retain the prior terminal and reservation receipts.
    /// Only a fully spent leaf tied to that older history can be retired here.
    private func retireHistoricalBudgetAtIdle(
        terminalSession: UUID,
        _ store: RecoveryAuthorityStore,
        _ transaction: VerifiedRootStateDirectory.Transaction
    ) -> Bool {
        guard case let .valid(budget) = store.recoveryBudgetRecord(), budget.phase == .spent,
              budget.sessionID != terminalSession,
              store.appliedRecord() == .missing,
              store.containmentReceiptRecord() == .absent, store.journalRecord() == .absent,
              case let .valid(proof) = store.proofRecord(), proof.kind == .terminal,
              proof.sessionID == terminalSession,
              case let .privateAuthority(terminal, _) = store.ledger(RecoveryAuthorityStore.terminalBasename),
              terminal.last == terminalSession, terminal.dropLast().contains(budget.sessionID),
              case let .privateAuthority(reservations, _) = store.ledger(RecoveryAuthorityStore.reservationBasename),
              reservations.contains(budget.sessionID),
              strictSnapshot()?.sleepDisabled == false
        else { return true }

        return store.removeRecoveryBudget(expected: budget, transaction) == .removed
    }

    private func requiredAfterCurrentTerminal(
        _ state: AppliedState,
        _ store: RecoveryAuthorityStore,
        _ transaction: VerifiedRootStateDirectory.Transaction,
        _ reason: String
    ) -> RecoveryAssessment {
        // This is deliberately narrower than `required`: only an exact current
        // schema-3 applied record with its newly recorded latest terminal can
        // replace a migrated proof. Legacy migration itself remains immutable.
        _ = store.publishCurrentRecoveryRequired(state: state, reason: reason, transaction)
        return required(store, transaction, reason)
    }

    private func assessIdle(
        _ store: RecoveryAuthorityStore,
        permitDetachedContainmentRecovery: Bool = false,
        onUnverified: (String) -> RecoveryAssessment
    ) -> RecoveryAssessment {
        guard case let .privateAuthority(terminalEntries, _) = store.ledger(RecoveryAuthorityStore.terminalBasename),
              case let .privateAuthority(reservationEntries, _) = store.ledger(RecoveryAuthorityStore.reservationBasename)
        else { return onUnverified("invalid-private-ledger") }
        guard store.appliedRecord() == .missing else {
            return onUnverified("applied-state-ambiguous")
        }
        guard let snapshot = strictSnapshot() else {
            return onUnverified("idle-power-state-unknown")
        }
        guard snapshot.sleepDisabled == false else {
            // No applied authority means LidSwitch cannot prove ownership of a
            // live global override. Never clear it from an idle assessment,
            // and never call that state pristine or terminal-safe.
            return onUnverified("idle-sleep-override-active")
        }
        guard let proof = store.proof() else {
            return onUnverified("missing-recovery-proof")
        }

        switch proof.kind {
        case .pristine:
            // Bootstrap is safe only while both history ledgers are exactly
            // empty and no applied authority exists.
            guard terminalEntries.isEmpty, reservationEntries.isEmpty else {
                return onUnverified("pristine-history-conflict")
            }
            return .pristineIdle
        case .terminal:
            guard let session = proof.sessionID, terminalEntries.last == session else {
                return onUnverified("terminal-proof-ledger-mismatch")
            }
            return .terminalIdle(session, proof.reason)
        case .migrated:
            guard terminalEntries.isEmpty, reservationEntries.isEmpty else {
                return onUnverified("migrated-history-conflict")
            }
            return .migratedIdle(proof.reason)
        case .detachedSafeIdle:
            guard terminalEntries.isEmpty, reservationEntries.isEmpty else {
                return onUnverified("detached-history-conflict")
            }
            return .detachedIdle(proof.reason)
        case .detachedTransitionPending:
            // This is the sole retryable transition fence. Its parser accepts
            // only the four dispositions emitted by the helper after a
            // verified safe-idle conclusion, and each disposition must still
            // satisfy the exact ledger shape that produced it. A generic
            // recovery-required proof never takes this path.
            guard permitDetachedContainmentRecovery,
                  let disposition = proof.detachedTransitionDisposition
            else { return .recoveryRequired(proof.reason) }

            let assessment: RecoveryAssessment
            switch disposition {
            case .pristine:
                guard terminalEntries.isEmpty, reservationEntries.isEmpty else {
                    return onUnverified("detached-transition-pristine-history-conflict")
                }
                assessment = .pristineIdle
            case .migrated:
                guard terminalEntries.isEmpty, reservationEntries.isEmpty else {
                    return onUnverified("detached-transition-migrated-history-conflict")
                }
                assessment = .migratedIdle("legacy-transition-retry")
            case .detached:
                guard terminalEntries.isEmpty, reservationEntries.isEmpty else {
                    return onUnverified("detached-transition-detached-history-conflict")
                }
                assessment = .detachedIdle("containment-extinguished-detached-safe-idle")
            case .terminal:
                guard let session = proof.sessionID, terminalEntries.last == session else {
                    return onUnverified("detached-transition-terminal-ledger-mismatch")
                }
                assessment = .terminalIdle(session, "detached-transition-retry")
            }
            // Keep the typed fence durable while the caller establishes its
            // reconciliation timer and persists the public-status task.  The
            // installed helper publishes the restored proof last, under this same
            // root transaction; a process death before that point therefore
            // relaunches recovery-listener-only instead of silently becoming
            // ready from a partially completed transition.
            return assessment
        case .recoveryRequired:
            // Only an installed-helper detached RESTORE may clear the exact
            // extinction fence written below. It still requires the same
            // fresh, known-power safe-idle snapshot and empty session ledgers;
            // no generic recovery-required proof is reclassified.
            guard permitDetachedContainmentRecovery,
                  proof == .containmentExtinguished,
                  terminalEntries.isEmpty,
                  reservationEntries.isEmpty
            else { return .recoveryRequired(proof.reason) }
            let detached = RecoveryProof(
                kind: .detachedSafeIdle,
                sessionID: nil,
                reason: "containment-extinguished-detached-safe-idle"
            )
            // This exact containment fence is consumed only after the helper
            // has started normal reconciliation and durably enqueued status.
            // Until that final publication, relaunch remains recovery-only.
            return .detachedIdle(detached.reason)
        }
    }

    private func required(
        _ store: RecoveryAuthorityStore,
        _ transaction: VerifiedRootStateDirectory.Transaction,
        _ reason: String
    ) -> RecoveryAssessment {
        // This typed root-only proof is the authority result. A publication
        // fault may make even that conclusion unverified; earlier terminal,
        // applied, proof, or quarantine evidence is deliberately retained.
        switch store.proofRecord() {
        case .invalid:
            break
        case let .valid(proof) where proof.kind == .recoveryRequired || proof.kind == .migrated:
            break
        case .absent, .valid:
            _ = store.markRecoveryRequired(reason, transaction)
        }
        projectStatus(state: "recovery-required", reason: reason, sessionID: nil,
                      store: store, transaction: transaction)
        return .recoveryRequired(reason)
    }

    /// An expired lease and a reboot use different monotonic time origins.
    /// Startup only observes extinction. A bounded rollback tick in the original
    /// daemon can also collect its exact exited child after a slow cleanup. No
    /// signal or power setter is reachable here. A live owner keeps its claim.
    func verifyTerminalContainment(
        store: RecoveryAuthorityStore,
        allowExitedChildReap: Bool = false,
        observe: (ContainedProcessReceipt) -> ContainedProcessCleanupMachine.Observation =
            ContainedProcessRunner.cleanupObservation
    ) {
        guard store.containmentReceiptRecord() != .absent else { return }
        if verifyPendingContainmentRemoval(store: store) { return }
        func candidate() -> ContainedProcessReceipt? {
            guard case let .privateAuthority(state) = store.appliedRecord(),
                  state.isReconnectable, state.payloadShape == .schemaFifteen,
                  let owner = state.owner, owner.euid == configuration.expectedOwnerUID,
                  let boot = bootIdentity(), let currentBoot = UUID(uuidString: boot),
                  let oldBoot = UUID(uuidString: owner.bootID),
                  case let .privateAuthority(terminal, _) = store.ledger(RecoveryAuthorityStore.terminalBasename),
                  terminal.last == state.sessionID,
                  case .privateAuthority = store.ledger(RecoveryAuthorityStore.reservationBasename),
                  store.journalRecord() == .absent, store.recoveryBudgetRecord() != .invalid,
                  case let .valid(proof) = store.proofRecord(),
                  proof.kind == .recoveryRequired || (proof.kind == .terminal && proof.sessionID == state.sessionID)
            else { return nil }
            if let closed = store.extinguishedContainmentReceipt() { return closed }
            guard case let .valid(current) = store.containmentReceiptRecord(),
                  current.phase == .term || current.phase == .kill || current.phase == .ambiguous,
                  oldBoot != currentBoot ||
                    current.ownerDeadlineNanoseconds < UInt64(max(0, MonotonicClock.seconds()) * 1_000_000_000)
            else { return nil }
            return current
        }
        guard let receipt = store.withTransaction({ _ in candidate() }) ?? nil,
              let owner = receipt.cleanupOwnerToken else { return }
        let observation = observe(receipt)
        if allowExitedChildReap, observation == .exitedDirectChildExact, !receipt.leaderReaped,
           receipt.reapAttemptCount < 8 || !receipt.exitedLeaderReapAttempted {
            // Treat the first observation only as a reason to check again.
            // Re-read all private evidence under the lock before claiming.
            // The ordinary detached path requires another full inventory,
            // persists the attempt and revalidates the child before waitpid.
            Self.reconcileExtinctExpiredContainment(
                store: store, eligible: { current in current == receipt && candidate() == receipt }
            )
            return
        }
        guard ContainedProcessCleanupMachine.next(
            receipt: receipt, owner: owner, now: .max, observation: observation
        ) == .extinguished else { return }
        _ = store.withTransaction { transaction in
            guard candidate() == receipt else { return false }
            return Self.retireExtinctContainmentReceipt(
                receipt, owner: owner, store: store, transaction: transaction
            )
        }
    }

    private struct PendingContainmentRemoval: Equatable {
        let receipt: ContainedProcessReceipt
        let applied: AppliedState
        let proof: RecoveryProof
        let terminal: [UUID]
        let reservations: [UUID]
        let budget: RecoveryAuthorityStore.BudgetRecord
        let power: Snapshot
    }

    private static func observePendingQuarantineExtinction(_ receipt: ContainedProcessReceipt) -> Bool {
        // Reuse the complete process observation with an expired, in-memory
        // claim. Only an empty, exact membership proof can return extinction.
        // Neither the claim nor a signal or reap action is issued.
        let owner = UUID()
        guard let observation = receipt.claimed(by: owner, until: 1) else { return false }
        return ContainedProcessRunner.cleanupStep(receipt: observation, owner: owner, now: .max) == .extinguished
    }

    private func verifyPendingContainmentRemoval(store: RecoveryAuthorityStore) -> Bool {
        // A public receipt stays owned by the runner or its normal cleanup.
        guard store.containmentReceiptRecord() == .invalid else { return false }
        func candidate() -> PendingContainmentRemoval? {
            guard let receipt = store.pendingContainmentRemovalQuarantine(),
                  case let .privateAuthority(state) = store.appliedRecord(),
                  state.isReconnectable, state.payloadShape == .schemaFifteen, state.changedSleepDisabled,
                  let owner = state.owner, owner.euid == configuration.expectedOwnerUID,
                  let boot = bootIdentity(), UUID(uuidString: boot) != nil, UUID(uuidString: owner.bootID) != nil,
                  case let .valid(proof) = store.proofRecord(),
                  case let .privateAuthority(terminal, _) = store.ledger(RecoveryAuthorityStore.terminalBasename),
                  case let .privateAuthority(reservations, _) = store.ledger(RecoveryAuthorityStore.reservationBasename),
                  store.journalRecord() == .absent,
                  recoveryBudgetAllowsReconnect(state, reservationEntries: reservations, store: store),
                  let snapshot = strictSnapshot(), !snapshot.sleepDisabled,
                  state.originalACSleep == nil || snapshot.acSleepMinutes == state.originalACSleep,
                  state.originalBatterySleep == nil || snapshot.batterySleepMinutes == state.originalBatterySleep
            else { return nil }

            if terminal.last == state.sessionID {
                // The terminal ledger is recorded before a rollback setter.
                // A crash here can leave either its failure proof or the
                // preceding proof whose ledger prefix is still intact.
                guard (proof.kind == .terminal && proof.sessionID == state.sessionID)
                    || proof == .containmentExtinguished
                    || (proof.kind == .recoveryRequired && proof.reason == "containment-pending")
                    || priorProofAllowsActiveState(.valid(proof), state: state, terminalEntries: Array(terminal.dropLast()))
                else { return nil }
            } else {
                // A withdrawn BEGIN can leave an applied record before any
                // terminal entry. Keep its committed proof for ordinary rollback.
                guard priorProofAllowsActiveState(.valid(proof), state: state, terminalEntries: terminal) else { return nil }
            }
            return .init(receipt: receipt, applied: state, proof: proof, terminal: terminal,
                         reservations: reservations, budget: store.recoveryBudgetRecord(), power: snapshot)
        }

        guard let observed = store.withTransaction({ _ in candidate() }) ?? nil,
              pendingQuarantineIsExtinct(observed.receipt) else { return false }
        return store.withTransaction { transaction in
            guard candidate() == observed else { return false }
            if observed.terminal.last == observed.applied.sessionID,
               observed.proof.kind != .terminal || observed.proof.sessionID != observed.applied.sessionID {
                // Persist the already verified terminal state before unlink.
                // An interruption after unlink can replay only bookkeeping.
                let reason = "interrupted-containment-release"
                let outcome: RecoveryPublicationOutcome
                if observed.proof.kind == .migrated {
                    outcome = store.publishCurrentTerminalProof(state: observed.applied, reason: reason, transaction)
                } else {
                    outcome = store.publishProof(.init(kind: .terminal, sessionID: observed.applied.sessionID, reason: reason), transaction)
                }
                guard outcome.isVerified else { return false }
            }
            return store.removePendingContainmentRemovalQuarantine(expected: observed.receipt, transaction)
        } ?? false
    }

    /// Claim under RootStateLock, run exactly one signal/reap/inventory action
    /// after releasing it, then compare-and-swap the same token back under the
    /// lock. A queued task is therefore never allowed to wedge XPC or status.
    @discardableResult
    static func reconcileExtinctExpiredContainment(
        store: RecoveryAuthorityStore,
        eligible: (ContainedProcessReceipt) -> Bool = { _ in true },
        clock: () -> UInt64 = { UInt64(max(0, MonotonicClock.seconds()) * 1_000_000_000) },
        cleanupStep: (ContainedProcessReceipt, UUID, UInt64) -> ContainedProcessCleanupMachine.Action = {
            ContainedProcessRunner.cleanupStep(receipt: $0, owner: $1, now: $2)
        },
        reapLeader: (ContainedProcessReceipt) -> ContainedProcessRunner.LeaderReapOutcome = {
            ContainedProcessRunner.reapLeaderOutcome($0)
        }
    ) -> Bool {
        let claimant = UUID()
        guard var receipt = store.withTransaction({ transaction -> ContainedProcessReceipt? in
            if let closed = store.extinguishedContainmentReceipt() { return eligible(closed) ? closed : nil }
            guard case let .valid(current) = store.containmentReceiptRecord(),
                  eligible(current),
                  current.phase == .term || current.phase == .kill || current.phase == .ambiguous
            else { return nil }
            // A contended root lock can take longer than the entire claim.
            // Start the claim only after the protected read, never before it.
            let now = clock()
            return store.claimContainmentReceipt(
                token: current.token,
                owner: claimant,
                now: now,
                until: now &+ 500_000_000,
                transaction
            )
        }) ?? nil, let owner = receipt.cleanupOwnerToken else { return false }
        var action = cleanupStep(receipt, owner, clock())
        if action == .reapLeader {
            // Persist the bounded attempt before the consuming syscall. Only
            // fresh exact direct-child birth and nonconsuming exit proof can
            // reach waitpid; a live or reused process remains fenced.
            guard let attempted = store.withTransaction({ transaction -> ContainedProcessReceipt? in
                guard let next = receipt.recordingReapAttempt(owner: owner, deadline: receipt.ownerDeadlineNanoseconds),
                      store.advanceContainmentReceipt(expected: receipt, next: next, transaction)
                else { return nil }
                return next
            }) ?? nil else { return false }
            guard reapLeader(attempted) == .reaped else { return false }
            guard let reaped = store.withTransaction({ transaction -> ContainedProcessReceipt? in
                guard let next = attempted.markingLeaderReaped(
                    owner: owner, deadline: attempted.ownerDeadlineNanoseconds
                ), store.advanceContainmentReceipt(expected: attempted, next: next, transaction)
                else { return nil }
                return next
            }) ?? nil else { return false }
            receipt = reaped
            action = cleanupStep(receipt, owner, clock())
        }
        // A successful waitpid alone never removes the fence. Every member and
        // the complete recorded group/session must now be freshly absent.
        guard action == .extinguished else { return false }
        return store.withTransaction { transaction in
            retireExtinctContainmentReceipt(
                receipt,
                owner: owner,
                store: store,
                transaction: transaction
            )
        } ?? false
    }

    private static func retireExtinctContainmentReceipt(
        _ receipt: ContainedProcessReceipt,
        owner: UUID,
        store: RecoveryAuthorityStore,
        transaction: VerifiedRootStateDirectory.Transaction
    ) -> Bool {
        if receipt.phase == .extinguished {
            guard store.extinguishedContainmentReceipt() == receipt else { return false }
            return completeExtinguishedReceipt(receipt, store: store, transaction: transaction)
        }
        let closed: ContainedProcessReceipt
        if receipt.leaderReaped {
            closed = receipt
        } else {
            guard let observed = receipt.markingKernelExtinctionVerified(
                owner: owner,
                deadline: receipt.ownerDeadlineNanoseconds
            ), store.advanceContainmentReceipt(expected: receipt, next: observed, transaction)
            else { return false }
            closed = observed
        }
        guard let extinct = closed.advancing(
                to: .extinguished,
                owner: owner,
                deadline: closed.ownerDeadlineNanoseconds
              ),
              store.advanceContainmentReceipt(expected: closed, next: extinct, transaction),
              case let .valid(current) = store.containmentReceiptRecord(), current == extinct
        else { return false }
        return completeExtinguishedReceipt(extinct, store: store, transaction: transaction)
    }

    private static func completeExtinguishedReceipt(
        _ extinct: ContainedProcessReceipt,
        store: RecoveryAuthorityStore,
        transaction: VerifiedRootStateDirectory.Transaction
    ) -> Bool {
        // Preserve a verified non-recovery proof. Otherwise require explicit
        // recovery before removing the fence so reconnect/begin stay blocked.
        switch store.proofRecord() {
        case .invalid: return false
        case .absent:
            guard store.publishProof(.containmentExtinguished, transaction).isVerified else { return false }
        case let .valid(current) where current.kind == .recoveryRequired && current != .containmentExtinguished:
            guard store.publishProof(.containmentExtinguished, transaction).isVerified else { return false }
        case .valid: break
        }
        return store.removeContainmentReceipt(expected: extinct, transaction) == .removed
    }

    static func scheduleContainmentCleanup(
        configuration: HelperServiceConfiguration, owner continuingOwner: UUID? = nil,
        expectedToken: UUID? = nil, lockRetry: Int = 0
    ) {
        containmentCleanupQueue.async {
            guard let store = RecoveryAuthorityStore(supportDirectory: configuration.supportDirectory) else { return }
            // Bind any retry to this command only. The unlocked read cannot
            // authorize work: every action re-reads and claims under the lock.
            guard case let .valid(initial) = store.containmentReceiptRecord(),
                  expectedToken == nil || initial.token == expectedToken else { return }
            let token = initial.token
            func cleanupClock() -> UInt64 { UInt64(max(0, MonotonicClock.seconds()) * 1_000_000_000) }
            let owner = continuingOwner ?? UUID()
            func underLock<T>(_ body: (VerifiedRootStateDirectory.Transaction) -> T) -> T? {
                if let result = store.withTransaction(body) { return result }
                // RootStateLock timed out. Retry the observation only. Durable
                // TERM/KILL/reap latches stay in force on every fresh claim.
                if lockRetry < 3 {
                    containmentCleanupQueue.asyncAfter(deadline: .now() + .milliseconds(250 << lockRetry)) {
                        scheduleContainmentCleanup(configuration: configuration, owner: owner,
                                                   expectedToken: token, lockRetry: lockRetry + 1)
                    }
                }
                return nil
            }
            var liveOwnerDelay: UInt64?
            guard let receipt = underLock({ transaction -> ContainedProcessReceipt? in
                guard case let .valid(current) = store.containmentReceiptRecord(), current.token == token else { return nil }
                let now = cleanupClock()
                if current.cleanupOwnerToken != nil, current.cleanupOwnerToken != owner,
                   current.ownerDeadlineNanoseconds >= now {
                    liveOwnerDelay = current.ownerDeadlineNanoseconds - now
                    return nil
                }
                return store.claimContainmentReceipt(token: current.token, owner: owner, now: now,
                                                     until: now &+ 500_000_000, transaction)
            }) ?? nil else {
                if let liveOwnerDelay {
                    let seconds = max(1, Int(liveOwnerDelay / 1_000_000_000))
                    containmentCleanupQueue.asyncAfter(deadline: .now() + .seconds(seconds)) {
                        scheduleContainmentCleanup(configuration: configuration, expectedToken: token)
                    }
                }
                return
            }
            let action = ContainedProcessRunner.cleanupStep(receipt: receipt, owner: owner, now: cleanupClock())
            switch action {
            case .extinguished:
                _ = underLock { transaction in
                    retireExtinctContainmentReceipt(
                        receipt,
                        owner: owner,
                        store: store,
                        transaction: transaction
                    )
                }
            case .signalKILL:
                // Persist both KILL intent and issued latch before the signal.
                // Restart can therefore reap/advance but never duplicate it.
                let persisted = underLock { transaction -> ContainedProcessReceipt? in
                    if receipt.phase == .kill {
                        guard let issued = receipt.markingKillSignalIssued(owner: owner, deadline: receipt.ownerDeadlineNanoseconds),
                              store.advanceContainmentReceipt(expected: receipt, next: issued, transaction)
                        else { return nil }
                        return issued
                    }
                    guard let intent = receipt.advancing(to: .kill, owner: owner, deadline: receipt.ownerDeadlineNanoseconds),
                          store.advanceContainmentReceipt(expected: receipt, next: intent, transaction),
                          let issued = intent.markingKillSignalIssued(owner: owner, deadline: receipt.ownerDeadlineNanoseconds),
                          store.advanceContainmentReceipt(expected: intent, next: issued, transaction)
                    else { return nil }
                    return issued
                }
                guard let killing = persisted ?? nil else { return }
                ContainedProcessRunner.executeCleanupAction(.signalKILL, receipt: killing)
                containmentCleanupQueue.asyncAfter(deadline: .now() + .milliseconds(250)) {
                    scheduleContainmentCleanup(configuration: configuration, owner: owner, expectedToken: token)
                }
            case .signalTERM:
                // As with KILL, durably latch TERM before issuing it. A crash
                // after this point can observe/reap but cannot send TERM twice.
                let persisted = underLock { transaction -> ContainedProcessReceipt? in
                    guard let marked = receipt.markingTermSignalIssued(owner: owner, deadline: receipt.ownerDeadlineNanoseconds),
                          store.advanceContainmentReceipt(expected: receipt, next: marked, transaction)
                    else { return nil }
                    return marked
                }
                guard let marked = persisted ?? nil else { return }
                ContainedProcessRunner.executeCleanupAction(.signalTERM, receipt: marked)
                containmentCleanupQueue.asyncAfter(deadline: .now() + .milliseconds(250)) {
                    scheduleContainmentCleanup(configuration: configuration, owner: owner, expectedToken: token)
                }
            case .reapLeader:
                // Persist the owner-bound attempt before waitpid. ECHILD,
                // EINTR exhaustion and lost-CAS therefore survive restart as
                // unproven observations; they cannot spin a 250 ms timer
                // forever or become extinction proof.
                let attempted = underLock { transaction -> ContainedProcessReceipt? in
                    guard let next = receipt.recordingReapAttempt(owner: owner, deadline: receipt.ownerDeadlineNanoseconds),
                          store.advanceContainmentReceipt(expected: receipt, next: next, transaction)
                    else { return nil }
                    return next
                }
                guard let attempted = attempted ?? nil else { return }
                guard ContainedProcessRunner.reapLeaderOutcome(attempted) == .reaped else {
                    containmentCleanupQueue.asyncAfter(deadline: .now() + .milliseconds(250)) {
                        scheduleContainmentCleanup(configuration: configuration, owner: owner, expectedToken: token)
                    }
                    return
                }
                _ = store.withTransaction { transaction in
                    guard let reaped = attempted.markingLeaderReaped(owner: owner, deadline: attempted.ownerDeadlineNanoseconds) else { return false }
                    return store.advanceContainmentReceipt(expected: attempted, next: reaped, transaction)
                }
                containmentCleanupQueue.asyncAfter(deadline: .now() + .milliseconds(250)) {
                    scheduleContainmentCleanup(configuration: configuration, owner: owner, expectedToken: token)
                }
            case .retainFence:
                // Ambiguous/reused identity is intentionally durable and
                // requires explicit recovery; no signal is retried.  Publish
                // a typed projection through the same durable task channel,
                // without reopening a power or lease path.
                _ = underLock { transaction in
                    guard case let .valid(current) = store.containmentReceiptRecord(), current == receipt,
                          let ambiguous = receipt.advancing(to: .ambiguous, owner: owner, deadline: receipt.ownerDeadlineNanoseconds),
                          store.advanceContainmentReceipt(expected: receipt, next: ambiguous, transaction),
                          StatusProjectionDispatcher.enqueue(
                        state: "recovery-required", reason: "containment-extinction-unproven", sessionID: nil,
                        store: store, transaction: transaction, configuration: configuration
                    ) else { return false }
                    return true
                }
                break
            }
        }
    }

    private func projectRequired(_ reason: String) -> RecoveryAssessment {
        // If no verified existing lock/capability is available, even a status
        // projection would be an unlocked mutation. Provisioning belongs only
        // to the explicit provision-root-state-lock mode.
        return .recoveryRequired(reason)
    }

    private func publicationReason(
        _ prefix: String,
        _ outcome: RecoveryPublicationOutcome
    ) -> String {
        switch outcome {
        case .alreadyVerified, .published: return prefix
        case .notPublished: return "\(prefix)-not-published"
        case .publishedButUnverified: return "\(prefix)-unverified"
        }
    }

    private func priorProofAllowsActiveState(
        _ record: RecoveryAuthorityStore.ProofRecord,
        state: AppliedState,
        terminalEntries: [UUID]
    ) -> Bool {
        guard case let .valid(proof) = record else { return false }
        guard !terminalEntries.contains(state.sessionID) else { return false }
        switch proof.kind {
        case .pristine:
            return terminalEntries.isEmpty
        case .terminal:
            guard let prior = proof.sessionID, prior != state.sessionID else { return false }
            return terminalEntries.last == prior
        case .migrated, .detachedSafeIdle:
            return terminalEntries.isEmpty
        case .detachedTransitionPending, .recoveryRequired:
            return false
        }
    }

    private struct Snapshot: Equatable {
        let source: HelperPowerSource
        let sleepDisabled: Bool
        let acSleepMinutes: Int
        let batterySleepMinutes: Int?

        func matches(_ state: AppliedState, reason: String?) -> Bool {
            if let reason, let kept = PreservedSleepTimers(rawValue: reason) {
                // A completed proof may precede cleanup. These fields were
                // relinquished and are never rewritten, even on replay.
                return state.payloadShape == .schemaFifteen && state.changedSleepDisabled
                    && kept.matches(policy: state.powerPolicy,
                                    originalAC: state.originalACSleep, originalBattery: state.originalBatterySleep,
                                    ac: acSleepMinutes, battery: batterySleepMinutes)
            }
            return (state.originalACSleep == nil || acSleepMinutes == state.originalACSleep)
                && (state.originalBatterySleep == nil || batterySleepMinutes == state.originalBatterySleep)
        }
    }

    private func strictSnapshot() -> Snapshot? {
        let source = power.powerSource()
        guard source == .ac || source == .battery,
              let disabled = power.sleepDisabled()
        else { return nil }
        let timers = power.sleepTimers()
        guard let ac = timers.ac else { return nil }
        return Snapshot(
            source: source,
            sleepDisabled: disabled,
            acSleepMinutes: ac,
            batterySleepMinutes: timers.battery
        )
    }

    private func strictOwnedSnapshot(_ policy: SessionPowerPolicy) -> Bool {
        let source = power.powerSource()
        guard source == .ac || source == .battery else { return false }
        let selectedSource = source == .ac ? policy.pluggedIn : policy.onBattery
        guard selectedSource, power.sleepDisabled() == true else { return false }
        if policy.pluggedIn && policy.onBattery {
            let timers = power.sleepTimers()
            return timers.ac == 0 && timers.battery == 0
        }
        return policy.pluggedIn ? power.acSleepMinutes() == 0 : power.batterySleepMinutes() == 0
    }
}
