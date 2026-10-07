import Foundation
import XCTest
@testable import MeshKit

/// FromNum reboot detection: only a nonzero 4-byte value lower than the highest
/// nonzero one seen on this connection drops the link. Firmware v2.7.26 notifies 0
/// during every config dump, so 0 must never count.
final class BLETransportFromNumTests: XCTestCase {
    private func rebooted(_ from: UInt32, _ to: UInt32) -> String {
        "node rebooted (FromNum went from \(from) to \(to))"
    }

    /// Notifies each value, then a marker value with one FromRadio behind it, and waits
    /// for that value: every notification before it has been handled by then.
    private func notify(
        _ values: [UInt32], on h: FakeBLEPeripheral, rig: BLERig, marker: UInt32,
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        for v in values { h.notifyFromNum(v) }
        let before = rig.fromRadio.count
        h.enqueue(bleBlob(Int(marker % 60_000)))
        h.notifyFromNum(marker)
        await rig.waitFromRadio(before + 1, file: file, line: line)
    }

    /// `earlierLinks`: `.disconnected` events of links before `h`'s.
    private func assertStillUp(
        _ rig: BLERig, _ h: FakeBLEPeripheral, earlierLinks: Int = 0, file: StaticString = #filePath, line: UInt = #line
    ) async {
        await rig.settle()
        XCTAssertEqual(rig.disconnects.count, earlierLinks, "unexpected drop: \(rig.disconnects)", file: file, line: line)
        XCTAssertTrue(h.isConnected, file: file, line: line)
    }

    private func assertDropped(
        _ rig: BLERig, _ h: FakeBLEPeripheral, reason: String, count: Int = 1,
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        await rig.waitDisconnects(count, file: file, line: line)
        XCTAssertEqual(rig.disconnects.last ?? nil, reason, file: file, line: line)
        let closed = await eventually { !h.isConnected }
        XCTAssertTrue(closed, "the handle must be disconnected", file: file, line: line)
        await rig.settle()
        XCTAssertEqual(rig.disconnects.count, count, file: file, line: line)
        rig.assertGrammar(file: file, line: line)
    }

    // MARK: The regressions that matter most

    func testZeroDuringAReHandshakeIsNotARollback() async throws {
        let rig = BLERig()
        let h = try await rig.connectAndSettle()
        await notify([57, 58, 0], on: h, rig: rig, marker: 59)
        await assertStillUp(rig, h)
        XCTAssertEqual(h.reads(of: MeshtasticBLE.fromNum), 0, "no baseline read of FromNum")
    }

    func testANewConnectionStartsWithoutABaseline() async throws {
        let rig = BLERig()
        let h1 = try await rig.connectAndSettle()
        await notify([57], on: h1, rig: rig, marker: 58)
        h1.dropLink(reason: "out of range")
        await rig.waitDisconnects(1)

        let h2 = try await rig.connectAndSettle()
        await notify([], on: h2, rig: rig, marker: 3)
        await notify([4], on: h2, rig: rig, marker: 5)
        await assertStillUp(rig, h2, earlierLinks: 1)
        XCTAssertEqual(rig.disconnects, ["out of range"])
        XCTAssertEqual(h2.reads(of: MeshtasticBLE.fromNum), 0)

        // The new connection's own history still counts.
        h2.notifyFromNum(2)
        await assertDropped(rig, h2, reason: rebooted(5, 2), count: 2)
    }

    func testNothingIsCarriedAcrossAUserDisconnect() async throws {
        let rig = BLERig()
        let h1 = try await rig.connectAndSettle()
        await notify([1_000], on: h1, rig: rig, marker: 1_001)
        await rig.transport.disconnect()
        let h2 = try await rig.connectAndSettle()
        await notify([], on: h2, rig: rig, marker: 1)
        await assertStillUp(rig, h2, earlierLinks: 1)
        XCTAssertEqual(rig.disconnects, [nil])
    }

    // MARK: Rollback

