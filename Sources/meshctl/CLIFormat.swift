import Foundation
import MeshKit
import MeshProto
import SwiftProtobuf

/// Proto enum case names. SwiftProtobuf keeps its name table internal, so the
/// name is read back through the public text format (value 0 is never printed
/// there, hence the explicit zero names).
enum CLIProtoNames {
    static func portNum(_ raw: Int) -> String {
        if raw == 0 { return "UNKNOWN_APP" }
        guard let port = PortNum(rawValue: raw) else { return "PORT_\(raw)" }
        var data = DataMessage()
        data.portnum = port
        return name(of: "portnum", in: data.textFormatString(), fallback: "PORT_\(raw)")
    }

    static func routingError(_ error: Routing.Error) -> String {
        if error.rawValue == 0 { return "NONE" }
        var routing = Routing()
        routing.errorReason = error
        return name(of: "error_reason", in: routing.textFormatString(), fallback: "ERROR_\(error.rawValue)")
    }

    private static func name(of field: String, in text: String, fallback: String) -> String {
        let prefix = "\(field): "
        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix(prefix) else { continue }
            let value = String(trimmed.dropFirst(prefix.count))
            return Int(value) != nil ? fallback : value
        }
        return fallback
    }
}

/// Pure formatting: everything here maps values to strings (or JSON-ready
/// dictionaries) and never touches the clock, the disk or a transport.
enum CLIFormat {
    // MARK: Small pieces

    static func nodeId(_ num: UInt32) -> String { String(format: "!%08x", num) }
    static func numHex(_ num: UInt32) -> String { String(format: "0x%08x", num) }
    static func packetId(_ id: UInt32) -> String { String(format: "0x%08x", id) }
    static func msgId(_ id: UInt64) -> String { String(format: "0x%016llx", id) }
    /// The phone log's form (16 hex digits, no prefix), so `--json` output joins with `incoming_text`/`outbound` lines.
    static func jsonMsgId(_ id: UInt64) -> String { DiagnosticMsgId(id).description }

    static func destination(_ num: UInt32) -> String {
        num == MeshKit.broadcastNode ? "broadcast" : nodeId(num)
    }

    /// Local wall-clock time of day with milliseconds.
    static func timestamp(_ ms: Int64) -> String {
        let date = Date(timeIntervalSince1970: Double(ms) / 1000)
        let c = Calendar.current.dateComponents([.hour, .minute, .second], from: date)
        let milli = Int(((ms % 1000) + 1000) % 1000)
        return String(format: "%02d:%02d:%02d.%03d", c.hour ?? 0, c.minute ?? 0, c.second ?? 0, milli)
    }

    static func relativeTime(_ ms: Int64?, nowMs: Int64) -> String {
        guard let ms else { return "-" }
        let seconds = max(0, (nowMs - ms) / 1000)
        switch seconds {
        case 0..<5: return "just now"
        case 5..<60: return "\(seconds)s ago"
        case 60..<3600: return "\(seconds / 60)m ago"
        case 3600..<86_400: return "\(seconds / 3600)h ago"
        default: return "\(seconds / 86_400)d ago"
        }
    }

    static func battery(_ level: Int?) -> String {
        guard let level else { return "-" }
        return level > 100 ? "pwr" : "\(level)%"
    }

    static func percent(_ value: Float?) -> String {
        guard let value else { return "-" }
        return String(format: "%.1f", value)
    }

    static func coordinate(_ value: Double?) -> String {
        guard let value else { return "-" }
        return String(format: "%.5f", value)
    }

    static func snr(_ value: Float?) -> String {
        guard let value else { return "-" }
        return String(format: "%.1f", value)
    }

    /// One printable line: control characters (names come from strangers) become spaces.
    static func clean(_ text: String) -> String {
        String(text.unicodeScalars.map { (0x20..<0x7F).contains($0.value) || $0.value > 0x9F ? Character($0) : " " })
    }

