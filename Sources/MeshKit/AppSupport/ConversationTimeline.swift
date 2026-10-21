import Foundation

/// How an outbound text reads in the conversation: a short label, optional detail and retry line.
public struct DeliveryPresentation: Sendable, Equatable {
    public var label: String
    public var detail: String?
    /// No more retries are coming (delivered or failed). A failed text can still turn delivered.
    public var isFinal: Bool
    /// "attempt 2 of 5, next in 40 s" while the text is unfinished and has been tried.
    public var retry: String?

    public init(label: String, detail: String? = nil, isFinal: Bool, retry: String? = nil) {
        self.label = label
        self.detail = detail
        self.isFinal = isFinal
        self.retry = retry
    }

    /// `retryLimits` are the engine's runtime limits, so the attempt count matches what it does.
    public init(
        _ message: OutboundMessage, nowMs: Int64, config: DeliveryConfig = DeliveryConfig(),
        retryLimits: DeliveryRetryLimits = DeliveryRetryLimits()
    ) {
        let maxAttempts = retryLimits.maxAttempts.map { max(1, $0) } ?? config.maxAttempts
        switch message.state {
        case .delivered:
            let count = message.deliveredTo.count
            self.init(label: count > 0 ? "Delivered to \(count)" : "Delivered", isFinal: true)
        case .sent:
            // An event to all friends (Draft 10): on air twice, never confirmed by anyone.
            self.init(label: "Sent", isFinal: true)
        case .failed:
            self = Self.failure(message.failure, attempts: message.attempts)
        case .queued, .handedToNode, .heardOnMesh:
            // The engine fails these at the next housekeeping; the view must not wait for that.
            if nowMs - message.sentAtMs >= config.maxOutboundAgeMs {
                self = Self.failure(.expired, attempts: message.attempts)
                return
            }
            let label: String
            switch message.state {
            case .handedToNode: label = "Handed to node"
            case .heardOnMesh: label = "Heard on mesh"
            default: label = "Queued"
            }
            var retry: String?
            if message.attempts > 0 {
                let head = "attempt \(min(message.attempts, maxAttempts)) of \(maxAttempts)"
                let final = message.attempts >= maxAttempts
                if let due = message.nextAttemptAtMs {
                    let left = due - nowMs
                    let wait = left > 0 ? "in \(PresentationFormat.duration(ms: left))" : "now"
                    retry = final ? "\(head), waiting for a receipt, verdict \(wait)" : "\(head), next \(wait)"
                } else {
                    retry = head
                }
            }
            self.init(label: label, isFinal: false, retry: retry)
        }
    }

    private static func failure(_ reason: DeliveryFailure?, attempts: Int) -> DeliveryPresentation {
        let (label, detail): (String, String?)
        switch reason {
        case .noReceipt?:
            (label, detail) = ("Failed: no receipt", "No crew member confirmed it after \(attempts) attempts. It may still have arrived.")
        case .expired?:
            (label, detail) = ("Failed: expired", "It was not confirmed within 12 hours. A late confirmation will still mark it delivered.")
        case .rejectedByNode?:
            (label, detail) = ("Failed: node refused it", "Your node would not take the message. Check the node and try again.")
        case .tooLarge?:
            (label, detail) = ("Failed: too long", "The message does not fit in one radio packet. Shorten it and send again.")
        case .nodeChanged?:
            (label, detail) = ("Failed: node changed", "You are connected to a different node than the one this was queued on. Send it again.")
        case .storageFailed?:
            (label, detail) = ("Failed: not saved", "The phone could not save the message, so it was not sent. Send it again.")
        case .notCrewChannel?:
            (label, detail) = ("Failed: wrong channel", "The message was refused because it was not for the crew channel.")
        case .superseded?:
            // Events only; texts are never superseded.
            (label, detail) = ("Replaced", "A newer update on the same thing was sent instead.")
        case nil:
            (label, detail) = ("Failed", nil)
        }
        return DeliveryPresentation(label: label, detail: detail, isFinal: true)
    }
}

public enum ConversationDirection: String, Sendable, Equatable {
    case outbound, inbound
}

