import Foundation
import MeshProto
import XCTest
@testable import MeshKit

/// The real Session and DeliveryEngine over `BLETransport` over the fake peripheral,
/// with `MockNode` playing the firmware behind the FromRadio queue.
final class BLEEndToEndRig: @unchecked Sendable {
    static let crewKey = try! CrewKey(bytes: Data(repeating: 0x5A, count: 32))
    static let friend = Fixtures.friendNodeNum

    let clock: ManualClock
    let central: FakeBLECentral
    let node: MockNode
    let meshNode: FakeMeshtasticNode
    let transport: BLETransport
    let session: Session
    let engine: DeliveryEngine
    let cipher = CrewCipher(crewKey: BLEEndToEndRig.crewKey)
    let updates = IntegrationUpdateLog()
    let sessionEvents: SessionCollector<SessionEvent>
    private let inboundIds = IntegrationIdSource(start: 0x0300_0001)
    private let lock = NSLock()
    private var tasks: [Task<Void, Never>] = []

    private init() async {
        clock = ManualClock()
        central = FakeBLECentral()
        node = MockNode()
        node.ackPolicy = .manual
        node.crewPsk = Self.crewKey.channelPSK
        meshNode = FakeMeshtasticNode(node: node, central: central)
        transport = BLETransport(central: central, peripheralID: BLERig.peripheralID, clock: clock)
        let ids = SessionIdSource(start: 5_000)
        session = Session(
            transport: transport, clock: clock, config: SessionConfig(heartbeatIntervalMs: 0),
            random: { 0.5 }, idSource: { ids.take() })
        let nonces = DeliveryNonces()
        engine = DeliveryEngine(
            cipher: CrewCipher(crewKey: Self.crewKey), sender: session, store: InMemoryDeliveryStore(), clock: clock,
            config: DeliveryConfig(), channelIndex: 0, random: { 0.5 }, nonceSource: { nonces.next() })
        sessionEvents = SessionCollector(await session.sessionEvents())
    }

    static func make() async -> BLEEndToEndRig {
        let rig = await BLEEndToEndRig()
        let stream = await rig.engine.updates()
        let log = rig.updates
        let engine = rig.engine
        let packets = await rig.session.receivedPackets()
        rig.lock.withLock {
            rig.tasks.append(Task { for await u in stream { log.append(u) } })
            rig.tasks.append(Task { for await p in packets { await engine.handleInbound(p) } })
        }
        return rig
    }

    var ownNum: UInt32 { node.myNodeNum }

    func start(file: StaticString = #filePath, line: UInt = #line) async {
        await session.start()
        await waitReady(file: file, line: line)
        await engine.start()
    }

    func shutdown() async {
        await engine.stop()
        await session.stop()
        for t in lock.withLock({ tasks }) { t.cancel() }
    }

    // MARK: Waiting

    func isReady() async -> Bool {
        if case .ready = await session.state() { return true }
        return false
    }

    func waitReady(file: StaticString = #filePath, line: UInt = #line) async {
        let ok = await eventually { await self.isReady() }
        let state = await session.state()
        XCTAssertTrue(ok, "session not ready: \(state)", file: file, line: line)
    }

    func waitState(_ msgId: UInt64, _ state: DeliveryState, file: StaticString = #filePath, line: UInt = #line) async {
        let ok = await eventually { await self.engine.message(msgId: msgId)?.state == state }
        let actual = await engine.message(msgId: msgId)?.state
        XCTAssertTrue(ok, "message \(msgId): expected \(state), still \(String(describing: actual))", file: file, line: line)
    }

    /// Advances the shared clock in small steps (the Session's reconnect backoff) until `condition`.
    @discardableResult
    func advance(until condition: @Sendable () async -> Bool, maxMs: Int64 = 10_000) async -> Bool {
        var elapsed: Int64 = 0
        while true {
            if await condition() { return true }
            if elapsed >= maxMs { return false }
            await clock.advance(byMs: 250)
            for _ in 0..<20 { await Task.yield() }
            try? await Task.sleep(nanoseconds: 2_000_000)
            elapsed += 250
        }
    }

    func settle(ms: UInt64 = 40) async {
        for _ in 0..<20 { await Task.yield() }
        try? await Task.sleep(nanoseconds: ms * 1_000_000)
    }

    // MARK: Node side

    /// Mesh packet ids the node received for the text `msgId` (one per attempt).
    func packetIds(for msgId: UInt64) -> [UInt32] {
        node.packetsReceived.compactMap { p in
            guard case .decoded(let data)? = p.payloadVariant,
                  let opened = try? cipher.open(data.payload, fromNode: ownNum),
                  opened.msgId == msgId else { return nil }
            return p.id
        }
    }

