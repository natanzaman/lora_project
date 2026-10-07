import XCTest
import MeshProto
import SwiftProtobuf
@testable import MeshKit

// MARK: Helpers (private: other test files in this target must not collide)

/// Drains a transport's single `events` stream in the background so tests can
/// ask "what did I get so far" without blocking on an empty stream.
private final class MockEventCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [TransportEvent] = []
    private var task: Task<Void, Never>?

    init(_ transport: MockTransport) {
        let stream = transport.events
        task = Task { [weak self] in
            for await event in stream {
                self?.append(event)
            }
        }
    }

    deinit { task?.cancel() }

    private func append(_ event: TransportEvent) {
        lock.lock(); defer { lock.unlock() }
        items.append(event)
    }

    var events: [TransportEvent] {
        lock.lock(); defer { lock.unlock() }
        return items
    }

    /// Waits (real time, max ~2 s) for at least `count` events.
    @discardableResult
    func waitFor(_ count: Int) async -> Bool {
        for _ in 0..<2000 {
            if events.count >= count { return true }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        return false
    }

    /// Gives the drain task time to deliver anything still in flight, then returns everything.
    func settled() async -> [TransportEvent] {
        try? await Task.sleep(nanoseconds: 30_000_000)
        return events
    }

    var states: [TransportState] {
        events.compactMap { if case .state(let s) = $0 { return s } else { return nil } }
    }

    var fromRadios: [FromRadio] {
        events.compactMap {
            if case .fromRadio(let d) = $0 { return try? FromRadio(serializedBytes: d) } else { return nil }
        }
    }
}

/// A short name for each `FromRadio` payload kind, for order assertions.
private func mockTag(_ m: FromRadio) -> String {
    switch m.payloadVariant {
    case .packet?: return "packet"
    case .myInfo?: return "myInfo"
    case .nodeInfo?: return "nodeInfo"
    case .config?: return "config"
    case .logRecord?: return "logRecord"
    case .configCompleteID?: return "complete"
    case .rebooted?: return "rebooted"
    case .moduleConfig?: return "moduleConfig"
    case .channel?: return "channel"
    case .queueStatus?: return "queueStatus"
    case .metadata?: return "metadata"
    case .fileInfo?: return "fileInfo"
    default: return "other"
    }
}

private func mockOutgoing(
    id: UInt32, to: UInt32 = MeshKit.broadcastNode, wantAck: Bool = true, channel: UInt32 = 0
) -> ToRadio {
    var d = DataMessage()
    d.portnum = .privateApp
    d.payload = Data([1, 2, 3])
    var p = MeshPacket()
    p.id = id
    p.to = to
    p.channel = channel
    p.wantAck = wantAck
    p.hopLimit = 3
    p.decoded = d
    return Fixtures.toRadioPacket(p)
}

private func mockRouting(_ message: FromRadio) throws -> (requestId: UInt32, from: UInt32, to: UInt32, error: Routing.Error) {
    guard case .packet(let p)? = message.payloadVariant, case .decoded(let d)? = p.payloadVariant else {
        throw XCTSkip("not a decoded packet")
    }
    XCTAssertEqual(d.portnum, .routingApp)
    let r = try Routing(serializedBytes: d.payload)
    return (d.requestID, p.from, p.to, r.errorReason)
}

private struct MockRig {
    let transport = MockTransport()
    let node = MockNode()
    let collector: MockEventCollector

    init() {
        collector = MockEventCollector(transport)
        node.install(on: transport)
    }

    func connect() async throws {
        try await transport.connect()
        await collector.waitFor(2)
    }

    /// Sends want_config and waits until the node's whole answer has arrived.
    func handshake(nonce: UInt32 = 42) async throws {
        let before = collector.events.count
        try await transport.send(Fixtures.toRadioWantConfig(nonce: nonce).fixtureWire)
        // Replies are yielded synchronously in `send`; wait for the drain task.
        _ = await eventually { collector.events.count > before }
        _ = await collector.settled()
    }
}

// MARK: MockTransport

