import XCTest
@testable import MeshKit

final class ConversationTimelineTests: XCTestCase {
    private let now: Int64 = 10_000_000
    private let config = DeliveryConfig()

    private func message(
        _ id: UInt64, at sent: Int64 = 1_000_000, state: DeliveryState = .queued, attempts: Int = 0,
        next: Int64? = nil, failure: DeliveryFailure? = nil, to: [UInt32] = [], updated: Int64 = 0
    ) -> OutboundMessage {
        OutboundMessage(
            msgId: id, text: "m\(id)", sentAtMs: sent, state: state, attempts: attempts,
            nextAttemptAtMs: next, failure: failure, deliveredTo: to, updatedAtMs: updated)
    }

    private func present(_ m: OutboundMessage) -> DeliveryPresentation {
        DeliveryPresentation(m, nowMs: now, config: config)
    }

    // MARK: DeliveryPresentation

    func testLabelsForEachState() {
        XCTAssertEqual(present(message(1)).label, "Queued")
        XCTAssertEqual(present(message(1, state: .handedToNode, attempts: 1)).label, "Handed to node")
        XCTAssertEqual(present(message(1, state: .heardOnMesh, attempts: 1)).label, "Heard on mesh")
        let delivered = present(message(1, state: .delivered, to: [5, 6]))
        XCTAssertEqual(delivered.label, "Delivered to 2")
        XCTAssertTrue(delivered.isFinal)
        XCTAssertNil(delivered.retry)
        XCTAssertFalse(present(message(1)).isFinal)
    }

    func testFailureLabels() {
        let cases: [(DeliveryFailure, String)] = [
            (.noReceipt, "Failed: no receipt"), (.expired, "Failed: expired"),
            (.rejectedByNode, "Failed: node refused it"), (.tooLarge, "Failed: too long"),
            (.nodeChanged, "Failed: node changed"), (.storageFailed, "Failed: not saved"),
        ]
        for (failure, label) in cases {
            let p = present(message(1, state: .failed, attempts: 3, failure: failure))
            XCTAssertEqual(p.label, label)
            XCTAssertTrue(p.isFinal)
            XCTAssertNotNil(p.detail)
            XCTAssertNil(p.retry)
        }
        XCTAssertFalse(present(message(1, state: .failed, failure: .notCrewChannel)).label.isEmpty)
    }

    func testFailedTextThatGotAReceiptReadsDelivered() {
        // The engine sets state delivered and clears the failure; the label follows the state.
        XCTAssertEqual(present(message(1, state: .delivered, failure: nil, to: [9])).label, "Delivered to 1")
    }

    func testUnfinishedTextPastTwelveHoursReadsExpiredAtOnce() {
        let old = message(1, at: now - 12 * 3_600_000, state: .heardOnMesh, attempts: 5)
        XCTAssertEqual(present(old).label, "Failed: expired")
        XCTAssertTrue(present(old).isFinal)
        let young = message(1, at: now - 12 * 3_600_000 + 1, state: .heardOnMesh, attempts: 5)
        XCTAssertEqual(present(young).label, "Heard on mesh")
    }

    func testRetryText() {
        let m = message(1, attempts: 2, next: now + 40_000)
        XCTAssertEqual(present(m).retry, "attempt 2 of 5, next in 40 s")
        XCTAssertNil(present(message(1, attempts: 0, next: now)).retry)
        XCTAssertEqual(present(message(1, attempts: 2, next: now + 90_000)).retry, "attempt 2 of 5, next in 2 min")
        XCTAssertEqual(present(message(1, attempts: 2, next: now - 1)).retry, "attempt 2 of 5, next now")
        XCTAssertEqual(present(message(1, attempts: 5, next: now + 5_000)).retry,
                       "attempt 5 of 5, waiting for a receipt, verdict in 5 s")
        // Runtime limits change the count shown.
        let limited = DeliveryPresentation(
            message(1, attempts: 1, next: now + 60_000), nowMs: now, config: config,
            retryLimits: DeliveryRetryLimits(retryDelayFactor: 3, maxAttempts: 2))
        XCTAssertEqual(limited.retry, "attempt 1 of 2, next in 1 min")
    }

    // MARK: Timeline

