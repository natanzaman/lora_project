import Foundation
import MeshProto
import XCTest
@testable import MeshKit

/// Draft 10 key plumbing on `MeshClient` (design D2b, Part M1): checklist properties P38 (a key's role
/// is fixed and no bytes are held twice), P39 (one key per person, a scan never silently replaces)
/// and P41 (a crew key never reaches a node or decrypts a channel layer) at the client level, and
/// the keys reaching the session and the engine. The keys are obviously fake. UNVERIFIED against a
/// real node.
final class MeshClientKeysTests: XCTestCase {
    private let ownKey = MeshClientKeysTests.key(0xC0)
    private let aliceKey = MeshClientKeysTests.key(0xA1)
    private let alice2Key = MeshClientKeysTests.key(0xA2)
    private let bobKey = MeshClientKeysTests.key(0xB0)
    private let crewA = MeshClientRig.crewA
    private let crewB = MeshClientRig.crewB
    private let aliceNode: UInt32 = 0x7777_0007

    private static func key(_ byte: UInt8) -> CrewKey {
        try! CrewKey(bytes: Data(repeating: byte, count: 32))
    }

    private func invite(_ uid: String, _ key: CrewKey) -> FriendInvite {
        FriendInvite(personalKey: key, uid: uid, displayName: "Name")
    }

    private func ring(own: Bool = true) -> Keyring {
        Keyring(ownUid: "me", ownKey: own ? ownKey : nil)
    }

    private var ownConfigured: MeshClientRig {
        MeshClientRig(scenario: .configured(ownKey, blePin: SimRig.pin))
    }

    // MARK: Packet builders (as the node hands over a packet it could not decrypt)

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

    private func sealedPosition(_ key: CrewKey, from: UInt32, id: UInt32) -> FromRadio {
        let payload = try! Fixtures.position(time: 1_700_000_000).serializedData()
        var plain = Data([0x08] + varint(3))
        plain.append(contentsOf: [0x12] + varint(UInt64(payload.count)))
        plain.append(payload)
        var p = MeshPacket()
        p.from = from
        p.to = MeshKit.broadcastNode
        p.id = id
        p.channel = UInt32(ChannelLayer.channelHash(of: key))
        p.encrypted = try! ChannelLayer.crypt(plain, psk: key.channelPSK, packetId: id, from: from)
        p.hopLimit = 2
        p.hopStart = 3
        return Fixtures.fromRadio(p)
    }

    private func counters(_ client: MeshClient) async -> ReceiveCounters {
        await client.currentSession()?.receiveCounters() ?? ReceiveCounters()
    }

    // MARK: Scans (P38, P39)

    func testAScanWithAHeldKeyNeedsConfirmationThenReplaces() async throws {
        let rig = MeshClientRig()
        let (client, events) = await rig.startedKeyedClient(crew: nil, keyring: ring())
        try await client.addScannedFriend(invite("alice", aliceKey))

        do {
            try await client.addScannedFriend(invite("alice", alice2Key))
            XCTFail("a held key must not be replaced without the user")
        } catch let error as KeyringError {
            XCTAssertEqual(
                error, .confirmationNeeded(uid: "alice", heldKeyId: aliceKey.keyId, newKeyId: alice2Key.keyId))
        }
        var held = await client.keyringSummary()
        XCTAssertEqual(held.friends, [.init(uid: "alice", keyId: aliceKey.keyId, verified: false)])

        try await client.addScannedFriend(invite("alice", alice2Key), confirmingReplacementOf: aliceKey.keyId)
        held = await client.keyringSummary()
        XCTAssertEqual(held.friends, [.init(uid: "alice", keyId: alice2Key.keyId, verified: false)])
        let expectedHeld = held
        let sawHeld = await events.wait { _ in events.keySummaries.last == expectedHeld }
        XCTAssertTrue(sawHeld)
        await client.stop()
    }

