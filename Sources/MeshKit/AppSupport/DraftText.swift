import Foundation

/// Whether a composer draft may be sent. Pure; the text itself is never altered.
public enum DraftText {
    /// False for empty or whitespace/newline-only drafts (a blank text was sent with retries).
    public static func isSendable(_ draft: String) -> Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
