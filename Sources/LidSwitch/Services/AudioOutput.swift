import Combine
import CoreAudio
import Foundation

/// HAL object IDs can be reused after an output disconnects. Check both
/// identities before touching a mute we previously set.
struct OutputDevice: Hashable {
    let id: AudioDeviceID
    let uid: String
}

@MainActor
protocol AudioOutput {
    var current: OutputDevice? { get }
    func muted(_ device: OutputDevice) -> Bool?
    func setMuted(_ muted: Bool, on device: OutputDevice) -> Bool
    func observeOutput(_ change: @escaping @MainActor () -> Void) -> AnyCancellable?
    func observeMute(_ device: OutputDevice, _ change: @escaping @MainActor () -> Void) -> AnyCancellable?
}

/// Only the main mute switch of the default playback device. Never touch the
/// volume scalar, individual channels, alert volume or microphone.
struct SystemAudioOutput: AudioOutput {
    private let system = AudioObjectID(kAudioObjectSystemObject)
    private let output = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    private let mute = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyMute,
        mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)

    var current: OutputDevice? {
        guard let id = read(system, output), id != kAudioObjectUnknown,
              let uid = uid(of: id) else { return nil }
        return OutputDevice(id: id, uid: uid)
    }

    func muted(_ device: OutputDevice) -> Bool? {
        guard uid(of: device.id) == device.uid,
              let value = read(device.id, mute), value <= 1 else { return nil }
        return value == 1
    }

    func setMuted(_ muted: Bool, on device: OutputDevice) -> Bool {
        var address = mute
        var writable: DarwinBoolean = false
        var value: UInt32 = muted ? 1 : 0
        guard AudioObjectIsPropertySettable(device.id, &address, &writable) == noErr,
              writable.boolValue, uid(of: device.id) == device.uid else { return false }
        return AudioObjectSetPropertyData(device.id, &address, 0, nil,
                                          UInt32(MemoryLayout.size(ofValue: value)), &value) == noErr
    }

    func observeOutput(_ change: @escaping @MainActor () -> Void) -> AnyCancellable? {
        observe(system, output, change)
    }

    func observeMute(_ device: OutputDevice, _ change: @escaping @MainActor () -> Void) -> AnyCancellable? {
        observe(device.id, mute, change)
    }

    private func read(_ object: AudioObjectID, _ property: AudioObjectPropertyAddress) -> UInt32? {
        var address = property
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout.size(ofValue: value))
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr,
              size == MemoryLayout<UInt32>.size else { return nil }
        return value
    }

    private func uid(of id: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout.size(ofValue: value))
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr,
              let value else { return nil }
        return value.takeRetainedValue() as String
    }

    private func observe(_ object: AudioObjectID, _ property: AudioObjectPropertyAddress,
                         _ change: @escaping @MainActor () -> Void) -> AnyCancellable? {
        var address = property
        let listener: AudioObjectPropertyListenerBlock = { _, _ in
            MainActor.assumeIsolated { change() }
        }
        guard AudioObjectAddPropertyListenerBlock(object, &address, .main, listener) == noErr else { return nil }
        return AnyCancellable {
            var address = property
            AudioObjectRemovePropertyListenerBlock(object, &address, .main, listener)
        }
    }
}
