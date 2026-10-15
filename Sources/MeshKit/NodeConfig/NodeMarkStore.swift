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

/// A JSON file through `AtomicJSONFile` (owner-only, synced, atomic). A file that does not decode is
/// moved aside like `FileDeliveryStore` does, and a file of a newer version is left in place; both
/// are reported as `NodeMarkStoreError.corrupt`, and so is every later load until a `save` succeeds:
/// unlike the delivery queue, an empty answer here would silently forget an open transaction.
public actor FileNodeMarkStore: NodeMarkStore {
    public static let currentVersion = 1
    public static let keptCorruptFiles = AtomicJSONFile.defaultKeptCorruptFiles

    private struct Stored: Codable {
        var version: Int
        var nodes: [UInt32]
    }

    public let url: URL
    private let file: AtomicJSONFile

    public init(url: URL, clock: MeshClock = SystemClock()) {
        self.url = url
        self.file = AtomicJSONFile(url: url, clock: clock, keptCorruptFiles: Self.keptCorruptFiles)
    }

    private struct VersionProbe: Decodable { var version: Int }

    public func load() async throws -> Set<UInt32> {
        // An unreadable file (permissions, I/O) throws as it is: it may be fine later.
        guard let data = try file.read() else {
            // `save` always leaves the file, so no file next to a quarantined one means no save
            // has succeeded since: the marks are still lost (also after a restart of the process).
            if file.hasQuarantinedFile() { throw NodeMarkStoreError.corrupt }
            return []
        }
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
            file.quarantine()
            throw NodeMarkStoreError.corrupt
        }
    }

    public func save(_ nodes: Set<UInt32>) async throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try file.write(encoder.encode(Stored(version: Self.currentVersion, nodes: nodes.sorted())))
    }
}
