import Foundation

/// Where an outbound text is. Monotonic (`queued` < `handedToNode` < `heardOnMesh` <
/// `delivered`) except that any non-final state can become `failed`, and a
/// `failed` record that later gets a receipt becomes `delivered`.
public enum DeliveryState: String, Sendable, Codable, Equatable {
    case queued, handedToNode, heardOnMesh, delivered, failed

    /// `delivered` and `failed` end retries (a receipt can still upgrade `failed`).
    public var isTerminal: Bool { self == .delivered || self == .failed }

    /// Order used to keep results from regressing the state.
    var rank: Int {
        switch self {
        case .queued: return 0
        case .handedToNode: return 1
        case .heardOnMesh: return 2
        case .delivered, .failed: return 3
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

/// One text we sent, with its tracked delivery state. Persisted verbatim.
public struct OutboundMessage: Sendable, Codable, Equatable {
    public var msgId: UInt64
    public var text: String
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

    // Persisted internals the engine needs to resume.
    /// The 12-byte envelope nonce; `msgId` is its first 8 bytes.
    public var nonce: Data
    /// Node number the nonce was first used under; never reseal under another.
    public var sealedFromNode: UInt32?
    public var rejectCount: Int

    public init(
        msgId: UInt64, text: String, sentAtMs: Int64, state: DeliveryState = .queued,
        attempts: Int = 0, nextAttemptAtMs: Int64? = nil, failure: DeliveryFailure? = nil,
        deliveredTo: [UInt32] = [], updatedAtMs: Int64 = 0,
        nonce: Data = Data(), sealedFromNode: UInt32? = nil, rejectCount: Int = 0,
        replyTo: Receipt? = nil, recipients: [RecipientStatus] = [],
        handedAtMs: Int64? = nil, heardAtMs: Int64? = nil
    ) {
        self.msgId = msgId
        self.text = text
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
    }

    private enum CodingKeys: String, CodingKey {
        case msgId, text, sentAtMs, state, attempts, nextAttemptAtMs, failure, deliveredTo, updatedAtMs
        case nonce, sealedFromNode, rejectCount, replyTo, recipients, handedAtMs, heardAtMs
    }

    /// Files written before replies and read receipts have none of the new keys (and, as
    /// synthesized Codable did, omit nil optionals): they decode with the defaults.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        msgId = try c.decode(UInt64.self, forKey: .msgId)
        text = try c.decode(String.self, forKey: .text)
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

    public init(
        fromNode: UInt32, msgId: UInt64, text: String, sentAtMs: Int64,
        receivedAtMs: Int64, hopsAway: Int? = nil, replyTo: Receipt? = nil
    ) {
        self.fromNode = fromNode
        self.msgId = msgId
        self.text = text
        self.sentAtMs = sentAtMs
        self.receivedAtMs = receivedAtMs
        self.hopsAway = hopsAway
        self.replyTo = replyTo
    }
}

public enum DeliveryUpdate: Sendable, Equatable {
    /// Any change to an outbound record.
    case outbound(OutboundMessage)
    case incomingText(IncomingText)
    /// New valid roster announce; the app owns the roster, we only surface it.
    case roster(fromNode: UInt32, RosterAnnounce)
    /// An inbound envelope was rejected. `reason` is an `EnvelopeError` or
    /// `ReplayVerdict` raw value, or `storageFailed` (diagnostics only).
    case dropped(fromNode: UInt32, reason: String)
    /// An authentic crew envelope (text, receipts or roster announce) from another node passed Open
    /// and the replay window, at `atMs` on the engine's clock: that node is in this crew and can
    /// currently respond. Not emitted for duplicates, stale or future envelopes, or the phone's own node.
    case memberHeard(node: UInt32, atMs: Int64)
    /// A receipts envelope was handed to the sender (not emitted when the send threw or the envelope was
    /// too large). `fromNode` is our node; counts only, never the pairs.
    case receiptsSent(fromNode: UInt32, receipts: Int, reads: Int)
    /// An authentic receipts envelope passed Open and the replay window: the whole batch is counted,
    /// not only the entries for our texts. Not emitted for duplicates, stale or dropped envelopes.
    case receiptsReceived(fromNode: UInt32, receipts: Int, reads: Int)
}

public enum DeliveryError: Error, Sendable, Equatable {
    case invalidText(EnvelopeError)
    /// Too many queued-or-in-flight texts (`DeliveryConfig.maxOutbound`).
    case queueFull
    /// The nonce source kept returning msgIds already stored (or the wrong length).
    case nonceCollision
    /// The store could not be read or written; nothing was queued.
    case storageFailed
    /// The engine was stopped (its crew left or changed): nothing was queued or saved.
    case stopped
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
    /// Bound on persisted terminal records, independent of the time retention.
    public var maxTerminalRecords = 200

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
    /// Pending receipts older than this are dropped.
    public var receiptMaxAgeMs: Int64 = 30 * 60_000
    /// Bound on pending receipts held (oldest dropped first).
    public var maxPendingReceipts = 500
    /// At most one re-receipt (for a duplicate text) per pair this often, measured from
    /// when the previous re-receipt was queued; bounds the airtime a retrying sender costs.
    public var reReceiptIntervalMs: Int64 = 60_000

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
