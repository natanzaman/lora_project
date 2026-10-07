import Foundation
import XCTest

@testable import MeshKit

final class RecordingTransportTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDown() {
        for d in tempDirs { try? FileManager.default.removeItem(at: d) }
        tempDirs = []
    }

    /// A fresh path that does not exist yet (the recorder must create it).
    private func makeDirectory() -> URL {
        let d = FileManager.default.temporaryDirectory
            .appendingPathComponent("meshkit-recording-\(UUID().uuidString)")
            .appendingPathComponent("nested")
        tempDirs.append(d.deletingLastPathComponent())
        return d
    }

    private final class Collector: @unchecked Sendable {
        private let lock = NSLock()
        private var _events: [TransportEvent] = []
        private var task: Task<Void, Never>?

        init(_ transport: MeshTransport) {
            let stream = transport.events
            task = Task { [self] in
                for await e in stream { append(e) }
            }
        }

        deinit { task?.cancel() }

        private func append(_ e: TransportEvent) {
            lock.lock(); defer { lock.unlock() }
            _events.append(e)
        }

        var events: [TransportEvent] {
            lock.lock(); defer { lock.unlock() }
            return _events
        }

        func cancel() { task?.cancel() }
    }

    private func indexLines(_ dir: URL) throws -> [[String: Any]] {
        let text = try String(contentsOf: dir.appendingPathComponent("index.jsonl"), encoding: .utf8)
        return try text.split(separator: "\n").map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
        }
    }

    /// Waits until the index holds at least `count` lines (the pump records asynchronously).
    private func waitForLines(_ dir: URL, _ count: Int) async {
        let ok = await eventually { ((try? self.indexLines(dir).count) ?? 0) >= count }
        XCTAssertTrue(ok, "index never reached \(count) lines")
    }

    // MARK: Tests

    func testCreatesDirectoryAndEmptyIndex() {
        let dir = makeDirectory()
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path))
        let rec = RecordingTransport(wrapping: MockTransport(), directory: dir)
        var isDir: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir))
        XCTAssertTrue(isDir.boolValue)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("index.jsonl").path))
        XCTAssertNil(rec.lastRecordingError)
        XCTAssertEqual(try RecordingTransport.readCapture(directory: dir), [])
    }

    func testRecordsFilesAndIndexAcrossBothDirections() async throws {
        let dir = makeDirectory()
        let clock = ManualClock(startMs: 5_000)
        let mock = MockTransport()
        let rec = RecordingTransport(wrapping: mock, directory: dir, clock: clock)
        let collected = Collector(rec)
        defer { collected.cancel() }

        try await rec.connect()  // 1: connecting, 2: connected
        await waitForLines(dir, 2)
        let toA = Data([0x08, 0x01])
        try await rec.send(toA)  // 3: to
        mock.emitRaw(Data([0xAA, 0xBB, 0xCC]))  // 4: from
        await waitForLines(dir, 4)
        mock.emitDebugText("hello log")  // 5: debug
        await waitForLines(dir, 5)
        let toB = Data([0x10, 0x02, 0x03])
        try await rec.send(toB)  // 6: to
        mock.emitRaw(Data([0x01]))  // 7: from
        await waitForLines(dir, 7)
        await rec.disconnect()  // 8: disconnected
        let ok = await eventually { collected.events.count >= 6 }
        XCTAssertTrue(ok)

        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        XCTAssertEqual(names, ["000003-to.bin", "000004-from.bin", "000006-to.bin", "000007-from.bin", "index.jsonl"])
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("000003-to.bin")), toA)
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("000004-from.bin")), Data([0xAA, 0xBB, 0xCC]))
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("000006-to.bin")), toB)
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("000007-from.bin")), Data([0x01]))

        let lines = try indexLines(dir)
        XCTAssertEqual(lines.map { $0["seq"] as? Int }, Array(1...8))
        XCTAssertEqual(
            lines.map { $0["dir"] as? String }, ["state", "state", "to", "from", "debug", "to", "from", "state"])
        XCTAssertEqual(lines[0]["note"] as? String, "connecting")
        XCTAssertEqual(lines[1]["note"] as? String, "connected")
        XCTAssertEqual(lines[2]["file"] as? String, "000003-to.bin")
        XCTAssertEqual(lines[2]["bytes"] as? Int, 2)
        XCTAssertEqual(lines[3]["file"] as? String, "000004-from.bin")
        XCTAssertEqual(lines[3]["bytes"] as? Int, 3)
        XCTAssertEqual(lines[4]["note"] as? String, "hello log")
        XCTAssertEqual(lines[4]["bytes"] as? Int, 9)
        XCTAssertEqual(lines[7]["note"] as? String, "disconnected")
        // Index-only entries carry an explicit null file, and every line has the same keys.
        for line in lines {
            XCTAssertEqual(Set(line.keys), ["seq", "tMs", "dir", "file", "bytes", "note"])
            XCTAssertEqual(line["tMs"] as? Int, 5_000)
        }
        XCTAssertTrue(lines[0]["file"] is NSNull)
        XCTAssertTrue(lines[2]["note"] is NSNull)
        XCTAssertNil(rec.lastRecordingError)
    }

    func testTimestampsComeFromTheClock() async throws {
        let dir = makeDirectory()
        let clock = ManualClock(startMs: 1_000)
        let mock = MockTransport()
        let rec = RecordingTransport(wrapping: mock, directory: dir, clock: clock)
        try await rec.connect()
        await waitForLines(dir, 2)
        await clock.advance(byMs: 250)
        try await rec.send(Data([1]))
        let lines = try indexLines(dir)
        XCTAssertEqual(lines.last?["tMs"] as? Int, 1_250)
        XCTAssertEqual(lines.first?["tMs"] as? Int, 1_000)
    }

    func testForwardsEventsUnchangedAndInOrder() async throws {
        let dir = makeDirectory()
        let mock = MockTransport()
        let rec = RecordingTransport(wrapping: mock, directory: dir)
        let collected = Collector(rec)
        defer { collected.cancel() }

        try await rec.connect()
        mock.emitRaw(Data([1, 2]))
        mock.emitDebugText("log line")
        mock.emitRaw(Data([3]))
        mock.simulateDrop(reason: "cable")
        let expected: [TransportEvent] = [
            .state(.connecting), .state(.connected), .fromRadio(Data([1, 2])), .debugText("log line"),
            .fromRadio(Data([3])), .state(.disconnected(reason: "cable")),
        ]
        let ok = await eventually { collected.events.count >= expected.count }
        XCTAssertTrue(ok)
        XCTAssertEqual(collected.events, expected)
    }

    func testReadCaptureRoundTrip() async throws {
        let dir = makeDirectory()
        let mock = MockTransport()
        let rec = RecordingTransport(wrapping: mock, directory: dir, clock: ManualClock(startMs: 77))
        let collected = Collector(rec)
        defer { collected.cancel() }

        try await rec.connect()
        await waitForLines(dir, 2)
        try await rec.send(Data([9, 8, 7]))
        mock.emitRaw(Data([4, 5]))
        await waitForLines(dir, 4)
        mock.emitDebugText("x")
        await waitForLines(dir, 5)

        let capture = try RecordingTransport.readCapture(directory: dir)
        XCTAssertEqual(
            capture,
            [
                CaptureEntry(seq: 1, tMs: 77, dir: .state, bytes: 0, note: "connecting"),
                CaptureEntry(seq: 2, tMs: 77, dir: .state, bytes: 0, note: "connected"),
                CaptureEntry(
                    seq: 3, tMs: 77, dir: .to, file: "000003-to.bin", bytes: 3, data: Data([9, 8, 7])),
                CaptureEntry(
                    seq: 4, tMs: 77, dir: .from, file: "000004-from.bin", bytes: 2, data: Data([4, 5])),
                CaptureEntry(seq: 5, tMs: 77, dir: .debug, bytes: 1, note: "x"),
            ])
    }

    func testReadCaptureIgnoresTruncatedLastLineAndFailsOnMissingFile() throws {
        let dir = makeDirectory()
        _ = RecordingTransport(wrapping: MockTransport(), directory: dir)
        let index = dir.appendingPathComponent("index.jsonl")
        let good = #"{"seq":1,"tMs":1,"dir":"state","file":null,"bytes":0,"note":"connected"}"#
        try (good + "\n" + #"{"seq":2,"tMs":2,"di"#).write(to: index, atomically: true, encoding: .utf8)
        XCTAssertEqual(try RecordingTransport.readCapture(directory: dir).map(\.seq), [1])

        let missing = #"{"seq":2,"tMs":2,"dir":"from","file":"000002-from.bin","bytes":1,"note":null}"#
        try (good + "\n" + missing + "\n").write(to: index, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try RecordingTransport.readCapture(directory: dir))

        let corruptMiddle = good + "\n" + "garbage" + "\n" + good + "\n"
        try corruptMiddle.write(to: index, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try RecordingTransport.readCapture(directory: dir))
    }

    func testSendErrorsPropagateAndAreRecorded() async throws {
        let dir = makeDirectory()
        let mock = MockTransport()
        let rec = RecordingTransport(wrapping: mock, directory: dir)

        // Link down: notConnected propagates; the attempt and the failure are both in the capture.
        do {
            try await rec.send(Data([1, 2, 3]))
            XCTFail("expected notConnected")
        } catch {
            XCTAssertEqual(error as? TransportError, .notConnected)
        }
        try await rec.connect()
        await waitForLines(dir, 4)
        mock.writeError = "boom"
        do {
            try await rec.send(Data([4]))
            XCTFail("expected writeFailed")
        } catch {
            XCTAssertEqual(error as? TransportError, .writeFailed("boom"))
        }
        await waitForLines(dir, 6)

        let lines = try indexLines(dir)
        XCTAssertEqual(lines.map { $0["dir"] as? String }, ["to", "state", "state", "state", "to", "state"])
        XCTAssertEqual(lines[0]["file"] as? String, "000001-to.bin")
        XCTAssertEqual(lines[1]["note"] as? String, "send failed (seq 1): notConnected")
        XCTAssertEqual(lines[5]["note"] as? String, "send failed (seq 5): writeFailed(\"boom\")")
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("000005-to.bin")), Data([4]))
    }

    func testRequestIsRecordedBeforeSynchronousReply() async throws {
        let dir = makeDirectory()
        let mock = MockTransport()
        mock.responder = { _ in [.rawFromRadio(Data([0xEE]))] }
        let rec = RecordingTransport(wrapping: mock, directory: dir)
        try await rec.connect()
        await waitForLines(dir, 2)
        try await rec.send(Data([0x18, 0x01]))  // wantConfigID = 1, so the responder runs
        await waitForLines(dir, 4)
        XCTAssertEqual(try indexLines(dir).map { $0["dir"] as? String }, ["state", "state", "to", "from"])
    }

    func testConnectAndDisconnectForwardedToInner() async throws {
        let mock = MockTransport()
        let rec = RecordingTransport(wrapping: mock, directory: makeDirectory())
        try await rec.connect()
        XCTAssertTrue(mock.isConnected)
        XCTAssertEqual(mock.connectCount, 1)
        await rec.disconnect()
        XCTAssertFalse(mock.isConnected)
        XCTAssertEqual(mock.disconnectCount, 1)
        mock.connectError = "nope"
        do {
            try await rec.connect()
            XCTFail("expected connectFailed")
        } catch {
            XCTAssertEqual(error as? TransportError, .connectFailed("nope"))
        }
    }

    func testResumingIntoExistingCaptureContinuesSequence() async throws {
        let dir = makeDirectory()
        let mock1 = MockTransport()
        let rec1 = RecordingTransport(wrapping: mock1, directory: dir)
        try await rec1.connect()
        await waitForLines(dir, 2)
        try await rec1.send(Data([1]))
        await waitForLines(dir, 3)

        let rec2 = RecordingTransport(wrapping: MockTransport(), directory: dir)
        try await rec2.connect()
        await waitForLines(dir, 5)
        try await rec2.send(Data([2]))
        await waitForLines(dir, 6)

        let capture = try RecordingTransport.readCapture(directory: dir)
        XCTAssertEqual(capture.map(\.seq), [1, 2, 3, 4, 5, 6])
        XCTAssertEqual(capture[2].data, Data([1]))
        XCTAssertEqual(capture[5].data, Data([2]))
        XCTAssertEqual(capture[5].file, "000006-to.bin")
        withExtendedLifetime(rec1) {}
    }
}
