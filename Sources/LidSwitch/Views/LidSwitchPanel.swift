import AppKit
import Combine
import LidSwitchCore
import SwiftUI

/// AppKit retains the window to preserve its position.
/// Subscribe only while visible so a hidden hosting view does no layout work
/// when the session is renewed. The menu item observes the controller directly.
@MainActor
final class LidSwitchPanelState: @MainActor ObservableObject {
    let objectWillChange = ObservableObjectPublisher()
    private var observation: AnyCancellable?

    func appear(controller: PowerController) {
        guard observation == nil else { return }
        observation = controller.objectWillChange.sink { [weak self] in
            self?.objectWillChange.send()
        }
        objectWillChange.send()
    }

    func disappear() {
        observation = nil
    }
}

struct LidSwitchPanel: View {
    let controller: PowerController
    let confirmationPresenter: NativeConfirmationPresenter
    @ObservedObject var panelState: LidSwitchPanelState
    @Environment(\.colorSchemeContrast) private var accessibilityContrast

    var body: some View {
        let panel = LidSwitchPanelPresentation(controller: controller)
        let summary = LidPanelSummary(controller: controller, panel: panel)
        VStack(alignment: .leading, spacing: 0) {
            banner(summary)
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
                LidPowerPicker(selection: controller.powerPreferences.sessionPowerPolicy,
                               select: controller.setPowerPolicy)
                    .disabled(!panel.sourceChoicesEnabled)

                if summary.showsTimer {
                    LidSessionTimer(isOn: controller.isKeepAwakeOn,
                                    deadline: controller.autoStopDate,
                                    canSchedule: controller.canSetAutoStop,
                                    schedule: controller.setAutoStop)
                }
            }
            .padding(.horizontal, 4)
            .padding(.top, 16)
            .padding(.bottom, 14)
            Divider()
            controls(panel)
                .padding(.horizontal, 4)
                .padding(.top, 9)
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 10)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func banner(_ summary: LidPanelSummary) -> some View {
        let source = controller.snapshot.source
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                if summary.showsProgress {
                    ProgressView()
                        .controlSize(.small)
                        .environment(\.colorScheme, .dark)
                        .accessibilityLabel(progressAccessibilityLabel)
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
        .accessibilityLabel(controller.displayedStatus.accessibilityState)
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

    private func controls(_ presentation: LidSwitchPanelPresentation) -> some View {
        HStack(spacing: 12) {
            Menu {
                Text(controller.snapshot.systemSummary)
                Text(controller.displayedStatus.detail)
                Text("Option-click the menu bar icon to turn on or off.")
                Divider()

                // Keep an explicit recovery route without making a delayed
                // read look like a request to change power settings again.
                if controller.awaitingStartVerification {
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
                    .disabled(controller.isBusy || controller.isChecking)
                    .accessibilityHint("Reads the current power source, helper status, and system sleep override.")
                }

                if controller.snapshot.helperArtifactsPresent || controller.snapshot.helperLoaded {
                    Divider()
                    Button(role: .destructive) {
                        confirmationPresenter.present(.removeHelper) { controller.uninstallHelper() }
                    } label: {
                        Label("Remove Helper…", systemImage: "trash")
                    }
                    .disabled(controller.isBusy || controller.isChecking)
                    .accessibilityHint("Asks for confirmation, restores system sleep, and removes LidSwitch helper files.")
                }
            } label: {
                Label("Options", systemImage: "gearshape")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityHint(controller.awaitingStartVerification
                ? "Shows technical status, Restore Sleep, and helper removal."
                : presentation.inlineAction?.kind == .refresh
                ? "Shows technical status and helper removal."
                : "Shows technical status, Refresh, and helper removal.")

            Spacer(minLength: 0)
            if controller.quitAfterVerification {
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
                .accessibilityHint("Verifies that system sleep is restored before quitting.")
            }
        }
        .font(.system(size: 12, weight: .medium))
        .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
        .contentShape(Rectangle())
    }

    private var progressAccessibilityLabel: String {
        if controller.isCancelRestoring {
            return "Canceling and restoring LidSwitch session"
        }
        if controller.isEndingRestoring {
            return "Ending and restoring LidSwitch session"
        }
        if controller.operationPhase == .preparingHelper {
            return "Preparing the LidSwitch helper safely"
        }
        if controller.operationPhase == .removingHelper {
            return "Removing the LidSwitch helper safely"
        }
        if controller.snapshot.installationInventoryPending {
            return "Checking LidSwitch installation"
        }
        if controller.isChecking {
            return "Checking current macOS state"
        }
        return "LidSwitch operation in progress"
    }

}
