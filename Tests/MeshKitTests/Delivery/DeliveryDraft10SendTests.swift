import XCTest
@testable import MeshKit

/// Part E3: outbound audiences (spec 16.2), the sender's checks before Seal, the gate with the own
/// personal key, and the roster announce under Draft 10. Properties P22, P23, P31, P32, P40.
final class DeliveryDraft10SendTests: XCTestCase {
    private typealias H = Draft10Harness

    private func readyHarness(
        keyring: Keyring = H.keyring(), state: PacketSenderState = .ready(myNodeNum: H.me),
        store: DeliveryStoreBox = DeliveryStoreBox(InMemoryDeliveryStore()), clock: ManualClock = ManualClock()
    ) async -> Draft10Harness {
        let h = Draft10Harness(state: state, keyring: keyring, clock: clock, store: store)
        await h.startEngine()
        return h
    }

    private func assertThrows(
        _ expected: DeliveryError, file: StaticString = #filePath, line: UInt = #line,
        _ body: () async throws -> OutboundMessage
    ) async {
        do {
            _ = try await body()
            XCTFail("expected \(expected)", file: file, line: line)
        } catch let error as DeliveryError {
            XCTAssertEqual(error, expected, file: file, line: line)
        } catch {
            XCTFail("unexpected \(error)", file: file, line: line)
        }
    }

    // MARK: P22

    /// A status to all friends and to a crew is two envelopes with two msgIds: the first opens only with
    /// the personal key, the second only with the crew key.
    func testP22StatusToFriendsAndToACrewAreTwoEnvelopes() async throws {
        let h = await readyHarness()
        let toFriends = try await h.engine.send(event: .going, ref: "set-1", audience: .friends)
        let toCrew = try await h.engine.send(event: .going, ref: "set-1", audience: .crew(keyId: H.crewKey.keyId))
        await h.quiet()
        XCTAssertNotEqual(toFriends.msgId, toCrew.msgId)
        XCTAssertEqual(toFriends.audience, .friends)
        XCTAssertEqual(toCrew.audience, .crew(keyId: H.crewKey.keyId))
        let personal = await h.written(openedWith: H.ownKey)
        let crew = await h.written(openedWith: H.crewKey)
        XCTAssertEqual(personal.map(\.opened.msgId), [toFriends.msgId])
        XCTAssertEqual(crew.map(\.opened.msgId), [toCrew.msgId])
        let total = await h.writeCount()
        XCTAssertEqual(total, 2)
        await h.engine.stop()
    }

    /// The sole-crew sends seal with that crew key; the text with `crew:` names it; both channel 0 broadcasts.
    func testCrewTextAndEventAreSealedWithTheCrewKey() async throws {
        let h = await readyHarness()
        let text = try await h.engine.send(text: "hello")
        let named = try await h.engine.send(text: "named", crew: H.crewKey.keyId)
        let event = try await h.engine.send(event: .here, ref: "pin")
        await h.quiet()
        XCTAssertEqual([text, named, event].map(\.audience), Array(repeating: .crew(keyId: H.crewKey.keyId), count: 3))
        let crew = await h.written(openedWith: H.crewKey)
        XCTAssertEqual(crew.map(\.opened.msgId), [text.msgId, named.msgId, event.msgId])
        let personal = await h.written(openedWith: H.ownKey)
        XCTAssertTrue(personal.isEmpty)
        let sent = await h.sender.sent
        XCTAssertTrue(sent.allSatisfy { $0.channel == 0 && $0.to == MeshKit.broadcastNode && $0.wantAck })
        await h.engine.stop()
    }

    // MARK: P23

    /// A text cannot be sealed with a personal key, and a crew key that is not held names no audience:
    /// `wrongAudience`, nothing queued, sealed or written.
    func testP23TextForAllFriendsIsRefusedBeforeSeal() async throws {
        let h = await readyHarness()
        await assertThrows(.wrongAudience) { try await h.engine.send(text: "hi", audience: .friends) }
        await assertThrows(.wrongAudience) { try await h.engine.send(text: "hi", crew: 0xDEAD_BEEF) }
        await assertThrows(.wrongAudience) {
            try await h.engine.send(event: .going, ref: "x", audience: .crew(keyId: 0xDEAD_BEEF))
        }
        await h.quiet()
        let records = await h.engine.outbound() + h.engine.outboundEvents()
        XCTAssertTrue(records.isEmpty)
        let writes = await h.writeCount()
        XCTAssertEqual(writes, 0)
        let snapshot = await h.store.snapshot()
        XCTAssertTrue(snapshot?.outbound.isEmpty ?? true)
        await h.engine.stop()
    }

