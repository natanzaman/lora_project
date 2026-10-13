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
        // A failed reconnect inside the window is a warning; outside it stays an error.
        let failed = DiagnosticMapper.kinds(for: .note(SessionNote(code: .connectFailed)), expectedRestart: .apply)
        XCTAssertEqual(failed, [.sessionNoteDuringRestart(stage: .apply, code: .connectFailed, node: nil, error: nil)])
        XCTAssertEqual(failed.first?.level, .warning)
        XCTAssertEqual(failed.first?.area, .link)
        let failedOutside = DiagnosticMapper.kinds(for: .note(SessionNote(code: .connectFailed)), expectedRestart: nil)
        XCTAssertEqual(failedOutside, [.sessionNote(code: .connectFailed, node: nil, error: nil)])
        XCTAssertEqual(failedOutside.first?.level, .error)
    }

    func testEachConnectOrHandshakeFailureIsAWarningInsideTheWindowAndAnErrorOutside() {
        let codes: [SessionNote.Code] = [.connectFailed, .handshakeTimeout, .wantConfigWriteFailed, .handshakeWithoutMyInfo]
        for code in codes {
            let inside = DiagnosticMapper.kinds(for: .note(SessionNote(code: code)), expectedRestart: .apply)
            XCTAssertEqual(inside.first?.level, .warning, "\(code)")
            let outside = DiagnosticMapper.kinds(for: .note(SessionNote(code: code)), expectedRestart: nil)
            XCTAssertEqual(outside.first?.level, .error, "\(code)")
        }
        // A note that is not an error is unchanged inside the window.
        let info = DiagnosticMapper.kinds(for: .note(SessionNote(code: .nodeLogRecord)), expectedRestart: .apply)
        XCTAssertEqual(info, [.sessionNote(code: .nodeLogRecord, node: nil, error: nil)])
    }

    func testFailedReconnectsDuringAnApplyOpenNoSnapshotAndTheFirstOneAfterItDoes() async throws {
        let rig = DiagnosticRig()
        let window = ExpectedRestartWindow(clock: rig.clock)
        window.begin(stage: .apply)
        var events: [SessionEvent] = [linkDown()]
        events += Array(repeating: .note(SessionNote(code: .connectFailed)), count: 5)
        events.append(.note(SessionNote(code: .handshakeTimeout)))
        for event in events { rig.log.record(DiagnosticMapper.kinds(for: event, expectedRestart: window.openStage)) }
        await rig.log.flush()
        let during = await rig.snapshotInfos()
        XCTAssertTrue(during.isEmpty, "a planned restart opened a snapshot")
        let logged = await rig.log.rollingEvents().events
        XCTAssertFalse(logged.contains { $0.level == .error })

        window.end()
        window.sessionReady()
        rig.log.record(DiagnosticMapper.kinds(for: .note(SessionNote(code: .connectFailed)), expectedRestart: window.openStage))
        await rig.log.flush()
        let after = await rig.snapshotInfos()
        XCTAssertEqual(after.count, 1)
        XCTAssertEqual(after.first?.trigger, "connect_failed")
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
