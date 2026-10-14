import CryptoKit
import Foundation
import MeshProto

/// Result of a successful `CrewCipher.open`.
public struct OpenedEnvelope: Sendable, Equatable, Codable {
    /// BE reading of `nonce[0..<8]`; unique per sender with overwhelming probability.
    public var msgId: UInt64
    public var body: EnvelopeBody

    public init(msgId: UInt64, body: EnvelopeBody) {
        self.msgId = msgId
        self.body = body
    }
}

/// Seals and opens `FestyEnvelope`s under one crew key (spec sections 3 to 7).
public struct CrewCipher: Sendable {
    /// `MAX_ENVELOPE_BYTES` (spec 6.2), the seal guard: the smaller node ceiling (219),
    /// so an envelope fits however it is sent. Valid bodies stay at 212 or less.
    public static let maxEnvelopeBytes = min(MeshKit.maxBroadcastPayloadBytes, MeshKit.maxDirectPayloadBytes)
    /// `MAX_TEXT_BYTES` (spec 5): the largest text whose envelope stays at 212 bytes.
    public static let maxTextBytes = 160
    /// `MAX_REPLY_TEXT_BYTES` (spec 5): a `reply_to` costs up to 16 bytes, so a reply keeps 212.
    public static let maxReplyTextBytes = 144
    public static let maxReceipts = 10
    public static let maxUidBytes = 64
    public static let maxDisplayNameBytes = 32
    /// `MAX_REF_BYTES` (spec 5): the largest event `ref`.
    public static let maxRefBytes = 96
    /// `MAX_PREMADE_CODE` (spec 5): the largest premade message id.
    public static let maxPremadeCode: UInt32 = 65535
    /// `MAX_EVENT_ETA_MIN` (spec 5): 24 h, the largest `eta_min`.
    public static let maxEventEtaMin: UInt32 = 1440

    static let version: UInt8 = 1
    static let nonceLength = 12
    static let tagLength = 16

    public let crewKey: CrewKey
    private let keyId: UInt32
    private let symmetricKey: SymmetricKey

    public init(crewKey: CrewKey) {
        self.crewKey = crewKey
        self.keyId = crewKey.keyId
        self.symmetricKey = SymmetricKey(data: crewKey.envelopeKey)
    }

    // MARK: Seal

    /// Seals `body` into serialized `FestyEnvelope` bytes (at most `maxEnvelopeBytes`).
    ///
    /// `nonce == nil` draws a fresh CSPRNG nonce, which is the only correct
    /// production use. An explicit 12-byte `nonce` exists for test vectors
    /// only: reusing a nonce under one key breaks AES-GCM.
    public func seal(_ body: EnvelopeBody, fromNode: UInt32, nonce: Data? = nil) throws -> Data {
        // Step 1: every body limit, including the roster `node_num == fromNode` rule.
        try body.validate(fromNode: fromNode)

        let nonceBytes: Data
        if let nonce {
            guard nonce.count == Self.nonceLength else { throw EnvelopeError.badNonceLength }
            nonceBytes = Data(nonce)
        } else {
            var rng = SystemRandomNumberGenerator()
            nonceBytes = Data((0..<Self.nonceLength).map { _ in UInt8.random(in: 0...255, using: &rng) })
        }

        let type = Self.payloadType(of: body)
        let plaintext = try Self.serialize(body)
        let aad = Self.aad(type: type, keyId: keyId, fromNode: fromNode)

        let box: AES.GCM.SealedBox
        do {
            box = try AES.GCM.seal(
                plaintext, using: symmetricKey,
                nonce: try AES.GCM.Nonce(data: nonceBytes), authenticating: aad)
        } catch {
            // Only reachable on a CryptoKit failure with validated inputs.
            throw EnvelopeError.malformed
        }

        var envelope = FestyMesh_FestyEnvelope()
        envelope.version = UInt32(Self.version)
        envelope.type = type
        envelope.keyID = keyId
        envelope.nonce = nonceBytes
        envelope.ciphertext = box.ciphertext + box.tag
        let bytes: Data
        do {
            bytes = try envelope.serializedData()
        } catch {
            throw EnvelopeError.malformed
        }
        guard bytes.count <= Self.maxEnvelopeBytes else { throw EnvelopeError.payloadTooLarge }
        return bytes
    }

