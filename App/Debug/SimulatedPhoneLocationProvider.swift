#if DEBUG
import Foundation
import MeshKit

/// A fixed phone position for the simulated run (the Simulator has no GPS, and a simulated run
/// must not use the real one). Reports a fix every 5 s while started.
final class SimulatedPhoneLocationProvider: PhoneLocationProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var subscribers: [Int: AsyncStream<LocationFix>.Continuation] = [:]
    private var nextId = 0
    private var task: Task<Void, Never>?

    func start() async {
        lock.withLock {
            guard task == nil else { return }
            task = Task { [weak self] in
                while !Task.isCancelled {
                    self?.emit()
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                }
            }
        }
    }

    func stop() async {
        lock.withLock {
            task?.cancel()
            task = nil
        }
    }

    func fixes() async -> AsyncStream<LocationFix> {
        var continuation: AsyncStream<LocationFix>.Continuation!
        let stream = AsyncStream<LocationFix> { continuation = $0 }
        let id = lock.withLock { () -> Int in
            let id = nextId
            nextId += 1
            subscribers[id] = continuation
            return id
        }
        continuation.onTermination = { [weak self] _ in
            self?.lock.withLock { _ = self?.subscribers.removeValue(forKey: id) }
        }
        return stream
    }

    private func emit() {
        let fix = LocationFix(
            lat: 37.7752, lng: -122.4189, altitudeM: 12, accuracyM: 8,
            fixTimeMs: SystemClock().nowMs(), source: .phone)
        let targets = lock.withLock { Array(subscribers.values) }
        for continuation in targets { continuation.yield(fix) }
    }
}
#endif
