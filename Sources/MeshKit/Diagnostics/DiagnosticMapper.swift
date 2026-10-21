import Foundation

/// Pure functions from MeshKit's events to diagnostic kinds. This is where free text, full node
/// numbers, coordinates and message text are dropped: a mapper reads a field only to count it,
/// measure it or turn it into a tag or a code, and never copies one into a kind.
///
/// Stateless on purpose. `DeliveryRecord.outbound` repeats a record on every change (a receipt
/// from one more member changes it too), so the caller passes the previous record and gets
/// `nil` back when state, attempt and failure are the same; `DiagnosticOutboundTracker` is the
/// ready-made caller.
public enum DiagnosticMapper {
    // MARK: Session

    /// Kinds for a session event. Dropped: `.log` (free text), `.debugText`, `.packet`,
    /// `.queueStatus` and per-node NodeDB updates; a reloaded NodeDB is only its size.
    /// `DiagnosticFieldTracker` reads the dropped packet, queue and node events for its own lines.
    ///
    /// `expectedRestart` is the stage of an open `ExpectedRestartWindow`: a `.linkDown` note then
    /// becomes `.expectedNodeRestart`, which is not an error, and the connect and handshake failures
    /// (failed reconnects while the node reboots) become the warning `.sessionNoteDuringRestart`.
    /// Every other note is unchanged.
    public static func kinds(for event: SessionEvent, expectedRestart: DiagnosticSetupStage? = nil) -> [DiagnosticKind] {
        switch event {
        case .state(let state):
            return [.sessionState(state: linkState(state), attempt: attempt(of: state))]
        case .handshakeComplete(let me):
            return [.handshakeComplete(node: NodeTag(me.nodeNum))]
        case .nodesReloaded(let nodes):
            return [.nodesReloaded(count: nodes.count)]
        case .position(let position):
            // The GPS timestamp when the node sent one: `fixTimeMs` may be only the send time.
            var age: Int?
            let taken = position.gpsTimestampMs ?? position.fixTimeMs
            if taken > 0, position.receivedAtMs > 0 {
                age = Int(max(0, (position.receivedAtMs - taken) / 1000))
            }
            return [.positionReceived(node: NodeTag(position.nodeNum), present: true, ageSec: age)]
        case .note(let note):
            if note.code == .linkDown, let stage = expectedRestart {
                return [.expectedNodeRestart(stage: stage)]
            }
            if let stage = expectedRestart,
                DiagnosticKind.sessionNote(code: note.code, node: nil, error: nil).level == .error {
                return [.sessionNoteDuringRestart(
                    stage: stage, code: note.code, node: note.node.map(NodeTag.init), error: note.error)]
            }
            if note.code == .positionWithoutFix, let node = note.node {
                return [.positionReceived(node: NodeTag(node), present: false, ageSec: nil)]
            }
            return [.sessionNote(code: note.code, node: note.node.map(NodeTag.init), error: note.error)]
        case .nodeUpdated, .packet, .queueStatus, .debugText, .log:
            return []
        }
    }

    public static func linkState(_ state: SessionState) -> DiagnosticLinkState {
        switch state {
        case .stopped: return .stopped
        case .connecting: return .connecting
        case .handshaking: return .handshaking
        case .ready: return .ready
        case .waitingToReconnect: return .waitingToReconnect
        }
    }

    private static func attempt(of state: SessionState) -> Int? {
        if case .waitingToReconnect(let attempt) = state { return attempt }
        return nil
    }

    // MARK: Delivery

