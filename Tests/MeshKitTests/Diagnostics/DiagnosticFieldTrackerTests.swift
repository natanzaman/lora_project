import Foundation
import XCTest
@testable import MeshKit

final class DiagnosticFieldTrackerTests: XCTestCase {
    private let me: UInt32 = 0x51A0_00FE
    private let friend: UInt32 = 0x51A0_1001

    private func ready(_ node: UInt32? = nil) -> DiagnosticFieldTracker {
        var tracker = DiagnosticFieldTracker()
        _ = tracker.kinds(for: .handshakeComplete(MyNodeSummary(nodeNum: node ?? me)), nowMs: 0)
        return tracker
    }

    private func mine(
        _ battery: Int? = 80, voltage: Float? = 3.9, ch: Float? = 5, air: Float? = 1, num: UInt32? = nil
    ) -> SessionEvent {
        .nodeUpdated(MeshNode(
            num: num ?? me, batteryLevel: battery, voltage: voltage, channelUtilization: ch, airUtilTx: air, isMe: true))
    }

    // MARK: nodeStats

    func testNodeStatsLogsTheFirstValuesOfMyNodeOnly() {
        var tracker = ready()
        XCTAssertEqual(tracker.kinds(for: mine(), nowMs: 1_000),
                       [.nodeStats(node: NodeTag(me), battery: 80, voltage: 3.9, channelUtil: 5, airUtilTx: 1)])
        // Same values again: nothing, however long after.
        XCTAssertTrue(tracker.kinds(for: mine(), nowMs: 500_000).isEmpty)
    }

    func testNodeStatsForAnotherNodeGivesNothing() {
        var tracker = ready()
        XCTAssertTrue(tracker.kinds(for: mine(num: friend), nowMs: 1_000).isEmpty)
        XCTAssertTrue(tracker.kinds(for: .nodesReloaded([MeshNode(num: friend, batteryLevel: 50)]), nowMs: 2_000).isEmpty)
    }

    func testNodeStatsNeedsAHandshakeAndSkipsAnEmptyRow() {
        var cold = DiagnosticFieldTracker()
        XCTAssertTrue(cold.kinds(for: mine(), nowMs: 0).isEmpty)
        var tracker = ready()
        XCTAssertTrue(tracker.kinds(for: mine(nil, voltage: nil, ch: nil, air: nil), nowMs: 0).isEmpty)
    }

    func testNodeStatsChangeInsideAMinuteWaitsForTheMark() {
        var tracker = ready()
        XCTAssertEqual(tracker.kinds(for: mine(80), nowMs: 0).count, 1)
        XCTAssertTrue(tracker.kinds(for: mine(79), nowMs: 30_000).isEmpty)
        XCTAssertTrue(tracker.kinds(for: mine(78), nowMs: 59_999).isEmpty)
        // At the mark the newest values come out, not the first change.
        XCTAssertEqual(tracker.kinds(for: mine(78), nowMs: 60_000),
                       [.nodeStats(node: NodeTag(me), battery: 78, voltage: 3.9, channelUtil: 5, airUtilTx: 1)])
        // The minute restarts from the line just logged.
        XCTAssertTrue(tracker.kinds(for: mine(77), nowMs: 119_999).isEmpty)
        XCTAssertEqual(tracker.kinds(for: mine(77), nowMs: 120_000).count, 1)
    }

    func testEachOfTheFourValuesCountsAsAChange() {
        var tracker = ready()
        _ = tracker.kinds(for: mine(), nowMs: 0)
        var t = Int64(0)
        for event in [mine(81), mine(81, voltage: 3.8), mine(81, voltage: 3.8, ch: 6), mine(81, voltage: 3.8, ch: 6, air: 2)] {
            t += 60_000
            XCTAssertEqual(tracker.kinds(for: event, nowMs: t).count, 1)
        }
    }

    /// Session's real order on a handshake: the reloaded node DB, a position, then `handshakeComplete`.
    func testNodeStatsReadsMyRowOfTheReloadedNodeDBAtTheHandshake() {
        var tracker = DiagnosticFieldTracker()
        let nodes = [MeshNode(num: friend, batteryLevel: 10), MeshNode(num: me, batteryLevel: 55, voltage: 3.7, isMe: true)]
        XCTAssertTrue(tracker.kinds(for: .nodesReloaded(nodes), nowMs: 0).isEmpty)
        XCTAssertTrue(tracker.kinds(for: .position(NodePosition(nodeNum: me, lat: 1, lng: 2)), nowMs: 0).isEmpty)
        XCTAssertEqual(tracker.kinds(for: .handshakeComplete(MyNodeSummary(nodeNum: me)), nowMs: 0),
                       [.nodeStats(node: NodeTag(me), battery: 55, voltage: 3.7, channelUtil: nil, airUtilTx: nil)])
        // The kept rows were dropped: another handshake alone gives nothing.
        XCTAssertTrue(tracker.kinds(for: .handshakeComplete(MyNodeSummary(nodeNum: me)), nowMs: 1).isEmpty)
    }

