import Foundation
import XCTest
@testable import LidSwitch
@testable import LidSwitchCore
@testable import LidSwitchHelper

/// The controller and session authority are real. Transport and native power
/// use this test's private objects. Nothing connects to the installed helper.
final class SleepRecoveryControllerTests: XCTestCase {
    @MainActor
    func testStopPreservesNewTimerAndClearsCleanupWithoutAnExtraRestore() async throws {
        for editAC in [true, false] {
            let rig = try LocalSession(onAC: editAC)
            defer { rig.close() }
            let (controller, id) = try await start(rig)
            XCTAssertEqual(controller.displayedStatus.title, "Awake")
            XCTAssertEqual(rig.issuedPolicy, .all)

            rig.editTimer(ac: editAC, value: 7)
            controller.refresh()
            try await waitFor { !controller.isChecking && controller.snapshot.sessionPending }
            XCTAssertNotEqual(controller.displayedStatus.title, "Awake")
            XCTAssertFalse(controller.displayedStatus.accessibilityState.contains("Awake"))
            let panel = LidSwitchPanelPresentation(controller: controller)
            XCTAssertTrue(panel.masterEnabled)
            XCTAssertNotEqual(LidPanelSummary(controller: controller, panel: panel).caption, "You can close the lid.")
            XCTAssertEqual(controller.primaryAction, .stopAndRestore)
            XCTAssertEqual(rig.calls, [])

            controller.setKeepAwakeEnabled(false)
            try await waitFor { !controller.isBusy && !controller.isChecking && controller.activeSessionIDForTesting == nil }
            XCTAssertEqual(controller.operationPhase, .idle)
            XCTAssertNil(controller.cleanupOwnerSessionIDForTesting)
            XCTAssertFalse(controller.isKeepAwakeOn)
            XCTAssertNil(controller.errorMessage)
            XCTAssertEqual(controller.snapshot.acIdleSleepMinutes, editAC ? 7 : 10)
            XCTAssertEqual(controller.snapshot.batteryIdleSleepMinutes, editAC ? 10 : 7)
            XCTAssertFalse(controller.snapshot.sleepDisabled)
            XCTAssertEqual(controller.snapshot.helperStatus?.sessionID, id)
            XCTAssertEqual(controller.snapshot.helperStatus?.reason, editAC ? "preserved-ac-timer" : "preserved-battery-timer")
            XCTAssertEqual(rig.calls, ["end", "sleep=0", editAC ? "battery=10" : "ac=10"])
        }
    }

    @MainActor
    func testEditAfterTerminalReplyRequiresANewReadAndNeverRepeatsTheWrite() async throws {
        for editAC in [true, false] {
            let rig = try LocalSession(onAC: editAC)
            defer { rig.close() }
            let (controller, id) = try await start(rig)
            rig.editTimer(ac: editAC, value: 7)
            rig.changeKeptTimerAfterEnd()
            controller.setKeepAwakeEnabled(false)
            try await waitFor { !controller.isBusy && !controller.isChecking && controller.activeSessionIDForTesting == nil }
            let expected = ["end", "sleep=0", editAC ? "battery=10" : "ac=10"]
            XCTAssertEqual(controller.operationPhase, .recoveryRequired)
            XCTAssertEqual(controller.cleanupOwnerSessionIDForTesting, id)
            XCTAssertFalse(controller.snapshot.sleepDisabled)
            XCTAssertEqual(editAC ? controller.snapshot.acIdleSleepMinutes : controller.snapshot.batteryIdleSleepMinutes, 8)
            XCTAssertEqual(rig.calls, expected)
            XCTAssertFalse(controller.canSetAutoStop)

            controller.restoreNow()
            try await waitFor { !controller.isBusy && !controller.isChecking }
            XCTAssertEqual(controller.operationPhase, .idle)
            XCTAssertNil(controller.cleanupOwnerSessionIDForTesting)
            XCTAssertEqual(editAC ? controller.snapshot.acIdleSleepMinutes : controller.snapshot.batteryIdleSleepMinutes, 8)
            XCTAssertEqual(rig.calls, expected + ["inspect"])
        }
    }

    @MainActor
    func testAutomaticStopUsesTerminalEvidenceWithoutASecondExchange() async throws {
        for editAC in [true, false] {
            let rig = try LocalSession(onAC: editAC)
            defer { rig.close() }
            let (controller, id) = try await start(rig)
            rig.editTimer(ac: editAC, value: 7)
            rig.reconcile()
            let cause = editAC ? "preserved-ac-timer" : "preserved-battery-timer"
            controller.simulateHeartbeatEndForTesting(sessionID: id, epoch: controller.sessionEpochForTesting,
                                                       reason: "helper-terminal-" + cause)
            try await waitFor { !controller.isBusy && !controller.isChecking && !controller.isKeepAwakeOn }
            XCTAssertEqual(controller.snapshot.helperStatus?.reason, cause)
            XCTAssertEqual(controller.operationPhase, .idle)
            XCTAssertNil(controller.cleanupOwnerSessionIDForTesting)
            XCTAssertNil(controller.errorMessage)
            let summary = LidPanelSummary(controller: controller, panel: .init(controller: controller))
            XCTAssertTrue(summary.caption?.contains(editAC ? "plugged-in" : "battery") == true)
            XCTAssertEqual(rig.calls, ["sleep=0", editAC ? "battery=10" : "ac=10"])
        }
    }

