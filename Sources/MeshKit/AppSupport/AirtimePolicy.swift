import Foundation

/// The app's airtime rules (plan Phase 3): above 25 % channel utilization it asks for a slower
/// position broadcast and limits pings and retries. Pure policy: nothing here writes to a node.
public struct AirtimePolicy: Sendable, Equatable {
    /// The level is raised when the smoothed utilization is strictly above this.
    public var raiseAbovePercent: Float = 25
    /// ...and lowered again at or below this (the gap is the hysteresis).
    public var relaxAtOrBelowPercent: Float = 20
    /// No level change sooner than this after the last one.
    public var minDwellMs: Int64 = 120_000
    public var normalPositionBroadcastSecs: UInt32 = 120
    public var raisedPositionBroadcastSecs: UInt32 = 1_800
    public var normalPingMinIntervalMs: Int64 = 30_000
    /// The node answers a position request at most every 3 min (docs/hardware.md step 5).
    public var raisedPingMinIntervalMs: Int64 = 180_000
    /// A text that arrived must not be failed while its receipt can still be repaired, so the raised
    /// level keeps 4 attempts and only stretches the delays by 2 (hardware bench 2026-10-14).
    public var raisedRetryDelayFactor: Double = 2
    public var raisedMaxAttempts: Int = 4

    public init() {}
}

public enum AirtimeLevel: String, Sendable, Equatable, Codable {
    case normal, raised
}

/// What the app should apply for the current level. `positionBroadcastSecs` is only what the app
/// would want: writing it to the node is a separate decision (spec 13.3).
public struct AirtimeDecision: Sendable, Equatable {
    public var level: AirtimeLevel
    public var positionBroadcastSecs: UInt32
    public var pingMinIntervalMs: Int64
    public var retryLimits: DeliveryRetryLimits

    public init(
        level: AirtimeLevel, positionBroadcastSecs: UInt32, pingMinIntervalMs: Int64,
        retryLimits: DeliveryRetryLimits
    ) {
        self.level = level
        self.positionBroadcastSecs = positionBroadcastSecs
        self.pingMinIntervalMs = pingMinIntervalMs
        self.retryLimits = retryLimits
    }
}

/// Turns the connected node's own `channelUtilization` samples into an `AirtimeDecision`.
/// `airUtilTx` is deliberately not an input: it is our share, not how busy the channel is.
public struct AirtimeGovernor: Sendable {
    public static let smoothingSamples = 3

    public let policy: AirtimePolicy
    public private(set) var level: AirtimeLevel = .normal
    private var samples: [Float] = []
    private var lastChangeMs: Int64?

    public init(policy: AirtimePolicy = AirtimePolicy()) {
        self.policy = policy
    }

    /// `nil` (no reading) keeps the level; so does a sample that is NaN, negative or over 100.
    /// The mean of the last three valid samples is compared, so one spike does not flip the level.
    public mutating func update(channelUtilizationPercent: Float?, nowMs: Int64) -> AirtimeDecision {
        if let sample = channelUtilizationPercent, sample.isFinite, (0...100).contains(sample) {
            samples.append(sample)
            if samples.count > Self.smoothingSamples { samples.removeFirst(samples.count - Self.smoothingSamples) }
            let mean = samples.reduce(0, +) / Float(samples.count)
            let dwelled = lastChangeMs.map { nowMs - $0 >= policy.minDwellMs } ?? true
            if dwelled {
                if level == .normal, mean > policy.raiseAbovePercent {
                    level = .raised
                    lastChangeMs = nowMs
                } else if level == .raised, mean <= policy.relaxAtOrBelowPercent {
                    level = .normal
                    lastChangeMs = nowMs
                }
            }
        }
        return decision
    }

    /// The decision for the current level, without taking a sample.
    public var decision: AirtimeDecision {
        switch level {
        case .normal:
            return AirtimeDecision(
                level: .normal, positionBroadcastSecs: policy.normalPositionBroadcastSecs,
                pingMinIntervalMs: policy.normalPingMinIntervalMs, retryLimits: DeliveryRetryLimits())
        case .raised:
            return AirtimeDecision(
                level: .raised, positionBroadcastSecs: policy.raisedPositionBroadcastSecs,
                pingMinIntervalMs: policy.raisedPingMinIntervalMs,
                retryLimits: DeliveryRetryLimits(
                    retryDelayFactor: policy.raisedRetryDelayFactor, maxAttempts: policy.raisedMaxAttempts))
        }
    }
}

public enum PingVerdict: Sendable, Equatable {
    case allowed
    /// Try again at this time (ms since epoch).
    case wait(untilMs: Int64)
}

/// At most one position request per target node per interval. An allowed ping starts the interval.
public struct PingGate: Sendable {
    private var lastAllowedMs: [UInt32: Int64] = [:]

    public init() {}

    public mutating func allow(nodeNum: UInt32, nowMs: Int64, minIntervalMs: Int64) -> PingVerdict {
        // A clock that went backwards counts as a fresh start: one early ping beats a stuck gate.
        if let last = lastAllowedMs[nodeNum], nowMs >= last, nowMs - last < minIntervalMs {
            return .wait(untilMs: last + minIntervalMs)
        }
        lastAllowedMs[nodeNum] = nowMs
        return .allowed
    }

    /// Takes back the interval an allowed ping started, when its send then failed.
    public mutating func forget(nodeNum: UInt32) { lastAllowedMs[nodeNum] = nil }

    public mutating func reset() { lastAllowedMs.removeAll() }
}