    /// The sender's table also guards the attempt: a text record that names the personal audience (a hand-edited
    /// file) is failed, never sealed with the personal key.
    func testP23AStoredTextForAllFriendsIsNeverSealed() async throws {
        let store = DeliveryStoreBox(InMemoryDeliveryStore())
        let record = OutboundMessage(
            msgId: 0x77, text: "bad", sentAtMs: 0, nextAttemptAtMs: 0, updatedAtMs: 0,
            nonce: DeliveryNonces.nonce(forMsgId: 0x77), audience: .friends)
        try await store.store.save(DeliverySnapshot(outbound: [record]))
        let h = await readyHarness(store: store)
        await h.quiet()
        let writes = await h.writeCount()
        XCTAssertEqual(writes, 0)
        let after = await h.record(0x77)
        XCTAssertEqual(after?.state, .failed)
        await h.engine.stop()
    }

    // MARK: Decision 6 (no key)

    /// Without a personal key every send throws at once; nothing is queued and the gate is not polled.
    func testNoOwnPersonalKeyAllThreeSendsThrowNoPersonalKey() async throws {
        let h = await readyHarness(keyring: H.keyring(ownKey: false))
        await assertThrows(.noPersonalKey) { try await h.engine.send(text: "hi") }
        await assertThrows(.noPersonalKey) { try await h.engine.send(event: .going, ref: "x") }
        await assertThrows(.noPersonalKey) { try await h.engine.send(event: .going, ref: "x", audience: .friends) }
        await h.quiet()
        await h.advance(60_000)
        let queries = await h.sender.refusalQueries
        XCTAssertEqual(queries, 0, "nothing probes the gate (spec 13.5)")
        let writes = await h.writeCount()
        XCTAssertEqual(writes, 0)
        let records = await h.engine.outbound() + h.engine.outboundEvents()
        XCTAssertTrue(records.isEmpty)
        await h.engine.stop()
    }

    /// `noCrewKey` for no crew key, `ambiguousCrew` for several (the named overload still works).
    func testSoleCrewResolution() async throws {
        let none = await readyHarness(keyring: H.keyring(crews: []))
        await assertThrows(.noCrewKey) { try await none.engine.send(text: "hi") }
        await assertThrows(.noCrewKey) { try await none.engine.send(event: .going, ref: "x") }
        // The friends audience needs no crew.
        let friends = try await none.engine.send(event: .going, ref: "x", audience: .friends)
        XCTAssertEqual(friends.audience, .friends)
        await none.engine.stop()

        let two = await readyHarness(keyring: H.keyring(crews: [H.crewKey, H.crewKey2]))
        await assertThrows(.ambiguousCrew) { try await two.engine.send(text: "hi") }
        await assertThrows(.ambiguousCrew) { try await two.engine.send(event: .going, ref: "x") }
        let named = try await two.engine.send(text: "hi", crew: H.crewKey2.keyId)
        XCTAssertEqual(named.audience, .crew(keyId: H.crewKey2.keyId))
        await two.quiet()
        let second = await two.written(openedWith: H.crewKey2)
        XCTAssertEqual(second.map(\.opened.msgId), [named.msgId])
        await two.engine.stop()
    }

    // MARK: P31

    /// Superseding stays inside one audience: a status to the crew does not supersede the one to all friends
    /// on the same ref, and a newer one to all friends supersedes only the earlier friends event.
    func testP31SupersedingDoesNotCrossAudiences() async throws {
        let h = await readyHarness(state: .unavailable)
        let friends1 = try await h.engine.send(event: .going, ref: "set-1", audience: .friends)
        let crew1 = try await h.engine.send(event: .going, ref: "set-1", audience: .crew(keyId: H.crewKey.keyId))
        var f1 = await h.record(friends1.msgId)
        XCTAssertEqual(f1?.state, .queued, "a crew status does not supersede a friends status")
        let friends2 = try await h.engine.send(event: .maybe, ref: "set-1", audience: .friends)
        f1 = await h.record(friends1.msgId)
        XCTAssertEqual(f1?.failure, .superseded)
        let c1 = await h.record(crew1.msgId)
        XCTAssertEqual(c1?.state, .queued, "a friends status does not supersede a crew status")
        let f2 = await h.record(friends2.msgId)
        XCTAssertEqual(f2?.state, .queued)
        let crew2 = try await h.engine.send(event: .here, ref: "set-1")
        let c1After = await h.record(crew1.msgId)
        XCTAssertEqual(c1After?.failure, .superseded)
        let f2After = await h.record(friends2.msgId)
        XCTAssertEqual(f2After?.state, .queued)
        XCTAssertEqual(crew2.audience, .crew(keyId: H.crewKey.keyId))
        await h.engine.stop()
    }

    // MARK: P40

