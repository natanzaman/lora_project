import Foundation

/// Timing and policy knobs for `Session`. Every default is a named constant so a
/// test (or a field-tuned build) can say which one it overrides.
public struct SessionConfig: Sendable, Equatable {
    /// How long the node gets to answer `want_config` before we drop and retry.
    public static let defaultHandshakeTimeoutMs: Int64 = 30_000
    public static let defaultReconnectBaseDelayMs: Int64 = 1_000
    public static let defaultReconnectFactor: Double = 2
    public static let defaultReconnectMaxDelayMs: Int64 = 30_000
    /// ±25 % so several phones do not hammer one node in lockstep.
    public static let defaultReconnectJitterFraction: Double = 0.25
    /// Keeps the node's API session alive while idle (UNVERIFIED on firmware).
    public static let defaultHeartbeatIntervalMs: Int64 = 300_000
    public static let defaultQueueWaitTimeoutMs: Int64 = 30_000
    public static let defaultPendingResultExpiryMs: Int64 = 600_000
    public static let defaultMaxPendingResults = 256
    public static let defaultUnansweredWriteExpiryMs: Int64 = 5_000
    /// Firmware 2.7.26 may never push the QueueStatus that ends a full queue (it is lost while
    /// no phone reads, or after a reconnect): after this long stuck, ask with a heartbeat.
    public static let defaultQueueProbeAfterMs: Int64 = 15_000
    public static let defaultQueueProbeBackoffMs: [Int64] = [30_000, 60_000]

    public var handshakeTimeoutMs: Int64
    public var reconnectBaseDelayMs: Int64
    public var reconnectFactor: Double
    public var reconnectMaxDelayMs: Int64
    public var reconnectJitterFraction: Double
    /// `<= 0` disables heartbeats.
    public var heartbeatIntervalMs: Int64
    /// How long `send` waits for a free node queue slot.
    public var queueWaitTimeoutMs: Int64
    /// Pending packet results older than this are forgotten (no result is emitted).
    public var pendingResultExpiryMs: Int64
    public var maxPendingResults: Int
    /// When false the first link drop (or failed connect) ends in `.stopped`.
    public var autoReconnect: Bool
    /// A write whose QueueStatus has not come back after this long is treated as
    /// never to be answered: it stops counting against the node's free slots and its
    /// reserved slot is given back.
    public var unansweredWriteExpiryMs: Int64
    /// The stale-zero probe: while senders wait for a slot, the node's last free count leaves none
    /// of them room and no write (nor probe) awaits its QueueStatus, a heartbeat is written after
    /// this long, which the firmware answers with a QueueStatus from its live queue (no airtime,
    /// no TX slot). nil: never probe.
    public var queueProbeAfterMs: Int64?
    /// The waits before each later probe while the queue stays stuck; the last one repeats.
    /// Empty: `queueProbeAfterMs` repeats.
    public var queueProbeBackoffMs: [Int64]

    public init(
        handshakeTimeoutMs: Int64 = SessionConfig.defaultHandshakeTimeoutMs,
        reconnectBaseDelayMs: Int64 = SessionConfig.defaultReconnectBaseDelayMs,
        reconnectFactor: Double = SessionConfig.defaultReconnectFactor,
        reconnectMaxDelayMs: Int64 = SessionConfig.defaultReconnectMaxDelayMs,
        reconnectJitterFraction: Double = SessionConfig.defaultReconnectJitterFraction,
        heartbeatIntervalMs: Int64 = SessionConfig.defaultHeartbeatIntervalMs,
        queueWaitTimeoutMs: Int64 = SessionConfig.defaultQueueWaitTimeoutMs,
        pendingResultExpiryMs: Int64 = SessionConfig.defaultPendingResultExpiryMs,
        maxPendingResults: Int = SessionConfig.defaultMaxPendingResults,
        autoReconnect: Bool = true,
        unansweredWriteExpiryMs: Int64 = SessionConfig.defaultUnansweredWriteExpiryMs,
        queueProbeAfterMs: Int64? = SessionConfig.defaultQueueProbeAfterMs,
        queueProbeBackoffMs: [Int64] = SessionConfig.defaultQueueProbeBackoffMs
    ) {
        self.handshakeTimeoutMs = handshakeTimeoutMs
        self.reconnectBaseDelayMs = reconnectBaseDelayMs
        self.reconnectFactor = reconnectFactor
        self.reconnectMaxDelayMs = reconnectMaxDelayMs
        self.reconnectJitterFraction = reconnectJitterFraction
        self.heartbeatIntervalMs = heartbeatIntervalMs
        self.queueWaitTimeoutMs = queueWaitTimeoutMs
        self.pendingResultExpiryMs = pendingResultExpiryMs
        self.maxPendingResults = maxPendingResults
        self.autoReconnect = autoReconnect
        self.unansweredWriteExpiryMs = unansweredWriteExpiryMs
        self.queueProbeAfterMs = queueProbeAfterMs
        self.queueProbeBackoffMs = queueProbeBackoffMs
    }

