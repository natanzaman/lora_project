import Foundation
import XCTest
@testable import MeshKit

/// R7: delivery files written by older builds (`Tests/Fixtures/delivery/`, made by the version 3
/// encoder before `MessagePayload`; v2 and v1 derived from it with the keys those versions lacked)
/// still load field for field, and the queued text is retried with the same plaintext under the
/// same nonce. Saves are version 5 (Draft 10), in the `payload` shape only.
final class DeliverySnapshotFixtureTests: XCTestCase {
    private static let t: Int64 = 1_760_000_000_000
    private let me = DeliveryHarness.me
    private let peerB = DeliveryHarness.peerB
    private let peerC = DeliveryHarness.peerC

    // MARK: Expected content (what the generator built)

    private func id(_ n: Int) -> UInt64 { DeliveryNonces.msgId(n) }
    private func nonce(_ n: Int) -> Data { DeliveryNonces.nonce(forMsgId: id(n)) }
    private var t: Int64 { Self.t }

    private var failedText: OutboundMessage {
        OutboundMessage(
            msgId: id(4), text: "fixture failed text", sentAtMs: t - 3_600_000, state: .failed, attempts: 5,
            failure: .noReceipt, updatedAtMs: t - 3_000_000, nonce: nonce(4), sealedFromNode: me, rejectCount: 2,
            handedAtMs: t - 3_599_000)
    }

    private var deliveredText: OutboundMessage {
        OutboundMessage(
            msgId: id(2), text: "fixture delivered text", sentAtMs: t - 120_000, state: .delivered, attempts: 1,
            deliveredTo: [peerB, peerC], updatedAtMs: t - 90_000, nonce: nonce(2), sealedFromNode: me,
            recipients: [
                RecipientStatus(node: peerB, deliveredAtMs: t - 100_000, readAtMs: t - 90_000),
                RecipientStatus(node: peerC, deliveredAtMs: t - 95_000),
            ],
            handedAtMs: t - 119_000, heardAtMs: t - 118_000)
    }

    private var eventRecord: OutboundMessage {
        OutboundMessage(
            msgId: id(3), payload: .event(EventMessage(sentAtMs: t - 60_000, kind: .going, ref: "stage-main", etaMin: 15)),
            sentAtMs: t - 60_000, state: .handedToNode, attempts: 1, nextAttemptAtMs: t + 40_000,
            updatedAtMs: t - 59_000, nonce: nonce(3), sealedFromNode: me, handedAtMs: t - 59_000)
    }

    private var replyTo: Receipt { Receipt(fromNode: peerB, msgId: 0x2200_0000_0000_0001) }

    private var queuedReply: OutboundMessage {
        OutboundMessage(
            msgId: id(1), text: "fixture queued reply", sentAtMs: t, state: .queued, attempts: 1,
            nextAttemptAtMs: t + 20_000, updatedAtMs: t, nonce: nonce(1), sealedFromNode: me, replyTo: replyTo)
    }

    private var pending: [PendingReceipt] {
        [
            PendingReceipt(fromNode: peerB, msgId: 0x2200_0000_0000_0003, firstArrivedAtMs: t - 5_000, lastArrivedAtMs: t - 4_000),
            PendingReceipt(fromNode: peerC, msgId: 0x3300_0000_0000_0001, firstArrivedAtMs: t - 3_000, read: true, withReceipt: true),
            PendingReceipt(fromNode: peerB, msgId: 0x2200_0000_0000_0004, firstArrivedAtMs: t - 2_000, lastArrivedAtMs: t - 1_000, read: true),
        ]
    }

    private var windowEntries: [(node: UInt32, msgId: UInt64, sentAtMs: Int64)] {
        [
            (peerB, 0x2200_0000_0000_0001, t - 600_000), (peerB, 0x2200_0000_0000_0003, t - 5_000),
            (peerC, 0x3300_0000_0000_0001, t - 3_000), (peerB, 0x2200_0000_0000_0004, t - 2_000),
        ]
    }

