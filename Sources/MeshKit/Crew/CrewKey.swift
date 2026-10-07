import CryptoKit
import Foundation

/// Thrown when raw key material is not exactly 32 bytes.
public enum CrewKeyError: String, Error, Sendable, Equatable {
    case badLength
}

/// The 32-byte crew secret (spec section 2). It is the Meshtastic channel PSK;
/// the AES-GCM key and the key id are derived from it, never the key itself.
public struct CrewKey: Sendable, Equatable, Codable, CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable {
    public static let byteCount = 32

    /// `info` strings are part of the wire contract (spec section 2).
    static let envelopeKeyInfo = Data("festy-mesh/v1/envelope-key".utf8)
    static let keyIdInfo = Data("festy-mesh/v1/key-id".utf8)

    private let bytes: Data

    public init(bytes: Data) throws {
        guard bytes.count == Self.byteCount else { throw CrewKeyError.badLength }
        // Re-base so indices start at 0 even if the caller passed a slice.
        self.bytes = Data(bytes)
    }

    /// Fresh key from the system CSPRNG.
    public static func generate() -> CrewKey {
        var rng = SystemRandomNumberGenerator()
        let raw = Data((0..<byteCount).map { _ in UInt8.random(in: 0...255, using: &rng) })
        // Count is fixed above, so this cannot fail.
        return try! CrewKey(bytes: raw)
    }

    /// RFC 5869 HKDF-SHA256. Production derivations and the RFC known-answer
    /// test both go through this one function so the test is meaningful.
    /// An empty salt is equivalent to 32 zero bytes (spec section 2).
    static func hkdfSHA256(ikm: Data, salt: Data = Data(), info: Data, count: Int) -> Data {
        let derived = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: ikm),
            salt: salt,
            info: info,
            outputByteCount: count
        )
        return derived.withUnsafeBytes { Data($0) }
    }

    /// The raw key bytes, as shown in the QR payload and given to the node.
    public var rawBytes: Data { bytes }

    /// The Meshtastic channel PSK: the crew key itself (32 bytes selects AES-256).
    public var psk: Data { bytes }

    /// AES-256-GCM key for `FestyEnvelope` bodies.
    public var envelopeKey: Data {
        Self.hkdfSHA256(ikm: bytes, info: Self.envelopeKeyInfo, count: 32)
    }

    /// Picks the crew key from an envelope without revealing it; read BE.
    public var keyId: UInt32 {
        let d = Self.hkdfSHA256(ikm: bytes, info: Self.keyIdInfo, count: 4)
        return d.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    }

    /// `"fm"` + keyId as 8 lowercase hex digits; fits the firmware's 11-char channel name limit.
    public var channelName: String { Self.channelName(keyId: keyId) }

    /// Split out so zero padding can be tested without hunting for a small keyId.
    static func channelName(keyId: UInt32) -> String {
        let hex = String(keyId, radix: 16, uppercase: false)
        return "fm" + String(repeating: "0", count: 8 - hex.count) + hex
    }

    // Never leak key bytes into logs.
    public var description: String { "CrewKey(<redacted>)" }
    public var debugDescription: String { "CrewKey(<redacted>)" }
    /// `dump` and mirror-walking loggers read children, not `description`.
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

    // MARK: Codable (single base64 value, validated on decode)

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        let data = try c.decode(Data.self)
        do {
            try self.init(bytes: data)
        } catch {
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "crew key must be 32 bytes")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(bytes)
    }
}
