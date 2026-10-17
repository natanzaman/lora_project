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

    // MARK: stop() during the first load (send, send event, markRead)

    /// Holds the first load, runs `call` in a Task, stops the engine, releases the load, and returns
    /// the call's result with the store's save count and the emitted updates.
    private func stopDuringLoad<T: Sendable>(
        _ call: @escaping @Sendable (DeliveryEngine) async -> T
    ) async throws -> (result: T, saves: Int, items: [DeliveryUpdate]) {
        let flaky = DeliveryFlakyStore()
        let h = DeliveryHarness(state: .ready(myNodeNum: DeliveryHarness.me), store: DeliveryStoreBox(custom: flaky))
        let collector = await h.collect()
        await flaky.holdLoads()
        addTeardownBlock { await flaky.releaseLoads() }
        let engine: DeliveryEngine = h.engine
        let task = Task { await call(engine) }
        let held = await eventually { await flaky.waitingLoads == 1 }
        XCTAssertTrue(held, "the call is suspended in the store load")
        await engine.stop()
        await flaky.releaseLoads()
        let result = await task.value
        await h.settle()
        let saves = await flaky.saveCount
        let items = await collector.items
        return (result, saves, items)
    }

    func testStopDuringTheLoadRefusesSendText() async throws {
        let r = try await stopDuringLoad { engine -> String in
            do { _ = try await engine.send(text: "late"); return "sent" } catch { return "\(error)" }
        }
        XCTAssertEqual(r.result, "\(DeliveryError.stopped)")
        XCTAssertEqual(r.saves, 0, "nothing was persisted for the crew that was left")
        XCTAssertTrue(r.items.isEmpty, "no record update: \(r.items)")
    }

    func testStopDuringTheLoadRefusesSendEvent() async throws {
        let r = try await stopDuringLoad { engine -> String in
            do { _ = try await engine.send(event: .here, ref: "poi:stage"); return "sent" } catch { return "\(error)" }
        }
        XCTAssertEqual(r.result, "\(DeliveryError.stopped)")
        XCTAssertEqual(r.saves, 0, "nothing was persisted for the crew that was left")
        XCTAssertTrue(r.items.isEmpty, "no record update: \(r.items)")
    }

    func testStopDuringTheLoadDoesNotRecordARead() async throws {
        let r = try await stopDuringLoad { engine in
            await engine.markReadOutcome(fromNode: DeliveryHarness.peerB, msgId: 0x2200_0000_0000_0009, receivedAtMs: 0, now: 0)
        }
        XCTAssertEqual(r.result, .notRecorded)
        XCTAssertEqual(r.saves, 0, "nothing was persisted for the crew that was left")
        XCTAssertTrue(r.items.isEmpty, "no update: \(r.items)")
    }
}
