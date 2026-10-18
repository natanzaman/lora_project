import Foundation
import MeshProto
import XCTest
@testable import MeshKit

/// `MeshClient` crews: attaching one to a live session, switching (R1 order), leaving, and the
/// stored queue while unpaired. UNVERIFIED against a real node.
final class MeshClientCrewTests: XCTestCase {
    private let nodeID = MeshClientRig.nodeID
    private let alex = MeshClientRig.alex
    private let bo = MeshClientRig.bo
    private let crewA = MeshClientRig.crewA
    private let crewB = MeshClientRig.crewB

    private func guardEvents(_ events: SessionCollector<MeshClientEvent>) -> [NodeConfigGuardEvent] {
        events.items.compactMap { if case .connectGuard(let e, _) = $0 { return e } else { return nil } }
    }

    // 5
    func testSetCrewOnAReadySessionAttachesEngineGateAndGuard() async throws {
        // A node not set up for the crew: the guard reports it, so it visibly runs.
        let rig = MeshClientRig(scenario: .factory)
        let (client, events) = await rig.readyClient(crew: nil)
        let before = await client.crewMatchHolds()
        XCTAssertNil(before)

        await client.setCrew(crewA)
        let holds = await client.crewMatchHolds()
        XCTAssertNotNil(holds)
        let guarded = await events.wait { _ in self.guardEvents(events).contains(.notConfiguredForCrew) }
        XCTAssertTrue(guarded)
        XCTAssertEqual(rig.discovery.crewChanges.last, .init(id: nodeID, crewKeyId: crewA.crewKey.keyId))

        let msgId = try XCTUnwrap(rig.node.receiveText(from: alex.nodeNum, text: "crew text"))
        let arrived = await events.wait { _ in events.incomingTexts.contains { $0.msgId == msgId } }
        XCTAssertTrue(arrived)
        let sent = try await client.send(text: "hello crew")
        XCTAssertEqual(sent.text, "hello crew")
        let queued = await client.outbound()
        XCTAssertEqual(queued.map(\.msgId), [sent.msgId])
        let stored = await rig.memoryPairing?.state
        XCTAssertEqual(stored?.crewKeyId, crewA.crewKey.keyId)
        XCTAssertEqual(stored?.crewName, "Crew A")
        await client.stop()
    }

    // 6
    func testACrewSwitchWithAFriendTextInFlightRemovesTheOldFileForGood() async throws {
        // Set up for crew B, so B's receipts and texts pass the gate after the switch.
        let rig = MeshClientRig(scenario: .configured(crewB.crewKey, blePin: SimRig.pin))
        let (client, events) = await rig.readyClient(crew: crewA)
        _ = try await client.send(text: "in crew A")
        XCTAssertTrue(rig.deliveryFileExists(crewA))

        _ = rig.node.receiveText(from: alex.nodeNum, text: "in flight")
        await client.setCrew(crewB)

        XCTAssertFalse(rig.deliveryFileExists(crewA))
        let stored = await rig.memoryPairing?.state
        XCTAssertEqual(stored?.crewKeyId, crewB.crewKey.keyId)
        XCTAssertEqual(stored?.crewName, "Crew B")
        XCTAssertEqual(stored?.pairedPeripheralId, nodeID)
        XCTAssertEqual(
            Array(rig.discovery.crewChanges.suffix(2)),
            [.init(id: nodeID, crewKeyId: nil), .init(id: nodeID, crewKeyId: crewB.crewKey.keyId)])
        let newCrew = crewB.crewKey.keyId
        await events.wait { _ in events.pairingChanges.contains { $0.crewKeyId == newCrew } }
        let switchIndex = try XCTUnwrap(events.items.lastIndex {
            if case .pairingChanged(let p, _) = $0 { return p.crewKeyId == self.crewB.crewKey.keyId } else { return false }
        })

        // Receipt flushes and late inbound of the old crew would write its file again.
        await rig.clock.advance(byMs: 15_000)
        await rig.settle(ms: 80)
        XCTAssertFalse(rig.deliveryFileExists(crewA))
        // Nothing of the old engine after the switch (the new one may drop the old crew's packet).
        let after = events.items[(switchIndex + 1)...].compactMap { event -> DeliveryUpdate? in
            if case .delivery(let u, _) = event { return u } else { return nil }
        }
        let fromOld = after.filter { if case .dropped = $0 { return false } else { return true } }
        XCTAssertTrue(fromOld.isEmpty, "old engine's updates after the switch: \(fromOld)")
        // The link stayed up.
        XCTAssertEqual(rig.node.wantConfigNonces.count, 1)
        await client.stop()
    }

