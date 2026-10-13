import Foundation
import MeshProto
import XCTest
@testable import MeshKit

/// The restarting period of a node and what hangs on it (spec 13.4 "Node restarting", "An
/// unconfirmed node", "The commit"; 13.5; 13.6 step 1): the Session hold that refuses every packet,
/// a run waiting for it, check-only that never waits, the unconfirmed mark, and the SOS that starts
/// only when the node has restarted. No real node: everything here is UNVERIFIED on hardware.
final class NodeConfigRestartTests: XCTestCase {
    private let crewKey = try! CrewKey(bytes: Data((0..<32).map { UInt8($0) }))
    private var options: NodeConfigOptions { NodeConfigOptions(blePin: 100_000 + 4711) }

    /// The write plan of a crew node: begin, lora, position, bluetooth, telemetry, commit.
    private let failLora = 1
    private let failPosition = 2
    private let commitIndex = 5

    /// A crew node that restarts 2 s after it answers a reboot (and the commit's restart 2 s later too).
    private func makeRig(
        failAt: Int? = nil, fault: MockAdminFaults.Fault = .reject(3), crewNode: Bool = true,
        reboot: MockNode.AdminReboot = .dropLink, sendGate: SendGate? = nil,
        discardTiming: NodeConfigExecutor.DiscardTiming = .spec
    ) async -> (SessionRig, NodeConfigExecutor, MockAdminFaults) {
        let rig = await SessionRig.make(sendGate: sendGate)
        rig.node.emulatesAdmin = true
        rig.node.adminReboot = reboot
        rig.node.adminRebootDelayMs = 2000
        if crewNode {
            var fw = rig.node.firmware
            fw.channels[0] = Channel()
            NodeConfigStep.apply(
                NodeConfigChannelWrite(
                    index: 0, role: .primary, name: crewKey.channelName, psk: crewKey.channelPSK, positionPrecision: 32),
                to: &fw.channels[0])
            rig.node.firmware = fw
        }
        let executor = NodeConfigExecutor(
            session: rig.session, clock: rig.clock, timeouts: .init(), discardTiming: discardTiming)
        let faults = MockAdminFaults(node: rig.node, failAt: failAt, fault: fault)
        faults.install(on: rig.transport, clock: rig.clock)
        return (rig, executor, faults)
    }

    /// An operation running in the background; `drive` moves the manual clock until it ends.
    private final class Running<T: Sendable>: @unchecked Sendable {
        let done = NodeConfigDoneFlag()
        private let lock = NSLock()
        private var stored: Result<T, Error>?
        private var finished: Int64?
        private(set) var task: Task<Void, Never>!

        init(clock: MeshClock, _ body: @escaping @Sendable () async throws -> T) {
            task = Task { [self] in
                let result: Result<T, Error>
                do { result = .success(try await body()) } catch { result = .failure(error) }
                let at = clock.nowMs()
                lock.withLock {
                    stored = result
                    finished = at
                }
                done.value = true
            }
        }

        var result: Result<T, Error>? { lock.lock(); defer { lock.unlock() }; return stored }
        var finishedAtMs: Int64? { lock.lock(); defer { lock.unlock() }; return finished }
        func cancel() { task.cancel() }

        var error: Error? {
            if case .failure(let error)? = result { return error }
            return nil
        }

        var value: T? {
            if case .success(let value)? = result { return value }
            return nil
        }
    }

    private func startApply(_ rig: SessionRig, _ executor: NodeConfigExecutor) -> Running<NodeConfigReport> {
        let (key, options) = (crewKey, options)
        return Running(clock: rig.clock) { try await executor.apply(crewKey: key, options: options) }
    }

    private func startSOS(_ rig: SessionRig, _ executor: NodeConfigExecutor) -> Running<NodeConfigSOSReport> {
        Running(clock: rig.clock) { try await executor.sendSOS("help") }
    }

    @discardableResult
    private func drive(
        _ rig: SessionRig, stepMs: Int64 = 250, maxMs: Int64 = 400_000, until condition: @Sendable () -> Bool
    ) async -> Bool {
        var spent: Int64 = 0
        while !condition() {
            if spent >= maxMs { return false }
            await rig.clock.advance(byMs: stepMs)
            spent += stepMs
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        return true
    }

    private func finish<T: Sendable>(_ run: Running<T>, _ rig: SessionRig, stepMs: Int64 = 250) async {
        let ended = await drive(rig, stepMs: stepMs) { run.done.value }
        XCTAssertTrue(ended, "never finished")
    }

    private func probe(_ rig: SessionRig) async -> PacketSendError? {
        await rig.session.sendRefusal(for: OutgoingPacket(payload: Data([1]), to: MeshKit.broadcastNode))
    }

    private func names(_ faults: MockAdminFaults) -> [String] { nodeConfigAdminNames(faults.sent) }

    private func wire(_ rig: SessionRig) -> [String] {
        rig.sentToRadio.compactMap { toRadio in
            switch toRadio.payloadVariant {
            case .wantConfigID?: return "want"
            case .packet(let p)?:
                guard case .decoded(let d)? = p.payloadVariant, d.portnum == .adminApp,
                      let admin = try? AdminMessage(serializedBytes: d.payload)
                else { return "packet" }
                return nodeConfigAdminNames([admin])[0]
            default: return nil
            }
        }
    }

    private func discardError(_ run: Running<NodeConfigReport>) -> (step: String, reason: String, reboot: NodeConfigRebootState)? {
        guard case NodeConfigError.transactionDiscarded(let step, let reason, let reboot)? = run.error else { return nil }
        return (step, reason, reboot)
    }

    /// Parks callers of `park()` until `open()`; later callers pass at once.
    private final class HookGate: @unchecked Sendable {
        private let lock = NSLock()
        private var isOpen = false
        private var parked: [CheckedContinuation<Void, Never>] = []

        var parkedCount: Int { lock.withLock { parked.count } }

        func park() async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let passes = lock.withLock { () -> Bool in
                    if isOpen { return true }
                    parked.append(continuation)
                    return false
                }
                if passes { continuation.resume() }
            }
        }