    /// A client with only crew keys: the gate is told `.crewKeysOnly`, the gate is not polled and nothing is
    /// written, even for a crew record queued before.
    func testP40CrewKeyOnlyClientWritesNothing() async throws {
        let store = DeliveryStoreBox(InMemoryDeliveryStore())
        let clock = ManualClock()
        let first = await readyHarness(state: .unavailable, store: store, clock: clock)
        let queued = try await first.engine.send(text: "queued")
        await first.engine.stop()

        let h = await readyHarness(keyring: H.keyring(ownKey: false), store: store, clock: clock)
        await h.quiet()
        await h.advance(120_000)
        let gates = await h.sender.requiredGates
        XCTAssertEqual(gates, [.crewKeysOnly])
        let queries = await h.sender.refusalQueries
        XCTAssertEqual(queries, 0)
        let writes = await h.writeCount()
        XCTAssertEqual(writes, 0)
        let record = await h.record(queued.msgId)
        XCTAssertEqual(record?.state, .queued)
        XCTAssertEqual(record?.attempts, 0)

        // The own key arrives: the queued text goes out.
        await h.engine.updateKeys(keyring: H.keyring(), registry: H.registry)
        await h.quiet()
        let writesAfter = await h.writeCount()
        XCTAssertEqual(writesAfter, 1)
        let gatesAfter = await h.sender.requiredGates
        XCTAssertEqual(gatesAfter, [.crewKeysOnly, .ownPersonal(H.ownKey)])
        await h.engine.stop()
    }

    /// A crew record whose crew left cannot hold up the others: it is purged, the remaining crew still sends.
    func testRecordWithoutItsKeyDoesNotBlockOthers() async throws {
        let store = DeliveryStoreBox(InMemoryDeliveryStore())
        let first = await readyHarness(
            keyring: H.keyring(crews: [H.crewKey, H.crewKey2]), state: .unavailable, store: store)
        _ = try await first.engine.send(text: "for B", crew: H.crewKey2.keyId)
        let kept = try await first.engine.send(text: "for A", crew: H.crewKey.keyId)
        await first.engine.stop()

        // Restarted holding only crew A's key (B's records were not purged because B was never known here).
        let h = await readyHarness(keyring: H.keyring(crews: [H.crewKey]), store: store)
        await h.quiet()
        let written = await h.written(openedWith: H.crewKey)
        XCTAssertEqual(written.map(\.opened.msgId), [kept.msgId], "the record without its key waits, the other goes")
        await h.engine.stop()
    }

    // MARK: Roster announce and P32

    /// The announce is sealed with the own personal key and opens only as a personal envelope.
    func testAnnounceIsSealedWithThePersonalKey() async throws {
        let h = await readyHarness()
        let result = await h.engine.announce(uid: H.ownUid, displayName: "Me")
        guard case .sent = result else { return XCTFail("expected sent, got \(result)") }
        let personal = await h.written(openedWith: H.ownKey)
        XCTAssertEqual(personal.count, 1)
        guard case .rosterAnnounce(let body)? = personal.first?.opened.body else { return XCTFail("not an announce") }
        XCTAssertEqual(body.uid, H.ownUid)
        XCTAssertEqual(body.nodeNum, H.me)
        let asCrew = await h.written(openedWith: H.crewKey)
        XCTAssertTrue(asCrew.isEmpty, "a crew key never opens it")
        // The audience table: a crew key may not carry an announce, a personal key may.
        XCTAssertFalse(Audience.allows(.crew, body: .rosterAnnounce(body)))
        XCTAssertTrue(Audience.allows(.personal, body: .rosterAnnounce(body)))
        let sent = await h.sender.sent
        XCTAssertEqual(sent.first?.wantAck, false)
        XCTAssertEqual(sent.first?.to, MeshKit.broadcastNode)
        await h.engine.stop()
    }

    func testAnnounceWithoutAPersonalKeyIsGated() async throws {
        let h = await readyHarness(keyring: H.keyring(ownKey: false))
        let result = await h.engine.announce(uid: H.ownUid, displayName: "Me")
        XCTAssertEqual(result, .gated(.notConfiguredForCrew))
        let writes = await h.writeCount()
        XCTAssertEqual(writes, 0)
        await h.engine.stop()
    }

    /// A uid that breaks the `u` rules of 8.1 is a caller error before Seal; the boundary values pass.
    func testAnnounceRejectsUidsBreakingTheURules() async throws {
        let h = await readyHarness()
        for bad in ["a\u{0}b", "line\nbreak", "tab\there", "del\u{7F}", "", String(repeating: "u", count: 65)] {
            let result = await h.engine.announce(uid: bad, displayName: "Me")
            guard case .invalid = result else { XCTFail("expected invalid for \(bad.debugDescription), got \(result)"); continue }
        }
        let none = await h.writeCount()
        XCTAssertEqual(none, 0)
        for good in ["u", String(repeating: "u", count: 64), "ünï-😀"] {
            let result = await h.engine.announce(uid: good, displayName: "Me")
            guard case .sent = result else { XCTFail("expected sent for \(good), got \(result)"); continue }
        }
        await h.engine.stop()
    }

    /// P32: the engine has no stranger rule: an authentic envelope from a node never heard before draws no
    /// announce, however long it waits.
    func testP32NoStrangerAnnounceInTheEngine() async throws {
        let h = await readyHarness()
        await h.engine.handleInbound(try h.packet(key: H.pKey, body: h.eventBody(), id: 0x91))
        await h.quiet()
        await h.advance(60_000)
        let personal = await h.written(openedWith: H.ownKey)
        XCTAssertTrue(personal.isEmpty)
        let writes = await h.writeCount()
        XCTAssertEqual(writes, 0)
        await h.engine.stop()
    }
}
