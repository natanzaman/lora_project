import Foundation

/// What the Texts list should do after a policy input.
public enum ChatScrollAction: Sendable, Equatable {
    case none
    case scroll(id: String, animated: Bool)
}

/// When the Texts list scrolls and when the "New messages" button shows (P3-17, auto-scroll decision).
/// At the bottom the list follows new texts; scrolled up it never moves by itself and the button
/// offers the way down; the user's own text always goes to the bottom. While the list is hidden
/// (another tab, app in the background) nothing scrolls: one unanimated scroll is left pending for
/// when it shows again, and a bottom report is ignored (hidden rows disappear, which is not the
/// user scrolling up).
public struct ChatScrollPolicy: Sendable, Equatable {
    /// The bottom sentinel is on screen, as reported (starts true; reports while hidden are ignored).
    private var sentinelVisible = true
    /// The user is looking at the newest row: the sentinel is on screen, or a scroll to it is in flight.
    public var atBottom: Bool { followInFlight || sentinelVisible }
    public private(set) var showing: Bool
    public private(set) var newestId: String?
    /// The "New messages" button should be on screen.
    public private(set) var buttonVisible = false
    /// A text arrived (or was sent) while hidden and the user was at the bottom: show the bottom on return.
    private var followOnShow = false
    private var startAtBottom = false
    private var hasAppeared = false
    /// A scroll to the bottom is under way: the rows it inserts or the keyboard pushes the sentinel out
    /// of view for a moment, which is not the user scrolling up. Cleared when the sentinel is back,
    /// when the list is hidden, and by `followSettled()` (the sentinel may never have left).
    private var followInFlight = false

    /// `showing`: the list can be seen now. The view sets it again on appear.
    public init(showing: Bool = false) { self.showing = showing }

    /// The newest row's id changed. `isOwn`: that row is the user's own outbound text.
    public mutating func newestChanged(id: String?, isOwn: Bool) -> ChatScrollAction {
        guard let id else {
            // The conversation emptied (left the crew): the next text starts a fresh list at the bottom.
            newestId = nil
            buttonVisible = false
            sentinelVisible = true
            followOnShow = false
            followInFlight = false
            return .none
        }
        guard id != newestId else { return .none }
        newestId = id
        if isOwn {
            buttonVisible = false
            return follow(id)
        }
        if atBottom { return follow(id) }
        buttonVisible = true
        return .none
    }

    /// The list can (or cannot) be seen. Returns the one unanimated scroll left pending while hidden.
    public mutating func showingChanged(_ isShowing: Bool) -> ChatScrollAction {
        guard isShowing != showing else { return .none }
        showing = isShowing
        followInFlight = false
        guard isShowing, followOnShow || startAtBottom else { return .none }
        followOnShow = false
        startAtBottom = false
        guard let newestId else { return .none }
        return .scroll(id: newestId, animated: false)
    }

    /// The bottom sentinel appeared (true) or went away (false). Ignored while hidden.
    /// The raw sentinel visibility is always recorded; while a scroll to the bottom is in flight
    /// `atBottom` stays true regardless (see `followInFlight`).
    public mutating func atBottomChanged(_ isAtBottom: Bool) {
        guard showing else { return }
        sentinelVisible = isAtBottom
        if isAtBottom {
            followInFlight = false
            buttonVisible = false
        }
    }

    /// The view calls this a moment after it issued a scroll: the animation is over, so `atBottom` is
    /// the sentinel's real state again (a scroll that stopped short is not at the bottom).
    public mutating func followSettled() {
        followInFlight = false
    }

    /// The "New messages" button was tapped: go to the newest text.
    public mutating func buttonTapped() -> ChatScrollAction {
        buttonVisible = false
        guard let newestId else { return .none }
        return follow(newestId)
    }

    /// The composer took focus. At the bottom, keep following once the keyboard has shrunk the list
    /// (the view runs the scroll after the keyboard is up); scrolled up, leave the list alone.
    public mutating func composerFocused() -> ChatScrollAction {
        guard showing, atBottom, let newestId else { return .none }
        return follow(newestId)
    }

    /// The list is on screen for the first time: start at the bottom, whatever arrived before.
    /// `newestId`: the newest row now (the view's `onChange` does not fire for it). Later calls do nothing.
    public mutating func firstAppear(newestId current: String? = nil) -> ChatScrollAction {
        guard !hasAppeared else { return .none }
        hasAppeared = true
        if let current { newestId = current }
        buttonVisible = false
        followOnShow = false
        guard let newestId else { return .none }
        guard showing else {
            startAtBottom = true
            return .none
        }
        return .scroll(id: newestId, animated: false)
    }

    /// Follow a text now, or when the list shows again.
    private mutating func follow(_ id: String) -> ChatScrollAction {
        guard showing else {
            followOnShow = true
            return .none
        }
        followInFlight = true
        return .scroll(id: id, animated: true)
    }
}
