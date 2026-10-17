import Foundation
import XCTest
@testable import MeshKit

/// `MeshClient.crewEpoch` (decision F40-2B-3): a host drops `.delivery`/`.connectGuard` events of
/// an older crew by their stamp, which a crew key id cannot do on A→B→A or a rejoin of A.
/// UNVERIFIED against a real node.
final class MeshClientCrewEpochTests: XCTestCase {
    private let crewA = MeshClientRig.crewA
    private let crewB = MeshClientRig.crewB

    func testEpochCountsEveryCrewChangeAndANoOpKeepsIt() async {
        let rig = MeshClientRig()
        let client = rig.client()
        var epoch = await client.crewEpoch
        XCTAssertEqual(epoch, 0)
        // Before `start` nothing changes.
        epoch = await client.setCrew(crewA)
        XCTAssertEqual(epoch, 0)

        await client.start(crew: crewA)
        epoch = await client.crewEpoch
        XCTAssertEqual(epoch, 1)
        var snapshot = await client.snapshot()
        XCTAssertEqual(snapshot.crewEpoch, 1)

        epoch = await client.setCrew(crewB)
        XCTAssertEqual(epoch, 2)
        // Back to A is a new epoch, not A's old one.
        epoch = await client.setCrew(crewA)
        XCTAssertEqual(epoch, 3)
        // The same invite again is a no-op.
        epoch = await client.setCrew(crewA)
        XCTAssertEqual(epoch, 3)
        epoch = await client.crewEpoch
        XCTAssertEqual(epoch, 3)
        snapshot = await client.snapshot()
        XCTAssertEqual(snapshot.crewEpoch, 3)

        epoch = await client.setCrew(nil)
        XCTAssertEqual(epoch, 4)
        await client.stop()
    }

    func testStartWithoutACrewStaysAtZero() async {
        let rig = MeshClientRig()
        let (client, events) = await rig.startedClient(crew: nil)
        let epoch = await client.crewEpoch
        XCTAssertEqual(epoch, 0)
        XCTAssertEqual(events.snapshotCrewEpoch, 0)
        let joined = await client.setCrew(crewA)
        XCTAssertEqual(joined, 1)
        await client.stop()
    }

    func testStopThenSetCrewReturnsTheLastEpoch() async {
        let rig = MeshClientRig()
        let (client, _) = await rig.startedClient(crew: crewA)
        let switched = await client.setCrew(crewB)
        XCTAssertEqual(switched, 2)
        await client.stop()
        // `stop()` does not reset it, and a stopped client changes nothing.
        let afterStop = await client.setCrew(crewA)
        XCTAssertEqual(afterStop, 2)
        let epoch = await client.crewEpoch
        XCTAssertEqual(epoch, 2)
        let snapshot = await client.snapshot()
        XCTAssertEqual(snapshot.crewEpoch, 2)
    }

    func testDeliveryEventsCarryTheEpochOfTheEngineThatMadeThem() async throws {
        let rig = MeshClientRig()
        let (client, events) = await rig.readyClient(crew: crewA)
        XCTAssertEqual(events.snapshotCrewEpoch, 0)
        // A host that reads its stream only later: its events stay buffered across both switches.
        let unread = await client.events()

        _ = try await client.send(text: "in A")
        let inA = await events.wait { _ in events.stampedDeliveries.contains { $0.crewEpoch == 1 } }
        XCTAssertTrue(inA)

        let toB = await client.setCrew(crewB)
        XCTAssertEqual(toB, 2)
        _ = try await client.send(text: "in B")
        let inB = await events.wait { _ in events.stampedDeliveries.contains { $0.crewEpoch == 2 } }
        XCTAssertTrue(inB)

        let backToA = await client.setCrew(crewA)
        XCTAssertEqual(backToA, 3)
        _ = try await client.send(text: "in A again")
        let inAAgain = await events.wait { _ in events.stampedDeliveries.contains { $0.crewEpoch == 3 } }
        XCTAssertTrue(inAAgain)

        // Each engine's updates carry its own epoch; none of an older one comes after a newer one.
        let stamps = events.stampedDeliveries.map(\.crewEpoch)
        XCTAssertEqual(stamps, stamps.sorted(), "stamps out of order: \(stamps)")
        XCTAssertEqual(Set(stamps), [1, 2, 3])
        let texts = events.stampedDeliveries.compactMap { item -> (String, Int)? in
            if case .record(.outbound(let message)) = item.update { return (message.text, item.crewEpoch) }
            return nil
        }
        XCTAssertEqual(texts.first { $0.0 == "in A" }?.1, 1)
        XCTAssertEqual(texts.first { $0.0 == "in B" }?.1, 2)
        XCTAssertEqual(texts.first { $0.0 == "in A again" }?.1, 3)

        // The host rule on the late reader: A's first engine's events are below the latest epoch,
        // although they are crew A's like the current ones.
        let late = SessionCollector(unread)
        let drained = await late.wait { _ in late.stampedDeliveries.contains { $0.crewEpoch == 3 } }
        XCTAssertTrue(drained)
        XCTAssertEqual(late.snapshotCrewEpoch, 1)
        var latest = max(late.snapshotCrewEpoch ?? 0, backToA)
        var kept: [Int] = []
        var dropped: [Int] = []
        for (_, stamp) in late.stampedDeliveries {
            latest = max(latest, stamp)
            if stamp < latest { dropped.append(stamp) } else { kept.append(stamp) }
        }
        XCTAssertTrue(dropped.contains(1), "the first A engine's update was not stale: \(dropped)")
        XCTAssertTrue(kept.allSatisfy { $0 == 3 }, "kept: \(kept)")
        XCTAssertFalse(kept.isEmpty)
        await client.stop()
    }

    func testConnectGuardEventsAreStampedLikeDeliveries() async {
        // A node set up for no crew: every attached guard reports it.
        let rig = MeshClientRig(scenario: .factory)
        let (client, events) = await rig.readyClient(crew: crewA)
        let first = await events.wait { _ in
            events.stampedGuardEvents.contains { $0.event == .notConfiguredForCrew && $0.crewEpoch == 1 }
        }
        XCTAssertTrue(first)

        let toB = await client.setCrew(crewB)
        XCTAssertEqual(toB, 2)
        let second = await events.wait { _ in
            events.stampedGuardEvents.contains { $0.event == .notConfiguredForCrew && $0.crewEpoch == 2 }
        }
        XCTAssertTrue(second)
        let stamps = events.stampedGuardEvents.map(\.crewEpoch)
        XCTAssertEqual(stamps, stamps.sorted(), "stamps out of order: \(stamps)")
        XCTAssertEqual(Set(stamps), [1, 2])
        await client.stop()
    }
}
