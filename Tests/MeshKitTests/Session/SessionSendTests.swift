import XCTest
import MeshProto
import SwiftProtobuf
@testable import MeshKit

private func queueStatusReply(free: UInt32, maxlen: UInt32 = 16, res: Int32 = 0, id: UInt32 = 0) -> [MockTransport.Reply] {
    [.fromRadio(Fixtures.queueStatus(res: res, free: free, maxlen: maxlen, meshPacketId: id))]
}

private func payloadOf(_ packet: MeshPacket) -> Data {
    if case .decoded(let d)? = packet.payloadVariant { return d.payload }
    return Data()
}

private func portOf(_ packet: MeshPacket) -> Int {
    if case .decoded(let d)? = packet.payloadVariant { return d.portnum.rawValue }
    return -1
}

// MARK: Sending

final class SessionSendTests: XCTestCase {
    func testSendBuildsTheExactToRadio() async throws {
        let rig = await SessionRig.make()
        await rig.startAndWaitReady()
        let id = try await rig.session.send(
            OutgoingPacket(payload: Data([1, 2, 3]), to: 0x77, channel: 2, wantAck: true))
        XCTAssertEqual(id, 1001)  // the nonce took 1000

        let p = try XCTUnwrap(rig.sentPackets.last)
        XCTAssertEqual(p.id, 1001)
        XCTAssertEqual(p.to, 0x77)
        XCTAssertEqual(p.channel, 2)
        XCTAssertEqual(p.hopLimit, 3)  // MeshKit.defaultHopLimit through OutgoingPacket's default
        XCTAssertTrue(p.wantAck)
        XCTAssertEqual(p.priority, .reliable)
        XCTAssertEqual(p.from, 0)  // the node fills it in
        XCTAssertEqual(portOf(p), MeshKit.privateAppPort)
        XCTAssertEqual(payloadOf(p), Data([1, 2, 3]))
        await rig.stop()
    }

    func testSendDefaultsAreBroadcastNoAckDefaultPriority() async throws {
        let rig = await SessionRig.make()
        await rig.startAndWaitReady()
        _ = try await rig.session.send(OutgoingPacket(payload: Data([9])))
        let p = try XCTUnwrap(rig.sentPackets.last)
        XCTAssertEqual(p.to, MeshKit.broadcastNode)
        XCTAssertEqual(p.channel, 0)
        XCTAssertFalse(p.wantAck)
        XCTAssertEqual(p.priority, .default)
        XCTAssertEqual(p.hopLimit, MeshKit.defaultHopLimit)
        await rig.stop()
    }

    func testCustomPortAndHopLimitAreCarried() async throws {
        let rig = await SessionRig.make()
        await rig.startAndWaitReady()
        _ = try await rig.session.send(
            OutgoingPacket(portNum: PortNum.textMessageApp.rawValue, payload: Data("hi".utf8), hopLimit: 5))
        let p = try XCTUnwrap(rig.sentPackets.last)
        XCTAssertEqual(portOf(p), PortNum.textMessageApp.rawValue)
        XCTAssertEqual(p.hopLimit, 5)
        await rig.stop()
    }

    func testSendBeforeStartAndDuringHandshakeIsNotReady() async throws {
        let rig = await SessionRig.make()
        var error = await sessionThrownError { try await rig.sendPacket() }
        XCTAssertEqual(error as? PacketSendError, .notReady)
        // notReady wins over payloadTooLarge.
        error = await sessionThrownError { try await rig.sendPacket([UInt8](repeating: 0, count: 500)) }
        XCTAssertEqual(error as? PacketSendError, .notReady)

        rig.node.neverComplete = true
        await rig.start()
        await sessionAssertTrue(await rig.waitForHandshakes(1))
        error = await sessionThrownError { try await rig.sendPacket() }
        XCTAssertEqual(error as? PacketSendError, .notReady)
        XCTAssertTrue(rig.sentPackets.isEmpty)
        await rig.stop()
    }

    /// Spec 6.3: the limit follows the destination, and a refused packet writes nothing.
    func testPayloadLimitDependsOnTheDestination() async throws {
        let cases: [(to: UInt32, limit: Int)] = [
            (MeshKit.broadcastNode, 231), (0x77, 219), (Fixtures.ownNodeNum, 233),
        ]
        for (to, limit) in cases {
            let rig = await SessionRig.make()
            await rig.startAndWaitReady()
            let before = rig.sentToRadio.count
            _ = try await rig.sendPacket([UInt8](repeating: 7, count: limit), to: to)
            XCTAssertEqual(rig.sentPackets.count, 1, "to \(to)")
            XCTAssertEqual(payloadOf(rig.sentPackets[0]).count, limit, "to \(to)")
            let error = await sessionThrownError { try await rig.sendPacket([UInt8](repeating: 7, count: limit + 1), to: to) }
            XCTAssertEqual(error as? PacketSendError, .payloadTooLarge, "to \(to)")
            await rig.settle()
            XCTAssertEqual(rig.sentPackets.count, 1, "to \(to): nothing written")
            XCTAssertEqual(rig.sentToRadio.count, before + 1, "to \(to): no other write either")
            await rig.stop()
        }
    }

