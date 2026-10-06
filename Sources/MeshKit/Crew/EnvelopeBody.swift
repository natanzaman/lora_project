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

    public init(sentAtMs: Int64 = 0, text: String = "") {
        self.sentAtMs = sentAtMs
        self.text = text
    }
}

public struct ReceiptBatch: Sendable, Equatable, Codable {
    public var sentAtMs: Int64
    public var receipts: [Receipt]

    public init(sentAtMs: Int64 = 0, receipts: [Receipt] = []) {
        self.sentAtMs = sentAtMs
        self.receipts = receipts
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
            try Self.require(length: b.text.utf8.count, in: 1...CrewCipher.maxTextBytes)
        case .receipts(let b):
            try Self.require(length: b.receipts.count, in: 1...CrewCipher.maxReceipts)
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