    /// Kinds for a delivery update. `previous` is the last record seen for the same `msgId`
    /// (nil if none): an outbound record whose state, attempt and failure equal it gives nothing.
    /// `memberCount` is the roster size the caller holds, for `.roster`.
    public static func kinds(
        for update: DeliveryUpdate, previous: OutboundMessage? = nil, memberCount: Int? = nil
    ) -> [DiagnosticKind] {
        switch update {
        case .record(let record):
            return kinds(for: record, previous: previous)
        case .roster(let fromNode, _):
            return [.rosterAnnounce(from: NodeTag(fromNode), memberCount: memberCount)]
        case .dropped(let fromNode, let reason):
            return [.droppedEnvelope(from: NodeTag(fromNode), reason: dropCode(reason))]
        case .memberHeard(let node, _):
            return [.memberHeard(node: NodeTag(node))]
        case .receiptsSent(let node, let packetId, let receipts, let reads, let isRepeat):
            return [.receiptsEnvelope(
                direction: .sent, node: NodeTag(node), receipts: receipts.count, reads: reads.count,
                packetId: packetId, receiptIds: msgIds(receipts), readIds: msgIds(reads), isRepeat: isRepeat)]
        case .receiptsReceived(let node, let packetId, let receipts, let reads):
            return [.receiptsEnvelope(
                direction: .received, node: NodeTag(node), receipts: receipts.count, reads: reads.count,
                packetId: packetId, receiptIds: msgIds(receipts), readIds: msgIds(reads), isRepeat: nil)]
        case .receiptsRequeued(let packetId, let receipts, let reads):
            return [.receiptsRequeued(packetId: packetId, receipts: receipts, reads: reads)]
        case .friendProfile(_, _, let nodeNum, _):
            // A roster announce from a friend (no new kind): counts and tags only, never the uid or name.
            return [.rosterAnnounce(from: NodeTag(nodeNum), memberCount: memberCount)]
        }
    }

    /// Kinds for a message record: `.outbound` for our text, `.outboundEvent` for our event (by its
    /// payload), `.incomingText` / `.incomingEvent` for a member's. `previous` as for `kinds(for:)`.
    public static func kinds(for record: DeliveryRecord, previous: OutboundMessage? = nil) -> [DiagnosticKind] {
        switch record {
        case .outbound(let message):
            switch message.payload {
            case .text:
                return outboundKind(message, previous: previous).map { [$0] } ?? []
            case .event:
                return outboundEventKind(message, previous: previous).map { [$0] } ?? []
            }
        case .incomingText(let text):
            return [.incomingText(
                from: NodeTag(text.fromNode), msgId: DiagnosticMsgId(text.msgId), bytes: text.text.utf8.count,
                isReply: text.replyTo != nil, hops: text.hopsAway)]
        case .incomingEvent(let event):
            return [.incomingEvent(
                from: NodeTag(event.fromNode), msgId: DiagnosticMsgId(event.msgId),
                kind: Int(event.event.kind.rawValue), hops: event.hopsAway)]
        }
    }

    /// The msg ids of receipt entries; their node numbers are dropped (P4-14).
    private static func msgIds(_ entries: [Receipt]) -> [DiagnosticMsgId] {
        entries.map { DiagnosticMsgId($0.msgId) }
    }

    /// The kind for an outbound record, or nil when state, attempt and failure are unchanged.
    public static func outboundKind(_ message: OutboundMessage, previous: OutboundMessage?) -> DiagnosticKind? {
        if let previous, previous.state == message.state, previous.attempts == message.attempts,
            previous.failure == message.failure {
            return nil
        }
        return .outbound(
            msgId: DiagnosticMsgId(message.msgId), bytes: message.text.utf8.count, state: message.state,
            attempt: message.attempts, failure: message.failure.map(code(for:)))
    }

    /// The kind for an outbound event record, or nil when state, attempt and failure are unchanged.
    /// Carries the `EventKind` number only; the `ref`, code and ETA are the app's text and stay out.
    public static func outboundEventKind(_ message: OutboundMessage, previous: OutboundMessage?) -> DiagnosticKind? {
        guard let event = message.event else { return nil }
        if let previous, previous.state == message.state, previous.attempts == message.attempts,
            previous.failure == message.failure {
            return nil
        }
        return .outboundEvent(
            msgId: DiagnosticMsgId(message.msgId), kind: Int(event.kind.rawValue), state: message.state,
            attempt: message.attempts, failure: message.failure.map(code(for:)))
    }

    public static func code(for failure: DeliveryFailure) -> DiagnosticCode {
        DiagnosticCode(sanitising: "delivery." + DiagnosticCode.snake(failure.rawValue))
    }