    /// No port is exempt, and nothing above 233 is ever written, to any destination.
    func testPayloadLimitAppliesToEveryPort() async throws {
        let rig = await SessionRig.make()
        await rig.startAndWaitReady()
        for port in [PortNum.textMessageApp.rawValue, PortNum.adminApp.rawValue, MeshKit.privateAppPort] {
            for (to, size) in [(MeshKit.broadcastNode, 232), (UInt32(0x77), 220), (Fixtures.ownNodeNum, 234)] {
                let error = await sessionThrownError {
                    try await rig.session.send(OutgoingPacket(portNum: port, payload: Data(repeating: 1, count: size), to: to))
                }
                XCTAssertEqual(error as? PacketSendError, .payloadTooLarge, "port \(port) to \(to)")
            }
        }
        await rig.settle()
        XCTAssertTrue(rig.sentPackets.isEmpty)
        XCTAssertEqual(Session.payloadLimit(to: MeshKit.broadcastNode, myNodeNum: 5), 231)
        XCTAssertEqual(Session.payloadLimit(to: 5, myNodeNum: 5), 233)
        XCTAssertEqual(Session.payloadLimit(to: 6, myNodeNum: 5), 219)
        XCTAssertEqual(Session.payloadLimit(to: 0, myNodeNum: 5), 219)
        await rig.stop()
    }

    func testIdsAreNonZeroAndUniqueAmongPending() async throws {
        let rig = await SessionRig.make(ids: SessionIdSource(script: [1000, 0, 5, 5, 6, 6, 7]))
        await rig.startAndWaitReady()
        let a = try await rig.sendPacket()
        let b = try await rig.sendPacket()
        let c = try await rig.sendPacket()
        XCTAssertEqual([a, b, c], [5, 6, 7])
        await rig.stop()
    }

    func testDefaultIdSourceGivesDistinctNonZeroIds() async throws {
        let transport = MockTransport()
        let node = MockNode()
        node.install(on: transport)
        let session = Session(transport: transport, clock: ManualClock(), config: SessionRig.quietConfig)
        await session.start()
        await sessionAssertTrue(await eventually { if case .ready = await session.state() { return true } else { return false } })
        var ids = Set<UInt32>()
        for _ in 0..<50 {
            let id = try await session.send(OutgoingPacket(payload: Data([1]), wantAck: true))
            XCTAssertNotEqual(id, 0)
            ids.insert(id)
        }
        XCTAssertEqual(ids.count, 50)
        await session.stop()
    }

    func testTransportWriteFailureIsReportedAndForgotten() async throws {
        let rig = await SessionRig.make()
        await rig.startAndWaitReady()
        rig.transport.writeError = "boom"
        let error = await sessionThrownError { try await rig.sendPacket() }
        XCTAssertEqual(error as? PacketSendError, .transportFailed("boom"))
        rig.transport.writeError = nil
        XCTAssertTrue(rig.sentPackets.isEmpty)
        // The failed id is not pending any more: a result for it is "unknown".
        rig.emit([.fromRadio(Fixtures.routingAck(requestId: 1001))])
        await sessionAssertTrue(await rig.events.waitForLog("unknown packet 1001"))
        XCTAssertTrue(rig.senderEvents.results.isEmpty)
        // And the next send works.
        _ = try await rig.sendPacket()
        await rig.stop()
    }

    // MARK: Results

    func testHandedToNodeThenHeardOnMeshEndToEnd() async throws {
        let rig = await SessionRig.make()
        rig.node.ackPolicy = .ackAll
        await rig.startAndWaitReady()
        let id = try await rig.sendPacket()
        await sessionAssertTrue(await rig.senderEvents.waitForOutcome(id, .heardOnMesh))
        XCTAssertEqual(rig.senderEvents.outcomes(for: id), [.handedToNode, .heardOnMesh])
        await rig.stop()
    }

    func testUnicastAckFromDestination() async throws {
        let rig = await SessionRig.make()
        rig.node.ackPolicy = .ackAll
        await rig.startAndWaitReady()
        let id = try await rig.sendPacket(to: 0x77)
        await sessionAssertTrue(await rig.senderEvents.waitForOutcome(id, .heardOnMesh))
        XCTAssertEqual(rig.senderEvents.outcomes(for: id), [.handedToNode, .heardOnMesh])
        await rig.stop()
    }

