import Foundation
import MeshProto
import XCTest
@testable import MeshKit

/// The `set_time_only` seconds in `packets` that went to `node` as an admin message, oldest first.
private func clockSets(_ packets: [MeshPacket], to node: UInt32 = Fixtures.ownNodeNum) -> [UInt32] {
    packets.compactMap { p in
        guard p.to == node, case .decoded(let data)? = p.payloadVariant, data.portnum == .adminApp,
              let admin = try? AdminMessage(serializedBytes: data.payload),
              case .setTimeOnly(let secs)? = admin.payloadVariant else { return nil }
        return secs
    }
}

private func isClockWrite(_ toRadio: ToRadio) -> Bool {
    guard case .packet(let p)? = toRadio.payloadVariant else { return false }
    return !clockSets([p]).isEmpty
}

/// Location policy rule 17: every new link sets the radio's clock from the session's clock.
final class SessionRadioClockTests: XCTestCase {
    func testClockIsSentOnceAfterTheHandshakeCompletesWithTheClocksSeconds() async throws {
        let rig = await SessionRig.make(setsRadioClock: true)
        rig.node.neverComplete = true  // the dump arrives, config_complete is ours to send
        await rig.start()
        await sessionAssertTrue(await rig.waitForHandshakes(1))
        await rig.settle()
        XCTAssertTrue(clockSets(rig.node.packetsReceived).isEmpty, "never inside the config dump")

        await rig.advance(5_678)
        let nonce = try sessionUnwrap(rig.wantConfigNonces.first)
        rig.emit([.fromRadio(Fixtures.configComplete(nonce: nonce))])
        await rig.waitReady()
        await sessionWaitFor { clockSets(rig.node.packetsReceived).count == 1 }
        XCTAssertEqual(rig.events.handshakeCompletes.count, 1)
        XCTAssertEqual(clockSets(rig.node.packetsReceived), [UInt32(rig.clock.nowMs() / 1000)])

        let packet = try sessionUnwrap(rig.node.packetsReceived.first { !clockSets([$0]).isEmpty })
        XCTAssertEqual(packet.channel, 0)
        XCTAssertFalse(packet.wantAck)
        XCTAssertNotEqual(packet.id, 0)
        await rig.settle()
        XCTAssertEqual(clockSets(rig.node.packetsReceived).count, 1, "once per handshake")
        await rig.stop()
    }

    func testAReconnectSendsTheClockAgain() async throws {
        let rig = await SessionRig.make(setsRadioClock: true)
        await rig.startAndWaitReady()
        await sessionWaitFor { clockSets(rig.node.packetsReceived).count == 1 }

        rig.transport.simulateDrop(reason: "gone")
        await rig.waitState(.waitingToReconnect(attempt: 1))
        await sessionAssertTrue(await rig.clock.waitForSleepers(1))
        await rig.advance(1000)
        await sessionAssertTrue(await rig.events.waitForHandshakeCompletes(2))
        await sessionWaitFor { clockSets(rig.node.packetsReceived).count == 2 }
        let first = UInt32(ManualClock().nowMs() / 1000)
        XCTAssertEqual(clockSets(rig.node.packetsReceived), [first, first + 1])
        await rig.stop()
    }

    func testAnInPlaceRebootSendsTheClockAgain() async throws {
        let rig = await SessionRig.make(setsRadioClock: true)
        await rig.startAndWaitReady()
        await sessionWaitFor { clockSets(rig.node.packetsReceived).count == 1 }

        rig.emit([.fromRadio(Fixtures.rebooted())])
        await sessionAssertTrue(await rig.events.waitForHandshakeCompletes(2))
        await sessionWaitFor { clockSets(rig.node.packetsReceived).count == 2 }
        await rig.stop()
    }

