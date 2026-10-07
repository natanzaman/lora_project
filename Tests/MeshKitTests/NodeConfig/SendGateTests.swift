import Foundation
import MeshProto
import XCTest
@testable import MeshKit

/// The send gate of spec 13.5 in a real `Session` over `MockNode`: with a crew set,
/// PRIVATE_APP and direct packets are refused (`notConfiguredForCrew`) while channel 0 is
/// not that crew's PRIMARY channel, and nothing reaches the transport. UNVERIFIED on real nodes.
final class SendGateTests: XCTestCase {
    private let crewKey = try! CrewKey(bytes: Data((0..<32).map { UInt8($0) }))
    private let pin = 100_000 + 4711

    /// A session over an admin-emulating node (a factory node unless `configure` changes it),
    /// acting for `crewKey` unless `crew` is false.
    private func makeRig(crew: Bool = true, _ configure: (MockNode) -> Void = { _ in }) async -> SessionRig {
        let rig = await SessionRig.make()
        rig.node.emulatesAdmin = true
        configure(rig.node)
        if crew { await rig.session.requireCrew(crewKey) }
        return rig
    }

    /// Channel 0 is `key`'s crew channel with `role`, plus SECONDARY channels at `extras`.
    private func crewNode(_ node: MockNode, role: Channel.Role = .primary, extras: [Int] = []) {
        var fw = node.firmware
        fw.channels[0] = Channel()
        NodeConfigStep.apply(
            NodeConfigChannelWrite(
                index: 0, role: role, name: crewKey.channelName, psk: crewKey.channelPSK, positionPrecision: 32),
            to: &fw.channels[0])
        for i in extras {
            fw.channels[i].role = .secondary
            fw.channels[i].settings.name = "x\(i)"
            fw.channels[i].settings.psk = Data([0x01])
        }
        node.firmware = fw
    }

    private func envelope(_ rig: SessionRig, to: UInt32 = MeshKit.broadcastNode, channel: UInt32 = 0) async throws -> UInt32 {
        let sealed = try CrewCipher(crewKey: crewKey).seal(
            .text(TextMessage(sentAtMs: 1, text: "hi")), fromNode: rig.ownNum)
        return try await rig.session.send(OutgoingPacket(payload: sealed, to: to, channel: channel, wantAck: true))
    }

    private func adminPacket(_ step: NodeConfigStep, rig: SessionRig) throws -> OutgoingPacket {
        let admin = try XCTUnwrap(step.adminMessage(current: NodeConfigState()))
        return OutgoingPacket(
            portNum: Int(PortNum.adminApp.rawValue), payload: try admin.serializedData(), to: rig.ownNum)
    }

    // MARK: On a node that is not this crew's

    func testFactoryNodeRefusesEnvelopeDirectPrivateAppAndPositionRequestAndWritesNothing() async throws {
        let rig = await makeRig()
        await rig.startAndWaitReady()
        let before = rig.node.received.count

        let broadcast = await sessionThrownError { try await self.envelope(rig) }
        XCTAssertEqual(broadcast as? PacketSendError, .notConfiguredForCrew)
        let directPrivate = await sessionThrownError {
            try await rig.sendPacket([1], to: Fixtures.friendNodeNum, wantAck: false)
        }
        XCTAssertEqual(directPrivate as? PacketSendError, .notConfiguredForCrew)
        let positionRequest = await sessionThrownError {
            try await rig.session.send(OutgoingPacket(
                portNum: Int(PortNum.positionApp.rawValue), payload: Data(), to: Fixtures.friendNodeNum, wantAck: false))
        }
        XCTAssertEqual(positionRequest as? PacketSendError, .notConfiguredForCrew)
        let directText = await sessionThrownError {
            try await rig.session.send(OutgoingPacket(
                portNum: Int(PortNum.textMessageApp.rawValue), payload: Data("x".utf8), to: Fixtures.friendNodeNum))
        }
        XCTAssertEqual(directText as? PacketSendError, .notConfiguredForCrew)

        XCTAssertEqual(rig.node.received.count, before, "nothing may reach the transport")
        XCTAssertTrue(rig.node.packetsReceived.isEmpty)
        await rig.stop()
    }

