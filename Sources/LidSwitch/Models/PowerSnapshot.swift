import Foundation
import LidSwitchCore

enum PowerSource: Equatable, Sendable {
    case ac
    case battery(percent: Int?)
    case unknown(String)

    var title: String {
        switch self {
        case .ac:
            return "Plugged in"
        case let .battery(percent):
            return percent.map { "Battery · \($0)%" } ?? "Battery"
        case .unknown:
            return "Power source unavailable"
        }
    }

    var isAC: Bool {
        if case .ac = self { return true }
        return false
    }

    /// A selected known source can authorize a session. Either known source
    /// can prove restoration after that session ends.
    var isKnown: Bool {
        if case .unknown = self { return false }
        return true
    }
}

enum HelperPreparationCTA: Equatable, Sendable {
    case prepare
    case repair

    var title: String {
        switch self {
        case .prepare: "Install Helper"
        case .repair: "Repair Helper"
        }
    }

    var accessibilityHint: String {
        switch self {
        case .prepare:
            "Removes old startup behavior and installs the crash-safe on-demand helper. Protection stays off."
        case .repair:
            "Repairs the unavailable installed helper with one administrator-approved repair transaction. Protection stays off."
        }
    }
}

/// Non-authoritative user-local persistence truth. The presentation fields
/// retain compatibility values, while this evidence prevents an unsafe or
/// interrupted read from being mistaken for a deliberate disabled/absent one.
enum UserStatePersistenceTruth: Equatable, Sendable {
    case valid
    case missing
    case invalid
    case retainedResidue
    case unsafe
    case io
    case indeterminate
}

struct HelperStatusRecord: Equatable, Sendable {
    static let maximumFreshnessAge: TimeInterval = 12

    let state: String
    let reason: String
    let sessionID: UUID?
    let updatedAt: Date
    let bootID: String?
    let updatedMonotonic: TimeInterval?

    init(state: String, reason: String, sessionID: UUID?, updatedAt: Date,
         bootID: String? = nil, updatedMonotonic: TimeInterval? = nil) {
        self.state = state
        self.reason = reason
        self.sessionID = sessionID
        self.updatedAt = updatedAt
        self.bootID = bootID
        self.updatedMonotonic = updatedMonotonic
    }

    static func parse(_ raw: String) -> HelperStatusRecord? {
        var values: [String: String] = [:]
        for line in raw.split(separator: "\n") {
            let parts = line.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { return nil }
            let key = String(parts[0])
            guard values[key] == nil else { return nil }
            values[key] = String(parts[1])
        }
        guard let state = values["state"],
              let reason = values["reason"],
              let sessionRaw = values["session"],
              let updatedRaw = values["updated"],
              let updatedSeconds = TimeInterval(updatedRaw), updatedSeconds.isFinite
        else {
            return nil
        }
        let monotonic = values["updated_monotonic"].flatMap { TimeInterval($0) }
        if values["boot_id"] != nil || values["updated_monotonic"] != nil {
            guard let boot = values["boot_id"], !boot.isEmpty,
                  let monotonic, monotonic.isFinite, monotonic >= 0 else { return nil }
        }
        let sessionID: UUID?
        if sessionRaw == "none" {
            sessionID = nil
        } else if let parsed = UUID(uuidString: sessionRaw) {
            sessionID = parsed
        } else {
            return nil
        }
        return HelperStatusRecord(
            state: state,
            reason: reason,
            sessionID: sessionID,
            updatedAt: Date(timeIntervalSince1970: updatedSeconds),
            bootID: values["boot_id"],
            updatedMonotonic: monotonic
        )
    }

