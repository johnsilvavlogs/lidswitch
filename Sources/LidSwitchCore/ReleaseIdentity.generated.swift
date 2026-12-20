import Foundation

// Generated from release/identity.json by scripts/render-release-identity.mjs.
// Do not edit this tracked mirror; the renderer's --check mode rejects drift.
public enum ReleaseIdentity {
    public static let appVersion = "0.7.3"
    public static let appBuild = "34"
    public static let helperVersion = "34"
    public static let xpcProtocolVersion: UInt32 = 12
    public static let enrollmentPolicyProtocolVersion: UInt32 = 1
    public static let releaseTag = "v0.7.3"
    public static let appBundleIdentifier = "com.johnsilva.LidSwitch"
    public static let helperLabel = "com.johnsilva.lidswitch.helper"
    public static let machService = "com.johnsilva.lidswitch.helper.control"
    public static let qualifiedSystemBuilds: Set<String> = ["26B123", "25G342"]
    public static let patchBaselines: [String: String] = [
        "26B123": "27.2.0",
        "25G342": "26.7.3",
    ]
    public static let recoveryBuild = "26B123"
    public static var qualifiedSystemBuild: String {
        CompatibilityPolicy.helperArgumentBuild(for: SystemBuild.current())
    }
    public static let channel = "manual-ad-hoc"
    public static let rootSupportDirectory = "/Library/Application Support/LidSwitch"
    public static let rootHelperPath = "/Library/Application Support/LidSwitch/Current/LidSwitchHelper"
    public static let rootAppliedStatePath = "/Library/Application Support/LidSwitch/applied-state"
    public static let rootStatusPath = "/Library/Application Support/LidSwitch/helper-status"
    public static let rootEnrollmentPolicyPath = "/Library/Application Support/LidSwitch/Current/enrollment-policy"

    public static func programArguments(
        ownerUID: UInt32, executable: String = rootHelperPath, qualifiedBuild: String = qualifiedSystemBuild
    ) -> [String] {
        [
            executable,
            "--owner-uid", String(ownerUID),
            "--qualified-build", qualifiedBuild,
            "--support-directory", rootSupportDirectory,
            "--applied-state", rootAppliedStatePath,
            "--status-path", rootStatusPath,
            "--policy-path", rootEnrollmentPolicyPath,
        ]
    }
}
