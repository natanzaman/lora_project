import Foundation
import MeshProto
import XCTest
@testable import MeshKit

/// Texts, receipts, position requests and failures through a real `DeliveryEngine` and
/// `Session` on a `SimulatedNode`. UNVERIFIED against a real node.
final class SimulatedNodeDeliveryTests: XCTestCase {
    private let crewKey = SimRig.crewKey
    private let alex = SimulatedNode.sampleFriends[0]
    private let bo = SimulatedNode.sampleFriends[1]

    private func makeRig() async -> SimRig {
        await SimRig.make(.configured(crewKey, blePin: SimRig.pin), crew: crewKey)
    }

    private func makeEngine(_ rig: SimRig) -> DeliveryEngine {
        DeliveryEngine(
            cipher: CrewCipher(crewKey: crewKey), sender: rig.session, store: InMemoryDeliveryStore(), clock: rig.clock)
    }

    /// Feeds what the session receives to the engine, like the app does.
    private func pump(_ rig: SimRig, into engine: DeliveryEngine) -> Task<Void, Never> {
        let stream = rig.received
        let seen = SeenCounter()
        return Task {
            while !Task.isCancelled {
                let items = stream.items
                while seen.value < items.count {
                    await engine.handleInbound(items[seen.value])
                    seen.value += 1
                }
                try? await Task.sleep(nanoseconds: 1_000_000)
            }
        }
    }

    private func settled(_ engine: DeliveryEngine, _ msgId: UInt64, _ state: DeliveryState) async -> Bool {
        await eventually { await engine.message(msgId: msgId)?.state == state }
    }

    // MARK: Sending

    func testATextWithAutoReceiptsIsAckedThenDelivered() async throws {
        let rig = await makeRig()
        rig.node.autoReceipts = true
        rig.node.receiptDelayMs = 1_500
        await rig.startAndWaitReady()
        let engine = makeEngine(rig)
        await engine.start()
        let pump = pump(rig, into: engine)
        let message = try await engine.send(text: "on my way")

        // Written, acked on the mesh, but not delivered before the friends answer.
        await sessionWaitFor { rig.node.packets(port: .privateApp).count == 1 }
        await sessionWaitFor { await engine.message(msgId: message.msgId)?.state == .heardOnMesh }
        await rig.clock.waitForSleepers()
        let early = await engine.message(msgId: message.msgId)
        XCTAssertNotEqual(early?.state, .delivered)

        let delivered = await rig.drive { await engine.message(msgId: message.msgId)?.deliveredTo.count == 2 }
        XCTAssertTrue(delivered)
        let record = await engine.message(msgId: message.msgId)
        XCTAssertEqual(Set(record?.deliveredTo ?? []), Set([alex.nodeNum, bo.nodeNum]))
        // The envelope was the only thing written: one packet, no retries.
        XCTAssertEqual(rig.node.packets(port: .privateApp).count, 1)
        pump.cancel()
        await engine.stop()
        await rig.stop()
    }

    func testWithoutAutoReceiptsOnlyAnExplicitReceiptDelivers() async throws {
        let rig = await makeRig()
        await rig.startAndWaitReady()
        let engine = makeEngine(rig)
        await engine.start()
        let pump = pump(rig, into: engine)
        let message = try await engine.send(text: "hello")
        await sessionWaitFor { rig.node.packets(port: .privateApp).count == 1 }
        let early = await engine.message(msgId: message.msgId)
        XCTAssertNotEqual(early?.state, .delivered)

        rig.node.sendReceipt(from: bo.nodeNum, forMsgId: message.msgId)
        let delivered = await settled(engine, message.msgId, .delivered)
        XCTAssertTrue(delivered)
        let record = await engine.message(msgId: message.msgId)
        XCTAssertEqual(record?.deliveredTo, [bo.nodeNum])
        pump.cancel()
        await engine.stop()
        await rig.stop()
    }

    func testTheEnvelopeTheNodeGetsOpensWithTheCrewKeyUnderTheOwnNodeNumber() async throws {
        let rig = await makeRig()
        await rig.startAndWaitReady()
        let engine = makeEngine(rig)
        await engine.start()
        let message = try await engine.send(text: "readable")
        await sessionWaitFor { rig.node.packets(port: .privateApp).count == 1 }
        let packet = try XCTUnwrap(rig.node.packets(port: .privateApp).first)
        let opened = try CrewCipher(crewKey: crewKey).open(packet.decoded.payload, fromNode: SimulatedNode.ownNodeNum)
        XCTAssertEqual(opened.msgId, message.msgId)
        XCTAssertEqual(packet.channel, 0)
        await engine.stop()
        await rig.stop()
    }

