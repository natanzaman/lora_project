import Foundation
import XCTest
@testable import MeshKit

/// `DeliveryEngine.announce` (spec 11, Roster): one untracked, unpersisted broadcast sealed with
/// the current session's node number, through the same send gate as every envelope.
final class RosterAnnounceTests: XCTestCase {
    private var me: UInt32 { DeliveryHarness.me }

    func testAnnounceWritesOneUntrackedPrivateAppBroadcastClaimingTheSessionNode() async throws {
        let h = DeliveryHarness(state: .ready(myNodeNum: DeliveryHarness.me), channel: 0)
        await h.startEngine()
        let collector = await h.collect()
        let savesBefore = await h.store.memory?.saveCount
        h.clock.jump(toMs: h.clock.nowMs() + 1_234)

        let result = await h.engine.announce(uid: "user-1", displayName: "Alex")
        let sent = await h.sender.sent
        let ids = await h.sender.ids
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(result, .sent(packetId: ids[0]))
        let packet = try XCTUnwrap(sent.first)
        XCTAssertEqual(packet.portNum, MeshKit.privateAppPort)
        XCTAssertEqual(packet.to, MeshKit.broadcastNode)
        XCTAssertEqual(packet.channel, 0)
        XCTAssertFalse(packet.wantAck)
        XCTAssertEqual(packet.hopLimit, MeshKit.defaultHopLimit)
        let opened = try h.open(packet)
        XCTAssertEqual(opened.body, .rosterAnnounce(RosterAnnounce(
            sentAtMs: h.clock.nowMs(), uid: "user-1", displayName: "Alex", nodeNum: me)))

        // Not tracked, not persisted, no update.
        await h.settle()
        let savesAfter = await h.store.memory?.saveCount
        XCTAssertEqual(savesAfter, savesBefore)
        let texts = await h.engine.outbound()
        let events = await h.engine.outboundEvents()
        XCTAssertTrue(texts.isEmpty)
        XCTAssertTrue(events.isEmpty)
        let updates = await collector.items
        XCTAssertEqual(updates, [])
        // A result for its packet is ignored, and nothing is retried.
        await h.sender.emit(.rejectedByNode(code: 3), packetId: ids[0])
        await h.settle()
        await h.advance(3_600_000)
        await h.settle()
        let total = await h.sender.sent.count
        XCTAssertEqual(total, 1)
        await h.engine.stop()
    }

    func testTheSealedNodeNumIsTheCurrentSessionsAfterTheNodeChanged() async throws {
        let h = DeliveryHarness(state: .ready(myNodeNum: DeliveryHarness.me))
        await h.startEngine()
        let other: UInt32 = 0xAAAA_0042
        await h.sender.setState(.ready(myNodeNum: other))
        let switched = await eventually {
            if case .sent = await h.engine.announce(uid: "u", displayName: "n") { return true }
            return false
        }
        XCTAssertTrue(switched)
        let all = await h.sender.sent
        let packet = try XCTUnwrap(all.last)
        // Open checks node_num == fromNode, so this only opens as `other`.
        let opened = try h.open(packet, from: other)
        guard case .rosterAnnounce(let body) = opened.body else { return XCTFail("not a roster announce") }
        XCTAssertEqual(body.nodeNum, other)
        XCTAssertThrowsError(try h.open(packet, from: me))
        await h.engine.stop()
    }

    func testNotReadyBeforeTheHandshakeAndAfterStop() async throws {
        let h = DeliveryHarness()
        await h.startEngine()
        let before = await h.engine.announce(uid: "u", displayName: "n")
        XCTAssertEqual(before, .notReady)
        // A ready(0) is not a known node number either.
        await h.sender.setState(.ready(myNodeNum: 0))
        await h.settle()
        let zero = await h.engine.announce(uid: "u", displayName: "n")
        XCTAssertEqual(zero, .notReady)
        await h.sender.setState(.ready(myNodeNum: h.me))
        let ready = await eventually {
            if case .sent = await h.engine.announce(uid: "u", displayName: "n") { return true }
            return false
        }
        XCTAssertTrue(ready)
        await h.engine.stop()
        let stopped = await h.engine.announce(uid: "u", displayName: "n")
        XCTAssertEqual(stopped, .notReady)
        let count = await h.sender.sent.count
        XCTAssertEqual(count, 1)
        let queries = await h.sender.refusalQueries
        XCTAssertEqual(queries, 1, "the gate is only asked once the node number is known")
    }

