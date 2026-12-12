import Darwin
import Foundation
import LidSwitchCore
import LidSwitchXPCBridge

enum HelperControlError: Error, Equatable {
    case unavailable
    /// The request may have reached the helper but its reply was not known to
    /// this client. It is the only unauthenticated error eligible for RECONNECT.
    case indeterminateTransport(Int32)
    case transport(Int32)
    case rejected(String)
    case malformedReply
}

/// Preserves the authority distinction that protocol-v2 introduced: a
/// RECONNECT rebinds transport but never grants a fresh lease.
enum HelperLeaseAdvance: Equatable, Sendable {
    case renewed(expiryMonotonic: TimeInterval)
    case reconnected(originalExpiryMonotonic: TimeInterval)
    /// RECONNECT authenticated the exact active generation but the helper did
    /// not bind this new transport. A later logical cycle must reconnect first.
    case reconnectedButUnbound(reason: String)
    /// The helper accepted the exact generation but deliberately retained its
    /// existing hard expiry because its native power reading was inconclusive.
    /// This is protocol truth, but never a lease advancement.
    case indeterminateNoAdvance(reason: String)
}

/// BEGIN is the only authority-creating exchange. Its result must preserve the
/// difference between a reply received on the original connection, an exact
/// same-process rebind after an indeterminate reply, proof that no generation
/// remains, and the safety-critical case where authority may still exist.
enum HelperLeaseBeginResolution: Equatable, Sendable {
    case issued(HelperControlReply)
    case reconnected(HelperControlReply)
    case idle(HelperControlReply)
    case terminal(HelperControlReply)
    case authorityMayRemain(String)
}

enum HelperGenerationTerminationIntent: Equatable, Sendable {
    case end
    case restore
}

enum HelperGenerationTerminationResolution: Equatable, Sendable {
    case terminated(HelperControlReply)
    case alreadyIdle(HelperControlReply)
    case alreadyTerminal(HelperControlReply)
    /// END was sent for this UUID, but transport did not deliver its reply.
    /// This permits readback only. It cannot prove rollback or repeat END.
    case endReplyLost
    case authorityMayRemain(String)
}

struct HelperControlReply: Equatable, Sendable {
    enum State: UInt32, Equatable, Sendable { case idle = 0, active = 1, terminal = 2, recoveryRequired = 3 }
    enum Power: UInt32, Equatable, Sendable { case unknown = 0, ac = 1, disconnected = 2 }
    let reason: String
    let sessionID: UUID
    let expiryMonotonic: TimeInterval
    let state: State
    let power: Power
    let sleepDisabled: Bool
    let acSleepMinutes: Int?
    let batterySleepMinutes: Int?

    init(reason: String, sessionID: UUID, expiryMonotonic: TimeInterval, state: State,
         power: Power, sleepDisabled: Bool, acSleepMinutes: Int?, batterySleepMinutes: Int? = nil) {
        self.reason = reason; self.sessionID = sessionID; self.expiryMonotonic = expiryMonotonic
        self.state = state; self.power = power; self.sleepDisabled = sleepDisabled
        self.acSleepMinutes = acSleepMinutes; self.batterySleepMinutes = batterySleepMinutes
    }
}

enum HelperControlExchangeOutcome {
    case accepted(HelperControlReply)
    case rejected(HelperControlReply)
}

/// A queued XPC message can outlive its connection. The app alone holds a
/// pipe writer while it still wants a particular BEGIN. The helper only polls
/// the read end. Each retry gets a new pipe so it cannot revive an old send.
final class HelperBeginWindow: @unchecked Sendable {
    struct WithdrawnBeforeSend: Error {}
    private let lock = NSLock()
    private var writer: Int32 = -1
    private var cancelled = false

    func cancel() {
        lock.withLock {
            cancelled = true
            closeWriterLocked()
        }
    }

    private func closeWriterLocked() {
        if writer >= 0 {
            _ = Darwin.close(writer)
            writer = -1
        }
    }

    func withAttempt<T>(_ send: (Int32) throws -> T) throws -> T {
        let reader: Int32 = try lock.withLock {
            guard !cancelled, !Task.isCancelled else { throw WithdrawnBeforeSend() }
            guard writer == -1 else { throw HelperControlError.unavailable }
            var pair: [Int32] = [-1, -1]
            guard Darwin.pipe(&pair) == 0 else { throw HelperControlError.unavailable }
            guard fcntl(pair[0], F_SETFD, FD_CLOEXEC) == 0,
                  fcntl(pair[1], F_SETFD, FD_CLOEXEC) == 0 else {
                _ = Darwin.close(pair[0])
                _ = Darwin.close(pair[1])
                throw HelperControlError.unavailable
            }
            writer = pair[1]
            return pair[0]
        }
        // Never hold this lock during XPC. Cancellation must be able to
        // revoke an in-flight request without waiting for the client lock.
        defer {
            lock.withLock { closeWriterLocked() }
            _ = Darwin.close(reader)
        }
        return try send(reader)
    }
}

