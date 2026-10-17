import XCTest
@testable import MeshKit

/// `PairingState` reads and writes the same `app-state.json` as the demo's `AppState`; these pin
/// that neither drifts from the bytes the shipped apps wrote.
final class PairingStateTests: XCTestCase {
    private let fixture = Data(PairingStateFixtures.fullAppStateJSON.utf8)

    // MARK: (b) AppState keeps its file

    /// Written and green before `AppState` embedded `PairingState`; must stay green after.
    func testAppStateDecodesTheFixtureToTodaysValuesAndReencodesItByteIdentical() throws {
        let decoded = try JSONDecoder().decode(AppState.self, from: fixture)
        XCTAssertEqual(decoded, PairingStateFixtures.fullAppState())
        XCTAssertEqual(decoded.pairing.crewName, "Fixture Crew")
        XCTAssertEqual(decoded.pairing.crewKeyId, 3_735_928_559)
        XCTAssertEqual(decoded.pairing.pairedPeripheralId, "00000000-0000-4000-8000-00000000F00D")
        XCTAssertEqual(decoded.pairing.pairedNodeName, "Fake Node")
        XCTAssertEqual(decoded.pairing.pairedNodeNum, 4_027_448_014)
        XCTAssertEqual(decoded.displayName, "Tester")
        XCTAssertEqual(decoded.locationPreference, .phone)
        XCTAssertEqual(decoded.incoming.count, 2)
        XCTAssertFalse(decoded.sendReadReceipts)
        XCTAssertEqual(decoded.memberLastHeard.count, 2)
        XCTAssertTrue(decoded.fieldTestMode)
        XCTAssertEqual(
            String(decoding: try PairingStateFixtures.sortedJSON(decoded), as: UTF8.self),
            PairingStateFixtures.fullAppStateJSON)
        XCTAssertEqual(
            String(decoding: try PairingStateFixtures.sortedJSON(PairingStateFixtures.fullAppState()), as: UTF8.self),
            PairingStateFixtures.fullAppStateJSON)
    }

    func testFileAppStateStoreRewritesTheFixtureByteIdentical() async throws {
        let url = try writeFixture()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = FileAppStateStore(url: url)
        let loaded = try await store.load()
        try await store.save(try XCTUnwrap(loaded))
        XCTAssertEqual(try Data(contentsOf: url), fixture)
    }

    func testAppStateEmbedsThePairingAndTheOldNamesForwardToIt() throws {
        let pairing = PairingState(
            crewName: "C", crewKeyId: 7, pairedPeripheralId: "P", pairedNodeName: "N", pairedNodeNum: 9)
        var state = AppState(pairing: pairing, displayName: "Me", fieldTestMode: true)
        XCTAssertEqual(state.pairing, pairing)
        XCTAssertEqual(state, AppState(
            crewName: "C", crewKeyId: 7, pairedPeripheralId: "P", pairedNodeName: "N", pairedNodeNum: 9,
            displayName: "Me", fieldTestMode: true))
        state.pairing.crewName = "D"
        state.pairing.pairedNodeNum = nil
        XCTAssertEqual(state.pairing.crewName, "D")
        XCTAssertNil(state.pairing.pairedNodeNum)
        state.pairing.pairedNodeName = "M"
        XCTAssertEqual(state.pairing.pairedNodeName, "M")
        let left = state.leavingCrew()
        XCTAssertEqual(left.pairing, PairingState(pairedPeripheralId: "P", pairedNodeName: "M"))
        XCTAssertFalse(left.fieldTestMode)
        XCTAssertEqual(left.displayName, "Me")
    }

    // MARK: PairingState coding

    /// Both write the same `app-state.json`: a version bump in one must be a bump in the other.
    func testPairingStateAndAppStateShareOneVersionLine() {
        XCTAssertEqual(PairingState.currentVersion, AppState.currentVersion)
    }

