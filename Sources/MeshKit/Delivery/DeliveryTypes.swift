import Foundation

/// Where an outbound text is. Monotonic (`queued` < `handedToNode` < `heardOnMesh` <
/// `delivered`) except that any non-final state can become `failed`, and a
/// `failed` record that later gets a receipt becomes `delivered`.
public enum DeliveryState: String, Sendable, Codable, Equatable {
    case queued, handedToNode, heardOnMesh, delivered, failed
    /// Draft 10, an event to all friends only: its second copy went to the node. Says only that
    /// it went on air, never that anyone received it (spec 11, Draft 10); finished like `delivered`.
    case sent

    /// `delivered`, `sent` and `failed` end retries (a receipt can still upgrade `failed`).
    public var isTerminal: Bool { self == .delivered || self == .failed || self == .sent }

    /// Order used to keep results from regressing the state.
    var rank: Int {
        switch self {
        case .queued: return 0
        case .handedToNode: return 1
        case .heardOnMesh: return 2
        case .delivered, .failed, .sent: return 3
        }
    }
}

public enum DeliveryFailure: String, Sendable, Codable, Equatable {
    /// All attempts made and no receipt arrived in time.
    case noReceipt
    /// Not delivered and not failed `maxOutboundAgeMs` after it was queued, whatever its state
    /// and whatever kept it (gate, link down, no free slot); a later receipt still delivers it.
    case expired
    /// The node refused the packet `maxRejects` times over the text's life, or it could
    /// not be sealed for a reason other than its size.
    case rejectedByNode
    /// The node's number changed since we sealed (the AAD binds `fromNode`).
    case nodeChanged
    /// The text could not be saved when it was queued, so it was never sent.
    case storageFailed
    /// Its envelope is over a send limit, or our own node answered `TOO_LARGE`:
    /// permanent, so it is not retried (spec 11). Unreachable with valid texts.
    case tooLarge
    /// The client refused its packet under the crew-channel rule (spec 11, 13.5): final, no
    /// attempt counted. Unreachable while the engine writes the crew channel, index 0.
    case notCrewChannel
    /// An event only: a newer status event on the same `ref` was queued before it finished, so it
    /// is never written again (spec 11, Superseding). A later receipt still delivers it.
    case superseded
}

/// Who a message goes to (spec 16.2): every friend (sealed with our personal key) or one crew
/// (sealed with its crew key). Fixed with the record.
public enum DeliveryAudience: Sendable, Codable, Equatable, Hashable {
    case friends
    case crew(keyId: UInt32)

    private enum CodingKeys: String, CodingKey { case kind, keyId }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .kind) {
        case "friends" where !c.contains(.keyId):
            self = .friends
        case "crew":
            self = .crew(keyId: try c.decode(UInt32.self, forKey: .keyId))
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .kind, in: c, debugDescription: "unknown or malformed audience")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .friends:
            try c.encode("friends", forKey: .kind)
        case .crew(let keyId):
            try c.encode("crew", forKey: .kind)
            try c.encode(keyId, forKey: .keyId)
        }
    }
}

/// What one crew member did with one of our texts, in our clock (spec 11, "Sender side").
/// A read also means delivered, so `readAtMs != nil` implies `deliveredAtMs != nil`.
public struct RecipientStatus: Sendable, Codable, Equatable {
    public var node: UInt32
    public var deliveredAtMs: Int64?
    public var readAtMs: Int64?

    public init(node: UInt32, deliveredAtMs: Int64? = nil, readAtMs: Int64? = nil) {
        self.node = node
        self.deliveredAtMs = deliveredAtMs
        self.readAtMs = readAtMs
    }
}

/// What an outbound record carries: the body it seals as (spec 5: a text, or an event, type 4).
/// Fixed with the record, so every attempt is the same plaintext under the same nonce.
public enum MessagePayload: Sendable, Equatable {
    case text(String)
    /// The event's own `sentAtMs` is not the one sealed: the record's is (`OutboundMessage.sentAtMs`).
    case event(EventMessage)
}

