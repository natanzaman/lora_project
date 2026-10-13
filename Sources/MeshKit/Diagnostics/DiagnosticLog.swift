import Foundation

/// Limits of the recorder. The defaults are the plan's (docs/briefs/phase3-logs.md); tests shrink them.
public struct DiagnosticLogConfig: Sendable, Equatable {
    /// Events waiting for the recorder; the oldest are dropped (and counted) beyond this.
    public var streamCapacity = 5000
    /// Write to the store this often, or when `batchEvents` are waiting.
    public var batchIntervalMs: Int64 = 2000
    public var batchEvents = 200
    /// A snapshot holds the events from this long before its trigger ...
    public var windowBeforeMs: Int64 = 300_000
    /// ... until this long after it (monotonic clock).
    public var windowAfterMs: Int64 = 60_000
    public var maxSnapshotEvents = 2000
    public var maxSnapshots = 10
    /// Rolling segments that ended longer ago than this (wall clock) are deleted.
    public var retentionMs: Int64 = 48 * 3_600_000
    /// Hard cap on the rolling segments together; the oldest go first. When only the current
    /// segment is left to delete, rolling writes pause until the next UTC hour and each unwritten
    /// event is counted in `DiagnosticCounters.dropped`.
    public var maxSegmentBytes = 4 * 1024 * 1024

    public init() {}
}

/// App and OS versions, written once in the header of an export.
public struct DiagnosticAppInfo: Sendable, Equatable {
    public var appVersion: DiagnosticVersion
    public var build: DiagnosticVersion
    public var os: DiagnosticVersion

    public init(appVersion: DiagnosticVersion, build: DiagnosticVersion, os: DiagnosticVersion) {
        self.appVersion = appVersion
        self.build = build
        self.os = os
    }

    /// The running app's version and build (`Bundle.main`) and the OS version. The strings pass
    /// through `DiagnosticVersion`, which keeps only version characters.
    public static func current(bundle: Bundle = .main, processInfo: ProcessInfo = .processInfo) -> DiagnosticAppInfo {
        let info = bundle.infoDictionary
        let os = processInfo.operatingSystemVersion
        return DiagnosticAppInfo(
            appVersion: DiagnosticVersion(info?["CFBundleShortVersionString"] as? String ?? ""),
            build: DiagnosticVersion(info?["CFBundleVersion"] as? String ?? ""),
            os: DiagnosticVersion("\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"))
    }

    static let unknown = DiagnosticAppInfo(
        appVersion: DiagnosticVersion("unknown"), build: DiagnosticVersion("unknown"), os: DiagnosticVersion("unknown"))
}

public struct DiagnosticSnapshotInfo: Sendable, Equatable, Identifiable {
    /// The file name; pass it to `events(inSnapshot:)` and `export`.
    public var id: String
    /// Wall time of the trigger, ms since epoch.
    public var wallMs: Int64
    public var trigger: String
    public var eventCount: Int
    /// False for a snapshot written while its window was still open (the app went to the background).
    public var complete: Bool

    public init(id: String, wallMs: Int64, trigger: String, eventCount: Int, complete: Bool) {
        self.id = id
        self.wallMs = wallMs
        self.trigger = trigger
        self.eventCount = eventCount
        self.complete = complete
    }
}

public struct DiagnosticReadResult: Sendable, Equatable {
    public var events: [DiagnosticEvent]
    /// Lines that did not decode (a truncated last line, a corrupt line): skipped and counted.
    public var skippedLines: Int

    public init(events: [DiagnosticEvent] = [], skippedLines: Int = 0) {
        self.events = events
        self.skippedLines = skippedLines
    }
}

public struct DiagnosticCounters: Sendable, Equatable {
    /// Events written to the rolling log.
    public var written: Int
    /// Events dropped because the recorder fell more than `streamCapacity` behind.
    public var dropped: Int
    /// Store operations that failed. They never throw to the caller and never record an event.
    public var writeFailures: Int

    public init(written: Int = 0, dropped: Int = 0, writeFailures: Int = 0) {
        self.written = written
        self.dropped = dropped
        self.writeFailures = writeFailures
    }
}

public enum DiagnosticExportSource: Sendable, Equatable {
    case rolling
    /// A snapshot id from `snapshots()`.
    case snapshot(String)
}

