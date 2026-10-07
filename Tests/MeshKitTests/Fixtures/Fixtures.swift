import Foundation
import MeshProto
import SwiftProtobuf
@testable import MeshKit

/// Synthetic `FromRadio` / `ToRadio` messages built from the pinned Meshtastic
/// protobufs (v2.7.26). UNVERIFIED against real firmware output: Phase 0 captures
/// (Tests/Fixtures/real/) will say how close these are.
///
/// All builders are pure and take defaults so a test names only what it cares about.
enum Fixtures {
    static let ownNodeNum: UInt32 = 0x1111_0001
    static let friendNodeNum: UInt32 = 0x2222_0002
    static let crewPsk = Data((0..<32).map { UInt8($0 &+ 1) })

    /// The firmware's default user id for a node number: `!` + 8 lowercase hex digits.
    static func userId(_ num: UInt32) -> String {
        String(format: "!%08x", num)
    }

    static func wire(_ message: FromRadio) -> Data {
        // Serializing a well-formed message cannot fail; a crash here is a fixture bug.
        try! message.serializedData()
    }

    static func wire(_ message: ToRadio) -> Data {
        try! message.serializedData()
    }

    // MARK: Shared pieces

    static func user(
        num: UInt32, longName: String? = nil, shortName: String? = nil, hwModel: HardwareModel = .tbeam
    ) -> User {
        var u = User()
        u.id = userId(num)
        u.longName = longName ?? "Node \(String(format: "%04x", num & 0xFFFF))"
        u.shortName = shortName ?? String(format: "%04x", num & 0xFFFF)
        u.hwModel = hwModel
        return u
    }

    static func position(
        latI: Int32 = 374_220_000, lngI: Int32 = -1_220_840_000, altitude: Int32 = 12,
        time: UInt32 = 0, precisionBits: UInt32 = 32
    ) -> Position {
        var p = Position()
        p.latitudeI = latI
        p.longitudeI = lngI
        p.altitude = altitude
        if time != 0 { p.time = time }
        p.precisionBits = precisionBits
        return p
    }

    static func deviceMetrics(
        batteryLevel: UInt32 = 87, voltage: Float = 4.05, uptimeSeconds: UInt32 = 3600
    ) -> DeviceMetrics {
        var m = DeviceMetrics()
        m.batteryLevel = batteryLevel
        m.voltage = voltage
        m.uptimeSeconds = uptimeSeconds
        return m
    }

    // MARK: Handshake messages

    static func myInfo(nodeNum: UInt32 = ownNodeNum, rebootCount: UInt32 = 1) -> FromRadio {
        var info = MyNodeInfo()
        info.myNodeNum = nodeNum
        info.rebootCount = rebootCount
        info.minAppVersion = 30200
        info.deviceID = Data((0..<16).map { UInt8($0) })
        info.pioEnv = "mock-node"
        var m = FromRadio()
        m.myInfo = info
        return m
    }

    /// The node's own entry, as the firmware sends it right after `myInfo`.
    static func ownNodeInfo(
        num: UInt32 = ownNodeNum, longName: String = "Mock Own", shortName: String = "OWN1",
        hwModel: HardwareModel = .tbeam, position: Position? = nil, batteryLevel: UInt32? = nil
    ) -> FromRadio {
        nodeInfo(
            num: num, longName: longName, shortName: shortName, hwModel: hwModel,
            lastHeardSec: 0, snr: 0, hopsAway: nil, position: position, batteryLevel: batteryLevel)
    }

    static func nodeInfo(
        num: UInt32 = friendNodeNum, longName: String? = nil, shortName: String? = nil,
        hwModel: HardwareModel = .tbeam, lastHeardSec: UInt32 = 1_700_000_000, snr: Float = 6.5,
        hopsAway: UInt32? = 0, position: Position? = nil, batteryLevel: UInt32? = nil
    ) -> FromRadio {
        var info = NodeInfo()
        info.num = num
        info.user = user(num: num, longName: longName, shortName: shortName, hwModel: hwModel)
        info.lastHeard = lastHeardSec
        info.snr = snr
        if let hopsAway { info.hopsAway = hopsAway }
        if let position { info.position = position }
        if let batteryLevel { info.deviceMetrics = deviceMetrics(batteryLevel: batteryLevel) }
        var m = FromRadio()
        m.nodeInfo = info
        return m
    }