/// One text or event we sent, with its tracked delivery state. Persisted verbatim.
public struct OutboundMessage: Sendable, Codable, Equatable {
    public var msgId: UInt64
    /// The text or the event; `text`, `event` and `isEvent` read it.
    public var payload: MessagePayload
    /// Fixed forever: retries re-send the same bytes so receivers dedupe by msgId.
    public var sentAtMs: Int64
    public var state: DeliveryState
    /// Attempts handed to the sender (refunded when the packet never left the phone).
    public var attempts: Int
    /// When the next retry (or, after the last attempt, the `noReceipt` verdict) is due.
    public var nextAttemptAtMs: Int64?
    public var failure: DeliveryFailure?
    /// Distinct crew nodes whose receipt we saw. Kept in step with `recipients`.
    public var deliveredTo: [UInt32]
    public var updatedAtMs: Int64
    /// The text this one answers; fixed with the text (a retry re-sends the same bytes).
    public var replyTo: Receipt?
    /// Per member delivered and read times (our clock). A node in `deliveredTo` from an older
    /// file has no entry here.
    public var recipients: [RecipientStatus]
    /// The first time the node accepted it (the "Sent" time). Set once, never cleared.
    public var handedAtMs: Int64?
    /// The first time it was heard on the mesh. Set once, never cleared.
    public var heardAtMs: Int64?
    /// Who it was sealed for (spec 16.2). A file from before version 5 has none: it decodes as
    /// `.crew(keyId: 0)`, a placeholder `DeliverySnapshot.migrated(legacyCrewKeyId:)` replaces.
    public var audience: DeliveryAudience

    // Persisted internals the engine needs to resume.
    /// The 12-byte envelope nonce; `msgId` is its first 8 bytes.
    public var nonce: Data
    /// Node number the nonce was first used under; never reseal under another.
    public var sealedFromNode: UInt32?
    public var rejectCount: Int

    public init(
        msgId: UInt64, payload: MessagePayload, sentAtMs: Int64, state: DeliveryState = .queued,
        attempts: Int = 0, nextAttemptAtMs: Int64? = nil, failure: DeliveryFailure? = nil,
        deliveredTo: [UInt32] = [], updatedAtMs: Int64 = 0,
        nonce: Data = Data(), sealedFromNode: UInt32? = nil, rejectCount: Int = 0,
        replyTo: Receipt? = nil, recipients: [RecipientStatus] = [],
        handedAtMs: Int64? = nil, heardAtMs: Int64? = nil, audience: DeliveryAudience = .crew(keyId: 0)
    ) {
        self.msgId = msgId
        self.payload = payload
        self.sentAtMs = sentAtMs
        self.state = state
        self.attempts = attempts
        self.nextAttemptAtMs = nextAttemptAtMs
        self.failure = failure
        self.deliveredTo = deliveredTo
        self.updatedAtMs = updatedAtMs
        self.nonce = nonce
        self.sealedFromNode = sealedFromNode
        self.rejectCount = rejectCount
        self.replyTo = replyTo
        self.recipients = recipients
        self.handedAtMs = handedAtMs
        self.heardAtMs = heardAtMs
        self.audience = audience
    }

