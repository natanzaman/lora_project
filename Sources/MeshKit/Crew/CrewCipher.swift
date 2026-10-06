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
    /// `Constants.DATA_PAYLOAD_LEN`: firmware limit for `Data.payload`.
    public static let maxPayloadBytes = 233
    public static let maxTextBytes = 180
    public static let maxReceipts = 10
    public static let maxUidBytes = 64
    public static let maxDisplayNameBytes = 32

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

    /// Seals `body` into serialized `FestyEnvelope` bytes (at most 233).
    ///
    /// `nonce == nil` draws a fresh CSPRNG nonce, which is the only correct
    /// production use. An explicit 12-byte `nonce` exists for test vectors
    /// only: reusing a nonce under one key breaks AES-GCM.
    public func seal(_ body: EnvelopeBody, fromNode: UInt32, nonce: Data? = nil) throws -> Data {
        try body.validate()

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
        guard bytes.count <= Self.maxPayloadBytes else { throw EnvelopeError.payloadTooLarge }
        return bytes
    }

    // MARK: Open

    /// Opens an envelope. Checks run in the exact order of spec section 7 and
    /// stop at the first failure. It does not check freshness or duplicates;
    /// callers run `ReplayWindow.check` afterwards, and only after success.
    public func open(_ envelope: Data, fromNode: UInt32) throws -> OpenedEnvelope {
        // 1. Parse (the whole message, so structural errors win over field checks).
        let parsed: ParsedEnvelope
        do {
            parsed = try ParsedEnvelope(Array(envelope))
        } catch {
            throw EnvelopeError.malformed
        }
        // 2. Version.
        guard parsed.version == UInt64(Self.version) else { throw EnvelopeError.unsupportedVersion }
        // 3. Type.
        guard parsed.type >= 1, parsed.type <= 3 else { throw EnvelopeError.unknownType }
        // 4. Nonce length.
        guard parsed.nonce.count == Self.nonceLength else { throw EnvelopeError.badNonceLength }
        // 5. Key id (absent decodes as 0).
        guard parsed.keyId == keyId else { throw EnvelopeError.keyIdMismatch }
        // 6. Ciphertext must hold at least one body byte plus the tag.
        guard parsed.ciphertext.count >= Self.tagLength + 1 else { throw EnvelopeError.ciphertextTooShort }

        // 7. Authenticate. The AAD comes from values, not from received bytes.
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

        // 8. Body parse.
        let body: EnvelopeBody
        do {
            body = try Self.parseBody(type: type, Array(plaintext))
        } catch {
            throw EnvelopeError.malformedBody
        }
        // 9. Limits.
        try body.validate()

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
                return try m.serializedData()
            case .receipts(let b):
                var m = FestyMesh_ReceiptsBody()
                m.sentAtMs = b.sentAtMs
                m.receipts = b.receipts.map {
                    var r = FestyMesh_Receipt()
                    r.fromNode = $0.fromNode
                    r.msgID = $0.msgId
                    return r
                }
                return try m.serializedData()
            case .rosterAnnounce(let b):
                var m = FestyMesh_RosterAnnounceBody()
                m.sentAtMs = b.sentAtMs
                m.uid = b.uid
                m.displayName = b.displayName
                m.nodeNum = b.nodeNum
                return try m.serializedData()
            }
        } catch {
            throw EnvelopeError.invalidBody
        }
    }

    /// Own strict reader instead of SwiftProtobuf's decoder: that decoder skips
    /// wire-type mismatches as unknown fields and truncates wide varints, but
    /// the spec makes both a parse failure.
    static func parseBody(type: FestyMesh_PayloadType, _ bytes: [UInt8]) throws -> EnvelopeBody {
        var r = WireReader(bytes)
        switch type {
        case .text:
            var b = TextMessage()
            while let f = try r.nextField() {
                switch (f.number, f.value) {
                case (1, .varint(let v)): b.sentAtMs = Int64(bitPattern: v)
                case (2, .bytes(let s)): b.text = try WireReader.utf8String(s)
                case (1, _), (2, _): throw WireError.wireTypeMismatch
                default: break
                }
            }
            return .text(b)
        case .receipts:
            var b = ReceiptBatch()
            while let f = try r.nextField() {
                switch (f.number, f.value) {
                case (1, .varint(let v)): b.sentAtMs = Int64(bitPattern: v)
                case (2, .bytes(let s)): b.receipts.append(try parseReceipt(s))
                case (1, _), (2, _): throw WireError.wireTypeMismatch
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
                case (1, _), (2, _), (3, _), (4, _): throw WireError.wireTypeMismatch
                default: break
                }
            }
            return .rosterAnnounce(b)
        default:
            throw WireError.wireTypeMismatch
        }
    }

    private static func parseReceipt(_ bytes: [UInt8]) throws -> Receipt {
        var r = WireReader(bytes)
        var out = Receipt()
        while let f = try r.nextField() {
            switch (f.number, f.value) {
            case (1, .fixed32(let v)): out.fromNode = v
            case (2, .fixed64(let v)): out.msgId = v
            case (1, _), (2, _): throw WireError.wireTypeMismatch
            default: break
            }
        }
        return out
    }
}

