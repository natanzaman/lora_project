import Foundation
import MeshProto

/// Inputs to the node configuration besides the crew key (spec 13.2).
///
/// The PIN is a pairing secret: `description` and mirrors never show it.
public struct NodeConfigOptions: Sendable, Equatable {
    /// Required (spec 13.2): 100000 to 999999 and not the firmware default 123456. The
    /// firmware prints it as a decimal, so a leading zero would vanish.
    public var blePin: Int?
    /// Set together with `ownerShortName` or not at all.
    public var ownerLongName: String?
    public var ownerShortName: String?
    /// Development only: allows a missing PIN, and the node keeps its current one (on a
    /// factory node the public 123456). Never turn it on by default; warn whenever it is on.
    public var developmentKeepNodePin: Bool

    public init(
        blePin: Int? = nil, ownerLongName: String? = nil, ownerShortName: String? = nil,
        developmentKeepNodePin: Bool = false
    ) {
        self.blePin = blePin
        self.ownerLongName = ownerLongName
        self.ownerShortName = ownerShortName
        self.developmentKeepNodePin = developmentKeepNodePin
    }

    /// Throws `missingPin`, `badPin` or `badOwnerName` (spec 13.2), in that order.
    public func validate() throws {
        try NodeConfigPlan.validate(self)
    }
}

extension NodeConfigOptions: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String {
        let owner = ownerLongName.map { "\"\($0)\"" } ?? "none"
        return "NodeConfigOptions(blePin: \(blePin == nil ? "none" : "<redacted>"), "
            + "developmentKeepNodePin: \(developmentKeepNodePin), owner: \(owner))"
    }

    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

public enum NodeConfigError: Error, Sendable, Equatable {
    /// No BLE PIN, and `developmentKeepNodePin` is off.
    case missingPin
    /// The BLE PIN is outside 100000 to 999999, or is the firmware default 123456.
    case badPin
    /// Owner names: only one given, empty, too long, whitespace only or a control character.
    case badOwnerName
    /// The session is not connected and handshaken.
    case notReady
    /// An SOS needs every channel above 0 disabled first, bar the SOS channel itself at index 1
    /// (spec 13.6 step 1).
    case extraChannelsPresent
    /// The SOS text is empty or longer than 200 UTF-8 bytes.
    case badSOSText
    /// The node refused a write (`QueueStatus.res`).
    case writeRejected(step: String, code: Int)
    /// A write could not be handed to the node.
    case writeFailed(step: String, reason: String)
    /// No answer, or no reconnect after a reboot, in time.
    case timedOut(String)
    /// Two config downloads in a row lacked a channel slot or the node's own user.
    case incompleteConfig
    /// Channel 0 is not this crew's (name and PSK): the connect cleanup writes nothing
    /// (spec 13.5). Only an explicit configuration overwrites such a node.
    case notConfiguredForCrew
    /// A write inside the configuration transaction failed at `step`; nothing was
    /// committed and the node was told to reboot to drop the open transaction (spec
    /// 13.4). Unless `reboot` is `.confirmed`, the node may still hold it until it restarts.
    case transactionDiscarded(step: String, reason: String, reboot: NodeConfigRebootState)
    /// `commit_edit_settings` was handed to the node and its outcome stayed unknown (no
    /// QueueStatus in 10 s, the link lost first, or no restart seen after an answered commit), and
    /// the discard reboot that follows an unknown commit was not confirmed (spec 13.4 "The commit").
    /// `reboot` is that reboot's state (`neverDelivered` when none was written, as after a cancel).
    /// The node may hold unsaved values until it is power cycled.
    case commitUnconfirmed(reason: String, reboot: NodeConfigRebootState)
}

/// What became of the discard reboot after a failed write inside the transaction
/// (spec 13.4). Only `.confirmed` means the node dropped the open transaction.
public enum NodeConfigRebootState: String, Sendable, Equatable, Codable {
    /// Delivered (its own `QueueStatus` res 0), then the link went down and a new handshake followed.
    case confirmed
    /// Delivered, but the node was not seen to restart before the deadline.
    case deliveredNoRestartSeen
    /// The node never answered a reboot write with res 0 before the deadline.
    case neverDelivered
}

