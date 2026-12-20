import Darwin
import Foundation
import LidSwitchXPCBridge
import XCTest
@testable import LidSwitch
@testable import LidSwitchCore
@testable import LidSwitchHelper

/// Deterministic executable recovery fixtures. They are intentionally unrun
/// while the live-runtime safety gate is closed. Every test uses an owned
/// `/private/tmp` capability, fake power, and production-used store/coordinator
/// operations; no fixture calls the helper, launchd, pmset, or a live process.
final class RecoveryCoordinatorFixtureTests: XCTestCase {
    fileprivate static let boot = "00000000-0000-4000-8000-000000000001"

    func testExplicitPolicySchemaRejectsUnknownMasksFieldsAndInconsistentBaselines() throws {
        let owner = try XCTUnwrap(Mutation.both.state(session: UUID(), boot: Self.boot).owner)
        let state = AppliedState.currentAuthority(
            sessionID: UUID(), changedSleepDisabled: true, changedACSleep: false,
            originalACSleep: 0, changedBatterySleep: true, originalBatterySleep: 12,
            powerPolicy: .all, owner: owner, leaseExpiryMonotonic: 999
        )
        let bytes = state.storagePayload
        XCTAssertEqual(AppliedState.parse(bytes), state)
        XCTAssertTrue(bytes.hasPrefix("schema=4\n"))
        for invalid in [
            bytes.replacingOccurrences(of: "power_policy=3\n", with: "power_policy=0\n"),
            bytes.replacingOccurrences(of: "power_policy=3\n", with: "power_policy=4\n"),
            bytes.replacingOccurrences(of: "power_policy=3\n", with: "power_policy=03\n"),
            bytes.replacingOccurrences(of: "power_policy=3\n", with: "power_policy=1\n"),
            bytes.replacingOccurrences(of: "original_ac_sleep=0\n", with: "original_ac_sleep=unknown\n"),
            bytes.replacingOccurrences(of: "changed_ac_sleep=0\n", with: "changed_ac_sleep=1\n"),
            bytes.replacingOccurrences(of: "schema=4\n", with: "schema=3\n"),
            bytes + "unknown=value\n",
            bytes + "power_policy=3\n",
        ] {
            XCTAssertNil(AppliedState.parse(invalid))
        }
        let renewed = try XCTUnwrap(state.replacingLeaseExpiry(1_029))
        XCTAssertEqual(renewed.powerPolicy, state.powerPolicy)
        XCTAssertEqual(renewed.payloadShape, state.payloadShape)
        XCTAssertEqual(renewed.originalACSleep, 0)
        XCTAssertEqual(renewed.originalBatterySleep, 12)
        XCTAssertEqual(AppliedState.parse(renewed.storagePayload), renewed)
    }

