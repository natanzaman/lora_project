import Foundation
import MeshProto
import XCTest
@testable import MeshKit

/// Pins today's hand wiring of Session + executor + engine (the contract `MeshClient` takes
/// over), with primitives only. UNVERIFIED against a real node.
final class MeshClientRigTests: XCTestCase {
    private let alex = MeshClientRig.alex

    func testHandshakeAndFirstStateAreNotMissed() async {
        let rig = MeshClientRig()
        let p = await rig.primitives(crew: nil)
        let ready = await p.events.wait { items in items.contains { if case .state(.ready) = $0 { return true } else { return false } } }
        XCTAssertTrue(ready)
        XCTAssertEqual(p.events.items.first, .state(.stopped))
        XCTAssertEqual(p.events.handshakeCompletes.map(\.nodeNum), [SimulatedNode.ownNodeNum])
        // Subscribed before the start: connecting, handshaking and ready are all seen, in order.
        let states = p.events.states
        XCTAssertEqual(Array(states.prefix(4)), [.stopped, .connecting, .handshaking, .ready(myNodeNum: SimulatedNode.ownNodeNum)])
        if case .state(let first)? = p.senderEvents.items.first { XCTAssertEqual(first, .unavailable) } else {
            XCTFail("sender events did not start with the current state")
        }
        XCTAssertFalse(p.statuses.items.isEmpty)
        await p.stop()
    }

    func testAFriendTextReachesHandleInboundAndComesOutAsAnIncomingRecord() async throws {
        let rig = MeshClientRig()
        let p = await rig.primitives(crew: MeshClientRig.crewA)
        await p.events.waitForReadyEvent()
        let msgId = try XCTUnwrap(rig.node.receiveText(from: alex.nodeNum, text: "at the stage"))
        let updates = try XCTUnwrap(p.updates)
        let arrived = await updates.wait { items in
            items.contains { if case .record(.incomingText(let t)) = $0 { return t.msgId == msgId } else { return false } }
        }
        XCTAssertTrue(arrived)
        await p.stop()
    }

    func testAPhoneTextEndsDeliveredWithAutoReceipts() async throws {
        let rig = MeshClientRig()
        rig.node.autoReceipts = true
        rig.node.receiptDelayMs = 1_000
        let p = await rig.primitives(crew: MeshClientRig.crewA)
        await p.events.waitForReadyEvent()
        let engine = try XCTUnwrap(p.engine)
        let sent = try await engine.send(text: "on my way")
        let delivered = await rig.drive { await engine.message(msgId: sent.msgId)?.state == .delivered }
        XCTAssertTrue(delivered)
        await p.stop()
    }

    /// R1: stop the engine (it persists), then delete the file; a friend text still on its way
    /// must not bring the file back.
    func testLeavingTheCrewWithAFriendTextInFlightNeverRecreatesTheFile() async throws {
        let rig = MeshClientRig()
        let p = await rig.primitives(crew: MeshClientRig.crewA)
        await p.events.waitForReadyEvent()
        let engine = try XCTUnwrap(p.engine)
        _ = try await engine.send(text: "first")  // the file exists from here on
        XCTAssertTrue(rig.deliveryFileExists(MeshClientRig.crewA))

        let seen = SessionCollector(await p.session.receivedPackets())
        p.inbound?.cancel()
        _ = rig.node.receiveText(from: alex.nodeNum, text: "in flight")
        await seen.waitForCount(1)
        let late = try XCTUnwrap(seen.items.first)
        await p.executor.stopConnectGuard()
        await engine.stop()
        try FileManager.default.removeItem(at: rig.deliveryURL(MeshClientRig.crewA.crewKey.keyId))

        // The text reaches the engine only now, and receipt flushes would follow it; the stopped
        // engine writes nothing.
        await engine.handleInbound(late)
        await rig.clock.advance(byMs: 15_000)
        await rig.settle()
        XCTAssertFalse(rig.deliveryFileExists(MeshClientRig.crewA))
        await p.session.stop()
    }

    /// FR2: a second pairing of the same node gets its own `SimulatedLink` transport and handshakes again.
    func testRepairingTheSameNodeThroughSimulatedLinkHandshakesAgain() async {
        let rig = MeshClientRig()
        let first = await rig.primitives(crew: nil)
        await first.events.waitForReadyEvent()
        await first.stop()
        rig.discovery.release(id: MeshClientRig.nodeID)

        let second = await rig.primitives(crew: nil)
        let ready = await second.events.waitForReadyEvent()
        XCTAssertTrue(ready)
        XCTAssertEqual(rig.node.wantConfigNonces.count, 2)
        XCTAssertEqual(rig.discovery.transportCalls.count, 2)
        await second.stop()
    }
}