final class MockTransportTests: XCTestCase {
    func testConnectEmitsConnectingThenConnected() async throws {
        let t = MockTransport()
        let c = MockEventCollector(t)
        try await t.connect()
        await c.waitFor(2)
        XCTAssertEqual(c.states, [.connecting, .connected])
        XCTAssertTrue(t.isConnected)
        XCTAssertEqual(t.connectCount, 1)
    }

    func testConnectWhileConnectedIsNoOp() async throws {
        let t = MockTransport()
        let c = MockEventCollector(t)
        try await t.connect()
        try await t.connect()
        let events = await c.settled()
        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(t.connectCount, 1)
    }

    func testDisconnectEmitsOnceAndIsIdempotent() async throws {
        let t = MockTransport()
        let c = MockEventCollector(t)
        try await t.connect()
        await t.disconnect()
        await t.disconnect()
        _ = await c.settled()
        XCTAssertEqual(c.states, [.connecting, .connected, .disconnected(reason: nil)])
        XCTAssertEqual(t.disconnectCount, 1)
        XCTAssertFalse(t.isConnected)
    }

    func testDisconnectWithoutConnectEmitsNothing() async {
        let t = MockTransport()
        let c = MockEventCollector(t)
        await t.disconnect()
        let events = await c.settled()
        XCTAssertTrue(events.isEmpty)
        XCTAssertEqual(t.disconnectCount, 0)
    }

    func testSendWhileDisconnectedThrowsNotConnected() async {
        let t = MockTransport()
        do {
            try await t.send(Data([1]))
            XCTFail("expected throw")
        } catch {
            XCTAssertEqual(error as? TransportError, .notConnected)
        }
        XCTAssertTrue(t.sent.isEmpty)
    }

    func testSendRecordsBytesAndDecodesToRadio() async throws {
        let t = MockTransport()
        try await t.connect()
        let w1 = Fixtures.toRadioWantConfig(nonce: 7).fixtureWire
        let w2 = Fixtures.toRadioHeartbeat().fixtureWire
        try await t.send(w1)
        try await t.send(w2)
        XCTAssertEqual(t.sent, [w1, w2])
        XCTAssertEqual(t.sentToRadio.count, 2)
        XCTAssertEqual(Fixtures.wantConfigId(from: t.sentToRadio[0]), 7)
        XCTAssertNil(Fixtures.wantConfigId(from: t.sentToRadio[1]))
    }

    func testUndecodableBytesAreLoggedButNotDecoded() async throws {
        let t = MockTransport()
        try await t.connect()
        try await t.send(Data([0xFF, 0xFF, 0xFF]))
        XCTAssertEqual(t.sent.count, 1)
        XCTAssertTrue(t.sentToRadio.isEmpty)
    }

    func testWriteErrorThrowsWriteFailedAndRecordsNothing() async throws {
        let t = MockTransport()
        try await t.connect()
        t.writeError = "boom"
        do {
            try await t.send(Data([1]))
            XCTFail("expected throw")
        } catch {
            XCTAssertEqual(error as? TransportError, .writeFailed("boom"))
        }
        XCTAssertTrue(t.sent.isEmpty)
        t.writeError = nil
        try await t.send(Fixtures.toRadioHeartbeat().fixtureWire)
        XCTAssertEqual(t.sent.count, 1)
    }

    func testConnectErrorEmitsDisconnectedAndThrows() async throws {
        let t = MockTransport()
        let c = MockEventCollector(t)
        t.connectError = "no radio"
        do {
            try await t.connect()
            XCTFail("expected throw")
        } catch {
            XCTAssertEqual(error as? TransportError, .connectFailed("no radio"))
        }
        await c.waitFor(1)
        XCTAssertEqual(c.states, [.disconnected(reason: "no radio")])
        XCTAssertFalse(t.isConnected)
        XCTAssertEqual(t.connectCount, 0)

        t.connectError = nil
        try await t.connect()
        await c.waitFor(3)
        XCTAssertEqual(c.states.suffix(2), [.connecting, .connected])
    }

