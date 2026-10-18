import Foundation
import MeshProto
import XCTest
@testable import MeshKit

/// `MeshClient` pairing: the event order, what is saved when, failed pairings, the node table
/// (R5), reconnect and unpair. UNVERIFIED against a real node.
final class MeshClientPairingTests: XCTestCase {
    private let nodeID = MeshClientRig.nodeID
    private let alex = MeshClientRig.alex

    private func index(_ events: SessionCollector<MeshClientEvent>, _ match: (MeshClientEvent) -> Bool) -> Int? {
        events.items.firstIndex(where: match)
    }

    // 1
    func testEventsOpenWithASnapshotThenConnectingHandshakeAndReadyInOrder() async {
        let rig = MeshClientRig()
        let (client, events) = await rig.readyClient(crew: nil)
        guard case .snapshot? = events.items.first else { return XCTFail("first event is not a snapshot") }
        let connecting = index(events) { if case .link(.connecting(firstPairing: true)) = $0 { return true } else { return false } }
        let handshake = index(events) { if case .session(.handshakeComplete) = $0 { return true } else { return false } }
        let ready = index(events) { if case .link(let l) = $0 { return isReadyLink(l) } else { return false } }
        XCTAssertNotNil(connecting)
        XCTAssertNotNil(handshake)
        XCTAssertNotNil(ready)
        if let connecting, let handshake, let ready {
            XCTAssertLessThan(connecting, handshake)
            XCTAssertLessThan(handshake, ready)
        }
        // `.ready` carries the summary of the handshake that made it.
        let summary = events.sessionEvents.compactMap { if case .handshakeComplete(let s) = $0 { return s } else { return nil } }.first
        XCTAssertEqual(summary?.nodeNum, SimulatedNode.ownNodeNum)
        XCTAssertEqual(events.links.last, summary.map(MeshClientLink.ready))
        await client.stop()
    }

    // 2
    func testNothingIsSavedBeforeTheFirstHandshake() async {
        let rig = MeshClientRig()
        // Connects, never answers: the handshake stays pending.
        rig.discovery.override(id: nodeID, with: MockTransport())
        let (client, events) = await rig.startedClient(crew: nil)
        await client.pair(nodeID: nodeID, name: "Node A")
        let handshaking = await events.wait { _ in events.links.contains(.handshaking) }
        XCTAssertTrue(handshaking)
        await rig.settle()
        let saves = await rig.memoryPairing?.saveCount
        let stored = await rig.memoryPairing?.state
        XCTAssertEqual(saves, 0)
        XCTAssertNil(stored)
        XCTAssertTrue(events.pairingChanges.isEmpty)
        await client.stop()
    }

    // 2
    func testTheFirstHandshakeSavesIdNameAndNodeNumber() async {
        let rig = MeshClientRig()
        let (client, events) = await rig.readyClient(crew: nil)
        let expected = PairingState(
            pairedPeripheralId: nodeID, pairedNodeName: "Node A", pairedNodeNum: SimulatedNode.ownNodeNum)
        let saved = await eventually { await rig.memoryPairing?.state == expected }
        XCTAssertTrue(saved)
        await events.wait { _ in events.pairingChanges.last == expected }
        XCTAssertEqual(events.pairingChanges.last, expected)
        let snapshot = await client.snapshot()
        XCTAssertEqual(snapshot.pairing, expected)
        await client.stop()
    }

