import CryptoKit
import Foundation

/// Thrown when raw key material is not exactly 32 bytes.
public enum CrewKeyError: String, Error, Sendable, Equatable {
    case badLength
}

/// The 32-byte crew secret (spec section 2). It is never used directly as a key:
/// the channel PSK, the AES-GCM key and the key id are all derived from it.
///
/// Deliberately not `Codable`: persist the invite string (or Keychain data), so
/// the raw key never lands in a JSON store by accident.
public struct CrewKey: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable {
    public static let byteCount = 32

    /// `info` strings are part of the wire contract (spec section 2).
    static let envelopeKeyInfo = Data("festy-mesh/v1/envelope-key".utf8)
    static let keyIdInfo = Data("festy-mesh/v1/key-id".utf8)
    static let channelPSKInfo = Data("festy-mesh/v1/channel-psk".utf8)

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

    /// The raw key bytes: only the QR payload carries them (spec section 8).
    var rawBytes: Data { bytes }

    /// The Meshtastic crew channel PSK (spec section 2): derived, so the node never
    /// holds the crew key. 32 bytes selects AES-256 in the firmware.
    public var channelPSK: Data {
        Self.hkdfSHA256(ikm: bytes, info: Self.channelPSKInfo, count: 32)
    }

    /// AES-256-GCM key for `FestyEnvelope` bodies; only `CrewCipher` needs it.
    var envelopeKey: Data {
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
}
