import XCTest
import MeshProto
import SwiftProtobuf
@testable import MeshKit

/// Spec 15.4, 16.3 and 12 (Draft 10, "Native data is unauthenticated") on the session's receive
/// path: checklist properties P10, P11, P14 to P17 and P45. The keys are obviously fake.
final class SessionReceiveAttributionTests: XCTestCase {
    private let ownKey = try! CrewKey(bytes: Data(repeating: 0xC0, count: 32))
    private let aliceKey = try! CrewKey(bytes: Data(repeating: 0xA1, count: 32))
    private let bobKey = try! CrewKey(bytes: Data(repeating: 0xB0, count: 32))

    private let aliceNode: UInt32 = Fixtures.friendNodeNum
    private let bobNode: UInt32 = 0x3000_0001  // in the handshake's NodeDB
    private let strangerNode: UInt32 = 0x4444_0004
    private let ownSecondNode: UInt32 = 0x5555_0005

    private var registryBindings: [NodeBinding] {
        [
            NodeBinding(nodeNum: aliceNode, uid: "alice"), NodeBinding(nodeNum: bobNode, uid: "bob"),
            NodeBinding(nodeNum: ownSecondNode, uid: "me"),
        ]
    }
    private var registry: NodeRegistry { NodeRegistry(bindings: registryBindings) }

    private func context(registry: NodeRegistry? = nil, ownUid: String? = "me") -> ReceiveContext {
        ReceiveContext(
            keys: [ChannelKey(owner: "me", key: ownKey), ChannelKey(owner: "alice", key: aliceKey), ChannelKey(owner: "bob", key: bobKey)],
            registry: registry ?? self.registry, ownUid: ownUid)
    }

    private func rig(
        _ ctx: ReceiveContext? = nil, ownChannelMatches: Bool = false
    ) async -> SessionRig {
        let rig = await SessionRig.make()
        if ownChannelMatches {
            rig.node.useCrew(ownKey)
            await rig.session.requireGate(.ownPersonal(ownKey))
        }
        await rig.session.setReceiveContext(ctx ?? context())
        await rig.startAndWaitReady()
        return rig
    }

    // MARK: Builders

    private func varint(_ value: UInt64) -> [UInt8] {
        var v = value
        var out: [UInt8] = []
        while v >= 0x80 {
            out.append(UInt8(v & 0x7F) | 0x80)
            v >>= 7
        }
        out.append(UInt8(v))
        return out
    }

    /// A packet as it arrives from a node that could not decrypt it: `Data{portnum, payload}`
    /// under `key`'s channel layer, with the key's channel hash in `channel` unless given.
    private func sealed(
        _ key: CrewKey, from: UInt32, id: UInt32, portnum: UInt64, payload: Data, channel: UInt32? = nil,
        pki: Bool = false
    ) -> FromRadio {
        var plain = Data([0x08] + varint(portnum))
        plain.append(contentsOf: [0x12] + varint(UInt64(payload.count)))
        plain.append(payload)
        var p = MeshPacket()
        p.from = from
        p.to = MeshKit.broadcastNode
        p.id = id
        p.channel = channel ?? UInt32(ChannelLayer.channelHash(of: key))
        p.encrypted = try! ChannelLayer.crypt(plain, psk: key.channelPSK, packetId: id, from: from)
        p.pkiEncrypted = pki
        p.hopLimit = 2
        p.hopStart = 3
        p.rxSnr = 4
        return Fixtures.fromRadio(p)
    }

    private func positionBytes(latI: Int32 = 374_220_000, lngI: Int32 = -1_220_840_000, gpsSecs: UInt32 = 0) -> Data {
        var p = Fixtures.position(latI: latI, lngI: lngI, time: 1_700_000_000)
        if gpsSecs != 0 { p.timestamp = gpsSecs }
        return try! p.serializedData()
    }

    private func hear(_ rig: SessionRig, _ message: FromRadio) { rig.emit(rig.node.hear(message)) }

    private func node(_ rig: SessionRig, _ num: UInt32) async -> MeshNode? {
        await rig.session.nodes().first { $0.num == num }
    }

    private func notes(_ rig: SessionRig, _ code: SessionNote.Code) -> Int {
        rig.events.items.filter { if case .note(let n) = $0 { return n.code == code } else { return false } }.count
    }

    /// Waits for the session to have handled everything heard so far (a marker packet it applies).
    private func flush(_ rig: SessionRig, id: UInt32 = 0x0F00_0000) async {
        hear(rig, Fixtures.textPacket(from: 0x7777_0007, id: id, channel: 3))  // notAttributed: always emitted
        await sessionWaitFor { rig.events.packets.contains { $0.id == id } }
    }

