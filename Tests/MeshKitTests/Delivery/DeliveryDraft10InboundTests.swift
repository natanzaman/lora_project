import XCTest
@testable import MeshKit

/// Part E1: the engine's keys and inbound path under Draft 10 (spec 16.4 steps 1 to 3, 9, 11): attribution
/// required, `openAs`, the echo rule before the keyed window, personal-key envelopes without receipts,
/// roster rules, the key lifecycle and the snapshot migration. Properties P16, P18 to P20, P24, P33, P43
/// and the inbound side of P46.
final class DeliveryDraft10InboundTests: XCTestCase {
    private typealias H = Draft10Harness
    private typealias V = VectorTests

    private func readyHarness(
        keyring: Keyring = H.keyring(), store: DeliveryStoreBox = DeliveryStoreBox(InMemoryDeliveryStore()),
        legacyCrewKeyId: UInt32? = nil, state: PacketSenderState = .ready(myNodeNum: H.me)
    ) async -> Draft10Harness {
        let h = Draft10Harness(state: state, keyring: keyring, store: store, legacyCrewKeyId: legacyCrewKeyId)
        await h.startEngine()
        return h
    }

    // MARK: Events to all friends (personal key)

    /// A friend's event sealed with P's personal key opens, is shown once with its owner, and draws no
    /// receipt, a duplicate included (P24); it never occupies our outbound queue (P46, inbound side).
    func testFriendEventOpensWithOwnerAndDrawsNoReceipt() async throws {
        let h = await readyHarness()
        let collector = await h.collect()
        let packet = try h.packet(key: H.pKey, body: h.eventBody(), id: 0x51)
        await h.engine.handleInbound(packet)
        let ok = await eventually { await collector.incomingEvents.count == 1 }
        XCTAssertTrue(ok)
        let eventOpt = await collector.incomingEvents.first
        let event = try XCTUnwrap(eventOpt)
        XCTAssertEqual(event.ownerUid, H.pUid)
        XCTAssertEqual(event.key, .personal(owner: H.pUid))
        XCTAssertNil(event.crewKeyId, "a personal key names no crew")
        XCTAssertEqual(event.fromNode, H.friendNode)
        // A relayed copy: a duplicate under the same key, still no receipt and no second record.
        await h.advance(1_000)
        await h.engine.handleInbound(packet)
        // Straight after the duplicate: nothing is owed (a re-receipt would be pending now).
        let midOpt = await h.store.snapshot()
        let mid = try XCTUnwrap(midOpt)
        XCTAssertTrue(mid.pendingReceipts.isEmpty)
        await h.advance(60_000)
        let sent = await h.sender.sent
        XCTAssertTrue(sent.isEmpty, "a personal-key envelope draws no receipt, no re-receipt")
        let count = await collector.incomingEvents.count
        XCTAssertEqual(count, 1)
        let queued = await h.engine.outboundEvents()
        XCTAssertTrue(queued.isEmpty, "inbound friend events are not our outbound events")
        let snapshotOpt = await h.snapshotAfterStop()
        let snapshot = try XCTUnwrap(snapshotOpt)
        XCTAssertTrue(snapshot.pendingReceipts.isEmpty)
        XCTAssertEqual(snapshot.keyedReplayWindow.count, 1)
        await collector.stop()
    }

    // MARK: Crew envelopes (crew key, carried on P's channel)

    /// A crew text from friend P: P's personal key carried it (the session's attribution), the crew key
    /// opens the envelope; it is shown with P as owner and receipted under the crew key.
    func testCrewTextIsDeliveredAndReceiptedUnderTheCrewKey() async throws {
        let h = await readyHarness()
        let collector = await h.collect()
        await h.engine.handleInbound(try h.packet(key: H.crewKey, body: h.textBody("hello"), id: 0x52))
        let ok = await eventually { await collector.texts.count == 1 }
        XCTAssertTrue(ok)
        let textOpt = await collector.texts.first
        let text = try XCTUnwrap(textOpt)
        XCTAssertEqual(text.text, "hello")
        XCTAssertEqual(text.ownerUid, H.pUid)
        XCTAssertEqual(text.key, .crew)
        XCTAssertEqual(text.crewKeyId, H.crewKey.keyId, "the host learns which crew key opened it")
        await h.advance(8_000)
        let batches = await h.sentReceipts(openedWith: H.crewKey)
        XCTAssertEqual(batches.count, 1)
        XCTAssertEqual(batches.first?.receipts, [Receipt(fromNode: H.friendNode, msgId: 0x52)])
        // Sealed with the crew key only: the personal keys do not open it.
        let own = await h.sentReceipts(openedWith: H.ownKey)
        let p = await h.sentReceipts(openedWith: H.pKey)
        XCTAssertTrue(own.isEmpty && p.isEmpty)
        await collector.stop()
        await h.engine.stop()
    }

