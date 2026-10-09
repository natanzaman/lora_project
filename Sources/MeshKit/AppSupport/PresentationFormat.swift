import Foundation

/// Small text helpers shared by the presentation types. English only, no locale lookups.
enum PresentationFormat {
    /// "40 s", "3 min", "2 h": rounded UP so a countdown never reads 0 while time remains.
    static func duration(ms: Int64) -> String {
        let secs = max(0, (ms + 999) / 1000)
        if secs < 60 { return "\(secs) s" }
        let mins = (secs + 59) / 60
        if mins < 60 { return "\(mins) min" }
        return "\((mins + 59) / 60) h"
    }

    /// "12 s ago", "2 min ago", "3 h ago", "2 d ago": rounded DOWN, "just now" under a second
    /// (a clock that went backwards counts as now).
    static func ago(ms: Int64) -> String {
        let secs = max(0, ms) / 1000
        if secs < 1 { return "just now" }
        if secs < 60 { return "\(secs) s ago" }
        let mins = secs / 60
        if mins < 60 { return "\(mins) min ago" }
        let hours = mins / 60
        if hours < 24 { return "\(hours) h ago" }
        return "\(hours / 24) d ago"
    }

    /// A message time in local time, in the clock style the locale (the phone's 12/24 h setting)
    /// asks for: "14:05" for today, with a short date in front for another day. Not English-only
    /// by design: the user's own settings decide.
    static func messageTime(
        ms: Int64, nowMs: Int64, timeZone: TimeZone = .current, locale: Locale = .current
    ) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = timeZone
        formatter.locale = locale
        formatter.timeStyle = .short
        let sameDay = calendar.isDate(date, inSameDayAs: Date(timeIntervalSince1970: TimeInterval(nowMs) / 1000))
        formatter.dateStyle = sameDay ? .none : .short
        return formatter.string(from: date)
    }

    static func percent(_ value: Float) -> String {
        String(format: "%.1f%%", Double(value))
    }

    /// `!1234abcd`, the firmware's id form, for a node nobody has named.
    static func nodeId(_ num: UInt32) -> String {
        let hex = String(num, radix: 16)
        return "!" + String(repeating: "0", count: max(0, 8 - hex.count)) + hex
    }
}
