import Foundation
import MeshProto

/// A packet the app wants the node to transmit.
public struct OutgoingPacket: Sendable, Equatable {
    /// Raw Meshtastic `PortNum` value (`MeshKit.privateAppPort` for envelopes).
    public var portNum: Int
    public var payload: Data
    public var to: UInt32
    /// Channel index on the node (the crew channel).
    public var channel: UInt32
    /// Asks the node for a routing ack. On a broadcast that only means a
    /// neighbour was heard rebroadcasting it (UNVERIFIED on real firmware).
    public var wantAck: Bool
    public var hopLimit: UInt32
    /// Sets `Data.want_response`: the receiving node answers on its own (a position request).
    public var wantResponse: Bool
    /// Client-side only, never on the wire: the session writes this packet only while the node's
    /// last reported free TX slots (less the writes it has not answered yet) are above it, so
    /// tracked traffic leaves room for receipts. 0: any free slot will do. Ignored while the free
    /// count is unknown. A packet that never gets its room still fails after `queueWaitTimeoutMs`.
    public var slotReserve: Int
    /// The node's transmit priority for it (`MeshPacket.priority`). nil: the session's own rule,
    /// `.reliable` with `wantAck`, `.default` without (a receipt experiment knob sets it, P4-9).
    public var priority: OutgoingPriority?

    /// The reserve for tracked packets (texts, events, roster announces, position requests); receipts use 0.
    public static let defaultTrackedSlotReserve = 4

    public init(
        portNum: Int = MeshKit.privateAppPort,
        payload: Data,
        to: UInt32 = MeshKit.broadcastNode,
        channel: UInt32 = 0,
        wantAck: Bool = false,
        hopLimit: UInt32 = MeshKit.defaultHopLimit,
        wantResponse: Bool = false,
        slotReserve: Int = 0,
        priority: OutgoingPriority? = nil
    ) {
        self.portNum = portNum
        self.payload = payload
        self.to = to
        self.channel = channel
        self.wantAck = wantAck
        self.hopLimit = hopLimit
        self.wantResponse = wantResponse
        self.slotReserve = slotReserve
        self.priority = priority
    }

    /// The node's own "where are you" request: an empty POSITION_APP packet with
    /// `want_response`, which the target answers itself (docs/hardware.md step 5). It carries the
    /// tracked reserve, so pings leave the node's last free slots to receipts (P4-11).
    public static func positionRequest(
        to node: UInt32, channel: UInt32 = 0, hopLimit: UInt32 = MeshKit.defaultHopLimit
    ) -> OutgoingPacket {
        OutgoingPacket(
            portNum: Int(PortNum.positionApp.rawValue), payload: Data(), to: node, channel: channel, wantAck: false,
            hopLimit: hopLimit, wantResponse: true, slotReserve: defaultTrackedSlotReserve)
    }
}

/// The Meshtastic transmit priorities a client may ask for (firmware 2.7.26: DEFAULT 64, RELIABLE 70,
/// HIGH 100; a full queue evicts lower priorities first, and DEFAULT never evicts anything).
public enum OutgoingPriority: String, Sendable, Codable, Equatable {
    case `default`, reliable, high
}

/// What the node reported about one packet we sent, keyed by the mesh packet id.
/// A packet may produce several in order, e.g. `handedToNode` then `heardOnMesh`.
public enum PacketOutcome: Sendable, Equatable {
    /// The node accepted it into its transmit queue (`QueueStatus` res OK).
    case handedToNode
    /// A routing ack (error NONE) came back for it: some node was heard relaying it.
    case heardOnMesh
    /// The node refused it (`QueueStatus` res != OK, e.g. its queue is full). `code` is `res`.
    case rejectedByNode(code: Int)
    /// Our own node answered `TOO_LARGE`: permanent, never retried (spec 6.3).
    case tooLarge
    /// A routing error came back (`Routing.Error`, e.g. 5 MAX_RETRANSMIT). `name` is for logs.
    case failed(code: Int, name: String)
    /// The link dropped before the packet's fate was known. It may or may not
    /// have been transmitted.
    case linkLost
}

