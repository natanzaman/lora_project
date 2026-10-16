import Foundation

extension DiagnosticKind {
    /// The snake_case name shown in the log line. A session note shows its own code instead.
    public var name: String {
        switch self {
        case .appLaunch: return "app_launch"
        case .scenePhase: return "scene_phase"
        case .bluetoothState: return "bluetooth_state"
        case .locationPermission: return "location_permission"
        case .logsShared: return "logs_shared"
        case .logsDeleted: return "logs_deleted"
        case .manualSnapshot: return "manual_snapshot"
        case .rollingLogPaused: return "rolling_log_paused"
        case .leftCrew: return "left_crew"
        case .phoneBattery: return "phone_battery"
        case .sessionState: return "session_state"
        case .handshakeComplete: return "handshake_complete"
        case .nodesReloaded: return "nodes_reloaded"
        case .sessionNote(let code, _, _): return code.rawValue
        case .sessionNoteDuringRestart(_, let code, _, _): return code.rawValue
        case .senderAvailability: return "sender_availability"
        case .nodeStats: return "node_stats"
        case .packetHeard: return "packet_heard"
        case .pairingStarted: return "pairing_started"
        case .pairingFailed: return "pairing_failed"
        case .outbound: return "outbound"
        case .incomingText: return "incoming_text"
        case .outboundEvent: return "outbound_event"
        case .incomingEvent: return "incoming_event"
        case .txQueue: return "tx_queue"
        case .receiptsEnvelope: return "receipts_envelope"
        case .receiptsRequeued: return "receipts_requeued"
        case .rosterAnnounce: return "roster_announce"
        case .droppedEnvelope: return "dropped_envelope"
        case .memberHeard: return "member_heard"
        case .packetResult: return "packet_result"
        case .positionReceived: return "position_received"
        case .positionAccuracy: return "position_accuracy"
        case .setupStarted: return "setup_started"
        case .setupResult: return "setup_result"
        case .guardRemoved: return "guard_removed"
        case .guardNotConfiguredForCrew: return "guard_not_configured_for_crew"
        case .guardFailed: return "guard_failed"
        case .executorStatus: return "executor_status"
        case .setupSkipped: return "setup_skipped"
        case .expectedNodeRestart: return "expected_node_restart"
        case .sosStarted: return "sos_started"
        case .sosSent: return "sos_sent"
        case .sosCancelled: return "sos_cancelled"
        case .storageFailure: return "storage_failure"
        case .error: return "error"
        }
    }

    /// The code that names a snapshot opened by this event (file name and list).
    public var triggerCode: DiagnosticCode {
        switch self {
        case .error(_, let code): return code
        default: return DiagnosticCode(sanitising: name)
        }
    }