    func testAdminToOwnNodeAndTheSOSTextAreNotGated() async throws {
        let rig = await makeRig()
        await rig.startAndWaitReady()
        let admin = try adminPacket(.disableChannel(5), rig: rig)
        _ = try await rig.session.send(admin)
        let sos = OutgoingPacket(
            portNum: Int(PortNum.textMessageApp.rawValue), payload: Data("help".utf8),
            to: MeshKit.broadcastNode, channel: 1)
        _ = try await rig.session.send(sos)
        XCTAssertEqual(rig.node.packetsReceived.count, 2)
        await rig.stop()
    }

    func testSOSRunsOnANodeThatIsNotThisCrews() async throws {
        let rig = await makeRig()
        let executor = NodeConfigExecutor(session: rig.session, clock: rig.clock)
        await rig.startAndWaitReady()
        let report = try await nodeConfigDriving(rig) { try await executor.sendSOS("help") }
        XCTAssertTrue(report.sent, "\(report)")
        XCTAssertTrue(report.channelRemoved, "\(report)")
        XCTAssertTrue(rig.node.packetsReceived.contains { $0.decoded.portnum == .textMessageApp && $0.channel == 1 })
        await rig.stop()
    }

    func testBeforeTheFirstDumpNothingChangesNotReady() async throws {
        let rig = await makeRig()
        let error = await sessionThrownError { try await self.envelope(rig) }
        XCTAssertEqual(error as? PacketSendError, .notReady)
        let matches = await rig.session.crewMatchHolds()
        XCTAssertEqual(matches, false, "no dump, no match")
    }

    func testSlot0DisabledOrSecondaryWithTheCrewNameAndPskDoesNotMatch() async throws {
        for role in [Channel.Role.disabled, .secondary] {
            let rig = await makeRig { self.crewNode($0, role: role) }
            await rig.startAndWaitReady()
            let error = await sessionThrownError { try await self.envelope(rig) }
            XCTAssertEqual(error as? PacketSendError, .notConfiguredForCrew, "\(role)")
            let matches = await rig.session.crewMatchHolds()
            XCTAssertEqual(matches, false, "\(role)")
            XCTAssertTrue(rig.node.packetsReceived.isEmpty)
            await rig.stop()
        }
    }

    func testAnotherCrewsNodeIsRefused() async throws {
        let other = try CrewKey(bytes: Data((0..<32).map { UInt8(0xFF - $0) }))
        let rig = await makeRig { node in
            self.crewNode(node)
            var fw = node.firmware
            NodeConfigStep.apply(
                NodeConfigChannelWrite(
                    index: 0, role: .primary, name: other.channelName, psk: other.channelPSK, positionPrecision: 32),
                to: &fw.channels[0])
            node.firmware = fw
        }
        await rig.startAndWaitReady()
        let error = await sessionThrownError { try await self.envelope(rig) }
        XCTAssertEqual(error as? PacketSendError, .notConfiguredForCrew)
        await rig.stop()
    }

    // MARK: On this crew's node

    func testACrewNodePassesEnvelopesAndDirectPackets() async throws {
        let rig = await makeRig { self.crewNode($0) }
        await rig.startAndWaitReady()
        _ = try await envelope(rig)
        _ = try await envelope(rig, to: Fixtures.friendNodeNum)
        _ = try await rig.session.send(OutgoingPacket(
            portNum: Int(PortNum.positionApp.rawValue), payload: Data(), to: Fixtures.friendNodeNum, wantAck: false))
        XCTAssertEqual(rig.node.packetsReceived.count, 3)
        let matches = await rig.session.crewMatchHolds()
        XCTAssertEqual(matches, true)
        await rig.stop()
    }

    func testRefusalOrderGateFirstThenExtraChannels() async throws {
        // Not this crew's, with an extra channel: the gate answers.
        let factory = await makeRig { node in
            var fw = node.firmware
            fw.channels[2].role = .secondary
            fw.channels[2].settings.name = "x2"
            node.firmware = fw
        }
        await factory.startAndWaitReady()
        let gated = await sessionThrownError { try await factory.sendPacket([1], to: Fixtures.friendNodeNum) }
        XCTAssertEqual(gated as? PacketSendError, .notConfiguredForCrew)
        await factory.stop()

        // This crew's, with an extra channel: only the direct-packet rule applies.
        let crew = await makeRig { self.crewNode($0, extras: [2]) }
        await crew.startAndWaitReady()
        let direct = await sessionThrownError { try await crew.sendPacket([1], to: Fixtures.friendNodeNum) }
        XCTAssertEqual(direct as? PacketSendError, .extraChannelEnabled)
        _ = try await envelope(crew)
        await crew.stop()
    }

    // MARK: Without a crew

