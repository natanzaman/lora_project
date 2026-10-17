import Foundation
import XCTest
@testable import MeshKit

/// `BLETransport.restored(central:)`: the restored list is final only once the central left
/// `.unknown`, so it waits for that (bounded by `waitMs` on the clock) before reading it.
final class BLETransportRestoreTests: XCTestCase {
    private let restoredID = BLEPeripheralID(UUID(uuidString: "0B1E0000-0000-4000-8000-00000000AA01")!)
    private let otherID = BLEPeripheralID(UUID(uuidString: "0B1E0000-0000-4000-8000-00000000AA02")!)

    /// Starts `restored` in a task; the box is nil while it runs, then holds its result.
    private func startRestore(
        _ central: FakeBLECentral, clock: ManualClock, waitMs: Int64 = 5_000
    ) -> (box: BLEBox<BLETransport??>, task: Task<Void, Never>) {
        let box = BLEBox<BLETransport??>(nil)
        let task = Task {
            let transport = await BLETransport.restored(central: central, clock: clock, waitMs: waitMs)
            box.value = .some(transport)
        }
        return (box, task)
    }

    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
        try? await Task.sleep(nanoseconds: 30_000_000)
    }

    func testReturnsTheRestoredTransportOnceTheCentralLeavesUnknown() async throws {
        let clock = ManualClock()
        let central = FakeBLECentral(state: .unknown)
        let (box, _) = startRestore(central, clock: clock)
        await clock.waitForSleepers(1)
        await settle()
        XCTAssertTrue(box.value == nil, "returned before the central settled")

        // The system fills the list just before it reports the settled state.
        central.restoredPeripheralIDs = [restoredID, otherID]
        central.setState(.poweredOn)
        let finished = await eventually { box.value != nil }
        XCTAssertTrue(finished, "never returned after the central settled")
        let transport = try XCTUnwrap(box.value ?? nil)
        XCTAssertEqual(transport.peripheralID, restoredID, "the first restored id")
        XCTAssertEqual(clock.sleeperCount, 0, "the wait timer must be cancelled")
    }

    func testMatchingFindsTheIDAnywhereInTheRestoredListAndNothingElse() async throws {
        let central = FakeBLECentral(state: .poweredOn)
        central.restoredPeripheralIDs = [otherID, restoredID]
        let found = await BLETransport.restored(central: central, matching: restoredID, clock: ManualClock())
        XCTAssertEqual(found?.peripheralID, restoredID)
        let missing = BLEPeripheralID(UUID(uuidString: "0B1E0000-0000-4000-8000-00000000AA03")!)
        let none = await BLETransport.restored(central: central, matching: missing, clock: ManualClock())
        XCTAssertNil(none, "another restored node is not the one asked for")
    }

    func testASettledCentralReturnsWithoutWaitingOnTheClock() async throws {
        let clock = ManualClock()
        let central = FakeBLECentral(state: .poweredOff)
        central.restoredPeripheralIDs = [restoredID]
        let (box, _) = startRestore(central, clock: clock)
        let finished = await eventually { box.value != nil }
        XCTAssertTrue(finished)
        XCTAssertEqual((box.value ?? nil)?.peripheralID, restoredID)
    }

    func testReturnsNilAfterWaitMsWhenNothingWasRestored() async {
        let clock = ManualClock()
        let central = FakeBLECentral(state: .unknown)
        let (box, _) = startRestore(central, clock: clock, waitMs: 5_000)
        await clock.waitForSleepers(1)
        await clock.advance(byMs: 4_999)
        await settle()
        XCTAssertTrue(box.value == nil, "gave up before waitMs")

        await clock.advance(byMs: 1)
        let finished = await eventually { box.value != nil }
        XCTAssertTrue(finished, "never gave up after waitMs")
        XCTAssertNil(box.value ?? nil)
    }

    func testAfterWaitMsAnIDAlreadyKnownIsStillUsed() async {
        let clock = ManualClock()
        let central = FakeBLECentral(state: .unknown)
        central.restoredPeripheralIDs = [restoredID]
        let (box, _) = startRestore(central, clock: clock, waitMs: 1_000)
        await clock.waitForSleepers(1)
        await clock.advance(byMs: 1_000)
        let finished = await eventually { box.value != nil }
        XCTAssertTrue(finished)
        XCTAssertEqual((box.value ?? nil)?.peripheralID, restoredID)
    }

    func testCancellationReturnsAtOnce() async {
        let clock = ManualClock()
        let central = FakeBLECentral(state: .unknown)
        let (box, task) = startRestore(central, clock: clock)
        await clock.waitForSleepers(1)
        task.cancel()
        let finished = await eventually { box.value != nil }
        XCTAssertTrue(finished, "a cancelled restore must return without the clock moving")
        XCTAssertNil(box.value ?? nil)
        XCTAssertEqual(clock.sleeperCount, 0)
    }
}
