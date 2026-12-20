import Darwin
import Foundation
import LidSwitchCore

enum DebugCommands {
    static func handleIfNeeded() {
        guard let command = CommandLine.arguments.dropFirst().first else {
            return
        }

        switch command {
        case "--print-helper":
            print(AppPaths.bundledHelperFile.path)
            exit(0)
        case "--print-plist":
            print(PrivilegedHelperManager.diagnosticLaunchDaemonPlist())
            exit(0)
        case "--print-install-script":
            print(PrivilegedHelperManager.diagnosticInstallScript())
            exit(0)
        case "--print-uninstall-script":
            print(PrivilegedHelperManager.diagnosticUninstallScript())
            exit(0)
        case "--print-restore-script":
            print(PrivilegedHelperManager.diagnosticRestoreScript())
            exit(0)
        case "--print-helper-status":
            let snapshot = PowerInspector.snapshot(inspectionPolicy: .forceFresh)
            print("systemBuild=\(snapshot.systemBuild ?? "unknown")")
            print("systemVersion=\(SystemBuild.productVersion() ?? "unknown")")
            let reference = CompatibilityPolicy.activationReference(for: snapshot.systemBuild)
            print("activationReference=\(reference ?? "unsupported")")
            print("helperArtifactsPresent=\(snapshot.helperArtifactsPresent)")
            print("helperLoaded=\(snapshot.helperLoaded)")
            print("helperReady=\(snapshot.helperReady)")
            print("helperNeedsUpdate=\(snapshot.helperNeedsUpdate)")
            print("helperVersionMatch=\(PowerInspector.installedHelperVersionMatches())")
            print("legacyResiduePresent=\(snapshot.legacyResiduePresent)")
            // This short-lived process cannot own the GUI's session. Keep
            // process ownership separate from the helper's public report.
            print("helperReportedState=\(snapshot.helperStatus?.state ?? "unknown")")
            print("helperReportFresh=\(snapshot.helperStatus?.isFresh(at: snapshot.checkedAt) == true)")
            print("sessionScope=callingProcess")
            print("sessionActive=\(snapshot.sessionActive)")
            print("sessionPending=\(snapshot.sessionPending)")
            print("sleepDisabled=\(snapshot.sleepDisabled)")
            print("sleepDisabledVerified=\(snapshot.sleepDisabledVerified)")
            exit(0)
        default:
            return
        }
    }
}
