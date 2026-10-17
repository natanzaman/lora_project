import Foundation
import MeshProto
import XCTest
@testable import MeshKit

/// `MeshClient` lifecycle: start with a saved node (restore or reconnect), stop during the
/// restore wait, an unreadable pairing file, calls without a crew or after stop, crew reconcile
/// at start, and the link rule. UNVERIFIED against a real node.
final class MeshClientLifecycleTests: XCTestCase {
    private let nodeID = MeshClientRig.nodeID
    private let crewA = MeshClientRig.crewA
    private let crewB = MeshClientRig.crewB

    private var savedNode: PairingState {
        PairingState(pairedPeripheralId: nodeID, pairedNodeName: "Node A", pairedNodeNum: SimulatedNode.ownNodeNum)
    }

    // 8
    func testStartWithASavedNodeUsesTheRestoredTransport() async {
        let rig = MeshClientRig(pairing: savedNode)
        rig.discovery.restore = .transport(rig.link.makeTransport())
        let (client, events) = await rig.startedClient(crew: nil)
        let ready = await events.waitReady()
        XCTAssertTrue(ready)
        XCTAssertEqual(rig.discovery.restoreCalls, [nodeID])
        XCTAssertTrue(rig.discovery.transportCalls.isEmpty)
        XCTAssertTrue(events.links.contains(.connecting(firstPairing: false)))
        await client.stop()
    }

    // 8
    func testStartWithASavedNodeAndNoRestoreReconnectsInTheBackground() async {
        let rig = MeshClientRig(pairing: savedNode)
        let (client, events) = await rig.startedClient(crew: nil)
        let ready = await events.waitReady()
        XCTAssertTrue(ready)
        XCTAssertEqual(rig.discovery.restoreCalls, [nodeID])
        XCTAssertEqual(rig.discovery.transportCalls, [.init(id: nodeID, crewKeyId: nil, firstPairing: false)])
        await client.stop()
    }

    func testAResumedPairingSurvivesALostLinkAndASavedNodeThatIsGoneStaysSaved() async throws {
        // A resumed node that fails to connect retries in the background (no `.pairingFailed`).
        let rig = MeshClientRig(pairing: savedNode)
        let (client, events) = await rig.startedClient(crew: nil)
        await events.waitReady()
        rig.node.dropLink()
        let reconnecting = await events.wait { _ in
            events.links.contains { if case .reconnecting = $0 { return true } else { return false } }
        }
        XCTAssertTrue(reconnecting)
        let back = await rig.drive { events.links.last.map(isReadyLink) ?? false }
        XCTAssertTrue(back)
        XCTAssertTrue(events.failures.isEmpty)
        await client.stop()

        // A saved node the discovery no longer knows: not found, and the pairing is kept.
        let gone = MeshClientRig(pairing: PairingState(pairedPeripheralId: "gone", pairedNodeName: "Old"))
        let (other, otherEvents) = await gone.startedClient(crew: nil)
        await otherEvents.wait { _ in !otherEvents.failures.isEmpty && otherEvents.links.last == .notPaired }
        let failure = try XCTUnwrap(otherEvents.failures.first)
        XCTAssertTrue(failure.nodeNotFound)
        XCTAssertEqual(failure.code, DiagnosticCode("pairing.node_not_found"))
        let snapshot = await other.snapshot()
        XCTAssertEqual(snapshot.pairing.pairedPeripheralId, "gone")
        XCTAssertEqual(snapshot.link, .notPaired)
        await other.stop()
    }

    // 9
    func testStopDuringTheRestoreWaitLeavesNoSessionBehind() async {
        let rig = MeshClientRig(pairing: savedNode)
        rig.discovery.restore = .suspend
        let client = rig.client()
        let starting = Task { await client.start(crew: nil) }
        let suspended = await eventually { rig.discovery.restoreIsSuspended }
        XCTAssertTrue(suspended)

        await client.stop()
        rig.discovery.resumeRestore(rig.link.makeTransport())
        await starting.value
        await rig.settle(ms: 80)
        XCTAssertEqual(rig.node.transport.connectCount, 0)
        let session = await client.currentSession()
        XCTAssertNil(session)

        await client.pair(nodeID: nodeID, name: "Node A")
        await rig.settle()
        XCTAssertTrue(rig.discovery.transportCalls.isEmpty)
        XCTAssertEqual(rig.node.transport.connectCount, 0)
    }

    // 10
    func testAPairingFileFromANewerAppIsReportedAndNeverSaved() async {
        let store = ThrowingPairingStore(error: .newerVersion(2))
        let rig = MeshClientRig(pairingStore: store)
        let (client, events) = await rig.startedClient(crew: crewA)
        let reported = await events.wait { items in
            items.contains {
                if case .storageFailed(.appState, .load, let code) = $0 { return code == DiagnosticCode("app_state.newer_version") }
                return false
            }
        }
        XCTAssertTrue(reported)
        // The client runs: it pairs and attaches the crew, but writes nothing over the file.
        await client.pair(nodeID: nodeID, name: "Node A")
        let ready = await events.waitReady()
        XCTAssertTrue(ready)
        await client.setCrew(crewB)
        await rig.settle()
        let saves = await store.saveCount
        XCTAssertEqual(saves, 0)
        await client.stop()
    }