final class RawHelperControlClient: @unchecked Sendable {
    private enum TransportBinding: Equatable {
        case bound
        case reconnectRequired
    }

    /// This is deliberately a closed protocol set. Each member means the
    /// authenticated helper accepted the exact generation but retained its
    /// existing durable expiry, so it cannot be surfaced as `.renewed`.
    private enum NoAdvanceRenewalReason: String {
        case powerSourceUnconfirmed = "power-source-unconfirmed"
        case nativeStateIndeterminate = "native-state-indeterminate"
    }

    /// Must remain aligned with the helper's authority lifetime. A reply may
    /// spend a small amount of transport time in flight, but cannot confer an
    /// arbitrarily distant lease.
    static let maximumLeaseLifetime: TimeInterval = 30
    private static let replyExpirySlack: TimeInterval = 2
    private let lock = NSLock()
    private let helperIdentity: CodeIdentity
    private var rawClient: OpaquePointer?
    /// State is keyed by the exact generation. A stale session can never make
    /// another generation reconnect, and a new generation cannot silently
    /// consume a stale recovery marker.
    private var transportBindings: [UUID: TransportBinding] = [:]

    init(helperIdentity: CodeIdentity) { self.helperIdentity = helperIdentity }
    deinit { if let rawClient { ls_xpc_client_release(rawClient) } }

    static func production() throws -> RawHelperControlClient {
        guard !Self.isXCTestRuntime,
              let identity = CodeIdentity.staticCode(at: AppPaths.bundledHelperFile.path)
        else { throw HelperControlError.unavailable }
        return RawHelperControlClient(helperIdentity: identity)
    }

    /// Resolves the single indeterminate-BEGIN window with exactly one
    /// same-session RECONNECT on a newly authenticated connection. A
    /// RECONNECT proof that this exact generation is idle permits one fresh
    /// BEGIN; every other reconnect result remains terminal for this resolver.
    func resolveBegin(
        sessionID: UUID, powerPolicy: SessionPowerPolicy = .pluggedInOnly,
        window: HelperBeginWindow = HelperBeginWindow()
    ) throws -> HelperLeaseBeginResolution {
        lock.lock(); defer { lock.unlock() }
        let resolution = try Self.resolveBegin(sessionID: sessionID) { operation, requestedSessionID in
            if operation == UInt32(LS_OPERATION_BEGIN.rawValue) {
                return try window.withAttempt { reader in
                    try self.exchangeLocked(
                        operation, sessionID: requestedSessionID, powerPolicy: powerPolicy, beginReader: reader
                    )
                }
            }
            return try self.exchangeLocked(operation, sessionID: requestedSessionID)
        }
        recordBeginResolution(resolution, sessionID: sessionID)
        return resolution
    }

    func renew(sessionID: UUID) throws -> HelperLeaseAdvance {
        lock.lock(); defer { lock.unlock() }
        return try renewLocked(sessionID: sessionID) { operation, requestedSessionID in
            try self.exchangeLocked(operation, sessionID: requestedSessionID)
        }
    }

    /// A matching restart notification can save most of the helper's grace
    /// period. Only rebind a generation this client already owns. The helper
    /// still authenticates the peer, session, private state and original lease.
    func reconnectAfterRestart(sessionID: UUID) throws -> HelperLeaseAdvance {
        lock.lock(); defer { lock.unlock() }
        return try reconnectAfterRestartLocked(sessionID: sessionID) { operation, id in
            try self.exchangeLocked(operation, sessionID: id)
        }
    }

    private func reconnectAfterRestartLocked(
        sessionID: UUID,
        exchange: (UInt32, UUID) throws -> HelperControlExchangeOutcome
    ) throws -> HelperLeaseAdvance {
        guard transportBindings[sessionID] != nil else { throw HelperControlError.unavailable }
        transportBindings[sessionID] = .reconnectRequired
        invalidateClientLocked()
        return try reconnectLocked(sessionID: sessionID, exchange: exchange)
    }

    /// Performs one authenticated RENEW exchange and never attempts RECONNECT.
    /// Heartbeat recovery uses this only after its one permitted reconnect, so
    /// an indeterminate immediate renewal cannot create a second wire rebind.
    func renewDirect(sessionID: UUID) throws -> HelperLeaseAdvance {
        lock.lock(); defer { lock.unlock() }
        return try renewDirectLocked(sessionID: sessionID) { operation, requestedSessionID in
            try self.exchangeLocked(operation, sessionID: requestedSessionID)
        }
    }

    private func renewLocked(
        sessionID: UUID,
        exchange: (UInt32, UUID) throws -> HelperControlExchangeOutcome
    ) throws -> HelperLeaseAdvance {
        if transportBindings[sessionID] == .reconnectRequired {
            return try reconnectLocked(sessionID: sessionID, exchange: exchange)
        }
        return try renewDirectLocked(sessionID: sessionID, exchange: exchange)
    }

