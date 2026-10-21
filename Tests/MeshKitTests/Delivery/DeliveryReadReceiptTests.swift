import XCTest
@testable import MeshKit

/// Read receipts and per member times (spec 11, "Read receipts" and "Sender side").
final class DeliveryReadReceiptTests: XCTestCase {
    private let peerB = DeliveryHarness.peerB
    private let peerC = DeliveryHarness.peerC
    private func textId(_ n: Int) -> UInt64 { 0x2200_0000_0000_0000 + UInt64(n) }
    private func pair(_ n: Int, from node: UInt32 = DeliveryHarness.peerB) -> Receipt {
        Receipt(fromNode: node, msgId: textId(n))
    }

    private func readyHarness(config: DeliveryConfig = DeliveryHarness.quietConfig) async -> DeliveryHarness {
        let h = DeliveryHarness(state: .ready(myNodeNum: DeliveryHarness.me), config: config)
        await h.startEngine()
        return h
    }

    private func receive(_ h: DeliveryHarness, _ n: Int, from node: UInt32 = DeliveryHarness.peerB) async throws {
        await h.engine.handleInbound(try h.textPacket(from: node, text: "t\(n)", id: textId(n)))
    }

    /// The user reads text `n`, `agoMs` after it was received.
    @discardableResult
    private func markRead(
        _ h: DeliveryHarness, _ n: Int, from node: UInt32 = DeliveryHarness.peerB, receivedAgoMs: Int64 = 0
    ) async -> Bool {
        let now = h.clock.nowMs()
        return await h.engine.markRead(fromNode: node, msgId: textId(n), receivedAtMs: now - receivedAgoMs, now: now)
    }

    private func batches(_ h: DeliveryHarness) async -> [ReceiptBatch] {
        await h.sentReceipts().map(\.batch)
    }

    private func waitBatches(_ h: DeliveryHarness, _ count: Int) async -> Bool {
        await eventually { await h.sentReceipts().count >= count }
    }

    private func waitPendingEmpty(_ h: DeliveryHarness) async -> Bool {
        await eventually { await h.store.snapshot()?.pendingReceipts.isEmpty == true }
    }

    // MARK: Sending reads

    func testAReadAddedToThePendingReceiptSendsTheSamePairInBothListsOfOneEnvelope() async throws {
        let h = await readyHarness()
        try await receive(h, 1)
        let arrivedAt = h.clock.nowMs()
        let queued = await markRead(h, 1)
        XCTAssertTrue(queued)
        // The same entry gained the read: still one entry, with the age of the receipt.
        let pending = await h.store.snapshot()?.pendingReceipts
        XCTAssertEqual(pending?.count, 1)
        XCTAssertEqual(pending?.first?.read, true)
        XCTAssertEqual(pending?.first?.withReceipt, true)
        XCTAssertEqual(pending?.first?.firstArrivedAtMs, arrivedAt)

        await h.parked()
        await h.advance(3_000)
        let sent = await waitBatches(h, 1)
        XCTAssertTrue(sent)
        await h.settle()
        let all = await batches(h)
        XCTAssertEqual(all.count, 1, "no extra packet")
        XCTAssertEqual(all.first?.receipts, [pair(1)], "a Draft 7 sender still sees it delivered")
        XCTAssertEqual(all.first?.reads, [pair(1)])
        let snap = await h.store.snapshot()
        XCTAssertEqual(snap?.pendingReceipts.count, 0)
        XCTAssertEqual(snap?.readPairs, [pair(1)])
        await h.engine.stop()
    }

    func testSixUpgradedPairsGoOutAsTwoEnvelopesAndNoPairIsSplit() async throws {
        let h = await readyHarness()
        for n in 1...6 { try await receive(h, n) }
        for n in 1...6 { await markRead(h, n) }
        await h.parked()
        await h.advance(3_000)
        let ok = await waitBatches(h, 2)
        XCTAssertTrue(ok)
        await h.settle()
        let all = await batches(h)
        XCTAssertEqual(all.count, 2)
        XCTAssertEqual(all[0].receipts, (1...5).map { pair($0) })
        XCTAssertEqual(all[0].reads, (1...5).map { pair($0) })
        XCTAssertEqual(all[1].receipts, [pair(6)])
        XCTAssertEqual(all[1].reads, [pair(6)])
        let snap = await h.store.snapshot()
        XCTAssertEqual(snap?.readPairs, (1...6).map { pair($0) })
        XCTAssertEqual(snap?.pendingReceipts.count, 0)
        await h.engine.stop()
    }

    func testNinePlainReceiptsAndAnUpgradedPairSplitSoThePairStaysTogether() async throws {
        let h = await readyHarness()
        for n in 1...10 { try await receive(h, n) }
        await markRead(h, 10)
        await h.parked()
        await h.advance(3_000)
        let ok = await waitBatches(h, 2)
        XCTAssertTrue(ok)
        await h.settle()
        let all = await batches(h)
        XCTAssertEqual(all.count, 2)
        XCTAssertEqual(all[0].receipts, (1...9).map { pair($0) })
        XCTAssertEqual(all[0].reads, [], "the pair does not fit in the 10th place alone")
        XCTAssertEqual(all[1].receipts, [pair(10)])
        XCTAssertEqual(all[1].reads, [pair(10)])
        await h.engine.stop()
    }

