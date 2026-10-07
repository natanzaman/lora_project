import Foundation

/// Injectable time source so backoff, timeouts and receipt batching are testable
/// without real waiting. Everything in MeshKit that sleeps or stamps time uses this.
public protocol MeshClock: Sendable {
    /// Wall clock, ms since the Unix epoch (what goes into `sent_at_ms`).
    func nowMs() -> Int64
    /// Suspends for `ms`. Throws `CancellationError` if the task is cancelled.
    func sleep(forMs ms: Int64) async throws
}

/// The real clock.
public struct SystemClock: MeshClock {
    public init() {}

    public func nowMs() -> Int64 {
        Int64((Date().timeIntervalSince1970 * 1000).rounded(.down))
    }

    public func sleep(forMs ms: Int64) async throws {
        guard ms > 0 else { return }
        try await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000)
    }
}