    private func reconnectLocked(
        sessionID: UUID,
        exchange: (UInt32, UUID) throws -> HelperControlExchangeOutcome
    ) throws -> HelperLeaseAdvance {
        do {
            let reply = try Self.acceptedReply(
                from: exchange(UInt32(LS_OPERATION_RECONNECT.rawValue), sessionID)
            )
            // Helper source semantics are intentionally stronger than an
            // active reply: `native-state-indeterminate` returns before the
            // helper sets activeConnection. Treat every reconnect no-advance
            // response as unbound unless a future helper contract proves one.
            if let reason = Self.noAdvanceRenewalReason(for: reply) {
                transportBindings[sessionID] = .reconnectRequired
                return .reconnectedButUnbound(reason: reason.rawValue)
            }
            guard reply.reason == "reconnected" else {
                transportBindings[sessionID] = .reconnectRequired
                return .reconnectedButUnbound(reason: reply.reason)
            }
            transportBindings[sessionID] = .bound
            return .reconnected(originalExpiryMonotonic: reply.expiryMonotonic)
        } catch let HelperControlError.indeterminateTransport(status) {
            transportBindings[sessionID] = .reconnectRequired
            throw HelperControlError.indeterminateTransport(status)
        }
    }

    private func renewDirectLocked(
        sessionID: UUID,
        exchange: (UInt32, UUID) throws -> HelperControlExchangeOutcome
    ) throws -> HelperLeaseAdvance {
        guard transportBindings[sessionID] != .reconnectRequired else {
            return .reconnectedButUnbound(reason: "reconnect-required")
        }
        do {
            let outcome = try exchange(UInt32(LS_OPERATION_RENEW.rawValue), sessionID)
            // The authenticated helper can still own this exact generation
            // after the local transport lost its binding. Keep the rejection
            // and use a fresh connection on the next logical heartbeat only.
            if case let .rejected(reply) = outcome,
               reply.reason == "connection-mismatch",
               reply.sessionID == sessionID,
               reply.state == .active,
               transportBindings[sessionID] == .bound {
                transportBindings[sessionID] = .reconnectRequired
                invalidateClientLocked()
            }
            let reply = try Self.acceptedReply(from: outcome)
            // Both successful and accepted no-advance RENEW replies require a
            // helper-side activeConnection match before native power is read.
            transportBindings[sessionID] = .bound
            return Self.classifyRenewalReply(reply)
        } catch let HelperControlError.indeterminateTransport(status) {
            // The bridge discarded the old connection. Defer RECONNECT to
            // the next logical heartbeat even after a direct-only attempt.
            transportBindings[sessionID] = .reconnectRequired
            throw HelperControlError.indeterminateTransport(status)
        }
    }

    private static func classifyRenewalReply(_ reply: HelperControlReply) -> HelperLeaseAdvance {
        guard let reason = noAdvanceRenewalReason(for: reply) else {
            return .renewed(expiryMonotonic: reply.expiryMonotonic)
        }
        return .indeterminateNoAdvance(reason: reason.rawValue)
    }

    private static func noAdvanceRenewalReason(for reply: HelperControlReply) -> NoAdvanceRenewalReason? {
        NoAdvanceRenewalReason(rawValue: reply.reason)
    }

    private func recordBeginResolution(_ resolution: HelperLeaseBeginResolution, sessionID: UUID) {
        switch resolution {
        case .issued:
            transportBindings[sessionID] = .bound
        case let .reconnected(reply):
            // A reconnect can authenticate an active reply before the helper
            // binds its connection. Its exact source-level `reconnected`
            // reason is the binding proof; all other replies stay recoverable.
            transportBindings[sessionID] = reply.reason == "reconnected" ? .bound : .reconnectRequired
        case .idle, .terminal:
            transportBindings.removeValue(forKey: sessionID)
        case .authorityMayRemain:
            break
        }
    }

    private func clearTransportBindingIfTerminal(
        _ resolution: HelperGenerationTerminationResolution,
        sessionID: UUID
    ) {
        switch resolution {
        case .terminated, .alreadyIdle, .alreadyTerminal:
            transportBindings.removeValue(forKey: sessionID)
        case .authorityMayRemain, .endReplyLost:
            break
        }
    }

    #if DEBUG
    static func classifyRenewalReplyForTesting(_ reply: HelperControlReply) -> HelperLeaseAdvance {
        classifyRenewalReply(reply)
    }

    func renewForTesting(
        sessionID: UUID,
        exchange: (UInt32, UUID) throws -> HelperControlExchangeOutcome
    ) throws -> HelperLeaseAdvance {
        lock.lock(); defer { lock.unlock() }
        return try renewLocked(sessionID: sessionID, exchange: exchange)
    }

    func reconnectAfterRestartForTesting(
        sessionID: UUID,
        exchange: (UInt32, UUID) throws -> HelperControlExchangeOutcome
    ) throws -> HelperLeaseAdvance {
        lock.lock(); defer { lock.unlock() }
        return try reconnectAfterRestartLocked(sessionID: sessionID, exchange: exchange)
    }