    func testSimulateDropEmitsReasonBlocksSendAndAllowsReconnect() async throws {
        let t = MockTransport()
        let c = MockEventCollector(t)
        try await t.connect()
        t.simulateDrop(reason: "cable yanked")
        t.simulateDrop(reason: "again")  // already down: no second event
        _ = await c.settled()
        XCTAssertEqual(c.states, [.connecting, .connected, .disconnected(reason: "cable yanked")])
        XCTAssertEqual(t.dropCount, 1)
        do {
            try await t.send(Data([1]))
            XCTFail("expected throw")
        } catch {
            XCTAssertEqual(error as? TransportError, .notConnected)
        }
        // The stream survives the drop and the same transport reconnects.
        try await t.connect()
        await c.waitFor(5)
        XCTAssertEqual(c.states.suffix(2), [.connecting, .connected])
        XCTAssertEqual(t.connectCount, 2)
    }

    func testDriverEventsKeepOrderAcrossKinds() async throws {
        let t = MockTransport()
        let c = MockEventCollector(t)
        try await t.connect()
        let myInfo = Fixtures.myInfo()
        t.emit(myInfo)
        t.emitDebugText("hello")
        t.emitRaw(Data([9, 9]))
        t.simulateDrop(reason: nil)
        await c.waitFor(6)
        XCTAssertEqual(
            Array(c.events.dropFirst(2)),
            [.fromRadio(myInfo.fixtureWire), .debugText("hello"), .fromRadio(Data([9, 9])), .state(.disconnected(reason: nil))])
    }

    func testResponderRepliesAreEmittedInOrder() async throws {
        let t = MockTransport()
        let c = MockEventCollector(t)
        t.responder = { toRadio in
            guard let nonce = Fixtures.wantConfigId(from: toRadio) else { return [] }
            return [
                .debugText("one"), .fromRadio(Fixtures.myInfo()), .rawFromRadio(Data([1])),
                .fromRadio(Fixtures.configComplete(nonce: nonce)),
            ]
        }
        try await t.connect()
        try await t.send(Fixtures.toRadioWantConfig(nonce: 5).fixtureWire)
        await c.waitFor(6)
        XCTAssertEqual(
            Array(c.events.dropFirst(2)),
            [
                .debugText("one"), .fromRadio(Fixtures.myInfo().fixtureWire), .fromRadio(Data([1])),
                .fromRadio(Fixtures.configComplete(nonce: 5).fixtureWire),
            ])
        // Not decodable as wantConfig: the responder returns nothing.
        t.resetSentLog()
        try await t.send(Fixtures.toRadioHeartbeat().fixtureWire)
        let events = await c.settled()
        XCTAssertEqual(events.count, 6)
    }

    func testResponderDisconnectReplyDropsLinkInOrder() async throws {
        let t = MockTransport()
        let c = MockEventCollector(t)
        t.responder = { _ in [.debugText("bye"), .disconnect(reason: "node reset")] }
        try await t.connect()
        try await t.send(Fixtures.toRadioHeartbeat().fixtureWire)
        await c.waitFor(4)
        XCTAssertEqual(Array(c.events.dropFirst(2)), [.debugText("bye"), .state(.disconnected(reason: "node reset"))])
        XCTAssertFalse(t.isConnected)
    }

    func testEmitRepliesPlaysAList() async throws {
        let t = MockTransport()
        let c = MockEventCollector(t)
        t.emit([.debugText("a"), .debugText("b")])
        t.emitReplies([.debugText("c")])
        await c.waitFor(3)
        XCTAssertEqual(c.events, [.debugText("a"), .debugText("b"), .debugText("c")])
    }

    func testWaitForSent() async throws {
        let t = MockTransport()
        try await t.connect()
        let timedOut = await t.waitForSent(count: 1, timeout: 0.05)
        XCTAssertFalse(timedOut)
        Task {
            try? await Task.sleep(nanoseconds: 20_000_000)
            try? await t.send(Fixtures.toRadioHeartbeat().fixtureWire)
        }
        let arrived = await t.waitForSent(count: 1)
        XCTAssertTrue(arrived)
    }

    func testResetSentLog() async throws {
        let t = MockTransport()
        try await t.connect()
        try await t.send(Fixtures.toRadioHeartbeat().fixtureWire)
        t.resetSentLog()
        XCTAssertTrue(t.sent.isEmpty)
        XCTAssertTrue(t.sentToRadio.isEmpty)
    }
}

