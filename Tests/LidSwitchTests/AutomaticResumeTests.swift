import CoreServices
import Foundation
import LidSwitchCore
import ServiceManagement
import XCTest
@testable import LidSwitch

final class AutomaticResumeTests: XCTestCase {
    @MainActor
    func testEnabledButUnlaunchedAgentIsRefreshedOnceWithoutEndingAwake() async throws {
        let fixture = try AutomaticFixture()
        fixture.enableObserverProbe()
        let controller = try await enrollWithMissingObserver(fixture)
        let session = try await acknowledge(controller, fixture, index: 1)
        try await wait {
            fixture.read { $0.events.contains("retire") && $0.observerReads >= 5 }
                && !controller.checkingAutomaticObserver
        }
        XCTAssertEqual(fixture.read { $0.events.filter { ["retire", "register"].contains($0) } },
                       ["register", "retire", "register"])
        XCTAssertEqual(fixture.read { $0.record?.sessionID }, session)
        XCTAssertEqual(fixture.read { $0.begins }, [session])
        XCTAssertEqual(fixture.read { $0.registration }, .enabled(.all))
        XCTAssertEqual(controller.automaticPhase, .enabled)
        XCTAssertEqual(controller.displayedStatus.title, "Awake")
        controller.setAutomaticResume(false)
        try await wait { controller.automaticPhase == .off }
    }

    @MainActor
    func testMissingObserverCannotReinstateARevokedRegistration() async throws {
        for revoke in [true, false] {
            let fixture = try AutomaticFixture()
            fixture.enableObserverProbe(grace: .milliseconds(150))
            let controller = try await enrollWithMissingObserver(fixture)
            let session = try await acknowledge(controller, fixture, index: 1)
            try await wait { controller.checkingAutomaticObserver && fixture.read { $0.observerReads > 0 } }
            if revoke { fixture.edit { $0.registration = .approval(.all) } }
            else { controller.setAutomaticResume(false) }
            try await wait { controller.automaticPhase == (revoke ? .approval : .off) }
            XCTAssertFalse(controller.checkingAutomaticObserver)
            XCTAssertEqual(controller.activeSessionIDForTesting, session)
            XCTAssertTrue(fixture.read { $0.disabled })
            XCTAssertFalse(fixture.read { $0.events.contains("retire") })
            XCTAssertEqual(fixture.read { $0.events.filter { $0 == "register" }.count }, 1)
        }
    }

    @MainActor
    func testObserverRepairHonorsOffDuringUnregister() async throws {
        let fixture = try AutomaticFixture()
        let hold = DispatchSemaphore(value: 0)
        defer { hold.signal() }
        fixture.edit { $0.holdRetire = hold }
        fixture.enableObserverProbe()
        let controller = try await enrollWithMissingObserver(fixture)
        let session = try await acknowledge(controller, fixture, index: 1)
        try await wait { fixture.read { $0.events.contains("retire") } }
        controller.setKeepAwakeEnabled(false)
        hold.signal()
        try await wait { controller.automaticPhase == .off && !controller.isBusy && !fixture.read { $0.disabled } }
        XCTAssertEqual(fixture.read { $0.begins }, [session])
        XCTAssertEqual(fixture.read { $0.registration }, .off)
        XCTAssertNil(fixture.read { $0.record })
        XCTAssertEqual(fixture.read { $0.events.filter { $0 == "register" }.count }, 1)
    }

    @MainActor
    func testSourceEditDuringRepairInstallsOnlyTheNewScope() async throws {
        let fixture = try AutomaticFixture()
        let hold = DispatchSemaphore(value: 0)
        defer { hold.signal() }
        fixture.edit { $0.holdRetire = hold }
        fixture.enableObserverProbe()
        let controller = try await enrollWithMissingObserver(fixture)
        let session = try await acknowledge(controller, fixture, index: 1)
        try await wait { fixture.read { $0.events.contains("retire") } }
        controller.setPowerPolicy(.batteryOnly)
        hold.signal()
        try await wait {
            controller.displayedStatus.title == "Paused" && !controller.checkingAutomaticObserver
                && fixture.read { $0.registration == .enabled(.batteryOnly) }
        }
        XCTAssertEqual(fixture.read { $0.events.filter { $0 == "register" }.count }, 2)
        XCTAssertEqual(fixture.read { $0.record?.policy }, .batteryOnly)
        XCTAssertEqual(fixture.read { $0.begins }, [session])
        XCTAssertFalse(fixture.read { $0.disabled })
        controller.setAutomaticResume(false)
        try await wait { controller.automaticPhase == .off }
    }

    @MainActor
    func testPersistentOrUncertainObserverFailureLeavesTheCurrentLeaseAlone() async throws {
        for uncertain in [false, true] {
            let fixture = try AutomaticFixture()
            fixture.enableObserverProbe()
            fixture.edit { $0.observerFails = true; $0.observerUncertain = uncertain }
            let controller = try await enrollWithMissingObserver(fixture)
            let session = try await acknowledge(controller, fixture, index: 1)
            try await wait {
                if case .stopped = controller.automaticPhase { return true }
                return false
            }
            XCTAssertEqual(fixture.read { $0.events.filter { $0 == "retire" }.count }, uncertain ? 0 : 1)
            XCTAssertEqual(fixture.read { $0.registration }, .off)
            XCTAssertNil(fixture.read { $0.record })
            XCTAssertEqual(controller.activeSessionIDForTesting, session)
            XCTAssertEqual(controller.displayedStatus.title, "Awake")
        }
    }

    @MainActor
    func testObserverRepairCompletesAcrossLogoutOrAnEligibleExpiry() async throws {
        for logout in [false, true] {
            let fixture = try AutomaticFixture()
            let hold = DispatchSemaphore(value: 0)
            defer { hold.signal() }
            fixture.edit { $0.holdRetire = hold }
            fixture.enableObserverProbe()
            let controller = try await enrollWithMissingObserver(fixture)
            let session = try await acknowledge(controller, fixture, index: 1)
            try await wait { fixture.read { $0.events.contains("retire") } }
            if logout {
                let restored = await withCheckedContinuation { continuation in
                    controller.prepareForSystemTermination(preservingAutomaticResume: true) {
                        continuation.resume(returning: $0)
                    }
                    hold.signal()
                }
                XCTAssertTrue(restored)
                XCTAssertEqual(fixture.read { $0.record?.orderlyEndID }, session)
            } else {
                fixture.edit { $0.close(session, reason: "expired") }
                controller.simulateHeartbeatEndForTesting(sessionID: session, reason: "lease-expired-before-renewal")
                hold.signal()
                let next = try await acknowledge(controller, fixture, index: 2)
                XCTAssertNotEqual(session, next)
            }
            XCTAssertEqual(fixture.read { $0.registration }, .enabled(.all))
            XCTAssertEqual(fixture.read { $0.events.filter { $0 == "retire" }.count }, 1)
        }
    }

