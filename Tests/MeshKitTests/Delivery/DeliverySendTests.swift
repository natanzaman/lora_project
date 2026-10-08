import XCTest
@testable import MeshKit

final class DeliverySendTests: XCTestCase {
    private let id1 = DeliveryNonces.msgId(1)
    private let id2 = DeliveryNonces.msgId(2)
    private let id3 = DeliveryNonces.msgId(3)

    // MARK: Lifecycle

    func testOfflineSendThenReadyWalksEveryState() async throws {
        let h = DeliveryHarness()
        await h.startEngine()
        let collector = await h.collect()

        let sentMsg = try await h.engine.send(text: "hello crew")
        XCTAssertEqual(sentMsg.msgId, id1)
        XCTAssertEqual(sentMsg.state, .queued)
        XCTAssertEqual(sentMsg.attempts, 0)
        XCTAssertEqual(sentMsg.nextAttemptAtMs, h.clock.nowMs())
        XCTAssertEqual(sentMsg.sentAtMs, h.clock.nowMs())

        // Persisted before anything else, and nothing sent while the node is down.
        let snap = await h.store.snapshot()
        XCTAssertEqual(snap?.outbound.map(\.msgId), [id1])
        await h.settle()
        let early = await h.sender.sent.count
        XCTAssertEqual(early, 0)

        await h.sender.setState(.ready(myNodeNum: h.me))
        let sentOk = await h.waitSent(1)
        XCTAssertTrue(sentOk)
        let afterSend = await h.waitRecord(id1) { $0.attempts == 1 && $0.sealedFromNode == DeliveryHarness.me }
        XCTAssertTrue(afterSend)
        let state1 = await h.record(id1)?.state
        XCTAssertEqual(state1, .queued)

        let packetId = await h.sender.ids[0]
        await h.sender.emit(.handedToNode, packetId: packetId)
        let handed = await h.waitRecord(id1) { $0.state == .handedToNode }
        XCTAssertTrue(handed)
        await h.sender.emit(.heardOnMesh, packetId: packetId)
        let heard = await h.waitRecord(id1) { $0.state == .heardOnMesh }
        XCTAssertTrue(heard)

        let receipt = try h.receiptsPacket(from: DeliveryHarness.peerB, [Receipt(fromNode: h.me, msgId: id1)])
        await h.engine.handleInbound(receipt)
        let delivered = await h.record(id1)
        XCTAssertEqual(delivered?.state, .delivered)
        XCTAssertEqual(delivered?.deliveredTo, [DeliveryHarness.peerB])
        XCTAssertNil(delivered?.nextAttemptAtMs)
        XCTAssertNil(delivered?.failure)

        let ok = await eventually { await collector.outboundStates.last == .delivered }
        XCTAssertTrue(ok)
        let states = await collector.outboundStates
        var firstSeen: [DeliveryState] = []
        for s in states where !firstSeen.contains(s) { firstSeen.append(s) }
        XCTAssertEqual(firstSeen, [.queued, .handedToNode, .heardOnMesh, .delivered])
        await h.engine.stop()
    }

    func testSendAfterStopThrowsAndWritesNothing() async throws {
        let h = DeliveryHarness()
        await h.startEngine()
        _ = try await h.engine.send(text: "before")
        await h.engine.stop()
        let before = await h.store.snapshot()
        do {
            _ = try await h.engine.send(text: "after")
            XCTFail("expected DeliveryError.stopped")
        } catch {
            XCTAssertEqual(error as? DeliveryError, .stopped)
        }
        let after = await h.store.snapshot()
        XCTAssertEqual(after, before)
        XCTAssertEqual(after?.outbound.count, 1)
        let count = await h.engine.outbound().count
        XCTAssertEqual(count, 1)
    }

    func testPacketFieldsAndPayload() async throws {
        let h = DeliveryHarness(state: .ready(myNodeNum: DeliveryHarness.me), channel: 2)
        await h.startEngine()
        let m = try await h.engine.send(text: "héllo 🙂")
        let ok = await h.waitSent(1)
        XCTAssertTrue(ok)
        let packet = await h.sender.sent[0]
        XCTAssertEqual(packet.portNum, 256)
        XCTAssertEqual(packet.portNum, MeshKit.privateAppPort)
        XCTAssertEqual(packet.to, MeshKit.broadcastNode)
        XCTAssertEqual(packet.channel, 2)
        XCTAssertTrue(packet.wantAck)
        XCTAssertEqual(packet.hopLimit, 3)
        XCTAssertLessThanOrEqual(packet.payload.count, CrewCipher.maxEnvelopeBytes)

        let opened = try h.open(packet)
        XCTAssertEqual(opened.msgId, m.msgId)
        XCTAssertEqual(opened.body, .text(TextMessage(sentAtMs: m.sentAtMs, text: "héllo 🙂")))
        // The nonce is the stored one, so the msgId is its first 8 bytes.
        let stored = await h.record(m.msgId)
        XCTAssertEqual(stored?.nonce, DeliveryNonces.nonce(forMsgId: id1, tail: 1))
        await h.engine.stop()
    }