    func testAHostKeyReplacesAndIsVerifiedAndAHostAnswerConfirmsOrRefuses() async throws {
        let rig = MeshClientRig()
        let (client, _) = await rig.startedKeyedClient(crew: nil, keyring: ring())
        try await client.addScannedFriend(invite("alice", aliceKey))
        try await client.setFriendKeyFromHost(uid: "alice", key: alice2Key)
        var summary = await client.keyringSummary()
        XCTAssertEqual(summary.friends, [.init(uid: "alice", keyId: alice2Key.keyId, verified: true)])

        try await client.addScannedFriend(invite("bob", bobKey))
        try await client.hostConfirms(uid: "bob", keyId: bobKey.keyId)
        summary = await client.keyringSummary()
        XCTAssertEqual(summary.friends.map(\.verified), [true, true])

        // A stale answer changes nothing.
        do {
            try await client.hostRefuses(uid: "bob", keyId: aliceKey.keyId)
            XCTFail("expected notHeld")
        } catch let error as KeyringError {
            XCTAssertEqual(error, .notHeld(uid: "bob", keyId: aliceKey.keyId))
        }
        try await client.hostRefuses(uid: "bob", keyId: bobKey.keyId)
        try await client.removeFriend(uid: "alice")
        summary = await client.keyringSummary()
        XCTAssertEqual(summary.friends, [])
        await client.stop()
    }

    func testAnInviteForTheOwnUidIsRefusedAndTheOwnKeyStays() async throws {
        let rig = MeshClientRig()
        let (client, events) = await rig.startedKeyedClient(crew: nil, keyring: ring())
        // The start's `.keysChanged` must be collected first, or it would land after `before`.
        let sawStart = await events.wait { _ in !events.keySummaries.isEmpty }
        XCTAssertTrue(sawStart)
        let before = events.keySummaries.count
        do {
            try await client.addScannedFriend(invite("me", aliceKey))
            XCTFail("an invite must never replace the own key")
        } catch let error as KeyringError {
            XCTAssertEqual(error, .ownUid)
        }
        let summary = await client.keyringSummary()
        XCTAssertEqual(summary.ownKeyId, ownKey.keyId)
        XCTAssertEqual(summary.friends, [])
        // A refusal changes nothing, so it tells the host nothing.
        XCTAssertEqual(events.keySummaries.count, before)
        await client.stop()
    }

    func testTheSameBytesInBothRolesAreRefused() async throws {
        let rig = MeshClientRig()
        var start = ring()
        try start.addCrewKey(crewA.crewKey)
        let (client, _) = await rig.startedKeyedClient(crew: crewA, keyring: start)

        // The crew key's bytes as a friend's key.
        do {
            try await client.addScannedFriend(invite("alice", crewA.crewKey))
            XCTFail("a crew key must not be held as a personal key")
        } catch let error as KeyringError {
            XCTAssertEqual(error, .duplicateKey(heldAs: .crew))
        }
        // A friend's key as the new crew: nothing changes, not even the epoch.
        try await client.addScannedFriend(invite("alice", aliceKey))
        let epoch = await client.crewEpoch
        let asCrew = CrewInvite(crewKey: aliceKey, crewName: "Clash")
        let after = await client.setCrew(asCrew)
        XCTAssertEqual(after, epoch)
        let summary = await client.keyringSummary()
        XCTAssertEqual(summary.crewKeyIds, [crewA.crewKey.keyId])
        // The own key's bytes as the crew's.
        let ownAsCrew = CrewInvite(crewKey: ownKey, crewName: "Clash")
        let again = await client.setCrew(ownAsCrew)
        XCTAssertEqual(again, epoch)
        await client.stop()
    }

    func testAReplacedKeyThatIsScannedAgainIsRefused() async throws {
        let rig = MeshClientRig()
        let (client, _) = await rig.startedKeyedClient(crew: nil, keyring: ring())
        try await client.addScannedFriend(invite("alice", aliceKey))
        try await client.setFriendKeyFromHost(uid: "alice", key: alice2Key)
        do {
            try await client.addScannedFriend(invite("alice", aliceKey))
            XCTFail("a rolled-back QR must be refused")
        } catch let error as KeyringError {
            XCTAssertEqual(error, .replacedKey(uid: "alice", keyId: aliceKey.keyId))
        }
        await client.stop()
    }

