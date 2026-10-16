import XCTest
@testable import MeshKit

/// Properties of `docs/briefs/phase4c-S-checklist.md` (spec 11 Receipts, Re-receipts, Read receipts)
/// that no other test pinned on its own. Each test name carries its P-id.
final class DeliveryReceiptChecklistTests: XCTestCase {
    private let peerB = DeliveryHarness.peerB
    private func textId(_ n: Int) -> UInt64 { 0x3800_0000_0000_0000 + UInt64(n) }
    private func pair(_ n: Int) -> Receipt { Receipt(fromNode: peerB, msgId: textId(n)) }

    private func readyHarness() async -> DeliveryHarness {
        let h = DeliveryHarness(state: .ready(myNodeNum: DeliveryHarness.me))
        await h.startEngine()
        return h
    }

    private func textPacket(_ h: DeliveryHarness, _ n: Int) throws -> ReceivedPacket {
        try h.textPacket(from: peerB, text: "t\(n)", id: textId(n))
    }

    private func pending(_ h: DeliveryHarness) async -> [PendingReceipt] {
        await h.store.snapshot()?.pendingReceipts ?? []
    }

    /// The receipt envelopes written so far, with the packet id the sender gave each, opened as `node`.
    private func envelopes(
        _ h: DeliveryHarness, sealedBy node: UInt32? = nil
    ) async -> [(id: UInt32, msgId: UInt64, batch: ReceiptBatch)] {
        let sent = await h.sender.sent
        let ids = await h.sender.ids
        var out: [(id: UInt32, msgId: UInt64, batch: ReceiptBatch)] = []
        for (packet, id) in zip(sent, ids) {
            if let opened = try? h.open(packet, from: node), case .receipts(let batch) = opened.body {
                out.append((id, opened.msgId, batch))
            }
        }
        return out
    }

    private func flush(_ h: DeliveryHarness, expecting count: Int) async -> Bool {
        await h.parked()
        await h.advance(h.config.receiptDebounceMs)
        let sent = await eventually { await self.envelopes(h).count == count }
        let booked = await eventually { await self.pending(h).isEmpty }
        return sent && booked
    }

    private func requeued(_ c: DeliveryCollector) async -> [DeliveryUpdate] {
        await c.items.filter { if case .receiptsRequeued = $0 { return true } else { return false } }
    }

    // MARK: Re-receipts and batching

    func testP5ADuplicateMatchingAPendingEntryRestartsTheDebounceAndStartsNoClock() async throws {
        let h = await readyHarness()
        let packet = try textPacket(h, 1)
        await h.engine.handleInbound(packet)
        await h.parked()
        await h.advance(2_000)
        await h.engine.handleInbound(packet)  // meets its pending receipt
        await h.settle()
        let one = await pending(h).count
        XCTAssertEqual(one, 1, "not added twice")
        await h.parked()
        await h.advance(2_999)  // 4 999 ms after the first copy
        await h.settle()
        let early = await envelopes(h).count
        XCTAssertEqual(early, 0, "the duplicate restarted the 3 s")
        await h.advance(1)
        let sent = await eventually { await self.envelopes(h).count == 1 }
        XCTAssertTrue(sent)
        let drained = await eventually { await self.pending(h).isEmpty }
        XCTAssertTrue(drained)
        // No 20 s clock was started: the next copy is re-receipted at once.
        await h.engine.handleInbound(packet)
        await h.settle()
        let owed = await pending(h).count
        XCTAssertEqual(owed, 1)
        await h.engine.stop()
    }