    @MainActor
    func testPassiveReadNeverReinstallsAndFinalReadAcceptsALateObserver() async throws {
        for appears in [false, true] {
            let fixture = try AutomaticFixture()
            fixture.enableObserverProbe()
            fixture.edit {
                $0.firstReadFails = true
                $0.appearAfter = appears ? 3 : nil
            }
            let controller = fixture.controller()
            let session = try await acknowledge(controller, fixture, index: 1)
            try await wait {
                !controller.checkingAutomaticObserver && !controller.automaticPhase.changing
                    && fixture.read { $0.observerReads >= (appears ? 5 : 3) }
            }
            XCTAssertEqual(fixture.read { $0.registration }, appears ? .enabled(.all) : .off)
            XCTAssertEqual(controller.activeSessionIDForTesting, session)
            XCTAssertFalse(fixture.read { $0.events.contains("register") || $0.events.contains("retire") })
        }
    }

    @MainActor
    private func enrollWithMissingObserver(_ fixture: AutomaticFixture) async throws -> PowerController {
        fixture.edit { $0.registration = .off; $0.record = nil; $0.missNextLaunch = true }
        let controller = fixture.controller()
        controller.refresh()
        try await wait { controller.automaticPhase == .off && controller.canEnableAutomaticResume }
        controller.setAutomaticResume(true)
        return controller
    }

    func testRepairRequiresTheSamePolicyRecordAndAnAbsentObserver() throws {
        for issue in ["other-scope", "changed-record", "missing", "cancelled", "running", "ambiguous"] {
            let fixture = try AutomaticFixture()
            fixture.enableObserverProbe()
            let record = try XCTUnwrap(fixture.read { $0.record })
            let ticket = ObserverRepairTicket()
            switch issue {
            case "other-scope": fixture.edit { $0.registration = .enabled(.batteryOnly) }
            case "changed-record": fixture.edit { $0.record = nil }
            case "missing": fixture.edit { $0.registration = .off }
            case "cancelled": ticket.cancel()
            case "running": fixture.edit { $0.observerStarted = true }
            default: fixture.edit { $0.unregisterFails = true }
            }
            _ = fixture.service.refreshObserver(for: record, ticket: ticket)
            XCTAssertFalse(fixture.read { $0.events.contains("register") }, issue)
            XCTAssertEqual(fixture.read { $0.events.contains("retire") }, issue == "ambiguous", issue)
        }
    }

    func testOnlyOneOSApprovedPolicyCanAuthorizeAnExactRecord() throws {
        XCTAssertEqual(AutomaticLaunchRegistration.resolve { _ in .notRegistered }, .off)
        XCTAssertEqual(AutomaticLaunchRegistration.resolve { _ in .notFound }, .off)
        XCTAssertEqual(AutomaticLaunchRegistration.resolve { _ in .enabled }, .conflicting)
        for policy in AutomaticLaunchRegistration.policies {
            XCTAssertEqual(AutomaticLaunchRegistration.name(policy),
                           "com.johnsilva.LidSwitch.automatic.\(policy.rawValue).plist")
            XCTAssertEqual(AutomaticLaunchRegistration.resolve { $0 == policy ? .enabled : .notRegistered },
                           .enabled(policy))
            XCTAssertEqual(AutomaticLaunchRegistration.resolve { $0 == policy ? .requiresApproval : .notFound },
                           .approval(policy))
        }
        let fixture = try AutomaticFixture()
        let record = try XCTUnwrap(fixture.read { $0.record })
        fixture.edit { $0.registration = .off }
        XCTAssertEqual(fixture.service.inspect(), .off)
        fixture.edit { $0.registration = .enabled(.batteryOnly) }
        XCTAssertEqual(fixture.service.inspect(), .incomplete)
        fixture.edit { $0.registration = .approval(.all) }
        XCTAssertEqual(fixture.service.inspect(), .awaitingApproval(record))
        fixture.edit { $0.registration = .enabled(.all); $0.record = nil }
        XCTAssertEqual(fixture.service.inspect(), .incomplete)
    }

    func testNoConsentByRecordAloneAndNoBackgroundRegistrationOnFailure() throws {
        let fixture = try AutomaticFixture()
        let record = try XCTUnwrap(fixture.read { $0.record })
        fixture.edit { $0.registration = .off; $0.record = nil; $0.writeFails = true }
        XCTAssertEqual(fixture.service.enable(record), .incomplete)
        XCTAssertEqual(fixture.read { $0.events }, ["writeFailed"])
        fixture.edit { $0.writeFails = false; $0.registerFails = true }
        XCTAssertEqual(fixture.service.enable(record), .incomplete)
        XCTAssertNil(fixture.read { $0.record })
        fixture.edit { $0.registerFails = false }
        XCTAssertEqual(fixture.service.enable(record), .armed(record))
        fixture.edit { $0.registration = .off }
        XCTAssertEqual(fixture.service.advance(from: record, to: record), .incomplete)
        XCTAssertEqual(fixture.read { $0.registration }, .off)
        XCTAssertEqual(fixture.read { $0.events.filter { $0 == "register" }.count }, 2)
    }

    func testEitherIndependentVetoPreventsAnUnattendedStart() throws {
        for writeFails in [false, true] {
            let fixture = try AutomaticFixture()
            fixture.edit { $0.writeFails = writeFails; $0.unregisterFails = !writeFails }
            XCTAssertNil(fixture.service.disable().armed)
            XCTAssertNil(fixture.service.inspect().armed)
            XCTAssertEqual(fixture.read { $0.events }, [writeFails ? "writeFailed" : "disarm", "unregister"])
        }
    }