public struct DiagnosticExportResult: Sendable, Equatable {
    public var events: Int
    public var skippedLines: Int
}

/// The hand-off between `record` (any thread, never blocks) and the recorder actor. One lock
/// covers the stamp, the sequence number and the yield, so sequence order is stream order.
///
/// Events leave the stream in sequence order, either handled by the recorder or dropped as the
/// oldest, so the events that are settled (handled or dropped) are always a prefix of the
/// sequence. A waiter (`flush`, a read) asks for the prefix up to the last sequence number
/// assigned when it asked; a full stream can therefore never swallow a waiter or evict an event
/// to make room for one.
final class DiagnosticIntake: @unchecked Sendable {
    let launch: String
    let stream: AsyncStream<DiagnosticEvent>
    private let continuation: AsyncStream<DiagnosticEvent>.Continuation
    private let clock: MeshClock
    private let monoMs: @Sendable () -> Int64
    private let lock = NSLock()
    private var seq: UInt64 = 0
    private var dropped = 0
    private var settled: UInt64 = 0
    private var waiters: [(upTo: UInt64, continuation: CheckedContinuation<Void, Never>)] = []

    init(launch: String, capacity: Int, clock: MeshClock, monoMs: @escaping @Sendable () -> Int64) {
        self.launch = launch
        self.clock = clock
        self.monoMs = monoMs
        (stream, continuation) = AsyncStream<DiagnosticEvent>.makeStream(bufferingPolicy: .bufferingNewest(max(1, capacity)))
    }

    var droppedCount: Int { lock.withLock { dropped } }

    func now() -> Int64 { monoMs() }

    func record(_ kind: DiagnosticKind) {
        let ready: [CheckedContinuation<Void, Never>] = lock.withLock {
            seq += 1
            let event = DiagnosticEvent(
                seq: seq, wallMs: clock.nowMs(), monoMs: monoMs(), launch: launch,
                level: kind.level, area: kind.area, kind: kind)
            switch continuation.yield(event) {
            case .enqueued:
                return []
            case .dropped(let old):
                dropped += 1
                return settle(upTo: old.seq)
            case .terminated:
                dropped += 1
                return settle(upTo: event.seq)
            @unknown default:
                return []
            }
        }
        for waiter in ready { waiter.resume() }
    }

    /// Resumed once every event recorded before this call is handled or dropped.
    func barrier(_ waiter: CheckedContinuation<Void, Never>) {
        let now: Bool = lock.withLock {
            if settled >= seq { return true }
            waiters.append((seq, waiter))
            return false
        }
        if now { waiter.resume() }
    }

    /// The recorder is done with `seq`.
    func handled(_ seq: UInt64) {
        let ready = lock.withLock { settle(upTo: seq) }
        for waiter in ready { waiter.resume() }
    }

    func finish() {
        continuation.finish()
        let all = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            defer { waiters.removeAll() }
            return waiters.map(\.continuation)
        }
        for waiter in all { waiter.resume() }
    }

    /// Moves the settled mark up and takes the waiters it satisfies. Lock held.
    private func settle(upTo value: UInt64) -> [CheckedContinuation<Void, Never>] {
        settled = max(settled, value)
        let ready = waiters.filter { $0.upTo <= settled }.map(\.continuation)
        if !ready.isEmpty { waiters.removeAll { $0.upTo <= settled } }
        return ready
    }
}

