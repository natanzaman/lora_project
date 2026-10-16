import XCTest
@testable import MeshKit

/// Brief 4c-C, S2 (spec 11 Receipts, P4-8): a `Receipts` envelope the node refuses keeps its
/// entries, which are sealed afresh once the hold-off of `10 s x J` has passed. Every pending
/// list here is read from the store, so restored entries are also shown to be persisted.
final class DeliveryReceiptRefusalTests: XCTestCase {
    private let peerB = DeliveryHarness.peerB
    private func textId(_ n: Int) -> UInt64 { 0x3500_0000_0000_0000 + UInt64(n) }
    private func pair(_ n: Int) -> Receipt { Receipt(fromNode: peerB, msgId: textId(n)) }

    private func readyHarness(config: DeliveryConfig = DeliveryHarness.quietConfig) async -> DeliveryHarness {
        let h = DeliveryHarness(state: .ready(myNodeNum: DeliveryHarness.me), config: config)
        await h.startEngine()
        return h
    }

    private func receive(_ h: DeliveryHarness, _ n: Int) async throws {
        await h.engine.handleInbound(try h.textPacket(from: peerB, text: "t\(n)", id: textId(n)))
    }

    private func pending(_ h: DeliveryHarness) async -> [PendingReceipt] {
        await h.store.snapshot()?.pendingReceipts ?? []
    }

    /// The receipt envelopes written so far, with the packet id the sender gave each.
    private func envelopes(_ h: DeliveryHarness) async -> [(id: UInt32, msgId: UInt64, batch: ReceiptBatch)] {
        let sent = await h.sender.sent
        let ids = await h.sender.ids
        var out: [(id: UInt32, msgId: UInt64, batch: ReceiptBatch)] = []
        for (packet, id) in zip(sent, ids) {
            if let opened = try? h.open(packet), case .receipts(let batch) = opened.body {
                out.append((id, opened.msgId, batch))
            }
        }
        return out
    }

    /// Lets the 3 s debounce run out and waits for the `count`-th envelope and an empty queue.
    private func flush(_ h: DeliveryHarness, expecting count: Int) async -> Bool {
        await h.parked()
        await h.advance(h.config.receiptDebounceMs)
        let sent = await eventually { await self.envelopes(h).count == count }
        let booked = await eventually { await self.pending(h).isEmpty }
        return sent && booked
    }

    private func refuse(_ h: DeliveryHarness, _ id: UInt32, code: Int = 32) async {
        await h.sender.emit(.rejectedByNode(code: code), packetId: id)
    }

    private func requeued(_ c: DeliveryCollector) async -> [DeliveryUpdate] {
        await c.items.filter { if case .receiptsRequeued = $0 { return true } else { return false } }
    }

    // MARK: Restore

    func testARefusedEnvelopeKeepsItsEntriesAndIsSealedAfreshAfterTheHoldOff() async throws {
        let h = await readyHarness()
        let collector = await h.collect()
        try await receive(h, 1)
        let queuedAt = h.clock.nowMs()
        _ = await h.engine.markRead(fromNode: peerB, msgId: textId(1), receivedAtMs: queuedAt, now: queuedAt)
        try await receive(h, 2)
        let first = await flush(h, expecting: 1)
        XCTAssertTrue(first)
        let refused = try unwrapped(await envelopes(h).first)

        await refuse(h, refused.id)
        let restored = await eventually { await self.pending(h).count == 2 }
        XCTAssertTrue(restored)
        let entries = await pending(h)
        XCTAssertEqual(entries.map(\.msgId), [textId(1), textId(2)])
        XCTAssertEqual(entries.map(\.read), [true, false])
        XCTAssertEqual(entries.map(\.withReceipt), [true, false])
        XCTAssertEqual(entries.map(\.firstArrivedAtMs), [queuedAt, queuedAt], "restored entries keep their age")
        let events = await requeued(collector)
        XCTAssertEqual(events, [.receiptsRequeued(packetId: refused.id, receipts: 2, reads: 1)])

        // The hold-off is 10 s x J; J is 1 at random 0.5.
        await h.parked()
        await h.advance(9_999)
        await h.settle()
        let held = await envelopes(h).count
        XCTAssertEqual(held, 1)
        await h.advance(1)
        let resealed = await eventually { await self.envelopes(h).count == 2 }
        XCTAssertTrue(resealed)
        let again = try unwrapped(await envelopes(h).last)
        XCTAssertNotEqual(again.id, refused.id, "a new packet id")
        XCTAssertNotEqual(again.msgId, refused.msgId, "a new nonce")
        XCTAssertEqual(again.batch.receipts, [pair(1), pair(2)])
        XCTAssertEqual(again.batch.reads, [pair(1)])
        let drained = await eventually { await self.pending(h).isEmpty }
        XCTAssertTrue(drained)
        await collector.stop()
        await h.engine.stop()
    }