    func testExplicitBatteryAuthorityReconnectsAndRestoresBothOwnedTimers() throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        let owner = try XCTUnwrap(Mutation.both.state(session: UUID(), boot: Self.boot).owner)
        let state = AppliedState.currentAuthority(
            sessionID: UUID(), changedSleepDisabled: true, changedACSleep: true,
            originalACSleep: 10, changedBatterySleep: true, originalBatterySleep: 12,
            powerPolicy: .all, owner: owner, leaseExpiryMonotonic: 999
        )
        try fixture.installPrivateApplied(state)
        fixture.power.source = .battery; fixture.power.disabled = true
        fixture.power.ac = 0; fixture.power.battery = 0
        XCTAssertEqual(fixture.coordinator.recover(intent: .startup, allowReconnect: true), .reconnectCandidate(state))
        XCTAssertEqual(fixture.power.setCalls, [])
        guard case .terminalIdle = fixture.coordinator.recover(intent: .userRestore, allowReconnect: false) else {
            return XCTFail("explicit battery authority did not restore")
        }
        XCTAssertEqual(fixture.power.setCalls, ["sleep=0", "ac=10", "battery=12"])
        XCTAssertEqual(fixture.power.disabled, false)
        XCTAssertEqual(fixture.power.ac, 10); XCTAssertEqual(fixture.power.battery, 12)
        XCTAssertEqual(fixture.store.appliedRecord(), .missing)
    }

    func testHistoricalCurrentRecordsKeepACOnlyAuthorityRegardlessOfBatteryMutationFlags() throws {
        for shape in [AppliedState.PayloadShape.schemaTwelve, .schemaFourteen] {
            let fixture = try Fixture()
            defer { fixture.dispose() }
            let owner = try XCTUnwrap(Mutation.both.state(session: UUID(), boot: Self.boot).owner)
            let state = AppliedState(
                sessionID: UUID(), changedSleepDisabled: true, changedACSleep: true,
                originalACSleep: 10, changedBatterySleep: shape == .schemaFourteen,
                originalBatterySleep: shape == .schemaFourteen ? 12 : nil,
                owner: owner, leaseExpiryMonotonic: 999, provenance: .current, payloadShape: shape
            )
            XCTAssertEqual(AppliedState.parse(state.storagePayload), state)
            XCTAssertEqual(state.powerPolicy, .pluggedInOnly)
            try fixture.installPrivateApplied(state)
            fixture.power.source = .battery; fixture.power.disabled = true
            fixture.power.ac = 0; fixture.power.battery = shape == .schemaFourteen ? 0 : 12
            guard case .terminalIdle = fixture.coordinator.recover(intent: .startup, allowReconnect: true) else {
                return XCTFail("historical shape \(shape) expanded its source authority")
            }
            XCTAssertEqual(fixture.power.disabled, false)
            XCTAssertEqual(fixture.power.ac, 10); XCTAssertEqual(fixture.power.battery, 12)
        }
    }

    func testLegacyWriterProbeAcceptsExactDarwinMissingAndDisabledDiagnostics() {
        let system = ContainedProcessResult(
            stdout: "",
            stderr: "Bad request.\nCould not find service \"com.johnsilva.lidswitch.helper\" in domain for system\n",
            exitCode: 113,
            outcome: .completed
        )
        XCTAssertTrue(LegacyWriterQuiescenceProbe.exactMissingService(
            system,
            target: "system/com.johnsilva.lidswitch.helper"
        ))

        let legacy = ContainedProcessResult(
            stdout: "",
            stderr: "Could not find service \"com.johnsilva.LidSwitch.login\" in domain for user gui: 501\n",
            exitCode: 113,
            outcome: .completed
        )
        XCTAssertTrue(LegacyWriterQuiescenceProbe.exactMissingService(
            legacy,
            target: "gui/501/com.johnsilva.LidSwitch.login"
        ))

        let currentDarwin = ContainedProcessResult(
            stdout: "disabled services = {\n\t\"com.johnsilva.LidSwitch.login\" => disabled\n}\n",
            stderr: "",
            exitCode: 0,
            outcome: .completed
        )
        XCTAssertTrue(LegacyWriterQuiescenceProbe.exactLegacyDisabled(
            currentDarwin,
            label: "com.johnsilva.LidSwitch.login"
        ))

        let legacyDarwin = ContainedProcessResult(
            stdout: "disabled services = {\n\t\"com.johnsilva.LidSwitch.login\" => true\n}\n",
            stderr: "",
            exitCode: 0,
            outcome: .completed
        )
        XCTAssertTrue(LegacyWriterQuiescenceProbe.exactLegacyDisabled(
            legacyDarwin,
            label: "com.johnsilva.LidSwitch.login"
        ))
    }

    func testLegacyWriterProbeRejectsWrongOrAmbiguousLaunchctlDiagnostics() {
        let label = "com.johnsilva.lidswitch.helper"
        let expected = "Bad request.\nCould not find service \"\(label)\" in domain for system\n"
        let malformed: [ContainedProcessResult] = [
            .init(stdout: "unexpected", stderr: expected, exitCode: 113, outcome: .completed),
            .init(stdout: "", stderr: expected + "extra\n", exitCode: 113, outcome: .completed),
            .init(stdout: "", stderr: expected.replacingOccurrences(of: label, with: "com.johnsilva.other"), exitCode: 113, outcome: .completed),
            .init(stdout: "", stderr: expected.replacingOccurrences(of: "system", with: "user gui: 501"), exitCode: 113, outcome: .completed),
            .init(stdout: "", stderr: expected, exitCode: 0, outcome: .completed),
            .init(stdout: "", stderr: expected, exitCode: 113, outcome: .timedOut),
        ]
        for result in malformed {
            XCTAssertFalse(LegacyWriterQuiescenceProbe.exactMissingService(
                result,
                target: "system/\(label)"
            ))
        }
        XCTAssertFalse(LegacyWriterQuiescenceProbe.exactMissingService(
            .init(stdout: "", stderr: expected, exitCode: 113, outcome: .completed),
            target: "gui/0501/\(label)"
        ))

        let disabled = "disabled services = {\n\t\"com.johnsilva.LidSwitch.login\" => disabled\n}\n"
        let malformedDisabled: [ContainedProcessResult] = [
            .init(stdout: disabled.replacingOccurrences(of: "=> disabled", with: "=> enabled"), stderr: "", exitCode: 0, outcome: .completed),
            .init(stdout: disabled.replacingOccurrences(of: "=> disabled", with: "=> false"), stderr: "", exitCode: 0, outcome: .completed),
            .init(stdout: disabled.replacingOccurrences(of: "LidSwitch.login", with: "LidSwitch.other"), stderr: "", exitCode: 0, outcome: .completed),
            .init(stdout: disabled + "\t\"com.johnsilva.LidSwitch.login\" => disabled\n", stderr: "", exitCode: 0, outcome: .completed),
            .init(stdout: disabled, stderr: "unexpected", exitCode: 0, outcome: .completed),
            .init(stdout: disabled, stderr: "", exitCode: 1, outcome: .completed),
            .init(stdout: disabled, stderr: "", exitCode: 0, outcome: .timedOut),
        ]
        for result in malformedDisabled {
            XCTAssertFalse(LegacyWriterQuiescenceProbe.exactLegacyDisabled(
                result,
                label: "com.johnsilva.LidSwitch.login"
            ))
        }
    }

    func testAdministratorRecoveryRequiresHelperOwnedQuiescenceEvidence() throws {
        let fixture = try Fixture(
            provision: false,
            quiescenceProbe: LegacyWriterQuiescenceProbe {
                .indeterminate("fixture-current-writer-present")
            }
        )
        defer { fixture.dispose() }

        XCTAssertEqual(fixture.coordinator.provision(), .ready)
        XCTAssertEqual(
            fixture.coordinator.recover(intent: .install, allowReconnect: false),
            .recoveryRequired("fixture-current-writer-present")
        )
        XCTAssertEqual(fixture.power.setCalls, [])
        XCTAssertEqual(fixture.store.appliedRecord(), .missing)
    }

    func testRecoveryBudgetBytesAreCanonicalAndPhaseBoundToOneSession() throws {
        let session = UUID(uuidString: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee")!
        let reserved = RecoveryBudgetState(sessionID: session, phase: .reserved)
        XCTAssertEqual(RecoveryBudgetState.parse(reserved.payload), reserved)
        XCTAssertNil(RecoveryBudgetState.parse(reserved.payload.replacingOccurrences(of: "phase=reserved", with: "phase=unknown")))
        let spent = RecoveryBudgetState(sessionID: session, phase: .spent)
        XCTAssertEqual(RecoveryBudgetState.parse(spent.payload), spent)
        XCTAssertNotEqual(reserved.payload, spent.payload)
    }

    func testStatusProjectionTaskIsBoundedCanonicalAndRetryIsStatusOnly() throws {
        let session = UUID(uuidString: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee")!
        let task = try XCTUnwrap(StatusProjectionTask(
            token: UUID(uuidString: "11111111-2222-4333-8444-555555555555")!, generation: 7,
            state: "terminal", reason: "fixture-terminal", sessionID: session, issuedEpoch: 10,
            issuedMonotonicMillis: 20, bootID: "fixture-boot", deadlineNanoseconds: 100
        ))
        XCTAssertEqual(StatusProjectionTask.parse(task.payload), task)
        XCTAssertNil(StatusProjectionTask.parse(task.payload.replacingOccurrences(of: "generation=7", with: "generation=0")))
        let retry = try XCTUnwrap(task.retrying(now: 30))
        XCTAssertEqual(retry.token, task.token)
        XCTAssertEqual(retry.generation, task.generation)
        XCTAssertEqual(retry.state, task.state)
        XCTAssertEqual(retry.sessionID, task.sessionID)
        XCTAssertEqual(retry.attempt, 1)
        let exhausted = try XCTUnwrap(task.retrying(now: 100))
        XCTAssertTrue(exhausted.isExhausted)
        let rebooted = try XCTUnwrap(task.rebasedForCurrentBoot(now: 30, bootID: "fixture-next-boot"))
        XCTAssertEqual(rebooted.bootID, "fixture-next-boot")
        XCTAssertEqual(rebooted.nextAttemptNanoseconds, 30)
        XCTAssertEqual(rebooted.generation, task.generation)
    }

    func testContainmentClaimCarriesItsLeaseDeadlineIntoActualStoreTransition() throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        let identity = ContainedProcessIdentity(pid: 41, startSeconds: 10, startMicroseconds: 1)
        let receipt = ContainedProcessReceipt(token: UUID(), executable: "/usr/bin/pmset", commandFingerprint: "0123456789abcdef",
                                               leader: identity, members: [.init(identity: identity, executable: "/usr/bin/pmset", commandFingerprint: "0123456789abcdef")],
                                               processGroupID: 41, sessionID: 9, rootDeadlineNanoseconds: 10, cleanupDeadlineNanoseconds: 100)
        let owner = UUID()
        XCTAssertTrue(try XCTUnwrap(fixture.store.withTransaction { fixture.store.publishInitialContainmentReceipt(receipt, $0) }))
        let claimed = try XCTUnwrap(try XCTUnwrap(fixture.store.withTransaction { transaction in
            fixture.store.claimContainmentReceipt(token: receipt.token, owner: owner, now: 20, until: 30, transaction)
        }))
        let issued = try XCTUnwrap(claimed.markingTermSignalIssued(owner: owner, deadline: claimed.ownerDeadlineNanoseconds))
        XCTAssertTrue(try XCTUnwrap(fixture.store.withTransaction { fixture.store.advanceContainmentReceipt(expected: claimed, next: issued, $0) }))
        let reclaimed = try XCTUnwrap(try XCTUnwrap(fixture.store.withTransaction { transaction in
            fixture.store.claimContainmentReceipt(token: issued.token, owner: owner, now: 31, until: 40, transaction)
        }))
        XCTAssertEqual(reclaimed.ownerDeadlineNanoseconds, 40)
        let ambiguous = try XCTUnwrap(
            reclaimed.advancing(to: .ambiguous, owner: owner, deadline: 40)
        )
        XCTAssertTrue(try XCTUnwrap(fixture.store.withTransaction {
            fixture.store.advanceContainmentReceipt(expected: reclaimed, next: ambiguous, $0)
        }))
        let extinctionOwner = UUID()
        let observationOnly = try XCTUnwrap(try XCTUnwrap(fixture.store.withTransaction { transaction in
            fixture.store.claimContainmentReceipt(
                token: ambiguous.token,
                owner: extinctionOwner,
                now: 41,
                until: 50,
                transaction
            )
        }))
        XCTAssertEqual(observationOnly.phase, .ambiguous)
        XCTAssertEqual(observationOnly.cleanupOwnerToken, extinctionOwner)
        XCTAssertEqual(
            ContainedProcessCleanupMachine.next(
                receipt: observationOnly,
                owner: extinctionOwner,
                now: 41,
                observation: .liveExact
            ),
            .retainFence
        )
    }

    func testAdministratorOneShotSynchronouslyRetiresOnlyExactlyExtinctAmbiguousContainment() throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        let identity = ContainedProcessIdentity(
            pid: Int32.max - 1,
            startSeconds: 10,
            startMicroseconds: 1
        )
        let base = ContainedProcessReceipt(
            token: UUID(),
            executable: "/usr/bin/pmset",
            commandFingerprint: "0123456789abcdef",
            leader: identity,
            members: [
                .init(
                    identity: identity,
                    executable: "/usr/bin/pmset",
                    commandFingerprint: "0123456789abcdef"
                ),
            ],
            processGroupID: identity.pid,
            sessionID: Int32.max - 2,
            rootDeadlineNanoseconds: 10,
            cleanupDeadlineNanoseconds: 20
        )
        let priorOwner = UUID()
        let claimed = try XCTUnwrap(base.claimed(by: priorOwner, until: 30))
        let ambiguous = try XCTUnwrap(
            claimed.advancing(to: .ambiguous, owner: priorOwner, deadline: 30)
        )
        XCTAssertTrue(try XCTUnwrap(fixture.store.withTransaction {
            fixture.store.publishInitialContainmentReceipt(ambiguous, $0)
        }))

        XCTAssertEqual(
            fixture.coordinator.recover(intent: .install, allowReconnect: false),
            .pristineIdle
        )
        XCTAssertEqual(fixture.store.containmentReceiptRecord(), .absent)
        XCTAssertEqual(fixture.power.setCalls, [])
    }

    private func installDetachedRecoveryRequiredContainment(in fixture: Fixture) throws {
        let identity = ContainedProcessIdentity(
            pid: Int32.max - 1,
            startSeconds: 10,
            startMicroseconds: 1
        )
        let priorOwner = UUID()
        let base = ContainedProcessReceipt(
            token: UUID(),
            executable: "/usr/bin/pmset",
            commandFingerprint: "0123456789abcdef",
            leader: identity,
            members: [.init(identity: identity, executable: "/usr/bin/pmset", commandFingerprint: "0123456789abcdef")],
            processGroupID: identity.pid,
            sessionID: Int32.max - 2,
            rootDeadlineNanoseconds: 10,
            cleanupDeadlineNanoseconds: 20
        )
        let claimed = try XCTUnwrap(base.claimed(by: priorOwner, until: 30))
        let receipt = try XCTUnwrap(claimed.advancing(to: .ambiguous, owner: priorOwner, deadline: 30))
        XCTAssertTrue(try XCTUnwrap(fixture.store.withTransaction {
            fixture.store.publishInitialContainmentReceipt(receipt, $0)
        }))
        XCTAssertTrue(try XCTUnwrap(fixture.store.withTransaction {
            fixture.store.markRecoveryRequired("containment-pending", $0).isVerified
        }))
    }

    func testSynchronousDetachedRecoveryPersistsReapThenRequiresFreshExtinction() throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        try installDetachedRecoveryRequiredContainment(in: fixture)
        var observations = 0
        var reaps = 0
        XCTAssertTrue(RecoveryCoordinator.reconcileExtinctExpiredContainment(
            store: fixture.store,
            clock: { 40 },
            cleanupStep: { receipt, _, _ in
                observations += 1
                if observations == 1 { return .reapLeader }
                XCTAssertTrue(receipt.leaderReaped)
                return .extinguished
            },
            reapLeader: { attempted in
                reaps += 1
                XCTAssertEqual(attempted.reapAttemptCount, 1)
                XCTAssertEqual(fixture.store.containmentReceiptRecord(), .valid(attempted))
                return .reaped
            }
        ))
        XCTAssertEqual(observations, 2)
        XCTAssertEqual(reaps, 1)
        XCTAssertEqual(fixture.store.containmentReceiptRecord(), .absent)
        XCTAssertEqual(fixture.store.proof()?.reason, "containment-extinguished-explicit-recovery-required")
        XCTAssertEqual(fixture.power.setCalls, [])
    }

    func testRollbackTickRechecksDelayedChildWithoutRepeatingThePowerCommand() throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        let state = try seedFinishedRollback(in: fixture, previousBoot: false, interruptedWrites: false)
        try installDetachedRecoveryRequiredContainment(in: fixture)
        let initial = fixture.store.containmentReceiptRecord()
        // A delayed observation never authorizes a signal. Startup and
        // uncertain inventories leave the original claim untouched.
        fixture.coordinator.verifyTerminalContainment(store: fixture.store, observe: { _ in .exitedDirectChildExact })
        XCTAssertEqual(fixture.store.containmentReceiptRecord(), initial)
        for evidence in [ContainedProcessCleanupMachine.Observation.liveExact, .incompleteInventory,
                         .memberReusedOrUnknown, .groupOrSessionMismatch] {
            fixture.coordinator.verifyTerminalContainment(
                store: fixture.store, allowExitedChildReap: true, observe: { _ in evidence }
            )
            XCTAssertEqual(fixture.store.containmentReceiptRecord(), initial)
        }
        // The first observation sees an exited child. The independent fresh
        // kernel observations see this fixture's impossible PID as gone.
        fixture.coordinator.verifyTerminalContainment(
            store: fixture.store, allowExitedChildReap: true, observe: { _ in .exitedDirectChildExact }
        )
        XCTAssertEqual(fixture.store.containmentReceiptRecord(), .absent)
        XCTAssertEqual(fixture.store.appliedRecord(), .privateAuthority(state))
        XCTAssertEqual(fixture.coordinator.recover(intent: .startup, allowReconnect: true),
                       .terminalIdle(state.sessionID, "startup-recovery"))
        XCTAssertTrue(fixture.waitForStatusProjectionDrain())
        XCTAssertEqual(fixture.store.appliedRecord(), .missing)
        XCTAssertEqual(fixture.power.setCalls, [])
    }

    func testDelayedChildCannotClaimAfterTerminalSessionChangesDuringObservation() throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        let state = try seedFinishedRollback(in: fixture, previousBoot: false, interruptedWrites: false)
        try installDetachedRecoveryRequiredContainment(in: fixture)
        let initial = fixture.store.containmentReceiptRecord()
        var observed = false
        fixture.coordinator.verifyTerminalContainment(
            store: fixture.store, allowExitedChildReap: true, observe: { _ in
                observed = true
                XCTAssertTrue(fixture.record(UUID(), in: RecoveryAuthorityStore.terminalBasename))
                return .exitedDirectChildExact
            }
        )
        XCTAssertTrue(observed)
        XCTAssertEqual(fixture.store.containmentReceiptRecord(), initial)
        XCTAssertEqual(fixture.store.appliedRecord(), .privateAuthority(state))
        XCTAssertEqual(fixture.power.setCalls, [])
    }

    func testSynchronousDetachedRecoveryKeepsFenceWithoutFreshExtinction() throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        try installDetachedRecoveryRequiredContainment(in: fixture)
        var observations = 0
        XCTAssertFalse(RecoveryCoordinator.reconcileExtinctExpiredContainment(
            store: fixture.store,
            clock: { 40 },
            cleanupStep: { _, _, _ in
                observations += 1
                return observations == 1 ? .reapLeader : .retainFence
            },
            reapLeader: { _ in .reaped }
        ))
        guard case let .valid(retained) = fixture.store.containmentReceiptRecord() else {
            return XCTFail("A successful reap alone removed the containment fence")
        }
        XCTAssertTrue(retained.leaderReaped)
        XCTAssertEqual(fixture.store.proof()?.reason, "containment-pending")
        XCTAssertEqual(fixture.power.setCalls, [])
    }

    func testSynchronousDetachedRecoveryRetainsECHILDWithoutClaimingExtinction() throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        try installDetachedRecoveryRequiredContainment(in: fixture)
        var observations = 0
        XCTAssertFalse(RecoveryCoordinator.reconcileExtinctExpiredContainment(
            store: fixture.store,
            clock: { 40 },
            cleanupStep: { _, _, _ in observations += 1; return .reapLeader },
            reapLeader: { _ in .echild }
        ))
        XCTAssertEqual(observations, 1)
        guard case let .valid(retained) = fixture.store.containmentReceiptRecord() else {
            return XCTFail("ECHILD removed the containment fence")
        }
        XCTAssertFalse(retained.leaderReaped)
        XCTAssertEqual(retained.reapAttemptCount, 1)
        XCTAssertEqual(fixture.power.setCalls, [])
    }

    func testDetachedTransitionPendingProofParserRequiresExactSessionShape() throws {
        let terminal = UUID()
        let validTerminal = try XCTUnwrap(RecoveryProof.detachedTransitionPending(
            .terminal,
            terminalSession: terminal
        ))
        XCTAssertEqual(RecoveryProof.parse(validTerminal.payload), validTerminal)

        for disposition in [
            RecoveryProof.DetachedTransitionDisposition.pristine,
            .migrated,
            .detached,
        ] {
            let valid = try XCTUnwrap(RecoveryProof.detachedTransitionPending(disposition))
            XCTAssertEqual(RecoveryProof.parse(valid.payload), valid)
            XCTAssertNil(RecoveryProof.parse(valid.payload.replacingOccurrences(of: "session=none", with: "session=garbage")))
            XCTAssertNil(RecoveryProof.parse(valid.payload.replacingOccurrences(of: "session=none", with: "session=\(terminal.uuidString.lowercased())")))
        }
        XCTAssertNil(RecoveryProof.parse(validTerminal.payload.replacingOccurrences(of: "session=\(terminal.uuidString.lowercased())", with: "session=none")))
        XCTAssertNil(RecoveryProof.parse(validTerminal.payload.replacingOccurrences(of: "session=\(terminal.uuidString.lowercased())", with: "session=garbage")))
    }

    func testRecoveryListenerRetiresExactContainmentThenPerformsDetachedRestore() throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        try installDetachedRecoveryRequiredContainment(in: fixture)

        let timerStarts = IntegerBox()
        let projected = StatusProjectionTaskBox()

        let authority = HelperSessionAuthority(
            configuration: fixture.configuration,
            power: fixture.power,
            recoveryStoreFactory: { _ in fixture.store },
            statusProjectionWriter: { task, _ in
                projected.append(task)
                return fixture.statusWriteOutcome(task: task)
            },
            peerIsLive: { _ in true },
            bootIdentity: { Self.boot },
            timerStarter: { _ in timerStarts.increment(); return NSObject() },
            recoveryCoordinatorFactory: { fixture.coordinator }
        )
        XCTAssertEqual(authority.prepareBeforeListening(), .recoveryListenerOnly)

        var peer = ls_peer_identity_t()
        XCTAssertTrue(ls_peer_identity_for_current_process(&peer))
        let restored = authority.handle(
            connection: 1,
            peer: peer,
            operation: UInt32(LS_OPERATION_RESTORE.rawValue),
            sessionID: UUID(uuidString: "00000000-0000-0000-0000-000000000000")!
        )

        XCTAssertEqual(restored.result, 0)
        XCTAssertEqual(restored.state, 0)
        XCTAssertEqual(fixture.store.containmentReceiptRecord(), .absent)
        XCTAssertEqual(timerStarts.value, 1)
        XCTAssertTrue(fixture.waitForStatusProjectionDrain())
        XCTAssertEqual(fixture.store.statusProjectionTaskRecord(), .absent)
        XCTAssertEqual(projected.values.count, 1)
        XCTAssertEqual(projected.values.first?.state, "inactive")
        XCTAssertEqual(projected.values.first?.reason, "containment-extinguished-detached-safe-idle")
        XCTAssertNil(projected.values.first?.sessionID)
        let inactiveStatus = try String(contentsOfFile: fixture.configuration.statusPath, encoding: .utf8)
        XCTAssertTrue(inactiveStatus.hasPrefix("state=inactive\nreason=containment-extinguished-detached-safe-idle\nsession=none\n"))
        XCTAssertEqual(
            fixture.store.proofRecord(),
            .valid(.init(
                kind: .detachedSafeIdle,
                sessionID: nil,
                reason: "containment-extinguished-detached-safe-idle"
            ))
        )
        XCTAssertEqual(fixture.power.setCalls, [])

        // The same production authority entrypoint accepts BEGIN only after
        // detached RESTORE established its one normal reconciliation timer.
        let begin = authority.handle(
            connection: 2,
            peer: peer,
            operation: UInt32(LS_OPERATION_BEGIN.rawValue),
            sessionID: UUID()
        )
        XCTAssertEqual(begin.result, 0)
        XCTAssertEqual(timerStarts.value, 1)
        XCTAssertTrue(fixture.waitForStatusProjectionDrain())
        XCTAssertEqual(projected.values.count, 2)
        XCTAssertEqual(projected.values.last?.state, "active")
    }

    func testDetachedTransitionPendingRetriesAfterTimerRepairAcrossRelaunch() throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        try installDetachedRecoveryRequiredContainment(in: fixture)
        let failedTimerStarts = IntegerBox()
        let failed = HelperSessionAuthority(
            configuration: fixture.configuration,
            power: fixture.power,
            recoveryStoreFactory: { _ in fixture.store },
            peerIsLive: { _ in true },
            bootIdentity: { Self.boot },
            timerStarter: { _ in failedTimerStarts.increment(); return nil },
            recoveryCoordinatorFactory: { fixture.coordinator }
        )
        XCTAssertEqual(failed.prepareBeforeListening(), .recoveryListenerOnly)

        var peer = ls_peer_identity_t()
        XCTAssertTrue(ls_peer_identity_for_current_process(&peer))
        let zero = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
        let firstRestore = failed.handle(
            connection: 1,
            peer: peer,
            operation: UInt32(LS_OPERATION_RESTORE.rawValue),
            sessionID: zero
        )
        XCTAssertEqual(firstRestore.result, 75)
        XCTAssertEqual(firstRestore.state, 3)
        XCTAssertEqual(failedTimerStarts.value, 1)
        XCTAssertEqual(
            fixture.store.proofRecord(),
            .valid(try XCTUnwrap(RecoveryProof.detachedTransitionPending(.detached)))
        )
        XCTAssertEqual(fixture.power.setCalls, [])

        // A still-broken dependency is not a one-shot bypass. Every later
        // authenticated RESTORE stays fenced and leaves the same typed proof
        // in place until a normal reconciliation timer can actually start.
        let persistentFailure = failed.handle(
            connection: 2,
            peer: peer,
            operation: UInt32(LS_OPERATION_RESTORE.rawValue),
            sessionID: zero
        )
        XCTAssertEqual(persistentFailure.result, 75)
        XCTAssertEqual(persistentFailure.state, 3)
        XCTAssertEqual(failedTimerStarts.value, 2)
        XCTAssertEqual(
            fixture.store.proofRecord(),
            .valid(try XCTUnwrap(RecoveryProof.detachedTransitionPending(.detached)))
        )
        XCTAssertEqual(fixture.power.setCalls, [])

        let recoveredTimerStarts = IntegerBox()
        let relaunched = HelperSessionAuthority(
            configuration: fixture.configuration,
            power: fixture.power,
            recoveryStoreFactory: { _ in fixture.store },
            statusProjectionWriter: { task, _ in fixture.statusWriteOutcome(task: task) },
            peerIsLive: { _ in true },
            bootIdentity: { Self.boot },
            timerStarter: { _ in recoveredTimerStarts.increment(); return NSObject() },
            recoveryCoordinatorFactory: { fixture.coordinator }
        )
        XCTAssertEqual(relaunched.prepareBeforeListening(), .recoveryListenerOnly)

        // A relaunch may expose only the recovery listener from this typed
        // pending proof. It cannot BEGIN before the repaired detached RESTORE.
        let prematureBegin = relaunched.handle(
            connection: 3,
            peer: peer,
            operation: UInt32(LS_OPERATION_BEGIN.rawValue),
            sessionID: UUID()
        )
        XCTAssertEqual(prematureBegin.result, 75)
        XCTAssertEqual(recoveredTimerStarts.value, 0)
        XCTAssertEqual(fixture.power.setCalls, [])

        let secondRestore = relaunched.handle(
            connection: 4,
            peer: peer,
            operation: UInt32(LS_OPERATION_RESTORE.rawValue),
            sessionID: zero
        )
        XCTAssertEqual(secondRestore.result, 0)
        XCTAssertEqual(secondRestore.state, 0)
        XCTAssertEqual(recoveredTimerStarts.value, 1)
        XCTAssertTrue(fixture.waitForStatusProjectionDrain())
        XCTAssertEqual(fixture.store.statusProjectionTaskRecord(), .absent)
        let recoveredStatus = try String(contentsOfFile: fixture.configuration.statusPath, encoding: .utf8)
        XCTAssertTrue(recoveredStatus.hasPrefix(
            "state=inactive\nreason=containment-extinguished-detached-safe-idle\nsession=none\n"
        ))
        XCTAssertEqual(
            fixture.store.proofRecord(),
            .valid(.init(
                kind: .detachedSafeIdle,
                sessionID: nil,
                reason: "containment-extinguished-detached-safe-idle"
            ))
        )

        let begin = relaunched.handle(
            connection: 5,
            peer: peer,
            operation: UInt32(LS_OPERATION_BEGIN.rawValue),
            sessionID: UUID()
        )
        XCTAssertEqual(begin.result, 0)
        XCTAssertEqual(recoveredTimerStarts.value, 1)
    }

    func testDetachedTransitionPendingRetriesAfterProjectionRepair() throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        try installDetachedRecoveryRequiredContainment(in: fixture)
        try fixture.createPrivateFile(
            RecoveryAuthorityStore.statusProjectionBasename,
            bytes: "not-a-status-projection\n"
        )
        let timerStarts = IntegerBox()
        let authority = HelperSessionAuthority(
            configuration: fixture.configuration,
            power: fixture.power,
            recoveryStoreFactory: { _ in fixture.store },
            statusProjectionWriter: { task, _ in fixture.statusWriteOutcome(task: task) },
            peerIsLive: { _ in true },
            bootIdentity: { Self.boot },
            timerStarter: { _ in timerStarts.increment(); return NSObject() },
            recoveryCoordinatorFactory: { fixture.coordinator }
        )
        XCTAssertEqual(authority.prepareBeforeListening(), .recoveryListenerOnly)

        var peer = ls_peer_identity_t()
        XCTAssertTrue(ls_peer_identity_for_current_process(&peer))
        let zero = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
        let firstRestore = authority.handle(
            connection: 1,
            peer: peer,
            operation: UInt32(LS_OPERATION_RESTORE.rawValue),
            sessionID: zero
        )
        XCTAssertEqual(firstRestore.result, 75)
        XCTAssertEqual(firstRestore.state, 3)
        XCTAssertEqual(timerStarts.value, 1)
        XCTAssertEqual(
            fixture.store.proofRecord(),
            .valid(try XCTUnwrap(RecoveryProof.detachedTransitionPending(.detached)))
        )
        XCTAssertEqual(fixture.power.setCalls, [])

        let invalidTaskPath = fixture.sandbox.url
            .appendingPathComponent(RecoveryAuthorityStore.statusProjectionBasename)
            .path
        XCTAssertEqual(unlink(invalidTaskPath), 0)
        let secondRestore = authority.handle(
            connection: 2,
            peer: peer,
            operation: UInt32(LS_OPERATION_RESTORE.rawValue),
            sessionID: zero
        )
        XCTAssertEqual(secondRestore.result, 0)
        XCTAssertEqual(secondRestore.state, 0)
        XCTAssertEqual(timerStarts.value, 1)
        XCTAssertTrue(fixture.waitForStatusProjectionDrain())
        XCTAssertEqual(fixture.store.statusProjectionTaskRecord(), .absent)
        let recoveredStatus = try String(contentsOfFile: fixture.configuration.statusPath, encoding: .utf8)
        XCTAssertTrue(recoveredStatus.hasPrefix(
            "state=inactive\nreason=containment-extinguished-detached-safe-idle\nsession=none\n"
        ))
        XCTAssertEqual(fixture.power.setCalls, [])
    }

    func testDetachedTransitionPendingSurvivesFinalProofFailureAndRelaunch() throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        try installDetachedRecoveryRequiredContainment(in: fixture)

        let first = HelperSessionAuthority(
            configuration: fixture.configuration,
            power: fixture.power,
            recoveryStoreFactory: { _ in fixture.store },
            peerIsLive: { _ in true },
            bootIdentity: { Self.boot },
            timerStarter: { _ in nil },
            recoveryCoordinatorFactory: { fixture.coordinator }
        )
        XCTAssertEqual(first.prepareBeforeListening(), .recoveryListenerOnly)

        var peer = ls_peer_identity_t()
        XCTAssertTrue(ls_peer_identity_for_current_process(&peer))
        let zero = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
        XCTAssertEqual(first.handle(
            connection: 1,
            peer: peer,
            operation: UInt32(LS_OPERATION_RESTORE.rawValue),
            sessionID: zero
        ).result, 75)
        let pending = try XCTUnwrap(RecoveryProof.detachedTransitionPending(.detached))
        XCTAssertEqual(fixture.store.proofRecord(), .valid(pending))

        // The next RESTORE starts its normal timer and durably enqueues fresh
        // status, but the final safe-proof rename fails. This models the last
        // crash/write boundary: the typed fence must remain authoritative even
        // though the public projection can already say inactive.
        try fixture.activateFault(.proofPreRename)
        let faultedTimerStarts = IntegerBox()
        let faulted = HelperSessionAuthority(
            configuration: fixture.configuration,
            power: fixture.power,
            recoveryStoreFactory: { _ in fixture.store },
            statusProjectionWriter: { task, _ in fixture.statusWriteOutcome(task: task) },
            peerIsLive: { _ in true },
            bootIdentity: { Self.boot },
            timerStarter: { _ in faultedTimerStarts.increment(); return NSObject() },
            recoveryCoordinatorFactory: { fixture.coordinator }
        )
        XCTAssertEqual(faulted.prepareBeforeListening(), .recoveryListenerOnly)
        let failedFinalPublication = faulted.handle(
            connection: 2,
            peer: peer,
            operation: UInt32(LS_OPERATION_RESTORE.rawValue),
            sessionID: zero
        )
        XCTAssertEqual(failedFinalPublication.result, 75)
        XCTAssertEqual(failedFinalPublication.state, 3)
        XCTAssertEqual(faultedTimerStarts.value, 1)
        XCTAssertTrue(fixture.waitForStatusProjectionDrain())
        XCTAssertEqual(fixture.store.proofRecord(), .valid(pending))
        XCTAssertEqual(fixture.power.setCalls, [])

        // A new process must still start recovery-listener-only. Once the
        // proof publication dependency is repaired, authenticated RESTORE can
        // publish safe authority last and only then make BEGIN eligible.
        try fixture.activateStore(lockTimeout: 1)
        let relaunchedTimerStarts = IntegerBox()
        let relaunched = HelperSessionAuthority(
            configuration: fixture.configuration,
            power: fixture.power,
            recoveryStoreFactory: { _ in fixture.store },
            statusProjectionWriter: { task, _ in fixture.statusWriteOutcome(task: task) },
            peerIsLive: { _ in true },
            bootIdentity: { Self.boot },
            timerStarter: { _ in relaunchedTimerStarts.increment(); return NSObject() },
            recoveryCoordinatorFactory: { fixture.coordinator }
        )
        XCTAssertEqual(relaunched.prepareBeforeListening(), .recoveryListenerOnly)
        let restored = relaunched.handle(
            connection: 3,
            peer: peer,
            operation: UInt32(LS_OPERATION_RESTORE.rawValue),
            sessionID: zero
        )
        XCTAssertEqual(restored.result, 0)
        XCTAssertEqual(restored.state, 0)
        XCTAssertEqual(relaunchedTimerStarts.value, 1)
        XCTAssertTrue(fixture.waitForStatusProjectionDrain())
        XCTAssertEqual(
            fixture.store.proofRecord(),
            .valid(.init(
                kind: .detachedSafeIdle,
                sessionID: nil,
                reason: "containment-extinguished-detached-safe-idle"
            ))
        )
        XCTAssertEqual(fixture.power.setCalls, [])
    }

    func testDetachedTransitionPendingRetainsEveryOriginalAuthorityClass() throws {
        func exercise(
            _ disposition: RecoveryProof.DetachedTransitionDisposition,
            expectedKind: RecoveryProof.Kind
        ) throws {
            let fixture = try Fixture()
            defer { fixture.dispose() }
            let terminalSession = UUID()
            switch disposition {
            case .pristine:
                break
            case .migrated:
                XCTAssertTrue(fixture.publishProof(.init(
                    kind: .migrated,
                    sessionID: nil,
                    reason: "legacy-transition-fixture"
                )))
            case .detached:
                XCTAssertTrue(fixture.publishProof(.init(
                    kind: .detachedSafeIdle,
                    sessionID: nil,
                    reason: "containment-extinguished-detached-safe-idle"
                )))
            case .terminal:
                XCTAssertTrue(fixture.record(terminalSession, in: RecoveryAuthorityStore.terminalBasename))
                XCTAssertTrue(fixture.publishProof(.init(
                    kind: .terminal,
                    sessionID: terminalSession,
                    reason: "terminal-transition-fixture"
                )))
            }

            let failed = HelperSessionAuthority(
                configuration: fixture.configuration,
                power: fixture.power,
                recoveryStoreFactory: { _ in fixture.store },
                peerIsLive: { _ in true },
                bootIdentity: { Self.boot },
                timerStarter: { _ in nil },
                recoveryCoordinatorFactory: { fixture.coordinator }
            )
            var peer = ls_peer_identity_t()
            XCTAssertTrue(ls_peer_identity_for_current_process(&peer))
            let zero = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
            XCTAssertEqual(
                failed.handle(
                    connection: 1,
                    peer: peer,
                    operation: UInt32(LS_OPERATION_RESTORE.rawValue),
                    sessionID: zero
                ).result,
                75
            )
            XCTAssertEqual(
                fixture.store.proofRecord(),
                .valid(try XCTUnwrap(RecoveryProof.detachedTransitionPending(
                    disposition,
                    terminalSession: disposition == .terminal ? terminalSession : nil
                )))
            )

            let restarted = HelperSessionAuthority(
                configuration: fixture.configuration,
                power: fixture.power,
                recoveryStoreFactory: { _ in fixture.store },
                peerIsLive: { _ in true },
                bootIdentity: { Self.boot },
                timerStarter: { _ in NSObject() },
                recoveryCoordinatorFactory: { fixture.coordinator }
            )
            XCTAssertEqual(restarted.prepareBeforeListening(), .recoveryListenerOnly)
            let retried = restarted.handle(
                connection: 2,
                peer: peer,
                operation: UInt32(LS_OPERATION_RESTORE.rawValue),
                sessionID: zero
            )
            XCTAssertEqual(retried.result, 0)
            guard case let .valid(proof) = fixture.store.proofRecord() else {
                return XCTFail("retry must publish its original authority class")
            }
            XCTAssertEqual(proof.kind, expectedKind)
            XCTAssertEqual(proof.sessionID, disposition == .terminal ? terminalSession : nil)
        }

        try exercise(.pristine, expectedKind: .pristine)
        try exercise(.migrated, expectedKind: .migrated)
        try exercise(.detached, expectedKind: .detachedSafeIdle)
        try exercise(.terminal, expectedKind: .terminal)
    }

    func testOnlyTypedDetachedTransitionPendingCanRetryAndConflictsStayBlocked() throws {
        var peer = ls_peer_identity_t()
        XCTAssertTrue(ls_peer_identity_for_current_process(&peer))
        let zero = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))

        let generic = try Fixture()
        defer { generic.dispose() }
        XCTAssertTrue(generic.publishProof(.init(
            kind: .recoveryRequired,
            sessionID: nil,
            reason: "generic-recovery-required"
        )))
        let genericAuthority = HelperSessionAuthority(
            configuration: generic.configuration,
            power: generic.power,
            recoveryStoreFactory: { _ in generic.store },
            peerIsLive: { _ in true },
            bootIdentity: { Self.boot },
            timerStarter: { _ in NSObject() },
            recoveryCoordinatorFactory: { generic.coordinator }
        )
        XCTAssertEqual(genericAuthority.prepareBeforeListening(), .recoveryListenerOnly)
        XCTAssertEqual(genericAuthority.handle(
            connection: 1,
            peer: peer,
            operation: UInt32(LS_OPERATION_RESTORE.rawValue),
            sessionID: zero
        ).result, 75)
        XCTAssertEqual(genericAuthority.handle(
            connection: 2,
            peer: peer,
            operation: UInt32(LS_OPERATION_BEGIN.rawValue),
            sessionID: UUID()
        ).result, 75)
        XCTAssertEqual(generic.power.setCalls, [])

        let conflicting = try Fixture()
        defer { conflicting.dispose() }
        XCTAssertTrue(conflicting.publishProof(try XCTUnwrap(RecoveryProof.detachedTransitionPending(.detached))))
        XCTAssertTrue(conflicting.record(UUID(), in: RecoveryAuthorityStore.terminalBasename))
        let conflictingAuthority = HelperSessionAuthority(
            configuration: conflicting.configuration,
            power: conflicting.power,
            recoveryStoreFactory: { _ in conflicting.store },
            peerIsLive: { _ in true },
            bootIdentity: { Self.boot },
            timerStarter: { _ in NSObject() },
            recoveryCoordinatorFactory: { conflicting.coordinator }
        )
        XCTAssertEqual(conflictingAuthority.prepareBeforeListening(), .recoveryListenerOnly)
        XCTAssertEqual(conflictingAuthority.handle(
            connection: 1,
            peer: peer,
            operation: UInt32(LS_OPERATION_RESTORE.rawValue),
            sessionID: zero
        ).result, 75)
        XCTAssertEqual(conflictingAuthority.handle(
            connection: 2,
            peer: peer,
            operation: UInt32(LS_OPERATION_BEGIN.rawValue),
            sessionID: UUID()
        ).result, 75)
        XCTAssertEqual(conflicting.power.setCalls, [])
    }

    func testTimerlessPristineBeginDurablyProjectsRecoveryRequiredAndCannotMutatePower() throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        let projected = StatusProjectionTaskBox()
        let authority = HelperSessionAuthority(
            configuration: fixture.configuration,
            power: fixture.power,
            recoveryStoreFactory: { _ in fixture.store },
            statusProjectionWriter: { task, _ in
                projected.append(task)
                return fixture.statusWriteOutcome(task: task)
            },
            peerIsLive: { _ in true },
            bootIdentity: { Self.boot },
            timerStarter: { _ in XCTFail("BEGIN must not create a reconciliation timer"); return nil },
            recoveryCoordinatorFactory: { fixture.coordinator }
        )
        // Do not call prepareBeforeListening(): this reaches the production
        // BEGIN guard from a valid pristine proof with no timer token.
        var peer = ls_peer_identity_t()
        XCTAssertTrue(ls_peer_identity_for_current_process(&peer))
        let begin = authority.handle(
            connection: 1,
            peer: peer,
            operation: UInt32(LS_OPERATION_BEGIN.rawValue),
            sessionID: UUID()
        )

        XCTAssertEqual(begin.result, 75)
        XCTAssertEqual(begin.state, 3)
        XCTAssertEqual(
            fixture.store.proofRecord(),
            .valid(.init(kind: .recoveryRequired, sessionID: nil, reason: "reconciliation-timer-unavailable"))
        )
        XCTAssertTrue(fixture.waitForStatusProjectionDrain())
        XCTAssertEqual(fixture.store.statusProjectionTaskRecord(), .absent)
        XCTAssertEqual(projected.values.count, 1)
        XCTAssertEqual(projected.values.first?.state, "recovery-required")
        XCTAssertEqual(projected.values.first?.reason, "reconciliation-timer-unavailable")
        XCTAssertNil(projected.values.first?.sessionID)
        let recoveryStatus = try String(contentsOfFile: fixture.configuration.statusPath, encoding: .utf8)
        XCTAssertTrue(recoveryStatus.hasPrefix("state=recovery-required\nreason=reconciliation-timer-unavailable\nsession=none\n"))
        XCTAssertEqual(fixture.power.setCalls, [])
    }

    func testAdministratorOneShotSynchronouslyRetiresExactExpiredKillContainmentWithoutSecondMutation() throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        let identity = ContainedProcessIdentity(pid: Int32.max - 5, startSeconds: 10, startMicroseconds: 1)
        let receipt = ContainedProcessReceipt(
            token: UUID(), executable: "/usr/bin/pmset", commandFingerprint: "0123456789abcdef",
            leader: identity, members: [.init(identity: identity, executable: "/usr/bin/pmset", commandFingerprint: "0123456789abcdef")],
            processGroupID: identity.pid, sessionID: Int32.max - 6,
            rootDeadlineNanoseconds: 10, cleanupDeadlineNanoseconds: 20,
            phase: .kill, termSignalIssued: true, killSignalIssued: true,
            leaderReaped: false, reapAttemptCount: 3,
            cleanupOwnerToken: UUID(), ownerDeadlineNanoseconds: 30
        )
        XCTAssertTrue(try XCTUnwrap(fixture.store.withTransaction {
            fixture.store.publishInitialContainmentReceipt(receipt, $0)
        }))
        XCTAssertEqual(fixture.coordinator.recover(intent: .install, allowReconnect: false), .pristineIdle)
        XCTAssertEqual(fixture.store.containmentReceiptRecord(), .absent)
        XCTAssertEqual(fixture.power.setCalls, [])
    }

    func testAdministratorOneShotKeepsTerminalContainmentWhenOwnerIsNotExpired() throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        let identity = ContainedProcessIdentity(pid: Int32.max - 7, startSeconds: 10, startMicroseconds: 1)
        let receipt = ContainedProcessReceipt(
            token: UUID(), executable: "/usr/bin/pmset", commandFingerprint: "0123456789abcdef",
            leader: identity, members: [.init(identity: identity, executable: "/usr/bin/pmset", commandFingerprint: "0123456789abcdef")],
            processGroupID: identity.pid, sessionID: Int32.max - 8,
            rootDeadlineNanoseconds: 10, cleanupDeadlineNanoseconds: 20,
            phase: .term, termSignalIssued: false, killSignalIssued: false,
            leaderReaped: false, reapAttemptCount: 3,
            cleanupOwnerToken: UUID(), ownerDeadlineNanoseconds: .max
        )
        XCTAssertTrue(try XCTUnwrap(fixture.store.withTransaction {
            fixture.store.publishInitialContainmentReceipt(receipt, $0)
        }))
        XCTAssertEqual(
            fixture.coordinator.recover(intent: .install, allowReconnect: false),
            .recoveryRequired("containment-pending")
        )
        XCTAssertEqual(fixture.store.containmentReceiptRecord(), .valid(receipt))
        XCTAssertEqual(fixture.power.setCalls, [])
    }
    /// Exercises the production connected timer entrypoint.  It deliberately
    /// enters through BEGIN, privateAuthorityMatches and tickLocked rather
    /// than calling the recovery-budget helper directly.
    func testConnectedTickSpendsOwnedRecoveryBudgetOnceAndRestartFencesRearm() throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        let clock = IntegerBox()
        clock.set(100)
        var peer = ls_peer_identity_t()
        XCTAssertTrue(ls_peer_identity_for_current_process(&peer))
        let authority = HelperSessionAuthority(
            configuration: fixture.configuration,
            power: fixture.power,
            recoveryStoreFactory: { _ in fixture.store },
            monotonicNow: { TimeInterval(clock.value) },
            peerIsLive: { _ in true },
            bootIdentity: { Self.boot },
            timerStarter: { _ in NSObject() },
            recoveryCoordinatorFactory: { fixture.coordinator }
        )
        XCTAssertEqual(authority.prepareBeforeListening(), .ready)
        let session = UUID()
        XCTAssertEqual(authority.handle(connection: 1, peer: peer,
                                        operation: UInt32(LS_OPERATION_BEGIN.rawValue), sessionID: session).result, 0)
        fixture.power.setCalls.removeAll()

        // Connected, exact owned drift: `BEGIN` left AC sleep at zero and the
        // test changes only SleepDisabled. The first tick must reserve before
        // its one setter, verify native state, and spend the same budget.
        fixture.power.disabled = false
        fixture.power.ac = 0
        authority.reconcileForTesting()
        XCTAssertEqual(fixture.power.setCalls, ["sleep=1"])
        XCTAssertEqual(fixture.power.disabled, true)
        XCTAssertEqual(fixture.power.ac, 0)
        XCTAssertEqual(fixture.store.recoveryBudgetRecord(), .valid(.init(sessionID: session, phase: .spent)))
        XCTAssertTrue(try XCTUnwrap(fixture.store.privateLedger(RecoveryAuthorityStore.reservationBasename)).contains(session))
        switch fixture.store.statusProjectionTaskRecord() {
        case let .valid(task):
            XCTAssertEqual(task.state, "active")
            XCTAssertEqual(task.reason, "override-recovered")
        case .absent:
            // The dispatcher may have completed its asynchronous projection
            // before this assertion; either representation is truthful.
            let projected = try String(contentsOfFile: fixture.configuration.statusPath, encoding: .utf8)
            XCTAssertTrue(projected.contains("state=active\n"))
            XCTAssertTrue(projected.contains("reason=override-recovered\n"))
        case .invalid:
            XCTFail("connected recovery projection must remain durable or converge exactly")
        }
        XCTAssertEqual(authority.handle(connection: 1, peer: peer,
                                        operation: UInt32(LS_OPERATION_SNAPSHOT.rawValue), sessionID: session).state, 1)
        // A real helper restart ends the old process and therefore its
        // asynchronous projection worker. Drain that worker before creating
        // the in-process restart stand-in so the fixture preserves the same
        // process-lifetime boundary instead of manufacturing root-lock
        // contention between two helper generations.
        XCTAssertTrue(fixture.waitForStatusProjectionDrain())

        // Hydration accepts only the already-spent fence. It binds the same
        // durable authority while native state is intact, then a second drift
        // reaches the normal terminal path. It must not re-arm SleepDisabled;
        // it must restore the still-owned AC baseline and retire the spent
        // recovery budget with the generation.
        let restarted = HelperSessionAuthority(
            configuration: fixture.configuration,
            power: fixture.power,
            recoveryStoreFactory: { _ in fixture.store },
            monotonicNow: { TimeInterval(clock.value) },
            peerIsLive: { _ in true },
            bootIdentity: { Self.boot },
            timerStarter: { _ in NSObject() },
            recoveryCoordinatorFactory: { fixture.coordinator }
        )
        let preparation = restarted.prepareBeforeListening()
        XCTAssertEqual(
            preparation,
            .ready,
            "assessment=\(String(describing: restarted.lastPreparationAssessmentForTesting)) stage=\(restarted.lastPreparationStageForTesting)"
        )
        XCTAssertTrue(fixture.waitForStatusProjectionDrain())
        XCTAssertEqual(restarted.handle(connection: 2, peer: peer,
                                        operation: UInt32(LS_OPERATION_RECONNECT.rawValue), sessionID: session).result, 0)
        XCTAssertTrue(fixture.waitForStatusProjectionDrain())
        fixture.power.setCalls.removeAll()
        fixture.power.disabled = false
        for _ in 0..<3 {
            restarted.reconcileForTesting()
            if !fixture.power.setCalls.isEmpty { break }
            guard let retryAt = restarted.rollbackNextAttemptForTesting else { break }
            clock.set(Int(retryAt.rounded(.up)))
        }
        let terminal = restarted.handle(connection: 2, peer: peer,
                                        operation: UInt32(LS_OPERATION_SNAPSHOT.rawValue), sessionID: session)
        let diagnostic = "reason=\(terminal.reason) state=\(terminal.state) attempts=\(restarted.rollbackAttemptCountForTesting) next=\(String(describing: restarted.rollbackNextAttemptForTesting)) assessment=\(String(describing: restarted.lastRollbackAssessmentForTesting)) terminal=\(String(describing: fixture.store.privateLedger(RecoveryAuthorityStore.terminalBasename))) containment=\(fixture.store.containmentReceiptRecord()) proof=\(fixture.store.proofRecord()) applied=\(fixture.store.appliedRecord())"
        XCTAssertEqual(fixture.power.setCalls, ["ac=10"], diagnostic)
        XCTAssertEqual(terminal.state, 2, diagnostic)
        XCTAssertEqual(fixture.store.recoveryBudgetRecord(), .absent)
    }

    func testTransientPreTransactionLockContentionRevalidatesWithoutSpendingMutationRetry() throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        let clock = IntegerBox()
        clock.set(100)
        var peer = ls_peer_identity_t()
        XCTAssertTrue(ls_peer_identity_for_current_process(&peer))
        let authority = HelperSessionAuthority(
            configuration: fixture.configuration,
            power: fixture.power,
            recoveryStoreFactory: { _ in fixture.store },
            monotonicNow: { TimeInterval(clock.value) },
            peerIsLive: { _ in true },
            bootIdentity: { Self.boot },
            timerStarter: { _ in NSObject() },
            recoveryCoordinatorFactory: { fixture.coordinator }
        )
        XCTAssertEqual(authority.prepareBeforeListening(), .ready)
        let session = UUID()
        XCTAssertEqual(authority.handle(connection: 1, peer: peer,
                                        operation: UInt32(LS_OPERATION_BEGIN.rawValue), sessionID: session).result, 0)
        XCTAssertTrue(fixture.waitForStatusProjectionDrain())
        fixture.power.setCalls.removeAll()
        try fixture.activateStore(lockTimeout: 0)

        let lockPath = fixture.sandbox.url.appendingPathComponent(RootStateLock.authorizationBasename).path
        var heldLock = open(lockPath, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(heldLock, 0)
        defer {
            if heldLock >= 0 {
                _ = flock(heldLock, LOCK_UN)
                close(heldLock)
            }
        }
        XCTAssertEqual(flock(heldLock, LOCK_EX | LOCK_NB), 0)

        authority.reconcileForTesting()
        XCTAssertEqual(authority.rollbackAttemptCountForTesting, 1)
        XCTAssertEqual(authority.tickStoreAttemptCountForTesting, 1)
        XCTAssertEqual(authority.rollbackNextAttemptForTesting, 102)
        XCTAssertEqual(fixture.power.setCalls, [])

        XCTAssertEqual(flock(heldLock, LOCK_UN), 0)
        close(heldLock)
        heldLock = -1
        clock.set(102)
        authority.reconcileForTesting()

        XCTAssertEqual(authority.rollbackAttemptCountForTesting, 0)
        XCTAssertEqual(authority.tickStoreAttemptCountForTesting, 2)
        XCTAssertEqual(fixture.power.setCalls, [])
        XCTAssertEqual(fixture.store.recoveryBudgetRecord(), .absent)
        let snapshot = authority.handle(connection: 1, peer: peer,
                                        operation: UInt32(LS_OPERATION_SNAPSHOT.rawValue), sessionID: session)
        XCTAssertEqual(snapshot.result, 0)
        XCTAssertEqual(snapshot.state, 1)
        XCTAssertTrue(snapshot.sleepDisabled)
        XCTAssertEqual(snapshot.acSleepMinutes, 0)
    }

    func testMutationUncertaintyAbsorbsAnEarlierPreTransactionRetry() throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        let clock = IntegerBox()
        clock.set(100)
        var peer = ls_peer_identity_t()
        XCTAssertTrue(ls_peer_identity_for_current_process(&peer))
        let authority = HelperSessionAuthority(
            configuration: fixture.configuration,
            power: fixture.power,
            recoveryStoreFactory: { _ in fixture.store },
            monotonicNow: { TimeInterval(clock.value) },
            peerIsLive: { _ in true },
            bootIdentity: { Self.boot },
            timerStarter: { _ in NSObject() },
            recoveryCoordinatorFactory: { fixture.coordinator }
        )
        XCTAssertEqual(authority.prepareBeforeListening(), .ready)
        let session = UUID()
        XCTAssertEqual(authority.handle(connection: 1, peer: peer,
                                        operation: UInt32(LS_OPERATION_BEGIN.rawValue), sessionID: session).result, 0)
        XCTAssertTrue(fixture.waitForStatusProjectionDrain())
        fixture.power.setCalls.removeAll()
        try fixture.activateStore(lockTimeout: 0)

        let lockPath = fixture.sandbox.url.appendingPathComponent(RootStateLock.authorizationBasename).path
        let heldLock = open(lockPath, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(heldLock, 0)
        defer { close(heldLock) }
        XCTAssertEqual(flock(heldLock, LOCK_EX | LOCK_NB), 0)
        authority.reconcileForTesting()
        XCTAssertEqual(authority.rollbackAttemptCountForTesting, 1)
        XCTAssertEqual(flock(heldLock, LOCK_UN), 0)

        // A due snapshot may re-enter while only a no-mutation retry is latched.
        // It discovers unsafe native state; its first restore
        // setter then fails before a postcondition can prove whether mutation
        // happened. That stronger classification must permanently absorb the
        // earlier pre-transaction lock miss.
        clock.set(102)
        fixture.power.source = .battery
        fixture.power.throwBeforeSleepMutation = true
        XCTAssertEqual(authority.handle(connection: 1, peer: peer,
                                        operation: UInt32(LS_OPERATION_SNAPSHOT.rawValue), sessionID: session).result, 75)
        XCTAssertEqual(authority.rollbackAttemptCountForTesting, 2)
        XCTAssertEqual(authority.rollbackNextAttemptForTesting, 106)
        XCTAssertEqual(fixture.power.setCalls, ["sleep=0"])

        clock.set(106)
        XCTAssertEqual(authority.handle(connection: 1, peer: peer,
                                        operation: UInt32(LS_OPERATION_SNAPSHOT.rawValue), sessionID: session).result, 75)
        XCTAssertEqual(authority.rollbackAttemptCountForTesting, 3)
        XCTAssertEqual(fixture.power.setCalls, ["sleep=0"],
                       "a snapshot must never re-enter an unproved setter")
        authority.reconcileForTesting()
        XCTAssertEqual(fixture.power.setCalls, ["sleep=0"],
                       "a tick must preserve the same no-second-setter fence")
    }

    // A stopped pmset, a terminal lease from an earlier boot and two abandoned
    // claim writes were observed together after an interrupted restoration.
    func testRestartFinishesAlreadyRestoredSessionWithoutUserRepair() throws {
        for previousBoot in [false, true] {
            for interruptedWrites in [false, true] {
                let fixture = try Fixture()
                defer { fixture.dispose() }
                let state = try seedFinishedRollback(in: fixture, previousBoot: previousBoot,
                                                     interruptedWrites: interruptedWrites)
                let timer = SessionReconciliationTimer(handler: {})
                let authority = HelperSessionAuthority(
                    configuration: fixture.configuration, power: fixture.power,
                    recoveryStoreFactory: { _ in fixture.store },
                    statusProjectionWriter: { task, _ in fixture.statusWriteOutcome(task: task) },
                    peerIsLive: { _ in true }, bootIdentity: { Self.boot },
                    timerStarter: { _ in timer }, recoveryCoordinatorFactory: { fixture.coordinator }
                )
                guard authority.prepareBeforeListening() == .ready else {
                    XCTFail("previousBoot=\(previousBoot) interruptedWrites=\(interruptedWrites) assessment=\(String(describing: authority.lastPreparationAssessmentForTesting))")
                    continue
                }
                XCTAssertTrue(fixture.waitForStatusProjectionDrain())
                XCTAssertEqual(fixture.store.appliedRecord(), .missing)
                XCTAssertEqual(fixture.store.proof()?.sessionID, state.sessionID)
                XCTAssertEqual(fixture.store.proof()?.kind, .terminal)
                XCTAssertEqual(fixture.power.setCalls, [])
                XCTAssertTrue(fixture.store.authorityRootInventoryIsSafe)
                XCTAssertFalse(timer.monitoring)
                XCTAssertTrue(try fixture.readBytes("helper-status").hasPrefix("state=terminal\n"))
                let replay = authority.handle(connection: 1, operation: UInt32(LS_OPERATION_BEGIN.rawValue),
                                              sessionID: state.sessionID, powerPolicy: .all)
                XCTAssertNotEqual(replay.result, 0)
                XCTAssertEqual(fixture.power.setCalls, [])
                XCTAssertTrue(fixture.waitForStatusProjectionDrain())
                let fresh = UUID()
                let start = authority.handle(connection: 2, operation: UInt32(LS_OPERATION_BEGIN.rawValue),
                                             sessionID: fresh, powerPolicy: .all)
                XCTAssertEqual(start.result, 0, start.reason)
                XCTAssertTrue(timer.monitoring)
                XCTAssertEqual(fixture.power.setCalls, ["sleep=1"])
                let end = authority.handle(connection: 2, operation: UInt32(LS_OPERATION_END.rawValue), sessionID: fresh)
                XCTAssertEqual(end.result, 0, end.reason)
                XCTAssertFalse(timer.monitoring)
                XCTAssertEqual(fixture.power.setCalls, ["sleep=1", "sleep=0"])
                XCTAssertTrue(fixture.waitForStatusProjectionDrain())
            }
        }
    }

    func testTerminalRestartRejectsUncertainEvidenceOrChangedSleepWithoutSecondSetter() throws {
        enum Conflict: CaseIterable { case ac, battery, disabled, ledger, foreign, malformed, budget, proof, receipt }
        for conflict in Conflict.allCases {
            let fixture = try Fixture()
            defer { fixture.dispose() }
            let state = try seedFinishedRollback(in: fixture)
            switch conflict {
            case .ac: fixture.power.ac = 1
            case .battery: fixture.power.battery = 1
            case .disabled: fixture.power.disabled = true
            case .ledger: XCTAssertTrue(fixture.record(UUID(), in: RecoveryAuthorityStore.terminalBasename))
            case .foreign: try fixture.createPrivateFile("unknown-artifact", bytes: "preserve")
            case .malformed: try fixture.createPrivateFile(".contained-process-receipt.new.WRONG", bytes: "x")
            case .budget: try fixture.createPrivateFile(RecoveryAuthorityStore.recoveryBudgetBasename, bytes: "x")
            case .proof: try fixture.replacePrivateFile(RecoveryAuthorityStore.proofBasename, payload: "x")
            case .receipt: try fixture.createPrivateFile(RecoveryAuthorityStore.containmentReceiptBasename, bytes: "x")
            }
            guard case .recoveryRequired = fixture.coordinator.recover(intent: .startup, allowReconnect: true)
            else { XCTFail("unsafe promotion \(conflict)"); continue }
            XCTAssertEqual(fixture.store.appliedRecord(), .privateAuthority(state), "\(conflict)")
            XCTAssertEqual(fixture.power.setCalls, [], "\(conflict)")
            XCTAssertFalse(fixture.store.authorityRootInventoryIsSafe, "orphan evidence was removed for \(conflict)")
        }
    }

    func testTerminalCleanupDoesNotRequireReconnectBudgetOrDestroyProofOnStatusFailure() throws {
        for budget in [nil, RecoveryBudgetState.Phase.reserved, .spent] {
            let fixture = try Fixture()
            defer { fixture.dispose() }
            let state = try seedFinishedRollback(in: fixture, interruptedWrites: false)
            XCTAssertTrue(fixture.record(state.sessionID, in: RecoveryAuthorityStore.reservationBasename))
            if let budget {
                try fixture.createPrivateFile(RecoveryAuthorityStore.recoveryBudgetBasename,
                                              bytes: RecoveryBudgetState(sessionID: state.sessionID, phase: budget).payload)
            }
            try fixture.createPrivateFile(RecoveryAuthorityStore.statusProjectionBasename, bytes: "malformed\n")
            XCTAssertEqual(fixture.coordinator.recover(intent: .startup, allowReconnect: true),
                           .terminalIdle(state.sessionID, "startup-recovery"))
            XCTAssertEqual(fixture.store.statusProjectionTaskRecord(), .invalid)
            XCTAssertEqual(fixture.store.appliedRecord(), .missing)
            XCTAssertEqual(fixture.store.proof()?.kind, .terminal)
            XCTAssertEqual(fixture.store.proof()?.sessionID, state.sessionID)
            XCTAssertEqual(fixture.store.recoveryBudgetRecord(), .absent)
            XCTAssertEqual(fixture.power.setCalls, [])
        }
    }

    func testVerifiedTerminalIdleRetiresHistoricalSpentBudgetBeforeNextBegin() throws {
        for startBeforeResidue in [false, true] {
            let fixture = try Fixture()
            defer { fixture.dispose() }
            let authority = statusRestartAuthority(fixture)
            if startBeforeResidue {
                XCTAssertEqual(authority.prepareBeforeListening(), .ready)
                XCTAssertTrue(fixture.waitForStatusProjectionDrain())
            }
            let earlier = UUID()
            let latest = UUID()
            let proof = try seedBudgetHistory(in: fixture, earlier: earlier, latest: latest)
            let budget = RecoveryBudgetState(sessionID: earlier, phase: .spent)
            try fixture.createPrivateFile(RecoveryAuthorityStore.recoveryBudgetBasename, bytes: budget.payload)

            if startBeforeResidue {
                let restore = authority.handle(connection: 1, operation: UInt32(LS_OPERATION_RESTORE.rawValue),
                                               sessionID: UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)))
                XCTAssertEqual(restore.result, 0, restore.reason)
                XCTAssertEqual(restore.sessionID, latest)
            } else {
                XCTAssertEqual(authority.prepareBeforeListening(), .ready)
            }
            XCTAssertTrue(fixture.waitForStatusProjectionDrain())
            XCTAssertEqual(fixture.store.recoveryBudgetRecord(), .absent)
            XCTAssertEqual(fixture.store.proofRecord(), .valid(proof))
            XCTAssertEqual(fixture.store.privateLedger(RecoveryAuthorityStore.terminalBasename), [earlier, latest])
            XCTAssertEqual(fixture.store.privateLedger(RecoveryAuthorityStore.reservationBasename), [earlier])
            XCTAssertEqual(fixture.power.setCalls, [])
            let session = UUID()
            let idle = authority.handle(connection: 2, operation: UInt32(LS_OPERATION_SNAPSHOT.rawValue), sessionID: session)
            XCTAssertEqual(idle.result, 0, idle.reason)
            XCTAssertEqual(idle.state, 0)
            let begin = authority.handle(connection: 2, operation: UInt32(LS_OPERATION_BEGIN.rawValue), sessionID: session)
            XCTAssertEqual(begin.result, 0, begin.reason)
            let active = authority.handle(connection: 2, operation: UInt32(LS_OPERATION_SNAPSHOT.rawValue), sessionID: session)
            XCTAssertEqual(active.result, 0, active.reason)
            XCTAssertEqual(active.state, 1)
            XCTAssertTrue(fixture.waitForStatusProjectionDrain())
        }
    }

    func testHistoricalBudgetCleanupResumesItsQuarantineAndPreservesUnprovedLeaves() throws {
        enum Boundary: CaseIterable { case interruptedRemoval, reserved, latest, missingTerminal, missingReservation }
        for boundary in Boundary.allCases {
            let fixture = try Fixture()
            defer { fixture.dispose() }
            let earlier = UUID()
            let latest = UUID()
            let proof = try seedBudgetHistory(
                in: fixture, earlier: earlier, latest: latest,
                recordsEarlierTerminal: boundary != .missingTerminal,
                recordsEarlierReservation: boundary != .missingReservation
            )
            let budget = RecoveryBudgetState(sessionID: boundary == .latest ? latest : earlier,
                                             phase: boundary == .reserved ? .reserved : .spent)
            if boundary == .latest { XCTAssertTrue(fixture.record(latest, in: RecoveryAuthorityStore.reservationBasename)) }
            let basename = RecoveryAuthorityStore.recoveryBudgetBasename
            let leaf = boundary == .interruptedRemoval
                ? try XCTUnwrap(VerifiedRootStateDirectory.quarantineBasename(for: basename))
                : basename
            try fixture.createPrivateFile(leaf, bytes: budget.payload)
            let authority = statusRestartAuthority(fixture)
            XCTAssertEqual(authority.prepareBeforeListening(), .ready)
            XCTAssertTrue(fixture.waitForStatusProjectionDrain())
            XCTAssertEqual(fixture.store.proofRecord(), .valid(proof))
            XCTAssertEqual(fixture.power.setCalls, [])
            let snapshot = authority.handle(connection: 1, operation: UInt32(LS_OPERATION_SNAPSHOT.rawValue), sessionID: UUID())
            if boundary == .interruptedRemoval {
                XCTAssertEqual(fixture.store.recoveryBudgetRecord(), .absent)
                XCTAssertEqual(snapshot.result, 0, snapshot.reason)
            } else {
                XCTAssertEqual(try fixture.readBytes(leaf), budget.payload, "\(boundary)")
                XCTAssertEqual(snapshot.reason, "idle-authority-unverified", "\(boundary)")
            }
        }
    }

    private func seedBudgetHistory(
        in fixture: Fixture, earlier: UUID, latest: UUID,
        recordsEarlierTerminal: Bool = true, recordsEarlierReservation: Bool = true
    ) throws -> RecoveryProof {
        if recordsEarlierTerminal { XCTAssertTrue(fixture.record(earlier, in: RecoveryAuthorityStore.terminalBasename)) }
        XCTAssertTrue(fixture.record(latest, in: RecoveryAuthorityStore.terminalBasename))
        if recordsEarlierReservation { XCTAssertTrue(fixture.record(earlier, in: RecoveryAuthorityStore.reservationBasename)) }
        let proof = RecoveryProof(kind: .terminal, sessionID: latest, reason: "user-end")
        XCTAssertTrue(fixture.publishProof(proof))
        return proof
    }

    func testRestartResumesExactPendingContainmentQuarantineWithoutPowerSetter() throws {
        enum Boundary: CaseIterable { case terminalWrite, rollbackFailure, withdrawnBegin }
        let quarantine = try XCTUnwrap(VerifiedRootStateDirectory.quarantineBasename(
            for: RecoveryAuthorityStore.containmentReceiptBasename
        ))
        for boundary in Boundary.allCases {
            let fixture = try Fixture()
            defer { fixture.dispose() }
            let (applied, receipt) = try seedPendingContainmentRemoval(in: fixture, terminal: boundary != .withdrawnBegin)
            if boundary == .rollbackFailure {
                XCTAssertTrue(fixture.publishProof(.init(kind: .recoveryRequired, sessionID: nil, reason: "containment-pending")))
            }
            try fixture.createPrivateFile(quarantine, bytes: receipt.storagePayload)
            let authority = statusRestartAuthority(fixture)
            XCTAssertEqual(authority.prepareBeforeListening(), .ready, "\(boundary)")
            XCTAssertTrue(fixture.waitForStatusProjectionDrain())
            XCTAssertEqual(fixture.store.appliedRecord(), .missing, "\(boundary)")
            XCTAssertEqual(fixture.store.containmentReceiptRecord(), .absent, "\(boundary)")
            XCTAssertEqual(fixture.store.evidenceState(for: quarantine), .absent, "\(boundary)")
            XCTAssertEqual(fixture.store.privateLedger(RecoveryAuthorityStore.terminalBasename), [applied.sessionID])
            XCTAssertEqual(fixture.store.proof()?.kind, .terminal, "\(boundary)")
            XCTAssertEqual(fixture.store.proof()?.sessionID, applied.sessionID)
            XCTAssertEqual(fixture.power.setCalls, [], "\(boundary)")
        }
    }

    func testPendingContainmentQuarantineRemainsFencedWithoutExactContextAndFreshProof() throws {
        enum Conflict: CaseIterable {
            case notExtinct, publicReceipt, duplicate, malformed, foreignLeaf, nativeDrift, wrongProof, changedReceipt, changedAuthority
        }
        let basename = RecoveryAuthorityStore.containmentReceiptBasename
        let quarantine = try XCTUnwrap(VerifiedRootStateDirectory.quarantineBasename(for: basename))
        for conflict in Conflict.allCases {
            var observations = 0
            var whileUnlocked: (() -> Void)?
            let fixture = try Fixture(pendingQuarantineIsExtinct: { _ in
                observations += 1
                whileUnlocked?()
                return conflict != .notExtinct
            })
            defer {
                whileUnlocked = nil
                fixture.dispose()
            }
            let (applied, receipt) = try seedPendingContainmentRemoval(in: fixture, terminal: true)
            let leaf = conflict == .publicReceipt ? basename : quarantine
            var expectedBytes = conflict == .malformed ? receipt.storagePayload + "extra\n" : receipt.storagePayload
            try fixture.createPrivateFile(leaf, bytes: expectedBytes)
            var expectedProof = fixture.store.proofRecord()
            switch conflict {
            case .notExtinct, .publicReceipt, .malformed:
                break
            case .duplicate:
                try fixture.createPrivateFile(basename, bytes: receipt.storagePayload)
            case .foreignLeaf:
                try fixture.createPrivateFile("unrecognized-recovery-leaf", bytes: "preserve")
            case .nativeDrift:
                fixture.power.battery = 16
            case .wrongProof, .changedAuthority:
                let wrong = RecoveryProof(kind: .terminal, sessionID: UUID(), reason: "unrelated")
                expectedProof = .valid(wrong)
                if conflict == .wrongProof {
                    XCTAssertTrue(fixture.publishProof(wrong))
                } else {
                    whileUnlocked = { XCTAssertTrue(fixture.publishProof(wrong)) }
                }
            case .changedReceipt:
                let replacement = receipt.storagePayload.replacingOccurrences(
                    of: receipt.token.uuidString.lowercased(), with: UUID().uuidString.lowercased()
                )
                expectedBytes = replacement
                whileUnlocked = {
                    do {
                        try fixture.replacePrivateFile(quarantine, payload: replacement)
                    } catch {
                        XCTFail("Could not replace quarantine at observation boundary: \(error)")
                    }
                }
            }
            XCTAssertEqual(fixture.coordinator.recover(intent: .startup, allowReconnect: true, hydrateStatusProjection: false),
                           .recoveryRequired("containment-pending"), "\(conflict)")
            let shouldObserve = conflict == .notExtinct || conflict == .changedReceipt || conflict == .changedAuthority
            XCTAssertEqual(observations, shouldObserve ? 1 : 0, "\(conflict)")
            XCTAssertEqual(try fixture.readBytes(leaf), expectedBytes, "\(conflict)")
            XCTAssertEqual(fixture.store.appliedRecord(), .privateAuthority(applied), "\(conflict)")
            XCTAssertEqual(fixture.store.proofRecord(), expectedProof, "\(conflict)")
            XCTAssertEqual(fixture.power.setCalls, [], "\(conflict)")
        }
    }

    private func seedPendingContainmentRemoval(
        in fixture: Fixture, terminal: Bool
    ) throws -> (AppliedState, ContainedProcessReceipt) {
        let state = AppliedState.currentAuthority(
            sessionID: UUID(), changedSleepDisabled: true,
            changedACSleep: true, originalACSleep: 10,
            changedBatterySleep: true, originalBatterySleep: 12, powerPolicy: .all,
            owner: .init(pid: 42, startSeconds: 4, startMicroseconds: 1, asid: 1, euid: getuid(), bootID: Self.boot),
            leaseExpiryMonotonic: 284017
        )
        fixture.power.battery = 12
        try fixture.installPrivateApplied(state)
        if terminal { XCTAssertTrue(fixture.record(state.sessionID, in: RecoveryAuthorityStore.terminalBasename)) }
        let leader = ContainedProcessIdentity(pid: Int32.max - 9, startSeconds: 10, startMicroseconds: 1)
        let member = ContainedProcessMember(identity: leader, executable: "/usr/bin/pmset", commandFingerprint: "0123456789abcdef")
        let receipt = ContainedProcessReceipt(
            token: UUID(), executable: member.executable, commandFingerprint: member.commandFingerprint,
            leader: leader, members: [member], processGroupID: leader.pid, sessionID: leader.pid - 1,
            rootDeadlineNanoseconds: 10, cleanupDeadlineNanoseconds: 20
        )
        return (state, receipt)
    }

    func testRestartVerifiesExtinctCommandAcrossBootAndInterruptedFinalRemoval() throws {
        enum Boundary: CaseIterable { case previousBoot, unexpired, closed, quarantine, duplicate }
        for boundary in Boundary.allCases {
            let fixture = try Fixture()
            defer { fixture.dispose() }
            let state = try seedFinishedRollback(in: fixture, previousBoot: boundary != .unexpired,
                                                 interruptedWrites: false)
            let identity = ContainedProcessIdentity(pid: Int32.max - 9, startSeconds: 10, startMicroseconds: 1)
            let owner = UUID()
            var receipt = ContainedProcessReceipt(
                token: UUID(), executable: "/usr/bin/pmset", commandFingerprint: "0123456789abcdef",
                leader: identity, members: [.init(identity: identity, executable: "/usr/bin/pmset", commandFingerprint: "0123456789abcdef")],
                processGroupID: identity.pid, sessionID: identity.pid - 1,
                rootDeadlineNanoseconds: 10, cleanupDeadlineNanoseconds: 20, phase: .ambiguous,
                cleanupOwnerToken: owner, ownerDeadlineNanoseconds: .max
            )
            if boundary != .previousBoot, boundary != .unexpired {
                receipt = try XCTUnwrap(receipt.markingKernelExtinctionVerified(owner: owner, deadline: .max)?
                    .advancing(to: .extinguished, owner: owner, deadline: .max))
            }
            let name = RecoveryAuthorityStore.containmentReceiptBasename
            let quarantine = try XCTUnwrap(VerifiedRootStateDirectory.quarantineBasename(for: name))
            if boundary != .quarantine { try fixture.createPrivateFile(name, bytes: receipt.storagePayload) }
            if boundary == .quarantine || boundary == .duplicate {
                try fixture.createPrivateFile(quarantine, bytes: receipt.storagePayload)
            }
            let result = fixture.coordinator.recover(intent: .startup, allowReconnect: true)
            if boundary == .unexpired || boundary == .duplicate {
                XCTAssertEqual(result, .recoveryRequired("containment-pending"))
                XCTAssertEqual(fixture.store.appliedRecord(), .privateAuthority(state))
                XCTAssertEqual(try fixture.readBytes(name), receipt.storagePayload)
            } else {
                XCTAssertEqual(result, .terminalIdle(state.sessionID, "startup-recovery"), "\(boundary)")
                XCTAssertEqual(fixture.store.containmentReceiptRecord(), .absent)
                XCTAssertEqual(fixture.store.appliedRecord(), .missing)
                XCTAssertTrue(fixture.waitForStatusProjectionDrain())
            }
            XCTAssertEqual(fixture.power.setCalls, [])
        }
    }

    @discardableResult
    private func seedFinishedRollback(in fixture: Fixture, previousBoot: Bool = true,
                                      interruptedWrites: Bool = true) throws -> AppliedState {
        let state = AppliedState.currentAuthority(
            sessionID: UUID(), changedSleepDisabled: true,
            changedACSleep: false, originalACSleep: 0,
            changedBatterySleep: false, originalBatterySleep: 0, powerPolicy: .all,
            owner: .init(pid: 42, startSeconds: 4, startMicroseconds: 1, asid: 1, euid: getuid(),
                         bootID: previousBoot ? "00000000-0000-4000-8000-000000000002" : Self.boot),
            leaseExpiryMonotonic: 284017
        )
        fixture.power.source = .battery
        fixture.power.ac = 0
        fixture.power.battery = 0
        fixture.power.disabled = false
        try fixture.installPrivateApplied(state)
        XCTAssertTrue(fixture.record(state.sessionID, in: RecoveryAuthorityStore.terminalBasename))
        XCTAssertTrue(fixture.publishProof(.containmentExtinguished))
        if interruptedWrites {
            let leader = ContainedProcessIdentity(pid: 4822, startSeconds: 10, startMicroseconds: 1)
            let receipt = ContainedProcessReceipt(
                token: UUID(), executable: "/usr/bin/pmset", commandFingerprint: "0123456789abcdef",
                leader: leader, members: [.init(identity: leader, executable: "/usr/bin/pmset", commandFingerprint: "0123456789abcdef")],
                processGroupID: leader.pid, sessionID: 638, rootDeadlineNanoseconds: 10, cleanupDeadlineNanoseconds: 20
            )
            for _ in 0..<2 {
                let owner = UUID()
                let orphan = try XCTUnwrap(receipt.claimed(by: owner, until: 30)?
                    .advancing(to: .ambiguous, owner: owner, deadline: 30))
                try fixture.createPrivateFile(".contained-process-receipt.new.\(UUID().uuidString.lowercased())",
                                              bytes: orphan.storagePayload)
            }
        }
        return state
    }

    func testExpiredSessionRestoreReconcilesExtinctContainmentWithoutAnotherPowerSetter() throws {
        try verifyExpiredSessionRestore(afterRelaunch: false)
    }

    func testRelaunchedAppRestoresExpiredSessionOnlyAfterTheFormerOwnerIsGone() throws {
        try verifyExpiredSessionRestore(afterRelaunch: true)
    }

    func testExpiredSessionFinishesOnTimerWhenRollbackIsProvedWithoutUserAction() throws {
        try verifyExpiredSessionRestore(afterRelaunch: false, automatic: true)
    }

    private func verifyExpiredSessionRestore(afterRelaunch: Bool, automatic: Bool = false) throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        let clock = IntegerBox()
        clock.set(100)
        var peer = ls_peer_identity_t()
        XCTAssertTrue(ls_peer_identity_for_current_process(&peer))
        var relaunchedPeer = peer
        relaunchedPeer.pid += 1
        relaunchedPeer.start_tvsec += 1
        let originalPID = peer.pid
        let originalPeerIsLive = IntegerBox()
        let originalPIDIsAbsent = IntegerBox()
        originalPeerIsLive.set(1)
        let authority = HelperSessionAuthority(
            configuration: fixture.configuration,
            power: fixture.power,
            recoveryStoreFactory: { _ in fixture.store },
            statusProjectionWriter: { task, _ in fixture.statusWriteOutcome(task: task) },
            monotonicNow: { TimeInterval(clock.value) },
            peerIsLive: { $0.pid != originalPID || originalPeerIsLive.value != 0 },
            peerPIDIsAbsent: { $0 == originalPID && originalPIDIsAbsent.value != 0 },
            bootIdentity: { Self.boot },
            timerStarter: { _ in NSObject() },
            recoveryCoordinatorFactory: { fixture.coordinator }
        )
        XCTAssertEqual(authority.prepareBeforeListening(), .ready)
        let originalSession = UUID()
        let beginOperation = UInt32(LS_OPERATION_BEGIN.rawValue)
        let restoreOperation = UInt32(LS_OPERATION_RESTORE.rawValue)
        let detachedSession = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
        fixture.power.battery = 12
        let started = authority.handle(connection: 1, peer: peer, operation: beginOperation,
                                       sessionID: originalSession, powerPolicy: .all)
        XCTAssertEqual(started.result, 0)
        XCTAssertTrue(fixture.waitForStatusProjectionDrain())
        try fixture.activateStore(lockTimeout: 0)
        fixture.power.setCalls.removeAll()

        let identity = ContainedProcessIdentity(pid: Int32.max - 9, startSeconds: 10, startMicroseconds: 1)
        let rootDeadline = UInt64(MonotonicClock.seconds() * 1_000_000_000)
        let cleanupDeadline = rootDeadline + 30_000_000_000
        let receipt = ContainedProcessReceipt(
            token: UUID(), executable: "/usr/bin/pmset", commandFingerprint: "0123456789abcdef",
            leader: identity, members: [.init(identity: identity, executable: "/usr/bin/pmset", commandFingerprint: "0123456789abcdef")],
            processGroupID: identity.pid, sessionID: identity.pid - 1,
            rootDeadlineNanoseconds: rootDeadline, cleanupDeadlineNanoseconds: cleanupDeadline,
            phase: .term, termSignalIssued: true,
            cleanupOwnerToken: UUID(), ownerDeadlineNanoseconds: cleanupDeadline
        )
        fixture.power.batterySetContainmentFailure = receipt
        clock.set(Int(started.expiryMonotonic) + 1)
        authority.reconcileForTesting()
        let rollbackSetters = ["sleep=0", "ac=10", "battery=12"]
        XCTAssertEqual(fixture.power.setCalls, rollbackSetters)
        XCTAssertEqual(fixture.store.proof()?.reason, "containment-pending")
        XCTAssertEqual(fixture.store.privateLedger(RecoveryAuthorityStore.terminalBasename)?.last, originalSession)
        XCTAssertTrue(fixture.waitForStatusProjectionDrain())
        // Stand in for the command runner's persisted handoff without spawning a real child.
        XCTAssertEqual(fixture.store.withTransaction { fixture.store.publishInitialContainmentReceipt(receipt, $0) }, true)
        let retainedApplied = fixture.store.appliedRecord()
        guard case .privateAuthority = retainedApplied else { return XCTFail("Expected the expired applied authority to remain") }

        let pending = authority.handle(connection: 2, peer: peer, operation: restoreOperation, sessionID: detachedSession)
        XCTAssertNotEqual(pending.result, 0)
        XCTAssertEqual(pending.reason, "containment-pending")
        XCTAssertEqual(pending.state, HelperControlReply.State.recoveryRequired.rawValue)
        XCTAssertEqual(pending.sessionID, originalSession)
        let pendingState = try XCTUnwrap(HelperControlReply.State(rawValue: pending.state))
        XCTAssertNoThrow(try RawHelperControlClient.validateRejectedReply(
            operation: restoreOperation, requestedSessionID: detachedSession, replySessionID: pending.sessionID,
            state: pendingState, expiryMonotonic: pending.expiryMonotonic
        ))
        XCTAssertEqual(fixture.store.containmentReceiptRecord(), .valid(receipt))
        XCTAssertEqual(fixture.store.appliedRecord(), retainedApplied)
        XCTAssertEqual(fixture.power.setCalls, rollbackSetters)

        let snapshotOperation = UInt32(LS_OPERATION_SNAPSHOT.rawValue)
        let requestedSession = UUID()
        let rejectedSnapshot = authority.handle(connection: 2, peer: peer, operation: snapshotOperation,
                                                sessionID: requestedSession)
        XCTAssertNotEqual(rejectedSnapshot.result, 0)
        XCTAssertEqual(rejectedSnapshot.sessionID, requestedSession)
        let rejectedSnapshotState = try XCTUnwrap(HelperControlReply.State(rawValue: rejectedSnapshot.state))
        XCTAssertNoThrow(try RawHelperControlClient.validateRejectedReply(
            operation: snapshotOperation, requestedSessionID: requestedSession, replySessionID: rejectedSnapshot.sessionID,
            state: rejectedSnapshotState, expiryMonotonic: rejectedSnapshot.expiryMonotonic
        ))

        XCTAssertTrue(RecoveryCoordinator.reconcileExtinctExpiredContainment(
            store: fixture.store, clock: { cleanupDeadline + 1 }, cleanupStep: { _, _, _ in .extinguished }
        ))
        XCTAssertEqual(fixture.store.containmentReceiptRecord(), .absent)
        fixture.power.battery = 7
        if automatic {
            clock.set(Int(try XCTUnwrap(authority.rollbackNextAttemptForTesting)) + 1)
            authority.reconcileForTesting()
            XCTAssertEqual(fixture.store.appliedRecord(), retainedApplied)
            XCTAssertEqual(fixture.power.setCalls, rollbackSetters)
            fixture.power.battery = 12
            clock.set(Int(try XCTUnwrap(authority.rollbackNextAttemptForTesting)) + 1)
            authority.reconcileForTesting()
            XCTAssertEqual(fixture.store.appliedRecord(), .missing)
            XCTAssertEqual(fixture.store.proof()?.sessionID, originalSession)
            XCTAssertEqual(fixture.store.proof()?.kind, .terminal)
            XCTAssertEqual(authority.rollbackAttemptCountForTesting, 0)
            XCTAssertEqual(fixture.power.setCalls, rollbackSetters)
            XCTAssertTrue(fixture.waitForStatusProjectionDrain())
            return
        }
        let conflict = authority.handle(connection: 3, peer: peer, operation: restoreOperation, sessionID: detachedSession)
        XCTAssertNotEqual(conflict.result, 0)
        XCTAssertEqual(conflict.state, HelperControlReply.State.recoveryRequired.rawValue)
        let conflictState = try XCTUnwrap(HelperControlReply.State(rawValue: conflict.state))
        XCTAssertNoThrow(try RawHelperControlClient.validateRejectedReply(
            operation: restoreOperation, requestedSessionID: detachedSession, replySessionID: conflict.sessionID,
            state: conflictState, expiryMonotonic: conflict.expiryMonotonic
        ))
        XCTAssertEqual(fixture.store.appliedRecord(), retainedApplied)
        XCTAssertEqual(fixture.power.setCalls, rollbackSetters)

        fixture.power.battery = 12
        let liveOwnerRejection = authority.handle(connection: 4, peer: relaunchedPeer, operation: restoreOperation,
                                                  sessionID: detachedSession)
        XCTAssertNotEqual(liveOwnerRejection.result, 0)
        XCTAssertEqual(fixture.store.appliedRecord(), retainedApplied)
        XCTAssertEqual(fixture.power.setCalls, rollbackSetters)

        let requestingPeer = afterRelaunch ? relaunchedPeer : peer
        if afterRelaunch {
            originalPeerIsLive.set(0)
            // A failed identity match can also mean the old PID was reused.
            let uncertainOwner = authority.handle(connection: 5, peer: requestingPeer, operation: restoreOperation,
                                                  sessionID: detachedSession)
            XCTAssertNotEqual(uncertainOwner.result, 0)
            XCTAssertEqual(uncertainOwner.state, HelperControlReply.State.recoveryRequired.rawValue)
            XCTAssertEqual(fixture.store.appliedRecord(), retainedApplied)
            XCTAssertEqual(fixture.power.setCalls, rollbackSetters)
            originalPIDIsAbsent.set(1)
        }
        let restored = authority.handle(connection: 6, peer: requestingPeer, operation: restoreOperation,
                                        sessionID: detachedSession)
        XCTAssertEqual(restored.result, 0)
        XCTAssertEqual(restored.state, HelperControlReply.State.terminal.rawValue)
        XCTAssertEqual(restored.sessionID, originalSession)
        let restoredState = try XCTUnwrap(HelperControlReply.State(rawValue: restored.state))
        XCTAssertNoThrow(try RawHelperControlClient.validateSuccessfulReply(
            operation: restoreOperation, requestedSessionID: detachedSession, replySessionID: restored.sessionID,
            state: restoredState, expiryMonotonic: restored.expiryMonotonic
        ))
        XCTAssertEqual(fixture.store.appliedRecord(), .missing)
        XCTAssertEqual(fixture.store.proof()?.kind, .terminal)
        XCTAssertEqual(fixture.power.setCalls, rollbackSetters)
        XCTAssertTrue(fixture.waitForStatusProjectionDrain())

        let nextSession = UUID()
        let next = authority.handle(connection: 7, peer: requestingPeer, operation: beginOperation,
                                    sessionID: nextSession, powerPolicy: .all)
        XCTAssertEqual(next.result, 0)
        XCTAssertEqual(next.state, HelperControlReply.State.active.rawValue)
        XCTAssertTrue(fixture.waitForStatusProjectionDrain())
        clock.set(clock.value + 1)
        let renewed = authority.handle(connection: 7, peer: requestingPeer, operation: UInt32(LS_OPERATION_RENEW.rawValue),
                                       sessionID: nextSession)
        XCTAssertEqual(renewed.result, 0)
        XCTAssertGreaterThan(renewed.expiryMonotonic, next.expiryMonotonic)
    }

    func testProjectionGenerationWatermarkSurvivesTaskRemoval() throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        let first = try XCTUnwrap(try XCTUnwrap(fixture.store.withTransaction { fixture.store.enqueueStatusProjection(state: "active", reason: "fixture-first", sessionID: nil, $0) }))
        XCTAssertTrue(try XCTUnwrap(fixture.store.withTransaction { fixture.store.removeStatusProjectionTask(expected: first, $0) }))
        let second = try XCTUnwrap(try XCTUnwrap(fixture.store.withTransaction { fixture.store.enqueueStatusProjection(state: "terminal", reason: "fixture-second", sessionID: nil, $0) }))
        XCTAssertGreaterThan(second.generation, first.generation)
    }

    func testDaemonRestartRetiresStatusPublicationTemporariesFromTerminalIdle() throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        let session = UUID()
        let proof = RecoveryProof(kind: .terminal, sessionID: session, reason: "user-end")
        XCTAssertTrue(fixture.record(session, in: RecoveryAuthorityStore.terminalBasename))
        XCTAssertTrue(fixture.publishProof(proof))
        let committedTask = try XCTUnwrap(try XCTUnwrap(fixture.store.withTransaction {
            fixture.store.enqueueStatusProjection(state: "terminal", reason: proof.reason, sessionID: session, $0)
        }))
        let taskTemp = statusPublicationTemporary(RecoveryAuthorityStore.statusProjectionBasename)
        let watermarkTemp = statusPublicationTemporary(RecoveryAuthorityStore.statusProjectionGenerationBasename)
        try fixture.createPrivateFile(taskTemp, bytes: "partial task")
        try fixture.createPrivateFile(watermarkTemp, bytes: "\(UInt64.max)\n")

        XCTAssertEqual(statusRestartAuthority(fixture).prepareBeforeListening(), .ready)
        XCTAssertTrue(fixture.waitForStatusProjectionDrain())
        XCTAssertEqual(fixture.store.evidenceState(for: taskTemp), .absent)
        XCTAssertEqual(fixture.store.evidenceState(for: watermarkTemp), .absent)
        XCTAssertTrue(fixture.store.authorityRootInventoryIsSafe)
        XCTAssertEqual(fixture.store.proofRecord(), .valid(proof))
        XCTAssertEqual(fixture.store.privateLedger(RecoveryAuthorityStore.terminalBasename), [session])
        XCTAssertEqual(fixture.store.appliedRecord(), .missing)
        XCTAssertEqual(try fixture.readBytes(RecoveryAuthorityStore.statusProjectionGenerationBasename), "\(committedTask.generation)\n")
        XCTAssertEqual(try fixture.readBytes("helper-status"), committedTask.statusPayload)
        XCTAssertEqual(fixture.power.setCalls, [])
    }

    func testDaemonRestartReconnectsWithAbandonedStatusPublicationTemporary() throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        var peer = ls_peer_identity_t()
        XCTAssertTrue(ls_peer_identity_for_current_process(&peer))
        let active = statusRestartAuthority(fixture)
        XCTAssertEqual(active.prepareBeforeListening(), .ready)
        let session = UUID()
        let begin = active.handle(connection: 1, peer: peer, operation: UInt32(LS_OPERATION_BEGIN.rawValue), sessionID: session)
        XCTAssertEqual(begin.result, 0, begin.reason)
        XCTAssertTrue(fixture.waitForStatusProjectionDrain())
        let applied = fixture.store.appliedRecord()
        let proof = fixture.store.proofRecord()
        let setters = fixture.power.setCalls
        let taskTemp = statusPublicationTemporary(RecoveryAuthorityStore.statusProjectionBasename)
        try fixture.createPrivateFile(taskTemp, bytes: "")

        let restarted = statusRestartAuthority(fixture)
        XCTAssertEqual(restarted.prepareBeforeListening(), .ready)
        XCTAssertTrue(fixture.waitForStatusProjectionDrain())
        let reconnect = restarted.handle(connection: 2, peer: peer, operation: UInt32(LS_OPERATION_RECONNECT.rawValue), sessionID: session)
        XCTAssertEqual(reconnect.result, 0, reconnect.reason)
        XCTAssertEqual(reconnect.expiryMonotonic, begin.expiryMonotonic)
        XCTAssertTrue(fixture.waitForStatusProjectionDrain())
        XCTAssertEqual(fixture.store.evidenceState(for: taskTemp), .absent)
        XCTAssertEqual(fixture.store.appliedRecord(), applied)
        XCTAssertEqual(fixture.store.proofRecord(), proof)
        XCTAssertEqual(fixture.power.setCalls, setters)
    }

    func testAbandonedStatusWriteDoesNotStrandOverrideAfterSourceChange() throws {
        for policy in [SessionPowerPolicy.pluggedInOnly, .batteryOnly] {
            let fixture = try Fixture()
            defer { fixture.dispose() }
            fixture.power.source = policy.pluggedIn ? .ac : .battery
            var peer = ls_peer_identity_t()
            XCTAssertTrue(ls_peer_identity_for_current_process(&peer))
            let session = UUID()
            let active = statusRestartAuthority(fixture)
            XCTAssertEqual(active.prepareBeforeListening(), .ready)
            let begin = active.handle(connection: 1, peer: peer, operation: UInt32(LS_OPERATION_BEGIN.rawValue),
                                      sessionID: session, powerPolicy: policy)
            XCTAssertEqual(begin.result, 0, begin.reason)
            XCTAssertTrue(fixture.waitForStatusProjectionDrain())
            let temp = statusPublicationTemporary(RecoveryAuthorityStore.statusProjectionGenerationBasename)
            try fixture.createPrivateFile(temp, bytes: "unfinished")
            fixture.power.source = policy.pluggedIn ? .battery : .ac
            let restart = statusRestartAuthority(fixture)
            XCTAssertEqual(restart.prepareBeforeListening(), .ready)
            XCTAssertTrue(fixture.waitForStatusProjectionDrain())
            XCTAssertEqual(fixture.power.disabled, false)
            XCTAssertEqual(fixture.power.ac, 10)
            XCTAssertEqual(fixture.power.battery, 10)
            XCTAssertEqual(fixture.store.appliedRecord(), .missing)
            XCTAssertEqual(fixture.store.privateLedger(RecoveryAuthorityStore.terminalBasename)?.last, session)
            XCTAssertEqual(fixture.store.evidenceState(for: temp), .absent)
        }
    }

    func testAbandonedStatusWriteResumesOnlyMatchingTerminalCleanup() throws {
        for matches in [false, true] {
            let fixture = try Fixture()
            defer { fixture.dispose() }
            let state = try seedFinishedRollback(in: fixture, interruptedWrites: false)
            let id = state.sessionID
            let proof = RecoveryProof(kind: .terminal, sessionID: id, reason: "user-end")
            XCTAssertTrue(fixture.publishProof(proof))
            let temp = statusPublicationTemporary(RecoveryAuthorityStore.statusProjectionBasename)
            try fixture.createPrivateFile(temp, bytes: "partial")
            fixture.power.ac = matches ? 0 : 9
            let outcome = fixture.coordinator.recover(intent: .startup, allowReconnect: true)
            XCTAssertTrue(fixture.waitForStatusProjectionDrain())
            if matches {
                XCTAssertEqual(outcome, .terminalIdle(id, "user-end"))
                XCTAssertEqual(fixture.store.appliedRecord(), .missing)
                XCTAssertEqual(fixture.store.evidenceState(for: temp), .absent)
            } else {
                XCTAssertEqual(outcome, .recoveryRequired("unsafe-authority-root-inventory"))
                XCTAssertEqual(fixture.store.appliedRecord(), .privateAuthority(state))
                XCTAssertEqual(try fixture.readBytes(temp), "partial")
            }
            XCTAssertEqual(fixture.store.proofRecord(), .valid(proof))
            XCTAssertEqual(fixture.power.setCalls, [])
        }
    }

    func testDaemonRestartPreservesStatusTemporariesWithConflictingEvidence() throws {
        enum Conflict: CaseIterable { case otherPublication, unknown, malformedName, unsafeMode, committedTask, watermark, proof, power }
        for conflict in Conflict.allCases {
            let fixture = try Fixture()
            defer { fixture.dispose() }
            let taskTemp = statusPublicationTemporary(RecoveryAuthorityStore.statusProjectionBasename)
            try fixture.createPrivateFile(taskTemp, bytes: "unpublished")
            let blockedLeaf: String?
            switch conflict {
            case .otherPublication:
                blockedLeaf = statusPublicationTemporary(RecoveryAuthorityStore.appliedBasename)
                try fixture.createPrivateFile(try XCTUnwrap(blockedLeaf), bytes: "unpublished authority")
            case .unknown:
                blockedLeaf = "unknown-authority-leaf"
                try fixture.createPrivateFile(try XCTUnwrap(blockedLeaf), bytes: "foreign")
            case .malformedName:
                blockedLeaf = ".status-projection-generation.new.invalid"
                try fixture.createPrivateFile(try XCTUnwrap(blockedLeaf), bytes: "unpublished generation")
            case .unsafeMode:
                blockedLeaf = statusPublicationTemporary(RecoveryAuthorityStore.statusProjectionGenerationBasename)
                try fixture.createLegacyFile(try XCTUnwrap(blockedLeaf), bytes: "2\n")
            case .committedTask:
                blockedLeaf = RecoveryAuthorityStore.statusProjectionBasename
                try fixture.createPrivateFile(try XCTUnwrap(blockedLeaf), bytes: "malformed committed task")
            case .watermark:
                blockedLeaf = RecoveryAuthorityStore.statusProjectionGenerationBasename
                try fixture.replacePrivateFile(try XCTUnwrap(blockedLeaf), payload: "unsafe watermark")
            case .proof:
                blockedLeaf = RecoveryAuthorityStore.proofBasename
                XCTAssertTrue(fixture.publishProof(.init(kind: .terminal, sessionID: UUID(), reason: "user-end")))
            case .power:
                blockedLeaf = nil
                fixture.power.disabled = true
            }
            let blockedBytes = try blockedLeaf.map(fixture.readBytes)
            let proof = fixture.store.proofRecord()
            XCTAssertEqual(fixture.coordinator.recover(intent: .startup, allowReconnect: true, hydrateStatusProjection: false),
                           .recoveryRequired("unsafe-authority-root-inventory"), "\(conflict)")
            XCTAssertEqual(try fixture.readBytes(taskTemp), "unpublished", "\(conflict)")
            XCTAssertEqual(try blockedLeaf.map(fixture.readBytes), blockedBytes, "\(conflict)")
            XCTAssertEqual(fixture.store.proofRecord(), proof, "\(conflict)")
            XCTAssertEqual(fixture.power.setCalls, [], "\(conflict)")
        }
    }

    private func statusPublicationTemporary(_ basename: String) -> String {
        ".\(basename).new.\(UUID().uuidString.lowercased())"
    }

    private func statusRestartAuthority(_ fixture: Fixture) -> HelperSessionAuthority {
        HelperSessionAuthority(
            configuration: fixture.configuration, power: fixture.power,
            recoveryStoreFactory: { _ in fixture.store },
            statusProjectionWriter: { task, _ in fixture.statusWriteOutcome(task: task) },
            monotonicNow: { 100 }, peerIsLive: { _ in true }, bootIdentity: { Self.boot },
            timerStarter: { _ in NSObject() }, recoveryCoordinatorFactory: { fixture.coordinator }
        )
    }

    func testCompletedProjectionQuarantineResumesAfterInterruptedAcknowledgement() throws {
        for recovery in ["startup", "prepare", "enqueue"] {
            let fixture = try Fixture()
            defer { fixture.dispose() }
            let task = try fixture.interruptCompletedProjectionRemoval()
            let quarantine = try XCTUnwrap(VerifiedRootStateDirectory.quarantineBasename(
                for: RecoveryAuthorityStore.statusProjectionBasename
            ))
            XCTAssertEqual(try fixture.readBytes(quarantine), task.payload)
            XCTAssertTrue(fixture.store.authorityRootInventoryIsSafe)
            let proof = fixture.store.proofRecord()
            let publicStatus = try fixture.readBytes("helper-status")
            switch recovery {
            case "startup":
                XCTAssertEqual(fixture.coordinator.recover(intent: .startup, allowReconnect: true), .pristineIdle)
                XCTAssertTrue(fixture.waitForStatusProjectionDrain())
            case "prepare":
                XCTAssertEqual(fixture.store.prepareAuthorityAfterWriterQuiescence(), .ready)
            default:
                let next = try XCTUnwrap(try XCTUnwrap(fixture.store.withTransaction {
                    fixture.store.enqueueStatusProjection(state: "terminal", reason: "fixture-successor", sessionID: nil, $0)
                }))
                XCTAssertGreaterThan(next.generation, task.generation)
                XCTAssertNotEqual(next.token, task.token)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.sandbox.url.appendingPathComponent(quarantine).path))
            XCTAssertEqual(try fixture.readBytes("helper-status"), publicStatus)
            XCTAssertEqual(fixture.store.proofRecord(), proof)
            XCTAssertEqual(fixture.power.setCalls, [])
        }
    }

    func testCompletedProjectionQuarantinePreservesMalformedForeignAndAmbiguousEvidence() throws {
        for fault in ["malformed", "mode", "symlink", "both", "watermark", "token", "session", "generation"] {
            let fixture = try Fixture()
            defer { fixture.dispose() }
            let task = try fixture.interruptCompletedProjectionRemoval()
            let quarantine = try XCTUnwrap(VerifiedRootStateDirectory.quarantineBasename(
                for: RecoveryAuthorityStore.statusProjectionBasename
            ))
            let path = fixture.sandbox.url.appendingPathComponent(quarantine).path
            switch fault {
            case "malformed":
                try fixture.createPrivateFile(quarantine, bytes: "interrupted-garbage\n")
            case "mode":
                XCTAssertEqual(chmod(path, 0o644), 0)
            case "symlink":
                let retained = fixture.sandbox.url.appendingPathComponent("foreign-target").path
                XCTAssertEqual(rename(path, retained), 0)
                XCTAssertEqual(symlink(retained, path), 0)
            case "both":
                try fixture.createPrivateFile(RecoveryAuthorityStore.statusProjectionBasename, bytes: task.payload)
            case "watermark":
                try fixture.createPrivateFile(RecoveryAuthorityStore.statusProjectionGenerationBasename, bytes: "\(task.generation + 1)\n")
            default:
                let foreign = try XCTUnwrap(StatusProjectionTask(
                    token: fault == "token" ? UUID() : task.token,
                    generation: fault == "generation" ? task.generation + 1 : task.generation,
                    state: task.state, reason: task.reason,
                    sessionID: fault == "session" ? UUID() : task.sessionID,
                    issuedEpoch: task.issuedEpoch, issuedMonotonicMillis: task.issuedMonotonicMillis,
                    bootID: task.bootID, deadlineNanoseconds: task.deadlineNanoseconds
                ))
                try fixture.createLegacyFile("helper-status", bytes: foreign.statusPayload)
            }
            let retainedBytes = try fixture.readBytes(quarantine)
            let status = try fixture.readBytes("helper-status")
            let proof = fixture.store.proofRecord()
            XCTAssertFalse(fixture.store.authorityRootInventoryIsSafe, fault)
            XCTAssertEqual(fixture.store.statusProjectionTaskRecord(), .invalid, fault)
            XCTAssertEqual(fixture.store.withTransaction {
                fixture.store.reconcileCompletedStatusProjectionRemoval($0)
            }, false, fault)
            XCTAssertNil(try XCTUnwrap(fixture.store.withTransaction {
                fixture.store.enqueueStatusProjection(state: "terminal", reason: "fixture-successor", sessionID: nil, $0)
            }), fault)
            XCTAssertEqual(try fixture.readBytes(quarantine), retainedBytes, fault)
            XCTAssertEqual(try fixture.readBytes("helper-status"), status, fault)
            XCTAssertEqual(fixture.store.proofRecord(), proof, fault)
            XCTAssertEqual(fixture.power.setCalls, [], fault)
        }
    }

    func testCompletedProjectionQuarantineRejectsHardlinkedMetadata() throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        _ = try fixture.interruptCompletedProjectionRemoval()
        let quarantine = try XCTUnwrap(VerifiedRootStateDirectory.quarantineBasename(
            for: RecoveryAuthorityStore.statusProjectionBasename
        ))
        var metadata = stat()
        XCTAssertEqual(lstat(fixture.sandbox.url.appendingPathComponent(quarantine).path, &metadata), 0)
        XCTAssertTrue(RecoveryAuthorityStore.regularTextMetadataIsAccepted(
            metadata, expectedOwnerUID: getuid(), maximumBytes: StatusProjectionTask.maximumBytes
        ))
        // The held sandbox denies link(2). Exercise the exact predicate called
        // by the production quarantine reader with only its link count changed.
        metadata.st_nlink = 2
        XCTAssertFalse(RecoveryAuthorityStore.regularTextMetadataIsAccepted(
            metadata, expectedOwnerUID: getuid(), maximumBytes: StatusProjectionTask.maximumBytes
        ))
        XCTAssertEqual(fixture.power.setCalls, [])
    }

    func testCompletedProjectionQuarantineRejectsReplacementAtRemovalBoundary() throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        let task = try fixture.interruptCompletedProjectionRemoval()
        let quarantine = try XCTUnwrap(VerifiedRootStateDirectory.quarantineBasename(
            for: RecoveryAuthorityStore.statusProjectionBasename
        ))
        let replacement = try XCTUnwrap(StatusProjectionTask(
            generation: task.generation, state: task.state, reason: task.reason,
            sessionID: task.sessionID, deadlineNanoseconds: task.deadlineNanoseconds
        ))
        try fixture.createPrivateFile("replacement", bytes: replacement.payload)
        let system = VerifiedRootStateDirectory.Operations.system
        try fixture.activateDirectoryOperations(.init(
            fileBarrier: system.fileBarrier, directoryEntryBarrier: system.directoryEntryBarrier,
            rename: system.rename, unlink: system.unlink,
            beforeQuarantineUnlink: { fd, name in
                if name == quarantine { XCTAssertEqual(renameat(fd, "replacement", fd, name), 0) }
            }
        ))
        XCTAssertEqual(fixture.store.withTransaction {
            fixture.store.reconcileCompletedStatusProjectionRemoval($0)
        }, false)
        XCTAssertEqual(try fixture.readBytes(quarantine), replacement.payload)
        XCTAssertEqual(try fixture.readBytes("helper-status"), task.statusPayload)
        XCTAssertEqual(fixture.power.setCalls, [])
    }

    /// Uses the production atomic writer against the owned fixture status file;
    /// it is intentionally source-only until the isolated XCTest gate reopens.
    func testStatusProjectionWriterSerializesNewGenerationBeforeOldRetry() throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        let old = try XCTUnwrap(StatusProjectionTask(generation: 3, state: "active", reason: "fixture-old",
                                                     sessionID: nil, issuedEpoch: 10, issuedMonotonicMillis: 10,
                                                     bootID: "fixture-boot", deadlineNanoseconds: 100))
        let new = try XCTUnwrap(StatusProjectionTask(generation: 4, state: "terminal", reason: "fixture-new",
                                                     sessionID: nil, issuedEpoch: 11, issuedMonotonicMillis: 11,
                                                     bootID: "fixture-boot", deadlineNanoseconds: 100))
        XCTAssertTrue(fixture.writeStatus(task: new))
        XCTAssertEqual(fixture.statusWriteOutcome(task: old), .staleNewer(new.generation))
        XCTAssertEqual(try String(contentsOfFile: fixture.configuration.statusPath, encoding: .utf8), new.statusPayload)
        XCTAssertEqual(fixture.power.setCalls, [])
    }

    func testStatusProjectionWriterRetainsMalformedPublicLeafAsUnsafe() throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        try fixture.createLegacyFile("helper-status", bytes: "state=active\n")
        let task = try XCTUnwrap(StatusProjectionTask(generation: 1, state: "active", reason: "fixture-malformed",
                                                      sessionID: nil, issuedEpoch: 10, issuedMonotonicMillis: 10,
                                                      bootID: "fixture-boot", deadlineNanoseconds: 100))
        XCTAssertEqual(fixture.statusWriteOutcome(task: task), .unsafeExisting)
        XCTAssertEqual(fixture.power.setCalls, [])
        XCTAssertEqual(fixture.store.appliedRecord(), .missing)
    }

    func testTerminalMigrationTaskReplacesOnlyMatchingShippedV4InactiveStatus() throws {
        let session = UUID(uuidString: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee")!
        let fixture = try Fixture()
        defer { fixture.dispose() }
        try fixture.createLegacyFile(
            "helper-status",
            bytes: [
                "state=inactive",
                "reason=no-valid-lease",
                "session=\(session.uuidString.lowercased())",
                "updated=10",
                "",
            ].joined(separator: "\n")
        )
        let task = try XCTUnwrap(StatusProjectionTask(
            generation: 1,
            state: "terminal",
            reason: "legacy-migration",
            sessionID: session,
            issuedEpoch: 11,
            issuedMonotonicMillis: 12,
            bootID: "fixture-boot",
            deadlineNanoseconds: 100
        ))
        XCTAssertEqual(fixture.statusWriteOutcome(task: task), .written)
        XCTAssertEqual(
            try String(contentsOfFile: fixture.configuration.statusPath, encoding: .utf8),
            task.statusPayload
        )
        XCTAssertEqual(fixture.power.setCalls, [])

        let mismatch = try Fixture()
        defer { mismatch.dispose() }
        try mismatch.createLegacyFile(
            "helper-status",
            bytes: [
                "state=inactive",
                "reason=no-valid-lease",
                "session=\(UUID().uuidString.lowercased())",
                "updated=10",
                "",
            ].joined(separator: "\n")
        )
        XCTAssertEqual(mismatch.statusWriteOutcome(task: task), .unsafeExisting)
        XCTAssertEqual(mismatch.power.setCalls, [])
    }

    /// Zero and partial bytes at the one fixed temp name are not public
    /// status and never authority. They are the descriptor-bound residue of
    /// an interrupted writer transaction and are retired while holding the
    /// production projection lock before the dirty task republish.
    func testProjectionTempCrashResidueRetiresThenRepublishesCurrentTask() throws {
        for bytes in ["", "projection_generation=partial\n"] {
            let fixture = try Fixture()
            defer { fixture.dispose() }
            try fixture.createLegacyFile("helper-status.projection-temp", bytes: bytes)
            let task = try XCTUnwrap(StatusProjectionTask(generation: 9, state: "active", reason: "fixture-crash-recovery",
                                                          sessionID: nil, issuedEpoch: 10, issuedMonotonicMillis: 10,
                                                          bootID: "fixture-boot", deadlineNanoseconds: 100))
            XCTAssertEqual(fixture.statusWriteOutcome(task: task), .written)
            XCTAssertEqual(try String(contentsOfFile: fixture.configuration.statusPath, encoding: .utf8), task.statusPayload)
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.sandbox.url.appendingPathComponent("helper-status.projection-temp").path))
            XCTAssertEqual(fixture.power.setCalls, [])
            XCTAssertEqual(fixture.store.appliedRecord(), .missing)
        }
    }

    func testProjectionTempRecoveryRejectsSwapLinksAndWrongMetadata() throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        let temp = fixture.sandbox.url.appendingPathComponent("helper-status.projection-temp").path
        try fixture.createLegacyFile("helper-status.projection-temp", bytes: "partial\n")
        let task = try XCTUnwrap(StatusProjectionTask(generation: 10, state: "active", reason: "fixture-temp-safety",
                                                      sessionID: nil, issuedEpoch: 10, issuedMonotonicMillis: 10,
                                                      bootID: "fixture-boot", deadlineNanoseconds: 100))
        let swapped = fixture.statusWriteOutcome(task: task, recoveryGate: { stage in
            guard stage == .beforeRetire else { return true }
            _ = Darwin.rename(temp, temp + ".held")
            _ = FileManager.default.createFile(atPath: temp, contents: Data("replacement\n".utf8))
            _ = chmod(temp, 0o644)
            return true
        })
        XCTAssertEqual(swapped, .indeterminate)

        try? FileManager.default.removeItem(atPath: temp)
        try fixture.createLegacyFile("helper-status.projection-temp", bytes: "partial\n")
        // The held XCTest sandbox denies hard-link creation.  When the host
        // permits the operation, retain the behavioral nlink rejection; when
        // it denies it before creation, the wrong-mode case below still
        // exercises the production descriptor recovery path.
        if link(temp, temp + ".link") == 0 {
            XCTAssertEqual(fixture.statusWriteOutcome(task: task), .unsafeExisting)
            try? FileManager.default.removeItem(atPath: temp + ".link")
        }
        try? FileManager.default.removeItem(atPath: temp)
        try fixture.createLegacyFile("helper-status.projection-temp", bytes: "partial\n", mode: 0o600)
        XCTAssertEqual(fixture.statusWriteOutcome(task: task), .unsafeExisting)
        XCTAssertEqual(fixture.power.setCalls, [])
    }

    func testProjectionWriterAndStartupRejectWrongOwnerWithoutNeedingChown() throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        let leaf = "helper-status.projection-temp"
        try fixture.createLegacyFile(leaf, bytes: "")
        var metadata = stat()
        XCTAssertEqual(lstat(fixture.sandbox.url.appendingPathComponent(leaf).path, &metadata), 0)
        XCTAssertTrue(HelperStatusStore.validTemporaryMetadata(metadata, owner: getuid(), group: getgid()))
        XCTAssertFalse(HelperStatusStore.validTemporaryMetadata(metadata, owner: getuid() ^ 1, group: getgid()))
        XCTAssertFalse(HelperStatusStore.validTemporaryMetadata(metadata, owner: getuid(), group: getgid() ^ 1))
        metadata.st_nlink = 2
        XCTAssertFalse(HelperStatusStore.validTemporaryMetadata(metadata, owner: getuid(), group: getgid()))
    }

    func testProjectionTempWrongOwnerIsFailClosedWhenFixturePrivilegesPermitIt() throws {
        guard geteuid() == 0 else { throw XCTSkip("wrong-owner fixture needs a disposable root-owned test sandbox") }
        let fixture = try Fixture()
        defer { fixture.dispose() }
        let temp = fixture.sandbox.url.appendingPathComponent("helper-status.projection-temp").path
        try fixture.createLegacyFile("helper-status.projection-temp", bytes: "partial\n")
        XCTAssertEqual(chown(temp, 1, getgid()), 0)
        let task = try XCTUnwrap(StatusProjectionTask(generation: 10, state: "active", reason: "fixture-temp-owner",
                                                      sessionID: nil, issuedEpoch: 10, issuedMonotonicMillis: 10,
                                                      bootID: "fixture-boot", deadlineNanoseconds: 100))
        XCTAssertEqual(fixture.statusWriteOutcome(task: task), .unsafeExisting)
        XCTAssertEqual(fixture.power.setCalls, [])
    }

    func testProjectionTempRetirementDurabilityFaultRetriesAndPreservesNewerPriority() throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        try fixture.createLegacyFile("helper-status.projection-temp", bytes: "partial\n")
        let newer = try XCTUnwrap(StatusProjectionTask(generation: 12, state: "terminal", reason: "fixture-newer",
                                                       sessionID: nil, issuedEpoch: 12, issuedMonotonicMillis: 12,
                                                       bootID: "fixture-boot", deadlineNanoseconds: 100))
        XCTAssertEqual(fixture.statusWriteOutcome(task: newer,
                                                   recoveryGate: { $0 != .beforeRetire }), .indeterminate)
        XCTAssertEqual(fixture.statusWriteOutcome(task: newer), .written)
        try? FileManager.default.removeItem(atPath: fixture.configuration.statusPath)
        try fixture.createLegacyFile("helper-status.projection-temp", bytes: "partial\n")
        XCTAssertEqual(fixture.statusWriteOutcome(task: newer,
                                                   recoveryGate: { $0 != .afterRetire }), .indeterminate)
        XCTAssertEqual(fixture.statusWriteOutcome(task: newer), .written)
        let older = try XCTUnwrap(StatusProjectionTask(generation: 11, state: "active", reason: "fixture-older",
                                                       sessionID: nil, issuedEpoch: 11, issuedMonotonicMillis: 11,
                                                       bootID: "fixture-boot", deadlineNanoseconds: 100))
        XCTAssertEqual(fixture.statusWriteOutcome(task: older), .staleNewer(newer.generation))
        XCTAssertEqual(try String(contentsOfFile: fixture.configuration.statusPath, encoding: .utf8), newer.statusPayload)
        XCTAssertEqual(fixture.power.setCalls, [])
    }

    func testStatusProjectionWriterVerifiedSwapPublishesOnlyNewerGeneration() throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        try FileManager.default.removeItem(atPath: fixture.configuration.statusPath)
        let first = try XCTUnwrap(StatusProjectionTask(generation: 1, state: "active", reason: "fixture-first",
                                                       sessionID: nil, issuedEpoch: 10, issuedMonotonicMillis: 10,
                                                       bootID: "fixture-boot", deadlineNanoseconds: 100))
        let second = try XCTUnwrap(StatusProjectionTask(generation: 2, state: "terminal", reason: "fixture-second",
                                                        sessionID: nil, issuedEpoch: 11, issuedMonotonicMillis: 11,
                                                        bootID: "fixture-boot", deadlineNanoseconds: 100))
        XCTAssertEqual(fixture.statusWriteOutcome(task: first), .written)
        XCTAssertEqual(fixture.statusWriteOutcome(task: second), .written)
        XCTAssertEqual(try String(contentsOfFile: fixture.configuration.statusPath, encoding: .utf8), second.statusPayload)
        XCTAssertEqual(fixture.power.setCalls, [])
    }

    func testStalePublicGenerationMintsNewInitialAcknowledgementTask() throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        let old = try XCTUnwrap(try XCTUnwrap(fixture.store.withTransaction {
            fixture.store.enqueueStatusProjection(state: "active", reason: "fixture-ack", sessionID: nil, $0)
        }))
        let publicNewer = try XCTUnwrap(StatusProjectionTask(generation: old.generation + 1, state: "active", reason: "fixture-ack",
                                                              sessionID: nil, issuedEpoch: 11, issuedMonotonicMillis: 11,
                                                              bootID: "fixture-boot", deadlineNanoseconds: 100))
        XCTAssertEqual(fixture.statusWriteOutcome(task: publicNewer), .written)
        let replacement = try XCTUnwrap(try XCTUnwrap(fixture.store.withTransaction { transaction in
            fixture.store.enqueueStatusProjection(state: old.state, reason: old.reason, sessionID: old.sessionID,
                                                   transaction, generationFloor: publicNewer.generation)
        }))
        XCTAssertGreaterThan(replacement.generation, publicNewer.generation)
        XCTAssertNotEqual(replacement.authoritySnapshot, old.authoritySnapshot)
        XCTAssertEqual(fixture.power.setCalls, [])
    }

    func testStatusProjectionProductionWriterFaultGateLeavesNoPowerOrLeaseSideEffect() throws {
        for stage in HelperStatusStore.WriteStage.allCases {
            let fixture = try Fixture()
            defer { fixture.dispose() }
            let task = try XCTUnwrap(StatusProjectionTask(generation: 1, state: "terminal", reason: "fixture-fault",
                                                          sessionID: nil, issuedEpoch: 10, issuedMonotonicMillis: 10,
                                                          bootID: "fixture-boot", deadlineNanoseconds: 100))
            XCTAssertFalse(fixture.writeStatus(task: task,
                                                stageGate: { $0 != stage }), "stage=\(stage)")
            XCTAssertEqual(fixture.power.setCalls, [], "stage=\(stage)")
            XCTAssertEqual(fixture.store.appliedRecord(), .missing, "stage=\(stage)")
        }
    }

    func testProvablyFreshRootAloneBootstrapsPrivateEmptyLedgersAndPristineProof() throws {
        let fixture = try Fixture(provision: false)
        defer { fixture.dispose() }

        XCTAssertEqual(fixture.store.provision(), .ready)
        XCTAssertEqual(fixture.store.privateLedger(RecoveryAuthorityStore.terminalBasename), [])
        XCTAssertEqual(fixture.store.privateLedger(RecoveryAuthorityStore.reservationBasename), [])
        XCTAssertEqual(
            fixture.store.proof(),
            RecoveryProof(kind: .pristine, sessionID: nil, reason: "bootstrap")
        )
        XCTAssertEqual(fixture.store.appliedRecord(), .missing)
        XCTAssertEqual(fixture.coordinator.recover(intent: .startup, allowReconnect: true), .pristineIdle)
        XCTAssertEqual(fixture.power.setCalls, [])
    }

    func testAdministratorInstallPublishesPristineSafeIdleButDaemonStartupDoesNotManufactureIt() throws {
        let administrator = try Fixture(provision: false)
        defer { administrator.dispose() }
        XCTAssertEqual(administrator.store.provision(), .ready)
        XCTAssertEqual(
            administrator.coordinator.recover(intent: .install, allowReconnect: false),
            .pristineIdle
        )
        XCTAssertTrue(StatusProjectionDispatcher.waitForIdleForTesting())
        let payload = try String(contentsOfFile: administrator.configuration.statusPath, encoding: .utf8)
        XCTAssertTrue(payload.contains("state=inactive\n"))
        XCTAssertTrue(payload.contains("reason=pristine\n"))
        XCTAssertTrue(payload.contains("session=none\n"))
        XCTAssertTrue(payload.contains("projection_authority="))
        XCTAssertTrue(payload.contains("projection_generation="))
        XCTAssertTrue(payload.contains("projection_token="))
        XCTAssertEqual(administrator.store.statusProjectionTaskRecord(), .absent)
        XCTAssertEqual(administrator.store.appliedRecord(), .missing)
        XCTAssertEqual(administrator.power.setCalls, [])

        let daemon = try Fixture(provision: false)
        defer { daemon.dispose() }
        XCTAssertEqual(daemon.store.provision(), .ready)
        XCTAssertEqual(daemon.coordinator.recover(intent: .startup, allowReconnect: true), .pristineIdle)
        XCTAssertTrue(StatusProjectionDispatcher.waitForIdleForTesting())
        XCTAssertEqual(daemon.store.evidenceState(for: "helper-status"), .absent)
        XCTAssertEqual(daemon.store.statusProjectionTaskRecord(), .absent)
        XCTAssertEqual(daemon.store.appliedRecord(), .missing)
        XCTAssertEqual(daemon.power.setCalls, [])
    }

    func testDaemonStartupAndRecoverOnceNeverProvisionMissingAuthority() throws {
        let fixture = try Fixture(provision: false)
        defer { fixture.dispose() }
        let recoverOperations = HelperControlServiceOperations(
            provision: { _ in XCTFail("normal paths must not provision"); return .recoveryRequired("unexpected-provision") },
            recover: { _, intent in fixture.coordinator.recover(intent: intent, allowReconnect: false) },
            daemon: { _ in
                let outcome = fixture.coordinator.recover(intent: .startup, allowReconnect: true)
                if case .recoveryRequired("root-state-lock-unavailable") = outcome { return 78 }
                return 0
            }
        )

        let recoverConfiguration = Fixture.makeConfiguration(directory: fixture.sandbox.url, mode: .recoverOnce(.uninstall))
        XCTAssertEqual(HelperControlService.run(configuration: recoverConfiguration, operations: recoverOperations), 75)
        let daemonConfiguration = Fixture.makeConfiguration(directory: fixture.sandbox.url, mode: .daemon)
        XCTAssertEqual(HelperControlService.run(configuration: daemonConfiguration, operations: recoverOperations), 78)

        for basename in [
            RootStateLock.authorizationBasename,
            RecoveryAuthorityStore.terminalBasename,
            RecoveryAuthorityStore.reservationBasename,
            RecoveryAuthorityStore.appliedBasename,
            RecoveryAuthorityStore.proofBasename,
            "helper-status",
        ] {
            XCTAssertEqual(fixture.store.evidenceState(for: basename), .absent, "\(basename) was provisioned")
        }
        XCTAssertEqual(fixture.power.setCalls, [])

        let unsafe = try Fixture(provision: false)
        defer { unsafe.dispose() }
        try unsafe.createLegacyFile(RootStateLock.authorizationBasename, bytes: "")
        XCTAssertEqual(
            unsafe.coordinator.recover(intent: .startup, allowReconnect: true),
            .recoveryRequired("root-state-lock-unavailable")
        )
        XCTAssertEqual(try unsafe.mode(RootStateLock.authorizationBasename), 0o644)
        XCTAssertEqual(unsafe.store.evidenceState(for: RecoveryAuthorityStore.terminalBasename), .absent)
        XCTAssertEqual(unsafe.store.evidenceState(for: RecoveryAuthorityStore.proofBasename), .absent)
        XCTAssertEqual(unsafe.power.setCalls, [])
    }

    func testIdleProofNeverClaimsSafeWhileNativeSleepOverrideIsActiveOrUnknown() throws {
        let active = try Fixture()
        defer { active.dispose() }
        active.power.disabled = true
        guard case .recoveryRequired("idle-sleep-override-active") = active.coordinator.recover(
            intent: .userRestore,
            allowReconnect: false
        ) else {
            return XCTFail("idle authority must not claim safe while SleepDisabled is active")
        }
        XCTAssertEqual(active.power.setCalls, [], "missing ownership must never authorize a clear")

        let unknown = try Fixture()
        defer { unknown.dispose() }
        unknown.power.disabled = nil
        guard case .recoveryRequired("idle-power-state-unknown") = unknown.coordinator.recover(
            intent: .userRestore,
            allowReconnect: false
        ) else {
            return XCTFail("idle authority must require a native power observation")
        }
        XCTAssertEqual(unknown.power.setCalls, [])
    }

    func testTimedOutExistingLockRunsNoRecoveryBodyAndMutatesNoAuthority() throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        let lockPath = fixture.sandbox.url.appendingPathComponent(RootStateLock.authorizationBasename).path
        let held = open(lockPath, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(held, 0)
        defer { Darwin.close(held) }
        XCTAssertEqual(flock(held, LOCK_EX | LOCK_NB), 0)
        try fixture.activateStore(lockTimeout: 0)
        let proofBefore = fixture.store.proof()
        let terminalBefore = fixture.store.privateLedger(RecoveryAuthorityStore.terminalBasename)

        XCTAssertEqual(
            fixture.coordinator.recover(intent: .startup, allowReconnect: true),
            .recoveryRequired("root-state-lock-unavailable")
        )
        XCTAssertEqual(fixture.store.proof(), proofBefore)
        XCTAssertEqual(fixture.store.privateLedger(RecoveryAuthorityStore.terminalBasename), terminalBefore)
        XCTAssertEqual(fixture.power.setCalls, [])
    }

    func testValidLegacyLedgersMigrateExactBytesToPrivateAuthorityWithoutOverwritingHistory() throws {
        let fixture = try Fixture(provision: false)
        defer { fixture.dispose() }
        let terminal = UUID()
        let reservation = UUID()
        let terminalBytes = terminal.uuidString.lowercased() + "\n"
        let reservationBytes = reservation.uuidString.lowercased() + "\n"
        try fixture.createLegacyFile(RecoveryAuthorityStore.terminalBasename, bytes: terminalBytes)
        try fixture.createLegacyFile(RecoveryAuthorityStore.reservationBasename, bytes: reservationBytes)

        XCTAssertEqual(fixture.store.provision(), .recoveryRequired("legacy-reservation-unresolved"))
        XCTAssertEqual(fixture.store.privateLedger(RecoveryAuthorityStore.terminalBasename), [terminal])
        XCTAssertEqual(fixture.store.privateLedger(RecoveryAuthorityStore.reservationBasename), [reservation])
        XCTAssertEqual(try fixture.readBytes(RecoveryAuthorityStore.terminalBasename), terminalBytes)
        XCTAssertEqual(try fixture.readBytes(RecoveryAuthorityStore.reservationBasename), reservationBytes)
        XCTAssertEqual(try fixture.mode(RecoveryAuthorityStore.terminalBasename), 0o600)
        XCTAssertEqual(try fixture.mode(RecoveryAuthorityStore.reservationBasename), 0o600)
        // Historical ledgers never receive a forged bootstrap proof.
        XCTAssertEqual(
            fixture.store.proof(),
            RecoveryProof(kind: .recoveryRequired, sessionID: nil, reason: "legacy-reservation-unresolved")
        )
    }

    func testLegacyFourKeyAppliedAndExactACBatteryEvidenceMigrateAndRestoreNatively() throws {
        let fixture = try Fixture(provision: false)
        defer { fixture.dispose() }
        let session = UUID()
        let legacy = AppliedState(
            sessionID: session,
            changedSleepDisabled: true,
            changedACSleep: false,
            originalACSleep: nil
        )
        try fixture.createLegacyFile(RecoveryAuthorityStore.appliedBasename, bytes: legacy.storagePayload)
        try fixture.createLegacyFile(
            RecoveryAuthorityStore.legacyACBasename,
            bytes: "9\n",
            mode: 0o640
        )
        try fixture.createLegacyFile(RecoveryAuthorityStore.legacyBatteryBasename, bytes: "11\n")
        fixture.power.disabled = true
        fixture.power.ac = 0
        fixture.power.battery = 0

        XCTAssertEqual(fixture.store.provision(), .ready)
        guard case let .legacyRestoreOnly(migrated) = fixture.store.appliedRecord() else {
            return XCTFail("legacy applied state was not migrated to private authority")
        }
        XCTAssertTrue(migrated.changedACSleep)
        XCTAssertEqual(migrated.originalACSleep, 9)
        XCTAssertTrue(migrated.changedBatterySleep)
        XCTAssertEqual(migrated.originalBatterySleep, 11)

        XCTAssertEqual(
            fixture.coordinator.recover(
                intent: .userRestore,
            allowReconnect: false
            ),
            .terminalIdle(session, "legacy-restore")
        )
        XCTAssertEqual(fixture.power.disabled, false)
        XCTAssertEqual(fixture.power.ac, 9)
        XCTAssertEqual(fixture.power.battery, 11)
        XCTAssertEqual(
            fixture.store.evidenceState(for: RecoveryAuthorityStore.legacyACBasename),
            .absent
        )
        XCTAssertEqual(
            fixture.store.evidenceState(for: RecoveryAuthorityStore.legacyBatteryBasename),
            .absent
        )
    }

    func testMalformedLegacyPowerEvidenceFailsClosedWithoutRearm() throws {
        let fixture = try Fixture(provision: false)
        defer { fixture.dispose() }
        let legacy = AppliedState(
            sessionID: UUID(),
            changedSleepDisabled: true,
            changedACSleep: false,
            originalACSleep: nil
        )
        try fixture.createLegacyFile(RecoveryAuthorityStore.appliedBasename, bytes: legacy.storagePayload)
        try fixture.createLegacyFile(RecoveryAuthorityStore.legacyACBasename, bytes: "1441\n")

        guard case .recoveryRequired = fixture.store.provision() else {
            return XCTFail("malformed legacy evidence must fail closed")
        }
        XCTAssertEqual(fixture.power.setCalls, [])
        XCTAssertEqual(
            fixture.store.evidenceState(for: RecoveryAuthorityStore.legacyACBasename),
            .present
        )
    }

    func testAppliedOriginalTimersAreBoundedToOneDay() {
        let session = UUID().uuidString.lowercased()
        XCTAssertNotNil(AppliedState.parse(
            "session=\(session)\nchanged_sleep_disabled=1\nchanged_ac_sleep=1\noriginal_ac_sleep=1440\n"
        ))
        XCTAssertNil(AppliedState.parse(
            "session=\(session)\nchanged_sleep_disabled=1\nchanged_ac_sleep=1\noriginal_ac_sleep=1441\n"
        ))
        XCTAssertNil(AppliedState.parse(
            "session=\(session)\nchanged_sleep_disabled=1\nchanged_ac_sleep=0\noriginal_ac_sleep=unknown\nchanged_battery_sleep=1\noriginal_battery_sleep=1441\n"
        ))
    }

    func testLeafClassificationOpensOnceAndRejectsPublicBindingSwap() throws {
        let fixture = try Fixture(provision: false)
        defer { fixture.dispose() }
        let original = UUID().uuidString.lowercased() + "\n"
        let replacement = UUID().uuidString.lowercased() + "\n"
        try fixture.createLegacyFile(RecoveryAuthorityStore.terminalBasename, bytes: original)
        let opens = IntegerBox()
        let operations = RecoveryAuthorityFileOperations(
            openLeaf: { directory, basename in
                opens.increment()
                return Darwin.openat(directory, basename, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
            },
            afterOpen: { directory, basename in
                guard basename == RecoveryAuthorityStore.terminalBasename else { return }
                _ = Darwin.renameat(directory, basename, directory, "terminal-held-original")
                let replacementFD = Darwin.openat(
                    directory,
                    basename,
                    O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
                    0o644
                )
                guard replacementFD >= 0 else { return }
                defer { Darwin.close(replacementFD) }
                _ = Data(replacement.utf8).withUnsafeBytes {
                    Darwin.write(replacementFD, $0.baseAddress, $0.count)
                }
                _ = Darwin.fchmod(replacementFD, 0o644)
            }
        )
        try fixture.activateFileOperations(operations)

        XCTAssertEqual(fixture.store.ledger(RecoveryAuthorityStore.terminalBasename), .invalid)
        XCTAssertEqual(opens.value, 1, "private/legacy classification reopened the basename")
        XCTAssertEqual(try fixture.readBytes(RecoveryAuthorityStore.terminalBasename), replacement)
    }

    func testInvalidLegacyLedgerIsNeverOverwrittenOrCompletedWithAnEmptyPeerLedger() throws {
        let fixture = try Fixture(provision: false)
        defer { fixture.dispose() }
        try fixture.createLegacyFile(RecoveryAuthorityStore.terminalBasename, bytes: "not-a-uuid\n")

        guard case .recoveryRequired = fixture.store.provision() else {
            return XCTFail("invalid migration must fail closed")
        }
        XCTAssertEqual(try fixture.readBytes(RecoveryAuthorityStore.terminalBasename), "not-a-uuid\n")
        XCTAssertEqual(try fixture.mode(RecoveryAuthorityStore.terminalBasename), 0o644)
        XCTAssertEqual(fixture.store.evidenceState(for: RecoveryAuthorityStore.reservationBasename), .absent)
        XCTAssertEqual(fixture.store.proof()?.kind, .recoveryRequired)
    }

    func testQuarantinedHistoricalEvidenceCanNeverBeReclassifiedAsFreshBootstrap() throws {
        let fixture = try Fixture(provision: false)
        defer { fixture.dispose() }
        let quarantine = try XCTUnwrap(
            VerifiedRootStateDirectory.quarantineBasename(for: RecoveryAuthorityStore.appliedBasename)
        )
        try fixture.createPrivateFile(quarantine, bytes: "interrupted-recovery")

        guard case .recoveryRequired = fixture.store.provision() else {
            return XCTFail("quarantine evidence must block bootstrap")
        }
        XCTAssertEqual(fixture.store.evidenceState(for: RecoveryAuthorityStore.appliedBasename), .present)
        XCTAssertEqual(fixture.store.evidenceState(for: RecoveryAuthorityStore.terminalBasename), .absent)
        XCTAssertEqual(fixture.store.evidenceState(for: RecoveryAuthorityStore.reservationBasename), .absent)
        XCTAssertNotEqual(fixture.store.proof()?.kind, .pristine)
    }

    func testLegacyStatusAndHistoryEvidenceBlockPristineBootstrap() throws {
        for basename in RecoveryAuthorityStore.legacyHistoryBasenames {
            let fixture = try Fixture(provision: false)
            defer { fixture.dispose() }
            try fixture.createLegacyFile(basename, bytes: "prior-evidence\n")

            guard case .recoveryRequired = fixture.store.provision() else {
                return XCTFail("\(basename) must block pristine bootstrap")
            }
            XCTAssertNotEqual(fixture.store.proof()?.kind, .pristine)
            XCTAssertEqual(try fixture.readBytes(basename), "prior-evidence\n")
        }
    }

    func testPristineAndTerminalIdleRequireExactLedgerProofRelationships() throws {
        let pristineConflict = try Fixture()
        defer { pristineConflict.dispose() }
        let historical = UUID()
        XCTAssertTrue(pristineConflict.record(historical, in: RecoveryAuthorityStore.terminalBasename))
        guard case .recoveryRequired("pristine-history-conflict") = pristineConflict.coordinator.recover(intent: .startup, allowReconnect: false) else {
            return XCTFail("pristine proof cannot coexist with history")
        }

        let terminalMismatch = try Fixture()
        defer { terminalMismatch.dispose() }
        let missing = UUID()
        XCTAssertTrue(terminalMismatch.publishProof(.init(kind: .terminal, sessionID: missing, reason: "test-terminal")))
        guard case .recoveryRequired("terminal-proof-ledger-mismatch") = terminalMismatch.coordinator.recover(intent: .startup, allowReconnect: false) else {
            return XCTFail("terminal proof needs exact terminal membership")
        }

        let staleLatest = try Fixture()
        defer { staleLatest.dispose() }
        let older = UUID()
        let newer = UUID()
        XCTAssertTrue(staleLatest.record(older, in: RecoveryAuthorityStore.terminalBasename))
        XCTAssertTrue(staleLatest.publishProof(.init(kind: .terminal, sessionID: older, reason: "older-terminal")))
        XCTAssertTrue(staleLatest.record(newer, in: RecoveryAuthorityStore.terminalBasename))
        guard case .recoveryRequired("terminal-proof-ledger-mismatch") = staleLatest.coordinator.recover(intent: .startup, allowReconnect: false) else {
            return XCTFail("a terminal proof must bind the ordered latest ledger entry")
        }
    }

    func testMalformedProofBytesArePreservedAndNeverReplacedByProvisionOrRecovery() throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        let applied = Mutation.both.state(session: UUID(), boot: Self.boot)
        try fixture.installPrivateApplied(applied)
        fixture.power.prepareForOwnedMutation(.both)
        let malformed = "schema=1\nkind=terminal\nsession=not-a-uuid\nreason=malformed\n"
        try fixture.replacePrivateFile(RecoveryAuthorityStore.proofBasename, payload: malformed)

        XCTAssertEqual(fixture.store.proofRecord(), .invalid)
        guard case .recoveryRequired("invalid-recovery-proof") = fixture.coordinator.recover(intent: .startup, allowReconnect: false) else {
            return XCTFail("malformed proof must fail closed")
        }
        XCTAssertEqual(try fixture.readBytes(RecoveryAuthorityStore.proofBasename), malformed)
        XCTAssertEqual(fixture.store.appliedRecord(), .privateAuthority(applied))
        XCTAssertEqual(fixture.power.setCalls, [])
        guard case .recoveryRequired = fixture.store.provision() else {
            return XCTFail("provision must not overwrite malformed proof")
        }
        XCTAssertEqual(try fixture.readBytes(RecoveryAuthorityStore.proofBasename), malformed)
    }

    func testReconnectCandidateRequiresExactRecoveryBudgetPhase() throws {
        let eligible = try Fixture()
        defer { eligible.dispose() }
        let session = UUID()
        try eligible.installPrivateApplied(Mutation.both.state(session: session, boot: Self.boot))
        eligible.power.disabled = true
        eligible.power.ac = 0
        guard case let .reconnectCandidate(state) = eligible.coordinator.recover(intent: .startup, allowReconnect: true) else {
            return XCTFail("expected a source-only reconnect candidate")
        }
        XCTAssertEqual(state.sessionID, session)
        XCTAssertEqual(eligible.power.setCalls, [])

        let denied = try Fixture()
        defer { denied.dispose() }
        try denied.installPrivateApplied(Mutation.both.state(session: session, boot: Self.boot))
        XCTAssertTrue(denied.record(session, in: RecoveryAuthorityStore.reservationBasename))
        denied.power.disabled = true
        denied.power.ac = 0
        guard case .recoveryRequired("recovery-budget-reservation-without-phase") = denied.coordinator.recover(intent: .startup, allowReconnect: true) else {
            return XCTFail("reservation without a durable phase must retain evidence for administrator recovery")
        }
        XCTAssertEqual(denied.power.setCalls, [])
        XCTAssertEqual(denied.store.appliedRecord(), .privateAuthority(Mutation.both.state(session: session, boot: Self.boot)))

        let reserved = try Fixture()
        defer { reserved.dispose() }
        let reservedState = Mutation.both.state(session: session, boot: Self.boot)
        try reserved.installPrivateApplied(reservedState)
        XCTAssertTrue(reserved.record(session, in: RecoveryAuthorityStore.reservationBasename))
        XCTAssertTrue(reserved.store.withTransaction {
            reserved.store.publishRecoveryBudget(
                RecoveryBudgetState(sessionID: session, phase: .reserved),
                $0
            ).isVerified
        } == true)
        reserved.power.disabled = true
        reserved.power.ac = 0
        XCTAssertEqual(
            reserved.coordinator.recover(intent: .startup, allowReconnect: true),
            .recoveryRequired("recovery-budget-reserved")
        )
        XCTAssertEqual(reserved.power.setCalls, [])
        XCTAssertEqual(reserved.store.appliedRecord(), .privateAuthority(reservedState))

        let spent = try Fixture()
        defer { spent.dispose() }
        let spentState = Mutation.both.state(session: session, boot: Self.boot)
        try spent.installPrivateApplied(spentState)
        XCTAssertTrue(spent.record(session, in: RecoveryAuthorityStore.reservationBasename))
        XCTAssertTrue(spent.store.withTransaction {
            spent.store.publishRecoveryBudget(
                RecoveryBudgetState(sessionID: session, phase: .spent),
                $0
            ).isVerified
        } == true)
        spent.power.disabled = true
        spent.power.ac = 0
        XCTAssertEqual(spent.coordinator.recover(intent: .startup, allowReconnect: true), .reconnectCandidate(spentState))
        XCTAssertEqual(spent.power.setCalls, [])
    }

    func testExplicitRecoveryNeverReconnectsAndRestoresOnlyOwnedExactFields() throws {
        for mutation in Mutation.allCases {
            let fixture = try Fixture()
            defer { fixture.dispose() }
            let session = UUID()
            try fixture.installPrivateApplied(mutation.state(session: session, boot: Self.boot))
            fixture.power.prepareForOwnedMutation(mutation)

            guard case let .terminalIdle(actual, reason) = fixture.coordinator.recover(
                intent: .userRestore,
                allowReconnect: false
            ) else { return XCTFail("explicit recovery must terminate") }
            XCTAssertEqual(actual, session)
            XCTAssertEqual(reason, "user-restore-recovery")
            XCTAssertEqual(fixture.power.disabled, false)
            XCTAssertEqual(fixture.power.ac, mutation.expectedAC)
            XCTAssertFalse(fixture.power.setCalls.contains("sleep=1"))
            XCTAssertFalse(fixture.power.setCalls.contains("ac=0"))
            XCTAssertEqual(fixture.store.appliedRecord(), .missing)
            XCTAssertTrue(fixture.store.privateLedger(RecoveryAuthorityStore.terminalBasename)?.contains(session) == true)
            XCTAssertEqual(
                fixture.store.proof(),
                RecoveryProof(kind: .terminal, sessionID: session, reason: reason)
            )
        }
    }

    func testIndeterminateRestoreSetterAcceptsOnlyExactNativePostconditionWithoutRetry() throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        let session = UUID()
        try fixture.installPrivateApplied(Mutation.sleep.state(session: session, boot: Self.boot))
        fixture.power.prepareForOwnedMutation(.sleep)
        fixture.power.throwAfterSleepMutation = true

        XCTAssertEqual(
            fixture.coordinator.recover(intent: .userRestore, allowReconnect: false),
            .terminalIdle(session, "user-restore-recovery")
        )
        XCTAssertEqual(fixture.power.setCalls, ["sleep=0"], "an indeterminate runner result must never retry pmset")
        XCTAssertEqual(fixture.power.sleepDisabled(), false)
        XCTAssertEqual(fixture.store.appliedRecord(), .missing)
    }

    func testStaleHistoricalTerminalCannotAuthorizeProofAbsentAppliedRecovery() throws {
        let fixture = try Fixture(provision: false)
        defer { fixture.dispose() }
        XCTAssertEqual(fixture.store.provisionLock(), .ready)
        let session = UUID()
        let foreign = UUID()
        let terminalBytes = [session, foreign].map { $0.uuidString.lowercased() }.joined(separator: "\n") + "\n"
        try fixture.createPrivateFile(RecoveryAuthorityStore.terminalBasename, bytes: terminalBytes)
        try fixture.createPrivateFile(RecoveryAuthorityStore.reservationBasename, bytes: "")
        try fixture.installPrivateApplied(Mutation.both.state(session: session, boot: Self.boot))
        fixture.power.prepareForOwnedMutation(.both)

        guard case .recoveryRequired = fixture.coordinator.recover(
            intent: .userRestore,
            allowReconnect: false
        ) else {
            return XCTFail("a stale terminal receipt must fail closed before any restore")
        }
        XCTAssertEqual(fixture.power.setCalls, [])
        XCTAssertNotEqual(fixture.store.appliedRecord(), .missing)
        XCTAssertNotEqual(fixture.store.proof()?.kind, .terminal)
        XCTAssertNotEqual(fixture.store.proof()?.sessionID, session)
        XCTAssertEqual(try fixture.readBytes(RecoveryAuthorityStore.terminalBasename), terminalBytes)
        XCTAssertEqual(fixture.store.privateLedger(RecoveryAuthorityStore.terminalBasename), [session, foreign])
    }

    func testLegacyAppliedStateIsRestoreOnlyAndNeverReconnectAuthority() throws {
        let fixture = try Fixture(provision: false)
        defer { fixture.dispose() }
        XCTAssertEqual(fixture.store.provisionLock(), .ready)
        let session = UUID()
        try fixture.installLegacyApplied(Mutation.both.state(session: session, boot: Self.boot))
        fixture.power.prepareForOwnedMutation(.both)

        guard case .recoveryRequired("legacy-writers-not-quiesced") = fixture.coordinator.recover(
            intent: .startup,
            allowReconnect: true
        ) else {
            return XCTFail("daemon startup cannot assume the old writer is stopped")
        }
        XCTAssertEqual(fixture.power.setCalls, [])
        guard case let .terminalIdle(actual, reason) = fixture.coordinator.recover(
            intent: .userRestore,
            allowReconnect: false
        ) else {
            return XCTFail("quiesced administrator recovery must restore legacy bytes")
        }
        XCTAssertEqual(actual, session)
        XCTAssertEqual(reason, "legacy-restore")
        XCTAssertEqual(fixture.power.disabled, false)
        XCTAssertEqual(fixture.power.ac, 10)
    }

    func testMigratedProofAndPublicSchema2ConflictNeverPublishesOrReconnects() throws {
        let fixture = try Fixture(provision: false)
        defer { fixture.dispose() }
        XCTAssertEqual(fixture.store.provisionLock(), .ready)
        let session = UUID()
        let publicState = Mutation.both.state(session: session, boot: Self.boot)
        let proof = RecoveryProof(kind: .migrated, sessionID: nil, reason: "legacy-migration")
        try fixture.createPrivateFile(RecoveryAuthorityStore.terminalBasename, bytes: "")
        try fixture.createPrivateFile(RecoveryAuthorityStore.reservationBasename, bytes: "")
        try fixture.createPrivateFile(RecoveryAuthorityStore.proofBasename, bytes: proof.payload)
        try fixture.installLegacyApplied(publicState)
        fixture.power.prepareForOwnedMutation(.both)
        let originalBytes = try fixture.readBytes(RecoveryAuthorityStore.appliedBasename)

        XCTAssertEqual(
            fixture.coordinator.recover(
                intent: .userRestore,
            allowReconnect: false
            ),
            .recoveryRequired("legacy-applied-proof-conflict")
        )
        XCTAssertEqual(fixture.power.setCalls, [])
        XCTAssertEqual(try fixture.readBytes(RecoveryAuthorityStore.appliedBasename), originalBytes)
        XCTAssertEqual(try fixture.mode(RecoveryAuthorityStore.appliedBasename), 0o644)
        XCTAssertEqual(fixture.store.appliedRecord(), .legacyRestoreOnly(publicState))
        XCTAssertEqual(fixture.store.proof(), proof)

        let startup = fixture.coordinator.recover(intent: .startup, allowReconnect: true)
        XCTAssertEqual(startup, .recoveryRequired("legacy-writers-not-quiesced"))
        if case .reconnectCandidate = startup { XCTFail("public legacy identity became reconnect authority") }
        XCTAssertEqual(fixture.power.setCalls, [])
        XCTAssertEqual(fixture.store.proof(), proof)
        XCTAssertEqual(try fixture.mode(RecoveryAuthorityStore.appliedBasename), 0o644)

        let peerChecks = IntegerBox()
        let timerStarts = IntegerBox()
        let authority = HelperSessionAuthority(
            configuration: fixture.configuration,
            power: fixture.power,
            recoveryStoreFactory: { _ in fixture.store },
            peerIsLive: { _ in peerChecks.increment(); return true },
            timerStarter: { _ in timerStarts.increment(); return NSObject() },
            recoveryCoordinatorFactory: { fixture.coordinator }
        )
        XCTAssertNotEqual(authority.prepareBeforeListening(), .ready)
        XCTAssertEqual(peerChecks.value, 0)
        XCTAssertEqual(timerStarts.value, 0)
    }

    func testPristineAndTerminalProofsAlsoConflictBeforePublicAppliedMutation() throws {
        for kind in [RecoveryProof.Kind.pristine, .terminal] {
            let fixture = try Fixture(provision: false)
            defer { fixture.dispose() }
            XCTAssertEqual(fixture.store.provisionLock(), .ready)
            let session = UUID()
            let publicState = Mutation.both.state(session: session, boot: Self.boot)
            let proof = kind == .pristine
                ? RecoveryProof(kind: .pristine, sessionID: nil, reason: "bootstrap")
                : RecoveryProof(kind: .terminal, sessionID: session, reason: "legacy-restore")
            if kind == .terminal {
                try fixture.createPrivateFile(
                    RecoveryAuthorityStore.terminalBasename,
                    bytes: session.uuidString.lowercased() + "\n"
                )
                try fixture.createPrivateFile(RecoveryAuthorityStore.reservationBasename, bytes: "")
            }
            try fixture.createPrivateFile(RecoveryAuthorityStore.proofBasename, bytes: proof.payload)
            try fixture.installLegacyApplied(publicState)
            let originalBytes = try fixture.readBytes(RecoveryAuthorityStore.appliedBasename)

            XCTAssertEqual(
                fixture.coordinator.recover(
                    intent: .userRestore,
            allowReconnect: false
                ),
                .recoveryRequired("legacy-applied-proof-conflict")
            )
            XCTAssertEqual(fixture.power.setCalls, [])
            XCTAssertEqual(try fixture.readBytes(RecoveryAuthorityStore.appliedBasename), originalBytes)
            XCTAssertEqual(try fixture.mode(RecoveryAuthorityStore.appliedBasename), 0o644)
            XCTAssertEqual(fixture.store.proof(), proof)
            if kind == .pristine {
                XCTAssertEqual(
                    fixture.store.evidenceState(for: RecoveryAuthorityStore.terminalBasename),
                    .absent
                )
                XCTAssertEqual(
                    fixture.store.evidenceState(for: RecoveryAuthorityStore.reservationBasename),
                    .absent
                )
            }
        }
    }

    func testProofAbsentPublicSchema2PublishesOnlySanitizedRestoreAuthorityAndReplays() throws {
        let fixture = try Fixture(provision: false)
        defer { fixture.dispose() }
        XCTAssertEqual(fixture.store.provisionLock(), .ready)
        let session = UUID()
        let processState = Mutation.both.state(session: session, boot: Self.boot)
        let publicState = AppliedState(
            sessionID: session,
            changedSleepDisabled: true,
            changedACSleep: true,
            originalACSleep: 10,
            changedBatterySleep: true,
            originalBatterySleep: 12,
            owner: processState.owner,
            leaseExpiryMonotonic: processState.leaseExpiryMonotonic
        )
        try fixture.installLegacyApplied(publicState)
        fixture.power.prepareForOwnedMutation(.both)
        fixture.power.battery = 0

        XCTAssertEqual(fixture.store.prepareAuthorityAfterWriterQuiescence(), .ready)
        guard case let .legacyRestoreOnly(sanitized) = fixture.store.appliedRecord() else {
            return XCTFail("sanitized private state was not restore-only")
        }
        XCTAssertEqual(sanitized.sessionID, session)
        XCTAssertTrue(sanitized.changedSleepDisabled)
        XCTAssertTrue(sanitized.changedACSleep)
        XCTAssertEqual(sanitized.originalACSleep, 10)
        XCTAssertTrue(sanitized.changedBatterySleep)
        XCTAssertEqual(sanitized.originalBatterySleep, 12)
        XCTAssertNil(sanitized.owner)
        XCTAssertNil(sanitized.leaseExpiryMonotonic)
        XCTAssertFalse(sanitized.isProcessBound)
        XCTAssertEqual(try fixture.mode(RecoveryAuthorityStore.appliedBasename), 0o600)
        XCTAssertEqual(fixture.power.setCalls, [])

        let startup = fixture.coordinator.recover(intent: .startup, allowReconnect: true)
        XCTAssertEqual(startup, .recoveryRequired("legacy-writers-not-quiesced"))
        if case .reconnectCandidate = startup { XCTFail("sanitized state became reconnect authority") }
        XCTAssertEqual(fixture.power.setCalls, [])

        XCTAssertEqual(
            fixture.coordinator.recover(
                intent: .userRestore,
            allowReconnect: false
            ),
            .terminalIdle(session, "legacy-restore")
        )
        XCTAssertEqual(fixture.store.appliedRecord(), .missing)
        XCTAssertEqual(fixture.power.battery, 12)
    }

    func testSanitizationRetainsExplicitNoOpBatteryDimensionForSixAndFourteenKeyInputs() throws {
        for shape in [AppliedState.PayloadShape.legacySix, .schemaFourteen] {
            let fixture = try Fixture(provision: false)
            defer { fixture.dispose() }
            XCTAssertEqual(fixture.store.provisionLock(), .ready)
            let session = UUID()
            let owner = Mutation.both.state(session: session, boot: Self.boot).owner
            let state = AppliedState(
                sessionID: session,
                changedSleepDisabled: false,
                changedACSleep: false,
                originalACSleep: nil,
                changedBatterySleep: false,
                originalBatterySleep: nil,
                owner: shape == .schemaFourteen ? owner : nil,
                leaseExpiryMonotonic: shape == .schemaFourteen ? 999 : nil,
                payloadShape: shape
            )
            try fixture.installLegacyApplied(state)

            XCTAssertEqual(fixture.store.prepareAuthorityAfterWriterQuiescence(), .ready)
            guard case let .legacyRestoreOnly(sanitized) = fixture.store.appliedRecord() else {
                return XCTFail("\(shape) must remain restore-only after sanitization")
            }
            let bytes = try fixture.readBytes(RecoveryAuthorityStore.appliedBasename)
            XCTAssertEqual(sanitized.payloadShape, .legacySix)
            XCTAssertNil(sanitized.owner)
            XCTAssertNil(sanitized.leaseExpiryMonotonic)
            XCTAssertTrue(bytes.contains("changed_battery_sleep=0\n"))
            XCTAssertTrue(bytes.contains("original_battery_sleep=unknown\n"))
            XCTAssertEqual(AppliedState.parse(bytes)?.storagePayload, bytes)
        }
    }

    func testRecoveryRequiredRetrySanitizesBeforeCrashAndDaemonCannotReconnectIt() throws {
        let fixture = try Fixture(provision: false)
        defer { fixture.dispose() }
        XCTAssertEqual(fixture.store.provisionLock(), .ready)
        let session = UUID()
        let publicState = Mutation.both.state(session: session, boot: Self.boot)
        let requiredProof = RecoveryProof(
            kind: .recoveryRequired,
            sessionID: nil,
            reason: "owned-restore-failed"
        )
        try fixture.createPrivateFile(RecoveryAuthorityStore.terminalBasename, bytes: "")
        try fixture.createPrivateFile(RecoveryAuthorityStore.reservationBasename, bytes: "")
        try fixture.createPrivateFile(RecoveryAuthorityStore.proofBasename, bytes: requiredProof.payload)
        try fixture.installLegacyApplied(publicState)
        fixture.power.prepareForOwnedMutation(.both)

        let prepared = try XCTUnwrap(fixture.store.withTransaction {
            fixture.store.prepareAuthorityLocked(
                $0,
                allowRecoveryRequiredLegacyRetry: true
            )
        })
        XCTAssertEqual(prepared, .ready)
        guard case let .legacyRestoreOnly(sanitized) = fixture.store.appliedRecord() else {
            return XCTFail("retry publication retained process identity")
        }
        XCTAssertNil(sanitized.owner)
        XCTAssertNil(sanitized.leaseExpiryMonotonic)
        XCTAssertEqual(try fixture.mode(RecoveryAuthorityStore.appliedBasename), 0o600)
        XCTAssertEqual(fixture.store.proof(), requiredProof)
        XCTAssertEqual(fixture.power.setCalls, [])

        let startup = fixture.coordinator.recover(intent: .startup, allowReconnect: true)
        XCTAssertEqual(startup, .recoveryRequired("legacy-writers-not-quiesced"))
        if case .reconnectCandidate = startup { XCTFail("retry crash boundary reconnected") }
        XCTAssertEqual(fixture.power.setCalls, [])

        XCTAssertEqual(
            fixture.coordinator.recover(
                intent: .userRestore,
            allowReconnect: false
            ),
            .terminalIdle(session, "legacy-restore")
        )
        XCTAssertEqual(fixture.store.appliedRecord(), .missing)
    }

    func testCompletedMigrationStillAllowsLegitimateNewPrivateProcessAuthority() throws {
        let fixture = try Fixture(provision: false)
        defer { fixture.dispose() }
        XCTAssertEqual(fixture.store.provisionLock(), .ready)
        let session = UUID()
        let current = Mutation.both.state(session: session, boot: Self.boot)
        try fixture.createPrivateFile(RecoveryAuthorityStore.terminalBasename, bytes: "")
        try fixture.createPrivateFile(RecoveryAuthorityStore.reservationBasename, bytes: "")
        try fixture.createPrivateFile(
            RecoveryAuthorityStore.proofBasename,
            bytes: RecoveryProof(kind: .migrated, sessionID: nil, reason: "legacy-migration").payload
        )
        try fixture.installPrivateApplied(current)
        fixture.power.prepareForOwnedMutation(.both)

        XCTAssertEqual(
            fixture.coordinator.recover(intent: .startup, allowReconnect: true),
            .reconnectCandidate(current)
        )
        XCTAssertEqual(fixture.store.appliedRecord(), .privateAuthority(current))
        XCTAssertEqual(fixture.power.setCalls, [])

        XCTAssertEqual(
            fixture.coordinator.recover(intent: .userRestore, allowReconnect: false),
            .terminalIdle(session, "user-restore-recovery")
        )
        XCTAssertEqual(fixture.store.proof()?.kind, .terminal)
        XCTAssertEqual(fixture.store.appliedRecord(), .missing)
    }

    func testMigratedCurrentTerminalSuccessIgnoresHistoricalReservationReceipt() throws {
        let fixture = try Fixture(provision: false)
        defer { fixture.dispose() }
        XCTAssertEqual(fixture.store.provisionLock(), .ready)
        let session = UUID()
        let current = Mutation.both.state(session: session, boot: Self.boot)
        try fixture.createPrivateFile(RecoveryAuthorityStore.terminalBasename, bytes: "")
        try fixture.createPrivateFile(RecoveryAuthorityStore.reservationBasename, bytes: "")
        try fixture.createPrivateFile(
            RecoveryAuthorityStore.proofBasename,
            bytes: RecoveryProof(kind: .migrated, sessionID: nil, reason: "legacy-migration").payload
        )
        try fixture.installPrivateApplied(current)
        XCTAssertTrue(fixture.record(session, in: RecoveryAuthorityStore.reservationBasename))
        fixture.power.prepareForOwnedMutation(.both)

        XCTAssertEqual(
            fixture.coordinator.recover(intent: .userRestore, allowReconnect: false),
            .terminalIdle(session, "user-restore-recovery")
        )
        XCTAssertEqual(fixture.store.proof()?.kind, .terminal)
        XCTAssertEqual(fixture.store.appliedRecord(), .missing)
    }

    func testTerminalProofReplayRemovesExactAppliedAuthorityWithoutReconnect() throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        let session = UUID()
        let state = Mutation.both.state(session: session, boot: Self.boot)
        try fixture.installPrivateApplied(state)
        XCTAssertTrue(fixture.record(session, in: RecoveryAuthorityStore.reservationBasename))
        fixture.power.prepareForOwnedMutation(.both)
        XCTAssertTrue(fixture.record(session, in: RecoveryAuthorityStore.terminalBasename))
        XCTAssertTrue(fixture.publishProof(.init(kind: .terminal, sessionID: session, reason: "crash-replay")))
        fixture.power.disabled = false
        fixture.power.ac = 10
        let calls = fixture.power.setCalls

        XCTAssertEqual(
            fixture.coordinator.recover(intent: .startup, allowReconnect: true),
            .terminalIdle(session, "crash-replay")
        )
        XCTAssertEqual(fixture.power.setCalls, calls, "terminal replay must never reconnect or mutate power")
        XCTAssertEqual(fixture.store.appliedRecord(), .missing)
    }

    func testReservedTerminalQuarantineReplayResumesExactRemovalWithoutReconnect() throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        let session = UUID()
        let state = Mutation.both.state(session: session, boot: Self.boot)
        try fixture.installPrivateApplied(state)
        XCTAssertTrue(fixture.record(session, in: RecoveryAuthorityStore.reservationBasename))
        XCTAssertTrue(fixture.record(session, in: RecoveryAuthorityStore.terminalBasename))
        XCTAssertTrue(fixture.publishProof(.init(kind: .terminal, sessionID: session, reason: "crash-replay")))
        fixture.power.disabled = false
        fixture.power.ac = 10
        try fixture.activateFault(.removalPreUnlink)
        guard case .recoveryRequired = fixture.coordinator.recover(intent: .startup, allowReconnect: true) else {
            return XCTFail("first cleanup must retain the quarantined exact authority")
        }
        try fixture.activateStore(lockTimeout: 1)
        let calls = fixture.power.setCalls
        XCTAssertEqual(
            fixture.coordinator.recover(intent: .startup, allowReconnect: true),
            .terminalIdle(session, "crash-replay")
        )
        XCTAssertEqual(fixture.power.setCalls, calls)
        XCTAssertEqual(fixture.store.appliedRecord(), .missing)
    }

    func testReservedTerminalReplayRejectsMismatchedLatestTerminalOrProofSession() throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        let session = UUID()
        let foreign = UUID()
        let state = Mutation.both.state(session: session, boot: Self.boot)
        try fixture.installPrivateApplied(state)
        XCTAssertTrue(fixture.record(session, in: RecoveryAuthorityStore.reservationBasename))
        XCTAssertTrue(fixture.record(foreign, in: RecoveryAuthorityStore.terminalBasename))
        XCTAssertTrue(fixture.publishProof(.init(kind: .terminal, sessionID: session, reason: "crash-replay")))
        fixture.power.disabled = false
        fixture.power.ac = 10

        guard case .recoveryRequired = fixture.coordinator.recover(intent: .startup, allowReconnect: true) else {
            return XCTFail("foreign latest terminal must never authorize reserved cleanup")
        }
        XCTAssertEqual(fixture.power.setCalls, [])
        XCTAssertNotEqual(fixture.store.appliedRecord(), .missing)
    }

    func testKnownBatteryPermitsOwnedRollbackWhileUnknownNilAndConflictingPowerFailClosed() throws {
        // Restoring our own changes is safe on a known battery source; starting
        // remains AC-only in the authority. Unknown or contradictory facts
        // still veto any mutation.
        for powerCase in PowerCase.allCases {
            let fixture = try Fixture()
            defer { fixture.dispose() }
            try fixture.installPrivateApplied(Mutation.both.state(session: UUID(), boot: Self.boot))
            fixture.power.apply(powerCase)
            fixture.power.setCalls.removeAll()

            let outcome = fixture.coordinator.recover(intent: .userRestore, allowReconnect: false)
            if powerCase == .battery {
                guard case .terminalIdle = outcome else { return XCTFail("known battery must permit owned rollback") }
                XCTAssertEqual(fixture.power.disabled, false)
                XCTAssertEqual(fixture.power.ac, 10)
            } else {
                guard case .recoveryRequired = outcome else { return XCTFail("\(powerCase) must fail closed") }
                XCTAssertEqual(fixture.power.setCalls, [])
                XCTAssertNotEqual(fixture.store.evidenceState(for: RecoveryAuthorityStore.appliedBasename), .absent)
                XCTAssertEqual(fixture.store.proof()?.kind, .recoveryRequired)
            }
        }
    }

    func testTimerSetterBoundariesPreserveExternalPositiveValues() throws {
        for lane in ["ac", "battery"] {
            let fixture = try Fixture()
            defer { fixture.dispose() }
            let session = UUID()
            let base = Mutation.both.state(session: session, boot: Self.boot)
            let state = AppliedState(
                sessionID: session,
                changedSleepDisabled: base.changedSleepDisabled,
                changedACSleep: base.changedACSleep,
                originalACSleep: base.originalACSleep,
                changedBatterySleep: true,
                originalBatterySleep: 12,
                owner: base.owner,
                leaseExpiryMonotonic: base.leaseExpiryMonotonic,
                provenance: base.provenance,
                payloadShape: .schemaFourteen
            )
            try fixture.installPrivateApplied(state)
            fixture.power.prepareForOwnedMutation(.both)
            fixture.power.battery = 0
            if lane == "ac" {
                fixture.power.skipNextACRead = true
                fixture.power.onNextACRead = { fixture.power.ac = 23 }
            } else {
                fixture.power.skipNextBatteryRead = true
                fixture.power.onNextBatteryRead = { fixture.power.battery = 24 }
            }

            guard case .recoveryRequired = fixture.coordinator.recover(intent: .userRestore, allowReconnect: false) else {
                return XCTFail("\(lane) setter race must fail closed")
            }
            XCTAssertEqual(lane == "ac" ? fixture.power.ac : fixture.power.battery, lane == "ac" ? 23 : 24)
            XCTAssertFalse(fixture.power.setCalls.contains(lane == "ac" ? "ac=10" : "battery=12"))
        }
    }

    func testRepeatedLedgerDecodingStillValidatesFreshBytesAndPermissions() throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        let first = UUID(), second = UUID()
        let name = RecoveryAuthorityStore.terminalBasename
        let other = RecoveryAuthorityStore.reservationBasename
        try fixture.replacePrivateLedger(name, payload: first.uuidString + "\n")
        try fixture.replacePrivateLedger(other, payload: second.uuidString + "\n")
        for _ in 0..<2 {
            XCTAssertEqual(fixture.store.privateLedger(name), [first])
            XCTAssertEqual(fixture.store.privateLedger(other), [second])
        }
        try fixture.replacePrivateLedger(name, payload: second.uuidString + "\n")
        XCTAssertEqual(fixture.store.privateLedger(name), [second])
        try fixture.replacePrivateLedger(name, payload: "!" + second.uuidString.dropFirst() + "\n")
        XCTAssertNil(fixture.store.privateLedger(name))
        try fixture.replacePrivateLedger(name, payload: second.uuidString + "\n")
        XCTAssertEqual(fixture.store.privateLedger(name), [second])
        let path = fixture.sandbox.url.appendingPathComponent(name).path
        XCTAssertEqual(chmod(path, 0o644), 0)
        XCTAssertNil(fixture.store.privateLedger(name))
        XCTAssertEqual(chmod(path, 0o622), 0)
        XCTAssertNil(fixture.store.privateLedger(name))
        XCTAssertEqual(fixture.power.setCalls, [])
    }

    func testMalformedDuplicateAndOversizedPrivateLedgersFailClosedWithoutPowerMutation() throws {
        let duplicate = UUID().uuidString.lowercased()
        for payload in [
            "not-a-uuid\n",
            "\(duplicate)\n\(duplicate)\n",
            String(repeating: "x", count: TerminalGenerationLedger.maximumBytes + 1),
        ] {
            let fixture = try Fixture()
            defer { fixture.dispose() }
            try fixture.replacePrivateLedger(RecoveryAuthorityStore.terminalBasename, payload: payload)
            guard case .recoveryRequired = fixture.coordinator.recover(intent: .startup, allowReconnect: false) else {
                return XCTFail("malformed ledger must fail closed")
            }
            XCTAssertEqual(fixture.power.setCalls, [])
        }
    }

    func testPublicationRemovalAndCrashFaultsUseProductionOperationsAndRetainEvidence() throws {
        for phase in RecoveryFaultPhase.allCases {
            let fixture = try Fixture()
            defer { fixture.dispose() }
            let session = UUID()
            try fixture.installPrivateApplied(Mutation.both.state(session: session, boot: Self.boot))
            fixture.power.prepareForOwnedMutation(.both)
            try fixture.activateFault(phase)

            guard case .recoveryRequired = fixture.coordinator.recover(intent: .userRestore, allowReconnect: false) else {
                return XCTFail("\(phase) must surface typed uncertainty")
            }
            XCTAssertFalse(fixture.power.setCalls.contains("sleep=1"), "\(phase) rearmed sleep")
            XCTAssertFalse(fixture.power.setCalls.contains("ac=0"), "\(phase) rearmed AC sleep")

            let appliedEvidence = fixture.store.evidenceState(for: RecoveryAuthorityStore.appliedBasename)
            let terminalEvidence = fixture.store.privateLedger(RecoveryAuthorityStore.terminalBasename)?.contains(session) == true
            let proofEvidence = fixture.store.proof() != nil
            XCTAssertTrue(appliedEvidence != .absent || (terminalEvidence && proofEvidence), "\(phase) lost all recovery evidence")

            switch phase {
            case .terminalPreRename, .terminalPostRename:
                XCTAssertEqual(fixture.power.setCalls, [], "terminal must precede power restoration")
            case .proofPreRename, .proofPostRename, .removalPreUnlink, .removalPostUnlink:
                XCTAssertEqual(fixture.power.disabled, false)
                XCTAssertEqual(fixture.power.ac, 10)
            }

            if phase == .removalPreUnlink {
                // The first attempt has crossed public->quarantine. A fresh
                // coordinator can only resume exact terminal cleanup; it must
                // not treat the quarantined parsed state as reconnectable.
                try fixture.activateStore(lockTimeout: 1)
                let calls = fixture.power.setCalls
                XCTAssertEqual(
                    fixture.coordinator.recover(intent: .startup, allowReconnect: true),
                    .terminalIdle(session, "user-restore-recovery")
                )
                XCTAssertEqual(fixture.power.setCalls, calls)
                XCTAssertEqual(fixture.store.appliedRecord(), .missing)
            }
        }
    }

    func testRawRestoreCompletesWhileProjectionPayloadWriterIsPaused() throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        let session = UUID()
        try fixture.installPrivateApplied(Mutation.both.state(session: session, boot: Self.boot))
        fixture.power.prepareForOwnedMutation(.both)
        let task = try XCTUnwrap(try XCTUnwrap(fixture.store.withTransaction {
            fixture.store.enqueueStatusProjection(state: "inactive", reason: "fixture-paused", sessionID: nil, $0)
        }))
        let enteredWrite = DispatchSemaphore(value: 0)
        let releaseWrite = DispatchSemaphore(value: 0)
        let writerDone = DispatchSemaphore(value: 0)
        var writerJoined = false
        DispatchQueue.global().async {
            defer { writerDone.signal() }
            _ = fixture.statusWriteOutcome(task: task, stageGate: { stage in
                guard stage == .write else { return true }
                enteredWrite.signal()
                return releaseWrite.wait(timeout: .now() + 3) == .success
            })
        }
        defer {
            releaseWrite.signal()
            if !writerJoined { _ = writerDone.wait(timeout: .now() + 3) }
        }
        XCTAssertEqual(enteredWrite.wait(timeout: .now() + 2), .success)

        let authority = HelperSessionAuthority(
            configuration: fixture.configuration, power: fixture.power,
            recoveryStoreFactory: { _ in fixture.store },
            statusProjectionWriter: { task, _ in fixture.statusWriteOutcome(task: task) },
            peerIsLive: { _ in true }, bootIdentity: { Self.boot },
            timerStarter: { _ in NSObject() }, recoveryCoordinatorFactory: { fixture.coordinator },
            activationAllowed: false
        )
        XCTAssertEqual(authority.prepareBeforeListening(), .recoveryListenerOnly)
        var peer = ls_peer_identity_t()
        XCTAssertTrue(ls_peer_identity_for_current_process(&peer))
        let zero = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
        let restored = authority.handle(
            connection: 1, peer: peer, operation: UInt32(LS_OPERATION_RESTORE.rawValue), sessionID: zero
        )
        XCTAssertEqual(restored.result, 0)
        XCTAssertEqual(restored.sessionID, session)
        XCTAssertEqual(fixture.power.setCalls, ["sleep=0", "ac=10"])
        XCTAssertEqual(fixture.store.appliedRecord(), .missing)
        XCTAssertEqual(writerDone.wait(timeout: .now()), .timedOut,
                       "RESTORE must finish before the diagnostic writer is released")
        releaseWrite.signal()
        let joined = writerDone.wait(timeout: .now() + 2)
        writerJoined = joined == .success
        XCTAssertEqual(joined, .success)
        XCTAssertTrue(fixture.waitForStatusProjectionDrain())
    }

    func testProjectionRenameCannotInvalidateRawRestoreInventory() throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        let session = UUID()
        try fixture.installPrivateApplied(Mutation.both.state(session: session, boot: Self.boot))
        fixture.power.prepareForOwnedMutation(.both)
        let task = try XCTUnwrap(try XCTUnwrap(fixture.store.withTransaction {
            fixture.store.enqueueStatusProjection(state: "inactive", reason: "fixture-before-restore", sessionID: nil, $0)
        }))
        let enteredRename = DispatchSemaphore(value: 0)
        let releaseRename = DispatchSemaphore(value: 0)
        let renameCommitted = DispatchSemaphore(value: 0)
        let writerDone = DispatchSemaphore(value: 0)
        let inventoryHookCalls = IntegerBox()
        var writerJoined = false
        DispatchQueue.global().async {
            defer { writerDone.signal() }
            _ = fixture.statusWriteOutcome(task: task, stageGate: { stage in
                if stage == .rename {
                    enteredRename.signal()
                    return releaseRename.wait(timeout: .now() + 3) == .success
                }
                if stage == .reopen { renameCommitted.signal() }
                return true
            })
        }
        defer {
            releaseRename.signal()
            if !writerJoined { _ = writerDone.wait(timeout: .now() + 3) }
        }
        XCTAssertEqual(enteredRename.wait(timeout: .now() + 2), .success)
        try fixture.activateFileOperations(.init(
            openLeaf: RecoveryAuthorityFileOperations.system.openLeaf,
            afterOpen: { _, basename in
                guard basename == "helper-status", inventoryHookCalls.value == 0 else { return }
                inventoryHookCalls.increment()
                releaseRename.signal()
                // The raw RESTORE owns RootStateLock here. A diagnostic rename
                // must wait for this metadata read, never invalidate its inode.
                XCTAssertEqual(renameCommitted.wait(timeout: .now() + 0.25), .timedOut)
            }
        ))
        let authority = HelperSessionAuthority(
            configuration: fixture.configuration, power: fixture.power,
            recoveryStoreFactory: { _ in fixture.store },
            statusProjectionWriter: { task, _ in fixture.statusWriteOutcome(task: task) },
            peerIsLive: { _ in true }, bootIdentity: { Self.boot },
            timerStarter: { _ in NSObject() }, recoveryCoordinatorFactory: { fixture.coordinator },
            activationAllowed: false
        )
        XCTAssertEqual(authority.prepareBeforeListening(), .recoveryListenerOnly)
        var peer = ls_peer_identity_t()
        XCTAssertTrue(ls_peer_identity_for_current_process(&peer))
        let restored = authority.handle(
            connection: 1, peer: peer, operation: UInt32(LS_OPERATION_RESTORE.rawValue),
            sessionID: UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
        )
        XCTAssertEqual(inventoryHookCalls.value, 1)
        XCTAssertEqual(restored.result, 0)
        XCTAssertEqual(restored.sessionID, session)
        XCTAssertEqual(fixture.power.setCalls, ["sleep=0", "ac=10"])
        let joined = writerDone.wait(timeout: .now() + 2)
        writerJoined = joined == .success
        XCTAssertEqual(joined, .success)
        XCTAssertTrue(fixture.waitForStatusProjectionDrain())
    }

    func testRawRestoreRejectsUnsafeProjectionTempAndUnknownInventory() throws {
        for invalid in ["wrong-mode", "oversized", "symlink", "unknown-name"] {
            let fixture = try Fixture()
            defer { fixture.dispose() }
            let state = Mutation.both.state(session: UUID(), boot: Self.boot)
            try fixture.installPrivateApplied(state)
            fixture.power.prepareForOwnedMutation(.both)
            let temp = fixture.sandbox.url.appendingPathComponent("helper-status.projection-temp").path
            switch invalid {
            case "wrong-mode":
                try fixture.createLegacyFile("helper-status.projection-temp", bytes: "partial", mode: 0o600)
            case "oversized":
                try fixture.createLegacyFile("helper-status.projection-temp", bytes: String(repeating: "x", count: 4_097))
            case "symlink":
                XCTAssertEqual(symlink("helper-status", temp), 0)
            default:
                try fixture.createLegacyFile("helper-status.projection-temp.unrecognized", bytes: "partial")
            }
            let authority = HelperSessionAuthority(
                configuration: fixture.configuration, power: fixture.power,
                recoveryStoreFactory: { _ in fixture.store }, peerIsLive: { _ in true },
                bootIdentity: { Self.boot }, timerStarter: { _ in NSObject() },
                recoveryCoordinatorFactory: { fixture.coordinator }, activationAllowed: false
            )
            XCTAssertEqual(authority.prepareBeforeListening(), .recoveryListenerOnly)
            var peer = ls_peer_identity_t()
            XCTAssertTrue(ls_peer_identity_for_current_process(&peer))
            let reply = authority.handle(
                connection: 1, peer: peer, operation: UInt32(LS_OPERATION_RESTORE.rawValue),
                sessionID: UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
            )
            XCTAssertNotEqual(reply.result, 0, invalid)
            XCTAssertEqual(fixture.power.setCalls, [], invalid)
            XCTAssertEqual(fixture.store.appliedRecord(), .privateAuthority(state), invalid)
        }
    }

    func testRepeatedCompletedRecoveryIsIdempotentThroughTerminalProof() throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        let session = UUID()
        try fixture.installPrivateApplied(Mutation.both.state(session: session, boot: Self.boot))
        fixture.power.prepareForOwnedMutation(.both)
        guard case .terminalIdle = fixture.coordinator.recover(intent: .userRestore, allowReconnect: false) else {
            return XCTFail("first recovery failed")
        }
        let calls = fixture.power.setCalls
        XCTAssertEqual(
            fixture.coordinator.recover(intent: .userRestore, allowReconnect: false),
            .terminalIdle(session, "user-restore-recovery")
        )
        XCTAssertEqual(fixture.power.setCalls, calls)
        XCTAssertTrue(fixture.waitForStatusProjectionDrain())
    }

    func testExplicitOperatorRetryCanFinishExactPersistedRecoveryRequiredStateButStartupCannotReconnectIt() throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        let session = UUID()
        try fixture.installPrivateApplied(Mutation.both.state(session: session, boot: Self.boot))
        fixture.power.prepareForOwnedMutation(.both)
        XCTAssertTrue(fixture.store.withTransaction {
            fixture.store.markRecoveryRequired("owned-restore-failed", $0).isVerified
        } == true)

        XCTAssertEqual(
            fixture.coordinator.recover(intent: .startup, allowReconnect: true),
            .recoveryRequired("owned-restore-failed")
        )
        XCTAssertEqual(fixture.power.setCalls, [])
        let listenerCalls = IntegerBox()
        let stoppedDaemon = HelperSessionAuthority(
            configuration: fixture.configuration,
            power: fixture.power,
            recoveryStoreFactory: { _ in fixture.store },
            timerStarter: { _ in XCTFail("persisted recovery-required must not start timer"); return NSObject() },
            recoveryCoordinatorFactory: { fixture.coordinator }
        )
        XCTAssertEqual(HelperControlService.runPreparedDaemon(authority: stoppedDaemon) {
            listenerCalls.increment()
            return 0
        }, 0)
        XCTAssertEqual(listenerCalls.value, 1, "durable recovery keeps only the authenticated restore listener alive")
        guard case let .terminalIdle(actual, reason) = fixture.coordinator.recover(intent: .userRestore, allowReconnect: false) else {
            return XCTFail("operator one-shot must receive one restore-only retry")
        }
        XCTAssertEqual(actual, session)
        XCTAssertEqual(reason, "user-restore-recovery")
        XCTAssertEqual(fixture.store.appliedRecord(), .missing)

        let forbidden = try Fixture()
        defer { forbidden.dispose() }
        XCTAssertEqual(
            try XCTUnwrap(forbidden.store.withTransaction {
                forbidden.coordinator.recoverWithinTransaction(
                    store: forbidden.store,
                    transaction: $0,
                    intent: .startup,
                    allowReconnect: true,
                    permitRecoveryRequiredRetry: true
                )
            }),
            .recoveryRequired("invalid-recovery-retry-mode")
        )
    }

    func testEnrollmentRequiresAnExactReferenceBuild() {
        for build in ["25G342", "26B123"] {
            XCTAssertTrue(CompatibilityPolicy.isQualified(systemBuild: build))
            var arguments = ReleaseIdentity.programArguments(ownerUID: 501)
            arguments[4] = build
            XCTAssertEqual(HelperServiceConfiguration.parse(arguments: arguments)?.qualifiedBuild, build)
            XCTAssertTrue(HelperControlService.activationAllowed(currentSystemBuild: build, qualifiedBuild: build))
        }
        XCTAssertFalse(HelperControlService.activationAllowed(currentSystemBuild: "25G342", qualifiedBuild: "26B123"))
        XCTAssertFalse(HelperControlService.activationAllowed(currentSystemBuild: "26B123", qualifiedBuild: "25G342"))
        for other in ["25G341", "25G343", "25G342a", "25G342 ", "", "26B124"] {
            var arguments = ReleaseIdentity.programArguments(ownerUID: 501)
            arguments[4] = other
            XCTAssertNil(HelperServiceConfiguration.parse(arguments: arguments))
            XCTAssertFalse(HelperControlService.activationAllowed(currentSystemBuild: other, qualifiedBuild: other))
        }
        let qualified = ReleaseIdentity.qualifiedSystemBuild
        XCTAssertTrue(HelperControlService.activationAllowed(
            currentSystemBuild: qualified, qualifiedBuild: qualified
        ))
        XCTAssertFalse(HelperControlService.activationAllowed(
            currentSystemBuild: nil, qualifiedBuild: qualified
        ))
        XCTAssertFalse(HelperControlService.activationAllowed(
            currentSystemBuild: "unqualified-test-build", qualifiedBuild: qualified
        ))
        XCTAssertFalse(HelperControlService.activationAllowed(
            currentSystemBuild: "unqualified-test-build", qualifiedBuild: "unqualified-test-build"
        ))
    }

    func testLaterPatchesReuseOnlyTheirOwnReferenceAndKeepTheRealBuild() {
        for (build, version, reference) in [
            ("25G429", "26.7.4", "25G342"), ("25G507", "26.7.5", "25G342"),
            ("25G1001", "26.7.10", "25G342"), ("26B124", "27.2.1", "26B123")
        ] {
            XCTAssertFalse(CompatibilityPolicy.isQualified(systemBuild: build))
            XCTAssertEqual(CompatibilityPolicy.activationReference(for: build, productVersion: version), reference)
            XCTAssertTrue(HelperControlService.activationAllowed(
                currentSystemBuild: build, qualifiedBuild: reference, productVersion: version
            ))
            for wrong in [build, reference == "25G342" ? "26B123" : "25G342"] {
                XCTAssertFalse(HelperControlService.activationAllowed(
                    currentSystemBuild: build, qualifiedBuild: wrong, productVersion: version
                ))
            }
            let lease = ActivationLease(sessionID: UUID(), bootID: Self.boot, expiresAt: Date(),
                                        issuedMonotonic: 1, expiresMonotonic: 10,
                                        ownerUID: 501, systemBuild: reference)
            XCTAssertEqual(lease.validationFailure(now: Date(), nowMonotonic: 2, currentBootID: Self.boot,
                                                   expectedOwnerUID: 501, currentSystemBuild: build), .buildMismatch)
        }
    }

    func testPatchActivationRequiresBothCanonicalKernelAndProductEvidence() {
        for build: String? in [nil, "", "25G341", "25G0429", "25G429a", "25G429 ", "25G429\n",
                               "25G４２９", "25G+429", "25G10000", "25H429", "25g429", "26B124"] {
            XCTAssertNil(CompatibilityPolicy.activationReference(for: build, productVersion: "26.7.4"))
        }
        for version: String? in [nil, "", "26.7", "26.7.3", "26.7.2", "26.7.04", "26.7.4a", "26.7.4 ",
                                 "26.7.４", "26.7.1000", "26.7.4.1", "26.8.4", "27.2.1"] {
            XCTAssertNil(CompatibilityPolicy.activationReference(for: "25G429", productVersion: version))
            XCTAssertFalse(HelperControlService.activationAllowed(
                currentSystemBuild: "25G429", qualifiedBuild: "25G342", productVersion: version
            ))
        }
        XCTAssertNil(CompatibilityPolicy.activationReference(for: "26B124", productVersion: "27.2.0"))
        XCTAssertNil(CompatibilityPolicy.activationReference(for: nil, productVersion: "27.2.1"))
    }

    func testUnqualifiedBuildStartsOnlyRecoveryListenerWithoutTouchingAuthority() throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        let state = Mutation.both.state(session: UUID(), boot: Self.boot)
        try fixture.installPrivateApplied(state)
        fixture.power.prepareForOwnedMutation(.both)
        let proof = fixture.store.proofRecord()
        let storeCalls = IntegerBox()
        let recoveryCalls = IntegerBox()
        let timerCalls = IntegerBox()
        let listenerCalls = IntegerBox()
        let authority = HelperSessionAuthority(
            configuration: fixture.configuration,
            power: fixture.power,
            recoveryStoreFactory: { _ in storeCalls.increment(); return fixture.store },
            peerIsLive: { _ in true },
            timerStarter: { _ in timerCalls.increment(); return NSObject() },
            recoveryCoordinatorFactory: { recoveryCalls.increment(); return fixture.coordinator },
            activationAllowed: false
        )

        XCTAssertEqual(HelperControlService.runPreparedDaemon(authority: authority) {
            listenerCalls.increment()
            return 0
        }, 0)
        var peer = ls_peer_identity_t()
        XCTAssertTrue(ls_peer_identity_for_current_process(&peer))
        for operation in [LS_OPERATION_BEGIN, LS_OPERATION_RECONNECT, LS_OPERATION_RENEW] {
            let reply = authority.handle(
                connection: 1, peer: peer, operation: UInt32(operation.rawValue), sessionID: UUID()
            )
            XCTAssertEqual(reply.result, 75)
            XCTAssertEqual(reply.reason, "system-build-unqualified")
            XCTAssertEqual(reply.expiryMonotonic, 0)
        }

        XCTAssertEqual(listenerCalls.value, 1)
        XCTAssertEqual(storeCalls.value, 0)
        XCTAssertEqual(recoveryCalls.value, 0)
        XCTAssertEqual(timerCalls.value, 0)
        XCTAssertEqual(fixture.power.setCalls, [])
        XCTAssertEqual(fixture.store.appliedRecord(), .privateAuthority(state))
        XCTAssertEqual(fixture.store.proofRecord(), proof)
    }

    func testUnqualifiedBuildRestoresExactBaselinesButNeverReenablesActivation() throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        let session = UUID()
        try fixture.installPrivateApplied(Mutation.both.state(session: session, boot: Self.boot))
        fixture.power.prepareForOwnedMutation(.both)
        let authority = HelperSessionAuthority(
            configuration: fixture.configuration,
            power: fixture.power,
            recoveryStoreFactory: { _ in fixture.store },
            statusProjectionWriter: { task, _ in fixture.statusWriteOutcome(task: task) },
            peerIsLive: { _ in true },
            bootIdentity: { Self.boot },
            timerStarter: { _ in NSObject() },
            recoveryCoordinatorFactory: { fixture.coordinator },
            activationAllowed: false
        )
        XCTAssertEqual(authority.prepareBeforeListening(), .recoveryListenerOnly)
        XCTAssertEqual(fixture.power.setCalls, [])
        var peer = ls_peer_identity_t()
        XCTAssertTrue(ls_peer_identity_for_current_process(&peer))
        let zero = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
        let restored = authority.handle(
            connection: 1, peer: peer, operation: UInt32(LS_OPERATION_RESTORE.rawValue), sessionID: zero
        )
        XCTAssertEqual(restored.result, 0)
        XCTAssertEqual(restored.sessionID, session)
        XCTAssertFalse(restored.sleepDisabled)
        XCTAssertEqual(restored.acSleepMinutes, 10)
        XCTAssertEqual(fixture.power.setCalls, ["sleep=0", "ac=10"])
        XCTAssertEqual(fixture.store.appliedRecord(), .missing)
        for operation in [LS_OPERATION_BEGIN, LS_OPERATION_RECONNECT, LS_OPERATION_RENEW] {
            let reply = authority.handle(
                connection: 2, peer: peer, operation: UInt32(operation.rawValue), sessionID: UUID()
            )
            XCTAssertEqual(reply.result, 75)
            XCTAssertEqual(reply.reason, "system-build-unqualified")
            XCTAssertEqual(reply.expiryMonotonic, 0)
        }
        XCTAssertEqual(fixture.power.setCalls, ["sleep=0", "ac=10"])
        XCTAssertTrue(fixture.waitForStatusProjectionDrain())
    }

    func testOneShotPublishesPendingStatusBeforeReturningSuccess() throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        let session = UUID()
        let writes = IntegerBox()
        let configuration = Fixture.makeConfiguration(directory: fixture.sandbox.url, mode: .recoverOnce(.userRestore))
        let operations = HelperControlServiceOperations(
            provision: { _ in XCTFail("recovery must not provision"); return .ready },
            recover: { _, _ in
                XCTAssertNotNil(fixture.store.withTransaction {
                    fixture.store.enqueueStatusProjection(
                        state: "terminal", reason: "user-restore-recovery", sessionID: session, $0
                    )
                } ?? nil)
                return .terminalIdle(session, "user-restore-recovery")
            },
            daemon: { _ in XCTFail("one-shot must not start daemon"); return 78 },
            finishOneShotProjection: { configuration in
                StatusProjectionDispatcher.finishOneShot(
                    configuration: configuration,
                    storeFactory: { _ in fixture.store },
                    writer: { task, _ in writes.increment(); return fixture.statusWriteOutcome(task: task) }
                )
            }
        )

        let result = HelperControlService.execute(configuration: configuration, operations: operations)

        guard case .oneShot(.terminalIdle(session, "user-restore-recovery")) = result else {
            return XCTFail("one-shot did not publish its terminal status before returning")
        }
        XCTAssertEqual(writes.value, 1)
        XCTAssertEqual(fixture.store.statusProjectionTaskRecord(), .absent)
        let status = try fixture.readBytes("helper-status")
        XCTAssertTrue(status.contains("state=terminal\n"))
        XCTAssertTrue(status.contains("session=\(session.uuidString.lowercased())\n"))
        XCTAssertTrue(status.contains("reason=user-restore-recovery\n"))
        XCTAssertEqual(fixture.power.setCalls, [])
    }

    func testOneShotDoesNotClaimSuccessWhenStatusPublicationIsUnverified() throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        let configuration = Fixture.makeConfiguration(directory: fixture.sandbox.url, mode: .recoverOnce(.userRestore))
        let operations = HelperControlServiceOperations(
            provision: { _ in .ready },
            recover: { _, _ in
                XCTAssertNotNil(fixture.store.withTransaction {
                    fixture.store.enqueueStatusProjection(state: "inactive", reason: "idle", sessionID: nil, $0)
                } ?? nil)
                return .pristineIdle
            },
            daemon: { _ in XCTFail("one-shot must not start daemon"); return 78 },
            finishOneShotProjection: { configuration in
                StatusProjectionDispatcher.finishOneShot(
                    configuration: configuration, timeout: 0.01,
                    storeFactory: { _ in fixture.store }, writer: { _, _ in .ioFailure }
                )
            }
        )

        let result = HelperControlService.execute(configuration: configuration, operations: operations)

        guard case .oneShot(.internalFailure("status-projection-unverified")) = result else {
            return XCTFail("unpublished diagnostic must not produce a successful one-shot receipt")
        }
        XCTAssertNotEqual(result.exitCode, 0)
        guard case .valid = fixture.store.statusProjectionTaskRecord() else {
            return XCTFail("failed publication must retain its durable retry task")
        }
        XCTAssertEqual(fixture.power.setCalls, [])
    }

    func testOneShotProjectionWaitIsBoundedWhenWriterDoesNotReturn() throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        XCTAssertNotNil(fixture.store.withTransaction {
            fixture.store.enqueueStatusProjection(state: "inactive", reason: "idle", sessionID: nil, $0)
        } ?? nil)
        let releaseWriter = DispatchSemaphore(value: 0)
        defer { releaseWriter.signal() }
        XCTAssertFalse(StatusProjectionDispatcher.finishOneShot(
            configuration: fixture.configuration, timeout: 0.01,
            storeFactory: { _ in fixture.store }, writer: { task, _ in
                _ = releaseWriter.wait(timeout: .now() + 1)
                return fixture.statusWriteOutcome(task: task)
            }
        ))
        releaseWriter.signal()
        XCTAssertTrue(fixture.waitForStatusProjectionDrain())
        XCTAssertEqual(fixture.power.setCalls, [])
    }

    func testOneShotDispatchNeverConstructsDaemonPathAndDaemonDispatchesExactlyOnce() throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        let counts = OperationCounts()
        let operations = HelperControlServiceOperations(
            provision: { _ in counts.incrementProvision(); return .ready },
            recover: { _, _ in counts.incrementRecover(); return .terminalIdle(UUID(), "test-terminal") },
            daemon: { configuration in
                counts.incrementDaemon()
                let authority = HelperSessionAuthority(
                    configuration: configuration,
                    power: fixture.power,
                    recoveryStoreFactory: { _ in fixture.store },
                    bootIdentity: { RecoveryCoordinatorFixtureTests.boot },
                    timerStarter: { _ in counts.incrementTimer(); return NSObject() },
                    recoveryCoordinatorFactory: { fixture.coordinator }
                )
                return HelperControlService.runPreparedDaemon(authority: authority) {
                    counts.incrementListener()
                    return 0
                }
            }
        )

        let provision = Fixture.makeConfiguration(directory: fixture.sandbox.url, mode: .provisionRootStateLock)
        XCTAssertEqual(HelperControlService.run(configuration: provision, operations: operations), 0)
        XCTAssertEqual(counts.snapshot, .init(provision: 1, recover: 0, daemon: 0, timer: 0, listener: 0))

        let recover = Fixture.makeConfiguration(directory: fixture.sandbox.url, mode: .recoverOnce(.uninstall))
        XCTAssertEqual(HelperControlService.run(configuration: recover, operations: operations), 0)
        XCTAssertEqual(counts.snapshot, .init(provision: 1, recover: 1, daemon: 0, timer: 0, listener: 0))

        let daemon = Fixture.makeConfiguration(directory: fixture.sandbox.url, mode: .daemon)
        XCTAssertEqual(HelperControlService.run(configuration: daemon, operations: operations), 0)
        XCTAssertEqual(counts.snapshot, .init(provision: 1, recover: 1, daemon: 1, timer: 1, listener: 1))

        let handled = try Fixture()
        defer { handled.dispose() }
        XCTAssertTrue(handled.store.withTransaction {
            handled.store.markRecoveryRequired("owned-restore-failed", $0).isVerified
        } == true)
        let handledTimer = IntegerBox()
        let handledListener = IntegerBox()
        let handledAuthority = HelperSessionAuthority(
            configuration: handled.configuration,
            power: handled.power,
            recoveryStoreFactory: { _ in handled.store },
            timerStarter: { _ in handledTimer.increment(); return NSObject() },
            recoveryCoordinatorFactory: { handled.coordinator }
        )
        XCTAssertEqual(HelperControlService.runPreparedDaemon(authority: handledAuthority) {
            handledListener.increment()
            return 0
        }, 0)
        XCTAssertEqual(handledTimer.value, 0)
        XCTAssertEqual(handledListener.value, 1)

        let transientAuthority = HelperSessionAuthority(
            configuration: handled.configuration,
            power: handled.power,
            recoveryStoreFactory: { _ in nil },
            timerStarter: { _ in XCTFail("transient recovery must not start timer"); return NSObject() }
        )
        XCTAssertEqual(HelperControlService.runPreparedDaemon(authority: transientAuthority) {
            XCTFail("transient recovery must not start listener")
            return 0
        }, 78)

        let timerFailure = try Fixture()
        defer { timerFailure.dispose() }
        let timerFailureAuthority = HelperSessionAuthority(
            configuration: timerFailure.configuration,
            power: timerFailure.power,
            recoveryStoreFactory: { _ in timerFailure.store },
            timerStarter: { _ in nil },
            recoveryCoordinatorFactory: { timerFailure.coordinator }
        )
        XCTAssertEqual(HelperControlService.runPreparedDaemon(authority: timerFailureAuthority) {
            XCTFail("timer failure must not expose listener")
            return 0
        }, 78)

        let listenerFailure = try Fixture()
        defer { listenerFailure.dispose() }
        let listenerFailureAuthority = HelperSessionAuthority(
            configuration: listenerFailure.configuration,
            power: listenerFailure.power,
            recoveryStoreFactory: { _ in listenerFailure.store },
            timerStarter: { _ in NSObject() },
            recoveryCoordinatorFactory: { listenerFailure.coordinator }
        )
        XCTAssertEqual(HelperControlService.runPreparedDaemon(authority: listenerFailureAuthority) { 71 }, 78)
    }
}

