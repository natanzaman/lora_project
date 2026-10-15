import XCTest
@testable import MeshKit

/// The Debug launch arguments of the 4c receipt bench (`-ReceiptJitterMs` ...), parsed in MeshKit
/// because the app target has no tests.
final class ReceiptKnobsTests: XCTestCase {
    private func parse(_ args: [String]) -> ReceiptKnobs.Parsed { ReceiptKnobs.parse(["app"] + args) }

    func testAbsentArgumentsChangeNothing() {
        let p = parse(["-SimulatedNode", "-SimReset", "1"])
        XCTAssertEqual(p.knobs, ReceiptKnobs())
        XCTAssertTrue(p.knobs.isEmpty)
        XCTAssertTrue(p.warnings.isEmpty)
        XCTAssertEqual(p.knobs.applied(to: DeliveryConfig()), DeliveryConfig())
        XCTAssertEqual(p.knobs.summary, "receipt knobs: defaults")
    }

    func testEveryKnobParsesAndIsApplied() {
        let p = parse(["-ReceiptJitterMs", "2500", "-ReceiptWantAck", "1", "-ReceiptRepeatAfterMs", "30000",
                       "-ReceiptPriority", "HIGH"])
        XCTAssertTrue(p.warnings.isEmpty)
        let config = p.knobs.applied(to: DeliveryConfig())
        XCTAssertEqual(config.receiptJitterMs, 2_500)
        XCTAssertTrue(config.receiptWantAck)
        XCTAssertEqual(config.receiptRepeatAfterMs, 30_000)
        XCTAssertEqual(config.receiptPriority, .high)
        var expected = DeliveryConfig()
        expected.receiptJitterMs = 2_500
        expected.receiptWantAck = true
        expected.receiptRepeatAfterMs = 30_000
        expected.receiptPriority = .high
        XCTAssertEqual(config, expected, "nothing else in the config changes")
        XCTAssertEqual(
            p.knobs.summary, "receipt knobs: jitterMs=2500 wantAck=true repeatAfterMs=30000 priority=high")
    }

    func testPriorityNames() {
        for (name, priority) in [("default", OutgoingPriority.default), ("reliable", .reliable), ("high", .high)] {
            XCTAssertEqual(parse(["-ReceiptPriority", name]).knobs.priority, priority)
        }
    }

    func testWantAckFlagForms() {
        XCTAssertEqual(parse(["-ReceiptWantAck", "1"]).knobs.wantAck, true)
        XCTAssertEqual(parse(["-ReceiptWantAck"]).knobs.wantAck, true, "a bare flag switches it on")
        XCTAssertEqual(parse(["-ReceiptWantAck", "-ReceiptJitterMs", "5"]).knobs.wantAck, true)
        XCTAssertEqual(parse(["-ReceiptWantAck", "0"]).knobs.wantAck, false)
        XCTAssertEqual(parse(["-ReceiptWantAck", "false"]).knobs.wantAck, false)
    }

    func testRepeatZeroMeansOff() {
        let p = parse(["-ReceiptRepeatAfterMs", "0"])
        XCTAssertNil(p.knobs.applied(to: DeliveryConfig()).receiptRepeatAfterMs)
        XCTAssertTrue(p.warnings.isEmpty)
    }

    func testInvalidValuesAreIgnoredWithOneWarningEach() {
        let cases: [[String]] = [
            ["-ReceiptJitterMs", "abc"], ["-ReceiptJitterMs", "-5"], ["-ReceiptJitterMs"],
            ["-ReceiptJitterMs", "99999999"],
            ["-ReceiptRepeatAfterMs", "1.5"], ["-ReceiptRepeatAfterMs", "-1"],
            ["-ReceiptPriority", "urgent"], ["-ReceiptPriority"],
            ["-ReceiptWantAck", "maybe"],
        ]
        for args in cases {
            let p = parse(args)
            XCTAssertTrue(p.knobs.isEmpty, "\(args)")
            XCTAssertEqual(p.warnings.count, 1, "\(args): \(p.warnings)")
            XCTAssertTrue(p.warnings[0].contains(args[0]), "\(args): \(p.warnings)")
        }
    }

    func testOneInvalidKnobDoesNotDropTheOthers() {
        let p = parse(["-ReceiptJitterMs", "x", "-ReceiptPriority", "reliable"])
        XCTAssertNil(p.knobs.jitterMs)
        XCTAssertEqual(p.knobs.priority, .reliable)
        XCTAssertEqual(p.warnings.count, 1)
    }
}