    /// A crew event is receipted like a text (spec 11), and carries its owner.
    func testCrewEventIsReceipted() async throws {
        let h = await readyHarness()
        let collector = await h.collect()
        await h.engine.handleInbound(try h.packet(key: H.crewKey, body: h.eventBody(), id: 0x53))
        let ok = await eventually { await collector.incomingEvents.count == 1 }
        XCTAssertTrue(ok)
        let eventOpt = await collector.incomingEvents.first
        let event = try XCTUnwrap(eventOpt)
        XCTAssertEqual(event.key, .crew)
        XCTAssertEqual(event.crewKeyId, H.crewKey.keyId)
        XCTAssertEqual(event.ownerUid, H.pUid)
        await h.advance(8_000)
        let batches = await h.sentReceipts(openedWith: H.crewKey)
        XCTAssertEqual(batches.first?.receipts, [Receipt(fromNode: H.friendNode, msgId: 0x53)])
        await collector.stop()
        await h.engine.stop()
    }

    /// The same `(fromNode, msgId)` under the crew key and under P's personal key are two window entries
    /// (P43, spec 9 Draft 10): both are accepted, each a duplicate on its own repeat. Only the crew one is receipted.
    func testSamePairUnderCrewKeyAndPersonalKeyAreTwoEntries() async throws {
        let h = await readyHarness()
        let collector = await h.collect()
        let body = h.eventBody()
        let viaCrew = try h.packet(key: H.crewKey, body: body, id: 0x54)
        let viaPersonal = try h.packet(key: H.pKey, body: body, id: 0x54)
        await h.engine.handleInbound(viaCrew)
        await h.engine.handleInbound(viaPersonal)
        let both = await eventually { await collector.incomingEvents.count == 2 }
        XCTAssertTrue(both)
        let roles = await collector.incomingEvents.map(\.key)
        XCTAssertEqual(roles, [.crew, .personal(owner: H.pUid)])
        await h.advance(1_000)
        // Each key's repeat is a duplicate under its own key: no third record.
        await h.engine.handleInbound(viaCrew)
        await h.engine.handleInbound(viaPersonal)
        await h.advance(8_000)
        let count = await collector.incomingEvents.count
        XCTAssertEqual(count, 2)
        let batches = await h.sentReceipts(openedWith: H.crewKey)
        XCTAssertFalse(batches.isEmpty)
        for b in batches { XCTAssertEqual(b.receipts, [Receipt(fromNode: H.friendNode, msgId: 0x54)]) }
        let snapshotOpt = await h.snapshotAfterStop()
        let snapshot = try XCTUnwrap(snapshotOpt)
        XCTAssertEqual(snapshot.keyedReplayWindow.count, 2)
        await collector.stop()
    }

    // MARK: Audience and attribution gates

