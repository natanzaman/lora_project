import Foundation
import MeshProto
import XCTest
@testable import MeshKit

/// End-to-end scenarios over the real Session + DeliveryEngine stack on both sides of a
/// simulated mesh. Time only moves through `IntegrationMesh.advance`.
final class IntegrationScenarioTests: IntegrationTestCase {
    // MARK: Helpers

    private func decodeReceipts(_ packet: IntegrationAirPacket, mesh: IntegrationMesh) throws -> ReceiptBatch {
        let opened = try mesh.a.cipher.open(packet.payload, fromNode: packet.fromNum)
        guard case .receipts(let batch) = opened.body else {
            XCTFail("not a receipts envelope")
            return ReceiptBatch()
        }
        return batch
    }

    private func delivered(_ endpoint: IntegrationEndpoint, _ msgId: UInt64) -> @Sendable () async -> Bool {
        { await endpoint.state(msgId) == .delivered }
    }

    /// One full text exchange with exact timing and state checks.
    private func assertHappyPath(
        _ mesh: IntegrationMesh, from s: IntegrationEndpoint, to r: IntegrationEndpoint, text: String,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let textsBefore = r.log.incomingTexts.count
        let receiptsBefore = mesh.sentCount(r, kind: .receipts)

        let sent = try await s.send(text)
        XCTAssertEqual(sent.state, .queued, file: file, line: line)
        XCTAssertEqual(sent.attempts, 0, file: file, line: line)

        await mesh.waitForState(s, sent.msgId, .heardOnMesh, file: file, line: line)
        await mesh.waitForIncoming(r, count: textsBefore + 1, file: file, line: line)

        let got = try XCTUnwrap(r.log.incomingTexts.last, file: file, line: line)
        XCTAssertEqual(got.text, text, file: file, line: line)
        XCTAssertEqual(got.fromNode, s.nodeNum, file: file, line: line)
        XCTAssertEqual(got.msgId, sent.msgId, file: file, line: line)
        XCTAssertEqual(got.sentAtMs, sent.sentAtMs, file: file, line: line)
        XCTAssertEqual(got.hopsAway, 1, file: file, line: line)

        // The receipt is debounced for 3 s after the text arrived.
        let t0 = mesh.clock.nowMs()
        await mesh.advance(byMs: 2_500)
        let early = await s.state(sent.msgId)
        XCTAssertEqual(early, .heardOnMesh, "receipt must wait for its 3 s debounce", file: file, line: line)
        XCTAssertEqual(mesh.sentCount(r, kind: .receipts), receiptsBefore, file: file, line: line)

        let ok = await mesh.advance(until: delivered(s, sent.msgId), maxMs: 2_000, stepMs: 250)
        XCTAssertTrue(ok, "never delivered", file: file, line: line)
        let elapsed = mesh.clock.nowMs() - t0
        XCTAssertTrue((3_000...3_500).contains(elapsed), "delivered after \(elapsed) ms", file: file, line: line)

        let record = try await s.requireRecord(sent.msgId, file: file, line: line)
        XCTAssertEqual(record.attempts, 1, file: file, line: line)
        XCTAssertEqual(record.deliveredTo, [r.nodeNum], file: file, line: line)
        XCTAssertNil(record.failure, file: file, line: line)
        XCTAssertEqual(
            s.log.states(of: sent.msgId), [.queued, .handedToNode, .heardOnMesh, .delivered], file: file, line: line)
        XCTAssertEqual(mesh.sentCount(r, kind: .receipts), receiptsBefore + 1, file: file, line: line)
        XCTAssertEqual(r.log.incomingTexts.count, textsBefore + 1, file: file, line: line)
    }

    // MARK: 1. Happy path

    func testHappyPathBothDirections() async throws {
        let mesh = await makeMesh()
        try await assertHappyPath(mesh, from: mesh.a, to: mesh.b, text: "hello from A")
        try await assertHappyPath(mesh, from: mesh.b, to: mesh.a, text: "hello from B")
    }

