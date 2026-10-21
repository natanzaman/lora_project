import Foundation
import MeshProto
import XCTest
@testable import MeshKit

/// Personal channels in the simulation (draft 10, spec 15): each `SimulatedNode` holds its owner's
/// channel on index 0, decodes only that channel, and hands every other packet to its phone still
/// encrypted. UNVERIFIED against real firmware. No Bluetooth, no serial port.
final class SimulatedPersonalChannelTests: XCTestCase {
    // Obviously fake keys: fixed byte patterns.
    private let keyA = try! CrewKey(bytes: Data(repeating: 0x11, count: 32))
    private let keyB = try! CrewKey(bytes: Data(repeating: 0x22, count: 32))
    private let keyS = try! CrewKey(bytes: Data(repeating: 0x33, count: 32))
    private let numA: UInt32 = 0x5100_00A1
    private let numB: UInt32 = 0x5100_00B2
    private let numS: UInt32 = 0x5100_00C3

    private func channel(_ owner: String, _ key: CrewKey) -> SimulatedNode.PersonalChannel {
        .init(owner: owner, key: key)
    }

    /// One person's node and a raw view of what it hands its phone (no `Session`).
    private final class RawPhone: @unchecked Sendable {
        let node: SimulatedNode
        let events: SessionCollector<TransportEvent>

        init(node: SimulatedNode) async throws {
            self.node = node
            let transport = node.makeTransport()
            events = SessionCollector(transport.events)
            try await transport.connect()
        }

        var packets: [MeshPacket] {
            events.items.compactMap { event -> MeshPacket? in
                guard case .fromRadio(let data) = event, let m = try? FromRadio(serializedBytes: data),
                      case .packet(let p)? = m.payloadVariant else { return nil }
                return p
            }
        }
    }

    private func world(_ nodes: SimulatedNode...) -> SimulatedWorld {
        SimulatedWorld(entries: nodes.enumerated().map { i, node in
            .init(id: "sim-\(i)", name: "N\(i)", rssi: -60, node: node)
        })
    }

    private func readyWorld(
        clock: ManualClock
    ) -> (a: SimulatedNode, b: SimulatedNode, s: SimulatedNode, world: SimulatedWorld) {
        let a = SimulatedNode(clock: clock, nodeNum: numA, personalChannel: channel("alice", keyA))
        let b = SimulatedNode(clock: clock, nodeNum: numB, personalChannel: channel("bob", keyB))
        let s = SimulatedNode(clock: clock, nodeNum: numS, personalChannel: channel("stranger", keyS))
        return (a, b, s, world(a, b, s))
    }

    /// A `Session` on B's node that holds `keys` and `registry`, ready.
    private func bobSession(
        _ node: SimulatedNode, clock: ManualClock, keys: [SimulatedNode.PersonalChannel],
        registry: [(nodeNum: UInt32, uid: String)]
    ) async -> (session: Session, received: SessionCollector<ReceivedPacket>, positions: SessionCollector<NodePosition>) {
        let ids = SessionIdSource()
        let session = Session(
            transport: node.makeTransport(), clock: clock, config: SessionConfig(heartbeatIntervalMs: 0),
            random: { 0.5 }, idSource: { ids.take() })
        await session.setReceiveContext(ReceiveContext(
            keys: keys.map { ChannelKey(owner: $0.owner, key: $0.key) },
            registry: NodeRegistry(registry), ownUid: "bob"))
        let received = SessionCollector(await session.receivedPackets())
        let positions = SessionCollector(await session.positions())
        await session.start()
        let ready = await eventually {
            if case .ready = await session.state() { return true } else { return false }
        }
        XCTAssertTrue(ready, "session never became ready")
        return (session, received, positions)
    }

    // MARK: The node's side

    func testPersonalChannelIsOnIndexZeroAndNodeNumIsItsOwn() async throws {
        let clock = ManualClock()
        let (a, _, _, _) = readyWorld(clock: clock)
        XCTAssertEqual(a.nodeNum, numA)
        XCTAssertEqual(a.channel0Name, keyA.channelName)
        XCTAssertEqual(a.enabledChannelIndexes, [0])
        XCTAssertEqual(a.personalChannel?.owner, "alice")
        XCTAssertEqual(a.personalChannel?.channelHash, ChannelLayer.channelHash(of: keyA))
        // The handshake announces the custom number.
        let phone = await bobSession(a, clock: clock, keys: [], registry: [])
        let me = await phone.session.myNode()
        XCTAssertEqual(me?.nodeNum, numA)
        await phone.session.stop()
        a.stop()
    }

    func testDefaultNodeKeepsTheOldNumberAndNoPersonalChannel() {
        let node = SimulatedNode()
        XCTAssertEqual(node.nodeNum, SimulatedNode.ownNodeNum)
        XCTAssertNil(node.personalChannel)
        XCTAssertNil(node.transmit(port: .positionApp, payload: Data([1])), "no personal channel, nothing to seal")
    }

