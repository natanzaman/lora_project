import Foundation
import XCTest
@testable import MeshKit

/// The recorder: snapshot windows, retention, batching, failures. Wall time is a `ManualClock`,
/// monotonic time a `DiagnosticMono`; nothing sleeps.
final class DiagnosticLogTests: XCTestCase {
    // MARK: Helpers

    /// Waits until every recorded event has been handled by the recorder.
    private func settle(_ rig: DiagnosticRig) async {
        _ = await rig.log.rollingEvents()
    }

    /// Lets the recorder open the window, then moves both clocks past its end so the timer closes it.
    private func closeWindow(_ rig: DiagnosticRig) async {
        await settle(rig)
        let parked = await eventually { rig.clock.sleeperCount >= 1 }
        XCTAssertTrue(parked)
        await rig.advance(61_000)
    }

    private func readSnapshot(_ rig: DiagnosticRig, _ id: String) async throws -> DiagnosticReadResult {
        let read = await rig.log.events(inSnapshot: id)
        return try XCTUnwrap(read)
    }

    private func firstSnapshot(_ rig: DiagnosticRig) async throws -> DiagnosticSnapshotInfo {
        let infos = await rig.snapshotInfos()
        return try XCTUnwrap(infos.first)
    }

    private func savedSnapshot(_ rig: DiagnosticRig) async throws -> DiagnosticSnapshotInfo {
        let info = await rig.log.saveSnapshot()
        return try XCTUnwrap(info)
    }

    private func jsonLine(_ event: DiagnosticEvent) throws -> Data {
        try JSONEncoder().encode(event) + Data([0x0A])
    }

    private func event(seq: UInt64, wallMs: Int64, monoMs: Int64 = 0) -> DiagnosticEvent {
        DiagnosticEvent(seq: seq, wallMs: wallMs, monoMs: monoMs, launch: "0badf00d", level: .info, area: .app,
                        kind: .scenePhase(phase: .active))
    }

    /// An hour boundary, so segment edges are exact.
    private let hour0: Int64 = 472_222 * 3_600_000

    // MARK: Snapshot windows

    func testTheWindowTakesFiveMinutesBeforeTheTriggerAndNotOneMillisecondMore() async throws {
        let rig = DiagnosticRig()
        rig.mono.set(0)
        rig.info()            // seq 1 at 0: 300_001 ms before the trigger, out
        rig.mono.set(1)
        rig.info()            // seq 2 at 1: exactly 300_000 ms before, in
        rig.mono.set(300_001)
        rig.error()           // seq 3, the trigger
        await rig.log.flush()
        let infos = await rig.snapshotInfos()
        XCTAssertEqual(infos.count, 1)
        let snapshot = try await readSnapshot(rig, try XCTUnwrap(infos.first).id)
        XCTAssertEqual(snapshot.events.map(\.seq), [2, 3])
        XCTAssertEqual(snapshot.skippedLines, 0)
    }

    func testTheWindowEndsOneMinuteAfterTheTriggerOnTheMonotonicClock() async throws {
        let rig = DiagnosticRig()
        rig.mono.set(10_000)
        rig.error()           // seq 1
        rig.mono.set(70_000)
        rig.info()            // seq 2: exactly 60_000 ms after, in
        rig.mono.set(70_001)
        rig.info()            // seq 3: one more millisecond, out (and it closes the snapshot)
        await settle(rig)
        let infos = await rig.snapshotInfos()
        let info = try XCTUnwrap(infos.first)
        XCTAssertEqual(infos.count, 1)
        XCTAssertTrue(info.complete)
        XCTAssertEqual(info.eventCount, 2)
        XCTAssertEqual(info.trigger, "test.failure")
        let events = try await readSnapshot(rig, info.id).events
        XCTAssertEqual(events.map(\.seq), [1, 2])
    }

    func testTheWindowClosesByItsTimerWhenNothingElseHappens() async throws {
        let rig = DiagnosticRig()
        rig.error()
        await settle(rig)
        let open = await rig.snapshotInfos()
        XCTAssertTrue(open.isEmpty, "nothing is written while the window is open")
        let parked = await eventually { rig.clock.sleeperCount >= 1 }
        XCTAssertTrue(parked)
        await rig.advance(60_000)
        let closed = await eventually { await rig.snapshotInfos().first?.complete == true }
        XCTAssertTrue(closed)
    }