    func testImplicitAckFromAnotherNode() async throws {
        let rig = await SessionRig.make()
        rig.node.ackPolicy = .implicitAckFromRelay(0x4242)
        await rig.startAndWaitReady()
        let id = try await rig.sendPacket(to: 0x77)
        await sessionAssertTrue(await rig.senderEvents.waitForOutcome(id, .heardOnMesh))
        await rig.stop()
    }

    func testRoutingFailuresCarryCodeAndName() async throws {
        let cases: [(Routing.Error, String)] = [
            (.maxRetransmit, "MAX_RETRANSMIT"), (.noChannel, "NO_CHANNEL"),
        ]
        for (error, name) in cases {
            let rig = await SessionRig.make()
            rig.node.ackPolicy = .failAll(error)
            await rig.startAndWaitReady()
            let id = try await rig.sendPacket()
            await sessionAssertTrue(await rig.senderEvents.waitForResults(2))
            XCTAssertEqual(
                rig.senderEvents.outcomes(for: id), [.handedToNode, .failed(code: error.rawValue, name: name)])
            await rig.stop()
        }
        XCTAssertEqual(Routing.Error.maxRetransmit.rawValue, 5)
    }

    /// Spec 6.1/6.3: TOO_LARGE from our own node is permanent and gets its own outcome.
    func testTooLargeFromOwnNodeIsTooLarge() async throws {
        XCTAssertEqual(Routing.Error.tooLarge.rawValue, 7)
        let rig = await SessionRig.make()
        rig.node.ackPolicy = .manual
        await rig.startAndWaitReady()
        let id = try await rig.sendPacket()
        await sessionAssertTrue(await rig.senderEvents.waitForOutcome(id, .handedToNode))
        rig.emit(rig.node.fail(packetId: id, error: .tooLarge, from: Fixtures.ownNodeNum))
        await sessionAssertTrue(await rig.senderEvents.waitForOutcome(id, .tooLarge))
        XCTAssertEqual(rig.senderEvents.outcomes(for: id), [.handedToNode, .tooLarge])
        // Final: the packet is no longer pending.
        rig.emit([.fromRadio(Fixtures.routingAck(requestId: id))])
        await sessionAssertTrue(await rig.events.waitForLog("unknown packet \(id)"))
        XCTAssertEqual(rig.senderEvents.outcomes(for: id), [.handedToNode, .tooLarge])
        await rig.stop()
    }

    /// A node with smaller ceilings than ours: its TOO_LARGE ends the packet once, in
    /// either order of `QueueStatus.res` 7 and the routing packet (spec 6.1).
    func testSmallerNodeCeilingEndsInOneTooLargeInEitherOrder() async throws {
        for routingFirst in [false, true] {
            let rig = await SessionRig.make()
            rig.node.broadcastPayloadLimit = 100
            rig.node.directPayloadLimit = 90
            rig.node.tooLargeRoutingFirst = routingFirst
            await rig.startAndWaitReady()
            let broadcast = try await rig.sendPacket([UInt8](repeating: 1, count: 101))
            let direct = try await rig.sendPacket([UInt8](repeating: 1, count: 91), to: 0x77)
            let receipt = try await rig.sendPacket([UInt8](repeating: 1, count: 101), wantAck: false)
            let fits = try await rig.sendPacket([UInt8](repeating: 1, count: 100), wantAck: false)
            // One pump handles replies in order: both signals of the first three are in by now.
            await sessionAssertTrue(await rig.senderEvents.waitForOutcome(fits, .handedToNode))
            for id in [broadcast, direct, receipt] {
                XCTAssertEqual(rig.senderEvents.outcomes(for: id), [.tooLarge], "routingFirst \(routingFirst)")
            }
            XCTAssertEqual(rig.senderEvents.outcomes(for: fits), [.handedToNode])
            await rig.stop()
        }
    }

    /// `QueueStatus.res` 7 is the TOO_LARGE result, not a refusal (spec 6.3 and 11).
    func testQueueStatusTooLargeIsTooLargeAndTheLaterRoutingResultIsIgnored() async throws {
        let rig = await SessionRig.make()
        rig.node.sendsQueueStatus = false
        rig.node.ackPolicy = .manual
        await rig.startAndWaitReady()
        let id = try await rig.sendPacket()
        rig.emit(queueStatusReply(free: 5, res: 7, id: id))
        await sessionAssertTrue(await rig.senderEvents.waitForOutcome(id, .tooLarge))
        rig.emit(rig.node.fail(packetId: id, error: .tooLarge))
        await sessionAssertTrue(await rig.events.waitForLog("unknown packet \(id)"))
        XCTAssertEqual(rig.senderEvents.outcomes(for: id), [.tooLarge])
        // Another non-zero res is still a refusal.
        let other = try await rig.sendPacket()
        rig.emit(queueStatusReply(free: 5, res: 3, id: other))
        await sessionAssertTrue(await rig.senderEvents.waitForOutcome(other, .rejectedByNode(code: 3)))
        await rig.stop()
    }