    func testASessionWithoutACrewIsNotGated() async throws {
        let rig = await makeRig(crew: false)
        await rig.startAndWaitReady()
        _ = try await rig.sendPacket([1], to: MeshKit.broadcastNode, wantAck: false)
        _ = try await rig.sendPacket([1], to: Fixtures.friendNodeNum, wantAck: false)
        XCTAssertEqual(rig.node.packetsReceived.count, 2)
        let matches = await rig.session.crewMatchHolds()
        XCTAssertNil(matches)

        // Setting a crew turns the gate on; clearing it turns it off again.
        await rig.session.requireCrew(crewKey)
        let gated = await sessionThrownError { try await rig.sendPacket([1], to: MeshKit.broadcastNode, wantAck: false) }
        XCTAssertEqual(gated as? PacketSendError, .notConfiguredForCrew)
        await rig.session.requireCrew(nil)
        _ = try await rig.sendPacket([1], to: MeshKit.broadcastNode, wantAck: false)
        await rig.stop()
    }

    // MARK: Our own channel writes

    func testAnAcceptedChannel0WriteLiftsTheGateWithoutReconnecting() async throws {
        let rig = await makeRig()
        await rig.startAndWaitReady()
        let plan = try NodeConfigPlan(crewKey: crewKey, options: NodeConfigOptions(blePin: pin))
        let handshakes = rig.node.wantConfigNonces.count

        let refused = await sessionThrownError { try await self.envelope(rig) }
        XCTAssertEqual(refused as? PacketSendError, .notConfiguredForCrew)
        let id = try await rig.session.send(adminPacket(.setChannel(plan.crewChannel), rig: rig))
        await rig.senderEvents.waitForOutcome(id, .handedToNode)
        _ = try await envelope(rig)
        XCTAssertEqual(rig.node.wantConfigNonces.count, handshakes, "no new dump was read")
        await rig.stop()
    }

    func testAChannel0WriteTheNodeRefusedDoesNotLiftTheGate() async throws {
        let rig = await makeRig { $0.adminRejectWith = 3 }
        await rig.startAndWaitReady()
        let plan = try NodeConfigPlan(crewKey: crewKey, options: NodeConfigOptions(blePin: pin))
        let id = try await rig.session.send(adminPacket(.setChannel(plan.crewChannel), rig: rig))
        await rig.senderEvents.waitForOutcome(id, .rejectedByNode(code: 3))
        let error = await sessionThrownError { try await self.envelope(rig) }
        XCTAssertEqual(error as? PacketSendError, .notConfiguredForCrew)
        await rig.stop()
    }

    func testConfigureNodeMakesTheMatchHoldInTheSameSession() async throws {
        let rig = await makeRig()
        let executor = NodeConfigExecutor(session: rig.session, clock: rig.clock)
        await rig.startAndWaitReady()
        let refused = await sessionThrownError { try await self.envelope(rig) }
        XCTAssertEqual(refused as? PacketSendError, .notConfiguredForCrew)

        let report = try await nodeConfigDriving(rig) { [crewKey, pin] in
            try await executor.apply(crewKey: crewKey, options: NodeConfigOptions(blePin: pin))
        }
        XCTAssertTrue(report.isConfigured, "\(report)")
        await rig.waitReady()
        _ = try await envelope(rig)
        let matches = await rig.session.crewMatchHolds()
        XCTAssertEqual(matches, true)
        await rig.stop()
    }

    // MARK: Executor (N12)

    func testConnectGuardOnASlot0ThatIsCrewNamedButNotPrimaryWritesNothing() async throws {
        for role in [Channel.Role.disabled, .secondary] {
            let rig = await makeRig { self.crewNode($0, role: role, extras: [3]) }
            let executor = NodeConfigExecutor(session: rig.session, clock: rig.clock)
            await rig.startAndWaitReady()
            let error = await sessionThrownError {
                try await nodeConfigDriving(rig) { [crewKey] in try await executor.removeExtraChannels(crewKey: crewKey) }
            }
            XCTAssertEqual(error as? NodeConfigError, .notConfiguredForCrew, "\(role)")
            XCTAssertTrue(rig.node.adminReceived.isEmpty, "\(role): wrote \(nodeConfigAdminNames(rig.node.adminReceived))")
            await rig.stop()
        }
    }

    // MARK: A write that waits for a queue slot