    @MainActor
    func testAnUnsettledTimerRetainsCleanupWithoutASecondCommand() async throws {
        for editAC in [true, false] {
            let rig = try LocalSession(onAC: editAC)
            defer { rig.close() }
            let (controller, id) = try await start(rig)
            rig.editTimer(ac: editAC, value: 7)
            let setter = editAC ? "battery=10" : "ac=10"
            rig.failBeforeApplying(setter)
            controller.setKeepAwakeEnabled(false)
            try await waitFor { !controller.isBusy && !controller.isChecking && controller.activeSessionIDForTesting == nil }
            XCTAssertEqual(controller.cleanupOwnerSessionIDForTesting, id)
            XCTAssertEqual(controller.operationPhase, .recoveryRequired)
            XCTAssertFalse(controller.snapshot.sleepDisabled)
            XCTAssertEqual(controller.snapshot.helperStatus?.reason, "owned-restore-indeterminate")
            let summary = LidPanelSummary(controller: controller, panel: .init(controller: controller))
            XCTAssertTrue(summary.isWarning)
            XCTAssertTrue(summary.note?.contains("override is off") == true)
            XCTAssertNotEqual(controller.displayedStatus.title, "Awake")
            XCTAssertFalse(controller.canSetAutoStop)
            XCTAssertEqual(rig.calls, ["end", "sleep=0", setter])
        }
    }

    @MainActor
    private func start(_ rig: LocalSession) async throws -> (PowerController, UUID) {
        let controller = rig.controller()
        controller.refresh()
        try await waitFor { controller.snapshot.helperReady && !controller.isChecking }
        controller.setKeepAwakeEnabled(true)
        try await waitFor { controller.activeSessionIDForTesting != nil && !controller.startWorkPendingForTesting }
        let id = try XCTUnwrap(controller.activeSessionIDForTesting)
        controller.simulateHeartbeatAcknowledgeForTesting(sessionID: id, epoch: controller.sessionEpochForTesting)
        try await waitFor { !controller.isBusy && !controller.isChecking && controller.snapshot.sessionActive }
        return (controller, id)
    }

    @MainActor
    private func waitFor(_ settled: @MainActor () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while !settled(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        if !settled() {
            XCTFail("Session did not reach the expected state", file: file, line: line)
            throw CocoaError(.fileReadUnknown)
        }
    }
}

private final class LocalSession: @unchecked Sendable {
    private let lock = NSLock()
    private let fixture: AuthorityFixture
    private let service: HelperSessionAuthority
    private var policy: SessionPowerPolicy?
    private var editAfterEnd = false
    private var operations: [String] = []
    private let onAC: Bool

    init(onAC: Bool) throws {
        self.onAC = onAC
        let fixture = try AuthorityFixture()
        self.fixture = fixture
        fixture.power.ac = 10
        fixture.power.battery = 10
        fixture.power.source = onAC ? .ac : .battery
        service = HelperSessionAuthority(configuration: fixture.configuration, power: fixture.power,
                                         recoveryStoreFactory: fixture.recoveryStoreFactory,
                                         statusProjectionWriter: fixture.statusProjectionWriter,
                                         timerStarter: { _ in NSObject() })
        XCTAssertEqual(service.prepareBeforeListening(), .ready)
        XCTAssertTrue(StatusProjectionDispatcher.waitForIdleForTesting())
    }

    func close() {
        XCTAssertTrue(StatusProjectionDispatcher.waitForIdleForTesting())
        try? FileManager.default.removeItem(at: fixture.directory)
    }

    var calls: [String] { lock.withLock { operations + fixture.power.setCalls } }
    var issuedPolicy: SessionPowerPolicy? { lock.withLock { policy } }

    func changeKeptTimerAfterEnd() {
        lock.withLock { editAfterEnd = true }
    }

    private func recordWrites() {
        operations += fixture.power.setCalls
        fixture.power.setCalls.removeAll()
    }

    func editTimer(ac: Bool, value: Int?) {
        lock.withLock {
            if ac { fixture.power.ac = value } else { fixture.power.battery = value }
        }
    }

