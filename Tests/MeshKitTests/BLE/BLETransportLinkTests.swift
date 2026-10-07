import Foundation
import MeshProto
import XCTest
@testable import MeshKit

/// How a link ends: exactly one `.disconnected` per link, nothing after it, old
/// handles ignored after a reconnect, idempotent `disconnect()`, no leaks.
final class BLETransportLinkTests: XCTestCase {
    // MARK: Ends of a link

    func testPeripheralDropEmitsOneDisconnectedWithItsReason() async throws {
        let rig = BLERig()
        let h = try await rig.connectAndSettle()
        h.dropLink(reason: "The connection has timed out unexpectedly.")
        await rig.waitDisconnects(1)
        await rig.settle()
        XCTAssertEqual(rig.disconnects, ["The connection has timed out unexpectedly."])
        XCTAssertNil(rig.transport.linkInfo)
        let error = await bleThrown { try await rig.transport.send(Data([1])) }
        XCTAssertEqual(error as? TransportError, .notConnected)
        rig.assertGrammar()
    }

    func testServicesChangedDropsTheLink() async throws {
        let rig = BLERig()
        let h = try await rig.connectAndSettle()
        h.servicesChanged()
        await rig.waitDisconnects(1)
        XCTAssertNotNil(rig.disconnects.first ?? nil, "a services-changed drop needs a reason")
        let closed = await eventually { !h.isConnected }
        XCTAssertTrue(closed, "the handle must be disconnected")
        XCTAssertNil(rig.transport.linkInfo)

        let h2 = try await rig.connectAndSettle()
        XCTAssertFalse(h2 === h)
        XCTAssertTrue(h2.log.contains { if case .discover = $0 { return true } else { return false } })
        await rig.settle()
        XCTAssertEqual(rig.disconnects.count, 1)
        rig.assertGrammar()
    }

    func testDisconnectIsIdempotent() async throws {
        let rig = BLERig()
        let h = try await rig.connectAndSettle()
        async let a: Void = rig.transport.disconnect()
        async let b: Void = rig.transport.disconnect()
        _ = await (a, b)
        await rig.transport.disconnect()
        await rig.settle()
        XCTAssertEqual(rig.disconnects, [nil])
        XCTAssertFalse(h.isConnected)
        XCTAssertGreaterThanOrEqual(h.disconnectCalls, 1)
        rig.assertGrammar()
    }

    func testDisconnectWithNothingOpenEmitsNothing() async throws {
        let rig = BLERig()
        await rig.transport.disconnect()
        await rig.settle()
        XCTAssertTrue(rig.all.isEmpty)

        let h = try await rig.connectAndSettle()
        h.dropLink(reason: "gone")
        await rig.waitDisconnects(1)
        await rig.transport.disconnect()
        await rig.settle()
        XCTAssertEqual(rig.disconnects, ["gone"], "the link was already down")
    }

    func testConnectAfterADropGetsAFreshHandle() async throws {
        let rig = BLERig()
        let h1 = try await rig.connectAndSettle()
        h1.dropLink(reason: "gone")
        await rig.waitDisconnects(1)
        XCTAssertNil(rig.transport.linkInfo)

        var setup = rig.central.setup
        setup.maxWriteWithResponse = 300
        rig.central.setup = setup
        let h2 = try await rig.connectAndSettle()
        XCTAssertFalse(h1 === h2)
        XCTAssertEqual(rig.central.connectCalls, 2)
        XCTAssertEqual(rig.transport.linkInfo?.maxWriteWithResponse, 300)
        XCTAssertTrue(h2.isSubscribedToFromNum)
        h2.enqueue(bleBlob(1))
        h2.notifyFromNum(1)
        await rig.waitFromRadio(1)
        try await rig.transport.send(Data([9]))
        XCTAssertEqual(h2.writes.map(\.value), [Data([9])])
        XCTAssertTrue(h1.writes.isEmpty)
        rig.assertGrammar()
    }

    // MARK: Stale handles

