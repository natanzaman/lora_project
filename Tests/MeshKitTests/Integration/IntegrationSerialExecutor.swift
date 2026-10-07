import Darwin
import Foundation

/// While installed, every job the Swift runtime hands its global executor (tasks, default
/// actors, `Task.sleep` wake-ups) runs on one serial queue, in FIFO order, so the mesh has
/// no thread contention and `IntegrationMesh.quiesce` can tell exactly when nothing is left
/// to run instead of guessing from a quiet stretch of wall time.
///
/// It uses the runtime's `swift_task_enqueueGlobal_hook` and
/// `swift_task_enqueueGlobalWithDelay_hook` (exported, but not public API; the same hooks
/// back swift-concurrency-extras' `withMainSerialExecutor`). If either symbol is missing,
/// `isAvailable` is false, nothing is installed and `quiesce` falls back to timed polling.
/// Installs are counted, so concurrent soak runs share one install.
final class IntegrationSerialExecutor: SerialExecutor, @unchecked Sendable {
    static let shared = IntegrationSerialExecutor()

    private typealias Original = @convention(thin) (UnownedJob) -> Void
    private typealias Hook = @convention(thin) (UnownedJob, Original) -> Void
    private typealias OriginalDelay = @convention(thin) (UInt64, UnownedJob) -> Void
    private typealias DelayHook = @convention(thin) (UInt64, UnownedJob, OriginalDelay) -> Void

    private static let handle = dlopen(nil, RTLD_NOW)
    private static let enqueueHook = dlsym(handle, "swift_task_enqueueGlobal_hook")?
        .assumingMemoryBound(to: Hook?.self)
    private static let delayHook = dlsym(handle, "swift_task_enqueueGlobalWithDelay_hook")?
        .assumingMemoryBound(to: DelayHook?.self)

    static var isAvailable: Bool { enqueueHook != nil && delayHook != nil }

    private let queue = DispatchQueue(label: "meshkit.integration.serial")
    private let lock = NSLock()
    private var installs = 0
    /// Jobs on the queue that have not started.
    private var queued = 0
    /// Tasks inside `waitUntilIdle`; each is running or queued behind its own yield.
    private var idleWaiters = 0

    var isInstalled: Bool { lock.withLock { installs > 0 } }

    /// Runs `body` with every task in the process on the serial queue.
    static func run<T>(_ body: () async throws -> T) async rethrows -> T {
        guard isAvailable else { return try await body() }
        shared.install()
        // The current task moves onto the queue at its next suspension.
        await Task.yield()
        do {
            let result = try await body()
            shared.uninstall()
            return result
        } catch {
            shared.uninstall()
            throw error
        }
    }

    private func install() {
        lock.withLock {
            installs += 1
            guard installs == 1 else { return }
            Self.enqueueHook?.pointee = { job, _ in IntegrationSerialExecutor.shared.schedule(job) }
            Self.delayHook?.pointee = { delay, job, _ in IntegrationSerialExecutor.shared.schedule(job, afterNs: delay) }
        }
    }

    private func uninstall() {
        lock.withLock {
            installs -= 1
            guard installs == 0 else { return }
            Self.enqueueHook?.pointee = nil
            Self.delayHook?.pointee = nil
        }
    }

    func enqueue(_ job: consuming ExecutorJob) {
        schedule(UnownedJob(job))
    }

    private func schedule(_ job: UnownedJob) {
        lock.withLock { queued += 1 }
        queue.async { [self] in
            lock.withLock { queued -= 1 }
            job.runSynchronously(on: asUnownedSerialExecutor())
        }
    }

    /// A sleeping task is not runnable, so it is not counted until its timer fires.
    private func schedule(_ job: UnownedJob, afterNs delay: UInt64) {
        DispatchQueue.global().asyncAfter(deadline: .now() + .nanoseconds(Int(min(delay, UInt64(Int.max))))) { [self] in
            schedule(job)
        }
    }

    /// Yields until no job is queued except other tasks waiting here (they only poll), so
    /// every task the caller's last action made runnable has run to its next suspension.
    /// False if that took longer than `timeoutNs` of wall time (something keeps re-queuing).
    func waitUntilIdle(timeoutNs: UInt64 = 10_000_000_000) async -> Bool {
        lock.withLock { idleWaiters += 1 }
        defer { lock.withLock { idleWaiters -= 1 } }
        let start = DispatchTime.now().uptimeNanoseconds
        while true {
            await Task.yield()
            if lock.withLock({ queued <= idleWaiters - 1 }) { return true }
            if DispatchTime.now().uptimeNanoseconds - start > timeoutNs { return false }
        }
    }
}