    func testTheHoldOffIsTenSecondsTimesAJitterDrawnForEachRefusal() async throws {
        let h = await readyHarness()
        for (round, random) in [(1, 0.0), (2, 1.0)] {
            try await receive(h, round)
            let sent = await flush(h, expecting: 2 * round - 1)
            XCTAssertTrue(sent)
            h.random.value = random
            let refused = try unwrapped(await envelopes(h).last)
            await refuse(h, refused.id)
            let restored = await eventually { await self.pending(h).count == 1 }
            XCTAssertTrue(restored)
            let holdOff = h.config.rejectedDelayMs(random: random)  // 7.5 s, then 12.5 s
            await h.parked()
            await h.advance(holdOff - 1)
            await h.settle()
            let held = await envelopes(h).count
            XCTAssertEqual(held, 2 * round - 1, "round \(round)")
            await h.advance(1)
            let resealed = await eventually { await self.envelopes(h).count == 2 * round }
            XCTAssertTrue(resealed, "round \(round)")
            let drained = await eventually { await self.pending(h).isEmpty }
            XCTAssertTrue(drained)
            h.random.value = 0.5
        }
        await h.engine.stop()
    }

    func testAnEntryWhoseThirtyMinutesHavePassedAtTheRefusalIsDropped() async throws {
        var config = DeliveryHarness.quietConfig
        config.receiptMaxAgeMs = 12_000  // stands in for 30 min
        let h = await readyHarness(config: config)
        let queuedAt = h.clock.nowMs()
        try await receive(h, 1)
        await h.advance(1)
        try await receive(h, 2)
        let sent = await flush(h, expecting: 1)
        XCTAssertTrue(sent)
        let refused = try unwrapped(await envelopes(h).first)
        await h.advance(queuedAt + 12_000 - h.clock.nowMs())  // text 1 is 12 000 ms old, text 2 11 999 ms
        await refuse(h, refused.id)
        let restored = await eventually { await self.pending(h).count == 1 }
        XCTAssertTrue(restored)
        let left = await pending(h).map(\.msgId)
        XCTAssertEqual(left, [textId(2)])
        await h.engine.stop()
    }

    // MARK: What does not restore

    func testAnEnvelopeTheNodeTookIsDoneWithEvenIfARefusalFollows() async throws {
        let h = await readyHarness()
        let collector = await h.collect()
        try await receive(h, 1)
        let sent = await flush(h, expecting: 1)
        XCTAssertTrue(sent)
        let id = try unwrapped(await envelopes(h).first?.id)
        await h.sender.emit(.handedToNode, packetId: id)
        await refuse(h, id)
        await h.settle()
        let left = await pending(h)
        XCTAssertTrue(left.isEmpty)
        await h.advance(60_000)
        await h.settle()
        let count = await envelopes(h).count
        XCTAssertEqual(count, 1)
        let events = await requeued(collector)
        XCTAssertTrue(events.isEmpty)
        await collector.stop()
        await h.engine.stop()
    }