    // MARK: Attributed native packets (P10, P11)

    func testFriendPositionIsAttributedAndApplied() async throws {
        let rig = await rig()
        hear(rig, sealed(aliceKey, from: aliceNode, id: 11, portnum: 3, payload: positionBytes()))
        await sessionWaitFor { rig.events.positions.count >= 1 }

        let position = try XCTUnwrap(rig.events.positions.first)
        XCTAssertEqual(position.nodeNum, aliceNode)
        XCTAssertEqual(position.attributedTo, "alice")
        XCTAssertEqual(position.lat, 37.422, accuracy: 1e-9)
        let stored = try sessionUnwrap(await node(rig, aliceNode))
        XCTAssertEqual(stored.position, position)
        let packet = try XCTUnwrap(rig.events.packets.first)
        XCTAssertEqual(packet.attribution, .person(uid: "alice", viaChannelKey: true))
        XCTAssertEqual(packet.portNum, Int(PortNum.positionApp.rawValue))
        let counters = await rig.session.receiveCounters()
        XCTAssertEqual(counters, ReceiveCounters())
        await rig.stop()
    }

    func testFriendNodeInfoAndTelemetryAreApplied() async throws {
        let rig = await rig()
        let user = try Fixtures.user(num: aliceNode, longName: "Alice", shortName: "ALC").serializedData()
        hear(rig, sealed(aliceKey, from: aliceNode, id: 12, portnum: 4, payload: user))
        var telemetry = Telemetry()
        telemetry.deviceMetrics = Fixtures.deviceMetrics(batteryLevel: 61)
        hear(rig, sealed(aliceKey, from: aliceNode, id: 13, portnum: 67, payload: try telemetry.serializedData()))
        await sessionWaitFor { rig.events.packets.count >= 2 }

        let stored = try sessionUnwrap(await node(rig, aliceNode))
        XCTAssertEqual(stored.user?.longName, "Alice")
        XCTAssertEqual(stored.batteryLevel, 61)
        XCTAssertEqual(rig.events.packets.map(\.portNum), [4, 67])
        XCTAssertTrue(rig.events.packets.allSatisfy { $0.attribution == .person(uid: "alice", viaChannelKey: true) })
        await rig.stop()
    }

    func testTheKeyringOrderDoesNotChangeTheResult() async throws {
        // P10 at the session level: the same keys in the reverse order attribute the same way.
        var reversed = context()
        reversed.keys.reverse()
        let rig = await rig(reversed)
        hear(rig, sealed(bobKey, from: bobNode, id: 14, portnum: 3, payload: positionBytes()))
        await sessionWaitFor { rig.events.positions.count >= 1 }
        XCTAssertEqual(rig.events.positions.first?.attributedTo, "bob")
        await rig.stop()
    }

    func testAKeyIsNeverChosenByTheSendingNodeAlone() async throws {
        // P11: bob's node sends under alice's key; alice's key decrypts but bob's node is not
        // alice's, so it is dropped as unbound, not attributed to bob.
        let rig = await rig()
        hear(rig, sealed(aliceKey, from: bobNode, id: 15, portnum: 3, payload: positionBytes()))
        await flush(rig)
        XCTAssertTrue(rig.events.positions.isEmpty)
        let counters = await rig.session.receiveCounters()
        XCTAssertEqual(counters.unboundNode, 1)
        await rig.stop()
    }

    // MARK: Drops (P16)

    func testStrangersPacketIsDroppedSilently() async throws {
        let rig = await rig()
        let stranger = try CrewKey(bytes: Data(repeating: 0x5E, count: 32))
        var packet = sealed(stranger, from: strangerNode, id: 21, portnum: 3, payload: positionBytes())
        // Make sure the hash is no key's, so there is no candidate at all.
        let held = [ownKey, aliceKey, bobKey].map { UInt32(ChannelLayer.channelHash(of: $0)) }
        if held.contains(packet.packet.channel) {
            packet.packet.channel = (0..<256).first { !held.contains($0) } ?? 0
        }
        hear(rig, packet)
        await flush(rig)

        let heardStranger = await node(rig, strangerNode)
        XCTAssertNil(heardStranger)
        XCTAssertTrue(rig.events.positions.isEmpty)
        XCTAssertEqual(rig.events.packets.count, 1, "only the marker")
        XCTAssertEqual(notes(rig, .unboundNode), 0)
        XCTAssertEqual(notes(rig, .ignoredPacket), 0)
        let counters = await rig.session.receiveCounters()
        XCTAssertEqual(counters.noKey, 1)
        XCTAssertEqual(counters.unboundNode, 0)
        await rig.stop()
    }

