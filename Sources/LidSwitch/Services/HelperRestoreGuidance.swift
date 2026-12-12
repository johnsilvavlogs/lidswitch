import Foundation
import LidSwitchCore
import LidSwitchXPCBridge

/// Presentation and routing only. No error, status projection, or repair CTA
/// confers authority or proves that macOS sleep has been restored.
extension HelperControlError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .unavailable:
            return "LidSwitch could not connect to its installed helper."
        case .indeterminateTransport:
            return "The helper's reply was interrupted or timed out. The requested change is not yet verified."
        case let .transport(status):
            if status == Int32(LS_XPC_STATUS_AUTHENTICATION_OR_PROTOCOL_FAILURE.rawValue) {
                return "LidSwitch could not verify the installed helper's identity or reply."
            }
            return "LidSwitch could not complete the helper request."
        case let .rejected(reason):
            switch reason {
            case "containment-pending", "containment-extinction-unproven":
                return "The helper cannot prove that an earlier power-setting process has stopped. Sleep restoration remains blocked for safety."
            case "containment-extinguished-explicit-recovery-required":
                return "The earlier power-setting process has stopped, but the helper could not verify the saved sleep settings."
            default:
                return "The helper could not safely complete this request."
            }
        case .malformedReply:
            return "The helper's reply could not be verified."
        }
    }

    /// A timeout/interruption or pending cleanup may still converge through
    /// ordinary RESTORE. Only a definite failure offers explicit repair.
    /// This classification never requests administrator access by itself.
    var requiresInlineRepair: Bool {
        switch self {
        case .unavailable, .malformedReply:
            return true
        case let .transport(status):
            return status == Int32(LS_XPC_STATUS_AUTHENTICATION_OR_PROTOCOL_FAILURE.rawValue)
        case let .rejected(reason):
            return reason == "containment-extinction-unproven"
                || reason == "containment-extinguished-explicit-recovery-required"
        case .indeterminateTransport:
            return false
        }
    }
}

enum HelperRestoreGuidance {
    static func recoveryDetail(_ snapshot: PowerSnapshot, requiresRepair: Bool = false) -> String? {
        guard snapshot.helperRecoveryRequired else { return nil }
        let issue: String
        switch snapshot.sleepRecoveryIssue {
        case .activationChanged: issue = "Sleep settings changed during setup."
        case .restorationChanged: issue = "Sleep settings changed during recovery."
        case .timerChanged: issue = "A sleep timer changed again."
        case .resultIndeterminate, .resultUnknown: issue = "Sleep settings remain unverified."
        case nil:
            switch snapshot.helperStatus?.reason {
            case "power-precondition-conflict": issue = "The plugged-in timer changed."
            case "battery-precondition-conflict": issue = "The battery timer changed."
            default: return nil
            }
        }
        let live = snapshot.sleepDisabledVerified
            ? (snapshot.sleepDisabled ? "Sleep is still disabled." : "The sleep override is off.")
            : "The sleep override is unverified."
        let action: String
        if snapshot.ownedSessionID != nil {
            action = "Turn off to end the session."
        } else if snapshot.helperReady && !requiresRepair {
            action = "Choose Restore Sleep to check again."
        } else if snapshot.canPrepareHelper && snapshot.sleepDisabledVerified {
            action = "Choose \(snapshot.helperNeedsUpdate ? "Update Helper" : snapshot.helperPreparationCTA.title) to continue."
        } else {
            action = "Keep LidSwitch open and check again."
        }
        return "\(live) \(issue) Keep the lid open. \(action)"
    }

    static let repairDetail = "Normal sleep has not been verified. Choose Repair Helper to run the administrator recovery check. Keep LidSwitch open until restoration is verified."
    static let awaitingStartVerification = "Keep LidSwitch open. It will check your sleep settings again automatically."

    // Wire reasons are diagnostic identifiers. A timeout, a rejected
    // request and a failed restoration need different instructions.
    static func startFailure(_ reason: String) -> String {
        if reason.hasPrefix("indeterminate-transport-") {
            return "The helper didn’t reply in time."
        }
        switch reason {
        case "helper-unavailable": return "LidSwitch couldn’t reach the helper."
        case "preflight-failed", "power-source-excluded", "ac-disconnect":
            return "Check your Mac’s power source and sleep settings."
        case "begin-withdrawn": return "The start request expired or was cancelled."
        default: return "LidSwitch couldn’t confirm the start with the helper."
        }
    }

    static func nextStep(requiresRepair: Bool) -> String {
        requiresRepair
            ? "Keep LidSwitch open and choose Repair Helper. macOS will ask for administrator approval."
            : "Keep LidSwitch open and try Restore Sleep again."
    }

    static func failureDetail(_ error: Error) -> String {
        (error as? HelperControlError)?.errorDescription
            ?? "The helper could not finish restoring sleep."
    }

    static func verificationDetail(_ snapshot: PowerSnapshot) -> String {
        guard snapshot.sleepDisabledVerified else {
            return "LidSwitch could not read the current sleep setting."
        }
        return snapshot.sleepDisabled
            ? "macOS still reports an active sleep override."
            : "The sleep override is off. LidSwitch still needs to verify the previous session and its saved settings."
    }
}
