import Foundation
import XCTest
@testable import MeshKit

/// A monotonic clock the test moves by hand. It is separate from the `ManualClock` (wall time),
/// so a test can move the two apart, as a suspended phone does.
final class DiagnosticMono: @unchecked Sendable {
    private let lock = NSLock()
    private var ms: Int64

    init(_ ms: Int64 = 0) { self.ms = ms }

    var value: Int64 { lock.withLock { ms } }
    func set(_ new: Int64) { lock.withLock { ms = new } }
    func advance(_ by: Int64) { lock.withLock { ms += by } }
    var closure: @Sendable () -> Int64 { { [self] in value } }
}

/// A `DiagnosticLog` on an in-memory store with both clocks in the test's hands.
struct DiagnosticRig {
    let store = InMemoryDiagnosticStore()
    let clock: ManualClock
    let mono = DiagnosticMono()
    let log: DiagnosticLog

    init(config: DiagnosticLogConfig = DiagnosticLogConfig(), clock: ManualClock = ManualClock(), store: DiagnosticStore? = nil,
         mirror: (@Sendable (DiagnosticEvent, String) -> Void)? = nil) {
        self.clock = clock
        let source = store ?? self.store
        log = DiagnosticLog(
            store: source, clock: clock, monotonicMs: mono.closure, config: config,
            appInfo: DiagnosticAppInfo(appVersion: DiagnosticVersion("1.2.3"), build: DiagnosticVersion("45"), os: DiagnosticVersion("17.5")),
            timeZone: TimeZone(secondsFromGMT: 0)!, mirror: mirror, launchId: "0badf00d")
    }

    /// Moves both clocks, wall time through the `ManualClock` so its sleepers wake.
    func advance(_ ms: Int64) async {
        mono.advance(ms)
        await clock.advance(byMs: ms)
    }

    /// Records one filler info event at the current time.
    func info(_ n: Int = 1) {
        for _ in 0..<n { log.record(.scenePhase(phase: .active)) }
    }

    func error(_ code: StaticString = "test.failure") {
        log.record(.error(area: .app, code: DiagnosticCode(code)))
    }

    func snapshotInfos() async -> [DiagnosticSnapshotInfo] { await log.snapshots() }
}

extension Data {
    /// Whether `needle` occurs in the bytes, ignoring ASCII case.
    func containsIgnoringCase(_ needle: String) -> Bool {
        let hay = Array(self).map { $0 >= 0x41 && $0 <= 0x5A ? $0 + 32 : $0 }
        let pin = Array(needle.utf8).map { $0 >= 0x41 && $0 <= 0x5A ? $0 + 32 : $0 }
        guard !pin.isEmpty, hay.count >= pin.count else { return false }
        for i in 0...(hay.count - pin.count) where hay[i] == pin[0] && Array(hay[i..<(i + pin.count)]) == pin {
            return true
        }
        return false
    }
}
