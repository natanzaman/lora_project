import XCTest
import MeshProto
@testable import MeshKit

final class ScaffoldTests: XCTestCase {
    func testWireVersion() {
        XCTAssertEqual(MeshKit.wireVersion, 1)
    }

    /// Guards the pinned protobufs (v2.7.26): the constants the spec relies on.
    func testMeshtasticConstantsMatchSpec() {
        XCTAssertEqual(Constants.dataPayloadLen.rawValue, 233)
        XCTAssertEqual(PortNum.privateApp.rawValue, 256)
    }

    /// A Position survives encode/decode, proving MeshProto links and runs.
    func testPositionRoundTrip() throws {
        var p = Position()
        p.latitudeI = 377_694_000
        p.longitudeI = -1_224_862_000
        let decoded = try Position(serializedBytes: try p.serializedData())
        XCTAssertEqual(decoded.latitudeI, 377_694_000)
        XCTAssertEqual(decoded.longitudeI, -1_224_862_000)
    }

    func testFestyProtoLinks() throws {
        var e = FestyMesh_FestyEnvelope()
        e.version = 1
        e.type = .text
        let decoded = try FestyMesh_FestyEnvelope(serializedBytes: try e.serializedData())
        XCTAssertEqual(decoded.type, .text)
    }
}
