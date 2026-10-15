import CryptoKit
import XCTest
@testable import MeshKit

/// Spec section 11 rules that are easy to get subtly wrong: re-receipt rate limit,
/// no receipt for anything that fails Open, and never sealing under node 0.
final class DeliveryReReceiptTests: XCTestCase {
    private let peerB = DeliveryHarness.peerB
    private func textId(_ n: Int) -> UInt64 { 0x3300_0000_0000_0000 + UInt64(n) }

    private func readyHarness(config: DeliveryConfig = DeliveryHarness.quietConfig) async -> DeliveryHarness {
        let h = DeliveryHarness(state: .ready(myNodeNum: DeliveryHarness.me), config: config)
        await h.startEngine()
        return h
    }

    /// Flushes whatever is pending (3 s debounce) and waits until `count` receipt envelopes went out.
    private func flush(_ h: DeliveryHarness, expecting count: Int) async -> Bool {
        await h.parked()
        await h.advance(h.config.receiptDebounceMs)
        let sent = await eventually { await h.sentReceipts().count == count }
        let booked = await eventually { await h.store.snapshot()?.pendingReceipts.isEmpty == true }
        return sent && booked
    }

    private func pendingCount(_ h: DeliveryHarness) async -> Int {
        await h.store.snapshot()?.pendingReceipts.count ?? 0
    }

    func testDefaultReReceiptIntervalIsTwentySeconds() {
        XCTAssertEqual(DeliveryConfig().reReceiptIntervalMs, 20_000)
    }

    func testBurstOfDuplicatesEarnsOneReReceiptThenAnotherAfterTheInterval() async throws {
        let h = await readyHarness()
        let collector = await h.collect()
        let packet = try h.textPacket(from: peerB, text: "retrying", id: textId(1))
        await h.engine.handleInbound(packet)
        let first = await flush(h, expecting: 1)
        XCTAssertTrue(first)

        // A burst of retries: one re-receipt, the rest absorbed.
        let reReceiptQueuedAt = h.clock.nowMs()
        for _ in 0..<5 { await h.engine.handleInbound(packet) }
        await h.settle()
        let pendingAfterBurst = await pendingCount(h)
        XCTAssertEqual(pendingAfterBurst, 1)
        let second = await flush(h, expecting: 2)
        XCTAssertTrue(second)

        // Inside 20 s of the re-receipt being queued: absorbed, nothing owed.
        await h.engine.handleInbound(packet)
        await h.advance(reReceiptQueuedAt + 19_999 - h.clock.nowMs())
        await h.engine.handleInbound(packet)
        await h.settle()
        let absorbed = await pendingCount(h)
        XCTAssertEqual(absorbed, 0)
        let stillTwo = await h.sentReceipts().count
        XCTAssertEqual(stillTwo, 2)

        // 20 s after the previous re-receipt was queued: another one.
        await h.advance(1)
        await h.engine.handleInbound(packet)
        await h.settle()
        let owedAgain = await pendingCount(h)
        XCTAssertEqual(owedAgain, 1)
        let third = await flush(h, expecting: 3)
        XCTAssertTrue(third)

        let receipts = await h.sentReceipts().map(\.batch.receipts)
        XCTAssertEqual(receipts, Array(repeating: [Receipt(fromNode: peerB, msgId: textId(1))], count: 3))
        let texts = await collector.texts
        XCTAssertEqual(texts.count, 1, "a duplicate is never shown again")
        await h.engine.stop()
    }

    /// The receipt for the first accepted copy does not start the 20 s window.
    func testFirstReceiptDoesNotCountAgainstTheLimit() async throws {
        let h = await readyHarness()
        let packet = try h.textPacket(from: peerB, text: "first", id: textId(1))
        await h.engine.handleInbound(packet)
        let first = await flush(h, expecting: 1)
        XCTAssertTrue(first)
        // An immediate duplicate (3 s after the first receipt was queued) still earns one.
        await h.engine.handleInbound(packet)
        let second = await flush(h, expecting: 2)
        XCTAssertTrue(second)
        await h.engine.handleInbound(packet)
        await h.settle()
        let absorbed = await pendingCount(h)
        XCTAssertEqual(absorbed, 0)
        await h.engine.stop()
    }