    func testLowerNonzeroValueDropsTheLinkWithAReason() async throws {
        let rig = BLERig()
        let h = try await rig.connectAndSettle()
        await notify([57], on: h, rig: rig, marker: 58)
        h.notifyFromNum(12)
        await assertDropped(rig, h, reason: rebooted(58, 12))
        let sendError = await bleThrown { try await rig.transport.send(Data([1])) }
        XCTAssertEqual(sendError as? TransportError, .notConnected)
        XCTAssertNil(rig.transport.linkInfo)
    }

    func testLowerValueAfterAZeroStillComparesWithTheHighest() async throws {
        let rig = BLERig()
        let h = try await rig.connectAndSettle()
        await notify([57, 0], on: h, rig: rig, marker: 58)
        h.notifyFromNum(0)
        h.notifyFromNum(40)
        await assertDropped(rig, h, reason: rebooted(58, 40))
    }

    func testAnEqualValueIsNotARollback() async throws {
        let rig = BLERig()
        let h = try await rig.connectAndSettle()
        await notify([58], on: h, rig: rig, marker: 58)
        await assertStillUp(rig, h)
    }

    func testValuesAreLittleEndian() async throws {
        let rig = BLERig()
        let h = try await rig.connectAndSettle()
        // Big-endian these would read 0xFF000000 then 0x00010000: a false rollback.
        await notify([255], on: h, rig: rig, marker: 256)
        await assertStillUp(rig, h)
        h.notifyFromNum(255)
        await assertDropped(rig, h, reason: rebooted(256, 255))
    }

    func testFullRangeUInt32Values() async throws {
        let rig = BLERig()
        let h = try await rig.connectAndSettle()
        await notify([0xFFFF_FFFE], on: h, rig: rig, marker: 0xFFFF_FFFF)
        await assertStillUp(rig, h)
        h.notifyFromNum(1)
        await assertDropped(rig, h, reason: rebooted(4_294_967_295, 1))
    }

    func testValuesThatAreNotFourBytesNeverCountAsRollback() async throws {
        let rig = BLERig()
        let h = try await rig.connectAndSettle()
        await notify([100], on: h, rig: rig, marker: 101)
        let odd: [Data] = [
            Data([1]), Data([1, 0]), Data([1, 0, 0]), Data([1, 0, 0, 0, 0]), Data(repeating: 1, count: 8), Data(),
        ]
        for (i, value) in odd.enumerated() {
            h.enqueue(bleBlob(1_000 + i))
            h.notify(value: value)
            await rig.waitFromRadio(i + 2)
        }
        await assertStillUp(rig, h)
        await notify([0], on: h, rig: rig, marker: 102)
        await assertStillUp(rig, h)
        h.notifyFromNum(99)
        await assertDropped(rig, h, reason: rebooted(102, 99))
    }

    func testRollbackWhileAReadIsInFlightIsReportedOnce() async throws {
        let rig = BLERig()
        let h = try await rig.connectAndSettle()
        await notify([], on: h, rig: rig, marker: 10)
        let delivered = rig.fromRadio.count
        h.hold(.read)
        h.enqueue(bleBlob(77))
        h.notifyFromNum(20)
        await h.waitHeld(.read)
        h.notifyFromNum(5)
        await assertDropped(rig, h, reason: rebooted(20, 5))
        XCTAssertEqual(rig.fromRadio.count, delivered, "nothing from the dropped read")
    }

    func testRollbackThenReconnectStartsAfresh() async throws {
        let rig = BLERig()
        let h1 = try await rig.connectAndSettle()
        await notify([], on: h1, rig: rig, marker: 30)
        h1.notifyFromNum(1)
        await assertDropped(rig, h1, reason: rebooted(30, 1))
        let h2 = try await rig.connectAndSettle()
        await notify([1], on: h2, rig: rig, marker: 2)
        await rig.settle()
        XCTAssertEqual(rig.disconnects.count, 1)
        XCTAssertTrue(h2.isConnected)
        XCTAssertEqual(rig.central.connectCalls, 2)
        rig.assertGrammar()
    }
}
