import XCTest
@testable import LidSwitch

final class LidBrightnessTests: XCTestCase {
    func testNativeAngleReportMustBeCompleteAndInRange() {
        for (bytes, expected) in [([UInt8](arrayLiteral: 1, 111, 0), 111 as Int?),
                                  ([1, 0, 0], 0), ([1, 181, 0], nil), ([1, 7, 1], nil),
                                  ([1, 0], nil), ([2, 90, 0], nil), ([1, 90, 0, 0], nil)] {
            XCTAssertEqual(bytes.withUnsafeBufferPointer(LidSensor.decode), expected)
        }
    }

    func testReversalKeepsManualBaselineEvenFromPartlyOpen() throws {
        var lid = LidBrightness()
        for start in [111, 60] {
            XCTAssertNil(lid.update(mode: .gradual, closed: false, angle: start, current: 0.75))
            let half = min(75, start) / 2
            let level = try XCTUnwrap(lid.update(mode: .gradual, closed: false, angle: half, current: 0.75))
            XCTAssertEqual(level, 0.375, accuracy: 0.01)
            XCTAssertEqual(lid.pendingRestore, 0.75)
            XCTAssertEqual(lid.update(mode: .gradual, closed: false, angle: start, current: level), 0.75)
            lid.confirmedRestore()
            XCTAssertNil(lid.pendingRestore)
            XCTAssertNil(lid.update(mode: .gradual, closed: false, angle: start, current: 0.4))
            lid.resetAngle()
        }
    }

    func testSwitchWinsOverStaleSensorAndOnlyMissingAngleFallsBackToFull() {
        var lid = LidBrightness()
        XCTAssertNil(lid.update(mode: .gradual, closed: false, angle: 110, current: 0.4))
        XCTAssertEqual(lid.update(mode: .gradual, closed: true, angle: 100, current: 0.4), 0)
        XCTAssertNil(lid.update(mode: .gradual, closed: nil, angle: 80, current: 0))
        XCTAssertEqual(lid.update(mode: .gradual, closed: false, angle: 15, current: 0), 0.2)
        XCTAssertEqual(lid.update(mode: .gradual, closed: false, angle: 15, current: 0.2), 0.2)
        XCTAssertEqual(lid.update(mode: .gradual, closed: false, angle: nil, current: 0.2), 1)
        lid.confirmedRestore()
        XCTAssertNil(lid.update(mode: .gradual, closed: false, angle: 95, current: 0.6))
    }

    func testOneDegreeJitterDoesNotStartAFadeButSlowMovementStillDoes() throws {
        var lid = LidBrightness()
        for angle in [56, 55, 56, 57, 56, 55] {
            XCTAssertNil(lid.update(mode: .gradual, closed: false, angle: angle, current: 0.75))
        }
        XCTAssertNil(lid.pendingRestore)
        let level = try XCTUnwrap(lid.update(mode: .gradual, closed: false, angle: 54, current: 0.75))
        XCTAssertEqual(level, 0.75 * 54 / 57, accuracy: 0.001)
        XCTAssertEqual(lid.pendingRestore, 0.75)
    }

    func testInterruptedSessionRecoversOnlyAnOutstandingRestore() {
        var lid = LidBrightness(pendingRestore: 1)
        XCTAssertNil(lid.update(mode: .off, closed: true, angle: nil, current: 0))
        XCTAssertEqual(lid.update(mode: .off, closed: false, angle: nil, current: nil), 1)
        XCTAssertEqual(lid.update(mode: .off, closed: false, angle: nil, current: 0), 1)
        lid.confirmedRestore()
        XCTAssertNil(lid.update(mode: .off, closed: false, angle: nil, current: 0.6))
        XCTAssertNil(LidBrightness(pendingRestore: .nan).pendingRestore)
    }

    func testSmoothStepsAreBoundedMonotoneAndReachExactTargets() {
        var frame: Float = 0
        for target: Float in [0.08, 0.4, 0.96, 0.2, 1, 0] {
            for _ in 0..<60 where frame != target {
                let next = LidMotion.step(from: frame, to: target)
                XCTAssertLessThanOrEqual(abs(next - frame), 0.03201)
                XCTAssertLessThan(abs(next - target), abs(frame - target))
                frame = next
            }
            XCTAssertEqual(frame, target)
        }
    }

    @MainActor
    func testInactiveAndInstantModesAndTimerWhileClosed() {
        let sensor = TestSensor()
        let display = TestPanel()
        let controller = LidController(sensor: sensor, display: display, output: TestAudioOutput(), defaults: nil)
        controller.start()
        defer { controller.stop() }
        sensor.send(true)
        XCTAssertTrue(display.writes.isEmpty)
        controller.setActive(true)
        XCTAssertEqual(display.writes, [0])
        XCTAssertNotNil(controller.lastClose)
        controller.setActive(false)
        XCTAssertEqual(display.level, 0)
        sensor.send(false)
        XCTAssertEqual(display.level, 1)
        controller.select(.instant)
        controller.setActive(true)
        sensor.send(false, 55)
        sensor.send(true)
        sensor.send(false)
        XCTAssertEqual(display.writes, [0, 1, 0, 1])
        controller.select(.off)
        sensor.send(true)
        sensor.send(false)
        XCTAssertEqual(display.writes, [0, 1, 0, 1])
    }

    @MainActor
    func testMissingSensorAndOfflinePanelRetryOnReturn() {
        let sensor = TestSensor()
        sensor.supportsAngle = false
        let display = TestPanel()
        let controller = LidController(sensor: sensor, display: display, output: TestAudioOutput(), defaults: nil)
        controller.start()
        defer { controller.stop() }
        controller.setActive(true)
        sensor.send(true)
        XCTAssertEqual(display.level, 0)
        display.online = false
        sensor.send(false)
        display.online = true
        sensor.send(false)
        XCTAssertEqual(display.writes, [0, 1])
        display.level = 0.45
        sensor.send(false)
        XCTAssertEqual(display.level, 0.45)
    }

