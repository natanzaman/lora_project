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

    // MARK: The crew-channel rule (N16)

    /// Spec 13.5: on a node whose crew match holds, a PRIVATE_APP packet on a channel other
    /// than 0 is refused, nothing is written, and `sendRefusal(for:)` agrees.
    func testAnEnvelopeOnAnotherChannelIsRefusedOnACrewNode() async throws {
        let rig = await makeRig { self.crewNode($0, extras: [1]) }
        await rig.startAndWaitReady()
        let before = rig.node.packetsReceived.count
        for channel: UInt32 in [1, 2, 7] {
            let error = await sessionThrownError { try await self.envelope(rig, channel: channel) }
            XCTAssertEqual(error as? PacketSendError, .notCrewChannel, "channel \(channel)")
            let probe = OutgoingPacket(payload: Data([1]), to: MeshKit.broadcastNode, channel: channel)
            let asked = await rig.session.sendRefusal(for: probe)
            XCTAssertEqual(asked, .notCrewChannel, "channel \(channel)")
        }
        XCTAssertEqual(rig.node.packetsReceived.count, before, "nothing may reach the transport")
        _ = try await envelope(rig, channel: 0)
        await rig.stop()
    }

    /// Only PRIVATE_APP is covered: the SOS text on channel 1 and admin messages pass; a client
    /// with no crew is not a client acting for a crew.
    func testOtherPortsOnAnotherChannelAndASessionWithoutACrewAreNotRefused() async throws {
        let rig = await makeRig { self.crewNode($0) }
        await rig.startAndWaitReady()
        _ = try await rig.session.send(OutgoingPacket(
            portNum: Int(PortNum.textMessageApp.rawValue), payload: Data("help".utf8),
            to: MeshKit.broadcastNode, channel: 1))
        _ = try await rig.session.send(adminPacket(.disableChannel(5), rig: rig))
        await rig.session.requireCrew(nil)
        _ = try await envelope(rig, channel: 1)
        XCTAssertEqual(rig.node.packetsReceived.count, 3)
        await rig.stop()
    }

    /// Order: `notConfiguredForCrew`, `notCrewChannel`, `extraChannelEnabled`; the size limit before all.
    func testRefusalOrderGateThenCrewChannelThenExtraChannelsAndSizeFirst() async throws {
        // Not this crew's node: the gate, whatever the channel.
        let factory = await makeRig()
        await factory.startAndWaitReady()
        let gated = await sessionThrownError { try await self.envelope(factory, channel: 1) }
        XCTAssertEqual(gated as? PacketSendError, .notConfiguredForCrew)
        await factory.stop()

        // This crew's node with an extra channel: a direct PRIVATE_APP packet on channel 1 is a
        // crew-channel refusal, on channel 0 the direct-packet rule's.
        let crew = await makeRig { self.crewNode($0, extras: [2]) }
        await crew.startAndWaitReady()
        let wrongChannel = await sessionThrownError { try await self.envelope(crew, to: Fixtures.friendNodeNum, channel: 1) }
        XCTAssertEqual(wrongChannel as? PacketSendError, .notCrewChannel)
        let direct = await sessionThrownError { try await self.envelope(crew, to: Fixtures.friendNodeNum, channel: 0) }
        XCTAssertEqual(direct as? PacketSendError, .extraChannelEnabled)
        // A direct text (not PRIVATE_APP) on channel 1 is the direct-packet rule's alone.
        let text = await sessionThrownError {
            try await crew.session.send(OutgoingPacket(
                portNum: Int(PortNum.textMessageApp.rawValue), payload: Data("x".utf8),
                to: Fixtures.friendNodeNum, channel: 1))
        }
        XCTAssertEqual(text as? PacketSendError, .extraChannelEnabled)
        // Too large wins over the crew-channel rule.
        let big = await sessionThrownError {
            try await crew.session.send(OutgoingPacket(
                payload: Data(repeating: 1, count: MeshKit.maxBroadcastPayloadBytes + 1), to: MeshKit.broadcastNode, channel: 1))
        }
        XCTAssertEqual(big as? PacketSendError, .payloadTooLarge)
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

    // MARK: Draft 10 tri-state (spec 13.5): no key, own personal key, crew keys only

    /// A key that is neither `crewKey` nor related to it: the client's own personal key in these tests.
    private let personalKey = try! CrewKey(bytes: Data((0..<32).map { UInt8(200 &- $0) }))

    /// Channel 0 is `key`'s channel, PRIMARY.
    private func channelNode(_ node: MockNode, key: CrewKey) {
        var fw = node.firmware
        fw.channels[0] = Channel()
        NodeConfigStep.apply(
            NodeConfigChannelWrite(
                index: 0, role: .primary, name: key.channelName, psk: key.channelPSK, positionPrecision: 32),
            to: &fw.channels[0])
        node.firmware = fw
    }

    private func envelope(_ rig: SessionRig, sealedWith key: CrewKey) async throws -> UInt32 {
        let sealed = try CrewCipher(crewKey: key).seal(.text(TextMessage(sentAtMs: 1, text: "hi")), fromNode: rig.ownNum)
        return try await rig.session.send(OutgoingPacket(payload: sealed, to: MeshKit.broadcastNode, channel: 0, wantAck: true))
    }

    private func directPosition(_ rig: SessionRig) async throws -> UInt32 {
        try await rig.session.send(OutgoingPacket.positionRequest(to: Fixtures.friendNodeNum))
    }

    /// No key at all is a tool: not gated, and `crewMatchHolds()` has no answer.
    func testNoKeyIsNotGated() async throws {
        let rig = await makeRig(crew: false)
        await rig.session.requireGate(.none)
        await rig.startAndWaitReady()
        _ = try await envelope(rig, sealedWith: crewKey)
        _ = try await directPosition(rig)
        let match = await rig.session.crewMatchHolds()
        XCTAssertNil(match)
        XCTAssertEqual(rig.node.packetsReceived.count, 2)
        await rig.stop()
    }

    /// The own personal key: a node on its channel passes, a factory node is refused.
    func testOwnPersonalKeyGatesOnThePersonalChannel() async throws {
        let onChannel = await makeRig(crew: false) { self.channelNode($0, key: self.personalKey) }
        await onChannel.session.requireGate(.ownPersonal(personalKey))
        await onChannel.startAndWaitReady()
        let holds = await onChannel.session.crewMatchHolds()
        XCTAssertEqual(holds, true)
        _ = try await envelope(onChannel, sealedWith: personalKey)
        await onChannel.stop()

        let factory = await makeRig(crew: false)
        await factory.session.requireGate(.ownPersonal(personalKey))
        await factory.startAndWaitReady()
        let noMatch = await factory.session.crewMatchHolds()
        XCTAssertEqual(noMatch, false)
        let error = await sessionThrownError { try await self.envelope(factory, sealedWith: self.personalKey) }
        XCTAssertEqual(error as? PacketSendError, .notConfiguredForCrew)
        XCTAssertEqual(factory.node.packetsReceived.count, 0)
        await factory.stop()
    }

    /// A crew key and no personal key: the match never holds, even on a node whose channel 0 is that
    /// crew's PRIMARY channel (a crew key never configures a node) and even on a factory node. The
    /// gate's exemptions stay: admin to the own node and a broadcast of another port.
    func testCrewKeysOnlyNeverMatches() async throws {
        for configure in [{ (n: MockNode) in self.crewNode(n) }, { (_: MockNode) in }] {
            let rig = await makeRig(crew: false, configure)
            await rig.session.requireGate(.crewKeysOnly)
            await rig.startAndWaitReady()
            let holds = await rig.session.crewMatchHolds()
            XCTAssertEqual(holds, false)
            let broadcast = await sessionThrownError { try await self.envelope(rig, sealedWith: self.crewKey) }
            XCTAssertEqual(broadcast as? PacketSendError, .notConfiguredForCrew)
            let direct = await sessionThrownError { try await self.directPosition(rig) }
            XCTAssertEqual(direct as? PacketSendError, .notConfiguredForCrew)
            let refusal = await rig.session.sendRefusal(for: OutgoingPacket(payload: Data([1])))
            XCTAssertEqual(refusal, .notConfiguredForCrew)
            XCTAssertEqual(rig.node.packetsReceived.count, 0, "nothing reached the node")
            _ = try await rig.session.send(OutgoingPacket(
                portNum: Int(PortNum.textMessageApp.rawValue), payload: Data("help".utf8), to: MeshKit.broadcastNode, channel: 1))
            _ = try await rig.session.send(adminPacket(.disableChannel(5), rig: rig))
            XCTAssertEqual(rig.node.packetsReceived.count, 2, "the exempt packets still go")
            await rig.stop()
        }
    }

    /// Before the first handshake there is no dump, and a crew-keys-only client is still refused.
    func testCrewKeysOnlyRefusesBeforeAnyDump() async throws {
        let rig = await makeRig(crew: false)
        await rig.session.requireGate(.crewKeysOnly)
        let refusal = await rig.session.sendRefusal(for: OutgoingPacket(payload: Data([1])))
        XCTAssertEqual(refusal, .notConfiguredForCrew)
        let holds = await rig.session.crewMatchHolds()
        XCTAssertEqual(holds, false)
        await rig.stop()
    }

    /// Spec 13.5 (Draft 10), P40/P42: the match is the own personal key's for every packet, whichever key
    /// sealed it. A crew-sealed envelope goes out on the personal channel; one on a node that only has the
    /// crew's channel is refused (the crew key does not open the gate).
    func testACrewSealedPacketIsGatedByTheOwnPersonalKey() async throws {
        let rig = await makeRig(crew: false) { self.channelNode($0, key: self.personalKey) }
        await rig.session.requireGate(.ownPersonal(personalKey))
        await rig.startAndWaitReady()
        _ = try await envelope(rig, sealedWith: crewKey)
        XCTAssertEqual(rig.node.packetsReceived.count, 1, "P40/P42: crew envelope on the personal channel")
        await rig.stop()

        let crewChannel = await makeRig(crew: false) { self.crewNode($0) }
        await crewChannel.session.requireGate(.ownPersonal(personalKey))
        await crewChannel.startAndWaitReady()
        let error = await sessionThrownError { try await self.envelope(crewChannel, sealedWith: self.crewKey) }
        XCTAssertEqual(error as? PacketSendError, .notConfiguredForCrew)
        let holds = await crewChannel.session.crewMatchHolds()
        XCTAssertEqual(holds, false)
        XCTAssertEqual(crewChannel.node.packetsReceived.count, 0)
        await crewChannel.stop()
    }

    /// The identity can change while connected: a crew-keys-only client that gets its personal key writes.
    func testGainingThePersonalKeyOpensTheGate() async throws {
        let rig = await makeRig(crew: false) { self.channelNode($0, key: self.personalKey) }
        await rig.session.requireGate(.crewKeysOnly)
        await rig.startAndWaitReady()
        let before = await sessionThrownError { try await self.envelope(rig, sealedWith: self.crewKey) }
        XCTAssertEqual(before as? PacketSendError, .notConfiguredForCrew)
        await rig.session.requireGate(.ownPersonal(personalKey))
        _ = try await envelope(rig, sealedWith: crewKey)
        XCTAssertEqual(rig.node.packetsReceived.count, 1)
        await rig.stop()
    }

    /// `requireCrew` is the Draft 9 spelling: a key is `.ownPersonal`, nil is `.none`.
    func testRequireCrewForwardsToTheGate() async throws {
        let rig = await makeRig(crew: false) { self.channelNode($0, key: self.personalKey) }
        await rig.startAndWaitReady()
        await rig.session.requireCrew(personalKey)
        let matching = await rig.session.crewMatchHolds()
        XCTAssertEqual(matching, true)
        await rig.session.requireCrew(crewKey)
        let other = await rig.session.crewMatchHolds()
        XCTAssertEqual(other, false)
        await rig.session.requireCrew(nil)
        let none = await rig.session.crewMatchHolds()
        XCTAssertNil(none)
        await rig.session.requireGate(.crewKeysOnly)
        await rig.session.requireCrew(nil)
        let reset = await rig.session.crewMatchHolds()
        XCTAssertNil(reset, "requireCrew(nil) is .none, not a no-op")
        await rig.stop()
    }

    /// The identity never prints a key.
    func testGateIdentityDescriptionsAreRedacted() {
        for identity in [SendGateIdentity.ownPersonal(personalKey), .none, .crewKeysOnly] {
            let text = "\(identity) \(String(reflecting: identity))"
            XCTAssertFalse(text.contains(personalKey.channelName), text)
            XCTAssertFalse(text.contains("c8c7"), text)
        }
        XCTAssertTrue("\(SendGateIdentity.ownPersonal(personalKey))".contains("redacted"))
    }

    /// P44: the engine hands the node a decoded packet only. `OutgoingPacket` has no encrypted variant,
    /// and what reaches the node carries `Data` (the client never writes `MeshPacket.encrypted`).
    func testOutgoingPacketsAreDecodedNeverEncrypted() async throws {
        let labels = Mirror(reflecting: OutgoingPacket(payload: Data())).children.compactMap(\.label)
        XCTAssertFalse(labels.contains { $0.lowercased().contains("encrypted") }, "\(labels)")
        let rig = await makeRig(crew: false) { self.channelNode($0, key: self.personalKey) }
        await rig.session.requireGate(.ownPersonal(personalKey))
        await rig.startAndWaitReady()
        _ = try await envelope(rig, sealedWith: crewKey)
        let packet = try XCTUnwrap(rig.node.packetsReceived.first)
        guard case .decoded(let data)? = packet.payloadVariant else { return XCTFail("not decoded: \(packet)") }
        XCTAssertEqual(Int(data.portnum.rawValue), MeshKit.privateAppPort)
        await rig.stop()
    }
}