    func testTheSendGateDropsTheAnnounce() async throws {
        let h = DeliveryHarness(state: .ready(myNodeNum: DeliveryHarness.me))
        await h.startEngine()
        for refusal in [PacketSendError.notConfiguredForCrew, .nodeRestarting, .notCrewChannel] {
            await h.sender.setGate(refusal)
            let result = await h.engine.announce(uid: "u", displayName: "n")
            XCTAssertEqual(result, .gated(refusal))
        }
        await h.sender.setGate(nil)
        // A write that fails after the query passed is dropped too, not retried.
        await h.sender.setFailure(.transportFailed("gone"))
        let failed = await h.engine.announce(uid: "u", displayName: "n")
        XCTAssertEqual(failed, .gated(.transportFailed("gone")))
        await h.sender.setFailure(nil)
        await h.settle()
        await h.advance(3_600_000)
        await h.settle()
        let count = await h.sender.sent.count
        XCTAssertEqual(count, 0)
        await h.engine.stop()
    }

    /// #38: a cancelled caller is not a link problem, so it is not `.notReady`.
    func testCancellingAnAnnounceSuspendedInTheSenderIsCancelledAndWritesNothing() async throws {
        let h = DeliveryHarness(state: .ready(myNodeNum: DeliveryHarness.me))
        await h.startEngine()
        // Like a session waiting for a free node slot.
        await h.sender.setSlotWait(afterWrites: 0)
        let engine: DeliveryEngine = h.engine
        let announce = Task { await engine.announce(uid: "u", displayName: "n") }
        let waiting = await eventually { await h.sender.slotWaitCount == 1 }
        XCTAssertTrue(waiting)
        announce.cancel()
        let result = await announce.value
        XCTAssertEqual(result, .cancelled)
        await h.sender.setSlotWait(afterWrites: nil)
        await h.settle()
        let sent = await h.sender.sent
        XCTAssertTrue(sent.isEmpty)
        await h.engine.stop()
    }

    func testAnAnnounceCancelledDuringTheGateQueryIsNeitherSealedNorWritten() async throws {
        let h = DeliveryHarness(state: .ready(myNodeNum: DeliveryHarness.me))
        await h.startEngine()
        await h.sender.holdRefusalQueries(after: 0)
        let engine: DeliveryEngine = h.engine
        let announce = Task { await engine.announce(uid: "u", displayName: "n") }
        let asking = await eventually { await h.sender.heldQueryCount == 1 }
        XCTAssertTrue(asking)
        announce.cancel()
        await h.sender.releaseRefusalQueries()
        let result = await announce.value
        XCTAssertEqual(result, .cancelled)
        let sent = await h.sender.sent
        XCTAssertTrue(sent.isEmpty)
        await h.engine.stop()
    }

    func testASimulatedFriendsAnnounceClaimsItsOwnNodeAndIsSurfaced() async throws {
        let rig = await SimRig.make(.configured(SimRig.crewKey, blePin: SimRig.pin), crew: SimRig.crewKey)
        await rig.startAndWaitReady()
        let engine = DeliveryEngine(
            cipher: CrewCipher(crewKey: SimRig.crewKey), sender: rig.session, store: InMemoryDeliveryStore(),
            clock: rig.clock)
        await engine.start()
        let collector = DeliveryCollector()
        await collector.attach(await engine.updates())
        let friend = SimulatedNode.sampleFriends[1].nodeNum
        XCTAssertNotNil(rig.node.receiveRosterAnnounce(from: friend, uid: "uid-bo", name: "Bo"))
        XCTAssertNil(rig.node.receiveRosterAnnounce(from: friend, uid: "", name: "Bo"))
        let arrived = await eventually { rig.received.items.contains { $0.portNum == MeshKit.privateAppPort } }
        XCTAssertTrue(arrived)
        for packet in rig.received.items { await engine.handleInbound(packet) }
        @Sendable func rosters() async -> [RosterAnnounce] {
            await collector.items.compactMap { update -> RosterAnnounce? in
                if case .roster(let node, let announce) = update, node == friend { return announce }
                return nil
            }
        }
        let surfaced = await eventually { await !rosters().isEmpty }
        XCTAssertTrue(surfaced)
        for _ in 0..<150 { await Task.yield() }
        let rosterList = await rosters()
        XCTAssertEqual(rosterList, [RosterAnnounce(sentAtMs: rig.clock.nowMs(), uid: "uid-bo", displayName: "Bo", nodeNum: friend)])
        await engine.stop()
        await rig.stop()
    }

    func testOutOfLimitNamesAreInvalidWhateverTheLink() async throws {
        let h = DeliveryHarness()
        await h.startEngine()
        let cases: [(String, String)] = [
            ("", "n"),
            (String(repeating: "u", count: CrewCipher.maxUidBytes + 1), "n"),
            ("u", ""),
            ("u", String(repeating: "n", count: CrewCipher.maxDisplayNameBytes + 1)),
        ]
        for (uid, name) in cases {
            let result = await h.engine.announce(uid: uid, displayName: name)
            XCTAssertEqual(result, .invalid(.invalidBody), "\(uid.utf8.count)/\(name.utf8.count)")
        }
        let queries = await h.sender.refusalQueries
        XCTAssertEqual(queries, 0)
        await h.engine.stop()
    }
}