    func testARealTerminationRequiresMatchingOwnerTimerBootAndCause() throws {
        let fixture = try AutomaticFixture()
        let record = try XCTUnwrap(fixture.read { $0.record })
        func decision() -> AutomaticResumeDecision {
            AutomaticResumeDecision.evaluate(record, snapshot: fixture.snapshot(nil))
        }
        XCTAssertEqual(decision(), .start)
        fixture.edit { $0.reason = "user-end" }
        XCTAssertEqual(decision(), .stop)
        let logout = try XCTUnwrap(record.allowingOrderlyEnd(of: try XCTUnwrap(record.sessionID)))
        XCTAssertEqual(AutomaticResumeDecision.evaluate(logout, snapshot: fixture.snapshot(nil)), .start)
        fixture.edit { $0.reason = "peer-restore" }
        XCTAssertEqual(decision(), .stop)
        XCTAssertEqual(AutomaticResumeDecision.evaluate(logout, snapshot: fixture.snapshot(nil)), .start)
        fixture.edit { $0.reason = "preserved-battery-timer" }
        XCTAssertEqual(decision(), .stop)
        fixture.edit { $0.reason = "drift" }
        XCTAssertEqual(decision(), .stop)
        fixture.edit { $0.reason = "expired"; $0.battery = 8 }
        XCTAssertEqual(decision(), .stop)
        fixture.edit { $0.battery = 7; $0.ac = nil }
        XCTAssertEqual(decision(), .wait)
        fixture.edit { $0.ac = 5; $0.terminal = UUID() }
        XCTAssertEqual(decision(), .stop)
        fixture.edit { $0.terminal = record.sessionID; $0.boot = UUID().uuidString.lowercased() }
        XCTAssertEqual(decision(), .stop)
        fixture.edit { $0.boot = record.bootID; $0.status = "active" }
        XCTAssertEqual(decision(), .wait)
        fixture.edit { $0.status = "recovery-required" }
        XCTAssertEqual(decision(), .wait)
        fixture.edit { $0.status = "terminal"; $0.source = .unknown("transition") }
        XCTAssertEqual(decision(), .wait)
        fixture.edit { $0.source = .ac; $0.policy = .pluggedInOnly }
        XCTAssertEqual(decision(), .stop)
    }

    func testFreshIdleReadRejectsEachContradictionIndependently() throws {
        let record = try XCTUnwrap(AutomaticFixture().read { $0.record })
        let challenge = UUID()
        func accepts(id: UUID? = nil, state: HelperControlReply.State = .idle,
                     power: HelperControlReply.Power = .ac, reason: String = "idle",
                     expiry: TimeInterval = 0, disabled: Bool = false, ac: Int? = 5, battery: Int? = 7) -> Bool {
            AutomaticResumeDecision.accepts(.init(reason: reason, sessionID: id ?? challenge,
                expiryMonotonic: expiry, state: state, power: power, sleepDisabled: disabled,
                acSleepMinutes: ac, batterySleepMinutes: battery),
                challenge: challenge, record: record, source: .ac)
        }
        XCTAssertTrue(accepts())
        XCTAssertFalse(accepts(id: UUID()))
        XCTAssertFalse(accepts(state: .active))
        XCTAssertFalse(accepts(state: .terminal))
        XCTAssertFalse(accepts(power: .unknown))
        XCTAssertFalse(accepts(power: .disconnected))
        XCTAssertFalse(accepts(reason: "verified"))
        XCTAssertFalse(accepts(expiry: 1))
        XCTAssertFalse(accepts(disabled: true))
        XCTAssertFalse(accepts(ac: 0))
        XCTAssertFalse(accepts(battery: nil))
    }

    @MainActor
    func testSuccessfulResumeNeedsNoAttentionAndApprovalIsShownOnlyWhenNeeded() async throws {
        for phase in [AutomaticResumePhase.loading, .enabling, .enabled, .disabling, .off, .unavailable] {
            XCTAssertNil(phase.attentionDelay)
        }
        XCTAssertEqual(AutomaticResumePhase.approval.attentionDelay, .seconds(1))
        XCTAssertEqual(AutomaticResumePhase.incomplete.attentionDelay, .seconds(1))
        XCTAssertEqual(AutomaticResumePhase.verifying.attentionDelay, .seconds(45))
        let fixture = try AutomaticFixture()
        fixture.edit { $0.registration = .approval(.all) }
        let controller = fixture.controller()
        try await wait { controller.automaticPhase == .approval }
        controller.checkAutomaticRegistration()
        XCTAssertFalse(controller.keepAwakeRequested)
        fixture.edit { $0.registration = .enabled(.all) }
        try await wait {
            if controller.automaticPhase == .approval { controller.checkAutomaticRegistration() }
            return controller.automaticPhase == .verifying
        }
        _ = try await acknowledge(controller, fixture, index: 1)
        XCTAssertEqual(fixture.read { $0.begins.count }, 1)
    }

    @MainActor
    func testPristineHelperRequiresAuthenticatedIdleEvenWithNoPublishedStatus() async throws {
        let fixture = try AutomaticFixture()
        fixture.edit {
            $0.registration = .off
            $0.record = nil
            $0.terminal = nil
            $0.hasStatus = false
        }
        let controller = fixture.controller()
        controller.refresh()
        try await wait { controller.automaticPhase == .off && controller.canEnableAutomaticResume }
        controller.setAutomaticResume(true)
        _ = try await acknowledge(controller, fixture, index: 1)
        XCTAssertEqual(fixture.read { $0.events.filter { ["challenge", "begin"].contains($0) } }, ["challenge", "begin"])
        let committed = try XCTUnwrap(fixture.read { $0.record })
        fixture.edit { $0.disabled = false }
        XCTAssertEqual(AutomaticResumeDecision.evaluate(committed, snapshot: fixture.snapshot(nil)), .wait)
    }

    @MainActor
    func testManualQuitAndLogoutHaveDifferentIntent() async {
        for reason in [kAERestart, kAEShutDown, kAELogOut, kAEReallyLogOut] {
            XCTAssertTrue(LidSwitchApplicationDelegate.isLogout(reason: OSType(reason), recentlyAnnounced: false))
        }
        XCTAssertFalse(LidSwitchApplicationDelegate.isLogout(reason: nil, recentlyAnnounced: false))
        XCTAssertFalse(LidSwitchApplicationDelegate.isLogout(reason: OSType(kAEQuitAll), recentlyAnnounced: true))
        XCTAssertTrue(LidSwitchApplicationDelegate.isLogout(reason: nil, recentlyAnnounced: true))
    }

