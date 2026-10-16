import XCTest
import MeshProto
@testable import MeshKit

final class DeliveryInboundTests: XCTestCase {
    private let peerB = DeliveryHarness.peerB
    private let peerC = DeliveryHarness.peerC
    private func textId(_ n: Int) -> UInt64 { 0x2200_0000_0000_0000 + UInt64(n) }

    private func readyHarness(config: DeliveryConfig = DeliveryHarness.quietConfig) async -> DeliveryHarness {
        let h = DeliveryHarness(state: .ready(myNodeNum: DeliveryHarness.me), config: config)
        await h.startEngine()
        return h
    }

    // MARK: Filtering

    func testNonCrewPortIsIgnored() async throws {
        let h = await readyHarness()
        let collector = await h.collect()
        var packet = try h.textPacket(from: peerB, text: "hi", id: textId(1))
        packet.portNum = 1
        await h.engine.handleInbound(packet)
        await h.settle()
        let items = await collector.items
        XCTAssertTrue(items.isEmpty)
        let snap = await h.store.snapshot()
        XCTAssertTrue(snap?.pendingReceipts.isEmpty ?? true)
        await h.engine.stop()
    }

    func testBadEnvelopesAreDroppedWithTheEnvelopeError() async throws {
        let h = await readyHarness()
        let collector = await h.collect()

        // Garbage bytes.
        await h.engine.handleInbound(ReceivedPacket(from: peerB, payload: Data([0xFF, 0xFF, 0xFF])))
        // Flipped last byte: authentication fails.
        var tampered = try h.textPacket(from: peerB, text: "hi", id: textId(1))
        tampered.payload[tampered.payload.count - 1] ^= 0x01
        await h.engine.handleInbound(tampered)
        // Right key, claimed to come from another node: the AAD no longer matches.
        var spoofed = try h.textPacket(from: peerB, text: "hi", id: textId(2))
        spoofed.from = peerC
        await h.engine.handleInbound(spoofed)
        // A different crew's key.
        let other = CrewCipher(crewKey: try CrewKey(bytes: Data(repeating: 0x99, count: 32)))
        let foreign = try other.seal(.text(TextMessage(sentAtMs: h.clock.nowMs(), text: "x")), fromNode: peerB)
        await h.engine.handleInbound(ReceivedPacket(from: peerB, payload: foreign))

        let four = await eventually { await collector.dropReasons.count == 4 }
        XCTAssertTrue(four)
        await h.settle()
        let reasons = await collector.dropReasons
        XCTAssertEqual(reasons.count, 4)
        XCTAssertEqual(reasons[1], EnvelopeError.authFailed.rawValue)
        XCTAssertEqual(reasons[2], EnvelopeError.authFailed.rawValue)
        XCTAssertEqual(reasons[3], EnvelopeError.keyIdMismatch.rawValue)
        let texts = await collector.texts
        XCTAssertTrue(texts.isEmpty)
        // Nothing that failed to open touched the window or owes a receipt.
        let snap = await h.store.snapshot()
        XCTAssertTrue(snap?.pendingReceipts.isEmpty ?? true)
        await h.engine.stop()
    }

    func testOwnPacketsAreIgnored() async throws {
        let h = await readyHarness()
        let collector = await h.collect()
        let own = try h.textPacket(from: h.me, text: "echo", id: textId(1))
        await h.engine.handleInbound(own)
        await h.settle()
        let texts = await collector.texts
        XCTAssertTrue(texts.isEmpty)
        await h.advance(10_000)
        await h.settle()
        let receipts = await h.sentReceipts()
        XCTAssertTrue(receipts.isEmpty)
        await h.engine.stop()
    }

    func testStaleAndFutureAreDroppedWithoutReceipt() async throws {
        let h = await readyHarness()
        let collector = await h.collect()
        let now = h.clock.nowMs()
        await h.engine.handleInbound(try h.textPacket(
            from: peerB, text: "old", id: textId(1), sentAtMs: now - ReplayWindow.maxAgeMs - 1))
        await h.engine.handleInbound(try h.textPacket(
            from: peerB, text: "future", id: textId(2), sentAtMs: now + ReplayWindow.maxFutureMs + 1))
        // The boundaries themselves are accepted.
        await h.engine.handleInbound(try h.textPacket(
            from: peerB, text: "edge old", id: textId(3), sentAtMs: now - ReplayWindow.maxAgeMs))
        await h.engine.handleInbound(try h.textPacket(
            from: peerB, text: "edge new", id: textId(4), sentAtMs: now + ReplayWindow.maxFutureMs))
        let seen = await eventually {
            let t = await collector.texts.count
            let d = await collector.dropReasons.count
            return t == 2 && d == 2
        }
        XCTAssertTrue(seen)
        let reasons = await collector.dropReasons
        XCTAssertEqual(reasons, [ReplayVerdict.stale.rawValue, ReplayVerdict.future.rawValue])
        let texts = await collector.texts.map(\.text)
        XCTAssertEqual(texts, ["edge old", "edge new"])
        let snap = await h.store.snapshot()
        XCTAssertEqual(snap?.pendingReceipts.map(\.msgId), [textId(3), textId(4)])
        await h.engine.stop()
    }

