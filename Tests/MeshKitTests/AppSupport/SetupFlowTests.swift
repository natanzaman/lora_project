import XCTest
@testable import MeshKit

final class SetupFlowTests: XCTestCase {
    // MARK: Check report to next action

    func testUnconfirmedOffersRestartAndSetUp() {
        let report = NodeConfigReport(checkOnly: true, transactionUnconfirmed: true)
        XCTAssertEqual(SetupCheckOutcome.outcome(for: report), .restartAndSetUp)
    }

    func testPendingIsExplainedNotApplied() {
        let report = NodeConfigReport(checkOnly: true, transactionPending: true)
        guard case .failed(let explanation) = SetupCheckOutcome.outcome(for: report) else {
            return XCTFail("expected failed")
        }
        XCTAssertEqual(explanation.title, "A node restart is pending")
    }

    func testPendingWinsOverUnconfirmed() {
        let report = NodeConfigReport(checkOnly: true, transactionPending: true, transactionUnconfirmed: true)
        guard case .failed = SetupCheckOutcome.outcome(for: report) else { return XCTFail("expected failed") }
    }

    func testDifferencesAndMatch() {
        XCTAssertEqual(
            SetupCheckOutcome.outcome(for: NodeConfigReport(differs: ["a", "b"], checkOnly: true)),
            .differences(["a", "b"]))
        XCTAssertEqual(SetupCheckOutcome.outcome(for: NodeConfigReport(checkOnly: true)), .matches)
    }

    // MARK: Marks card

    func testUnknownMarksAlwaysWarnEvenWithEmptySet() {
        let text = MarksWarning.text(marked: [], unknown: true, pairedNodeNum: 5, runActive: false)
        XCTAssertNotNil(text)
        XCTAssertTrue(text?.contains("Restart the node") == true)
    }

    func testPairedNodeWarningPointsAtTheRestartButton() {
        let text = MarksWarning.text(marked: [5], unknown: false, pairedNodeNum: 5, runActive: false)!
        XCTAssertTrue(text.contains("\"Restart the node and set it up\" below"), text)
        XCTAssertFalse(text.contains("power-cycle"), text)
    }

    func testCardHasAShortTitleAndABodyThatDoesNotRepeatIt() {
        let card = MarksWarning.card(marked: [5], unknown: false, pairedNodeNum: 5, runActive: false)!
        XCTAssertEqual(card.title, "This node may hold an unsaved change")
        XCTAssertFalse(card.body.contains(card.title))
        XCTAssertTrue(card.body.hasPrefix("Use \"Restart the node and set it up\" below"), card.body)
        XCTAssertNil(MarksWarning.card(marked: [5], unknown: true, pairedNodeNum: 5, runActive: true))
        XCTAssertNil(MarksWarning.card(marked: [], unknown: false, pairedNodeNum: 5, runActive: false))
        let other = MarksWarning.card(marked: [6], unknown: false, pairedNodeNum: 5, runActive: false)!
        XCTAssertTrue(other.title.hasPrefix("Another node"))
        XCTAssertFalse(other.body.contains(other.title))
    }

    func testPairedNodeMarkedShowsTheRestartButtonAtOnce() {
        XCTAssertTrue(MarksWarning.pairedNodeMarked(marked: [5], unknown: false, pairedNodeNum: 5, runActive: false))
        XCTAssertTrue(MarksWarning.pairedNodeMarked(marked: [], unknown: true, pairedNodeNum: 5, runActive: false))
        XCTAssertFalse(MarksWarning.pairedNodeMarked(marked: [6], unknown: false, pairedNodeNum: 5, runActive: false))
        XCTAssertFalse(MarksWarning.pairedNodeMarked(marked: [5], unknown: false, pairedNodeNum: 5, runActive: true))
        XCTAssertFalse(MarksWarning.pairedNodeMarked(marked: [], unknown: false, pairedNodeNum: 5, runActive: false))
    }

    func testNoWarningDuringARunOrWhenNothingIsMarked() {
        XCTAssertNil(MarksWarning.text(marked: [5], unknown: true, pairedNodeNum: 5, runActive: true))
        XCTAssertNil(MarksWarning.text(marked: [], unknown: false, pairedNodeNum: 5, runActive: false))
    }

    func testWordingNamesThisOrAnotherNode() {
        XCTAssertTrue(MarksWarning.text(marked: [5], unknown: false, pairedNodeNum: 5, runActive: false)!
            .hasPrefix("This node"))
        let other = MarksWarning.text(marked: [6], unknown: false, pairedNodeNum: 5, runActive: false)!
        XCTAssertTrue(other.hasPrefix("Another node"))
        XCTAssertFalse(other.contains("This node"))
        XCTAssertTrue(MarksWarning.text(marked: [6], unknown: false, pairedNodeNum: nil, runActive: false)!
            .hasPrefix("A node"))
    }

    // MARK: Crew switch

    func testStaleKeyId() {
        XCTAssertEqual(CrewSwitch.staleKeyId(stored: 1, inviteKeyId: 2), 1)
        XCTAssertNil(CrewSwitch.staleKeyId(stored: 2, inviteKeyId: 2))
        XCTAssertNil(CrewSwitch.staleKeyId(stored: nil, inviteKeyId: 2))
    }

    // MARK: Airtime samples

    func testRepeatedIdenticalReadingCountsOnce() {
        var filter = AirtimeSampleFilter()
        XCTAssertTrue(filter.isNew(channelUtilization: 30, sampleTimeMs: 1_000))
        XCTAssertFalse(filter.isNew(channelUtilization: 30, sampleTimeMs: 1_000))
        XCTAssertFalse(filter.isNew(channelUtilization: 30, sampleTimeMs: 1_000))
        XCTAssertTrue(filter.isNew(channelUtilization: 30, sampleTimeMs: 2_000))
    }

    func testNoReadingIsNeverNewAndNoTimeFallsBackToValue() {
        var filter = AirtimeSampleFilter()
        XCTAssertFalse(filter.isNew(channelUtilization: nil, sampleTimeMs: 1))
        XCTAssertTrue(filter.isNew(channelUtilization: 10, sampleTimeMs: nil))
        XCTAssertFalse(filter.isNew(channelUtilization: 10, sampleTimeMs: nil))
        XCTAssertTrue(filter.isNew(channelUtilization: 11, sampleTimeMs: nil))
    }

    // MARK: Ping gate

    func testForgetGivesBackTheInterval() {
        var gate = PingGate()
        XCTAssertEqual(gate.allow(nodeNum: 1, nowMs: 0, minIntervalMs: 30_000), .allowed)
        XCTAssertEqual(gate.allow(nodeNum: 1, nowMs: 1_000, minIntervalMs: 30_000), .wait(untilMs: 30_000))
        gate.forget(nodeNum: 1)
        XCTAssertEqual(gate.allow(nodeNum: 1, nowMs: 2_000, minIntervalMs: 30_000), .allowed)
    }
}