    /// `key=value` pairs for the line, in a fixed order. Only allowed field types reach here.
    public var fields: [(key: String, value: String)] {
        func tag(_ node: NodeTag?) -> (String, String)? { node.map { ("node", $0.value) } }
        func decimal(_ value: Float) -> String { String(format: "%.1f", Double(value)) }
        var out: [(String, String)?] = []
        switch self {
        case .appLaunch(let version, let build, let os):
            out = [("version", version.value), ("build", build.value), ("os", os.value)]
        case .scenePhase(let phase): out = [("phase", phase.rawValue)]
        case .bluetoothState(let state): out = [("state", state.rawValue)]
        case .locationPermission(let permission): out = [("permission", permission.rawValue)]
        case .logsShared, .logsDeleted, .manualSnapshot, .pairingStarted, .guardNotConfiguredForCrew,
            .rollingLogPaused, .leftCrew, .sosStarted, .sosCancelled:
            break
        case .sessionState(let state, let attempt):
            out = [("state", state.rawValue), attempt.map { ("attempt", String($0)) }]
        case .handshakeComplete(let node): out = [tag(node)]
        case .nodesReloaded(let count): out = [("count", String(count))]
        case .sessionNote(_, let node, let error):
            // `reason=` first, as in the example line: the failure behind the note.
            out = [error.map { ("reason", $0.rawValue) }, tag(node)]
        case .sessionNoteDuringRestart(let stage, _, let node, let error):
            out = [("stage", stage.rawValue), error.map { ("reason", $0.rawValue) }, tag(node)]
        case .senderAvailability(let ready): out = [("ready", String(ready))]
        case .phoneBattery(let level, let charging): out = [("level", String(level)), ("charging", String(charging))]
        case .nodeStats(let node, let battery, let voltage, let channelUtil, let airUtilTx):
            out = [
                tag(node), battery.map { ("battery", String($0)) }, voltage.map { ("voltage", decimal($0)) },
                channelUtil.map { ("ch_util", decimal($0)) }, airUtilTx.map { ("air_tx", decimal($0)) },
            ]
        case .packetHeard(let from, let port, let hops, let snr, let rssi):
            out = [
                ("from", from.value), ("port", port.rawValue), hops.map { ("hops", String($0)) },
                snr.map { ("snr", decimal($0)) }, rssi.map { ("rssi", String($0)) },
            ]
        case .txQueue(let free, let maxLen, let lowest):
            out = [("free", String(free)), ("max", String(maxLen)), lowest.map { ("low", String($0)) }]
        case .positionAccuracy(let node, let distance, let accuracy, let age):
            out = [tag(node), ("dist_m", String(distance)), ("phone_acc_m", String(accuracy)), ("node_age_s", String(age))]
        case .pairingFailed(let code): out = [("code", code.rawValue)]
        case .outbound(let id, let bytes, let state, let attempt, let failure):
            out = [
                ("id", id.description), ("bytes", String(bytes)), ("state", state.rawValue),
                ("attempt", String(attempt)), failure.map { ("failure", $0.rawValue) },
            ]
        case .incomingText(let from, let id, let bytes, let isReply, let hops):
            out = [
                ("from", from.value), ("id", id.description), ("bytes", String(bytes)), ("reply", String(isReply)),
                hops.map { ("hops", String($0)) },
            ]
        case .outboundEvent(let id, let kind, let state, let attempt, let failure):
            out = [
                ("id", id.description), ("kind", String(kind)), ("state", state.rawValue),
                ("attempt", String(attempt)), failure.map { ("failure", $0.rawValue) },
            ]
        case .incomingEvent(let from, let id, let kind, let hops):
            out = [("from", from.value), ("id", id.description), ("kind", String(kind)), hops.map { ("hops", String($0)) }]
        case .receiptsEnvelope(let direction, let node, let receipts, let reads, let packet, let ids, let readIds, let isRepeat):
            // An empty or absent list is left out: the counts already say so.
            func list(_ ids: [DiagnosticMsgId]?) -> String? {
                guard let ids, !ids.isEmpty else { return nil }
                return ids.map(\.description).joined(separator: ",")
            }
            out = [
                ("dir", direction.rawValue), ("node", node.value), ("receipts", String(receipts)),
                ("reads", String(reads)), packet.map { ("packet", String($0)) }, list(ids).map { ("ids", $0) },
                list(readIds).map { ("read_ids", $0) }, isRepeat.map { ("repeat", String($0)) },
            ]
        case .receiptsRequeued(let packet, let receipts, let reads):
            out = [("packet", String(packet)), ("receipts", String(receipts)), ("reads", String(reads))]
        case .rosterAnnounce(let from, let members):
            out = [("from", from.value), members.map { ("members", String($0)) }]
        case .droppedEnvelope(let from, let reason): out = [("from", from.value), ("reason", reason.rawValue)]
        case .memberHeard(let node): out = [tag(node)]
        case .packetResult(let packetId, let outcome): out = [("packet", String(packetId)), ("outcome", outcome.rawValue)]
        case .positionReceived(let node, let present, let age):
            out = [tag(node), ("present", String(present)), age.map { ("age_s", String($0)) }]
        case .setupStarted(let stage): out = [("stage", stage.rawValue)]
        case .setupResult(let stage, let ok, let code, let differing):
            out = [
                ("stage", stage.rawValue), ("ok", String(ok)), ("code", code.rawValue),
                differing.map { ("differing", String($0)) },
            ]
        case .guardRemoved(let written): out = [("written", String(written))]
        case .guardFailed(let code): out = [("code", code.rawValue)]
        case .executorStatus(let busy, let open, let restarting, let marked):
            out = [
                ("busy", String(busy)), ("transaction_open", String(open)), ("restarting", String(restarting)),
                ("marked", String(marked)),
            ]
        case .setupSkipped(let stage, let reason): out = [("stage", stage.rawValue), ("reason", reason.rawValue)]
        case .expectedNodeRestart(let stage): out = [("stage", stage.rawValue)]
        case .sosSent(let removed): out = [("channel_removed", String(removed))]
        case .storageFailure(let file, let operation, let code):
            out = [("file", file.rawValue), ("op", operation.rawValue), ("code", code.rawValue)]
        case .error(_, let code): out = [("code", code.rawValue)]
        }
        return out.compactMap { $0 }.map { (key: $0.0, value: $0.1) }
    }
}

/// The text form of an event, for the Logs viewer.
public enum DiagnosticFormat {
    /// `14:02:11.204 +812.3 E link link_down reason=transport.connect_failed node=cefe`:
    /// local time of day, seconds since launch, level letter, area, kind and fields.
    public static func line(_ event: DiagnosticEvent, timeZone: TimeZone = .current) -> String {
        var text = clock(wallMs: event.wallMs, timeZone: timeZone)
        text += " +" + seconds(event.monoMs)
        text += " " + letter(event.level)
        text += " " + event.area.rawValue
        text += " " + event.kind.name
        for field in event.kind.fields { text += " \(field.key)=\(field.value)" }
        return text
    }

    public static func letter(_ level: DiagnosticLevel) -> String {
        switch level {
        case .info: return "I"
        case .warning: return "W"
        case .error: return "E"
        }
    }

    /// `HH:mm:ss.SSS` in `timeZone`, from plain arithmetic (no formatter per line).
    static func clock(wallMs: Int64, timeZone: TimeZone) -> String {
        let offsetMs = Int64(timeZone.secondsFromGMT(for: Date(timeIntervalSince1970: Double(wallMs) / 1000))) * 1000
        let local = wallMs + offsetMs
        let msOfDay = ((local % 86_400_000) + 86_400_000) % 86_400_000
        let h = msOfDay / 3_600_000
        let m = msOfDay / 60_000 % 60
        let s = msOfDay / 1000 % 60
        let ms = msOfDay % 1000
        return pad(h, 2) + ":" + pad(m, 2) + ":" + pad(s, 2) + "." + pad(ms, 3)
    }

    /// Seconds with one decimal: `812.3`.
    static func seconds(_ ms: Int64) -> String {
        let clamped = max(0, ms)
        return "\(clamped / 1000).\(clamped % 1000 / 100)"
    }

    private static func pad(_ value: Int64, _ width: Int) -> String {
        let digits = String(value)
        return String(repeating: "0", count: max(0, width - digits.count)) + digits
    }
}
