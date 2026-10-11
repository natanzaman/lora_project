import Foundation

/// Whether a composer draft may be sent. Pure; the text itself is never altered.
public enum DraftText {
    /// The most UTF-8 bytes a draft may hold: a reply carries a reference, so it gets less (spec 5).
    public static func maxBytes(replying: Bool) -> Int {
        replying ? CrewCipher.maxReplyTextBytes : CrewCipher.maxTextBytes
    }

    /// False for empty or whitespace/newline-only drafts (a blank text was sent with retries).
    public static func isSendable(_ draft: String) -> Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