    func testAReadAfterTheFlushQueuesOneReadAndNeverASecond() async throws {
        let h = await readyHarness()
        try await receive(h, 1)
        await h.parked()
        await h.advance(3_000)
        let first = await waitBatches(h, 1)
        XCTAssertTrue(first)
        let drained = await waitPendingEmpty(h)
        XCTAssertTrue(drained)

        await markRead(h, 1)
        await markRead(h, 1)  // while queued: no second entry
        let queued = await h.store.snapshot()?.pendingReceipts
        XCTAssertEqual(queued?.map(\.read), [true])
        XCTAssertEqual(queued?.map(\.withReceipt), [false], "the receipt was written already: reads only")
        await h.parked()
        await h.advance(3_000)
        let second = await waitBatches(h, 2)
        XCTAssertTrue(second)
        let all = await batches(h)
        XCTAssertEqual(all[0].receipts, [pair(1)])
        XCTAssertEqual(all[0].reads, [])
        XCTAssertEqual(all[1].receipts, [])
        XCTAssertEqual(all[1].reads, [pair(1)])

        // Sent already: reading it again adds nothing, now or after a restart.
        await markRead(h, 1)
        let none = await h.store.snapshot()?.pendingReceipts
        XCTAssertEqual(none?.count, 0)
        await h.engine.stop()
        let restarted = await h.restart(sender: DeliveryFakeSender(state: .ready(myNodeNum: h.me)))
        await restarted.start()
        let now = h.clock.nowMs()
        await restarted.markRead(fromNode: peerB, msgId: textId(1), receivedAtMs: now, now: now)
        let after = await h.store.snapshot()
        XCTAssertEqual(after?.pendingReceipts.count, 0)
        XCTAssertEqual(after?.readPairs, [pair(1)])
        await restarted.stop()
    }

    func testATextReceivedOverThirtyMinutesAgoIsOnlyRememberedAsRead() async throws {
        let h = await readyHarness()
        let maxAge = h.config.receiptMaxAgeMs
        await markRead(h, 1, receivedAgoMs: maxAge + 1)
        await h.settle()
        let snap = await h.store.snapshot()
        XCTAssertEqual(snap?.pendingReceipts.count, 0)
        XCTAssertEqual(snap?.readPairs, [pair(1)], "remembered, so a duplicate is re-receipted as a read")
        await h.advance(60_000)
        await h.settle()
        let sent = await h.sender.sent.count
        XCTAssertEqual(sent, 0)
        // Exactly 30 min is not "more than": it is sent.
        await markRead(h, 2, receivedAgoMs: maxAge)
        let queued = await h.store.snapshot()?.pendingReceipts
        XCTAssertEqual(queued?.map(\.msgId), [textId(2)])
        XCTAssertEqual(queued?.map(\.read), [true])
        await h.engine.stop()
    }

    func testAQueuedReadIsAnArrivalButAConversionIsNot() async throws {
        let h = await readyHarness()
        // Converting: the flush stays at 3 s after the text arrived.
        try await receive(h, 1)
        await h.parked()
        await h.advance(2_000)
        await markRead(h, 1)
        await h.parked()
        await h.advance(999)
        await h.settle()
        let early = await batches(h)
        XCTAssertTrue(early.isEmpty)
        await h.advance(1)
        let ok = await waitBatches(h, 1)
        XCTAssertTrue(ok)
        let drained = await waitPendingEmpty(h)
        XCTAssertTrue(drained)

        // Queuing a new read entry restarts the 3 s timer (t = 3 s now: text 2 arrives, a read of
        // text 3 is queued 2 s later, so the flush is at 3 + 2 + 3 = 8 s, not 6 s).
        try await receive(h, 2)
        let queuedAt = h.clock.nowMs()
        await h.parked()
        await h.advance(2_000)
        await markRead(h, 3)
        let pending = await h.store.snapshot()?.pendingReceipts
        XCTAssertEqual(pending?.map(\.msgId), [textId(2), textId(3)])
        XCTAssertEqual(pending?.last?.firstArrivedAtMs, queuedAt + 2_000, "a queued read ages from when it was queued")
        XCTAssertEqual(pending?.first?.firstArrivedAtMs, queuedAt)
        await h.parked()
        await h.advance(2_999)
        await h.settle()
        let notYet = await batches(h)
        XCTAssertEqual(notYet.count, 1)
        await h.advance(1)
        let both = await waitBatches(h, 2)
        XCTAssertTrue(both)
        let last = await batches(h)[1]
        XCTAssertEqual(last.receipts, [pair(2)])
        XCTAssertEqual(last.reads, [pair(3)])
        await h.engine.stop()
    }

