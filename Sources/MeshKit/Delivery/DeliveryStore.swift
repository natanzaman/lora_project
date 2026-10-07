import Foundation

/// A text we received and still owe the sender a receipt for.
public struct PendingReceipt: Sendable, Codable, Equatable {
    public var fromNode: UInt32
    public var msgId: UInt64
    /// First arrival; bounds how long we hold it (max delay, max age).
    public var firstArrivedAtMs: Int64
    /// Latest arrival (duplicates refresh it); drives the debounce.
    public var lastArrivedAtMs: Int64

    public init(fromNode: UInt32, msgId: UInt64, firstArrivedAtMs: Int64, lastArrivedAtMs: Int64? = nil) {
        self.fromNode = fromNode
        self.msgId = msgId
        self.firstArrivedAtMs = firstArrivedAtMs
        self.lastArrivedAtMs = lastArrivedAtMs ?? firstArrivedAtMs
    }
}

/// Everything the engine persists.
public struct DeliverySnapshot: Sendable, Codable, Equatable {
    public static let currentVersion = 1

    public var version: Int
    /// Oldest first.
    public var outbound: [OutboundMessage]
    public var pendingReceipts: [PendingReceipt]
    public var replayWindow: ReplayWindow

    public init(
        version: Int = DeliverySnapshot.currentVersion,
        outbound: [OutboundMessage] = [],
        pendingReceipts: [PendingReceipt] = [],
        replayWindow: ReplayWindow = ReplayWindow()
    ) {
        self.version = version
        self.outbound = outbound
        self.pendingReceipts = pendingReceipts
        self.replayWindow = replayWindow
    }
}

/// Durable home for the outbound queue, pending receipts and replay window.
public protocol DeliveryStore: Sendable {
    /// `nil` when nothing is stored yet. Throw only when the store cannot be read
    /// right now: the engine then retries and writes nothing until a load succeeds.
    func load() async throws -> DeliverySnapshot?
    func save(_ snapshot: DeliverySnapshot) async throws
}

/// For tests and previews; lives only as long as the object.
public actor InMemoryDeliveryStore: DeliveryStore {
    public private(set) var snapshot: DeliverySnapshot?
    public private(set) var saveCount = 0

    public init(snapshot: DeliverySnapshot? = nil) {
        self.snapshot = snapshot
    }

    public func load() async throws -> DeliverySnapshot? { snapshot }

    public func save(_ snapshot: DeliverySnapshot) async throws {
        self.snapshot = snapshot
        saveCount += 1
    }
}

/// One JSON file, written atomically (temp file then replace).
///
/// A file that reads but does not decode (or has another version) is moved to
/// `<name>.corrupt-<ms>` and treated as empty: the app starts, and the bad file
/// stays for diagnosis. A file that cannot be read at all (permissions, data
/// protection while locked, I/O error) throws instead: it may be fine later,
/// and quarantining it would throw the queue and replay window away.
public actor FileDeliveryStore: DeliveryStore {
    public let url: URL
    private let clock: MeshClock

    public init(url: URL, clock: MeshClock = SystemClock()) {
        self.url = url
        self.clock = clock
    }

    public func load() async throws -> DeliverySnapshot? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        do {
            let snapshot = try JSONDecoder().decode(DeliverySnapshot.self, from: data)
            guard snapshot.version == DeliverySnapshot.currentVersion else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return snapshot
        } catch {
            moveAside()
            return nil
        }
    }

    public func save(_ snapshot: DeliverySnapshot) async throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(snapshot)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // `.atomic` writes a temp file in the same directory and renames it over `url`.
        try data.write(to: url, options: .atomic)
    }

    private func moveAside() {
        let fm = FileManager.default
        let aside = url.deletingLastPathComponent()
            .appendingPathComponent(url.lastPathComponent + ".corrupt-\(clock.nowMs())")
        do {
            try fm.moveItem(at: url, to: aside)
        } catch {
            // Keep the evidence even if the move fails; losing it beats refusing to start.
            try? fm.copyItem(at: url, to: aside)
        }
    }
}
