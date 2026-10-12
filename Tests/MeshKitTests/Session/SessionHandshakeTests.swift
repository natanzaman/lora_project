import XCTest
import MeshProto
import SwiftProtobuf
@testable import MeshKit

private func sessionTag(_ event: SessionEvent) -> String {
    switch event {
    case .state(let s): return "state:\(s)"
    case .handshakeComplete: return "handshakeComplete"
    case .nodeUpdated: return "nodeUpdated"
    case .nodesReloaded: return "nodesReloaded"
    case .position: return "position"
    case .packet: return "packet"
    case .queueStatus: return "queueStatus"
    case .debugText: return "debugText"
    case .log: return "log"
    case .note: return "note"
    }
}

private final class SessionCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int {
        lock.lock(); defer { lock.unlock() }
        value += 1
        return value
    }
}

private func isMyInfo(_ reply: MockTransport.Reply) -> Bool {
    if case .fromRadio(let m) = reply, case .myInfo? = m.payloadVariant { return true }
    return false
}

private func nodeByNum(_ nodes: [MeshNode], _ num: UInt32) -> MeshNode? {
    nodes.first { $0.num == num }
}

// MARK: Config

final class SessionConfigTests: XCTestCase {
    func testDefaultsAreTheDocumentedConstants() {
        let c = SessionConfig()
        XCTAssertEqual(c.handshakeTimeoutMs, 30_000)
        XCTAssertEqual(c.reconnectBaseDelayMs, 1_000)
        XCTAssertEqual(c.reconnectFactor, 2)
        XCTAssertEqual(c.reconnectMaxDelayMs, 30_000)
        XCTAssertEqual(c.reconnectJitterFraction, 0.25)
        XCTAssertEqual(c.heartbeatIntervalMs, 300_000)
        XCTAssertEqual(c.queueWaitTimeoutMs, 30_000)
        XCTAssertEqual(c.pendingResultExpiryMs, 600_000)
        XCTAssertEqual(c.maxPendingResults, 256)
        XCTAssertTrue(c.autoReconnect)
    }

    func testBackoffSequenceAndCap() {
        let c = SessionConfig()
        let delays = (1...8).map { c.reconnectDelayMs(attempt: $0, random: 0.5) }
        XCTAssertEqual(delays, [1000, 2000, 4000, 8000, 16000, 30000, 30000, 30000])
        XCTAssertEqual(c.reconnectDelayMs(attempt: 5000, random: 0.5), 30_000)  // pow overflow
    }

    func testJitterBounds() {
        let c = SessionConfig()
        XCTAssertEqual(c.reconnectDelayMs(attempt: 1, random: 0), 750)
        XCTAssertEqual(c.reconnectDelayMs(attempt: 1, random: 1), 1250)
        XCTAssertEqual(c.reconnectDelayMs(attempt: 2, random: 0), 1500)
        // Applied after the cap, as specified.
        XCTAssertEqual(c.reconnectDelayMs(attempt: 10, random: 1), 37_500)
        XCTAssertEqual(c.reconnectDelayMs(attempt: 10, random: 0), 22_500)
        XCTAssertEqual(SessionConfig(reconnectBaseDelayMs: 0).reconnectDelayMs(attempt: 3, random: 0.9), 0)
    }
}

// MARK: Handshake

final class SessionHandshakeTests: XCTestCase {
    func testHandshakeReachesReadyWithNodeDB() async throws {
        let rig = await SessionRig.make()
        await rig.startAndWaitReady()

        let state = await rig.session.state()
        XCTAssertEqual(state, .ready(myNodeNum: Fixtures.ownNodeNum))
        XCTAssertEqual(rig.node.wantConfigNonces, [1000])

        let nodes = await rig.session.nodes()
        XCTAssertEqual(nodes.count, 4)  // own + 3
        XCTAssertEqual(nodes.map(\.num), nodes.map(\.num).sorted())
        XCTAssertEqual(nodes.filter(\.isMe).map(\.num), [Fixtures.ownNodeNum])

        let me = try XCTUnwrap(nodeByNum(nodes, Fixtures.ownNodeNum))
        XCTAssertEqual(
            me.user, MeshUser(id: "!11110001", longName: "Mock Own", shortName: "OWN1", hwModel: "TBEAM"))
        XCTAssertNil(me.lastHeardMs)
        XCTAssertNil(me.snr)
        XCTAssertNil(me.hopsAway)

        let friend = try XCTUnwrap(nodeByNum(nodes, 0x3000_0002))
        XCTAssertFalse(friend.isMe)
        XCTAssertEqual(friend.user?.longName, "Node 0002")
        XCTAssertEqual(friend.user?.shortName, "0002")
        XCTAssertEqual(friend.user?.id, "!30000002")
        XCTAssertEqual(friend.lastHeardMs, 1_700_000_001_000)
        XCTAssertEqual(friend.snr, 6.5)
        XCTAssertEqual(friend.hopsAway, 1)
        XCTAssertNil(friend.position)
        XCTAssertNil(friend.batteryLevel)

        let summary = await rig.session.myNode()
        XCTAssertEqual(
            summary,
            MyNodeSummary(
                nodeNum: Fixtures.ownNodeNum, rebootCount: 1, firmwareVersion: "2.8.1.mock", hwModel: "TBEAM"))
        await rig.stop()
    }