    // MARK: Texts

    func testNewTextIsSurfacedWithItsFields() async throws {
        let h = await readyHarness()
        let collector = await h.collect()
        let sentAt = h.clock.nowMs() - 5_000
        var packet = try h.textPacket(from: peerB, text: "on my way", id: textId(1), sentAtMs: sentAt, hopStart: 3, hopLimit: 1)
        packet.receivedAtMs = h.clock.nowMs() - 100
        await h.engine.handleInbound(packet)
        let got = await eventually { await collector.texts.count == 1 }
        XCTAssertTrue(got)
        let texts = await collector.texts
        XCTAssertEqual(texts, [IncomingText(
            fromNode: peerB, msgId: textId(1), text: "on my way", sentAtMs: sentAt,
            receivedAtMs: h.clock.nowMs() - 100, hopsAway: 2)])
        await h.engine.stop()
    }

    func testDuplicateTextIsNotSurfacedTwiceButEarnsAnotherReceipt() async throws {
        let h = await readyHarness()
        let collector = await h.collect()
        let packet = try h.textPacket(from: peerB, text: "dup", id: textId(1))
        await h.engine.handleInbound(packet)
        await h.engine.handleInbound(packet)
        let got = await eventually { await collector.texts.count >= 1 }
        XCTAssertTrue(got)
        await h.settle()
        let early = await collector.texts
        XCTAssertEqual(early.count, 1)

        // First receipt goes out after the debounce.
        await h.parked()
        await h.advance(3_000)
        let first = await eventually { await h.sentReceipts().count == 1 }
        XCTAssertTrue(first)
        let firstList = await h.sentReceipts()
        XCTAssertEqual(firstList.count, 1)
        guard let firstBatch = firstList.first?.batch else { return }
        XCTAssertEqual(firstBatch.receipts, [Receipt(fromNode: peerB, msgId: textId(1))])
        // Wait until the flush is fully booked (a retry arriving mid-send is covered by it).
        let booked = await eventually { await h.store.snapshot()?.pendingReceipts.isEmpty == true }
        XCTAssertTrue(booked)

        // The sender retried (our receipt was lost): same bytes again.
        await h.engine.handleInbound(packet)
        await h.settle()
        let still = await collector.texts
        XCTAssertEqual(still.count, 1)
        await h.parked()
        await h.advance(3_000)
        let second = await eventually { await h.sentReceipts().count == 2 }
        XCTAssertTrue(second)
        let secondList = await h.sentReceipts()
        XCTAssertEqual(secondList.count, 2)
        guard secondList.count == 2 else { return }
        let secondBatch = secondList[1].batch
        XCTAssertEqual(secondBatch.receipts, [Receipt(fromNode: peerB, msgId: textId(1))])
        await h.engine.stop()
    }

    func testRosterAnnounceIsSurfacedOnce() async throws {
        let h = await readyHarness()
        let collector = await h.collect()
        let packet = try h.rosterPacket(from: peerB, uid: "uid-b", name: "Bea")
        await h.engine.handleInbound(packet)
        await h.engine.handleInbound(packet)
        let got = await eventually { await collector.items.count >= 1 }
        XCTAssertTrue(got)
        await h.settle()
        let rosters = await collector.items.compactMap { u -> RosterAnnounce? in
            if case .roster(let n, let r) = u, n == peerB { return r } else { return nil }
        }
        XCTAssertEqual(rosters.count, 1)
        XCTAssertEqual(rosters.first?.uid, "uid-b")
        XCTAssertEqual(rosters.first?.displayName, "Bea")
        // Roster announces are not acknowledged.
        await h.advance(30_000)
        await h.settle()
        let receipts = await h.sentReceipts()
        XCTAssertTrue(receipts.isEmpty)
        await h.engine.stop()
    }
}

final class DeliveryReceiptBatchingTests: XCTestCase {
    private let peerB = DeliveryHarness.peerB
    private func textId(_ n: Int) -> UInt64 { 0x2200_0000_0000_0000 + UInt64(n) }

    private func readyHarness(config: DeliveryConfig = DeliveryHarness.quietConfig) async -> DeliveryHarness {
        let h = DeliveryHarness(state: .ready(myNodeNum: DeliveryHarness.me), config: config)
        await h.startEngine()
        return h
    }

    private func receive(_ h: DeliveryHarness, _ n: Int, from node: UInt32 = DeliveryHarness.peerB) async throws {
        await h.engine.handleInbound(try h.textPacket(from: node, text: "t\(n)", id: textId(n)))
    }

