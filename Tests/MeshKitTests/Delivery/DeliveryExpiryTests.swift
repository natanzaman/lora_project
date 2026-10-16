import MeshProto
import XCTest
@testable import MeshKit

/// Spec 11 "Expiry" (N21): every text that is neither delivered nor failed fails `expired` when the
/// wall clock is at least 12 h after it was queued (inclusive), in any state and whatever blocks it.
final class DeliveryExpiryTests: XCTestCase {
    private let day12: Int64 = 12 * 3_600_000

    private func readyHarness(config: DeliveryConfig = DeliveryConfig()) async -> DeliveryHarness {
        let h = DeliveryHarness(state: .ready(myNodeNum: DeliveryHarness.me), config: config)
        await h.startEngine()
        return h
    }

    /// Sends one text and brings it to `state` on the node's side; returns its msgId and packet id.
    private func text(_ h: DeliveryHarness, handedTo outcome: PacketOutcome?) async throws -> (msgId: UInt64, packetId: UInt32) {
        let m = try await h.engine.send(text: "unfinished")
        let went = await h.waitSent(1)
        XCTAssertTrue(went)
        let packetId = await h.sender.ids[0]
        if let outcome {
            await h.sender.emit(outcome, packetId: packetId)
            let wanted: DeliveryState = outcome == .heardOnMesh ? .heardOnMesh : .handedToNode
            let reached = await h.waitRecord(m.msgId) { $0.state == wanted }
            XCTAssertTrue(reached)
        }
        return (m.msgId, packetId)
    }

    /// A shorter age for the tests whose text is held by a gate that polls every 5 s: one jump over
    /// 12 h would wake the loop 8640 times. The rule is the same for any `maxOutboundAgeMs`.
    private var shortAge: DeliveryConfig {
        var config = DeliveryConfig()
        config.maxOutboundAgeMs = 10 * 60_000
        return config
    }

    /// Advances to one ms before `start + age`, checks the record is unfinished, then moves the last
    /// ms and checks it failed `expired`. In between it waits until the loop is parked on exactly that
    /// instant (a sleeper registered while the clock jumped would otherwise be late).
    private func expectExpiryExactly(_ h: DeliveryHarness, msgId: UInt64, since start: Int64, age: Int64? = nil) async {
        let age = age ?? day12
        let clock = h.clock
        await h.settle()
        // One sleeper at a time, and the woken loop parked again before the next: `advance` over a
        // polling loop can leave a sleeper registered against a clock that moved while its task was
        // starting. (A fixed number of yields was not enough under load.)
        let target = start + age - 1
        let first = await clock.waitForSleepers(1)
        XCTAssertTrue(first, "the loop never parked")
        while true {
            let mark = clock.registrations
            guard clock.wakeNext(upTo: target) else { break }
            let reparked = await eventually { clock.hasSleeper(after: mark) }
            XCTAssertTrue(reparked, "the woken loop did not park again (now \(clock.nowMs() - start - age))")
            if !reparked { break }
        }
        clock.jump(toMs: target)
        let parked = await eventually {
            if let d = clock.nextDeadline, d <= clock.nowMs() { await clock.advance(byMs: 0) }
            return clock.nextDeadline == start + age
        }
        XCTAssertTrue(parked, "the loop is not waiting for the expiry instant: next \(String(describing: clock.nextDeadline.map { $0 - start - age })), now \(clock.nowMs() - start - age)")
        let before = await h.record(msgId)
        XCTAssertFalse(before?.state.isTerminal ?? true, "expired one ms early: \(String(describing: before))")
        await h.advance(1)
        let expired = await h.waitRecord(msgId) { $0.state == .failed && $0.failure == .expired }
        XCTAssertTrue(expired, "not expired at exactly the age")
    }

    func testAHandedToNodeTextWhileTheGateBlocksExpiresAtExactlyTheAge() async throws {
        let h = await readyHarness(config: shortAge)
        let start = h.clock.nowMs()
        let (msgId, _) = try await text(h, handedTo: .handedToNode)
        await h.sender.setGate(.notConfiguredForCrew)
        await expectExpiryExactly(h, msgId: msgId, since: start, age: 10 * 60_000)
        let rec = await h.record(msgId)
        XCTAssertEqual(rec?.attempts, 1, "a gated text counts no attempt")
        await h.engine.stop()
    }

    func testAHeardOnMeshTextWithTheLinkDownExpires() async throws {
        let h = await readyHarness()
        let start = h.clock.nowMs()
        let (msgId, _) = try await text(h, handedTo: .heardOnMesh)
        await h.sender.setState(.unavailable)
        await h.settle()
        await expectExpiryExactly(h, msgId: msgId, since: start)
        await h.engine.stop()
    }