    /// A config re-read on the same link is not a new connect: the clock was set on this link.
    func testAConfigReReadOnTheSameLinkDoesNotSendAgain() async throws {
        let rig = await SessionRig.make(setsRadioClock: true)
        await rig.startAndWaitReady()
        await sessionWaitFor { clockSets(rig.node.packetsReceived).count == 1 }

        try await rig.session.refreshConfig()
        await sessionAssertTrue(await rig.events.waitForHandshakeCompletes(2))
        await rig.settle()
        XCTAssertEqual(clockSets(rig.node.packetsReceived).count, 1)
        await rig.stop()
    }

    func testAFailedClockWriteIsLoggedAndTheLinkCarriesOn() async throws {
        let gate = SendGate()
        gate.hold { isClockWrite($0) }
        let rig = await SessionRig.make(sendGate: gate, setsRadioClock: true)
        await rig.startAndWaitReady()
        await sessionWaitFor { gate.heldCount == 1 }
        rig.transport.writeError = "radio busy"
        gate.releaseAll()
        await sessionAssertTrue(await rig.events.waitForLog("radio clock not set"))
        rig.transport.writeError = nil

        let state = await rig.session.state()
        XCTAssertEqual(state, .ready(myNodeNum: rig.ownNum))
        XCTAssertEqual(rig.transport.dropCount, 0)
        XCTAssertEqual(rig.transport.disconnectCount, 0)
        XCTAssertTrue(clockSets(rig.node.packetsReceived).isEmpty)
        let id = try await rig.sendPacket()
        await sessionWaitFor { rig.node.packetsReceived.contains { $0.id == id } }
        await rig.stop()
    }

    /// A commit's reboot leaves the restart hold on as the link comes back: the write waits for
    /// the release on that link, then goes out with the clock's seconds at that time.
    func testAWriteRefusedByTheRestartHoldGoesOutWhenTheHoldIsReleased() async throws {
        let rig = await SessionRig.make(setsRadioClock: true)
        await rig.session.holdSends(node: rig.ownNum)
        await rig.startAndWaitReady()
        await sessionAssertTrue(await rig.events.waitForLog("radio clock waits for the restart hold"))
        await rig.settle()
        XCTAssertTrue(clockSets(rig.node.packetsReceived).isEmpty)

        await rig.advance(2_000)
        await rig.session.releaseSendHold()
        await sessionWaitFor { clockSets(rig.node.packetsReceived).count == 1 }
        XCTAssertEqual(clockSets(rig.node.packetsReceived), [UInt32(rig.clock.nowMs() / 1000)])
        XCTAssertFalse(rig.events.hasLog(containing: "radio clock not set"))
        await rig.stop()
    }

    func testAWriteRefusedByTheRestartHoldGoesOutWhenATimedHoldEnds() async throws {
        let rig = await SessionRig.make(setsRadioClock: true)
        await rig.session.holdSends(node: rig.ownNum)
        await rig.startAndWaitReady()
        await sessionAssertTrue(await rig.events.waitForLog("radio clock waits for the restart hold"))
        let until = rig.clock.nowMs() + 3_000
        await rig.session.holdSends(node: rig.ownNum, untilMs: until)
        await sessionAssertTrue(await rig.clock.waitForSleepers(1))
        await rig.advance(2_999)
        await rig.settle()
        XCTAssertTrue(clockSets(rig.node.packetsReceived).isEmpty, "not before the hold's end")

        await rig.advance(1)
        await sessionWaitFor { clockSets(rig.node.packetsReceived).count == 1 }
        XCTAssertEqual(clockSets(rig.node.packetsReceived), [UInt32(until / 1000)])
        await rig.stop()
    }

