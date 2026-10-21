import Foundation
import MeshProto

/// A scripted Meshtastic node for the demo app's debug "Simulated node" mode: it drives the
/// whole UI (pairing result, crew configuration through the real `NodeConfigExecutor`,
/// texts, receipts, positions, telemetry) without Bluetooth. It sits behind a `MockTransport`
/// and never opens anything real: no CoreBluetooth, no serial port, no network.
///
/// UNVERIFIED: everything here is written from the firmware source and the Phase 0 notes
/// (`docs/hardware.md` steps 4 to 6), not from a capture of a real node. It is a stand-in for
/// demos and tests, not evidence of how a node behaves.
///
/// The simulation holds the crew key (`setCrew`, or `Scenario.configured`) which a real node
/// never has: it needs it to seal the texts and receipts its friends "send" and to read the
/// message id of the phone's texts so a friend can receipt them. Without a crew those
/// scripts do nothing.
///
/// Scripts emit through the transport in call order and are safe to call from any task. They
/// are dropped while the link is down, like a node that has no client to talk to. Delayed
/// effects (receipts, position replies, the NAK of `failDirectPacketsWithNoChannel`, a
/// scheduled reboot) wait on the injected clock and are dropped if the link was lost or
/// renewed meanwhile.
public final class SimulatedNode: @unchecked Sendable {
    /// What the node holds at the start.
    public enum Scenario: Sendable, Equatable {
        /// Out of the box: channel 0 is the public LongFast channel (key `AQ==`), the BLE PIN is
        /// the firmware default, every NodeConfig setting is at its factory value, so `check`
        /// reports differences.
        case factory
        /// As `NodeConfigPlan` leaves a node for this crew with this BLE PIN: nothing differs.
        case configured(CrewKey, blePin: Int)
        /// Channel 0 holds another crew's name and key: `notConfiguredForCrew` on connect.
        case otherCrew
    }

    /// A position on the map (WGS84).
    public struct Fix: Sendable, Equatable {
        public var lat: Double
        public var lng: Double
        public var altitudeM: Int32
        /// Satellites in view, sent with the position; nil sends none (as the node does when it has no count).
        public var satsInView: UInt32?

        public init(lat: Double, lng: Double, altitudeM: Int32 = 10, satsInView: UInt32? = nil) {
            self.lat = lat
            self.lng = lng
            self.altitudeM = altitudeM
            self.satsInView = satsInView
        }

        /// The fix with lat in -90...90 and lng in -180...180; nil when either is NaN. The wire
        /// position is a scaled `Int32`, which traps outside that range.
        func clamped() -> Fix? {
            guard !lat.isNaN, !lng.isNaN else { return nil }
            return Fix(lat: min(90, max(-90, lat)), lng: min(180, max(-180, lng)), altitudeM: altitudeM,
                       satsInView: satsInView)
        }
    }

    /// Another crew member's node, as the simulated mesh knows it.
    public struct Friend: Sendable, Equatable {
        public var nodeNum: UInt32
        public var longName: String
        public var shortName: String
        public var position: Fix?
        /// When `position` was taken, ms since epoch; nil = unknown. The handshake dump reports it
        /// as the friend's `lastHeard` and position time (unknown: "now").
        public var positionTimeMs: Int64?

        public init(
            nodeNum: UInt32, longName: String, shortName: String, position: Fix? = nil,
            positionTimeMs: Int64? = nil
        ) {
            self.nodeNum = nodeNum
            self.longName = longName
            self.shortName = shortName
            self.position = position
            self.positionTimeMs = positionTimeMs
        }
    }

    /// A person's personal channel (spec 15, 16.1) as their node holds it on index 0: the name
    /// `fm<keyId>` and the PSK both come from the personal key. The simulation holds the key because
    /// the real node holds the PSK; a phone only has it through the key.
    public struct PersonalChannel: Sendable, Equatable {
        /// The person's uid.
        public var owner: String
        public var key: CrewKey

        public init(owner: String, key: CrewKey) {
            self.owner = owner
            self.key = key
        }

        /// The key's channel hash, what `MeshPacket.channel` carries for a packet this key sealed (15.1).
        public var channelHash: UInt8 { ChannelLayer.channelHash(of: key) }
    }

