import Combine
import XCTest
@testable import LidSwitch

@MainActor
final class TestAudioOutput: AudioOutput {
    let speakers = OutputDevice(id: 1, uid: "speakers")
    let headphones = OutputDevice(id: 2, uid: "headphones")
    var current: OutputDevice? { didSet { routeChanged?() } }
    var values: [OutputDevice: Bool]
    var rejectsWrites = false
    var deferWrites = false
    private var pending = [(OutputDevice, Bool)]()
    var writes: [Bool] = []
    private(set) var routeChanged: (@MainActor () -> Void)?
    private(set) var muteChanged: [OutputDevice: @MainActor () -> Void] = [:]

    init() {
        current = speakers
        values = [speakers: false, headphones: false]
    }

    func muted(_ device: OutputDevice) -> Bool? { values[device] }

    func setMuted(_ muted: Bool, on device: OutputDevice) -> Bool {
        guard !rejectsWrites, values[device] != nil else { return false }
        writes.append(muted)
        if deferWrites { pending.append((device, muted)) }
        else { change(muted, on: device) }
        return true
    }

    func flushWrite() {
        guard !pending.isEmpty else { XCTFail("Missing deferred write"); return }
        let (device, muted) = pending.removeFirst()
        change(muted, on: device)
    }

    func change(_ muted: Bool, on device: OutputDevice) {
        values[device] = muted
        muteChanged[device]?()
    }

    func observeOutput(_ change: @escaping @MainActor () -> Void) -> AnyCancellable? {
        routeChanged = change
        return AnyCancellable { [weak self] in self?.routeChanged = nil }
    }

    func observeMute(_ device: OutputDevice, _ change: @escaping @MainActor () -> Void) -> AnyCancellable? {
        muteChanged[device] = change
        return AnyCancellable { [weak self] in self?.muteChanged[device] = nil }
    }
}

final class LidMuteTests: XCTestCase {
    @MainActor
    func testOnlyConfirmedCloseDuringAwakeMutesEvenWithoutBrightness() {
        let sensor = TestSensor()
        let output = TestAudioOutput()
        let lid = LidController(sensor: sensor, display: nil, output: output, defaults: nil)
        lid.start()
        defer { lid.stop() }
        XCTAssertTrue(lid.mute.enabled)
        lid.select(.off)
        sensor.send(true)
        sensor.send(false)
        lid.setActive(true)
        sensor.tilt(0)
        sensor.closed = nil
        sensor.onChange?(nil)
        XCTAssertTrue(output.writes.isEmpty)
        sensor.send(true)
        sensor.send(true)
        sensor.closed = nil
        sensor.onChange?(nil)
        XCTAssertEqual(output.writes, [true])
        sensor.send(false)
        sensor.send(false)
        XCTAssertEqual(output.writes, [true, false])
        XCTAssertNil(output.routeChanged)
        XCTAssertTrue(output.muteChanged.isEmpty)
    }

    @MainActor
    func testAlreadyMutedAndManualChangesAlwaysWin() {
        let sensor = TestSensor()
        let output = TestAudioOutput()
        let lid = LidController(sensor: sensor, display: nil, output: output, defaults: nil)
        lid.start()
        defer { lid.stop() }
        lid.setActive(true)
        output.values[output.speakers] = true
        sensor.send(true)
        sensor.send(false)
        XCTAssertTrue(output.writes.isEmpty)
        output.values[output.speakers] = false
        sensor.send(true)
        output.change(false, on: output.speakers)
        sensor.send(true)
        XCTAssertEqual(output.values[output.speakers], false)
        output.change(true, on: output.speakers)
        sensor.send(false)
        XCTAssertEqual(output.writes, [true])
        XCTAssertEqual(output.values[output.speakers], true)
    }

    @MainActor
    func testStartsClosedAndWaitsForOpenEvenWhenSessionExpires() {
        let sensor = TestSensor()
        let output = TestAudioOutput()
        let lid = LidController(sensor: sensor, display: nil, output: output, defaults: nil)
        lid.start()
        defer { lid.stop() }
        sensor.send(true)
        lid.setActive(true)
        lid.setActive(false)
        XCTAssertEqual(output.writes, [true])
        sensor.send(false)
        XCTAssertEqual(output.writes, [true, false])
        sensor.send(true)
        XCTAssertEqual(output.writes, [true, false])
    }

    @MainActor
    func testChangedOutputRestoresOnlyTheDevicesMutedByThisClose() {
        let sensor = TestSensor()
        let output = TestAudioOutput()
        let lid = LidController(sensor: sensor, display: nil, output: output, defaults: nil)
        lid.start()
        defer { lid.stop() }
        lid.setActive(true)
        sensor.send(true)
        output.current = nil
        output.current = output.headphones
        XCTAssertEqual(output.values[output.headphones], true)
        output.current = output.speakers
        XCTAssertEqual(output.writes, [true, true])
        sensor.send(false)
        XCTAssertEqual(output.values[output.speakers], false)
        XCTAssertEqual(output.values[output.headphones], false)
        output.values[output.headphones] = true
        sensor.send(true)
        output.current = output.headphones
        sensor.send(false)
        XCTAssertEqual(output.values[output.headphones], true)
        XCTAssertEqual(output.values[output.speakers], false)
    }

    @MainActor
    func testDisconnectedOutputAndReusedObjectIDCannotUnmuteAnotherDevice() {
        let sensor = TestSensor()
        let output = TestAudioOutput()
        let lid = LidController(sensor: sensor, display: nil, output: output, defaults: nil)
        lid.start()
        defer { lid.stop() }
        lid.setActive(true)
        sensor.send(true)
        output.values[output.speakers] = nil
        let replacement = OutputDevice(id: output.speakers.id, uid: "replacement")
        output.values[replacement] = true
        output.current = replacement
        sensor.send(false)
        XCTAssertEqual(output.values[replacement], true)
        XCTAssertEqual(output.writes, [true])
    }

