import XCTest
import MeshProto
@testable import MeshKit

/// The Draft 4 size contract end to end (spec 6): the largest valid text seals to
/// 212 bytes and the Session writes it whichever way it is sent; one byte more is
/// refused before anything is sealed.
final class PayloadLimitTests: XCTestCase {
    private let cipher = CrewCipher(crewKey: testCrewKey())
    /// Largest legal timestamp: the 6-byte varint of the worst case.
    private let maxSentAt: Int64 = (1 << 42) - 1

    private let maxTexts = [
        String(repeating: "a", count: 160),
        String(repeating: "\u{00E9}", count: 80),
        String(repeating: "\u{20AC}", count: 53) + "a",
        String(repeating: "\u{1F600}", count: 40),
    ]

    private func payloadOf(_ packet: MeshPacket) -> Data {
        if case .decoded(let d)? = packet.payloadVariant { return d.payload }
        return Data()
    }

    func testMaxTextSealsTo212AndIsWrittenAsBroadcastAndDirect() async throws {
        let rig = await SessionRig.make()
        await rig.startAndWaitReady()
        var expected: [Data] = []
        for text in maxTexts {
            XCTAssertEqual(text.utf8.count, CrewCipher.maxTextBytes)
            let envelope = try cipher.seal(.text(TextMessage(sentAtMs: maxSentAt, text: text)), fromNode: rig.ownNum)
            XCTAssertEqual(envelope.count, 212)
            for to in [MeshKit.broadcastNode, UInt32(0x77)] {
                _ = try await rig.session.send(OutgoingPacket(payload: envelope, to: to, wantAck: true))
                expected.append(envelope)
            }
        }
        let written = rig.sentPackets
        XCTAssertEqual(written.map(payloadOf), expected)
        XCTAssertEqual(written.map(\.to), Array(repeating: [MeshKit.broadcastNode, 0x77], count: maxTexts.count).flatMap { $0 })
        await rig.stop()
    }

    func testOneByteOverTheCapIsRefusedByTheEngineAndBySeal() async throws {
        let h = DeliveryHarness(state: .ready(myNodeNum: DeliveryHarness.me))
        await h.startEngine()
        for text in maxTexts.map({ $0 + "a" }) {
            XCTAssertEqual(text.utf8.count, 161)
            do {
                _ = try await h.engine.send(text: text)
                XCTFail("expected invalidText")
            } catch {
                XCTAssertEqual(error as? DeliveryError, .invalidText(.invalidBody))
            }
            XCTAssertThrowsError(try cipher.seal(.text(TextMessage(sentAtMs: 1, text: text)), fromNode: 1)) {
                XCTAssertEqual($0 as? EnvelopeError, .invalidBody)
            }
        }
        let queued = await h.engine.outbound()
        XCTAssertTrue(queued.isEmpty)
        await h.settle()
        let sent = await h.sender.sent.count
        XCTAssertEqual(sent, 0)
        await h.engine.stop()
    }

    /// A node with a smaller ceiling than spec 6.1 answers TOO_LARGE: the text fails
    /// after one write instead of retrying for 10 minutes (spec 11).
    func testEngineOverSessionFailsTooLargeOnASmallerNode() async throws {
        for routingFirst in [false, true] {
            let rig = await SessionRig.make()
            rig.node.useCrew(cipher.crewKey)
            rig.node.broadcastPayloadLimit = 200
            rig.node.tooLargeRoutingFirst = routingFirst
            await rig.startAndWaitReady()
            let engine = DeliveryEngine(
                cipher: cipher, sender: rig.session, store: InMemoryDeliveryStore(), clock: rig.clock)
            await engine.start()
            let m = try await engine.send(text: String(repeating: "a", count: 160))
            let failed = await eventually {
                let r = await engine.message(msgId: m.msgId)
                return r?.state == .failed && r?.failure == .tooLarge
            }
            XCTAssertTrue(failed, "routingFirst \(routingFirst)")
            await rig.advance(13 * 3_600_000)
            await rig.settle(ms: 50)
            XCTAssertEqual(rig.sentPackets.filter { $0.to == MeshKit.broadcastNode }.count, 1, "routingFirst \(routingFirst)")
            let record = await engine.message(msgId: m.msgId)
            XCTAssertEqual(record?.attempts, 1)
            XCTAssertEqual(record?.rejectCount, 0, "QueueStatus res 7 is not a refusal")
            XCTAssertEqual(record?.failure, .tooLarge)
            await engine.stop()
            await rig.stop()
        }
    }

