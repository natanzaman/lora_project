import XCTest
@testable import MeshKit

final class FieldTestPolicyTests: XCTestCase {
    func testThePhoneGpsRunsOnlyWhenAllThreeHold() {
        for mode in [false, true] {
            for link in [false, true] {
                for scene in [false, true] {
                    let expected = mode && link && scene
                    XCTAssertEqual(
                        FieldTestPolicy.shouldRunPhoneGps(modeOn: mode, linkReady: link, sceneActive: scene), expected,
                        "mode \(mode) link \(link) scene \(scene)")
                }
            }
        }
    }

    func testBatteryPercentIsNilWhenUnknown() {
        XCTAssertNil(FieldTestPolicy.batteryPercent(level: -1))
        XCTAssertNil(FieldTestPolicy.batteryPercent(level: .nan))
        XCTAssertNil(FieldTestPolicy.batteryPercent(level: .infinity))
    }

    func testBatteryPercentRoundsToTheNearestWholePercent() {
        XCTAssertEqual(FieldTestPolicy.batteryPercent(level: 0), 0)
        XCTAssertEqual(FieldTestPolicy.batteryPercent(level: 0.57), 57, "0.57 * 100 is 56.99999 in Float")
        XCTAssertEqual(FieldTestPolicy.batteryPercent(level: 1), 100)
        XCTAssertEqual(FieldTestPolicy.batteryPercent(level: 1.2), 100, "never above 100")
    }
}