private final class RecoveryFixturePower: HelperPowerSystem {
    var source: HelperPowerSource = .ac
    var disabled: Bool? = false
    var ac: Int? = 10
    var battery: Int? = 10
    var setCalls: [String] = []
    var onNextACRead: (() -> Void)?
    var onNextBatteryRead: (() -> Void)?
    var skipNextACRead = false
    var skipNextBatteryRead = false
    var throwBeforeSleepMutation = false
    var throwAfterSleepMutation = false
    var batterySetContainmentFailure: ContainedProcessReceipt?

    func powerSource() -> HelperPowerSource { source }
    func sleepDisabled() -> Bool? { disabled }
    func acSleepMinutes() -> Int? {
        if skipNextACRead {
            skipNextACRead = false
            return ac
        }
        let hook = onNextACRead
        onNextACRead = nil
        hook?()
        return ac
    }
    func batterySleepMinutes() -> Int? {
        if skipNextBatteryRead {
            skipNextBatteryRead = false
            return battery
        }
        let hook = onNextBatteryRead
        onNextBatteryRead = nil
        hook?()
        return battery
    }
    func setSleepDisabled(_ enabled: Bool) throws {
        setCalls.append("sleep=\(enabled ? 1 : 0)")
        if throwBeforeSleepMutation {
            throwBeforeSleepMutation = false
            throw NSError(domain: "RecoveryFixturePower", code: 2)
        }
        disabled = enabled
        if throwAfterSleepMutation {
            throwAfterSleepMutation = false
            throw NSError(domain: "RecoveryFixturePower", code: 1)
        }
    }
    func setACSleepMinutes(_ minutes: Int) throws {
        setCalls.append("ac=\(minutes)")
        ac = minutes
    }
    func setBatterySleepMinutes(_ minutes: Int) throws {
        setCalls.append("battery=\(minutes)")
        battery = minutes
        if let receipt = batterySetContainmentFailure {
            batterySetContainmentFailure = nil
            throw HelperPowerMutationError.containmentPending(receipt)
        }
    }