    func testAHandshakeWithAnotherNodeReadsThatNodesReloadedRow() {
        var tracker = ready()
        _ = tracker.kinds(for: mine(), nowMs: 0)
        let other: UInt32 = 0x51A0_00AA
        let nodes = [MeshNode(num: me, batteryLevel: 80, voltage: 3.9, channelUtilization: 5, airUtilTx: 1), MeshNode(num: other, batteryLevel: 40)]
        _ = tracker.kinds(for: .nodesReloaded(nodes), nowMs: 100)
        XCTAssertEqual(tracker.kinds(for: .handshakeComplete(MyNodeSummary(nodeNum: other)), nowMs: 100),
                       [.nodeStats(node: NodeTag(other), battery: 40, voltage: nil, channelUtil: nil, airUtilTx: nil)])
    }

    func testNonFiniteValuesAreLeftOutSoTheLineStillEncodes() throws {
        var tracker = ready()
        let kinds = tracker.kinds(for: mine(80, voltage: .nan, ch: .infinity, air: -.infinity), nowMs: 0)
        XCTAssertEqual(kinds, [.nodeStats(node: NodeTag(me), battery: 80, voltage: nil, channelUtil: nil, airUtilTx: nil)])
        let event = DiagnosticEvent(seq: 1, wallMs: 0, monoMs: 0, launch: "0badf00d", level: kinds[0].level, area: kinds[0].area, kind: kinds[0])
        XCTAssertNoThrow(try JSONEncoder().encode(event))
        let packet = ReceivedPacket(from: friend, portNum: 1, rxSnr: .nan, rxRssi: -90)
        let heard = tracker.kinds(for: .packet(packet), nowMs: 0)
        XCTAssertEqual(heard, [.packetHeard(from: NodeTag(friend), port: .text, hops: nil, snr: nil, rssi: -90)])
    }

    func testForcedFlushEmitsAHeldQueueLineInsideTheSecond() {
        var tracker = DiagnosticFieldTracker()
        _ = tracker.kinds(for: queue(16), nowMs: 0)
        _ = tracker.kinds(for: queue(9), nowMs: 100)
        XCTAssertTrue(tracker.flush(nowMs: 200).isEmpty)
        XCTAssertEqual(tracker.flush(nowMs: 200, force: true), [.txQueue(free: 9, maxLen: 16, lowest: nil)])
        XCTAssertFalse(tracker.hasPendingQueue)
        XCTAssertTrue(tracker.flush(nowMs: 300, force: true).isEmpty)
    }

    func testANewHandshakeWithAnotherNodeNumberResetsTheStats() {
        var tracker = ready()
        XCTAssertEqual(tracker.kinds(for: mine(), nowMs: 0).count, 1)
        // The same node again: the last logged values and time are kept.
        _ = tracker.kinds(for: .handshakeComplete(MyNodeSummary(nodeNum: me)), nowMs: 10_000)
        XCTAssertTrue(tracker.kinds(for: mine(), nowMs: 10_000).isEmpty)
        // Another node: its first values log at once, and the old node no longer counts.
        let other: UInt32 = 0x51A0_00AA
        _ = tracker.kinds(for: .handshakeComplete(MyNodeSummary(nodeNum: other)), nowMs: 20_000)
        XCTAssertTrue(tracker.kinds(for: mine(), nowMs: 20_001).isEmpty)
        XCTAssertEqual(tracker.kinds(for: mine(80, num: other), nowMs: 20_002),
                       [.nodeStats(node: NodeTag(other), battery: 80, voltage: 3.9, channelUtil: 5, airUtilTx: 1)])
    }

    // MARK: txQueue

    private func queue(_ free: Int, max: Int = 16) -> SessionEvent { .queueStatus(free: free, maxlen: max) }