    func testAQueuedTextExpiresAtExactlyTheAgeWhateverBlocksIt() async throws {
        // Link down, never sent: the real 12 h.
        XCTAssertEqual(day12, DeliveryConfig().maxOutboundAgeMs)
        let down = DeliveryHarness()
        await down.startEngine()
        let start = down.clock.nowMs()
        let m = try await down.engine.send(text: "offline")
        await expectExpiryExactly(down, msgId: m.msgId, since: start)
        await down.engine.stop()

        // The gate refuses it throughout.
        let gated = await readyHarness(config: shortAge)
        await gated.sender.setGate(.notConfiguredForCrew)
        let gatedStart = gated.clock.nowMs()
        let g = try await gated.engine.send(text: "gated")
        await expectExpiryExactly(gated, msgId: g.msgId, since: gatedStart, age: 10 * 60_000)
        let sent = await gated.sender.sent
        XCTAssertTrue(sent.isEmpty)
        await gated.engine.stop()
    }

    /// An unknown node number (`ready(0)`) holds a text back like a down link.
    func testATextWhileTheNodeNumberIsUnknownExpires() async throws {
        let h = DeliveryHarness(state: .ready(myNodeNum: 0))
        await h.startEngine()
        let start = h.clock.nowMs()
        let m = try await h.engine.send(text: "who am i")
        await expectExpiryExactly(h, msgId: m.msgId, since: start)
        let sent = await h.sender.sent
        XCTAssertTrue(sent.isEmpty)
        await h.engine.stop()
    }

    /// Expiry wins over a retry that falls due at the same instant: with a 60 s age the third
    /// attempt (due at +60 s with no jitter) is never written.
    func testExpiryWinsOverARetryDueAtTheSameInstant() async throws {
        var config = DeliveryConfig()
        config.maxOutboundAgeMs = 60_000
        let h = await readyHarness(config: config)
        let m = try await h.engine.send(text: "race")
        let first = await h.waitSent(1)
        XCTAssertTrue(first)
        await h.parked()
        await h.advance(20_000)
        let second = await h.waitSent(2)
        XCTAssertTrue(second)
        let rec = await h.record(m.msgId)
        XCTAssertEqual(rec?.nextAttemptAtMs, rec.map { $0.sentAtMs + 60_000 }, "the retry must fall due at the expiry instant")
        await h.parked()
        await h.advance(40_000)
        let expired = await h.waitRecord(m.msgId) { $0.failure == .expired }
        XCTAssertTrue(expired)
        await h.settle()
        let sent = await h.sender.sent
        XCTAssertEqual(sent.count, 2, "a third attempt was written at the expiry instant")
        let after = await h.record(m.msgId)
        XCTAssertEqual(after?.attempts, 2)
        await h.engine.stop()
    }

    /// After expiry nothing is written and late results change nothing.
    func testLateResultsAfterExpiryChangeNothingAndNothingIsWritten() async throws {
        let h = await readyHarness()
        let start = h.clock.nowMs()
        let (msgId, packetId) = try await text(h, handedTo: nil)
        await h.sender.setState(.unavailable)
        await h.settle()
        await expectExpiryExactly(h, msgId: msgId, since: start)
        let expired = await h.record(msgId)

        // The link is back, and the node answers the old attempt.
        await h.sender.setState(.ready(myNodeNum: DeliveryHarness.me))
        await h.sender.emit(.handedToNode, packetId: packetId)
        await h.sender.emit(.heardOnMesh, packetId: packetId)
        await h.sender.emit(.rejectedByNode(code: 5), packetId: packetId)
        await h.sender.emit(.tooLarge, packetId: packetId)
        await h.settle()
        await h.advance(10 * 60_000)
        await h.settle()
        let after = await h.record(msgId)
        XCTAssertEqual(after, expired, "a late result changed the expired record")
        XCTAssertEqual(after?.failure, .expired)
        let sent = await h.sender.sent
        XCTAssertEqual(sent.count, 1, "written after expiry")
        await h.engine.stop()
    }

    /// A later receipt still turns failed(expired) into delivered, as for every failed text.
    func testAReceiptAfterExpiryDeliversTheText() async throws {
        let h = await readyHarness(config: shortAge)
        let start = h.clock.nowMs()
        let (msgId, _) = try await text(h, handedTo: .handedToNode)
        await h.sender.setGate(.notConfiguredForCrew)
        await expectExpiryExactly(h, msgId: msgId, since: start, age: 10 * 60_000)
        await h.engine.handleInbound(try h.receiptsPacket(
            from: DeliveryHarness.peerB, [Receipt(fromNode: h.me, msgId: msgId)]))
        let delivered = await h.waitRecord(msgId) { $0.state == .delivered && $0.failure == nil }
        XCTAssertTrue(delivered)
        await h.engine.stop()
    }

