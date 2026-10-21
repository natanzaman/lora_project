import XCTest
@testable import MeshKit

/// `FileDeliveryStore` on `AtomicJSONFile`: files written by earlier builds still load, the store's
/// own version policy (a newer file is quarantined, F40-4), read errors that must not quarantine,
/// and a failed save that leaves the old file and no temp file behind.
final class DeliveryFileStoreAtomicTests: XCTestCase {
    private var dirs: [URL] = []
    /// Paths a test made unwritable or unreadable; restored before cleanup.
    private var locked: [URL] = []

    override func tearDown() {
        for url in locked { chmod(url.path, 0o700) }
        locked = []
        for dir in dirs { try? FileManager.default.removeItem(at: dir) }
        dirs = []
        super.tearDown()
    }

    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("meshkit-filestore-atomic-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        dirs.append(dir)
        return dir
    }

    private func mode(_ url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return try XCTUnwrap(attributes[.posixPermissions] as? NSNumber).intValue & 0o777
    }

    private func names(_ dir: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
    }

    private func snapshot(attempts: Int = 1) -> DeliverySnapshot {
        DeliverySnapshot(
            outbound: [OutboundMessage(
                msgId: 5, text: "fake plans", sentAtMs: 1_000, attempts: attempts, nextAttemptAtMs: 21_000,
                updatedAtMs: 1_000, nonce: DeliveryNonces.nonce(forMsgId: 5), sealedFromNode: DeliveryHarness.me)],
            pendingReceipts: [PendingReceipt(fromNode: 9, msgId: 77, firstArrivedAtMs: 10, lastArrivedAtMs: 20)])
    }

    // MARK: Files from earlier builds

    /// What a build at `version` wrote, by hand: version 1 has no `replyTo`, `read` or `readPairs`;
    /// version 2 adds `replyTo` and read receipts; version 3 also `readPairs`; version 4
    /// replaces a record's `text` with `payload`; version 5 (current) adds the audience, the pending
    /// receipts' crew key id and the keyed window.
    private func handWritten(version: Int) -> Data {
        let nonce = DeliveryNonces.nonce(forMsgId: 5).base64EncodedString()
        let reply = version >= 2 ? #","replyTo":{"fromNode":9,"msgId":70}"# : ""
        let read = (version >= 2 ? #","read":true,"withReceipt":true"# : "")
            + (version >= 5 ? #","crewKeyId":7"# : "")
        let audience = version >= 5 ? #","audience":{"kind":"crew","keyId":7}"# : ""
        let readPairs = version >= 3 ? #","readPairs":[{"fromNode":9,"msgId":76}]"# : ""
        let body = version >= 4 ? #""payload":{"kind":"text","text":"kept"}"# : #""text":"kept""#
        return Data("""
            {"version":\(version),
             "outbound":[{"msgId":5,\(body),"sentAtMs":1000,"state":"queued","attempts":2,
                          "nextAttemptAtMs":21000,"deliveredTo":[],"updatedAtMs":1500,"nonce":"\(nonce)",
                          "sealedFromNode":\(DeliveryHarness.me),"rejectCount":0\(reply)\(audience)}],
             "pendingReceipts":[{"fromNode":9,"msgId":77,"firstArrivedAtMs":10,"lastArrivedAtMs":20\(read)}],
             "replayWindow":{"capacity":8,"nextSeq":2,"entries":[
                 {"fromNode":3,"msgId":40,"sentAtMs":900,"seq":0},{"fromNode":4,"msgId":41,"sentAtMs":950,"seq":1}]}
             \(readPairs)}
            """.utf8)
    }

    func testFilesFromEveryKnownVersionLoadWithQueueReceiptsAndWindowIntact() async throws {
        XCTAssertEqual(DeliverySnapshot.currentVersion, 5, "add the new version's file here")
        for version in 1...DeliverySnapshot.currentVersion {
            let dir = try tempDir()
            let url = dir.appendingPathComponent("delivery.json")
            let bytes = handWritten(version: version)
            try bytes.write(to: url)
            let label = "version \(version)"
            let loaded = try await FileDeliveryStore(url: url, clock: ManualClock(startMs: 5)).load()
            let s = try XCTUnwrap(loaded, label)
            XCTAssertEqual(s.version, version, label)
            XCTAssertEqual(s.outbound.count, 1, label)
            XCTAssertEqual(s.outbound.first?.msgId, 5, label)
            XCTAssertEqual(s.outbound.first?.text, "kept", label)
            XCTAssertEqual(s.outbound.first?.attempts, 2, label)
            XCTAssertEqual(s.outbound.first?.nextAttemptAtMs, 21_000, label)
            XCTAssertEqual(s.outbound.first?.updatedAtMs, 1_500, label)
            XCTAssertEqual(s.outbound.first?.nonce, DeliveryNonces.nonce(forMsgId: 5), label)
            XCTAssertEqual(s.outbound.first?.sealedFromNode, DeliveryHarness.me, label)
            XCTAssertEqual(s.outbound.first?.replyTo, version >= 2 ? Receipt(fromNode: 9, msgId: 70) : nil, label)
            XCTAssertEqual(s.pendingReceipts, [PendingReceipt(
                fromNode: 9, msgId: 77, firstArrivedAtMs: 10, lastArrivedAtMs: 20,
                read: version >= 2, withReceipt: version >= 2, crewKeyId: version >= 5 ? 7 : 0)], label)
            // Version 5 stores who a record was sealed for; older files have the placeholder.
            XCTAssertEqual(s.outbound.first?.audience, .crew(keyId: version >= 5 ? 7 : 0), label)
            XCTAssertEqual(s.replayWindow.capacity, 8, label)
            XCTAssertEqual(s.replayWindow.count, 2, label)
            XCTAssertNotEqual(s.replayWindow, ReplayWindow(), "the stored window, not the empty default: \(label)")
            XCTAssertEqual(s.readPairs, version >= 3 ? [Receipt(fromNode: 9, msgId: 76)] : [], label)
            // Loading is read-only: the file is neither rewritten nor moved.
            XCTAssertEqual(try names(dir), ["delivery.json"], label)
            XCTAssertEqual(try Data(contentsOf: url), bytes, label)
        }
    }

    // MARK: Version policy

    /// F40-4: unlike `AppStateStore`, which leaves a newer file in place, this store quarantines it.
    func testANewerVersionIsQuarantinedAndALaterSaveLeavesTheCopyAlone() async throws {
        let dir = try tempDir()
        let url = dir.appendingPathComponent("delivery.json")
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot())) as? [String: Any])

