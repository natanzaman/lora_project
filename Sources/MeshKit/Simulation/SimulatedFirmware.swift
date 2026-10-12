import Foundation
import MeshProto

/// The configuration a `SimulatedNode` serves and changes. A public-API equivalent of the
/// test fixture `MockFirmware`, modelled on firmware v2.7.26 (`AdminModule.cpp`,
/// `Channels.cpp`, `NodeDB.cpp`) and on spec section 13, not copied from MeshKit's own plan
/// code, so `NodeConfigExecutor` is checked against an independent description.
/// UNVERIFIED against a real node beyond what Phase 0 measured.
struct SimulatedFirmware: Sendable, Equatable {
    var channels: [Channel]
    var device = Config.DeviceConfig()
    var lora = Config.LoRaConfig()
    var position = Config.PositionConfig()
    var bluetooth = Config.BluetoothConfig()
    var security = Config.SecurityConfig()
    var telemetry = ModuleConfig.TelemetryConfig()
    var owner = User()
    /// Between `begin_edit_settings` and `commit_edit_settings`.
    var inTransaction = false
    /// What flash holds while a transaction is open: writes after `begin_edit_settings` live
    /// in RAM only, so a reboot before the commit comes back with this.
    var saved: Saved?

    struct Saved: Sendable, Equatable {
        var channels: [Channel]
        var device: Config.DeviceConfig
        var lora: Config.LoRaConfig
        var position: Config.PositionConfig
        var bluetooth: Config.BluetoothConfig
        var security: Config.SecurityConfig
        var telemetry: ModuleConfig.TelemetryConfig
        var owner: User
    }

    /// The public default LongFast key (a firmware constant, not a secret).
    static let publicPsk = Data([0x01])
    /// The firmware's default BLE pairing code (anyone can guess it).
    static let defaultFixedPin: UInt32 = 123_456

    // MARK: Scenarios

    /// A node out of the box after `--set lora.region US` (docs/hardware.md step 3),
    /// including the boot coercion that turned 900 s into 3600 s.
    static func factory(longName: String = "Meshtastic sim1", shortName: String = "sim1") -> SimulatedFirmware {
        var fw = SimulatedFirmware(channels: (0..<8).map { i in
            var c = Channel()
            c.index = Int32(i)
            return c
        })
        var primary = Channel()
        primary.index = 0
        primary.role = .primary
        primary.settings.psk = publicPsk
        primary.settings.moduleSettings.positionPrecision = 13
        fw.channels[0] = primary
        fw.device.role = .client
        fw.device.nodeInfoBroadcastSecs = 10800
        fw.lora.usePreset = true
        fw.lora.modemPreset = .longFast
        fw.lora.region = .us
        fw.lora.hopLimit = 3
        fw.lora.txPower = 30
        fw.position.gpsMode = .enabled
        fw.position.gpsUpdateInterval = 120
        fw.position.positionBroadcastSecs = 900
        fw.position.positionBroadcastSmartEnabled = true
        fw.position.broadcastSmartMinimumDistance = 100
        fw.position.broadcastSmartMinimumIntervalSecs = 30
        fw.bluetooth.enabled = true
        fw.bluetooth.mode = .fixedPin
        fw.bluetooth.fixedPin = defaultFixedPin
        // Obviously fake: a fixed pattern, so a log or report that shows it is easy to spot.
        fw.security.privateKey = Data(repeating: 0x5A, count: 32)
        fw.security.publicKey = Data(repeating: 0x3C, count: 32)
        // A factory reset: device telemetry off and "never" (docs/hardware.md, real T1000-E).
        fw.telemetry.deviceTelemetryEnabled = false
        fw.telemetry.deviceUpdateInterval = 2_147_483_647
        fw.telemetry.environmentScreenEnabled = true
        fw.owner.longName = longName
        fw.owner.shortName = shortName
        fw.owner.hwModel = .trackerT1000E
        fw.boot()
        return fw
    }

    /// What the crew-only layout of spec 13.3 leaves on a node, written out from the spec table.
    static func configured(crewName: String, crewPsk: Data, fixedPin: Int) -> SimulatedFirmware {
        var fw = factory()
        var crew = Channel()
        crew.index = 0
        crew.role = .primary
        crew.settings.name = crewName
        crew.settings.psk = crewPsk
        crew.settings.moduleSettings.positionPrecision = 32
        crew.settings.uplinkEnabled = false
        crew.settings.downlinkEnabled = false
        fw.channels[0] = crew
        fw.device.role = .client
        fw.device.rebroadcastMode = .all
        fw.lora.region = .us
        fw.lora.usePreset = true
        fw.lora.modemPreset = .longFast
        fw.lora.hopLimit = 3
        fw.lora.channelNum = 20
        fw.position.gpsMode = .enabled
        fw.position.gpsUpdateInterval = 120
        fw.position.positionBroadcastSecs = 600
        fw.position.positionBroadcastSmartEnabled = true
        fw.position.broadcastSmartMinimumDistance = 25
        fw.bluetooth.enabled = true
        fw.bluetooth.mode = .fixedPin
        fw.bluetooth.fixedPin = UInt32(clamping: fixedPin)
        fw.telemetry.environmentMeasurementEnabled = false
        fw.telemetry.environmentScreenEnabled = false
        fw.telemetry.deviceTelemetryEnabled = true
        fw.telemetry.deviceUpdateInterval = 1800
        return fw
    }

