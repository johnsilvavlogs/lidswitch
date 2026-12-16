import AppKit
import Combine
import LidSwitchCore
import SwiftUI

/// A helper renewal updates its timestamp and generation. Neither is visible.
/// Keep every rendered value (including menu items and VoiceOver) together so
/// only a real change needs to rebuild the panel.
struct LidPanelContent: Equatable {
    let presentation: LidSwitchPanelPresentation
    let summary: LidPanelSummary
    let status: PowerControllerDisplayContract
    let source: PowerSource
    let systemSummary: String
    let isOn: Bool
    let selection: SessionPowerPolicy?
    let deadline: Date?
    let canSchedule: Bool
    let automatic: AutomaticResumePhase
    let checkingObserver: Bool
    let canEnableAutomatic: Bool
    let maintenanceDisabled: Bool
    let showsRemoval: Bool
    let awaitingVerification: Bool
    let quitAfterVerification: Bool
    let progressLabel: String?

    @MainActor
    init(controller: PowerController) {
        presentation = LidSwitchPanelPresentation(controller: controller)
        summary = LidPanelSummary(controller: controller, panel: presentation)
        status = controller.displayedStatus
        source = controller.snapshot.source
        systemSummary = controller.snapshot.systemSummary
        isOn = controller.isKeepAwakeOn
        selection = controller.powerPreferences.sessionPowerPolicy
        deadline = controller.autoStopDate
        canSchedule = controller.canSetAutoStop
        automatic = controller.automaticPhase
        checkingObserver = controller.checkingAutomaticObserver
        canEnableAutomatic = controller.canEnableAutomaticResume
        maintenanceDisabled = controller.isBusy || controller.isChecking
        showsRemoval = controller.snapshot.helperArtifactsPresent || controller.snapshot.helperLoaded
        awaitingVerification = controller.awaitingStartVerification
            || (controller.checkingSleepAfterSession && presentation.inlineAction == nil)
        quitAfterVerification = controller.quitAfterVerification
        progressLabel = summary.showsProgress ? Self.progressLabel(for: controller) : nil
    }

    @MainActor
    private static func progressLabel(for controller: PowerController) -> String {
        if controller.checkingSleepAfterSession { return "Checking sleep settings" }
        if controller.isCancelRestoring { return "Canceling and restoring LidSwitch session" }
        if controller.isEndingRestoring { return "Ending and restoring LidSwitch session" }
        if controller.operationPhase == .preparingHelper { return "Preparing the LidSwitch helper safely" }
        if controller.operationPhase == .removingHelper { return "Removing the LidSwitch helper safely" }
        if controller.snapshot.installationInventoryPending { return "Checking LidSwitch installation" }
        if controller.isChecking { return "Checking current macOS state" }
        return "LidSwitch operation in progress"
    }
}

/// AppKit retains the window to preserve its position. Subscribe only while
/// visible. Read after @Published has committed the whole controller change.
@MainActor
final class LidSwitchPanelState: @MainActor ObservableObject {
    @Published private(set) var content: LidPanelContent?
    private var observation: AnyCancellable?

    func appear(controller: PowerController) {
        guard observation == nil else { return }
        observation = controller.objectWillChange
            .receive(on: DispatchQueue.main)
            .compactMap { [weak controller] _ in controller.map { LidPanelContent(controller: $0) } }
            .prepend(LidPanelContent(controller: controller))
            .removeDuplicates()
            .sink { [weak self] in self?.content = $0 }
    }

    func disappear() {
        observation = nil
    }
}

struct LidSwitchPanel: View {
    let controller: PowerController
    @ObservedObject var brightness: LidBrightnessController
    let confirmationPresenter: NativeConfirmationPresenter
    @ObservedObject var panelState: LidSwitchPanelState
    @Environment(\.colorSchemeContrast) private var accessibilityContrast

