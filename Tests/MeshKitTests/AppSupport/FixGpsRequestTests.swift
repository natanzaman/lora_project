import XCTest
@testable import MeshKit

final class FixGpsRequestTests: XCTestCase {
    func testIsGpsOnlyIsTrueOnlyForExactlyTheGpsModeId() {
        XCTAssertTrue(FixGpsRequest.isGpsOnly(["position.gps_mode"]))
        XCTAssertFalse(FixGpsRequest.isGpsOnly(["position.gps_mode", "lora.region"]))
        XCTAssertFalse(FixGpsRequest.isGpsOnly([]))
        XCTAssertFalse(FixGpsRequest.isGpsOnly(["lora.region"]))
    }

    func testOnlyDifferencesWithGpsModeAreRequested() {
        XCTAssertEqual(
            FixGpsRequest.idsToRequest(afterCheck: ["lora.region", "position.gps_mode"]),
            ["lora.region", "position.gps_mode"])
        XCTAssertNil(FixGpsRequest.idsToRequest(afterCheck: ["lora.region"]))
        XCTAssertNil(FixGpsRequest.idsToRequest(afterCheck: []))
    }

    func testPresentsOnlyWhileTheDifferencesAreTheRequestedOnes() {
        let ids = ["position.gps_mode"]
        XCTAssertTrue(FixGpsRequest.shouldPresent(requested: ids, currentDifferences: ids))
        XCTAssertFalse(FixGpsRequest.shouldPresent(requested: nil, currentDifferences: ids))
        XCTAssertFalse(FixGpsRequest.shouldPresent(requested: ids, currentDifferences: nil))
        XCTAssertFalse(FixGpsRequest.shouldPresent(requested: ids, currentDifferences: ["lora.region"]))
        // A request without gps_mode never presents, even if it matches.
        XCTAssertFalse(FixGpsRequest.shouldPresent(requested: ["lora.region"], currentDifferences: ["lora.region"]))
    }

    func testAManualCheckAfterAnUnconsumedRequestDoesNotPresent() {
        let ids = ["position.gps_mode"]
        // The manual Check node goes through .checking (no differences) ...
        let afterChecking = FixGpsRequest.surviving(requested: ids, currentDifferences: nil)
        XCTAssertNil(afterChecking)
        // ... so a later result with the same ids has nothing to present.
        XCTAssertFalse(FixGpsRequest.shouldPresent(requested: afterChecking, currentDifferences: ids))
    }

    func testTheRequestSurvivesOnlyWhileSetupHoldsTheSameIds() {
        let ids = ["position.gps_mode"]
        XCTAssertEqual(FixGpsRequest.surviving(requested: ids, currentDifferences: ids), ids)
        XCTAssertNil(FixGpsRequest.surviving(requested: ids, currentDifferences: ["x"]))
        XCTAssertNil(FixGpsRequest.surviving(requested: nil, currentDifferences: ids))
    }
}
