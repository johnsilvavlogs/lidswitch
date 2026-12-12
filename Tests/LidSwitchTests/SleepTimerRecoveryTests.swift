import Foundation
import LidSwitchXPCBridge
import XCTest
@testable import LidSwitch
@testable import LidSwitchCore
@testable import LidSwitchHelper

/// Exercise the current helper's authenticated-operation handler, real recovery
/// coordinator and private test store. All native reads and writes are fake.
final class SleepTimerRecoveryTests: XCTestCase {
    private func authority(_ fixture: AuthorityFixture) -> HelperSessionAuthority {
        HelperSessionAuthority(configuration: fixture.configuration, power: fixture.power,
                               recoveryStoreFactory: fixture.recoveryStoreFactory,
                               statusProjectionWriter: fixture.statusProjectionWriter,
                               timerStarter: { _ in NSObject() })
    }

    private func withSession(
        policy: SessionPowerPolicy, source: HelperPowerSource, original: Int = 10,
        _ body: (AuthorityFixture, HelperSessionAuthority, UUID) throws -> Void
    ) throws {
        let fixture = try AuthorityFixture()
        defer {
            XCTAssertTrue(StatusProjectionDispatcher.waitForIdleForTesting())
            try? FileManager.default.removeItem(at: fixture.directory)
        }
        let power = fixture.power
        power.source = source
        power.ac = original
        power.battery = original
        let service = authority(fixture)
        XCTAssertEqual(service.prepareBeforeListening(), .ready)
        let id = UUID()
        let start = service.handle(connection: 1, operation: 1, sessionID: id, powerPolicy: policy)
        XCTAssertEqual(start.result, 0, start.reason)
        XCTAssertEqual(power.ac, policy.pluggedIn ? 0 : original)
        XCTAssertEqual(power.battery, policy.onBattery ? 0 : original)
        XCTAssertEqual(power.disabled, true)
        XCTAssertTrue(StatusProjectionDispatcher.waitForIdleForTesting())
        power.setCalls.removeAll()
        try body(fixture, service, id)
    }

    func testExternalTimerEditEndsVerifiedSessionWithoutUndoingUserChoice() throws {
        // 10 -> 0 -> 7, the same transition on the other source and either
        // selected sibling still at 0. Exercise END and the safety tick.
        for policy in [SessionPowerPolicy.pluggedInOnly, .batteryOnly, .all] {
            for ac in [true, false] where ac ? policy.pluggedIn : policy.onBattery {
                for explicit in [true, false] {
                    try withSession(policy: policy, source: ac ? .ac : .battery) { fixture, service, id in
                        let power = fixture.power
                        if ac { power.ac = 7 } else { power.battery = 7 }
                        if explicit {
                            let end = service.handle(connection: 1, operation: 3, sessionID: id)
                            XCTAssertEqual(end.result, 0, end.reason)
                        } else {
                            service.reconcileForTesting()
                        }
                        let expectedReason = ac ? "preserved-ac-timer" : "preserved-battery-timer"
                        let expectedWrites = ["sleep=0"] + (policy == .all ? [ac ? "battery=10" : "ac=10"] : [])
                        XCTAssertEqual(power.disabled, false)
                        XCTAssertEqual(power.ac, ac ? 7 : 10)
                        XCTAssertEqual(power.battery, ac ? 10 : 7)
                        XCTAssertEqual(power.setCalls, expectedWrites)
                        XCTAssertEqual(fixture.store.appliedRecord(), .missing)
                        XCTAssertEqual(fixture.store.proof()?.kind, .terminal)
                        XCTAssertEqual(fixture.store.proof()?.sessionID, id)
                        XCTAssertEqual(fixture.store.proof()?.reason, expectedReason)
                        XCTAssertEqual(fixture.store.privateLedger(RecoveryAuthorityStore.terminalBasename)?.last, id)
                        XCTAssertTrue(StatusProjectionDispatcher.waitForIdleForTesting())
                        // Recreate the helper to exclude an in-memory-only reply.
                        let relaunched = self.authority(fixture)
                        XCTAssertEqual(relaunched.prepareBeforeListening(), .ready)
                        let proof = relaunched.handle(connection: 2, operation: 4, sessionID: id)
                        XCTAssertEqual(proof.state, HelperControlReply.State.terminal.rawValue)
                        XCTAssertEqual(proof.sessionID, id)
                        XCTAssertEqual(proof.reason, expectedReason)
                        XCTAssertFalse(proof.sleepDisabled)
                        XCTAssertNotEqual(relaunched.handle(connection: 2, operation: 1, sessionID: id,
                                                            powerPolicy: policy).result, 0)
                        XCTAssertEqual(power.setCalls, expectedWrites)
                    }
                }
            }
        }
    }