    // MARK: Receiving

    func testAFriendsTextArrivesOnceEvenWhenTheEnvelopeComesTwice() async throws {
        let rig = await makeRig()
        await rig.startAndWaitReady()
        let engine = makeEngine(rig)
        let updates = SessionCollector(await engine.updates())
        await engine.start()
        let msgId = rig.node.receiveText(from: alex.nodeNum, text: "see you at camp", copies: 2)
        XCTAssertNotNil(msgId)
        await rig.received.wait { $0.filter { $0.portNum == MeshKit.privateAppPort }.count >= 2 }
        for packet in rig.received.items { await engine.handleInbound(packet) }

        await updates.wait { $0.contains { if case .record(.incomingText) = $0 { return true } else { return false } } }
        let texts = updates.items.compactMap { update -> IncomingText? in
            if case .record(.incomingText(let t)) = update { return t } else { return nil }
        }
        XCTAssertEqual(texts.count, 1, "the second copy is a duplicate")
        XCTAssertEqual(texts.first?.text, "see you at camp")
        XCTAssertEqual(texts.first?.fromNode, alex.nodeNum)
        XCTAssertEqual(texts.first?.msgId, msgId)
        await engine.stop()
        await rig.stop()
    }

    func testTheEngineReceiptsAFriendsTextThroughTheNode() async throws {
        let rig = await makeRig()
        await rig.startAndWaitReady()
        let engine = makeEngine(rig)
        await engine.start()
        let pump = pump(rig, into: engine)
        let msgId = try XCTUnwrap(rig.node.receiveText(from: alex.nodeNum, text: "ping"))
        // Receipts are batched (3 s debounce) on the engine's clock.
        await sessionWaitFor { await engine.outbound().isEmpty }
        let written = await rig.drive { rig.node.packets(port: .privateApp).count == 1 }
        XCTAssertTrue(written)
        let packet = try XCTUnwrap(rig.node.packets(port: .privateApp).first)
        let opened = try CrewCipher(crewKey: crewKey).open(packet.decoded.payload, fromNode: SimulatedNode.ownNodeNum)
        guard case .receipts(let batch) = opened.body else { return XCTFail("\(opened.body)") }
        XCTAssertEqual(batch.receipts, [Receipt(fromNode: alex.nodeNum, msgId: msgId)])
        pump.cancel()
        await engine.stop()
        await rig.stop()
    }

    func testWithoutACrewNothingCanBeSealedForAFriend() async throws {
        let rig = await SimRig.make(.factory, crew: nil)
        await rig.startAndWaitReady()
        XCTAssertNil(rig.node.receiveText(from: alex.nodeNum, text: "no crew"))
        rig.node.sendReceipt(from: alex.nodeNum, forMsgId: 1)
        XCTAssertTrue(rig.received.items.isEmpty)
        await rig.stop()
    }

    // MARK: Reads and replies (P3-17)

    func testAutoReceiptsHaveTheFirstFriendReadItLaterAndTheOthersOnlyDeliver() async throws {
        let rig = await makeRig()
        rig.node.autoReceipts = true
        rig.node.receiptDelayMs = 1_500
        rig.node.readDelayMs = 3_000
        XCTAssertEqual(SimulatedNode().readDelayMs, 8_000, "the default")
        await rig.startAndWaitReady()
        let engine = makeEngine(rig)
        await engine.start()
        let pump = pump(rig, into: engine)
        let message = try await engine.send(text: "on my way")

        // Both friends delivered at +1.5 s, and nobody has read yet.
        let delivered = await rig.drive { await engine.message(msgId: message.msgId)?.deliveredTo.count == 2 }
        XCTAssertTrue(delivered)
        let early = await engine.message(msgId: message.msgId)
        XCTAssertEqual(early?.recipients.compactMap(\.readAtMs), [])
        XCTAssertEqual(early?.recipients.compactMap(\.deliveredAtMs).count, 2)

        let read = await rig.drive { await engine.message(msgId: message.msgId)?.recipients.contains { $0.readAtMs != nil } == true }
        XCTAssertTrue(read)
        let record = await engine.message(msgId: message.msgId)
        let alexRow = try XCTUnwrap(record?.recipients.first { $0.node == alex.nodeNum })
        let boRow = try XCTUnwrap(record?.recipients.first { $0.node == bo.nodeNum })
        XCTAssertNotNil(alexRow.readAtMs, "the first friend reads it")
        XCTAssertNil(boRow.readAtMs, "the other only delivers")
        // Receipt after 1.5 s, read 3 s after that.
        XCTAssertGreaterThanOrEqual((alexRow.readAtMs ?? 0) - message.sentAtMs, 4_500)
        XCTAssertGreaterThan(alexRow.readAtMs ?? 0, alexRow.deliveredAtMs ?? .max)
        pump.cancel()
        await engine.stop()
        await rig.stop()
    }

