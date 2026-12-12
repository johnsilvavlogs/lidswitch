import Foundation
import LidSwitchCore
import ServiceManagement

enum AutomaticRegistration: Sendable, Equatable {
    case off
    case enabled(SessionPowerPolicy)
    case approval(SessionPowerPolicy)
    case conflicting
    case unavailable
}

/// ServiceManagement owns consent for exactly one source mask. Editing a
/// preference, a diagnostic record or the launch arguments cannot add battery
/// authorization, resurrect an unregistered job or request administrator access.
enum AutomaticLaunchRegistration {
    static let started = Notification.Name(AppPaths.bundleIdentifier + ".automatic.observerStarted")

    static let policies: [SessionPowerPolicy] = [.pluggedInOnly, .batteryOnly, .all]

    static var isInstalledApplication: Bool {
        let app = Bundle.main
        return app.bundleIdentifier == AppPaths.bundleIdentifier
            && app.bundleURL.path == "/Applications/LidSwitch.app"
            && app.executableURL?.path == "/Applications/LidSwitch.app/Contents/MacOS/LidSwitch"
    }

    static func name(_ policy: SessionPowerPolicy) -> String {
        "\(AppPaths.bundleIdentifier).automatic.\(policy.rawValue).plist"
    }

    static func current() -> AutomaticRegistration {
        guard isInstalledApplication else { return .unavailable }
        return resolve { SMAppService.agent(plistName: name($0)).status }
    }

    static func resolve(_ status: (SessionPowerPolicy) -> SMAppService.Status) -> AutomaticRegistration {
        var found: AutomaticRegistration = .off
        for policy in policies {
            switch status(policy) {
            case .notRegistered, .notFound: continue
            case .enabled:
                guard found == .off else { return .conflicting }
                found = .enabled(policy)
            case .requiresApproval:
                guard found == .off else { return .conflicting }
                found = .approval(policy)
            @unknown default:
                return .unavailable
            }
        }
        return found
    }

    /// Only an explicit action can install a job. Registration can succeed
    /// before the reply arrives, so always reconcile against macOS afterward.
    static func register(_ policy: SessionPowerPolicy) {
        guard isInstalledApplication, current() == .off else { return }
        try? SMAppService.agent(plistName: name(policy)).register()
    }

    static func unregister() {
        guard isInstalledApplication else { return }
        for policy in policies {
            let service = SMAppService.agent(plistName: name(policy))
            switch service.status {
            case .enabled, .requiresApproval: try? service.unregister()
            default: break
            }
        }
    }

    @MainActor
    static func openSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}

/// These operations run in order, off the main actor. The two independent
/// vetoes let Off win even if either a disk write or ServiceManagement fails.
struct AutomaticResumeService: Sendable {
    enum State: Equatable, Sendable {
        case off
        case armed(AutomaticResumeRecord)
        case awaitingApproval(AutomaticResumeRecord)
        case incomplete
        case unavailable

        var armed: AutomaticResumeRecord? {
            if case let .armed(record) = self { return record }
            return nil
        }
    }

    let registration: @Sendable () -> AutomaticRegistration
    let register: @Sendable (SessionPowerPolicy) -> Void
    let unregister: @Sendable () -> Void
    let readRecord: @Sendable () throws -> AutomaticResumeRecord?
    let writeRecord: @Sendable (AutomaticResumeRecord?) throws -> Void

    static let production = Self(
        registration: { AutomaticLaunchRegistration.current() },
        register: { AutomaticLaunchRegistration.register($0) },
        unregister: { AutomaticLaunchRegistration.unregister() },
        readRecord: { try AutomaticResumeStore.read() },
        writeRecord: { try AutomaticResumeStore.write($0) }
    )

    func inspect() -> State {
        let status = registration()
        switch status {
        case .off: return .off
        case .unavailable: return .unavailable
        case .conflicting: return .incomplete
        case let .enabled(policy), let .approval(policy):
            guard let record = try? readRecord(), record.policy == policy else { return .incomplete }
            return status == .enabled(policy) ? .armed(record) : .awaitingApproval(record)
        }
    }

    func enable(_ record: AutomaticResumeRecord, replacing previous: AutomaticResumeRecord? = nil) -> State {
        if let previous {
            guard inspect() == .armed(previous) else { return inspect() }
            if previous.policy == record.policy { return advance(from: previous, to: record) }
            guard disable() == .off else { return .incomplete }
        }
        guard registration() == .off else { return .incomplete }
        do {
            try writeRecord(record)
            guard try readRecord() == record else { return .incomplete }
        } catch { return .incomplete }
        register(record.policy)
        let observed = inspect()
        if observed == .off {
            try? writeRecord(nil)
            return .incomplete
        }
        return observed
    }

    /// A verified new generation may update its own reference, but can never
    /// register, change sources or clear a user's system-level dismissal.
    func advance(from previous: AutomaticResumeRecord, to record: AutomaticResumeRecord) -> State {
        guard previous.policy == record.policy, inspect() == .armed(previous) else { return .incomplete }
        do {
            if record != previous { try writeRecord(record) }
        } catch { return .incomplete }
        return inspect()
    }

    func disable() -> State {
        // Revoke the record before stopping the watcher. It might already be
        // waiting to open the panel's process after an earlier interruption.
        try? writeRecord(nil)
        unregister()
        return inspect()
    }
}
