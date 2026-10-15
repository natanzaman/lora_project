import XCTest
@testable import MeshKit

/// Brief 4c-C, S1 (spec 11 Re-receipts, P4-7): one re-receipt per pair per 20 s, so every
/// scheduled retry of a sender from its 2nd attempt on draws a receipt.
final class DeliveryReReceiptLimitTests: XCTestCase {
    private let peerB = DeliveryHarness.peerB
    private func textId(_ n: Int) -> UInt64 { 0x3400_0000_0000_0000 + UInt64(n) }

    private func readyHarness() async -> DeliveryHarness {
        let h = DeliveryHarness(state: .ready(myNodeNum: DeliveryHarness.me))
        await h.startEngine()
        return h
    }

    private func pendingCount(_ h: DeliveryHarness) async -> Int {
        await h.store.snapshot()?.pendingReceipts.count ?? 0
    }

    /// Flushes the pending entry (3 s debounce) and waits for the `count`-th receipt envelope.
    private func flush(_ h: DeliveryHarness, expecting count: Int) async -> Bool {
        await h.parked()
        await h.advance(h.config.receiptDebounceMs)
        let sent = await eventually { await h.sentReceipts().count == count }
        let booked = await eventually { await h.store.snapshot()?.pendingReceipts.isEmpty == true }
        return sent && booked
    }

    func testDefaultIntervalIsTwentySeconds() {
        XCTAssertEqual(DeliveryConfig().reReceiptIntervalMs, 20_000)
    }

    /// The sender's copies arrive on the reference schedule (`J` fixed by `random`); every copy from
    /// the 2nd on must be answered by its own receipt envelope.
    private func assertEveryRetryIsReceipted(
        attempts: Int, random: Double, packet make: (DeliveryHarness) throws -> ReceivedPacket,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let h = await readyHarness()
        let schedule = DeliveryConfig()
        let packet = try make(h)
        await h.engine.handleInbound(packet)
        let first = await flush(h, expecting: 1)
        XCTAssertTrue(first, "first receipt", file: file, line: line)
        var sinceArrival = h.config.receiptDebounceMs
        for n in 1..<attempts {
            let gap = schedule.retryDelayMs(afterAttempts: n, random: random)
            XCTAssertGreaterThan(gap, sinceArrival, file: file, line: line)
            await h.advance(gap - sinceArrival)
            await h.engine.handleInbound(packet)
            await h.settle()
            let owed = await pendingCount(h)
            XCTAssertEqual(owed, 1, "attempt \(n + 1) at J from random \(random) was absorbed", file: file, line: line)
            let sent = await flush(h, expecting: n + 1)
            XCTAssertTrue(sent, "attempt \(n + 1)", file: file, line: line)
            sinceArrival = h.config.receiptDebounceMs
        }
        await h.engine.stop()
    }

    func testEveryTextRetryFromTheSecondToTheFifthIsReceiptedAtTheShortestSchedule() async throws {
        try await assertEveryRetryIsReceipted(attempts: 5, random: 0) {
            try $0.textPacket(from: self.peerB, text: "retry", id: self.textId(1))
        }
    }

    func testEveryTextRetryFromTheSecondToTheFifthIsReceiptedAtTheLongestSchedule() async throws {
        try await assertEveryRetryIsReceipted(attempts: 5, random: 1) {
            try $0.textPacket(from: self.peerB, text: "retry", id: self.textId(1))
        }
    }

    func testEveryEventRetryIsReceiptedAtBothEndsOfTheJitter() async throws {
        for random in [0.0, 1.0] {
            try await assertEveryRetryIsReceipted(attempts: 3, random: random) { h in
                let event = EventMessage(sentAtMs: h.clock.nowMs(), kind: .here, ref: "poi:stage")
                let payload = try DeliveryHarness.sealEvent(event, from: self.peerB, msgId: self.textId(2))
                return ReceivedPacket(from: self.peerB, payload: payload)
            }
        }
    }

    func testADuplicateAt19999MsIsAbsorbedAndAt20000MsIsReReceipted() async throws {
        let h = await readyHarness()
        let packet = try h.textPacket(from: peerB, text: "edge", id: textId(3))
        await h.engine.handleInbound(packet)
        let first = await flush(h, expecting: 1)
        XCTAssertTrue(first)
        await h.engine.handleInbound(packet)  // re-receipt queued now: the 20 s clock starts
        let clockStart = h.clock.nowMs()
        let second = await flush(h, expecting: 2)
        XCTAssertTrue(second)

        await h.advance(clockStart + 19_999 - h.clock.nowMs())
        await h.engine.handleInbound(packet)
        await h.settle()
        let absorbed = await pendingCount(h)
        XCTAssertEqual(absorbed, 0)

        await h.advance(1)
        await h.engine.handleInbound(packet)
        await h.settle()
        let owed = await pendingCount(h)
        XCTAssertEqual(owed, 1)
        let third = await flush(h, expecting: 3)
        XCTAssertTrue(third)
        await h.engine.stop()
    }

    /// Spec 11: a duplicate meeting a pending reads-only entry adds the receipt to it and does not
    /// start the 20 s clock, so the next copy after that envelope is re-receipted again.
    func testADuplicateMeetingAPendingReadOnlyEntryStartsNoClock() async throws {
        let h = await readyHarness()
        let packet = try h.textPacket(from: peerB, text: "read me", id: textId(4))
        await h.engine.handleInbound(packet)
        let first = await flush(h, expecting: 1)
        XCTAssertTrue(first)
        let now = h.clock.nowMs()
        _ = await h.engine.markRead(fromNode: peerB, msgId: textId(4), receivedAtMs: now, now: now)
        await h.engine.handleInbound(packet)
        await h.settle()
        let merged = await h.store.snapshot()?.pendingReceipts
        XCTAssertEqual(merged?.count, 1)
        XCTAssertEqual(merged?.first?.withReceipt, true)
        let second = await flush(h, expecting: 2)
        XCTAssertTrue(second)

        await h.engine.handleInbound(packet)  // 3 s later: no clock is running for the pair
        await h.settle()
        let owed = await pendingCount(h)
        XCTAssertEqual(owed, 1)
        let third = await flush(h, expecting: 3)
        XCTAssertTrue(third)
        let last = await h.sentReceipts()[2].batch
        XCTAssertEqual(last.receipts, [Receipt(fromNode: peerB, msgId: textId(4))])
        XCTAssertEqual(last.reads, [Receipt(fromNode: peerB, msgId: textId(4))])
        await h.engine.stop()
    }
}