    func testMsgIdRegeneratedOnCollision() async throws {
        let h = DeliveryHarness(nonces: DeliveryNonces(repeatFirst: 2))
        await h.startEngine()
        let a = try await h.engine.send(text: "a")
        let b = try await h.engine.send(text: "b")
        XCTAssertNotEqual(a.msgId, b.msgId)
        XCTAssertEqual(a.msgId, id1)
        await h.engine.stop()
    }

    func testNonceSourceStuckOnOneValueThrowsInsteadOfSpinning() async throws {
        let fixed = DeliveryNonces.nonce(forMsgId: 7)
        let h = DeliveryHarness()
        let engine = DeliveryEngine(
            cipher: h.cipher, sender: h.sender, store: h.store.store, clock: h.clock,
            nonceSource: { fixed })
        _ = try await engine.send(text: "a")
        do {
            _ = try await engine.send(text: "b")
            XCTFail("expected nonceCollision")
        } catch {
            XCTAssertEqual(error as? DeliveryError, .nonceCollision)
        }
    }

    func testBadNonceLengthIsRejected() async throws {
        let h = DeliveryHarness()
        let engine = DeliveryEngine(
            cipher: h.cipher, sender: h.sender, store: h.store.store, clock: h.clock,
            nonceSource: { Data(repeating: 1, count: 5) })
        do {
            _ = try await engine.send(text: "a")
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? DeliveryError, .invalidText(.badNonceLength))
        }
    }

    // MARK: Validation

    func testRejectsEmptyAndOversizedText() async throws {
        let h = DeliveryHarness()
        await h.startEngine()
        await assertInvalid(h, "")
        await assertInvalid(h, String(repeating: "a", count: CrewCipher.maxTextBytes + 1))
        let before = await h.engine.outbound()
        XCTAssertTrue(before.isEmpty)
        let snap = await h.store.snapshot()
        XCTAssertTrue(snap?.outbound.isEmpty ?? true)
        await h.engine.stop()
    }

    func testMaxLengthTextIsAccepted() async throws {
        let h = DeliveryHarness()
        await h.startEngine()
        let m = try await h.engine.send(text: String(repeating: "a", count: CrewCipher.maxTextBytes))
        XCTAssertEqual(m.text.utf8.count, CrewCipher.maxTextBytes)
        await h.engine.stop()
    }

    func testMultiByteBoundaryCountsBytesNotCharacters() async throws {
        let h = DeliveryHarness()
        await h.startEngine()
        let max = CrewCipher.maxTextBytes
        // 2-byte characters: exactly at the cap is fine, one more byte is not.
        _ = try await h.engine.send(text: String(repeating: "é", count: max / 2))
        await assertInvalid(h, String(repeating: "é", count: max / 2) + "a")
        // 3-byte characters: 60 of them fit, and swapping one for a 4-byte emoji does not.
        _ = try await h.engine.send(text: String(repeating: "€", count: max / 3))
        await assertInvalid(h, String(repeating: "€", count: max / 3 - 1) + "🙂" + "ab")
        _ = try await h.engine.send(text: String(repeating: "€", count: max / 3 - 2) + "🙂" + "ab")
        await h.engine.stop()
    }

    private func assertInvalid(_ h: DeliveryHarness, _ text: String, line: UInt = #line) async {
        do {
            _ = try await h.engine.send(text: text)
            XCTFail("expected invalidText", line: line)
        } catch {
            XCTAssertEqual(error as? DeliveryError, .invalidText(.invalidBody), line: line)
        }
    }

    func testQueueFullAndSlotFreedByTerminalRecord() async throws {
        var cfg = DeliveryHarness.quietConfig
        cfg.maxOutbound = 3
        let h = DeliveryHarness(state: .ready(myNodeNum: DeliveryHarness.me), config: cfg)
        await h.startEngine()
        for i in 1...3 { _ = try await h.engine.send(text: "m\(i)") }
        do {
            _ = try await h.engine.send(text: "overflow")
            XCTFail("expected queueFull")
        } catch {
            XCTAssertEqual(error as? DeliveryError, .queueFull)
        }
        let receipt = try h.receiptsPacket(from: DeliveryHarness.peerB, [Receipt(fromNode: h.me, msgId: id1)])
        await h.engine.handleInbound(receipt)
        // A delivered record no longer counts against the cap.
        let m = try await h.engine.send(text: "fits now")
        XCTAssertEqual(m.text, "fits now")
        await h.engine.stop()
    }

    func testConcurrentSendsRespectCapAndKeepEveryMessage() async throws {
        let h = DeliveryHarness()
        await h.startEngine()
        let engine: DeliveryEngine = h.engine
        let results = await withTaskGroup(of: Result<UInt64, Error>.self) { group -> [Result<UInt64, Error>] in
            for i in 0..<250 {
                group.addTask {
                    do { return .success(try await engine.send(text: "msg \(i)").msgId) } catch { return .failure(error) }
                }
            }
            var all: [Result<UInt64, Error>] = []
            for await r in group { all.append(r) }
            return all
        }
        let ok = results.compactMap { try? $0.get() }
        XCTAssertEqual(ok.count, 200)
        XCTAssertEqual(Set(ok).count, 200)
        let full = results.filter { if case .failure(let e) = $0 { return (e as? DeliveryError) == .queueFull } else { return false } }
        XCTAssertEqual(full.count, 50)
        let stored = await h.store.snapshot()
        XCTAssertEqual(stored?.outbound.count, 200)
        await h.engine.stop()
    }

    func testConcurrentSendsWhileReadyAllGoOutOnce() async throws {
        let h = DeliveryHarness(state: .ready(myNodeNum: DeliveryHarness.me))
        await h.startEngine()
        let engine: DeliveryEngine = h.engine
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<60 { group.addTask { _ = try? await engine.send(text: "msg \(i)") } }
        }
        let ok = await h.waitSent(60)
        XCTAssertTrue(ok)
        let texts = await h.sentTexts()
        XCTAssertEqual(Set(texts.map(\.msgId)).count, 60)
        XCTAssertEqual(Set(texts.map(\.body.text)).count, 60)
        await h.engine.stop()
    }

    // MARK: Ordering and updates

    func testSimultaneousDueRecordsGoOutOldestFirst() async throws {
        let h = DeliveryHarness()
        await h.startEngine()
        for text in ["one", "two", "three"] { _ = try await h.engine.send(text: text) }
        await h.sender.setState(.ready(myNodeNum: h.me))
        let ok = await h.waitSent(3)
        XCTAssertTrue(ok)
        let texts = await h.sentTexts()
        XCTAssertEqual(texts.map(\.body.text), ["one", "two", "three"])
        let listed = await h.engine.outbound().map(\.text)
        XCTAssertEqual(listed, ["one", "two", "three"])
        await h.engine.stop()
    }

    func testUpdatesAreIndependentPerSubscriber() async throws {
        let h = DeliveryHarness()
        await h.startEngine()
        let a = await h.collect()
        let b = await h.collect()
        _ = try await h.engine.send(text: "x")
        let ok = await eventually {
            let ca = await a.outboundCount
            let cb = await b.outboundCount
            return ca >= 1 && cb >= 1
        }
        XCTAssertTrue(ok)
        await a.stop()
        _ = try await h.engine.send(text: "y")
        let ok2 = await eventually { await b.outboundCount >= 2 }
        XCTAssertTrue(ok2)
        await h.engine.stop()
    }

    func testResultsThatBeatSendReturnAreNotLost() async throws {
        let h = DeliveryHarness(state: .ready(myNodeNum: DeliveryHarness.me))
        await h.sender.setEarlyOutcomes([.handedToNode, .heardOnMesh])
        await h.startEngine()
        let m = try await h.engine.send(text: "fast node")
        let ok = await h.waitRecord(m.msgId) { $0.state == .heardOnMesh }
        XCTAssertTrue(ok)
        await h.engine.stop()
    }

    func testStopCancelsLoops() async throws {
        let h = DeliveryHarness(state: .ready(myNodeNum: DeliveryHarness.me))
        await h.startEngine()
        _ = try await h.engine.send(text: "once")
        let ok = await h.waitSent(1)
        XCTAssertTrue(ok)
        await h.engine.stop()
        XCTAssertEqual(h.clock.sleeperCount, 0)
        await h.advance(3_600_000)
        await h.settle()
        let count = await h.sender.sent.count
        XCTAssertEqual(count, 1)
    }

    func testStartIsIdempotent() async throws {
        let h = DeliveryHarness(state: .ready(myNodeNum: DeliveryHarness.me))
        await h.startEngine()
        await h.startEngine()
        _ = try await h.engine.send(text: "once")
        let ok = await h.waitSent(1)
        XCTAssertTrue(ok)
        await h.settle()
        let count = await h.sender.sent.count
        XCTAssertEqual(count, 1)
        await h.engine.stop()
    }
}
