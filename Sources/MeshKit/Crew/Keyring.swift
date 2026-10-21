import Foundation

/// The role a key is held in (spec sections 2 and 16.1). Neither the derivation nor the
/// wire tells a crew key from a personal key, so the role is fixed by how the key arrived
/// (crew invite, friend invite, the host, or the client's own app) and stored with it.
/// Owners are compared as UTF-8 bytes, never by Swift's canonical string equality.
public enum KeyRole: Sendable, Hashable, CustomStringConvertible {
    case crew
    case personal(owner: String)

    /// The role without its owner: what the replay window keys entries by (section 9, Draft 10).
    public enum Kind: String, Sendable, Hashable, Codable {
        case crew
        case personal
    }

    public var kind: Kind {
        switch self {
        case .crew: return .crew
        case .personal: return .personal
        }
    }

    /// The owner's uid for a personal key, nil for a crew key.
    public var owner: String? {
        switch self {
        case .crew: return nil
        case .personal(let owner): return owner
        }
    }

    public static func == (a: KeyRole, b: KeyRole) -> Bool {
        switch (a, b) {
        case (.crew, .crew): return true
        case let (.personal(x), .personal(y)): return Array(x.utf8) == Array(y.utf8)
        default: return false
        }
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(kind)
        if let owner { hasher.combine(Array(owner.utf8)) }
    }

    public var description: String {
        switch self {
        case .crew: return "crew"
        case .personal(let owner): return "personal(\(owner))"
        }
    }
}

/// A personal key the keyring holds, with its owner (spec section 16.1).
public struct HeldPersonalKey: Sendable, Equatable {
    public let owner: String
    public let key: CrewKey
    /// False for a key stored from a scanned invite until the host confirms it. The
    /// client's own key and keys from the host are verified.
    public let verified: Bool
    /// The client's own personal key.
    public let isOwn: Bool

    public init(owner: String, key: CrewKey, verified: Bool, isOwn: Bool = false) {
        self.owner = owner
        self.key = key
        self.verified = verified
        self.isOwn = isOwn
    }

    public var keyId: UInt32 { key.keyId }

    public static func == (a: HeldPersonalKey, b: HeldPersonalKey) -> Bool {
        Array(a.owner.utf8) == Array(b.owner.utf8) && a.key == b.key
            && a.verified == b.verified && a.isOwn == b.isOwn
    }
}

/// Why the keyring refused a change (spec section 16.1). A refusal stores nothing.
public enum KeyringError: Error, Sendable, Equatable {
    /// The same 32 bytes are already held, in either role or under another owner.
    case duplicateKey(heldAs: KeyRole)
    /// A friend key for the client's own uid: the own key changes only by its own rotation.
    case ownUid
    /// A scanned invite for a uid whose key is held: the user confirms the replacement
    /// (the app shows both keyIds), then the call is repeated with `heldKeyId`.
    case confirmationNeeded(uid: String, heldKeyId: UInt32, newKeyId: UInt32)
    /// A held key of the same role, other than the one being replaced, has this keyId.
    /// Names the held key, so the app can report which one it collides with.
    case keyIdCollision(keyId: UInt32, heldAs: KeyRole)
    /// A scanned invite carries a key this uid's key has replaced (a rolled-back QR).
    case replacedKey(uid: String, keyId: UInt32)
    /// A host answer about a key that is not the one held for that uid (a stale answer).
    case notHeld(uid: String, keyId: UInt32)
}

/// The keys a Draft 10 client holds (spec sections 2 and 16.1): its own personal key and
/// uid, at most one personal key per friend (verified or not), its crew keys, and the
/// friend keys it replaced. A pure value: no persistence and no I/O; the host app stores
/// it (keys in the Keychain). Every add follows the rules of 16.1 and a refused add
/// changes nothing.
///
/// Uids are compared as UTF-8 bytes with no normalisation (16.1): "Café" in NFC and in
/// NFD are two persons.
public struct Keyring: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable {
    /// Byte-compared uid, the dictionary key for persons.
    struct UID: Hashable, Sendable {
        let bytes: [UInt8]
        init(_ s: String) { bytes = Array(s.utf8) }
    }

    struct Friend: Sendable, Equatable {
        var uid: String
        var key: CrewKey
        var verified: Bool

