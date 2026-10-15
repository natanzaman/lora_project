import XCTest
@testable import MeshKit

final class DeliveryRetryTests: XCTestCase {
    private let id1 = DeliveryNonces.msgId(1)
    private let id2 = DeliveryNonces.msgId(2)
    private var me: UInt32 { DeliveryHarness.me }

    private func readyHarness(
        config: DeliveryConfig = DeliveryHarness.quietConfig, random: Double = 0.5
    ) async -> DeliveryHarness {
        let h = DeliveryHarness(state: .ready(myNodeNum: DeliveryHarness.me), config: config)
        h.random.value = random
        await h.startEngine()
        return h
    }

    // MARK: Config math

    func testRetryDelayFormula() {
        let c = DeliveryConfig()
        XCTAssertEqual(c.baseRetryDelayMs, 20_000)
        XCTAssertEqual(c.maxRetryDelayMs, 300_000)
        XCTAssertEqual(c.maxAttempts, 5)
        // No jitter at random = 0.5.
        let plain = (1...6).map { c.retryDelayMs(afterAttempts: $0, random: 0.5) }
        XCTAssertEqual(plain, [20_000, 40_000, 80_000, 160_000, 300_000, 300_000])
        // Jitter extremes: +-25 %.
        XCTAssertEqual(c.retryDelayMs(afterAttempts: 1, random: 0), 15_000)
        XCTAssertEqual(c.retryDelayMs(afterAttempts: 1, random: 1), 25_000)
        XCTAssertEqual(c.retryDelayMs(afterAttempts: 5, random: 0), 225_000)
        XCTAssertEqual(c.retryDelayMs(afterAttempts: 5, random: 1), 375_000)
        XCTAssertEqual(c.rejectedDelayMs(random: 0.5), 10_000)
        XCTAssertEqual(c.rejectedDelayMs(random: 0), 7_500)
        XCTAssertEqual(c.rejectedDelayMs(random: 1), 12_500)
    }

    // MARK: Backoff

    func testBackoffScheduleIsExactWithoutJitter() async throws {
        let h = await readyHarness()
        let m = try await h.engine.send(text: "retry me")
        var t = h.clock.nowMs()
        for attempt in 1...5 {
            let ok = await h.waitSent(attempt)
            XCTAssertTrue(ok, "attempt \(attempt)")
            let rec = await h.record(m.msgId)
            XCTAssertEqual(rec?.attempts, attempt)
            let delay = h.config.retryDelayMs(afterAttempts: attempt, random: 0.5)
            XCTAssertEqual(rec?.nextAttemptAtMs, t + delay)
            await h.parked()
            if attempt < 5 {
                await h.advance(delay - 1)
                await h.settle()
                let early = await h.sender.sent.count
                XCTAssertEqual(early, attempt, "too early after attempt \(attempt)")
                await h.advance(1)
            }
            t += delay
        }
        // 5th attempt made: the final wait is 300 s, then noReceipt, never a 6th packet.
        await h.advance(299_999)
        await h.settle()
        let stillWaiting = await h.record(m.msgId)
        XCTAssertEqual(stillWaiting?.state, .queued)
        await h.advance(1)
        let failed = await h.waitRecord(m.msgId) { $0.state == .failed && $0.failure == .noReceipt }
        XCTAssertTrue(failed)
        await h.advance(3_600_000)
        await h.settle()
        let total = await h.sender.sent.count
        XCTAssertEqual(total, 5)
        let rec = await h.record(m.msgId)
        XCTAssertNil(rec?.nextAttemptAtMs)
        await h.engine.stop()
    }

    func testJitterExtremesMoveTheRetry() async throws {
        for (random, expected) in [(0.0, Int64(15_000)), (1.0, Int64(25_000))] {
            let h = await readyHarness(random: random)
            _ = try await h.engine.send(text: "jitter")
            let first = await h.waitSent(1)
            XCTAssertTrue(first)
            await h.parked()
            await h.advance(expected - 1)
            await h.settle()
            let early = await h.sender.sent.count
            XCTAssertEqual(early, 1, "random \(random)")
            await h.advance(1)
            let second = await h.waitSent(2)
            XCTAssertTrue(second, "random \(random)")
            await h.engine.stop()
        }
    }