/// The layout this build supports (spec 13.1). Others were dropped by Phase 0.
public enum NodeConfigLayout: String, Sendable, Equatable, Codable {
    case crewOnly = "crew-only"
}

// MARK: - Planned settings

/// A planned value. Text compares as UTF-8 bytes (spec 13.4), not by Swift's
/// canonical equivalence.
enum NodeConfigValue: Sendable, Equatable {
    case bool(Bool)
    case uint(UInt32)
    case enumRaw(Int)
    case text([UInt8])

    static func string(_ s: String) -> NodeConfigValue { .text(Array(s.utf8)) }
}

enum NodeConfigSection: String, Sendable, Equatable, CaseIterable {
    case device, lora, position, bluetooth, telemetry, owner

    /// The vector/admin operation that writes this section.
    var operation: String {
        switch self {
        case .device, .lora, .position, .bluetooth: return "set_config"
        case .telemetry: return "set_module_config"
        case .owner: return "set_owner"
        }
    }
}

/// Every non-channel setting the plan can check. The raw value is the setting id.
enum NodeConfigField: String, Sendable, Equatable, CaseIterable {
    case deviceRole = "device.role"
    case deviceRebroadcastMode = "device.rebroadcast_mode"
    case loraRegion = "lora.region"
    case loraUsePreset = "lora.use_preset"
    case loraModemPreset = "lora.modem_preset"
    case loraHopLimit = "lora.hop_limit"
    case loraChannelNum = "lora.channel_num"
    case positionGpsMode = "position.gps_mode"
    case positionGpsUpdateInterval = "position.gps_update_interval"
    case positionBroadcastSecs = "position.position_broadcast_secs"
    case positionSmartEnabled = "position.position_broadcast_smart_enabled"
    case positionSmartMinimumDistance = "position.broadcast_smart_minimum_distance"
    case bluetoothEnabled = "bluetooth.enabled"
    case bluetoothMode = "bluetooth.mode"
    case bluetoothFixedPin = "bluetooth.fixed_pin"
    case telemetryEnvironmentMeasurement = "telemetry.environment_measurement_enabled"
    case telemetryEnvironmentScreen = "telemetry.environment_screen_enabled"
    case telemetryDeviceEnabled = "telemetry.device_telemetry_enabled"
    case telemetryDeviceInterval = "telemetry.device_update_interval"
    case ownerLongName = "owner.long_name"
    case ownerShortName = "owner.short_name"

    var section: NodeConfigSection {
        NodeConfigSection(rawValue: String(rawValue.prefix { $0 != "." }))!
    }

    /// The protobuf field name.
    var fieldName: String { String(rawValue.drop { $0 != "." }.dropFirst()) }

    func read(_ s: NodeConfigState) -> NodeConfigValue {
        switch self {
        case .deviceRole: return .enumRaw(s.device.role.rawValue)
        case .deviceRebroadcastMode: return .enumRaw(s.device.rebroadcastMode.rawValue)
        case .loraRegion: return .enumRaw(s.lora.region.rawValue)
        case .loraUsePreset: return .bool(s.lora.usePreset)
        case .loraModemPreset: return .enumRaw(s.lora.modemPreset.rawValue)
        case .loraHopLimit: return .uint(s.lora.hopLimit)
        case .loraChannelNum: return .uint(s.lora.channelNum)
        case .positionGpsMode: return .enumRaw(s.position.gpsMode.rawValue)
        case .positionGpsUpdateInterval: return .uint(s.position.gpsUpdateInterval)
        case .positionBroadcastSecs: return .uint(s.position.positionBroadcastSecs)
        case .positionSmartEnabled: return .bool(s.position.positionBroadcastSmartEnabled)
        case .positionSmartMinimumDistance: return .uint(s.position.broadcastSmartMinimumDistance)
        case .bluetoothEnabled: return .bool(s.bluetooth.enabled)
        case .bluetoothMode: return .enumRaw(s.bluetooth.mode.rawValue)
        case .bluetoothFixedPin: return .uint(s.bluetooth.fixedPin)
        case .telemetryEnvironmentMeasurement: return .bool(s.telemetry.environmentMeasurementEnabled)
        case .telemetryEnvironmentScreen: return .bool(s.telemetry.environmentScreenEnabled)
        case .telemetryDeviceEnabled: return .bool(s.telemetry.deviceTelemetryEnabled)
        case .telemetryDeviceInterval: return .uint(s.telemetry.deviceUpdateInterval)
        case .ownerLongName: return .string(s.owner.longName)
        case .ownerShortName: return .string(s.owner.shortName)
        }
    }

