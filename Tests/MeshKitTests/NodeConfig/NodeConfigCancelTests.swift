import Foundation
import MeshProto
import XCTest
@testable import MeshKit

/// Cancelling `apply` (spec 13.4 "Cancelling", N30): before `begin_edit_settings` it stops after
/// the write in flight; inside the transaction it counts as a failure of the next write (nothing
/// more of the plan, the discard reboot written once and never repeated); while a discard is
/// pending it abandons the discard; after the commit was handed over nothing on the wire changes.
/// No real node: everything here is UNVERIFIED on hardware.
final class NodeConfigCancelTests: XCTestCase {
    private let crewKey = try! CrewKey(bytes: Data((0..<32).map { UInt8($0) }))
    private var options: NodeConfigOptions { NodeConfigOptions(blePin: 100_000 + 4711) }

    // The factory plan: set_channel 0, begin, lora, position, bluetooth, telemetry, commit.

    /// Cancels a task from inside the transport when the node is sent a matching admin write, so
    /// the cancel lands after that write was handed over and before its answer is handled.
    private final class CancelTrigger: @unchecked Sendable {
        private let lock = NSLock()
        private var task: Task<Void, Never>?
        private var fired = false
        private(set) var firedAt: Int?

        func set(_ task: Task<Void, Never>) {
            lock.lock()
            self.task = task
            let cancelNow = fired
            lock.unlock()
            if cancelNow { task.cancel() }
        }

        func fire() {
            lock.lock()
            fired = true
            let t = task
            lock.unlock()
            t?.cancel()
        }
    }

    private struct Run {
        let rig: SessionRig
        let executor: NodeConfigExecutor
        let faults: MockAdminFaults
        let trigger: CancelTrigger
        let done: NodeConfigDoneFlag
        let outcome: ResultBox
        /// The connect guard's events, when the run started one.
        let events: SessionCollector<NodeConfigGuardEvent>?
        var task: Task<Void, Never>

        func cancel() { task.cancel() }
    }

