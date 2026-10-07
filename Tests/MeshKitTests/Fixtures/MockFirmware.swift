import Foundation
import MeshProto
@testable import MeshKit

/// The node-side configuration `MockNode` serves and changes when `emulatesAdmin`
/// is on. Modelled on firmware v2.7.26 (`AdminModule.cpp`, `Channels.cpp`,
/// `NodeDB.cpp`), not on spec section 13, so NodeConfig tests check one against the
/// other. UNVERIFIED against a real node beyond what Phase 0 measured.
struct MockFirmware: Sendable, Equatable {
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
    /// `security.is_managed`: local admin messages are ignored.
    var isManaged = false

    /// A T1000-E out of the box after `--set lora.region US` (docs/hardware.md step 3),
    /// including the boot coercion that turned 900 s into 3600 s.
    static func factory(longName: String = "Meshtastic cefe", shortName: String = "cefe") -> MockFirmware {
        var fw = MockFirmware(channels: (0..<8).map { i in
            var c = Channel()
            c.index = Int32(i)
            return c
        })
        var primary = Channel()
        primary.index = 0
        primary.role = .primary
        primary.settings.psk = Data([0x01])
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
        fw.bluetooth.fixedPin = 100_000 + 23_456
        // Never a real key: a fixed test pattern so redaction can be asserted.
        fw.security.privateKey = Data(repeating: 0x5A, count: 32)
        fw.security.publicKey = Data(repeating: 0x3C, count: 32)
        fw.telemetry.deviceUpdateInterval = 1800
        fw.telemetry.environmentScreenEnabled = true
        fw.owner.longName = longName
        fw.owner.shortName = shortName
        fw.owner.hwModel = .trackerT1000E
        fw.boot()
        return fw
    }

    // MARK: Boot (NodeDB.cpp constructor)

    /// The default-channel minimums: if the first channel with a non-zero position
    /// precision is the public default channel, raise the intervals and save them.
    mutating func boot() {
        guard let first = channels.first(where: {
            $0.role != .disabled && $0.hasSettings && $0.settings.hasModuleSettings
                && $0.settings.moduleSettings.positionPrecision != 0
        }) else { return }
        let isDefault = first.settings.psk == Data([0x01])
            && (first.settings.name.isEmpty || first.settings.name == "LongFast")
        guard isDefault else { return }
        position.positionBroadcastSecs = max(position.positionBroadcastSecs, 3600)
        position.broadcastSmartMinimumIntervalSecs = max(position.broadcastSmartMinimumIntervalSecs, 300)
        telemetry.deviceUpdateInterval = max(telemetry.deviceUpdateInterval, 1800)
    }

    // MARK: Admin (AdminModule.cpp)

    enum Effect: Equatable {
        case none
        /// Saved with the default `shouldReboot`: reboots a few seconds later.
        case reboot
        /// `commit_edit_settings`: BLE goes down at once, then the reboot.
        case commit
    }

    mutating func apply(_ admin: AdminMessage) -> Effect {
        guard !isManaged else { return .none }
        switch admin.payloadVariant {
        case .setChannel(let c)?:
            // Channels::setChannel: a new PRIMARY demotes any other PRIMARY.
            if c.role == .primary {
                for i in channels.indices where channels[i].role == .primary { channels[i].role = .secondary }
            }
            if (0..<8).contains(Int(c.index)) { channels[Int(c.index)] = c }
            if owner.isLicensed { stripPsks() }
            return .none  // saveChanges(SEGMENT_CHANNELS, false)
        case .beginEditSettings?:
            inTransaction = true
            return .none
        case .commitEditSettings?:
            inTransaction = false
            return .commit
        case .setConfig(let config)?:
            switch config.payloadVariant {
            case .device(let d)?: device = d
            case .lora(let l)?: lora = l
            case .position(let p)?: position = p
            case .bluetooth(let b)?: bluetooth = b
            case .security(let s)?: security = s
            default: break
            }
            return inTransaction ? .none : .reboot
        case .setModuleConfig(let module)?:
            if case .telemetry(let t)? = module.payloadVariant { telemetry = t }
            return inTransaction ? .none : .reboot
        case .setOwner(let o)?:
            if !o.longName.isEmpty { owner.longName = o.longName }
            if !o.shortName.isEmpty { owner.shortName = o.shortName }
            if owner.isLicensed != o.isLicensed {
                owner.isLicensed = o.isLicensed
                if owner.isLicensed { stripPsks() }
            }
            return inTransaction ? .none : .reboot
        default:
            return .none
        }
    }

    /// Channels::ensureLicensedOperation: ham mode forbids encryption.
    private mutating func stripPsks() {
        for i in channels.indices where channels[i].hasSettings && !channels[i].settings.psk.isEmpty {
            channels[i].settings.psk = Data()
        }
    }

    // MARK: Config dump (PhoneAPI)

    func ownNodeInfo(num: UInt32) -> FromRadio {
        var info = NodeInfo()
        info.num = num
        var user = owner
        user.id = String(format: "!%08x", num)
        info.user = user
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
        var sec = security
        sec.isManaged = isManaged
        c.security = sec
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