    func testMergesOldestFirstTiesByMsgIdOneRowPerKey() {
        let out = [message(30, at: 2_000), message(10, at: 1_000), message(20, at: 2_000)]
        let inc = [
            StoredIncomingText(fromNode: 0xA, msgId: 5, text: "hi", sentAtMs: 1_500, receivedAtMs: 1_600, hopsAway: 2),
            StoredIncomingText(fromNode: 0xA, msgId: 5, text: "hi again", sentAtMs: 1_500, receivedAtMs: 1_700),
            StoredIncomingText(fromNode: 0xB, msgId: 5, text: "other node same id", sentAtMs: 1_500, receivedAtMs: 1_700),
            StoredIncomingText(fromNode: 0xA, msgId: 25, text: "tie", sentAtMs: 2_000, receivedAtMs: 2_001),
        ]
        let items = ConversationTimeline.items(
            outbound: out + [message(10, at: 1_000)], incoming: inc, myNodeNum: 0xF, nowMs: now,
            nameFor: { $0 == 0xA ? "Ann" : nil })
        XCTAssertEqual(items.map(\.msgId), [10, 5, 5, 20, 25, 30])
        XCTAssertEqual(items.map(\.text), ["m10", "hi", "other node same id", "m20", "tie", "m30"])
        XCTAssertEqual(items[1].senderName, "Ann")
        XCTAssertEqual(items[1].hopsAway, 2)
        XCTAssertEqual(items[1].receivedAtMs, 1_600)
        XCTAssertNil(items[0].receivedAtMs)
        XCTAssertEqual(items[2].senderName, "!0000000b")
        XCTAssertEqual(items[0].direction, .outbound)
        XCTAssertEqual(items[0].node, 0xF)
        XCTAssertEqual(items[0].delivery?.label, "Queued")
        XCTAssertNil(items[1].delivery)
    }

    func testSameIdOutboundAndInboundAreSeparateRows() {
        let items = ConversationTimeline.items(
            outbound: [message(7, at: 100)],
            incoming: [StoredIncomingText(fromNode: 2, msgId: 7, text: "x", sentAtMs: 100, receivedAtMs: 101)],
            myNodeNum: nil, nowMs: now, nameFor: { _ in nil })
        XCTAssertEqual(items.map(\.direction), [.outbound, .inbound])
        XCTAssertNil(items[0].node)
    }

