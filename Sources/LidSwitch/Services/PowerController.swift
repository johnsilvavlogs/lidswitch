import AppKit
import Combine
import Foundation
import IOKit.ps
import LidSwitchCore

enum PowerControllerAlert: Equatable {
    // This alert is emitted only when the bounded helper-rollback waiter fails
    // to prove the terminal session safe. A later authoritative snapshot may
    // clear it, but only after the exact same safe-idle predicate succeeds.
    case rollbackVerificationFailure(reason: String)
    case operationFailure(message: String)
    case installedHelperRestoreFailure(message: String)

    var message: String {
        switch self {
        case .rollbackVerificationFailure(reason: "pending-start-cancelled"):
            return "The start was cancelled. LidSwitch still needs to verify your sleep settings. Keep it open while it checks the helper."
        case .rollbackVerificationFailure(reason: "start-unconfirmed"):
            return "LidSwitch lost contact with the helper during startup. Keep LidSwitch open while it checks your sleep settings."
        case .rollbackVerificationFailure:
            return "Your session ended. Use Restore Sleep to check your Mac’s sleep settings before closing the lid."
        case let .operationFailure(message), let .installedHelperRestoreFailure(message):
            return message
        }
    }
}

enum PowerControllerOperationPhase: Equatable, Sendable {
    case idle
    case starting
    case cancelRestoring
    case endingRestoring
    case preparingHelper
    case removingHelper
    case recoveryRequired
}

enum PowerControllerStatusTone: Equatable, Sendable {
    case neutral
    case progress
    case active
    case warning
}

enum PowerControllerPrimaryAction: Equatable, Sendable {
    case cancelStart
    case stopAndRestore
    case restoreSleep
    case cancelRestoringProgress
    case endingRestoringProgress
    case preparingHelperProgress
    case removingHelperProgress
    case prepareHelper
    case startSession

    var usesCommandK: Bool {
        switch self {
        case .cancelStart, .stopAndRestore, .restoreSleep, .startSession:
            return true
        case .cancelRestoringProgress, .endingRestoringProgress,
             .preparingHelperProgress, .removingHelperProgress, .prepareHelper:
            return false
        }
    }

    static func resolve(
        snapshot: PowerSnapshot,
        operationPhase: PowerControllerOperationPhase,
        restoreRequiresRepair: Bool = false
    ) -> Self {
        if operationPhase == .starting { return .cancelStart }
        // Authoritative safety actions outrank any outstanding rollback waiter.
        if snapshot.sessionActive || snapshot.sessionPending { return .stopAndRestore }
        // Restore is prompt-free only through an already-installed,
        // authenticated helper. If its installation is unavailable or invalid,
        // route to the explicit one-time preparation/repair boundary instead
        // of looping an impossible Restore action.
        if (snapshot.restoreRequired || operationPhase == .recoveryRequired || restoreRequiresRepair),
           !snapshot.helperReady || restoreRequiresRepair {
            return .prepareHelper
        }
        if snapshot.restoreRequired { return .restoreSleep }
        if operationPhase == .recoveryRequired { return .restoreSleep }
        if operationPhase == .cancelRestoring { return .cancelRestoringProgress }
        if operationPhase == .endingRestoring { return .endingRestoringProgress }
        if operationPhase == .preparingHelper { return .preparingHelperProgress }
        if operationPhase == .removingHelper { return .removingHelperProgress }
        if !snapshot.helperReady || snapshot.legacyResiduePresent { return .prepareHelper }
        return .startSession
    }
}

/// One native truth surface for the menu-bar label, panel status block, and
/// VoiceOver. Transient controller truth deliberately outranks both the empty
/// bootstrap snapshot and a stale active snapshot during bounded rollback.
struct PowerControllerDisplayContract: Equatable, Sendable {
    let title: String
    let detail: String
    let accessibilityState: String
    let menuBarSymbol: String
    let panelSymbol: String
    let tone: PowerControllerStatusTone

    static func make(
        snapshot: PowerSnapshot,
        operationPhase: PowerControllerOperationPhase,
        isChecking: Bool,
        keepAwakeRequested: Bool = false,
        authenticatedOwnedSessionID: UUID? = nil,
        restoreRequiresRepair: Bool = false,
        requiresExplicitHelperPreparation: Bool = false,
        awaitingStartVerification: Bool = false,
        checkingSleepAfterSession: Bool = false,
        quitAfterVerification: Bool = false
    ) -> Self {
        if (operationPhase == .idle || operationPhase == .recoveryRequired),
           let detail = HelperRestoreGuidance.recoveryDetail(snapshot, requiresRepair: restoreRequiresRepair) {
            return Self(
                title: "Recovery required", detail: detail,
                accessibilityState: "LidSwitch, recovery required. " + detail,
                menuBarSymbol: "exclamationmark.triangle.fill", panelSymbol: "exclamationmark.triangle.fill",
                tone: .warning
            )
        }
        if (operationPhase == .idle || operationPhase == .recoveryRequired),
           authenticatedOwnedSessionID == nil, snapshot.ownedSessionID == nil,
           (snapshot.restoreRequired || operationPhase == .recoveryRequired || restoreRequiresRepair),
           restoreRequiresRepair {
            return Self(
                title: "Helper repair required",
                detail: HelperRestoreGuidance.repairDetail,
                accessibilityState: "LidSwitch, helper repair required. " + HelperRestoreGuidance.repairDetail,
                menuBarSymbol: "exclamationmark.triangle.fill",
                panelSymbol: "exclamationmark.triangle.fill",
                tone: .warning
            )
        }
        if operationPhase == .recoveryRequired, awaitingStartVerification,
           snapshot.ownedSessionID == nil, authenticatedOwnedSessionID == nil,
           !snapshot.hasCriticalSafetyIssue, !restoreRequiresRepair {
            let detail = quitAfterVerification
                ? "LidSwitch will quit once it verifies that sleep is restored."
                : HelperRestoreGuidance.awaitingStartVerification
            return Self(
                title: "Waiting for helper",
                detail: detail,
                accessibilityState: "LidSwitch, waiting for helper. " + detail,
                menuBarSymbol: "clock.badge.checkmark",
                panelSymbol: "clock",
                tone: .progress
            )
        }
        if operationPhase == .recoveryRequired, checkingSleepAfterSession,
           snapshot.helperReady, snapshot.ownedSessionID == nil, !restoreRequiresRepair {
            let detail = "Keep the lid open. LidSwitch is checking your sleep settings automatically."
            return Self(
                title: "Session ended",
                detail: detail,
                accessibilityState: "LidSwitch, session ended. " + detail,
                menuBarSymbol: "clock.badge.checkmark",
                panelSymbol: "clock",
                tone: .progress
            )
        }
        if operationPhase == .recoveryRequired {
            return Self(
                title: snapshot.helperReady ? "Restore required" : "Helper repair required",
                detail: snapshot.helperReady
                    ? "Choose Restore Sleep to check and restore your Mac’s sleep settings."
                    : "LidSwitch can’t verify your sleep settings. Set up or repair the helper first.",
                accessibilityState: snapshot.helperReady
                    ? "LidSwitch, restore required. Choose Restore Sleep to check and restore your Mac’s sleep settings."
                    : "LidSwitch, helper repair required. Set up or repair the helper to verify your sleep settings.",
                menuBarSymbol: "exclamationmark.triangle.fill",
                panelSymbol: "exclamationmark.triangle.fill",
                tone: .warning
            )
        }

        if operationPhase == .endingRestoring {
            return progress(
                title: "Restoring sleep…",
                detail: "Protection is ending. LidSwitch is verifying safe idle before reporting success or recovery required.",
                accessibility: "LidSwitch, ending and restoring. LidSwitch is not reporting protection as active while it verifies that the system sleep override is off.",
                menuBarSymbol: "arrow.triangle.2.circlepath",
                panelSymbol: "arrow.triangle.2.circlepath"
            )
        }

        if operationPhase == .preparingHelper {
            return progress(
                title: "Setting up helper…",
                detail: "Restoring sleep and checking the helper.",
                accessibility: "LidSwitch, setting up helper. Protection is not being reported active while sleep restoration and setup are verified.",
                menuBarSymbol: "shield.lefthalf.filled",
                panelSymbol: "shield.lefthalf.filled"
            )
        }

        if operationPhase == .removingHelper {
            return progress(
                title: "Removing helper…",
                detail: "LidSwitch is restoring safe idle, removing helper components, and verifying their absence before reporting success.",
                accessibility: "LidSwitch, removing helper. Protection is not being reported active while LidSwitch restores safe idle, removes helper components, and verifies their absence.",
                menuBarSymbol: "trash.circle",
                panelSymbol: "trash.circle"
            )
        }

        if operationPhase == .cancelRestoring {
            return progress(
                title: "Restoring sleep…",
                detail: "Protection is ending. LidSwitch is verifying safe idle before reporting success.",
                accessibility: "LidSwitch, canceling and restoring. Protection may still be ending while LidSwitch verifies that the system sleep override is off.",
                menuBarSymbol: "arrow.triangle.2.circlepath",
                panelSymbol: "arrow.triangle.2.circlepath",
                tone: .neutral
            )
        }

        if operationPhase == .starting {
            return progress(
                title: "Verifying…",
                detail: "Waiting for helper confirmation. Turn off to cancel.",
                accessibility: "LidSwitch, verifying. Protection may not be active yet. Turn off to cancel.",
                menuBarSymbol: "clock.badge.checkmark",
                panelSymbol: "clock.fill"
            )
        }

        if operationPhase == .idle, let authenticatedOwnedSessionID {
            let exactTerminal = snapshot.helperStatus?.sessionID == authenticatedOwnedSessionID
                && (snapshot.helperStatus?.state == "terminal" || snapshot.helperStatus?.state == "inactive")
            if exactTerminal, snapshot.sleepDisabledVerified, !snapshot.helperRecoveryRequired {
                return Self(
                    title: "Restore required",
                    detail: "Keep-awake session ended. Turn off to restore sleep.",
                    accessibilityState: "LidSwitch, restore required. Keep-awake session ended. Restored sleep has not been confirmed. Turn off to restore sleep.",
                    menuBarSymbol: "exclamationmark.triangle.fill",
                    panelSymbol: "exclamationmark.triangle.fill",
                    tone: .warning
                )
            }
            // BEGIN/RENEW authenticates the owned generation independently of
            // its diagnostic status file. Only that projection gap is pending;
            // native, recovery, persistence, and installation failures retain
            // their ordinary warnings. This never changes snapshot authority.
            if isAwaitingOwnedSessionProjection(snapshot, sessionID: authenticatedOwnedSessionID) {
                return progress(
                    title: "Verifying…",
                    detail: "Turn off to stop.",
                    accessibility: "LidSwitch, verifying. Protection may not be active yet. Turn off to stop.",
                    menuBarSymbol: "clock.badge.checkmark",
                    panelSymbol: "clock.fill"
                )
            }
        }

        let isInitialCheck = snapshot.checkedAt == .distantPast
            && (isChecking || snapshot.installationInventoryPending)
        if isInitialCheck {
            return progress(
                title: "Checking…",
                detail: "Reading the current power source and system sleep override. Protection stays off until this check finishes.",
                accessibility: "LidSwitch, checking current macOS state. Protection remains off until the initial safety check finishes.",
                menuBarSymbol: "arrow.triangle.2.circlepath",
                panelSymbol: "arrow.triangle.2.circlepath",
                tone: .neutral
            )
        }

        if snapshot.installationInventoryPending && !snapshot.hasCurrentSessionClaim {
            return progress(
                title: "Checking installation…",
                detail: "Checking the installed helper and app bundle. Protection stays off until this exact check finishes.",
                accessibility: "LidSwitch, checking installation. Protection remains off until the exact installation check finishes.",
                menuBarSymbol: "arrow.triangle.2.circlepath",
                panelSymbol: "arrow.triangle.2.circlepath",
                tone: .neutral
            )
        }

        if keepAwakeRequested, !snapshot.sessionActive, !snapshot.sessionPending,
           operationPhase == .idle, snapshot.canStartSessionOnKnownSource,
           !snapshot.preferences.allows(snapshot.source) {
            let onBattery = !snapshot.source.isAC
            let title = "Paused"
            let detail = onBattery
                ? "Resumes when plugged in."
                : "Resumes on battery."
            return Self(title: title, detail: detail,
                        accessibilityState: "LidSwitch, \(title). \(detail)",
                        menuBarSymbol: "pause.circle", panelSymbol: "pause.circle", tone: .neutral)
        }

        let tone: PowerControllerStatusTone
        let menuBarSymbol: String
        let panelSymbol: String
        if snapshot.hasCriticalSafetyIssue {
            tone = .warning
            menuBarSymbol = "exclamationmark.triangle.fill"
            panelSymbol = "exclamationmark.triangle.fill"
        } else if snapshot.sessionActive {
            tone = .active
            menuBarSymbol = "sun.max.fill"
            panelSymbol = "checkmark.circle.fill"
        } else if snapshot.sessionPending {
            tone = .progress
            menuBarSymbol = "clock.badge.checkmark"
            panelSymbol = "clock.fill"
        } else {
            tone = .neutral
            menuBarSymbol = snapshot.helperReady ? "moon.zzz" : "shield.slash"
            panelSymbol = "circle"
        }

        let detail = setupDetail(for: snapshot, requiresExplicitPreparation: requiresExplicitHelperPreparation)
        return Self(
            title: snapshot.statusTitle,
            detail: detail,
            accessibilityState: "LidSwitch, \(snapshot.statusTitle). \(detail)",
            menuBarSymbol: menuBarSymbol,
            panelSymbol: panelSymbol,
            tone: tone
        )
    }

    /// A clean missing helper is not necessarily a first installation in this
    /// process. Keep status, VoiceOver and rejected stale ON requests aligned
    /// with the explicit retry action without overriding safety warnings.
    static func setupDetail(for snapshot: PowerSnapshot, requiresExplicitPreparation: Bool) -> String {
        guard requiresExplicitPreparation, !snapshot.helperReady,
              snapshot.helperPreparationCTA == .prepare, snapshot.canPrepareHelper,
              snapshot.source.isKnown, !snapshot.hasCriticalSafetyIssue,
              snapshot.ownedSessionID == nil else { return snapshot.statusDetail }
        return "Choose Install Helper to set up again. macOS requires administrator approval. Keep Mac awake will stay off."
    }

    static func isAwaitingOwnedSessionProjection(_ snapshot: PowerSnapshot, sessionID: UUID) -> Bool {
        let exactTerminal = snapshot.helperStatus?.sessionID == sessionID
            && (snapshot.helperStatus?.state == "terminal" || snapshot.helperStatus?.state == "inactive")
        return !(snapshot.ownedSessionID == sessionID && snapshot.hasCurrentSessionClaim)
            && snapshot.source.isKnown && snapshot.preferences.allows(snapshot.source)
            && snapshot.sleepDisabledVerified && !snapshot.helperRecoveryRequired
            && !exactTerminal && !snapshot.legacyResiduePresent
            && snapshot.desiredStateTruth == .valid && snapshot.activationLeaseTruth == .missing
            && snapshot.activationLease == nil && snapshot.systemBuildQualified
            && !snapshot.installationInventoryIndeterminate
            && (snapshot.installationInventoryPending
                || (snapshot.helperReady && snapshot.bundleIntegrityValid && snapshot.bundleVersionValid))
    }

    private static func progress(
        title: String,
        detail: String,
        accessibility: String,
        menuBarSymbol: String,
        panelSymbol: String,
        tone: PowerControllerStatusTone = .progress
    ) -> Self {
        Self(
            title: title,
            detail: detail,
            accessibilityState: accessibility,
            menuBarSymbol: menuBarSymbol,
            panelSymbol: panelSymbol,
            tone: tone
        )
    }
}

struct PowerControllerInventoryFixtureResult: Sendable {
    let snapshot: PowerSnapshot
    let rejection: PowerInspector.InstallationInventoryRejection?
}

private enum PresentationRead: Sendable {
    case inspection
    case visibleRenewal
    case hiddenRenewal
}

private final class SnapshotProviderBox: @unchecked Sendable {
    typealias FastCompletion = @Sendable (PowerSnapshot) -> Void
    typealias InventoryCompletion = @Sendable (
        PowerSnapshot,
        PowerInspector.InstallationInventoryRejection?
    ) -> Void

    private let loader: @Sendable (
        UUID?,
        Bool,
        @escaping FastCompletion,
        @escaping InventoryCompletion
    ) -> Void
    let invalidateInventory: @Sendable () -> Void
    let detachedSnapshot: @Sendable () -> PowerSnapshot
    let activePresentationSnapshot: (@Sendable (UUID) -> PowerSnapshot?)?

    init(
        cached: @escaping @Sendable (UUID?) -> PowerSnapshot,
        forceFresh: @escaping @Sendable (UUID?) -> PowerSnapshot,
        rollback: (@Sendable () -> PowerSnapshot)? = nil,
        activePresentation: (@Sendable (UUID) -> PowerSnapshot?)? = nil,
        invalidateInventory: @escaping @Sendable () -> Void = {}
    ) {
        loader = { ownedSessionID, force, fastCompletion, inventoryCompletion in
            if force { invalidateInventory() }
            Task.detached {
                let next = force ? forceFresh(ownedSessionID) : cached(ownedSessionID)
                fastCompletion(next)
                inventoryCompletion(next, nil)
            }
        }
        detachedSnapshot = rollback ?? { cached(nil) }
        activePresentationSnapshot = activePresentation
        self.invalidateInventory = invalidateInventory
    }

    init(
        resultProvider: @escaping @Sendable (
            UUID?,
            Bool
        ) -> PowerControllerInventoryFixtureResult,
        invalidateInventory: @escaping @Sendable () -> Void = {}
    ) {
        loader = { ownedSessionID, force, fastCompletion, inventoryCompletion in
            if force { invalidateInventory() }
            Task.detached {
                let result = resultProvider(ownedSessionID, force)
                fastCompletion(result.snapshot)
                inventoryCompletion(result.snapshot, result.rejection)
            }
        }
        detachedSnapshot = { resultProvider(nil, false).snapshot }
        activePresentationSnapshot = nil
        self.invalidateInventory = invalidateInventory
    }

    init() {
        activePresentationSnapshot = { PowerInspector.activePresentationSnapshot($0) }
        loader = { ownedSessionID, force, fastCompletion, inventoryCompletion in
            if force {
                // Force-fresh callers must never observe a prior valid
                // inventory while their exact authorization check is pending.
                PowerInspector.invalidateInstallationInventory()
            }
            // This loader is called from the main actor during app launch.
            // Keep file locks, powerd IPC and the installation inventory off it.
            Task.detached(priority: .userInitiated) {
                fastCompletion(PowerInspector.dynamicSnapshot(ownedSessionID: ownedSessionID))
                PowerInspector.requestInstallationInventory(
                    policy: force ? .forceFresh : .reuseIfFresh
                ) { result in
                    inventoryCompletion(
                        PowerInspector.dynamicSnapshot(
                            ownedSessionID: ownedSessionID,
                            inventory: result.inventory
                        ),
                        result.rejection
                    )
                }
            }
        }
        detachedSnapshot = { PowerInspector.rollbackDynamicSnapshot(ownedSessionID: nil) }
        invalidateInventory = PowerInspector.invalidateInstallationInventory
    }

    func load(
        ownedSessionID: UUID?,
        forceFresh: Bool,
        read: PresentationRead,
        fastCompletion: @escaping FastCompletion,
        inventoryCompletion: @escaping InventoryCompletion
    ) {
        if read != .inspection, !forceFresh, let id = ownedSessionID, let activePresentationSnapshot {
            Task.detached(priority: .userInitiated) { [loader] in
                // A visible panel must refresh expired installation evidence.
                // A hidden one can leave it pending until the next inspection.
                if let next = activePresentationSnapshot(id),
                   next.ownedSessionID == id, next.sessionActive, !next.hasCriticalSafetyIssue,
                   next.helperReady || (read == .hiddenRenewal && next.installationInventoryPending) {
                    inventoryCompletion(next, nil)
                } else {
                    loader(id, false, fastCompletion, inventoryCompletion)
                }
            }
            return
        }
        loader(ownedSessionID, forceFresh, fastCompletion, inventoryCompletion)
    }

}

private enum RefreshPurpose: Sendable {
    case start(requestID: UUID)
    case prepareConvergence(operationEpoch: Int)
    case uninstallConvergence(operationEpoch: Int)
}

private struct PendingRefreshIntent {
    var forceFresh: Bool
    var purpose: RefreshPurpose?
}

enum PowerControllerSideEffectError: Error, Equatable {
    case productionMutationBlockedInTest
}

enum PowerControllerLeaseIssueResolution: Equatable, Sendable {
    case issued(ActivationLease)
    case reconnected(ActivationLease)
    /// An authenticated exact-session BEGIN/RECONNECT response proved this
    /// generation never became active. It is authority proof only; it is not
    /// a substitute for a later power-rollback proof.
    case idle(HelperControlReply)
    case terminal(HelperControlReply)
    case authorityMayRemain(String)
}

