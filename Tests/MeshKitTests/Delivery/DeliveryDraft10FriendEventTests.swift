import XCTest
@testable import MeshKit

/// Part E3: events to all friends (spec 11 Draft 10): written twice with identical bytes, the second copy
/// `30 s x J` after the first, then `sent` (a finished state that is never expired, superseded or counted).
/// Properties P25, P26, P46.
final class DeliveryDraft10FriendEventTests: XCTestCase {
    private typealias H = Draft10Harness

    private func readyHarness(
        random: Double = 0.5, store: DeliveryStoreBox = DeliveryStoreBox(InMemoryDeliveryStore()),
        clock: ManualClock = ManualClock()
    ) async -> Draft10Harness {
        let h = Draft10Harness(clock: clock, store: store)
        h.random.value = random
        await h.startEngine()
        return h
    }

    private func sendFriends(_ h: Draft10Harness, ref: String = "set-1") async throws -> OutboundMessage {
        try await h.engine.send(event: .going, ref: ref, audience: .friends)
    }

    private func friendWrites(_ h: Draft10Harness) async -> [(payload: Data, opened: OpenedEnvelope)] {
        await h.written(openedWith: H.ownKey)
    }

    /// P25: written exactly twice with identical bytes, the second `30 s x J` later (J = 0.75 and 1.25), `sent`
    /// once the second copy is handed to the node, and never `failed(noReceipt)`.
    func testP25FriendsEventIsWrittenTwiceAtThirtySecondsTimesJThenSent() async throws {
        for (random, secondAfterMs) in [(0.0, Int64(22_500)), (1.0, Int64(37_500)), (0.5, Int64(30_000))] {
            let h = await readyHarness(random: random)
            let collector = await h.collect()
            let m = try await sendFriends(h)
            XCTAssertEqual(m.audience, .friends)
            await h.quiet()
            var writes = await friendWrites(h)
            XCTAssertEqual(writes.count, 1)
            await h.handed(100)
            var record = await h.record(m.msgId)
            XCTAssertEqual(record?.state, .handedToNode)

            await h.advance(secondAfterMs - 1)
            let before = await h.writeCount()
            XCTAssertEqual(before, 1, "not before 30 s x J (J=\(random))")
            await h.advance(1)
            writes = await friendWrites(h)
            XCTAssertEqual(writes.count, 2)
            XCTAssertEqual(writes[0].payload, writes[1].payload, "identical bytes, as for every retry")
            XCTAssertEqual(writes[0].opened.body, .event(EventMessage(sentAtMs: m.sentAtMs, kind: .going, ref: "set-1")))
            record = await h.record(m.msgId)
            XCTAssertEqual(record?.attempts, 2)
            XCTAssertNotEqual(record?.state, .sent, "sent only once the second copy is handed over")

            await h.handed(101)
            record = await h.record(m.msgId)
            XCTAssertEqual(record?.state, .sent)
            XCTAssertNil(record?.failure)
            XCTAssertEqual(record?.audience, .friends)

            // Never a third copy, never a verdict.
            await h.advance(3 * 3_600_000)
            let total = await h.writeCount()
            XCTAssertEqual(total, 2)
            record = await h.record(m.msgId)
            XCTAssertEqual(record?.state, .sent)
            let states = await collector.items.compactMap { u -> DeliveryState? in
                if case .record(.outbound(let o)) = u, o.msgId == m.msgId { return o.state } else { return nil }
            }
            XCTAssertFalse(states.contains(.failed), "a friends event never fails noReceipt")
            XCTAssertEqual(states.last, .sent)
            await h.engine.stop()
        }
    }

    /// No `QueueStatus` within 5 s of the second write: `sent` (spec 11, flow control wait).
    func testP25NoQueueStatusWithinFiveSecondsOfTheSecondWriteIsSent() async throws {
        let h = await readyHarness()
        let m = try await sendFriends(h)
        await h.quiet()
        await h.advance(30_000)
        var writeCount = await h.writeCount()
        XCTAssertEqual(writeCount, 2)
        await h.advance(4_999)
        var record = await h.record(m.msgId)
        XCTAssertNotEqual(record?.state, .sent)
        await h.advance(1)
        record = await h.record(m.msgId)
        XCTAssertEqual(record?.state, .sent)
        XCTAssertNil(record?.failure)
        XCTAssertNil(record?.heardAtMs, "sent is not heard on mesh")
        await h.advance(3_600_000)
        writeCount = await h.writeCount()
        XCTAssertEqual(writeCount, 2)
        record = await h.record(m.msgId)
        XCTAssertEqual(record?.state, .sent)
        await h.engine.stop()
    }

