import LidSwitchCore

/// Held only by the helper that saw the override setter finish and verified
/// the native effect. The write-ahead file alone cannot establish this.
struct ConfirmedActivation {
    var state: AppliedState
    var observedDrift: (ac: Int?, battery: Int?)?
    var sawOverrideOff = false
}

/// One decision per selected timer. A lane witnessed at a positive value
/// never becomes writable again, even when a later reading returns to zero.
struct SleepTimerRestoration {
    private struct Timer {
        let original: Int
        private(set) var expected: Int
        private var mayRestore: Bool

        init?(original: Int, observed: Int?, before: Int?) {
            guard let before, (0...1_440).contains(before),
                  (0...1_440).contains(original),
                  observed == nil || observed == 0 || observed == before else { return nil }
            self.original = original
            expected = before == 0 ? original : before
            mayRestore = before == 0 && original > 0
        }

        /// Recheck immediately before the setter. A competing positive edit
        /// made after preflight wins. Never adopt a post-setter mismatch.
        mutating func shouldWrite(_ boundary: Int?) throws -> Bool {
            guard let boundary, (0...1_440).contains(boundary) else { throw ChangedReading() }
            guard mayRestore else {
                guard boundary == expected else { throw ChangedReading() }
                return false
            }
            mayRestore = false
            if boundary == 0 { return true }
            expected = boundary
            return false
        }

        var preserved: Bool { expected != original }
    }

    struct ChangedReading: Error {}

    private var ac: Timer?
    private var battery: Timer?

    init?(activation: ConfirmedActivation, ac: Int?, battery: Int?) {
        let state = activation.state
        if state.powerPolicy.pluggedIn {
            guard let original = state.originalACSleep,
                  let timer = Timer(original: original, observed: activation.observedDrift?.ac, before: ac)
            else { return nil }
            self.ac = timer
        }
        if state.powerPolicy.onBattery {
            guard let original = state.originalBatterySleep,
                  let timer = Timer(original: original, observed: activation.observedDrift?.battery, before: battery)
            else { return nil }
            self.battery = timer
        }
    }

    mutating func restore(using power: HelperPowerSystem) throws {
        guard power.sleepDisabled() == false else { throw ChangedReading() }
        if let original = ac?.original, try ac?.shouldWrite(power.acSleepMinutes()) == true {
            try power.setACSleepMinutes(original)
        }
        if let original = battery?.original, try battery?.shouldWrite(power.batterySleepMinutes()) == true {
            guard power.sleepDisabled() == false else { throw ChangedReading() }
            try power.setBatterySleepMinutes(original)
        }
    }

    func matches(ac: Int?, battery: Int?) -> Bool {
        (self.ac == nil || self.ac?.expected == ac)
            && (self.battery == nil || self.battery?.expected == battery)
    }

    var preserved: PreservedSleepTimers? {
        PreservedSleepTimers(ac: ac?.preserved == true, battery: battery?.preserved == true)
    }
}
