import Foundation
import XCTest
@testable import MeshKit

/// R1: a stopped engine's crew is gone, so a packet fed to `handleInbound` after (or during) `stop()`
/// changes nothing: no replay-window entry, no pending receipt, no save, no update.
final class DeliveryStoppedInboundTests: XCTestCase {
    private let peerB = DeliveryHarness.peerB
    private func textId(_ n: Int) -> UInt64 { 0x2200_0000_0000_0000 + UInt64(n) }

    func testAStoppedEngineIgnoresAValidCrewText() async throws {
        let h = DeliveryHarness(state: .ready(myNodeNum: DeliveryHarness.me))
        await h.startEngine()
        let collector = await h.collect()
        await h.engine.stop()
        let memory = try XCTUnwrap(h.store.memory)
        let savesBefore = await memory.saveCount

        let packet = try h.textPacket(from: peerB, text: "after stop", id: textId(1))
        await h.engine.handleInbound(packet)
        await h.settle()

        let savesAfter = await memory.saveCount
        XCTAssertEqual(savesAfter, savesBefore, "nothing was persisted for the packet")
        let items = await collector.items
        XCTAssertTrue(items.isEmpty, "a dropped-for-stopped packet emits nothing: \(items)")
        let stored = await h.store.snapshot()
        XCTAssertEqual(stored?.pendingReceipts ?? [], [])

        // Started again (same engine, state kept in memory), the packet is new: it was never
        // entered in the replay window and no receipt was queued for it.
        await h.startEngine()
        let pending = await h.store.snapshot()?.pendingReceipts ?? []
        XCTAssertEqual(pending, [], "no pending receipt after start + load")
        await h.engine.handleInbound(packet)
        let accepted = await eventually { await collector.texts.count == 1 }
        XCTAssertTrue(accepted, "the packet was not entered in the replay window while stopped")
        let heard = await collector.memberHeard.count
        XCTAssertEqual(heard, 1)
        await h.engine.stop()
    }

    func testStopDuringTheLoadDropsTheSuspendedPacket() async throws {
        let flaky = DeliveryFlakyStore()
        let h = DeliveryHarness(state: .ready(myNodeNum: DeliveryHarness.me), store: DeliveryStoreBox(custom: flaky))
        let collector = await h.collect()
        let packet = try h.textPacket(from: peerB, text: "during stop", id: textId(2))
        await flaky.holdLoads()
        addTeardownBlock { await flaky.releaseLoads() }
        let engine: DeliveryEngine = h.engine
        let inbound = Task { await engine.handleInbound(packet) }
        let held = await eventually { await flaky.waitingLoads == 1 }
        XCTAssertTrue(held, "handleInbound is suspended in the store load")

        await engine.stop()
        await flaky.releaseLoads()
        await inbound.value
        await h.settle()

        let saves = await flaky.saveCount
        XCTAssertEqual(saves, 0, "the packet was dropped with no persist")
        let stored = await flaky.snapshot
        XCTAssertNil(stored)
        let items = await collector.items
        XCTAssertTrue(items.isEmpty, "a dropped-for-stopped packet emits nothing: \(items)")
    }
}