        // Control: the same round-tripped dictionary at the current version loads, so the
        // quarantine below comes from the version check, not from a decode failure.
        let controlDir = try tempDir()
        let controlURL = controlDir.appendingPathComponent("delivery.json")
        root["version"] = DeliverySnapshot.currentVersion
        try JSONSerialization.data(withJSONObject: root).write(to: controlURL)
        let control = try await FileDeliveryStore(url: controlURL, clock: ManualClock(startMs: 1)).load()
        XCTAssertNotNil(control)
        XCTAssertEqual(try names(controlDir), ["delivery.json"], "not quarantined")

        root["version"] = DeliverySnapshot.currentVersion + 1
        let newer = try JSONSerialization.data(withJSONObject: root)
        try newer.write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)

        let store = FileDeliveryStore(url: url, clock: ManualClock(startMs: 42))
        let loaded = try await store.load()
        XCTAssertNil(loaded)
        XCTAssertEqual(try names(dir), ["delivery.json.corrupt-42"])
        let aside = dir.appendingPathComponent("delivery.json.corrupt-42")
        XCTAssertEqual(try mode(aside), 0o600)
        XCTAssertEqual(try Data(contentsOf: aside), newer)

        try await store.save(snapshot(attempts: 7))
        XCTAssertEqual(try names(dir), ["delivery.json", "delivery.json.corrupt-42"])
        XCTAssertEqual(try Data(contentsOf: aside), newer, "the save does not touch the quarantined copy")
        XCTAssertEqual(try mode(url), 0o600)
        let reloaded = try await store.load()
        XCTAssertEqual(reloaded, snapshot(attempts: 7))
    }

    /// "Any other version": zero and negative ones are quarantined too.
    func testVersionZeroAndNegativeAreQuarantined() async throws {
        for version in [0, -1] {
            let dir = try tempDir()
            let url = dir.appendingPathComponent("delivery.json")
            var root = try XCTUnwrap(
                JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot())) as? [String: Any])
            root["version"] = version
            try JSONSerialization.data(withJSONObject: root).write(to: url)
            let loaded = try await FileDeliveryStore(url: url, clock: ManualClock(startMs: 8)).load()
            XCTAssertNil(loaded, "version \(version)")
            XCTAssertEqual(try names(dir), ["delivery.json.corrupt-8"], "version \(version)")
        }
    }

    func testAnUndecodableFileIsQuarantined() async throws {
        let dir = try tempDir()
        let url = dir.appendingPathComponent("delivery.json")
        let bytes = Data(#"{"version":3,"outbound":"#.utf8)
        try bytes.write(to: url)
        let loaded = try await FileDeliveryStore(url: url, clock: ManualClock(startMs: 9)).load()
        XCTAssertNil(loaded)
        XCTAssertEqual(try names(dir), ["delivery.json.corrupt-9"])
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("delivery.json.corrupt-9")), bytes)
    }

    // MARK: Read errors throw and do not quarantine

    func testAnUnreadableFileThrowsAndStaysInPlace() async throws {
        try XCTSkipIf(getuid() == 0, "root reads a mode-000 file")
        let dir = try tempDir()
        let url = dir.appendingPathComponent("delivery.json")
        let bytes = try JSONEncoder().encode(snapshot())
        try bytes.write(to: url)
        XCTAssertEqual(chmod(url.path, 0o000), 0)
        locked.append(url)

        let store = FileDeliveryStore(url: url, clock: ManualClock(startMs: 3))
        do {
            _ = try await store.load()
            XCTFail("an unreadable file must throw, not read as empty")
        } catch {}
        XCTAssertEqual(try names(dir), ["delivery.json"], "not quarantined")
        XCTAssertEqual(chmod(url.path, 0o600), 0)
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        let loaded = try await store.load()
        XCTAssertEqual(loaded, snapshot(), "readable again: the queue is still there")
    }

    func testADirectoryInPlaceOfTheFileThrowsAndIsNotQuarantined() async throws {
        let dir = try tempDir()
        let url = dir.appendingPathComponent("delivery.json", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        try Data("inside".utf8).write(to: url.appendingPathComponent("keep.txt"))

        let store = FileDeliveryStore(url: url, clock: ManualClock(startMs: 3))
        do {
            _ = try await store.load()
            XCTFail("a directory must throw, not read as empty")
        } catch {}
        XCTAssertEqual(try names(dir), ["delivery.json"], "not quarantined")
        XCTAssertEqual(try names(url), ["keep.txt"])
    }

    // MARK: Crash-safe write

    func testAFailedSaveThrowsAndKeepsTheOldFile() async throws {
        try XCTSkipIf(getuid() == 0, "root writes into a read-only directory")
        let dir = try tempDir()
        let url = dir.appendingPathComponent("delivery.json")
        let store = FileDeliveryStore(url: url)
        try await store.save(snapshot(attempts: 1))
        let before = try Data(contentsOf: url)
        XCTAssertEqual(chmod(dir.path, 0o500), 0)
        locked.append(dir)

        do {
            try await store.save(snapshot(attempts: 2))
            XCTFail("a save into a read-only directory must throw")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: url), before, "the old file is byte-identical")
        XCTAssertEqual(try names(dir), ["delivery.json"])
        let loaded = try await store.load()
        XCTAssertEqual(loaded, snapshot(attempts: 1))
    }

    /// The temp file is created, then the rename onto a non-empty directory fails: only the
    /// `unlink` cleanup in `writeOwnerOnly` keeps the parent free of `.delivery.json.tmp-*`.
    func testAFailedRenameRemovesItsTempFile() async throws {
        let dir = try tempDir()
        let url = dir.appendingPathComponent("delivery.json", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        try Data("inside".utf8).write(to: url.appendingPathComponent("keep.txt"))
        let store = FileDeliveryStore(url: url)
        do {
            try await store.save(snapshot())
            XCTFail("a save onto a non-empty directory must throw")
        } catch {}
        XCTAssertEqual(try names(dir), ["delivery.json"], "no .delivery.json.tmp-* left behind")
        XCTAssertEqual(try names(url), ["keep.txt"])
        XCTAssertEqual(try Data(contentsOf: url.appendingPathComponent("keep.txt")), Data("inside".utf8))
    }

    func testASaveUnderAFileThrowsAndLeavesTheFileAlone() async throws {
        let dir = try tempDir()
        let parent = dir.appendingPathComponent("not-a-dir")
        let bytes = Data("plain file".utf8)
        try bytes.write(to: parent)
        let store = FileDeliveryStore(url: parent.appendingPathComponent("delivery.json"))
        do {
            try await store.save(snapshot())
            XCTFail("a save whose parent is a file must throw")
        } catch {}
        XCTAssertEqual(try names(dir), ["not-a-dir"])
        XCTAssertEqual(try Data(contentsOf: parent), bytes)
    }

    func testASuccessfulSaveLeavesExactlyOneFileAndNoTempFile() async throws {
        let dir = try tempDir()
        let url = dir.appendingPathComponent("delivery.json")
        let store = FileDeliveryStore(url: url)
        for attempts in 1...3 {
            try await store.save(snapshot(attempts: attempts))
            XCTAssertEqual(try names(dir), ["delivery.json"], "after save \(attempts)")
        }
        // Same encoder settings as before the move: sorted keys, so the bytes are stable.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        XCTAssertEqual(try Data(contentsOf: url), try encoder.encode(snapshot(attempts: 3)))
    }
}
