import AppKit
import Darwin
import XCTest
@testable import LidSwitch

final class AutomaticLaunchAgentTests: XCTestCase {
    @MainActor
    func testOnlyTheSealedAgentArgumentShapesEnterTheObserver() async {
        func invocation(_ arguments: [String]) -> AutomaticLaunchAgent.Invocation { .init(arguments: arguments) }

        XCTAssertEqual(invocation([]), .application)
        XCTAssertEqual(invocation(["--automatic-start"]), .application)
        XCTAssertEqual(invocation(["--automatic-agent", "1"]), .agent(.pluggedInOnly))
        XCTAssertEqual(invocation(["--automatic-agent", "2"]), .agent(.batteryOnly))
        XCTAssertEqual(invocation(["--automatic-agent", "3"]), .agent(.all))
        XCTAssertEqual(invocation(["--automatic-agent", "01"]), .invalidAgent)
        XCTAssertEqual(invocation(["--automatic-agent"]), .invalidAgent)
        XCTAssertEqual(invocation(["--automatic-agent", "4"]), .invalidAgent)
        XCTAssertEqual(invocation(["--automatic-agent", "3", "--automatic-start"]), .invalidAgent)
        XCTAssertEqual(invocation(["ignored", "--automatic-agent", "3"]), .invalidAgent)
    }

    @MainActor
    func testOwnerMustBeTheInstalledGUIAndNotTheWatcher() async {
        let path = AutomaticLaunchAgent.applicationURL
        let otherPath = URL(fileURLWithPath: "/private/tmp/LidSwitch.app", isDirectory: true)
        let executable = path.appendingPathComponent("Contents/MacOS/LidSwitch")

        XCTAssertNotNil(owner())
        XCTAssertNil(owner(pid: 20))
        XCTAssertNil(owner(isApplication: false))
        XCTAssertNil(owner(bundleIdentifier: "com.example.other"))
        XCTAssertNil(owner(bundleURL: otherPath))
        XCTAssertNil(owner(executableURL: otherPath.appendingPathComponent("Contents/MacOS/LidSwitch")))
        XCTAssertNil(owner(executableURL: executable.deletingLastPathComponent()))
    }

    @MainActor
    func testAReusedPIDRequiresANewObservationButDuplicateEventsDoNot() async throws {
        var schedule = AutomaticLaunchAgent.LaunchSchedule()
        let now = ContinuousClock().now
        let first = try XCTUnwrap(owner(launchDate: Date(timeIntervalSince1970: 1)))
        let replacement = try XCTUnwrap(owner(launchDate: Date(timeIntervalSince1970: 2)))
        XCTAssertEqual(first.pid, replacement.pid)
        XCTAssertTrue(schedule.observe(first, at: now))
        XCTAssertFalse(schedule.observe(first, at: now))
        // A replacement can already be running when the main queue receives
        // the old instance's termination observation.
        XCTAssertTrue(schedule.observe(replacement, at: now.advanced(by: .seconds(1))))
        XCTAssertFalse(schedule.observe(replacement, at: now.advanced(by: .seconds(2))))
        XCTAssertNil(schedule.delay)
        XCTAssertFalse(schedule.beginIfEligible(true))
        XCTAssertTrue(schedule.observe(nil, at: now.advanced(by: .seconds(3))))
        XCTAssertEqual(schedule.delay, .seconds(1))
    }

    @MainActor
    func testLaunchIsQuietAndCannotSubstituteAnotherRunningCopy() async {
        XCTAssertEqual(AutomaticLaunchAgent.applicationURL.path, "/Applications/LidSwitch.app")
        let configuration = AutomaticLaunchAgent.openConfiguration()
        XCTAssertEqual(configuration.arguments, ["--automatic-start"])
        XCTAssertFalse(configuration.activates)
        XCTAssertFalse(configuration.addsToRecentItems)
        XCTAssertFalse(configuration.allowsRunningApplicationSubstitution)
        XCTAssertFalse(configuration.promptsUserIfNeeded)
        XCTAssertTrue(configuration.createsNewApplicationInstance)
    }

    @MainActor
    func testDelayedLaunchRechecksTheVetoAndExistingOwnerWithoutSpendingAnAttempt() async throws {
        var schedule = AutomaticLaunchAgent.LaunchSchedule()
        let now = ContinuousClock().now
        let gui = try XCTUnwrap(owner())

        XCTAssertEqual(schedule.delay, .seconds(1))
        XCTAssertFalse(schedule.beginIfEligible(false), "Explicit Off, Quit or revoked approval vetoes a queued launch")
        XCTAssertEqual(schedule.delay, .seconds(1))
        XCTAssertTrue(schedule.observe(gui, at: now))
        XCTAssertFalse(schedule.beginIfEligible(true), "A manual open won the race")
        XCTAssertFalse(schedule.observe(gui, at: now))
        XCTAssertTrue(schedule.observe(nil, at: now))
        XCTAssertEqual(schedule.delay, .seconds(1))
        XCTAssertTrue(schedule.beginIfEligible(true))
        XCTAssertFalse(schedule.beginIfEligible(true), "Only one open request can be in flight")
    }

    @MainActor
    func testRepeatedFailuresAreBoundedAndAHealthyOwnerRestoresTheBudget() async throws {
        var schedule = AutomaticLaunchAgent.LaunchSchedule()
        let now = ContinuousClock().now
        let gui = try XCTUnwrap(owner())

        let backoff: [Duration] = [.seconds(1), .seconds(3), .seconds(10)]
        var attemptTime = now
        for delay in backoff {
            XCTAssertEqual(schedule.delay, delay)
            XCTAssertTrue(schedule.beginIfEligible(true))
            attemptTime = attemptTime.advanced(by: delay)
            XCTAssertTrue(schedule.observe(gui, at: attemptTime))
            attemptTime = attemptTime.advanced(by: .seconds(1))
            XCTAssertTrue(schedule.observe(nil, at: attemptTime))
            schedule.finish()
        }
        XCTAssertNil(schedule.delay)
        XCTAssertFalse(schedule.beginIfEligible(true))

        XCTAssertTrue(schedule.observe(gui, at: attemptTime))
        XCTAssertTrue(schedule.observe(nil, at: attemptTime.advanced(by: .seconds(60))))
        XCTAssertEqual(schedule.delay, .seconds(1))
    }

    @MainActor
    func testSessionSwitchAndLogoutVetoAnAlreadyScheduledLaunch() async {
        var schedule = AutomaticLaunchAgent.LaunchSchedule()
        XCTAssertNotNil(schedule.delay)
        schedule.setSessionActive(false)
        XCTAssertNil(schedule.delay)
        XCTAssertFalse(schedule.beginIfEligible(true))
        schedule.setSessionActive(true)
        XCTAssertNotNil(schedule.delay)

        schedule.beginLogout()
        schedule.setSessionActive(true)
        XCTAssertNil(schedule.delay)
        XCTAssertFalse(schedule.beginIfEligible(true))
    }

    @MainActor
    private func owner(pid: pid_t = 10, launchDate: Date? = nil, bundleIdentifier: String = AppPaths.bundleIdentifier,
                       bundleURL: URL = AutomaticLaunchAgent.applicationURL, executableURL: URL? = nil,
                       isApplication: Bool = true) -> AutomaticLaunchAgent.Owner? {
        .init(pid: pid, launchDate: launchDate, bundleIdentifier: bundleIdentifier, bundleURL: bundleURL,
              executableURL: executableURL ?? AutomaticLaunchAgent.applicationURL.appendingPathComponent("Contents/MacOS/LidSwitch"),
              isApplication: isApplication, watcherPID: 20)
    }
}
