import Foundation
import XCTest
@testable import MeshKit

/// Draft 10 (design D2b, Part B3): the delivery data model and the version 5 snapshot. A version
/// 1 to 4 file belonged to one crew key; `migrated(legacyCrewKeyId:)` re-keys its window entries,
/// records and pending receipts under that key id (decision 4a).
final class DeliverySnapshotMigrationTests: XCTestCase {
    private static let t: Int64 = 1_760_000_000_000
    private var t: Int64 { Self.t }
    private let legacyId: UInt32 = 0x00C0_FFEE
    private let peerB: UInt32 = 0xBBBB_0002
    private let peerC: UInt32 = 0xCCCC_0003

    private func tempDir() throws -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("meshkit-migrate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func fixture(_ name: String) throws -> Data {
        try Data(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Fixtures/delivery/\(name)").standardizedFileURL)
    }

    private func legacyWindow() -> ReplayWindow {
        var w = ReplayWindow()
        for (node, id, sent) in [(peerB, UInt64(1), t - 600_000), (peerB, 2, t - 5_000), (peerC, 1, t - 3_000)] {
            XCTAssertEqual(w.check(fromNode: node, msgId: id, sentAtMs: sent, nowMs: sent + 500), .accept)
        }
        return w
    }

    private func legacySnapshot(version: Int = 4) -> DeliverySnapshot {
        DeliverySnapshot(
            version: version,
            outbound: [
                OutboundMessage(msgId: 1, text: "a", sentAtMs: t, nonce: Data(count: 12)),
                OutboundMessage(
                    msgId: 2, payload: .event(EventMessage(sentAtMs: t, kind: .going, ref: "x")), sentAtMs: t,
                    nonce: Data(count: 12)),
            ],
            pendingReceipts: [
                PendingReceipt(fromNode: peerB, msgId: 2, firstArrivedAtMs: t - 5_000),
                PendingReceipt(fromNode: peerC, msgId: 1, firstArrivedAtMs: t - 3_000, read: true, withReceipt: true),
            ],
            replayWindow: legacyWindow(), readPairs: [Receipt(fromNode: peerB, msgId: 9)])
    }

    // MARK: Migration

    func testAVersion4FileWithThreeWindowEntriesMigratesToThreeKeyedEntriesUnderTheGivenKeyId() {
        let migrated = legacySnapshot().migrated(legacyCrewKeyId: legacyId)
        XCTAssertEqual(migrated.version, DeliverySnapshot.currentVersion)
        XCTAssertEqual(migrated.keyedReplayWindow.count, 3)
        XCTAssertEqual(migrated.keyedReplayWindow.capacity, KeyedReplayWindow.defaultCapacity)
        let crew = ReplayKey(role: .crew, keyId: legacyId)
        for (node, id, sent) in [(peerB, UInt64(1), t - 600_000), (peerB, 2, t - 5_000), (peerC, 1, t - 3_000)] {
            var w = migrated.keyedReplayWindow
            XCTAssertEqual(
                w.check(key: crew, fromNode: node, msgId: id, sentAtMs: sent, nowMs: t + 30_000), .duplicate, "\(node) \(id)")
            // Only under that key: the same pair under another key, or role, is a new entry.
            var other = migrated.keyedReplayWindow
            XCTAssertEqual(
                other.check(key: ReplayKey(role: .crew, keyId: legacyId &+ 1), fromNode: node, msgId: id, sentAtMs: sent, nowMs: t + 30_000),
                .accept)
            var personal = migrated.keyedReplayWindow
            XCTAssertEqual(
                personal.check(key: ReplayKey(role: .personal, keyId: legacyId), fromNode: node, msgId: id, sentAtMs: sent, nowMs: t + 30_000),
                .accept)
        }
    }

    func testMigrationRekeysRecordsAndPendingReceiptsAndKeepsEverythingElse() {
        let old = legacySnapshot()
        // The decode placeholders before migration.
        XCTAssertEqual(old.outbound.map(\.audience), [.crew(keyId: 0), .crew(keyId: 0)])
        XCTAssertEqual(old.pendingReceipts.map(\.crewKeyId), [0, 0])
        let migrated = old.migrated(legacyCrewKeyId: legacyId)
        XCTAssertEqual(migrated.outbound.map(\.audience), [.crew(keyId: legacyId), .crew(keyId: legacyId)])
        XCTAssertEqual(migrated.pendingReceipts.map(\.crewKeyId), [legacyId, legacyId])
        var back = migrated
        back.version = old.version
        for i in back.outbound.indices { back.outbound[i].audience = .crew(keyId: 0) }
        for i in back.pendingReceipts.indices { back.pendingReceipts[i].crewKeyId = 0 }
        back.keyedReplayWindow = old.keyedReplayWindow
        XCTAssertEqual(back, old, "nothing else changed (the Draft 9 window stays for the legacy engine)")
    }

    func testMigrationLeavesAVersion5SnapshotAlone() {
        var s = legacySnapshot(version: 5)
        s.outbound[0].audience = .friends
        XCTAssertEqual(s.migrated(legacyCrewKeyId: legacyId), s)
    }

    func testMigratingAnEmptyLegacyWindowGivesAnEmptyKeyedOne() {
        var empty = legacySnapshot()
        empty.replayWindow = ReplayWindow()
        XCTAssertEqual(empty.migrated(legacyCrewKeyId: legacyId).keyedReplayWindow, KeyedReplayWindow())
    }

    func testEveryDraft9FixtureLoadsAndMigrates() throws {
        for name in ["snapshot-v1.json", "snapshot-v2.json", "snapshot-v3.json"] {
            let raw = try JSONDecoder().decode(DeliverySnapshot.self, from: fixture(name))
            XCTAssertLessThan(raw.version, 5, name)
            XCTAssertEqual(raw.keyedReplayWindow, KeyedReplayWindow(), "\(name): a Draft 9 file has no keyed window")
            let m = raw.migrated(legacyCrewKeyId: legacyId)
            XCTAssertEqual(m.version, 5, name)
            XCTAssertEqual(m.outbound.count, raw.outbound.count, name)
            XCTAssertEqual(m.outbound.map(\.msgId), raw.outbound.map(\.msgId), name)
            XCTAssertTrue(m.outbound.allSatisfy { $0.audience == .crew(keyId: legacyId) }, name)
            XCTAssertTrue(m.pendingReceipts.allSatisfy { $0.crewKeyId == legacyId }, name)
            XCTAssertEqual(m.pendingReceipts.count, raw.pendingReceipts.count, name)
            XCTAssertEqual(m.keyedReplayWindow.count, raw.replayWindow.count, name)
            XCTAssertGreaterThan(m.keyedReplayWindow.count, 0, name)
            XCTAssertEqual(m.readPairs, raw.readPairs, name)
        }
    }

    // MARK: Version 5 file

    func testAVersion5SnapshotRoundTripsAudienceCrewKeyIdAndTheKeyedWindow() throws {
        var keyed = KeyedReplayWindow()
        // The same pair under two keys is two entries.
        XCTAssertEqual(keyed.check(key: ReplayKey(role: .crew, keyId: 7), fromNode: peerB, msgId: 5, sentAtMs: t, nowMs: t), .accept)
        XCTAssertEqual(keyed.check(key: ReplayKey(role: .personal, keyId: 7), fromNode: peerB, msgId: 5, sentAtMs: t, nowMs: t), .accept)
        let s = DeliverySnapshot(
            outbound: [
                OutboundMessage(msgId: 1, text: "a", sentAtMs: t, nonce: Data(count: 12), audience: .crew(keyId: 7)),
                OutboundMessage(
                    msgId: 2, payload: .event(EventMessage(sentAtMs: t, kind: .going)), sentAtMs: t, state: .sent, attempts: 2,
                    nonce: Data(count: 12), audience: .friends),
            ],
            pendingReceipts: [PendingReceipt(fromNode: peerB, msgId: 5, firstArrivedAtMs: t, crewKeyId: 7)],
            keyedReplayWindow: keyed)
        let data = try JSONEncoder().encode(s)
        let back = try JSONDecoder().decode(DeliverySnapshot.self, from: data)
        XCTAssertEqual(back, s)
        XCTAssertEqual(back.version, 5)
        XCTAssertEqual(back.keyedReplayWindow.count, 2)
        XCTAssertEqual(back.outbound[1].state, .sent)
    }

    func testAnInvalidKeyedWindowFallsBackToEmptyAndTheQueueIsKept() throws {
        var s = DeliverySnapshot(
            outbound: [OutboundMessage(msgId: 1, text: "keep me", sentAtMs: t, nonce: Data(count: 12))],
            pendingReceipts: [PendingReceipt(fromNode: peerB, msgId: 5, firstArrivedAtMs: t)])
        s.keyedReplayWindow = {
            var w = KeyedReplayWindow()
            _ = w.check(key: ReplayKey(role: .crew, keyId: 1), fromNode: 1, msgId: 1, sentAtMs: t, nowMs: t)
            return w
        }()
        let entry = { (n: UInt64, seq: UInt64) in
            ["role": "crew", "keyId": 1, "fromNode": 1, "msgId": n, "sentAtMs": 100, "seq": seq] as [String: Any]
        }
        let bad: [(String, [String: Any])] = [
            ("more entries than capacity", ["capacity": 1, "nextSeq": 2, "entries": [entry(1, 0), entry(2, 1)]]),
            ("two entries with one identity", ["capacity": 4, "nextSeq": 2, "entries": [entry(1, 0), entry(1, 1)]]),
            ("capacity zero", ["capacity": 0, "nextSeq": 0, "entries": []]),
            ("garbage", ["capacity": "x"]),
        ]
        for (label, window) in bad {
            var root = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(s)) as? [String: Any])
            root["keyedReplayWindow"] = window
            let data = try JSONSerialization.data(withJSONObject: root)
            let back = try JSONDecoder().decode(DeliverySnapshot.self, from: data)
            XCTAssertEqual(back.keyedReplayWindow, KeyedReplayWindow(), label)
            XCTAssertEqual(back.outbound.map(\.msgId), [1], label)
            XCTAssertEqual(back.pendingReceipts.count, 1, label)
        }
        // Absent (a file written by the legacy engine mode) is empty too.
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(s)) as? [String: Any])
        root["keyedReplayWindow"] = nil
        let back = try JSONDecoder().decode(DeliverySnapshot.self, from: JSONSerialization.data(withJSONObject: root))
        XCTAssertEqual(back.keyedReplayWindow, KeyedReplayWindow())
    }

    // MARK: Store

    func testTheFileStoreMigratesAnOldFileWhenGivenTheKeyIdAndDoesNotRewriteIt() async throws {
        let dir = try tempDir()
        let url = dir.appendingPathComponent("delivery.json")
        let bytes = try fixture("snapshot-v3.json")
        try bytes.write(to: url)
        let loaded = try await FileDeliveryStore(url: url, clock: ManualClock(startMs: 5), legacyCrewKeyId: legacyId).load()
        let s = try XCTUnwrap(loaded)
        XCTAssertEqual(s.version, 5)
        XCTAssertTrue(s.outbound.allSatisfy { $0.audience == .crew(keyId: legacyId) })
        XCTAssertEqual(s.keyedReplayWindow.count, 4)
        XCTAssertEqual(try Data(contentsOf: url), bytes, "loading is read-only")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), ["delivery.json"])

        // Without a key id the file loads as written (the engine's legacy mode).
        let plain = try await FileDeliveryStore(url: url, clock: ManualClock(startMs: 5)).load()
        XCTAssertEqual(plain?.version, 3)
        XCTAssertEqual(plain?.keyedReplayWindow, KeyedReplayWindow())

        // A version 5 file is returned as it is, whatever key id the caller names.
        let v5 = DeliverySnapshot(outbound: [OutboundMessage(msgId: 1, text: "a", sentAtMs: t, nonce: Data(count: 12), audience: .friends)])
        let store = FileDeliveryStore(url: url, clock: ManualClock(startMs: 5), legacyCrewKeyId: legacyId)
        try await store.save(v5)
        let again = try await store.load()
        XCTAssertEqual(again, v5)
    }

    func testANewerThanVersion5FileIsStillRefused() async throws {
        let dir = try tempDir()
        let url = dir.appendingPathComponent("delivery.json")
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(legacySnapshot(version: 5))) as? [String: Any])
        root["version"] = 6
        try JSONSerialization.data(withJSONObject: root).write(to: url)
        let loaded = try await FileDeliveryStore(url: url, clock: ManualClock(startMs: 5), legacyCrewKeyId: legacyId).load()
        XCTAssertNil(loaded)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), ["delivery.json.corrupt-5"])
    }

    // MARK: Types

    func testAudienceCodableRoundTripAndMalformedIsRefused() throws {
        for a in [DeliveryAudience.friends, .crew(keyId: 0), .crew(keyId: .max)] {
            let data = try JSONEncoder().encode(a)
            XCTAssertEqual(try JSONDecoder().decode(DeliveryAudience.self, from: data), a)
        }
        for bad in [#"{"kind":"crew"}"#, #"{"kind":"friends","keyId":1}"#, #"{"kind":"nobody"}"#, #"{}"#] {
            XCTAssertThrowsError(try JSONDecoder().decode(DeliveryAudience.self, from: Data(bad.utf8)), bad)
        }
    }

    func testARecordWithNoAudienceDecodesAsTheMigratePlaceholder() throws {
        let record = OutboundMessage(msgId: 1, text: "a", sentAtMs: t, nonce: Data(count: 12), audience: .crew(keyId: 9))
        var obj = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as? [String: Any])
        XCTAssertNotNil(obj["audience"])
        obj["audience"] = nil
        let back = try JSONDecoder().decode(OutboundMessage.self, from: JSONSerialization.data(withJSONObject: obj))
        XCTAssertEqual(back.audience, .crew(keyId: 0))
        XCTAssertEqual(OutboundMessage(msgId: 1, text: "a", sentAtMs: 0).audience, .crew(keyId: 0), "the init default too")
    }

    func testSentIsAFinishedStateOfRankThreeAndEncodesByName() throws {
        XCTAssertTrue(DeliveryState.sent.isTerminal)
        XCTAssertEqual(DeliveryState.sent.rank, 3)
        XCTAssertEqual(String(decoding: try JSONEncoder().encode([DeliveryState.sent]), as: UTF8.self), #"["sent"]"#)
    }

    func testDraft10DefaultsAndNewFields() {
        let c = DeliveryConfig()
        XCTAssertEqual(c.friendEventAttempts, 2)
        XCTAssertEqual(c.friendEventSecondAttemptMs, 30_000)
        XCTAssertEqual(c.receiptQuietMinMs, 3_000)
        XCTAssertEqual(c.receiptQuietMaxMs, 8_000)
        XCTAssertEqual(c.receiptDebounceMs, 3_000, "the Draft 9 knob stays for legacy mode")
        let text = IncomingText(fromNode: 1, msgId: 2, text: "x", sentAtMs: 3, receivedAtMs: 4)
        XCTAssertNil(text.ownerUid)
        XCTAssertNil(text.key)
        let event = IncomingEvent(
            fromNode: 1, msgId: 2, event: EventMessage(sentAtMs: 3, kind: .going), sentAtMs: 3, receivedAtMs: 4,
            ownerUid: "uid-ann", key: .personal(owner: "uid-ann"))
        XCTAssertEqual(event.ownerUid, "uid-ann")
        XCTAssertEqual(event.key, .personal(owner: "uid-ann"))
        XCTAssertNotEqual(
            DeliveryUpdate.friendProfile(owner: "a", displayName: "A", nodeNum: 1, sentAtMs: 2),
            .friendProfile(owner: "a", displayName: "B", nodeNum: 1, sentAtMs: 2))
        XCTAssertNotEqual(DeliveryError.noCrewKey, .ambiguousCrew)
    }
}
