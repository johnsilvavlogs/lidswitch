import AppKit
import XCTest
@testable import LidSwitch

final class StatusButtonFixtureTests: XCTestCase {
    @MainActor
    func testMissingExtrasBarOffersControlsOnceWithoutReopeningADismissedPanel() async {
        XCTAssertFalse(LidSwitchStatusButton.needsLaunchPanel(presented: false, hasButton: true, hasExtrasBar: true))
        XCTAssertTrue(LidSwitchStatusButton.needsLaunchPanel(presented: false, hasButton: true, hasExtrasBar: false))
        XCTAssertTrue(LidSwitchStatusButton.needsLaunchPanel(presented: false, hasButton: false, hasExtrasBar: true))
        XCTAssertFalse(LidSwitchStatusButton.needsLaunchPanel(presented: true, hasButton: false, hasExtrasBar: false))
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
            XCTAssertEqual(button.imagePosition, .imageOnly)
            XCTAssertTrue(button.isEnabled)
            XCTAssertTrue(button.target === target)
            XCTAssertEqual(button.action, action)
            XCTAssertTrue(target.responds(to: action))

            let image = try XCTUnwrap(button.image)
            XCTAssertFalse(image === previousImage)
            previousImage = image
        }
    }
}

private final class StatusButtonActionTarget: NSObject {
    @objc func openControlPanel() {}
}