    func testTxQueueLogsAFirstValueAndOnlyChanges() {
        var tracker = DiagnosticFieldTracker()
        XCTAssertEqual(tracker.kinds(for: queue(16), nowMs: 0), [.txQueue(free: 16, maxLen: 16, lowest: nil)])
        XCTAssertTrue(tracker.kinds(for: queue(16), nowMs: 5_000).isEmpty)
        XCTAssertFalse(tracker.hasPendingQueue)
        XCTAssertEqual(tracker.kinds(for: queue(15), nowMs: 6_000), [.txQueue(free: 15, maxLen: 16, lowest: nil)])
    }

    func testTxQueueHoldsChangesInsideASecondAndReportsTheLowestOnTheNextLine() {
        var tracker = DiagnosticFieldTracker()
        _ = tracker.kinds(for: queue(16), nowMs: 0)
        XCTAssertTrue(tracker.kinds(for: queue(12), nowMs: 100).isEmpty)
        XCTAssertTrue(tracker.hasPendingQueue)
        XCTAssertTrue(tracker.kinds(for: queue(8), nowMs: 400).isEmpty)
        XCTAssertTrue(tracker.kinds(for: queue(14, max: 20), nowMs: 999).isEmpty)
        XCTAssertTrue(tracker.flush(nowMs: 999).isEmpty)
        XCTAssertTrue(tracker.hasPendingQueue)
        // The next status after the second: its own free, the lowest seen on the way.
        XCTAssertEqual(tracker.kinds(for: queue(15), nowMs: 1_000), [.txQueue(free: 15, maxLen: 16, lowest: 8)])
        XCTAssertFalse(tracker.hasPendingQueue)
        // The lowest was reset by that line.
        XCTAssertEqual(tracker.kinds(for: queue(16), nowMs: 2_000), [.txQueue(free: 16, maxLen: 16, lowest: nil)])
    }

    func testFlushEmitsTheHeldNewestValuesAtTheSecond() {
        var tracker = DiagnosticFieldTracker()
        _ = tracker.kinds(for: queue(16), nowMs: 0)
        _ = tracker.kinds(for: queue(3), nowMs: 200)
        _ = tracker.kinds(for: queue(10, max: 18), nowMs: 300)
        XCTAssertEqual(tracker.flush(nowMs: 1_000), [.txQueue(free: 10, maxLen: 18, lowest: 3)])
        XCTAssertFalse(tracker.hasPendingQueue)
        XCTAssertTrue(tracker.flush(nowMs: 9_000).isEmpty)
    }

    func testTxQueueLowestIsNilWhenTheNewestIsTheLowest() {
        var tracker = DiagnosticFieldTracker()
        _ = tracker.kinds(for: queue(16), nowMs: 0)
        _ = tracker.kinds(for: queue(12), nowMs: 100)
        XCTAssertEqual(tracker.kinds(for: queue(5), nowMs: 1_500), [.txQueue(free: 5, maxLen: 16, lowest: nil)])
    }

    func testADipThatRecoveredToTheLoggedValueStillGetsALine() {
        var tracker = DiagnosticFieldTracker()
        _ = tracker.kinds(for: queue(16), nowMs: 0)
        XCTAssertTrue(tracker.kinds(for: queue(4), nowMs: 100).isEmpty)
        XCTAssertTrue(tracker.kinds(for: queue(16), nowMs: 200).isEmpty)
        XCTAssertTrue(tracker.hasPendingQueue)
        XCTAssertEqual(tracker.flush(nowMs: 1_000), [.txQueue(free: 16, maxLen: 16, lowest: 4)])
    }

    func testTxQueueFlushWithNothingHeldIsEmpty() {
        var tracker = DiagnosticFieldTracker()
        XCTAssertTrue(tracker.flush(nowMs: 10_000).isEmpty)
        XCTAssertFalse(tracker.hasPendingQueue)
    }

    // MARK: packetHeard

    func testPacketHeardCarriesPortHopsAndRadioMetrics() {
        var tracker = ready()
        let packet = ReceivedPacket(
            from: friend, portNum: MeshKit.privateAppPort, hopLimit: 2, hopStart: 3, rxSnr: -4.5, rxRssi: -101)
        XCTAssertEqual(tracker.kinds(for: .packet(packet), nowMs: 0),
                       [.packetHeard(from: NodeTag(friend), port: .crew, hops: 1, snr: -4.5, rssi: -101)])
        // No rate limit: the same packet again is another line.
        XCTAssertEqual(tracker.kinds(for: .packet(packet), nowMs: 1).count, 1)
    }