    func write(_ value: NodeConfigValue, into s: inout NodeConfigState) {
        switch (self, value) {
        case (.deviceRole, .enumRaw(let v)): s.device.role = .init(rawValue: v) ?? .UNRECOGNIZED(v)
        case (.deviceRebroadcastMode, .enumRaw(let v)):
            s.device.rebroadcastMode = .init(rawValue: v) ?? .UNRECOGNIZED(v)
        case (.loraRegion, .enumRaw(let v)): s.lora.region = .init(rawValue: v) ?? .UNRECOGNIZED(v)
        case (.loraUsePreset, .bool(let v)): s.lora.usePreset = v
        case (.loraModemPreset, .enumRaw(let v)): s.lora.modemPreset = .init(rawValue: v) ?? .UNRECOGNIZED(v)
        case (.loraHopLimit, .uint(let v)): s.lora.hopLimit = v
        case (.loraChannelNum, .uint(let v)): s.lora.channelNum = v
        case (.positionGpsMode, .enumRaw(let v)): s.position.gpsMode = .init(rawValue: v) ?? .UNRECOGNIZED(v)
        case (.positionGpsUpdateInterval, .uint(let v)): s.position.gpsUpdateInterval = v
        case (.positionBroadcastSecs, .uint(let v)): s.position.positionBroadcastSecs = v
        case (.positionSmartEnabled, .bool(let v)): s.position.positionBroadcastSmartEnabled = v
        case (.positionSmartMinimumDistance, .uint(let v)): s.position.broadcastSmartMinimumDistance = v
        case (.bluetoothEnabled, .bool(let v)): s.bluetooth.enabled = v
        case (.bluetoothMode, .enumRaw(let v)): s.bluetooth.mode = .init(rawValue: v) ?? .UNRECOGNIZED(v)
        case (.bluetoothFixedPin, .uint(let v)): s.bluetooth.fixedPin = v
        case (.telemetryEnvironmentMeasurement, .bool(let v)): s.telemetry.environmentMeasurementEnabled = v
        case (.telemetryEnvironmentScreen, .bool(let v)): s.telemetry.environmentScreenEnabled = v
        case (.telemetryDeviceEnabled, .bool(let v)): s.telemetry.deviceTelemetryEnabled = v
        case (.telemetryDeviceInterval, .uint(let v)): s.telemetry.deviceUpdateInterval = v
        case (.ownerLongName, .text(let v)): s.owner.longName = String(decoding: v, as: UTF8.self)
        case (.ownerShortName, .text(let v)): s.owner.shortName = String(decoding: v, as: UTF8.self)
        default: preconditionFailure("NodeConfigField \(rawValue) cannot hold \(value)")
        }
    }
}

struct NodeConfigSetting: Sendable, Equatable {
    var field: NodeConfigField
    var value: NodeConfigValue
}

/// One section write: the planned fields of operations 4 to 9.
struct NodeConfigSectionWrite: Sendable, Equatable {
    var section: NodeConfigSection
    var settings: [NodeConfigSetting]
}

/// A full channel slot write (spec 13.3 operation 1, or the SOS channel).
struct NodeConfigChannelWrite: Sendable, Equatable {
    var index: Int
    var role: Channel.Role
    var name: String
    var psk: Data
    var positionPrecision: UInt32
    var uplinkEnabled = false
    var downlinkEnabled = false
    /// Keep the slot's other settings (spec 13.3); the SOS channel is written fresh.
    var mergesCurrent = true
}