    // 13
    func testWithoutACrewSendThrowsAndAnnounceIsNotReadyAndAfterStopSendThrowsStopped() async {
        let rig = MeshClientRig()
        let (client, _) = await rig.readyClient(crew: nil)
        do {
            _ = try await client.send(text: "nobody")
            XCTFail("send without a crew must throw")
        } catch {
            XCTAssertEqual(error as? MeshClientError, .noCrew)
        }
        do {
            _ = try await client.send(event: .going)
            XCTFail("an event without a crew must throw")
        } catch {
            XCTAssertEqual(error as? MeshClientError, .noCrew)
        }
        let announced = await client.announce(uid: "uid-1", displayName: "Ari")
        XCTAssertEqual(announced, .notReady)
        let marked = await client.markRead(fromNode: 1, msgId: 2, receivedAtMs: 3)
        XCTAssertFalse(marked)

        await client.stop()
        do {
            _ = try await client.send(text: "after stop")
            XCTFail("send after stop must throw")
        } catch {
            XCTAssertEqual(error as? MeshClientError, .stopped)
        }
        // Single use: the stream of a stopped client ends after its snapshot.
        let stream = await client.events()
        var seen: [MeshClientEvent] = []
        for await event in stream { seen.append(event) }
        XCTAssertEqual(seen.count, 1)
    }

    func testStopFinishesEveryEventStream() async {
        let rig = MeshClientRig()
        let (client, _) = await rig.readyClient(crew: crewA)
        let stream = await client.events()
        let ended = NodeConfigDoneFlag()
        let reader = Task {
            for await _ in stream {}
            ended.value = true
        }
        await client.stop()
        let finished = await eventually { ended.value }
        XCTAssertTrue(finished)
        reader.cancel()
        let session = await client.currentSession()
        XCTAssertNil(session)
        XCTAssertEqual(rig.discovery.releases, [nodeID])
    }

    func testStartWithAnotherCrewRemovesTheOldCrewsFileAndSavesTheMirror() async throws {
        let rig = MeshClientRig(pairing: PairingState(crewName: "Crew A", crewKeyId: crewA.crewKey.keyId))
        try await FileDeliveryStore(url: rig.deliveryURL(crewA.crewKey.keyId)).save(DeliverySnapshot())
        let (client, events) = await rig.startedClient(crew: crewB)
        XCTAssertFalse(rig.deliveryFileExists(crewA))
        let expected = PairingState(crewName: "Crew B", crewKeyId: crewB.crewKey.keyId)
        // `.link(.notPaired)` is the last thing start emits.
        await events.wait { _ in events.links.last == .notPaired }
        XCTAssertEqual(events.pairingChanges.last, expected)
        let saved = await eventually { await rig.memoryPairing?.state == expected }
        XCTAssertTrue(saved)
        XCTAssertEqual(events.links.last, .notPaired)
        await client.stop()
    }

    func testStartWithoutACrewWhileTheMirrorNamesOneReportsTheKeyLost() async {
        let mirror = PairingState(crewName: "Crew A", crewKeyId: crewA.crewKey.keyId)
        let rig = MeshClientRig(pairing: mirror)
        let (client, events) = await rig.startedClient(crew: nil)
        let lost = await events.wait { items in
            items.contains { if case .crewKeyLost(crewName: "Crew A") = $0 { return true } else { return false } }
        }
        XCTAssertTrue(lost)
        let snapshot = await client.snapshot()
        XCTAssertTrue(snapshot.crewKeyLost)
        XCTAssertEqual(snapshot.pairing, mirror)
        let saves = await rig.memoryPairing?.saveCount
        XCTAssertEqual(saves, 0)
        await client.stop()
    }

    // 15
    func testLinkDeriveTable() {
        let me = MyNodeSummary(nodeNum: 7, firmwareVersion: "2.7.26")
        typealias Row = (state: SessionState, down: Int64?, expected: MeshClientLink)
        let rows: [Row] = [
            (.stopped, nil, .notPaired),
            (.stopped, 5, .notPaired),
            (.connecting, nil, .connecting(firstPairing: true)),
            (.connecting, 5, .reconnecting(attempt: 3)),
            (.handshaking, nil, .handshaking),
            (.handshaking, 5, .reconnecting(attempt: 3)),
            (.ready(myNodeNum: 7), nil, .ready(me)),
            (.ready(myNodeNum: 7), 5, .ready(me)),
            (.waitingToReconnect(attempt: 2), nil, .reconnecting(attempt: 2)),
            (.waitingToReconnect(attempt: 2), 5, .reconnecting(attempt: 2)),
            (.waitingToReconnect(attempt: 0), 5, .reconnecting(attempt: 1)),
        ]
        for row in rows {
            XCTAssertEqual(
                MeshClientLink.derive(
                    state: row.state, linkDownSinceMs: row.down, lastAttempt: 3, firstPairing: true, myNode: me),
                row.expected, "state \(row.state), down \(String(describing: row.down))")
        }
        XCTAssertEqual(
            MeshClientLink.derive(state: .connecting, linkDownSinceMs: nil, lastAttempt: 1), .connecting(firstPairing: false))
        // A summary of another node is not this ready's.
        XCTAssertEqual(
            MeshClientLink.derive(state: .ready(myNodeNum: 9), linkDownSinceMs: nil, lastAttempt: 1, myNode: me),
            .ready(MyNodeSummary(nodeNum: 9)))
    }
}