    func testValidJunkFromAnUnregisteredNodeIsUnboundAndNothingIsApplied() async throws {
        let rig = await rig()
        hear(rig, sealed(aliceKey, from: strangerNode, id: 22, portnum: 3, payload: positionBytes()))
        await flush(rig)

        let heardStranger = await node(rig, strangerNode)
        XCTAssertNil(heardStranger, "no NodeDB entry")
        XCTAssertTrue(rig.events.positions.isEmpty)
        XCTAssertTrue(rig.positionStream.items.isEmpty)
        XCTAssertEqual(rig.events.packets.count, 1, "only the marker: nothing emitted for the unbound packet")
        XCTAssertEqual(notes(rig, .unboundNode), 1)
        XCTAssertEqual(notes(rig, .unboundNodeWarnable), 0, "a position is not an envelope carrying the key id")
        let counters = await rig.session.receiveCounters()
        XCTAssertEqual(counters.unboundNode, 1)
        await rig.stop()
    }

    func testAnUnboundEnvelopeCarryingTheOwnersKeyIdIsWarnableWithoutBeingShown() async throws {
        let rig = await rig()
        let envelope = try CrewCipher(crewKey: aliceKey).seal(
            .text(TextMessage(sentAtMs: 1, text: "secret words")), fromNode: strangerNode)
        hear(rig, sealed(aliceKey, from: strangerNode, id: 23, portnum: 256, payload: envelope))
        await flush(rig)

        XCTAssertEqual(notes(rig, .unboundNode), 1)
        XCTAssertEqual(notes(rig, .unboundNodeWarnable), 1)
        XCTAssertEqual(rig.events.packets.count, 1, "the envelope never reaches the engine")
        XCTAssertFalse(rig.events.logs.joined().contains("secret"))
        await rig.stop()
    }

    func testANodeListedUnderTwoPersonsIsRegisteredToNone() async throws {
        let both = NodeRegistry(bindings: [
            NodeBinding(nodeNum: strangerNode, uid: "alice"), NodeBinding(nodeNum: strangerNode, uid: "bob"),
        ])
        let rig = await rig(context(registry: both))
        hear(rig, sealed(aliceKey, from: strangerNode, id: 24, portnum: 3, payload: positionBytes()))
        hear(rig, sealed(bobKey, from: strangerNode, id: 25, portnum: 3, payload: positionBytes()))
        await flush(rig)
        XCTAssertTrue(rig.events.positions.isEmpty)
        let counters = await rig.session.receiveCounters()
        XCTAssertEqual(counters.unboundNode, 2)
        await rig.stop()
    }

    func testANodeListedTwiceUnderOnePersonIsThatPersons() async throws {
        let twice = NodeRegistry(bindings: [
            NodeBinding(nodeNum: strangerNode, uid: "alice"), NodeBinding(nodeNum: strangerNode, uid: "alice"),
        ])
        let rig = await rig(context(registry: twice))
        hear(rig, sealed(aliceKey, from: strangerNode, id: 26, portnum: 3, payload: positionBytes()))
        await sessionWaitFor { rig.events.positions.count >= 1 }
        XCTAssertEqual(rig.events.positions.first?.attributedTo, "alice")
        await rig.stop()
    }

    func testTheRegistryReplacedAtRunTimeTakesEffectOnTheNextPacket() async throws {
        let rig = await rig()
        hear(rig, sealed(aliceKey, from: strangerNode, id: 27, portnum: 3, payload: positionBytes()))
        await flush(rig)
        XCTAssertTrue(rig.events.positions.isEmpty)

        let grown = NodeRegistry(bindings: registryBindings + [NodeBinding(nodeNum: strangerNode, uid: "alice")])
        await rig.session.setReceiveContext(context(registry: grown))
        // The same packet again: the unbound drop was not remembered as a repeat.
        hear(rig, sealed(aliceKey, from: strangerNode, id: 27, portnum: 3, payload: positionBytes()))
        await sessionWaitFor { rig.events.positions.count >= 1 }
        XCTAssertEqual(rig.events.positions.first?.attributedTo, "alice")

        // And a removal takes effect too.
        await rig.session.setReceiveContext(context())
        hear(rig, sealed(aliceKey, from: strangerNode, id: 28, portnum: 3, payload: positionBytes()))
        await flush(rig, id: 0x0F00_0001)
        XCTAssertEqual(rig.events.positions.count, 1)
        await rig.stop()
    }