    func testChannelsAreSummarisedWithoutKeys() async throws {
        let rig = await SessionRig.make()
        await rig.startAndWaitReady()
        let channels = await rig.session.channels()
        XCTAssertEqual(channels.count, 8)
        XCTAssertEqual(channels[0], ChannelSummary(index: 0, role: "PRIMARY", name: "crew", hasPsk: true))
        XCTAssertEqual(channels[1], ChannelSummary(index: 1, role: "DISABLED", name: "", hasPsk: false))
        XCTAssertEqual(channels.map(\.index), Array(0..<8))
        await rig.stop()

        let rig2 = await SessionRig.make()
        rig2.node.crewPsk = Data()
        await rig2.startAndWaitReady()
        let noPsk = await rig2.session.channels()
        XCTAssertEqual(noPsk[0].hasPsk, false)
        await rig2.stop()
    }

    func testNodeDBPositionsAndBattery() async throws {
        let rig = await SessionRig.make()
        rig.node.ownPosition = Fixtures.position(time: 1_700_000_100)
        rig.node.ownBatteryLevel = 87
        var friendMetrics = Fixtures.nodeInfo(
            num: 0xAA, position: Fixtures.position(latI: 100_000_000, lngI: 200_000_000, altitude: -5), batteryLevel: 101)
        friendMetrics.nodeInfo.deviceMetrics.channelUtilization = 12.5
        friendMetrics.nodeInfo.deviceMetrics.airUtilTx = 1.25
        rig.node.otherNodes = [friendMetrics, Fixtures.nodeInfo(num: 0xBB, position: Fixtures.position(latI: 0, lngI: 0))]
        await rig.startAndWaitReady()

        let nodes = await rig.session.nodes()
        let me = try XCTUnwrap(nodeByNum(nodes, Fixtures.ownNodeNum))
        let pos = try XCTUnwrap(me.position)
        XCTAssertEqual(pos.nodeNum, Fixtures.ownNodeNum)
        XCTAssertEqual(pos.lat, 37.422, accuracy: 1e-9)
        XCTAssertEqual(pos.lng, -122.084, accuracy: 1e-9)
        XCTAssertEqual(pos.altitudeM, 12)
        XCTAssertEqual(pos.fixTimeMs, 1_700_000_100_000)
        XCTAssertEqual(pos.receivedAtMs, rig.clock.nowMs())
        XCTAssertEqual(me.batteryLevel, 87)
        XCTAssertEqual(me.voltage, 4.05)

        let a = try XCTUnwrap(nodeByNum(nodes, 0xAA))
        XCTAssertEqual(a.position?.lat ?? 0, 10.0, accuracy: 1e-9)
        XCTAssertEqual(a.position?.lng ?? 0, 20.0, accuracy: 1e-9)
        XCTAssertEqual(a.position?.altitudeM, -5)
        XCTAssertEqual(a.batteryLevel, 101)
        XCTAssertEqual(a.channelUtilization, 12.5)
        XCTAssertEqual(a.airUtilTx, 1.25)
        // 0/0 is "no fix yet", not a position.
        XCTAssertNil(try XCTUnwrap(nodeByNum(nodes, 0xBB)).position)

        // Only our own position is announced at handshake time.
        await rig.events.waitForReadyEvent()
        XCTAssertEqual(rig.events.positions.map(\.nodeNum), [Fixtures.ownNodeNum])
        await rig.stop()
    }

    func testEventOrderAtHandshake() async throws {
        let rig = await SessionRig.make()
        rig.node.ownPosition = Fixtures.position()
        await rig.startAndWaitReady()
        await rig.events.waitForReadyEvent()

        let tags = rig.events.nonLog.map(sessionTag)
        XCTAssertEqual(
            tags,
            [
                "state:stopped", "state:connecting", "state:handshaking", "nodesReloaded", "position",
                "handshakeComplete", "state:ready(myNodeNum: 286326785)",
            ])
        // Staged nodes are never announced one by one.
        XCTAssertTrue(rig.events.nodeUpdates.isEmpty)
        if case .nodesReloaded(let nodes)? = rig.events.items.first(where: {
            if case .nodesReloaded = $0 { return true } else { return false }
        }) {
            XCTAssertEqual(nodes.count, 4)
        } else {
            XCTFail("no nodesReloaded")
        }
        await rig.stop()
    }