    func renewDirectForTesting(
        sessionID: UUID,
        exchange: (UInt32, UUID) throws -> HelperControlExchangeOutcome
    ) throws -> HelperLeaseAdvance {
        lock.lock(); defer { lock.unlock() }
        return try renewDirectLocked(sessionID: sessionID, exchange: exchange)
    }

    func resolveBeginWithTransportStateForTesting(
        sessionID: UUID,
        exchange: (UInt32, UUID) throws -> HelperControlExchangeOutcome
    ) throws -> HelperLeaseBeginResolution {
        lock.lock(); defer { lock.unlock() }
        let resolution = try Self.resolveBegin(sessionID: sessionID, exchange: exchange)
        recordBeginResolution(resolution, sessionID: sessionID)
        return resolution
    }

    func terminateGenerationWithTransportStateForTesting(
        sessionID: UUID,
        intent: HelperGenerationTerminationIntent,
        exchange: (UInt32, UUID) throws -> HelperControlExchangeOutcome
    ) -> HelperGenerationTerminationResolution {
        lock.lock(); defer { lock.unlock() }
        let resolution = Self.terminateGeneration(sessionID: sessionID, intent: intent) {
            operation, requestedSessionID, _ in
            try exchange(operation, requestedSessionID)
        }
        clearTransportBindingIfTerminal(resolution, sessionID: sessionID)
        return resolution
    }
    #endif
    /// Claims one bounded terminal exchange for an existing generation. Drop
    /// the heartbeat transport first so END/RESTORE always arrives on a fresh
    /// authenticated connection. The helper accepts that strictly newer exact
    /// peer and restores in the same transaction; there is no preliminary
    /// RECONNECT reply to lose and no terminal retry after uncertainty.
    func terminateGeneration(
        sessionID: UUID,
        intent: HelperGenerationTerminationIntent
    ) -> HelperGenerationTerminationResolution {
        lock.lock(); defer { lock.unlock() }
        invalidateClientLocked()
        let resolution = Self.terminateGeneration(sessionID: sessionID, intent: intent) {
            operation, requestedSessionID, timeout in
            try self.exchangeLocked(operation, sessionID: requestedSessionID, timeout: timeout)
        }
        clearTransportBindingIfTerminal(resolution, sessionID: sessionID)
        return resolution
    }

    /// A cancelled start can outlive the last idle status publication. Use a
    /// private, unbound connection for each challenge so that a late read can
    /// never invalidate or adopt the transport for a subsequent generation.
    func inspectDetachedIdle(challenge: UUID, timeout: TimeInterval) throws -> HelperControlReply {
        let probe = RawHelperControlClient(helperIdentity: helperIdentity)
        return try Self.acceptedReply(from: probe.exchangeLocked(
            UInt32(LS_OPERATION_SNAPSHOT.rawValue), sessionID: challenge, timeout: timeout
        ))
    }

    /// Uses the already-enrolled helper to converge a detached recovery state.
    /// This operation has no authority-creation path: the bridge authenticates
    /// the installed app and the helper accepts only its zero-session RESTORE
    /// route.  Installation and removal remain administrator transactions.
    func restoreThroughInstalledHelper() throws -> HelperControlReply {
        lock.lock(); defer { lock.unlock() }
        return try Self.restoreThroughInstalledHelper(
            resetTransport: { self.invalidateClientLocked() },
            exchange: { operation, sessionID in
                try self.exchangeLocked(operation, sessionID: sessionID)
            }
        )
    }

    private static func restoreThroughInstalledHelper(
        resetTransport: () -> Void,
        exchange: (UInt32, UUID) throws -> HelperControlExchangeOutcome
    ) throws -> HelperControlReply {
        // A helper restart poisons the cached XPC connection asynchronously.
        // Like generation termination, each explicit recovery starts fresh;
        // an uncertain reply still ends this invocation without a retry.
        resetTransport()
        let reply = try Self.acceptedReply(
            from: exchange(UInt32(LS_OPERATION_RESTORE.rawValue), Self.zeroUUID)
        )
        guard (reply.state == .idle || reply.state == .terminal),
              reply.power != .unknown,
              !reply.sleepDisabled,
              reply.acSleepMinutes != nil
        else { throw HelperControlError.malformedReply }
        return reply
    }