/// Whether packets can be handed to a node right now.
public enum PacketSenderState: Sendable, Equatable {
    /// No node, or the handshake has not finished.
    case unavailable
    /// Handshake done. `myNodeNum` is what the node stamps as `MeshPacket.from`
    /// (the `fromNode` for sealing envelopes).
    case ready(myNodeNum: UInt32)
}

public enum PacketSenderEvent: Sendable, Equatable {
    case state(PacketSenderState)
    case result(packetId: UInt32, outcome: PacketOutcome)
}

public enum PacketSendError: Error, Sendable, Equatable {
    /// `state` is not `.ready`.
    case notReady
    case payloadTooLarge
    case transportFailed(String)
    /// A direct packet while a channel above 0 (the SOS channel) is enabled on the
    /// node: the firmware could send it on that public channel (spec 13.5).
    case extraChannelEnabled
    /// The client acts for a crew and the node's channel 0 is not that crew's PRIMARY
    /// channel: PRIVATE_APP and direct packets are not written (the send gate, spec
    /// 13.5). Never left the phone: not final for the caller, and no delivery attempt.
    case notConfiguredForCrew
    /// A PRIVATE_APP packet on a channel other than 0 on a node whose crew match holds:
    /// the SOS channel (public LongFast) must never carry an envelope (spec 13.5). Final for
    /// the caller (a caller error), no delivery attempt; MeshKit's own engine writes channel 0.
    case notCrewChannel
    /// The node is restarting (spec 13.4: from the commit's hand-over, or a failed write inside
    /// the transaction, until the periods defined there end): no packet is written to it but the
    /// discard reboot. Never left the phone: not final for the caller, and no delivery attempt.
    case nodeRestarting
}

/// Which keys the client holds, as the send gate of spec 13.5 (Draft 10) sees them. Tri-state:
/// no key at all is a tool and is not gated; a client with its own personal key computes the
/// personal-channel match with it for every packet, whichever key sealed the envelope; a client with
/// a crew key but no personal key of its own has no personal channel, so the match never holds.
/// Never printed: the key is redacted.
public enum SendGateIdentity: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    /// No key: not gated.
    case none
    /// The match is computed with this own personal key.
    case ownPersonal(CrewKey)
    /// Only crew keys: the match never holds (`notConfiguredForCrew`).
    case crewKeysOnly

    public var description: String {
        switch self {
        case .none: return "SendGateIdentity.none"
        case .ownPersonal: return "SendGateIdentity.ownPersonal(<redacted>)"
        case .crewKeysOnly: return "SendGateIdentity.crewKeysOnly"
        }
    }

    public var debugDescription: String { description }
}

/// What the delivery layer needs from the session: hand a packet to the node and
/// hear what happened to it. Implemented by `Session`; faked in delivery tests.
public protocol PacketSender: Sendable {
    /// Assigns a fresh non-zero mesh packet id, writes the packet to the node and
    /// returns that id. It may suspend while the node reports its queue full.
    /// Results then arrive as `PacketSenderEvent.result`. It MUST honour cancellation: a
    /// cancelled `send` writes nothing and throws `CancellationError`, at its waits for a free
    /// slot and for the write lock and in its last look before the transport. `DeliveryEngine`
    /// cancels a send at the text's expiry, so nothing is written after it (spec 11).
    func send(_ packet: OutgoingPacket) async throws -> UInt32

    /// Subscribe to state and results. Each call returns an independent stream
    /// (several subscribers are fine), and its first element is always the
    /// current `.state`. Results for packets sent before subscribing are not replayed.
    func events() async -> AsyncStream<PacketSenderEvent>

    /// Makes the sender act for this crew (nil: for none): the send gate of spec 13.5
    /// then refuses PRIVATE_APP and direct packets with `notConfiguredForCrew` unless
    /// the node's channel 0 is this crew's. `DeliveryEngine` calls it when it starts,
    /// since it is the only sender of envelopes. Only `Session` gates; a fake need not.
    /// No default implementation: a conformer that forgot it would silently never gate.
    func requireCrew(_ crewKey: CrewKey?) async