    /// A packet as it travels between simulated nodes: channel ciphertext under the sender's
    /// personal PSK, with the sender's channel hash, as on the radio (spec 15).
    struct OnAirPacket: Sendable, Equatable {
        var from: UInt32
        var to: UInt32
        var id: UInt32
        var channelHash: UInt8
        var ciphertext: Data
    }

    public enum RestartMode: Sendable, Equatable {
        /// The link dies; the session reconnects and handshakes again once the boot time is over.
        case dropLink
        /// The link stays up and the node announces `rebooted = true`.
        case inPlace
    }

    /// The default node number; give each node of a `SimulatedWorld` that carries personal channels its own.
    public static let ownNodeNum: UInt32 = 0x51A0_0001
    /// The neighbour that "relays" the phone's broadcasts (the source of their routing acks).
    public static let relayNodeNum: UInt32 = 0x51A0_00FE
    public static let firmwareVersion = "2.7.26.simulated"
    /// Two friends with positions, for a quick demo.
    public static let sampleFriends: [Friend] = [
        Friend(nodeNum: 0x51A0_1001, longName: "Sim Alex", shortName: "ALX1",
               position: Fix(lat: 37.8199, lng: -122.4783)),
        Friend(nodeNum: 0x51A0_1002, longName: "Sim Bo", shortName: "BO02",
               position: Fix(lat: 37.8270, lng: -122.4230)),
    ]

    /// The simulated node's own number (`ownNodeNum` unless the initializer was given another).
    public let nodeNum: UInt32

    /// The fake link. Hand it to a `Session`; each `makeTransport()` call returns this same object.
    public let transport: MockTransport
    let clock: MeshClock
    let lock = NSLock()
    var state: State

    /// How many entries of each observation history (`received`, `adminMessages`,
    /// `settingIdsWritten`, `sosTexts`, `wantConfigNonces`) the node keeps: the newest ones.
    /// A long simulated run would otherwise grow without bound. It only trims what tests and
    /// inspection read; the node's behaviour does not depend on it.
    public static let defaultHistoryLimit = 500

    /// `historyLimit`: the newest entries kept in each observation history (at least 1).
    /// `nodeNum`: the node's number. `personalChannel`: its owner's personal channel on index 0
    /// (draft 10); nil keeps the node as it was before personal channels, deaf to the air.
    public init(
        scenario: Scenario = .factory, clock: MeshClock = SystemClock(),
        historyLimit: Int = SimulatedNode.defaultHistoryLimit, nodeNum: UInt32 = SimulatedNode.ownNodeNum,
        personalChannel: PersonalChannel? = nil
    ) {
        self.clock = clock
        self.nodeNum = nodeNum
        transport = MockTransport()
        var crew: CrewKey?
        let firmware: SimulatedFirmware
        switch scenario {
        case .factory:
            firmware = .factory()
        case .configured(let key, let pin):
            firmware = .configured(crewName: key.channelName, crewPsk: key.channelPSK, fixedPin: pin)
            crew = key
        case .otherCrew:
            firmware = .otherCrew()
        }
        state = State(firmware: firmware, crew: crew)
        state.historyLimit = max(1, historyLimit)
        if let personalChannel { Self.install(personalChannel, in: &state) }
        transport.responder = { [weak self] toRadio in self?.respond(to: toRadio) ?? [] }
    }

    /// The transport to give a `Session`, with this node installed as its peer. Every call on
    /// the same node returns the same transport.
    public func makeTransport() -> MockTransport {
        transport.responder = { [weak self] toRadio in self?.respond(to: toRadio) ?? [] }
        return transport
    }

    /// Cancels the delayed effects still waiting on the clock. The node answers nothing new
    /// from a transport that is still connected, so stop the session first.
    public func stop() {
        locked { state.stopped = true }
    }

    // MARK: Settings

    /// The crew whose texts and receipts the simulated friends seal (see the type comment).
    public func setCrew(_ key: CrewKey?) {
        locked { state.crew = key }
    }

    /// Gives the node its owner's personal channel on index 0 (spec 15): what it sends on air is
    /// sealed with the key's PSK, and it decodes only what that channel carries. nil makes the node
    /// deaf to the air again; channel 0 stays as it was. Set before the handshake, as the channel
    /// dump is what the phone reads.
    public func setPersonalChannel(_ channel: PersonalChannel?) {
        locked {
            if let channel { Self.install(channel, in: &state) } else { state.personal = nil }
        }
    }

