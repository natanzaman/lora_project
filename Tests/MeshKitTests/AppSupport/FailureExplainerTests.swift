import XCTest
@testable import MeshKit

final class FailureExplainerTests: XCTestCase {
    /// Stands for any PIN, key, PSK or setting value that could ride along in an error.
    private let sentinel = "SENTINEL731942"

    private func everything(_ e: Explanation) -> String {
        ([e.title, e.detail] + e.advice).joined(separator: "\n")
    }

    private var allErrors: [Error] {
        let s = sentinel
        var errors: [Error] = []
        let states: [BLECentralState] = [.unknown, .resetting, .unsupported, .unauthorized, .poweredOff, .poweredOn]
        errors += states.map { BLEError.unavailable($0) }
        errors += [
            BLEError.peripheralNotFound(BLEPeripheralID(UUID())), .connectFailed(s), .disconnected(s), .disconnected(nil),
            .serviceNotFound(BLEUUID("180A")), .characteristicNotFound(BLEUUID("180A")),
            .authenticationFailed(s), .operationFailed(s), .busy(BLEUUID("180A")), .cancelled,
        ]
        errors += [TransportError.notConnected, .connectFailed(s), .writeFailed(s)]
        errors += [
            NodeConfigError.missingPin, .badPin, .badOwnerName, .notReady, .extraChannelsPresent, .badSOSText,
            .writeRejected(step: s, code: 5), .writeFailed(step: s, reason: s), .timedOut(s), .incompleteConfig,
            .notConfiguredForCrew,
            .transactionDiscarded(step: s, reason: s, reboot: .confirmed),
            .transactionDiscarded(step: s, reason: s, reboot: .deliveredNoRestartSeen),
            .transactionDiscarded(step: s, reason: s, reboot: .neverDelivered),
            .commitUnconfirmed(reason: s, reboot: .neverDelivered),
        ]
        errors += [
            PacketSendError.notReady, .payloadTooLarge, .transportFailed(s), .extraChannelEnabled,
            .notConfiguredForCrew, .notCrewChannel, .nodeRestarting,
        ]
        errors += [DeliveryError.queueFull, .nonceCollision, .storageFailed, .stopped, .invalidText(.payloadTooLarge), .invalidText(.malformedBody)]
        errors += [DeliveryError.noCrewKey, .ambiguousCrew, .noPersonalKey, .wrongAudience]
        errors += [CrewInviteError.badScheme, .malformed, .missingField, .unsupportedVersion, .badKey, .keyIdMismatch, .badName]
        errors += [AppSecretsError.corrupt, AppStateError.newerVersion(2), CancellationError()]
        errors += [NodeMarkStoreError.corrupt, NodeConfigError.writeFailed(step: NodeConfigExecutor.markStoreStep, reason: "disk")]
        return errors
    }

    func testEveryErrorHasATextAndNoneRepeatsAnAssociatedValue() {
        for error in allErrors {
            let e = FailureExplainer.explain(error)
            XCTAssertFalse(e.title.isEmpty, "\(error)")
            XCTAssertFalse(e.detail.isEmpty, "\(error)")
            XCTAssertFalse(everything(e).contains(sentinel), "\(error)")
            XCTAssertFalse(everything(e).contains("731942"), "\(error)")
        }
        struct Unknown: Error {}
        XCTAssertFalse(FailureExplainer.explain(Unknown()).title.isEmpty)
    }

    /// A lost mark record says to restart the node and set it up again, whichever way it surfaces.
    func testALostMarkRecordSaysToRestartTheNodeAndSetItUpAgain() {
        let direct = FailureExplainer.explain(NodeMarkStoreError.corrupt)
        let viaStep = FailureExplainer.explain(NodeConfigError.writeFailed(step: "mark store", reason: "secret-reason"))
        XCTAssertEqual(direct, viaStep)
        XCTAssertTrue(direct.advice.joined(separator: " ").contains("Restart the node"))
        XCTAssertNotEqual(direct, FailureExplainer.explain(NodeConfigError.writeFailed(step: "begin", reason: "x")))
        XCTAssertFalse((direct.detail + direct.title + direct.advice.joined()).contains("secret-reason"))
    }