    func testP6ADuplicateAbsorbedByTheTwentySecondLimitRestartsNoTimer() async throws {
        let h = await readyHarness()
        let packet = try textPacket(h, 1)
        await h.engine.handleInbound(packet)
        let first = await flush(h, expecting: 1)
        XCTAssertTrue(first)
        await h.engine.handleInbound(packet)  // re-receipt: the pair's 20 s clock starts
        let second = await flush(h, expecting: 2)
        XCTAssertTrue(second)

        await h.engine.handleInbound(try textPacket(h, 2))  // due 3 s from now
        await h.parked()
        await h.advance(2_000)
        await h.engine.handleInbound(packet)  // absorbed: inside the 20 s
        await h.settle()
        let left = await pending(h).map(\.msgId)
        XCTAssertEqual(left, [textId(2)], "no entry for the absorbed copy")
        await h.parked()
        await h.advance(999)
        await h.settle()
        let early = await envelopes(h).count
        XCTAssertEqual(early, 2)
        await h.advance(1)  // 3 s after text 2: the absorbed copy moved no timer
        let sent = await eventually { await self.envelopes(h).count == 3 }
        XCTAssertTrue(sent)
        let batch = try unwrapped(await envelopes(h).last?.batch)
        XCTAssertEqual(batch.receipts, [pair(2)])
        await h.engine.stop()
    }

    // MARK: Restore

    func testP8ARestoredEventReceiptNeverGetsAReadEntry() async throws {
        let h = await readyHarness()
        let id = textId(10)
        let event = EventMessage(sentAtMs: h.clock.nowMs(), kind: .here, ref: "poi:gate")
        let payload = try DeliveryHarness.sealEvent(event, from: peerB, msgId: id)
        await h.engine.handleInbound(ReceivedPacket(from: peerB, payload: payload))
        let now = h.clock.nowMs()
        let before = await h.engine.markReadOutcome(fromNode: peerB, msgId: id, receivedAtMs: now, now: now)
        XCTAssertEqual(before, .notSent)
        let first = await flush(h, expecting: 1)
        XCTAssertTrue(first)
        let refused = try unwrapped(await envelopes(h).first)
        await h.sender.emit(.rejectedByNode(code: 32), packetId: refused.id)
        let restored = await eventually { await self.pending(h).count == 1 }
        XCTAssertTrue(restored)
        let later = h.clock.nowMs()
        let after = await h.engine.markReadOutcome(fromNode: peerB, msgId: id, receivedAtMs: later, now: later)
        XCTAssertEqual(after, .notSent)
        let entry = await pending(h).first
        XCTAssertEqual(entry?.read, false)
        await h.parked()
        await h.advance(10_000)
        let resealed = await eventually { await self.envelopes(h).count == 2 }
        XCTAssertTrue(resealed)
        let batch = try unwrapped(await envelopes(h).last?.batch)
        XCTAssertEqual(batch.receipts, [Receipt(fromNode: peerB, msgId: id)])
        XCTAssertEqual(batch.reads, [])
        await h.engine.stop()
    }

    func testP12ARefusalForAPacketIdNoEnvelopeHasChangesNothing() async throws {
        let h = await readyHarness()
        let collector = await h.collect()
        await h.engine.handleInbound(try textPacket(h, 1))
        let first = await flush(h, expecting: 1)
        XCTAssertTrue(first)
        await h.sender.emit(.rejectedByNode(code: 32), packetId: 0xDEAD)
        await h.settle()
        let left = await pending(h)
        XCTAssertTrue(left.isEmpty)
        let events = await requeued(collector)
        XCTAssertTrue(events.isEmpty)
        // No hold-off either: the next receipt goes on the usual 3 s.
        await h.engine.handleInbound(try textPacket(h, 2))
        let next = await flush(h, expecting: 2)
        XCTAssertTrue(next)
        await collector.stop()
        await h.engine.stop()
    }