/// Section writes carry the planned PIN and channel writes the PSK: a printed plan,
/// diff or step shows neither (spec 13.2).
extension NodeConfigSectionWrite: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var description: String {
        "\(section.operation) \(section.rawValue) (\(settings.map(\.field.rawValue).joined(separator: ", ")))"
    }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

extension NodeConfigChannelWrite: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var description: String { "set_channel \(index) \(role) (<redacted>)" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

enum NodeConfigStep: Sendable, Equatable {
    case setChannel(NodeConfigChannelWrite)
    /// Plan form of operation 2; a diff expands it into `disableChannel`s.
    case removeChannelsAbove(Int)
    case disableChannel(Int)
    case beginEditSettings
    case writeSection(NodeConfigSectionWrite)
    case commitEditSettings
    /// `AdminMessage.reboot_seconds`: drops an open transaction unsaved (spec 13.4).
    case reboot(seconds: Int32)

    /// The discard reboot after a failed write inside the transaction.
    static let discardReboot = NodeConfigStep.reboot(seconds: NodeConfigPlan.discardRebootSeconds)

    /// Short name for reports and errors; never contains a secret.
    var label: String {
        switch self {
        case .setChannel(let c): return "set_channel \(c.index)"
        case .removeChannelsAbove(let i): return "remove_channels_above \(i)"
        case .disableChannel(let i): return "set_channel \(i) DISABLED"
        case .beginEditSettings: return "begin_edit_settings"
        case .writeSection(let w): return "\(w.section.operation) \(w.section.rawValue)"
        case .commitEditSettings: return "commit_edit_settings"
        case .reboot: return "reboot"
        }
    }

    /// Operations 1 and 2: saved at once, before the transaction.
    var isChannelWrite: Bool {
        switch self {
        case .setChannel, .removeChannelsAbove, .disableChannel: return true
        default: return false
        }
    }
}

// MARK: - Node state

/// The two things of a crew the node holds (spec 2), all the send gate and the crew
/// match need. Kept instead of the `CrewKey`, so a long-lived `Session` does not hold the
/// crew key itself. It does hold the channel PSK, a secret (it reads the crew's traffic
/// on the Meshtastic layer): never shown, logged or reflected, hence the redaction below.
struct CrewChannelIdentity: Sendable, Equatable {
    /// UTF-8 bytes of the channel name `fm<keyId>`.
    let name: [UInt8]
    let psk: Data

    init(crewKey: CrewKey) {
        name = Array(crewKey.channelName.utf8)
        psk = crewKey.channelPSK
    }
}

extension CrewChannelIdentity: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var description: String { "CrewChannelIdentity(<redacted>)" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

/// `SendGateIdentity` with the key reduced to what the match needs, so a long-lived `Session` does not
/// hold a key (see `CrewChannelIdentity`).
enum ResolvedSendGate: Sendable, Equatable {
    case none
    case ownPersonal(CrewChannelIdentity)
    case crewKeysOnly

    init(_ identity: SendGateIdentity) {
        switch identity {
        case .none: self = .none
        case .ownPersonal(let key): self = .ownPersonal(CrewChannelIdentity(crewKey: key))
        case .crewKeysOnly: self = .crewKeysOnly
        }
    }
}

/// Where a packet goes, as the send gate sees it (spec 13.5).
enum SendGateTarget: Sendable, Equatable {
    case broadcast
    /// The client's own node (admin messages).
    case own
    /// Any other node: a direct packet.
    case other
}

/// What the plan reads from the node's config dump. Holds the crew PSK and the
/// BLE PIN in memory only: it is never logged or persisted, and its descriptions
/// are redacted. The security section (private key) is deliberately not kept.
struct NodeConfigState: Sendable, Equatable {
    var channels: [Int: Channel] = [:]
    var device = Config.DeviceConfig()
    var lora = Config.LoRaConfig()
    var position = Config.PositionConfig()
    var bluetooth = Config.BluetoothConfig()
    var telemetry = ModuleConfig.TelemetryConfig()
    /// The node's own `User`, so `set_owner` keeps fields such as `is_licensed`.
    var owner = User()
    /// False until the dump carried our own `NodeInfo.user`: `owner` is then a guess.
    var hasOwner = false