    func testRetryResendsIdenticalBytes() async throws {
        let h = await readyHarness()
        _ = try await h.engine.send(text: "same bytes")
        _ = try await h.engine.send(text: "other")
        let first = await h.waitSent(2)
        XCTAssertTrue(first)
        await h.parked()
        await h.advance(20_000)
        let second = await h.waitSent(4)
        XCTAssertTrue(second)
        let sent = await h.sender.sent
        XCTAssertEqual(sent[0].payload, sent[2].payload)
        XCTAssertEqual(sent[1].payload, sent[3].payload)
        XCTAssertNotEqual(sent[0].payload, sent[1].payload)
        // The retry keeps the original timestamp.
        let texts = await h.sentTexts()
        XCTAssertEqual(texts[0].body.sentAtMs, texts[2].body.sentAtMs)
        await h.engine.stop()
    }

    func testReceiptStopsRetries() async throws {
        let h = await readyHarness()
        let m = try await h.engine.send(text: "ack me")
        let first = await h.waitSent(1)
        XCTAssertTrue(first)
        await h.parked()
        await h.engine.handleInbound(try h.receiptsPacket(from: DeliveryHarness.peerB, [Receipt(fromNode: h.me, msgId: m.msgId)]))
        await h.settle()
        await h.advance(3_600_000)
        await h.settle()
        let count = await h.sender.sent.count
        XCTAssertEqual(count, 1)
        await h.engine.stop()
    }

    // MARK: Node results

    func testRejectedByNodeRefundsAttemptAndRetriesAfterShortDelay() async throws {
        let h = await readyHarness()
        let m = try await h.engine.send(text: "busy node")
        let first = await h.waitSent(1)
        XCTAssertTrue(first)
        let packetId = await h.sender.ids[0]
        let now = h.clock.nowMs()
        await h.sender.emit(.rejectedByNode(code: 3), packetId: packetId)
        let refunded = await h.waitRecord(m.msgId) { $0.attempts == 0 && $0.rejectCount == 1 }
        XCTAssertTrue(refunded)
        let rec = await h.record(m.msgId)
        XCTAssertEqual(rec?.nextAttemptAtMs, now + 10_000)
        XCTAssertEqual(rec?.state, .queued)
        await h.parked()
        await h.advance(9_999)
        await h.settle()
        let early = await h.sender.sent.count
        XCTAssertEqual(early, 1)
        await h.advance(1)
        let second = await h.waitSent(2)
        XCTAssertTrue(second)
        let after = await h.waitRecord(m.msgId) { $0.attempts == 1 }
        XCTAssertTrue(after)
        await h.engine.stop()
    }

    func testRejectedTooOftenFailsRejectedByNode() async throws {
        var cfg = DeliveryHarness.quietConfig
        cfg.maxRejects = 3
        let h = await readyHarness(config: cfg)
        let m = try await h.engine.send(text: "never accepted")
        for round in 1...3 {
            let ok = await h.waitSent(round)
            XCTAssertTrue(ok, "round \(round)")
            let packetId = await h.sender.ids[round - 1]
            await h.sender.emit(.rejectedByNode(code: 3), packetId: packetId)
            let seen = await h.waitRecord(m.msgId) { $0.rejectCount == round }
            XCTAssertTrue(seen)
            if round < 3 {
                await h.parked()
                await h.advance(10_000)
            }
        }
        let failed = await h.waitRecord(m.msgId) { $0.state == .failed && $0.failure == .rejectedByNode }
        XCTAssertTrue(failed)
        await h.advance(3_600_000)
        await h.settle()
        let total = await h.sender.sent.count
        XCTAssertEqual(total, 3)
        await h.engine.stop()
    }

    func testRoutingFailureKeepsTheNormalTimer() async throws {
        let h = await readyHarness()
        let m = try await h.engine.send(text: "nobody relayed")
        let first = await h.waitSent(1)
        XCTAssertTrue(first)
        let before = await h.waitRecord(m.msgId) { $0.attempts == 1 }
        XCTAssertTrue(before)
        let snapshot = await h.record(m.msgId)
        let packetId = await h.sender.ids[0]
        await h.sender.emit(.failed(code: 5, name: "MAX_RETRANSMIT"), packetId: packetId)
        await h.settle()
        let after = await h.record(m.msgId)
        XCTAssertEqual(after, snapshot)
        await h.parked()
        await h.advance(20_000)
        let second = await h.waitSent(2)
        XCTAssertTrue(second)
        await h.engine.stop()
    }

    // MARK: Too large (spec 11)

    /// Past every retry timer, the final receipt wait and the 12 h expiry.
    private let wellPastEverything: Int64 = 13 * 3_600_000

