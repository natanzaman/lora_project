import Foundation

/// Small text helpers shared by the presentation types. English only, no locale lookups, except
/// the clock times, which follow the locale (the phone's 12/24 h setting).
public enum PresentationFormat {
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

    private static func calendar(_ timeZone: TimeZone, _ locale: Locale) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        calendar.locale = locale
        return calendar
    }

    /// Hours and minutes only (never seconds) in the locale's 12/24 h style: "2:05 PM" or "14:05".
    /// The time inside a chat bubble.
    public static func bubbleTime(
        ms: Int64, timeZone: TimeZone = .current, locale: Locale = .current
    ) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
        let style = Date.FormatStyle(locale: locale, calendar: calendar(timeZone, locale), timeZone: timeZone)
            .hour().minute()
        return date.formatted(style)
    }

    /// The separator above a day's first bubble: "Today", "Yesterday", the weekday name for the
    /// five days before that (so a weekday never means a week ago), else a medium date.
    public static func dayLabel(
        ms: Int64, nowMs: Int64, timeZone: TimeZone = .current, locale: Locale = .current
    ) -> String {
        let calendar = calendar(timeZone, locale)
        let date = Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
        let now = Date(timeIntervalSince1970: TimeInterval(nowMs) / 1000)
        let days = calendar.dateComponents(
            [.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day ?? 0
        switch days {
        case 0: return "Today"
        case 1: return "Yesterday"
        case 2...6:
            return date.formatted(Date.FormatStyle(locale: locale, calendar: calendar, timeZone: timeZone).weekday(.wide))
        default:
            let formatter = DateFormatter()
            formatter.calendar = calendar
            formatter.timeZone = timeZone
            formatter.locale = locale
            formatter.dateStyle = .medium
            formatter.timeStyle = .none
            return formatter.string(from: date)
        }
    }

    /// Date and time for the Message info page, e.g. "6/14/26 11:25 AM" in a US locale. Always
    /// both, so a time there is never ambiguous; `nowMs` is accepted for symmetry with
    /// `dayLabel` and not used. The two parts are joined by a space (the combined style adds a comma).
    public static func infoTime(
        ms: Int64, nowMs: Int64 = 0, timeZone: TimeZone = .current, locale: Locale = .current
    ) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
        let calendar = calendar(timeZone, locale)
        func part(date dateStyle: DateFormatter.Style, time timeStyle: DateFormatter.Style) -> String {
            let formatter = DateFormatter()
            formatter.calendar = calendar
            formatter.timeZone = timeZone
            formatter.locale = locale
            formatter.dateStyle = dateStyle
            formatter.timeStyle = timeStyle
            return formatter.string(from: date)
        }
        return part(date: .short, time: .none) + " " + part(date: .none, time: .short)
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
