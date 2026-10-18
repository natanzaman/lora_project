import Foundation
import MeshProto
import XCTest
@testable import MeshKit

/// Location policy rule 17 through `MeshClient`: the app's sessions set the node's clock on every
/// new link, next to the configuration run the app starts on connect. UNVERIFIED against a real node.
final class MeshClientRadioClockTests: XCTestCase {
    private let nodeID = MeshClientRig.nodeID
    private let crewA = MeshClientRig.crewA

    private func sessionLogs(_ events: SessionCollector<MeshClientEvent>) -> [String] {
        events.items.compactMap { if case .session(.log(let s)) = $0 { return s } else { return nil } }
    }

    /// The public init is what the app uses: its sessions set the clock.
    func testThePublicInitSetsTheClockOnConnect() async {
        let rig = MeshClientRig()
        let client = MeshClient(
            discovery: rig.discovery, storage: rig.storage, clock: rig.clock,
            config: MeshClientConfig(session: SessionConfig(heartbeatIntervalMs: 0)))
        let events = SessionCollector(await client.events())
        await client.start(crew: nil)
        await client.pair(nodeID: nodeID, name: "Node A")
        let ready = await events.waitReady()
        XCTAssertTrue(ready, "links: \(events.links)")
        let sent = await eventually { rig.node.radioClockSets.count == 1 }
        XCTAssertTrue(sent)
        XCTAssertEqual(rig.node.radioClockSets, [UInt32(rig.clock.nowMs() / 1000)])
        await client.stop()
    }

    /// A node whose settings differ: the app applies the crew's configuration on connect while the
    /// clock write goes out. Both complete, nothing fails, and the commit's reconnect sets the clock
    /// again once the restart hold is over.
    func testAConfigurationRunOnConnectAndTheClockWriteBothComplete() async throws {
        let rig = MeshClientRig(scenario: .factory)
        let (client, events) = await rig.readyClient(crew: crewA)
        let current = await client.currentExecutor()
        let executor = try XCTUnwrap(current)
        let crewKey = crewA.crewKey
        let run = Task { try await executor.apply(crewKey: crewKey, options: NodeConfigOptions(blePin: SimRig.pin)) }
        let finished = NodeConfigDoneFlag()
        Task {
            _ = await run.result
            finished.value = true
        }
        let ended = await rig.drive { finished.value }
        XCTAssertTrue(ended, "the configuration run never ended")
        let report = try await run.value

        XCTAssertTrue(report.isConfigured, "\(report)")
        XCTAssertEqual(report.commitEvidence, .answered)
        XCTAssertTrue(rig.node.settingIdsWritten.contains("channel[0].name"))
        let again = await rig.drive { rig.node.radioClockSets.count >= 2 }
        XCTAssertTrue(again, "clock sets: \(rig.node.radioClockSets)")
        XCTAssertEqual(rig.node.radioClockSets.count, 2, "once per link")
        XCTAssertFalse(sessionLogs(events).contains { $0.contains("radio clock not set") }, "\(sessionLogs(events))")
        XCTAssertTrue(events.failures.isEmpty)
        await client.stop()
    }
}