    func testRoutingTooLargeFirstThenQueueStatusResSevenIsOneResult() async throws {
        let rig = await SessionRig.make()
        rig.node.sendsQueueStatus = false
        rig.node.ackPolicy = .manual
        await rig.startAndWaitReady()
        let id = try await rig.sendPacket()
        rig.emit(rig.node.fail(packetId: id, error: .tooLarge))
        await sessionAssertTrue(await rig.senderEvents.waitForOutcome(id, .tooLarge))
        rig.emit(queueStatusReply(free: 5, res: 7, id: id))
        await sessionAssertTrue(await eventually { rig.events.queueStatuses.count >= 1 })
        await rig.settle()
        XCTAssertEqual(rig.senderEvents.outcomes(for: id), [.tooLarge])
        // The late status still counts for the queue: the next send goes out.
        _ = try await rig.sendPacket()
        XCTAssertEqual(rig.sentPackets.count, 2)
        await rig.stop()
    }

    /// Above the ToRadio ceiling the firmware answers nothing at all (spec 6.1).
    func testMockNodeDropsOversizedToRadioSilently() async throws {
        let rig = await SessionRig.make()
        rig.node.toRadioPayloadLimit = 50
        await rig.startAndWaitReady()
        let id = try await rig.sendPacket([UInt8](repeating: 1, count: 51))
        await rig.settle()
        XCTAssertEqual(rig.node.packetsReceived.count, 1)
        XCTAssertTrue(rig.node.pendingPacketIds.isEmpty)
        XCTAssertEqual(rig.senderEvents.outcomes(for: id), [])
        await rig.stop()
    }

    func testTooLargeFromAnotherNodeIsAnOrdinaryFailure() async throws {
        let rig = await SessionRig.make()
        rig.node.ackPolicy = .manual
        await rig.startAndWaitReady()
        let id = try await rig.sendPacket(to: 0x77)
        await sessionAssertTrue(await rig.senderEvents.waitForOutcome(id, .handedToNode))
        rig.emit(rig.node.fail(packetId: id, error: .tooLarge, from: 0x77))
        let failed = PacketOutcome.failed(code: Routing.Error.tooLarge.rawValue, name: "TOO_LARGE")
        await sessionAssertTrue(await rig.senderEvents.waitForOutcome(id, failed))
        XCTAssertEqual(rig.senderEvents.outcomes(for: id), [.handedToNode, failed])
        await rig.stop()
    }

    func testRoutingResultsAreNotEmittedAsPackets() async throws {
        let rig = await SessionRig.make()
        rig.node.ackPolicy = .ackAll
        await rig.startAndWaitReady()
        let id = try await rig.sendPacket()
        await sessionAssertTrue(await rig.senderEvents.waitForOutcome(id, .heardOnMesh))
        await rig.settle()
        XCTAssertTrue(rig.events.packets.isEmpty)
        XCTAssertTrue(rig.received.items.isEmpty)
        await rig.stop()
    }

    func testResultForUnknownIdIsIgnored() async throws {
        let rig = await SessionRig.make()
        await rig.startAndWaitReady()
        rig.emit([.fromRadio(Fixtures.routingAck(requestId: 999))])
        rig.emit([.fromRadio(Fixtures.routingFailure(requestId: 998))])
        rig.emit(queueStatusReply(free: 5, id: 997))
        await sessionAssertTrue(await rig.events.waitForLog("unknown packet 998"))
        XCTAssertTrue(rig.events.hasLog(containing: "unknown packet 999"))
        XCTAssertTrue(rig.senderEvents.results.isEmpty)
        await rig.stop()
    }

    func testUndecodableRoutingPayloadIsLoggedNotFatal() async throws {
        let rig = await SessionRig.make()
        await rig.startAndWaitReady()
        rig.emit([.fromRadio(Fixtures.meshPacket(from: 0x42, portNum: .routingApp, payload: Data([0xFF, 0xFF])))])
        await sessionAssertTrue(await rig.events.waitForLog("undecodable ROUTING_APP"))
        XCTAssertTrue(rig.events.packets.isEmpty)
        let state = await rig.session.state()
        XCTAssertEqual(state, .ready(myNodeNum: Fixtures.ownNodeNum))
        await rig.stop()
    }