    /// The wait before probe number `step` (0 first) of one stuck spell.
    func queueProbeDelayMs(step: Int) -> Int64? {
        guard let first = queueProbeAfterMs else { return nil }
        guard step > 0, !queueProbeBackoffMs.isEmpty else { return max(0, first) }
        return max(0, queueProbeBackoffMs[min(step - 1, queueProbeBackoffMs.count - 1)])
    }

    /// `min(max, base * factor^(attempt-1)) * (1 + jitter * (2r - 1))` with `r` in [0, 1).
    /// The jitter is applied after the cap on purpose (spec): the result may exceed
    /// `reconnectMaxDelayMs` by the jitter fraction.
    public func reconnectDelayMs(attempt: Int, random r: Double) -> Int64 {
        let exponent = Double(max(0, attempt - 1))
        let raw = Double(reconnectBaseDelayMs) * pow(reconnectFactor, exponent)
        let capped = min(Double(reconnectMaxDelayMs), raw.isFinite ? raw : Double(reconnectMaxDelayMs))
        let jittered = capped * (1 + reconnectJitterFraction * (2 * r - 1))
        return Int64(max(0, jittered).rounded())
    }
}

public enum SessionState: Sendable, Equatable {
    case stopped
    case connecting
    /// Link up, waiting for the node's config dump.
    case handshaking
    case ready(myNodeNum: UInt32)
    /// `attempt` counts consecutive failures since the last good handshake (1-based).
    case waitingToReconnect(attempt: Int)
}

public struct MeshUser: Sendable, Equatable, Codable {
    /// The firmware's user id, e.g. `!1234abcd`.
    public var id: String
    public var longName: String
    public var shortName: String
    /// Enum case name (`TRACKER_T1000_E`) or `UNKNOWN(n)`.
    public var hwModel: String

    public init(id: String = "", longName: String = "", shortName: String = "", hwModel: String = "UNSET") {
        self.id = id
        self.longName = longName
        self.shortName = shortName
        self.hwModel = hwModel
    }
}

/// One NodeDB entry. Everything but `num` is optional: a node heard only through
/// a relayed packet has no `user` yet.
public struct MeshNode: Sendable, Equatable, Codable {
    public var num: UInt32
    public var user: MeshUser?
    public var position: NodePosition?
    /// ms since epoch: the node's `last_heard`, or the local receive time for live packets.
    public var lastHeardMs: Int64?
    public var snr: Float?
    public var hopsAway: Int?
    /// 0...100; 101 means externally powered (Meshtastic convention).
    public var batteryLevel: Int?
    public var voltage: Float?
    public var channelUtilization: Float?
    public var airUtilTx: Float?
    public var isMe: Bool

    public init(
        num: UInt32, user: MeshUser? = nil, position: NodePosition? = nil, lastHeardMs: Int64? = nil,
        snr: Float? = nil, hopsAway: Int? = nil, batteryLevel: Int? = nil, voltage: Float? = nil,
        channelUtilization: Float? = nil, airUtilTx: Float? = nil, isMe: Bool = false
    ) {
        self.num = num
        self.user = user
        self.position = position
        self.lastHeardMs = lastHeardMs
        self.snr = snr
        self.hopsAway = hopsAway
        self.batteryLevel = batteryLevel
        self.voltage = voltage
        self.channelUtilization = channelUtilization
        self.airUtilTx = airUtilTx
        self.isMe = isMe
    }
}