    func isFresh(at date: Date) -> Bool {
        // A recently written projection from a different boot cannot prove
        // the current session. Only legacy records lack both clock fields.
        if bootID != nil || updatedMonotonic != nil {
            guard let bootID, bootID == BootIdentity.current(), let updatedMonotonic,
                  updatedMonotonic.isFinite, updatedMonotonic >= 0 else { return false }
            let age = MonotonicClock.seconds() - updatedMonotonic
            return age >= 0 && age <= Self.maximumFreshnessAge
        }
        let age = date.timeIntervalSince(updatedAt)
        return age >= -2 && age <= Self.maximumFreshnessAge
    }
}

struct PowerSnapshot: Equatable, Sendable {
    let source: PowerSource
    let sleepDisabled: Bool
    let sleepDisabledVerified: Bool
    let acIdleSleepMinutes: Int?
    let batteryIdleSleepMinutes: Int?
    let preferences: PowerPreferences
    let desiredStateTruth: UserStatePersistenceTruth
    let helperArtifactsPresent: Bool
    let helperLoaded: Bool
    let helperNeedsUpdate: Bool
    let legacyLoginItemPresent: Bool
    let legacyLoginItemLoaded: Bool
    let activationLease: ActivationLease?
    let activationLeaseTruth: UserStatePersistenceTruth
    /// Descriptor-bound audit evidence of one reconciled installed legacy
    /// lease. It is intentionally separate from active lease truth.
    let activationLeaseRecoveredLegacyEvidence: Bool
    /// Exact canonical legacy plaintext was parsed but is expired or otherwise
    /// inactive. It routes to safe preparation, never session authority.
    let staleCanonicalLegacyLeasePresent: Bool
    let ownedSessionID: UUID?
    /// Source selection at BEGIN. Edits to the next session cannot narrow
    /// the readings needed to verify this one.
    let ownedPowerPolicy: SessionPowerPolicy?
    let helperStatus: HelperStatusRecord?
    let systemBuild: String?
    let systemBuildQualified: Bool
    let bundleIntegrityValid: Bool
    let bundleVersionValid: Bool
    let checkedAt: Date
    let installationInventoryState: PowerInspector.InstallationInventoryState
    let helperLaunchdState: PowerInspector.LaunchdPresence
    let legacyLaunchdState: PowerInspector.LaunchdPresence

    init(
        source: PowerSource,
        sleepDisabled: Bool,
        sleepDisabledVerified: Bool,
        acIdleSleepMinutes: Int?,
        batteryIdleSleepMinutes: Int? = nil,
        preferences: PowerPreferences,
        desiredStateTruth: UserStatePersistenceTruth = .valid,
        helperArtifactsPresent: Bool,
        helperLoaded: Bool,
        helperNeedsUpdate: Bool,
        legacyLoginItemPresent: Bool,
        legacyLoginItemLoaded: Bool,
        activationLease: ActivationLease?,
        activationLeaseTruth: UserStatePersistenceTruth? = nil,
        activationLeaseRecoveredLegacyEvidence: Bool = false,
        staleCanonicalLegacyLeasePresent: Bool = false,
        ownedSessionID: UUID?,
        helperStatus: HelperStatusRecord?,
        systemBuild: String?,
        systemBuildQualified: Bool,
        bundleIntegrityValid: Bool,
        bundleVersionValid: Bool,
        checkedAt: Date,
        installationInventoryState: PowerInspector.InstallationInventoryState? = nil,
        helperLaunchdState: PowerInspector.LaunchdPresence? = nil,
        legacyLaunchdState: PowerInspector.LaunchdPresence? = nil,
        ownedPowerPolicy: SessionPowerPolicy? = nil
    ) {
        self.source = source
        self.sleepDisabled = sleepDisabled
        self.sleepDisabledVerified = sleepDisabledVerified
        self.acIdleSleepMinutes = acIdleSleepMinutes
        self.batteryIdleSleepMinutes = batteryIdleSleepMinutes
        self.preferences = preferences
        self.desiredStateTruth = desiredStateTruth
        self.helperArtifactsPresent = helperArtifactsPresent
        self.helperLoaded = helperLoaded
        self.helperNeedsUpdate = helperNeedsUpdate
        self.legacyLoginItemPresent = legacyLoginItemPresent
        self.legacyLoginItemLoaded = legacyLoginItemLoaded
        self.activationLease = activationLease
        self.activationLeaseTruth = activationLeaseTruth ?? (activationLease == nil ? .missing : .valid)
        self.activationLeaseRecoveredLegacyEvidence = activationLeaseRecoveredLegacyEvidence
        self.staleCanonicalLegacyLeasePresent = staleCanonicalLegacyLeasePresent
        self.ownedSessionID = ownedSessionID
        self.ownedPowerPolicy = ownedSessionID == nil ? nil : (ownedPowerPolicy ?? preferences.sessionPowerPolicy)
        self.helperStatus = helperStatus
        self.systemBuild = systemBuild
        self.systemBuildQualified = systemBuildQualified
        self.bundleIntegrityValid = bundleIntegrityValid
        self.bundleVersionValid = bundleVersionValid
        self.checkedAt = checkedAt
        self.installationInventoryState = installationInventoryState
            ?? (helperLoaded && !helperNeedsUpdate ? .valid : .invalid("Fixture installation is not ready."))
        self.helperLaunchdState = helperLaunchdState ?? (helperLoaded ? .present : .absent)
        self.legacyLaunchdState = legacyLaunchdState ?? (legacyLoginItemLoaded ? .present : .absent)
    }