    func testPacketSenderStateFollowsSession() async throws {
        let rig = await SessionRig.make()
        await rig.senderEvents.waitForCount(1)
        XCTAssertEqual(rig.senderEvents.items.first, .state(.unavailable))
        await rig.startAndWaitReady()
        await rig.senderEvents.wait { $0.contains(.state(.ready(myNodeNum: Fixtures.ownNodeNum))) }
        XCTAssertEqual(
            rig.senderEvents.items, [.state(.unavailable), .state(.ready(myNodeNum: Fixtures.ownNodeNum))])

        // A late subscriber starts from the current state.
        let late = SessionCollector(await rig.session.events())
        await late.waitForCount(1)
        XCTAssertEqual(late.items, [.state(.ready(myNodeNum: Fixtures.ownNodeNum))])

        await rig.stop()
        await rig.senderEvents.wait { $0.last == .state(.unavailable) && $0.count == 3 }
        XCTAssertEqual(rig.senderEvents.items.last, .state(.unavailable))
        let afterStop = SessionCollector(await rig.session.events())
        await afterStop.waitForCount(1)
        XCTAssertEqual(afterStop.items, [.state(.unavailable)])
    }

    func testSessionEventsFirstElementIsCurrentState() async throws {
        let rig = await SessionRig.make()
        await rig.events.waitForCount(1)
        XCTAssertEqual(rig.events.items.first, .state(.stopped))
        await rig.startAndWaitReady()
        let late = SessionCollector(await rig.session.sessionEvents())
        await late.waitForCount(1)
        XCTAssertEqual(late.items.first, .state(.ready(myNodeNum: Fixtures.ownNodeNum)))
        await rig.stop()
    }

    func testStaleNonceCompleteIsIgnored() async throws {
        let rig = await SessionRig.make()
        rig.node.wrongNonceCompleteFirst = true
        await rig.startAndWaitReady()
        await rig.events.waitForHandshakeCompletes(1)
        XCTAssertEqual(rig.events.handshakeCompletes.count, 1)
        XCTAssertTrue(rig.events.hasLog(containing: "ignored config_complete with nonce 1001"))
        await rig.stop()
    }

    func testStaleCompleteWhileReadyIsLogged() async throws {
        let rig = await SessionRig.make()
        await rig.startAndWaitReady()
        rig.emit([.fromRadio(Fixtures.configComplete(nonce: 555))])
        await rig.events.waitForLog("no handshake in progress")
        XCTAssertEqual(rig.events.handshakeCompletes.count, 1)
        let state = await rig.session.state()
        XCTAssertEqual(state, .ready(myNodeNum: Fixtures.ownNodeNum))
        await rig.stop()
    }

    func testSpecialNoncesAreNeverUsed() async throws {
        let ids = SessionIdSource(script: [69420, 69421, 0, 1234, 4321])
        let rig = await SessionRig.make(ids: ids)
        await rig.startAndWaitReady()
        XCTAssertEqual(rig.node.wantConfigNonces, [1234])
        // The next value is a packet id, untouched by the nonce search.
        let id = try await rig.sendPacket()
        XCTAssertEqual(id, 4321)
        await rig.stop()
    }

    func testIdsAreInjectable() async throws {
        let rig = await SessionRig.make(ids: SessionIdSource(script: [7, 8, 9]))
        await rig.startAndWaitReady()
        XCTAssertEqual(rig.node.wantConfigNonces, [7])
        let a = try await rig.sendPacket()
        let b = try await rig.sendPacket()
        XCTAssertEqual([a, b], [8, 9])
        await rig.stop()
    }

    func testHandshakeDoesNotDependOnMessageOrder() async throws {
        let rig = await SessionRig.make()
        let node = rig.node
        // my_info arrives last, right before the complete.
        rig.transport.responder = { toRadio in
            var replies = node.respond(to: toRadio)
            guard Fixtures.wantConfigId(from: toRadio) != nil else { return replies }
            let infos = replies.filter(isMyInfo)
            replies.removeAll(where: isMyInfo)
            replies.insert(contentsOf: infos, at: replies.count - 1)
            return replies
        }
        await rig.startAndWaitReady()
        let nodes = await rig.session.nodes()
        XCTAssertEqual(nodes.filter(\.isMe).map(\.num), [Fixtures.ownNodeNum])
        XCTAssertEqual(nodes.count, 4)
        let channelCount = await rig.session.channels().count
        XCTAssertEqual(channelCount, 8)
        await rig.stop()
    }

    func testOwnNodeEntryExistsEvenWithoutItsNodeInfo() async throws {
        let rig = await SessionRig.make()
        let node = rig.node
        rig.transport.responder = { toRadio in
            var replies = node.respond(to: toRadio)
            // Drop the own NodeInfo (the second message).
            if Fixtures.wantConfigId(from: toRadio) != nil { replies.remove(at: 1) }
            return replies
        }
        await rig.startAndWaitReady()
        let nodes = await rig.session.nodes()
        let me = try XCTUnwrap(nodeByNum(nodes, Fixtures.ownNodeNum))
        XCTAssertTrue(me.isMe)
        XCTAssertNil(me.user)
        await rig.stop()
    }

