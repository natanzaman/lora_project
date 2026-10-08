import XCTest
@testable import MeshKit

final class AppStateTests: XCTestCase {
    private func text(_ node: UInt32 = 1, _ id: UInt64, at ms: Int64 = 1_000) -> IncomingText {
        IncomingText(fromNode: node, msgId: id, text: "t\(id)", sentAtMs: ms, receivedAtMs: ms + 5, hopsAway: 1)
    }

    private func tempURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("appstate-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("state.json")
    }

    func testDefaults() {
        let s = AppState()
        XCTAssertEqual(s.version, 1)
        XCTAssertEqual(s.locationPreference, .node)
        XCTAssertFalse(s.simulated)
        XCTAssertTrue(s.incoming.isEmpty)
    }

    func testRecordRejectsDuplicatesPerSenderAndId() {
        var s = AppState()
        XCTAssertTrue(s.record(text(1, 7)))
        XCTAssertFalse(s.record(text(1, 7, at: 9_000)))
        XCTAssertTrue(s.record(text(2, 7)), "the same msgId from another node is another text")
        XCTAssertEqual(s.incoming.count, 2)
        XCTAssertEqual(s.incoming[0].sentAtMs, 1_000, "the first copy stays")
    }

    func testRecordKeepsTheNewest200() {
        var s = AppState()
        for i in 1...(AppState.maxIncoming + 5) { XCTAssertTrue(s.record(text(1, UInt64(i)))) }
        XCTAssertEqual(s.incoming.count, 200)
        XCTAssertEqual(s.incoming.first?.msgId, 6)
        XCTAssertEqual(s.incoming.last?.msgId, 205)
    }

    func testCodableRoundTripDropsSimulatedAndKeepsLargeIds() throws {
        var s = AppState(
            crewName: "Crew", crewKeyId: 0xDEAD_BEEF, pairedPeripheralId: "ID", pairedNodeName: "N",
            pairedNodeNum: 0xFFFF_FFFF, displayName: "Me", locationPreference: .phone, simulated: true)
        s.record(text(0xFFFF_FFFF, UInt64.max))
        let data = try JSONEncoder().encode(s)
        let json = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(json.contains("simulated"))
        let back = try JSONDecoder().decode(AppState.self, from: data)
        var expected = s
        expected.simulated = false
        XCTAssertEqual(back, expected)
        XCTAssertEqual(back.incoming.first?.msgId, UInt64.max)
    }

    func testStateHoldsNoKeyOrPinField() throws {
        let json = String(decoding: try JSONEncoder().encode(AppState(crewName: "C", crewKeyId: 1)), as: UTF8.self)
        for word in ["pin", "Pin", "psk", "secret", "\"key\""] { XCTAssertFalse(json.contains(word), word) }
    }

    func testUnknownVersionsAreRejected() throws {
        for v in [0, 2, 99, -1] {
            let json = Data(#"{"version":\#(v),"locationPreference":"node","incoming":[]}"#.utf8)
            XCTAssertThrowsError(try JSONDecoder().decode(AppState.self, from: json), "v\(v)")
        }
    }

    func testDecodeCapsAnOverlongIncomingList() throws {
        let many = (1...250).map { StoredIncomingText(fromNode: 1, msgId: UInt64($0), text: "x", sentAtMs: 1, receivedAtMs: 1) }
        let json = try JSONSerialization.data(withJSONObject: [
            "version": 1, "locationPreference": "node",
            "incoming": try JSONSerialization.jsonObject(with: JSONEncoder().encode(many)),
        ])
        let s = try JSONDecoder().decode(AppState.self, from: json)
        XCTAssertEqual(s.incoming.count, 200)
        XCTAssertEqual(s.incoming.last?.msgId, 250)
    }

    // MARK: Stores

    func testInMemoryStoreRoundTrip() async throws {
        let store = InMemoryAppStateStore()
        let none = try await store.load()
        XCTAssertNil(none)
        try await store.save(AppState(crewName: "C"))
        let loaded = try await store.load()
        XCTAssertEqual(loaded?.crewName, "C")
    }

    func testFileStoreRoundTripIsOwnerOnly() async throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = FileAppStateStore(url: url)
        let none = try await store.load()
        XCTAssertNil(none)
        var s = AppState(crewName: "C", displayName: "Me")
        s.record(text(1, 5))
        try await store.save(s)
        let loaded = try await store.load()
        XCTAssertEqual(loaded, s)
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
        XCTAssertEqual(leftovers, ["state.json"])
    }

    func testCorruptFileIsMovedAsideAndOnlyThreeAreKept() async throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let clock = ManualClock()
        let store = FileAppStateStore(url: url, clock: clock)
        try await store.save(AppState())
        for i in 0..<5 {
            try Data("garbage \(i)".utf8).write(to: url)
            let loaded = try await store.load()
            XCTAssertNil(loaded)
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
            await clock.advance(byMs: 10)
            try await store.save(AppState(crewName: "after \(i)"))
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
        XCTAssertEqual(names.filter { $0.contains(".corrupt-") }.count, FileAppStateStore.keptCorruptFiles)
        let kept = try Data(contentsOf: url.deletingLastPathComponent()
            .appendingPathComponent(names.filter { $0.contains(".corrupt-") }.sorted().last!))
        XCTAssertEqual(String(decoding: kept, as: UTF8.self), "garbage 4")
    }

    func testNewerVersionIsNeitherMovedNorOverwritten() async throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let newer = Data(#"{"version":2,"future":true}"#.utf8)
        try newer.write(to: url)
        let store = FileAppStateStore(url: url)
        do {
            _ = try await store.load()
            XCTFail("expected newerVersion")
        } catch { XCTAssertEqual(error as? AppStateError, .newerVersion(2)) }
        do {
            try await store.save(AppState())
            XCTFail("expected newerVersion")
        } catch { XCTAssertEqual(error as? AppStateError, .newerVersion(2)) }
        XCTAssertEqual(try Data(contentsOf: url), newer)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path), ["state.json"])
    }

    func testUnreadableFileThrowsAndIsKept() async throws {
        let url = tempURL()
        defer {
            chmod(url.path, 0o600)
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        }
        let store = FileAppStateStore(url: url)
        try await store.save(AppState(crewName: "keep"))
        chmod(url.path, 0)
        if getuid() == 0 { return }
        do {
            _ = try await store.load()
            XCTFail("expected a read error")
        } catch { XCTAssertNil(error as? AppStateError) }
        chmod(url.path, 0o600)
        let loaded = try await store.load()
        XCTAssertEqual(loaded?.crewName, "keep")
    }
}