    // MARK: Open

    /// Opens an envelope. Checks run in the exact order of spec section 7 and
    /// stop at the first failure. It does not check freshness or duplicates;
    /// callers run `ReplayWindow.check` afterwards, and only after success.
    public func open(_ envelope: Data, fromNode: UInt32) throws -> OpenedEnvelope {
        // 1. Version and parse (spec 3.3): `unsupportedVersion` or `malformed`.
        let parsed = try ParsedEnvelope.parse(Array(envelope))
        // 2. Type, compared as the full 64-bit value.
        guard parsed.type >= 1, parsed.type <= 4 else { throw EnvelopeError.unknownType }
        // 3. Nonce length.
        guard parsed.nonce.count == Self.nonceLength else { throw EnvelopeError.badNonceLength }
        // 4. Key id (absent decodes as 0).
        guard parsed.keyId == keyId else { throw EnvelopeError.keyIdMismatch }
        // 5. Ciphertext must hold at least one body byte plus the tag.
        guard parsed.ciphertext.count >= Self.tagLength + 1 else { throw EnvelopeError.ciphertextTooShort }

        // 6. Authenticate. The AAD comes from values, not from received bytes.
        let type = FestyMesh_PayloadType(rawValue: Int(parsed.type)) ?? .unspecified
        let aad = Self.aad(type: type, keyId: keyId, fromNode: fromNode)
        let split = parsed.ciphertext.count - Self.tagLength
        let plaintext: Data
        do {
            let box = try AES.GCM.SealedBox(
                nonce: try AES.GCM.Nonce(data: Data(parsed.nonce)),
                ciphertext: Data(parsed.ciphertext[..<split]),
                tag: Data(parsed.ciphertext[split...]))
            plaintext = try AES.GCM.open(box, using: symmetricKey, authenticating: aad)
        } catch {
            throw EnvelopeError.authFailed
        }

        // 7. Body parse. Only a wire violation is malformedBody; an event whose
        // `kind`, `code` or `eta_min` the model cannot hold is already invalidBody
        // (check 8), which the parser reports only after the whole body parsed.
        let body: EnvelopeBody
        do {
            body = try Self.parseBody(type: type, Array(plaintext))
        } catch let e as EnvelopeError {
            throw e
        } catch {
            throw EnvelopeError.malformedBody
        }
        // 8 and 9. Limits, including the roster `node_num == fromNode` rule.
        try body.validate(fromNode: fromNode)

        var msgId: UInt64 = 0
        for b in parsed.nonce[0..<8] { msgId = (msgId << 8) | UInt64(b) }
        return OpenedEnvelope(msgId: msgId, body: body)
    }

    // MARK: Helpers

    static func payloadType(of body: EnvelopeBody) -> FestyMesh_PayloadType {
        switch body {
        case .text: return .text
        case .receipts: return .receipts
        case .rosterAnnounce: return .rosterAnnounce
        case .event: return .event
        }
    }

    /// 10 bytes: version, type, keyId BE, fromNode BE (spec section 4).
    static func aad(type: FestyMesh_PayloadType, keyId: UInt32, fromNode: UInt32) -> Data {
        var d = Data([version, UInt8(truncatingIfNeeded: type.rawValue)])
        d.append(contentsOf: bigEndian(keyId))
        d.append(contentsOf: bigEndian(fromNode))
        return d
    }

    private static func bigEndian(_ v: UInt32) -> [UInt8] {
        [UInt8(truncatingIfNeeded: v >> 24), UInt8(truncatingIfNeeded: v >> 16),
         UInt8(truncatingIfNeeded: v >> 8), UInt8(truncatingIfNeeded: v)]
    }