    func testIgnoredHandshakeContentDoesNotDisturb() async throws {
        let rig = await SessionRig.make()
        rig.node.includeFileInfo = true
        rig.node.nodeCount = 10
        await rig.startAndWaitReady()
        let nodes = await rig.session.nodes()
        XCTAssertEqual(nodes.count, 11)
        await rig.stop()
    }

    func testDataPacketsDuringHandshakeAreProcessedNormally() async throws {
        let rig = await SessionRig.make()
        let node = rig.node
        rig.transport.responder = { toRadio in
            var replies = node.respond(to: toRadio)
            guard Fixtures.wantConfigId(from: toRadio) != nil else { return replies }
            replies.insert(contentsOf: node.inject(from: 0xF00D, id: 77, payload: Data([9])), at: 4)
            replies.insert(contentsOf: node.hear(Fixtures.positionPacket(from: 0xF00D, id: 78)), at: 5)
            return replies
        }
        await rig.startAndWaitReady()
        await rig.received.waitForCount(2)
        XCTAssertEqual(rig.received.items.map(\.id), [77, 78])
        XCTAssertEqual(rig.received.items.first?.payload, Data([9]))
        XCTAssertEqual(rig.events.positions.filter { $0.nodeNum == 0xF00D }.count, 1)
        XCTAssertTrue(rig.events.nodeUpdates.contains { $0.num == 0xF00D })
        // The node's DB replaces ours, but what we heard meanwhile is not lost.
        let nodes = await rig.session.nodes()
        let heard = try XCTUnwrap(nodeByNum(nodes, 0xF00D))
        XCTAssertNotNil(heard.position)
        XCTAssertEqual(nodes.count, 5)
        await rig.stop()
    }

    func testMalformedBytesDuringHandshakeAreSkipped() async throws {
        let rig = await SessionRig.make()
        let node = rig.node
        rig.transport.responder = { toRadio in
            var replies = node.respond(to: toRadio)
            if Fixtures.wantConfigId(from: toRadio) != nil { replies.insert(.rawFromRadio(Data([0xFF, 0xFF, 0xFF])), at: 2) }
            return replies
        }
        await rig.startAndWaitReady()
        XCTAssertTrue(rig.events.hasLog(containing: "malformed FromRadio"))
        XCTAssertEqual(rig.transport.connectCount, 1)
        await rig.stop()
    }

    // MARK: Failed handshakes

    func testMissingMyInfoFailsHandshakeThenReconnects() async throws {
        let rig = await SessionRig.make()
        let node = rig.node
        let counter = SessionCounter()
        rig.transport.responder = { toRadio in
            var replies = node.respond(to: toRadio)
            if Fixtures.wantConfigId(from: toRadio) != nil, counter.next() == 1 { replies.removeAll(where: isMyInfo) }
            return replies
        }
        await rig.start()
        await rig.waitState(.waitingToReconnect(attempt: 1))
        XCTAssertTrue(rig.events.hasLog(containing: "without my_info"))
        XCTAssertEqual(rig.transport.disconnectCount, 1)
        XCTAssertEqual(rig.events.handshakeCompletes.count, 0)

        _ = await rig.clock.waitForSleepers(1)
        await rig.advance(999)
        let still = await rig.session.state()
        XCTAssertEqual(still, .waitingToReconnect(attempt: 1))
        await rig.advance(1)
        await rig.waitReady()
        XCTAssertEqual(rig.events.handshakeCompletes.count, 1)
        XCTAssertEqual(rig.node.wantConfigNonces, [1000, 1001])
        await rig.stop()
    }

    func testHandshakeTimeoutThenReconnectWithExactBackoff() async throws {
        let rig = await SessionRig.make()
        rig.node.neverComplete = true
        await rig.start()
        let delays: [Int64] = [1000, 2000, 4000, 8000, 16000, 30000, 30000]
        for (i, delay) in delays.enumerated() {
            let attempt = i + 1
            await sessionAssertTrue(await rig.waitForHandshakes(attempt), "handshake \(attempt) never started")
            await sessionAssertTrue(await rig.clock.waitForSleepers(1))
            await rig.advance(29_999)
            let mid = await rig.session.state()
            XCTAssertEqual(mid, .handshaking, "attempt \(attempt)")
            await rig.advance(1)
            await rig.waitState(.waitingToReconnect(attempt: attempt))
            XCTAssertEqual(rig.transport.disconnectCount, attempt)
            await sessionAssertTrue(await rig.clock.waitForSleepers(1))
            await rig.advance(delay - 1)
            let waiting = await rig.session.state()
            XCTAssertEqual(waiting, .waitingToReconnect(attempt: attempt), "attempt \(attempt), delay \(delay)")
            await rig.advance(1)
        }
        await sessionAssertTrue(await rig.waitForHandshakes(delays.count + 1))
        XCTAssertEqual(Set(rig.node.wantConfigNonces).count, delays.count + 1)  // a new nonce every time
        await rig.stop()
    }