    func testASecondErrorInsideTheWindowJoinsTheSnapshot() async throws {
        let rig = DiagnosticRig()
        rig.error("first.failure")      // seq 1
        rig.mono.set(30_000)
        rig.error("second.failure")     // seq 2: joins
        rig.mono.set(60_000)
        rig.info()                      // seq 3: still the first error's window
        rig.mono.set(61_000)
        rig.info()                      // seq 4: after the first error's window; closes it
        await settle(rig)
        let infos = await rig.snapshotInfos()
        XCTAssertEqual(infos.count, 1)
        XCTAssertEqual(infos.first?.trigger, "first.failure")
        let events = try await readSnapshot(rig, try XCTUnwrap(infos.first).id).events
        XCTAssertEqual(events.map(\.seq), [1, 2, 3])
    }

    func testAnErrorAfterTheWindowOpensANewSnapshot() async throws {
        let rig = DiagnosticRig()
        rig.error("first.failure")
        await closeWindow(rig)
        rig.error("second.failure")
        await closeWindow(rig)
        let infos = await eventually { await rig.snapshotInfos().count == 2 }
        XCTAssertTrue(infos)
        let triggers = await rig.snapshotInfos().map(\.trigger)
        XCTAssertEqual(triggers, ["second.failure", "first.failure"], "newest first")
    }

    func testAFullSnapshotDropsOldEventsBeforeTheTriggerAndKeepsWhatFollows() async throws {
        let rig = DiagnosticRig()
        rig.info(2100)
        rig.error()           // seq 2101
        rig.info(50)
        rig.mono.set(61_000)
        rig.info()            // closes the window
        await settle(rig)
        let info = try await firstSnapshot(rig)
        XCTAssertEqual(info.eventCount, 2000)
        let events = try await readSnapshot(rig, info.id).events
        XCTAssertEqual(events.count, 2000)
        // The window opened with the newest 2000 events up to the trigger; each later event pushed
        // the oldest one out, so the 50 after the trigger are all there.
        XCTAssertEqual(events.last?.seq, 2151)
        XCTAssertEqual(events.first?.seq, 152, "the oldest events were the ones cut")
        XCTAssertTrue(events.contains { $0.seq == 2101 }, "the trigger is kept")
    }

    func testAFullSnapshotKeepsBothErrorsAndAllTheEventsAfterTheTrigger() async throws {
        let rig = DiagnosticRig()
        rig.info(1990)
        rig.error("first.failure")      // seq 1991
        rig.info(50)
        rig.mono.set(30_000)
        rig.error("second.failure")     // seq 2042
        rig.info(49)
        rig.mono.set(61_000)
        rig.info()                      // after the window: closes it
        await settle(rig)
        let info = try await firstSnapshot(rig)
        XCTAssertEqual(info.eventCount, 2000)
        let events = try await readSnapshot(rig, info.id).events
        XCTAssertEqual(events.count, 2000)
        XCTAssertEqual(events.filter { $0.level == .error }.map(\.seq), [1991, 2042])
        XCTAssertEqual(events.filter { $0.seq > 1991 }.count, 100, "every event after the trigger")
        XCTAssertEqual(events.last?.seq, 2091)
    }

    func testAFullSnapshotWithNothingBeforeTheTriggerDropsTheOldestNonErrorAfterIt() async throws {
        var config = DiagnosticLogConfig()
        config.maxSnapshotEvents = 5
        let rig = DiagnosticRig(config: config)
        rig.error("first.failure")      // 1: nothing before it
        rig.info()                      // 2
        rig.error("second.failure")     // 3
        rig.info(3)                     // 4, 5, 6
        rig.mono.set(61_000)
        rig.info()
        await settle(rig)
        let events = try await readSnapshot(rig, try await firstSnapshot(rig).id).events
        XCTAssertEqual(events.map(\.seq), [1, 3, 4, 5, 6], "seq 2 was the oldest non-error after the trigger")
    }