    func testARosterAnnounceNeverChangesTheRegistry() async throws {
        // P17: the only way to set the registry is `setReceiveContext`; an announce naming a new
        // node for alice, from alice's registered node, leaves a packet from that node unbound.
        let rig = await rig()
        let announce = try CrewCipher(crewKey: aliceKey).seal(
            .rosterAnnounce(RosterAnnounce(sentAtMs: 1, uid: "alice", displayName: "Alice", nodeNum: aliceNode)),
            fromNode: aliceNode)
        hear(rig, sealed(aliceKey, from: aliceNode, id: 29, portnum: 256, payload: announce))
        await sessionWaitFor { rig.events.packets.contains { $0.id == 29 } }
        hear(rig, sealed(aliceKey, from: strangerNode, id: 30, portnum: 3, payload: positionBytes()))
        await flush(rig)
        XCTAssertTrue(rig.events.positions.isEmpty)
        let counters = await rig.session.receiveCounters()
        XCTAssertEqual(counters.unboundNode, 1)
        await rig.stop()
    }

    // MARK: The own node (16.3)

    func testTheOwnNodeCountsAsRegisteredToTheOwnPersonAlone() async throws {
        let rig = await rig(context(registry: NodeRegistry()))  // an empty registry
        // Own key from the own node: accepted whatever the registry says.
        hear(rig, sealed(ownKey, from: Fixtures.ownNodeNum, id: 31, portnum: 3, payload: positionBytes()))
        await sessionWaitFor { rig.events.positions.count >= 1 }
        XCTAssertEqual(rig.events.positions.first?.attributedTo, "me")
        // Alice's key from the own node: the own node is nobody else's.
        hear(rig, sealed(aliceKey, from: Fixtures.ownNodeNum, id: 32, portnum: 3, payload: positionBytes()))
        await flush(rig)
        XCTAssertEqual(rig.events.positions.count, 1)
        let counters = await rig.session.receiveCounters()
        XCTAssertEqual(counters.unboundNode, 1)
        await rig.stop()
    }

    // MARK: Node-decoded packets (P14, P45)

    func testADecodedPacketOnChannelZeroIsTheOwnPersonsWhileTheMatchHolds() async throws {
        let rig = await rig(ownChannelMatches: true)
        hear(rig, Fixtures.positionPacket(from: Fixtures.ownNodeNum, id: 41, channel: 0))
        hear(rig, Fixtures.positionPacket(from: ownSecondNode, id: 42, channel: 0))
        await sessionWaitFor { rig.events.packets.count >= 2 }
        XCTAssertEqual(rig.events.packets.map(\.attribution), [
            .person(uid: "me", viaChannelKey: false), .person(uid: "me", viaChannelKey: false),
        ])
        XCTAssertEqual(rig.events.positions.map(\.attributedTo), ["me", "me"])
        await rig.stop()
    }

    func testADecodedPacketOnChannelZeroWithoutTheMatchIsUnbound() async throws {
        let rig = await SessionRig.make()  // the node's channel 0 holds another channel
        await rig.session.requireGate(.ownPersonal(ownKey))
        await rig.session.setReceiveContext(context())
        await rig.startAndWaitReady()
        let match = await rig.session.crewMatchHolds()
        XCTAssertEqual(match, false)
        hear(rig, Fixtures.positionPacket(from: Fixtures.ownNodeNum, id: 43, channel: 0))
        await flush(rig)
        XCTAssertTrue(rig.events.positions.isEmpty)
        XCTAssertEqual(rig.events.packets.count, 1, "only the marker")
        XCTAssertEqual(notes(rig, .unboundNode), 1)
        await rig.stop()
    }

    func testADecodedPacketFromAFriendsNodeOnChannelZeroIsUnbound() async throws {
        let rig = await rig(ownChannelMatches: true)
        hear(rig, Fixtures.positionPacket(from: aliceNode, id: 44, channel: 0))
        await flush(rig)
        XCTAssertTrue(rig.events.positions.isEmpty)
        let counters = await rig.session.receiveCounters()
        XCTAssertEqual(counters.unboundNode, 1)
        await rig.stop()
    }

    func testAClientWithoutAnOwnPersonAttributesNoDecodedPacketOnChannelZero() async throws {
        let rig = await rig(context(ownUid: nil))
        hear(rig, Fixtures.positionPacket(from: Fixtures.ownNodeNum, id: 45, channel: 0))
        await flush(rig)
        XCTAssertTrue(rig.events.positions.isEmpty)
        let counters = await rig.session.receiveCounters()
        XCTAssertEqual(counters.unboundNode, 1)
        await rig.stop()
    }

