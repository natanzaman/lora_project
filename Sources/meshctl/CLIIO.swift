import Darwin
import Dispatch
import Foundation
import MeshKit

/// Where a command writes. Data goes to stdout, diagnostics to stderr, and both
/// are flushed per line so a pipe (or Ctrl-C) never loses output.
protocol CLIOutput: Sendable {
    func out(_ line: String)
    func err(_ line: String)
}

final class CLIStandardOutput: CLIOutput, @unchecked Sendable {
    private let lock = NSLock()

    func out(_ line: String) { write(line, to: stdout) }
    func err(_ line: String) { write(line, to: stderr) }

    private func write(_ line: String, to stream: UnsafeMutablePointer<FILE>) {
        lock.lock()
        defer { lock.unlock() }
        fputs(line + "\n", stream)
        fflush(stream)
    }
}

/// Everything a command needs besides its transport.
struct CLIEnvironment: Sendable {
    var clock: MeshClock
    var out: CLIOutput
    var stop: CLIStopSignal
}

/// A runtime failure (exit 1).
struct CLIFailure: Error, Equatable {
    var message: String
    init(_ message: String) { self.message = message }
}

/// Bad command line (exit 2).
struct CLIUsageError: Error, Equatable {
    var message: String
    init(_ message: String) { self.message = message }
}

/// A value shared between tasks (what a racing body learned before it was cancelled).
final class CLIBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T

    init(_ value: T) { stored = value }

    var value: T {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); defer { lock.unlock() }; stored = newValue }
    }

    func update(_ change: (inout T) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        change(&stored)
    }
}

/// Set once by Ctrl-C / SIGTERM; any number of tasks can wait for it.
final class CLIStopSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var triggered = false
    private var waiters: [Int: CheckedContinuation<Void, Never>] = [:]
    private var nextId = 0

    var isTriggered: Bool {
        lock.lock()
        defer { lock.unlock() }
        return triggered
    }

    /// Returns false when it was already set (a second Ctrl-C).
    @discardableResult
    func trigger() -> Bool {
        lock.lock()
        let first = !triggered
        triggered = true
        let pending = Array(waiters.values)
        waiters.removeAll()
        lock.unlock()
        for continuation in pending { continuation.resume() }
        return first
    }

    /// Returns once triggered, or when the waiting task is cancelled.
    func wait() async {
        let id = takeId()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if !register(continuation, id: id) { continuation.resume() }
            }
        } onCancel: {
            removeWaiter(id)?.resume()
        }
    }

    // Plain functions, so the lock is never held across a suspension point.
    private func takeId() -> Int {
        lock.lock()
        defer { lock.unlock() }
        nextId += 1
        return nextId
    }

    /// False when the signal is already set (or the task cancelled): nothing to wait for.
    private func register(_ continuation: CheckedContinuation<Void, Never>, id: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if triggered || Task.isCancelled { return false }
        waiters[id] = continuation
        return true
    }

    private func removeWaiter(_ id: Int) -> CheckedContinuation<Void, Never>? {
        lock.lock()
        defer { lock.unlock() }
        return waiters.removeValue(forKey: id)
    }
}

/// SIGINT / SIGTERM become `stop.trigger()`; a second signal exits at once, so a
/// stuck shutdown can still be killed from the keyboard.
final class CLISignalHandler {
    private var sources: [DispatchSourceSignal] = []

    init(stop: CLIStopSignal, forceExit: @escaping @Sendable (Int32) -> Void = { exit($0) }) {
        for sig in [SIGINT, SIGTERM] {
            // The default action would kill the process before the dispatch source runs.
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .global())
            source.setEventHandler {
                if !stop.trigger() { forceExit(128 + sig) }
            }
            source.resume()
            sources.append(source)
        }
    }

    deinit {
        for source in sources { source.cancel() }
    }
}

enum CLIRaceResult<T: Sendable>: Sendable {
    case value(T)
    case timedOut
    case interrupted
}

/// Runs `body` until it finishes, the deadline passes (on the injected clock) or
/// the user interrupts, whichever is first. The loser tasks are cancelled, so a
/// `body` that iterates an `AsyncStream` ends promptly.
enum CLIRace {
    static func run<T: Sendable>(
        timeoutMs: Int64?, clock: MeshClock, stop: CLIStopSignal,
        body: @escaping @Sendable () async -> T
    ) async -> CLIRaceResult<T> {
        await withTaskGroup(of: CLIRaceResult<T>?.self) { group in
            group.addTask { .value(await body()) }
            if let timeoutMs {
                group.addTask {
                    do { try await clock.sleep(forMs: max(0, timeoutMs)) } catch { return nil }
                    return .timedOut
                }
            }
            group.addTask {
                await stop.wait()
                return Task.isCancelled ? nil : .interrupted
            }
            var result: CLIRaceResult<T> = .interrupted
            while let next = await group.next() {
                if let decided = next {
                    result = decided
                    break
                }
            }
            group.cancelAll()
            return result
        }
    }
}

enum CLITime {
    /// Whole seconds (possibly fractional) to ms, never negative.
    static func ms(_ seconds: Double) -> Int64 {
        Int64((max(0, seconds) * 1000).rounded())
    }
}