    /// Canonical body bytes. SwiftProtobuf output is field-ordered and omits
    /// defaults; the tests pin the exact bytes so this is verified, not assumed.
    static func serialize(_ body: EnvelopeBody) throws -> Data {
        do {
            switch body {
            case .text(let b):
                var m = FestyMesh_TextBody()
                m.sentAtMs = b.sentAtMs
                m.text = b.text
                if let reply = b.replyTo { m.replyTo = protoReceipt(reply) }
                return try m.serializedData()
            case .receipts(let b):
                var m = FestyMesh_ReceiptsBody()
                m.sentAtMs = b.sentAtMs
                m.receipts = b.receipts.map(protoReceipt)
                m.reads = b.reads.map(protoReceipt)
                return try m.serializedData()
            case .rosterAnnounce(let b):
                var m = FestyMesh_RosterAnnounceBody()
                m.sentAtMs = b.sentAtMs
                m.uid = b.uid
                m.displayName = b.displayName
                m.nodeNum = b.nodeNum
                return try m.serializedData()
            case .event(let b):
                var m = FestyMesh_EventBody()
                m.sentAtMs = b.sentAtMs
                m.kind = FestyMesh_EventKind(rawValue: Int(b.kind.rawValue)) ?? .unspecified
                // Presence is by value (spec 5): nil and "" / 0 both leave the field out.
                m.ref = b.ref ?? ""
                m.code = b.code ?? 0
                m.etaMin = b.etaMin ?? 0
                return try m.serializedData()
            }
        } catch {
            throw EnvelopeError.invalidBody
        }
    }

    private static func protoReceipt(_ receipt: Receipt) -> FestyMesh_Receipt {
        var r = FestyMesh_Receipt()
        r.fromNode = receipt.fromNode
        r.msgID = receipt.msgId
        return r
    }

    /// Spec 3.2 via `WireReader`, never SwiftProtobuf's lenient decoder. Every
    /// occurrence of a string field is validated, even one a later one replaces.
    /// `sent_at_ms` keeps its 64-bit pattern: a value of 2^63 or more reads as
    /// negative, which the limit check rejects exactly as the unsigned rule does.
    static func parseBody(type: FestyMesh_PayloadType, _ bytes: [UInt8]) throws -> EnvelopeBody {
        var r = WireReader(bytes)
        switch type {
        case .text:
            var b = TextMessage()
            while let f = try r.nextField() {
                switch (f.number, f.value) {
                case (1, .varint(let v)): b.sentAtMs = Int64(bitPattern: v)
                case (2, .bytes(let s)): b.text = try WireReader.utf8String(s)
                // Every occurrence is parsed; the last replaces the earlier ones entirely (3.2 rules 7, 11).
                case (3, .bytes(let s)): b.replyTo = try parseReceipt(s)
                case (1, _), (2, _), (3, _): throw WireViolation(.wireTypeMismatch)
                default: break
                }
            }
            return .text(b)
        case .receipts:
            var b = ReceiptBatch()
            while let f = try r.nextField() {
                switch (f.number, f.value) {
                case (1, .varint(let v)): b.sentAtMs = Int64(bitPattern: v)
                // Every entry in wire order, duplicates kept (spec 5).
                case (2, .bytes(let s)): b.receipts.append(try parseReceipt(s))
                case (3, .bytes(let s)): b.reads.append(try parseReceipt(s))
                case (1, _), (2, _), (3, _): throw WireViolation(.wireTypeMismatch)
                default: break
                }
            }
            return .receipts(b)
        case .rosterAnnounce:
            var b = RosterAnnounce()
            while let f = try r.nextField() {
                switch (f.number, f.value) {
                case (1, .varint(let v)): b.sentAtMs = Int64(bitPattern: v)
                case (2, .bytes(let s)): b.uid = try WireReader.utf8String(s)
                case (3, .bytes(let s)): b.displayName = try WireReader.utf8String(s)
                case (4, .fixed32(let v)): b.nodeNum = v
                case (1, _), (2, _), (3, _), (4, _): throw WireViolation(.wireTypeMismatch)
                default: break
                }
            }
            return .rosterAnnounce(b)
        case .event:
            var b = EventMessage()
            // Raw 64-bit values until the end (rule 9): a value above 32 bits is out of
            // range, never truncated, and it is reported only after every wire rule held.
            var kind: UInt64 = 0, code: UInt64 = 0, eta: UInt64 = 0
            while let f = try r.nextField() {
                switch (f.number, f.value) {
                case (1, .varint(let v)): b.sentAtMs = Int64(bitPattern: v)
                case (2, .varint(let v)): kind = v
                case (3, .bytes(let s)): b.ref = try WireReader.utf8String(s)
                case (4, .varint(let v)): code = v
                case (5, .varint(let v)): eta = v
                case (1, _), (2, _), (3, _), (4, _), (5, _): throw WireViolation(.wireTypeMismatch)
                default: break
                }
            }
            // 0 (absent) and anything above 8 have no case: invalidBody, not unknownType (spec 5).
            guard kind <= UInt64(UInt32.max), let k = EventKind(rawValue: UInt32(kind)) else {
                throw EnvelopeError.invalidBody
            }
            guard code <= UInt64(UInt32.max), eta <= UInt64(UInt32.max) else { throw EnvelopeError.invalidBody }
            b.kind = k
            if b.ref == "" { b.ref = nil }
            b.code = code == 0 ? nil : UInt32(code)
            b.etaMin = eta == 0 ? nil : UInt32(eta)
            return .event(b)
        default:
            // Unreachable: open checks the type first.
            throw WireViolation(.wireTypeMismatch)
        }
    }

