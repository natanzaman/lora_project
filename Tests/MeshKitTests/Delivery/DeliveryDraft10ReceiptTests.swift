import XCTest
@testable import MeshKit

/// Part E2: receipts per crew key under Draft 10 (spec 11 "Receipts per crew", "Receipt suppression"):
/// batches sealed and counted per key, the 3 to 8 s quiet delay, suppression. Properties P24 (a
/// personal-key envelope draws nothing), P27 to P30.
final class DeliveryDraft10ReceiptTests: XCTestCase {
    private typealias H = Draft10Harness

    private var keyA: CrewKey { H.crewKey }
    private var keyB: CrewKey { H.crewKey2 }

    private func readyHarness(
        crews: [CrewKey] = [H.crewKey, H.crewKey2], store: DeliveryStoreBox = DeliveryStoreBox(InMemoryDeliveryStore()),
        config: DeliveryConfig = DeliveryConfig(), clock: ManualClock = ManualClock()
    ) async -> Draft10Harness {
        let h = Draft10Harness(keyring: H.keyring(crews: crews), config: config, clock: clock, store: store)
        await h.startEngine()
        return h
    }

    /// A text from friend P under `key`, handed to the engine as the session would.
    private func receiveText(_ h: Draft10Harness, key: CrewKey, id: UInt64) async throws {
        await h.engine.handleInbound(try h.packet(key: key, body: h.textBody("t\(id)"), id: id))
    }

    /// The receipts envelopes the engine wrote that open with `key`, with the packet id they went out as.
    private func envelopes(_ h: Draft10Harness, key: CrewKey) async -> [(id: UInt32, batch: ReceiptBatch)] {
        let cipher = CrewCipher(crewKey: key)
        let sent = await h.sender.sent
        let ids = await h.sender.ids
        var out: [(id: UInt32, batch: ReceiptBatch)] = []
        for (packet, id) in zip(sent, ids) {
            if let o = try? cipher.open(packet.payload, fromNode: H.me), case .receipts(let b) = o.body {
                out.append((id, b))
            }
        }
        return out
    }

    private func pair(_ id: UInt64, node: UInt32 = H.friendNode) -> Receipt { Receipt(fromNode: node, msgId: id) }

