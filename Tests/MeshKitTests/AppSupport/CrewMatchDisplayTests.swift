import XCTest
@testable import MeshKit

final class CrewMatchDisplayTests: XCTestCase {
    func testTheLastMatchStaysWhileTheReReadHasNoSession() {
        XCTAssertEqual(CrewMatchDisplay.shown(fresh: false, previous: true, rereading: true, sessionReady: false), true)
    }

    func testWithoutAReReadTheFreshValueWins() {
        XCTAssertEqual(CrewMatchDisplay.shown(fresh: false, previous: true, rereading: false, sessionReady: false), false)
    }

    func testAReadySessionsFreshValueWinsDuringTheReRead() {
        XCTAssertEqual(CrewMatchDisplay.shown(fresh: false, previous: true, rereading: true, sessionReady: true), false)
        XCTAssertEqual(CrewMatchDisplay.shown(fresh: true, previous: false, rereading: true, sessionReady: true), true)
    }
}
