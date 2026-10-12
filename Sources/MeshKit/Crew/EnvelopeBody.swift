import Foundation

/// Exact error identifiers from spec section 7 (they appear in vectors).
public enum EnvelopeError: String, Error, Sendable, Equatable {
    case malformed
    case unsupportedVersion
    case unknownType
    case badNonceLength
    case keyIdMismatch
    case ciphertextTooShort
    case authFailed
    case malformedBody
    case invalidBody
    case payloadTooLarge
}

/// One acknowledged message: sender node and the numeric msgId (BE reading of its nonce[0..<8]).
public struct Receipt: Sendable, Equatable, Codable {
    public var fromNode: UInt32
    public var msgId: UInt64

    public init(fromNode: UInt32 = 0, msgId: UInt64 = 0) {
        self.fromNode = fromNode
        self.msgId = msgId
    }
}

public struct TextMessage: Sendable, Equatable, Codable {
    public var sentAtMs: Int64
    public var text: String
    /// The text this one answers (spec 5). `nil` is "not a reply"; a zero `Receipt` is a present
    /// (if meaningless) reference, so the type keeps the two apart.
    public var replyTo: Receipt?

    public init(sentAtMs: Int64 = 0, text: String = "", replyTo: Receipt? = nil) {
        self.sentAtMs = sentAtMs
        self.text = text
        self.replyTo = replyTo
    }
}

public struct ReceiptBatch: Sendable, Equatable, Codable {
    public var sentAtMs: Int64
    /// Texts this member received.
    public var receipts: [Receipt]
    /// Texts this member has read (each also means delivered). Spec 5: 1 to 10 entries in total.
    public var reads: [Receipt]

    public init(sentAtMs: Int64 = 0, receipts: [Receipt] = [], reads: [Receipt] = []) {
        self.sentAtMs = sentAtMs
        self.receipts = receipts
        self.reads = reads
    }

    private enum CodingKeys: String, CodingKey { case sentAtMs, receipts, reads }

    /// JSON written before `reads` existed has no such key: no reads.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sentAtMs = try c.decode(Int64.self, forKey: .sentAtMs)
        receipts = try c.decode([Receipt].self, forKey: .receipts)
        reads = try c.decodeIfPresent([Receipt].self, forKey: .reads) ?? []
    }
}

public struct RosterAnnounce: Sendable, Equatable, Codable {
    public var sentAtMs: Int64
    public var uid: String
    public var displayName: String
    public var nodeNum: UInt32

    public init(sentAtMs: Int64 = 0, uid: String = "", displayName: String = "", nodeNum: UInt32 = 0) {
        self.sentAtMs = sentAtMs
        self.uid = uid
        self.displayName = displayName
        self.nodeNum = nodeNum
    }
}

/// The decrypted payload of a `FestyEnvelope` (spec section 5).
public enum EnvelopeBody: Sendable, Equatable, Codable {
    case text(TextMessage)
    case receipts(ReceiptBatch)
    case rosterAnnounce(RosterAnnounce)

    /// Every body starts with `sent_at_ms` so one freshness check covers all types.
    public var sentAtMs: Int64 {
        switch self {
        case .text(let b): return b.sentAtMs
        case .receipts(let b): return b.sentAtMs
        case .rosterAnnounce(let b): return b.sentAtMs
        }
    }

    /// Upper bound (exclusive) for `sentAtMs`: keeps its varint at 6 bytes (size budget).
    static let sentAtMsLimit: Int64 = 1 << 42

    /// Applies the spec section 5 limits. Run both before sealing and after opening.
    public func validate() throws {
        guard sentAtMs >= 0, sentAtMs < Self.sentAtMsLimit else { throw EnvelopeError.invalidBody }
        switch self {
        case .text(let b):
            // A reply carries a reference, so its text is capped lower (spec 5, 6.2).
            let cap = b.replyTo == nil ? CrewCipher.maxTextBytes : CrewCipher.maxReplyTextBytes
            try Self.require(length: b.text.utf8.count, in: 1...cap)
        case .receipts(let b):
            try Self.require(length: b.receipts.count + b.reads.count, in: 1...CrewCipher.maxReceipts)
        case .rosterAnnounce(let b):
            try Self.require(length: b.uid.utf8.count, in: 1...CrewCipher.maxUidBytes)
            try Self.require(length: b.displayName.utf8.count, in: 1...CrewCipher.maxDisplayNameBytes)
            guard b.nodeNum != 0 else { throw EnvelopeError.invalidBody }
        }
    }

    private static func require(length: Int, in range: ClosedRange<Int>) throws {
        guard range.contains(length) else { throw EnvelopeError.invalidBody }
    }
}