        func open() {
            let all = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                isOpen = true
                let all = parked
                parked = []
                return all
            }
            for continuation in all { continuation.resume() }
        }
    }

    /// Another client's channel, saved on the node: the connect check removes it.
    private func addExtraChannel(_ rig: SessionRig) {
        var fw = rig.node.firmware
        fw.channels[3].role = .secondary
        fw.channels[3].settings.name = "x3"
        fw.channels[3].settings.psk = Data([0x01])
        fw.saved?.channels[3] = fw.channels[3]
        rig.node.firmware = fw
    }

    private func isRemoved(_ event: NodeConfigGuardEvent) -> Bool { if case .removed = event { true } else { false } }
    private func isFailed(_ event: NodeConfigGuardEvent) -> Bool { if case .failed = event { true } else { false } }
    private func isNotConfigured(_ event: NodeConfigGuardEvent) -> Bool {
        if case .notConfiguredForCrew = event { true } else { false }
    }

    private func handshakes(_ rig: SessionRig) -> Int {
        rig.events.items.filter { if case .handshakeComplete = $0 { true } else { false } }.count
    }

    // MARK: The hold, from the failure to the new handshake

    func testTheNodeIsHeldFromTheFailureUntilTheDiscardIsConfirmed() async throws {
        let (rig, executor, faults) = await makeRig(failAt: failPosition)
        faults.scriptReboots([.swallow], then: .answer(restartAfterMs: 2000))
        await rig.startAndWaitReady()
        let before = await probe(rig)
        XCTAssertNil(before)
        let run = startApply(rig, executor)
        let first = await eventually { faults.reboots.count == 1 }
        XCTAssertTrue(first)
        // Pending: the first reboot got no answer. Everything but the reboot is refused.
        let during = await probe(rig)
        XCTAssertEqual(during, .nodeRestarting)
        await rig.advance(5_000)
        let text = await sessionThrownError {
            try await rig.session.send(OutgoingPacket(
                portNum: Int(PortNum.textMessageApp.rawValue), payload: Data([1]), to: MeshKit.broadcastNode))
        }
        XCTAssertEqual(text as? PacketSendError, .nodeRestarting)

        await finish(run, rig)
        XCTAssertEqual(discardError(run)?.reboot, .confirmed)
        XCTAssertEqual(faults.reboots.count, 2, "the reboot is exempt from the hold")
        let after = await probe(rig)
        XCTAssertNil(after, "released at the new handshake")
        XCTAssertTrue(rig.node.packetsReceived.filter { $0.decoded.portnum != .adminApp }.isEmpty, "no text reached the node")
    }

    /// The commit's hand-over starts the period; an unknown commit hands over to the discard, which
    /// keeps the hold until its reboot is confirmed.
    func testTheCommitWindowAndTheDiscardAfterAnUnknownCommitHoldTheNode() async throws {
        let (rig, executor, faults) = await makeRig(failAt: commitIndex, fault: .silent)
        faults.scriptReboots([.swallow], then: .answer(restartAfterMs: 2000))
        await rig.startAndWaitReady()
        let run = startApply(rig, executor)
        let handedOver = await eventually { self.names(faults).last == "commit" }
        XCTAssertTrue(handedOver)
        var refusal = await probe(rig)
        XCTAssertEqual(refusal, .nodeRestarting, "from the hand-over of the commit")
        await rig.advance(9_000)
        refusal = await probe(rig)
        XCTAssertEqual(refusal, .nodeRestarting, "inside the 10 s window")
        XCTAssertFalse(run.done.value)

        // 10 s with no answer: unknown, the discard reboot is written and the hold stays.
        let wrote = await drive(rig) { faults.reboots.count == 1 }
        XCTAssertTrue(wrote)
        refusal = await probe(rig)
        XCTAssertEqual(refusal, .nodeRestarting, "the discard is pending")
        await finish(run, rig)
        XCTAssertNil(run.error)
        XCTAssertEqual(run.value?.commitEvidence, .verifiedByRestart)
        refusal = await probe(rig)
        XCTAssertNil(refusal)
    }

    /// A delivered commit: held from its hand-over, through the link loss, and released at the new
    /// handshake (not only when the run ends: the hook runs between the two).
    func testADeliveredCommitHoldsTheNodeUntilItsRestartIsSeen() async throws {
        let (rig, executor, faults) = await makeRig()
        // The commit's restart comes 7 s after its answer, as on the firmware.
        rig.node.adminRebootDelayMs = 7000
        let heldAtRestart = HeldBox()
        await executor.setRestartSeenHook { [session = rig.session] in
            heldAtRestart.value = await session.activeSendHold() != nil
        }
        await rig.startAndWaitReady()
        let run = startApply(rig, executor)
        let handedOver = await eventually { self.names(faults).last == "commit" }
        XCTAssertTrue(handedOver)
        await rig.settle(ms: 100)
        var refusal = await probe(rig)
        XCTAssertEqual(refusal, .nodeRestarting, "answered, the node has not restarted yet")

        // The link goes down at +7 s and has not come back: still held.
        await rig.advance(7_000)
        let down = await eventually { await rig.session.state() != .ready(myNodeNum: rig.ownNum) }
        XCTAssertTrue(down)
        refusal = await probe(rig)
        XCTAssertEqual(refusal, .nodeRestarting, "the link loss alone does not end it")
        XCTAssertFalse(run.done.value)

        await finish(run, rig)
        XCTAssertEqual(run.value?.commitEvidence, .answered)
        XCTAssertEqual(heldAtRestart.value, false, "released when the restart was seen, before the readback")
        refusal = await probe(rig)
        XCTAssertNil(refusal)
    }

    private final class HeldBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Bool?
        var value: Bool? {
            get { lock.lock(); defer { lock.unlock() }; return stored }
            set { lock.lock(); defer { lock.unlock() }; stored = newValue }
        }
    }

    /// The commit was answered, but the link came back to another node: that dump says nothing about
    /// this one. No readback, no success report, no restart seen.
    func testADeliveredCommitFollowedByAnotherNodesHandshakeIsNotARestartSeen() async throws {
        let (rig, executor, faults) = await makeRig()
        rig.node.adminRebootDelayMs = 7000
        let heldAtRestart = HeldBox()
        await executor.setRestartSeenHook { heldAtRestart.value = true }
        await rig.startAndWaitReady()
        let run = startApply(rig, executor)
        let handedOver = await eventually { self.names(faults).last == "commit" }
        XCTAssertTrue(handedOver)
        await rig.settle(ms: 100)
        rig.node.myNodeNum = 0x2222_0002
        await finish(run, rig)
        guard case NodeConfigError.timedOut(let what)? = run.error else {
            return XCTFail("\(String(describing: run.error)) \(String(describing: run.value))")
        }
        XCTAssertEqual(what, "the node did not come back after the reboot")
        XCTAssertNil(heldAtRestart.value, "the restart was never taken as seen")
        XCTAssertGreaterThanOrEqual(rig.transport.connectCount, 2, "the link did come back, to the other node")
        XCTAssertEqual(wire(rig).filter { $0 == "want" }.count, 2, "no readback on the other node's dump")
    }

    // MARK: The delivery engine meanwhile (spec 11 "Node restarting")

    /// A text queued while the node is held is not written and keeps its state with no attempt counted;
    /// it goes out once the hold has ended.
    private func assertAnEngineTextIsHeldBack(failAt: Int, fault: MockAdminFaults.Fault, firstWrite: String) async throws {
        let (rig, executor, faults) = await makeRig(failAt: failAt, fault: fault)
        faults.scriptReboots([.swallow], then: .answer(restartAfterMs: 2000))
        await rig.startAndWaitReady()
        let sender = RefusalCountingSender(rig.session)
        let engine = DeliveryEngine(
            cipher: CrewCipher(crewKey: crewKey), sender: sender, store: InMemoryDeliveryStore(), clock: rig.clock)
        await engine.start()
        let apply = startApply(rig, executor)
        let held = await eventually { self.names(faults).last == firstWrite }
        XCTAssertTrue(held)
        let m = try await engine.send(text: "during the restart")
        let tried = await eventually { sender.queries >= 1 }
        XCTAssertTrue(tried, "\(firstWrite): the engine never asked the session")
        let during = await probe(rig)
        XCTAssertEqual(during, .nodeRestarting, "\(firstWrite): what the engine was told")
        await rig.settle(ms: 150)
        XCTAssertTrue(
            rig.node.packetsReceived.filter { $0.decoded.portnum == .privateApp }.isEmpty, "\(firstWrite): written to a held node")
        let record = await engine.message(msgId: m.msgId)
        XCTAssertEqual(record?.state, .queued)
        XCTAssertEqual(record?.attempts, 0, "no attempt counted")

        await finish(apply, rig)
        XCTAssertNil(apply.error, "\(String(describing: apply.error))")
        let after = await probe(rig)
        XCTAssertNil(after)
        let went = await drive(rig, stepMs: 1_000, maxMs: 60_000) {
            rig.node.packetsReceived.contains { $0.decoded.portnum == .privateApp }
        }
        XCTAssertTrue(went, "\(firstWrite): the text never went out after the hold")
        await engine.stop()
    }

    func testAnEngineTextDuringTheCommitWindowAndTheDiscardAfterItIsNotWritten() async throws {
        try await assertAnEngineTextIsHeldBack(failAt: commitIndex, fault: .silent, firstWrite: "commit")
    }

    func testAnEngineTextDuringADiscardIsNotWrittenAndGoesOutAfterTheConfirmation() async throws {
        // The failure is the refused position write; the discard reboot then waits for its answer.
        let (rig, executor, faults) = await makeRig(failAt: failPosition)
        faults.scriptReboots([.swallow], then: .answer(restartAfterMs: 2000))
        await rig.startAndWaitReady()
        let sender = RefusalCountingSender(rig.session)
        let engine = DeliveryEngine(
            cipher: CrewCipher(crewKey: crewKey), sender: sender, store: InMemoryDeliveryStore(), clock: rig.clock)
        await engine.start()
        let apply = startApply(rig, executor)
        let pending = await eventually { faults.reboots.count == 1 }
        XCTAssertTrue(pending)
        let m = try await engine.send(text: "during the discard")
        let tried = await eventually { sender.queries >= 1 }
        XCTAssertTrue(tried, "the engine never asked the session")
        let during = await probe(rig)
        XCTAssertEqual(during, .nodeRestarting, "what the engine was told")
        await rig.settle(ms: 150)
        XCTAssertTrue(rig.node.packetsReceived.filter { $0.decoded.portnum == .privateApp }.isEmpty)
        let record = await engine.message(msgId: m.msgId)
        XCTAssertEqual(record?.state, .queued)
        XCTAssertEqual(record?.attempts, 0)
        await finish(apply, rig)
        XCTAssertEqual(discardError(apply)?.reboot, .confirmed)
        let went = await drive(rig, stepMs: 1_000, maxMs: 60_000) {
            rig.node.packetsReceived.contains { $0.decoded.portnum == .privateApp }
        }
        XCTAssertTrue(went)
        await engine.stop()
    }

    // MARK: After a discard that was not confirmed

    /// An abandoned discard holds the node until the later of that moment and 10 s after the answer
    /// to the last delivered reboot (here the limit is cut to 85 s, so the answer at +80 s decides).
    func testAnAbandonedDiscardHoldsTheNodeUntilTenSecondsAfterTheLastAnswer() async throws {
        let timing = NodeConfigExecutor.DiscardTiming(answerWaitMs: 10_000, repeatSpacingMs: 10_000, deadlineMs: 85_000)
        let (rig, executor, faults) = await makeRig(failAt: failPosition, discardTiming: timing)
        faults.scriptReboots([], then: .answer(restartAfterMs: nil))
        await rig.startAndWaitReady()
        let run = startApply(rig, executor)
        await finish(run, rig)
        XCTAssertEqual(discardError(run)?.reboot, .deliveredNoRestartSeen)
        let lastAnswer = try XCTUnwrap(faults.reboots.last).atMs
        let heldUntil = lastAnswer + 10_000
        let end = try XCTUnwrap(run.finishedAtMs)
        XCTAssertLessThan(end, heldUntil, "abandoned before the 10 s are up")

        var refusal = await probe(rig)
        XCTAssertEqual(refusal, .nodeRestarting)
        await rig.advance(heldUntil - 1 - rig.clock.nowMs())
        refusal = await probe(rig)
        XCTAssertEqual(refusal, .nodeRestarting, "1 ms before")
        await rig.advance(1)
        refusal = await probe(rig)
        XCTAssertNil(refusal)
    }

    /// With no answer to any reboot, 10 s after the last hand-over.
    func testAnAbandonedDiscardWithNoAnswerHoldsTheNodeUntilTenSecondsAfterTheLastHandOver() async throws {
        let timing = NodeConfigExecutor.DiscardTiming(answerWaitMs: 10_000, repeatSpacingMs: 10_000, deadlineMs: 85_000)
        let (rig, executor, faults) = await makeRig(failAt: failPosition, discardTiming: timing)
        faults.scriptReboots([], then: .swallow)
        await rig.startAndWaitReady()
        let run = startApply(rig, executor)
        await finish(run, rig)
        XCTAssertEqual(discardError(run)?.reboot, .neverDelivered)
        let heldUntil = try XCTUnwrap(faults.reboots.last).atMs + 10_000
        var refusal = await probe(rig)
        XCTAssertEqual(refusal, .nodeRestarting)
        await rig.advance(heldUntil - 1 - rig.clock.nowMs())
        refusal = await probe(rig)
        XCTAssertEqual(refusal, .nodeRestarting)
        await rig.advance(1)
        refusal = await probe(rig)
        XCTAssertNil(refusal)
    }

    func testTheHoldOfAnAbandonedDiscardEndsAtTheNextLinkLoss() async throws {
        let timing = NodeConfigExecutor.DiscardTiming(answerWaitMs: 10_000, repeatSpacingMs: 10_000, deadlineMs: 85_000)
        let (rig, executor, faults) = await makeRig(failAt: failPosition, discardTiming: timing)
        faults.scriptReboots([], then: .answer(restartAfterMs: nil))
        await rig.startAndWaitReady()
        let run = startApply(rig, executor)
        await finish(run, rig)
        var refusal = await probe(rig)
        XCTAssertEqual(refusal, .nodeRestarting)
        rig.transport.simulateDrop(reason: "the restart")
        let ended = await eventually { await self.probe(rig) == nil }
        XCTAssertTrue(ended, "ended before the 10 s")
        refusal = await probe(rig)
        XCTAssertNil(refusal)
    }

    /// An unanswered commit is unknown from the moment 10 000 ms are up; a QueueStatus that comes
    /// later is ignored (spec 13.4): the discard reboot goes out all the same and the commit is
    /// known only by the confirmed restart.
    func testALateCommitAnswerIsIgnoredOnceTheOutcomeIsUnknown() async throws {
        let (rig, executor, faults) = await makeRig(failAt: commitIndex, fault: .silent)
        faults.scriptReboots([.swallow], then: .answer(restartAfterMs: 2000))
        await rig.startAndWaitReady()
        let run = startApply(rig, executor)
        let handedOver = await eventually { self.names(faults).last == "commit" }
        XCTAssertTrue(handedOver)
        let commitId = try XCTUnwrap(faults.failedPacketId)
        let wrote = await drive(rig) { faults.reboots.count == 1 }
        XCTAssertTrue(wrote, "unknown after 10 s: the discard reboot is written")
        rig.transport.emit(Fixtures.queueStatus(res: 0, meshPacketId: commitId))
        await rig.settle(ms: 100)
        await finish(run, rig)
        XCTAssertNil(run.error)
        XCTAssertEqual(run.value?.commitEvidence, .verifiedByRestart, "not .answered")
        XCTAssertEqual(faults.reboots.count, 2, "the late answer did not cancel the repeat")
    }

    // MARK: SOS (spec 13.6 step 1)

    /// Requested while a discard is pending: nothing is written until the discard is confirmed, then
    /// the SOS runs.
    func testSOSRequestedDuringAPendingDiscardWaitsForItsConfirmation() async throws {
        let (rig, executor, faults) = await makeRig(failAt: failLora)
        faults.scriptReboots([.swallow], then: .answer(restartAfterMs: 2000))
        await rig.startAndWaitReady()
        let apply = startApply(rig, executor)
        let first = await eventually { faults.reboots.count == 1 }
        XCTAssertTrue(first)
        let sos = startSOS(rig, executor)
        await rig.settle(ms: 100)
        XCTAssertFalse(sos.done.value)
        XCTAssertFalse(nodeConfigAdminNames(rig.node.adminReceived).contains { $0.hasPrefix("set_channel 1") })
        XCTAssertTrue(rig.node.packetsReceived.filter { $0.decoded.portnum == .textMessageApp }.isEmpty)

        await finish(sos, rig)
        XCTAssertEqual(discardError(apply)?.reboot, .confirmed)
        XCTAssertEqual(sos.value, NodeConfigSOSReport(sent: true, channelRemoved: true, failures: []))
        let admin = nodeConfigAdminNames(rig.node.adminReceived)
        let lastReboot = try XCTUnwrap(admin.lastIndex(of: "reboot 2"))
        let add = try XCTUnwrap(admin.firstIndex(of: "set_channel 1 SECONDARY"))
        XCTAssertLessThan(lastReboot, add, "the SOS started after the discard: \(admin)")
    }

    /// The discard was abandoned: the SOS runs once the hold has ended, on a dump it re-reads first
    /// (the node may have restarted meanwhile), and the mark does not block it.
    func testSOSAfterAnAbandonedDiscardReReadsTheDumpFirst() async throws {
        let (rig, executor, faults) = await makeRig(failAt: failLora)
        faults.scriptReboots([], then: .swallow)
        await rig.startAndWaitReady()
        let apply = startApply(rig, executor)
        let first = await eventually { faults.reboots.count == 1 }
        XCTAssertTrue(first)
        let sos = startSOS(rig, executor)
        await rig.settle(ms: 100)
        XCTAssertFalse(sos.done.value)
        await finish(sos, rig)
        XCTAssertEqual(discardError(apply)?.reboot, .neverDelivered)
        XCTAssertEqual(sos.value, NodeConfigSOSReport(sent: true, channelRemoved: true, failures: []))
        let sequence = wire(rig)
        let lastReboot = try XCTUnwrap(sequence.lastIndex(of: "reboot 2"))
        XCTAssertEqual(sequence[lastReboot + 1], "want", "re-read first: \(sequence)")
        XCTAssertEqual(sequence[lastReboot + 2], "set_channel 1 SECONDARY", "\(sequence)")
        let check = try await executor.check(crewKey: crewKey, options: options)
        XCTAssertTrue(check.transactionUnconfirmed, "the SOS does not clear the mark")
    }

    /// A waiting SOS is cancellable: nothing is written, and the line (the waiters) stays right.
    func testASOSWaitingBehindARunCanBeCancelledAndTheLineStaysIntact() async throws {
        let (rig, executor, faults) = await makeRig(failAt: failLora)
        faults.scriptReboots([.swallow], then: .answer(restartAfterMs: 2000))
        await rig.startAndWaitReady()
        let apply = startApply(rig, executor)
        let first = await eventually { faults.reboots.count == 1 }
        XCTAssertTrue(first)
        let sos1 = startSOS(rig, executor)
        let removal = Running(clock: rig.clock) { [crewKey] in try await executor.removeExtraChannels(crewKey: crewKey) }
        await rig.settle(ms: 100)
        sos1.cancel()
        let ended = await eventually { sos1.done.value }
        XCTAssertTrue(ended, "a cancelled waiter returns without the clock moving")
        XCTAssertTrue(sos1.error is CancellationError, "\(String(describing: sos1.error))")
        XCTAssertFalse(apply.done.value)
        XCTAssertFalse(nodeConfigAdminNames(rig.node.adminReceived).contains { $0.hasPrefix("set_channel 1") })

        // The run goes on, the next one in line gets its turn, and a later SOS still works.
        await finish(removal, rig)
        XCTAssertNil(removal.error, "\(String(describing: removal.error))")
        XCTAssertEqual(discardError(apply)?.reboot, .confirmed)
        let again = startSOS(rig, executor)
        await finish(again, rig)
        XCTAssertEqual(again.value?.sent, true)
        XCTAssertEqual(
            nodeConfigAdminNames(rig.node.adminReceived).filter { $0 == "set_channel 1 SECONDARY" }.count, 1,
            "only the SOS that was not cancelled wrote")
    }

    /// A cancel while the SOS waits for a timed hold: nothing written; without it the SOS runs when
    /// the hold has ended.
    func testASOSWaitsForATimedHoldAndCanBeCancelledThere() async throws {
        let timing = NodeConfigExecutor.DiscardTiming(answerWaitMs: 10_000, repeatSpacingMs: 10_000, deadlineMs: 85_000)
        let (rig, executor, faults) = await makeRig(failAt: failPosition, discardTiming: timing)
        faults.scriptReboots([], then: .answer(restartAfterMs: nil))
        await rig.startAndWaitReady()
        let apply = startApply(rig, executor)
        await finish(apply, rig)
        XCTAssertEqual(discardError(apply)?.reboot, .deliveredNoRestartSeen)
        let heldUntil = try XCTUnwrap(faults.reboots.last).atMs + 10_000
        let admin = nodeConfigAdminNames(rig.node.adminReceived).count

        let cancelled = startSOS(rig, executor)
        await rig.settle(ms: 100)
        XCTAssertFalse(cancelled.done.value, "waiting for the hold")
        cancelled.cancel()
        let ended = await eventually { cancelled.done.value }
        XCTAssertTrue(ended)
        XCTAssertTrue(cancelled.error is CancellationError, "\(String(describing: cancelled.error))")
        XCTAssertEqual(nodeConfigAdminNames(rig.node.adminReceived).count, admin, "nothing written")

        let sos = startSOS(rig, executor)
        await rig.settle(ms: 100)
        XCTAssertFalse(sos.done.value)
        await rig.advance(heldUntil - rig.clock.nowMs() - 1)
        await rig.settle(ms: 50)
        XCTAssertFalse(sos.done.value, "1 ms before the end of the hold")
        await finish(sos, rig)
        XCTAssertEqual(sos.value?.sent, true)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(sos.finishedAtMs), heldUntil)
    }

    // MARK: Check-only never waits

    /// While a transaction is open check-only reports `transactionPending` at once, without
    /// comparing (the dump would show unsaved values) and without waiting for the run.
    func testCheckOnlyDuringAnOpenTransactionReturnsPendingAtOnce() async throws {
        let gate = SendGate()
        let (rig, executor, _) = await makeRig(sendGate: gate)
        await rig.startAndWaitReady()
        gate.hold { toRadio in
            guard case .packet(let p)? = toRadio.payloadVariant, case .decoded(let d)? = p.payloadVariant,
                  d.portnum == .adminApp, let admin = try? AdminMessage(serializedBytes: d.payload),
                  case .setConfig(let config)? = admin.payloadVariant, case .lora? = config.payloadVariant else { return false }
            return true
        }
        let apply = startApply(rig, executor)
        let held = await eventually { gate.heldCount == 1 }
        XCTAssertTrue(held, "the run is inside the transaction")
        let nonces = rig.node.wantConfigNonces.count
        let (key, options) = (crewKey, options)
        let checking = Running(clock: rig.clock) { try await executor.check(crewKey: key, options: options) }
        let returned = await eventually { checking.done.value }
        XCTAssertTrue(returned, "check-only waited for the run")
        let report = try XCTUnwrap(checking.value)
        XCTAssertTrue(report.transactionPending)
        XCTAssertTrue(report.checkOnly)
        XCTAssertEqual(rig.node.wantConfigNonces.count, nonces, "no re-read while the transaction is open (N45)")
        XCTAssertFalse(report.isConfigured)
        XCTAssertEqual(report.differs, [], "nothing was compared")
        XCTAssertFalse(apply.done.value, "it did not wait for the run, nor end it")
        let writtenByCheck = nodeConfigAdminNames(rig.node.adminReceived)
        XCTAssertEqual(writtenByCheck, ["begin"])

        gate.releaseAll()
        await finish(apply, rig)
        XCTAssertEqual(apply.value?.remaining, [])
        let after = try await executor.check(crewKey: crewKey, options: options)
        XCTAssertFalse(after.transactionPending)
        XCTAssertTrue(after.isConfigured)
    }

    /// The restarting period is part of the open transaction: a pending discard included.
    func testCheckOnlyDuringAPendingDiscardReturnsPendingAtOnce() async throws {
        let (rig, executor, faults) = await makeRig(failAt: failLora)
        faults.scriptReboots([], then: .swallow)
        await rig.startAndWaitReady()
        let apply = startApply(rig, executor)
        let first = await eventually { faults.reboots.count == 1 }
        XCTAssertTrue(first)
        let (key, options) = (crewKey, options)
        let checking = Running(clock: rig.clock) { try await executor.check(crewKey: key, options: options) }
        let returned = await eventually { checking.done.value }
        XCTAssertTrue(returned, "check-only waited for the run")
        let report = try XCTUnwrap(checking.value)
        XCTAssertTrue(report.transactionPending)
        XCTAssertFalse(report.isConfigured)
        XCTAssertFalse(apply.done.value)
        await finish(apply, rig)
        // Then the node is marked, which check-only reports as well, again without comparing.
        let marked = try await executor.check(crewKey: crewKey, options: options)
        XCTAssertFalse(marked.transactionPending)
        XCTAssertTrue(marked.transactionUnconfirmed)
        XCTAssertFalse(marked.isConfigured)
        XCTAssertEqual(marked.differs, [])
    }

    // MARK: The unconfirmed mark

    /// A marked node: the next apply starts with a discard reboot as a new run, waits for it, then
    /// reads the dump and configures. The confirmation clears the mark.
    func testApplyOnAMarkedNodeStartsWithARebootAndTheConfirmationClearsTheMark() async throws {
        let (rig, executor, faults) = await makeRig(failAt: failLora)
        faults.scriptReboots([], then: .swallow)
        await rig.startAndWaitReady()
        let first = startApply(rig, executor)
        await finish(first, rig)
        XCTAssertEqual(discardError(first)?.reboot, .neverDelivered)
        let marked = try await executor.check(crewKey: crewKey, options: options)
        XCTAssertTrue(marked.transactionUnconfirmed)
        let sentSoFar = faults.sent.count

        // The node answers and restarts now.
        faults.failAt = nil
        faults.scriptReboots([], then: .answer(restartAfterMs: 2000))
        let second = startApply(rig, executor)
        await finish(second, rig)
        XCTAssertNil(second.error, "\(String(describing: second.error))")
        XCTAssertEqual(second.value?.remaining, [])
        let admin = Array(nodeConfigAdminNames(Array(faults.sent.dropFirst(sentSoFar))))
        XCTAssertEqual(admin.first, "reboot 2", "the new run starts with the discard reboot: \(admin)")
        XCTAssertEqual(Array(admin.dropFirst().prefix(2)), ["begin", "config lora"], "\(admin)")
        let after = try await executor.check(crewKey: crewKey, options: options)
        XCTAssertFalse(after.transactionUnconfirmed)
        XCTAssertTrue(after.isConfigured)
    }

    /// The reboot of the new run is not confirmed: it fails as a discard of the "previous transaction",
    /// naming the reboot's state, with nothing else written, and the node stays marked.
    func testApplyOnAMarkedNodeWritesNothingElseWhenTheRebootIsNotConfirmed() async throws {
        let (rig, executor, faults) = await makeRig(failAt: failLora)
        faults.scriptReboots([], then: .swallow)
        await rig.startAndWaitReady()
        let first = startApply(rig, executor)
        await finish(first, rig)
        XCTAssertEqual(discardError(first)?.reboot, .neverDelivered)
        let sentSoFar = faults.sent.count

        faults.failAt = nil
        faults.scriptReboots([], then: .answer(restartAfterMs: nil))
        let second = startApply(rig, executor)
        await finish(second, rig)
        let error = try XCTUnwrap(discardError(second))
        XCTAssertEqual(error.step, "previous transaction")
        XCTAssertEqual(error.reboot, .deliveredNoRestartSeen)
        let admin = nodeConfigAdminNames(Array(faults.sent.dropFirst(sentSoFar)))
        XCTAssertFalse(admin.isEmpty)
        XCTAssertEqual(Set(admin), ["reboot 2"], "nothing but the reboot: \(admin)")
        let check = try await executor.check(crewKey: crewKey, options: options)
        XCTAssertTrue(check.transactionUnconfirmed)
    }

    /// SOS and the 13.5 removal are not blocked by the mark (the hold has ended by then).
    func testSOSAndTheRemovalAreNotBlockedByTheMark() async throws {
        let (rig, executor, faults) = await makeRig(failAt: failLora)
        faults.scriptReboots([], then: .swallow)
        await rig.startAndWaitReady()
        let first = startApply(rig, executor)
        await finish(first, rig)
        let marked = try await executor.check(crewKey: crewKey, options: options)
        XCTAssertTrue(marked.transactionUnconfirmed)

        let sos = startSOS(rig, executor)
        await finish(sos, rig)
        XCTAssertEqual(sos.value?.sent, true)
        var fw = rig.node.firmware
        fw.channels[3].role = .secondary
        fw.channels[3].settings.name = "x3"
        fw.channels[3].settings.psk = Data([0x01])
        rig.node.firmware = fw
        rig.emit(rig.node.restart(.inPlace))
        await rig.settle(ms: 100)
        await rig.waitReady()
        let removal = Running(clock: rig.clock) { [crewKey] in try await executor.removeExtraChannels(crewKey: crewKey) }
        await finish(removal, rig)
        XCTAssertEqual(removal.value?.written, ["set_channel 3 DISABLED"])
        XCTAssertEqual(removal.value?.transactionUnconfirmed, true)
        XCTAssertEqual(removal.value?.isConfigured, false, "never configured for a marked node")
        let nothingToRemove = Running(clock: rig.clock) { [crewKey] in try await executor.removeExtraChannels(crewKey: crewKey) }
        await finish(nothingToRemove, rig)
        XCTAssertEqual(nothingToRemove.value?.transactionUnconfirmed, true)
        XCTAssertEqual(nothingToRemove.value?.isConfigured, false)
        let still = try await executor.check(crewKey: crewKey, options: options)
        XCTAssertTrue(still.transactionUnconfirmed, "neither clears the mark")
    }

    // MARK: The connect check goes first (spec 13.6 step 1)

    /// The section 13.5 check on the handshake that confirmed the discard runs before an SOS that was
    /// waiting for it: an extra channel another client added meanwhile is removed first, and the SOS
    /// is not refused for it.
    func testTheConnectCheckRunsBeforeAnSOSThatWaitedForTheDiscard() async throws {
        let (rig, executor, faults) = await makeRig(failAt: failPosition)
        faults.scriptReboots([.swallow], then: .answer(restartAfterMs: 2000))
        faults.onFail { [node = rig.node] in
            // Another client adds a channel while our link is down; it is saved.
            var fw = node.firmware
            fw.channels[3].role = .secondary
            fw.channels[3].settings.name = "x3"
            fw.channels[3].settings.psk = Data([0x01])
            fw.saved?.channels[3] = fw.channels[3]
            node.firmware = fw
        }
        // The guard's loop is slow to see the confirming handshake: only the discard waiting for it
        // (before it hands the turn on) puts the check ahead of the SOS.
        await executor.setGuardLoopHook { for _ in 0..<100 { await Task.yield() } }
        let events = SessionCollector(await executor.startConnectGuard(crewKey: crewKey))
        await rig.startAndWaitReady()
        let apply = startApply(rig, executor)
        let pending = await eventually { faults.reboots.count == 1 }
        XCTAssertTrue(pending)
        let sos = startSOS(rig, executor)
        await rig.settle(ms: 100)
        XCTAssertFalse(sos.done.value)

        await finish(sos, rig)
        XCTAssertEqual(discardError(apply)?.reboot, .confirmed)
        XCTAssertNil(sos.error, "\(String(describing: sos.error))")
        XCTAssertEqual(sos.value?.sent, true)
        let admin = nodeConfigAdminNames(rig.node.adminReceived)
        let removal = try XCTUnwrap(admin.firstIndex(of: "set_channel 3 DISABLED"), "\(admin)")
        let add = try XCTUnwrap(admin.firstIndex(of: "set_channel 1 SECONDARY"))
        XCTAssertLessThan(removal, add, "the check went first: \(admin)")
        XCTAssertTrue(events.items.contains { if case .removed = $0 { true } else { false } })
        await executor.stopConnectGuard()
    }

    /// A guard check cancelled while it waits (the guard was restarted) is not a failure to tell the
    /// new stream about.
    func testARestartedGuardsCancelledCheckYieldsNoFailure() async throws {
        let gate = SendGate()
        let (rig, executor, _) = await makeRig(sendGate: gate)
        await rig.startAndWaitReady()
        gate.hold { toRadio in
            guard case .packet(let p)? = toRadio.payloadVariant, case .decoded(let d)? = p.payloadVariant,
                  d.portnum == .adminApp, let admin = try? AdminMessage(serializedBytes: d.payload),
                  case .setConfig(let config)? = admin.payloadVariant, case .lora? = config.payloadVariant else { return false }
            return true
        }
        let apply = startApply(rig, executor)
        let held = await eventually { gate.heldCount == 1 }
        XCTAssertTrue(held)
        // The first guard's check on the ready session queues behind the apply, then the guard is restarted.
        let first = SessionCollector(await executor.startConnectGuard(crewKey: crewKey))
        await rig.settle(ms: 100)
        let second = SessionCollector(await executor.startConnectGuard(crewKey: crewKey))
        await rig.settle(ms: 100)
        gate.releaseAll()
        await finish(apply, rig)
        XCTAssertNil(apply.error)
        await rig.settle(ms: 150)
        XCTAssertFalse(second.items.contains { if case .failed = $0 { true } else { false } }, "\(second.items)")
        XCTAssertFalse(first.items.contains { if case .failed = $0 { true } else { false } }, "\(first.items)")
        // No ticket is left behind: the line still moves.
        let removal = Running(clock: rig.clock) { [crewKey] in try await executor.removeExtraChannels(crewKey: crewKey) }
        await finish(removal, rig)
        XCTAssertNil(removal.error, "\(String(describing: removal.error))")
        await executor.stopConnectGuard()
    }

    /// Checks queued as a chain: only the last task is cancelled when the guard is stopped, so the
    /// earlier ones must drop out on their own (a removal after the stop is not the guard's to write),
    /// and every dropped check gives its ticket back.
    private func queueTwoChecks(
        _ rig: SessionRig, _ executor: NodeConfigExecutor, _ gate: HookGate
    ) async -> SessionCollector<NodeConfigGuardEvent> {
        addExtraChannel(rig)
        await executor.setGuardCheckHook { await gate.park() }
        let first = SessionCollector(await executor.startConnectGuard(crewKey: crewKey))
        await rig.startAndWaitReady()
        // A second handshake, from a restart of the node in place: its check is chained behind the first.
        rig.emit(rig.node.restart(.inPlace))
        let second = await eventually { self.handshakes(rig) >= 2 }
        XCTAssertTrue(second)
        await rig.settle(ms: 100)
        return first
    }

    func testAStoppedGuardsQueuedChecksNeitherWriteNorReport() async throws {
        let (rig, executor, _) = await makeRig()
        let gate = HookGate()
        let first = await queueTwoChecks(rig, executor, gate)
        XCTAssertEqual(gate.parkedCount, 1, "the first check waits, the second behind it")
        await executor.stopConnectGuard()
        gate.open()
        await rig.settle(ms: 150)
        XCTAssertFalse(nodeConfigAdminNames(rig.node.adminReceived).contains("set_channel 3 DISABLED"))
        XCTAssertEqual(first.items.count, 0, "\(first.items)")
        // Nothing leaked: the line moves, and the channel is still there for an explicit removal.
        let removal = Running(clock: rig.clock) { [crewKey] in try await executor.removeExtraChannels(crewKey: crewKey) }
        await finish(removal, rig)
        XCTAssertEqual(removal.value?.written, ["set_channel 3 DISABLED"], "\(String(describing: removal.error))")
    }

    /// The restarted guard acts for another crew here, so a removal on this crew's node can only be an
    /// old check's, and an old check's report would land in the new stream.
    func testARestartedGuardsOldChecksNeverReachItsStream() async throws {
        let (rig, executor, _) = await makeRig()
        let gate = HookGate()
        let first = await queueTwoChecks(rig, executor, gate)
        let otherCrew = try CrewKey(bytes: Data((0..<32).map { UInt8(100 + $0) }))
        let second = SessionCollector(await executor.startConnectGuard(crewKey: otherCrew))
        gate.open()
        await rig.settle(ms: 150)
        XCTAssertFalse(nodeConfigAdminNames(rig.node.adminReceived).contains("set_channel 3 DISABLED"))
        XCTAssertEqual(first.items.count, 0, "\(first.items)")
        XCTAssertFalse(second.items.contains(where: isRemoved), "\(second.items)")
        XCTAssertTrue(second.items.contains(where: isNotConfigured), "its own check ran: \(second.items)")
        let removal = Running(clock: rig.clock) { [crewKey] in try await executor.removeExtraChannels(crewKey: crewKey) }
        await finish(removal, rig)
        XCTAssertEqual(removal.value?.written, ["set_channel 3 DISABLED"], "\(String(describing: removal.error))")
        await executor.stopConnectGuard()
    }

    /// The connect check of a handshake that ended a restarting period goes first even when the guard's
    /// loop has not counted that handshake yet and the link was back before the SOS looked at it.
    func testACheckIsQueuedBeforeAnSOSWhoseHoldEndedAtALinkLossAndTheLinkIsBackAtOnce() async throws {
        let timing = NodeConfigExecutor.DiscardTiming(answerWaitMs: 10_000, repeatSpacingMs: 10_000, deadlineMs: 85_000)
        let (rig, executor, faults) = await makeRig(failAt: failPosition, discardTiming: timing)
        faults.scriptReboots([], then: .answer(restartAfterMs: nil))
        let events = SessionCollector(await executor.startConnectGuard(crewKey: crewKey))
        await rig.startAndWaitReady()
        let apply = startApply(rig, executor)
        await finish(apply, rig)
        XCTAssertEqual(discardError(apply)?.reboot, .deliveredNoRestartSeen)
        addExtraChannel(rig)  // another client's, while the node was away

        // The SOS is slow to notice the hold is gone, and the guard slow to count the new handshake.
        let gate = HookGate()
        await executor.setHoldEndedHook { await gate.park() }
        await executor.setGuardLoopHook {
            await gate.park()
            for _ in 0..<100 { await Task.yield() }
        }
        let sos = startSOS(rig, executor)
        await rig.settle(ms: 100)
        XCTAssertFalse(sos.done.value, "waiting for the hold")
        let before = handshakes(rig)
        rig.transport.simulateDrop(reason: "the restart")
        let atHook = await eventually { gate.parkedCount >= 1 }
        XCTAssertTrue(atHook)
        let back = await drive(rig, maxMs: 60_000) { self.handshakes(rig) > before }
        XCTAssertTrue(back)
        gate.open()

        await finish(sos, rig)
        XCTAssertNil(sos.error, "\(String(describing: sos.error))")
        XCTAssertEqual(sos.value?.sent, true)
        let admin = nodeConfigAdminNames(rig.node.adminReceived)
        let removal = try XCTUnwrap(admin.firstIndex(of: "set_channel 3 DISABLED"), "\(admin)")
        let add = try XCTUnwrap(admin.firstIndex(of: "set_channel 1 SECONDARY"))
        XCTAssertLessThan(removal, add, "the check went first: \(admin)")
        XCTAssertTrue(events.items.contains(where: isRemoved))
        await executor.stopConnectGuard()
    }

    /// A check for a handshake of an abandoned discard is skipped at once. It does not wait for the
    /// restarting period (nor for a link that never comes back, 90 s, to fail with nothing to say), and
    /// the turn goes on to the next run.
    func testASkippedGuardCheckDoesNotWaitForTheRestartHold() async throws {
        let (rig, executor, faults) = await makeRig(failAt: failPosition)
        faults.scriptReboots([.dropLink, .dropLink], then: .answer(restartAfterMs: nil))
        let events = SessionCollector(await executor.startConnectGuard(crewKey: crewKey))
        await rig.startAndWaitReady()
        let apply = startApply(rig, executor)
        await finish(apply, rig, stepMs: 500)
        XCTAssertEqual(discardError(apply)?.reboot, .deliveredNoRestartSeen)
        XCTAssertGreaterThanOrEqual(rig.transport.connectCount, 3, "handshakes while the discard was pending")
        let held = await rig.session.activeSendHold()
        XCTAssertNotNil(held, "the restarting period is still on")

        // The link drops and never returns.
        rig.transport.connectError = "out of range"
        rig.transport.simulateDrop(reason: "gone")
        let down = await eventually { await rig.session.state() != .ready(myNodeNum: rig.ownNum) }
        XCTAssertTrue(down)
        let check = Running(clock: rig.clock) { [crewKey, options] in try await executor.check(crewKey: crewKey, options: options) }
        let promptly = await drive(rig, maxMs: 5_000) { check.done.value }
        XCTAssertTrue(promptly, "the turn was free")
        XCTAssertEqual(check.error as? NodeConfigError, .notReady)
        await drive(rig, stepMs: 1_000, maxMs: 100_000) { false }
        XCTAssertFalse(events.items.contains(where: isFailed), "\(events.items)")
        await executor.stopConnectGuard()
    }

    /// After the restart of a delivered commit was seen, the readback is of this node: the link may have
    /// come back to another one by then.
    func testTheReadbackAfterACommitRestartFailsWhenTheLinkIsOnAnotherNode() async throws {
        let (rig, executor, _) = await makeRig()
        rig.node.adminRebootDelayMs = 7000
        await executor.setRestartSeenHook { [rig] in
            rig.node.myNodeNum = 0x2222_0002
            rig.transport.simulateDrop(reason: "gone")
            for _ in 0..<400 {
                if case .ready(let node) = await rig.session.state(), node == 0x2222_0002 { return }
                await rig.clock.advance(byMs: 250)
                try? await Task.sleep(nanoseconds: 1_000_000)
            }
        }
        await rig.startAndWaitReady()
        let run = startApply(rig, executor)
        await finish(run, rig)
        XCTAssertEqual(run.error as? NodeConfigError, .notReady, "\(String(describing: run.value))")
    }

    // MARK: A hold that ended at a link loss

    /// The hold of an abandoned discard ended at the link loss: the SOS that waited for it then waits
    /// for the next completed handshake with the node, instead of failing at once.
    func testASOSWaitingForAHoldThatEndsAtALinkLossWaitsForTheNextHandshake() async throws {
        let timing = NodeConfigExecutor.DiscardTiming(answerWaitMs: 10_000, repeatSpacingMs: 10_000, deadlineMs: 85_000)
        let (rig, executor, faults) = await makeRig(failAt: failPosition, discardTiming: timing)
        faults.scriptReboots([], then: .answer(restartAfterMs: nil))
        let events = SessionCollector(await executor.startConnectGuard(crewKey: crewKey))
        await rig.startAndWaitReady()
        let apply = startApply(rig, executor)
        await finish(apply, rig)
        XCTAssertEqual(discardError(apply)?.reboot, .deliveredNoRestartSeen)
        addExtraChannel(rig)  // another client's, while the node was away
        let sos = startSOS(rig, executor)
        await rig.settle(ms: 100)
        XCTAssertFalse(sos.done.value, "waiting for the hold")
        rig.transport.simulateDrop(reason: "the restart")
        await finish(sos, rig)
        XCTAssertNil(sos.error, "\(String(describing: sos.error))")
        XCTAssertEqual(sos.value, NodeConfigSOSReport(sent: true, channelRemoved: true, failures: []))
        XCTAssertGreaterThanOrEqual(rig.transport.connectCount, 2)
        // The check of the new handshake went first, so the SOS was not refused for the channel.
        let admin = nodeConfigAdminNames(rig.node.adminReceived)
        let removal = try XCTUnwrap(admin.firstIndex(of: "set_channel 3 DISABLED"), "\(admin)")
        let add = try XCTUnwrap(admin.firstIndex(of: "set_channel 1 SECONDARY"))
        XCTAssertLessThan(removal, add, "\(admin)")
        XCTAssertTrue(events.items.contains(where: isRemoved))
        await executor.stopConnectGuard()
    }

    /// No handshake with the node within 90 s: the run fails as `notReady` does.
    func testASOSWaitingForTheNextHandshakeFailsNotReadyAfterNinetySeconds() async throws {
        let timing = NodeConfigExecutor.DiscardTiming(answerWaitMs: 10_000, repeatSpacingMs: 10_000, deadlineMs: 85_000)
        let (rig, executor, faults) = await makeRig(failAt: failPosition, discardTiming: timing)
        faults.scriptReboots([], then: .answer(restartAfterMs: nil))
        await rig.startAndWaitReady()
        let apply = startApply(rig, executor)
        await finish(apply, rig)
        let before = nodeConfigAdminNames(rig.node.adminReceived).count
        let sos = startSOS(rig, executor)
        await rig.settle(ms: 100)
        rig.transport.connectError = "out of range"
        rig.transport.simulateDrop(reason: "the restart")
        let dropped = await eventually { await rig.session.activeSendHold() == nil }
        XCTAssertTrue(dropped)
        let dropAt = rig.clock.nowMs()
        await finish(sos, rig)
        XCTAssertEqual(sos.error as? NodeConfigError, .notReady)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(sos.finishedAtMs) - dropAt, 90_000)
        XCTAssertLessThan(try XCTUnwrap(sos.finishedAtMs) - dropAt, 90_000 + 1_000)
        XCTAssertEqual(nodeConfigAdminNames(rig.node.adminReceived).count, before, "nothing written")
    }

    // MARK: A refused commit and a cancel

    private final class IdBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: UInt32?
        var value: UInt32? {
            get { lock.lock(); defer { lock.unlock() }; return stored }
            set { lock.lock(); defer { lock.unlock() }; stored = newValue }
        }
    }

    /// A commit the node refused is a failure in its own right: the cancel that is already pending when
    /// the client sees the refusal does not stop its one discard reboot (spec 13.4 "Cancelling"). The
    /// refusal and the cancel are both there before the executor resumes: the answer is injected while
    /// the commit sits in the transport.
    func testACancelledRunStillWritesTheDiscardRebootForARefusedCommit() async throws {
        let gate = SendGate()
        let (rig, executor, faults) = await makeRig(failAt: commitIndex, fault: .silent, sendGate: gate)
        faults.scriptReboots([], then: .answer(restartAfterMs: nil))
        await rig.startAndWaitReady()
        let id = IdBox()
        gate.hold { toRadio in
            guard case .packet(let p)? = toRadio.payloadVariant, case .decoded(let d)? = p.payloadVariant,
                  d.portnum == .adminApp, let admin = try? AdminMessage(serializedBytes: d.payload),
                  case .commitEditSettings? = admin.payloadVariant else { return false }
            id.value = p.id
            return true
        }
        let apply = startApply(rig, executor)
        let held = await eventually { gate.heldCount == 1 }
        XCTAssertTrue(held)
        let commitId = try XCTUnwrap(id.value)
        rig.transport.emit(Fixtures.queueStatus(res: 3, meshPacketId: commitId))
        let seen = await rig.senderEvents.waitForOutcome(commitId, .rejectedByNode(code: 3))
        XCTAssertTrue(seen)
        await rig.settle(ms: 100)  // the executor's watcher has it too
        apply.cancel()
        gate.releaseAll()

        await finish(apply, rig)
        let error = try XCTUnwrap(discardError(apply), "\(String(describing: apply.error))")
        XCTAssertEqual(error.step, "commit_edit_settings")
        XCTAssertTrue(error.reason.contains("refused by the node (3)"), error.reason)
        XCTAssertTrue(error.reason.contains("run cancelled"), error.reason)
        XCTAssertEqual(names(faults).filter { $0 == "reboot 2" }.count, 1, "one reboot, written even though cancelled")
        _ = await drive(rig, maxMs: 120_000) { false }
        XCTAssertEqual(faults.reboots.count, 1, "never repeated")
    }

    // MARK: check-only does not read a marked node's dump

    /// A check-only that waited behind the discard run must not count the stale dump as read: the SOS
    /// after it re-reads first.
    func testACheckOnlyBehindAnAbandonedDiscardLeavesTheStaleDumpForTheSOSToReRead() async throws {
        let gate = SendGate()
        let (rig, executor, faults) = await makeRig(failAt: 2, crewNode: false, sendGate: gate)  // set_channel 0, begin, lora
        faults.scriptReboots([], then: .swallow)
        await rig.startAndWaitReady()
        gate.hold { toRadio in
            guard case .packet(let p)? = toRadio.payloadVariant, case .decoded(let d)? = p.payloadVariant,
                  d.portnum == .adminApp, let admin = try? AdminMessage(serializedBytes: d.payload),
                  case .setChannel? = admin.payloadVariant else { return false }
            return true
        }
        let apply = startApply(rig, executor)
        let held = await eventually { gate.heldCount == 1 }
        XCTAssertTrue(held, "the run is still before the transaction")
        let (key, options) = (crewKey, options)
        let checking = Running(clock: rig.clock) { try await executor.check(crewKey: key, options: options) }
        await rig.settle(ms: 100)
        XCTAssertFalse(checking.done.value, "queued behind the run")
        let sos = startSOS(rig, executor)
        await rig.settle(ms: 100)
        gate.releaseAll()

        await finish(sos, rig)
        XCTAssertEqual(discardError(apply)?.reboot, .neverDelivered)
        XCTAssertEqual(checking.value?.transactionUnconfirmed, true)
        XCTAssertEqual(checking.value?.differs, [], "nothing was compared")
        XCTAssertEqual(sos.value?.sent, true)
        let sequence = wire(rig)
        let lastReboot = try XCTUnwrap(sequence.lastIndex(of: "reboot 2"))
        XCTAssertEqual(sequence[lastReboot + 1], "want", "re-read first: \(sequence)")
        XCTAssertEqual(sequence[lastReboot + 2], "set_channel 1 SECONDARY", "\(sequence)")
    }

    // MARK: The report

    func testAReportWithATransactionFlagIsNeverConfigured() {
        XCTAssertTrue(NodeConfigReport().isConfigured)
        XCTAssertFalse(NodeConfigReport(transactionPending: true).isConfigured)
        XCTAssertFalse(NodeConfigReport(transactionUnconfirmed: true).isConfigured)
        XCTAssertFalse(NodeConfigReport(remaining: ["lora.channel_num"]).isConfigured)
    }

    func testAReportStoredBeforeTheCommitFieldsStillDecodes() throws {
        let old = """
        {"layout":"crew-only","differs":["lora.channel_num"],"written":[],"remaining":["lora.channel_num"],\
        "checkOnly":true,"developmentKeepNodePin":false}
        """
        let report = try JSONDecoder().decode(NodeConfigReport.self, from: Data(old.utf8))
        XCTAssertEqual(report.differs, ["lora.channel_num"])
        XCTAssertNil(report.commitEvidence)
        XCTAssertFalse(report.transactionPending)
        XCTAssertFalse(report.transactionUnconfirmed)

        let full = NodeConfigReport(commitEvidence: .verifiedByRestart, transactionPending: true, transactionUnconfirmed: true)
        let decoded = try JSONDecoder().decode(NodeConfigReport.self, from: JSONEncoder().encode(full))
        XCTAssertEqual(decoded, full)
    }
}