// MARK: MockNode

final class MockTransportNodeTests: XCTestCase {
    func testHandshakeSequenceAndNonceEcho() async throws {
        let rig = MockRig()
        try await rig.connect()
        try await rig.handshake(nonce: 1234)

        let tags = rig.collector.fromRadios.map(mockTag)
        var expected: [String] = ["myInfo", "nodeInfo", "metadata"]
        expected += Array(repeating: "channel", count: 8)
        expected += Array(repeating: "config", count: 4)
        expected += Array(repeating: "moduleConfig", count: 3)
        expected += Array(repeating: "nodeInfo", count: 3)
        expected += ["complete"]
        XCTAssertEqual(tags, expected)

        let msgs = rig.collector.fromRadios
        XCTAssertEqual(msgs.last?.configCompleteID, 1234)
        // Own entry first, with the "!%08x" id.
        XCTAssertEqual(msgs[0].myInfo.myNodeNum, Fixtures.ownNodeNum)
        XCTAssertEqual(msgs[1].nodeInfo.user.id, "!11110001")
        // Primary crew channel at 0, the rest disabled.
        XCTAssertEqual(msgs[3].channel.role, .primary)
        XCTAssertEqual(msgs[3].channel.settings.psk, Fixtures.crewPsk)
        XCTAssertEqual(msgs[4].channel.role, .disabled)
        XCTAssertEqual(rig.node.wantConfigNonces, [1234])
    }

    func testWrongNonceCompleteComesFirstWhenConfigured() async throws {
        let rig = MockRig()
        rig.node.wrongNonceCompleteFirst = true
        try await rig.connect()
        try await rig.handshake(nonce: 10)
        let completes = rig.collector.fromRadios.filter { mockTag($0) == "complete" }.map(\.configCompleteID)
        XCTAssertEqual(completes, [11, 10])
    }

    func testNeverCompleteOmitsConfigComplete() async throws {
        let rig = MockRig()
        rig.node.neverComplete = true
        try await rig.connect()
        try await rig.handshake()
        let tags = rig.collector.fromRadios.map(mockTag)
        XCTAssertFalse(tags.contains("complete"))
        XCTAssertEqual(tags.first, "myInfo")
    }

    func testNodeCountOtherNodesAndFileInfo() async throws {
        let rig = MockRig()
        rig.node.nodeCount = 10
        rig.node.includeFileInfo = true
        try await rig.connect()
        try await rig.handshake()
        var tags = rig.collector.fromRadios.map(mockTag)
        XCTAssertEqual(tags.filter { $0 == "nodeInfo" }.count, 11)  // own + 10
        XCTAssertEqual(tags.suffix(2), ["fileInfo", "complete"])

        let rig2 = MockRig()
        rig2.node.otherNodes = Fixtures.nodeInfoList(nums: [0xAA, 0xBB])
        try await rig2.connect()
        try await rig2.handshake()
        tags = rig2.collector.fromRadios.map(mockTag)
        XCTAssertEqual(tags.filter { $0 == "nodeInfo" }.count, 3)
        XCTAssertEqual(rig2.collector.fromRadios.filter { mockTag($0) == "nodeInfo" }.map(\.nodeInfo.num).suffix(2), [0xAA, 0xBB])
    }

    func testSettingsAreConfigurable() async throws {
        let rig = MockRig()
        rig.node.myNodeNum = 0xCAFE_0001
        rig.node.firmwareVersion = "9.9.9"
        rig.node.configure { $0.rebootCount = 5 }
        try await rig.connect()
        try await rig.handshake()
        let msgs = rig.collector.fromRadios
        XCTAssertEqual(msgs[0].myInfo.myNodeNum, 0xCAFE_0001)
        XCTAssertEqual(msgs[0].myInfo.rebootCount, 5)
        XCTAssertEqual(msgs[2].metadata.firmwareVersion, "9.9.9")
        XCTAssertEqual(rig.node.rebootCount, 5)
    }

    // MARK: Queue status

