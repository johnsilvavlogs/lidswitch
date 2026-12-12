import Darwin
import Foundation
import LidSwitchCore
import LidSwitchXPCBridge
import XCTest
@testable import LidSwitch

private final class HeartbeatLivenessBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ value: Value) { storage = value }

    func read<T>(_ body: (Value) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(storage)
    }

    func mutate(_ body: (inout Value) -> Void) {
        lock.lock()
        body(&storage)
        lock.unlock()
    }
}

private func heartbeatRawClient() -> RawHelperControlClient {
    RawHelperControlClient(
        helperIdentity: CodeIdentity(
            identifier: "com.johnsilva.lidswitch.fixture",
            cdhash: Data(repeating: 0, count: 20),
            teamIdentifier: nil
        )
    )
}

private func heartbeatRawReply(
    reason: String,
    sessionID: UUID,
    expiry: TimeInterval = 30,
    state: HelperControlReply.State = .active
) -> HelperControlReply {
    HelperControlReply(
        reason: reason,
        sessionID: sessionID,
        expiryMonotonic: expiry,
        state: state,
        power: .ac,
        sleepDisabled: state == .active,
        acSleepMinutes: state == .active ? 0 : 5
    )
}

final class HeartbeatLivenessFixtureTests: XCTestCase {
    func testTimerStopsAtTheRenewalBoundaryWithNoMainQueueDelivery() throws {
        let root = try TestSandbox.makeDirectory(label: "heartbeat-user-deadline").url
        let session = UUID()
        let clock = HeartbeatLivenessBox<TimeInterval>(0)
        let base = ContinuousClock().now
        let elapsed = HeartbeatLivenessBox<Duration>(.zero)
        let limit = SessionAutoStop(clock: .init(
            now: { base.advanced(by: elapsed.read { $0 }) },
            sleepUntil: { _ in XCTFail("No alarm delivery in this scenario") }
        ))
        let events = HeartbeatLivenessBox([String]())
        let coordinator = SessionHeartbeatCoordinator(
            observationInterval: 3_600, monotonicNow: { clock.read { $0 } },
            observe: { _ in .init(power: .ac, authority: .verified, helperStatus: nil) },
            renew: { _, _, commit in
                events.mutate { $0.append("prepare") }
                elapsed.mutate { $0 = .seconds(60) }
                if commit() { events.mutate { $0.append("wire") } }
                throw HelperControlError.unavailable
            },
            revoke: { XCTFail("A timer uses one exact END") },
            endRemote: { id, reason in
                XCTAssertEqual(id, session)
                events.mutate { $0.append(reason) }
            },
            diagnostics: SessionDiagnosticStore(file: root.appendingPathComponent("history.json")),
            onAcknowledged: { _ in },
            onEnded: { _, _ in events.mutate { $0.append("ended") } }
        )
        coordinator.start(sessionID: session, initialLeaseExpiresMonotonic: 30,
                          initiallyAcknowledged: true, timeLimit: limit)
        XCTAssertTrue(limit.replace(with: .init(deadline: base.advanced(by: .seconds(60)))))
        clock.mutate { $0 = 8 }
        coordinator.evaluateForTesting()
        coordinator.evaluateForTesting()
        XCTAssertFalse(limit.replace(with: nil))
        XCTAssertTrue(coordinator.stop(reason: "user-end"))
        XCTAssertEqual(events.read { $0 }, ["prepare", "user-end", "ended"])
        let window = HelperBeginWindow(timeLimit: limit)
        XCTAssertThrowsError(try window.withAttempt { _ in XCTFail("Late BEGIN must not reach the wire") }) {
            XCTAssertTrue($0 is HelperBeginWindow.WithdrawnBeforeSend)
        }
    }

    func testFreshRestartHintRebindsOnceWithoutChangingRenewalCadence() throws {
        let root = try TestSandbox.makeDirectory(label: "heartbeat-rebind").url
        let session = UUID(), client = heartbeatRawClient()
        let base = MonotonicClock.seconds()
        let boot = try XCTUnwrap(BootIdentity.current())
        let hint = HelperStatusRecord(state: "active", reason: "reconnect-pending", sessionID: session,
                                      updatedAt: Date(), bootID: boot, updatedMonotonic: base)
        let clock = HeartbeatLivenessBox(base)
        let observed = HeartbeatLivenessBox<HelperStatusRecord?>(nil)
        let wire = HeartbeatLivenessBox([UInt32]())
        XCTAssertThrowsError(try client.reconnectAfterRestartForTesting(sessionID: session) { _, _ in
            XCTFail("Unowned sessions cannot create a binding")
            throw HelperControlError.unavailable
        })
        _ = try client.resolveBeginWithTransportStateForTesting(sessionID: session) { operation, id in
            XCTAssertEqual(operation, UInt32(LS_OPERATION_BEGIN.rawValue))
            return .accepted(heartbeatRawReply(reason: "verified", sessionID: id, expiry: base + 30))
        }
        let coordinator = SessionHeartbeatCoordinator(
            observationInterval: 3_600, monotonicNow: { clock.read { $0 } },
            observe: { _ in .init(power: .ac, authority: .verified, helperStatus: observed.read { $0 }) },
            renew: { id, mode, commit in
                guard commit() else { throw HelperControlError.unavailable }
                XCTAssertEqual(id, session)
                if mode == .rebindAfterRestart {
                    let advance = try client.reconnectAfterRestartForTesting(sessionID: id) { operation, boundID in
                        XCTAssertEqual(boundID, session)
                        wire.mutate { $0.append(operation) }
                        return .accepted(heartbeatRawReply(reason: "reconnected", sessionID: boundID, expiry: base + 30))
                    }
                    XCTAssertEqual(advance, .reconnected(originalExpiryMonotonic: base + 30))
                    return .reconnected(originalExpiryMonotonic: base + 30)
                }
                XCTAssertEqual(mode, .recoverTransportOnce)
                _ = try client.renewForTesting(sessionID: id) { operation, boundID in
                    XCTAssertEqual(boundID, session)
                    wire.mutate { $0.append(operation) }
                    return .accepted(heartbeatRawReply(reason: "verified", sessionID: boundID, expiry: base + 38))
                }
                return .renewed(expiryMonotonic: base + 38)
            }, revoke: {}, diagnostics: SessionDiagnosticStore(file: root.appendingPathComponent("history.json")),
            onAcknowledged: { _ in }, onEnded: { _, _ in XCTFail("Rebind must not end the session") }
        )
        coordinator.start(sessionID: session, initialLeaseExpiresMonotonic: base + 30, initiallyAcknowledged: true)
        defer { coordinator.stop(reason: "finished") }
        for invalid in [
            HelperStatusRecord(state: "active", reason: hint.reason, sessionID: UUID(), updatedAt: Date(),
                               bootID: boot, updatedMonotonic: base),
            HelperStatusRecord(state: "active", reason: hint.reason, sessionID: session, updatedAt: Date(),
                               bootID: "prior-boot", updatedMonotonic: base),
            HelperStatusRecord(state: "active", reason: hint.reason, sessionID: session, updatedAt: Date(),
                               bootID: boot, updatedMonotonic: base - 20)
        ] {
            observed.mutate { $0 = invalid }
            coordinator.evaluateForTesting()
        }
        XCTAssertTrue(wire.read { $0.isEmpty })
        observed.mutate { $0 = hint }
        for t in [0.1, 0.2, 7.9] {
            clock.mutate { $0 = base + t }
            coordinator.evaluateForTesting()
            XCTAssertEqual(wire.read { $0 }, [UInt32(LS_OPERATION_RECONNECT.rawValue)])
        }
        clock.mutate { $0 = base + 8 }
        coordinator.evaluateForTesting()
        XCTAssertEqual(wire.read { $0 }, [UInt32(LS_OPERATION_RECONNECT.rawValue), UInt32(LS_OPERATION_RENEW.rawValue)])
    }

    func testEarlyRebindCannotExtendHardDeadlineOrCommitAfterHintIsReplaced() throws {
        for replaced in [false, true] {
            let root = try TestSandbox.makeDirectory(label: "heartbeat-hint-boundary").url
            let session = UUID(), base = MonotonicClock.seconds()
            let hint = HelperStatusRecord(state: "active", reason: "reconnect-pending", sessionID: session,
                                          updatedAt: Date(), bootID: try XCTUnwrap(BootIdentity.current()),
                                          updatedMonotonic: base)
            let clock = HeartbeatLivenessBox(base)
            let current = HeartbeatLivenessBox<HelperStatusRecord?>(hint)
            let ended = HeartbeatLivenessBox([String]())
            let attempts = HeartbeatLivenessBox(0)
            let coordinator = SessionHeartbeatCoordinator(
                observationInterval: 3_600, monotonicNow: { clock.read { $0 } },
                observe: { _ in .init(power: .ac, authority: .verified, helperStatus: current.read { $0 }) },
                renew: { _, mode, commit in
                    attempts.mutate { $0 += 1 }
                    XCTAssertEqual(mode, .rebindAfterRestart)
                    if replaced { current.mutate { $0 = nil } }
                    XCTAssertEqual(commit(), !replaced)
                    if replaced { throw HelperControlError.unavailable }
                    return .reconnected(originalExpiryMonotonic: base + 30)
                }, revoke: { XCTFail("Expiry must not issue a late restore") },
                diagnostics: SessionDiagnosticStore(file: root.appendingPathComponent("history.json")),
                onAcknowledged: { _ in }, onEnded: { _, reason in ended.mutate { $0.append(reason) } }
            )
            coordinator.start(sessionID: session, initialLeaseExpiresMonotonic: base + 4, initiallyAcknowledged: true)
            for t in [0.1, 1.5, 4.0] {
                clock.mutate { $0 = base + t }
                coordinator.evaluateForTesting()
            }
            XCTAssertEqual(attempts.read { $0 }, 1)
            XCTAssertEqual(ended.read { $0 }, ["lease-expired-before-renewal"])
        }
    }