    // 6
    func testTheNewEngineStartsWithTheStoredSendsReadsAndRetryLimits() async throws {
        let rig = MeshClientRig(scenario: .configured(crewB.crewKey, blePin: SimRig.pin))
        let (client, events) = await rig.readyClient(crew: crewA)
        await client.setSendsReads(false)
        await client.setRetryLimits(DeliveryRetryLimits(maxAttempts: 1))
        await client.setCrew(crewB)

        // Reads off: a text marked read before the flush goes out with a receipt only.
        let msgId = try XCTUnwrap(rig.node.receiveText(from: bo.nodeNum, text: "read me"))
        await events.wait { _ in events.incomingTexts.contains { $0.msgId == msgId } }
        let incoming = try XCTUnwrap(events.incomingTexts.first { $0.msgId == msgId })
        let marked = await client.markRead(fromNode: bo.nodeNum, msgId: msgId, receivedAtMs: incoming.receivedAtMs)
        XCTAssertTrue(marked)
        let flushed = await rig.drive(stepMs: 500, maxSteps: 40) {
            events.deliveries.contains { if case .receiptsSent = $0 { return true } else { return false } }
        }
        XCTAssertTrue(flushed)
        for case .receiptsSent(_, _, let receipts, let reads, _) in events.deliveries {
            XCTAssertEqual(receipts, [Receipt(fromNode: bo.nodeNum, msgId: msgId)])
            XCTAssertEqual(reads, [], "reads went out although the host turned them off")
        }

        // One attempt: no receipt comes, the text fails long before the default fifth attempt.
        let sent = try await client.send(text: "once only")
        let failed = await rig.drive(stepMs: 1_000, maxSteps: 120) {
            await client.outbound().first { $0.msgId == sent.msgId }?.state == .failed
        }
        XCTAssertTrue(failed)
        let record = await client.outbound().first { $0.msgId == sent.msgId }
        XCTAssertEqual(record?.attempts, 1)
        XCTAssertEqual(record?.failure, .noReceipt)
        await client.stop()
    }

    // 7
    func testSetCrewNilStopsEngineAndGuardAndRemovesTheFile() async throws {
        let rig = MeshClientRig(scenario: .factory)
        let (client, events) = await rig.readyClient(crew: crewA)
        await events.wait { _ in self.guardEvents(events).contains(.notConfiguredForCrew) }
        _ = try await client.send(text: "queued")
        XCTAssertTrue(rig.deliveryFileExists(crewA))

        await client.setCrew(nil)
        XCTAssertFalse(rig.deliveryFileExists(crewA))
        let holds = await client.crewMatchHolds()
        XCTAssertNil(holds)
        XCTAssertEqual(rig.discovery.crewChanges.last, .init(id: nodeID, crewKeyId: nil))
        do {
            _ = try await client.send(text: "no crew")
            XCTFail("send without a crew must throw")
        } catch {
            XCTAssertEqual(error as? MeshClientError, .noCrew)
        }
        // The pairing is saved off the actor (`persistPairing`): wait for the crew-less save to land.
        let store = rig.pairingStore
        let saved = await eventually { (try? await store.load()).map { $0.crewKeyId == nil } ?? false }
        XCTAssertTrue(saved, "the crew-less pairing was never saved")
        let stored = try await store.load()
        XCTAssertNil(stored?.crewKeyId)
        XCTAssertNil(stored?.crewName)
        XCTAssertEqual(stored?.pairedPeripheralId, nodeID)

        // The guard is off: a new connect checks nothing.
        let guardCount = guardEvents(events).count
        let readyCount = events.links.filter(isReadyLink).count
        await client.reconnect()
        await events.wait { _ in events.links.filter(isReadyLink).count > readyCount }
        await rig.settle(ms: 80)
        XCTAssertEqual(guardEvents(events).count, guardCount)
        XCTAssertFalse(rig.deliveryFileExists(crewA))
        await client.stop()
    }

