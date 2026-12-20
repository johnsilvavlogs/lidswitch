import Darwin
import Foundation

/// Caches the first successful value of a process-lifetime invariant while
/// preserving fail-closed retries when the underlying kernel read is
/// temporarily unavailable. The loader runs under the lock, so concurrent
/// first readers cannot duplicate the expensive lookup or publish different
/// values.
final class ProcessInvariantCache<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var cachedValue: Value?

    func value(load: () -> Value?) -> Value? {
        lock.lock()
        defer { lock.unlock() }

        if let cachedValue {
            return cachedValue
        }
        guard let loaded = load() else {
            return nil
        }
        cachedValue = loaded
        return loaded
    }
}

public struct ActivationLease: Equatable, Sendable {
    public static let schemaVersion = 1
    public static let maximumLifetime: TimeInterval = 30

    public let sessionID: UUID
    public let bootID: String
    public let expiresAt: Date
    public let issuedMonotonic: TimeInterval
    public let expiresMonotonic: TimeInterval
    public let ownerUID: uid_t
    public let systemBuild: String

    public init(
        sessionID: UUID,
        bootID: String,
        expiresAt: Date,
        issuedMonotonic: TimeInterval,
        expiresMonotonic: TimeInterval,
        ownerUID: uid_t,
        systemBuild: String
    ) {
        self.sessionID = sessionID
        self.bootID = bootID
        self.expiresAt = expiresAt
        self.issuedMonotonic = issuedMonotonic
        self.expiresMonotonic = expiresMonotonic
        self.ownerUID = ownerUID
        self.systemBuild = systemBuild
    }

    public var storagePayload: String {
        [
            "schema=\(Self.schemaVersion)",
            "mode=active",
            "session=\(sessionID.uuidString.lowercased())",
            "boot=\(bootID)",
            "expires=\(Int(expiresAt.timeIntervalSince1970))",
            "issued_mono=\(issuedMonotonic)",
            "expires_mono=\(expiresMonotonic)",
            "uid=\(ownerUID)",
            "build=\(systemBuild)",
            "",
        ].joined(separator: "\n")
    }

    public func validationFailure(
        now _: Date,
        nowMonotonic: TimeInterval,
        currentBootID: String,
        expectedOwnerUID: uid_t,
        currentSystemBuild: String,
        maximumLifetime: TimeInterval = Self.maximumLifetime
    ) -> LeaseValidationFailure? {
        guard bootID == currentBootID else {
            return .bootMismatch
        }
        guard ownerUID == expectedOwnerUID else {
            return .ownerMismatch
        }
        guard systemBuild == currentSystemBuild else {
            return .buildMismatch
        }
        guard issuedMonotonic <= nowMonotonic,
              expiresMonotonic > nowMonotonic
        else {
            return .expired
        }
        guard expiresMonotonic - issuedMonotonic <= maximumLifetime,
              expiresMonotonic - nowMonotonic <= maximumLifetime
        else {
            return .excessiveLifetime
        }
        return nil
    }

    public static func parse(_ raw: String) -> ActivationLease? {
        var values: [String: String] = [:]
        for line in raw.split(separator: "\n", omittingEmptySubsequences: true) {
            let parts = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else {
                return nil
            }
            let key = parts[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let value = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty, values[key] == nil else {
                return nil
            }
            values[key] = value
        }

        guard values.count == 9,
              values["schema"] == String(schemaVersion),
              values["mode"] == "active",
              let sessionRaw = values["session"],
              let sessionID = UUID(uuidString: sessionRaw),
              let bootID = values["boot"], !bootID.isEmpty,
              let expiresRaw = values["expires"],
              let expires = TimeInterval(expiresRaw),
              let issuedMonotonicRaw = values["issued_mono"],
              let issuedMonotonic = TimeInterval(issuedMonotonicRaw),
              let expiresMonotonicRaw = values["expires_mono"],
              let expiresMonotonic = TimeInterval(expiresMonotonicRaw),
              let ownerRaw = values["uid"],
              let ownerUID = uid_t(ownerRaw),
              let systemBuild = values["build"], !systemBuild.isEmpty
        else {
            return nil
        }

        return ActivationLease(
            sessionID: sessionID,
            bootID: bootID,
            expiresAt: Date(timeIntervalSince1970: expires),
            issuedMonotonic: issuedMonotonic,
            expiresMonotonic: expiresMonotonic,
            ownerUID: ownerUID,
            systemBuild: systemBuild
        )
    }
}

public enum MonotonicClock {
    /// The Mach timebase is immutable for a running kernel. Resolve it once per
    /// process so heartbeat, lease, and recovery paths pay only for the
    /// continuous-clock read on subsequent calls.
    private static let timebase: (numer: UInt32, denom: UInt32) = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return (info.numer, info.denom)
    }()