    func testEventDrivenHeartbeatObservesPowerHintsAndAtomicTerminalReplacementBeforeTimer() throws {
        let root = try TestSandbox.makeDirectory(label: "heartbeat-events").url
        let statusFile = root.appendingPathComponent("helper-status")
        let sessionID = UUID()
        let fixtureNow = Date(timeIntervalSince1970: 10_000)
        try writeProjection("active", reason: "verified", sessionID: sessionID, at: fixtureNow, to: statusFile)

        let observed = DispatchSemaphore(value: 0)
        let terminal = DispatchSemaphore(value: 0)
        let source = HeartbeatLivenessBox<SessionHeartbeatObservation.Power>(.ac)
        let restores = HeartbeatLivenessBox(0)
        let reasons = HeartbeatLivenessBox([String]())
        let coordinator = SessionHeartbeatCoordinator(
            observationInterval: 3_600,
            eventDrivenStatusPath: statusFile.path,
            eventDrivenStatusOwner: getuid(),
            now: { fixtureNow },
            monotonicNow: { 0 },
            observe: { _ in
                let power = source.read { $0 }
                let status = PowerInspector.helperStatus(path: statusFile.path, expectedOwnerUID: getuid())
                observed.signal()
                return SessionHeartbeatObservation(
                    power: power, authority: power == .unknown ? .indeterminate : .verified, helperStatus: status
                )
            },
            renew: { _, _, _ in XCTFail("No renewal is due"); return .renewed(expiryMonotonic: 40) },
            revoke: { restores.mutate { $0 += 1 } },
            diagnostics: SessionDiagnosticStore(file: root.appendingPathComponent("history.json")),
            onAcknowledged: { _ in },
            onEnded: { _, reason in
                reasons.mutate { $0.append(reason) }
                terminal.signal()
            }
        )
        coordinator.start(sessionID: sessionID, initialLeaseExpiresMonotonic: 30,
                          initiallyAcknowledged: true, eventDrivenObservation: true)
        XCTAssertEqual(observed.wait(timeout: .now() + 2), .success, "start queues an immediate probe")
        XCTAssertEqual(observed.wait(timeout: .now() + 2), .success, "watch registration closes its initial sampling gap")
        XCTAssertEqual(coordinator.observationDeadlineForTesting, 8)

        source.mutate { $0 = .unknown }
        coordinator.requestObservation()
        XCTAssertEqual(observed.wait(timeout: .now() + 2), .success)
        XCTAssertNil(coordinator.observationDeadlineForTesting, "indeterminate power restores polling")
        source.mutate { $0 = .ac }
        coordinator.requestObservation()
        XCTAssertEqual(observed.wait(timeout: .now() + 2), .success)
        XCTAssertEqual(coordinator.observationDeadlineForTesting, 8)

        try writeProjection("terminal", reason: "ac-disconnect", sessionID: sessionID, at: fixtureNow, to: statusFile)
        XCTAssertEqual(terminal.wait(timeout: .now() + 2), .success, "atomic replacement wakes the existing vnode watcher")
        XCTAssertTrue(coordinator.stop(reason: "user-end"))
        coordinator.requestObservation()
        XCTAssertNil(coordinator.observationDeadlineForTesting)
        XCTAssertEqual(restores.read { $0 }, 1)
        XCTAssertEqual(reasons.read { $0 }, ["helper-terminal-ac-disconnect"])
    }

    func testEventDrivenHeartbeatRetriesByPollingAndReportsProjectionLossOnce() throws {
        let root = try TestSandbox.makeDirectory(label: "heartbeat-event-fallback").url
        let statusFile = root.appendingPathComponent("helper-status")
        let sessionID = UUID()
        let fixtureNow = Date(timeIntervalSince1970: 10_000)
        let clock = HeartbeatLivenessBox<TimeInterval>(0)
        let observed = DispatchSemaphore(value: 0)
        let renewed = HeartbeatLivenessBox(0)
        let lostProjections = HeartbeatLivenessBox([UUID]())
        try writeProjection("active", reason: "verified", sessionID: sessionID, at: fixtureNow, to: statusFile)
        let coordinator = SessionHeartbeatCoordinator(
            eventDrivenStatusPath: statusFile.path,
            eventDrivenStatusOwner: getuid(),
            now: { fixtureNow.addingTimeInterval(clock.read { $0 }) },
            monotonicNow: { clock.read { $0 } },
            observe: { _ in
                let status = PowerInspector.helperStatus(path: statusFile.path, expectedOwnerUID: getuid())
                observed.signal()
                return SessionHeartbeatObservation(power: .ac, authority: .verified, helperStatus: status)
            },
            renew: { _, _, commit in
                XCTAssertTrue(commit())
                renewed.mutate { $0 += 1 }
                if renewed.read({ $0 }) == 1 { return .indeterminateNoAdvance(reason: "native-state-indeterminate") }
                return .renewed(expiryMonotonic: 39)
            },
            revoke: {},
            diagnostics: SessionDiagnosticStore(file: root.appendingPathComponent("history.json")),
            onProjectionUnavailable: { id in lostProjections.mutate { $0.append(id) } },
            onAcknowledged: { _ in },
            onEnded: { _, _ in XCTFail("Projection loss cannot end helper authority") }
        )
        coordinator.start(sessionID: sessionID, initialLeaseExpiresMonotonic: 30,
                          initiallyAcknowledged: true, eventDrivenObservation: true)
        for _ in 0..<2 { XCTAssertEqual(observed.wait(timeout: .now() + 2), .success) }
        XCTAssertEqual(coordinator.observationDeadlineForTesting, 8)

        clock.mutate { $0 = 8 }
        coordinator.evaluateForTesting()
        XCTAssertEqual(renewed.read { $0 }, 1)
        XCTAssertNil(coordinator.observationDeadlineForTesting, "no-advance retries return to polling even with a fresh projection")

        clock.mutate { $0 = 9 }
        coordinator.evaluateForTesting()
        XCTAssertEqual(renewed.read { $0 }, 2)
        XCTAssertEqual(coordinator.observationDeadlineForTesting, 12, "projection freshness expires before the next renewal")

        clock.mutate { $0 = 13 }
        coordinator.evaluateForTesting()
        coordinator.evaluateForTesting()
        XCTAssertNil(coordinator.observationDeadlineForTesting)
        XCTAssertEqual(lostProjections.read { $0 }, [sessionID])
        XCTAssertEqual(renewed.read { $0 }, 2)
        XCTAssertTrue(coordinator.stop(reason: "user-end"))
    }

    func testEventDrivenWatchRequiresSafeLeafAndExpectedOwner() throws {
        let root = try TestSandbox.makeDirectory(label: "heartbeat-event-unsafe-leaf").url
        let validFile = root.appendingPathComponent("verified-status")
        let writableFile = root.appendingPathComponent("writable-status")
        let symlink = root.appendingPathComponent("linked-status")
        let fixtureNow = Date(timeIntervalSince1970: 10_000)
        let sessionID = UUID()
        for file in [validFile, writableFile] {
            try writeProjection("active", reason: "verified", sessionID: sessionID, at: fixtureNow, to: file)
        }
        XCTAssertEqual(chmod(writableFile.path, 0o666), 0)
        XCTAssertEqual(Darwin.symlink(validFile.path, symlink.path), 0)
        let wrongOwner: uid_t = getuid() == 0 ? 501 : 0
        for (file, owner) in [(validFile, wrongOwner), (writableFile, getuid()), (symlink, getuid())] {
            let observed = DispatchSemaphore(value: 0)
            let coordinator = SessionHeartbeatCoordinator(
                observationInterval: 3_600,
                eventDrivenStatusPath: file.path,
                eventDrivenStatusOwner: owner,
                now: { fixtureNow },
                monotonicNow: { 0 },
                observe: { _ in
                    observed.signal()
                    return SessionHeartbeatObservation(
                        power: .ac, authority: .verified,
                        helperStatus: .init(state: "active", reason: "verified", sessionID: sessionID, updatedAt: fixtureNow)
                    )
                },
                renew: { _, _, _ in .renewed(expiryMonotonic: 38) },
                revoke: {},
                diagnostics: SessionDiagnosticStore(file: root.appendingPathComponent("history-\(UUID().uuidString).json")),
                onAcknowledged: { _ in },
                onEnded: { _, _ in }
            )
            coordinator.start(sessionID: sessionID, initialLeaseExpiresMonotonic: 30,
                              initiallyAcknowledged: true, eventDrivenObservation: true)
            XCTAssertEqual(observed.wait(timeout: .now() + 2), .success)
            XCTAssertNil(coordinator.observationDeadlineForTesting, file.lastPathComponent)
            XCTAssertTrue(coordinator.stop(reason: "user-end"))
        }
    }

    private func writeProjection(_ state: String, reason: String, sessionID: UUID, at time: Date, to file: URL) throws {
        let projection = "state=\(state)\nreason=\(reason)\nsession=\(sessionID)\nupdated=\(time.timeIntervalSince1970)\n"
        try Data(projection.utf8).write(to: file, options: .atomic)
    }

    func testClosedNoAdvanceReasonMapperNeverClassifiesNativeIndeterminacyAsRenewed() {
        let sessionID = UUID()
        func reply(reason: String) -> HelperControlReply {
            HelperControlReply(
                reason: reason,
                sessionID: sessionID,
                expiryMonotonic: 30,
                state: .active,
                power: .unknown,
                sleepDisabled: true,
                acSleepMinutes: 0
            )
        }

        XCTAssertEqual(
            RawHelperControlClient.classifyRenewalReplyForTesting(reply(reason: "native-state-indeterminate")),
            .indeterminateNoAdvance(reason: "native-state-indeterminate")
        )
        XCTAssertEqual(
            RawHelperControlClient.classifyRenewalReplyForTesting(reply(reason: "power-source-unconfirmed")),
            .indeterminateNoAdvance(reason: "power-source-unconfirmed")
        )
        XCTAssertEqual(
            RawHelperControlClient.classifyRenewalReplyForTesting(reply(reason: "verified")),
            .renewed(expiryMonotonic: 30)
        )
    }

    func testRawRecoveryDefersReconnectUntilLaterCycleWithoutBegin() throws {
        let client = heartbeatRawClient()
        let sessionID = UUID()
        var firstCycle: [UInt32] = []
        XCTAssertThrowsError(try client.renewForTesting(sessionID: sessionID) { operation, requested in
            XCTAssertEqual(requested, sessionID)
            firstCycle.append(operation)
            XCTAssertEqual(operation, UInt32(LS_OPERATION_RENEW.rawValue))
            throw HelperControlError.indeterminateTransport(11)
        }) { error in
            XCTAssertEqual(error as? HelperControlError, .indeterminateTransport(11))
        }
        XCTAssertEqual(firstCycle, [UInt32(LS_OPERATION_RENEW.rawValue)])

        var reconnectCycle: [UInt32] = []
        XCTAssertEqual(
            try client.renewForTesting(sessionID: sessionID) { operation, requested in
                XCTAssertEqual(requested, sessionID)
                reconnectCycle.append(operation)
                XCTAssertEqual(operation, UInt32(LS_OPERATION_RECONNECT.rawValue))
                return .accepted(heartbeatRawReply(reason: "reconnected", sessionID: sessionID))
            },
            .reconnected(originalExpiryMonotonic: 30)
        )
        XCTAssertEqual(reconnectCycle, [UInt32(LS_OPERATION_RECONNECT.rawValue)])

        var directAfterReconnect: [UInt32] = []
        XCTAssertThrowsError(try client.renewDirectForTesting(sessionID: sessionID) { operation, requested in
            XCTAssertEqual(requested, sessionID)
            directAfterReconnect.append(operation)
            XCTAssertEqual(operation, UInt32(LS_OPERATION_RENEW.rawValue))
            throw HelperControlError.indeterminateTransport(12)
        })
        XCTAssertEqual(directAfterReconnect, [UInt32(LS_OPERATION_RENEW.rawValue)])

        var nextCycle: [UInt32] = []
        let rebound = try client.renewForTesting(sessionID: sessionID) { operation, requested in
            XCTAssertEqual(requested, sessionID)
            nextCycle.append(operation)
            XCTAssertEqual(operation, UInt32(LS_OPERATION_RECONNECT.rawValue), "recovery marker must reconnect before another RENEW")
            return .accepted(heartbeatRawReply(reason: "reconnected", sessionID: sessionID))
        }
        XCTAssertEqual(rebound, .reconnected(originalExpiryMonotonic: 30))
        var finalDirect: [UInt32] = []
        XCTAssertEqual(
            try client.renewDirectForTesting(sessionID: sessionID) { operation, requested in
                XCTAssertEqual(requested, sessionID)
                finalDirect.append(operation)
                XCTAssertEqual(operation, UInt32(LS_OPERATION_RENEW.rawValue))
                return .accepted(heartbeatRawReply(reason: "verified", sessionID: sessionID, expiry: 38))
            },
            .renewed(expiryMonotonic: 38)
        )
        XCTAssertEqual(nextCycle, [UInt32(LS_OPERATION_RECONNECT.rawValue)])
        XCTAssertEqual(finalDirect, [UInt32(LS_OPERATION_RENEW.rawValue)])
        XCTAssertFalse((firstCycle + reconnectCycle + directAfterReconnect + nextCycle + finalDirect).contains(UInt32(LS_OPERATION_BEGIN.rawValue)))
    }