/// The copied UI projection expires after 12 seconds, sooner than the 30-second
/// inventory timer. Reuse fresh heartbeat observations to keep it current;
/// neither this gate nor the refresh grants or extends a helper lease.
final class ActiveSessionProjectionRefreshGate: @unchecked Sendable {
    private let sessionID: UUID
    private let powerPolicy: SessionPowerPolicy
    private let lock = NSLock()
    private var lastProjection: HelperStatusRecord?

    init(sessionID: UUID, powerPolicy: SessionPowerPolicy) {
        self.sessionID = sessionID
        self.powerPolicy = powerPolicy
    }

    func invalidate() {
        lock.lock(); defer { lock.unlock() }
        lastProjection = nil
    }

    func shouldRefresh(_ observation: SessionHeartbeatObservation, at date: Date) -> Bool {
        let selectedSource = (observation.power == .ac && powerPolicy.pluggedIn)
            || (observation.power == .battery && powerPolicy.onBattery)
        guard selectedSource,
              let status = observation.helperStatus,
              status.sessionID == sessionID,
              status.state == "active",
              status.reason != "override-recovered",
              status.isFresh(at: date) else { return false }
        lock.lock(); defer { lock.unlock() }
        guard status != lastProjection else { return false }
        lastProjection = status
        return true
    }
}

// All controller-owned state transitions pass through this narrow boundary.
// Production uses the same stores, heartbeat, activity, helper operations, and
// termination behavior as before; tests inject the fixture instance so an
// accidental successful Start/Cancellation path cannot touch user artifacts.
struct PowerControllerSideEffects: @unchecked Sendable {
    typealias HeartbeatFactory = @Sendable (
        UUID,
        @escaping @Sendable (UUID) -> Void,
        @escaping @Sendable (UUID, String) -> Void,
        @escaping @Sendable () -> Bool
    ) -> SessionHeartbeatCoordinator?

    let writeDesiredStateDisabled: @Sendable () throws -> Void
    let issueLease: @Sendable (UUID) throws -> PowerControllerLeaseIssueResolution
    let revokeLease: @Sendable () throws -> Void
    /// The production client returns an authenticated terminal/idle response
    /// when available. Fixtures may return nil; nil must never clear cleanup
    /// ownership or turn a recovery state green.
    let terminateLease: @Sendable (UUID, HelperGenerationTerminationIntent) -> HelperGenerationTerminationResolution?
    let makeHeartbeat: HeartbeatFactory
    let beginActivity: @MainActor @Sendable () -> NSObjectProtocol
    let endActivity: @MainActor @Sendable (NSObjectProtocol) -> Void
    let prepareHelper: @Sendable () throws -> AdministratorOperationResult
    /// Routine recovery is served by the already-installed, authenticated
    /// helper. It must never re-enter the administrator-installation path.
    let restoreSleep: @Sendable () throws -> HelperControlReply
    let uninstallHelper: @Sendable () throws -> AdministratorOperationResult
    let terminateApplication: @MainActor @Sendable () -> Void
    typealias PolicyHeartbeatFactory = @Sendable (
        UUID, SessionPowerPolicy,
        @escaping @Sendable (UUID) -> Void,
        @escaping @Sendable (UUID, String) -> Void,
        @escaping @Sendable () -> Bool
    ) -> SessionHeartbeatCoordinator?
    // Optional trailing seams preserve isolated AC-only fixture call sites.
    var writePowerPreferences: (@Sendable (PowerPreferences) throws -> Void)? = nil
    var issueLeaseWithPolicy: (@Sendable (UUID, SessionPowerPolicy, HelperBeginWindow) async throws -> PowerControllerLeaseIssueResolution)? = nil
    var makeHeartbeatWithPolicy: PolicyHeartbeatFactory? = nil
    typealias IdleInspection = @Sendable (UUID, TimeInterval) throws -> HelperControlReply?
    var inspectDetachedIdle: IdleInspection? = nil

    // Production composition must inject the authenticated raw-XPC client.
    // The nil default exists only so fixture tests can prove the mutation guard;
    // it never discovers or connects to a production service implicitly.
    static func production(client: RawHelperControlClient? = nil) -> Self {
        let testRuntimeDetector = isXCTestProcess
        return Self(
        writeDesiredStateDisabled: {
            guard !testRuntimeDetector() else { throw PowerControllerSideEffectError.productionMutationBlockedInTest }
            try Self.persistDisabledPreferences()
        },
        issueLease: {
            guard !testRuntimeDetector() else { throw PowerControllerSideEffectError.productionMutationBlockedInTest }
            guard let client else { throw HelperControlError.unavailable }
            return try Self.resolveLease(client: client, sessionID: $0, powerPolicy: .pluggedInOnly)
        },
        revokeLease: {
            guard !testRuntimeDetector() else { throw PowerControllerSideEffectError.productionMutationBlockedInTest }
            // Compatibility surface for the mutation-guard fixture only. A
            // production generation can be terminated only with its exact
            // session ID through `terminateLease` (RECONNECT then END/RESTORE).
            throw HelperControlError.rejected("session-bound-termination-required")
        },
        terminateLease: { sessionID, intent in
            guard !testRuntimeDetector(), let client else { return nil }
            return client.terminateGeneration(sessionID: sessionID, intent: intent)
        },
        makeHeartbeat: { sessionID, onAcknowledged, onEnded, claimCleanup in
            Self.productionHeartbeat(client: client, powerPolicy: .pluggedInOnly,
                                     testRuntimeDetector: testRuntimeDetector, sessionID: sessionID,
                                     onAcknowledged: onAcknowledged, onEnded: onEnded, claimCleanup: claimCleanup)
        },
        beginActivity: {
            guard !testRuntimeDetector() else { return NSObject() }
            return ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep],
                reason: "Maintain the user-confirmed LidSwitch session lease"
            )
        },
        endActivity: {
            guard !testRuntimeDetector() else { return }
            ProcessInfo.processInfo.endActivity($0)
        },
        prepareHelper: {
            guard !testRuntimeDetector() else { throw PowerControllerSideEffectError.productionMutationBlockedInTest }
            try ActivationLeaseStore.reconcileRecognizedLegacyLease()
            try Self.persistDisabledPreferences()
            try LegacyAutostartManager.remove()
            return try PrivilegedHelperManager.install()
        },
        restoreSleep: {
            guard !testRuntimeDetector() else { throw PowerControllerSideEffectError.productionMutationBlockedInTest }
            guard let client else { throw HelperControlError.unavailable }
            return try client.restoreThroughInstalledHelper()
        },
        uninstallHelper: {
            guard !testRuntimeDetector() else { throw PowerControllerSideEffectError.productionMutationBlockedInTest }
            try Self.persistDisabledPreferences()
            try LegacyAutostartManager.remove()
            return try PrivilegedHelperManager.uninstall()
        },
        terminateApplication: {
            guard !testRuntimeDetector() else { return }
            NSApplication.shared.terminate(nil)
        },
        writePowerPreferences: { preferences in
            guard !testRuntimeDetector() else { throw PowerControllerSideEffectError.productionMutationBlockedInTest }
            try DesiredStateStore.write(preferences.withKeepAwakeEnabled(false))
        },
        issueLeaseWithPolicy: { sessionID, powerPolicy, window in
            guard !testRuntimeDetector() else { throw PowerControllerSideEffectError.productionMutationBlockedInTest }
            guard let client else { throw HelperControlError.unavailable }
            return try await withTaskCancellationHandler {
                try Self.resolveLease(client: client, sessionID: sessionID, powerPolicy: powerPolicy, window: window)
            } onCancel: {
                window.cancel()
            }
        },
        makeHeartbeatWithPolicy: { sessionID, powerPolicy, onAcknowledged, onEnded, claimCleanup in
            Self.productionHeartbeat(client: client, powerPolicy: powerPolicy,
                                     testRuntimeDetector: testRuntimeDetector, sessionID: sessionID,
                                     onAcknowledged: onAcknowledged, onEnded: onEnded, claimCleanup: claimCleanup)
        },
        inspectDetachedIdle: { challenge, timeout in
            guard !testRuntimeDetector(), let client else { return nil }
            return try client.inspectDetachedIdle(challenge: challenge, timeout: timeout)
        }
        )
    }

    private static func persistDisabledPreferences() throws {
        let preferences: PowerPreferences
        if case let .value(saved) = DesiredStateStore.readPreferences() {
            preferences = saved.withKeepAwakeEnabled(false)
        } else {
            preferences = .disabled
        }
        try DesiredStateStore.write(preferences)
    }

    private static func resolveLease(client: RawHelperControlClient, sessionID: UUID,
                                     powerPolicy: SessionPowerPolicy,
                                     window: HelperBeginWindow = HelperBeginWindow()) throws -> PowerControllerLeaseIssueResolution {
        switch try client.resolveBegin(sessionID: sessionID, powerPolicy: powerPolicy, window: window) {
        case let .issued(reply): return .issued(activationLease(sessionID: sessionID, reply: reply))
        case let .reconnected(reply): return .reconnected(activationLease(sessionID: sessionID, reply: reply))
        case let .idle(reply): return .idle(reply)
        case let .terminal(reply): return .terminal(reply)
        case let .authorityMayRemain(reason): return .authorityMayRemain(reason)
        }
    }

    private static func productionHeartbeat(
        client: RawHelperControlClient?, powerPolicy: SessionPowerPolicy,
        testRuntimeDetector: @escaping @Sendable () -> Bool, sessionID: UUID,
        onAcknowledged: @escaping @Sendable (UUID) -> Void,
        onEnded: @escaping @Sendable (UUID, String) -> Void,
        claimCleanup: @escaping @Sendable () -> Bool
    ) -> SessionHeartbeatCoordinator? {
        guard !testRuntimeDetector(), let client else { return nil }
        let projectionRefresh = ActiveSessionProjectionRefreshGate(sessionID: sessionID, powerPolicy: powerPolicy)
        return SessionHeartbeatCoordinator(
            powerPolicy: powerPolicy,
            eventDrivenStatusPath: AppPaths.rootHelperStatusPath,
            observe: { sessionID in
                // Ordinary heartbeat observations intentionally avoid XPC
                // SNAPSHOT. Known power and durable terminal status are the
                // observation surface; BEGIN and eight-second RENEW are
                // the authenticated authority exchanges.
                // The selected power source is the renewal prerequisite. The
                // status file is diagnostic projection: a missing, stale,
                // or corrupt active publication cannot revoke the exact
                // in-memory generation that BEGIN/RENEW established.
                Self.observedHeartbeatProjection(
                    sessionID: sessionID,
                    native: PowerInspector.sessionHeartbeatObservation(),
                    now: Date(),
                    refreshGate: projectionRefresh,
                    onAcknowledged: onAcknowledged
                )
            },
            renew: { sessionID, mode, commitGuard in
                try Self.guardedHeartbeatRenewal(
                    testRuntimeDetector: testRuntimeDetector,
                    renew: {
                        guard commitGuard() else { throw HelperControlError.rejected("stale-renewal") }
                        let advance: HelperLeaseAdvance
                        switch mode {
                        case .rebindAfterRestart:
                            advance = try client.reconnectAfterRestart(sessionID: sessionID)
                        case .recoverTransportOnce:
                            advance = try client.renew(sessionID: sessionID)
                        case .directOnly:
                            advance = try client.renewDirect(sessionID: sessionID)
                        }
                        switch advance {
                        case let .renewed(expiryMonotonic):
                            return .renewed(expiryMonotonic: expiryMonotonic)
                        case let .reconnected(originalExpiryMonotonic):
                            return .reconnected(originalExpiryMonotonic: originalExpiryMonotonic)
                        case let .reconnectedButUnbound(reason):
                            return .reconnectedButUnbound(reason: reason)
                        case let .indeterminateNoAdvance(reason):
                            return .indeterminateNoAdvance(reason: reason)
                        }
                    }
                )
            },
            revoke: {
                guard claimCleanup() else { return }
                let resolution = Self.guardedHeartbeatTermination(
                    testRuntimeDetector: testRuntimeDetector,
                    terminate: { client.terminateGeneration(sessionID: sessionID, intent: .restore) }
                )
                HeartbeatTerminalProofHandoff.record(sessionID: sessionID, resolution: resolution)
            },
            endRemote: { endedSessionID, reason in
                guard claimCleanup() else { return }
                let intent: HelperGenerationTerminationIntent = reason == "user-end" ? .end : .restore
                let resolution = Self.guardedHeartbeatTermination(
                    testRuntimeDetector: testRuntimeDetector,
                    terminate: { client.terminateGeneration(sessionID: endedSessionID, intent: intent) }
                )
                HeartbeatTerminalProofHandoff.record(sessionID: endedSessionID, resolution: resolution)
            },
            onProjectionUnavailable: { id in
                projectionRefresh.invalidate()
                onAcknowledged(id)
            },
            onAcknowledged: onAcknowledged,
            onEnded: onEnded
        )
    }

    private static func isXCTestProcess() -> Bool {
        isXCTestRuntime(
            executable: ProcessInfo.processInfo.arguments.first ?? "",
            environment: ProcessInfo.processInfo.environment
        )
    }

    private static func activationLease(
        sessionID: UUID,
        reply: HelperControlReply
    ) -> ActivationLease {
        let issuedMonotonic = MonotonicClock.seconds()
        return ActivationLease(
            sessionID: sessionID,
            bootID: "authenticated-xpc",
            expiresAt: Date().addingTimeInterval(max(0, reply.expiryMonotonic - issuedMonotonic)),
            issuedMonotonic: issuedMonotonic,
            expiresMonotonic: reply.expiryMonotonic,
            ownerUID: getuid(),
            systemBuild: SystemBuild.current() ?? "unknown"
        )
    }

    /// Raw-XPC authority is coordinator-owned: its session/phase/expiry commit
    /// guard is in memory, while the helper publishes the independent durable
    /// active fact. The legacy lease file is migration/diagnostic residue and
    /// intentionally cannot authorize or block this path.
    static func rawXPCHeartbeatObservation(
        sessionID _: UUID,
        native: SessionHeartbeatObservation,
        now _: Date
    ) -> SessionHeartbeatObservation {
        let status = native.helperStatus
        return SessionHeartbeatObservation(
            power: native.power,
            authority: native.power == .ac || native.power == .battery ? .verified : .indeterminate,
            helperStatus: status
        )
    }

    static func observedHeartbeatProjection(
        sessionID: UUID,
        native: SessionHeartbeatObservation,
        now: Date,
        refreshGate: ActiveSessionProjectionRefreshGate,
        onAcknowledged: @Sendable (UUID) -> Void
    ) -> SessionHeartbeatObservation {
        if refreshGate.shouldRefresh(native, at: now) { onAcknowledged(sessionID) }
        return rawXPCHeartbeatObservation(sessionID: sessionID, native: native, now: now)
    }

    private static func isXCTestRuntime(executable: String, environment: [String: String]) -> Bool {
        executable.contains(".xctest")
            || executable.hasSuffix("/xctest")
            || environment["XCTestConfigurationFilePath"] != nil
            || environment["XCTestBundlePath"] != nil
    }

    private static func guardedHeartbeatRenewal(
        testRuntimeDetector: @escaping @Sendable () -> Bool,
        renew: @escaping @Sendable () throws -> SessionHeartbeatAdvance
    ) throws -> SessionHeartbeatAdvance {
        guard !testRuntimeDetector() else {
            throw PowerControllerSideEffectError.productionMutationBlockedInTest
        }
        return try renew()
    }

    @discardableResult
    private static func guardedHeartbeatRevocation(
        testRuntimeDetector: @escaping @Sendable () -> Bool,
        revoke: @escaping @Sendable () -> Void
    ) -> Bool {
        guard !testRuntimeDetector() else { return false }
        revoke()
        return true
    }

    private static func guardedHeartbeatTermination(
        testRuntimeDetector: @escaping @Sendable () -> Bool,
        terminate: @escaping @Sendable () -> HelperGenerationTerminationResolution?
    ) -> HelperGenerationTerminationResolution? {
        guard !testRuntimeDetector() else { return nil }
        return terminate()
    }

    #if DEBUG
    static func isXCTestRuntimeForTesting(executable: String, environment: [String: String]) -> Bool {
        isXCTestRuntime(executable: executable, environment: environment)
    }

    static func guardedHeartbeatRenewalForTesting(
        testRuntimeDetector: @escaping @Sendable () -> Bool,
        renew: @escaping @Sendable () throws -> SessionHeartbeatAdvance
    ) throws -> SessionHeartbeatAdvance {
        try guardedHeartbeatRenewal(testRuntimeDetector: testRuntimeDetector, renew: renew)
    }

    static func guardedHeartbeatRenewalForTesting(
        testRuntimeDetector: @escaping @Sendable () -> Bool,
        renew: @escaping @Sendable () throws -> TimeInterval
    ) throws -> TimeInterval {
        guard !testRuntimeDetector() else {
            throw PowerControllerSideEffectError.productionMutationBlockedInTest
        }
        return try renew()
    }

    static func guardedHeartbeatRevocationForTesting(
        testRuntimeDetector: @escaping @Sendable () -> Bool,
        revoke: @escaping @Sendable () -> Void
    ) -> Bool {
        guardedHeartbeatRevocation(testRuntimeDetector: testRuntimeDetector, revoke: revoke)
    }
    #endif

    #if DEBUG
    // Intentionally no-op: this fixture is suitable only for unit tests. It
    // does not create, revoke, or inspect any production artifact.
    static let fixture = recordingFixture { _ in }

    static func recordingFixture(
        _ record: @escaping @Sendable (String) -> Void,
        terminalResolution: @escaping @Sendable (UUID, HelperGenerationTerminationIntent) -> HelperGenerationTerminationResolution? = { _, _ in nil }
    ) -> Self {
        recordingFixture(
            record,
            administratorResult: fixtureAdministratorResult,
            terminalResolution: terminalResolution
        )
    }

    static func recordingFixture(
        _ record: @escaping @Sendable (String) -> Void,
        administratorResult: @escaping @Sendable (AdministratorOperation) -> AdministratorOperationResult,
        terminalResolution: @escaping @Sendable (UUID, HelperGenerationTerminationIntent) -> HelperGenerationTerminationResolution? = { _, _ in nil }
    ) -> Self {
        Self(
        writeDesiredStateDisabled: { record("desired-state-disabled") },
        issueLease: { sessionID in
            record("lease-issue")
            return .issued(ActivationLease(
                sessionID: sessionID,
                bootID: "fixture",
                expiresAt: .distantFuture,
                issuedMonotonic: 0,
                expiresMonotonic: .greatestFiniteMagnitude,
                ownerUID: getuid(),
                systemBuild: "fixture"
            ))
        },
        revokeLease: { record("lease-revoke") },
        terminateLease: { sessionID, intent in
            record("lease-revoke")
            return terminalResolution(sessionID, intent)
        },
        makeHeartbeat: { _, _, _, _ in
            record("heartbeat")
            return nil
        },
        beginActivity: {
            record("activity-begin")
            return NSObject()
        },
        endActivity: { _ in record("activity-end") },
        prepareHelper: {
            record("prepare-helper")
            return administratorResult(.install)
        },
        restoreSleep: {
            record("restore-sleep")
            return try fixtureRoutineRestoreReply(administratorResult(.userRestore))
        },
        uninstallHelper: {
            record("uninstall-helper")
            return administratorResult(.uninstall)
        },
        terminateApplication: { record("terminate") }
        )
    }

    static func lifecycleFixture(
        _ record: @escaping @Sendable (String) -> Void,
        issueLease: @escaping @Sendable (UUID) throws -> PowerControllerLeaseIssueResolution,
        terminateLease: @escaping @Sendable (UUID, HelperGenerationTerminationIntent) -> Void,
        makeHeartbeat: @escaping HeartbeatFactory,
        terminalResolution: @escaping @Sendable (UUID, HelperGenerationTerminationIntent) -> HelperGenerationTerminationResolution? = { _, _ in nil }
    ) -> Self {
        Self(
        writeDesiredStateDisabled: { record("desired-state-disabled") },
        issueLease: { sessionID in
            record("lease-issue")
            return try issueLease(sessionID)
        },
        revokeLease: { record("lease-revoke-legacy") },
        terminateLease: { sessionID, intent in
            terminateLease(sessionID, intent)
            return terminalResolution(sessionID, intent)
        },
        makeHeartbeat: makeHeartbeat,
        beginActivity: {
            record("activity-begin")
            return NSObject()
        },
        endActivity: { _ in record("activity-end") },
        prepareHelper: {
            record("prepare-helper")
            return fixtureAdministratorResult(.install)
        },
        restoreSleep: {
            record("restore-sleep")
            return try fixtureRoutineRestoreReply(fixtureAdministratorResult(.userRestore))
        },
        uninstallHelper: {
            record("uninstall-helper")
            return fixtureAdministratorResult(.uninstall)
        },
        terminateApplication: { record("terminate") }
        )
    }

    private static func fixtureAdministratorResult(
        _ operation: AdministratorOperation
    ) -> AdministratorOperationResult {
        .safeIdle(.init(
            transactionID: UUID(uuidString: "00000000-0000-4000-8000-000000000002")!,
            operation: operation,
            state: .terminal,
            outcome: .safeIdle,
            sessionID: nil,
            reason: "fixture"
        ))
    }

    private static func fixtureRoutineRestoreReply(
        _ result: AdministratorOperationResult
    ) throws -> HelperControlReply {
        guard case let .safeIdle(receipt) = result else {
            throw HelperControlError.rejected("fixture-routine-restore-unverified")
        }
        return HelperControlReply(
            reason: receipt.reason,
            sessionID: receipt.sessionID ?? UUID(),
            expiryMonotonic: 0,
            state: receipt.state == .terminal ? .terminal : .idle,
            power: .ac,
            sleepDisabled: false,
            acSleepMinutes: 0
        )
    }
    #endif
}