    func testRejectedByNodeEndsThePacket() async throws {
        let rig = await SessionRig.make()
        rig.node.rejectWith = 3
        await rig.startAndWaitReady()
        let id = try await rig.sendPacket()
        await sessionAssertTrue(await rig.senderEvents.waitForOutcome(id, .rejectedByNode(code: 3)))
        XCTAssertEqual(rig.senderEvents.outcomes(for: id), [.rejectedByNode(code: 3)])
        // No longer pending: a late ack is unknown.
        rig.emit([.fromRadio(Fixtures.routingAck(requestId: id))])
        await sessionAssertTrue(await rig.events.waitForLog("unknown packet \(id)"))
        XCTAssertEqual(rig.senderEvents.outcomes(for: id), [.rejectedByNode(code: 3)])
        await rig.stop()
    }

    func testNonWantAckPacketIsForgottenAfterHandedToNode() async throws {
        let rig = await SessionRig.make()
        await rig.startAndWaitReady()
        let id = try await rig.sendPacket(wantAck: false)
        await sessionAssertTrue(await rig.senderEvents.waitForOutcome(id, .handedToNode))
        rig.emit([.fromRadio(Fixtures.routingAck(requestId: id))])
        await sessionAssertTrue(await rig.events.waitForLog("unknown packet \(id)"))
        XCTAssertEqual(rig.senderEvents.outcomes(for: id), [.handedToNode])
        await rig.stop()
    }

    func testWantAckPacketStaysPendingUntilRoutingResult() async throws {
        let rig = await SessionRig.make()
        rig.node.ackPolicy = .manual
        await rig.startAndWaitReady()
        let id = try await rig.sendPacket()
        await sessionAssertTrue(await rig.senderEvents.waitForOutcome(id, .handedToNode))
        // A repeated QueueStatus does not repeat `handedToNode`.
        rig.emit(queueStatusReply(free: 10, id: id))
        await sessionAssertTrue(await eventually { rig.events.queueStatuses.count >= 2 })
        XCTAssertEqual(rig.senderEvents.outcomes(for: id), [.handedToNode])

        rig.emit(rig.node.ack(packetId: id))
        await sessionAssertTrue(await rig.senderEvents.waitForOutcome(id, .heardOnMesh))
        // Done: a second ack is unknown.
        rig.emit([.fromRadio(Fixtures.routingAck(requestId: id))])
        await sessionAssertTrue(await rig.events.waitForLog("unknown packet \(id)"))
        XCTAssertEqual(rig.senderEvents.outcomes(for: id), [.handedToNode, .heardOnMesh])
        await rig.stop()
    }

    func testFailureAfterHandedToNodeEndsThePacket() async throws {
        let rig = await SessionRig.make()
        rig.node.ackPolicy = .manual
        await rig.startAndWaitReady()
        let id = try await rig.sendPacket()
        await sessionAssertTrue(await rig.senderEvents.waitForOutcome(id, .handedToNode))
        rig.emit(rig.node.fail(packetId: id, error: .noChannel))
        await sessionAssertTrue(await rig.senderEvents.waitForOutcome(id, .failed(code: Routing.Error.noChannel.rawValue, name: "NO_CHANNEL")))
        rig.emit([.fromRadio(Fixtures.routingAck(requestId: id))])
        await sessionAssertTrue(await rig.events.waitForLog("unknown packet \(id)"))
        XCTAssertEqual(rig.senderEvents.outcomes(for: id).count, 2)
        await rig.stop()
    }

    func testPendingResultsExpire() async throws {
        let rig = await SessionRig.make()
        rig.node.ackPolicy = .manual
        await rig.startAndWaitReady()
        let a = try await rig.sendPacket()
        let b = try await rig.sendPacket()
        await sessionAssertTrue(await rig.senderEvents.waitForOutcome(b, .handedToNode))

        await rig.advance(600_000)  // exactly the expiry: still pending
        rig.emit(rig.node.ack(packetId: a))
        await sessionAssertTrue(await rig.senderEvents.waitForOutcome(a, .heardOnMesh))

        await rig.advance(1)  // now older than the expiry
        rig.emit(rig.node.ack(packetId: b))
        await sessionAssertTrue(await rig.events.waitForLog("unknown packet \(b)"))
        XCTAssertEqual(rig.senderEvents.outcomes(for: b), [.handedToNode])
        await rig.stop()
    }

    func testPendingResultsAreCapped() async throws {
        let rig = await SessionRig.make(config: SessionConfig(heartbeatIntervalMs: 0, maxPendingResults: 3))
        rig.node.ackPolicy = .manual
        await rig.startAndWaitReady()
        var ids: [UInt32] = []
        for _ in 0..<4 {
            let id = try await rig.sendPacket()
            ids.append(id)
            // The cap drops the oldest entry on the next send, so each one must
            // have been handed over first or its QueueStatus finds no entry.
            await sessionAssertTrue(await rig.senderEvents.waitForOutcome(id, .handedToNode))
        }

        for id in ids { rig.emit(rig.node.ack(packetId: id)) }
        await sessionAssertTrue(await rig.senderEvents.waitForOutcome(ids[3], .heardOnMesh))
        await sessionAssertTrue(await rig.events.waitForLog("unknown packet \(ids[0])"))  // the oldest was dropped
        XCTAssertEqual(rig.senderEvents.outcomes(for: ids[0]), [.handedToNode])
        for id in ids.dropFirst() {
            XCTAssertEqual(rig.senderEvents.outcomes(for: id), [.handedToNode, .heardOnMesh])
        }
        await rig.stop()
    }