    func testHappyPathWithRelayAckFromThirdNode() async throws {
        let mesh = await makeMesh(ack: .implicitAckFromRelay(0xBEEF_0002))
        try await assertHappyPath(mesh, from: mesh.a, to: mesh.b, text: "relayed ack")
    }

    // MARK: 2. Receipt lost

    func testLostReceiptIsRepairedByRetryAndDuplicateReceipt() async throws {
        let mesh = await makeMesh()
        mesh.rule = IntegrationRules.dropFirst(1, kind: .receipts, from: 1)
        let (a, b) = (mesh.a, mesh.b)

        let sent = try await a.send("receipt goes missing")
        await mesh.waitForIncoming(b, count: 1)
        // B's receipt leaves at +3 s and is lost.
        let sentFirst = await mesh.advance(until: { mesh.sentCount(b, kind: .receipts) >= 1 }, maxMs: 5_000)
        XCTAssertTrue(sentFirst)
        await mesh.advance(byMs: 1_000)
        let midway = await a.state(sent.msgId)
        XCTAssertEqual(midway, .heardOnMesh)

        // A's retry at +20 s sends the very same bytes.
        let retried = await mesh.advance(until: { mesh.sentCount(a, kind: .text) >= 2 }, maxMs: 30_000)
        XCTAssertTrue(retried, "A never retried")
        let texts = mesh.source(from: 0, kind: .text)
        XCTAssertEqual(texts.count, 2)
        XCTAssertEqual(texts[0].payload, texts[1].payload, "a retry must resend identical bytes")
        XCTAssertNotEqual(texts[0].id, texts[1].id, "each attempt is a new mesh packet")
        XCTAssertEqual(texts.map(\.msgId), [sent.msgId, sent.msgId])
        // The phone's own wire log agrees.
        let wireTexts = a.phonePackets.filter { Int($0.decoded.portnum.rawValue) == MeshKit.privateAppPort }
        XCTAssertEqual(wireTexts.map(\.decoded.payload), [texts[0].payload, texts[1].payload])

        let ok = await mesh.advance(until: delivered(a, sent.msgId), maxMs: 10_000)
        XCTAssertTrue(ok, "never delivered after the duplicate receipt")
        let record = try await a.requireRecord(sent.msgId)
        XCTAssertEqual(record.attempts, 2)
        XCTAssertEqual(record.deliveredTo, [b.nodeNum])
        XCTAssertEqual(b.log.incomingTexts.count, 1, "the duplicate must not surface as a second text")
        XCTAssertTrue(b.log.dropped.isEmpty)
        XCTAssertEqual(mesh.sentCount(b, kind: .receipts), 2)
    }

    // MARK: 3. Text lost

    func testFirstAttemptLostThenRetryDelivers() async throws {
        let mesh = await makeMesh()
        mesh.rule = IntegrationRules.dropFirst(1, kind: .text, from: 0)
        let (a, b) = (mesh.a, mesh.b)

        let sent = try await a.send("first copy vanishes")
        await mesh.waitForState(a, sent.msgId, .heardOnMesh)  // the local node still acked it
        await mesh.advance(byMs: 10_000)
        XCTAssertTrue(b.log.incomingTexts.isEmpty)

        let ok = await mesh.advance(until: delivered(a, sent.msgId), maxMs: 40_000)
        XCTAssertTrue(ok)
        let record = try await a.requireRecord(sent.msgId)
        XCTAssertEqual(record.attempts, 2)
        XCTAssertEqual(b.log.incomingTexts.map(\.msgId), [sent.msgId])
        XCTAssertEqual(mesh.sentCount(a, kind: .text), 2)
    }