    static let empty = PowerSnapshot(
        source: .unknown(""),
        sleepDisabled: false,
        sleepDisabledVerified: false,
        acIdleSleepMinutes: nil,
        preferences: .disabled,
        desiredStateTruth: .missing,
        helperArtifactsPresent: false,
        helperLoaded: false,
        helperNeedsUpdate: false,
        legacyLoginItemPresent: false,
        legacyLoginItemLoaded: false,
        activationLease: nil,
        activationLeaseTruth: .missing,
        activationLeaseRecoveredLegacyEvidence: false,
        staleCanonicalLegacyLeasePresent: false,
        ownedSessionID: nil,
        helperStatus: nil,
        systemBuild: nil,
        systemBuildQualified: false,
        bundleIntegrityValid: false,
        bundleVersionValid: false,
        checkedAt: .distantPast,
        installationInventoryState: .pending,
        helperLaunchdState: .indeterminate,
        legacyLaunchdState: .indeterminate
    )

    func withPreferences(_ preferences: PowerPreferences, ownedPowerPolicy: SessionPowerPolicy? = nil) -> PowerSnapshot {
        PowerSnapshot(
            source: source,
            sleepDisabled: sleepDisabled,
            sleepDisabledVerified: sleepDisabledVerified,
            acIdleSleepMinutes: acIdleSleepMinutes,
            batteryIdleSleepMinutes: batteryIdleSleepMinutes,
            preferences: preferences,
            desiredStateTruth: desiredStateTruth,
            helperArtifactsPresent: helperArtifactsPresent,
            helperLoaded: helperLoaded,
            helperNeedsUpdate: helperNeedsUpdate,
            legacyLoginItemPresent: legacyLoginItemPresent,
            legacyLoginItemLoaded: legacyLoginItemLoaded,
            activationLease: activationLease,
            activationLeaseTruth: activationLeaseTruth,
            activationLeaseRecoveredLegacyEvidence: activationLeaseRecoveredLegacyEvidence,
            staleCanonicalLegacyLeasePresent: staleCanonicalLegacyLeasePresent,
            ownedSessionID: ownedSessionID,
            helperStatus: helperStatus,
            systemBuild: systemBuild,
            systemBuildQualified: systemBuildQualified,
            bundleIntegrityValid: bundleIntegrityValid,
            bundleVersionValid: bundleVersionValid,
            checkedAt: checkedAt,
            installationInventoryState: installationInventoryState,
            helperLaunchdState: helperLaunchdState,
            legacyLaunchdState: legacyLaunchdState,
            ownedPowerPolicy: ownedPowerPolicy ?? self.ownedPowerPolicy
        )
    }

