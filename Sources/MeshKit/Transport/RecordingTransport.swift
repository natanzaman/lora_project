import Foundation

/// One line of a capture, as returned by `RecordingTransport.readCapture`.
public struct CaptureEntry: Sendable, Equatable {
    public enum Direction: String, Sendable, Equatable, Codable {
        /// A `FromRadio` payload the node sent (has a `.bin` file).
        case from
        /// A `ToRadio` payload the app sent (has a `.bin` file).
        case to
        /// A link state change, or a failed send; index only.
        case state
        /// Debug text the node printed; index only.
        case debug
    }

    public var seq: Int
    /// Clock time (ms since epoch) when the entry was recorded.
    public var tMs: Int64
    public var dir: Direction
    /// File name inside the capture directory, nil for index-only entries.
    public var file: String?
    public var bytes: Int
    public var note: String?
    /// The raw protobuf bytes for `from`/`to` entries (loaded from `file`), else nil.
    public var data: Data?

    public init(
        seq: Int, tMs: Int64, dir: Direction, file: String? = nil, bytes: Int = 0, note: String? = nil,
        data: Data? = nil
    ) {
        self.seq = seq
        self.tMs = tMs
        self.dir = dir
        self.file = file
        self.bytes = bytes
        self.note = note
        self.data = data
    }
}

/// Decorator that records everything crossing a `MeshTransport`, so real-node
/// traffic can become test fixtures later.
///
/// Capture format (one directory per capture, the caller chooses it):
/// - `NNNNNN-from.bin` / `NNNNNN-to.bin`: the raw protobuf bytes of every
///   `.fromRadio` event / every `send`, no framing. `NNNNNN` is one shared,
///   zero-padded 6-digit sequence (1, 2, 3 ...) across both directions.
/// - `index.jsonl`: append-only, one JSON object per line, written as events
///   happen so a Ctrl-C loses nothing:
///   `{"seq":1,"tMs":1700000000000,"dir":"from","file":"000001-from.bin","bytes":42,"note":null}`.
///   `dir` is `from`, `to`, `state` or `debug`; `file` is null for `state` and
///   `debug`, whose text goes in `note` (`bytes` is the UTF-8 length of the text for
///   `debug`, 0 for `state`).
///
/// Events come through a pump task, so the numbering of an event relative to a
/// `send` made at almost the same instant is best effort (the recorder yields a
/// few times around `connect`, `disconnect` and `send` to keep the usual order).
///
/// A `send` is recorded before it is forwarded (a scripted transport may answer
/// inside `send`, and the request must come first). If the inner `send` throws,
/// the `to` entry stays and a `state` entry follows with the note
/// `send failed (seq N): <error>`.
///
/// Secrets (channel PSKs, BLE fixed PIN, node private key) are zeroed in the
/// recorded copy by `CaptureRedaction` unless `redactSecrets` is false; such
/// entries get the note `redacted`. The live traffic is never changed.
///
/// Recording problems (disk full, bad directory) never break the transport; the
/// last one is in `lastRecordingError`. Resuming into a directory that already
/// holds a capture continues its sequence numbers.
public final class RecordingTransport: MeshTransport, @unchecked Sendable {
    public static let indexFileName = "index.jsonl"

    public let events: AsyncStream<TransportEvent>
    public let directory: URL

    private let inner: MeshTransport
    private let clock: MeshClock
    private let redactSecrets: Bool
    private let continuation: AsyncStream<TransportEvent>.Continuation
    private var pump: Task<Void, Never>?

    private let lock = NSLock()
    private var seq = 0
    private var indexHandle: FileHandle?
    private var _lastError: String?

    /// Never pass a path under `Tests/Fixtures/real/` by default: callers choose the directory.
    public init(
        wrapping inner: MeshTransport, directory: URL, clock: MeshClock = SystemClock(), redactSecrets: Bool = true
    ) {
        self.inner = inner
        self.directory = directory
        self.clock = clock
        self.redactSecrets = redactSecrets
        var c: AsyncStream<TransportEvent>.Continuation!
        events = AsyncStream(bufferingPolicy: .unbounded) { c = $0 }
        continuation = c

        openIndex()
        let source = inner.events
        pump = Task { [weak self, continuation = c!] in
            for await event in source {
                // Gone: stop consuming rather than keep the recorder alive.
                guard let self else { break }
                self.record(event)
                continuation.yield(event)
            }
            continuation.finish()
        }
        let task = pump
        continuation.onTermination = { _ in task?.cancel() }
    }

    deinit {
        pump?.cancel()
        continuation.finish()
        try? indexHandle?.close()
    }

    /// The most recent I/O problem while recording, if any.
    public var lastRecordingError: String? { locked { _lastError } }

    // MARK: MeshTransport

    public func connect() async throws {
        do { try await inner.connect() } catch {
            await settle()
            throw error
        }
        await settle()
    }

    public func disconnect() async {
        await inner.disconnect()
        await settle()
    }

    public func send(_ toRadio: Data) async throws {
        await settle()
        let recorded = recordSend(toRadio)
        do {
            try await inner.send(toRadio)
        } catch {
            recordSendFailure(seq: recorded, error: error)
            throw error
        }
    }