    func testQueueStatusEchoesPacketIdWithDefaultModel() async throws {
        let rig = MockRig()
        try await rig.connect()
        try await rig.transport.send(mockOutgoing(id: 99, wantAck: false).fixtureWire)
        await rig.collector.waitFor(3)
        let q = try XCTUnwrap(rig.collector.fromRadios.last).queueStatus
        XCTAssertEqual(q.res, 0)
        XCTAssertEqual(q.free, 16)
        XCTAssertEqual(q.maxlen, 16)
        XCTAssertEqual(q.meshPacketID, 99)
        XCTAssertEqual(rig.node.packetsReceived.map(\.id), [99])
        XCTAssertEqual(rig.node.pendingPacketIds, [99])
    }

    func testQueueFreeZeroAndReject() async throws {
        let rig = MockRig()
        try await rig.connect()
        rig.node.queueFree = 0
        try await rig.transport.send(mockOutgoing(id: 1, wantAck: false).fixtureWire)
        await rig.collector.waitFor(3)
        XCTAssertEqual(rig.collector.fromRadios.last?.queueStatus.free, 0)
        XCTAssertEqual(rig.collector.fromRadios.last?.queueStatus.res, 0)

        rig.node.rejectWith = -1
        try await rig.transport.send(mockOutgoing(id: 2, wantAck: true).fixtureWire)
        await rig.collector.waitFor(4)
        let q = try XCTUnwrap(rig.collector.fromRadios.last).queueStatus
        XCTAssertEqual(q.res, -1)
        XCTAssertEqual(q.meshPacketID, 2)
        // Rejected packets get no routing result, even with an ack policy.
        XCTAssertEqual(rig.node.pendingPacketIds, [1])
    }

    func testIdlessPacketGetsAssignedId() async throws {
        let rig = MockRig()
        try await rig.connect()
        try await rig.transport.send(mockOutgoing(id: 0, wantAck: false).fixtureWire)
        await rig.collector.waitFor(3)
        let id = try XCTUnwrap(rig.collector.fromRadios.last).queueStatus.meshPacketID
        XCTAssertNotEqual(id, 0)
    }

    func testQueueStatusCanBeSuppressed() async throws {
        let rig = MockRig()
        rig.node.sendsQueueStatus = false
        try await rig.connect()
        try await rig.transport.send(mockOutgoing(id: 1).fixtureWire)
        let events = await rig.collector.settled()
        XCTAssertEqual(events.count, 2)
    }

    // MARK: Ack policies

    func testAckAllAcksUnicastFromDestinationAndBroadcastFromRelay() async throws {
        let rig = MockRig()
        rig.node.ackPolicy = .ackAll
        try await rig.connect()
        try await rig.transport.send(mockOutgoing(id: 10, to: 0x77).fixtureWire)
        try await rig.transport.send(mockOutgoing(id: 11).fixtureWire)
        try await rig.transport.send(mockOutgoing(id: 12, wantAck: false).fixtureWire)
        await rig.collector.waitFor(2 + 2 + 2 + 1)
        let msgs = rig.collector.fromRadios
        XCTAssertEqual(msgs.map(mockTag), ["queueStatus", "packet", "queueStatus", "packet", "queueStatus"])
        let a = try mockRouting(msgs[1])
        XCTAssertEqual(a.requestId, 10)
        XCTAssertEqual(a.from, 0x77)
        XCTAssertEqual(a.to, Fixtures.ownNodeNum)
        XCTAssertEqual(a.error, .none)
        let b = try mockRouting(msgs[3])
        XCTAssertEqual(b.requestId, 11)
        XCTAssertEqual(b.from, 0xBEEF_0001)
        XCTAssertTrue(rig.node.pendingPacketIds == [12])
    }

    func testFailAllReportsRoutingError() async throws {
        let rig = MockRig()
        rig.node.ackPolicy = .failAll(.maxRetransmit)
        try await rig.connect()
        try await rig.transport.send(mockOutgoing(id: 20).fixtureWire)
        await rig.collector.waitFor(4)
        let r = try mockRouting(rig.collector.fromRadios[1])
        XCTAssertEqual(r.requestId, 20)
        XCTAssertEqual(r.error, .maxRetransmit)
        XCTAssertEqual(r.from, Fixtures.ownNodeNum)
    }

