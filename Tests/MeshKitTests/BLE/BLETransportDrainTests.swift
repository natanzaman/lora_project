import Foundation
import XCTest
@testable import MeshKit

/// The FromRadio drain: read until empty, one read at a time, triggered after connect,
/// after every FromNum notification and after every successful write, with
/// coalescing that never loses a trigger.
final class BLETransportDrainTests: XCTestCase {
    // MARK: Termination and order

    func testEmptyQueueAtConnectDoesExactlyOneRead() async throws {
        let rig = BLERig()
        let h = try await rig.connectAndSettle()
        await rig.settle()
        XCTAssertEqual(h.reads(), 1)
        XCTAssertTrue(rig.fromRadio.isEmpty)
        XCTAssertEqual(rig.all, [.state(.connecting), .state(.connected)])
    }

    func testValuesQueuedAtConnectAreDeliveredInOrderThenTheDrainStops() async throws {
        var setup = FakeBLEPeripheral.Setup()
        setup.fromRadio = [bleBlob(1), bleBlob(2), bleBlob(3)]
        let rig = BLERig(setup: setup)
        let h = try await rig.connectAndSettle()
        await rig.waitFromRadio(3)
        await rig.settle()
        XCTAssertEqual(rig.fromRadio, [bleBlob(1), bleBlob(2), bleBlob(3)])
        XCTAssertEqual(h.reads(), 4, "3 values and one empty read")
        rig.assertGrammar()
    }

    func testLongQueuesAreDrainedInOrder() async throws {
        var setup = FakeBLEPeripheral.Setup()
        let first = (0..<200).map { bleBlob($0, size: 2 + $0 % 300) }
        setup.fromRadio = first
        let rig = BLERig(setup: setup)
        let h = try await rig.connectAndSettle()
        await rig.waitFromRadio(200)
        XCTAssertEqual(h.reads(), 201)

        let second = (200..<400).map { bleBlob($0, size: 2 + $0 % 300) }
        h.enqueue(contentsOf: second)
        h.notifyFromNum(1)
        await rig.waitFromRadio(400)
        await rig.waitIdle(h)
        XCTAssertEqual(rig.fromRadio, first + second)
        XCTAssertEqual(h.reads(), 402, "one notification, one pass")
        XCTAssertEqual(h.maxInFlight(.read), 1)
        XCTAssertEqual(h.busyRejections, 0)
        rig.assertGrammar()
    }