    func testOnlyTheFirstRefusalOfAnEnvelopeCounts() async throws {
        let h = await readyHarness()
        let collector = await h.collect()
        try await receive(h, 1)
        let sent = await flush(h, expecting: 1)
        XCTAssertTrue(sent)
        let id = try unwrapped(await envelopes(h).first?.id)
        await refuse(h, id)
        await refuse(h, id, code: 1)
        await h.settle()
        let left = await pending(h)
        XCTAssertEqual(left.count, 1)
        let events = await requeued(collector)
        XCTAssertEqual(events.count, 1)
        await h.parked()
        await h.advance(10_000)
        let resealed = await eventually { await self.envelopes(h).count == 2 }
        XCTAssertTrue(resealed)
        await h.advance(120_000)
        await h.settle()
        let total = await envelopes(h).count
        XCTAssertEqual(total, 2)
        await collector.stop()
        await h.engine.stop()
    }

    func testAPairCarriedByALaterEnvelopeIsNotRestoredByALateRefusal() async throws {
        let h = await readyHarness()
        let collector = await h.collect()
        try await receive(h, 1)
        let first = await flush(h, expecting: 1)
        XCTAssertTrue(first)
        let refused = try unwrapped(await envelopes(h).first)
        await h.advance(1_000)
        try await receive(h, 1)  // the sender retried: a re-receipt, written as a second envelope
        let second = await flush(h, expecting: 2)
        XCTAssertTrue(second)
        await refuse(h, refused.id)  // 4 s after the first write: still inside the 15 s wait
        let answered = await eventually { await self.requeued(collector).count == 1 }
        XCTAssertTrue(answered)
        let left = await pending(h)
        XCTAssertTrue(left.isEmpty, "the later envelope carried the pair")
        let events = await requeued(collector)
        XCTAssertEqual(events, [.receiptsRequeued(packetId: refused.id, receipts: 0, reads: 0)])
        await collector.stop()
        await h.engine.stop()
    }

    func testAPairAlreadyPendingKeepsItsOwnEntryAndAge() async throws {
        let h = await readyHarness()
        try await receive(h, 1)
        let first = await flush(h, expecting: 1)
        XCTAssertTrue(first)
        let refused = try unwrapped(await envelopes(h).first)
        await h.advance(1_000)
        try await receive(h, 1)  // re-receipt pending, not written yet
        let reReceiptAt = h.clock.nowMs()
        await refuse(h, refused.id)
        await h.settle()
        let left = await pending(h)
        XCTAssertEqual(left.map(\.msgId), [textId(1)], "not doubled")
        XCTAssertEqual(left.map(\.firstArrivedAtMs), [reReceiptAt])
        await h.engine.stop()
    }

    func testARefusalAfterTheLinkWasLostIsIgnored() async throws {
        for viaOutcome in [false, true] {
            let h = await readyHarness()
            try await receive(h, 1)
            let first = await flush(h, expecting: 1)
            XCTAssertTrue(first)
            let id = try unwrapped(await envelopes(h).first?.id)
            if viaOutcome {
                await h.sender.emit(.linkLost, packetId: id)
            } else {
                await h.sender.setState(.unavailable)
                await h.sender.setState(.ready(myNodeNum: h.me))
            }
            await refuse(h, id)
            await h.settle()
            let left = await pending(h)
            XCTAssertTrue(left.isEmpty, viaOutcome ? "after linkLost" : "after a reconnect")
            // No hold-off either: the next receipt goes out on the usual 3 s.
            try await receive(h, 2)
            let next = await flush(h, expecting: 2)
            XCTAssertTrue(next)
            await h.engine.stop()
        }
    }

    func testTheWaitForTheAnswerLastsFifteenSecondsAfterTheWrite() async throws {
        for (delay, restores) in [(Int64(15_000), true), (15_001, false)] {
            let h = await readyHarness()
            try await receive(h, 1)
            let first = await flush(h, expecting: 1)
            XCTAssertTrue(first)
            let id = try unwrapped(await envelopes(h).first?.id)
            await h.advance(delay)
            await refuse(h, id)
            await h.settle()
            let left = await pending(h).count
            XCTAssertEqual(left, restores ? 1 : 0, "refusal \(delay) ms after the write")
            await h.engine.stop()
        }
    }

