import Foundation

/// Where a `LocationFix` came from.
public enum LocationSourceKind: String, Sendable, Codable, Equatable {
    /// The paired node's own GPS, while `LocationPolicy` lets it feed (the phone's GPS is then off).
    case node
    /// The phone's GPS: at launch, and whenever the radio's position is not usable.
    case phone
}

/// One fix of "my location", whichever device produced it.
public struct LocationFix: Sendable, Equatable, Codable {
    public var lat: Double
    public var lng: Double
    public var altitudeM: Double?
    /// Horizontal accuracy in metres, when the source knows it (for a node fix, `NodeLocationSource`
    /// fills it from the node's coarse accuracy, `NodePosition.coarseAccuracyM`).
    public var accuracyM: Double?
    /// When the fix was taken, ms since epoch; the receive time when the source had no better.
    public var fixTimeMs: Int64
    public var source: LocationSourceKind
    /// Set for node fixes.
    public var nodeNum: UInt32?
    /// The node's Meshtastic position precision (bits kept of lat/lng), for node fixes that report
    /// one; nil otherwise. Rule 6 checks it rather than `accuracyM`, which depends on the latitude.
    public var precisionBits: UInt32?

    public init(
        lat: Double, lng: Double, altitudeM: Double? = nil, accuracyM: Double? = nil,
        fixTimeMs: Int64 = 0, source: LocationSourceKind, nodeNum: UInt32? = nil, precisionBits: UInt32? = nil
    ) {
        self.lat = lat
        self.lng = lng
        self.altitudeM = altitudeM
        self.accuracyM = accuracyM
        self.fixTimeMs = fixTimeMs
        self.source = source
        self.nodeNum = nodeNum
        self.precisionBits = precisionBits
    }
}

/// Something that can produce "my location". `LocationSourceSelector` starts the node source for
/// its whole run (watching the radio's fixes costs nothing) and the phone source only while it feeds.
public protocol LocationSource: Sendable {
    var kind: LocationSourceKind { get }
    /// Idempotent.
    func start() async
    /// Idempotent.
    func stop() async
    /// Each call returns an independent stream; it only yields while started.
    func fixes() async -> AsyncStream<LocationFix>
}

/// What a real phone GPS adapter (CoreLocation, Phase 3 app work) implements; MeshKit
/// itself never imports CoreLocation. Fixes carry `source == .phone` and no `nodeNum`.
public protocol PhoneLocationProvider: Sendable {
    func start() async
    func stop() async
    func fixes() async -> AsyncStream<LocationFix>
}

// MARK: - Internal helpers

/// Multicast for `AsyncStream`: every `subscribe` gets an independent stream, so
/// several consumers can listen to one producer.
final class LocationFanOut<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var subscribers: [Int: AsyncStream<T>.Continuation] = [:]
    private var nextId = 0

    /// `initial` is delivered first, before any later `yield` (so a caller that
    /// reads state and subscribes in one actor turn cannot miss an update).
    func subscribe(initial: T? = nil) -> AsyncStream<T> {
        var continuation: AsyncStream<T>.Continuation!
        let stream = AsyncStream<T> { continuation = $0 }
        if let initial { continuation.yield(initial) }
        lock.lock()
        let id = nextId
        nextId += 1
        subscribers[id] = continuation
        lock.unlock()
        continuation.onTermination = { [weak self] _ in self?.remove(id) }
        return stream
    }

    /// Live subscriptions (tests use it to prove a cancelled consumer really unsubscribed).
    var subscriberCount: Int {
        lock.lock(); defer { lock.unlock() }
        return subscribers.count
    }

    func yield(_ value: T) {
        lock.lock()
        let targets = Array(subscribers.values)
        lock.unlock()
        for c in targets { c.yield(value) }
    }

    private func remove(_ id: Int) {
        lock.lock()
        subscribers[id] = nil
        lock.unlock()
    }
}

/// Runs async operations strictly one after another in call order. Actors are
/// re-entrant at every `await`, and sources' start/stop are async, so transitions
/// would otherwise interleave (a stop landing between a start's call and return).
actor LocationSerialQueue {
    private var tail: Task<Void, Never>?

    func run(_ operation: @escaping @Sendable () async -> Void) async {
        let previous = tail
        let task = Task {
            await previous?.value
            await operation()
        }
        tail = task
        await task.value
    }
}