    func testDuplicateOutboundKeepsTheNewestRecord() {
        let items = ConversationTimeline.items(
            outbound: [message(7, state: .queued, updated: 1), message(7, state: .delivered, to: [3], updated: 2)],
            incoming: [], myNodeNum: 1, nowMs: now, nameFor: { _ in nil })
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items[0].delivery?.label, "Delivered to 1")
    }

    // MARK: Ids, times, reply references (P3-17)

    private func incoming(
        _ node: UInt32, _ id: UInt64, text: String = "in", sent: Int64 = 500, received: Int64 = 600,
        replyTo: Receipt? = nil, readAt: Int64? = nil
    ) -> StoredIncomingText {
        StoredIncomingText(
            fromNode: node, msgId: id, text: text, sentAtMs: sent, receivedAtMs: received, hopsAway: 1,
            replyTo: replyTo, readAtMs: readAt)
    }

    private func build(
        out: [OutboundMessage] = [], inc: [StoredIncomingText] = [], me: UInt32? = 0xF,
        crew: Set<UInt32> = [], names: [UInt32: String] = [:]
    ) -> [ConversationItem] {
        ConversationTimeline.items(
            outbound: out, incoming: inc, myNodeNum: me, nowMs: now, crewNodes: crew, nameFor: { names[$0] })
    }

    func testIdsAreStableAndBuiltFromDirectionNodeAndMsgId() {
        let a = build(out: [message(30)], inc: [incoming(0xA, 5), incoming(0xB, 5)])
        let b = build(out: [message(30)], inc: [incoming(0xB, 5), incoming(0xA, 5)])
        XCTAssertEqual(Set(a.map(\.id)), ["o-30", "i-10-5", "i-11-5"])
        XCTAssertEqual(a.map(\.id), b.map(\.id), "the order of the stored list does not matter")
        XCTAssertEqual(Set(a.map(\.id)).count, a.count)
        // The id does not change when the row's state does.
        let later = build(out: [message(30, state: .delivered, to: [0xA])])
        XCTAssertEqual(later.first?.id, "o-30")
    }

    func testBubbleTimeIsTheSendersTimeForTheirsAndQueuedForMine() {
        let items = build(out: [message(1, at: 2_000)], inc: [incoming(0xA, 5, sent: 1_000, received: 9_000)])
        let mine = items.first { $0.direction == .outbound }
        let theirs = items.first { $0.direction == .inbound }
        XCTAssertEqual(mine?.bubbleTimeMs, 2_000)
        XCTAssertNil(mine?.arrivedLabelMs, "outbound rows never show an arrived time")
        XCTAssertEqual(theirs?.bubbleTimeMs, 1_000, "the sender's time, the same one the rows are ordered by")
        XCTAssertEqual(theirs?.sentAtMs, 1_000)
    }

    func testArrivedLabelOnlyWhenTheTextReachedThePhoneMoreThanAMinuteLate() {
        let cases: [(received: Int64, label: Int64?)] = [
            (1_000_000 + 30_000, nil),  // 30 s late
            (1_000_000 + 60_000, nil),  // exactly 60 s is not "more than"
            (1_000_000 + 60_001, 1_060_001),
            (1_000_000 + 11 * 60_000, 1_660_000),  // 11 min late
            (1_000_000 - 5_000, nil),  // phone clock behind the sender's
            (1_000_000, nil),
        ]
        for (received, label) in cases {
            let items = build(inc: [incoming(0xA, 5, sent: 1_000_000, received: received)])
            XCTAssertEqual(items.first?.arrivedLabelMs, label, "received \(received)")
            XCTAssertEqual(items.first?.bubbleTimeMs, 1_000_000)
        }
    }

    func testAFailedNoReceiptRowTurnsDeliveredWhenAReceiptComesLater() {
        let failed = message(1, state: .failed, attempts: 4, failure: .noReceipt)
        let before = build(out: [failed]).first
        XCTAssertEqual(before?.tick, .failed)
        XCTAssertEqual(before?.delivery?.label, "Failed: no receipt")
        XCTAssertTrue(before?.delivery?.detail?.contains("may still have arrived") == true)
        XCTAssertFalse(before?.delivery?.label.localizedCaseInsensitiveContains("not delivered") ?? true)
        // The engine's late-receipt path (B6) sets delivered, clears the failure and adds the member.
        var late = failed
        late.state = .delivered
        late.failure = nil
        late.deliveredTo = [0xA]
        let after = build(out: [late]).first
        XCTAssertEqual(after?.delivery?.label, "Delivered to 1")
        XCTAssertEqual(after?.tick, .delivered)
    }

    func testReplyRefNamesTheSenderOfTheRowAndIsNilWhenNoNodeIsKnown() {
        let sealed = OutboundMessage(msgId: 1, text: "a", sentAtMs: 10, sealedFromNode: 0xAA)
        let unsealed = OutboundMessage(msgId: 2, text: "b", sentAtMs: 20)
        let items = build(out: [sealed, unsealed], inc: [incoming(0xA, 7)], me: 0xF)
        XCTAssertEqual(items.first { $0.msgId == 1 }?.replyRef, Receipt(fromNode: 0xAA, msgId: 1), "the node it was sealed under")
        XCTAssertEqual(items.first { $0.msgId == 2 }?.replyRef, Receipt(fromNode: 0xF, msgId: 2))
        XCTAssertEqual(items.first { $0.msgId == 7 }?.replyRef, Receipt(fromNode: 0xA, msgId: 7))
        let unknown = build(out: [unsealed], me: nil)
        XCTAssertNil(unknown.first?.replyRef, "no node known: replying to the row is off")
    }

    func testIsReadFollowsTheStoredReadTimeForReceivedRows() {
        let items = build(inc: [incoming(0xA, 1), incoming(0xA, 2, readAt: 700)])
        XCTAssertEqual(items.map(\.isRead), [false, true])
        XCTAssertFalse(build(out: [message(3)]).first?.isRead ?? true)
    }

    // MARK: Quotes

    func testQuoteOfAReceivedTextIsFoundByNodeAndMsgIdTogether() {
        let original = incoming(0xA, 5, text: "meet at the flag", sent: 100)
        // Another sender used the same msgId: it must not be picked up by msgId alone.
        let lookalike = incoming(0xB, 5, text: "wrong one", sent: 90)
        let reply = message(40, at: 300)
        var mine = reply
        mine.replyTo = Receipt(fromNode: 0xA, msgId: 5)
        let items = build(out: [mine], inc: [original, lookalike], names: [0xA: "Ann"])
        let quote = items.first { $0.msgId == 40 }?.quote
        XCTAssertEqual(quote, Quote(senderName: "Ann", text: "meet at the flag", targetId: "i-10-5", isMine: false))
        XCTAssertEqual(items.first { $0.msgId == 40 }?.replyTo, Receipt(fromNode: 0xA, msgId: 5))
        XCTAssertTrue(items.contains { $0.id == "i-10-5" }, "the target exists in the timeline")
    }

    func testQuoteOfMyOwnTextMatchesMyNodeOrTheNodeItWasSealedUnder() {
        let sealed = OutboundMessage(msgId: 1, text: "first", sentAtMs: 10, sealedFromNode: 0xAA)
        let unsealed = OutboundMessage(msgId: 2, text: "second", sentAtMs: 20)
        let friendReply = incoming(0xA, 9, text: "yes", sent: 30, replyTo: Receipt(fromNode: 0xAA, msgId: 1))
        let toUnsealed = incoming(0xA, 10, text: "ok", sent: 40, replyTo: Receipt(fromNode: 0xF, msgId: 2))
        let items = build(out: [sealed, unsealed], inc: [friendReply, toUnsealed], me: 0xF)
        XCTAssertEqual(items.first { $0.msgId == 9 }?.quote, Quote(senderName: nil, text: "first", targetId: "o-1", isMine: true))
        XCTAssertEqual(items.first { $0.msgId == 10 }?.quote, Quote(senderName: nil, text: "second", targetId: "o-2", isMine: true))
        // The node number must match too: a friend's number with my msgId is not my text.
        let wrongNode = incoming(0xA, 11, replyTo: Receipt(fromNode: 0xA, msgId: 1))
        XCTAssertEqual(build(out: [sealed], inc: [wrongNode]).first { $0.msgId == 11 }?.quote, .missing)
    }

    func testAMissingOriginalGivesTheFixedQuoteAndAPlainTextHasNone() {
        let reply = incoming(0xA, 5, replyTo: Receipt(fromNode: 0xC, msgId: 99))
        let items = build(inc: [reply, incoming(0xA, 6)])
        let quote = items.first { $0.msgId == 5 }?.quote
        XCTAssertEqual(quote, Quote(senderName: nil, text: "Original message not available", targetId: nil, isMine: false))
        XCTAssertNil(items.first { $0.msgId == 6 }?.quote)
        XCTAssertNil(items.first { $0.msgId == 6 }?.replyTo)
        // A zero reference is a present reference to nothing.
        let zero = build(inc: [incoming(0xA, 7, replyTo: Receipt())])
        XCTAssertEqual(zero.first?.quote, .missing)
    }

    func testAQuoteShowsOnlyTheQuotedTextNeverItsOwnQuote() {
        let first = incoming(0xA, 1, text: "base", sent: 100)
        let second = incoming(0xB, 2, text: "answer", sent: 200, replyTo: Receipt(fromNode: 0xA, msgId: 1))
        let third = incoming(0xA, 3, text: "answer to answer", sent: 300, replyTo: Receipt(fromNode: 0xB, msgId: 2))
        let items = build(inc: [first, second, third])
        XCTAssertEqual(items.first { $0.msgId == 3 }?.quote?.text, "answer")
        // A reply that names itself (a cycle) is just a quote of its own text.
        let loop = incoming(0xA, 4, text: "me", replyTo: Receipt(fromNode: 0xA, msgId: 4))
        XCTAssertEqual(build(inc: [loop]).first?.quote?.text, "me")
    }

    // MARK: Ticks

    private func tick(_ m: OutboundMessage, crew: Set<UInt32> = [], at nowMs: Int64? = nil) -> Tick? {
        ConversationTimeline.items(
            outbound: [m], incoming: [], myNodeNum: 0xF, nowMs: nowMs ?? now, crewNodes: crew, nameFor: { _ in nil }).first?.tick
    }

    private func delivered(_ nodes: [(UInt32, read: Bool)]) -> OutboundMessage {
        var m = message(1, state: .delivered, to: nodes.map(\.0))
        m.recipients = nodes.map { RecipientStatus(node: $0.0, deliveredAtMs: 5, readAtMs: $0.read ? 6 : nil) }
        return m
    }

    func testTicksFollowTheDeliveryState() {
        XCTAssertEqual(tick(message(1)), .pending)
        XCTAssertEqual(tick(message(1, state: .handedToNode, attempts: 1)), .pending)
        XCTAssertEqual(tick(message(1, state: .heardOnMesh, attempts: 1)), .sent)
        XCTAssertEqual(tick(message(1, state: .failed, failure: .noReceipt)), .failed)
        XCTAssertEqual(tick(delivered([(2, false)])), .delivered)
        // Past the 12 h limit the engine has not failed yet, but the row already reads failed.
        XCTAssertEqual(tick(message(1, at: now - 12 * 3_600_000, state: .heardOnMesh)), .failed)
        // Inbound rows have no tick.
        XCTAssertNil(build(inc: [incoming(0xA, 1)]).first?.tick)
    }

    func testTheTickTurnsReadOnlyWhenEveryKnownMemberHasRead() {
        // Everyone who delivered has read, and nobody else is known: read.
        XCTAssertEqual(tick(delivered([(2, true)])), .read)
        XCTAssertEqual(tick(delivered([(2, true), (3, true)]), crew: [2, 3]), .read)
        // One recipient has not read.
        XCTAssertEqual(tick(delivered([(2, true), (3, false)]), crew: [2, 3]), .delivered)
        // A known member who never delivered keeps it grey, even when all recipients read.
        XCTAssertEqual(tick(delivered([(2, true)]), crew: [2, 3]), .delivered)
        // Nobody read: never read, with or without a crew list.
        XCTAssertEqual(tick(delivered([(2, false)])), .delivered)
        // Texts recorded before per member times existed have no reader.
        XCTAssertEqual(tick(message(1, state: .delivered, to: [2])), .delivered)
        XCTAssertEqual(tick(message(1, state: .delivered, to: [2]), crew: [2]), .delivered)
        // My own node in the list is not a member who must read it.
        XCTAssertEqual(tick(delivered([(2, true)]), crew: [2, 0xF]), .read)
    }

    // MARK: Message info

    private func info(
        _ m: OutboundMessage, known: Set<UInt32> = [], names: [UInt32: String] = [:]
    ) -> MessageInfo? {
        let item = build(out: [m], names: names).first!
        return ConversationTimeline.info(
            for: item, outbound: [m], incoming: [], knownMembers: known, myNodeNum: 0xF, nowMs: now,
            nameFor: { names[$0] })
    }

    func testInfoGroupsReadDeliveredAndWaitingMembers() throws {
        var m = message(1, at: 1_000, state: .delivered, to: [2, 3, 4])
        m.handedAtMs = 1_100
        m.heardAtMs = 1_200
        m.recipients = [
            RecipientStatus(node: 3, deliveredAtMs: 1_500, readAtMs: 3_000),
            RecipientStatus(node: 2, deliveredAtMs: 1_400, readAtMs: 2_000),
            RecipientStatus(node: 4, deliveredAtMs: 1_300),
        ]
        let known: Set<UInt32> = [2, 3, 4, 5, 0xF]
        let info = try XCTUnwrap(self.info(m, known: known, names: [2: "Bea", 3: "Al", 4: "Cy", 5: "Dee"]))
        XCTAssertEqual(info.direction, .outbound)
        XCTAssertEqual(info.queuedAtMs, 1_000)
        XCTAssertEqual(info.sentAtMs, 1_100)
        XCTAssertEqual(info.heardAtMs, 1_200)
        XCTAssertEqual(info.delivery?.label, "Delivered to 3")
        XCTAssertEqual(info.readBy.map(\.name), ["Bea", "Al"], "by read time")
        XCTAssertEqual(info.readBy.map(\.readAtMs), [2_000, 3_000])
        XCTAssertEqual(info.readBy.map(\.deliveredAtMs), [1_400, 1_500])
        XCTAssertEqual(info.deliveredTo.map(\.name), ["Cy"])
        XCTAssertEqual(info.deliveredTo.first?.deliveredAtMs, 1_300)
        XCTAssertNil(info.deliveredTo.first?.readAtMs)
        XCTAssertEqual(info.waiting.map(\.name), ["Dee"], "known members with no entry; not me")
        XCTAssertNil(info.waiting.first?.deliveredAtMs)
    }

    func testInfoSortsTiesByNameAndPutsRowsWithoutATimeLast() throws {
        var m = message(1, state: .delivered, to: [2, 3, 4, 5])
        m.recipients = [
            RecipientStatus(node: 2, deliveredAtMs: 10, readAtMs: 20),
            RecipientStatus(node: 3, deliveredAtMs: 10, readAtMs: 20),
            RecipientStatus(node: 4, deliveredAtMs: 5),
            RecipientStatus(node: 5, deliveredAtMs: 5),
        ]
        let names: [UInt32: String] = [2: "Zed", 3: "Abe", 4: "Yan", 5: "Bob"]
        let info = try XCTUnwrap(self.info(m, names: names))
        XCTAssertEqual(info.readBy.map(\.name), ["Abe", "Zed"])
        XCTAssertEqual(info.deliveredTo.map(\.name), ["Bob", "Yan"])
    }

    func testInfoShowsLegacyDeliveredNodesWithNoTimes() throws {
        // A record from before per member times: deliveredTo has the node, recipients does not.
        let m = message(1, state: .delivered, to: [2])
        let info = try XCTUnwrap(self.info(m, known: [2], names: [2: "Bea"]))
        XCTAssertEqual(info.deliveredTo, [MessageInfo.Row(node: 2, name: "Bea")])
        XCTAssertNil(info.deliveredTo.first?.deliveredAtMs)
        XCTAssertEqual(info.readBy, [])
        XCTAssertEqual(info.waiting, [])
        XCTAssertNil(info.sentAtMs, "no stage time recorded")
        // A node nobody has named reads as its id.
        let unnamed = try XCTUnwrap(self.info(message(1, state: .delivered, to: [0xBEEF])))
        XCTAssertEqual(unnamed.deliveredTo.first?.name, "!0000beef")
    }

    func testInfoForAnUnsentTextHasNoSentTimeAndOnlyWaitingMembers() throws {
        let info = try XCTUnwrap(self.info(message(1, at: 1_000), known: [2], names: [2: "Bea"]))
        XCTAssertEqual(info.queuedAtMs, 1_000)
        XCTAssertNil(info.sentAtMs)
        XCTAssertNil(info.heardAtMs)
        XCTAssertEqual(info.delivery?.label, "Queued")
        XCTAssertEqual(info.waiting.map(\.name), ["Bea"])
    }

    func testInfoForAReceivedTextAndForAPurgedRecord() throws {
        let stored = incoming(0xA, 5, sent: 1_000, received: 4_000)
        let item = try XCTUnwrap(build(inc: [stored], names: [0xA: "Ann"]).first)
        let info = try XCTUnwrap(ConversationTimeline.info(
            for: item, outbound: [], incoming: [stored], knownMembers: [], myNodeNum: 0xF, nowMs: now, nameFor: { _ in "Ann" }))
        XCTAssertEqual(info.direction, .inbound)
        XCTAssertEqual(info.senderName, "Ann")
        XCTAssertEqual(info.sentAtMs, 1_000, "the sender's clock")
        XCTAssertEqual(info.receivedAtMs, 4_000)
        XCTAssertEqual(info.hopsAway, 1)
        XCTAssertNil(info.delivery)

        let outboundItem = try XCTUnwrap(build(out: [message(9)]).first)
        XCTAssertNil(ConversationTimeline.info(
            for: outboundItem, outbound: [], incoming: [], knownMembers: [], myNodeNum: 0xF, nowMs: now, nameFor: { _ in nil }))
    }
    // MARK: Known members (P3-17 follow-up)

    private let twelveHours: Int64 = 43_200_000

    func testAKnownMemberIsANodeHeardWithinTwelveHoursAndNeverMyOwn() {
        let heard: [UInt32: Int64] = [
            2: now, 3: now - twelveHours, 4: now - twelveHours - 1, 0xF: now, 5: now - 1_000,
        ]
        let known = ConversationTimeline.knownMembers(lastHeard: heard, myNodeNum: 0xF, nowMs: now)
        XCTAssertEqual(known, [2, 3, 5], "12 h exactly still counts, 12 h and 1 ms does not, my own node never")
        XCTAssertEqual(
            ConversationTimeline.knownMembers(lastHeard: heard, myNodeNum: nil, nowMs: now, windowMs: 1_000),
            [2, 5, 0xF], "another window; with no node of mine known nothing is excluded")
        XCTAssertEqual(ConversationTimeline.knownMembers(lastHeard: [:], myNodeNum: 0xF, nowMs: now), [])
    }

    func testANodeWithAPositionButNoEnvelopeDoesNotKeepTheTickGreyOrWait() throws {
        // The NodeDB knows node 3 (it has a position), but it never sent this phone a crew envelope.
        let known = ConversationTimeline.knownMembers(lastHeard: [2: now - 60_000], myNodeNum: 0xF, nowMs: now)
        XCTAssertEqual(tick(delivered([(2, true)]), crew: known), .read)
        let info = try XCTUnwrap(self.info(delivered([(2, true)]), known: known, names: [2: "Bea", 3: "Cy"]))
        XCTAssertEqual(info.waiting, [])
    }

    func testAMemberWithoutAPositionWhoSentATextAndHasNotReadKeepsTheTickGreyAndIsWaiting() throws {
        let known = ConversationTimeline.knownMembers(
            lastHeard: [2: now - 60_000, 3: now - 3_600_000], myNodeNum: 0xF, nowMs: now)
        XCTAssertEqual(tick(delivered([(2, true)]), crew: known), .delivered)
        let info = try XCTUnwrap(self.info(delivered([(2, true)]), known: known, names: [2: "Bea", 3: "Cy"]))
        XCTAssertEqual(info.waiting.map(\.name), ["Cy"])
        XCTAssertEqual(info.readBy.map(\.name), ["Bea"], "names come from nameFor")
        // Once Cy was last heard 12 h and 1 ms ago it no longer counts.
        let stale = ConversationTimeline.knownMembers(
            lastHeard: [2: now - 60_000, 3: now - twelveHours - 1], myNodeNum: 0xF, nowMs: now)
        XCTAssertEqual(tick(delivered([(2, true)]), crew: stale), .read)
        XCTAssertEqual(try XCTUnwrap(self.info(delivered([(2, true)]), known: stale, names: [3: "Cy"])).waiting, [])
    }

    func testInfoNeverListsMyOwnNodeAsWaitingEvenIfTheKnownSetHoldsIt() throws {
        let info = try XCTUnwrap(self.info(message(1, state: .heardOnMesh), known: [2, 0xF], names: [2: "Bea"]))
        XCTAssertEqual(info.waiting.map(\.node), [2])
    }

    // MARK: Draft 10: `sent`

    func testSentReadsSentAndIsFinalWithNoRetry() {
        let p = present(message(1, state: .sent, attempts: 2))
        XCTAssertEqual(p.label, "Sent")
        XCTAssertTrue(p.isFinal)
        XCTAssertNil(p.retry)
        // Finished at once, so the 12 h expiry rule does not turn it into a failure.
        let old = DeliveryPresentation(message(1, at: now - 13 * 3_600_000, state: .sent, attempts: 2), nowMs: now, config: config)
        XCTAssertEqual(old.label, "Sent")
    }

    func testASentRecordHasTheSentTickAndNeverBecomesFailedOrDelivered() {
        XCTAssertEqual(tick(message(1, state: .sent, attempts: 2)), .sent)
        XCTAssertEqual(tick(message(1, at: now - 13 * 3_600_000, state: .sent, attempts: 2)), .sent)
        XCTAssertTrue(DeliveryState.sent.isTerminal)
        XCTAssertEqual(DeliveryState.sent.rank, DeliveryState.delivered.rank)
    }
}
