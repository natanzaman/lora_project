import Foundation
import MeshProto
import XCTest
@testable import MeshKit

/// N45: check-only reads the node afresh (one `want_config`, no reboot) before it compares, so a
/// change made on the node itself shows without a reconnect.
final class NodeConfigCheckRereadTests: XCTestCase {
    private let crewKey = try! CrewKey(bytes: Data((0..<32).map { UInt8($0) }))
    private var options: NodeConfigOptions { NodeConfigOptions(blePin: 100_000 + 4711) }

    private func makeRig(extras: [Int] = []) async -> (SessionRig, NodeConfigExecutor) {
        let rig = await SessionRig.make()
        rig.node.emulatesAdmin = true
        var fw = rig.node.firmware
        fw.channels[0] = Channel()
        NodeConfigStep.apply(
            NodeConfigChannelWrite(
                index: 0, role: .primary, name: crewKey.channelName, psk: crewKey.channelPSK, positionPrecision: 32),
            to: &fw.channels[0])
        rig.node.firmware = fw
        return (rig, NodeConfigExecutor(session: rig.session, clock: rig.clock))
    }

    private func setGps(_ rig: SessionRig, _ mode: Config.PositionConfig.GpsMode) {
        var fw = rig.node.firmware
        fw.position.gpsMode = mode
        rig.node.firmware = fw
    }

    func testACheckSeesAChangeMadeOnTheNodeAfterTheHandshake() async throws {
        let (rig, executor) = await makeRig()
        setGps(rig, .enabled)
        await rig.startAndWaitReady()
        let first = try await executor.check(crewKey: crewKey, options: options)
        XCTAssertFalse(first.differs.contains("position.gps_mode"))
        setGps(rig, .disabled)  // a triple press on the node
        let second = try await executor.check(crewKey: crewKey, options: options)
        XCTAssertTrue(second.differs.contains("position.gps_mode"))
        setGps(rig, .enabled)
        let third = try await executor.check(crewKey: crewKey, options: options)
        XCTAssertFalse(third.differs.contains("position.gps_mode"))
    }

    func testACheckSendsExactlyOneWantConfigAndNoPacket() async throws {
        let (rig, executor) = await makeRig()
        await rig.startAndWaitReady()
        let nonces = rig.node.wantConfigNonces.count
        let sent = rig.sentToRadio.count
        _ = try await executor.check(crewKey: crewKey, options: options)
        XCTAssertEqual(rig.node.wantConfigNonces.count, nonces + 1)
        XCTAssertEqual(rig.sentToRadio.count, sent + 1)
        XCTAssertTrue(rig.node.adminReceived.isEmpty)
        XCTAssertTrue(rig.node.packetsReceived.isEmpty)
    }

    /// Builds a state production does not reach (a timed hold always comes with a mark).
    func testARestartHoldIsNotEndedByTheCheck() async throws {
        let (rig, executor) = await makeRig()
        await rig.startAndWaitReady()
        await rig.session.holdSends(node: Fixtures.ownNodeNum, untilMs: rig.clock.nowMs() + 60_000)
        let nonces = rig.node.wantConfigNonces.count
        let report = try await executor.check(crewKey: crewKey, options: options)
        XCTAssertFalse(report.differs.isEmpty, "the last dump is compared")
        XCTAssertEqual(rig.node.wantConfigNonces.count, nonces, "a re-read would end the timed hold")
        let hold = await rig.session.activeSendHold()
        XCTAssertNotNil(hold)
    }

