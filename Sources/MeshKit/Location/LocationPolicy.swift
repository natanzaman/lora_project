import Foundation

/// Which GPS feeds "my location": the phone's or the paired radio's (the location policy of record,
/// `docs/briefs/location-policy-draft.md`, rules 1-15; rule 17, the radio clock, lives in `Session`,
/// `setsRadioClock`). Pure: no clock reads, `nowMs` is an input,
/// so a host or a test can replay any sequence. `LocationSourceSelector` runs it; a host that
/// drives its own sources can use it directly.
///
/// Launch on the phone (rule 2). Phone → radio only when all of A-G hold and at least
/// `switchHoldMs` have passed since the last switch (rules 3, 7; no switch yet counts as settled).
/// Radio → phone at once when any of A-G fails (rule 5). There is no grace after connecting
/// (rule 9, removed). One source at a time (rule 13).
public struct LocationPolicy: Sendable, Equatable {
    /// A-G of the switching diagram: everything that must hold for the radio to feed "my location".
    public enum Condition: String, Sendable, Equatable, CaseIterable {
        /// A: the host allows the radio as "my location" (rule 1).
        case allowed
        /// B: a radio is paired.
        case nodePaired
        /// C: the radio is connected (handshake complete).
        case nodeConnected
        /// D: the radio is set up for this crew.
        case crewMatch
        /// E: the radio's own fix is at most `freshFixMs` old (rules 4, 10).
        case freshFix
        /// F: the radio's own fix keeps at least `minPrecisionBits`, or when it reports no precision,
        /// is no less accurate than `maxAccuracyM` (rule 6).
        case accurateFix
        /// G: no arrow or finder is open (rule 8); skipped while the phone's location is denied or off (rule 14).
        case notNavigating
    }

    public struct Inputs: Sendable, Equatable {
        /// A (rule 1).
        public var allowed: Bool
        /// B.
        public var nodePaired: Bool
        /// C.
        public var nodeConnected: Bool
        /// D.
        public var crewMatch: Bool
        /// E and F: the radio's latest own fix, its `fixTimeMs` already trusted per rule 10
        /// (`NodePosition.myFixTimeMs(nowMs:)`, as `NodeLocationSource` fills it); nil while the radio
        /// has given none.
        public var nodeFix: LocationFix?
        /// G: an arrow or finder is open on screen and wants the phone's fast updates (rule 8).
        public var navigating: Bool
        /// The phone's location permission is denied or location is off (rule 14): G is skipped.
        public var phoneDenied: Bool

        public init(
            allowed: Bool = true, nodePaired: Bool = true, nodeConnected: Bool = false, crewMatch: Bool = true,
            nodeFix: LocationFix? = nil, navigating: Bool = false, phoneDenied: Bool = false
        ) {
            self.allowed = allowed
            self.nodePaired = nodePaired
            self.nodeConnected = nodeConnected
            self.crewMatch = crewMatch
            self.nodeFix = nodeFix
            self.navigating = navigating
            self.phoneDenied = phoneDenied
        }
    }

    /// E: a radio fix older than this no longer stands in for the phone's (rule 4). The radio takes a
    /// fix every 120 s, so this allows one missed fix before switching.
    public static let freshFixMs: Int64 = 5 * 60_000
    /// F: a radio fix with a larger `accuracyM` is not usable (rule 6); nil (full precision) passes.
    /// Used only when the fix carries no `precisionBits`.
    public static let maxAccuracyM: Double = 60
    /// F: a radio fix with fewer precision bits is not usable (rule 6: "precision under 19 bits"),
    /// whatever its latitude; 19 bits is a cell about 91 m on a side.
    public static let minPrecisionBits: UInt32 = 19
    /// Phone → radio is never taken sooner than this after the last switch (rule 7). Radio → phone is
    /// never held.
    public static let switchHoldMs: Int64 = 60_000
    /// A shown fix older than this reads "last seen <time>" (rule 15).
    public static let lastSeenAfterMs: Int64 = 15 * 60_000
    /// How often a runner re-checks with no input change, for the age rules 4, 10 and 15 (rule 11).
    public static let recheckIntervalMs: Int64 = 15_000