    func withIndeterminateInstallationInventory(reason: String) -> PowerSnapshot {
        PowerSnapshot(
            source: source,
            sleepDisabled: sleepDisabled,
            sleepDisabledVerified: sleepDisabledVerified,
            acIdleSleepMinutes: acIdleSleepMinutes,
            batteryIdleSleepMinutes: batteryIdleSleepMinutes,
            preferences: preferences,
            desiredStateTruth: desiredStateTruth,
            helperArtifactsPresent: helperArtifactsPresent,
            helperLoaded: false,
            helperNeedsUpdate: helperArtifactsPresent,
            legacyLoginItemPresent: legacyLoginItemPresent,
            legacyLoginItemLoaded: false,
            activationLease: activationLease,
            activationLeaseTruth: activationLeaseTruth,
            activationLeaseRecoveredLegacyEvidence: activationLeaseRecoveredLegacyEvidence,
            staleCanonicalLegacyLeasePresent: staleCanonicalLegacyLeasePresent,
            ownedSessionID: ownedSessionID,
            helperStatus: helperStatus,
            systemBuild: systemBuild,
            systemBuildQualified: systemBuildQualified,
            bundleIntegrityValid: false,
            bundleVersionValid: false,
            checkedAt: checkedAt,
            installationInventoryState: .indeterminate(reason),
            helperLaunchdState: .indeterminate,
            legacyLaunchdState: .indeterminate,
            ownedPowerPolicy: ownedPowerPolicy
        )
    }

    var helperReady: Bool {
        installationInventoryState.isValid
            && helperArtifactsPresent
            && helperLaunchdState == .present
            && !helperNeedsUpdate
    }

    /// No installed/helper-launchd residue is a clean first install. Any
    /// existing, unloaded, invalid, or outdated helper shape is an explicit
    /// repair boundary; it must never be reached through routine Restore.
    var helperPreparationCTA: HelperPreparationCTA {
        if helperArtifactsPresent || helperLoaded || helperNeedsUpdate || helperLaunchdState == .present {
            return .repair
        }
        return .prepare
    }

    var legacyResiduePresent: Bool {
        legacyLoginItemPresent
            || legacyLoginItemLoaded
            || preferences.keepAwakeEnabled
            || preferences.legacyBatteryResidueDetected
            || desiredStateTruth != .valid
            || activationLeaseTruth == .valid
            || staleCanonicalLegacyLeasePresent
    }

    /// A contradictory timer with a live generation withholds the Awake
    /// claim. It does not authorize a second writer to restore the override.
    var hasCurrentSessionClaim: Bool {
        guard let ownedSessionID, let policy = ownedPowerPolicy, source.isKnown else { return false }
        return (source.isAC ? policy.pluggedIn : policy.onBattery)
            && sleepDisabledVerified
            && sleepDisabled
            && helperStatus?.state == "active"
            && helperStatus?.sessionID == ownedSessionID
            && helperStatus?.isFresh(at: checkedAt) == true
    }

    private var selectedTimersAreZero: Bool? {
        ownedPowerPolicy?.selectedTimersAreZero(ac: acIdleSleepMinutes, battery: batteryIdleSleepMinutes)
    }

    var sessionActive: Bool {
        hasCurrentSessionClaim && selectedTimersAreZero == true && !hasCriticalSafetyIssue
    }

    var timerCheckPending: Bool {
        hasCurrentSessionClaim && selectedTimersAreZero != true && !hasCriticalSafetyIssue
    }

