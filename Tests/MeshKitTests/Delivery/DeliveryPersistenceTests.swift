import XCTest
@testable import MeshKit

final class DeliveryPersistenceTests: XCTestCase {
    private let id1 = DeliveryNonces.msgId(1)
    private let peerB = DeliveryHarness.peerB
    private func textId(_ n: Int) -> UInt64 { 0x2200_0000_0000_0000 + UInt64(n) }

    // MARK: Engine resume

    func testRestartResumesMidRetryWithSameMsgIdAndBytes() async throws {
        let h = DeliveryHarness(state: .ready(myNodeNum: DeliveryHarness.me))
        await h.startEngine()
        let m = try await h.engine.send(text: "survive the kill")
        let first = await h.waitSent(1)
        XCTAssertTrue(first)
        let t0 = h.clock.nowMs()
        let firstPayload = await h.sender.sent[0].payload
        await h.parked()
        await h.advance(10_000)

        // App killed and relaunched with a new sender and engine on the same store.
        let sender2 = DeliveryFakeSender(state: .ready(myNodeNum: DeliveryHarness.me))
        let engine2 = await h.restart(sender: sender2)
        await engine2.start()
        let resumed = await engine2.message(msgId: m.msgId)
        XCTAssertEqual(resumed?.attempts, 1)
        XCTAssertEqual(resumed?.nextAttemptAtMs, t0 + 20_000)
        XCTAssertEqual(resumed?.sealedFromNode, DeliveryHarness.me)
        await h.settle()
        let early = await sender2.sent.count
        XCTAssertEqual(early, 0)

        await h.parked()
        await h.advance(10_000)
        let ok = await eventually { await sender2.sent.count == 1 }
        XCTAssertTrue(ok)
        let secondPayload = await sender2.sent[0].payload
        XCTAssertEqual(secondPayload, firstPayload)
        let rec = await engine2.message(msgId: m.msgId)
        XCTAssertEqual(rec?.attempts, 2)
        await engine2.stop()
    }

    func testMessageQueuedOfflineIsSentAfterRestartAndReady() async throws {
        let h = DeliveryHarness()
        await h.startEngine()
        let m = try await h.engine.send(text: "typed in a tunnel")
        // Killed without a graceful stop: the persisted-first record is all there is.
        let sender2 = DeliveryFakeSender(state: .unavailable)
        let engine2 = h.makeEngine(sender: sender2)
        await engine2.start()
        let loaded = await engine2.outbound()
        XCTAssertEqual(loaded.map(\.msgId), [m.msgId])
        await sender2.setState(.ready(myNodeNum: h.me))
        let ok = await eventually { await sender2.sent.count == 1 }
        XCTAssertTrue(ok)
        let packet = await sender2.sent[0]
        XCTAssertEqual(try h.open(packet).msgId, m.msgId)
        await engine2.stop()
        await h.engine.stop()
    }

    func testPendingReceiptsSurviveRestart() async throws {
        let h = DeliveryHarness(state: .ready(myNodeNum: DeliveryHarness.me))
        await h.startEngine()
        await h.engine.handleInbound(try h.textPacket(from: peerB, text: "hi", id: textId(1)))
        let sender2 = DeliveryFakeSender(state: .ready(myNodeNum: DeliveryHarness.me))
        let engine2 = await h.restart(sender: sender2)
        await engine2.start()
        await h.parked()
        await h.advance(3_000)
        let ok = await eventually { await sender2.sent.count == 1 }
        XCTAssertTrue(ok)
        await engine2.stop()
    }

    func testReplayWindowPersistsSoReplayedPacketIsADuplicate() async throws {
        let h = DeliveryHarness(state: .ready(myNodeNum: DeliveryHarness.me))
        await h.startEngine()
        let packet = try h.textPacket(from: peerB, text: "once only", id: textId(1))
        await h.engine.handleInbound(packet)
        let sender2 = DeliveryFakeSender(state: .ready(myNodeNum: DeliveryHarness.me))
        let engine2 = await h.restart(sender: sender2)   // stop() commits the window
        await engine2.start()
        let stream = await engine2.updates()
        let collector = DeliveryCollector()
        await collector.attach(stream)
        await engine2.handleInbound(packet)
        await h.settle()
        let texts = await collector.texts
        XCTAssertTrue(texts.isEmpty, "replayed packet must not surface again")
        await engine2.stop()
    }