    private static func resolveBegin(
        sessionID: UUID,
        exchange: (UInt32, UUID) throws -> HelperControlExchangeOutcome
    ) throws -> HelperLeaseBeginResolution {
        do {
            return classifyBeginOutcome(
                try exchange(UInt32(LS_OPERATION_BEGIN.rawValue), sessionID),
                expectedSessionID: sessionID,
                acceptedCase: HelperLeaseBeginResolution.issued
            )
        } catch HelperControlError.indeterminateTransport {
            // The original attempt's writer is closed. If Cancel already
            // won, the one exact-session END can resolve a possible commit
            // without first rebinding a session the user no longer wants.
            if Task.isCancelled { return .authorityMayRemain("cancelled-begin-indeterminate") }
            // `exchangeLocked` invalidates the old raw client before throwing,
            // so this one recovery exchange necessarily authenticates a fresh
            // connection. Any second uncertainty is terminal for this resolver.
            do {
                let reconnectResolution = classifyBeginOutcome(
                    try exchange(UInt32(LS_OPERATION_RECONNECT.rawValue), sessionID),
                    expectedSessionID: sessionID,
                    acceptedCase: HelperLeaseBeginResolution.reconnected
                )
                // Cancellation can land while the original BEGIN reply is
                // missing. Resolve ownership, but never start a new session
                // after the helper has proved the first one stayed idle.
                guard case .idle = reconnectResolution, !Task.isCancelled else {
                    return reconnectResolution
                }

                // The authenticated helper proved this exact requested
                // generation never gained authority. Spend the one remaining
                // bounded operation on a fresh BEGIN; do not reconnect or
                // retry again if that BEGIN is uncertain or rejected.
                do {
                    return classifyBeginOutcome(
                        try exchange(UInt32(LS_OPERATION_BEGIN.rawValue), sessionID),
                        expectedSessionID: sessionID,
                        acceptedCase: HelperLeaseBeginResolution.issued
                    )
                } catch is HelperBeginWindow.WithdrawnBeforeSend {
                    return reconnectResolution
                } catch {
                    return .authorityMayRemain(describe(error))
                }
            } catch {
                return .authorityMayRemain(describe(error))
            }
        }
    }

    private static func classifyBeginOutcome(
        _ outcome: HelperControlExchangeOutcome,
        expectedSessionID: UUID,
        acceptedCase: (HelperControlReply) -> HelperLeaseBeginResolution
    ) -> HelperLeaseBeginResolution {
        switch outcome {
        case let .accepted(reply):
            guard reply.sessionID == expectedSessionID else {
                return .authorityMayRemain("begin-reply-session-mismatch")
            }
            return acceptedCase(reply)
        case let .rejected(reply):
            guard reply.sessionID == expectedSessionID else {
                return .authorityMayRemain("begin-reply-session-mismatch")
            }
            switch reply.state {
            case .idle: return .idle(reply)
            case .terminal: return .terminal(reply)
            case .active, .recoveryRequired:
                return .authorityMayRemain(reply.reason)
            }
        }
    }

    private static func terminateGeneration(
        sessionID: UUID,
        intent: HelperGenerationTerminationIntent,
        exchange: (UInt32, UUID, Double) throws -> HelperControlExchangeOutcome
    ) -> HelperGenerationTerminationResolution {
        let operation: UInt32
        let requestedSessionID: UUID
        switch intent {
        case .end:
            operation = UInt32(LS_OPERATION_END.rawValue)
            requestedSessionID = sessionID
        case .restore:
            operation = UInt32(LS_OPERATION_RESTORE.rawValue)
            requestedSessionID = zeroUUID
        }
        do {
            return classifyTerminalOutcome(
                try exchange(operation, requestedSessionID, timeoutSeconds(for: operation)),
                expectedSessionID: sessionID
            )
        } catch HelperControlError.indeterminateTransport where intent == .end {
            return .endReplyLost
        } catch {
            return .authorityMayRemain(describe(error))
        }
    }

    /// RESTORE is addressed on the wire with the zero UUID, but it still
    /// resolves only the exact generation terminalized atomically by the
    /// authenticated helper. Never let the wire routing value turn another
    /// session's terminal-looking reply into this owner's cleanup proof.
    private static func classifyTerminalOutcome(
        _ outcome: HelperControlExchangeOutcome,
        expectedSessionID: UUID
    ) -> HelperGenerationTerminationResolution {
        switch outcome {
            case let .accepted(reply):
                guard isExactOwnerReply(reply, expectedSessionID: expectedSessionID) else {
                    return .authorityMayRemain("terminal-reply-session-mismatch")
                }
                return .terminated(reply)
            case let .rejected(reply):
                guard isExactOwnerReply(reply, expectedSessionID: expectedSessionID) else {
                    return .authorityMayRemain("terminal-reply-session-mismatch")
                }
                switch reply.state {
                case .idle: return .alreadyIdle(reply)
                case .terminal: return .alreadyTerminal(reply)
                case .active, .recoveryRequired:
                    return .authorityMayRemain(reply.reason)
                }
            }
    }

    private static func isExactOwnerReply(
        _ reply: HelperControlReply,
        expectedSessionID: UUID
    ) -> Bool {
        expectedSessionID != zeroUUID
            && reply.sessionID == expectedSessionID
            && reply.sessionID != zeroUUID
    }

