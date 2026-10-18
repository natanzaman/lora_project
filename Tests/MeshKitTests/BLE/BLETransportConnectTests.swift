import Foundation
import XCTest
@testable import MeshKit

/// `BLETransport.connect()`: GATT setup, sharing, every failure cause and the timeouts.
final class BLETransportConnectTests: XCTestCase {
    private let meshCharacteristics: Set<BLEUUID> = [MeshtasticBLE.toRadio, MeshtasticBLE.fromRadio, MeshtasticBLE.fromNum]

    // MARK: Success

    func testConnectSetsUpGATTThenEmitsConnectedAndRecordsLinkInfo() async throws {
        let rig = BLERig()
        XCTAssertNil(rig.transport.linkInfo)
        XCTAssertEqual(rig.transport.peripheralID, BLERig.peripheralID)
        let h = try await rig.connectAndSettle()

        XCTAssertEqual(rig.all, [.state(.connecting), .state(.connected)])
        XCTAssertEqual(rig.central.connectedIDs, [BLERig.peripheralID])
        let log = h.log
        guard case .discover(let service, let chars)? = log.first else {
            return XCTFail("first operation was not discovery: \(log)")
        }
        XCTAssertEqual(service, MeshtasticBLE.service)
        XCTAssertEqual(Set(chars), meshCharacteristics)
        let subscribe = log.firstIndex(of: .setNotify(true, MeshtasticBLE.fromNum))
        let firstRead = log.firstIndex(of: .read(MeshtasticBLE.fromRadio))
        XCTAssertNotNil(subscribe)
        XCTAssertNotNil(firstRead)
        if let subscribe, let firstRead { XCTAssertLessThan(subscribe, firstRead) }
        XCTAssertEqual(h.reads(of: MeshtasticBLE.fromNum), 0, "no baseline read of FromNum")
        XCTAssertTrue(h.isSubscribedToFromNum)

        let info = try XCTUnwrap(rig.transport.linkInfo)
        XCTAssertEqual(info.maxWriteWithResponse, 512)
        XCTAssertEqual(info.maxWriteWithoutResponse, 244)
        XCTAssertEqual(info.attMTU, 247)
        rig.assertGrammar()
    }

    func testConnectWhileConnectedIsANoOp() async throws {
        let rig = BLERig()
        try await rig.connectAndSettle()
        try await rig.transport.connect()
        try await rig.transport.connect()
        await rig.settle()
        XCTAssertEqual(rig.central.connectCalls, 1)
        XCTAssertEqual(rig.all, [.state(.connecting), .state(.connected)])
    }

    func testConcurrentConnectsShareOneAttempt() async throws {
        let rig = BLERig()
        rig.central.defaultConnect = .hang
        let a = BLEPending { try await rig.transport.connect() }
        let b = BLEPending { try await rig.transport.connect() }
        let parked = await eventually { rig.central.hangingConnects == 1 }
        XCTAssertTrue(parked)
        await rig.settle()
        XCTAssertEqual(rig.central.connectCalls, 1)
        XCTAssertEqual(rig.central.concurrentConnectRejections, 0)
        XCTAssertFalse(a.isFinished)
        XCTAssertFalse(b.isFinished)

        rig.central.releaseConnects()
        let errorA = await a.wait()
        let errorB = await b.wait()
        XCTAssertNil(errorA)
        XCTAssertNil(errorB)
        XCTAssertEqual(rig.handleCount, 1)
        XCTAssertEqual(rig.all, [.state(.connecting), .state(.connected)])
    }

    func testConcurrentConnectsShareOneFailure() async throws {
        let rig = BLERig()
        rig.central.defaultConnect = .hang
        let a = BLEPending { try await rig.transport.connect() }
        let b = BLEPending { try await rig.transport.connect() }
        _ = await eventually { rig.central.hangingConnects == 1 }
        await rig.settle()
        rig.central.releaseConnects(.fail(.connectFailed("Peripheral did not answer")))
        let errorA = await a.wait()
        let errorB = await b.wait()
        XCTAssertNotNil(bleConnectFailure(errorA), "\(String(describing: errorA))")
        XCTAssertNotNil(bleConnectFailure(errorB), "\(String(describing: errorB))")
        XCTAssertEqual(rig.central.connectCalls, 1)
        await rig.settle()
        XCTAssertEqual(rig.disconnects.count, 1)
        rig.assertGrammar()
    }