    func testAllAttemptsLostFailsWithNoReceiptThenLateTextUpgradesToDelivered() async throws {
        let mesh = await makeMesh()
        mesh.rule = IntegrationRules.dropAll(kind: .text, from: 0)
        let (a, b) = (mesh.a, mesh.b)

        let sent = try await a.send("nobody hears this")
        let t0 = mesh.clock.nowMs()
        let failed = await mesh.advance(until: { await a.state(sent.msgId) == .failed }, maxMs: 700_000, stepMs: 5_000)
        XCTAssertTrue(failed, "never gave up")
        let elapsed = mesh.clock.nowMs() - t0
        // 20 + 40 + 80 + 160 + 300 s of backoff, then the verdict.
        XCTAssertTrue((600_000...610_000).contains(elapsed), "failed after \(elapsed) ms")

        var record = try await a.requireRecord(sent.msgId)
        XCTAssertEqual(record.failure, .noReceipt)
        XCTAssertEqual(record.attempts, 5)
        XCTAssertNil(record.nextAttemptAtMs)
        XCTAssertEqual(mesh.sentCount(a, kind: .text), 5)
        XCTAssertTrue(b.log.incomingTexts.isEmpty)

        // A late copy finally reaches B: its receipt upgrades the failed record.
        let late = try XCTUnwrap(mesh.source(from: 0, kind: .text).first)
        XCTAssertTrue(mesh.replay(late, to: 1))
        await mesh.waitForIncoming(b, count: 1)
        let ok = await mesh.advance(until: delivered(a, sent.msgId), maxMs: 10_000)
        XCTAssertTrue(ok, "a late receipt must upgrade failed -> delivered")
        record = try await a.requireRecord(sent.msgId)
        XCTAssertNil(record.failure)
        XCTAssertEqual(record.deliveredTo, [b.nodeNum])
        XCTAssertEqual(record.attempts, 5)
        XCTAssertTrue(a.log.states(of: sent.msgId).contains(.failed))
        XCTAssertEqual(a.log.states(of: sent.msgId).last, .delivered)
    }

    func testReceiptsArrivingAfterTheVerdictUpgradeFailedToDelivered() async throws {
        let mesh = await makeMesh()
        // B hears every text, but its receipts take 650 s to get back (verdict is at 600 s).
        mesh.rule = IntegrationRules.delay(ms: 650_000, kind: .receipts, from: 1)
        let (a, b) = (mesh.a, mesh.b)

        let sent = try await a.send("slow receipts")
        let failed = await mesh.advance(until: { await a.state(sent.msgId) == .failed }, maxMs: 700_000, stepMs: 5_000)
        XCTAssertTrue(failed)
        let record = try await a.requireRecord(sent.msgId)
        XCTAssertEqual(record.failure, .noReceipt)
        XCTAssertEqual(b.log.incomingTexts.count, 1, "retries must not surface as new texts")

        let ok = await mesh.advance(until: delivered(a, sent.msgId), maxMs: 200_000, stepMs: 5_000)
        XCTAssertTrue(ok, "the late receipt never upgraded the record")
        let final = try await a.requireRecord(sent.msgId)
        XCTAssertNil(final.failure)
        XCTAssertEqual(final.deliveredTo, [b.nodeNum])
        XCTAssertEqual(a.log.states(of: sent.msgId).suffix(2), [.failed, .delivered])
    }

    // MARK: 4. Burst

    func testBurstOfTextsIsAnsweredWithOneBatchedReceiptEnvelope() async throws {
        let mesh = await makeMesh()
        let (a, b) = (mesh.a, mesh.b)
        var sentList: [OutboundMessage] = []
        for i in 0..<5 { sentList.append(try await a.send("burst \(i)")) }
        let sent = sentList

        await mesh.waitForIncoming(b, count: 5)
        XCTAssertEqual(mesh.sentCount(b, kind: .receipts), 0, "nothing is acknowledged before the debounce")

        let ok = await mesh.advance(
            until: {
                for m in sent where await a.state(m.msgId) != .delivered { return false }
                return true
            }, maxMs: 10_000)
        XCTAssertTrue(ok, "not every text was delivered")

        XCTAssertEqual(mesh.sentCount(b, kind: .receipts), 1, "one envelope for the whole burst")
        let batch = try decodeReceipts(try XCTUnwrap(mesh.source(from: 1, kind: .receipts).first), mesh: mesh)
        XCTAssertEqual(batch.receipts.count, 5)
        XCTAssertEqual(Set(batch.receipts.map(\.msgId)), Set(sent.map(\.msgId)))
        XCTAssertTrue(batch.receipts.allSatisfy { $0.fromNode == a.nodeNum })
        XCTAssertEqual(b.log.incomingTexts.map(\.msgId), sent.map(\.msgId), "arrival order must match send order")
        XCTAssertEqual(b.log.incomingTexts.map(\.text), (0..<5).map { "burst \($0)" })
        for m in sent {
            let record = try await a.requireRecord(m.msgId)
            XCTAssertEqual(record.attempts, 1)
        }
    }