    func testAReadAddedToAReceiptKeepsTheReceiptsAgeAndAQueuedReadAgesFromItsOwnStart() async throws {
        let h = DeliveryHarness()  // no node: nothing is written, entries only age
        await h.startEngine()
        let maxAge = h.config.receiptMaxAgeMs
        let t0 = h.clock.nowMs()
        try await receive(h, 1)  // t0
        // Each advance waits for the flush loop's own park at the expected age (taken after the
        // last poke), so the loop is not between reading the clock and parking when time moves.
        await h.parked(at: t0 + maxAge)
        await h.advance(20 * 60_000)
        var mark = h.clock.registrations
        await markRead(h, 1)  // joins the receipt at +20 min: keeps t0
        await h.parked(at: t0 + maxAge, after: mark)
        mark = h.clock.registrations
        await markRead(h, 2)  // a read of a text with no pending receipt: queued at +20 min
        let t1 = h.clock.nowMs()
        let both = await h.store.snapshot()?.pendingReceipts
        XCTAssertEqual(both?.map(\.withReceipt), [true, false])
        XCTAssertEqual(both?.map(\.firstArrivedAtMs), [h.clock.nowMs() - 20 * 60_000, h.clock.nowMs()])
        await h.parked(at: t0 + maxAge, after: mark)
        mark = h.clock.registrations
        await h.advance(10 * 60_000)
        // The receipt's entry ages out at exactly 30 min; the loop then waits for the read's.
        await h.parked(at: t1 + maxAge, after: mark)
        await h.advance(1)
        // +30 min and 1 ms after the receipt arrived: its entry is gone; the read of text 2 is 10 min old.
        let dropped = await eventually { await h.store.snapshot()?.pendingReceipts.map(\.msgId) == [self.textId(2)] }
        XCTAssertTrue(dropped, "the upgrade did not make the entry younger")
        await h.advance(20 * 60_000 - 2)  // 1 ms before 30 min after text 2's read was queued
        await h.settle()
        let kept = await h.store.snapshot()?.pendingReceipts
        XCTAssertEqual(kept?.count, 1, "29:59.999 is kept")
        await h.parked(at: t1 + maxAge)  // the flush loop must be sleeping on text 2's deadline, or this advance is lost
        await h.advance(1)  // 30 min exactly: dropped, inclusive (spec 11, Receipts)
        let gone = await waitPendingEmpty(h)
        XCTAssertTrue(gone, "a read entry is dropped 30 min after it was queued, like a receipt")
        await h.engine.stop()
    }

    func testAReadForAnEntryInTheEnvelopeBeingWrittenIsQueuedNotConverted() async throws {
        let h = await readyHarness()
        try await receive(h, 1)
        await h.sender.setHold(true)
        await h.parked()
        await h.advance(3_000)
        let writing = await eventually { await h.sender.heldCount == 1 }
        XCTAssertTrue(writing, "the receipts envelope is sealed and the write is in progress")

        await markRead(h, 1)
        let during = await h.store.snapshot()?.pendingReceipts
        XCTAssertEqual(during?.map(\.read), [false, true], "the entry in the envelope is untouched; the read is new")

        await h.sender.setHold(false)
        let first = await waitBatches(h, 1)
        XCTAssertTrue(first)
        let after = await eventually { await h.store.snapshot()?.pendingReceipts.map(\.read) == [true] }
        XCTAssertTrue(after, "only the entry that was written is removed")
        await h.parked()
        await h.advance(3_000)
        let second = await waitBatches(h, 2)
        XCTAssertTrue(second)
        let all = await batches(h)
        XCTAssertEqual(all[0].receipts, [pair(1)])
        XCTAssertEqual(all[0].reads, [])
        XCTAssertEqual(all[1].receipts, [])
        XCTAssertEqual(all[1].reads, [pair(1)], "the read was not lost")
        await h.engine.stop()
    }

    func testAnEntryThatCouldNotBeWrittenKeepsItsKind() async throws {
        let h = await readyHarness()
        try await receive(h, 1)
        try await receive(h, 2)
        await markRead(h, 2)  // joins its receipt: both lists
        await markRead(h, 3)  // no pending receipt: reads only
        await h.sender.setFailure(.transportFailed("gatt"))
        await h.parked()
        await h.advance(3_000)
        let tried = await eventually { await h.sender.failedSends >= 1 }
        XCTAssertTrue(tried)
        await h.settle()
        let kept = await h.store.snapshot()
        XCTAssertEqual(kept?.pendingReceipts.map(\.read), [false, true, true])
        XCTAssertEqual(kept?.pendingReceipts.map(\.withReceipt), [false, true, false])
        XCTAssertEqual(kept?.readPairs, [], "not recorded as sent until it was written")
        await h.sender.setFailure(nil)
        await h.parked()
        await h.advance(h.config.sendErrorRetryDelayMs)
        let ok = await waitBatches(h, 1)
        XCTAssertTrue(ok)
        let batch = await batches(h)[0]
        XCTAssertEqual(batch.receipts, [pair(1), pair(2)])
        XCTAssertEqual(batch.reads, [pair(2), pair(3)])
        let after = await eventually { await h.store.snapshot()?.readPairs == [self.pair(2), self.pair(3)] }
        XCTAssertTrue(after)
        await h.engine.stop()
    }

    func testAReReceiptOfAReadTextGoesOutInBothListsAndTheTwentySecondLimitStillApplies() async throws {
        let h = await readyHarness()
        try await receive(h, 1)
        await markRead(h, 1)
        await h.parked()
        await h.advance(3_000)
        let first = await waitBatches(h, 1)
        XCTAssertTrue(first)
        let drained = await waitPendingEmpty(h)
        XCTAssertTrue(drained)

        // The sender retried: the same text again.
        try await receive(h, 1)
        let queued = await h.store.snapshot()?.pendingReceipts
        XCTAssertEqual(queued?.map(\.read), [true])
        XCTAssertEqual(queued?.map(\.withReceipt), [true])
        await h.parked()
        await h.advance(3_000)
        let second = await waitBatches(h, 2)
        XCTAssertTrue(second)
        let all = await batches(h)
        XCTAssertEqual(all[1].receipts, [pair(1)])
        XCTAssertEqual(all[1].reads, [pair(1)])
        let drained2 = await waitPendingEmpty(h)
        XCTAssertTrue(drained2)

        // Inside the 20 s window another copy is absorbed, whatever the kind.
        try await receive(h, 1)
        await h.settle()
        let none = await h.store.snapshot()?.pendingReceipts
        XCTAssertEqual(none?.count, 0)
        await h.engine.stop()
    }