    /// The gate is checked again when the packet is finally written: channel 0 may have
    /// changed while it waited for a free slot in the node's queue.
    func testAWaitingPacketIsCheckedAgainWhenItIsWritten() async throws {
        let rig = await makeRig { node in
            self.crewNode(node)
            node.queueFree = 0
        }
        await rig.startAndWaitReady()
        let first = try await envelope(rig)
        await rig.senderEvents.waitForOutcome(first, .handedToNode)

        // The queue reported full: this one waits for a slot.
        let waiting = Task { try await self.envelope(rig) }
        await rig.settle()

        // The node is reconfigured behind our back; a fresh dump shows it.
        var fw = rig.node.firmware
        fw.channels[0] = Channel()
        rig.node.firmware = fw
        try await rig.session.refreshConfig()
        await rig.waitForHandshakes(2)
        await rig.waitReady()
        let matches = await rig.session.crewMatchHolds()
        XCTAssertEqual(matches, false)

        rig.emit([.fromRadio(Fixtures.queueStatus(res: 0, free: 5, maxlen: 16, meshPacketId: 0))])
        let result = await waiting.result
        XCTAssertThrowsError(try result.get()) { XCTAssertEqual($0 as? PacketSendError, .notConfiguredForCrew) }
        XCTAssertEqual(rig.node.packetsReceived.count, 1, "only the first packet was written")
        await rig.stop()
    }

    /// A waiter refused at write time gives its slot back, and the next waiter must get it
    /// without another QueueStatus (the admin write a configure run needs would time out).
    func testARefusedWaitersSlotGoesToTheNextWaiter() async throws {
        let rig = await makeRig { node in
            self.crewNode(node)
            node.queueFree = 0
        }
        await rig.startAndWaitReady()
        let first = try await envelope(rig)
        await rig.senderEvents.waitForOutcome(first, .handedToNode)

        let waitingEnvelope = Task { try await self.envelope(rig) }
        await rig.settle()
        let admin = try adminPacket(.disableChannel(5), rig: rig)
        let waitingAdmin = Task { try await rig.session.send(admin) }
        await rig.settle()

        // Channel 0 stops matching while both wait; a fresh dump shows it.
        var fw = rig.node.firmware
        fw.channels[0] = Channel()
        rig.node.firmware = fw
        try await rig.session.refreshConfig()
        await rig.waitForHandshakes(2)
        await rig.waitReady()

        // One free slot: it wakes the envelope, the gate refuses it, and the slot moves on.
        rig.emit([.fromRadio(Fixtures.queueStatus(res: 0, free: 1, maxlen: 16, meshPacketId: 0))])
        let refused = await waitingEnvelope.result
        XCTAssertThrowsError(try refused.get()) { XCTAssertEqual($0 as? PacketSendError, .notConfiguredForCrew) }
        let adminWritten = await eventually {
            rig.node.packetsReceived.contains { $0.decoded.portnum == .adminApp }
        }
        XCTAssertTrue(adminWritten, "the admin packet never got the slot the refused envelope gave back")
        // A manual clock never fires the 30 s wait: cancel rather than await when it is still waiting.
        if !adminWritten { waitingAdmin.cancel() }
        let adminResult = await waitingAdmin.result
        if adminWritten { XCTAssertNoThrow(try adminResult.get()) }
        await rig.stop()
    }

    /// `configState` outlives a link, but the match is only believed on the current connection.
    func testTheMatchIsNotClaimedWhileTheSessionIsNotReady() async throws {
        let rig = await makeRig { self.crewNode($0) }
        await rig.startAndWaitReady()
        let ready = await rig.session.crewMatchHolds()
        XCTAssertEqual(ready, true)

        // Link drop: waiting to reconnect.
        rig.emit(rig.node.restart(.dropLink))
        await rig.waitState(.waitingToReconnect(attempt: 1))
        let dropped = await rig.session.crewMatchHolds()
        XCTAssertEqual(dropped, false, "the previous connection's channel 0 does not count")

        // The new handshake restores it.
        await sessionAssertTrue(await rig.clock.waitForSleepers(1))
        await rig.advance(1_000)
        await rig.events.waitForHandshakeCompletes(2)
        await rig.waitReady()
        let again = await rig.session.crewMatchHolds()
        XCTAssertEqual(again, true)

        await rig.stop()
        let stopped = await rig.session.crewMatchHolds()
        XCTAssertEqual(stopped, false, "after stop()")

        // No crew set: still nil, whatever the state.
        await rig.session.requireCrew(nil)
        let none = await rig.session.crewMatchHolds()
        XCTAssertNil(none)
    }
}