    func testTheNewestTenSnapshotsAreKept() async throws {
        let rig = DiagnosticRig()
        for n in 0..<12 {
            rig.log.record(.error(area: .app, code: DiagnosticCode(sanitising: "test.n\(n)")))
            await settle(rig)
            await rig.advance(61_000)
            await settle(rig)
        }
        await settle(rig)
        let infos = await rig.snapshotInfos()
        XCTAssertEqual(infos.count, 10)
        XCTAssertEqual(infos.first?.trigger, "test.n11")
        XCTAssertEqual(infos.last?.trigger, "test.n2")
    }

    func testFlushWritesAnOpenSnapshotMarkedIncompleteAndTheTimerCompletesItLater() async throws {
        let rig = DiagnosticRig()
        rig.info(3)
        rig.error()
        await rig.log.flush()
        var infos = await rig.snapshotInfos()
        XCTAssertEqual(infos.count, 1)
        XCTAssertEqual(infos.first?.complete, false)
        XCTAssertEqual(infos.first?.eventCount, 4)
        // Same file when the window really ends; now it is complete and has what came after.
        rig.info(2)
        await rig.advance(61_000)
        rig.info()
        await settle(rig)
        infos = await rig.snapshotInfos()
        XCTAssertEqual(infos.count, 1)
        XCTAssertEqual(infos.first?.complete, true)
        XCTAssertEqual(infos.first?.eventCount, 6)
    }

    func testFlushWritesWhatIsPendingToTheRollingLog() async throws {
        let rig = DiagnosticRig()
        rig.info(5)
        await rig.log.flush()
        let files = await rig.store.files
        XCTAssertEqual(files.count, 1)
        let lines = files.values.first.map { $0.split(separator: 0x0A).count }
        XCTAssertEqual(lines, 5)
        let counters = await rig.log.counters()
        XCTAssertEqual(counters.written, 5)
    }

    func testSaveSnapshotTakesTheLastFiveMinutesAndIsComplete() async throws {
        let rig = DiagnosticRig()
        rig.mono.set(0)
        rig.info()            // seq 1: 300_001 ms before the button, out
        rig.mono.set(1)
        rig.info()            // seq 2: in
        rig.mono.set(300_001)
        let info = try await savedSnapshot(rig)
        XCTAssertEqual(info.trigger, "manual")
        XCTAssertTrue(info.complete)
        let events = try await readSnapshot(rig, info.id).events
        XCTAssertEqual(events.map(\.seq), [2, 3], "seq 3 is the manual_snapshot marker itself")
        if case .manualSnapshot = events.last?.kind {} else { XCTFail("no marker: \(String(describing: events.last))") }
        let listed = await rig.snapshotInfos()
        XCTAssertEqual(listed.map(\.id), [info.id])
    }

    // MARK: Retention

    func testSegmentsThatEndedMoreThanFortyEightHoursAgoAreDeleted() async throws {
        let h = DiagnosticFiles.hourMs
        let clock = ManualClock(startMs: hour0 + 1)   // cutoff = hour0 + 1 - 48 h
        let rig = DiagnosticRig(clock: clock)
        let ended48hAgoExactlyMinus1 = DiagnosticFiles.segmentName(wallMs: hour0 - 49 * h)   // ends hour0 - 48 h: 1 ms too old
        let newer = DiagnosticFiles.segmentName(wallMs: hour0 - 48 * h)                       // ends hour0 - 47 h
        await rig.store.put(try jsonLine(event(seq: 1, wallMs: hour0 - 49 * h)), as: ended48hAgoExactlyMinus1)
        await rig.store.put(try jsonLine(event(seq: 2, wallMs: hour0 - 48 * h)), as: newer)
        rig.info()
        await rig.log.flush()
        let names = await rig.store.files.keys.sorted()
        XCTAssertFalse(names.contains(ended48hAgoExactlyMinus1))
        XCTAssertTrue(names.contains(newer))
        XCTAssertTrue(names.contains(DiagnosticFiles.segmentName(wallMs: hour0 + 1)))
    }