/// The text a reply answers, as the bubble shows it. Never carries the quoted text's own quote.
public struct Quote: Sendable, Equatable {
    /// The quoted sender; nil for my own text (the view says "You") and for a missing original.
    public var senderName: String?
    public var text: String
    /// The `ConversationItem.id` to scroll to; nil when the original is not here.
    public var targetId: String?
    public var isMine: Bool

    public init(senderName: String?, text: String, targetId: String?, isMine: Bool) {
        self.senderName = senderName
        self.text = text
        self.targetId = targetId
        self.isMine = isMine
    }

    /// What a reply shows when the original was never received, or is no longer kept.
    public static let missing = Quote(
        senderName: nil, text: "Original message not available", targetId: nil, isMine: false)
}

/// The delivery tick of an outbound bubble.
public enum Tick: Sendable, Equatable {
    /// Queued or handed to the node: a clock.
    case pending
    /// Heard on the mesh: one check.
    case sent
    /// Delivered to at least one member, not yet read by everyone: two grey checks.
    case delivered
    /// Delivered and read by every known crew member: two checks in the accent colour.
    case read
    case failed
}

/// One row of the conversation.
public struct ConversationItem: Sendable, Equatable, Identifiable {
    /// Stable across refreshes: `o-<msgId>` for mine, `i-<node>-<msgId>` for received. The view
    /// uses it instead of array offsets (scrolling to a quote, flashing a bubble).
    public var id: String
    public var direction: ConversationDirection
    /// The sender: my node for an outbound text (nil while unknown).
    public var node: UInt32?
    public var senderName: String?
    public var msgId: UInt64
    public var text: String
    public var sentAtMs: Int64
    public var hopsAway: Int?
    /// Outbound rows only.
    public var delivery: DeliveryPresentation?
    /// Inbound rows only: when this phone got it (`sentAtMs` is the sender's clock).
    public var receivedAtMs: Int64?
    /// The text this one answers, as sent.
    public var replyTo: Receipt?
    /// The answered text resolved for display; nil when this row is not a reply.
    public var quote: Quote?
    /// Outbound rows only.
    public var tick: Tick?
    /// What a reply to THIS row carries as `reply_to`. Inbound: its sender and msgId. Outbound: the
    /// node it was sealed under (else my node) and its msgId. Nil when no node is known, which
    /// disables replying to the row.
    public var replyRef: Receipt?
    /// Inbound rows only: the user has seen it.
    public var isRead: Bool
    /// The time shown in the bubble: the sender's own time (when I queued mine, when they sent
    /// theirs), the same one the rows are ordered by.
    public var bubbleTimeMs: Int64
    /// Inbound rows only: when this phone got the text, set only when that was more than
    /// `lateArrivalMs` after the sender sent it (the bubble then adds "arrived HH:MM"). Never set when
    /// this phone's clock reads earlier than the sender's.
    public var arrivedLabelMs: Int64?

    /// A text counts as late to this phone when it arrived more than this after it was sent.
    public static let lateArrivalMs: Int64 = 60_000

    public init(
        direction: ConversationDirection, node: UInt32?, senderName: String?, msgId: UInt64, text: String,
        sentAtMs: Int64, hopsAway: Int? = nil, delivery: DeliveryPresentation? = nil,
        receivedAtMs: Int64? = nil, replyTo: Receipt? = nil, quote: Quote? = nil, tick: Tick? = nil,
        replyRef: Receipt? = nil, isRead: Bool = false
    ) {
        self.id = Self.makeId(direction: direction, node: node, msgId: msgId)
        self.direction = direction
        self.node = node
        self.senderName = senderName
        self.msgId = msgId
        self.text = text
        self.sentAtMs = sentAtMs
        self.hopsAway = hopsAway
        self.delivery = delivery
        self.receivedAtMs = receivedAtMs
        self.replyTo = replyTo
        self.quote = quote
        self.tick = tick
        self.replyRef = replyRef ?? (direction == .inbound ? node.map { Receipt(fromNode: $0, msgId: msgId) } : nil)
        self.isRead = isRead
        self.bubbleTimeMs = sentAtMs
        if direction == .inbound, let receivedAtMs, receivedAtMs - sentAtMs > Self.lateArrivalMs {
            self.arrivedLabelMs = receivedAtMs
        }
    }

