import Foundation

/// A personal key with its owner, ready for channel decryption: the PSK, keyId
/// and channel hash are derived once here rather than on every packet.
///
/// Built from a plain key and owner so the receive path does not depend on how
/// the keyring stores them. Key material never reaches `description` or a mirror.
public struct ChannelKey: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable {
    /// The person's uid (spec 16.1).
    public let owner: String
    public let keyId: UInt32
    /// The key's channel hash (spec 15.1).
    public let channelHash: UInt8
    let psk: Data

    public init(owner: String, key: CrewKey) {
        self.owner = owner
        self.keyId = key.keyId
        self.psk = key.channelPSK
        self.channelHash = ChannelLayer.channelHash(name: Data(key.channelName.utf8), psk: psk)
    }

    /// Owners compare as UTF-8 bytes (spec 16.1), not by `String ==`.
    public static func == (a: ChannelKey, b: ChannelKey) -> Bool {
        a.owner.utf8.elementsEqual(b.owner.utf8) && a.keyId == b.keyId && a.psk == b.psk
    }

    public var description: String { "ChannelKey(owner: \(owner), <redacted>)" }
    public var debugDescription: String { description }
    /// `dump` and mirror-walking loggers read children, not `description`.
    public var customMirror: Mirror { Mirror(self, children: ["owner": owner], displayStyle: .struct) }
}

/// The fields of a received `MeshPacket` that key selection reads (spec 15.4).
/// Only for packets with `pki_encrypted` false and a non-empty `encrypted`;
/// PKI and node-decoded packets are attributed without key selection (cases a to c).
public struct EncryptedChannelPacket: Sendable, Equatable {
    public var from: UInt32
    public var id: UInt32
    /// `MeshPacket.channel` as received: the full 32-bit value, not narrowed to the hash byte.
    public var channel: UInt32
    public var encrypted: Data

    public init(from: UInt32, id: UInt32, channel: UInt32, encrypted: Data) {
        self.from = from
        self.id = id
        self.channel = channel
        self.encrypted = encrypted
    }
}

/// The packet decrypted by the one candidate that is valid and bound (spec 15.4).
public struct SelectedChannelPacket: Sendable, Equatable {
    public let owner: String
    public let keyId: UInt32
    public let plaintext: Data
    public let portnum: UInt64
    public let payload: Data

    public init(owner: String, keyId: UInt32, plaintext: Data, portnum: UInt64, payload: Data) {
        self.owner = owner
        self.keyId = keyId
        self.plaintext = plaintext
        self.portnum = portnum
        self.payload = payload
    }

    public var isPrivateApp: Bool { portnum == ChannelData.privateAppPortnum }
}

/// What the 16.3 warning rule may use about an `unboundNode` packet. Nothing of
/// its content is kept: it must never be opened or shown as anyone's.
public struct UnboundNodePacket: Sendable, Equatable {
    /// Owners P of valid candidates whose plaintext is `PRIVATE_APP` carrying an
    /// envelope whose `key_id` equals P's keyId: only for these MAY the app say a
    /// node not registered to P uses P's key. Sorted by UTF-8 bytes; usually empty.
    public let warnableOwners: [String]

    public init(warnableOwners: [String] = []) {
        self.warnableOwners = warnableOwners
    }
}

public enum KeySelectionResult: Sendable, Equatable {
    case ok(SelectedChannelPacket)
    /// A candidate decrypted to a valid `Data` but `from` is not its owner's node:
    /// drop it before anything else (spec 16.3).
    case unboundNode(UnboundNodePacket)
    /// No candidate decrypted to a valid `Data`: drop silently.
    case noKey
}

/// Key selection of spec 15.4 as a pure function.
public enum KeySelection {
    /// Tries every key whose channel hash equals `packet.channel` and returns the
    /// one that is valid and bound. `keys` holds at most one key per owner (the
    /// keyring's rule, 16.1); with that and a registry that gives a node to at most
    /// one person (the own node to the own person alone), the result does not
    /// depend on the order of `keys`.
    ///
    /// `tryFirst` (an owner, compared as UTF-8 bytes) only orders the trials; a
    /// key is never chosen by `from` alone.
    ///
    /// `own` applies the own-node rule of 16.3: the client's own node counts as
    /// registered to the client's own person whatever the registry says (and so to
    /// no one else). nil binds by the registry alone.
    public static func select(
        _ packet: EncryptedChannelPacket, keys: [ChannelKey], registry: NodeRegistry, tryFirst: String? = nil,
        own: OwnNode? = nil
    ) -> KeySelectionResult {
        // Full 32-bit compare: a channel above 255 matches no key.
        var candidates = keys.filter { UInt32($0.channelHash) == packet.channel }
        if let first = tryFirst {
            let preferred = candidates.filter { $0.owner.utf8.elementsEqual(first.utf8) }
            candidates = preferred + candidates.filter { !$0.owner.utf8.elementsEqual(first.utf8) }
        }
        var anyValid = false
        var warnable: [[UInt8]] = []
        for key in candidates {
            let plaintext = ChannelLayer.xorKeystream(packet.encrypted, psk: key.psk, packetId: packet.id, from: packet.from)
            guard let data = ChannelLayer.validData(plaintext) else { continue }
            if registry.isBound(packet.from, to: key.owner, own: own) {
                // At most one candidate can be valid and bound, so stopping here is safe.
                return .ok(SelectedChannelPacket(
                    owner: key.owner, keyId: key.keyId, plaintext: plaintext,
                    portnum: data.portnum, payload: data.payload
                ))
            }
            anyValid = true
            if data.isPrivateApp, let envelope = try? ParsedEnvelope.parse(Array(data.payload)),
               envelope.keyId == key.keyId {
                warnable.append(Array(key.owner.utf8))
            }
        }
        guard anyValid else { return .noKey }
        let owners = warnable.sorted { $0.lexicographicallyPrecedes($1) }.map { String(decoding: $0, as: UTF8.self) }
        return .unboundNode(UnboundNodePacket(warnableOwners: owners))
    }
}

/// Key selection with the optional cache of spec 15.4: `from` to the owner whose
/// key last gave `ok`. The cache only orders trials, so results are exactly those
/// of `KeySelection.select`; it grows only on `ok`, so only bound nodes enter it.
public struct KeySelector: Sendable {
    public var keys: [ChannelKey]
    public var registry: NodeRegistry
    /// The client's own node and uid for the own-node rule of 16.3 (nil: registry alone).
    public var own: OwnNode?
    private var lastOwner: [UInt32: String] = [:]

    public init(keys: [ChannelKey] = [], registry: NodeRegistry = NodeRegistry(), own: OwnNode? = nil) {
        self.keys = keys
        self.registry = registry
        self.own = own
    }

    public mutating func select(_ packet: EncryptedChannelPacket) -> KeySelectionResult {
        let result = KeySelection.select(packet, keys: keys, registry: registry, tryFirst: lastOwner[packet.from], own: own)
        if case .ok(let selected) = result { lastOwner[packet.from] = selected.owner }
        return result
    }

    /// The owner tried first for `from`, if any (for tests; never a selection).
    func cachedOwner(for from: UInt32) -> String? { lastOwner[from] }
}
