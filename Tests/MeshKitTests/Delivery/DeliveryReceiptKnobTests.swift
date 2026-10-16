import XCTest
@testable import MeshKit

/// Brief 4c-C: the receipt experiment knobs (B12, P4-9) and the slot reserve (P4-11). Every knob
/// defaults to today's behaviour and touches receipt envelopes only.
final class DeliveryReceiptKnobTests: XCTestCase {
    private let peerB = DeliveryHarness.peerB
    private func textId(_ n: Int) -> UInt64 { 0x3600_0000_0000_0000 + UInt64(n) }
    private func pair(_ n: Int) -> Receipt { Receipt(fromNode: peerB, msgId: textId(n)) }

    private func readyHarness(config: DeliveryConfig = DeliveryHarness.quietConfig) async -> DeliveryHarness {
        let h = DeliveryHarness(state: .ready(myNodeNum: DeliveryHarness.me), config: config)
        await h.startEngine()
        return h
    }

    private func receive(_ h: DeliveryHarness, _ n: Int) async throws {
        await h.engine.handleInbound(try h.textPacket(from: peerB, text: "t\(n)", id: textId(n)))
    }

    private func envelopes(_ h: DeliveryHarness) async -> [(id: UInt32, msgId: UInt64, packet: OutgoingPacket, batch: ReceiptBatch)] {
        let sent = await h.sender.sent
        let ids = await h.sender.ids
        var out: [(id: UInt32, msgId: UInt64, packet: OutgoingPacket, batch: ReceiptBatch)] = []
        for (packet, id) in zip(sent, ids) {
            if let opened = try? h.open(packet), case .receipts(let batch) = opened.body {
                out.append((id, opened.msgId, packet, batch))
            }
        }
        return out
    }

    /// Every packet that is not a receipts envelope (texts, events, announces).
    private func others(_ h: DeliveryHarness) async -> [OutgoingPacket] {
        await h.sender.sent.filter { packet in
            guard let opened = try? h.open(packet), case .receipts = opened.body else { return true }
            return false
        }
    }

    private func flush(_ h: DeliveryHarness, expecting count: Int) async -> Bool {
        await h.parked()
        await h.advance(h.config.receiptDebounceMs)
        let sent = await eventually { await self.envelopes(h).count == count }
        let booked = await eventually { await h.store.snapshot()?.pendingReceipts.isEmpty == true }
        return sent && booked
    }

    private func sentUpdates(_ c: DeliveryCollector) async -> [DeliveryUpdate] {
        await c.items.filter { if case .receiptsSent = $0 { return true } else { return false } }
    }

    // MARK: Defaults

    func testEveryKnobDefaultsToTheShippedBehaviour() {
        let config = DeliveryConfig()
        XCTAssertEqual(config.receiptJitterMs, 0)
        XCTAssertTrue(config.receiptWantAck, "spec 11 reference default since 0.3.0 (P4-18)")
        XCTAssertNil(config.receiptRepeatAfterMs)
        XCTAssertNil(config.receiptPriority)
        XCTAssertEqual(config.receiptResultWaitMs, 15_000)
        XCTAssertEqual(config.trackedSlotReserve, 4)
        XCTAssertEqual(config.trackedSlotReserve, OutgoingPacket.defaultTrackedSlotReserve)
        XCTAssertNil(OutgoingPacket(payload: Data()).priority)
    }

    func testByDefaultAReceiptGoesWithWantAckWithoutPriorityAndOnTheThreeSecondDebounce() async throws {
        let h = await readyHarness()
        try await receive(h, 1)
        await h.parked()
        await h.advance(2_999)
        await h.settle()
        let early = await envelopes(h).count
        XCTAssertEqual(early, 0)
        await h.advance(1)
        let sent = await eventually { await self.envelopes(h).count == 1 }
        XCTAssertTrue(sent)
        let packet = try unwrapped(await envelopes(h).first?.packet)
        XCTAssertTrue(packet.wantAck, "a default DeliveryConfig writes receipts with want_ack (P4-18)")
        XCTAssertNil(packet.priority)
        XCTAssertEqual(packet.slotReserve, 0)
        await h.advance(120_000)
        await h.settle()
        let once = await envelopes(h).count
        XCTAssertEqual(once, 1, "no repeat by default")
        await h.engine.stop()
    }

