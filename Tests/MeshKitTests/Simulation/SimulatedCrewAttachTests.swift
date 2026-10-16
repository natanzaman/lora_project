import Foundation
import MeshProto
import XCTest
@testable import MeshKit

/// What the demo app does when a crew is created, joined or left while a node is paired (decisions
/// N22: one crew per `Session`): the crew is attached to the live session. The session is not
/// rebuilt on the same transport, because a `MockTransport` (and so a `SimulatedNode`) has one
/// event stream with one reader. UNVERIFIED against a real node.
final class SimulatedCrewAttachTests: XCTestCase {
    private let crewKey = SimRig.crewKey
    private var options: NodeConfigOptions { NodeConfigOptions(blePin: SimRig.pin) }

    /// A node paired with no crew yet: the factory node, connected, nothing attached.
    private func pairedWithoutCrew() async -> (SimRig, NodeConfigExecutor) {
        let rig = await SimRig.make(.factory)
        let executor = NodeConfigExecutor(session: rig.session, clock: rig.clock)
        await rig.startAndWaitReady()
        return (rig, executor)
    }

    func testAttachingACrewToALiveSessionKeepsTheLinkAndOpensTheGateOnlyWhenConfigured() async throws {
        let (rig, executor) = await pairedWithoutCrew()
        XCTAssertEqual(rig.transport.connectCount, 1)
        XCTAssertEqual(rig.node.wantConfigNonces.count, 1)
        let plain = await rig.session.crewMatchHolds()
        XCTAssertNil(plain, "no crew attached yet")

        // What createCrew does on a live session.
        rig.node.setCrew(crewKey)
        await rig.session.requireCrew(crewKey)
        let guardEvents = SessionCollector(await executor.startConnectGuard(crewKey: crewKey))
        let engine = DeliveryEngine(
            cipher: CrewCipher(crewKey: crewKey), sender: rig.session, store: InMemoryDeliveryStore(), clock: rig.clock)
        await engine.start()

        // Still the same link, still ready, no second handshake.
        guard case .ready = await rig.session.state() else { return XCTFail("the link must stay ready") }
        XCTAssertEqual(rig.transport.connectCount, 1)
        XCTAssertEqual(rig.transport.disconnectCount, 0)
        XCTAssertEqual(rig.node.wantConfigNonces.count, 1)

        // The guard checks the already-ready session once and reports the factory node.
        await sessionWaitFor { guardEvents.items.contains { if case .notConfiguredForCrew = $0 { true } else { false } } }
        let match = await rig.session.crewMatchHolds()
        XCTAssertEqual(match, false)
        let gated = await sessionThrownError {
            try await rig.send(port: .privateApp, payload: Data([1, 2, 3]))
        }
        XCTAssertEqual(gated as? PacketSendError, .notConfiguredForCrew)

        // Setting the node up on the same session opens the gate for the engine's texts.
        let applied = try await rig.driving { [crewKey, options] in
            try await executor.apply(crewKey: crewKey, options: options)
        }
        XCTAssertTrue(applied.isConfigured, "\(applied)")
        await rig.waitReady()
        let after = await rig.session.crewMatchHolds()
        XCTAssertEqual(after, true)
        _ = try await engine.send(text: "hello")
        await sessionWaitFor { !rig.node.packets(port: .privateApp).isEmpty }

        await engine.stop()
        await executor.stopConnectGuard()
        await rig.stop()
    }

    func testLeavingTheCrewOnALiveSessionDropsTheGateWithoutReconnecting() async throws {
        let rig = await SimRig.make(.configured(crewKey, blePin: SimRig.pin), crew: crewKey)
        let executor = NodeConfigExecutor(session: rig.session, clock: rig.clock)
        _ = SessionCollector(await executor.startConnectGuard(crewKey: crewKey))
        let engine = DeliveryEngine(
            cipher: CrewCipher(crewKey: crewKey), sender: rig.session, store: InMemoryDeliveryStore(), clock: rig.clock)
        await engine.start()
        await rig.startAndWaitReady()
        let before = await rig.session.crewMatchHolds()
        XCTAssertEqual(before, true)

        // What leaveCrew does on a live session.
        await executor.stopConnectGuard()
        await engine.stop()
        await rig.session.requireCrew(nil)

        guard case .ready = await rig.session.state() else { return XCTFail("the link must stay ready") }
        XCTAssertEqual(rig.transport.connectCount, 1)
        XCTAssertEqual(rig.transport.disconnectCount, 0)
        let after = await rig.session.crewMatchHolds()
        XCTAssertNil(after, "no crew: not gated")

        // The same session takes the next crew: a different key is gated until the node matches it.
        let other = try CrewKey(bytes: Data((0..<32).map { UInt8(200 &- $0) }))
        await rig.session.requireCrew(other)
        let otherMatch = await rig.session.crewMatchHolds()
        XCTAssertEqual(otherMatch, false)
        await rig.stop()
    }

