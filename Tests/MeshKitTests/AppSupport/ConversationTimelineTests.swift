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
}
