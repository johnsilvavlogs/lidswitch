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
final class LidSwitchApplicationDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    static weak var controller: PowerController?
    static weak var confirmationPresenter: NativeConfirmationPresenter?

    private var statusItem: NSStatusItem?
    private var statusObservation: AnyCancellable?
    private var wakeObservation: AnyCancellable?
    private var recoveryObservation: AnyCancellable?
    private var recoverySource: DispatchSourceFileSystemObject?
    private var recoveryRefresh: Task<Void, Never>?
    private var controlPanelWindow: NSWindowController?
    private let panelState = LidSwitchPanelState()

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let controller = Self.controller else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.autosaveName = LidSwitchStatusButton.identifier
        statusItem = item
        wakeObservation = NSWorkspace.shared.notificationCenter
            .publisher(for: NSWorkspace.didWakeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak controller] _ in controller?.powerEnvironmentChanged() }
        recoveryObservation = controller.$snapshot.map(\.helperRecoveryRequired)
            .combineLatest(controller.$operationPhase)
            .map { warning, phase in warning || phase == .recoveryRequired }
            .removeDuplicates()
            .sink { [weak self] needed in self?.observeRecovery(needed) }

        // A valid status item can be missing from the app's own extras bar
        // when macOS hides this installation. Give AppKit one turn to publish
        // it. An explicit launch must still offer a way to reach the controls.
        // Never change visibility settings, poll, or reopen a dismissed panel.
        let ordinaryLaunch = (notification.userInfo?[NSApplication.launchIsDefaultUserInfoKey] as? Bool) ?? true
        if ordinaryLaunch {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(450)) { [weak self] in
                guard let self, let item = self.statusItem,
                      LidSwitchStatusButton.needsLaunchPanel(
                        presented: self.controlPanelWindow != nil,
                        hasButton: item.button != nil,
                        hasExtrasBar: NSApp.accessibilityExtrasMenuBar() != nil
                      ) else { return }
                self.openControlPanel()
            }
        }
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

    // A completed out-of-process repair can publish a terminal status whose
    // freshness window is shorter than the ordinary presentation interval.
    // Watch only while fenced. A notification is a hint to inspect again,
    // never proof of restoration or permission to start a session.
    private func observeRecovery(_ needed: Bool) {
        recoverySource?.cancel()
        recoverySource = nil
        recoveryRefresh?.cancel()
        recoveryRefresh = nil
        guard needed else { return }
        let fd = open(AppPaths.rootSupportDirectory, O_EVTONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: .main
        )
        source.setCancelHandler { close(fd) }
        source.setEventHandler { [weak self] in
            guard let self, self.recoveryRefresh == nil else { return }
            // Batch the private writes and the atomic public status rename.
            self.recoveryRefresh = Task { @MainActor [weak self] in
                do { try await Task.sleep(nanoseconds: 150_000_000) } catch { return }
                self?.recoveryRefresh = nil
                guard let controller = Self.controller, !controller.isBusy,
                      controller.operationPhase == .recoveryRequired || controller.snapshot.helperRecoveryRequired
                else { return }
                controller.refresh()
            }
        }
        recoverySource = source
        source.activate()
    }

    // A menu-bar manager can press the button through Accessibility while its
    // view is offscreen. Use a regular window that needs no mouse event or anchor.
    @objc private func openControlPanel() {
        guard let controller = Self.controller,
              let confirmationPresenter = Self.confirmationPresenter else {
            return
        }
        panelState.appear(controller: controller)
        if controlPanelWindow == nil {
            let hostingController = NSHostingController(
                rootView: LidSwitchPanel(
                    controller: controller,
                    confirmationPresenter: confirmationPresenter,
                    panelState: panelState
                ).frame(width: 320)
            )
            let window = NSWindow(contentViewController: hostingController)
            window.title = "LidSwitch"
            window.identifier = NSUserInterfaceItemIdentifier("LidSwitchControlPanel")
            window.styleMask = [.titled, .closable]
            window.delegate = self
            window.isReleasedWhenClosed = false
            window.collectionBehavior.insert(.moveToActiveSpace)
            window.center()
            controlPanelWindow = NSWindowController(window: window)
        }
        guard let window = controlPanelWindow?.window else { return }
        NSApp.activate(ignoringOtherApps: true)
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        controller.setControlPanelVisible(true)
    }

    func windowWillClose(_ notification: Notification) {
        guard notification.object as? NSWindow === controlPanelWindow?.window else { return }
        panelState.disappear()
        Self.controller?.setControlPanelVisible(false)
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
        recoveryObservation?.cancel()
        observeRecovery(false)
        Self.controller?.revokeForImmediateTermination()
    }
}

@MainActor
enum LidSwitchStatusButton {
    static let identifier = "com.johnsilva.LidSwitch.status"

    static func needsLaunchPanel(presented: Bool, hasButton: Bool, hasExtrasBar: Bool) -> Bool {
        !presented && (!hasButton || !hasExtrasBar)
    }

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