    func testEveryAcceptedEnvelopeIsInTheWindowOnDiskAtOnce() async throws {
        let h = DeliveryHarness(state: .ready(myNodeNum: DeliveryHarness.me))
        await h.startEngine()
        await h.engine.handleInbound(try h.rosterPacket(from: peerB))
        let afterRoster = await h.store.snapshot()
        XCTAssertEqual(afterRoster?.replayWindow.count, 1)
        await h.engine.handleInbound(try h.receiptsPacket(from: peerB, [Receipt(fromNode: 1, msgId: 2)]))
        let afterReceipts = await h.store.snapshot()
        XCTAssertEqual(afterReceipts?.replayWindow.count, 2)
        await h.engine.handleInbound(try h.textPacket(from: peerB, text: "hi", id: textId(1)))
        let afterText = await h.store.snapshot()
        XCTAssertEqual(afterText?.replayWindow.count, 3)
        await h.engine.stop()
    }

    /// Killed without `stop()`: a replay after relaunch must still be a duplicate.
    func testReplayWindowSurvivesAKillWithoutStop() async throws {
        let h = DeliveryHarness(state: .ready(myNodeNum: DeliveryHarness.me))
        await h.startEngine()
        let packet = try h.textPacket(from: peerB, text: "once only", id: textId(1))
        await h.engine.handleInbound(packet)
        let sender2 = DeliveryFakeSender(state: .ready(myNodeNum: DeliveryHarness.me))
        let engine2 = h.makeEngine(sender: sender2)
        await engine2.start()
        let collector = DeliveryCollector()
        await collector.attach(await engine2.updates())
        await engine2.handleInbound(packet)
        await h.settle()
        let texts = await collector.texts
        XCTAssertTrue(texts.isEmpty, "replayed packet must not surface again")
        await engine2.stop()
        await h.engine.stop()
    }

    // MARK: Store failures

    func testFailedSaveWhenQueuingThrowsAndNeverSends() async throws {
        let flaky = DeliveryFlakyStore()
        await flaky.setSavesFail(true)
        let h = DeliveryHarness(state: .ready(myNodeNum: DeliveryHarness.me), store: DeliveryStoreBox(custom: flaky))
        await h.startEngine()
        let collector = await h.collect()
        do {
            _ = try await h.engine.send(text: "not saved")
            XCTFail("send must throw when the text cannot be saved")
        } catch let error as DeliveryError {
            XCTAssertEqual(error, .storageFailed)
        }
        await h.settle()
        let sent = await h.sender.sent.count
        XCTAssertEqual(sent, 0)
        let records = await h.engine.outbound()
        XCTAssertEqual(records.map(\.state), [.failed])
        XCTAssertEqual(records.first?.failure, .storageFailed)
        let states = await collector.outboundStates
        XCTAssertEqual(states, [.queued, .failed])
        await h.engine.stop()
    }

    /// The attempt loop runs while `send` waits for the first save. If that save
    /// fails, `send` throws `storageFailed`, so the text must never go out, even when
    /// the loop's own later save succeeds.
    func testATextWhoseFirstSaveFailedIsNeverSentWhenTheStoreRecovers() async throws {
        let gate = DeliveryGatedStore()
        let h = DeliveryHarness(state: .ready(myNodeNum: DeliveryHarness.me), store: DeliveryStoreBox(custom: gate))
        await h.startEngine()
        await h.settle()
        await gate.close()
        let engine: DeliveryEngine = h.engine
        let sending = Task { try await engine.send(text: "unsaved") }
        let blocked = await eventually { await gate.waiting == 1 }
        XCTAssertTrue(blocked)
        // Wake the attempt loop while the record is in the table but not on disk.
        await h.sender.setState(.ready(myNodeNum: DeliveryHarness.me))
        await h.settle()
        let early = await h.record(DeliveryNonces.msgId(1))
        XCTAssertEqual(early?.attempts, 0, "no attempt before the text is on disk")
        await gate.open(failing: true)
        let result = await sending.result
        XCTAssertThrowsError(try result.get()) { XCTAssertEqual($0 as? DeliveryError, .storageFailed) }
        await h.settle()
        await h.advance(13 * 3_600_000)
        await h.settle()
        let sent = await h.sender.sent.count
        XCTAssertEqual(sent, 0)
        let records = await h.engine.outbound()
        XCTAssertEqual(records.map(\.state), [.failed])
        XCTAssertEqual(records.first?.failure, .storageFailed)
        XCTAssertEqual(records.first?.attempts, 0)
        let saved = await h.store.snapshot()?.outbound.map(\.state)
        XCTAssertEqual(saved, [.failed], "the failure is saved once the store works again")
        await h.engine.stop()
    }