/// What the connected node told us about itself in the handshake.
public struct MyNodeSummary: Sendable, Equatable {
    public var nodeNum: UInt32
    public var rebootCount: UInt32
    public var firmwareVersion: String?
    /// Enum case name, from the node's metadata (or its own user entry).
    public var hwModel: String?

    public init(nodeNum: UInt32, rebootCount: UInt32 = 0, firmwareVersion: String? = nil, hwModel: String? = nil) {
        self.nodeNum = nodeNum
        self.rebootCount = rebootCount
        self.firmwareVersion = firmwareVersion
        self.hwModel = hwModel
    }
}

/// A channel slot on the node. The PSK itself is never kept, only whether one is set.
public struct ChannelSummary: Sendable, Equatable {
    public var index: Int
    /// `DISABLED`, `PRIMARY` or `SECONDARY`.
    public var role: String
    public var name: String
    public var hasPsk: Bool

    public init(index: Int, role: String = "DISABLED", name: String = "", hasPsk: Bool = false) {
        self.index = index
        self.role = role
        self.name = name
        self.hasPsk = hasPsk
    }
}

public enum SessionEvent: Sendable, Equatable {
    case state(SessionState)
    /// Every successful handshake, including after a restart or reconnect.
    case handshakeComplete(MyNodeSummary)
    /// A live NodeDB change. Not sent per staged node during a handshake: see `nodesReloaded`.
    case nodeUpdated(MeshNode)
    /// The whole NodeDB, replaced by a completed handshake.
    case nodesReloaded([MeshNode])
    /// Every decoded position we learn (own node and friends').
    case position(NodePosition)
    /// Every decoded data packet except `ROUTING_APP` (consumed internally).
    case packet(ReceivedPacket)
    case queueStatus(free: Int, maxlen: Int)
    case debugText(String)
    /// Diagnostics: ignored packets, parse failures, stale handshake completes ...
    case log(String)
    /// The typed twin of a `.log`: emitted next to every one, for the phone's diagnostic log.
    /// Carries no free text (see `SessionNote`).
    case note(SessionNote)
}

/// What a `.log` line said, as a code plus at most a node and an error code. The free text
/// of `.log` holds full node ids and, for firmware log records, the node's own log text, so
/// a note never carries it: a firmware log record is only `nodeLogRecord`.
public struct SessionNote: Sendable, Equatable {
    /// One case per log site in `Session`. Raw values are the codes shown in the log.
    public enum Code: String, Sendable, Equatable, Codable, CaseIterable {
        case linkDown = "link_down"
        case ignoredBeforeLink = "ignored_before_link"
        case connectFailed = "connect_failed"
        case wantConfigWriteFailed = "want_config_write_failed"
        case handshakeTimeout = "handshake_timeout"
        /// A `config_complete` while no handshake was running.
        case unexpectedConfigComplete = "unexpected_config_complete"
        /// A `config_complete` with another nonce than the handshake's.
        case staleConfigComplete = "stale_config_complete"
        case handshakeWithoutMyInfo = "handshake_without_my_info"
        case rebootedInPlace = "rebooted_in_place"
        case heartbeatFailed = "heartbeat_failed"
        case malformedFromRadio = "malformed_from_radio"
        case ignoredMyInfo = "ignored_my_info"
        /// A log record the node printed. Its level, source and message are never kept.
        case nodeLogRecord = "node_log_record"
        case emptyFromRadio = "empty_from_radio"
        case ignoredPacket = "ignored_packet"
        case positionWithoutFix = "position_without_fix"
        case undecodablePosition = "undecodable_position"
        case undecodableNodeInfo = "undecodable_node_info"
        case undecodableTelemetry = "undecodable_telemetry"
        case undecodableRouting = "undecodable_routing"
        case ignoredRouteDiscovery = "ignored_route_discovery"
        case unknownRoutingResult = "unknown_routing_result"
        /// A heartbeat written to learn the node's free TX slots while senders wait on a stale zero.
        case queueProbe = "queue_probe"
        /// A packet dropped by the binding rule (spec 16.3): valid under a held key, from a node
        /// not registered to that key's owner (or a decoded packet while the own-channel match fails).
        case unboundNode = "unbound_node"
        /// An `unboundNode` packet whose plaintext is a `PRIVATE_APP` envelope carrying the owner's
        /// key id (16.3: the only case the app may tell the user about).
        case unboundNodeWarnable = "unbound_node_warnable"
    }

