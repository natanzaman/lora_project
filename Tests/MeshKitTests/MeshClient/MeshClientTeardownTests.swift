import Foundation
import MeshProto
import XCTest
@testable import MeshKit

/// `MeshClient` teardown races from the P2B exit review: a failed pairing torn down through the
/// intent queue, the resumed `.connecting` once the session exists, a session configured without
/// auto-reconnect, `stop()` during `unpair()`, and no crew kept after `stop()`. UNVERIFIED against
/// a real node.
final class MeshClientTeardownTests: XCTestCase {
    private let nodeID = MeshClientRig.nodeID
    private let otherID = "node-b"
    private let crewA = MeshClientRig.crewA
    private let crewB = MeshClientRig.crewB

    private var savedNode: PairingState {
        PairingState(pairedPeripheralId: nodeID, pairedNodeName: "Node A", pairedNodeNum: SimulatedNode.ownNodeNum)
    }

    private func isWaitingToReconnect(_ event: MeshClientEvent) -> Bool {
        if case .session(.state(.waitingToReconnect)) = event { return true } else { return false }
    }

    // Fix 1 (a)
    func testASetCrewWhileAFailedPairingTearsDownLeavesNoFileOfTheOldCrew() async {
        let rig = MeshClientRig()
        rig.node.setPairingSucceeds(false)
        let (client, events) = await rig.startedClient(crew: crewA)
        let stream = await client.events()
        let crewB = crewB
        let reading = Task {
            await readClientEvents(stream) { event in
                guard self.isWaitingToReconnect(event) else { return false }
                await client.setCrew(crewB)
                return true
            }
        }
        await client.pair(nodeID: nodeID, name: "Node A")
        let switched = await reading.value
        XCTAssertTrue(switched)
        let failed = await events.wait { _ in !events.failures.isEmpty }
        XCTAssertTrue(failed)
        await rig.settle(ms: 80)
        XCTAssertFalse(rig.deliveryFileExists(crewA), "the failed pairing's engine wrote the old crew's file again")
        let stored = await rig.memoryPairing?.state
        XCTAssertEqual(stored?.crewKeyId, crewB.crewKey.keyId)
        await client.stop()
    }

    /// A refusing node whose transport holds the failed pairing's teardown in `session.stop()`
    /// (its connect failure never disconnects, so the first disconnect is the teardown's).
    private func refusingGatedRig() -> (MeshClientRig, GatedDisconnectTransport) {
        let rig = MeshClientRig()
        rig.node.setPairingSucceeds(false)
        let gate = GatedDisconnectTransport(rig.link.makeTransport())
        gate.arm()
        rig.discovery.override(id: nodeID, with: gate)
        return (rig, gate)
    }

    // Fix 1 (b)
    func testAPairingStartedWhileAFailedPairingTearsDownIsNotUnpairedByIt() async throws {
        let (rig, gate) = refusingGatedRig()
        let other = SimulatedNode(clock: rig.clock)
        rig.discovery.add(id: otherID, node: other, link: SimulatedLink(node: other))
        let (client, events) = await rig.startedClient(crew: nil)
        await client.pair(nodeID: nodeID, name: "Node A")
        let held = await eventually { gate.isHeld }
        XCTAssertTrue(held, "the failed pairing never reached its session's stop")

        // The user picks another node while the failed one is still being torn down.
        let otherID = otherID
        let pairing = Task { await client.pair(nodeID: otherID, name: "Node B") }
        await rig.settle()
        gate.open()
        await pairing.value
        let ready = await events.waitReady()
        XCTAssertTrue(ready, "links: \(events.links)")
        await rig.settle(ms: 80)

        // From the second pairing's `.connecting` on, nothing of the failed one.
        let items = events.items
        let start = try XCTUnwrap(items.lastIndex {
            if case .link(.connecting(firstPairing: true)) = $0 { return true } else { return false }
        })
        let after = items[start...]
        XCTAssertFalse(after.contains { if case .link(.notPaired) = $0 { return true } else { return false } },
                       "the failed pairing unpaired the new one: \(events.links)")
        XCTAssertFalse(after.contains { if case .pairingFailed = $0 { return true } else { return false } })
        XCTAssertEqual(events.failures.map(\.nodeID), [nodeID])
        XCTAssertTrue(events.links.last.map(isReadyLink) ?? false)
        let session = await client.currentSession()
        XCTAssertNotNil(session)
        // The failed node's teardown ran (and released it) before the new pairing began.
        XCTAssertEqual(rig.discovery.releases, [nodeID])
        await client.stop()
        other.stop()
    }