    // 3
    func testARefusedPairingFailsWithTheSessionErrorAndSavesNothing() async throws {
        let rig = MeshClientRig()
        rig.node.setPairingSucceeds(false)
        let (client, events) = await rig.startedClient(crew: nil)
        await client.pair(nodeID: nodeID, name: "Node A")
        // `.link(.notPaired)` follows the failure.
        let failed = await events.wait { _ in !events.failures.isEmpty && events.links.last == .notPaired }
        XCTAssertTrue(failed)
        let failure = try XCTUnwrap(events.failures.first)
        XCTAssertEqual(failure.nodeID, nodeID)
        guard case .connectFailed? = failure.error as? TransportError else {
            return XCTFail("expected the session's connect error, got \(String(describing: failure.error))")
        }
        XCTAssertEqual(failure.code, DiagnosticCode(describing: try XCTUnwrap(failure.error)))
        XCTAssertFalse(failure.handshakeTimedOut)
        XCTAssertFalse(failure.nodeNotFound)
        let session = await client.currentSession()
        XCTAssertNil(session)
        XCTAssertEqual(events.links.last, .notPaired)
        let released = await eventually { rig.discovery.releases == [self.nodeID] }
        XCTAssertTrue(released)
        let saves = await rig.memoryPairing?.saveCount
        XCTAssertEqual(saves, 0)
        // No background retry: the node is never asked again.
        let connects = rig.node.transport.connectCount
        await rig.clock.advance(byMs: 60_000)
        await rig.settle()
        XCTAssertEqual(rig.node.transport.connectCount, connects)
        await client.stop()
    }

    // 3
    func testAHandshakeTimeoutFailsThePairingWithItsCode() async throws {
        let rig = MeshClientRig()
        rig.discovery.override(id: nodeID, with: MockTransport())
        let (client, events) = await rig.startedClient(crew: nil)
        await client.pair(nodeID: nodeID, name: "Node A")
        await events.wait { _ in events.links.contains(.handshaking) }
        let failed = await rig.drive(stepMs: 1_000, maxSteps: 60) { !events.failures.isEmpty }
        XCTAssertTrue(failed)
        let failure = try XCTUnwrap(events.failures.first)
        XCTAssertTrue(failure.handshakeTimedOut)
        XCTAssertNil(failure.error)
        XCTAssertEqual(failure.code, DiagnosticCode("pairing.handshake_timeout"))
        let saves = await rig.memoryPairing?.saveCount
        XCTAssertEqual(saves, 0)
        await client.stop()
    }

    // 3
    func testANodeWithoutATransportFailsAsNotFound() async throws {
        let rig = MeshClientRig()
        let (client, events) = await rig.startedClient(crew: nil)
        await client.pair(nodeID: "gone", name: nil)
        await events.wait { _ in !events.failures.isEmpty }
        let failure = try XCTUnwrap(events.failures.first)
        XCTAssertTrue(failure.nodeNotFound)
        XCTAssertEqual(failure.nodeID, "gone")
        XCTAssertEqual(failure.code, DiagnosticCode("pairing.node_not_found"))
        let session = await client.currentSession()
        XCTAssertNil(session)
        await client.stop()
    }

    // 4 (R5)
    func testAFriendPositionIsInTheNodeTableWhenItsPositionEventIsRead() async {
        let rig = MeshClientRig()
        let (client, _) = await rig.readyClient(crew: nil)
        let stream = await client.events()
        let friend = alex.nodeNum
        let sawUpdate = NodeConfigDoneFlag()
        let tableHeld = NodeConfigDoneFlag()
        rig.node.moveFriend(friend, to: 52.25, 4.75)
        let read = await readClientEvents(stream) { event in
            if case .session(.nodeUpdated(let node)) = event, node.num == friend, node.position?.lat == 52.25 {
                sawUpdate.value = true
            }
            guard case .session(.position(let position)) = event, position.nodeNum == friend, position.lat == 52.25
            else { return false }
            let table = await client.nodes()
            tableHeld.value = table.first { $0.num == friend }?.position?.lat == 52.25
            return true
        }
        XCTAssertTrue(read)
        XCTAssertTrue(sawUpdate.value, "no .nodeUpdated before the .position")
        XCTAssertTrue(tableHeld.value, "nodes() did not hold the position when its event was read")
        let snapshotNodes = await client.snapshot().nodes
        XCTAssertEqual(snapshotNodes.map(\.num), snapshotNodes.map(\.num).sorted())
        await client.stop()
    }

