import Foundation
import XCTest
@testable import MeshKit

final class DiagnosticFileStoreTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("diag-store-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
    }

    func testAppendReplaceReadListAndRemove() async throws {
        let store = FileDiagnosticStore(directory: directory)
        try await store.append(Data("a\n".utf8), to: "log-20260101-00.jsonl")
        try await store.append(Data("b\n".utf8), to: "log-20260101-00.jsonl")
        try await store.replace(Data("whole\n".utf8), as: "incident-1-x.jsonl")
        let read = try await store.read("log-20260101-00.jsonl")
        XCTAssertEqual(String(decoding: read, as: UTF8.self), "a\nb\n")
        let listed = try await store.list()
        XCTAssertEqual(listed.map(\.name), ["incident-1-x.jsonl", "log-20260101-00.jsonl"])
        XCTAssertEqual(listed.map(\.size), [6, 4])
        try await store.remove("incident-1-x.jsonl")
        try await store.remove("incident-1-x.jsonl")      // already gone: fine
        let after = try await store.list()
        XCTAssertEqual(after.count, 1)
        try await store.removeAll()
        let empty = try await store.list()
        XCTAssertTrue(empty.isEmpty)
    }

    func testANameThatIsAPathOrHiddenIsRefused() async {
        let store = FileDiagnosticStore(directory: directory)
        for bad in ["../escape.jsonl", "a/b", ".hidden", "", "a b", String(repeating: "a", count: 200)] {
            do {
                try await store.append(Data("x".utf8), to: bad)
                XCTFail("accepted \(bad)")
            } catch {
                XCTAssertEqual(error as? DiagnosticStoreError, .badName, bad)
            }
        }
        let outside = directory.deletingLastPathComponent().appendingPathComponent("escape.jsonl")
        XCTAssertFalse(FileManager.default.fileExists(atPath: outside.path))
    }

    func testReadingAMissingFileIsNotFound() async {
        let store = FileDiagnosticStore(directory: directory)
        do {
            _ = try await store.read("log-20260101-00.jsonl")
            XCTFail("expected a throw")
        } catch {
            XCTAssertEqual(error as? DiagnosticStoreError, .notFound)
        }
    }

    func testAppendAfterAHalfLineStartsANewLine() async throws {
        let name = "log-20260101-00.jsonl"
        try Data("{\"half\":".utf8).write(to: directory.appendingPathComponent(name))
        let store = FileDiagnosticStore(directory: directory)
        try await store.append(Data("next\n".utf8), to: name)
        try await store.append(Data("more\n".utf8), to: name)
        let text = String(decoding: try await store.read(name), as: UTF8.self)
        XCTAssertEqual(text, "{\"half\":\nnext\nmore\n")
    }

    func testARecorderOnAFileStoreWritesReadsAndSurvivesAMissingFolder() async throws {
        let rig = DiagnosticRig(store: FileDiagnosticStore(directory: directory))
        rig.info(3)
        rig.error()
        await rig.log.flush()
        let events = await rig.log.rollingEvents()
        XCTAssertEqual(events.events.count, 4)
        let snapshots = await rig.log.snapshots()
        XCTAssertEqual(snapshots.count, 1)
        XCTAssertEqual(snapshots.first?.complete, false)

        try FileManager.default.removeItem(at: directory)
        rig.info(2)
        await rig.log.flush()        // writes fail: counted, never thrown
        let counters = await rig.log.counters()
        XCTAssertGreaterThan(counters.writeFailures, 0)
    }

    /// Review finding 3: "Delete logs" must take hidden files too, and the next write must work.
    func testRemoveAllTakesHiddenFilesAndTheStoreStillWorks() async throws {
        let store = FileDiagnosticStore(directory: directory)
        try await store.append(Data("a\n".utf8), to: "log-20260101-00.jsonl")
        try Data("hidden".utf8).write(to: directory.appendingPathComponent(".hidden-file"))
        try FileManager.default.createDirectory(
            at: directory.appendingPathComponent(".hidden-dir"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: directory.appendingPathComponent(".hidden-dir/inner"))
        try await store.removeAll()
        let left = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertEqual(left, [])
        try await store.append(Data("b\n".utf8), to: "log-20260101-00.jsonl")
        let text = String(decoding: try await store.read("log-20260101-00.jsonl"), as: UTF8.self)
        XCTAssertEqual(text, "b\n")
    }
}
