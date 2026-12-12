import Darwin
import Foundation
import LidSwitchCore

/// App-owned evidence that the user left an untimed request armed. BEGIN
/// still needs current consent, independent inspection, and helper authority.
struct AutomaticResumeRecord: Equatable, Sendable {
    let policy: SessionPowerPolicy
    let bootID: String
    /// Nil represents an explicitly armed request that is safely detached.
    let sessionID: UUID?
    /// A crash between an accepted BEGIN and its first verified heartbeat
    /// can leave either the predecessor or this candidate as the last owner.
    let pendingID: UUID?
    /// Only an intentional handoff can carry a specific user-end across login.
    let orderlyEndID: UUID?
    let ac: Int?
    let battery: Int?

    private static let reservedID = "00000000-0000-0000-0000-000000000000"
    fileprivate static let disarmedPayload = "schema=1\nmode=disarmed\n"

    init?(policy: SessionPowerPolicy, bootID: String, sessionID: UUID?, ac: Int?, battery: Int?,
          pendingID: UUID? = nil, orderlyEndID: UUID? = nil) {
        guard let boot = BootIdentity.normalizeBootSessionUUID(bootID),
              bootID.lowercased() == boot, boot != Self.reservedID,
              sessionID?.uuidString != Self.reservedID,
              pendingID?.uuidString != Self.reservedID, pendingID == nil || pendingID != sessionID,
              orderlyEndID == nil || orderlyEndID == sessionID || orderlyEndID == pendingID,
              Self.validTimer(ac, selected: policy.pluggedIn),
              Self.validTimer(battery, selected: policy.onBattery)
        else { return nil }
        self.policy = policy
        self.bootID = boot
        self.sessionID = sessionID
        self.pendingID = pendingID
        self.orderlyEndID = orderlyEndID
        self.ac = ac
        self.battery = battery
    }

    private static func validTimer(_ value: Int?, selected: Bool) -> Bool {
        if let value { return selected && (0...1_440).contains(value) }
        return !selected
    }

    var storagePayload: String {
        [
            "schema=1",
            "mode=armed",
            "policy=\(policy.rawValue)",
            "boot_id=\(bootID)",
            "session_id=\(sessionID?.uuidString.lowercased() ?? "none")",
            "ac=\(ac.map { String($0) } ?? "none")",
            "battery=\(battery.map { String($0) } ?? "none")",
            "pending_id=\(pendingID?.uuidString.lowercased() ?? "none")",
            "orderly_end_id=\(orderlyEndID?.uuidString.lowercased() ?? "none")",
            "",
        ].joined(separator: "\n")
    }

    static func parse(_ payload: String) -> Self? {
        let lines = payload.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count == 10, lines[0] == "schema=1", lines[1] == "mode=armed",
              let mask = UInt64(lines[2].dropFirst("policy=".count)),
              let policy = SessionPowerPolicy(rawValue: mask),
              let record = Self(
                policy: policy,
                bootID: String(lines[3].dropFirst("boot_id=".count)),
                sessionID: UUID(uuidString: String(lines[4].dropFirst("session_id=".count))),
                ac: Int(lines[5].dropFirst("ac=".count)),
                battery: Int(lines[6].dropFirst("battery=".count)),
                pendingID: UUID(uuidString: String(lines[7].dropFirst("pending_id=".count))),
                orderlyEndID: UUID(uuidString: String(lines[8].dropFirst("orderly_end_id=".count)))
              ), record.storagePayload.utf8.elementsEqual(payload.utf8) else { return nil }
        return record
    }
}

enum AutomaticResumeStore {
    private static let fileName = "automatic-resume"
    private static let lock = NSLock()

    static func read() throws -> AutomaticResumeRecord? {
        try read(in: AppPaths.userSupportDirectory, ancestryPolicy: .production)
    }

    static func write(_ record: AutomaticResumeRecord?) throws {
        try write(record, in: AppPaths.userSupportDirectory, ancestryPolicy: .production)
    }

    static func read(in directory: URL, ancestryPolicy: UserStateFileCapability.AncestryPolicy) throws -> AutomaticResumeRecord? {
        try lock.withLock { try readRecord(in: directory, ancestryPolicy: ancestryPolicy) }
    }

    static func write(
        _ record: AutomaticResumeRecord?, in directory: URL,
        ancestryPolicy: UserStateFileCapability.AncestryPolicy
    ) throws {
        let file = directory.appendingPathComponent(fileName, isDirectory: false)
        let payload = record?.storagePayload ?? AutomaticResumeRecord.disarmedPayload
        try lock.withLock {
            // Preserve unknown formats and unresolved evidence in place.
            _ = try readRecord(in: directory, ancestryPolicy: ancestryPolicy)
            try UserStateFileCapability.writePayload(
                payload, finalFile: file, supportDirectory: directory,
                temporaryPrefix: ".\(fileName).", ancestryPolicy: ancestryPolicy
            )
            // Verify the committed value even when writing an identical value.
            // Missing state cannot satisfy a verified disarm.
            let observed = try UserStateFileCapability.readPayload(
                finalFile: file, supportDirectory: directory, ancestryPolicy: ancestryPolicy
            )
            guard case .value(let persisted) = observed, persisted.utf8.elementsEqual(payload.utf8) else {
                throw UserStateFileCapability.Failure.committedIndeterminate(file.path, EIO)
            }
        }
    }

    private static func readRecord(
        in directory: URL, ancestryPolicy: UserStateFileCapability.AncestryPolicy
    ) throws -> AutomaticResumeRecord? {
        let file = directory.appendingPathComponent(fileName, isDirectory: false)
        switch try UserStateFileCapability.readPayload(
            finalFile: file, supportDirectory: directory, ancestryPolicy: ancestryPolicy
        ) {
        case .missing:
            return nil
        case .value(let payload):
            if payload.utf8.elementsEqual(AutomaticResumeRecord.disarmedPayload.utf8) { return nil }
            guard let record = AutomaticResumeRecord.parse(payload) else {
                throw UserStateFileCapability.Failure.invalidPersistence(file.path)
            }
            return record
        case .retainedResidue(let path):
            throw UserStateFileCapability.Failure.retainedResidue(path)
        case .missingWithRecognizedArchive, .recognizedLegacyPlaintext:
            throw UserStateFileCapability.Failure.invalidPersistence(file.path)
        }
    }
}