    /// `sealedFromNode` must be on disk before the nonce leaves the phone.
    func testNothingIsSentUntilTheSealedNodeIsOnDisk() async throws {
        let flaky = DeliveryFlakyStore()
        let h = DeliveryHarness(state: .unavailable, store: DeliveryStoreBox(custom: flaky))
        await h.startEngine()
        let m = try await h.engine.send(text: "seal me")
        await flaky.setSavesFail(true)
        await h.sender.setState(.ready(myNodeNum: DeliveryHarness.me))
        await h.settle()
        let early = await h.sender.sent.count
        XCTAssertEqual(early, 0, "a packet went out although its seal was not saved")
        // `settle()` can return before the engine refunds the attempt after the failed save.
        let refunded = await eventually { await h.record(m.msgId)?.attempts == 0 }
        XCTAssertTrue(refunded)

        let checked = DeliveryBox<Bool?>(nil)
        await h.sender.setOnSend { _ in
            Task { checked.value = await flaky.snapshot?.outbound.first?.sealedFromNode == DeliveryHarness.me }
        }
        await flaky.setSavesFail(false)
        await h.parked()
        await h.advance(5_000)
        let sent = await h.waitSent(1)
        XCTAssertTrue(sent)
        let onDisk = await eventually { checked.value != nil }
        XCTAssertTrue(onDisk)
        XCTAssertEqual(checked.value, true)
        await h.engine.stop()
    }

    func testUnreadableStoreIsNeverOverwrittenAndTheLoadIsRetried() async throws {
        let clock = ManualClock()
        let queued = OutboundMessage(
            msgId: 77, text: "from before", sentAtMs: clock.nowMs(), nextAttemptAtMs: clock.nowMs(),
            nonce: DeliveryNonces.nonce(forMsgId: 77))
        let flaky = DeliveryFlakyStore(snapshot: DeliverySnapshot(outbound: [queued]), loadsFail: true)
        let h = DeliveryHarness(state: .unavailable, clock: clock, store: DeliveryStoreBox(custom: flaky))
        await h.startEngine()
        // The attempt loop's own failed load parks it for the retry; until it is parked, a call below
        // could share that load and the failed loads would not count one per call.
        await h.parked(at: clock.nowMs() + h.config.sendErrorRetryDelayMs)
        let collector = await h.collect()
        do {
            _ = try await h.engine.send(text: "while unreadable")
            XCTFail("send must throw while the store cannot be read")
        } catch let error as DeliveryError {
            XCTAssertEqual(error, .storageFailed)
        }
        await h.engine.handleInbound(try h.textPacket(from: peerB, text: "hi", id: textId(1)))
        let dropped = await eventually { await collector.dropReasons == ["storageFailed"] }
        XCTAssertTrue(dropped)
        let saves = await flaky.saveCount
        XCTAssertEqual(saves, 0, "an unread snapshot was overwritten")

        let failedLoads = await flaky.failedLoads
        XCTAssertGreaterThanOrEqual(failedLoads, 3)

        // The attempt loop retries the load and the old queue comes back intact.
        await flaky.setLoadsFail(false)
        await h.parked()
        await h.advance(5_000)
        let loaded = await eventually { await h.engine.message(msgId: 77) != nil }
        XCTAssertTrue(loaded)
        _ = try await h.engine.send(text: "after recovery")
        let snap = await flaky.snapshot
        XCTAssertEqual(snap?.outbound.map(\.text), ["from before", "after recovery"])
        await h.engine.stop()
    }