    func testOldHandleIsNeverUsedAfterReconnect() async throws {
        let rig = BLERig()
        let h1 = try await rig.connectAndSettle()
        h1.dropLink(reason: "gone")
        await rig.waitDisconnects(1)
        let h2 = try await rig.connectAndSettle()
        let oldCalls = h1.callsAfterDrop
        let oldLog = h1.log

        for i in 0..<5 {
            h2.enqueue(bleBlob(i))
            h2.notifyFromNum(UInt32(i + 1))
            try await rig.transport.send(Data([UInt8(i)]))
        }
        // Late activity on the dead handle goes nowhere.
        h1.notifyFromNum(1)
        h1.servicesChanged()
        await rig.waitFromRadio(5)
        await rig.settle()
        XCTAssertEqual(h1.callsAfterDrop, oldCalls, "operations sent to the old handle")
        XCTAssertEqual(h1.log, oldLog)
        XCTAssertEqual(h2.writes.count, 5)
        XCTAssertEqual(rig.disconnects.count, 1)
        rig.assertGrammar()
    }

    func testStaleReadFailureAfterReconnectIsIgnored() async throws {
        let rig = BLERig()
        let h1 = try await rig.connectAndSettle()
        h1.hold(.read)
        h1.notifyFromNum(1)
        await h1.waitHeld(.read)
        // The link-level event arrives first; the read's own failure much later.
        let failStaleRead = h1.dropLink(reason: "out of range", deferOperationFailures: true)
        await rig.waitDisconnects(1)

        let connect = BLEPending { try await rig.transport.connect() }
        let setUp = await eventually {
            rig.handleCount == 2 && (rig.central.current?.isSubscribedToFromNum ?? false)
        }
        XCTAssertTrue(setUp, "the new link never got set up")
        failStaleRead()
        let error = await connect.wait()
        XCTAssertNil(error)
        await rig.waitConnected(2)
        let h2 = try rig.handle()
        h2.enqueue(bleBlob(1))
        h2.notifyFromNum(1)
        await rig.waitFromRadio(1)
        await rig.settle()
        XCTAssertEqual(rig.disconnects, ["out of range"], "the stale read must not end the new link")
        XCTAssertTrue(h2.isConnected)
        try await rig.transport.send(Data([1]))
        rig.assertGrammar()
    }

    func testEventsOfAHandleBeingClosedAreNotReportedAfterItsDisconnected() async throws {
        let rig = BLERig()
        let h = try await rig.connectAndSettle()
        h.setHoldDisconnect(true)
        h.script(.read, .fail(.operationFailed("Unlikely error.")))
        h.notifyFromNum(1)
        let asked = await eventually { h.disconnectCalls >= 1 }
        XCTAssertTrue(asked, "a read error must disconnect the handle")
        // The peripheral is still talking while the transport is closing it.
        h.enqueue(bleBlob(1))
        h.notifyFromNum(2)
        h.notifyFromNum(1)
        h.servicesChanged()
        await rig.settle()
        h.releaseDisconnect()
        await rig.waitDisconnects(1)
        await rig.settle()
        XCTAssertEqual(rig.disconnects.count, 1, "\(rig.all.map(bleDescribe))")
        rig.assertGrammar()

        let h2 = try await rig.connectAndSettle()
        try await rig.transport.send(Data([1]))
        XCTAssertEqual(h2.writes.count, 1)
        await rig.settle()
        XCTAssertEqual(rig.disconnects.count, 1)
    }

    /// A stack that never confirms the disconnect must not hang `disconnect()` (and
    /// so `Session.stop()`) or block the next connect forever.
    func testDisconnectThatNeverCompletesIsBoundedByTheOperationTimeout() async throws {
        let rig = BLERig()
        let h = try await rig.connectAndSettle()
        h.setHoldDisconnect(true)
        let done = BLEBox(false)
        let disconnecting = Task {
            await rig.transport.disconnect()
            done.value = true
        }
        let asked = await eventually { h.disconnectCalls >= 1 }
        XCTAssertTrue(asked)
        await rig.waitDisconnects(1)
        XCTAssertFalse(done.value, "returned before the close finished or timed out")
        let returned = await rig.advance(until: { done.value }, maxMs: BLETransportConfig.defaultOperationTimeoutMs + 1_000)
        XCTAssertTrue(returned, "disconnect() hung on a close that never completes")
        await disconnecting.value

        let h2 = try await rig.connectAndSettle()
        XCTAssertFalse(h2 === h)
        try await rig.transport.send(Data([1]))
        XCTAssertEqual(h2.writes.count, 1)
        h.releaseDisconnect()
        await rig.settle()
        XCTAssertEqual(rig.disconnects, [nil])
        rig.assertGrammar()
    }

