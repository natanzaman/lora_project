import Foundation

/// The key that opened an envelope, as the Draft 10 replay window names it (spec
/// section 9, Draft 10): its role kind and `keyId`. No two held keys of one role share
/// a `keyId` (16.1), so this names exactly one key.
public struct ReplayKey: Sendable, Hashable, Codable {
    public var role: KeyRole.Kind
    public var keyId: UInt32

    public init(role: KeyRole.Kind, keyId: UInt32) {
        self.role = role
        self.keyId = keyId
    }
}

/// The Draft 10 replay window (spec section 9, Draft 10): one bounded cache for all
/// keys, whose entry identity is `(role, keyId, fromNode, msgId)`. The steps,
/// constants and verdicts are those of `ReplayWindow`; eviction runs over all entries
/// together, whatever their key, so a flood under one key can evict another key's
/// entries (no per-key share, as the spec requires).
///
/// Call `check` only after the envelope opened and passed the audience check (16.4):
/// a failure of any kind must never touch the window.
public struct KeyedReplayWindow: Sendable, Codable, Equatable {
    /// `CAPACITY` of a Draft 10 client (spec sections 9 and 12).
    public static let defaultCapacity = 16384
    public static let maxAgeMs = ReplayWindow.maxAgeMs
    public static let maxFutureMs = ReplayWindow.maxFutureMs

    private struct Identity: Hashable {
        var key: ReplayKey
        var fromNode: UInt32
        var msgId: UInt64
    }

    private struct Entry: Codable, Equatable {
        var role: KeyRole.Kind
        var keyId: UInt32
        var fromNode: UInt32
        var msgId: UInt64
        var sentAtMs: Int64
        /// Insertion order over all keys; breaks eviction ties on equal `sentAtMs`.
        var seq: UInt64

        var identity: Identity {
            Identity(key: ReplayKey(role: role, keyId: keyId), fromNode: fromNode, msgId: msgId)
        }
    }

    public let capacity: Int
    private var entries: [Identity: Entry] = [:]
    private var nextSeq: UInt64 = 0

    /// Capacity 0 (store nothing) exists for tests only; a stored window with it is rejected on load.
    public init(capacity: Int = KeyedReplayWindow.defaultCapacity) {
        self.capacity = max(0, capacity)
    }

    /// Number of stored entries, over all keys.
    public var count: Int { entries.count }

    /// Section 9 steps 1 to 5 with the Draft 10 identity: `duplicate` only for an entry
    /// with the same key and pair; the same pair under another key is a new entry.
    public mutating func check(
        key: ReplayKey, fromNode: UInt32, msgId: UInt64, sentAtMs: Int64, nowMs: Int64
    ) -> ReplayVerdict {
        // Saturating arithmetic: hostile timestamps must not trap.
        let oldest = Self.saturatingAdd(nowMs, -Self.maxAgeMs)
        let newest = Self.saturatingAdd(nowMs, Self.maxFutureMs)

        // 1. Expire, over every key.
        entries = entries.filter { $0.value.sentAtMs >= oldest }
        // 2. Stale.
        if sentAtMs < oldest { return .stale }
        // 3. Future.
        if sentAtMs > newest { return .future }
        // 4. Duplicate: same key and pair only.
        let id = Identity(key: key, fromNode: fromNode, msgId: msgId)
        if entries[id] != nil { return .duplicate }
        // 5. Insert, then evict the smallest (sentAtMs, seq) over all keys while over capacity.
        entries[id] = Entry(
            role: key.role, keyId: key.keyId, fromNode: fromNode, msgId: msgId, sentAtMs: sentAtMs, seq: nextSeq
        )
        nextSeq &+= 1
        while entries.count > capacity {
            guard let victim = entries.min(by: {
                ($0.value.sentAtMs, $0.value.seq) < ($1.value.sentAtMs, $1.value.seq)
            }) else { break }
            entries.removeValue(forKey: victim.key)
        }
        return .accept
    }

    /// Checks an envelope that opened and passed the audience check, under the key that
    /// opened it (16.4 step 3). `fromNode` is the `MeshPacket.from` given to Open.
    public mutating func check(_ opened: OpenedAs, fromNode: UInt32, nowMs: Int64) -> ReplayVerdict {
        check(
            key: opened.replayKey, fromNode: fromNode, msgId: opened.envelope.msgId,
            sentAtMs: opened.envelope.body.sentAtMs, nowMs: nowMs
        )
    }

    private static func saturatingAdd(_ a: Int64, _ b: Int64) -> Int64 {
        let (r, overflow) = a.addingReportingOverflow(b)
        guard overflow else { return r }
        return b < 0 ? Int64.min : Int64.max
    }

    // MARK: Codable (entries as a flat list, like `ReplayWindow`)

    /// No real window gets near this; above it, `&+=` could wrap within reach.
    static let maxStoredNextSeq = UInt64(Int64.max)

    private enum CodingKeys: String, CodingKey {
        case capacity, nextSeq, entries
    }

    /// A stored window is validated, never trusted (spec section 9, Draft 10): entry
    /// count within capacity and no two entries with one identity, plus the sequence
    /// rules of `ReplayWindow` (unique, below `nextSeq`, `nextSeq` at most 2^63 - 1) so
    /// a later `check` evicts in the right order. Anything else throws; the caller
    /// starts empty.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let capacity = try c.decode(Int.self, forKey: .capacity)
        let nextSeq = try c.decode(UInt64.self, forKey: .nextSeq)
        let list = try c.decode([Entry].self, forKey: .entries)

        guard nextSeq <= Self.maxStoredNextSeq else {
            throw DecodingError.dataCorruptedError(forKey: .nextSeq, in: c, debugDescription: "nextSeq too large")
        }
        guard capacity > 0 else {
            throw DecodingError.dataCorruptedError(forKey: .capacity, in: c, debugDescription: "capacity must be positive")
        }
        guard list.count <= capacity else {
            throw DecodingError.dataCorruptedError(forKey: .entries, in: c, debugDescription: "more entries than capacity")
        }
        var entries: [Identity: Entry] = [:]
        var seqs = Set<UInt64>()
        for e in list {
            guard e.seq < nextSeq else {
                throw DecodingError.dataCorruptedError(forKey: .nextSeq, in: c, debugDescription: "entry seq not below nextSeq")
            }
            guard seqs.insert(e.seq).inserted else {
                throw DecodingError.dataCorruptedError(forKey: .entries, in: c, debugDescription: "duplicate seq")
            }
            guard entries.updateValue(e, forKey: e.identity) == nil else {
                throw DecodingError.dataCorruptedError(forKey: .entries, in: c, debugDescription: "duplicate identity")
            }
        }
        self.capacity = capacity
        self.nextSeq = nextSeq
        self.entries = entries
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(capacity, forKey: .capacity)
        try c.encode(nextSeq, forKey: .nextSeq)
        try c.encode(entries.values.sorted { $0.seq < $1.seq }, forKey: .entries)
    }
}
