import Darwin
import Foundation
import LidSwitchCore
import XCTest
@testable import LidSwitch

final class AutomaticResumeRecordTests: XCTestCase {
    private let boot = "a5fee694-8457-45e3-a58a-ad6e21680e29"

    func testRoundTripsEachExactPowerPolicyAndDetachedIntent() throws {
        let generation = UUID()
        let ac = try XCTUnwrap(AutomaticResumeRecord(
            policy: .pluggedInOnly, bootID: boot.uppercased(), sessionID: generation, ac: 0, battery: nil
        ))
        let battery = try XCTUnwrap(AutomaticResumeRecord(
            policy: .batteryOnly, bootID: boot, sessionID: nil, ac: nil, battery: 1_440
        ))
        let both = try XCTUnwrap(AutomaticResumeRecord(
            policy: .all, bootID: boot, sessionID: generation, ac: 5, battery: 7
        ))
        XCTAssertEqual(ac.bootID, boot)
        XCTAssertEqual(battery.storagePayload,
                       "schema=1\nmode=armed\npolicy=2\nboot_id=\(boot)\nsession_id=none\nac=none\nbattery=1440\npending_id=none\norderly_end_id=none\n")
        let root = try TestSandbox.makeDirectory(label: "automatic-resume-roundtrip").url
        let policy = try UserStateFileCapability.AncestryPolicy.testSandbox(root: root)
        let pending = try XCTUnwrap(AutomaticResumeRecord(policy: .all, bootID: boot, sessionID: generation,
            ac: 5, battery: 7, pendingID: UUID(), orderlyEndID: generation))
        for record in [ac, battery, both, pending, battery] {
            XCTAssertEqual(AutomaticResumeRecord.parse(record.storagePayload), record)
            try AutomaticResumeStore.write(record, in: root, ancestryPolicy: policy)
            XCTAssertEqual(try AutomaticResumeStore.read(in: root, ancestryPolicy: policy), record)
        }
    }

    func testRejectsMalformedIdentityOrMissingAndUnselectedTimers() throws {
        let zero = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000000"))
        for bootID in ["unknown", " \(boot)", "\(boot)\n", zero.uuidString] {
            XCTAssertNil(AutomaticResumeRecord(policy: .all, bootID: bootID, sessionID: nil, ac: 5, battery: 7))
        }
        XCTAssertNil(AutomaticResumeRecord(policy: .all, bootID: boot, sessionID: zero, ac: 5, battery: 7))
        let session = UUID()
        for invalid in [zero, session] {
            XCTAssertNil(AutomaticResumeRecord(policy: .all, bootID: boot, sessionID: session,
                                               ac: 5, battery: 7, pendingID: invalid))
        }
        XCTAssertNil(AutomaticResumeRecord(policy: .all, bootID: boot, sessionID: session,
                                           ac: 5, battery: 7, orderlyEndID: UUID()))
        XCTAssertNil(AutomaticResumeRecord(policy: .pluggedInOnly, bootID: boot, sessionID: nil, ac: 5, battery: 7))
        XCTAssertNil(AutomaticResumeRecord(policy: .batteryOnly, bootID: boot, sessionID: nil, ac: 0, battery: 7))
        XCTAssertNil(AutomaticResumeRecord(policy: .all, bootID: boot, sessionID: nil, ac: nil, battery: 7))
        XCTAssertNil(AutomaticResumeRecord(policy: .all, bootID: boot, sessionID: nil, ac: 5, battery: nil))
        for timer in [-1, 1_441] {
            XCTAssertNil(AutomaticResumeRecord(policy: .all, bootID: boot, sessionID: nil, ac: timer, battery: 7))
            XCTAssertNil(AutomaticResumeRecord(policy: .all, bootID: boot, sessionID: nil, ac: 5, battery: timer))
        }
    }

    func testParserRequiresCanonicalVersionedFields() throws {
        let record = try makeRecord()
        let payload = record.storagePayload
        for (original, replacement) in [
            ("schema=1", "schema=2"), ("mode=armed", "mode=disarmed"),
            ("policy=1", "policy=0"), ("policy=1", "policy=01"),
            (boot, boot.uppercased()), ("session_id=none", "session_id=unavailable"),
            ("ac=5", "ac=05"), ("ac=5", "xx=5"), ("battery=none", "battery=0"),
            ("ac=5\nbattery=none", "battery=none\nac=5"),
        ] {
            XCTAssertNil(AutomaticResumeRecord.parse(payload.replacingOccurrences(of: original, with: replacement)))
        }
        XCTAssertNil(AutomaticResumeRecord.parse(String(payload.dropLast())))
        XCTAssertNil(AutomaticResumeRecord.parse(payload + "policy=1\n"))
        XCTAssertNil(AutomaticResumeRecord.parse(payload.replacingOccurrences(of: "\n", with: "\r\n")))
        XCTAssertNil(AutomaticResumeRecord.parse(PowerPreferences.disabled.storagePayload))
    }