    func testPKIPacketsAreNeverAttributedFromAFriendsNodeOrTheOwnSecondNode() async throws {
        let rig = await rig(ownChannelMatches: true)
        for (i, from) in [aliceNode, ownSecondNode, Fixtures.ownNodeNum].enumerated() {
            var raw = Fixtures.rawMeshPacket(from: from, id: UInt32(50 + i), channel: 0, portNum: .privateApp, payload: Data([1, 2]))
            raw.pkiEncrypted = true
            hear(rig, Fixtures.fromRadio(raw))
        }
        await sessionWaitFor { rig.events.packets.count >= 3 }
        XCTAssertEqual(rig.events.packets.map(\.attribution), [.notAttributed, .notAttributed, .notAttributed])
        await rig.stop()
    }

    func testAPKIPacketCarryingAChannelHashIsNeverChannelDecrypted() async throws {
        let rig = await rig()
        hear(rig, sealed(aliceKey, from: aliceNode, id: 53, portnum: 3, payload: positionBytes(), pki: true))
        await flush(rig)
        XCTAssertTrue(rig.events.positions.isEmpty)
        XCTAssertEqual(notes(rig, .ignoredPacket), 1)
        let counters = await rig.session.receiveCounters()
        XCTAssertEqual(counters, ReceiveCounters())
        await rig.stop()
    }

    func testAPKIPositionStillShownToTheNodeDBButNotAttributed() async throws {
        let rig = await rig()
        var raw = Fixtures.rawMeshPacket(
            from: aliceNode, id: 54, channel: 0, portNum: .positionApp, payload: positionBytes())
        raw.pkiEncrypted = true
        hear(rig, Fixtures.fromRadio(raw))
        await sessionWaitFor { rig.events.positions.count >= 1 }
        XCTAssertNil(rig.events.positions.first?.attributedTo)
        XCTAssertEqual(rig.events.packets.first?.attribution, .notAttributed)
        await rig.stop()
    }

    func testADecodedPacketOnAnotherChannelIndexIsNotAttributed() async throws {
        let rig = await rig(ownChannelMatches: true)
        hear(rig, Fixtures.privateAppPacket(from: Fixtures.ownNodeNum, id: 55, channel: 1))
        hear(rig, Fixtures.privateAppPacket(from: aliceNode, id: 56, channel: 7))
        await sessionWaitFor { rig.events.packets.count >= 2 }
        XCTAssertEqual(rig.events.packets.map(\.attribution), [.notAttributed, .notAttributed])
        await rig.stop()
    }

    func testRoutingResultsStillResolveOurPacketsUnderAReceiveContext() async throws {
        // The relay's ack comes from a node no registry lists; it names our packet by id only.
        let rig = await SessionRig.make()
        rig.node.ackPolicy = .ackAll
        await rig.session.setReceiveContext(context())
        await rig.startAndWaitReady()
        let id = try await rig.sendPacket()
        await sessionAssertTrue(await rig.senderEvents.waitForOutcome(id, .heardOnMesh))
        await rig.stop()
    }

    func testWithoutAReceiveContextNothingIsAttributedAndEncryptedPacketsAreIgnored() async throws {
        let rig = await SessionRig.make()
        await rig.startAndWaitReady()
        hear(rig, sealed(aliceKey, from: aliceNode, id: 57, portnum: 3, payload: positionBytes()))
        hear(rig, Fixtures.positionPacket(from: aliceNode, id: 58))
        await sessionWaitFor { rig.events.packets.count >= 1 }
        XCTAssertNil(rig.events.packets.first?.attribution)
        XCTAssertNil(rig.events.positions.first?.attributedTo)
        XCTAssertEqual(notes(rig, .ignoredPacket), 1)
        await rig.stop()
    }

    // MARK: Native-data policy (spec 12, Draft 10)

    func testOnlyTheNativePortsAndPrivateAppActOnADecryptedPacket() async throws {
        let rig = await rig()
        hear(rig, sealed(aliceKey, from: aliceNode, id: 61, portnum: 1, payload: Data("hi".utf8)))  // TEXT_MESSAGE_APP
        hear(rig, sealed(aliceKey, from: aliceNode, id: 62, portnum: 5, payload: Data([1])))  // ROUTING_APP
        // A port that only equals POSITION_APP after truncation to 32 bits is another port.
        hear(rig, sealed(aliceKey, from: aliceNode, id: 63, portnum: (1 << 32) + 3, payload: positionBytes()))
        hear(rig, sealed(aliceKey, from: aliceNode, id: 64, portnum: 256, payload: Data([9])))
        await sessionWaitFor { rig.events.packets.count >= 1 }
        await rig.settle()
        XCTAssertEqual(rig.events.packets.map(\.portNum), [256])
        XCTAssertEqual(rig.events.packets.first?.attribution, .person(uid: "alice", viaChannelKey: true))
        XCTAssertTrue(rig.events.positions.isEmpty)
        await rig.stop()
    }