    /// Spec 13.4: an incomplete dump is re-read once before the check fails (one lost BLE frame).
    func testALossyFreshDumpIsReReadOnceAndThenCompared() async throws {
        let gate = SendGate()
        let rig = await SessionRig.make(sendGate: gate)
        rig.node.emulatesAdmin = true
        var fw = rig.node.firmware
        NodeConfigStep.apply(
            NodeConfigChannelWrite(
                index: 0, role: .primary, name: crewKey.channelName, psk: crewKey.channelPSK, positionPrecision: 32),
            to: &fw.channels[0])
        rig.node.firmware = fw
        let executor = NodeConfigExecutor(session: rig.session, clock: rig.clock)
        await rig.startAndWaitReady()
        let nonces = rig.node.wantConfigNonces.count
        let lossy = rig.node.dumpLosingChannel(1)
        rig.node.configure { $0.scriptedHandshake = lossy }
        // The first want_config (the fresh read) goes through and gets the lossy dump; the second
        // (the re-read) is parked until the node serves a complete one.
        let seen = ManualCounter()
        gate.hold { toRadio in
            guard case .wantConfigID? = toRadio.payloadVariant else { return false }
            return seen.next() > 1
        }
        let task = Task { [crewKey, options] in try await executor.check(crewKey: crewKey, options: options) }
        await sessionWaitFor { gate.heldCount == 1 }
        XCTAssertEqual(rig.node.wantConfigNonces.count, nonces + 1)
        rig.node.configure { $0.scriptedHandshake = nil }
        gate.releaseAll()
        let report = try await task.value
        XCTAssertTrue(report.checkOnly)
        XCTAssertEqual(rig.node.wantConfigNonces.count, nonces + 2)
    }

    func testTwoIncompleteFreshDumpsFailTheCheck() async throws {
        let (rig, executor) = await makeRig()
        await rig.startAndWaitReady()
        let nonces = rig.node.wantConfigNonces.count
        let lossy = rig.node.dumpLosingChannel(1)
        rig.node.configure { $0.scriptedHandshake = lossy }
        let error = await sessionThrownError {
            _ = try await nodeConfigDriving(rig) { [crewKey, options] in
                try await executor.check(crewKey: crewKey, options: options)
            }
        }
        XCTAssertEqual(error as? NodeConfigError, .incompleteConfig)
        XCTAssertEqual(rig.node.wantConfigNonces.count, nonces + 2)
        XCTAssertTrue(rig.node.adminReceived.isEmpty)
    }

    /// Defensive branch (production does not reach a hold here): an incomplete last dump fails
    /// without a re-read, which would end the hold.
    func testAnIncompleteDumpUnderARestartHoldFailsWithoutReReading() async throws {
        let (rig, executor) = await makeRig()
        let lossy = rig.node.dumpLosingChannel(1)
        rig.node.configure { $0.scriptedHandshake = lossy }
        await rig.startAndWaitReady()
        await rig.session.holdSends(node: Fixtures.ownNodeNum, untilMs: rig.clock.nowMs() + 60_000)
        let nonces = rig.node.wantConfigNonces.count
        let error = await sessionThrownError { _ = try await executor.check(crewKey: self.crewKey, options: self.options) }
        XCTAssertEqual(error as? NodeConfigError, .incompleteConfig)
        XCTAssertEqual(rig.node.wantConfigNonces.count, nonces)
        let hold = await rig.session.activeSendHold()
        XCTAssertNotNil(hold)
    }

    /// The link comes back to another node during the re-read: its dump is not reported.
    func testACheckFailsWhenTheReReadReachesAnotherNode() async throws {
        let (rig, executor) = await makeRig()
        await rig.startAndWaitReady()
        rig.node.configure { $0.myNodeNum = Fixtures.friendNodeNum }
        let error = await sessionThrownError { _ = try await executor.check(crewKey: self.crewKey, options: self.options) }
        XCTAssertEqual(error as? NodeConfigError, .notReady)
    }

    func testACheckThrowsWhenTheReReadTimesOut() async throws {
        let (rig, executor) = await makeRig()
        await rig.startAndWaitReady()
        rig.node.configure { $0.neverComplete = true }
        let error = await sessionThrownError {
            try await nodeConfigDriving(rig) { [crewKey, options] in
                try await executor.check(crewKey: crewKey, options: options)
            }
        }
        guard case .timedOut? = error as? NodeConfigError else { return XCTFail("\(String(describing: error))") }
    }

    // MARK: N48: the turn is not handed on while the session still re-reads

