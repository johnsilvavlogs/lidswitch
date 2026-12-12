import AppKit
import CoreFoundation
import Darwin
import Foundation
import LidSwitchCore

/// The user LaunchAgent runs this observer instead of constructing the GUI.
/// Its only effect is requesting a quiet launch of the installed application.
@MainActor
final class AutomaticLaunchAgent {
    nonisolated static let applicationURL = URL(fileURLWithPath: "/Applications/LidSwitch.app", isDirectory: true)
    private nonisolated static let executableURL = applicationURL.appendingPathComponent("Contents/MacOS/LidSwitch")

    enum Invocation: Equatable {
        case application
        case invalidAgent
        case agent(SessionPowerPolicy)

        init(arguments: [String]) {
            guard arguments.contains("--automatic-agent") else {
                self = .application
                return
            }
            switch arguments {
            case ["--automatic-agent", "1"]: self = .agent(.pluggedInOnly)
            case ["--automatic-agent", "2"]: self = .agent(.batteryOnly)
            case ["--automatic-agent", "3"]: self = .agent(.all)
            default: self = .invalidAgent
            }
        }
    }

    struct Owner: Equatable {
        let pid: pid_t
        let launchDate: Date?

        init?(pid: pid_t, launchDate: Date?, bundleIdentifier: String?, bundleURL: URL?,
              executableURL: URL?, isApplication: Bool, watcherPID: pid_t) {
            guard pid > 0, pid != watcherPID, isApplication,
                  bundleIdentifier == AppPaths.bundleIdentifier,
                  bundleURL?.standardizedFileURL.path == AutomaticLaunchAgent.applicationURL.path,
                  executableURL?.standardizedFileURL.path == AutomaticLaunchAgent.executableURL.path else { return nil }
            self.pid = pid
            self.launchDate = launchDate
        }
    }

    struct LaunchSchedule {
        private static let delays: [Duration] = [.seconds(1), .seconds(3), .seconds(10)]
        private static let healthyLifetime: Duration = .seconds(60)

        private var owner: Owner?
        private var ownerObservedAt: ContinuousClock.Instant?
        private var attempts = 0
        private var opening = false
        private var sessionActive = true
        private var loggingOut = false

        var delay: Duration? {
            guard sessionActive, !loggingOut, owner == nil, !opening,
                  attempts < Self.delays.count else { return nil }
            return Self.delays[attempts]
        }

        @discardableResult
        mutating func observe(_ current: Owner?, at now: ContinuousClock.Instant) -> Bool {
            guard current != owner else { return false }
            if let ownerObservedAt, now - ownerObservedAt >= Self.healthyLifetime { attempts = 0 }
            owner = current
            ownerObservedAt = current == nil ? nil : now
            return true
        }

        mutating func beginIfEligible(_ eligible: Bool) -> Bool {
            guard eligible, delay != nil else { return false }
            attempts += 1
            opening = true
            return true
        }

        mutating func finish() { opening = false }
        mutating func setSessionActive(_ active: Bool) { sessionActive = active }
        mutating func beginLogout() { loggingOut = true }
    }

    private let scope: SessionPowerPolicy
    private let workspace = NSWorkspace.shared
    // Hold the exact NSRunningApplication until its exit callback. A cached
    // PID alone can be reused by the time a termination is delivered.
    private var observedApplication: NSRunningApplication?
    private var applicationObservation: NSKeyValueObservation?
    private var sessionObservations: [NSObjectProtocol] = []
    private var schedule = LaunchSchedule()
    private var pendingLaunch: Task<Void, Never>?
    private var readiness: AppInstanceLock?

    private init(scope: SessionPowerPolicy) { self.scope = scope }

    static func runIfRequested() {
        switch Invocation(arguments: Array(CommandLine.arguments.dropFirst())) {
        case .application:
            return
        case .invalidAgent:
            exit(0)
        case .agent(let scope):
            guard AutomaticLaunchRegistration.isInstalledApplication else { exit(0) }
            let agent = AutomaticLaunchAgent(scope: scope)
            agent.start()
            // Deliver application and session changes on the main run loop.
            var context = CFRunLoopSourceContext()
            context.perform = { _ in }
            guard let source = CFRunLoopSourceCreate(nil, 0, &context) else { exit(0) }
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
            withExtendedLifetime(agent) { CFRunLoopRun() }
            exit(0)
        }
    }