    func testADecryptedPayloadThatDoesNotParseIsDropped() async throws {
        let rig = await rig()
        hear(rig, sealed(aliceKey, from: aliceNode, id: 65, portnum: 3, payload: Data([0xFF, 0xFF, 0xFF])))
        await sessionWaitFor { self.notes(rig, .undecodablePosition) >= 1 }
        XCTAssertTrue(rig.events.positions.isEmpty)
        let stored = try sessionUnwrap(await node(rig, aliceNode))
        XCTAssertNil(stored.position)
        await rig.stop()
    }

    func testARepeatedDecryptedPacketIsDropped() async throws {
        let rig = await rig()
        let packet = sealed(aliceKey, from: aliceNode, id: 66, portnum: 3, payload: positionBytes())
        hear(rig, packet)
        await sessionWaitFor { rig.events.positions.count >= 1 }
        hear(rig, packet)
        await flush(rig)
        XCTAssertEqual(rig.events.positions.count, 1)
        XCTAssertEqual(rig.events.packets.filter { $0.id == 66 }.count, 1)
        let counters = await rig.session.receiveCounters()
        XCTAssertEqual(counters.repeated, 1)
        // Another node's packet with the same id is not a repeat.
        hear(rig, sealed(bobKey, from: bobNode, id: 66, portnum: 3, payload: positionBytes()))
        await sessionWaitFor { rig.events.positions.count >= 2 }
        await rig.stop()
    }

    func testAnOlderPositionDoesNotMoveTheMarker() async throws {
        let rig = await rig()
        hear(rig, sealed(aliceKey, from: aliceNode, id: 67, portnum: 3, payload: positionBytes(latI: 100_000_000, gpsSecs: 2_000)))
        await sessionWaitFor { rig.events.positions.count >= 1 }
        hear(rig, sealed(aliceKey, from: aliceNode, id: 68, portnum: 3, payload: positionBytes(latI: 200_000_000, gpsSecs: 1_000)))
        await flush(rig)
        XCTAssertEqual(rig.events.positions.count, 1)
        let kept = try sessionUnwrap(await node(rig, aliceNode))
        XCTAssertEqual(kept.position?.lat ?? 0, 10.0, accuracy: 1e-9)
        let counters = await rig.session.receiveCounters()
        XCTAssertEqual(counters.stalePosition, 1)
        // A newer one does.
        hear(rig, sealed(aliceKey, from: aliceNode, id: 69, portnum: 3, payload: positionBytes(latI: 300_000_000, gpsSecs: 3_000)))
        await sessionWaitFor { rig.events.positions.count >= 2 }
        let moved = try sessionUnwrap(await node(rig, aliceNode))
        XCTAssertEqual(moved.position?.lat ?? 0, 30.0, accuracy: 1e-9)
        await rig.stop()
    }

    /// Rig clock: `ManualClock` starts at 1_700_000_000 s.
    func testAFutureStampedPositionNeverFreezesTheGenuineOnes() async throws {
        let rig = await rig()
        let tenYears: UInt32 = 1_700_000_000 + 315_360_000
        hear(rig, sealed(aliceKey, from: aliceNode, id: 70, portnum: 3, payload: positionBytes(latI: 100_000_000, gpsSecs: tenYears)))
        await sessionWaitFor { rig.events.positions.count >= 1 }
        hear(rig, sealed(aliceKey, from: aliceNode, id: 71, portnum: 3, payload: positionBytes(latI: 200_000_000, gpsSecs: 1_700_000_000)))
        await sessionWaitFor { rig.events.positions.count >= 2 }
        let counters = await rig.session.receiveCounters()
        XCTAssertEqual(counters.stalePosition, 0)
        let kept = try sessionUnwrap(await node(rig, aliceNode))
        XCTAssertEqual(kept.position?.lat ?? 0, 20.0, accuracy: 1e-9)
        // The genuine one is the baseline: an older one is stale, a newer one is not.
        hear(rig, sealed(aliceKey, from: aliceNode, id: 72, portnum: 3, payload: positionBytes(latI: 300_000_000, gpsSecs: 1_699_999_000)))
        await flush(rig)
        let after = await rig.session.receiveCounters()
        XCTAssertEqual(after.stalePosition, 1)
        await rig.stop()
    }