    func testReconnectAfterAFailedAttemptWorks() async throws {
        let rig = BLERig()
        rig.central.scriptConnects(.fail(.connectFailed("Connection failed")))
        let first = await bleThrown { try await rig.transport.connect() }
        XCTAssertNotNil(bleConnectFailure(first))
        let h = try await rig.connectAndSettle()
        XCTAssertTrue(h.isConnected)
        XCTAssertEqual(rig.handleCount, 1)
        XCTAssertEqual(rig.connectedCount, 1)
        XCTAssertNotNil(rig.transport.linkInfo)
        rig.assertGrammar()
    }

    func testNoFromRadioBeforeConnectedEvenIfNotifiedDuringSetup() async throws {
        var setup = FakeBLEPeripheral.Setup()
        setup.fromRadio = [bleBlob(1), bleBlob(2), bleBlob(3)]
        setup.steps[.setNotify] = [.hold]
        let rig = BLERig(setup: setup)
        let connect = BLEPending { try await rig.transport.connect() }
        let h = try await waitForHandle(rig)
        await h.waitHeld(.setNotify)
        // The subscription is live on the peripheral but not yet confirmed.
        h.notifyFromNum(1)
        await rig.settle()
        XCTAssertTrue(rig.fromRadio.isEmpty)
        h.release(.setNotify)
        let error = await connect.wait()
        XCTAssertNil(error)
        await rig.waitFromRadio(3)
        XCTAssertEqual(rig.fromRadio, [bleBlob(1), bleBlob(2), bleBlob(3)])
        rig.assertGrammar()
    }

    // MARK: Bluetooth state

    func testUnauthorizedFailsAtOnceWithASettingsHint() async throws {
        let rig = BLERig(state: .unauthorized)
        let error = await bleThrown { try await rig.transport.connect() }
        let message = try XCTUnwrap(bleConnectFailure(error), "\(String(describing: error))")
        XCTAssertTrue(message.localizedCaseInsensitiveContains("bluetooth"), message)
        XCTAssertTrue(
            message.localizedCaseInsensitiveContains("settings") || message.localizedCaseInsensitiveContains("privacy"),
            message)
        XCTAssertEqual(rig.central.connectCalls, 0)
        await rig.settle()
        XCTAssertEqual(rig.states.first, .connecting)
        XCTAssertEqual(rig.disconnects.count, 1)
        rig.assertGrammar()
    }

    func testUnsupportedFailsAtOnce() async throws {
        let rig = BLERig(state: .unsupported)
        let error = await bleThrown { try await rig.transport.connect() }
        XCTAssertNotNil(bleConnectFailure(error), "\(String(describing: error))")
        XCTAssertEqual(rig.central.connectCalls, 0)
        await rig.settle()
        XCTAssertEqual(rig.disconnects.count, 1)
        rig.assertGrammar()
    }

    // A powered-off radio no longer times out: see BLETransportPowerWaitTests (B8).

    func testBluetoothTurnedOnDuringTheWaitConnects() async throws {
        let rig = BLERig(state: .poweredOff)
        let connect = BLEPending { try await rig.transport.connect() }
        await rig.clock.waitForSleepers(1)
        await rig.clock.advance(byMs: 1_000)
        rig.central.setState(.poweredOn)
        let error = await connect.wait()
        XCTAssertNil(error)
        XCTAssertEqual(rig.central.connectCalls, 1)
        await rig.waitConnected()
        rig.assertGrammar()
    }

    // MARK: Setup failures

