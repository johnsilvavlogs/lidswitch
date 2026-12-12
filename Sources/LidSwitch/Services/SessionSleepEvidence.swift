import Foundation
import LidSwitchCore

/// Read-only evidence for one generation. The session's source selection is
/// fixed at BEGIN even if the user edits the next session's preferences.
struct SessionSleepEvidence: Sendable {
    let sessionID: UUID
    let policy: SessionPowerPolicy
    let originalAC: Int?
    let originalBattery: Int?

    func matchesBaseline(ac: Int?, battery: Int?) -> Bool {
        func exact(_ original: Int?, _ current: Int?) -> Bool {
            guard let original, (0...1_440).contains(original) else { return false }
            return current == original
        }
        return (!policy.pluggedIn || exact(originalAC, ac))
            && (!policy.onBattery || exact(originalBattery, battery))
    }

    func accepts(_ reply: HelperControlReply) -> Bool {
        guard reply.sessionID == sessionID, reply.expiryMonotonic == 0,
              reply.state == .idle || reply.state == .terminal,
              reply.power != .unknown, !reply.sleepDisabled else { return false }
        return resolved(terminal: reply.state == .terminal, reason: reply.reason,
                        ac: reply.acSleepMinutes, battery: reply.batterySleepMinutes)
    }

    /// A reply names the generation and the exact values observed at the
    /// helper. A subsequent native sample must independently agree. A delayed
    /// diagnostic projection can be absent, but recovery always vetoes release.
    func confirms(_ reply: HelperControlReply, with sample: PowerSnapshot) -> Bool {
        // Plugging or unplugging between these two observations does not
        // change which timers this generation owned. Both sources must be known.
        guard accepts(reply), canConclude(sample),
              !policy.pluggedIn || sample.acIdleSleepMinutes == reply.acSleepMinutes,
              !policy.onBattery || sample.batteryIdleSleepMinutes == reply.batterySleepMinutes
        else { return false }
        if let status = sample.helperStatus, status.isFresh(at: sample.checkedAt),
           let other = status.sessionID, other != sessionID { return false }
        return true
    }

    /// An independent read after a lost reply needs the exact session. The
    /// long-lived peer-restore exception applies only to the original timers.
    func confirmsTerminalStatus(_ sample: PowerSnapshot) -> Bool {
        guard canConclude(sample), let status = sample.helperStatus,
              status.sessionID == sessionID,
              status.state == "inactive" || status.state == "terminal" else { return false }
        let terminal = status.state == "terminal"
        let currentBoot = status.bootID != nil && status.bootID == BootIdentity.current()
            && status.updatedMonotonic.map { $0.isFinite && $0 >= 0 && $0 <= MonotonicClock.seconds() } == true
        let peerRestored = terminal && status.reason == "peer-restore" && currentBoot
        guard status.isFresh(at: sample.checkedAt) || peerRestored else { return false }
        if PreservedSleepTimers(rawValue: status.reason) != nil && !currentBoot { return false }
        return resolved(terminal: terminal, reason: status.reason,
                        ac: sample.acIdleSleepMinutes, battery: sample.batteryIdleSleepMinutes)
    }

    private func canConclude(_ sample: PowerSnapshot) -> Bool {
        sample.ownedSessionID == nil && sample.source.isKnown
            && sample.sleepDisabledVerified && !sample.sleepDisabled && !sample.helperRecoveryRequired
    }

    private func resolved(terminal: Bool, reason: String, ac: Int?, battery: Int?) -> Bool {
        if let kept = PreservedSleepTimers(rawValue: reason) {
            return terminal && kept.matches(policy: policy, originalAC: originalAC, originalBattery: originalBattery,
                                             ac: ac, battery: battery)
        }
        return !reason.hasPrefix("preserved-") && matchesBaseline(ac: ac, battery: battery)
    }
}