    /// The check also runs when the engine starts, before any write, for every state.
    func testTheCheckRunsAtStartBeforeAnyWrite() async throws {
        let clock = ManualClock()
        let now = clock.nowMs()
        func record(_ id: UInt64, _ state: DeliveryState, attempts: Int, age: Int64) -> OutboundMessage {
            OutboundMessage(
                msgId: id, text: "old", sentAtMs: now - age, state: state, attempts: attempts,
                nextAttemptAtMs: now - 1_000, updatedAtMs: now - 1_000,
                nonce: DeliveryNonces.nonce(forMsgId: id), sealedFromNode: state == .queued ? nil : DeliveryHarness.me)
        }
        let snapshot = DeliverySnapshot(outbound: [
            record(1, .queued, attempts: 0, age: day12),
            record(2, .handedToNode, attempts: 2, age: day12 + 5),
            record(3, .heardOnMesh, attempts: 5, age: day12 + 1),
            record(4, .handedToNode, attempts: 1, age: day12 - 1),
        ])
        let h = DeliveryHarness(
            state: .ready(myNodeNum: DeliveryHarness.me), clock: clock,
            store: DeliveryStoreBox(InMemoryDeliveryStore(snapshot: snapshot)))
        await h.startEngine()
        for id: UInt64 in [1, 2, 3] {
            let expired = await h.waitRecord(id) { $0.state == .failed && $0.failure == .expired }
            XCTAssertTrue(expired, "record \(id)")
        }
        let wrote = await h.waitSent(1)
        XCTAssertTrue(wrote)
        await h.settle()
        let sent = await h.sender.sent
        // Only the record still inside its 12 h may be written (4: due, one ms short of expiry).
        XCTAssertEqual(try sent.map { try h.open($0).msgId }, [4], "an expired text was written")
        let stored = await h.store.snapshot()
        XCTAssertEqual(stored?.outbound.filter { $0.failure == .expired }.count, 3, "the expiry was persisted")
        await h.engine.stop()
    }

    /// A retry that waits for a free slot in the node's queue when the text expires must never be
    /// written afterwards: the engine cancels the send at the expiry instant (spec 11 "Expiry").
    func testARetryWaitingForANodeSlotIsNotWrittenAfterExpiry() async throws {
        let key = DeliveryHarness.testKey
        let rig = await SessionRig.make()
        rig.node.emulatesAdmin = true
        var fw = rig.node.firmware
        fw.channels[0] = Channel()
        NodeConfigStep.apply(
            NodeConfigChannelWrite(
                index: 0, role: .primary, name: key.channelName, psk: key.channelPSK, positionPrecision: 32),
            to: &fw.channels[0])
        rig.node.firmware = fw
        rig.node.queueFree = 0  // every answer says the queue is full
        await rig.startAndWaitReady()
        var config = DeliveryConfig()
        config.maxOutboundAgeMs = 20_001  // the second attempt falls due 1 ms before expiry
        let engine = DeliveryEngine(
            cipher: CrewCipher(crewKey: key), sender: rig.session, store: InMemoryDeliveryStore(), clock: rig.clock,
            config: config, random: { 0.5 })
        await engine.start()
        let start = rig.clock.nowMs()
        let m = try await engine.send(text: "slot wait")
        @Sendable func texts() -> Int { rig.node.packetsReceived.filter { $0.decoded.portnum == .privateApp }.count }
        let first = await eventually { texts() == 1 }
        XCTAssertTrue(first)
        // The first attempt is answered "queue full": the retry at +20 s waits for a slot.
        let waiting = await eventually { rig.clock.nextDeadline == start + 20_000 }
        XCTAssertTrue(waiting)
        await rig.advance(20_000)
        let retrying = await eventually { await engine.message(msgId: m.msgId)?.attempts == 2 }
        XCTAssertTrue(retrying, "the retry never started")
        await rig.settle(ms: 100)
        XCTAssertEqual(texts(), 1, "the retry was written without a free slot")
        let timer = await eventually { rig.clock.nextDeadline == start + 20_001 }
        XCTAssertTrue(timer, "nothing is waiting for the expiry instant")
        await rig.advance(2)  // 1 ms past the expiry
        let expired = await eventually { await engine.message(msgId: m.msgId)?.failure == .expired }
        XCTAssertTrue(expired)

        // The node has room again: the cancelled retry must not be written.
        rig.emit([.fromRadio(Fixtures.queueStatus(res: 0, free: 16, meshPacketId: 0))])
        await rig.settle(ms: 150)
        XCTAssertEqual(texts(), 1, "an envelope was written after the text expired")
        let record = await engine.message(msgId: m.msgId)
        XCTAssertEqual(record?.state, .failed)
        XCTAssertEqual(record?.failure, .expired)
        XCTAssertEqual(record?.attempts, 1, "the attempt that never left the phone was kept")
        await engine.stop()
        await rig.stop()
    }
}
