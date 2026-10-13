import Foundation
import MeshProto
import XCTest
@testable import MeshKit

/// The simulated node through `DiagnosticMapper` and `DiagnosticFieldTracker`, as the app does it.
/// UNVERIFIED against a real node: the simulator's QueueStatus, telemetry and radio metrics are
/// scripted values (free 16 of 16, rx SNR 6.5 and RSSI -75 on friends' packets, 0 hops).
final class SimulatedNodeDiagnosticFieldsTests: XCTestCase {
    private let friend = SimulatedNode.sampleFriends[0].nodeNum

    func testARunYieldsNodeStatsTxQueueAndPacketHeardLines() async throws {
        let rig = await SimRig.make()
        await rig.startAndWaitReady()
        rig.node.setOwnTelemetry(battery: 61, voltage: 3.8, channelUtilization: 12.5, airUtilTx: 1.25)
        await sessionWaitFor { await rig.meshNode(SimulatedNode.ownNodeNum)?.channelUtilization == 12.5 }
        // A packet to the node: the firmware answers every one with a QueueStatus.
        _ = try await rig.send(port: .textMessageApp, payload: Data("hi".utf8))
        await rig.events.wait { events in events.contains { if case .queueStatus = $0 { return true } else { return false } } }
        rig.node.moveFriend(friend, to: 37.5, -122.25)
        await rig.received.wait { $0.contains { $0.from == self.friend } }
        await rig.events.wait { events in events.contains { if case .packet(let p) = $0 { return p.from == self.friend } else { return false } } }
        await rig.stop()

        var tracker = DiagnosticFieldTracker()
        var kinds: [DiagnosticKind] = []
        var tick: Int64 = 0
        for event in rig.events.items {
            tick += 5_000
            kinds += DiagnosticMapper.kinds(for: event)
            kinds += tracker.kinds(for: event, nowMs: tick)
        }
        kinds += tracker.flush(nowMs: tick + 1_000)

        let me = NodeTag(SimulatedNode.ownNodeNum)
        XCTAssertTrue(kinds.contains(.nodeStats(node: me, battery: 61, voltage: 3.8, channelUtil: 12.5, airUtilTx: 1.25)), "\(kinds)")
        XCTAssertTrue(kinds.contains(.txQueue(free: 16, maxLen: 16, lowest: nil)), "\(kinds)")
        XCTAssertTrue(kinds.contains(.packetHeard(from: NodeTag(friend), port: .position, hops: 0, snr: 6.5, rssi: -75)), "\(kinds)")
        // The node's own telemetry packet is not "heard".
        XCTAssertFalse(kinds.contains { if case .packetHeard(let from, _, _, _, _) = $0 { return from == me } else { return false } })
        // The text lines read as in the Logs viewer.
        let utc = TimeZone(secondsFromGMT: 0)!
        let heard = try XCTUnwrap(kinds.first { if case .packetHeard = $0 { return true } else { return false } })
        let line = DiagnosticFormat.line(
            DiagnosticEvent(seq: 1, wallMs: 0, monoMs: 0, launch: "0badf00d", level: heard.level, area: heard.area, kind: heard), timeZone: utc)
        XCTAssertTrue(line.contains(" link packet_heard from="), line)
    }

    /// Session reports the node DB before the handshake: with own telemetry set before the link
    /// comes up, the first `node_stats` has to come from the handshake alone.
    func testTheFirstNodeStatsComesFromTheHandshakeWithoutAnyLaterPacket() async throws {
        let rig = await SimRig.make()
        rig.node.setOwnTelemetry(battery: 47, voltage: 3.7, channelUtilization: 3.5, airUtilTx: 0.5)
        await rig.startAndWaitReady()
        await rig.events.wait { events in events.contains { if case .handshakeComplete = $0 { return true } else { return false } } }
        await rig.stop()
        var tracker = DiagnosticFieldTracker()
        var kinds: [DiagnosticKind] = []
        var tick: Int64 = 0
        for event in rig.events.items {
            // Only the handshake's own events: nothing after it feeds the tracker.
            tick += 10
            kinds += tracker.kinds(for: event, nowMs: tick)
            if case .handshakeComplete = event { break }
        }
        let me = NodeTag(SimulatedNode.ownNodeNum)
        XCTAssertEqual(kinds, [.nodeStats(node: me, battery: 47, voltage: 3.7, channelUtil: 3.5, airUtilTx: 0.5)])
    }

    func testAFullQueueShowsAsZeroFree() async throws {
        let rig = await SimRig.make()
        await rig.startAndWaitReady()
        rig.node.setNodeFull()
        _ = try await rig.send(port: .textMessageApp, payload: Data("hi".utf8))
        await rig.events.wait { events in events.contains { if case .queueStatus(0, _) = $0 { return true } else { return false } } }
        await rig.stop()
        var tracker = DiagnosticFieldTracker()
        var kinds: [DiagnosticKind] = []
        var tick: Int64 = 0
        for event in rig.events.items {
            tick += 10
            kinds += tracker.kinds(for: event, nowMs: tick)
        }
        kinds += tracker.flush(nowMs: tick + 1_000)
        XCTAssertTrue(kinds.contains { if case .txQueue(0, 16, _) = $0 { return true } else { return false } }, "\(kinds)")
    }
}
