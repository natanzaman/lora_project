import Foundation
import XCTest
@testable import MeshKit

final class DiagnosticFormatTests: XCTestCase {
    private let utc = TimeZone(secondsFromGMT: 0)!

    private func event(wallMs: Int64, monoMs: Int64, level: DiagnosticLevel, kind: DiagnosticKind) -> DiagnosticEvent {
        DiagnosticEvent(seq: 1, wallMs: wallMs, monoMs: monoMs, launch: "0badf00d", level: level, area: kind.area, kind: kind)
    }

    /// 2023-11-14 14:02:11.204 UTC
    private let wall: Int64 = 1_699_970_531_204

    func testTheLineIsTimeMonoLevelAreaKindAndFields() {
        let kind = DiagnosticKind.sessionNote(code: .connectFailed, node: NodeTag(0xF1B1_CEFE), error: DiagnosticCode("transport.connect_failed"))
        let line = DiagnosticFormat.line(event(wallMs: wall, monoMs: 812_345, level: .error, kind: kind), timeZone: utc)
        XCTAssertEqual(line, "14:02:11.204 +812.3 E link connect_failed reason=transport.connect_failed node=cefe")
    }

    func testTheTimeZoneIsAppliedToTheClockOnly() {
        let kind = DiagnosticKind.pairingStarted
        let plus2 = TimeZone(secondsFromGMT: 2 * 3600)!
        XCTAssertEqual(DiagnosticFormat.line(event(wallMs: wall, monoMs: 0, level: .info, kind: kind), timeZone: plus2),
                       "16:02:11.204 +0.0 I pairing pairing_started")
        let minus5 = TimeZone(secondsFromGMT: -5 * 3600)!
        XCTAssertEqual(DiagnosticFormat.line(event(wallMs: wall, monoMs: 0, level: .info, kind: kind), timeZone: minus5),
                       "09:02:11.204 +0.0 I pairing pairing_started")
    }

    func testTheClockPadsAndWrapsAroundMidnight() {
        let kind = DiagnosticKind.logsShared
        // 00:00:00.007 and 23:59:59.999 UTC
        let midnight: Int64 = 1_699_920_000_007
        XCTAssertTrue(DiagnosticFormat.line(event(wallMs: midnight, monoMs: 5, level: .info, kind: kind), timeZone: utc).hasPrefix("00:00:00.007 +0.0 "))
        XCTAssertTrue(DiagnosticFormat.line(event(wallMs: midnight - 8, monoMs: 5, level: .info, kind: kind), timeZone: utc).hasPrefix("23:59:59.999 "))
        XCTAssertEqual(DiagnosticFormat.line(event(wallMs: 0, monoMs: 5, level: .info, kind: kind), timeZone: utc).prefix(12), "00:00:00.000")
    }

    func testLevelLettersAndLongMonotonicTimes() {
        XCTAssertEqual(DiagnosticFormat.letter(.info), "I")
        XCTAssertEqual(DiagnosticFormat.letter(.warning), "W")
        XCTAssertEqual(DiagnosticFormat.letter(.error), "E")
        XCTAssertEqual(DiagnosticFormat.seconds(-5), "0.0")
        XCTAssertEqual(DiagnosticFormat.seconds(86_400_999), "86400.9")
    }

    func testFieldsOfTheMainKinds() {
        let out = event(wallMs: wall, monoMs: 1_000, level: .error, kind: .outbound(
            msgId: DiagnosticMsgId(0xAB), bytes: 12, state: .failed, attempt: 3, failure: DiagnosticCode("delivery.no_receipt")))
        XCTAssertEqual(DiagnosticFormat.line(out, timeZone: utc),
                       "14:02:11.204 +1.0 E delivery outbound id=00000000000000ab bytes=12 state=failed attempt=3 failure=delivery.no_receipt")
        let pos = event(wallMs: wall, monoMs: 1_000, level: .info, kind: .positionReceived(node: NodeTag(0x1001), present: true, ageSec: 9))
        XCTAssertTrue(DiagnosticFormat.line(pos, timeZone: utc).hasSuffix("position position_received node=1001 present=true age_s=9"))
        let state = event(wallMs: wall, monoMs: 1_000, level: .warning, kind: .sessionState(state: .waitingToReconnect, attempt: 2))
        XCTAssertTrue(DiagnosticFormat.line(state, timeZone: utc).hasSuffix("W link session_state state=waitingToReconnect attempt=2"))
    }

    func testTheTriggerCodeNamesASnapshotAfterTheErrorOrTheKind() {
        XCTAssertEqual(DiagnosticKind.error(area: .app, code: DiagnosticCode("test.boom")).triggerCode.rawValue, "test.boom")
        XCTAssertEqual(DiagnosticKind.sessionNote(code: .linkDown, node: nil, error: nil).triggerCode.rawValue, "link_down")
        XCTAssertEqual(DiagnosticKind.pairingFailed(code: DiagnosticCode("x")).triggerCode.rawValue, "pairing_failed")
        XCTAssertEqual(DiagnosticKind.guardFailed(code: DiagnosticCode("x")).triggerCode.rawValue, "guard_failed")
    }

    func testTheNewKindsHaveNamesFieldsLevelsAndAreas() {
        let rows: [(DiagnosticKind, String, DiagnosticLevel, DiagnosticArea)] = [
            (.expectedNodeRestart(stage: .apply), "nodeConfig expected_node_restart stage=apply", .info, .nodeConfig),
            (.sessionNoteDuringRestart(stage: .apply, code: .connectFailed, node: NodeTag(0xF1B1_CEFE), error: DiagnosticCode("transport.connect_failed")),
             "link connect_failed stage=apply reason=transport.connect_failed node=cefe", .warning, .link),
            (.setupSkipped(stage: .check, reason: DiagnosticCode("setup.no_pin")),
             "nodeConfig setup_skipped stage=check reason=setup.no_pin", .info, .nodeConfig),
            (.rollingLogPaused, "app rolling_log_paused", .warning, .app),
            (.leftCrew, "app left_crew", .info, .app),
            (.sosStarted, "user sos_started", .info, .user),
            (.sosSent(channelRemoved: true), "user sos_sent channel_removed=true", .info, .user),
            (.sosCancelled, "user sos_cancelled", .info, .user),
        ]
        for (kind, text, level, area) in rows {
            XCTAssertEqual(kind.level, level, text)
            XCTAssertEqual(kind.area, area, text)
            let line = DiagnosticFormat.line(event(wallMs: wall, monoMs: 0, level: kind.level, kind: kind), timeZone: utc)
            XCTAssertTrue(line.hasSuffix(text), line)
            let data = try? JSONEncoder().encode(kind)
            XCTAssertEqual(data.flatMap { try? JSONDecoder().decode(DiagnosticKind.self, from: $0) }, kind)
        }
    }
}
