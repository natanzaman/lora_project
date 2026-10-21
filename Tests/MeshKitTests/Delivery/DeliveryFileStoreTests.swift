import XCTest
@testable import MeshKit

/// `FileDeliveryStore` at rest: owner-only files, bounded quarantine, and a stored
/// replay window that fails validation (spec section 9).
final class DeliveryFileStoreTests: XCTestCase {
    private var dirs: [URL] = []

    override func tearDown() {
        for dir in dirs { try? FileManager.default.removeItem(at: dir) }
        dirs = []
        super.tearDown()
    }

    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("meshkit-filestore-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        dirs.append(dir)
        return dir
    }

    private func mode(_ url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return try XCTUnwrap(attributes[.posixPermissions] as? NSNumber).intValue & 0o777
    }

    private func snapshot(attempts: Int = 1) -> DeliverySnapshot {
        DeliverySnapshot(
            outbound: [OutboundMessage(
                msgId: 5, text: "secret plans", sentAtMs: 1_000, attempts: attempts, nextAttemptAtMs: 21_000,
                updatedAtMs: 1_000, nonce: DeliveryNonces.nonce(forMsgId: 5), sealedFromNode: DeliveryHarness.me)],
            pendingReceipts: [PendingReceipt(fromNode: 9, msgId: 77, firstArrivedAtMs: 10, lastArrivedAtMs: 20)])
    }

    // MARK: Permissions