    func testHandshakeTimeoutIsCancelledByCompletion() async throws {
        let rig = await SessionRig.make()
        await rig.startAndWaitReady()
        XCTAssertEqual(rig.clock.sleeperCount, 0)  // no heartbeat in the quiet config, timer gone
        await rig.advance(1_000_000)
        let state = await rig.session.state()
        XCTAssertEqual(state, .ready(myNodeNum: Fixtures.ownNodeNum))
        XCTAssertEqual(rig.transport.disconnectCount, 0)
        await rig.stop()
    }

    func testWantConfigWriteFailureReconnects() async throws {
        let rig = await SessionRig.make()
        rig.transport.writeError = "pipe closed"
        await rig.start()
        await rig.waitState(.waitingToReconnect(attempt: 1))
        XCTAssertTrue(rig.events.hasLog(containing: "want_config write failed: pipe closed"))
        rig.transport.writeError = nil
        _ = await rig.clock.waitForSleepers(1)
        await rig.advance(1000)
        await rig.waitReady()
        await rig.stop()
    }
}

// MARK: Reconnect and lifecycle

final class SessionReconnectTests: XCTestCase {
    func testConnectFailureRetries() async throws {
        let rig = await SessionRig.make()
        rig.transport.connectError = "no radio"
        await rig.start()
        await rig.waitState(.waitingToReconnect(attempt: 1))
        XCTAssertTrue(rig.events.hasLog(containing: "connect failed: no radio"))
        await sessionAssertTrue(await rig.clock.waitForSleepers(1))
        await rig.advance(1000)  // retries, fails again, longer wait
        await rig.waitState(.waitingToReconnect(attempt: 2))
        rig.transport.connectError = nil
        await sessionAssertTrue(await rig.clock.waitForSleepers(1))
        await rig.advance(1999)
        let before = await rig.session.state()
        XCTAssertEqual(before, .waitingToReconnect(attempt: 2))
        await rig.advance(1)
        await rig.waitReady()
        XCTAssertEqual(rig.transport.connectCount, 1)
        await rig.stop()
    }

    func testJitterExtremesShapeTheDelay() async throws {
        let random = SessionRandomSource(0)
        let rig = await SessionRig.make(random: random)
        rig.transport.connectError = "x"
        await rig.start()
        await rig.waitState(.waitingToReconnect(attempt: 1))
        await sessionAssertTrue(await rig.clock.waitForSleepers(1))
        await rig.advance(749)  // 1000 * 0.75
        let still = await rig.session.state()
        XCTAssertEqual(still, .waitingToReconnect(attempt: 1))
        random.value = 1.0  // read when attempt 2 fails
        await rig.advance(1)
        await rig.waitState(.waitingToReconnect(attempt: 2))
        await sessionAssertTrue(await rig.clock.waitForSleepers(1))
        await rig.advance(2499)  // 2000 * 1.25
        let still2 = await rig.session.state()
        XCTAssertEqual(still2, .waitingToReconnect(attempt: 2))
        rig.transport.connectError = nil
        await rig.advance(1)
        await rig.waitReady()
        await rig.stop()
    }

    func testAttemptCounterResetsAfterSuccessfulHandshake() async throws {
        let rig = await SessionRig.make()
        rig.transport.connectError = "x"
        await rig.start()
        await rig.waitState(.waitingToReconnect(attempt: 1))
        await sessionAssertTrue(await rig.clock.waitForSleepers(1))
        await rig.advance(1000)
        await rig.waitState(.waitingToReconnect(attempt: 2))
        rig.transport.connectError = nil
        await sessionAssertTrue(await rig.clock.waitForSleepers(1))
        await rig.advance(2000)
        await rig.waitReady()

        rig.transport.simulateDrop(reason: "walked away")
        await rig.waitState(.waitingToReconnect(attempt: 1))  // not 3
        await sessionAssertTrue(await rig.clock.waitForSleepers(1))
        await rig.advance(999)
        let still = await rig.session.state()
        XCTAssertEqual(still, .waitingToReconnect(attempt: 1))
        await rig.advance(1)
        await rig.events.waitForHandshakeCompletes(2)
        await rig.waitReady()
        await rig.stop()
    }