    /// A text sealed with a personal key (and a roster sealed with a crew key) is `wrongAudience`:
    /// dropped, no receipt, the window untouched (P19, P43).
    func testWrongAudienceIsDroppedAndNeverTouchesTheWindow() async throws {
        let h = await readyHarness()
        let collector = await h.collect()
        await h.engine.handleInbound(try h.packet(key: H.pKey, body: h.textBody(), id: 0x55))
        let roster = EnvelopeBody.rosterAnnounce(RosterAnnounce(
            sentAtMs: h.clock.nowMs(), uid: H.pUid, displayName: "P", nodeNum: H.friendNode))
        await h.engine.handleInbound(try h.packet(key: H.crewKey, body: roster, id: 0x56))
        let ok = await eventually { await collector.dropReasons.count == 2 }
        XCTAssertTrue(ok)
        let reasons = await collector.dropReasons
        XCTAssertEqual(reasons, ["wrongAudience", "wrongAudience"])
        await h.advance(60_000)
        let sent = await h.sender.sent
        XCTAssertTrue(sent.isEmpty)
        let texts = await collector.texts
        XCTAssertTrue(texts.isEmpty)
        let snapshotOpt = await h.snapshotAfterStop()
        let snapshot = try XCTUnwrap(snapshotOpt)
        XCTAssertEqual(snapshot.keyedReplayWindow.count, 0)
        XCTAssertTrue(snapshot.pendingReceipts.isEmpty)
        await collector.stop()
    }

    /// Without a person's attribution nothing is opened (P16: the engine sees only what the session
    /// bound); the window stays untouched. Legacy mode is exempt.
    func testUnattributedPacketsAreDroppedBeforeAnythingElse() async throws {
        let h = await readyHarness()
        let collector = await h.collect()
        await h.engine.handleInbound(try h.packet(key: H.crewKey, body: h.textBody(), id: 0x57, attribution: .some(nil)))
        await h.engine.handleInbound(try h.packet(
            key: H.crewKey, body: h.textBody(), id: 0x58, attribution: .some(.notAttributed)))
        let ok = await eventually { await collector.dropReasons.count == 2 }
        XCTAssertTrue(ok)
        let reasons = await collector.dropReasons
        XCTAssertEqual(reasons, ["unattributed", "unattributed"])
        let texts = await collector.texts
        XCTAssertTrue(texts.isEmpty)
        let snapshotOpt = await h.snapshotAfterStop()
        let snapshot = try XCTUnwrap(snapshotOpt)
        XCTAssertEqual(snapshot.keyedReplayWindow.count, 0)
        await collector.stop()
    }

    func testLegacyModeNeedsNoAttribution() async throws {
        let h = DeliveryHarness(state: .ready(myNodeNum: DeliveryHarness.me))
        await h.startEngine()
        let collector = await h.collect()
        let packet = try h.textPacket(from: DeliveryHarness.peerB, text: "old", id: 0x59)
        XCTAssertNil(packet.attribution)
        await h.engine.handleInbound(packet)
        let ok = await eventually { await collector.texts.count == 1 }
        XCTAssertTrue(ok)
        let textOpt = await collector.texts.first
        let text = try XCTUnwrap(textOpt)
        XCTAssertNil(text.ownerUid)
        XCTAssertNil(text.key)
        XCTAssertNil(text.crewKeyId)
        await collector.stop()
        await h.engine.stop()
    }

    /// The echo rule comes after Open and before the keyed window (spec 16.4 step 3): our own node's
    /// copy is ignored and leaves no window entry.
    func testEchoFromTheOwnNodeIsIgnoredBeforeTheWindow() async throws {
        let h = await readyHarness()
        let collector = await h.collect()
        await h.engine.handleInbound(try h.packet(
            from: H.me, uid: H.ownUid, key: H.ownKey, body: h.eventBody(), id: 0x5A))
        await h.engine.handleInbound(try h.packet(key: H.pKey, body: h.eventBody(), id: 0x5B))
        let ok = await eventually { await collector.incomingEvents.count == 1 }
        XCTAssertTrue(ok)
        await h.settle()
        let events = await collector.incomingEvents
        XCTAssertEqual(events.map(\.fromNode), [H.friendNode])
        let snapshotOpt = await h.snapshotAfterStop()
        let snapshot = try XCTUnwrap(snapshotOpt)
        XCTAssertEqual(snapshot.keyedReplayWindow.count, 1, "only the real packet entered the window")
        await collector.stop()
    }