    var preservedTimerDetail: String? {
        guard ownedSessionID == nil, source.isKnown, sleepDisabledVerified, !sleepDisabled,
              let status = helperStatus, status.sessionID != nil, status.state == "terminal",
              status.bootID != nil, status.isFresh(at: checkedAt),
              let kept = PreservedSleepTimers(rawValue: status.reason),
              !kept.pluggedIn || (1...1_440).contains(acIdleSleepMinutes ?? 0),
              !kept.onBattery || (1...1_440).contains(batteryIdleSleepMinutes ?? 0)
        else { return nil }
        switch kept {
        case .ac: return "Kept your plugged-in timer."
        case .battery: return "Kept your battery timer."
        case .both: return "Kept both sleep timers."
        }
    }

    var sessionPending: Bool {
        ownedSessionID != nil && !sessionActive
    }

    var helperRecoveryRequired: Bool {
        helperStatus?.state == "recovery-required"
    }

    var sleepRecoveryIssue: SleepRecoveryIssue? {
        guard helperRecoveryRequired, let reason = helperStatus?.reason else { return nil }
        return SleepRecoveryIssue(rawValue: reason)
    }

    /// A terminal projection is informational only after the app has lost its
    /// in-memory generation. The helper keeps one latest projection, so its
    /// current-boot identity—not short liveness—is the boundary that prevents
    /// a pre-reboot generation from resurfacing after a later launch.
    var previousPeerProcessEndedSafely: Bool {
        Self.isCurrentBootPeerProcessSafeIdle(
            helperStatus: helperStatus,
            ownedSessionID: ownedSessionID,
            sleepDisabledVerified: sleepDisabledVerified,
            sleepDisabled: sleepDisabled,
            acIdleSleepMinutes: acIdleSleepMinutes,
            helperRecoveryRequired: helperRecoveryRequired,
            currentBootID: BootIdentity.current(),
            currentMonotonic: MonotonicClock.seconds()
        )
    }

    static func isCurrentBootPeerProcessSafeIdle(
        helperStatus: HelperStatusRecord?,
        ownedSessionID: UUID?,
        sleepDisabledVerified: Bool,
        sleepDisabled: Bool,
        acIdleSleepMinutes: Int?,
        helperRecoveryRequired: Bool,
        currentBootID: String?,
        currentMonotonic: TimeInterval
    ) -> Bool {
        guard ownedSessionID == nil,
              let helperStatus,
              helperStatus.state == "terminal",
              helperStatus.reason == "peer-process-invalid",
              helperStatus.sessionID != nil,
              let currentBootID,
              helperStatus.bootID == currentBootID,
              currentMonotonic.isFinite,
              currentMonotonic >= 0,
              sleepDisabledVerified,
              !sleepDisabled,
              acIdleSleepMinutes != nil,
              !helperRecoveryRequired
        else { return false }
        if let updatedMonotonic = helperStatus.updatedMonotonic {
            guard updatedMonotonic.isFinite,
                  updatedMonotonic >= 0,
                  updatedMonotonic <= currentMonotonic
            else { return false }
        }
        return true
    }

    var orphanedLeasePresent: Bool {
        // Legacy file leases are diagnostic residue only. They never authorize
        // helper activity after the raw-XPC migration.
        activationLease != nil
    }

    var restoreRequired: Bool {
        helperRecoveryRequired
            || (sleepDisabledVerified && sleepDisabled && !hasCurrentSessionClaim)
    }

    var hasCriticalSafetyIssue: Bool {
        restoreRequired
            || !sleepDisabledVerified
            || (!installationInventoryState.isPending && !bundleVersionValid)
            || (!installationInventoryState.isPending && !bundleIntegrityValid)
            || !systemBuildQualified
            || installationInventoryIndeterminate
            || desiredStateTruth == .unsafe
            || desiredStateTruth == .io
            || desiredStateTruth == .indeterminate
            || desiredStateTruth == .retainedResidue
            || activationLeaseTruth == .unsafe
            || activationLeaseTruth == .io
            || activationLeaseTruth == .indeterminate
            || activationLeaseTruth == .retainedResidue
            || (!installationInventoryState.isPending && helperNeedsUpdate)
            || legacyResiduePresent
    }