    public var personalChannel: PersonalChannel? { locked { state.personal } }

    private static func install(_ channel: PersonalChannel, in state: inout State) {
        state.personal = channel
        var c = Channel()
        c.index = 0
        c.role = .primary
        c.settings.name = channel.key.channelName
        c.settings.psk = channel.key.channelPSK
        c.settings.moduleSettings.positionPrecision = 32
        c.settings.uplinkEnabled = false
        c.settings.downlinkEnabled = false
        state.firmware.channels[0] = c
    }

    /// The other crew members. Set before the handshake, they are in the NodeDB when it ends;
    /// set on a live link, their NodeInfo is announced.
    public func setFriends(_ friends: [Friend]) {
        var friends = friends
        for i in friends.indices { friends[i].position = friends[i].position?.clamped() }
        locked { state.friends = friends }
        for friend in friends { emitIfLinked([.fromRadio(nodeInfoPacket(friend))]) }
    }

    public var friends: [Friend] { locked { state.friends } }

    /// When on, the node acks every phone `PRIVATE_APP` packet that asks for it as heard on the
    /// mesh (a neighbour relayed it), and `receiptDelayMs` later every friend sends a receipt for
    /// each phone text; `readDelayMs` after that the first friend reads it. Needs the crew.
    public var autoReceipts: Bool {
        get { locked { state.autoReceipts } }
        set { locked { state.autoReceipts = newValue } }
    }

    public var receiptDelayMs: Int64 {
        get { locked { state.receiptDelayMs } }
        set { locked { state.receiptDelayMs = newValue } }
    }

    /// With `autoReceipts`, the FIRST friend sends a read entry this long after the friends' receipts
    /// (the others only deliver, so Message info shows both "read by" and "delivered to").
    public var readDelayMs: Int64 {
        get { locked { state.readDelayMs } }
        set { locked { state.readDelayMs = newValue } }
    }

    /// When set, the first friend answers the phone's first text, once, with this text as a reply to
    /// it, `replyDelayMs` after the node saw it (the demo's `-SimAutoScript` reply). Needs the crew.
    public var replyToFirstText: String? {
        get { locked { state.replyToFirstText } }
        set { locked { state.replyToFirstText = newValue } }
    }

    public var replyDelayMs: Int64 {
        get { locked { state.replyDelayMs } }
        set { locked { state.replyDelayMs = newValue } }
    }

    /// When on, a phone `POSITION_APP` packet with `want_response` to a friend that has a position
    /// is answered with it after `positionReplyDelayMs`, at most once per 3 minutes per friend
    /// (`PositionModule::allocReply`).
    public var answerPositionRequests: Bool {
        get { locked { state.answerPositionRequests } }
        set { locked { state.answerPositionRequests = newValue } }
    }

    public var positionReplyDelayMs: Int64 {
        get { locked { state.positionReplyDelayMs } }
        set { locked { state.positionReplyDelayMs = newValue } }
    }

    /// How long a node takes to come back from a reboot, during which it refuses connections.
    public var rebootDurationMs: Int64 {
        get { locked { state.rebootDurationMs } }
        set { locked { state.rebootDurationMs = newValue } }
    }

    /// The pairing result: with `false` the transport refuses to connect, as a wrong BLE PIN does.
    public func setPairingSucceeds(_ succeeds: Bool) {
        locked { state.pairingFails = !succeeds }
        refreshConnectError()
    }

    /// Direct packets to `friend` get a `QueueStatus` and then, `delayMs` later, a routing NAK
    /// `NO_CHANNEL` from the node (the F4 case: the channel the friend was last heard on is gone).
    public func failDirectPacketsWithNoChannel(for friend: UInt32, after delayMs: Int64 = 2_000, enabled: Bool = true) {
        locked {
            if enabled { state.noChannelFriends.insert(friend) } else { state.noChannelFriends.remove(friend) }
            state.noChannelDelayMs = delayMs
        }
    }

    /// Every phone packet is answered with `QueueStatus.res` = `code` and goes no further
    /// (admin packets included). `nil` stops it.
    public func rejectAll(code: Int32?) {
        locked { state.rejectCode = code }
    }

