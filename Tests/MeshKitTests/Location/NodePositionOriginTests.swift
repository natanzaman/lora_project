import XCTest
import MeshProto
@testable import MeshKit

final class NodePositionOriginTests: XCTestCase {
    private func fixture(_ name: String) throws -> Data {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Fixtures/location/\(name)").standardizedFileURL
        return try Data(contentsOf: url)
    }

    // MARK: Codable

    /// The JSON 0.3.0 wrote (no `origin`, integer altitude), which a host may have persisted.
    func testDecodes030Fixture() throws {
        let p = try JSONDecoder().decode(NodePosition.self, from: fixture("node-position-0.3.0.json"))
        XCTAssertEqual(p, NodePosition(
            nodeNum: 1_369_444_353, lat: 37.7749123, lng: -122.4194567, altitudeM: 120.0,
            fixTimeMs: 1_700_000_000_000, receivedAtMs: 1_700_000_001_234, satsInView: 7, precisionBits: 32,
            gpsTimestampMs: 1_699_999_999_000, origin: .nodeInfo))
    }

    func testDecodesMinimalJSONWithOptionalsAbsent() throws {
        let json = #"{"nodeNum":5,"lat":1.5,"lng":-2.5,"fixTimeMs":0,"receivedAtMs":9,"precisionBits":0}"#
        let p = try JSONDecoder().decode(NodePosition.self, from: Data(json.utf8))
        XCTAssertEqual(p, NodePosition(nodeNum: 5, lat: 1.5, lng: -2.5, receivedAtMs: 9, origin: .nodeInfo))
        XCTAssertNil(p.altitudeM)
        XCTAssertNil(p.satsInView)
        XCTAssertNil(p.gpsTimestampMs)
    }

    /// A future build may add an origin case; this build must still read what it stored.
    func testUnknownOriginDecodesAsNodeInfo() throws {
        let json = #"{"nodeNum":5,"lat":1.5,"lng":-2.5,"altitudeM":3.5,"fixTimeMs":4,"receivedAtMs":9,"satsInView":6,"precisionBits":13,"gpsTimestampMs":8,"origin":"future"}"#
        let p = try JSONDecoder().decode(NodePosition.self, from: Data(json.utf8))
        XCTAssertEqual(p, NodePosition(
            nodeNum: 5, lat: 1.5, lng: -2.5, altitudeM: 3.5, fixTimeMs: 4, receivedAtMs: 9, satsInView: 6,
            precisionBits: 13, gpsTimestampMs: 8, origin: .nodeInfo))
    }