    func ack(_ packetId: UInt32) {
        meshNode.push(node.ack(packetId: packetId))
    }

    /// A Receipts envelope from another crew member listing our texts, heard by the node.
    func receipt(for msgIds: [UInt64], from member: UInt32 = BLEEndToEndRig.friend) throws {
        let batch = ReceiptBatch(sentAtMs: clock.nowMs(), receipts: msgIds.map { Receipt(fromNode: ownNum, msgId: $0) })
        let sealed = try cipher.seal(.receipts(batch), fromNode: member)
        meshNode.push(node.inject(from: member, id: inboundIds.take(), portNum: .privateApp, payload: sealed))
    }

    var linkDownLogs: [String] { sessionEvents.logs.filter { $0.hasPrefix("link down") } }
}

final class BLEEndToEndTests: XCTestCase {
    private var rigs: [BLEEndToEndRig] = []

    override func tearDown() async throws {
        for rig in rigs { await rig.shutdown() }
        rigs = []
    }

    private func makeRig() async -> BLEEndToEndRig {
        let rig = await BLEEndToEndRig.make()
        rigs.append(rig)
        return rig
    }

    func testHandshakeAndTrackedTextOverBLE() async throws {
        let rig = await makeRig()
        await rig.start()
        let state = await rig.session.state()
        XCTAssertEqual(state, .ready(myNodeNum: rig.ownNum))
        XCTAssertEqual(rig.node.wantConfigNonces.count, 1)
        XCTAssertTrue(rig.meshNode.notified.allSatisfy { $0 == 0 }, "the config dump notifies 0")

        let sent = try await rig.engine.send(text: "hello over BLE")
        XCTAssertEqual(sent.state, .queued)
        await rig.waitState(sent.msgId, .handedToNode)
        let packetId = try XCTUnwrap(rig.packetIds(for: sent.msgId).first)
        rig.ack(packetId)
        await rig.waitState(sent.msgId, .heardOnMesh)
        try rig.receipt(for: [sent.msgId])
        await rig.waitState(sent.msgId, .delivered)

        XCTAssertEqual(rig.updates.states(of: sent.msgId), [.queued, .handedToNode, .heardOnMesh, .delivered])
        let stored = await rig.engine.message(msgId: sent.msgId)
        let record = try XCTUnwrap(stored)
        XCTAssertEqual(record.deliveredTo, [BLEEndToEndRig.friend])
        XCTAssertEqual(record.attempts, 1)
        XCTAssertEqual(rig.central.connectCalls, 1)
        XCTAssertTrue(rig.linkDownLogs.isEmpty, "\(rig.linkDownLogs)")
        let h = try XCTUnwrap(rig.central.current)
        XCTAssertEqual(h.maxInFlight(.read), 1)
        XCTAssertEqual(h.maxInFlight(.write), 1)
        XCTAssertEqual(h.busyRejections, 0)
        XCTAssertTrue(h.writes.allSatisfy { $0.type == .withResponse })
        XCTAssertGreaterThan(rig.meshNode.counterValue, 0)
    }

    func testLinkDropMidwayReconnectsReHandshakesAndTheQueueResumes() async throws {
        let rig = await makeRig()
        await rig.start()
        let first = try await rig.engine.send(text: "before the drop")
        await rig.waitState(first.msgId, .handedToNode)
        let h1 = try XCTUnwrap(rig.central.current)

        h1.dropLink(reason: "out of range")
        let down = await eventually {
            if case .waitingToReconnect = await rig.session.state() { return true } else { return false }
        }
        XCTAssertTrue(down, "session did not notice the drop")
        XCTAssertEqual(rig.linkDownLogs, ["link down: out of range"])

        let second = try await rig.engine.send(text: "queued while down")
        await rig.settle()
        let waiting = await rig.engine.message(msgId: second.msgId)?.state
        XCTAssertEqual(waiting, .queued)
        let writesOnOldLink = h1.writes.count

        let back = await rig.advance(until: { await rig.isReady() })
        XCTAssertTrue(back, "never reconnected")
        XCTAssertEqual(rig.central.connectCalls, 2)
        XCTAssertEqual(rig.node.wantConfigNonces.count, 2, "a fresh handshake on the new link")
        let h2 = try XCTUnwrap(rig.central.current)
        XCTAssertFalse(h1 === h2)

        await rig.waitState(second.msgId, .handedToNode)
        XCTAssertEqual(h1.writes.count, writesOnOldLink, "nothing written to the dead handle")
        let packetId = try XCTUnwrap(rig.packetIds(for: second.msgId).last)
        rig.ack(packetId)
        await rig.waitState(second.msgId, .heardOnMesh)

        try rig.receipt(for: [first.msgId, second.msgId])
        await rig.waitState(first.msgId, .delivered)
        await rig.waitState(second.msgId, .delivered)
        XCTAssertEqual(rig.updates.states(of: first.msgId), [.queued, .handedToNode, .delivered])
        XCTAssertEqual(rig.updates.states(of: second.msgId), [.queued, .handedToNode, .heardOnMesh, .delivered])
        XCTAssertEqual(rig.central.connectCalls, 2)
        XCTAssertEqual(rig.linkDownLogs.count, 1)
    }