    /// The source feeding "my location" now.
    public private(set) var source: LocationSourceKind
    /// When the source last changed; nil when it never has (at launch: counts as settled).
    public private(set) var lastSwitchMs: Int64?

    /// Starts on the phone (rule 2).
    public init() {
        source = .phone
        lastSwitchMs = nil
    }

    /// The conditions of A-G that do not hold, in A-G order; empty when the radio may feed.
    public static func unmet(_ inputs: Inputs, nowMs: Int64) -> [Condition] {
        var unmet: [Condition] = []
        if !inputs.allowed { unmet.append(.allowed) }
        if !inputs.nodePaired { unmet.append(.nodePaired) }
        if !inputs.nodeConnected { unmet.append(.nodeConnected) }
        if !inputs.crewMatch { unmet.append(.crewMatch) }
        if !isFresh(inputs.nodeFix, nowMs: nowMs) { unmet.append(.freshFix) }
        if !isAccurate(inputs.nodeFix) { unmet.append(.accurateFix) }
        if inputs.navigating && !inputs.phoneDenied { unmet.append(.notNavigating) }
        return unmet
    }

    /// Applies the inputs at `nowMs` and returns the source to use from now on.
    @discardableResult
    public mutating func decide(_ inputs: Inputs, nowMs: Int64) -> LocationSourceKind {
        let eligible = Self.unmet(inputs, nowMs: nowMs).isEmpty
        switch source {
        case .node:
            if !eligible { switchTo(.phone, nowMs: nowMs) }
        case .phone:
            let settled = lastSwitchMs.map { nowMs - $0 >= Self.switchHoldMs } ?? true
            if eligible && settled { switchTo(.node, nowMs: nowMs) }
        }
        return source
    }

    /// How a shown fix should be drawn while `source` feeds "my location" (rules 12, 15): older than
    /// `lastSeenAfterMs` reads "last seen" whatever its source; else a fix from another source than the
    /// one feeding now (the last fix kept through a switch, until the new source's first) is aging.
    /// A fix without a time (`fixTimeMs <= 0`) has an unknown age, so it is judged by source alone,
    /// never "last seen" in 1970.
    public static func fixState(of fix: LocationFix, source: LocationSourceKind, nowMs: Int64) -> LocationFixState {
        if fix.fixTimeMs > 0, nowMs - fix.fixTimeMs > lastSeenAfterMs { return .lastSeen }
        return fix.source == source ? .live : .aging
    }

    private mutating func switchTo(_ next: LocationSourceKind, nowMs: Int64) {
        source = next
        lastSwitchMs = nowMs
    }

    private static func isFresh(_ fix: LocationFix?, nowMs: Int64) -> Bool {
        guard let fix else { return false }
        return nowMs - fix.fixTimeMs <= freshFixMs
    }

    private static func isAccurate(_ fix: LocationFix?) -> Bool {
        guard let fix else { return false }
        // The bits decide alone: the `accuracyM` they give grows towards the equator (64.5 m at 19 bits).
        if let bits = fix.precisionBits, bits > 0 { return bits >= minPrecisionBits }
        guard let accuracy = fix.accuracyM else { return true }
        // NaN fails; a negative value means "unknown" and passes like nil.
        return accuracy <= maxAccuracyM
    }
}

/// How to draw the "my location" fix on the map (rules 12, 15).
public enum LocationFixState: String, Sendable, Codable, Equatable {
    /// From the source feeding "my location" now, at most `LocationPolicy.lastSeenAfterMs` old.
    case live
    /// The last fix of the source that fed before a switch, kept until the new source's first fix.
    case aging
    /// Older than `LocationPolicy.lastSeenAfterMs`: label it "last seen <time>" (`fix.fixTimeMs`).
    case lastSeen
}

/// The "my location" fix to draw and how to draw it. The map never goes blank on a switch.
public struct ShownLocationFix: Sendable, Equatable {
    public var fix: LocationFix
    public var state: LocationFixState

    public init(fix: LocationFix, state: LocationFixState) {
        self.fix = fix
        self.state = state
    }
}
