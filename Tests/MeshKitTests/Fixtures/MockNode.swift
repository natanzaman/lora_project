import Foundation
import MeshProto
@testable import MeshKit

// UNVERIFIED against real firmware. This scripts what Meshtastic's PhoneAPI does,
// written from memory of the firmware (handshake order: my_info, own node_info,
// metadata, channels, config, module config, other node_infos, file manifest,
// config_complete_id; QueueStatus after each phone packet; routing acks as
// ROUTING_APP packets whose `request_id` is the acked packet id). Phase 0 captures
// in Tests/Fixtures/real/ replace this once they exist.

/// A scripted node. Install it on a `MockTransport` with `install(on:)` (or set
/// `transport.responder = node.respond(to:)`), tweak behaviour through the
/// settings, and use `ack`/`fail`/`inject`/`restart` to produce the replies a
/// test feeds back with `transport.emit(_:)`.
///
/// Settings are read and written like plain properties (`node.ackPolicy = .ackAll`);
/// they live in `Settings` behind one lock.
@dynamicMemberLookup
final class MockNode: @unchecked Sendable {
    /// How the node answers a phone packet that asked for an ack.
    enum AckPolicy: Equatable, Sendable {
        /// Never answers (a broadcast nobody relayed).
        case none
        /// Acks every want_ack packet: from the destination for unicast, from
        /// `relayNode` for broadcast (a neighbour heard it being relayed).
        case ackAll
        /// Reports `error` for every want_ack packet, from and to our own node
        /// (how the firmware reports MAX_RETRANSMIT or NO_CHANNEL locally).
        case failAll(Routing.Error)
        /// Acks every want_ack packet as coming from this node, whatever the destination.
        case implicitAckFromRelay(UInt32)
        /// Nothing automatic: the test calls `ack(packetId:)` / `fail(packetId:error:)`.
        case manual
    }

    enum RestartMode: Sendable {
        /// The link dies; the next `wantConfigID` gets the full sequence again.
        case dropLink
        /// The link stays up and the node announces `rebooted = true`.
        case inPlace
    }

    struct Settings: Sendable {
        var myNodeNum: UInt32 = Fixtures.ownNodeNum
        var longName = "Mock Own"
        var shortName = "OWN1"
        var hwModel: HardwareModel = .tbeam
        var firmwareVersion = "2.8.1.mock"
        var ownPosition: Position?
        var ownBatteryLevel: UInt32?
        /// Increments on every `restart`.
        var rebootCount: UInt32 = 1

        var crewChannelName = "crew"
        var crewPsk = Fixtures.crewPsk
        /// Channel slots sent in the handshake (the firmware sends all 8).
        var channelSlots = 8

        /// Channel 0 becomes this crew's PRIMARY channel (name `fm<keyId>` and its PSK), so
        /// the send gate of spec 13.5 lets a session acting for the crew write envelopes.
        mutating func useCrew(_ crewKey: CrewKey) {
            crewChannelName = crewKey.channelName
            crewPsk = crewKey.channelPSK
        }

        /// Number of generated friends sent after our own entry (ignored if `otherNodes` is set).
        var nodeCount = 3
        var otherNodes: [FromRadio]?
        var includeFileInfo = false

        /// Emit a `configCompleteID` with a different nonce before the right one.
        var wrongNonceCompleteFirst = false
        /// Never emit the final `configCompleteID` (for handshake-timeout tests).
        var neverComplete = false

        /// `QueueStatus.free` reported for every packet (0 simulates a full queue).
        var queueFree: UInt32 = 16
        var queueMaxLen: UInt32 = 16
        /// When set, `QueueStatus.res` carries this error code instead of 0.
        var rejectWith: Int32?
        /// Older firmware may not send QueueStatus at all.
        var sendsQueueStatus = true

        var ackPolicy: AckPolicy = .none
        /// The neighbour that "relays" broadcasts for `ackAll`.
        var relayNode: UInt32 = 0xBEEF_0001

        /// Payload ceilings (spec 6.1, measured on 2.7.26): a broadcast or direct packet
        /// above its ceiling gets `QueueStatus.res` 7 and a routing `TOO_LARGE` from this
        /// node; above `toRadioPayloadLimit` the packet is dropped without any answer.
        /// Lower them to play a smaller node.
        var broadcastPayloadLimit = MeshKit.maxBroadcastPayloadBytes
        var directPayloadLimit = MeshKit.maxDirectPayloadBytes
        var toRadioPayloadLimit = MeshKit.maxToRadioPayloadBytes
        /// The routing `TOO_LARGE` before the QueueStatus instead of after it.
        var tooLargeRoutingFirst = false