    private var window: ReplayWindow {
        var window = ReplayWindow()
        for e in windowEntries {
            _ = window.check(fromNode: e.node, msgId: e.msgId, sentAtMs: e.sentAtMs, nowMs: e.sentAtMs + 500)
        }
        return window
    }

    private var readPairs: [Receipt] { [Receipt(fromNode: peerB, msgId: 0x2200_0000_0000_0002)] }

    /// What a version 1 build stored for a record: none of the reply, recipient or stage fields.
    private func v1(_ record: OutboundMessage) -> OutboundMessage {
        var r = record
        r.replyTo = nil
        r.recipients = []
        r.handedAtMs = nil
        r.heardAtMs = nil
        return r
    }

    // MARK: Fixture files

    private func fixtureURL(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Fixtures/delivery/\(name)").standardizedFileURL
    }

    private func fixture(_ name: String) throws -> Data {
        try Data(contentsOf: fixtureURL(name))
    }

    private func decode(_ name: String) throws -> DeliverySnapshot {
        try JSONDecoder().decode(DeliverySnapshot.self, from: fixture(name))
    }

    private func tempDir() throws -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("meshkit-fixture-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    /// The replay window still holds every entry the old file did.
    private func assertWindowHoldsEntries(
        _ decoded: ReplayWindow, file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertEqual(decoded, window, file: file, line: line)
        var w = decoded
        for e in windowEntries {
            XCTAssertEqual(
                w.check(fromNode: e.node, msgId: e.msgId, sentAtMs: e.sentAtMs, nowMs: t + 30_000), .duplicate,
                "\(e.msgId)", file: file, line: line)
        }
        XCTAssertEqual(w.check(fromNode: peerB, msgId: 0x2200_0000_0000_0099, sentAtMs: t, nowMs: t + 30_000), .accept,
                       file: file, line: line)
    }

    // MARK: Decoding

    func testTheVersion3FixtureDecodesWithEveryFieldIntact() throws {
        let s = try decode("snapshot-v3.json")
        XCTAssertEqual(s.version, 3)
        XCTAssertEqual(s.outbound, [failedText, deliveredText, eventRecord, queuedReply])
        let queued = try XCTUnwrap(s.outbound.last)
        XCTAssertEqual(queued.payload, .text("fixture queued reply"))
        XCTAssertEqual(queued.replyTo, replyTo)
        XCTAssertEqual(queued.nonce, nonce(1))
        XCTAssertEqual(queued.sealedFromNode, me)
        XCTAssertEqual(queued.attempts, 1)
        XCTAssertEqual(queued.nextAttemptAtMs, t + 20_000)
        XCTAssertEqual(s.outbound[2].payload, .event(EventMessage(sentAtMs: t - 60_000, kind: .going, ref: "stage-main", etaMin: 15)))
        XCTAssertEqual(s.outbound[2].text, "")
        XCTAssertTrue(s.outbound[2].isEvent)
        XCTAssertEqual(s.outbound[0].failure, .noReceipt)
        XCTAssertEqual(s.outbound[0].rejectCount, 2)
        XCTAssertEqual(s.pendingReceipts, pending)
        XCTAssertEqual(s.readPairs, readPairs)
        assertWindowHoldsEntries(s.replayWindow)
    }

    func testTheVersion2FixtureDecodesWithEveryFieldIntact() throws {
        let s = try decode("snapshot-v2.json")
        XCTAssertEqual(s.version, 2)
        XCTAssertEqual(s.outbound, [failedText, deliveredText, queuedReply])
        XCTAssertFalse(s.outbound.contains(where: \.isEvent))
        XCTAssertEqual(s.outbound.last?.replyTo, replyTo)
        XCTAssertEqual(s.pendingReceipts, pending)
        XCTAssertEqual(s.readPairs, readPairs)
        assertWindowHoldsEntries(s.replayWindow)
    }

    func testTheVersion1FixtureDecodesWithTheDefaultsForWhatItLacked() throws {
        let s = try decode("snapshot-v1.json")
        XCTAssertEqual(s.version, 1)
        XCTAssertEqual(s.outbound, [failedText, deliveredText, queuedReply].map(v1))
        XCTAssertEqual(s.outbound.map(\.text), ["fixture failed text", "fixture delivered text", "fixture queued reply"])
        XCTAssertEqual(s.outbound.map(\.deliveredTo), [[], [peerB, peerC], []])
        XCTAssertEqual(s.outbound.map(\.nonce), [nonce(4), nonce(2), nonce(1)])
        // No reads before version 2: every pending entry is a plain receipt.
        XCTAssertEqual(s.pendingReceipts, pending.map {
            PendingReceipt(fromNode: $0.fromNode, msgId: $0.msgId, firstArrivedAtMs: $0.firstArrivedAtMs,
                           lastArrivedAtMs: $0.lastArrivedAtMs)
        })
        XCTAssertEqual(s.readPairs, [])
        assertWindowHoldsEntries(s.replayWindow)
    }

    func testEveryFixtureLoadsThroughTheFileStoreWithoutQuarantine() async throws {
        for name in ["snapshot-v1.json", "snapshot-v2.json", "snapshot-v3.json"] {
            let dir = try tempDir()
            let url = dir.appendingPathComponent("delivery.json")
            try fixture(name).write(to: url)
            let loaded = try await FileDeliveryStore(url: url, clock: ManualClock(startMs: 5)).load()
            XCTAssertEqual(loaded, try decode(name), name)
            let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            XCTAssertEqual(names, ["delivery.json"], name)
        }
    }

    func testAVersion6FileIsQuarantined() async throws {
        let dir = try tempDir()
        let url = dir.appendingPathComponent("delivery.json")
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: fixture("snapshot-v3.json")) as? [String: Any])
        root["version"] = 6
        try JSONSerialization.data(withJSONObject: root).write(to: url)
        let loaded = try await FileDeliveryStore(url: url, clock: ManualClock(startMs: 5)).load()
        XCTAssertNil(loaded)
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertEqual(names, ["delivery.json.corrupt-5"])
    }

    // MARK: Resuming

    func testAnEngineOnTheVersion3FixtureRetriesTheQueuedTextWithTheSameBytesAndSavesTheLegacyVersion4() async throws {
        let dir = try tempDir()
        let url = dir.appendingPathComponent("delivery.json")
        try fixture("snapshot-v3.json").write(to: url)
        let h = DeliveryHarness(
            state: .ready(myNodeNum: me), clock: ManualClock(startMs: t + 30_000),
            store: DeliveryStoreBox(file: FileDeliveryStore(url: url)))
        await h.startEngine()

        let retried = await eventually { await !h.sentTexts().isEmpty }
        XCTAssertTrue(retried)
        let packets = await h.sender.sent
        let textPackets = packets.filter { (try? h.open($0))?.msgId == self.id(1) }
        XCTAssertEqual(textPackets.count, 1)
        // What the version 3 build's `body(of:)` sealed for this record: the same nonce, the
        // record's `sentAtMs`, its text and its reply.
        let expected = try h.cipher.seal(
            .text(TextMessage(sentAtMs: t, text: "fixture queued reply", replyTo: replyTo)),
            fromNode: me, nonce: nonce(1))
        XCTAssertEqual(textPackets.first?.payload, expected)
        XCTAssertFalse(packets.contains { (try? h.open($0))?.msgId == self.id(3) }, "the event is not due yet")
        let record = await h.record(id(1))
        XCTAssertEqual(record?.attempts, 2)

        // The attempt was saved before the write: as version 4 (what the legacy engine writes, so a
        // Draft 10 engine still migrates the file), payload only.
        let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        XCTAssertEqual(raw["version"] as? Int, 4)
        let records = try XCTUnwrap(raw["outbound"] as? [[String: Any]])
        XCTAssertEqual(records.count, 4)
        for r in records {
            XCTAssertNil(r["text"], "no top-level text: \(r)")
            XCTAssertNil(r["event"], "no top-level event: \(r)")
            let payload = try XCTUnwrap(r["payload"] as? [String: Any])
            XCTAssertNotNil(payload["kind"] as? String)
        }
        let saved = try await FileDeliveryStore(url: url).load()
        let texts = await h.engine.outbound()
        let events = await h.engine.outboundEvents()
        XCTAssertEqual(Set(saved?.outbound.map(\.msgId) ?? []), Set((texts + events).map(\.msgId)))
        XCTAssertEqual(saved?.outbound.first { $0.msgId == id(1) }?.replyTo, replyTo)
        XCTAssertEqual(saved?.outbound.first { $0.msgId == id(3) }?.payload, eventRecord.payload)
        await h.engine.stop()
    }

    // MARK: Version 4 shape (kept by version 5)

    func testVersion5RoundTripsTextAndEventInTheTaggedPayloadShape() throws {
        let snapshot = DeliverySnapshot(outbound: [failedText, deliveredText, eventRecord, queuedReply],
                                        pendingReceipts: pending, replayWindow: window, readPairs: readPairs)
        let data = try JSONEncoder().encode(snapshot)
        XCTAssertEqual(try JSONDecoder().decode(DeliverySnapshot.self, from: data), snapshot)

        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(root["version"] as? Int, 5)
        let records = try XCTUnwrap(root["outbound"] as? [[String: Any]])
        let text = try XCTUnwrap(records[3]["payload"] as? [String: Any])
        XCTAssertEqual(text["kind"] as? String, "text")
        XCTAssertEqual(text["text"] as? String, "fixture queued reply")
        XCTAssertNil(text["event"])
        let event = try XCTUnwrap(records[2]["payload"] as? [String: Any])
        XCTAssertEqual(event["kind"] as? String, "event")
        XCTAssertNil(event["text"])
        let body = try XCTUnwrap(event["event"] as? [String: Any])
        XCTAssertEqual(body["ref"] as? String, "stage-main")
        XCTAssertEqual(body["kind"] as? Int, Int(EventKind.going.rawValue))
        for r in records {
            XCTAssertNil(r["text"])
            XCTAssertNil(r["event"])
        }
    }

    /// One record of the version 4 encoding, as a JSON object to tamper with.
    private func encodedRecord(_ record: OutboundMessage) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as? [String: Any])
    }

    private func decodeRecord(_ object: [String: Any]) throws -> OutboundMessage {
        try JSONDecoder().decode(OutboundMessage.self, from: JSONSerialization.data(withJSONObject: object))
    }

    func testAPayloadNextToALegacyTextOrEventIsCorrupt() throws {
        var withText = try encodedRecord(queuedReply)
        withText["text"] = "something else"
        XCTAssertThrowsError(try decodeRecord(withText))

        var withEvent = try encodedRecord(queuedReply)
        withEvent["event"] = ["sentAtMs": 1, "kind": 1]
        XCTAssertThrowsError(try decodeRecord(withEvent))

        // An empty legacy text says nothing the payload does not.
        var withEmpty = try encodedRecord(eventRecord)
        withEmpty["text"] = ""
        XCTAssertEqual(try decodeRecord(withEmpty), eventRecord)
    }

    func testAnUnknownOrMixedPayloadKindIsCorrupt() throws {
        var unknown = try encodedRecord(queuedReply)
        unknown["payload"] = ["kind": "poll", "text": "x"]
        XCTAssertThrowsError(try decodeRecord(unknown))

        var mixed = try encodedRecord(queuedReply)
        mixed["payload"] = ["kind": "text", "text": "x", "event": ["sentAtMs": 1, "kind": 1]]
        XCTAssertThrowsError(try decodeRecord(mixed))

        var missing = try encodedRecord(eventRecord)
        missing["payload"] = ["kind": "event"]
        XCTAssertThrowsError(try decodeRecord(missing))
    }

    /// A version 3 build requires a top-level `text`: a version 4 record does not have one, so that
    /// build quarantines the file instead of resealing it as an empty text (nonce reuse).
    func testAVersion4RecordHasNoKeyAVersion3BuildCouldMisread() throws {
        for record in [queuedReply, eventRecord] {
            let object = try encodedRecord(record)
            XCTAssertNil(object["text"])
            XCTAssertNil(object["event"])
            XCTAssertNotNil(object["payload"])
        }
    }
}
