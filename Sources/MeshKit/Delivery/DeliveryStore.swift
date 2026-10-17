import Foundation

/// A text we received and still owe the sender a receipt for.
public struct PendingReceipt: Sendable, Codable, Equatable {
    public var fromNode: UInt32
    public var msgId: UInt64
    /// First arrival; bounds how long we hold it (max delay, max age).
    public var firstArrivedAtMs: Int64
    /// Latest arrival (duplicates refresh it); drives the debounce.
    public var lastArrivedAtMs: Int64
    /// The user has read the text: the entry carries a `reads` entry.
    public var read: Bool
    /// With `read`: the pair also goes out in `receipts` of the same envelope (spec 11, Upgrade and
    /// Re-receipt), for a client that does not know `reads`. False for `read == false`.
    public var withReceipt: Bool

    public init(
        fromNode: UInt32, msgId: UInt64, firstArrivedAtMs: Int64, lastArrivedAtMs: Int64? = nil,
        read: Bool = false, withReceipt: Bool = false
    ) {
        self.fromNode = fromNode
        self.msgId = msgId
        self.firstArrivedAtMs = firstArrivedAtMs
        self.lastArrivedAtMs = lastArrivedAtMs ?? firstArrivedAtMs
        self.read = read
        self.withReceipt = read && withReceipt
    }

    /// Goes out in `receipts`.
    var carriesReceipt: Bool { !read || withReceipt }
    /// Entries it takes in an envelope (a pair in both lists counts twice, spec 11).
    var entryCount: Int { read && withReceipt ? 2 : 1 }
    var pair: Receipt { Receipt(fromNode: fromNode, msgId: msgId) }

    private enum CodingKeys: String, CodingKey {
        case fromNode, msgId, firstArrivedAtMs, lastArrivedAtMs, read, withReceipt
    }

    /// Files from before read receipts have no `read`: a plain receipt. A `read` without
    /// `withReceipt` (files from before the pair went out in both lists) stays reads-only.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        fromNode = try c.decode(UInt32.self, forKey: .fromNode)
        msgId = try c.decode(UInt64.self, forKey: .msgId)
        firstArrivedAtMs = try c.decode(Int64.self, forKey: .firstArrivedAtMs)
        lastArrivedAtMs = try c.decode(Int64.self, forKey: .lastArrivedAtMs)
        read = try c.decodeIfPresent(Bool.self, forKey: .read) ?? false
        let both = try c.decodeIfPresent(Bool.self, forKey: .withReceipt) ?? false
        withReceipt = read && both
    }
}

/// Everything the engine persists.
public struct DeliverySnapshot: Sendable, Codable, Equatable {
    /// Written by every save. Any persisted field that changes the sealed plaintext of a retried
    /// text (or otherwise lets an older build do something unsafe with the file) bumps this, so that
    /// build quarantines the file instead of reading it half-understood: an older build that dropped
    /// `reply_to` would re-seal the text under the same nonce (AES-GCM nonce reuse). Version 3 adds
    /// event records (`OutboundMessage.event`), which a version 2 build would re-seal as an empty
    /// text under the event's nonce. Version 4 stores each record's body as a tagged `payload`
    /// (`MessagePayload`) in place of the top-level `text` and `event`, which a version 3 build
    /// cannot decode. Version 1 to 3 files still load, with defaults (no events before 3).
    public static let currentVersion = 4

    public var version: Int
    /// Oldest first.
    public var outbound: [OutboundMessage]
    public var pendingReceipts: [PendingReceipt]
    public var replayWindow: ReplayWindow
    /// Texts a read entry was already sent for, newest last, at most `maxPendingReceipts` (500):
    /// the "at most one read entry per text" rule must survive a restart (spec 11).
    public var readPairs: [Receipt]

    public init(
        version: Int = DeliverySnapshot.currentVersion,
        outbound: [OutboundMessage] = [],
        pendingReceipts: [PendingReceipt] = [],
        replayWindow: ReplayWindow = ReplayWindow(),
        readPairs: [Receipt] = []
    ) {
        self.version = version
        self.outbound = outbound
        self.pendingReceipts = pendingReceipts
        self.replayWindow = replayWindow
        self.readPairs = readPairs
    }

    private enum CodingKeys: String, CodingKey {
        case version, outbound, pendingReceipts, replayWindow, readPairs
    }

    /// Stored timestamps must lie in `0..<maxStoredMs` (2^53: exact in a double, far past
    /// any real clock), so the engine's plain Int64 arithmetic on them can never overflow.
    public static let maxStoredMs: Int64 = 1 << 53
    /// Generous bound on stored counters; the engine's own limits are far lower.
    public static let maxStoredCount = 1_000

