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

    // MARK: Replies and reads (P3-17)

    func testMarkReadReturnsTrueOnceAndFalseForUnknownOrAlreadyRead() {
        var s = AppState()
        s.record(text(1, 7))
        s.record(text(2, 7))
        XCTAssertFalse(s.incoming[0].readAtMs != nil)
        XCTAssertTrue(s.markRead(fromNode: 1, msgId: 7, atMs: 4_000))
        XCTAssertEqual(s.incoming[0].readAtMs, 4_000)
        XCTAssertNil(s.incoming[1].readAtMs, "the same msgId from another node is another text")
        XCTAssertFalse(s.markRead(fromNode: 1, msgId: 7, atMs: 9_000), "already read")
        XCTAssertEqual(s.incoming[0].readAtMs, 4_000, "the first read time stays")
        XCTAssertFalse(s.markRead(fromNode: 3, msgId: 7, atMs: 1), "unknown")
        XCTAssertFalse(s.markRead(fromNode: 1, msgId: 8, atMs: 1), "unknown")
    }

    func testRecordKeepsTheReplyReferenceAndReadTimeSurvivesAFileRoundTrip() throws {
        var s = AppState()
        let ref = Receipt(fromNode: 0xAB, msgId: UInt64.max)
        s.record(IncomingText(
            fromNode: 1, msgId: 2, text: "re", sentAtMs: 3, receivedAtMs: 4, hopsAway: 1, replyTo: ref))
        s.markRead(fromNode: 1, msgId: 2, atMs: 5)
        let back = try JSONDecoder().decode(AppState.self, from: JSONEncoder().encode(s))
        XCTAssertEqual(back.incoming.first?.replyTo, ref)
        XCTAssertEqual(back.incoming.first?.readAtMs, 5)
        XCTAssertEqual(back, { var e = s; e.simulated = false; return e }())
    }

    func testAStateFileWrittenBeforeRepliesAndReadsStillLoadsAsUnread() throws {
        // What the app wrote before: no replyTo and no readAtMs on a stored text.
        let json = Data("""
        {"version":1,"crewName":"Crew","crewKeyId":3735928559,"locationPreference":"node","incoming":[
        {"fromNode":10,"msgId":18446744073709551615,"text":"hello","sentAtMs":1700000000000,"receivedAtMs":1700000001000,"hopsAway":2},
        {"fromNode":11,"msgId":6,"text":"no hops","sentAtMs":1700000000500,"receivedAtMs":1700000001500}]}
        """.utf8)
        let s = try JSONDecoder().decode(AppState.self, from: json)
        XCTAssertEqual(s.incoming.count, 2)
        XCTAssertEqual(s.incoming[0].msgId, UInt64.max)
        XCTAssertEqual(s.incoming[0].hopsAway, 2)
        XCTAssertNil(s.incoming[0].replyTo)
        XCTAssertNil(s.incoming[0].readAtMs)
        XCTAssertNil(s.incoming[1].replyTo)
        var mutable = s
        XCTAssertTrue(mutable.markRead(fromNode: 10, msgId: UInt64.max, atMs: 5), "an old text can be read")
    }

    func testAReadTimeOutOfRangeMakesTheFileCorrupt() {
        let json = Data("""
        {"version":1,"locationPreference":"node","incoming":[
        {"fromNode":1,"msgId":2,"text":"x","sentAtMs":1,"receivedAtMs":1,"readAtMs":-5}]}
        """.utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(AppState.self, from: json))
    }

    // MARK: Read receipts switch and known members (P3-17 follow-up)

    func testNewFieldsDefaultToReadReceiptsOnAndNoMembers() {
        let s = AppState()
        XCTAssertTrue(s.sendReadReceipts)
        XCTAssertEqual(s.memberLastHeard, [:])
    }

    func testAStateFileWrittenBeforeTheSwitchAndMembersLoadsWithDefaults() throws {
        let json = Data(#"{"version":1,"crewName":"Crew","locationPreference":"node","incoming":[]}"#.utf8)
        let s = try JSONDecoder().decode(AppState.self, from: json)
        XCTAssertTrue(s.sendReadReceipts)
        XCTAssertEqual(s.memberLastHeard, [:])
    }

    func testTheSwitchAndTheMembersSurviveAFileRoundTrip() throws {
        var s = AppState(crewName: "C", sendReadReceipts: false)
        XCTAssertTrue(s.recordMember(node: 0xFFFF_FFFF, atMs: 1_700_000_000_000))
        XCTAssertTrue(s.recordMember(node: 7, atMs: 5))
        let back = try JSONDecoder().decode(AppState.self, from: JSONEncoder().encode(s))
        XCTAssertFalse(back.sendReadReceipts)
        XCTAssertEqual(back.memberLastHeard, [0xFFFF_FFFF: 1_700_000_000_000, 7: 5])
        XCTAssertEqual(back, s)
    }

    // MARK: Field-test mode

    func testFieldTestModeIsOffByDefaultAndSurvivesARoundTrip() throws {
        XCTAssertFalse(AppState().fieldTestMode)
        let s = AppState(crewName: "C", fieldTestMode: true)
        let back = try JSONDecoder().decode(AppState.self, from: JSONEncoder().encode(s))
        XCTAssertTrue(back.fieldTestMode)
        XCTAssertEqual(back, s)
        XCTAssertEqual(AppState.currentVersion, 1, "no version bump: an older file must still load")
    }

    func testAFileWithoutTheFieldTestKeyLoadsWithItOff() throws {
        let json = Data(#"{"version":1,"crewName":"Crew","locationPreference":"node","incoming":[],"sendReadReceipts":true}"#.utf8)
        XCTAssertFalse(try JSONDecoder().decode(AppState.self, from: json).fieldTestMode)
    }

    func testLeavingACrewTurnsFieldTestModeOffAndKeepsTheRest() {
        var s = AppState(
            crewName: "C", crewKeyId: 9, pairedPeripheralId: "P", pairedNodeName: "N", pairedNodeNum: 5,
            displayName: "Me", locationPreference: .phone, sendReadReceipts: false,
            memberLastHeard: [7: 1_000], fieldTestMode: true)
        s.record(text(1, 1))
        let left = s.leavingCrew()
        XCTAssertFalse(left.fieldTestMode)
        XCTAssertNil(left.pairing.crewName)
        XCTAssertNil(left.pairing.crewKeyId)
        XCTAssertTrue(left.incoming.isEmpty)
        XCTAssertEqual(left.memberLastHeard, [:])
        XCTAssertEqual(left.pairing.pairedPeripheralId, "P")
        XCTAssertEqual(left.pairing.pairedNodeNum, 5)
        XCTAssertEqual(left.locationPreference, .phone)
        XCTAssertFalse(left.sendReadReceipts)
        XCTAssertFalse(s.leavingCrew(clearIncoming: false).fieldTestMode)
        XCTAssertEqual(s.leavingCrew(clearIncoming: false).incoming.count, 1)
    }

    func testRecordMemberKeepsTheLatestTimeAndSaysWhetherAnythingChanged() {
        var s = AppState()
        XCTAssertTrue(s.recordMember(node: 5, atMs: 1_000))
        XCTAssertFalse(s.recordMember(node: 5, atMs: 1_000), "same time")
        XCTAssertFalse(s.recordMember(node: 5, atMs: 900), "older time")
        XCTAssertEqual(s.memberLastHeard[5], 1_000)
        XCTAssertTrue(s.recordMember(node: 5, atMs: 2_000))
        XCTAssertEqual(s.memberLastHeard, [5: 2_000])
        // Nothing sensible to record: node 0, or a time outside what a file may hold.
        XCTAssertFalse(s.recordMember(node: 0, atMs: 3_000))
        XCTAssertFalse(s.recordMember(node: 6, atMs: -1))
        XCTAssertFalse(s.recordMember(node: 6, atMs: DeliverySnapshot.maxStoredMs))
        XCTAssertEqual(s.memberLastHeard, [5: 2_000])
    }

    func testOnlyTheMostRecentSixtyFourMembersAreKept() {
        var s = AppState()
        for i in 1...70 { XCTAssertTrue(s.recordMember(node: UInt32(i), atMs: Int64(i) * 100)) }
        XCTAssertEqual(s.memberLastHeard.count, AppState.maxKnownMembers)
        XCTAssertEqual(AppState.maxKnownMembers, 64)
        XCTAssertNil(s.memberLastHeard[6], "the oldest were dropped")
        XCTAssertEqual(s.memberLastHeard[7], 700)
        XCTAssertEqual(s.memberLastHeard[70], 7_000)
        // A node older than all 64 kept ones is not worth a place.
        XCTAssertFalse(s.recordMember(node: 99, atMs: 1))
        XCTAssertNil(s.memberLastHeard[99])
        // A newer one pushes the oldest kept one out.
        XCTAssertTrue(s.recordMember(node: 99, atMs: 9_000))
        XCTAssertNil(s.memberLastHeard[7])
        XCTAssertEqual(s.memberLastHeard.count, 64)
    }

    func testDecodeCapsAndRangeChecksTheMembers() throws {
        let many = Dictionary(uniqueKeysWithValues: (1...80).map { (String($0), $0 * 10) })
        let json = try JSONSerialization.data(withJSONObject: [
            "version": 1, "locationPreference": "node", "incoming": [], "memberLastHeard": many,
        ])
        let s = try JSONDecoder().decode(AppState.self, from: json)
        XCTAssertEqual(s.memberLastHeard.count, 64)
        XCTAssertEqual(s.memberLastHeard[80], 800)
        XCTAssertNil(s.memberLastHeard[1])
        for bad in [#"{"5":-1}"#, #"{"5":9007199254740992}"#, #"{"x":5}"#, #"{"0":5}"#, #"{"4294967296":5}"#] {
            let text = Data(#"{"version":1,"locationPreference":"node","incoming":[],"memberLastHeard":\#(bad)}"#.utf8)
            XCTAssertThrowsError(try JSONDecoder().decode(AppState.self, from: text), bad)
        }
    }

    // MARK: Stores

    func testInMemoryStoreRoundTrip() async throws {
        let store = InMemoryAppStateStore()
        let none = try await store.load()
        XCTAssertNil(none)
        try await store.save(AppState(crewName: "C"))
        let loaded = try await store.load()
        XCTAssertEqual(loaded?.pairing.crewName, "C")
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
        XCTAssertEqual(loaded?.pairing.crewName, "keep")
    }

    /// A file as the shipped app wrote it (sorted keys, no newer fields) still loads from disk.
    func testAStateFileOnDiskFromTheShippedAppLoads() async throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"crewName":"Crew","incoming":[],"locationPreference":"node","version":1}"#.utf8).write(to: url)
        let loaded = try await FileAppStateStore(url: url).load()
        XCTAssertEqual(loaded?.pairing.crewName, "Crew")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path), ["state.json"])
    }

    func testACorruptFileIsQuarantinedOwnerOnlyUnderTheClockTime() async throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("garbage".utf8).write(to: url)
        chmod(url.path, 0o644)
        let loaded = try await FileAppStateStore(url: url, clock: ManualClock(startMs: 42)).load()
        XCTAssertNil(loaded)
        let aside = url.deletingLastPathComponent().appendingPathComponent("state.json.corrupt-42")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path), ["state.json.corrupt-42"])
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: aside.path)[.posixPermissions] as? Int, 0o600)
    }

    /// `save` re-reads the stored version: a newer build that wrote the file after `load` is not overwritten.
    func testSaveRechecksTheVersionAfterALoad() async throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = FileAppStateStore(url: url)
        try await store.save(AppState(crewName: "C"))
        let loaded = try await store.load()
        XCTAssertEqual(loaded?.pairing.crewName, "C")
        let newer = Data(#"{"version":3}"#.utf8)
        try newer.write(to: url)
        do {
            try await store.save(AppState(crewName: "D"))
            XCTFail("expected newerVersion")
        } catch { XCTAssertEqual(error as? AppStateError, .newerVersion(3)) }
        XCTAssertEqual(try Data(contentsOf: url), newer)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path), ["state.json"])
    }
}
