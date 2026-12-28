import AppKit
import Combine

/// Owned by the GUI only. Neither the privileged helper nor the login item
/// needs display or audio access. All events and delayed reads are serialized on main.
@MainActor
final class LidController: ObservableObject {
    private static let modeKey = "lidBrightnessMode"
    private static let restoreKey = "lidBrightnessRestore"
    let mute: LidMuteController
    private let sensor: any LidReading
    private let motion = LidMotion()
    private let display: (any DisplayBrightness)?
    private let defaults: UserDefaults?
    private var policy: LidBrightness
    private var active = false
    private var observations = Set<AnyCancellable>()
    private var check: Task<Void, Never>?
    private var fallback: Task<Void, Never>?
    private var failures = 0
    /// Last level we own, including the initial value before the first fade frame.
    private var expectedLevel: Float?
    @Published private(set) var mode: LidBrightnessMode
    @Published private(set) var detail = "0% closed, 100% open."
    @Published private(set) var lastClose: Date?

    init(sensor: any LidReading = LidSensor(), display: (any DisplayBrightness)? = BuiltInDisplay(),
         output: any AudioOutput, defaults: UserDefaults? = .standard) {
        mute = LidMuteController(output: output, sensor: sensor, defaults: defaults)
        self.sensor = sensor
        self.display = display
        self.defaults = defaults
        mode = defaults?.string(forKey: Self.modeKey).flatMap(LidBrightnessMode.init) ?? .gradual
        policy = LidBrightness(pendingRestore: (defaults?.object(forKey: Self.restoreKey) as? NSNumber)?.floatValue)
        lastClose = defaults?.object(forKey: "lidBrightnessLastZero") as? Date
    }

    func start() {
        sensor.onChange = { [weak self] angle in
            guard let self else { return }
            self.motion.observe(angle, sensor: self.sensor) { [weak self] in self?.refresh(angle: $0) }
        }
        sensor.start()
        let workspace = NSWorkspace.shared.notificationCenter
        for publisher in [
            workspace.publisher(for: NSWorkspace.didWakeNotification),
            workspace.publisher(for: NSWorkspace.screensDidWakeNotification),
            NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
        ] {
            publisher.receive(on: DispatchQueue.main).sink { [weak self] _ in
                self?.configure()
            }.store(in: &observations)
        }
        configure()
    }

    func setActive(_ value: Bool) {
        guard active != value else { return }
        policy.resetAngle()
        active = value
        configure()
    }

    func select(_ value: LidBrightnessMode) {
        guard mode != value else { return }
        policy.resetAngle()
        mode = value
        defaults?.set(value.rawValue, forKey: Self.modeKey)
        configure()
    }

    private var effectiveMode: LidBrightnessMode {
        guard active, display != nil else { return .off }
        return mode == .gradual && !sensor.hasAngle ? .instant : mode
    }