    /// The transmit queue reports 0 free slots (`QueueStatus.free`), with `res` still 0.
    public func setNodeFull(_ full: Bool = true) {
        locked { state.nodeFull = full }
    }

    // MARK: Script

    /// A friend's sealed `FestyEnvelope` text on channel 0, `copies` times (a sender retry: the
    /// same envelope in new mesh packets). Returns its message id, or nil when it could not be
    /// sealed (no crew, or a bad text). Nothing is emitted while the link is down.
    @discardableResult
    public func receiveText(
        from friend: UInt32, text: String, sentAtMs: Int64? = nil, copies: Int = 1, replyTo: Receipt? = nil
    ) -> UInt64? {
        let body = EnvelopeBody.text(TextMessage(sentAtMs: sentAtMs ?? clock.nowMs(), text: text, replyTo: replyTo))
        return receiveEnvelope(body, from: friend, copies: copies)
    }

    /// A friend's sealed event (spec 5, type 4) on channel 0, `copies` times (a sender retry). A
    /// `sentAtMs` of 0 is stamped with the node's clock. Returns its message id, or nil when it
    /// could not be sealed (no crew, or a body the spec 5 table refuses). Needs the crew.
    @discardableResult
    public func receiveEvent(from node: UInt32, event: EventMessage, copies: Int = 1) -> UInt64? {
        var event = event
        if event.sentAtMs == 0 { event.sentAtMs = clock.nowMs() }
        return receiveEnvelope(.event(event), from: node, copies: copies)
    }

    /// A friend's roster announce, sealed now with `node` as both the sender and `node_num` (the
    /// only node an announce may claim, spec 11). Returns its message id, or nil when it could not
    /// be sealed (no crew, or a `uid` or `name` outside the spec 5 limits). Needs the crew.
    @discardableResult
    public func receiveRosterAnnounce(from node: UInt32, uid: String, name: String) -> UInt64? {
        let body = EnvelopeBody.rosterAnnounce(
            RosterAnnounce(sentAtMs: clock.nowMs(), uid: uid, displayName: name, nodeNum: node))
        return receiveEnvelope(body, from: node)
    }

    /// Seals `body` as `friend` under the crew key and emits it `copies` times; nil without a crew
    /// or when Seal refuses the body.
    private func receiveEnvelope(_ body: EnvelopeBody, from friend: UInt32, copies: Int = 1) -> UInt64? {
        guard let crew = locked({ state.crew }) else { return nil }
        let cipher = CrewCipher(crewKey: crew)
        guard let envelope = try? cipher.seal(body, fromNode: friend),
              let opened = try? cipher.open(envelope, fromNode: friend)
        else { return nil }
        for _ in 0..<max(1, copies) {
            emitIfLinked([.fromRadio(envelopePacket(from: friend, envelope: envelope))])
        }
        return opened.msgId
    }

    /// A friend's receipt for one of the phone's texts (`msgId` as returned by the
    /// `DeliveryEngine`). Needs the crew.
    public func sendReceipt(from friend: UInt32, forMsgId msgId: UInt64) {
        guard let packet = receiptPacket(from: friend, msgIds: [msgId]) else { return }
        emitIfLinked([.fromRadio(packet)])
    }

    /// A friend's read entry for one of the phone's texts (it also means delivered). Needs the crew.
    public func sendRead(from friend: UInt32, forMsgId msgId: UInt64) {
        guard let packet = receiptPacket(from: friend, msgIds: [], reads: [msgId]) else { return }
        emitIfLinked([.fromRadio(packet)])
    }

    /// A friend broadcasts a new position (`POSITION_APP`).
    public func moveFriend(_ friend: UInt32, to lat: Double, _ lng: Double) {
        guard let target = Fix(lat: lat, lng: lng).clamped() else { return }  // NaN: ignored
        let (lat, lng) = (target.lat, target.lng)
        let now = clock.nowMs()
        let fix = locked { () -> Fix? in
            guard let i = state.friends.firstIndex(where: { $0.nodeNum == friend }) else { return nil }
            let altitude = state.friends[i].position?.altitudeM ?? 10
            let fix = Fix(lat: lat, lng: lng, altitudeM: altitude)
            state.friends[i].position = fix
            state.friends[i].positionTimeMs = now
            return fix
        }
        guard let fix else { return }
        emitIfLinked([.fromRadio(positionPacket(from: friend, to: MeshKit.broadcastNode, fix: fix))])
    }