    func testPairingFailureMentionsPairingAndClosesTheHandle() async throws {
        for op in [FakeBLEOp.discover, .setNotify] {
            var setup = FakeBLEPeripheral.Setup()
            setup.steps[op] = [.fail(.authenticationFailed("Encryption is insufficient."))]
            let rig = BLERig(setup: setup)
            let error = await bleThrown { try await rig.transport.connect() }
            let message = try XCTUnwrap(bleConnectFailure(error), "\(op): \(String(describing: error))")
            XCTAssertTrue(
                message.localizedCaseInsensitiveContains("pair") || message.localizedCaseInsensitiveContains("pin"),
                "\(op): \(message)")
            let h = try rig.handle()
            let closed = await eventually { !h.isConnected }
            XCTAssertTrue(closed, "\(op): handle left open")
            XCTAssertNil(rig.transport.linkInfo)
            await rig.settle()
            XCTAssertEqual(rig.disconnects.count, 1, "\(op)")
            rig.assertGrammar()
        }
    }

    func testFailureMessagesAreDistinctPerCause() async throws {
        var messages: [String: String] = [:]
        for state in [BLECentralState.unauthorized, .unsupported] {
            let rig = BLERig(state: state)
            let error = await bleThrown { try await rig.transport.connect() }
            messages["\(state)"] = bleConnectFailure(error)
        }
        // Powered off waits for the user (B8); a radio stuck resetting is what still times out.
        let stuck = BLERig(state: .resetting)
        let pending = BLEPending { try await stuck.transport.connect() }
        await stuck.clock.waitForSleepers(1)
        await stuck.clock.advance(byMs: stuck.config.bluetoothReadyTimeoutMs)
        let stuckError = await pending.wait()
        messages["resetting"] = bleConnectFailure(stuckError)

        var setup = FakeBLEPeripheral.Setup()
        setup.steps[.setNotify] = [.fail(.authenticationFailed("Authentication is insufficient."))]
        let pairing = BLERig(setup: setup)
        let error = await bleThrown { try await pairing.transport.connect() }
        messages["pairing"] = bleConnectFailure(error)

        XCTAssertEqual(messages.count, 4)
        XCTAssertTrue(messages.values.allSatisfy { !$0.isEmpty }, "\(messages)")
        XCTAssertEqual(Set(messages.values).count, 4, "messages must differ per cause: \(messages)")
    }

    func testMissingServiceFailsAndClosesTheHandle() async throws {
        var setup = FakeBLEPeripheral.Setup()
        setup.services = [BLEUUID("180A"): [BLEUUID("2A29")]]
        try await assertSetupFailure(setup)
    }

    func testMissingFromNumCharacteristicFailsAndClosesTheHandle() async throws {
        var setup = FakeBLEPeripheral.Setup()
        setup.services = [MeshtasticBLE.service: [MeshtasticBLE.toRadio, MeshtasticBLE.fromRadio]]
        try await assertSetupFailure(setup)
    }

    func testSubscribeErrorFailsAndClosesTheHandle() async throws {
        var setup = FakeBLEPeripheral.Setup()
        setup.steps[.setNotify] = [.fail(.operationFailed("The attribute could not be written."))]
        try await assertSetupFailure(setup)
    }

    func testLinkDropDuringSetupFails() async throws {
        var setup = FakeBLEPeripheral.Setup()
        setup.steps[.discover] = [.dropLink("The specified device has disconnected from us.")]
        try await assertSetupFailure(setup)
    }

    func testSeamConnectErrorsFail() async throws {
        for failure in [BLEError.connectFailed("Failed to connect"), .peripheralNotFound(BLERig.peripheralID)] {
            let rig = BLERig()
            rig.central.scriptConnects(.fail(failure))
            let error = await bleThrown { try await rig.transport.connect() }
            XCTAssertNotNil(bleConnectFailure(error), "\(failure): \(String(describing: error))")
            XCTAssertEqual(rig.handleCount, 0)
            await rig.settle()
            XCTAssertEqual(rig.all.count, 2, "\(failure): \(rig.all)")
            XCTAssertEqual(rig.disconnects.count, 1)
            rig.assertGrammar()
        }
    }

