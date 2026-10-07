import Foundation

/// Exact verdict strings from spec section 9.
public enum ReplayVerdict: String, Sendable, Equatable, Codable {
    case accept, stale, future, duplicate
}

/// Bounded cache of seen `(fromNode, msgId)` pairs (spec section 9).
///
/// Call `check` only after `CrewCipher.open` succeeded: a message that fails
/// to open must never touch the window.
public struct ReplayWindow: Sendable, Codable, Equatable {
    /// A message exactly this old is still accepted (24 h).
    public static let maxAgeMs: Int64 = 86_400_000
    /// A message exactly this far ahead is still accepted (10 min).
    public static let maxFutureMs: Int64 = 600_000

    private struct Key: Hashable {
        var fromNode: UInt32
        var msgId: UInt64
    }

    private struct Entry: Codable, Equatable {
        var fromNode: UInt32
        var msgId: UInt64
        var sentAtMs: Int64
        /// Insertion order; breaks eviction ties on equal `sentAtMs`.
        var seq: UInt64
    }

    public let capacity: Int
    private var entries: [Key: Entry] = [:]
    private var nextSeq: UInt64 = 0

    /// Capacity 0 (store nothing) exists for tests only; a stored window with it is rejected on load.
    public init(capacity: Int = 4096) {
        self.capacity = max(0, capacity)
    }

    /// Number of stored pairs.
    public var count: Int { entries.count }

    public mutating func check(fromNode: UInt32, msgId: UInt64, sentAtMs: Int64, nowMs: Int64) -> ReplayVerdict {
        // Saturating arithmetic: hostile timestamps must not trap.
        let oldest = Self.saturatingAdd(nowMs, -Self.maxAgeMs)
        let newest = Self.saturatingAdd(nowMs, Self.maxFutureMs)

        // 1. Expire.
        entries = entries.filter { $0.value.sentAtMs >= oldest }
        // 2. Stale.
        if sentAtMs < oldest { return .stale }
        // 3. Future.
        if sentAtMs > newest { return .future }
        // 4. Duplicate.
        let key = Key(fromNode: fromNode, msgId: msgId)
        if entries[key] != nil { return .duplicate }
        // 5. Insert, then evict the smallest (sentAtMs, seq) while over capacity.
        entries[key] = Entry(fromNode: fromNode, msgId: msgId, sentAtMs: sentAtMs, seq: nextSeq)
        nextSeq &+= 1
        while entries.count > capacity {
            guard let victim = entries.min(by: {
                ($0.value.sentAtMs, $0.value.seq) < ($1.value.sentAtMs, $1.value.seq)
            }) else { break }
            entries.removeValue(forKey: victim.key)
        }
        return .accept
    }

    private static func saturatingAdd(_ a: Int64, _ b: Int64) -> Int64 {
        let (r, overflow) = a.addingReportingOverflow(b)
        guard overflow else { return r }
        return b < 0 ? Int64.min : Int64.max
    }

    // MARK: Codable (entries as a flat list: struct keys make poor JSON dictionaries)

    /// No real window gets near this; above it, `&+=` could wrap within reach.
    static let maxStoredNextSeq = UInt64(Int64.max)

    private enum CodingKeys: String, CodingKey {
        case capacity, nextSeq, entries
    }

    /// A stored window is validated, never trusted (spec section 9): anything that
    /// could make a later `check` misbehave throws, and the caller starts empty.
    /// Sequence numbers must be unique and below `nextSeq`, or new entries could
    /// tie with or sort before stored ones and change eviction order, and
    /// `nextSeq` must be at most 2^63 - 1 so later increments can never wrap.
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
        var entries: [Key: Entry] = [:]
        var seqs = Set<UInt64>()
        for e in list {
            guard e.seq < nextSeq else {
                throw DecodingError.dataCorruptedError(forKey: .nextSeq, in: c, debugDescription: "entry seq not below nextSeq")
            }
            guard seqs.insert(e.seq).inserted else {
                throw DecodingError.dataCorruptedError(forKey: .entries, in: c, debugDescription: "duplicate seq")
            }
            guard entries.updateValue(e, forKey: Key(fromNode: e.fromNode, msgId: e.msgId)) == nil else {
                throw DecodingError.dataCorruptedError(forKey: .entries, in: c, debugDescription: "duplicate (fromNode, msgId)")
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