    /// Moves the clock by `ms`, then waits until `condition` holds before the test reads the writes: on a
    /// loaded host the loop can still be writing when `advance` returns. It first gives the loop real
    /// time without moving the clock, then a few more clock steps; a condition that never holds is left
    /// to the assertions after it.
    private func advance(
        _ h: Draft10Harness, _ ms: Int64, until condition: @Sendable () async -> Bool
    ) async {
        await h.advance(ms)
        for _ in 0..<500 {
            if await condition() { return }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        for _ in 0..<10 {
            if await condition() { return }
            await h.advance(500)
        }
    }

    /// As above, until the engine has written `total` packets in all.
    private func advance(_ h: Draft10Harness, _ ms: Int64, writes total: Int) async {
        await advance(h, ms) { await h.sender.sent.count >= total }
    }

    /// A `Receipts` envelope from `node` (owned by `uid`) under `key`.
    private func receiptsPacket(
        _ h: Draft10Harness, from node: UInt32 = H.friendNode, uid: String = H.pUid, key: CrewKey,
        receipts: [Receipt], reads: [Receipt] = [], id: UInt64
    ) throws -> ReceivedPacket {
        try h.packet(
            from: node, uid: uid, key: key,
            body: .receipts(ReceiptBatch(sentAtMs: h.clock.nowMs(), receipts: receipts, reads: reads)), id: id)
    }

    // MARK: Batches per crew key (P27)

    /// Two crews: receipts are batched and sealed separately, a pair of crew A never appears in B's
    /// batch, and the same `(fromNode, msgId)` under both keys is two entries.
    func testTwoCrewsReceiptsAreBatchedAndSealedSeparately() async throws {
        let h = await readyHarness()
        try await receiveText(h, key: keyA, id: 0x11)
        try await receiveText(h, key: keyA, id: 0x12)
        try await receiveText(h, key: keyB, id: 0x13)
        try await receiveText(h, key: keyA, id: 0x20)
        try await receiveText(h, key: keyB, id: 0x20)
        await advance(h, 8_000, writes: 2)
        let a = await envelopes(h, key: keyA)
        let b = await envelopes(h, key: keyB)
        XCTAssertEqual(a.map(\.batch.receipts), [[pair(0x11), pair(0x12), pair(0x20)]])
        XCTAssertEqual(b.map(\.batch.receipts), [[pair(0x13), pair(0x20)]])
        let sent = await h.sender.sent
        XCTAssertEqual(sent.count, 2, "one envelope per crew key")
        await h.engine.stop()
    }

    /// 25 pending entries per key go out as three batches per key (10, 10, 5): the limit is per key.
    func testTwentyFivePendingEntriesPerKeyGoOutAsThreeBatchesPerKey() async throws {
        let h = await readyHarness()
        for n in 1...25 {
            try await receiveText(h, key: keyA, id: UInt64(n))
            try await receiveText(h, key: keyB, id: UInt64(100 + n))
        }
        await advance(h, 10_000, writes: 6)
        let a = await envelopes(h, key: keyA)
        let b = await envelopes(h, key: keyB)
        XCTAssertEqual(a.map(\.batch.receipts.count), [10, 10, 5])
        XCTAssertEqual(b.map(\.batch.receipts.count), [10, 10, 5])
        XCTAssertEqual(Set(a.flatMap(\.batch.receipts).map(\.msgId)).count, 25)
        XCTAssertEqual(Set(b.flatMap(\.batch.receipts).map(\.msgId)).count, 25)
        await h.engine.stop()
    }

    /// Reads are kept per key too: the same pair read in two crews is two read entries, each in its own
    /// key's envelope (with its receipt, as for the Upgrade).
    func testAReadIsFiledUnderItsCrewKey() async throws {
        let h = await readyHarness()
        try await receiveText(h, key: keyA, id: 0x31)
        try await receiveText(h, key: keyB, id: 0x31)
        let now = h.clock.nowMs()
        let first = await h.engine.markReadOutcome(
            fromNode: H.friendNode, msgId: 0x31, receivedAtMs: now, now: now, crewKeyId: keyA.keyId)
        let second = await h.engine.markReadOutcome(
            fromNode: H.friendNode, msgId: 0x31, receivedAtMs: now, now: now, crewKeyId: keyB.keyId)
        XCTAssertEqual(first, .queued)
        XCTAssertEqual(second, .queued, "the other crew's text is another text")
        let again = await h.engine.markReadOutcome(
            fromNode: H.friendNode, msgId: 0x31, receivedAtMs: now, now: now, crewKeyId: keyA.keyId)
        XCTAssertEqual(again, .notSent, "at most one read per text and crew")
        await advance(h, 8_000, writes: 2)
        let a = await envelopes(h, key: keyA)
        let b = await envelopes(h, key: keyB)
        XCTAssertEqual(a.map(\.batch.reads), [[pair(0x31)]])
        XCTAssertEqual(a.map(\.batch.receipts), [[pair(0x31)]])
        XCTAssertEqual(b.map(\.batch.reads), [[pair(0x31)]])
        XCTAssertEqual(b.map(\.batch.receipts), [[pair(0x31)]])
        await h.engine.stop()
    }

    /// A refusal's hold-off belongs to the refused envelope's crew key: another crew's batch is written
    /// inside it, and the refused key's entries come back at its end (spec 11, "per crew key").
    func testAHoldOffAfterARefusalHoldsOnlyItsOwnCrewKey() async throws {
        let h = await readyHarness()
        try await receiveText(h, key: keyA, id: 0x41)
        try await receiveText(h, key: keyB, id: 0x42)
        await advance(h, 8_000, writes: 2)
        let firstA = await envelopes(h, key: keyA)
        XCTAssertEqual(firstA.count, 1)
        await h.sender.emit(.rejectedByNode(code: 3), packetId: try XCTUnwrap(firstA.first).id)
        await h.settle()
        // Crew B keeps flowing while A waits out its 10 s (J = 1).
        try await receiveText(h, key: keyB, id: 0x43)
        await advance(h, 8_000, writes: 3)
        let b = await envelopes(h, key: keyB)
        XCTAssertEqual(b.map(\.batch.receipts), [[pair(0x42)], [pair(0x43)]])
        let heldA = await envelopes(h, key: keyA)
        XCTAssertEqual(heldA.count, 1, "crew A's hold-off is still running")
        await advance(h, 10_000, writes: 4)
        let a = await envelopes(h, key: keyA)
        XCTAssertEqual(a.map(\.batch.receipts), [[pair(0x41)], [pair(0x41)]])
        await h.engine.stop()
    }

    // MARK: Duplicates (re-receipts) per key, personal keys draw nothing

    /// A duplicate of a crew text is re-receipted under the same key, once per 20 s per pair and key;
    /// the same pair under the other key has its own limit.
    func testDuplicateOfACrewTextIsReReceiptedUnderTheSameKeyWithinTheLimit() async throws {
        let h = await readyHarness()
        let viaA = try h.packet(key: keyA, body: h.textBody(), id: 0x51)
        let viaB = try h.packet(key: keyB, body: h.textBody(), id: 0x51)
        await h.engine.handleInbound(viaA)
        await h.engine.handleInbound(viaB)
        await advance(h, 8_000, writes: 2)
        let a0 = await envelopes(h, key: keyA)
        let b0 = await envelopes(h, key: keyB)
        XCTAssertEqual(a0.count, 1)
        XCTAssertEqual(b0.count, 1)
        // A duplicate under A: re-receipt. A second one 5 s later: absorbed by the 20 s limit.
        await h.engine.handleInbound(viaA)
        await h.advance(5_000)
        await h.engine.handleInbound(viaA)
        await advance(h, 8_000, writes: 3)
        let a1 = await envelopes(h, key: keyA)
        XCTAssertEqual(a1.count, 2, "one re-receipt under A within the limit")
        let b1 = await envelopes(h, key: keyB)
        XCTAssertEqual(b1.count, 1, "A's duplicate never draws a receipt under B")
        // The other key's own duplicate is not absorbed by A's clock.
        await h.engine.handleInbound(viaB)
        await advance(h, 8_000, writes: 4)
        let b2 = await envelopes(h, key: keyB)
        XCTAssertEqual(b2.count, 2)
        // 20 s after A's re-receipt was queued, a duplicate is re-receipted again.
        await h.advance(10_000)
        await h.engine.handleInbound(viaA)
        await advance(h, 8_000, writes: 5)
        let a2 = await envelopes(h, key: keyA)
        XCTAssertEqual(a2.count, 3)
        await h.engine.stop()
    }

    /// P24: an event sealed with a personal key draws nothing, its duplicate included (also not under
    /// a crew key's envelope).
    func testDuplicateOfAPersonalKeyEventDrawsNothing() async throws {
        let h = await readyHarness()
        let packet = try h.packet(key: H.pKey, body: h.eventBody(), id: 0x61)
        await h.engine.handleInbound(packet)
        await h.engine.handleInbound(packet)
        await h.advance(30_000)
        await h.engine.handleInbound(packet)
        await h.advance(30_000)
        let sent = await h.sender.sent
        XCTAssertTrue(sent.isEmpty)
        let snapshot = await h.snapshotAfterStop()
        XCTAssertEqual(snapshot?.pendingReceipts.isEmpty, true)
    }

    // MARK: Counting receipts (P28)

    /// A receipt counts only for a record sealed with the key that opened it, and only when `from_node`
    /// is our own node.
    func testAReceiptUnderAnotherCrewKeyDoesNotDeliver() async throws {
        // Two crews are held, so the text names its crew (`send(text:)` alone would be `ambiguousCrew`).
        let h = await readyHarness(crews: [keyB, keyA])
        let text = try await h.engine.send(text: "hello", crew: keyB.keyId)
        XCTAssertEqual(text.audience, .crew(keyId: keyB.keyId))
        await h.settle()
        let receipt = Receipt(fromNode: H.me, msgId: text.msgId)
        // Under crew A: not this record's key.
        await h.engine.handleInbound(try receiptsPacket(h, key: keyA, receipts: [receipt], id: 0x71))
        await h.engine.handleInbound(try receiptsPacket(h, key: keyA, receipts: [], reads: [receipt], id: 0x72))
        var state = await h.engine.message(msgId: text.msgId)?.state
        XCTAssertNotEqual(state, .delivered)
        // Under B but naming another sender's node: not ours.
        await h.engine.handleInbound(
            try receiptsPacket(h, key: keyB, receipts: [Receipt(fromNode: H.friend2Node, msgId: text.msgId)], id: 0x73))
        state = await h.engine.message(msgId: text.msgId)?.state
        XCTAssertNotEqual(state, .delivered)
        // Under B naming our node: delivered.
        await h.engine.handleInbound(try receiptsPacket(h, key: keyB, receipts: [receipt], id: 0x74))
        state = await h.engine.message(msgId: text.msgId)?.state
        XCTAssertEqual(state, .delivered)
        await h.engine.stop()
    }

    /// A receipt under a crew key never ends a record sealed for friends (it cannot arrive on the air,
    /// but a record is matched by its audience, never by `msgId` alone).
    func testACrewReceiptNeverCountsForAFriendsRecord() async throws {
        let clock = ManualClock()
        let now = clock.nowMs()
        let record = OutboundMessage(
            msgId: 0xABCD, payload: .event(EventMessage(sentAtMs: now, kind: .going, ref: "set-1")), sentAtMs: now,
            state: .sent, attempts: 2, updatedAtMs: now, audience: .friends)
        let store = DeliveryStoreBox(InMemoryDeliveryStore(snapshot: DeliverySnapshot(outbound: [record])))
        let h = await readyHarness(store: store, clock: clock)
        let receipt = Receipt(fromNode: H.me, msgId: 0xABCD)
        await h.engine.handleInbound(try receiptsPacket(h, key: keyA, receipts: [receipt], id: 0x75))
        let state = await h.engine.message(msgId: 0xABCD)?.state
        XCTAssertEqual(state, .sent)
        await h.engine.stop()
    }

    // MARK: Quiet delay (P30)

    /// The quiet delay is drawn uniformly from 3 to 8 s: for a draw `r` the envelope goes out exactly
    /// `3000 + floor(5001 r)` ms after the arrival, never earlier than 3 s or later than 8 s, over 200 draws.
    func testQuietDelayIsDrawnFromThreeToEightSeconds() async throws {
        let h = await readyHarness()
        var draws = (0..<200).map { Double($0) / 200 }
        draws.append(0.999_999)
        for (n, r) in draws.enumerated() {
            h.random.value = r
            try await receiveText(h, key: keyA, id: UInt64(1_000 + n))
            await h.settle()
            let quiet = Int64(3_000 + (5_001 * r).rounded(.down))
            XCTAssertTrue((3_000...8_000).contains(quiet))
            let before = await envelopes(h, key: keyA).count
            await h.advance(quiet - 1)
            let early = await envelopes(h, key: keyA).count
            XCTAssertEqual(early, before, "draw \(r): nothing before \(quiet) ms")
            await advance(h, 1) { await self.envelopes(h, key: self.keyA).count >= before + 1 }
            let on = await envelopes(h, key: keyA).count
            XCTAssertEqual(on, before + 1, "draw \(r): written at \(quiet) ms")
        }
        await h.engine.stop()
    }

    /// One draw per batch: later arrivals of the same batch keep it, and a new batch draws again.
    func testQuietDelayIsDrawnOncePerBatchAndPerKey() async throws {
        let h = await readyHarness()
        h.random.value = 0
        try await receiveText(h, key: keyA, id: 0x81)  // draws 3 s for A's batch
        await h.settle()
        h.random.value = 0.999_999  // a new draw would be 8 s
        await h.advance(1_000)
        try await receiveText(h, key: keyA, id: 0x82)
        try await receiveText(h, key: keyB, id: 0x83)  // B's own batch draws 8 s
        await h.settle()
        h.random.value = 0
        await h.advance(2_999)  // +3999 ms: the last arrival was at +1000 ms, quiet 3000 ms
        var a = await envelopes(h, key: keyA)
        XCTAssertTrue(a.isEmpty)
        await advance(h, 1) { await self.envelopes(h, key: self.keyA).count >= 1 }
        a = await envelopes(h, key: keyA)
        XCTAssertEqual(a.map(\.batch.receipts), [[pair(0x81), pair(0x82)]], "the first draw held for the batch")
        var b = await envelopes(h, key: keyB)
        XCTAssertTrue(b.isEmpty, "B drew 8 s: due at +9000 ms")
        await h.advance(4_999)
        b = await envelopes(h, key: keyB)
        XCTAssertTrue(b.isEmpty)
        await advance(h, 1) { await self.envelopes(h, key: self.keyB).count >= 1 }
        b = await envelopes(h, key: keyB)
        XCTAssertEqual(b.map(\.batch.receipts), [[pair(0x83)]])
        await h.engine.stop()
    }

    // MARK: Suppression (P29)

    /// Q (node friend2) has receipted P's text 0x91 under crew A; whether the closure says P holds Q's
    /// key decides. Returns how many receipts we wrote for the pair, and what the closure was asked.
    private func suppressionRun(
        knows: (@Sendable (String, String) -> Bool)?, prepare: (Draft10Harness) async throws -> Void = { _ in },
        qKey: CrewKey? = nil, expectsWrite: Bool = true
    ) async throws -> (h: Draft10Harness, written: Int) {
        let h = await readyHarness()
        await h.engine.setReceiptSuppression(knows)
        try await receiveText(h, key: keyA, id: 0x91)
        try await prepare(h)
        await h.engine.handleInbound(try receiptsPacket(
            h, from: H.friend2Node, uid: H.qUid, key: qKey ?? keyA, receipts: [pair(0x91)], id: 0xA1))
        if expectsWrite { await advance(h, 8_000, writes: 1) } else { await h.advance(8_000) }
        let written = await envelopes(h, key: keyA).filter { $0.batch.receipts.contains(pair(0x91)) }.count
        return (h, written)
    }

    func testSuppressionIsOffByDefault() async throws {
        let (h, written) = try await suppressionRun(knows: nil)
        XCTAssertEqual(written, 1)
        await h.engine.stop()
    }

    /// With the closure: asked `(owner of the pair's sender node, owner of the Receipts envelope)`;
    /// true drops the pending first receipt, false keeps it.
    func testSuppressionDropsTheFirstReceiptWhenTheSenderKnowsTheReceipter() async throws {
        let asked = AskedBox()
        let (h, written) = try await suppressionRun(knows: { holder, of in
            asked.append(holder, of)
            return true
        }, expectsWrite: false)
        XCTAssertEqual(written, 0)
        XCTAssertEqual(asked.items, [AskedItem(holder: H.pUid, of: H.qUid)])
        let snapshot = await h.snapshotAfterStop()
        XCTAssertEqual(snapshot?.pendingReceipts.isEmpty, true)
    }

    func testSuppressionKeepsTheReceiptWhenTheSenderDoesNotKnowTheReceipter() async throws {
        let (h, written) = try await suppressionRun(knows: { _, _ in false })
        XCTAssertEqual(written, 1)
        await h.engine.stop()
    }

    /// The envelope must be under the same crew key as the pending pair.
    func testSuppressionNeedsTheSameCrewKey() async throws {
        let (h, written) = try await suppressionRun(knows: { _, _ in true }, qKey: keyB)
        XCTAssertEqual(written, 1)
        await h.engine.stop()
    }

    /// A pending re-receipt is never suppressed (the earlier receipts did not reach the sender).
    func testSuppressionNeverDropsAReReceipt() async throws {
        let h = await readyHarness()
        await h.engine.setReceiptSuppression { _, _ in true }
        let text = try h.packet(key: keyA, body: h.textBody(), id: 0x92)
        await h.engine.handleInbound(text)
        await advance(h, 8_000, writes: 1)
        await h.engine.handleInbound(text)  // a duplicate: the re-receipt is pending
        await h.engine.handleInbound(try receiptsPacket(
            h, from: H.friend2Node, uid: H.qUid, key: keyA, receipts: [pair(0x92)], id: 0xA2))
        await advance(h, 8_000, writes: 2)
        let written = await envelopes(h, key: keyA).filter { $0.batch.receipts.contains(pair(0x92)) }.count
        XCTAssertEqual(written, 2)
        await h.engine.stop()
    }

    /// A first receipt that a duplicate of its pair already matched is kept.
    func testSuppressionNeverDropsAReceiptAMatchedByADuplicate() async throws {
        let h = await readyHarness()
        await h.engine.setReceiptSuppression { _, _ in true }
        let text = try h.packet(key: keyA, body: h.textBody(), id: 0x93)
        await h.engine.handleInbound(text)
        await h.engine.handleInbound(text)
        await h.engine.handleInbound(try receiptsPacket(
            h, from: H.friend2Node, uid: H.qUid, key: keyA, receipts: [pair(0x93)], id: 0xA3))
        await advance(h, 8_000, writes: 1)
        let written = await envelopes(h, key: keyA).filter { $0.batch.receipts.contains(pair(0x93)) }.count
        XCTAssertEqual(written, 1)
        await h.engine.stop()
    }

    /// A receipt with a read joined to it is kept: a reads-only entry whose receipt never went out is
    /// forbidden (spec 5).
    func testSuppressionNeverDropsAReceiptWithAReadJoined() async throws {
        let (h, _) = try await suppressionRun(knows: { _, _ in true }, prepare: { h in
            let now = h.clock.nowMs()
            _ = await h.engine.markReadOutcome(
                fromNode: H.friendNode, msgId: 0x91, receivedAtMs: now, now: now, crewKeyId: self.keyA.keyId)
        })
        let batches = await envelopes(h, key: keyA)
        XCTAssertEqual(batches.map(\.batch.receipts), [[pair(0x91)]])
        XCTAssertEqual(batches.map(\.batch.reads), [[pair(0x91)]])
        await h.engine.stop()
    }

    /// A read entry is never suppressed: a reads-only entry (its receipt went out earlier) stays.
    func testSuppressionNeverDropsAReadEntry() async throws {
        let h = await readyHarness()
        await h.engine.setReceiptSuppression { _, _ in true }
        try await receiveText(h, key: keyA, id: 0x94)
        await advance(h, 8_000, writes: 1)
        let now = h.clock.nowMs()
        let outcome = await h.engine.markReadOutcome(
            fromNode: H.friendNode, msgId: 0x94, receivedAtMs: now, now: now, crewKeyId: keyA.keyId)
        XCTAssertEqual(outcome, .queued)
        await h.engine.handleInbound(try receiptsPacket(
            h, from: H.friend2Node, uid: H.qUid, key: keyA, receipts: [], reads: [pair(0x94)], id: 0xA4))
        await advance(h, 8_000, writes: 2)
        let batches = await envelopes(h, key: keyA)
        XCTAssertEqual(batches.map(\.batch.reads), [[], [pair(0x94)]])
        await h.engine.stop()
    }

    /// An entry in the envelope being written is left alone: the pair stays pending until the write returns.
    func testSuppressionNeverDropsAnEntryBeingWritten() async throws {
        let h = await readyHarness()
        await h.engine.setReceiptSuppression { _, _ in true }
        try await receiveText(h, key: keyA, id: 0x95)
        await h.sender.setHold(true)
        await advance(h, 8_000) { await h.sender.heldCount >= 1 }
        let held = await h.sender.heldCount
        XCTAssertEqual(held, 1, "the receipts envelope is sealed and on its way")
        await h.engine.handleInbound(try receiptsPacket(
            h, from: H.friend2Node, uid: H.qUid, key: keyA, receipts: [pair(0x95)], id: 0xA5))
        let snapshotOpt = await h.store.snapshot()
        let snapshot = try XCTUnwrap(snapshotOpt)
        XCTAssertEqual(snapshot.pendingReceipts.map(\.msgId), [0x95], "still pending: it is being written")
        await h.sender.setHold(false)
        await h.engine.stop()
    }

    /// A pair whose sender node nobody registered cannot be suppressed (no owner to ask about).
    func testSuppressionNeedsAnOwnerForThePairsSender() async throws {
        let h = await readyHarness()
        await h.engine.setReceiptSuppression { _, _ in true }
        let stranger: UInt32 = 0xDDDD_0004
        await h.engine.handleInbound(try h.packet(
            from: stranger, uid: H.pUid, key: keyA, body: h.textBody(), id: 0x96))
        await h.engine.handleInbound(try receiptsPacket(
            h, from: H.friend2Node, uid: H.qUid, key: keyA, receipts: [pair(0x96, node: stranger)], id: 0xA6))
        await advance(h, 8_000, writes: 1)
        let batches = await envelopes(h, key: keyA)
        XCTAssertEqual(batches.map(\.batch.receipts), [[pair(0x96, node: stranger)]])
        await h.engine.stop()
    }
}

/// The closure arguments seen by `setReceiptSuppression`, in order.
private final class AskedBox: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [(String, String)] = []

    func append(_ holder: String, _ of: String) { lock.withLock { values.append((holder, of)) } }

    var items: [AskedItem] { lock.withLock { values.map { AskedItem(holder: $0.0, of: $0.1) } } }
}

private struct AskedItem: Equatable, Sendable { var holder: String; var of: String }