    /// A written `Receipts` envelope is never retried, also when the node answers res 7.
    func testReceiptsTheNodeFindsTooLargeAreNotRetried() async throws {
        let rig = await SessionRig.make()
        rig.node.useCrew(cipher.crewKey)
        rig.node.broadcastPayloadLimit = 50
        await rig.startAndWaitReady()
        let store = InMemoryDeliveryStore()
        let engine = DeliveryEngine(cipher: cipher, sender: rig.session, store: store, clock: rig.clock)
        await engine.start()
        let text = try cipher.seal(
            .text(TextMessage(sentAtMs: rig.clock.nowMs(), text: "hi")), fromNode: Fixtures.friendNodeNum)
        await engine.handleInbound(ReceivedPacket(from: Fixtures.friendNodeNum, payload: text))
        await rig.advance(3_000)
        await sessionAssertTrue(await eventually { rig.sentPackets.count == 1 })
        let receipt = try XCTUnwrap(rig.sentPackets.first)
        XCTAssertGreaterThan(payloadOf(receipt).count, 50)
        await sessionAssertTrue(await rig.senderEvents.waitForOutcome(receipt.id, .tooLarge))
        await rig.advance(3_600_000)
        await rig.settle(ms: 50)
        XCTAssertEqual(rig.sentPackets.count, 1)
        let pending = await store.snapshot?.pendingReceipts
        XCTAssertEqual(pending, [])
        await engine.stop()
        await rig.stop()
    }

    /// The largest valid event (spec 6.2) seals to 152 bytes and the Session writes it both ways.
    func testMaxEventSealsTo152AndIsWrittenAsBroadcastAndDirect() async throws {
        let rig = await SessionRig.make()
        await rig.startAndWaitReady()
        let ref = String(repeating: "r", count: CrewCipher.maxRefBytes)
        let envelope = try cipher.seal(
            .event(EventMessage(sentAtMs: maxSentAt, kind: .message, ref: ref, code: CrewCipher.maxPremadeCode)), fromNode: rig.ownNum)
        XCTAssertEqual(envelope.count, 152)
        XCTAssertEqual(envelope[3], 4, "type 4 in the frame")
        for to in [MeshKit.broadcastNode, UInt32(0x77)] {
            _ = try await rig.session.send(OutgoingPacket(payload: envelope, to: to, wantAck: true))
        }
        XCTAssertEqual(rig.sentPackets.map(payloadOf), [envelope, envelope])
        XCTAssertEqual(rig.sentPackets.map(\.to), [MeshKit.broadcastNode, 0x77])
        await rig.stop()
        // One byte over the ref cap is refused before anything is sealed.
        XCTAssertThrowsError(try cipher.seal(.event(EventMessage(sentAtMs: 1, kind: .message, ref: ref + "r", code: 1)), fromNode: 1)) {
            XCTAssertEqual($0 as? EnvelopeError, .invalidBody)
        }
    }

    func testMaxReplySealsTo212AndTheEngineCapsItAt144() async throws {
        let rig = await SessionRig.make()
        await rig.startAndWaitReady()
        let ref = Receipt(fromNode: 0xFFFF_FFF0, msgId: UInt64.max - 1)
        let envelope = try cipher.seal(
            .text(TextMessage(sentAtMs: maxSentAt, text: String(repeating: "a", count: 144), replyTo: ref)), fromNode: rig.ownNum)
        XCTAssertEqual(envelope.count, 212)
        for to in [MeshKit.broadcastNode, UInt32(0x77)] {
            _ = try await rig.session.send(OutgoingPacket(payload: envelope, to: to, wantAck: true))
        }
        XCTAssertEqual(rig.sentPackets.map(payloadOf), [envelope, envelope])
        await rig.stop()

        let h = DeliveryHarness(state: .ready(myNodeNum: DeliveryHarness.me))
        await h.startEngine()
        do {
            _ = try await h.engine.send(text: String(repeating: "a", count: 145), replyTo: ref)
            XCTFail("expected invalidText")
        } catch {
            XCTAssertEqual(error as? DeliveryError, .invalidText(.invalidBody))
        }
        // 145 bytes is fine when it is not a reply.
        let plain = try await h.engine.send(text: String(repeating: "a", count: 145))
        let reply = try await h.engine.send(text: String(repeating: "b", count: 144), replyTo: ref)
        XCTAssertEqual(reply.replyTo, ref)
        XCTAssertNil(plain.replyTo)
        let wrote = await h.waitSent(2)
        XCTAssertTrue(wrote)
        let texts = await h.sentTexts()
        XCTAssertEqual(texts.first { $0.msgId == reply.msgId }?.body.replyTo, ref)
        XCTAssertNil(texts.first { $0.msgId == plain.msgId }?.body.replyTo)
        await h.engine.stop()
    }
}