/// Transfers the exact terminal receipt across the existing bool-only heartbeat
/// factory boundary. A claim inserts one session-bound owner and the immediate
/// END/RESTORE closure consumes it exactly once; this preserves fixture API
/// compatibility while never retaining a receipt past the terminal exchange.
private final class HeartbeatTerminalProofHandoff: @unchecked Sendable {
    private static let shared = HeartbeatTerminalProofHandoff()
    private let lock = NSLock()
    private var pendingOwners: [UUID: RemoteAuthorityCleanupOwnership] = [:]

    static func claim(_ owner: RemoteAuthorityCleanupOwnership) -> Bool {
        guard owner.claimTerminalEffect() else { return false }
        shared.lock.lock()
        shared.pendingOwners[owner.sessionID] = owner
        shared.lock.unlock()
        return true
    }

    static func record(
        sessionID: UUID,
        resolution: HelperGenerationTerminationResolution?
    ) {
        shared.lock.lock()
        let owner = shared.pendingOwners.removeValue(forKey: sessionID)
        shared.lock.unlock()
        owner?.recordAuthenticatedTerminalProof(resolution)
    }
}

/// Session- and generation-bound ownership for the one raw END/RESTORE effect.
/// The claim is independent of transport success: after crossing the terminal
/// boundary only a fresh safe-idle observation may release controller cleanup
/// responsibility. Reference identity prevents a stale callback or waiter from
/// clearing a later session's owner.
private final class RemoteAuthorityCleanupOwnership: @unchecked Sendable {
    private enum State {
        case beginInFlight
        case authorityIssued
        case protocolTerminal
        case terminalEffectClaimed
        case safeIdleProven
    }

    let sessionID: UUID
    let generation: Int
    /// Captured from the force-fresh pre-BEGIN snapshot. Zero is a legitimate
    /// user setting and is deliberately preserved as a value, not a sentinel.
    let powerPolicy: SessionPowerPolicy
    let originalACIdleSleepMinutes: Int?
    let originalBatteryIdleSleepMinutes: Int?
    private let lock = NSLock()
    private var state: State = .beginInFlight
    private var authenticatedTerminalProof: HelperControlReply?
    private var pendingIdleEvidence: HelperControlReply?
    private var startEndReplyLost = false

    init(sessionID: UUID, generation: Int, originalACIdleSleepMinutes: Int?,
         powerPolicy: SessionPowerPolicy = .pluggedInOnly,
         originalBatteryIdleSleepMinutes: Int? = nil) {
        self.sessionID = sessionID
        self.generation = generation
        self.originalACIdleSleepMinutes = originalACIdleSleepMinutes
        self.powerPolicy = powerPolicy
        self.originalBatteryIdleSleepMinutes = originalBatteryIdleSleepMinutes
    }

    func markAuthorityIssued() {
        lock.lock(); defer { lock.unlock() }
        guard case .beginInFlight = state else { return }
        state = .authorityIssued
    }

    func markProtocolTerminal(reply: HelperControlReply? = nil) {
        lock.lock(); defer { lock.unlock() }
        guard case .beginInFlight = state else { return }
        state = .protocolTerminal
        if let reply, reply.sessionID == sessionID, reply.state == .terminal {
            pendingIdleEvidence = reply
        }
    }

    /// An exact END can report either verified rollback or no active
    /// generation. Keep both provisional until the independent native check.
    func recordStartTermination(_ resolution: HelperGenerationTerminationResolution?) {
        lock.lock(); defer { lock.unlock() }
        guard case .terminalEffectClaimed = state else { return }
        let reply: HelperControlReply
        switch resolution {
        case .endReplyLost:
            startEndReplyLost = true
            return
        case .alreadyIdle(let value):
            guard value.state == .idle, value.reason == "no-active-session" else { return }
            reply = value
        case .alreadyTerminal(let value), .terminated(let value):
            guard value.state == .terminal else { return }
            reply = value
        case .authorityMayRemain, .none: return
        }
        guard reply.sessionID == sessionID, reply.expiryMonotonic == 0 else { return }
        pendingIdleEvidence = reply
    }

    var needsStartReadback: Bool {
        lock.withLock { startEndReplyLost && authenticatedTerminalProof == nil }
    }

    var idleEvidence: HelperControlReply? {
        lock.withLock { pendingIdleEvidence }
    }

    private var evidence: SessionSleepEvidence {
        .init(sessionID: sessionID, policy: powerPolicy, originalAC: originalACIdleSleepMinutes,
              originalBattery: originalBatteryIdleSleepMinutes)
    }

    /// A terminal receipt can avoid a redundant command. Releasing cleanup
    /// still requires a separate native observation for this generation.
    func recordAuthenticatedTerminalProof(
        _ resolution: HelperGenerationTerminationResolution?
    ) {
        let reply: HelperControlReply?
        switch resolution {
        case let .terminated(candidate), let .alreadyIdle(candidate), let .alreadyTerminal(candidate):
            reply = candidate
        case .endReplyLost, .authorityMayRemain, .none:
            reply = nil
        }
        guard let reply, evidence.accepts(reply) else { return }
        lock.withLock { authenticatedTerminalProof = reply }
    }

    func provesFullRollback(_ snapshot: PowerSnapshot) -> Bool {
        if let reply = lock.withLock({ authenticatedTerminalProof }) {
            return evidence.confirms(reply, with: snapshot)
        }
        return evidence.confirmsTerminalStatus(snapshot)
    }

    func selectedBaselinesMatch(ac: Int?, battery: Int?) -> Bool {
        evidence.matchesBaseline(ac: ac, battery: battery)
    }

    var hasAuthenticatedTerminalProof: Bool {
        lock.lock(); defer { lock.unlock() }
        return authenticatedTerminalProof != nil
    }

    var hasIssuedAuthority: Bool {
        lock.lock(); defer { lock.unlock() }
        if case .authorityIssued = state { return true }
        return false
    }

    /// BEGIN did not run or the exact reply ruled out authority. Cancellation
    /// still needs an independent idle observation before it can succeed.
    var beginExcludedAuthority: Bool {
        lock.lock(); defer { lock.unlock() }
        if case .protocolTerminal = state { return true }
        return false
    }

    /// Returns true for exactly one caller. The transition happens before the
    /// raw side effect, so a lost terminal reply cannot enable a duplicate.
    func claimTerminalEffect() -> Bool {
        lock.lock(); defer { lock.unlock() }
        switch state {
        case .beginInFlight, .authorityIssued:
            state = .terminalEffectClaimed
            return true
        case .protocolTerminal, .terminalEffectClaimed, .safeIdleProven:
            return false
        }
    }

    func markSafeIdleProven() {
        lock.lock(); defer { lock.unlock() }
        state = .safeIdleProven
    }

    func markProtocolTerminalResolved() {
        lock.lock(); defer { lock.unlock() }
        guard case .protocolTerminal = state else { return }
        state = .safeIdleProven
    }

    var requiresSafetyResolution: Bool {
        lock.lock(); defer { lock.unlock() }
        if case .safeIdleProven = state { return false }
        return true
    }
}

@MainActor
final class PowerController: ObservableObject {
    @Published private(set) var snapshot: PowerSnapshot = .empty
    @Published private(set) var isBusy = false
    @Published private(set) var operationPhase: PowerControllerOperationPhase = .idle {
        didSet {
            if operationPhase != .recoveryRequired {
                stopStartVerification()
                stopHeartbeatRollbackVerification()
            }
        }
    }
    @Published private(set) var isChecking = false
    @Published private(set) var alert: PowerControllerAlert?
    @Published private(set) var powerPreferences: PowerPreferences = .disabled
    @Published private(set) var keepAwakeRequested = false {
        didSet {
            if !keepAwakeRequested {
                automaticIntent = false
                clearAutoStop()
            }
        }
    }
    @Published private(set) var autoStopDate: Date?
    @Published private(set) var automaticPhase: AutomaticResumePhase = .unavailable
    @Published var checkingAutomaticObserver = false
    /// Set only by a typed ordinary-RESTORE failure; a fresh safe-idle proof
    /// clears it. Merely refreshing a ready installation must not hide it.
    @Published private(set) var restoreRequiresHelperRepair = false

    /// Saved source choices never carry activation authority across launches.
    var isKeepAwakeOn: Bool {
        keepAwakeRequested || isStarting || activeSessionID != nil || automaticPhase.queued
    }

    var canEnableAutomaticResume: Bool {
        guard automatic != nil, !terminationInvalidated, pendingTerminationReply == nil,
              !isBusy, !isChecking, operationPhase == .idle, alert == nil,
              autoStopDate == nil, !automaticPhase.changing, !automaticPhase.selected,
              snapshot.helperReady, !snapshot.hasCriticalSafetyIssue, !restoreRequiresHelperRepair,
              let policy = powerPreferences.sessionPowerPolicy, snapshot.source.isKnown else { return false }
        if activeSessionID != nil { return activeResumeRecord() != nil }
        return cleanupOwnership == nil && AutomaticResumeCoordinator.detachedRecord(for: snapshot, policy: policy) != nil
    }

    private func activeResumeRecord() -> AutomaticResumeRecord? {
        guard let owner = cleanupOwnership, owner.sessionID == authenticatedOwnedSessionID,
              snapshot.ownedSessionID == owner.sessionID, snapshot.sessionActive, sessionWasPresentedActive,
              owner.powerPolicy == powerPreferences.sessionPowerPolicy, let boot = BootIdentity.current()
        else { return nil }
        return AutomaticResumeRecord(policy: owner.powerPolicy, bootID: boot, sessionID: owner.sessionID,
                                     ac: owner.powerPolicy.pluggedIn ? owner.originalACIdleSleepMinutes : nil,
                                     battery: owner.powerPolicy.onBattery ? owner.originalBatteryIdleSleepMinutes : nil)
    }

    func setAutomaticResume(_ enabled: Bool) {
        guard let automatic else { return }
        if !enabled {
            let cancelStart = automaticStart != nil && isStarting && authenticatedOwnedSessionID == nil
            let cancelWait = automaticPhase.queued && activeSessionID == nil
            automatic.disable()
            if cancelStart { cancelPendingStart() }
            if cancelWait { keepAwakeRequested = false }
            return
        }
        guard canEnableAutomaticResume, let policy = powerPreferences.sessionPowerPolicy else { return }
        if let current = activeResumeRecord() {
            automatic.enable(current)
        } else if let detached = AutomaticResumeCoordinator.detachedRecord(for: snapshot, policy: policy) {
            automatic.enable(detached)
        }
    }

    func publishAutomaticPhase(_ phase: AutomaticResumePhase) {
        if phase == .enabled { revokedAutomaticSession = nil }
        automaticPhase = phase
    }

    /// Revocation cannot turn a queued automatic request into an ordinary
    /// user request. An already acknowledged session may continue manually.
    func withdrawAutomaticIntent() {
        guard automaticIntent else { return }
        automaticIntent = false
        guard pendingTimer == nil else { return }
        revokedAutomaticSession = authenticatedOwnedSessionID
        if revokedAutomaticSession == nil { keepAwakeRequested = false }
    }

    func automaticSettingsReady() {
        guard !terminationInvalidated, pendingTerminationReply == nil, let automatic,
              let record = automatic.record else { return }
        if let current = activeResumeRecord() {
            if record == current { automatic.confirmed(current) }
            else { automatic.stopForChangedSettings() }
        } else if !isBusy, !refreshInFlight, activeSessionID == nil, cleanupOwnership == nil {
            refresh(forceFresh: true)
        }
    }

    func checkAutomaticRegistration() { automatic?.recheck() }

    var requiresAutomaticTermination: Bool { automatic?.needsDisarm == true }

    var canSetAutoStop: Bool {
        guard !terminationInvalidated, pendingTerminationReply == nil,
              !isBusy, !isChecking, operationPhase == .idle, alert == nil,
              !automaticPhase.changing, automaticPhase != .verifying,
              snapshot.helperReady, !snapshot.hasCriticalSafetyIssue,
              !restoreRequiresHelperRepair, powerPreferences.sessionPowerPolicy != nil
        else { return false }
        if let activeSessionID {
            return keepAwakeRequested && activeSessionID == authenticatedOwnedSessionID
                && snapshot.sessionActive
                && snapshot.activationLeaseTruth == .missing && snapshot.activationLease == nil
        }
        guard cleanupOwnership == nil, snapshot.canStartSessionOnKnownSource else { return false }
        return keepAwakeRequested || powerPreferences.allows(snapshot.source)
    }

    /// Process-lifetime prompt history, not installation or restoration proof.
    /// Refresh and removal must not reset it. An explicit Install/Repair action
    /// can retry through prepareHelper's existing administrator boundary.
    var requiresExplicitHelperPreparation: Bool {
        hasObservedReadyHelper || automaticHelperPreparationAttempted
    }

    var errorMessage: String? { awaitingStartVerification || checkingSleepAfterSession ? nil : alert?.message }
    var awaitingStartVerification: Bool {
        startVerificationTask != nil && canWaitForStartVerification
    }
    var awaitingHeartbeatRollbackVerification: Bool {
        heartbeatRollbackVerificationTask != nil
    }

    /// A definite failure still needs its own recovery action. Only a pending
    /// verification can trade the warning for quieter automatic progress.
    var checkingSleepAfterSession: Bool {
        guard awaitingHeartbeatRollbackVerification, operationPhase == .recoveryRequired,
              snapshot.helperReady, snapshot.ownedSessionID == nil, !restoreRequiresHelperRepair else { return false }
        if snapshot.helperRecoveryRequired {
            guard let reason = snapshot.helperStatus?.reason else { return false }
            return reason == "containment-pending" || reason.hasSuffix("-rollback-unverified")
        }
        return true
    }

    // A successful challenge records proof before the main actor releases
    // ownership. Match the original operation even in that short interval.
    var quitAfterVerification: Bool {
        guard let deferredQuit, !terminationInvalidated else { return false }
        return startVerificationTask != nil && deferredQuit.epoch == sessionEpoch
            && deferredQuit.owner === cleanupOwnership
    }

    // This permits read-only retries and their presentation only. The
    // original owner still blocks activation, settings edits and unsafe Quit.
    private var canWaitForStartVerification: Bool {
        guard operationPhase == .recoveryRequired, !isBusy, !terminationInvalidated,
              activeSessionID == nil, !restoreRequiresHelperRepair,
              let owner = cleanupOwnership, owner.needsStartReadback
        else { return false }
        return Self.permitsStartReadback(snapshot, owner: owner)
    }

    // A rollback probe intentionally omits installation metadata. It can
    // veto another read on conflicting power evidence, but never authorize
    // a start. A full refresh supplies installation truth independently.
    nonisolated private static func permitsStartReadback(
        _ snapshot: PowerSnapshot, owner: RemoteAuthorityCleanupOwnership
    ) -> Bool {
        snapshot.ownedSessionID == nil && snapshot.source.isKnown
            && snapshot.sleepDisabledVerified && !snapshot.sleepDisabled
            && !snapshot.hasCriticalSafetyIssue && snapshot.activationLease == nil
            && (snapshot.installationInventoryPending || snapshot.canStartSessionOnKnownSource)
            && (snapshot.helperStatus?.state == "terminal" || snapshot.helperStatus?.state == "inactive")
            && owner.selectedBaselinesMatch(ac: snapshot.acIdleSleepMinutes, battery: snapshot.batteryIdleSleepMinutes)
    }
    var isStarting: Bool { operationPhase == .starting }
    var isCancelRestoring: Bool { operationPhase == .cancelRestoring }
    var isEndingRestoring: Bool { operationPhase == .endingRestoring }

    /// A detached cleanup owner is never an idle/ready state. Keep the visible
    /// status and action safe even if a recovery completion forgets to publish
    /// `.recoveryRequired` after retaining that owner.
    private var effectiveOperationPhase: PowerControllerOperationPhase {
        // The start remains cancelable until current projection arrives, but
        // authenticated ownership lets presentation distinguish a projection
        // gap from an exact terminal or native safety failure.
        if operationPhase == .starting, authenticatedOwnedSessionID != nil {
            return .idle
        }
        if operationPhase == .idle,
           activeSessionID == nil,
           cleanupOwnership?.requiresSafetyResolution == true
        {
            return .recoveryRequired
        }
        return operationPhase
    }

    private var authenticatedOwnedSessionID: UUID? {
        guard sessionWasAcknowledged, let activeSessionID, let cleanupOwnership,
              cleanupOwnership.sessionID == activeSessionID,
              cleanupOwnership.generation == sessionEpoch,
              cleanupOwnership.hasIssuedAuthority
        else { return nil }
        return activeSessionID
    }

    var displayedStatus: PowerControllerDisplayContract {
        if automaticPhase == .verifying, operationPhase == .idle, activeSessionID == nil,
           !restoreRequiresHelperRepair, !snapshot.helperRecoveryRequired, alert == nil {
            return PowerControllerDisplayContract(
                title: "Resuming…", detail: automaticPhase.explanation,
                accessibilityState: "LidSwitch, resuming. Checking sleep settings before starting.",
                menuBarSymbol: "clock.badge.checkmark", panelSymbol: "clock", tone: .progress
            )
        }
        return .make(
            snapshot: snapshot,
            operationPhase: effectiveOperationPhase,
            isChecking: isChecking,
            keepAwakeRequested: keepAwakeRequested,
            authenticatedOwnedSessionID: authenticatedOwnedSessionID,
            restoreRequiresRepair: restoreRequiresHelperRepair,
            requiresExplicitHelperPreparation: requiresExplicitHelperPreparation,
            awaitingStartVerification: awaitingStartVerification,
            checkingSleepAfterSession: checkingSleepAfterSession,
            quitAfterVerification: quitAfterVerification
        )
    }

    var primaryAction: PowerControllerPrimaryAction {
        // A held inspection can still contain the detached pre-BEGIN snapshot.
        // The authenticated owner keeps Stop available before projection lands.
        if effectiveOperationPhase == .idle, authenticatedOwnedSessionID != nil {
            return .stopAndRestore
        }
        return .resolve(snapshot: snapshot, operationPhase: effectiveOperationPhase,
                        restoreRequiresRepair: restoreRequiresHelperRepair)
    }

    nonisolated private static let refreshInterval: TimeInterval = 30
    nonisolated private static let restoreTimeout: TimeInterval = 8
    // Helper rollback can perform three bounded read/write/read attempts for
    // both SleepDisabled and AC sleep (~18.4s worst case). Keep automatic
    // termination verification above that bound, with margin, but below the
    // 45-second live acceptance deadline. User-invoked restore/preparation
    // operations retain their existing, shorter bounds.
    nonisolated private static let helperRollbackVerificationTimeout: TimeInterval = 30
    // A heavily loaded helper can take minutes to publish its terminal state.
    // Keep reads bounded and faster than the status projection's freshness window.
    nonisolated private static let heartbeatRollbackWatchDuration: Duration = .seconds(600)
    nonisolated private static let heartbeatRollbackProbeInterval: Duration = .seconds(5)

    private var refreshTimer: Timer?
    private var heartbeat: SessionHeartbeatCoordinator?
    private var activeSessionID: UUID?
    private var cleanupOwnership: RemoteAuthorityCleanupOwnership?
    private var pendingStartWork: Task<Void, Never>?
    private var terminalCleanup: Task<Void, Never>?
    private var autoStop: Task<Void, Never>?
    private var pendingTimer: UUID?
    private var automaticIntent = false
    private var revokedAutomaticSession: UUID?
    private let automatic: AutomaticResumeCoordinator?
    private var automaticStart: (id: UUID, record: AutomaticResumeRecord)?
    private let timeLimit: SessionAutoStop
    private let sessionClock: SessionAutoStopClock
    private var startReadbackInFlight = false
    @Published private var startVerificationTask: Task<Void, Never>?
    @Published private var heartbeatRollbackVerificationTask: Task<Void, Never>?
    @Published private var deferredQuit: (owner: RemoteAuthorityCleanupOwnership, epoch: Int)?
    private var sessionWasAcknowledged = false
    private var sessionWasPresentedActive = false
    private var activityToken: NSObjectProtocol?
    private var powerSourceRunLoopSource: CFRunLoopSource?
    private var nextTerminationIsAuthorized = false
    private var terminationInvalidated = false
    private struct PendingTerminationReply {
        let id: UUID
        let completion: (Bool) -> Void
    }
    private var pendingTerminationReply: PendingTerminationReply?
    private var startRequestID: UUID?
    private var immediateStartID: UUID?
    private let snapshotProviders: SnapshotProviderBox
    private let sideEffects: PowerControllerSideEffects
    private let safeRollbackWaiter: @Sendable () -> PowerSnapshot
    private let heartbeatRollbackWaiter: @Sendable (RemoteAuthorityCleanupOwnership?) -> PowerSnapshot
    private let restoreVerificationWaiter: @Sendable () -> PowerSnapshot
    private let announcementHandler: (String) -> Void
    private var refreshInFlight = false
    private var activeRefreshForceFresh = false
    private var refreshGeneration = 0
    private var refreshAttempt = 0
    private var activeRefreshAttempt = 0
    private var sessionEpoch = 0
    private var pendingRefresh: PendingRefreshIntent?
    private var activeRefreshPurpose: RefreshPurpose?
    // One retry budget covers every rejected inventory publication for a
    // controller generation. Otherwise repeated external invalidation could
    // turn `.superseded` into an unbounded loop just as filesystem drift could.
    private var inventoryRetryGeneration: Int?
    private var preferencesLoaded = false
    private var sourcePreferencesEdited = false
    private var startAfterHelperPreparation = false
    private var automaticHelperPreparationAttempted = false
    private var hasObservedReadyHelper = false

