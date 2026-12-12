import Foundation

/// Prefer the verified display contract over the switch position. ON can
/// also mean paused, setting up, or waiting for the first acknowledgement.
struct LidPanelSummary: Equatable {
    let sky: LidLandscape.Sky
    let title: String
    let caption: String?
    let sourceIcon: String
    let note: String?
    let isWarning: Bool
    let showsProgress: Bool
    let showsTimer: Bool

    @MainActor
    init(controller: PowerController, panel: LidSwitchPanelPresentation) {
        let status = controller.displayedStatus
        let snapshot = controller.snapshot
        let settled = controller.operationPhase == .idle
        let paused = settled && controller.keepAwakeRequested && status.tone == .neutral
            && snapshot.canStartSessionOnKnownSource && !snapshot.preferences.allows(snapshot.source)
        let awake = status.tone == .active && snapshot.sessionActive
        let ready = status.tone == .neutral && snapshot.helperReady
            && snapshot.canStartSessionOnKnownSource && !controller.isKeepAwakeOn
        let unknown = snapshot.checkedAt == .distantPast || snapshot.installationInventoryPending
        let restoring = controller.isEndingRestoring || controller.isCancelRestoring
        let verifying = controller.isStarting || (status.tone == .progress && settled)
        showsProgress = status.tone == .progress || restoring || (status.tone == .neutral && unknown)
        isWarning = status.tone == .warning || controller.errorMessage != nil
        showsTimer = controller.autoStopDate != nil || (snapshot.helperReady && !isWarning
            && controller.powerPreferences.sessionPowerPolicy != nil
            && (awake || paused || (ready && snapshot.preferences.allows(snapshot.source))
                || verifying || restoring))

        switch snapshot.source {
        case .ac: sourceIcon = "powerplug.fill"
        case .battery(let percent):
            switch percent {
            case .some(0...12): sourceIcon = "battery.0percent"
            case .some(13...37): sourceIcon = "battery.25percent"
            case .some(38...62): sourceIcon = "battery.50percent"
            case .some(63...87): sourceIcon = "battery.75percent"
            case .some(88...100): sourceIcon = "battery.100percent"
            default: sourceIcon = "minus.plus.batteryblock"
            }
        case .unknown: sourceIcon = "questionmark.circle"
        }

        if controller.checkingSleepAfterSession {
            sky = .overcast
            title = status.title
            caption = "Checking sleep settings…"
        } else if awake {
            sky = .day
            title = status.title
            caption = "You can close the lid."
        } else if paused {
            sky = .sunset
            title = status.title
            caption = status.detail
        } else if ready {
            sky = .night
            title = status.title
            if let kept = snapshot.preservedTimerDetail {
                caption = kept
            } else if snapshot.previousPeerProcessEndedSafely {
                caption = "Sleep settings restored."
            } else if controller.powerPreferences.sessionPowerPolicy != nil
                        && !snapshot.preferences.allows(snapshot.source) {
                caption = snapshot.source.isAC ? "Set for battery only." : "Set for plugged in only."
            } else {
                caption = "Your Mac can sleep."
            }
        } else if restoring || verifying {
            sky = .overcast
            title = status.title
            caption = restoring ? "Keep LidSwitch open."
                : snapshot.timerCheckPending ? "Keep the lid open." : "Wait before closing the lid."
        } else if !snapshot.helperReady && !isWarning && panel.masterEnabled && settled && !showsProgress {
            sky = .night
            title = "Off"
            caption = "Set up on first use."
        } else {
            sky = isWarning ? .sunset : .overcast
            title = status.title
            caption = nil
        }

        if (settled || controller.operationPhase == .recoveryRequired),
           let detail = HelperRestoreGuidance.recoveryDetail(snapshot, requiresRepair: controller.restoreRequiresHelperRepair) {
            note = detail
        } else if controller.checkingSleepAfterSession {
            note = "Keep the lid open until the check finishes."
        } else if let error = controller.errorMessage {
            note = error
        } else if awake || paused || restoring || verifying {
            note = nil
        } else if ready && controller.powerPreferences.sessionPowerPolicy != nil {
            note = nil
        } else if showsProgress && unknown && settled {
            note = nil
        } else {
            note = panel.guidance ?? status.detail
        }
    }
}
