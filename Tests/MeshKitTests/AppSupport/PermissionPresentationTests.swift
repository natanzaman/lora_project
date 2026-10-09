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

    func testRowTimeLines() {
        let out = ConversationItem(
            direction: .outbound, node: 1, senderName: nil, msgId: 1, text: "hi", sentAtMs: noon)
        XCTAssertEqual(out.timeLines(nowMs: noon, timeZone: utc, locale: gb), ["Sent 12:05"])
        let inbound = ConversationItem(
            direction: .inbound, node: 2, senderName: "A", msgId: 2, text: "yo", sentAtMs: noon,
            receivedAtMs: noon + 120_000)
        XCTAssertEqual(inbound.timeLines(nowMs: noon, timeZone: utc, locale: gb), ["Sent 12:05", "Received 12:07"])
    }
}
