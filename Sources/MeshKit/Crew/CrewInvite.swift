import Foundation

/// Exact error identifiers from spec section 8 (they appear in vectors).
public enum CrewInviteError: String, Error, Sendable, Equatable {
    case badScheme
    case malformed
    case missingField
    case unsupportedVersion
    case badKey
    case keyIdMismatch
    case badName
}

/// The crew QR payload (spec section 8):
/// `festymesh://join?v=1&id=<keyId>&k=<key base64url>&n=<name, percent-encoded>`.
///
/// Parsing is done by hand on UTF-8 bytes: URL/URLComponents would normalise
/// things the spec forbids (`+`, case, whitespace, fragments).
///
/// Not `Codable`: it holds the crew key. Persist `encoded()` (or Keychain data)
/// and parse it back, which also re-runs every check.
public struct CrewInvite: Sendable, Equatable {
    public var crewKey: CrewKey
    public var crewName: String

    public init(crewKey: CrewKey, crewName: String) {
        self.crewKey = crewKey
        self.crewName = crewName
    }

    static let prefix = Array("festymesh://join?".utf8)
    static let maxNameBytes = 32

    // MARK: Encode

    public func encoded() throws -> String {
        let name = Array(crewName.utf8)
        guard InviteCoding.nameIsValid(name, maxBytes: Self.maxNameBytes) else { throw CrewInviteError.badName }

        var out = "festymesh://join?v=1&id="
        out += InviteCoding.hex8(crewKey.keyId)
        out += "&k="
        out += InviteCoding.base64URL(crewKey.rawBytes)
        out += "&n="
        out += InviteCoding.percentEncode(name)
        return out
    }

    // MARK: Decode

    public init(parsing string: String) throws {
        let bytes = Array(string.utf8)
        guard bytes.starts(with: Self.prefix) else { throw CrewInviteError.badScheme }
        guard !bytes.contains(UInt8(ascii: "#")) else { throw CrewInviteError.malformed }

        // Split the query into name=value items; any structural violation is `malformed`.
        guard let params = InviteCoding.splitQuery(bytes[Self.prefix.count...]) else {
            throw CrewInviteError.malformed
        }

        guard let v = params[Array("v".utf8)],
              let id = params[Array("id".utf8)],
              let k = params[Array("k".utf8)],
              let n = params[Array("n".utf8)]
        else { throw CrewInviteError.missingField }

        guard v == Array("1".utf8) else { throw CrewInviteError.unsupportedVersion }

        guard let keyBytes = InviteCoding.decodeBase64URL(k), keyBytes.count == CrewKey.byteCount,
              let key = try? CrewKey(bytes: Data(keyBytes))
        else { throw CrewInviteError.badKey }

        guard id.count == 8, let idValue = InviteCoding.parseHex(id) else { throw CrewInviteError.malformed }
        guard idValue == key.keyId else { throw CrewInviteError.keyIdMismatch }

        guard let nameBytes = InviteCoding.percentDecode(n),
              InviteCoding.nameIsValid(nameBytes, maxBytes: Self.maxNameBytes)
        else { throw CrewInviteError.badName }
        // Validity was checked above, so this is the exact decoded string.
        self.init(crewKey: key, crewName: String(decoding: nameBytes, as: UTF8.self))
    }
}

/// Encoding and parsing pieces shared by the crew invite (section 8) and the friend
/// invite (section 8.1). All work on UTF-8 bytes.
enum InviteCoding {
    // MARK: Query split

    /// The split step of section 8: every item holds exactly one `=` with a non-empty name,
    /// and no name repeats. Nil is `malformed`. Names stay raw bytes: `%76` is an unknown
    /// parameter, never `v`.
    static func splitQuery(_ query: ArraySlice<UInt8>) -> [[UInt8]: [UInt8]]? {
        var params: [[UInt8]: [UInt8]] = [:]
        for item in query.split(separator: UInt8(ascii: "&"), omittingEmptySubsequences: false) {
            // Exactly one '=' per item, so a raw '=' in a value (a padded key too) fails here.
            guard item.filter({ $0 == UInt8(ascii: "=") }).count == 1,
                  let eq = item.firstIndex(of: UInt8(ascii: "=")), eq > item.startIndex
            else { return nil }
            let name = Array(item[item.startIndex..<eq])
            let value = Array(item[item.index(after: eq)...])
            guard params.updateValue(value, forKey: name) == nil else { return nil }
        }
        return params
    }

    // MARK: Name rules

    /// 1 to `maxBytes` bytes, valid UTF-8, no U+0000..U+001F or U+007F (the `n` rule of
    /// section 8; the friend invite's `u` uses it with 64).
    static func nameIsValid(_ bytes: [UInt8], maxBytes: Int) -> Bool {
        guard (1...maxBytes).contains(bytes.count) else { return false }
        guard !bytes.contains(where: { $0 < 0x20 || $0 == 0x7F }) else { return false }
        return StrictUTF8.isValid(bytes)
    }