    func testTooLargeDropsTheEntriesAndStartsNoHoldOff() async throws {
        let h = await readyHarness()
        try await receive(h, 1)
        let first = await flush(h, expecting: 1)
        XCTAssertTrue(first)
        let id = try unwrapped(await envelopes(h).first?.id)
        await h.sender.emit(.tooLarge, packetId: id)
        await refuse(h, id)
        await h.settle()
        let left = await pending(h)
        XCTAssertTrue(left.isEmpty)
        try await receive(h, 2)
        let next = await flush(h, expecting: 2)
        XCTAssertTrue(next, "no hold-off")
        await h.engine.stop()
    }

    func testARoutingFailureChangesNothingAndARefusalAfterItStillRestores() async throws {
        let h = await readyHarness()
        try await receive(h, 1)
        let first = await flush(h, expecting: 1)
        XCTAssertTrue(first)
        let id = try unwrapped(await envelopes(h).first?.id)
        await h.sender.emit(.failed(code: 5, name: "MAX_RETRANSMIT"), packetId: id)
        await h.settle()
        let none = await pending(h)
        XCTAssertTrue(none.isEmpty)
        await refuse(h, id)
        let restored = await eventually { await self.pending(h).count == 1 }
        XCTAssertTrue(restored)
        await h.engine.stop()
    }

    func testARefusalThatBeatsTheEndOfTheWriteStillRestores() async throws {
        let h = await readyHarness()
        await h.sender.setEarlyOutcomes([.rejectedByNode(code: 32)])
        try await receive(h, 1)
        await h.parked()
        await h.advance(h.config.receiptDebounceMs)
        let written = await eventually { await self.envelopes(h).count == 1 }
        XCTAssertTrue(written)
        await h.sender.setEarlyOutcomes([])
        let restored = await eventually { await self.pending(h).count == 1 }
        XCTAssertTrue(restored)
        await h.engine.stop()
    }

    func testWithReadsOffARestoredReadIsDroppedAndItsReceiptKept() async throws {
        let h = await readyHarness()
        try await receive(h, 1)
        let now = h.clock.nowMs()
        _ = await h.engine.markRead(fromNode: peerB, msgId: textId(1), receivedAtMs: now, now: now)
        let first = await flush(h, expecting: 1)
        XCTAssertTrue(first)
        let refused = try unwrapped(await envelopes(h).first)
        XCTAssertEqual(refused.batch.reads, [pair(1)])
        await h.engine.setSendsReads(false)
        await refuse(h, refused.id)
        let restored = await eventually { await self.pending(h).count == 1 }
        XCTAssertTrue(restored)
        let entry = await pending(h).first
        XCTAssertEqual(entry?.read, false)
        await h.parked()
        await h.advance(10_000)
        let resealed = await eventually { await self.envelopes(h).count == 2 }
        XCTAssertTrue(resealed)
        let again = try unwrapped(await envelopes(h).last?.batch)
        XCTAssertEqual(again.receipts, [pair(1)])
        XCTAssertEqual(again.reads, [])
        await h.engine.stop()
    }

    // MARK: Hold-off

    func testTheHoldOffHoldsNewArrivalsThenFlushesEverythingAtOnce() async throws {
        let h = await readyHarness()
        try await receive(h, 1)
        let first = await flush(h, expecting: 1)
        XCTAssertTrue(first)
        let refusedAt = h.clock.nowMs()
        await refuse(h, try unwrapped(await envelopes(h).first?.id))
        let restored = await eventually { await self.pending(h).count == 1 }
        XCTAssertTrue(restored)
        await h.parked()  // the hold-off end is the flush loop's deadline now
        await h.advance(1_000)
        try await receive(h, 2)  // its 3 s would end inside the hold-off
        await h.parked()
        await h.advance(refusedAt + 9_999 - h.clock.nowMs())
        await h.settle()
        let held = await envelopes(h).count
        XCTAssertEqual(held, 1)
        await h.advance(1)
        let sent = await eventually { await self.envelopes(h).count == 2 }
        XCTAssertTrue(sent)
        let batch = try unwrapped(await envelopes(h).last?.batch)
        XCTAssertEqual(batch.receipts, [pair(1), pair(2)], "oldest first")
        await h.engine.stop()
    }