        /// Serve the config dump from `firmware` and apply admin messages to it
        /// (NodeConfig tests). Off: the fixed Phase 1 handshake.
        var emulatesAdmin = false
        /// How a reboot caused by an admin message shows up on the link.
        var adminReboot: AdminReboot = .inPlace
        /// How long after its QueueStatus the node restarts (the firmware waits 2 s for a
        /// discard reboot and 7 s after a commit). 0: at once, in the same write; above 0 it
        /// needs `deferReplies` (`SessionRig` sets it to sleep on its manual clock).
        var adminRebootDelayMs: Int64 = 0
        /// When set, admin packets get `QueueStatus.res` = this and are not applied.
        var adminRejectWith: Int32?
        /// Admin packets get no QueueStatus at all.
        var adminSilent = false
        /// A recorded config download replayed as the handshake (real captures),
        /// with `config_complete_id` swapped for the requested nonce.
        var scriptedHandshake: [FromRadio]?
    }

    enum AdminReboot: Sendable, Equatable {
        /// `rebooted = true` on the live link (serial-like).
        case inPlace
        /// QueueStatus, then the link drops.
        case dropLink
        /// The link drops before the commit's QueueStatus (BLE: `disableBluetooth()` at commit).
        case dropLinkBeforeStatus
        /// Never reboots (to test the in-place re-read fallback).
        case never
    }

    private let lock = NSLock()
    private var settings = Settings()
    private var _received: [ToRadio] = []
    private var _heartbeatCount = 0
    private var _disconnectCount = 0
    private var _wantConfigNonces: [UInt32] = []
    /// Packets accepted from the phone and not yet resolved, by id.
    private var _pending: [UInt32: MeshPacket] = [:]
    private var nextAssignedId: UInt32 = 0x7000_0001
    private var nextRoutingId: UInt32 = 0x0200_0001
    private var _firmware = MockFirmware.factory()
    private var _admin: [AdminMessage] = []
    private var _deferReplies: (@Sendable (Int64, [MockTransport.Reply]) -> Void)?

    init() {}

    /// The node-side configuration (used when `emulatesAdmin` is on).
    var firmware: MockFirmware {
        get { locked { _firmware } }
        set { locked { _firmware = newValue } }
    }

    /// Emits replies after a delay on the test's clock (see `Settings.adminRebootDelayMs`).
    var deferReplies: (@Sendable (Int64, [MockTransport.Reply]) -> Void)? {
        get { locked { _deferReplies } }
        set { locked { _deferReplies = newValue } }
    }

    /// Every admin message received (applied or not), in order.
    var adminReceived: [AdminMessage] { locked { _admin } }

    /// Forgets what was received so far (not the settings or firmware state).
    func resetObservations() {
        locked {
            _received.removeAll()
            _admin.removeAll()
        }
    }

    subscript<T>(dynamicMember keyPath: WritableKeyPath<Settings, T>) -> T {
        get { locked { settings[keyPath: keyPath] } }
        set { locked { settings[keyPath: keyPath] = newValue } }
    }

    /// Makes this node the crew's (see `Settings.useCrew`).
    func useCrew(_ crewKey: CrewKey) {
        configure { $0.useCrew(crewKey) }
    }

    func configure(_ body: (inout Settings) -> Void) {
        locked { body(&settings) }
    }

    /// Wires this node as the transport's scripted peer.
    func install(on transport: MockTransport) {
        transport.responder = { [self] in respond(to: $0) }
    }

    // MARK: Observations

    /// Everything received, in order.
    var received: [ToRadio] { locked { _received } }
    var packetsReceived: [MeshPacket] { Fixtures.packets(in: received) }
    var heartbeatCount: Int { locked { _heartbeatCount } }
    /// Number of `ToRadio.disconnect` messages received.
    var disconnectCount: Int { locked { _disconnectCount } }
    /// Nonces of every `wantConfigID` received, in order.
    var wantConfigNonces: [UInt32] { locked { _wantConfigNonces } }
    /// Ids of packets handed over and not yet acked or failed.
    var pendingPacketIds: [UInt32] { locked { _pending.keys.sorted() } }

    // MARK: Firmware behaviour

    func respond(to toRadio: ToRadio) -> [MockTransport.Reply] {
        locked { _received.append(toRadio) }
        switch toRadio.payloadVariant {
        case .wantConfigID(let nonce)?:
            return handshake(nonce: nonce)
        case .packet(let packet)?:
            return accept(packet)
        case .heartbeat?:
            locked { _heartbeatCount += 1 }
            return []
        case .disconnect?:
            locked { _disconnectCount += 1 }
            return []
        default:
            return []
        }
    }

