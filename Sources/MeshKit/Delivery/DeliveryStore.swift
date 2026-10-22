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
    /// Draft 10: the crew key the text was opened with; its receipt goes out sealed with that key
    /// (spec 11, Draft 10). A file from before version 5 has none: it decodes as 0, a placeholder
    /// `DeliverySnapshot.migrated(legacyCrewKeyId:)` replaces.
    public var crewKeyId: UInt32
    /// A duplicate of the text arrived while this was owed (or this is the receipt a duplicate queued):
    /// a re-receipt is never suppressed (spec 11, Draft 10), and that must hold after a restart. A file
    /// from before this field has none: false.
    public var reReceipt: Bool

    public init(
        fromNode: UInt32, msgId: UInt64, firstArrivedAtMs: Int64, lastArrivedAtMs: Int64? = nil,
        read: Bool = false, withReceipt: Bool = false, crewKeyId: UInt32 = 0, reReceipt: Bool = false
    ) {
        self.fromNode = fromNode
        self.msgId = msgId
        self.firstArrivedAtMs = firstArrivedAtMs
        self.lastArrivedAtMs = lastArrivedAtMs ?? firstArrivedAtMs
        self.read = read
        self.withReceipt = read && withReceipt
        self.crewKeyId = crewKeyId
        self.reReceipt = reReceipt
    }

    /// Goes out in `receipts`.
    var carriesReceipt: Bool { !read || withReceipt }
    /// Entries it takes in an envelope (a pair in both lists counts twice, spec 11).
    var entryCount: Int { read && withReceipt ? 2 : 1 }
    var pair: Receipt { Receipt(fromNode: fromNode, msgId: msgId) }

    private enum CodingKeys: String, CodingKey {
        case fromNode, msgId, firstArrivedAtMs, lastArrivedAtMs, read, withReceipt, crewKeyId, reReceipt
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
        crewKeyId = try c.decodeIfPresent(UInt32.self, forKey: .crewKeyId) ?? 0
        reReceipt = try c.decodeIfPresent(Bool.self, forKey: .reReceipt) ?? false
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
    /// cannot decode. Version 5 (Draft 10) keys the replay window (`keyedReplayWindow`), gives each
    /// record an `audience` and each pending receipt a `crewKeyId`: a version 4 build would ignore
    /// them and could re-open a replay hole, so it quarantines the file instead. Version 1 to 4
    /// files still load, with defaults (no events before 3); `migrated(legacyCrewKeyId:)` makes them
    /// version 5.
    public static let currentVersion = 5

    /// What the legacy (Draft 9) engine writes. Its data is single-key, with placeholder key ids, which
    /// the first Draft 10 load re-keys (`migrated(legacyCrewKeyId:)`); a version 5 file from it would
    /// pass for a keyed one and be purged as a departed crew.
    public static let legacyEngineVersion = 4

    public var version: Int
    /// Oldest first.
    public var outbound: [OutboundMessage]
    public var pendingReceipts: [PendingReceipt]
    /// The Draft 9 window, used by the engine's legacy single-key mode. A Draft 10 engine uses
    /// `keyedReplayWindow` and leaves this empty.
    public var replayWindow: ReplayWindow
    /// The Draft 10 window (spec 9), one for all keys; entries are `(role, keyId, fromNode, msgId)`.
    public var keyedReplayWindow: KeyedReplayWindow
    /// Texts a read entry was already sent for, newest last, at most `maxPendingReceipts` (500):
    /// the "at most one read entry per text" rule must survive a restart (spec 11).
    public var readPairs: [Receipt]

    public init(
        version: Int = DeliverySnapshot.currentVersion,
        outbound: [OutboundMessage] = [],
        pendingReceipts: [PendingReceipt] = [],
        replayWindow: ReplayWindow = ReplayWindow(),
        readPairs: [Receipt] = [],
        keyedReplayWindow: KeyedReplayWindow = KeyedReplayWindow()
    ) {
        self.version = version
        self.outbound = outbound
        self.pendingReceipts = pendingReceipts
        self.replayWindow = replayWindow
        self.readPairs = readPairs
        self.keyedReplayWindow = keyedReplayWindow
    }

    private enum CodingKeys: String, CodingKey {
        case version, outbound, pendingReceipts, replayWindow, readPairs, keyedReplayWindow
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
        // Same rule for the keyed window (spec 9, Draft 10): invalid or absent -> empty, queue kept.
        keyedReplayWindow = (try? c.decodeIfPresent(KeyedReplayWindow.self, forKey: .keyedReplayWindow)) ?? KeyedReplayWindow()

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

extension DeliverySnapshot {
    /// A version 1 to 4 snapshot as version 5 (decision 4a): the Draft 9 window's entries become
    /// `(crew, legacyCrewKeyId)` entries of the keyed window, every record's audience becomes
    /// `.crew(legacyCrewKeyId)` and every pending receipt gets that crew key id, because those files
    /// belonged to one crew's key. Pure; a snapshot already at version 5 or later is returned as is.
    /// `replayWindow` is left untouched for the engine's legacy mode.
    public func migrated(legacyCrewKeyId: UInt32) -> DeliverySnapshot {
        guard version < 5 else { return self }
        var out = self
        out.version = 5
        out.keyedReplayWindow = Self.rekeyed(replayWindow, crewKeyId: legacyCrewKeyId)
        for i in out.outbound.indices { out.outbound[i].audience = .crew(keyId: legacyCrewKeyId) }
        for i in out.pendingReceipts.indices { out.pendingReceipts[i].crewKeyId = legacyCrewKeyId }
        return out
    }

    /// `ReplayWindow` keeps its entries private, so the re-key goes through its (stable, validated)
    /// JSON shape: each entry gains `role` and `keyId`; the capacity becomes the Draft 10 one. A window
    /// that cannot be re-keyed is empty (spec 9: discard, never trust).
    private static func rekeyed(_ window: ReplayWindow, crewKeyId: UInt32) -> KeyedReplayWindow {
        guard window.count > 0,
              let data = try? JSONEncoder().encode(window),
              var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let entries = object["entries"] as? [[String: Any]] else { return KeyedReplayWindow() }
        object["capacity"] = KeyedReplayWindow.defaultCapacity
        object["entries"] = entries.map { entry -> [String: Any] in
            var e = entry
            e["role"] = KeyRole.Kind.crew.rawValue
            e["keyId"] = crewKeyId
            return e
        }
        guard let rekeyed = try? JSONSerialization.data(withJSONObject: object),
              let keyed = try? JSONDecoder().decode(KeyedReplayWindow.self, from: rekeyed) else {
            return KeyedReplayWindow()
        }
        return keyed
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

/// One JSON file, written atomically through `AtomicJSONFile` (temp file then replace).
///
/// The file holds message texts and the crew's traffic history, so it is owner-only
/// (0600, in a 0700 directory when the store creates it) and, on iOS, protected
/// until first unlock. Every write creates a fresh 0600 temp file and renames it
/// over the old one, so the mode never depends on what was there before. The temp
/// file is synced first: accepted replay-window entries must be durable before they
/// are acted on.
///
/// A file that reads but does not decode (or has another version, newer included) is
/// moved to `<name>.corrupt-<ms>` and treated as empty: the app starts, and the bad file
/// stays for diagnosis (the newest `keptCorruptFiles` only). A file that cannot be
/// read at all (permissions, data protection while locked, I/O error) throws
/// instead: it may be fine later, and quarantining it would throw the queue and
/// replay window away.
public actor FileDeliveryStore: DeliveryStore {
    public static let keptCorruptFiles = 3

    public let url: URL
    private let file: AtomicJSONFile

    /// The crew key id a version 1 to 4 file belonged to (one file per crew key before Draft 10), so
    /// `load` can migrate it (`DeliverySnapshot.migrated`). Nil keeps such a file as it is.
    private let legacyCrewKeyId: UInt32?

    public init(url: URL, clock: MeshClock = SystemClock(), legacyCrewKeyId: UInt32? = nil) {
        self.legacyCrewKeyId = legacyCrewKeyId
        self.url = url
        self.file = AtomicJSONFile(url: url, clock: clock, keptCorruptFiles: Self.keptCorruptFiles)
    }

    public func load() async throws -> DeliverySnapshot? {
        // A read error throws as it is, before any quarantine.
        guard let data = try file.read() else { return nil }
        do {
            let snapshot = try JSONDecoder().decode(DeliverySnapshot.self, from: data)
            guard (1...DeliverySnapshot.currentVersion).contains(snapshot.version) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            if let legacyCrewKeyId { return snapshot.migrated(legacyCrewKeyId: legacyCrewKeyId) }
            return snapshot
        } catch {
            file.quarantine()
            return nil
        }
    }

    public func save(_ snapshot: DeliverySnapshot) async throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try file.write(encoder.encode(snapshot))
    }
}
