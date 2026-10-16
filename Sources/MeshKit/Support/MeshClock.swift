import Foundation

/// Injectable time source so backoff, timeouts and receipt batching are testable
/// without real waiting. Everything in MeshKit that sleeps or stamps time uses this.
public protocol MeshClock: Sendable {
    /// Wall clock, ms since the Unix epoch (what goes into `sent_at_ms`).
    func nowMs() -> Int64
    /// Suspends for `ms`. Throws `CancellationError` if the task is cancelled.
    func sleep(forMs ms: Int64) async throws
    /// Suspends until `nowMs()` reaches `deadline`; returns at once if it already has.
    /// Prefer it over `sleep(forMs: deadline - nowMs())`: a clock move between that read and
    /// the sleep would land the wake late by the size of the move.
    func sleep(untilMs deadline: Int64) async throws
}

public extension MeshClock {
    /// Default for conformers written before `sleep(untilMs:)` existed (additive API): a relative
    /// sleep from this read, so a clock move between the read and the sleep still lands late, but
    /// only by the microseconds of this call on a real clock. Clocks that tests move implement it.
    func sleep(untilMs deadline: Int64) async throws {
        // Compare before subtracting: `deadline - now` overflows for a deadline near `Int64.min`.
        let now = nowMs()
        guard deadline > now else { return }
        try await sleep(forMs: deadline - now)
    }
}

/// The real clock (`sleep(untilMs:)` is the protocol default).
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