    func testADuplicateMeetingAPendingReadOnlyEntryAddsTheReceiptToIt() async throws {
        let h = await readyHarness()
        try await receive(h, 1)
        await h.parked()
        await h.advance(3_000)
        let first = await waitBatches(h, 1)
        XCTAssertTrue(first)
        let drained = await waitPendingEmpty(h)
        XCTAssertTrue(drained)
        await markRead(h, 1)  // reads only, still pending
        try await receive(h, 1)  // the sender retried: re-receipt of a pair whose read is pending
        let pending = await h.store.snapshot()?.pendingReceipts
        XCTAssertEqual(pending?.count, 1)
        XCTAssertEqual(pending?.first?.withReceipt, true)
        await h.parked()
        await h.advance(3_000)
        let second = await waitBatches(h, 2)
        XCTAssertTrue(second)
        let last = await batches(h)[1]
        XCTAssertEqual(last.receipts, [pair(1)])
        XCTAssertEqual(last.reads, [pair(1)])
        await h.engine.stop()
    }

    func testAReReceiptOfAnUnreadTextStaysAReceipt() async throws {
        let h = await readyHarness()
        try await receive(h, 1)
        await h.parked()
        await h.advance(3_000)
        let first = await waitBatches(h, 1)
        XCTAssertTrue(first)
        let drained = await waitPendingEmpty(h)
        XCTAssertTrue(drained)
        try await receive(h, 1)
        await h.parked()
        await h.advance(3_000)
        let second = await waitBatches(h, 2)
        XCTAssertTrue(second)
        let all = await batches(h)
        XCTAssertEqual(all[1].receipts, [pair(1)])
        XCTAssertEqual(all[1].reads, [])
        await h.engine.stop()
    }

    func testTwelveMixedPendingEntriesFlushAsTenAndTwoKeepingTheirKind() async throws {
        let h = await readyHarness()
        for n in [1, 3, 4, 6, 8, 10, 12] { try await receive(h, n) }
        for n in [2, 5, 7, 9, 11] { await markRead(h, n) }  // texts with no pending receipt: reads only
        await h.parked()
        await h.advance(3_000)
        let ok = await waitBatches(h, 2)
        XCTAssertTrue(ok)
        await h.settle()
        let all = await batches(h)
        XCTAssertEqual(all.count, 2)
        XCTAssertEqual(all[0].receipts.count + all[0].reads.count, 10)
        XCTAssertEqual(all[1].receipts.count + all[1].reads.count, 2)
        XCTAssertEqual(all[0].receipts, [1, 3, 4, 6, 8, 10, 12].map { pair($0) })
        XCTAssertEqual(all[0].reads, [2, 5, 7].map { pair($0) })
        XCTAssertEqual(all[1].receipts, [])
        XCTAssertEqual(all[1].reads, [9, 11].map { pair($0) })
        let snap = await h.store.snapshot()
        XCTAssertEqual(snap?.readPairs, [2, 5, 7, 9, 11].map { pair($0) })
        await h.engine.stop()
    }

    func testTwelveReceiptsWithFiveUpgradedFlushAsTenAndSevenEntries() async throws {
        let h = await readyHarness()
        for n in 1...12 { try await receive(h, n) }
        for n in [2, 5, 7, 9, 11] { await markRead(h, n) }
        await h.parked()
        await h.advance(3_000)
        let ok = await waitBatches(h, 2)
        XCTAssertTrue(ok)
        await h.settle()
        let all = await batches(h)
        XCTAssertEqual(all.count, 2)
        // 1, 2(2), 3, 4, 5(2), 6, 7(2) = 10 entries; the next pair, 9, would be the 12th.
        XCTAssertEqual(all[0].receipts, (1...7).map { pair($0) })
        XCTAssertEqual(all[0].reads, [2, 5, 7].map { pair($0) })
        XCTAssertEqual(all[1].receipts, (8...12).map { pair($0) })
        XCTAssertEqual(all[1].reads, [9, 11].map { pair($0) })
        await h.engine.stop()
    }

    // MARK: Reads are not lost

    func testAReadDroppedByAgeStillCountsSoALaterReReceiptIsSentInBothLists() async throws {
        let h = await readyHarness()
        try await receive(h, 1)
        await h.parked()
        await h.advance(3_000)
        let first = await waitBatches(h, 1)
        XCTAssertTrue(first)
        let drained = await waitPendingEmpty(h)
        XCTAssertTrue(drained)

        await h.sender.setState(.unavailable)
        await h.settle()
        let accepted = await markRead(h, 1)
        XCTAssertTrue(accepted)
        let queued = await h.store.snapshot()?.pendingReceipts
        XCTAssertEqual(queued?.map(\.read), [true])
        await h.parked()
        await h.advance(30 * 60_000 + 1)
        let dropped = await waitPendingEmpty(h)
        XCTAssertTrue(dropped, "the queued read aged out while the node was away")
        let snap = await h.store.snapshot()
        XCTAssertEqual(snap?.readPairs, [pair(1)], "still the pair's read, though no entry went out")

        await h.sender.setState(.ready(myNodeNum: h.me))
        await h.settle()
        try await receive(h, 1)  // the sender retried
        await h.parked()
        await h.advance(3_000)
        let second = await waitBatches(h, 2)
        XCTAssertTrue(second)
        let last = await batches(h)[1]
        XCTAssertEqual(last.receipts, [pair(1)])
        XCTAssertEqual(last.reads, [pair(1)], "the re-receipt of a text the user read carries the read")
        await h.engine.stop()
    }