    /// The node's own position, reported to the phone as its own `POSITION_APP` broadcast (the
    /// real node's own broadcasts come back to the client, `docs/hardware.md`).
    /// `satsInView` nil sends none, so the packet is the same as before the parameter existed.
    public func setOwnPosition(lat: Double, lng: Double, altitudeM: Int32 = 10, satsInView: UInt32? = nil) {
        guard let fix = Fix(lat: lat, lng: lng, altitudeM: altitudeM, satsInView: satsInView).clamped()
        else { return }  // NaN: ignored
        locked { state.ownPosition = fix }
        var echo = positionPacket(from: nodeNum, to: MeshKit.broadcastNode, fix: fix)
        // The echo to the own phone and the packet on air are one packet: same id.
        if let payload = try? Self.protoPosition(fix, nowMs: clock.nowMs()).serializedData(),
           let id = transmit(port: .positionApp, payload: payload) {
            echo.packet.id = id
        }
        emitIfLinked([.fromRadio(echo)])
    }

    /// "GPS on, no fix yet": the node has no position of its own. Later handshakes carry none, and on
    /// a live link it broadcasts 0/0 like the firmware before its first fix (the session ignores
    /// that, so a position it already holds stays until the next handshake).
    public func clearOwnPosition() {
        locked { state.ownPosition = nil }
        emitIfLinked([.fromRadio(positionPacket(from: nodeNum, to: MeshKit.broadcastNode, fix: Fix(lat: 0, lng: 0)))])
    }

    /// The node's GPS mode as a triple press on the button sets it: the live and the saved value
    /// change, so a reboot keeps it. Nothing is sent to a connected phone; it shows at the next
    /// handshake, as on a real node. The node's own position is left as it is.
    public func setGpsMode(_ mode: Config.PositionConfig.GpsMode) {
        locked { state.firmware.setGpsMode(mode) }
    }

    /// The node's GPS mode now (the live value).
    public var gpsMode: Config.PositionConfig.GpsMode { locked { state.firmware.position.gpsMode } }

    /// The node's own device metrics, reported as a `TELEMETRY_APP` packet from the node itself,
    /// so `MeshNode.batteryLevel`, `voltage`, `channelUtilization` and `airUtilTx` change.
    public func setOwnTelemetry(battery: Int, voltage: Float, channelUtilization: Float, airUtilTx: Float) {
        var metrics = DeviceMetrics()
        metrics.batteryLevel = UInt32(clamping: battery)
        metrics.voltage = voltage
        metrics.channelUtilization = channelUtilization
        metrics.airUtilTx = airUtilTx
        metrics.uptimeSeconds = UInt32(clamping: max(0, clock.nowMs() / 1000))
        locked { state.ownMetrics = metrics }
        var telemetry = Telemetry()
        telemetry.time = UInt32(clamping: max(0, clock.nowMs() / 1000))
        telemetry.deviceMetrics = metrics
        guard let payload = try? telemetry.serializedData() else { return }
        let packet = meshPacket(
            from: nodeNum, to: MeshKit.broadcastNode, port: .telemetryApp, payload: payload, local: true)
        emitIfLinked([.fromRadio(packet)])
    }

    /// The link dies without a goodbye. The node keeps its state; the session reconnects and
    /// handshakes again.
    public func dropLink() {
        transport.simulateDrop(reason: "simulated link loss")
    }

    /// The node reboots: an open configuration transaction is lost, the reboot counter goes up.
    /// `.dropLink` also refuses connections for `rebootDurationMs`.
    public func restart(_ mode: RestartMode = .dropLink) {
        performReboot(mode)
    }

    // MARK: Air (draft 10 personal channels)

    /// The node sends a packet on its personal channel (spec 15): sealed under the key's PSK with the
    /// `from` and id the cipher needs, and heard by the other nodes of its `SimulatedWorld`. Returns
    /// the packet id, or nil without a personal channel or when the body cannot be serialized.
    /// Works with the phone linked or not. Nothing reaches this node's own phone: the real node
    /// echoes its own broadcasts, which `setOwnPosition` already does.
    @discardableResult
    public func transmit(port: PortNum, payload: Data, to: UInt32 = MeshKit.broadcastNode) -> UInt32? {
        transmitOnAir(port: port, payload: payload, to: to, id: nil)
    }