    static func quoted(_ text: String) -> String {
        "\"" + clean(text).replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    static func hexString(_ data: Data, limit: Int = 24) -> String {
        let head = data.prefix(limit).map { String(format: "%02x", $0) }.joined()
        return data.count > limit ? head + "..." : head
    }

    // MARK: Node table

    static let tableHeader = ["", "NUM", "ID", "LONG", "SHORT", "HW", "BATT", "LAT", "LNG", "HOPS", "SNR", "HEARD", "CHUTIL", "AIRTX"]

    static func nodeRow(_ node: MeshNode, nowMs: Int64) -> [String] {
        [
            node.isMe ? "*" : "",
            numHex(node.num),
            clean(node.user?.id ?? "-"),
            clean(node.user?.longName ?? "-"),
            clean(node.user?.shortName ?? "-"),
            clean(node.user?.hwModel ?? "-"),
            battery(node.batteryLevel),
            coordinate(node.position?.lat),
            coordinate(node.position?.lng),
            node.hopsAway.map(String.init) ?? "-",
            snr(node.snr),
            relativeTime(node.lastHeardMs, nowMs: nowMs),
            percent(node.channelUtilization),
            percent(node.airUtilTx),
        ]
    }

    /// Header plus one row per node, columns padded to the widest cell.
    static func nodeTable(_ nodes: [MeshNode], nowMs: Int64) -> [String] {
        let rows = [tableHeader] + nodes.map { nodeRow($0, nowMs: nowMs) }
        var widths = [Int](repeating: 0, count: tableHeader.count)
        for row in rows {
            for (i, cell) in row.enumerated() { widths[i] = max(widths[i], cell.count) }
        }
        return rows.map { row in
            let padded = row.enumerated().map { i, cell in
                cell + String(repeating: " ", count: widths[i] - cell.count)
            }
            return padded.joined(separator: "  ").trimmingCharacters(in: .whitespaces)
        }
    }

    static func myNodeLine(_ me: MyNodeSummary?) -> String {
        guard let me else { return "my node: unknown" }
        var parts = ["my node: \(nodeId(me.nodeNum)) (\(numHex(me.nodeNum)))"]
        if let hw = me.hwModel { parts.append("hw \(hw)") }
        if let fw = me.firmwareVersion { parts.append("firmware \(fw)") }
        parts.append("reboots \(me.rebootCount)")
        return parts.joined(separator: ", ")
    }

    /// The write limits a Bluetooth link negotiated (what a live session must record).
    static func bluetoothLine(_ link: BLELinkInfo) -> String {
        "bluetooth: max write with response \(link.maxWriteWithResponse) bytes, "
            + "without response \(link.maxWriteWithoutResponse) bytes (ATT MTU \(link.attMTU))"
    }

    // MARK: JSON

    static func bluetoothJSON(_ link: BLELinkInfo) -> [String: Any] {
        [
            "maxWriteWithResponse": link.maxWriteWithResponse,
            "maxWriteWithoutResponse": link.maxWriteWithoutResponse,
            "attMTU": link.attMTU,
        ]
    }

    /// Rounded so a Float does not print as 6.300000190734863.
    static func round2(_ value: Float) -> Double {
        (Double(value) * 100).rounded() / 100
    }

    /// Altitude as whole metres, as before `NodePosition.altitudeM` became a Double (the node sends
    /// an integer); clamped so a value no node sends cannot trap.
    static func wholeMetres(_ value: Double) -> Int {
        guard value.isFinite else { return 0 }
        return Int(min(max(value, -1e9), 1e9).rounded())
    }

    static func nodeJSON(_ node: MeshNode) -> [String: Any] {
        var d: [String: Any] = [
            "num": Int(node.num), "numHex": numHex(node.num), "isMe": node.isMe,
        ]
        if let user = node.user {
            d["id"] = user.id
            d["longName"] = user.longName
            d["shortName"] = user.shortName
            d["hwModel"] = user.hwModel
        }
        if let v = node.batteryLevel { d["batteryLevel"] = v }
        if let v = node.voltage { d["voltage"] = round2(v) }
        if let p = node.position {
            d["lat"] = p.lat
            d["lng"] = p.lng
            if let alt = p.altitudeM { d["altitudeM"] = wholeMetres(alt) }
        }
        if let v = node.hopsAway { d["hopsAway"] = v }
        if let v = node.snr { d["snr"] = round2(v) }
        if let v = node.lastHeardMs { d["lastHeardMs"] = v }
        if let v = node.channelUtilization { d["channelUtilization"] = round2(v) }
        if let v = node.airUtilTx { d["airUtilTx"] = round2(v) }
        return d
    }

    static func channelJSON(_ channel: ChannelSummary) -> [String: Any] {
        ["index": channel.index, "role": channel.role, "name": channel.name, "hasPsk": channel.hasPsk]
    }

    static func myNodeJSON(_ me: MyNodeSummary?) -> [String: Any] {
        guard let me else { return [:] }
        var d: [String: Any] = [
            "num": Int(me.nodeNum), "id": nodeId(me.nodeNum), "rebootCount": Int(me.rebootCount),
        ]
        if let v = me.firmwareVersion { d["firmwareVersion"] = v }
        if let v = me.hwModel { d["hwModel"] = v }
        return d
    }

    /// One compact line with stable key order.
    static func jsonLine(_ object: [String: Any]) -> String {
        guard JSONSerialization.isValidJSONObject(object),
            let data = try? JSONSerialization.data(
                withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: Crew text bursts (send-text --count --json)

    /// One text of a burst. Never carries the text body.
    static func sendBurstLine(
        i: Int, n: Int, msgId: UInt64, bytes: Int, sentMs: Int64, heardMs: Int64?, deliveredMs: Int64?,
        state: DeliveryState, attempts: Int, failure: DeliveryFailure?
    ) -> String {
        jsonLine([
            "i": i, "n": n, "msgId": jsonMsgId(msgId), "bytes": bytes, "sentMs": sentMs,
            "heardMs": heardMs.map { $0 as Any } ?? NSNull(),
            "deliveredMs": deliveredMs.map { $0 as Any } ?? NSNull(),
            "state": state.rawValue, "attempts": attempts,
            "failure": failure.map { $0.rawValue as Any } ?? NSNull(),
        ])
    }

    static func sendBurstSummary(n: Int, delivered: Int, failed: Int, pending: Int, skippedEarlier: Int? = nil) -> String {
        var summary: [String: Int] = ["n": n, "delivered": delivered, "failed": failed, "pending": pending]
        if let skippedEarlier { summary["skippedEarlier"] = skippedEarlier }
        return jsonLine(["summary": summary])
    }

    // MARK: Packets

    /// What a packet carries, in one phrase. Never throws: bad payloads say so.
    ///
    /// With `from` and `cipher` (the crew key), a crew envelope is opened and summarised instead of
    /// shown as bytes: never its text, only who, which message and what it refers to.
    static func packetSummary(portNum: Int, payload: Data, from: UInt32? = nil, cipher: CrewCipher? = nil) -> String {
        switch portNum {
        case PortNum.textMessageApp.rawValue:
            return "text " + quoted(String(decoding: payload, as: UTF8.self))
        case PortNum.positionApp.rawValue:
            guard let p = try? Position(serializedBytes: payload) else { return "undecodable position" }
            guard p.latitudeI != 0 || p.longitudeI != 0 else { return "position without a fix" }
            var s = "position " + String(format: "%.5f, %.5f", Double(p.latitudeI) * 1e-7, Double(p.longitudeI) * 1e-7)
            if p.hasAltitude { s += " alt \(p.altitude)m" }
            return s
        case PortNum.nodeinfoApp.rawValue:
            guard let u = try? User(serializedBytes: payload) else { return "undecodable nodeinfo" }
            return "nodeinfo long \(quoted(u.longName)) short \(quoted(u.shortName))"
        case PortNum.telemetryApp.rawValue:
            guard let t = try? Telemetry(serializedBytes: payload) else { return "undecodable telemetry" }
            if case .deviceMetrics(let m)? = t.variant {
                var parts: [String] = []
                if m.hasBatteryLevel { parts.append("battery \(battery(Int(m.batteryLevel)))") }
                if m.hasVoltage { parts.append(String(format: "%.2fV", m.voltage)) }
                return "telemetry " + (parts.isEmpty ? "device metrics" : parts.joined(separator: " "))
            }
            return "telemetry (other metrics)"
        case PortNum.routingApp.rawValue:
            guard let r = try? Routing(serializedBytes: payload) else { return "undecodable routing" }
            switch r.variant {
            case .errorReason(let e)?: return "routing " + CLIProtoNames.routingError(e)
            case .routeRequest?: return "routing route request"
            case .routeReply?: return "routing route reply"
            case nil: return "routing"
            }
        case MeshKit.privateAppPort:
            if let cipher, let from, let summary = envelopeSummary(payload, from: from, cipher: cipher) { return summary }
            return "\(payload.count) bytes \(hexString(payload))"
        default:
            return "\(payload.count) bytes"
        }
    }

    /// `!1234abcd:0011223344556677`: the form `send-text --reply-to` takes.
    static func messageRef(_ r: Receipt) -> String {
        nodeId(r.fromNode) + ":" + String(format: "%016llx", r.msgId)
    }

    /// One phrase for a crew envelope that opens under `cipher`; nil when it does not (another crew,
    /// a corrupt one). The text of a crew text is not part of it.
    static func envelopeSummary(_ payload: Data, from: UInt32, cipher: CrewCipher) -> String? {
        guard let opened = try? cipher.open(payload, fromNode: from) else { return nil }
        switch opened.body {
        case .text(let t):
            var s = "crew text from \(nodeId(from)) msg \(msgId(opened.msgId))"
            if let reply = t.replyTo { s += " reply_to " + messageRef(reply) }
            return s
        case .receipts(let b):
            let entries = b.receipts.map { "receipt " + messageRef($0) } + b.reads.map { "read " + messageRef($0) }
            return "crew receipts from \(nodeId(from)) " + entries.joined(separator: ", ")
        case .rosterAnnounce:
            return "crew roster announce from \(nodeId(from))"
        case .event(let e):
            return "crew event from \(nodeId(from)) msg \(msgId(opened.msgId)) " + eventFields(e)
        }
    }

    /// Spec 5 name of an event kind (without the `EVENT_KIND_` prefix).
    static func eventKindName(_ kind: EventKind) -> String {
        switch kind {
        case .going: return "GOING"
        case .maybe: return "MAYBE"
        case .here: return "HERE"
        case .checkedIn: return "CHECKED_IN"
        case .cleared: return "CLEARED"
        case .message: return "MESSAGE"
        case .sharingPaused: return "SHARING_PAUSED"
        case .sharingResumed: return "SHARING_RESUMED"
        }
    }

    /// `kind NAME` and whichever of ref, code and eta_min the event carries.
    static func eventFields(_ e: EventMessage) -> String {
        var s = "kind \(eventKindName(e.kind))"
        if let ref = e.ref, !ref.isEmpty { s += " ref \(quoted(ref))" }
        if let code = e.code, code != 0 { s += " code \(code)" }
        if let eta = e.etaMin, eta != 0 { s += " eta_min \(eta)" }
        return s
    }

    /// The JSON fields of an event, by their spec 5 names.
    static func eventJSON(_ e: EventMessage, into d: inout [String: Any]) {
        d["kind"] = eventKindName(e.kind)
        if let ref = e.ref, !ref.isEmpty { d["ref"] = ref }
        if let code = e.code, code != 0 { d["code"] = Int(code) }
        if let eta = e.etaMin, eta != 0 { d["eta_min"] = Int(eta) }
    }

    static func packetLine(_ p: ReceivedPacket, cipher: CrewCipher? = nil) -> String {
        var parts = [
            "packet", CLIProtoNames.portNum(p.portNum), "from \(nodeId(p.from))", "to \(destination(p.to))",
            "id=\(packetId(p.id))", "ch=\(p.channel)", "hops=\(p.hopsAway.map(String.init) ?? "?")",
            "snr=\(String(format: "%.1f", p.rxSnr))",
        ]
        if let attribution = p.attribution { parts.insert(attributionText(attribution), at: 3) }
        if p.isFromMe { parts.append("(echo)") }
        parts.append(packetSummary(portNum: p.portNum, payload: p.payload, from: p.from, cipher: cipher))
        return parts.joined(separator: " ")
    }

    /// Right after `from <node>`: `[person <uid> via channel]` (opened with the owner's key), `[person <uid> via node]` (the
    /// node decoded it on the client's own channel) or `[not attributed]` (spec 15.4, 16.3).
    static func attributionText(_ attribution: PacketAttribution) -> String {
        switch attribution {
        case .person(let uid, let viaChannelKey):
            return "[person \(clean(uid)) via \(viaChannelKey ? "channel" : "node")]"
        case .notAttributed:
            return "[not attributed]"
        }
    }

    /// The `"attribution"` field of a packet line.
    static func attributionJSON(_ attribution: PacketAttribution) -> [String: Any] {
        switch attribution {
        case .person(let uid, let viaChannelKey):
            return ["kind": "person", "uid": uid, "via": viaChannelKey ? "channel" : "node"]
        case .notAttributed:
            return ["kind": "notAttributed"]
        }
    }

    /// What the receive path dropped (counts only), printed once at exit.
    static func receiveCountersLine(_ c: ReceiveCounters) -> String {
        "receive counters: unboundNode \(c.unboundNode), noKey \(c.noKey), repeated \(c.repeated), "
            + "stalePosition \(c.stalePosition)"
    }

    static func receiveCountersJSON(_ c: ReceiveCounters, nowMs: Int64) -> [String: Any] {
        [
            "t": nowMs, "event": "receiveCounters", "unboundNode": c.unboundNode, "noKey": c.noKey,
            "repeated": c.repeated, "stalePosition": c.stalePosition,
        ]
    }

    // MARK: Session events

    static func stateText(_ state: SessionState) -> String {
        switch state {
        case .stopped: return "stopped"
        case .connecting: return "connecting"
        case .handshaking: return "handshaking"
        case .ready(let num): return "ready (\(nodeId(num)))"
        case .waitingToReconnect(let attempt): return "waiting to reconnect (attempt \(attempt))"
        }
    }

    /// The text for one event, without a timestamp. Nil for events not shown.
    static func eventLine(_ event: SessionEvent, debug: Bool, cipher: CrewCipher? = nil) -> String? {
        switch event {
        case .state(let s):
            return "state \(stateText(s))"
        case .handshakeComplete(let me):
            return "handshake complete: " + myNodeLine(me)
        case .nodeUpdated(let node):
            var s = "node updated \(nodeId(node.num))"
            if let name = node.user?.longName, !name.isEmpty { s += " \(quoted(name))" }
            if let b = node.batteryLevel { s += " battery \(battery(b))" }
            if let h = node.hopsAway { s += " hops=\(h)" }
            return s
        case .nodesReloaded(let nodes):
            return "nodes reloaded: \(nodes.count) nodes"
        case .position(let p):
            var s = "position \(nodeId(p.nodeNum)) " + String(format: "%.5f, %.5f", p.lat, p.lng)
            if let alt = p.altitudeM { s += " alt \(wholeMetres(alt))m" }
            return s
        case .packet(let p):
            return packetLine(p, cipher: cipher)
        case .queueStatus(let free, let maxlen):
            return "queue free \(free)/\(maxlen)"
        case .debugText(let text):
            return debug ? "node: " + clean(text) : nil
        case .log(let message):
            return "log: " + clean(message)
        case .note:
            return nil  // the typed twin of a .log, for the phone's diagnostic log only
        }
    }

    static func eventJSON(_ event: SessionEvent, nowMs: Int64, debug: Bool, cipher: CrewCipher? = nil) -> [String: Any]? {
        var d: [String: Any] = ["t": nowMs]
        switch event {
        case .state(let s):
            d["event"] = "state"
            d["state"] = stateText(s)
            if case .ready(let num) = s { d["node"] = nodeId(num) }
        case .handshakeComplete(let me):
            d["event"] = "handshakeComplete"
            d["myNode"] = myNodeJSON(me)
        case .nodeUpdated(let node):
            d["event"] = "nodeUpdated"
            d["node"] = nodeJSON(node)
        case .nodesReloaded(let nodes):
            d["event"] = "nodesReloaded"
            d["count"] = nodes.count
        case .position(let p):
            d["event"] = "position"
            d["node"] = nodeId(p.nodeNum)
            d["lat"] = p.lat
            d["lng"] = p.lng
            if let alt = p.altitudeM { d["altitudeM"] = wholeMetres(alt) }
        case .packet(let p):
            d = packetJSON(p, nowMs: nowMs, cipher: cipher, includeSummary: true)
        case .queueStatus(let free, let maxlen):
            d["event"] = "queueStatus"
            d["free"] = free
            d["maxlen"] = maxlen
        case .debugText(let text):
            guard debug else { return nil }
            d["event"] = "debugText"
            d["text"] = text
        case .log(let message):
            d["event"] = "log"
            d["message"] = message
        case .note:
            return nil  // the typed twin of a .log, for the phone's diagnostic log only
        }
        return d
    }

    /// The `watch --json` form of a packet. `includeSummary: false` (the `--log-packets` file) leaves
    /// out the summary, which can hold a text body.
    static func packetJSON(_ p: ReceivedPacket, nowMs: Int64, cipher: CrewCipher? = nil, includeSummary: Bool) -> [String: Any] {
        var d: [String: Any] = ["t": nowMs, "event": "packet"]
        d["port"] = CLIProtoNames.portNum(p.portNum)
        d["portNum"] = p.portNum
        d["from"] = nodeId(p.from)
        d["to"] = destination(p.to)
        d["id"] = Int(p.id)
        d["channel"] = Int(p.channel)
        d["hopLimit"] = Int(p.hopLimit)
        d["hopStart"] = Int(p.hopStart)
        if let h = p.hopsAway { d["hops"] = h }
        d["snr"] = round2(p.rxSnr)
        d["rssi"] = Int(p.rxRssi)
        d["payloadBytes"] = p.payload.count
        if p.isFromMe { d["fromMe"] = true }
        if let attribution = p.attribution { d["attribution"] = attributionJSON(attribution) }
        if includeSummary {
            d["summary"] = packetSummary(portNum: p.portNum, payload: p.payload, from: p.from, cipher: cipher)
        }
        return d
    }

    /// The ids a receipts envelope carries, for the bench logs: the envelope's mesh packet id and
    /// the msg ids of its `receipts` and `reads` entries (16 hex digits, the phone log's form).
    /// `direction` is "received" or "sent".
    static func receiptEnvelopeJSON(
        direction: String, from: UInt32, packetId: UInt32, receipts: [Receipt], reads: [Receipt], isRepeat: Bool = false,
        nowMs: Int64
    ) -> [String: Any] {
        var d: [String: Any] = [
            "t": nowMs, "event": "receiptEnvelope", "direction": direction, "from": nodeId(from),
            "packetId": Int(packetId),
            "receipts": receipts.map { jsonMsgId($0.msgId) },
            "reads": reads.map { jsonMsgId($0.msgId) },
        ]
        if isRepeat { d["repeat"] = true }
        return d
    }

    /// One state change of a burst text, for `send-text --json` (before the final per-text lines).
    static func sendStateLine(
        i: Int, n: Int, msgId: UInt64, atMs: Int64, state: DeliveryState, attempts: Int, failure: DeliveryFailure?
    ) -> String {
        var d: [String: Any] = [
            "t": atMs, "event": "state", "i": i, "n": n, "msgId": jsonMsgId(msgId), "state": state.rawValue,
            "attempts": attempts,
        ]
        if let failure { d["failure"] = failure.rawValue }
        return jsonLine(d)
    }

    // MARK: Delivery

    static func deliveryStateText(_ record: OutboundMessage) -> String {
        var s = record.state.rawValue
        if record.attempts > 0 { s += " (attempt \(record.attempts))" }
        if !record.deliveredTo.isEmpty { s += " to " + record.deliveredTo.map(nodeId).joined(separator: ", ") }
        if let f = record.failure { s += " [\(f.rawValue)]" }
        return s
    }

    static func deliveryLine(_ update: DeliveryUpdate) -> String {
        switch update {
        case .record(.outbound(let r)) where !r.isEvent:
            return "outbound \(msgId(r.msgId)) \(deliveryStateText(r))"
        case .record(.outbound(let r)):
            let fields = r.event.map(eventFields) ?? ""
            return "outbound event \(msgId(r.msgId)) \(fields) \(deliveryStateText(r))"
        case .record(.incomingEvent(let e)):
            var s = "event from \(nodeId(e.fromNode)) (msg \(msgId(e.msgId))) \(eventFields(e.event))"
            if let h = e.hopsAway { s += " hops=\(h)" }
            return s
        case .record(.incomingText(let t)):
            var s = "text from \(nodeId(t.fromNode)) (msg \(msgId(t.msgId))) \(quoted(t.text))"
            if let reply = t.replyTo { s += " reply_to \(messageRef(reply))" }
            if let h = t.hopsAway { s += " hops=\(h)" }
            return s
        case .roster(let node, let announce):
            return "roster announce from \(nodeId(node)): \(quoted(announce.displayName)) uid \(quoted(announce.uid)) node \(nodeId(announce.nodeNum))"
        case .dropped(let node, let reason):
            return "dropped envelope from \(nodeId(node)): \(reason)"
        case .memberHeard(let node, _):
            return "crew member heard: \(nodeId(node))"
        case .receiptsSent(let node, _, let receipts, let reads, _):
            return "receipts sent by \(nodeId(node)): \(receipts.count) receipts, \(reads.count) reads"
        case .receiptsReceived(let node, _, let receipts, let reads):
            return "receipts received from \(nodeId(node)): \(receipts.count) receipts, \(reads.count) reads"
        case .receiptsRequeued(let packetId, let receipts, let reads):
            return "receipts requeued from refused packet \(packetId): \(receipts) receipts, \(reads) reads"
        case .friendProfile(let owner, let displayName, let nodeNum, _):
            return "friend profile from node \(nodeId(nodeNum)): \(quoted(displayName)) uid \(quoted(owner))"
        }
    }

    static func deliveryJSON(_ update: DeliveryUpdate, nowMs: Int64) -> [String: Any] {
        var d: [String: Any] = ["t": nowMs]
        switch update {
        case .record(.outbound(let r)) where !r.isEvent:
            d["event"] = "outbound"
            d["msgId"] = msgId(r.msgId)
            d["state"] = r.state.rawValue
            d["attempts"] = r.attempts
            d["deliveredTo"] = r.deliveredTo.map(nodeId)
            if let f = r.failure { d["failure"] = f.rawValue }
        case .record(.outbound(let r)):
            d["event"] = "outboundEvent"
            d["msgId"] = msgId(r.msgId)
            if let e = r.event { eventJSON(e, into: &d) }
            d["state"] = r.state.rawValue
            d["attempts"] = r.attempts
            d["deliveredTo"] = r.deliveredTo.map(nodeId)
            if let f = r.failure { d["failure"] = f.rawValue }
        case .record(.incomingEvent(let e)):
            d["event"] = "incomingEvent"
            d["from"] = nodeId(e.fromNode)
            d["msgId"] = msgId(e.msgId)
            eventJSON(e.event, into: &d)
            d["sentAtMs"] = e.sentAtMs
            if let h = e.hopsAway { d["hops"] = h }
        case .record(.incomingText(let t)):
            d["event"] = "incomingText"
            d["from"] = nodeId(t.fromNode)
            d["msgId"] = msgId(t.msgId)
            d["text"] = t.text
            d["sentAtMs"] = t.sentAtMs
            if let reply = t.replyTo { d["replyTo"] = messageRef(reply) }
            if let h = t.hopsAway { d["hops"] = h }
        case .roster(let node, let announce):
            d["event"] = "roster"
            d["from"] = nodeId(node)
            d["uid"] = announce.uid
            d["displayName"] = announce.displayName
            d["node"] = nodeId(announce.nodeNum)
        case .dropped(let node, let reason):
            d["event"] = "dropped"
            d["from"] = nodeId(node)
            d["reason"] = reason
        case .memberHeard(let node, let atMs):
            d["event"] = "memberHeard"
            d["from"] = nodeId(node)
            d["atMs"] = atMs
        case .receiptsSent(let node, _, let receipts, let reads, _):
            d["event"] = "receiptsSent"
            d["from"] = nodeId(node)
            d["receipts"] = receipts.count
            d["reads"] = reads.count
        case .receiptsReceived(let node, let packetId, let receipts, let reads):
            d["event"] = "receiptsReceived"
            d["from"] = nodeId(node)
            // Emitted after Open and the replay window: the envelope was applied.
            d["packetId"] = Int(packetId)
            d["receipts"] = receipts.count
            d["reads"] = reads.count
        case .receiptsRequeued(let packetId, let receipts, let reads):
            d["event"] = "receiptsRequeued"
            d["packetId"] = Int(packetId)
            d["receipts"] = receipts
            d["reads"] = reads
        case .friendProfile(let owner, let displayName, let nodeNum, let sentAtMs):
            d["event"] = "friendProfile"
            d["uid"] = owner
            d["displayName"] = displayName
            d["node"] = nodeId(nodeNum)
            d["sentAtMs"] = sentAtMs
        }
        return d
    }

    // MARK: Capture entries

    static func fromRadioSummary(_ m: FromRadio, cipher: CrewCipher? = nil) -> String {
        switch m.payloadVariant {
        case .packet(let p)?:
            guard case .decoded(let data)? = p.payloadVariant else {
                return "packet from \(nodeId(p.from)) (encrypted, \(p.encrypted.count) bytes)"
            }
            let port = data.portnum.rawValue
            return "packet \(CLIProtoNames.portNum(port)) from \(nodeId(p.from)) to \(destination(p.to)) id=\(packetId(p.id)) "
                + packetSummary(portNum: port, payload: data.payload, from: p.from, cipher: cipher)
        case .myInfo(let i)?:
            return "my_info node \(nodeId(i.myNodeNum)) reboots \(i.rebootCount)"
        case .nodeInfo(let n)?:
            return "node_info \(nodeId(n.num))" + (n.hasUser ? " \(quoted(n.user.longName))" : "")
        case .channel(let c)?:
            return "channel \(c.index) \(CLIRoleName.of(c.role))" + (c.hasSettings ? " \(quoted(c.settings.name))" : "")
        case .config?: return "config"
        case .moduleConfig?: return "module_config"
        case .metadata(let md)?: return "metadata firmware \(md.firmwareVersion)"
        case .configCompleteID(let nonce)?: return "config_complete_id \(nonce)"
        case .rebooted(let flag)?: return "rebooted \(flag)"
        case .queueStatus(let q)?:
            return "queue_status res \(q.res) free \(q.free)/\(q.maxlen) packet \(packetId(q.meshPacketID))"
        case .logRecord(let r)?: return "log_record \(quoted(r.message))"
        case .fileInfo(let f)?: return "file_info \(f.fileName)"
        default: return "other"
        }
    }

    static func toRadioSummary(_ m: ToRadio) -> String {
        switch m.payloadVariant {
        case .wantConfigID(let nonce)?: return "want_config_id \(nonce)"
        case .packet(let p)?:
            guard case .decoded(let data)? = p.payloadVariant else { return "packet to \(destination(p.to)) (encrypted)" }
            let port = data.portnum.rawValue
            return "packet \(CLIProtoNames.portNum(port)) to \(destination(p.to)) id=\(packetId(p.id)) ch=\(p.channel) "
                + packetSummary(portNum: port, payload: data.payload)
        case .heartbeat?: return "heartbeat"
        case .disconnect?: return "disconnect"
        default: return "other"
        }
    }

    static func captureLine(_ entry: CaptureEntry, cipher: CrewCipher? = nil) -> String {
        var prefix = String(format: "#%06d ", entry.seq) + timestamp(entry.tMs) + " " + entry.dir.rawValue.padding(toLength: 5, withPad: " ", startingAt: 0)
        switch entry.dir {
        case .from:
            prefix += " \(entry.bytes)B "
            if let data = entry.data, let m = try? FromRadio(serializedBytes: data) {
                return prefix + fromRadioSummary(m, cipher: cipher)
            }
            return prefix + "undecodable"
        case .to:
            prefix += " \(entry.bytes)B "
            if let data = entry.data, let m = try? ToRadio(serializedBytes: data) { return prefix + toRadioSummary(m) }
            return prefix + "undecodable"
        case .state, .debug:
            return prefix + " " + clean(entry.note ?? "")
        }
    }
}

/// Channel role names for capture lines.
enum CLIRoleName {
    static func of(_ role: Channel.Role) -> String {
        switch role {
        case .disabled: return "DISABLED"
        case .primary: return "PRIMARY"
        case .secondary: return "SECONDARY"
        case .UNRECOGNIZED(let n): return "UNKNOWN(\(n))"
        }
    }
}
