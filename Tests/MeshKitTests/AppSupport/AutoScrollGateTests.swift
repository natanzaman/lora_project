import XCTest
@testable import MeshKit

final class AutoScrollGateTests: XCTestCase {
    func testANewIdWhileHiddenDoesNotScrollAndTheFirstShowScrollsToTheNewestOnce() {
        var gate = AutoScrollGate()
        XCTAssertNil(gate.lastIdChanged("a", showing: false))
        XCTAssertNil(gate.lastIdChanged("b", showing: false))
        XCTAssertEqual(gate.becameVisible(lastId: "b"), "b")
        XCTAssertNil(gate.becameVisible(lastId: "b"))
    }

    func testANewIdWhileShowingScrollsAtOnceAndLeavesNothingPending() {
        var gate = AutoScrollGate()
        XCTAssertEqual(gate.lastIdChanged("a", showing: true), "a")
        XCTAssertNil(gate.becameVisible(lastId: "a"))
    }

    func testANilIdNeverScrollsOrSetsPending() {
        var gate = AutoScrollGate()
        XCTAssertNil(gate.lastIdChanged(nil, showing: true))
        XCTAssertNil(gate.lastIdChanged(nil, showing: false))
        XCTAssertNil(gate.becameVisible(lastId: "a"))
    }

    func testPendingClearsEvenWhenTheListIsEmptyOnShow() {
        var gate = AutoScrollGate()
        _ = gate.lastIdChanged("a", showing: false)
        XCTAssertNil(gate.becameVisible(lastId: nil))
        XCTAssertNil(gate.becameVisible(lastId: "a"))
    }
}