    /// Every `open_as` vector of `audience.json` through the engine: the error string surfaces in
    /// `.dropped` and the window stays empty; an `ok` vector is accepted (P18 to P20).
    func testEveryOpenAsVectorSurfacesThroughTheEngine() async throws {
        let cases = try V.array(try ChannelVectors.load("audience.json"), "open_as")
        XCTAssertGreaterThanOrEqual(cases.count, 64)
        for c in cases {
            let name = try V.str(c, "name")
            let result = try V.str(c, "result")
            let personKey = try V.crewKey(c, "person_key")
            let ownKey = try V.crewKey(c, "own_key")
            let crewKeys = try (c["crew_keys"] as? [String] ?? []).map { try CrewKey(bytes: try V.hexData($0, field: "crew_keys")) }
            let others = try (c["other_personal_keys"] as? [String] ?? []).map {
                try CrewKey(bytes: try V.hexData($0, field: "other_personal_keys"))
            }
            let node = try V.u32(c, "from_node")
            let envelope = try V.hex(c, "envelope")
            let ownPerson = personKey == ownKey
            let sender = ownPerson ? "me" : "p"

            var ring = Keyring(ownUid: "me", ownKey: ownKey)
            for (i, k) in others.enumerated() { try ring.setFriendKeyFromHost(uid: "friend-\(i)", key: k) }
            if !ownPerson { try ring.setFriendKeyFromHost(uid: sender, key: personKey) }
            for k in crewKeys { try ring.addCrewKey(k) }

            // The clock stands at the envelope's own time so a good one is not stale.
            var startMs: Int64 = 1_700_000_000_000
            var openedUnderCrewKey = false
            if result == "ok", let opened = try? EnvelopeOpening.open(envelope, fromNode: node, sender: sender, keyring: ring) {
                startMs = opened.envelope.body.sentAtMs
                openedUnderCrewKey = opened.role == .crew
            }
            let h = Draft10Harness(keyring: ring, clock: ManualClock(startMs: startMs))
            await h.startEngine()
            let collector = await h.collect()
            await h.engine.handleInbound(ReceivedPacket(
                from: node, payload: envelope, attribution: .person(uid: sender, viaChannelKey: true)))
            if result == "ok" {
                // Presence is crew presence: an envelope of a personal key (finding 8) does not announce one.
                if openedUnderCrewKey {
                    let heard = await eventually { await collector.memberHeard.count == 1 }
                    XCTAssertTrue(heard, name)
                } else {
                    await h.settle()
                    let heard = await collector.memberHeard
                    XCTAssertTrue(heard.isEmpty, name)
                }
                let reasons = await collector.dropReasons
                XCTAssertTrue(reasons.isEmpty, name)
            } else {
                let dropped = await eventually { await collector.dropReasons.count == 1 }
                XCTAssertTrue(dropped, name)
                let reasons = await collector.dropReasons
                XCTAssertEqual(reasons, [result], name)
                let heard = await collector.memberHeard
                XCTAssertTrue(heard.isEmpty, name)
            }
            let snapshot = await h.snapshotAfterStop()
            XCTAssertEqual(snapshot?.keyedReplayWindow.count ?? 0, result == "ok" ? 1 : 0, name)
            await collector.stop()
        }
    }

    // MARK: Roster (P33)

    private func announce(_ h: Draft10Harness, uid: String, name: String, node: UInt32 = H.friendNode, sentAtMs: Int64? = nil) -> EnvelopeBody {
        .rosterAnnounce(RosterAnnounce(sentAtMs: sentAtMs ?? h.clock.nowMs(), uid: uid, displayName: name, nodeNum: node))
    }