    // MARK: Over the air

    func testAPositionReachesAnotherPersonsPhoneEncryptedAndDecryptsWithAsKey() async throws {
        let clock = ManualClock()
        let (a, b, _, _) = readyWorld(clock: clock)
        let phoneB = try await RawPhone(node: b)
        a.setOwnPosition(lat: 37.5, lng: -122.25)
        let arrived = await phoneB.events.wait { _ in !phoneB.packets.isEmpty }
        XCTAssertTrue(arrived)
        let p = try XCTUnwrap(phoneB.packets.first)
        XCTAssertEqual(p.from, numA)
        XCTAssertFalse(p.pkiEncrypted)
        XCTAssertEqual(p.channel, UInt32(ChannelLayer.channelHash(of: keyA)))
        guard case .encrypted(let cipher)? = p.payloadVariant else { return XCTFail("not handed over encrypted") }
        let plain = try ChannelLayer.crypt(cipher, psk: keyA.channelPSK, packetId: p.id, from: p.from)
        let data = try XCTUnwrap(ChannelLayer.validData(plain))
        XCTAssertEqual(data.portnum, UInt64(PortNum.positionApp.rawValue))
        XCTAssertEqual(Double(try Position(serializedBytes: data.payload).latitudeI) / 1e7, 37.5, accuracy: 1e-6)
        // B's key does not open it.
        let wrong = try ChannelLayer.crypt(cipher, psk: keyB.channelPSK, packetId: p.id, from: p.from)
        XCTAssertNotEqual(wrong, plain)
    }

    func testSessionWithAsKeyAttributesThePositionToAliceOnBobsPhone() async throws {
        let clock = ManualClock()
        let (a, b, _, _) = readyWorld(clock: clock)
        let phone = await bobSession(
            b, clock: clock, keys: [channel("alice", keyA), channel("bob", keyB)],
            registry: [(numA, "alice"), (numB, "bob")])
        a.setOwnPosition(lat: 37.5, lng: -122.25)
        let got = await phone.received.wait { $0.contains { $0.from == self.numA } }
        XCTAssertTrue(got)
        let packet = try XCTUnwrap(phone.received.items.first { $0.from == numA })
        XCTAssertEqual(packet.attribution, .person(uid: "alice", viaChannelKey: true))
        XCTAssertEqual(packet.portNum, Int(PortNum.positionApp.rawValue))
        let positioned = await phone.positions.wait { $0.contains { $0.attributedTo == "alice" } }
        XCTAssertTrue(positioned)
        let counters = await phone.session.receiveCounters()
        XCTAssertEqual(counters.noKey, 0)
        XCTAssertEqual(counters.unboundNode, 0)
        await phone.session.stop()
        b.stop()
    }

    func testAPacketFromAnUnregisteredNodeIsDroppedAsUnboundNode() async throws {
        let clock = ManualClock()
        let (a, b, _, _) = readyWorld(clock: clock)
        let phone = await bobSession(
            b, clock: clock, keys: [channel("alice", keyA), channel("bob", keyB)], registry: [(numB, "bob")])
        a.setOwnPosition(lat: 37.5, lng: -122.25)
        let counted = await eventually { await phone.session.receiveCounters().unboundNode == 1 }
        XCTAssertTrue(counted)
        XCTAssertTrue(phone.received.items.filter { $0.from == numA }.isEmpty)
        await phone.session.stop()
        b.stop()
    }

    func testAStrangersPacketStaysUndecryptable() async throws {
        let clock = ManualClock()
        let (_, b, s, _) = readyWorld(clock: clock)
        XCTAssertNotEqual(ChannelLayer.channelHash(of: keyS), ChannelLayer.channelHash(of: keyA))
        XCTAssertNotEqual(ChannelLayer.channelHash(of: keyS), ChannelLayer.channelHash(of: keyB))
        let phone = await bobSession(
            b, clock: clock, keys: [channel("alice", keyA), channel("bob", keyB)],
            registry: [(numA, "alice"), (numB, "bob"), (numS, "stranger")])
        s.setOwnPosition(lat: 1, lng: 2)
        // The hash matches no held key, so the session counts it as noKey.
        let counted = await eventually { await phone.session.receiveCounters().noKey == 1 }
        XCTAssertTrue(counted)
        XCTAssertTrue(phone.received.items.filter { $0.from == numS }.isEmpty)
        let counters = await phone.session.receiveCounters()
        XCTAssertEqual(counters.unboundNode, 0)
        await phone.session.stop()
        b.stop()
    }

