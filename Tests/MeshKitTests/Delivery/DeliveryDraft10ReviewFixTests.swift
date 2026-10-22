import Foundation
import XCTest
@testable import MeshKit

/// Regression tests for the D2 exit review (docs/design-d2-exit-review-findings.md), delivery part:
/// findings 1, 4, 5, 8 and the two judgment calls E2 (re-receipt flag) and E3 (friends event writes).
final class DeliveryDraft10ReviewFixTests: XCTestCase {
    private typealias H = Draft10Harness

    private var keyA: CrewKey { H.crewKey }

    private func tempURL() throws -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("meshkit-reviewfix-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir.appendingPathComponent("delivery.json")
    }

    // MARK: Finding 1

    /// The legacy (Draft 9) engine saves placeholder data (audience `.crew(0)`, pending key id 0). The file
    /// it writes must still be migrated when a Draft 10 engine loads it with the legacy crew key id, or the
    /// load purge would treat key id 0 as a departed crew and drop the whole queue.
    func testAFileWrittenByTheLegacyEngineIsMigratedWhenADraft10EngineLoadsIt() async throws {
        let url = try tempURL()
        let legacy = DeliveryHarness(
            state: .unavailable, store: DeliveryStoreBox(file: FileDeliveryStore(url: url)), key: keyA)
        await legacy.startEngine()
        let queued = try await legacy.engine.send(text: "bump then switch")
        await legacy.engine.stop()

        let h = Draft10Harness(
            keyring: H.keyring(crews: [keyA]), store: DeliveryStoreBox(file: FileDeliveryStore(url: url)),
            legacyCrewKeyId: keyA.keyId)
        await h.startEngine()
        let outbound = await h.engine.outbound()
        XCTAssertEqual(outbound.map(\.msgId), [queued.msgId], "the queued text survives the switch")
        XCTAssertEqual(outbound.first?.audience, .crew(keyId: keyA.keyId))
        await h.quiet()
        let written = await h.written(openedWith: keyA)
        XCTAssertEqual(written.count, 1, "and it is retried under the crew key")
        await h.engine.stop()
    }

    /// A genuine Draft 10 version 5 file is not migrated again: a friends event and another crew's
    /// text keep their audience when the engine restarts with a legacy crew key id given.
    func testAGenuineDraft10FileIsNotMigratedAgain() async throws {
        let url = try tempURL()
        let first = Draft10Harness(
            state: .unavailable, keyring: H.keyring(crews: [keyA, H.crewKey2]),
            store: DeliveryStoreBox(file: FileDeliveryStore(url: url)), legacyCrewKeyId: keyA.keyId)
        await first.startEngine()
        let friends = try await first.engine.send(event: .going, ref: "set-1", audience: .friends)
        await first.engine.stop()
        let raw = try JSONDecoder().decode(DeliverySnapshot.self, from: Data(contentsOf: url))
        XCTAssertEqual(raw.version, DeliverySnapshot.currentVersion)

        let second = Draft10Harness(
            state: .unavailable, keyring: H.keyring(crews: [keyA, H.crewKey2]),
            store: DeliveryStoreBox(file: FileDeliveryStore(url: url)), legacyCrewKeyId: keyA.keyId)
        await second.startEngine()
        let events = await second.engine.outboundEvents()
        XCTAssertEqual(events.map(\.msgId), [friends.msgId])
        XCTAssertEqual(events.first?.audience, .friends)
        await second.engine.stop()
    }

    // MARK: Finding 4

    /// A friends event (personal key) gets no read entry under any crew key (spec 11, Draft 10): `markRead`
    /// on its pair is refused with and without a crew key named, and nothing is ever written.
    func testMarkReadOnAFriendsEventIsRefusedUnderAnyCrewKey() async throws {
        let h = Draft10Harness(keyring: H.keyring(crews: [keyA]))
        await h.startEngine()
        let now = h.clock.nowMs()
        await h.engine.handleInbound(try h.packet(key: H.pKey, body: h.eventBody(ref: "set-9"), id: 0x72))
        for crew in [nil, keyA.keyId] as [UInt32?] {
            let outcome = await h.engine.markReadOutcome(
                fromNode: H.friendNode, msgId: 0x72, receivedAtMs: now, now: now, crewKeyId: crew)
            XCTAssertEqual(outcome, .notSent, "crew key \(String(describing: crew))")
        }
        await h.advance(60_000)
        let writes = await h.writeCount()
        XCTAssertEqual(writes, 0, "no read entry, no receipt")
        await h.engine.stop()
    }

    // MARK: Finding 5