    func testSetOwnIdentityRules() async throws {
        let rig = MeshClientRig()
        // A fresh account: another uid is fine while no friend's key is held, and keeps the crew.
        var start = Keyring(ownUid: "old")
        try start.addCrewKey(crewA.crewKey)
        let (client, _) = await rig.startedKeyedClient(crew: crewA, keyring: start)
        try await client.setOwnIdentity(uid: "me", personalKey: ownKey)
        var snapshot = await client.keyringSnapshot()
        XCTAssertEqual(snapshot.ownUid, "me")
        XCTAssertEqual(snapshot.ownKey, ownKey)
        XCTAssertEqual(snapshot.crewKeys, [crewA.crewKey])

        // The same key again is nothing; another key is a rotation, which this phase does not do.
        try await client.setOwnIdentity(uid: "me", personalKey: ownKey)
        do {
            try await client.setOwnIdentity(uid: "me", personalKey: bobKey)
            XCTFail("expected ownKeyAlreadySet")
        } catch let error as MeshClientKeyError {
            XCTAssertEqual(error, .ownKeyAlreadySet)
        }
        // The same bytes as the crew key are refused by the keyring.
        let other = MeshClient(
            discovery: rig.discovery, storage: rig.storage, clock: rig.clock, config: MeshClientConfig(),
            makeSession: { rig.makeSession($0) })
        await other.start(crew: crewA, keyring: Keyring(ownUid: "x"))
        do {
            try await other.setOwnIdentity(uid: "x", personalKey: crewA.crewKey)
            XCTFail("expected duplicateKey")
        } catch let error as KeyringError {
            XCTAssertEqual(error, .duplicateKey(heldAs: .crew))
        }
        await other.stop()

        // A friend's key locks the uid of a keyring without an own key.
        let locked = MeshClientRig()
        let (client2, _) = await locked.startedKeyedClient(crew: nil, keyring: Keyring(ownUid: "old"))
        try await client2.addScannedFriend(invite("alice", aliceKey))
        do {
            try await client2.setOwnIdentity(uid: "me", personalKey: ownKey)
            XCTFail("expected ownUidLocked")
        } catch let error as MeshClientKeyError {
            XCTAssertEqual(error, .ownUidLocked)
        }
        snapshot = await client2.keyringSnapshot()
        XCTAssertEqual(snapshot.ownUid, "old")
        await client2.stop()
        await client.stop()
    }

    func testKeyCallsOutsideDraft10ModeAreUnavailable() async throws {
        let rig = MeshClientRig()
        let client = rig.client()
        // Not started.
        do {
            try await client.setOwnIdentity(uid: "me", personalKey: ownKey)
            XCTFail("expected unavailable")
        } catch let error as MeshClientKeyError {
            XCTAssertEqual(error, .unavailable)
        }
        // Draft 9 mode: `start(crew:)` holds no keyring.
        await client.start(crew: crewA)
        do {
            try await client.addScannedFriend(invite("alice", aliceKey))
            XCTFail("expected unavailable")
        } catch let error as MeshClientKeyError {
            XCTAssertEqual(error, .unavailable)
        }
        do {
            try await client.setRegistry([NodeBinding(nodeNum: aliceNode, uid: "alice")])
            XCTFail("expected unavailable")
        } catch let error as MeshClientKeyError {
            XCTAssertEqual(error, .unavailable)
        }
        await client.stop()
        do {
            try await client.removeFriend(uid: "alice")
            XCTFail("expected stopped")
        } catch let error as MeshClientError {
            XCTAssertEqual(error, .stopped)
        }
    }

    // MARK: Keys reach the session (P10 shape, P41)