    /// Draft 10 form of `requireCrew` (spec 13.5): tells the sender which keys the client holds, so
    /// the personal-channel match is computed with the right one. No default implementation, for the
    /// reason `requireCrew` has none. `requireCrew(k)` is `requireGate(k == nil ? .none : .ownPersonal(k))`.
    func requireGate(_ identity: SendGateIdentity) async

    /// What `send` would refuse `packet` with on the gate rules of spec 13.5 right now
    /// (`notConfiguredForCrew`, `notCrewChannel`, `extraChannelEnabled`, `nodeRestarting`), nil if they allow it; writes
    /// nothing. `DeliveryEngine` asks before sealing, so a text held back by the gate costs
    /// no attempt, no stored change and no update. Not a promise: the answer can change
    /// before the write, which `send` checks again. No default, for the same reason.
    func sendRefusal(for packet: OutgoingPacket) async -> PacketSendError?
}

/// Whose a received packet is (spec 15.4, 16.3). A packet that fails the binding rule is dropped
/// by the session and never gets one.
public enum PacketAttribution: Sendable, Equatable {
    /// The owner's, by uid. `viaChannelKey`: it was decrypted with the owner's personal key by the
    /// client (false: the node decoded it on the client's own personal channel 0).
    case person(uid: String, viaChannelKey: Bool)
    /// Not part of this protocol (a PKI direct message or a non-zero channel index): shown to the
    /// NodeDB as before, never opened as an envelope and never attributed (spec 15.4 cases a, c).
    case notAttributed

    /// Uids compare as UTF-8 bytes (spec 16.1).
    public static func == (a: PacketAttribution, b: PacketAttribution) -> Bool {
        switch (a, b) {
        case let (.person(x, vx), .person(y, vy)): return vx == vy && x.utf8.elementsEqual(y.utf8)
        case (.notAttributed, .notAttributed): return true
        default: return false
        }
    }
}

/// An inbound mesh packet, already stripped of Meshtastic framing. Produced by
/// the Session for every decoded `MeshPacket` that carries `Data`.
public struct ReceivedPacket: Sendable, Equatable {
    public var from: UInt32
    public var to: UInt32
    public var id: UInt32
    public var channel: UInt32
    public var portNum: Int
    public var payload: Data
    public var hopLimit: UInt32
    public var hopStart: UInt32
    public var rxSnr: Float
    public var rxRssi: Int32
    /// Local clock (`MeshClock.nowMs`) when the Session saw it; the node's
    /// `rx_time` is often unset, so this is the one to trust.
    public var receivedAtMs: Int64
    /// Sent by our own node: the firmware hands our own broadcasts (positions at
    /// least, Phase 0) back to the client. Not traffic heard from the mesh.
    public var isFromMe: Bool
    /// Whose packet this is under spec 16.3 (Draft 10). nil: the session's receive context was
    /// never set, so nothing was attributed (Draft 9 behaviour).
    public var attribution: PacketAttribution?

    public init(
        from: UInt32, to: UInt32 = MeshKit.broadcastNode, id: UInt32 = 0, channel: UInt32 = 0,
        portNum: Int = MeshKit.privateAppPort, payload: Data = Data(),
        hopLimit: UInt32 = 0, hopStart: UInt32 = 0, rxSnr: Float = 0, rxRssi: Int32 = 0,
        receivedAtMs: Int64 = 0, isFromMe: Bool = false, attribution: PacketAttribution? = nil
    ) {
        self.isFromMe = isFromMe
        self.attribution = attribution
        self.from = from
        self.to = to
        self.id = id
        self.channel = channel
        self.portNum = portNum
        self.payload = payload
        self.hopLimit = hopLimit
        self.hopStart = hopStart
        self.rxSnr = rxSnr
        self.rxRssi = rxRssi
        self.receivedAtMs = receivedAtMs
    }

    /// Hops the packet used, when the sender set `hop_start`.
    public var hopsAway: Int? {
        hopStart > 0 && hopStart >= hopLimit ? Int(hopStart - hopLimit) : nil
    }
}
