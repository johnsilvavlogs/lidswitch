import Darwin
import Foundation
import LidSwitchCore

/// Durable recovery conclusions. `legacyRestoreOnly` never authorizes a
/// reconnect; it exists solely to make the legacy rollback boundary explicit.
enum RecoveryAssessment: Equatable {
    case pristineIdle
    case migratedIdle(String)
    /// A sessionless safe-idle conclusion reached only after the installed
    /// helper has retired an exact containment fence. It is not a pristine
    /// bootstrap: the durable proof retains that prior containment boundary.
    case detachedIdle(String)
    case terminalIdle(UUID, String)
    case recoveryRequired(String)
    case legacyRestoreOnly(AppliedState)
    case reconnectCandidate(AppliedState)
}

struct RecoveryProof: Equatable {
    enum Kind: String {
        case pristine
        case migrated
        case detachedSafeIdle = "detached-safe-idle"
        case terminal
        /// The installed helper reached a typed safe-idle/terminal conclusion,
        /// but could not complete the timer plus public-status transition.
        /// It is fail-closed until that same helper retries detached RESTORE.
        case detachedTransitionPending = "detached-transition-pending"
        case recoveryRequired = "recovery-required"
    }

    /// The transition retry must retain its pre-failure authority class. In
    /// particular, a terminal ledger can never be retried as empty/pristine.
    enum DetachedTransitionDisposition: String, CaseIterable {
        case pristine
        case migrated
        case detached
        case terminal

        var reason: String { "detached-transition-pending-\(rawValue)" }

        init?(sessionID: UUID?, reason: String) {
            guard reason == "detached-transition-pending-pristine"
                    || reason == "detached-transition-pending-migrated"
                    || reason == "detached-transition-pending-detached"
                    || reason == "detached-transition-pending-terminal"
            else { return nil }
            switch (reason, sessionID) {
            case ("detached-transition-pending-pristine", nil): self = .pristine
            case ("detached-transition-pending-migrated", nil): self = .migrated
            case ("detached-transition-pending-detached", nil): self = .detached
            case ("detached-transition-pending-terminal", .some): self = .terminal
            default: return nil
            }
        }
    }

    let kind: Kind
    let sessionID: UUID?
    let reason: String

    static let containmentExtinguished = RecoveryProof(
        kind: .recoveryRequired,
        sessionID: nil,
        reason: "containment-extinguished-explicit-recovery-required"
    )

    var detachedTransitionDisposition: DetachedTransitionDisposition? {
        guard kind == .detachedTransitionPending else { return nil }
        return .init(sessionID: sessionID, reason: reason)
    }

    static func detachedTransitionPending(
        _ disposition: DetachedTransitionDisposition,
        terminalSession: UUID? = nil
    ) -> RecoveryProof? {
        switch disposition {
        case .pristine, .migrated, .detached:
            guard terminalSession == nil else { return nil }
            return .init(kind: .detachedTransitionPending, sessionID: nil, reason: disposition.reason)
        case .terminal:
            guard let terminalSession else { return nil }
            return .init(kind: .detachedTransitionPending, sessionID: terminalSession, reason: disposition.reason)
        }
    }

    var payload: String {
        [
            "schema=1",
            "kind=\(kind.rawValue)",
            "session=\(sessionID?.uuidString.lowercased() ?? "none")",
            "reason=\(reason)",
            "",
        ].joined(separator: "\n")
    }

    static func parse(_ raw: String) -> RecoveryProof? {
        var values: [String: String] = [:]
        for line in raw.split(separator: "\n", omittingEmptySubsequences: true) {
            let pair = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2, !pair[0].isEmpty, values[String(pair[0])] == nil else { return nil }
            values[String(pair[0])] = String(pair[1])
        }
        guard values.count == 4,
              values["schema"] == "1",
              let kind = values["kind"].flatMap(Kind.init(rawValue:)),
              let session = values["session"],
              let reason = values["reason"],
              reason.range(of: "^[a-z0-9-]{1,96}$", options: .regularExpression) != nil
        else { return nil }

        let proof: RecoveryProof
        switch kind {
        case .pristine:
            guard session == "none", reason == "bootstrap" else { return nil }
            proof = .init(kind: kind, sessionID: nil, reason: reason)
        case .terminal:
            guard let id = UUID(uuidString: session) else { return nil }
            proof = .init(kind: kind, sessionID: id, reason: reason)
        case .migrated:
            guard session == "none", reason.hasPrefix("legacy-") else { return nil }
            proof = .init(kind: kind, sessionID: nil, reason: reason)
        case .detachedSafeIdle:
            guard session == "none", reason == "containment-extinguished-detached-safe-idle" else { return nil }
            proof = .init(kind: kind, sessionID: nil, reason: reason)
        case .detachedTransitionPending:
            let pendingSession: UUID?
            if reason == DetachedTransitionDisposition.terminal.reason {
                guard let terminalSession = UUID(uuidString: session) else { return nil }
                pendingSession = terminalSession
            } else {
                // Nonterminal retry classes deliberately carry no session.
                // Do not collapse malformed session text to nil: that would
                // make an arbitrary payload parse as a pristine transition.
                guard session == "none" else { return nil }
                pendingSession = nil
            }
            guard let disposition = DetachedTransitionDisposition(sessionID: pendingSession, reason: reason) else { return nil }
            proof = .init(
                kind: kind,
                sessionID: disposition == .terminal ? pendingSession : nil,
                reason: reason
            )
        case .recoveryRequired:
            guard session == "none" else { return nil }
            proof = .init(kind: kind, sessionID: nil, reason: reason)
        }
        // Authority files have one canonical byte representation. This rejects
        // appended blank lines and non-canonical UUID casing rather than
        // accepting multiple byte strings as the same proof.
        return proof.payload == raw ? proof : nil
    }
}

/// The reservation ledger records history; this root-private record stores
/// the one mutable phase for the exact active generation. A `reserved` record
/// is never proof that the privileged setter completed.
struct RecoveryBudgetState: Equatable {
    enum Phase: String { case reserved, spent }

    static let basename = "recovery-budget-state"
    static let maximumBytes = 192
    let sessionID: UUID
    let phase: Phase

    var payload: String {
        [
            "schema=1",
            "session=\(sessionID.uuidString.lowercased())",
            "phase=\(phase.rawValue)",
            "",
        ].joined(separator: "\n")
    }

    static func parse(_ raw: String) -> RecoveryBudgetState? {
        guard raw.utf8.count <= maximumBytes else { return nil }
        let lines = raw.split(separator: "\n", omittingEmptySubsequences: true)
        guard lines.count == 3 else { return nil }
        var values: [String: String] = [:]
        for line in lines {
            let pair = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2,
                  values.updateValue(String(pair[1]), forKey: String(pair[0])) == nil
            else { return nil }
        }
        guard values["schema"] == "1",
              let rawSession = values["session"],
              let session = UUID(uuidString: rawSession),
              session.uuidString.lowercased() == rawSession,
              let phase = values["phase"].flatMap(Phase.init(rawValue:))
        else { return nil }
        let state = RecoveryBudgetState(sessionID: session, phase: phase)
        return state.payload == raw ? state : nil
    }
}

/// Root-private, sessionless crash journal for releases that persisted only
/// original timer values. It is published and verified before the first native
/// setter. Every later step is recoverable from the journal plus a fresh native
/// read, so a crash can never require a guessed UUID or rearm protection.
struct LegacyRecoveryJournal: Equatable {
    enum Phase: String { case prepared, nativeSafe = "native-safe", proofPublished = "proof-published" }
    enum TimerDisposition: Equatable {
        case notRequired
        case pending
        case satisfied
        case restored
        case superseded(Int)

        var token: String {
            switch self {
            case .notRequired: return "not-required"
            case .pending: return "pending"
            case .satisfied: return "satisfied"
            case .restored: return "restored"
            case let .superseded(value): return "superseded-\(value)"
            }
        }

        static func parse(_ raw: String) -> TimerDisposition? {
            switch raw {
            case "not-required": return .notRequired
            case "pending": return .pending
            case "satisfied": return .satisfied
            case "restored": return .restored
            default:
                let prefix = "superseded-"
                guard raw.hasPrefix(prefix),
                      let value = Int(raw.dropFirst(prefix.count)),
                      value > 0, value <= 1_440,
                      raw == prefix + String(value)
                else { return nil }
                return .superseded(value)
            }
        }
    }

    static let basename = "legacy-recovery-journal"
    static let maximumBytes = 512

    let phase: Phase
    let ownsSleepDisabled: Bool
    let acTarget: Int?
    let batteryTarget: Int?
    let acDisposition: TimerDisposition
    let batteryDisposition: TimerDisposition

    var hasSupersededTimer: Bool {
        if case .superseded = acDisposition { return true }
        if case .superseded = batteryDisposition { return true }
        return false
    }

    var proofReason: String {
        hasSupersededTimer ? "legacy-migration-superseded" : "legacy-migration"
    }

    var payload: String {
        [
            "schema=1",
            "kind=legacy-no-session",
            "phase=\(phase.rawValue)",
            "owns_sleep_disabled=\(ownsSleepDisabled ? 1 : 0)",
            "ac_target=\(acTarget.map(String.init) ?? "none")",
            "battery_target=\(batteryTarget.map(String.init) ?? "none")",
            "ac_disposition=\(acDisposition.token)",
            "battery_disposition=\(batteryDisposition.token)",
            "",
        ].joined(separator: "\n")
    }

    static func parse(_ raw: String) -> LegacyRecoveryJournal? {
        guard raw.utf8.count <= maximumBytes else { return nil }
        var values: [String: String] = [:]
        for line in raw.split(separator: "\n", omittingEmptySubsequences: true) {
            let pair = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2, !pair[0].isEmpty,
                  values.updateValue(String(pair[1]), forKey: String(pair[0])) == nil
            else { return nil }
        }
        guard values.count == 8,
              values["schema"] == "1",
              values["kind"] == "legacy-no-session",
              let phase = values["phase"].flatMap(Phase.init(rawValue:)),
              let owns = values["owns_sleep_disabled"].flatMap(parseFlag),
              let ac = values["ac_target"].flatMap(parseTarget),
              let battery = values["battery_target"].flatMap(parseTarget),
              let acDisposition = values["ac_disposition"].flatMap(TimerDisposition.parse),
              let batteryDisposition = values["battery_disposition"].flatMap(TimerDisposition.parse)
        else { return nil }

        let journal = LegacyRecoveryJournal(
            phase: phase,
            ownsSleepDisabled: owns,
            acTarget: ac.value,
            batteryTarget: battery.value,
            acDisposition: acDisposition,
            batteryDisposition: batteryDisposition
        )
        guard owns == (ac.value != nil || battery.value != nil),
              validDisposition(acDisposition, target: ac.value, phase: phase),
              validDisposition(batteryDisposition, target: battery.value, phase: phase)
        else { return nil }
        return journal.payload == raw ? journal : nil
    }

    /// Rejects phase/disposition combinations that the recovery state machine
    /// cannot publish. A prepared target is still pending. A durable safe
    /// phase records an exact observed conclusion, and `restored` is possible
    /// only for a positive target that could have replaced legacy zero.
    private static func validDisposition(
        _ disposition: TimerDisposition,
        target: Int?,
        phase: Phase
    ) -> Bool {
        guard let target else { return disposition == .notRequired }
        switch phase {
        case .prepared:
            return disposition == .pending
        case .nativeSafe, .proofPublished:
            switch disposition {
            case .satisfied:
                return true
            case .restored:
                return target > 0
            case let .superseded(value):
                return value > 0 && value <= 1_440 && value != target
            case .notRequired, .pending:
                return false
            }
        }
    }

    private struct ParsedTarget { let value: Int? }

    private static func parseTarget(_ raw: String) -> ParsedTarget? {
        if raw == "none" { return .init(value: nil) }
        guard let value = Int(raw), value >= 0, value <= 1_440, raw == String(value) else { return nil }
        return .init(value: value)
    }

    private static func parseFlag(_ raw: String) -> Bool? {
        raw == "1" ? true : raw == "0" ? false : nil
    }
}

enum RecoveryPublicationOutcome: Equatable {
    case alreadyVerified
    case published
    case notPublished(VerifiedRootStateDirectory.PublicationFailure)
    case publishedButUnverified(VerifiedRootStateDirectory.PublicationFailure)

    var isVerified: Bool {
        switch self {
        case .alreadyVerified, .published: return true
        case .notPublished, .publishedButUnverified: return false
        }
    }
}