    @MainActor
    func testQuietLaunchRequiresNewOwnerEvenWhenPreviousReportIsOlderThanFreshnessWindow() async throws {
        let fixture = try AutomaticFixture()
        let old = fixture.read { $0.terminal }
        fixture.edit { $0.age = 60 }
        let controller = fixture.controller()
        let session = try await acknowledge(controller, fixture, index: 1)
        XCTAssertNotEqual(session, old)
        XCTAssertEqual(controller.displayedStatus.title, "Awake")
        XCTAssertEqual(fixture.read { $0.begins }, [session])
        XCTAssertEqual(fixture.read { $0.events.filter { ["challenge", "begin", "prepare-helper", "restore-sleep"].contains($0) } },
                       ["challenge", "begin"])
        XCTAssertFalse(controller.panelRefreshScheduledForTesting)
        controller.setKeepAwakeEnabled(false)
        try await wait { controller.automaticPhase == .off && !controller.isBusy }
        XCTAssertNil(fixture.read { $0.record })
        XCTAssertEqual(fixture.read { $0.registration }, .off)
        XCTAssertNil(controller.activeSessionIDForTesting)
        XCTAssertFalse(fixture.read { $0.disabled })
    }

    @MainActor
    func testNoAutomaticStartForOffVetoMissingHelperExternalEditsOrRevocation() async throws {
        for condition in ["off", "no-record", "missing", "edited", "other-owner", "disabled", "drift"] {
            let fixture = try AutomaticFixture()
            fixture.edit {
                switch condition {
                case "off": $0.registration = .off
                case "no-record": $0.record = nil
                case "missing": $0.ready = false
                case "edited": $0.reason = "preserved-ac-timer"; $0.ac = 12
                case "other-owner": $0.terminal = UUID()
                case "disabled": $0.registration = .approval(.all)
                default: $0.reason = "drift"
                }
            }
            let controller = fixture.controller()
            controller.refresh()
            try await wait { controller.automaticPhase != .loading && !controller.isBusy && !controller.isChecking }
            controller.powerEnvironmentChanged()
            try await wait { !controller.isChecking && !controller.isBusy }
            XCTAssertTrue(fixture.read { $0.begins.isEmpty }, condition)
            XCTAssertFalse(fixture.read { $0.events.contains("prepare-helper") }, condition)
            XCTAssertFalse(fixture.read { $0.events.contains("restore-sleep") }, condition)
            XCTAssertFalse(fixture.read { $0.events.contains("register") }, condition)
        }
    }

    @MainActor
    func testStartupDoesNotRaceRollbackOrRepeatedWakeAndPowerEvents() async throws {
        let fixture = try AutomaticFixture()
        fixture.edit { $0.disabled = true; $0.status = "active"; $0.reason = "renewed" }
        let controller = fixture.controller()
        try await wait { controller.automaticPhase == .verifying && !controller.isChecking }
        XCTAssertNotEqual(controller.displayedStatus.tone, .active)
        XCTAssertTrue(fixture.read { $0.begins.isEmpty })
        fixture.edit { $0.disabled = false; $0.status = "terminal"; $0.reason = "peer-process-invalid" }
        for _ in 0..<5 { controller.powerEnvironmentChanged() }
        _ = try await acknowledge(controller, fixture, index: 1)
        XCTAssertEqual(fixture.read { $0.begins.count }, 1)
        XCTAssertFalse(fixture.read { $0.events.contains("restore-sleep") })
    }

    @MainActor
    func testMissingProofIsReadOnlyUntilConfirmedAndOffVetoesPendingResume() async throws {
        let fixture = try AutomaticFixture()
        fixture.edit { $0.answer = false }
        let controller = fixture.controller()
        try await wait { fixture.read { $0.events.contains("challenge") } && !controller.isBusy }
        XCTAssertTrue(fixture.read { $0.begins.isEmpty })
        XCTAssertTrue(LidSwitchPanelPresentation(controller: controller).masterEnabled)
        controller.setKeepAwakeEnabled(false)
        try await wait { controller.automaticPhase == .off }
        fixture.edit { $0.answer = true }
        controller.powerEnvironmentChanged()
        try await wait { !controller.isChecking }
        XCTAssertFalse(controller.isKeepAwakeOn)
        XCTAssertTrue(fixture.read { $0.begins.isEmpty })
    }

    @MainActor
    func testOffAndQuitCancelAnInFlightChallengeBeforeAnyPowerChange() async throws {
        for quitting in [false, true] {
            let fixture = try AutomaticFixture()
            let release = DispatchSemaphore(value: 0)
            fixture.edit { $0.holdChallenge = release }
            let controller = fixture.controller()
            try await wait { fixture.read { $0.events.contains("challenge") } }
            if quitting { controller.quitSafely() } else { controller.setKeepAwakeEnabled(false) }
            fixture.edit { $0.holdChallenge = nil }
            release.signal()
            try await wait {
                controller.automaticPhase == .off && !controller.isBusy && !controller.isChecking
                    && (!quitting || fixture.read { $0.events.contains("terminate") })
            }
            XCTAssertTrue(fixture.read { $0.begins.isEmpty })
            XCTAssertNil(fixture.read { $0.record })
            XCTAssertFalse(fixture.read { $0.events.contains("lease-revoke") })
        }
    }

    @MainActor
    func testExpiredLeaseRestartsOnlyAfterExactSafeEndAndNeverReusesAUUID() async throws {
        let fixture = try AutomaticFixture()
        let controller = fixture.controller()
        let first = try await acknowledge(controller, fixture, index: 1)
        fixture.edit { $0.close(first, reason: "expired"); $0.terminal = UUID() }
        controller.simulateHeartbeatEndForTesting(sessionID: first, reason: "helper-terminal-expired")
        try await wait { controller.operationPhase == .recoveryRequired }
        XCTAssertEqual(fixture.read { $0.begins.count }, 1)
        XCTAssertEqual(controller.cleanupOwnerSessionIDForTesting, first)
        fixture.edit { $0.terminal = first }
        controller.refresh()
        let second = try await acknowledge(controller, fixture, index: 2)
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(fixture.read { $0.begins }, [first, second])
        fixture.edit { $0.close(second, reason: "drift") }
        controller.simulateHeartbeatEndForTesting(sessionID: second, reason: "helper-terminal-drift")
        try await wait { !controller.isBusy && !controller.automaticPhase.selected && !controller.automaticPhase.changing }
        controller.refresh()
        try await wait { !controller.isChecking }
        XCTAssertEqual(fixture.read { $0.begins.count }, 2)
        XCTAssertNil(fixture.read { $0.record })
    }