    // Fix 1: `stop()` waits for a teardown still pending.
    func testStopWaitsForAFailedPairingsTeardown() async {
        let (rig, gate) = refusingGatedRig()
        let (client, _) = await rig.startedClient(crew: crewA)
        await client.pair(nodeID: nodeID, name: "Node A")
        let held = await eventually { gate.isHeld }
        XCTAssertTrue(held, "the failed pairing never reached its session's stop")

        let stopped = NodeConfigDoneFlag()
        let stopping = Task {
            await client.stop()
            stopped.value = true
        }
        await rig.settle()
        XCTAssertFalse(stopped.value, "stop() returned while the failed pairing was still being torn down")
        gate.open()
        await stopping.value
        // Once `stop()` returned, the failed pairing's session is stopped and the node released.
        XCTAssertEqual(rig.discovery.releases, [nodeID])
        let connects = rig.node.transport.connectCount
        await rig.clock.advance(byMs: 60_000)
        await rig.settle()
        XCTAssertEqual(rig.node.transport.connectCount, connects)
    }

    // Fix 2
    func testAResumedPairingSendsConnectingAgainOnceTheSessionExists() async {
        let rig = MeshClientRig(pairing: savedNode)
        rig.discovery.restore = .suspend
        let client = rig.client()
        let stream = await client.events()
        let seen = SessionsSeen()
        let discovery = rig.discovery
        let link = rig.link
        let reading = Task {
            await readClientEvents(stream) { event in
                guard case .link(.connecting(firstPairing: false)) = event else { return false }
                let hasSession = await client.currentSession() != nil
                seen.append(hasSession)
                guard seen.count == 1 else { return true }
                _ = await eventually { discovery.restoreIsSuspended }
                discovery.resumeRestore(link.makeTransport())
                return false
            }
        }
        let starting = Task { await client.start(crew: nil) }
        let read = await reading.value
        await starting.value
        XCTAssertTrue(read, "no second .connecting once the session existed; seen \(seen.all)")
        XCTAssertEqual(seen.all, [false, true])
        await client.stop()
    }

    // Fix 4
    func testAClientConfiguredWithoutAutoReconnectStillFailsARefusedPairing() async {
        let rig = MeshClientRig()
        rig.node.setPairingSucceeds(false)
        let client = MeshClient(
            discovery: rig.discovery, storage: rig.storage, clock: rig.clock,
            config: MeshClientConfig(session: SessionConfig(heartbeatIntervalMs: 0, autoReconnect: false)))
        let events = SessionCollector(await client.events())
        await client.start(crew: nil)
        await client.pair(nodeID: nodeID, name: "Node A")
        let failed = await events.wait { _ in !events.failures.isEmpty && events.links.last == .notPaired }
        XCTAssertTrue(failed, "links: \(events.links)")
        await client.stop()
    }

    // Fix 5
    func testStopDuringUnpairSavesNothingAfterStopReturned() async {
        let rig = MeshClientRig()
        let gate = GatedDisconnectTransport(rig.link.makeTransport())
        rig.discovery.override(id: nodeID, with: gate)
        let (client, _) = await rig.readyClient(crew: nil)
        let saved = await eventually { await rig.memoryPairing?.saveCount == 1 }
        XCTAssertTrue(saved)

        gate.arm()
        let unpairing = Task { await client.unpair() }
        let held = await eventually { gate.isHeld }
        XCTAssertTrue(held, "unpair never reached the session's disconnect")
        // `stop()` waits for the unpair's teardown (F40-2B-6), so the gate opens while it waits.
        let stopping = Task { await client.stop() }
        let began = await eventually { await client.stopBegan }
        XCTAssertTrue(began, "stop() never began")
        gate.open()
        await stopping.value
        let atStop = await rig.memoryPairing?.saveCount
        await unpairing.value
        await rig.settle()
        let after = await rig.memoryPairing?.saveCount
        XCTAssertEqual(after, atStop, "a save landed after stop() returned")
        let stored = await rig.memoryPairing?.state
        XCTAssertNil(stored?.pairedPeripheralId)
    }