    // 11
    func testReconnectKeepsTheTransportAndHandshakesAgain() async {
        let rig = MeshClientRig()
        let (client, events) = await rig.readyClient(crew: nil)
        let readyCount = events.links.filter(isReadyLink).count
        await client.reconnect()
        let again = await events.wait { _ in events.links.filter(isReadyLink).count > readyCount }
        XCTAssertTrue(again)
        XCTAssertEqual(rig.node.wantConfigNonces.count, 2)
        XCTAssertEqual(rig.discovery.transportCalls.count, 1)
        XCTAssertTrue(events.links.contains(.connecting(firstPairing: false)))
        XCTAssertTrue(events.failures.isEmpty)
        await client.stop()
    }

    // 11 (F40-FR-1)
    /// A node paired in this launch gets the 20 s first-connect bound (`firstPairing: true`); a
    /// lost-link reconnect on the same transport must not keep it (in the background iOS may never
    /// run that timer), so it stays pending while the node is out of range.
    func testAReconnectAfterPairingWaitsForTheNodeWithoutTheConnectBound() async throws {
        let rig = MeshClientRig()
        let central = FakeBLECentral()
        let meshNode = FakeMeshtasticNode(node: MockNode(), central: central)
        let ble = BLENodeDiscovery(central: central, clock: rig.clock)
        let transport = try XCTUnwrap(
            ble.transport(for: BLERig.peripheralID.description, crew: nil, firstPairing: true))
        rig.discovery.override(id: nodeID, with: transport)
        let (client, events) = await rig.readyClient(crew: nil)

        central.defaultConnect = .hang
        try XCTUnwrap(central.current).dropLink(reason: "out of range")
        let redialled = await rig.drive(stepMs: 250, maxSteps: 200) { central.hangingConnects == 1 }
        XCTAssertTrue(redialled, "the session never redialled; links: \(events.links)")
        _ = await rig.drive(stepMs: 500, maxSteps: 50) { false }
        await rig.settle()
        XCTAssertEqual(central.cancelledConnects, 0, "the reconnect gave up after the first-connect bound")
        XCTAssertEqual(central.connectCalls, 2)
        XCTAssertEqual(central.hangingConnects, 1)
        let session = await client.currentSession()
        let state = await session?.state()
        XCTAssertEqual(state, .connecting)
        guard case .reconnecting? = events.links.last else {
            return XCTFail("expected a pending reconnect, links: \(events.links)")
        }
        XCTAssertTrue(events.failures.isEmpty)
        await client.stop()
        withExtendedLifetime(meshNode) {}
    }

    // 12
    func testAfterUnpairTheOldSessionsEventsAreNotForwarded() async throws {
        let rig = MeshClientRig()
        let (client, events) = await rig.readyClient(crew: MeshClientRig.crewA)
        let current = await client.currentSession()
        let old = try XCTUnwrap(current)
        await client.unpair()
        let notPaired = await events.wait { _ in events.links.last == .notPaired }
        XCTAssertTrue(notPaired)
        await rig.settle()
        let mark = events.items.count
        let session = await client.currentSession()
        XCTAssertNil(session)
        XCTAssertEqual(rig.discovery.releases, [nodeID])
        let stored = await rig.memoryPairing?.state
        XCTAssertEqual(stored, PairingState(crewName: "Crew A", crewKeyId: MeshClientRig.crewA.crewKey.keyId))

        // The old session comes back on its own: a friend text and a dropped link on it.
        await old.start()
        await sessionWaitFor { if case .ready = await old.state() { return true } else { return false } }
        _ = rig.node.receiveText(from: alex.nodeNum, text: "late")
        rig.node.dropLink()
        await rig.settle(ms: 80)
        let leaked = events.items[mark...].filter {
            switch $0 {
            case .session, .sender, .delivery, .nodeConfig, .connectGuard, .link: return true
            default: return false
            }
        }
        XCTAssertTrue(leaked.isEmpty, "forwarded after unpair: \(leaked)")
        await old.stop()
        await client.stop()
    }
}