    /// Review R1: AES-CTR is malleable, so an outsider can move a recorded position's stamp a few
    /// minutes ahead. A stamp more than the position clock tolerance (60 s) ahead is never the baseline.
    func testAStampNineMinutesAheadIsNoBaselineAndTheGenuineOnesAreNotStale() async throws {
        let rig = await rig()
        hear(rig, sealed(aliceKey, from: aliceNode, id: 77, portnum: 3, payload: positionBytes(latI: 100_000_000, gpsSecs: 1_700_000_540)))
        await sessionWaitFor { rig.events.positions.count >= 1 }
        hear(rig, sealed(aliceKey, from: aliceNode, id: 78, portnum: 3, payload: positionBytes(latI: 200_000_000, gpsSecs: 1_700_000_000)))
        await sessionWaitFor { rig.events.positions.count >= 2 }
        let counters = await rig.session.receiveCounters()
        XCTAssertEqual(counters.stalePosition, 0)
        let kept = try sessionUnwrap(await node(rig, aliceNode))
        XCTAssertEqual(kept.position?.lat ?? 0, 20.0, accuracy: 1e-9)
        await rig.stop()
    }

    /// The bound still works inside the tolerance: a stamp 30 s ahead is a baseline (capped at its
    /// arrival time, so a replay stamped before the arrival is stale).
    func testAStampThirtySecondsAheadStillMakesAnOlderOneStale() async throws {
        let rig = await rig()
        hear(rig, sealed(aliceKey, from: aliceNode, id: 79, portnum: 3, payload: positionBytes(latI: 100_000_000, gpsSecs: 1_700_000_030)))
        await sessionWaitFor { rig.events.positions.count >= 1 }
        hear(rig, sealed(aliceKey, from: aliceNode, id: 80, portnum: 3, payload: positionBytes(latI: 200_000_000, gpsSecs: 1_699_999_990)))
        await flush(rig)
        let counters = await rig.session.receiveCounters()
        XCTAssertEqual(counters.stalePosition, 1)
        XCTAssertEqual(rig.events.positions.count, 1)
        await rig.stop()
    }

    /// Review R1b: a baseline stamped ahead (inside the tolerance) is capped at its arrival time, so
    /// it cannot block genuine positions stamped after it arrived; a replay stamped before still drops.
    func testABaselineStampedAheadNeverBlocksPositionsStampedAfterItArrived() async throws {
        let rig = await rig()
        hear(rig, sealed(aliceKey, from: aliceNode, id: 81, portnum: 3, payload: positionBytes(latI: 100_000_000, gpsSecs: 1_700_000_030)))
        await sessionWaitFor { rig.events.positions.count >= 1 }
        await rig.clock.advance(byMs: 5_000)
        hear(rig, sealed(aliceKey, from: aliceNode, id: 82, portnum: 3, payload: positionBytes(latI: 200_000_000, gpsSecs: 1_700_000_005)))
        await sessionWaitFor { rig.events.positions.count >= 2 }
        let counters = await rig.session.receiveCounters()
        XCTAssertEqual(counters.stalePosition, 0)
        let kept = try sessionUnwrap(await node(rig, aliceNode))
        XCTAssertEqual(kept.position?.lat ?? 0, 20.0, accuracy: 1e-9)
        // A replay stamped before the baseline's arrival is still stale.
        hear(rig, sealed(aliceKey, from: aliceNode, id: 83, portnum: 3, payload: positionBytes(latI: 300_000_000, gpsSecs: 1_699_999_990)))
        await flush(rig)
        let after = await rig.session.receiveCounters()
        XCTAssertEqual(after.stalePosition, 1)
        XCTAssertEqual(rig.events.positions.count, 2)
        await rig.stop()
    }

    func testAPKIPositionFromAFriendsNodeIsNoBaselineForTheAttributedOnes() async throws {
        let rig = await rig()
        // Not attributed (PKI), and inside the 10-minute bound, but newer than the genuine one below.
        var raw = Fixtures.rawMeshPacket(
            from: aliceNode, id: 73, channel: 0, portNum: .positionApp,
            payload: positionBytes(latI: 100_000_000, gpsSecs: 1_700_000_300))
        raw.pkiEncrypted = true
        hear(rig, Fixtures.fromRadio(raw))
        await sessionWaitFor { rig.events.positions.count >= 1 }
        XCTAssertNil(rig.events.positions.first?.attributedTo)
        hear(rig, sealed(aliceKey, from: aliceNode, id: 74, portnum: 3, payload: positionBytes(latI: 200_000_000, gpsSecs: 1_700_000_000)))
        await sessionWaitFor { rig.events.positions.count >= 2 }
        XCTAssertEqual(rig.events.positions.last?.attributedTo, "alice")
        let counters = await rig.session.receiveCounters()
        XCTAssertEqual(counters.stalePosition, 0)
        await rig.stop()
    }