    func testResultsBeforeSubscribingAreNotReplayed() async throws {
        let rig = await SessionRig.make()
        rig.node.ackPolicy = .ackAll
        await rig.startAndWaitReady()
        let id = try await rig.sendPacket()
        await sessionAssertTrue(await rig.senderEvents.waitForOutcome(id, .heardOnMesh))
        let late = SessionCollector(await rig.session.events())
        await late.waitForCount(1)
        await rig.settle()
        XCTAssertEqual(late.items, [.state(.ready(myNodeNum: Fixtures.ownNodeNum))])
        await rig.stop()
    }

    func testMultiplePacketSenderSubscribersSeeTheSameEvents() async throws {
        let rig = await SessionRig.make()
        rig.node.ackPolicy = .ackAll
        let second = SessionCollector(await rig.session.events())
        await rig.startAndWaitReady()
        let id = try await rig.sendPacket()
        await sessionAssertTrue(await rig.senderEvents.waitForOutcome(id, .heardOnMesh))
        await sessionAssertTrue(await second.waitForOutcome(id, .heardOnMesh))
        XCTAssertEqual(second.items, rig.senderEvents.items)
        // A cancelled subscriber does not disturb the others.
        second.cancel()
        let id2 = try await rig.sendPacket()
        await sessionAssertTrue(await rig.senderEvents.waitForOutcome(id2, .heardOnMesh))
        await rig.stop()
    }

    // MARK: Concurrency

    func testManyConcurrentSendsGetDistinctIdsAndWriteInOrder() async throws {
        let rig = await SessionRig.make()
        await rig.startAndWaitReady()
        let ids = try await withThrowingTaskGroup(of: UInt32.self) { group in
            for i in 0..<100 {
                group.addTask { try await rig.sendPacket([UInt8(i)], wantAck: false) }
            }
            var all: [UInt32] = []
            for try await id in group { all.append(id) }
            return all
        }
        XCTAssertEqual(Set(ids).count, 100)
        XCTAssertEqual(rig.sentPackets.count, 100)
        // Ids are drawn under the write lock, so the wire order is the id order.
        XCTAssertEqual(rig.sentPackets.map(\.id), rig.sentPackets.map(\.id).sorted())
        XCTAssertEqual(Set(rig.sentPackets.map(\.id)), Set(ids))
        await sessionAssertTrue(await rig.senderEvents.waitForResults(100))
        XCTAssertTrue(rig.senderEvents.results.allSatisfy { $0.outcome == .handedToNode })
        await rig.stop()
    }

    func testConcurrentSendsThroughASingleSlotQueueAllFinish() async throws {
        let rig = await SessionRig.make()
        rig.node.queueFree = 1
        rig.node.queueMaxLen = 1
        await rig.startAndWaitReady()
        rig.emit(queueStatusReply(free: 1, maxlen: 1))
        await sessionAssertTrue(await eventually { rig.events.queueStatuses.count >= 1 })
        let ids = try await withThrowingTaskGroup(of: UInt32.self) { group in
            for i in 0..<30 {
                group.addTask { try await rig.sendPacket([UInt8(i)], wantAck: false) }
            }
            var all: [UInt32] = []
            for try await id in group { all.append(id) }
            return all
        }
        XCTAssertEqual(Set(ids).count, 30)
        XCTAssertEqual(rig.sentPackets.count, 30)
        await rig.stop()
    }

    func testSendRacingAStopNeverHangs() async throws {
        let rig = await SessionRig.make()
        await rig.startAndWaitReady()
        let sends = Task {
            for _ in 0..<20 { _ = try? await rig.sendPacket() }
        }
        await rig.stop()
        await sends.value
        let state = await rig.session.state()
        XCTAssertEqual(state, .stopped)
    }
}

// MARK: Queue pacing

final class SessionQueueTests: XCTestCase {
    private func waitForQueueStatuses(_ rig: SessionRig, _ count: Int) async {
        let ok = await eventually { rig.events.queueStatuses.count >= count }
        XCTAssertTrue(ok, "queue statuses: \(rig.events.queueStatuses.count) < \(count)")
    }