    func testLargestFromRadioValueIsDeliveredIntact() async throws {
        let rig = BLERig()
        let h = try await rig.connectAndSettle()
        let big = Data((0..<MeshtasticBLE.maxMessageLength).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ 3) })
        h.enqueue(big)
        h.notifyFromNum(1)
        await rig.waitFromRadio(1)
        XCTAssertEqual(rig.fromRadio, [big])
    }

    // MARK: Triggers and coalescing

    func testNotificationsDuringAPassCoalesceIntoExactlyOneExtraPass() async throws {
        var setup = FakeBLEPeripheral.Setup()
        setup.steps[.read] = [.hold]
        let rig = BLERig(setup: setup)
        let connect = BLEPending { try await rig.transport.connect() }
        await rig.waitConnected()
        let h = try rig.handle()
        await h.waitHeld(.read)
        // The held read already came back empty from the node's point of view.
        h.enqueue(bleBlob(1), bleBlob(2))
        for n in 1...10 { h.notifyFromNum(UInt32(n)) }
        await rig.settle()
        XCTAssertEqual(h.reads(), 1, "a second read while one is in flight")
        h.release(.read)

        await rig.waitFromRadio(2)
        await rig.waitIdle(h)
        XCTAssertEqual(rig.fromRadio, [bleBlob(1), bleBlob(2)])
        XCTAssertEqual(h.reads(), 4, "10 notifications during a pass must make exactly one extra pass")
        XCTAssertEqual(h.maxInFlight(.read), 1)
        XCTAssertEqual(h.busyRejections, 0)
        let connectError = await connect.wait()
        XCTAssertNil(connectError)
        rig.assertGrammar()
    }

    func testBurstOfNotificationsWhileAReadIsInFlightMakesOneExtraPass() async throws {
        let rig = BLERig()
        let h = try await rig.connectAndSettle()
        XCTAssertEqual(h.reads(), 1)
        h.hold(.read)
        for n in 1...50 { h.notifyFromNum(UInt32(n)) }
        await h.waitHeld(.read)
        // Every notification reaches the transport while the second read is still out.
        await rig.settle(ms: 50)
        XCTAssertEqual(h.reads(), 2)
        h.releaseAll(.read)
        let done = await eventually { h.reads() >= 3 && h.inFlightCount(.read) == 0 }
        XCTAssertTrue(done)
        await rig.settle()
        XCTAssertEqual(h.reads(), 3, "50 notifications: the pass they arrived in plus one")
        XCTAssertEqual(h.maxInFlight(.read), 1)
    }

    func testNotificationDuringTheFinalEmptyReadIsNotLost() async throws {
        var setup = FakeBLEPeripheral.Setup()
        setup.fromRadio = [bleBlob(1)]
        setup.steps[.read] = [.proceed, .hold]
        let rig = BLERig(setup: setup)
        let connect = BLEPending { try await rig.transport.connect() }
        await rig.waitConnected()
        let h = try rig.handle()
        // Read 2 is the empty one that would end the pass; it is in flight.
        await h.waitHeld(.read)
        await rig.waitFromRadio(1)
        h.enqueue(bleBlob(2))
        h.notifyFromNum(2)
        await rig.settle()
        h.release(.read)

        await rig.waitFromRadio(2)
        await rig.waitIdle(h)
        XCTAssertEqual(rig.fromRadio, [bleBlob(1), bleBlob(2)])
        XCTAssertEqual(h.reads(), 4)
        let connectError = await connect.wait()
        XCTAssertNil(connectError)
        rig.assertGrammar()
    }

    func testEveryNotificationTriggersADrainWhateverItsValue() async throws {
        let rig = BLERig()
        let h = try await rig.connectAndSettle()
        let values: [Data] = [
            bleFromNumBytes(5), bleFromNumBytes(0), Data([1]), Data([1, 0]), Data(), Data([1, 0, 0]),
            Data(repeating: 0, count: 8), bleFromNumBytes(6), bleFromNumBytes(6),
        ]
        for (i, value) in values.enumerated() {
            h.enqueue(bleBlob(i))
            h.notify(value: value)
            await rig.waitFromRadio(i + 1)
        }
        XCTAssertEqual(rig.fromRadio, values.indices.map { bleBlob($0) })
        XCTAssertTrue(rig.disconnects.isEmpty)
        XCTAssertTrue(h.isConnected)
    }

    func testEverySuccessfulWriteTriggersADrain() async throws {
        let rig = BLERig()
        let h = try await rig.connectAndSettle()
        for i in 0..<5 {
            h.enqueue(bleBlob(i))
            try await rig.transport.send(Data([UInt8(i)]))
            await rig.waitFromRadio(i + 1)
        }
        XCTAssertEqual(rig.fromRadio, (0..<5).map { bleBlob($0) })
        XCTAssertEqual(h.notificationsDelivered, 0)
    }

    func testBackToBackNotificationsWithAProducerNeverLoseOrReorder() async throws {
        let rig = BLERig()
        let h = try await rig.connectAndSettle()
        let producer = Task {
            for i in 0..<150 {
                h.enqueue(bleBlob(i))
                h.notifyFromNum(UInt32(i + 1))
                if i % 7 == 0 { await Task.yield() }
            }
        }
        await producer.value
        await rig.waitFromRadio(150)
        await rig.waitIdle(h)
        XCTAssertEqual(rig.fromRadio, (0..<150).map { bleBlob($0) })
        XCTAssertEqual(h.maxInFlight(.read), 1)
        XCTAssertEqual(h.busyRejections, 0)
        XCTAssertLessThanOrEqual(h.reads(), 150 + 151, "bounded: at most one empty read per notification")
        XCTAssertTrue(rig.disconnects.isEmpty)
        rig.assertGrammar()
    }

    func testWritesAndNotificationsTogetherKeepOneReadInFlight() async throws {
        let rig = BLERig()
        let h = try await rig.connectAndSettle()
        let notifier = Task {
            for i in 0..<60 {
                h.enqueue(bleBlob(i))
                h.notifyFromNum(UInt32(i + 1))
                await Task.yield()
            }
        }
        for i in 0..<20 { try await rig.transport.send(Data([UInt8(i)])) }
        await notifier.value
        await rig.waitFromRadio(60)
        await rig.waitIdle(h)
        XCTAssertEqual(rig.fromRadio, (0..<60).map { bleBlob($0) })
        XCTAssertEqual(h.maxInFlight(.read), 1)
        XCTAssertEqual(h.maxInFlight(.write), 1)
        XCTAssertEqual(h.busyRejections, 0)
    }

    // MARK: Read failures

    func testReadErrorDropsTheLink() async throws {
        try await assertReadFailureDropsLink(.operationFailed("Unlikely error."))
    }

    func testReadAuthenticationFailureDropsTheLink() async throws {
        try await assertReadFailureDropsLink(.authenticationFailed("Authentication is insufficient."))
    }

    func testReadTimeoutAfterTheFirstReadUsesTheOperationTimeout() async throws {
        let rig = BLERig()
        let h = try await rig.connectAndSettle()
        h.hold(.read)
        h.notifyFromNum(1)
        await h.waitHeld(.read)
        await rig.clock.waitForSleepers(1)
        await rig.settle(ms: 10)
        await rig.clock.advance(byMs: rig.config.operationTimeoutMs - 1)
        await rig.settle()
        XCTAssertTrue(rig.disconnects.isEmpty, "dropped before operationTimeoutMs")
        XCTAssertTrue(h.isConnected)

        await rig.clock.advance(byMs: 1)
        await rig.waitDisconnects(1)
        XCTAssertNotNil(rig.disconnects.first ?? nil, "a timeout drop needs a reason")
        let closed = await eventually { !h.isConnected }
        XCTAssertTrue(closed, "the handle must be disconnected")
        XCTAssertNil(rig.transport.linkInfo)
        await rig.settle()
        XCTAssertEqual(rig.disconnects.count, 1)
        rig.assertGrammar()
    }

    func testFirstReadOfALinkUsesTheSetupTimeout() async throws {
        var setup = FakeBLEPeripheral.Setup()
        setup.steps[.read] = [.hold]
        let rig = BLERig(setup: setup)
        let connect = BLEPending { try await rig.transport.connect() }
        await rig.waitConnected()
        let h = try rig.handle()
        await h.waitHeld(.read)
        await rig.clock.waitForSleepers(1)
        await rig.settle(ms: 10)
        // Past the operation timeout: the first read may be waiting on the pairing dialog.
        await rig.clock.advance(byMs: rig.config.operationTimeoutMs + 1_000)
        await rig.settle()
        XCTAssertTrue(rig.disconnects.isEmpty, "the first read must get setupTimeoutMs, not operationTimeoutMs")
        await rig.clock.advance(byMs: rig.config.setupTimeoutMs - rig.config.operationTimeoutMs - 1_001)
        await rig.settle()
        XCTAssertTrue(rig.disconnects.isEmpty, "dropped before setupTimeoutMs")

        await rig.clock.advance(byMs: 1)
        await rig.waitDisconnects(1)
        let closed = await eventually { !h.isConnected }
        XCTAssertTrue(closed)
        _ = await connect.wait()
        await rig.settle()
        XCTAssertEqual(rig.disconnects.count, 1)
        rig.assertGrammar()
    }

    // MARK: Link ends mid-drain

    func testDisconnectWhileAReadIsInFlight() async throws {
        var setup = FakeBLEPeripheral.Setup()
        setup.fromRadio = [bleBlob(1), bleBlob(2), bleBlob(3)]
        setup.steps[.read] = [.proceed, .hold]
        let rig = BLERig(setup: setup)
        let connect = BLEPending { try await rig.transport.connect() }
        await rig.waitConnected()
        let h = try rig.handle()
        await h.waitHeld(.read)
        await rig.waitFromRadio(1)

        await rig.transport.disconnect()
        XCTAssertFalse(h.isConnected)
        _ = await connect.wait()
        await rig.settle()
        XCTAssertEqual(rig.disconnects, [nil])
        XCTAssertEqual(rig.fromRadio, [bleBlob(1)], "the in-flight value died with the link")
        XCTAssertEqual(h.reads(), 2, "no read after disconnect")
        XCTAssertNil(rig.transport.linkInfo)
        rig.assertGrammar()
    }

    func testLinkDropWhileAReadIsInFlightReportsThePeripheralsReason() async throws {
        let rig = BLERig()
        let h = try await rig.connectAndSettle()
        h.hold(.read)
        h.enqueue(bleBlob(1))
        h.notifyFromNum(1)
        await h.waitHeld(.read)
        h.dropLink(reason: "The connection has timed out unexpectedly.")
        await rig.waitDisconnects(1)
        await rig.settle()
        XCTAssertEqual(rig.disconnects, ["The connection has timed out unexpectedly."])
        XCTAssertTrue(rig.fromRadio.isEmpty)
        XCTAssertNil(rig.transport.linkInfo)
        rig.assertGrammar()
    }

    func testLinkDropWithoutAReasonReportsBluetoothLinkLost() async throws {
        let rig = BLERig()
        let h = try await rig.connectAndSettle()
        h.dropLink(reason: nil)
        await rig.waitDisconnects(1)
        await rig.settle()
        XCTAssertEqual(rig.disconnects, ["Bluetooth link lost"])
    }

    func testReadFailingWithDisconnectedStopsQuietly() async throws {
        let rig = BLERig()
        let h = try await rig.connectAndSettle()
        h.script(.read, .dropLink("Peer removed pairing information"))
        h.notifyFromNum(1)
        await rig.waitDisconnects(1)
        await rig.settle()
        XCTAssertEqual(rig.disconnects, ["Peer removed pairing information"], "the drop's own reason, reported once")
        rig.assertGrammar()
    }

    func testReadFailureDeliveredAfterTheDisconnectedEventIsNotReportedAgain() async throws {
        let rig = BLERig()
        let h = try await rig.connectAndSettle()
        h.hold(.read)
        h.notifyFromNum(1)
        await h.waitHeld(.read)
        let failLater = h.dropLink(reason: "gone", deferOperationFailures: true)
        await rig.waitDisconnects(1)
        await rig.settle()
        failLater()
        await rig.settle()
        XCTAssertEqual(rig.disconnects, ["gone"])
        rig.assertGrammar()
    }

    // MARK: Helpers

    private func assertReadFailureDropsLink(
        _ failure: BLEError, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let rig = BLERig()
        let h = try await rig.connectAndSettle(file: file, line: line)
        h.script(.read, .fail(failure))
        h.enqueue(bleBlob(1))
        h.notifyFromNum(1)
        await rig.waitDisconnects(1, file: file, line: line)
        XCTAssertNotNil(rig.disconnects.first ?? nil, "a read failure drop needs a reason", file: file, line: line)
        let closed = await eventually { !h.isConnected }
        XCTAssertTrue(closed, "the handle must be disconnected", file: file, line: line)
        let sendError = await bleThrown { try await rig.transport.send(Data([1])) }
        XCTAssertEqual(sendError as? TransportError, .notConnected, file: file, line: line)
        XCTAssertNil(rig.transport.linkInfo, file: file, line: line)
        await rig.settle()
        XCTAssertEqual(rig.disconnects.count, 1, file: file, line: line)
        XCTAssertTrue(rig.fromRadio.isEmpty, file: file, line: line)
        rig.assertGrammar(file: file, line: line)
    }
}