    func reconcile() {
        lock.withLock {
            service.reconcileForTesting()
            recordWrites()
            XCTAssertTrue(StatusProjectionDispatcher.waitForIdleForTesting())
        }
    }

    func failBeforeApplying(_ command: String) {
        lock.withLock { fixture.power.failBeforeApplying = command }
    }

    @MainActor
    func controller() -> PowerController {
        var effects = PowerControllerSideEffects.recordingFixture({ [self] event in
            if ["restore-sleep", "prepare-helper", "uninstall-helper"].contains(event) {
                lock.withLock { operations.append(event) }
            }
        }, terminalResolution: { [self] id, _ in stop(id) })
        effects.writePowerPreferences = { _ in }
        effects.issueLeaseWithPolicy = { [self] id, selected, _ in try begin(id, selected) }
        effects.inspectDetachedIdle = { [self] id, _ in
            try lock.withLock {
                operations.append("inspect")
                let reply = service.handle(connection: 2, operation: 4, sessionID: id)
                recordWrites()
                guard let result = terminal(reply) else { throw HelperControlError.rejected(reply.reason) }
                return result
            }
        }
        effects.makeHeartbeatWithPolicy = { _, _, _, _, _ in nil }
        return PowerController(bootstrap: false, snapshotProvider: { [self] owner in snapshot(owner) },
                               rollbackSnapshotProvider: { [self] in snapshot(nil) },
                               sideEffects: effects, safeRollbackWaiter: { [self] in snapshot(nil) },
                               restoreVerificationWaiter: { [self] in snapshot(nil) }, announcementHandler: { _ in })
    }

    private func begin(_ id: UUID, _ selected: SessionPowerPolicy) throws -> PowerControllerLeaseIssueResolution {
        try lock.withLock {
            let reply = service.handle(connection: 1, operation: 1, sessionID: id, powerPolicy: selected)
            guard reply.result == 0 else { throw HelperControlError.rejected(reply.reason) }
            XCTAssertTrue(StatusProjectionDispatcher.waitForIdleForTesting())
            policy = selected
            fixture.power.setCalls.removeAll()
            return .issued(ActivationLease(sessionID: id, bootID: "fixture", expiresAt: Date().addingTimeInterval(30),
                                           issuedMonotonic: MonotonicClock.seconds(),
                                           expiresMonotonic: reply.expiryMonotonic,
                                           ownerUID: getuid(), systemBuild: "fixture"))
        }
    }

    private func stop(_ id: UUID) -> HelperGenerationTerminationResolution {
        lock.withLock {
            operations.append("end")
            let reply = service.handle(connection: 1, operation: 3, sessionID: id)
            recordWrites()
            XCTAssertTrue(StatusProjectionDispatcher.waitForIdleForTesting())
            guard let result = terminal(reply) else { return .authorityMayRemain(reply.reason) }
            if editAfterEnd {
                if onAC { fixture.power.ac = 8 } else { fixture.power.battery = 8 }
            }
            return .terminated(result)
        }
    }

    private func terminal(_ reply: AuthorityReply) -> HelperControlReply? {
        guard reply.result == 0, reply.state == HelperControlReply.State.terminal.rawValue,
              let power = HelperControlReply.Power(rawValue: reply.power) else { return nil }
        return .init(reason: reply.reason, sessionID: reply.sessionID, expiryMonotonic: reply.expiryMonotonic,
                     state: .terminal, power: power, sleepDisabled: reply.sleepDisabled,
                     acSleepMinutes: reply.acSleepMinutes >= 0 ? reply.acSleepMinutes : nil,
                     batterySleepMinutes: reply.batterySleepMinutes >= 0 ? reply.batterySleepMinutes : nil)
    }

    private func snapshot(_ owner: UUID?) -> PowerSnapshot {
        lock.withLock {
            let p = fixture.power
            let status = (try? String(contentsOfFile: fixture.configuration.statusPath, encoding: .utf8))
                .flatMap(HelperStatusRecord.parse)
            return PowerSnapshot(source: onAC ? .ac : .battery(percent: 67),
                                 sleepDisabled: p.disabled ?? false, sleepDisabledVerified: p.disabled != nil,
                                 acIdleSleepMinutes: p.ac, batteryIdleSleepMinutes: p.battery,
                                 preferences: .init(keepAwakeEnabled: false, allowBatteryKeepAwake: true),
                                 helperArtifactsPresent: true, helperLoaded: true, helperNeedsUpdate: false,
                                 legacyLoginItemPresent: false, legacyLoginItemLoaded: false, activationLease: nil,
                                 ownedSessionID: owner, helperStatus: status, systemBuild: ReleaseIdentity.qualifiedSystemBuild,
                                 systemBuildQualified: true, bundleIntegrityValid: true, bundleVersionValid: true, checkedAt: Date())
        }
    }
}