    @discardableResult
    func transmitOnAir(port: PortNum, payload: Data, to: UInt32, id: UInt32?) -> UInt32? {
        var data = DataMessage()
        data.portnum = port
        data.payload = payload
        guard let plain = try? data.serializedData() else { return nil }
        let (personal, air, packetId) = locked { () -> (PersonalChannel?, SimulatedAir?, UInt32) in
            var assigned = id ?? 0
            if id == nil, state.personal != nil {
                assigned = state.nextMeshId
                state.nextMeshId += 1
            }
            return (state.personal, state.air, assigned)
        }
        guard let personal,
              let sealed = try? ChannelLayer.crypt(plain, psk: personal.key.channelPSK, packetId: packetId, from: nodeNum)
        else { return nil }
        air?.transmit(
            OnAirPacket(from: nodeNum, to: to, id: packetId, channelHash: personal.channelHash, ciphertext: sealed),
            from: self)
        return packetId
    }

    /// A packet heard on the air. A node with no personal channel hears nothing (it is not a draft 10
    /// node). Otherwise, like firmware v2.7.26: a packet on the own channel, which decrypts to a valid
    /// `Data`, goes to the phone decoded on channel 0; any other broadcast, and any packet addressed
    /// to this node, goes still encrypted with the channel hash (spec 15). UNVERIFIED against firmware.
    func hear(_ packet: OnAirPacket) {
        let personal = locked { state.stopped ? nil : state.personal }
        guard let personal, packet.from != nodeNum,
              packet.to == MeshKit.broadcastNode || packet.to == nodeNum
        else { return }
        var p = MeshPacket()
        p.from = packet.from
        p.to = packet.to
        p.id = packet.id
        p.hopLimit = 3
        p.hopStart = 3
        p.rxTime = UInt32(clamping: max(0, clock.nowMs() / 1000))
        p.rxSnr = 6.5
        p.rxRssi = -75
        if packet.channelHash == personal.channelHash,
           let plain = try? ChannelLayer.crypt(
               packet.ciphertext, psk: personal.key.channelPSK, packetId: packet.id, from: packet.from),
           ChannelLayer.validData(plain) != nil, let data = try? DataMessage(serializedBytes: plain) {
            p.channel = 0
            p.decoded = data
        } else {
            p.channel = UInt32(packet.channelHash)
            p.encrypted = packet.ciphertext
        }
        var m = FromRadio()
        m.packet = p
        emitIfLinked([.fromRadio(m)])
    }

    // MARK: Observations

    /// Everything the phone wrote, in order.
    public var received: [ToRadio] { locked { state.received } }

    /// The `MeshPacket`s the phone wrote, in order.
    public var packetsReceived: [MeshPacket] {
        received.compactMap { if case .packet(let p)? = $0.payloadVariant { return p } else { return nil } }
    }

    /// The `MeshPacket`s the phone wrote on one port.
    public func packets(port: PortNum) -> [MeshPacket] {
        packetsReceived.filter { packet in
            if case .decoded(let data)? = packet.payloadVariant { return data.portnum == port }
            return false
        }
    }

    /// Every admin message the phone wrote, applied or not.
    public var adminMessages: [AdminMessage] { locked { state.admin } }

    /// The setting ids (spec 13.4, for example `lora.region`) whose value a write changed, in order.
    public var settingIdsWritten: [String] { locked { state.settingIds } }

    /// How many text packets (`TEXT_MESSAGE_APP`, broadcast) reached the node on the public
    /// LongFast channel: an SOS (spec 13.6).
    public var sosWrittenCount: Int { locked { state.sosTexts.count } }
    public var sosTexts: [String] { locked { state.sosTexts } }