    func testTooLargeOutcomeFailsAtOnceAndNeverRetries() async throws {
        let h = await readyHarness()
        let m = try await h.engine.send(text: "too big for this node")
        let first = await h.waitSent(1)
        XCTAssertTrue(first)
        let packetId = await h.sender.ids[0]
        await h.sender.emit(.handedToNode, packetId: packetId)
        await h.sender.emit(.tooLarge, packetId: packetId)
        let failed = await h.waitRecord(m.msgId) { $0.state == .failed && $0.failure == .tooLarge }
        XCTAssertTrue(failed)
        let rec = await h.record(m.msgId)
        XCTAssertNil(rec?.nextAttemptAtMs)
        XCTAssertEqual(rec?.attempts, 1)
        let stored = await h.store.snapshot()?.outbound.first
        XCTAssertEqual(stored?.failure, .tooLarge)
        await h.advance(wellPastEverything)
        await h.settle()
        let total = await h.sender.sent.count
        XCTAssertEqual(total, 1)
        let after = await h.record(m.msgId)
        XCTAssertEqual(after?.state, .failed)
        XCTAssertEqual(after?.failure, .tooLarge)
        await h.engine.stop()
    }

    /// The Session's mapping of `QueueStatus.res` 7: `.tooLarge` with no `handedToNode`
    /// before it. One write, no retry, and not a node refusal (spec 6.3 and 11).
    func testTooLargeInsteadOfHandedToNodeFailsOnceAndIsNoRefusal() async throws {
        let h = await readyHarness()
        let m = try await h.engine.send(text: "refused as too large")
        let first = await h.waitSent(1)
        XCTAssertTrue(first)
        let packetId = await h.sender.ids[0]
        await h.sender.emit(.tooLarge, packetId: packetId)
        let failed = await h.waitRecord(m.msgId) { $0.state == .failed && $0.failure == .tooLarge }
        XCTAssertTrue(failed)
        await h.advance(wellPastEverything)
        await h.settle()
        let total = await h.sender.sent.count
        XCTAssertEqual(total, 1)
        let rec = await h.record(m.msgId)
        XCTAssertEqual(rec?.attempts, 1)
        XCTAssertEqual(rec?.rejectCount, 0)
        XCTAssertEqual(rec?.failure, .tooLarge)
        await h.engine.stop()
    }

    func testTooLargeForAnOlderAttemptFailsTheText() async throws {
        let h = await readyHarness()
        let m = try await h.engine.send(text: "two attempts")
        let first = await h.waitSent(1)
        XCTAssertTrue(first)
        await h.parked()
        await h.advance(20_000)
        let second = await h.waitSent(2)
        XCTAssertTrue(second)
        let oldId = await h.sender.ids[0]
        await h.sender.emit(.tooLarge, packetId: oldId)
        let failed = await h.waitRecord(m.msgId) { $0.state == .failed && $0.failure == .tooLarge }
        XCTAssertTrue(failed)
        await h.advance(wellPastEverything)
        await h.settle()
        let total = await h.sender.sent.count
        XCTAssertEqual(total, 2)
        await h.engine.stop()
    }

    func testTooLargeThatBeatsSendReturnFailsTheText() async throws {
        let h = await readyHarness()
        await h.sender.setEarlyOutcomes([.handedToNode, .tooLarge])
        let m = try await h.engine.send(text: "fast refusal")
        let failed = await h.waitRecord(m.msgId) { $0.state == .failed && $0.failure == .tooLarge }
        XCTAssertTrue(failed)
        await h.advance(wellPastEverything)
        await h.settle()
        let total = await h.sender.sent.count
        XCTAssertEqual(total, 1)
        await h.engine.stop()
    }

    func testSenderRefusingAsTooLargeFailsAtOnceWithoutCountingAnAttempt() async throws {
        let h = await readyHarness()
        await h.sender.setFailure(.payloadTooLarge)
        let m = try await h.engine.send(text: "refused by the session")
        let failed = await h.waitRecord(m.msgId) { $0.state == .failed && $0.failure == .tooLarge }
        XCTAssertTrue(failed)
        let rec = await h.record(m.msgId)
        XCTAssertEqual(rec?.attempts, 0)
        XCTAssertNil(rec?.nextAttemptAtMs)
        await h.advance(wellPastEverything)
        await h.settle()
        let tries = await h.sender.failedSends
        XCTAssertEqual(tries, 1, "one send call, never retried")
        // No send-error pause either: the next text goes out with the clock standing still.
        await h.sender.setFailure(nil)
        _ = try await h.engine.send(text: "small enough")
        let next = await h.waitSent(1)
        XCTAssertTrue(next)
        let texts = await h.sentTexts()
        XCTAssertEqual(texts.map(\.body.text), ["small enough"])
        await h.engine.stop()
    }

