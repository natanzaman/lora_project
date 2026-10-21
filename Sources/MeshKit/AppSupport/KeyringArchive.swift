import Foundation

/// Why a `KeyringArchive` could not be restored.
public enum KeyringArchiveError: Error, Sendable, Equatable {
    /// Written by a newer MeshKit.
    case unsupportedVersion(Int)
    /// A stored key is not 32 bytes.
    case badKey
    /// The keyring refused what the archive holds (a corrupt or hand-made archive).
    case refused(KeyringError)
}

/// A `Keyring` as a host stores it (decision 3a: the host persists, MeshKit only defines the
/// format): versioned and `Codable`, with the verified flags and the keys a friend's key replaced.
/// It holds key bytes, so the host keeps it in the Keychain; no key ever reaches `description`,
/// `debugDescription` or a mirror.
///
/// `Keyring` does not expose the bytes of its replaced keys, so the replaced keys come from
/// `MeshClient.keyringArchive()`, which logs them as it makes the replacements (see
/// `restore()`/`start(crew:keyring:registry:replacedKeys:)`).
public struct KeyringArchive: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable {
    public static let currentVersion = 1

    /// A key's bytes, never printed.
    struct StoredKey: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible,
        CustomReflectable {
        var bytes: Data

        init(_ key: CrewKey) { bytes = key.rawBytes }

        func key() throws -> CrewKey {
            do { return try CrewKey(bytes: bytes) } catch { throw KeyringArchiveError.badKey }
        }

        var description: String { "StoredKey(<redacted>)" }
        var debugDescription: String { description }
        var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
    }

    struct StoredFriend: Codable, Equatable, Sendable {
        var uid: String
        var key: StoredKey
        var verified: Bool
    }

    struct StoredReplaced: Codable, Equatable, Sendable {
        var uid: String
        /// Oldest first.
        var keys: [StoredKey]
    }

    /// What `restore()` returns.
    public struct Restored: Sendable {
        public var keyring: Keyring
        /// The keys friends' keys replaced, by uid, oldest first: pass them on to
        /// `MeshClient.start(crew:keyring:registry:replacedKeys:)`.
        public var replacedKeys: [String: [CrewKey]]
    }

    public var version: Int
    public var ownUid: String
    var ownKey: StoredKey?
    var friends: [StoredFriend]
    var crewKeys: [StoredKey]
    var replaced: [StoredReplaced]

    /// `replacedKeys`: the keys friends' keys replaced (the keyring only reports their ids).
    public init(keyring: Keyring, replacedKeys: [String: [CrewKey]] = [:]) {
        version = Self.currentVersion
        ownUid = keyring.ownUid
        ownKey = keyring.ownKey.map(StoredKey.init)
        friends = keyring.personalKeys.filter { !$0.isOwn }.map {
            StoredFriend(uid: $0.owner, key: StoredKey($0.key), verified: $0.verified)
        }
        crewKeys = keyring.crewKeys.map(StoredKey.init)
        replaced = replacedKeys.keys.sorted { Array($0.utf8).lexicographicallyPrecedes(Array($1.utf8)) }.compactMap { uid in
            let keys = (replacedKeys[uid] ?? []).map(StoredKey.init)
            return keys.isEmpty ? nil : StoredReplaced(uid: uid, keys: keys)
        }
    }

    /// Rebuilds the keyring through its own rules, so an archive cannot produce a state a keyring
    /// would refuse. The replaced keys are replayed first, oldest first, so the keyring remembers
    /// them (a replaced key that no longer fits is skipped); then each friend's current key with
    /// its verified flag, then the crew keys.
    public func restore() throws -> Restored {
        guard version <= Self.currentVersion else { throw KeyringArchiveError.unsupportedVersion(version) }
        var ring = Keyring(ownUid: ownUid)
        do {
            if let ownKey { try ring.setOwnKey(try ownKey.key()) }
            var uids: [String] = []
            for r in replaced where !uids.contains(where: { Array($0.utf8) == Array(r.uid.utf8) }) { uids.append(r.uid) }
            for f in friends where !uids.contains(where: { Array($0.utf8) == Array(f.uid.utf8) }) { uids.append(f.uid) }
            var replayed: [String: [CrewKey]] = [:]
            for uid in uids {
                let bytes = Array(uid.utf8)
                for r in replaced where Array(r.uid.utf8) == bytes {
                    for stored in r.keys {
                        let key = try stored.key()
                        if (try? ring.setFriendKeyFromHost(uid: uid, key: key)) != nil {
                            replayed[uid, default: []].append(key)
                        }
                    }
                }
                if let f = friends.first(where: { Array($0.uid.utf8) == bytes }) {
                    let key = try f.key.key()
                    if f.verified {
                        try ring.setFriendKeyFromHost(uid: uid, key: key)
                    } else {
                        // The held key is the last replayed one: confirm replacing exactly that.
                        let held = ring.personalKey(of: uid)?.keyId
                        try ring.addScannedFriend(
                            FriendInvite(personalKey: key, uid: uid, displayName: "-"), confirmingReplacementOf: held)
                    }
                } else {
                    // The friend is gone but the keyring must still remember the last replayed key:
                    // only a replacement moves a held key into its replaced list, so replace it by
                    // a throwaway key and drop that.
                    if ring.personalKey(of: uid) != nil,
                       let throwaway = try? CrewKey(bytes: Data((0..<32).map { _ in UInt8.random(in: 0...255) })) {
                        try? ring.setFriendKeyFromHost(uid: uid, key: throwaway)
                    }
                    ring.removeFriend(uid: uid)
                }
            }
            for stored in crewKeys { try ring.addCrewKey(try stored.key()) }
            return Restored(keyring: ring, replacedKeys: replayed)
        } catch let error as KeyringError {
            throw KeyringArchiveError.refused(error)
        }
    }

    // Never leak key bytes into logs.
    public var description: String {
        "KeyringArchive(v\(version), own key: \(ownKey == nil ? "no" : "yes"), friends: \(friends.count), crew keys: \(crewKeys.count))"
    }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}
