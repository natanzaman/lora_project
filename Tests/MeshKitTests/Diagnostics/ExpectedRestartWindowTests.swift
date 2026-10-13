import Foundation
import XCTest
@testable import MeshKit

/// The planned-restart window (P3-14 review, finding 1) and what it does to a `.linkDown` note.
final class ExpectedRestartWindowTests: XCTestCase {
    private let threeMinutes: Int64 = 180_000

    func testAStageThatCanRestartTheNodeOpensTheWindowAndCheckDoesNot() {
        for stage in [DiagnosticSetupStage.apply, .restartAndSetUp, .fixGps] {
            let window = ExpectedRestartWindow(clock: ManualClock())
            window.begin(stage: stage)
            XCTAssertEqual(window.openStage, stage)
        }
        let window = ExpectedRestartWindow(clock: ManualClock())
        window.begin(stage: .check)
        XCTAssertNil(window.openStage)
    }

    func testACheckAfterAnApplyDoesNotCloseOrReplaceItsWindow() {
        let window = ExpectedRestartWindow(clock: ManualClock())
        window.begin(stage: .apply)
        window.end()
        window.begin(stage: .check)
        XCTAssertEqual(window.openStage, .apply)
    }

    func testTheWindowStaysOpenWhileTheStageRunsEvenAcrossAReady() {
        let clock = ManualClock()
        let window = ExpectedRestartWindow(clock: clock)
        window.begin(stage: .apply)
        clock.jump(toMs: clock.nowMs() + 10 * threeMinutes)       // a long apply: no timeout before the result
        window.sessionReady()                                      // a ready before the result does not close it
        XCTAssertEqual(window.openStage, .apply)
    }

    func testTheWindowClosesAtTheFirstReadyAfterTheResult() {
        let window = ExpectedRestartWindow(clock: ManualClock())
        window.begin(stage: .restartAndSetUp)
        window.end()
        XCTAssertEqual(window.openStage, .restartAndSetUp, "the link-down of the restart may come after the result")
        window.sessionReady()
        XCTAssertNil(window.openStage)
    }

    func testTheWindowClosesThreeMinutesAfterTheResult() {
        let clock = ManualClock()
        let window = ExpectedRestartWindow(clock: clock)
        window.begin(stage: .apply)
        window.end()
        clock.jump(toMs: clock.nowMs() + threeMinutes - 1)
        XCTAssertEqual(window.openStage, .apply)
        clock.jump(toMs: clock.nowMs() + 1)
        XCTAssertNil(window.openStage)
        window.begin(stage: .apply)
        XCTAssertEqual(window.openStage, .apply, "a new stage opens a new window")
    }

    // MARK: Mapper and log

    private func linkDown() -> SessionEvent { .note(SessionNote(code: .linkDown)) }

    func testALinkDownInsideTheWindowIsAnInfoKindOutsideItIsAnError() {
        let inside = DiagnosticMapper.kinds(for: linkDown(), expectedRestart: .apply)
        XCTAssertEqual(inside, [.expectedNodeRestart(stage: .apply)])
        XCTAssertEqual(inside.first?.level, .info)
        XCTAssertEqual(inside.first?.area, .nodeConfig)
        let outside = DiagnosticMapper.kinds(for: linkDown(), expectedRestart: nil)
        XCTAssertEqual(outside, [.sessionNote(code: .linkDown, node: nil, error: nil)])
        XCTAssertEqual(outside.first?.level, .error)
        // Other failures inside the window still count.
        let failed = DiagnosticMapper.kinds(for: .note(SessionNote(code: .connectFailed)), expectedRestart: .apply)
        XCTAssertEqual(failed.first?.level, .error)
    }

    func testAPlannedRestartOpensNoSnapshotButAnUnplannedLinkDownDoes() async throws {
        let rig = DiagnosticRig()
        let window = ExpectedRestartWindow(clock: rig.clock)
        window.begin(stage: .restartAndSetUp)
        rig.log.record(DiagnosticMapper.kinds(for: linkDown(), expectedRestart: window.openStage))
        await rig.log.flush()
        let planned = await rig.snapshotInfos()
        XCTAssertTrue(planned.isEmpty, "a planned restart opened a snapshot")
        let events = await rig.log.rollingEvents().events
        XCTAssertFalse(events.contains { $0.level == .error })
        XCTAssertTrue(events.contains { $0.kind == .expectedNodeRestart(stage: .restartAndSetUp) })

        window.end()
        window.sessionReady()
        rig.log.record(DiagnosticMapper.kinds(for: linkDown(), expectedRestart: window.openStage))
        await rig.log.flush()
        let unplanned = await rig.snapshotInfos()
        XCTAssertEqual(unplanned.count, 1)
        XCTAssertEqual(unplanned.first?.trigger, "link_down")
    }
}