    func testManyConnectDropCyclesKeepTheEventOrder() async throws {
        let rig = BLERig()
        for i in 0..<8 {
            let h = try await rig.connectAndSettle()
            h.enqueue(bleBlob(i))
            h.notifyFromNum(UInt32(i + 100))
            await rig.waitFromRadio(i + 1)
            switch i % 4 {
            case 0: await rig.transport.disconnect()
            case 1: h.dropLink(reason: "drop \(i)")
            case 2: h.servicesChanged()
            default: h.notifyFromNum(1)
            }
            await rig.waitDisconnects(i + 1)
            let closed = await eventually { !h.isConnected }
            XCTAssertTrue(closed, "cycle \(i): handle left open")
        }
        await rig.settle()
        XCTAssertEqual(rig.central.connectCalls, 8)
        XCTAssertEqual(rig.disconnects.count, 8)
        XCTAssertEqual(rig.fromRadio, (0..<8).map { bleBlob($0) })
        rig.assertGrammar()
    }

    // MARK: Lifetime

    func testTransportIsReleasedAfterDisconnect() async throws {
        let central = FakeBLECentral()
        let weak = try await useAndRelease(central: central) { transport, h in
            await transport.disconnect()
            XCTAssertFalse(h.isConnected)
        }
        let released = await eventually { weak.value == nil }
        XCTAssertTrue(released, "BLETransport leaked after disconnect()")
    }

    func testTransportIsReleasedAfterTheLinkDrops() async throws {
        let central = FakeBLECentral()
        let weak = try await useAndRelease(central: central) { _, h in
            h.dropLink(reason: "gone")
        }
        let released = await eventually { weak.value == nil }
        XCTAssertTrue(released, "BLETransport leaked after a link drop")
    }

    func testTransportIsReleasedWhenItsSessionStops() async throws {
        let central = FakeBLECentral()
        let node = MockNode()
        let meshNode = FakeMeshtasticNode(node: node, central: central)
        let clock = ManualClock()
        let weakTransport: BLEWeakBox<BLETransport>
        let weakSession: BLEWeakBox<Session>
        do {
            let transport = BLETransport(central: central, peripheralID: BLERig.peripheralID, clock: clock)
            let session = Session(
                transport: transport, clock: clock, config: SessionConfig(heartbeatIntervalMs: 0),
                random: { 0.5 }, idSource: { 4242 })
            weakTransport = BLEWeakBox(transport)
            weakSession = BLEWeakBox(session)
            await session.start()
            let ready = await eventually { if case .ready = await session.state() { return true } else { return false } }
            XCTAssertTrue(ready, "session never became ready over BLE")
            await session.stop()
        }
        XCTAssertGreaterThan(meshNode.notified.count, 0)
        let released = await eventually { weakSession.value == nil && weakTransport.value == nil }
        XCTAssertTrue(released, "session: \(weakSession.value == nil ? "released" : "leaked"), transport: \(weakTransport.value == nil ? "released" : "leaked")")
    }

    /// Connects a transport, moves some data, runs `end`, stops consuming its events
    /// and drops every strong reference. Returns a weak reference to it.
    private func useAndRelease(
        central: FakeBLECentral, _ end: (BLETransport, FakeBLEPeripheral) async throws -> Void
    ) async throws -> BLEWeakBox<BLETransport> {
        let clock = ManualClock()
        let transport = BLETransport(central: central, peripheralID: BLERig.peripheralID, clock: clock)
        let events = SessionCollector(transport.events)
        try await transport.connect()
        let h = try XCTUnwrap(central.current)
        h.enqueue(bleBlob(1))
        h.notifyFromNum(1)
        try await transport.send(Data([1]))
        let got = await events.wait { $0.contains(.fromRadio(bleBlob(1))) }
        XCTAssertTrue(got)
        try await end(transport, h)
        _ = await events.wait { $0.contains { if case .state(.disconnected) = $0 { return true } else { return false } } }
        events.cancel()
        return BLEWeakBox(transport)
    }
}
