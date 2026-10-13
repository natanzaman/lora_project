import Foundation
import MeshProto
import XCTest
@testable import MeshKit

/// The discard reboot after a failed write inside the transaction (spec 13.4, "A write
/// that fails inside the transaction"): delivered, confirmed, repeated, abandoned.
/// Live session F1 (docs/live-session.md) is `testRebootWrittenIntoADeadLinkIsNotConfirmedByTheReconnect`.
/// No real node: everything here is UNVERIFIED on hardware.
final class NodeConfigDiscardTests: XCTestCase {
    private let crewKey = try! CrewKey(bytes: Data((0..<32).map { UInt8($0) }))
    private var options: NodeConfigOptions { NodeConfigOptions(blePin: 100_000 + 4711) }
    private let otherNode: UInt32 = 0x2222_0002

    // The factory plan: set_channel 0, begin, lora, position, bluetooth, telemetry, commit.
    private let failLora = 2

    /// A node that restarts 2 s after it answers a reboot, as the firmware does.
    private func makeRig(
        failAt: Int? = 2, fault: MockAdminFaults.Fault = .reject(3), restartMs: Int64 = 2000,
        sendGate: SendGate? = nil
    ) async -> (SessionRig, NodeConfigExecutor, MockAdminFaults) {
        let rig = await SessionRig.make(sendGate: sendGate)
        rig.node.emulatesAdmin = true
        rig.node.adminReboot = .dropLink
        rig.node.adminRebootDelayMs = restartMs
        let executor = NodeConfigExecutor(session: rig.session, clock: rig.clock)
        let faults = MockAdminFaults(node: rig.node, failAt: failAt, fault: fault)
        faults.install(on: rig.transport, clock: rig.clock)
        return (rig, executor, faults)
    }

    /// `apply` running in the background; `finish` drives the manual clock until it ends.
    private final class Applying: @unchecked Sendable {
        let done = NodeConfigDoneFlag()
        var task: Task<Result<NodeConfigReport, Error>, Never>!
        let finishedAtMs = Box()

        final class Box: @unchecked Sendable {
            private let lock = NSLock()
            private var stored: Int64?
            var value: Int64? {
                get { lock.lock(); defer { lock.unlock() }; return stored }
                set { lock.lock(); defer { lock.unlock() }; stored = newValue }
            }
        }
    }

    private func startApply(_ rig: SessionRig, _ executor: NodeConfigExecutor) -> Applying {
        let applying = Applying()
        let (key, options) = (crewKey, options)
        applying.task = Task {
            let result: Result<NodeConfigReport, Error>
            do { result = .success(try await executor.apply(crewKey: key, options: options)) } catch { result = .failure(error) }
            applying.finishedAtMs.value = rig.clock.nowMs()
            applying.done.value = true
            return result
        }
        return applying
    }