    func testOnlyKnownZerosPassTheSelectedTimerCheck() {
        for policy in [SessionPowerPolicy.pluggedInOnly, .batteryOnly, .all] {
            for ac in [0, 7, nil] as [Int?] {
                for battery in [0, 7, nil] as [Int?] {
                    let selected = [policy.pluggedIn ? ac : 0, policy.onBattery ? battery : 0]
                    let expected: Bool? = selected.contains(7) ? false : (selected.contains(nil) ? nil : true)
                    XCTAssertEqual(policy.selectedTimersAreZero(ac: ac, battery: battery), expected)
                }
            }
        }
    }

    func testAlreadyRestoredZeroAndUnselectedTimersNeedNoSetter() throws {
        for original in [0, 10] {
            for policy in [SessionPowerPolicy.pluggedInOnly, .batteryOnly, .all] {
                try withSession(policy: policy, source: policy.pluggedIn ? .ac : .battery,
                                original: original) { fixture, service, id in
                    let p = fixture.power
                    p.ac = policy.pluggedIn ? original : 18
                    p.battery = policy.onBattery ? original : 21
                    p.disabled = false
                    let end = service.handle(connection: 1, operation: 3, sessionID: id)
                    XCTAssertEqual(end.result, 0, end.reason)
                    XCTAssertEqual(p.setCalls, [])
                    XCTAssertEqual(p.ac, policy.pluggedIn ? original : 18)
                    XCTAssertEqual(p.battery, policy.onBattery ? original : 21)
                    XCTAssertEqual(fixture.store.appliedRecord(), .missing)
                    XCTAssertEqual(fixture.store.proof()?.kind, .terminal)
                }
            }
        }
    }

    func testBothTimersSupersededAfterRenewalAndChangingSource() throws {
        for original in [0, 10] {
            try withSession(policy: .all, source: .battery, original: original) { fixture, service, id in
                let p = fixture.power
                p.source = .ac
                let renewal = service.handle(connection: 1, operation: 2, sessionID: id)
                XCTAssertEqual(renewal.result, 0, renewal.reason)
                XCTAssertTrue(StatusProjectionDispatcher.waitForIdleForTesting())
                p.ac = 7
                p.battery = 9
                let end = service.handle(connection: 1, operation: 3, sessionID: id)
                XCTAssertEqual(end.result, 0, end.reason)
                XCTAssertEqual(end.reason, "preserved-both-timers")
                XCTAssertEqual(p.setCalls, ["sleep=0"])
                XCTAssertEqual(p.ac, 7)
                XCTAssertEqual(p.battery, 9)
                XCTAssertEqual(fixture.store.appliedRecord(), .missing)
            }
        }
    }

    func testCompetingEditAtEachSetterBoundaryWins() throws {
        for ac in [true, false] {
            try withSession(policy: .all, source: ac ? .battery : .ac) { fixture, service, id in
                let p = fixture.power
                p.afterSetter = { [weak p] setter in
                    if ac && setter == "sleep=0" { p?.ac = 7 }
                    if !ac && setter == "ac=10" { p?.battery = 7 }
                }
                let end = service.handle(connection: 1, operation: 3, sessionID: id)
                XCTAssertEqual(end.result, 0, end.reason)
                XCTAssertEqual(end.reason, ac ? "preserved-ac-timer" : "preserved-battery-timer")
                XCTAssertEqual(p.setCalls, ["sleep=0", ac ? "battery=10" : "ac=10"])
                XCTAssertEqual(p.ac, ac ? 7 : 10)
                XCTAssertEqual(p.battery, ac ? 10 : 7)
                XCTAssertEqual(fixture.store.appliedRecord(), .missing)
            }
        }
    }

    func testObservedPositiveTimerCannotBeReacquiredEvenIfItReturnsToZero() throws {
        for ac in [true, false] {
            for next in [0, 8, nil] as [Int?] {
                try withSession(policy: .all, source: ac ? .ac : .battery) { fixture, service, id in
                    let p = fixture.power
                    if ac { p.ac = 7 } else { p.battery = 7 }
                    p.afterReadingTimers = { [weak p] in
                        p?.afterReadingTimers = nil
                        if ac { p?.ac = next } else { p?.battery = next }
                    }
                    service.reconcileForTesting()
                    XCTAssertEqual(p.setCalls, [])
                    XCTAssertEqual(ac ? p.ac : p.battery, next)
                    XCTAssertEqual(fixture.privateApplied()?.sessionID, id)
                    XCTAssertEqual(fixture.store.proof()?.kind, .recoveryRequired)
                    XCTAssertEqual(fixture.store.proof()?.reason, "restore-precondition-changed")
                }
            }
        }
    }

