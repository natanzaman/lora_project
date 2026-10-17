import Foundation

/// The status screen as text, made from what the session knows. Pure: the view only lays it out.
public struct StatusSummary: Sendable, Equatable {
    public var link: String
    /// "node", "phone" or "none".
    public var locationSource: String
    public var nodeName: String?
    public var firmwareVersion: String?
    /// "73%", "powered" (the firmware reports 101), or nil when unknown.
    public var battery: String?
    /// "fix 2 min ago, 7 satellites" or "no fix", from the node's own position.
    public var gpsFix: String
    /// Percent with one decimal, nil when the node has not reported it.
    public var channelUtilization: String?
    public var airUtilTx: String?
    public var hopsAway: Int?
    /// "12 s ago" or "never".
    public var lastHeard: String
    /// Whether the node's channel 0 is this crew's, when known.
    public var crewMatch: Bool?
    public var crewText: String?

    public init(
        link: String, locationSource: String, nodeName: String? = nil, firmwareVersion: String? = nil,
        battery: String? = nil, gpsFix: String = "no fix", channelUtilization: String? = nil,
        airUtilTx: String? = nil, hopsAway: Int? = nil, lastHeard: String = "never",
        crewMatch: Bool? = nil, crewText: String? = nil
    ) {
        self.link = link
        self.locationSource = locationSource
        self.nodeName = nodeName
        self.firmwareVersion = firmwareVersion
        self.battery = battery
        self.gpsFix = gpsFix
        self.channelUtilization = channelUtilization
        self.airUtilTx = airUtilTx
        self.hopsAway = hopsAway
        self.lastHeard = lastHeard
        self.crewMatch = crewMatch
        self.crewText = crewText
    }

    public static func make(
        session: SessionState, me: MeshNode?, myNode: MyNodeSummary?,
        active: LocationSourceSelector.Active, crewMatch: Bool?, nowMs: Int64
    ) -> StatusSummary {
        let link: String
        switch session {
        case .stopped: link = "Not connected"
        case .connecting: link = "Connecting"
        case .handshaking: link = "Connecting: reading the node"
        case .ready: link = "Connected"
        case .waitingToReconnect: link = "Reconnecting..."
        }
        let source: String
        switch active {
        case .none: source = "none"
        case .node: source = "node"
        case .phone: source = "phone"
        }
        let name = me?.user.flatMap { $0.longName.isEmpty ? nil : $0.longName }
            ?? me.map { PresentationFormat.nodeId($0.num) }
        return StatusSummary(
            link: link, locationSource: source, nodeName: name, firmwareVersion: myNode?.firmwareVersion,
            battery: batteryText(me?.batteryLevel), gpsFix: fixText(me?.position, nowMs: nowMs),
            channelUtilization: me?.channelUtilization.flatMap(percentText),
            airUtilTx: me?.airUtilTx.flatMap(percentText), hopsAway: me?.hopsAway,
            lastHeard: me?.lastHeardMs.map { PresentationFormat.ago(ms: nowMs - $0) } ?? "never",
            crewMatch: crewMatch,
            crewText: crewMatch.map { $0 ? "Set up for your crew" : "Not set up for your crew" })
    }

    private static func batteryText(_ level: Int?) -> String? {
        guard let level else { return nil }
        if level == 101 { return "powered" }
        return (0...100).contains(level) ? "\(level)%" : nil
    }

    private static func percentText(_ value: Float) -> String? {
        value.isFinite && value >= 0 ? PresentationFormat.percent(value) : nil
    }

    private static func fixText(_ position: NodePosition?, nowMs: Int64) -> String {
        guard let position else { return "no fix" }
        var parts: [String] = []
        // No age for a NodeDB copy without a node time: the handshake restamps its receive time.
        if let time = position.trustedFixTimeMs, time > 0 {
            parts.append("fix \(PresentationFormat.ago(ms: nowMs - time))")
        } else {
            parts.append("fix")
        }
        if let sats = position.satsInView { parts.append("\(sats) satellite\(sats == 1 ? "" : "s")") }
        return parts.joined(separator: ", ")
    }
}

/// One crew member on the map or in the list: only nodes with a decoded position.
public struct CrewMemberRow: Sendable, Equatable {
    public var nodeNum: UInt32
    public var name: String
    public var shortName: String?
    public var lat: Double
    public var lng: Double
    /// Age of the position from `NodePosition.trustedFixTimeMs`. Without a trusted time it is
    /// `nowMs` itself (age since the epoch), `ageText` is "unknown" and the row is stale: a NodeDB
    /// copy's receive time is the handshake, and when the node was last heard says nothing about
    /// when its fix was taken.
    public var ageMs: Int64
    public var ageText: String
    public var isStale: Bool
    public var hopsAway: Int?

    public init(
        nodeNum: UInt32, name: String, shortName: String?, lat: Double, lng: Double, ageMs: Int64,
        ageText: String, isStale: Bool, hopsAway: Int?
    ) {
        self.nodeNum = nodeNum
        self.name = name
        self.shortName = shortName
        self.lat = lat
        self.lng = lng
        self.ageMs = ageMs
        self.ageText = ageText
        self.isStale = isStale
        self.hopsAway = hopsAway
    }

    /// Newest position first (ties by node number); rows without a trusted fix time come last. A
    /// position is stale when its age is at least `staleAfterMs`, or when it has no trusted fix
    /// time. My own node is left out, whether `isMe` says so or its number matches.
    /// `nameFor` (the app's roster) wins over the node's own long name, then its short name.
    public static func rows(
        nodes: [MeshNode], myNodeNum: UInt32?, nowMs: Int64, staleAfterMs: Int64 = 3_600_000,
        nameFor: (UInt32) -> String?
    ) -> [CrewMemberRow] {
        nodes.compactMap { node -> (CrewMemberRow, Int64)? in
            guard !node.isMe, node.num != myNodeNum, let position = node.position else { return nil }
            let stamp = position.trustedFixTimeMs.flatMap { $0 > 0 ? $0 : nil } ?? 0
            let age = max(0, nowMs - stamp)
            let long = node.user.flatMap { $0.longName.isEmpty ? nil : $0.longName }
            let short = node.user.flatMap { $0.shortName.isEmpty ? nil : $0.shortName }
            let row = CrewMemberRow(
                nodeNum: node.num, name: nameFor(node.num) ?? long ?? short ?? PresentationFormat.nodeId(node.num),
                shortName: short, lat: position.lat, lng: position.lng, ageMs: age,
                ageText: stamp > 0 ? PresentationFormat.ago(ms: age) : "unknown",
                isStale: stamp <= 0 || age >= staleAfterMs, hopsAway: node.hopsAway)
            return (row, stamp)
        }
        .sorted { a, b in a.1 != b.1 ? a.1 > b.1 : a.0.nodeNum < b.0.nodeNum }
        .map(\.0)
    }
}
