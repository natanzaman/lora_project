import Foundation
import XCTest
@testable import MeshKit

/// `BLENodeDiscovery` over `FakeBLECentral` only: no test here touches real Bluetooth.
final class BLENodeDiscoveryTests: XCTestCase {
    private let nodeID = BLEPeripheralID(UUID(uuidString: "0B1E0000-0000-4000-8000-00000000DD01")!)
    private let otherID = BLEPeripheralID(UUID(uuidString: "0B1E0000-0000-4000-8000-00000000DD02")!)

    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
        try? await Task.sleep(nanoseconds: 30_000_000)
    }

    // MARK: Scan

    func testScanMapsAdvertisementsAndAsksForTheMeshtasticService() async throws {
        let central = ScanningCentral(results: [
            BLEDiscovery(id: nodeID, name: "Meshtastic_dd01", rssi: -61, serviceUUIDs: [MeshtasticBLE.service]),
            BLEDiscovery(id: otherID, name: nil, rssi: nil),
        ])
        let discovery = BLENodeDiscovery(central: central)
        var found: [DiscoveredNode] = []
        for try await node in discovery.scan() { found.append(node) }
        XCTAssertEqual(found, [
            DiscoveredNode(id: nodeID.description, name: "Meshtastic_dd01", rssi: -61),
            DiscoveredNode(id: otherID.description, name: nil, rssi: nil),
        ])
        XCTAssertEqual(central.requestedServices, [[MeshtasticBLE.service]])
    }

    func testScanPassesTheCentralsErrorOn() async {
        let discovery = BLENodeDiscovery(central: FakeBLECentral(state: .poweredOff))
        let error = await bleThrown { for try await _ in discovery.scan() {} }
        XCTAssertEqual(error as? BLEError, .unavailable(.poweredOff))
    }

    // MARK: Transports

    func testTransportIsAPlainBLETransportForTheID() throws {
        let discovery = BLENodeDiscovery(central: FakeBLECentral())
        let transport = try XCTUnwrap(discovery.transport(for: nodeID.description, crew: nil, firstPairing: true))
        let ble = try XCTUnwrap(transport as? BLETransport, "no wrapper around the BLE transport")
        XCTAssertEqual(ble.peripheralID, nodeID)
    }

    func testABadIDGivesNoTransport() {
        let discovery = BLENodeDiscovery(central: FakeBLECentral())
        XCTAssertNil(discovery.transport(for: "not-a-peripheral-id", crew: nil, firstPairing: true))
        XCTAssertNil(discovery.transport(for: "", crew: nil, firstPairing: false))
    }

    func testFirstPairingConnectIsBoundedByTheDefaultTimeout() async throws {
        let clock = ManualClock()
        let central = FakeBLECentral()
        central.defaultConnect = .hang
        let discovery = BLENodeDiscovery(central: central, clock: clock)
        XCTAssertEqual(BLENodeDiscovery.config(firstPairing: true), BLETransportConfig())
        let transport = try XCTUnwrap(discovery.transport(for: nodeID.description, crew: nil, firstPairing: true))
        let connect = BLEPending { try await transport.connect() }
        _ = await eventually { central.hangingConnects == 1 }
        await clock.waitForSleepers(1)
        await settle()
        let timeout = try XCTUnwrap(BLETransportConfig().connectTimeoutMs)
        await clock.advance(byMs: timeout - 1)
        await settle()
        XCTAssertFalse(connect.isFinished, "gave up before the default connect timeout")

        await clock.advance(byMs: 1)
        let error = await connect.wait()
        XCTAssertNotNil(bleConnectFailure(error), "\(String(describing: error))")
        XCTAssertEqual(central.cancelledConnects, 1)
    }

    func testReconnectWaitsForTheNodeWithoutATimeout() async throws {
        let clock = ManualClock()
        let central = FakeBLECentral()
        central.defaultConnect = .hang
        let discovery = BLENodeDiscovery(central: central, clock: clock)
        XCTAssertNil(BLENodeDiscovery.config(firstPairing: false).connectTimeoutMs)
        let transport = try XCTUnwrap(discovery.transport(for: nodeID.description, crew: nil, firstPairing: false))
        let connect = BLEPending { try await transport.connect() }
        _ = await eventually { central.hangingConnects == 1 }
        for _ in 0..<6 { await clock.advance(byMs: 600_000) }
        await settle()
        XCTAssertFalse(connect.isFinished, "a background reconnect must wait for the node")
        XCTAssertEqual(central.cancelledConnects, 0)

        await transport.disconnect()
        await connect.wait()
    }

    // MARK: Restore

    func testRestoredTransportMatchesTheRestoredID() async throws {
        let central = FakeBLECentral()
        central.restoredPeripheralIDs = [nodeID]
        let discovery = BLENodeDiscovery(central: central, clock: ManualClock())
        let restored = await discovery.restoredTransport(matching: nodeID.description)
        let ble = try XCTUnwrap(restored as? BLETransport)
        XCTAssertEqual(ble.peripheralID, nodeID)
    }

    func testRestoredTransportFindsThePairedIDAnywhereInTheRestoredList() async throws {
        let central = FakeBLECentral()
        central.restoredPeripheralIDs = [otherID, nodeID]
        let discovery = BLENodeDiscovery(central: central, clock: ManualClock())
        let restored = await discovery.restoredTransport(matching: nodeID.description)
        let ble = try XCTUnwrap(restored as? BLETransport, "the paired node is not the first restored one")
        XCTAssertEqual(ble.peripheralID, nodeID)
    }

    func testARestoredTransportWaitsForTheNodeWithoutATimeout() async throws {
        let clock = ManualClock()
        let central = FakeBLECentral()
        central.restoredPeripheralIDs = [nodeID]
        central.defaultConnect = .hang
        let discovery = BLENodeDiscovery(central: central, clock: clock)
        let restored = await discovery.restoredTransport(matching: nodeID.description)
        let transport = try XCTUnwrap(restored)
        let connect = BLEPending { try await transport.connect() }
        _ = await eventually { central.hangingConnects == 1 }
        for _ in 0..<6 { await clock.advance(byMs: 600_000) }
        await settle()
        XCTAssertFalse(connect.isFinished, "a restored link is a reconnect: it must wait for the node")
        XCTAssertEqual(central.cancelledConnects, 0)

        await transport.disconnect()
        await connect.wait()
    }

    func testRestoredTransportIsNilForAnotherID() async {
        let central = FakeBLECentral()
        central.restoredPeripheralIDs = [nodeID]
        let discovery = BLENodeDiscovery(central: central, clock: ManualClock())
        let restored = await discovery.restoredTransport(matching: otherID.description)
        XCTAssertNil(restored)
    }

    func testRestoredTransportWaitsForTheCentralToSettle() async {
        let clock = ManualClock()
        let central = FakeBLECentral(state: .unknown)
        let discovery = BLENodeDiscovery(central: central, clock: clock)
        let box = BLEBox<MeshTransport??>(nil)
        let id = nodeID.description
        Task {
            let restored = await discovery.restoredTransport(matching: id)
            box.value = .some(restored)
        }
        await clock.waitForSleepers(1)
        await settle()
        XCTAssertTrue(box.value == nil, "read the restored list before the central settled")
        central.restoredPeripheralIDs = [nodeID]
        central.setState(.poweredOn)
        let finished = await eventually { box.value != nil }
        XCTAssertTrue(finished)
        XCTAssertEqual(((box.value ?? nil) as? BLETransport)?.peripheralID, nodeID)
    }

    // MARK: Bluetooth state

    func testBluetoothStatesFollowTheCentral() async {
        let central = FakeBLECentral(state: .unknown)
        let discovery = BLENodeDiscovery(central: central)
        guard let states = discovery.bluetoothStates() else { return XCTFail("a real radio has states") }
        var iterator = states.makeAsyncIterator()
        let first = await iterator.next()
        XCTAssertEqual(first, .unknown)
        central.setState(.poweredOn)
        let second = await iterator.next()
        XCTAssertEqual(second, .poweredOn)
    }

    func testWaitUntilReadyGivesUpAfterThirtySeconds() async throws {
        let clock = ManualClock()
        let central = FakeBLECentral(state: .unknown)
        let discovery = BLENodeDiscovery(central: central, clock: clock)
        let wait = BLEPending { try await discovery.waitUntilReady() }
        await clock.waitForSleepers(1)
        await clock.advance(byMs: 29_999)
        await settle()
        XCTAssertFalse(wait.isFinished, "gave up before 30 s")
        await clock.advance(byMs: 1)
        let error = await wait.wait()
        XCTAssertEqual(error as? BLEError, .unavailable(.unknown))
    }

    func testWaitUntilReadyFailsAtOnceWhenNotAllowed() async {
        let discovery = BLENodeDiscovery(central: FakeBLECentral(state: .unauthorized), clock: ManualClock())
        let error = await bleThrown { try await discovery.waitUntilReady() }
        XCTAssertEqual(error as? BLEError, .unavailable(.unauthorized))
    }

    // MARK: Shared

    func testSharedBuildsOneCentralPerIdentifier() {
        // Unique identifiers: the cache lives for the whole test process.
        let first = "test.discovery.\(UUID().uuidString)"
        let second = "test.discovery.\(UUID().uuidString)"
        let made = BLEBox(0)
        let make: () -> any BLECentral = {
            made.value += 1
            return FakeBLECentral()
        }
        let a = BLENodeDiscovery.shared(restoreIdentifier: first, make: make)
        let b = BLENodeDiscovery.shared(restoreIdentifier: first, make: make)
        XCTAssertTrue(a === b, "one discovery per identifier")
        XCTAssertTrue(a.central === b.central)
        XCTAssertEqual(made.value, 1, "the central is built once per identifier")

        let c = BLENodeDiscovery.shared(restoreIdentifier: second, make: make)
        XCTAssertFalse(a === c)
        XCTAssertFalse(a.central === c.central)
        XCTAssertEqual(made.value, 2)
    }
}