    func testAFriendsReadEntryDeliversAndMarksTheTextRead() async throws {
        let rig = await makeRig()
        await rig.startAndWaitReady()
        let engine = makeEngine(rig)
        await engine.start()
        let pump = pump(rig, into: engine)
        let message = try await engine.send(text: "hello")
        await sessionWaitFor { rig.node.packets(port: .privateApp).count == 1 }
        rig.node.sendRead(from: bo.nodeNum, forMsgId: message.msgId)
        let done = await settled(engine, message.msgId, .delivered)
        XCTAssertTrue(done)
        let record = await engine.message(msgId: message.msgId)
        XCTAssertEqual(record?.deliveredTo, [bo.nodeNum])
        XCTAssertNotNil(record?.recipients.first?.readAtMs)
        pump.cancel()
        await engine.stop()
        await rig.stop()
    }

    func testAFriendsTextCanBeAReplyToTheRefItNames() async throws {
        let rig = await makeRig()
        await rig.startAndWaitReady()
        let engine = makeEngine(rig)
        let updates = SessionCollector(await engine.updates())
        await engine.start()
        let ref = Receipt(fromNode: SimulatedNode.ownNodeNum, msgId: 0x1234_5678_9ABC_DEF0)
        let msgId = rig.node.receiveText(from: alex.nodeNum, text: "agreed", replyTo: ref)
        XCTAssertNotNil(msgId)
        await rig.received.wait { $0.contains { $0.portNum == MeshKit.privateAppPort } }
        for packet in rig.received.items { await engine.handleInbound(packet) }
        // The collector receives updates on its own task: wait for the text before reading.
        await updates.wait { $0.contains { if case .record(.incomingText) = $0 { return true } else { return false } } }
        let texts = updates.items.compactMap { update -> IncomingText? in
            if case .record(.incomingText(let t)) = update { return t } else { return nil }
        }
        XCTAssertEqual(texts.first?.replyTo, ref)
        await engine.stop()
        await rig.stop()
    }

    func testTheScriptedReplyAnswersThePhonesFirstTextOnlyOnce() async throws {
        let rig = await makeRig()
        rig.node.replyToFirstText = "Same here"
        rig.node.replyDelayMs = 2_000
        await rig.startAndWaitReady()
        let engine = makeEngine(rig)
        let updates = SessionCollector(await engine.updates())
        await engine.start()
        let pump = pump(rig, into: engine)
        let first = try await engine.send(text: "first")
        let answered = await rig.drive {
            updates.items.contains { if case .record(.incomingText) = $0 { return true } else { return false } }
        }
        XCTAssertTrue(answered)
        let texts = updates.items.compactMap { update -> IncomingText? in
            if case .record(.incomingText(let t)) = update { return t } else { return nil }
        }
        XCTAssertEqual(texts.count, 1)
        XCTAssertEqual(texts.first?.text, "Same here")
        XCTAssertEqual(texts.first?.fromNode, alex.nodeNum, "the first friend")
        XCTAssertEqual(texts.first?.replyTo, Receipt(fromNode: SimulatedNode.ownNodeNum, msgId: first.msgId))

        // Only the first text: a second one gets no answer.
        _ = try await engine.send(text: "second")
        await sessionWaitFor { rig.node.packets(port: .privateApp).count == 2 }
        await rig.drive(stepMs: 500, maxSteps: 30) { false }  // 15 s of simulated time
        let count = updates.items.filter { if case .record(.incomingText) = $0 { return true } else { return false } }.count
        XCTAssertEqual(count, 1)
        pump.cancel()
        await engine.stop()
        await rig.stop()
    }