    /// A text record (`payload` `.text(text)`).
    public init(
        msgId: UInt64, text: String, sentAtMs: Int64, state: DeliveryState = .queued,
        attempts: Int = 0, nextAttemptAtMs: Int64? = nil, failure: DeliveryFailure? = nil,
        deliveredTo: [UInt32] = [], updatedAtMs: Int64 = 0,
        nonce: Data = Data(), sealedFromNode: UInt32? = nil, rejectCount: Int = 0,
        replyTo: Receipt? = nil, recipients: [RecipientStatus] = [],
        handedAtMs: Int64? = nil, heardAtMs: Int64? = nil, audience: DeliveryAudience = .crew(keyId: 0)
    ) {
        self.init(
            msgId: msgId, payload: .text(text), sentAtMs: sentAtMs, state: state, attempts: attempts,
            nextAttemptAtMs: nextAttemptAtMs, failure: failure, deliveredTo: deliveredTo,
            updatedAtMs: updatedAtMs, nonce: nonce, sealedFromNode: sealedFromNode,
            rejectCount: rejectCount, replyTo: replyTo, recipients: recipients,
            handedAtMs: handedAtMs, heardAtMs: heardAtMs, audience: audience)
    }

    /// The text; empty for an event.
    public var text: String {
        if case .text(let text) = payload { return text }
        return ""
    }

    /// The event, nil for a text.
    public var event: EventMessage? {
        if case .event(let event) = payload { return event }
        return nil
    }

    /// True for an event record.
    public var isEvent: Bool { event != nil }

    private enum CodingKeys: String, CodingKey {
        case msgId, payload, sentAtMs, state, attempts, nextAttemptAtMs, failure, deliveredTo, updatedAtMs
        case nonce, sealedFromNode, rejectCount, replyTo, recipients, handedAtMs, heardAtMs, audience
        /// Version 1 to 3 records only (top-level, in place of `payload`).
        case text, event
    }

    /// The tagged `payload` object (version 4): `{"kind":"text","text":…}` or `{"kind":"event","event":…}`.
    private enum PayloadKeys: String, CodingKey {
        case kind, text, event
    }

    /// Version 4 records carry `payload`; files written before it have a top-level `text` and, for an
    /// event, `event`. Files written before replies, read receipts or events have none of the newer
    /// keys (and, as synthesized Codable did, omit nil optionals): they decode with the defaults.
    /// A record with `payload` and a legacy `event` or non-empty `text` is corrupt.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        msgId = try c.decode(UInt64.self, forKey: .msgId)
        if c.contains(.payload) {
            let legacyText = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
            guard !c.contains(.event), legacyText.isEmpty else {
                throw DecodingError.dataCorruptedError(
                    forKey: .payload, in: c, debugDescription: "payload together with a legacy text or event")
            }
            let p = try c.nestedContainer(keyedBy: PayloadKeys.self, forKey: .payload)
            switch try p.decode(String.self, forKey: .kind) {
            case "text" where !p.contains(.event):
                payload = .text(try p.decode(String.self, forKey: .text))
            case "event" where !p.contains(.text):
                payload = .event(try p.decode(EventMessage.self, forKey: .event))
            default:
                throw DecodingError.dataCorruptedError(
                    forKey: .kind, in: p, debugDescription: "unknown or mixed payload kind")
            }
        } else {
            let text = try c.decode(String.self, forKey: .text)
            // As before version 4: an event record's (empty) text is not kept.
            payload = try c.decodeIfPresent(EventMessage.self, forKey: .event).map(MessagePayload.event) ?? .text(text)
        }
        sentAtMs = try c.decode(Int64.self, forKey: .sentAtMs)
        state = try c.decode(DeliveryState.self, forKey: .state)
        attempts = try c.decode(Int.self, forKey: .attempts)
        nextAttemptAtMs = try c.decodeIfPresent(Int64.self, forKey: .nextAttemptAtMs)
        failure = try c.decodeIfPresent(DeliveryFailure.self, forKey: .failure)
        deliveredTo = try c.decode([UInt32].self, forKey: .deliveredTo)
        updatedAtMs = try c.decode(Int64.self, forKey: .updatedAtMs)
        nonce = try c.decode(Data.self, forKey: .nonce)
        sealedFromNode = try c.decodeIfPresent(UInt32.self, forKey: .sealedFromNode)
        rejectCount = try c.decode(Int.self, forKey: .rejectCount)
        replyTo = try c.decodeIfPresent(Receipt.self, forKey: .replyTo)
        recipients = try c.decodeIfPresent([RecipientStatus].self, forKey: .recipients) ?? []
        handedAtMs = try c.decodeIfPresent(Int64.self, forKey: .handedAtMs)
        heardAtMs = try c.decodeIfPresent(Int64.self, forKey: .heardAtMs)
        audience = try c.decodeIfPresent(DeliveryAudience.self, forKey: .audience) ?? .crew(keyId: 0)
    }

    /// Writes only the version 4+ shape: no top-level `text` or `event`, so a version 3 build fails
    /// to decode the record (and quarantines the file) instead of resealing it as something else.
    /// Nil optionals are omitted, as synthesized Codable did.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(msgId, forKey: .msgId)
        var p = c.nestedContainer(keyedBy: PayloadKeys.self, forKey: .payload)
        switch payload {
        case .text(let text):
            try p.encode("text", forKey: .kind)
            try p.encode(text, forKey: .text)
        case .event(let event):
            try p.encode("event", forKey: .kind)
            try p.encode(event, forKey: .event)
        }
        try c.encode(sentAtMs, forKey: .sentAtMs)
        try c.encode(state, forKey: .state)
        try c.encode(attempts, forKey: .attempts)
        try c.encodeIfPresent(nextAttemptAtMs, forKey: .nextAttemptAtMs)
        try c.encodeIfPresent(failure, forKey: .failure)
        try c.encode(deliveredTo, forKey: .deliveredTo)
        try c.encode(updatedAtMs, forKey: .updatedAtMs)
        try c.encode(nonce, forKey: .nonce)
        try c.encodeIfPresent(sealedFromNode, forKey: .sealedFromNode)
        try c.encode(rejectCount, forKey: .rejectCount)
        try c.encodeIfPresent(replyTo, forKey: .replyTo)
        try c.encode(recipients, forKey: .recipients)
        try c.encodeIfPresent(handedAtMs, forKey: .handedAtMs)
        try c.encodeIfPresent(heardAtMs, forKey: .heardAtMs)
        try c.encode(audience, forKey: .audience)
    }
}

