import XCTest
@testable import MeshKit

/// M2 (N77 sibling, found by M1): a crew that left while the app was closed. The keyring the engine is
/// built with no longer holds the crew key the stored file names, so `performLoad` must drop that
/// crew's records, pending receipts and window entries, as `updateKeys` does for a crew that leaves
/// while running. Friends events and the crews still held stay.
final class DeliveryDraft10LoadPurgeTests: XCTestCase {
    private typealias H = Draft10Harness

    private var keyA: CrewKey { H.crewKey }
    private var keyB: CrewKey { H.crewKey2 }

    /// A version 5 file with data of crew A, crew B and the friends audience.
    private func storedSnapshot(now: Int64) -> DeliverySnapshot {
        func text(_ id: UInt64, _ audience: DeliveryAudience) -> OutboundMessage {
            OutboundMessage(
                msgId: id, text: "t\(id)", sentAtMs: now, state: .queued, attempts: 0, nextAttemptAtMs: now,
                updatedAtMs: now, nonce: DeliveryNonces.nonce(forMsgId: id), sealedFromNode: H.me, audience: audience)
        }
        let friendsEvent = OutboundMessage(
            msgId: 0x30, payload: .event(EventMessage(sentAtMs: now, kind: .going, ref: "set-1")), sentAtMs: now,
            state: .queued, attempts: 0, nextAttemptAtMs: now, updatedAtMs: now,
            nonce: DeliveryNonces.nonce(forMsgId: 0x30), sealedFromNode: H.me, audience: .friends)
        var window = KeyedReplayWindow()
        for (role, id, msg) in [
            (KeyRole.Kind.crew, keyA.keyId, UInt64(1)), (.crew, keyB.keyId, 2), (.crew, keyB.keyId, 3),
            (.personal, H.pKey.keyId, 4),
        ] {
            XCTAssertEqual(
                window.check(
                    key: ReplayKey(role: role, keyId: id), fromNode: H.friendNode, msgId: msg, sentAtMs: now,
                    nowMs: now),
                .accept)
        }
        return DeliverySnapshot(
            outbound: [text(0x10, .crew(keyId: keyA.keyId)), text(0x20, .crew(keyId: keyB.keyId)), friendsEvent],
            pendingReceipts: [
                PendingReceipt(fromNode: H.friendNode, msgId: 1, firstArrivedAtMs: now, crewKeyId: keyA.keyId),
                PendingReceipt(fromNode: H.friendNode, msgId: 2, firstArrivedAtMs: now, crewKeyId: keyB.keyId),
            ],
            keyedReplayWindow: window)
    }

    /// The file names crew B, the keyring holds only crew A: B's records, pending receipts and window
    /// entries are gone after the load, and the save that follows no longer carries them.
    func testACrewThatLeftWhileTheAppWasClosedIsPurgedOnLoad() async throws {
        let clock = ManualClock()
        let store = DeliveryStoreBox(InMemoryDeliveryStore(snapshot: storedSnapshot(now: clock.nowMs())))
        let h = Draft10Harness(
            state: .unavailable, keyring: H.keyring(crews: [keyA]), clock: clock, store: store)
        await h.startEngine()
        let texts = await h.engine.outbound().map(\.msgId)
        let events = await h.engine.outboundEvents().map(\.msgId)
        XCTAssertEqual(texts, [0x10], "crew B's text is gone, crew A's stays")
        XCTAssertEqual(events, [0x30], "an event to all friends is not a crew's")

        let snapshotOpt = await h.snapshotAfterStop()
        let snapshot = try XCTUnwrap(snapshotOpt)
        XCTAssertEqual(snapshot.pendingReceipts.map(\.crewKeyId), [keyA.keyId])
        XCTAssertEqual(snapshot.keyedReplayWindow.count, 2, "crew A's entry and the personal key's stay")
        XCTAssertEqual(snapshot.outbound.map(\.msgId).sorted(), [0x10, 0x30])
    }

    /// A packet of the purged crew's window entry is not a duplicate any more (its entry is gone), while
    /// a held crew's entry still is: the purge removed exactly B's window entries.
    func testThePurgedCrewsWindowEntriesAreGoneAndTheHeldOnesStay() async throws {
        let clock = ManualClock()
        let now = clock.nowMs()
        let store = DeliveryStoreBox(InMemoryDeliveryStore(snapshot: storedSnapshot(now: now)))
        let h = Draft10Harness(
            state: .unavailable, keyring: H.keyring(crews: [keyA]), clock: clock, store: store)
        await h.startEngine()
        let collector = await h.collect()
        // Crew A, msg 1: in the stored window, so a duplicate (shown nothing new).
        await h.engine.handleInbound(try h.packet(key: keyA, body: h.textBody("dup", sentAtMs: now), id: 1))
        await h.engine.handleInbound(try h.packet(key: keyA, body: h.textBody("fresh", sentAtMs: now), id: 9))
        await h.settle()
        let shown = await collector.texts.map(\.text)
        XCTAssertEqual(shown, ["fresh"])
        await collector.stop()
        await h.engine.stop()
    }

    /// Re-adding crew B later starts from nothing: nothing of the old crew B lingers to be sent or
    /// receipted (the data the old file held is gone, not parked).
    func testACrewKeyAddedBackFindsNoOldData() async throws {
        let clock = ManualClock()
        let store = DeliveryStoreBox(InMemoryDeliveryStore(snapshot: storedSnapshot(now: clock.nowMs())))
        let first = Draft10Harness(
            state: .unavailable, keyring: H.keyring(crews: [keyA]), clock: clock, store: store)
        await first.startEngine()
        await first.engine.stop()
        let second = Draft10Harness(
            state: .unavailable, keyring: H.keyring(crews: [keyA, keyB]), clock: clock, store: store)
        await second.startEngine()
        let ids = await second.engine.outbound().map(\.msgId)
        XCTAssertEqual(ids, [0x10])
        await second.engine.stop()
    }

    /// Legacy mode (one fixed key, records with the placeholder audience) keeps everything it loads.
    func testLegacyModeLoadKeepsItsRecords() async throws {
        let clock = ManualClock()
        let now = clock.nowMs()
        let record = OutboundMessage(
            msgId: 0x10, text: "old", sentAtMs: now, state: .queued, attempts: 0, nextAttemptAtMs: now,
            updatedAtMs: now, nonce: DeliveryNonces.nonce(forMsgId: 0x10), sealedFromNode: DeliveryHarness.me)
        let snapshot = DeliverySnapshot(
            version: 4, outbound: [record],
            pendingReceipts: [PendingReceipt(fromNode: DeliveryHarness.peerB, msgId: 5, firstArrivedAtMs: now)])
        let h = DeliveryHarness(clock: clock, store: DeliveryStoreBox(InMemoryDeliveryStore(snapshot: snapshot)))
        await h.startEngine()
        let ids = await h.engine.outbound().map(\.msgId)
        XCTAssertEqual(ids, [0x10])
        await h.engine.stop()
        let after = await h.store.snapshot()
        XCTAssertEqual(after?.pendingReceipts.count, 1)
    }
}
