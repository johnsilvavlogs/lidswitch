import LidSwitchCore
import SwiftUI

extension Color {
    static let lidAccent = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 0.21, green: 0.82, blue: 0.72, alpha: 1)
            : NSColor(srgbRed: 0.0, green: 0.43, blue: 0.40, alpha: 1)
    })
}

struct LidPowerPicker: View {
    let selection: SessionPowerPolicy?
    let select: (SessionPowerPolicy) -> Void
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        HStack(spacing: 2) {
            choice(.pluggedInOnly, "Plugged in", "powerplug.fill", "Only while connected to power.")
            choice(.batteryOnly, "On battery", "battery.75percent", "Only while using battery power.")
            choice(.all, "Both", "bolt.batteryblock.fill", "While plugged in and on battery.")
        }
        .padding(3)
        .background(.primary.opacity(0.065), in: .rect(cornerRadius: 11))
        .overlay {
            if contrast == .increased {
                RoundedRectangle(cornerRadius: 11).strokeBorder(.primary.opacity(0.65))
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Keep awake on")
    }

    private func choice(_ policy: SessionPowerPolicy, _ name: String,
                        _ symbol: String, _ hint: String) -> some View {
        let selected = selection == policy
        return Button {
            if !selected { select(policy) }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: selected ? "checkmark" : symbol)
                    .font(.system(size: 12, weight: selected ? .bold : .medium))
                    .accessibilityHidden(true)
                Text(name)
                    .font(.system(size: 12, weight: selected ? .semibold : .medium))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, minHeight: 30)
            .foregroundStyle(selected ? Color.lidAccent : .primary)
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color(nsColor: .controlBackgroundColor))
                        .shadow(color: .black.opacity(0.12), radius: 2, y: 1)
                        .overlay {
                            if contrast == .increased {
                                RoundedRectangle(cornerRadius: 8).strokeBorder(.primary)
                            }
                        }
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityHint(hint)
        .help(hint)
    }
}

struct LidSessionTimer: View {
    let isOn: Bool
    let deadline: Date?
    let canSchedule: Bool
    let schedule: (TimeInterval?) -> Void

    private enum Preset: Int, CaseIterable {
        case minute = 1, five = 5, fifteen = 15, halfHour = 30, hour = 60, two = 120, four = 240

        var seconds: TimeInterval { TimeInterval(rawValue * 60) }
        var brief: String { rawValue < 60 ? "\(rawValue) min" : "\(rawValue / 60) hr" }
        var title: String {
            switch self {
            case .minute: "1 minute"
            case .five, .fifteen, .halfHour: "\(rawValue) minutes"
            case .hour: "1 hour"
            case .two, .four: "\(rawValue / 60) hours"
            }
        }
    }

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "timer")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(deadline == nil ? Color.secondary : .lidAccent)
                .accessibilityHidden(true)
            if let deadline {
                Text("Turns off at \(deadline.formatted(date: .omitted, time: .shortened))")
                    .monospacedDigit()
                Spacer(minLength: 0)
                menu
                Button {
                    schedule(nil)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                        .font(.system(size: 15))
                        .frame(width: 24, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Cancel timer")
                .accessibilityHint("Leaves Keep Mac awake on without a time limit.")
                .help("Cancel timer and keep the session on")
            } else {
                Text(isOn ? "Turn off in" : "Start for")
                Spacer(minLength: 0)
                ForEach([Preset.fifteen, .hour, .two], id: \.rawValue) { preset in
                    Button {
                        schedule(preset.seconds)
                    } label: {
                        Text(preset.brief)
                            .font(.system(size: 12, weight: .medium))
                            .frame(minWidth: 38, minHeight: 26)
                            .padding(.horizontal, 6)
                            .background(Color.lidAccent.opacity(0.10), in: Capsule())
                            .foregroundStyle(Color.lidAccent)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(!canSchedule)
                    .accessibilityLabel(actionTitle(preset))
                    .help(actionTitle(preset))
                }
                menu
            }
        }
        .font(.system(size: 13, weight: .medium))
        .frame(minHeight: 30)
        .lineLimit(1)
    }

    private func actionTitle(_ preset: Preset) -> String {
        isOn ? "Turn off in \(preset.title)" : "Keep awake for \(preset.title)"
    }

    private var menu: some View {
        Menu {
            ForEach(Preset.allCases, id: \.rawValue) { preset in
                Button(actionTitle(preset)) { schedule(preset.seconds) }
            }
        } label: {
            if deadline == nil {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 15))
                    .frame(width: 22, height: 26)
            } else {
                Text("Change")
            }
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(!canSchedule)
        .accessibilityLabel(deadline == nil ? "More durations" : "Change timer")
        .help(deadline == nil ? "More durations" : "Change the timer starting now")
    }
}

struct LidMuteControl: View {
    @ObservedObject var mute: LidMuteController

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "speaker.slash")
                .font(.system(size: 14, weight: .medium))
                .frame(width: 17)
                .foregroundStyle(mute.enabled ? Color.lidAccent : .secondary)
                .accessibilityHidden(true)
            Toggle(isOn: Binding(get: { mute.enabled }, set: mute.select)) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Mute on lid close").font(.system(size: 13, weight: .medium))
                    Text(mute.detail)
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
            .accessibilityLabel("Mute on lid close")
            .accessibilityHint(mute.detail)
        }
        .frame(minHeight: 36)
        .help("While Awake, mute the sound output when the lid closes. If it was already muted, it stays muted.")
    }
}