enum RecoveryProvisionOutcome: Equatable {
    case ready
    case recoveryRequired(String)
}

enum RecoveryLedgerRecord: Equatable {
    case absent
    case privateAuthority(entries: [UUID], bytes: String)
    case legacyReadable(entries: [UUID], bytes: String)
    case invalid

    var entries: [UUID]? {
        switch self {
        case let .privateAuthority(entries, _), let .legacyReadable(entries, _): return entries
        case .absent, .invalid: return nil
        }
    }
}

enum RecoveryAppliedRecord: Equatable {
    case missing
    case privateAuthority(AppliedState)
    case legacyRestoreOnly(AppliedState)
    /// A crash after the public->quarantine rename is a cleanup continuation,
    /// never active authority. It can only be consumed by exact terminal replay.
    case quarantinedApplied(AppliedState)
    case invalid
}

enum RecoveryEvidenceState: Equatable { case absent, present, uncertain }

struct RecoveryAuthorityFileOperations: @unchecked Sendable {
    let openLeaf: (Int32, String) -> Int32
    let afterOpen: (Int32, String) -> Void

    static let system = RecoveryAuthorityFileOperations(
        openLeaf: { directory, basename in
            Darwin.openat(directory, basename, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        },
        afterOpen: { _, _ in }
    )
}

/// Cache only the pure decoding step for the last valid byte sequence.
/// Never cache a file decision, proof, transaction, or metadata. The caller
/// reopens and classifies the entire bounded file before every lookup.
private final class RecoveryRecordDecoder<Value: Sendable>: @unchecked Sendable {
    private let decode: @Sendable (String) -> Value?
    private let lock = NSLock()
    private var last: (raw: String, value: Value)?

    init(_ decode: @escaping @Sendable (String) -> Value?) { self.decode = decode }

    func parse(_ raw: String) -> Value? {
        lock.lock(); defer { lock.unlock() }
        if let last, Self.identicalBytes(last.raw, raw) { return last.value }
        guard let value = decode(raw) else { return nil }
        last = (raw, value)
        return value
    }

    // String equality permits Unicode equivalence. Compare the exact bytes
    // in contiguous storage, including any embedded NUL.
    private static func identicalBytes(_ previous: String, _ current: String) -> Bool {
        guard previous.utf8.count == current.utf8.count else { return false }
        var previous = previous, current = current
        return previous.withUTF8 { a in
            current.withUTF8 { b in
                guard let src = a.baseAddress, let dest = b.baseAddress else { return a.isEmpty }
                return memcmp(src, dest, a.count) == 0
            }
        }
    }
}

/// Root-only authority stores. All mutations share the one fixed root-state
/// lock and the held support-directory capability. Historical root-owned
/// 0600/0640/0644 entries are accepted only by strict migration/legacy-rollback
/// readers; their bytes can never authorize a reconnect.
final class RecoveryAuthorityStore {
    static let appliedBasename = "applied-state"
    static let terminalBasename = "terminal-generations"
    static let reservationBasename = "recovery-reservations"
    static let proofBasename = "recovery-proof"
    static let containmentReceiptBasename = "contained-process-receipt"
    static let statusProjectionBasename = "status-projection-task"
    static let statusProjectionGenerationBasename = "status-projection-generation"
    static let recoveryBudgetBasename = RecoveryBudgetState.basename
    static let journalBasename = LegacyRecoveryJournal.basename
    static let legacyACBasename = "original-ac-sleep"
    static let legacyBatteryBasename = "original-battery-sleep"
    static let legacyHistoryBasenames = [
        "helper-status",
        legacyACBasename,
        legacyBatteryBasename,
        "lidswitch-helper",
        "LidSwitchHelper",
        "helper-version",
        "Current",
        "Previous",
    ]

    private static let publicationTemporaryMaximumBytes: [String: Int] = [
        appliedBasename: 4_096,
        terminalBasename: TerminalGenerationLedger.maximumBytes,
        reservationBasename: TerminalGenerationLedger.maximumBytes,
        proofBasename: 512,
        containmentReceiptBasename: 4_096,
        statusProjectionBasename: StatusProjectionTask.maximumBytes,
        statusProjectionGenerationBasename: 32,
        recoveryBudgetBasename: RecoveryBudgetState.maximumBytes,
        journalBasename: LegacyRecoveryJournal.maximumBytes,
    ]

    private let directory: VerifiedRootStateDirectory
    private let expectedOwnerUID: uid_t
    private let expectedGroupID: gid_t
    private let lockTimeout: TimeInterval
    private let lockNow: () -> TimeInterval
    private let fileOperations: RecoveryAuthorityFileOperations
    // Stores and directory capabilities are intentionally short-lived. Only
    // these three bounded, byte-keyed value decoders outlive a transaction.
    private static let terminalDecoder = RecoveryRecordDecoder { TerminalGenerationLedger.parse($0) }
    private static let reservationDecoder = RecoveryRecordDecoder { TerminalGenerationLedger.parse($0) }
    private static let appliedDecoder = RecoveryRecordDecoder { AppliedState.parse($0) }

    init?(
        supportDirectory: String,
        expectations: VerifiedRootStateDirectory.Expectations = .production,
        ancestorPolicy: RootStateDirectoryAncestorPolicy = .production,
        lockTimeout: TimeInterval = 1,
        lockNow: @escaping () -> TimeInterval = MonotonicClock.seconds,
        fileOperations: RecoveryAuthorityFileOperations = .system
    ) {
        guard let directory = VerifiedRootStateDirectory(
            directoryPath: supportDirectory,
            expectations: expectations,
            ancestorPolicy: ancestorPolicy
        ) else { return nil }
        self.directory = directory
        expectedOwnerUID = expectations.ownerUID
        expectedGroupID = expectations.groupID
        self.lockTimeout = lockTimeout
        self.lockNow = lockNow
        self.fileOperations = fileOperations
    }

    init(
        directory: VerifiedRootStateDirectory,
        expectedOwnerUID: uid_t = 0,
        expectedGroupID: gid_t = 0,
        lockTimeout: TimeInterval = 1,
        lockNow: @escaping () -> TimeInterval = MonotonicClock.seconds,
        fileOperations: RecoveryAuthorityFileOperations = .system
    ) {
        self.directory = directory
        self.expectedOwnerUID = expectedOwnerUID
        self.expectedGroupID = expectedGroupID
        self.lockTimeout = lockTimeout
        self.lockNow = lockNow
        self.fileOperations = fileOperations
    }

    /// Creates or verifies only the fixed lock inode. This operation does not
    /// bootstrap proof, migrate history, inspect power, or delete anything; it
    /// is therefore safe before the administrator has proved old writers are
    /// stopped.
    func provisionLock() -> RecoveryProvisionOutcome {
        switch directory.provisionLockLeaf(RootStateLock.authorizationBasename) {
        case .provisioned, .alreadyPresent: return .ready
        case .provisionedButUnverified: return .recoveryRequired("lock-provision-unverified")
        case .failure: return .recoveryRequired("lock-provision-failed")
        }
    }

    /// Compatibility helper for deterministic fixtures. Production performs
    /// `provisionLock()` first, proves legacy writers stopped, and only then
    /// invokes `prepareAuthorityAfterWriterQuiescence()`.
    func provision() -> RecoveryProvisionOutcome {
        let lock = provisionLock()
        guard lock == .ready else { return lock }
        return prepareAuthorityAfterWriterQuiescence()
    }

    func prepareAuthorityAfterWriterQuiescence(
        allowInstallPreparationRepair: Bool = false
    ) -> RecoveryProvisionOutcome {
        return RootStateLock.withExclusive(
            directory: directory,
            timeout: lockTimeout,
            now: lockNow
        ) { transaction in
            self.prepareAuthorityLocked(
                transaction,
                allowInstallPreparationRepair: allowInstallPreparationRepair
            )
        } ?? .recoveryRequired("root-state-lock-unavailable")
    }