    /// A failed load is retried on the next call, also by a caller that comes after the
    /// load finished but before the caller that started it resumed on the actor.
    func testACallAfterAFailedLoadReadsTheStoreAgain() async throws {
        let clock = ManualClock()
        let flaky = DeliveryFlakyStore(loadsFail: true)
        let h = DeliveryHarness(state: .unavailable, clock: clock, store: DeliveryStoreBox(custom: flaky))
        // A background attempt loop resumes on the actor after the high-priority caller below,
        // which opens the window between the load finishing and its starter clearing it. That
        // order is the runtime's (priority-ordered actor queues), not an API promise: if it
        // changes, the old bug goes undetected here, while the fixed code passes either way.
        await Task(priority: .background) { await h.startEngine() }.value
        let collector = await h.collect()
        let packet = try h.textPacket(from: peerB, text: "hi", id: textId(1))
        await h.parked()
        // The attempt loop's retry starts a load and holds it in the store.
        await flaky.holdLoads()
        addTeardownBlock { await flaky.releaseLoads() }
        await h.advance(h.config.sendErrorRetryDelayMs)
        let held = await eventually { await flaky.waitingLoads == 1 }
        XCTAssertTrue(held)
        let engine: DeliveryEngine = h.engine
        let joining = DeliveryBox(false)
        let sending = Task(priority: .high) {
            await engine.sendThenHandleInbound(text: "joins the load", packet: packet, entered: joining)
        }
        // From the flag to joining the held load the actor job never suspends.
        let joined = await eventually { joining.value }
        XCTAssertTrue(joined)
        let before = await flaky.failedLoads
        await flaky.releaseLoads()
        let result = await sending.value
        XCTAssertThrowsError(try result.get()) { XCTAssertEqual($0 as? DeliveryError, .storageFailed) }
        let after = await flaky.failedLoads
        XCTAssertEqual(after - before, 2, "handleInbound got the finished load's result without reading the store")
        let dropped = await eventually { await collector.dropReasons == ["storageFailed"] }
        XCTAssertTrue(dropped)
        await h.engine.stop()
    }

    func testStopPersistsEverything() async throws {
        let h = DeliveryHarness(state: .ready(myNodeNum: DeliveryHarness.me))
        await h.startEngine()
        let m = try await h.engine.send(text: "kept")
        let ok = await h.waitSent(1)
        XCTAssertTrue(ok)
        await h.engine.handleInbound(try h.textPacket(from: peerB, text: "hi", id: textId(1)))
        await h.engine.stop()
        let snap = await h.store.snapshot()
        XCTAssertEqual(snap?.outbound.map(\.msgId), [m.msgId])
        XCTAssertEqual(snap?.outbound.first?.attempts, 1)
        XCTAssertEqual(snap?.pendingReceipts.map(\.msgId), [textId(1)])
        XCTAssertEqual(snap?.replayWindow.count, 1)
    }

    func testEngineWorksWithoutExplicitStartForPersistence() async throws {
        let h = DeliveryHarness()
        // send() before start() loads the store itself and persists.
        let m = try await h.engine.send(text: "early bird")
        let snap = await h.store.snapshot()
        XCTAssertEqual(snap?.outbound.map(\.msgId), [m.msgId])
    }

    // MARK: File store

    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("delivery-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func sampleSnapshot() -> DeliverySnapshot {
        var window = ReplayWindow(capacity: 16)
        _ = window.check(fromNode: 7, msgId: 0xFFFF_FFFF_FFFF_FFFF, sentAtMs: 1_700_000_000_000, nowMs: 1_700_000_000_500)
        _ = window.check(fromNode: 8, msgId: 3, sentAtMs: 1_700_000_000_100, nowMs: 1_700_000_000_500)
        let message = OutboundMessage(
            msgId: 0xFFFF_FFFF_FFFF_FFFF, text: "héllo 🙂", sentAtMs: 1_700_000_000_000,
            state: .heardOnMesh, attempts: 2, nextAttemptAtMs: 1_700_000_040_000, failure: nil,
            deliveredTo: [1, 0xFFFF_FFFE], updatedAtMs: 1_700_000_001_000,
            nonce: Data((0..<12).map(UInt8.init)), sealedFromNode: 0xAAAA_0001, rejectCount: 1)
        let failed = OutboundMessage(
            msgId: 5, text: "x", sentAtMs: 1, state: .failed, attempts: 5, nextAttemptAtMs: nil,
            failure: .noReceipt, updatedAtMs: 2, nonce: Data(repeating: 9, count: 12))
        return DeliverySnapshot(
            outbound: [message, failed],
            pendingReceipts: [PendingReceipt(fromNode: 9, msgId: 0xFFFF_FFFF_FFFF_FFF0, firstArrivedAtMs: 10, lastArrivedAtMs: 20)],
            replayWindow: window)
    }

