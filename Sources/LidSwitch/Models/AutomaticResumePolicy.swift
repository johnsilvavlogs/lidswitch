import Foundation
import LidSwitchCore

/// An automatic request is separate from a session. A healthy login item
/// never makes the display say Awake. Only the live, acknowledged owner can.
enum AutomaticResumePhase: Equatable, Sendable {
    case unavailable, loading, off, enabling, disabling, enabled, verifying, approval, incomplete
    case stopped(String)

    var selected: Bool {
        switch self {
        case .enabling, .enabled, .verifying, .approval: true
        default: false
        }
    }

    var changing: Bool { self == .loading || self == .enabling || self == .disabling }
    var canCancel: Bool { selected || self == .incomplete }
    var queued: Bool { self == .verifying || self == .enabling }

    /// A hidden panel should stay quiet through ordinary recovery. Reveal
    /// it once if approval, a conflict or a prolonged check needs attention.
    var attentionDelay: Duration? {
        switch self {
        case .approval, .incomplete, .stopped: .seconds(1)
        case .verifying: .seconds(45)
        default: nil
        }
    }

    var explanation: String {
        switch self {
        case .approval: "Allow LidSwitch in Login Items."
        case .incomplete: "Check Login Items before trying again."
        case .enabling: "Setting up automatic resume…"
        case .disabling: "Removing automatic resume…"
        case .verifying: "Checking sleep settings before resuming."
        case .stopped(let reason): reason
        default: "At login and after interruptions."
        }
    }
}

enum AutomaticResumeDecision: Equatable {
    case start, pause, wait, stop

    static func eligibleInterruption(_ reason: String) -> Bool {
        switch reason {
        case "lease-expired-before-renewal", "helper-terminal-expired",
             "helper-terminal-reconnect-expired", "helper-terminal-helper-restart",
             "power-disconnected", "power-source-excluded",
             "helper-terminal-ac-disconnect", "helper-terminal-power-source-excluded":
            true
        default: false
        }
    }

    /// A user-end is handled separately. A crash while Off is still being
    /// written must not make the resulting terminal projection resumable.
    static func permitsTerminal(_ reason: String) -> Bool {
        switch reason {
        case "peer-process-invalid", "expired", "reconnect-expired", "helper-restart",
             "ac-disconnect", "power-source-excluded":
            true
        default: false
        }
    }

    static func evaluate(_ record: AutomaticResumeRecord, snapshot: PowerSnapshot,
                         boot: String? = BootIdentity.current(),
                         uptime: TimeInterval = MonotonicClock.seconds()) -> Self {
        guard let boot, snapshot.checkedAt != .distantPast, !snapshot.installationInventoryPending
        else { return .wait }
        guard snapshot.ownedSessionID == nil, !snapshot.legacyResiduePresent,
              snapshot.preferences.sessionPowerPolicy == record.policy,
              snapshot.activationLeaseTruth == .missing, snapshot.activationLease == nil,
              snapshot.systemBuildQualified else { return .stop }
        if snapshot.installationInventoryIndeterminate { return .wait }
        guard snapshot.bundleIntegrityValid, snapshot.bundleVersionValid, !snapshot.helperNeedsUpdate
        else { return .stop }
        guard snapshot.source.isKnown, snapshot.sleepDisabledVerified, snapshot.helperReady else { return .wait }
        let lineage = validateLineage(record, status: snapshot.helperStatus, boot: boot, uptime: uptime)
        guard lineage == .start else { return lineage }
        guard snapshot.canStartSessionOnKnownSource, !snapshot.sleepDisabled else { return .wait }
        // A missing reading is retryable. A nonmatching one can be an edit
        // made outside LidSwitch, even after the helper finished restoring.
        if record.policy.pluggedIn && snapshot.acIdleSleepMinutes == nil
            || record.policy.onBattery && snapshot.batteryIdleSleepMinutes == nil { return .wait }
        guard record.matches(ac: snapshot.acIdleSleepMinutes, battery: snapshot.batteryIdleSleepMinutes)
        else { return .stop }
        return snapshot.preferences.allows(snapshot.source) ? .start : .pause
    }

    private static func validateLineage(_ record: AutomaticResumeRecord, status: HelperStatusRecord?,
                                        boot: String, uptime: TimeInterval) -> Self {
        // A freshly installed, pristine helper may never have had an owner.
        // A missing status cannot substitute for a known prior generation.
        guard let status else {
            // A pending first BEGIN might not have been sent. It requires
            // its own authenticated idle read before it may be replaced.
            return record.sessionID == nil ? .start : .wait
        }
        if status.reason.hasPrefix("preserved-") { return .stop }
        if let session = status.sessionID {
            guard session == record.sessionID || session == record.pendingID else { return .stop }
            // A short-lived replacement process may race the helper's first
            // dead-peer check. A public projection only ever vetoes BEGIN.
            if status.state == "active" || status.state == "recovery-required" { return .wait }
            let authorizedEnd = (status.reason == "user-end" || status.reason == "peer-restore")
                && session == record.orderlyEndID
            guard status.state == "terminal", permitsTerminal(status.reason) || authorizedEnd
            else { return .stop }
        } else {
            guard record.sessionID == nil else { return .stop }
            guard status.state == "terminal" || status.state == "inactive" else { return .wait }
        }
        guard let observedBoot = status.bootID, let stamp = status.updatedMonotonic,
              observedBoot == boot || observedBoot == record.bootID,
              stamp.isFinite, stamp >= 0, observedBoot != boot || stamp <= uptime else { return .stop }
        return .start
    }

    /// An independent, single-use challenge over an unbound authenticated
    /// connection proves that no other generation owns the helper. The new
    /// BEGIN still performs the helper's normal locked authority checks.
    static func accepts(_ reply: HelperControlReply, challenge: UUID, record: AutomaticResumeRecord,
                        source: PowerSource) -> Bool {
        reply.sessionID == challenge && reply.state == .idle && reply.reason == "idle"
            && reply.expiryMonotonic == 0 && !reply.sleepDisabled
            && source.isKnown && reply.power == (source.isAC ? .ac : .disconnected)
            && (source.isAC ? record.policy.pluggedIn : record.policy.onBattery)
            && record.matches(ac: reply.acSleepMinutes, battery: reply.batterySleepMinutes)
    }
}

extension AutomaticResumeRecord {
    /// Keep at most the two owners that can actually be on either side of
    /// this exchange. A later launch must never accept an unrelated UUID.
    func reserving(_ candidate: UUID, after status: HelperStatusRecord?) -> Self? {
        guard candidate != sessionID, candidate != pendingID,
              status?.sessionID == sessionID || (pendingID != nil && status?.sessionID == pendingID),
              status != nil || sessionID == nil else { return nil }
        return Self(policy: policy, bootID: status?.bootID ?? bootID, sessionID: status?.sessionID,
                    ac: ac, battery: battery, pendingID: candidate,
                    orderlyEndID: status?.sessionID == orderlyEndID ? orderlyEndID : nil)
    }

    func allowingOrderlyEnd(of session: UUID) -> Self? {
        Self(policy: policy, bootID: bootID, sessionID: sessionID, ac: ac, battery: battery,
             pendingID: pendingID, orderlyEndID: session)
    }

    func matches(ac: Int?, battery: Int?) -> Bool {
        (!policy.pluggedIn || self.ac == ac) && (!policy.onBattery || self.battery == battery)
    }
}
