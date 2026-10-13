import Foundation

/// When the Texts list may scroll to a new last row. Scrolling a list nobody can see (another tab,
/// app in the background) makes SwiftUI lay out the hidden rows again and again, so a new row that
/// arrives while hidden only leaves a pending flag, and the list scrolls once, to the newest row,
/// when it shows again.
public struct AutoScrollGate: Sendable, Equatable {
    private var pending = false

    public init() {}

    /// The last row's id changed. Returns the id to scroll to now, or nil (nothing to scroll to, or
    /// the list is hidden and the scroll is deferred).
    public mutating func lastIdChanged(_ id: String?, showing: Bool) -> String? {
        guard let id else { return nil }
        if showing { return id }
        pending = true
        return nil
    }

    /// The list can be seen again. Returns the id for the one deferred scroll, or nil if none is pending.
    public mutating func becameVisible(lastId: String?) -> String? {
        guard pending else { return nil }
        pending = false
        return lastId
    }
}