    // MARK: 5. Offline sender

    private func waitWaitingToReconnect(_ endpoint: IntegrationEndpoint, _ mesh: IntegrationMesh) async {
        await mesh.waitFor("\(endpoint.name) waitingToReconnect") {
            if case .waitingToReconnect = await endpoint.session.state() { return true }
            return false
        }
    }

    func testTextQueuedWhileOfflineIsSentAfterReconnect() async throws {
        let mesh = await makeMesh()
        let (a, b) = (mesh.a, mesh.b)
        a.transport.connectError = "radio off"
        a.transport.simulateDrop(reason: "link lost")
        await waitWaitingToReconnect(a, mesh)

        let nodePacketsBefore = a.node.packetsReceived.count
        let sent = try await a.send("typed in a tunnel")
        XCTAssertEqual(sent.state, .queued)
        await mesh.advance(byMs: 5_000)  // reconnect attempts keep failing
        XCTAssertEqual(a.node.packetsReceived.count, nodePacketsBefore, "nothing may reach the node while the link is down")
        XCTAssertEqual(mesh.sentCount(a, kind: .text), 0)
        var record = try await a.requireRecord(sent.msgId)
        XCTAssertEqual(record.state, .queued)
        XCTAssertEqual(record.attempts, 0)

        a.transport.connectError = nil
        let back = await mesh.advance(until: { await a.isReady() }, maxMs: 60_000)
        XCTAssertTrue(back, "session never reconnected")
        XCTAssertEqual(a.node.wantConfigNonces.count, 2, "a reconnect re-runs the handshake")

        let ok = await mesh.advance(until: delivered(a, sent.msgId), maxMs: 30_000)
        XCTAssertTrue(ok, "queued text never delivered after the link returned")
        record = try await a.requireRecord(sent.msgId)
        XCTAssertEqual(record.attempts, 1)
        XCTAssertEqual(b.log.incomingTexts.map(\.msgId), [sent.msgId])
        XCTAssertEqual(mesh.sentCount(a, kind: .text), 1)
    }

    func testTextQueuedOfflineSurvivesEngineRestartOnFileStore() async throws {
        let mesh = await makeMesh(fileStoreNodes: [0])
        let (a, b) = (mesh.a, mesh.b)
        a.transport.connectError = "radio off"
        a.transport.simulateDrop(reason: "link lost")
        await waitWaitingToReconnect(a, mesh)

        let sent = try await a.send("survives an app kill")
        let url = try await a.fileStoreURL()
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "the queue is persisted before anything else")

        // App killed and relaunched: a brand-new engine on a brand-new store object, same file.
        await a.restartEngine(store: FileDeliveryStore(url: url, clock: mesh.clock))
        let reloaded = try await a.requireRecord(sent.msgId)
        XCTAssertEqual(reloaded.text, "survives an app kill")
        XCTAssertEqual(reloaded.state, .queued)
        XCTAssertEqual(reloaded.attempts, 0)
        let count = await a.engine.outbound().count
        XCTAssertEqual(count, 1)
        await mesh.advance(byMs: 3_000)
        XCTAssertEqual(mesh.sentCount(a, kind: .text), 0)