    // MARK: Percent encoding

    static let upperHex = Array("0123456789ABCDEF".utf8)

    static func isUnreserved(_ b: UInt8) -> Bool {
        switch b {
        case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"),
             UInt8(ascii: "0")...UInt8(ascii: "9"),
             UInt8(ascii: "-"), UInt8(ascii: "."), UInt8(ascii: "_"), UInt8(ascii: "~"):
            return true
        default:
            return false
        }
    }

    static func percentEncode(_ bytes: [UInt8]) -> String {
        var out: [UInt8] = []
        for b in bytes {
            if isUnreserved(b) {
                out.append(b)
            } else {
                out.append(UInt8(ascii: "%"))
                out.append(upperHex[Int(b >> 4)])
                out.append(upperHex[Int(b & 0x0F)])
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// `+` stays a literal plus. Returns nil on a bad `%` escape.
    static func percentDecode(_ bytes: [UInt8]) -> [UInt8]? {
        var out: [UInt8] = []
        var i = 0
        while i < bytes.count {
            if bytes[i] == UInt8(ascii: "%") {
                guard i + 2 < bytes.count, let hi = hexValue(bytes[i + 1]), let lo = hexValue(bytes[i + 2]) else {
                    return nil
                }
                out.append(UInt8(hi << 4 | lo))
                i += 3
            } else {
                out.append(bytes[i])
                i += 1
            }
        }
        return out
    }

    // MARK: Hex

    static func hexValue(_ b: UInt8) -> Int? {
        switch b {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): return Int(b - UInt8(ascii: "0"))
        case UInt8(ascii: "a")...UInt8(ascii: "f"): return Int(b - UInt8(ascii: "a")) + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): return Int(b - UInt8(ascii: "A")) + 10
        default: return nil
        }
    }

    static func parseHex(_ bytes: [UInt8]) -> UInt32? {
        var v: UInt32 = 0
        for b in bytes {
            guard let h = hexValue(b) else { return nil }
            v = (v << 4) | UInt32(h)
        }
        return v
    }

    static func hex8(_ v: UInt32) -> String {
        let s = String(v, radix: 16, uppercase: false)
        return String(repeating: "0", count: 8 - s.count) + s
    }

    // MARK: base64url (RFC 4648 section 5, no padding)

    static let b64Alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_".utf8)

    static func base64URL(_ data: Data) -> String {
        let bytes = Array(data)
        var out: [UInt8] = []
        var i = 0
        while i + 3 <= bytes.count {
            let n = UInt32(bytes[i]) << 16 | UInt32(bytes[i + 1]) << 8 | UInt32(bytes[i + 2])
            for shift in stride(from: 18, through: 0, by: -6) { out.append(b64Alphabet[Int((n >> UInt32(shift)) & 0x3F)]) }
            i += 3
        }
        switch bytes.count - i {
        case 1:
            let n = UInt32(bytes[i]) << 16
            out.append(b64Alphabet[Int((n >> 18) & 0x3F)])
            out.append(b64Alphabet[Int((n >> 12) & 0x3F)])
        case 2:
            let n = UInt32(bytes[i]) << 16 | UInt32(bytes[i + 1]) << 8
            out.append(b64Alphabet[Int((n >> 18) & 0x3F)])
            out.append(b64Alphabet[Int((n >> 12) & 0x3F)])
            out.append(b64Alphabet[Int((n >> 6) & 0x3F)])
        default: break
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// Nil for anything outside the alphabet (including `=`, `+`, `/`) or an impossible length.
    /// Trailing bits of the last character are not required to be zero (spec section 8).
    static func decodeBase64URL(_ chars: [UInt8]) -> [UInt8]? {
        guard chars.count % 4 != 1 else { return nil }
        var values: [UInt32] = []
        for c in chars {
            guard let idx = b64Alphabet.firstIndex(of: c) else { return nil }
            values.append(UInt32(idx))
        }
        var out: [UInt8] = []
        var i = 0
        while i + 4 <= values.count {
            let n = values[i] << 18 | values[i + 1] << 12 | values[i + 2] << 6 | values[i + 3]
            out.append(UInt8(truncatingIfNeeded: n >> 16))
            out.append(UInt8(truncatingIfNeeded: n >> 8))
            out.append(UInt8(truncatingIfNeeded: n))
            i += 4
        }
        switch values.count - i {
        case 2:
            let n = values[i] << 18 | values[i + 1] << 12
            out.append(UInt8(truncatingIfNeeded: n >> 16))
        case 3:
            let n = values[i] << 18 | values[i + 1] << 12 | values[i + 2] << 6
            out.append(UInt8(truncatingIfNeeded: n >> 16))
            out.append(UInt8(truncatingIfNeeded: n >> 8))
        default: break
        }
        return out
    }
}