    // MARK: Slot reserve (P4-11)

    func testTrackedPacketsCarryTheReserveAndReceiptsZero() async throws {
        for reserve in [OutgoingPacket.defaultTrackedSlotReserve, 2] {
            var config = DeliveryHarness.quietConfig
            config.trackedSlotReserve = reserve
            let h = await readyHarness(config: config)
            _ = try await h.engine.send(text: "text")
            _ = try await h.engine.send(event: .here, ref: "poi:stage")
            let announced = await h.engine.announce(uid: "u1", displayName: "Al")
            guard case .sent = announced else { return XCTFail("announce: \(announced)") }
            let tracked = await eventually { await self.others(h).count == 3 }
            XCTAssertTrue(tracked)
            let reserves = await others(h).map(\.slotReserve)
            XCTAssertEqual(reserves, [reserve, reserve, reserve])
            try await receive(h, 1)
            let sent = await flush(h, expecting: 1)
            XCTAssertTrue(sent)
            let receipt = try unwrapped(await envelopes(h).first?.packet)
            XCTAssertEqual(receipt.slotReserve, 0)
            await h.engine.stop()
        }
    }

    // MARK: Jitter

    func testJitterDelaysTheFlushWithinItsBounds() async throws {
        for (random, due) in [(0.0, Int64(3_000)), (0.5, 4_000), (0.9995, 4_999)] {
            var config = DeliveryHarness.quietConfig
            config.receiptJitterMs = 2_000
            let h = await readyHarness(config: config)
            h.random.value = random
            try await receive(h, 1)
            await h.parked()
            await h.advance(due - 1)
            await h.settle()
            let early = await envelopes(h).count
            XCTAssertEqual(early, 0, "random \(random)")
            await h.advance(1)
            let sent = await eventually { await self.envelopes(h).count == 1 }
            XCTAssertTrue(sent, "random \(random)")
            await h.engine.stop()
        }
    }

    func testJitterAlsoMovesTheTenSecondCap() async throws {
        var config = DeliveryHarness.quietConfig
        config.receiptJitterMs = 2_000
        let h = await readyHarness(config: config)
        for n in 0...5 {
            if n > 0 {
                await h.parked()
                await h.advance(2_000)
            }
            try await receive(h, n + 1)
        }
        await h.parked()
        await h.advance(999)  // 10 999 ms after the first entry
        await h.settle()
        let early = await envelopes(h).count
        XCTAssertEqual(early, 0)
        await h.advance(1)
        let sent = await eventually { await self.envelopes(h).count == 1 }
        XCTAssertTrue(sent)
        let count = try unwrapped(await envelopes(h).first?.batch.receipts.count)
        XCTAssertEqual(count, 6)
        await h.engine.stop()
    }

    // MARK: want_ack and priority

    func testWantAckAndPriorityGoOnReceiptEnvelopesOnly() async throws {
        var config = DeliveryHarness.quietConfig
        config.receiptWantAck = true
        config.receiptPriority = .high
        let h = await readyHarness(config: config)
        _ = try await h.engine.send(text: "text")
        let textSent = await h.waitSent(1)
        XCTAssertTrue(textSent)
        _ = await h.engine.announce(uid: "u1", displayName: "Al")
        let tracked = await eventually { await self.others(h).count == 2 }
        XCTAssertTrue(tracked)
        let plain = await others(h)
        XCTAssertEqual(plain.map(\.wantAck), [true, false], "a text keeps want_ack, an announce keeps none")
        XCTAssertEqual(plain.map(\.priority), [nil, nil])
        try await receive(h, 1)
        let sent = await flush(h, expecting: 1)
        XCTAssertTrue(sent)
        let receipt = try unwrapped(await envelopes(h).first?.packet)
        XCTAssertTrue(receipt.wantAck)
        XCTAssertEqual(receipt.priority, .high)
        await h.engine.stop()
    }

    // MARK: Repeat

    private func repeatConfig() -> DeliveryConfig {
        var config = DeliveryHarness.quietConfig
        config.receiptRepeatAfterMs = 5_000
        return config
    }