    @MainActor
    func testOptOutAndQuitReleaseOnlyOwnedMute() {
        let sensor = TestSensor()
        let output = TestAudioOutput()
        let lid = LidController(sensor: sensor, display: nil, output: output, defaults: nil)
        lid.start()
        lid.setActive(true)
        lid.mute.select(false)
        sensor.send(true)
        XCTAssertTrue(output.writes.isEmpty)
        lid.mute.select(true)
        lid.mute.select(false)
        XCTAssertEqual(output.writes, [true, false])
        lid.mute.select(true)
        lid.stop()
        XCTAssertEqual(output.writes, [true, false, true, false])
        XCTAssertTrue(output.muteChanged.isEmpty)
        XCTAssertNil(output.routeChanged)
    }

    @MainActor
    func testUnavailableOrRejectedDeviceNeverCreatesARestore() {
        let sensor = TestSensor()
        let output = TestAudioOutput()
        let lid = LidController(sensor: sensor, display: nil, output: output, defaults: nil)
        lid.start()
        defer { lid.stop() }
        lid.setActive(true)
        output.values[output.speakers] = nil
        sensor.send(true)
        XCTAssertTrue(lid.mute.unavailable)
        output.rejectsWrites = true
        output.current = output.headphones
        XCTAssertTrue(lid.mute.unavailable)
        XCTAssertFalse(lid.mute.hasPendingRestore)
        output.values[output.headphones] = true
        output.rejectsWrites = false
        sensor.send(false)
        XCTAssertTrue(output.writes.isEmpty)
    }

    @MainActor
    func testOpenAndRecloseBeforeAudioAcknowledgesEachWrite() {
        let sensor = TestSensor()
        let output = TestAudioOutput()
        output.deferWrites = true
        let lid = LidController(sensor: sensor, display: nil, output: output, defaults: nil)
        lid.start()
        defer { lid.stop() }
        lid.setActive(true)
        sensor.send(true)
        sensor.send(false)
        XCTAssertEqual(output.writes, [true])
        output.flushWrite()
        XCTAssertEqual(output.writes, [true, false])
        sensor.send(true)
        output.flushWrite()
        XCTAssertEqual(output.writes, [true, false, true])
        output.flushWrite()
        XCTAssertEqual(output.values[output.speakers], true)
        sensor.send(false)
        output.flushWrite()
        XCTAssertEqual(output.values[output.speakers], false)
        XCTAssertTrue(output.muteChanged.isEmpty)
    }

    @MainActor
    func testQueuedManualUnmuteAndRemuteYieldEvenWhenBothCallbacksSeeMuted() {
        let sensor = TestSensor()
        let output = TestAudioOutput()
        let lid = LidController(sensor: sensor, display: nil, output: output, defaults: nil)
        lid.start()
        defer { lid.stop() }
        lid.setActive(true)
        sensor.send(true)
        let queued = output.muteChanged[output.speakers]
        output.values[output.speakers] = false
        output.values[output.speakers] = true
        queued?()
        queued?()
        sensor.send(false)
        XCTAssertEqual(output.writes, [true])
        XCTAssertEqual(output.values[output.speakers], true)
    }

    @MainActor
    func testResumeWhileClosedUsesTheNewDeviceAndRetriesARecoveredOutput() {
        let sensor = TestSensor()
        let output = TestAudioOutput()
        let lid = LidController(sensor: sensor, display: nil, output: output, defaults: nil)
        lid.start()
        defer { lid.stop() }
        lid.setActive(true)
        sensor.send(true)
        lid.setActive(false)
        output.current = output.headphones
        XCTAssertEqual(output.writes, [true])
        lid.setActive(true)
        XCTAssertEqual(output.writes, [true, true])
        sensor.send(false)
        output.values[output.headphones] = nil
        sensor.send(true)
        XCTAssertTrue(lid.mute.unavailable)
        output.current = output.speakers
        output.values[output.headphones] = false
        output.current = output.headphones
        XCTAssertEqual(output.values[output.headphones], true)
        XCTAssertFalse(lid.mute.unavailable)
    }

    @MainActor
    func testRejectedRestoreIsVisibleAndNeverUndoesASubsequentManualMute() {
        let sensor = TestSensor()
        let output = TestAudioOutput()
        let lid = LidController(sensor: sensor, display: nil, output: output, defaults: nil)
        lid.start()
        defer { lid.stop() }
        lid.setActive(true)
        sensor.send(true)
        output.rejectsWrites = true
        sensor.send(false)
        XCTAssertTrue(lid.mute.detail.contains("unmute"))
        output.rejectsWrites = false
        output.change(false, on: output.speakers)
        output.change(true, on: output.speakers)
        sensor.send(false)
        XCTAssertEqual(output.writes, [true])
    }

    @MainActor
    func testRelaunchLeavesPreexistingMuteAlone() {
        let sensor = TestSensor()
        let output = TestAudioOutput()
        var first: LidMuteController? = LidMuteController(output: output, sensor: sensor, defaults: nil)
        first?.update(active: true, closed: true)
        first = nil
        let second = LidMuteController(output: output, sensor: sensor, defaults: nil)
        second.update(active: true, closed: true)
        second.update(active: true, closed: false)
        XCTAssertEqual(output.writes, [true])
        XCTAssertEqual(output.values[output.speakers], true)
    }
}
