import Foundation
import MeshProto

/// Field-test lines that need memory: my node's battery and utilisation, the node's transmit
/// queue, every packet heard, the phone's battery. Pure: the caller passes `nowMs` and records
/// what comes back. It complements `DiagnosticMapper`, which keeps dropping `.packet` and
/// `.queueStatus`; the app feeds every session event to both.
///
/// Nothing here keeps a coordinate or text: only my own node number (to skip my own traffic), the
/// last values logged, and between a reload and the handshake that follows it, each node's four
/// stats values.
public struct DiagnosticFieldTracker: Sendable {
    public static let nodeStatsIntervalMs: Int64 = 60_000
    public static let txQueueIntervalMs: Int64 = 1_000
    public static let phoneBatteryIntervalMs: Int64 = 300_000

    private struct Stats: Equatable {
        var battery: Int?
        var voltage: Float?
        var channelUtil: Float?
        var airUtilTx: Float?

        init(_ node: MeshNode) {
            battery = node.batteryLevel
            voltage = Self.finite(node.voltage)
            channelUtil = Self.finite(node.channelUtilization)
            airUtilTx = Self.finite(node.airUtilTx)
        }

        /// NaN or infinity would make the JSON encoder throw and lose the whole line.
        static func finite(_ value: Float?) -> Float? { value.flatMap { $0.isFinite ? $0 : nil } }

        var isEmpty: Bool { battery == nil && voltage == nil && channelUtil == nil && airUtilTx == nil }
    }

    private var myNode: UInt32?
    private var lastStats: Stats?
    /// Rows of the last `.nodesReloaded`, kept until the handshake that follows names my node.
    private var reloadedStats: [UInt32: Stats] = [:]
    private var lastStatsAtMs: Int64?

    private var lastQueueFree: Int?
    private var lastQueueAtMs: Int64?
    private var heldQueue: (free: Int, maxLen: Int)?
    private var lowestFree: Int?

    private var lastBatteryLevel: Int?
    private var lastBatteryCharging: Bool?
    private var lastBatteryAtMs: Int64?

    public init() {}

    /// True while a `txQueue` line is held back; call `flush` about a second later.
    public var hasPendingQueue: Bool { heldQueue != nil }

    public mutating func kinds(for event: SessionEvent, nowMs: Int64) -> [DiagnosticKind] {
        switch event {
        case .handshakeComplete(let me):
            if myNode != me.nodeNum {
                myNode = me.nodeNum
                lastStats = nil
                lastStatsAtMs = nil
            }
            // Session reloads the node DB before it reports the handshake, so my row is already here.
            defer { reloadedStats = [:] }
            return reloadedStats[me.nodeNum].map { stats($0, nowMs: nowMs) } ?? []
        case .nodeUpdated(let node):
            guard node.num == myNode else { return [] }
            return stats(Stats(node), nowMs: nowMs)
        case .nodesReloaded(let nodes):
            reloadedStats = Dictionary(nodes.map { ($0.num, Stats($0)) }, uniquingKeysWith: { $1 })
            return []
        case .queueStatus(let free, let maxlen):
            return queue(free: free, maxLen: maxlen, nowMs: nowMs)
        case .packet(let packet):
            return heard(packet)
        case .state, .position, .debugText, .log, .note:
            return []
        }
    }

    /// The held `txQueue` line, once a second has passed since the last one; `force` ignores the
    /// spacing (the app is stopping and would otherwise lose it).
    public mutating func flush(nowMs: Int64, force: Bool = false) -> [DiagnosticKind] {
        guard let held = heldQueue, force || queueDue(nowMs: nowMs) else { return [] }
        return [emitQueue(free: held.free, maxLen: held.maxLen, nowMs: nowMs)]
    }

    public mutating func phoneBattery(level: Int, charging: Bool, nowMs: Int64) -> [DiagnosticKind] {
        guard (0...100).contains(level) else { return [] }
        let chargingChanged = lastBatteryCharging.map { $0 != charging } ?? true
        let levelDue = lastBatteryLevel != level
            && (lastBatteryAtMs.map { nowMs - $0 >= Self.phoneBatteryIntervalMs } ?? true)
        guard chargingChanged || levelDue else { return [] }
        lastBatteryLevel = level
        lastBatteryCharging = charging
        lastBatteryAtMs = nowMs
        return [.phoneBattery(level: level, charging: charging)]
    }

    // MARK: Node stats

    private mutating func stats(_ now: Stats, nowMs: Int64) -> [DiagnosticKind] {
        guard let me = myNode else { return [] }
        if now == lastStats || (lastStats == nil && now.isEmpty) { return [] }
        if let at = lastStatsAtMs, nowMs - at < Self.nodeStatsIntervalMs { return [] }
        lastStats = now
        lastStatsAtMs = nowMs
        return [.nodeStats(
            node: NodeTag(me), battery: now.battery, voltage: now.voltage, channelUtil: now.channelUtil,
            airUtilTx: now.airUtilTx)]
    }

    // MARK: Transmit queue

    private func queueDue(nowMs: Int64) -> Bool {
        lastQueueAtMs.map { nowMs - $0 >= Self.txQueueIntervalMs } ?? true
    }

    private mutating func queue(free: Int, maxLen: Int, nowMs: Int64) -> [DiagnosticKind] {
        let lowest = min(lowestFree ?? free, free)
        lowestFree = lowest
        // A dip that came back to the last logged value still deserves its line.
        guard free != lastQueueFree || lowest < free else {
            heldQueue = nil
            lowestFree = nil
            return []
        }
        guard queueDue(nowMs: nowMs) else {
            heldQueue = (free, maxLen)
            return []
        }
        return [emitQueue(free: free, maxLen: maxLen, nowMs: nowMs)]
    }

    private mutating func emitQueue(free: Int, maxLen: Int, nowMs: Int64) -> DiagnosticKind {
        let low = lowestFree.flatMap { $0 < free ? $0 : nil }
        lastQueueFree = free
        lastQueueAtMs = nowMs
        heldQueue = nil
        lowestFree = nil
        return .txQueue(free: free, maxLen: maxLen, lowest: low)
    }

    // MARK: Packets

    private func heard(_ packet: ReceivedPacket) -> [DiagnosticKind] {
        if packet.isFromMe || packet.from == myNode { return [] }
        let noMetrics = packet.rxSnr == 0 && packet.rxRssi == 0
        return [.packetHeard(
            from: NodeTag(packet.from), port: Self.port(packet.portNum), hops: packet.hopsAway,
            snr: noMetrics || !packet.rxSnr.isFinite ? nil : packet.rxSnr, rssi: noMetrics ? nil : Int(packet.rxRssi))]
    }

    static func port(_ number: Int) -> DiagnosticPort {
        if number == MeshKit.privateAppPort { return .crew }
        switch PortNum(rawValue: number) {
        case .textMessageApp: return .text
        case .positionApp: return .position
        case .nodeinfoApp: return .nodeinfo
        case .telemetryApp: return .telemetry
        default: return .other
        }
    }
}
