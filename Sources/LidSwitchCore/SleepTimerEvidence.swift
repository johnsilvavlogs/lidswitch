/// A current session reached its terminal ledger without a verified result.
/// These reasons allow a read-only recheck, never another power command.
public enum SleepRecoveryIssue: String, CaseIterable, Sendable {
    case activationChanged = "activation-precondition-changed"
    case restorationChanged = "restore-precondition-changed"
    case timerChanged = "timer-change-unverified"
    case resultIndeterminate = "owned-restore-indeterminate"
    case resultUnknown = "restore-postcondition-unknown"
}

/// A terminal receipt can name the selected timers that another writer
/// superseded. Never project the user's timer values into public status.
public enum PreservedSleepTimers: String, Sendable, CaseIterable {
    case ac = "preserved-ac-timer"
    case battery = "preserved-battery-timer"
    case both = "preserved-both-timers"

    public init?(ac: Bool, battery: Bool) {
        switch (ac, battery) {
        case (true, false): self = .ac
        case (false, true): self = .battery
        case (true, true): self = .both
        case (false, false): return nil
        }
    }

    public var pluggedIn: Bool { self != .battery }
    public var onBattery: Bool { self != .ac }

    /// This is an *end* condition for an independently proved terminal
    /// generation. It never grants permission to write or start a session.
    public func matches(
        policy: SessionPowerPolicy,
        originalAC: Int?, originalBattery: Int?,
        ac: Int?, battery: Int?
    ) -> Bool {
        func resolved(selected: Bool, preserved: Bool, original: Int?, current: Int?) -> Bool {
            guard selected else { return !preserved }
            guard let original, (0...1_440).contains(original),
                  let current, (0...1_440).contains(current) else { return false }
            return preserved ? current > 0 && current != original : current == original
        }
        return resolved(selected: policy.pluggedIn, preserved: pluggedIn, original: originalAC, current: ac)
            && resolved(selected: policy.onBattery, preserved: onBattery, original: originalBattery, current: battery)
    }
}

extension SessionPowerPolicy {
    /// Recovery needs a readable AC baseline even for a battery-only session.
    /// Reject values the helper could not write back before requesting BEGIN.
    public func hasRestorableTimers(ac: Int?, battery: Int?) -> Bool {
        guard let ac, (0...1_440).contains(ac) else { return false }
        return !onBattery || battery.map { (0...1_440).contains($0) } == true
    }

    /// A missing selected reading is different from a verified zero.
    public func selectedTimersAreZero(ac: Int?, battery: Int?) -> Bool? {
        // A known contradiction must survive even if the other input is missing.
        if pluggedIn, let ac, ac != 0 { return false }
        if onBattery, let battery, battery != 0 { return false }
        guard !pluggedIn || ac != nil, !onBattery || battery != nil else { return nil }
        return true
    }
}