    /// Another crew's node: channel 0 is a crew-style channel with a name and key that are not ours.
    static func otherCrew() -> SimulatedFirmware {
        var fw = factory()
        var crew = Channel()
        crew.index = 0
        crew.role = .primary
        crew.settings.name = "fm0badcafe"
        crew.settings.psk = Data((0..<32).map { UInt8(($0 &* 5) &+ 11) })
        crew.settings.moduleSettings.positionPrecision = 32
        fw.channels[0] = crew
        fw.position.positionBroadcastSecs = 600
        fw.bluetooth.fixedPin = 100_000 + 7_777
        return fw
    }

    /// A button triple press: the mode changes in RAM and in flash (also in the copy a
    /// transaction keeps, so a reboot does not undo it).
    mutating func setGpsMode(_ mode: Config.PositionConfig.GpsMode) {
        position.gpsMode = mode
        saved?.position.gpsMode = mode
    }

    // MARK: Boot (NodeDB.cpp constructor)

    /// The default-channel minimums: if the first channel with a non-zero position
    /// precision is the public default channel, raise the intervals and save them.
    mutating func boot() {
        guard let first = channels.first(where: {
            $0.role != .disabled && $0.hasSettings && $0.settings.hasModuleSettings
                && $0.settings.moduleSettings.positionPrecision != 0
        }) else { return }
        let isDefault = first.settings.psk == Self.publicPsk
            && (first.settings.name.isEmpty || first.settings.name == "LongFast")
        guard isDefault else { return }
        position.positionBroadcastSecs = max(position.positionBroadcastSecs, 3600)
        position.broadcastSmartMinimumIntervalSecs = max(position.broadcastSmartMinimumIntervalSecs, 300)
        telemetry.deviceUpdateInterval = max(telemetry.deviceUpdateInterval, 1800)
    }

    // MARK: Admin (AdminModule.cpp)

    enum Effect: Equatable {
        case none
        /// Saved: the link goes down and the node restarts (the commit, or a write outside a transaction).
        case commit
        /// `reboot_seconds`: the node resets after this long, saving nothing.
        case reboot(seconds: Int32)
    }

    mutating func apply(_ admin: AdminMessage) -> Effect {
        switch admin.payloadVariant {
        case .setChannel(let c)?:
            // Channels::setChannel: a new PRIMARY demotes any other PRIMARY.
            if c.role == .primary {
                for i in channels.indices where channels[i].role == .primary { channels[i].role = .secondary }
            }
            if (0..<8).contains(Int(c.index)) { channels[Int(c.index)] = c }
            return .none  // saved at once, never reboots
        case .beginEditSettings?:
            if !inTransaction { saved = snapshot() }
            inTransaction = true
            return .none
        case .commitEditSettings?:
            inTransaction = false
            saved = nil
            return .commit
        case .rebootSeconds(let seconds)?:
            return .reboot(seconds: seconds)
        case .setConfig(let config)?:
            switch config.payloadVariant {
            case .device(let d)?: device = d
            case .lora(let l)?: lora = l
            case .position(let p)?: position = p
            case .bluetooth(let b)?: bluetooth = b
            case .security(let s)?: security = s
            default: break
            }
            return inTransaction ? .none : .commit
        case .setModuleConfig(let module)?:
            if case .telemetry(let t)? = module.payloadVariant { telemetry = t }
            return inTransaction ? .none : .commit
        case .setOwner(let o)?:
            if !o.longName.isEmpty { owner.longName = o.longName }
            if !o.shortName.isEmpty { owner.shortName = o.shortName }
            return inTransaction ? .none : .commit
        default:
            return .none
        }
    }

    /// A reboot: `Power::reboot` resets the chip and nothing saves on the way, so an open
    /// transaction is dropped. Then the boot-time coercions run.
    mutating func reboot() {
        if let saved { restore(saved) }
        saved = nil
        inTransaction = false
        boot()
    }

    private func snapshot() -> Saved {
        Saved(
            channels: channels, device: device, lora: lora, position: position, bluetooth: bluetooth,
            security: security, telemetry: telemetry, owner: owner)
    }

    private mutating func restore(_ s: Saved) {
        channels = s.channels
        device = s.device
        lora = s.lora
        position = s.position
        bluetooth = s.bluetooth
        security = s.security
        telemetry = s.telemetry
        owner = s.owner
    }