    func testMarkReadReportsFalseOnlyWhenNothingCouldBeRecorded() async throws {
        // A stopped engine: the caller must not treat the text as read.
        let h = await readyHarness()
        await h.engine.stop()
        let stopped = await markRead(h, 1)
        XCTAssertFalse(stopped)

        // A store that cannot be read: nothing is loaded.
        let flaky = DeliveryFlakyStore(loadsFail: true)
        let h2 = DeliveryHarness(state: .ready(myNodeNum: DeliveryHarness.me), store: DeliveryStoreBox(custom: flaky))
        await h2.startEngine()
        let notLoaded = await markRead(h2, 1)
        XCTAssertFalse(notLoaded)
        await h2.engine.stop()

        // Otherwise true, also when nothing is sent: an old text, an already read one.
        let h3 = await readyHarness()
        let old = await markRead(h3, 1, receivedAgoMs: h3.config.receiptMaxAgeMs + 1)
        XCTAssertTrue(old)
        let again = await markRead(h3, 1)
        XCTAssertTrue(again)
        let fresh = await markRead(h3, 2)
        XCTAssertTrue(fresh)
        let twice = await markRead(h3, 2)
        XCTAssertTrue(twice)
        await h3.engine.stop()
    }

    func testMarkReadOutcomeTellsWhetherAReadEntryWasQueued() async throws {
        let h = await readyHarness()
        let now = h.clock.nowMs()
        func outcome(_ n: Int, ago: Int64 = 0) async -> DeliveryEngine.ReadMarkOutcome {
            await h.engine.markReadOutcome(fromNode: peerB, msgId: textId(n), receivedAtMs: now - ago, now: now)
        }
        try await receive(h, 1)
        let joined = await outcome(1)
        XCTAssertEqual(joined, .queued, "joins the pending receipt")
        let again = await outcome(1)
        XCTAssertEqual(again, .notSent)
        let fresh = await outcome(2)
        XCTAssertEqual(fresh, .queued)
        let old = await outcome(3, ago: h.config.receiptMaxAgeMs + 1)
        XCTAssertEqual(old, .notSent, "remembered, not sent")
        await h.engine.setSendsReads(false)
        let off = await outcome(4)
        XCTAssertEqual(off, .notSent)
        await h.engine.stop()
        let stopped = await outcome(5)
        XCTAssertEqual(stopped, .notRecorded)
    }

    // MARK: Turning read receipts off

    func testWhileOffAReadQueuesNothingAndRecordsNothingButReportsTrue() async throws {
        let h = await readyHarness()
        await h.engine.setSendsReads(false)
        try await receive(h, 1)
        let accepted = await markRead(h, 1)
        XCTAssertTrue(accepted, "the app still marks the text read locally")
        let old = await markRead(h, 2, receivedAgoMs: h.config.receiptMaxAgeMs + 1)
        XCTAssertTrue(old)
        let snap = await h.store.snapshot()
        XCTAssertEqual(snap?.pendingReceipts.map(\.read), [false])
        XCTAssertEqual(snap?.readPairs, [], "not even an old text is remembered as read")
        await h.parked()
        await h.advance(3_000)
        let ok = await waitBatches(h, 1)
        XCTAssertTrue(ok)
        let batch = await batches(h)[0]
        XCTAssertEqual(batch.receipts, [pair(1)])
        XCTAssertEqual(batch.reads, [])
        await h.engine.stop()
    }

    func testWhileOffAReReceiptIsAPlainReceiptEvenForAReadText() async throws {
        let h = await readyHarness()
        try await receive(h, 1)
        await markRead(h, 1)
        await h.parked()
        await h.advance(3_000)
        let first = await waitBatches(h, 1)
        XCTAssertTrue(first)
        let drained = await waitPendingEmpty(h)
        XCTAssertTrue(drained)
        await h.engine.setSendsReads(false)
        try await receive(h, 1)
        let queued = await h.store.snapshot()?.pendingReceipts
        XCTAssertEqual(queued?.map(\.read), [false])
        await h.parked()
        await h.advance(3_000)
        let second = await waitBatches(h, 2)
        XCTAssertTrue(second)
        let last = await batches(h)[1]
        XCTAssertEqual(last.receipts, [pair(1)])
        XCTAssertEqual(last.reads, [])
        await h.engine.stop()
    }

    func testTurningOffFlushesABothListsEntryAsAPlainReceiptAndDropsAReadsOnlyOne() async throws {
        let h = await readyHarness()
        try await receive(h, 1)
        try await receive(h, 2)
        await markRead(h, 1)  // both lists
        await markRead(h, 3)  // reads only (no pending receipt for text 3)
        await h.engine.setSendsReads(false)
        await h.parked()
        await h.advance(3_000)
        let ok = await waitBatches(h, 1)
        XCTAssertTrue(ok)
        await h.settle()
        let all = await batches(h)
        XCTAssertEqual(all.count, 1)
        XCTAssertEqual(all[0].receipts, [pair(1), pair(2)])
        XCTAssertEqual(all[0].reads, [])
        let snap = await h.store.snapshot()
        XCTAssertEqual(snap?.pendingReceipts.count, 0, "the reads-only entry was dropped")
        XCTAssertEqual(snap?.readPairs, [])
        await h.engine.stop()
    }