    /// The cause of the stuck "Reading the node's settings" card: the app used to stop the session and
    /// build a new one on the same transport. A rebuilt session needs its own transport: a transport's
    /// event stream has one reader at a time and a session's reader lives as long as the session
    /// (`Session.swift`: "The only reader of transport.events"), so after `stop()` the old reader
    /// still takes events and a second session on the transport races it for `.connected` and the
    /// handshake replies. Which one wins is the scheduler's choice, so the race itself is not
    /// asserted; these two tests pin its two stable halves. This is why the app attaches a crew to
    /// the live session, and gives each pairing its own link.
    func testAStoppedSessionKeepsItsReaderAndTheNodeHandsOutOneTransport() async throws {
        let rig = await SimRig.make(.factory)
        await rig.startAndWaitReady()
        XCTAssertTrue(rig.node.makeTransport() === rig.transport, "a rebuilt session would get the same transport")
        XCTAssertEqual(rig.transport.connectCount, 1)
        XCTAssertEqual(rig.node.wantConfigNonces.count, 1)

        await rig.session.stop()
        guard case .stopped = await rig.session.state() else { return XCTFail("not stopped") }
        // The reader is for the session's lifetime: a restart handshakes again through it.
        await rig.startAndWaitReady()
        XCTAssertEqual(rig.transport.connectCount, 2)
        XCTAssertEqual(rig.node.wantConfigNonces.count, 2)
        await rig.stop()
    }

    /// The other half: while the first session's reader is away from the stream (parked inside an
    /// event it is handling: a `rebooted` makes it handshake again, and the gate holds that write),
    /// a second session on the same transport gets every event and handshakes.
    func testASecondSessionHandshakesWhileTheFirstReaderIsAwayFromTheStream() async throws {
        let clock = ManualClock()
        let node = SimulatedNode(scenario: .factory, clock: clock)
        node.setFriends([])
        let transport = node.makeTransport()
        let gate = SendGate()
        let first = Session(
            transport: GatedTransport(inner: transport, gate: gate), clock: clock,
            config: SessionConfig(heartbeatIntervalMs: 0))
        await first.start()
        let firstReady = await eventually {
            if case .ready = await first.state() { return true } else { return false }
        }
        XCTAssertTrue(firstReady)
        XCTAssertEqual(node.wantConfigNonces.count, 1)

        // The first reader takes `rebooted`, starts a handshake and awaits its want_config write,
        // which the gate holds: from here until `releaseAll` it reads nothing.
        gate.hold { toRadio in
            if case .wantConfigID? = toRadio.payloadVariant { return true } else { return false }
        }
        var rebooted = FromRadio()
        rebooted.rebooted = true
        transport.emit(rebooted)
        let parked = await eventually { gate.heldCount == 1 }
        XCTAssertTrue(parked, "the first session's handshake write was not held")

        // The link drops under it; a second session takes the transport and gets every event.
        await transport.disconnect()
        let second = Session(transport: node.makeTransport(), clock: clock, config: SessionConfig(heartbeatIntervalMs: 0))
        let log = SessionCollector(await second.sessionEvents())
        await second.start()
        let ready = await eventually {
            if case .ready = await second.state() { return true } else { return false }
        }
        let state = await second.state()
        XCTAssertTrue(
            ready,
            "second session never handshaked; state \(state), handshakes \(node.wantConfigNonces.count), log \(log.logs)")
        XCTAssertEqual(node.wantConfigNonces.count, 2)

        await second.stop()
        gate.releaseAll()
        await first.stop()
        node.stop()
    }
}