    /// Review 1 (R1-1): a refusal that restores nothing still ends its hold-off with "flush everything
    /// at once"; an entry queued during the hold-off goes at its end, not on its own 3 s.
    func testARefusalThatRestoresNothingStillFlushesAtTheEndOfItsHoldOff() async throws {
        let h = await readyHarness()
        let collector = await h.collect()
        try await receive(h, 1)
        let first = await flush(h, expecting: 1)
        XCTAssertTrue(first)
        let refused = try unwrapped(await envelopes(h).first)
        await h.advance(1_000)
        try await receive(h, 1)  // a re-receipt, written in a second envelope
        let second = await flush(h, expecting: 2)
        XCTAssertTrue(second)
        let refusedAt = h.clock.nowMs()
        await refuse(h, refused.id)
        let answered = await eventually { await self.requeued(collector).count == 1 }
        XCTAssertTrue(answered)
        let events = await requeued(collector)
        XCTAssertEqual(events, [.receiptsRequeued(packetId: refused.id, receipts: 0, reads: 0)])
        await h.settle()  // the flush pass runs with nothing pending

        await h.advance(9_000)
        try await receive(h, 2)  // its 3 s would end at refusal + 12 s
        await h.parked()
        await h.advance(999)  // refusal + 9 999 ms
        await h.settle()
        let held = await envelopes(h).count
        XCTAssertEqual(held, 2)
        await h.advance(1)  // refusal + 10 000 ms: the hold-off ends (J = 1)
        let sent = await eventually { await self.envelopes(h).count == 3 }
        XCTAssertTrue(sent, "flushed at the end of the hold-off, not at its own debounce")
        XCTAssertEqual(h.clock.nowMs(), refusedAt + 10_000)
        let batch = try unwrapped(await envelopes(h).last?.batch)
        XCTAssertEqual(batch.receipts, [pair(2)])
        await collector.stop()
        await h.engine.stop()
    }

    /// The flush-all of a hold-off covers what was pending at its end, not an arrival after it.
    func testAnArrivalAfterTheHoldOffEndedWaitsForItsOwnDebounce() async throws {
        let h = await readyHarness()
        let collector = await h.collect()
        try await receive(h, 1)
        let first = await flush(h, expecting: 1)
        XCTAssertTrue(first)
        let refused = try unwrapped(await envelopes(h).first)
        await h.advance(1_000)
        try await receive(h, 1)
        let second = await flush(h, expecting: 2)
        XCTAssertTrue(second)
        await refuse(h, refused.id)
        let answered = await eventually { await self.requeued(collector).count == 1 }
        XCTAssertTrue(answered)
        await h.settle()
        await h.advance(10_000 + 5_000)  // 5 s past the end of the hold-off, nothing pending
        try await receive(h, 2)
        await h.parked()
        await h.advance(h.config.receiptDebounceMs - 1)
        await h.settle()
        let held = await envelopes(h).count
        XCTAssertEqual(held, 2, "not flushed at once")
        await h.advance(1)
        let sent = await eventually { await self.envelopes(h).count == 3 }
        XCTAssertTrue(sent)
        await collector.stop()
        await h.engine.stop()
    }

    func testTwelveEntriesAtTheEndOfTheHoldOffGoOutAsTenAndTwoAtOnce() async throws {
        let h = await readyHarness()
        for n in 1...10 { try await receive(h, n) }
        let first = await flush(h, expecting: 1)
        XCTAssertTrue(first)
        await refuse(h, try unwrapped(await envelopes(h).first?.id))
        let restored = await eventually { await self.pending(h).count == 10 }
        XCTAssertTrue(restored)
        await h.parked()  // the hold-off end is the flush loop's deadline now
        await h.advance(1_000)
        for n in 11...12 { try await receive(h, n) }
        await h.parked()
        await h.advance(9_000)
        let sent = await eventually { await self.envelopes(h).count == 3 }
        XCTAssertTrue(sent)
        let batches = await envelopes(h).dropFirst().map(\.batch.receipts)
        XCTAssertEqual(batches, [(1...10).map(pair), [pair(11), pair(12)]])
        let ids = await envelopes(h).map(\.id)
        XCTAssertEqual(Set(ids).count, 3)
        await h.engine.stop()
    }