    func prepareAuthorityLocked(
        _ transaction: VerifiedRootStateDirectory.Transaction,
        allowRecoveryRequiredLegacyRetry: Bool = false,
        allowInstallPreparationRepair: Bool = false
    ) -> RecoveryProvisionOutcome {
        guard reconcileAbandonedPublicationTemporaries(transaction) else {
            return .recoveryRequired("unsafe-authority-root-inventory")
        }
        guard let inventory = classifiedDirectoryInventory() else {
            // Unknown, unsafe, over-bounded, or concurrently changing leaves
            // are evidence. Preserve the directory byte-for-byte and perform
            // no authority publication here.
            return .recoveryRequired("unsafe-authority-root-inventory")
        }
        guard reconcileCompletedStatusProjectionRemoval(transaction) else {
            return .recoveryRequired("status-projection-removal-unverified")
        }
        var terminal = ledger(Self.terminalBasename)
        var reservation = ledger(Self.reservationBasename)
        let initialApplied = appliedRecordSnapshot()
        var applied = initialApplied.record
        let proof = proofRecord()
        let journal = journalRecord()

        // A completed uninstall intentionally keeps the terminal ledger and
        // safe-idle proof as audit evidence. Older helpers retired the entire
        // reservation inode, however, which left the next installation with a
        // one-sided private ledger pair that ordinary preparation correctly
        // treats as ambiguous. Admit only that exact uninstall-produced gap:
        // the root contains no installed runtime or mutable authority, and a
        // canonical terminal safe-idle uninstall receipt reconstructs the
        // retained proof exactly. Restore the proof before the empty ledger so
        // every crash boundary remains retryable without inventing authority.
        if allowInstallPreparationRepair,
           inventory == .fresh,
           reservation == .absent,
           applied == .missing,
           journal == .absent,
           case let .privateAuthority(terminalEntries, _) = terminal,
           let retainedProof = retainedUninstallProof(
               terminalEntries: terminalEntries,
               currentProof: proof
           ) {
            if proof != .valid(retainedProof) {
                guard publishProof(retainedProof, transaction).isVerified else {
                    return .recoveryRequired("uninstall-proof-repair-failed")
                }
            }
            guard publishLedger(
                bytes: "",
                basename: Self.reservationBasename,
                transaction: transaction
            ).isVerified else {
                return .recoveryRequired("uninstall-reservation-repair-failed")
            }
            return .ready
        }

        // Public/legacy-mode applied bytes are never compatible with an
        // already completed pristine, migrated, or terminal conclusion. Check
        // that relationship before publishing even an empty ledger. An exact
        // recovery-required retry is admitted only by the explicit operator
        // recovery path, which passes the narrow retry capability below.
        if initialApplied.storage == .legacyMode {
            guard journal == .absent else {
                return .recoveryRequired("legacy-applied-journal-conflict")
            }
            switch proof {
            case .absent:
                break
            case let .valid(existing) where existing.kind == .recoveryRequired:
                guard allowRecoveryRequiredLegacyRetry else {
                    return .recoveryRequired(existing.reason)
                }
            case .valid:
                return .recoveryRequired("legacy-applied-proof-conflict")
            case .invalid:
                return .recoveryRequired("invalid-recovery-proof")
            }
        }

        // A private ownerless record is a durable sanitized crash boundary,
        // not reconnect authority. Only proof absence, an explicit exact retry,
        // or the matching terminal proof created after restoration may resume.
        if initialApplied.storage == .privateMode,
           case let .legacyRestoreOnly(state) = applied {
            switch proof {
            case .absent:
                break
            case let .valid(existing) where existing.kind == .recoveryRequired:
                guard allowRecoveryRequiredLegacyRetry else {
                    return .recoveryRequired(existing.reason)
                }
            case let .valid(existing) where existing.kind == .terminal:
                guard existing.sessionID == state.sessionID,
                      terminal.entries?.last == state.sessionID
                else { return .recoveryRequired("legacy-applied-proof-conflict") }
            case .valid:
                return .recoveryRequired("legacy-applied-proof-conflict")
            case .invalid:
                return .recoveryRequired("invalid-recovery-proof")
            }
        }

        // Freeze the canonical downgrade before any compatible preparation
        // mutation. This is intentionally computed from the descriptor-checked
        // public state and exact legacy timer evidence, and contains no owner
        // tuple or lease that a later private inode could reclassify.
        let publicRestoreProjection: AppliedState?
        if initialApplied.storage == .legacyMode,
           case let .legacyRestoreOnly(state) = applied {
            guard let sanitized = migratedLegacyState(state),
                  sanitized.owner == nil,
                  sanitized.leaseExpiryMonotonic == nil,
                  !sanitized.isProcessBound
            else { return .recoveryRequired("legacy-authority-sanitization-failed") }
            publicRestoreProjection = sanitized
        } else {
            publicRestoreProjection = nil
        }

        guard journal != .invalid else {
            return provisionFailure("invalid-legacy-recovery-journal", transaction)
        }

        // A verified journal means migration crossed its durable prepare
        // boundary. Re-entry may migrate exact legacy ledger bytes, but it must
        // not rewrite the journal or manufacture a pristine proof.
        if case .valid = journal {
            guard prepareLedgers(
                terminal: terminal,
                reservation: reservation,
                allowBothMissing: true,
                allowInterruptedEmptyPair: true,
                transaction: transaction
            ) else { return provisionFailure("journal-ledger-migration-failed", transaction) }
            guard proof != .invalid else {
                return provisionFailure("invalid-recovery-proof", transaction)
            }
            return .ready
        }

        // Existing current authority is already prepared. Legacy-mode ledgers
        // may be migrated byte-for-byte, but no missing history is guessed. A
        // recovery-required proof may continue only an exact legacy applied
        // record that still owns restoration; current private process authority
        // keeps its exact retry path and ordinary idle recovery-required state
        // is never relabelled.
        var mayResumeLegacyPreparation = false
        if case let .valid(existingProof) = proof {
            let hasLegacyApplied: Bool
            if case .legacyRestoreOnly = applied { hasLegacyApplied = true }
            else { hasLegacyApplied = false }
            // A pristine proof beside only one empty ledger is the durable
            // boundary left when bootstrap published proof before completing
            // its ledger pair. Only the explicit Install/Repair administrator
            // one-shot may resume that preparation; Restore and Uninstall
            // must keep the incomplete authority fail-closed.
            let canResumeEmptyPair = (existingProof.kind == .pristine
                    && allowInstallPreparationRepair)
                || (existingProof.kind == .recoveryRequired
                    && hasLegacyApplied
                    && allowRecoveryRequiredLegacyRetry)
            guard prepareLedgers(
                terminal: terminal,
                reservation: reservation,
                allowBothMissing: canResumeEmptyPair,
                allowInterruptedEmptyPair: canResumeEmptyPair,
                transaction: transaction
            ) else { return provisionFailure("ledger-migration-or-history-ambiguous", transaction) }
            guard applied != .invalid else {
                return provisionFailure("invalid-applied-state", transaction)
            }
            if existingProof.kind == .recoveryRequired {
                switch applied {
                case .legacyRestoreOnly:
                    guard allowRecoveryRequiredLegacyRetry else { return .ready }
                    mayResumeLegacyPreparation = true
                case .missing, .privateAuthority, .quarantinedApplied, .invalid:
                    return .ready
                }
            } else {
                return .ready
            }
            if mayResumeLegacyPreparation {
                terminal = ledger(Self.terminalBasename)
                reservation = ledger(Self.reservationBasename)
                applied = appliedRecord()
            }
        }
        guard proof == .absent || mayResumeLegacyPreparation else {
            return provisionFailure("invalid-recovery-proof", transaction)
        }

        let fresh = terminal == .absent
            && reservation == .absent
            && applied == .missing
            && journal == .absent
            && inventory == .fresh
        if fresh {
            let bootstrap = RecoveryProof(kind: .pristine, sessionID: nil, reason: "bootstrap")
            guard publishProof(bootstrap, transaction).isVerified else {
                // A rename may already have published exact bootstrap bytes.
                // Never overwrite that indeterminate boundary with a second
                // conclusion; re-entry can classify it exactly.
                return .recoveryRequired("bootstrap-proof-unverified")
            }
            guard prepareLedgers(
                terminal: .absent,
                reservation: .absent,
                allowBothMissing: true,
                allowInterruptedEmptyPair: true,
                transaction: transaction
            ) else {
                // The verified pristine proof is the resume marker if only one
                // empty ledger crossed its rename boundary before a crash.
                return .recoveryRequired("bootstrap-ledger-unverified")
            }
            return .ready
        }

        if inventory == .fresh, applied == .missing,
           terminal != .absent, reservation != .absent {
            guard prepareLedgers(
                terminal: terminal,
                reservation: reservation,
                allowBothMissing: false,
                allowInterruptedEmptyPair: false,
                transaction: transaction
            ) else { return provisionFailure("legacy-ledger-migration-failed", transaction) }
            let terminalEntries = privateLedger(Self.terminalBasename) ?? []
            let reservationEntries = privateLedger(Self.reservationBasename) ?? []
            guard reservationEntries.isEmpty else {
                return provisionFailure("legacy-reservation-unresolved", transaction)
            }
            if let latest = terminalEntries.last {
                guard publishProof(
                    .init(kind: .terminal, sessionID: latest, reason: "legacy-migration"),
                    transaction
                ).isVerified else {
                    return provisionFailure("legacy-proof-migration-failed", transaction)
                }
            } else {
                let legacy = LegacyRecoveryJournal(
                    phase: .prepared,
                    ownsSleepDisabled: false,
                    acTarget: nil,
                    batteryTarget: nil,
                    acDisposition: .notRequired,
                    batteryDisposition: .notRequired
                )
                guard publishJournal(legacy, transaction).isVerified else {
                    return .recoveryRequired("legacy-journal-publication-failed")
                }
            }
            return .ready
        }

        // Any proof-absent or explicitly retried legacy applied record is
        // restore-only. Publish only an owner/lease-free canonical projection;
        // never copy public schema-2 process identity into private authority.
        // Both missing ledgers are legitimate historical state; a one-sided
        // gap is conflicting evidence and is preserved.
        switch applied {
        case let .legacyRestoreOnly(legacyState), let .privateAuthority(legacyState):
            guard let migrated = publicRestoreProjection ?? migratedLegacyState(legacyState),
                  migrated.owner == nil,
                  migrated.leaseExpiryMonotonic == nil,
                  !migrated.isProcessBound,
                  prepareLedgers(
                terminal: terminal,
                reservation: reservation,
                allowBothMissing: true,
                allowInterruptedEmptyPair: true,
                transaction: transaction
            ), migrateLegacyPowerEvidence(transaction),
               publishApplied(migrated, transaction).isVerified,
               appliedRecord() == .legacyRestoreOnly(migrated)
            else {
                // The applied record itself is the exact resume marker. Do not
                // publish a competing proof that would hide a one-ledger or
                // timer-migration crash boundary on the next invocation.
                return .recoveryRequired("legacy-authority-migration-failed")
            }
            return .ready
        case .quarantinedApplied:
            // Only RecoveryCoordinator's terminal replay may consume a
            // quarantined applied leaf; preparation must never relabel it.
            return .recoveryRequired("quarantined-applied-replay-required")
        case .invalid:
            return provisionFailure("invalid-applied-state", transaction)
        case .missing:
            break
        }

        // A shipped v0.1 installation can have no applied record and no UUID.
        // Strict root-owned timer/history evidence authorizes a sessionless
        // journal, never a synthetic terminal generation or pristine proof.
        let ac = legacyInteger(Self.legacyACBasename)
        let battery = legacyInteger(Self.legacyBatteryBasename)
        guard ac != .invalid, battery != .invalid else {
            return .recoveryRequired("invalid-legacy-power-evidence")
        }
        let recognizedHistory = inventory == .recognizedHistory
        if recognizedHistory {
            guard historicalArtifactsAreStrict else {
                return .recoveryRequired("unsafe-legacy-history")
            }

            // v0.2.9/helper-v4 shipped terminal-generations but had no
            // recovery-reservations concept.  Admit only that exact strict
            // legacy shape, with no timer authority and with status lineage
            // bound to the newest terminal UUID (or exact empty idle state).
            // Publishing the new empty reservation first is the durable resume
            // marker: a crash leaves both ledgers present, and the ordinary
            // descriptor-held migration below can safely continue without
            // guessing or discarding any terminal history.
            if case let .legacyReadable(entries, _) = terminal,
               reservation == .absent,
               ac == .absent,
               battery == .absent,
               historicalStatusAllowsShippedV4LedgerPair(entries) {
                guard publishLedger(
                    bytes: "",
                    basename: Self.reservationBasename,
                    transaction: transaction
                ).isVerified else {
                    return .recoveryRequired("legacy-v4-reservation-publication-failed")
                }
                reservation = ledger(Self.reservationBasename)
            }
            guard terminal == .absent || reservation != .absent,
                  reservation == .absent || terminal != .absent
            else { return .recoveryRequired("legacy-history-ledger-conflict") }

            // When both ledgers are absent, publish the no-session journal as
            // the durable resume marker before creating either empty ledger.
            // That makes a crash after only one ledger rename distinguishable
            // from a pre-existing one-sided historical gap.
            if terminal == .absent, reservation == .absent {
                guard historicalStatusAllowsSessionlessMigration else {
                    return .recoveryRequired("legacy-status-lineage-conflict")
                }
                guard migrateLegacyPowerEvidence(transaction) else {
                    return .recoveryRequired("legacy-power-evidence-migration-failed")
                }
                let prepared = LegacyRecoveryJournal(
                    phase: .prepared,
                    ownsSleepDisabled: ac.value != nil || battery.value != nil,
                    acTarget: ac.value,
                    batteryTarget: battery.value,
                    acDisposition: ac.value == nil ? .notRequired : .pending,
                    batteryDisposition: battery.value == nil ? .notRequired : .pending
                )
                guard publishJournal(prepared, transaction).isVerified else {
                    return .recoveryRequired("legacy-journal-publication-failed")
                }
                guard prepareLedgers(
                    terminal: .absent,
                    reservation: .absent,
                    allowBothMissing: true,
                    allowInterruptedEmptyPair: true,
                    transaction: transaction
                ) else { return .recoveryRequired("legacy-ledger-publication-failed") }
                return .ready
            }

            guard prepareLedgers(
                terminal: terminal,
                reservation: reservation,
                allowBothMissing: false,
                allowInterruptedEmptyPair: false,
                transaction: transaction
            ), let terminalEntries = privateLedger(Self.terminalBasename),
               let reservationEntries = privateLedger(Self.reservationBasename),
               reservationEntries.isEmpty
            else { return .recoveryRequired("legacy-history-ledger-conflict") }

            let acTarget = ac.value
            let batteryTarget = battery.value
            if !terminalEntries.isEmpty {
                guard acTarget == nil, batteryTarget == nil,
                      let latest = terminalEntries.last,
                      historicalStatusAllowsTerminalMigration(latest),
                      publishProof(
                        .init(kind: .terminal, sessionID: latest, reason: "legacy-migration"),
                        transaction
                      ).isVerified
                else { return .recoveryRequired("legacy-sessionless-history-conflict") }
                return .ready
            }

            guard historicalStatusAllowsSessionlessMigration else {
                return .recoveryRequired("legacy-status-lineage-conflict")
            }

            guard migrateLegacyPowerEvidence(transaction) else {
                return .recoveryRequired("legacy-power-evidence-migration-failed")
            }
            let journal = LegacyRecoveryJournal(
                phase: .prepared,
                ownsSleepDisabled: acTarget != nil || batteryTarget != nil,
                acTarget: acTarget,
                batteryTarget: batteryTarget,
                acDisposition: acTarget == nil ? .notRequired : .pending,
                batteryDisposition: batteryTarget == nil ? .notRequired : .pending
            )
            guard publishJournal(journal, transaction).isVerified else {
                return .recoveryRequired("legacy-journal-publication-failed")
            }
            return .ready
        }

        return provisionFailure("ledger-migration-or-history-ambiguous", transaction)
    }

    /// Read-only classification used by normal daemon startup. It deliberately
    /// exposes no inventory details: callers may only distinguish a fully
    /// recognized authority root from an unsafe or ambiguous one.
    var authorityRootInventoryIsSafe: Bool {
        classifiedDirectoryInventory() != nil
    }

    private func prepareLedgers(
        terminal: RecoveryLedgerRecord,
        reservation: RecoveryLedgerRecord,
        allowBothMissing: Bool,
        allowInterruptedEmptyPair: Bool,
        transaction: VerifiedRootStateDirectory.Transaction
    ) -> Bool {
        if terminal == .absent || reservation == .absent {
            if terminal == .absent, reservation == .absent {
                guard allowBothMissing else { return false }
                return publishLedger(bytes: "", basename: Self.terminalBasename, transaction: transaction).isVerified
                    && publishLedger(bytes: "", basename: Self.reservationBasename, transaction: transaction).isVerified
            }
            guard allowInterruptedEmptyPair else { return false }
            if terminal == .absent,
               case let .privateAuthority(entries, bytes) = reservation,
               entries.isEmpty, bytes.isEmpty {
                return publishLedger(bytes: "", basename: Self.terminalBasename, transaction: transaction).isVerified
            }
            if reservation == .absent,
               case let .privateAuthority(entries, bytes) = terminal,
               entries.isEmpty, bytes.isEmpty {
                return publishLedger(bytes: "", basename: Self.reservationBasename, transaction: transaction).isVerified
            }
            return false
        }
        return migrateLedgerIfNeeded(terminal, basename: Self.terminalBasename, transaction: transaction)
            && migrateLedgerIfNeeded(reservation, basename: Self.reservationBasename, transaction: transaction)
    }