    /// A slot missing from the dump is DISABLED with empty settings (spec 13.4).
    func channel(_ index: Int) -> Channel {
        if let c = channels[index] { return c }
        var c = Channel()
        c.index = Int32(index)
        return c
    }

    /// Indexes 1 to 7 whose role is not DISABLED, ascending.
    var enabledExtraChannels: [Int] {
        (1...7).filter { channel($0).role != .disabled }
    }

    /// Slots the dump did not carry. The firmware always sends all 8, so a gap means
    /// lost frames, and the slot may well be enabled.
    var missingChannels: [Int] {
        (0...7).filter { channels[$0] == nil }
    }

    /// What the direct-packet guard must assume (spec 13.5).
    var mayHaveExtraChannels: Bool {
        !enabledExtraChannels.isEmpty || missingChannels.contains { $0 > 0 }
    }

    /// Enough to plan against without guessing.
    var isComplete: Bool { missingChannels.isEmpty && hasOwner }

    /// Spec 13.5: channel 0 is PRIMARY and carries this crew's name and PSK (bytes; the
    /// other settings do not count). A slot 0 missing from the dump has neither, so never
    /// matches; one that is DISABLED or SECONDARY does not either.
    func matchesCrew(_ crewKey: CrewKey) -> Bool {
        matchesCrew(CrewChannelIdentity(crewKey: crewKey))
    }

    func matchesCrew(_ crew: CrewChannelIdentity) -> Bool {
        guard let c = channels[0], c.role == .primary else { return false }
        return Array(c.settings.name.utf8) == crew.name && c.settings.psk == crew.psk
    }

    /// The send gate, the crew-channel rule, the direct-packet rule and the node-restarting rule
    /// (spec 13.5), in that order: nil when the packet may be written to a node in this state.
    /// `nodeRestarting` (the node is restarting and the packet is not the discard reboot) refuses
    /// every packet, those the gate exempts included. `gate` `.none` is a
    /// client that holds no key (no gate, no crew-channel rule, only the
    /// direct-packet rule). The size limits (6.3) are checked by the caller, before all three.
    ///
    /// Gated while the crew match fails: any PRIVATE_APP packet (whatever `to` and
    /// channel) and any direct packet. While it holds, a PRIVATE_APP packet on a channel
    /// other than 0 is refused (`notCrewChannel`): index 1 is where the public SOS channel
    /// lives. Packets to our own node (admin) and broadcasts of other ports (the SOS text)
    /// are never gated.
    func sendRefusal(
        gate: ResolvedSendGate, portNum: Int, target: SendGateTarget, channel: UInt32, nodeRestarting: Bool = false
    ) -> PacketSendError? {
        switch gate {
        case .none:
            break
        case .crewKeysOnly:
            // Draft 10: no personal channel, so the match never holds.
            if portNum == MeshKit.privateAppPort || target == .other { return .notConfiguredForCrew }
        case .ownPersonal(let identity):
            if !matchesCrew(identity) {
                if portNum == MeshKit.privateAppPort || target == .other { return .notConfiguredForCrew }
            } else if portNum == MeshKit.privateAppPort, channel != 0 {
                return .notCrewChannel
            }
        }
        if target == .other, mayHaveExtraChannels { return .extraChannelEnabled }
        return nodeRestarting ? .nodeRestarting : nil
    }

    /// The connect cleanup (spec 13.5): operation 2 alone, highest index first, and
    /// only on this crew's node; nil on any other node.
    func connectRemovals(crewKey: CrewKey) -> [NodeConfigStep]? {
        guard matchesCrew(crewKey) else { return nil }
        return enabledExtraChannels.reversed().map { .disableChannel($0) }
    }
}

extension NodeConfigState: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var description: String {
        let roles = (0...7).map { SessionProtoNames.channelRole(channel($0).role) }
        return "NodeConfigState(channels: \(roles), <settings redacted>)"
    }

    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

// MARK: - The plan

/// The ordered operations of spec 13.3 for one crew and options. Pure: it never
/// looks at a node. `diff(against:)` turns it into the writes a node needs.
struct NodeConfigPlan: Sendable, Equatable {
    static let layout = NodeConfigLayout.crewOnly
    /// The US LongFast frequency slot: djb2("LongFast") mod 104 + 1.
    static let usLongFastSlot: UInt32 = 20
    /// `defaultBLEPin` in the firmware: anyone can guess it.
    static let firmwareDefaultPin = 123_456
    static let validPins = 100_000...999_999
    /// Device telemetry on air every 30 min (spec 13.3 operation 8).
    static let deviceTelemetryIntervalSecs: UInt32 = 1800
    /// `reboot_seconds` of the discard reboot (spec 13.4): the node resets this long
    /// after taking it, without saving.
    static let discardRebootSeconds: Int32 = 2