    init(
        bootstrap: Bool = true,
        snapshotProvider: (@Sendable (UUID?) -> PowerSnapshot)? = nil,
        forceFreshSnapshotProvider: (@Sendable (UUID?) -> PowerSnapshot)? = nil,
        rollbackSnapshotProvider: (@Sendable () -> PowerSnapshot)? = nil,
        activePresentationProvider: (@Sendable (UUID) -> PowerSnapshot?)? = nil,
        inventoryResultProvider: (@Sendable (
            UUID?,
            Bool
        ) -> PowerControllerInventoryFixtureResult)? = nil,
        inventoryInvalidator: (@Sendable () -> Void)? = nil,
        sideEffects: PowerControllerSideEffects,
        automaticService: AutomaticResumeService? = nil,
        safeRollbackWaiter: (@Sendable () -> PowerSnapshot)? = nil,
        restoreVerificationWaiter: @escaping @Sendable () -> PowerSnapshot = {
            PowerController.waitForSnapshot(
                timeout: PowerController.restoreTimeout,
                ownedSessionID: nil,
                condition: PowerController.isVerifiedSafeIdle
            )
        },
        autoStopClock: SessionAutoStopClock = .continuous,
        announcementHandler: @escaping (String) -> Void = { message in
            NSAccessibility.post(
                element: NSApplication.shared,
                notification: .announcementRequested,
                userInfo: [
                    .announcement: message,
                    .priority: NSAccessibilityPriorityLevel.high.rawValue,
                ]
            )
        }
    ) {
        if let inventoryResultProvider {
            snapshotProviders = SnapshotProviderBox(
                resultProvider: inventoryResultProvider,
                invalidateInventory: inventoryInvalidator ?? {}
            )
        } else if let snapshotProvider {
            snapshotProviders = SnapshotProviderBox(
                cached: snapshotProvider,
                forceFresh: forceFreshSnapshotProvider ?? snapshotProvider,
                rollback: rollbackSnapshotProvider,
                activePresentation: activePresentationProvider,
                invalidateInventory: inventoryInvalidator ?? {}
            )
        } else {
            snapshotProviders = SnapshotProviderBox()
        }
        self.sideEffects = sideEffects
        self.automatic = automaticService.map { AutomaticResumeCoordinator(service: $0, clock: autoStopClock) }
        self.safeRollbackWaiter = safeRollbackWaiter ?? { Self.waitForRollback(owner: nil) }
        self.heartbeatRollbackWaiter = { owner in safeRollbackWaiter?() ?? Self.waitForRollback(owner: owner) }
        self.restoreVerificationWaiter = restoreVerificationWaiter
        self.sessionClock = autoStopClock
        self.timeLimit = SessionAutoStop(clock: autoStopClock)
        self.announcementHandler = announcementHandler
        if let automatic {
            automatic.controller = self
            automaticPhase = .loading
            automatic.load()
        }
        // The helper restores on restart and never resumes a prior session.
        // Merely launching the GUI must not send a privileged restore request.
        guard bootstrap else { return }
        refresh()
        installPowerSourceObserver()
    }

    /// The helper and authenticated heartbeat own continuous session safety.
    /// The GUI only needs a presentation timer while the panel is open.
    func setControlPanelVisible(_ visible: Bool) {
        guard visible, !terminationInvalidated else {
            refreshTimer?.invalidate()
            refreshTimer = nil
            return
        }
        checkAutomaticRegistration()
        // A background observation may carry pending inventory. Opening the
        // panel supersedes it. Ordinary in-flight inspections can be reused.
        if !refreshInFlight || !isChecking { refresh() }
        guard refreshTimer == nil else { return }
        refreshTimer = Timer.scheduledTimer(
            withTimeInterval: Self.refreshInterval,
            repeats: true
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.refreshTimer != nil, !self.isBusy, !self.refreshInFlight else { return }
                self.refreshPresentation()
            }
        }
        refreshTimer?.tolerance = 3
    }

#if DEBUG
    var panelRefreshScheduledForTesting: Bool { refreshTimer?.isValid == true }
