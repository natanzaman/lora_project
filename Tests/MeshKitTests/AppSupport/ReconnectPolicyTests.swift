import XCTest
@testable import MeshKit

final class ReconnectPolicyTests: XCTestCase {
    private let clock = ManualClock(startMs: 1_000_000)

    func testNoErrorBefore45SecondsOfLinkDown() async {
        let down = clock.nowMs()
        await clock.advance(byMs: 44_999)
        XCTAssertFalse(LinkErrorGate.errorDue(nowMs: clock.nowMs(), linkDownSinceMs: down, bluetoothOnSinceMs: nil))
        await clock.advance(byMs: 1)
        XCTAssertTrue(LinkErrorGate.errorDue(nowMs: clock.nowMs(), linkDownSinceMs: down, bluetoothOnSinceMs: nil))
        XCTAssertEqual(LinkErrorGate.errorAfterMs, 45_000)
    }

    func testNoErrorWhileTheLinkIsNotDown() {
        XCTAssertFalse(LinkErrorGate.errorDue(nowMs: 9_999_999, linkDownSinceMs: nil, bluetoothOnSinceMs: nil))
        XCTAssertNil(LinkErrorGate.msUntilDue(nowMs: 0, linkDownSinceMs: nil, bluetoothOnSinceMs: nil))
    }

    func testNoErrorWithin10SecondsAfterBluetoothTurnsOn() async {
        // Bluetooth was off for 60 s, so the link has been down longer than 45 s when it returns.
        let down = clock.nowMs()
        await clock.advance(byMs: 60_000)
        let on = clock.nowMs()
        XCTAssertFalse(LinkErrorGate.errorDue(nowMs: on, linkDownSinceMs: down, bluetoothOnSinceMs: on))
        await clock.advance(byMs: 9_999)
        XCTAssertFalse(LinkErrorGate.errorDue(nowMs: clock.nowMs(), linkDownSinceMs: down, bluetoothOnSinceMs: on))
        XCTAssertEqual(LinkErrorGate.msUntilDue(nowMs: clock.nowMs(), linkDownSinceMs: down, bluetoothOnSinceMs: on), 1)
        await clock.advance(byMs: 1)
        XCTAssertTrue(LinkErrorGate.errorDue(nowMs: clock.nowMs(), linkDownSinceMs: down, bluetoothOnSinceMs: on))
    }

    func testMsUntilDue() {
        XCTAssertEqual(LinkErrorGate.msUntilDue(nowMs: 10_000, linkDownSinceMs: 0, bluetoothOnSinceMs: nil), 35_000)
        XCTAssertEqual(LinkErrorGate.msUntilDue(nowMs: 99_000, linkDownSinceMs: 0, bluetoothOnSinceMs: nil), 0)
    }

    func testLostLinkTextIsNotTheRestartText() {
        XCTAssertEqual(LinkLostText.headline, "Reconnecting...")
        XCTAssertEqual(LinkLostText.detail, "Connection lost. Reconnecting...")
        XCTAssertFalse(LinkLostText.detail.contains("restart"))
    }

    func testLocationBannerCloseLastsUntilThePermissionChanges() {
        var d = LocationBannerDismissal()
        XCTAssertTrue(d.shows(denied: true))
        d.dismiss()
        XCTAssertFalse(d.shows(denied: true))
        XCTAssertFalse(d.shows(denied: true))
        XCTAssertFalse(d.shows(denied: false))
        XCTAssertTrue(d.shows(denied: true))
        var fresh = LocationBannerDismissal()
        XCTAssertTrue(fresh.shows(denied: true), "a relaunch starts open")
    }

    func testInviteStaysWhileSharingButHidesInTheBackground() {
        XCTAssertFalse(InviteHidePolicy.shouldHide(isActive: false, isBackground: false, sharing: true))
        XCTAssertTrue(InviteHidePolicy.shouldHide(isActive: false, isBackground: true, sharing: true))
        XCTAssertTrue(InviteHidePolicy.shouldHide(isActive: false, isBackground: false, sharing: false))
        XCTAssertFalse(InviteHidePolicy.shouldHide(isActive: true, isBackground: false, sharing: false))
        XCTAssertTrue(InviteHidePolicy.shouldHideAfterShare(isActive: false))
        XCTAssertFalse(InviteHidePolicy.shouldHideAfterShare(isActive: true))
    }

    func testMapNoFixText() {
        XCTAssertEqual(
            MapPositionText.noFix(nodePaired: true, phoneDenied: false),
            "No position yet. Your node needs a GPS fix, which usually means being outdoors.")
        XCTAssertEqual(
            MapPositionText.noFix(nodePaired: true, phoneDenied: true),
            "No position yet. Your node needs a GPS fix, which usually means being outdoors.")
        XCTAssertEqual(
            MapPositionText.noFix(nodePaired: false, phoneDenied: true),
            "Turn on location in Settings to see your position.")
        XCTAssertEqual(
            MapPositionText.noFix(nodePaired: false, phoneDenied: false),
            "No position fix yet. The node needs a GPS fix outdoors, or allow the phone's location when no node is paired.")
    }
}