    private func migrateLegacyPowerEvidence(
        _ transaction: VerifiedRootStateDirectory.Transaction
    ) -> Bool {
        for basename in [Self.legacyACBasename, Self.legacyBatteryBasename] {
            switch legacyInteger(basename) {
            case .absent:
                continue
            case let .value(value):
                let canonical = "\(value)\n"
                guard publish(canonical, basename, transaction, parser: {
                    Self.parseLegacyTimer($0) == value
                }).isVerified else { return false }
            case .invalid:
                return false
            }
        }
        return true
    }

    private enum LegacyIntegerRecord: Equatable {
        case absent, value(Int), invalid
        var value: Int? { if case let .value(value) = self { return value }; return nil }
    }

    private func migratedLegacyState(_ state: AppliedState) -> AppliedState? {
        let ac = legacyInteger(Self.legacyACBasename)
        let battery = legacyInteger(Self.legacyBatteryBasename)
        guard ac != .invalid, battery != .invalid else { return nil }

        var changedAC = state.changedACSleep
        var originalAC = state.originalACSleep
        if case let .value(value) = ac {
            if changedAC, originalAC != value { return nil }
            changedAC = value != 0
            originalAC = value == 0 ? nil : value
        }
        var changedBattery = state.changedBatterySleep
        var originalBattery = state.originalBatterySleep
        if case let .value(value) = battery {
            if changedBattery, originalBattery != value { return nil }
            changedBattery = value != 0
            originalBattery = value == 0 ? nil : value
        }
        // Sanitization removes process identity, so schema-bearing shapes can
        // never survive. It must still retain the explicit battery dimension:
        // a six/fourteen-key no-op record is distinct canonical evidence from
        // its four-key projection.
        // Timer evidence can add an owned battery baseline to an older
        // four-key record.  The serialized projection must then carry the
        // battery fields as well; retaining the old four-key shape would drop
        // the migrated baseline on parse and make the just-published private
        // authority fail its own exact round trip.
        let retainedBatteryDimension = state.payloadShape == .legacySix
            || state.payloadShape == .schemaFourteen
        let sanitizedShape: AppliedState.PayloadShape = (retainedBatteryDimension || changedBattery || originalBattery != nil)
            ? .legacySix
            : .legacyFour
        return AppliedState(
            sessionID: state.sessionID,
            changedSleepDisabled: state.changedSleepDisabled || ac != .absent || battery != .absent,
            changedACSleep: changedAC,
            originalACSleep: originalAC,
            changedBatterySleep: changedBattery,
            originalBatterySleep: originalBattery,
            payloadShape: sanitizedShape
        )
    }

    private func legacyInteger(_ basename: String) -> LegacyIntegerRecord {
        switch recoverableLeafName(basename) {
        case .absent: return .absent
        case .invalid: return .invalid
        case let .bound(name):
            let raw: String
            switch classifiedText(name, maximumBytes: 128) {
            case let .privateMode(value), let .legacyMode(value): raw = value
            case .invalid: return .invalid
            }
            guard let value = Self.parseLegacyTimer(raw) else { return .invalid }
            return .value(value)
        }
    }

    private static func parseLegacyTimer(_ raw: String) -> Int? {
        let canonical = raw.hasSuffix("\n") ? String(raw.dropLast()) : raw
        guard !canonical.isEmpty,
              canonical.utf8.count <= 4,
              canonical.allSatisfy({ $0.isASCII && $0.isNumber }),
              let value = Int(canonical), value >= 0, value <= 1_440,
              canonical == String(value),
              raw == canonical || raw == canonical + "\n"
        else { return nil }
        return value
    }

    private struct HistoricalHelperStatus: Equatable {
        let state: String
        let sessionID: UUID?
    }

    private enum HistoricalHelperStatusRecord: Equatable {
        case absent
        case valid(HistoricalHelperStatus)
        case invalid
    }

    private var historicalStatusRecord: HistoricalHelperStatusRecord {
        switch directory.entryState("helper-status") {
        case .absent:
            return evidenceState(for: "helper-status") == .absent ? .absent : .invalid
        case .unknown:
            return .invalid
        case .present:
            let raw: String
            switch classifiedText("helper-status", maximumBytes: 4_096) {
            case let .privateMode(value), let .legacyMode(value): raw = value
            case .invalid: return .invalid
            }
            guard let parsed = Self.parseHistoricalHelperStatus(raw) else { return .invalid }
            return .valid(parsed)
        }
    }

    private var historicalStatusAllowsSessionlessMigration: Bool {
        switch historicalStatusRecord {
        case .absent:
            return true
        case let .valid(status):
            return status.state == "inactive" && status.sessionID == nil
        case .invalid:
            return false
        }
    }

    private func historicalStatusAllowsTerminalMigration(_ terminal: UUID) -> Bool {
        switch historicalStatusRecord {
        case .absent:
            return true
        case let .valid(status):
            // v0.2.9/helper-v4 recorded a successfully restored terminal
            // generation as `inactive`; helper-v5 records the same durable
            // conclusion as `terminal`.  The exact newest tombstone UUID is
            // the authority in either spelling, so no broader inactive state
            // can be promoted during migration.
            let acceptedState = status.state == "terminal"
                || (historicalHelperVersion == 4 && status.state == "inactive")
            return acceptedState && status.sessionID == terminal
        case .invalid:
            return false
        }
    }

    private func historicalStatusAllowsShippedV4LedgerPair(_ entries: [UUID]) -> Bool {
        guard historicalHelperVersion == 4 else { return false }
        switch historicalStatusRecord {
        case .absent:
            return false
        case let .valid(status):
            if let latest = entries.last {
                return status.state == "inactive" && status.sessionID == latest
            }
            return status.state == "inactive" && status.sessionID == nil
        case .invalid:
            return false
        }
    }