    /// A refusal of the first copy refunds it and retries after `10 s x J`; a refusal of the second keeps
    /// the event unsent until a copy is taken.
    func testRefusedCopiesAreRefundedAndRetriedBeforeSent() async throws {
        let h = await readyHarness()
        let m = try await sendFriends(h)
        await h.quiet()
        await h.refused(100)
        var record = await h.record(m.msgId)
        XCTAssertEqual(record?.attempts, 0)
        await h.advance(10_000)
        var count = await h.writeCount()
        XCTAssertEqual(count, 2, "the refused first copy is written again after 10 s")
        await h.handed(101)
        await h.advance(30_000)
        count = await h.writeCount()
        XCTAssertEqual(count, 3)
        // The second copy is refused: not sent, one more attempt after 10 s.
        await h.refused(102)
        record = await h.record(m.msgId)
        XCTAssertNotEqual(record?.state, .sent)
        XCTAssertEqual(record?.attempts, 1)
        await h.advance(10_000)
        count = await h.writeCount()
        XCTAssertEqual(count, 4)
        await h.handed(103)
        record = await h.record(m.msgId)
        XCTAssertEqual(record?.state, .sent)
        await h.engine.stop()
    }

    /// A late refusal of a copy already counted refunds it and schedules one more attempt `10 s x J`
    /// later, even in `sent`, which stands.
    func testLateRefusalAfterSentWritesOneMoreCopyAndStaysSent() async throws {
        for (random, retryAfterMs) in [(0.0, Int64(7_500)), (1.0, Int64(12_500))] {
            let h = await readyHarness(random: random)
            let m = try await sendFriends(h)
            await h.quiet()
            await h.handed(100)
            let secondAfterMs: Int64 = random == 0 ? 22_500 : 37_500
            await h.advance(secondAfterMs - 1)
            await h.advance(1)
            await h.handed(101)
            var record = await h.record(m.msgId)
            XCTAssertEqual(record?.state, .sent)
            var count = await h.writeCount()
            XCTAssertEqual(count, 2)

            await h.refused(101)
            record = await h.record(m.msgId)
            XCTAssertEqual(record?.state, .sent, "the state stands")
            XCTAssertEqual(record?.attempts, 1)
            await h.advance(retryAfterMs - 1)
            count = await h.writeCount()
            XCTAssertEqual(count, 2)
            await h.advance(1)
            count = await h.writeCount()
            XCTAssertEqual(count, 3, "one more copy 10 s x J (J=\(random)) after the refusal")
            record = await h.record(m.msgId)
            XCTAssertEqual(record?.state, .sent)
            XCTAssertEqual(record?.attempts, 2)
            // And then no more.
            await h.advance(600_000)
            count = await h.writeCount()
            XCTAssertEqual(count, 3)
            await h.engine.stop()
        }
    }

    /// The last copy's link is lost before its `QueueStatus`: it may not have gone out, so the event is not
    /// `sent`; the copy is written again once the link allows.
    func testLinkLostBeforeTheLastQueueStatusIsNotSent() async throws {
        let h = await readyHarness()
        let m = try await sendFriends(h)
        await h.quiet()
        await h.handed(100)
        await h.advance(30_000)
        await h.sender.emit(.linkLost, packetId: 101)
        await h.quiet()
        await h.advance(5_000)
        var record = await h.record(m.msgId)
        XCTAssertNotEqual(record?.state, .sent, "no QueueStatus ever came for a lost link")
        let count = await h.writeCount()
        XCTAssertEqual(count, 3, "the copy is written again")
        await h.handed(102)
        record = await h.record(m.msgId)
        XCTAssertEqual(record?.state, .sent)
        await h.engine.stop()
    }

    /// P26: a `sent` event is finished: a later status does not supersede it, it does not expire, and it
    /// is purged like a terminal record.
    func testP26SentIsNeverSupersededOrExpired() async throws {
        let h = await readyHarness()
        let first = try await sendFriends(h, ref: "set-1")
        await h.quiet()
        await h.handed(100)
        await h.advance(30_000)
        await h.handed(101)
        var record = await h.record(first.msgId)
        XCTAssertEqual(record?.state, .sent)

        // A newer status on the same ref supersedes nothing: the sent one is finished.
        let second = try await sendFriends(h, ref: "set-1")
        record = await h.record(first.msgId)
        XCTAssertEqual(record?.state, .sent)
        XCTAssertNil(record?.failure)
        XCTAssertNotEqual(second.msgId, first.msgId)

        // Past the 2 h event expiry it stays `sent`, not `failed(expired)`.
        await h.advance(2 * 3_600_000 + 1_000)
        record = await h.record(first.msgId)
        XCTAssertEqual(record?.state, .sent)
        XCTAssertNil(record?.failure)

        // Purged like a terminal record: 24 h after its last update.
        await h.advance(25 * 3_600_000)
        record = await h.record(first.msgId)
        XCTAssertNil(record)
        await h.engine.stop()
    }