    /// A copy that arrives while its receipt is still owed adds nothing and costs no re-receipt.
    func testDuplicateWhileStillPendingIsNotAddedTwiceAndKeepsTheReReceipt() async throws {
        let h = await readyHarness()
        let packet = try h.textPacket(from: peerB, text: "twice", id: textId(1))
        await h.engine.handleInbound(packet)
        await h.engine.handleInbound(packet)
        await h.settle()
        let one = await pendingCount(h)
        XCTAssertEqual(one, 1)
        let first = await flush(h, expecting: 1)
        XCTAssertTrue(first)
        let batch = await h.sentReceipts().first?.batch
        XCTAssertEqual(batch?.receipts, [Receipt(fromNode: peerB, msgId: textId(1))])
        // The absorbed copy did not use up the re-receipt.
        await h.engine.handleInbound(packet)
        let second = await flush(h, expecting: 2)
        XCTAssertTrue(second)
        await h.engine.stop()
    }

    func testLimitIsPerPair() async throws {
        let h = await readyHarness()
        let b1 = try h.textPacket(from: peerB, text: "b1", id: textId(1))
        let b2 = try h.textPacket(from: peerB, text: "b2", id: textId(2))
        let c1 = try h.textPacket(from: DeliveryHarness.peerC, text: "c1", id: textId(1))
        for p in [b1, b2, c1] { await h.engine.handleInbound(p) }
        let first = await flush(h, expecting: 1)
        XCTAssertTrue(first)
        for _ in 0..<3 { for p in [b1, b2, c1] { await h.engine.handleInbound(p) } }
        let second = await flush(h, expecting: 2)
        XCTAssertTrue(second)
        let batches = await h.sentReceipts().map(\.batch.receipts)
        XCTAssertEqual(batches.dropFirst().first, [
            Receipt(fromNode: peerB, msgId: textId(1)),
            Receipt(fromNode: peerB, msgId: textId(2)),
            Receipt(fromNode: DeliveryHarness.peerC, msgId: textId(1)),
        ])
        await h.engine.stop()
    }

    func testIntervalIsAConfigKnob() async throws {
        var cfg = DeliveryHarness.quietConfig
        cfg.reReceiptIntervalMs = 10_000
        let h = await readyHarness(config: cfg)
        let packet = try h.textPacket(from: peerB, text: "knob", id: textId(1))
        await h.engine.handleInbound(packet)
        let first = await flush(h, expecting: 1)
        XCTAssertTrue(first)
        await h.engine.handleInbound(packet)
        let second = await flush(h, expecting: 2)
        XCTAssertTrue(second)
        // 3 s after the re-receipt was queued: absorbed; 10 s after: another.
        await h.engine.handleInbound(packet)
        await h.settle()
        let absorbed = await pendingCount(h)
        XCTAssertEqual(absorbed, 0)
        await h.advance(7_000)
        await h.engine.handleInbound(packet)
        let third = await flush(h, expecting: 3)
        XCTAssertTrue(third)
        await h.engine.stop()
    }

    /// A receipt or roster duplicate never earns a receipt, limit or not.
    func testOnlyTextDuplicatesAreReReceipted() async throws {
        let h = await readyHarness()
        let roster = try h.rosterPacket(from: peerB)
        let receipts = try h.receiptsPacket(from: peerB, [Receipt(fromNode: 1, msgId: 2)])
        for _ in 0..<3 {
            await h.engine.handleInbound(roster)
            await h.engine.handleInbound(receipts)
        }
        await h.settle()
        let owed = await pendingCount(h)
        XCTAssertEqual(owed, 0)
        await h.advance(30_000)
        await h.settle()
        let sent = await h.sender.sent.count
        XCTAssertEqual(sent, 0)
        await h.engine.stop()
    }
}

// MARK: - No receipt for what fails Open