    func prepareForOwnedMutation(_ mutation: Mutation) {
        source = .ac
        disabled = mutation == .ac ? false : true
        ac = mutation == .sleep ? 10 : 0
        setCalls.removeAll()
    }

    func apply(_ value: PowerCase) {
        source = .ac
        disabled = true
        ac = 0
        switch value {
        case .unknown: source = .unknown
        case .battery: source = .battery
        case .nilSleep: disabled = nil
        case .nilAC: ac = nil
        case .conflictingAC: ac = 7
        }
    }
}

private enum Mutation: CaseIterable {
    case sleep, ac, both

    var expectedAC: Int { 10 }

    func state(session: UUID, boot: String) -> AppliedState {
        let owner = AppliedState.Owner(
            pid: 1,
            startSeconds: 1,
            startMicroseconds: 0,
            asid: 1,
            euid: 0,
            bootID: boot
        )
        switch self {
        case .sleep:
            return .init(
                sessionID: session,
                changedSleepDisabled: true,
                changedACSleep: false,
                originalACSleep: nil,
                owner: owner,
                leaseExpiryMonotonic: 100,
                provenance: .current
            )
        case .ac:
            return .init(
                sessionID: session,
                changedSleepDisabled: false,
                changedACSleep: true,
                originalACSleep: 10,
                owner: owner,
                leaseExpiryMonotonic: 100,
                provenance: .current
            )
        case .both:
            return .init(
                sessionID: session,
                changedSleepDisabled: true,
                changedACSleep: true,
                originalACSleep: 10,
                owner: owner,
                leaseExpiryMonotonic: 100,
                provenance: .current
            )
        }
    }
}