    static func makeId(direction: ConversationDirection, node: UInt32?, msgId: UInt64) -> String {
        direction == .outbound ? "o-\(msgId)" : "i-\(node ?? 0)-\(msgId)"
    }
}

/// What the Message info page shows for one row (spec 11 "Sender side": per member times are in
/// my clock, from when each entry arrived).
public struct MessageInfo: Sendable, Equatable {
    /// One crew member's standing on one of my texts. Times are nil for a member recorded before
    /// per member times existed, and for one still waited for.
    public struct Row: Sendable, Equatable {
        public var node: UInt32
        public var name: String
        public var deliveredAtMs: Int64?
        public var readAtMs: Int64?

        public init(node: UInt32, name: String, deliveredAtMs: Int64? = nil, readAtMs: Int64? = nil) {
            self.node = node
            self.name = name
            self.deliveredAtMs = deliveredAtMs
            self.readAtMs = readAtMs
        }
    }

    public var direction: ConversationDirection
    /// Inbound: who sent it.
    public var senderName: String?
    /// Outbound: when I queued it.
    public var queuedAtMs: Int64?
    /// Outbound: when my node first accepted it (the "Sent" stage); nil while it has not.
    /// Inbound: when the sender sent it, on the SENDER's clock.
    public var sentAtMs: Int64?
    /// Outbound: when it was first heard on the mesh.
    public var heardAtMs: Int64?
    /// Inbound: when this phone received it.
    public var receivedAtMs: Int64?
    public var hopsAway: Int?
    /// Outbound: label, detail and retry line.
    public var delivery: DeliveryPresentation?
    /// Outbound: members who read it, by read time then name.
    public var readBy: [Row]
    /// Outbound: members who have it but have not read it, by delivery time then name.
    public var deliveredTo: [Row]
    /// Outbound: known members with no receipt yet, by name.
    public var waiting: [Row]

    public init(
        direction: ConversationDirection, senderName: String? = nil, queuedAtMs: Int64? = nil,
        sentAtMs: Int64? = nil, heardAtMs: Int64? = nil, receivedAtMs: Int64? = nil, hopsAway: Int? = nil,
        delivery: DeliveryPresentation? = nil, readBy: [Row] = [], deliveredTo: [Row] = [], waiting: [Row] = []
    ) {
        self.direction = direction
        self.senderName = senderName
        self.queuedAtMs = queuedAtMs
        self.sentAtMs = sentAtMs
        self.heardAtMs = heardAtMs
        self.receivedAtMs = receivedAtMs
        self.hopsAway = hopsAway
        self.delivery = delivery
        self.readBy = readBy
        self.deliveredTo = deliveredTo
        self.waiting = waiting
    }
}