    func testImplicitAckFromRelayUsesGivenNode() async throws {
        let rig = MockRig()
        rig.node.ackPolicy = .implicitAckFromRelay(0x4242)
        try await rig.connect()
        try await rig.transport.send(mockOutgoing(id: 30, to: 0x77).fixtureWire)
        await rig.collector.waitFor(4)
        let r = try mockRouting(rig.collector.fromRadios[1])
        XCTAssertEqual(r.from, 0x4242)
        XCTAssertEqual(r.requestId, 30)
        XCTAssertEqual(r.error, .none)
    }

    func testNonePolicyNeverAcks() async throws {
        let rig = MockRig()
        try await rig.connect()
        try await rig.transport.send(mockOutgoing(id: 40).fixtureWire)
        let events = await rig.collector.settled()
        XCTAssertEqual(events.count, 3)  // connecting, connected, queueStatus
    }

    func testManualPolicyAckAndFailLater() async throws {
        let rig = MockRig()
        rig.node.ackPolicy = .manual
        try await rig.connect()
        try await rig.transport.send(mockOutgoing(id: 50).fixtureWire)
        try await rig.transport.send(mockOutgoing(id: 51).fixtureWire)
        let before = await rig.collector.settled()
        XCTAssertEqual(before.count, 4)  // queueStatus x2 only
        XCTAssertEqual(rig.node.pendingPacketIds, [50, 51])

        rig.transport.emit(rig.node.ack(packetId: 50))
        rig.transport.emit(rig.node.fail(packetId: 51, error: .noChannel))
        await rig.collector.waitFor(6)
        let msgs = rig.collector.fromRadios
        let ack = try mockRouting(msgs[2])
        XCTAssertEqual(ack.requestId, 50)
        XCTAssertEqual(ack.error, .none)
        let fail = try mockRouting(msgs[3])
        XCTAssertEqual(fail.requestId, 51)
        XCTAssertEqual(fail.error, .noChannel)
        XCTAssertTrue(rig.node.pendingPacketIds.isEmpty)
        // Distinct routing packet ids.
        XCTAssertNotEqual(msgs[2].packet.id, msgs[3].packet.id)
    }

    func testPacketsToWantAckFalseGetNoRoutingResultUnderAckAll() async throws {
        let rig = MockRig()
        rig.node.ackPolicy = .ackAll
        try await rig.connect()
        try await rig.transport.send(mockOutgoing(id: 60, wantAck: false).fixtureWire)
        let events = await rig.collector.settled()
        XCTAssertEqual(events.count, 3)
    }

    // MARK: Misc inputs

    func testHeartbeatAndDisconnectAreCountedWithoutReply() async throws {
        let rig = MockRig()
        try await rig.connect()
        try await rig.transport.send(Fixtures.toRadioHeartbeat().fixtureWire)
        try await rig.transport.send(Fixtures.toRadioHeartbeat(nonce: 3).fixtureWire)
        try await rig.transport.send(Fixtures.toRadioDisconnect().fixtureWire)
        let events = await rig.collector.settled()
        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(rig.node.heartbeatCount, 2)
        XCTAssertEqual(rig.node.disconnectCount, 1)
        XCTAssertEqual(rig.node.received.count, 3)
    }

    func testInjectDeliversFriendPacket() async throws {
        let rig = MockRig()
        try await rig.connect()
        rig.transport.emit(rig.node.inject(from: 0xF00D, id: 777, payload: Data([5, 6])))
        rig.transport.emit(rig.node.hear(Fixtures.textPacket(text: "hi")))
        await rig.collector.waitFor(4)
        let p = try XCTUnwrap(rig.collector.fromRadios.first).packet
        XCTAssertEqual(p.from, 0xF00D)
        XCTAssertEqual(p.id, 777)
        XCTAssertEqual(p.decoded.portnum, .privateApp)
        XCTAssertEqual(p.decoded.payload, Data([5, 6]))
        XCTAssertEqual(rig.collector.fromRadios[1].packet.decoded.payload, Data("hi".utf8))
    }

    // MARK: Restart