/// A new, valid text from a crew member (never emitted twice for the same msgId).
public struct IncomingText: Sendable, Equatable {
    public var fromNode: UInt32
    public var msgId: UInt64
    public var text: String
    public var sentAtMs: Int64
    public var receivedAtMs: Int64
    public var hopsAway: Int?
    /// The text this one answers, when it is a reply (not checked against anything we hold).
    public var replyTo: Receipt?
    /// Draft 10: the person whose personal key carried it (`PacketAttribution`), nil when unknown
    /// (Draft 9 mode, or no attribution) and for any crew key's own identity.
    public var ownerUid: String?
    /// Draft 10: the role of the key that opened the envelope (crew, or personal of its owner).
    public var key: KeyRole?
    /// Draft 10: the id of the crew key that opened the envelope; nil for a personal key and in
    /// legacy mode. `KeyRole.crew` does not say which crew, so a host that switches crews uses this.
    public var crewKeyId: UInt32?

    public init(
        fromNode: UInt32, msgId: UInt64, text: String, sentAtMs: Int64,
        receivedAtMs: Int64, hopsAway: Int? = nil, replyTo: Receipt? = nil,
        ownerUid: String? = nil, key: KeyRole? = nil, crewKeyId: UInt32? = nil
    ) {
        self.fromNode = fromNode
        self.msgId = msgId
        self.text = text
        self.sentAtMs = sentAtMs
        self.receivedAtMs = receivedAtMs
        self.hopsAway = hopsAway
        self.replyTo = replyTo
        self.ownerUid = ownerUid
        self.key = key
        self.crewKeyId = crewKeyId
    }
}