    /// An announce whose uid differs from the registry's person for its node changes nothing; a valid one
    /// refreshes only the shown name, and only an announce newer than the last one from that node does.
    func testRosterAnnounceOnlyRefreshesTheRegistrysPersonAndTheNewestWins() async throws {
        let h = await readyHarness()
        let collector = await h.collect()
        let t = h.clock.nowMs()
        // P's node, but the announce names another uid: nothing.
        await h.engine.handleInbound(try h.packet(
            key: H.pKey, body: announce(h, uid: "uid-x", name: "Mallory", sentAtMs: t), id: 0x61))
        // The same node, same person: shown.
        await h.engine.handleInbound(try h.packet(
            key: H.pKey, body: announce(h, uid: H.pUid, name: "Pat", sentAtMs: t + 10), id: 0x62))
        // Older than the last one from that node: ignored. An equal one too.
        await h.engine.handleInbound(try h.packet(
            key: H.pKey, body: announce(h, uid: H.pUid, name: "Old", sentAtMs: t + 5), id: 0x63))
        await h.engine.handleInbound(try h.packet(
            key: H.pKey, body: announce(h, uid: H.pUid, name: "Same", sentAtMs: t + 10), id: 0x64))
        // Newer: replaces.
        await h.engine.handleInbound(try h.packet(
            key: H.pKey, body: announce(h, uid: H.pUid, name: "Patricia", sentAtMs: t + 20), id: 0x65))
        let ok = await eventually { await collector.friendProfiles.count == 2 }
        XCTAssertTrue(ok)
        await h.settle()
        let heard = await collector.memberHeard
        XCTAssertTrue(heard.isEmpty, "announces are personal-key traffic: no crew presence")
        let profiles = await collector.friendProfiles
        XCTAssertEqual(profiles, [
            .friendProfile(owner: H.pUid, displayName: "Pat", nodeNum: H.friendNode, sentAtMs: t + 10),
            .friendProfile(owner: H.pUid, displayName: "Patricia", nodeNum: H.friendNode, sentAtMs: t + 20),
        ])
        let roster = await collector.items.filter { if case .roster = $0 { return true } else { return false } }
        XCTAssertTrue(roster.isEmpty, "a Draft 10 roster never feeds the legacy receiver table")
        // No receipt for a roster announce, ever.
        await h.advance(60_000)
        let sent = await h.sender.sent
        XCTAssertTrue(sent.isEmpty)
        await collector.stop()
        await h.engine.stop()
    }

    /// An announce from a node the registry does not list for anyone changes nothing either.
    func testRosterFromAnUnregisteredNodeChangesNothing() async throws {
        let h = await readyHarness()
        let collector = await h.collect()
        await h.engine.handleInbound(try h.packet(
            from: 0x0DDD_0004, key: H.pKey,
            body: announce(h, uid: H.pUid, name: "P", node: 0x0DDD_0004), id: 0x66))
        await h.settle()
        let snapshotOpt = await h.store.snapshot()
        XCTAssertEqual(snapshotOpt?.keyedReplayWindow.count, 1, "the announce was accepted")
        let profiles = await collector.friendProfiles
        XCTAssertTrue(profiles.isEmpty)
        await collector.stop()
        await h.engine.stop()
    }

    // MARK: Persistence and migration

    /// The keyed window survives a restart: a packet accepted before it is a duplicate after it.
    func testRestartKeepsTheKeyedWindow() async throws {
        let h = await readyHarness()
        let packet = try h.packet(key: H.pKey, body: h.eventBody(), id: 0x71)
        await h.engine.handleInbound(packet)
        let second = DeliveryFakeSender(state: .ready(myNodeNum: H.me))
        let engine = await h.restart(sender: second)
        await engine.start()
        let collector = await h.collect()
        await engine.handleInbound(packet)
        await engine.handleInbound(try h.packet(key: H.pKey, body: h.eventBody(ref: "set-2"), id: 0x72))
        let ok = await eventually { await collector.incomingEvents.count == 1 }
        XCTAssertTrue(ok)
        await h.settle()
        let events = await collector.incomingEvents
        XCTAssertEqual(events.map(\.msgId), [0x72], "the first packet was already in the restored window")
        await collector.stop()
        await engine.stop()
    }