    /// A rig whose node reports a full queue after the first packet.
    private func fullQueueRig(config: SessionConfig = SessionRig.quietConfig) async throws -> SessionRig {
        let rig = await SessionRig.make(config: config)
        rig.node.queueFree = 0
        await rig.startAndWaitReady()
        _ = try await rig.sendPacket([0], wantAck: false)  // free was unknown: goes out freely
        await waitForQueueStatuses(rig, 1)
        XCTAssertEqual(rig.events.queueStatuses.first?.free, 0)
        XCTAssertEqual(rig.events.queueStatuses.first?.maxlen, 16)
        return rig
    }

    private func blockedSend(_ rig: SessionRig, _ byte: UInt8) -> Task<UInt32, Error> {
        Task { try await rig.sendPacket([byte], wantAck: false) }
    }

    func testFreeZeroBlocksUntilALaterQueueStatus() async throws {
        let rig = try await fullQueueRig()
        let task = blockedSend(rig, 1)
        await sessionAssertTrue(await rig.clock.waitForSleepers(1))  // parked, with its timeout armed
        await rig.settle()
        XCTAssertEqual(rig.sentPackets.count, 1)

        rig.emit(queueStatusReply(free: 2))
        let id = try await task.value
        XCTAssertEqual(rig.sentPackets.count, 2)
        XCTAssertEqual(rig.sentPackets[1].id, id)
        XCTAssertEqual(payloadOf(rig.sentPackets[1]), Data([1]))
        XCTAssertEqual(rig.clock.sleeperCount, 0)  // its timeout was cancelled
        await rig.stop()
    }

    func testWaitersAreServedInFifoOrder() async throws {
        let rig = try await fullQueueRig()
        var tasks: [Task<UInt32, Error>] = []
        for byte in 1...3 {
            tasks.append(blockedSend(rig, UInt8(byte)))
            await sessionAssertTrue(await rig.clock.waitForSleepers(byte))  // registered, in order
        }
        rig.emit(queueStatusReply(free: 3))
        for task in tasks { _ = try await task.value }
        XCTAssertEqual(rig.sentPackets.dropFirst().map { Array(payloadOf($0)) }, [[UInt8(1)], [UInt8(2)], [UInt8(3)]])
        await rig.stop()
    }

    func testEachQueueStatusWakesOnlyAsManyAsItHasRoomFor() async throws {
        let rig = try await fullQueueRig()
        let a = blockedSend(rig, 1)
        await sessionAssertTrue(await rig.clock.waitForSleepers(1))
        let b = blockedSend(rig, 2)
        await sessionAssertTrue(await rig.clock.waitForSleepers(2))
        let c = blockedSend(rig, 3)
        await sessionAssertTrue(await rig.clock.waitForSleepers(3))

        rig.emit(queueStatusReply(free: 1))
        _ = try await a.value
        // The node answers that write with "full" again, so the others keep waiting.
        await rig.settle()
        XCTAssertEqual(rig.sentPackets.count, 2)
        XCTAssertEqual(rig.clock.sleeperCount, 2)

        rig.emit(queueStatusReply(free: 1))
        _ = try await b.value
        await rig.settle()
        XCTAssertEqual(rig.sentPackets.count, 3)
        rig.emit(queueStatusReply(free: 1))
        _ = try await c.value
        XCTAssertEqual(rig.sentPackets.dropFirst().map { Array(payloadOf($0)) }, [[UInt8(1)], [UInt8(2)], [UInt8(3)]])
        await rig.stop()
    }

    func testNewcomerWaitsForRoomAfterAWaiterTookTheSlot() async throws {
        let rig = try await fullQueueRig()
        let first = blockedSend(rig, 1)
        await sessionAssertTrue(await rig.clock.waitForSleepers(1))
        rig.emit(queueStatusReply(free: 1))
        _ = try await first.value
        // The slot went to `first`; a newcomer must not find the queue "free".
        let second = blockedSend(rig, 2)
        await sessionAssertTrue(await rig.clock.waitForSleepers(1))
        await rig.settle()
        XCTAssertEqual(rig.sentPackets.count, 2)
        rig.emit(queueStatusReply(free: 1))
        _ = try await second.value
        XCTAssertEqual(rig.sentPackets.count, 3)
        await rig.stop()
    }

    func testQueueWaitTimesOut() async throws {
        let rig = try await fullQueueRig()
        let task = blockedSend(rig, 1)
        await sessionAssertTrue(await rig.clock.waitForSleepers(1))
        await rig.advance(29_999)
        XCTAssertEqual(rig.clock.sleeperCount, 1)  // still parked
        XCTAssertEqual(rig.sentPackets.count, 1)
        await rig.advance(1)
        let result = await task.result
        switch result {
        case .success: XCTFail("expected a timeout")
        case .failure(let error): XCTAssertEqual(error as? PacketSendError, .transportFailed("node queue full"))
        }
        // The expired waiter is gone: room later does not send it.
        rig.emit(queueStatusReply(free: 5))
        await rig.settle()
        XCTAssertEqual(rig.sentPackets.count, 1)
        await rig.stop()
    }