/// The phone's diagnostic log: `record` is called from anywhere (the main actor included) and
/// returns at once; this actor batches events to a `DiagnosticStore`, keeps the last minutes
/// in memory for snapshots, and prunes. See docs/briefs/phase3-logs.md for the rules.
///
/// A snapshot is opened by an error-level event (`DiagnosticKind.level`) and holds the events
/// from `windowBeforeMs` before it until `windowAfterMs` after it on the monotonic clock, at
/// most `maxSnapshotEvents`; further errors inside the window join it. The newest
/// `maxSnapshots` are kept.
public actor DiagnosticLog {
    private struct OpenSnapshot {
        var token: Int
        var wallMs: Int64
        var trigger: DiagnosticCode
        var endMono: Int64
        var events: [DiagnosticEvent]
        /// Index of the first trigger in `events`; it moves down as older events are dropped.
        var triggerIndex: Int
    }

    private struct SnapshotHeader: Codable {
        var wallMs: Int64
        var trigger: DiagnosticCode
        var events: Int
        var complete: Bool
    }

    private struct SnapshotHeaderLine: Codable {
        var incident: SnapshotHeader
    }

    private struct ExportHeader: Codable {
        var format: String
        var source: String
        var app: DiagnosticVersion
        var build: DiagnosticVersion
        var os: DiagnosticVersion
        var exportedAtMs: Int64
        var launches: [String]
        var events: Int
        var skippedLines: Int
    }

    private struct ExportHeaderLine: Codable {
        var export: ExportHeader
    }

    /// Random per instance (per app launch).
    public nonisolated let launchId: String

    private nonisolated let intake: DiagnosticIntake
    private let store: DiagnosticStore
    private let clock: MeshClock
    private let config: DiagnosticLogConfig
    private let appInfo: DiagnosticAppInfo
    private let timeZone: TimeZone
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    private var pending: [DiagnosticEvent] = []
    private var recent = DiagnosticEventWindow()
    private var open: OpenSnapshot?
    private var nextToken = 0
    private var flushTimer: Task<Void, Never>?
    private var snapshotTimer: Task<Void, Never>?
    private var written = 0
    private var writeFailures = 0
    /// Events not written because the current segment hit the size cap.
    private var rollingDropped = 0
    /// Snapshot files this launch wrote, oldest write first (for pruning, see `pruneSnapshots`).
    private var writtenOrder: [String] = []
    /// The segment whose writes are paused by the size cap, until events belong to another one.
    private var pausedSegment: String?
    private var gateBusy = false
    private var gateWaiters: [CheckedContinuation<Void, Never>] = []

    /// - Parameters:
    ///   - clock: wall time for stamps and retention.
    ///   - monotonicMs: ms on a monotonic clock since launch, for snapshot windows.
    ///   - launchId: for tests; random by default (8 hex characters).
    public init(
        store: DiagnosticStore, clock: MeshClock = SystemClock(),
        monotonicMs: @escaping @Sendable () -> Int64 = DiagnosticLog.continuousMonotonicMs(),
        config: DiagnosticLogConfig = DiagnosticLogConfig(), appInfo: DiagnosticAppInfo? = nil,
        timeZone: TimeZone = .current, launchId: String? = nil
    ) {
        let launch = launchId ?? String(format: "%08x", UInt32.random(in: UInt32.min...UInt32.max))
        self.launchId = launch
        self.store = store
        self.clock = clock
        self.config = config
        self.appInfo = appInfo ?? .unknown
        self.timeZone = timeZone
        intake = DiagnosticIntake(launch: launch, capacity: config.streamCapacity, clock: clock, monoMs: monotonicMs)
        let stream = intake.stream
        let inbox = intake
        Task { [weak self] in
            for await event in stream {
                guard let self else { return }
                await self.process(event)
                inbox.handled(event.seq)
            }
        }
    }

    deinit {
        intake.finish()
        flushTimer?.cancel()
        snapshotTimer?.cancel()
    }

    /// Milliseconds since this call, on `ContinuousClock`.
    public static func continuousMonotonicMs() -> @Sendable () -> Int64 {
        let origin = ContinuousClock.now
        return {
            let d = ContinuousClock.now - origin
            return d.components.seconds * 1000 + d.components.attoseconds / 1_000_000_000_000_000
        }
    }

    // MARK: Recording

    /// Stamps and queues an event; never blocks on the actor or on I/O. Level and area come from the kind.
    public nonisolated func record(_ kind: DiagnosticKind) {
        intake.record(kind)
    }

    public nonisolated func record(_ kinds: [DiagnosticKind]) {
        for kind in kinds { intake.record(kind) }
    }

    // MARK: Consuming

    private func process(_ event: DiagnosticEvent) async {
        if let snapshot = open, event.monoMs > snapshot.endMono { await closeOpen() }
        recent.append(event, beforeMs: config.windowBeforeMs, cap: config.maxSnapshotEvents)
        pending.append(event)
        if open != nil {
            // Inside an open window: the event joins it (an error needs no snapshot of its own).
            open!.events.append(event)
            if open!.events.count > config.maxSnapshotEvents { trimOpen() }
        } else if event.level == .error {
            openSnapshot(for: event)
        }
        if pending.count >= config.batchEvents {
            await writePending()
        } else {
            armFlushTimer()
        }
    }

    /// Waits until every event recorded before this call has been handled.
    private func syncStream() async {
        await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
            intake.barrier(waiter)
        }
    }

    // MARK: Snapshots

    /// A full snapshot keeps its trigger, the errors that joined and what follows: it drops the
    /// oldest event from before the trigger, else the oldest non-error event after it, else the
    /// oldest event after it.
    private func trimOpen() {
        guard var snapshot = open, snapshot.events.count > 1 else { return }
        if snapshot.triggerIndex > 0 {
            snapshot.events.removeFirst()
            snapshot.triggerIndex -= 1
        } else {
            let from = snapshot.triggerIndex + 1
            let victim = snapshot.events[from...].firstIndex { $0.level != .error } ?? from
            snapshot.events.remove(at: victim)
        }
        open = snapshot
    }

    private func openSnapshot(for event: DiagnosticEvent) {
        let from = event.monoMs - config.windowBeforeMs
        let events = Array(recent.events.filter { $0.monoMs >= from }.suffix(config.maxSnapshotEvents))
        nextToken += 1
        open = OpenSnapshot(
            token: nextToken, wallMs: event.wallMs, trigger: event.kind.triggerCode,
            endMono: event.monoMs + config.windowAfterMs, events: events,
            triggerIndex: max(0, events.count - 1))
        scheduleSnapshotTimer(token: nextToken, afterMs: config.windowAfterMs)
    }

    private func scheduleSnapshotTimer(token: Int, afterMs: Int64) {
        snapshotTimer?.cancel()
        snapshotTimer = Task { [weak self, clock] in
            do { try await clock.sleep(forMs: afterMs) } catch { return }
            await self?.snapshotTimerFired(token: token)
        }
    }

    private func snapshotTimerFired(token: Int) async {
        guard open?.token == token else { return }
        await syncStream()
        guard let snapshot = open, snapshot.token == token else { return }
        let now = intake.now()
        if now >= snapshot.endMono {
            await closeOpen()
        } else {
            // The clocks disagree (a test, or a suspended phone): wait out the rest.
            scheduleSnapshotTimer(token: token, afterMs: snapshot.endMono - now)
        }
    }

    private func closeOpen() async {
        guard let snapshot = open else { return }
        open = nil
        snapshotTimer?.cancel()
        snapshotTimer = nil
        _ = await persist(snapshot, complete: true)
    }

    private func persist(_ snapshot: OpenSnapshot, complete: Bool) async -> DiagnosticSnapshotInfo? {
        let name = DiagnosticFiles.snapshotName(wallMs: snapshot.wallMs, trigger: snapshot.trigger)
        var data = Data()
        let header = SnapshotHeader(
            wallMs: snapshot.wallMs, trigger: snapshot.trigger, events: snapshot.events.count, complete: complete)
        if let line = try? encoder.encode(SnapshotHeaderLine(incident: header)) {
            data.append(line)
            data.append(0x0A)
        }
        for event in snapshot.events {
            guard let line = try? encoder.encode(event) else { continue }
            data.append(line)
            data.append(0x0A)
        }
        var info: DiagnosticSnapshotInfo?
        await withGate {
            do {
                try await store.replace(data, as: name)
                info = DiagnosticSnapshotInfo(
                    id: name, wallMs: snapshot.wallMs, trigger: snapshot.trigger.rawValue,
                    eventCount: snapshot.events.count, complete: complete)
                try await pruneSnapshots(keeping: name)
            } catch {
                writeFailures += 1
            }
        }
        return info
    }

    /// Keeps `maxSnapshots`, and never removes the one just written (`fresh`). Wall time cannot
    /// say which snapshot is oldest once the phone's clock was set back (the new ones then sort
    /// oldest), so the order is: files from earlier launches by their time stamp first, then this
    /// launch's own in the order they were written.
    private func pruneSnapshots(keeping fresh: String) async throws {
        writtenOrder.removeAll { $0 == fresh }
        writtenOrder.append(fresh)
        if writtenOrder.count > config.maxSnapshots + 1 { writtenOrder.removeFirst() }
        let files = try await store.list()
        let others = files.compactMap { file -> (name: String, wallMs: Int64)? in
            guard file.name != fresh, let parsed = DiagnosticFiles.parseSnapshotName(file.name) else { return nil }
            return (file.name, parsed.wallMs)
        }
        let mine = Set(writtenOrder)
        let earlier = others.filter { !mine.contains($0.name) }.sorted { $0.wallMs < $1.wallMs || ($0.wallMs == $1.wallMs && $0.name < $1.name) }
            .map(\.name)
        let own = writtenOrder.filter { name in name != fresh && others.contains { $0.name == name } }
        let room = max(0, config.maxSnapshots - 1)
        let order = earlier + own
        for name in order.prefix(max(0, order.count - room)) { try await store.remove(name) }
    }

    // MARK: Writing

    private func armFlushTimer() {
        guard flushTimer == nil else { return }
        flushTimer = Task { [weak self, clock, ms = config.batchIntervalMs] in
            do { try await clock.sleep(forMs: ms) } catch { return }
            await self?.flushTimerFired()
        }
    }

    private func flushTimerFired() async {
        flushTimer = nil
        await writePending()
    }

    private func writePending() async {
        flushTimer?.cancel()
        flushTimer = nil
        guard !pending.isEmpty else { return }
        let batch = pending
        pending.removeAll(keepingCapacity: true)
        await withGate { await writeBatch(batch) }
    }

    /// Serialises store writes: one at a time, in the order they were asked for. An actor
    /// method that awaits can be re-entered, so the gate keeps two writers from interleaving.
    private func withGate(_ body: () async -> Void) async {
        if gateBusy {
            await withCheckedContinuation { gateWaiters.append($0) }
        } else {
            gateBusy = true
        }
        await body()
        if gateWaiters.isEmpty {
            gateBusy = false
        } else {
            gateWaiters.removeFirst().resume()
        }
    }

    private func writeBatch(_ batch: [DiagnosticEvent]) async {
        var order: [String] = []
        var lines: [String: [Data]] = [:]
        for event in batch {
            guard var line = try? encoder.encode(event) else { continue }
            line.append(0x0A)
            let name = DiagnosticFiles.segmentName(wallMs: event.wallMs)
            if lines[name] == nil { order.append(name) }
            lines[name, default: []].append(line)
        }
        // Sizes on disk, kept up to date as this batch writes. Unknown (listing failed): no cap check.
        var sizes: [String: Int]?
        do {
            sizes = Dictionary(
                try await store.list().compactMap { file in
                    DiagnosticFiles.segmentStartMs(name: file.name) == nil ? nil : (file.name, file.size)
                }, uniquingKeysWith: { $1 })
        } catch {
            writeFailures += 1
        }
        var failed = false
        for name in order {
            var group = lines[name] ?? []
            if pausedSegment == name {
                rollingDropped += group.count
                continue
            }
            if var known = sizes {
                let budgetUsed = { (known: [String: Int]) in known.values.reduce(0, +) }
                let need = group.reduce(0) { $0 + $1.count }
                if budgetUsed(known) + need > config.maxSegmentBytes {
                    // Every other segment is a candidate, oldest name first; the current one is never
                    // removed. (Not only earlier names: after the wall clock was set back, the
                    // others all sort later than the current one.)
                    let older = known.keys.filter { $0 != name }
                        .sorted { (DiagnosticFiles.segmentStartMs(name: $0) ?? 0) < (DiagnosticFiles.segmentStartMs(name: $1) ?? 0) }
                    for old in older where budgetUsed(known) + need > config.maxSegmentBytes {
                        do {
                            try await store.remove(old)
                            known[old] = nil
                        } catch {
                            writeFailures += 1
                            failed = true
                        }
                    }
                }
                var room = config.maxSegmentBytes - budgetUsed(known)
                var fit = 0
                for line in group where line.count <= room {
                    room -= line.count
                    fit += 1
                }
                if fit < group.count {
                    rollingDropped += group.count - fit
                    group = Array(group.prefix(fit))
                    pausedSegment = name
                    intake.record(.rollingLogPaused)
                }
                sizes = known
            }
            guard !group.isEmpty else { continue }
            do {
                try await store.append(group.reduce(into: Data()) { $0.append($1) }, to: name)
                written += group.count
                sizes?[name, default: 0] += group.reduce(0) { $0 + $1.count }
            } catch {
                failed = true
                writeFailures += 1
            }
        }
        if !failed { await pruneSegments(protecting: Set(order)) }
    }

    /// `protecting` are the segments this batch wrote: a wall clock set back makes them sort
    /// oldest, and they must not be the ones retention or the cap removes.
    private func pruneSegments(protecting written: Set<String>) async {
        do {
            let segments = try await store.list().compactMap { file in
                DiagnosticFiles.segmentStartMs(name: file.name).map { (name: file.name, start: $0, size: file.size) }
            }.sorted { $0.start < $1.start }
            let cutoff = clock.nowMs() - config.retentionMs
            var kept = segments.filter { $0.start + DiagnosticFiles.hourMs >= cutoff || written.contains($0.name) }
            for segment in segments where segment.start + DiagnosticFiles.hourMs < cutoff && !written.contains(segment.name) {
                try await store.remove(segment.name)
            }
            var total = kept.reduce(0) { $0 + $1.size }
            while total > config.maxSegmentBytes, let index = kept.firstIndex(where: { !written.contains($0.name) }) {
                let oldest = kept.remove(at: index)
                try await store.remove(oldest.name)
                total -= oldest.size
            }
        } catch {
            writeFailures += 1
        }
    }

    // MARK: Public: control

    /// Writes everything waiting, and an open snapshot as it is, marked incomplete. Call it when
    /// the app goes to the background.
    public func flush() async {
        await syncStream()
        await writePending()
        if let snapshot = open { _ = await persist(snapshot, complete: false) }
        // `writePending` takes the batch and leaves; a write started earlier (the flush timer) may
        // still be in the gate. The gate is FIFO, so an empty turn returns after it.
        await withGate {}
    }

    /// A snapshot of the last `windowBeforeMs` (5 min), written at once and complete.
    @discardableResult
    public func saveSnapshot() async -> DiagnosticSnapshotInfo? {
        intake.record(.manualSnapshot)
        await syncStream()
        let from = intake.now() - config.windowBeforeMs
        let events = Array(recent.events.filter { $0.monoMs >= from }.suffix(config.maxSnapshotEvents))
        nextToken += 1
        let snapshot = OpenSnapshot(
            token: nextToken, wallMs: clock.nowMs(), trigger: DiagnosticCode("manual"), endMono: 0, events: events,
            triggerIndex: max(0, events.count - 1))
        await writePending()
        return await persist(snapshot, complete: true)
    }

    /// Deletes every file and forgets what is waiting or in memory. Logging goes on.
    public func deleteAll() async {
        await syncStream()
        flushTimer?.cancel()
        flushTimer = nil
        snapshotTimer?.cancel()
        snapshotTimer = nil
        pending.removeAll()
        recent.removeAll()
        open = nil
        pausedSegment = nil
        written = 0
        writeFailures = 0
        rollingDropped = 0
        writtenOrder.removeAll()
        await withGate {
            do { try await store.removeAll() } catch { writeFailures += 1 }
        }
    }

    public func counters() -> DiagnosticCounters {
        DiagnosticCounters(written: written, dropped: intake.droppedCount + rollingDropped, writeFailures: writeFailures)
    }

    // MARK: Public: reading

    /// Snapshots in the store, newest first. An open one appears once `flush()` has written it.
    public func snapshots() async -> [DiagnosticSnapshotInfo] {
        guard let files = try? await store.list() else { return [] }
        var infos: [DiagnosticSnapshotInfo] = []
        for file in files {
            guard let parsed = DiagnosticFiles.parseSnapshotName(file.name) else { continue }
            guard let data = try? await store.read(file.name) else { continue }
            let (header, _) = decodeSnapshot(data, headerOnly: true)
            infos.append(DiagnosticSnapshotInfo(
                id: file.name, wallMs: parsed.wallMs, trigger: parsed.trigger,
                eventCount: header?.events ?? 0, complete: header?.complete ?? false))
        }
        return infos.sorted { $0.wallMs > $1.wallMs || ($0.wallMs == $1.wallMs && $0.id > $1.id) }
    }

    /// The events of one snapshot, oldest first; nil if there is no such snapshot.
    public func events(inSnapshot id: String) async -> DiagnosticReadResult? {
        guard DiagnosticFiles.parseSnapshotName(id) != nil, let data = try? await store.read(id) else { return nil }
        return decodeSnapshot(data, headerOnly: false).1
    }

    /// The rolling log, oldest first (the newest `limit` if given). Includes events not yet written.
    public func rollingEvents(limit: Int? = nil) async -> DiagnosticReadResult {
        await syncStream()
        await writePending()
        await withGate {}
        guard let files = try? await store.list() else { return DiagnosticReadResult() }
        let names = files.map(\.name).filter { DiagnosticFiles.segmentStartMs(name: $0) != nil }.sorted()
        var result = DiagnosticReadResult()
        for name in names {
            guard let data = try? await store.read(name) else { continue }
            let (events, skipped) = decodeLines(data)
            result.events.append(contentsOf: events)
            result.skippedLines += skipped
        }
        if let limit, result.events.count > limit { result.events = Array(result.events.suffix(max(0, limit))) }
        return result
    }

    /// Writes `url`: one header line (app, OS, export time, launch ids, counts), then the events as
    /// JSON Lines. Throws if the source does not exist or the file cannot be written.
    @discardableResult
    public func export(_ source: DiagnosticExportSource = .rolling, to url: URL) async throws -> DiagnosticExportResult {
        let read: DiagnosticReadResult
        let sourceName: String
        switch source {
        case .rolling:
            read = await rollingEvents()
            sourceName = "rolling"
        case .snapshot(let id):
            guard let result = await events(inSnapshot: id) else { throw DiagnosticStoreError.notFound }
            read = result
            sourceName = "incident"
        }
        var launches: [String] = []
        for event in read.events where !launches.contains(event.launch) { launches.append(event.launch) }
        let header = ExportHeader(
            format: "meshkit-diagnostics-1", source: sourceName, app: appInfo.appVersion, build: appInfo.build,
            os: appInfo.os, exportedAtMs: clock.nowMs(), launches: launches, events: read.events.count,
            skippedLines: read.skippedLines)
        var data = try encoder.encode(ExportHeaderLine(export: header))
        data.append(0x0A)
        for event in read.events {
            data.append(try encoder.encode(event))
            data.append(0x0A)
        }
        try data.write(to: url, options: .atomic)
        return DiagnosticExportResult(events: read.events.count, skippedLines: read.skippedLines)
    }

    // MARK: Decoding

    private func decodeLines(_ data: Data, skipFirst: Bool = false) -> ([DiagnosticEvent], Int) {
        var events: [DiagnosticEvent] = []
        var skipped = 0
        var first = true
        for line in data.split(separator: 0x0A, omittingEmptySubsequences: true) {
            if first, skipFirst {
                first = false
                continue
            }
            first = false
            if let event = try? decoder.decode(DiagnosticEvent.self, from: Data(line)) {
                events.append(event)
            } else {
                skipped += 1
            }
        }
        return (events, skipped)
    }

    /// A snapshot file: a header line, then events. A damaged header costs the header only.
    private func decodeSnapshot(_ data: Data, headerOnly: Bool) -> (SnapshotHeader?, DiagnosticReadResult) {
        guard let firstEnd = data.firstIndex(of: 0x0A) ?? (data.isEmpty ? nil : data.endIndex) else {
            return (nil, DiagnosticReadResult())
        }
        let headerLine = data[data.startIndex..<firstEnd]
        let header = (try? decoder.decode(SnapshotHeaderLine.self, from: Data(headerLine)))?.incident
        if headerOnly { return (header, DiagnosticReadResult()) }
        if header == nil {
            // No readable header: count the line as skipped, read the rest.
            let (events, skipped) = decodeLines(data, skipFirst: true)
            return (nil, DiagnosticReadResult(events: events, skippedLines: skipped + 1))
        }
        let (events, skipped) = decodeLines(data, skipFirst: true)
        return (header, DiagnosticReadResult(events: events, skippedLines: skipped))
    }
}