    static func openConfiguration() -> NSWorkspace.OpenConfiguration {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.arguments = ["--automatic-start"]
        configuration.activates = false
        configuration.addsToRecentItems = false
        configuration.allowsRunningApplicationSubstitution = false
        configuration.promptsUserIfNeeded = false
        // The watcher can share the GUI's bundle identity. Create a GUI process
        // after checking for the owner. Its instance lock resolves open races.
        configuration.createsNewApplicationInstance = true
        return configuration
    }

    private var authorized: Bool {
        guard AutomaticLaunchRegistration.isInstalledApplication,
              AutomaticLaunchRegistration.current() == .enabled(scope),
              let record = try? AutomaticResumeStore.read() else { return false }
        return record.policy == scope
    }

    private func start() {
        let center = workspace.notificationCenter
        sessionObservations = [
            center.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: workspace, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.setSessionActive(false) }
            },
            center.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification, object: workspace, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.setSessionActive(true) }
            },
            center.addObserver(forName: NSWorkspace.willPowerOffNotification, object: workspace, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.schedule.beginLogout()
                    self?.cancelPendingLaunch()
                }
            },
        ]
        updateOwner()
        // Publish liveness only after the event handlers are installed.
        // A failed marker must not stop this observer from doing its job.
        readiness = try? AppInstanceLock.markObserverReady(scope)
        // System Settings can approve a waiting login item while the app
        // is hidden. This hint only asks that app to re-read its own consent.
        DistributedNotificationCenter.default().postNotificationName(
            AutomaticLaunchRegistration.started, object: nil, userInfo: nil, deliverImmediately: true
        )
        scheduleLaunchIfNeeded()
    }

    private func setSessionActive(_ active: Bool) {
        schedule.setSessionActive(active)
        guard active else { cancelPendingLaunch(); return }
        updateOwner()
        scheduleLaunchIfNeeded()
    }

    /// Healthy sessions observe just the installed menu app. Only listen
    /// for workspace changes when looking for a new owner, including after
    /// the relaunch budget runs out and the user opens the app manually.
    @discardableResult
    private func updateOwner(opened: NSRunningApplication? = nil) -> Bool {
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: AppPaths.bundleIdentifier)
        let match = running.first { owner(of: $0) != nil } ?? opened
        let current = match.flatMap { owner(of: $0) }
        let changed = schedule.observe(current, at: ContinuousClock().now)
        guard changed || applicationObservation == nil else { return false }

        applicationObservation?.invalidate()
        observedApplication = current == nil ? nil : match
        if let observedApplication {
            // Include the initial value to close the race between looking up
            // the application and attaching to it. Re-read identity on the
            // next run-loop turn instead of acting on a stale exit callback.
            applicationObservation = observedApplication.observe(\.isTerminated, options: [.initial, .new]) {
                @Sendable [weak self] _, change in
                guard change.newValue == true else { return }
                DispatchQueue.main.async { self?.applicationsChanged() }
            }
        } else {
            // Workspace launch/termination notifications omit LSUIElement apps.
            applicationObservation = workspace.observe(\.runningApplications, options: []) { @Sendable [weak self] _, _ in
                DispatchQueue.main.async { self?.applicationsChanged() }
            }
        }
        return changed
    }

    private func owner(of app: NSRunningApplication) -> Owner? {
        guard app.processIdentifier != getpid(), app.bundleIdentifier == AppPaths.bundleIdentifier,
              !app.isTerminated else { return nil }
        return Owner(pid: app.processIdentifier, launchDate: app.launchDate,
                     bundleIdentifier: app.bundleIdentifier, bundleURL: app.bundleURL, executableURL: app.executableURL,
                     isApplication: app.activationPolicy != .prohibited, watcherPID: getpid())
    }

    private func applicationsChanged() {
        guard updateOwner() else { return }
        scheduleLaunchIfNeeded()
    }

    private func scheduleLaunchIfNeeded() {
        guard let delay = schedule.delay else { cancelPendingLaunch(); return }
        guard pendingLaunch == nil, authorized else { return }
        pendingLaunch = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard !Task.isCancelled else { return }
            self?.launchIfNeeded()
        }
    }

    private func cancelPendingLaunch() {
        pendingLaunch?.cancel()
        pendingLaunch = nil
    }

    private func launchIfNeeded() {
        pendingLaunch = nil
        updateOwner()
        guard schedule.delay != nil, schedule.beginIfEligible(authorized) else { return }

        workspace.openApplication(at: Self.applicationURL, configuration: Self.openConfiguration()) { [weak self] app, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.schedule.finish()
                self.updateOwner(opened: app)
                self.scheduleLaunchIfNeeded()
            }
        }
    }
}