    func testTooLargeFailureIsUpgradedByLateReceipt() async throws {
        let h = await readyHarness()
        let m = try await h.engine.send(text: "arrived after all")
        let first = await h.waitSent(1)
        XCTAssertTrue(first)
        let packetId = await h.sender.ids[0]
        await h.sender.emit(.tooLarge, packetId: packetId)
        let failed = await h.waitRecord(m.msgId) { $0.failure == .tooLarge }
        XCTAssertTrue(failed)
        await h.engine.handleInbound(try h.receiptsPacket(from: DeliveryHarness.peerB, [Receipt(fromNode: h.me, msgId: m.msgId)]))
        let rec = await h.record(m.msgId)
        XCTAssertEqual(rec?.state, .delivered)
        XCTAssertNil(rec?.failure)
        await h.engine.stop()
    }

    func testRoutingTooLargeFromAnotherNodeKeepsTheNormalTimer() async throws {
        let h = await readyHarness()
        let m = try await h.engine.send(text: "a relay complained")
        let first = await h.waitSent(1)
        XCTAssertTrue(first)
        let before = await h.waitRecord(m.msgId) { $0.attempts == 1 }
        XCTAssertTrue(before)
        let snapshot = await h.record(m.msgId)
        let packetId = await h.sender.ids[0]
        // The Session maps a foreign TOO_LARGE to an ordinary failure.
        await h.sender.emit(.failed(code: 7, name: "TOO_LARGE"), packetId: packetId)
        await h.settle()
        let after = await h.record(m.msgId)
        XCTAssertEqual(after, snapshot)
        await h.parked()
        await h.advance(20_000)
        let second = await h.waitSent(2)
        XCTAssertTrue(second)
        await h.engine.stop()
    }

    func testLinkLostBeforeHandOffRefundsAndRetriesWhenReady() async throws {
        let h = await readyHarness()
        let m = try await h.engine.send(text: "link dropped")
        let first = await h.waitSent(1)
        XCTAssertTrue(first)
        let packetId = await h.sender.ids[0]
        await h.sender.emit(.linkLost, packetId: packetId)
        let refunded = await h.waitRecord(m.msgId) { $0.attempts == 0 }
        XCTAssertTrue(refunded)
        await h.sender.setState(.unavailable)
        await h.settle()
        await h.sender.setState(.ready(myNodeNum: h.me))
        // Due at once on ready (no waiting out the 20 s backoff).
        let second = await h.waitSent(2)
        XCTAssertTrue(second)
        let sent = await h.sender.sent
        XCTAssertEqual(sent[0].payload, sent[1].payload)
        await h.engine.stop()
    }

    func testLinkLostAfterHandOffChangesNothing() async throws {
        let h = await readyHarness()
        let m = try await h.engine.send(text: "maybe on air")
        let first = await h.waitSent(1)
        XCTAssertTrue(first)
        let packetId = await h.sender.ids[0]
        await h.sender.emit(.handedToNode, packetId: packetId)
        let handed = await h.waitRecord(m.msgId) { $0.state == .handedToNode }
        XCTAssertTrue(handed)
        let before = await h.record(m.msgId)
        await h.sender.emit(.linkLost, packetId: packetId)
        await h.settle()
        let after = await h.record(m.msgId)
        XCTAssertEqual(before, after)
        XCTAssertEqual(after?.attempts, 1)
        await h.engine.stop()
    }

    func testSendFailureRefundsAttemptAndWaits() async throws {
        let h = await readyHarness()
        await h.sender.setFailure(.transportFailed("gatt"))
        let m = try await h.engine.send(text: "flaky link")
        let tried = await eventually { await h.sender.failedSends >= 1 }
        XCTAssertTrue(tried)
        let refunded = await h.waitRecord(m.msgId) { $0.attempts == 0 && $0.state == .queued }
        XCTAssertTrue(refunded)
        // It did not spin: a few tries at most while the clock stands still.
        await h.settle()
        let failures = await h.sender.failedSends
        XCTAssertLessThanOrEqual(failures, 2)
        await h.sender.setFailure(nil)
        await h.parked()
        await h.advance(5_000)
        let sent = await h.waitSent(1)
        XCTAssertTrue(sent)
        let rec = await h.waitRecord(m.msgId) { $0.attempts == 1 }
        XCTAssertTrue(rec)
        await h.engine.stop()
    }

