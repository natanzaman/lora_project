import Foundation
import XCTest
@testable import MeshKit

/// `SimulatedWorld`, the scripted `NodeDiscovery`: scan on the world's clock, one `SimulatedLink`
/// transport per pairing, the crew handed to the node. No Bluetooth, no serial port.
final class SimulatedWorldTests: XCTestCase {
    private let crewKey = SimRig.crewKey
    private let idA = "5A000000-0000-4000-8000-0000000000A1"
    private let idB = "5A000000-0000-4000-8000-0000000000B2"

    private func makeWorld(clock: ManualClock, scanIntervalMs: Int64 = 2_000) -> SimulatedWorld {
        SimulatedWorld(
            entries: [
                .init(id: idA, name: "Alpha (sim)", rssi: -52, node: SimulatedNode(clock: clock)),
                .init(id: idB, name: "Bravo (sim)", rssi: -71, node: SimulatedNode(clock: clock)),
            ],
            clock: clock, scanIntervalMs: scanIntervalMs)
    }

    private func isReady(_ session: Session) async -> Bool {
        if case .ready = await session.state() { return true } else { return false }
    }

    private func driveUntilReady(_ session: Session, clock: ManualClock, maxSteps: Int = 2000) async -> Bool {
        for _ in 0..<maxSteps {
            if await isReady(session) { return true }
            await clock.advance(byMs: 250)
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        return await isReady(session)
    }

    private final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [DiscoveredNode] = []
        func append(_ node: DiscoveredNode) { lock.withLock { items.append(node) } }
        var all: [DiscoveredNode] { lock.withLock { items } }
    }

    // MARK: Entries

    func testEntriesAndLookup() {
        let world = makeWorld(clock: ManualClock())
        XCTAssertEqual(world.entries.map(\.id), [idA, idB])
        XCTAssertEqual(world.entry(idB)?.name, "Bravo (sim)")
        XCTAssertEqual(world.entry(idB)?.rssi, -71)
        XCTAssertNil(world.entry("nope"))
    }

    func testSetFriendsReachesEveryNode() {
        let world = makeWorld(clock: ManualClock())
        world.setFriends(SimulatedNode.sampleFriends)
        for entry in world.entries {
            XCTAssertEqual(entry.node.friends.map(\.nodeNum), SimulatedNode.sampleFriends.map(\.nodeNum), entry.id)
        }
    }

    // MARK: Scan

    func testScanYieldsEveryEntryEachIntervalOnTheWorldClock() async throws {
        let clock = ManualClock()
        let world = makeWorld(clock: clock)
        let seen = Seen()
        let consumer = Task {
            for try await node in world.scan() { seen.append(node) }
        }
        let firstRound = await eventually { seen.all.count == 2 }
        XCTAssertTrue(firstRound)
        // The demo's wobble, `(round + |rssi|) % 5 - 2`: round 0 gives 0 for -52 and -1 for -71.
        XCTAssertEqual(seen.all, [
            DiscoveredNode(id: idA, name: "Alpha (sim)", rssi: -52),
            DiscoveredNode(id: idB, name: "Bravo (sim)", rssi: -72),
        ])
        // Parked on the world's clock, not on real time: nothing more until it moves.
        let parked = await clock.waitForSleepers(1)
        XCTAssertTrue(parked)
        XCTAssertEqual(clock.nextDeadline, clock.nowMs() + 2_000)
        await clock.advance(byMs: 1_999)
        XCTAssertEqual(seen.all.count, 2)
        await clock.advance(byMs: 1)
        let secondRound = await eventually { seen.all.count == 4 }
        XCTAssertTrue(secondRound)
        // Round 1: +1 for -52 and 0 for -71.
        XCTAssertEqual(Array(seen.all[2...]), [
            DiscoveredNode(id: idA, name: "Alpha (sim)", rssi: -51),
            DiscoveredNode(id: idB, name: "Bravo (sim)", rssi: -71),
        ])
        consumer.cancel()
        _ = await consumer.result
    }

    func testADuplicateIdIsScannedOnceAsItsFirstEntry() async throws {
        let clock = ManualClock()
        let world = SimulatedWorld(
            entries: [
                .init(id: idA, name: "Alpha (sim)", rssi: -52, node: SimulatedNode(clock: clock)),
                .init(id: idA, name: "Alpha again", rssi: -60, node: SimulatedNode(clock: clock)),
                .init(id: idB, name: "Bravo (sim)", rssi: -71, node: SimulatedNode(clock: clock)),
            ],
            clock: clock)
        let seen = Seen()
        let consumer = Task {
            for try await node in world.scan() { seen.append(node) }
        }
        let parked = await clock.waitForSleepers(1)
        XCTAssertTrue(parked)
        _ = await eventually { seen.all.count >= 2 }
        XCTAssertEqual(seen.all.map(\.id), [idA, idB])
        XCTAssertEqual(seen.all.first?.name, "Alpha (sim)")
        consumer.cancel()
        _ = await consumer.result
    }

