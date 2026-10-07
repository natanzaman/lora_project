import Foundation
import XCTest
@testable import MeshKit

/// The fake must obey the seam's rules (BLECentral.swift header), or the
/// `BLETransport` tests built on it prove nothing.
final class FakeBLETests: XCTestCase {
    private let id = BLERig.peripheralID

    private func connected(_ setup: FakeBLEPeripheral.Setup = .init()) async throws -> FakeBLEPeripheral {
        let central = FakeBLECentral(setup: setup)
        let p = try await central.connect(id) as! FakeBLEPeripheral
        try await p.discover(
            service: MeshtasticBLE.service,
            characteristics: [MeshtasticBLE.toRadio, MeshtasticBLE.fromRadio, MeshtasticBLE.fromNum])
        try await p.setNotify(true, for: MeshtasticBLE.fromNum)
        return p
    }

    func testReadPopsTheQueueThenReturnsEmpty() async throws {
        var setup = FakeBLEPeripheral.Setup()
        setup.fromRadio = [Data([1]), Data([2])]
        let p = try await connected(setup)
        let a = try await p.read(MeshtasticBLE.fromRadio)
        let b = try await p.read(MeshtasticBLE.fromRadio)
        let c = try await p.read(MeshtasticBLE.fromRadio)
        XCTAssertEqual([a, b, c], [Data([1]), Data([2]), Data()])
    }

    func testSecondConcurrentReadOfOneCharacteristicIsBusy() async throws {
        let p = try await connected()
        p.hold(.read)
        let first = BLEPending { _ = try await p.read(MeshtasticBLE.fromRadio) }
        await p.waitHeld(.read)
        do {
            _ = try await p.read(MeshtasticBLE.fromRadio)
            XCTFail("expected busy")
        } catch {
            XCTAssertEqual(error as? BLEError, .busy(MeshtasticBLE.fromRadio))
        }
        p.releaseAll(.read)
        let firstError = await first.wait()
        XCTAssertNil(firstError)
        XCTAssertEqual(p.busyRejections, 1)
        XCTAssertEqual(p.maxInFlight(.read), 1)
    }

    func testDropFailsPendingOpsAndEndsTheStreamWithOneDisconnected() async throws {
        let p = try await connected()
        p.hold(.read)
        let read = BLEPending { _ = try await p.read(MeshtasticBLE.fromRadio) }
        await p.waitHeld(.read)
        p.dropLink(reason: "gone")
        let readError = await read.wait()
        XCTAssertEqual(readError as? BLEError, .disconnected("gone"))
        var events: [BLEPeripheralEvent] = []
        for await e in p.events { events.append(e) }
        XCTAssertEqual(events, [.disconnected(reason: "gone")])
        do {
            try await p.write(Data([1]), to: MeshtasticBLE.toRadio, type: .withResponse)
            XCTFail("dead handle accepted a write")
        } catch {
            XCTAssertEqual(error as? BLEError, .disconnected("gone"))
        }
        XCTAssertEqual(p.callsAfterDrop, 1)
    }

    func testValueUpdateResolvesAPendingReadInsteadOfNotifying() async throws {
        let p = try await connected()
        p.hold(.read)
        let box = BLEBox<Data?>(nil)
        let read = BLEPending { box.value = try await p.read(MeshtasticBLE.fromNum) }
        await p.waitHeld(.read)
        p.notifyFromNum(7)
        let readError = await read.wait()
        XCTAssertNil(readError)
        XCTAssertEqual(box.value, bleFromNumBytes(7))
        XCTAssertEqual(p.notificationsDelivered, 0)
    }

    func testFromNumIsLittleEndian() {
        XCTAssertEqual(bleFromNumBytes(0x0102_0304), Data([0x04, 0x03, 0x02, 0x01]))
    }

    func testHangingConnectThrowsCancelledWhenItsTaskIsCancelled() async {
        let central = FakeBLECentral()
        central.defaultConnect = .hang
        let pending = BLEPending { _ = try await central.connect(self.id) }
        let parked = await eventually { central.hangingConnects == 1 }
        XCTAssertTrue(parked)
        pending.task.cancel()
        let error = await pending.wait()
        XCTAssertEqual(error as? BLEError, .cancelled)
        XCTAssertEqual(central.cancelledConnects, 1)
    }

    func testConnectSupersedesALiveHandle() async throws {
        let central = FakeBLECentral()
        let first = try await central.connect(id) as! FakeBLEPeripheral
        _ = try await central.connect(id)
        var events: [BLEPeripheralEvent] = []
        for await e in first.events { events.append(e) }
        XCTAssertEqual(events, [.disconnected(reason: FakeBLECentral.supersededReason)])
    }

    func testSecondConcurrentConnectFails() async {
        let central = FakeBLECentral()
        central.defaultConnect = .hang
        let pending = BLEPending { _ = try await central.connect(self.id) }
        _ = await eventually { central.hangingConnects == 1 }
        do {
            _ = try await central.connect(id)
            XCTFail("second concurrent connect accepted")
        } catch {}
        central.releaseConnects()
        let error = await pending.wait()
        XCTAssertNil(error)
        XCTAssertEqual(central.concurrentConnectRejections, 1)
    }
}
