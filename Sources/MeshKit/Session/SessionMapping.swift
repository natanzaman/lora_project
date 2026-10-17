import Foundation
import MeshProto
import SwiftProtobuf

/// Proto enum case names. SwiftProtobuf keeps its name table internal, so we read
/// the name back through the public text format. Value 0 is never printed there
/// (proto3 default), hence the explicit zero names.
enum SessionProtoNames {
    static func hardwareModel(_ model: HardwareModel) -> String {
        if model.rawValue == 0 { return "UNSET" }
        var user = User()
        user.hwModel = model
        return name(of: "hw_model", in: user.textFormatString(), raw: model.rawValue)
    }

    static func routingError(_ error: Routing.Error) -> String {
        if error.rawValue == 0 { return "NONE" }
        var routing = Routing()
        routing.errorReason = error
        return name(of: "error_reason", in: routing.textFormatString(), raw: error.rawValue)
    }

    static func channelRole(_ role: Channel.Role) -> String {
        switch role {
        case .disabled: return "DISABLED"
        case .primary: return "PRIMARY"
        case .secondary: return "SECONDARY"
        case .UNRECOGNIZED(let n): return "UNKNOWN(\(n))"
        }
    }

    private static func name(of field: String, in text: String, raw: Int) -> String {
        let prefix = "\(field): "
        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix(prefix) else { continue }
            let value = String(trimmed.dropFirst(prefix.count))
            // Unrecognised values print as their number.
            if Int(value) != nil { return "UNKNOWN(\(raw))" }
            return value
        }
        return "UNKNOWN(\(raw))"
    }

    /// `!` + 8 hex digits, the firmware's id format (also used in logs).
    static func hex(_ num: UInt32) -> String {
        String(format: "!%08x", num)
    }
}

extension MeshUser {
    init(_ user: User) {
        self.init(
            id: user.id, longName: user.longName, shortName: user.shortName,
            hwModel: SessionProtoNames.hardwareModel(user.hwModel))
    }
}

extension MeshNode {
    /// Merges a NodeDB record from the node. Fields the record does not carry keep
    /// their value. Returns the position it held, if it was a usable fix, tagged with `origin`.
    @discardableResult
    mutating func apply(nodeInfo info: NodeInfo, receivedAtMs: Int64, origin: PositionOrigin) -> NodePosition? {
        if info.hasUser { user = MeshUser(info.user) }
        if info.lastHeard != 0 { lastHeardMs = Int64(info.lastHeard) * 1000 }
        // 0 dB with no last_heard is "never heard", not a measurement.
        if info.lastHeard != 0 || info.snr != 0 { snr = info.snr }
        if info.hasHopsAway { hopsAway = Int(info.hopsAway) }
        if info.hasDeviceMetrics { apply(deviceMetrics: info.deviceMetrics) }
        var fix: NodePosition?
        if info.hasPosition,
            let p = NodePosition(nodeNum: info.num, position: info.position, receivedAtMs: receivedAtMs, origin: origin)
        {
            position = p
            fix = p
        }
        return fix
    }

    mutating func apply(deviceMetrics m: DeviceMetrics) {
        if m.hasBatteryLevel { batteryLevel = Int(m.batteryLevel) }
        if m.hasVoltage { voltage = m.voltage }
        if m.hasChannelUtilization { channelUtilization = m.channelUtilization }
        if m.hasAirUtilTx { airUtilTx = m.airUtilTx }
    }
}
