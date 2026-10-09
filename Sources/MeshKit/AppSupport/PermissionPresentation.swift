import Foundation

/// What the Map's "Source in use" row says when the phone's location permission is refused (P3-12).
public enum LocationSourceText {
    /// "node", "phone" or "none". A refused permission means the phone supplies nothing, so a
    /// selector that still reports `.phone` is overridden: "node" if the node is feeding the dot,
    /// else "none".
    public static func sourceInUse(
        active: LocationSourceSelector.Active, phoneDenied: Bool, nodeFeeding: Bool
    ) -> String {
        switch active {
        case .node: return "node"
        case .none: return "none"
        case .phone: return phoneDenied ? (nodeFeeding ? "node" : "none") : "phone"
        }
    }
}

/// How the invite link may be put on the pasteboard (P3-10). The link is a secret: the item stays
/// on this phone (no Universal Clipboard) and expires after a minute.
public struct InvitePasteboardPolicy: Sendable, Equatable {
    public static let expirySeconds: TimeInterval = 60
    public static let localOnly = true

    public var localOnly: Bool
    public var expirationDate: Date

    public init(now: Date) {
        localOnly = Self.localOnly
        expirationDate = now.addingTimeInterval(Self.expirySeconds)
    }

    /// Under the "Copy link" button.
    public static let footnote =
        "Copy works on this phone only and clears after a minute. To send it to your Mac, use Share (AirDrop)."
}