    // MARK: Position requests

    func testAPositionRequestIsAnsweredAfterADelayAndOncePerThreeMinutes() async throws {
        let rig = await makeRig()
        rig.node.answerPositionRequests = true
        rig.node.positionReplyDelayMs = 2_000
        await rig.startAndWaitReady()
        let request = OutgoingPacket.positionRequest(to: alex.nodeNum)

        _ = try await rig.session.send(request)
        XCTAssertEqual(rig.node.positionRepliesScheduled, 1)
        let sentAtMs = rig.clock.nowMs()
        let answered = await rig.drive(stepMs: 100) { rig.positions.items.count >= 1 }
        XCTAssertTrue(answered)
        let elapsed = rig.clock.nowMs() - sentAtMs
        XCTAssertGreaterThanOrEqual(elapsed, 2_000, "not before the delay")
        XCTAssertLessThan(elapsed, 2_500)
        let reply = try XCTUnwrap(rig.positions.items.first)
        XCTAssertEqual(reply.nodeNum, alex.nodeNum)
        XCTAssertEqual(reply.lat, try XCTUnwrap(alex.position?.lat), accuracy: 1e-6)
        let packet = try XCTUnwrap(rig.received.items.first { $0.portNum == Int(PortNum.positionApp.rawValue) })
        XCTAssertEqual(packet.to, SimulatedNode.ownNodeNum)

        // Within 3 minutes: the firmware stays silent for this friend, not for another.
        await rig.clock.advance(byMs: 100_000)
        _ = try await rig.session.send(request)
        XCTAssertEqual(rig.node.positionRepliesScheduled, 1)
        _ = try await rig.session.send(OutgoingPacket.positionRequest(to: bo.nodeNum))
        XCTAssertEqual(rig.node.positionRepliesScheduled, 2)
        // 3 minutes after the first answer it answers again.
        await rig.clock.advance(byMs: 100_000)
        _ = try await rig.session.send(request)
        XCTAssertEqual(rig.node.positionRepliesScheduled, 3)
        await rig.stop()
    }

    func testPositionRequestsAreIgnoredUnlessTheScriptIsOn() async throws {
        let rig = await makeRig()
        await rig.startAndWaitReady()
        _ = try await rig.session.send(OutgoingPacket.positionRequest(to: alex.nodeNum))
        XCTAssertEqual(rig.node.positionRepliesScheduled, 0)
        XCTAssertEqual(rig.node.packets(port: .positionApp).count, 1)
        await rig.stop()
    }

    // MARK: Failures

    func testDirectPacketsToAFriendFailWithNoChannelAfterTwoSeconds() async throws {
        let rig = await makeRig()
        rig.node.failDirectPacketsWithNoChannel(for: alex.nodeNum)
        await rig.startAndWaitReady()
        // A direct packet that asks for an ack: the session keeps watching it for a routing result.
        let id = try await rig.send(port: .privateApp, payload: Data([1, 2, 3]), to: alex.nodeNum, wantAck: true)
        await rig.senderEvents.waitForOutcome(id, .handedToNode)
        let handedAtMs = rig.clock.nowMs()
        let name = SessionProtoNames.routingError(.noChannel)
        let failed = await rig.drive(stepMs: 100) {
            rig.senderEvents.outcomes(for: id).contains(.failed(code: 6, name: name))
        }
        XCTAssertTrue(failed, "\(rig.senderEvents.outcomes(for: id))")
        let elapsed = rig.clock.nowMs() - handedAtMs
        XCTAssertGreaterThanOrEqual(elapsed, 2_000, "the NAK comes 2 s after the QueueStatus")
        XCTAssertLessThan(elapsed, 2_500)
        // Another friend is unaffected.
        let other = try await rig.send(port: .privateApp, payload: Data([1, 2, 3]), to: bo.nodeNum, wantAck: true)
        await rig.senderEvents.waitForOutcome(other, .handedToNode)
        await rig.clock.advance(byMs: 5_000)
        XCTAssertEqual(rig.senderEvents.outcomes(for: other), [.handedToNode])
        await rig.stop()
    }