    func testFileStoreRoundTripsASnapshotExactly() async throws {
        let dir = try tempDir()
        let url = dir.appendingPathComponent("nested/delivery.json")   // parent is created
        let store = FileDeliveryStore(url: url)
        let empty = try await store.load()
        XCTAssertNil(empty)
        let snapshot = sampleSnapshot()
        try await store.save(snapshot)
        let loaded = try await FileDeliveryStore(url: url).load()   // a fresh instance, like a relaunch
        XCTAssertEqual(loaded, snapshot)
        XCTAssertEqual(loaded?.outbound.first?.msgId, 0xFFFF_FFFF_FFFF_FFFF)
    }

    func testEveryFailureReasonRoundTripsThroughTheFileStore() async throws {
        let all: [DeliveryFailure] = [.noReceipt, .expired, .rejectedByNode, .nodeChanged, .storageFailed, .tooLarge, .notCrewChannel]
        XCTAssertEqual(DeliveryFailure.tooLarge.rawValue, "tooLarge")
        let url = try tempDir().appendingPathComponent("delivery.json")
        let records = all.enumerated().map { i, reason in
            OutboundMessage(
                msgId: UInt64(i + 1), text: "t", sentAtMs: 1, state: .failed, failure: reason,
                updatedAtMs: 2, nonce: Data(repeating: UInt8(i), count: 12))
        }
        try await FileDeliveryStore(url: url).save(DeliverySnapshot(outbound: records))
        let loaded = try await FileDeliveryStore(url: url).load()
        XCTAssertEqual(loaded?.outbound.compactMap(\.failure), all)
        XCTAssertTrue(String(decoding: try Data(contentsOf: url), as: UTF8.self).contains("\"tooLarge\""))
    }

    func testFileStoreWritesAtomicallyAndLeavesNoTempFiles() async throws {
        let dir = try tempDir()
        let url = dir.appendingPathComponent("delivery.json")
        let store = FileDeliveryStore(url: url)
        var snapshot = sampleSnapshot()
        for round in 0..<10 {
            snapshot.outbound[0].attempts = round
            try await store.save(snapshot)
            // Every intermediate state on disk is a complete, decodable snapshot.
            let data = try Data(contentsOf: url)
            XCTAssertEqual(try JSONDecoder().decode(DeliverySnapshot.self, from: data).outbound[0].attempts, round)
        }
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertEqual(files, ["delivery.json"])
    }