    // F40-2B-6: `stop()` waits for a teardown an intent started.

    /// On a ready client with crew A, runs `intent` while the rig holds its engine's save, then
    /// `stop()`: the held save finishes before `stop()` returns.
    private func assertStopWaitsForTheEngineSaveOf(
        _ intent: @escaping @Sendable (MeshClient) async -> Void, file: StaticString = #filePath, line: UInt = #line
    ) async {
        let rig = MeshClientRig()
        let (client, _) = await rig.readyClient(crew: crewA, file: file, line: line)
        let gate = rig.deliverySaves
        let order = rig.deliveryLog
        gate.arm()
        let running = Task { await intent(client) }
        let held = await eventually { gate.isHeld }
        XCTAssertTrue(held, "the teardown never reached its engine's save", file: file, line: line)

        let stopping = Task {
            await client.stop()
            order.record("stop returned")
        }
        let began = await eventually { await client.stopBegan }
        XCTAssertTrue(began, "stop() never began", file: file, line: line)
        gate.open()
        await stopping.value
        await running.value
        let log = order.all
        XCTAssertEqual(log.last, "stop returned", "stop() returned before the engine's save: \(log)", file: file, line: line)
        XCTAssertTrue(log.contains("save \(rig.deliveryURL(crewA.crewKey.keyId).lastPathComponent)"), "\(log)",
                      file: file, line: line)
    }

    /// Starts `intent`, holds the load of the engine it starts, then `stop()`: the engine's late stop
    /// (it saves once loaded) runs before `stop()` returns, and `crew`'s file does not change after.
    private func assertStopWaitsForTheEngineStartOf(
        _ intent: @escaping @Sendable (MeshClient) async -> Void, client: MeshClient, rig: MeshClientRig,
        crew: CrewInvite, file: StaticString = #filePath, line: UInt = #line
    ) async {
        let gate = rig.deliveryLoads
        let order = rig.deliveryLog
        gate.arm()
        let running = Task { await intent(client) }
        let held = await eventually { gate.isHeld }
        XCTAssertTrue(held, "the engine never reached its load", file: file, line: line)

        let stopping = Task {
            await client.stop()
            order.record("stop returned")
        }
        let began = await eventually { await client.stopBegan }
        XCTAssertTrue(began, "stop() never began", file: file, line: line)
        gate.open()
        await stopping.value
        let existedAtStop = rig.deliveryFileExists(crew)
        await running.value
        await rig.settle()
        let log = order.all
        XCTAssertEqual(log.last, "stop returned", "a delivery save landed after stop() returned: \(log)",
                       file: file, line: line)
        XCTAssertTrue(log.contains("save \(rig.deliveryURL(crew.crewKey.keyId).lastPathComponent)"),
                      "the engine's late save never happened: \(log)", file: file, line: line)
        XCTAssertEqual(rig.deliveryFileExists(crew), existedAtStop, "the file changed after stop() returned",
                       file: file, line: line)
    }

    func testStopWaitsForTheEngineStartOfASetCrew() async {
        let rig = MeshClientRig()
        let (client, _) = await rig.readyClient(crew: crewA)
        let crewB = crewB
        await assertStopWaitsForTheEngineStartOf({ await $0.setCrew(crewB) }, client: client, rig: rig, crew: crewB)
    }

    func testStopWaitsForTheEngineStartOfAPair() async {
        let rig = MeshClientRig()
        let (client, _) = await rig.startedClient(crew: crewA)
        let nodeID = nodeID
        await assertStopWaitsForTheEngineStartOf(
            { await $0.pair(nodeID: nodeID, name: "Node A") }, client: client, rig: rig, crew: crewA)
    }

    func testStopWaitsForTheTeardownOfAnUnpair() async {
        await assertStopWaitsForTheEngineSaveOf { await $0.unpair() }
    }

    func testStopWaitsForTheCrewDetachOfASetCrew() async {
        let crewB = crewB
        await assertStopWaitsForTheEngineSaveOf { await $0.setCrew(crewB) }
    }