    @MainActor
    func testDisablingAutomaticResumeWhileAwakeLeavesOnlyThisGeneration() async throws {
        for revoke in [false, true] {
            let fixture = try AutomaticFixture(policy: .pluggedInOnly)
            let controller = fixture.controller()
            let first = try await acknowledge(controller, fixture, index: 1)
            if revoke {
                fixture.edit { $0.registration = .approval(.pluggedInOnly) }
                controller.checkAutomaticRegistration()
            } else {
                controller.setAutomaticResume(false)
            }
            try await wait { controller.automaticPhase == (revoke ? .approval : .off) }
            XCTAssertEqual(controller.activeSessionIDForTesting, first)
            XCTAssertEqual(controller.displayedStatus.tone, .active)
            fixture.edit { $0.source = .battery(percent: 63); $0.close(first, reason: "ac-disconnect") }
            controller.simulateHeartbeatEndForTesting(sessionID: first, reason: "helper-terminal-ac-disconnect")
            try await wait { !controller.isBusy && !controller.isChecking }
            XCTAssertFalse(controller.keepAwakeRequested)
            fixture.edit { $0.source = .ac }
            controller.powerEnvironmentChanged()
            try await wait { !controller.isBusy && !controller.isChecking }
            XCTAssertEqual(fixture.read { $0.begins }, [first])
            XCTAssertFalse(fixture.read { $0.disabled })
        }
    }

    @MainActor
    func testOnlyVerifiedLiveSourceExclusionCanRearmAfterPeerRestore() async throws {
        let fixture = try AutomaticFixture(policy: .pluggedInOnly)
        let controller = fixture.controller()
        let first = try await acknowledge(controller, fixture, index: 1)
        fixture.edit { $0.source = .battery(percent: 67); $0.close(first, reason: "peer-restore") }
        controller.simulateHeartbeatEndForTesting(sessionID: first, reason: "power-disconnected")
        try await wait { controller.displayedStatus.title == "Paused" && controller.automaticPhase == .enabled }
        XCTAssertEqual(fixture.read { $0.record?.orderlyEndID }, first)
        fixture.edit { $0.source = .ac }
        controller.powerEnvironmentChanged()
        let second = try await acknowledge(controller, fixture, index: 2)
        XCTAssertNotEqual(first, second)
        XCTAssertNil(fixture.read { $0.record?.orderlyEndID })
    }

    @MainActor
    func testInterruptedFirstReservationChecksItsUUIDBeforeReplacingIt() async throws {
        for cancelled in [false, true] {
            let fixture = try AutomaticFixture()
            let reserved = UUID()
            fixture.edit {
                $0.record = AutomaticResumeRecord(policy: .all, bootID: $0.boot, sessionID: nil,
                                                   ac: 5, battery: 7, pendingID: reserved)
                $0.hasStatus = false
                $0.terminal = cancelled ? reserved : nil
                $0.reason = cancelled ? "peer-restore" : "idle"
            }
            let controller = fixture.controller()
            if cancelled {
                try await wait { !controller.automaticPhase.selected && !controller.automaticPhase.changing }
                XCTAssertTrue(fixture.read { $0.begins.isEmpty })
                XCTAssertNil(fixture.read { $0.record })
            } else {
                let new = try await acknowledge(controller, fixture, index: 1)
                XCTAssertNotEqual(new, reserved)
                XCTAssertEqual(fixture.read { $0.challenges.count }, 2)
            }
            XCTAssertEqual(fixture.read { $0.challenges.first }, reserved)
        }
    }

    @MainActor
    func testRevokedOrCancelledAutomaticPauseCannotBecomeAManualStart() async throws {
        for revoke in [false, true] {
            let fixture = try AutomaticFixture(policy: .batteryOnly)
            let controller = fixture.controller()
            try await wait { controller.displayedStatus.title == "Paused" }
            if revoke {
                fixture.edit { $0.registration = .approval(.batteryOnly) }
                controller.checkAutomaticRegistration()
            } else {
                controller.setAutomaticResume(false)
            }
            try await wait { controller.automaticPhase == (revoke ? .approval : .off) }
            XCTAssertFalse(controller.keepAwakeRequested)
            fixture.edit { $0.source = .battery(percent: 81) }
            controller.powerEnvironmentChanged()
            try await wait { !controller.isBusy && !controller.isChecking }
            XCTAssertFalse(controller.isKeepAwakeOn)
            XCTAssertTrue(fixture.read { $0.begins.isEmpty })
        }
    }

    @MainActor
    func testOffTimerCancellationAndQuitDefeatADelayedTimerEvenWithoutAnOwner() async throws {
        for action in ["off", "cancel", "quit"] {
            let fixture = try AutomaticFixture(policy: .batteryOnly)
            let controller = fixture.controller()
            try await wait { controller.displayedStatus.title == "Paused" && controller.canSetAutoStop }
            let release = DispatchSemaphore(value: 0)
            fixture.edit { $0.holdDisarm = release }
            controller.setAutoStop(after: 60)
            try await wait { fixture.read { $0.events.contains("disarming") } }
            switch action {
            case "off": controller.setKeepAwakeEnabled(false)
            case "quit": controller.quitSafely()
            default: controller.setAutoStop(after: nil)
            }
            fixture.edit { $0.source = .battery(percent: 72); $0.holdDisarm = nil }
            controller.powerEnvironmentChanged()
            release.signal()
            try await wait { controller.automaticPhase == .off && !controller.isBusy && !controller.isChecking }
            controller.refresh()
            try await wait { !controller.isBusy && !controller.isChecking }
            XCTAssertFalse(controller.keepAwakeRequested)
            XCTAssertNil(controller.autoStopDate)
            XCTAssertTrue(fixture.read { $0.begins.isEmpty })
        }
    }