    func testCorruptFileIsMovedAsideAndTreatedAsEmpty() async throws {
        let dir = try tempDir()
        let url = dir.appendingPathComponent("delivery.json")
        let garbage = Data("{ this is not json".utf8)
        try garbage.write(to: url)
        let clock = ManualClock(startMs: 1_234_567)
        let store = FileDeliveryStore(url: url, clock: clock)

        let loaded = try await store.load()
        XCTAssertNil(loaded)
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        XCTAssertEqual(files, ["delivery.json.corrupt-1234567"])
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent(files[0])), garbage)

        // And the store works again afterwards.
        try await store.save(sampleSnapshot())
        let reloaded = try await store.load()
        XCTAssertEqual(reloaded, sampleSnapshot())
    }

    func testUnknownVersionAndEmptyFileAreAlsoMovedAside() async throws {
        let dir = try tempDir()
        let url = dir.appendingPathComponent("delivery.json")
        var future = sampleSnapshot()
        future.version = 99
        let encoded = try JSONEncoder().encode(future)
        try encoded.write(to: url)
        let store = FileDeliveryStore(url: url, clock: ManualClock(startMs: 1))
        let loaded = try await store.load()
        XCTAssertNil(loaded)
        try Data().write(to: url)
        let store2 = FileDeliveryStore(url: url, clock: ManualClock(startMs: 2))
        let loaded2 = try await store2.load()
        XCTAssertNil(loaded2)
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        XCTAssertEqual(files, ["delivery.json.corrupt-1", "delivery.json.corrupt-2"])
    }

    /// Unreadable is not corrupt (e.g. iOS data protection before first unlock).
    func testUnreadableFileThrowsAndStaysInPlace() async throws {
        let dir = try tempDir()
        let url = dir.appendingPathComponent("delivery.json")
        let store = FileDeliveryStore(url: url, clock: ManualClock(startMs: 1))
        try await store.save(sampleSnapshot())
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path) }
        do {
            _ = try await store.load()
            XCTFail("an unreadable file must throw, not read as empty")
        } catch {}
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertEqual(files, ["delivery.json"])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        let loaded = try await store.load()
        XCTAssertEqual(loaded, sampleSnapshot())
    }

    func testEngineStartsEmptyOnCorruptFileAndKeepsTheBadFile() async throws {
        let dir = try tempDir()
        let url = dir.appendingPathComponent("delivery.json")
        try Data("garbage".utf8).write(to: url)
        let clock = ManualClock()
        let file = FileDeliveryStore(url: url, clock: clock)
        let h = DeliveryHarness(clock: clock, store: DeliveryStoreBox(file: file))
        await h.startEngine()
        let outbound = await h.engine.outbound()
        XCTAssertTrue(outbound.isEmpty)
        let m = try await h.engine.send(text: "fresh start")
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertTrue(names.contains("delivery.json"))
        XCTAssertEqual(names.filter { $0.contains(".corrupt-") }.count, 1)
        let onDisk = try await FileDeliveryStore(url: url).load()
        XCTAssertEqual(onDisk?.outbound.map(\.msgId), [m.msgId])
        await h.engine.stop()
    }

    func testEngineResumesFromAFileStoreAcrossInstances() async throws {
        let dir = try tempDir()
        let url = dir.appendingPathComponent("delivery.json")
        let clock = ManualClock()
        let h = DeliveryHarness(
            state: .ready(myNodeNum: DeliveryHarness.me), clock: clock,
            store: DeliveryStoreBox(file: FileDeliveryStore(url: url)))
        await h.startEngine()
        let m = try await h.engine.send(text: "through the file")
        let ok = await h.waitSent(1)
        XCTAssertTrue(ok)
        await h.engine.stop()

        let h2 = DeliveryHarness(
            state: .ready(myNodeNum: DeliveryHarness.me), clock: clock,
            store: DeliveryStoreBox(file: FileDeliveryStore(url: url)))
        await h2.startEngine()
        let resumed = await h2.engine.message(msgId: m.msgId)
        XCTAssertEqual(resumed?.attempts, 1)
        XCTAssertEqual(resumed?.text, "through the file")
        await h2.engine.stop()
    }

    func testInMemoryStoreCanBeSeeded() async throws {
        let seeded = InMemoryDeliveryStore(snapshot: sampleSnapshot())
        let h = DeliveryHarness(store: DeliveryStoreBox(seeded))
        await h.startEngine()
        // The seeded failed record is long past its retention and is purged at once.
        let purged = await eventually { await h.engine.outbound().map(\.msgId) == [0xFFFF_FFFF_FFFF_FFFF] }
        XCTAssertTrue(purged)
        await h.engine.stop()
    }
}

// MARK: - Two engines talking to each other

final class DeliveryLoopbackTests: XCTestCase {
    private let nodeA: UInt32 = 0xA000_0001
    private let nodeB: UInt32 = 0xB000_0002

    private final class Wire: @unchecked Sendable {
        private let lock = NSLock()
        private var droppedReceipts = 0
        var dropNextReceipts: Int {
            get { lock.lock(); defer { lock.unlock() }; return droppedReceipts }
            set { lock.lock(); defer { lock.unlock() }; droppedReceipts = newValue }
        }

        /// True if this packet should be dropped (a lost receipt on the air). Receipts are the only
        /// packets with slot reserve 0 (P4-11); they carry `want_ack` by default too (P4-18).
        func shouldDrop(_ packet: OutgoingPacket) -> Bool {
            guard packet.slotReserve == 0 else { return false }
            lock.lock(); defer { lock.unlock() }
            if droppedReceipts > 0 { droppedReceipts -= 1; return true }
            return false
        }
    }