    @MainActor
    func testPartialOpeningStaysProportionalAndManualLevelWinsUntilNextTilt() async throws {
        let sensor = TestSensor()
        let display = TestPanel()
        let controller = LidController(sensor: sensor, display: display, output: TestAudioOutput(), defaults: nil)
        controller.start()
        controller.setActive(true)
        sensor.send(true)
        sensor.send(false, 56)
        // Cross the delayed switch/angle reread with the display still partially open.
        try await Task.sleep(for: .milliseconds(1150))
        XCTAssertEqual(display.level, 56.0 / 75, accuracy: 0.001)
        let count = display.writes.count
        display.level = 0.8125
        for angle in [55, 56, 57, 56, 45, 60, 85] { sensor.tilt(angle) }
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(display.writes.count, count)
        XCTAssertEqual(display.level, 0.8125)
        sensor.tilt(45)
        for _ in 0..<100 where display.writes.count == count { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertLessThan(display.level, 0.8125)
        display.level = 0.875
        let beforeQuit = display.writes.count
        controller.stop()
        XCTAssertEqual(display.writes.count, beforeQuit)
        XCTAssertEqual(display.level, 0.875)
    }

    @MainActor
    func testManualIncreaseDuringFrameCancelsFadeAndPendingRecheckUntilRealClose() async throws {
        let sensor = TestSensor()
        let display = TestPanel()
        let controller = LidController(sensor: sensor, display: display, output: TestAudioOutput(), defaults: nil)
        controller.start()
        defer { controller.stop() }
        controller.setActive(true)
        sensor.send(true)
        sensor.send(false, 40)
        for _ in 0..<100 where display.level == 0 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertGreaterThan(display.level, 0)
        XCTAssertLessThan(display.level, 0.5)
        let count = display.writes.count
        display.level = 0.9375
        try await Task.sleep(for: .milliseconds(1100))
        XCTAssertEqual(display.writes.count, count)
        XCTAssertEqual(display.level, 0.9375)
        sensor.send(true)
        XCTAssertEqual(display.level, 0)
        sensor.send(false, 105)
        for _ in 0..<100 where display.level != 1 { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertEqual(display.level, 1)
    }

    @MainActor
    func testBrightnessKeysBeforeDelayedCheckAndDuringReversalDoNotFightRestore() async throws {
        let sensor = TestSensor()
        let display = TestPanel()
        let controller = LidController(sensor: sensor, display: display, output: TestAudioOutput(), defaults: nil)
        controller.start()
        defer { controller.stop() }
        controller.setActive(true)
        sensor.send(true)
        sensor.send(false, 15)
        for _ in 0..<100 where display.level != 0.2 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(display.level, 0.2)
        let count = display.writes.count
        display.level = 0.25
        try await Task.sleep(for: .milliseconds(1050))
        XCTAssertEqual(display.writes.count, count)
        XCTAssertEqual(display.level, 0.25)
        sensor.tilt(95)
        sensor.tilt(25)
        for _ in 0..<100 where display.writes.count == count { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertLessThan(display.level, 0.25)
        display.level = 0.625
        let changed = display.writes.count
        sensor.tilt(26)
        sensor.tilt(95)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(display.writes.count, changed)
        XCTAssertEqual(display.level, 0.625)
    }

    @MainActor
    func testReactivationSeedsAngleAndRapidRecloseCancelsAnInFlightFade() async throws {
        let sensor = TestSensor()
        let display = TestPanel()
        let controller = LidController(sensor: sensor, display: display, output: TestAudioOutput(), defaults: nil)
        controller.start()
        defer { controller.stop() }
        controller.setActive(true)
        controller.setActive(false)
        sensor.degrees = 40
        controller.setActive(true)
        try await Task.sleep(for: .milliseconds(70))
        XCTAssertTrue(display.writes.isEmpty)
        sensor.send(true)
        sensor.send(false, 20)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertGreaterThan(display.level, 0)
        XCTAssertLessThan(display.level, 1)
        sensor.send(true)
        let count = display.writes.count
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(display.writes.count, count)
        XCTAssertEqual(display.level, 0)
        sensor.send(false, 105)
        for _ in 0..<100 where display.level != 1 { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertEqual(display.level, 1)
        display.level = 0.37
        sensor.send(false, 110)
        XCTAssertEqual(display.level, 0.37)
    }
}

@MainActor
final class TestSensor: LidReading {
    var onChange: ((Int?) -> Void)?
    var closed: Bool? = false
    let hasSwitchEvents = true
    var supportsAngle = true
    var hasAngle = false
    var degrees = 105
    func start() {}
    func stop() { onChange = nil }
    func angle() -> Int? { hasAngle ? degrees : nil }
    func setAngleEnabled(_ enabled: Bool) { hasAngle = enabled && supportsAngle }
    func tilt(_ angle: Int) {
        degrees = angle
        onChange?(angle)
    }
    func send(_ closed: Bool, _ value: Int? = nil) {
        self.closed = closed
        degrees = value ?? (closed ? 1 : 105)
        onChange?(nil)
    }
}

@MainActor
private final class TestPanel: DisplayBrightness {
    var online = true
    var level: Float = 0.75
    var writes: [Float] = []
    func brightness() -> Float? { online ? level : nil }
    func set(_ value: Float) -> Bool {
        guard online else { return false }
        writes.append(value)
        level = value
        return true
    }
}
