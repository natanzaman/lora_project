import Foundation
import MeshProto
import XCTest
@testable import MeshKit

/// Draft 10 sends, receives and policy through `MeshClient` (design D2b, Part M2): the festy-facing
/// API (decision 5a) end to end on simulated nodes. Two rigs stand for two people; a packet one
/// node wrote is carried to the other as the node would hand it over (channel-encrypted with the
/// sender's personal key, spec 15.4), re-sealed under a distinct node number because both simulated
/// nodes share one. The keys are obviously fake. UNVERIFIED against a real node.
final class MeshClientDraft10Tests: XCTestCase {
    private let aliceKey = MeshClientDraft10Tests.key(0xA1)
    private let bobKey = MeshClientDraft10Tests.key(0xB0)
    private let carolKey = MeshClientDraft10Tests.key(0xC3)
    private let crewA = MeshClientRig.crewA
    /// The node numbers the other side knows the people by (the simulated nodes all have one number).
    private let aliceNode: UInt32 = 0x7777_0007
    private let bobNode: UInt32 = 0x7777_0008
    private let carolNode: UInt32 = 0x7777_0009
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

    // MARK: Frames (as the node hands over a packet it could not decrypt)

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

    /// A `PRIVATE_APP` data message carrying `payload`, channel-encrypted under `channelKey` from `node`.
    private func frame(_ payload: Data, channelKey: CrewKey, from node: UInt32, id: UInt32) -> FromRadio {
        var plain = Data([0x08] + varint(UInt64(PortNum.privateApp.rawValue)))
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

    /// An envelope body sealed with `sealKey` as `node`, in a frame under `channelKey`.
    private func sealed(
        _ body: EnvelopeBody, msgId: UInt64, with sealKey: CrewKey, channelKey: CrewKey, from node: UInt32, id: UInt32
    ) throws -> FromRadio {
        let payload = try CrewCipher(crewKey: sealKey).seal(
            body, fromNode: node, nonce: DeliveryNonces.nonce(forMsgId: msgId))
        return frame(payload, channelKey: channelKey, from: node, id: id)
    }

    /// The `n`-th `PRIVATE_APP` packet the rig's client wrote, opened with `sealKey` (it wrote it as the
    /// simulated node's own number) and sealed again as `asNode`, carried under `channelKey`.
    private func relayed(
        _ rig: MeshClientRig, packet n: Int = 0, sealedWith sealKey: CrewKey, channelKey: CrewKey, as asNode: UInt32,
        id: UInt32, transform: (EnvelopeBody) -> EnvelopeBody = { $0 }
    ) throws -> FromRadio {
        let written = rig.node.packets(port: .privateApp)[n]
        guard case .decoded(let data)? = written.payloadVariant else { throw XCTSkip("not a decoded packet") }
        let opened = try CrewCipher(crewKey: sealKey).open(data.payload, fromNode: ownNode)
        return try sealed(
            transform(opened.body), msgId: opened.msgId, with: sealKey, channelKey: channelKey, from: asNode, id: id)
    }

    private func privateAppCount(_ rig: MeshClientRig) -> Int { rig.node.packets(port: .privateApp).count }

    // MARK: Friends event through two clients (P22, P24, P46)

    /// A status to all friends, sealed with the sender's personal key, reaches a friend's client as an
    /// attributed record (owner and key role), the packet event carries the attribution, and the
    /// receiver writes no receipt, not even a minute later.
    func testAFriendsEventReachesAFriendAttributedAndDrawsNoReceipt() async throws {
        let rigA = rig(for: aliceKey)
        let (alice, _) = await rigA.readyKeyedClient(crew: nil, keyring: ring(uid: "alice", own: aliceKey))
        let rigB = rig(for: bobKey)
        let (bob, eventsB) = await rigB.readyKeyedClient(
            crew: nil, keyring: ring(uid: "bob", own: bobKey, friends: [("alice", aliceKey)]),
            registry: NodeRegistry(bindings: [NodeBinding(nodeNum: aliceNode, uid: "alice")]))

        let queued = try await alice.send(event: .going, ref: "set-1", audience: .friends)
        XCTAssertEqual(queued.audience, .friends)
        let wrote = await eventually { self.privateAppCount(rigA) >= 1 }
        XCTAssertTrue(wrote)

        rigB.node.emitIfLinked([
            .fromRadio(
                try relayed(rigA, sealedWith: aliceKey, channelKey: aliceKey, as: aliceNode, id: 0x101))
        ])
        let shown = await eventsB.wait { _ in !eventsB.incomingEvents.isEmpty }
        XCTAssertTrue(shown)
        let event = try XCTUnwrap(eventsB.incomingEvents.first)
        XCTAssertEqual(event.ownerUid, "alice")
        XCTAssertEqual(event.key, .personal(owner: "alice"))
        XCTAssertEqual(event.fromNode, aliceNode)
        let attributed = eventsB.sessionEvents.compactMap { event -> PacketAttribution? in
            if case .packet(let p) = event { return p.attribution } else { return nil }
        }
        XCTAssertEqual(attributed, [.person(uid: "alice", viaChannelKey: true)])

        await rigB.clock.advance(byMs: 60_000)
        await rigB.settle()
        XCTAssertEqual(privateAppCount(rigB), 0, "a personal-key envelope draws no receipt (P24)")
        await alice.stop()
        await bob.stop()
    }

    /// The event to friends is written twice with the same bytes and ends `.sent`, which is visible in
    /// `outboundEvents()` (spec 11, Draft 10; P25).
    func testAFriendsEventEndsSentInOutboundEvents() async throws {
        let rigA = rig(for: aliceKey)
        let (alice, _) = await rigA.readyKeyedClient(crew: nil, keyring: ring(uid: "alice", own: aliceKey))
        _ = try await alice.send(event: .going, ref: "set-1", audience: .friends)
        let sent = await rigA.drive {
            await alice.outboundEvents().first?.state == .sent
        }
        XCTAssertTrue(sent)
        let writes = rigA.node.packets(port: .privateApp)
        XCTAssertEqual(writes.count, 2)
        if case .decoded(let a)? = writes.first?.payloadVariant, case .decoded(let b)? = writes.last?.payloadVariant {
            XCTAssertEqual(a.payload, b.payload, "the second copy is the same envelope")
        } else {
            XCTFail("expected two decoded packets")
        }
        await alice.stop()
    }

    // MARK: Crew text with receipts through two clients (P27)

    /// A crew text reaches a crew member's client, who receipts it under the crew key after the quiet
    /// delay; the receipt carried back ends the text `.delivered`.
    func testACrewTextIsReceiptedAndDeliveredThroughTwoClients() async throws {
        let rigA = rig(for: aliceKey)
        let (alice, _) = await rigA.readyKeyedClient(
            crew: crewA, keyring: ring(uid: "alice", own: aliceKey, friends: [("bob", bobKey)]),
            registry: NodeRegistry(bindings: [NodeBinding(nodeNum: bobNode, uid: "bob")]))
        let rigB = rig(for: bobKey)
        let (bob, eventsB) = await rigB.readyKeyedClient(
            crew: crewA, keyring: ring(uid: "bob", own: bobKey, friends: [("alice", aliceKey)]),
            registry: NodeRegistry(bindings: [NodeBinding(nodeNum: aliceNode, uid: "alice")]))

        let text = try await alice.send(text: "meet at the gate")
        XCTAssertEqual(text.audience, .crew(keyId: crewA.crewKey.keyId))
        let wrote = await eventually { self.privateAppCount(rigA) >= 1 }
        XCTAssertTrue(wrote)
        rigB.node.emitIfLinked([
            .fromRadio(
                try relayed(rigA, sealedWith: crewA.crewKey, channelKey: aliceKey, as: aliceNode, id: 0x201))
        ])
        let shown = await eventsB.wait { _ in !eventsB.incomingTexts.isEmpty }
        XCTAssertTrue(shown)
        let incoming = try XCTUnwrap(eventsB.incomingTexts.first)
        XCTAssertEqual(incoming.text, "meet at the gate")
        XCTAssertEqual(incoming.ownerUid, "alice")
        XCTAssertEqual(incoming.key, .crew)

        // The receipt goes out after the quiet delay, sealed with the crew key.
        let receipted = await rigB.drive { self.privateAppCount(rigB) >= 1 }
        XCTAssertTrue(receipted)
        // Carried back: the pair names the text's sender, which here is the alias B saw; A knows itself
        // by the simulated node's number.
        let back = try relayed(
            rigB, sealedWith: crewA.crewKey, channelKey: bobKey, as: bobNode, id: 0x202,
            transform: { [aliceNode, ownNode] body in
                guard case .receipts(var batch) = body else { return body }
                batch.receipts = batch.receipts.map {
                    $0.fromNode == aliceNode ? Receipt(fromNode: ownNode, msgId: $0.msgId) : $0
                }
                return .receipts(batch)
            })
        rigA.node.emitIfLinked([.fromRadio(back)])
        let delivered = await eventually { await alice.outbound().first?.state == .delivered }
        XCTAssertTrue(delivered)
        await alice.stop()
        await bob.stop()
    }

    // MARK: Receipt suppression (P29)

    private func suppressionRig(
        knows: (@Sendable (String, String) -> Bool)?
    ) async throws -> (MeshClientRig, MeshClient, SessionCollector<MeshClientEvent>) {
        let rigB = rig(for: bobKey)
        let client = rigB.client()
        let events = SessionCollector(await client.events())
        await client.start(
            crew: crewA,
            keyring: ring(uid: "bob", own: bobKey, friends: [("alice", aliceKey), ("carol", carolKey)]),
            registry: NodeRegistry(bindings: [
                NodeBinding(nodeNum: aliceNode, uid: "alice"), NodeBinding(nodeNum: carolNode, uid: "carol"),
            ]))
        // Set before pairing: the engine made later must have it too.
        await client.setReceiptSuppression(knows)
        await client.pair(nodeID: MeshClientRig.nodeID, name: "Node B")
        let ready = await events.waitReady()
        XCTAssertTrue(ready)

        let now = rigB.clock.nowMs()
        rigB.node.emitIfLinked([
            .fromRadio(
                try sealed(
                    .text(TextMessage(sentAtMs: now, text: "hi")), msgId: 0x5001, with: crewA.crewKey,
                    channelKey: aliceKey, from: aliceNode, id: 0x301))
        ])
        let shown = await events.wait { _ in !events.incomingTexts.isEmpty }
        XCTAssertTrue(shown)
        // Another member already receipted the same pair (before our quiet delay ends).
        let pair = Receipt(fromNode: aliceNode, msgId: 0x5001)
        rigB.node.emitIfLinked([
            .fromRadio(
                try sealed(
                    .receipts(ReceiptBatch(sentAtMs: now, receipts: [pair])), msgId: 0x5002, with: crewA.crewKey,
                    channelKey: carolKey, from: carolNode, id: 0x302))
        ])
        let heard = await events.wait { _ in
            events.deliveries.contains { if case .memberHeard(let node, _) = $0 { return node == self.carolNode } else { return false } }
        }
        XCTAssertTrue(heard)
        return (rigB, client, events)
    }

    /// With the host's closure saying the sender's owner can read the other member, the pending first
    /// receipt is dropped (set before pairing, so the closure reached the engine made later).
    func testReceiptSuppressionSetByTheHostDropsTheCoveredReceipt() async throws {
        let (rigB, client, _) = try await suppressionRig(knows: { holder, of in holder == "alice" && of == "carol" })
        for _ in 0..<40 { await rigB.clock.advance(byMs: 500) }
        await rigB.settle()
        XCTAssertEqual(privateAppCount(rigB), 0, "the covered receipt was suppressed")
        await client.stop()
    }

    /// Without a closure (the default) nothing is suppressed: the same situation still receipts.
    func testReceiptsAreNotSuppressedByDefault() async throws {
        let (rigB, client, _) = try await suppressionRig(knows: nil)
        let written = await rigB.drive { self.privateAppCount(rigB) >= 1 }
        XCTAssertTrue(written)
        await client.stop()
    }

    // MARK: Crew switch keeps the update pump (review finding 2)

    /// While the switch's purge save is held, a friend's event is accepted and receipted by the engine:
    /// the host must still get it, stamped with the new epoch (no time gate on the engine's updates).
    func testAFriendsEventDuringACrewSwitchSaveStillReachesTheHost() async throws {
        let rigB = rig(for: bobKey)
        let (bob, eventsB) = await rigB.readyKeyedClient(
            crew: crewA, keyring: ring(uid: "bob", own: bobKey, friends: [("alice", aliceKey)]),
            registry: NodeRegistry(bindings: [NodeBinding(nodeNum: aliceNode, uid: "alice")]))
        _ = try await bob.send(text: "queued under crew A")
        await rigB.settle()

        rigB.deliverySaves.arm()
        let switching = Task { await bob.setCrew(MeshClientRig.crewB) }
        let held = await eventually { rigB.deliverySaves.isHeld }
        XCTAssertTrue(held, "the purge save of crew A's queue is held")

        rigB.node.emitIfLinked([
            .fromRadio(
                try sealed(
                    .event(EventMessage(sentAtMs: rigB.clock.nowMs(), kind: .going, ref: "set-1")), msgId: 0x7001,
                    with: aliceKey, channelKey: aliceKey, from: aliceNode, id: 0x501))
        ])
        await rigB.settle()
        rigB.deliverySaves.open()
        let epoch = await switching.value

        let shown = await eventsB.wait { _ in !eventsB.incomingEvents.isEmpty }
        XCTAssertTrue(shown, "the friend's event was accepted by the engine and must reach the host")
        let stamped = eventsB.stampedDeliveries.filter {
            if case .record(.incomingEvent) = $0.update { return true } else { return false }
        }
        XCTAssertEqual(stamped.map(\.crewEpoch), [epoch])
        await bob.stop()
    }

    /// The departed crew's own records are not forwarded after a switch, and the new crew's are.
    func testACrewSwitchForwardsOnlyTheNewCrewsRecords() async throws {
        let rigB = rig(for: bobKey)
        let (bob, eventsB) = await rigB.readyKeyedClient(
            crew: crewA, keyring: ring(uid: "bob", own: bobKey, friends: [("alice", aliceKey)]),
            registry: NodeRegistry(bindings: [NodeBinding(nodeNum: aliceNode, uid: "alice")]))
        let epoch = await bob.setCrew(MeshClientRig.crewB)
        let before = eventsB.stampedDeliveries.count
        let text = try await bob.send(text: "to crew B")
        XCTAssertEqual(text.audience, .crew(keyId: MeshClientRig.crewB.crewKey.keyId))
        let forwarded = await eventsB.wait { _ in eventsB.stampedDeliveries.count > before }
        XCTAssertTrue(forwarded)
        XCTAssertTrue(eventsB.stampedDeliveries.dropFirst(before).allSatisfy { $0.crewEpoch == epoch })
        await bob.stop()
    }

    /// An incoming crew item names the crew key that opened it; after a switch the departed crew's
    /// is dropped (it would otherwise be stamped with the new epoch), the new crew's and any
    /// personal-key item are forwarded (review finding 2, follow-up).
    func testAnIncomingItemOfTheDepartedCrewIsNotForwardedAfterASwitch() async throws {
        let rigB = rig(for: bobKey)
        let (bob, _) = await rigB.readyKeyedClient(
            crew: crewA, keyring: ring(uid: "bob", own: bobKey, friends: [("alice", aliceKey)]),
            registry: NodeRegistry(bindings: [NodeBinding(nodeNum: aliceNode, uid: "alice")]))
        let oldId = crewA.crewKey.keyId
        let newId = MeshClientRig.crewB.crewKey.keyId
        func text(_ key: KeyRole, crew: UInt32?) -> DeliveryUpdate {
            .record(.incomingText(IncomingText(
                fromNode: aliceNode, msgId: 1, text: "x", sentAtMs: 0, receivedAtMs: 0,
                key: key, crewKeyId: crew)))
        }
        func event(_ key: KeyRole, crew: UInt32?) -> DeliveryUpdate {
            .record(.incomingEvent(IncomingEvent(
                fromNode: aliceNode, msgId: 2, event: EventMessage(sentAtMs: 0, kind: .going, ref: "r"),
                sentAtMs: 0, receivedAtMs: 0, key: key, crewKeyId: crew)))
        }
        let heldBefore = await bob.forwardsDraft10(text(.crew, crew: oldId), tag: await bob.crewEpoch)
        XCTAssertTrue(heldBefore)
        let epoch = await bob.setCrew(MeshClientRig.crewB)
        let oldText = await bob.forwardsDraft10(text(.crew, crew: oldId), tag: epoch)
        let oldEvent = await bob.forwardsDraft10(event(.crew, crew: oldId), tag: epoch)
        let newText = await bob.forwardsDraft10(text(.crew, crew: newId), tag: epoch)
        let newEvent = await bob.forwardsDraft10(event(.crew, crew: newId), tag: epoch)
        let friend = await bob.forwardsDraft10(event(.personal(owner: "alice"), crew: nil), tag: epoch)
        XCTAssertFalse(oldText)
        XCTAssertFalse(oldEvent)
        XCTAssertTrue(newText)
        XCTAssertTrue(newEvent)
        XCTAssertTrue(friend)
        await bob.stop()
    }

    /// Review R2/R3: the engine tags every update with the client's epoch at the key swap. A tag older
    /// than the client's current epoch means the update came from the departed keys: only crew-independent
    /// updates are forwarded (with the current epoch), the rest is dropped. A current tag is forwarded.
    func testAnUpdateTaggedWithADepartedEpochIsForwardedOnlyWhenCrewIndependent() async throws {
        let rigB = rig(for: bobKey)
        let (bob, _) = await rigB.readyKeyedClient(
            crew: crewA, keyring: ring(uid: "bob", own: bobKey, friends: [("alice", aliceKey)]),
            registry: NodeRegistry(bindings: [NodeBinding(nodeNum: aliceNode, uid: "alice")]))
        let old = await bob.crewEpoch
        let current = await bob.setCrew(MeshClientRig.crewB)
        XCTAssertGreaterThan(current, old)
        let roster = DeliveryUpdate.roster(
            fromNode: aliceNode, RosterAnnounce(sentAtMs: 1, uid: "alice", displayName: "A", nodeNum: aliceNode))
        let friendsEvent = DeliveryUpdate.record(.incomingEvent(IncomingEvent(
            fromNode: aliceNode, msgId: 2, event: EventMessage(sentAtMs: 0, kind: .going, ref: "r"),
            sentAtMs: 0, receivedAtMs: 0, key: .personal(owner: "alice"), crewKeyId: nil)))
        let friendsOut = DeliveryUpdate.record(.outbound(OutboundMessage(
            msgId: 3, payload: .event(EventMessage(sentAtMs: 0, kind: .going, ref: "r")), sentAtMs: 0,
            audience: .friends)))
        let profile = DeliveryUpdate.friendProfile(owner: "alice", displayName: "A", nodeNum: aliceNode, sentAtMs: 1)
        let heard = DeliveryUpdate.memberHeard(node: aliceNode, atMs: 1)
        let dropped = DeliveryUpdate.dropped(fromNode: aliceNode, reason: "x")
        let sent = DeliveryUpdate.receiptsSent(fromNode: aliceNode, packetId: 1, receipts: [], reads: [], isRepeat: false)
        let got = DeliveryUpdate.receiptsReceived(fromNode: aliceNode, packetId: 1, receipts: [], reads: [])
        let requeued = DeliveryUpdate.receiptsRequeued(packetId: 1, receipts: 0, reads: 0)

        for update in [roster, heard, dropped, sent, got, requeued] {
            let oldTag = await bob.forwardsDraft10(update, tag: old)
            XCTAssertFalse(oldTag, "\(update) of the departed keys")
            let currentTag = await bob.forwardsDraft10(update, tag: current)
            XCTAssertTrue(currentTag, "\(update) of the current keys")
        }
        for update in [friendsEvent, friendsOut, profile] {
            let oldTag = await bob.forwardsDraft10(update, tag: old)
            XCTAssertTrue(oldTag, "\(update) is crew independent")
        }
        await bob.stop()
    }

    /// Review R3: A -> B -> A. A crew-A record still in the backlog (tag of the first A) is not forwarded
    /// after the second A, although crew A is held again.
    func testACrewARecordFromBeforeAnAToBToASwitchIsNotForwarded() async throws {
        let rigB = rig(for: bobKey)
        let (bob, _) = await rigB.readyKeyedClient(
            crew: crewA, keyring: ring(uid: "bob", own: bobKey, friends: [("alice", aliceKey)]),
            registry: NodeRegistry(bindings: [NodeBinding(nodeNum: aliceNode, uid: "alice")]))
        let first = await bob.crewEpoch
        _ = await bob.setCrew(MeshClientRig.crewB)
        let again = await bob.setCrew(crewA)
        XCTAssertEqual(again, first + 2)
        let record = DeliveryUpdate.record(.outbound(OutboundMessage(
            msgId: 4, text: "queued before the switch", sentAtMs: 0, audience: .crew(keyId: crewA.crewKey.keyId))))
        let stale = await bob.forwardsDraft10(record, tag: first)
        XCTAssertFalse(stale)
        let fresh = await bob.forwardsDraft10(record, tag: again)
        XCTAssertTrue(fresh)
        await bob.stop()
    }

    // MARK: Errors pass through in the engine's order

    /// A client holding only a crew key has no personal key: the engine's own order applies, so an
    /// unheld crew is `wrongAudience` before `noPersonalKey`, and a held crew or friends is `noPersonalKey`.
    func testEngineErrorsPassThroughInTheEnginesOrder() async throws {
        let rig = MeshClientRig(scenario: .factory)
        let (client, _) = await rig.readyKeyedClient(crew: crewA, keyring: ring(uid: "me", own: nil))

        func expect(_ error: DeliveryError, _ body: () async throws -> Void, line: UInt = #line) async {
            do {
                try await body()
                XCTFail("expected \(error)", line: line)
            } catch let thrown as DeliveryError {
                XCTAssertEqual(thrown, error, line: line)
            } catch {
                XCTFail("unexpected \(error)", line: line)
            }
        }
        await expect(.wrongAudience) { _ = try await client.send(text: "x", crew: 0x1234) }
        await expect(.noPersonalKey) { _ = try await client.send(text: "x", crew: self.crewA.crewKey.keyId) }
        await expect(.noPersonalKey) { _ = try await client.send(text: "x") }
        await expect(.noPersonalKey) { _ = try await client.send(event: .going, ref: "r", audience: .friends) }
        await expect(.noPersonalKey) {
            _ = try await client.send(event: .going, ref: "r", audience: .crew(keyId: self.crewA.crewKey.keyId))
        }
        let announced = await client.announce(uid: "me", displayName: "Me")
        XCTAssertEqual(announced, .gated(.notConfiguredForCrew), "no personal key: the announce is gated")
        await client.stop()
    }

    /// An own key and no crew: the text has no crew to go to, `noCrewKey` from the engine.
    func testATextWithoutACrewIsNoCrewKey() async throws {
        let rig = rig(for: aliceKey)
        let (client, _) = await rig.readyKeyedClient(crew: nil, keyring: ring(uid: "alice", own: aliceKey))
        do {
            _ = try await client.send(text: "x")
            XCTFail("expected noCrewKey")
        } catch let error as DeliveryError {
            XCTAssertEqual(error, .noCrewKey)
        }
        await client.stop()
    }

    // MARK: Reads carry the crew (item 3)

    /// `markRead` names the crew the read belongs to where the client knows it: without the argument it
    /// uses the sole crew key, and an explicit key id is passed through to the engine.
    func testMarkReadUsesTheSoleCrewKeyAndAnExplicitKeyId() async throws {
        let rigB = rig(for: bobKey)
        let (bob, eventsB) = await rigB.readyKeyedClient(
            crew: crewA, keyring: ring(uid: "bob", own: bobKey, friends: [("alice", aliceKey)]),
            registry: NodeRegistry(bindings: [NodeBinding(nodeNum: aliceNode, uid: "alice")]))
        let now = rigB.clock.nowMs()
        rigB.node.emitIfLinked([
            .fromRadio(
                try sealed(
                    .text(TextMessage(sentAtMs: now, text: "hi")), msgId: 0x6001, with: crewA.crewKey,
                    channelKey: aliceKey, from: aliceNode, id: 0x401))
        ])
        let shown = await eventsB.wait { _ in !eventsB.incomingTexts.isEmpty }
        XCTAssertTrue(shown)
        let marked = await bob.markRead(fromNode: aliceNode, msgId: 0x6001, receivedAtMs: now)
        XCTAssertTrue(marked)
        let sent = await rigB.drive { self.privateAppCount(rigB) >= 1 }
        XCTAssertTrue(sent)
        let written = rigB.node.packets(port: .privateApp)[0]
        guard case .decoded(let data)? = written.payloadVariant else { return XCTFail("not decoded") }
        let opened = try CrewCipher(crewKey: crewA.crewKey).open(data.payload, fromNode: ownNode)
        guard case .receipts(let batch) = opened.body else { return XCTFail("expected receipts") }
        XCTAssertEqual(batch.reads, [Receipt(fromNode: aliceNode, msgId: 0x6001)])
        // An explicit crew key id is passed to the engine as named.
        let another = await bob.markRead(
            fromNode: aliceNode, msgId: 0x6002, receivedAtMs: now, crewKeyId: crewA.crewKey.keyId)
        XCTAssertTrue(another)
        await bob.stop()
    }
}

private extension SessionCollector where Element == MeshClientEvent {
    var incomingEvents: [IncomingEvent] {
        deliveries.compactMap { if case .record(.incomingEvent(let e)) = $0 { return e } else { return nil } }
    }
}