    func testNotReadyThrowFromRacingStateRefundsAndRetriesOnReady() async throws {
        let h = await readyHarness()
        // The sender goes down but its state event has not reached the engine yet.
        await h.sender.setFailure(.notReady)
        let m = try await h.engine.send(text: "racing")
        let tried = await eventually { await h.sender.failedSends >= 1 }
        XCTAssertTrue(tried)
        await h.sender.setFailure(nil)
        await h.sender.setState(.unavailable)
        await h.settle()
        await h.sender.setState(.ready(myNodeNum: h.me))
        let sent = await h.waitSent(1)
        XCTAssertTrue(sent)
        let rec = await h.waitRecord(m.msgId) { $0.attempts == 1 }
        XCTAssertTrue(rec)
        await h.engine.stop()
    }

    func testStateNeverRegresses() async throws {
        let h = await readyHarness()
        let m = try await h.engine.send(text: "monotonic")
        let first = await h.waitSent(1)
        XCTAssertTrue(first)
        let packetId = await h.sender.ids[0]
        await h.sender.emit(.heardOnMesh, packetId: packetId)
        let heard = await h.waitRecord(m.msgId) { $0.state == .heardOnMesh }
        XCTAssertTrue(heard)
        await h.sender.emit(.handedToNode, packetId: packetId)
        await h.settle()
        let stillHeard = await h.record(m.msgId)
        XCTAssertEqual(stillHeard?.state, .heardOnMesh)

        await h.engine.handleInbound(try h.receiptsPacket(from: DeliveryHarness.peerB, [Receipt(fromNode: h.me, msgId: m.msgId)]))
        await h.sender.emit(.heardOnMesh, packetId: packetId)
        await h.settle()
        let delivered = await h.record(m.msgId)
        XCTAssertEqual(delivered?.state, .delivered)
        await h.engine.stop()
    }

    func testResultsForUnknownPacketIdsAreIgnored() async throws {
        let h = await readyHarness()
        let m = try await h.engine.send(text: "mine")
        let first = await h.waitSent(1)
        XCTAssertTrue(first)
        let before = await h.record(m.msgId)
        await h.sender.emit(.heardOnMesh, packetId: 9_999)
        await h.sender.emit(.rejectedByNode(code: 1), packetId: 9_998)
        await h.settle()
        let after = await h.record(m.msgId)
        XCTAssertEqual(before, after)
        await h.engine.stop()
    }

    /// Spec 11: a late refusal of an older attempt refunds it and counts, but the
    /// newer attempt's timer stands.
    func testLateRefusalOfAnOlderAttemptRefundsItButKeepsTheNewerTimer() async throws {
        let h = await readyHarness()
        let m = try await h.engine.send(text: "two attempts")
        let first = await h.waitSent(1)
        XCTAssertTrue(first)
        let t0 = h.clock.nowMs()
        await h.parked()
        await h.advance(20_000)
        let second = await h.waitSent(2)
        XCTAssertTrue(second)
        let two = await h.waitRecord(m.msgId) { $0.attempts == 2 }
        XCTAssertTrue(two)
        let newerTimer = t0 + 20_000 + 40_000
        let before = await h.record(m.msgId)
        XCTAssertEqual(before?.nextAttemptAtMs, newerTimer)

        let oldId = await h.sender.ids[0]
        await h.sender.emit(.rejectedByNode(code: 3), packetId: oldId)
        let refunded = await h.waitRecord(m.msgId) { $0.rejectCount == 1 }
        XCTAssertTrue(refunded)
        let rec = await h.record(m.msgId)
        XCTAssertEqual(rec?.attempts, 1)
        XCTAssertEqual(rec?.state, .queued)
        XCTAssertEqual(rec?.nextAttemptAtMs, newerTimer, "a late refusal must not reschedule")
        // The same refusal reported again is not counted twice.
        await h.sender.emit(.rejectedByNode(code: 3), packetId: oldId)
        await h.settle()
        let once = await h.record(m.msgId)
        XCTAssertEqual(once?.rejectCount, 1)
        XCTAssertEqual(once?.attempts, 1)

        // No 10 s refusal retry: the next packet waits for the newer attempt's timer.
        await h.parked()
        await h.advance(39_999)
        await h.settle()
        let early = await h.sender.sent.count
        XCTAssertEqual(early, 2)
        await h.advance(1)
        let third = await h.waitSent(3)
        XCTAssertTrue(third)
        let after = await h.waitRecord(m.msgId) { $0.attempts == 2 }
        XCTAssertTrue(after)
        await h.engine.stop()
    }

