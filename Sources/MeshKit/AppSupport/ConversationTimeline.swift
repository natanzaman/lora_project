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
        case nil:
            (label, detail) = ("Failed", nil)
        }
        return DeliveryPresentation(label: label, detail: detail, isFinal: true)
    }
}

public enum ConversationDirection: String, Sendable, Equatable {
    case outbound, inbound
}

/// One row of the conversation.
public struct ConversationItem: Sendable, Equatable {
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

    public init(
        direction: ConversationDirection, node: UInt32?, senderName: String?, msgId: UInt64, text: String,
        sentAtMs: Int64, hopsAway: Int? = nil, delivery: DeliveryPresentation? = nil,
        receivedAtMs: Int64? = nil
    ) {
        self.direction = direction
        self.node = node
        self.senderName = senderName
        self.msgId = msgId
        self.text = text
        self.sentAtMs = sentAtMs
        self.hopsAway = hopsAway
        self.delivery = delivery
        self.receivedAtMs = receivedAtMs
    }

    /// The lines shown when the row is swiped left (P3-10): "Sent 14:05", and for a received text
    /// also "Received 14:07". Local time in the phone's clock style. The delivery store keeps no
    /// time per state, so an outbound row has the sent time only.
    public func timeLines(nowMs: Int64, timeZone: TimeZone = .current, locale: Locale = .current) -> [String] {
        var lines = ["Sent " + PresentationFormat.messageTime(ms: sentAtMs, nowMs: nowMs, timeZone: timeZone, locale: locale)]
        if let receivedAtMs {
            lines.append("Received " + PresentationFormat.messageTime(
                ms: receivedAtMs, nowMs: nowMs, timeZone: timeZone, locale: locale))
        }
        return lines
    }
}

public enum ConversationTimeline {
    /// Outbound and inbound texts merged, oldest first by send time (ties by msgId, then outbound
    /// before inbound, then node), one row per `(direction, node, msgId)`. A duplicate inbound shows
    /// once (the first); of duplicate outbound records the most recently updated wins.
    public static func items(
        outbound: [OutboundMessage], incoming: [StoredIncomingText], myNodeNum: UInt32?,
        nowMs: Int64 = 0, config: DeliveryConfig = DeliveryConfig(),
        retryLimits: DeliveryRetryLimits = DeliveryRetryLimits(),
        nameFor: (UInt32) -> String?
    ) -> [ConversationItem] {
        var out: [UInt64: OutboundMessage] = [:]
        for m in outbound where out[m.msgId].map({ m.updatedAtMs >= $0.updatedAtMs }) ?? true {
            out[m.msgId] = m
        }
        var rows: [ConversationItem] = out.values.map { m in
            ConversationItem(
                direction: .outbound, node: myNodeNum, senderName: nil, msgId: m.msgId, text: m.text,
                sentAtMs: m.sentAtMs,
                delivery: DeliveryPresentation(m, nowMs: nowMs, config: config, retryLimits: retryLimits))
        }
        var seen: Set<InboundKey> = []
        for t in incoming where seen.insert(InboundKey(node: t.fromNode, msgId: t.msgId)).inserted {
            rows.append(ConversationItem(
                direction: .inbound, node: t.fromNode,
                senderName: nameFor(t.fromNode) ?? PresentationFormat.nodeId(t.fromNode),
                msgId: t.msgId, text: t.text, sentAtMs: t.sentAtMs, hopsAway: t.hopsAway,
                receivedAtMs: t.receivedAtMs))
        }
        return rows.sorted { a, b in
            if a.sentAtMs != b.sentAtMs { return a.sentAtMs < b.sentAtMs }
            if a.msgId != b.msgId { return a.msgId < b.msgId }
            if a.direction != b.direction { return a.direction == .outbound }
            return (a.node ?? 0) < (b.node ?? 0)
        }
    }

    private struct InboundKey: Hashable {
        var node: UInt32
        var msgId: UInt64
    }
}