    /// A refusal's entries are sealed afresh for the node of the moment: the AAD binds `fromNode`, so
    /// the envelope opens only as that node.
    func testP16ARestoredEntryIsSealedUnderTheCurrentNodeNumberWithAFreshPacketId() async throws {
        let h = await readyHarness()
        await h.engine.handleInbound(try textPacket(h, 1))
        let first = await flush(h, expecting: 1)
        XCTAssertTrue(first)
        let refused = try unwrapped(await envelopes(h).first)
        await h.sender.emit(.rejectedByNode(code: 32), packetId: refused.id)
        let restored = await eventually { await self.pending(h).count == 1 }
        XCTAssertTrue(restored)
        let newNode: UInt32 = 0xAAAA_0009
        await h.sender.setState(.ready(myNodeNum: newNode))
        await h.parked()
        await h.advance(10_000)
        let resealed = await eventually { await self.envelopes(h, sealedBy: newNode).count == 1 }
        XCTAssertTrue(resealed, "sealed as the current node")
        let again = try unwrapped(await envelopes(h, sealedBy: newNode).first)
        XCTAssertNotEqual(again.id, 0)
        XCTAssertNotEqual(again.id, refused.id)
        XCTAssertNotEqual(again.msgId, refused.msgId)
        XCTAssertEqual(again.batch.receipts, [pair(1)])
        await h.engine.stop()
    }

    /// The client's own refusals keep the entries, as receipts, and seal nothing; neither starts the
    /// hold-off (the batch is tried again after 5 s).
    func testP21ABatchTheClientRefusesKeepsItsEntriesAndWritesNothing() async throws {
        let cases: [(name: String, gate: PacketSendError?, failure: PacketSendError?)] = [
            ("node restarting", .nodeRestarting, nil),
            ("no free slot", nil, .transportFailed("node queue full")),
        ]
        for refusal in cases {
            let h = await readyHarness()
            if let gate = refusal.gate { await h.sender.setGate(gate) }
            if let failure = refusal.failure { await h.sender.setFailure(failure) }
            await h.engine.handleInbound(try textPacket(h, 1))
            await h.parked(at: h.clock.nowMs() + 3_000)
            await h.advance(3_000)
            for _ in 0..<3 {
                // Refused: tried again 5 s later (an exact park, so each advance lands on it).
                await h.parked(at: h.clock.nowMs() + 5_000)
                await h.advance(5_000)
                await h.settle()
            }
            // The last attempt must be over (the loop sleeping again) before the refusal is lifted,
            // or a slow flush loop meets the lifted gate, sends, and leaves nothing to wait on.
            await h.parked(at: h.clock.nowMs() + 5_000)
            let written = await h.sender.sent.count
            XCTAssertEqual(written, 0, refusal.name)
            let kept = await pending(h)
            XCTAssertEqual(kept.map(\.msgId), [textId(1)], refusal.name)
            XCTAssertEqual(kept.map(\.read), [false], refusal.name)
            await h.sender.setGate(nil)
            await h.sender.setFailure(nil)
            await h.parked(at: h.clock.nowMs() + 5_000)
            await h.advance(5_000)
            let went = await eventually { await self.envelopes(h).count == 1 }
            XCTAssertTrue(went, refusal.name)
            await h.engine.stop()
        }
    }

    func testP23ARoutingReplyAfterTheRefusalRestoresAndDropsNothing() async throws {
        let h = await readyHarness()
        let collector = await h.collect()
        await h.engine.handleInbound(try textPacket(h, 1))
        let first = await flush(h, expecting: 1)
        XCTAssertTrue(first)
        let id = try unwrapped(await envelopes(h).first?.id)
        await h.sender.emit(.rejectedByNode(code: 32), packetId: id)
        let restored = await eventually { await self.pending(h).count == 1 }
        XCTAssertTrue(restored)
        await h.sender.emit(.failed(code: 5, name: "MAX_RETRANSMIT"), packetId: id)
        await h.sender.emit(.tooLarge, packetId: id)
        await h.sender.emit(.rejectedByNode(code: 32), packetId: id)
        await h.settle()
        let left = await pending(h).map(\.msgId)
        XCTAssertEqual(left, [textId(1)], "the restored entry stays, once")
        let events = await requeued(collector)
        XCTAssertEqual(events.count, 1)
        await h.parked()
        await h.advance(10_000)
        let resealed = await eventually { await self.envelopes(h).count == 2 }
        XCTAssertTrue(resealed)
        await collector.stop()
        await h.engine.stop()
    }
}