    /// N71: the second chunk of a flush, still waiting inside `sender.send` for a free node slot
    /// when the first chunk is refused, is cancelled by the hold-off: nothing is written inside it
    /// (spec 11), its entries stay pending, and both chunks' entries go out together at its end.
    func testAChunkWaitingForASlotWhenTheFirstIsRefusedIsNotWrittenInsideTheHoldOff() async throws {
        try await assertAWaitingChunkIsHeldThroughTheHoldOff(config: DeliveryHarness.quietConfig)
    }

    /// Exit review M5: the same with a 2 s hold-off, shorter than the 5 s retry block a failed
    /// write sets. A cancelled send must not set that block, or everything would go out 5 s after
    /// the cancel instead of at the end of the hold-off.
    func testAChunkCancelledByAShortHoldOffGoesOutAtItsEndNotAfterTheRetryBlock() async throws {
        var config = DeliveryHarness.quietConfig
        config.rejectedRetryDelayMs = 2_000
        config.jitterFraction = 0
        XCTAssertLessThan(config.rejectedDelayMs(random: 0.5), config.sendErrorRetryDelayMs)
        try await assertAWaitingChunkIsHeldThroughTheHoldOff(config: config)
    }

    private func assertAWaitingChunkIsHeldThroughTheHoldOff(config: DeliveryConfig) async throws {
        let h = await readyHarness(config: config)
        await h.sender.setSlotWait(afterWrites: 1)  // the first envelope takes the last free slot
        for n in 1...12 {
            try await receive(h, n)
            await h.advance(1)  // distinct ages, so "oldest first" fixes the order
        }
        await h.parked()
        await h.advance(h.config.receiptDebounceMs)
        let firstWritten = await eventually { await self.envelopes(h).count == 1 }
        XCTAssertTrue(firstWritten)
        let secondWaiting = await eventually { await h.sender.slotWaitCount == 1 }
        XCTAssertTrue(secondWaiting, "the second chunk is not waiting for a slot")
        let refused = try unwrapped(await envelopes(h).first)
        XCTAssertEqual(refused.batch.receipts, (1...10).map(pair))

        await refuse(h, refused.id)
        let cancelled = await eventually { await h.sender.slotWaitCount == 0 }
        XCTAssertTrue(cancelled, "the waiting send was not cancelled by the hold-off")
        let owed = await eventually { await self.pending(h).count == 12 }
        XCTAssertTrue(owed, "the 10 refused and the 2 unsent entries are not all pending")
        // The node has room again, but the hold-off still holds.
        await h.sender.setSlotWait(afterWrites: nil)
        await h.parked()
        await h.advance(h.config.rejectedDelayMs(random: 0.5) - 1)
        await h.settle()
        let held = await envelopes(h).count
        XCTAssertEqual(held, 1, "a receipts envelope was written inside the hold-off")
        let waiting = await pending(h).map(\.msgId)
        XCTAssertEqual(waiting, (1...12).map(textId), "every entry still pending, oldest first")

        await h.advance(1)
        let sent = await eventually { await self.envelopes(h).count == 3 }
        XCTAssertTrue(sent, "not everything went out at the end of the hold-off")
        let batches = await envelopes(h).dropFirst().map(\.batch.receipts)
        XCTAssertEqual(batches, [(1...10).map(pair), [pair(11), pair(12)]])
        let drained = await eventually { await self.pending(h).isEmpty }
        XCTAssertTrue(drained)
        await h.engine.stop()
    }