    public static func seconds() -> TimeInterval {
        let ticks = mach_continuous_time()
        return TimeInterval(ticks) * TimeInterval(timebase.numer) / TimeInterval(timebase.denom) / 1_000_000_000
    }
}

public enum LeaseValidationFailure: String, Error, Equatable, Sendable {
    case malformed
    case unsafeFile
    case bootMismatch
    case ownerMismatch
    case buildMismatch
    case expired
    case excessiveLifetime
}

public enum BootIdentity {
    private static let cache = ProcessInvariantCache<String>()

    public static func current() -> String? {
        cache.value(load: readCurrent)
    }

    private static func readCurrent() -> String? {
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0,
              size > 1
        else {
            return nil
        }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("kern.bootsessionuuid", &buffer, &size, nil, 0) == 0 else {
            return nil
        }
        if let terminator = buffer.firstIndex(of: 0) {
            buffer.removeSubrange(terminator...)
        }
        return normalizeBootSessionUUID(
            String(decoding: buffer.map(UInt8.init(bitPattern:)), as: UTF8.self)
        )
    }

    public static func normalizeBootSessionUUID(_ raw: String) -> String? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
        guard let uuid = UUID(uuidString: value) else { return nil }
        return uuid.uuidString.lowercased()
    }
}

public enum SystemBuild {
    private static let cache = ProcessInvariantCache<String>()
    private static let versionCache = ProcessInvariantCache<String>()

    public static func current() -> String? {
        cache.value { kernelString("kern.osversion") }
    }

    public static func productVersion() -> String? {
        versionCache.value { kernelString("kern.osproductversion") }
    }

    private static func kernelString(_ key: String) -> String? {
        var size = 0
        guard sysctlbyname(key, nil, &size, nil, 0) == 0, (2...65).contains(size)
        else {
            return nil
        }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(key, &buffer, &size, nil, 0) == 0,
              size == buffer.count, buffer.firstIndex(of: 0) == size - 1
        else { return nil }
        return String(bytes: buffer.dropLast().map(UInt8.init(bitPattern:)), encoding: .ascii)
    }
}

public enum CompatibilityPolicy {
    public static let qualifiedBuilds = ReleaseIdentity.qualifiedSystemBuilds

    /// Only a release's exact reference builds are legal launchd and policy
    /// values. Never accept a caller-provided patch build as a new reference.
    public static func isQualified(systemBuild: String) -> Bool {
        qualifiedBuilds.contains(systemBuild)
    }

    /// App and daemon resolve their own kernel observations independently.
    /// Keep the real build for leases and diagnostics. Only enrollment uses
    /// the stable reference, so a patch need not rewrite root-owned files.
    public static func activationReference(
        for systemBuild: String?, productVersion: String? = SystemBuild.productVersion()
    ) -> String? {
        guard let systemBuild else { return nil }
        if isQualified(systemBuild: systemBuild) { return systemBuild }
        guard let productVersion, let patch = patchNumber(productVersion),
              let revision = buildRevision(systemBuild) else { return nil }
        for (reference, baseline) in ReleaseIdentity.patchBaselines {
            guard isQualified(systemBuild: reference),
                  systemBuild.prefix(3) == reference.prefix(3),
                  let minimum = buildRevision(reference), revision > minimum,
                  let basePatch = patchNumber(baseline),
                  patch.line == basePatch.line, patch.number > basePatch.number
            else { continue }
            return reference
        }
        return nil
    }

    private static func buildRevision(_ build: String) -> Int? {
        guard (4...7).contains(build.utf8.count) else { return nil }
        let digits = build.dropFirst(3)
        guard digits.first != "0", digits.utf8.allSatisfy({ (48...57).contains($0) })
        else { return nil }
        return Int(digits)
    }

    private static func patchNumber(_ version: String) -> (line: Substring, number: Int)? {
        guard version.utf8.count <= 9, let separator = version.lastIndex(of: ".") else { return nil }
        let digits = version[version.index(after: separator)...]
        guard (1...3).contains(digits.utf8.count), digits.count == 1 || digits.first != "0",
              digits.utf8.allSatisfy({ (48...57).contains($0) }), let patch = Int(digits)
        else { return nil }
        return (version[..<separator], patch)
    }

    // A recovery command still needs valid arguments on an unknown OS.
    // Never use this fallback to grant installation or activation.
    static func helperArgumentBuild(for current: String?) -> String {
        activationReference(for: current) ?? ReleaseIdentity.recoveryBuild
    }
}