    func testMereConnectDoesNotResetAttempts() async throws {
        let rig = await SessionRig.make()
        rig.node.neverComplete = true
        await rig.start()
        await sessionAssertTrue(await rig.waitForHandshakes(1))
        _ = await rig.clock.waitForSleepers(1)
        await rig.advance(30_000)
        await rig.waitState(.waitingToReconnect(attempt: 1))
        _ = await rig.clock.waitForSleepers(1)
        await rig.advance(1000)  // connects fine, handshake never completes
        await sessionAssertTrue(await rig.waitForHandshakes(2))
        _ = await rig.clock.waitForSleepers(1)
        await rig.advance(30_000)
        await rig.waitState(.waitingToReconnect(attempt: 2))
        await rig.stop()
    }

    func testAutoReconnectFalseStopsAfterFailedConnect() async throws {
        let rig = await SessionRig.make(config: SessionConfig(heartbeatIntervalMs: 0, autoReconnect: false))
        rig.transport.connectError = "no radio"
        await rig.start()
        await rig.waitState(.stopped)
        XCTAssertEqual(rig.clock.sleeperCount, 0)
        XCTAssertFalse(rig.events.states.contains { if case .waitingToReconnect = $0 { return true } else { return false } })

        // Usable again.
        rig.transport.connectError = nil
        await rig.startAndWaitReady()
        await rig.stop()
    }

    func testAutoReconnectFalseStopsAfterDropAndFailsPending() async throws {
        let rig = await SessionRig.make(config: SessionConfig(heartbeatIntervalMs: 0, autoReconnect: false))
        rig.node.ackPolicy = .manual
        await rig.startAndWaitReady()
        let id = try await rig.sendPacket()
        await rig.senderEvents.waitForOutcome(id, .handedToNode)
        rig.transport.simulateDrop(reason: "cable")
        await rig.waitState(.stopped)
        await rig.senderEvents.waitForOutcome(id, .linkLost)
        XCTAssertEqual(rig.senderEvents.outcomes(for: id), [.handedToNode, .linkLost])
        XCTAssertEqual(rig.clock.sleeperCount, 0)
        XCTAssertEqual(rig.transport.connectCount, 1)
        await rig.settle()
        XCTAssertEqual(rig.transport.connectCount, 1)  // no retry
    }

    func testAutoReconnectFalseAfterHandshakeTimeout() async throws {
        let rig = await SessionRig.make(config: SessionConfig(heartbeatIntervalMs: 0, autoReconnect: false))
        rig.node.neverComplete = true
        await rig.start()
        await sessionAssertTrue(await rig.clock.waitForSleepers(1))
        await rig.advance(30_000)
        await rig.waitState(.stopped)
        XCTAssertEqual(rig.transport.disconnectCount, 1)
    }

    func testCableDropFailsPendingReconnectsAndReplacesNodeDB() async throws {
        let rig = await SessionRig.make()
        rig.node.ackPolicy = .manual
        await rig.startAndWaitReady()
        let id = try await rig.sendPacket()
        await rig.senderEvents.waitForOutcome(id, .handedToNode)
        let oldNodes = await rig.session.nodes()
        XCTAssertEqual(oldNodes.count, 4)

        rig.node.otherNodes = Fixtures.nodeInfoList(nums: [0xAA, 0xBB])
        rig.emit(rig.node.restart(.dropLink))
        await rig.waitState(.waitingToReconnect(attempt: 1))
        await rig.senderEvents.waitForOutcome(id, .linkLost)

        // PacketSender goes unavailable before the linkLost result.
        let items = rig.senderEvents.items
        let ready = try XCTUnwrap(items.firstIndex(of: .state(.ready(myNodeNum: Fixtures.ownNodeNum))))
        let lost = try XCTUnwrap(items.firstIndex(of: .result(packetId: id, outcome: .linkLost)))
        XCTAssertTrue(items[(ready + 1)..<lost].contains(.state(.unavailable)))

        await sessionAssertTrue(await rig.clock.waitForSleepers(1))
        await rig.advance(999)
        let still = await rig.session.state()
        XCTAssertEqual(still, .waitingToReconnect(attempt: 1))
        await rig.advance(1)
        await rig.events.waitForHandshakeCompletes(2)
        await rig.waitReady()

        XCTAssertEqual(rig.node.wantConfigNonces, [1000, 1002])  // 1001 was the packet id
        let nodes = await rig.session.nodes()
        XCTAssertEqual(nodes.map(\.num), [0xAA, 0xBB, Fixtures.ownNodeNum])
        XCTAssertEqual(rig.events.handshakeCompletes.last?.rebootCount, 2)
        XCTAssertEqual(rig.transport.connectCount, 2)
        await rig.stop()
    }