    /// Nonces of every `want_config_id`, in order: one per handshake.
    public var wantConfigNonces: [UInt32] { locked { state.wantConfigNonces } }
    public var heartbeatCount: Int { locked { state.heartbeatCount } }
    /// Position requests the node decided to answer (the 3 minute limit already applied).
    public var positionRepliesScheduled: Int { locked { state.positionRepliesScheduled } }
    public var rebootCount: UInt32 { locked { state.rebootCount } }
    /// True between `begin_edit_settings` and `commit_edit_settings`.
    public var isInTransaction: Bool { locked { state.firmware.inTransaction } }
    /// The indexes of the enabled channels.
    public var enabledChannelIndexes: [Int] {
        locked { state.firmware.channels.indices.filter { state.firmware.channels[$0].role != .disabled } }
    }
    public var channel0Name: String { locked { state.firmware.channels[0].settings.name } }

    public func resetObservations() {
        locked {
            state.received.removeAll()
            state.admin.removeAll()
            state.settingIds.removeAll()
            state.sosTexts.removeAll()
        }
    }

    // MARK: Shared with the firmware model (SimulatedNode+Firmware.swift)

    struct State {
        var firmware: SimulatedFirmware
        var crew: CrewKey?
        var friends: [Friend] = []
        var ownPosition: Fix?
        var ownMetrics: DeviceMetrics?
        var rebootCount: UInt32 = 1
        var stopped = false
        var personal: PersonalChannel?
        var air: SimulatedAir?

        var autoReceipts = false
        var receiptDelayMs: Int64 = 2_000
        var readDelayMs: Int64 = 8_000
        var replyToFirstText: String?
        var replyDelayMs: Int64 = 4_000
        var scriptedReplyDone = false
        var answerPositionRequests = false
        var positionReplyDelayMs: Int64 = 2_000
        var lastPositionReplyMs: [UInt32: Int64] = [:]
        var noChannelFriends: Set<UInt32> = []
        var noChannelDelayMs: Int64 = 2_000
        var rejectCode: Int32?
        var nodeFull = false
        var pairingFails = false
        var booting = false
        var bootGeneration = 0
        var rebootDurationMs: Int64 = 5_000

        var nextMeshId: UInt32 = 0x5100_0001
        var nextRoutingId: UInt32 = 0x5200_0001
        var nextAssignedId: UInt32 = 0x7100_0001
        var passkeyCounter: UInt32 = 0

        var historyLimit = SimulatedNode.defaultHistoryLimit
        var received: [ToRadio] = []
        var admin: [AdminMessage] = []
        var settingIds: [String] = []
        var sosTexts: [String] = []
        var wantConfigNonces: [UInt32] = []
        var heartbeatCount = 0
        var positionRepliesScheduled = 0

        /// Appends, then drops the oldest entries beyond `historyLimit`.
        mutating func capped<T>(_ path: WritableKeyPath<State, [T]>, adding new: [T]) {
            self[keyPath: path].append(contentsOf: new)
            let extra = self[keyPath: path].count - historyLimit
            if extra > 0 { self[keyPath: path].removeFirst(extra) }
        }

        init(firmware: SimulatedFirmware, crew: CrewKey?) {
            self.firmware = firmware
            self.crew = crew
        }
    }

    func locked<T>(_ body: () throws -> T) rethrows -> T {
        try lock.withLock(body)
    }

    /// Emits only while the link is up: a node has nobody to talk to otherwise.
    func emitIfLinked(_ replies: [MockTransport.Reply]) {
        guard transport.isConnected else { return }
        transport.emit(replies)
    }

    /// Runs `body` after `delayMs` on the clock, unless the node was stopped, or, with
    /// `needsLink`, the link was lost or renewed meanwhile.
    func schedule(afterMs delayMs: Int64, needsLink: Bool = true, _ body: @escaping @Sendable (SimulatedNode) -> Void) {
        let connects = transport.connectCount
        Task { [weak self, clock] in
            do { try await clock.sleep(forMs: delayMs) } catch { return }
            guard let self, !self.locked({ self.state.stopped }) else { return }
            if needsLink, !(self.transport.isConnected && self.transport.connectCount == connects) { return }
            body(self)
        }
    }

    /// The connect error the transport shows: a failed pairing, or the reboot in progress.
    func refreshConnectError() {
        let error: String? = locked {
            if state.pairingFails { return "pairing failed: wrong PIN" }
            return state.booting ? "node is rebooting" : nil
        }
        transport.connectError = error
    }
}