final class DeliveryNoReceiptTests: XCTestCase {
    private let peerB = DeliveryHarness.peerB
    private let id: UInt64 = 0x4400_0000_0000_0001

    /// An authentic envelope (right key, right `fromNode`) around `plaintext`, built from
    /// spec sections 3.1 and 4 directly, so the body can break the limits seal enforces.
    private func authenticEnvelope(plaintext: [UInt8], type: UInt8 = 1, from node: UInt32, key: CrewKey) throws -> Data {
        let nonce = DeliveryNonces.nonce(forMsgId: id)
        let keyId = key.keyId
        func be(_ v: UInt32) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: v >> (24 - 8 * UInt32($0))) } }
        func le(_ v: UInt32) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: v >> (8 * UInt32($0))) } }
        let aad = Data([1, type] + be(keyId) + be(node))
        let box = try AES.GCM.seal(
            Data(plaintext), using: SymmetricKey(data: key.envelopeKey),
            nonce: try AES.GCM.Nonce(data: nonce), authenticating: aad)
        let ct = [UInt8](box.ciphertext + box.tag)
        XCTAssertLessThan(ct.count, 128, "one-byte length varint below")
        var out: [UInt8] = [0x08, 0x01, 0x10, type]
        if keyId != 0 { out += [0x1D] + le(keyId) }
        out += [0x22, 0x0C] + [UInt8](nonce)
        out += [0x2A, UInt8(ct.count)] + ct
        return Data(out)
    }

    /// `08 <sent_at_ms varint>`.
    private func sentAt(_ ms: Int64) -> [UInt8] {
        var v = UInt64(ms)
        var out: [UInt8] = [0x08]
        while v >= 0x80 {
            out.append(UInt8(v & 0x7F) | 0x80)
            v >>= 7
        }
        out.append(UInt8(v))
        return out
    }

    func testAuthenticEnvelopeWithABadBodyEarnsNoReceiptAndLeavesTheWindowAlone() async throws {
        let h = DeliveryHarness(state: .ready(myNodeNum: DeliveryHarness.me))
        await h.startEngine()
        let collector = await h.collect()
        let now = h.clock.nowMs()
        let cases: [(plaintext: [UInt8], reason: EnvelopeError)] = [
            (sentAt(now), .invalidBody),                                         // no text: 0 bytes
            (sentAt(now) + [0x12, 0x01, 0xFF], .malformedBody),                  // invalid UTF-8
            (sentAt(now) + [0x12, 0x05, 0x61], .malformedBody),                  // length past the end
        ]
        var expected: [String] = []
        for c in cases {
            let payload = try authenticEnvelope(plaintext: c.plaintext, from: peerB, key: DeliveryHarness.testKey)
            // Sanity: it really is authentic and fails exactly at the body.
            XCTAssertThrowsError(try h.cipher.open(payload, fromNode: peerB)) {
                XCTAssertEqual($0 as? EnvelopeError, c.reason)
            }
            await h.engine.handleInbound(ReceivedPacket(from: peerB, payload: payload))
            expected.append(c.reason.rawValue)
        }

        let expectedCount = expected.count
        let dropped = await eventually { await collector.dropReasons.count == expectedCount }
        XCTAssertTrue(dropped)
        let reasons = await collector.dropReasons
        XCTAssertEqual(reasons, expected)
        let owed = await h.store.snapshot()?.pendingReceipts ?? []
        XCTAssertTrue(owed.isEmpty)
        // Past every flush deadline: no Receipts envelope, ever.
        await h.advance(h.config.receiptMaxDelayMs + h.config.receiptMaxAgeMs)
        await h.settle()
        let receipts = await h.sentReceipts()
        XCTAssertTrue(receipts.isEmpty)
        let texts = await collector.texts
        XCTAssertTrue(texts.isEmpty)

        // None of them touched the window: a valid text with the same (node, msgId) is new.
        await h.engine.handleInbound(try h.textPacket(from: peerB, text: "valid", id: id))
        let accepted = await eventually { await collector.texts.count == 1 }
        XCTAssertTrue(accepted)
        await h.engine.stop()
    }
}