    @MainActor
    func testInterruptedBeginAcceptsOnlyItsTwoPossibleGenerationsAndUsesANewUUID() async throws {
        for reachedHelper in [true, false] {
            let fixture = try AutomaticFixture()
            let before = try XCTUnwrap(fixture.read { $0.terminal })
            let original = fixture.controller()
            try await wait { fixture.read { $0.begins.count == 1 } && !original.startWorkPendingForTesting }
            let candidate = try XCTUnwrap(fixture.read { $0.begins.first })
            XCTAssertEqual(fixture.read { $0.record?.sessionID }, before)
            XCTAssertEqual(fixture.read { $0.record?.pendingID }, candidate)
            XCTAssertEqual(fixture.read { $0.events.filter { ["arm", "begin"].contains($0) } }, ["arm", "begin"])
            fixture.edit { $0.close(reachedHelper ? candidate : before, reason: "peer-process-invalid") }
            let replacement = fixture.controller()
            let next = try await acknowledge(replacement, fixture, index: 2)
            XCTAssertNotEqual(next, candidate)
            XCTAssertNotEqual(next, before)
            XCTAssertNil(fixture.read { $0.record?.pendingID })
        }
    }

    @MainActor
    func testDelayedHeartbeatUsesAnExactTerminalChallengeBeforeResuming() async throws {
        let fixture = try AutomaticFixture()
        let controller = fixture.controller()
        let first = try await acknowledge(controller, fixture, index: 1)
        fixture.edit { $0.close(first, reason: "expired"); $0.age = 70 }
        controller.simulateHeartbeatEndForTesting(sessionID: first, reason: "lease-expired-before-renewal")
        let next = try await acknowledge(controller, fixture, index: 2)
        XCTAssertNotEqual(first, next)
        XCTAssertEqual(fixture.read { $0.events.filter { ["challenge", "terminal-read", "begin", "end"].contains($0) } },
                       ["challenge", "begin", "terminal-read", "challenge", "begin"])
    }

    @MainActor
    func testDeniedSourcePausesThenResumesOnBatteryWithNoAdministratorAction() async throws {
        let fixture = try AutomaticFixture(policy: .batteryOnly)
        let controller = fixture.controller()
        try await wait { controller.displayedStatus.title == "Paused" }
        XCTAssertEqual(controller.automaticPhase, .enabled)
        XCTAssertTrue(fixture.read { $0.begins.isEmpty })
        fixture.edit { $0.source = .battery(percent: 82) }
        controller.powerEnvironmentChanged()
        _ = try await acknowledge(controller, fixture, index: 1)
        XCTAssertEqual(fixture.read { $0.policies }, [.batteryOnly])
        XCTAssertFalse(fixture.read { $0.events.contains("prepare-helper") })
    }

    @MainActor
    func testExplicitEnableFromOffUsesOneStartAndAChangeOfScopeIsSerial() async throws {
        let fixture = try AutomaticFixture()
        fixture.edit { $0.registration = .off; $0.record = nil; $0.terminal = nil; $0.status = "inactive" }
        let controller = fixture.controller()
        controller.refresh()
        try await wait { controller.automaticPhase == .off && controller.canEnableAutomaticResume }
        controller.setAutomaticResume(true)
        let first = try await acknowledge(controller, fixture, index: 1)
        controller.setPowerPolicy(.batteryOnly)
        try await wait { controller.displayedStatus.title == "Paused" }
        XCTAssertEqual(fixture.read { $0.registration }, .enabled(.batteryOnly))
        XCTAssertEqual(fixture.read { $0.record?.policy }, .batteryOnly)
        XCTAssertEqual(fixture.read { $0.begins }, [first])
        XCTAssertEqual(fixture.read { $0.events.filter { ["register", "end", "save", "unregister"].contains($0) } },
                       ["register", "end", "save", "unregister", "register"])
        fixture.edit { $0.source = .battery(percent: 55) }
        controller.powerEnvironmentChanged()
        _ = try await acknowledge(controller, fixture, index: 2)
        XCTAssertEqual(fixture.read { $0.policies }, [.all, .batteryOnly])
    }

    @MainActor
    func testExcludedSourceDuringTimerDisarmCannotTurnRequestIntoAnUntimedRestart() async throws {
        enum Order: CaseIterable {
            case timerInstalled, interrupted, interruptedThenOff
        }

        for order in Order.allCases {
            let clock = SwitchFixtureAutoStopClock()
            let fixture = try AutomaticFixture(policy: .pluggedInOnly)
            let controller = fixture.controller(autoStopClock: clock.dependencies)
            let first = try await acknowledge(controller, fixture, index: 1)
            XCTAssertTrue(controller.canSetAutoStop)

            let release = DispatchSemaphore(value: 0)
            defer { release.signal() }
            fixture.edit { $0.holdDisarm = release }
            controller.setAutoStop(after: 60)
            try await wait { fixture.read { $0.events.contains("disarming") } }
            XCTAssertNil(controller.autoStopDate)

            if order == .timerInstalled {
                fixture.edit { $0.holdDisarm = nil }
                release.signal()
                try await wait { controller.automaticPhase == .off && controller.autoStopDate != nil }
            }

            fixture.edit {
                $0.source = .battery(percent: 63)
                $0.close(first, reason: "ac-disconnect")
            }
            controller.simulateHeartbeatEndForTesting(sessionID: first, reason: "helper-terminal-ac-disconnect")
            if order == .interruptedThenOff { controller.setKeepAwakeEnabled(false) }
            if order != .timerInstalled {
                fixture.edit { $0.holdDisarm = nil }
                release.signal()
            }

            try await wait { controller.automaticPhase == .off && !controller.isBusy && !controller.isChecking }
            XCTAssertNil(fixture.read { $0.record })
            XCTAssertEqual(fixture.read { $0.registration }, .off)
            XCTAssertEqual(controller.keepAwakeRequested, order == .timerInstalled, "\(order)")
            XCTAssertEqual(controller.autoStopDate != nil, order == .timerInstalled, "\(order)")

            clock.advance(by: .seconds(61))
            fixture.edit { $0.source = .ac }
            controller.powerEnvironmentChanged()
            try await wait {
                !controller.isChecking
                    && (!controller.isBusy || (controller.activeSessionIDForTesting != nil
                                               && !controller.startWorkPendingForTesting))
            }
            XCTAssertEqual(fixture.read { $0.begins }, [first], "\(order)")
            XCTAssertFalse(controller.isKeepAwakeOn, "\(order)")
            XCTAssertNil(controller.autoStopDate)

            if controller.isKeepAwakeOn {
                controller.setKeepAwakeEnabled(false)
                try await wait { !controller.isBusy && !controller.isChecking }
            }
        }
    }

