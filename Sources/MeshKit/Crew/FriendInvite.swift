import Foundation

/// Exact error identifiers of the friend invite decoder (spec section 8.1; they appear in
/// `person.json`): the crew invite's errors plus `badUid`.
public enum FriendInviteError: String, Error, Sendable, Equatable {
    case badScheme
    case malformed
    case missingField
    case unsupportedVersion
    case badKey
    case keyIdMismatch
    case badName
    case badUid
}

/// The friend invite (spec section 8.1): a personal key handed to a friend,
/// `festymesh://friend?v=1&id=<keyId>&k=<key base64url>&u=<uid>&n=<display name>`.
///
/// The scheme is what tells a scanned key's role (section 16.1): the crew invite
/// decoder answers this URI with `badScheme`, and this decoder answers a crew invite
/// the same way. The uid is only a claim by whoever made the invite; `Keyring`
/// decides what a scan may store.
///
/// Not `Codable`: it holds the personal key. Persist `encoded()` (or Keychain data).
public struct FriendInvite: Sendable, Equatable {
    /// The owner's personal key: the same 32-byte type and derivation as a crew key (section 2).
    public var personalKey: CrewKey
    /// The owner's uid as the host knows it; compared as UTF-8 bytes (section 16.1).
    public var uid: String
    public var displayName: String

    public init(personalKey: CrewKey, uid: String, displayName: String) {
        self.personalKey = personalKey
        self.uid = uid
        self.displayName = displayName
    }

    static let prefix = Array("festymesh://friend?".utf8)
    static let maxNameBytes = 32
    static let maxUidBytes = 64

    /// Byte equality: Swift's `String ==` treats canonically equivalent strings
    /// (NFC and NFD) as equal, but uids and names are compared as UTF-8 bytes.
    public static func == (a: FriendInvite, b: FriendInvite) -> Bool {
        a.personalKey == b.personalKey
            && Array(a.uid.utf8) == Array(b.uid.utf8)
            && Array(a.displayName.utf8) == Array(b.displayName.utf8)
    }

    // MARK: Encode

    /// Checks the name, then the uid, in the decoder's order.
    public func encoded() throws -> String {
        let name = Array(displayName.utf8)
        guard InviteCoding.nameIsValid(name, maxBytes: Self.maxNameBytes) else { throw FriendInviteError.badName }
        let uidBytes = Array(uid.utf8)
        guard InviteCoding.nameIsValid(uidBytes, maxBytes: Self.maxUidBytes) else { throw FriendInviteError.badUid }

        var out = "festymesh://friend?v=1&id="
        out += InviteCoding.hex8(personalKey.keyId)
        out += "&k="
        out += InviteCoding.base64URL(personalKey.rawBytes)
        out += "&u="
        out += InviteCoding.percentEncode(uidBytes)
        out += "&n="
        out += InviteCoding.percentEncode(name)
        return out
    }

    // MARK: Decode

    /// The table of section 8 with the three changes of section 8.1: the scheme, `u` in
    /// the presence step, and `badUid` as the last step.
    public init(parsing string: String) throws {
        let bytes = Array(string.utf8)
        guard bytes.starts(with: Self.prefix) else { throw FriendInviteError.badScheme }
        guard !bytes.contains(UInt8(ascii: "#")) else { throw FriendInviteError.malformed }

        guard let params = InviteCoding.splitQuery(bytes[Self.prefix.count...]) else {
            throw FriendInviteError.malformed
        }

        guard let v = params[Array("v".utf8)],
              let id = params[Array("id".utf8)],
              let k = params[Array("k".utf8)],
              let u = params[Array("u".utf8)],
              let n = params[Array("n".utf8)]
        else { throw FriendInviteError.missingField }

        guard v == Array("1".utf8) else { throw FriendInviteError.unsupportedVersion }

        guard let keyBytes = InviteCoding.decodeBase64URL(k), keyBytes.count == CrewKey.byteCount,
              let key = try? CrewKey(bytes: Data(keyBytes))
        else { throw FriendInviteError.badKey }

        guard id.count == 8, let idValue = InviteCoding.parseHex(id) else { throw FriendInviteError.malformed }
        guard idValue == key.keyId else { throw FriendInviteError.keyIdMismatch }

        guard let nameBytes = InviteCoding.percentDecode(n),
              InviteCoding.nameIsValid(nameBytes, maxBytes: Self.maxNameBytes)
        else { throw FriendInviteError.badName }

        guard let uidBytes = InviteCoding.percentDecode(u),
              InviteCoding.nameIsValid(uidBytes, maxBytes: Self.maxUidBytes)
        else { throw FriendInviteError.badUid }

        // Both were checked as valid UTF-8, so these are the exact decoded strings.
        self.init(
            personalKey: key,
            uid: String(decoding: uidBytes, as: UTF8.self),
            displayName: String(decoding: nameBytes, as: UTF8.self)
        )
    }
}