    /// Advances the manual clock in steps (with real pauses so tasks run) until `condition`.
    @discardableResult
    private func drive(
        _ rig: SessionRig, stepMs: Int64 = 250, maxMs: Int64 = 400_000, until condition: @Sendable () -> Bool
    ) async -> Bool {
        var spent: Int64 = 0
        while !condition() {
            if spent >= maxMs { return false }
            await rig.clock.advance(byMs: stepMs)
            spent += stepMs
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        return true
    }

    /// Waits in real time (no clock movement) until `condition`.
    private func waitReal(_ condition: @escaping @Sendable () -> Bool) async -> Bool {
        await eventually { condition() }
    }

    private func discard(
        _ applying: Applying, _ rig: SessionRig, stepMs: Int64 = 250
    ) async throws -> (step: String, reason: String, reboot: NodeConfigRebootState) {
        let finished = await drive(rig, stepMs: stepMs) { applying.done.value }
        XCTAssertTrue(finished, "apply never finished")
        guard case .failure(let error) = await applying.task.value else {
            XCTFail("apply succeeded")
            throw CancellationError()
        }
        guard case NodeConfigError.transactionDiscarded(let step, let reason, let reboot) = error else {
            XCTFail("\(error)")
            throw CancellationError()
        }
        return (step, reason, reboot)
    }

    /// The `ToRadio`s written, as "want" for a `want_config_id`, "reboot" for the discard reboot,
    /// or the admin name for any other admin write.
    private func wire(_ rig: SessionRig) -> [String] {
        rig.sentToRadio.compactMap { toRadio in
            switch toRadio.payloadVariant {
            case .wantConfigID?: return "want"
            case .packet(let p)?:
                guard case .decoded(let d)? = p.payloadVariant, d.portnum == .adminApp,
                      let admin = try? AdminMessage(serializedBytes: d.payload)
                else { return "packet" }
                return nodeConfigAdminNames([admin])[0]
            default: return nil
            }
        }
    }

    /// What was written right after the `n`th `want_config_id` (1-based).
    private func afterHandshake(_ n: Int, in sequence: [String]) -> String? {
        let wants = sequence.indices.filter { sequence[$0] == "want" }
        guard wants.count >= n, wants[n - 1] + 1 < sequence.count else { return nil }
        return sequence[wants[n - 1] + 1]
    }

    // MARK: Delivered and confirmed

    /// Live session F1: the reboot went into a link that was already dead. The reconnect
    /// that followed confirmed nothing: the reboot is written again, first on the new
    /// connection, and only its own answer and the restart after it confirm.
    func testRebootWrittenIntoADeadLinkIsNotConfirmedByTheReconnect() async throws {
        let (rig, executor, faults) = await makeRig()
        faults.scriptReboots([.swallow, .answer(restartAfterMs: 2000)])
        await rig.startAndWaitReady()
        let applying = startApply(rig, executor)
        let wrote = await waitReal { faults.reboots.count == 1 }
        XCTAssertTrue(wrote)
        rig.transport.simulateDrop(reason: "dead link noticed late")

        let second = await drive(rig) { faults.reboots.count >= 2 }
        XCTAssertTrue(second, "the reboot was not written again after the reconnect")
        XCTAssertFalse(applying.done.value, "the reconnect alone confirmed it")
        let sequence = wire(rig)
        XCTAssertEqual(afterHandshake(2, in: sequence), "reboot 2", "the first write after the new handshake: \(sequence)")

        let result = try await discard(applying, rig)
        XCTAssertEqual(result.step, "set_config lora")
        XCTAssertEqual(result.reboot, .confirmed)
        XCTAssertEqual(faults.reboots.count, 2)
        XCTAssertEqual(rig.transport.connectCount, 3, "the restart dropped the link once more")
        XCTAssertEqual(rig.node.firmware, faults.firmwareBeforeBegin, "the node dropped the open transaction")
    }

    /// The link dies before the reboot is answered: written again first thing on the next connection.
    func testLinkLostBeforeTheAnswerRewritesTheRebootFirstAfterTheHandshake() async throws {
        let (rig, executor, faults) = await makeRig()
        faults.scriptReboots([.dropLink, .answer(restartAfterMs: 2000)])
        await rig.startAndWaitReady()
        let applying = startApply(rig, executor)
        let result = try await discard(applying, rig)
        XCTAssertEqual(result.reboot, .confirmed)
        XCTAssertEqual(faults.reboots.count, 2)
        let sequence = wire(rig)
        XCTAssertEqual(afterHandshake(2, in: sequence), "reboot 2", "\(sequence)")
        XCTAssertEqual(rig.transport.connectCount, 3)
    }

    /// A link loss less than 1 s after the answer is not the restart.
    func testLinkLossLessThanASecondAfterTheAnswerDoesNotConfirm() async throws {
        let (rig, executor, faults) = await makeRig()
        faults.scriptReboots([.answer(restartAfterMs: 500), .answer(restartAfterMs: 2000)])
        await rig.startAndWaitReady()
        let applying = startApply(rig, executor)
        let result = try await discard(applying, rig)
        XCTAssertEqual(result.reboot, .confirmed)
        XCTAssertEqual(faults.reboots.count, 2, "the early loss confirmed it")
        let sequence = wire(rig)
        XCTAssertEqual(afterHandshake(2, in: sequence), "reboot 2", "\(sequence)")
        XCTAssertEqual(rig.transport.connectCount, 3)
    }

    /// A link loss 1.5 s after the answer confirms, with no second reboot. This is a margin test, not
    /// a boundary test: the exact 1 000 ms rule is `testRestartNeedsAtLeastOneSecondAfterTheAnswer`.
    /// N43: the executor stamps the answer when it processes it, not when the node sends it, and
    /// nothing outside the executor shows that moment (no status or event changes then), so the
    /// clock cannot be held back until it is stamped. The restart is therefore 1 500 ms after the
    /// answer and the clock moves in 50 ms steps until the node is back: it takes ten missed steps in
    /// a row on a loaded machine to cut the 500 ms margin to nothing.
    func testLinkLossOneAndAHalfSecondsAfterTheAnswerConfirms() async throws {
        let (rig, executor, faults) = await makeRig()
        faults.scriptReboots([.answer(restartAfterMs: 1500)])
        await rig.startAndWaitReady()
        let applying = startApply(rig, executor)
        let back = await drive(rig, stepMs: 50, maxMs: 20_000) { rig.transport.connectCount >= 2 }
        XCTAssertTrue(back, "the node never came back after the restart")
        let result = try await discard(applying, rig)
        XCTAssertEqual(result.reboot, .confirmed)
        XCTAssertEqual(faults.reboots.count, 1)
        XCTAssertEqual(rig.transport.connectCount, 2)
    }

    /// The boundary of the 1 000 ms rule (spec 13.4: "at least 1 000 ms").
    func testRestartNeedsAtLeastOneSecondAfterTheAnswer() {
        XCTAssertFalse(NodeConfigExecutor.linkLossConfirms(answeredAtMs: 5_000, lostAtMs: 5_000))
        XCTAssertFalse(NodeConfigExecutor.linkLossConfirms(answeredAtMs: 5_000, lostAtMs: 5_999))
        XCTAssertTrue(NodeConfigExecutor.linkLossConfirms(answeredAtMs: 5_000, lostAtMs: 6_000))
        XCTAssertTrue(NodeConfigExecutor.linkLossConfirms(answeredAtMs: 5_000, lostAtMs: 12_000))
    }

    /// A client-initiated stop is not the node restarting, and the start after it is no
    /// confirming handshake: the reboot is written again on the new connection.
    func testClientStopDoesNotConfirm() async throws {
        let (rig, executor, faults) = await makeRig()
        faults.scriptReboots([], then: .answer(restartAfterMs: nil))
        await rig.startAndWaitReady()
        let applying = startApply(rig, executor)
        let first = await waitReal { faults.reboots.count == 1 }
        XCTAssertTrue(first)
        let failedAt = try XCTUnwrap(faults.failedAtMs)
        await rig.clock.advance(byMs: 1_500)
        await rig.session.stop()
        await rig.clock.advance(byMs: 1_500)
        await rig.session.start()
        let again = await drive(rig) { faults.reboots.count >= 2 }
        XCTAssertTrue(again, "the reboot was not written on the new connection")
        XCTAssertFalse(applying.done.value, "the stop and start confirmed it")
        let result = try await discard(applying, rig, stepMs: 500)
        XCTAssertEqual(result.reboot, .deliveredNoRestartSeen)
        XCTAssertEqual(rig.clock.nowMs() - failedAt >= 90_000, true)
    }

    /// `want_config_id` re-sent on the live link is neither a link loss nor a new handshake.
    func testConfigReReadOnTheLiveLinkConfirmsNothing() async throws {
        let (rig, executor, faults) = await makeRig()
        faults.scriptReboots([], then: .answer(restartAfterMs: nil))
        await rig.startAndWaitReady()
        let applying = startApply(rig, executor)
        let first = await waitReal { faults.reboots.count == 1 }
        XCTAssertTrue(first)
        await rig.clock.advance(byMs: 1_500)
        try await rig.session.refreshConfig()
        await rig.waitReady()
        let early = await drive(rig, maxMs: 4_000) { applying.done.value }
        XCTAssertFalse(early, "the re-read confirmed it")
        let result = try await discard(applying, rig, stepMs: 500)
        XCTAssertEqual(result.reboot, .deliveredNoRestartSeen)
        XCTAssertEqual(rig.transport.connectCount, 1, "the link never went down")
    }

    // MARK: Pending: repeats and the deadline

    /// Answered res 0 but the node does not restart and the link stays up: written again
    /// no more than once per 10 s, each time as a new packet, until 90 s after the failed
    /// write.
    func testAnsweredButNeverRestartedIsRepeatedThenAbandonedAsDeliveredNoRestart() async throws {
        let (rig, executor, faults) = await makeRig()
        faults.scriptReboots([], then: .answer(restartAfterMs: nil))
        await rig.startAndWaitReady()
        let applying = startApply(rig, executor)
        // Handle the failure in real time first, so that `failedAt` and the executor's deadline are one clock value.
        let first = await waitReal { faults.reboots.count == 1 }
        XCTAssertTrue(first)
        let result = try await discard(applying, rig)
        XCTAssertEqual(result.step, "set_config lora")
        XCTAssertEqual(result.reboot, .deliveredNoRestartSeen)
        XCTAssertEqual(result.reason, "refused by the node (3)", "the advice is the client's, not the reason's")
        let failedAt = try XCTUnwrap(faults.failedAtMs)
        let times = faults.reboots.map(\.atMs)
        for (a, b) in zip(times, times.dropFirst()) { XCTAssertGreaterThanOrEqual(b - a, 10_000) }
        XCTAssertEqual(times.count, 9, "one every 10 s: \(times.map { $0 - failedAt })")
        XCTAssertLessThan(try XCTUnwrap(times.last) - failedAt, 90_000, "nothing is written at or after the deadline")
        let finished = try XCTUnwrap(applying.finishedAtMs.value)
        XCTAssertGreaterThanOrEqual(finished - failedAt, 90_000)
        XCTAssertLessThan(finished - failedAt, 90_000 + 250)
        XCTAssertEqual(rig.transport.connectCount, 1, "no link loss, no reconnect")
        // Every write is a new packet: fresh, non-zero ids, none the failed write's.
        let ids = faults.reboots.map(\.id) + [try XCTUnwrap(faults.failedPacketId)]
        XCTAssertEqual(Set(ids).count, ids.count, "\(ids)")
        XCTAssertFalse(ids.contains(0))
        XCTAssertTrue(rig.node.firmware.inTransaction, "the node never restarted")
    }

    /// Refused every time: written again every 10 s, then abandoned as never delivered.
    func testRefusedEveryTimeIsAbandonedAsNeverDelivered() async throws {
        let (rig, executor, faults) = await makeRig()
        faults.scriptReboots([], then: .refuse(5))
        await rig.startAndWaitReady()
        let applying = startApply(rig, executor)
        let first = await waitReal { faults.reboots.count == 1 }
        XCTAssertTrue(first)
        let result = try await discard(applying, rig)
        XCTAssertEqual(result.reboot, .neverDelivered)
        XCTAssertEqual(
            result.reason,
            "refused by the node (3); reboot refused by the node (code 5)")
        let failedAt = try XCTUnwrap(faults.failedAtMs)
        let times = faults.reboots.map(\.atMs)
        XCTAssertEqual(times.count, 9, "\(times.map { $0 - failedAt })")
        for (a, b) in zip(times, times.dropFirst()) { XCTAssertGreaterThanOrEqual(b - a, 10_000) }
        let finished = try XCTUnwrap(applying.finishedAtMs.value)
        XCTAssertGreaterThanOrEqual(finished - failedAt, 90_000)
        XCTAssertLessThan(finished - failedAt, 90_000 + 250)
    }

    /// No answer for 10 s on a live link: written again, 10 s apart, never delivered.
    func testUnansweredRebootIsRepeatedOnTheLiveLink() async throws {
        let (rig, executor, faults) = await makeRig()
        faults.scriptReboots([], then: .swallow)
        await rig.startAndWaitReady()
        let result = try await discard(startApply(rig, executor), rig)
        XCTAssertEqual(result.reboot, .neverDelivered)
        let times = faults.reboots.map(\.atMs)
        XCTAssertEqual(times.count, 9, "\(times)")
        for (a, b) in zip(times, times.dropFirst()) { XCTAssertGreaterThanOrEqual(b - a, 10_000) }
        XCTAssertEqual(Set(faults.reboots.map(\.id)).count, 9, "a new packet id for every repeat")
    }

    /// The deadline starts at the failed write (here seen 10 s late, as a missing
    /// QueueStatus), not at the first reboot or at each repeat.
    func testTheDeadlineStartsAtTheFailedWrite() async throws {
        let (rig, executor, faults) = await makeRig(fault: .silent)
        faults.scriptReboots([], then: .answer(restartAfterMs: nil))
        await rig.startAndWaitReady()
        let applying = startApply(rig, executor)
        let result = try await discard(applying, rig)
        XCTAssertEqual(result.reboot, .deliveredNoRestartSeen)
        let failedAt = try XCTUnwrap(faults.failedAtMs) + 10_000
        let finished = try XCTUnwrap(applying.finishedAtMs.value)
        XCTAssertGreaterThanOrEqual(finished - failedAt, 90_000)
        // The 10 s are a timeout the driver steps over, so the failure is seen up to one step late.
        XCTAssertLessThan(finished - failedAt, 90_000 + 2 * 250)
    }

    /// A late `QueueStatus` res 0 for the failed write is not the reboot's answer.
    func testStaleQueueStatusDoesNotMarkTheRebootDelivered() async throws {
        let (rig, executor, faults) = await makeRig()
        faults.scriptReboots([.staleAnswerForFailedWrite], then: .answer(restartAfterMs: nil))
        await rig.startAndWaitReady()
        let applying = startApply(rig, executor)
        let result = try await discard(applying, rig)
        XCTAssertEqual(result.reboot, .deliveredNoRestartSeen)
        let ids = faults.reboots.map(\.id)
        XCTAssertGreaterThan(ids.count, 1, "the unanswered reboot was not written again")
        XCTAssertEqual(Set(ids).count, ids.count, "repeats are new packets")
        let times = faults.reboots.map(\.atMs)
        if times.count > 1 {
            XCTAssertGreaterThanOrEqual(times[1] - times[0], 10_000, "written again only after 10 s without its answer")
        }
    }

    /// Never delivered, and the stale answer alone must not turn into "delivered".
    func testOnlyStaleAnswersMeansNeverDelivered() async throws {
        let (rig, executor, faults) = await makeRig()
        faults.scriptReboots([], then: .staleAnswerForFailedWrite)
        await rig.startAndWaitReady()
        let result = try await discard(startApply(rig, executor), rig)
        XCTAssertEqual(result.reboot, .neverDelivered)
    }

    // MARK: Another node

    /// A pending discard belongs to the node whose transaction failed: a handshake with
    /// another node neither receives the reboot nor confirms it; the first handshake with
    /// the right node does.
    func testHandshakeWithAnotherNodeNeitherReceivesNorConfirmsTheReboot() async throws {
        let (rig, executor, faults) = await makeRig()
        faults.scriptReboots([.dropLink, .answer(restartAfterMs: 2000)])
        await rig.startAndWaitReady()
        let applying = startApply(rig, executor)
        let first = await waitReal { faults.reboots.count == 1 }
        XCTAssertTrue(first)
        rig.node.myNodeNum = otherNode

        let onOther = await drive(rig) { rig.transport.connectCount >= 2 && rig.node.wantConfigNonces.count >= 2 }
        XCTAssertTrue(onOther)
        _ = await drive(rig, maxMs: 30_000) { false }
        XCTAssertEqual(faults.reboots.count, 1, "the reboot went to another node")
        XCTAssertFalse(applying.done.value)
        XCTAssertFalse(rig.node.adminReceived.contains { if case .rebootSeconds? = $0.payloadVariant { true } else { false } })

        // That node's link goes down and the right node comes back.
        rig.node.myNodeNum = Fixtures.ownNodeNum
        rig.transport.simulateDrop(reason: "gone")
        let result = try await discard(applying, rig)
        XCTAssertEqual(result.reboot, .confirmed)
        XCTAssertEqual(faults.reboots.count, 2)
        XCTAssertEqual(rig.transport.connectCount, 4)
    }

    /// Another node for the whole 90 s: nothing is written, and the report says never delivered.
    func testNeverBackOnTheRightNodeIsNeverDelivered() async throws {
        let (rig, executor, faults) = await makeRig()
        faults.scriptReboots([.dropLink])
        await rig.startAndWaitReady()
        let applying = startApply(rig, executor)
        let first = await waitReal { faults.reboots.count == 1 }
        XCTAssertTrue(first)
        rig.node.myNodeNum = otherNode
        let result = try await discard(applying, rig, stepMs: 500)
        XCTAssertEqual(result.reboot, .neverDelivered)
        XCTAssertEqual(faults.reboots.count, 1)
    }

    /// The completeness rule of 13.4 belongs to the plan's writes: a dump that lacks a
    /// channel slot does not hold the reboot back.
    func testIncompleteDumpDoesNotDelayThePendingReboot() async throws {
        let (rig, executor, faults) = await makeRig()
        faults.scriptReboots([.dropLink, .answer(restartAfterMs: 2000)])
        await rig.startAndWaitReady()
        let applying = startApply(rig, executor)
        let first = await waitReal { faults.reboots.count == 1 }
        XCTAssertTrue(first)
        var fw = rig.node.firmware
        fw.channels = Array(fw.channels.prefix(5))
        rig.node.firmware = fw
        let second = await drive(rig) { faults.reboots.count >= 2 }
        XCTAssertTrue(second)
        let sequence = wire(rig)
        XCTAssertEqual(afterHandshake(2, in: sequence), "reboot 2", "\(sequence)")
        let result = try await discard(applying, rig)
        XCTAssertEqual(result.reboot, .confirmed)
    }

    // MARK: Connect guard (spec 13.5)

    /// A crew node (channel 0 is the crew's); another client adds a saved channel 3 while our link is down.
    private func crewNodeWithAnotherClientsChannel(_ rig: SessionRig, _ faults: MockAdminFaults) {
        var fw = rig.node.firmware
        fw.channels[0] = Channel()
        NodeConfigStep.apply(
            NodeConfigChannelWrite(
                index: 0, role: .primary, name: crewKey.channelName, psk: crewKey.channelPSK, positionPrecision: 32),
            to: &fw.channels[0])
        rig.node.firmware = fw
        faults.onFail { [node = rig.node] in
            var fw = node.firmware
            fw.channels[3].role = .secondary
            fw.channels[3].settings.name = "x3"
            fw.channels[3].settings.psk = Data([0x01])
            fw.saved?.channels[3] = fw.channels[3]
            node.firmware = fw
        }
    }

    private func removed(_ events: SessionCollector<NodeConfigGuardEvent>) -> Bool {
        events.items.contains { if case .removed = $0 { true } else { false } }
    }

    /// The run holds the executor: the connect guard writes nothing while the discard is
    /// pending (a reboot delivered but not yet confirmed included) and checks on the
    /// handshake that confirms it.
    func testConnectGuardChecksOnlyAfterTheRebootIsConfirmed() async throws {
        let (rig, executor, faults) = await makeRig(failAt: 1)  // begin, lora (fails)
        crewNodeWithAnotherClientsChannel(rig, faults)
        faults.scriptReboots([.dropLink, .answer(restartAfterMs: 400)], then: .answer(restartAfterMs: 2000))
        let events = SessionCollector(await executor.startConnectGuard(crewKey: crewKey))
        await rig.startAndWaitReady()
        let result = try await discard(startApply(rig, executor), rig, stepMs: 500)
        XCTAssertEqual(result.reboot, .confirmed)
        await sessionWaitFor { self.removed(events) }
        let names = nodeConfigAdminNames(faults.sent)
        let firstReboot = try XCTUnwrap(names.firstIndex(of: "reboot 2"))
        XCTAssertEqual(names[firstReboot...].filter { $0 != "reboot 2" }, ["set_channel 3 DISABLED"], "\(names)")
        XCTAssertEqual(names.last, "set_channel 3 DISABLED", "the check came after every reboot")
        await executor.stopConnectGuard()
        await rig.stop()
    }

    /// Review finding 1: a handshake that completed while the discard was pending must not
    /// trigger the check when the discard ends unconfirmed: the node may still hold the open
    /// transaction (a write would sit in RAM and the readback would call it done). The check
    /// runs on the first handshake that completes after the abandonment.
    func testConnectGuardDoesNotWriteIntoAnAbandonedDiscardsOpenTransaction() async throws {
        let (rig, executor, faults) = await makeRig(failAt: 1)
        crewNodeWithAnotherClientsChannel(rig, faults)
        faults.scriptReboots([.dropLink], then: .answer(restartAfterMs: nil))
        let events = SessionCollector(await executor.startConnectGuard(crewKey: crewKey))
        await rig.startAndWaitReady()
        let result = try await discard(startApply(rig, executor), rig, stepMs: 500)
        XCTAssertEqual(result.reboot, .deliveredNoRestartSeen)
        await rig.settle(ms: 150)
        XCTAssertFalse(nodeConfigAdminNames(faults.sent).contains("set_channel 3 DISABLED"), "\(nodeConfigAdminNames(faults.sent))")
        XCTAssertFalse(removed(events))
        XCTAssertTrue(rig.node.firmware.inTransaction, "the node still holds the open transaction")

        // The link drops and comes back: that handshake completes after the abandonment.
        rig.transport.simulateDrop(reason: "gone")
        _ = await drive(rig) { rig.node.firmware.channels[3].role == .disabled }
        await sessionWaitFor { self.removed(events) }
        XCTAssertEqual(nodeConfigAdminNames(faults.sent).last, "set_channel 3 DISABLED")
        await executor.stopConnectGuard()
        await rig.stop()
    }

    /// Review finding 1, several handshakes: every handshake that completed while the discard
    /// was pending is skipped, not only the first (the guard's event loop must not sit
    /// blocked on the first one's check while the others queue up behind it).
    func testConnectGuardSkipsEveryHandshakeOfAnAbandonedDiscard() async throws {
        let (rig, executor, faults) = await makeRig(failAt: 1)
        crewNodeWithAnotherClientsChannel(rig, faults)
        faults.scriptReboots([.dropLink, .dropLink, .dropLink], then: .answer(restartAfterMs: nil))
        let events = SessionCollector(await executor.startConnectGuard(crewKey: crewKey))
        await rig.startAndWaitReady()
        let result = try await discard(startApply(rig, executor), rig, stepMs: 500)
        XCTAssertEqual(result.reboot, .deliveredNoRestartSeen)
        XCTAssertGreaterThanOrEqual(rig.transport.connectCount, 4)
        await rig.settle(ms: 300)
        XCTAssertFalse(nodeConfigAdminNames(faults.sent).contains("set_channel 3 DISABLED"), "\(nodeConfigAdminNames(faults.sent))")
        XCTAssertFalse(removed(events))
        await executor.stopConnectGuard()
        await rig.stop()
    }

    // MARK: Review findings

    /// Finding 2: a send waiting for a queue slot must not write the reboot after the deadline.
    func testNoRebootIsWrittenAfterTheDeadlineWhileTheNodeQueueIsFull() async throws {
        let (rig, executor, faults) = await makeRig()
        faults.scriptReboots([], then: .answer(restartAfterMs: nil))
        await rig.startAndWaitReady()
        let applying = startApply(rig, executor)
        let first = await waitReal { faults.reboots.count == 1 }
        XCTAssertTrue(first)
        let failedAt = try XCTUnwrap(faults.failedAtMs)
        // The node's queue fills at +65 s; the write attempted at +70 s waits for a slot.
        _ = await drive(rig) { rig.clock.nowMs() >= failedAt + 65_000 }
        rig.transport.emit(Fixtures.queueStatus(res: 0, free: 0, meshPacketId: 0))
        _ = await drive(rig) { rig.clock.nowMs() >= failedAt + 95_000 }
        rig.transport.emit(Fixtures.queueStatus(res: 0, free: 16, meshPacketId: 0))
        let result = try await discard(applying, rig)
        XCTAssertEqual(result.reboot, .deliveredNoRestartSeen)
        let late = faults.reboots.filter { $0.atMs >= failedAt + 90_000 }
        XCTAssertTrue(late.isEmpty, "written at or after the deadline: \(late.map { $0.atMs - failedAt })")
        let finished = try XCTUnwrap(applying.finishedAtMs.value)
        XCTAssertLessThan(finished - failedAt, 90_000 + 500)
    }

    /// A broadcast text: something else that writes through the session while the run is going. It
    /// is sent as exempt from the restart hold (only the discard reboot is, in production), since
    /// the hold would otherwise refuse it before it ever took the write lock.
    private func otherSend(_ rig: SessionRig) -> OutgoingPacket {
        OutgoingPacket(
            portNum: Int(PortNum.textMessageApp.rawValue), payload: Data([0xB0]), to: MeshKit.broadcastNode,
            channel: 0, wantAck: false)
    }

    /// Review finding 1 (second hole): the reboot passed the slot wait, but another send holds
    /// the write lock past the deadline. The deadline must take it out of the line: nothing is
    /// written once the lock frees up.
    func testNoRebootIsWrittenAfterTheDeadlineWhileAnotherSendHoldsTheWriteLock() async throws {
        let gate = SendGate()
        let (rig, executor, faults) = await makeRig(sendGate: gate)
        faults.scriptReboots([], then: .answer(restartAfterMs: nil))
        await rig.startAndWaitReady()
        let applying = startApply(rig, executor)
        let first = await waitReal { faults.reboots.count == 1 }
        XCTAssertTrue(first)
        let failedAt = try XCTUnwrap(faults.failedAtMs)
        // Reboots go out every 10 s; the one due at +80 s queues behind this send, which sits in the transport.
        _ = await drive(rig) { rig.clock.nowMs() >= failedAt + 75_000 }
        gate.holdTextPackets()
        let other = Task { try? await rig.session.send(self.otherSend(rig), expectingNode: rig.ownNum, isDiscardReboot: true) }
        let held = await waitReal { gate.heldCount == 1 }
        XCTAssertTrue(held)
        _ = await drive(rig) { rig.clock.nowMs() >= failedAt + 95_000 }
        XCTAssertTrue(applying.done.value, "the run did not end at the deadline: the reboot still waits for the write lock")
        gate.releaseAll()
        _ = await other.value

        let result = try await discard(applying, rig)
        XCTAssertEqual(result.reboot, .deliveredNoRestartSeen)
        let late = faults.reboots.filter { $0.atMs >= failedAt + 90_000 }
        XCTAssertTrue(late.isEmpty, "written at or after the deadline: \(late.map { $0.atMs - failedAt })")
        XCTAssertEqual(faults.reboots.count, 8, "\(faults.reboots.map { $0.atMs - failedAt })")
        let finished = try XCTUnwrap(applying.finishedAtMs.value)
        XCTAssertLessThan(finished - failedAt, 90_000 + 500)
    }

    /// Review finding 1: never delivered, the same way (no answer to any reboot).
    func testNoRebootIsWrittenAfterTheDeadlineWhileAnotherSendHoldsTheWriteLockNeverDelivered() async throws {
        let gate = SendGate()
        let (rig, executor, faults) = await makeRig(sendGate: gate)
        faults.scriptReboots([], then: .swallow)
        await rig.startAndWaitReady()
        let applying = startApply(rig, executor)
        let first = await waitReal { faults.reboots.count == 1 }
        XCTAssertTrue(first)
        let failedAt = try XCTUnwrap(faults.failedAtMs)
        _ = await drive(rig) { rig.clock.nowMs() >= failedAt + 75_000 }
        gate.holdTextPackets()
        let other = Task { try? await rig.session.send(self.otherSend(rig), expectingNode: rig.ownNum, isDiscardReboot: true) }
        let held = await waitReal { gate.heldCount == 1 }
        XCTAssertTrue(held)
        _ = await drive(rig) { rig.clock.nowMs() >= failedAt + 95_000 }
        XCTAssertTrue(applying.done.value, "the run did not end at the deadline: the reboot still waits for the write lock")
        gate.releaseAll()
        _ = await other.value

        let result = try await discard(applying, rig)
        XCTAssertEqual(result.reboot, .neverDelivered)
        let late = faults.reboots.filter { $0.atMs >= failedAt + 90_000 }
        XCTAssertTrue(late.isEmpty, "written at or after the deadline: \(late.map { $0.atMs - failedAt })")
    }

    /// Review finding 1 (first hole): a `QueueStatus` frees the slot just before the deadline,
    /// so the waiting reboot is woken from the slot queue and the deadline's cancel then finds
    /// no slot waiter to cancel. It goes on to wait for the write lock, which another send
    /// holds across the deadline: it must still be taken out of the line, not written later.
    func testSlotFreedJustBeforeTheDeadlineDoesNotWriteTheRebootAfterIt() async throws {
        let gate = SendGate()
        let (rig, executor, faults) = await makeRig(sendGate: gate)
        faults.scriptReboots([], then: .answer(restartAfterMs: nil))
        await rig.startAndWaitReady()
        let applying = startApply(rig, executor)
        let first = await waitReal { faults.reboots.count == 1 }
        XCTAssertTrue(first)
        let failedAt = try XCTUnwrap(faults.failedAtMs)
        // Another send takes the write lock and stays in the transport; then the node's queue fills.
        _ = await drive(rig) { rig.clock.nowMs() >= failedAt + 62_000 }
        gate.holdTextPackets()
        let other = Task { try? await rig.session.send(self.otherSend(rig), expectingNode: rig.ownNum, isDiscardReboot: true) }
        let held = await waitReal { gate.heldCount == 1 }
        XCTAssertTrue(held)
        rig.transport.emit(Fixtures.queueStatus(res: 0, free: 0, meshPacketId: 0))
        // The reboot due at +70 s waits for a slot. The slot comes at +89 s, in the step that crosses +90 s.
        _ = await drive(rig) { rig.clock.nowMs() >= failedAt + 89_000 }
        let handled = rig.events.queueStatuses.count
        rig.transport.emit(Fixtures.queueStatus(res: 0, free: 16, meshPacketId: 0))
        let seen = await waitReal { rig.events.queueStatuses.count > handled }
        XCTAssertTrue(seen)
        _ = await drive(rig) { rig.clock.nowMs() >= failedAt + 95_000 }
        XCTAssertTrue(applying.done.value, "the run did not end at the deadline: the reboot still waits for the write lock")
        gate.releaseAll()
        _ = await other.value

        let result = try await discard(applying, rig)
        XCTAssertEqual(result.reboot, .deliveredNoRestartSeen)
        let late = faults.reboots.filter { $0.atMs >= failedAt + 90_000 }
        XCTAssertTrue(late.isEmpty, "written at or after the deadline: \(late.map { $0.atMs - failedAt })")
    }

    // MARK: Cancelling the apply (review finding 2)

    /// Cancelling the apply stops the reboots at once; the report is where the run had got to
    /// (the node never restarts, so a delivered reboot is "delivered, no restart seen").
    func testCancellingTheApplyStopsTheRebootsAndReportsDelivered() async throws {
        let (rig, executor, faults) = await makeRig()
        faults.scriptReboots([], then: .answer(restartAfterMs: nil))
        await rig.startAndWaitReady()
        let applying = startApply(rig, executor)
        let first = await waitReal { faults.reboots.count == 1 }
        XCTAssertTrue(first)
        let failedAt = try XCTUnwrap(faults.failedAtMs)
        _ = await drive(rig, maxMs: 2_000) { false }  // inside the 10 s between two reboots
        applying.task.cancel()
        let ended = await waitReal { applying.done.value }  // no clock movement: it must not wait for a timer
        XCTAssertTrue(ended, "the run did not return after the cancel")
        let result = try await discard(applying, rig)
        XCTAssertEqual(result.reboot, .deliveredNoRestartSeen)
        XCTAssertTrue(result.reason.contains("cancelled"), result.reason)
        XCTAssertEqual(faults.reboots.count, 1, "written again after the cancel")
        let finished = try XCTUnwrap(applying.finishedAtMs.value)
        XCTAssertLessThan(finished - failedAt, 10_000, "the run kept going after the cancel")
        await rig.settle()
        XCTAssertEqual(rig.clock.sleeperCount, 0, "a timer is still parked after the run ended")
    }

    func testCancellingTheApplyBeforeAnyRebootWasDeliveredReportsNeverDelivered() async throws {
        let (rig, executor, faults) = await makeRig()
        faults.scriptReboots([.swallow], then: .swallow)
        await rig.startAndWaitReady()
        let applying = startApply(rig, executor)
        let first = await waitReal { faults.reboots.count == 1 }
        XCTAssertTrue(first)
        let failedAt = try XCTUnwrap(faults.failedAtMs)
        _ = await drive(rig, maxMs: 2_000) { false }  // waiting for the reboot's answer
        applying.task.cancel()
        let ended = await waitReal { applying.done.value }
        XCTAssertTrue(ended, "the run did not return after the cancel")
        let result = try await discard(applying, rig)
        XCTAssertEqual(result.reboot, .neverDelivered)
        XCTAssertTrue(result.reason.contains("cancelled"), result.reason)
        XCTAssertEqual(faults.reboots.count, 1)
        let finished = try XCTUnwrap(applying.finishedAtMs.value)
        XCTAssertLessThan(finished - failedAt, 10_000)
    }

    /// Cancelling the apply also takes the reboot out of the line for the write lock.
    func testCancellingTheApplyWhileTheRebootWaitsForTheWriteLock() async throws {
        let gate = SendGate()
        let (rig, executor, faults) = await makeRig(sendGate: gate)
        faults.scriptReboots([], then: .answer(restartAfterMs: nil))
        await rig.startAndWaitReady()
        let applying = startApply(rig, executor)
        let first = await waitReal { faults.reboots.count == 1 }
        XCTAssertTrue(first)
        let failedAt = try XCTUnwrap(faults.failedAtMs)
        _ = await drive(rig) { rig.clock.nowMs() >= failedAt + 5_000 }
        gate.holdTextPackets()
        let other = Task { try? await rig.session.send(self.otherSend(rig), expectingNode: rig.ownNum, isDiscardReboot: true) }
        let held = await waitReal { gate.heldCount == 1 }
        XCTAssertTrue(held)
        _ = await drive(rig) { rig.clock.nowMs() >= failedAt + 12_000 }  // the second reboot waits for the lock
        XCTAssertFalse(applying.done.value)
        applying.task.cancel()
        let ended = await waitReal { applying.done.value }
        XCTAssertTrue(ended, "the run did not return after the cancel")
        gate.releaseAll()
        _ = await other.value
        let result = try await discard(applying, rig)
        XCTAssertEqual(result.reboot, .deliveredNoRestartSeen)
        await rig.settle()
        XCTAssertEqual(faults.reboots.count, 1, "the reboot was written after the cancel")
    }

    /// Holds the admin writes whose payload `matches`.
    private func holdAdmin(_ gate: SendGate, _ matches: @escaping @Sendable (AdminMessage) -> Bool) {
        gate.hold { toRadio in
            guard case .packet(let p)? = toRadio.payloadVariant, case .decoded(let d)? = p.payloadVariant,
                  d.portnum == .adminApp, let admin = try? AdminMessage(serializedBytes: d.payload) else { return false }
            return matches(admin)
        }
    }

    /// The reboot was already past the session's cancel check and gets written: the report
    /// says it was written and its answer not awaited, not that it was never sent.
    func testCancelledWhileTheRebootIsInTheTransportReportsItWritten() async throws {
        let gate = SendGate()
        let (rig, executor, faults) = await makeRig(sendGate: gate)
        faults.scriptReboots([], then: .swallow)
        await rig.startAndWaitReady()
        holdAdmin(gate) { if case .rebootSeconds? = $0.payloadVariant { true } else { false } }
        let applying = startApply(rig, executor)
        let held = await waitReal { gate.heldCount == 1 }
        XCTAssertTrue(held)
        applying.task.cancel()
        gate.releaseAll()
        let ended = await waitReal { applying.done.value }
        XCTAssertTrue(ended, "the run did not return after the cancel")
        let result = try await discard(applying, rig)
        XCTAssertEqual(faults.reboots.count, 1, "the held reboot was written")
        XCTAssertFalse(result.reason.contains("not sent"), result.reason)
        XCTAssertTrue(result.reason.contains("reboot written, answer not awaited"), result.reason)
        XCTAssertTrue(result.reason.contains("cancelled"), result.reason)
        XCTAssertEqual(result.reboot, .neverDelivered)
    }

    /// Cancelled while `commit_edit_settings` sits in the transport with its answer lost: the
    /// commit was written, so the report says "sent but not confirmed", with the cancel as
    /// the reason (not a missing QueueStatus), and no re-read is asked of the node.
    func testCancelledWhileTheCommitIsInTheTransportIsUnconfirmedBecauseCancelled() async throws {
        let gate = SendGate()
        let (rig, executor, faults) = await makeRig(failAt: 6, fault: .answerLost, sendGate: gate)
        rig.node.adminReboot = .never
        await rig.startAndWaitReady()
        holdAdmin(gate) { if case .commitEditSettings? = $0.payloadVariant { true } else { false } }
        let applying = startApply(rig, executor)
        let held = await waitReal { gate.heldCount == 1 }
        XCTAssertTrue(held)
        applying.task.cancel()
        gate.releaseAll()
        let ended = await waitReal { applying.done.value }
        XCTAssertTrue(ended, "the run did not return after the cancel")
        guard case .failure(let error) = await applying.task.value else { return XCTFail("apply succeeded") }
        guard case NodeConfigError.commitUnconfirmed(let reason, let reboot) = error else { return XCTFail("\(error)") }
        XCTAssertTrue(reason.contains("cancelled"), reason)
        XCTAssertEqual(reboot, .neverDelivered, "no reboot is written for the cancel")
        XCTAssertFalse(nodeConfigAdminNames(faults.sent).contains("reboot 2"))
        XCTAssertFalse(reason.contains("QueueStatus"), reason)
        XCTAssertEqual(nodeConfigAdminNames(faults.sent).last, "commit", "the commit was written")
        await rig.settle()
        let sequence = wire(rig)
        let commit = try XCTUnwrap(sequence.lastIndex(of: "commit"))
        XCTAssertFalse(sequence[commit...].contains("want"), "a re-read was asked after the commit: \(sequence)")
    }

    /// Cancelled while waiting for the node to start its reboot after an accepted commit: it
    /// stops, and does not ask a node that is about to restart for its config.
    func testCancelledWhileWaitingForTheCommitRebootAsksNoReRead() async throws {
        let (rig, executor, faults) = await makeRig(failAt: nil)
        rig.node.adminReboot = .never
        await rig.startAndWaitReady()
        let applying = startApply(rig, executor)
        let committed = await waitReal { nodeConfigAdminNames(faults.sent).last == "commit" }
        XCTAssertTrue(committed)
        await rig.settle(ms: 150)  // the commit is answered; the run waits for the link to go down
        XCTAssertFalse(applying.done.value)
        let wantsBefore = wire(rig).filter { $0 == "want" }.count
        applying.task.cancel()
        let ended = await waitReal { applying.done.value }
        XCTAssertTrue(ended, "the run did not return after the cancel")
        guard case .failure(let error) = await applying.task.value else { return XCTFail("apply succeeded") }
        XCTAssertTrue(error is CancellationError, "\(error)")
        await rig.settle()
        XCTAssertEqual(wire(rig).filter { $0 == "want" }.count, wantsBefore, "a re-read was asked of a node that is rebooting")
    }

    /// Finding 5: the earliest delivered answer on a connection is the one the restart is
    /// measured from. The repeat answered at +10 s must not make a restart at +10.2 s too early.
    func testRestartIsMeasuredFromTheEarliestDeliveredAnswer() async throws {
        let (rig, executor, faults) = await makeRig()
        faults.scriptReboots([.answer(restartAfterMs: 10_200), .answer(restartAfterMs: nil)])
        await rig.startAndWaitReady()
        // The repeat (+10 s) must be written before the restart (+10.2 s): step finer than that 200 ms gap.
        let result = try await discard(startApply(rig, executor), rig, stepMs: 50)
        XCTAssertEqual(result.reboot, .confirmed)
        XCTAssertEqual(faults.reboots.count, 2, "the early answer was forgotten")
    }

    /// Finding 6: the 10 s and 90 s are the spec's, whatever `writeMs` and `reconnectMs` say.
    func testLoweringTheTimeoutsCannotMakeRebootsMoreFrequent() async throws {
        let rig = await SessionRig.make()
        rig.node.emulatesAdmin = true
        let executor = NodeConfigExecutor(
            session: rig.session, clock: rig.clock, timeouts: .init(writeMs: 1_000, reconnectMs: 20_000))
        let faults = MockAdminFaults(node: rig.node, failAt: failLora, fault: .reject(3))
        faults.scriptReboots([], then: .answer(restartAfterMs: nil))
        faults.install(on: rig.transport, clock: rig.clock)
        await rig.startAndWaitReady()
        let applying = startApply(rig, executor)
        let result = try await discard(applying, rig)
        XCTAssertEqual(result.reboot, .deliveredNoRestartSeen)
        let times = faults.reboots.map(\.atMs)
        XCTAssertEqual(times.count, 9, "\(times)")
        for (a, b) in zip(times, times.dropFirst()) { XCTAssertGreaterThanOrEqual(b - a, 10_000) }
        let failedAt = try XCTUnwrap(faults.failedAtMs)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(applying.finishedAtMs.value) - failedAt, 90_000)
    }

    /// Finding 6: the reason holds what went wrong; the advice about the open transaction is the client's.
    func testTheReasonDoesNotRepeatTheAdviceOrOverclaim() async throws {
        let (rig, executor, faults) = await makeRig()
        faults.scriptReboots([], then: .answer(restartAfterMs: nil))
        await rig.startAndWaitReady()
        let result = try await discard(startApply(rig, executor), rig)
        XCTAssertEqual(result.reboot, .deliveredNoRestartSeen)
        XCTAssertEqual(result.reason, "refused by the node (3)")
    }
}