    var body: some View {
        let content = panelState.content ?? LidPanelContent(controller: controller)
        let panel = content.presentation
        let summary = content.summary
        VStack(alignment: .leading, spacing: 0) {
            banner(content)
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 0) {
                    Text("Keep Mac awake")
                        .font(.system(size: 16, weight: .semibold))
                        .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            if panel.masterEnabled { controller.setKeepAwakeEnabled(!controller.isKeepAwakeOn) }
                        }
                        .accessibilityHidden(true)
                    Toggle("Keep Mac awake", isOn: Binding(
                        get: { controller.isKeepAwakeOn },
                        set: { controller.setKeepAwakeEnabled($0) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .tint(.lidAccent)
                    .keyboardShortcut(panel.masterEnabled
                        ? KeyboardShortcut("k", modifiers: [.command]) : nil)
                    .accessibilityLabel("Keep Mac awake")
                    .accessibilityHint(panel.masterHint)
                }
                .disabled(!panel.masterEnabled)
                .help(panel.masterHint)

                if let note = summary.note {
                    Label {
                        Text(note)
                            .font(.callout)
                            .fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: summary.isWarning ? "exclamationmark.triangle.fill" : "info.circle")
                            .foregroundStyle(summary.isWarning ? Color.orange : Color.secondary)
                    }
                    .accessibilityElement(children: .combine)
                }

                inlineAction(panel)
                LidPowerPicker(selection: content.selection,
                               select: controller.setPowerPolicy)
                    .disabled(!panel.sourceChoicesEnabled)

                if content.automatic != .unavailable &&
                    (content.showsRemoval || content.automatic.canCancel) {
                    automaticControl(content)
                }

                brightnessControl

                if summary.showsTimer {
                    LidSessionTimer(isOn: content.isOn,
                                    deadline: content.deadline,
                                    canSchedule: content.canSchedule,
                                    schedule: controller.setAutoStop)
                        .help(content.automatic.selected
                            ? "Setting a timer turns off automatic resume."
                            : "Choose how long to keep your Mac awake.")
                }
            }
            .padding(.horizontal, 4)
            .padding(.top, 16)
            .padding(.bottom, 14)
            Divider()
            controls(content)
                .padding(.horizontal, 4)
                .padding(.top, 9)
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 10)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var brightnessControl: some View {
        HStack(spacing: 8) {
            Image(systemName: "sun.max")
                .font(.system(size: 14, weight: .medium))
                .frame(width: 17)
                .foregroundStyle(brightness.mode == .off ? Color.secondary : .lidAccent)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Built-in display").font(.system(size: 13, weight: .medium))
                Text(brightness.detail)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Picker("Built-in display brightness", selection: Binding(
                get: { brightness.mode }, set: brightness.select
            )) {
                ForEach(LidBrightnessMode.allCases, id: \.self) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .labelsHidden()
            .controlSize(.small)
            .fixedSize()
            .accessibilityHint(brightness.detail)
        }
        .frame(minHeight: 36)
        .help("While Awake, dim the built-in display when closing the lid and brighten it when opening.")
    }

    private func automaticControl(_ content: LidPanelContent) -> some View {
        let phase = content.automatic
        let explanation = content.deadline != nil ? "Off for timed sessions."
            : content.checkingObserver ? "Checking the login item…" : phase.explanation
        let hint = phase.selected
            ? "Turn off to keep just this session. Turning off Keep Mac awake or quitting also stops automatic resume."
            : "Keeps your Mac awake on the selected sources now, at login and after interruptions. A timer turns this off."
        return HStack(spacing: 8) {
            Image(systemName: "arrow.triangle.2.circlepath")
                .font(.system(size: 14, weight: .medium))
                .frame(width: 17)
                .foregroundStyle(phase == .enabled && !content.checkingObserver ? Color.lidAccent : .secondary)
                .accessibilityHidden(true)
            if phase == .incomplete {
                Text("Automatic resume unavailable")
                    .font(.callout.weight(.medium))
                Spacer(minLength: 0)
                Button("Reset") { controller.setAutomaticResume(false) }
                    .accessibilityHint("Clears the incomplete login item. Your current session continues.")
            } else {
                Toggle(isOn: Binding(
                    get: { controller.automaticPhase.selected },
                    set: { controller.setAutomaticResume($0) }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Resume automatically").font(.system(size: 13, weight: .medium))
                        Text(explanation)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .toggleStyle(.switch)
                .tint(.lidAccent)
                .controlSize(.small)
                .disabled(!phase.canCancel && !content.canEnableAutomatic)
                .accessibilityLabel("Resume automatically")
                .accessibilityHint(content.deadline == nil ? hint : explanation)
                .help(content.deadline == nil ? hint : explanation)
            }
            if phase == .approval || phase == .incomplete {
                Button("Login Items…") { AutomaticLaunchRegistration.openSettings() }
                    .controlSize(.small)
                    .accessibilityHint("Opens Login Items in System Settings.")
            }
        }
        .frame(minHeight: 36)
    }

    private func banner(_ content: LidPanelContent) -> some View {
        let summary = content.summary
        let source = content.source
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                if let progress = content.progressLabel {
                    ProgressView()
                        .controlSize(.small)
                        .environment(\.colorScheme, .dark)
                        .accessibilityLabel(progress)
                } else {
                    Image(systemName: summary.sourceIcon)
                        .accessibilityHidden(true)
                }
                Text(source.title)
            }
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.white.opacity(0.90))
            .padding(.bottom, 2)
            Text(summary.title)
                .font(.system(size: summary.title.count > 11 ? 21 : 30, weight: .bold, design: .rounded))
                .fixedSize(horizontal: false, vertical: true)
            if let caption = summary.caption {
                Text(caption)
                    .font(.system(size: 13, weight: .medium))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .foregroundStyle(.white)
        .frame(width: 191, alignment: .leading)
        .padding(.vertical, 14)
        .padding(.leading, 18)
        .frame(maxWidth: .infinity, minHeight: 116, alignment: .leading)
        .background {
            LidLandscape(sky: summary.sky)
                .equatable()
                .overlay {
                    if accessibilityContrast == .increased {
                        LinearGradient(colors: [.black.opacity(0.68), .clear],
                                       startPoint: .leading, endPoint: .trailing)
                    }
                }
        }
        .clipShape(RoundedRectangle(cornerRadius: 17, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isStaticText)
        .accessibilityLabel(content.status.accessibilityState)
        .accessibilityValue(source.title)
    }

    @ViewBuilder
    private func inlineAction(_ presentation: LidSwitchPanelPresentation) -> some View {
        if let action = presentation.inlineAction {
            Button {
                switch action.kind {
                case .prepareHelper: controller.prepareHelper()
                case .restoreSleep: controller.restoreNow()
                case .refresh: controller.refreshManually()
                }
            } label: {
                Label(action.title, systemImage: action.symbol)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!action.isEnabled)
            .keyboardShortcut(shortcut(for: action, in: presentation))
            .accessibilityHint(action.hint)
        }
    }

    private func shortcut(for action: LidSwitchPanelPresentation.Action, in presentation: LidSwitchPanelPresentation) -> KeyboardShortcut? {
        switch action.kind {
        case .prepareHelper: KeyboardShortcut("p", modifiers: [.command])
        case .refresh: KeyboardShortcut("r", modifiers: [.command])
        case .restoreSleep: presentation.commandKRestoresSleep
            ? KeyboardShortcut("k", modifiers: [.command]) : nil
        }
    }

    private func controls(_ content: LidPanelContent) -> some View {
        let presentation = content.presentation
        return HStack(spacing: 12) {
            Menu {
                Text(content.systemSummary)
                Text(content.status.detail)
                if let lastClose = brightness.lastClose {
                    Text("Closed at 0% · \(lastClose.formatted(date: .abbreviated, time: .shortened))")
                }
                Text("Option-click the menu bar icon to turn on or off.")
                Divider()

                // Keep an explicit recovery route without making a delayed
                // read look like a request to change power settings again.
                if content.awaitingVerification {
                    Button {
                        controller.restoreNow()
                    } label: {
                        Label("Restore Sleep", systemImage: "moon.zzz.fill")
                    }
                    .keyboardShortcut("k", modifiers: [.command])
                    .accessibilityHint("Restores and verifies normal sleep.")
                }

                // The visible inline Refresh owns Command-R when present.
                if presentation.inlineAction?.kind != .refresh {
                    Button {
                        controller.refreshManually()
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                    .keyboardShortcut("r", modifiers: [.command])
                    .disabled(content.maintenanceDisabled)
                    .accessibilityHint("Reads the current power source, helper status, and system sleep override.")
                }

                if content.showsRemoval {
                    Divider()
                    Button(role: .destructive) {
                        confirmationPresenter.present(.removeHelper) { controller.uninstallHelper() }
                    } label: {
                        Label("Remove Helper…", systemImage: "trash")
                    }
                    .disabled(content.maintenanceDisabled)
                    .accessibilityHint("Asks for confirmation, restores system sleep, and removes LidSwitch helper files.")
                }
            } label: {
                Label("Options", systemImage: "gearshape")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityHint(content.awaitingVerification
                ? "Shows technical status, Restore Sleep, and helper removal."
                : presentation.inlineAction?.kind == .refresh
                ? "Shows technical status and helper removal."
                : "Shows technical status, Refresh, and helper removal.")

            Spacer(minLength: 0)
            if content.quitAfterVerification {
                Button("Stay Open") { controller.stayOpen() }
                    .buttonStyle(.plain)
                    .accessibilityHint("Cancels Quit. LidSwitch will still check your sleep settings.")
            } else {
                Button {
                    controller.quitSafely()
                } label: {
                    Text("Quit")
                }
                .buttonStyle(.plain)
                .keyboardShortcut("q", modifiers: [.command])
                .accessibilityLabel("Restore and quit LidSwitch")
                .accessibilityHint(content.automatic.selected
                    ? "Stops automatic resume and verifies that system sleep is restored before quitting."
                    : "Verifies that system sleep is restored before quitting.")
                .help(content.automatic.selected ? "Stop automatic resume, restore sleep and quit" : "Restore sleep and quit")
            }
        }
        .font(.system(size: 12, weight: .medium))
        .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
        .contentShape(Rectangle())
    }

}