    private static func parseReceipt(_ bytes: [UInt8]) throws -> Receipt {
        var r = WireReader(bytes)
        var out = Receipt()
        while let f = try r.nextField() {
            switch (f.number, f.value) {
            case (1, .fixed32(let v)): out.fromNode = v
            case (2, .fixed64(let v)): out.msgId = v
            case (1, _), (2, _): throw WireViolation(.wireTypeMismatch)
            default: break
            }
        }
        return out
    }
}

// MARK: - Envelope parsing

/// Decoded outer frame with the spec's defaults (absent field = zero/empty).
struct ParsedEnvelope: Equatable {
    var type: UInt64 = 0
    var keyId: UInt32 = 0
    var nonce: [UInt8] = []
    var ciphertext: [UInt8] = []

    /// Spec 3.3: read until the end or the first violation, remembering each
    /// well-formed `version`. A non-1 version wins over a later violation, so a
    /// future layout reads as `unsupportedVersion`, not `malformed`.
    static func parse(_ bytes: [UInt8]) throws -> ParsedEnvelope {
        var out = ParsedEnvelope()
        var version: UInt64?
        var violated = false
        var r = WireReader(bytes)
        do {
            while let f = try r.nextField() {
                switch (f.number, f.value) {
                case (1, .varint(let v)): version = v
                case (2, .varint(let v)): out.type = v
                case (3, .fixed32(let v)): out.keyId = v
                case (4, .bytes(let s)): out.nonce = s
                case (5, .bytes(let s)): out.ciphertext = s
                case (1, _), (2, _), (3, _), (4, _), (5, _): throw WireViolation(.wireTypeMismatch)
                default: break // unknown fields are skipped uninspected (spec 3.2 rule 6)
                }
            }
        } catch {
            violated = true
        }
        if let version, version != UInt64(CrewCipher.version) { throw EnvelopeError.unsupportedVersion }
        if violated { throw EnvelopeError.malformed }
        // Absent (and so an empty input) is version 0.
        guard version == UInt64(CrewCipher.version) else { throw EnvelopeError.unsupportedVersion }
        return out
    }
}