private enum PowerCase: CaseIterable, Equatable { case unknown, battery, nilSleep, nilAC, conflictingAC }

private enum RecoveryFaultPhase: CaseIterable {
    case terminalPreRename
    case terminalPostRename
    case proofPreRename
    case proofPostRename
    case removalPreUnlink
    case removalPostUnlink
}

private final class RecoveryStoreBox {
    var store: RecoveryAuthorityStore
    init(_ store: RecoveryAuthorityStore) { self.store = store }
}

private final class Fixture {
    let sandbox: TestSandbox.Directory
    let configuration: HelperServiceConfiguration
    let power = RecoveryFixturePower()
    let storeBox: RecoveryStoreBox
    let coordinator: RecoveryCoordinator

    var store: RecoveryAuthorityStore { storeBox.store }

    init(
        provision: Bool = true,
        quiescenceProbe: LegacyWriterQuiescenceProbe = .fixtureQuiesced,
        pendingQuarantineIsExtinct: ((ContainedProcessReceipt) -> Bool)? = nil
    ) throws {
        sandbox = try TestSandbox.makeDirectory(label: "recovery")
        XCTAssertEqual(chmod(sandbox.url.path, 0o755), 0)
        let directory = try XCTUnwrap(Self.directory(at: sandbox.url, operations: .system))
        let initialStore = RecoveryAuthorityStore(
            directory: directory,
            expectedOwnerUID: getuid(),
            expectedGroupID: getgid()
        )
        storeBox = RecoveryStoreBox(initialStore)
        configuration = Self.makeConfiguration(directory: sandbox.url, mode: .daemon)
        let box = storeBox
        let fixtureDirectory = sandbox.url
        let projectionWriter: StatusProjectionDispatcher.Writer = { task, _ in
            guard let descriptor = try? TestSandbox.openManagedDirectory(at: fixtureDirectory) else {
                return .unsafeExisting
            }
            defer { close(descriptor) }
            return HelperStatusStore.writeOutcome(
                task: task,
                heldDirectoryDescriptor: descriptor,
                expectations: .init(ownerUID: getuid(), groupID: getgid(), mode: 0o755)
            )
        }
        coordinator = RecoveryCoordinator(
            configuration: configuration,
            power: power,
            bootIdentity: { RecoveryCoordinatorFixtureTests.boot },
            storeFactory: { _ in box.store },
            quiescenceProbe: quiescenceProbe,
            statusProjectionWriter: projectionWriter,
            pendingQuarantineIsExtinct: pendingQuarantineIsExtinct
        )
        if provision {
            XCTAssertEqual(coordinator.provision(), .ready)
            XCTAssertEqual(
                coordinator.recover(
                    intent: .install,
                    allowReconnect: false
                ),
                .pristineIdle
            )
            XCTAssertTrue(StatusProjectionDispatcher.waitForIdleForTesting())
            XCTAssertEqual(coordinator.recover(intent: .startup, allowReconnect: true), .pristineIdle)
        }
        XCTAssertTrue(StatusProjectionDispatcher.waitForIdleForTesting())
    }