        static func == (a: Friend, b: Friend) -> Bool {
            Array(a.uid.utf8) == Array(b.uid.utf8) && a.key == b.key && a.verified == b.verified
        }
    }

    /// The client's own person, as the host knows it.
    public let ownUid: String
    /// The client's own personal key; nil until the app creates one (a client without
    /// it has no personal channel and sends nothing to a crew, section 13.5).
    public private(set) var ownKey: CrewKey?
    private var friends: [UID: Friend] = [:]
    private var crew: [CrewKey] = []
    /// Keys a friend's key replaced, per uid, oldest first (the rolled-back QR refusal).
    private var replaced: [UID: [CrewKey]] = [:]

    public init(ownUid: String, ownKey: CrewKey? = nil) {
        self.ownUid = ownUid
        self.ownKey = ownKey
    }

    public static func == (a: Keyring, b: Keyring) -> Bool {
        UID(a.ownUid) == UID(b.ownUid) && a.ownKey == b.ownKey && a.friends == b.friends
            && a.crew == b.crew && a.replaced == b.replaced
    }

    // MARK: Lookups

    /// Every personal key held, each with its owner: the own key first (when there is
    /// one), then friends by uid bytes. The input of key selection (section 15.4); crew
    /// keys are never in it, so a crew key never decrypts a channel layer.
    public var personalKeys: [HeldPersonalKey] {
        var out: [HeldPersonalKey] = []
        if let ownKey { out.append(HeldPersonalKey(owner: ownUid, key: ownKey, verified: true, isOwn: true)) }
        let sorted = friends.values.sorted { Array($0.uid.utf8).lexicographicallyPrecedes(Array($1.uid.utf8)) }
        out += sorted.map { HeldPersonalKey(owner: $0.uid, key: $0.key, verified: $0.verified) }
        return out
    }

    /// The crew keys held, in the order they were added. They only seal and open crew
    /// envelopes (section 16.2).
    public var crewKeys: [CrewKey] { crew }

    /// The personal key held for `uid` (the own key for `ownUid`), if any.
    public func personalKey(of uid: String) -> HeldPersonalKey? {
        if UID(uid) == UID(ownUid) {
            return ownKey.map { HeldPersonalKey(owner: ownUid, key: $0, verified: true, isOwn: true) }
        }
        return friends[UID(uid)].map { HeldPersonalKey(owner: $0.uid, key: $0.key, verified: $0.verified) }
    }

    /// The role `key` is held in, or nil when the keyring does not hold it.
    public func role(of key: CrewKey) -> KeyRole? {
        if key == ownKey { return .personal(owner: ownUid) }
        if let f = friends.values.first(where: { $0.key == key }) { return .personal(owner: f.uid) }
        if crew.contains(key) { return .crew }
        return nil
    }

    /// keyIds of the keys `uid`'s key replaced, oldest first.
    public func replacedKeyIds(of uid: String) -> [UInt32] {
        (replaced[UID(uid)] ?? []).map(\.keyId)
    }

    // MARK: Own key

    /// Creates or rotates the client's own personal key (section 12, Draft 10). The new
    /// key must not already be held, and no friend's key may share its keyId (the replay
    /// window names a key by role and keyId); on a refusal the app makes another key.
    public mutating func setOwnKey(_ key: CrewKey) throws {
        if key == ownKey { return }
        try refuseDuplicate(key)
        try refusePersonalCollision(key, replacing: ownUid)
        ownKey = key
    }

    // MARK: Friend keys

    /// Stores the key of a scanned friend invite (section 16.1), unverified. Checks, in
    /// order: the own uid, the same bytes held anywhere, a key this uid's key replaced,
    /// a personal keyId collision other than this uid's held key, then, when a key is
    /// held for the uid, the user's confirmation: pass the `heldKeyId` of the
    /// `confirmationNeeded` error to replace exactly the key the user was shown.
    public mutating func addScannedFriend(_ invite: FriendInvite, confirmingReplacementOf heldKeyId: UInt32? = nil) throws {
        let uid = invite.uid
        let key = invite.personalKey
        guard UID(uid) != UID(ownUid) else { throw KeyringError.ownUid }
        try refuseDuplicate(key)
        if replaced[UID(uid)]?.contains(key) == true {
            throw KeyringError.replacedKey(uid: uid, keyId: key.keyId)
        }
        try refusePersonalCollision(key, replacing: uid)
        if let held = friends[UID(uid)], held.key.keyId != heldKeyId {
            throw KeyringError.confirmationNeeded(uid: uid, heldKeyId: held.key.keyId, newKeyId: key.keyId)
        }
        store(key, for: uid, verified: false)
    }