    // 14
    func testOutboundWhileUnpairedReturnsTheCurrentCrewsStoredQueue() async throws {
        let rig = MeshClientRig(pairing: PairingState(crewName: "Crew A", crewKeyId: crewA.crewKey.keyId))
        let text = OutboundMessage(
            msgId: 42, text: "stored", sentAtMs: 1_700_000_000_000, updatedAtMs: 1_700_000_000_000,
            nonce: Data(repeating: 7, count: 12))
        let event = OutboundMessage(
            msgId: 43, payload: .event(EventMessage(sentAtMs: 1_700_000_000_000, kind: .going)),
            sentAtMs: 1_700_000_000_000, updatedAtMs: 1_700_000_000_000, nonce: Data(repeating: 8, count: 12))
        try await FileDeliveryStore(url: rig.deliveryURL(crewA.crewKey.keyId))
            .save(DeliverySnapshot(outbound: [text, event]))
        // Another crew's file is not this crew's queue.
        try await FileDeliveryStore(url: rig.deliveryURL(crewB.crewKey.keyId))
            .save(DeliverySnapshot(outbound: [OutboundMessage(msgId: 99, text: "other", sentAtMs: 1)]))

        let (client, _) = await rig.startedClient(crew: crewA)
        let session = await client.currentSession()
        XCTAssertNil(session)
        let queue = await client.outbound()
        XCTAssertEqual(queue, [text])
        let events = await client.outboundEvents()
        XCTAssertEqual(events, [event])
        await client.stop()
    }

    // F40-FR-6
    func testOutboundWhileUnpairedReportsACorruptQueueFileAsQuarantined() async throws {
        let rig = MeshClientRig(pairing: PairingState(crewName: "Crew A", crewKeyId: crewA.crewKey.keyId))
        try Data("not json".utf8).write(to: rig.deliveryURL(crewA.crewKey.keyId))
        let (client, events) = await rig.startedClient(crew: crewA)
        let queue = await client.outbound()
        XCTAssertEqual(queue, [])
        let reported = await events.wait { items in
            items.contains {
                if case .storageFailed(.deliveryQueue, .load, let code) = $0 { return code == DiagnosticCode("quarantined") }
                return false
            }
        }
        XCTAssertTrue(reported)
        await client.stop()
    }

    // F40-FR-6: reported by the read that moved the file aside, not again by every later read.
    func testACorruptQueueFileIsReportedOnceNotOnEveryRead() async throws {
        let rig = MeshClientRig(pairing: PairingState(crewName: "Crew A", crewKeyId: crewA.crewKey.keyId))
        try Data("not json".utf8).write(to: rig.deliveryURL(crewA.crewKey.keyId))
        let client = rig.client()
        let events = await client.events()
        await client.start(crew: crewA)
        for _ in 0..<3 {
            let queue = await client.outbound()
            XCTAssertEqual(queue, [])
        }
        let more = await client.outboundEvents()
        XCTAssertEqual(more, [])
        // `stop()` finishes the stream after everything emitted so far, so the count is final.
        await client.stop()
        var quarantined = 0
        for await event in events {
            if case .storageFailed(.deliveryQueue, .load, let code) = event, code == DiagnosticCode("quarantined") {
                quarantined += 1
            }
        }
        XCTAssertEqual(quarantined, 1)
    }
}