    // MARK: Setting ids (spec 13.4)

    /// The setting ids whose value differs between two states, in spec order.
    static func changedSettingIds(from a: SimulatedFirmware, to b: SimulatedFirmware) -> [String] {
        var ids: [String] = []
        func check<T: Equatable>(_ id: String, _ x: T, _ y: T) { if x != y { ids.append(id) } }
        let (c0, d0) = (a.channels[0], b.channels[0])
        check("channel[0].role", c0.role, d0.role)
        check("channel[0].name", Array(c0.settings.name.utf8), Array(d0.settings.name.utf8))
        check("channel[0].psk", c0.settings.psk, d0.settings.psk)
        check("channel[0].position_precision", c0.settings.moduleSettings.positionPrecision,
              d0.settings.moduleSettings.positionPrecision)
        check("channel[0].uplink_enabled", c0.settings.uplinkEnabled, d0.settings.uplinkEnabled)
        check("channel[0].downlink_enabled", c0.settings.downlinkEnabled, d0.settings.downlinkEnabled)
        for i in 1..<8 { check("channel[\(i)].role", a.channels[i].role, b.channels[i].role) }
        check("device.role", a.device.role, b.device.role)
        check("device.rebroadcast_mode", a.device.rebroadcastMode, b.device.rebroadcastMode)
        check("lora.region", a.lora.region, b.lora.region)
        check("lora.use_preset", a.lora.usePreset, b.lora.usePreset)
        check("lora.modem_preset", a.lora.modemPreset, b.lora.modemPreset)
        check("lora.hop_limit", a.lora.hopLimit, b.lora.hopLimit)
        check("lora.channel_num", a.lora.channelNum, b.lora.channelNum)
        check("position.gps_mode", a.position.gpsMode, b.position.gpsMode)
        check("position.gps_update_interval", a.position.gpsUpdateInterval, b.position.gpsUpdateInterval)
        check("position.position_broadcast_secs", a.position.positionBroadcastSecs, b.position.positionBroadcastSecs)
        check("position.position_broadcast_smart_enabled", a.position.positionBroadcastSmartEnabled,
              b.position.positionBroadcastSmartEnabled)
        check("position.broadcast_smart_minimum_distance", a.position.broadcastSmartMinimumDistance,
              b.position.broadcastSmartMinimumDistance)
        check("bluetooth.enabled", a.bluetooth.enabled, b.bluetooth.enabled)
        check("bluetooth.mode", a.bluetooth.mode, b.bluetooth.mode)
        check("bluetooth.fixed_pin", a.bluetooth.fixedPin, b.bluetooth.fixedPin)
        check("telemetry.environment_measurement_enabled", a.telemetry.environmentMeasurementEnabled,
              b.telemetry.environmentMeasurementEnabled)
        check("telemetry.environment_screen_enabled", a.telemetry.environmentScreenEnabled,
              b.telemetry.environmentScreenEnabled)
        check("telemetry.device_telemetry_enabled", a.telemetry.deviceTelemetryEnabled,
              b.telemetry.deviceTelemetryEnabled)
        check("telemetry.device_update_interval", a.telemetry.deviceUpdateInterval, b.telemetry.deviceUpdateInterval)
        check("owner.long_name", Array(a.owner.longName.utf8), Array(b.owner.longName.utf8))
        check("owner.short_name", Array(a.owner.shortName.utf8), Array(b.owner.shortName.utf8))
        return ids
    }

    // MARK: Config dump (PhoneAPI)

    func ownNodeInfo(num: UInt32, position: Position?, metrics: DeviceMetrics?) -> FromRadio {
        var info = NodeInfo()
        info.num = num
        var user = owner
        user.id = String(format: "!%08x", num)
        info.user = user
        if let position { info.position = position }
        if let metrics { info.deviceMetrics = metrics }
        var m = FromRadio()
        m.nodeInfo = info
        return m
    }

    var channelDump: [FromRadio] {
        channels.map { c in
            var m = FromRadio()
            m.channel = c
            return m
        }
    }

    var configDump: [FromRadio] {
        var sections: [Config] = []
        var c = Config()
        c.device = device
        sections.append(c)
        c = Config()
        c.position = position
        sections.append(c)
        c = Config()
        c.lora = lora
        sections.append(c)
        c = Config()
        c.bluetooth = bluetooth
        sections.append(c)
        c = Config()
        c.security = security
        sections.append(c)
        return sections.map { s in
            var m = FromRadio()
            m.config = s
            return m
        }
    }

    var moduleConfigDump: [FromRadio] {
        var mqtt = ModuleConfig()
        mqtt.mqtt = ModuleConfig.MQTTConfig()
        var tel = ModuleConfig()
        tel.telemetry = telemetry
        return [mqtt, tel].map { module in
            var m = FromRadio()
            m.moduleConfig = module
            return m
        }
    }
}