    /// P46: `sent` is not in the 50-event count, and crew events and friends events count together.
    func testP46SentIsNotCountedAndCrewAndFriendsEventsCountTogether() async throws {
        let h = await readyHarness()
        let sentOne = try await sendFriends(h, ref: "done")
        await h.quiet()
        await h.handed(100)
        await h.advance(30_000)
        await h.handed(101)
        let sentRecord = await h.record(sentOne.msgId)
        XCTAssertEqual(sentRecord?.state, .sent)
        // Nothing more goes out: the 50 below stay unfinished.
        await h.sender.setState(.unavailable)
        await h.quiet()

        for n in 0..<25 { _ = try await sendFriends(h, ref: "f\(n)") }
        for n in 0..<25 { _ = try await h.engine.send(event: .going, ref: "c\(n)") }
        do {
            _ = try await sendFriends(h, ref: "one-too-many")
            XCTFail("the 51st unfinished event must be refused")
        } catch let error as DeliveryError {
            XCTAssertEqual(error, .queueFull)
        }
        do {
            _ = try await h.engine.send(event: .going, ref: "one-too-many-crew")
            XCTFail("the 51st unfinished event must be refused")
        } catch let error as DeliveryError {
            XCTAssertEqual(error, .queueFull)
        }
        await h.engine.stop()
    }

    /// Restart persistence: audience and `sent` survive, and a `sent` event is not written again.
    func testRestartKeepsAudienceAndSent() async throws {
        let store = DeliveryStoreBox(InMemoryDeliveryStore())
        let h = await readyHarness(store: store)
        let friends = try await sendFriends(h, ref: "a")
        await h.quiet()
        await h.handed(100)
        await h.advance(30_000)
        await h.handed(101)
        var record = await h.record(friends.msgId)
        XCTAssertEqual(record?.state, .sent)
        // A crew event queued while the link is down: it keeps its audience too.
        await h.sender.setState(.unavailable)
        await h.quiet()
        let crew = try await h.engine.send(event: .going, ref: "b", audience: .crew(keyId: H.crewKey.keyId))

        let newSender = DeliveryFakeSender(state: .ready(myNodeNum: H.me))
        let restarted = await h.restart(sender: newSender)
        await restarted.start()
        await h.quiet()
        record = await restarted.message(msgId: friends.msgId)
        XCTAssertEqual(record?.state, .sent)
        XCTAssertEqual(record?.audience, .friends)
        let crewRecord = await restarted.message(msgId: crew.msgId)
        XCTAssertEqual(crewRecord?.audience, .crew(keyId: H.crewKey.keyId))
        await h.advance(10_000)
        let rewritten = await newSender.sent
        XCTAssertEqual(rewritten.count, 1, "only the unfinished crew event is written after the restart")
        let opened = try? CrewCipher(crewKey: H.crewKey).open(rewritten[0].payload, fromNode: H.me)
        XCTAssertNotNil(opened, "sealed with the crew key of its audience")
        await restarted.stop()
    }

    /// A restart between the last copy's write and its `QueueStatus` writes that copy again instead of
    /// claiming a `sent` nobody saw.
    func testRestartBeforeTheLastQueueStatusWritesTheCopyAgain() async throws {
        let store = DeliveryStoreBox(InMemoryDeliveryStore())
        let h = await readyHarness(store: store)
        let m = try await sendFriends(h)
        await h.quiet()
        await h.advance(30_000)
        let first = await h.writeCount()
        XCTAssertEqual(first, 2)

        let newSender = DeliveryFakeSender(state: .ready(myNodeNum: H.me))
        let restarted = await h.restart(sender: newSender)
        await restarted.start()
        await h.quiet()
        let again = await newSender.sent.count
        XCTAssertEqual(again, 1)
        let record = await restarted.message(msgId: m.msgId)
        XCTAssertNotEqual(record?.state, .sent)
        await restarted.stop()
    }
}