    func testRawReconnectNoAdvanceRetainsExactUnboundMarkerForNextTick() throws {
        let client = heartbeatRawClient()
        let sessionID = UUID()
        var firstCycle: [UInt32] = []
        XCTAssertThrowsError(try client.renewForTesting(sessionID: sessionID) { operation, requested in
            XCTAssertEqual(requested, sessionID)
            firstCycle.append(operation)
            XCTAssertEqual(operation, UInt32(LS_OPERATION_RENEW.rawValue))
            throw HelperControlError.indeterminateTransport(21)
        })
        XCTAssertEqual(firstCycle, [UInt32(LS_OPERATION_RENEW.rawValue)])

        var unboundReconnectCycle: [UInt32] = []
        XCTAssertEqual(
            try client.renewForTesting(sessionID: sessionID) { operation, requested in
                XCTAssertEqual(requested, sessionID)
                unboundReconnectCycle.append(operation)
                XCTAssertEqual(operation, UInt32(LS_OPERATION_RECONNECT.rawValue), "unbound reconnect must not dead-end at connection-mismatch")
                return .accepted(heartbeatRawReply(reason: "native-state-indeterminate", sessionID: sessionID))
            },
            .reconnectedButUnbound(reason: "native-state-indeterminate")
        )
        XCTAssertEqual(unboundReconnectCycle, [UInt32(LS_OPERATION_RECONNECT.rawValue)])

        var nextCycle: [UInt32] = []
        XCTAssertEqual(
            try client.renewForTesting(sessionID: sessionID) { operation, requested in
                XCTAssertEqual(requested, sessionID)
                nextCycle.append(operation)
                XCTAssertEqual(operation, UInt32(LS_OPERATION_RECONNECT.rawValue), "unbound reconnect must retry RECONNECT before RENEW")
                return .accepted(heartbeatRawReply(reason: "reconnected", sessionID: sessionID))
            },
            .reconnected(originalExpiryMonotonic: 30)
        )
        XCTAssertEqual(nextCycle, [UInt32(LS_OPERATION_RECONNECT.rawValue)])
        XCTAssertFalse((firstCycle + unboundReconnectCycle + nextCycle).contains(UInt32(LS_OPERATION_BEGIN.rawValue)))
    }

    func testKnownExactActiveConnectionMismatchDefersRebindUntilNextNormalCycle() throws {
        let client = heartbeatRawClient()
        let sessionID = UUID()
        let begin = heartbeatRawReply(reason: "verified", sessionID: sessionID)
        XCTAssertEqual(try client.resolveBeginWithTransportStateForTesting(sessionID: sessionID) { operation, requested in
            XCTAssertEqual(operation, UInt32(LS_OPERATION_BEGIN.rawValue))
            XCTAssertEqual(requested, sessionID)
            return .accepted(begin)
        }, .issued(begin))

        XCTAssertThrowsError(try client.renewDirectForTesting(sessionID: sessionID) { operation, requested in
            XCTAssertEqual(operation, UInt32(LS_OPERATION_RENEW.rawValue))
            XCTAssertEqual(requested, sessionID)
            return .rejected(heartbeatRawReply(reason: "connection-mismatch", sessionID: sessionID))
        }) { XCTAssertEqual($0 as? HelperControlError, .rejected("connection-mismatch")) }

        let guarded = try client.renewDirectForTesting(sessionID: sessionID) { _, _ in
            XCTFail("direct-only recovery cannot issue another wire request")
            throw HelperControlError.unavailable
        }
        XCTAssertEqual(guarded, .reconnectedButUnbound(reason: "reconnect-required"))

        var recovery: [UInt32] = []
        let rebound = try client.renewForTesting(sessionID: sessionID) { operation, requested in
            recovery.append(operation)
            XCTAssertEqual(requested, sessionID)
            return .accepted(heartbeatRawReply(reason: "reconnected", sessionID: sessionID))
        }
        XCTAssertEqual(recovery, [UInt32(LS_OPERATION_RECONNECT.rawValue)])
        XCTAssertEqual(rebound, .reconnected(originalExpiryMonotonic: 30))

        let renewed = try client.renewDirectForTesting(sessionID: sessionID) { operation, requested in
            XCTAssertEqual(operation, UInt32(LS_OPERATION_RENEW.rawValue))
            XCTAssertEqual(requested, sessionID)
            return .accepted(heartbeatRawReply(reason: "verified", sessionID: sessionID, expiry: 38))
        }
        XCTAssertEqual(renewed, .renewed(expiryMonotonic: 38))
    }

    func testRenewalRejectionsDoNotRebindUnknownForeignOrTerminalGenerations() throws {
        let sessionID = UUID()
        let cases: [(Bool, HelperControlExchangeOutcome?)] = [
            (false, .rejected(heartbeatRawReply(reason: "connection-mismatch", sessionID: sessionID))),
            (true, .rejected(heartbeatRawReply(reason: "connection-mismatch", sessionID: UUID()))),
            (true, .rejected(heartbeatRawReply(reason: "connection-mismatch", sessionID: sessionID, expiry: 0, state: .terminal))),
            (true, .rejected(heartbeatRawReply(reason: "root-state-lock-unavailable", sessionID: sessionID))),
            (true, nil),
        ]
        for (knownBound, outcome) in cases {
            let client = heartbeatRawClient()
            if knownBound {
                _ = try client.resolveBeginWithTransportStateForTesting(sessionID: sessionID) { _, _ in
                    .accepted(heartbeatRawReply(reason: "verified", sessionID: sessionID))
                }
            }
            XCTAssertThrowsError(try client.renewForTesting(sessionID: sessionID) { operation, _ in
                XCTAssertEqual(operation, UInt32(LS_OPERATION_RENEW.rawValue))
                guard let outcome else { throw HelperControlError.malformedReply }
                return outcome
            })
            var nextCycle: [UInt32] = []
            _ = try client.renewForTesting(sessionID: sessionID) { operation, _ in
                nextCycle.append(operation)
                return .accepted(heartbeatRawReply(reason: "verified", sessionID: sessionID, expiry: 38))
            }
            XCTAssertEqual(nextCycle, [UInt32(LS_OPERATION_RENEW.rawValue)])
        }
    }

    func testCoordinatorAndRawClientDeferReconnectAcrossLogicalCycles() throws {
        let root = try TestSandbox.makeDirectory(label: "heartbeat-raw-cycle-boundary").url
        let client = heartbeatRawClient()
        let sessionID = UUID()
        let clock = HeartbeatLivenessBox<TimeInterval>(0)
        let logicalCycle = HeartbeatLivenessBox(0)
        let wireOperations = HeartbeatLivenessBox([UInt32]())
        let requestedSessions = HeartbeatLivenessBox([UUID]())
        let commitPermissions = HeartbeatLivenessBox([Bool]())
        let renewalModes = HeartbeatLivenessBox([SessionHeartbeatRenewalMode]())
        let restores = HeartbeatLivenessBox(0)
        let ended = HeartbeatLivenessBox([String]())
        let coordinator = SessionHeartbeatCoordinator(
            observationInterval: 1,
            renewalInterval: 8,
            monotonicNow: { clock.read { $0 } },
            observe: { _ in
                SessionHeartbeatObservation(power: .ac, authority: .verified, helperStatus: nil)
            },
            renew: { requestedSessionID, mode, commitGuard -> SessionHeartbeatAdvance in
                requestedSessions.mutate { $0.append(requestedSessionID) }
                commitPermissions.mutate { $0.append(commitGuard()) }
                renewalModes.mutate { $0.append(mode) }
                let cycle = logicalCycle.read { $0 }
                let exchange: (UInt32, UUID) throws -> HelperControlExchangeOutcome = { operation, requested in
                    requestedSessions.mutate { $0.append(requested) }
                    wireOperations.mutate { $0.append(operation) }
                    if cycle == 1, mode == .recoverTransportOnce {
                        throw HelperControlError.indeterminateTransport(51)
                    }
                    if (cycle == 2 || cycle == 3), mode == .recoverTransportOnce {
                        return .accepted(heartbeatRawReply(reason: "reconnected", sessionID: sessionID))
                    }
                    if cycle == 2, mode == .directOnly {
                        throw HelperControlError.indeterminateTransport(52)
                    }
                    if cycle == 3, mode == .directOnly {
                        return .accepted(heartbeatRawReply(reason: "verified", sessionID: sessionID, expiry: 38))
                    }
                    throw HelperControlError.rejected("unexpected-heartbeat-wire-operation")
                }
                let advance: HelperLeaseAdvance
                switch mode {
                case .rebindAfterRestart:
                    XCTFail("No restart hint was observed")
                    throw HelperControlError.unavailable
                case .recoverTransportOnce:
                    advance = try client.renewForTesting(sessionID: requestedSessionID, exchange: exchange)
                case .directOnly:
                    advance = try client.renewDirectForTesting(sessionID: requestedSessionID, exchange: exchange)
                }
                switch advance {
                case let .renewed(expiryMonotonic):
                    return .renewed(expiryMonotonic: expiryMonotonic)
                case let .reconnected(originalExpiryMonotonic):
                    return .reconnected(originalExpiryMonotonic: originalExpiryMonotonic)
                case let .reconnectedButUnbound(reason):
                    return .reconnectedButUnbound(reason: reason)
                case let .indeterminateNoAdvance(reason):
                    return .indeterminateNoAdvance(reason: reason)
                }
            },
            revoke: { restores.mutate { $0 += 1 } },
            diagnostics: SessionDiagnosticStore(file: root.appendingPathComponent("history.json")),
            onAcknowledged: { _ in },
            onEnded: { _, reason in ended.mutate { $0.append(reason) } }
        )
        coordinator.start(sessionID: sessionID, initialLeaseExpiresMonotonic: 30, initiallyAcknowledged: true)

        logicalCycle.mutate { $0 = 1 }
        clock.mutate { $0 = 8 }
        coordinator.evaluateForTesting()
        XCTAssertEqual(wireOperations.read { $0 }, [UInt32(LS_OPERATION_RENEW.rawValue)])

        logicalCycle.mutate { $0 = 2 }
        clock.mutate { $0 = 9 }
        coordinator.evaluateForTesting()
        XCTAssertEqual(
            wireOperations.read { $0 },
            [UInt32(LS_OPERATION_RENEW.rawValue), UInt32(LS_OPERATION_RECONNECT.rawValue), UInt32(LS_OPERATION_RENEW.rawValue)]
        )

        logicalCycle.mutate { $0 = 3 }
        clock.mutate { $0 = 10 }
        coordinator.evaluateForTesting()
        XCTAssertEqual(
            wireOperations.read { $0 },
            [
                UInt32(LS_OPERATION_RENEW.rawValue),
                UInt32(LS_OPERATION_RECONNECT.rawValue), UInt32(LS_OPERATION_RENEW.rawValue),
                UInt32(LS_OPERATION_RECONNECT.rawValue), UInt32(LS_OPERATION_RENEW.rawValue),
            ]
        )
        XCTAssertEqual(
            renewalModes.read { $0 },
            [.recoverTransportOnce, .recoverTransportOnce, .directOnly, .recoverTransportOnce, .directOnly]
        )
        XCTAssertEqual(restores.read { $0 }, 0)
        XCTAssertTrue(ended.read { $0 }.isEmpty)
        XCTAssertTrue(requestedSessions.read { $0.allSatisfy { $0 == sessionID } })
        XCTAssertTrue(commitPermissions.read { $0.allSatisfy { $0 } })
        XCTAssertFalse(wireOperations.read { $0 }.contains(UInt32(LS_OPERATION_BEGIN.rawValue)))
    }

