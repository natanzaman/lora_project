import Foundation
import MeshProto
import XCTest
@testable import MeshKit

/// A store the tests can make fail, and watch.
final class ScriptedMarkStore: NodeMarkStore, @unchecked Sendable {
    struct Failure: Error, Equatable {}

    private let lock = NSLock()
    private var stored: Set<UInt32>
    private var failingLoads: Int
    private var corruptLoads: Int
    private var failingSaves: Set<Int>
    private var _saves: [Set<UInt32>] = []
    private var _saveCalls = 0
    private var _loadCalls = 0
    private var observer: (@Sendable (Set<UInt32>) -> Void)?

    /// `failingLoads`: the first this many loads throw. `failingSaves`: 1-based save calls that throw.
    /// `corruptLoads`: the first this many loads throw `.corrupt` (later ones return the stored set).
    init(_ stored: Set<UInt32> = [], failingLoads: Int = 0, failingSaves: Set<Int> = [], corruptLoads: Int = 0) {
        self.corruptLoads = corruptLoads
        self.stored = stored
        self.failingLoads = failingLoads
        self.failingSaves = failingSaves
    }

    /// Runs inside every save call that does not fail, with the set it is about to store.
    func onSave(_ body: @escaping @Sendable (Set<UInt32>) -> Void) { lock.withLock { observer = body } }

    var current: Set<UInt32> { lock.withLock { stored } }
    var saves: [Set<UInt32>] { lock.withLock { _saves } }
    var loadCalls: Int { lock.withLock { _loadCalls } }

    func load() async throws -> Set<UInt32> {
        try lock.withLock {
            _loadCalls += 1
            if corruptLoads > 0 {
                corruptLoads -= 1
                throw NodeMarkStoreError.corrupt
            }
            if failingLoads > 0 {
                failingLoads -= 1
                throw Failure()
            }
            return stored
        }
    }

    func save(_ nodes: Set<UInt32>) async throws {
        let watch: (@Sendable (Set<UInt32>) -> Void)? = try lock.withLock {
            _saveCalls += 1
            if failingSaves.contains(_saveCalls) { throw Failure() }
            return observer
        }
        watch?(nodes)
        lock.withLock {
            stored = nodes
            _saves.append(nodes)
        }
    }
}

/// The persisted "may hold an open transaction" mark (spec 13.4 "An unconfirmed node"; N15, N28):
/// a restored mark behaves like one made in this process, and a process killed in a transaction
/// comes back marked. No real node: UNVERIFIED on hardware.
final class NodeConfigMarkStoreTests: XCTestCase {
    private let crewKey = try! CrewKey(bytes: Data((0..<32).map { UInt8($0) }))
    private var options: NodeConfigOptions { NodeConfigOptions(blePin: 100_000 + 4711) }
    private let own = Fixtures.ownNodeNum
    private let failLora = 1  // crew node: begin, lora ...

    /// A crew node (the plan starts with `begin_edit_settings`) that restarts 2 s after a reboot.
    private func makeRig(
        failAt: Int? = nil, store: NodeMarkStore?
    ) async -> (SessionRig, NodeConfigExecutor, MockAdminFaults) {
        let rig = await SessionRig.make()
        rig.node.emulatesAdmin = true
        rig.node.adminReboot = .dropLink
        rig.node.adminRebootDelayMs = 2000
        var fw = rig.node.firmware
        fw.channels[0] = Channel()
        NodeConfigStep.apply(
            NodeConfigChannelWrite(
                index: 0, role: .primary, name: crewKey.channelName, psk: crewKey.channelPSK, positionPrecision: 32),
            to: &fw.channels[0])
        rig.node.firmware = fw
        let executor = NodeConfigExecutor(session: rig.session, clock: rig.clock, markStore: store)
        let faults = MockAdminFaults(node: rig.node, failAt: failAt)
        faults.install(on: rig.transport, clock: rig.clock)
        return (rig, executor, faults)
    }

    private func apply(_ rig: SessionRig, _ executor: NodeConfigExecutor, stepMs: Int64 = 250) async -> Result<NodeConfigReport, Error> {
        let (key, options) = (crewKey, options)
        do {
            return .success(try await nodeConfigDriving(rig, stepMs: stepMs) {
                try await executor.apply(crewKey: key, options: options)
            })
        } catch {
            return .failure(error)
        }
    }

    private func check(_ executor: NodeConfigExecutor) async throws -> NodeConfigReport {
        try await executor.check(crewKey: crewKey, options: options)
    }