    var canPrepareHelper: Bool {
        !installationInventoryState.isPending
            && systemBuildQualified
            && bundleIntegrityValid
            && bundleVersionValid
    }

    var canStartSession: Bool {
        preferences.allows(source)
            && canStartSessionOnKnownSource
    }

    /// The same safe preflight also permits a live request to wait on an
    /// excluded source without creating a helper generation.
    var canStartSessionOnKnownSource: Bool {
        ownedSessionID == nil
            && source.isKnown
            && helperReady
            && !legacyResiduePresent
            && systemBuildQualified
            && bundleIntegrityValid
            && bundleVersionValid
            && sleepDisabledVerified
            && !sleepDisabled
            && !helperRecoveryRequired
            && installationInventoryState.isValid
            && Self.userStateAllowsSessionStart(
                desiredStateTruth: desiredStateTruth,
                activationLeaseTruth: activationLeaseTruth,
                activationLeasePresent: activationLease != nil
            )
    }

    static func userStateAllowsSessionStart(
        desiredStateTruth: UserStatePersistenceTruth,
        activationLeaseTruth: UserStatePersistenceTruth,
        activationLeasePresent: Bool
    ) -> Bool {
        guard desiredStateTruth == .valid, !activationLeasePresent else { return false }
        // Only canonical absence is active-lease absence. Generic retained
        // evidence always blocks; the separately recorded archive audit fact
        // never enters this authority decision.
        return activationLeaseTruth == .missing
    }

    var installationInventoryPending: Bool {
        installationInventoryState.isPending
    }

    var installationInventoryIndeterminate: Bool {
        guard !installationInventoryPending else { return false }
        if case .indeterminate = installationInventoryState { return true }
        return helperLaunchdState == .indeterminate || legacyLaunchdState == .indeterminate
    }

    var statusTitle: String {
        if staleCanonicalLegacyLeasePresent {
            return "Legacy lease needs reconciliation"
        }
        if desiredStateTruth != .valid || activationLeaseTruth == .unsafe || activationLeaseTruth == .invalid || activationLeaseTruth == .io || activationLeaseTruth == .indeterminate {
            return "User-state verification required"
        }
        if activationLeaseRecoveredLegacyEvidence {
            return "Legacy lease archived"
        }
        if helperRecoveryRequired {
            return "Recovery required"
        }
        if restoreRequired {
            return "Restore required"
        }
        if previousPeerProcessEndedSafely {
            return "Off"
        }
        if !sleepDisabledVerified {
            return "Sleep status unavailable"
        }
        if sessionActive {
            return "Awake"
        }
        if timerCheckPending {
            return selectedTimersAreZero == false ? "Timer changed" : "Checking timers…"
        }
        if installationInventoryPending {
            return "Checking installation"
        }
        if installationInventoryIndeterminate {
            return "Installation status unavailable"
        }
        if !bundleVersionValid || !bundleIntegrityValid {
            return "Build verification failed"
        }
        if !systemBuildQualified {
            return "Compatibility not confirmed"
        }
        if helperNeedsUpdate {
            return "Helper update required"
        }
        if legacyResiduePresent {
            return "Old startup files found"
        }
        if sessionPending {
            return "Verifying…"
        }
        if helperReady {
            switch source {
            case .ac:
                return "Off"
            case .battery:
                return "Off"
            case .unknown:
                return "Power source unavailable"
            }
        }
        return "Protection off"
    }