    /// `count` friends with consecutive numbers starting at `firstNum`.
    static func nodeInfoList(count: Int, firstNum: UInt32 = 0x3000_0001) -> [FromRadio] {
        (0..<count).map { i in
            nodeInfo(num: firstNum + UInt32(i), lastHeardSec: 1_700_000_000 + UInt32(i), hopsAway: UInt32(i % 3))
        }
    }

    static func nodeInfoList(nums: [UInt32]) -> [FromRadio] {
        nums.map { nodeInfo(num: $0) }
    }

    static func metadata(firmwareVersion: String = "2.8.1.mock", hwModel: HardwareModel = .tbeam) -> FromRadio {
        var md = DeviceMetadata()
        md.firmwareVersion = firmwareVersion
        md.deviceStateVersion = 24
        md.hasBluetooth_p = true
        md.hwModel = hwModel
        var m = FromRadio()
        m.metadata = md
        return m
    }

    static func channel(
        index: Int32 = 0, role: Channel.Role = .primary, name: String = "crew", psk: Data = crewPsk
    ) -> FromRadio {
        var ch = Channel()
        ch.index = index
        ch.role = role
        if role != .disabled {
            var s = ChannelSettings()
            s.name = name
            s.psk = psk
            ch.settings = s
        }
        var m = FromRadio()
        m.channel = ch
        return m
    }

    /// What the firmware sends: every slot, the crew channel primary at 0, the rest disabled.
    static func channelSlots(count: Int = 8, name: String = "crew", psk: Data = crewPsk) -> [FromRadio] {
        (0..<count).map { i in
            i == 0
                ? channel(index: 0, role: .primary, name: name, psk: psk)
                : channel(index: Int32(i), role: .disabled)
        }
    }

    static func loraConfig(region: Config.LoRaConfig.RegionCode = .us, hopLimit: UInt32 = 3) -> FromRadio {
        var lora = Config.LoRaConfig()
        lora.usePreset = true
        lora.modemPreset = .longFast
        lora.region = region
        lora.hopLimit = hopLimit
        var c = Config()
        c.lora = lora
        var m = FromRadio()
        m.config = c
        return m
    }

    static func deviceConfig(role: Config.DeviceConfig.Role = .client) -> FromRadio {
        var d = Config.DeviceConfig()
        d.role = role
        var c = Config()
        c.device = d
        var m = FromRadio()
        m.config = c
        return m
    }

    static func positionConfig(gpsEnabled: Bool = true, broadcastSecs: UInt32 = 900) -> FromRadio {
        var p = Config.PositionConfig()
        p.gpsEnabled = gpsEnabled
        p.positionBroadcastSecs = broadcastSecs
        var c = Config()
        c.position = p
        var m = FromRadio()
        m.config = c
        return m
    }

    static func bluetoothConfig(enabled: Bool = true) -> FromRadio {
        var b = Config.BluetoothConfig()
        b.enabled = enabled
        var c = Config()
        c.bluetooth = b
        var m = FromRadio()
        m.config = c
        return m
    }

    /// A representative handful of `Config` variants (a real node sends all of them).
    static func configSamples() -> [FromRadio] {
        [deviceConfig(), positionConfig(), loraConfig(), bluetoothConfig()]
    }

    static func telemetryModuleConfig(deviceUpdateInterval: UInt32 = 1800) -> FromRadio {
        var t = ModuleConfig.TelemetryConfig()
        t.deviceUpdateInterval = deviceUpdateInterval
        var c = ModuleConfig()
        c.telemetry = t
        var m = FromRadio()
        m.moduleConfig = c
        return m
    }