    func testRebootedInPlaceRestartsHandshakeWithNewNonce() async throws {
        let rig = await SessionRig.make()
        rig.node.ackPolicy = .manual
        await rig.startAndWaitReady()
        let id = try await rig.sendPacket()
        await rig.senderEvents.waitForOutcome(id, .handedToNode)

        rig.node.otherNodes = Fixtures.nodeInfoList(nums: [0xAA])
        rig.emit(rig.node.restart(.inPlace))
        await rig.events.waitForHandshakeCompletes(2)
        await rig.waitReady()

        XCTAssertEqual(rig.node.wantConfigNonces, [1000, 1002])  // 1001 was the packet id
        XCTAssertEqual(rig.transport.connectCount, 1)
        XCTAssertEqual(rig.transport.disconnectCount, 0)  // same link
        let states = rig.events.states
        XCTAssertEqual(
            states.suffix(3),
            [.ready(myNodeNum: Fixtures.ownNodeNum), .handshaking, .ready(myNodeNum: Fixtures.ownNodeNum)])

        await rig.senderEvents.waitForOutcome(id, .linkLost)
        await rig.senderEvents.wait { $0.last == .state(.ready(myNodeNum: Fixtures.ownNodeNum)) }
        let items = rig.senderEvents.items
        let ready = try XCTUnwrap(items.firstIndex(of: .state(.ready(myNodeNum: Fixtures.ownNodeNum))))
        let lost = try XCTUnwrap(items.firstIndex(of: .result(packetId: id, outcome: .linkLost)))
        XCTAssertTrue(items[(ready + 1)..<lost].contains(.state(.unavailable)))
        XCTAssertEqual(items.last, .state(.ready(myNodeNum: Fixtures.ownNodeNum)))

        let nodes = await rig.session.nodes()
        XCTAssertEqual(nodes.map(\.num), [0xAA, Fixtures.ownNodeNum])
        XCTAssertEqual(rig.events.handshakeCompletes.last?.rebootCount, 2)
        // Sending works again on the fresh handshake.
        let next = try await rig.sendPacket()
        XCTAssertNotEqual(next, id)
        await rig.stop()
    }

    func testRebootedDuringHandshakeDiscardsStagedData() async throws {
        let rig = await SessionRig.make()
        rig.node.neverComplete = true
        await rig.start()
        await sessionAssertTrue(await rig.waitForHandshakes(1))
        rig.node.neverComplete = false
        rig.node.otherNodes = Fixtures.nodeInfoList(nums: [0xAA])
        rig.emit(rig.node.restart(.inPlace))
        await sessionAssertTrue(await rig.waitForHandshakes(2))
        await rig.events.waitForHandshakeCompletes(1)
        await rig.waitReady()
        XCTAssertEqual(rig.node.wantConfigNonces, [1000, 1001])
        let nodes = await rig.session.nodes()
        XCTAssertEqual(nodes.map(\.num), [0xAA, Fixtures.ownNodeNum])
        // One logical `.handshaking` run, not two.
        XCTAssertEqual(rig.events.states.filter { $0 == .handshaking }.count, 1)
        await rig.stop()
    }

    func testOldNonceCompleteAfterInPlaceRestartIsIgnored() async throws {
        let rig = await SessionRig.make()
        rig.node.neverComplete = true
        await rig.start()
        await sessionAssertTrue(await rig.waitForHandshakes(1))
        rig.emit(rig.node.restart(.inPlace))
        await sessionAssertTrue(await rig.waitForHandshakes(2))
        // A straggler from the first handshake must not finish the second.
        rig.emit([.fromRadio(Fixtures.configComplete(nonce: 1000))])
        await rig.events.waitForLog("ignored config_complete with nonce 1000")
        let state = await rig.session.state()
        XCTAssertEqual(state, .handshaking)
        await rig.stop()
    }

    func testHeartbeatCadenceAndStopOnDrop() async throws {
        let rig = await SessionRig.make(config: SessionConfig())
        await rig.startAndWaitReady()
        await sessionAssertTrue(await rig.clock.waitForSleepers(1))
        XCTAssertEqual(rig.clock.sleeperCount, 1)  // the heartbeat; the handshake timer is gone
        XCTAssertEqual(Fixtures.heartbeats(in: rig.sentToRadio).count, 0)

        await rig.advance(299_999)
        XCTAssertEqual(rig.node.heartbeatCount, 0)
        await rig.advance(1)
        await sessionAssertTrue(await eventually { rig.node.heartbeatCount == 1 })
        await sessionAssertTrue(await rig.clock.waitForSleepers(1))
        await rig.advance(300_000)
        await sessionAssertTrue(await eventually { rig.node.heartbeatCount == 2 })

        rig.transport.simulateDrop(reason: "gone")
        await rig.waitState(.waitingToReconnect(attempt: 1))
        await sessionAssertTrue(await rig.clock.waitForSleepers(1))
        XCTAssertEqual(rig.clock.sleeperCount, 1)  // only the backoff: no heartbeat timer survives
        await rig.advance(1000)
        await rig.events.waitForHandshakeCompletes(2)
        await rig.waitReady()
        XCTAssertEqual(rig.node.heartbeatCount, 2)
        await sessionAssertTrue(await rig.clock.waitForSleepers(1))
        await rig.advance(299_999)
        XCTAssertEqual(rig.node.heartbeatCount, 2)  // cadence restarted at the new `ready`
        await rig.advance(1)
        await sessionAssertTrue(await eventually { rig.node.heartbeatCount == 3 })
        await rig.stop()
    }