    func testARepeatGoesOutOnceFreshlySealedAfterTheDelay() async throws {
        let h = await readyHarness(config: repeatConfig())
        let collector = await h.collect()
        try await receive(h, 1)
        let first = await flush(h, expecting: 1)
        XCTAssertTrue(first)
        await h.parked()
        await h.advance(4_999)
        await h.settle()
        let early = await envelopes(h).count
        XCTAssertEqual(early, 1)
        await h.advance(1)
        let repeated = await eventually { await self.envelopes(h).count == 2 }
        XCTAssertTrue(repeated)
        let all = await envelopes(h)
        XCTAssertEqual(all[1].batch.receipts, [pair(1)])
        XCTAssertNotEqual(all[1].msgId, all[0].msgId, "a new nonce")
        XCTAssertNotEqual(all[1].id, all[0].id, "a new packet id")
        await h.advance(120_000)
        await h.settle()
        let total = await envelopes(h).count
        XCTAssertEqual(total, 2, "a repeat is never repeated")
        let updates = await sentUpdates(collector)
        XCTAssertEqual(updates, [
            .receiptsSent(fromNode: h.me, packetId: all[0].id, receipts: [pair(1)], reads: [], isRepeat: false),
            .receiptsSent(fromNode: h.me, packetId: all[1].id, receipts: [pair(1)], reads: [], isRepeat: true),
        ])
        await collector.stop()
        await h.engine.stop()
    }

    /// N70: spec 11 allows at most one read entry per pair, so a repeat carries the original's
    /// receipt entries only.
    func testARepeatCarriesTheReceiptsOfItsOriginalButNotItsReads() async throws {
        let h = await readyHarness(config: repeatConfig())
        let collector = await h.collect()
        try await receive(h, 1)
        try await receive(h, 2)
        let now = h.clock.nowMs()
        _ = await h.engine.markRead(fromNode: peerB, msgId: textId(1), receivedAtMs: now, now: now)
        let first = await flush(h, expecting: 1)
        XCTAssertTrue(first)
        let original = try unwrapped(await envelopes(h).first?.batch)
        XCTAssertEqual(original.receipts, [pair(1), pair(2)])
        XCTAssertEqual(original.reads, [pair(1)])
        await h.parked()
        await h.advance(5_000)
        let repeated = await eventually { await self.envelopes(h).count == 2 }
        XCTAssertTrue(repeated)
        let copy = try unwrapped(await envelopes(h).last)
        XCTAssertEqual(copy.batch.receipts, [pair(1), pair(2)])
        XCTAssertEqual(copy.batch.reads, [], "no second read entry for the pair")
        let updates = await sentUpdates(collector)
        XCTAssertEqual(updates.last, .receiptsSent(
            fromNode: h.me, packetId: copy.id, receipts: [pair(1), pair(2)], reads: [], isRepeat: true))
        await collector.stop()
        await h.engine.stop()
    }

    func testAReadsOnlyEnvelopeIsNotRepeated() async throws {
        let h = await readyHarness(config: repeatConfig())
        try await receive(h, 1)
        let first = await flush(h, expecting: 1)
        XCTAssertTrue(first)
        await h.parked()
        await h.advance(5_000)
        let repeated = await eventually { await self.envelopes(h).count == 2 }
        XCTAssertTrue(repeated)
        // The receipt went out: the read is queued on its own (spec 11, Otherwise).
        let now = h.clock.nowMs()
        _ = await h.engine.markRead(fromNode: peerB, msgId: textId(1), receivedAtMs: now, now: now)
        let readOnly = await flush(h, expecting: 3)
        XCTAssertTrue(readOnly)
        let batch = try unwrapped(await envelopes(h).last?.batch)
        XCTAssertEqual(batch.receipts, [])
        XCTAssertEqual(batch.reads, [pair(1)])
        await h.advance(120_000)
        await h.settle()
        let total = await envelopes(h).count
        XCTAssertEqual(total, 3, "a reads-only envelope gets no repeat")
        await h.engine.stop()
    }

    func testARepeatIsDroppedWhenTheLinkIsDownOrChangedWhenItIsDue() async throws {
        for comesBack in [false, true] {
            let h = await readyHarness(config: repeatConfig())
            try await receive(h, 1)
            let first = await flush(h, expecting: 1)
            XCTAssertTrue(first)
            await h.sender.setState(.unavailable)
            if comesBack { await h.sender.setState(.ready(myNodeNum: h.me)) }
            await h.settle()
            await h.advance(5_000)
            await h.settle()
            if !comesBack { await h.sender.setState(.ready(myNodeNum: h.me)) }
            await h.advance(60_000)
            await h.settle()
            let total = await envelopes(h).count
            XCTAssertEqual(total, 1, comesBack ? "connection changed" : "link down when due")
            await h.engine.stop()
        }
    }