/// A new, valid event from a crew member (never emitted twice for the same msgId). What it
/// means for the app (status per `(fromNode, ref)`, premade message) is app policy (spec 5).
public struct IncomingEvent: Sendable, Equatable {
    public var fromNode: UInt32
    public var msgId: UInt64
    public var event: EventMessage
    public var sentAtMs: Int64
    public var receivedAtMs: Int64
    public var hopsAway: Int?
    /// Draft 10: the person whose personal key carried it, nil when unknown.
    public var ownerUid: String?
    /// Draft 10: the role of the key that opened the envelope.
    public var key: KeyRole?
    /// Draft 10: the id of the crew key that opened the envelope; nil for a personal key and in legacy mode.
    public var crewKeyId: UInt32?

    public init(
        fromNode: UInt32, msgId: UInt64, event: EventMessage, sentAtMs: Int64,
        receivedAtMs: Int64, hopsAway: Int? = nil, ownerUid: String? = nil, key: KeyRole? = nil,
        crewKeyId: UInt32? = nil
    ) {
        self.fromNode = fromNode
        self.msgId = msgId
        self.event = event
        self.sentAtMs = sentAtMs
        self.receivedAtMs = receivedAtMs
        self.hopsAway = hopsAway
        self.ownerUid = ownerUid
        self.key = key
        self.crewKeyId = crewKeyId
    }
}

/// What `DeliveryEngine.announce` did with one roster announce (spec 11, Roster). Nothing is
/// tracked, retried or persisted in any case.
public enum AnnounceResult: Sendable, Equatable {
    /// Written to the node as this packet (untracked, `want_ack` false).
    case sent(packetId: UInt32)
    /// No ready session (handshake not done, or the engine is stopped): nothing was sealed.
    case notReady
    /// The sender refused it (send gate, node restarting, link trouble): dropped, not retried.
    case gated(PacketSendError)
    /// `uid` or `displayName` is outside the spec 5 limits.
    case invalid(EnvelopeError)
    /// The calling task was cancelled before or while the sender wrote it: nothing was sent, not a
    /// link problem.
    case cancelled
}

/// A message record a `DeliveryUpdate.record` carries: ours (text or event) or a member's.
public enum DeliveryRecord: Sendable, Equatable {
    /// Any change to one of our outbound records, text or event (by `payload`).
    case outbound(OutboundMessage)
    case incomingText(IncomingText)
    /// A new event from another member; a receipt for it is queued like for a text.
    case incomingEvent(IncomingEvent)
}

public enum DeliveryUpdate: Sendable, Equatable {
    /// A new incoming text or event, or any change to an outbound record.
    case record(DeliveryRecord)
    /// New valid roster announce; the app owns the roster, we only surface it.
    case roster(fromNode: UInt32, RosterAnnounce)
    /// An inbound envelope was rejected. `reason` is an `EnvelopeError` or
    /// `ReplayVerdict` raw value, or `storageFailed` (diagnostics only).
    case dropped(fromNode: UInt32, reason: String)
    /// An authentic crew envelope (text, receipts, roster announce or event) from another node passed Open
    /// and the replay window, at `atMs` on the engine's clock: that node is in this crew and can
    /// currently respond. Not emitted for duplicates, stale or future envelopes, or the phone's own node.
    case memberHeard(node: UInt32, atMs: Int64)
    /// A receipts envelope was handed to the sender (not emitted when the send threw or the envelope was
    /// too large). `fromNode` is our node, `packetId` the mesh packet id of the write, and the lists the
    /// pairs it carries, so a bench log joins the other side's packet log (P4-14). `isRepeat`: the
    /// one extra copy of `DeliveryConfig.receiptRepeatAfterMs`.
    case receiptsSent(fromNode: UInt32, packetId: UInt32, receipts: [Receipt], reads: [Receipt], isRepeat: Bool)
    /// An authentic receipts envelope passed Open and the replay window: the whole batch, not only the
    /// entries for our texts; `packetId` is its `MeshPacket.id`. Not emitted for duplicates, stale or
    /// dropped envelopes.
    case receiptsReceived(fromNode: UInt32, packetId: UInt32, receipts: [Receipt], reads: [Receipt])
    /// The node refused the receipts envelope written as `packetId` (spec 11, Receipts): this many of
    /// its receipt and read entries are pending again (0 for those already pending, carried by a later
    /// envelope, or past their 30 min). Every refusal of a tracked envelope gives one.
    case receiptsRequeued(packetId: UInt32, receipts: Int, reads: Int)
    /// Draft 10: a valid roster announce from a friend's node, sealed with that friend's personal key
    /// (spec 11, Roster): only the shown display name of `owner` changes (the newest `sentAtMs` per
    /// node wins); the registry is never changed by it.
    case friendProfile(owner: String, displayName: String, nodeNum: UInt32, sentAtMs: Int64)
}