    static func makeConfiguration(
        directory: URL,
        mode: HelperServiceConfiguration.Mode
    ) -> HelperServiceConfiguration {
        .init(
            expectedOwnerUID: getuid(),
            qualifiedBuild: ReleaseIdentity.qualifiedSystemBuild,
            supportDirectory: directory.path,
            appliedStatePath: directory.appendingPathComponent(RecoveryAuthorityStore.appliedBasename).path,
            statusPath: directory.appendingPathComponent("helper-status").path,
            policyPath: directory.appendingPathComponent("policy").path,
            mode: mode
        )
    }

    /// Status projection tests receive the fixture directory through the same
    /// sealed execution-root boundary as the root-state store. The production
    /// writer's pathname intake is deliberately not used here: it would reopen
    /// sandbox-denied `/private/tmp` ancestors rather than exercise the held
    /// descriptor-relative projection protocol.
    func statusWriteOutcome(
        task: StatusProjectionTask,
        stageGate: (HelperStatusStore.WriteStage) -> Bool = { _ in true },
        recoveryGate: (HelperStatusStore.RecoveryStage) -> Bool = { _ in true }
    ) -> HelperStatusStore.WriteOutcome {
        guard let descriptor = try? TestSandbox.openManagedDirectory(at: sandbox.url) else {
            return .unsafeExisting
        }
        defer { close(descriptor) }
        return HelperStatusStore.writeOutcome(
            task: task,
            heldDirectoryDescriptor: descriptor,
            expectations: .init(ownerUID: getuid(), groupID: getgid(), mode: 0o755),
            stageGate: stageGate,
            recoveryGate: recoveryGate
        )
    }