    static func mqttModuleConfig(enabled: Bool = false) -> FromRadio {
        var q = ModuleConfig.MQTTConfig()
        q.enabled = enabled
        var c = ModuleConfig()
        c.mqtt = q
        var m = FromRadio()
        m.moduleConfig = c
        return m
    }

    static func serialModuleConfig(enabled: Bool = false) -> FromRadio {
        var s = ModuleConfig.SerialConfig()
        s.enabled = enabled
        var c = ModuleConfig()
        c.serial = s
        var m = FromRadio()
        m.moduleConfig = c
        return m
    }

    static func moduleConfigSamples() -> [FromRadio] {
        [mqttModuleConfig(), serialModuleConfig(), telemetryModuleConfig()]
    }

    static func fileInfo(name: String = "/prefs/config.proto", size: UInt32 = 1024) -> FromRadio {
        var f = FileInfo()
        f.fileName = name
        f.sizeBytes = size
        var m = FromRadio()
        m.fileInfo = f
        return m
    }

    /// Ends the handshake; `nonce` must be the one the phone sent in `wantConfigID`.
    static func configComplete(nonce: UInt32) -> FromRadio {
        var m = FromRadio()
        m.configCompleteID = nonce
        return m
    }

    /// In-place reboot notice (the link stays up; the phone must re-send want_config).
    static func rebooted() -> FromRadio {
        var m = FromRadio()
        m.rebooted = true
        return m
    }

    static func queueStatus(
        res: Int32 = 0, free: UInt32 = 16, maxlen: UInt32 = 16, meshPacketId: UInt32
    ) -> FromRadio {
        var q = QueueStatus()
        q.res = res
        q.free = free
        q.maxlen = maxlen
        q.meshPacketID = meshPacketId
        var m = FromRadio()
        m.queueStatus = q
        return m
    }

    static func logRecord(
        message: String = "mock log line", level: LogRecord.Level = .info, source: String = "mock", time: UInt32 = 0
    ) -> FromRadio {
        var r = LogRecord()
        r.message = message
        r.level = level
        r.source = source
        r.time = time
        var m = FromRadio()
        m.logRecord = r
        return m
    }

    // MARK: Mesh packets (FromRadio.packet)

    /// The bare `MeshPacket` (for tests that build `ToRadio` or inspect fields).
    static func rawMeshPacket(
        from: UInt32 = friendNodeNum, to: UInt32 = MeshKit.broadcastNode, id: UInt32 = 0x0100_0001,
        channel: UInt32 = 0, portNum: PortNum = .privateApp, payload: Data = Data(),
        hopLimit: UInt32 = 2, hopStart: UInt32 = 3, wantAck: Bool = false,
        rxSnr: Float = 5.5, rxRssi: Int32? = -80, rxTime: UInt32 = 0,
        requestID: UInt32 = 0
    ) -> MeshPacket {
        var d = DataMessage()
        d.portnum = portNum
        d.payload = payload
        d.requestID = requestID
        var p = MeshPacket()
        p.from = from
        p.to = to
        p.id = id
        p.channel = channel
        p.decoded = d
        p.hopLimit = hopLimit
        p.hopStart = hopStart
        p.wantAck = wantAck
        p.rxSnr = rxSnr
        if let rxRssi { p.rxRssi = rxRssi }
        if rxTime != 0 { p.rxTime = rxTime }
        return p
    }

    static func fromRadio(_ packet: MeshPacket) -> FromRadio {
        var m = FromRadio()
        m.packet = packet
        return m
    }

    /// A decoded data packet.
    static func meshPacket(
        from: UInt32 = friendNodeNum, to: UInt32 = MeshKit.broadcastNode, id: UInt32 = 0x0100_0001,
        channel: UInt32 = 0, portNum: PortNum = .privateApp, payload: Data = Data(),
        hopLimit: UInt32 = 2, hopStart: UInt32 = 3, wantAck: Bool = false,
        rxSnr: Float = 5.5, rxRssi: Int32? = -80, rxTime: UInt32 = 0
    ) -> FromRadio {
        fromRadio(
            rawMeshPacket(
                from: from, to: to, id: id, channel: channel, portNum: portNum, payload: payload,
                hopLimit: hopLimit, hopStart: hopStart, wantAck: wantAck, rxSnr: rxSnr, rxRssi: rxRssi,
                rxTime: rxTime))
    }