    func testPairingStateEncodesTheVersionAndOnlyTheKeysItHas() throws {
        XCTAssertEqual(
            String(decoding: try PairingStateFixtures.sortedJSON(PairingState()), as: UTF8.self), #"{"version":1}"#)
        XCTAssertEqual(
            String(decoding: try PairingStateFixtures.sortedJSON(PairingState(crewName: "C", pairedNodeNum: 5)), as: UTF8.self),
            #"{"crewName":"C","pairedNodeNum":5,"version":1}"#)
    }

    func testPairingStateDecodesTheFixtureAndIgnoresTheDemoKeys() throws {
        let decoded = try JSONDecoder().decode(PairingState.self, from: fixture)
        XCTAssertEqual(decoded, Self.fixturePairing)
    }

    func testPairingStateRejectsAVersionItDoesNotKnow() {
        for json in [#"{"version":0}"#, #"{"version":2}"#, #"{"version":-1,"crewName":"C"}"#, #"{"crewName":"C"}"#] {
            XCTAssertThrowsError(try JSONDecoder().decode(PairingState.self, from: Data(json.utf8)), json)
        }
    }

    // MARK: (a) FilePairingStateStore reads the demo's file

    func testFileStoreLoadsTheFiveFieldsFromTheFullAppStateFile() async throws {
        let url = try writeFixture()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let loaded = try await FilePairingStateStore(url: url).load()
        XCTAssertEqual(loaded, Self.fixturePairing)
        XCTAssertEqual(try Data(contentsOf: url), fixture, "a load never rewrites the file")
        XCTAssertEqual(try directoryNames(url), ["app-state.json"])
    }

    // MARK: (c) a lean save

    func testALeanSaveWritesTheVersionAndTheFiveKeysOnlyAndAppStateReadsItWithDemoDefaults() async throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = FilePairingStateStore(url: url)
        try await store.save(Self.fixturePairing)
        let bytes = try Data(contentsOf: url)
        XCTAssertEqual(
            String(decoding: bytes, as: UTF8.self),
            #"{"crewKeyId":3735928559,"crewName":"Fixture Crew","pairedNodeName":"Fake Node","pairedNodeNum":4027448014,"pairedPeripheralId":"00000000-0000-4000-8000-00000000F00D","version":1}"#)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int, 0o600)
        let loadedBack = try await store.load()
        XCTAssertEqual(loadedBack, Self.fixturePairing)

        let appLoaded = try await FileAppStateStore(url: url).load()
        let app = try XCTUnwrap(appLoaded)
        XCTAssertEqual(app, AppState(pairing: Self.fixturePairing))
        XCTAssertNil(app.displayName)
        XCTAssertEqual(app.locationPreference, .node)
        XCTAssertTrue(app.incoming.isEmpty)
        XCTAssertTrue(app.sendReadReceipts)
        XCTAssertTrue(app.memberLastHeard.isEmpty)
        XCTAssertFalse(app.fieldTestMode)
        XCTAssertEqual(try directoryNames(url), ["app-state.json"])
    }

    func testAnEmptyPairingIsSavedAsTheVersionLineOnly() async throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try await FilePairingStateStore(url: url).save(PairingState())
        XCTAssertEqual(String(decoding: try Data(contentsOf: url), as: UTF8.self), #"{"version":1}"#)
    }

    // MARK: (d) FileAppStateStore's policy

    func testNewerVersionIsNeitherMovedNorOverwritten() async throws {
        let newer = Data(#"{"version":2,"crewName":"future"}"#.utf8)
        let url = try write(newer)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = FilePairingStateStore(url: url)
        do {
            _ = try await store.load()
            XCTFail("expected newerVersion")
        } catch { XCTAssertEqual(error as? AppStateError, .newerVersion(2)) }
        do {
            try await store.save(PairingState(crewName: "C"))
            XCTFail("expected newerVersion")
        } catch { XCTAssertEqual(error as? AppStateError, .newerVersion(2)) }
        XCTAssertEqual(try Data(contentsOf: url), newer)
        XCTAssertEqual(try directoryNames(url), ["app-state.json"])
    }

    func testSaveRechecksTheVersionAfterALoad() async throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = FilePairingStateStore(url: url)
        try await store.save(PairingState(crewName: "C"))
        let loaded = try await store.load()
        XCTAssertEqual(loaded?.crewName, "C")
        let newer = Data(#"{"version":3}"#.utf8)
        try newer.write(to: url)
        do {
            try await store.save(PairingState(crewName: "D"))
            XCTFail("expected newerVersion")
        } catch { XCTAssertEqual(error as? AppStateError, .newerVersion(3)) }
        XCTAssertEqual(try Data(contentsOf: url), newer)
        XCTAssertEqual(try directoryNames(url), ["app-state.json"])
    }

    func testAnUndecodableFileIsQuarantinedOwnerOnlyAndLoadsNil() async throws {
        let url = try write(Data("garbage".utf8))
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        chmod(url.path, 0o644)
        let loaded = try await FilePairingStateStore(url: url, clock: ManualClock(startMs: 42)).load()
        XCTAssertNil(loaded)
        XCTAssertEqual(try directoryNames(url), ["app-state.json.corrupt-42"])
        let aside = url.deletingLastPathComponent().appendingPathComponent("app-state.json.corrupt-42")
        XCTAssertEqual(try Data(contentsOf: aside), Data("garbage".utf8))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: aside.path)[.posixPermissions] as? Int, 0o600)
    }

    /// A v1 file whose pairing keys have the wrong type, or that has no version, does not decode.
    func testAV1FileWithABadPairingKeyIsQuarantined() async throws {
        for (i, json) in [#"{"version":1,"crewKeyId":"x"}"#, #"{"crewName":"C"}"#, #"{"version":0}"#].enumerated() {
            let url = try write(Data(json.utf8))
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            let loaded = try await FilePairingStateStore(url: url, clock: ManualClock(startMs: Int64(7 + i))).load()
            XCTAssertNil(loaded, json)
            XCTAssertEqual(try directoryNames(url), ["app-state.json.corrupt-\(7 + i)"], json)
        }
    }

    func testUnreadableFileThrowsAndIsKept() async throws {
        let url = tempURL()
        defer {
            chmod(url.path, 0o600)
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        }
        let store = FilePairingStateStore(url: url)
        try await store.save(PairingState(crewName: "keep"))
        chmod(url.path, 0)
        if getuid() == 0 { return }
        do {
            _ = try await store.load()
            XCTFail("expected a read error")
        } catch { XCTAssertNil(error as? AppStateError) }
        do {
            try await store.save(PairingState(crewName: "other"))
            XCTFail("expected a read error")
        } catch { XCTAssertNil(error as? AppStateError) }
        chmod(url.path, 0o600)
        let loaded = try await store.load()
        XCTAssertEqual(loaded?.crewName, "keep")
        XCTAssertEqual(try directoryNames(url), ["app-state.json"])
    }

    func testTheVersionLineAloneLoadsEmpty() async throws {
        let url = try write(Data(#"{"version":1}"#.utf8))
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let loaded = try await FilePairingStateStore(url: url).load()
        XCTAssertEqual(loaded, PairingState())
        XCTAssertEqual(try directoryNames(url), ["app-state.json"])
    }

    func testAMissingFileLoadsNil() async throws {
        let loaded = try await FilePairingStateStore(url: tempURL()).load()
        XCTAssertNil(loaded)
    }

    func testFileStoreKeepsThreeQuarantinedFiles() async throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let clock = ManualClock()
        let store = FilePairingStateStore(url: url, clock: clock)
        try await store.save(PairingState())
        for i in 0..<5 {
            try Data("garbage \(i)".utf8).write(to: url)
            await clock.advance(byMs: 10)
            let loaded = try await store.load()
            XCTAssertNil(loaded)
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        }
        XCTAssertEqual(try directoryNames(url).filter { $0.contains(".corrupt-") }.count, FilePairingStateStore.keptCorruptFiles)
    }

    // MARK: Helpers

    private static let fixturePairing = PairingState(
        crewName: "Fixture Crew", crewKeyId: 3_735_928_559,
        pairedPeripheralId: "00000000-0000-4000-8000-00000000F00D",
        pairedNodeName: "Fake Node", pairedNodeNum: 4_027_448_014)

    private func tempURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("pairingstate-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("app-state.json")
    }

    private func write(_ data: Data) throws -> URL {
        let url = tempURL()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        return url
    }

    private func writeFixture() throws -> URL { try write(fixture) }

    private func directoryNames(_ url: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path).sorted()
    }
}
