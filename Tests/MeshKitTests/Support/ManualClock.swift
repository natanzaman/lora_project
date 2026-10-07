import Foundation
@testable import MeshKit

/// Deterministic `MeshClock` for tests: time only moves when `advance` is called.
///
/// Typical use: start the code under test, `await clock.waitForSleepers(1)` so you
/// know it is parked on the clock, then `await clock.advance(byMs:)`.
final class ManualClock: MeshClock, @unchecked Sendable {
    private struct Sleeper {
        var id: Int
        var deadline: Int64
        var continuation: CheckedContinuation<Void, Error>
    }

    private let lock = NSLock()
    private var now: Int64
    private var nextId = 0
    private var sleepers: [Sleeper] = []

    init(startMs: Int64 = 1_700_000_000_000) {
        now = startMs
    }

    func nowMs() -> Int64 {
        lock.lock(); defer { lock.unlock() }
        return now
    }

    /// Number of tasks currently suspended in `sleep`.
    var sleeperCount: Int {
        lock.lock(); defer { lock.unlock() }
        return sleepers.count
    }

    func sleep(forMs ms: Int64) async throws {
        if ms <= 0 { return }
        let id: Int = {
            lock.lock(); defer { lock.unlock() }
            nextId += 1
            return nextId
        }()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                lock.lock()
                if Task.isCancelled {
                    lock.unlock()
                    c.resume(throwing: CancellationError())
                    return
                }
                sleepers.append(Sleeper(id: id, deadline: now + ms, continuation: c))
                lock.unlock()
            }
        } onCancel: {
            lock.lock()
            let hit = sleepers.firstIndex { $0.id == id }.map { sleepers.remove(at: $0) }
            lock.unlock()
            hit?.continuation.resume(throwing: CancellationError())
        }
    }

    /// Moves time forward, waking sleepers in deadline order, one at a time, with
    /// `Task.yield()` between wakes so each woken task can run (and maybe sleep
    /// again) before the next one fires.
    func advance(byMs ms: Int64) async {
        let target = nowMs() + ms
        while true {
            let due: Sleeper? = {
                lock.lock(); defer { lock.unlock() }
                guard let i = sleepers.indices.filter({ sleepers[$0].deadline <= target })
                    .min(by: { (sleepers[$0].deadline, sleepers[$0].id) < (sleepers[$1].deadline, sleepers[$1].id) })
                else { return nil }
                let s = sleepers.remove(at: i)
                now = max(now, s.deadline)
                return s
            }()
            guard let due else { break }
            due.continuation.resume()
            for _ in 0..<20 { await Task.yield() }
        }
        lock.lock(); now = max(now, target); lock.unlock()
        for _ in 0..<20 { await Task.yield() }
    }

    /// Polls (yielding) until at least `count` tasks are parked in `sleep`.
    /// Fails the wait after ~2 s of real time so a broken test cannot hang.
    @discardableResult
    func waitForSleepers(_ count: Int = 1) async -> Bool {
        for _ in 0..<2000 {
            if sleeperCount >= count { return true }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        return false
    }
}

/// Polls `condition` (yielding real time) until it holds or ~2 s pass.
func eventually(_ condition: @Sendable () async -> Bool) async -> Bool {
    for _ in 0..<2000 {
        if await condition() { return true }
        try? await Task.sleep(nanoseconds: 1_000_000)
    }
    return false
}