    func testScanHonoursTheIntervalAndStopsWhenTheConsumerStops() async throws {
        let clock = ManualClock()
        let world = makeWorld(clock: clock, scanIntervalMs: 500)
        let seen = Seen()
        let consumer = Task {
            for try await node in world.scan() { seen.append(node) }
        }
        _ = await eventually { seen.all.count == 2 }
        _ = await clock.waitForSleepers(1)
        XCTAssertEqual(clock.nextDeadline, clock.nowMs() + 500)
        consumer.cancel()
        _ = await consumer.result
        // The scan loop leaves the clock: nobody is parked any more.
        let left = await eventually { clock.sleeperCount == 0 }
        XCTAssertTrue(left)
        await clock.advance(byMs: 5_000)
        XCTAssertEqual(seen.all.count, 2)
    }

    // MARK: Transport

    func testTransportSetsTheCrewAndASessionHandshakesOverIt() async throws {
        let clock = ManualClock()
        let world = makeWorld(clock: clock)
        let node = try XCTUnwrap(world.entry(idA)?.node)
        // Without a crew the simulation cannot seal a friend's text.
        XCTAssertNil(node.receiveText(from: 0x51A0_2001, text: "before"))

        let transport = try XCTUnwrap(world.transport(for: idA, crew: crewKey, firstPairing: true))
        XCTAssertNotNil(node.receiveText(from: 0x51A0_2001, text: "after"), "the node holds the crew now")
        XCTAssertNil(world.entry(idB)?.node.receiveText(from: 0x51A0_2001, text: "other"), "only that entry's node")

        let session = Session(transport: transport, clock: clock, config: SessionConfig(heartbeatIntervalMs: 0))
        await session.start()
        let ready = await driveUntilReady(session, clock: clock)
        XCTAssertTrue(ready)
        XCTAssertEqual(node.wantConfigNonces.count, 1)
        await session.stop()
        node.stop()
    }

    func testTransportWithoutACrewClearsTheNodesCrew() throws {
        let world = makeWorld(clock: ManualClock())
        let node = try XCTUnwrap(world.entry(idA)?.node)
        node.setCrew(crewKey)
        XCTAssertNotNil(world.transport(for: idA, crew: nil, firstPairing: false))
        XCTAssertNil(node.receiveText(from: 0x51A0_2001, text: "x"))
    }

    func testUnknownIdGivesNoTransport() {
        let world = makeWorld(clock: ManualClock())
        XCTAssertNil(world.transport(for: "5A000000-0000-4000-8000-0000000000FF", crew: crewKey, firstPairing: true))
    }

    func testASecondPairingRetiresTheFirstTransportAndHandshakes() async throws {
        let clock = ManualClock()
        let world = makeWorld(clock: clock)
        let first = try XCTUnwrap(world.transport(for: idA, crew: crewKey, firstPairing: true))
        let second = try XCTUnwrap(world.transport(for: idA, crew: crewKey, firstPairing: false))
        XCTAssertFalse((first as AnyObject) === (second as AnyObject), "one transport per pairing")

        // The retired transport refuses to connect and its event stream has ended.
        do {
            try await first.connect()
            XCTFail("a retired transport must not connect")
        } catch {}
        var iterator = first.events.makeAsyncIterator()
        let next = await iterator.next()
        XCTAssertNil(next, "the retired transport's events end")

        let session = Session(transport: second, clock: clock, config: SessionConfig(heartbeatIntervalMs: 0))
        await session.start()
        let ready = await driveUntilReady(session, clock: clock)
        XCTAssertTrue(ready)
        await session.stop()
        world.entry(idA)?.node.stop()
    }

    func testRefusedPairingEntryFailsConnect() async throws {
        let clock = ManualClock()
        let world = makeWorld(clock: clock)
        world.entry(idB)?.node.setPairingSucceeds(false)
        let transport = try XCTUnwrap(world.transport(for: idB, crew: crewKey, firstPairing: true))
        do {
            try await transport.connect()
            XCTFail("a refused pairing must fail connect")
        } catch {}
        let session = Session(transport: transport, clock: clock, config: SessionConfig(heartbeatIntervalMs: 0))
        await session.start()
        let ready = await driveUntilReady(session, clock: clock, maxSteps: 40)
        XCTAssertFalse(ready)
        await session.stop()
        world.entry(idB)?.node.stop()
    }

    // MARK: The rest of NodeDiscovery

    func testCrewChangedReachesTheNode() throws {
        let world = makeWorld(clock: ManualClock())
        let node = try XCTUnwrap(world.entry(idB)?.node)
        world.crewChanged(id: idB, crew: crewKey)
        XCTAssertNotNil(node.receiveText(from: 0x51A0_2001, text: "x"))
        world.crewChanged(id: idB, crew: nil)
        XCTAssertNil(node.receiveText(from: 0x51A0_2001, text: "y"))
        world.crewChanged(id: "unknown", crew: crewKey)  // no entry: nothing happens
        XCTAssertNil(world.entry(idA)?.node.receiveText(from: 0x51A0_2001, text: "z"))
    }

    func testNoRadioNoRestoreAndNoOps() async throws {
        let world = makeWorld(clock: ManualClock())
        let discovery: NodeDiscovery = world
        XCTAssertNil(discovery.bluetoothStates())
        try await discovery.waitUntilReady()
        let restored = await discovery.restoredTransport(matching: idA)
        XCTAssertNil(restored)
        discovery.release(id: idA)
        // Releasing does not take the node away: it still pairs.
        XCTAssertNotNil(discovery.transport(for: idA, crew: nil, firstPairing: false))
    }
}