    func testPairingAndConnectFailuresAdviseTheUSBRestart() {
        let advice = "If this node was connected by USB since it last started, restart it (power it off and on) and try again; check the six-digit Bluetooth PIN"
        XCTAssertEqual(FailureExplainer.pairingAdvice, advice)
        for error: Error in [BLEError.authenticationFailed("x"), BLEError.connectFailed("x"), TransportError.connectFailed("x")] {
            XCTAssertTrue(FailureExplainer.explain(error).advice.contains(advice), "\(error)")
        }
        XCTAssertFalse(FailureExplainer.explain(BLEError.disconnected(nil)).advice.contains(advice))
    }

    func testBluetoothStatesAreToldApart() {
        let titles = [BLECentralState.unauthorized, .poweredOff, .unsupported, .resetting]
            .map { FailureExplainer.explain(BLEError.unavailable($0)).title }
        XCTAssertEqual(Set(titles).count, 4)
        XCTAssertTrue(everything(FailureExplainer.explain(BLEError.unavailable(.unauthorized))).contains("Settings"))
    }

    func testBluetoothOffAndDeniedWording() {
        let off = FailureExplainer.explain(BLEError.unavailable(.poweredOff))
        XCTAssertEqual(off.title + ". " + off.detail, "Bluetooth is off on this phone. Turn it on in Control Center or Settings.")
        XCTAssertTrue(off.advice.isEmpty)
        let denied = FailureExplainer.explain(BLEError.unavailable(.unauthorized))
        XCTAssertEqual(denied.detail, "Allow Bluetooth for this app in Settings.")
        for text in [everything(off), everything(denied)] {
            for word in ["USB", "PIN", "node"] { XCTAssertFalse(text.contains(word), text) }
        }
    }

    func testBluetoothProblemOnlyForStatesTheUserCanFix() {
        XCTAssertEqual(FailureExplainer.bluetoothProblem(.poweredOff), FailureExplainer.bluetoothOff)
        XCTAssertEqual(FailureExplainer.bluetoothProblem(.unauthorized), FailureExplainer.bluetoothUnauthorized)
        XCTAssertNotNil(FailureExplainer.bluetoothProblem(.unsupported))
        for ok: BLECentralState in [.poweredOn, .unknown, .resetting] {
            XCTAssertNil(FailureExplainer.bluetoothProblem(ok))
        }
    }

    func testLocationDeniedWordingPerNodeState() {
        func lines(_ e: Explanation) -> [String] { [e.title, e.detail] + e.advice }
        XCTAssertEqual(lines(FailureExplainer.locationDenied(nodePaired: true, nodeFeeding: true)), [
            "Phone location is off", "Your map position is still shown from your node.",
            "Turn on location in Settings to use your phone's GPS instead.",
            "Your node still shares your position with the crew."])
        XCTAssertEqual(lines(FailureExplainer.locationDenied(nodePaired: true, nodeFeeding: false)), [
            "Phone location is off", "Your node has no position yet.",
            "Turn on location in Settings to see yourself on the map without it.",
            "Your node still shares your position with the crew."])
        XCTAssertEqual(lines(FailureExplainer.locationDenied(nodePaired: false, nodeFeeding: false)), [
            "Phone location is off", "Your position can't be shown on the map.",
            "Turn on location in Settings to use your phone's GPS."])
    }

    func testLocationDeniedNeverSaysSharing() {
        for paired in [true, false] {
            for feeding in [true, false] {
                let e = FailureExplainer.locationDenied(nodePaired: paired, nodeFeeding: feeding)
                XCTAssertFalse(everything(e).lowercased().contains("sharing"))
                XCTAssertFalse(everything(e).contains("Privacy"))
            }
        }
    }

    func testSendRefusalsUseThePlannedWording() {
        let crew = FailureExplainer.explain(PacketSendError.notConfiguredForCrew)
        XCTAssertTrue(crew.detail.contains("This node is not set up for your crew yet: join the crew to configure it"))
        let restart = FailureExplainer.explain(PacketSendError.nodeRestarting)
        XCTAssertTrue(restart.detail.contains("The node is restarting (up to about a minute)"))
        XCTAssertFalse(FailureExplainer.explain(PacketSendError.extraChannelEnabled).detail.isEmpty)
    }

    func testTransactionDiscardedDependsOnTheRebootState() {
        let confirmed = FailureExplainer.explain(NodeConfigError.transactionDiscarded(step: "a", reason: "b", reboot: .confirmed))
        let unsure = FailureExplainer.explain(NodeConfigError.transactionDiscarded(step: "a", reason: "b", reboot: .neverDelivered))
        XCTAssertFalse(everything(confirmed).contains("Power-cycle"))
        XCTAssertTrue(everything(unsure).contains("Power-cycle"))
        XCTAssertTrue(everything(FailureExplainer.explain(NodeConfigError.commitUnconfirmed(reason: "x", reboot: .neverDelivered)))
            .contains("An earlier change may be half-saved: power-cycle the node"))
    }