    func testRawTransportMarkersAreSessionBoundAndTerminalClearingIsExact() throws {
        let client = heartbeatRawClient()
        let sessionA = UUID()
        let sessionB = UUID()

        XCTAssertThrowsError(try client.renewDirectForTesting(sessionID: sessionA) { operation, _ in
            XCTAssertEqual(operation, UInt32(LS_OPERATION_RENEW.rawValue))
            throw HelperControlError.indeterminateTransport(31)
        })

        var beginB: [UInt32] = []
        XCTAssertEqual(
            try client.resolveBeginWithTransportStateForTesting(sessionID: sessionB) { operation, requested in
                XCTAssertEqual(requested, sessionB)
                beginB.append(operation)
                XCTAssertEqual(operation, UInt32(LS_OPERATION_BEGIN.rawValue))
                return .accepted(heartbeatRawReply(reason: "verified", sessionID: sessionB))
            },
            .issued(heartbeatRawReply(reason: "verified", sessionID: sessionB))
        )
        var renewB: [UInt32] = []
        _ = try client.renewDirectForTesting(sessionID: sessionB) { operation, requested in
            XCTAssertEqual(requested, sessionB)
            renewB.append(operation)
            return .accepted(heartbeatRawReply(reason: "verified", sessionID: sessionB, expiry: 38))
        }
        XCTAssertEqual(beginB + renewB, [UInt32(LS_OPERATION_BEGIN.rawValue), UInt32(LS_OPERATION_RENEW.rawValue)])

        var terminalA: [UInt32] = []
        let terminalResolution = client.terminateGenerationWithTransportStateForTesting(sessionID: sessionA, intent: .end) { operation, requested in
            terminalA.append(operation)
            XCTAssertEqual(operation, UInt32(LS_OPERATION_END.rawValue))
            XCTAssertEqual(requested, sessionA)
            return .accepted(heartbeatRawReply(reason: "user-end", sessionID: sessionA, expiry: 0, state: .terminal))
        }
        XCTAssertEqual(
            terminalResolution,
            .terminated(heartbeatRawReply(reason: "user-end", sessionID: sessionA, expiry: 0, state: .terminal))
        )
        XCTAssertEqual(terminalA, [UInt32(LS_OPERATION_END.rawValue)])

        var afterTerminalB: [UInt32] = []
        _ = try client.renewDirectForTesting(sessionID: sessionB) { operation, requested in
            XCTAssertEqual(requested, sessionB)
            afterTerminalB.append(operation)
            return .accepted(heartbeatRawReply(reason: "native-state-indeterminate", sessionID: sessionB, expiry: 46))
        }
        XCTAssertEqual(afterTerminalB, [UInt32(LS_OPERATION_RENEW.rawValue)], "terminal A cannot clear B's bound transport")

        var afterNoAdvanceB: [UInt32] = []
        _ = try client.renewForTesting(sessionID: sessionB) { operation, requested in
            XCTAssertEqual(requested, sessionB)
            afterNoAdvanceB.append(operation)
            return .accepted(heartbeatRawReply(reason: "verified", sessionID: sessionB, expiry: 54))
        }
        XCTAssertEqual(afterNoAdvanceB, [UInt32(LS_OPERATION_RENEW.rawValue)], "bound direct no-advance must not re-arm reconnect")

        var afterTerminal: [UInt32] = []
        _ = try client.renewForTesting(sessionID: sessionA) { operation, requested in
            XCTAssertEqual(requested, sessionA)
            afterTerminal.append(operation)
            return .accepted(heartbeatRawReply(reason: "verified", sessionID: sessionA, expiry: 38))
        }
        XCTAssertEqual(afterTerminal, [UInt32(LS_OPERATION_RENEW.rawValue)], "terminal clears only A's recovery marker")
        XCTAssertFalse((beginB + renewB + terminalA + afterTerminalB + afterNoAdvanceB + afterTerminal).contains(UInt32(LS_OPERATION_RESTORE.rawValue)))
    }

    func testDiagnosticProjectionFaultsDoNotBlockRenewOrBoundedReconnect() throws {
        let fixtureNow = Date(timeIntervalSince1970: 10_000)
        let variants: [(String, @Sendable (UUID) -> HelperStatusRecord?)] = [
            ("missing-or-corrupt", { _ in nil }),
            ("stale-active", { sessionID in
                HelperStatusRecord(
                    state: "active", reason: "verified", sessionID: sessionID,
                    updatedAt: fixtureNow.addingTimeInterval(-13)
                )
            }),
            ("wrong-session-active", { _ in
                HelperStatusRecord(state: "active", reason: "verified", sessionID: UUID(), updatedAt: fixtureNow)
            }),
        ]

        for (label, makeStatus) in variants {
            let root = try TestSandbox.makeDirectory(label: "heartbeat-projection-\(label)").url
            let clock = HeartbeatLivenessBox<TimeInterval>(0)
            let renewals = HeartbeatLivenessBox([SessionHeartbeatAdvance]())
            let restores = HeartbeatLivenessBox(0)
            let ended = HeartbeatLivenessBox([String]())
            let sessionID = UUID()
            let status = makeStatus(sessionID)
            let coordinator = SessionHeartbeatCoordinator(
                observationInterval: 1,
                renewalInterval: 8,
                now: { fixtureNow },
                monotonicNow: { clock.read { $0 } },
                observe: { _ in
                    SessionHeartbeatObservation(power: .ac, authority: .verified, helperStatus: status)
                },
                renew: { _, _ in
                    let ordinal = renewals.read { $0.count }
                    let advance: SessionHeartbeatAdvance
                    switch ordinal {
                    case 0: advance = .renewed(expiryMonotonic: 38)
                    case 1: advance = .reconnected(originalExpiryMonotonic: 38)
                    case 2: advance = .renewed(expiryMonotonic: 46)
                    default: advance = .renewed(expiryMonotonic: 54)
                    }
                    renewals.mutate { $0.append(advance) }
                    return advance
                },
                revoke: { restores.mutate { $0 += 1 } },
                diagnostics: SessionDiagnosticStore(file: root.appendingPathComponent("history.json")),
                onAcknowledged: { _ in },
                onEnded: { _, reason in ended.mutate { $0.append(reason) } }
            )

            coordinator.start(sessionID: sessionID, initialLeaseExpiresMonotonic: 30, initiallyAcknowledged: true)
            for instant in [8.0, 16.0, 24.0] {
                clock.mutate { $0 = instant }
                coordinator.evaluateForTesting()
            }

            XCTAssertEqual(restores.read { $0 }, 0, "\(label) must stay diagnostic")
            XCTAssertTrue(ended.read { $0 }.isEmpty, "\(label) must not terminalize")
            XCTAssertEqual(renewals.read { $0 }.count, 4, "\(label) must keep RENEW and one bounded RECONNECT live")
            coordinator.stop(reason: "test-complete")
        }
    }

    func testPendingOverrideKeepsTransportBoundRefreshesOnceAndRetainsTheOldDeadline() throws {
        let id = UUID()
        let root = try TestSandbox.makeDirectory(label: "override-pending").url
        let client = heartbeatRawClient()
        let clock = HeartbeatLivenessBox<TimeInterval>(0)
        let operations = HeartbeatLivenessBox([UInt32]())
        let refreshes = HeartbeatLivenessBox([UUID]())
        let ended = HeartbeatLivenessBox([String]())
        let diagnostics = SessionDiagnosticStore(file: root.appendingPathComponent("history.json"))
        let coordinator = SessionHeartbeatCoordinator(
            monotonicNow: { clock.read { $0 } },
            observe: { _ in SessionHeartbeatObservation(power: .ac, authority: .verified, helperStatus: nil) },
            renew: { requested, mode, commit in
                XCTAssertTrue(commit())
                XCTAssertEqual(mode, .recoverTransportOnce)
                XCTAssertEqual(requested, id)
                let advance = try client.renewForTesting(sessionID: requested) { operation, session in
                    XCTAssertEqual(session, id)
                    operations.mutate { $0.append(operation) }
                    return .accepted(HelperControlReply(reason: "override-check-pending", sessionID: id,
                                                         expiryMonotonic: 30, state: .active, power: .ac,
                                                         sleepDisabled: false, acSleepMinutes: 0))
                }
                guard case let .indeterminateNoAdvance(reason) = advance else {
                    XCTFail("The helper held its original deadline")
                    return .renewed(expiryMonotonic: 38)
                }
                return .indeterminateNoAdvance(reason: reason)
            },
            revoke: { XCTFail("An unadvanced lease must expire locally") },
            diagnostics: diagnostics,
            onProjectionUnavailable: { session in refreshes.mutate { $0.append(session) } },
            onAcknowledged: { _ in },
            onEnded: { _, reason in ended.mutate { $0.append(reason) } }
        )
        coordinator.start(sessionID: id, initialLeaseExpiresMonotonic: 30, initiallyAcknowledged: true)
        for now in [8.0, 8.5, 9, 30] {
            clock.mutate { $0 = now }
            coordinator.evaluateForTesting()
        }
        XCTAssertEqual(operations.read { $0 }, Array(repeating: UInt32(LS_OPERATION_RENEW.rawValue), count: 2))
        XCTAssertEqual(refreshes.read { $0 }, [id])
        XCTAssertEqual(ended.read { $0 }, ["lease-expired-before-renewal"])
        XCTAssertTrue(diagnostics.flushForTesting())
        XCTAssertFalse(diagnostics.entries().contains { $0.event == "renew-summary" })
    }