    func testInPlaceRestartWithZeroNotificationsDoesNotReconnect() async throws {
        let rig = await makeRig()
        await rig.start()
        let first = try await rig.engine.send(text: "before the restart")
        await rig.waitState(first.msgId, .handedToNode)
        rig.ack(try XCTUnwrap(rig.packetIds(for: first.msgId).first))
        await rig.waitState(first.msgId, .heardOnMesh)
        let highest = rig.meshNode.counterValue
        XCTAssertGreaterThan(highest, 0)
        let notifiedBefore = rig.meshNode.notified.count

        rig.meshNode.restartInPlace()
        let rehandshake = await eventually { rig.node.wantConfigNonces.count == 2 }
        XCTAssertTrue(rehandshake, "no re-handshake after rebooted")
        let readyAgain = await rig.sessionEvents.waitForHandshakeCompletes(2)
        XCTAssertTrue(readyAgain)
        await rig.waitReady()
        let afterRestart = Array(rig.meshNode.notified.dropFirst(notifiedBefore))
        XCTAssertFalse(afterRestart.isEmpty)
        XCTAssertTrue(afterRestart.allSatisfy { $0 == 0 }, "restart notice and dump notify 0: \(afterRestart)")

        let second = try await rig.engine.send(text: "after the restart")
        await rig.waitState(second.msgId, .handedToNode)
        XCTAssertGreaterThan(rig.meshNode.counterValue, highest)
        try rig.receipt(for: [first.msgId, second.msgId])
        await rig.waitState(second.msgId, .delivered)
        await rig.settle()

        XCTAssertEqual(rig.central.connectCalls, 1, "zero FromNum notifications must not cause a reconnect")
        XCTAssertTrue(rig.linkDownLogs.isEmpty, "\(rig.linkDownLogs)")
        XCTAssertTrue(try XCTUnwrap(rig.central.current).isConnected)
    }

    func testRestartThatResetsTheCounterReconnectsOnceThenSettles() async throws {
        let rig = await makeRig()
        rig.meshNode.resetCounterOnRestart = true
        await rig.start()
        let first = try await rig.engine.send(text: "before the reboot")
        await rig.waitState(first.msgId, .handedToNode)
        rig.ack(try XCTUnwrap(rig.packetIds(for: first.msgId).first))
        await rig.waitState(first.msgId, .heardOnMesh)
        XCTAssertEqual(rig.meshNode.counterValue, 2)

        rig.meshNode.restartInPlace()
        let readyAgain = await rig.sessionEvents.waitForHandshakeCompletes(2)
        XCTAssertTrue(readyAgain, "no in-place re-handshake")
        await rig.waitReady()
        XCTAssertEqual(rig.central.connectCalls, 1, "the zero notifications alone must not drop the link")

        // The first counted message after the boot is 1 < 2: the transport sees the reboot.
        let second = try await rig.engine.send(text: "after the reboot")
        let dropped = await eventually { rig.linkDownLogs.count == 1 }
        XCTAssertTrue(dropped, "a lower FromNum must drop the link")
        XCTAssertEqual(rig.linkDownLogs.first, "link down: node rebooted (FromNum went from 2 to 1)")

        let back = await rig.advance(until: { await rig.isReady() })
        XCTAssertTrue(back, "never reconnected")
        await rig.waitState(second.msgId, .handedToNode)
        rig.ack(try XCTUnwrap(rig.packetIds(for: second.msgId).last))
        await rig.waitState(second.msgId, .heardOnMesh)

        // More traffic and time: the new link must stay up.
        for i in 0..<3 { rig.meshNode.push(rig.node.inject(id: 0x0400_0001 + UInt32(i))) }
        await rig.advance(until: { false }, maxMs: 3_000)
        await rig.settle()
        XCTAssertEqual(rig.central.connectCalls, 2, "reconnect loop")
        XCTAssertEqual(rig.linkDownLogs.count, 1)
        let state = await rig.session.state()
        XCTAssertEqual(state, .ready(myNodeNum: rig.ownNum))
    }
}
