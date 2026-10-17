import XCTest
@testable import MeshKit

final class StatusSummaryTests: XCTestCase {
    private let now: Int64 = 1_800_000_000_000

    private func me(
        battery: Int? = 80, position: NodePosition? = nil, heard: Int64? = nil, hops: Int? = 0
    ) -> MeshNode {
        MeshNode(
            num: 0x1234_ABCD, user: MeshUser(longName: "Alpha", shortName: "AL"), position: position,
            lastHeardMs: heard, hopsAway: hops, batteryLevel: battery, channelUtilization: 12.34,
            airUtilTx: 0.26, isMe: true)
    }

    private func make(
        session: SessionState = .ready(myNodeNum: 1), me: MeshNode?, active: LocationSourceSelector.Active = .node,
        crew: Bool? = true
    ) -> StatusSummary {
        StatusSummary.make(
            session: session, me: me, myNode: MyNodeSummary(nodeNum: 1, firmwareVersion: "2.7.26"),
            active: active, crewMatch: crew, nowMs: now)
    }

    func testLinkTextForEveryState() {
        let states: [SessionState] = [.stopped, .connecting, .handshaking, .ready(myNodeNum: 1), .waitingToReconnect(attempt: 3)]
        let texts = states.map { make(session: $0, me: nil).link }
        XCTAssertEqual(texts, ["Not connected", "Connecting", "Connecting: reading the node", "Connected", "Reconnecting..."])
    }

    func testLocationSource() {
        XCTAssertEqual(make(me: nil, active: .node).locationSource, "node")
        XCTAssertEqual(make(me: nil, active: .phone).locationSource, "phone")
        XCTAssertEqual(make(me: nil, active: .none).locationSource, "none")
    }

    func testBatteryText() {
        XCTAssertEqual(make(me: me(battery: 73)).battery, "73%")
        XCTAssertEqual(make(me: me(battery: 100)).battery, "100%")
        XCTAssertEqual(make(me: me(battery: 101)).battery, "powered")
        XCTAssertNil(make(me: me(battery: nil)).battery)
        XCTAssertNil(make(me: me(battery: 150)).battery)
        XCTAssertNil(make(me: nil).battery)
    }

    func testGPSFixText() {
        let fix = NodePosition(nodeNum: 1, lat: 1, lng: 2, fixTimeMs: now - 120_000, receivedAtMs: now - 5_000, satsInView: 7)
        XCTAssertEqual(make(me: me(position: fix)).gpsFix, "fix 2 min ago, 7 satellites")
        let one = NodePosition(nodeNum: 1, lat: 1, lng: 2, fixTimeMs: 0, receivedAtMs: now - 12_000, satsInView: 1)
        XCTAssertEqual(make(me: me(position: one)).gpsFix, "fix 12 s ago, 1 satellite")
        let noSats = NodePosition(nodeNum: 1, lat: 1, lng: 2, fixTimeMs: now - 3_600_000)
        XCTAssertEqual(make(me: me(position: noSats)).gpsFix, "fix 1 h ago")
        XCTAssertEqual(make(me: me(position: nil)).gpsFix, "no fix")
        XCTAssertEqual(make(me: nil).gpsFix, "no fix")
    }

    func testGPSFixTextShowsNoAgeForATimelessNodeDBPosition() {
        // The handshake restamps `receivedAtMs`, so a dump copy without a node time would read "fix 0 s ago".
        for origin in [PositionOrigin.nodeInfo, .replayed] {
            let dump = NodePosition(nodeNum: 1, lat: 1, lng: 2, fixTimeMs: 0, receivedAtMs: now, satsInView: 3, origin: origin)
            XCTAssertEqual(make(me: me(position: dump)).gpsFix, "fix, 3 satellites", "\(origin)")
            let gps = NodePosition(
                nodeNum: 1, lat: 1, lng: 2, fixTimeMs: 0, receivedAtMs: now, gpsTimestampMs: now - 60_000, origin: origin)
            XCTAssertEqual(make(me: me(position: gps)).gpsFix, "fix 1 min ago", "\(origin)")
        }
    }

    func testNumbersAndLastHeard() {
        let s = make(me: me(heard: now - 12_000, hops: 0))
        XCTAssertEqual(s.channelUtilization, "12.3%")
        XCTAssertEqual(s.airUtilTx, "0.3%")
        XCTAssertEqual(s.hopsAway, 0)
        XCTAssertEqual(s.lastHeard, "12 s ago")
        XCTAssertEqual(s.nodeName, "Alpha")
        XCTAssertEqual(s.firmwareVersion, "2.7.26")
        XCTAssertEqual(make(me: me(heard: nil)).lastHeard, "never")
        let none = make(me: nil, crew: nil)
        XCTAssertNil(none.channelUtilization)
        XCTAssertNil(none.airUtilTx)
        XCTAssertEqual(none.lastHeard, "never")
        XCTAssertNil(none.crewText)
        XCTAssertEqual(make(me: nil, crew: false).crewText, "Not set up for your crew")
    }

    // MARK: CrewMemberRow

    private func node(_ num: UInt32, name: String? = nil, short: String? = nil, fix: Int64?, heard: Int64? = nil,
                      isMe: Bool = false, hops: Int? = 1) -> MeshNode {
        MeshNode(
            num: num, user: name.map { MeshUser(longName: $0, shortName: short ?? "") },
            position: fix.map { NodePosition(nodeNum: num, lat: 10 + Double(num), lng: 20, fixTimeMs: $0, receivedAtMs: $0) },
            lastHeardMs: heard, hopsAway: hops, isMe: isMe)
    }

    func testRowsKeepOnlyPositionedOthersNewestFirst() {
        let nodes = [
            node(1, name: "Old", short: "OL", fix: now - 7_200_000),
            node(2, name: "New", short: "NW", fix: now - 30_000),
            node(3, fix: nil),
            node(4, name: "Mine", fix: now - 1_000, isMe: true),
            node(5, fix: now - 3_600_000, hops: nil),
            node(0x77, fix: now - 30_000),
        ]
        let rows = CrewMemberRow.rows(
            nodes: nodes, myNodeNum: 0x77, nowMs: now, nameFor: { $0 == 5 ? "Roster Five" : nil })
        XCTAssertEqual(rows.map(\.nodeNum), [2, 5, 1])
        XCTAssertEqual(rows[0].name, "New")
        XCTAssertEqual(rows[0].shortName, "NW")
        XCTAssertEqual(rows[0].ageText, "30 s ago")
        XCTAssertEqual(rows[0].lat, 12)
        XCTAssertFalse(rows[0].isStale)
        XCTAssertEqual(rows[1].name, "Roster Five")
        XCTAssertTrue(rows[1].isStale, "exactly the stale age counts as stale")
        XCTAssertNil(rows[1].hopsAway)
        XCTAssertTrue(rows[2].isStale)
        XCTAssertEqual(rows[2].ageText, "2 h ago")
    }

    func testStaleThresholdAndFallbackNames() {
        let nodes = [node(0xAB, fix: now - 59_999), node(0xCD, fix: now - 60_000)]
        let rows = CrewMemberRow.rows(nodes: nodes, myNodeNum: nil, nowMs: now, staleAfterMs: 60_000, nameFor: { _ in nil })
        XCTAssertEqual(rows.map(\.isStale), [false, true])
        XCTAssertEqual(rows[0].name, "!000000ab")
    }
}
