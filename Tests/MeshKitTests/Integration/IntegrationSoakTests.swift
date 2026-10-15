import Foundation
import XCTest
@testable import MeshKit

/// What one soak run produced. `signature` pins everything that should be a pure
/// function of the seed; the invariant breaks are collected rather than asserted so a
/// sweep can report them per seed.
struct IntegrationSoakOutcome: Sendable {
    var seed: UInt64
    var label: String
    var delivered: Int
    var failed: Int
    var total: Int
    var terminal: Bool
    var stuck: [String]
    var violations: [String]
    var quiesceTimeouts: Int
    /// Each message's final state and attempts, the delivered count, then every air
    /// decision as (time, from, to, content digest, occurrence, fate), sorted.
    var signature: [String]

    var signatureHash: UInt64 {
        IntegrationHash.digest(Data(signature.joined(separator: "\n").utf8))
    }

    var summary: String {
        "\(label) seed=\(seed) delivered=\(delivered)/\(total) failed=\(failed) "
            + "sig=\(String(signatureHash, radix: 16)) timeouts=\(quiesceTimeouts)"
    }
}

/// Property-style soak: a seeded lossy air, `perSide` texts each way, the clock advanced
/// in steps. Whatever the air does, no message may be stuck, duplicated at the receiver,
/// or end in an impossible state. Seeded jitter, content-keyed loss and one-event-at-a-
/// time stepping make the whole run a function of the seed; `IntegrationSerialExecutor`
/// makes "the mesh went quiet" exact, so that holds however loaded the machine is.
enum IntegrationSoak {
    static func run(seed: UInt64, rule: @escaping IntegrationRule, perSide: Int = 20, label: String) async throws -> IntegrationSoakOutcome {
        try await IntegrationSerialExecutor.run {
            let mesh = await IntegrationMesh.make(seed: seed)
            do {
                let outcome = try await run(mesh, seed: seed, rule: rule, perSide: perSide, label: label)
                await mesh.shutdown()
                return outcome
            } catch {
                await mesh.shutdown()
                throw error
            }
        }
    }

    private static func run(
        _ mesh: IntegrationMesh, seed: UInt64, rule: @escaping IntegrationRule, perSide: Int, label: String
    ) async throws -> IntegrationSoakOutcome {
        mesh.rule = rule
        let (a, b) = (mesh.a, mesh.b)

        var fromA: [OutboundMessage] = []
        var fromB: [OutboundMessage] = []
        for i in 0..<perSide {
            fromA.append(try await a.send("A→B #\(i) (\(label))"))
            fromB.append(try await b.send("B→A #\(i) (\(label))"))
        }
        let all: [(IntegrationEndpoint, OutboundMessage)] = fromA.map { (a, $0) } + fromB.map { (b, $0) }

        // Worst case is five attempts (20+40+80+160+300 s, +25 % jitter) plus delayed copies.
        let terminal = await mesh.advance(
            until: {
                for (endpoint, m) in all {
                    guard let state = await endpoint.state(m.msgId), state == .delivered || state == .failed else { return false }
                }
                return true
            }, maxMs: 1_800_000, stepMs: 5_000)

        var stuck: [String] = []
        var violations: [String] = []
        var delivered = 0
        var failed = 0
        var signature: [String] = []
        for (endpoint, m) in all {
            let record = await endpoint.record(m.msgId)
            signature.append("\(m.text) \(record.map { "\($0.state) \($0.attempts)" } ?? "missing")")
            switch record?.state {
            case .delivered?:
                delivered += 1
                if record?.failure != nil { violations.append("\(m.text): delivered with failure \(String(describing: record?.failure))") }
                if record?.deliveredTo.isEmpty ?? true { violations.append("\(m.text): delivered to nobody") }
            case .failed?:
                failed += 1
                if record?.failure != .noReceipt { violations.append("\(m.text): failed with \(String(describing: record?.failure))") }
                if record?.attempts != 5 { violations.append("\(m.text): failed after \(String(describing: record?.attempts)) attempts") }
            default:
                stuck.append("\(endpoint.name) \(m.text): \(String(describing: record?.state))")
            }
        }
        signature.append("delivered \(delivered)")
        let start = mesh.records.first?.packet.timeMs ?? 0
        signature += mesh.records
            .map { r -> (Int64, Int, Int, UInt64, Int, String) in
                let p = r.packet
                return (p.timeMs - start, p.from, p.to, p.digest, p.occurrence, "\(r.fate)/\(r.arrived)")
            }
            .sorted { ($0.0, $0.1, $0.2, $0.3, $0.4) < ($1.0, $1.1, $1.2, $1.3, $1.4) }
            .map { "air t=\($0.0) \($0.1)>\($0.2) \(String($0.3, radix: 16)) k=\($0.4) \($0.5)" }

        if delivered + failed + stuck.count != 2 * perSide { violations.append("lost track of a message") }
        if mesh.records.isEmpty { violations.append("the air carried nothing") }
        // Each side saw each text at most once, and only texts that really were sent.
        for (receiver, sentByPeer) in [(b, fromA), (a, fromB)] {
            let ids = receiver.log.incomingTexts.map(\.msgId)
            if Set(ids).count != ids.count { violations.append("duplicate incomingText at \(receiver.name)") }
            if !Set(ids).isSubset(of: Set(sentByPeer.map(\.msgId))) { violations.append("\(receiver.name) saw a text nobody sent") }
            if !receiver.log.dropped.isEmpty { violations.append("\(receiver.name) dropped \(receiver.log.dropped)") }
        }
        // A receipt can only exist if the text arrived: delivered implies "seen at the peer".
        for (sender, sent, peer) in [(a, fromA, b), (b, fromB, a)] {
            let seen = Set(peer.log.incomingTexts.map(\.msgId))
            for m in sent where await sender.state(m.msgId) == .delivered && !seen.contains(m.msgId) {
                violations.append("\(m.text): delivered but \(peer.name) never saw it")
            }
        }
        return IntegrationSoakOutcome(
            seed: seed, label: label, delivered: delivered, failed: failed, total: 2 * perSide,
            terminal: terminal, stuck: stuck, violations: violations,
            quiesceTimeouts: mesh.quiesceTimeouts, signature: signature)
    }

