import Foundation
import MeshProto
import XCTest
@testable import MeshKit

/// Draft 10 end to end (design D2b, Part X): `MeshClient` (Session on a simulated node, engine, keyring)
/// for two or three people and a crew, with the packets one node wrote carried to the other as a node
/// hands over a packet it could not decrypt (channel layer of the sender's personal key, spec 15.4).
/// Each test names the checklist properties it exercises. The keys are obviously fake. UNVERIFIED
/// against a real node: the simulated nodes share one node number, so a carried packet is re-sealed
/// under the node number the receiving side knows the sender by.
final class Draft10LoopbackTests: XCTestCase {
    private let aliceKey = Draft10LoopbackTests.key(0xA7)
    private let bobKey = Draft10LoopbackTests.key(0xB7)
    private let carolKey = Draft10LoopbackTests.key(0xC7)
    private let strangerKey = Draft10LoopbackTests.key(0xD7)
    private let crewA = MeshClientRig.crewA
    private let aliceNode: UInt32 = 0x6666_0007
    private let bobNode: UInt32 = 0x6666_0008
    private let carolNode: UInt32 = 0x6666_0009
    private let strangerNode: UInt32 = 0x6666_000A
    private let ownNode = SimulatedNode.ownNodeNum

    private static func key(_ byte: UInt8) -> CrewKey {
        try! CrewKey(bytes: Data(repeating: byte, count: 32))
    }

    private func rig(for key: CrewKey) -> MeshClientRig {
        MeshClientRig(scenario: .configured(key, blePin: SimRig.pin))
    }

    private func ring(uid: String, own: CrewKey?, friends: [(String, CrewKey)] = []) -> Keyring {
        var ring = Keyring(ownUid: uid, ownKey: own)
        for (friend, key) in friends { try! ring.setFriendKeyFromHost(uid: friend, key: key) }
        return ring
    }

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

    /// A data message on `port` carrying `payload`, channel-encrypted under `channelKey` from `node`.
    private func frame(
        _ payload: Data, port: PortNum, channelKey: CrewKey, from node: UInt32, id: UInt32
    ) -> FromRadio {
        var plain = Data([0x08] + varint(UInt64(port.rawValue)))
        plain.append(contentsOf: [0x12] + varint(UInt64(payload.count)))
        plain.append(payload)
        var p = MeshPacket()
        p.from = node
        p.to = MeshKit.broadcastNode
        p.id = id
        p.channel = UInt32(ChannelLayer.channelHash(of: channelKey))
        p.encrypted = try! ChannelLayer.crypt(plain, psk: channelKey.channelPSK, packetId: id, from: node)
        p.hopLimit = 2
        p.hopStart = 3
        return Fixtures.fromRadio(p)
    }

    private func positionFrame(channelKey: CrewKey, from node: UInt32, id: UInt32) throws -> FromRadio {
        let bytes = try Fixtures.position(time: 1_700_000_000).serializedData()
        return frame(bytes, port: .positionApp, channelKey: channelKey, from: node, id: id)
    }

    private func envelopeFrame(
        _ body: EnvelopeBody, msgId: UInt64, with sealKey: CrewKey, channelKey: CrewKey, from node: UInt32, id: UInt32
    ) throws -> FromRadio {
        let payload = try CrewCipher(crewKey: sealKey).seal(
            body, fromNode: node, nonce: DeliveryNonces.nonce(forMsgId: msgId))
        return frame(payload, port: .privateApp, channelKey: channelKey, from: node, id: id)
    }

    /// The first `PRIVATE_APP` packet the rig's client wrote that opens with `sealKey`, carried to
    /// another node: sealed again as `asNode` under `channelKey`.
    private func carried(
        from rig: MeshClientRig, sealedWith sealKey: CrewKey, channelKey: CrewKey, as asNode: UInt32, id: UInt32,
        transform: (EnvelopeBody) -> EnvelopeBody = { $0 }
    ) throws -> FromRadio {
        let cipher = CrewCipher(crewKey: sealKey)
        for packet in rig.node.packets(port: .privateApp) {
            guard case .decoded(let data)? = packet.payloadVariant,
                let opened = try? cipher.open(data.payload, fromNode: ownNode)
            else { continue }
            return try envelopeFrame(
                transform(opened.body), msgId: opened.msgId, with: sealKey, channelKey: channelKey, from: asNode,
                id: id)
        }
        throw XCTSkip("no packet opens with that key")
    }

