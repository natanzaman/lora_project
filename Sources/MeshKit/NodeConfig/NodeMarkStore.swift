import Foundation

/// Where `NodeConfigExecutor` keeps the nodes that may hold an open transaction (spec 13.4
/// "An unconfirmed node"), so a process killed mid-transaction comes back with the node still
/// marked. Only node numbers are stored: no key, PIN or other secret.
public protocol NodeMarkStore: Sendable {
    /// The marked nodes; empty when nothing was stored. A store it cannot read throws.
    func load() async throws -> Set<UInt32>
    /// Replaces the stored set.
    func save(_ nodes: Set<UInt32>) async throws
}

public enum NodeMarkStoreError: Error, Sendable, Equatable {
    /// The file was unreadable as a mark file, or from a newer version. Every load fails the same
    /// way until a `save` succeeds (an unreadable file is moved aside, a newer one is left where it
    /// is), so the caller must treat the marks as unknown, never as empty.
    case corrupt
}

public actor InMemoryNodeMarkStore: NodeMarkStore {
    private var nodes: Set<UInt32>
    /// Successful saves so far.
    public private(set) var saveCount = 0

    public init(_ nodes: Set<UInt32> = []) {
        self.nodes = nodes
    }

    public func load() async throws -> Set<UInt32> { nodes }

    public func save(_ nodes: Set<UInt32>) async throws {
        self.nodes = nodes
        saveCount += 1
    }
}

/// A JSON file written atomically (owner-only, synced). A file that does not decode is moved aside
/// like `FileDeliveryStore` does, and a file of a newer version is left in place; both are reported
/// as `NodeMarkStoreError.corrupt`, and so is every later load until a `save` succeeds: unlike the
/// delivery queue, an empty answer here would silently forget an open transaction.
public actor FileNodeMarkStore: NodeMarkStore {
    public static let currentVersion = 1
    public static let keptCorruptFiles = 3

    private struct Stored: Codable {
        var version: Int
        var nodes: [UInt32]
    }

    public let url: URL
    private let clock: MeshClock

    public init(url: URL, clock: MeshClock = SystemClock()) {
        self.url = url
        self.clock = clock
    }

    private struct VersionProbe: Decodable { var version: Int }

    public func load() async throws -> Set<UInt32> {
        guard FileManager.default.fileExists(atPath: url.path) else {
            // `save` always leaves the file, so no file next to a quarantined one means no save
            // has succeeded since: the marks are still lost (also after a restart of the process).
            if hasQuarantinedFile() { throw NodeMarkStoreError.corrupt }
            return []
        }
        // An unreadable file (permissions, I/O) throws as it is: it may be fine later.
        let data = try Data(contentsOf: url)
        if let version = (try? JSONDecoder().decode(VersionProbe.self, from: data))?.version,
           version > Self.currentVersion {
            // A newer build wrote it: fail closed, but leave it for that build.
            throw NodeMarkStoreError.corrupt
        }
        do {
            let stored = try JSONDecoder().decode(Stored.self, from: data)
            guard stored.version == Self.currentVersion else { throw NodeMarkStoreError.corrupt }
            return Set(stored.nodes)
        } catch {
            moveAside()
            throw NodeMarkStoreError.corrupt
        }
    }

    public func save(_ nodes: Set<UInt32>) async throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(Stored(version: Self.currentVersion, nodes: nodes.sorted()))
        let directory = url.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        try Self.writeOwnerOnly(data, to: url)
    }

    private func hasQuarantinedFile() -> Bool {
        let prefix = url.lastPathComponent + ".corrupt-"
        let names = (try? FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)) ?? []
        return names.contains { $0.hasPrefix(prefix) }
    }

    // Copy of `FileAppStateStore.writeOwnerOnly` (decisions P3-6: not extracted, that file is not
    // ours to change here). Temp file created 0600, synced, then renamed over `url`.
    private static func writeOwnerOnly(_ data: Data, to url: URL) throws {
        let temp = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).tmp-\(UUID().uuidString)")
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw posixError() }
        var isOpen = true
        do {
            guard fchmod(fd, 0o600) == 0 else { throw posixError() }
            #if os(iOS) || os(tvOS) || os(watchOS) || os(visionOS)
            try FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: temp.path)
            #endif
            try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                var offset = 0
                while offset < raw.count {
                    let n = write(fd, raw.baseAddress! + offset, raw.count - offset)
                    if n < 0 {
                        if errno == EINTR { continue }
                        throw posixError()
                    }
                    offset += n
                }
            }
            guard fsync(fd) == 0 else { throw posixError() }
            isOpen = false
            guard close(fd) == 0 else { throw posixError() }
            guard rename(temp.path, url.path) == 0 else { throw posixError() }
        } catch {
            if isOpen { close(fd) }
            unlink(temp.path)
            throw error
        }
    }

    private static func posixError() -> Error {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    private func moveAside() {
        let fm = FileManager.default
        let directory = url.deletingLastPathComponent()
        let base = url.lastPathComponent + ".corrupt-\(clock.nowMs())"
        var aside = directory.appendingPathComponent(base)
        var n = 1
        while fm.fileExists(atPath: aside.path) {
            aside = directory.appendingPathComponent("\(base)-\(n)")
            n += 1
        }
        do {
            try fm.moveItem(at: url, to: aside)
        } catch {
            // Keep the evidence even if the move fails; losing it beats refusing to start.
            try? fm.copyItem(at: url, to: aside)
        }
        pruneCorruptFiles()
    }

    /// Keeps the newest `keptCorruptFiles` quarantined files.
    private func pruneCorruptFiles() {
        let fm = FileManager.default
        let directory = url.deletingLastPathComponent()
        let prefix = url.lastPathComponent + ".corrupt-"
        guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else { return }
        // `<ms>` or `<ms>-<n>`; anything else is not ours and is left alone.
        let ours: [(ms: Int64, n: Int, name: String)] = names.compactMap { name in
            guard name.hasPrefix(prefix) else { return nil }
            let parts = name.dropFirst(prefix.count).split(separator: "-", omittingEmptySubsequences: false)
            guard let ms = parts.first.flatMap({ Int64($0) }) else { return nil }
            if parts.count == 1 { return (ms, 0, name) }
            guard parts.count == 2, let n = Int(parts[1]) else { return nil }
            return (ms, n, name)
        }
        for old in ours.sorted(by: { ($0.ms, $0.n) > ($1.ms, $1.n) }).dropFirst(Self.keptCorruptFiles) {
            try? fm.removeItem(at: directory.appendingPathComponent(old.name))
        }
    }
}