    func testStopWaitsForTheTeardownOfAPairThatReplacesTheContext() async {
        let nodeID = nodeID
        await assertStopWaitsForTheEngineSaveOf { await $0.pair(nodeID: nodeID, name: "Node A") }
    }

    // F40-2B-6: intents before `start()` are ignored; `start(crew:)` takes the latest invite.
    func testPairSetCrewAndUnpairBeforeStartDoNothing() async {
        let rig = MeshClientRig()
        let client = rig.client()
        let events = SessionCollector(await client.events())
        await client.setCrew(crewB)
        await client.pair(nodeID: nodeID, name: "Node A")
        await client.unpair()
        let epoch = await client.crewEpoch
        XCTAssertEqual(epoch, 0)
        let saves = await rig.memoryPairing?.saveCount
        XCTAssertEqual(saves, 0)
        XCTAssertTrue(rig.discovery.transportCalls.isEmpty)
        XCTAssertFalse(rig.deliveryFileExists(crewB))
        let session = await client.currentSession()
        XCTAssertNil(session)

        // The start sends the first events and is the first crew change; the pairing works as usual.
        await client.start(crew: crewA)
        let changed = await events.wait { _ in !events.pairingChanges.isEmpty }
        XCTAssertTrue(changed)
        let items = events.items
        XCTAssertGreaterThanOrEqual(items.count, 2)
        if case .snapshot = items.first {} else { XCTFail("the stream does not open with the snapshot: \(items)") }
        if items.count >= 2, case .pairingChanged(let pairing, let crewEpoch) = items[1] {
            XCTAssertEqual(pairing.crewKeyId, crewA.crewKey.keyId)
            XCTAssertEqual(crewEpoch, 1)
        } else {
            XCTFail("an event came before the start's .pairingChanged: \(items)")
        }
        await client.pair(nodeID: nodeID, name: "Node A")
        let ready = await events.waitReady()
        XCTAssertTrue(ready, "links: \(events.links)")
        XCTAssertEqual(rig.discovery.transportCalls, [
            RigDiscovery.TransportCall(id: nodeID, crewKeyId: crewA.crewKey.keyId, firstPairing: true),
        ])
        let stored = await rig.memoryPairing?.state
        XCTAssertEqual(stored?.crewKeyId, crewA.crewKey.keyId)
        XCTAssertEqual(stored?.pairedPeripheralId, nodeID)
        await client.stop()
    }

    // m5
    func testStopKeepsNoCrew() async {
        let rig = MeshClientRig()
        let (client, _) = await rig.startedClient(crew: crewA)
        let before = await client.holdsCrew
        XCTAssertTrue(before)
        await client.stop()
        let after = await client.holdsCrew
        XCTAssertFalse(after)
    }
}

/// Whether a session existed at each `.connecting` the test read.
private final class SessionsSeen: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Bool] = []
    func append(_ value: Bool) { lock.withLock { items.append(value) } }
    var count: Int { lock.withLock { items.count } }
    var all: [Bool] { lock.withLock { items } }
}

/// Passes everything to `inner`, except that once armed `disconnect()` waits until `open()`: holds
/// an intent inside `session.stop()`.
final class GatedDisconnectTransport: MeshTransport, @unchecked Sendable {
    private let inner: MeshTransport
    private let lock = NSLock()
    private var armed = false
    private var waiter: CheckedContinuation<Void, Never>?

    init(_ inner: MeshTransport) { self.inner = inner }

    var events: AsyncStream<TransportEvent> { inner.events }
    var isHeld: Bool { lock.withLock { waiter != nil } }

    func arm() { lock.withLock { armed = true } }

    func open() {
        let waiter: CheckedContinuation<Void, Never>? = lock.withLock {
            armed = false
            defer { self.waiter = nil }
            return self.waiter
        }
        waiter?.resume()
    }

    func connect() async throws { try await inner.connect() }

    func send(_ toRadio: Data) async throws { try await inner.send(toRadio) }

    func disconnect() async {
        if lock.withLock({ armed }) {
            await withCheckedContinuation { continuation in
                let resumeNow: Bool = lock.withLock {
                    guard armed else { return true }
                    waiter = continuation
                    return false
                }
                if resumeNow { continuation.resume() }
            }
        }
        await inner.disconnect()
    }
}
