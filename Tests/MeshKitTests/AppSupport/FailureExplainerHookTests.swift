import XCTest
@testable import MeshKit

/// The app's hook and the injectable crew-setup advice on `FailureExplainer` (fable-40 #13, #22).
final class FailureExplainerHookTests: XCTestCase {
    private struct AppError: Error {}

    private let custom = "Open the Crew tab and tap Set up node"
    private let defaultAdvice = "Join the crew and let the app configure the node"

    private func appText(_ title: String) -> Explanation {
        Explanation(title: title, detail: "from the app", advice: ["app advice"])
    }

    func testTheHookWinsOverAnErrorMeshKitKnows() {
        let hooked = FailureExplainer.explain(
            BLEError.cancelled, appExplanation: { _ in self.appText("hooked") })
        XCTAssertEqual(hooked, appText("hooked"))
        XCTAssertNotEqual(hooked, FailureExplainer.explain(BLEError.cancelled))
    }

    func testTheHookWinsOverAnUnknownErrorToo() {
        let hooked = FailureExplainer.explain(AppError(), appExplanation: { $0 is AppError ? self.appText("mine") : nil })
        XCTAssertEqual(hooked, appText("mine"))
    }

    func testAHookReturningNilFallsBackToMeshKitWording() {
        let known = FailureExplainer.explain(PacketSendError.payloadTooLarge, appExplanation: { _ in nil })
        XCTAssertEqual(known, FailureExplainer.explain(PacketSendError.payloadTooLarge))
        let unknown = FailureExplainer.explain(AppError(), appExplanation: { _ in nil })
        XCTAssertEqual(unknown.title, "Something went wrong")
    }

    func testAnUnknownErrorWithoutAHookIsTheGenericText() {
        let e = FailureExplainer.explain(AppError())
        XCTAssertEqual(e, Explanation(
            title: "Something went wrong", detail: "The action did not finish.",
            advice: ["Try again", "If it keeps failing, restart the app"]))
    }

    func testTheHookSeesTheOriginalError() {
        var seen: [Error] = []
        _ = FailureExplainer.explain(NodeConfigError.badPin, appExplanation: { seen.append($0); return nil })
        XCTAssertEqual(seen.count, 1)
        XCTAssertEqual(seen.first as? NodeConfigError, .badPin)
    }

    func testTheDefaultAdviceIsTodaysWording() {
        XCTAssertEqual(FailureExplainer.defaultCrewSetupAdvice, defaultAdvice)
        XCTAssertEqual(FailureExplainer.explain(NodeConfigError.notConfiguredForCrew).advice, [defaultAdvice])
        XCTAssertEqual(FailureExplainer.explain(PacketSendError.notConfiguredForCrew).advice, [defaultAdvice])
        XCTAssertEqual(
            FailureExplainer.explain(NodeConfigError.notConfiguredForCrew, crewSetupAdvice: defaultAdvice),
            FailureExplainer.explain(NodeConfigError.notConfiguredForCrew))
    }

    func testCustomAdviceReplacesTheLineInBothNotConfiguredForCrewCases() {
        let node = FailureExplainer.explain(NodeConfigError.notConfiguredForCrew, crewSetupAdvice: custom)
        XCTAssertEqual(node.advice, [custom])
        let send = FailureExplainer.explain(PacketSendError.notConfiguredForCrew, crewSetupAdvice: custom)
        XCTAssertEqual(send.advice, [custom])
        // Through the generic entry point too.
        XCTAssertEqual(FailureExplainer.explain(NodeConfigError.notConfiguredForCrew as Error, crewSetupAdvice: custom).advice, [custom])
        XCTAssertEqual(FailureExplainer.explain(PacketSendError.notConfiguredForCrew as Error, crewSetupAdvice: custom).advice, [custom])
        // Only the advice line changes.
        XCTAssertEqual(node.title, FailureExplainer.explain(NodeConfigError.notConfiguredForCrew).title)
        XCTAssertEqual(send.detail, FailureExplainer.explain(PacketSendError.notConfiguredForCrew).detail)
    }

    func testCustomAdviceAppearsNowhereElse() {
        var others: [Error] = []
        others += [
            NodeConfigError.missingPin, .badPin, .notReady, .extraChannelsPresent, .writeRejected(step: "s", code: 1),
            .timedOut("s"), .incompleteConfig, .commitUnconfirmed(reason: "r", reboot: .neverDelivered),
        ]
        others += [
            PacketSendError.notReady, .payloadTooLarge, .transportFailed("r"), .extraChannelEnabled, .notCrewChannel,
            .nodeRestarting,
        ]
        others += [BLEError.cancelled]
        others += [TransportError.notConnected]
        others += [DeliveryError.queueFull]
        others += [CrewInviteError.malformed]
        others += [CancellationError()]
        for error in others {
            let e = FailureExplainer.explain(error, crewSetupAdvice: custom)
            XCTAssertEqual(e, FailureExplainer.explain(error), "\(error)")
            XCTAssertFalse(([e.title, e.detail] + e.advice).joined().contains(custom), "\(error)")
        }
    }

    func testTheHookStillWinsWhenAdviceIsGiven() {
        let e = FailureExplainer.explain(
            NodeConfigError.notConfiguredForCrew, appExplanation: { _ in self.appText("hooked") }, crewSetupAdvice: custom)
        XCTAssertEqual(e, appText("hooked"))
    }
}