    func testAcceptedNoAdvanceRetainsOldDeadlineAndNeverRecordsRenewal() throws {
        let root = try TestSandbox.makeDirectory(label: "heartbeat-no-advance").url
        let clock = HeartbeatLivenessBox<TimeInterval>(0)
        let power = HeartbeatLivenessBox(SessionHeartbeatObservation.Power.ac)
        let renewCalls = HeartbeatLivenessBox(0)
        let restores = HeartbeatLivenessBox(0)
        let ended = HeartbeatLivenessBox([String]())
        let diagnostics = SessionDiagnosticStore(file: root.appendingPathComponent("history.json"))
        let coordinator = SessionHeartbeatCoordinator(
            observationInterval: 1,
            renewalInterval: 8,
            monotonicNow: { clock.read { $0 } },
            observe: { _ in
                let current = power.read { $0 }
                return SessionHeartbeatObservation(
                    power: current,
                    authority: current == .ac ? .verified : .indeterminate,
                    helperStatus: nil
                )
            },
            renew: { _, _ in
                let ordinal = renewCalls.read { $0 }
                renewCalls.mutate { $0 += 1 }
                return ordinal == 0
                    ? .indeterminateNoAdvance(reason: "power-source-unconfirmed")
                    : .renewed(expiryMonotonic: 38)
            },
            revoke: { restores.mutate { $0 += 1 } },
            diagnostics: diagnostics,
            onAcknowledged: { _ in },
            onEnded: { _, reason in ended.mutate { $0.append(reason) } }
        )
        let sessionID = UUID()
        coordinator.start(sessionID: sessionID, initialLeaseExpiresMonotonic: 30, initiallyAcknowledged: true)
        clock.mutate { $0 = 8 }
        coordinator.evaluateForTesting()
        XCTAssertTrue(diagnostics.flushForTesting())
        XCTAssertFalse(diagnostics.entries().contains { $0.event == "renew-summary" })

        // Withhold a later renewal under persistent unknown power, then cross
        // the original hard expiry. No-advance must not overwrite that deadline
        // or turn the helper-owned expiry rollback into a late RESTORE.
        power.mutate { $0 = .unknown }
        clock.mutate { $0 = 31 }
        coordinator.evaluateForTesting()
        XCTAssertEqual(renewCalls.read { $0 }, 1)
        XCTAssertEqual(restores.read { $0 }, 0, "hard expiry is local-only after no-advance")
        XCTAssertEqual(ended.read { $0 }, ["lease-expired-before-renewal"])
    }

    func testUnknownPowerWithholdsRenewalWithoutRestoreThenRecoversOnAC() throws {
        let root = try TestSandbox.makeDirectory(label: "heartbeat-unknown").url
        let clock = HeartbeatLivenessBox<TimeInterval>(0)
        let power = HeartbeatLivenessBox(SessionHeartbeatObservation.Power.unknown)
        let renewals = HeartbeatLivenessBox(0)
        let restores = HeartbeatLivenessBox(0)
        let ended = HeartbeatLivenessBox([String]())
        let diagnostics = SessionDiagnosticStore(file: root.appendingPathComponent("history.json"))
        let coordinator = SessionHeartbeatCoordinator(
            observationInterval: 1,
            renewalInterval: 8,
            monotonicNow: { clock.read { $0 } },
            observe: { _ in
                let current = power.read { $0 }
                return SessionHeartbeatObservation(
                    power: current,
                    authority: current == .ac ? .verified : .indeterminate,
                    helperStatus: nil
                )
            },
            renew: { _, _ in
                renewals.mutate { $0 += 1 }
                return .renewed(expiryMonotonic: 39)
            },
            revoke: { restores.mutate { $0 += 1 } },
            diagnostics: diagnostics,
            onAcknowledged: { _ in },
            onEnded: { _, reason in ended.mutate { $0.append(reason) } }
        )
        let sessionID = UUID()
        coordinator.start(sessionID: sessionID, initialLeaseExpiresMonotonic: 30, initiallyAcknowledged: true)
        for instant in [8.0, 9.0, 10.0] {
            clock.mutate { $0 = instant }
            coordinator.evaluateForTesting()
        }
        XCTAssertEqual(renewals.read { $0 }, 0)
        XCTAssertEqual(restores.read { $0 }, 0)
        XCTAssertTrue(ended.read { $0 }.isEmpty)
        XCTAssertTrue(diagnostics.flushForTesting())
        XCTAssertFalse(diagnostics.entries().contains { $0.event == "end" })

        power.mutate { $0 = .ac }
        clock.mutate { $0 = 11 }
        coordinator.evaluateForTesting()
        XCTAssertEqual(renewals.read { $0 }, 1)
        XCTAssertEqual(restores.read { $0 }, 0)
        XCTAssertTrue(ended.read { $0 }.isEmpty)
    }

    func testVirtualTwentyFourMinuteRunRecoversOneBoundedUncertaintyWindowWithoutTermination() throws {
        let root = try TestSandbox.makeDirectory(label: "heartbeat-24m-window").url
        let clock = HeartbeatLivenessBox<TimeInterval>(0)
        let renewals = HeartbeatLivenessBox(0)
        let restores = HeartbeatLivenessBox(0)
        let ended = HeartbeatLivenessBox([String]())
        let coordinator = SessionHeartbeatCoordinator(
            observationInterval: 1,
            renewalInterval: 8,
            monotonicNow: { clock.read { $0 } },
            observe: { _ in
                let power: SessionHeartbeatObservation.Power = clock.read { $0 } == 600 ? .unknown : .ac
                return SessionHeartbeatObservation(
                    power: power,
                    authority: power == .ac ? .verified : .indeterminate,
                    helperStatus: nil
                )
            },
            renew: { _, _ in
                renewals.mutate { $0 += 1 }
                return .renewed(expiryMonotonic: clock.read { $0 } + 30)
            },
            revoke: { restores.mutate { $0 += 1 } },
            diagnostics: SessionDiagnosticStore(file: root.appendingPathComponent("history.json")),
            onAcknowledged: { _ in },
            onEnded: { _, reason in ended.mutate { $0.append(reason) } }
        )
        coordinator.start(sessionID: UUID(), initialLeaseExpiresMonotonic: 30, initiallyAcknowledged: true)

        for instant in stride(from: 8.0, through: 1_440.0, by: 8.0) {
            clock.mutate { $0 = instant }
            coordinator.evaluateForTesting()
        }

        XCTAssertEqual(renewals.read { $0 }, 179, "one bounded unknown-power tick must withhold one renewal, then recover on AC")
        XCTAssertEqual(restores.read { $0 }, 0)
        XCTAssertTrue(ended.read { $0 }.isEmpty)
    }

    func testIndeterminateRenewalDoesNotRestoreOrRearm() throws {
        let root = try TestSandbox.makeDirectory(label: "heartbeat-indeterminate").url
        let clock = HeartbeatLivenessBox<TimeInterval>(0)
        let renewals = HeartbeatLivenessBox(0)
        let restores = HeartbeatLivenessBox(0)
        let ended = HeartbeatLivenessBox([String]())
        let diagnostics = SessionDiagnosticStore(file: root.appendingPathComponent("history.json"))
        let coordinator = SessionHeartbeatCoordinator(
            observationInterval: 1,
            renewalInterval: 8,
            monotonicNow: { clock.read { $0 } },
            observe: { _ in SessionHeartbeatObservation(power: .ac, authority: .verified, helperStatus: nil) },
            renew: { _, _, _ -> SessionHeartbeatAdvance in
                renewals.mutate { $0 += 1 }
                throw HelperControlError.indeterminateTransport(9)
            },
            revoke: { restores.mutate { $0 += 1 } },
            diagnostics: diagnostics,
            onAcknowledged: { _ in },
            onEnded: { _, reason in ended.mutate { $0.append(reason) } }
        )
        coordinator.start(sessionID: UUID(), initialLeaseExpiresMonotonic: 30, initiallyAcknowledged: true)
        clock.mutate { $0 = 8 }
        coordinator.evaluateForTesting()
        XCTAssertEqual(renewals.read { $0 }, 1)
        XCTAssertEqual(restores.read { $0 }, 0)
        XCTAssertTrue(ended.read { $0 }.isEmpty)
        XCTAssertTrue(diagnostics.flushForTesting())
        XCTAssertFalse(diagnostics.entries().contains { $0.event == "end" })
    }

    func testPersistentUnknownAtHardExpiryEndsLocallyWithoutRestoreOrRearm() throws {
        let root = try TestSandbox.makeDirectory(label: "heartbeat-unknown-expiry").url
        let clock = HeartbeatLivenessBox<TimeInterval>(0)
        let renewals = HeartbeatLivenessBox(0)
        let restores = HeartbeatLivenessBox(0)
        let ended = HeartbeatLivenessBox([String]())
        let diagnostics = SessionDiagnosticStore(file: root.appendingPathComponent("history.json"))
        let coordinator = SessionHeartbeatCoordinator(
            observationInterval: 1,
            renewalInterval: 8,
            monotonicNow: { clock.read { $0 } },
            observe: { _ in SessionHeartbeatObservation(power: .unknown, authority: .indeterminate, helperStatus: nil) },
            renew: { _, _ in renewals.mutate { $0 += 1 }; return .renewed(expiryMonotonic: 60) },
            revoke: { restores.mutate { $0 += 1 } },
            diagnostics: diagnostics,
            onAcknowledged: { _ in },
            onEnded: { _, reason in ended.mutate { $0.append(reason) } }
        )
        coordinator.start(sessionID: UUID(), initialLeaseExpiresMonotonic: 30, initiallyAcknowledged: true)
        for instant in [8.0, 16.0, 30.0, 31.0] {
            clock.mutate { $0 = instant }
            coordinator.evaluateForTesting()
        }

        XCTAssertEqual(renewals.read { $0 }, 0)
        XCTAssertEqual(restores.read { $0 }, 0, "hard expiry is a local terminal publication, not a late RESTORE")
        XCTAssertEqual(ended.read { $0 }, ["lease-expired-before-renewal"])
        XCTAssertTrue(diagnostics.flushForTesting())
        XCTAssertEqual(diagnostics.entries().filter { $0.event == "end" }.map(\.reason), ["lease-expired-before-renewal"])
    }

    func testPostReconnectDirectRenewalCannotRequestAnotherReconnect() throws {
        let root = try TestSandbox.makeDirectory(label: "heartbeat-direct-renew").url
        let clock = HeartbeatLivenessBox<TimeInterval>(0)
        let modes = HeartbeatLivenessBox([SessionHeartbeatRenewalMode]())
        let restores = HeartbeatLivenessBox(0)
        let coordinator = SessionHeartbeatCoordinator(
            observationInterval: 1,
            renewalInterval: 8,
            monotonicNow: { clock.read { $0 } },
            observe: { _ in SessionHeartbeatObservation(power: .ac, authority: .verified, helperStatus: nil) },
            renew: { _, mode, _ in
                modes.mutate { $0.append(mode) }
                if mode == .recoverTransportOnce { return .reconnected(originalExpiryMonotonic: 30) }
                throw HelperControlError.indeterminateTransport(9)
            },
            revoke: { restores.mutate { $0 += 1 } },
            diagnostics: SessionDiagnosticStore(file: root.appendingPathComponent("history.json")),
            onAcknowledged: { _ in },
            onEnded: { _, _ in }
        )
        coordinator.start(sessionID: UUID(), initialLeaseExpiresMonotonic: 30, initiallyAcknowledged: true)
        clock.mutate { $0 = 8 }
        coordinator.evaluateForTesting()
        XCTAssertEqual(modes.read { $0 }, [.recoverTransportOnce, .directOnly])
        XCTAssertEqual(restores.read { $0 }, 0)
    }