    func testAChangedRegistryAndNewFriendKeysTakeEffectOnTheNextPacket() async throws {
        let rig = ownConfigured
        let (client, events) = await rig.readyKeyedClient(crew: nil, keyring: ring())

        // No key for the sender: a stranger, silent.
        rig.node.emitIfLinked([.fromRadio(sealedPosition(aliceKey, from: aliceNode, id: 1))])
        let silent = await eventually { await self.counters(client).noKey == 1 }
        XCTAssertTrue(silent)

        // The key arrives, the node is not registered to its owner: dropped before anything else.
        try await client.addScannedFriend(invite("alice", aliceKey))
        rig.node.emitIfLinked([.fromRadio(sealedPosition(aliceKey, from: aliceNode, id: 2))])
        let unbound = await eventually { await self.counters(client).unboundNode == 1 }
        XCTAssertTrue(unbound)
        let none = await client.nodes().first { $0.num == self.aliceNode }
        XCTAssertNil(none?.position)

        // The host registers the node: the next packet is the friend's.
        try await client.setRegistry([NodeBinding(nodeNum: aliceNode, uid: "alice")])
        rig.node.emitIfLinked([.fromRadio(sealedPosition(aliceKey, from: aliceNode, id: 3))])
        let applied = await eventually {
            await client.nodes().first { $0.num == self.aliceNode }?.position?.attributedTo == "alice"
        }
        XCTAssertTrue(applied)
        let c = await counters(client)
        XCTAssertEqual(c.unboundNode, 1)
        XCTAssertEqual(c.noKey, 1)

        // Registered to someone else again: dropped again.
        try await client.setRegistry([NodeBinding(nodeNum: aliceNode, uid: "bob")])
        rig.node.emitIfLinked([.fromRadio(sealedPosition(aliceKey, from: aliceNode, id: 4))])
        let again = await eventually { await self.counters(client).unboundNode == 2 }
        XCTAssertTrue(again)
        XCTAssertFalse(events.keySummaries.isEmpty)
        await client.stop()
    }

    func testACrewKeyNeverDecryptsAChannelLayer() async throws {
        let rig = ownConfigured
        var start = ring()
        try start.addCrewKey(crewA.crewKey)
        let (client, _) = await rig.readyKeyedClient(
            crew: crewA, keyring: start, registry: NodeRegistry(bindings: [NodeBinding(nodeNum: aliceNode, uid: "alice")]))

        // A packet sealed under the crew key's channel is a stranger's, not a person's.
        rig.node.emitIfLinked([.fromRadio(sealedPosition(crewA.crewKey, from: aliceNode, id: 1))])
        let stranger = await eventually { await self.counters(client).noKey == 1 }
        XCTAssertTrue(stranger)
        let c = await counters(client)
        XCTAssertEqual(c.unboundNode, 0)
        let none = await client.nodes().first { $0.num == self.aliceNode }
        XCTAssertNil(none?.position)
        await client.stop()
    }

    // MARK: Keys reach the engine and the guard

    func testKeysReachTheEngineAfterSetCrewAndTheOldCrewsDataGoes() async throws {
        let rig = ownConfigured
        let (client, events) = await rig.readyKeyedClient(crew: crewA, keyring: ring())
        let holds = await client.crewMatchHolds()
        XCTAssertEqual(holds, true)

        let sent = try await client.send(text: "to crew a")
        var queued = await client.outbound()
        XCTAssertEqual(queued.map(\.msgId), [sent.msgId])

        // Crew B replaces crew A: the engine stays, crew A's record goes with its key.
        // The start already set crew A (epoch 1).
        let epoch = await client.setCrew(crewB)
        XCTAssertEqual(epoch, 2)
        let summary = await client.keyringSummary()
        XCTAssertEqual(summary.crewKeyIds, [crewB.crewKey.keyId])
        queued = await client.outbound()
        XCTAssertEqual(queued, [])
        let sawSwitch = await events.wait { _ in
            events.stampedPairingChanges.map(\.crewEpoch).last == 2
                && events.keySummaries.last?.crewKeyIds == [self.crewB.crewKey.keyId]
        }
        XCTAssertTrue(sawSwitch)

        // And the new crew's engine events carry the new epoch.
        let second = try await client.send(text: "to crew b")
        let stamped = await events.wait { _ in
            events.stampedDeliveries.contains { $0.crewEpoch == 2 }
        }
        XCTAssertTrue(stamped)
        queued = await client.outbound()
        XCTAssertEqual(queued.map(\.msgId), [second.msgId])
        await client.stop()
    }

    func testTheEngineExistsWheneverAnyKeyIsHeldAndTheGateFollowsTheOwnKey() async throws {
        // No key at all: a tool, not gated, no engine.
        let rig = ownConfigured
        let (client, _) = await rig.readyKeyedClient(crew: nil, keyring: ring(own: false))
        var holds = await client.crewMatchHolds()
        XCTAssertNil(holds)
        do {
            _ = try await client.send(text: "nobody")
            XCTFail("expected noPersonalKey")
        } catch let error as DeliveryError {
            XCTAssertEqual(error, .noPersonalKey)
        }

        // The own key arrives on the live session: the engine and the gate are made.
        try await client.setOwnIdentity(uid: "me", personalKey: ownKey)
        holds = await client.crewMatchHolds()
        XCTAssertEqual(holds, true)
        await client.stop()
    }