    private static func describe(_ error: Error) -> String {
        switch error {
        case let HelperControlError.indeterminateTransport(status): return "indeterminate-transport-\(status)"
        case let HelperControlError.transport(status): return "transport-\(status)"
        case let HelperControlError.rejected(reason): return reason
        case HelperControlError.unavailable: return "helper-unavailable"
        case HelperControlError.malformedReply: return "malformed-reply"
        default: return "helper-control-failure"
        }
    }

#if DEBUG
    static func restoreThroughInstalledHelperForTesting(
        resetTransport: () -> Void = {},
        exchange: (UInt32, UUID) throws -> HelperControlExchangeOutcome
    ) throws -> HelperControlReply {
        try restoreThroughInstalledHelper(
            resetTransport: resetTransport,
            exchange: exchange
        )
    }

    static func resolveBeginForTesting(
        sessionID: UUID,
        exchange: (UInt32, UUID) throws -> HelperControlExchangeOutcome
    ) throws -> HelperLeaseBeginResolution {
        try resolveBegin(sessionID: sessionID, exchange: exchange)
    }

    static func resolveBeginForTesting(
        sessionID: UUID,
        powerPolicy: SessionPowerPolicy,
        exchange: (UInt32, UUID, SessionPowerPolicy?) throws -> HelperControlExchangeOutcome
    ) throws -> HelperLeaseBeginResolution {
        try resolveBegin(sessionID: sessionID) { operation, requestedSessionID in
            try exchange(operation, requestedSessionID,
                         operation == UInt32(LS_OPERATION_BEGIN.rawValue) ? powerPolicy : nil)
        }
    }

    static func terminateGenerationForTesting(
        sessionID: UUID,
        intent: HelperGenerationTerminationIntent,
        exchange: (UInt32, UUID) throws -> HelperControlExchangeOutcome
    ) -> HelperGenerationTerminationResolution {
        terminateGeneration(sessionID: sessionID, intent: intent) { operation, requestedSessionID, _ in
            try exchange(operation, requestedSessionID)
        }
    }

    static func terminateGenerationWithTimeoutsForTesting(
        sessionID: UUID,
        intent: HelperGenerationTerminationIntent,
        exchange: (UInt32, UUID, Double) throws -> HelperControlExchangeOutcome
    ) -> HelperGenerationTerminationResolution {
        terminateGeneration(sessionID: sessionID, intent: intent, exchange: exchange)
    }
#endif

    private static func acceptedReply(
        from outcome: HelperControlExchangeOutcome
    ) throws -> HelperControlReply {
        switch outcome {
        case let .accepted(reply): return reply
        case let .rejected(reply): throw HelperControlError.rejected(reply.reason)
        }
    }

    private func exchangeLocked(
        _ operation: UInt32,
        sessionID: UUID,
        timeout: Double? = nil,
        powerPolicy: SessionPowerPolicy = .pluggedInOnly,
        beginReader: Int32 = -1
    ) throws -> HelperControlExchangeOutcome {
        let client = try connectedClient()
        var rawReply: OpaquePointer?
        let status = ls_xpc_client_send(
            client,
            operation,
            UUID().uuidString.lowercased(),
            sessionID.uuidString.lowercased(),
            operation == UInt32(LS_OPERATION_BEGIN.rawValue) ? powerPolicy.rawValue : 0,
            beginReader,
            timeout ?? Self.timeoutSeconds(for: operation),
            &rawReply
        )
        guard status == 0, let rawReply else {
            invalidateClientLocked()
            if ls_xpc_status_is_indeterminate(status) {
                throw HelperControlError.indeterminateTransport(status)
            }
            throw HelperControlError.transport(status)
        }
        BenchmarkProbe.record("xpc_authenticated_reply")
        BenchmarkProbe.record("xpc_identity_ns", count: Int(clamping: ls_xpc_last_identity_duration_ns()))
        defer { ls_xpc_reply_release(rawReply) }
        guard let reasonPointer = ls_xpc_reply_reason(rawReply), let sessionPointer = ls_xpc_reply_session_id(rawReply),
              let replySession = UUID(uuidString: String(cString: sessionPointer)),
              let state = HelperControlReply.State(rawValue: ls_xpc_reply_state(rawReply)),
              let power = HelperControlReply.Power(rawValue: ls_xpc_reply_power_source(rawReply))
        else { invalidateClientLocked(); throw HelperControlError.malformedReply }
        // The reason is deliberately not materialized/exposed until result,
        // operation, session, state, and expiry binding have all validated.
        let reasonLength = strnlen(reasonPointer, 97)
        guard reasonLength > 0, reasonLength <= 96 else { invalidateClientLocked(); throw HelperControlError.malformedReply }
        let result = ls_xpc_reply_result(rawReply)
        do {
            if result == 0 {
                try Self.validateSuccessfulReply(operation: operation, requestedSessionID: sessionID,
                                                 replySessionID: replySession, state: state,
                                                 expiryMonotonic: ls_xpc_reply_expiry_monotonic(rawReply))
            } else {
                try Self.validateRejectedReply(operation: operation, requestedSessionID: sessionID,
                                               replySessionID: replySession, state: state,
                                               expiryMonotonic: ls_xpc_reply_expiry_monotonic(rawReply))
            }
        } catch {
            invalidateClientLocked()
            throw error
        }
        let reason = String(cString: reasonPointer)
        let ac = ls_xpc_reply_ac_sleep_minutes(rawReply)
        let battery = ls_xpc_reply_battery_sleep_minutes(rawReply)
        let reply = HelperControlReply(reason: reason, sessionID: replySession,
                                       expiryMonotonic: ls_xpc_reply_expiry_monotonic(rawReply), state: state,
                                       power: power, sleepDisabled: ls_xpc_reply_sleep_disabled(rawReply),
                                       acSleepMinutes: ac >= 0 ? Int(ac) : nil,
                                       batterySleepMinutes: battery >= 0 ? Int(battery) : nil)
        return result == 0 ? .accepted(reply) : .rejected(reply)
    }