    func testUnboundReconnectAdvanceDefersDirectRenewalUntilNextLogicalCycle() throws {
        let root = try TestSandbox.makeDirectory(label: "heartbeat-unbound-reconnect").url
        let clock = HeartbeatLivenessBox<TimeInterval>(0)
        let modes = HeartbeatLivenessBox([SessionHeartbeatRenewalMode]())
        let coordinator = SessionHeartbeatCoordinator(
            observationInterval: 1,
            renewalInterval: 8,
            monotonicNow: { clock.read { $0 } },
            observe: { _ in SessionHeartbeatObservation(power: .ac, authority: .verified, helperStatus: nil) },
            renew: { _, mode, _ in
                let ordinal = modes.read { $0.count }
                modes.mutate { $0.append(mode) }
                switch ordinal {
                case 0:
                    XCTAssertEqual(mode, .recoverTransportOnce)
                    return .reconnectedButUnbound(reason: "native-state-indeterminate")
                case 1:
                    XCTAssertEqual(mode, .recoverTransportOnce)
                    return .reconnected(originalExpiryMonotonic: 30)
                default:
                    XCTAssertEqual(mode, .directOnly)
                    return .renewed(expiryMonotonic: 38)
                }
            },
            revoke: {},
            diagnostics: SessionDiagnosticStore(file: root.appendingPathComponent("history.json")),
            onAcknowledged: { _ in },
            onEnded: { _, _ in }
        )
        coordinator.start(sessionID: UUID(), initialLeaseExpiresMonotonic: 30, initiallyAcknowledged: true)
        clock.mutate { $0 = 8 }
        coordinator.evaluateForTesting()
        XCTAssertEqual(modes.read { $0 }, [.recoverTransportOnce])

        clock.mutate { $0 = 9 }
        coordinator.evaluateForTesting()
        XCTAssertEqual(modes.read { $0 }, [.recoverTransportOnce, .recoverTransportOnce, .directOnly])
    }

    func testReconnectBaselinesNeverRegressAndCommitOnlyDirectStrictAdvance() throws {
        let cases: [(String, TimeInterval, TimeInterval?, [SessionHeartbeatRenewalMode])] = [
            ("lower", 29, nil, [.recoverTransportOnce]),
            ("equal", 30, 38, [.recoverTransportOnce, .directOnly]),
            ("greater", 35, 40, [.recoverTransportOnce, .directOnly]),
        ]
        for (label, baseline, directExpiry, expectedModes) in cases {
            let root = try TestSandbox.makeDirectory(label: "heartbeat-baseline-\(label)").url
            let clock = HeartbeatLivenessBox<TimeInterval>(0)
            let power = HeartbeatLivenessBox(SessionHeartbeatObservation.Power.ac)
            let modes = HeartbeatLivenessBox([SessionHeartbeatRenewalMode]())
            let ended = HeartbeatLivenessBox([String]())
            let coordinator = SessionHeartbeatCoordinator(
                observationInterval: 1,
                renewalInterval: 8,
                monotonicNow: { clock.read { $0 } },
                observe: { _ in
                    let current = power.read { $0 }
                    return SessionHeartbeatObservation(power: current, authority: current == .ac ? .verified : .indeterminate, helperStatus: nil)
                },
                renew: { _, mode, _ in
                    modes.mutate { $0.append(mode) }
                    if mode == .recoverTransportOnce { return .reconnected(originalExpiryMonotonic: baseline) }
                    return .renewed(expiryMonotonic: directExpiry!)
                },
                revoke: {},
                diagnostics: SessionDiagnosticStore(file: root.appendingPathComponent("history.json")),
                onAcknowledged: { _ in },
                onEnded: { _, reason in ended.mutate { $0.append(reason) } }
            )
            coordinator.start(sessionID: UUID(), initialLeaseExpiresMonotonic: 30, initiallyAcknowledged: true)
            clock.mutate { $0 = 8 }
            coordinator.evaluateForTesting()
            XCTAssertEqual(modes.read { $0 }, expectedModes, label)
            power.mutate { $0 = .unknown }
            clock.mutate { $0 = 29 }
            coordinator.evaluateForTesting()
            XCTAssertTrue(ended.read { $0 }.isEmpty, "\(label) must retain at least the pre-reconnect hard expiry")
            if directExpiry != nil {
                clock.mutate { $0 = 31 }
                coordinator.evaluateForTesting()
                XCTAssertTrue(ended.read { $0 }.isEmpty, "\(label) direct strict advance must commit above pre-reconnect expiry")
            }
        }
    }

    func testGreaterReconnectBaselineRetainsLostRenewalExpiryAfterDirectNoAdvance() throws {
        let root = try TestSandbox.makeDirectory(label: "heartbeat-lost-renewal").url
        let clock = HeartbeatLivenessBox<TimeInterval>(0)
        let power = HeartbeatLivenessBox(SessionHeartbeatObservation.Power.ac)
        let modes = HeartbeatLivenessBox([SessionHeartbeatRenewalMode]())
        let restores = HeartbeatLivenessBox(0)
        let ended = HeartbeatLivenessBox([String]())
        let diagnostics = SessionDiagnosticStore(file: root.appendingPathComponent("history.json"))
        let coordinator = SessionHeartbeatCoordinator(
            observationInterval: 1,
            renewalInterval: 8,
            monotonicNow: { clock.read { $0 } },
            observe: { _ in
                let current = power.read { $0 }
                return SessionHeartbeatObservation(
                    power: current,
                    authority: current == .ac ? .verified : .indeterminate,
                    helperStatus: nil
                )
            },
            renew: { _, mode, _ in
                modes.mutate { $0.append(mode) }
                if mode == .recoverTransportOnce {
                    return .reconnected(originalExpiryMonotonic: 35)
                }
                return .indeterminateNoAdvance(reason: "native-state-indeterminate")
            },
            revoke: { restores.mutate { $0 += 1 } },
            diagnostics: diagnostics,
            onAcknowledged: { _ in },
            onEnded: { _, reason in ended.mutate { $0.append(reason) } }
        )
        coordinator.start(sessionID: UUID(), initialLeaseExpiresMonotonic: 30, initiallyAcknowledged: true)
        clock.mutate { $0 = 8 }
        coordinator.evaluateForTesting()

        power.mutate { $0 = .unknown }
        clock.mutate { $0 = 31 }
        coordinator.evaluateForTesting()
        XCTAssertEqual(modes.read { $0 }, [.recoverTransportOnce, .directOnly])
        XCTAssertTrue(ended.read { $0 }.isEmpty, "the authenticated lost-renewal expiry must outlive the old deadline")
        XCTAssertEqual(restores.read { $0 }, 0)
        XCTAssertTrue(diagnostics.flushForTesting())
        XCTAssertFalse(diagnostics.entries().contains { $0.event == "renew-summary" })

        clock.mutate { $0 = 36 }
        coordinator.evaluateForTesting()
        XCTAssertEqual(ended.read { $0 }, ["lease-expired-before-renewal"])
        XCTAssertEqual(restores.read { $0 }, 0, "hard expiry remains helper-owned even after recovered baseline")
    }

    func testEventDrivenStartDoesNotReportAnAsynchronousFirstPublicationAsAnOutage() throws {
        let root = try TestSandbox.makeDirectory(label: "heartbeat-first-projection").url
        let file = root.appendingPathComponent("helper-status")
        let base = Date(timeIntervalSince1970: 10_000)
        let clock = HeartbeatLivenessBox<TimeInterval>(0)
        let session = UUID()
        let diagnostics = SessionDiagnosticStore(file: root.appendingPathComponent("history.json"))
        let previous = HelperStatusRecord(state: "terminal", reason: "user-end", sessionID: UUID(), updatedAt: base)
        let status = HeartbeatLivenessBox<HelperStatusRecord?>(previous)
        let observed = DispatchSemaphore(value: 0)
        let coordinator = SessionHeartbeatCoordinator(
            eventDrivenStatusPath: file.path,
            eventDrivenStatusOwner: getuid(),
            now: { base.addingTimeInterval(clock.read { $0 }) },
            monotonicNow: { clock.read { $0 } },
            observe: { _ in
                let projection = status.read { $0 }
                observed.signal()
                return SessionHeartbeatObservation(power: .ac, authority: .verified, helperStatus: projection)
            },
            renew: { _, _, _ in XCTFail("No renewal is due"); return .renewed(expiryMonotonic: 40) },
            revoke: {}, diagnostics: diagnostics, onAcknowledged: { _ in },
            onEnded: { _, _ in XCTFail("A late public status cannot end the authenticated session") }
        )
        coordinator.start(sessionID: session, initialLeaseExpiresMonotonic: 30,
                          initiallyAcknowledged: true, eventDrivenObservation: true)
        XCTAssertEqual(observed.wait(timeout: .now() + 2), .success)
        clock.mutate { $0 = 0.1 }
        status.mutate { $0 = nil }
        coordinator.evaluateForTesting()
        clock.mutate { $0 = 0.2 }
        status.mutate { $0 = HelperStatusRecord(state: "active", reason: "verified", sessionID: session, updatedAt: base) }
        coordinator.evaluateForTesting()
        XCTAssertEqual(diagnostics.entries().map(\.event), ["start"])

        // A loss after the first good publication counts even in the first second.
        status.mutate { $0 = nil }
        clock.mutate { $0 = 0.3 }
        coordinator.evaluateForTesting()
        coordinator.evaluateForTesting()
        XCTAssertEqual(diagnostics.entries().map(\.event), ["start", "degraded"])
        XCTAssertTrue(coordinator.stop(reason: "user-end"))

        // A new generation gets one ordinary polling interval, even if hints
        // arrive continuously. Repeated notifications must not move that deadline.
        clock.mutate { $0 = 5 }
        let second = UUID()
        coordinator.start(sessionID: second, initialLeaseExpiresMonotonic: 35,
                          initiallyAcknowledged: true, eventDrivenObservation: true)
        for time in [5.0, 5.5, 5.999] {
            clock.mutate { $0 = time }
            coordinator.evaluateForTesting()
        }
        XCTAssertEqual(diagnostics.entries().map(\.event), ["start", "degraded", "end", "start"])
        clock.mutate { $0 = 6 }
        coordinator.evaluateForTesting()
        coordinator.evaluateForTesting()
        XCTAssertEqual(diagnostics.entries().map(\.event), ["start", "degraded", "end", "start", "degraded"])
        XCTAssertTrue(coordinator.stop(reason: "user-end"))
    }

    func testProjectionDegradationIsOncePerGenerationAndResetsOnStart() throws {
        let root = try TestSandbox.makeDirectory(label: "heartbeat-projection-reset").url
        let clock = HeartbeatLivenessBox<TimeInterval>(0)
        let status = HeartbeatLivenessBox<HelperStatusRecord?>(nil)
        let diagnostics = SessionDiagnosticStore(file: root.appendingPathComponent("history.json"))
        let coordinator = SessionHeartbeatCoordinator(
            observationInterval: 1,
            monotonicNow: { clock.read { $0 } },
            observe: { _ in
                SessionHeartbeatObservation(
                    power: .unknown,
                    authority: .indeterminate,
                    helperStatus: status.read { $0 }
                )
            },
            renew: { _, _ in .renewed(expiryMonotonic: 30) },
            revoke: {}, diagnostics: diagnostics,
            onAcknowledged: { _ in }, onEnded: { _, _ in }
        )
        let firstSession = UUID()
        coordinator.start(sessionID: firstSession, initialLeaseExpiresMonotonic: 30, initiallyAcknowledged: true)
        coordinator.evaluateForTesting()
        status.mutate {
            $0 = HelperStatusRecord(state: "active", reason: "verified", sessionID: firstSession, updatedAt: Date())
        }
        coordinator.evaluateForTesting()
        status.mutate { $0 = nil }
        coordinator.evaluateForTesting()
        _ = coordinator.stop(reason: "test-complete")
        coordinator.start(sessionID: UUID(), initialLeaseExpiresMonotonic: 30, initiallyAcknowledged: true)
        coordinator.evaluateForTesting()
        XCTAssertTrue(diagnostics.flushForTesting())
        XCTAssertEqual(diagnostics.entries().filter { $0.event == "degraded" }.count, 2)
    }