    /// nRF52 firmware drops a ToRadio identical to the previous write, and nonce 1
    /// makes the node broadcast its NodeInfo: every heartbeat must differ, never 0 or 1.
    func testHeartbeatNoncesDifferAndAvoidSpecialValues() async throws {
        let rig = await SessionRig.make(config: SessionConfig())
        await rig.startAndWaitReady()
        for n in 1...4 {
            await sessionAssertTrue(await rig.clock.waitForSleepers(1))
            await rig.advance(300_000)
            await sessionAssertTrue(await eventually { rig.node.heartbeatCount == n })
        }
        let nonces = Fixtures.heartbeats(in: rig.sentToRadio).map(\.nonce)
        XCTAssertEqual(nonces.count, 4)
        XCTAssertEqual(Set(nonces).count, 4)
        XCTAssertFalse(nonces.contains(0))
        XCTAssertFalse(nonces.contains(1))
        await rig.stop()
    }

    func testHeartbeatDisabledWhenIntervalIsZero() async throws {
        let rig = await SessionRig.make()
        await rig.startAndWaitReady()
        XCTAssertEqual(rig.clock.sleeperCount, 0)
        await rig.stop()
    }

    func testStopThenStartWorks() async throws {
        let rig = await SessionRig.make()
        rig.node.ackPolicy = .manual
        await rig.startAndWaitReady()
        let id = try await rig.sendPacket()
        await rig.senderEvents.waitForOutcome(id, .handedToNode)

        await rig.stop()
        await rig.senderEvents.waitForOutcome(id, .linkLost)
        let state = await rig.session.state()
        XCTAssertEqual(state, .stopped)
        XCTAssertEqual(rig.transport.disconnectCount, 1)
        XCTAssertEqual(rig.clock.sleeperCount, 0)
        XCTAssertEqual(rig.senderEvents.outcomes(for: id), [.handedToNode, .linkLost])
        XCTAssertEqual(rig.senderEvents.items.last(where: { if case .state = $0 { return true } else { return false } }), .state(.unavailable))
        let error = await sessionThrownError { try await rig.sendPacket() }
        XCTAssertEqual(error as? PacketSendError, .notReady)

        await rig.stop()  // idempotent
        await rig.startAndWaitReady()
        XCTAssertEqual(rig.node.wantConfigNonces, [1000, 1002])  // 1001 was the packet id
        XCTAssertEqual(rig.transport.connectCount, 2)
        _ = try await rig.sendPacket()
        await rig.stop()
    }

    func testStopWhileWaitingToReconnectCancelsTheBackoff() async throws {
        let rig = await SessionRig.make()
        rig.transport.connectError = "x"
        await rig.start()
        await rig.waitState(.waitingToReconnect(attempt: 1))
        await sessionAssertTrue(await rig.clock.waitForSleepers(1))
        await rig.stop()
        XCTAssertEqual(rig.clock.sleeperCount, 0)
        let state = await rig.session.state()
        XCTAssertEqual(state, .stopped)
        rig.transport.connectError = nil
        await rig.advance(60_000)
        XCTAssertEqual(rig.transport.connectCount, 0)  // nothing woke up
        await rig.startAndWaitReady()
        await rig.stop()
    }

    func testStopDuringHandshake() async throws {
        let rig = await SessionRig.make()
        rig.node.neverComplete = true
        await rig.start()
        await sessionAssertTrue(await rig.waitForHandshakes(1))
        await rig.stop()
        XCTAssertEqual(rig.clock.sleeperCount, 0)
        rig.node.neverComplete = false
        await rig.startAndWaitReady()
        await rig.stop()
    }

    func testStartIsIdempotent() async throws {
        let rig = await SessionRig.make()
        await rig.start()
        await rig.start()
        await rig.waitReady()
        await rig.start()
        XCTAssertEqual(rig.transport.connectCount, 1)
        XCTAssertEqual(rig.node.wantConfigNonces.count, 1)
        await rig.stop()
    }

    func testStaleDisconnectFromStopDoesNotKillTheNextRun() async throws {
        let rig = await SessionRig.make()
        await rig.startAndWaitReady()
        await rig.stop()
        await rig.start()  // immediately: the stop's `.disconnected` may still be queued
        await rig.waitReady()
        await rig.settle()
        let state = await rig.session.state()
        XCTAssertEqual(state, .ready(myNodeNum: Fixtures.ownNodeNum))
        XCTAssertEqual(rig.transport.connectCount, 2)
        await rig.stop()
    }
}