    func testRejectAllAnswersEveryPacketWithTheCodeAndNothingElse() async throws {
        let rig = await makeRig()
        await rig.startAndWaitReady()
        rig.node.rejectAll(code: 3)
        let id = try await rig.send(port: .textMessageApp, payload: Data("x".utf8))
        await rig.senderEvents.waitForOutcome(id, .rejectedByNode(code: 3))
        XCTAssertEqual(rig.senderEvents.outcomes(for: id), [.rejectedByNode(code: 3)])
        rig.node.rejectAll(code: nil)
        let ok = try await rig.send(port: .textMessageApp, payload: Data("y".utf8))
        let handed = await rig.senderEvents.waitForOutcome(ok, .handedToNode)
        XCTAssertTrue(handed)
        await rig.stop()
    }

    func testANodeThatIsFullReportsNoFreeSlots() async throws {
        let rig = await makeRig()
        await rig.startAndWaitReady()
        rig.node.setNodeFull()
        let id = try await rig.send(port: .textMessageApp, payload: Data("x".utf8))
        await rig.senderEvents.waitForOutcome(id, .handedToNode)
        await sessionWaitFor { rig.events.queueStatuses.contains { $0.free == 0 } }
        XCTAssertTrue(rig.events.queueStatuses.contains { $0.free == 0 && $0.maxlen == 16 })
        rig.node.setNodeFull(false)
        await rig.stop()
    }

    func testTooLargePayloadsGetTheCeilingsOfTheRealNode() async throws {
        let node = SimulatedNode()
        func packet(size: Int, to: UInt32) -> ToRadio {
            var data = DataMessage()
            data.portnum = .privateApp
            data.payload = Data(count: size)
            var p = MeshPacket()
            p.to = to
            p.id = 77
            p.decoded = data
            var t = ToRadio()
            t.packet = p
            return t
        }
        func queueStatusRes(_ replies: [MockTransport.Reply]) -> Int32? {
            for case .fromRadio(let m) in replies { if case .queueStatus(let q)? = m.payloadVariant { return q.res } }
            return nil
        }
        // Broadcast: 231 goes, 232 is TOO_LARGE; direct: 219 goes, 220 is TOO_LARGE.
        XCTAssertEqual(queueStatusRes(node.respond(to: packet(size: 231, to: MeshKit.broadcastNode))), 0)
        let big = node.respond(to: packet(size: 232, to: MeshKit.broadcastNode))
        XCTAssertEqual(queueStatusRes(big), Int32(Routing.Error.tooLarge.rawValue))
        XCTAssertEqual(big.count, 2, "QueueStatus, then the routing TOO_LARGE")
        XCTAssertEqual(queueStatusRes(node.respond(to: packet(size: 219, to: alex.nodeNum))), 0)
        XCTAssertEqual(queueStatusRes(node.respond(to: packet(size: 220, to: alex.nodeNum))), Int32(Routing.Error.tooLarge.rawValue))
        // Above the ToRadio limit the node cannot decode it at all: no answer.
        XCTAssertTrue(node.respond(to: packet(size: 234, to: MeshKit.broadcastNode)).isEmpty)
    }
}

/// Festy #32/#35: one decision, by body type, for what the simulated friends do with an envelope
/// the phone wrote: texts and events are receipted, only texts are read and answered.
final class SimulatedFriendResponseTests: XCTestCase {
    func testTextsAreReceiptedReadAndAnsweredEventsOnlyReceiptedOthersIgnored() {
        let text = EnvelopeBody.text(TextMessage(sentAtMs: 1, text: "hi"))
        let event = EnvelopeBody.event(EventMessage(sentAtMs: 1, kind: .here, ref: "poi:stage"))
        let receipts = EnvelopeBody.receipts(ReceiptBatch(sentAtMs: 1, receipts: [Receipt(fromNode: 1, msgId: 2)]))
        let roster = EnvelopeBody.rosterAnnounce(RosterAnnounce(sentAtMs: 1, uid: "u", displayName: "n", nodeNum: 1))
        XCTAssertEqual(SimulatedNode.friendResponse(to: text), .init(receipt: true, read: true, reply: true))
        XCTAssertEqual(SimulatedNode.friendResponse(to: event), .init(receipt: true, read: false, reply: false))
        XCTAssertEqual(SimulatedNode.friendResponse(to: receipts), .init(receipt: false, read: false, reply: false))
        XCTAssertEqual(SimulatedNode.friendResponse(to: roster), .init(receipt: false, read: false, reply: false))
    }
}

final class SeenCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int {
        get { lock.withLock { count } }
        set { lock.withLock { count = newValue } }
    }
}