    static func validateSuccessfulReply(
        operation: UInt32,
        requestedSessionID: UUID,
        replySessionID: UUID,
        state: HelperControlReply.State,
        expiryMonotonic: TimeInterval
    ) throws {
        switch operation {
        case UInt32(LS_OPERATION_BEGIN.rawValue), UInt32(LS_OPERATION_RENEW.rawValue),
             UInt32(LS_OPERATION_RECONNECT.rawValue):
            guard replySessionID == requestedSessionID,
                  state == .active,
                  validActiveExpiry(expiryMonotonic)
            else { throw HelperControlError.malformedReply }
        case UInt32(LS_OPERATION_END.rawValue):
            guard replySessionID == requestedSessionID, state == .terminal, expiryMonotonic == 0 else {
                throw HelperControlError.malformedReply
            }
        case UInt32(LS_OPERATION_SNAPSHOT.rawValue):
            guard replySessionID == requestedSessionID else { throw HelperControlError.malformedReply }
            if state == .active {
                guard validActiveExpiry(expiryMonotonic) else { throw HelperControlError.malformedReply }
            } else if expiryMonotonic != 0 { throw HelperControlError.malformedReply }
        case UInt32(LS_OPERATION_RESTORE.rawValue):
            guard (state == .idle || state == .terminal || state == .recoveryRequired), expiryMonotonic == 0 else {
                throw HelperControlError.malformedReply
            }
        default:
            throw HelperControlError.malformedReply
        }
    }

    static func validateRejectedReply(
        operation: UInt32,
        requestedSessionID: UUID,
        replySessionID: UUID,
        state: HelperControlReply.State,
        expiryMonotonic: TimeInterval
    ) throws {
        guard isKnownOperation(operation) else { throw HelperControlError.malformedReply }
        if state == .active {
            // A rejected connection-mismatch/second-connection reply truthfully
            // names the *currently active* generation. The authenticated
            // bridge still binds request-id and code identity; accepting this
            // one shape avoids hiding a safety-relevant active lease.
            guard validActiveExpiry(expiryMonotonic) else { throw HelperControlError.malformedReply }
            return
        }
        // RESTORE may surface an already terminalized prior generation. Other
        // non-active rejections remain exactly request-session bound.
        if operation != UInt32(LS_OPERATION_RESTORE.rawValue), replySessionID != requestedSessionID {
            throw HelperControlError.malformedReply
        }
        guard expiryMonotonic == 0 else {
            throw HelperControlError.malformedReply
        }
    }

    static func validActiveExpiry(_ expiry: TimeInterval, now: TimeInterval = MonotonicClock.seconds()) -> Bool {
        expiry.isFinite && expiry > now && expiry <= now + maximumLeaseLifetime + replyExpirySlack
    }

    private static func isKnownOperation(_ operation: UInt32) -> Bool {
        switch operation {
        case UInt32(LS_OPERATION_BEGIN.rawValue), UInt32(LS_OPERATION_RENEW.rawValue),
             UInt32(LS_OPERATION_RECONNECT.rawValue), UInt32(LS_OPERATION_END.rawValue),
             UInt32(LS_OPERATION_SNAPSHOT.rawValue), UInt32(LS_OPERATION_RESTORE.rawValue):
            return true
        default:
            return false
        }
    }

    /// Terminal operations receive one bounded wire budget. They atomically
    /// authenticate a current-or-newer exact-peer connection and restore in
    /// the helper, so no preliminary RECONNECT or terminal retry is permitted.
    private static func timeoutSeconds(for operation: UInt32) -> Double {
        switch operation {
        case UInt32(LS_OPERATION_END.rawValue), UInt32(LS_OPERATION_RESTORE.rawValue):
            return 10
        default:
            return 5
        }
    }

#if DEBUG
    static func timeoutSecondsForTesting(operation: UInt32) -> Double {
        timeoutSeconds(for: operation)
    }
#endif

    private func invalidateClientLocked() {
        if let rawClient {
            ls_xpc_client_release(rawClient)
            self.rawClient = nil
        }
    }

