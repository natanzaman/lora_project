import XCTest
@testable import MeshKit

final class AtomicJSONFileTests: XCTestCase {
    /// A fresh directory (removed at teardown) and `x.json` in it; the file is not created.
    private func tempURL(createDirectory: Bool = true) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("meshkit-atomic-\(UUID().uuidString)", isDirectory: true)
        if createDirectory {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        addTeardownBlock {
            chmod(dir.path, 0o700)
            try? FileManager.default.removeItem(at: dir)
        }
        return dir.appendingPathComponent("x.json")
    }

    private func mode(_ url: URL) throws -> Int? {
        (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue
    }

    private func names(_ url: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path).sorted()
    }

    func testAMissingFileReadsNil() throws {
        let file = AtomicJSONFile(url: try tempURL())
        XCTAssertNil(try file.read())
        XCTAssertFalse(file.hasQuarantinedFile())
    }

    func testAnUnreadableFileThrowsAndIsKept() throws {
        let url = try tempURL()
        let file = AtomicJSONFile(url: url)
        try file.write(Data("keep".utf8))
        chmod(url.path, 0)
        defer { chmod(url.path, 0o600) }
        if getuid() == 0 { return }
        XCTAssertThrowsError(try file.read())
        chmod(url.path, 0o600)
        XCTAssertEqual(try file.read(), Data("keep".utf8))
    }

    func testWriteCreatesTheDirectoryOwnerOnlyAndLeavesNoTempFile() throws {
        let base = try tempURL().deletingLastPathComponent()
        let url = base.appendingPathComponent("a/b/x.json")
        let file = AtomicJSONFile(url: url)
        try file.write(Data("one".utf8))
        XCTAssertEqual(try file.read(), Data("one".utf8))
        XCTAssertEqual(try mode(url), 0o600)
        XCTAssertEqual(try mode(url.deletingLastPathComponent()), 0o700)
        XCTAssertEqual(try names(url), ["x.json"])
    }

    func testWriteReplacesAnExistingFileAndMakesItOwnerOnly() throws {
        let url = try tempURL()
        try Data("old".utf8).write(to: url)
        chmod(url.path, 0o644)
        try AtomicJSONFile(url: url).write(Data("new".utf8))
        XCTAssertEqual(try Data(contentsOf: url), Data("new".utf8))
        XCTAssertEqual(try mode(url), 0o600)
        XCTAssertEqual(try names(url), ["x.json"])
    }

    /// The temp file cannot be created: the old content stays and nothing else appears.
    func testAWriteIntoAnUnwritableDirectoryFailsAndKeepsTheOldContent() throws {
        let url = try tempURL()
        let file = AtomicJSONFile(url: url)
        try file.write(Data("old".utf8))
        chmod(url.deletingLastPathComponent().path, 0o500)
        defer { chmod(url.deletingLastPathComponent().path, 0o700) }
        if getuid() == 0 { return }
        XCTAssertThrowsError(try file.write(Data("new".utf8)))
        chmod(url.deletingLastPathComponent().path, 0o700)
        XCTAssertEqual(try file.read(), Data("old".utf8))
        XCTAssertEqual(try names(url), ["x.json"])
    }

    /// The temp file is written but the rename fails (the target is a non-empty directory): the
    /// target is untouched and the temp file is removed.
    func testAFailedRenameRemovesTheTempFileAndKeepsTheTarget() throws {
        let url = try tempURL()
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        let inner = url.appendingPathComponent("inner")
        try Data("old".utf8).write(to: inner)
        XCTAssertThrowsError(try AtomicJSONFile(url: url).write(Data("new".utf8)))
        XCTAssertEqual(try names(url), ["x.json"])
        XCTAssertEqual(try Data(contentsOf: inner), Data("old".utf8))
    }

    func testQuarantineMovesTheFileAsideOwnerOnlyNamedByTheClock() throws {
        let url = try tempURL()
        try Data("bad".utf8).write(to: url)
        chmod(url.path, 0o644)
        let file = AtomicJSONFile(url: url, clock: ManualClock(startMs: 42))
        let aside = try XCTUnwrap(file.quarantine())
        XCTAssertEqual(aside.lastPathComponent, "x.json.corrupt-42")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(try Data(contentsOf: aside), Data("bad".utf8))
        XCTAssertEqual(try mode(aside), 0o600)
        XCTAssertTrue(file.hasQuarantinedFile())
        XCTAssertNil(try file.read())
    }

    func testQuarantineAddsASuffixOnANameClash() throws {
        let url = try tempURL()
        let file = AtomicJSONFile(url: url, clock: ManualClock(startMs: 42))
        for i in 0..<3 {
            try Data("bad \(i)".utf8).write(to: url)
            file.quarantine()
        }
        XCTAssertEqual(try names(url), ["x.json.corrupt-42", "x.json.corrupt-42-1", "x.json.corrupt-42-2"])
        let last = url.deletingLastPathComponent().appendingPathComponent("x.json.corrupt-42-2")
        XCTAssertEqual(try Data(contentsOf: last), Data("bad 2".utf8))
    }

    func testQuarantineOfAMissingFileCreatesNothing() throws {
        let url = try tempURL()
        XCTAssertNil(AtomicJSONFile(url: url, clock: ManualClock(startMs: 1)).quarantine())
        XCTAssertEqual(try names(url), [])
    }

    /// Ordered by `<ms>` then `<n>` as numbers (not as text), newest kept; names that are not
    /// `<ms>` or `<ms>-<n>`, and other files' copies, are left alone.
    func testPruningKeepsTheNewestByTimeThenSuffix() async throws {
        let url = try tempURL()
        let dir = url.deletingLastPathComponent()
        for name in ["x.json.corrupt-5", "x.json.corrupt-notes", "x.json.corrupt-1-2-3", "y.json.corrupt-1"] {
            try Data(name.utf8).write(to: dir.appendingPathComponent(name))
        }
        let clock = ManualClock(startMs: 9)
        let file = AtomicJSONFile(url: url, clock: clock)
        XCTAssertEqual(file.keptCorruptFiles, 3)
        for ms: Int64 in [9, 9, 10, 100, 100] {
            await clock.advance(byMs: ms - clock.nowMs())
            try Data("bad \(ms)".utf8).write(to: url)
            file.quarantine()
        }
        XCTAssertEqual(try names(url), [
            "x.json.corrupt-1-2-3", "x.json.corrupt-10", "x.json.corrupt-100", "x.json.corrupt-100-1",
            "x.json.corrupt-notes", "y.json.corrupt-1",
        ])
    }

    func testKeptCorruptFilesIsConfigurable() async throws {
        let url = try tempURL()
        let clock = ManualClock(startMs: 1)
        let file = AtomicJSONFile(url: url, clock: clock, keptCorruptFiles: 1)
        for _ in 0..<3 {
            try Data("bad".utf8).write(to: url)
            file.quarantine()
            await clock.advance(byMs: 1)
        }
        XCTAssertEqual(try names(url), ["x.json.corrupt-3"])
    }
}