    func testRestartDroppingLinkThenFullSequenceWithHigherRebootCount() async throws {
        let rig = MockRig()
        rig.node.ackPolicy = .manual
        try await rig.connect()
        try await rig.handshake(nonce: 1)
        XCTAssertEqual(rig.collector.fromRadios.first?.myInfo.rebootCount, 1)
        try await rig.transport.send(mockOutgoing(id: 5).fixtureWire)
        XCTAssertEqual(rig.node.pendingPacketIds, [5])

        rig.transport.emit(rig.node.restart(.dropLink))
        _ = await rig.collector.settled()
        XCTAssertEqual(rig.collector.states.last, .disconnected(reason: "node rebooted"))
        XCTAssertFalse(rig.transport.isConnected)
        XCTAssertTrue(rig.node.pendingPacketIds.isEmpty)

        try await rig.connect()  // collector.waitFor(2) already satisfied; handshake waits for data
        try await rig.handshake(nonce: 2)
        let infos = rig.collector.fromRadios.filter { mockTag($0) == "myInfo" }
        XCTAssertEqual(infos.map(\.myInfo.rebootCount), [1, 2])
        XCTAssertEqual(rig.collector.fromRadios.last?.configCompleteID, 2)
        XCTAssertEqual(rig.node.wantConfigNonces, [1, 2])
    }

    func testRestartInPlaceKeepsLinkAndAnnouncesRebooted() async throws {
        let rig = MockRig()
        try await rig.connect()
        try await rig.handshake(nonce: 1)
        let n = rig.collector.events.count
        rig.transport.emit(rig.node.restart(.inPlace))
        await rig.collector.waitFor(n + 1)
        XCTAssertEqual(rig.collector.fromRadios.last?.rebooted, true)
        XCTAssertTrue(rig.transport.isConnected)
        XCTAssertEqual(rig.node.rebootCount, 2)

        // The client re-sends want_config and gets the sequence again.
        try await rig.handshake(nonce: 9)
        XCTAssertEqual(rig.collector.fromRadios.last?.configCompleteID, 9)
        let infos = rig.collector.fromRadios.filter { mockTag($0) == "myInfo" }
        XCTAssertEqual(infos.map(\.myInfo.rebootCount), [1, 2])
    }
}

// MARK: Fixtures

final class MockTransportFixtureTests: XCTestCase {
    private func allBuilders() -> [(String, FromRadio)] {
        var all: [(String, FromRadio)] = [
            ("myInfo", Fixtures.myInfo(nodeNum: 0xABCD, rebootCount: 3)),
            ("ownNodeInfo", Fixtures.ownNodeInfo(position: Fixtures.position(), batteryLevel: 55)),
            ("nodeInfo", Fixtures.nodeInfo(position: Fixtures.position(time: 5), batteryLevel: 10)),
            ("nodeInfo-nohops", Fixtures.nodeInfo(hopsAway: nil)),
            ("metadata", Fixtures.metadata(firmwareVersion: "1.2.3")),
            ("channel-primary", Fixtures.channel()),
            ("channel-disabled", Fixtures.channel(index: 3, role: .disabled)),
            ("channel-secondary", Fixtures.channel(index: 1, role: .secondary, name: "x", psk: Data([1]))),
            ("configComplete", Fixtures.configComplete(nonce: 99)),
            ("rebooted", Fixtures.rebooted()),
            ("queueStatus", Fixtures.queueStatus(res: -1, free: 0, maxlen: 16, meshPacketId: 5)),
            ("fileInfo", Fixtures.fileInfo()),
            ("meshPacket", Fixtures.meshPacket(wantAck: true, rxTime: 1_700_000_000)),
            ("positionPacket", Fixtures.positionPacket()),
            ("textPacket", Fixtures.textPacket()),
            ("privateAppPacket", Fixtures.privateAppPacket()),
            ("nodeInfoPacket", Fixtures.nodeInfoPacket()),
            ("telemetryPacket", Fixtures.telemetryPacket()),
            ("encryptedPacket", Fixtures.encryptedPacket()),
            ("routingAck", Fixtures.routingAck(requestId: 42)),
            ("routingFailure", Fixtures.routingFailure(requestId: 42, error: .tooLarge)),
            ("logRecord", Fixtures.logRecord()),
            ("telemetryModule", Fixtures.telemetryModuleConfig()),
        ]
        all += Fixtures.configSamples().enumerated().map { ("config\($0.offset)", $0.element) }
        all += Fixtures.moduleConfigSamples().enumerated().map { ("module\($0.offset)", $0.element) }
        all += Fixtures.nodeInfoList(count: 3).enumerated().map { ("list\($0.offset)", $0.element) }
        all += Fixtures.channelSlots().enumerated().map { ("slot\($0.offset)", $0.element) }
        return all
    }