    func testRefusalsNeverDriveAttemptsBelowZero() async throws {
        let h = await readyHarness()
        let m = try await h.engine.send(text: "refunded twice")
        let first = await h.waitSent(1)
        XCTAssertTrue(first)
        let packetId = await h.sender.ids[0]
        // The link-lost refund already took the attempt back; the refusal finds zero.
        await h.sender.emit(.linkLost, packetId: packetId)
        let zero = await h.waitRecord(m.msgId) { $0.attempts == 0 }
        XCTAssertTrue(zero)
        await h.sender.emit(.rejectedByNode(code: 3), packetId: packetId)
        let counted = await h.waitRecord(m.msgId) { $0.rejectCount == 1 }
        XCTAssertTrue(counted)
        let rec = await h.record(m.msgId)
        XCTAssertEqual(rec?.attempts, 0)
        await h.engine.stop()
    }

    /// Refusals reported from inside `send` (before its id is mapped) are deduplicated too.
    func testRepeatedEarlyRefusalOfOnePacketCountsOnce() async throws {
        let h = await readyHarness()
        await h.sender.setEarlyOutcomes([.rejectedByNode(code: 3), .rejectedByNode(code: 3)])
        let m = try await h.engine.send(text: "refused twice at once")
        let first = await h.waitSent(1)
        XCTAssertTrue(first)
        await h.sender.setEarlyOutcomes([])
        let counted = await h.waitRecord(m.msgId) { $0.rejectCount >= 1 }
        XCTAssertTrue(counted)
        await h.settle()
        let rec = await h.record(m.msgId)
        XCTAssertEqual(rec?.rejectCount, 1)
        XCTAssertEqual(rec?.attempts, 0)
        await h.engine.stop()
    }

    /// Refusals count over the text's whole life, late ones included: the 10th fails it.
    func testTenthRefusalFailsTheTextEvenWhenItIsALateOne() async throws {
        let h = await readyHarness()
        XCTAssertEqual(h.config.maxRejects, 10)
        let m = try await h.engine.send(text: "busy node")
        // Eight refusals of the latest attempt, each retried after 10 s.
        for round in 1...8 {
            let ok = await h.waitSent(round)
            guard ok else { return XCTFail("round \(round) never sent") }
            let packetId = await h.sender.ids[round - 1]
            await h.sender.emit(.rejectedByNode(code: 3), packetId: packetId)
            let seen = await h.waitRecord(m.msgId) { $0.rejectCount == round }
            XCTAssertTrue(seen, "round \(round)")
            await h.parked()
            await h.advance(10_000)
        }
        // Attempt 9 goes unanswered; its 20 s retry is attempt 10.
        let ninth = await h.waitSent(9)
        XCTAssertTrue(ninth)
        await h.parked()
        await h.advance(20_000)
        let tenth = await h.waitSent(10)
        XCTAssertTrue(tenth)
        let ids = await h.sender.ids
        guard ids.count >= 10 else { return XCTFail("only \(ids.count) packets") }
        await h.sender.emit(.rejectedByNode(code: 3), packetId: ids[9])
        let nine = await h.waitRecord(m.msgId) { $0.rejectCount == 9 }
        XCTAssertTrue(nine)
        let notYet = await h.record(m.msgId)
        XCTAssertEqual(notYet?.state, .queued)
        // The late refusal of attempt 9 is the 10th.
        await h.sender.emit(.rejectedByNode(code: 3), packetId: ids[8])
        let failed = await h.waitRecord(m.msgId) { $0.state == .failed && $0.failure == .rejectedByNode }
        XCTAssertTrue(failed)
        let rec = await h.record(m.msgId)
        XCTAssertEqual(rec?.rejectCount, 10)
        await h.advance(3_600_000)
        await h.settle()
        let total = await h.sender.sent.count
        XCTAssertEqual(total, 10)
        await h.engine.stop()
    }

    func testHeardOnMeshOfAnOlderAttemptStillCounts() async throws {
        let h = await readyHarness()
        let m = try await h.engine.send(text: "two attempts")
        let first = await h.waitSent(1)
        XCTAssertTrue(first)
        await h.parked()
        await h.advance(20_000)
        let second = await h.waitSent(2)
        XCTAssertTrue(second)
        let oldId = await h.sender.ids[0]
        // The same envelope was relayed, whichever attempt carried it.
        await h.sender.emit(.heardOnMesh, packetId: oldId)
        let heard = await h.waitRecord(m.msgId) { $0.state == .heardOnMesh }
        XCTAssertTrue(heard)
        let rec = await h.record(m.msgId)
        XCTAssertEqual(rec?.attempts, 2)
        await h.engine.stop()
    }

    // MARK: Link state

