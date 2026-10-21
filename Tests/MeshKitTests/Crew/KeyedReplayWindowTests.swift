import XCTest
@testable import MeshKit

/// Spec section 9, Draft 10: the keyed replay window. `replay_keyed.json` (every
/// scenario), `replay.json` under one key, load validation, and the pure part of P43.
final class KeyedReplayWindowTests: XCTestCase {
    private typealias V = VectorTests

    private let crewA = ReplayKey(role: .crew, keyId: 0xA1B2_C3D4)
    private let crewB = ReplayKey(role: .crew, keyId: 0x0BAD_F00D)
    private let personalA = ReplayKey(role: .personal, keyId: 0xA1B2_C3D4)
    private let t: Int64 = 1_800_000_000_000

    // MARK: vectors

    func testReplayKeyedVectors() throws {
        let file = try ChannelVectors.load("replay_keyed.json")
        XCTAssertEqual(try V.int(file, "max_age_ms"), KeyedReplayWindow.maxAgeMs)
        XCTAssertEqual(try V.int(file, "max_future_ms"), KeyedReplayWindow.maxFutureMs)
        let scenarios = try V.array(file, "scenarios")
        XCTAssertGreaterThanOrEqual(scenarios.count, 14)
        for scenario in scenarios {
            let name = try V.str(scenario, "name")
            var window = KeyedReplayWindow(capacity: Int(try V.int(scenario, "capacity")))
            for (i, step) in try V.array(scenario, "steps").enumerated() {
                let roleName = try V.str(step, "role")
                guard let role = KeyRole.Kind(rawValue: roleName) else { throw V.VectorError("bad role \(roleName)") }
                guard let keyId = UInt32(try V.keyIdString(step, "key_id"), radix: 16) else { throw V.VectorError("bad key_id") }
                let verdict = window.check(
                    key: ReplayKey(role: role, keyId: keyId),
                    fromNode: try V.u32(step, "from_node"),
                    msgId: try V.msgId(step, "msg_id"),
                    sentAtMs: try V.int(step, "sent_at_ms"),
                    nowMs: try V.int(step, "now_ms"))
                XCTAssertEqual(verdict.rawValue, try V.str(step, "expect"), "\(name) step \(i)")
                XCTAssertEqual(window.count, Int(try V.int(step, "expect_size")), "\(name) step \(i) size")
            }
        }
    }

    /// 16.5: a window holding one key's entries is the Draft 9 window, so every
    /// `replay.json` scenario holds under any single key.
    func testDraft9ReplayVectorsHoldUnderOneKey() throws {
        let file = try ChannelVectors.load("replay.json")
        for key in [crewA, personalA, ReplayKey(role: .crew, keyId: 0)] {
            for scenario in try V.array(file, "scenarios") {
                let name = try V.str(scenario, "name")
                var window = KeyedReplayWindow(capacity: Int(try V.int(scenario, "capacity")))
                for (i, step) in try V.array(scenario, "steps").enumerated() {
                    let verdict = window.check(
                        key: key, fromNode: try V.u32(step, "from_node"), msgId: try V.msgId(step, "msg_id"),
                        sentAtMs: try V.int(step, "sent_at_ms"), nowMs: try V.int(step, "now_ms"))
                    XCTAssertEqual(verdict.rawValue, try V.str(step, "expect"), "\(name) step \(i)")
                    XCTAssertEqual(window.count, Int(try V.int(step, "expect_size")), "\(name) step \(i) size")
                }
            }
        }
    }

    func testDefaultCapacityIsDraft10() {
        XCTAssertEqual(KeyedReplayWindow.defaultCapacity, 16384)
        XCTAssertEqual(KeyedReplayWindow().capacity, 16384)
    }

    // MARK: identity and P43