    /// Exit review F1 (N71 through the gate query): the second chunk's gate query is still pending
    /// when the first chunk is refused. The engine is free during that query, so the refusal's
    /// hold-off starts before the chunk is sealed: nothing may be written inside it (spec 11).
    func testAChunkWhoseGateQueryIsPendingWhenTheFirstIsRefusedIsNotWrittenInsideTheHoldOff() async throws {
        let h = await readyHarness()
        await h.sender.holdRefusalQueries(after: 1)  // the first chunk's query is answered, the second waits
        for n in 1...12 {
            try await receive(h, n)
            await h.advance(1)  // distinct ages, so "oldest first" fixes the order
        }
        await h.parked()
        await h.advance(h.config.receiptDebounceMs)
        let firstWritten = await eventually { await self.envelopes(h).count == 1 }
        XCTAssertTrue(firstWritten)
        let queryHeld = await eventually { await h.sender.heldQueryCount == 1 }
        XCTAssertTrue(queryHeld, "the second chunk's gate query is not pending")
        let refused = try unwrapped(await envelopes(h).first)
        XCTAssertEqual(refused.batch.receipts, (1...10).map(pair))

        await refuse(h, refused.id)
        let owed = await eventually { await self.pending(h).count == 12 }
        XCTAssertTrue(owed, "the 10 refused and the 2 unsent entries are not all pending")
        await h.sender.releaseRefusalQueries()
        await h.settle()
        await h.parked()
        let early = await envelopes(h).count
        XCTAssertEqual(early, 1, "the chunk was sealed and written inside the hold-off")
        await h.advance(h.config.rejectedDelayMs(random: 0.5) - 1)
        await h.settle()
        let held = await envelopes(h).count
        XCTAssertEqual(held, 1, "a receipts envelope was written inside the hold-off")
        let waiting = await pending(h).map(\.msgId)
        XCTAssertEqual(waiting, (1...12).map(textId), "every entry still pending, oldest first")

        await h.advance(1)
        let sent = await eventually { await self.envelopes(h).count == 3 }
        XCTAssertTrue(sent, "not everything went out at the end of the hold-off")
        let batches = await envelopes(h).dropFirst().map(\.batch.receipts)
        XCTAssertEqual(batches, [(1...10).map(pair), [pair(11), pair(12)]])
        let drained = await eventually { await self.pending(h).isEmpty }
        XCTAssertTrue(drained)
        await h.engine.stop()
    }

    /// Exit review M1: `start()` while `stop()` still waits for the old flush lets two receipts
    /// sends overlap. The old one returning must not clear the new one's handle, or a refusal
    /// could not cancel the new one (N71 again).
    func testARefusalCancelsTheSendOfAFlushStartedWhileTheOldFlushWasStopping() async throws {
        let h = await readyHarness()
        try await receive(h, 1)
        await h.sender.setHold(true)  // the first envelope is written, then its send waits
        await h.parked()
        await h.advance(h.config.receiptDebounceMs)
        let held = await eventually { await h.sender.heldCount == 1 }
        XCTAssertTrue(held, "the first send is not held")
        await h.sender.setSlotWait(afterWrites: 1)  // the next send waits for a slot, unwritten

        let stopping = Task { await h.engine.stop() }
        // stop() cancelled the old flush (its held send saw it) and now waits for it to end.
        let stopBegun = await eventually { await h.sender.cancelledHolds == 1 }
        XCTAssertTrue(stopBegun, "stop() did not cancel the held send")
        await h.engine.start()
        let overlapping = await eventually { await h.sender.slotWaitCount == 1 }
        XCTAssertTrue(overlapping, "the restarted flush's send is not waiting for a slot")
        await h.sender.setHold(false)  // the old send returns and the old flush ends
        await stopping.value

        let first = try unwrapped(await envelopes(h).first)
        XCTAssertEqual(first.batch.receipts, [pair(1)])
        await refuse(h, first.id)
        let cancelled = await eventually { await h.sender.slotWaitCount == 0 }
        XCTAssertTrue(cancelled, "the refusal's hold-off did not cancel the restarted flush's send")
        let written = await envelopes(h).count
        XCTAssertEqual(written, 1)
        await h.sender.setSlotWait(afterWrites: nil)
        await h.engine.stop()
    }