    func testFlushesAfterDebounceWithCorrectEnvelope() async throws {
        let h = await readyHarness()
        try await receive(h, 1)
        let arrivedAt = h.clock.nowMs()
        await h.parked()
        await h.advance(2_999)
        await h.settle()
        let early = await h.sentReceipts()
        XCTAssertTrue(early.isEmpty)
        await h.advance(1)
        let ok = await eventually { await h.sentReceipts().count == 1 }
        XCTAssertTrue(ok)
        let sent = await h.sentReceipts()[0]
        XCTAssertEqual(sent.batch.receipts, [Receipt(fromNode: peerB, msgId: textId(1))])
        XCTAssertEqual(sent.batch.sentAtMs, arrivedAt + 3_000)
        XCTAssertTrue(sent.packet.wantAck, "spec 11 reference default since 0.3.0 (P4-18)")
        XCTAssertEqual(sent.packet.to, MeshKit.broadcastNode)
        XCTAssertEqual(sent.packet.hopLimit, 3)
        XCTAssertEqual(sent.packet.portNum, 256)
        // Sent: no longer pending (the store is saved after the write returns).
        let cleared = await eventually { await h.store.snapshot()?.pendingReceipts.count == 0 }
        XCTAssertTrue(cleared, "still pending after the write")
        await h.engine.stop()
    }

    func testEachArrivalRestartsTheDebounce() async throws {
        let h = await readyHarness()
        try await receive(h, 1)
        await h.parked()
        await h.advance(2_000)
        try await receive(h, 2)
        await h.parked()
        await h.advance(2_999)
        await h.settle()
        let early = await h.sentReceipts()
        XCTAssertTrue(early.isEmpty)
        await h.advance(1)
        let ok = await eventually { await h.sentReceipts().count == 1 }
        XCTAssertTrue(ok)
        let batch = await h.sentReceipts()[0].batch
        XCTAssertEqual(batch.receipts.map(\.msgId), [textId(1), textId(2)])
        await h.engine.stop()
    }

    func testMaxDelayCapsTheDebounceFromTheFirstArrival() async throws {
        let h = await readyHarness()
        try await receive(h, 1)
        for n in 2...5 {
            await h.parked()
            await h.advance(2_000)
            try await receive(h, n)
        }
        // t = 8 s, a text just arrived: debounce alone would wait until 11 s.
        await h.parked()
        await h.advance(1_999)
        await h.settle()
        let early = await h.sentReceipts()
        XCTAssertTrue(early.isEmpty)
        await h.advance(1)
        let ok = await eventually { await h.sentReceipts().count == 1 }
        XCTAssertTrue(ok)
        let batch = await h.sentReceipts()[0].batch
        XCTAssertEqual(batch.receipts.count, 5)
        await h.engine.stop()
    }

    func testMoreThanTenReceiptsSplitIntoOrderedEnvelopes() async throws {
        let h = await readyHarness()
        for n in 1...25 { try await receive(h, n) }
        await h.parked()
        await h.advance(3_000)
        let ok = await eventually { await h.sentReceipts().count == 3 }
        XCTAssertTrue(ok)
        let batches = await h.sentReceipts()
        XCTAssertEqual(batches.map(\.batch.receipts.count), [CrewCipher.maxReceipts, CrewCipher.maxReceipts, 5])
        XCTAssertEqual(batches.flatMap(\.batch.receipts).map(\.msgId), (1...25).map { textId($0) })
        XCTAssertTrue(batches.allSatisfy { $0.packet.wantAck })
        // Fresh nonce per envelope: the msgIds (nonce prefixes) all differ.
        let nonceIds = try await h.sender.sent.map { try h.open($0).msgId }
        XCTAssertEqual(Set(nonceIds).count, 3)
        await h.engine.stop()
    }

    func testSameTextTwiceIsOneReceipt() async throws {
        let h = await readyHarness()
        try await receive(h, 1)
        try await receive(h, 1)
        try await receive(h, 2, from: DeliveryHarness.peerC)
        await h.parked()
        await h.advance(3_000)
        let ok = await eventually { await h.sentReceipts().count == 1 }
        XCTAssertTrue(ok)
        let receipts = await h.sentReceipts()[0].batch.receipts
        XCTAssertEqual(receipts, [
            Receipt(fromNode: peerB, msgId: textId(1)),
            Receipt(fromNode: DeliveryHarness.peerC, msgId: textId(2)),
        ])
        await h.engine.stop()
    }