    // MARK: Timeouts and cancellation

    func testConnectTimesOutAndCancelsTheRequest() async throws {
        let rig = BLERig()
        rig.central.defaultConnect = .hang
        let connect = BLEPending { try await rig.transport.connect() }
        _ = await eventually { rig.central.hangingConnects == 1 }
        await rig.clock.waitForSleepers(1)
        await rig.settle(ms: 10)
        let timeout = try XCTUnwrap(rig.config.connectTimeoutMs)
        await rig.clock.advance(byMs: timeout - 1)
        await rig.settle()
        XCTAssertFalse(connect.isFinished, "gave up before connectTimeoutMs")
        XCTAssertEqual(rig.central.cancelledConnects, 0)

        await rig.clock.advance(byMs: 1)
        let error = await connect.wait()
        XCTAssertNotNil(bleConnectFailure(error), "\(String(describing: error))")
        XCTAssertEqual(rig.central.cancelledConnects, 1, "the seam's connect must be cancelled on timeout")
        await rig.settle()
        XCTAssertEqual(rig.disconnects.count, 1)
        rig.assertGrammar()
    }

    func testNilConnectTimeoutWaitsUntilDisconnect() async throws {
        let rig = BLERig(config: BLETransportConfig(connectTimeoutMs: nil))
        rig.central.defaultConnect = .hang
        let connect = BLEPending { try await rig.transport.connect() }
        _ = await eventually { rig.central.hangingConnects == 1 }
        for _ in 0..<6 { await rig.clock.advance(byMs: 600_000) }
        await rig.settle()
        XCTAssertFalse(connect.isFinished, "a nil connect timeout must wait forever")
        XCTAssertEqual(rig.central.cancelledConnects, 0)

        await rig.transport.disconnect()
        let error = await connect.wait()
        XCTAssertNotNil(bleConnectFailure(error), "\(String(describing: error))")
        XCTAssertEqual(rig.central.cancelledConnects, 1)
        await rig.settle()
        XCTAssertEqual(rig.disconnects.count, 1, "\(rig.all)")
        rig.assertGrammar()
    }

    /// F40-FR-1: `connectTimeoutMs` bounds a transport's connects only until its first link came
    /// up (a handle whose setup failed is not one); a lost-link reconnect then waits for the node.
    func testConnectTimeoutBoundsOnlyConnectsBeforeTheFirstLink() async throws {
        let rig = BLERig()
        let timeout = try XCTUnwrap(rig.config.connectTimeoutMs)
        var broken = FakeBLEPeripheral.Setup()
        broken.services = [BLEUUID("180A"): [BLEUUID("2A29")]]
        rig.central.setup = broken
        let failedSetup = await bleThrown { try await rig.transport.connect() }
        XCTAssertNotNil(bleConnectFailure(failedSetup), "\(String(describing: failedSetup))")
        rig.central.setup = FakeBLEPeripheral.Setup()

        rig.central.defaultConnect = .hang
        let bounded = BLEPending { try await rig.transport.connect() }
        let timedOut = await rig.advance(until: { bounded.isFinished }, maxMs: timeout + 1_000)
        XCTAssertTrue(timedOut, "a connect before any link came up must give up after connectTimeoutMs")
        XCTAssertNotNil(bleConnectFailure(bounded.error), "\(String(describing: bounded.error))")
        XCTAssertEqual(rig.central.cancelledConnects, 1)

        rig.central.defaultConnect = .succeed
        let h = try await rig.connectAndSettle()
        h.dropLink(reason: "out of range")
        await rig.waitDisconnects(3)
        rig.central.defaultConnect = .hang
        let reconnect = BLEPending { try await rig.transport.connect() }
        let dialled = await eventually { rig.central.hangingConnects == 1 }
        XCTAssertTrue(dialled)
        let gaveUp = await rig.advance(until: { reconnect.isFinished }, maxMs: timeout + 1_000)
        XCTAssertFalse(gaveUp, "a reconnect after a link came up must wait without connectTimeoutMs")
        XCTAssertEqual(rig.central.cancelledConnects, 1)
        for _ in 0..<6 { await rig.clock.advance(byMs: 600_000) }
        await rig.settle()
        XCTAssertFalse(reconnect.isFinished)
        XCTAssertEqual(rig.central.hangingConnects, 1)

        await rig.transport.disconnect()
        let error = await reconnect.wait()
        XCTAssertNotNil(bleConnectFailure(error), "\(String(describing: error))")
        XCTAssertEqual(rig.central.cancelledConnects, 2)
        await rig.settle()
        XCTAssertEqual(rig.disconnects.count, 4, "\(rig.all.map(bleDescribe))")
        rig.assertGrammar()
    }