    private func makeGatedRig(
        timeouts: NodeConfigExecutor.Timeouts = .init()
    ) async -> (SessionRig, NodeConfigExecutor, SendGate) {
        let gate = SendGate()
        let rig = await SessionRig.make(sendGate: gate)
        rig.node.emulatesAdmin = true
        var fw = rig.node.firmware
        fw.channels[0] = Channel()
        NodeConfigStep.apply(
            NodeConfigChannelWrite(
                index: 0, role: .primary, name: crewKey.channelName, psk: crewKey.channelPSK, positionPrecision: 32),
            to: &fw.channels[0])
        rig.node.firmware = fw
        return (rig, NodeConfigExecutor(session: rig.session, clock: rig.clock, timeouts: timeouts), gate)
    }

    /// Parks the check's `want_config`: the session reads `.handshaking` until `releaseAll`.
    private func parkReRead(_ rig: SessionRig, _ gate: SendGate) async {
        gate.hold { toRadio in
            if case .wantConfigID? = toRadio.payloadVariant { return true } else { return false }
        }
    }

    func testACheckGivesUpAfterCheckRefreshMsNotRefreshMs() async throws {
        let (rig, slow, _) = await makeGatedRig(timeouts: .init(refreshMs: 60_000, checkRefreshMs: 2_000))
        await rig.startAndWaitReady()
        rig.node.configure { $0.neverComplete = true }
        let start = rig.clock.nowMs()
        let error = await sessionThrownError {
            try await nodeConfigDriving(rig) { [crewKey, options] in
                try await slow.check(crewKey: crewKey, options: options)
            }
        }
        guard case .timedOut? = error as? NodeConfigError else { return XCTFail("\(String(describing: error))") }
        XCTAssertLessThan(rig.clock.nowMs() - start, 10_000, "refreshMs (60 s) was used for the check")
    }