    let crewChannel: NodeConfigChannelWrite
    let sections: [NodeConfigSectionWrite]
    /// False only under `developmentKeepNodePin`: the node keeps its own PIN.
    let pinGiven: Bool
    let ownerGiven: Bool

    init(crewKey: CrewKey, options: NodeConfigOptions = .init()) throws {
        try Self.validate(options)
        crewChannel = NodeConfigChannelWrite(
            index: 0, role: .primary, name: crewKey.channelName, psk: crewKey.channelPSK, positionPrecision: 32)
        var bluetooth = [
            NodeConfigSetting(field: .bluetoothEnabled, value: .bool(true)),
            NodeConfigSetting(field: .bluetoothMode, value: .enumRaw(Config.BluetoothConfig.PairingMode.fixedPin.rawValue)),
        ]
        if let pin = options.blePin {
            bluetooth.append(NodeConfigSetting(field: .bluetoothFixedPin, value: .uint(UInt32(pin))))
        }
        var sections = [
            NodeConfigSectionWrite(section: .device, settings: [
                NodeConfigSetting(field: .deviceRole, value: .enumRaw(Config.DeviceConfig.Role.client.rawValue)),
                NodeConfigSetting(
                    field: .deviceRebroadcastMode, value: .enumRaw(Config.DeviceConfig.RebroadcastMode.all.rawValue)),
            ]),
            NodeConfigSectionWrite(section: .lora, settings: [
                NodeConfigSetting(field: .loraRegion, value: .enumRaw(Config.LoRaConfig.RegionCode.us.rawValue)),
                NodeConfigSetting(field: .loraUsePreset, value: .bool(true)),
                NodeConfigSetting(field: .loraModemPreset, value: .enumRaw(Config.LoRaConfig.ModemPreset.longFast.rawValue)),
                NodeConfigSetting(field: .loraHopLimit, value: .uint(UInt32(MeshKit.defaultHopLimit))),
                NodeConfigSetting(field: .loraChannelNum, value: .uint(Self.usLongFastSlot)),
            ]),
            NodeConfigSectionWrite(section: .position, settings: [
                NodeConfigSetting(field: .positionGpsMode, value: .enumRaw(Config.PositionConfig.GpsMode.enabled.rawValue)),
                NodeConfigSetting(field: .positionGpsUpdateInterval, value: .uint(120)),
                NodeConfigSetting(field: .positionBroadcastSecs, value: .uint(120)),
                NodeConfigSetting(field: .positionSmartEnabled, value: .bool(true)),
                NodeConfigSetting(field: .positionSmartMinimumDistance, value: .uint(25)),
            ]),
            NodeConfigSectionWrite(section: .bluetooth, settings: bluetooth),
            NodeConfigSectionWrite(section: .telemetry, settings: [
                NodeConfigSetting(field: .telemetryEnvironmentMeasurement, value: .bool(false)),
                NodeConfigSetting(field: .telemetryEnvironmentScreen, value: .bool(false)),
                NodeConfigSetting(field: .telemetryDeviceEnabled, value: .bool(true)),
                NodeConfigSetting(field: .telemetryDeviceInterval, value: .uint(Self.deviceTelemetryIntervalSecs)),
            ]),
        ]
        if let long = options.ownerLongName, let short = options.ownerShortName {
            sections.append(NodeConfigSectionWrite(section: .owner, settings: [
                NodeConfigSetting(field: .ownerLongName, value: .string(long)),
                NodeConfigSetting(field: .ownerShortName, value: .string(short)),
            ]))
        }
        self.sections = sections
        pinGiven = options.blePin != nil
        ownerGiven = options.ownerLongName != nil
    }

