import Combine
import Foundation

/// Each close owns only the outputs it actually muted. A later process
/// must never unmute a device on the strength of a saved preference.
@MainActor
final class LidMuteController: ObservableObject {
    private static let key = "muteOnLidClose"
    private let output: any AudioOutput
    private let sensor: any LidReading
    private let defaults: UserDefaults?
    @Published private var active = false
    private var routeObservation: AnyCancellable?
    private var handled = Set<OutputDevice>()
    private var owned = [OutputDevice: Change]()
    @Published private(set) var enabled: Bool
    @Published private(set) var unavailable = false
    @Published private var restoreFailed = false

    /// Core Audio accepts a write before the device necessarily applies it.
    /// Serialize opposite requests, including a reopen during a pending mute.
    private final class Change {
        enum Phase { case muting, muted, restoring }
        var phase = Phase.muting
        var observation: AnyCancellable?
        var timeout: Task<Void, Never>?
        deinit { timeout?.cancel() }
    }

    init(output: any AudioOutput, sensor: any LidReading, defaults: UserDefaults?) {
        self.output = output
        self.sensor = sensor
        self.defaults = defaults
        enabled = defaults?.object(forKey: Self.key) as? Bool ?? true
    }

    var detail: String {
        if restoreFailed { return "Couldn’t unmute. Check Sound settings." }
        if !enabled { return "Leaves sound unchanged." }
        if unavailable { return "Can’t mute this audio output." }
        return active ? "Restores your mute setting on open." : "Applies during Awake sessions."
    }

    var hasPendingRestore: Bool { !owned.isEmpty }

    func select(_ value: Bool) {
        guard value != enabled else { return }
        enabled = value
        defaults?.set(value, forKey: Self.key)
        update(active: active, closed: sensor.closed)
    }

    func update(active: Bool, closed: Bool?) {
        if self.active != active { self.active = active }
        guard enabled, closed != false else { return restore() }
        // A timer can end while closed. Wait for a confirmed open to restore
        // sound and recheck the route if the session resumes before then.
        guard active else { routeObservation = nil; return }
        guard closed == true, routeObservation == nil else { return }
        routeObservation = output.observeOutput { [weak self] in
            guard let self, self.active, self.enabled, self.sensor.closed == true else { return }
            self.muteCurrentOutput()
        }
        muteCurrentOutput()
    }

    private func muteCurrentOutput() {
        restoreFailed = false
        guard let device = output.current else { unavailable = true; return }
        unavailable = false
        guard !handled.contains(device) else { return }
        guard let muted = output.muted(device) else { unavailable = true; return }
        handled.insert(device)
        guard owned[device] == nil, !muted else { return }

        let change = Change()
        change.observation = output.observeMute(device) { [weak self, weak change] in
            guard let self, let change else { return }
            self.reconcile(device, change)
        }
        guard change.observation != nil else {
            handled.remove(device)
            unavailable = true
            return
        }
        owned[device] = change
        write(true, device, change)
    }

    private func write(_ mute: Bool, _ device: OutputDevice, _ change: Change) {
        change.phase = mute ? .muting : .restoring
        change.timeout?.cancel()
        change.timeout = Task { [weak self, weak change] in
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            guard let self, let change else { return }
            self.reconcile(device, change, expired: true)
        }
        guard output.setMuted(mute, on: device) else { return failed(device, mute: mute) }
    }

    private func failed(_ device: OutputDevice, mute: Bool) {
        owned.removeValue(forKey: device)
        handled.remove(device)
        if mute { unavailable = true }
        else { restoreFailed = true }
    }

    private func reconcile(_ device: OutputDevice, _ change: Change, expired: Bool = false) {
        guard owned[device] === change else { return }
        // After our own acknowledgement, any further mute event is external.
        // Even a queued unmute and re-mute may both read back as true.
        if change.phase == .muted {
            owned.removeValue(forKey: device)
            return
        }
        let muting = change.phase == .muting
        guard output.muted(device) == muting else {
            if expired { failed(device, mute: muting) }
            return
        }
        change.timeout?.cancel()
        if muting {
            change.phase = .muted
            if !handled.contains(device) { write(false, device, change) }
        } else {
            change.observation?.cancel()
            owned.removeValue(forKey: device)
            if handled.remove(device) != nil, active, enabled, sensor.closed == true,
               output.current == device {
                muteCurrentOutput()
            }
        }
    }

    func restore() {
        routeObservation = nil
        if unavailable { unavailable = false }
        guard !handled.isEmpty else { return }
        handled.removeAll()
        for (device, change) in owned where change.phase != .restoring {
            switch output.muted(device) {
            case true: write(false, device, change)
            case false where change.phase == .muting: break // Wait for the delayed acknowledgement.
            default: owned.removeValue(forKey: device)
            }
        }
    }
}