#endif

    var menuBarSymbol: String {
        displayedStatus.menuBarSymbol
    }

    var requiresTerminationCleanup: Bool {
        isBusy
            || operationPhase != .idle
            || startRequestID != nil
            || activeRefreshPurpose != nil
            || pendingRefresh?.purpose != nil
            || pendingTerminationReply != nil
            || activeSessionID != nil
            || heartbeat != nil
            || cleanupOwnership?.requiresSafetyResolution == true
            || activityToken != nil
            || snapshot.activationLease != nil
            || snapshot.sleepDisabled
            || snapshot.helperRecoveryRequired
    }

    func refresh(forceFresh: Bool = false) {
        refresh(forceFresh: forceFresh, purpose: nil)
    }

    private func refresh(forceFresh: Bool, purpose: RefreshPurpose?) {
        // A newer native notification must invalidate a running force-fresh
        // result (power truth may already have changed), but its Start purpose
        // is carried into one coalesced force-fresh rerun rather than dropped.
        if refreshInFlight, activeRefreshForceFresh, purpose == nil {
            refreshGeneration &+= 1
            let carriedPurpose = activeRefreshPurpose
            if var pendingRefresh {
                pendingRefresh.forceFresh = true
                if pendingRefresh.purpose == nil {
                    pendingRefresh.purpose = carriedPurpose
                }
                self.pendingRefresh = pendingRefresh
            } else {
                pendingRefresh = PendingRefreshIntent(forceFresh: true, purpose: carriedPurpose)
            }
            return
        }
        refreshGeneration &+= 1
        let generation = refreshGeneration
        isChecking = true
        guard !refreshInFlight else {
            if var pendingRefresh {
                pendingRefresh.forceFresh = pendingRefresh.forceFresh || forceFresh
                if let purpose {
                    assert(pendingRefresh.purpose == nil, "only one pending refresh purpose is supported")
                    if pendingRefresh.purpose == nil { pendingRefresh.purpose = purpose }
                }
                self.pendingRefresh = pendingRefresh
            } else {
                pendingRefresh = PendingRefreshIntent(forceFresh: forceFresh, purpose: purpose)
            }
            return
        }
        launchRefresh(generation: generation, forceFresh: forceFresh, purpose: purpose)
    }

    func refreshManually() {
        refresh(forceFresh: true)
    }

    func setKeepAwakeEnabled(_ enabled: Bool, requireCurrentSource: Bool = false) {
        if !enabled {
            pendingTimer = nil
            automatic?.disable()
            keepAwakeRequested = false
            startAfterHelperPreparation = false
            if isStarting, authenticatedOwnedSessionID == nil {
                cancelPendingStart()
            } else if activeSessionID != nil || cleanupOwnership != nil {
                stopSession()
            } else if operationPhase == .idle {
                announce("Keep Mac awake off.")
            }
            return
        }
        guard !terminationInvalidated, !isBusy, !isChecking, !automaticPhase.changing,
              !automaticPhase.queued,
              operationPhase == .idle, cleanupOwnership == nil,
              activeSessionID == nil else { return }
        guard powerPreferences.sessionPowerPolicy != nil else {
            alert = .operationFailure(message: "Choose Plugged in or On battery before turning on Keep Mac awake.")
            announce(errorMessage ?? "Choose a power source first.")
            return
        }
        keepAwakeRequested = true
        startSession(requireCurrentSource: requireCurrentSource)
    }

    func setAutoStop(after seconds: TimeInterval?) {
        guard !expireAutoStopIfNeeded() else { return }
        guard let seconds else {
            if pendingTimer != nil {
                pendingTimer = nil
                if activeSessionID == nil { keepAwakeRequested = false }
            }
            if timeLimit.replace(with: nil) {
                clearAutoStop()
            } else {
                expireAutoStopIfNeeded()
            }
            return
        }
        guard seconds.isFinite, seconds > 0, seconds <= 4 * 60 * 60, canSetAutoStop else { return }
        let deadline = sessionClock.now().advanced(by: .seconds(seconds))
        if let automatic, automatic.needsDisarm {
            // A timed request cannot be restored as an unlimited one. Do not
            // accept it until the previous permission has been revoked.
            let epoch = sessionEpoch
            let ticket = UUID()
            pendingTimer = ticket
            let work = automatic.disable()
            Task { [weak self] in
                await work?.value
                guard let self, self.pendingTimer == ticket else { return }
                self.pendingTimer = nil
                guard self.sessionEpoch == epoch, !self.terminationInvalidated,
                      self.pendingTerminationReply == nil else { return }
                let remaining = self.sessionClock.now().duration(to: deadline).components
                let duration = Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18
                guard self.automaticPhase == .off, duration > 0, !self.isBusy,
                      self.alert == nil, self.operationPhase == .idle,
                      self.activeSessionID == nil || self.keepAwakeRequested else {
                    self.setKeepAwakeEnabled(false)
                    return
                }
                self.installTimer(deadline: deadline, remaining: duration)
                if self.activeSessionID == nil, self.keepAwakeRequested { self.refresh(forceFresh: true) }
            }
            return
        }
        installTimer(deadline: deadline, remaining: seconds)
    }

    private func installTimer(deadline: ContinuousClock.Instant, remaining seconds: TimeInterval) {
        let alarm = SessionAutoStop.Alarm(deadline: deadline)
        guard timeLimit.replace(with: alarm) else { expireAutoStopIfNeeded(); return }
        // The wall clock only supplies a display time. The continuous deadline
        // spans pauses, sleep, and changes of the active helper generation.
        autoStop?.cancel()
        autoStopDate = Date().addingTimeInterval(seconds)
        autoStop = Task.detached { [weak self, timeLimit] in
            guard await timeLimit.wait(for: alarm) else { return }
            await self?.expireAutoStopIfNeeded()
        }
        if !keepAwakeRequested {
            setKeepAwakeEnabled(true, requireCurrentSource: true)
            if !keepAwakeRequested { clearAutoStop() }
        }
    }

    private func clearAutoStop() {
        guard let autoStop else { return }
        timeLimit.disarm()
        self.autoStop = nil
        autoStop.cancel()
        autoStopDate = nil
    }

    @discardableResult
    private func expireAutoStopIfNeeded() -> Bool {
        guard autoStop != nil, timeLimit.isDue else { return false }
        setKeepAwakeEnabled(false)
        return true
    }

    func setPowerPolicy(_ policy: SessionPowerPolicy) {
        var preferences = powerPreferences
        preferences.allowPluggedInKeepAwake = policy.pluggedIn
        preferences.allowBatteryKeepAwake = policy.onBattery
        saveSourcePreferences(preferences)
    }

    func setAllowPluggedInKeepAwake(_ enabled: Bool) {
        var preferences = powerPreferences
        preferences.allowPluggedInKeepAwake = enabled
        saveSourcePreferences(preferences)
    }

    func setAllowBatteryKeepAwake(_ enabled: Bool) {
        var preferences = powerPreferences
        preferences.allowBatteryKeepAwake = enabled
        saveSourcePreferences(preferences)
    }

    private func saveSourcePreferences(_ preferences: PowerPreferences) {
        guard !isBusy, !isChecking, operationPhase == .idle, !automaticPhase.changing,
              automaticPhase != .verifying, automaticPhase != .approval,
              cleanupOwnership == nil || activeSessionID != nil else { return }
        let saved = preferences.withKeepAwakeEnabled(false)
        guard saved != powerPreferences else { return }
        automatic?.changingPolicy(to: saved.sessionPowerPolicy)
        if activeSessionID != nil {
            stopSession(quitWhenRestored: false, terminationReplyID: nil,
                        preferencesAfterEnd: saved, preserveIntent: keepAwakeRequested)
            return
        }
        do {
            try persistSourcePreferences(saved)
            alert = nil
            if saved.sessionPowerPolicy == nil { keepAwakeRequested = false }
            reconcileKeepAwakeIntent(after: snapshot)
        } catch {
            automatic?.stopForChangedSettings()
            alert = .operationFailure(message: "Your power-source choice could not be saved. Refresh and try again.")
            announce(errorMessage ?? "The power-source choice could not be saved.")
        }
    }

    private func persistSourcePreferences(_ saved: PowerPreferences) throws {
        try sideEffects.writePowerPreferences?(saved)
        powerPreferences = saved
        preferencesLoaded = true
        sourcePreferencesEdited = true
        snapshot = snapshot.withPreferences(saved)
    }

    private func applySavedPreferences(from next: PowerSnapshot) -> PowerSnapshot {
        if next.helperReady { hasObservedReadyHelper = true }
        if !preferencesLoaded || (!sourcePreferencesEdited && !isKeepAwakeOn) {
            powerPreferences = next.preferences.withKeepAwakeEnabled(false)
            preferencesLoaded = true
        }
        // Retain malformed/legacy intent as visible remediation evidence.
        if next.preferences.invalidPersistenceDetected || next.preferences.keepAwakeEnabled {
            return next
        }
        let owner = cleanupOwnership
        let sameGeneration = owner?.sessionID == next.ownedSessionID && owner?.generation == sessionEpoch
        return next.withPreferences(powerPreferences, ownedPowerPolicy: sameGeneration ? owner?.powerPolicy : nil)
    }

    private func reconcileKeepAwakeIntent(after next: PowerSnapshot) {
        guard !terminationInvalidated, !nextTerminationIsAuthorized,
              pendingTerminationReply == nil, pendingTimer == nil,
              activeSessionID == nil, !isBusy, !isChecking,
              operationPhase == .idle, cleanupOwnership == nil,
              activeRefreshPurpose == nil, pendingRefresh?.purpose == nil
        else { return }
        if let automatic, automatic.record != nil, autoStop == nil {
            guard !restoreRequiresHelperRepair, alert == nil else { return }
            switch automatic.reconcile(next) {
            case .start:
                if let record = automatic.record { startSession(automaticRecord: record) }
            case .pause:
                automaticIntent = true
                keepAwakeRequested = true
            case .stop, .wait: keepAwakeRequested = false
            case nil: break
            }
            return
        }
        guard keepAwakeRequested, !automaticIntent, !expireAutoStopIfNeeded() else { return }
        // An unavailable source or failed check cancels intent. A later good
        // reading must never silently restart a faulted request.
        guard next.source.isKnown, next.canStartSessionOnKnownSource,
              powerPreferences.sessionPowerPolicy != nil else {
            keepAwakeRequested = false
            return
        }
        if powerPreferences.allows(next.source) { startSession() }
    }

    private func launchRefresh(
        generation: Int,
        forceFresh: Bool,
        purpose: RefreshPurpose?,
        read: PresentationRead = .inspection
    ) {
        refreshAttempt &+= 1
        let attempt = refreshAttempt
        activeRefreshAttempt = attempt
        refreshInFlight = true
        activeRefreshForceFresh = forceFresh
        activeRefreshPurpose = purpose
        let epoch = sessionEpoch
        let ownedSessionID = activeSessionID
        snapshotProviders.load(
            ownedSessionID: ownedSessionID,
            forceFresh: forceFresh,
            read: read,
            fastCompletion: { next in
                Task { @MainActor in
                    self.publishFastRefresh(
                        next,
                        generation: generation,
                        attempt: attempt,
                        epoch: epoch
                    )
                }
            },
            inventoryCompletion: { next, rejection in
                Task { @MainActor in
                    self.completeRefresh(
                        next,
                        generation: generation,
                        attempt: attempt,
                        epoch: epoch,
                        inventoryRejection: rejection
                    )
                }
            }
        )
    }

    private func publishFastRefresh(
        _ next: PowerSnapshot,
        generation: Int,
        attempt: Int,
        epoch: Int
    ) {
        guard refreshInFlight,
              attempt == activeRefreshAttempt,
              epoch == sessionEpoch,
              generation == refreshGeneration
        else { return }
        // A quiet observation fell back to an ordinary inspection. Lock edits
        // while the remaining checks resolve. Stop stays available.
        if !isChecking { isChecking = true }
        snapshot = applySavedPreferences(from: next)
        reconcileRollbackVerificationFailure(after: snapshot)
        reconcileAcknowledgedSessionPresentation()
    }

    private func completeRefresh(
        _ next: PowerSnapshot,
        generation: Int,
        attempt: Int,
        epoch: Int,
        inventoryRejection: PowerInspector.InstallationInventoryRejection?
    ) {
        // Fast and inventory callbacks cross independent tasks. Accept exactly
        // one terminal callback for the active launch so a delayed fast result
        // or duplicate completion cannot overwrite a newer retry/publication.
        guard refreshInFlight, attempt == activeRefreshAttempt else { return }
        refreshInFlight = false
        activeRefreshForceFresh = false
        guard epoch == sessionEpoch else {
            carryActivePurposeIntoPendingRefresh()
            launchPendingRefreshOrFinish()
            return
        }
        guard generation == refreshGeneration else {
            carryActivePurposeIntoPendingRefresh()
            launchPendingRefreshOrFinish()
            return
        }

        var terminalSnapshot = next
        switch inventoryRejection {
        case .some(_) where inventoryRetryGeneration != generation:
            // One same-generation force retry converts a transient rejection
            // into a fresh answer without allowing a Start/admin purpose to
            // observe or authorize against the rejected candidate.
            inventoryRetryGeneration = generation
            scheduleForcedInventoryRetry()
            return
        case .some(_):
            // Repeated drift or supersession is terminal for this controller
            // generation. Publish a typed fail-closed result so the active
            // purpose resolves instead of hanging or retrying without a bound.
            terminalSnapshot = next.withIndeterminateInstallationInventory(
                reason: "Installation verification could not stabilize across both bounded attempts."
            )
        case nil:
            if inventoryRetryGeneration == generation {
                inventoryRetryGeneration = nil
            }
        }

        // The display may retain the last edited preferences, but an
        // unattended request must match what is actually persisted now.
        let storedPolicy = terminalSnapshot.preferences.sessionPowerPolicy
        terminalSnapshot = applySavedPreferences(from: terminalSnapshot)
        // Helper replacement can invalidate a timer/power-notification inventory
        // while the authorized setup is still running. That observation cannot
        // cancel the pending ON request. Final setup convergence remains strict.
        let pendingInitialPreparation = operationPhase == .preparingHelper
            && startAfterHelperPreparation && keepAwakeRequested
            && activeRefreshPurpose == nil
            && !terminationInvalidated && pendingTerminationReply == nil
            && activeSessionID == nil && cleanupOwnership == nil
            && terminalSnapshot.ownedSessionID == nil
            && terminalSnapshot.source.isKnown
            && terminalSnapshot.sleepDisabledVerified && !terminalSnapshot.sleepDisabled
            && !terminalSnapshot.helperRecoveryRequired
            && terminalSnapshot.desiredStateTruth == .valid
            && terminalSnapshot.activationLeaseTruth == .missing
            && terminalSnapshot.activationLease == nil
        let withdrawsIntent = !terminalSnapshot.source.isKnown || !terminalSnapshot.sleepDisabledVerified
            || (terminalSnapshot.installationInventoryIndeterminate && !pendingInitialPreparation)
            || terminalSnapshot.helperRecoveryRequired
        let stopTimedSession = withdrawsIntent && autoStop != nil && activeSessionID != nil
        if withdrawsIntent && !stopTimedSession {
            keepAwakeRequested = false
        }
        let previousStatus = snapshot.statusTitle
        snapshot = terminalSnapshot
        if isChecking { isChecking = false }
        reconcileRollbackVerificationFailure(after: terminalSnapshot)
        recheckUnconfirmedStart()
        reconcileAcknowledgedSessionPresentation()
        let purpose = activeRefreshPurpose
        activeRefreshPurpose = nil
        // A withdrawn timed request must stop its owned generation before
        // clearing the deadline. Otherwise it could keep renewing untimed.
        if stopTimedSession {
            setKeepAwakeEnabled(false)
            return
        }
        switch purpose {
        case let .some(.start(requestID)):
            continueStart(requestID: requestID, freshSnapshot: terminalSnapshot, storedPolicy: storedPolicy)
        case let .some(.prepareConvergence(operationEpoch)):
            completePrepareConvergence(terminalSnapshot, operationEpoch: operationEpoch)
        case let .some(.uninstallConvergence(operationEpoch)):
            completeUninstallConvergence(terminalSnapshot, operationEpoch: operationEpoch)
        case .none:
            reconcileKeepAwakeIntent(after: terminalSnapshot)
        }

        // The serial heartbeat remains the sole termination authority for an
        // owned generation; UI inspection only publishes current context.
        if activeSessionID == nil,
           terminalSnapshot.hasCriticalSafetyIssue,
           terminalSnapshot.statusTitle != previousStatus
        {
            announce(terminalSnapshot.accessibilityState)
        }
    }

    private func scheduleForcedInventoryRetry() {
        carryActivePurposeIntoPendingRefresh()
        if var pendingRefresh {
            pendingRefresh.forceFresh = true
            self.pendingRefresh = pendingRefresh
        } else {
            pendingRefresh = PendingRefreshIntent(forceFresh: true, purpose: nil)
        }
        launchPendingRefreshOrFinish()
    }

    private func carryActivePurposeIntoPendingRefresh() {
        guard let purpose = activeRefreshPurpose else { return }
        let remainsCurrent: Bool
        switch purpose {
        case let .start(requestID):
            remainsCurrent = startRequestID == requestID
        case let .prepareConvergence(operationEpoch):
            remainsCurrent = sessionEpoch == operationEpoch && activeSessionID == nil
        case let .uninstallConvergence(operationEpoch):
            remainsCurrent = sessionEpoch == operationEpoch && activeSessionID == nil
        }
        guard remainsCurrent else {
            activeRefreshPurpose = nil
            return
        }
        activeRefreshPurpose = nil
        if var pendingRefresh {
            if pendingRefresh.purpose == nil { pendingRefresh.purpose = purpose }
            pendingRefresh.forceFresh = true
            self.pendingRefresh = pendingRefresh
        } else {
            pendingRefresh = PendingRefreshIntent(forceFresh: true, purpose: purpose)
        }
    }

    private func launchPendingRefreshOrFinish() {
        guard let pendingRefresh else {
            isChecking = false
            return
        }
        self.pendingRefresh = nil
        launchRefresh(
            generation: refreshGeneration,
            forceFresh: pendingRefresh.forceFresh,
            purpose: pendingRefresh.purpose
        )
    }

    #if DEBUG
    var refreshCompletionOutstandingForTesting: Bool {
        activeRefreshPurpose != nil || pendingRefresh?.purpose != nil
    }

    func requestStartRefreshForTesting(_ requestID: UUID) {
        startRequestID = requestID
        operationPhase = .starting
        refresh(forceFresh: true, purpose: .start(requestID: requestID))
    }
    #endif

    func prepareHelper() {
        guard !isBusy, !isChecking else { return }
        guard snapshot.canPrepareHelper, snapshot.sleepDisabledVerified else {
            alert = .operationFailure(message: snapshot.statusDetail)
            announce(snapshot.statusDetail)
            return
        }

        automatic?.disable()
        let operationEpoch = beginAdministratorConvergence(
            reason: "install-migration",
            phase: .preparingHelper
        )
        let failureVerificationWaiter = restoreVerificationWaiter
        let terminalCleanup = terminalCleanup

        Task.detached {
            await terminalCleanup?.value
            do {
                let result = try self.sideEffects.prepareHelper()
                if case let .recoveryRequired(receipt) = result,
                   receipt.requiresInstalledHelperRestore {
                    // Installation only brought back a recovery-only listener.
                    // The surviving helper must establish its timer, enqueue
                    // status and publish the safe proof through authenticated
                    // RESTORE; the administrator receipt is not success.
                    let restored = try self.sideEffects.restoreSleep()
                    try Self.requireInstalledHelperSafeIdle(
                        restored,
                        fallback: "The repaired helper did not verify normal sleep."
                    )
                } else {
                    try Self.requireAdministratorSafeIdle(
                        result,
                        fallback: "The helper transaction did not prove a safe idle state."
                    )
                }
                await MainActor.run {
                    guard self.sessionEpoch == operationEpoch, self.activeSessionID == nil else { return }
                    self.refresh(
                        forceFresh: true,
                        purpose: .prepareConvergence(operationEpoch: operationEpoch)
                    )
                }
            } catch {
                let next = failureVerificationWaiter()
                await self.finishAdministratorFailure(
                    error,
                    fallback: "The helper could not be prepared. Protection remains off.",
                    next: next,
                    operationEpoch: operationEpoch,
                    expectedPhase: .preparingHelper
                )
            }
        }
    }

    private func completePrepareConvergence(_ next: PowerSnapshot, operationEpoch: Int) {
        guard sessionEpoch == operationEpoch,
              activeSessionID == nil,
              operationPhase == .preparingHelper
        else { return }
        guard Self.hasNoOwnedSession(next) else {
            keepAwakeRequested = false
            startAfterHelperPreparation = false
            alert = .operationFailure(message: "The helper transaction finished, but a fresh detached session state was not proved. LidSwitch is keeping recovery controls active.")
            announce(errorMessage ?? "A detached session state could not be verified.")
            operationPhase = .recoveryRequired
            isBusy = false
            return
        }
        if Self.isVerifiedSafeIdle(next) {
            releaseCleanupOwnership(cleanupOwnership, afterSafeSnapshot: next)
            restoreRequiresHelperRepair = false
        }
        let prepared = next.helperReady
            && !next.legacyResiduePresent
            && next.sleepDisabledVerified
            && !next.sleepDisabled
            && !next.helperRecoveryRequired
            && !restoreRequiresHelperRepair
        if prepared {
            alert = nil
            announce(startAfterHelperPreparation && keepAwakeRequested
                ? "The helper is ready. Turning on Keep Mac awake."
                : "The crash-safe helper is ready. Protection remains off.")
        } else {
            keepAwakeRequested = false
            alert = .operationFailure(message: "The helper was installed, but its exact safe ready state could not be verified. Protection remains off.")
            announce(errorMessage ?? "The helper safe state could not be verified.")
        }
        operationPhase = .idle
        isBusy = false
        let shouldStart = prepared && startAfterHelperPreparation && keepAwakeRequested
        startAfterHelperPreparation = false
        if shouldStart { startSession() }
    }

    func startSession(requireCurrentSource: Bool = false) {
        startSession(requireCurrentSource: requireCurrentSource, automaticRecord: nil)
    }

    private func startSession(requireCurrentSource: Bool = false, automaticRecord: AutomaticResumeRecord?) {
        guard !terminationInvalidated,
              pendingTerminationReply == nil, !nextTerminationIsAuthorized,
              !isBusy,
              !isChecking,
              operationPhase == .idle,
              cleanupOwnership == nil
        else { return }
        guard !expireAutoStopIfNeeded() else { return }
        keepAwakeRequested = true
        automaticIntent = automaticRecord != nil
        let requestID = UUID()
        startRequestID = requestID
        automaticStart = automaticRecord.map { (requestID, $0) }
        immediateStartID = requireCurrentSource ? requestID : nil
        isBusy = true
        operationPhase = .starting
        alert = nil
        announce("Starting LidSwitch session. Waiting for helper confirmation.")

        // Start authorization never uses a cached inspection. It waits for a
        // generation-matched force-fresh result without blocking MainActor.
        refresh(forceFresh: true, purpose: .start(requestID: requestID))
    }

    private func deferAutomaticStart(_ decision: AutomaticResumeDecision) {
        guard isStarting, activeSessionID == nil, cleanupOwnership == nil else { return }
        startRequestID = nil
        automaticStart = nil
        pendingStartWork = nil
        operationPhase = .idle
        isBusy = false
        keepAwakeRequested = false
        switch decision {
        case .stop: automatic?.stopForChangedSettings()
        case .pause: reconcileKeepAwakeIntent(after: snapshot)
        case .start, .wait: automatic?.waitForProof()
        }
    }

    private func continueStart(requestID: UUID, freshSnapshot: PowerSnapshot, storedPolicy: SessionPowerPolicy?) {
        guard !terminationInvalidated,
              startRequestID == requestID,
              isStarting
        else { return }
        guard !expireAutoStopIfNeeded() else { return }
        let resume = automaticStart?.id == requestID ? automaticStart?.record : nil
        if let resume {
            guard automatic?.record == resume, resume.policy == storedPolicy, autoStop == nil else {
                deferAutomaticStart(.stop)
                return
            }
            let decision = AutomaticResumeDecision.evaluate(resume, snapshot: freshSnapshot)
            guard decision == .start else { deferAutomaticStart(decision); return }
        }
        guard let powerPolicy = powerPreferences.sessionPowerPolicy,
              freshSnapshot.source.isKnown else {
            finishRejectedStart("Keep Mac awake could not verify a selected power source. Protection remains off.")
            return
        }

        // A hidden shortcut or timed start must either start immediately or
        // explain why it cannot. Only the visible switch opts into waiting.
        if immediateStartID == requestID && !powerPreferences.allows(freshSnapshot.source) {
            finishRejectedStart("Power changed. Select the current source or Both to start now.")
            return
        }
        if !freshSnapshot.helperReady || freshSnapshot.legacyResiduePresent {
            guard resume == nil, immediateStartID != requestID, autoStop == nil, !requiresExplicitHelperPreparation,
                  freshSnapshot.canPrepareHelper, freshSnapshot.sleepDisabledVerified,
                  Self.hasNoOwnedSession(freshSnapshot) else {
                finishRejectedStart(PowerControllerDisplayContract.setupDetail(
                    for: freshSnapshot, requiresExplicitPreparation: requiresExplicitHelperPreparation
                ))
                return
            }
            startRequestID = nil
            operationPhase = .idle
            isBusy = false
            automaticHelperPreparationAttempted = true
            startAfterHelperPreparation = true
            prepareHelper()
            return
        }

        if !powerPreferences.allows(freshSnapshot.source), freshSnapshot.canStartSessionOnKnownSource {
            startRequestID = nil
            operationPhase = .idle
            isBusy = false
            alert = nil
            announce(displayedStatus.accessibilityState)
            return
        }
        guard freshSnapshot.canStartSession else {
            guard Self.hasNoOwnedSession(freshSnapshot) else {
                alert = .operationFailure(message: "Session did not start because the fresh preflight retained an unexpected session identity. Cancel and Restore remains available.")
                announce(errorMessage ?? "Cancel and Restore is required.")
                return
            }
            operationPhase = .idle
            isBusy = false
            startRequestID = nil
            keepAwakeRequested = false
            alert = .operationFailure(message: "Session did not start. \(freshSnapshot.statusDetail) Protection remains off.")
            announce(errorMessage ?? "Session did not start. Protection remains off.")
            return
        }

        // Capture every selected timer before BEGIN. An absent baseline can
        // never later become a successful rollback by nil equality.
        guard (!powerPolicy.pluggedIn || freshSnapshot.acIdleSleepMinutes.map { $0 >= 0 } == true),
              (!powerPolicy.onBattery || freshSnapshot.batteryIdleSleepMinutes.map { $0 >= 0 } == true) else {
            finishRejectedStart("LidSwitch could not verify the sleep settings for your selected power sources. Keep Mac awake stays off.")
            return
        }

        let sessionID = UUID()
        sessionEpoch &+= 1
        let generation = sessionEpoch
        sessionWasAcknowledged = false
        sessionWasPresentedActive = false

        let cleanupOwner = RemoteAuthorityCleanupOwnership(
            sessionID: sessionID,
            generation: generation,
            originalACIdleSleepMinutes: freshSnapshot.acIdleSleepMinutes,
            powerPolicy: powerPolicy,
            originalBatteryIdleSleepMinutes: freshSnapshot.batteryIdleSleepMinutes
        )

        // Both the durable write and authenticated BEGIN can block. Keep the
        // controls responsive and let cancellation join this work before
        // restoring or verifying idle. A queued write cannot outlive its owner.
        let effects = sideEffects
        let registrationOwner = automatic
        let automaticService = registrationOwner?.service
        let window = HelperBeginWindow(timeLimit: timeLimit)
        timeLimit.bind { [weak window] in window?.cancel() }
        pendingStartWork = Task.detached(priority: .userInitiated) { [self] in
            guard !Task.isCancelled else { return }
            if let resume {
                let challenge = UUID()
                let observed = automaticService?.inspect()
                let eligible = observed == .armed(resume)
                if eligible, let pending = resume.pendingID, pending != freshSnapshot.helperStatus?.sessionID {
                    // A predecessor projection can outlive a newly accepted
                    // or cancelled BEGIN. Resolve the exact reserved UUID
                    // before treating it as an attempt that never ran.
                    let prior = try? effects.inspectDetachedIdle?(pending, 2)
                    guard let prior, AutomaticResumeDecision.accepts(prior, challenge: pending,
                                                                     record: resume, source: freshSnapshot.source)
                    else {
                        let stopped = prior?.sessionID == pending && prior?.state == .terminal
                            && (prior?.reason == "user-end" || prior?.reason == "peer-restore")
                        await MainActor.run {
                            guard canContinueStart(requestID, generation: generation) else { return }
                            deferAutomaticStart(stopped ? .stop : .wait)
                        }
                        return
                    }
                }
                let proof = eligible ? try? effects.inspectDetachedIdle?(challenge, 2) : nil
                guard let proof, AutomaticResumeDecision.accepts(proof, challenge: challenge,
                                                                 record: resume, source: freshSnapshot.source),
                      automaticService?.inspect() == .armed(resume) else {
                    await MainActor.run {
                        guard canContinueStart(requestID, generation: generation) else { return }
                        deferAutomaticStart(eligible ? .wait : .stop)
                    }
                    return
                }
                guard let registrationOwner,
                      await registrationOwner.reserve(sessionID, replacing: resume,
                                                       after: freshSnapshot.helperStatus) else {
                    await MainActor.run {
                        guard canContinueStart(requestID, generation: generation) else { return }
                        deferAutomaticStart(.stop)
                    }
                    return
                }
            }
            do {
                // Automatic preflight already requires a verified disabled
                // preference record. Never overwrite a concurrent source edit.
                if resume == nil { try effects.writeDesiredStateDisabled() }
            } catch {
                await MainActor.run {
                    guard canContinueStart(requestID, generation: generation) else { return }
                    pendingStartWork = nil
                    activeSessionID = sessionID
                    beginFailedStartResolution(
                        sessionID: sessionID, cleanupOwner: nil,
                        detail: errorMessage(for: error, fallback: "Nothing was enabled.")
                    )
                }
                return
            }

            // Register ownership on the main actor immediately before BEGIN.
            // A cancellation during the preference write never reaches XPC.
            let authorized = await MainActor.run {
                guard canContinueStart(requestID, generation: generation) else { return false }
                guard !expireAutoStopIfNeeded() else { return false }
                guard keepAwakeRequested, resume == nil || automatic?.record?.pendingID == sessionID else {
                    cancelPendingStart()
                    return false
                }
                activeSessionID = sessionID
                cleanupOwnership = cleanupOwner
                return true
            }
            guard authorized else { return }
            guard !Task.isCancelled else {
                cleanupOwner.markProtocolTerminal()
                return
            }
            let result: Result<PowerControllerLeaseIssueResolution, Error>
            do {
                if let issue = effects.issueLeaseWithPolicy {
                    result = .success(try await issue(sessionID, powerPolicy, window))
                } else {
                    result = .success(try effects.issueLease(sessionID))
                }
            } catch is HelperBeginWindow.WithdrawnBeforeSend {
                cleanupOwner.markProtocolTerminal()
                return
            } catch {
                result = .failure(error)
            }
            // Even after cancellation an exact no-authority reply matters:
            // never issue a speculative RESTORE for a generation that did not
            // start. Ambiguous delivery retains the single cleanup claim.
            switch result {
            case .success(.idle(let reply)), .success(.terminal(let reply)):
                if reply.sessionID == sessionID && (reply.state == .idle || reply.state == .terminal) {
                    cleanupOwner.markProtocolTerminal(reply: reply)
                }
            default: break
            }
            await completeStart(requestID: requestID, cleanupOwner: cleanupOwner, result: result)
        }
    }

    private func canContinueStart(_ requestID: UUID, generation: Int) -> Bool {
        !terminationInvalidated && startRequestID == requestID && isStarting && sessionEpoch == generation
    }

    private func completeStart(
        requestID: UUID,
        cleanupOwner: RemoteAuthorityCleanupOwnership,
        result: Result<PowerControllerLeaseIssueResolution, Error>
    ) {
        let sessionID = cleanupOwner.sessionID
        guard canContinueStart(requestID, generation: cleanupOwner.generation),
              activeSessionID == sessionID, cleanupOwnership === cleanupOwner else { return }
        guard !expireAutoStopIfNeeded() else { return }
        pendingStartWork = nil
        guard keepAwakeRequested else { cancelPendingStart(); return }
        switch result {
        case .success(.issued(let lease)), .success(.reconnected(let lease)):
            guard lease.sessionID == sessionID, lease.expiresMonotonic.isFinite,
                  lease.expiresMonotonic > MonotonicClock.seconds() else {
                beginFailedStartResolution(sessionID: sessionID, cleanupOwner: cleanupOwner,
                    detail: "The helper did not return a current lease for this session.")
                return
            }
            cleanupOwner.markAuthorityIssued()
            beginActivity()
            scheduleHeartbeat(
                for: sessionID,
                initialLeaseExpiresMonotonic: lease.expiresMonotonic,
                cleanupOwner: cleanupOwner
            )
        case .success(.idle(let reply)), .success(.terminal(let reply)):
            guard cleanupOwner.beginExcludedAuthority else {
                beginFailedStartResolution(sessionID: sessionID, cleanupOwner: cleanupOwner,
                    detail: "The helper could not verify the requested session.")
                return
            }
            resolveNoAuthorityBegin(
                sessionID: sessionID,
                cleanupOwner: cleanupOwner,
                reply: reply,
                detail: HelperRestoreGuidance.startFailure(reply.reason)
            )
        case .success(.authorityMayRemain(let reason)):
            beginFailedStartResolution(
                sessionID: sessionID,
                cleanupOwner: cleanupOwner,
                detail: HelperRestoreGuidance.startFailure(reason)
            )
        case .failure(let error):
            beginFailedStartResolution(
                sessionID: sessionID, cleanupOwner: cleanupOwner,
                detail: errorMessage(for: error, fallback: "The helper did not resolve the Start request.")
            )
        }

        // The serial heartbeat acknowledges remote authority. Presentation
        // remains verifying and cancelable until this generation is projected.
    }

    private func finishRejectedStart(_ message: String) {
        if automaticStart != nil { automatic?.stopAfterFailedStart() }
        automaticStart = nil
        keepAwakeRequested = false
        startAfterHelperPreparation = false
        startRequestID = nil
        operationPhase = .idle
        isBusy = false
        alert = .operationFailure(message: message)
        announce(message)
    }

    /// BEGIN/RECONNECT may authenticate that this exact generation never
    /// became active. That closes only this owner's authority question: it
    /// does not fabricate a power rollback, issue END/RESTORE, or turn an
    /// unrelated/nil snapshot into a success signal.
    private func resolveNoAuthorityBegin(
        sessionID: UUID,
        cleanupOwner: RemoteAuthorityCleanupOwnership,
        reply: HelperControlReply,
        detail: String
    ) {
        guard activeSessionID == sessionID,
              cleanupOwnership === cleanupOwner,
              reply.sessionID == sessionID,
              reply.state == .idle || reply.state == .terminal
        else { return }
        if automaticStart != nil { automatic?.stopAfterFailedStart() }
        automaticStart = nil
        keepAwakeRequested = false
        startAfterHelperPreparation = false
        startRequestID = nil
        sessionEpoch &+= 1
        endLocalSession(
            revokeLease: false,
            reason: "begin-protocol-terminal",
            operationPhaseAfterEnd: .idle
        )
        cleanupOwner.markProtocolTerminalResolved()
        cleanupOwnership = nil
        isBusy = false
        operationPhase = .idle
        alert = .operationFailure(message: "Session did not start. \(detail) No change to your sleep settings was confirmed.")
        announce(errorMessage ?? "Session did not start.")
    }

    private func beginFailedStartResolution(
        sessionID: UUID,
        cleanupOwner: RemoteAuthorityCleanupOwnership?,
        detail: String
    ) {
        guard activeSessionID == sessionID else { return }
        if automaticStart != nil { automatic?.stopAfterFailedStart() }
        automaticStart = nil
        if let cleanupOwner {
            guard cleanupOwnership === cleanupOwner else { return }
        } else {
            guard cleanupOwnership == nil else { return }
        }
        keepAwakeRequested = false
        startAfterHelperPreparation = false

        // Invalidate late preflight/heartbeat/activity publication first, then
        // claim at most one bounded raw terminal effect. Neither a failed send
        // nor a protocol-terminal reply is presented as safe idle: only the
        // detached fresh waiter below can publish Protection off.
        startRequestID = nil
        sessionEpoch &+= 1
        operationPhase = .cancelRestoring
        isBusy = true
        alert = nil
        endLocalSession(
            revokeLease: cleanupOwner?.requiresSafetyResolution == true,
            reason: "start-failed",
            operationPhaseAfterEnd: .cancelRestoring
        )
        let operationEpoch = sessionEpoch
        let expectedOwner = cleanupOwner
        let terminationReplyID = pendingTerminationReply?.id
        snapshotProviders.invalidateInventory()
        let safeRollbackWaiter = safeRollbackWaiter
        let terminalCleanup = terminalCleanup
        let providers = snapshotProviders
        let inspect = sideEffects.inspectDetachedIdle

        Task.detached {
            await terminalCleanup?.value
            let (next, confirmedIdle, interrupted) = Self.checkStartRollback(
                owner: expectedOwner, providers: providers, inspect: inspect, waiter: safeRollbackWaiter
            )
            await MainActor.run {
                guard self.sessionEpoch == operationEpoch,
                      self.operationPhase == .cancelRestoring,
                      self.activeSessionID == nil
                else { return }
                self.snapshot = next
                defer {
                    if next.installationInventoryPending, !self.terminationInvalidated,
                       self.sessionEpoch == operationEpoch { self.refresh() }
                }
                let restored = confirmedIdle || self.provesCompleteRollback(next, for: expectedOwner)
                guard restored else {
                    self.alert = expectedOwner?.needsStartReadback == true
                        ? .rollbackVerificationFailure(reason: "start-unconfirmed")
                        : .operationFailure(message: "LidSwitch could not confirm that the session ended. \(detail) Use Restore Sleep or Refresh before trying again.")
                    self.operationPhase = .recoveryRequired
                    self.isBusy = false
                    if interrupted { self.scheduleStartVerification() }
                    self.announce(self.errorMessage ?? self.displayedStatus.accessibilityState)
                    self.resolveRestorationTerminationReply(false, expectedID: terminationReplyID)
                    return
                }
                self.releaseCleanupOwnership(expectedOwner, afterSafeSnapshot: next)
                self.alert = .operationFailure(message: "Session did not start. \(detail) Protection remains off. Try turning on Keep Mac awake again.")
                self.announce(self.errorMessage ?? "Session did not start. Protection remains off.")
                self.operationPhase = .idle
                self.isBusy = false
                self.resolveRestorationTerminationReply(true, expectedID: terminationReplyID)
            }
        }
    }