    private func adminNames(_ rig: SessionRig) -> [String] { nodeConfigAdminNames(rig.node.adminReceived) }

    // MARK: The stores

    func testInMemoryStoreKeepsWhatItSavedAndCountsSaves() async throws {
        let store = InMemoryNodeMarkStore([7])
        let first = try await store.load()
        XCTAssertEqual(first, [7])
        let none = await store.saveCount
        XCTAssertEqual(none, 0)
        try await store.save([1, 2])
        try await store.save([])
        let again = try await store.load()
        XCTAssertEqual(again, [])
        let count = await store.saveCount
        XCTAssertEqual(count, 2)
    }

    private func tempURL() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("meshkit-markstore-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir.appendingPathComponent("marks.json")
    }

    func testFileStoreRoundTripsAndStartsEmpty() async throws {
        let url = try tempURL()
        let store = FileNodeMarkStore(url: url)
        let empty = try await store.load()
        XCTAssertEqual(empty, [])
        try await store.save([0x2222_0002, 0x1111_0001])
        let loaded = try await FileNodeMarkStore(url: url).load()
        XCTAssertEqual(loaded, [0x2222_0002, 0x1111_0001])
        // Node numbers and a version, nothing else, and no temp file is left behind.
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["version", "nodes"])
        XCTAssertEqual(json["version"] as? Int, FileNodeMarkStore.currentVersion)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path), ["marks.json"])
        try await store.save([])
        let cleared = try await store.load()
        XCTAssertEqual(cleared, [])
    }

    func testFileStoreCreatesItsDirectory() async throws {
        let base = try tempURL().deletingLastPathComponent()
        let url = base.appendingPathComponent("a/b/marks.json")
        try await FileNodeMarkStore(url: url).save([5])
        let loaded = try await FileNodeMarkStore(url: url).load()
        XCTAssertEqual(loaded, [5])
    }

    /// A corrupt file is a load error (an empty answer would forget an open transaction), moved
    /// aside; every later load fails the same way until a save succeeds.
    func testCorruptFileIsMovedAsideAndEveryLoadFailsUntilASave() async throws {
        let url = try tempURL()
        try Data("{not json".utf8).write(to: url)
        let store = FileNodeMarkStore(url: url, clock: ManualClock(startMs: 42))
        for _ in 0..<2 {
            do {
                _ = try await store.load()
                XCTFail("a corrupt file loaded")
            } catch {
                XCTAssertEqual(error as? NodeMarkStoreError, .corrupt)
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        let names = try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
        XCTAssertEqual(names, ["marks.json.corrupt-42"])
        // Still lost after a restart of the process (a new store on the same path).
        do {
            _ = try await FileNodeMarkStore(url: url).load()
            XCTFail("a new store forgot the lost marks")
        } catch {
            XCTAssertEqual(error as? NodeMarkStoreError, .corrupt)
        }
        try await store.save([9])
        let after = try await store.load()
        XCTAssertEqual(after, [9])
        let fresh = try await FileNodeMarkStore(url: url).load()
        XCTAssertEqual(fresh, [9])
    }

    /// A newer version fails closed too, but is not moved and is left as it is until a save.
    func testANewerVersionFailsEveryLoadStaysInPlaceAndIsReplacedBySave() async throws {
        let url = try tempURL()
        let original = Data(#"{"version":99,"nodes":[1]}"#.utf8)
        try original.write(to: url)
        let store = FileNodeMarkStore(url: url)
        for _ in 0..<2 {
            do {
                _ = try await store.load()
                XCTFail("a newer version loaded")
            } catch {
                XCTAssertEqual(error as? NodeMarkStoreError, .corrupt)
            }
        }
        XCTAssertEqual(try Data(contentsOf: url), original)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path), ["marks.json"])
        try await store.save([4])
        let after = try await store.load()
        XCTAssertEqual(after, [4])
    }

    /// An older or unknown version cannot be read as ours: moved aside like a corrupt file.
    func testAnUnknownOlderVersionIsMovedAside() async throws {
        let url = try tempURL()
        try Data(#"{"version":0,"nodes":[1]}"#.utf8).write(to: url)
        do {
            _ = try await FileNodeMarkStore(url: url, clock: ManualClock(startMs: 7)).load()
            XCTFail("version 0 loaded")
        } catch {
            XCTAssertEqual(error as? NodeMarkStoreError, .corrupt)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testSavedFileIsOwnerOnly() async throws {
        let url = try tempURL()
        try await FileNodeMarkStore(url: url).save([1])
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    /// The quarantined copy is owner-only too, whatever mode the bad file had (fable-40 #6).
    func testAQuarantinedCopyIsOwnerOnly() async throws {
        let url = try tempURL()
        try Data("{not json".utf8).write(to: url)
        chmod(url.path, 0o644)
        do {
            _ = try await FileNodeMarkStore(url: url, clock: ManualClock(startMs: 42)).load()
            XCTFail("a corrupt file loaded")
        } catch {
            XCTAssertEqual(error as? NodeMarkStoreError, .corrupt)
        }
        let aside = url.deletingLastPathComponent().appendingPathComponent("marks.json.corrupt-42")
        let attributes = try FileManager.default.attributesOfItem(atPath: aside.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    /// A file as the shipped app wrote it loads, also next to old quarantined copies.
    func testAShippedMarkFileLoadsNextToAQuarantinedCopy() async throws {
        let url = try tempURL()
        try Data(#"{"nodes":[1,3],"version":1}"#.utf8).write(to: url)
        try Data("old".utf8).write(to: url.deletingLastPathComponent().appendingPathComponent("marks.json.corrupt-5"))
        let loaded = try await FileNodeMarkStore(url: url).load()
        XCTAssertEqual(loaded, [1, 3])
    }

    /// A quarantined copy left on disk by an earlier process, and no file: the marks are lost.
    func testAQuarantinedCopyFromAnEarlierRunWithoutAFileFailsClosed() async throws {
        let url = try tempURL()
        try Data("old".utf8).write(to: url.deletingLastPathComponent().appendingPathComponent("marks.json.corrupt-5"))
        do {
            _ = try await FileNodeMarkStore(url: url).load()
            XCTFail("lost marks loaded as empty")
        } catch {
            XCTAssertEqual(error as? NodeMarkStoreError, .corrupt)
        }
        // Another file's copy does not count.
        let other = try tempURL()
        try Data("old".utf8).write(to: other.deletingLastPathComponent().appendingPathComponent("other.json.corrupt-5"))
        let empty = try await FileNodeMarkStore(url: other).load()
        XCTAssertEqual(empty, [])
    }

    func testOnlyTheNewestQuarantinedCopiesAreKept() async throws {
        let url = try tempURL()
        let clock = ManualClock(startMs: 100)
        let store = FileNodeMarkStore(url: url, clock: clock)
        for i in 0..<5 {
            try Data("bad \(i)".utf8).write(to: url)
            do {
                _ = try await store.load()
                XCTFail("a corrupt file loaded")
            } catch {
                XCTAssertEqual(error as? NodeMarkStoreError, .corrupt)
            }
            await clock.advance(byMs: 1)
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path).sorted()
        XCTAssertEqual(FileNodeMarkStore.keptCorruptFiles, 3)
        XCTAssertEqual(names, ["marks.json.corrupt-102", "marks.json.corrupt-103", "marks.json.corrupt-104"])
    }

    // MARK: The executor

    /// The node is on disk before the plan writes anything, and off it when the run ends clean.
    func testACleanApplySavesTheNodeBeforeAnyWriteAndRemovesItAtTheEnd() async throws {
        let store = ScriptedMarkStore()
        let (rig, executor, _) = await makeRig(store: store)
        let seenWrites = SendableBox<Int?>(nil)
        store.onSave { [node = rig.node] nodes in
            if nodes.contains(Fixtures.ownNodeNum) { seenWrites.value = node.adminReceived.count }
        }
        await rig.startAndWaitReady()
        let report = try await apply(rig, executor).get()
        XCTAssertTrue(report.isConfigured)
        XCTAssertEqual(store.saves, [[own], []])
        XCTAssertEqual(seenWrites.value, 0, "marked before the first admin write")
        let marked = await executor.markedNodes()
        XCTAssertEqual(marked, [])
    }

    func testAStoreThatCannotSaveTheMarkFailsTheRunBeforeAnythingIsWritten() async throws {
        let store = ScriptedMarkStore(failingSaves: [1])
        let (rig, executor, _) = await makeRig(store: store)
        await rig.startAndWaitReady()
        let result = await apply(rig, executor)
        guard case .failure(let error) = result, case NodeConfigError.writeFailed(let step, _) = error else {
            return XCTFail("\(result)")
        }
        XCTAssertEqual(step, "mark store")
        XCTAssertEqual(adminNames(rig), [], "nothing reached the node")
        let marked = await executor.markedNodes()
        XCTAssertEqual(marked, [])
        let status = await executor.status()
        XCTAssertFalse(status.transactionOpen)
        XCTAssertFalse(status.busy)
    }

    func testAConfirmedDiscardEndsWithTheNodeRemoved() async throws {
        let store = ScriptedMarkStore()
        let (rig, executor, faults) = await makeRig(failAt: failLora, store: store)
        faults.scriptReboots([], then: .answer(restartAfterMs: 2000))
        await rig.startAndWaitReady()
        let result = await apply(rig, executor)
        guard case .failure(NodeConfigError.transactionDiscarded(_, _, .confirmed)) = result else { return XCTFail("\(result)") }
        XCTAssertEqual(store.saves, [[own], []])
    }

    /// Delivered commit followed by the restart: clean again at the end.
    func testADeliveredCommitFollowedByTheRestartEndsWithTheNodeRemoved() async throws {
        let store = ScriptedMarkStore()
        let (rig, executor, _) = await makeRig(store: store)
        await rig.startAndWaitReady()
        rig.node.adminReboot = .dropLink
        let report = try await apply(rig, executor).get()
        XCTAssertEqual(report.commitEvidence, .answered)
        XCTAssertEqual(store.saves, [[own], []])
    }

    /// An abandoned discard leaves the node marked on disk; a new process (a new executor on the same
    /// store) starts with it marked.
    func testAnAbandonedDiscardKeepsTheMarkAndANewExecutorStartsMarked() async throws {
        let store = ScriptedMarkStore()
        let (rig, executor, faults) = await makeRig(failAt: failLora, store: store)
        faults.scriptReboots([], then: .swallow)
        await rig.startAndWaitReady()
        let result = await apply(rig, executor)
        guard case .failure(NodeConfigError.transactionDiscarded(_, _, .neverDelivered)) = result else { return XCTFail("\(result)") }
        XCTAssertEqual(store.saves, [[own]], "the mark was never taken off")
        XCTAssertEqual(store.current, [own])
        let marked = await executor.markedNodes()
        XCTAssertEqual(marked, [own])

        let restarted = NodeConfigExecutor(session: rig.session, clock: rig.clock, markStore: store)
        let report = try await check(restarted)
        XCTAssertTrue(report.transactionUnconfirmed)
        XCTAssertFalse(report.isConfigured)
        let after = await restarted.markedNodes()
        XCTAssertEqual(after, [own])
    }

    /// A restored mark is a mark: check-only does not compare, writes nothing; apply first reboots and
    /// confirms, then configures, and the store ends without the node.
    func testARestoredMarkMakesCheckReportItAndApplyRebootFirst() async throws {
        let store = ScriptedMarkStore([own])
        let (rig, executor, faults) = await makeRig(store: store)
        faults.scriptReboots([], then: .answer(restartAfterMs: 2000))
        await rig.startAndWaitReady()
        let nonces = rig.node.wantConfigNonces.count
        let report = try await check(executor)
        XCTAssertTrue(report.transactionUnconfirmed)
        XCTAssertEqual(report.differs, [])
        XCTAssertEqual(adminNames(rig), [], "check-only writes nothing")
        XCTAssertEqual(rig.node.wantConfigNonces.count, nonces, "a marked node is not re-read (N45)")

        let applied = try await apply(rig, executor).get()
        XCTAssertTrue(applied.isConfigured)
        let names = adminNames(rig)
        XCTAssertEqual(names.first, "reboot 2", "\(names)")
        XCTAssertEqual(Array(names.dropFirst().prefix(2)), ["begin", "config lora"], "\(names)")
        XCTAssertEqual(store.current, [])
        let after = try await check(executor)
        XCTAssertFalse(after.transactionUnconfirmed)
    }

    /// Restored marks do not block the SOS or the 13.5 removal, and neither clears them.
    func testARestoredMarkDoesNotBlockSOSOrRemoval() async throws {
        let store = ScriptedMarkStore([own])
        let (rig, executor, _) = await makeRig(store: store)
        await rig.startAndWaitReady()
        let sos = try await nodeConfigDriving(rig) { try await executor.sendSOS("help") }
        XCTAssertTrue(sos.sent, "\(sos)")
        XCTAssertTrue(sos.channelRemoved, "\(sos)")
        let removal = try await nodeConfigDriving(rig) { [crewKey] in try await executor.removeExtraChannels(crewKey: crewKey) }
        XCTAssertTrue(removal.transactionUnconfirmed, "the removal reports the restored mark")
        XCTAssertEqual(store.saves, [])
        XCTAssertEqual(store.current, [own])
    }

    func testAStoreThatCannotBeReadFailsCheckAndApplyButNotSOSAndIsTriedAgain() async throws {
        let store = ScriptedMarkStore([own], failingLoads: 3)
        let (rig, executor, _) = await makeRig(store: store)
        await rig.startAndWaitReady()
        do {
            _ = try await check(executor)
            XCTFail("check went ahead on unknown marks")
        } catch NodeConfigError.writeFailed(let step, _) {
            XCTAssertEqual(step, "mark store")
        }
        let result = await apply(rig, executor)
        guard case .failure(NodeConfigError.writeFailed("mark store", _)) = result else { return XCTFail("\(result)") }
        XCTAssertEqual(adminNames(rig), [], "apply wrote nothing")
        let sos = try await nodeConfigDriving(rig) { try await executor.sendSOS("help") }
        XCTAssertTrue(sos.sent, "an SOS is never blocked by storage: \(sos)")
        XCTAssertEqual(store.loadCalls, 3)

        // The next use reads it (this load works) and the node is marked.
        let report = try await check(executor)
        XCTAssertTrue(report.transactionUnconfirmed)
        XCTAssertEqual(store.loadCalls, 4)
    }

    func testTheStoreIsReadOnceAcrossRuns() async throws {
        let store = ScriptedMarkStore()
        let (rig, executor, _) = await makeRig(store: store)
        await rig.startAndWaitReady()
        _ = try await check(executor)
        _ = try await apply(rig, executor).get()
        _ = try await nodeConfigDriving(rig) { try await executor.sendSOS("help") }
        _ = await executor.status()
        _ = try await check(executor)
        XCTAssertEqual(store.loadCalls, 1)
    }

    /// A save that fails when the run ends is not fatal: the older, larger set stays on disk.
    func testAFailedSaveAtTheEndOfARunIsNotFatalAndTheLargerSetStays() async throws {
        let store = ScriptedMarkStore(failingSaves: [2])
        let (rig, executor, _) = await makeRig(store: store)
        await rig.startAndWaitReady()
        let report = try await apply(rig, executor).get()
        XCTAssertTrue(report.isConfigured)
        XCTAssertEqual(store.current, [own], "the failed save left the earlier set")
        let marked = await executor.markedNodes()
        XCTAssertEqual(marked, [], "this process knows the node is clean")
    }

    /// The first load says corrupt, later ones say empty (as the file store does after moving the
    /// file aside): the executor must not take the empty answer for "no marks".
    func testALostMarkFileKeepsEveryNodeUnconfirmedUntilAConfirmedDiscard() async throws {
        let store = ScriptedMarkStore(corruptLoads: 1)
        let (rig, executor, faults) = await makeRig(store: store)
        faults.scriptReboots([], then: .answer(restartAfterMs: 2000))
        await rig.startAndWaitReady()
        let first = try await check(executor)
        XCTAssertTrue(first.transactionUnconfirmed)
        XCTAssertEqual(first.differs, [])
        let second = try await check(executor)
        XCTAssertTrue(second.transactionUnconfirmed, "the second check compared against unknown marks")
        XCTAssertFalse(second.isConfigured)
        XCTAssertEqual(adminNames(rig), [], "check-only writes nothing")
        XCTAssertEqual(store.loadCalls, 1)
        XCTAssertEqual(store.saves, [], "nothing saved while the marks are unknown")

        let applied = try await apply(rig, executor).get()
        XCTAssertTrue(applied.isConfigured)
        let names = adminNames(rig)
        XCTAssertEqual(names.first, "reboot 2", "the discard reboot comes first: \(names)")
        XCTAssertEqual(Array(names.dropFirst().prefix(2)), ["begin", "config lora"], "\(names)")
        XCTAssertEqual(store.saves.first, [], "the trustworthy set is saved after the confirmed discard")
        XCTAssertEqual(store.current, [])
        let after = try await check(executor)
        XCTAssertFalse(after.transactionUnconfirmed)
        XCTAssertTrue(after.isConfigured)
    }

    /// A save still in flight must not make `persistOpenMark` think the node is already on disk.
    func testAnInFlightClearDoesNotMakeTheOpenMarkSaveGetSkipped() async throws {
        let store = GatedMarkStore()
        let (rig, executor, _) = await makeRig(store: store)
        rig.node.adminRebootDelayMs = 40_000
        await rig.startAndWaitReady()
        let (key, options) = (crewKey, options)
        func drive(maxMs: Int64 = 120_000, until condition: @Sendable () -> Bool) async -> Bool {
            var spent: Int64 = 0
            while !condition() {
                if spent >= maxMs { return false }
                await rig.clock.advance(byMs: 250)
                spent += 250
                try? await Task.sleep(nanoseconds: 1_000_000)
            }
            return true
        }

        // A run cancelled after its commit was answered: the node stays marked, a watcher waits for its restart.
        let first = Task { try await executor.apply(crewKey: key, options: options) }
        let committed = await drive { self.adminNames(rig).last == "commit" }
        XCTAssertTrue(committed)
        await rig.settle(ms: 100)
        first.cancel()
        let firstDone = SendableBox(false)
        Task { _ = await first.result; firstDone.value = true }
        let ended = await drive { firstDone.value }
        XCTAssertTrue(ended)
        XCTAssertEqual(store.saves, [[own]])

        // The restart is seen: the clear is queued and stuck in the store.
        store.closeGate()
        let blocked = await drive { store.waiting == 1 }
        XCTAssertTrue(blocked, "the restart never queued the clear")
        await rig.waitReady()

        // A second run needing a transaction (another BLE PIN) must put its mark on disk first.
        let before = rig.node.adminReceived.count
        let other = NodeConfigOptions(blePin: 100_000 + 4712)
        let second = Task { try await executor.apply(crewKey: key, options: other) }
        let secondDone = SendableBox(false)
        Task { _ = await second.result; secondDone.value = true }
        store.onSave { [node = rig.node] nodes in
            if nodes.contains(Fixtures.ownNodeNum) { store.adminCountAtOwnSave = node.adminReceived.count }
        }
        _ = await drive(maxMs: 20_000) { secondDone.value }
        XCTAssertEqual(rig.node.adminReceived.count, before, "begin_edit_settings went out while the mark was not on disk")
        store.openGate()
        let finished = await drive { secondDone.value }
        XCTAssertTrue(finished)
        _ = try await second.value
        XCTAssertEqual(Array(store.saves.prefix(3)), [[own], [], [own]])
        XCTAssertEqual(store.adminCountAtOwnSave, before, "the [own] save completed before begin_edit_settings")
    }

    /// Without a store nothing changes: the mark lives for the process.
    func testWithoutAStoreTheMarkStaysInMemory() async throws {
        let (rig, executor, faults) = await makeRig(failAt: failLora, store: nil)
        faults.scriptReboots([], then: .swallow)
        await rig.startAndWaitReady()
        _ = await apply(rig, executor)
        let marked = await executor.markedNodes()
        XCTAssertEqual(marked, [own])
        let report = try await check(executor)
        XCTAssertTrue(report.transactionUnconfirmed)
    }
}

/// A store whose saves can be held on a gate, to put one in flight.
final class GatedMarkStore: NodeMarkStore, @unchecked Sendable {
    private let lock = NSLock()
    private var closed = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var _saves: [Set<UInt32>] = []
    private var observer: (@Sendable (Set<UInt32>) -> Void)?
    private var _adminCountAtOwnSave: Int?

    var saves: [Set<UInt32>] { lock.withLock { _saves } }
    /// Saves stuck on the gate.
    var waiting: Int { lock.withLock { waiters.count } }
    /// Set by the observer: the node's admin count when a save containing the node completed.
    var adminCountAtOwnSave: Int? {
        get { lock.withLock { _adminCountAtOwnSave } }
        set { lock.withLock { _adminCountAtOwnSave = newValue } }
    }
    func closeGate() { lock.withLock { closed = true } }
    func openGate() {
        let all = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            closed = false
            defer { waiters = [] }
            return waiters
        }
        for waiter in all { waiter.resume() }
    }
    func onSave(_ body: @escaping @Sendable (Set<UInt32>) -> Void) { lock.withLock { observer = body } }

    func load() async throws -> Set<UInt32> { [] }

    func save(_ nodes: Set<UInt32>) async throws {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let hold = lock.withLock { () -> Bool in
                if closed { waiters.append(continuation) }
                return closed
            }
            if !hold { continuation.resume() }
        }
        let watch = lock.withLock { () -> (@Sendable (Set<UInt32>) -> Void)? in
            _saves.append(nodes)
            return observer
        }
        watch?(nodes)
    }
}

final class SendableBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T
    init(_ value: T) { stored = value }
    var value: T {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}