    func testConfiguredQueueWaitTimeoutIsHonoured() async throws {
        let rig = try await fullQueueRig(config: SessionConfig(heartbeatIntervalMs: 0, queueWaitTimeoutMs: 500))
        let task = blockedSend(rig, 1)
        await sessionAssertTrue(await rig.clock.waitForSleepers(1))
        await rig.advance(500)
        let result = await task.result
        if case .success = result { XCTFail("expected a timeout") }
        await rig.stop()
    }

    func testBlockedSendWakesWithNotReadyWhenTheLinkDrops() async throws {
        let rig = try await fullQueueRig()
        let task = blockedSend(rig, 1)
        await sessionAssertTrue(await rig.clock.waitForSleepers(1))
        rig.transport.simulateDrop(reason: "cable")
        let result = await task.result
        switch result {
        case .success: XCTFail("expected notReady")
        case .failure(let error): XCTAssertEqual(error as? PacketSendError, .notReady)
        }
        XCTAssertEqual(rig.sentPackets.count, 1)
        await rig.stop()
    }

    func testBlockedSendWakesWithNotReadyOnStop() async throws {
        let rig = try await fullQueueRig()
        let task = blockedSend(rig, 1)
        await sessionAssertTrue(await rig.clock.waitForSleepers(1))
        await rig.stop()
        let result = await task.result
        switch result {
        case .success: XCTFail("expected notReady")
        case .failure(let error): XCTAssertEqual(error as? PacketSendError, .notReady)
        }
        XCTAssertEqual(rig.clock.sleeperCount, 0)
    }

    func testBlockedSendCanBeCancelled() async throws {
        let rig = try await fullQueueRig()
        let task = blockedSend(rig, 1)
        await sessionAssertTrue(await rig.clock.waitForSleepers(1))
        task.cancel()
        let result = await task.result
        switch result {
        case .success: XCTFail("expected cancellation")
        case .failure(let error): XCTAssertTrue(error is CancellationError, "\(error)")
        }
        await sessionAssertTrue(await eventually { rig.clock.sleeperCount == 0 })
        rig.emit(queueStatusReply(free: 5))
        await rig.settle()
        XCTAssertEqual(rig.sentPackets.count, 1)
        await rig.stop()
    }

    func testUnknownFreeSlotsSendFreely() async throws {
        let rig = await SessionRig.make()
        rig.node.sendsQueueStatus = false  // older firmware
        await rig.startAndWaitReady()
        for i in 0..<20 { _ = try await rig.sendPacket([UInt8(i)], wantAck: false) }
        XCTAssertEqual(rig.sentPackets.count, 20)
        XCTAssertTrue(rig.events.queueStatuses.isEmpty)
        await rig.stop()
    }

    func testLocalEstimateIsDecrementedPerWrite() async throws {
        let rig = await SessionRig.make()
        rig.node.sendsQueueStatus = false  // nothing but our own bookkeeping
        await rig.startAndWaitReady()
        rig.emit(queueStatusReply(free: 2))
        await waitForQueueStatuses(rig, 1)

        _ = try await rig.sendPacket([1], wantAck: false)
        _ = try await rig.sendPacket([2], wantAck: false)
        let third = blockedSend(rig, 3)
        await sessionAssertTrue(await rig.clock.waitForSleepers(1))
        await rig.settle()
        XCTAssertEqual(rig.sentPackets.count, 2)

        // Two writes are unanswered, so a status of 3 leaves room for exactly one.
        rig.emit(queueStatusReply(free: 3))
        _ = try await third.value
        XCTAssertEqual(rig.sentPackets.count, 3)
        await rig.stop()
    }

    func testEveryQueueStatusIsReportedAndRaisesTheEstimate() async throws {
        let rig = await SessionRig.make()
        await rig.startAndWaitReady()
        _ = try await rig.sendPacket(wantAck: false)
        await waitForQueueStatuses(rig, 1)
        rig.emit(queueStatusReply(free: 7, maxlen: 9))
        await waitForQueueStatuses(rig, 2)
        let statuses = rig.events.queueStatuses
        XCTAssertEqual(statuses[0].free, 16)
        XCTAssertEqual(statuses[1].free, 7)
        XCTAssertEqual(statuses[1].maxlen, 9)
        await rig.stop()
    }

    func testRestartResetsTheQueueEstimate() async throws {
        let rig = try await fullQueueRig()
        // After an in-place reboot the node's queue is empty and unknown again.
        rig.node.queueFree = 16
        rig.emit(rig.node.restart(.inPlace))
        await rig.events.waitForHandshakeCompletes(2)
        await rig.waitReady()
        for i in 0..<3 { _ = try await rig.sendPacket([UInt8(i)], wantAck: false) }
        await rig.stop()
    }
}
