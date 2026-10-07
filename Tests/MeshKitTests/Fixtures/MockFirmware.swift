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
    /// What flash holds while a transaction is open: writes after `begin_edit_settings`
    /// live in RAM only (`AdminModule::saveChanges` skips the save), so a reboot before
    /// the commit comes back with this.
    var saved: Saved?
    /// `security.is_managed`: local admin messages are ignored.
    var isManaged = false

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
            if !inTransaction { saved = snapshot() }
            inTransaction = true
            return .none
        case .commitEditSettings?:
            inTransaction = false
            saved = nil
            return .commit
        case .rebootSeconds?:
            // AdminModule::reboot: Power::reboot resets the chip and nothing saves on the way.
            if let saved { restore(saved) }
            saved = nil
            inTransaction = false
            return .reboot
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

/// Sits in front of a `MockNode` and makes one admin write fail the ways spec 13.4
/// names (a non-zero `res`, no `QueueStatus`, a link that dies). Records every admin
/// message the phone wrote, the failed one included (the node never sees that one).
final class MockAdminFaults: @unchecked Sendable {
    enum Fault: Sendable, Equatable {
        /// `QueueStatus.res` = this; not applied.
        case reject(Int32)
        /// No QueueStatus at all; not applied.
        case silent
        /// The link dies before the node takes it.
        case dropLink
        /// The node takes it (and reboots if it would), but its QueueStatus is lost.
        case answerLost
    }

    let node: MockNode
    private let lock = NSLock()
    private var _failAt: Int?
    private var _fault: Fault
    private var _sent: [AdminMessage] = []
    private var _beforeBegin: MockFirmware?
    private var _onFail: (@Sendable () -> Void)?

    /// `failAt`: 0-based index of the admin write that fails; nil fails none.
    init(node: MockNode, failAt: Int?, fault: Fault = .reject(3)) {
        self.node = node
        _failAt = failAt
        _fault = fault
    }

    /// Every admin message written, in order.
    var sent: [AdminMessage] { locked { _sent } }
    /// The node's firmware as `begin_edit_settings` arrived (what a discard must restore).
    var firmwareBeforeBegin: MockFirmware? { locked { _beforeBegin } }
    var failAt: Int? {
        get { locked { _failAt } }
        set { locked { _failAt = newValue } }
    }

    /// Runs right after the failing write (for example to keep the link down).
    func onFail(_ body: (@Sendable () -> Void)?) { locked { _onFail = body } }

    func install(on transport: MockTransport) {
        transport.responder = { [self] in respond(to: $0) }
    }

    func respond(to toRadio: ToRadio) -> [MockTransport.Reply] {
        guard case .packet(let p)? = toRadio.payloadVariant, p.to == node.myNodeNum,
              case .decoded(let data)? = p.payloadVariant, data.portnum == .adminApp,
              let admin = try? AdminMessage(serializedBytes: data.payload)
        else { return node.respond(to: toRadio) }
        let firmware = node.firmware
        let (fault, hook): (Fault?, (@Sendable () -> Void)?) = locked {
            if case .beginEditSettings? = admin.payloadVariant, _beforeBegin == nil { _beforeBegin = firmware }
            _sent.append(admin)
            return _sent.count - 1 == _failAt ? (_fault, _onFail) : (nil, nil)
        }
        guard let fault else { return node.respond(to: toRadio) }
        defer { hook?() }
        switch fault {
        case .reject(let code): return [.fromRadio(Fixtures.queueStatus(res: code, meshPacketId: p.id))]
        case .silent: return []
        case .dropLink: return [.disconnect(reason: "link lost")]
        case .answerLost:
            return node.respond(to: toRadio).filter { reply in
                guard case .fromRadio(let f) = reply, case .queueStatus? = f.payloadVariant else { return true }
                return false
            }
        }
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}
