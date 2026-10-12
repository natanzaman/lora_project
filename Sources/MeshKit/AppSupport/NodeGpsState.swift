import Foundation
import MeshProto

/// The paired node's GPS as the phone can know it, for the Crew card, the Map tab and the Status
/// tab. Pure and read-only: built from the raw `position.gps_mode` the session read at the last
/// config dump (`Session.nodeGpsModeRaw()`) and the own node's newest position. Nothing here writes
/// to a node.
public enum NodeGpsState: Sendable, Equatable {
    /// No dump yet, the link is not ready, the dump had no position section, or a mode we do not know.
    case unknown
    /// The node reports no GPS hardware (some other devices do).
    case notPresent
    case off
    /// GPS on, no position seen yet (0/0, or none).
    case onNoFix
    /// GPS on with a position. `sats` and `fixAgeMs` are nil when the node did not say.
    case onFix(sats: UInt32?, fixAgeMs: Int64?)

    /// A fix this old or older reads "last fix N min ago" (the same hour as `CrewMemberRow`).
    public static let oldFixAfterMs: Int64 = 3_600_000
    /// The smart broadcast distance of the crew setup (spec 13.3 row 6), for the sharing note.
    public static let defaultSmartDistanceM = 25

    /// `rawGpsMode`: `Session.nodeGpsModeRaw()`, nil = unknown. `ownPosition`: the own node's newest
    /// `NodePosition` (nil while the node sent only 0/0). `nowMs`: the clock now.
    public static func make(rawGpsMode: Int?, ownPosition: NodePosition?, nowMs: Int64) -> NodeGpsState {
        guard let rawGpsMode else { return .unknown }
        switch Config.PositionConfig.GpsMode(rawValue: rawGpsMode) {
        case .notPresent?: return .notPresent
        case .disabled?: return .off
        case .enabled?:
            guard let ownPosition else { return .onNoFix }
            let time = ownPosition.orderingTimeMs
            let age: Int64? = time > 0 ? max(0, nowMs - time) : nil
            return .onFix(sats: ownPosition.satsInView, fixAgeMs: age)
        default: return .unknown  // UNRECOGNIZED, or a raw value no case holds
        }
    }

    /// Only a GPS that is off is a warning: no GPS hardware and not knowing are neutral.
    public var isWarning: Bool { self == .off }

    /// A fix at least `oldFixAfterMs` old. It is still a fix; only the wording changes.
    public var isOldFix: Bool {
        if case .onFix(_, let age?) = self { return age >= Self.oldFixAfterMs }
        return false
    }

    // MARK: Text

    /// The line on the paired-node card on the Crew tab; nil: show no line.
    public var crewCardLine: String? {
        switch self {
        case .unknown: return nil
        case .notPresent: return "This node has no GPS"
        case .off: return "GPS is off"
        case .onNoFix: return "GPS on, no fix yet (needs open sky, can take several minutes)"
        case .onFix: return "GPS on, \(fixPhrase(withSatellites: true))"
        }
    }

    /// One short line for the Map tab (the app makes it tappable); nil: show nothing.
    public var mapLine: String? {
        switch self {
        case .unknown, .notPresent: return nil
        case .off: return "Node GPS is off. Tap to fix."
        case .onNoFix: return "Node GPS: no fix yet"
        case .onFix: return "Node GPS: \(fixPhrase(withSatellites: false))"
        }
    }

    /// The Status tab row value; never nil.
    public var statusValue: String {
        switch self {
        case .unknown: return "unknown"
        case .notPresent: return "no GPS"
        case .off: return "off"
        case .onNoFix: return "on, no fix yet"
        case .onFix: return "on, \(fixPhrase(withSatellites: true))"
        }
    }

    /// "fix 2 min ago, 7 satellites" / "fix" / "last fix 45 min ago" (an old fix drops the satellites:
    /// they were counted then).
    private func fixPhrase(withSatellites: Bool) -> String {
        guard case .onFix(let sats, let age) = self else { return "" }
        if isOldFix, let age { return "last fix \(PresentationFormat.ago(ms: age))" }
        var parts = [age.map { "fix \(PresentationFormat.ago(ms: $0))" } ?? "fix"]
        if withSatellites, let sats { parts.append("\(sats) satellite\(sats == 1 ? "" : "s")") }
        return parts.joined(separator: ", ")
    }

    // MARK: Sharing note

    /// Said once on the Crew card: the node shares its position only now and then, so a crew
    /// member can be missing on the map even with a fix. Whole minutes read as minutes.
    public static func sharingNote(
        broadcastSecs: UInt32 = AirtimePolicy().normalPositionBroadcastSecs,
        smartDistanceM: Int = defaultSmartDistanceM
    ) -> String {
        let every = broadcastSecs >= 60 && broadcastSecs % 60 == 0 ? "\(broadcastSecs / 60) min" : "\(broadcastSecs) s"
        return "Your node shares its position about every \(every), or sooner after moving \(smartDistanceM) m, so the crew may not see you move at once."
    }
}

/// The "Fix GPS" button on the Crew card: shown only while the GPS is off, and it runs the existing
/// Check node then Apply flow, so it needs what that flow needs. Pure; one grey caption at most.
public enum FixGpsGate {
    public static let noCrewCaption = "Create or join a crew first."
    public static let notConnectedCaption = "Connect to the node first."
    public static let markedCaption = "Restart the node first (card above)."

    /// `crewPresent`: a crew exists and its key is not lost. `nodeMarked`: the paired node may hold an
    /// unsaved change. `busy`: a setup run is active.
    public static func evaluate(
        state: NodeGpsState, linkReady: Bool, crewPresent: Bool, pinSaved: Bool, nodeMarked: Bool, busy: Bool
    ) -> (visible: Bool, enabled: Bool, caption: String?) {
        guard state == .off else { return (false, false, nil) }
        if !crewPresent { return (true, false, noCrewCaption) }
        if !linkReady { return (true, false, notConnectedCaption) }
        if !pinSaved { return (true, false, RestartButtonGate.savePinCaption) }
        if nodeMarked { return (true, false, markedCaption) }
        if busy { return (true, false, nil) }
        return (true, true, nil)
    }
}