    func testUnknownAndOutOfRangeReadingsCannotAuthorizeRollback() throws {
        for ac in [true, false] {
            for value in [nil, -1, 1_441] as [Int?] {
                try withSession(policy: .all, source: .ac) { fixture, service, id in
                    let p = fixture.power
                    if ac { p.ac = value } else { p.battery = value }
                    let end = service.handle(connection: 1, operation: 3, sessionID: id)
                    XCTAssertNotEqual(end.result, 0)
                    XCTAssertEqual(end.state, HelperControlReply.State.recoveryRequired.rawValue)
                    XCTAssertEqual(p.setCalls, [])
                    XCTAssertEqual(fixture.privateApplied()?.sessionID, id)
                    XCTAssertNotEqual(fixture.store.proof()?.kind, .terminal)
                }
            }
        }
        for unknownSource in [true, false] {
            try withSession(policy: .all, source: .ac) { fixture, service, id in
                let p = fixture.power
                p.ac = 7
                if unknownSource { p.source = .unknown } else { p.disabled = nil }
                let end = service.handle(connection: 1, operation: 3, sessionID: id)
                XCTAssertNotEqual(end.result, 0)
                XCTAssertEqual(end.state, HelperControlReply.State.recoveryRequired.rawValue)
                XCTAssertEqual(p.setCalls, [])
                XCTAssertEqual(fixture.privateApplied()?.sessionID, id)
            }
        }
    }

    func testIndeterminateRestoreSettlesOnlyWithTheFullPostcondition() throws {
        for ac in [true, false] {
            for committed in [true, false] {
                try withSession(policy: .all, source: ac ? .ac : .battery) { fixture, service, id in
                    let p = fixture.power
                    if ac { p.battery = 7 } else { p.ac = 7 }
                    let setter = ac ? "ac=10" : "battery=10"
                    if committed { p.failAfterApplying = setter } else { p.failBeforeApplying = setter }
                    let end = service.handle(connection: 1, operation: 3, sessionID: id)
                    XCTAssertEqual(end.result == 0, committed, end.reason)
                    XCTAssertEqual(end.state, (committed ? HelperControlReply.State.terminal : .recoveryRequired).rawValue)
                    XCTAssertEqual(p.setCalls, ["sleep=0", setter])
                    XCTAssertEqual(ac ? p.battery : p.ac, 7)
                    XCTAssertEqual(ac ? p.ac : p.battery, committed ? 10 : 0)
                    XCTAssertEqual(p.disabled, false)
                    XCTAssertEqual(fixture.store.proof()?.kind, committed ? .terminal : .recoveryRequired)
                    XCTAssertEqual(fixture.privateApplied()?.sessionID, committed ? nil : id)
                    XCTAssertTrue(StatusProjectionDispatcher.waitForIdleForTesting())
                    if !committed {
                        XCTAssertEqual(end.reason, "owned-restore-indeterminate")
                        p.failBeforeApplying = nil
                        service.reconcileForTesting()
                        _ = service.handle(connection: 1, operation: 4, sessionID: id)
                        let relaunched = self.authority(fixture)
                        _ = relaunched.prepareBeforeListening()
                        _ = relaunched.handle(connection: 2, operation: 5, sessionID: Self.zero)
                        XCTAssertEqual(p.setCalls, ["sleep=0", setter])
                        XCTAssertEqual(fixture.privateApplied()?.sessionID, id)
                    }
                }
            }
        }
    }

    func testConflictingReadbackAfterApplyingIsNotSuccessOrPermissionToRetry() throws {
        for ac in [true, false] {
            try withSession(policy: .all, source: ac ? .ac : .battery) { fixture, service, id in
                let p = fixture.power
                if ac { p.battery = 7 } else { p.ac = 7 }
                let setter = ac ? "ac=10" : "battery=10"
                p.afterSetter = { [weak p] command in
                    guard command == setter else { return }
                    if ac { p?.ac = 8 } else { p?.battery = 8 }
                }
                let end = service.handle(connection: 1, operation: 3, sessionID: id)
                XCTAssertEqual(end.reason, "restore-postcondition-unknown")
                XCTAssertEqual(end.state, HelperControlReply.State.recoveryRequired.rawValue)
                XCTAssertEqual(ac ? p.ac : p.battery, 8)
                XCTAssertEqual(fixture.privateApplied()?.sessionID, id)
                XCTAssertEqual(fixture.store.proof()?.kind, .recoveryRequired)
                XCTAssertTrue(StatusProjectionDispatcher.waitForIdleForTesting())
                _ = service.handle(connection: 1, operation: 5, sessionID: Self.zero)
                XCTAssertEqual(p.setCalls, ["sleep=0", setter])
            }
        }
    }