    func testARestoredReceiptAndThePendingReadOfItsPairGoInOneEnvelope() async throws {
        let h = await readyHarness()
        let receivedAt = h.clock.nowMs()
        try await receive(h, 1)
        let first = await flush(h, expecting: 1)
        XCTAssertTrue(first)
        let refused = try unwrapped(await envelopes(h).first)
        await h.advance(10)
        for n in 2...10 { try await receive(h, n) }
        await h.advance(140)
        // Its receipt is on its way, so the read is queued on its own (spec 11, Otherwise).
        let now = h.clock.nowMs()
        _ = await h.engine.markRead(fromNode: peerB, msgId: textId(1), receivedAtMs: receivedAt, now: now)
        await refuse(h, refused.id)
        let restored = await eventually { await self.pending(h).count == 11 }
        XCTAssertTrue(restored)
        await h.parked()
        await h.advance(10_000)
        let sent = await eventually { await self.envelopes(h).count == 3 }
        XCTAssertTrue(sent)
        let resealed = await envelopes(h).dropFirst().map(\.batch)
        XCTAssertEqual(resealed.first?.receipts, (1...9).map(pair))
        XCTAssertEqual(resealed.first?.reads, [pair(1)], "the pair's two entries stay together")
        XCTAssertEqual(resealed.last?.receipts, [pair(10)])
        XCTAssertEqual(resealed.last?.reads, [])
        await h.engine.stop()
    }

    /// Restoring is not an arrival and leaves the 20 s re-receipt clock alone: a copy that meets
    /// the restored entry adds nothing, and the next copy after it went out is re-receipted.
    func testRestoringLeavesTheReReceiptClockAlone() async throws {
        let h = await readyHarness()
        let packet = try h.textPacket(from: peerB, text: "t1", id: textId(1))
        await h.engine.handleInbound(packet)
        let first = await flush(h, expecting: 1)
        XCTAssertTrue(first)
        let refusedAt = h.clock.nowMs()
        await refuse(h, try unwrapped(await envelopes(h).first?.id))
        let restored = await eventually { await self.pending(h).count == 1 }
        XCTAssertTrue(restored)
        await h.parked()  // the hold-off end is the flush loop's deadline now
        await h.advance(2_000)
        await h.engine.handleInbound(packet)  // meets the restored entry
        await h.settle()
        let one = await pending(h).count
        XCTAssertEqual(one, 1)
        await h.parked()
        await h.advance(refusedAt + 10_000 - h.clock.nowMs())
        let resealed = await eventually { await self.envelopes(h).count == 2 }
        XCTAssertTrue(resealed)
        let drained = await eventually { await self.pending(h).isEmpty }
        XCTAssertTrue(drained)
        await h.advance(1_000)
        await h.engine.handleInbound(packet)
        await h.settle()
        let owed = await pending(h).count
        XCTAssertEqual(owed, 1, "no re-receipt clock was running")
        await h.engine.stop()
    }

    func testTextRefusalsAreUnchanged() async throws {
        let h = await readyHarness()
        let message = try await h.engine.send(text: "hello")
        let sent = await h.waitSent(1)
        XCTAssertTrue(sent)
        let id = try unwrapped(await h.sender.ids.first)
        await refuse(h, id)
        let refunded = await h.waitRecord(message.msgId) { $0.attempts == 0 && $0.rejectCount == 1 }
        XCTAssertTrue(refunded)
        let left = await pending(h)
        XCTAssertTrue(left.isEmpty)
        await h.engine.stop()
    }
}

/// `XCTUnwrap` for a value computed with `await` (its autoclosure cannot suspend).
func unwrapped<T>(_ value: T?, file: StaticString = #filePath, line: UInt = #line) throws -> T {
    try XCTUnwrap(value, file: file, line: line)
}