    func testPendingReceiptsWaitForReadyThenFlush() async throws {
        let h = DeliveryHarness()
        await h.startEngine()
        try await receive(h, 1)
        await h.parked()
        await h.advance(60_000)
        await h.settle()
        let none = await h.sender.sent.count
        XCTAssertEqual(none, 0)
        let snap = await h.store.snapshot()
        XCTAssertEqual(snap?.pendingReceipts.map(\.msgId), [textId(1)])
        await h.sender.setState(.ready(myNodeNum: h.me))
        let ok = await eventually { await h.sentReceipts().count == 1 }
        XCTAssertTrue(ok)
        await h.engine.stop()
    }

    /// Spec 11: dropped once 30 min have passed since it was queued, inclusive.
    func testPendingReceiptsOlderThanMaxAgeAreDropped() async throws {
        let h = DeliveryHarness()
        await h.startEngine()
        try await receive(h, 1)
        let maxAge = h.config.receiptMaxAgeMs
        XCTAssertEqual(maxAge, 30 * 60_000)
        await h.parked()
        await h.advance(maxAge - 1)
        await h.settle()
        let kept = await h.store.snapshot()
        XCTAssertEqual(kept?.pendingReceipts.count, 1)
        await h.advance(1)
        let dropped = await eventually { await h.store.snapshot()?.pendingReceipts.isEmpty == true }
        XCTAssertTrue(dropped)
        await h.sender.setState(.ready(myNodeNum: h.me))
        await h.settle()
        await h.advance(60_000)
        await h.settle()
        let sent = await h.sender.sent.count
        XCTAssertEqual(sent, 0)
        await h.engine.stop()
    }

    func testSendFailureKeepsReceiptsPendingAndDoesNotSpin() async throws {
        let h = await readyHarness()
        await h.sender.setFailure(.transportFailed("gatt"))
        try await receive(h, 1)
        await h.parked()
        await h.advance(3_000)
        let tried = await eventually { await h.sender.failedSends >= 1 }
        XCTAssertTrue(tried)
        await h.settle()
        let failures = await h.sender.failedSends
        XCTAssertLessThanOrEqual(failures, 2)
        let snap = await h.store.snapshot()
        XCTAssertEqual(snap?.pendingReceipts.map(\.msgId), [textId(1)])

        await h.sender.setFailure(nil)
        await h.parked()
        await h.advance(h.config.sendErrorRetryDelayMs)
        let ok = await eventually { await h.sentReceipts().count == 1 }
        XCTAssertTrue(ok)
        await h.engine.stop()
    }

    /// Spec 11: a refusal under 6.3 is final, so the chunk is dropped instead of
    /// blocking every later receipt behind it.
    func testReceiptsRefusedAsTooLargeAreDroppedAndLaterReceiptsFlow() async throws {
        let h = await readyHarness()
        await h.sender.setFailure(.payloadTooLarge)
        for n in 1...12 { try await receive(h, n) }
        await h.parked()
        await h.advance(3_000)
        // Both chunks (10 + 2) were tried once and dropped.
        let tried = await eventually { await h.sender.failedSends == 2 }
        XCTAssertTrue(tried)
        let dropped = await eventually { await h.store.snapshot()?.pendingReceipts.isEmpty == true }
        XCTAssertTrue(dropped)
        await h.advance(h.config.receiptMaxAgeMs)
        await h.settle()
        let retries = await h.sender.failedSends
        XCTAssertEqual(retries, 2, "never retried")

        await h.sender.setFailure(nil)
        try await receive(h, 13)
        await h.parked()
        await h.advance(3_000)
        let ok = await eventually { await h.sentReceipts().count == 1 }
        XCTAssertTrue(ok)
        let batch = await h.sentReceipts()[0].batch
        XCTAssertEqual(batch.receipts, [Receipt(fromNode: peerB, msgId: textId(13))])
        await h.engine.stop()
    }

    func testReceiptsGoWithWantAckButAreNeverTracked() async throws {
        let h = await readyHarness()
        for n in 1...12 { try await receive(h, n) }
        await h.parked()
        await h.advance(3_000)
        let ok = await eventually { await h.sentReceipts().count == 2 }
        XCTAssertTrue(ok)
        let packets = await h.sender.sent
        XCTAssertTrue(packets.allSatisfy { $0.wantAck }, "want_ack is the node's retransmission, not a client retry")
        // No outbound record was created for them.
        let outbound = await h.engine.outbound()
        XCTAssertTrue(outbound.isEmpty)
        await h.engine.stop()
    }

    func testReceiptEnvelopesUseTheConfiguredChannel() async throws {
        let h = DeliveryHarness(state: .ready(myNodeNum: DeliveryHarness.me), channel: 3)
        await h.startEngine()
        try await receive(h, 1)
        await h.parked()
        await h.advance(3_000)
        let ok = await eventually { await h.sentReceipts().count == 1 }
        XCTAssertTrue(ok)
        let channel = await h.sender.sent[0].channel
        XCTAssertEqual(channel, 3)
        await h.engine.stop()
    }
}