    func testASegmentEndingExactlyFortyEightHoursAgoIsKept() async throws {
        let h = DiagnosticFiles.hourMs
        let clock = ManualClock(startMs: hour0)
        let rig = DiagnosticRig(clock: clock)
        let edge = DiagnosticFiles.segmentName(wallMs: hour0 - 49 * h)       // ends exactly hour0 - 48 h
        let old = DiagnosticFiles.segmentName(wallMs: hour0 - 50 * h)
        await rig.store.put(try jsonLine(event(seq: 1, wallMs: hour0 - 49 * h)), as: edge)
        await rig.store.put(try jsonLine(event(seq: 2, wallMs: hour0 - 50 * h)), as: old)
        rig.info()
        await rig.log.flush()
        let names = await rig.store.files.keys
        XCTAssertTrue(names.contains(edge))
        XCTAssertFalse(names.contains(old))
    }

    func testTheRollingLogIsCappedAtFourMegabytesOldestSegmentsFirst() async throws {
        let h = DiagnosticFiles.hourMs
        let rig = DiagnosticRig(clock: ManualClock(startMs: hour0 + 10 * h))
        let now = hour0 + 10 * h
        let big = Data(repeating: 0x20, count: 1_500_000)
        let names = (1...3).map { DiagnosticFiles.segmentName(wallMs: now - Int64($0) * h) }   // 3 h, 2 h, 1 h ago
        for name in names { await rig.store.put(big, as: name) }
        rig.info()
        await rig.log.flush()
        let kept = await rig.store.files
        XCTAssertNil(kept[names[2]], "the oldest goes first")
        XCTAssertNotNil(kept[names[1]])
        XCTAssertNotNil(kept[names[0]])
        let total = kept.filter { DiagnosticFiles.segmentStartMs(name: $0.key) != nil }.values.reduce(0) { $0 + $1.count }
        XCTAssertLessThanOrEqual(total, 4 * 1024 * 1024)
    }

    private func rollingTotal(_ rig: DiagnosticRig) async -> Int {
        await rig.store.files.filter { DiagnosticFiles.segmentStartMs(name: $0.key) != nil }.values.reduce(0) { $0 + $1.count }
    }

    func testTheCapIsHardAndRollingWritesPauseUntilTheNextHour() async throws {
        var config = DiagnosticLogConfig()
        config.maxSegmentBytes = 2000
        let rig = DiagnosticRig(config: config, clock: ManualClock(startMs: hour0 + 1000))
        rig.info(40)
        await rig.log.flush()
        var counters = await rig.log.counters()
        let total1 = await rollingTotal(rig)
        XCTAssertLessThanOrEqual(total1, 2000)
        XCTAssertGreaterThan(counters.dropped, 0)
        XCTAssertGreaterThan(counters.written, 0)
        // 40 events plus one warning that the pause began.
        await settle(rig)
        counters = await rig.log.counters()
        XCTAssertEqual(counters.written + counters.dropped, 41)
        // The warning cannot reach the paused rolling log (accepted); it is checked in
        // testTheRollingLogPausedWarningReachesAnOpenSnapshot.
        // Still paused later in the same hour.
        rig.info(5)
        await rig.log.flush()
        let again = await rig.log.counters()
        XCTAssertEqual(again.written, counters.written)
        XCTAssertEqual(again.dropped, counters.dropped + 5, "no second warning inside the same segment")
        let total2 = await rollingTotal(rig)
        XCTAssertLessThanOrEqual(total2, 2000)
        // The next UTC hour writes again, and the total is still inside the cap.
        await rig.advance(DiagnosticFiles.hourMs)
        rig.info(2)
        await rig.log.flush()
        let resumed = await rig.log.counters()
        XCTAssertEqual(resumed.written, counters.written + 2)
        XCTAssertEqual(resumed.dropped, again.dropped)
        let total3 = await rollingTotal(rig)
        XCTAssertLessThanOrEqual(total3, 2000)
    }

    func testASnapshotTakenDuringTheCapPauseIsComplete() async throws {
        var config = DiagnosticLogConfig()
        config.maxSegmentBytes = 2000
        let rig = DiagnosticRig(config: config)
        rig.info(40)
        await rig.log.flush()
        rig.error("during.pause")
        await rig.log.flush()          // writes the open snapshot as it is
        let info = try await firstSnapshot(rig)
        let events = try await readSnapshot(rig, info.id).events
        for seq in 1...40 { XCTAssertTrue(events.contains { $0.seq == UInt64(seq) }, "seq \(seq)") }
        XCTAssertTrue(events.contains { $0.level == .error })
        let total4 = await rollingTotal(rig)
        XCTAssertLessThanOrEqual(total4, 2000)
    }