    func writeStatus(
        task: StatusProjectionTask,
        stageGate: (HelperStatusStore.WriteStage) -> Bool = { _ in true },
        recoveryGate: (HelperStatusStore.RecoveryStage) -> Bool = { _ in true }
    ) -> Bool {
        guard let descriptor = try? TestSandbox.openManagedDirectory(at: sandbox.url) else {
            return false
        }
        defer { close(descriptor) }
        return HelperStatusStore.write(
            task: task,
            heldDirectoryDescriptor: descriptor,
            expectations: .init(ownerUID: getuid(), groupID: getgid(), mode: 0o755),
            stageGate: stageGate,
            recoveryGate: recoveryGate
        )
    }

    func waitForStatusProjectionDrain(timeout: TimeInterval = 2) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            let remaining = max(0, deadline.timeIntervalSinceNow)
            if StatusProjectionDispatcher.waitForIdleForTesting(timeout: remaining),
               store.statusProjectionTaskRecord() == .absent,
               store.withTransaction({ _ in true }) == true,
               StatusProjectionDispatcher.waitForIdleForTesting(timeout: max(0, deadline.timeIntervalSinceNow)),
               store.statusProjectionTaskRecord() == .absent {
                return true
            }
            usleep(1_000)
        } while Date() < deadline
        return false
    }

    func dispose() { try? FileManager.default.removeItem(at: sandbox.url) }

    func installPrivateApplied(_ state: AppliedState) throws {
        XCTAssertTrue(try XCTUnwrap(store.withTransaction { store.publishApplied(state, $0).isVerified }))
    }

    func installLegacyApplied(_ state: AppliedState) throws {
        try createLegacyFile(RecoveryAuthorityStore.appliedBasename, bytes: state.storagePayload)
    }

    func createLegacyFile(
        _ basename: String,
        bytes: String,
        mode: mode_t = 0o644
    ) throws {
        let path = sandbox.url.appendingPathComponent(basename).path
        guard FileManager.default.createFile(atPath: path, contents: Data(bytes.utf8)) else {
            throw CocoaError(.fileWriteUnknown)
        }
        guard chmod(path, mode) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    }

    func createPrivateFile(_ basename: String, bytes: String) throws {
        let path = sandbox.url.appendingPathComponent(basename).path
        guard FileManager.default.createFile(atPath: path, contents: Data(bytes.utf8)) else {
            throw CocoaError(.fileWriteUnknown)
        }
        guard chmod(path, 0o600) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    }

    func replacePrivateLedger(_ basename: String, payload: String) throws {
        try replacePrivateFile(basename, payload: payload)
    }

    func replacePrivateFile(_ basename: String, payload: String) throws {
        let published = try XCTUnwrap(store.withTransaction {
            $0.publish(Data(payload.utf8), to: basename, parser: { _ in true })
        })
        guard published == .published else { throw CocoaError(.fileWriteUnknown) }
    }

    func record(_ session: UUID, in basename: String) -> Bool {
        store.withTransaction {
            store.recordTerminal(session, into: basename, transaction: $0).isVerified
        } == true
    }

    func publishProof(_ proof: RecoveryProof) -> Bool {
        store.withTransaction { store.publishProof(proof, $0).isVerified } == true
    }

    func readBytes(_ basename: String) throws -> String {
        try String(contentsOf: sandbox.url.appendingPathComponent(basename), encoding: .utf8)
    }

    func mode(_ basename: String) throws -> mode_t {
        var status = stat()
        guard lstat(sandbox.url.appendingPathComponent(basename).path, &status) == 0 else {
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        return status.st_mode & 0o7777
    }

    func activateFault(_ phase: RecoveryFaultPhase) throws {
        let operations = FaultOperations(phase: phase).operations
        let directory = try XCTUnwrap(Self.directory(at: sandbox.url, operations: operations))
        storeBox.store = RecoveryAuthorityStore(
            directory: directory,
            expectedOwnerUID: getuid(),
            expectedGroupID: getgid()
        )
    }

    func activateStore(lockTimeout: TimeInterval) throws {
        let directory = try XCTUnwrap(Self.directory(at: sandbox.url, operations: .system))
        storeBox.store = RecoveryAuthorityStore(
            directory: directory,
            expectedOwnerUID: getuid(),
            expectedGroupID: getgid(),
            lockTimeout: lockTimeout,
            lockNow: { 1 }
        )
    }

    func activateFileOperations(_ fileOperations: RecoveryAuthorityFileOperations) throws {
        let directory = try XCTUnwrap(Self.directory(at: sandbox.url, operations: .system))
        storeBox.store = RecoveryAuthorityStore(
            directory: directory,
            expectedOwnerUID: getuid(),
            expectedGroupID: getgid(),
            fileOperations: fileOperations
        )
    }

    func activateDirectoryOperations(_ operations: VerifiedRootStateDirectory.Operations) throws {
        let directory = try XCTUnwrap(Self.directory(at: sandbox.url, operations: operations))
        storeBox.store = RecoveryAuthorityStore(
            directory: directory, expectedOwnerUID: getuid(), expectedGroupID: getgid()
        )
    }

    func interruptCompletedProjectionRemoval() throws -> StatusProjectionTask {
        // An old-boot, expired task exercises acknowledgement recovery without
        // republishing or rebasing stale diagnostic bytes after restart.
        let generation = try XCTUnwrap(UInt64(readBytes(RecoveryAuthorityStore.statusProjectionGenerationBasename)
            .trimmingCharacters(in: .newlines))) + 1
        let task = try XCTUnwrap(StatusProjectionTask(
            generation: generation, state: "inactive", reason: "pristine", sessionID: nil,
            issuedEpoch: 10, issuedMonotonicMillis: 10,
            bootID: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee", deadlineNanoseconds: 100
        ))
        try createPrivateFile(RecoveryAuthorityStore.statusProjectionGenerationBasename, bytes: "\(generation)\n")
        try createPrivateFile(RecoveryAuthorityStore.statusProjectionBasename, bytes: task.payload)
        XCTAssertEqual(statusWriteOutcome(task: task), .written)
        let quarantine = try XCTUnwrap(VerifiedRootStateDirectory.quarantineBasename(
            for: RecoveryAuthorityStore.statusProjectionBasename
        ))
        let system = VerifiedRootStateDirectory.Operations.system
        try activateDirectoryOperations(.init(
            fileBarrier: system.fileBarrier, directoryEntryBarrier: system.directoryEntryBarrier,
            rename: system.rename,
            unlink: { fd, name in
                if name == quarantine { errno = EIO; return -1 }
                return system.unlink(fd, name)
            }
        ))
        XCTAssertEqual(store.withTransaction { store.removeStatusProjectionTask(expected: task, $0) }, false)
        try activateDirectoryOperations(.system)
        return task
    }

    private static func directory(
        at url: URL,
        operations: VerifiedRootStateDirectory.Operations
    ) -> VerifiedRootStateDirectory? {
        guard let descriptor = try? TestSandbox.openManagedDirectory(at: url) else { return nil }
        defer { close(descriptor) }
        return VerifiedRootStateDirectory(
            heldDirectoryDescriptor: descriptor,
            expectations: .init(ownerUID: getuid(), groupID: getgid(), mode: 0o755),
            operations: operations
        )
    }
}