    func testANodeDecodesItsOwnChannelAndHandsOverOthersEncrypted() async throws {
        let clock = ManualClock()
        let a = SimulatedNode(clock: clock, nodeNum: numA, personalChannel: channel("alice", keyA))
        // A second node of the same person: same channel, another number.
        let a2 = SimulatedNode(clock: clock, nodeNum: numA &+ 1, personalChannel: channel("alice", keyA))
        let b = SimulatedNode(clock: clock, nodeNum: numB, personalChannel: channel("bob", keyB))
        _ = world(a, a2, b)
        let phoneA2 = try await RawPhone(node: a2)
        let phoneB = try await RawPhone(node: b)
        a.setOwnPosition(lat: 37.5, lng: -122.25)
        let both = await eventually { !phoneA2.packets.isEmpty && !phoneB.packets.isEmpty }
        XCTAssertTrue(both)
        let own = try XCTUnwrap(phoneA2.packets.first)
        guard case .decoded(let data)? = own.payloadVariant else { return XCTFail("own channel not decoded") }
        XCTAssertEqual(data.portnum, .positionApp)
        XCTAssertEqual(own.channel, 0)
        XCTAssertFalse(own.pkiEncrypted)
        guard case .encrypted(let cipher)? = phoneB.packets.first?.payloadVariant else {
            return XCTFail("another channel not handed over encrypted")
        }
        XCTAssertFalse(cipher.isEmpty)
        // The same packet, same id.
        XCTAssertEqual(own.id, phoneB.packets.first?.id)
    }

    func testAPhoneWrittenBroadcastGoesOnAirWithItsAssignedId() async throws {
        let clock = ManualClock()
        let (a, b, _, _) = readyWorld(clock: clock)
        let phoneB = try await RawPhone(node: b)
        let rig = await bobSession(a, clock: clock, keys: [], registry: [])
        let position = try Position.with { $0.latitudeI = 375_000_000 }.serializedData()
        let id = try await rig.session.send(OutgoingPacket(
            portNum: Int(PortNum.positionApp.rawValue), payload: position, to: MeshKit.broadcastNode))
        let arrived = await eventually { !phoneB.packets.isEmpty }
        XCTAssertTrue(arrived)
        let p = try XCTUnwrap(phoneB.packets.first)
        XCTAssertEqual(p.id, id)
        XCTAssertEqual(p.from, numA)
        guard case .encrypted? = p.payloadVariant else { return XCTFail("not encrypted") }
        await rig.session.stop()
        a.stop()
    }

    func testADirectPacketIsHeardOnlyByItsAddressee() async throws {
        let clock = ManualClock()
        let (a, b, s, _) = readyWorld(clock: clock)
        let phoneB = try await RawPhone(node: b)
        let phoneS = try await RawPhone(node: s)
        XCTAssertNotNil(a.transmit(port: .positionApp, payload: Data([0x08, 0x01]), to: numB))
        // S sends a broadcast after, so that "nothing yet" below means nothing was delivered.
        s.setOwnPosition(lat: 1, lng: 2)
        let delivered = await eventually { !phoneB.packets.isEmpty && !phoneS.packets.isEmpty }
        XCTAssertTrue(delivered)
        XCTAssertEqual(phoneB.packets.filter { $0.from == numA }.count, 1)
        XCTAssertTrue(phoneS.packets.filter { $0.from == numA }.isEmpty)
    }

    func testNodesWithoutAPersonalChannelHearNothing() async throws {
        let clock = ManualClock()
        let a = SimulatedNode(clock: clock, nodeNum: numA, personalChannel: channel("alice", keyA))
        let legacy = SimulatedNode(clock: clock, nodeNum: numB)
        _ = world(a, legacy)
        let phone = try await RawPhone(node: legacy)
        a.setOwnPosition(lat: 37.5, lng: -122.25)
        legacy.setOwnPosition(lat: 1, lng: 2)  // its own echo, after A's packet
        let echoed = await eventually { !phone.packets.isEmpty }
        XCTAssertTrue(echoed)
        XCTAssertEqual(phone.packets.map(\.from), [numB], "only the node's own echo")
        // And a legacy node's own position still carries no air traffic nor changes its id sequence.
        XCTAssertNil(legacy.transmit(port: .positionApp, payload: Data([1])))
    }

    func testAnOwnPositionEchoAndItsAirPacketShareOneId() async throws {
        let clock = ManualClock()
        let (a, b, _, _) = readyWorld(clock: clock)
        let phoneA = try await RawPhone(node: a)
        let phoneB = try await RawPhone(node: b)
        a.setOwnPosition(lat: 37.5, lng: -122.25)
        let both = await eventually { !phoneA.packets.isEmpty && !phoneB.packets.isEmpty }
        XCTAssertTrue(both)
        XCTAssertEqual(phoneA.packets.first?.id, phoneB.packets.first?.id)
        XCTAssertEqual(phoneA.packets.first?.from, numA)
    }
}