    func testFileIsOwnerOnlyAfterEverySave() async throws {
        let dir = try tempDir()
        let url = dir.appendingPathComponent("delivery.json")
        let store = FileDeliveryStore(url: url)
        try await store.save(snapshot(attempts: 1))
        XCTAssertEqual(try mode(url), 0o600)
        try await store.save(snapshot(attempts: 2))
        XCTAssertEqual(try mode(url), 0o600)
        // A file someone loosened is replaced, not inherited.
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        try await store.save(snapshot(attempts: 3))
        XCTAssertEqual(try mode(url), 0o600)
        let loaded = try await store.load()
        XCTAssertEqual(loaded, snapshot(attempts: 3))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), ["delivery.json"])
    }

    func testCreatedDirectoriesAreOwnerOnly() async throws {
        let dir = try tempDir()
        let parent = dir.appendingPathComponent("a", isDirectory: true)
        let leaf = parent.appendingPathComponent("b", isDirectory: true)
        let url = leaf.appendingPathComponent("delivery.json")
        try await FileDeliveryStore(url: url).save(snapshot())
        XCTAssertEqual(try mode(leaf), 0o700)
        XCTAssertEqual(try mode(parent), 0o700)
        XCTAssertEqual(try mode(url), 0o600)
    }

    func testExistingDirectoryKeepsItsMode() async throws {
        let dir = try tempDir()
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        try await FileDeliveryStore(url: dir.appendingPathComponent("delivery.json")).save(snapshot())
        XCTAssertEqual(try mode(dir), 0o755, "only directories the store creates are its to set")
    }

    // MARK: Quarantine

    func testQuarantinedFilesAreOwnerOnlyAndOnlyTheNewestAreKept() async throws {
        let dir = try tempDir()
        let url = dir.appendingPathComponent("delivery.json")
        let clock = ManualClock(startMs: 100)
        let store = FileDeliveryStore(url: url, clock: clock)
        for round in 1...5 {
            try Data("garbage \(round)".utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
            let loaded = try await store.load()
            XCTAssertNil(loaded)
            await clock.advance(byMs: 1)
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        XCTAssertEqual(FileDeliveryStore.keptCorruptFiles, 3)
        XCTAssertEqual(names, ["delivery.json.corrupt-102", "delivery.json.corrupt-103", "delivery.json.corrupt-104"])
        for (name, round) in zip(names, 3...5) {
            let file = dir.appendingPathComponent(name)
            XCTAssertEqual(try mode(file), 0o600, name)
            XCTAssertEqual(try Data(contentsOf: file), Data("garbage \(round)".utf8))
        }
    }

    func testQuarantineInTheSameMillisecondKeepsBothFiles() async throws {
        let dir = try tempDir()
        let url = dir.appendingPathComponent("delivery.json")
        let store = FileDeliveryStore(url: url, clock: ManualClock(startMs: 7))
        for round in 1...2 {
            try Data("bad \(round)".utf8).write(to: url)
            let loaded = try await store.load()
            XCTAssertNil(loaded)
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        XCTAssertEqual(names, ["delivery.json.corrupt-7", "delivery.json.corrupt-7-1"])
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent(names[1])), Data("bad 2".utf8))
    }

    func testQuarantinePruningLeavesUnrelatedFilesAlone() async throws {
        let dir = try tempDir()
        let url = dir.appendingPathComponent("delivery.json")
        for other in ["notes.txt", "delivery.json.corrupt-old", "other.json.corrupt-1"] {
            try Data("keep".utf8).write(to: dir.appendingPathComponent(other))
        }
        let store = FileDeliveryStore(url: url, clock: ManualClock(startMs: 1))
        for _ in 1...4 {
            try Data("x".utf8).write(to: url)
            _ = try await store.load()
        }
        let names = Set(try FileManager.default.contentsOfDirectory(atPath: dir.path))
        XCTAssertTrue(names.isSuperset(of: ["notes.txt", "delivery.json.corrupt-old", "other.json.corrupt-1"]))
        XCTAssertEqual(names.filter { $0.hasPrefix("delivery.json.corrupt-1") }.count, 3)
    }

    // MARK: Out-of-range stored values

    /// A valid snapshot's JSON with one field of its first record (or receipt) replaced.
    private func snapshotJSON(_ section: String, _ field: String, _ value: Any) throws -> Data {
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot())) as? [String: Any])
        var list = try XCTUnwrap(root[section] as? [[String: Any]])
        list[0][field] = value
        root[section] = list
        return try JSONSerialization.data(withJSONObject: root)
    }

    private static let extremes: [(section: String, field: String, value: Any)] = {
        var cases: [(String, String, Any)] = []
        for field in ["sentAtMs", "updatedAtMs", "nextAttemptAtMs"] {
            for v in [Int64.min, -1, Int64.max, DeliverySnapshot.maxStoredMs] { cases.append(("outbound", field, NSNumber(value: v))) }
        }
        for field in ["firstArrivedAtMs", "lastArrivedAtMs"] {
            for v in [Int64.min, -1, Int64.max, DeliverySnapshot.maxStoredMs] { cases.append(("pendingReceipts", field, NSNumber(value: v))) }
        }
        for field in ["attempts", "rejectCount"] {
            for v in [Int.min, -1, DeliverySnapshot.maxStoredCount + 1, Int.max] { cases.append(("outbound", field, NSNumber(value: v))) }
        }
        // Not even an Int64: the decoder itself rejects it.
        cases.append(("outbound", "sentAtMs", NSNumber(value: 1e30)))
        return cases
    }()

    func testOutOfRangeValuesAreQuarantinedNotTrusted() async throws {
        XCTAssertEqual(DeliverySnapshot.maxStoredMs, 9_007_199_254_740_992)
        // The mutation itself is sound: an in-range value in the same place decodes.
        for c in Self.extremes {
            let fine = try snapshotJSON(c.section, c.field, NSNumber(value: 2))
            XCTAssertNoThrow(try JSONDecoder().decode(DeliverySnapshot.self, from: fine), "\(c.section).\(c.field)")
        }
        for (i, c) in Self.extremes.enumerated() {
            let dir = try tempDir()
            let url = dir.appendingPathComponent("delivery.json")
            let bad = try snapshotJSON(c.section, c.field, c.value)
            try bad.write(to: url)
            let label = "\(c.section).\(c.field) = \(c.value)"
            let loaded = try await FileDeliveryStore(url: url, clock: ManualClock(startMs: Int64(i))).load()
            XCTAssertNil(loaded, label)
            let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            XCTAssertEqual(names, ["delivery.json.corrupt-\(i)"], label)
            XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("delivery.json.corrupt-\(i)")), bad, label)
        }
    }

    /// The engine on such a file starts empty: no trap on launch, so no crash loop.
    func testEngineStartsEmptyOnOutOfRangeValues() async throws {
        for c in Self.extremes {
            let dir = try tempDir()
            let url = dir.appendingPathComponent("delivery.json")
            try snapshotJSON(c.section, c.field, c.value).write(to: url)
            let h = DeliveryHarness(
                state: .ready(myNodeNum: DeliveryHarness.me), store: DeliveryStoreBox(file: FileDeliveryStore(url: url)))
            await h.startEngine()
            await h.settle()
            let outbound = await h.engine.outbound()
            XCTAssertTrue(outbound.isEmpty, "\(c.section).\(c.field)")
            await h.engine.stop()
        }
    }

    func testBoundaryValuesLoadAndTheEngineRunsOnThem() async throws {
        let top = DeliverySnapshot.maxStoredMs - 1
        var s = snapshot()
        s.outbound[0].sentAtMs = top
        s.outbound[0].updatedAtMs = top
        s.outbound[0].nextAttemptAtMs = top
        s.outbound[0].attempts = DeliverySnapshot.maxStoredCount
        s.outbound[0].rejectCount = DeliverySnapshot.maxStoredCount
        s.outbound.append(OutboundMessage(
            msgId: 6, text: "zero", sentAtMs: 0, attempts: 0, nextAttemptAtMs: 0, updatedAtMs: 0,
            nonce: DeliveryNonces.nonce(forMsgId: 6)))
        s.pendingReceipts = [
            PendingReceipt(fromNode: 9, msgId: 77, firstArrivedAtMs: top, lastArrivedAtMs: top),
            PendingReceipt(fromNode: 9, msgId: 78, firstArrivedAtMs: 0, lastArrivedAtMs: 0),
        ]
        let dir = try tempDir()
        let url = dir.appendingPathComponent("delivery.json")
        try JSONEncoder().encode(s).write(to: url)
        let loaded = try await FileDeliveryStore(url: url).load()
        XCTAssertEqual(loaded, s)

        // Every loop, deadline and housekeeping pass runs over these values without trapping.
        let h = DeliveryHarness(
            state: .ready(myNodeNum: DeliveryHarness.me), store: DeliveryStoreBox(file: FileDeliveryStore(url: url)))
        await h.startEngine()
        await h.settle()
        await h.advance(25 * 3_600_000)
        await h.settle()
        let resumed = await h.engine.message(msgId: 5)
        XCTAssertEqual(resumed?.text, "secret plans")
        await h.engine.stop()
        let onDisk = try await FileDeliveryStore(url: url).load()
        XCTAssertNotNil(onDisk, "still a valid snapshot after the engine rewrote it")
    }

    // MARK: Version

    /// `"version":N` in a saved file, which an older build reads to decide whether it understands it.
    func testASavedFileIsVersionFiveSoAnOlderBuildQuarantinesItInsteadOfResealing() async throws {
        let dir = try tempDir()
        let url = dir.appendingPathComponent("delivery.json")
        try await FileDeliveryStore(url: url).save(snapshot())
        let raw = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(raw.contains("\"version\":5"), raw)
        XCTAssertEqual(DeliverySnapshot.currentVersion, 5)
    }

    func testVersionsOneToFiveLoadAndVersionSixIsQuarantined() async throws {
        for (version, loads) in [(1, true), (2, true), (3, true), (4, true), (5, true), (6, false), (0, false)] {
            let dir = try tempDir()
            let url = dir.appendingPathComponent("delivery.json")
            var root = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot())) as? [String: Any])
            root["version"] = version
            try JSONSerialization.data(withJSONObject: root).write(to: url)
            let loaded = try await FileDeliveryStore(url: url, clock: ManualClock(startMs: 5)).load()
            XCTAssertEqual(loaded != nil, loads, "version \(version)")
            let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            XCTAssertEqual(names, loads ? ["delivery.json"] : ["delivery.json.corrupt-5"], "version \(version)")
        }
    }

    // MARK: Stage and recipient times

    func testOutOfRangeStageAndRecipientTimesAreQuarantinedToo() async throws {
        let bad: [Int64] = [Int64.min, -1, Int64.max, DeliverySnapshot.maxStoredMs]
        var cases: [(String, (inout OutboundMessage, Int64) -> Void)] = [
            ("handedAtMs", { $0.handedAtMs = $1 }), ("heardAtMs", { $0.heardAtMs = $1 }),
            ("deliveredAtMs", { $0.recipients = [RecipientStatus(node: 7, deliveredAtMs: $1)] }),
            ("readAtMs", { $0.recipients = [RecipientStatus(node: 7, deliveredAtMs: 1, readAtMs: $1)] }),
        ]
        cases.append(("second recipient", { $0.recipients = [RecipientStatus(node: 6, deliveredAtMs: 1), RecipientStatus(node: 7, readAtMs: $1)] }))
        for (name, mutate) in cases {
            // In range: loads.
            var fine = snapshot()
            mutate(&fine.outbound[0], DeliverySnapshot.maxStoredMs - 1)
            let okDir = try tempDir()
            let okURL = okDir.appendingPathComponent("delivery.json")
            try JSONEncoder().encode(fine).write(to: okURL)
            let ok = try await FileDeliveryStore(url: okURL).load()
            XCTAssertNotNil(ok, name)
            for (i, value) in bad.enumerated() {
                var s = snapshot()
                mutate(&s.outbound[0], value)
                let dir = try tempDir()
                let url = dir.appendingPathComponent("delivery.json")
                try JSONEncoder().encode(s).write(to: url)
                let loaded = try await FileDeliveryStore(url: url, clock: ManualClock(startMs: Int64(i))).load()
                XCTAssertNil(loaded, "\(name) = \(value)")
                let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
                XCTAssertEqual(names, ["delivery.json.corrupt-\(i)"], "\(name) = \(value)")
            }
        }
    }

    // MARK: Stored replay window that fails to decode

    /// The rest of a hand-written snapshot, with `window` as the `replayWindow` value.
    private func snapshotJSON(window: String) -> String {
        let nonce = DeliveryNonces.nonce(forMsgId: 5).base64EncodedString()
        return """
            {"version":1,
             "outbound":[{"msgId":5,"text":"kept","sentAtMs":1000,"state":"queued","attempts":1,
                          "nextAttemptAtMs":21000,"deliveredTo":[],"updatedAtMs":1000,"nonce":"\(nonce)",
                          "sealedFromNode":\(DeliveryHarness.me),"rejectCount":0}],
             "pendingReceipts":[{"fromNode":9,"msgId":77,"firstArrivedAtMs":10,"lastArrivedAtMs":20}],
             "replayWindow":\(window)}
            """
    }

    private func assertKeepsEverythingButTheWindow(_ snapshot: DeliverySnapshot?, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(snapshot?.outbound.map(\.msgId), [5], file: file, line: line)
        XCTAssertEqual(snapshot?.outbound.first?.text, "kept", file: file, line: line)
        XCTAssertEqual(snapshot?.pendingReceipts, [PendingReceipt(fromNode: 9, msgId: 77, firstArrivedAtMs: 10, lastArrivedAtMs: 20)],
                       file: file, line: line)
        XCTAssertEqual(snapshot?.replayWindow, ReplayWindow(), "replaced by an empty default window", file: file, line: line)
    }

    func testValidWindowStillDecodes() throws {
        let window = #"{"capacity":2,"nextSeq":1,"entries":[{"fromNode":1,"msgId":1,"sentAtMs":1,"seq":0}]}"#
        let decoded = try JSONDecoder().decode(DeliverySnapshot.self, from: Data(snapshotJSON(window: window).utf8))
        XCTAssertEqual(decoded.replayWindow.count, 1)
        XCTAssertEqual(decoded.replayWindow.capacity, 2)
    }

    /// Structurally broken window: discarded, the rest kept (independent of `ReplayWindow`'s own checks).
    func testUndecodableWindowIsReplacedAndTheRestIsKept() throws {
        for window in [#""garbage""#, "null", #"{"capacity":"x"}"#, #"{"capacity":4,"nextSeq":0,"entries":[{"fromNode":1}]}"#] {
            let decoded = try JSONDecoder().decode(DeliverySnapshot.self, from: Data(snapshotJSON(window: window).utf8))
            assertKeepsEverythingButTheWindow(decoded)
        }
    }

    /// Spec 9: a window that decodes but fails validation (too many entries, duplicate
    /// pairs, non-positive capacity) is discarded too. Needs `ReplayWindow`'s decoder to
    /// throw on such data.
    func testWindowFailingValidationIsReplacedAndTheRestIsKept() throws {
        let e = { (msgId: Int, seq: Int) in #"{"fromNode":1,"msgId":\#(msgId),"sentAtMs":1,"seq":\#(seq)}"# }
        let invalid = [
            "over capacity": #"{"capacity":2,"nextSeq":3,"entries":[\#(e(1, 0)),\#(e(2, 1)),\#(e(3, 2))]}"#,
            "duplicate pair": #"{"capacity":4,"nextSeq":2,"entries":[\#(e(1, 0)),\#(e(1, 1))]}"#,
            "zero capacity": #"{"capacity":0,"nextSeq":0,"entries":[]}"#,
            "negative capacity": #"{"capacity":-1,"nextSeq":0,"entries":[]}"#,
        ]
        for (name, window) in invalid.sorted(by: { $0.key < $1.key }) {
            let decoded = try? JSONDecoder().decode(DeliverySnapshot.self, from: Data(snapshotJSON(window: window).utf8))
            XCTAssertNotNil(decoded, name)
            XCTAssertEqual(decoded?.replayWindow, ReplayWindow(), name)
            XCTAssertEqual(decoded?.outbound.map(\.msgId), [5], name)
            XCTAssertEqual(decoded?.pendingReceipts.count, 1, name)
        }
    }

    /// Through the file store: the file is not quarantined, the engine resumes the queue.
    func testFileWithAnUndecodableWindowLoadsWithoutQuarantine() async throws {
        let dir = try tempDir()
        let url = dir.appendingPathComponent("delivery.json")
        try Data(snapshotJSON(window: #"{"capacity":"x"}"#).utf8).write(to: url)
        let store = FileDeliveryStore(url: url, clock: ManualClock(startMs: 1))
        let loaded = try await store.load()
        assertKeepsEverythingButTheWindow(loaded)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), ["delivery.json"])

        let h = DeliveryHarness(store: DeliveryStoreBox(file: FileDeliveryStore(url: url)))
        await h.startEngine()
        let resumed = await h.engine.message(msgId: 5)
        XCTAssertEqual(resumed?.text, "kept")
        await h.engine.stop()
        // The discarded window was rewritten as a valid empty one.
        let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        let window = raw?["replayWindow"] as? [String: Any]
        XCTAssertEqual(window?["capacity"] as? Int, 4096)
    }
}