    func testACrewKeyOnlyClientWritesNothingAndSendsNothing() async throws {
        // A factory node: a wrongly started guard would visibly report it and try to set it up.
        let rig = MeshClientRig(scenario: .factory)
        var start = ring(own: false)
        try start.addCrewKey(crewA.crewKey)
        let (client, events) = await rig.readyKeyedClient(crew: crewA, keyring: start)

        let holds = await client.crewMatchHolds()
        XCTAssertEqual(holds, false)
        do {
            _ = try await client.send(text: "no personal key")
            XCTFail("expected noPersonalKey")
        } catch let error as DeliveryError {
            XCTAssertEqual(error, .noPersonalKey)
        }
        await rig.settle(ms: 100)
        XCTAssertTrue(events.stampedGuardEvents.isEmpty, "no connect guard without an own personal key")
        XCTAssertTrue(rig.node.settingIdsWritten.isEmpty)
        XCTAssertTrue(rig.node.packets(port: .privateApp).isEmpty)
        let unqueued = await client.outbound()
        XCTAssertEqual(unqueued, [])
        await client.stop()
    }

    func testTheConnectGuardRunsWithTheOwnPersonalKeyOnly() async throws {
        // A factory node is not set up for the own key: the guard says so, so it visibly runs.
        let rig = MeshClientRig(scenario: .factory)
        var start = ring()
        try start.addCrewKey(crewA.crewKey)
        let (client, events) = await rig.readyKeyedClient(crew: crewA, keyring: start)
        let guarded = await events.wait { _ in
            events.stampedGuardEvents.contains { $0.event == .notConfiguredForCrew }
        }
        XCTAssertTrue(guarded)
        await client.stop()
    }

    // MARK: Start, migration, events

    func testTheInviteIsTheTruthForTheCrewAtStart() async throws {
        let rig = MeshClientRig()
        var start = ring()
        try start.addCrewKey(crewB.crewKey)
        let (client, events) = await rig.startedKeyedClient(crew: crewA, keyring: start)
        let summary = await client.keyringSummary()
        XCTAssertEqual(summary.crewKeyIds, [crewA.crewKey.keyId])
        let sawKeys = await events.wait { _ in !events.keySummaries.isEmpty }
        XCTAssertTrue(sawKeys)
        XCTAssertEqual(events.keySummaries, [summary])
        await client.stop()

        let leave = MeshClientRig()
        var withCrew = ring()
        try withCrew.addCrewKey(crewB.crewKey)
        let (client2, _) = await leave.startedKeyedClient(crew: nil, keyring: withCrew)
        let left = await client2.keyringSummary()
        XCTAssertEqual(left.crewKeyIds, [])
        await client2.stop()
    }

    func testADraft9DeliveryFileOfThePairingsCrewMovesToTheClientFileAndIsMigrated() async throws {
        let paired = PairingState(
            crewName: crewA.crewName, crewKeyId: crewA.crewKey.keyId, pairedPeripheralId: nil)
        let rig = MeshClientRig(pairing: paired)
        let old = DeliverySnapshot(
            version: 4, outbound: [OutboundMessage(msgId: 7, text: "from draft 9", sentAtMs: 1_000, nonce: Data(count: 12))])
        try await FileDeliveryStore(url: rig.deliveryURL(crewA.crewKey.keyId)).save(old)
        XCTAssertFalse(FileManager.default.fileExists(atPath: rig.deliveryFile.path))

        var start = ring()
        try start.addCrewKey(crewA.crewKey)
        let (client, _) = await rig.startedKeyedClient(crew: crewA, keyring: start)
        let queued = await client.outbound()
        XCTAssertEqual(queued.map(\.msgId), [7])
        XCTAssertEqual(queued.first?.audience, .crew(keyId: crewA.crewKey.keyId))
        XCTAssertTrue(FileManager.default.fileExists(atPath: rig.deliveryFile.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: rig.deliveryURL(crewA.crewKey.keyId).path))
        await client.stop()
    }