    private static func installedEnrollmentText() -> String? {
        let readPolicy = BoundedFileReadPolicy(maximumBytes: EnrollmentPolicy.maximumBytes, expectedOwnerUID: 0,
                                               requireSingleLink: true, rejectGroupOrWorldWritable: true,
                                               requireNonEmpty: true, safeParentDepth: 1)
        guard case let .success(raw) = BoundedFileReader.readUTF8(path: AppPaths.rootEnrollmentPolicyPath, policy: readPolicy) else { return nil }
        return raw
    }

    static func installedEnrollmentMatchesCurrentProcess() -> Bool {
        enrollmentMatches(installedEnrollmentText(), user: getuid(),
                          runningApp: CodeIdentity.current(), helper: ReleaseHelperTrustAnchor.value)
    }

    /// A matching executable alone is insufficient after an app-only update.
    /// The root policy must enroll this exact app, owner and bundled helper.
    /// This check only controls readiness. XPC still authenticates both peers.
    static func enrollmentMatches(
        _ raw: String?, user: uid_t, runningApp: CodeIdentity?, helper: ReleaseHelperTrustAnchor.Value?
    ) -> Bool {
        guard let raw, let runningApp, let helper, user != 0,
              runningApp.identifier == AppPaths.bundleIdentifier,
              runningApp.teamIdentifier == nil, runningApp.cdhash.count == 20,
              helper.helperIdentifier == AppPaths.helperLabel else { return false }
        let expected = EnrollmentPolicy(
            ownerUID: user, profile: .manualExact, appIdentifier: runningApp.identifier,
            appCDHash: runningApp.cdhash, helperIdentifier: helper.helperIdentifier,
            helperCDHash: helper.helperCDHash, helperSHA256: helper.helperSHA256,
            helperSize: helper.helperSize, qualifiedBuild: ReleaseIdentity.qualifiedSystemBuild,
            teamIdentifier: nil
        )
        return raw == expected.storagePayload
    }

    private func connectedClient() throws -> OpaquePointer {
        if let rawClient { return rawClient }
        guard let raw = Self.installedEnrollmentText(),
              let enrollment = EnrollmentPolicy.parse(raw), enrollment.helperIdentifier == helperIdentity.identifier,
              enrollment.helperCDHash == helperIdentity.cdhash else { throw HelperControlError.unavailable }
        let expectedUID: uid_t = 0
        let policy = helperIdentity.withPolicy(expectedEUID: expectedUID, profile: enrollment.profile,
                                               teamIdentifier: enrollment.teamIdentifier)
        guard let policy else { throw HelperControlError.unavailable }
        defer { ls_identity_policy_release(policy) }
        guard let client = ls_xpc_client_create(AppPaths.helperMachService, policy) else { throw HelperControlError.unavailable }
        rawClient = client
        return client
    }

    private static let zeroUUID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
    private static var isXCTestRuntime: Bool {
        let process = ProcessInfo.processInfo
        let executable = process.arguments.first ?? ""
        return executable.contains(".xctest") || executable.hasSuffix("/xctest")
            || process.environment["XCTestConfigurationFilePath"] != nil
            || process.environment["XCTestBundlePath"] != nil
    }
}

struct CodeIdentity: Equatable, Sendable {
    let identifier: String
    let cdhash: Data
    let teamIdentifier: String?

    static func current() -> CodeIdentity? { copy(ls_copy_current_code_identity()) }
    static func staticCode(at path: String) -> CodeIdentity? { copy(ls_copy_static_code_identity(path)) }

    private static func copy(_ raw: OpaquePointer?) -> CodeIdentity? {
        guard let raw else { return nil }
        defer { ls_code_identity_release(raw) }
        guard let identifier = ls_code_identity_identifier(raw), let bytes = ls_code_identity_cdhash(raw) else { return nil }
        let count = ls_code_identity_cdhash_length(raw)
        guard count == 20 else { return nil }
        let team = ls_code_identity_team_identifier(raw).flatMap { pointer -> String? in
            let value = String(cString: pointer); return value.isEmpty ? nil : value
        }
        return CodeIdentity(identifier: String(cString: identifier), cdhash: Data(bytes: bytes, count: count), teamIdentifier: team)
    }

    func withPolicy(expectedEUID: uid_t, profile: EnrollmentProfile, teamIdentifier enrolledTeam: String?) -> OpaquePointer? {
        cdhash.withUnsafeBytes { buffer in
            if profile == .developerIDExact, let enrolledTeam, enrolledTeam == teamIdentifier {
                return enrolledTeam.withCString { team in
                    ls_identity_policy_create(identifier, buffer.bindMemory(to: UInt8.self).baseAddress, cdhash.count,
                                              expectedEUID, LS_IDENTITY_DEVELOPER_ID_EXACT, team)
                }
            }
            guard profile == .manualExact, enrolledTeam == nil else { return nil }
            return ls_identity_policy_create(identifier, buffer.bindMemory(to: UInt8.self).baseAddress, cdhash.count,
                                             expectedEUID, LS_IDENTITY_MANUAL_EXACT, nil)
        }
    }
}