    private func written(_ rig: MeshClientRig, openedWith key: CrewKey) -> [OpenedEnvelope] {
        let cipher = CrewCipher(crewKey: key)
        return rig.node.packets(port: .privateApp).compactMap { packet in
            guard case .decoded(let data)? = packet.payloadVariant else { return nil }
            return try? cipher.open(data.payload, fromNode: ownNode)
        }
    }

    private func counters(_ client: MeshClient) async -> ReceiveCounters {
        guard let session = await client.currentSession() else { return ReceiveCounters() }
        return await session.receiveCounters()
    }

    // MARK: Position attribution (P10, P11, P13 through the client)

    /// A friend's native position, heard under the friend's personal channel from the friend's registered
    /// node, is shown on the map and attributed to the friend; a stranger's packet on a hash no key
    /// matches is dropped silently.
    func testAFriendsPositionIsAttributedAndAStrangersIsDropped() async throws {
        let rigB = rig(for: bobKey)
        let (bob, _) = await rigB.readyKeyedClient(
            crew: nil, keyring: ring(uid: "bob", own: bobKey, friends: [("alice", aliceKey)]),
            registry: NodeRegistry(bindings: [NodeBinding(nodeNum: aliceNode, uid: "alice")]))

        rigB.node.emitIfLinked([.fromRadio(try positionFrame(channelKey: strangerKey, from: strangerNode, id: 0x301))])
        rigB.node.emitIfLinked([.fromRadio(try positionFrame(channelKey: aliceKey, from: aliceNode, id: 0x302))])
        let shown = await eventually { await bob.nodes().first { $0.num == self.aliceNode }?.position != nil }
        XCTAssertTrue(shown)
        let aliceNodes = await bob.nodes()
        let alice = try XCTUnwrap(aliceNodes.first { $0.num == aliceNode })
        XCTAssertEqual(alice.position?.attributedTo, "alice")
        XCTAssertEqual(try XCTUnwrap(alice.position).lat, 37.422, accuracy: 1e-9)
        let strangers = await bob.nodes().first { $0.num == strangerNode }
        XCTAssertNil(strangers, "no key matches: nothing is applied")
        let c = await counters(bob)
        XCTAssertEqual(c.noKey, 1)
        XCTAssertEqual(c.unboundNode, 0)
        await bob.stop()
    }

    // MARK: Event to friends and crew text with receipts (P22, P24, P26, P27, P43)