// MARK: - Envelope parsing

/// Decoded outer frame with the spec's defaults (absent field = zero/empty).
private struct ParsedEnvelope {
    var version: UInt64 = 0
    var type: UInt64 = 0
    var keyId: UInt32 = 0
    var nonce: [UInt8] = []
    var ciphertext: [UInt8] = []

    init(_ bytes: [UInt8]) throws {
        var r = WireReader(bytes)
        while let f = try r.nextField() {
            switch (f.number, f.value) {
            case (1, .varint(let v)): version = v
            case (2, .varint(let v)): type = v
            case (3, .fixed32(let v)): keyId = v
            case (4, .bytes(let s)): nonce = s
            case (5, .bytes(let s)): ciphertext = s
            case (1, _), (2, _), (3, _), (4, _), (5, _): throw WireError.wireTypeMismatch
            default: break // unknown fields are skipped, never an error (spec 3.2)
            }
        }
    }
}

enum WireError: Error {
    case truncated, badTag, badWireType, wireTypeMismatch, badUTF8
}

/// Minimal protobuf wire reader: any field order, last-wins is left to callers,
/// non-minimal varints accepted, unknown fields of wire types 0, 1, 2 and 5
/// skipped. Groups (3, 4), reserved wire types (6, 7) and field number 0 are
/// errors even for unknown fields (spec 3.2).
struct WireReader {
    enum Value {
        case varint(UInt64)
        case fixed64(UInt64)
        case fixed32(UInt32)
        case bytes([UInt8])
    }

    private let data: [UInt8]
    private var pos = 0

    init(_ data: [UInt8]) { self.data = data }

    mutating func nextField() throws -> (number: UInt64, value: Value)? {
        guard pos < data.count else { return nil }
        let tag = try readVarint()
        let number = tag >> 3
        guard number >= 1, number <= 0x1FFF_FFFF else { throw WireError.badTag }
        switch tag & 7 {
        case 0: return (number, .varint(try readVarint()))
        case 1: return (number, .fixed64(try readFixed(8)))
        case 2:
            let len = try readVarint()
            guard len <= UInt64(data.count - pos) else { throw WireError.truncated }
            let n = Int(len)
            defer { pos += n }
            return (number, .bytes(Array(data[pos..<(pos + n)])))
        case 5: return (number, .fixed32(UInt32(truncatingIfNeeded: try readFixed(4))))
        default: throw WireError.badWireType // groups 3 and 4, reserved 6 and 7
        }
    }

    private mutating func readVarint() throws -> UInt64 {
        var result: UInt64 = 0
        for i in 0..<10 {
            guard pos < data.count else { throw WireError.truncated }
            let b = data[pos]
            pos += 1
            result |= UInt64(b & 0x7F) << UInt64(7 * i)
            if b & 0x80 == 0 { return result }
        }
        throw WireError.truncated // more than 10 bytes
    }

    /// Little-endian, as protobuf defines fixed32/fixed64.
    private mutating func readFixed(_ n: Int) throws -> UInt64 {
        guard data.count - pos >= n else { throw WireError.truncated }
        var v: UInt64 = 0
        for i in 0..<n { v |= UInt64(data[pos + i]) << UInt64(8 * i) }
        pos += n
        return v
    }

    /// Strict UTF-8: decode-with-repair, then require a byte-identical round trip.
    static func utf8String(_ bytes: [UInt8]) throws -> String {
        let s = String(decoding: bytes, as: UTF8.self)
        guard Array(s.utf8) == bytes else { throw WireError.badUTF8 }
        return s
    }
}