    func testOverrideSetterFailureNeverTriggersTheNextSetter() throws {
        for alreadyRestored in [true, false] {
            try withSession(policy: .all, source: .battery) { fixture, service, id in
                let p = fixture.power
                p.ac = 7
                if alreadyRestored { p.battery = 10 }
                p.failAfterApplying = "sleep=0"
                let end = service.handle(connection: 1, operation: 3, sessionID: id)
                XCTAssertEqual(end.result == 0, alreadyRestored, end.reason)
                XCTAssertEqual(p.setCalls, ["sleep=0"])
                XCTAssertEqual(p.ac, 7)
                XCTAssertEqual(p.battery, alreadyRestored ? 10 : 0)
                XCTAssertEqual(fixture.store.proof()?.kind, alreadyRestored ? .terminal : .recoveryRequired)
            }
        }
    }

    private static let zero = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))

    func testActivationNeverAdoptsChangesBetweenSavingIntentAndEachSetter() throws {
        enum Edit: CaseIterable { case acBeforeStart, batteryBeforeStart, overrideBeforeStart, batteryAfterAC, zeroAfterAC }
        for edit in Edit.allCases {
            let fixture = try AuthorityFixture()
            defer {
                XCTAssertTrue(StatusProjectionDispatcher.waitForIdleForTesting())
                try? FileManager.default.removeItem(at: fixture.directory)
            }
            let p = fixture.power
            let service = HelperSessionAuthority(
                configuration: fixture.configuration, power: p,
                appliedStatePublish: { state, store, transaction, mayCommit in
                    let result = store.publishApplied(state, transaction, mayCommit: mayCommit)
                    switch edit {
                    case .acBeforeStart: p.ac = 7
                    case .batteryBeforeStart: p.battery = 7
                    case .overrideBeforeStart: p.disabled = true
                    case .batteryAfterAC, .zeroAfterAC:
                        p.afterSetter = { [weak p] command in
                            if command == "ac=0" { p?.battery = edit == .zeroAfterAC ? 0 : 7 }
                        }
                    }
                    return result
                },
                recoveryStoreFactory: fixture.recoveryStoreFactory,
                statusProjectionWriter: fixture.statusProjectionWriter,
                timerStarter: { _ in NSObject() })
            XCTAssertEqual(service.prepareBeforeListening(), .ready)
            let id = UUID()
            let begin = service.handle(connection: 1, operation: 1, sessionID: id, powerPolicy: .all)
            XCTAssertEqual(begin.state, HelperControlReply.State.recoveryRequired.rawValue)
            XCTAssertEqual(begin.reason, "activation-precondition-changed")
            XCTAssertEqual(fixture.privateApplied()?.sessionID, id)
            XCTAssertEqual(fixture.store.proof()?.kind, .recoveryRequired)
            XCTAssertEqual(fixture.store.privateLedger(RecoveryAuthorityStore.terminalBasename)?.last, id)
            let partial = edit == .batteryAfterAC || edit == .zeroAfterAC
            XCTAssertEqual(p.setCalls, partial ? ["ac=0"] : [])
            XCTAssertEqual(p.disabled, edit == .overrideBeforeStart)
            XCTAssertEqual(p.ac, partial ? 0 : (edit == .acBeforeStart ? 7 : 10))
            XCTAssertEqual(p.battery, edit == .zeroAfterAC ? 0 : ((partial || edit == .batteryBeforeStart) ? 7 : 12))
        }
    }

    func testOverrideObservedOffThenOnAgainDoesNotBelongToUs() throws {
        try withSession(policy: .all, source: .ac) { fixture, service, id in
            let p = fixture.power
            p.disabled = false
            let renewal = service.handle(connection: 1, operation: 2, sessionID: id)
            XCTAssertEqual(renewal.reason, "override-check-pending")
            p.disabled = true
            p.battery = 7
            let end = service.handle(connection: 1, operation: 3, sessionID: id)
            XCTAssertEqual(end.state, HelperControlReply.State.recoveryRequired.rawValue)
            XCTAssertEqual(end.reason, "restore-precondition-changed")
            XCTAssertEqual(p.setCalls, [])
            XCTAssertEqual(p.disabled, true)
            XCTAssertEqual(p.battery, 7)
            XCTAssertEqual(fixture.privateApplied()?.sessionID, id)
        }
    }

    func testReturnedOverrideStopsTimerRecovery() throws {
        try withSession(policy: .all, source: .battery) { fixture, service, id in
            let p = fixture.power
            p.ac = 7
            p.afterSetter = { [weak p] command in
                if command == "sleep=0" { p?.disabled = true }
            }
            let end = service.handle(connection: 1, operation: 3, sessionID: id)
            XCTAssertEqual(end.state, HelperControlReply.State.recoveryRequired.rawValue)
            XCTAssertEqual(p.setCalls, ["sleep=0"])
            XCTAssertEqual(p.ac, 7)
            XCTAssertEqual(p.battery, 0)
            XCTAssertEqual(fixture.privateApplied()?.sessionID, id)
        }
    }

    func testPreservationProofCannotHideMissingZeroOrUnselectedFields() {
        let cases: [(PreservedSleepTimers, SessionPowerPolicy, Int?, Int?, Bool)] = [
            (.ac, .pluggedInOnly, 7, nil, true), (.battery, .batteryOnly, nil, 7, true),
            (.both, .all, 7, 8, true), (.ac, .all, 7, 10, true), (.battery, .all, 10, 7, true),
            (.both, .pluggedInOnly, 7, 8, false), (.ac, .batteryOnly, 7, 10, false),
            (.ac, .all, nil, 10, false), (.ac, .all, 7, nil, false),
            (.ac, .all, 0, 10, false), (.ac, .all, 7, 0, false), (.ac, .all, 10, 10, false),
            (.battery, .all, 10, 1_441, false), (.battery, .all, 11, 7, false)
        ]
        for (reason, policy, ac, battery, valid) in cases {
            XCTAssertEqual(reason.matches(policy: policy, originalAC: policy.pluggedIn ? 10 : nil,
                                          originalBattery: policy.onBattery ? 10 : nil,
                                          ac: ac, battery: battery), valid)
        }
        XCTAssertFalse(PreservedSleepTimers.ac.matches(policy: .pluggedInOnly,
                                                        originalAC: nil, originalBattery: nil,
                                                        ac: 7, battery: nil))
    }

    func testTerminalReplyAndIndependentReadbackMustAgreeOnTheSameSession() throws {
        let id = UUID()
        let evidence = SessionSleepEvidence(sessionID: id, policy: .all, originalAC: 10, originalBattery: 10)
        let now = Date()
        let boot = try XCTUnwrap(BootIdentity.current())
        let current = MonotonicClock.seconds()
        let cause = PreservedSleepTimers.ac.rawValue
        func reply(session: UUID? = nil, reason: String? = nil, state: HelperControlReply.State = .terminal,
                   ac: Int? = 7, battery: Int? = 10, disabled: Bool = false,
                   power: HelperControlReply.Power = .ac, expiry: TimeInterval = 0) -> HelperControlReply {
            HelperControlReply(reason: reason ?? cause, sessionID: session ?? id,
                               expiryMonotonic: expiry, state: state, power: power,
                               sleepDisabled: disabled, acSleepMinutes: ac, batterySleepMinutes: battery)
        }
        func sample(state: String = "terminal", session: UUID? = nil, otherBoot: Bool = false,
                    stale: Bool = false, ac: Int? = 7, battery: Int? = 10,
                    disabled: Bool = false, verified: Bool = true, owned: UUID? = nil) -> PowerSnapshot {
            PowerSnapshot(source: .ac, sleepDisabled: disabled, sleepDisabledVerified: verified,
                          acIdleSleepMinutes: ac, batteryIdleSleepMinutes: battery,
                          preferences: .init(keepAwakeEnabled: false, allowBatteryKeepAwake: false),
                          helperArtifactsPresent: true, helperLoaded: true, helperNeedsUpdate: false,
                          legacyLoginItemPresent: false, legacyLoginItemLoaded: false,
                          activationLease: nil, ownedSessionID: owned,
                          helperStatus: .init(state: state, reason: cause, sessionID: session ?? id,
                                              updatedAt: now.addingTimeInterval(stale ? -90 : 0),
                                              bootID: otherBoot ? UUID().uuidString : boot,
                                              updatedMonotonic: current - (stale ? 90 : 0)),
                          systemBuild: ReleaseIdentity.qualifiedSystemBuild, systemBuildQualified: true,
                          bundleIntegrityValid: true, bundleVersionValid: true, checkedAt: now)
        }
        let accepted = reply()
        XCTAssertTrue(evidence.accepts(accepted))
        XCTAssertTrue(evidence.confirms(accepted, with: sample()))
        XCTAssertTrue(evidence.confirms(reply(power: .disconnected), with: sample()))
        XCTAssertTrue(evidence.confirmsTerminalStatus(sample()))
        XCTAssertTrue(evidence.accepts(reply(reason: "user-end", ac: 10)))
        for invalid in [reply(session: UUID()), reply(reason: "user-end"), reply(reason: "preserved-future"),
                        reply(reason: "preserved-battery-timer"), reply(state: .idle), reply(state: .active),
                        reply(state: .recoveryRequired), reply(ac: 0), reply(ac: nil), reply(battery: 0),
                        reply(battery: nil), reply(disabled: true), reply(power: .unknown), reply(expiry: 1)] {
            XCTAssertFalse(evidence.accepts(invalid))
            XCTAssertFalse(evidence.confirms(invalid, with: sample()))
        }
        for invalid in [sample(state: "recovery-required"), sample(session: UUID()), sample(ac: nil),
                        sample(battery: nil), sample(battery: 0), sample(ac: 0),
                        sample(disabled: true), sample(verified: false), sample(owned: UUID())] {
            XCTAssertFalse(evidence.confirms(accepted, with: invalid))
            XCTAssertFalse(evidence.confirmsTerminalStatus(invalid))
        }
        XCTAssertFalse(evidence.confirms(accepted, with: sample(ac: 8)))
        XCTAssertFalse(evidence.confirmsTerminalStatus(sample(otherBoot: true)))
        XCTAssertFalse(evidence.confirmsTerminalStatus(sample(stale: true)))
        XCTAssertFalse(evidence.confirmsTerminalStatus(sample(state: "inactive")))
        XCTAssertFalse(evidence.confirmsTerminalStatus(sample(state: "active")))
    }

    func testReadOnlyRecheckCanSettleLateCompletionWithoutAnotherSetter() throws {
        for ac in [true, false] {
            let policy: SessionPowerPolicy = ac ? .pluggedInOnly : .batteryOnly
            try withSession(policy: policy, source: ac ? .ac : .battery) { fixture, service, id in
                let p = fixture.power
                let setter = ac ? "ac=10" : "battery=10"
                p.failBeforeApplying = setter
                let stop = service.handle(connection: 1, operation: 3, sessionID: id)
                XCTAssertEqual(stop.state, HelperControlReply.State.recoveryRequired.rawValue)
                XCTAssertEqual(stop.reason, "owned-restore-indeterminate")
                XCTAssertTrue(StatusProjectionDispatcher.waitForIdleForTesting())
                p.failBeforeApplying = nil
                if ac { p.ac = 7 } else { p.battery = 7 }
                let altered = service.handle(connection: 1, operation: 5, sessionID: Self.zero)
                XCTAssertEqual(altered.state, HelperControlReply.State.recoveryRequired.rawValue)
                XCTAssertEqual(p.setCalls, ["sleep=0", setter])
                XCTAssertEqual(fixture.privateApplied()?.sessionID, id)
                if ac { p.ac = 10 } else { p.battery = 10 }
                let checked = service.handle(connection: 1, operation: 5, sessionID: Self.zero)
                XCTAssertEqual(checked.result, 0, checked.reason)
                XCTAssertEqual(checked.sessionID, id)
                XCTAssertEqual(checked.state, HelperControlReply.State.terminal.rawValue)
                XCTAssertEqual(p.setCalls, ["sleep=0", setter])
                XCTAssertEqual(fixture.store.appliedRecord(), .missing)
                XCTAssertEqual(fixture.store.proof()?.kind, .terminal)
            }
        }
    }

    func testTimerChangeOnFinalRenewalReadCannotBeReturnedAsVerified() throws {
        for ac in [true, false] {
            try withSession(policy: .all, source: ac ? .ac : .battery) { fixture, service, id in
                let p = fixture.power
                // The safety check saw zero. A separate writer runs before
                // the helper takes the power readings included in the reply.
                p.afterReadingTimers = { [weak p] in
                    p?.afterReadingTimers = nil
                    if ac { p?.ac = 7 } else { p?.battery = 7 }
                }
                let renewal = service.handle(connection: 1, operation: 2, sessionID: id)
                XCTAssertNotEqual(renewal.result, 0)
                XCTAssertEqual(renewal.state, HelperControlReply.State.terminal.rawValue)
                XCTAssertEqual(renewal.reason, ac ? "preserved-ac-timer" : "preserved-battery-timer")
                XCTAssertEqual(renewal.expiryMonotonic, 0)
                XCTAssertEqual(p.setCalls, ["sleep=0", ac ? "battery=10" : "ac=10"])
                XCTAssertEqual(ac ? p.ac : p.battery, 7)
                XCTAssertEqual(fixture.store.appliedRecord(), .missing)
            }
        }
    }

    func testAConfirmedEditOutranksAMissingSiblingAndStopsAutomaticReentry() throws {
        for ac in [true, false] {
            try withSession(policy: .all, source: .battery) { fixture, service, id in
                let p = fixture.power
                p.ac = ac ? 7 : nil
                p.battery = ac ? nil : 7
                service.reconcileForTesting()
                XCTAssertEqual(p.setCalls, [])
                XCTAssertEqual(fixture.store.privateLedger(RecoveryAuthorityStore.terminalBasename)?.last, id)
                XCTAssertEqual(fixture.store.proof()?.kind, .recoveryRequired)
                XCTAssertTrue(StatusProjectionDispatcher.waitForIdleForTesting())
                p.ac = 0
                p.battery = 0
                let relaunched = self.authority(fixture)
                _ = relaunched.prepareBeforeListening()
                let check = relaunched.handle(connection: 2, operation: 5, sessionID: Self.zero)
                XCTAssertEqual(check.state, HelperControlReply.State.recoveryRequired.rawValue)
                XCTAssertEqual(p.setCalls, [])
                XCTAssertEqual(fixture.privateApplied()?.sessionID, id)
            }
        }
    }

    func testAPlanThatNeverStartedCannotUndoSomebodyElsesPowerChange() throws {
        enum Interrupted { case cancelled, publicationUncertain }
        enum Edit { case sleep, ac, battery }
        for interruption in [Interrupted.cancelled, .publicationUncertain] {
            for edit in [Edit.sleep, .ac, .battery] {
                let fixture = try AuthorityFixture()
                defer {
                    XCTAssertTrue(StatusProjectionDispatcher.waitForIdleForTesting())
                    try? FileManager.default.removeItem(at: fixture.directory)
                }
                let p = fixture.power
                var allowed = true
                let service = HelperSessionAuthority(
                    configuration: fixture.configuration, power: p,
                    appliedStatePublish: { state, store, transaction, mayCommit in
                        let saved = store.publishApplied(state, transaction, mayCommit: mayCommit)
                        guard saved.isVerified else { return saved }
                        switch edit {
                        case .ac: p.ac = 0
                        case .battery: p.battery = 0
                        case .sleep: p.disabled = true
                        }
                        if interruption == .publicationUncertain { return .publishedButUnverified(.finalMetadata) }
                        allowed = false
                        return saved
                    }, recoveryStoreFactory: fixture.recoveryStoreFactory,
                    statusProjectionWriter: fixture.statusProjectionWriter, timerStarter: { _ in NSObject() })
                XCTAssertEqual(service.prepareBeforeListening(), .ready)
                let id = UUID()
                let reply = service.handle(connection: 1, operation: 1, sessionID: id,
                                           powerPolicy: .all, beginPermitted: { allowed })
                XCTAssertEqual(reply.state, HelperControlReply.State.recoveryRequired.rawValue)
                XCTAssertEqual(fixture.store.proof()?.kind, .recoveryRequired)
                XCTAssertEqual(fixture.store.privateLedger(RecoveryAuthorityStore.terminalBasename)?.last, id)
                XCTAssertEqual(fixture.privateApplied()?.sessionID, id)
                XCTAssertTrue(StatusProjectionDispatcher.waitForIdleForTesting())
                let restarted = authority(fixture)
                _ = restarted.prepareBeforeListening()
                _ = restarted.handle(connection: 2, operation: 5, sessionID: Self.zero)
                XCTAssertEqual(p.disabled, edit == .sleep)
                XCTAssertEqual(p.ac, edit == .ac ? 0 : 10)
                XCTAssertEqual(p.battery, edit == .battery ? 0 : 12)
                XCTAssertEqual(p.setCalls, [])
            }
        }
    }

    func testRestartCannotTreatAnIntentAsAConfirmedActivationOrReacquireANewZero() throws {
        for ac in [true, false] {
            for alreadyAtBaseline in [true, false] {
                try withSession(policy: .all, source: ac ? .ac : .battery) { fixture, _, id in
                    let p = fixture.power
                    if ac { p.ac = alreadyAtBaseline ? 10 : 7 }
                    else { p.battery = alreadyAtBaseline ? 10 : 7 }
                    p.afterSetter = { [weak p] setter in
                        guard setter == "sleep=0" else { return }
                        if ac { p?.ac = 0 } else { p?.battery = 0 }
                    }
                    let restarted = self.authority(fixture)
                    _ = restarted.prepareBeforeListening()
                    XCTAssertTrue(StatusProjectionDispatcher.waitForIdleForTesting())
                    XCTAssertEqual(fixture.privateApplied()?.sessionID, id)
                    XCTAssertEqual(fixture.store.proof()?.kind, .recoveryRequired)
                    XCTAssertEqual(ac ? p.ac : p.battery, alreadyAtBaseline ? 0 : 7)
                    XCTAssertFalse(p.setCalls.contains(ac ? "ac=10" : "battery=10"))
                    if !alreadyAtBaseline {
                        XCTAssertEqual(p.setCalls, [])
                        XCTAssertEqual(p.disabled, true)
                    }
                }
            }
        }
    }

    func testAwakeRequiresEverySelectedTimerAndIgnoresUnselectedOnes() {
        for policy in [SessionPowerPolicy.pluggedInOnly, .batteryOnly, .all] {
            for ac in [0, 7, nil] as [Int?] {
                for battery in [0, 7, nil] as [Int?] {
                    let reading = snapshot(policy: policy, ac: ac, battery: battery)
                    let valid = (!policy.pluggedIn || ac == 0) && (!policy.onBattery || battery == 0)
                    XCTAssertEqual(reading.sessionActive, valid)
                    XCTAssertEqual(reading.statusTitle == "Awake", valid)
                    XCTAssertEqual(reading.sessionPending, !valid)
                    XCTAssertFalse(reading.restoreRequired, "a presentation discrepancy cannot request a power change")
                }
            }
        }
    }

    func testChangingPreferencesCannotRedefineTheActiveSession() {
        let changed = snapshot(policy: .all, ac: 0, battery: 7).withPreferences(.disabled)
        XCTAssertEqual(changed.ownedPowerPolicy, .all)
        XCTAssertFalse(changed.sessionActive)
        XCTAssertTrue(changed.timerCheckPending)
        XCTAssertEqual(changed.statusTitle, "Timer changed")
        XCTAssertFalse(changed.restoreRequired)
        let acOnly = snapshot(policy: .pluggedInOnly, ac: 0, battery: 7)
        let both = PowerPreferences(keepAwakeEnabled: false, allowBatteryKeepAwake: true)
        XCTAssertTrue(acOnly.withPreferences(both).sessionActive)
        XCTAssertFalse(acOnly.withIndeterminateInstallationInventory(reason: "fixture").sessionActive)
        let unreadable = snapshot(policy: .all, ac: 0, battery: nil)
        XCTAssertEqual(unreadable.statusTitle, "Checking timers…")
        XCTAssertTrue(unreadable.systemSummary.contains("Battery idle sleep unavailable"))
    }

    private func snapshot(policy: SessionPowerPolicy, ac: Int?, battery: Int?) -> PowerSnapshot {
        let id = UUID(), now = Date()
        return PowerSnapshot(
            source: policy.pluggedIn ? .ac : .battery(percent: 67),
            sleepDisabled: true, sleepDisabledVerified: true,
            acIdleSleepMinutes: ac, batteryIdleSleepMinutes: battery,
            preferences: PowerPreferences(keepAwakeEnabled: false, allowBatteryKeepAwake: policy.onBattery,
                                          allowPluggedInKeepAwake: policy.pluggedIn),
            helperArtifactsPresent: true, helperLoaded: true, helperNeedsUpdate: false,
            legacyLoginItemPresent: false, legacyLoginItemLoaded: false,
            activationLease: nil, ownedSessionID: id,
            helperStatus: .init(state: "active", reason: "verified", sessionID: id, updatedAt: now),
            systemBuild: ReleaseIdentity.qualifiedSystemBuild, systemBuildQualified: true,
            bundleIntegrityValid: true, bundleVersionValid: true, checkedAt: now
        )
    }

    func testAChangeDuringCorrectionReservationVetoesRearmingOrUndoingIt() throws {
        for ac in [true, false] {
            for overrideReturns in [true, false] {
                try withSession(policy: .all, source: ac ? .ac : .battery) { fixture, service, id in
                    let p = fixture.power
                    p.disabled = false
                    var reads = 0
                    p.afterReadingTimers = { [weak p] in
                        reads += 1
                        // The safety tick and its confirmation read agreed.
                        // A writer changes power just as the budget is saved.
                        guard reads == 2 else { return }
                        p?.afterReadingTimers = nil
                        if overrideReturns { p?.disabled = true }
                        else if ac { p?.ac = 7 }
                        else { p?.battery = 7 }
                    }
                    service.reconcileForTesting()
                    XCTAssertEqual(fixture.store.recoveryBudgetRecord(), .valid(.init(sessionID: id, phase: .reserved)))
                    XCTAssertEqual(fixture.store.proof()?.kind, .recoveryRequired)
                    XCTAssertEqual(fixture.privateApplied()?.sessionID, id)
                    XCTAssertEqual(p.disabled, overrideReturns)
                    XCTAssertEqual(ac ? p.ac : p.battery, overrideReturns ? 0 : 7)
                    XCTAssertEqual(p.setCalls, [])
                    XCTAssertTrue(StatusProjectionDispatcher.waitForIdleForTesting())
                    _ = service.handle(connection: 1, operation: 5, sessionID: Self.zero)
                    XCTAssertEqual(p.setCalls, [])
                }
            }
        }
    }
}
