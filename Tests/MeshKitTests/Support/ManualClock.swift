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
        var rank: Int
        var continuation: CheckedContinuation<Void, Error>
    }

    /// Orders sleepers that share a deadline in `wakeNext` (lower first, then by id).
    /// Bind it around the code that starts a component's tasks: unstructured and
    /// child tasks inherit it, so the tie-break no longer depends on which task
    /// happened to call `sleep` first.
    @TaskLocal static var rank = 0

    private let lock = NSLock()
    private var now: Int64
    private var nextId = 0
    private var sleepers: [Sleeper] = []

    init(startMs: Int64 = 1_700_000_000_000) {
        now = startMs
    }

    func nowMs() -> Int64 {
        let rank = Self.rank
        lock.lock(); defer { lock.unlock() }
        fireTouchJump(rank: rank)
        return now
    }

    /// One-shot jump armed by `jumpAtFirstTouch`.
    private var touchJump: (rank: Int, ms: Int64)?

    /// One-shot: the first `nowMs()` read or `sleep` call made by a task whose `ManualClock.rank`
    /// is `rank` first moves time forward by `ms`, waking nobody. It stands for a test's `advance`
    /// that lands before a timer task (started under that rank) first touches the clock.
    func jumpAtFirstTouch(byMs ms: Int64, rank: Int) {
        lock.withLock { touchJump = (rank, ms) }
    }

    /// Call with the lock held.
    private func fireTouchJump(rank: Int) {
        guard let jump = touchJump, jump.rank == rank else { return }
        touchJump = nil
        now += jump.ms
    }

    /// Number of tasks currently suspended in `sleep`.
    var sleeperCount: Int {
        lock.lock(); defer { lock.unlock() }
        return sleepers.count
    }

    /// Earliest deadline of a parked task, if any.
    var nextDeadline: Int64? {
        lock.lock(); defer { lock.unlock() }
        return sleepers.map(\.deadline).min()
    }

    /// Whether a task is parked with exactly this deadline, from a `sleep` call made after
    /// `registrations` read `after`.
    func hasSleeper(at deadline: Int64, after registration: Int = 0) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return sleepers.contains { $0.deadline == deadline && $0.id > registration }
    }

    /// Polls until a task is parked from a `sleep` call made after `registrations` read `registration`.
    @discardableResult
    func waitForSleeper(after registration: Int) async -> Bool {
        await eventually { self.hasSleeper(after: registration) }
    }

    /// Whether a task is parked from a `sleep` call made after `registrations` read `registration`.
    func hasSleeper(after registration: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return sleepers.contains { $0.id > registration }
    }

    /// Polls until a task is parked with exactly `deadline`. For a timer armed in a task of its
    /// own, which registers a moment after the state that announces it: an `advance` before then
    /// wakes nothing, and the timer later parks against the moved clock.
    ///
    /// Pass `after` (`registrations` read before the poke that makes a loop re-park) when the
    /// old park has the same deadline: until the new one registers, the loop is still running and
    /// may be between reading the clock and calling `sleep`, so an `advance` then makes it late.
    @discardableResult
    func waitForSleeper(at deadline: Int64, after registration: Int = 0) async -> Bool {
        await eventually { self.hasSleeper(at: deadline, after: registration) }
    }

    /// Total `sleep` calls so far; it changes whenever a task re-parks.
    var registrations: Int {
        lock.lock(); defer { lock.unlock() }
        return nextId
    }

    /// Wakes exactly one sleeper, the earliest by (deadline, rank, id), if its deadline
    /// is at most `limit`; time moves to that deadline. No yielding: the caller decides
    /// how long to let the woken task run.
    @discardableResult
    func wakeNext(upTo limit: Int64) -> Bool {
        let due: Sleeper? = {
            lock.lock(); defer { lock.unlock() }
            guard let i = sleepers.indices.filter({ sleepers[$0].deadline <= limit })
                .min(by: { Self.wakesFirst(sleepers[$0], sleepers[$1]) })
            else { return nil }
            let s = sleepers.remove(at: i)
            now = max(now, s.deadline)
            return s
        }()
        due?.continuation.resume()
        return due != nil
    }

    /// The wake order of both `wakeNext` and `advance`.
    private static func wakesFirst(_ x: Sleeper, _ y: Sleeper) -> Bool {
        (x.deadline, x.rank, x.id) < (y.deadline, y.rank, y.id)
    }

    /// Moves time to `ms` without waking anyone; the caller has woken every sleeper due before it.
    func jump(toMs ms: Int64) {
        lock.lock(); defer { lock.unlock() }
        now = max(now, ms)
    }

    /// One-shot hook run at the start of the next `sleep` call, before it registers: it stands
    /// for whatever happens between the caller's last clock read and its sleep (a clock move, or
    /// a test's `advance` that lands first). Set it with `beforeNextSleep(_:)`.
    private var sleepHook: (@Sendable () async -> Void)?

    /// Runs `hook` once, at the start of the next `sleep(forMs:)` or `sleep(untilMs:)`.
    func beforeNextSleep(_ hook: @escaping @Sendable () async -> Void) {
        lock.withLock { sleepHook = hook }
    }

    /// Jumps left for `jumpBeforeEachSleep`, and their size.
    private var sleepJumps: (count: Int, ms: Int64)?

    /// The next `count` `sleep` calls each first move time forward by `ms`, waking nobody, before
    /// they register. Counted under the lock, so sleeps that start together each get one (a chain
    /// of `beforeNextSleep` hooks would let a concurrent sleep slip between two of them).
    func jumpBeforeEachSleep(count: Int, byMs ms: Int64) {
        lock.withLock { sleepJumps = count > 0 ? (count, ms) : nil }
    }

    private func runSleepHook() async {
        let rank = Self.rank
        lock.withLock {
            fireTouchJump(rank: rank)
            if let jump = sleepJumps {
                now += jump.ms
                sleepJumps = jump.count > 1 ? (jump.count - 1, jump.ms) : nil
            }
        }
        let hook: (@Sendable () async -> Void)? = lock.withLock {
            defer { sleepHook = nil }
            return sleepHook
        }
        await hook?()
    }

    /// A sleep that registers nothing returns before the hooks: a one-shot hook or jump is for
    /// the next sleep that actually waits.
    func sleep(forMs ms: Int64) async throws {
        if ms <= 0 { return }
        await runSleepHook()
        // Relative: the deadline is `now + ms` with `now` read when the sleeper registers.
        try await register { now in now + ms }
    }

    func sleep(untilMs deadline: Int64) async throws {
        // Read without firing `jumpAtFirstTouch`: an already-due sleep is not a touch.
        if deadline <= lock.withLock({ now }) { return }
        await runSleepHook()
        // Absolute: registered at exactly `deadline`, or no wait when it is already due.
        try await register { now in deadline > now ? deadline : nil }
    }

    /// Parks the caller at `deadline(now)`, `now` read under the lock as it registers; a nil
    /// deadline returns at once.
    private func register(_ deadline: @escaping (Int64) -> Int64?) async throws {
        let rank = Self.rank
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
                guard let at = deadline(now) else {
                    lock.unlock()
                    c.resume()
                    return
                }
                sleepers.append(Sleeper(id: id, deadline: at, rank: rank, continuation: c))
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
                    .min(by: { Self.wakesFirst(sleepers[$0], sleepers[$1]) })
                else { return nil }
                let s = sleepers.remove(at: i)
                now = max(now, s.deadline)
                return s
            }()
            guard let due else { break }
            due.continuation.resume()
            for _ in 0..<20 { await Task.yield() }
        }
        lock.withLock { now = max(now, target) }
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
