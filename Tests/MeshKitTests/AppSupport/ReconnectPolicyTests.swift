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

    func testMapNoFixTextWhenNodeGpsIsOff() {
        let off = "No position yet. Your node's GPS is off; open the node card to turn it on."
        XCTAssertEqual(MapPositionText.noFix(nodePaired: true, phoneDenied: false, nodeGpsOff: true), off)
        XCTAssertEqual(MapPositionText.noFix(nodePaired: true, phoneDenied: true, nodeGpsOff: true), off)
        // No node paired: the flag is ignored.
        XCTAssertEqual(
            MapPositionText.noFix(nodePaired: false, phoneDenied: true, nodeGpsOff: true),
            "Turn on location in Settings to see your position.")
        XCTAssertEqual(
            MapPositionText.noFix(nodePaired: false, phoneDenied: false, nodeGpsOff: true),
            "No position fix yet. The node needs a GPS fix outdoors, or allow the phone's location when no node is paired.")
    }

    // MARK: Link row rule (P3-16)

    private func row(_ now: Int64, down: Int64?, on: Int64? = nil, _ phase: LinkPhase) -> LinkRowState {
        LinkRowPolicy.decide(nowMs: now, linkDownSinceMs: down, bluetoothOnSinceMs: on, phase: phase)
    }

    func testRowUnder45SecondsIsReconnecting() {
        for phase in [LinkPhase.connecting, .handshaking, .waiting] {
            XCTAssertEqual(row(44_999, down: 0, phase), .connecting)
        }
    }

    func testRowAtExactly45SecondsIsTheErrorCardAlone() {
        XCTAssertEqual(row(45_000, down: 0, .waiting), .errorCard)
        XCTAssertEqual(row(120_000, down: 0, .waiting), .errorCard)
    }

    func testRowBackgroundRetryDuringTheErrorKeepsTheErrorCard() {
        // A retry in flight (connecting) or the wait between retries does not bring "Reconnecting..." back.
        XCTAssertEqual(row(60_000, down: 0, .connecting), .errorCard)
        XCTAssertEqual(row(60_000, down: 0, .waiting), .errorCard)
    }

    func testRowHandshakeDuringTheErrorShowsReconnecting() {
        XCTAssertEqual(row(60_000, down: 0, .handshaking), .connecting)
        // And if the handshake fails, the error is back at once.
        XCTAssertEqual(row(61_000, down: 0, .waiting), .errorCard)
    }

    func testRowReadyIsConnected() {
        XCTAssertEqual(row(60_000, down: 0, .ready), .connected)
        XCTAssertEqual(row(60_000, down: nil, .ready), .connected)
    }

    func testRowSecondLossRestartsTheClock() {
        XCTAssertEqual(row(60_000, down: 0, .waiting), .errorCard)
        // Ready cleared the loss; a new loss at 100 s starts a new 45 s.
        XCTAssertEqual(row(100_000, down: nil, .ready), .connected)
        XCTAssertEqual(row(110_000, down: 100_000, .waiting), .connecting)
        XCTAssertEqual(row(145_000, down: 100_000, .waiting), .errorCard)
    }

    func testRowBluetoothSettleHoldsTheErrorBack() {
        // Down since 0, Bluetooth back at 60 s: no error before 70 s.
        XCTAssertEqual(row(60_000, down: 0, on: 60_000, .waiting), .connecting)
        XCTAssertEqual(row(69_999, down: 0, on: 60_000, .connecting), .connecting)
        XCTAssertEqual(row(70_000, down: 0, on: 60_000, .waiting), .errorCard)
    }

    func testRowNotDownAndNotReadyIsConnecting() {
        XCTAssertEqual(row(5_000, down: nil, .connecting), .connecting)
    }

    func testPhaseFromSessionState() {
        XCTAssertEqual(LinkPhase(session: .stopped), .connecting)
        XCTAssertEqual(LinkPhase(session: .connecting), .connecting)
        XCTAssertEqual(LinkPhase(session: .handshaking), .handshaking)
        XCTAssertEqual(LinkPhase(session: .ready(myNodeNum: 1)), .ready)
        XCTAssertEqual(LinkPhase(session: .waitingToReconnect(attempt: 3)), .waiting)
    }
}