    /// Review finding 7: the crew changed while the app was closed. Draft 9 removed the old crew's
    /// delivery file; keyring mode must too (its queued texts are plaintext on disk otherwise).
    func testTheOldCrewsDraft9DeliveryFileIsRemovedWhenTheCrewChangedWhileClosed() async throws {
        let paired = PairingState(crewName: crewA.crewName, crewKeyId: crewA.crewKey.keyId)
        let rig = MeshClientRig(pairing: paired)
        let old = DeliverySnapshot(
            version: 4, outbound: [OutboundMessage(msgId: 7, text: "for crew A", sentAtMs: 1_000, nonce: Data(count: 12))])
        try await FileDeliveryStore(url: rig.deliveryURL(crewA.crewKey.keyId)).save(old)
        try Data("{}".utf8).write(to: rig.deliveryURL(crewA.crewKey.keyId).appendingPathExtension("corrupt-1"))

        var start = ring()
        try start.addCrewKey(crewA.crewKey)
        let (client, _) = await rig.startedKeyedClient(crew: crewB, keyring: start)
        XCTAssertFalse(FileManager.default.fileExists(atPath: rig.deliveryURL(crewA.crewKey.keyId).path))
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: rig.deliveryURL(crewA.crewKey.keyId).appendingPathExtension("corrupt-1").path))
        let queued = await client.outbound()
        XCTAssertEqual(queued, [])
        await client.stop()
    }

    /// The same for a switch made at run time before any node was paired (no engine holds the file).
    func testTheOldCrewsDraft9DeliveryFileIsRemovedByASwitchBeforeAnyEngineExists() async throws {
        let paired = PairingState(crewName: crewA.crewName, crewKeyId: crewA.crewKey.keyId)
        let rig = MeshClientRig(pairing: paired)
        let old = DeliverySnapshot(
            version: 4, outbound: [OutboundMessage(msgId: 7, text: "for crew A", sentAtMs: 1_000, nonce: Data(count: 12))])
        try await FileDeliveryStore(url: rig.deliveryURL(crewA.crewKey.keyId)).save(old)

        var start = ring()
        try start.addCrewKey(crewA.crewKey)
        let (client, _) = await rig.startedKeyedClient(crew: crewA, keyring: start)
        XCTAssertTrue(FileManager.default.fileExists(atPath: rig.deliveryURL(crewA.crewKey.keyId).path))
        await client.setCrew(crewB)
        XCTAssertFalse(FileManager.default.fileExists(atPath: rig.deliveryURL(crewA.crewKey.keyId).path))
        await client.stop()
    }

    // MARK: Archive

    func testTheArchiveRoundTripsVerifiedFlagsAndReplacedKeys() async throws {
        let rig = MeshClientRig()
        var start = ring()
        try start.addCrewKey(crewA.crewKey)
        let (client, _) = await rig.startedKeyedClient(crew: crewA, keyring: start)
        try await client.addScannedFriend(invite("alice", aliceKey))
        try await client.setFriendKeyFromHost(uid: "alice", key: alice2Key)  // alice's first key is replaced
        try await client.addScannedFriend(invite("bob", bobKey))  // stays unverified
        let live = await client.keyringSnapshot()
        let archive = await client.keyringArchive()
        await client.stop()

        let data = try JSONEncoder().encode(archive)
        let back = try JSONDecoder().decode(KeyringArchive.self, from: data)
        XCTAssertEqual(back, archive)
        let restored = try back.restore()
        XCTAssertEqual(restored.keyring, live)
        XCTAssertEqual(restored.replacedKeys, ["alice": [aliceKey]])
        XCTAssertEqual(KeyringSummary(restored.keyring).friends.map(\.verified), [true, false])
        XCTAssertEqual(restored.keyring.replacedKeyIds(of: "alice"), [aliceKey.keyId])

        // The restored keyring still refuses the rolled-back QR.
        var again = restored.keyring
        XCTAssertThrowsError(try again.addScannedFriend(invite("alice", aliceKey))) {
            XCTAssertEqual($0 as? KeyringError, .replacedKey(uid: "alice", keyId: aliceKey.keyId))
        }

        // A client started from it logs the replaced keys again.
        let rig2 = MeshClientRig()
        let (client2, _) = await rig2.startedKeyedClient(
            crew: crewA, keyring: restored.keyring, replacedKeys: restored.replacedKeys)
        let archive2 = await client2.keyringArchive()
        XCTAssertEqual(archive2, archive)
        await client2.stop()
    }

    func testAnArchiveKeepsTheLastReplacedKeyOfAFriendWhoIsGone() async throws {
        var ring = ring()
        try ring.setFriendKeyFromHost(uid: "alice", key: aliceKey)
        try ring.setFriendKeyFromHost(uid: "alice", key: alice2Key)
        try ring.setFriendKeyFromHost(uid: "alice", key: MeshClientKeysTests.key(0xA3))
        ring.removeFriend(uid: "alice")  // the key held last is dropped, the two before it are remembered
        let archive = KeyringArchive(keyring: ring, replacedKeys: ["alice": [aliceKey, alice2Key]])
        let restored = try archive.restore()
        XCTAssertEqual(restored.keyring, ring)
        XCTAssertEqual(restored.keyring.replacedKeyIds(of: "alice"), [aliceKey.keyId, alice2Key.keyId])
        XCTAssertEqual(restored.replacedKeys, ["alice": [aliceKey, alice2Key]])
    }

    func testAnArchiveFromANewerVersionOrWithABadKeyIsRefused() throws {
        var archive = KeyringArchive(keyring: Keyring(ownUid: "me"))
        archive.version = KeyringArchive.currentVersion + 1
        XCTAssertThrowsError(try archive.restore()) {
            XCTAssertEqual($0 as? KeyringArchiveError, .unsupportedVersion(KeyringArchive.currentVersion + 1))
        }
        // A friend for the own uid is something a keyring refuses.
        var hand = KeyringArchive(keyring: Keyring(ownUid: "me"))
        let json = try JSONEncoder().encode(hand)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: json) as? [String: Any])
        let stored: [String: Any] = ["bytes": Data(repeating: 0xA1, count: 32).base64EncodedString()]
        object["friends"] = [["uid": "me", "key": stored, "verified": true]]
        hand = try JSONDecoder().decode(KeyringArchive.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertThrowsError(try hand.restore()) {
            XCTAssertEqual($0 as? KeyringArchiveError, .refused(.ownUid))
        }
        object["friends"] = [["uid": "x", "key": ["bytes": Data(count: 5).base64EncodedString()], "verified": true]]
        hand = try JSONDecoder().decode(KeyringArchive.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertThrowsError(try hand.restore()) {
            XCTAssertEqual($0 as? KeyringArchiveError, .badKey)
        }
    }

    func testNoKeyBytesInAnyDescription() async throws {
        var ring = ring()
        try ring.setFriendKeyFromHost(uid: "alice", key: aliceKey)
        try ring.addCrewKey(crewA.crewKey)
        let archive = KeyringArchive(keyring: ring, replacedKeys: ["alice": [alice2Key]])
        let summary = KeyringSummary(ring)
        let renderings = [
            archive.description, archive.debugDescription, String(reflecting: archive), String(describing: archive),
            dumped(archive), String(describing: summary), String(describing: MeshClientEvent.keysChanged(summary)),
            String(describing: MeshClientKeyError.ownKeyAlreadySet),
        ]
        let secrets = [ownKey, aliceKey, alice2Key, crewA.crewKey].flatMap { key in
            [
                key.rawBytes.base64EncodedString(), key.rawBytes.map { String(format: "%02x", $0) }.joined(),
                String(describing: Array(key.rawBytes)),
            ]
        }
        // The JSON does hold the bytes (that is what the archive is for), so the check can fail.
        let json = String(decoding: try JSONEncoder().encode(archive), as: UTF8.self)
        XCTAssertTrue(json.contains(aliceKey.rawBytes.base64EncodedString()))
        for text in renderings {
            for secret in secrets { XCTAssertFalse(text.contains(secret), text) }
        }
    }

    private func dumped<T>(_ value: T) -> String {
        var out = ""
        dump(value, to: &out)
        return out
    }
}