    /// A client with crew keys only queues receipts but does not retry the gate every 5 s (13.5): no
    /// gate query while it has no own key, and the receipt goes once the own key arrives.
    func testACrewKeysOnlyClientDoesNotPollTheGateForReceipts() async throws {
        let h = Draft10Harness(keyring: H.keyring(ownKey: false, crews: [keyA]))
        await h.sender.setGate(.notConfiguredForCrew)
        await h.startEngine()
        await h.engine.handleInbound(try h.packet(key: keyA, body: h.textBody("hello"), id: 0x11))
        await h.advance(120_000)
        let queries = await h.sender.refusalQueries
        XCTAssertEqual(queries, 0, "no gate query while there is no own key")
        let pending = await h.store.snapshot()
        XCTAssertEqual(pending?.pendingReceipts.count, 1, "the receipt is still owed")

        await h.sender.setGate(nil)
        await h.engine.updateKeys(keyring: H.keyring(crews: [keyA]), registry: H.registry)
        await h.advance(10_000)
        _ = await eventually { await h.sender.sent.count >= 1 }
        let sent = await h.sentReceipts(openedWith: keyA)
        XCTAssertEqual(sent.flatMap(\.receipts), [Receipt(fromNode: H.friendNode, msgId: 0x11)])
        await h.engine.stop()
    }

    // MARK: Finding 8

    /// `.memberHeard` is crew presence: an envelope opened under a personal key (a friends event or an
    /// announce) does not emit it, one under a crew key does.
    func testMemberHeardIsEmittedOnlyForCrewKeyEnvelopes() async throws {
        let h = Draft10Harness(keyring: H.keyring(crews: [keyA]))
        await h.startEngine()
        let collector = await h.collect()
        await h.engine.handleInbound(try h.packet(key: H.pKey, body: h.eventBody(ref: "set-1"), id: 0x21))
        let announce = EnvelopeBody.rosterAnnounce(RosterAnnounce(
            sentAtMs: h.clock.nowMs(), uid: H.pUid, displayName: "P", nodeNum: H.friendNode))
        await h.engine.handleInbound(try h.packet(key: H.pKey, body: announce, id: 0x22))
        var ok = await eventually { await collector.incomingEvents.count == 1 }
        XCTAssertTrue(ok)
        await h.settle()
        var heard = await collector.memberHeard
        XCTAssertEqual(heard.count, 0, "friends traffic is not crew presence")

        await h.engine.handleInbound(try h.packet(key: keyA, body: h.textBody("crew"), id: 0x23))
        ok = await eventually { await collector.texts.count == 1 }
        XCTAssertTrue(ok)
        heard = await collector.memberHeard
        XCTAssertEqual(heard.count, 1)
        await collector.stop()
        await h.engine.stop()
    }

    // MARK: E2

    /// A pending re-receipt is never suppressed (spec 11), also after a restart: the flag is part of the
    /// stored entry. Both ways it gets there: a duplicate that finds the first receipt still pending, and a
    /// duplicate that queues a new entry after the first went out.
    func testAPendingReReceiptIsNotSuppressedAfterARestart() async throws {
        for firstReceiptWentOut in [false, true] {
            let h = Draft10Harness(keyring: H.keyring(crews: [keyA]))
            await h.startEngine()
            let text = try h.packet(key: keyA, body: h.textBody("dup"), id: 0x31)
            await h.engine.handleInbound(text)
            if firstReceiptWentOut {
                await h.advance(15_000)
                let sent = await h.sentReceipts(openedWith: keyA)
                XCTAssertEqual(sent.count, 1)
            }
            await h.engine.handleInbound(text)
            let before = await h.snapshotAfterStop()
            XCTAssertEqual(before?.pendingReceipts.count, 1, "re-receipt owed (went out first: \(firstReceiptWentOut))")

            let second = DeliveryFakeSender(state: .ready(myNodeNum: H.me))
            let engine = await h.restart(sender: second)
            await engine.setReceiptSuppression { holder, of in holder == H.pUid && of == H.qUid }
            await engine.start()
            // Q's receipts envelope lists the pair; the host knows P holds Q's key: a first receipt would go.
            await engine.handleInbound(try h.packet(
                from: H.friend2Node, uid: H.qUid, key: keyA,
                body: .receipts(ReceiptBatch(
                    sentAtMs: h.clock.nowMs(), receipts: [Receipt(fromNode: H.friendNode, msgId: 0x31)])),
                id: 0x32))
            let after = await h.snapshotAfterStop()
            XCTAssertEqual(
                after?.pendingReceipts.map(\.msgId), [0x31],
                "the re-receipt survives suppression (went out first: \(firstReceiptWentOut))")
        }
    }

    /// The flag is an optional stored field: a file from before it decodes as false, and a set flag
    /// survives a save and load.
    func testTheReReceiptFlagIsOptionalAndRoundTrips() throws {
        let old = #"{"fromNode":1,"msgId":2,"firstArrivedAtMs":3,"lastArrivedAtMs":3,"crewKeyId":7}"#
        let decoded = try JSONDecoder().decode(PendingReceipt.self, from: Data(old.utf8))
        XCTAssertFalse(decoded.reReceipt)
        var flagged = decoded
        flagged.reReceipt = true
        let again = try JSONDecoder().decode(PendingReceipt.self, from: JSONEncoder().encode(flagged))
        XCTAssertTrue(again.reReceipt)
    }

