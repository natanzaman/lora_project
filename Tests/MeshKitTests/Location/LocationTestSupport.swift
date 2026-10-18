import Foundation
@testable import MeshKit

/// Collects everything a stream yields so tests can assert on it afterwards.
final class LocationCollector<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [T] = []
    private var task: Task<Void, Never>?

    init(_ stream: AsyncStream<T>) {
        task = Task { [weak self] in
            for await item in stream {
                self?.append(item)
            }
        }
    }

    deinit { task?.cancel() }

    private func append(_ item: T) {
        lock.lock(); storage.append(item); lock.unlock()
    }

    var items: [T] {
        lock.lock(); defer { lock.unlock() }
        return storage
    }

    func cancel() { task?.cancel() }
}

/// Counts running sources across both fakes so a test can assert they never overlap.
final class LocationRunTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var running = 0
    private(set) var maxRunning = 0

    func began() {
        lock.lock(); running += 1; maxRunning = max(maxRunning, running); lock.unlock()
    }

    func ended() {
        lock.lock(); running -= 1; lock.unlock()
    }

    var currentlyRunning: Int {
        lock.lock(); defer { lock.unlock() }
        return running
    }

    var peak: Int {
        lock.lock(); defer { lock.unlock() }
        return maxRunning
    }
}

/// A `LocationSource` that records every start/stop call. `emit` yields regardless of
/// state, so tests can simulate a late fix from a source that was just stopped.
final class LocationFakeSource: LocationSource, @unchecked Sendable {
    let kind: LocationSourceKind
    private let tracker: LocationRunTracker
    /// Suspension points inside start/stop, to widen actor re-entrancy windows.
    private let yieldsInCalls: Int
    private let fanOut = LocationFanOut<LocationFix>()
    private let lock = NSLock()
    private var log: [String] = []
    private var isRunning = false
    private var redundant = 0

    init(kind: LocationSourceKind, tracker: LocationRunTracker, yieldsInCalls: Int = 0) {
        self.kind = kind
        self.tracker = tracker
        self.yieldsInCalls = yieldsInCalls
    }

    func start() async {
        record("start", expectRunning: false)
        tracker.began()
        for _ in 0..<yieldsInCalls { await Task.yield() }
        lock.withLock { isRunning = true }
    }

    func stop() async {
        record("stop", expectRunning: true)
        for _ in 0..<yieldsInCalls { await Task.yield() }
        await waitForStopGate()
        lock.withLock { isRunning = false }
        tracker.ended()
    }

    private var stopGateClosed = false
    private var stopWaiters: [CheckedContinuation<Void, Never>] = []

    /// From now on `stop()` does not finish until `openStopGate()`.
    func closeStopGate() {
        lock.withLock { stopGateClosed = true }
    }

    func openStopGate() {
        let waiters = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            stopGateClosed = false
            defer { stopWaiters.removeAll() }
            return stopWaiters
        }
        for waiter in waiters { waiter.resume() }
    }

    /// A `stop()` is parked at the gate.
    var stopIsWaiting: Bool {
        lock.withLock { !stopWaiters.isEmpty }
    }

    private func waitForStopGate() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let parked = lock.withLock { () -> Bool in
                guard stopGateClosed else { return false }
                stopWaiters.append(continuation)
                return true
            }
            if !parked { continuation.resume() }
        }
    }

    /// Started and not yet stopped.
    var running: Bool {
        lock.withLock { isRunning }
    }

    func fixes() async -> AsyncStream<LocationFix> { fanOut.subscribe() }

    func emit(_ fix: LocationFix) { fanOut.yield(fix) }

    private func record(_ call: String, expectRunning: Bool) {
        lock.lock()
        log.append(call)
        if isRunning != expectRunning { redundant += 1 }
        lock.unlock()
    }

    /// Every start/stop call in order.
    var calls: [String] {
        lock.lock(); defer { lock.unlock() }
        return log
    }

    /// start while running or stop while stopped (the selector must never do this).
    var redundantCalls: Int {
        lock.lock(); defer { lock.unlock() }
        return redundant
    }
}

/// A `PhoneLocationProvider` that records start/stop calls.
final class LocationFakeProvider: PhoneLocationProvider, @unchecked Sendable {
    private let fanOut = LocationFanOut<LocationFix>()
    private let lock = NSLock()
    private var log: [String] = []
    private let yieldsInCalls: Int

    init(yieldsInCalls: Int = 0) { self.yieldsInCalls = yieldsInCalls }

    func start() async {
        lock.withLock { log.append("start") }
        for _ in 0..<yieldsInCalls { await Task.yield() }
    }

    func stop() async {
        lock.withLock { log.append("stop") }
        for _ in 0..<yieldsInCalls { await Task.yield() }
    }

    func fixes() async -> AsyncStream<LocationFix> { fanOut.subscribe() }

    func emit(_ fix: LocationFix) { fanOut.yield(fix) }

    var calls: [String] {
        lock.lock(); defer { lock.unlock() }
        return log
    }

    var subscriberCount: Int { fanOut.subscriberCount }
}

/// Stands in for the Session's position stream.
final class LocationPositionFeed: @unchecked Sendable {
    private let fanOut = LocationFanOut<NodePosition>()
    private let lock = NSLock()
    private var subscribeCalls = 0
    private var nodeNum: UInt32?

    init(myNodeNum: UInt32? = nil) { nodeNum = myNodeNum }

    func subscribe() -> AsyncStream<NodePosition> {
        lock.lock(); subscribeCalls += 1; lock.unlock()
        return fanOut.subscribe()
    }

    func emit(_ position: NodePosition) { fanOut.yield(position) }

    var subscriptions: Int {
        lock.lock(); defer { lock.unlock() }
        return subscribeCalls
    }

    var liveSubscribers: Int { fanOut.subscriberCount }

    func setMyNodeNum(_ value: UInt32?) {
        lock.lock(); nodeNum = value; lock.unlock()
    }

    func currentNodeNum() -> UInt32? {
        lock.lock(); defer { lock.unlock() }
        return nodeNum
    }

    func makeSource(clock: MeshClock) -> NodeLocationSource {
        NodeLocationSource(
            positions: { self.subscribe() },
            myNodeNum: { self.currentNodeNum() },
            clock: clock
        )
    }
}

func locationPosition(
    _ node: UInt32, lat: Double = 10, lng: Double = 20, alt: Double? = nil,
    fixTimeMs: Int64 = 0, receivedAtMs: Int64 = 0, precisionBits: UInt32 = 0, gpsTimestampMs: Int64? = nil,
    origin: PositionOrigin = .packet
) -> NodePosition {
    NodePosition(
        nodeNum: node, lat: lat, lng: lng, altitudeM: alt,
        fixTimeMs: fixTimeMs, receivedAtMs: receivedAtMs, precisionBits: precisionBits,
        gpsTimestampMs: gpsTimestampMs, origin: origin
    )
}

func locationFix(
    _ source: LocationSourceKind, lat: Double = 1, lng: Double = 2, timeMs: Int64 = 1
) -> LocationFix {
    LocationFix(
        lat: lat, lng: lng, fixTimeMs: timeMs, source: source,
        nodeNum: source == .node ? 7 : nil
    )
}