    // MARK: Packet failures (F4)

    func testNoChannelOnADirectPacketAfterHandOffMeansTheOtherNodeWasReset() throws {
        let e = try XCTUnwrap(FailureExplainer.explainPacketFailure(
            code: 6, name: "NO_CHANNEL", wasDirect: true, secondsAfterHandOff: 2.0))
        XCTAssertTrue(e.detail.contains(
            "the other node was probably reset and has a new key: its direct messages cannot be read until this phone sees its new key (wait for it to be heard again, or restart your node)"))
        // The boundary is inclusive.
        XCTAssertTrue(try XCTUnwrap(FailureExplainer.explainPacketFailure(
            code: 6, name: "NO_CHANNEL", wasDirect: true, secondsAfterHandOff: 1.5)).detail.contains("probably reset"))
    }

    func testQuickOrBroadcastNoChannelIsALocalRefusal() throws {
        for (direct, secs) in [(true, 0.3 as Double?), (true, nil), (false, 3.0)] {
            let e = try XCTUnwrap(FailureExplainer.explainPacketFailure(
                code: 6, name: "NO_CHANNEL", wasDirect: direct, secondsAfterHandOff: secs))
            XCTAssertFalse(e.detail.contains("probably reset"), "\(direct) \(String(describing: secs))")
        }
    }

    func testTooLargeIsLocalAndOthersHaveNoExplanation() throws {
        let e = try XCTUnwrap(FailureExplainer.explainPacketFailure(
            code: 7, name: "TOO_LARGE", wasDirect: true, secondsAfterHandOff: 0.2))
        XCTAssertTrue(e.title.contains("too large"))
        XCTAssertFalse(e.detail.contains("probably reset"))
        XCTAssertNil(FailureExplainer.explainPacketFailure(code: 5, name: "MAX_RETRANSMIT", wasDirect: true, secondsAfterHandOff: 9))
    }

    // MARK: Reports

    func testReportExplanations() throws {
        XCTAssertNil(FailureExplainer.explain(report: NodeConfigReport()))
        XCTAssertNil(FailureExplainer.explain(report: NodeConfigReport(commitEvidence: .answered)))
        let pending = try XCTUnwrap(FailureExplainer.explain(report: NodeConfigReport(checkOnly: true, transactionPending: true)))
        XCTAssertTrue(pending.detail.hasPrefix("A node restart is pending"))
        let unconfirmed = try XCTUnwrap(FailureExplainer.explain(report: NodeConfigReport(checkOnly: true, transactionUnconfirmed: true)))
        XCTAssertTrue(unconfirmed.detail.contains("An earlier change may be half-saved: power-cycle the node"))
        XCTAssertTrue(unconfirmed.advice.joined(separator: " ").contains("\"Restart the node and set it up\" below"))
        XCTAssertFalse(unconfirmed.advice.contains("Then check the node again"))
        let restarted = try XCTUnwrap(FailureExplainer.explain(report: NodeConfigReport(commitEvidence: .verifiedByRestart)))
        XCTAssertFalse(restarted.detail.isEmpty)
        // Setting ids and counts only: an id is not repeated.
        let differing = try XCTUnwrap(FailureExplainer.explain(report: NodeConfigReport(
            differs: [sentinel, "x"], remaining: [sentinel, "x"])))
        XCTAssertFalse(everything(differing).contains(sentinel))
        XCTAssertTrue(differing.detail.contains("2 settings still differ"))
    }

    /// Draft 10: each new delivery error has its own plain explanation.
    func testTheDraft10DeliveryErrorsHaveOwnTextsThatDoNotLeakTheirName() {
        let errors: [DeliveryError] = [.noCrewKey, .ambiguousCrew, .noPersonalKey, .wrongAudience]
        let titles = errors.map { FailureExplainer.explain($0).title }
        XCTAssertEqual(Set(titles).count, 4, "\(titles)")
        for (error, title) in zip(errors, titles) {
            XCTAssertNotEqual(title, FailureExplainer.explain(DeliveryError.stopped).title, "\(error)")
            XCTAssertFalse(everything(FailureExplainer.explain(error)).contains("DeliveryError"), "\(error)")
        }
        XCTAssertTrue(FailureExplainer.explain(DeliveryError.noPersonalKey).detail.contains("personal key"))
    }
}