private final class FaultOperations {
    private enum Event { case none, terminalRename, proofRename, removalRename, removalUnlink }
    private let phase: RecoveryFaultPhase
    private var event: Event = .none

    init(phase: RecoveryFaultPhase) { self.phase = phase }

    var operations: VerifiedRootStateDirectory.Operations {
        .init(
            fileBarrier: { _ in true },
            directoryEntryBarrier: { [self] _ in
                defer { event = .none }
                switch (phase, event) {
                case (.terminalPostRename, .terminalRename),
                     (.proofPostRename, .proofRename),
                     (.removalPostUnlink, .removalUnlink):
                    return false
                default:
                    return true
                }
            },
            rename: { [self] oldFD, oldName, newFD, newName in
                if phase == .terminalPreRename, newName == RecoveryAuthorityStore.terminalBasename {
                    errno = EIO
                    return -1
                }
                if phase == .proofPreRename, newName == RecoveryAuthorityStore.proofBasename {
                    errno = EIO
                    return -1
                }
                let result = Darwin.renameat(oldFD, oldName, newFD, newName)
                if result == 0 {
                    if newName == RecoveryAuthorityStore.terminalBasename { event = .terminalRename }
                    if newName == RecoveryAuthorityStore.proofBasename { event = .proofRename }
                }
                return result
            },
            unlink: { [self] fd, name in
                let quarantine = VerifiedRootStateDirectory.quarantineBasename(
                    for: RecoveryAuthorityStore.appliedBasename
                )
                if name == quarantine, phase == .removalPreUnlink {
                    errno = EIO
                    return -1
                }
                let result = Darwin.unlinkat(fd, name, 0)
                if result == 0, name == quarantine { event = .removalUnlink }
                return result
            },
            renameExclusive: { [self] oldFD, oldName, newFD, newName in
                let result = Darwin.renameatx_np(oldFD, oldName, newFD, newName, UInt32(RENAME_EXCL))
                if result == 0,
                   oldName == RecoveryAuthorityStore.appliedBasename,
                   newName == VerifiedRootStateDirectory.quarantineBasename(for: RecoveryAuthorityStore.appliedBasename) {
                    event = .removalRename
                }
                return result
            }
        )
    }
}

private final class OperationCounts {
    struct Snapshot: Equatable {
        let provision: Int
        let recover: Int
        let daemon: Int
        let timer: Int
        let listener: Int
    }

    private let lock = NSLock()
    private var provision = 0
    private var recover = 0
    private var daemon = 0
    private var timer = 0
    private var listener = 0

    func incrementProvision() { lock.lock(); provision += 1; lock.unlock() }
    func incrementRecover() { lock.lock(); recover += 1; lock.unlock() }
    func incrementDaemon() { lock.lock(); daemon += 1; lock.unlock() }
    func incrementTimer() { lock.lock(); timer += 1; lock.unlock() }
    func incrementListener() { lock.lock(); listener += 1; lock.unlock() }

    var snapshot: Snapshot {
        lock.lock()
        defer { lock.unlock() }
        return .init(provision: provision, recover: recover, daemon: daemon, timer: timer, listener: listener)
    }
}

private final class IntegerBox {
    private let lock = NSLock()
    private var storage = 0

    func increment() { lock.lock(); storage += 1; lock.unlock() }
    func set(_ value: Int) { lock.lock(); storage = value; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return storage }
}

private final class StatusProjectionTaskBox {
    private let lock = NSLock()
    private var storage: [StatusProjectionTask] = []

    func append(_ task: StatusProjectionTask) {
        lock.lock(); storage.append(task); lock.unlock()
    }

    var values: [StatusProjectionTask] {
        lock.lock(); defer { lock.unlock() }
        return storage
    }
}