    func testAReadsOnlyEntryIsDroppedWhenTurnedOffAndNothingIsSentForIt() async throws {
        let h = await readyHarness()
        try await receive(h, 1)
        await h.parked()
        await h.advance(3_000)
        let first = await waitBatches(h, 1)
        XCTAssertTrue(first)
        let drained = await waitPendingEmpty(h)
        XCTAssertTrue(drained)
        await markRead(h, 1)  // reads only
        await h.engine.setSendsReads(false)
        let dropped = await waitPendingEmpty(h)
        XCTAssertTrue(dropped)
        await h.advance(3_000)
        await h.settle()
        let sent = await h.sender.sent.count
        XCTAssertEqual(sent, 1, "no second envelope")
        await h.engine.stop()
    }

    func testTurningOnAgainSendsNoReadsForTextsReadWhileOff() async throws {
        let h = await readyHarness()
        await h.engine.setSendsReads(false)
        try await receive(h, 1)
        await markRead(h, 1)
        await h.parked()
        await h.advance(3_000)
        let first = await waitBatches(h, 1)
        XCTAssertTrue(first)
        let drained = await waitPendingEmpty(h)
        XCTAssertTrue(drained)

        await h.engine.setSendsReads(true)
        await h.settle()
        await h.advance(60_000)
        await h.settle()
        let sent = await h.sender.sent.count
        XCTAssertEqual(sent, 1, "nothing is sent for the text read while off")
        let snap = await h.store.snapshot()
        XCTAssertEqual(snap?.readPairs, [])
        // Its re-receipt is a plain receipt, since no read was ever recorded.
        try await receive(h, 1)
        let queued = await h.store.snapshot()?.pendingReceipts
        XCTAssertEqual(queued?.map(\.read), [false])
        // A text read after turning it on works again.
        await markRead(h, 2)
        let after = await h.store.snapshot()?.pendingReceipts
        XCTAssertEqual(after?.map(\.read), [false, true])
        await h.engine.stop()
    }

    // MARK: Receiving reads

    private func startedSender(_ h: DeliveryHarness) async throws -> OutboundMessage {
        let m = try await h.engine.send(text: "ahead")
        let wrote = await h.waitSent(1)
        XCTAssertTrue(wrote)
        return m
    }

    func testAnIncomingReadMarksDeliveredAndRecordsBothTimesPerMember() async throws {
        let h = await readyHarness()
        let m = try await startedSender(h)
        let t0 = h.clock.nowMs()
        let packetId = await h.sender.ids[0]
        await h.sender.emit(.handedToNode, packetId: packetId)
        let handed = await h.waitRecord(m.msgId) { $0.state == .handedToNode }
        XCTAssertTrue(handed)
        await h.advance(5_000)
        await h.sender.emit(.heardOnMesh, packetId: packetId)
        let heard = await h.waitRecord(m.msgId) { $0.state == .heardOnMesh }
        XCTAssertTrue(heard)
        await h.advance(7_000)

        let mine = Receipt(fromNode: h.me, msgId: m.msgId)
        await h.engine.handleInbound(try h.receiptsPacket(from: peerB, [], reads: [mine]))
        let r = await h.record(m.msgId)
        XCTAssertEqual(r?.state, .delivered)
        XCTAssertEqual(r?.deliveredTo, [peerB])
        XCTAssertEqual(r?.recipients, [RecipientStatus(node: peerB, deliveredAtMs: t0 + 12_000, readAtMs: t0 + 12_000)])
        XCTAssertEqual(r?.handedAtMs, t0, "set once, when the node took it")
        XCTAssertEqual(r?.heardAtMs, t0 + 5_000)

        // The same member again changes nothing (a set), and no update goes out for it.
        let collector = await h.collect()
        await h.advance(1_000)
        await h.engine.handleInbound(try h.receiptsPacket(from: peerB, [mine], reads: [mine]))
        await h.settle()
        let unchanged = await h.record(m.msgId)
        XCTAssertEqual(unchanged?.recipients, r?.recipients)
        let updates = await collector.outboundCount
        XCTAssertEqual(updates, 0)

        // Another member: delivered first, read later; each time is kept apart.
        await h.engine.handleInbound(try h.receiptsPacket(from: peerC, [mine]))
        await h.advance(2_000)
        await h.engine.handleInbound(try h.receiptsPacket(from: peerC, [], reads: [mine]))
        let both = await h.record(m.msgId)
        XCTAssertEqual(both?.deliveredTo, [peerB, peerC])
        XCTAssertEqual(both?.recipients.last, RecipientStatus(node: peerC, deliveredAtMs: t0 + 13_000, readAtMs: t0 + 15_000))
        XCTAssertEqual(both?.recipients.first, r?.recipients.first)
        await collector.stop()
        await h.engine.stop()
    }