    func testIdentityIsRoleKeyIdAndPair() {
        var w = KeyedReplayWindow(capacity: 10)
        XCTAssertEqual(w.check(key: crewA, fromNode: 1, msgId: 7, sentAtMs: t, nowMs: t), .accept)
        XCTAssertEqual(w.check(key: crewB, fromNode: 1, msgId: 7, sentAtMs: t, nowMs: t), .accept, "another keyId")
        XCTAssertEqual(w.check(key: personalA, fromNode: 1, msgId: 7, sentAtMs: t, nowMs: t), .accept, "another role, same keyId")
        XCTAssertEqual(w.check(key: crewA, fromNode: 2, msgId: 7, sentAtMs: t, nowMs: t), .accept)
        XCTAssertEqual(w.check(key: crewA, fromNode: 1, msgId: 8, sentAtMs: t, nowMs: t), .accept)
        for key in [crewA, crewB, personalA] {
            XCTAssertEqual(w.check(key: key, fromNode: 1, msgId: 7, sentAtMs: t, nowMs: t), .duplicate)
        }
        XCTAssertEqual(w.count, 5)
    }

    /// P43: one window shared by all keys, evicting over all entries (no per-key share);
    /// verdicts other than `accept` store nothing.
    func testOneWindowEvictsOverAllKeys() {
        var w = KeyedReplayWindow(capacity: 2)
        XCTAssertEqual(w.check(key: crewA, fromNode: 1, msgId: 1, sentAtMs: t, nowMs: t), .accept)
        XCTAssertEqual(w.check(key: personalA, fromNode: 1, msgId: 2, sentAtMs: t + 1, nowMs: t), .accept)
        // A flood under crewB evicts crewA's older entry first, then personalA's.
        XCTAssertEqual(w.check(key: crewB, fromNode: 9, msgId: 1, sentAtMs: t + 2, nowMs: t), .accept)
        XCTAssertEqual(w.check(key: crewA, fromNode: 1, msgId: 1, sentAtMs: t, nowMs: t), .accept, "crewA's entry was evicted")
        XCTAssertEqual(w.count, 2)
        XCTAssertEqual(w.check(key: crewB, fromNode: 9, msgId: 2, sentAtMs: t + 3, nowMs: t), .accept)
        XCTAssertEqual(w.check(key: personalA, fromNode: 1, msgId: 2, sentAtMs: t + 1, nowMs: t), .accept, "personalA's entry was evicted")

        var v = KeyedReplayWindow(capacity: 10)
        _ = v.check(key: crewA, fromNode: 1, msgId: 1, sentAtMs: t, nowMs: t)
        let before = v
        XCTAssertEqual(v.check(key: crewB, fromNode: 1, msgId: 2, sentAtMs: t - KeyedReplayWindow.maxAgeMs - 1, nowMs: t), .stale)
        XCTAssertEqual(v.check(key: crewB, fromNode: 1, msgId: 3, sentAtMs: t + KeyedReplayWindow.maxFutureMs + 1, nowMs: t), .future)
        XCTAssertEqual(v.check(key: crewA, fromNode: 1, msgId: 1, sentAtMs: t, nowMs: t), .duplicate)
        XCTAssertEqual(v, before, "stale, future and duplicate leave the window as it was")
    }

    func testExpiryRunsOverAllKeys() {
        var w = KeyedReplayWindow(capacity: 10)
        _ = w.check(key: crewA, fromNode: 1, msgId: 1, sentAtMs: t, nowMs: t)
        _ = w.check(key: personalA, fromNode: 1, msgId: 1, sentAtMs: t, nowMs: t)
        XCTAssertEqual(w.count, 2)
        // A stale check under a third key still expires the other keys' old entries.
        XCTAssertEqual(w.check(key: crewB, fromNode: 2, msgId: 2, sentAtMs: 0, nowMs: t + KeyedReplayWindow.maxAgeMs + 1), .stale)
        XCTAssertEqual(w.count, 0)
    }

    func testCheckOpenedUsesOpeningKeyAndBody() throws {
        let key = try CrewKey(bytes: Data(repeating: 0x5A, count: 32))
        let opened = OpenedAs(
            envelope: OpenedEnvelope(msgId: 42, body: .text(TextMessage(sentAtMs: t, text: "hi"))),
            role: .crew, keyId: key.keyId
        )
        var w = KeyedReplayWindow(capacity: 10)
        XCTAssertEqual(w.check(opened, fromNode: 5, nowMs: t), .accept)
        XCTAssertEqual(w.check(key: ReplayKey(role: .crew, keyId: key.keyId), fromNode: 5, msgId: 42, sentAtMs: t, nowMs: t), .duplicate)
        XCTAssertEqual(w.check(key: ReplayKey(role: .personal, keyId: key.keyId), fromNode: 5, msgId: 42, sentAtMs: t, nowMs: t), .accept)
        XCTAssertEqual(opened.replayKey, ReplayKey(role: .crew, keyId: key.keyId))
    }