    func testNoAttemptsOrCountingWhileUnavailableAndTimersKeepDeadlines() async throws {
        let h = await readyHarness()
        let m = try await h.engine.send(text: "link flaps")
        let first = await h.waitSent(1)
        XCTAssertTrue(first)
        let t0 = h.clock.nowMs()
        await h.sender.setState(.unavailable)
        await h.settle()
        await h.parked()  // the record's expiry keeps a sleeper even with the link down
        // The 20 s timer passes while the link is down: no attempt, no count.
        await h.advance(60_000)
        await h.settle()
        let down = await h.record(m.msgId)
        XCTAssertEqual(down?.attempts, 1)
        XCTAssertEqual(down?.nextAttemptAtMs, t0 + 20_000)
        let sentDown = await h.sender.sent.count
        XCTAssertEqual(sentDown, 1)
        // Ready again: the overdue record goes out immediately.
        await h.sender.setState(.ready(myNodeNum: h.me))
        let second = await h.waitSent(2)
        XCTAssertTrue(second)
        await h.engine.stop()
    }

    func testNodeChangeFailsRecordInsteadOfReusingNonce() async throws {
        let h = await readyHarness()
        let m = try await h.engine.send(text: "sealed for node A")
        let first = await h.waitSent(1)
        XCTAssertTrue(first)
        await h.sender.setState(.unavailable)
        await h.settle()
        await h.sender.setState(.ready(myNodeNum: 0x1234_5678))
        // The retry is what discovers it: due after the 20 s backoff.
        await h.parked()
        await h.advance(20_000)
        let failed = await h.waitRecord(m.msgId) { $0.state == .failed && $0.failure == .nodeChanged }
        XCTAssertTrue(failed)
        let rec = await h.record(m.msgId)
        XCTAssertEqual(rec?.sealedFromNode, DeliveryHarness.me)
        await h.settle()
        let count = await h.sender.sent.count
        XCTAssertEqual(count, 1)
        await h.engine.stop()
    }

    func testNewMessageUnderNewNodeIsSealedForThatNode() async throws {
        let h = DeliveryHarness(state: .ready(myNodeNum: 0x1234_5678))
        await h.startEngine()
        let m = try await h.engine.send(text: "new node")
        let ok = await h.waitSent(1)
        XCTAssertTrue(ok)
        let packet = await h.sender.sent[0]
        XCTAssertEqual(try h.open(packet, from: 0x1234_5678).msgId, m.msgId)
        XCTAssertThrowsError(try h.open(packet, from: DeliveryHarness.me))
        await h.engine.stop()
    }

    // MARK: Expiry and purge

    /// Spec 11 "Expiry": 12 h since it was queued, inclusive.
    func testQueuedRecordExpiresAfterMaxAge() async throws {
        let h = DeliveryHarness()
        await h.startEngine()
        let m = try await h.engine.send(text: "stuck offline")
        let maxAge = h.config.maxOutboundAgeMs
        XCTAssertEqual(maxAge, 12 * 3_600_000)
        await h.parked()
        await h.advance(maxAge - 1)
        await h.settle()
        let notYet = await h.record(m.msgId)
        XCTAssertEqual(notYet?.state, .queued)
        await h.advance(1)
        let expired = await h.waitRecord(m.msgId) { $0.state == .failed && $0.failure == .expired }
        XCTAssertTrue(expired)
        await h.engine.stop()
    }

    /// Since Draft 6 (N21) a text handed to the node expires too, here with the link down.
    func testHandedRecordsExpireAfterMaxAge() async throws {
        let h = await readyHarness()
        let m = try await h.engine.send(text: "on the node")
        let first = await h.waitSent(1)
        XCTAssertTrue(first)
        let packetId = await h.sender.ids[0]
        await h.sender.emit(.handedToNode, packetId: packetId)
        let handed = await h.waitRecord(m.msgId) { $0.state == .handedToNode }
        XCTAssertTrue(handed)
        await h.sender.setState(.unavailable)
        await h.settle()
        await h.parked()  // the record's expiry deadline is what the advance must fire
        await h.advance(13 * 3_600_000)
        let expired = await h.waitRecord(m.msgId) { $0.state == .failed && $0.failure == .expired }
        XCTAssertTrue(expired)
        await h.engine.stop()
    }