    func testDisconnectedPowerWinsAtHardExpiryAndPerformsExactlyOneRestore() throws {
        let root = try TestSandbox.makeDirectory(label: "heartbeat-disconnect-priority").url
        let clock = HeartbeatLivenessBox<TimeInterval>(30)
        let restores = HeartbeatLivenessBox(0)
        let ended = HeartbeatLivenessBox([String]())
        let diagnostics = SessionDiagnosticStore(file: root.appendingPathComponent("history.json"))
        let coordinator = SessionHeartbeatCoordinator(
            observationInterval: 1,
            monotonicNow: { clock.read { $0 } },
            observe: { _ in SessionHeartbeatObservation(power: .disconnected, authority: .indeterminate, helperStatus: nil) },
            renew: { _, _ in .renewed(expiryMonotonic: 60) },
            revoke: { restores.mutate { $0 += 1 } },
            diagnostics: diagnostics,
            onAcknowledged: { _ in },
            onEnded: { _, reason in ended.mutate { $0.append(reason) } }
        )
        coordinator.start(sessionID: UUID(), initialLeaseExpiresMonotonic: 30, initiallyAcknowledged: true)
        coordinator.evaluateForTesting()
        coordinator.evaluateForTesting()

        XCTAssertEqual(restores.read { $0 }, 1)
        XCTAssertEqual(ended.read { $0 }, ["power-disconnected"])
        XCTAssertTrue(diagnostics.flushForTesting())
        XCTAssertEqual(diagnostics.entries().filter { $0.event == "end" }.map(\.reason), ["power-disconnected"])
    }

    func testHeartbeatTerminalProofHandoffRetainsExactAuthenticatedResolution() {
        let sessionID = UUID()
        let reply = HelperControlReply(
            reason: "restored", sessionID: sessionID, expiryMonotonic: 0,
            state: .idle, power: .ac, sleepDisabled: false, acSleepMinutes: 5
        )
        XCTAssertTrue(PowerController.heartbeatAuthenticatedCleanupReplyProofForTesting(
            sessionID: sessionID,
            originalACIdleSleepMinutes: 5,
            resolution: .terminated(reply)
        ))
    }

    func testFreshTerminalProjectionAndDisconnectedPowerRemainImmediateTerminalProof() throws {
        let fixtureNow = Date(timeIntervalSince1970: 10_000)
        for (label, observation) in [
            ("terminal-projection", SessionHeartbeatObservation(
                power: .ac, authority: .verified,
                helperStatus: HelperStatusRecord(state: "terminal", reason: "ac-disconnect", sessionID: nil, updatedAt: fixtureNow)
            )),
            ("native-disconnected", SessionHeartbeatObservation(power: .disconnected, authority: .indeterminate, helperStatus: nil)),
            ("authority-terminal", SessionHeartbeatObservation(power: .ac, authority: .terminal("helper-expired"), helperStatus: nil)),
        ] {
            let root = try TestSandbox.makeDirectory(label: "heartbeat-terminal-\(label)").url
            let restores = HeartbeatLivenessBox(0)
            let renewals = HeartbeatLivenessBox(0)
            let ended = HeartbeatLivenessBox([String]())
            let sessionID = UUID()
            let coordinator = SessionHeartbeatCoordinator(
                observationInterval: 1,
                now: { fixtureNow },
                observe: { _ in
                    if label == "terminal-projection" {
                        return SessionHeartbeatObservation(
                            power: observation.power, authority: observation.authority,
                            helperStatus: HelperStatusRecord(state: "terminal", reason: "ac-disconnect", sessionID: sessionID, updatedAt: fixtureNow)
                        )
                    }
                    return observation
                },
                renew: { _, _ in renewals.mutate { $0 += 1 }; return .renewed(expiryMonotonic: 30) },
                revoke: { restores.mutate { $0 += 1 } },
                diagnostics: SessionDiagnosticStore(file: root.appendingPathComponent("history.json")),
                onAcknowledged: { _ in },
                onEnded: { _, reason in ended.mutate { $0.append(reason) } }
            )
            coordinator.start(sessionID: sessionID, initialLeaseExpiresMonotonic: 30, initiallyAcknowledged: true)
            coordinator.evaluateForTesting()
            XCTAssertEqual(restores.read { $0 }, 1, "\(label)")
            XCTAssertEqual(renewals.read { $0 }, 0, "\(label)")
            XCTAssertEqual(ended.read { $0 }.count, 1, "\(label)")
        }
    }

    func testRenewalUsesOneFreshWriteBoundaryObservationAndReconnectUsesOneMore() throws {
        let root = try TestSandbox.makeDirectory(label: "heartbeat-observation-budget").url
        let clock = HeartbeatLivenessBox<TimeInterval>(0)
        let observations = HeartbeatLivenessBox(0)
        let renewals = HeartbeatLivenessBox(0)
        let coordinator = SessionHeartbeatCoordinator(
            observationInterval: 1,
            renewalInterval: 8,
            monotonicNow: { clock.read { $0 } },
            observe: { _ in
                observations.mutate { $0 += 1 }
                return SessionHeartbeatObservation(power: .ac, authority: .verified, helperStatus: nil)
            },
            renew: { _, commit in
                XCTAssertTrue(commit(), "RENEW must only cross a fresh AC/authority write boundary")
                let ordinal = renewals.read { $0 }
                renewals.mutate { $0 += 1 }
                return ordinal == 0
                    ? .reconnected(originalExpiryMonotonic: 8.1)
                    : .renewed(expiryMonotonic: 38)
            },
            revoke: {},
            diagnostics: SessionDiagnosticStore(file: root.appendingPathComponent("history.json")),
            onAcknowledged: { _ in },
            onEnded: { _, _ in }
        )
        coordinator.start(sessionID: UUID(), initialLeaseExpiresMonotonic: 8.1, initiallyAcknowledged: true)
        clock.mutate { $0 = 8 }
        coordinator.evaluateForTesting()
        XCTAssertEqual(renewals.read { $0 }, 2)
        XCTAssertEqual(observations.read { $0 }, 4, "tick + write boundary + reconnect observation + immediate write boundary")
    }

    func testFreshTerminalTruthAtRenewalWriteBoundaryPreventsWireRenewalExactlyOnce() throws {
        let fixtureNow = Date(timeIntervalSince1970: 10_000)
        for (label, expectedReason) in [
            ("terminal-projection", "helper-terminal-ac-disconnect"),
            ("terminal-authority", "helper-terminal-authenticated-expired"),
        ] {
            let root = try TestSandbox.makeDirectory(label: "heartbeat-write-terminal-\(label)").url
            let clock = HeartbeatLivenessBox<TimeInterval>(0)
            let observations = HeartbeatLivenessBox(0)
            let committedWireRenewals = HeartbeatLivenessBox(0)
            let restores = HeartbeatLivenessBox(0)
            let ended = HeartbeatLivenessBox([String]())
            let diagnostics = SessionDiagnosticStore(file: root.appendingPathComponent("history.json"))
            let sessionID = UUID()
            let coordinator = SessionHeartbeatCoordinator(
                observationInterval: 1,
                renewalInterval: 8,
                now: { fixtureNow },
                monotonicNow: { clock.read { $0 } },
                observe: { requestedSessionID in
                    let ordinal = observations.read { $0 }
                    observations.mutate { $0 += 1 }
                    guard ordinal > 0 else {
                        return SessionHeartbeatObservation(
                            power: .ac,
                            authority: .verified,
                            helperStatus: HelperStatusRecord(
                                state: "active",
                                reason: "verified",
                                sessionID: requestedSessionID,
                                updatedAt: fixtureNow
                            )
                        )
                    }
                    if label == "terminal-projection" {
                        return SessionHeartbeatObservation(
                            power: .ac,
                            authority: .verified,
                            helperStatus: HelperStatusRecord(
                                state: "terminal",
                                reason: "ac-disconnect",
                                sessionID: requestedSessionID,
                                updatedAt: fixtureNow
                            )
                        )
                    }
                    return SessionHeartbeatObservation(
                        power: .ac,
                        authority: .terminal("authenticated-expired"),
                        helperStatus: nil
                    )
                },
                // Mirrors PowerController's production order: a false commit
                // guard throws before the RawHelperControlClient wire RENEW.
                renew: { _, _, commitGuard -> SessionHeartbeatAdvance in
                    guard commitGuard() else {
                        throw HelperControlError.rejected("fresh-terminal-write-boundary")
                    }
                    committedWireRenewals.mutate { $0 += 1 }
                    return .renewed(expiryMonotonic: 38)
                },
                revoke: { restores.mutate { $0 += 1 } },
                diagnostics: diagnostics,
                onAcknowledged: { _ in },
                onEnded: { _, reason in ended.mutate { $0.append(reason) } }
            )
            coordinator.start(sessionID: sessionID, initialLeaseExpiresMonotonic: 30, initiallyAcknowledged: true)
            clock.mutate { $0 = 8 }
            coordinator.evaluateForTesting()
            clock.mutate { $0 = 9 }
            coordinator.evaluateForTesting()

            XCTAssertEqual(observations.read { $0 }, 2, "\(label) must terminalize at the write boundary without rearm")
            XCTAssertEqual(committedWireRenewals.read { $0 }, 0, "\(label) must block the wire RENEW")
            XCTAssertEqual(restores.read { $0 }, 1, "\(label) must retain one safety cleanup")
            XCTAssertEqual(ended.read { $0 }, [expectedReason])
            XCTAssertTrue(diagnostics.flushForTesting())
            XCTAssertEqual(diagnostics.entries().filter { $0.event == "end" }.map(\.reason), [expectedReason])
        }
    }

    func testFreshInactiveProjectionAtRenewalWriteBoundaryRemainsDiagnosticAndRenews() throws {
        let fixtureNow = Date(timeIntervalSince1970: 10_000)
        let root = try TestSandbox.makeDirectory(label: "heartbeat-write-inactive").url
        let clock = HeartbeatLivenessBox<TimeInterval>(0)
        let observations = HeartbeatLivenessBox(0)
        let committedWireRenewals = HeartbeatLivenessBox(0)
        let restores = HeartbeatLivenessBox(0)
        let ended = HeartbeatLivenessBox([String]())
        let diagnostics = SessionDiagnosticStore(file: root.appendingPathComponent("history.json"))
        let sessionID = UUID()
        let coordinator = SessionHeartbeatCoordinator(
            observationInterval: 1,
            renewalInterval: 8,
            now: { fixtureNow },
            monotonicNow: { clock.read { $0 } },
            observe: { requestedSessionID in
                let ordinal = observations.read { $0 }
                observations.mutate { $0 += 1 }
                guard ordinal > 0 else {
                    return SessionHeartbeatObservation(
                        power: .ac,
                        authority: .verified,
                        helperStatus: HelperStatusRecord(
                            state: "active",
                            reason: "verified",
                            sessionID: requestedSessionID,
                            updatedAt: fixtureNow
                        )
                    )
                }
                return SessionHeartbeatObservation(
                    power: .ac,
                    authority: .verified,
                    helperStatus: HelperStatusRecord(
                        state: "inactive",
                        reason: "override-lost",
                        sessionID: requestedSessionID,
                        updatedAt: fixtureNow
                    )
                )
            },
            renew: { _, _, commitGuard -> SessionHeartbeatAdvance in
                guard commitGuard() else {
                    throw HelperControlError.rejected("inactive-projection-must-remain-diagnostic")
                }
                committedWireRenewals.mutate { $0 += 1 }
                return .renewed(expiryMonotonic: 38)
            },
            revoke: { restores.mutate { $0 += 1 } },
            diagnostics: diagnostics,
            onAcknowledged: { _ in },
            onEnded: { _, reason in ended.mutate { $0.append(reason) } }
        )
        coordinator.start(sessionID: sessionID, initialLeaseExpiresMonotonic: 30, initiallyAcknowledged: true)
        clock.mutate { $0 = 8 }
        coordinator.evaluateForTesting()

        XCTAssertEqual(observations.read { $0 }, 2)
        XCTAssertEqual(committedWireRenewals.read { $0 }, 1)
        XCTAssertEqual(restores.read { $0 }, 0)
        XCTAssertTrue(ended.read { $0 }.isEmpty)
        XCTAssertTrue(diagnostics.flushForTesting())
        XCTAssertTrue(diagnostics.entries().filter { $0.event == "end" }.isEmpty)
    }