    /// `DeliveryUpdate.dropped` carries a free `String` that is in fact an `EnvelopeError` or
    /// `ReplayVerdict` raw value or `storageFailed`. Only those are passed on, as codes; any other
    /// text becomes `other.unknown_reason`.
    public static func dropCode(_ reason: String) -> DiagnosticCode {
        if let error = EnvelopeError(rawValue: reason) { return DiagnosticCode(describing: error) }
        if let verdict = ReplayVerdict(rawValue: reason) {
            return DiagnosticCode(sanitising: "replay." + DiagnosticCode.snake(verdict.rawValue))
        }
        if reason == "storageFailed" { return DiagnosticCode("delivery.storage_failed") }
        return DiagnosticCode("other.unknown_reason")
    }

    // MARK: Packet sender

    public static func kinds(for event: PacketSenderEvent) -> [DiagnosticKind] {
        switch event {
        case .state(let state):
            if case .ready = state { return [.senderAvailability(ready: true)] }
            return [.senderAvailability(ready: false)]
        case .result(let packetId, let outcome):
            return [.packetResult(packetId: packetId, outcome: code(for: outcome))]
        }
    }

    /// `rejectedByNode` and `failed` keep their numeric code (`packet.rejected.5`), not the name.
    public static func code(for outcome: PacketOutcome) -> DiagnosticCode {
        switch outcome {
        case .handedToNode: return DiagnosticCode("packet.handed_to_node")
        case .heardOnMesh: return DiagnosticCode("packet.heard_on_mesh")
        case .rejectedByNode(let code): return DiagnosticCode(sanitising: "packet.rejected.\(code)")
        case .tooLarge: return DiagnosticCode("packet.too_large")
        case .failed(let code, _): return DiagnosticCode(sanitising: "packet.failed.\(code)")
        case .linkLost: return DiagnosticCode("packet.link_lost")
        }
    }

    // MARK: Node configuration

    public static func kinds(for event: NodeConfigGuardEvent) -> [DiagnosticKind] {
        switch event {
        case .removed(let report):
            return [.guardRemoved(written: report.written.count)]
        case .notConfiguredForCrew:
            return [.guardNotConfiguredForCrew]
        case .failed(let error):
            return [.guardFailed(code: DiagnosticCode(describing: error))]
        }
    }

    public static func kind(for status: NodeConfigStatus) -> DiagnosticKind {
        .executorStatus(
            busy: status.busy, transactionOpen: status.transactionOpen, nodeRestarting: status.nodeRestarting,
            markedNodes: status.markedNodes.count)
    }
}

/// Remembers the last record per message id, so `DeliveryUpdate`s can go through
/// `DiagnosticMapper` without repeating an unchanged outbound state. Holds no text: it keeps
/// only (state, attempt, failure) per id, and at most `capacity` ids.
public struct DiagnosticOutboundTracker: Sendable {
    private struct Seen: Equatable {
        var state: DeliveryState
        var attempts: Int
        var failure: DeliveryFailure?
    }

    private var seen: [UInt64: Seen] = [:]
    private var order: [UInt64] = []
    public let capacity: Int

    public init(capacity: Int = 500) {
        self.capacity = max(1, capacity)
    }

    public mutating func kinds(for update: DeliveryUpdate, memberCount: Int? = nil) -> [DiagnosticKind] {
        // Every other update has no record to compare (no `default:`, so a new case is decided here).
        let message: OutboundMessage
        switch update {
        case .record(.outbound(let m)): message = m
        case .record(.incomingText), .record(.incomingEvent), .roster, .dropped, .memberHeard, .receiptsSent,
             .receiptsReceived, .receiptsRequeued, .friendProfile:
            return DiagnosticMapper.kinds(for: update, memberCount: memberCount)
        }
        let now = Seen(state: message.state, attempts: message.attempts, failure: message.failure)
        if seen[message.msgId] == now { return [] }
        if seen[message.msgId] == nil {
            order.append(message.msgId)
            if order.count > capacity { seen[order.removeFirst()] = nil }
        }
        seen[message.msgId] = now
        return DiagnosticMapper.kinds(for: DeliveryRecord.outbound(message))
    }
}