    public var code: Code
    /// The node the note is about, when the log line named one (the diagnostic log keeps only its tag).
    public var node: UInt32?
    /// The failure behind it, as a code (never the error's message).
    public var error: DiagnosticCode?

    public init(code: Code, node: UInt32? = nil, error: DiagnosticCode? = nil) {
        self.code = code
        self.node = node
        self.error = error
    }
}

// MARK: Receive context (Draft 10, spec 15.4, 16.3)

/// What the session needs to attribute received packets. The client owns the `Keyring`; the
/// session only gets the keys derived for channel decryption, the node registry and the own uid.
public struct ReceiveContext: Sendable, Equatable {
    /// The personal keys held, the client's own included (at most one per person, spec 16.1).
    public var keys: [ChannelKey]
    public var registry: NodeRegistry
    /// The client's own person; nil when it has no personal key yet (then nothing is the own
    /// person's, and a decoded packet on channel 0 fails the binding rule).
    public var ownUid: String?

    public init(keys: [ChannelKey] = [], registry: NodeRegistry = NodeRegistry(), ownUid: String? = nil) {
        self.keys = keys
        self.registry = registry
        self.ownUid = ownUid
    }
}

/// How many packets the receive path dropped, for tests and diagnostics (never any content).
public struct ReceiveCounters: Sendable, Equatable {
    /// Dropped by the binding rule (spec 16.3).
    public var unboundNode = 0
    /// A hash that matched no held key, or only junk: a stranger's packet (spec 15.4).
    public var noKey = 0
    /// A decrypted native packet whose `(from, id)` was seen recently (spec 12, Draft 10).
    public var repeated = 0
    /// A native position older than the node's stored one (spec 12, Draft 10).
    public var stalePosition = 0

    public init() {}
}

/// A small `(from, id)` memory for decrypted native packets (spec 12, Draft 10 SHOULD; not the
/// window of spec 9). Bounded in ids per node, in age and in nodes, so a flood cannot grow it.
struct RecentPacketCache: Sendable {
    /// 64 ids per node: more than a node sends in the 15 minutes at any rate the firmware allows
    /// for native packets (positions every 30 s at most), and about 1 KB per node.
    static let idsPerNode = 64
    /// 15 minutes: longer than the nodes' own duplicate history, which is what lets a replay through.
    static let maxAgeMs: Int64 = 15 * 60_000
    /// Nodes remembered; the least recently touched is forgotten beyond it.
    static let maxNodes = 256

    private struct Entry: Sendable { var ids: [(id: UInt32, atMs: Int64)]; var touchedMs: Int64 }
    private var nodes: [UInt32: Entry] = [:]

    /// True when `(from, id)` was seen within the age bound (and does not remember it again);
    /// otherwise remembers it and returns false.
    mutating func isRepeat(from: UInt32, id: UInt32, nowMs: Int64) -> Bool {
        var entry = nodes[from] ?? Entry(ids: [], touchedMs: nowMs)
        entry.ids.removeAll { nowMs - $0.atMs >= Self.maxAgeMs }
        if entry.ids.contains(where: { $0.id == id }) { return true }
        entry.ids.append((id, nowMs))
        if entry.ids.count > Self.idsPerNode { entry.ids.removeFirst(entry.ids.count - Self.idsPerNode) }
        entry.touchedMs = nowMs
        nodes[from] = entry
        if nodes.count > Self.maxNodes, let oldest = nodes.filter({ $0.key != from }).min(by: { $0.value.touchedMs < $1.value.touchedMs })?.key {
            nodes[oldest] = nil
        }
        return false
    }

    var nodeCount: Int { nodes.count }
}