/// A `FakeBLECentral` whose scan reports scripted advertisements (the shared fake's scan finds
/// nothing). Records the service filter of every scan.
private final class ScanningCentral: BLECentral, @unchecked Sendable {
    private let inner = FakeBLECentral()
    private let results: [BLEDiscovery]
    private let lock = NSLock()
    private var _requestedServices: [[BLEUUID]?] = []

    init(results: [BLEDiscovery]) {
        self.results = results
    }

    var requestedServices: [[BLEUUID]?] { lock.withLock { _requestedServices } }

    var state: BLECentralState { inner.state }
    func stateUpdates() -> AsyncStream<BLECentralState> { inner.stateUpdates() }
    var restoredPeripheralIDs: [BLEPeripheralID] { inner.restoredPeripheralIDs }

    func scan(services: [BLEUUID]?) -> AsyncThrowingStream<BLEDiscovery, Error> {
        lock.withLock { _requestedServices.append(services) }
        let results = results
        return AsyncThrowingStream { continuation in
            for result in results { continuation.yield(result) }
            continuation.finish()
        }
    }

    func connectedPeripherals(services: [BLEUUID]) -> [BLEDiscovery] { [] }
    func knownPeripherals(ids: [BLEPeripheralID]) -> [BLEDiscovery] { [] }
    func connect(_ id: BLEPeripheralID) async throws -> any BLEPeripheral { try await inner.connect(id) }
}