    func testWriteNilCommitsExplicitDisarmOnMissingAndExistingState() throws {
        let root = try TestSandbox.makeDirectory(label: "automatic-resume-disarm").url
        let support = root.appendingPathComponent("support", isDirectory: true)
        let file = support.appendingPathComponent("automatic-resume")
        let policy = try UserStateFileCapability.AncestryPolicy.testSandbox(root: root)
        XCTAssertNil(try AutomaticResumeStore.read(in: support, ancestryPolicy: policy))
        let updates: [AutomaticResumeRecord?] = [nil, try makeRecord(), nil, nil]
        for record in updates {
            try AutomaticResumeStore.write(record, in: support, ancestryPolicy: policy)
            XCTAssertEqual(try AutomaticResumeStore.read(in: support, ancestryPolicy: policy), record)
            XCTAssertEqual(try UserStateFileCapability.readPayload(
                finalFile: file, supportDirectory: support, ancestryPolicy: policy
            ), .value(record?.storagePayload ?? "schema=1\nmode=disarmed\n"))
        }
        var status = stat()
        XCTAssertEqual(lstat(file.path, &status), 0)
        XCTAssertEqual(status.st_mode, S_IFREG | 0o600)
    }

    func testRejectsPlaintextAndForeignJournalWithoutOverwritingThem() throws {
        let record = try makeRecord()
        for mode: mode_t in [0o600, 0o644] {
            let root = try TestSandbox.makeDirectory(label: "automatic-resume-plaintext").url
            let file = root.appendingPathComponent("automatic-resume")
            let policy = try UserStateFileCapability.AncestryPolicy.testSandbox(root: root)
            try writeFixture(record.storagePayload, to: file, mode: mode)
            XCTAssertThrowsError(try AutomaticResumeStore.read(in: root, ancestryPolicy: policy))
            XCTAssertThrowsError(try AutomaticResumeStore.write(nil, in: root, ancestryPolicy: policy))
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), record.storagePayload)
        }

        let root = try TestSandbox.makeDirectory(label: "automatic-resume-foreign-journal").url
        let file = root.appendingPathComponent("automatic-resume")
        let policy = try UserStateFileCapability.AncestryPolicy.testSandbox(root: root)
        try UserStateFileCapability.writePayload(
            PowerPreferences.disabled.storagePayload, finalFile: file, supportDirectory: root,
            temporaryPrefix: ".automatic-resume.", ancestryPolicy: policy
        )
        let original = try Data(contentsOf: file)
        XCTAssertThrowsError(try AutomaticResumeStore.read(in: root, ancestryPolicy: policy))
        XCTAssertThrowsError(try AutomaticResumeStore.write(nil, in: root, ancestryPolicy: policy))
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    func testRefusesLinkedRecordsAndPreservesTheirTarget() throws {
        let root = try TestSandbox.makeDirectory(label: "automatic-resume-link").url
        let file = root.appendingPathComponent("automatic-resume")
        let target = root.appendingPathComponent("desired-state")
        let policy = try UserStateFileCapability.AncestryPolicy.testSandbox(root: root)
        try DesiredStateStore.write(.disabled, supportDirectory: root, stateFile: target, ancestryPolicy: policy)
        let expected = try Data(contentsOf: target)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
        XCTAssertThrowsError(try AutomaticResumeStore.read(in: root, ancestryPolicy: policy))
        XCTAssertThrowsError(try AutomaticResumeStore.write(nil, in: root, ancestryPolicy: policy))
        XCTAssertEqual(try Data(contentsOf: target), expected)

        // The held sandbox forbids creating a hard link. Change only the
        // observed link count in the same private-journal metadata check.
        var info = stat()
        XCTAssertEqual(lstat(target.path, &info), 0)
        func accepted(links: nlink_t) -> Bool {
            UserStateFileCapability.privateRegularMetadataIsSafe(
                mode: info.st_mode, uid: info.st_uid, gid: info.st_gid, linkCount: links,
                isRegular: info.st_mode & S_IFMT == S_IFREG)
        }
        XCTAssertTrue(accepted(links: info.st_nlink))
        XCTAssertFalse(accepted(links: 2))
    }

    func testRelatedResidueFailsClosedWhileIndependentRecordsRemainReadable() throws {
        let root = try TestSandbox.makeDirectory(label: "automatic-resume-residue").url
        let desired = root.appendingPathComponent("desired-state")
        let lease = root.appendingPathComponent("activation-lease")
        let policy = try UserStateFileCapability.AncestryPolicy.testSandbox(root: root)
        try DesiredStateStore.write(.disabled, supportDirectory: root, stateFile: desired, ancestryPolicy: policy)
        let desiredBytes = try Data(contentsOf: desired)
        let file = root.appendingPathComponent("automatic-resume")
        try AutomaticResumeStore.write(try makeRecord(), in: root, ancestryPolicy: policy)
        let armedBytes = try Data(contentsOf: file)

        let tempName = ".automatic-resume.\(UUID().uuidString.lowercased())"
        let temp = root.appendingPathComponent(tempName)
        try writeFixture("partial", to: temp, mode: 0o600)
        try assertIndependentRecords()

        var identity = stat()
        XCTAssertEqual(lstat(temp.path, &identity), 0)
        let quarantine = root.appendingPathComponent(
            ".lidswitch-abandoned-\(tempName)--\(identity.st_dev)-\(identity.st_ino)-\(UUID().uuidString.lowercased())"
        )
        try FileManager.default.moveItem(at: temp, to: quarantine)
        try assertIndependentRecords()

        func assertIndependentRecords() throws {
            XCTAssertThrowsError(try AutomaticResumeStore.read(in: root, ancestryPolicy: policy)) { error in
                guard case UserStateFileCapability.Failure.retainedResidue = error else {
                    return XCTFail("Expected automatic-resume residue, got \(error)")
                }
            }
            XCTAssertThrowsError(try AutomaticResumeStore.write(nil, in: root, ancestryPolicy: policy))
            XCTAssertEqual(try Data(contentsOf: file), armedBytes)
            XCTAssertEqual(try Data(contentsOf: desired), desiredBytes)
            XCTAssertEqual(DesiredStateStore.readPreferences(from: desired, capabilityPolicy: policy), .value(.disabled))
            guard case .missing = ActivationLeaseStore.read(from: lease, capabilityPolicy: policy) else {
                return XCTFail("Resume residue must leave the absent activation lease independently readable")
            }
        }
    }

    func testTornDisarmCannotReviveAnOlderArmedSlot() throws {
        let root = try TestSandbox.makeDirectory(label: "automatic-resume-torn-disarm").url
        let file = root.appendingPathComponent("automatic-resume")
        let policy = try UserStateFileCapability.AncestryPolicy.testSandbox(root: root)
        try AutomaticResumeStore.write(try makeRecord(), in: root, ancestryPolicy: policy)
        try AutomaticResumeStore.write(nil, in: root, ancestryPolicy: policy)
        var bytes = try Data(contentsOf: file)
        let disarmed = try XCTUnwrap(bytes.range(of: Data("mode=disarmed".utf8)))
        bytes[disarmed.lowerBound] ^= 1
        try bytes.write(to: file)
        XCTAssertThrowsError(try AutomaticResumeStore.read(in: root, ancestryPolicy: policy)) { error in
            guard case UserStateFileCapability.Failure.committedIndeterminate = error else {
                return XCTFail("Expected rejection of the torn disarm, got \(error)")
            }
        }
    }

    func testKnownForeignResidueDoesNotBlockResumeButMalformedResumeResidueDoes() throws {
        let root = try TestSandbox.makeDirectory(label: "automatic-resume-other-residue").url
        let policy = try UserStateFileCapability.AncestryPolicy.testSandbox(root: root)
        let desiredTemp = root.appendingPathComponent(".desired-state.\(UUID().uuidString.lowercased())")
        try writeFixture("interrupted preferences", to: desiredTemp, mode: 0o600)
        XCTAssertNil(try AutomaticResumeStore.read(in: root, ancestryPolicy: policy))
        let record = try makeRecord()
        try AutomaticResumeStore.write(record, in: root, ancestryPolicy: policy)
        XCTAssertEqual(try AutomaticResumeStore.read(in: root, ancestryPolicy: policy), record)

        let malformed = root.appendingPathComponent(".automatic-resume.not-a-uuid")
        try writeFixture("unknown", to: malformed, mode: 0o600)
        XCTAssertThrowsError(try AutomaticResumeStore.read(in: root, ancestryPolicy: policy)) { error in
            guard case UserStateFileCapability.Failure.retainedResidue = error else {
                return XCTFail("Expected malformed residue to fail closed, got \(error)")
            }
        }
    }

    private func makeRecord() throws -> AutomaticResumeRecord {
        try XCTUnwrap(AutomaticResumeRecord(policy: .pluggedInOnly, bootID: boot, sessionID: nil, ac: 5, battery: nil))
    }

    private func writeFixture(_ payload: String, to file: URL, mode: mode_t) throws {
        try Data(payload.utf8).write(to: file)
        XCTAssertEqual(chmod(file.path, mode), 0)
    }
}
