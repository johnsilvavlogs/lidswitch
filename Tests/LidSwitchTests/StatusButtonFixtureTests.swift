import AppKit
import XCTest
@testable import LidSwitch

final class StatusButtonFixtureTests: XCTestCase {
    @MainActor
    func testMenuPlacementClampsOnAnOffsetDisplay() async {
        let display = NSRect(x: -1440, y: 90, width: 1440, height: 810)
        func origin(_ x: CGFloat) -> NSPoint {
            LidSwitchStatusButton.origin(anchor: .init(x: x, y: 900, width: 24, height: 22),
                                         panel: .init(width: 368, height: 350), visible: display)
        }
        XCTAssertEqual(origin(-1440), NSPoint(x: -1432, y: 892))
        XCTAssertEqual(origin(-770), NSPoint(x: -942, y: 892))
        XCTAssertEqual(origin(-24), NSPoint(x: -376, y: 892))
    }

    @MainActor
    func testOrdinaryLaunchOffersControlsOnceAndBackgroundLaunchStaysQuiet() async {
        XCTAssertTrue(LidSwitchStatusButton.needsLaunchPanel(ordinaryLaunch: true, presented: false))
        XCTAssertFalse(LidSwitchStatusButton.needsLaunchPanel(ordinaryLaunch: true, presented: true))
        XCTAssertFalse(LidSwitchStatusButton.needsLaunchPanel(ordinaryLaunch: false, presented: false))
        XCTAssertFalse(LidSwitchStatusButton.needsLaunchPanel(ordinaryLaunch: false, presented: true))
    }

    @MainActor
    func testStatusChangesPreserveAccessibilityIdentityAndAction() async throws {
        let button = NSButton(frame: .zero)
        button.title = "Placeholder"
        let target = StatusButtonActionTarget()
        let action = #selector(StatusButtonActionTarget.openControlPanel)
        LidSwitchStatusButton.configure(button, target: target, action: action)

        let checking = PowerControllerDisplayContract.make(
            snapshot: .empty,
            operationPhase: .idle,
            isChecking: true
        )
        let recovery = PowerControllerDisplayContract.make(
            snapshot: .empty,
            operationPhase: .recoveryRequired,
            isChecking: false
        )

        var previousImage: NSImage?
        for status in [checking, recovery] {
            LidSwitchStatusButton.update(button, status: status)

            XCTAssertEqual(button.accessibilityIdentifier(), "com.johnsilva.LidSwitch.status")
            XCTAssertEqual(button.accessibilityLabel(), "LidSwitch")
            XCTAssertEqual(button.accessibilityValue() as? String, status.accessibilityState)
            XCTAssertEqual(button.title, "")
            XCTAssertTrue(button.toolTip?.contains(status.title) == true)
            XCTAssertEqual(button.imagePosition, .imageOnly)
            XCTAssertTrue(button.isEnabled)
            XCTAssertTrue(button.target === target)
            XCTAssertEqual(button.action, action)
            XCTAssertTrue(target.responds(to: action))

            let image = try XCTUnwrap(button.image)
            XCTAssertFalse(image === previousImage)
            previousImage = image
        }
        let deadline = Date().addingTimeInterval(900)
        let time = deadline.formatted(date: .omitted, time: .shortened)
        LidSwitchStatusButton.update(button, status: checking, deadline: deadline)
        XCTAssertEqual(button.toolTip, "LidSwitch · \(checking.title)\nTurns off at \(time)")
        XCTAssertEqual(button.accessibilityValue() as? String, checking.accessibilityState + " Turns off at \(time)")
        LidSwitchStatusButton.update(button, status: checking)
        XCTAssertFalse(button.toolTip?.contains(time) == true)
        XCTAssertEqual(button.accessibilityValue() as? String, checking.accessibilityState)
    }
}

private final class StatusButtonActionTarget: NSObject {
    @objc func openControlPanel() {}
}
