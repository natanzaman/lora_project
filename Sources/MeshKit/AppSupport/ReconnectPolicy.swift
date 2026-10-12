import Foundation

/// When a lost link may be shown as an error (P3-15). An ordinary reconnect (Bluetooth coming
/// back, a node switched on again) is not an error; the card shows "Reconnecting..." instead.
public enum LinkErrorGate {
    /// The link must have been down this long before the red "could not connect" block appears.
    public static let errorAfterMs: Int64 = 45_000
    /// No error within this long after the phone's Bluetooth turns on: the link needs a moment.
    public static let bluetoothSettleMs: Int64 = 10_000

    /// The time from which an error may show, or nil while the link is not down.
    static func dueAtMs(linkDownSinceMs: Int64?, bluetoothOnSinceMs: Int64?) -> Int64? {
        guard let down = linkDownSinceMs else { return nil }
        let byDown = down + errorAfterMs
        guard let on = bluetoothOnSinceMs else { return byDown }
        return max(byDown, on + bluetoothSettleMs)
    }

    public static func errorDue(nowMs: Int64, linkDownSinceMs: Int64?, bluetoothOnSinceMs: Int64?) -> Bool {
        guard let due = dueAtMs(linkDownSinceMs: linkDownSinceMs, bluetoothOnSinceMs: bluetoothOnSinceMs) else {
            return false
        }
        return nowMs >= due
    }

    /// How long until `errorDue` turns true: nil while the link is not down, 0 when it already is.
    public static func msUntilDue(nowMs: Int64, linkDownSinceMs: Int64?, bluetoothOnSinceMs: Int64?) -> Int64? {
        dueAtMs(linkDownSinceMs: linkDownSinceMs, bluetoothOnSinceMs: bluetoothOnSinceMs)
            .map { max(0, $0 - nowMs) }
    }
}

/// Where the session is, for the node card (P3-16).
public enum LinkPhase: Sendable, Equatable {
    case connecting, handshaking, ready, waiting

    public init(session state: SessionState) {
        switch state {
        case .stopped, .connecting: self = .connecting
        case .handshaking: self = .handshaking
        case .ready: self = .ready
        case .waitingToReconnect: self = .waiting
        }
    }
}

/// What the node card's link row shows (P3-16).
public enum LinkRowState: Sendable, Equatable {
    /// "Reconnecting..." (or the first "Connecting").
    case connecting
    /// The red "Can't reach your node" card, alone.
    case errorCard
    case connected
}

/// What the node card shows besides the node name: nothing, the red error card, or the gray
/// restarting note (a real apply or restart-and-set-up only).
public enum LinkNotice: Sendable, Equatable {
    case none, unreachable, nodeRestarting
}

public enum LinkRowPolicy {
    /// The one rule for the link row. Before `LinkErrorGate` says the error is due: connecting. Once
    /// due, the error card stands alone and ordinary retries (connecting, waiting) do not bring
    /// "Reconnecting..." back; only a link that is up and reading the node's settings (handshaking)
    /// does. Ready is connected. A new loss gives a new `linkDownSinceMs`, so the clock restarts.
    public static func decide(
        nowMs: Int64, linkDownSinceMs: Int64?, bluetoothOnSinceMs: Int64?, phase: LinkPhase
    ) -> LinkRowState {
        if phase == .ready { return .connected }
        guard LinkErrorGate.errorDue(
            nowMs: nowMs, linkDownSinceMs: linkDownSinceMs, bluetoothOnSinceMs: bluetoothOnSinceMs)
        else { return .connecting }
        return phase == .handshaking ? .connecting : .errorCard
    }
}

/// The node card's text for a link that dropped (P3-15). The setup-restart text belongs to a real
/// apply or restart-and-set-up only.
public enum LinkLostText {
    public static let headline = "Reconnecting..."
    public static let detail = "Connection lost. Reconnecting..."
}

/// The closable "Phone location is off" banner: a close lasts until the permission state changes
/// (memory only, so a relaunch shows it again).
public struct LocationBannerDismissal: Sendable, Equatable {
    private var dismissed = false

    public init() {}

    public mutating func dismiss() { dismissed = true }

    /// Whether the banner shows now. Allowed again clears a close, so the next refusal shows it.
    public mutating func shows(denied: Bool) -> Bool {
        if !denied { dismissed = false }
        return denied && !dismissed
    }
}

/// When the invite on screen must hide (P3-15). It stays while the share sheet is open: AirDrop and
/// other targets can make the scene inactive. A real background always hides it.
public enum InviteHidePolicy {
    public static func shouldHide(isActive: Bool, isBackground: Bool, sharing: Bool) -> Bool {
        if isBackground { return true }
        return !isActive && !sharing
    }

    /// After the share sheet closes: hide at once unless the app is active again.
    public static func shouldHideAfterShare(isActive: Bool) -> Bool { !isActive }
}

/// The Map's "no position" line (P3-15).
public enum MapPositionText {
    public static func noFix(nodePaired: Bool, phoneDenied: Bool, nodeGpsOff: Bool = false) -> String {
        if nodePaired {
            // A node with GPS off will never get a fix, so say that instead of "go outdoors".
            if nodeGpsOff { return "No position yet. Your node's GPS is off; open the node card to turn it on." }
            return "No position yet. Your node needs a GPS fix, which usually means being outdoors."
        }
        if phoneDenied { return "Turn on location in Settings to see your position." }
        return "No position fix yet. The node needs a GPS fix outdoors, or allow the phone's location when no node is paired."
    }
}