    func testSegmentsAreOnePerUtcHour() async throws {
        let h = DiagnosticFiles.hourMs
        let clock = ManualClock(startMs: hour0 + h - 1_000)
        let rig = DiagnosticRig(clock: clock)
        rig.info()
        await clock.advance(byMs: 1_000)
        rig.info()
        await rig.log.flush()
        let names = await rig.store.files.keys.sorted()
        XCTAssertEqual(names.count, 2)
        XCTAssertEqual(DiagnosticFiles.segmentStartMs(name: names[0]), hour0)
        XCTAssertEqual(DiagnosticFiles.segmentStartMs(name: names[1]), hour0 + h)
        XCTAssertEqual(DiagnosticFiles.segmentName(wallMs: 0), "log-19700101-00.jsonl")
        XCTAssertEqual(DiagnosticFiles.segmentName(wallMs: 1_700_000_000_000), "log-20231114-22.jsonl")
    }

    // MARK: Failures

    func testAFailingStoreNeverThrowsNeverRecordsAnErrorAndIsCounted() async throws {
        let rig = DiagnosticRig()
        await rig.store.setFailWrites(true)
        rig.info(3)
        rig.error()
        await rig.log.flush()      // does not throw: it cannot
        let saved = await rig.log.saveSnapshot()
        XCTAssertNil(saved)
        let counters = await rig.log.counters()
        XCTAssertGreaterThan(counters.writeFailures, 0)
        XCTAssertEqual(counters.written, 0)
        // And logging goes on once the store works again.
        await rig.store.setFailWrites(false)
        rig.info(2)
        await rig.log.flush()
        let after = await rig.log.counters()
        XCTAssertEqual(after.written, 2)
        // Only what the test recorded afterwards is stored: no event about the failure.
        let stored = await rig.log.rollingEvents().events
        XCTAssertEqual(stored.count, 2)
        XCTAssertFalse(stored.contains { if case .storageFailure = $0.kind { return true } else { return false } })
    }

    func testATruncatedLastLineIsSkippedAndCounted() async throws {
        let rig = DiagnosticRig()
        var data = try jsonLine(event(seq: 1, wallMs: rig.clock.nowMs()))
        data += try jsonLine(event(seq: 2, wallMs: rig.clock.nowMs()))
        let third = try jsonLine(event(seq: 3, wallMs: rig.clock.nowMs()))
        data += third.prefix(third.count / 2)      // cut off by a crash: no newline either
        await rig.store.put(data, as: DiagnosticFiles.segmentName(wallMs: rig.clock.nowMs()))
        let result = await rig.log.rollingEvents()
        XCTAssertEqual(result.events.map(\.seq), [1, 2])
        XCTAssertEqual(result.skippedLines, 1)
    }

    func testACorruptLineInTheMiddleIsSkippedToo() async throws {
        let rig = DiagnosticRig()
        var data = try jsonLine(event(seq: 1, wallMs: rig.clock.nowMs()))
        data += Data("{not json}\n".utf8)
        data += try jsonLine(event(seq: 3, wallMs: rig.clock.nowMs()))
        await rig.store.put(data, as: DiagnosticFiles.segmentName(wallMs: rig.clock.nowMs()))
        let result = await rig.log.rollingEvents()
        XCTAssertEqual(result.events.map(\.seq), [1, 3])
        XCTAssertEqual(result.skippedLines, 1)
    }

    func testATruncatedSnapshotStillListsAndReads() async throws {
        let rig = DiagnosticRig()
        let name = DiagnosticFiles.snapshotName(wallMs: 5, trigger: DiagnosticCode("test.cut"))
        var data = Data("{\"incident\":{\"wallMs\":5,\"trigger\":\"test.cut\",\"events\":3,\"complete\":true}}\n".utf8)
        data += try jsonLine(event(seq: 1, wallMs: 5))
        data += Data("{\"seq\":2,\"wal".utf8)
        await rig.store.put(data, as: name)
        let infos = await rig.snapshotInfos()
        XCTAssertEqual(infos.map(\.trigger), ["test.cut"])
        let read = try await readSnapshot(rig, name)
        XCTAssertEqual(read.events.map(\.seq), [1])
        XCTAssertEqual(read.skippedLines, 1)
    }