    func testAReceiptOrReadThatDeliversAJumpingTextStampsTheEarlierStages() async throws {
        for useRead in [false, true] {
            let h = await readyHarness()
            let m = try await startedSender(h)  // written, but the node never answered
            let before = await h.record(m.msgId)
            XCTAssertNil(before?.handedAtMs)
            XCTAssertNil(before?.heardAtMs)
            await h.advance(4_000)
            let now = h.clock.nowMs()
            let mine = Receipt(fromNode: h.me, msgId: m.msgId)
            await h.engine.handleInbound(try h.receiptsPacket(from: peerB, useRead ? [] : [mine], reads: useRead ? [mine] : []))
            let r = await h.record(m.msgId)
            XCTAssertEqual(r?.state, .delivered)
            XCTAssertEqual(r?.handedAtMs, now, "read \(useRead)")
            XCTAssertEqual(r?.heardAtMs, now, "read \(useRead)")
            XCTAssertEqual(r?.recipients.first?.readAtMs, useRead ? now : nil)
            XCTAssertEqual(r?.recipients.first?.deliveredAtMs, now)
            await h.engine.stop()
        }
    }

    func testStageTimesAreSetOnceAndNeverClearedByLaterResults() async throws {
        let h = await readyHarness()
        let m = try await startedSender(h)
        let packetId = await h.sender.ids[0]
        await h.sender.emit(.heardOnMesh, packetId: packetId)  // straight to heard: both stages
        let heard = await h.waitRecord(m.msgId) { $0.state == .heardOnMesh }
        XCTAssertTrue(heard)
        let t0 = h.clock.nowMs()
        let first = await h.record(m.msgId)
        XCTAssertEqual(first?.handedAtMs, t0)
        XCTAssertEqual(first?.heardAtMs, t0)
        await h.advance(3_000)
        await h.sender.emit(.handedToNode, packetId: packetId)  // late and lower: no change
        await h.sender.emit(.heardOnMesh, packetId: packetId)
        await h.settle()
        let after = await h.record(m.msgId)
        XCTAssertEqual(after?.handedAtMs, t0)
        XCTAssertEqual(after?.heardAtMs, t0)
        await h.engine.stop()
    }

    func testAReadNamingAnotherNodeIsIgnored() async throws {
        let h = await readyHarness()
        let m = try await startedSender(h)
        let other = Receipt(fromNode: peerC, msgId: m.msgId)
        await h.engine.handleInbound(try h.receiptsPacket(from: peerB, [], reads: [other]))
        await h.settle()
        let r = await h.record(m.msgId)
        XCTAssertNotEqual(r?.state, .delivered)
        XCTAssertEqual(r?.recipients, [])
        XCTAssertEqual(r?.deliveredTo, [])
        await h.engine.stop()
    }

    func testTheSameReadsEnvelopeTwiceIsOneEffectAndOurOwnEchoIsIgnored() async throws {
        let h = await readyHarness()
        let m = try await startedSender(h)
        let mine = Receipt(fromNode: h.me, msgId: m.msgId)
        let packet = try h.receiptsPacket(from: peerB, [], reads: [mine])
        await h.engine.handleInbound(packet)
        let first = await h.record(m.msgId)
        let collector = await h.collect()
        await h.advance(2_000)
        await h.engine.handleInbound(packet)  // the same envelope relayed again: a duplicate
        await h.settle()
        let second = await h.record(m.msgId)
        XCTAssertEqual(second, first)
        let updates = await collector.outboundCount
        XCTAssertEqual(updates, 0)
        // Our own node's envelope (an echo, or another phone on the node) is ignored after Open.
        await h.engine.handleInbound(try h.receiptsPacket(from: h.me, [], reads: [mine]))
        await h.settle()
        let echoed = await h.record(m.msgId)
        XCTAssertEqual(echoed?.recipients, first?.recipients)
        await collector.stop()
        await h.engine.stop()
    }

    func testAReadTurnsAFailedTextIntoDelivered() async throws {
        let clock = ManualClock()
        let now = clock.nowMs()
        let failed = OutboundMessage(
            msgId: 0x77, text: "late", sentAtMs: now - 1_000, state: .failed, attempts: 5, failure: .noReceipt,
            updatedAtMs: now - 500, nonce: DeliveryNonces.nonce(forMsgId: 0x77), sealedFromNode: DeliveryHarness.me)
        let store = DeliveryStoreBox(InMemoryDeliveryStore(snapshot: DeliverySnapshot(outbound: [failed])))
        let h = DeliveryHarness(state: .ready(myNodeNum: DeliveryHarness.me), clock: clock, store: store)
        await h.startEngine()
        await h.engine.handleInbound(try h.receiptsPacket(
            from: peerB, [], reads: [Receipt(fromNode: h.me, msgId: 0x77)]))
        let r = await h.record(0x77)
        XCTAssertEqual(r?.state, .delivered)
        XCTAssertNil(r?.failure)
        XCTAssertEqual(r?.recipients, [RecipientStatus(node: peerB, deliveredAtMs: now, readAtMs: now)])
        XCTAssertEqual(r?.handedAtMs, now)
        await h.engine.stop()
    }

    // MARK: Replies