// MARK: - Never seal under an unknown or zero node number

final class DeliveryNodeNumberTests: XCTestCase {
    private let peerB = DeliveryHarness.peerB
    private let me = DeliveryHarness.me
    private let inboundId: UInt64 = 0x5500_0000_0000_0001

    func testNothingIsSealedWhileTheNodeNumberIsUnknown() async throws {
        let h = DeliveryHarness()
        await h.startEngine()
        let m = try await h.engine.send(text: "who am I")
        await h.engine.handleInbound(try h.textPacket(from: peerB, text: "hi", id: inboundId))
        await h.settle()
        await h.advance(120_000)
        await h.settle()
        let sent = await h.sender.sent.count
        let tried = await h.sender.failedSends
        XCTAssertEqual(sent, 0)
        XCTAssertEqual(tried, 0, "nothing may even be attempted")
        let rec = await h.record(m.msgId)
        XCTAssertEqual(rec?.state, .queued)
        XCTAssertEqual(rec?.attempts, 0)
        XCTAssertNil(rec?.sealedFromNode)
        let owed = await h.store.snapshot()?.pendingReceipts.map(\.msgId)
        XCTAssertEqual(owed, [inboundId])
        await h.engine.stop()
    }

    func testReadyWithNodeZeroIsTreatedAsUnknown() async throws {
        let h = DeliveryHarness(state: .ready(myNodeNum: 0))
        await h.startEngine()
        let m = try await h.engine.send(text: "sealed later")
        await h.engine.handleInbound(try h.textPacket(from: peerB, text: "hi", id: inboundId))
        await h.settle()
        await h.advance(120_000)
        await h.settle()
        let none = await h.sender.sent.count
        XCTAssertEqual(none, 0, "nothing may be sealed under node 0")
        let rec = await h.record(m.msgId)
        XCTAssertEqual(rec?.state, .queued)
        XCTAssertEqual(rec?.attempts, 0)
        XCTAssertNil(rec?.sealedFromNode)
        let stored = await h.store.snapshot()?.outbound.first?.sealedFromNode
        XCTAssertNil(stored)

        // The real number arrives: the text and the owed receipt go out under it.
        await h.sender.setState(.ready(myNodeNum: me))
        let both = await h.waitSent(2)
        XCTAssertTrue(both)
        for packet in await h.sender.sent {
            XCTAssertNoThrow(try h.open(packet, from: me))
            XCTAssertThrowsError(try h.open(packet, from: 0))
        }
        let node = me
        let sealed = await h.waitRecord(m.msgId) { $0.sealedFromNode == node && $0.attempts == 1 }
        XCTAssertTrue(sealed)
        await h.engine.stop()
    }

    /// A node that reports 0 after a real number neither re-seals nor fails the text.
    func testReadyZeroAfterARealNumberWaitsForTheRealOne() async throws {
        let h = DeliveryHarness(state: .ready(myNodeNum: me))
        await h.startEngine()
        let m = try await h.engine.send(text: "keep my nonce")
        let first = await h.waitSent(1)
        XCTAssertTrue(first)
        await h.sender.setState(.ready(myNodeNum: 0))
        await h.settle()
        await h.advance(60_000)
        await h.settle()
        let stillOne = await h.sender.sent.count
        XCTAssertEqual(stillOne, 1)
        let rec = await h.record(m.msgId)
        XCTAssertEqual(rec?.state, .queued, "node 0 is not a node change")
        XCTAssertNil(rec?.failure)
        XCTAssertEqual(rec?.attempts, 1)
        XCTAssertEqual(rec?.sealedFromNode, me)
        await h.sender.setState(.ready(myNodeNum: me))
        let retried = await h.waitSent(2)
        XCTAssertTrue(retried)
        let sent = await h.sender.sent
        XCTAssertEqual(sent.first?.payload, sent.dropFirst().first?.payload)
        await h.engine.stop()
    }
}