    /// A config re-read leaves `.ready`, which drops a timed hold: the owed write is tried while the
    /// re-read runs, refused `notReady`, and must still go out once the re-read completes.
    func testAWriteOwedToATimedHoldSurvivesTheConfigReReadThatDropsTheHold() async throws {
        let rig = await SessionRig.make(setsRadioClock: true)
        await rig.session.holdSends(node: rig.ownNum)
        await rig.startAndWaitReady()
        await sessionAssertTrue(await rig.events.waitForLog("radio clock waits for the restart hold"))
        await rig.session.holdSends(node: rig.ownNum, untilMs: rig.clock.nowMs() + 3_000)
        rig.node.neverComplete = true
        try await rig.session.refreshConfig()
        await sessionAssertTrue(await rig.waitForHandshakes(2))
        await rig.settle()
        XCTAssertTrue(clockSets(rig.node.packetsReceived).isEmpty, "not while the re-read runs")

        let nonce = try sessionUnwrap(rig.wantConfigNonces.last)
        rig.emit([.fromRadio(Fixtures.configComplete(nonce: nonce))])
        await sessionWaitFor { clockSets(rig.node.packetsReceived).count == 1 }
        await rig.settle()
        XCTAssertEqual(clockSets(rig.node.packetsReceived).count, 1)
        XCTAssertFalse(rig.events.hasLog(containing: "radio clock not set"))
        await rig.stop()
    }

    /// RV-4: the owed write's retry queues on the write lock and meets a restart hold set meanwhile
    /// (a commit's write sets it before releasing the lock). It is owed again, not dropped for the link.
    func testAnOwedWriteWhoseRetryMeetsANewRestartHoldGoesOutWhenItIsReleased() async throws {
        let gate = SendGate()
        let rig = await SessionRig.make(sendGate: gate, setsRadioClock: true)
        await rig.session.holdSends(node: rig.ownNum)
        await rig.startAndWaitReady()
        await sessionAssertTrue(await rig.events.waitForLog("radio clock waits for the restart hold"))

        // The discard reboot (exempt from the hold) holds the write lock while the retry queues.
        gate.holdTextPackets()
        let blocker = OutgoingPacket(
            portNum: Int(PortNum.textMessageApp.rawValue), payload: Data([0xB0]), to: MeshKit.broadcastNode)
        let parked = Task { try await rig.session.send(blocker, expectingNode: rig.ownNum, isDiscardReboot: true) }
        await sessionWaitFor { gate.heldCount == 1 }
        await rig.session.releaseSendHold()
        await rig.settle()
        await rig.session.holdSends(node: rig.ownNum)
        gate.releaseAll()
        _ = try await parked.value
        await sessionWaitFor { rig.events.logs.filter { $0.contains("radio clock waits for the restart hold") }.count == 2 }
        await rig.settle()
        XCTAssertTrue(clockSets(rig.node.packetsReceived).isEmpty, "not while the hold is on")

        await rig.session.releaseSendHold()
        await sessionWaitFor { clockSets(rig.node.packetsReceived).count == 1 }
        await rig.settle()
        XCTAssertEqual(clockSets(rig.node.packetsReceived).count, 1)
        XCTAssertFalse(rig.events.hasLog(containing: "radio clock not set"))
        await rig.stop()
    }

    func testOffByDefault() async throws {
        let rig = await SessionRig.make()
        await rig.startAndWaitReady()
        await rig.settle()
        XCTAssertTrue(clockSets(rig.node.packetsReceived).isEmpty)
        await rig.stop()
    }

    func testSimulatedNodeRecordsTheClock() async throws {
        let clock = ManualClock()
        let node = SimulatedNode(scenario: .factory, clock: clock)
        let session = Session(
            transport: node.makeTransport(), clock: clock, config: SessionConfig(heartbeatIntervalMs: 0),
            random: { 0.5 }, setsRadioClock: true)
        await session.start()
        await sessionWaitFor { node.radioClockSets.count == 1 }
        XCTAssertEqual(node.radioClockSets, [UInt32(clock.nowMs() / 1000)])
        XCTAssertTrue(node.settingIdsWritten.isEmpty, "the clock changes no setting")
        let state = await session.state()
        guard case .ready = state else { return XCTFail("not ready: \(state)") }
        await session.stop()
        node.stop()
    }
}