    /// Stores a key received through the host for `uid`: it replaces the held key and
    /// is verified. The host sending the key already held for `uid` confirms it. Checks,
    /// in order: the own uid, the same bytes held elsewhere, a personal keyId collision
    /// other than this uid's held key.
    public mutating func setFriendKeyFromHost(uid: String, key: CrewKey) throws {
        guard UID(uid) != UID(ownUid) else { throw KeyringError.ownUid }
        if friends[UID(uid)]?.key == key {
            friends[UID(uid)]?.verified = true
            return
        }
        try refuseDuplicate(key)
        try refusePersonalCollision(key, replacing: uid)
        store(key, for: uid, verified: true)
    }

    /// The host confirmed that the key with `keyId` is `uid`'s current key: it becomes
    /// verified. Throws `notHeld` (and changes nothing) when that is not the held key.
    public mutating func hostConfirms(uid: String, keyId: UInt32) throws {
        guard let held = friends[UID(uid)], held.key.keyId == keyId else {
            throw KeyringError.notHeld(uid: uid, keyId: keyId)
        }
        friends[UID(uid)]?.verified = true
    }

    /// The host refused the key with `keyId` for `uid`: it is dropped. Throws `notHeld`
    /// (and changes nothing) when that is not the held key. A host replacement is
    /// `setFriendKeyFromHost`.
    public mutating func hostRefuses(uid: String, keyId: UInt32) throws {
        guard let held = friends[UID(uid)], held.key.keyId == keyId else {
            throw KeyringError.notHeld(uid: uid, keyId: keyId)
        }
        friends[UID(uid)] = nil
    }

    /// Forgets `uid`'s key (the host no longer lists the friend). The replaced keys are kept.
    public mutating func removeFriend(uid: String) {
        friends[UID(uid)] = nil
    }

    // MARK: Crew keys

    /// Adds a crew key from a crew invite or the host. Refused when the same bytes are
    /// held in any role, or another crew key has its keyId (crew keys replace nothing).
    public mutating func addCrewKey(_ key: CrewKey) throws {
        try refuseDuplicate(key)
        if let held = crew.first(where: { $0.keyId == key.keyId }) {
            throw KeyringError.keyIdCollision(keyId: held.keyId, heldAs: .crew)
        }
        crew.append(key)
    }

    /// Forgets a crew key (the user left the crew).
    public mutating func removeCrewKey(_ key: CrewKey) {
        crew.removeAll { $0 == key }
    }

    // MARK: Rules

    /// No key twice (16.1): the same 32 bytes in either role or under another owner.
    private func refuseDuplicate(_ key: CrewKey) throws {
        if let role = role(of: key) { throw KeyringError.duplicateKey(heldAs: role) }
    }

    /// No two personal keys share a keyId, other than the key held for `uid`, which the
    /// new key replaces. The own key is a personal key too.
    private func refusePersonalCollision(_ key: CrewKey, replacing uid: String) throws {
        let id = key.keyId
        for held in personalKeys where held.keyId == id && UID(held.owner) != UID(uid) {
            throw KeyringError.keyIdCollision(keyId: id, heldAs: .personal(owner: held.owner))
        }
    }

    /// Puts `key` in `uid`'s slot, remembering the key it replaces.
    private mutating func store(_ key: CrewKey, for uid: String, verified: Bool) {
        let id = UID(uid)
        var old = replaced[id] ?? []
        old.removeAll { $0 == key }
        if let held = friends[id], !old.contains(held.key) { old.append(held.key) }
        replaced[id] = old.isEmpty ? nil : old
        friends[id] = Friend(uid: uid, key: key, verified: verified)
    }

    // MARK: Redaction

    // Never leak key bytes into logs.
    public var description: String {
        "Keyring(own key: \(ownKey == nil ? "no" : "yes"), friends: \(friends.count), crew keys: \(crew.count))"
    }
    public var debugDescription: String { description }
    /// `dump` and mirror-walking loggers read children, not `description`.
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}