    /// A version 4 snapshot is migrated once (decision 4a): the Draft 9 window's entries become
    /// `(crew, legacyCrewKeyId)` entries, records get that audience, pending receipts that key id; a
    /// text of the old window is a duplicate of the crew key's entry.
    func testVersion4SnapshotMigratesUnderTheLegacyCrewKeyId() async throws {
        var window = ReplayWindow()
        let t = ManualClock().nowMs()
        for id in [UInt64(0x81), 0x82, 0x83] {
            XCTAssertEqual(window.check(fromNode: H.friendNode, msgId: id, sentAtMs: t, nowMs: t), .accept)
        }
        let record = OutboundMessage(
            msgId: 0x90, text: "queued", sentAtMs: t, state: .handedToNode, attempts: 1, nextAttemptAtMs: t + 20_000,
            updatedAtMs: t, nonce: DeliveryNonces.nonce(forMsgId: 0x90), sealedFromNode: H.me)
        let pending = PendingReceipt(fromNode: H.friendNode, msgId: 0x83, firstArrivedAtMs: t)
        let old = DeliverySnapshot(
            version: 4, outbound: [record], pendingReceipts: [pending], replayWindow: window)
        let store = DeliveryStoreBox(InMemoryDeliveryStore(snapshot: old))
        let h = await readyHarness(store: store, legacyCrewKeyId: H.crewKey.keyId, state: .unavailable)
        let collector = await h.collect()
        // Window entry 0x82 of the old file: a duplicate under the crew key, so not shown again.
        await h.engine.handleInbound(try h.packet(key: H.crewKey, body: h.textBody("again", sentAtMs: t), id: 0x82))
        await h.engine.handleInbound(try h.packet(key: H.crewKey, body: h.textBody("fresh", sentAtMs: t), id: 0x84))
        let ok = await eventually { await collector.texts.count == 1 }
        XCTAssertTrue(ok)
        await h.settle()
        let texts = await collector.texts
        XCTAssertEqual(texts.map(\.text), ["fresh"])
        let snapshotOpt = await h.snapshotAfterStop()
        let snapshot = try XCTUnwrap(snapshotOpt)
        XCTAssertEqual(snapshot.version, DeliverySnapshot.currentVersion)
        XCTAssertEqual(snapshot.keyedReplayWindow.count, 4)
        XCTAssertEqual(snapshot.outbound.first?.audience, .crew(keyId: H.crewKey.keyId))
        XCTAssertEqual(snapshot.pendingReceipts.first?.crewKeyId, H.crewKey.keyId)
        XCTAssertEqual(snapshot.replayWindow.count, 0, "Draft 10 mode saves the Draft 9 window empty")
        await collector.stop()
    }

    // MARK: Keys lifecycle

    /// `start()` tells the sender the tri-state gate identity (spec 13.5, Draft 10), and `updateKeys`
    /// tells it again.
    func testStartAndUpdateKeysTellTheSenderTheGateIdentity() async throws {
        let none = await readyHarness(keyring: Keyring(ownUid: H.ownUid))
        let a = await none.sender.requiredGates
        XCTAssertEqual(a, [.none])
        await none.engine.stop()

        let crewOnly = await readyHarness(keyring: H.keyring(ownKey: false))
        let b = await crewOnly.sender.requiredGates
        XCTAssertEqual(b, [.crewKeysOnly])
        // The own key arrives: the gate now matches with it.
        await crewOnly.engine.updateKeys(keyring: H.keyring(ownKey: true), registry: H.registry)
        let c = await crewOnly.sender.requiredGates
        XCTAssertEqual(c, [.crewKeysOnly, .ownPersonal(H.ownKey)])
        await crewOnly.engine.stop()

        let full = await readyHarness()
        let d = await full.sender.requiredGates
        XCTAssertEqual(d, [.ownPersonal(H.ownKey)])
        let legacyCalls = await full.sender.requiredCrews
        XCTAssertTrue(legacyCalls.isEmpty, "Draft 10 mode uses requireGate only")
        await full.engine.stop()
    }

    func testLegacyModeStillAsksForTheCrewKey() async throws {
        let h = DeliveryHarness(state: .ready(myNodeNum: DeliveryHarness.me))
        await h.startEngine()
        let crews = await h.sender.requiredCrews
        XCTAssertEqual(crews, [DeliveryHarness.testKey])
        let gates = await h.sender.requiredGates
        XCTAssertTrue(gates.isEmpty)
        await h.engine.stop()
    }

    /// A key added after construction is used at once, and a registry replaced as a whole takes effect:
    /// a new crew's text opens only once its key is held.
    func testUpdateKeysAddsACrewKey() async throws {
        let h = await readyHarness(keyring: H.keyring(crews: []))
        let collector = await h.collect()
        let packet = try h.packet(key: H.crewKey, body: h.textBody("late"), id: 0x91)
        await h.engine.handleInbound(packet)
        let first = await eventually { await collector.dropReasons == ["keyIdMismatch"] }
        XCTAssertTrue(first)
        await h.engine.updateKeys(keyring: H.keyring(), registry: H.registry)
        await h.engine.handleInbound(packet)
        let second = await eventually { await collector.texts.count == 1 }
        XCTAssertTrue(second)
        await collector.stop()
        await h.engine.stop()
    }

