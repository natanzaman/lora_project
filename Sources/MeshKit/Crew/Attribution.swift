import Foundation

/// The client's own node and person for the binding rule (spec 16.3): `nodeNum` is
/// `my_node_num` of the current handshake (never a NodeDB entry), `uid` the client's
/// own person.
public struct OwnNode: Sendable, Equatable {
    public var nodeNum: UInt32
    public var uid: String

    public init(nodeNum: UInt32, uid: String) {
        self.nodeNum = nodeNum
        self.uid = uid
    }

    /// Uids compare as UTF-8 bytes (spec 16.1), not by `String ==`.
    public static func == (a: OwnNode, b: OwnNode) -> Bool {
        a.nodeNum == b.nodeNum && a.uid.utf8.elementsEqual(b.uid.utf8)
    }
}

extension NodeRegistry {
    /// The binding rule of spec 16.3: whether node `from` counts as registered to `uid`.
    /// The client's own node counts as registered to the client's own person whatever the
    /// registry says, and so to no one else; any other node only if the registry says so.
    /// With `own` nil this is the registry alone.
    public func isBound(_ from: UInt32, to uid: String, own: OwnNode?) -> Bool {
        if let own, from == own.nodeNum { return uid.utf8.elementsEqual(own.uid.utf8) }
        return isRegistered(from, to: uid)
    }
}

/// The fields of a received `MeshPacket` that attribution reads (spec 15.4, 16.3).
public struct ReceivedPacketHeader: Sendable, Equatable {
    public var from: UInt32
    /// The node decoded the packet (`MeshPacket.decoded` is set).
    public var decoded: Bool
    /// `MeshPacket.channel` as received: an index for a decoded packet, the full 32-bit value.
    public var channel: UInt32
    public var pkiEncrypted: Bool

    public init(from: UInt32, decoded: Bool, channel: UInt32, pkiEncrypted: Bool) {
        self.from = from
        self.decoded = decoded
        self.channel = channel
        self.pkiEncrypted = pkiEncrypted
    }
}

public enum AttributionResult: Sendable, Equatable {
    /// Accepted as from this person (uid).
    case owner(String)
    /// Fails the binding rule: dropped before anything else is done with it (16.3).
    case unboundNode
    /// Not part of this protocol (15.4 cases a and c): never opened, never attributed.
    case notAttributed
    /// Neither decoded nor PKI: it goes through key selection (15.4), not this function.
    case needsKeySelection

    /// Uids compare as UTF-8 bytes (spec 16.1).
    public static func == (a: AttributionResult, b: AttributionResult) -> Bool {
        switch (a, b) {
        case let (.owner(x), .owner(y)): return x.utf8.elementsEqual(y.utf8)
        case (.unboundNode, .unboundNode), (.notAttributed, .notAttributed),
             (.needsKeySelection, .needsKeySelection): return true
        default: return false
        }
    }
}

/// Attribution of packets that skip key selection (spec 15.4 cases a to c, 16.3).
public enum Attribution {
    /// (a) `pki_encrypted`: attributed to no one, whatever `decoded` or `channel`.
    /// (b) decoded on channel 0: the client's own person, only while the personal-channel
    /// match of 13.5 holds and `from` is bound to the own person; else `unboundNode`.
    /// (c) decoded on any other channel (the SOS channel): attributed to no one.
    public static func attribute(
        _ packet: ReceivedPacketHeader, own: OwnNode, registry: NodeRegistry, personalMatch: Bool
    ) -> AttributionResult {
        if packet.pkiEncrypted { return .notAttributed }
        guard packet.decoded else { return .needsKeySelection }
        guard packet.channel == 0 else { return .notAttributed }
        guard personalMatch, registry.isBound(packet.from, to: own.uid, own: own) else { return .unboundNode }
        return .owner(own.uid)
    }
}
