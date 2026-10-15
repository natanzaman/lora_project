import Foundation
import XCTest
@testable import MeshKit

/// B8: while Bluetooth is switched off `connect()` waits for it without the ready timeout, so the
/// reconnect loop does not spin; a radio that is only unknown or resetting still times out.
final class BLETransportPowerWaitTests: XCTestCase {
    func testPoweredOffWaitsPastTheReadyTimeoutThenConnects() async throws {
        let rig = BLERig(state: .poweredOff)
        let connect = BLEPending { try await rig.transport.connect() }
        await rig.clock.waitForSleepers(1)
        await rig.settle(ms: 10)
        for _ in 0..<5 {
            await rig.clock.advance(byMs: rig.config.bluetoothReadyTimeoutMs)
            await rig.settle()
        }
        XCTAssertFalse(connect.isFinished, "gave up while Bluetooth was off")
        XCTAssertEqual(rig.central.connectCalls, 0)
        XCTAssertEqual(rig.disconnects.count, 0)

        rig.central.setState(.poweredOn)
        let error = await connect.wait()
        XCTAssertNil(error)
        XCTAssertEqual(rig.central.connectCalls, 1)
        await rig.waitConnected()
        rig.assertGrammar()
    }

    func testCancellingWhileBluetoothIsOffEndsTheConnectPromptly() async throws {
        let rig = BLERig(state: .poweredOff)
        let connect = BLEPending { try await rig.transport.connect() }
        await rig.clock.waitForSleepers(1)
        await rig.settle(ms: 10)
        connect.task.cancel()
        // No clock advance: the wait must not need its timer to notice.
        let error = await connect.wait()
        XCTAssertNotNil(bleConnectFailure(error), "\(String(describing: error))")
        XCTAssertEqual(rig.central.connectCalls, 0)
        await rig.settle()
        XCTAssertEqual(rig.disconnects.count, 1)
        rig.assertGrammar()
    }

    func testTheWaitItselfThrowsCancellationErrorWhenCancelled() async throws {
        let rig = BLERig(state: .poweredOff)
        let central = rig.central, clock = rig.clock
        let task = Task {
            try await central.waitUntilPoweredOn(timeoutMs: 5_000, waitsWhilePoweredOff: true, clock: clock)
        }
        await clock.waitForSleepers(1)
        task.cancel()
        do {
            try await task.value
            XCTFail("returned although Bluetooth is off")
        } catch is CancellationError {
        } catch {
            XCTFail("expected CancellationError, got \(error)")
        }
    }

    func testResettingAndUnknownStillTimeOutAfterTheReadyTimeout() async throws {
        for state in [BLECentralState.resetting, .unknown] {
            let rig = BLERig(state: state)
            let connect = BLEPending { try await rig.transport.connect() }
            await rig.clock.waitForSleepers(1)
            await rig.settle(ms: 10)
            await rig.clock.advance(byMs: rig.config.bluetoothReadyTimeoutMs - 1)
            await rig.settle()
            XCTAssertFalse(connect.isFinished, "\(state): gave up before bluetoothReadyTimeoutMs")
            await rig.clock.advance(byMs: 1)
            let error = await connect.wait()
            XCTAssertNotNil(bleConnectFailure(error), "\(state): \(String(describing: error))")
            XCTAssertEqual(rig.central.connectCalls, 0)
            await rig.settle()
            XCTAssertEqual(rig.disconnects.count, 1, "\(state)")
            rig.assertGrammar()
        }
    }

    func testARadioThatStopsBeingOffAndSticksInResettingTimesOut() async throws {
        let rig = BLERig(state: .poweredOff)
        let connect = BLEPending { try await rig.transport.connect() }
        await rig.clock.waitForSleepers(1)
        await rig.settle(ms: 10)
        await rig.clock.advance(byMs: rig.config.bluetoothReadyTimeoutMs * 3)
        await rig.settle()
        XCTAssertFalse(connect.isFinished)
        rig.central.setState(.resetting)
        for _ in 0..<2 {
            await rig.clock.advance(byMs: rig.config.bluetoothReadyTimeoutMs)
            await rig.settle()
        }
        let error = await connect.wait()
        XCTAssertNotNil(bleConnectFailure(error), "\(String(describing: error))")
        rig.assertGrammar()
    }

    func testUnauthorizedAndUnsupportedStillFailAtOnce() async throws {
        for state in [BLECentralState.unauthorized, .unsupported] {
            let rig = BLERig(state: state)
            let error = await bleThrown { try await rig.transport.connect() }
            XCTAssertNotNil(bleConnectFailure(error), "\(state): \(String(describing: error))")
            XCTAssertEqual(rig.central.connectCalls, 0)
        }
    }
}