    /// Alice sends a status to all friends and a text to the crew. Bob's client shows the event as hers
    /// with the personal-key role and the text with the crew-key role; it receipts the text only, under
    /// the crew key; the receipt carried back ends the text `.delivered`, and the event ends `.sent`
    /// without any receipt.
    func testAnEventToFriendsAndACrewTextTravelWithoutMixingKeys() async throws {
        let rigA = rig(for: aliceKey)
        let (alice, _) = await rigA.readyKeyedClient(
            crew: crewA, keyring: ring(uid: "alice", own: aliceKey, friends: [("bob", bobKey)]),
            registry: NodeRegistry(bindings: [NodeBinding(nodeNum: bobNode, uid: "bob")]))
        let rigB = rig(for: bobKey)
        let (bob, eventsB) = await rigB.readyKeyedClient(
            crew: crewA, keyring: ring(uid: "bob", own: bobKey, friends: [("alice", aliceKey)]),
            registry: NodeRegistry(bindings: [NodeBinding(nodeNum: aliceNode, uid: "alice")]))

        let event = try await alice.send(event: .going, ref: "set-1", audience: .friends)
        let text = try await alice.send(text: "meet at the gate")
        XCTAssertEqual(event.audience, .friends)
        XCTAssertEqual(text.audience, .crew(keyId: crewA.crewKey.keyId))
        XCTAssertNotEqual(event.msgId, text.msgId, "one key per envelope: two msgIds (P22)")
        let wrote = await eventually {
            self.written(rigA, openedWith: aliceKey).count >= 1 && self.written(rigA, openedWith: self.crewA.crewKey).count >= 1
        }
        XCTAssertTrue(wrote)

        rigB.node.emitIfLinked([
            .fromRadio(try carried(from: rigA, sealedWith: aliceKey, channelKey: aliceKey, as: aliceNode, id: 0x401)),
            .fromRadio(try carried(from: rigA, sealedWith: crewA.crewKey, channelKey: aliceKey, as: aliceNode, id: 0x402)),
        ])
        let shown = await eventsB.wait { _ in !eventsB.loopbackEvents.isEmpty && !eventsB.incomingTexts.isEmpty }
        XCTAssertTrue(shown)
        let incomingEvent = try XCTUnwrap(eventsB.loopbackEvents.first)
        XCTAssertEqual(incomingEvent.ownerUid, "alice")
        XCTAssertEqual(incomingEvent.key, .personal(owner: "alice"))
        let incomingText = try XCTUnwrap(eventsB.incomingTexts.first)
        XCTAssertEqual(incomingText.ownerUid, "alice")
        XCTAssertEqual(incomingText.key, .crew)

        // Bob's one receipt envelope, after the quiet delay, is sealed with the crew key and lists the
        // text only: nothing for the personal-key event (P24, P27).
        let receipted = await rigB.drive { self.written(rigB, openedWith: self.crewA.crewKey).count >= 1 }
        XCTAssertTrue(receipted)
        await rigB.clock.advance(byMs: 60_000)
        await rigB.settle()
        XCTAssertEqual(rigB.node.packets(port: .privateApp).count, 1, "one receipts envelope, nothing for the event")
        XCTAssertTrue(written(rigB, openedWith: bobKey).isEmpty, "no envelope sealed with the personal key")
        guard case .receipts(let batch) = try XCTUnwrap(written(rigB, openedWith: crewA.crewKey).first).body else {
            return XCTFail("expected receipts")
        }
        XCTAssertEqual(batch.receipts.map(\.msgId), [text.msgId])

        // Carried back (Bob names Alice's node by his alias; Alice knows herself by the node's number).
        let back = try carried(
            from: rigB, sealedWith: crewA.crewKey, channelKey: bobKey, as: bobNode, id: 0x403,
            transform: { [aliceNode, ownNode] body in
                guard case .receipts(var batch) = body else { return body }
                batch.receipts = batch.receipts.map {
                    $0.fromNode == aliceNode ? Receipt(fromNode: ownNode, msgId: $0.msgId) : $0
                }
                return .receipts(batch)
            })
        rigA.node.emitIfLinked([.fromRadio(back)])
        let delivered = await eventually { await alice.outbound().first { $0.msgId == text.msgId }?.state == .delivered }
        XCTAssertTrue(delivered)
        let sent = await rigA.drive { await alice.outboundEvents().first { $0.msgId == event.msgId }?.state == .sent }
        XCTAssertTrue(sent, "an event to friends ends sent, never waiting for a receipt (P25, P26)")
        await alice.stop()
        await bob.stop()
    }

    // MARK: Unbound node (P15, P16, P17)