    func testRoundTripKeepsOriginAndFractionalAltitude() throws {
        for origin in [PositionOrigin.nodeInfo, .packet, .replayed] {
            let p = NodePosition(
                nodeNum: 7, lat: 1, lng: 2, altitudeM: 12.5, fixTimeMs: 3, receivedAtMs: 4, satsInView: 5,
                precisionBits: 13, gpsTimestampMs: 6, origin: origin)
            let data = try JSONEncoder().encode(p)
            XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("\"origin\""))
            XCTAssertEqual(try JSONDecoder().decode(NodePosition.self, from: data), p)
        }
    }

    func testOriginRawValuesAreStable() {
        XCTAssertEqual(PositionOrigin.nodeInfo.rawValue, "nodeInfo")
        XCTAssertEqual(PositionOrigin.packet.rawValue, "packet")
        XCTAssertEqual(PositionOrigin.replayed.rawValue, "replayed")
    }

    func testProtoInitTakesOriginAndDoubleAltitude() throws {
        var proto = Position()
        proto.latitudeI = 100_000_000
        proto.longitudeI = 200_000_000
        proto.altitude = -7
        let p = try XCTUnwrap(NodePosition(nodeNum: 1, position: proto, receivedAtMs: 5, origin: .replayed))
        XCTAssertEqual(p.origin, .replayed)
        XCTAssertEqual(p.altitudeM, -7.0)
    }

    // MARK: trustedFixTimeMs

    func testTrustedFixTimeOfNodeDBPositionNeverFallsBackToReceiveTime() {
        for origin in [PositionOrigin.nodeInfo, .replayed] {
            let none = NodePosition(nodeNum: 1, lat: 1, lng: 2, fixTimeMs: 0, receivedAtMs: 777, origin: origin)
            XCTAssertNil(none.trustedFixTimeMs, "\(origin)")
            let zeroGps = NodePosition(
                nodeNum: 1, lat: 1, lng: 2, fixTimeMs: 0, receivedAtMs: 777, gpsTimestampMs: 0, origin: origin)
            XCTAssertNil(zeroGps.trustedFixTimeMs, "\(origin)")
            let gps = NodePosition(
                nodeNum: 1, lat: 1, lng: 2, fixTimeMs: 0, receivedAtMs: 777, gpsTimestampMs: 500, origin: origin)
            XCTAssertEqual(gps.trustedFixTimeMs, 500, "\(origin)")
            let timed = NodePosition(
                nodeNum: 1, lat: 1, lng: 2, fixTimeMs: 900, receivedAtMs: 777, gpsTimestampMs: 500, origin: origin)
            XCTAssertEqual(timed.trustedFixTimeMs, 900, "\(origin)")
        }
    }

    func testTrustedFixTimeOfPacketIsOrderingTime() {
        let none = NodePosition(nodeNum: 1, lat: 1, lng: 2, fixTimeMs: 0, receivedAtMs: 777, origin: .packet)
        XCTAssertEqual(none.trustedFixTimeMs, 777)
        let timed = NodePosition(nodeNum: 1, lat: 1, lng: 2, fixTimeMs: 900, receivedAtMs: 777, origin: .packet)
        XCTAssertEqual(timed.trustedFixTimeMs, 900)
        XCTAssertEqual(none.orderingTimeMs, 777)
    }

    // MARK: coarseAccuracyM (hand-computed: half the cell diagonal, 111 320 m per degree)

    func testCoarseAccuracyNilForUnspecifiedAndFullPrecision() {
        for bits: UInt32 in [0, 32, 33] {
            XCTAssertNil(NodePosition(nodeNum: 1, lat: 10, lng: 20, precisionBits: bits).coarseAccuracyM, "\(bits)")
        }
        XCTAssertNotNil(NodePosition(nodeNum: 1, lat: 10, lng: 20, precisionBits: 31).coarseAccuracyM)
        XCTAssertNotNil(NodePosition(nodeNum: 1, lat: 10, lng: 20, precisionBits: 1).coarseAccuracyM)
    }

    func testCoarseAccuracyAtTheEquator() throws {
        // bits 24: cell 2^8 * 1e-7 deg = 2.849792 m square, half diagonal 2.01511 m.
        XCTAssertEqual(try XCTUnwrap(NodePosition(nodeNum: 1, lat: 0, lng: 5, precisionBits: 24).coarseAccuracyM), 2.015107, accuracy: 1e-5)
        // bits 16: cell 0.0065536 deg = 729.547 m square, half diagonal 515.867 m.
        XCTAssertEqual(try XCTUnwrap(NodePosition(nodeNum: 1, lat: 0, lng: 5, precisionBits: 16).coarseAccuracyM), 515.8675, accuracy: 1e-3)
        // bits 13: cell 0.0524288 deg = 5836.37 m square, half diagonal 4126.94 m.
        XCTAssertEqual(try XCTUnwrap(NodePosition(nodeNum: 1, lat: 0, lng: 5, precisionBits: 13).coarseAccuracyM), 4126.940, accuracy: 1e-2)
    }

    func testCoarseAccuracyAtLatitude60() throws {
        // cos 60 = 0.5: the cell is half as wide as it is tall, so r = side * sqrt(1.25) / 2.
        XCTAssertEqual(try XCTUnwrap(NodePosition(nodeNum: 1, lat: 60, lng: 5, precisionBits: 24).coarseAccuracyM), 1.593082, accuracy: 1e-5)
        XCTAssertEqual(try XCTUnwrap(NodePosition(nodeNum: 1, lat: -60, lng: 5, precisionBits: 16).coarseAccuracyM), 407.8290, accuracy: 1e-3)
        XCTAssertEqual(try XCTUnwrap(NodePosition(nodeNum: 1, lat: 60, lng: 5, precisionBits: 13).coarseAccuracyM), 3262.632, accuracy: 1e-2)
    }

    func testCoarseAccuracyClampsCosineAtThePole() throws {
        // cos 90 = 0 clamped to 0.01: side 729.547 m, width 7.295 m, half diagonal 364.79 m.
        XCTAssertEqual(try XCTUnwrap(NodePosition(nodeNum: 1, lat: 90, lng: 0, precisionBits: 16).coarseAccuracyM), 364.7916, accuracy: 1e-3)
    }
}