    func testAnIncomingReplyCarriesItsReference() async throws {
        let h = await readyHarness()
        let collector = await h.collect()
        let ref = Receipt(fromNode: h.me, msgId: 0x1234)
        let payload = try h.cipher.seal(
            .text(TextMessage(sentAtMs: h.clock.nowMs(), text: "re", replyTo: ref)), fromNode: peerB,
            nonce: DeliveryNonces.nonce(forMsgId: textId(1)))
        await h.engine.handleInbound(ReceivedPacket(from: peerB, payload: payload))
        let got = await eventually { await collector.texts.count == 1 }
        XCTAssertTrue(got)
        let texts = await collector.texts
        XCTAssertEqual(texts.first?.replyTo, ref)
        // And a plain text has none.
        try await receive(h, 2)
        let two = await eventually { await collector.texts.count == 2 }
        XCTAssertTrue(two)
        let plain = await collector.texts
        XCTAssertNil(plain[1].replyTo)
        await collector.stop()
        await h.engine.stop()
    }

    func testASentReplyKeepsItsReferenceThroughRetriesAndRestarts() async throws {
        let h = await readyHarness()
        let ref = Receipt(fromNode: peerB, msgId: textId(9))
        let m = try await h.engine.send(text: "answer", replyTo: ref)
        XCTAssertEqual(m.replyTo, ref)
        let wrote = await h.waitSent(1)
        XCTAssertTrue(wrote)
        await h.parked()  // the retry timer is set once the write returns
        await h.advance(25_000)  // the first retry is due after 20 s
        let retried = await h.waitSent(2)
        XCTAssertTrue(retried)
        let texts = await h.sentTexts()
        XCTAssertEqual(texts.map(\.body.replyTo), [ref, ref])
        XCTAssertEqual(texts.map(\.msgId), [m.msgId, m.msgId], "identical bytes: same nonce")
        let sent = await h.sender.sent
        XCTAssertEqual(sent[0].payload, sent[1].payload)
        let restarted = await h.restart(sender: DeliveryFakeSender(state: .ready(myNodeNum: h.me)))
        await restarted.start()
        let kept = await restarted.message(msgId: m.msgId)
        XCTAssertEqual(kept?.replyTo, ref)
        await restarted.stop()
    }

    // MARK: Old files

    /// What `FileDeliveryStore` wrote before replies and read receipts: none of the new keys.
    private let oldSnapshotJSON = """
    {"version":1,"outbound":[{"msgId":123,"text":"hi","sentAtMs":1700000000000,"state":"heardOnMesh","attempts":2,\
    "nextAttemptAtMs":1700000020000,"deliveredTo":[2864434397],"updatedAtMs":1700000001000,\
    "nonce":"AAAAAAAAAAAAAAAA","sealedFromNode":2863311617,"rejectCount":0}],\
    "pendingReceipts":[{"fromNode":3,"msgId":4,"firstArrivedAtMs":1700000002000,"lastArrivedAtMs":1700000002500}],\
    "replayWindow":{"capacity":4096,"nextSeq":1,"entries":[{"fromNode":3,"msgId":4,"sentAtMs":1700000001000,"seq":0}]}}
    """

    func testASnapshotWrittenBeforeRepliesAndReadsDecodesWithDefaults() throws {
        let snapshot = try JSONDecoder().decode(DeliverySnapshot.self, from: Data(oldSnapshotJSON.utf8))
        XCTAssertEqual(snapshot.version, 1)
        XCTAssertEqual(DeliverySnapshot.currentVersion, 5, "files are written as 5; a version 1 file still decodes")
        let record = try XCTUnwrap(snapshot.outbound.first)
        XCTAssertEqual(record.msgId, 123)
        XCTAssertEqual(record.deliveredTo, [2_864_434_397])
        XCTAssertEqual(record.recipients, [])
        XCTAssertNil(record.replyTo)
        XCTAssertNil(record.handedAtMs)
        XCTAssertNil(record.heardAtMs)
        XCTAssertEqual(snapshot.pendingReceipts.first?.read, false)
        XCTAssertEqual(snapshot.pendingReceipts.first?.lastArrivedAtMs, 1_700_000_002_500)
        XCTAssertEqual(snapshot.readPairs, [])
        XCTAssertEqual(snapshot.replayWindow.count, 1)
    }

    func testTheNewFieldsRoundTripAndAnOldFileSurvivesAFileStoreLoad() async throws {
        let record = OutboundMessage(
            msgId: 5, text: "x", sentAtMs: 1, state: .delivered, deliveredTo: [7], updatedAtMs: 2,
            nonce: Data(repeating: 1, count: 12), replyTo: Receipt(fromNode: 3, msgId: 4),
            recipients: [RecipientStatus(node: 7, deliveredAtMs: 10, readAtMs: 11)], handedAtMs: 8, heardAtMs: 9)
        let snapshot = DeliverySnapshot(
            outbound: [record], pendingReceipts: [PendingReceipt(fromNode: 1, msgId: 2, firstArrivedAtMs: 3, read: true)],
            readPairs: [Receipt(fromNode: 1, msgId: 2)])
        let back = try JSONDecoder().decode(DeliverySnapshot.self, from: JSONEncoder().encode(snapshot))
        XCTAssertEqual(back, snapshot)

        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("delivery-old-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("delivery-test.json")
        try Data(oldSnapshotJSON.utf8).write(to: url)
        let loaded = try await FileDeliveryStore(url: url).load()
        XCTAssertEqual(loaded?.outbound.map(\.msgId), [123], "not quarantined as corrupt")
        XCTAssertEqual(loaded?.readPairs, [])
        let siblings = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertEqual(siblings, ["delivery-test.json"])
    }
}