public enum DeliveryError: Error, Sendable, Equatable {
    case invalidText(EnvelopeError)
    /// The event fails the spec 5 limits or the per-kind presence rules.
    case invalidEvent(EnvelopeError)
    /// Too many queued-or-in-flight texts (`DeliveryConfig.maxOutbound`), or events
    /// (`maxOutboundEvents`); each kind is counted on its own.
    case queueFull
    /// The nonce source kept returning msgIds already stored (or the wrong length).
    case nonceCollision
    /// The store could not be read or written; nothing was queued.
    case storageFailed
    /// The engine was stopped (its crew left or changed): nothing was queued or saved.
    case stopped
    /// Draft 10: a crew send (text or crew event) and the client holds no crew key.
    case noCrewKey
    /// Draft 10: a crew send without a `keyId` and the client holds more than one crew key.
    case ambiguousCrew
    /// Draft 10: a send and the client has no personal key of its own yet (nothing is queued).
    case noPersonalKey
    /// Draft 10: the body is not allowed for that audience (spec 16.2), or the named crew key is not held.
    case wrongAudience
}

/// Every delivery policy knob (spec section 11 leaves these to the implementation).
public struct DeliveryConfig: Sendable, Equatable {
    // Outbound queue
    /// Cap on queued-or-in-flight (non-terminal) texts.
    public var maxOutbound = 200
    /// Unfinished texts this old fail `.expired`, inclusive, in any state (12 h, under the 24 h replay window).
    public var maxOutboundAgeMs: Int64 = 12 * 3_600_000
    /// Delivered/failed records are purged this long after their last update.
    public var terminalRetentionMs: Int64 = 24 * 3_600_000
    /// Bound on persisted terminal records, independent of the time retention. Counted per
    /// kind, so events never push finished texts out (or the reverse).
    public var maxTerminalRecords = 200

    // Events (spec 11, Events): delivered like texts with these in place of the text values.
    /// Cap on unfinished events, counted apart from texts.
    public var maxOutboundEvents = 50
    /// Unfinished events this old fail `.expired`, inclusive (2 h).
    public var eventMaxAgeMs: Int64 = 2 * 3_600_000
    /// Attempts per event (0, 20 and 60 s with no jitter; `noReceipt` at 140 s).
    public var eventMaxAttempts = 3
    /// An event to all friends is written this many times, then it is `sent` (spec 11, Draft 10).
    public var friendEventAttempts = 2
    /// The second copy follows the first after this, times the jitter `J` (`30 s x J`).
    public var friendEventSecondAttemptMs: Int64 = 30_000

    // Retry schedule: delay(n) = min(max, base * factor^(n-1)) * (1 + jitter * (2r - 1))
    public var baseRetryDelayMs: Int64 = 20_000
    public var retryFactor: Double = 2
    public var maxRetryDelayMs: Int64 = 300_000
    public var jitterFraction: Double = 0.25
    public var maxAttempts = 5