    @MainActor
    func testTimerDisarmsDurablyAndCannotBecomeUnlimitedOnRestart() async throws {
        let fixture = try AutomaticFixture()
        let controller = fixture.controller()
        _ = try await acknowledge(controller, fixture, index: 1)
        XCTAssertTrue(controller.canSetAutoStop)
        controller.setAutoStop(after: 60)
        try await wait { controller.autoStopDate != nil }
        XCTAssertEqual(controller.automaticPhase, .off)
        XCTAssertNil(fixture.read { $0.record })
        XCTAssertEqual(fixture.read { $0.registration }, .off)
        XCTAssertFalse(controller.canEnableAutomaticResume)
        controller.setKeepAwakeEnabled(false)
        try await wait { !controller.isBusy && !controller.isChecking }
        let next = fixture.controller()
        next.refresh()
        try await wait { next.automaticPhase == .off && !next.isChecking }
        XCTAssertFalse(next.isKeepAwakeOn)
        XCTAssertEqual(fixture.read { $0.begins.count }, 1)
    }

    @MainActor
    func testAutomaticEnrollmentWhileAwakeDoesNotInterruptAndQuitStopsFutureStarts() async throws {
        let fixture = try AutomaticFixture()
        fixture.edit { $0.registration = .off; $0.record = nil }
        let controller = fixture.controller()
        controller.refresh()
        try await wait { controller.automaticPhase == .off && !controller.isChecking }
        controller.setKeepAwakeEnabled(true)
        try await wait { fixture.read { $0.begins.count == 1 } && !controller.startWorkPendingForTesting }
        let session = try XCTUnwrap(controller.activeSessionIDForTesting)
        controller.simulateHeartbeatAcknowledgeForTesting(sessionID: session, epoch: controller.sessionEpochForTesting)
        try await wait { controller.canEnableAutomaticResume }
        controller.setAutomaticResume(true)
        try await wait { controller.automaticPhase == .enabled }
        XCTAssertEqual(fixture.read { $0.record?.sessionID }, session)
        XCTAssertEqual(fixture.read { $0.begins }, [session])
        controller.quitSafely()
        try await wait { fixture.read { $0.events.contains("terminate") } }
        XCTAssertFalse(fixture.read { $0.disabled })
        XCTAssertEqual(fixture.read { $0.registration }, .off)
        XCTAssertNil(fixture.read { $0.record })
    }

    @MainActor
    func testLogoutEndsOldAuthorityAndLoginNegotiatesANewSession() async throws {
        let fixture = try AutomaticFixture()
        let controller = fixture.controller()
        let first = try await acknowledge(controller, fixture, index: 1)
        let restored = await withCheckedContinuation { continuation in
            controller.prepareForSystemTermination(preservingAutomaticResume: true) { continuation.resume(returning: $0) }
        }
        XCTAssertTrue(restored)
        XCTAssertFalse(fixture.read { $0.disabled })
        XCTAssertEqual(fixture.read { $0.registration }, .enabled(.all))
        XCTAssertEqual(fixture.read { $0.record?.sessionID }, first)
        XCTAssertEqual(fixture.read { $0.record?.orderlyEndID }, first)
        let next = fixture.controller()
        let second = try await acknowledge(next, fixture, index: 2)
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(fixture.read { $0.begins }, [first, second])
    }

    @MainActor
    private func acknowledge(_ controller: PowerController, _ fixture: AutomaticFixture, index: Int) async throws -> UUID {
        try await wait {
            fixture.read { $0.begins.count == index } && controller.activeSessionIDForTesting != nil
                && !controller.startWorkPendingForTesting
        }
        let session = try XCTUnwrap(controller.activeSessionIDForTesting)
        XCTAssertNotEqual(controller.displayedStatus.tone, .active)
        controller.simulateHeartbeatAcknowledgeForTesting(sessionID: session, epoch: controller.sessionEpochForTesting)
        try await wait {
            !controller.isBusy && !controller.isChecking && controller.displayedStatus.tone == .active
                && fixture.read { $0.record?.sessionID == session }
        }
        return session
    }