    /// Spec 13.2: a missing PIN, a bad PIN, then the owner names. The development option
    /// only allows a missing PIN; a given one is checked as usual.
    static func validate(_ options: NodeConfigOptions) throws {
        switch options.blePin {
        case nil:
            if !options.developmentKeepNodePin { throw NodeConfigError.missingPin }
        case let pin?:
            if !validPins.contains(pin) || pin == firmwareDefaultPin { throw NodeConfigError.badPin }
        }
        switch (options.ownerLongName, options.ownerShortName) {
        case (nil, nil):
            break
        case (let long?, let short?):
            guard validOwnerName(long, maxBytes: 39), validOwnerName(short, maxBytes: 4) else {
                throw NodeConfigError.badOwnerName
            }
        default:
            throw NodeConfigError.badOwnerName
        }
    }

    /// `User.long_name`/`short_name` hold 40/5 bytes including the terminator; the
    /// firmware rejects ASCII-whitespace-only names.
    private static func validOwnerName(_ name: String, maxBytes: Int) -> Bool {
        let count = name.utf8.count
        guard count >= 1, count <= maxBytes else { return false }
        let scalars = name.unicodeScalars
        if scalars.allSatisfy({ " \t\n\u{0B}\u{0C}\r".unicodeScalars.contains($0) }) { return false }
        return !scalars.contains { $0.value < 0x20 || $0.value == 0x7F }
    }

    /// Operations 1 to 10 in order.
    var steps: [NodeConfigStep] {
        [.setChannel(crewChannel), .removeChannelsAbove(0), .beginEditSettings]
            + sections.map { .writeSection($0) } + [.commitEditSettings]
    }

    // MARK: Diff (spec 13.4)

    struct Diff: Sendable, Equatable {
        /// Setting ids in plan order.
        var differs: [String]
        /// Only what differs, in plan order; empty when nothing differs.
        var writes: [NodeConfigStep]

        /// What a client sends when `writes[index]` fails (spec 13.4): the writes up to
        /// and including it, then the discard reboot if it was `begin_edit_settings` or
        /// later. A failed channel write ends the run.
        func sent(failingAt index: Int) -> [NodeConfigStep] {
            let upTo = Array(writes.prefix(index + 1))
            guard let failed = upTo.last, !failed.isChannelWrite else { return upTo }
            return upTo + [.discardReboot]
        }
    }

    func diff(against state: NodeConfigState) -> Diff {
        var differs = channelDiffers(state)
        let crewDiffers = !differs.isEmpty
        let extra = state.enabledExtraChannels
        differs += extra.map { "channel[\($0)].role" }
        var sectionWrites: [NodeConfigSectionWrite] = []
        for write in sections {
            let bad = write.settings.filter { $0.field.read(state) != $0.value }.map(\.field.rawValue)
            differs += bad
            if !bad.isEmpty { sectionWrites.append(write) }
        }
        var writes: [NodeConfigStep] = []
        if crewDiffers { writes.append(.setChannel(crewChannel)) }
        writes += extra.reversed().map { .disableChannel($0) }
        if !sectionWrites.isEmpty {
            writes += [.beginEditSettings] + sectionWrites.map { .writeSection($0) } + [.commitEditSettings]
        }
        return Diff(differs: differs, writes: writes)
    }

    private func channelDiffers(_ state: NodeConfigState) -> [String] {
        let c = state.channel(0)
        let want = crewChannel
        var out: [String] = []
        if c.role != want.role { out.append("channel[0].role") }
        if Array(c.settings.name.utf8) != Array(want.name.utf8) { out.append("channel[0].name") }
        if c.settings.psk != want.psk { out.append("channel[0].psk") }
        // The firmware's boot check skips a channel without module_settings.
        if !c.settings.hasModuleSettings || c.settings.moduleSettings.positionPrecision != want.positionPrecision {
            out.append("channel[0].position_precision")
        }
        if c.settings.uplinkEnabled != want.uplinkEnabled { out.append("channel[0].uplink_enabled") }
        if c.settings.downlinkEnabled != want.downlinkEnabled { out.append("channel[0].downlink_enabled") }
        return out
    }
}

// MARK: - SOS (spec 13.6)

enum NodeConfigSOS {
    static let channelIndex = 1
    static let add = NodeConfigChannelWrite(
        index: channelIndex, role: .secondary, name: "LongFast", psk: Data([0x01]), positionPrecision: 0,
        mergesCurrent: false)
    static let maxTextBytes = 200