    func testAFutureStampedPKIPositionNeverFreezesTheGenuineOnes() async throws {
        let rig = await rig()
        var raw = Fixtures.rawMeshPacket(
            from: aliceNode, id: 75, channel: 0, portNum: .positionApp,
            payload: positionBytes(latI: 100_000_000, gpsSecs: 1_700_000_000 + 315_360_000))
        raw.pkiEncrypted = true
        hear(rig, Fixtures.fromRadio(raw))
        await sessionWaitFor { rig.events.positions.count >= 1 }
        hear(rig, sealed(aliceKey, from: aliceNode, id: 76, portnum: 3, payload: positionBytes(latI: 200_000_000, gpsSecs: 1_700_000_000)))
        await sessionWaitFor { rig.events.positions.count >= 2 }
        let counters = await rig.session.receiveCounters()
        XCTAssertEqual(counters.stalePosition, 0)
        await rig.stop()
    }

    // MARK: Pieces

    func testTheRecentCacheIsBoundedInIdsAgeAndNodes() {
        var cache = RecentPacketCache()
        XCTAssertFalse(cache.isRepeat(from: 1, id: 1, nowMs: 0))
        XCTAssertTrue(cache.isRepeat(from: 1, id: 1, nowMs: 1_000))
        XCTAssertFalse(cache.isRepeat(from: 2, id: 1, nowMs: 1_000), "per node")
        // Age: forgotten after 15 minutes.
        XCTAssertTrue(cache.isRepeat(from: 1, id: 1, nowMs: RecentPacketCache.maxAgeMs - 1))
        XCTAssertFalse(cache.isRepeat(from: 1, id: 1, nowMs: RecentPacketCache.maxAgeMs + 1))
        // Ids: the 65th id pushes the oldest out.
        var ids = RecentPacketCache()
        for i in 0..<UInt32(RecentPacketCache.idsPerNode + 1) { _ = ids.isRepeat(from: 9, id: 100 + i, nowMs: Int64(i)) }
        XCTAssertFalse(ids.isRepeat(from: 9, id: 100, nowMs: 100), "the first id was evicted")
        XCTAssertTrue(ids.isRepeat(from: 9, id: 150, nowMs: 100))
        // Nodes: the least recently touched node goes first.
        var nodes = RecentPacketCache()
        for n in 0..<UInt32(RecentPacketCache.maxNodes + 10) { _ = nodes.isRepeat(from: n, id: 1, nowMs: Int64(n)) }
        XCTAssertEqual(nodes.nodeCount, RecentPacketCache.maxNodes)
        XCTAssertFalse(nodes.isRepeat(from: 0, id: 1, nowMs: 10_000), "node 0 was evicted")
    }

    func testAPositionKeepsItsAttributionThroughCodableAndOldJSONHasNone() throws {
        let p = NodePosition(nodeNum: 1, lat: 1, lng: 2, origin: .packet, attributedTo: "alice")
        let round = try JSONDecoder().decode(NodePosition.self, from: JSONEncoder().encode(p))
        XCTAssertEqual(round.attributedTo, "alice")
        let old = Data(#"{"nodeNum":1,"lat":1,"lng":2,"fixTimeMs":0,"receivedAtMs":0,"precisionBits":0,"origin":"packet"}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(NodePosition.self, from: old).attributedTo)
    }

    func testTheUnboundNoteLevels() {
        XCTAssertEqual(DiagnosticKind.sessionNote(code: .unboundNode, node: nil, error: nil).level, .info)
        XCTAssertEqual(DiagnosticKind.sessionNote(code: .unboundNodeWarnable, node: nil, error: nil).level, .warning)
    }

    func testAttributionComparesUidsAsBytes() {
        XCTAssertNotEqual(
            PacketAttribution.person(uid: "\u{00E9}", viaChannelKey: true),
            PacketAttribution.person(uid: "e\u{0301}", viaChannelKey: true))
        XCTAssertNotEqual(PacketAttribution.person(uid: "a", viaChannelKey: true), .person(uid: "a", viaChannelKey: false))
    }
}
