import Foundation
import MeshProto
import XCTest
@testable import MeshKit

/// A packet send that is cancelled (a deadline, a caller that gave up) must not be written
/// afterwards: not while it waits for the write lock, and not when it was only just woken
/// from the slot queue or never had to wait. The lock is held by a send parked in the
/// transport (`SendGate`), the node's queue is steered by hand-made `QueueStatus` frames.
final class SessionWriteCancelTests: XCTestCase {
    /// How a background send ended.
    private final class Ended: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Result<UInt32, Error>?
        var result: Result<UInt32, Error>? {
            get { lock.lock(); defer { lock.unlock() }; return stored }
            set { lock.lock(); defer { lock.unlock() }; stored = newValue }
        }
        var error: Error? { if case .failure(let e)? = result { return e } else { return nil } }
        var id: UInt32? { if case .success(let id)? = result { return id } else { return nil } }
    }

    private func text(_ marker: UInt8) -> OutgoingPacket {
        OutgoingPacket(
            portNum: Int(PortNum.textMessageApp.rawValue), payload: Data([marker]), to: MeshKit.broadcastNode,
            channel: 0, wantAck: false)
    }

    private func launch(_ rig: SessionRig, _ packet: OutgoingPacket) -> (Task<Void, Never>, Ended) {
        let ended = Ended()
        let task = Task {
            do { ended.result = .success(try await rig.session.send(packet)) } catch { ended.result = .failure(error) }
        }
        return (task, ended)
    }

    /// The node stays silent: every `QueueStatus` is delivered by hand.
    private func manualRig() async -> (SessionRig, SendGate) {
        let gate = SendGate()
        let rig = await SessionRig.make(sendGate: gate)
        rig.node.sendsQueueStatus = false
        await rig.startAndWaitReady()
        return (rig, gate)
    }

    private func status(_ rig: SessionRig, free: UInt32, maxlen: UInt32) async {
        let before = rig.events.queueStatuses.count
        rig.emit([.fromRadio(Fixtures.queueStatus(res: 0, free: free, maxlen: maxlen, meshPacketId: 0))])
        let ok = await eventually { rig.events.queueStatuses.count > before }
        XCTAssertTrue(ok, "queue status not handled")
    }

    /// Text payload markers written to the wire, in order.
    private func markers(_ rig: SessionRig) -> [UInt8] {
        rig.sentPackets.compactMap { packet in
            guard case .decoded(let d)? = packet.payloadVariant, d.portnum == .textMessageApp else { return nil }
            return d.payload.first
        }
    }

    /// Parks a first send in the transport, so it holds the write lock.
    private func holdTheLock(_ rig: SessionRig, _ gate: SendGate, marker: UInt8 = 0xB0) async -> (Task<Void, Never>, Ended) {
        gate.holdTextPackets()
        let holder = launch(rig, text(marker))
        await sessionWaitFor { gate.heldCount == 1 }
        return holder
    }

    // MARK: Cancelled while waiting for the write lock

    func testSendCancelledWhileWaitingForTheWriteLockThrowsAndWritesNothing() async throws {
        let (rig, gate) = await manualRig()
        await status(rig, free: 2, maxlen: 2)
        let (holderTask, holder) = await holdTheLock(rig, gate)

        let (victimTask, victim) = launch(rig, text(0xC1))
        await rig.settle()  // queued behind the holder
        XCTAssertNil(victim.result)
        victimTask.cancel()
        // Still behind the lock: it must leave the line by itself.
        let ended = await eventually { victim.result != nil }
        XCTAssertTrue(ended, "the cancelled send kept waiting for the write lock")
        XCTAssertTrue(victim.error is CancellationError, "\(String(describing: victim.result))")

        gate.releaseAll()
        await holderTask.value
        XCTAssertNotNil(holder.id)
        await victimTask.value
        XCTAssertEqual(markers(rig), [0xB0], "the cancelled packet was written")

        // Its slot is back (2 slots: the holder's is taken, the victim's was given back).
        let (_, next) = launch(rig, text(0xD1))
        let sent = await eventually { next.result != nil }
        XCTAssertTrue(sent, "the next send waits for a slot the cancelled one kept")
        XCTAssertNotNil(next.id, "\(String(describing: next.result))")
        XCTAssertEqual(markers(rig), [0xB0, 0xD1])

        // Nothing of the cancelled send is pending: a link loss reports exactly the two writes.
        rig.transport.simulateDrop(reason: "gone")
        let lost = await rig.senderEvents.waitForResults(2)
        XCTAssertTrue(lost)
        await rig.settle()
        XCTAssertEqual(Set(rig.senderEvents.results.map(\.id)), Set([holder.id, next.id].compactMap { $0 }))
        XCTAssertEqual(rig.senderEvents.results.count, 2)
        await rig.stop()
    }

    /// Woken from the slot queue, then cancelled in the line for the lock: the senders behind
    /// it in the slot queue are still served, and its slot goes to them.
    func testCancelledAfterWakeFromTheSlotQueueStillServesTheWaitersBehindIt() async throws {
        let (rig, gate) = await manualRig()
        await status(rig, free: 1, maxlen: 4)
        let (holderTask, _) = await holdTheLock(rig, gate)  // takes the only slot

        let (victimTask, victim) = launch(rig, text(0xC1))
        await rig.settle()
        let (behindTask, behind) = launch(rig, text(0xC2))
        await rig.settle()
        let (lastTask, last) = launch(rig, text(0xC3))
        await rig.settle()

        // Room for all: the victim is woken and queues for the lock, the others follow it.
        await status(rig, free: 4, maxlen: 4)
        await rig.settle()
        victimTask.cancel()
        let ended = await eventually { victim.result != nil }
        XCTAssertTrue(ended, "the cancelled send kept waiting for the write lock")
        XCTAssertTrue(victim.error is CancellationError, "\(String(describing: victim.result))")

        gate.releaseAll()
        await holderTask.value
        await behindTask.value
        await lastTask.value
        XCTAssertNotNil(behind.id, "\(String(describing: behind.result))")
        XCTAssertNotNil(last.id, "\(String(describing: last.result))")
        XCTAssertEqual(markers(rig), [0xB0, 0xC2, 0xC3], "in order, without the cancelled one")
        await rig.stop()
    }

    /// A task that is already cancelled when it reaches a busy lock does not queue at all.
    func testAlreadyCancelledSendDoesNotQueueForABusyLock() async throws {
        let (rig, gate) = await manualRig()
        let (holderTask, _) = await holdTheLock(rig, gate)

        let ended = Ended()
        let packet = text(0xC1)
        let victimTask = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            do { ended.result = .success(try await rig.session.send(packet)) } catch { ended.result = .failure(error) }
        }
        let done = await eventually { ended.result != nil }
        XCTAssertTrue(done, "the cancelled send queued for the write lock")
        XCTAssertTrue(ended.error is CancellationError, "\(String(describing: ended.result))")

        gate.releaseAll()
        await holderTask.value
        await victimTask.value
        XCTAssertEqual(markers(rig), [0xB0])
        await rig.stop()
    }

    // MARK: Cancelled with the lock free

    /// Nothing stands in the way, but the task is cancelled: not written, nothing registered,
    /// the slot given back.
    func testCancelledSendIsNotWrittenEvenWithTheLockFree() async throws {
        let (rig, _) = await manualRig()
        await status(rig, free: 1, maxlen: 1)
        let ended = Ended()
        let packet = text(0xC1)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            do { ended.result = .success(try await rig.session.send(packet)) } catch { ended.result = .failure(error) }
        }
        await task.value
        XCTAssertTrue(ended.error is CancellationError, "\(String(describing: ended.result))")
        XCTAssertEqual(markers(rig), [], "written although cancelled")

        // The only slot is free again: the next send does not wait for the queue.
        let (_, next) = launch(rig, text(0xD1))
        let sent = await eventually { next.result != nil }
        XCTAssertTrue(sent, "the next send waits for a slot the cancelled one kept")
        let id = try XCTUnwrap(next.id)
        XCTAssertEqual(markers(rig), [0xD1])
        rig.transport.simulateDrop(reason: "gone")
        await rig.senderEvents.waitForResults(1)
        await rig.settle()
        XCTAssertEqual(rig.senderEvents.results.map(\.id), [id], "the cancelled send left a pending entry")
        await rig.stop()
    }

    /// Not cancelled: unchanged.
    func testUncancelledSendsBehindTheLockAreWrittenInOrder() async throws {
        let (rig, gate) = await manualRig()
        let (holderTask, _) = await holdTheLock(rig, gate)
        let (aTask, a) = launch(rig, text(0xA1))
        await rig.settle()
        let (bTask, b) = launch(rig, text(0xA2))
        await rig.settle()
        gate.releaseAll()
        await holderTask.value
        await aTask.value
        await bTask.value
        XCTAssertNotNil(a.id)
        XCTAssertNotNil(b.id)
        XCTAssertEqual(markers(rig), [0xB0, 0xA1, 0xA2])
        await rig.stop()
    }

    // MARK: Stress, control writes, node pin

    /// Both orders of "the lock is released" and "the waiter is cancelled", many times: the
    /// cancelled sender is never written, the sender behind it always is, a later send goes out.
    func testCancelAndReleaseInEitherOrderNeverWritesTheVictimAndNeverStallsTheLine() async throws {
        let (rig, gate) = await manualRig()
        var expected: [UInt8] = []
        for round in 0..<60 {
            let (holderTask, _) = await holdTheLock(rig, gate)
            let (victimTask, victim) = launch(rig, text(0xC1))
            await rig.settle(ms: 3)
            let (behindTask, behind) = launch(rig, text(0xC2))
            await rig.settle(ms: 3)
            if round % 2 == 0 {
                victimTask.cancel()
                let ended = await eventually { victim.result != nil }
                XCTAssertTrue(ended, "round \(round): the cancelled send kept waiting")
                gate.releaseAll()
            } else {
                gate.releaseAll()
                victimTask.cancel()
            }
            await holderTask.value
            await victimTask.value
            await behindTask.value
            XCTAssertTrue(victim.error is CancellationError, "round \(round): \(String(describing: victim.result))")
            XCTAssertNotNil(behind.id, "round \(round): \(String(describing: behind.result))")
            let (laterTask, later) = launch(rig, text(0xD1))
            let sent = await eventually { later.result != nil }
            XCTAssertTrue(sent, "round \(round): a later send never went out")
            await laterTask.value
            expected += [0xB0, 0xC2, 0xD1]
            XCTAssertEqual(markers(rig), expected, "round \(round)")
            if markers(rig) != expected { break }
        }
        await rig.stop()
    }

    /// Handshake and heartbeat writes keep their place in line whatever happens to their caller.
    func testControlWritesStayNonCancellable() async throws {
        let (rig, gate) = await manualRig()
        let (holderTask, _) = await holdTheLock(rig, gate)
        let wantsBefore = rig.wantConfigNonces.count
        let refresh = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try? await rig.session.refreshConfig()
        }
        await rig.settle()
        XCTAssertEqual(rig.wantConfigNonces.count, wantsBefore, "written before the lock was free")
        gate.releaseAll()
        await holderTask.value
        let written = await eventually { rig.wantConfigNonces.count == wantsBefore + 1 }
        XCTAssertTrue(written, "the cancelled caller's want_config was dropped")
        await refresh.value
        await rig.stop()
    }

    /// A send for our own node must not go out through another one. The session is ready on
    /// another node by the time the pinned send gets the lock (a re-read answered by a
    /// different node while the lock was held).
    func testPinnedSendIsRefusedWhenTheSessionIsOnAnotherNodeAfterTheLockWait() async throws {
        let gate = SendGate()
        let other: UInt32 = 0x2222_0002
        let rig = await SessionRig.make(ids: SessionIdSource(script: [5000, 5001, 5002]), sendGate: gate)
        rig.node.sendsQueueStatus = false
        await rig.startAndWaitReady()
        let (holderTask, _) = await holdTheLock(rig, gate)

        let admin = OutgoingPacket(portNum: Int(PortNum.adminApp.rawValue), payload: Data([0x08, 0x02]), to: rig.ownNum)
        let pinned = Ended()
        let pinnedTask = Task {
            do { pinned.result = .success(try await rig.session.send(admin, expectingNode: rig.ownNum)) } catch { pinned.result = .failure(error) }
        }
        await rig.settle()
        // A re-read starts (its want_config waits for the lock too) and the node that answers is another one.
        let reread = Task { try? await rig.session.refreshConfig() }
        await sessionWaitFor { await rig.session.state() == .handshaking }
        rig.emit([.fromRadio(Fixtures.myInfo(nodeNum: other)), .fromRadio(Fixtures.configComplete(nonce: 5002))])
        await rig.waitState(.ready(myNodeNum: other))
        XCTAssertNil(pinned.result)

        gate.releaseAll()
        await holderTask.value
        await pinnedTask.value
        await reread.value
        XCTAssertEqual(pinned.error as? PacketSendError, .notReady, "\(String(describing: pinned.result))")
        XCTAssertEqual(markers(rig), [0xB0])
        XCTAssertEqual(rig.sentPackets.count, 1, "the admin packet was written through another node")
        await rig.stop()
    }
}
