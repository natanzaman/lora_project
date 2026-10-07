import Foundation
import XCTest
@testable import MeshKit

/// Property-style soak tests: a seeded, per-packet-deterministic lossy air, 20 texts each
/// way, the clock advanced in steps. Whatever the air does, no message may be stuck,
/// duplicated at the receiver, or end in an impossible state.
final class IntegrationSoakTests: IntegrationTestCase {
    private func soak(
        seed: UInt64, rule: @escaping IntegrationRule, perSide: Int = 20, minDelivered: Int = 0, label: String,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let mesh = await makeMesh()
        mesh.rule = rule
        let (a, b) = (mesh.a, mesh.b)

        var fromA: [OutboundMessage] = []
        var fromB: [OutboundMessage] = []
        for i in 0..<perSide {
            fromA.append(try await a.send("A→B #\(i) (\(label))"))
            fromB.append(try await b.send("B→A #\(i) (\(label))"))
        }
        let all: [(IntegrationEndpoint, OutboundMessage)] = fromA.map { (a, $0) } + fromB.map { (b, $0) }

        // Worst case is five attempts (20+40+80+160+300 s) plus the verdict, plus delayed copies.
        let terminal = await mesh.advance(
            until: {
                for (endpoint, m) in all {
                    guard let state = await endpoint.state(m.msgId), state == .delivered || state == .failed else { return false }
                }
                return true
            }, maxMs: 1_800_000, stepMs: 5_000)

        var stuck: [String] = []
        var delivered = 0
        var failedCount = 0
        for (endpoint, m) in all {
            let record = await endpoint.record(m.msgId)
            switch record?.state {
            case .delivered?:
                delivered += 1
                XCTAssertNil(record?.failure, file: file, line: line)
                XCTAssertFalse(record?.deliveredTo.isEmpty ?? true, file: file, line: line)
            case .failed?:
                failedCount += 1
                XCTAssertEqual(record?.failure, .noReceipt, "seed \(seed): \(m.text)", file: file, line: line)
                XCTAssertEqual(record?.attempts, 5, file: file, line: line)
            default:
                stuck.append("\(endpoint.name) \(m.text): \(String(describing: record?.state))")
            }
        }
        XCTAssertTrue(terminal, "seed \(seed): stuck messages: \(stuck)", file: file, line: line)
        XCTAssertTrue(stuck.isEmpty, "seed \(seed): stuck messages: \(stuck)", file: file, line: line)
        XCTAssertEqual(delivered + failedCount, 2 * perSide, file: file, line: line)
        // Guards against a vacuous run (everything failing, or the air dropping nothing).
        XCTAssertGreaterThanOrEqual(delivered, minDelivered, "seed \(seed)", file: file, line: line)
        XCTAssertFalse(mesh.records.isEmpty, file: file, line: line)

        // Each side saw each text at most once, and only texts that really were sent.
        for (receiver, sentByPeer) in [(b, fromA), (a, fromB)] {
            let incoming = receiver.log.incomingTexts
            let ids = incoming.map(\.msgId)
            XCTAssertEqual(Set(ids).count, ids.count, "seed \(seed): duplicate incomingText at \(receiver.name)", file: file, line: line)
            XCTAssertTrue(Set(ids).isSubset(of: Set(sentByPeer.map(\.msgId))), file: file, line: line)
            XCTAssertTrue(receiver.log.dropped.isEmpty, "seed \(seed): \(receiver.log.dropped)", file: file, line: line)
        }
        // A receipt can only exist if the text arrived: delivered implies "seen at the peer".
        let seenAtB = Set(b.log.incomingTexts.map(\.msgId))
        let seenAtA = Set(a.log.incomingTexts.map(\.msgId))
        for m in fromA where await a.state(m.msgId) == .delivered {
            XCTAssertTrue(seenAtB.contains(m.msgId), "seed \(seed): delivered but B never saw it", file: file, line: line)
        }
        for m in fromB where await b.state(m.msgId) == .delivered {
            XCTAssertTrue(seenAtA.contains(m.msgId), "seed \(seed): delivered but A never saw it", file: file, line: line)
        }
    }

    func testSoakThirtyPercentLossBothDirectionsSeed1() async throws {
        try await soak(seed: 1, rule: IntegrationRules.randomLoss(0.3, seed: 1), minDelivered: 30, label: "loss30/1")
    }

    func testSoakThirtyPercentLossBothDirectionsSeed2() async throws {
        try await soak(seed: 2, rule: IntegrationRules.randomLoss(0.3, seed: 2), minDelivered: 30, label: "loss30/2")
    }

    func testSoakThirtyPercentLossBothDirectionsSeed3() async throws {
        try await soak(seed: 3, rule: IntegrationRules.randomLoss(0.3, seed: 3), minDelivered: 30, label: "loss30/3")
    }

    func testSoakLossDuplicationAndDelayMixed() async throws {
        try await soak(
            seed: 7,
            rule: IntegrationRules.chaos(loss: 0.25, duplicate: 0.15, delay: 0.15, maxDelayMs: 45_000, seed: 7),
            minDelivered: 30, label: "chaos/7")
    }

    func testSoakHeavyLossStillEndsEveryMessageTerminal() async throws {
        // 60 % loss: many messages must fail, none may hang.
        try await soak(seed: 11, rule: IntegrationRules.randomLoss(0.6, seed: 11), perSide: 10, label: "loss60/11")
    }

    func testSoakBlackoutWindowDoesNotStrandAnything() async throws {
        let mesh = await makeMesh()
        let start = mesh.clock.nowMs()
        // Nothing gets through for the first 90 s (5 attempts would be too few without recovery).
        mesh.rule = IntegrationRules.blackout(from: start, to: start + 90_000)
        let (a, b) = (mesh.a, mesh.b)
        var sentList: [OutboundMessage] = []
        for i in 0..<10 { sentList.append(try await a.send("blackout \(i)")) }
        let sent = sentList
        let ok = await mesh.advance(
            until: {
                for m in sent where await a.state(m.msgId) != .delivered { return false }
                return true
            }, maxMs: 900_000, stepMs: 5_000)
        XCTAssertTrue(ok, "texts sent into a blackout must be delivered by a later retry")
        XCTAssertEqual(b.log.incomingTexts.count, 10)
        XCTAssertEqual(Set(b.log.incomingTexts.map(\.msgId)).count, 10)
    }
}