    /// POSITION_APP carrying a serialized `Position`.
    static func positionPacket(
        from: UInt32 = friendNodeNum, to: UInt32 = MeshKit.broadcastNode, id: UInt32 = 0x0100_0002,
        channel: UInt32 = 0, latI: Int32 = 374_220_000, lngI: Int32 = -1_220_840_000,
        altitude: Int32 = 12, time: UInt32 = 1_700_000_000, hopLimit: UInt32 = 2, hopStart: UInt32 = 3,
        rxSnr: Float = 5.5, rxRssi: Int32? = -80
    ) -> FromRadio {
        let payload = try! position(latI: latI, lngI: lngI, altitude: altitude, time: time).serializedData()
        return meshPacket(
            from: from, to: to, id: id, channel: channel, portNum: .positionApp, payload: payload,
            hopLimit: hopLimit, hopStart: hopStart, rxSnr: rxSnr, rxRssi: rxRssi)
    }

    /// TEXT_MESSAGE_APP (UTF-8 payload).
    static func textPacket(
        from: UInt32 = friendNodeNum, to: UInt32 = MeshKit.broadcastNode, id: UInt32 = 0x0100_0003,
        channel: UInt32 = 0, text: String = "hello", hopLimit: UInt32 = 2, hopStart: UInt32 = 3
    ) -> FromRadio {
        meshPacket(
            from: from, to: to, id: id, channel: channel, portNum: .textMessageApp,
            payload: Data(text.utf8), hopLimit: hopLimit, hopStart: hopStart)
    }

    /// PRIVATE_APP (256): where every `FestyEnvelope` travels.
    static func privateAppPacket(
        from: UInt32 = friendNodeNum, to: UInt32 = MeshKit.broadcastNode, id: UInt32 = 0x0100_0004,
        channel: UInt32 = 0, payload: Data = Data([0xDE, 0xAD, 0xBE, 0xEF]),
        hopLimit: UInt32 = 2, hopStart: UInt32 = 3, wantAck: Bool = false,
        rxSnr: Float = 5.5, rxRssi: Int32? = -80, rxTime: UInt32 = 0
    ) -> FromRadio {
        meshPacket(
            from: from, to: to, id: id, channel: channel, portNum: .privateApp, payload: payload,
            hopLimit: hopLimit, hopStart: hopStart, wantAck: wantAck, rxSnr: rxSnr, rxRssi: rxRssi,
            rxTime: rxTime)
    }

    /// NODEINFO_APP carrying a serialized `User`.
    static func nodeInfoPacket(
        from: UInt32 = friendNodeNum, to: UInt32 = MeshKit.broadcastNode, id: UInt32 = 0x0100_0005,
        channel: UInt32 = 0, longName: String? = nil, shortName: String? = nil
    ) -> FromRadio {
        let payload = try! user(num: from, longName: longName, shortName: shortName).serializedData()
        return meshPacket(from: from, to: to, id: id, channel: channel, portNum: .nodeinfoApp, payload: payload)
    }

    /// TELEMETRY_APP carrying device metrics.
    static func telemetryPacket(
        from: UInt32 = friendNodeNum, to: UInt32 = MeshKit.broadcastNode, id: UInt32 = 0x0100_0006,
        channel: UInt32 = 0, batteryLevel: UInt32 = 87, voltage: Float = 4.05, uptimeSeconds: UInt32 = 3600,
        time: UInt32 = 1_700_000_000
    ) -> FromRadio {
        var t = Telemetry()
        t.time = time
        t.deviceMetrics = deviceMetrics(batteryLevel: batteryLevel, voltage: voltage, uptimeSeconds: uptimeSeconds)
        return meshPacket(
            from: from, to: to, id: id, channel: channel, portNum: .telemetryApp,
            payload: try! t.serializedData())
    }