    func testDisconnectDuringSetupCancelsTheConnect() async throws {
        var setup = FakeBLEPeripheral.Setup()
        setup.holdAll = [.discover]
        let rig = BLERig(setup: setup)
        let connect = BLEPending { try await rig.transport.connect() }
        let h = try await waitForHandle(rig)
        await h.waitHeld(.discover)
        await rig.transport.disconnect()
        let error = await connect.wait()
        XCTAssertNotNil(bleConnectFailure(error), "\(String(describing: error))")
        let closed = await eventually { !h.isConnected }
        XCTAssertTrue(closed)
        await rig.settle()
        XCTAssertEqual(rig.disconnects.count, 1, "\(rig.all)")
        XCTAssertEqual(rig.connectedCount, 0)
        rig.assertGrammar()
    }

    func testSetupStepTimesOut() async throws {
        var setup = FakeBLEPeripheral.Setup()
        setup.holdAll = [.setNotify]
        let rig = BLERig(setup: setup)
        let connect = BLEPending { try await rig.transport.connect() }
        let h = try await waitForHandle(rig)
        await h.waitHeld(.setNotify)
        await rig.clock.waitForSleepers(1)
        await rig.settle(ms: 10)
        await rig.clock.advance(byMs: rig.config.setupTimeoutMs - 1)
        await rig.settle()
        XCTAssertFalse(connect.isFinished, "gave up before setupTimeoutMs")
        await rig.clock.advance(byMs: 1)
        let error = await connect.wait()
        XCTAssertNotNil(bleConnectFailure(error), "\(String(describing: error))")
        let closed = await eventually { !h.isConnected }
        XCTAssertTrue(closed, "the half-set-up handle must be disconnected")
        await rig.settle()
        XCTAssertEqual(rig.disconnects.count, 1)
        rig.assertGrammar()
    }

    // MARK: Helpers

    private func waitForHandle(_ rig: BLERig, file: StaticString = #filePath, line: UInt = #line) async throws -> FakeBLEPeripheral {
        let ok = await eventually { rig.handleCount >= 1 }
        XCTAssertTrue(ok, "central.connect never called", file: file, line: line)
        return try rig.handle(file: file, line: line)
    }

    private func assertSetupFailure(
        _ setup: FakeBLEPeripheral.Setup, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let rig = BLERig(setup: setup)
        let error = await bleThrown { try await rig.transport.connect() }
        XCTAssertNotNil(bleConnectFailure(error), "\(String(describing: error))", file: file, line: line)
        let h = try rig.handle(file: file, line: line)
        let closed = await eventually { !h.isConnected }
        XCTAssertTrue(closed, "handle left open", file: file, line: line)
        XCTAssertNil(rig.transport.linkInfo, file: file, line: line)
        await rig.settle()
        XCTAssertEqual(rig.all.first, .state(.connecting), file: file, line: line)
        XCTAssertEqual(rig.disconnects.count, 1, "\(rig.all)", file: file, line: line)
        XCTAssertEqual(rig.connectedCount, 0, file: file, line: line)
        rig.assertGrammar(file: file, line: line)
    }
}
