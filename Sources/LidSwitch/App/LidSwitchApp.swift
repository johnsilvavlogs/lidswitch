import AppKit
import Combine
import Darwin
import SwiftUI

@main
struct LidSwitchApp: App {
    private let instanceLock: AppInstanceLock
    @NSApplicationDelegateAdaptor(LidSwitchApplicationDelegate.self) private var appDelegate
    @StateObject private var controller: PowerController
    @StateObject private var confirmationPresenter: NativeConfirmationPresenter

    init() {
        // Diagnostic/packaging commands must exit before a controller is created.
        // Production explicitly selects the authenticated raw-XPC client.
        DebugCommands.handleIfNeeded()
        do {
            guard let lock = try AppInstanceLock.acquireForCurrentUser() else {
                // No controller exists, so a losing launch cannot restore or
                // revoke the active owner's session during termination.
                exit(0)
            }
            instanceLock = lock
        } catch {
            FileHandle.standardError.write(Data("LidSwitch could not safely acquire its instance lock: \(error)\n".utf8))
            exit(EX_CANTCREAT)
        }
        let client = try? RawHelperControlClient.production()
        let controller = PowerController(sideEffects: .production(client: client))
        let confirmationPresenter = NativeConfirmationPresenter()
        _controller = StateObject(wrappedValue: controller)
        _confirmationPresenter = StateObject(wrappedValue: confirmationPresenter)
        LidSwitchApplicationDelegate.controller = controller
        LidSwitchApplicationDelegate.confirmationPresenter = confirmationPresenter
    }

    var body: some Scene {
        // AppKit owns the status button and the control window. Keep SwiftUI's
        // application lifecycle and standard menus without opening a scene at login.
        Settings { EmptyView() }
            .commands {
                CommandGroup(replacing: .appSettings) { }
            }
    }
}

@MainActor
final class LidSwitchApplicationDelegate: NSObject, NSApplicationDelegate {
    static weak var controller: PowerController?
    static weak var confirmationPresenter: NativeConfirmationPresenter?

    private var statusItem: NSStatusItem?
    private var statusObservation: AnyCancellable?
    private var controlPanelWindow: NSWindowController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let controller = Self.controller else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.autosaveName = LidSwitchStatusButton.identifier
        statusItem = item
        guard let button = item.button else { return }
        LidSwitchStatusButton.configure(button, target: self, action: #selector(openControlPanel))
        LidSwitchStatusButton.update(button, status: controller.displayedStatus)

        // @Published emits before its value changes. Read the complete display
        // state on the next main-queue turn, just as a SwiftUI view update would.
        statusObservation = controller.objectWillChange
            .receive(on: DispatchQueue.main)
            .compactMap { [weak controller] _ in controller?.displayedStatus }
            .removeDuplicates()
            .sink { [weak button] status in
                if let button { LidSwitchStatusButton.update(button, status: status) }
            }
    }

    // A menu-bar manager can press the button through Accessibility while its
    // view is offscreen. Use a regular window that needs no mouse event or anchor.
    @objc private func openControlPanel() {
        guard let controller = Self.controller,
              let confirmationPresenter = Self.confirmationPresenter else {
            return
        }
        if controlPanelWindow == nil {
            let hostingController = NSHostingController(
                rootView: LidSwitchPanel(
                    controller: controller,
                    confirmationPresenter: confirmationPresenter
                ).frame(width: 320)
            )
            let window = NSWindow(contentViewController: hostingController)
            window.title = "LidSwitch"
            window.identifier = NSUserInterfaceItemIdentifier("LidSwitchControlPanel")
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.collectionBehavior.insert(.moveToActiveSpace)
            window.center()
            controlPanelWindow = NSWindowController(window: window)
        }
        guard let window = controlPanelWindow?.window else { return }
        NSApp.activate(ignoringOtherApps: true)
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        controller.refresh()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openControlPanel()
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let controller = Self.controller else {
            return .terminateNow
        }
        if controller.consumeAuthorizedTermination() {
            return .terminateNow
        }

        guard controller.requiresTerminationCleanup else {
            return .terminateNow
        }
        controller.prepareForSystemTermination { restored in
            sender.reply(toApplicationShouldTerminate: restored)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        Self.controller?.revokeForImmediateTermination()
    }
}

@MainActor
enum LidSwitchStatusButton {
    static let identifier = "com.johnsilva.LidSwitch.status"

    static func configure(_ button: NSButton, target: AnyObject, action: Selector) {
        button.title = ""
        button.imagePosition = .imageOnly
        button.setAccessibilityIdentifier(identifier)
        button.setAccessibilityLabel("LidSwitch")
        button.target = target
        button.action = action
    }

    static func update(_ button: NSButton, status: PowerControllerDisplayContract) {
        button.image = NSImage(systemSymbolName: status.menuBarSymbol, accessibilityDescription: nil)
        button.setAccessibilityValue(status.accessibilityState)
    }
}