    /// A removed crew key takes that crew's records, pending receipts and window entries with it, and
    /// only that crew's (decision 4a); the result is saved.
    func testRemovedCrewKeyPurgesOnlyThatCrew() async throws {
        let t = ManualClock().nowMs()
        func record(_ id: UInt64, crew: CrewKey) -> OutboundMessage {
            OutboundMessage(
                msgId: id, text: "t\(id)", sentAtMs: t, state: .queued, nextAttemptAtMs: t + 1_000_000, updatedAtMs: t,
                nonce: DeliveryNonces.nonce(forMsgId: id), audience: .crew(keyId: crew.keyId))
        }
        let seed = DeliverySnapshot(outbound: [record(0xA1, crew: H.crewKey), record(0xA2, crew: H.crewKey2)])
        let both = H.keyring(crews: [H.crewKey, H.crewKey2])
        let h = await readyHarness(keyring: both, store: DeliveryStoreBox(InMemoryDeliveryStore(snapshot: seed)), state: .unavailable)
        // Each crew has a window entry and an owed receipt.
        await h.engine.handleInbound(try h.packet(key: H.crewKey, body: h.textBody("one"), id: 0xB1))
        await h.engine.handleInbound(try h.packet(key: H.crewKey2, body: h.textBody("two"), id: 0xB2))
        await h.engine.updateKeys(keyring: H.keyring(crews: [H.crewKey]), registry: H.registry)
        let texts = await h.engine.outbound()
        XCTAssertEqual(texts.map(\.msgId), [0xA1])
        let snapshotOpt = await h.snapshotAfterStop()
        let snapshot = try XCTUnwrap(snapshotOpt)
        XCTAssertEqual(snapshot.outbound.map(\.msgId), [0xA1])
        XCTAssertEqual(snapshot.pendingReceipts.map(\.msgId), [0xB1])
        XCTAssertEqual(snapshot.pendingReceipts.first?.crewKeyId, H.crewKey.keyId)
        XCTAssertEqual(snapshot.keyedReplayWindow.count, 1)
        // The surviving entry still blocks a replay of crew one's text after a restart.
        let h2 = await readyHarness(
            keyring: H.keyring(crews: [H.crewKey]), store: h.store, state: .unavailable)
        let collector = await h2.collect()
        await h2.engine.handleInbound(try h2.packet(key: H.crewKey, body: h2.textBody("one"), id: 0xB1))
        await h2.engine.handleInbound(try h2.packet(key: H.crewKey, body: h2.textBody("next"), id: 0xB3))
        let ok = await eventually { await collector.texts.count == 1 }
        XCTAssertTrue(ok)
        await h2.settle()
        let shown = await collector.texts
        XCTAssertEqual(shown.map(\.text), ["next"])
        await collector.stop()
        await h2.engine.stop()
    }

    /// A key removed before the store was loaded is purged as soon as it loads.
    func testCrewRemovedBeforeTheLoadIsPurgedOnLoad() async throws {
        let t = ManualClock().nowMs()
        let gone = OutboundMessage(
            msgId: 0xA3, text: "x", sentAtMs: t, state: .queued, nextAttemptAtMs: t + 1_000_000, updatedAtMs: t,
            nonce: DeliveryNonces.nonce(forMsgId: 0xA3), audience: .crew(keyId: H.crewKey2.keyId))
        let h = Draft10Harness(
            state: .unavailable, keyring: H.keyring(crews: [H.crewKey, H.crewKey2]),
            store: DeliveryStoreBox(InMemoryDeliveryStore(snapshot: DeliverySnapshot(outbound: [gone]))))
        await h.engine.updateKeys(keyring: H.keyring(crews: [H.crewKey]), registry: H.registry)
        await h.startEngine()
        let texts = await h.engine.outbound()
        XCTAssertTrue(texts.isEmpty)
        await h.engine.stop()
    }
}