    func testSlowObservationAndReplyDoNotStarveRenewalOrTransportRecovery() throws {
        let root = try TestSandbox.makeDirectory(label: "heartbeat-attempt-cadence").url
        let clock = HeartbeatLivenessBox<TimeInterval>(0)
        let attempts = HeartbeatLivenessBox([TimeInterval]())
        let coordinator = SessionHeartbeatCoordinator(
            observationInterval: 1,
            renewalInterval: 8,
            monotonicNow: { clock.read { $0 } },
            observe: { _ in
                clock.mutate { if $0 == 7.5 { $0 = 8 } }
                return SessionHeartbeatObservation(power: .ac, authority: .verified, helperStatus: nil)
            },
            renew: { _, _, commit in
                XCTAssertTrue(commit())
                let attemptedAt = clock.read { $0 }
                attempts.mutate { $0.append(attemptedAt) }
                if attemptedAt == 8 {
                    clock.mutate { $0 = 12 }
                    return .renewed(expiryMonotonic: 38)
                }
                if attemptedAt == 16 {
                    clock.mutate { $0 = 21 }
                    throw HelperControlError.indeterminateTransport(60)
                }
                return .renewed(expiryMonotonic: 51)
            },
            revoke: { XCTFail("A slow reply does not authorize rollback") },
            diagnostics: SessionDiagnosticStore(file: root.appendingPathComponent("history.json")),
            onAcknowledged: { _ in },
            onEnded: { _, reason in XCTFail("Unexpected terminal result: \(reason)") }
        )
        coordinator.start(sessionID: UUID(), initialLeaseExpiresMonotonic: 30, initiallyAcknowledged: true)
        clock.mutate { $0 = 7.5 }
        coordinator.evaluateForTesting()
        XCTAssertEqual(attempts.read { $0 }, [8], "the observation crossed the renewal deadline")

        clock.mutate { $0 = 16 }
        coordinator.evaluateForTesting()
        XCTAssertEqual(attempts.read { $0 }, [8, 16], "reply latency must not shift renewal cadence")

        coordinator.evaluateForTesting()
        XCTAssertEqual(attempts.read { $0 }, [8, 16, 21], "the timed-out attempt spent its retry interval")
    }

    func testUnknownPowerObservationThatCrossesHardExpiryEndsOnTheSameTick() throws {
        let root = try TestSandbox.makeDirectory(label: "heartbeat-slow-expiry").url
        let clock = HeartbeatLivenessBox<TimeInterval>(0)
        let ended = HeartbeatLivenessBox([String]())
        let coordinator = SessionHeartbeatCoordinator(
            observationInterval: 3_600,
            monotonicNow: { clock.read { $0 } },
            observe: { _ in
                clock.mutate { $0 = 30 }
                return SessionHeartbeatObservation(power: .unknown, authority: .indeterminate, helperStatus: nil)
            },
            renew: { _, _, _ in XCTFail("Unknown power cannot renew"); return .renewed(expiryMonotonic: 60) },
            revoke: { XCTFail("Hard expiry remains helper-owned") },
            diagnostics: SessionDiagnosticStore(file: root.appendingPathComponent("history.json")),
            onAcknowledged: { _ in },
            onEnded: { _, reason in ended.mutate { $0.append(reason) } }
        )
        coordinator.start(sessionID: UUID(), initialLeaseExpiresMonotonic: 30, initiallyAcknowledged: true)
        clock.mutate { $0 = 29.5 }
        coordinator.evaluateForTesting()
        XCTAssertEqual(ended.read { $0 }, ["lease-expired-before-renewal"])
    }

    func testEscapedAndReplayedWritePermitsCannotObserveOrRenew() throws {
        let root = try TestSandbox.makeDirectory(label: "heartbeat-permit-lifetime").url
        let clock = HeartbeatLivenessBox<TimeInterval>(0)
        let observations = HeartbeatLivenessBox(0)
        let previous = HeartbeatLivenessBox<(@Sendable () -> Bool)?>(nil)
        let externalResult = HeartbeatLivenessBox<Bool?>(nil)
        let externalFinished = DispatchSemaphore(value: 0)
        let coordinator = SessionHeartbeatCoordinator(
            observationInterval: 1,
            monotonicNow: { clock.read { $0 } },
            observe: { _ in
                observations.mutate { $0 += 1 }
                return SessionHeartbeatObservation(power: .ac, authority: .verified, helperStatus: nil)
            },
            renew: { _, _, commit in
                if let earlier = previous.read({ $0 }) {
                    XCTAssertFalse(earlier(), "an older attempt cannot commit within this generation")
                } else {
                    DispatchQueue.global().async {
                        externalResult.mutate { $0 = commit() }
                        externalFinished.signal()
                    }
                    XCTAssertEqual(externalFinished.wait(timeout: .now() + 1), .success)
                    XCTAssertEqual(externalResult.read { $0 }, false)
                }
                XCTAssertTrue(commit())
                XCTAssertFalse(commit(), "the write permit is single use")
                previous.mutate { $0 = commit }
                return .indeterminateNoAdvance(reason: "fixture")
            },
            revoke: {},
            diagnostics: SessionDiagnosticStore(file: root.appendingPathComponent("history.json")),
            onAcknowledged: { _ in },
            onEnded: { _, _ in }
        )
        coordinator.start(sessionID: UUID(), initialLeaseExpiresMonotonic: 30, initiallyAcknowledged: true)
        for time: TimeInterval in [8, 9] {
            clock.mutate { $0 = time }
            coordinator.evaluateForTesting()
        }
        XCTAssertEqual(observations.read { $0 }, 4)
    }

    func testExplicitStopOwnsCleanupWhileWriteObservationIsInFlight() async throws {
        let root = try TestSandbox.makeDirectory(label: "heartbeat-stop-during-observation").url
        let clock = HeartbeatLivenessBox<TimeInterval>(0)
        let observations = HeartbeatLivenessBox(0)
        let writeObservationEntered = DispatchSemaphore(value: 0)
        let releaseWriteObservation = DispatchSemaphore(value: 0)
        let effects = HeartbeatLivenessBox([String]())
        let coordinator = SessionHeartbeatCoordinator(
            observationInterval: 3_600,
            monotonicNow: { clock.read { $0 } },
            observe: { _ in
                if observations.read({ $0 }) > 0 {
                    writeObservationEntered.signal()
                    _ = releaseWriteObservation.wait(timeout: .now() + 2)
                    return SessionHeartbeatObservation(power: .disconnected, authority: .verified, helperStatus: nil)
                }
                observations.mutate { $0 += 1 }
                return SessionHeartbeatObservation(power: .ac, authority: .verified, helperStatus: nil)
            },
            renew: { _, _, commit in
                XCTAssertFalse(commit())
                throw HelperControlError.rejected("stale-renewal")
            },
            revoke: { effects.mutate { $0.append("restore") } },
            endRemote: { _, reason in effects.mutate { $0.append(reason) } },
            diagnostics: SessionDiagnosticStore(file: root.appendingPathComponent("history.json")),
            onAcknowledged: { _ in },
            onEnded: { _, _ in effects.mutate { $0.append("safety-end") } }
        )
        coordinator.start(sessionID: UUID(), initialLeaseExpiresMonotonic: 30, initiallyAcknowledged: true)
        clock.mutate { $0 = 8 }
        let evaluation = Task.detached { coordinator.evaluateForTesting() }
        XCTAssertEqual(writeObservationEntered.wait(timeout: .now() + 1), .success)
        let stopped = coordinator.stopInBackground(reason: "user-end")
        releaseWriteObservation.signal()
        await evaluation.value
        let published = await stopped.value
        XCTAssertTrue(published)
        XCTAssertEqual(effects.read { $0 }, ["user-end"])
    }

    func testFinalWriteBoundaryExpiryUsesOneSampleAndFinishesWithoutLaterTick() throws {
        let root = try TestSandbox.makeDirectory(label: "heartbeat-final-boundary-expiry").url
        let samples: [TimeInterval] = [0, 29.999, 30.000]
        let sampleIndex = HeartbeatLivenessBox(0)
        let observations = HeartbeatLivenessBox(0)
        let renewalAttempts = HeartbeatLivenessBox(0)
        let committedWireRenewals = HeartbeatLivenessBox(0)
        let restores = HeartbeatLivenessBox(0)
        let ended = HeartbeatLivenessBox([String]())
        let diagnostics = SessionDiagnosticStore(file: root.appendingPathComponent("history.json"))
        let coordinator = SessionHeartbeatCoordinator(
            observationInterval: 1,
            renewalInterval: 8,
            monotonicNow: {
                let ordinal = sampleIndex.read { $0 }
                sampleIndex.mutate { $0 += 1 }
                return samples[min(ordinal, samples.count - 1)]
            },
            observe: { _ in
                observations.mutate { $0 += 1 }
                return SessionHeartbeatObservation(power: .ac, authority: .verified, helperStatus: nil)
            },
            renew: { _, _, commitGuard -> SessionHeartbeatAdvance in
                renewalAttempts.mutate { $0 += 1 }
                guard commitGuard() else {
                    throw HelperControlError.rejected("final-boundary-expiry")
                }
                committedWireRenewals.mutate { $0 += 1 }
                return .renewed(expiryMonotonic: 38)
            },
            revoke: { restores.mutate { $0 += 1 } },
            diagnostics: diagnostics,
            onAcknowledged: { _ in },
            onEnded: { _, reason in ended.mutate { $0.append(reason) } }
        )
        coordinator.start(sessionID: UUID(), initialLeaseExpiresMonotonic: 30, initiallyAcknowledged: true)
        coordinator.evaluateForTesting()

        XCTAssertEqual(sampleIndex.read { $0 }, 3, "start, tick, and one final write-boundary sample")
        XCTAssertEqual(observations.read { $0 }, 2, "the expiry must resolve after the force-fresh write observation")
        XCTAssertEqual(renewalAttempts.read { $0 }, 1, "the final boundary owns the expiry decision")
        XCTAssertEqual(committedWireRenewals.read { $0 }, 0)
        XCTAssertEqual(restores.read { $0 }, 0, "hard expiry is local-only")
        XCTAssertEqual(ended.read { $0 }, ["lease-expired-before-renewal"])
        XCTAssertTrue(diagnostics.flushForTesting())
        XCTAssertEqual(
            diagnostics.entries().filter { $0.event == "end" }.map(\.reason),
            ["lease-expired-before-renewal"]
        )
    }
}