    // MARK: Codable

    func testRoundTripKeepsEntriesAndEvictionOrder() throws {
        var w = KeyedReplayWindow(capacity: 3)
        _ = w.check(key: crewA, fromNode: 1, msgId: 7, sentAtMs: t, nowMs: t)
        _ = w.check(key: personalA, fromNode: 1, msgId: 7, sentAtMs: t, nowMs: t)
        _ = w.check(key: crewB, fromNode: 1, msgId: 7, sentAtMs: t, nowMs: t)
        var loaded = try JSONDecoder().decode(KeyedReplayWindow.self, from: JSONEncoder().encode(w))
        XCTAssertEqual(loaded, w)
        XCTAssertEqual(loaded.check(key: personalA, fromNode: 1, msgId: 7, sentAtMs: t, nowMs: t), .duplicate)
        // Insertion order survives: the next accept evicts crewA's entry (smallest seq).
        XCTAssertEqual(loaded.check(key: crewA, fromNode: 2, msgId: 1, sentAtMs: t, nowMs: t), .accept)
        XCTAssertEqual(loaded.check(key: crewA, fromNode: 1, msgId: 7, sentAtMs: t, nowMs: t), .accept)
    }

    private func entry(_ role: String, _ keyId: UInt32, _ from: UInt32, _ msg: UInt64, seq: Int) -> String {
        #"{"role":"\#(role)","keyId":\#(keyId),"fromNode":\#(from),"msgId":\#(msg),"sentAtMs":\#(t),"seq":\#(seq)}"#
    }

    private func load(capacity: Int, nextSeq: Int, _ entries: [String]) throws -> KeyedReplayWindow {
        let json = #"{"capacity":\#(capacity),"nextSeq":\#(nextSeq),"entries":[\#(entries.joined(separator: ","))]}"#
        return try JSONDecoder().decode(KeyedReplayWindow.self, from: Data(json.utf8))
    }

    func testLoadAcceptsSamePairUnderTwoKeys() throws {
        let w = try load(capacity: 4, nextSeq: 3, [
            entry("crew", 1, 5, 9, seq: 0), entry("personal", 1, 5, 9, seq: 1), entry("crew", 2, 5, 9, seq: 2),
        ])
        XCTAssertEqual(w.count, 3)
    }

    func testLoadRejectsInvalidWindows() {
        // Two entries with one identity.
        XCTAssertThrowsError(try load(capacity: 4, nextSeq: 2, [entry("crew", 1, 5, 9, seq: 0), entry("crew", 1, 5, 9, seq: 1)]))
        // More entries than capacity.
        XCTAssertThrowsError(try load(capacity: 1, nextSeq: 2, [entry("crew", 1, 5, 9, seq: 0), entry("crew", 2, 5, 9, seq: 1)]))
        // Capacity 0, a duplicate seq, a seq not below nextSeq, an unknown role.
        XCTAssertThrowsError(try load(capacity: 0, nextSeq: 0, []))
        XCTAssertThrowsError(try load(capacity: 4, nextSeq: 2, [entry("crew", 1, 5, 9, seq: 0), entry("crew", 2, 5, 9, seq: 0)]))
        XCTAssertThrowsError(try load(capacity: 4, nextSeq: 1, [entry("crew", 1, 5, 9, seq: 1)]))
        XCTAssertThrowsError(try load(capacity: 4, nextSeq: 1, [entry("friend", 1, 5, 9, seq: 0)]))
    }

    func testLoadRejectsNextSeqAboveInt64Max() {
        let json = #"{"capacity":4,"nextSeq":9223372036854775808,"entries":[]}"#
        XCTAssertThrowsError(try JSONDecoder().decode(KeyedReplayWindow.self, from: Data(json.utf8)))
    }
}