    private final class ResultBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Result<NodeConfigReport, Error>?
        var value: Result<NodeConfigReport, Error>? {
            get { lock.lock(); defer { lock.unlock() }; return stored }
            set { lock.lock(); defer { lock.unlock() }; stored = newValue }
        }
    }

    /// An `apply` on a factory node. `cancelOn` cancels the run when the node is sent a write for
    /// which it answers true; `reboots` scripts the discard reboot writes.
    private func startRun(
        sendGate: SendGate? = nil,
        failAt: Int? = nil, fault: MockAdminFaults.Fault = .reject(3),
        reboots: [MockAdminFaults.RebootAction] = [.swallow], then rest: MockAdminFaults.RebootAction? = .swallow,
        restartMs: Int64 = 2000,
        cancelOn matches: (@Sendable (AdminMessage) -> Bool)? = nil,
        hook: (@Sendable (MockNode, AdminMessage) -> Void)? = nil,
        guarded: Bool = false, onFail: ((MockNode) -> @Sendable () -> Void)? = nil,
        node configure: (SessionRig) -> Void = { _ in }
    ) async -> Run {
        let rig = await SessionRig.make(sendGate: sendGate)
        rig.node.emulatesAdmin = true
        rig.node.adminReboot = .dropLink
        rig.node.adminRebootDelayMs = restartMs
        configure(rig)
        let executor = NodeConfigExecutor(session: rig.session, clock: rig.clock)
        let faults = MockAdminFaults(node: rig.node, failAt: failAt, fault: fault)
        faults.scriptReboots(reboots, then: rest)
        faults.install(on: rig.transport, clock: rig.clock)
        faults.onFail(onFail?(rig.node))
        let trigger = CancelTrigger()
        let events = guarded ? SessionCollector(await executor.startConnectGuard(crewKey: crewKey)) : nil
        if matches != nil || hook != nil {
            rig.transport.responder = { [faults, node = rig.node] toRadio in
                if case .packet(let p)? = toRadio.payloadVariant, case .decoded(let d)? = p.payloadVariant,
                   d.portnum == .adminApp, let admin = try? AdminMessage(serializedBytes: d.payload) {
                    if matches?(admin) == true { trigger.fire() }
                    hook?(node, admin)
                }
                return faults.respond(to: toRadio)
            }
        }
        await rig.startAndWaitReady()
        return start(rig, executor, faults, trigger, events)
    }

    private func start(
        _ rig: SessionRig, _ executor: NodeConfigExecutor, _ faults: MockAdminFaults, _ trigger: CancelTrigger,
        _ events: SessionCollector<NodeConfigGuardEvent>?
    ) -> Run {
        let done = NodeConfigDoneFlag()
        let outcome = ResultBox()
        let (key, options) = (crewKey, options)
        let task = Task {
            do { outcome.value = .success(try await executor.apply(crewKey: key, options: options)) } catch { outcome.value = .failure(error) }
            done.value = true
        }
        trigger.set(task)
        return Run(rig: rig, executor: executor, faults: faults, trigger: trigger, done: done, outcome: outcome, events: events, task: task)
    }

    /// Advances the manual clock in steps (with real pauses so tasks run) until `condition`.
    @discardableResult
    private func drive(_ rig: SessionRig, stepMs: Int64 = 250, maxMs: Int64 = 400_000, until condition: @Sendable () -> Bool) async -> Bool {
        var spent: Int64 = 0
        while !condition() {
            if spent >= maxMs { return false }
            await rig.clock.advance(byMs: stepMs)
            spent += stepMs
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        return true
    }

    private func finished(_ run: Run) async -> Error? {
        let ended = await drive(run.rig) { run.done.value }
        XCTAssertTrue(ended, "apply never finished")
        guard case .failure(let error)? = run.outcome.value else {
            XCTFail("apply succeeded: \(String(describing: run.outcome.value))")
            return nil
        }
        return error
    }

    private func isAdmin(_ matches: @escaping @Sendable (AdminMessage.OneOf_PayloadVariant) -> Bool) -> @Sendable (AdminMessage) -> Bool {
        { admin in admin.payloadVariant.map(matches) ?? false }
    }

    private let onSetChannel0: @Sendable (AdminMessage) -> Bool = { admin in
        if case .setChannel(let c)? = admin.payloadVariant, c.index == 0 { return true }
        return false
    }
    private let onBegin: @Sendable (AdminMessage) -> Bool = { admin in
        if case .beginEditSettings? = admin.payloadVariant { return true }
        return false
    }
    private let onTelemetry: @Sendable (AdminMessage) -> Bool = { admin in
        if case .setModuleConfig? = admin.payloadVariant { return true }
        return false
    }
    private let onCommit: @Sendable (AdminMessage) -> Bool = { admin in
        if case .commitEditSettings? = admin.payloadVariant { return true }
        return false
    }

    // MARK: Before begin_edit_settings

    /// A cancel before `begin_edit_settings`: it stops after the write in flight (channel
    /// writes already accepted stay), writes nothing else, and no reboot at all.
    func testCancelBeforeBeginStopsAfterTheWriteInFlightWithNoReboot() async throws {
        let run = await startRun(cancelOn: onSetChannel0)
        let error = await finished(run)
        XCTAssertTrue(error is CancellationError, "\(String(describing: error))")
        await run.rig.settle()
        XCTAssertEqual(nodeConfigAdminNames(run.faults.sent), ["set_channel 0 PRIMARY"])
        XCTAssertTrue(run.faults.reboots.isEmpty, "a reboot was written for a cancel before the transaction")
        XCTAssertEqual(run.rig.node.firmware.channels[0].settings.name, crewKey.channelName, "an accepted channel write stays")
        await run.rig.stop()
    }

    /// A cancelled task never starts the transaction either: `begin_edit_settings` not handed over.
    func testACancelledRunNeverOpensTheTransaction() async throws {
        let rig = await SessionRig.make()
        rig.node.emulatesAdmin = true
        let executor = NodeConfigExecutor(session: rig.session, clock: rig.clock)
        await rig.startAndWaitReady()
        rig.node.resetObservations()
        let (key, options) = (crewKey, options)
        let task = Task { () -> NodeConfigReport in
            while !Task.isCancelled { await Task.yield() }
            return try await executor.apply(crewKey: key, options: options)
        }
        task.cancel()
        let result = await task.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
        await rig.settle()
        let names = nodeConfigAdminNames(rig.node.adminReceived)
        XCTAssertFalse(names.contains("begin"), "\(names)")
        XCTAssertFalse(names.contains { $0.hasPrefix("reboot") }, "\(names)")
        await rig.stop()
    }

    /// Deterministic form: `begin_edit_settings` waits for a free slot in the node's queue (the
    /// answer to the channel write said none are free) and the run is cancelled there. The write
    /// was never handed to the node, so no transaction was opened: no reboot at all.
    func testCancelWhileBeginWaitsForAQueueSlotOpensNoTransactionAndWritesNoReboot() async throws {
        let run = await startRun(node: { $0.node.queueFree = 0 })
        let waiting = await eventually { nodeConfigAdminNames(run.faults.sent) == ["set_channel 0 PRIMARY"] }
        XCTAssertTrue(waiting)
        await run.rig.settle(ms: 150)
        XCTAssertFalse(run.done.value, "begin_edit_settings should be waiting for a slot")
        run.cancel()
        let error = await finished(run)
        XCTAssertTrue(error is CancellationError, "\(String(describing: error))")
        await run.rig.settle()
        XCTAssertEqual(nodeConfigAdminNames(run.faults.sent), ["set_channel 0 PRIMARY"])
        XCTAssertTrue(run.faults.reboots.isEmpty)
        await run.rig.stop()
    }

    // MARK: Inside the transaction

    /// Deterministic form: the first `set_config` waits for a slot (the node's answer to
    /// `begin_edit_settings` said none are free) and the run is cancelled there. Nothing more of
    /// the plan is written; the discard reboot is, once, as soon as the node has a slot again.
    func testCancelWhileTheFirstSetConfigWaitsForASlotWritesTheDiscardRebootOnce() async throws {
        let run = await startRun(reboots: [.swallow], then: .swallow, hook: { node, admin in
            if case .beginEditSettings? = admin.payloadVariant { node.queueFree = 0 }
        })
        let waiting = await eventually { nodeConfigAdminNames(run.faults.sent) == ["set_channel 0 PRIMARY", "begin"] }
        XCTAssertTrue(waiting)
        await run.rig.settle(ms: 150)
        XCTAssertFalse(run.done.value, "set_config lora should be waiting for a slot")
        run.cancel()
        await run.rig.settle(ms: 100)
        // The reboot is written like any write: it waits for a node slot.
        XCTAssertTrue(run.faults.reboots.isEmpty, "the reboot was written without a free slot")
        XCTAssertFalse(run.done.value, "the run ended while the reboot waited for a slot")
        // The node has room again: the reboot, which waited for a slot like any write, goes out.
        run.rig.transport.emit(Fixtures.queueStatus(res: 0, free: 16, meshPacketId: 0))
        let error = await finished(run)
        guard case NodeConfigError.transactionDiscarded(let step, let reason, let reboot)? = error else {
            return XCTFail("\(String(describing: error))")
        }
        XCTAssertEqual(step, "set_config lora")
        XCTAssertEqual(reboot, .neverDelivered)
        XCTAssertTrue(reason.contains("reboot written, answer not awaited: run cancelled"), reason)
        XCTAssertEqual(nodeConfigAdminNames(run.faults.sent), ["set_channel 0 PRIMARY", "begin", "reboot 2"])
        await drive(run.rig, maxMs: 120_000) { false }
        XCTAssertEqual(run.faults.reboots.count, 1, "the reboot was repeated")
        await run.rig.stop()
    }

    /// Between `begin_edit_settings` and the first `set_config`: nothing more of the plan, the
    /// discard reboot once, never repeated (the answer to it is never awaited).
    func testCancelBetweenBeginAndTheFirstSetConfigWritesTheDiscardRebootOnce() async throws {
        let run = await startRun(reboots: [.swallow], then: .swallow, cancelOn: onBegin)
        let error = await finished(run)
        guard case NodeConfigError.transactionDiscarded(let step, let reason, let reboot)? = error else {
            return XCTFail("\(String(describing: error))")
        }
        XCTAssertTrue(["begin_edit_settings", "set_config lora"].contains(step), step)
        XCTAssertEqual(reboot, .neverDelivered)
        XCTAssertTrue(reason.contains("reboot written, answer not awaited: run cancelled"), reason)
        XCTAssertEqual(nodeConfigAdminNames(run.faults.sent), ["set_channel 0 PRIMARY", "begin", "reboot 2"])
        // No repeat, however long the clock runs on.
        await drive(run.rig, maxMs: 120_000) { false }
        XCTAssertEqual(run.faults.reboots.count, 1, "the reboot was repeated")
        XCTAssertEqual(nodeConfigAdminNames(run.faults.sent), ["set_channel 0 PRIMARY", "begin", "reboot 2"])
        await run.rig.stop()
    }

    /// The one reboot a cancel inside the transaction writes also holds the node: until 10 s after its
    /// hand-over, or the next link loss (spec 13.4).
    func testTheCancelOnceRebootHoldsTheNodeForTenSecondsAfterItsHandOver() async throws {
        let run = await startRun(reboots: [.swallow], then: .swallow, cancelOn: onBegin)
        let error = await finished(run)
        guard case NodeConfigError.transactionDiscarded? = error else { return XCTFail("\(String(describing: error))") }
        let writtenAt = try XCTUnwrap(run.faults.reboots.first).atMs
        // The reboot returned between `writtenAt` and one driver step later.
        var refusal = await probe(run.rig)
        XCTAssertEqual(refusal, .nodeRestarting)
        await run.rig.advance(max(0, writtenAt + 9_999 - run.rig.clock.nowMs()))
        refusal = await probe(run.rig)
        XCTAssertEqual(refusal, .nodeRestarting)
        await run.rig.advance(300 + 1)
        refusal = await probe(run.rig)
        XCTAssertNil(refusal)
        let check = try await run.executor.check(crewKey: crewKey, options: options)
        XCTAssertTrue(check.transactionUnconfirmed, "a cancelled discard marks the node")
        await run.rig.stop()
    }

    /// The hold after a cancelled discard counts from the later of the last reboot's hand-over and the
    /// answer to the last delivered one (spec 13.4): reboot 1 was answered, reboot 2 is handed over
    /// 10 s later and unanswered when the cancel comes, so the node stays held until 10 s after reboot 2.
    func testTheHoldCountsFromTheLastHandOverWhenItIsLaterThanTheLastAnswer() async throws {
        let run = await startRun(failAt: 2, reboots: [.answer(restartAfterMs: nil), .swallow], then: .swallow)
        let second = await drive(run.rig) { run.faults.reboots.count == 2 }
        XCTAssertTrue(second)
        let firstAnswer = run.faults.reboots[0].atMs
        let secondWrite = run.faults.reboots[1].atMs
        XCTAssertGreaterThanOrEqual(secondWrite - firstAnswer, 10_000)
        run.cancel()
        let error = await finished(run)
        guard case NodeConfigError.transactionDiscarded(_, let reason, let reboot)? = error else {
            return XCTFail("\(String(describing: error))")
        }
        XCTAssertEqual(reboot, .deliveredNoRestartSeen)
        XCTAssertTrue(reason.contains("cancelled"), reason)
        // 10 s after the answer to reboot 1 is already past; 10 s after reboot 2's hand-over is not.
        var refusal = await probe(run.rig)
        XCTAssertEqual(refusal, .nodeRestarting)
        await run.rig.advance(max(0, secondWrite + 9_999 - run.rig.clock.nowMs()))
        refusal = await probe(run.rig)
        XCTAssertEqual(refusal, .nodeRestarting)
        await run.rig.advance(300 + 1)
        refusal = await probe(run.rig)
        XCTAssertNil(refusal)
        await run.rig.stop()
    }

    /// With the link lost first, no hold remains.
    func testTheCancelOnceRebootsHoldEndsAtTheNextLinkLoss() async throws {
        let run = await startRun(reboots: [.swallow], then: .swallow, cancelOn: onBegin)
        let error = await finished(run)
        guard case NodeConfigError.transactionDiscarded? = error else { return XCTFail("\(String(describing: error))") }
        var refusal = await probe(run.rig)
        XCTAssertEqual(refusal, .nodeRestarting)
        run.rig.transport.simulateDrop(reason: "the restart")
        let ended = await eventually { await self.probe(run.rig) == nil }
        XCTAssertTrue(ended)
        refusal = await probe(run.rig)
        XCTAssertNil(refusal)
        await run.rig.stop()
    }

    /// The same cancel with a node that answers the reboot: delivered when the answer is in the
    /// snapshot as the cancel is handled, otherwise written with the answer not awaited. Either
    /// way the node restarts on its own and the transaction is gone.
    func testCancelInsideTheTransactionWithAnAnsweringNodeWritesTheRebootOnce() async throws {
        let run = await startRun(reboots: [.answer(restartAfterMs: nil)], then: .answer(restartAfterMs: nil), cancelOn: onBegin)
        let error = await finished(run)
        guard case NodeConfigError.transactionDiscarded(_, let reason, let reboot)? = error else {
            return XCTFail("\(String(describing: error))")
        }
        XCTAssertTrue(reason.contains("run cancelled"), reason)
        switch reboot {
        case .deliveredNoRestartSeen: break
        case .neverDelivered: XCTAssertTrue(reason.contains("reboot written, answer not awaited"), reason)
        case .confirmed: XCTFail("confirmed")
        }
        await drive(run.rig, maxMs: 120_000) { false }
        XCTAssertEqual(run.faults.reboots.count, 1, "the reboot was repeated")
        await run.rig.stop()
    }

    /// Cancel after the last `set_config` and before the commit was handed over: the commit is
    /// never written, the discard reboot is.
    func testCancelBeforeTheCommitWasHandedOverDiscardsInsteadOfCommitting() async throws {
        let run = await startRun(reboots: [.swallow], then: .swallow, cancelOn: onTelemetry)
        let error = await finished(run)
        guard case NodeConfigError.transactionDiscarded? = error else { return XCTFail("\(String(describing: error))") }
        let names = nodeConfigAdminNames(run.faults.sent)
        XCTAssertFalse(names.contains("commit"), "\(names)")
        XCTAssertEqual(names.last, "reboot 2", "\(names)")
        XCTAssertEqual(names.filter { $0 == "reboot 2" }.count, 1, "\(names)")
        XCTAssertFalse(run.rig.node.adminReceived.contains { $0.commitEditSettings })
        await run.rig.stop()
    }

    /// The one reboot after a cancel waits for a node slot like any write, but never past the
    /// 90 s of the discard: with no slot it is not written and the report says it was not sent.
    func testCancelInsideTheTransactionWithNoNodeSlotEndsWithTheRebootNotSent() async throws {
        let run = await startRun(reboots: [.swallow], then: .swallow, hook: { node, admin in
            if case .beginEditSettings? = admin.payloadVariant { node.queueFree = 0 }
        })
        let waiting = await eventually { nodeConfigAdminNames(run.faults.sent) == ["set_channel 0 PRIMARY", "begin"] }
        XCTAssertTrue(waiting)
        await run.rig.settle(ms: 150)
        run.cancel()
        await run.rig.settle(ms: 100)
        let cancelledAt = run.rig.clock.nowMs()
        let error = await finished(run)
        guard case NodeConfigError.transactionDiscarded(_, let reason, let reboot)? = error else {
            return XCTFail("\(String(describing: error))")
        }
        XCTAssertEqual(reboot, .neverDelivered)
        XCTAssertTrue(reason.contains("reboot not sent"), reason)
        XCTAssertTrue(reason.contains("run cancelled"), reason)
        XCTAssertTrue(run.faults.reboots.isEmpty, "a reboot was written with no free slot")
        XCTAssertLessThanOrEqual(run.rig.clock.nowMs() - cancelledAt, 90_000 + 250, "the wait went past the discard's 90 s")
        await run.rig.stop()
    }

    /// The reboot cannot be written (the link went down with the cancel): reported as never
    /// delivered, and the reason says the run was cancelled.
    func testCancelInsideTheTransactionWhenTheRebootCannotBeWrittenSaysRunCancelled() async throws {
        let run = await startRun(failAt: 1, fault: .dropLink, cancelOn: onBegin)
        rigNeverComesBack(run.rig)
        let error = await finished(run)
        guard case NodeConfigError.transactionDiscarded(let step, let reason, let reboot)? = error else {
            return XCTFail("\(String(describing: error))")
        }
        XCTAssertEqual(step, "begin_edit_settings")
        XCTAssertEqual(reboot, .neverDelivered)
        XCTAssertTrue(reason.contains("run cancelled"), reason)
        XCTAssertTrue(reason.contains("reboot not sent"), reason)
        XCTAssertFalse(reason.contains("written"), reason)
        XCTAssertTrue(run.faults.reboots.isEmpty)
        await run.rig.stop()
    }

    private func rigNeverComesBack(_ rig: SessionRig) {
        rig.transport.connectError = "out of range"
    }

    // MARK: After the commit was handed over

    /// Cancelled right after the commit was handed over (its answer accepted): nothing more on
    /// the wire, no reboot of ours and no re-read; the run ends cancelled.
    func testCancelAfterTheCommitWasHandedOverChangesNothingOnTheWire() async throws {
        let run = await startRun(cancelOn: onCommit, node: { $0.node.adminReboot = .never })
        let error = await finished(run)
        XCTAssertTrue(error is CancellationError || error is NodeConfigError, "\(String(describing: error))")
        if case NodeConfigError.transactionDiscarded? = error { XCTFail("discarded after the commit: \(String(describing: error))") }
        await run.rig.settle()
        let names = nodeConfigAdminNames(run.faults.sent)
        XCTAssertEqual(names.last, "commit", "\(names)")
        XCTAssertTrue(run.faults.reboots.isEmpty)
        let wire = run.rig.sentToRadio
        XCTAssertEqual(Fixtures.wantConfigIds(in: wire).count, 1, "a re-read was asked after the commit")
        await run.rig.stop()
    }

    /// The commit sits in the transport with its answer lost: the outcome is unknown, so the
    /// report is the commit-unconfirmed one with the cancel as the reason, and no discard reboot
    /// is written for the cancel (spec 13.4 "Cancelling").
    func testCancelWithAnUnknownCommitOutcomeIsUnconfirmedAndWritesNoReboot() async throws {
        let gate = SendGate()
        let run = await startRun(sendGate: gate, failAt: 6, fault: .answerLost, node: { $0.node.adminReboot = .never })
        gate.hold { toRadio in
            guard case .packet(let p)? = toRadio.payloadVariant, case .decoded(let d)? = p.payloadVariant,
                  d.portnum == .adminApp, let admin = try? AdminMessage(serializedBytes: d.payload) else { return false }
            if case .commitEditSettings? = admin.payloadVariant { return true }
            return false
        }
        let held = await eventually { gate.heldCount == 1 }
        XCTAssertTrue(held)
        run.cancel()
        gate.releaseAll()
        let error = await finished(run)
        guard case NodeConfigError.commitUnconfirmed(let reason, let reboot)? = error else {
            return XCTFail("\(String(describing: error))")
        }
        XCTAssertTrue(reason.contains("run cancelled"), reason)
        XCTAssertEqual(reboot, .neverDelivered)
        XCTAssertTrue(run.faults.reboots.isEmpty, "a discard reboot after a commit of unknown outcome")
        // The node may be restarting by itself: held for 10 s after the commit's hand-over (spec 13.4).
        let handedOver = try XCTUnwrap(run.faults.failedAtMs)
        var refusal = await probe(run.rig)
        XCTAssertEqual(refusal, .nodeRestarting)
        await run.rig.advance(max(0, handedOver + 9_999 - run.rig.clock.nowMs()))
        refusal = await probe(run.rig)
        XCTAssertEqual(refusal, .nodeRestarting)
        await run.rig.advance(1_000)
        refusal = await probe(run.rig)
        XCTAssertNil(refusal)
        let check = try await run.executor.check(crewKey: crewKey, options: options)
        XCTAssertTrue(check.transactionUnconfirmed, "marked unconfirmed")
        await run.rig.stop()
    }

    /// Cancelled while the discard that follows an unknown commit is pending: it is abandoned like any
    /// cancelled discard, and a reboot already delivered stays reported as delivered.
    func testCancelWhileTheDiscardOfAnUnknownCommitIsPendingKeepsTheDeliveredRebootState() async throws {
        let run = await startRun(
            failAt: 6, fault: .silent, reboots: [.answer(restartAfterMs: nil)], then: .answer(restartAfterMs: nil))
        let first = await drive(run.rig) { run.faults.reboots.count == 1 }
        XCTAssertTrue(first, "the commit never became unknown")
        await run.rig.settle(ms: 100)
        run.cancel()
        let error = await finished(run)
        guard case NodeConfigError.commitUnconfirmed(let reason, let reboot)? = error else {
            return XCTFail("\(String(describing: error))")
        }
        XCTAssertEqual(reboot, .deliveredNoRestartSeen)
        XCTAssertTrue(reason.contains("run cancelled"), reason)
        XCTAssertEqual(run.faults.reboots.count, 1, "nothing written after the cancel")
        await run.rig.stop()
    }

    /// A cancel after the commit was answered and before the node was seen to restart: the run stops
    /// waiting (no readback), the node is marked unconfirmed and held; its restart clears both.
    func testCancelAfterADeliveredCommitMarksTheNodeUntilItsRestartIsSeen() async throws {
        let run = await startRun(restartMs: 7_000)
        let committed = await eventually { nodeConfigAdminNames(run.faults.sent).last == "commit" }
        XCTAssertTrue(committed)
        await run.rig.settle(ms: 100)
        XCTAssertFalse(run.done.value, "waiting for the node to go down")
        run.cancel()
        let ended = await eventually { run.done.value }
        XCTAssertTrue(ended)
        guard case .failure(let error)? = run.outcome.value else { return XCTFail("\(String(describing: run.outcome.value))") }
        XCTAssertTrue(error is CancellationError, "\(error)")
        XCTAssertTrue(run.faults.reboots.isEmpty, "no reboot for a delivered commit")
        let wants = Fixtures.wantConfigIds(in: run.rig.sentToRadio).count
        XCTAssertEqual(wants, 1, "no readback")
        var refusal = await probe(run.rig)
        XCTAssertEqual(refusal, .nodeRestarting, "the node is about to restart")
        let marked = try await run.executor.check(crewKey: crewKey, options: options)
        XCTAssertTrue(marked.transactionUnconfirmed)
        XCTAssertFalse(marked.isConfigured)

        // The node restarts 7 s after the commit: link loss, then the next handshake.
        let back = await drive(run.rig) { run.rig.transport.connectCount >= 2 }
        XCTAssertTrue(back)
        await run.rig.waitReady()
        let cleared = await eventually {
            let report = try? await run.executor.check(crewKey: self.crewKey, options: self.options)
            return report?.transactionUnconfirmed == false
        }
        XCTAssertTrue(cleared, "the restart clears the mark")
        refusal = await probe(run.rig)
        XCTAssertNil(refusal)
        await run.rig.stop()
    }

    private func probe(_ rig: SessionRig) async -> PacketSendError? {
        await rig.session.sendRefusal(for: OutgoingPacket(payload: Data([1]), to: MeshKit.broadcastNode))
    }

    // MARK: While a discard is pending

    /// A cancel while a discard is pending abandons it like the 90 s limit: no reboot on this
    /// connection or on any later one of the run.
    func testCancelWhileTheDiscardIsPendingWritesNoRebootOnLaterConnections() async throws {
        let run = await startRun(failAt: 2, reboots: [.dropLink], then: .answer(restartAfterMs: 2000))
        let first = await eventually { run.faults.reboots.count == 1 }
        XCTAssertTrue(first)
        run.cancel()
        let error = await finished(run)
        guard case NodeConfigError.transactionDiscarded(let step, let reason, let reboot)? = error else {
            return XCTFail("\(String(describing: error))")
        }
        XCTAssertEqual(step, "set_config lora")
        XCTAssertEqual(reboot, .neverDelivered)
        XCTAssertTrue(reason.contains("cancelled"), reason)
        // The link comes back, and keeps coming back: still no reboot.
        await drive(run.rig, maxMs: 60_000) { false }
        XCTAssertGreaterThanOrEqual(run.rig.transport.connectCount, 2, "the link did not come back")
        XCTAssertEqual(run.faults.reboots.count, 1, "a reboot was written after the cancel")
        await run.rig.stop()
    }

    /// The connect guard treats a cancelled discard as abandoned: handshakes before the cancel
    /// are skipped (the node may hold the open transaction), later ones are checked normally.
    func testConnectGuardChecksNormallyAfterACancelledDiscard() async throws {
        let run = await startRun(
            failAt: 2, reboots: [.dropLink, .swallow], then: .swallow, guarded: true,
            onFail: { node in
                { @Sendable in
                    // Another client adds channel 3 while the discard is pending.
                    var fw = node.firmware
                    fw.channels[3].role = .secondary
                    fw.channels[3].settings.name = "x3"
                    fw.channels[3].settings.psk = Data([0x01])
                    fw.saved?.channels[3] = fw.channels[3]
                    node.firmware = fw
                }
            },
            node: { rig in
                // This crew's node, so the guard has something to check.
                var fw = rig.node.firmware
                fw.channels[0] = Channel()
                NodeConfigStep.apply(
                    NodeConfigChannelWrite(
                        index: 0, role: .primary, name: self.crewKey.channelName, psk: self.crewKey.channelPSK,
                        positionPrecision: 32),
                    to: &fw.channels[0])
                rig.node.firmware = fw
            })
        let events = try XCTUnwrap(run.events)
        let second = await drive(run.rig) { run.faults.reboots.count >= 2 }
        XCTAssertTrue(second, "the second reboot was not written")
        run.cancel()
        let error = await finished(run)
        guard case NodeConfigError.transactionDiscarded(_, let reason, let reboot)? = error else {
            return XCTFail("\(String(describing: error))")
        }
        XCTAssertEqual(reboot, .neverDelivered)
        XCTAssertTrue(reason.contains("cancelled"), reason)
        // The handshake that completed while the discard was pending is skipped.
        await run.rig.settle(ms: 150)
        XCTAssertFalse(nodeConfigAdminNames(run.faults.sent).contains("set_channel 3 DISABLED"))
        XCTAssertFalse(events.items.contains { if case .removed = $0 { true } else { false } })
        // The next handshake is after the abandonment: checked normally.
        run.rig.transport.simulateDrop(reason: "gone")
        _ = await drive(run.rig) { run.rig.node.firmware.channels[3].role == .disabled }
        await sessionWaitFor { events.items.contains { if case .removed = $0 { true } else { false } } }
        XCTAssertEqual(run.faults.reboots.count, 2, "a reboot was written after the cancel")
        await run.executor.stopConnectGuard()
        await run.rig.stop()
    }
}