#if DEBUG
    func invalidateStartRequestForTesting() {
        startRequestID = nil
        operationPhase = .idle
        isBusy = false
        sessionEpoch &+= 1
    }
#endif

    func cancelPendingStart() {
        automatic?.disable()
        cancelPendingStart(terminationReplyID: nil)
    }

    private func cancelPendingStart(terminationReplyID: UUID?) {
        guard isStarting else { return }
        automaticStart = nil
        keepAwakeRequested = false
        startAfterHelperPreparation = false
        // Invalidating before revocation makes every stale preflight or helper
        // acknowledgement inert. The generation-bound claim remains the only
        // owner shared by direct and heartbeat terminal mechanics.
        startRequestID = nil
        sessionEpoch &+= 1
        let cancelRequiresRevocation = activeSessionID != nil
            || heartbeat != nil
            || cleanupOwnership?.requiresSafetyResolution == true
        let expectedOwner = cleanupOwnership
        operationPhase = .cancelRestoring
        isBusy = true
        alert = nil
        endLocalSession(
            revokeLease: cancelRequiresRevocation,
            reason: "pending-start-cancelled",
            operationPhaseAfterEnd: .cancelRestoring
        )
        let operationEpoch = sessionEpoch
        let safeRollbackWaiter = safeRollbackWaiter
        let terminalCleanup = terminalCleanup
        let providers = snapshotProviders
        let inspect = sideEffects.inspectDetachedIdle
        Task.detached {
            await terminalCleanup?.value
            let (next, confirmedIdle, interrupted) = Self.checkStartRollback(
                owner: expectedOwner, providers: providers, inspect: inspect, waiter: safeRollbackWaiter
            )
            await MainActor.run {
                guard self.sessionEpoch == operationEpoch,
                      self.operationPhase == .cancelRestoring,
                      self.activeSessionID == nil
                else { return }
                self.snapshot = next
                guard Self.hasNoOwnedSession(next) else {
                    self.alert = .rollbackVerificationFailure(reason: "pending-start-cancelled")
                    self.announce(self.errorMessage ?? "Restore required before continuing.")
                    self.operationPhase = .recoveryRequired
                    self.isBusy = false
                    self.resolveRestorationTerminationReply(false, expectedID: terminationReplyID)
                    return
                }
                let restored = confirmedIdle || self.provesCompleteRollback(next, for: expectedOwner)
                if restored {
                    self.releaseCleanupOwnership(expectedOwner, afterSafeSnapshot: next)
                    self.alert = nil
                    self.announce("Session canceled. Protection off. System sleep restored.")
                } else {
                    self.alert = .rollbackVerificationFailure(reason: "pending-start-cancelled")
                }
                self.operationPhase = restored ? .idle : .recoveryRequired
                self.isBusy = false
                if !restored {
                    if interrupted { self.scheduleStartVerification() }
                    self.announce(self.errorMessage ?? self.displayedStatus.accessibilityState)
                }
                self.resolveRestorationTerminationReply(restored, expectedID: terminationReplyID)
                if (terminationReplyID == nil || !restored), next.installationInventoryPending {
                    self.refresh()
                }
            }
        }
    }

    func stopSession() {
        pendingTimer = nil
        automatic?.disable()
        keepAwakeRequested = false
        startAfterHelperPreparation = false
        stopSession(
            quitWhenRestored: false,
            terminationReplyID: pendingTerminationReply?.id
        )
    }

    func restoreNow() {
        guard !isBusy || isCancelRestoring else { return }
        pendingTimer = nil
        automatic?.disable()
        keepAwakeRequested = false
        startAfterHelperPreparation = false
        let terminationReplyID = pendingTerminationReply?.id
        // A stale button/shortcut must not repeat a known-unavailable RESTORE
        // or silently cross into administrator authorization.
        if primaryAction == .prepareHelper,
           snapshot.restoreRequired || operationPhase == .recoveryRequired || restoreRequiresHelperRepair {
            alert = .installedHelperRestoreFailure(message: HelperRestoreGuidance.repairDetail)
            announce(HelperRestoreGuidance.repairDetail)
            resolveTerminationReply(false, expectedID: terminationReplyID)
            return
        }
        let expectedOwner = cleanupOwnership
        operationPhase = .endingRestoring
        isBusy = true
        alert = nil
        endLocalSession(
            revokeLease: true,
            reason: "explicit-restore",
            operationPhaseAfterEnd: .endingRestoring
        )
        let operationEpoch = sessionEpoch
        snapshotProviders.invalidateInventory()
        let restoreVerificationWaiter = restoreVerificationWaiter
        let terminalCleanup = terminalCleanup
        let providers = snapshotProviders
        let inspect = sideEffects.inspectDetachedIdle

        Task.detached {
            await terminalCleanup?.value
            var recoveryFailureMessage: String?
            var recoveryRequiresRepair = false
            let next: PowerSnapshot
            if let checked = Self.confirmLostStartIfPossible(
                owner: expectedOwner, providers: providers, inspect: inspect
            ) {
                next = checked
            } else if let owner = expectedOwner, owner.hasAuthenticatedTerminalProof, let inspect {
                // The first reply proved END, but a value may have changed
                // before the native sample. Ask for this terminal generation
                // again without sending another power-changing request.
                let reply = try? inspect(owner.sessionID, 1)
                next = providers.detachedSnapshot()
                if let reply, reply.state == .terminal {
                    owner.recordAuthenticatedTerminalProof(.alreadyTerminal(reply))
                }
            } else {
                do {
                    let result = try self.sideEffects.restoreSleep()
                    try Self.requireInstalledHelperSafeIdle(
                        result,
                        fallback: "The installed helper did not prove a safe idle state."
                    )
                } catch {
                    recoveryFailureMessage = HelperRestoreGuidance.failureDetail(error)
                    recoveryRequiresRepair = (error as? HelperControlError)?.requiresInlineRepair == true
                }
                // A definite repair rejection cannot improve by waiting for
                // a status publication the helper did not promise.
                next = recoveryRequiresRepair ? providers.detachedSnapshot() : restoreVerificationWaiter()
            }
            await MainActor.run {
                guard self.sessionEpoch == operationEpoch, self.activeSessionID == nil else { return }
                self.snapshot = next
                guard Self.hasNoOwnedSession(next) else {
                    self.alert = .operationFailure(message: "LidSwitch could not prove that the prior session identity was detached. Recovery controls remain active.")
                    self.announce(self.errorMessage ?? "A detached session state could not be verified.")
                    self.operationPhase = .recoveryRequired
                    self.isBusy = false
                    self.resolveRestorationTerminationReply(false, expectedID: terminationReplyID)
                    return
                }
                let restored = self.provesCompleteRollback(next, for: expectedOwner)
                if restored {
                    self.releaseCleanupOwnership(expectedOwner, afterSafeSnapshot: next)
                    self.restoreRequiresHelperRepair = false
                    self.alert = nil
                    self.announce("System sleep has been restored.")
                } else {
                    self.restoreRequiresHelperRepair = recoveryRequiresRepair
                    let detail = recoveryFailureMessage ?? HelperRestoreGuidance.verificationDetail(next)
                    let action = HelperRestoreGuidance.nextStep(requiresRepair: self.restoreRequiresHelperRepair)
                    let message = HelperRestoreGuidance.recoveryDetail(next, requiresRepair: self.restoreRequiresHelperRepair)
                        ?? "Normal sleep has not been verified. \(detail) \(action)"
                    self.alert = .installedHelperRestoreFailure(message: message)
                    self.announce(self.errorMessage ?? "System sleep restoration could not be verified.")
                }
                self.operationPhase = restored ? .idle : .recoveryRequired
                self.isBusy = false
                self.resolveRestorationTerminationReply(restored, expectedID: terminationReplyID)
                if terminationReplyID == nil { self.refresh(forceFresh: true) }
            }
        }
    }

    func uninstallHelper() {
        guard !isBusy, !isChecking else { return }
        pendingTimer = nil
        automatic?.disable()
        keepAwakeRequested = false
        startAfterHelperPreparation = false
        let operationEpoch = beginAdministratorConvergence(
            reason: "uninstall-helper",
            phase: .removingHelper
        )
        let failureVerificationWaiter = restoreVerificationWaiter
        let terminalCleanup = terminalCleanup

        Task.detached {
            await terminalCleanup?.value
            do {
                let result = try self.sideEffects.uninstallHelper()
                try Self.requireAdministratorSafeIdle(
                    result,
                    fallback: "The uninstall transaction did not prove a safe idle state."
                )
                await MainActor.run {
                    guard self.sessionEpoch == operationEpoch, self.activeSessionID == nil else { return }
                    self.refresh(
                        forceFresh: true,
                        purpose: .uninstallConvergence(operationEpoch: operationEpoch)
                    )
                }
            } catch {
                let next = failureVerificationWaiter()
                await self.finishAdministratorFailure(
                    error,
                    fallback: "The helper could not be removed safely.",
                    next: next,
                    operationEpoch: operationEpoch,
                    expectedPhase: .removingHelper
                )
            }
        }
    }

    private func completeUninstallConvergence(_ next: PowerSnapshot, operationEpoch: Int) {
        guard sessionEpoch == operationEpoch,
              activeSessionID == nil,
              operationPhase == .removingHelper
        else { return }
        guard Self.hasNoOwnedSession(next) else {
            alert = .operationFailure(message: "Removal finished, but a fresh detached session state was not proved. LidSwitch is keeping recovery controls active.")
            announce(errorMessage ?? "A detached session state could not be verified.")
            operationPhase = .recoveryRequired
            isBusy = false
            return
        }
        if Self.isVerifiedSafeIdle(next) {
            releaseCleanupOwnership(cleanupOwnership, afterSafeSnapshot: next)
        }
        let removed = next.sleepDisabledVerified
            && !next.sleepDisabled
            && !next.helperArtifactsPresent
            && next.helperLaunchdState == .absent
            && !next.helperRecoveryRequired
            && !next.installationInventoryPending
            && !next.installationInventoryIndeterminate
        if removed {
            alert = nil
            announce("The helper was removed and system sleep was restored.")
        } else {
            alert = .operationFailure(message: "Removal completed, but the exact safe uninstalled state could not be verified.")
            announce(errorMessage ?? "Helper removal could not be verified.")
        }
        operationPhase = .idle
        isBusy = false
    }

    func quitSafely() {
        guard pendingTerminationReply == nil, !quitAfterVerification, !terminationInvalidated else { return }
        pendingTimer = nil
        automatic?.disable()
        if retainQuitDuringStartVerification() {
            recheckUnconfirmedStart()
            return
        }
        prepareForSystemTermination { [weak self] restored in
            guard let self, !self.terminationInvalidated else { return }
            if restored {
                self.terminateAfterVerifiedRestoration()
            } else {
                _ = self.retainQuitDuringStartVerification()
            }
        }
    }

    /// Only a Quit chosen in LidSwitch can persist across a missing reply.
    /// Never hold an AppKit shutdown callback across background retries.
    private func retainQuitDuringStartVerification() -> Bool {
        guard awaitingStartVerification, let owner = cleanupOwnership else { return false }
        deferredQuit = (owner, sessionEpoch)
        announce(displayedStatus.accessibilityState)
        return true
    }

    func stayOpen() {
        guard quitAfterVerification else { return }
        deferredQuit = nil
        announce(displayedStatus.accessibilityState)
    }

    private func terminateAfterVerifiedRestoration() {
        guard !terminationInvalidated, !nextTerminationIsAuthorized else { return }
        if let automatic, let pending = automatic.disable() {
            Task { [weak self] in
                await pending.value
                guard let self, self.automaticPhase == .off,
                      !self.requiresTerminationCleanup else { return }
                self.terminateAfterVerifiedRestoration()
            }
            return
        }
        nextTerminationIsAuthorized = true
        sideEffects.terminateApplication()
    }

    func prepareForSystemTermination(preservingAutomaticResume: Bool = false,
                                     completion: @escaping (Bool) -> Void) {
        guard !quitAfterVerification else { completion(false); return }
        pendingTimer = nil
        let revocation = automatic?.beginTermination(preserve: preservingAutomaticResume,
                                                     ending: activeSessionID ?? cleanupOwnership?.sessionID)
        prepareSleepForTermination { [weak self] restored in
            guard let self else { completion(false); return }
            guard let revocation else {
                if !restored { self.automatic?.terminationCancelled() }
                completion(restored)
                return
            }
            Task { @MainActor in
                await revocation.value
                let ready = restored && (preservingAutomaticResume || !self.requiresAutomaticTermination)
                if !ready { self.automatic?.terminationCancelled() }
                completion(ready)
            }
        }
    }

    private func prepareSleepForTermination(completion: @escaping (Bool) -> Void) {
        keepAwakeRequested = false
        startAfterHelperPreparation = false
        // Restore & Quit is an authoritative cancellation request, not an
        // ordinary busy-state query. Invalidate a pending Start generation
        // immediately so a held preflight cannot issue desired state, a lease,
        // BEGIN, a heartbeat, or an activity after AppKit has asked to quit.
        if isStarting, authenticatedOwnedSessionID == nil {
            guard let replyID = registerTerminationReply(completion) else { return }
            cancelPendingStart(terminationReplyID: replyID)
            return
        }
        if isBusy, operationPhase == .endingRestoring || operationPhase == .cancelRestoring {
            // The existing operation already owns rollback. Retain this Quit
            // request and let its current-generation completion answer it.
            _ = registerTerminationReply(completion)
            return
        }
        guard !isBusy else {
            alert = .operationFailure(message: "LidSwitch is still finishing a safety operation. Wait for it to complete, then use Restore and Quit again.")
            announce(errorMessage ?? "A LidSwitch safety operation is still in progress.")
            completion(false)
            return
        }
        guard requiresTerminationCleanup else {
            completion(true)
            return
        }
        guard let replyID = registerTerminationReply(completion) else { return }
        stopSession(quitWhenRestored: false, terminationReplyID: replyID)
    }

    private func registerTerminationReply(
        _ completion: @escaping (Bool) -> Void
    ) -> UUID? {
        guard pendingTerminationReply == nil else {
            completion(false)
            return nil
        }
        let id = UUID()
        pendingTerminationReply = PendingTerminationReply(id: id, completion: completion)
        return id
    }

    private func resolveTerminationReply(_ restored: Bool, expectedID: UUID?) {
        guard let expectedID,
              let pendingTerminationReply,
              pendingTerminationReply.id == expectedID
        else { return }
        // Release ownership before calling AppKit. A synchronous lifecycle
        // callback or stale waiter can never consume the same reply twice.
        self.pendingTerminationReply = nil
        pendingTerminationReply.completion(restored)
    }

    /// Call only after the restoration waiter's epoch guard. A Quit received
    /// after that waiter started belongs to the same restoration, while an
    /// explicitly captured reply still cannot consume a replacement request.
    private func resolveRestorationTerminationReply(_ restored: Bool, expectedID: UUID?) {
        resolveTerminationReply(restored, expectedID: expectedID ?? pendingTerminationReply?.id)
    }

    func consumeAuthorizedTermination() -> Bool {
        defer { nextTerminationIsAuthorized = false }
        return nextTerminationIsAuthorized
    }

    func revokeForImmediateTermination() {
        pendingTimer = nil
        // Will-terminate is an unconditional generation boundary. Invalidate a
        // held Start preflight before inspecting whether BEGIN or a heartbeat
        // exists, so its late completion can never acquire root authority.
        let pendingReplyID = pendingTerminationReply?.id
        resolveTerminationReply(false, expectedID: pendingReplyID)
        terminationInvalidated = true
        keepAwakeRequested = false
        startAfterHelperPreparation = false
        sessionEpoch &+= 1
        startRequestID = nil
        activeRefreshPurpose = nil
        pendingRefresh = nil
        operationPhase = .idle
        isBusy = false
        // A successful Restore-and-Quit has already consumed the generation's
        // claim. AppKit re-entry can observe the owner, but cannot append a
        // second raw terminal effect.
        if cleanupOwnership?.requiresSafetyResolution == true
            || activeSessionID != nil
            || heartbeat != nil
        {
            endLocalSession(revokeLease: true, reason: "peer-termination")
        }
        refreshTimer?.invalidate()
        refreshTimer = nil
        if let source = powerSourceRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .defaultMode)
            powerSourceRunLoopSource = nil
        }
    }

    private func stopSession(
        quitWhenRestored: Bool,
        terminationReplyID: UUID?,
        preferencesAfterEnd: PowerPreferences? = nil,
        preserveIntent: Bool = false
    ) {
        keepAwakeRequested = preserveIntent
            && preferencesAfterEnd?.sessionPowerPolicy != nil
            && !terminationInvalidated && pendingTerminationReply == nil
        startAfterHelperPreparation = false
        guard !isBusy || isCancelRestoring else {
            resolveTerminationReply(false, expectedID: terminationReplyID)
            return
        }

        let alreadyDetached = !isCancelRestoring && cleanupOwnership == nil
            && activeSessionID == nil && heartbeat == nil && snapshot.ownedSessionID == nil
        operationPhase = .endingRestoring
        isBusy = true
        alert = nil
        let expectedOwner = cleanupOwnership
        endLocalSession(
            revokeLease: true,
            reason: "user-end",
            operationPhaseAfterEnd: .endingRestoring
        )
        let operationEpoch = sessionEpoch
        // If the normal authenticated END cannot prove idle, the fallback
        // administrator mutation must never race a cached installation view.
        snapshotProviders.invalidateInventory()

        let safeRollbackWaiter = safeRollbackWaiter
        let terminalCleanup = terminalCleanup
        let snapshotProviders = snapshotProviders
        let inspect = sideEffects.inspectDetachedIdle
        Task.detached {
            await terminalCleanup?.value
            // A source change belongs after the old generation's terminal
            // exchange. Neither saving nor a later BEGIN may overtake END.
            let savedPreferenceFailure: String?
            if let preferencesAfterEnd {
                let preferenceResult = await MainActor.run { () -> (current: Bool, failure: String?) in
                    guard self.sessionEpoch == operationEpoch, self.activeSessionID == nil,
                          self.operationPhase == .endingRestoring else { return (false, nil) }
                    do {
                        try self.persistSourcePreferences(preferencesAfterEnd)
                    } catch {
                        self.keepAwakeRequested = false
                        return (true, "Your power-source choice could not be saved. Keep Mac awake is off; refresh and try again.")
                    }
                    return (true, nil)
                }
                guard preferenceResult.current else { return }
                savedPreferenceFailure = preferenceResult.failure
            } else {
                savedPreferenceFailure = nil
            }
            // Without a local generation there is no pending END to await.
            // Inspect once, then go directly to authenticated RESTORE if needed.
            var next: PowerSnapshot
            if let checked = Self.confirmLostStartIfPossible(
                owner: expectedOwner, providers: snapshotProviders, inspect: inspect
            ) {
                next = checked
            } else if alreadyDetached || expectedOwner?.needsStartReadback == true {
                next = snapshotProviders.detachedSnapshot()
            } else {
                next = await Self.rollbackSnapshot(
                    for: expectedOwner, snapshotProviders: snapshotProviders, waiter: safeRollbackWaiter
                )
            }
            var recoveryFailureMessage: String?
            var recoveryRequiresRepair = false
            // A definite unresolved result is not a reason to issue another
            // command. Explicit recovery can check the retained evidence.
            let unresolvedEnd = expectedOwner != nil && next.sleepRecoveryIssue != nil
            if !(unresolvedEnd || expectedOwner?.provesFullRollback(next) == true
                    || expectedOwner?.hasAuthenticatedTerminalProof == true
                    || (expectedOwner == nil && Self.isVerifiedSafeIdle(next))) {
                do {
                    let result = try self.sideEffects.restoreSleep()
                    try Self.requireInstalledHelperSafeIdle(
                        result,
                        fallback: "The installed helper did not prove safe idle for Restore-and-Quit."
                    )
                    self.snapshotProviders.invalidateInventory()
                    next = safeRollbackWaiter()
                } catch {
                    recoveryRequiresRepair = (error as? HelperControlError)?.requiresInlineRepair == true
                    let detail = (error as NSError).localizedDescription
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    recoveryFailureMessage = detail.isEmpty
                        ? "The installed helper recovery did not complete."
                        : detail
                }
            }
            await MainActor.run {
                guard self.sessionEpoch == operationEpoch, self.activeSessionID == nil else { return }
                let restored = self.provesCompleteRollback(next, for: expectedOwner)
                self.snapshot = self.applySavedPreferences(from: next)
                if !next.source.isKnown || !next.sleepDisabledVerified {
                    self.keepAwakeRequested = false
                }
                guard Self.hasNoOwnedSession(next) else {
                    self.keepAwakeRequested = false
                    self.alert = .operationFailure(message: "LidSwitch stopped renewing the session, but a fresh detached session state was not proved. Keep LidSwitch open and retry Restore Sleep.")
                    self.announce(self.errorMessage ?? "A detached session state could not be verified.")
                    self.operationPhase = .recoveryRequired
                    self.isBusy = false
                    self.resolveRestorationTerminationReply(false, expectedID: terminationReplyID)
                    return
                }
                if restored {
                    self.releaseCleanupOwnership(expectedOwner, afterSafeSnapshot: next)
                    self.restoreRequiresHelperRepair = false
                    if let savedPreferenceFailure {
                        self.automatic?.stopForChangedSettings()
                        self.alert = .operationFailure(message: savedPreferenceFailure)
                        self.announce(savedPreferenceFailure)
                    } else {
                        self.announce(self.keepAwakeRequested
                            ? "Normal sleep restored. Applying your power-source choice."
                            : "Protection off. System sleep has been restored.")
                    }
                    if quitWhenRestored {
                        self.nextTerminationIsAuthorized = true
                        self.sideEffects.terminateApplication()
                    } else if terminationReplyID == nil {
                        self.refresh(forceFresh: true)
                    }
                } else {
                    self.keepAwakeRequested = false
                    self.restoreRequiresHelperRepair = self.restoreRequiresHelperRepair || recoveryRequiresRepair
                    let detail = recoveryFailureMessage ?? HelperRestoreGuidance.verificationDetail(next)
                    let action = HelperRestoreGuidance.nextStep(requiresRepair: self.restoreRequiresHelperRepair)
                    let message = HelperRestoreGuidance.recoveryDetail(next, requiresRepair: self.restoreRequiresHelperRepair)
                        ?? "Normal sleep has not been verified. \(detail) \(action)"
                    self.alert = .installedHelperRestoreFailure(message: message)
                    self.announce(self.errorMessage ?? "Restore required before quitting.")
                    if terminationReplyID == nil { self.refresh(forceFresh: true) }
                }
                self.operationPhase = restored ? .idle : .recoveryRequired
                self.isBusy = false
                self.resolveRestorationTerminationReply(restored, expectedID: terminationReplyID)
            }
        }
    }