    private func configure() {
        motion.cancel()
        check?.cancel()
        sensor.setAngleEnabled(active && mode == .gradual && display != nil)
        failures = 0
        if mode == .off {
            detail = "Leave brightness unchanged."
        } else if display == nil || sensor.closed == nil {
            detail = "Lid controls unavailable."
        } else if active && mode == .gradual && !sensor.hasAngle {
            detail = "No angle data. Using close and open."
        } else {
            detail = "0% closed, 100% open."
        }
        fallback?.cancel()
        if !sensor.hasSwitchEvents && (active || policy.pendingRestore != nil || mute.hasPendingRestore) {
            fallback = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(2)) } catch { return }
                    self?.refresh()
                }
            }
        }
        refresh()
    }

    private func refresh(angle: Int? = nil, checkingOpen: Bool = false) {
        let closed = sensor.closed
        mute.update(active: active, closed: closed)
        if closed == nil && mute.hasPendingRestore { recheck(after: .seconds(2)) }
        if !active && !mute.hasPendingRestore && policy.pendingRestore == nil { fallback?.cancel() }
        guard let display, effectiveMode != .off || policy.pendingRestore != nil else { return }
        let level = display.brightness()
        if closed == false { _ = yieldToManualChange(level) }
        let previous = policy
        let target = policy.update(mode: effectiveMode, closed: closed,
                                   angle: angle ?? (closed == false ? sensor.angle() : nil),
                                   current: level)
        guard let target else {
            if closed == nil && policy.pendingRestore != nil { recheck(after: .seconds(2)) }
            return
        }
        if policy.pendingRestore != previous.pendingRestore {
            defaults?.set(policy.pendingRestore, forKey: Self.restoreKey)
        }
        check?.cancel()
        if policy.phase == .closed {
            expectedLevel = nil
            motion.cancelFade()
            if level != 0 { _ = display.set(0) }
            if display.brightness() == 0 {
                if previous.phase != .closed || failures > 0 {
                    lastClose = Date()
                    defaults?.set(lastClose, forKey: "lidBrightnessLastZero")
                }
                failures = 0
                // Catch macOS raising the backlight while the lid stays shut.
                recheck(after: .seconds(30))
            } else {
                failures += 1
                recheck(after: failures <= 3 ? .milliseconds(500) : .seconds(30))
            }
            return
        }

        guard let level else { return retryWhenOnline() }
        if policy.phase == .opening && !checkingOpen {
            // A pause isn't a full opening. Read the hinge once more in case a
            // report was lost. Only missing angle data needs the switch fallback.
            recheck(after: .milliseconds(900), checkingOpen: true)
        }
        expectedLevel = level
        if effectiveMode == .gradual, abs(level - target) > 0.001 {
            motion.fade(to: target, from: level) { [weak self] level, final in
                guard let self else { return }
                guard let actual = display.brightness() else { return self.retryWhenOnline() }
                guard !self.yieldToManualChange(actual) else { return }
                if display.set(level) { self.expectedLevel = level }
                if final { self.verifyRestore() }
            }
        } else {
            motion.cancelFade()
            if abs(level - target) > 0.001, display.set(target) {
                expectedLevel = target
            }
            verifyRestore()
        }
    }

    private func retryWhenOnline() {
        motion.cancelFade()
        expectedLevel = nil
        recheck(after: .seconds(2))
    }

    /// A brightness key or slider can change the panel between any two frames,
    /// during a pause, or before a retry. Never replay an obsolete restore.
    private func yieldToManualChange(_ actual: Float?) -> Bool {
        guard let expectedLevel, let actual, abs(actual - expectedLevel) > 0.002 else { return false }
        motion.cancelFade()
        check?.cancel()
        self.expectedLevel = nil
        failures = 0
        policy.useManualBrightness()
        defaults?.removeObject(forKey: Self.restoreKey)
        return true
    }

    private func verifyRestore() {
        guard case let .restoring(target) = policy.phase else { return }
        if let actual = display?.brightness(), abs(actual - target) < 0.001 {
            policy.confirmedRestore()
            expectedLevel = nil
            defaults?.removeObject(forKey: Self.restoreKey)
            failures = 0
            if !active && !mute.hasPendingRestore { fallback?.cancel() }
        } else {
            failures += 1
            recheck(after: failures <= 3 ? .milliseconds(200) : .seconds(5))
        }
    }

    private func recheck(after delay: Duration, checkingOpen: Bool = false) {
        check?.cancel()
        check = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            // Read the current switch again. Never replay a stale close or open.
            self?.refresh(checkingOpen: checkingOpen)
        }
    }

    func stop() {
        motion.cancel()
        observations.removeAll()
        check?.cancel()
        fallback?.cancel()
        if sensor.closed == false { _ = yieldToManualChange(display?.brightness()) }
        if let level = policy.pendingRestore, let display, display.set(level) {
            defaults?.removeObject(forKey: Self.restoreKey)
        }
        mute.restore()
        sensor.stop()
    }
}
