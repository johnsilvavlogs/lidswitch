import AppKit
import Combine
import CoreServices
import Darwin
import SwiftUI

@main
enum LidSwitchEntry {
    @MainActor
    static func main() {
        // The Login Item has no window, controller, instance lock or XPC
        // connection. Unregistering it cannot kill the active GUI owner.
        AutomaticLaunchAgent.runIfRequested()
        LidSwitchApp.main()
    }
}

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
        let controller = PowerController(sideEffects: .production(client: client),
                                         automaticService: .production)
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
    private var brightness: LidBrightnessController?
    private var brightnessObservation: AnyCancellable?
    private var wakeObservation: AnyCancellable?
    private var powerOffObservation: AnyCancellable?
    private var automaticObservation: AnyCancellable?
    private var attention: Task<Void, Never>?
    private var logoutRequestedAt: ContinuousClock.Instant?
    private var recoveryObservation: AnyCancellable?
    private var recoverySource: DispatchSourceFileSystemObject?
    private var recoveryRefresh: Task<Void, Never>?
    private var controlPanelWindow: NSWindowController?
    private let panelState = LidSwitchPanelState()
    private var quickToggleInFlight = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let controller = Self.controller else { return }
        let brightness = LidBrightnessController()
        self.brightness = brightness
        brightness.start()
        brightnessObservation = controller.$snapshot.map(\.sessionActive)
            .removeDuplicates()
            .sink { [weak brightness] in brightness?.setActive($0) }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.autosaveName = LidSwitchStatusButton.identifier
        statusItem = item
        wakeObservation = NSWorkspace.shared.notificationCenter
            .publisher(for: NSWorkspace.didWakeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak controller] _ in
                controller?.checkAutomaticRegistration()
                controller?.powerEnvironmentChanged()
            }
        powerOffObservation = NSWorkspace.shared.notificationCenter
            .publisher(for: NSWorkspace.willPowerOffNotification)
            .sink { [weak self] _ in
                self?.logoutRequestedAt = ContinuousClock().now
                self?.attention?.cancel()
            }
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(observerStarted),
            name: AutomaticLaunchRegistration.started, object: nil, suspensionBehavior: .deliverImmediately)
        automaticObservation = controller.$automaticPhase
            .removeDuplicates()
            .sink { [weak self] phase in self?.scheduleAttention(for: phase) }
        recoveryObservation = controller.$snapshot.map(\.helperRecoveryRequired)
            .combineLatest(controller.$operationPhase)
            .map { warning, phase in warning || phase == .recoveryRequired }
            .removeDuplicates()
            .sink { [weak self] needed in self?.observeRecovery(needed) }

        // An explicit launch asks for controls, even if a menu bar manager
        // has moved the icon out of sight. Background launches stay quiet.
        // Do not reopen a window already presented and dismissed this turn.
        let ordinaryLaunch = ((notification.userInfo?[NSApplication.launchIsDefaultUserInfoKey] as? Bool) ?? true)
            && !CommandLine.arguments.contains("--automatic-start")
        DispatchQueue.main.async { [weak self] in
            guard let self, LidSwitchStatusButton.needsLaunchPanel(
                ordinaryLaunch: ordinaryLaunch, presented: self.controlPanelWindow != nil
            ) else { return }
            self.openControlPanel()
        }
        guard let button = item.button else { return }
        LidSwitchStatusButton.configure(button, target: self, action: #selector(statusButtonPressed(_:)))
        LidSwitchStatusButton.update(button, status: controller.displayedStatus, deadline: controller.autoStopDate)

        // @Published emits before its value changes. Read the complete display
        // state on the next main-queue turn, just as a SwiftUI view update would.
        statusObservation = controller.objectWillChange
            .receive(on: DispatchQueue.main)
            .compactMap { [weak self, weak controller] _ -> (PowerControllerDisplayContract, Date?)? in
                guard let controller else { return nil }
                let status = controller.displayedStatus
                if let self, self.quickToggleInFlight {
                    if status.tone == .warning || controller.errorMessage != nil || controller.awaitingStartVerification {
                        self.quickToggleInFlight = false
                        self.openControlPanel()
                    } else if !controller.isBusy && status.tone != .progress {
                        self.quickToggleInFlight = false
                    }
                }
                return (status, controller.autoStopDate)
            }
            .removeDuplicates(by: { $0 == $1 })
            .sink { [weak button] status, deadline in
                if let button { LidSwitchStatusButton.update(button, status: status, deadline: deadline) }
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

    @objc private func statusButtonPressed(_ sender: NSStatusBarButton) {
        // Thaw and VoiceOver can press an offscreen button. A stale modifier
        // or an unrelated mouse-up must never change sleep settings.
        guard let event = NSApp.currentEvent, event.type == .leftMouseUp,
              let window = sender.window, event.window === window,
              sender.bounds.contains(sender.convert(event.locationInWindow, from: nil))
        else { openControlPanel(); return }
        let flags = event.modifierFlags.intersection([.option, .control, .command, .shift])
        if flags == .option, let controller = Self.controller,
           let target = LidSwitchPanelPresentation(controller: controller).quickToggleTarget {
            quickToggleInFlight = true
            controller.setKeepAwakeEnabled(target, requireCurrentSource: true)
            return
        }
        if flags.isEmpty, let panel = controlPanelWindow?.window,
           panel.isKeyWindow, panel.attachedSheet == nil {
            panel.performClose(nil)
            return
        }
        let anchor = window.convertToScreen(sender.convert(sender.bounds, to: nil))
        openControlPanel(anchor: anchor)
    }

    @objc private func observerStarted(_ notification: Notification) {
        guard let controller = Self.controller, controller.automaticPhase == .approval else { return }
        controller.checkAutomaticRegistration()
    }

    /// Keep routine transitions silent. A persistent problem surfaces once,
    /// without taking keyboard focus or requiring notification permissions.
    private func scheduleAttention(for phase: AutomaticResumePhase) {
        attention?.cancel()
        attention = nil
        guard let delay = phase.attentionDelay, controlPanelWindow?.window?.isVisible != true else { return }
        attention = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, !Task.isCancelled, let controller = Self.controller,
                  controller.automaticPhase == phase, self.controlPanelWindow?.window?.isVisible != true,
                  !controller.quitAfterVerification else { return }
            self.openControlPanel(activate: false)
        }
    }

    private func openControlPanel(anchor: NSRect? = nil, activate: Bool = true) {
        guard let controller = Self.controller, let brightness,
              let confirmationPresenter = Self.confirmationPresenter else {
            return
        }
        attention?.cancel()
        attention = nil
        panelState.appear(controller: controller)
        if controlPanelWindow == nil {
            let hostingController = NSHostingController(
                rootView: LidSwitchPanel(
                    controller: controller,
                    brightness: brightness,
                    confirmationPresenter: confirmationPresenter,
                    panelState: panelState
                ).frame(width: 368)
            )
            let window = ControlPanelWindow(contentViewController: hostingController)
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
        if !window.isVisible, let anchor,
           let screen = NSScreen.screens.first(where: { $0.frame.contains(NSPoint(x: anchor.midX, y: anchor.midY)) }) {
            window.setFrameTopLeftPoint(LidSwitchStatusButton.origin(
                anchor: anchor, panel: window.frame.size, visible: screen.visibleFrame
            ))
        } else if !NSScreen.screens.contains(where: { $0.visibleFrame.intersects(window.frame) }) {
            window.center()
        }
        if activate {
            NSApp.activate(ignoringOtherApps: true)
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        } else {
            window.orderFrontRegardless()
        }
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

    func applicationDidBecomeActive(_ notification: Notification) {
        Self.controller?.checkAutomaticRegistration()
    }

    // An ordinary Quit is final. Loginwindow asks the same delegate to
    // restore sleep when signing out, but the next login remains opted in.
    static func isLogout(reason: OSType?, recentlyAnnounced: Bool) -> Bool {
        guard let reason else { return recentlyAnnounced }
        return [kAERestart, kAEShutDown, kAELogOut, kAEReallyLogOut].map { OSType($0) }.contains(reason)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let controller = Self.controller else {
            return .terminateNow
        }
        if controller.consumeAuthorizedTermination() {
            return .terminateNow
        }

        guard controller.requiresTerminationCleanup || controller.requiresAutomaticTermination else {
            return .terminateNow
        }
        let reason = NSAppleEventManager.shared().currentAppleEvent?
            .paramDescriptor(forKeyword: AEKeyword(kAEQuitReason))
        let code = reason.map { $0.descriptorType == typeType ? $0.typeCodeValue : $0.enumCodeValue }
        let logout = Self.isLogout(reason: code, recentlyAnnounced: logoutRequestedAt.map {
            $0.duration(to: ContinuousClock().now) < .seconds(30)
        } ?? false)
        controller.prepareForSystemTermination(preservingAutomaticResume: logout) { restored in
            sender.reply(toApplicationShouldTerminate: restored)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        brightnessObservation?.cancel()
        brightness?.stop()
        DistributedNotificationCenter.default().removeObserver(self, name: AutomaticLaunchRegistration.started, object: nil)
        attention?.cancel()
        automaticObservation?.cancel()
        recoveryObservation?.cancel()
        observeRecovery(false)
        Self.controller?.revokeForImmediateTermination()
    }
}

private final class ControlPanelWindow: NSWindow {
    override func cancelOperation(_ sender: Any?) {
        if attachedSheet == nil { performClose(sender) }
    }
}

@MainActor
enum LidSwitchStatusButton {
    static let identifier = "com.johnsilva.LidSwitch.status"

    static func origin(anchor: NSRect, panel: NSSize, visible: NSRect) -> NSPoint {
        let inset = visible.insetBy(dx: 8, dy: 8)
        let x = max(inset.minX, min(anchor.midX - panel.width / 2, inset.maxX - panel.width))
        return NSPoint(x: x.rounded(), y: inset.maxY)
    }

    static func needsLaunchPanel(ordinaryLaunch: Bool, presented: Bool) -> Bool {
        ordinaryLaunch && !presented
    }

    static func configure(_ button: NSButton, target: AnyObject, action: Selector) {
        button.title = ""
        button.imagePosition = .imageOnly
        button.setAccessibilityIdentifier(identifier)
        button.setAccessibilityLabel("LidSwitch")
        button.target = target
        button.action = action
    }

    static func update(_ button: NSButton, status: PowerControllerDisplayContract, deadline: Date? = nil) {
        button.image = NSImage(systemSymbolName: status.menuBarSymbol, accessibilityDescription: nil)
        let timer = deadline.map { "Turns off at \($0.formatted(date: .omitted, time: .shortened))" }
        var lines = ["LidSwitch · \(status.title)"]
        if let timer { lines.append(timer) }
        if status.tone == .active || status.menuBarSymbol == "pause.circle" {
            lines.append("Option-click to turn off")
        } else if status.menuBarSymbol == "moon.zzz" {
            lines.append("Option-click to turn on when ready")
        }
        button.toolTip = lines.joined(separator: "\n")
        button.setAccessibilityValue(status.accessibilityState + (timer.map { " " + $0 } ?? ""))
    }
}