    /// A packet that decrypts under a held friend key from a node no registry binding vouches for is
    /// dropped before anything is shown or written, and the window is untouched: once the host registers
    /// the node, the same envelope (heard again) is shown. A roster announce never registers a node.
    func testAnUnboundNodeIsDroppedUntilTheHostRegistersIt() async throws {
        let rigB = rig(for: bobKey)
        let (bob, eventsB) = await rigB.readyKeyedClient(
            crew: nil, keyring: ring(uid: "bob", own: bobKey, friends: [("carol", carolKey)]))

        let body = EnvelopeBody.event(EventMessage(sentAtMs: rigB.clock.nowMs(), kind: .going, ref: "set-9"))
        rigB.node.emitIfLinked([
            .fromRadio(try envelopeFrame(body, msgId: 0x7001, with: carolKey, channelKey: carolKey, from: carolNode, id: 0x501))
        ])
        rigB.node.emitIfLinked([.fromRadio(try positionFrame(channelKey: carolKey, from: carolNode, id: 0x502))])
        let counted = await eventually { await self.counters(bob).unboundNode == 2 }
        XCTAssertTrue(counted)
        XCTAssertTrue(eventsB.loopbackEvents.isEmpty)
        let heard = await bob.nodes().first { $0.num == carolNode }
        XCTAssertNil(heard, "an unbound packet never reaches the NodeDB")
        XCTAssertEqual(rigB.node.packets(port: .privateApp).count, 0)

        // A roster announce under the same key, from the same unbound node, changes no registry.
        let announce = EnvelopeBody.rosterAnnounce(RosterAnnounce(sentAtMs: rigB.clock.nowMs(), uid: "carol", displayName: "Carol", nodeNum: carolNode))
        rigB.node.emitIfLinked([
            .fromRadio(try envelopeFrame(announce, msgId: 0x7002, with: carolKey, channelKey: carolKey, from: carolNode, id: 0x503))
        ])
        let again = await eventually { await self.counters(bob).unboundNode == 3 }
        XCTAssertTrue(again, "the announce did not bind the node")

        // The host registers the node: the same envelope is now accepted (it never touched the window).
        try await bob.setRegistry([NodeBinding(nodeNum: carolNode, uid: "carol")])
        rigB.node.emitIfLinked([
            .fromRadio(try envelopeFrame(body, msgId: 0x7001, with: carolKey, channelKey: carolKey, from: carolNode, id: 0x504))
        ])
        let shown = await eventsB.wait { _ in !eventsB.loopbackEvents.isEmpty }
        XCTAssertTrue(shown)
        XCTAssertEqual(eventsB.loopbackEvents.first?.ownerUid, "carol")
        await bob.stop()
    }

    // MARK: Crew-key-only client (P40)

    /// A client holding a crew key but no personal key: the send gate's match never holds, so nothing is
    /// written to the node (every send is refused before the engine seals), and a friend's packet finds
    /// no key to open.
    func testACrewKeyOnlyClientWritesNothingAndOpensNothing() async throws {
        let rigC = MeshClientRig(scenario: .factory)
        var start = ring(uid: "me", own: nil)
        try start.addCrewKey(crewA.crewKey)
        let (client, eventsC) = await rigC.readyKeyedClient(
            crew: crewA, keyring: start,
            registry: NodeRegistry(bindings: [NodeBinding(nodeNum: aliceNode, uid: "alice")]))

        let holds = await client.crewMatchHolds()
        XCTAssertEqual(holds, false)
        for attempt in [
            { _ = try await client.send(text: "x") },
            { _ = try await client.send(event: .going, ref: "r", audience: .friends) },
            { _ = try await client.send(event: .going, ref: "r", audience: .crew(keyId: self.crewA.crewKey.keyId)) },
        ] as [() async throws -> Void] {
            do {
                try await attempt()
                XCTFail("expected noPersonalKey")
            } catch let error as DeliveryError {
                XCTAssertEqual(error, .noPersonalKey)
            }
        }
        let announced = await client.announce(uid: "me", displayName: "Me")
        XCTAssertEqual(announced, .gated(.notConfiguredForCrew))

        rigC.node.emitIfLinked([
            .fromRadio(
                try envelopeFrame(
                    .text(TextMessage(sentAtMs: rigC.clock.nowMs(), text: "hi")), msgId: 0x8001, with: crewA.crewKey,
                    channelKey: aliceKey, from: aliceNode, id: 0x601))
        ])
        let stranger = await eventually { await self.counters(client).noKey == 1 }
        XCTAssertTrue(stranger, "the friend's personal channel key is not held")
        XCTAssertTrue(eventsC.incomingTexts.isEmpty)
        await rigC.settle(ms: 100)
        XCTAssertEqual(rigC.node.packets(port: .privateApp).count, 0)
        await client.stop()
    }
}

private extension SessionCollector where Element == MeshClientEvent {
    var loopbackEvents: [IncomingEvent] {
        deliveries.compactMap { if case .record(.incomingEvent(let e)) = $0 { return e } else { return nil } }
    }
}