    /// The legacy engine writes version 4 (finding 1), the Draft 10 engine version 5.
    func testTheLegacyEngineWritesVersion4AndTheDraft10EngineVersion5() async throws {
        let legacy = DeliveryHarness(state: .unavailable, key: keyA)
        await legacy.startEngine()
        _ = try await legacy.engine.send(text: "x")
        await legacy.engine.stop()
        let legacySnapshot = await legacy.store.snapshot()
        XCTAssertEqual(legacySnapshot?.version, 4)

        let h = Draft10Harness(state: .unavailable, keyring: H.keyring(crews: [keyA]))
        await h.startEngine()
        _ = try await h.engine.send(text: "x")
        let snapshot = await h.snapshotAfterStop()
        XCTAssertEqual(snapshot?.version, DeliverySnapshot.currentVersion)
    }

    // MARK: E3

    /// A friends event is written twice (spec 11, Draft 10 "writes twice") whatever the runtime attempt
    /// cap; the cap still lowers crew traffic.
    func testAFriendsEventKeepsBothWritesUnderARuntimeCapOfOne() async throws {
        let h = Draft10Harness(keyring: H.keyring(crews: [keyA]))
        await h.startEngine()
        await h.engine.setRetryLimits(DeliveryRetryLimits(maxAttempts: 1))
        let m = try await h.engine.send(event: .going, ref: "set-1", audience: .friends)
        await h.quiet()
        await h.handed(100)
        await h.advance(40_000)
        let writes = await h.written(openedWith: H.ownKey)
        XCTAssertEqual(writes.count, 2)
        await h.handed(101)
        let record = await h.record(m.msgId)
        XCTAssertEqual(record?.state, .sent)
        await h.engine.stop()
    }

    // MARK: Review R2/R3: the keys tag

    private actor TaggedCollector {
        private(set) var items: [(crewEpoch: Int, update: DeliveryUpdate)] = []
        func add(_ item: (crewEpoch: Int, update: DeliveryUpdate)) { items.append(item) }
        var textTags: [Int] {
            items.compactMap { if case .record(.incomingText) = $0.update { return $0.crewEpoch } else { return nil } }
        }
    }

    /// The client owns the tag: an update carries the tag current when the engine emitted it, set at init
    /// and replaced synchronously by `updateKeys(..., crewEpoch:)`. The public overload keeps the tag.
    func testTaggedUpdatesCarryTheCrewEpochOfTheKeysThatEmittedThem() async throws {
        let h = Draft10Harness(keyring: H.keyring(crews: [keyA]))
        await h.startEngine()
        let collector = TaggedCollector()
        let stream = await h.engine.taggedUpdates()
        let task = Task { for await item in stream { await collector.add(item) } }
        await h.engine.handleInbound(try h.packet(key: keyA, body: h.textBody("one"), id: 0x41))
        var ok = await eventually { await collector.textTags.count == 1 }
        XCTAssertTrue(ok)
        await h.engine.updateKeys(keyring: H.keyring(crews: [keyA]), registry: H.registry, crewEpoch: 7)
        await h.engine.handleInbound(try h.packet(key: keyA, body: h.textBody("two"), id: 0x42))
        ok = await eventually { await collector.textTags.count == 2 }
        XCTAssertTrue(ok)
        await h.engine.updateKeys(keyring: H.keyring(crews: [keyA]), registry: H.registry)
        await h.engine.handleInbound(try h.packet(key: keyA, body: h.textBody("three"), id: 0x43))
        ok = await eventually { await collector.textTags.count == 3 }
        XCTAssertTrue(ok)
        let tags = await collector.textTags
        XCTAssertEqual(tags, [0, 7, 7])
        task.cancel()
        await h.engine.stop()
    }

    /// The init parameter is the first tag.
    func testTheInitTagIsTheFirstTag() async throws {
        let engine = DeliveryEngine(
            keyring: H.keyring(crews: [keyA]), registry: H.registry, sender: DeliveryFakeSender(state: .unavailable),
            store: InMemoryDeliveryStore(), clock: ManualClock(), crewEpoch: 5)
        await engine.start()
        let stream = await engine.taggedUpdates()
        let task = Task { () -> Int? in
            for await item in stream {
                if case .record(.outbound) = item.update { return item.crewEpoch }
            }
            return nil
        }
        _ = try await engine.send(text: "x")
        let tag = await task.value
        XCTAssertEqual(tag, 5)
        await engine.stop()
    }
}
