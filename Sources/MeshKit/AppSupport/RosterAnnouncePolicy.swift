import Foundation

/// When to send a roster announce (spec section 11, Roster): once on every completed handshake,
/// then every 30 min with ±20 % jitter while connected, and under the stranger rule. Pure: the
/// caller passes the time on every call, owns the timers and calls `DeliveryEngine.announce`.
public struct RosterAnnouncePolicy: Sendable {
    public static let periodMs: Int64 = 30 * 60_000
    public static let jitterFraction: Double = 0.2
    /// 24 to 36 min: `periodMs` ± `jitterFraction`.
    public static let periodRangeMs: ClosedRange<Int64> = {
        let jitter = Int64((Double(periodMs) * jitterFraction).rounded())
        return (periodMs - jitter)...(periodMs + jitter)
    }()
    public static let strangerDelayRangeMs: ClosedRange<Int64> = 2_000...10_000
    public static let strangerCooldownMs: Int64 = 5 * 60_000

    /// Nodes the local roster attributes. The caller adds a node (`recordKnown`) only after the
    /// envelope that revealed it was checked with `onStranger`, so the rule sees the roster as it
    /// was before that envelope was applied.
    public var knownNodes: Set<UInt32>
    /// When the next periodic announce is due; nil while not connected.
    public private(set) var nextPeriodicAtMs: Int64?
    /// A stranger announce was scheduled and not yet reported written.
    public private(set) var strangerPending: Bool
    /// When the previous stranger announce was written to the node; the 5 min limit runs from it.
    public private(set) var lastStrangerWrittenAtMs: Int64?
    /// Between `onReady` and `onDisconnect`: only then can an announce be written, so only then
    /// does a stranger schedule one.
    public private(set) var connected: Bool

    /// False under Draft 10 (`draft10`): there is no stranger rule (spec 11, Roster), so `onStranger`
    /// never schedules an announce.
    public let strangerRuleEnabled: Bool

    /// Returns a value in the given range, uniformly in production; tests inject a fixed one.
    private let random: @Sendable (ClosedRange<Int64>) -> Int64

    public init(
        knownNodes: Set<UInt32> = [],
        random: @escaping @Sendable (ClosedRange<Int64>) -> Int64 = { Int64.random(in: $0) }
    ) {
        self.init(knownNodes: knownNodes, strangerRuleEnabled: true, random: random)
    }

    private init(
        knownNodes: Set<UInt32>, strangerRuleEnabled: Bool,
        random: @escaping @Sendable (ClosedRange<Int64>) -> Int64
    ) {
        self.strangerRuleEnabled = strangerRuleEnabled
        self.knownNodes = knownNodes
        self.nextPeriodicAtMs = nil
        self.strangerPending = false
        self.lastStrangerWrittenAtMs = nil
        self.connected = false
        self.random = random
    }

    /// The Draft 10 policy (spec 11, Roster; P32): an announce on every completed handshake and every 24
    /// to 36 min while connected, and no stranger rule. A person's node is identified by the host's
    /// registry, never by a roster announce, so an unknown sender needs no answer.
    public static func draft10(
        random: @escaping @Sendable (ClosedRange<Int64>) -> Int64 = { Int64.random(in: $0) }
    ) -> RosterAnnouncePolicy {
        RosterAnnouncePolicy(knownNodes: [], strangerRuleEnabled: false, random: random)
    }

    /// A handshake completed with a node whose crew match holds: announce now and arm the
    /// periodic timer. Does not touch the stranger limit.
    public mutating func onReady(nowMs: Int64) -> Bool {
        connected = true
        nextPeriodicAtMs = nowMs + draw(Self.periodRangeMs)
        return true
    }

    /// `onReady` for a caller that may report the same connection more than once (a state
    /// stream that repeats `ready`): true only for the first call after `init` or `onDisconnect`.
    /// A repeat while connected returns false and leaves `nextPeriodicAtMs` untouched.
    public mutating func onReadyIfNeeded(nowMs: Int64) -> Bool {
        guard !connected else { return false }
        return onReady(nowMs: nowMs)
    }

    /// True when the jittered period since the last handshake or periodic announce has elapsed;
    /// then re-arms with fresh jitter. False while not connected.
    public mutating func onTick(nowMs: Int64) -> Bool {
        guard let due = nextPeriodicAtMs, nowMs >= due else { return false }
        nextPeriodicAtMs = nowMs + draw(Self.periodRangeMs)
        return true
    }

    /// An envelope from `node` was accepted by Open and the replay window (`accept` only). Returns
    /// the delay after which to announce, or nil when not connected, the node is known, a stranger
    /// announce is already pending, or the previous one was written less than 5 min ago. The node
    /// is not added to `knownNodes`: only its roster entry makes it known.
    public mutating func onStranger(node: UInt32, nowMs: Int64) -> Int64? {
        guard strangerRuleEnabled, connected, !knownNodes.contains(node), !strangerPending else { return nil }
        if let last = lastStrangerWrittenAtMs, nowMs - last < Self.strangerCooldownMs { return nil }
        strangerPending = true
        return draw(Self.strangerDelayRangeMs)
    }

    /// The scheduled stranger announce was written to the node: the 5 min limit starts now.
    public mutating func strangerAnnounceWritten(nowMs: Int64) {
        strangerPending = false
        lastStrangerWrittenAtMs = nowMs
    }

    /// The scheduled stranger announce was never written (the send gate refused it, or the caller
    /// cancelled it): the next stranger may schedule again at once; the 5 min limit is untouched.
    public mutating func strangerAnnounceDropped() {
        strangerPending = false
    }

    public mutating func recordKnown(node: UInt32) {
        knownNodes.insert(node)
    }

    /// The link dropped: no periodic announce and no pending stranger announce survive it, and no
    /// stranger schedules one until the next `onReady`. The roster and the stranger limit do.
    public mutating func onDisconnect() {
        connected = false
        nextPeriodicAtMs = nil
        strangerPending = false
    }

    /// The injected value, clamped so a bad source cannot leave the spec's bounds.
    private func draw(_ range: ClosedRange<Int64>) -> Int64 {
        min(max(random(range), range.lowerBound), range.upperBound)
    }
}