    // MARK: Sequence numbers and the stream

    func testSequenceNumbersIncreaseAcrossConcurrentRecordCalls() async throws {
        let rig = DiagnosticRig()
        let log = rig.log
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    for _ in 0..<500 { log.record(.scenePhase(phase: .active)) }
                }
            }
        }
        let events = await log.rollingEvents().events
        XCTAssertEqual(events.count, 4000)
        XCTAssertEqual(events.map(\.seq), (1...4000).map { UInt64($0) }, "unique, gapless and in stream order")
        XCTAssertEqual(Set(events.map(\.launch)).count, 1)
        // Time never runs backwards in the order the log keeps.
        XCTAssertEqual(events.map(\.monoMs), events.map(\.monoMs).sorted())
    }

    func testTheStreamDropsTheOldestBeyondItsCapacityAndCountsThem() async throws {
        var config = DiagnosticLogConfig()
        config.streamCapacity = 1
        let rig = DiagnosticRig(config: config)
        let total = 20_000
        for _ in 0..<total { rig.log.record(.scenePhase(phase: .active)) }
        await rig.log.flush()
        let counters = await rig.log.counters()
        XCTAssertGreaterThan(counters.dropped, 0)
        XCTAssertEqual(counters.written + counters.dropped, total)
        // The newest survives.
        let events = await rig.log.rollingEvents().events
        XCTAssertEqual(events.last?.seq, UInt64(total))
    }

    // MARK: Batching

    func testTwoHundredEventsAreWrittenWithoutWaitingForTheTimer() async throws {
        let rig = DiagnosticRig()
        rig.info(200)
        let written = await eventually { await rig.log.counters().written == 200 }
        XCTAssertTrue(written)
    }

    func testFewerEventsWaitForTheTwoSecondTimer() async throws {
        let rig = DiagnosticRig()
        rig.info(5)
        let parked = await eventually { rig.clock.sleeperCount >= 1 }
        XCTAssertTrue(parked)
        await rig.advance(1_999)
        let early = await rig.log.counters().written
        XCTAssertEqual(early, 0)
        await rig.advance(1)
        let written = await eventually { await rig.log.counters().written == 5 }
        XCTAssertTrue(written)
    }

    // MARK: Launch id, control

    func testTheLaunchIdIsEightHexCharactersAndDiffersPerInstance() async throws {
        let ids = (0..<6).map { _ in DiagnosticLog(store: InMemoryDiagnosticStore()).launchId }
        for id in ids {
            XCTAssertEqual(id.count, 8)
            XCTAssertTrue(id.allSatisfy { "0123456789abcdef".contains($0) }, id)
        }
        XCTAssertGreaterThan(Set(ids).count, 1)
    }

    func testTheDefaultMonotonicClockCountsUpFromZero() async throws {
        let now = DiagnosticLog.continuousMonotonicMs()
        let a = now()
        XCTAssertLessThan(a, 1_000)
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertGreaterThanOrEqual(now(), a + 10)
    }

    func testDeleteAllRemovesEverythingAndLoggingGoesOn() async throws {
        let rig = DiagnosticRig()
        rig.info(3)
        rig.error()
        await rig.log.flush()
        let before = await rig.store.files.count
        XCTAssertGreaterThan(before, 0)
        await rig.log.deleteAll()
        let after = await rig.store.files.count
        XCTAssertEqual(after, 0)
        let snapshots = await rig.snapshotInfos()
        XCTAssertTrue(snapshots.isEmpty)
        rig.info(2)
        let events = await rig.log.rollingEvents().events
        XCTAssertEqual(events.count, 2, "only what came after")
    }

    func testRollingEventsAreOldestFirstAndCanBeLimited() async throws {
        let rig = DiagnosticRig()
        rig.info(10)
        let all = await rig.log.rollingEvents()
        XCTAssertEqual(all.events.map(\.seq), Array(1...10))
        let last3 = await rig.log.rollingEvents(limit: 3)
        XCTAssertEqual(last3.events.map(\.seq), [8, 9, 10])
    }

    // MARK: Export

    func testAnExportIsOneHeaderLineThenJsonLines() async throws {
        let rig = DiagnosticRig()
        rig.log.record(.appLaunch(appVersion: DiagnosticVersion("1.2.3"), build: DiagnosticVersion("45"), os: DiagnosticVersion("17.5")))
        rig.info(2)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("diag-export-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try await rig.log.export(.rolling, to: url)
        XCTAssertEqual(result.events, 3)
        let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.count, 4)
        let header = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as? [String: Any])
        let body = try XCTUnwrap(header["export"] as? [String: Any])
        XCTAssertEqual(body["app"] as? String, "1.2.3")
        XCTAssertEqual(body["build"] as? String, "45")
        XCTAssertEqual(body["os"] as? String, "17.5")
        XCTAssertEqual(body["launches"] as? [String], ["0badf00d"])
        XCTAssertEqual(body["exportedAtMs"] as? Int64, rig.clock.nowMs())
        XCTAssertEqual(body["events"] as? Int, 3)
        for line in lines.dropFirst() {
            XCTAssertNoThrow(try JSONDecoder().decode(DiagnosticEvent.self, from: Data(line.utf8)))
        }
    }

    func testASnapshotExportsAndAMissingOneThrows() async throws {
        let rig = DiagnosticRig()
        rig.info()
        let info = try await savedSnapshot(rig)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("diag-export-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try await rig.log.export(.snapshot(info.id), to: url)
        XCTAssertEqual(result.events, 2)
        do {
            _ = try await rig.log.export(.snapshot("incident-1-nothing.jsonl"), to: url)
            XCTFail("expected a throw")
        } catch {
            XCTAssertEqual(error as? DiagnosticStoreError, .notFound)
        }
    }

    // MARK: Review fixes (P3-14 exit review)

    /// N44: the "rolling log full" warning is its own kind and reaches an open snapshot.
    func testTheRollingLogPausedWarningReachesAnOpenSnapshot() async throws {
        var config = DiagnosticLogConfig()
        config.maxSegmentBytes = 2000
        let rig = DiagnosticRig(config: config)
        rig.error("opens.window")        // the snapshot is open while the cap is hit
        rig.info(40)
        await rig.log.flush()            // the cap is hit here and the warning is recorded
        await rig.log.flush()            // the warning has joined the open snapshot; write it again
        let info = try await firstSnapshot(rig)
        let events = try await readSnapshot(rig, info.id).events
        let paused = events.filter { $0.kind == .rollingLogPaused }
        XCTAssertEqual(paused.count, 1)
        XCTAssertEqual(paused.first?.level, .warning)
        XCTAssertEqual(paused.first?.area, .app)
        XCTAssertFalse(events.contains { if case .packetResult = $0.kind { return true } else { return false } })
    }

    /// Finding 2: after the wall clock was set back, new snapshots are kept and rolling writes resume.
    func testNewSnapshotsAndRollingWritesSurviveTheWallClockBeingSetBack() async throws {
        let h = DiagnosticFiles.hourMs
        let now = hour0 + 10 * h
        let clock = SettableWallClock(now)
        let mono = DiagnosticMono()
        let store = InMemoryDiagnosticStore()
        let log = DiagnosticLog(
            store: store, clock: clock, monotonicMs: mono.closure, timeZone: TimeZone(secondsFromGMT: 0)!,
            launchId: "0badf00d")
        // Ten snapshots, a rolling log over the cap.
        for i in 0..<10 {
            log.record(.scenePhase(phase: .active))
            clock.set(now + Int64(i) * 1000)
            mono.set(Int64(i) * 1000)
            _ = await log.saveSnapshot()
        }
        let big = Data(repeating: 0x20, count: 1_500_000)
        let names = (1...3).map { DiagnosticFiles.segmentName(wallMs: now - Int64($0) * h) }
        for name in names { await store.put(big, as: name) }
        let beforeIds = Set(await log.snapshots().map(\.id))
        XCTAssertEqual(beforeIds.count, 10)

        let writtenBefore = await log.counters().written
        // The clock jumps back two days; an error and a manual snapshot follow.
        clock.set(now - 2 * DiagnosticFiles.dayMs)
        mono.set(20_000)
        log.record(.error(area: .app, code: DiagnosticCode("after.setback")))
        let manual = await log.saveSnapshot()
        await log.flush()                     // writes the open error snapshot as it is
        let listed = await log.snapshots()
        XCTAssertEqual(listed.count, 10)
        let manualInfo = try XCTUnwrap(manual)
        XCTAssertTrue(listed.contains { $0.id == manualInfo.id }, "the manual snapshot is gone")
        XCTAssertTrue(listed.contains { $0.trigger == "after.setback" }, "the error snapshot is gone")

        // Rolling writes went on: the new events are in the log and nothing is paused.
        let before = await log.counters()
        XCTAssertGreaterThan(before.written, writtenBefore, "rolling writes stayed paused after the set-back")
        log.record(.scenePhase(phase: .background))
        await log.flush()
        let after = await log.counters()
        XCTAssertEqual(after.written, before.written + 1)
        let rolling = await log.rollingEvents().events
        XCTAssertTrue(rolling.contains { if case .scenePhase(.background) = $0.kind { return true } else { return false } })
        let kept = await store.files.filter { DiagnosticFiles.segmentStartMs(name: $0.key) != nil }
        XCTAssertLessThanOrEqual(kept.values.reduce(0) { $0 + $1.count }, 4 * 1024 * 1024)
        XCTAssertNotNil(kept[DiagnosticFiles.segmentName(wallMs: now - 2 * DiagnosticFiles.dayMs)], "the current segment was removed")
    }

    /// Finding 4: `flush()` and `rollingEvents()` wait for a write the flush timer already started.
    func testFlushWaitsForAWriteThatIsAlreadyInFlight() async throws {
        let latched = LatchedDiagnosticStore()
        let rig = DiagnosticRig(store: latched)
        await latched.holdWrites()
        rig.info()
        let parked = await eventually { rig.clock.sleeperCount >= 1 }
        XCTAssertTrue(parked)
        await rig.advance(2_000)           // the flush timer fires and its append waits on the latch
        let blocked = await eventually { await latched.blockedWrites >= 1 }
        XCTAssertTrue(blocked)

        let done = FlagBox()
        let flushing = Task {
            await rig.log.flush()
            done.set()
        }
        for _ in 0..<200 { await Task.yield() }
        XCTAssertFalse(done.value, "flush() returned while a write was still in flight")
        await latched.release()
        let finished = await eventually { done.value }
        XCTAssertTrue(finished)
        await flushing.value
        let counters = await rig.log.counters()
        XCTAssertEqual(counters.written, 1)
    }

    func testRollingEventsWaitForAWriteThatIsAlreadyInFlight() async throws {
        let latched = LatchedDiagnosticStore()
        let rig = DiagnosticRig(store: latched)
        await latched.holdWrites()
        rig.info()
        let parked = await eventually { rig.clock.sleeperCount >= 1 }
        XCTAssertTrue(parked)
        await rig.advance(2_000)
        let blocked = await eventually { await latched.blockedWrites >= 1 }
        XCTAssertTrue(blocked)

        let done = FlagBox()
        let reading = Task { () -> Int in
            let events = await rig.log.rollingEvents().events
            done.set()
            return events.count
        }
        for _ in 0..<200 { await Task.yield() }
        XCTAssertFalse(done.value, "rollingEvents() returned while a write was still in flight")
        await latched.release()
        let count = await reading.value
        XCTAssertEqual(count, 1)
    }

    /// Minor e: deleting the logs also resets the counters the Logs view shows.
    func testDeleteAllResetsTheCounters() async throws {
        var config = DiagnosticLogConfig()
        config.maxSegmentBytes = 2000
        let rig = DiagnosticRig(config: config)
        await rig.store.setFailWrites(true)
        rig.info()
        await rig.log.flush()
        await rig.store.setFailWrites(false)
        rig.info(40)
        await rig.log.flush()
        let dirty = await rig.log.counters()
        XCTAssertGreaterThan(dirty.written, 0)
        XCTAssertGreaterThan(dirty.dropped, 0)
        XCTAssertGreaterThan(dirty.writeFailures, 0)
        await rig.log.deleteAll()
        let clean = await rig.log.counters()
        XCTAssertEqual(clean, DiagnosticCounters())
    }
}

final class FlagBox: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    func set() { lock.withLock { flag = true } }
    var value: Bool { lock.withLock { flag } }
}
