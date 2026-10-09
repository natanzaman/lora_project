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

    // MARK: Status cards (P3-16)

    func testCardExpansionToggles() {
        var e = CardExpansion()
        XCTAssertFalse(e.isExpanded)
        XCTAssertEqual(e.hint, "Tap for details")
        e.toggle()
        XCTAssertTrue(e.isExpanded)
        XCTAssertEqual(e.hint, "Tap to hide")
        e.toggle()
        XCTAssertFalse(e.isExpanded)
    }

    private func unsaved(
        _ marked: Set<UInt32>, unknown: Bool = false, paired: UInt32? = 5, name: String? = "Alpha",
        runActive: Bool = false
    ) -> StatusCard? {
        StatusCards.unsavedChange(
            marked: marked, unknown: unknown, pairedNodeNum: paired, pairedNodeName: name, runActive: runActive)
    }

    func testUnsavedCardAppearsFromAMarkAloneWithTheRestartButton() {
        // No check involved: the mark and no active run are enough.
        let card = unsaved([5])
        XCTAssertEqual(card?.title, "Unsaved change on this node")
        XCTAssertEqual(card?.buttonTitle, "Restart and set up")
        XCTAssertEqual(card?.tone, .error)
        XCTAssertEqual(card?.bullets, [
            "An earlier change may be half-saved on the node",
            "Restart clears it, then sets the node up again",
            "Or restart the node yourself, then redo the setup",
        ])
        XCTAssertEqual(card, StatusCards.thisNodeUnsaved)
        XCTAssertNil(unsaved([5], runActive: true))
        XCTAssertNil(unsaved([]))
    }

    func testUnsavedCardReplacesTheDidNotConfirmCardsText() {
        // The old "did not confirm" explanation is no longer a card of its own; one card per mark.
        let card = unsaved([5])!
        let all = ([card.title] + card.bullets).joined(separator: " ")
        XCTAssertFalse(all.contains("did not confirm"))
        XCTAssertFalse(all.contains("below"))
    }

    func testUnsavedCardPairedPlusOthers() {
        let one = unsaved([5, 0xf1b1_cefe])!
        XCTAssertEqual(one.title, "Unsaved change on Alpha and node cefe")
        XCTAssertEqual(one.buttonTitle, "Restart and set up")
        XCTAssertEqual(one.bullets, [
            "An earlier change may be half-saved on each node",
            "Restart clears it, then sets the node up again",
            "Or restart the node yourself, then redo the setup",
        ])
        let several = unsaved([5, 0x20, 0x10], name: nil)!
        XCTAssertEqual(several.title, "Unsaved change on this node and nodes 0010, 0020")
        XCTAssertEqual(several.buttonTitle, "Restart and set up")
    }

    func testUnsavedCardOnlyOtherNodes() {
        let one = unsaved([0xf1b1_cefe])!
        XCTAssertEqual(one.title, "Unsaved change on node cefe")
        XCTAssertNil(one.buttonTitle)
        XCTAssertEqual(one.bullets, [
            "An earlier change may be half-saved on the node",
            "Restart it yourself, then set it up again",
            "Your paired node is not affected",
        ])
        let two = unsaved([0x2, 0x1])!
        XCTAssertEqual(two.title, "Unsaved change on nodes 0001, 0002")
        XCTAssertEqual(two.bullets.first, "An earlier change may be half-saved on each node")
    }

    func testUnsavedCardMarksButNoPairedNode() {
        let card = unsaved([0xf1b1_cefe], paired: nil, name: nil)!
        XCTAssertEqual(card.title, "Unsaved change on node cefe")
        XCTAssertNil(card.buttonTitle)
        XCTAssertEqual(card.bullets, [
            "An earlier change may be half-saved on the node",
            "Restart it yourself, then set it up again",
        ])
    }

    func testUnsavedCardUnknownMarks() {
        let card = unsaved([], unknown: true)!
        XCTAssertEqual(card.title, "Some nodes may hold an unsaved change")
        XCTAssertEqual(card.buttonTitle, "Restart and set up")
        XCTAssertEqual(card.bullets, [
            "The phone can't tell which nodes are marked",
            "Restart clears it, then sets the node up again",
            "Or restart the node yourself, then redo the setup",
        ])
    }

    private func matchRowVisible(
        crewMatch: Bool? = true, setupSaysMatch: Bool = false, needsRestart: Bool = false, marked: Bool = false,
        differences: Bool = false, generated: Bool = false
    ) -> Bool {
        MatchRow.isVisible(
            crewMatch: crewMatch, setupSaysMatch: setupSaysMatch, needsRestart: needsRestart, marked: marked,
            differencesListed: differences, generatedPinNotApplied: generated)
    }

    func testMatchRowShowsWhenNothingContradictsIt() {
        XCTAssertTrue(matchRowVisible())
        XCTAssertTrue(matchRowVisible(crewMatch: false))
        XCTAssertFalse(matchRowVisible(crewMatch: nil))
    }

    func testMatchRowHidesAfterGeneratingAPin() {
        XCTAssertFalse(matchRowVisible(generated: true))
    }

    func testMatchRowHidesWhenDifferencesListedOrMarked() {
        XCTAssertFalse(matchRowVisible(differences: true))
        XCTAssertFalse(matchRowVisible(marked: true))
        XCTAssertFalse(matchRowVisible(needsRestart: true))
        XCTAssertFalse(matchRowVisible(setupSaysMatch: true))
    }

    func testRestartButtonGate() {
        let notReady = RestartButtonGate.evaluate(linkReady: false, pinSaved: false, busy: false)
        XCTAssertFalse(notReady.enabled)
        XCTAssertNil(notReady.caption)
        let notReadyWithPin = RestartButtonGate.evaluate(linkReady: false, pinSaved: true, busy: false)
        XCTAssertFalse(notReadyWithPin.enabled)
        XCTAssertNil(notReadyWithPin.caption)
        let noPin = RestartButtonGate.evaluate(linkReady: true, pinSaved: false, busy: false)
        XCTAssertFalse(noPin.enabled)
        XCTAssertEqual(noPin.caption, "Save the node's Bluetooth PIN first.")
        let ok = RestartButtonGate.evaluate(linkReady: true, pinSaved: true, busy: false)
        XCTAssertTrue(ok.enabled)
        XCTAssertNil(ok.caption)
        let busy = RestartButtonGate.evaluate(linkReady: true, pinSaved: true, busy: true)
        XCTAssertFalse(busy.enabled)
        XCTAssertNil(busy.caption)
    }

    func testNodeTagIsLastFourHexDigitsLowercaseZeroPadded() {
        XCTAssertEqual(StatusCards.nodeTag(0xf1b1_cefe), "cefe")
        XCTAssertEqual(StatusCards.nodeTag(0xABCD), "abcd")
        XCTAssertEqual(StatusCards.nodeTag(0x7), "0007")
        XCTAssertEqual(StatusCards.nodeTag(0), "0000")
        XCTAssertEqual(StatusCards.nodeTag(0x1_0042), "0042")
    }

    func testNodeTagsSortedAndCappedAtThree() {
        XCTAssertEqual(StatusCards.nodeTags([0x30, 0x10, 0x20]), "0010, 0020, 0030")
        XCTAssertEqual(StatusCards.nodeTags([0x50, 0x40, 0x30, 0x20, 0x10]), "0010, 0020, 0030 and 2 more")
        XCTAssertEqual(StatusCards.nodeTags([4, 3, 2, 1]), "0001, 0002, 0003 and 1 more")
    }

    func testSingleLineFlagOnlyOnUnsavedCards() {
        for card in [StatusCards.thisNodeUnsaved, unsaved([5]), unsaved([5, 6]), unsaved([6]),
                     unsaved([6], paired: nil), unsaved([], unknown: true)] {
            XCTAssertEqual(card?.singleLineBullets, true)
        }
        XCTAssertEqual(StatusCards.restartButton, "Restart and set up")
        XCTAssertFalse(StatusCards.cantReachNode.isClosable)
        XCTAssertFalse(StatusCards.cantReachNode.singleLineBullets)
        XCTAssertFalse(StatusCards.nodeRestarting.singleLineBullets)
        XCTAssertTrue(StatusCards.savedPinDiffers(differences: [StatusCards.pinSettingId])!.singleLineBullets)
    }

    func testEveryUnsavedBulletFitsOneLine() {
        let variants: [StatusCard?] = [
            StatusCards.thisNodeUnsaved,
            unsaved([5]), unsaved([5, 6]), unsaved([5, 6, 7, 8, 9], name: nil),
            unsaved([6]), unsaved([6, 7]), unsaved([6], paired: nil, name: nil),
            unsaved([], unknown: true),
        ]
        for card in variants {
            XCTAssertNotNil(card)
            for line in card?.bullets ?? [] {
                XCTAssertLessThanOrEqual(line.count, 50, line)
            }
        }
    }

    func testBluetoothCardsAreOrangeAndTakeTheExplanationText() {
        let off = StatusCards.bluetoothProblem(FailureExplainer.bluetoothOff)
        XCTAssertEqual(off.title, "Bluetooth is off on this phone")
        XCTAssertEqual(off.bullets, ["Turn it on in Control Center or Settings."])
        let denied = StatusCards.bluetoothProblem(FailureExplainer.bluetoothUnauthorized)
        XCTAssertEqual(denied.title, "Bluetooth is not allowed for this app")
        XCTAssertEqual(denied.bullets, ["Allow Bluetooth for this app in Settings."])
        for card in [off, denied] {
            XCTAssertEqual(card.tone, .warning)
            XCTAssertEqual(card.symbol, "antenna.radiowaves.left.and.right.slash")
            XCTAssertNil(card.buttonTitle)
            XCTAssertFalse(card.isClosable)
        }
        XCTAssertTrue(StatusCards.bluetoothProblem(FailureExplainer.bluetoothOff, isClosable: true).isClosable)
        XCTAssertNotEqual(StatusCard.Tone.warning, .error)
    }

    func testCheckGate() {
        var r = SetupCheckGate.evaluate(marked: false, busy: false, pinSaved: true)
        XCTAssertTrue(r.enabled)
        XCTAssertNil(r.caption)
        r = SetupCheckGate.evaluate(marked: true, busy: false, pinSaved: true)
        XCTAssertFalse(r.enabled)
        XCTAssertEqual(r.caption, .restartFirst)
        XCTAssertEqual(r.caption?.text, "Restart the node first (card above), then check.")
        // No PIN: the PIN caption only, never two lines.
        r = SetupCheckGate.evaluate(marked: true, busy: false, pinSaved: false)
        XCTAssertFalse(r.enabled)
        XCTAssertEqual(r.caption, .savePinFirst)
        XCTAssertEqual(r.caption?.text, "Save the node's Bluetooth PIN first.")
        // A busy run is not blocked by the mark rule.
        r = SetupCheckGate.evaluate(marked: true, busy: true, pinSaved: true)
        XCTAssertTrue(r.enabled)
        XCTAssertNil(r.caption)
    }

    func testGeneratedPinNotice() {
        XCTAssertEqual(
            GeneratedPinNotice.text,
            "New PIN generated. Use \"Check node\" (below) to check and apply the new changes.")
        XCTAssertEqual(GeneratedPinNotice.seconds, 20)
    }

    func testOnlyTheUnsavedCardHasAButton() {
        XCTAssertNil(StatusCards.cantReachNode.buttonTitle)
        XCTAssertNil(StatusCards.nodeRestarting.buttonTitle)
        XCTAssertNil(StatusCards.savedPinDiffers(differences: [StatusCards.pinSettingId])?.buttonTitle)
    }

    func testCantReachAndRestartingCardText() {
        XCTAssertEqual(StatusCards.cantReachNode.title, "Can't reach your node")
        XCTAssertEqual(StatusCards.cantReachNode.tone, .error)
        XCTAssertEqual(StatusCards.cantReachNode.bullets, [
            "Check it's switched on and nearby",
            "If it was plugged in by USB since it last started, switch it off and on",
        ])
        XCTAssertEqual(StatusCards.nodeRestarting.title, "Node restarting, about a minute")
        XCTAssertEqual(StatusCards.nodeRestarting.tone, .note)
        XCTAssertEqual(StatusCards.nodeRestarting.bullets, [
            "The node saves the change and restarts",
            "The app reconnects by itself",
            "iOS may ask for the node's new six-digit Bluetooth PIN: enter the one you set",
        ])
    }

    func testPinDiffersCardOnlyWhenTheCheckListsThePinSetting() {
        XCTAssertNil(StatusCards.savedPinDiffers(differences: []))
        XCTAssertNil(StatusCards.savedPinDiffers(differences: ["lora.region", "device.role"]))
        let card = StatusCards.savedPinDiffers(differences: ["lora.region", "bluetooth.fixed_pin"])
        XCTAssertEqual(card?.title, "Saved PIN differs from the node")
        XCTAssertEqual(card?.tone, .note)
        XCTAssertEqual(card?.bullets, [
            "The PIN saved on this phone isn't on the node",
            "Tap Apply to write the saved PIN to the node",
            "Or enter the node's current PIN and tap Save PIN",
        ])
        XCTAssertEqual(StatusCards.pinSettingId, NodeConfigField.bluetoothFixedPin.rawValue)
    }

    func testExplanationCardKeepsEveryLine() {
        let e = FailureExplainer.explain(NodeConfigError.commitUnconfirmed(reason: "x", reboot: .neverDelivered))
        let card = StatusCards.card(for: e, tone: .error, symbol: "xmark.octagon.fill")
        XCTAssertEqual(card.title, e.title)
        XCTAssertEqual(card.bullets, [e.detail] + e.advice)
        XCTAssertTrue(card.bullets.joined().contains("Power-cycle the node"))
    }

    func testSetupResultCardsHaveAtMostThreeBullets() {
        let errors: [Error] = [
            NodeConfigError.missingPin, NodeConfigError.badPin, NodeConfigError.notReady,
            NodeConfigError.writeRejected(step: "x", code: 1), NodeConfigError.timedOut("x"), NodeConfigError.incompleteConfig,
            NodeConfigError.commitUnconfirmed(reason: "x", reboot: .neverDelivered),
            NodeConfigError.transactionDiscarded(step: "x", reason: "y", reboot: .neverDelivered),
        ]
        for error in errors {
            let card = StatusCards.card(for: FailureExplainer.explain(error), tone: .error, symbol: "x")
            XCTAssertLessThanOrEqual(card.bullets.count, 3, card.title)
        }
    }

    /// The restart-and-set-up action has one entry point: the confirmation dialog's button in the
    /// Crew tab. A second call site (or a call outside a dialog) fails this.
    func testRestartAndSetUpIsOnlyReachableFromTheConfirmationDialog() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let views = root.appendingPathComponent("App/Views")
        var sites: [(file: String, line: String, hasDialog: Bool)] = []
        let files = try XCTUnwrap(FileManager.default.enumerator(at: views, includingPropertiesForKeys: nil))
        for case let url as URL in files where url.pathExtension == "swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            for line in text.split(separator: "\n") where line.contains("applyUnconfirmedNode") {
                sites.append((url.lastPathComponent, String(line), text.contains("confirmationDialog")))
            }
        }
        XCTAssertEqual(sites.count, 1, "\(sites)")
        XCTAssertEqual(sites.first?.file, "CrewTab.swift")
        XCTAssertEqual(sites.first?.hasDialog, true)
        XCTAssertTrue(sites.first?.line.contains("Button(\"Restart and set up\")") == true)
    }
}