    func testTerminalRecordsArePurgedAfterRetention() async throws {
        let h = await readyHarness()
        let m = try await h.engine.send(text: "short lived")
        let first = await h.waitSent(1)
        XCTAssertTrue(first)
        await h.engine.handleInbound(try h.receiptsPacket(from: DeliveryHarness.peerB, [Receipt(fromNode: h.me, msgId: m.msgId)]))
        let delivered = await h.record(m.msgId)
        XCTAssertEqual(delivered?.state, .delivered)
        let retention = h.config.terminalRetentionMs
        XCTAssertEqual(retention, 24 * 3_600_000)
        await h.parked()
        await h.advance(retention - 1)
        await h.settle()
        let kept = await h.record(m.msgId)
        XCTAssertNotNil(kept)
        await h.advance(1)
        let gone = await eventually { await h.record(m.msgId) == nil }
        XCTAssertTrue(gone)
        let persisted = await eventually { await h.store.snapshot()?.outbound.isEmpty == true }
        XCTAssertTrue(persisted)
        await h.engine.stop()
    }

    func testTerminalRecordCountIsCapped() async throws {
        var cfg = DeliveryHarness.quietConfig
        cfg.maxTerminalRecords = 2
        cfg.maxAttempts = 1
        let h = await readyHarness(config: cfg)
        for i in 1...4 { _ = try await h.engine.send(text: "m\(i)") }
        let sent = await h.waitSent(4)
        XCTAssertTrue(sent)
        await h.parked()
        await h.advance(20_000)
        // All four fail noReceipt; only the newest two terminal records are kept.
        let capped = await eventually { await h.engine.outbound().count == 2 }
        XCTAssertTrue(capped)
        await h.engine.stop()
    }

    func testFailedRecordIsUpgradedByLateReceipt() async throws {
        var cfg = DeliveryHarness.quietConfig
        cfg.maxAttempts = 1
        let h = await readyHarness(config: cfg)
        let m = try await h.engine.send(text: "late ack")
        let first = await h.waitSent(1)
        XCTAssertTrue(first)
        await h.parked()
        await h.advance(20_000)
        let failed = await h.waitRecord(m.msgId) { $0.state == .failed && $0.failure == .noReceipt }
        XCTAssertTrue(failed)
        await h.engine.handleInbound(try h.receiptsPacket(from: DeliveryHarness.peerB, [Receipt(fromNode: h.me, msgId: m.msgId)]))
        let rec = await h.record(m.msgId)
        XCTAssertEqual(rec?.state, .delivered)
        XCTAssertNil(rec?.failure)
        XCTAssertEqual(rec?.deliveredTo, [DeliveryHarness.peerB])
        await h.engine.stop()
    }

    // MARK: Receipts for us

    func testReceiptsForUnknownMsgIdOrOtherNodesAreIgnored() async throws {
        let h = await readyHarness()
        let collector = await h.collect()
        let m = try await h.engine.send(text: "mine")
        let first = await h.waitSent(1)
        XCTAssertTrue(first)
        await h.settle()
        let before = await collector.outboundCount
        await h.engine.handleInbound(try h.receiptsPacket(from: DeliveryHarness.peerB, [
            Receipt(fromNode: h.me, msgId: 0xDEAD_BEEF),            // unknown msgId
            Receipt(fromNode: DeliveryHarness.peerC, msgId: m.msgId), // someone else's message
        ]))
        await h.settle()
        let after = await collector.outboundCount
        XCTAssertEqual(before, after)
        let rec = await h.record(m.msgId)
        XCTAssertNotEqual(rec?.state, .delivered)
        XCTAssertEqual(rec?.deliveredTo, [])
        await h.engine.stop()
    }

    func testSeveralRecipientsAccumulateDistinctly() async throws {
        let h = await readyHarness()
        let collector = await h.collect()
        let m = try await h.engine.send(text: "to the crew")
        let first = await h.waitSent(1)
        XCTAssertTrue(first)
        let receipt = Receipt(fromNode: h.me, msgId: m.msgId)
        await h.engine.handleInbound(try h.receiptsPacket(from: DeliveryHarness.peerB, [receipt]))
        await h.engine.handleInbound(try h.receiptsPacket(from: DeliveryHarness.peerC, [receipt]))
        await h.settle()
        let updatesBefore = await collector.outboundCount
        // The same recipient again changes nothing and emits nothing.
        await h.engine.handleInbound(try h.receiptsPacket(from: DeliveryHarness.peerB, [receipt]))
        await h.settle()
        let updatesAfter = await collector.outboundCount
        XCTAssertEqual(updatesBefore, updatesAfter)
        let rec = await h.record(m.msgId)
        XCTAssertEqual(rec?.deliveredTo, [DeliveryHarness.peerB, DeliveryHarness.peerC])
        XCTAssertEqual(rec?.state, .delivered)
        await h.engine.stop()
    }
}
