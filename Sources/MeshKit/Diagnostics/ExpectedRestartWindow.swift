import Foundation

extension DiagnosticSetupStage {
    /// Whether the stage can restart the node. `check` only reads.
    public var canRestartNode: Bool {
        switch self {
        case .check: return false
        case .apply, .restartAndSetUp, .fixGps: return true
        }
    }
}

/// "The node is expected to restart now". Applying a setup, restarting a node and fixing GPS all
/// end in a planned node restart, and `Session` notes `.linkDown` for it like for a lost link; left
/// alone, each would log an error and open a 6-minute snapshot, and push real incidents out of the
/// newest ten.
///
/// The app calls `begin` when such a stage starts and `end` when it has its result. The window then
/// closes at the first `sessionReady()` after that, or `afterResultMs` after the result, whichever
/// comes first. While it is open `DiagnosticMapper` turns `.linkDown` into
/// `.expectedNodeRestart` and the failed reconnects of the reboot into warnings. A failed stage
/// still records its error `setupResult`, which opens a snapshot.
public final class ExpectedRestartWindow: @unchecked Sendable {
    private struct Window {
        var stage: DiagnosticSetupStage
        /// nil while the stage is still running.
        var resultAtMs: Int64?
    }

    private let clock: MeshClock
    private let afterResultMs: Int64
    private let lock = NSLock()
    private var window: Window?

    public init(clock: MeshClock, afterResultMs: Int64 = 180_000) {
        self.clock = clock
        self.afterResultMs = afterResultMs
    }

    /// A stage that cannot restart the node (`check`) opens nothing and leaves an open window alone.
    public func begin(stage: DiagnosticSetupStage) {
        guard stage.canRestartNode else { return }
        lock.withLock { window = Window(stage: stage, resultAtMs: nil) }
    }

    /// The stage has its result (done or failed). Starts the timeout.
    public func end() {
        let now = clock.nowMs()
        lock.withLock {
            if var open = window, open.resultAtMs == nil {
                open.resultAtMs = now
                window = open
            }
        }
    }

    /// The session reached `ready`: closes the window if the stage has ended already.
    public func sessionReady() {
        lock.withLock {
            if window?.resultAtMs != nil { window = nil }
        }
    }

    /// The stage whose restart is expected, nil when no window is open.
    public var openStage: DiagnosticSetupStage? {
        let now = clock.nowMs()
        return lock.withLock {
            guard let open = window else { return nil }
            if let resultAt = open.resultAtMs, now - resultAt >= afterResultMs {
                window = nil
                return nil
            }
            return open.stage
        }
    }
}
