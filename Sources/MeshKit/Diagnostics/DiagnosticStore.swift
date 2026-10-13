import Foundation

public struct DiagnosticFileInfo: Sendable, Equatable {
    public var name: String
    public var size: Int

    public init(name: String, size: Int) {
        self.name = name
        self.size = size
    }
}

public enum DiagnosticStoreError: Error, Sendable, Equatable {
    /// A file name outside `[A-Za-z0-9._-]` or one that is a path.
    case badName
    case notFound
    case ioFailed
}

/// A flat folder of named files. The recorder builds segments, snapshots and retention on top
/// of it, so retention is the same code on disk and in tests.
public protocol DiagnosticStore: Sendable {
    func list() async throws -> [DiagnosticFileInfo]
    /// Adds bytes to the end of a file, creating it. Whole lines only.
    func append(_ data: Data, to name: String) async throws
    /// Writes a whole file, atomically (a reader sees the old or the new one).
    func replace(_ data: Data, as name: String) async throws
    func read(_ name: String) async throws -> Data
    func remove(_ name: String) async throws
    func removeAll() async throws
}

extension DiagnosticStoreError {
    static func validate(_ name: String) throws {
        let bytes = name.utf8
        guard (1...128).contains(bytes.count), !name.hasPrefix("."),
            bytes.allSatisfy({
                ($0 >= 0x61 && $0 <= 0x7A) || ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x30 && $0 <= 0x39)
                    || $0 == 0x2E || $0 == 0x5F || $0 == 0x2D
            })
        else { throw DiagnosticStoreError.badName }
    }
}

/// For tests: files in memory, with switches to make writes fail.
public actor InMemoryDiagnosticStore: DiagnosticStore {
    public private(set) var files: [String: Data] = [:]
    /// While true every `append`, `replace` and `remove` throws.
    public var failWrites = false
    public private(set) var writeAttempts = 0

    public init() {}

    public func setFailWrites(_ fail: Bool) {
        failWrites = fail
    }

    public func list() async throws -> [DiagnosticFileInfo] {
        files.map { DiagnosticFileInfo(name: $0.key, size: $0.value.count) }.sorted { $0.name < $1.name }
    }

    public func append(_ data: Data, to name: String) async throws {
        try DiagnosticStoreError.validate(name)
        writeAttempts += 1
        if failWrites { throw DiagnosticStoreError.ioFailed }
        files[name, default: Data()].append(data)
    }

    public func replace(_ data: Data, as name: String) async throws {
        try DiagnosticStoreError.validate(name)
        writeAttempts += 1
        if failWrites { throw DiagnosticStoreError.ioFailed }
        files[name] = data
    }

    public func read(_ name: String) async throws -> Data {
        try DiagnosticStoreError.validate(name)
        guard let data = files[name] else { throw DiagnosticStoreError.notFound }
        return data
    }

    public func remove(_ name: String) async throws {
        try DiagnosticStoreError.validate(name)
        writeAttempts += 1
        if failWrites { throw DiagnosticStoreError.ioFailed }
        files[name] = nil
    }

    public func removeAll() async throws {
        writeAttempts += 1
        if failWrites { throw DiagnosticStoreError.ioFailed }
        files.removeAll()
    }

    /// Test helper: put raw bytes in place (for example a truncated line).
    public func put(_ data: Data, as name: String) {
        files[name] = data
    }
}

/// Files in one folder. Foundation only: the app creates the folder and sets its protection
/// (until first user authentication, no backup, 0700); files made inside inherit it. A missing
/// folder makes every write fail, which the recorder counts and survives.
public actor FileDiagnosticStore: DiagnosticStore {
    public let directory: URL
    private let fileManager = FileManager.default
    /// Files whose last byte this store has already checked for a newline.
    private var checkedEnds: Set<String> = []

    public init(directory: URL) {
        self.directory = directory
    }

    private func url(_ name: String) throws -> URL {
        try DiagnosticStoreError.validate(name)
        return directory.appendingPathComponent(name, isDirectory: false)
    }

    public func list() async throws -> [DiagnosticFileInfo] {
        let urls = try fileManager.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles])
        return urls.compactMap { url in
            guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return nil }
            return DiagnosticFileInfo(name: url.lastPathComponent, size: size)
        }.sorted { $0.name < $1.name }
    }

    public func append(_ data: Data, to name: String) async throws {
        let target = try url(name)
        if !fileManager.fileExists(atPath: target.path) {
            guard fileManager.createFile(atPath: target.path, contents: nil) else { throw DiagnosticStoreError.ioFailed }
        }
        let handle = try FileHandle(forUpdating: target)
        defer { try? handle.close() }
        let end = try handle.seekToEnd()
        // A crash can leave a half line; start a new one so the next line is not glued to it.
        if end > 0, !checkedEnds.contains(name) {
            try handle.seek(toOffset: end - 1)
            let last = try handle.read(upToCount: 1)
            _ = try handle.seekToEnd()
            if last != Data([0x0A]) { try handle.write(contentsOf: Data([0x0A])) }
        }
        checkedEnds.insert(name)
        try handle.write(contentsOf: data)
    }

    public func replace(_ data: Data, as name: String) async throws {
        try data.write(to: try url(name), options: .atomic)
    }

    public func read(_ name: String) async throws -> Data {
        let target = try url(name)
        guard fileManager.fileExists(atPath: target.path) else { throw DiagnosticStoreError.notFound }
        return try Data(contentsOf: target)
    }

    public func remove(_ name: String) async throws {
        let target = try url(name)
        checkedEnds.remove(name)
        if fileManager.fileExists(atPath: target.path) { try fileManager.removeItem(at: target) }
    }

    /// Empties the folder, hidden files and subfolders included (not only the files `list()`
    /// shows), and keeps the folder itself with its protection and backup exclusion.
    public func removeAll() async throws {
        checkedEnds.removeAll()
        guard fileManager.fileExists(atPath: directory.path) else { return }
        var failed = false
        for item in try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: []) {
            do { try fileManager.removeItem(at: item) } catch { failed = true }
        }
        if failed { throw DiagnosticStoreError.ioFailed }
    }
}
