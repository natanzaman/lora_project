import Foundation
import MeshProto
import XCTest
@testable import MeshKit

/// The executor's status for the app (N38): busy, transaction open, node restarting, marked nodes;
/// first element the current value, later ones only on a change, with no polling by the app.
/// No real node: UNVERIFIED on hardware.
final class NodeConfigStatusTests: XCTestCase {
    private let crewKey = try! CrewKey(bytes: Data((0..<32).map { UInt8($0) }))
    private var options: NodeConfigOptions { NodeConfigOptions(blePin: 100_000 + 4711) }
    private let own = Fixtures.ownNodeNum

    private func makeRig(store: NodeMarkStore? = nil) async -> (SessionRig, NodeConfigExecutor) {
        let rig = await SessionRig.make()
        rig.node.emulatesAdmin = true
        rig.node.adminReboot = .dropLink
        rig.node.adminRebootDelayMs = 2000
        var fw = rig.node.firmware
        fw.channels[0] = Channel()
        NodeConfigStep.apply(
            NodeConfigChannelWrite(
                index: 0, role: .primary, name: crewKey.channelName, psk: crewKey.channelPSK, positionPrecision: 32),
            to: &fw.channels[0])
        rig.node.firmware = fw
        let executor = NodeConfigExecutor(session: rig.session, clock: rig.clock, markStore: store)
        return (rig, executor)
    }

    private func collect(_ executor: NodeConfigExecutor) async -> SessionCollector<NodeConfigStatus> {
        SessionCollector(await executor.statusChanges())
    }

    private func settle(_ collector: SessionCollector<NodeConfigStatus>, until predicate: @escaping @Sendable (NodeConfigStatus) -> Bool) async {
        let ok = await collector.wait { $0.last.map(predicate) ?? false }
        XCTAssertTrue(ok, "status never reached the expected value: \(collector.items)")
    }

    func testStatusOfAnIdleExecutor() async throws {
        let (rig, executor) = await makeRig(store: InMemoryNodeMarkStore([7]))
        await rig.startAndWaitReady()
        let status = await executor.status()
        XCTAssertEqual(status, NodeConfigStatus(busy: false, transactionOpen: false, nodeRestarting: false, markedNodes: [7]))
        let marked = await executor.markedNodes()
        XCTAssertEqual(marked, [7])
    }

    func testTheFirstElementIsTheCurrentValue() async throws {
        let (rig, executor) = await makeRig()
        await rig.startAndWaitReady()
        await rig.session.holdSends(node: own)
        let stream = await executor.statusChanges()
        var iterator = stream.makeAsyncIterator()
        let first = await iterator.next()
        XCTAssertEqual(first, NodeConfigStatus(nodeRestarting: true))
    }

    /// A run shows busy, then the open transaction with the node marked, then idle again; no two
    /// neighbouring elements are equal; a second stream sees the same.
    func testARunShowsBusyTransactionOpenAndMarkedAndEndsIdle() async throws {
        let (rig, executor) = await makeRig(store: InMemoryNodeMarkStore())
        await rig.startAndWaitReady()
        let one = await collect(executor)
        let two = await collect(executor)
        let report = try await nodeConfigDriving(rig) { [crewKey, options] in
            try await executor.apply(crewKey: crewKey, options: options)
        }
        XCTAssertTrue(report.isConfigured)
        await settle(one) { $0 == NodeConfigStatus() }
        await settle(two) { $0 == NodeConfigStatus() }
        for collector in [one, two] {
            let items = collector.items
            XCTAssertEqual(items.first, NodeConfigStatus(), "starts with the current value")
            XCTAssertTrue(items.contains { $0.busy && !$0.transactionOpen }, "\(items)")
            XCTAssertTrue(
                items.contains { $0.busy && $0.transactionOpen && $0.markedNodes == [own] }, "open transaction marks the node: \(items)")
            for (a, b) in zip(items, items.dropFirst()) { XCTAssertNotEqual(a, b, "only changes are told: \(items)") }
        }
        XCTAssertEqual(one.items, two.items)
    }

    /// A node restarting after a commit shows `nodeRestarting` while the session holds it.
    func testAnUntimedHoldShowsAndEnds() async throws {
        let (rig, executor) = await makeRig()
        await rig.startAndWaitReady()
        let stream = await collect(executor)
        await rig.session.holdSends(node: own)
        await settle(stream) { $0.nodeRestarting }
        await rig.session.releaseSendHold()
        await settle(stream) { !$0.nodeRestarting }
        XCTAssertEqual(stream.items, [NodeConfigStatus(), NodeConfigStatus(nodeRestarting: true), NodeConfigStatus()])
    }

    func testAHoldOnAnotherNodeIsNotRestarting() async throws {
        let (rig, executor) = await makeRig()
        await rig.startAndWaitReady()
        await rig.session.holdSends(node: 0x2222_0002)
        let status = await executor.status()
        XCTAssertFalse(status.nodeRestarting)
    }

    /// A timed hold ends by time: no hold change reaches the session's listeners then, so the
    /// executor's own timer on the clock tells the stream.
    func testATimedHoldEndsByTimeWithoutPolling() async throws {
        let (rig, executor) = await makeRig()
        await rig.startAndWaitReady()
        let stream = await collect(executor)
        let until = rig.clock.nowMs() + 10_000
        await rig.session.holdSends(node: own, untilMs: until)
        await settle(stream) { $0.nodeRestarting }
        let parked = await eventually { rig.clock.sleeperCount >= 1 }
        XCTAssertTrue(parked, "no timer for the end of the hold")
        await rig.advance(9_999)
        await rig.settle()
        XCTAssertEqual(stream.items.last?.nodeRestarting, true, "still held 1 ms before its time")
        await rig.advance(1)
        await settle(stream) { !$0.nodeRestarting }
    }

    /// A timed hold also ends when the session leaves `.ready`.
    func testATimedHoldEndsWhenTheSessionLeavesReady() async throws {
        let (rig, executor) = await makeRig()
        await rig.startAndWaitReady()
        let stream = await collect(executor)
        await rig.session.holdSends(node: own, untilMs: rig.clock.nowMs() + 60_000)
        await settle(stream) { $0.nodeRestarting }
        rig.transport.simulateDrop(reason: "node restarted")
        await settle(stream) { !$0.nodeRestarting }
        let stillHeld = await rig.session.activeSendHold()
        XCTAssertNil(stillHeld)
    }

    /// A stream whose executor is gone ends.
    func testTheStreamFinishesWhenTheExecutorGoesAway() async throws {
        let (rig, _) = await makeRig()
        await rig.startAndWaitReady()
        let finished = SendableBox(false)
        do {
            let executor = NodeConfigExecutor(session: rig.session, clock: rig.clock)
            let stream = await executor.statusChanges()
            Task {
                for await _ in stream {}
                finished.value = true
            }
            await rig.session.holdSends(node: own, untilMs: rig.clock.nowMs() + 60_000)
            _ = await executor.status()
        }
        let ended = await eventually { finished.value }
        XCTAssertTrue(ended, "the stream outlived the executor")
    }

    /// A subscriber that goes away is dropped (the next change does not need it).
    func testACancelledSubscriberDoesNotStopTheOthers() async throws {
        let (rig, executor) = await makeRig()
        await rig.startAndWaitReady()
        let gone = await collect(executor)
        let kept = await collect(executor)
        gone.cancel()
        await rig.settle()
        await rig.session.holdSends(node: own)
        await settle(kept) { $0.nodeRestarting }
    }
}