    // Node refusals
    public var rejectedRetryDelayMs: Int64 = 10_000
    public var maxRejects = 10
    /// Pause after a failed hand-off to the sender, so a flapping link cannot spin the loops.
    public var sendErrorRetryDelayMs: Int64 = 5_000

    // Receipts
    /// Flush this long after the LAST text arrival...
    public var receiptDebounceMs: Int64 = 3_000
    /// ...but no later than this after the FIRST pending arrival.
    public var receiptMaxDelayMs: Int64 = 10_000
    /// Draft 10 mode only (replaces `receiptDebounceMs`): the quiet delay is drawn uniformly from
    /// `receiptQuietMinMs...receiptQuietMaxMs` once per batch (spec 11, Draft 10: 3 to 8 s).
    public var receiptQuietMinMs: Int64 = 3_000
    public var receiptQuietMaxMs: Int64 = 8_000
    /// A pending receipt or read is dropped once this long has passed since it was queued, inclusive.
    public var receiptMaxAgeMs: Int64 = 30 * 60_000
    /// Bound on pending receipts held (oldest dropped first).
    public var maxPendingReceipts = 500
    /// At most one re-receipt (for a duplicate text) per pair this often, measured from
    /// when the previous re-receipt was queued; bounds the airtime a retrying sender costs.
    /// Below the 30 s shortest gap from a sender's 2nd retry on, so none is absorbed (P4-7).
    public var reReceiptIntervalMs: Int64 = 20_000
    /// A refused receipts envelope's entries are kept for a refusal this long after its write, on
    /// the connection that wrote it (spec 11: at least 15 s).
    public var receiptResultWaitMs: Int64 = 15_000

    /// `want_ack` on receipts envelopes: the spec 11 reference default since 0.3.0 (P4-18), so the
    /// node retransmits a receipt no neighbour is heard relaying. `false` is the pre-0.3.0 behaviour
    /// and the fallback if a busy channel shows receipt airtime trouble (festival load UNTESTED).
    public var receiptWantAck = true

    // Receipt experiment knobs (P4-9; the 4c bench kept these at today's behaviour)
    /// A uniform 0...this added to each flush due time (the 10 s cap included); 0 is off.
    public var receiptJitterMs: Int64 = 0
    /// When set, each receipts envelope's receipt entries go out once more this long after it was
    /// handed to the node, freshly sealed and never tracked or repeated again; dropped if the link is
    /// down or was replaced by then, or if later envelopes already carried all of them. Read entries
    /// are never repeated (spec 11: at most one per pair; N70), so a reads-only envelope has no repeat.
    public var receiptRepeatAfterMs: Int64?
    /// The transmit priority of receipts envelopes; nil keeps the session's rule (from `want_ack`).
    public var receiptPriority: OutgoingPriority?

    // Node slots
    /// `OutgoingPacket.slotReserve` for texts, events and roster announces, so receipts (reserve 0)
    /// can still use the node's last free slots (P4-11).
    public var trackedSlotReserve: Int = OutgoingPacket.defaultTrackedSlotReserve

    public init() {}

    /// Delay before the next attempt once `attempts` have been made (`n >= 1`).
    /// `random` is in [0, 1); 0.5 means no jitter.
    public func retryDelayMs(afterAttempts n: Int, random: Double) -> Int64 {
        let exponent = Double(max(1, n) - 1)
        let raw = min(Double(maxRetryDelayMs), Double(baseRetryDelayMs) * pow(retryFactor, exponent))
        return Int64((raw * Self.jitter(jitterFraction, random)).rounded())
    }

    /// Delay before retrying after the node refused a packet.
    public func rejectedDelayMs(random: Double) -> Int64 {
        Int64((Double(rejectedRetryDelayMs) * Self.jitter(jitterFraction, random)).rounded())
    }

    private static func jitter(_ fraction: Double, _ random: Double) -> Double {
        1 + fraction * (2 * random - 1)
    }
}