public enum ConversationTimeline {
    /// Outbound and inbound texts merged, oldest first by send time (ties by msgId, then outbound
    /// before inbound, then node), one row per `(direction, node, msgId)`. A duplicate inbound shows
    /// once (the first); of duplicate outbound records the most recently updated wins.
    ///
    /// `crewNodes` are the other crew members this phone knows (`knownMembers(lastHeard:...)`): an
    /// outbound tick turns `.read` only when every one of them, and every recipient, has read the
    /// text (empty: every recipient).
    public static func items(
        outbound: [OutboundMessage], incoming: [StoredIncomingText], myNodeNum: UInt32?,
        nowMs: Int64 = 0, config: DeliveryConfig = DeliveryConfig(),
        retryLimits: DeliveryRetryLimits = DeliveryRetryLimits(),
        crewNodes: Set<UInt32> = [],
        nameFor: (UInt32) -> String?
    ) -> [ConversationItem] {
        var out: [UInt64: OutboundMessage] = [:]
        for m in outbound where out[m.msgId].map({ m.updatedAtMs >= $0.updatedAtMs }) ?? true {
            out[m.msgId] = m
        }
        var firstIncoming: [InboundKey: StoredIncomingText] = [:]
        var incomingInOrder: [StoredIncomingText] = []
        for t in incoming where firstIncoming[InboundKey(node: t.fromNode, msgId: t.msgId)] == nil {
            firstIncoming[InboundKey(node: t.fromNode, msgId: t.msgId)] = t
            incomingInOrder.append(t)
        }

        /// Looks `ref` up by the PAIR, never by msgId alone (two senders can share a msgId).
        func quote(for ref: Receipt?) -> Quote? {
            guard let ref else { return nil }
            if let t = firstIncoming[InboundKey(node: ref.fromNode, msgId: ref.msgId)] {
                return Quote(
                    senderName: nameFor(t.fromNode) ?? PresentationFormat.nodeId(t.fromNode), text: t.text,
                    targetId: ConversationItem.makeId(direction: .inbound, node: t.fromNode, msgId: t.msgId),
                    isMine: false)
            }
            if let m = out[ref.msgId], ref.fromNode == myNodeNum || ref.fromNode == m.sealedFromNode {
                return Quote(
                    senderName: nil, text: m.text,
                    targetId: ConversationItem.makeId(direction: .outbound, node: nil, msgId: m.msgId), isMine: true)
            }
            return .missing
        }

        var rows: [ConversationItem] = out.values.map { m in
            let ownNode = m.sealedFromNode ?? myNodeNum
            return ConversationItem(
                direction: .outbound, node: myNodeNum, senderName: nil, msgId: m.msgId, text: m.text,
                sentAtMs: m.sentAtMs,
                delivery: DeliveryPresentation(m, nowMs: nowMs, config: config, retryLimits: retryLimits),
                replyTo: m.replyTo, quote: quote(for: m.replyTo),
                tick: tick(for: m, nowMs: nowMs, config: config, crewNodes: crewNodes, myNodeNum: myNodeNum),
                replyRef: ownNode.map { Receipt(fromNode: $0, msgId: m.msgId) })
        }
        for t in incomingInOrder {
            rows.append(ConversationItem(
                direction: .inbound, node: t.fromNode,
                senderName: nameFor(t.fromNode) ?? PresentationFormat.nodeId(t.fromNode),
                msgId: t.msgId, text: t.text, sentAtMs: t.sentAtMs, hopsAway: t.hopsAway,
                receivedAtMs: t.receivedAtMs, replyTo: t.replyTo, quote: quote(for: t.replyTo),
                replyRef: Receipt(fromNode: t.fromNode, msgId: t.msgId), isRead: t.readAtMs != nil))
        }
        return rows.sorted { a, b in
            if a.sentAtMs != b.sentAtMs { return a.sentAtMs < b.sentAtMs }
            if a.msgId != b.msgId { return a.msgId < b.msgId }
            if a.direction != b.direction { return a.direction == .outbound }
            return (a.node ?? 0) < (b.node ?? 0)
        }
    }

    /// The tick of one outbound record. An unfinished text past its 12 h limit reads as failed
    /// before the engine's next housekeeping says so (as `DeliveryPresentation` does).
    static func tick(
        for m: OutboundMessage, nowMs: Int64, config: DeliveryConfig, crewNodes: Set<UInt32>, myNodeNum: UInt32?
    ) -> Tick {
        switch m.state {
        case .failed:
            return .failed
        case .sent:
            // Went on air, never confirmed: one check, like "heard on mesh".
            return .sent
        case .delivered:
            return everyoneRead(m, crewNodes: crewNodes, myNodeNum: myNodeNum) ? .read : .delivered
        case .queued, .handedToNode, .heardOnMesh:
            if nowMs - m.sentAtMs >= config.maxOutboundAgeMs { return .failed }
            return m.state == .heardOnMesh ? .sent : .pending
        }
    }

    /// Every recipient has read it, so has every other known member, and at least one has: a
    /// delivered text with no recorded reader is never "read".
    private static func everyoneRead(_ m: OutboundMessage, crewNodes: Set<UInt32>, myNodeNum: UInt32?) -> Bool {
        let readers = Set(m.recipients.filter { $0.readAtMs != nil }.map(\.node))
        guard !readers.isEmpty else { return false }
        let recipients = Set(m.deliveredTo).union(m.recipients.map(\.node))
        guard recipients.isSubset(of: readers) else { return false }
        // My own node is never one of the members who must read it.
        let others = crewNodes.subtracting([myNodeNum, m.sealedFromNode].compactMap { $0 })
        return others.isSubset(of: readers)
    }

