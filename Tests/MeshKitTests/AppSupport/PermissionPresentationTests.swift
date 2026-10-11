import XCTest
@testable import MeshKit

final class PermissionPresentationTests: XCTestCase {
    // MARK: Location source row (P3-12)

    func testDeniedPhoneSourceBecomesNodeOrNone() {
        XCTAssertEqual(LocationSourceText.sourceInUse(active: .phone, phoneDenied: true, nodeFeeding: true), "node")
        XCTAssertEqual(LocationSourceText.sourceInUse(active: .phone, phoneDenied: true, nodeFeeding: false), "none")
    }

    func testAllowedOrOtherSourcesAreUnchanged() {
        XCTAssertEqual(LocationSourceText.sourceInUse(active: .phone, phoneDenied: false, nodeFeeding: false), "phone")
        XCTAssertEqual(LocationSourceText.sourceInUse(active: .node, phoneDenied: true, nodeFeeding: true), "node")
        XCTAssertEqual(LocationSourceText.sourceInUse(active: .none, phoneDenied: true, nodeFeeding: false), "none")
    }

    // MARK: Invite pasteboard (P3-10)

    func testInvitePasteboardIsLocalOnlyAndExpiresAfter60Seconds() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let policy = InvitePasteboardPolicy(now: now)
        XCTAssertTrue(policy.localOnly)
        XCTAssertEqual(policy.expirationDate, now.addingTimeInterval(60))
        XCTAssertEqual(InvitePasteboardPolicy.expirySeconds, 60)
    }

    func testCopyFootnoteSaysPhoneOnlyAndShare() {
        let text = InvitePasteboardPolicy.footnote
        XCTAssertTrue(text.contains("this phone only"))
        XCTAssertTrue(text.contains("a minute"))
        XCTAssertTrue(text.contains("Share (AirDrop)"))
    }

    // MARK: Message times (P3-10)

    private let utc = TimeZone(identifier: "UTC")!
    private let paris = TimeZone(identifier: "Europe/Paris")!
    private let gb = Locale(identifier: "en_GB")
    // 2026-10-08 12:05:30 UTC
    private let noon: Int64 = 1_791_461_130_000

    func testTodayShowsTheTimeOnlyInTheZoneAnd24HourStyle() {
        XCTAssertEqual(PresentationFormat.messageTime(ms: noon, nowMs: noon + 60_000, timeZone: utc, locale: gb), "12:05")
        XCTAssertEqual(PresentationFormat.messageTime(ms: noon, nowMs: noon + 60_000, timeZone: paris, locale: gb), "14:05")
    }

    func testAnotherDayAddsADate() {
        let text = PresentationFormat.messageTime(ms: noon, nowMs: noon + 86_400_000 * 2, timeZone: utc, locale: gb)
        XCTAssertTrue(text.contains("12:05"), text)
        XCTAssertTrue(text.contains("08/10/2026"), text)
    }

    func testTwelveHourLocaleFollowsTheSetting() {
        let text = PresentationFormat.messageTime(
            ms: noon, nowMs: noon, timeZone: utc, locale: Locale(identifier: "en_US"))
        XCTAssertTrue(text.contains("PM"), text)
    }

    // MARK: Bubble time, day label, info time (P3-17)

    private let us = Locale(identifier: "en_US")
    private let day: Int64 = 86_400_000

    /// US 12 h times use a narrow no-break space before AM/PM on current systems.
    private func plain(_ s: String) -> String {
        s.replacingOccurrences(of: "\u{202F}", with: " ").replacingOccurrences(of: "\u{00A0}", with: " ")
    }

    func testBubbleTimeIsHoursAndMinutesOnlyInThePhonesClockStyle() {
        XCTAssertEqual(PresentationFormat.bubbleTime(ms: noon, timeZone: utc, locale: gb), "12:05")
        XCTAssertEqual(PresentationFormat.bubbleTime(ms: noon, timeZone: paris, locale: gb), "14:05")
        // 12 h locale: no seconds either (the instant is 12:05:30).
        XCTAssertEqual(plain(PresentationFormat.bubbleTime(ms: noon, timeZone: utc, locale: us)), "12:05 PM")
        XCTAssertEqual(plain(PresentationFormat.bubbleTime(ms: noon + 9 * 3_600_000, timeZone: utc, locale: us)), "9:05 PM")
        XCTAssertEqual(PresentationFormat.bubbleTime(ms: noon + 9 * 3_600_000, timeZone: utc, locale: gb), "21:05")
    }

    func testDayLabelCountsCalendarDaysInTheZone() {
        func label(_ ms: Int64, now: Int64 = 1_791_461_130_000, _ tz: TimeZone? = nil) -> String {
            PresentationFormat.dayLabel(ms: ms, nowMs: now, timeZone: tz ?? utc, locale: gb)
        }
        XCTAssertEqual(label(noon), "Today")
        XCTAssertEqual(label(noon - day), "Yesterday")
        // 2026-10-08 is a Thursday: two to six days back are weekday names.
        XCTAssertEqual(label(noon - 2 * day), "Tuesday")
        XCTAssertEqual(label(noon - 3 * day), "Monday")
        XCTAssertEqual(label(noon - 6 * day), "Friday")
        // Seven days back would repeat Thursday: a date instead.
        XCTAssertEqual(label(noon - 7 * day), "1 Oct 2026")
        XCTAssertTrue(label(noon - 400 * day).hasPrefix("3 Sep"), label(noon - 400 * day))  // locale data spells it "Sep" or "Sept"
        XCTAssertTrue(label(noon - 400 * day).hasSuffix("2025"))
        // A day boundary, not 24 h: 23:59 yesterday is yesterday two minutes later.
        let midnight: Int64 = 1_791_417_600_000  // 2026-10-08 00:00 UTC
        XCTAssertEqual(label(midnight - 60_000, now: midnight + 60_000), "Yesterday")
        XCTAssertEqual(label(midnight + 1, now: midnight + 60_000), "Today")
        // The same instants fall on other days in Paris (UTC+2): 01:59 and 02:01 local.
        XCTAssertEqual(label(midnight - 60_000, now: midnight + 60_000, paris), "Today")
        // A time ahead of this phone's clock (skew) is never "Today" for another day.
        XCTAssertEqual(label(noon + 2 * day), "10 Oct 2026")
    }

    func testInfoTimeIsDateAndTimeInTheScreenshotStyle() {
        XCTAssertEqual(plain(PresentationFormat.infoTime(ms: noon, nowMs: noon, timeZone: utc, locale: us)), "10/8/26 12:05 PM")
        XCTAssertEqual(PresentationFormat.infoTime(ms: noon, nowMs: noon, timeZone: paris, locale: gb), "08/10/2026 14:05")
    }
}