    static func assertSound(
        _ o: IntegrationSoakOutcome, minDelivered: Int = 0, file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertTrue(o.terminal, "\(o.summary): stuck messages: \(o.stuck)", file: file, line: line)
        XCTAssertTrue(o.stuck.isEmpty, "\(o.summary): stuck messages: \(o.stuck)", file: file, line: line)
        XCTAssertEqual(o.violations, [], o.summary, file: file, line: line)
        XCTAssertEqual(o.quiesceTimeouts, 0, "\(o.summary): time moved while the mesh was busy", file: file, line: line)
        // Guards against a vacuous run (everything failing, or the air dropping nothing).
        XCTAssertGreaterThanOrEqual(o.delivered, minDelivered, o.summary, file: file, line: line)
    }
}

final class IntegrationSoakTests: IntegrationTestCase {
    @discardableResult
    private func soak(
        seed: UInt64, rule: @escaping IntegrationRule, perSide: Int = 20, minDelivered: Int = 0, label: String,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws -> IntegrationSoakOutcome {
        let outcome = try await IntegrationSoak.run(seed: seed, rule: rule, perSide: perSide, label: label)
        print("SOAK \(outcome.summary)")
        IntegrationSoak.assertSound(outcome, minDelivered: minDelivered, file: file, line: line)
        return outcome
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

    /// The same seed twice in one process must give the same run, down to every air decision.
    func testSoakIsDeterministicForASeed() async throws {
        let cases: [(UInt64, String, IntegrationRule)] = [
            (1, "loss30/1", IntegrationRules.randomLoss(0.3, seed: 1)),
            (7, "chaos/7", IntegrationRules.chaos(loss: 0.25, duplicate: 0.15, delay: 0.15, maxDelayMs: 45_000, seed: 7)),
        ]
        for (seed, label, rule) in cases {
            let first = try await IntegrationSoak.run(seed: seed, rule: rule, label: label)
            let second = try await IntegrationSoak.run(seed: seed, rule: rule, label: label)
            print("SOAK determinism \(first.summary) | \(second.summary)")
            XCTAssertEqual(first.quiesceTimeouts + second.quiesceTimeouts, 0, label)
            XCTAssertEqual(first.delivered, second.delivered, label)
            XCTAssertEqual(first.signature.count, second.signature.count, label)
            if let i = zip(first.signature, second.signature).enumerated().first(where: { $0.element.0 != $0.element.1 })?.offset {
                XCTFail("\(label): runs diverge at line \(i): \(first.signature[i]) vs \(second.signature[i])")
            }
        }
    }

    func testSoakBlackoutWindowDoesNotStrandAnything() async throws {
        // On the serial executor like the seeded soaks: "the mesh went quiet" is then exact, so a
        // loaded machine cannot let the clock jump past a retry that had not parked yet.
        try await IntegrationSerialExecutor.run {
            let mesh = await IntegrationMesh.make(seed: 5)
            do {
                try await blackout(mesh)
                await mesh.shutdown()
            } catch {
                await mesh.shutdown()
                throw error
            }
        }
    }

    private func blackout(_ mesh: IntegrationMesh) async throws {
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
        XCTAssertEqual(mesh.quiesceTimeouts, 0)
    }
}