    func testASOSQueuedBehindACancelledCheckWaitsForTheHandshake() async throws {
        let (rig, executor, gate) = await makeGatedRig()
        await rig.startAndWaitReady()
        await parkReRead(rig, gate)
        let check = Task { [crewKey, options] in try await executor.check(crewKey: crewKey, options: options) }
        await sessionWaitFor { gate.heldCount == 1 }
        let sos = Task { try await executor.sendSOS("help") }
        await rig.settle()
        check.cancel()
        await rig.settle()
        let early = await rig.session.state()
        XCTAssertEqual(early, .handshaking)
        XCTAssertEqual(rig.node.adminReceived.count, 0, "the SOS must wait")
        gate.releaseAll()
        let report = try await nodeConfigDriving(rig) { try await sos.value }
        XCTAssertTrue(report.sent, "\(report)")
        let checkResult = await check.result
        XCTAssertThrowsError(try checkResult.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
    }

    func testASOSQueuedBehindACheckWhoseReReadTimedOutSeesReady() async throws {
        let (rig, executor, _) = await makeGatedRig(timeouts: .init(refreshMs: 60_000, checkRefreshMs: 2_000))
        await rig.startAndWaitReady()
        let before = rig.node.wantConfigNonces.count
        rig.node.configure { $0.neverComplete = true }  // the dump stalls before its last frame
        let check = Task { [crewKey, options] in try await executor.check(crewKey: crewKey, options: options) }
        await sessionWaitFor { rig.node.wantConfigNonces.count == before + 1 }
        let sos = Task { try await executor.sendSOS("help") }
        await rig.settle()
        await rig.advance(2_000)  // the check's re-read gives up
        await rig.settle()
        let early = await rig.session.state()
        XCTAssertEqual(early, .handshaking)
        let flag = NodeConfigDoneFlag()
        Task { _ = await check.result; flag.value = true }
        await rig.settle()
        XCTAssertFalse(flag.value, "the check handed the turn on mid-handshake")
        XCTAssertEqual(rig.node.adminReceived.count, 0, "the SOS must wait for the handshake")
        rig.node.configure { $0.neverComplete = false }
        rig.emit([.fromRadio(Fixtures.configComplete(nonce: try XCTUnwrap(rig.node.wantConfigNonces.last)))])
        let report = try await nodeConfigDriving(rig) { try await sos.value }
        XCTAssertTrue(report.sent, "\(report)")
        let checkResult = await check.result
        XCTAssertThrowsError(try checkResult.get()) { error in
            guard case .timedOut? = error as? NodeConfigError else { return XCTFail("\(error)") }
        }
    }

    /// The link goes down while the check waits for the handshake to end: the wait ends at once,
    /// with no clock advance (the exit is `!linkUp`).
    func testALinkThatWentDownDuringTheReReadAddsNoWait() async throws {
        let (rig, executor, _) = await makeGatedRig(timeouts: .init(refreshMs: 60_000, checkRefreshMs: 2_000))
        await rig.startAndWaitReady()
        let before = rig.node.wantConfigNonces.count
        rig.node.configure { $0.neverComplete = true }
        let check = Task { [crewKey, options] in try await executor.check(crewKey: crewKey, options: options) }
        await sessionWaitFor { rig.node.wantConfigNonces.count == before + 1 }
        await rig.settle()
        check.cancel()  // the re-read wait ends; the settle wait starts while handshaking
        await rig.settle()
        let flag = NodeConfigDoneFlag()
        Task { _ = await check.result; flag.value = true }
        await rig.settle()
        XCTAssertFalse(flag.value, "the check must still be waiting for the handshake")
        await rig.stop()
        let result = await check.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
    }

    /// A cancelled check's re-read zeroes the guard's own-re-read count: the handshake that ends it
    /// is then checked like a connect (nothing is lost for the node's extra channel).
    func testACancelledChecksLateHandshakeIsStillCheckedByTheGuard() async throws {
        let (rig, executor, gate) = await makeGatedRig()
        await rig.startAndWaitReady()
        let events = SessionCollector(await executor.startConnectGuard(crewKey: crewKey))
        try await Task.sleep(nanoseconds: 100_000_000)
        var fw = rig.node.firmware
        fw.channels[4].role = .secondary
        fw.channels[4].settings.name = "x4"
        fw.channels[4].settings.psk = Data([0x01])
        rig.node.firmware = fw
        await parkReRead(rig, gate)
        let check = Task { [crewKey, options] in try await executor.check(crewKey: crewKey, options: options) }
        await sessionWaitFor { gate.heldCount == 1 }
        check.cancel()
        await rig.settle()
        gate.releaseAll()
        _ = await check.result
        await sessionWaitFor { events.items.count >= 1 }
        guard case .removed(let removed)? = events.items.first else { return XCTFail("\(events.items)") }
        XCTAssertEqual(removed.differs, ["channel[4].role"])
        await executor.stopConnectGuard()
    }

    /// The guard sees the check's re-read as the executor's own: it neither runs a second removal
    /// for it, nor loses the check for the restart that follows.
    func testTheConnectGuardIgnoresTheChecksReReadButStillChecksARestart() async throws {
        let (rig, executor) = await makeRig()
        await rig.startAndWaitReady()
        let events = SessionCollector(await executor.startConnectGuard(crewKey: crewKey))
        try await Task.sleep(nanoseconds: 100_000_000)  // the guard's own check at start: nothing to remove
        var fw = rig.node.firmware
        fw.channels[4].role = .secondary
        fw.channels[4].settings.name = "x4"
        fw.channels[4].settings.psk = Data([0x01])
        rig.node.firmware = fw
        let report = try await executor.check(crewKey: crewKey, options: options)
        XCTAssertTrue(report.differs.contains("channel[4].role"))
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(events.items.isEmpty, "\(events.items)")
        XCTAssertTrue(rig.node.adminReceived.isEmpty, "the check's re-read was not a connect")
        rig.emit(rig.node.restart(.inPlace))
        await sessionWaitFor { events.items.count >= 1 }
        guard case .removed(let removed)? = events.items.first else { return XCTFail("\(events.items)") }
        XCTAssertEqual(removed.differs, ["channel[4].role"])
        await executor.stopConnectGuard()
    }
}

private final class ManualCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func next() -> Int { lock.withLock { n += 1; return n } }
}