    func testPacketHeardLeavesOutMissingMetricsAndHops() {
        var tracker = ready()
        let packet = ReceivedPacket(from: friend, portNum: 1)
        XCTAssertEqual(tracker.kinds(for: .packet(packet), nowMs: 0),
                       [.packetHeard(from: NodeTag(friend), port: .text, hops: nil, snr: nil, rssi: nil)])
        // One of the two zero is still a measurement.
        let rssiOnly = ReceivedPacket(from: friend, portNum: 3, rxSnr: 0, rxRssi: -90)
        XCTAssertEqual(tracker.kinds(for: .packet(rssiOnly), nowMs: 0),
                       [.packetHeard(from: NodeTag(friend), port: .position, hops: nil, snr: 0, rssi: -90)])
    }

    func testPacketHeardSkipsMyOwnPackets() {
        var tracker = ready()
        XCTAssertTrue(tracker.kinds(for: .packet(ReceivedPacket(from: me, rxSnr: 5, rxRssi: -80)), nowMs: 0).isEmpty)
        XCTAssertTrue(tracker.kinds(for: .packet(ReceivedPacket(from: friend, rxSnr: 5, rxRssi: -80, isFromMe: true)), nowMs: 0).isEmpty)
    }

    func testPortNumbersMapToPortNames() {
        XCTAssertEqual(DiagnosticFieldTracker.port(MeshKit.privateAppPort), .crew)
        XCTAssertEqual(DiagnosticFieldTracker.port(1), .text)
        XCTAssertEqual(DiagnosticFieldTracker.port(3), .position)
        XCTAssertEqual(DiagnosticFieldTracker.port(4), .nodeinfo)
        XCTAssertEqual(DiagnosticFieldTracker.port(67), .telemetry)
        XCTAssertEqual(DiagnosticFieldTracker.port(5), .other)
        XCTAssertEqual(DiagnosticFieldTracker.port(-1), .other)
    }

    func testOtherEventsGiveNothing() {
        var tracker = ready()
        XCTAssertTrue(tracker.kinds(for: .state(.ready(myNodeNum: 1)), nowMs: 0).isEmpty)
        XCTAssertTrue(tracker.kinds(for: .log("x"), nowMs: 0).isEmpty)
        XCTAssertTrue(tracker.kinds(for: .position(NodePosition(nodeNum: friend, lat: 1, lng: 2)), nowMs: 0).isEmpty)
    }

    // MARK: phoneBattery

    func testPhoneBatteryLogsTheFirstValueThenLevelChangesAtMostEvery300Seconds() {
        var tracker = DiagnosticFieldTracker()
        XCTAssertEqual(tracker.phoneBattery(level: 90, charging: false, nowMs: 0), [.phoneBattery(level: 90, charging: false)])
        XCTAssertTrue(tracker.phoneBattery(level: 90, charging: false, nowMs: 400_000).isEmpty)
        XCTAssertTrue(tracker.phoneBattery(level: 89, charging: false, nowMs: 299_999).isEmpty)
        XCTAssertEqual(tracker.phoneBattery(level: 89, charging: false, nowMs: 300_000), [.phoneBattery(level: 89, charging: false)])
        XCTAssertTrue(tracker.phoneBattery(level: 88, charging: false, nowMs: 599_999).isEmpty)
        XCTAssertEqual(tracker.phoneBattery(level: 88, charging: false, nowMs: 600_000).count, 1)
    }

    func testPhoneBatteryChargingChangeLogsAtOnceWithinTheInterval() {
        var tracker = DiagnosticFieldTracker()
        _ = tracker.phoneBattery(level: 50, charging: false, nowMs: 0)
        XCTAssertEqual(tracker.phoneBattery(level: 50, charging: true, nowMs: 10), [.phoneBattery(level: 50, charging: true)])
        XCTAssertEqual(tracker.phoneBattery(level: 51, charging: true, nowMs: 20_000).count, 0)
        XCTAssertEqual(tracker.phoneBattery(level: 51, charging: false, nowMs: 20_001), [.phoneBattery(level: 51, charging: false)])
    }

    func testPhoneBatteryIgnoresALevelOutsideZeroToHundred() {
        var tracker = DiagnosticFieldTracker()
        XCTAssertTrue(tracker.phoneBattery(level: -1, charging: false, nowMs: 0).isEmpty)
        XCTAssertTrue(tracker.phoneBattery(level: 101, charging: true, nowMs: 0).isEmpty)
        // They did not count as the first value.
        XCTAssertEqual(tracker.phoneBattery(level: 0, charging: false, nowMs: 1), [.phoneBattery(level: 0, charging: false)])
        XCTAssertEqual(tracker.phoneBattery(level: 100, charging: false, nowMs: 300_001).count, 1)
    }
}