    private func handshake(nonce: UInt32) -> [MockTransport.Reply] {
        let s: Settings = locked {
            _wantConfigNonces.append(nonce)
            return settings
        }
        if let script = s.scriptedHandshake {
            return script.map { frame in
                guard case .configCompleteID? = frame.payloadVariant else { return .fromRadio(frame) }
                return .fromRadio(Fixtures.configComplete(nonce: nonce))
            }
        }
        var out: [FromRadio] = []
        out.append(Fixtures.myInfo(nodeNum: s.myNodeNum, rebootCount: s.rebootCount))
        if s.emulatesAdmin {
            let fw = firmware
            out.append(fw.ownNodeInfo(num: s.myNodeNum))
            out.append(Fixtures.metadata(firmwareVersion: s.firmwareVersion, hwModel: s.hwModel))
            out += fw.channelDump + fw.configDump + fw.moduleConfigDump
            out.append(contentsOf: s.otherNodes ?? Fixtures.nodeInfoList(count: s.nodeCount))
            if !s.neverComplete { out.append(Fixtures.configComplete(nonce: nonce)) }
            return out.map { .fromRadio($0) }
        }
        out.append(
            Fixtures.ownNodeInfo(
                num: s.myNodeNum, longName: s.longName, shortName: s.shortName, hwModel: s.hwModel,
                position: s.ownPosition, batteryLevel: s.ownBatteryLevel))
        out.append(Fixtures.metadata(firmwareVersion: s.firmwareVersion, hwModel: s.hwModel))
        out.append(contentsOf: Fixtures.channelSlots(count: s.channelSlots, name: s.crewChannelName, psk: s.crewPsk))
        out.append(contentsOf: Fixtures.configSamples())
        out.append(contentsOf: Fixtures.moduleConfigSamples())
        out.append(contentsOf: s.otherNodes ?? Fixtures.nodeInfoList(count: s.nodeCount))
        if s.includeFileInfo { out.append(Fixtures.fileInfo()) }
        if s.wrongNonceCompleteFirst { out.append(Fixtures.configComplete(nonce: nonce &+ 1)) }
        if !s.neverComplete { out.append(Fixtures.configComplete(nonce: nonce)) }
        return out.map { .fromRadio($0) }
    }

    private func accept(_ packet: MeshPacket) -> [MockTransport.Reply] {
        var p = packet
        let size: Int
        if case .decoded(let data)? = packet.payloadVariant { size = data.payload.count } else { size = 0 }
        // The firmware cannot even decode the ToRadio: no QueueStatus, no routing result.
        guard size <= locked({ settings.toRadioPayloadLimit }) else { return [] }
        let s: Settings = locked {
            if p.id == 0 {
                // The firmware assigns an id to id-less packets and reports it in QueueStatus.
                p.id = nextAssignedId
                nextAssignedId += 1
            }
            _pending[p.id] = p
            return settings
        }
        if s.emulatesAdmin, p.to == s.myNodeNum, case .decoded(let data)? = p.payloadVariant,
           data.portnum == .adminApp {
            return acceptAdmin(p, data: data, settings: s)
        }
        let isDirect = p.to != MeshKit.broadcastNode && p.to != s.myNodeNum
        let tooLarge = (p.to == MeshKit.broadcastNode && size > s.broadcastPayloadLimit)
            || (isDirect && size > s.directPayloadLimit)
        var out: [MockTransport.Reply] = []
        if s.sendsQueueStatus {
            let res = tooLarge ? Int32(Routing.Error.tooLarge.rawValue) : s.rejectWith ?? 0
            out.append(
                .fromRadio(
                    Fixtures.queueStatus(res: res, free: s.queueFree, maxlen: s.queueMaxLen, meshPacketId: p.id)))
        }
        if tooLarge {
            // `Router::send` returns TOO_LARGE, `sendToMesh` puts it in the QueueStatus, and
            // the routing packet follows (spec 6.1; the order is UNVERIFIED on a node).
            let routing = fail(packetId: p.id, error: .tooLarge)
            return s.tooLargeRoutingFirst ? routing + out : out + routing
        }
        if s.rejectWith != nil {
            // Refused: it never entered the queue, so no routing result will follow.
            _ = locked { _pending.removeValue(forKey: p.id) }
            return out
        }
        guard p.wantAck else { return out }
        switch s.ackPolicy {
        case .none, .manual:
            break
        case .ackAll:
            out.append(contentsOf: ack(packetId: p.id))
        case .failAll(let error):
            out.append(contentsOf: fail(packetId: p.id, error: error))
        case .implicitAckFromRelay(let node):
            out.append(contentsOf: ack(packetId: p.id, from: node))
        }
        return out
    }