    var statusDetail: String {
        if staleCanonicalLegacyLeasePresent {
            return "A prior activation record needs cleanup. Install Helper archives it before a new session can start."
        }
        if desiredStateTruth != .valid || activationLeaseTruth == .unsafe || activationLeaseTruth == .invalid || activationLeaseTruth == .io || activationLeaseTruth == .indeterminate || activationLeaseTruth == .valid {
            return "LidSwitch could not establish the exact user-state record. Protection remains off; refresh after resolving the local record."
        }
        if activationLeaseRecoveredLegacyEvidence {
            return "An installed legacy activation lease was archived after its canonical name was verified absent. The archive is diagnostic evidence only."
        }
        if helperRecoveryRequired {
            return HelperRestoreGuidance.recoveryDetail(self)
                ?? "The helper could not verify a complete rollback. Use Restore Sleep before starting another session or quitting."
        }
        if restoreRequired {
            return "LidSwitch is inactive, but macOS still reports an active system sleep override. Restore it before doing anything else."
        }
        if previousPeerProcessEndedSafely {
            return "LidSwitch stopped running, and the helper restored system sleep. Protection remains off until you explicitly start a new session."
        }
        if !sleepDisabledVerified {
            return "LidSwitch could not verify the live macOS sleep override. Starting a session is blocked."
        }
        if sessionActive {
            return "Your Mac stays awake with the lid closed. Turning off restores normal sleep."
        }
        if timerCheckPending {
            let issue = selectedTimersAreZero == false ? "A sleep timer changed." : "A sleep timer is unavailable."
            return "\(issue) Keep the lid open. Turn off to end the session."
        }
        if installationInventoryPending {
            return "Checking the installed helper and app bundle. Protection stays off until this exact check finishes."
        }
        if installationInventoryIndeterminate {
            if case let .indeterminate(reason) = installationInventoryState {
                return "\(reason) Protection remains off; refresh to try the bounded check again."
            }
            return "LidSwitch could not determine the launchd installation state. Protection remains off; refresh to try the bounded check again."
        }
        if !bundleVersionValid || !bundleIntegrityValid {
            return "This copy of LidSwitch cannot safely control power settings. Protection remains off."
        }
        if !systemBuildQualified {
            let build = systemBuild.map { "macOS build \($0)" } ?? "your macOS build"
            return "LidSwitch couldn’t verify \(build). Check for a LidSwitch update. Protection is off."
        }
        if helperNeedsUpdate {
            return "Turn on to update the helper. macOS requires administrator approval."
        }
        if legacyResiduePresent {
            return "Disabled legacy components remain on this Mac. Replace them before starting a new session."
        }
        if sessionPending {
            return "Waiting for the helper to verify the live system override."
        }
        if helperReady {
            if let preservedTimerDetail { return preservedTimerDetail }
            if source.isAC {
                return "Turn on Keep Mac awake to prevent sleep when the lid is closed."
            }
            if case .battery = source {
                return preferences.allowBatteryKeepAwake
                    ? "Turn on Keep Mac awake to keep running on battery."
                    : "Enable On battery to keep your Mac awake without its charger."
            }
            return "LidSwitch could not verify the power source. Keep Mac awake stays off."
        }
        if helperPreparationCTA == .prepare {
            return "Turn on Keep Mac awake to set up the helper. macOS requires administrator approval."
        }
        return "The helper is unavailable. Choose Repair Helper to restore it. macOS requires administrator approval."
    }

    var systemSummary: String {
        let override: String
        if sleepDisabledVerified {
            override = sleepDisabled ? "System sleep override on" : "System sleep override off"
        } else {
            override = "System sleep override unavailable"
        }
        let ac = acIdleSleepMinutes.map { $0 == 0 ? "AC idle sleep: Never" : "AC idle sleep: \($0)m" } ?? "AC idle sleep unavailable"
        let battery = batteryIdleSleepMinutes.map { $0 == 0 ? "Battery idle sleep: Never" : "Battery idle sleep: \($0)m" } ?? "Battery idle sleep unavailable"
        return "\(override) · \(ac) · \(battery)"
    }

    var accessibilityState: String {
        "LidSwitch, \(statusTitle). \(statusDetail)"
    }
}