    /// A packet the node could not decrypt: only ciphertext, no `decoded`.
    static func encryptedPacket(
        from: UInt32 = friendNodeNum, to: UInt32 = MeshKit.broadcastNode, id: UInt32 = 0x0100_0007,
        channel: UInt32 = 0x55, bytes: Data = Data(repeating: 0xAB, count: 24)
    ) -> FromRadio {
        var p = MeshPacket()
        p.from = from
        p.to = to
        p.id = id
        p.channel = channel
        p.encrypted = bytes
        p.hopLimit = 2
        p.hopStart = 3
        p.rxSnr = 4
        return fromRadio(p)
    }

    // MARK: Routing results

    /// A routing result: ROUTING_APP whose `Data.requestID` is the id of the packet it answers.
    static func routing(
        requestId: UInt32, error: Routing.Error, from: UInt32, to: UInt32,
        id: UInt32 = 0x0200_0001, channel: UInt32 = 0
    ) -> FromRadio {
        var r = Routing()
        r.errorReason = error
        var packet = rawMeshPacket(
            from: from, to: to, id: id, channel: channel, portNum: .routingApp,
            payload: try! r.serializedData(), hopLimit: 3, hopStart: 3, rxSnr: 0, rxRssi: nil,
            requestID: requestId)
        packet.priority = .ack
        return fromRadio(packet)
    }

    /// The ack for `requestId` (error NONE).
    static func routingAck(
        requestId: UInt32, from: UInt32 = friendNodeNum, to: UInt32 = ownNodeNum,
        id: UInt32 = 0x0200_0001, channel: UInt32 = 0
    ) -> FromRadio {
        routing(requestId: requestId, error: .none, from: from, to: to, id: id, channel: channel)
    }

    /// A routing failure for `requestId` (MAX_RETRANSMIT, NO_CHANNEL, TOO_LARGE, ...).
    static func routingFailure(
        requestId: UInt32, error: Routing.Error = .maxRetransmit, from: UInt32 = ownNodeNum,
        to: UInt32 = ownNodeNum, id: UInt32 = 0x0200_0002, channel: UInt32 = 0
    ) -> FromRadio {
        routing(requestId: requestId, error: error, from: from, to: to, id: id, channel: channel)
    }

    // MARK: ToRadio builders and inspectors

    static func toRadioWantConfig(nonce: UInt32) -> ToRadio {
        var t = ToRadio()
        t.wantConfigID = nonce
        return t
    }

    static func toRadioPacket(_ packet: MeshPacket) -> ToRadio {
        var t = ToRadio()
        t.packet = packet
        return t
    }

    static func toRadioHeartbeat(nonce: UInt32 = 0) -> ToRadio {
        var h = Heartbeat()
        h.nonce = nonce
        var t = ToRadio()
        t.heartbeat = h
        return t
    }

    static func toRadioDisconnect() -> ToRadio {
        var t = ToRadio()
        t.disconnect = true
        return t
    }

    /// The nonce of a `want_config_id` request, or nil for any other `ToRadio`.
    static func wantConfigId(from toRadio: ToRadio) -> UInt32? {
        if case .wantConfigID(let nonce)? = toRadio.payloadVariant { return nonce }
        return nil
    }

    /// The `MeshPacket`s among `sent`, in order.
    static func packets(in sent: [ToRadio]) -> [MeshPacket] {
        sent.compactMap { t in
            if case .packet(let p)? = t.payloadVariant { return p }
            return nil
        }
    }

    static func heartbeats(in sent: [ToRadio]) -> [Heartbeat] {
        sent.compactMap { t in
            if case .heartbeat(let h)? = t.payloadVariant { return h }
            return nil
        }
    }

    /// Every want_config nonce in `sent`, in order.
    static func wantConfigIds(in sent: [ToRadio]) -> [UInt32] {
        sent.compactMap(wantConfigId(from:))
    }
}

extension FromRadio {
    /// Serialized bytes as the node would put them on the wire.
    var fixtureWire: Data { Fixtures.wire(self) }
}

extension ToRadio {
    var fixtureWire: Data { Fixtures.wire(self) }
}