    /// A local admin message: QueueStatus, then the firmware's effect (MeshService
    /// sends a QueueStatus for every client packet, including ones to itself).
    private func acceptAdmin(_ p: MeshPacket, data: DataMessage, settings s: Settings) -> [MockTransport.Reply] {
        _ = locked { _pending.removeValue(forKey: p.id) }
        let status = MockTransport.Reply.fromRadio(
            Fixtures.queueStatus(res: s.adminRejectWith ?? 0, free: s.queueFree, maxlen: s.queueMaxLen, meshPacketId: p.id))
        guard let admin = try? AdminMessage(serializedBytes: data.payload) else {
            return s.adminSilent ? [] : [status]
        }
        locked { _admin.append(admin) }
        guard s.adminRejectWith == nil else { return s.adminSilent ? [] : [status] }
        let effect: MockFirmware.Effect = locked { _firmware.apply(admin) }
        var out: [MockTransport.Reply] = s.adminSilent ? [] : [status]
        guard effect != .none, s.adminReboot != .never else { return out }
        if effect == .commit, s.adminReboot == .dropLinkBeforeStatus { out = [] }
        locked { _firmware.boot() }
        let restarted = restart(s.adminReboot == .inPlace ? .inPlace : .dropLink)
        if s.adminRebootDelayMs > 0, let later = deferReplies {
            later(s.adminRebootDelayMs, restarted)
            return out
        }
        return out + restarted
    }

    // MARK: Routing results (manual policy, or extra results after the fact)

    /// A routing ack for a packet the node accepted. `from` defaults to the
    /// destination for unicast and to `relayNode` for broadcast.
    func ack(packetId: UInt32, from: UInt32? = nil) -> [MockTransport.Reply] {
        let (packet, s) = resolve(packetId)
        let sender = from ?? defaultAckSource(packet: packet, settings: s)
        return [
            .fromRadio(
                Fixtures.routingAck(
                    requestId: packetId, from: sender, to: s.myNodeNum, id: takeRoutingId(),
                    channel: packet?.channel ?? 0))
        ]
    }

    /// A routing failure for a packet the node accepted (from and to our own node by default).
    func fail(packetId: UInt32, error: Routing.Error, from: UInt32? = nil) -> [MockTransport.Reply] {
        let (packet, s) = resolve(packetId)
        return [
            .fromRadio(
                Fixtures.routingFailure(
                    requestId: packetId, error: error, from: from ?? s.myNodeNum, to: s.myNodeNum,
                    id: takeRoutingId(), channel: packet?.channel ?? 0))
        ]
    }

    private func resolve(_ id: UInt32) -> (MeshPacket?, Settings) {
        locked { (_pending.removeValue(forKey: id), settings) }
    }

    private func defaultAckSource(packet: MeshPacket?, settings s: Settings) -> UInt32 {
        guard let packet, packet.to != MeshKit.broadcastNode, packet.to != 0 else { return s.relayNode }
        return packet.to
    }

    private func takeRoutingId() -> UInt32 {
        locked {
            defer { nextRoutingId += 1 }
            return nextRoutingId
        }
    }

    // MARK: Mesh traffic and restarts

    /// The node "hears" a mesh packet from a friend (private-app by default).
    func inject(
        from: UInt32 = Fixtures.friendNodeNum, to: UInt32 = MeshKit.broadcastNode, id: UInt32 = 0x0100_0004,
        channel: UInt32 = 0, portNum: PortNum = .privateApp, payload: Data = Data([0xDE, 0xAD, 0xBE, 0xEF]),
        hopLimit: UInt32 = 2, hopStart: UInt32 = 3, wantAck: Bool = false,
        rxSnr: Float = 5.5, rxRssi: Int32? = -80, rxTime: UInt32 = 0
    ) -> [MockTransport.Reply] {
        [
            .fromRadio(
                Fixtures.meshPacket(
                    from: from, to: to, id: id, channel: channel, portNum: portNum, payload: payload,
                    hopLimit: hopLimit, hopStart: hopStart, wantAck: wantAck, rxSnr: rxSnr, rxRssi: rxRssi,
                    rxTime: rxTime))
        ]
    }

    /// Hands any prebuilt `FromRadio` (position, text, encrypted ...) to the phone.
    func hear(_ message: FromRadio) -> [MockTransport.Reply] {
        [.fromRadio(message)]
    }

    /// Simulates a reboot: the reboot counter goes up and pending packets are forgotten.
    /// Returns what to emit: a link drop, or `rebooted = true` on the live link.
    func restart(_ mode: RestartMode = .dropLink) -> [MockTransport.Reply] {
        locked {
            settings.rebootCount += 1
            _pending.removeAll()
        }
        switch mode {
        case .dropLink: return [.disconnect(reason: "node rebooted")]
        case .inPlace: return [.fromRadio(Fixtures.rebooted())]
        }
    }

    // MARK: Private

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}