    private static func parseHistoricalHelperStatus(_ raw: String) -> HistoricalHelperStatus? {
        guard raw.utf8.count <= 4_096,
              raw.hasSuffix("\n"), !raw.hasSuffix("\n\n")
        else { return nil }
        let body = raw.dropLast()
        let lines = body.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard lines.count >= 4, lines.count <= 12 else { return nil }

        var values: [String: String] = [:]
        var orderedKeys: [String] = []
        for line in lines {
            let pair = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2, !pair[0].isEmpty else { return nil }
            let key = String(pair[0])
            let value = String(pair[1])
            guard values.updateValue(value, forKey: key) == nil else { return nil }
            orderedKeys.append(key)
        }
        guard Array(orderedKeys.prefix(4)) == ["state", "reason", "session", "updated"],
              let state = values["state"],
              state.range(of: "^[a-z0-9-]{1,32}$", options: .regularExpression) != nil,
              let reason = values["reason"],
              reason.range(of: "^[a-z0-9-]{1,96}$", options: .regularExpression) != nil,
              let sessionRaw = values["session"],
              let updatedRaw = values["updated"],
              let updated = UInt64(updatedRaw), updatedRaw == String(updated)
        else { return nil }

        let sessionID: UUID?
        if sessionRaw == "none" {
            sessionID = nil
        } else {
            guard let session = UUID(uuidString: sessionRaw),
                  session.uuidString.lowercased() == sessionRaw
            else { return nil }
            sessionID = session
        }

        let evidenceKeys = Array(orderedKeys.dropFirst(4))
        guard evidenceKeys == evidenceKeys.sorted(),
              Set(evidenceKeys).count == evidenceKeys.count
        else { return nil }
        for key in evidenceKeys {
            guard key.range(of: "^[a-z_]{1,48}$", options: .regularExpression) != nil,
                  !["state", "reason", "session", "updated"].contains(key),
                  let value = values[key], value.utf8.count <= 96,
                  value.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value <= 0x7e })
            else { return nil }
        }
        if let boot = values["boot_id"] {
            guard boot == "unknown" || BootIdentity.normalizeBootSessionUUID(boot) == boot else { return nil }
        }
        if let monotonicRaw = values["updated_monotonic"] {
            guard let monotonic = TimeInterval(monotonicRaw), monotonic.isFinite, monotonic >= 0 else { return nil }
        }
        return HistoricalHelperStatus(state: state, sessionID: sessionID)
    }

    private static func parseHistoricalHelperVersion(_ raw: String) -> Int? {
        let canonical = raw.hasSuffix("\n") ? String(raw.dropLast()) : raw
        guard !canonical.isEmpty, canonical.utf8.count <= 7,
              canonical.allSatisfy({ $0.isASCII && $0.isNumber }),
              let version = Int(canonical), version > 0, version <= 1_000_000,
              canonical == String(version),
              raw == canonical || raw == canonical + "\n"
        else { return nil }
        return version
    }

    private var historicalHelperVersion: Int? {
        guard directory.entryState("helper-version") == .present else { return nil }
        let raw: String
        switch classifiedText("helper-version", maximumBytes: 128) {
        case let .privateMode(value), let .legacyMode(value): raw = value
        case .invalid: return nil
        }
        return Self.parseHistoricalHelperVersion(raw)
    }

    private var historicalArtifactsAreStrict: Bool {
        for basename in Self.legacyHistoryBasenames {
            switch directory.entryState(basename) {
            case .absent:
                if basename == Self.legacyACBasename || basename == Self.legacyBatteryBasename {
                    guard legacyInteger(basename) != .invalid else { return false }
                } else {
                    guard evidenceState(for: basename) == .absent else { return false }
                }
            case .unknown:
                return false
            case .present:
                switch basename {
                case Self.legacyACBasename, Self.legacyBatteryBasename:
                    guard legacyInteger(basename) != .invalid else { return false }
                case "helper-status":
                    guard historicalStatusRecord != .invalid else { return false }
                case "helper-version":
                    guard historicalHelperVersion != nil else { return false }
                case "lidswitch-helper", "LidSwitchHelper":
                    guard historicalRegularIsValid(basename, expectedMode: 0o755, maximumBytes: 16 * 1_024 * 1_024) else {
                        return false
                    }
                case "Current", "Previous":
                    guard historicalDirectoryIsValid(basename) else { return false }
                default:
                    return false
                }
            }
        }
        return true
    }

    private enum DirectoryInventory: Equatable { case fresh, recognizedHistory }

    private enum PublicationTemporaryClassification {
        case unrelated
        case canonical(basename: String, maximumBytes: Int)
        case malformed
    }

    private func publicationTemporaryClassification(_ name: String) -> PublicationTemporaryClassification {
        for (basename, maximumBytes) in Self.publicationTemporaryMaximumBytes.sorted(by: { $0.key < $1.key }) {
            let prefix = ".\(basename).new."
            guard name.hasPrefix(prefix) else { continue }
            let raw = String(name.dropFirst(prefix.count))
            guard let identifier = UUID(uuidString: raw),
                  identifier.uuidString.lowercased() == raw,
                  name == prefix + raw
            else { return .malformed }
            return .canonical(basename: basename, maximumBytes: maximumBytes)
        }
        return .unrelated
    }

    /// A hard process death can bypass `publishLocked`'s defer after its
    /// exclusive temp is created. Reconcile only exact known-authority temps,
    /// only under the fixed root lock, and only after proving the rest of the
    /// root is independently classifiable. Unknown evidence remains immutable.
    func reconcileAbandonedPublicationTemporaries(
        _ transaction: VerifiedRootStateDirectory.Transaction,
        limitedTo allowedBasenames: Set<String>? = nil
    ) -> Bool {
        guard let names = directory.boundedEntryNames() else { return false }
        var candidates: [(name: String, basename: String, maximumBytes: Int)] = []
        for name in names {
            switch publicationTemporaryClassification(name) {
            case .unrelated:
                continue
            case .malformed:
                return false
            case let .canonical(basename, maximumBytes):
                if let allowedBasenames, !allowedBasenames.contains(basename) { return false }
                candidates.append((name, basename, maximumBytes))
            }
        }
        guard !candidates.isEmpty else { return true }
        let ignored = Set(candidates.map(\.name))
        guard classifiedDirectoryInventory(ignoringAbandonedPublicationTemporaries: ignored) != nil else {
            return false
        }
        guard candidates.allSatisfy({ candidate in
            transaction.abandonedPublicationTemporaryIsSafe(
                candidate.name,
                for: candidate.basename,
                maximumBytes: candidate.maximumBytes
            )
        }) else { return false }
        for candidate in candidates {
            switch transaction.removeAbandonedPublicationTemporary(
                candidate.name,
                for: candidate.basename,
                maximumBytes: candidate.maximumBytes
            ) {
            case .removed, .alreadyAbsent:
                continue
            case .removalUnverified, .unsafeEntry, .recoveryRequired,
                 .transactionInactive, .reentrant:
                return false
            }
        }
        return true
    }

    /// Preserve the committed diagnostic sequence and retire only unpublished
    /// status writes. The whole inventory and every candidate must be safe
    /// before the first unlink under the fixed root lock.
    func reconcileAbandonedStatusProjectionPublications(
        _ transaction: VerifiedRootStateDirectory.Transaction
    ) -> Bool {
        guard let watermark = statusProjectionWatermark() else { return false }
        switch statusProjectionTaskRecord() {
        case .absent: break
        case let .valid(task) where task.generation <= watermark: break
        case .valid, .invalid: return false
        }
        return reconcileAbandonedPublicationTemporaries(
            transaction, limitedTo: [Self.statusProjectionBasename, Self.statusProjectionGenerationBasename]
        )
    }

    private func classifiedDirectoryInventory(
        ignoringAbandonedPublicationTemporaries ignored: Set<String> = [],
        allowingPendingContainmentQuarantine: Bool = false
    ) -> DirectoryInventory? {
        guard let names = directory.boundedEntryNames() else { return nil }
        let authorityNames: Set<String> = [
            RootStateLock.authorizationBasename,
            Self.appliedBasename,
            Self.terminalBasename,
            Self.reservationBasename,
            Self.proofBasename,
            Self.containmentReceiptBasename,
            Self.statusProjectionBasename,
            Self.statusProjectionGenerationBasename,
            // Exact, descriptor-bound public projection artifacts. Their
            // lifecycle is recovered by HelperStatusStore; no prefix or
            // caller-selected temporary name is accepted here.
            "helper-status.projection.lock",
            "helper-status.projection-temp",
            Self.recoveryBudgetBasename,
            Self.journalBasename,
        ]
        let pendingQuarantine = allowingPendingContainmentQuarantine
            ? VerifiedRootStateDirectory.quarantineBasename(for: Self.containmentReceiptBasename) : nil
        var recognizedHistory = false
        for name in names {
            if name == pendingQuarantine { continue }
            if ignored.contains(name) {
                guard case .canonical = publicationTemporaryClassification(name) else { return nil }
                continue
            }
            if authorityNames.contains(name) {
                // The public projection capability has exactly two durable
                // transaction artifacts.  They are not a broad prefix: each
                // is descriptor-opened/no-follow and metadata-bound here;
                // HelperStatusStore then either completes the canonical temp
                // recovery under its lock or returns typed unsafe evidence.
                if name == "helper-status.projection.lock",
                   !strictProjectionArtifactIsValid(name, expectedMode: 0o600, maximumBytes: 0) { return nil }
                if name == "helper-status.projection-temp",
                   !projectionTemporaryMetadataIsSafe() { return nil }
                continue
            }
            if name == VerifiedRootStateDirectory.quarantineBasename(for: Self.statusProjectionBasename) {
                // An interrupted acknowledgement is diagnostic residue, not
                // new recovery authority. Admit only the exact published task.
                guard completedStatusProjectionQuarantine() != nil else { return nil }
                continue
            }
            let recoverableQuarantines = [
                Self.appliedBasename,
                Self.legacyACBasename,
                Self.legacyBatteryBasename,
                Self.journalBasename,
                Self.recoveryBudgetBasename,
            ].compactMap { VerifiedRootStateDirectory.quarantineBasename(for: $0) }
            if recoverableQuarantines.contains(name) {
                if name != VerifiedRootStateDirectory.quarantineBasename(for: Self.journalBasename) {
                    recognizedHistory = true
                }
                continue
            }
            if Self.legacyHistoryBasenames.contains(name) {
                recognizedHistory = true
                continue
            }
            if let transaction = canonicalTransactionID(
                name,
                prefix: ".administrator-",
                suffix: ""
            ) {
                _ = transaction
                // The candidate stage is mutable installer work, not authority
                // and not historical evidence. Its mere presence makes a fresh
                // or migration classification impossible; staging belongs
                // outside this root before authority preparation begins.
                return nil
            }
            if canonicalTransactionID(
                name,
                prefix: "administrator-transaction-",
                suffix: ".receipt"
            ) != nil {
                guard case let .legacyMode(raw) = classifiedText(name, maximumBytes: 1_024),
                      AdministratorTransactionReceipt.parse(raw) != nil
                else { return nil }
                continue
            }
            // Quarantines, abandoned publication temps, user state, and every
            // other unrecognized leaf block both pristine bootstrap and legacy
            // migration. They are never silently ignored.
            return nil
        }
        guard !recognizedHistory || historicalArtifactsAreStrict else { return nil }
        return recognizedHistory ? .recognizedHistory : .fresh
    }

    private func canonicalTransactionID(
        _ name: String,
        prefix: String,
        suffix: String
    ) -> UUID? {
        guard name.hasPrefix(prefix), name.hasSuffix(suffix),
              name.utf8.count > prefix.utf8.count + suffix.utf8.count
        else { return nil }
        let end = suffix.isEmpty ? name.endIndex : name.index(name.endIndex, offsetBy: -suffix.count)
        let raw = String(name[name.index(name.startIndex, offsetBy: prefix.count)..<end])
        guard let value = UUID(uuidString: raw), value.uuidString.lowercased() == raw else { return nil }
        return value
    }

    /// Recognizes only the authority shape emitted by a completed uninstall
    /// from a prior helper: no runtime/history leaves, no mutable recovery
    /// state, a private terminal ledger, and a canonical safe-idle uninstall
    /// receipt whose lineage exactly matches the retained proof. The single
    /// historical recovery-required reason is admitted so an install that
    /// already encountered the old one-sided gap can heal on retry.
    private func retainedUninstallProof(
        terminalEntries: [UUID],
        currentProof: ProofRecord
    ) -> RecoveryProof? {
        guard containmentReceiptRecord() == .absent,
              recoveryBudgetRecord() == .absent,
              statusProjectionTaskRecord() == .absent,
              directory.entryState(Self.statusProjectionGenerationBasename) == .absent,
              directory.entryState("helper-status.projection.lock") == .absent,
              directory.entryState("helper-status.projection-temp") == .absent,
              Self.legacyHistoryBasenames.allSatisfy({ directory.entryState($0) == .absent }),
              let names = directory.boundedEntryNames()
        else { return nil }

        var candidate: RecoveryProof?
        for name in names.sorted() {
            guard let transaction = canonicalTransactionID(
                name,
                prefix: "administrator-transaction-",
                suffix: ".receipt"
            ), case let .legacyMode(raw) = classifiedText(
                name,
                maximumBytes: AdministratorTransactionReceipt.maximumBytes
            ), let receipt = AdministratorTransactionReceipt.parse(raw),
               receipt.transactionID == transaction,
               receipt.operation == .uninstall,
               receipt.state == .terminal,
               receipt.outcome == .safeIdle
            else { continue }

            let receiptProof: RecoveryProof
            if let sessionID = receipt.sessionID {
                guard terminalEntries.last == sessionID else { continue }
                receiptProof = RecoveryProof(
                    kind: .terminal,
                    sessionID: sessionID,
                    reason: receipt.reason
                )
            } else if receipt.reason == "pristine", terminalEntries.isEmpty {
                receiptProof = RecoveryProof(kind: .pristine, sessionID: nil, reason: "bootstrap")
            } else if receipt.reason.hasPrefix("legacy-"), terminalEntries.isEmpty {
                receiptProof = RecoveryProof(kind: .migrated, sessionID: nil, reason: receipt.reason)
            } else {
                continue
            }

            if let candidate, candidate != receiptProof { return nil }
            candidate = receiptProof
        }

        guard let candidate else { return nil }
        switch currentProof {
        case let .valid(existing) where existing == candidate:
            return candidate
        case let .valid(proof)
            where proof.kind == .recoveryRequired
                && proof.reason == "ledger-migration-or-history-ambiguous":
            return candidate
        case .absent, .invalid, .valid:
            return nil
        }
    }

    private func historicalRegularIsValid(
        _ basename: String,
        expectedMode: mode_t,
        maximumBytes: off_t
    ) -> Bool {
        guard let parent = directory.directoryDescriptor else { return false }
        let fd = Darwin.openat(parent, basename, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        var before = stat()
        guard fstat(fd, &before) == 0,
              Self.historicalRegularMetadataIsAccepted(
                before,
                expectedOwnerUID: expectedOwnerUID,
                expectedGroupID: expectedGroupID,
                expectedMode: expectedMode,
                maximumBytes: maximumBytes
              ),
              readExactly(fd, count: Int(before.st_size)) != nil
        else { return false }
        var after = stat()
        var bound = stat()
        return fstat(fd, &after) == 0
            && sameMetadata(before, after)
            && fstatat(parent, basename, &bound, AT_SYMLINK_NOFOLLOW) == 0
            && sameMetadata(before, bound)
    }

    static func historicalRegularMetadataIsAccepted(
        _ status: stat,
        expectedOwnerUID: uid_t,
        expectedGroupID: gid_t,
        expectedMode: mode_t,
        maximumBytes: off_t
    ) -> Bool {
        (status.st_mode & S_IFMT) == S_IFREG
            && status.st_uid == expectedOwnerUID
            && historicalGroupIsAccepted(
                ownerUID: expectedOwnerUID,
                expectedGroupID: expectedGroupID,
                actualGroupID: status.st_gid
            )
            && status.st_nlink == 1
            && status.st_mode & 0o7777 == expectedMode
            && status.st_size >= 0
            && status.st_size <= maximumBytes
    }

    private func strictProjectionArtifactIsValid(
        _ basename: String,
        expectedMode: mode_t,
        maximumBytes: off_t,
        expectedPayload: String? = nil
    ) -> Bool {
        guard let parent = directory.directoryDescriptor else { return false }
        let fd = Darwin.openat(parent, basename, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        var before = stat()
        guard fstat(fd, &before) == 0,
              (before.st_mode & S_IFMT) == S_IFREG,
              before.st_uid == expectedOwnerUID, before.st_gid == expectedGroupID,
              before.st_nlink == 1, before.st_mode & 0o7777 == expectedMode,
              before.st_size >= 0, before.st_size <= maximumBytes,
              let bytes = readExactly(fd, count: Int(before.st_size)),
              expectedPayload.map({ bytes == Data($0.utf8) }) ?? true
        else { return false }
        var after = stat(); var bound = stat()
        return fstat(fd, &after) == 0 && sameMetadata(before, after)
            && fstatat(parent, basename, &bound, AT_SYMLINK_NOFOLLOW) == 0
            && sameMetadata(before, bound)
    }

    /// The diagnostic writer commits this one name's creation/rename/removal
    /// under RootStateLock, but writes and flushes its payload outside the lock.
    /// Inventory must validate its fixed safety metadata without requiring a
    /// stable payload or timestamps. These bytes never authorize recovery.
    private func projectionTemporaryMetadataIsSafe() -> Bool {
        guard let parent = directory.directoryDescriptor else { return false }
        let name = "helper-status.projection-temp"
        let fd = Darwin.openat(parent, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        func isSafe(_ value: stat) -> Bool {
            HelperStatusStore.validTemporaryMetadata(value, owner: expectedOwnerUID, group: expectedGroupID)
        }
        var before = stat(); var after = stat(); var bound = stat()
        guard fstat(fd, &before) == 0, isSafe(before),
              fstat(fd, &after) == 0, isSafe(after),
              fstatat(parent, name, &bound, AT_SYMLINK_NOFOLLOW) == 0, isSafe(bound)
        else { return false }
        return before.st_dev == after.st_dev && before.st_ino == after.st_ino
            && after.st_dev == bound.st_dev && after.st_ino == bound.st_ino
    }

    private func historicalDirectoryIsValid(_ basename: String) -> Bool {
        exactDirectoryIsValid(basename, expectedMode: 0o755, allowHistoricalGroup: true)
    }

    private func exactDirectoryIsValid(
        _ basename: String,
        expectedMode: mode_t,
        allowHistoricalGroup: Bool = false
    ) -> Bool {
        guard let parent = directory.directoryDescriptor else { return false }
        let fd = Darwin.openat(parent, basename, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        var before = stat()
        guard fstat(fd, &before) == 0,
              (before.st_mode & S_IFMT) == S_IFDIR,
              before.st_uid == expectedOwnerUID,
              (allowHistoricalGroup ? historicalGroupIsAccepted(before.st_gid) : before.st_gid == expectedGroupID),
              before.st_nlink >= 2,
              before.st_mode & 0o7777 == expectedMode
        else { return false }
        var bound = stat()
        return fstatat(parent, basename, &bound, AT_SYMLINK_NOFOLLOW) == 0
            && sameMetadata(before, bound)
    }

    private func historicalGroupIsAccepted(_ gid: gid_t) -> Bool {
        Self.historicalGroupIsAccepted(
            ownerUID: expectedOwnerUID,
            expectedGroupID: expectedGroupID,
            actualGroupID: gid
        )
    }

    static func historicalGroupIsAccepted(
        ownerUID: uid_t,
        expectedGroupID: gid_t,
        actualGroupID: gid_t
    ) -> Bool {
        actualGroupID == expectedGroupID || (ownerUID == 0 && actualGroupID == 80)
    }

    private func provisionFailure(
        _ reason: String,
        _ transaction: VerifiedRootStateDirectory.Transaction
    ) -> RecoveryProvisionOutcome {
        // Malformed proof bytes are evidence. Never destroy them in order to
        // publish a cleaner-looking failure conclusion. Preserve the first
        // durable recovery-required reason as well, avoiding retry churn that
        // could obscure the original boundary.
        switch proofRecord() {
        case .invalid:
            break
        case let .valid(proof) where proof.kind == .recoveryRequired:
            break
        case .absent, .valid:
            _ = markRecoveryRequired(reason, transaction)
        }
        return .recoveryRequired(reason)
    }

    private func migrateLedgerIfNeeded(
        _ record: RecoveryLedgerRecord,
        basename: String,
        transaction: VerifiedRootStateDirectory.Transaction
    ) -> Bool {
        switch record {
        case .privateAuthority: return true
        case let .legacyReadable(_, bytes):
            // The legacy descriptor was held, metadata-stable, exact-EOF read,
            // and parsed before this atomic replacement. No invalid bytes are
            // ever overwritten.
            return publishLedger(bytes: bytes, basename: basename, transaction: transaction).isVerified
        case .absent, .invalid: return false
        }
    }

    func withTransaction<T>(_ body: (VerifiedRootStateDirectory.Transaction) -> T) -> T? {
        RootStateLock.withExclusive(
            directory: directory,
            timeout: lockTimeout,
            now: lockNow,
            body: body
        )
    }

    func ledger(_ basename: String) -> RecoveryLedgerRecord {
        guard basename == Self.terminalBasename || basename == Self.reservationBasename else { return .invalid }
        switch directory.entryState(basename) {
        case .absent: return evidenceState(for: basename) == .absent ? .absent : .invalid
        case .unknown: return .invalid
        case .present:
            switch classifiedText(basename, maximumBytes: TerminalGenerationLedger.maximumBytes) {
            case let .privateMode(raw):
                let decoder = basename == Self.terminalBasename ? Self.terminalDecoder : Self.reservationDecoder
                guard let entries = decoder.parse(raw) else { return .invalid }
                return .privateAuthority(entries: entries, bytes: raw)
            case let .legacyMode(raw):
                guard let entries = TerminalGenerationLedger.parse(raw) else { return .invalid }
                return .legacyReadable(entries: entries, bytes: raw)
            case .invalid:
                return .invalid
            }
        }
    }

    func privateLedger(_ basename: String) -> [UUID]? {
        guard case let .privateAuthority(entries, _) = ledger(basename) else { return nil }
        return entries
    }

    func proof() -> RecoveryProof? {
        guard case let .valid(proof) = proofRecord() else { return nil }
        return proof
    }

    enum JournalRecord: Equatable {
        case absent
        case valid(LegacyRecoveryJournal)
        case invalid
    }

    enum BudgetRecord: Equatable {
        case absent
        case valid(RecoveryBudgetState)
        case invalid
    }

    func recoveryBudgetRecord() -> BudgetRecord {
        switch recoverableLeafName(Self.recoveryBudgetBasename) {
        case .absent: return .absent
        case .invalid: return .invalid
        case let .bound(name):
            guard case let .privateMode(raw) = classifiedText(
                name,
                maximumBytes: RecoveryBudgetState.maximumBytes
            ), let budget = RecoveryBudgetState.parse(raw) else { return .invalid }
            return .valid(budget)
        }
    }

    func publishRecoveryBudget(
        _ budget: RecoveryBudgetState,
        _ transaction: VerifiedRootStateDirectory.Transaction
    ) -> RecoveryPublicationOutcome {
        if recoveryBudgetRecord() == .valid(budget) { return .alreadyVerified }
        return publish(budget.payload, Self.recoveryBudgetBasename, transaction) {
            RecoveryBudgetState.parse($0) == budget
        }
    }

    func removeRecoveryBudget(
        expected: RecoveryBudgetState,
        _ transaction: VerifiedRootStateDirectory.Transaction
    ) -> VerifiedRootStateDirectory.RemovalResult {
        transaction.removeOrResume(
            Self.recoveryBudgetBasename,
            maximumBytes: RecoveryBudgetState.maximumBytes
        ) { data in
            guard let raw = String(data: data, encoding: .utf8) else { return false }
            return raw == expected.payload && RecoveryBudgetState.parse(raw) == expected
        }
    }

    func journalRecord() -> JournalRecord {
        switch recoverableLeafName(Self.journalBasename) {
        case .absent: return .absent
        case .invalid: return .invalid
        case let .bound(name):
            guard case let .privateMode(raw) = classifiedText(
                name,
                maximumBytes: LegacyRecoveryJournal.maximumBytes
            ), let journal = LegacyRecoveryJournal.parse(raw) else { return .invalid }
            return .valid(journal)
        }
    }

    func publishJournal(
        _ journal: LegacyRecoveryJournal,
        _ transaction: VerifiedRootStateDirectory.Transaction
    ) -> RecoveryPublicationOutcome {
        if journalRecord() == .valid(journal) { return .alreadyVerified }
        return publish(journal.payload, Self.journalBasename, transaction, parser: {
            LegacyRecoveryJournal.parse($0) == journal
        })
    }

    func removeJournal(
        expected: LegacyRecoveryJournal,
        _ transaction: VerifiedRootStateDirectory.Transaction
    ) -> VerifiedRootStateDirectory.RemovalResult {
        transaction.removeOrResume(
            Self.journalBasename,
            maximumBytes: LegacyRecoveryJournal.maximumBytes
        ) { data in
            guard let raw = String(data: data, encoding: .utf8) else { return false }
            return raw == expected.payload && LegacyRecoveryJournal.parse(raw) == expected
        }
    }

    private enum AppliedRecordStorage: Equatable {
        case absent
        case privateMode
        case legacyMode
        case invalid
    }

    private struct AppliedRecordSnapshot {
        let record: RecoveryAppliedRecord
        let storage: AppliedRecordStorage
    }

    private func appliedRecordSnapshot() -> AppliedRecordSnapshot {
        switch recoverableLeafName(Self.appliedBasename) {
        case .absent:
            return .init(record: .missing, storage: .absent)
        case .invalid:
            return .init(record: .invalid, storage: .invalid)
        case let .bound(name):
            switch classifiedText(name, maximumBytes: 4_096) {
            case let .privateMode(raw):
                guard let state = Self.appliedDecoder.parse(raw) else {
                    return .init(record: .invalid, storage: .invalid)
                }
                if name != Self.appliedBasename {
                    return .init(record: .quarantinedApplied(state), storage: .privateMode)
                }
                return .init(
                    record: state.isProcessBound ? .privateAuthority(state) : .legacyRestoreOnly(state),
                    storage: .privateMode
                )
            case let .legacyMode(raw):
                guard let state = AppliedState.parse(raw) else {
                    return .init(record: .invalid, storage: .invalid)
                }
                return .init(record: .legacyRestoreOnly(state), storage: .legacyMode)
            case .invalid:
                return .init(record: .invalid, storage: .invalid)
            }
        }
    }

    func appliedRecord() -> RecoveryAppliedRecord {
        appliedRecordSnapshot().record
    }

    /// Compatibility projection for the session authority. Callers that need
    /// reconnect authority must use `appliedRecord()` and require its private
    /// case explicitly.
    func applied() -> AppliedStateLoadResult {
        switch appliedRecord() {
        case .missing: return .missing
        case .invalid: return .invalid
        case let .privateAuthority(state), let .legacyRestoreOnly(state): return .success(state)
        case .quarantinedApplied: return .invalid
        }
    }

    func recordTerminal(
        _ session: UUID,
        into basename: String,
        transaction: VerifiedRootStateDirectory.Transaction
    ) -> RecoveryPublicationOutcome {
        guard basename == Self.terminalBasename || basename == Self.reservationBasename,
              case let .privateAuthority(entries, _) = ledger(basename) else {
            return .notPublished(.finalMetadata)
        }
        switch basename {
        case Self.reservationBasename:
            // Reservation is a membership history: one entry per session.
            if entries.contains(session) { return .alreadyVerified }
        case Self.terminalBasename:
            // Terminal history is ordered. An older receipt cannot authorize a
            // fresh terminal proof or cleanup for a different latest receipt.
            if entries.last == session { return .alreadyVerified }
            if entries.contains(session) { return .notPublished(.parser) }
        default:
            return .notPublished(.finalMetadata)
        }
        let updated = Array((entries + [session]).suffix(TerminalGenerationLedger.maximumEntries))
        let bytes = updated.map { $0.uuidString.lowercased() }.joined(separator: "\n") + "\n"
        return publishLedger(bytes: bytes, basename: basename, transaction: transaction)
    }

    func publishProof(
        _ proof: RecoveryProof,
        _ transaction: VerifiedRootStateDirectory.Transaction
    ) -> RecoveryPublicationOutcome {
        let existing = proofRecord()
        if existing == .valid(proof) { return .alreadyVerified }
        // A migrated proof is a completed, sessionless safety conclusion. It
        // is immutable: crash replay may verify it but may never replace or
        // reclassify it, including as recovery-required.
        if case let .valid(current) = existing, current.kind == .migrated {
            return .notPublished(.parser)
        }
        return publish(proof.payload, Self.proofBasename, transaction, parser: { RecoveryProof.parse($0) == proof })
    }

    /// The only sessionless migration transition that may replace a completed
    /// safe proof. This is not a general proof writer: it admits only the
    /// helper's typed post-recovery fence, from the matching already-verified
    /// safe class, while no applied authority or conflicting history exists.
    /// In particular, ordinary migration remains immutable across crashes,
    /// legacy repair, and generic recovery-required handling.
    func publishDetachedTransitionPending(
        _ disposition: RecoveryProof.DetachedTransitionDisposition,
        terminalSession: UUID? = nil,
        _ transaction: VerifiedRootStateDirectory.Transaction
    ) -> RecoveryPublicationOutcome {
        guard let pending = RecoveryProof.detachedTransitionPending(
            disposition,
            terminalSession: terminalSession
        ) else { return .notPublished(.parser) }
        if proofRecord() == .valid(pending) { return .alreadyVerified }
        guard appliedRecord() == .missing,
              case let .privateAuthority(terminalEntries, _) = ledger(Self.terminalBasename),
              case let .privateAuthority(reservationEntries, _) = ledger(Self.reservationBasename),
              case let .valid(current) = proofRecord()
        else { return .notPublished(.parser) }

        switch disposition {
        case .pristine:
            guard current.kind == .pristine,
                  current.sessionID == nil,
                  terminalEntries.isEmpty,
                  reservationEntries.isEmpty
            else { return .notPublished(.parser) }
        case .migrated:
            guard current.kind == .migrated,
                  current.sessionID == nil,
                  terminalEntries.isEmpty,
                  reservationEntries.isEmpty
            else { return .notPublished(.parser) }
        case .detached:
            let isDetachedSafe = current.kind == .detachedSafeIdle
                && current.sessionID == nil
            guard (isDetachedSafe || current == .containmentExtinguished),
                  terminalEntries.isEmpty,
                  reservationEntries.isEmpty
            else { return .notPublished(.parser) }
        case .terminal:
            guard let terminalSession,
                  current.kind == .terminal,
                  current.sessionID == terminalSession,
                  terminalEntries.last == terminalSession
            else { return .notPublished(.parser) }
        }
        return publish(pending.payload, Self.proofBasename, transaction) {
            RecoveryProof.parse($0) == pending
        }
    }

    /// The only admissible successor to a completed migration. It is bound to
    /// the exact private schema-3 applied record and the latest terminal ledger
    /// receipt, so a migrated proof remains immutable for every legacy shape.
    func publishCurrentTerminalProof(
        state: AppliedState,
        reason: String,
        _ transaction: VerifiedRootStateDirectory.Transaction
    ) -> RecoveryPublicationOutcome {
        guard state.provenance == .current,
              state.isReconnectable,
              appliedRecord() == .privateAuthority(state),
              case let .privateAuthority(entries, _) = ledger(Self.terminalBasename),
              entries.last == state.sessionID,
              case let .valid(prior) = proofRecord(), prior.kind == .migrated
        else { return .notPublished(.parser) }
        let proof = RecoveryProof(kind: .terminal, sessionID: state.sessionID, reason: reason)
        return publish(proof.payload, Self.proofBasename, transaction) { RecoveryProof.parse($0) == proof }
    }

    func publishCurrentRecoveryRequired(
        state: AppliedState,
        reason: String,
        _ transaction: VerifiedRootStateDirectory.Transaction
    ) -> RecoveryPublicationOutcome {
        guard state.provenance == .current,
              state.isReconnectable,
              appliedRecord() == .privateAuthority(state),
              case let .privateAuthority(entries, _) = ledger(Self.terminalBasename),
              entries.last == state.sessionID,
              case let .valid(prior) = proofRecord(), prior.kind == .migrated
        else { return .notPublished(.parser) }
        let proof = RecoveryProof(kind: .recoveryRequired, sessionID: nil, reason: reason)
        return publish(proof.payload, Self.proofBasename, transaction) { RecoveryProof.parse($0) == proof }
    }

    func markRecoveryRequired(
        _ reason: String,
        _ transaction: VerifiedRootStateDirectory.Transaction
    ) -> RecoveryPublicationOutcome {
        publishProof(.init(kind: .recoveryRequired, sessionID: nil, reason: reason), transaction)
    }

    func publishApplied(
        _ state: AppliedState,
        _ transaction: VerifiedRootStateDirectory.Transaction,
        mayCommit: () -> Bool = { true }
    ) -> RecoveryPublicationOutcome {
        publish(state.storagePayload, Self.appliedBasename, transaction, mayCommit: mayCommit) {
            AppliedState.parse($0) == state
        }
    }

    func removeApplied(
        expected state: AppliedState,
        _ transaction: VerifiedRootStateDirectory.Transaction
    ) -> VerifiedRootStateDirectory.RemovalResult {
        transaction.removeOrResume(Self.appliedBasename, maximumBytes: 4_096) { data in
            guard let raw = String(data: data, encoding: .utf8) else { return false }
            return raw == state.storagePayload && AppliedState.parse(raw) == state
        }
    }

    /// Legacy power baselines are restore-only evidence. They may be removed
    /// only by the native helper after a terminal proof has been published;
    /// administrator shell wrappers never parse or delete them.
    func removeLegacyPowerEvidence(
        _ transaction: VerifiedRootStateDirectory.Transaction
    ) -> Bool {
        for basename in [Self.legacyACBasename, Self.legacyBatteryBasename] {
            switch transaction.removeOrResume(basename, maximumBytes: 128) { data in
                guard let raw = String(data: data, encoding: .utf8) else { return false }
                return Self.parseLegacyTimer(raw) != nil
            } {
            case .removed, .alreadyAbsent:
                continue
            case .removalUnverified, .unsafeEntry, .recoveryRequired,
                 .transactionInactive, .reentrant:
                return false
            }
        }
        return true
    }

    func removeLegacyPowerEvidence(
        expectedAC: Int?,
        expectedBattery: Int?,
        _ transaction: VerifiedRootStateDirectory.Transaction
    ) -> Bool {
        for (basename, target) in [
            (Self.legacyACBasename, expectedAC),
            (Self.legacyBatteryBasename, expectedBattery),
        ] {
            guard let target else {
                guard evidenceState(for: basename) == .absent else { return false }
                continue
            }
            switch transaction.removeOrResume(basename, maximumBytes: 128, parser: { data in
                guard let raw = String(data: data, encoding: .utf8) else { return false }
                return Self.parseLegacyTimer(raw) == target
            }) {
            case .removed, .alreadyAbsent:
                continue
            case .removalUnverified, .unsafeEntry, .recoveryRequired,
                 .transactionInactive, .reentrant:
                return false
            }
        }
        return true
    }

    func evidenceState(for basename: String) -> RecoveryEvidenceState {
        let publicState = directory.entryState(basename)
        guard let quarantine = VerifiedRootStateDirectory.quarantineBasename(for: basename) else { return .uncertain }
        let quarantineState = directory.entryState(quarantine)
        switch (publicState, quarantineState) {
        case (.absent, .absent): return .absent
        case (.unknown, _), (_, .unknown): return .uncertain
        default: return .present
        }
    }

    private enum RecoverableLeafName { case absent, bound(String), invalid }

    private func recoverableLeafName(_ basename: String) -> RecoverableLeafName {
        guard let quarantine = VerifiedRootStateDirectory.quarantineBasename(for: basename) else { return .invalid }
        let publicState = directory.entryState(basename)
        let quarantineState = directory.entryState(quarantine)
        switch (publicState, quarantineState) {
        case (.absent, .absent): return .absent
        case (.present, .absent): return .bound(basename)
        case (.absent, .present): return .bound(quarantine)
        case (.unknown, _), (_, .unknown), (.present, .present): return .invalid
        }
    }

    enum ProofRecord: Equatable { case absent, valid(RecoveryProof), invalid }

    /// A containment receipt is root-private authority, never a status
    /// projection. Invalid or quarantined receipts remain fail-closed.
    enum ContainmentReceiptRecord: Equatable { case absent, valid(ContainedProcessReceipt), invalid }
    enum StatusProjectionTaskRecord: Equatable { case absent, valid(StatusProjectionTask), invalid }

    func statusProjectionTaskRecord() -> StatusProjectionTaskRecord {
        switch recoverableLeafName(Self.statusProjectionBasename) {
        case .absent: return .absent
        case .invalid: return .invalid
        case let .bound(name):
            guard name == Self.statusProjectionBasename,
                  case let .privateMode(raw) = classifiedText(name, maximumBytes: StatusProjectionTask.maximumBytes),
                  let task = StatusProjectionTask.parse(raw) else { return .invalid }
            return .valid(task)
        }
    }

    private func completedStatusProjectionQuarantine() -> StatusProjectionTask? {
        guard let quarantine = VerifiedRootStateDirectory.quarantineBasename(for: Self.statusProjectionBasename),
              case let .bound(name) = recoverableLeafName(Self.statusProjectionBasename), name == quarantine,
              case let .privateMode(raw) = classifiedText(name, maximumBytes: StatusProjectionTask.maximumBytes),
              let task = StatusProjectionTask.parse(raw),
              case let .privateMode(watermark) = classifiedText(Self.statusProjectionGenerationBasename, maximumBytes: 32),
              watermark == "\(task.generation)\n",
              strictProjectionArtifactIsValid("helper-status", expectedMode: 0o644, maximumBytes: 4_096,
                                              expectedPayload: task.statusPayload)
        else { return nil }
        return task
    }

    /// Resume only a completed projection acknowledgement. The fixed lock,
    /// exact metadata/parser checks and removal CAS preserve malformed, foreign,
    /// swapped and public-plus-quarantine evidence. This never republishes an
    /// old status or grants power/session authority, even across a reboot.
    func reconcileCompletedStatusProjectionRemoval(
        _ transaction: VerifiedRootStateDirectory.Transaction
    ) -> Bool {
        guard let quarantine = VerifiedRootStateDirectory.quarantineBasename(for: Self.statusProjectionBasename) else { return false }
        if directory.entryState(quarantine) == .absent { return true }
        guard let task = completedStatusProjectionQuarantine() else { return false }
        switch transaction.removeOrResume(Self.statusProjectionBasename, maximumBytes: StatusProjectionTask.maximumBytes) { data in
            guard let raw = String(data: data, encoding: .utf8) else { return false }
            return raw == task.payload && StatusProjectionTask.parse(raw) == task
                && self.completedStatusProjectionQuarantine() == task
        } {
        case .removed, .alreadyAbsent: return true
        case .removalUnverified, .unsafeEntry, .recoveryRequired, .transactionInactive, .reentrant: return false
        }
    }

    private func statusProjectionWatermark() -> UInt64? {
        switch directory.entryState(Self.statusProjectionGenerationBasename) {
        case .absent: return 0
        case .unknown: return nil
        case .present:
            guard case let .privateMode(raw) = classifiedText(Self.statusProjectionGenerationBasename, maximumBytes: 32),
                  let parsed = UInt64(raw.trimmingCharacters(in: .newlines)), raw == "\(parsed)\n"
            else { return nil }
            return parsed
        }
    }

    /// The dirty intent is written in the same authority transaction as the
    /// state change. Matching targets coalesce; different targets obtain a
    /// newer generation so an old worker cannot clear newer intent.
    func enqueueStatusProjection(
        state: String,
        reason: String,
        sessionID: UUID?,
        _ transaction: VerifiedRootStateDirectory.Transaction,
        generationFloor: UInt64 = 0
    ) -> StatusProjectionTask? {
        guard reconcileCompletedStatusProjectionRemoval(transaction) else { return nil }
        let prior: StatusProjectionTask?
        switch statusProjectionTaskRecord() {
        case .absent: prior = nil
        case let .valid(task):
            if task.state == state, task.reason == reason, task.sessionID == sessionID,
               generationFloor == 0 { return task }
            prior = task
        case .invalid: return nil
        }
        guard let watermark = statusProjectionWatermark() else { return nil }
        let highestGeneration = max(watermark, max(prior?.generation ?? 0, generationFloor))
        guard highestGeneration < UInt64.max else { return nil }
        let nextGeneration = highestGeneration + 1
        let now = UInt64(max(0, MonotonicClock.seconds()) * 1_000_000_000)
        guard let next = StatusProjectionTask(generation: nextGeneration, state: state,
                                              reason: reason, sessionID: sessionID,
                                              deadlineNanoseconds: now &+ 300_000_000_000),
              publish("\(nextGeneration)\n", Self.statusProjectionGenerationBasename, transaction, parser: { $0 == "\(nextGeneration)\n" }).isVerified,
              publish(next.payload, Self.statusProjectionBasename, transaction, parser: { StatusProjectionTask.parse($0) == next }).isVerified
        else { return nil }
        return next
    }

    func advanceStatusProjectionTask(
        expected: StatusProjectionTask,
        next: StatusProjectionTask,
        _ transaction: VerifiedRootStateDirectory.Transaction
    ) -> Bool {
        guard next.token == expected.token, next.generation == expected.generation,
              case let .valid(current) = statusProjectionTaskRecord(), current == expected
        else { return false }
        return publish(next.payload, Self.statusProjectionBasename, transaction, parser: { StatusProjectionTask.parse($0) == next }).isVerified
    }

    func removeStatusProjectionTask(
        expected task: StatusProjectionTask,
        _ transaction: VerifiedRootStateDirectory.Transaction
    ) -> Bool {
        switch transaction.removeOrResume(Self.statusProjectionBasename, maximumBytes: StatusProjectionTask.maximumBytes) { data in
            guard let raw = String(data: data, encoding: .utf8) else { return false }
            return raw == task.payload && StatusProjectionTask.parse(raw) == task
        } {
        case .removed, .alreadyAbsent: return true
        case .removalUnverified, .unsafeEntry, .recoveryRequired, .transactionInactive, .reentrant: return false
        }
    }

    /// Uninstall is a terminal boundary, not merely a stopped daemon. Once the
    /// helper has published safe-idle proof, retire every mutable reservation
    /// entry and projection artifact by its exact, parsed basename. The empty
    /// reservation inode stays paired with the terminal ledger so a clean
    /// reinstall is unambiguous. The terminal ledger and the one safe-idle
    /// proof deliberately remain as bounded audit evidence; unknown,
    /// quarantined, or malformed state refuses cleanup.
    func retireUninstallMutableResidue(
        _ transaction: VerifiedRootStateDirectory.Transaction
    ) -> Bool {
        func removed(_ result: VerifiedRootStateDirectory.RemovalResult) -> Bool {
            result == .removed || result == .alreadyAbsent
        }
        switch ledger(Self.reservationBasename) {
        case .absent:
            return false
        case .privateAuthority:
            guard publishLedger(
                bytes: "",
                basename: Self.reservationBasename,
                transaction: transaction
            ).isVerified else { return false }
        case .legacyReadable, .invalid:
            return false
        }

        switch statusProjectionTaskRecord() {
        case .absent:
            break
        case let .valid(task):
            guard removeStatusProjectionTask(expected: task, transaction) else { return false }
        case .invalid:
            return false
        }
        switch directory.entryState(Self.statusProjectionGenerationBasename) {
        case .absent:
            break
        case .unknown:
            return false
        case .present:
            guard removed(transaction.removeOrResume(
                Self.statusProjectionGenerationBasename,
                maximumBytes: 32
            ) { data in
                guard let raw = String(data: data, encoding: .utf8),
                      let generation = UInt64(raw.trimmingCharacters(in: .newlines))
                else { return false }
                return raw == "\(generation)\n"
            }) else { return false }
        }

        for (basename, maximumBytes) in [
            ("helper-status.projection.lock", 0),
            ("helper-status.projection-temp", 4_096),
        ] {
            guard removed(transaction.removeOrResume(basename, maximumBytes: maximumBytes) { data in
                basename == "helper-status.projection.lock" ? data.isEmpty : StatusProjectionTask.parse(String(data: data, encoding: .utf8) ?? "") != nil
            }) else { return false }
        }
        return appliedRecord() == .missing
            && privateLedger(Self.reservationBasename) == []
            && containmentReceiptRecord() == .absent
            && recoveryBudgetRecord() == .absent
            && journalRecord() == .absent
    }

    func containmentReceiptRecord() -> ContainmentReceiptRecord {
        switch recoverableLeafName(Self.containmentReceiptBasename) {
        case .absent: return .absent
        case .invalid: return .invalid
        case let .bound(name):
            guard name == Self.containmentReceiptBasename,
                  case let .privateMode(raw) = classifiedText(name, maximumBytes: 4_096),
                  let receipt = ContainedProcessReceipt.parse(raw) else { return .invalid }
            return .valid(receipt)
        }
    }

    /// Resume published extinction separately from interrupted synchronous removal.
    /// A quarantined receipt remains a fence for every ordinary operation.
    func extinguishedContainmentReceipt() -> ContainedProcessReceipt? {
        guard case let .bound(name) = recoverableLeafName(Self.containmentReceiptBasename),
              case let .privateMode(raw) = classifiedText(name, maximumBytes: 4_096),
              let receipt = ContainedProcessReceipt.parse(raw),
              receipt.phase == .extinguished, receipt.leaderReaped, receipt.noSecondMutation,
              receipt.storagePayload == raw else { return nil }
        return receipt
    }

    /// The synchronous runner moves a pending receipt to the deterministic
    /// quarantine only when retiring it. Leave this leaf fenced for ordinary
    /// operations until a caller can prove extinction independently.
    func pendingContainmentRemovalQuarantine() -> ContainedProcessReceipt? {
        guard let quarantine = VerifiedRootStateDirectory.quarantineBasename(for: Self.containmentReceiptBasename),
              case let .bound(name) = recoverableLeafName(Self.containmentReceiptBasename), name == quarantine,
              case let .privateMode(raw) = classifiedText(name, maximumBytes: 4_096),
              let receipt = ContainedProcessReceipt.parse(raw), receipt.storagePayload == raw,
              receipt.phase == .pending, receipt.schema == 5, receipt.deadlineClock == .continuous,
              receipt.executable == "/usr/bin/pmset", receipt.rootDeadlineNanoseconds > 0,
              Set(receipt.members.map(\.identity.pid)).count == receipt.members.count,
              classifiedDirectoryInventory(allowingPendingContainmentQuarantine: true) != nil
        else { return nil }
        return receipt
    }

    func removePendingContainmentRemovalQuarantine(
        expected receipt: ContainedProcessReceipt,
        _ transaction: VerifiedRootStateDirectory.Transaction
    ) -> Bool {
        transaction.removeOrResume(Self.containmentReceiptBasename, maximumBytes: 4_096) { data in
            data == Data(receipt.storagePayload.utf8) && self.pendingContainmentRemovalQuarantine() == receipt
        } == .removed
    }

    /// Initial publication is an exact insert/idempotence boundary. A second
    /// live token never overwrites an unextinguished command group.
    func publishInitialContainmentReceipt(
        _ receipt: ContainedProcessReceipt,
        _ transaction: VerifiedRootStateDirectory.Transaction
    ) -> Bool {
        switch containmentReceiptRecord() {
        case .absent:
            return publish(receipt.storagePayload, Self.containmentReceiptBasename, transaction) {
                ContainedProcessReceipt.parse($0) == receipt
            }.isVerified
        case let .valid(existing): return existing == receipt
        case .invalid: return false
        }
    }

    func removeContainmentReceipt(
        expected receipt: ContainedProcessReceipt,
        _ transaction: VerifiedRootStateDirectory.Transaction
    ) -> VerifiedRootStateDirectory.RemovalResult {
        transaction.removeOrResume(Self.containmentReceiptBasename, maximumBytes: 4_096) { data in
            guard let raw = String(data: data, encoding: .utf8) else { return false }
            return raw == receipt.storagePayload && ContainedProcessReceipt.parse(raw) == receipt
        }
    }

    /// Token-bound compare-and-swap transitions. The held root transaction
    /// makes the pre-read/publish sequence atomic with other helper authority
    /// decisions; a stale cleanup owner can never replace another receipt.
    func claimContainmentReceipt(
        token: UUID,
        owner: UUID,
        now: UInt64,
        until deadline: UInt64,
        _ transaction: VerifiedRootStateDirectory.Transaction
    ) -> ContainedProcessReceipt? {
        guard case let .valid(current) = containmentReceiptRecord(), current.token == token else { return nil }
        // Under this same lock the validated live claim is already durable.
        // Rewriting it on each poll adds no authority and risks a torn temp.
        if current.cleanupOwnerToken == owner && current.ownerDeadlineNanoseconds > now {
            return current
        }
        guard let claimed = current.claimed(by: owner, until: deadline)
                    ?? current.reclaimed(by: owner, now: now, until: deadline)
                    ?? current.reclaimedAmbiguousForExtinctionProof(by: owner, now: now, until: deadline),
              publish(claimed.storagePayload, Self.containmentReceiptBasename, transaction, parser: {
                  ContainedProcessReceipt.parse($0) == claimed
              }).isVerified
        else { return nil }
        return claimed
    }

    func advanceContainmentReceipt(
        expected current: ContainedProcessReceipt,
        next: ContainedProcessReceipt,
        _ transaction: VerifiedRootStateDirectory.Transaction
    ) -> Bool {
        guard case let .valid(actual) = containmentReceiptRecord(), actual == current,
              actual.token == next.token, actual.cleanupOwnerToken == next.cleanupOwnerToken,
              next.noSecondMutation,
              publish(next.storagePayload, Self.containmentReceiptBasename, transaction, parser: {
                  ContainedProcessReceipt.parse($0) == next
              }).isVerified
        else { return false }
        return true
    }

    func proofRecord() -> ProofRecord {
        switch directory.entryState(Self.proofBasename) {
        case .absent:
            return evidenceState(for: Self.proofBasename) == .absent ? .absent : .invalid
        case .unknown: return .invalid
        case .present:
            guard case let .privateMode(raw) = classifiedText(Self.proofBasename, maximumBytes: 512),
                  let proof = RecoveryProof.parse(raw) else { return .invalid }
            return .valid(proof)
        }
    }

    private func publishLedger(
        bytes: String,
        basename: String,
        transaction: VerifiedRootStateDirectory.Transaction
    ) -> RecoveryPublicationOutcome {
        if case let .privateAuthority(_, existing) = ledger(basename), existing == bytes {
            return .alreadyVerified
        }
        return publish(bytes, basename, transaction, parser: { TerminalGenerationLedger.parse($0) != nil })
    }

    private func publish(
        _ raw: String,
        _ basename: String,
        _ transaction: VerifiedRootStateDirectory.Transaction,
        mayCommit: () -> Bool = { true },
        parser: @escaping (String) -> Bool
    ) -> RecoveryPublicationOutcome {
        let result = transaction.publish(Data(raw.utf8), to: basename, mayCommit: mayCommit) { data in
            guard let candidate = String(data: data, encoding: .utf8) else { return false }
            return parser(candidate)
        }
        switch result {
        case .published: return .published
        case let .notPublished(failure): return .notPublished(failure)
        case let .publishedButUnverified(failure): return .publishedButUnverified(failure)
        }
    }

    private enum ClassifiedText: Equatable { case privateMode(String), legacyMode(String), invalid }

    static func regularTextMetadataIsAccepted(
        _ status: stat,
        expectedOwnerUID: uid_t,
        maximumBytes: Int
    ) -> Bool {
        (status.st_mode & S_IFMT) == S_IFREG
            && status.st_uid == expectedOwnerUID
            && status.st_nlink == 1
            && status.st_size >= 0
            && status.st_size <= off_t(maximumBytes)
    }

    /// Opens a leaf exactly once, classifies its mode from that held descriptor,
    /// reads exact EOF, revalidates descriptor metadata, then proves the public
    /// basename still binds the same inode. A legacy fallback can never reopen
    /// a different leaf.
    private func classifiedText(_ basename: String, maximumBytes: Int) -> ClassifiedText {
        guard let parent = directory.directoryDescriptor else { return .invalid }
        let fd = fileOperations.openLeaf(parent, basename)
        guard fd >= 0 else { return .invalid }
        defer { Darwin.close(fd) }
        fileOperations.afterOpen(parent, basename)

        var before = stat()
        guard fstat(fd, &before) == 0,
              Self.regularTextMetadataIsAccepted(
                before, expectedOwnerUID: expectedOwnerUID, maximumBytes: maximumBytes
              )
        else { return .invalid }
        let mode = before.st_mode & 0o7777
        // Current private authority is exact root:wheel 0600. Historical
        // installers also emitted root:admin 0640 and root-owned 0644 restore
        // evidence. Group identity is not an authority boundary when neither
        // group nor world can write; accept those bytes only as migration
        // input, never as reconnect authority.
        let isPrivate = mode == 0o600 && before.st_gid == expectedGroupID
        let isLegacy = [mode_t(0o600), mode_t(0o640), mode_t(0o644)].contains(mode)
            && mode & (S_IWGRP | S_IWOTH) == 0
            && historicalGroupIsAccepted(before.st_gid)
        guard isPrivate || isLegacy else { return .invalid }

        guard let bytes = readExactly(fd, count: Int(before.st_size)) else { return .invalid }
        var after = stat()
        guard fstat(fd, &after) == 0, sameMetadata(before, after) else { return .invalid }
        var bound = stat()
        guard fstatat(parent, basename, &bound, AT_SYMLINK_NOFOLLOW) == 0,
              bound.st_dev == before.st_dev,
              bound.st_ino == before.st_ino,
              sameMetadata(before, bound),
              let raw = String(data: bytes, encoding: .utf8)
        else { return .invalid }
        return isPrivate ? .privateMode(raw) : .legacyMode(raw)
    }

    private func readExactly(_ fd: Int32, count: Int) -> Data? {
        var bytes = Data(count: count)
        let complete = bytes.withUnsafeMutableBytes { buffer -> Bool in
            var offset = 0
            while offset < buffer.count {
                let result = Darwin.read(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                if result > 0 { offset += result; continue }
                if result < 0, errno == EINTR { continue }
                return false
            }
            return true
        }
        guard complete else { return nil }
        var trailing: UInt8 = 0
        while true {
            let result = Darwin.read(fd, &trailing, 1)
            if result == 0 { return bytes }
            if result < 0, errno == EINTR { continue }
            return nil
        }
    }

    private func sameMetadata(_ first: stat, _ second: stat) -> Bool {
        first.st_dev == second.st_dev
            && first.st_ino == second.st_ino
            && first.st_uid == second.st_uid
            && first.st_gid == second.st_gid
            && first.st_mode == second.st_mode
            && first.st_nlink == second.st_nlink
            && first.st_size == second.st_size
            && first.st_mtimespec.tv_sec == second.st_mtimespec.tv_sec
            && first.st_mtimespec.tv_nsec == second.st_mtimespec.tv_nsec
            && first.st_ctimespec.tv_sec == second.st_ctimespec.tv_sec
            && first.st_ctimespec.tv_nsec == second.st_ctimespec.tv_nsec
    }
}