    func testARepeatIsSkippedWhenALaterEnvelopeCarriedAllItsEntries() async throws {
        let h = await readyHarness(config: repeatConfig())
        let packet = try h.textPacket(from: peerB, text: "t1", id: textId(1))
        await h.engine.handleInbound(packet)
        let first = await flush(h, expecting: 1)
        XCTAssertTrue(first)
        await h.advance(1_000)
        await h.engine.handleInbound(packet)  // re-receipt: the second envelope carries the pair again
        let second = await flush(h, expecting: 2)
        XCTAssertTrue(second)
        await h.parked()
        await h.advance(1_000)  // the first envelope's repeat falls due
        await h.settle()
        let skipped = await envelopes(h).count
        XCTAssertEqual(skipped, 2)
        await h.parked()
        await h.advance(4_000)  // the second envelope's repeat
        let repeated = await eventually { await self.envelopes(h).count == 3 }
        XCTAssertTrue(repeated)
        await h.engine.stop()
    }

    func testARefusedRepeatRestoresNothing() async throws {
        let h = await readyHarness(config: repeatConfig())
        let collector = await h.collect()
        try await receive(h, 1)
        let first = await flush(h, expecting: 1)
        XCTAssertTrue(first)
        let original = try unwrapped(await envelopes(h).first?.id)
        await h.sender.emit(.handedToNode, packetId: original)
        await h.parked()
        await h.advance(5_000)
        let repeated = await eventually { await self.envelopes(h).count == 2 }
        XCTAssertTrue(repeated)
        let repeatId = try unwrapped(await envelopes(h).last?.id)
        await h.sender.emit(.rejectedByNode(code: 32), packetId: repeatId)
        await h.settle()
        let left = await h.store.snapshot()?.pendingReceipts ?? []
        XCTAssertTrue(left.isEmpty)
        let requeued = await collector.items.contains { if case .receiptsRequeued = $0 { return true } else { return false } }
        XCTAssertFalse(requeued)
        await collector.stop()
        await h.engine.stop()
    }

    func testARefusedEnvelopeIsNotRepeated() async throws {
        let h = await readyHarness(config: repeatConfig())
        try await receive(h, 1)
        let first = await flush(h, expecting: 1)
        XCTAssertTrue(first)
        let original = try unwrapped(await envelopes(h).first?.id)
        await h.sender.emit(.rejectedByNode(code: 32), packetId: original)
        let restored = await eventually { await h.store.snapshot()?.pendingReceipts.count == 1 }
        XCTAssertTrue(restored)
        await h.parked()
        await h.advance(9_999)  // past the repeat's 5 s, inside the hold-off
        await h.settle()
        let held = await envelopes(h).count
        XCTAssertEqual(held, 1)
        await h.advance(1)
        let resealed = await eventually { await self.envelopes(h).count == 2 }
        XCTAssertTrue(resealed)
        await h.settle()
        let total = await envelopes(h).count
        XCTAssertEqual(total, 2)
        await h.engine.stop()
    }

    // MARK: Texts and events

    func testTextsAndEventsAreUntouchedByEveryKnob() async throws {
        var config = repeatConfig()
        config.receiptJitterMs = 2_000
        config.receiptWantAck = true
        config.receiptPriority = .high
        let h = await readyHarness(config: config)
        _ = try await h.engine.send(text: "text")
        _ = try await h.engine.send(event: .here, ref: "poi:stage")
        let sent = await eventually { await self.others(h).count == 2 }
        XCTAssertTrue(sent)
        let packets = await others(h)
        XCTAssertEqual(packets.map(\.wantAck), [true, true])
        XCTAssertEqual(packets.map(\.priority), [nil, nil])
        await h.parked()
        await h.advance(19_999)  // the first retry is 20 s away; no repeat, no jitter
        await h.settle()
        let still = await others(h).count
        XCTAssertEqual(still, 2)
        await h.advance(1)
        let retried = await eventually { await self.others(h).count == 4 }
        XCTAssertTrue(retried)
        await h.engine.stop()
    }
}
