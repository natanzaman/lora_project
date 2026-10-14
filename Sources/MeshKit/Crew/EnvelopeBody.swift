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

/// `EventKind` of `proto/festy_mesh.proto` (spec 5): the raw value is the wire value.
/// `UNSPECIFIED` (0) is never valid, so it has no case.
public enum EventKind: UInt32, Sendable, Codable, CaseIterable {
    case going = 1
    case maybe
    case here
    case checkedIn
    case cleared
    case message
    case sharingPaused
    case sharingResumed
}

/// A member's status on an app-level reference, a premade message, or a sharing change (spec 5).
/// Presence is by value: an empty `ref` and a `code` or `etaMin` of 0 are the absent field, as
/// `nil` is. Open always returns `nil` for an absent field, so compare opened bodies with `nil`.
public struct EventMessage: Sendable, Equatable, Codable {
    public var sentAtMs: Int64
    public var kind: EventKind
    /// Opaque to the protocol: UTF-8, 1 to 96 bytes, no control character; the app defines its grammar.
    public var ref: String?
    /// Premade message id, 1 to 65535; the catalogue is the app's.
    public var code: UInt32?
    /// Expected arrival, minutes after `sentAtMs`, 1 to 1440.
    public var etaMin: UInt32?

    public init(sentAtMs: Int64 = 0, kind: EventKind = .going, ref: String? = nil, code: UInt32? = nil, etaMin: UInt32? = nil) {
        self.sentAtMs = sentAtMs
        self.kind = kind
        self.ref = ref
        self.code = code
        self.etaMin = etaMin
    }
}

/// The decrypted payload of a `FestyEnvelope` (spec section 5).
public enum EnvelopeBody: Sendable, Equatable, Codable {
    case text(TextMessage)
    case receipts(ReceiptBatch)
    case rosterAnnounce(RosterAnnounce)
    case event(EventMessage)

    /// Every body starts with `sent_at_ms` so one freshness check covers all types.
    public var sentAtMs: Int64 {
        switch self {
        case .text(let b): return b.sentAtMs
        case .receipts(let b): return b.sentAtMs
        case .rosterAnnounce(let b): return b.sentAtMs
        case .event(let b): return b.sentAtMs
        }
    }

    /// Upper bound (exclusive) for `sentAtMs`: keeps its varint at 6 bytes (size budget).
    static let sentAtMsLimit: Int64 = 1 << 42

    /// Applies the spec section 5 limits that need no `fromNode`: what a caller can check
    /// before it knows the node it will seal with (a queued text or event has none yet).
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
        case .event(let b):
            try Self.validateEvent(b)
        }
    }

    /// Every limit of spec section 5, including the one that needs `fromNode`: a roster
    /// announce can only claim the node it is sealed with (spec 7, step 1 and check 9).
    /// Seal and Open run this.
    public func validate(fromNode: UInt32) throws {
        try validate()
        if case .rosterAnnounce(let b) = self, b.nodeNum != fromNode { throw EnvelopeError.invalidBody }
    }

    /// The per-kind table of spec 5. Presence is by value, so "" and 0 count as absent.
    private static func validateEvent(_ b: EventMessage) throws {
        let ref = b.ref.flatMap { $0.isEmpty ? nil : $0 }
        let code = b.code.flatMap { $0 == 0 ? nil : $0 }
        let eta = b.etaMin.flatMap { $0 == 0 ? nil : $0 }
        if let ref {
            try require(length: ref.utf8.count, in: 1...CrewCipher.maxRefBytes)
            // C0 controls and DEL are a limit (invalidBody), as for the crew name (spec 8); C1 is allowed.
            guard !ref.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
                throw EnvelopeError.invalidBody
            }
        }
        if let code { guard (1...CrewCipher.maxPremadeCode).contains(code) else { throw EnvelopeError.invalidBody } }
        if let eta { guard (1...CrewCipher.maxEventEtaMin).contains(eta) else { throw EnvelopeError.invalidBody } }
        let refRequired: Bool, codeRequired: Bool, etaAllowed: Bool
        switch b.kind {
        case .going: (refRequired, codeRequired, etaAllowed) = (true, false, true)
        case .maybe, .here, .checkedIn, .cleared: (refRequired, codeRequired, etaAllowed) = (true, false, false)
        case .message: (refRequired, codeRequired, etaAllowed) = (false, true, false)
        case .sharingPaused, .sharingResumed:
            guard ref == nil else { throw EnvelopeError.invalidBody }
            (refRequired, codeRequired, etaAllowed) = (false, false, false)
        }
        guard (ref != nil) || !refRequired else { throw EnvelopeError.invalidBody }
        guard (code != nil) == codeRequired else { throw EnvelopeError.invalidBody }
        guard eta == nil || etaAllowed else { throw EnvelopeError.invalidBody }
    }

    private static func require(length: Int, in range: ClosedRange<Int>) throws {
        guard range.contains(length) else { throw EnvelopeError.invalidBody }
    }
}