        a.transport.connectError = nil
        let back = await mesh.advance(until: { await a.isReady() }, maxMs: 60_000)
        XCTAssertTrue(back)
        let ok = await mesh.advance(until: delivered(a, sent.msgId), maxMs: 30_000)
        XCTAssertTrue(ok)
        XCTAssertEqual(b.log.incomingTexts.map(\.msgId), [sent.msgId], "msgId survives the restart")
        XCTAssertEqual(b.log.incomingTexts.first?.text, "survives an app kill")
    }

    func testSentTextSurvivesEngineRestartAndStillGetsItsReceipt() async throws {
        let mesh = await makeMesh(fileStoreNodes: [0, 1])
        let (a, b) = (mesh.a, mesh.b)
        let sent = try await a.send("restart between send and receipt")
        await mesh.waitForIncoming(b, count: 1)
        await mesh.waitForState(a, sent.msgId, .heardOnMesh)

        // Both apps die before B's receipt goes out.
        let aUrl = try await a.fileStoreURL()
        let bUrl = try await b.fileStoreURL()
        await a.restartEngine(store: FileDeliveryStore(url: aUrl, clock: mesh.clock))
        await b.restartEngine(store: FileDeliveryStore(url: bUrl, clock: mesh.clock))

        let ok = await mesh.advance(until: delivered(a, sent.msgId), maxMs: 15_000)
        XCTAssertTrue(ok, "a pending receipt must survive B's restart")
        XCTAssertEqual(b.log.incomingTexts.count, 1)
        let record = try await a.requireRecord(sent.msgId)
        XCTAssertEqual(record.attempts, 1)
    }

    // MARK: 6. Node restart mid-session

    private func runNodeRestart(
        _ mode: MockNode.RestartMode, textLostInRestart: Bool,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        // No acks: the text stays `handedToNode`, like a packet still in the node's queue.
        let mesh = await makeMesh(ack: .none)
        let (a, b) = (mesh.a, mesh.b)
        // Either the node's queue is wiped by the restart (first copy never aired), or
        // the copy aired and B's first receipt is lost, so a retry is needed either way.
        mesh.rule = textLostInRestart
            ? IntegrationRules.dropFirst(1, kind: .text, from: 0)
            : IntegrationRules.dropFirst(1, kind: .receipts, from: 1)

        let sent = try await a.send("across a node reboot")
        await mesh.waitForState(a, sent.msgId, .handedToNode, file: file, line: line)
        if !textLostInRestart { await mesh.waitForIncoming(b, count: 1, file: file, line: line) }

        a.transport.emit(a.node.restart(mode))
        let back = await mesh.advance(
            until: {
                if a.node.wantConfigNonces.count < 2 { return false }
                return await a.isReady()
            }, maxMs: 30_000, stepMs: 250)
        XCTAssertTrue(back, "session never re-handshook", file: file, line: line)

        let ok = await mesh.advance(until: delivered(a, sent.msgId), maxMs: 90_000)
        XCTAssertTrue(ok, "never delivered after the restart", file: file, line: line)

        let record = try await a.requireRecord(sent.msgId, file: file, line: line)
        XCTAssertEqual(record.msgId, sent.msgId, file: file, line: line)
        XCTAssertEqual(record.attempts, 2, file: file, line: line)
        let texts = mesh.source(from: 0, kind: .text)
        XCTAssertEqual(texts.count, 2, file: file, line: line)
        XCTAssertEqual(texts.map(\.msgId), [sent.msgId, sent.msgId], file: file, line: line)
        XCTAssertEqual(texts[0].payload, texts[1].payload, file: file, line: line)
        XCTAssertEqual(b.log.incomingTexts.map(\.msgId), [sent.msgId], "no duplicate text at B", file: file, line: line)
        XCTAssertEqual(a.node.wantConfigNonces.count, 2, file: file, line: line)
        switch mode {
        case .dropLink: XCTAssertEqual(a.transport.connectCount, 2, file: file, line: line)
        case .inPlace: XCTAssertEqual(a.transport.connectCount, 1, "the link must be kept", file: file, line: line)
        }
    }

    func testNodeRestartDroppingLinkTextLostInQueue() async throws {
        try await runNodeRestart(.dropLink, textLostInRestart: true)
    }

    func testNodeRestartDroppingLinkTextAlreadyAired() async throws {
        try await runNodeRestart(.dropLink, textLostInRestart: false)
    }

    func testNodeRestartInPlaceTextLostInQueue() async throws {
        try await runNodeRestart(.inPlace, textLostInRestart: true)
    }

    func testNodeRestartInPlaceTextAlreadyAired() async throws {
        try await runNodeRestart(.inPlace, textLostInRestart: false)
    }

    // MARK: 7. Replay

    func testReplayedEnvelopeIsADuplicateAfterAnHourAndStaleAfterADay() async throws {
        let mesh = await makeMesh()
        let (a, b) = (mesh.a, mesh.b)
        let sent = try await a.send("replay me")
        await mesh.waitForIncoming(b, count: 1)
        let ok = await mesh.advance(until: delivered(a, sent.msgId), maxMs: 10_000)
        XCTAssertTrue(ok)
        let original = try XCTUnwrap(mesh.uniqueSource(from: 0, kind: .text).first)
        XCTAssertEqual(mesh.sentCount(b, kind: .receipts), 1)

        // One hour later: still inside the window, so it is a duplicate (no second text)
        // and the sender is assumed to be retrying: a fresh receipt follows.
        await mesh.advance(byMs: 3_600_000)
        XCTAssertTrue(mesh.replay(original, to: 1))
        let reReceipt = await mesh.advance(until: { mesh.sentCount(b, kind: .receipts) >= 2 }, maxMs: 10_000)
        XCTAssertTrue(reReceipt, "a duplicate text must be answered with another receipt")
        XCTAssertEqual(b.log.incomingTexts.count, 1)
        XCTAssertTrue(b.log.dropped.isEmpty)

        // A day after the original: stale, dropped, and no receipt.
        await mesh.advance(byMs: 24 * 3_600_000)
        let receiptsBefore = mesh.sentCount(b, kind: .receipts)
        XCTAssertTrue(mesh.replay(original, to: 1))
        await mesh.waitFor("stale drop") { b.log.dropped.count >= 1 }
        XCTAssertEqual(b.log.dropped.first?.reason, ReplayVerdict.stale.rawValue)
        XCTAssertEqual(b.log.dropped.first?.fromNode, a.nodeNum)
        await mesh.advance(byMs: 10_000)
        XCTAssertEqual(b.log.incomingTexts.count, 1)
        XCTAssertEqual(mesh.sentCount(b, kind: .receipts), receiptsBefore, "a stale replay must not be acknowledged")
    }

    func testDuplicatedAirDeliveryYieldsOneTextAndOneBatchedReceipt() async throws {
        let mesh = await makeMesh()
        // The same packet is heard three times (several relays).
        mesh.rule = { p in p.kind == .text ? .duplicate(extra: 2) : .deliver }
        let (a, b) = (mesh.a, mesh.b)
        let sent = try await a.send("echo echo echo")
        await mesh.waitForIncoming(b, count: 1)
        let ok = await mesh.advance(until: delivered(a, sent.msgId), maxMs: 10_000)
        XCTAssertTrue(ok)
        XCTAssertEqual(b.log.incomingTexts.count, 1)
        XCTAssertEqual(mesh.sentCount(b, kind: .receipts), 1)
    }

    // MARK: 8. Wrong crew key

    func testPeerWithAnotherCrewKeyDropsTheTextAndSendsNoReceipt() async throws {
        let mesh = await makeMesh(nodes: 3, keys: [2: IntegrationMesh.otherKey])
        let (a, b, c) = (mesh.a, mesh.b, mesh.c)
        let sent = try await a.send("crew eyes only")
        await mesh.waitForIncoming(b, count: 1)
        await mesh.waitFor("C dropped the text") { c.log.dropped.count >= 1 }
        let reason = try XCTUnwrap(c.log.dropped.first?.reason)
        XCTAssertTrue(
            [EnvelopeError.authFailed.rawValue, EnvelopeError.keyIdMismatch.rawValue].contains(reason),
            "unexpected drop reason \(reason)")
        XCTAssertEqual(c.log.dropped.first?.fromNode, a.nodeNum)

        let ok = await mesh.advance(until: delivered(a, sent.msgId), maxMs: 10_000)
        XCTAssertTrue(ok)
        await mesh.advance(byMs: 30_000)
        XCTAssertTrue(c.log.incomingTexts.isEmpty)
        XCTAssertTrue(c.phonePackets.isEmpty, "the outsider must not transmit anything")
        XCTAssertEqual(mesh.sentCount(c, kind: .receipts), 0)
        let record = try await a.requireRecord(sent.msgId)
        XCTAssertEqual(record.deliveredTo, [b.nodeNum], "only a crew member's receipt counts")
    }

    func testTextFromAnOutsiderIsDroppedByTheCrewAndNeverDelivered() async throws {
        let mesh = await makeMesh(nodes: 3, keys: [2: IntegrationMesh.otherKey])
        let (a, b, c) = (mesh.a, mesh.b, mesh.c)
        let sent = try await c.send("let me in")
        await mesh.waitFor("crew dropped it") { a.log.dropped.count >= 1 && b.log.dropped.count >= 1 }
        let failed = await mesh.advance(until: { await c.state(sent.msgId) == .failed }, maxMs: 700_000, stepMs: 10_000)
        XCTAssertTrue(failed)
        let record = try await c.requireRecord(sent.msgId)
        XCTAssertEqual(record.failure, .noReceipt)
        XCTAssertTrue(a.log.incomingTexts.isEmpty && b.log.incomingTexts.isEmpty)
        XCTAssertEqual(mesh.sentCount(a, kind: .receipts) + mesh.sentCount(b, kind: .receipts), 0)
        XCTAssertTrue(a.phonePackets.isEmpty && b.phonePackets.isEmpty)
    }

    // MARK: 9. Queue pacing

    func testThirtyTextsPaceThroughASmallNodeQueueInOrder() async throws {
        var delivery = IntegrationMesh.quietDelivery
        // Retries would only add noise: this test is about the first transmission of each text.
        delivery.baseRetryDelayMs = 600_000
        delivery.maxRetryDelayMs = 600_000
        let mesh = await makeMesh(delivery: delivery)
        let (a, b) = (mesh.a, mesh.b)
        let model = IntegrationQueueModel(capacity: 4, drainMs: 1_000)
        // The Session meters writes only once it knows a free count; prime it so a loaded pump
        // cannot let the first texts through unmetered (decisions.md FR1).
        await a.primeQueueModel(model)

        var sentList: [OutboundMessage] = []
        for i in 0..<30 { sentList.append(try await a.send("paced \(i)")) }
        let sent = sentList

        let ok = await mesh.advance(
            until: {
                for m in sent where await a.state(m.msgId) != .delivered { return false }
                return true
            }, maxMs: 300_000)
        XCTAssertTrue(ok, "not all 30 texts were delivered")

        XCTAssertEqual(model.overflows, 0, "the session pushed packets into a full node queue")
        // Texts keep the capped slot reserve free (4 / 4 = 1 slot for receipts), so 3 are in flight at most.
        XCTAssertEqual(model.peak, 3, "the queue should have been filled up to the reserve (else pacing was not exercised)")
        let airOrder = mesh.source(from: 0, kind: .text).compactMap(\.msgId)
        XCTAssertEqual(airOrder, sent.map(\.msgId), "texts must reach the node in send order, none lost")
        XCTAssertEqual(b.log.incomingTexts.map(\.msgId), sent.map(\.msgId))
        XCTAssertEqual(b.log.incomingTexts.map(\.text), (0..<30).map { "paced \($0)" })
        // 30 receipts fit in three batches of at most 10.
        let receipts = mesh.source(from: 1, kind: .receipts)
        let batched = try receipts.map { try decodeReceipts($0, mesh: mesh).receipts.count }
        XCTAssertEqual(batched.reduce(0, +), 30)
        XCTAssertTrue(batched.allSatisfy { $0 <= CrewCipher.maxReceipts })
        for m in sent {
            let record = try await a.requireRecord(m.msgId)
            XCTAssertEqual(record.attempts, 1)
        }
    }
}
