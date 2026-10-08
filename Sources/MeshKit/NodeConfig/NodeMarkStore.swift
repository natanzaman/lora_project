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
    /// The file was not a mark file of a version this build knows. It was moved aside; the next
    /// load starts empty, so the caller must treat this one as "marks unknown".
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

/// A JSON file written atomically. A file that does not decode (or has another version) is moved
/// aside like `FileDeliveryStore` does and reported as `NodeMarkStoreError.corrupt`: unlike the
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

    public func load() async throws -> Set<UInt32> {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        // An unreadable file (permissions, I/O) throws as it is: it may be fine later.
        let data = try Data(contentsOf: url)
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
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try data.write(to: url, options: .atomic)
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