    private struct Pair {
        let clock: ManualClock
        let a: DeliveryHarness
        let b: DeliveryHarness
        let wire: Wire
    }

    private func makePair() async -> Pair {
        let clock = ManualClock()
        let a = DeliveryHarness(state: .ready(myNodeNum: nodeA), clock: clock, nonces: DeliveryNonces())
        let b = DeliveryHarness(state: .ready(myNodeNum: nodeB), clock: clock, nonces: DeliveryNonces(repeatFirst: 0))
        let wire = Wire()
        let engineA = a.engine!
        let engineB = b.engine!
        let (from, to) = (nodeA, nodeB)
        await a.sender.setOnSend { packet in
            if wire.shouldDrop(packet) { return }
            Task { await engineB.handleInbound(ReceivedPacket(from: from, payload: packet.payload)) }
        }
        await b.sender.setOnSend { packet in
            if wire.shouldDrop(packet) { return }
            Task { await engineA.handleInbound(ReceivedPacket(from: to, payload: packet.payload)) }
        }
        await a.startEngine()
        await b.startEngine()
        return Pair(clock: clock, a: a, b: b, wire: wire)
    }

    func testTextReceiptDeliveredEndToEnd() async throws {
        let p = await makePair()
        let collector = await p.b.collect()
        let m = try await p.a.engine.send(text: "meet at the stage")
        let got = await eventually { await collector.texts.count == 1 }
        XCTAssertTrue(got)
        let text = await collector.texts[0]
        XCTAssertEqual(text.text, "meet at the stage")
        XCTAssertEqual(text.fromNode, nodeA)
        XCTAssertEqual(text.msgId, m.msgId)

        // B owes a receipt in 3 s; A's own retry timer is the other sleeper.
        await p.a.parked(2)
        await p.clock.advance(byMs: 3_000)
        let delivered = await p.a.waitRecord(m.msgId) { $0.state == .delivered }
        XCTAssertTrue(delivered)
        let rec = await p.a.record(m.msgId)
        XCTAssertEqual(rec?.deliveredTo, [nodeB])
        // No retry follows.
        await p.clock.advance(byMs: 3_600_000)
        await p.a.settle()
        let sentByA = await p.a.sender.sent.count
        XCTAssertEqual(sentByA, 1)
        await p.a.engine.stop()
        await p.b.engine.stop()
    }

    func testLostReceiptIsRepairedByRetryAndReReceipt() async throws {
        let p = await makePair()
        p.wire.dropNextReceipts = 1
        let collectorB = await p.b.collect()
        let m = try await p.a.engine.send(text: "did you get this")
        let got = await eventually { await collectorB.texts.count == 1 }
        XCTAssertTrue(got)

        await p.a.parked(2)
        await p.clock.advance(byMs: 3_000)   // B's first receipt is lost on the air
        let sentFirst = await eventually { await p.b.sentReceipts().count == 1 }
        XCTAssertTrue(sentFirst)
        await p.a.settle()
        let notYet = await p.a.record(m.msgId)
        XCTAssertNotEqual(notYet?.state, .delivered)

        await p.a.parked()
        await p.clock.advance(byMs: 17_000)    // A's 20 s retry fires: identical bytes
        let resent = await eventually { await p.a.sender.sent.count == 2 }
        XCTAssertTrue(resent)
        let packets = await p.a.sender.sent
        XCTAssertEqual(packets[0].payload, packets[1].payload)
        await p.a.parked(2)
        await p.clock.advance(byMs: 3_000)     // B's second receipt arrives
        let delivered = await p.a.waitRecord(m.msgId) { $0.state == .delivered }
        XCTAssertTrue(delivered)
        // B showed the text only once.
        let texts = await collectorB.texts
        XCTAssertEqual(texts.count, 1)
        await p.a.engine.stop()
        await p.b.engine.stop()
    }
}

private extension DeliveryEngine {
    /// Calls `handleInbound` right after `send` returns, without leaving the actor in between.
    func sendThenHandleInbound(
        text: String, packet: ReceivedPacket, entered: DeliveryBox<Bool>
    ) async -> Result<OutboundMessage, Error> {
        entered.value = true
        let result: Result<OutboundMessage, Error>
        do { result = .success(try await send(text: text)) } catch { result = .failure(error) }
        await handleInbound(packet)
        return result
    }
}