#if DEBUG
    nonisolated static var helperRollbackVerificationTimeoutForTesting: TimeInterval {
        helperRollbackVerificationTimeout
    }

    func simulateHeartbeatEndForTesting(sessionID: UUID, reason: String) {
        activeSessionID = sessionID
        heartbeatDidEnd(sessionID, epoch: sessionEpoch, reason: reason)
    }

    func simulateNewSessionForTesting(_ sessionID: UUID) {
        sessionEpoch &+= 1
        activeSessionID = sessionID
        isBusy = false
        operationPhase = .idle
    }

    var activeSessionIDForTesting: UUID? { activeSessionID }
    var startWorkPendingForTesting: Bool { pendingStartWork != nil }
    var startReadbackInFlightForTesting: Bool { startReadbackInFlight }
    var sessionEpochForTesting: Int { sessionEpoch }
    var cleanupOwnerSessionIDForTesting: UUID? { cleanupOwnership?.sessionID }
    var cleanupOwnerGenerationForTesting: Int? { cleanupOwnership?.generation }

    nonisolated static func cleanupProofForTesting(
        sessionID: UUID,
        originalACIdleSleepMinutes: Int,
        snapshot: PowerSnapshot,
        powerPolicy: SessionPowerPolicy = .pluggedInOnly,
        originalBatteryIdleSleepMinutes: Int? = nil
    ) -> Bool {
        RemoteAuthorityCleanupOwnership(
            sessionID: sessionID,
            generation: 1,
            originalACIdleSleepMinutes: originalACIdleSleepMinutes,
            powerPolicy: powerPolicy,
            originalBatteryIdleSleepMinutes: originalBatteryIdleSleepMinutes
        ).provesFullRollback(snapshot)
    }

    nonisolated static func authenticatedCleanupReplyProofForTesting(
        sessionID: UUID,
        originalACIdleSleepMinutes: Int,
        resolution: HelperGenerationTerminationResolution?,
        powerPolicy: SessionPowerPolicy = .pluggedInOnly,
        originalBatteryIdleSleepMinutes: Int? = nil
    ) -> Bool {
        let owner = RemoteAuthorityCleanupOwnership(
            sessionID: sessionID,
            generation: 1,
            originalACIdleSleepMinutes: originalACIdleSleepMinutes,
            powerPolicy: powerPolicy,
            originalBatteryIdleSleepMinutes: originalBatteryIdleSleepMinutes
        )
        owner.recordAuthenticatedTerminalProof(resolution)
        return owner.hasAuthenticatedTerminalProof
    }

    nonisolated static func heartbeatAuthenticatedCleanupReplyProofForTesting(
        sessionID: UUID,
        originalACIdleSleepMinutes: Int,
        resolution: HelperGenerationTerminationResolution?
    ) -> Bool {
        let owner = RemoteAuthorityCleanupOwnership(
            sessionID: sessionID,
            generation: 1,
            originalACIdleSleepMinutes: originalACIdleSleepMinutes
        )
        guard HeartbeatTerminalProofHandoff.claim(owner) else { return false }
        HeartbeatTerminalProofHandoff.record(sessionID: sessionID, resolution: resolution)
        return owner.hasAuthenticatedTerminalProof
    }

    /// Lets a lifecycle fixture provide the same exact-session terminal
    /// receipt that production records after its raw heartbeat END/RESTORE
    /// exchange. The default fixture path remains nil and therefore cannot
    /// accidentally make an indeterminate cleanup green.
    nonisolated static func recordHeartbeatTerminalProofForTesting(
        sessionID: UUID,
        resolution: HelperGenerationTerminationResolution?
    ) {
        HeartbeatTerminalProofHandoff.record(sessionID: sessionID, resolution: resolution)
    }

    func simulateHeartbeatAcknowledgeForTesting(sessionID: UUID, epoch: Int) {
        heartbeatDidAcknowledge(sessionID, epoch: epoch)
    }

    func simulateHeartbeatEndForTesting(sessionID: UUID, epoch: Int, reason: String) {
        heartbeatDidEnd(sessionID, epoch: epoch, reason: reason)
    }