    /// A stored replay window that fails validation is replaced by an empty one
    /// (spec section 9) without throwing away the queue and pending receipts. An
    /// out-of-range record or receipt makes the whole snapshot corrupt instead.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decode(Int.self, forKey: .version)
        outbound = try c.decode([OutboundMessage].self, forKey: .outbound)
        pendingReceipts = try c.decode([PendingReceipt].self, forKey: .pendingReceipts)
        replayWindow = (try? c.decode(ReplayWindow.self, forKey: .replayWindow)) ?? ReplayWindow()
        readPairs = try c.decodeIfPresent([Receipt].self, forKey: .readPairs) ?? []

        func ms(_ v: Int64) -> Bool { v >= 0 && v < Self.maxStoredMs }
        func count(_ v: Int) -> Bool { v >= 0 && v <= Self.maxStoredCount }
        for m in outbound {
            guard ms(m.sentAtMs), ms(m.updatedAtMs), m.nextAttemptAtMs.map(ms) ?? true,
                  m.handedAtMs.map(ms) ?? true, m.heardAtMs.map(ms) ?? true,
                  m.recipients.allSatisfy({ ($0.deliveredAtMs.map(ms) ?? true) && ($0.readAtMs.map(ms) ?? true) }),
                  count(m.attempts), count(m.rejectCount) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .outbound, in: c, debugDescription: "outbound record out of range")
            }
        }
        for p in pendingReceipts where !(ms(p.firstArrivedAtMs) && ms(p.lastArrivedAtMs)) {
            throw DecodingError.dataCorruptedError(
                forKey: .pendingReceipts, in: c, debugDescription: "pending receipt out of range")
        }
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
/// The file holds message texts and the crew's traffic history, so it is owner-only
/// (0600, in a 0700 directory when the store creates it) and, on iOS, protected
/// until first unlock. Every write creates a fresh 0600 temp file and renames it
/// over the old one, so the mode never depends on what was there before.
///
/// A file that reads but does not decode (or has another version) is moved to
/// `<name>.corrupt-<ms>` and treated as empty: the app starts, and the bad file
/// stays for diagnosis (the newest `keptCorruptFiles` only). A file that cannot be
/// read at all (permissions, data protection while locked, I/O error) throws
/// instead: it may be fine later, and quarantining it would throw the queue and
/// replay window away.
public actor FileDeliveryStore: DeliveryStore {
    public static let keptCorruptFiles = 3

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
            guard (1...DeliverySnapshot.currentVersion).contains(snapshot.version) else {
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
        let directory = url.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: directory.path) {
            // The attributes also apply to every intermediate directory created.
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        try Self.writeOwnerOnly(data, to: url)
    }

    /// Temp file created 0600 next to `url`, synced, then renamed over it (atomic replace).
    private static func writeOwnerOnly(_ data: Data, to url: URL) throws {
        let temp = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).tmp-\(UUID().uuidString)")
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw posixError() }
        var isOpen = true
        do {
            // The umask can only clear bits; this makes the mode exact.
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
            // Accepted replay-window entries must be durable before they are acted on.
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
        // Whoever wrote the bad file, the copy we keep is owner-only like the live one.
        chmod(aside.path, 0o600)
        pruneCorruptFiles()
    }

    /// Keeps the newest `keptCorruptFiles` quarantined files, so a store that keeps
    /// getting corrupted cannot fill the disk.
    private func pruneCorruptFiles() {
        let fm = FileManager.default
        let directory = url.deletingLastPathComponent()
        let prefix = url.lastPathComponent + ".corrupt-"
        guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else { return }
        // `<ms>` or `<ms>-<n>`; anything else is not ours and is left alone.
        let ours: [(ms: Int64, n: Int, name: String)] = names.compactMap { name in
            guard name.hasPrefix(prefix) else { return nil }
            let parts = name.dropFirst(prefix.count).split(separator: "-", omittingEmptySubsequences: false)
            guard let ms = parts.first.flatMap({ Int64($0) }), parts.count <= 2 else { return nil }
            let n = parts.count == 2 ? Int(parts[1]) : 0
            guard let n else { return nil }
            return (ms, n, name)
        }
        let oldestFirst = ours.sorted { ($0.ms, $0.n) < ($1.ms, $1.n) }
        for old in oldestFirst.dropLast(Self.keptCorruptFiles) {
            try? fm.removeItem(at: directory.appendingPathComponent(old.name))
        }
    }
}