    /// How long after its last crew envelope a node still counts as able to respond: the text expiry.
    public static let knownMemberWindowMs: Int64 = 43_200_000

    /// The crew members the coloured tick and "Waiting for" are about: nodes whose last accepted
    /// crew envelope (`AppState.memberLastHeard`) is at most `windowMs` old, never my own node. A
    /// node only seen in the NodeDB never counts, nor one with no position or one that went quiet.
    public static func knownMembers(
        lastHeard: [UInt32: Int64], myNodeNum: UInt32?, nowMs: Int64, windowMs: Int64 = knownMemberWindowMs
    ) -> Set<UInt32> {
        Set(lastHeard.filter { $0.key != myNodeNum && nowMs - $0.value <= windowMs }.keys)
    }

    /// The Message info page for `item`. Nil when the record is gone (an outbound text purged after
    /// its retention). `knownMembers` (see `knownMembers(lastHeard:...)`) are who "waiting" is
    /// computed from; names come from `nameFor`, else the node id.
    public static func info(
        for item: ConversationItem, outbound: [OutboundMessage], incoming: [StoredIncomingText],
        knownMembers: Set<UInt32>, myNodeNum: UInt32?, nowMs: Int64,
        config: DeliveryConfig = DeliveryConfig(), retryLimits: DeliveryRetryLimits = DeliveryRetryLimits(),
        nameFor: (UInt32) -> String?
    ) -> MessageInfo? {
        switch item.direction {
        case .inbound:
            let stored = incoming.first { $0.fromNode == item.node && $0.msgId == item.msgId }
            return MessageInfo(
                direction: .inbound, senderName: item.senderName,
                sentAtMs: stored?.sentAtMs ?? item.sentAtMs, receivedAtMs: stored?.receivedAtMs ?? item.receivedAtMs,
                hopsAway: stored?.hopsAway ?? item.hopsAway)
        case .outbound:
            // Of duplicate records the most recently updated wins, as in `items`.
            guard let m = outbound.filter({ $0.msgId == item.msgId }).max(by: { $0.updatedAtMs < $1.updatedAtMs })
            else { return nil }
            func name(_ node: UInt32) -> String {
                nameFor(node) ?? PresentationFormat.nodeId(node)
            }
            // Recipients with times, then legacy ones (a receipt seen before per member times existed).
            var rows = m.recipients.map {
                MessageInfo.Row(node: $0.node, name: name($0.node), deliveredAtMs: $0.deliveredAtMs, readAtMs: $0.readAtMs)
            }
            let known = Set(rows.map(\.node))
            for node in m.deliveredTo where !known.contains(node) { rows.append(MessageInfo.Row(node: node, name: name(node))) }
            func byTime(_ time: @escaping (MessageInfo.Row) -> Int64?) -> (MessageInfo.Row, MessageInfo.Row) -> Bool {
                { a, b in
                    switch (time(a), time(b)) {
                    case let (x?, y?) where x != y: return x < y
                    case (nil, _?): return false
                    case (_?, nil): return true
                    default: return (a.name, a.node) < (b.name, b.node)
                    }
                }
            }
            let readBy = rows.filter { $0.readAtMs != nil }.sorted(by: byTime(\.readAtMs))
            let deliveredTo = rows.filter { $0.readAtMs == nil }.sorted(by: byTime(\.deliveredAtMs))
            let me = Set([myNodeNum, m.sealedFromNode].compactMap { $0 })
            let have = Set(rows.map(\.node))
            let waiting = knownMembers.filter { !me.contains($0) && !have.contains($0) }
                .map { MessageInfo.Row(node: $0, name: name($0)) }
                .sorted { ($0.name, $0.node) < ($1.name, $1.node) }
            return MessageInfo(
                direction: .outbound, queuedAtMs: m.sentAtMs, sentAtMs: m.handedAtMs, heardAtMs: m.heardAtMs,
                delivery: DeliveryPresentation(m, nowMs: nowMs, config: config, retryLimits: retryLimits),
                readBy: readBy, deliveredTo: deliveredTo, waiting: waiting)
        }
    }

    private struct InboundKey: Hashable {
        var node: UInt32
        var msgId: UInt64
    }
}