    /// Spec 13.6 step 1, over the channel slots (a slot not in `channels` is DISABLED): no
    /// channel at index 1 to 7 is enabled, except the SOS channel itself at index 1, on any
    /// node. Pure: the dump's completeness is the caller's check.
    static func preconditionHolds(_ channels: [Int: Channel]) -> Bool {
        for index in 1...7 {
            guard let channel = channels[index], channel.role != .disabled else { continue }
            if index == channelIndex, isSOSChannel(channel) { continue }
            return false
        }
        return true
    }

    /// What an SOS interrupted after step 2 leaves (spec 13.6 step 1): role SECONDARY, name
    /// exactly the bytes `LongFast`, PSK exactly `01`, position precision 0 (no module
    /// settings counts as 0). The other fields do not count.
    static func isSOSChannel(_ channel: Channel) -> Bool {
        let settings = channel.settings
        let precision = settings.hasModuleSettings ? settings.moduleSettings.positionPrecision : 0
        return channel.role == .secondary && Array(settings.name.utf8) == Array(add.name.utf8)
            && settings.psk == add.psk && precision == add.positionPrecision
    }
}

// MARK: - Admin messages

extension NodeConfigStep {
    /// The `AdminMessage` for this step: the node's current message with the planned
    /// fields applied (writes replace whole messages). Nil for the plan-only form.
    func adminMessage(current state: NodeConfigState) -> AdminMessage? {
        var admin = AdminMessage()
        switch self {
        case .setChannel(let write):
            var channel = write.mergesCurrent ? state.channel(write.index) : Channel()
            Self.apply(write, to: &channel)
            admin.setChannel = channel
        case .disableChannel(let index):
            var channel = Channel()
            channel.index = Int32(index)
            channel.role = .disabled
            admin.setChannel = channel
        case .removeChannelsAbove:
            return nil
        case .beginEditSettings:
            admin.beginEditSettings = true
        case .commitEditSettings:
            admin.commitEditSettings = true
        case .reboot(let seconds):
            admin.rebootSeconds = seconds
        case .writeSection(let write):
            var next = state
            for setting in write.settings { setting.field.write(setting.value, into: &next) }
            var config = Config()
            switch write.section {
            case .device: config.device = next.device
            case .lora: config.lora = next.lora
            case .position: config.position = next.position
            case .bluetooth: config.bluetooth = next.bluetooth
            case .telemetry:
                var module = ModuleConfig()
                module.telemetry = next.telemetry
                admin.setModuleConfig = module
                return admin
            case .owner:
                admin.setOwner = next.owner
                return admin
            }
            admin.setConfig = config
        }
        return admin
    }

    static func apply(_ write: NodeConfigChannelWrite, to channel: inout Channel) {
        channel.index = Int32(write.index)
        channel.role = write.role
        var settings = channel.settings
        settings.name = write.name
        settings.psk = write.psk
        settings.moduleSettings.positionPrecision = write.positionPrecision
        settings.uplinkEnabled = write.uplinkEnabled
        settings.downlinkEnabled = write.downlinkEnabled
        channel.settings = settings
    }

    /// What the node holds after this step succeeds (the readback model, for tests
    /// and for the Session's direct-packet guard).
    func applied(to state: NodeConfigState) -> NodeConfigState {
        var next = state
        switch self {
        case .setChannel, .disableChannel:
            if let channel = adminMessage(current: state)?.setChannel { next.channels[Int(channel.index)] = channel }
        case .writeSection(let write):
            for setting in write.settings { setting.field.write(setting.value, into: &next) }
        case .removeChannelsAbove, .beginEditSettings, .commitEditSettings, .reboot:
            break
        }
        return next
    }
}