    @MainActor
    private func wait(file: StaticString = #filePath, line: UInt = #line,
                      _ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock().now.advanced(by: .seconds(5))
        while !condition() {
            if ContinuousClock().now >= deadline {
                XCTFail("The controller did not converge", file: file, line: line)
                throw AutomaticFixture.Failure.timeout
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

private final class AutomaticFixture: @unchecked Sendable {
    enum Failure: Error { case timeout, refused }
    struct State {
        var registration: AutomaticRegistration
        var record: AutomaticResumeRecord?
        var policy: SessionPowerPolicy
        var terminal: UUID?
        var boot: String
        var reason = "peer-process-invalid"
        var status = "terminal"
        var hasStatus = true
        var source = PowerSource.ac
        var ac: Int? = 5
        var battery: Int? = 7
        var disabled = false
        var ready = true
        var age: TimeInterval = 0
        var answer = true
        var writeFails = false
        var registerFails = false
        var unregisterFails = false
        var observerStarted = false
        var observerUncertain = false
        var observerFails = false
        var firstReadFails = false
        var missNextLaunch = false
        var appearAfter: Int?
        var observerReads = 0
        var holdRetire: DispatchSemaphore?
        var holdChallenge: DispatchSemaphore?
        var holdDisarm: DispatchSemaphore?
        var events: [String] = []
        var begins: [UUID] = []
        var challenges: [UUID] = []
        var policies: [SessionPowerPolicy] = []

        mutating func close(_ session: UUID, reason: String) {
            terminal = session
            disabled = false
            status = "terminal"
            self.reason = reason
        }
    }

    private let lock = NSLock()
    private var state: State
    private var observer: AutomaticResumeService.Observer?

    func enableObserverProbe(grace: Duration = .milliseconds(60)) {
        observer = .init(readPID: { [weak self] policy in
            guard let self else { throw Failure.refused }
            self.edit {
                $0.observerReads += 1
                if $0.appearAfter == $0.observerReads { $0.observerStarted = true }
            }
            if self.read({ $0.observerUncertain || ($0.firstReadFails && $0.observerReads == 1) }) {
                throw Failure.refused
            }
            return self.read { $0.observerStarted && $0.registration == .enabled(policy) } ? getpid() : nil
        }, retire: { [weak self] policy in
            guard let self else { return false }
            self.edit { $0.events.append("retire") }
            if let hold = self.read({ $0.holdRetire }) { _ = hold.wait(timeout: .now() + 4) }
            guard self.read({ !$0.unregisterFails && $0.registration == .enabled(policy) }) else { return false }
            self.edit { $0.registration = .off }
            return true
        }, grace: grace)
    }

    init(policy: SessionPowerPolicy = .all) throws {
        let session = UUID()
        let boot = try XCTUnwrap(BootIdentity.current())
        let record = try XCTUnwrap(AutomaticResumeRecord(policy: policy, bootID: boot, sessionID: session,
            ac: policy.pluggedIn ? 5 : nil, battery: policy.onBattery ? 7 : nil))
        state = State(registration: .enabled(policy), record: record, policy: policy, terminal: session, boot: boot)
    }

    func read<T>(_ block: (State) -> T) -> T { lock.withLock { block(state) } }
    func edit(_ block: (inout State) -> Void) { lock.withLock { block(&state) } }

    var service: AutomaticResumeService {
        AutomaticResumeService(registration: { self.read { $0.registration } },
            register: { policy in
                self.edit {
                    $0.events.append("register")
                    $0.observerStarted = !$0.observerFails && !$0.missNextLaunch
                    $0.missNextLaunch = false
                    if !$0.registerFails { $0.registration = .enabled(policy) }
                }
            }, unregister: {
                self.edit {
                    $0.events.append("unregister")
                    if !$0.unregisterFails { $0.registration = .off }
                }
            }, readRecord: { self.read { $0.record } },
            writeRecord: { record in
                if record == nil, let hold = self.read({ $0.holdDisarm }) {
                    self.edit { $0.events.append("disarming") }
                    _ = hold.wait(timeout: .now() + 4)
                }
                if self.read({ $0.writeFails }) {
                    self.edit { $0.events.append("writeFailed") }
                    throw Failure.refused
                }
                self.edit { $0.record = record; $0.events.append(record == nil ? "disarm" : "arm") }
            }, observer: observer)
    }

    func snapshot(_ owner: UUID?) -> PowerSnapshot {
        read { state in
            let live = state.disabled && owner != nil
            let status = HelperStatusRecord(state: live ? "active" : state.status,
                reason: live ? "renewed" : state.reason, sessionID: live ? owner : state.terminal,
                updatedAt: Date().addingTimeInterval(live ? 0 : -state.age), bootID: state.boot,
                updatedMonotonic: MonotonicClock.seconds() - (live ? 0 : state.age))
            return PowerSnapshot(source: state.source, sleepDisabled: state.disabled, sleepDisabledVerified: true,
                acIdleSleepMinutes: live && state.policy.pluggedIn ? 0 : state.ac,
                batteryIdleSleepMinutes: live && state.policy.onBattery ? 0 : state.battery,
                preferences: PowerPreferences(keepAwakeEnabled: false,
                    allowBatteryKeepAwake: state.policy.onBattery, allowPluggedInKeepAwake: state.policy.pluggedIn),
                helperArtifactsPresent: state.ready, helperLoaded: state.ready, helperNeedsUpdate: false,
                legacyLoginItemPresent: false, legacyLoginItemLoaded: false, activationLease: nil,
                ownedSessionID: owner, helperStatus: live || state.hasStatus ? status : nil,
                systemBuild: "fixture", systemBuildQualified: true,
                bundleIntegrityValid: true, bundleVersionValid: true, checkedAt: Date())
        }
    }

    private func idleReply(_ session: UUID, terminal: Bool) -> HelperControlReply {
        read {
            HelperControlReply(reason: terminal ? $0.reason : "idle", sessionID: session, expiryMonotonic: 0,
                state: terminal ? .terminal : .idle, power: $0.source.isAC ? .ac : .disconnected,
                sleepDisabled: $0.disabled, acSleepMinutes: $0.ac, batterySleepMinutes: $0.battery)
        }
    }

    @MainActor
    func controller(autoStopClock: SessionAutoStopClock = .continuous) -> PowerController {
        var effects = PowerControllerSideEffects.recordingFixture({ event in
            self.edit { $0.events.append(event) }
        }, terminalResolution: { id, _ in
            self.edit { $0.events.append("end"); $0.close(id, reason: "user-end") }
            return .terminated(self.idleReply(id, terminal: true))
        })
        effects.writePowerPreferences = { preferences in
            guard let policy = preferences.sessionPowerPolicy else { throw Failure.refused }
            self.edit { $0.policy = policy; $0.events.append("save") }
        }
        effects.inspectDetachedIdle = { id, _ in
            let prior = self.read { $0.terminal == id && $0.status == "terminal" }
            self.edit { $0.challenges.append(id); $0.events.append(prior ? "terminal-read" : "challenge") }
            if let hold = self.read({ $0.holdChallenge }) { _ = hold.wait(timeout: .now() + 4) }
            guard self.read({ $0.answer }) else { throw Failure.timeout }
            return self.idleReply(id, terminal: prior)
        }
        effects.issueLeaseWithPolicy = { id, policy, _ in
            self.edit { $0.events.append("begin"); $0.begins.append(id); $0.policies.append(policy); $0.disabled = true }
            let now = MonotonicClock.seconds()
            return .issued(ActivationLease(sessionID: id, bootID: "fixture", expiresAt: Date().addingTimeInterval(30),
                issuedMonotonic: now, expiresMonotonic: now + 30, ownerUID: 501, systemBuild: "fixture"))
        }
        effects.makeHeartbeatWithPolicy = { _, _, _, _, _ in nil }
        return PowerController(bootstrap: false, snapshotProvider: { self.snapshot($0) },
            sideEffects: effects, automaticService: service, safeRollbackWaiter: { self.snapshot(nil) },
            restoreVerificationWaiter: { self.snapshot(nil) }, autoStopClock: autoStopClock,
            announcementHandler: { _ in })
    }
}