#endif

    private func scheduleHeartbeat(
        for sessionID: UUID,
        initialLeaseExpiresMonotonic: TimeInterval,
        cleanupOwner: RemoteAuthorityCleanupOwnership
    ) {
        guard cleanupOwnership === cleanupOwner,
              cleanupOwner.sessionID == sessionID
        else { return }
        if let heartbeat {
            let previousCleanup = terminalCleanup
            let stopping = heartbeat.stopInBackground(reason: "superseded-session")
            terminalCleanup = Task.detached {
                await previousCleanup?.value
                _ = await stopping.value
            }
        }
        let heartbeatEpoch = sessionEpoch
        let legacyFactory = sideEffects.makeHeartbeat
        let factory: PowerControllerSideEffects.PolicyHeartbeatFactory = sideEffects.makeHeartbeatWithPolicy
            ?? { sessionID, _, onAcknowledged, onEnded, claimCleanup in
                legacyFactory(sessionID, onAcknowledged, onEnded, claimCleanup)
            }
        let coordinator = factory(
            sessionID,
            cleanupOwner.powerPolicy,
            { [weak self] acknowledgedID in
                Task { @MainActor in
                    self?.heartbeatDidAcknowledge(acknowledgedID, epoch: heartbeatEpoch)
                }
            },
            { [weak self] endedID, reason in
                Task { @MainActor in
                    self?.heartbeatDidEnd(endedID, epoch: heartbeatEpoch, reason: reason)
                }
            },
            {
                HeartbeatTerminalProofHandoff.claim(cleanupOwner)
            }
        )
        guard let coordinator else { return }
        heartbeat = coordinator
        coordinator.start(
            sessionID: sessionID,
            initialLeaseExpiresMonotonic: initialLeaseExpiresMonotonic,
            initiallyAcknowledged: true,
            eventDrivenObservation: powerSourceRunLoopSource != nil,
            timeLimit: timeLimit
        )
        timeLimit.bind { [weak coordinator] in
            _ = coordinator?.stopInBackground(reason: "user-end")
        }
    }

    nonisolated private static func acceptsHeartbeatCallback(
        callbackSessionID: UUID,
        callbackEpoch: Int,
        activeSessionID: UUID?,
        currentEpoch: Int
    ) -> Bool {
        callbackSessionID == activeSessionID && callbackEpoch == currentEpoch
    }

    private func heartbeatDidAcknowledge(_ sessionID: UUID, epoch: Int) {
        guard Self.acceptsHeartbeatCallback(
            callbackSessionID: sessionID,
            callbackEpoch: epoch,
            activeSessionID: activeSessionID,
            currentEpoch: sessionEpoch
        ) else { return }
        guard !expireAutoStopIfNeeded() else { return }
        let firstAcknowledgement = !sessionWasAcknowledged
        sessionWasAcknowledged = true
        if firstAcknowledgement {
            isBusy = false
            startRequestID = nil
        }
        reconcileAcknowledgedSessionPresentation()
        if firstAcknowledgement { refresh() } else { refreshPresentation() }
    }

    /// A healthy renewal needs one fresh native read. Do not disable editing
    /// or reload installation data twice just because the panel is visible.
    /// A user action still supersedes this read by generation or session epoch.
    private func refreshPresentation() {
        guard sessionWasPresentedActive, let id = authenticatedOwnedSessionID,
              snapshot.ownedSessionID == id, !refreshInFlight, !isChecking, !isBusy,
              operationPhase == .idle, snapshot.sessionActive, !snapshot.hasCriticalSafetyIssue,
              snapshotProviders.activePresentationSnapshot != nil else {
            refresh()
            return
        }
        refreshGeneration &+= 1
        launchRefresh(generation: refreshGeneration, forceFresh: false, purpose: nil,
                      read: refreshTimer == nil ? .hiddenRenewal : .visibleRenewal)
    }

    private func reconcileAcknowledgedSessionPresentation() {
        guard operationPhase == .starting || operationPhase == .idle,
              let authenticatedOwnedSessionID
        else { return }
        if snapshot.ownedSessionID == authenticatedOwnedSessionID,
           snapshot.sessionActive, !snapshot.hasCriticalSafetyIssue {
            if operationPhase != .idle { operationPhase = .idle }
            if !sessionWasPresentedActive {
                sessionWasPresentedActive = true
                automaticStart = nil
                announce(snapshot.source.isAC ? "Keep Mac awake on while plugged in." : "Keep Mac awake on battery.")
            }
            if automaticPhase == .verifying, let current = activeResumeRecord() {
                automatic?.confirmed(current)
            }
        } else if snapshot.ownedSessionID == authenticatedOwnedSessionID, snapshot.timerCheckPending {
            operationPhase = .idle
        } else if PowerControllerDisplayContract.isAwaitingOwnedSessionProjection(
            snapshot, sessionID: authenticatedOwnedSessionID
        ) {
            // The panel's start phase keeps OFF available even while the next
            // inspection is held. It adds no lease or helper authority.
            operationPhase = .starting
        }
    }

    private func heartbeatDidEnd(_ sessionID: UUID, epoch: Int, reason: String) {
        guard Self.acceptsHeartbeatCallback(
            callbackSessionID: sessionID,
            callbackEpoch: epoch,
            activeSessionID: activeSessionID,
            currentEpoch: sessionEpoch
        ) else { return }
        // If the session ends during timer setup, cancel the request. Once
        // installed, a timer can pause safely because it keeps its deadline.
        let timerSetupInterrupted = pendingTimer != nil
        pendingTimer = nil
        automaticStart = nil
        automatic?.interrupted(session: sessionID, reason: reason,
                               wasVerified: sessionWasPresentedActive && autoStop == nil)
        // Either process can see the same excluded source first. A normal
        // request can pause. Only a separate opt-in can handle an expiry.
        let sourceChanged: Bool
        switch reason {
        case "power-disconnected", "power-source-excluded",
             "helper-terminal-ac-disconnect", "helper-terminal-power-source-excluded":
            sourceChanged = true
        default: sourceChanged = false
        }
        let preserveIntent = !timerSetupInterrupted && keepAwakeRequested && sourceChanged
            && revokedAutomaticSession != sessionID && !terminationInvalidated && pendingTerminationReply == nil
        if !preserveIntent { keepAwakeRequested = false }
        // Invalidate every detached inspection and restoration waiter before
        // publishing the terminal state. A snapshot captured for the just-ended
        // generation must never make the UI look active again after rollback.
        let expectedOwner = cleanupOwnership
        sessionEpoch &+= 1
        let terminationEpoch = sessionEpoch
        heartbeat = nil
        activeSessionID = nil
        sessionWasAcknowledged = false
        sessionWasPresentedActive = false
        operationPhase = .endingRestoring
        // Keep the UI in a bounded restoring state until the helper's rollback
        // becomes observable. An immediate snapshot can catch the helper's
        // durable restore-pending marker and otherwise leave a stale red alert
        // onscreen after rollback has already completed.
        isBusy = true
        startRequestID = nil
        endActivity()
        alert = nil
        announce(
            preserveIntent
                ? "Power source changed. Restoring normal sleep before pausing Keep Mac awake."
                : "Keep Mac awake ended. Restoring normal sleep."
        )
        let heartbeatRollbackWaiter = heartbeatRollbackWaiter
        let snapshotProviders = snapshotProviders
        let inspectExpiry = automatic?.record?.sessionID == sessionID ? sideEffects.inspectDetachedIdle : nil
        Task.detached {
            let next = await Self.rollbackSnapshot(
                for: expectedOwner, snapshotProviders: snapshotProviders, inspectExpiry: inspectExpiry,
                waiter: { heartbeatRollbackWaiter(expectedOwner) }
            )
            await MainActor.run {
                guard self.sessionEpoch == terminationEpoch, self.activeSessionID == nil else { return }
                // A concurrent refresh may already have accepted this owner's
                // proof. The older waiter must not reopen that resolved error.
                let verifiedByRefresh = expectedOwner?.requiresSafetyResolution == false
                    && self.cleanupOwnership == nil
                let observed = verifiedByRefresh ? self.snapshot : next
                self.snapshot = self.applySavedPreferences(from: observed)
                if !observed.source.isKnown || !observed.sleepDisabledVerified {
                    self.keepAwakeRequested = false
                }
                let detached = Self.hasNoOwnedSession(observed)
                let restored = detached && (verifiedByRefresh || self.provesCompleteRollback(observed, for: expectedOwner))
                if restored {
                    self.releaseCleanupOwnership(expectedOwner, afterSafeSnapshot: observed)
                    self.alert = nil
                    self.announce(timerSetupInterrupted
                        ? "Timer setup was interrupted. Keep Mac awake is off."
                        : "Protection off. System sleep has been restored.")
                    self.operationPhase = .idle
                } else {
                    self.keepAwakeRequested = false
                    self.alert = .rollbackVerificationFailure(reason: reason)
                    // Keep the primary action aligned with the retained cleanup
                    // owner. Publishing Start here creates a silent no-op because
                    // startSession must reject while cleanup ownership remains.
                    self.operationPhase = .recoveryRequired
                    if let expectedOwner { self.scheduleHeartbeatRollbackVerification(for: expectedOwner) }
                    self.announce(self.errorMessage ?? self.displayedStatus.accessibilityState)
                }
                self.isBusy = false
                self.resolveRestorationTerminationReply(restored, expectedID: nil)
                guard detached else { return }
                if (preserveIntent && self.keepAwakeRequested) || (restored && self.automatic?.record != nil) {
                    // The rollback waiter supplies dynamic proof only. A fresh
                    // installation check must authorize the next generation.
                    self.refresh(forceFresh: true)
                } else if observed.installationInventoryPending {
                    self.refresh()
                }
            }
        }
    }

    private func endLocalSession(
        revokeLease: Bool,
        reason: String = "local-session-ended",
        operationPhaseAfterEnd: PowerControllerOperationPhase = .idle,
        announcement: String? = nil
    ) {
        sessionEpoch &+= 1
        let cleanupOwner = cleanupOwnership
        let starting = pendingStartWork
        pendingStartWork = nil
        starting?.cancel()
        let heartbeatOwnedCleanup = heartbeat != nil
        let needsDirectCleanup = revokeLease && !heartbeatOwnedCleanup && cleanupOwner != nil
        // The coordinator uses the same owner claim inside its serial terminal
        // latch. Direct and heartbeat paths therefore compete for one exact
        // generation token rather than separately deciding to END/RESTORE.
        let heartbeatCleanup = heartbeat?.stopInBackground(reason: reason)
        heartbeat = nil
        activeSessionID = nil
        sessionWasAcknowledged = false
        sessionWasPresentedActive = false
        operationPhase = operationPhaseAfterEnd
        startRequestID = nil
        if starting != nil || heartbeatCleanup != nil || needsDirectCleanup {
            let previousCleanup = terminalCleanup
            let sideEffects = sideEffects
            terminalCleanup = Task.detached {
                await previousCleanup?.value
                await starting?.value
                _ = await heartbeatCleanup?.value
                if needsDirectCleanup, let cleanupOwner, cleanupOwner.claimTerminalEffect() {
                    // A delayed BEGIN may never have reached the helper.
                    // END addresses that UUID even on a pristine helper.
                    // A detached RESTORE could name an unrelated older UUID.
                    let resolvingStart = reason == "start-failed" || (starting != nil && reason == "pending-start-cancelled")
                    let intent: HelperGenerationTerminationIntent = reason == "user-end" || resolvingStart ? .end : .restore
                    let resolution = sideEffects.terminateLease(cleanupOwner.sessionID, intent)
                    if resolvingStart {
                        cleanupOwner.recordStartTermination(resolution)
                    } else {
                        cleanupOwner.recordAuthenticatedTerminalProof(resolution)
                    }
                }
            }
        }
        endActivity()
        if let announcement {
            announce(announcement)
        }
    }

    private func releaseCleanupOwnership(
        _ expectedOwner: RemoteAuthorityCleanupOwnership?,
        afterSafeSnapshot snapshot: PowerSnapshot
    ) {
        guard let expectedOwner else {
            // A nil expected owner must never clear an owner installed by a
            // later generation.
            return
        }
        guard cleanupOwnership === expectedOwner else { return }
        guard provesCompleteRollback(snapshot, for: expectedOwner) else { return }
        expectedOwner.markSafeIdleProven()
        cleanupOwnership = nil
    }

    private func provesCompleteRollback(
        _ snapshot: PowerSnapshot,
        for expectedOwner: RemoteAuthorityCleanupOwnership?
    ) -> Bool {
        if let expectedOwner {
            if expectedOwner.beginExcludedAuthority {
                return expectedOwner.provesFullRollback(snapshot) || (
                    Self.isVerifiedSafeIdle(snapshot) && expectedOwner.selectedBaselinesMatch(
                        ac: snapshot.acIdleSleepMinutes, battery: snapshot.batteryIdleSleepMinutes
                    )
                )
            }
            return expectedOwner.provesFullRollback(snapshot)
        }
        return Self.isVerifiedSafeIdle(snapshot)
    }

    /// A delayed BEGIN cannot create authority after its writer has closed
    /// and the detached worker has returned. A setter may already have run.
    /// Only a fresh, authenticated SNAPSHOT under the helper's authority lock
    /// plus a subsequent native read can resolve a lost END without its reply.
    nonisolated private static func checkStartRollback(
        owner: RemoteAuthorityCleanupOwnership?,
        providers: SnapshotProviderBox,
        inspect: PowerControllerSideEffects.IdleInspection?,
        waiter: @Sendable () -> PowerSnapshot
    ) -> (snapshot: PowerSnapshot, confirmedIdle: Bool, interrupted: Bool) {
        if let owner, owner.needsStartReadback, let inspect {
            // A clean native observation permits a shorter foreground wait,
            // never a successful result. Each challenge still needs a fresh
            // independent observation after the reply. Preserve the full
            // rollback window when a power change may still be in flight.
            let clean = permitsStartReadback(providers.detachedSnapshot(), owner: owner)
            let proof = readBackStart(owner: owner, providers: providers, inspect: inspect,
                                      budget: clean ? 6 : helperRollbackVerificationTimeout, attempts: 3)
            return (proof.snapshot, proof.accept(for: owner), proof.interrupted)
        }
        let received = owner?.idleEvidence
        guard received != nil || owner == nil || owner?.beginExcludedAuthority == true else {
            let observed = waiter()
            // A fast cancellation can still see the previous terminal
            // projection. It cannot release this generation. Take a new
            // independent sample without repeating the terminal exchange.
            if let owner, owner.hasAuthenticatedTerminalProof, isVerifiedSafeIdle(observed),
               let previous = observed.helperStatus?.sessionID, previous != owner.sessionID {
                return (providers.detachedSnapshot(), false, false)
            }
            return (observed, false, false)
        }
        let challenge = owner?.sessionID ?? UUID()
        guard let reply = received ?? (try? inspect?(challenge, 1)) else { return (waiter(), false, false) }
        let proof = StartReadback(snapshot: providers.detachedSnapshot(), reply: reply)
        guard reply.sessionID == challenge, proof.accept(for: owner) else { return (waiter(), false, false) }
        return (proof.snapshot, true, false)
    }

    private struct StartReadback: Sendable {
        let snapshot: PowerSnapshot
        let reply: HelperControlReply?
        var interrupted = false

        /// A read alone never releases ownership. Background refresh callers
        /// must also check the current epoch and owner before accepting it.
        func accept(for owner: RemoteAuthorityCleanupOwnership?) -> Bool {
            guard let reply, owner == nil || reply.sessionID == owner?.sessionID,
                  reply.state == .idle || reply.state == .terminal, reply.expiryMonotonic == 0,
                  reply.power != .unknown, !reply.sleepDisabled, let ac = reply.acSleepMinutes,
                  (0...1_440).contains(ac),
                  snapshot.ownedSessionID == nil, snapshot.source.isKnown,
                  snapshot.source.isAC == (reply.power == .ac),
                  snapshot.sleepDisabledVerified, !snapshot.sleepDisabled,
                  snapshot.acIdleSleepMinutes == ac,
                  snapshot.batteryIdleSleepMinutes == reply.batterySleepMinutes,
                  snapshot.helperStatus?.state == "inactive" || snapshot.helperStatus?.state == "terminal",
                  !snapshot.helperRecoveryRequired
            else { return false }
            guard let owner else { return true }
            owner.recordAuthenticatedTerminalProof(.alreadyIdle(reply))
            return owner.hasAuthenticatedTerminalProof && owner.provesFullRollback(snapshot)
        }
    }

    nonisolated private static func readBackStart(
        owner: RemoteAuthorityCleanupOwnership,
        providers: SnapshotProviderBox,
        inspect: PowerControllerSideEffects.IdleInspection,
        budget: TimeInterval,
        attempts: Int = 1
    ) -> StartReadback {
        let deadline = MonotonicClock.seconds() + budget
        var interrupted = false
        // The bridge limits one exchange to ten seconds. Retry only a lost
        // read. A definite rejection, conflict or invalid reply is final.
        let perRead = min(10, budget / Double(attempts))
        for _ in 0..<attempts {
            let remaining = deadline - MonotonicClock.seconds()
            guard remaining > 0 else { break }
            do {
                let reply = try inspect(owner.sessionID, min(remaining, perRead))
                return StartReadback(snapshot: providers.detachedSnapshot(), reply: reply)
            } catch HelperControlError.indeterminateTransport {
                interrupted = true
                continue
            } catch {
                return StartReadback(snapshot: providers.detachedSnapshot(), reply: nil)
            }
        }
        return StartReadback(snapshot: providers.detachedSnapshot(), reply: nil, interrupted: interrupted)
    }

    nonisolated private static func confirmLostStartIfPossible(
        owner: RemoteAuthorityCleanupOwnership?,
        providers: SnapshotProviderBox,
        inspect: PowerControllerSideEffects.IdleInspection?
    ) -> PowerSnapshot? {
        guard let owner, owner.needsStartReadback, let inspect else { return nil }
        let proof = readBackStart(owner: owner, providers: providers, inspect: inspect, budget: 1)
        guard proof.accept(for: owner) || owner.provesFullRollback(proof.snapshot) else { return nil }
        return proof.snapshot
    }

    /// A stalled helper may resume without replacing the old status file.
    /// Only a lost reply with consistent native evidence qualifies for this
    /// backoff. An unavailable helper can outlast the initial burst. Only
    /// while blocked, keep a low-frequency check when the panel is closed.
    private func scheduleStartVerification() {
        guard startVerificationTask == nil, canWaitForStartVerification,
              sideEffects.inspectDetachedIdle != nil, let owner = cleanupOwnership else { return }
        let epoch = sessionEpoch
        startVerificationTask = Task { [weak self, weak owner] in
            var delay = 1
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                guard let self, let owner, !Task.isCancelled, self.sessionEpoch == epoch,
                      self.cleanupOwnership === owner, self.awaitingStartVerification else { break }
                // The open panel already requests an inspection every 30 s.
                if delay < 30 || self.refreshTimer == nil {
                    await self.recheckUnconfirmedStart()?.value
                }
                delay = min(30, delay == 8 ? 15 : delay * 2)
            }
            guard let self, !Task.isCancelled, self.sessionEpoch == epoch,
                  self.cleanupOwnership === owner else { return }
            self.stopStartVerification()
            if self.operationPhase == .recoveryRequired { self.announce(self.displayedStatus.accessibilityState) }
        }
    }

    private func stopStartVerification() {
        guard let task = startVerificationTask else { return }
        task.cancel()
        if deferredQuit != nil { deferredQuit = nil }
        startVerificationTask = nil
    }

    /// A helper may come back after the foreground verification deadline.
    /// A normal refresh can finish that cancelled start without replaying
    /// BEGIN or END, asking for administrator access, or taking user action.
    @discardableResult
    private func recheckUnconfirmedStart() -> Task<Void, Never>? {
        if startVerificationTask != nil, !canWaitForStartVerification { stopStartVerification() }
        guard operationPhase == .recoveryRequired, !isBusy, !startReadbackInFlight, !refreshInFlight,
              activeSessionID == nil, let owner = cleanupOwnership, owner.needsStartReadback,
              Self.permitsStartReadback(snapshot, owner: owner),
              let inspect = sideEffects.inspectDetachedIdle else { return nil }
        startReadbackInFlight = true
        let providers = snapshotProviders
        let epoch = sessionEpoch
        let generation = refreshGeneration
        return Task.detached {
            let proof = Self.readBackStart(owner: owner, providers: providers, inspect: inspect, budget: 1)
            await MainActor.run {
                self.startReadbackInFlight = false
                guard self.sessionEpoch == epoch, self.cleanupOwnership === owner,
                      self.operationPhase == .recoveryRequired, !self.isBusy,
                      self.activeSessionID == nil, !self.terminationInvalidated else { return }
                // A newer refresh owns the current observation. If it already
                // finished while this read was blocked, give it one fresh
                // challenge instead of recording the superseded reply.
                guard self.refreshGeneration == generation else {
                    self.recheckUnconfirmedStart()
                    return
                }
                guard proof.accept(for: owner) else {
                    if self.startVerificationTask != nil {
                        let consistent = Self.permitsStartReadback(proof.snapshot, owner: owner)
                        if !proof.interrupted || !consistent {
                            self.stopStartVerification()
                            if !consistent {
                                self.snapshot = self.applySavedPreferences(from: proof.snapshot)
                                if proof.snapshot.installationInventoryPending { self.refresh() }
                            }
                            self.announce(self.displayedStatus.accessibilityState)
                        }
                    }
                    return
                }
                self.snapshot = self.applySavedPreferences(from: proof.snapshot)
                self.reconcileRollbackVerificationFailure(after: self.snapshot)
                if self.snapshot.installationInventoryPending, !self.nextTerminationIsAuthorized,
                   !self.terminationInvalidated { self.refresh() }
            }
        }
    }

    nonisolated private static func rollbackSnapshot(
        for expectedOwner: RemoteAuthorityCleanupOwnership?,
        snapshotProviders: SnapshotProviderBox,
        inspectExpiry: PowerControllerSideEffects.IdleInspection? = nil,
        waiter: @Sendable () -> PowerSnapshot
    ) async -> PowerSnapshot {
        // Check the native readings independently after the reply. There is
        // no need to wait for a matching diagnostic projection as well.
        if expectedOwner?.hasAuthenticatedTerminalProof == true {
            let next = snapshotProviders.detachedSnapshot()
            if hasNoOwnedSession(next) { return next }
        }
        if let inspectExpiry, let owner = expectedOwner {
            let initial = snapshotProviders.detachedSnapshot()
            if owner.provesFullRollback(initial) { return initial }
            if let verified = verifyDelayedRollback(for: owner, snapshot: initial,
                                                    providers: snapshotProviders, inspect: inspectExpiry) {
                return verified
            }
        }
        return waiter()
    }

    /// The UI can be suspended longer than both the lease and the public
    /// freshness window. Require an authenticated, matching terminal reply
    /// and another native reading. A stale projection by itself is never proof.
    nonisolated private static func verifyDelayedRollback(
        for owner: RemoteAuthorityCleanupOwnership, snapshot: PowerSnapshot,
        providers: SnapshotProviderBox, inspect: PowerControllerSideEffects.IdleInspection
    ) -> PowerSnapshot? {
        guard !owner.hasAuthenticatedTerminalProof, snapshot.ownedSessionID == nil,
              snapshot.source.isKnown, snapshot.sleepDisabledVerified, !snapshot.sleepDisabled,
              !snapshot.helperRecoveryRequired, let status = snapshot.helperStatus,
              status.state == "terminal", status.sessionID == owner.sessionID,
              AutomaticResumeDecision.permitsTerminal(status.reason),
              let boot = status.bootID, boot == BootIdentity.current(),
              let stamp = status.updatedMonotonic, stamp.isFinite, stamp >= 0, stamp <= MonotonicClock.seconds(),
              !status.isFresh(at: snapshot.checkedAt),
              owner.selectedBaselinesMatch(ac: snapshot.acIdleSleepMinutes, battery: snapshot.batteryIdleSleepMinutes),
              let reply = try? inspect(owner.sessionID, 2), reply.state == .terminal, reply.reason == status.reason
        else { return nil }
        owner.recordAuthenticatedTerminalProof(.alreadyTerminal(reply))
        guard owner.hasAuthenticatedTerminalProof else { return nil }
        let next = providers.detachedSnapshot()
        return owner.provesFullRollback(next) ? next : nil
    }

    private func scheduleHeartbeatRollbackVerification(for owner: RemoteAuthorityCleanupOwnership) {
        guard heartbeatRollbackVerificationTask == nil, cleanupOwnership === owner else { return }
        let epoch = sessionEpoch
        let clock = sessionClock
        let deadline = clock.now().advanced(by: Self.heartbeatRollbackWatchDuration)
        let providers = snapshotProviders
        heartbeatRollbackVerificationTask = Task { [weak self, weak owner] in
            while !Task.isCancelled {
                let nextCheck = min(clock.now().advanced(by: Self.heartbeatRollbackProbeInterval), deadline)
                do { try await clock.sleepUntil(nextCheck) } catch { break }
                guard !Task.isCancelled, let self, let owner, self.sessionEpoch == epoch,
                      self.cleanupOwnership === owner, self.operationPhase == .recoveryRequired else { return }

                let generation = self.refreshGeneration
                let previousObservation = self.snapshot.checkedAt
                let inspect = self.automatic?.record?.sessionID == owner.sessionID ? self.sideEffects.inspectDetachedIdle : nil
                let next = await Task.detached {
                    let snapshot = providers.detachedSnapshot()
                    guard let inspect else { return snapshot }
                    return Self.verifyDelayedRollback(for: owner, snapshot: snapshot,
                                                      providers: providers, inspect: inspect) ?? snapshot
                }.value
                guard !Task.isCancelled, self.sessionEpoch == epoch, self.cleanupOwnership === owner else { return }
                if self.refreshGeneration == generation, self.snapshot.checkedAt == previousObservation,
                   owner.provesFullRollback(next) {
                    self.snapshot = self.applySavedPreferences(from: next)
                    self.reconcileRollbackVerificationFailure(after: self.snapshot)
                    if self.cleanupOwnership == nil {
                        if self.automatic?.record != nil { self.refresh(forceFresh: true) }
                        else if next.installationInventoryPending || self.refreshInFlight { self.refresh() }
                        return
                    }
                }
                if clock.now() >= deadline { break }
            }
            guard !Task.isCancelled, let self, self.sessionEpoch == epoch else { return }
            self.stopHeartbeatRollbackVerification()
            self.announce(self.errorMessage ?? "Restore required before continuing.")
        }
    }

    private func stopHeartbeatRollbackVerification() {
        guard let task = heartbeatRollbackVerificationTask else { return }
        task.cancel()
        heartbeatRollbackVerificationTask = nil
    }

    // All authoritative refresh callers (bootstrap, the 30-second timer,
    // power-source notifications, and manual Refresh) converge through this
    // one reconciliation point. It deliberately clears no generic operation
    // error and refuses to act while any newer local session exists.
    private func reconcileRollbackVerificationFailure(after snapshot: PowerSnapshot) {
        let owner = cleanupOwnership
        guard activeSessionID == nil,
              provesCompleteRollback(snapshot, for: owner)
        else { return }

        let shouldQuit = quitAfterVerification && operationPhase == .recoveryRequired
        if let owner {
            owner.markSafeIdleProven()
            cleanupOwnership = nil
        }
        restoreRequiresHelperRepair = false

        switch alert {
        case .rollbackVerificationFailure, .installedHelperRestoreFailure:
            alert = nil
            announce("System sleep restored. Protection off.")
        default:
            break
        }
        if operationPhase == .recoveryRequired {
            operationPhase = .idle
        }
        if shouldQuit, cleanupOwnership == nil, !isBusy {
            terminateAfterVerifiedRestoration()
        }
    }

    private func beginActivity() {
        endActivity()
        activityToken = sideEffects.beginActivity()
    }

    private func endActivity() {
        if let activityToken {
            sideEffects.endActivity(activityToken)
            self.activityToken = nil
        }
    }

    func powerEnvironmentChanged() {
        if !expireAutoStopIfNeeded() { heartbeat?.requestObservation() }
        refresh()
    }

    private func installPowerSourceObserver() {
        let context = Unmanaged.passUnretained(self).toOpaque()
        guard let unmanagedSource = IOPSNotificationCreateRunLoopSource({ context in
            guard let context else { return }
            let controller = Unmanaged<PowerController>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated {
                controller.powerEnvironmentChanged()
            }
        }, context) else { return }
        let source = unmanagedSource.takeRetainedValue()
        powerSourceRunLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)
    }

    private func beginAdministratorConvergence(
        reason: String,
        phase: PowerControllerOperationPhase
    ) -> Int {
        // The stale active snapshot deliberately remains visible underneath
        // the operation phase. Publish the non-success phase synchronously,
        // before any revocation or detached administrator work can begin.
        operationPhase = phase
        isBusy = true
        alert = nil
        endLocalSession(
            revokeLease: true,
            reason: reason,
            operationPhaseAfterEnd: phase
        )
        snapshotProviders.invalidateInventory()
        return sessionEpoch
    }

    private func finishAdministratorFailure(
        _ error: Error,
        fallback: String,
        next: PowerSnapshot,
        operationEpoch: Int,
        expectedPhase: PowerControllerOperationPhase
    ) {
        guard sessionEpoch == operationEpoch,
              activeSessionID == nil,
              operationPhase == expectedPhase
        else { return }
        keepAwakeRequested = false
        startAfterHelperPreparation = false

        // The injected/production waiter is bounded and reads with no owned
        // session identity. A contract violation becomes an actionable warning
        // state rather than stale green or permanent progress.
        snapshot = next
        alert = .operationFailure(message: errorMessage(for: error, fallback: fallback))
        announce(errorMessage ?? fallback)
        guard Self.hasNoOwnedSession(next) else {
            operationPhase = .recoveryRequired
            isBusy = false
            return
        }
        if Self.isVerifiedSafeIdle(next) {
            releaseCleanupOwnership(cleanupOwnership, afterSafeSnapshot: next)
        }
        operationPhase = cleanupOwnership?.requiresSafetyResolution == true
            ? .recoveryRequired
            : .idle
        isBusy = false
        if next.installationInventoryPending { refresh(forceFresh: true) }
    }

    private func errorMessage(for error: Error, fallback: String) -> String {
        let description = (error as NSError).localizedDescription
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return description.isEmpty ? fallback : description
    }

    nonisolated private static func requireAdministratorSafeIdle(
        _ result: AdministratorOperationResult,
        fallback: String
    ) throws {
        guard result.provesSafeIdle else {
            let message: String
            switch result {
            case let .recoveryRequired(receipt):
                message = "Recovery is required (\(receipt.reason)). No new session was enabled."
            case let .failed(receipt):
                message = "The administrator transaction failed (\(receipt.reason)). Verify LidSwitch status before retrying."
            case let .installedButStopped(receipt):
                message = "The helper is stopped (\(receipt.reason)). Safe idle was not proved to this caller; keep LidSwitch open and repair the installation before starting or quitting."
            case let .notStarted(_, reason):
                if reason == "administrator-operation-already-running" {
                    message = "Another LidSwitch administrator operation is already running. This request made no changes; wait for the active operation to finish, then refresh."
                } else if reason == "administrator-launch-failed"
                            || reason == "administrator-launch-rejected"
                            || reason == "administrator-command-exceeds-safe-argument-budget" {
                    message = "LidSwitch could not open the administrator authorization prompt, so the transaction did not start. Nothing was enabled."
                } else {
                    message = "Administrator authorization did not start the transaction. Nothing was enabled."
                }
            case .completionIndeterminate:
                message = "The administrator wait ended before a terminal receipt was available. The root transaction may still finish; refresh status before retrying."
            case .safeIdle:
                message = fallback
            }
            throw NSError(
                domain: "LidSwitch.AdministratorTransaction",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: message]
            )
        }
    }

    nonisolated private static func requireInstalledHelperSafeIdle(
        _ reply: HelperControlReply,
        fallback: String
    ) throws {
        guard (reply.state == .idle || reply.state == .terminal),
              reply.power != .unknown,
              !reply.sleepDisabled,
              reply.acSleepMinutes != nil
        else {
            throw NSError(
                domain: "LidSwitch.Recovery",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: fallback]
            )
        }
    }

    private func announce(_ message: String) {
        announcementHandler(message)
    }

    nonisolated private static func isVerifiedSafeIdle(_ candidate: PowerSnapshot) -> Bool {
        guard candidate.ownedSessionID == nil,
              candidate.source.isKnown,
              candidate.sleepDisabledVerified,
              !candidate.sleepDisabled,
              candidate.acIdleSleepMinutes != nil,
              let status = candidate.helperStatus,
              status.isFresh(at: candidate.checkedAt),
              status.state == "inactive" || status.state == "terminal",
              !candidate.helperRecoveryRequired
        else { return false }
        return true
    }

    #if DEBUG
    nonisolated static func installedHelperSafeIdleForTesting(_ reply: HelperControlReply) -> Bool {
        (try? requireInstalledHelperSafeIdle(reply, fallback: "fixture")) != nil
    }
    #endif

    nonisolated private static func hasNoOwnedSession(_ candidate: PowerSnapshot) -> Bool {
        candidate.ownedSessionID == nil
    }

    nonisolated private static func waitForRollback(owner: RemoteAuthorityCleanupOwnership?) -> PowerSnapshot {
        waitForSnapshot(timeout: helperRollbackVerificationTimeout, ownedSessionID: nil) { snapshot in
            owner?.provesFullRollback(snapshot) ?? isVerifiedSafeIdle(snapshot)
        }
    }

    nonisolated private static func waitForSnapshot(
        timeout: TimeInterval,
        ownedSessionID: UUID?,
        condition: (PowerSnapshot) -> Bool
    ) -> PowerSnapshot {
        let deadline = MonotonicClock.seconds() + timeout
        // Rollback/termination proof is intentionally dynamic-only. Static
        // codesign, helper comparison, and launchd inventory cannot improve
        // proof that the live sleep override is off, and must never delay it.
        var latest = PowerInspector.rollbackDynamicSnapshot(ownedSessionID: ownedSessionID)
        while !condition(latest), MonotonicClock.seconds() < deadline {
            Thread.sleep(forTimeInterval: 0.25)
            latest = PowerInspector.rollbackDynamicSnapshot(ownedSessionID: ownedSessionID)
        }
        return latest
    }
}