    /// Events reach the index through the pump task, so a `send` right after
    /// `connect` could overtake the state events in the numbering. A few yields
    /// let the pump catch up first: best effort, and plenty against real
    /// hardware whose replies take milliseconds.
    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    // MARK: Reading a capture

    /// Loads a capture in sequence order, with `data` filled from the `.bin` files.
    /// A truncated last index line (the process was killed mid-write) is ignored.
    public static func readCapture(directory: URL) throws -> [CaptureEntry] {
        let indexURL = directory.appendingPathComponent(indexFileName)
        let text = String(decoding: try Data(contentsOf: indexURL), as: UTF8.self)
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        let decoder = JSONDecoder()
        var entries: [CaptureEntry] = []
        for (i, line) in lines.enumerated() {
            let line = try? decoder.decode(IndexLine.self, from: Data(line.utf8))
            guard let line else {
                if i == lines.count - 1 { break }
                throw CocoaError(.fileReadCorruptFile, userInfo: [NSLocalizedDescriptionKey: "bad index line \(i + 1)"])
            }
            var entry = CaptureEntry(
                seq: line.seq, tMs: line.tMs, dir: line.dir, file: line.file, bytes: line.bytes, note: line.note)
            if let file = line.file {
                entry.data = try Data(contentsOf: directory.appendingPathComponent(file))
            }
            entries.append(entry)
        }
        return entries
    }

    // MARK: Recording

    private struct IndexLine: Codable {
        var seq: Int
        var tMs: Int64
        var dir: CaptureEntry.Direction
        var file: String?
        var bytes: Int
        var note: String?

        enum CodingKeys: String, CodingKey { case seq, tMs, dir, file, bytes, note }

        // Explicit so absent values are written as `null`, keeping every line the same shape.
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(seq, forKey: .seq)
            try c.encode(tMs, forKey: .tMs)
            try c.encode(dir, forKey: .dir)
            try c.encode(file, forKey: .file)
            try c.encode(bytes, forKey: .bytes)
            try c.encode(note, forKey: .note)
        }
    }

    private func openIndex() {
        let url = directory.appendingPathComponent(Self.indexFileName)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: url.path) {
                // Continue an earlier capture instead of overwriting its files.
                if let existing = try? Self.readCapture(directory: directory) {
                    seq = existing.map(\.seq).max() ?? 0
                }
            } else {
                guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
                    throw CocoaError(.fileWriteUnknown)
                }
            }
            let handle = try FileHandle(forWritingTo: url)
            try handle.seekToEnd()
            indexHandle = handle
        } catch {
            _lastError = "open capture \(directory.path): \(error)"
        }
    }

    private func record(_ event: TransportEvent) {
        switch event {
        case .fromRadio(let data):
            if redactSecrets, let redacted = CaptureRedaction.fromRadio(data) {
                append(dir: .from, payload: redacted, note: "redacted")
            } else {
                append(dir: .from, payload: data, note: nil)
            }
        case .debugText(let text):
            append(dir: .debug, payload: nil, bytes: text.utf8.count, note: text)
        case .state(let state):
            append(dir: .state, payload: nil, note: Self.describe(state))
        }
    }

    private func recordSend(_ data: Data) -> Int {
        if redactSecrets, let redacted = CaptureRedaction.toRadio(data) {
            return append(dir: .to, payload: redacted, note: "redacted")
        }
        return append(dir: .to, payload: data, note: nil)
    }

    private func recordSendFailure(seq: Int, error: Error) {
        append(dir: .state, payload: nil, note: "send failed (seq \(seq)): \(error)")
    }

    /// Writes the optional `.bin` and the index line under one lock so numbering
    /// and file order always agree. Returns the sequence number used.
    @discardableResult
    private func append(dir: CaptureEntry.Direction, payload: Data?, bytes: Int? = nil, note: String?) -> Int {
        lock.lock()
        defer { lock.unlock() }
        seq += 1
        let number = seq
        var file: String?
        if let payload {
            let name = String(format: "%06d", number) + "-\(dir.rawValue).bin"
            do {
                try payload.write(to: directory.appendingPathComponent(name))
                file = name
            } catch {
                _lastError = "write \(name): \(error)"
            }
        }
        let line = IndexLine(
            seq: number, tMs: clock.nowMs(), dir: dir, file: file, bytes: payload?.count ?? bytes ?? 0, note: note)
        do {
            guard let handle = indexHandle else { throw CocoaError(.fileNoSuchFile) }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.withoutEscapingSlashes]
            var json = try encoder.encode(line)
            json.append(0x0A)
            // Unbuffered write: the process may be killed at any time.
            try handle.write(contentsOf: json)
        } catch {
            _lastError = "write index: \(error)"
        }
        return number
    }

    private static func describe(_ state: TransportState) -> String {
        switch state {
        case .connecting: return "connecting"
        case .connected: return "connected"
        case .disconnected(let reason): return reason.map { "disconnected: \($0)" } ?? "disconnected"
        }
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}