    func testEveryBuilderRoundTripsThroughTheWire() throws {
        for (name, message) in allBuilders() {
            let parsed = try FromRadio(serializedBytes: message.fixtureWire)
            XCTAssertEqual(parsed, message, name)
            XCTAssertNotNil(message.payloadVariant, "\(name) has no payload")
        }
    }

    func testOwnUserIdFormat() {
        XCTAssertEqual(Fixtures.userId(0x1), "!00000001")
        XCTAssertEqual(Fixtures.userId(0xABCD_EF01), "!abcdef01")
        XCTAssertEqual(Fixtures.ownNodeInfo(num: 0xABCD_EF01).nodeInfo.user.id, "!abcdef01")
    }

    func testRoutingAckAndFailurePayloads() throws {
        let ack = try mockRouting(Fixtures.routingAck(requestId: 1234, from: 7, to: 8))
        XCTAssertEqual(ack.requestId, 1234)
        XCTAssertEqual(ack.from, 7)
        XCTAssertEqual(ack.to, 8)
        XCTAssertEqual(ack.error, .none)
        for error in [Routing.Error.maxRetransmit, .noChannel, .tooLarge] {
            let f = try mockRouting(Fixtures.routingFailure(requestId: 5, error: error))
            XCTAssertEqual(f.error, error)
            XCTAssertEqual(f.requestId, 5)
        }
    }

    func testPacketKindsCarryTheirPortAndPayload() throws {
        let pos = Fixtures.positionPacket(latI: 1, lngI: 2, altitude: 3, time: 4).packet.decoded
        XCTAssertEqual(pos.portnum, .positionApp)
        let p = try Position(serializedBytes: pos.payload)
        XCTAssertEqual([p.latitudeI, p.longitudeI, p.altitude], [1, 2, 3])
        XCTAssertEqual(p.time, 4)

        XCTAssertEqual(Fixtures.privateAppPacket().packet.decoded.portnum.rawValue, MeshKit.privateAppPort)
        XCTAssertEqual(Fixtures.textPacket(text: "yo").packet.decoded.payload, Data("yo".utf8))

        let u = try User(serializedBytes: Fixtures.nodeInfoPacket(from: 0x55).packet.decoded.payload)
        XCTAssertEqual(u.id, "!00000055")

        let t = try Telemetry(serializedBytes: Fixtures.telemetryPacket(batteryLevel: 42).packet.decoded.payload)
        XCTAssertEqual(t.deviceMetrics.batteryLevel, 42)

        let enc = Fixtures.encryptedPacket().packet
        guard case .encrypted? = enc.payloadVariant else { return XCTFail("expected encrypted") }
    }

    func testToRadioInspectors() {
        let sent = [
            Fixtures.toRadioWantConfig(nonce: 3), mockOutgoing(id: 9), Fixtures.toRadioHeartbeat(),
            Fixtures.toRadioWantConfig(nonce: 4),
        ]
        XCTAssertEqual(Fixtures.wantConfigIds(in: sent), [3, 4])
        XCTAssertEqual(Fixtures.packets(in: sent).map(\.id), [9])
        XCTAssertEqual(Fixtures.heartbeats(in: sent).count, 1)
        XCTAssertEqual(Fixtures.wantConfigId(from: sent[0]), 3)
        XCTAssertNil(Fixtures.wantConfigId(from: sent[1]))
        // ToRadio round trip too.
        for t in sent { XCTAssertEqual(try ToRadio(serializedBytes: t.fixtureWire), t) }
    }
}
