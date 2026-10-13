import Foundation
import MeshProto
import XCTest
@testable import MeshKit

/// `NodeConfigExecutor` against `MockNode`'s firmware model (`MockFirmware`).
/// No real node: everything here is UNVERIFIED on hardware.
final class NodeConfigExecutorTests: XCTestCase {
    private let crewKey = try! CrewKey(bytes: Data((0..<32).map { UInt8($0) }))
    private let otherCrewKey = try! CrewKey(bytes: Data((0..<32).map { UInt8(0xFF - $0) }))
    private let pin = 100_000 + 4711
    private var options: NodeConfigOptions { NodeConfigOptions(blePin: pin) }

    private func makeRig(_ configure: (MockNode) -> Void = { _ in }) async -> (SessionRig, NodeConfigExecutor) {
        let rig = await SessionRig.make()
        rig.node.emulatesAdmin = true
        configure(rig.node)
        let executor = NodeConfigExecutor(session: rig.session, clock: rig.clock)
        return (rig, executor)
    }

    private func driving<T: Sendable>(
        _ rig: SessionRig, stepMs: Int64 = 250, _ body: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await nodeConfigDriving(rig, stepMs: stepMs, body)
    }

    private func adminVariants(_ node: MockNode) -> [String] { nodeConfigAdminNames(node.adminReceived) }

    /// The node's channel 0 is `key`'s crew channel, plus SECONDARY channels at `extras`.
    private static func crewNode(_ node: MockNode, key: CrewKey, extras: [Int] = []) {
        var fw = node.firmware
        fw.channels[0] = Channel()
        NodeConfigStep.apply(
            NodeConfigChannelWrite(index: 0, role: .primary, name: key.channelName, psk: key.channelPSK, positionPrecision: 32),
            to: &fw.channels[0])
        for i in extras {
            fw.channels[i].role = .secondary
            fw.channels[i].settings.name = "x\(i)"
            fw.channels[i].settings.psk = Data([0x01])
        }
        node.firmware = fw
    }

    /// The firmware restarts 2 s after it takes a discard reboot and the link drops (spec 13.4);
    /// the restart is what confirms the reboot.
    private static func restartsAfterTwoSeconds(_ node: MockNode) {
        node.adminReboot = .dropLink
        node.adminRebootDelayMs = 2000
    }

    // MARK: apply

    func testFactoryNodeIsConfiguredChannelsFirstAndReadsBackClean() async throws {
        let (rig, executor) = await makeRig()
        await rig.startAndWaitReady()
        let report = try await driving(rig) { [crewKey, options] in
            try await executor.apply(crewKey: crewKey, options: options)
        }
        XCTAssertEqual(report.differs, [
            "channel[0].name", "channel[0].psk", "channel[0].position_precision", "lora.channel_num",
            "position.position_broadcast_secs", "position.broadcast_smart_minimum_distance", "bluetooth.fixed_pin",
            "telemetry.environment_screen_enabled", "telemetry.device_telemetry_enabled",
            "telemetry.device_update_interval",
        ])
        XCTAssertEqual(report.written, [
            "set_channel 0", "begin_edit_settings", "set_config lora", "set_config position", "set_config bluetooth",
            "set_module_config telemetry", "commit_edit_settings",
        ])
        XCTAssertEqual(report.remaining, [])
        XCTAssertTrue(report.isConfigured)
        XCTAssertFalse(report.developmentKeepNodePin)
        XCTAssertEqual(adminVariants(rig.node), [
            "set_channel 0 PRIMARY", "begin", "config lora", "config position", "config bluetooth",
            "module telemetry", "commit",
        ])
        let fw = rig.node.firmware
        XCTAssertEqual(fw.channels[0].settings.name, crewKey.channelName)
        XCTAssertEqual(fw.channels[0].settings.psk, crewKey.channelPSK)
        XCTAssertEqual(fw.position.positionBroadcastSecs, 120, "the boot check must not have raised it")
        XCTAssertEqual(fw.lora.channelNum, 20)
        XCTAssertEqual(fw.bluetooth.fixedPin, UInt32(pin))
        XCTAssertTrue(fw.telemetry.deviceTelemetryEnabled)
        XCTAssertEqual(fw.telemetry.deviceUpdateInterval, 1800)
        XCTAssertNil(fw.saved, "committed")
        // Writes replace whole messages: what the plan does not name survives.
        XCTAssertEqual(fw.lora.txPower, 30)
        XCTAssertEqual(fw.device.nodeInfoBroadcastSecs, 10800)
        // set_config/set_channel are admin packets to our own node on channel 0, no ack.
        for p in rig.node.packetsReceived where p.decoded.portnum == .adminApp {
            XCTAssertEqual(p.to, rig.ownNum)
            XCTAssertEqual(p.channel, 0)
            XCTAssertFalse(p.wantAck)
            XCTAssertFalse(p.decoded.wantResponse)
            XCTAssertNotEqual(p.id, 0)
        }
    }

    /// P3-18 Part 4: a node set up before the broadcast interval went from 600 s to 120 s differs
    /// in exactly that one setting, and apply fixes it with one position write in one transaction.
    func testNodeConfiguredWithTheOldSixHundredSecondPlanGetsOnlyThePositionSection() async throws {
        let (first, firstExecutor) = await makeRig()
        await first.startAndWaitReady()
        _ = try await driving(first) { [crewKey, options] in try await firstExecutor.apply(crewKey: crewKey, options: options) }
        var oldFirmware = first.node.firmware
        XCTAssertEqual(oldFirmware.position.positionBroadcastSecs, 120)
        oldFirmware.position.positionBroadcastSecs = 600

        let (rig, executor) = await makeRig { $0.firmware = oldFirmware }
        await rig.startAndWaitReady()
        let check = try await executor.check(crewKey: crewKey, options: options)
        XCTAssertEqual(check.differs, ["position.position_broadcast_secs"])
        XCTAssertEqual(rig.node.adminReceived.count, 0, "check writes nothing")

        let report = try await driving(rig) { [crewKey, options] in try await executor.apply(crewKey: crewKey, options: options) }
        XCTAssertEqual(report.differs, ["position.position_broadcast_secs"])
        XCTAssertEqual(report.written, ["begin_edit_settings", "set_config position", "commit_edit_settings"])
        XCTAssertEqual(report.remaining, [])
        XCTAssertEqual(adminVariants(rig.node), ["begin", "config position", "commit"])
        XCTAssertEqual(rig.node.firmware.position.positionBroadcastSecs, 120)
        XCTAssertNil(rig.node.firmware.saved, "committed")
    }

    func testSecondApplyWritesNothing() async throws {
        let (rig, executor) = await makeRig()
        await rig.startAndWaitReady()
        _ = try await driving(rig) { [crewKey, options] in try await executor.apply(crewKey: crewKey, options: options) }
        let count = rig.node.adminReceived.count
        let report = try await driving(rig) { [crewKey, options] in try await executor.apply(crewKey: crewKey, options: options) }
        XCTAssertEqual(report, NodeConfigReport())
        XCTAssertEqual(rig.node.adminReceived.count, count)
    }

    /// Regression for the order rule: channels written after the commit would let the
    /// firmware's boot check turn 120 s into 3600 s.
    func testWritingChannelsAfterTheCommitWouldBeCoerced() {
        var fw = MockFirmware.factory()
        var position = fw.position
        position.positionBroadcastSecs = 120
        var config = Config()
        config.position = position
        var admin = AdminMessage()
        admin.setConfig = config
        XCTAssertEqual(fw.apply(admin), .reboot)
        fw.boot()
        XCTAssertEqual(fw.position.positionBroadcastSecs, 3600)
    }

    func testCoercedIntervalShowsUpInTheReadback() async throws {
        let (rig, executor) = await makeRig()
        await rig.startAndWaitReady()
        _ = try await driving(rig) { [crewKey, options] in try await executor.apply(crewKey: crewKey, options: options) }
        // Something sets the public channel back; the next boot coerces.
        var fw = rig.node.firmware
        fw.channels[0] = MockFirmware.factory().channels[0]
        fw.boot()
        rig.node.firmware = fw
        rig.emit(rig.node.restart(.inPlace))
        try await Task.sleep(nanoseconds: 50_000_000)
        await rig.waitReady()
        let report = try await executor.check(crewKey: crewKey, options: options)
        XCTAssertTrue(report.differs.contains("position.position_broadcast_secs"))
        XCTAssertTrue(report.checkOnly)
    }

    func testCheckOnlyWritesNothing() async throws {
        let (rig, executor) = await makeRig()
        await rig.startAndWaitReady()
        let before = rig.sentToRadio.count
        let nonces = rig.node.wantConfigNonces.count
        let report = try await executor.check(crewKey: crewKey, options: options)
        XCTAssertTrue(report.checkOnly)
        XCTAssertEqual(report.remaining, report.differs)
        XCTAssertFalse(report.differs.isEmpty)
        XCTAssertEqual(report.written, [])
        // Only the re-read (N45): one want_config, nothing else.
        XCTAssertEqual(rig.sentToRadio.count, before + 1)
        XCTAssertEqual(rig.node.wantConfigNonces.count, nonces + 1)
        XCTAssertEqual(rig.node.adminReceived.count, 0)
    }

    func testExtraChannelsAreRemovedHighestFirst() async throws {
        let (rig, executor) = await makeRig { Self.crewNode($0, key: self.crewKey, extras: [1, 2, 5]) }
        await rig.startAndWaitReady()
        let report = try await driving(rig) { [crewKey, options] in try await executor.apply(crewKey: crewKey, options: options) }
        XCTAssertEqual(Array(adminVariants(rig.node).prefix(3)), [
            "set_channel 5 DISABLED", "set_channel 2 DISABLED", "set_channel 1 DISABLED",
        ])
        XCTAssertEqual(report.remaining, [])
        XCTAssertEqual(rig.node.firmware.channels.filter { $0.role != .disabled }.map(\.index), [0])
        // A removal is written fresh: no settings left in the slot.
        XCTAssertFalse(rig.node.firmware.channels[5].hasSettings)
    }

    func testCommitThatDropsTheLinkReconnectsAndReadsBack() async throws {
        let (rig, executor) = await makeRig { $0.adminReboot = .dropLink }
        await rig.startAndWaitReady()
        let report = try await driving(rig) { [crewKey, options] in try await executor.apply(crewKey: crewKey, options: options) }
        XCTAssertEqual(report.remaining, [])
        XCTAssertEqual(report.commitEvidence, .answered)
        XCTAssertGreaterThanOrEqual(rig.transport.connectCount, 2)
    }

    /// BLE: the link drops at the commit, before its QueueStatus. That is an unknown commit (spec 13.4
    /// "The commit"), not a success: a discard reboot is sent and its confirmation is the evidence.
    func testBLEStyleCommitWithoutQueueStatusIsVerifiedByARebootNotAssumed() async throws {
        let (rig, executor) = await makeRig { $0.adminReboot = .dropLinkBeforeStatus }
        let faults = MockAdminFaults(node: rig.node, failAt: nil)
        faults.scriptReboots([], then: .answer(restartAfterMs: 2000))
        faults.install(on: rig.transport, clock: rig.clock)
        await rig.startAndWaitReady()
        let report = try await driving(rig) { [crewKey, options] in try await executor.apply(crewKey: crewKey, options: options) }
        XCTAssertEqual(report.remaining, [])
        XCTAssertEqual(report.written.last, "commit_edit_settings")
        XCTAssertEqual(report.commitEvidence, .verifiedByRestart)
        XCTAssertEqual(Array(nodeConfigAdminNames(faults.sent).suffix(2)), ["commit", "reboot 2"])
        XCTAssertTrue(report.isConfigured)
    }

    /// An answered commit with no link loss for 20 s: the node was not seen to restart, so the
    /// commit counts as unknown from then (no "re-read in place and succeed"): a discard reboot,
    /// and with no restart after it the commit is unconfirmed and the node marked.
    func testAnsweredCommitWithNoRestartIsTreatedAsUnknownAndUnconfirmed() async throws {
        let (rig, executor) = await makeRig { $0.adminReboot = .never }
        await rig.startAndWaitReady()
        let error = await sessionThrownError { [crewKey, options] in
            try await self.driving(rig, stepMs: 1000) { try await executor.apply(crewKey: crewKey, options: options) }
        }
        XCTAssertEqual(
            error as? NodeConfigError,
            .commitUnconfirmed(reason: "the node was not seen to restart after the commit", reboot: .deliveredNoRestartSeen))
        XCTAssertEqual(Array(adminVariants(rig.node).suffix(2)), ["reboot 2", "reboot 2"], "repeated while the link stays up")
        XCTAssertEqual(adminVariants(rig.node).first { $0 == "commit" || $0 == "reboot 2" }, "commit")
        XCTAssertEqual(rig.node.wantConfigNonces.count, 1, "no re-read in place")
        let check = try await executor.check(crewKey: crewKey, options: options)
        XCTAssertTrue(check.transactionUnconfirmed)
        XCTAssertFalse(check.isConfigured)
    }

    func testOnlyChannelChangesAreReadBackWithoutAReboot() async throws {
        let (rig, executor) = await makeRig()
        await rig.startAndWaitReady()
        _ = try await driving(rig) { [crewKey, options] in try await executor.apply(crewKey: crewKey, options: options) }
        var fw = rig.node.firmware
        fw.channels[0].settings.uplinkEnabled = true
        rig.node.firmware = fw
        rig.emit(rig.node.restart(.inPlace))
        try await Task.sleep(nanoseconds: 50_000_000)
        await rig.waitReady()
        let reboots = rig.node.rebootCount
        let report = try await driving(rig) { [crewKey, options] in try await executor.apply(crewKey: crewKey, options: options) }
        XCTAssertEqual(report.written, ["set_channel 0"])
        XCTAssertEqual(report.remaining, [])
        XCTAssertEqual(rig.node.rebootCount, reboots)
    }

    func testRefusedWriteFails() async throws {
        let (rig, executor) = await makeRig { $0.adminRejectWith = 3 }
        await rig.startAndWaitReady()
        let error = await sessionThrownError { [crewKey, options] in
            try await self.driving(rig) { try await executor.apply(crewKey: crewKey, options: options) }
        }
        XCTAssertEqual(error as? NodeConfigError, .writeRejected(step: "set_channel 0", code: 3))
    }

    func testMissingQueueStatusTimesOut() async throws {
        let (rig, executor) = await makeRig { $0.adminSilent = true }
        await rig.startAndWaitReady()
        let error = await sessionThrownError { [crewKey, options] in
            try await self.driving(rig, stepMs: 1000) { try await executor.apply(crewKey: crewKey, options: options) }
        }
        XCTAssertEqual(error as? NodeConfigError, .timedOut("no QueueStatus for set_channel 0"))
    }

    /// A managed node ignores admin writes yet answers them: the commit is answered but the node is
    /// never seen to restart, so it is unconfirmed (spec 13.4), not "configured" or "still differs".
    func testManagedNodeIsReportedUnconfirmedNotConfigured() async throws {
        let (rig, executor) = await makeRig { node in
            var fw = node.firmware
            fw.isManaged = true
            node.firmware = fw
        }
        await rig.startAndWaitReady()
        let error = await sessionThrownError { [crewKey, options] in
            try await self.driving(rig, stepMs: 1000) { try await executor.apply(crewKey: crewKey, options: options) }
        }
        guard case NodeConfigError.commitUnconfirmed(_, let reboot)? = error as? NodeConfigError else {
            return XCTFail("\(String(describing: error))")
        }
        XCTAssertEqual(reboot, .deliveredNoRestartSeen)
        let check = try await executor.check(crewKey: crewKey, options: options)
        XCTAssertFalse(check.isConfigured)
    }

    func testLicensedOwnerLosesThePskAndTheReadbackSaysSo() async throws {
        let (rig, executor) = await makeRig { node in
            var fw = node.firmware
            fw.owner.isLicensed = true
            node.firmware = fw
        }
        await rig.startAndWaitReady()
        let report = try await driving(rig) { [crewKey, pin] in
            try await executor.apply(
                crewKey: crewKey, options: NodeConfigOptions(blePin: pin, ownerLongName: "Crew A", ownerShortName: "CA"))
        }
        XCTAssertTrue(report.remaining.contains("channel[0].psk"))
        // set_owner keeps the node's other User fields.
        let owner = rig.node.adminReceived.compactMap { admin -> User? in
            if case .setOwner(let u)? = admin.payloadVariant { return u } else { return nil }
        }
        XCTAssertEqual(owner.map(\.isLicensed), [true])
        XCTAssertEqual(owner.map(\.hwModel), [.trackerT1000E])
    }

    func testNotReadyWithoutASession() async throws {
        let (_, executor) = await makeRig()
        let error = await sessionThrownError { [crewKey, options] in try await executor.check(crewKey: crewKey, options: options) }
        XCTAssertEqual(error as? NodeConfigError, .notReady)
    }

    // MARK: Inputs and the PIN (spec 13.2)

    func testBadInputsFailBeforeTouchingTheNode() async throws {
        let (rig, executor) = await makeRig()
        await rig.startAndWaitReady()
        let before = rig.sentToRadio.count
        let cases: [(NodeConfigOptions, NodeConfigError)] = [
            (NodeConfigOptions(), .missingPin),
            (NodeConfigOptions(ownerLongName: "A", ownerShortName: "A"), .missingPin),
            (NodeConfigOptions(ownerLongName: "only long"), .missingPin),
            (NodeConfigOptions(blePin: 99_999), .badPin),
            (NodeConfigOptions(blePin: 123_456), .badPin),
            (NodeConfigOptions(blePin: 123_456, developmentKeepNodePin: true), .badPin),
            (NodeConfigOptions(blePin: pin, ownerLongName: "only long"), .badOwnerName),
            (NodeConfigOptions(ownerLongName: "only long", developmentKeepNodePin: true), .badOwnerName),
        ]
        for (options, expected) in cases {
            let apply = await sessionThrownError { [crewKey] in try await executor.apply(crewKey: crewKey, options: options) }
            XCTAssertEqual(apply as? NodeConfigError, expected, "\(options)")
            let check = await sessionThrownError { [crewKey] in try await executor.check(crewKey: crewKey, options: options) }
            XCTAssertEqual(check as? NodeConfigError, expected, "\(options)")
        }
        XCTAssertEqual(rig.sentToRadio.count, before)
        XCTAssertTrue(rig.node.adminReceived.isEmpty)
    }

    func testDevelopmentOptionKeepsTheNodePinAndIsReported() async throws {
        let (rig, executor) = await makeRig()
        await rig.startAndWaitReady()
        let factoryPin = rig.node.firmware.bluetooth.fixedPin
        let dev = NodeConfigOptions(developmentKeepNodePin: true)
        XCTAssertTrue("\(dev)".contains("developmentKeepNodePin: true"), "\(dev)")
        let check = try await executor.check(crewKey: crewKey, options: dev)
        XCTAssertTrue(check.developmentKeepNodePin)
        XCTAssertFalse(check.differs.contains("bluetooth.fixed_pin"))
        let report = try await driving(rig) { [crewKey] in try await executor.apply(crewKey: crewKey, options: dev) }
        XCTAssertTrue(report.developmentKeepNodePin)
        XCTAssertTrue(report.isConfigured)
        XCTAssertEqual(rig.node.firmware.bluetooth.mode, .fixedPin)
        XCTAssertEqual(rig.node.firmware.bluetooth.fixedPin, factoryPin, "the node keeps its own PIN")

        // A PIN given with the option is used.
        let withPin = try await driving(rig) { [crewKey, pin] in
            try await executor.apply(crewKey: crewKey, options: NodeConfigOptions(blePin: pin, developmentKeepNodePin: true))
        }
        XCTAssertFalse(withPin.developmentKeepNodePin)
        XCTAssertEqual(withPin.differs, ["bluetooth.fixed_pin"])
        XCTAssertEqual(rig.node.firmware.bluetooth.fixedPin, UInt32(pin))

        // The option applies to one call: nothing remembers it.
        let next = await sessionThrownError { [crewKey] in try await executor.apply(crewKey: crewKey, options: NodeConfigOptions()) }
        XCTAssertEqual(next as? NodeConfigError, .missingPin)
    }

    // MARK: Secrets

    func testStateAndOptionsNeverPrintSecrets() async throws {
        let (rig, executor) = await makeRig()
        await rig.startAndWaitReady()
        let report = try await driving(rig) { [crewKey, options] in
            try await executor.apply(crewKey: crewKey, options: options)
        }
        let snapshot = await rig.session.nodeConfigState()
        let state = try XCTUnwrap(snapshot)
        let pskHex = crewKey.channelPSK.map { String(format: "%02x", $0) }.joined()
        let reportJSON = String(decoding: try JSONEncoder().encode(report), as: UTF8.self)
        for text in ["\(state)", String(reflecting: state), "\(options)", String(reflecting: options),
                     "\(NodeConfigOptions(blePin: pin, developmentKeepNodePin: true))", "\(report)", reportJSON] {
            XCTAssertFalse(text.contains(pskHex), text)
            XCTAssertFalse(text.contains(String(pin)), text)
        }
        XCTAssertTrue(Mirror(reflecting: state).children.isEmpty)
        XCTAssertTrue(Mirror(reflecting: options).children.isEmpty)
        // Session logs carry no admin payloads.
        for log in rig.events.logs { XCTAssertFalse(log.contains(String(pin)), log) }
    }

    /// Spec 13.2: the node's stored `fixed_pin` from the dump is as secret as ours.
    func testTheNodesStoredPinIsNeverShown() async throws {
        let stored = 987_654
        let (rig, executor) = await makeRig { node in
            var fw = node.firmware
            fw.bluetooth.fixedPin = UInt32(stored)
            node.firmware = fw
        }
        await rig.startAndWaitReady()
        let snapshot = await rig.session.nodeConfigState()
        let state = try XCTUnwrap(snapshot)
        XCTAssertEqual(state.bluetooth.fixedPin, UInt32(stored))
        let check = try await executor.check(crewKey: crewKey, options: options)
        XCTAssertTrue(check.differs.contains("bluetooth.fixed_pin"))
        let devCheck = try await executor.check(crewKey: crewKey, options: NodeConfigOptions(developmentKeepNodePin: true))
        XCTAssertFalse(devCheck.differs.contains("bluetooth.fixed_pin"))
        let plan = try NodeConfigPlan(crewKey: crewKey, options: options)
        let diff = plan.diff(against: state)
        XCTAssertTrue(diff.writes.contains { if case .writeSection(let w) = $0 { w.section == .bluetooth } else { false } })
        var dumped = ""
        dump(diff, to: &dumped)
        var texts = ["\(state)", String(reflecting: state), "\(plan)", String(reflecting: plan), "\(diff)",
                     String(reflecting: diff), dumped] + rig.events.logs
        for report in [check, devCheck] {
            texts += ["\(report)", String(reflecting: report), String(decoding: try JSONEncoder().encode(report), as: UTF8.self)]
        }
        let pskHex = crewKey.channelPSK.map { String(format: "%02x", $0) }.joined()
        for text in texts {
            XCTAssertFalse(text.contains(String(stored)), text)
            XCTAssertFalse(text.contains(String(pin)), text)
            XCTAssertFalse(text.contains(pskHex), text)
        }
    }

    /// The bluetooth write (which carries the PIN) failing: neither the error nor any
    /// log line shows the PIN.
    func testFailedPinWriteNeverShowsThePin() async throws {
        let (rig, executor) = await makeRig(Self.restartsAfterTwoSeconds)
        // set_channel 0, begin, lora, position, bluetooth.
        let faults = MockAdminFaults(node: rig.node, failAt: 4, fault: .reject(3))
        faults.install(on: rig.transport)
        await rig.startAndWaitReady()
        let error = await sessionThrownError { [crewKey, options] in
            try await self.driving(rig) { try await executor.apply(crewKey: crewKey, options: options) }
        }
        let e = try XCTUnwrap(error as? NodeConfigError)
        guard case .transactionDiscarded(let step, _, _) = e else { return XCTFail("\(e)") }
        XCTAssertEqual(step, "set_config bluetooth")
        XCTAssertEqual(faults.sent[4].setConfig.bluetooth.fixedPin, UInt32(pin), "the write did carry it")
        for text in ["\(e)", String(reflecting: e), e.localizedDescription] + rig.events.logs {
            XCTAssertFalse(text.contains(String(pin)), text)
        }
    }

    // MARK: Crew match gate (spec 13.5)

    func testConnectGuardRemovesExtraChannelsOnACrewNodeHighestFirst() async throws {
        let (rig, executor) = await makeRig { Self.crewNode($0, key: self.crewKey, extras: [2, 6]) }
        let events = SessionCollector(await executor.startConnectGuard(crewKey: crewKey))
        await rig.startAndWaitReady()
        await sessionWaitFor { events.items.count >= 1 }
        guard case .removed(let report)? = events.items.first else { return XCTFail("\(events.items)") }
        XCTAssertEqual(report.differs, ["channel[2].role", "channel[6].role"])
        XCTAssertEqual(report.written, ["set_channel 6 DISABLED", "set_channel 2 DISABLED"])
        XCTAssertEqual(report.remaining, [])
        XCTAssertEqual(adminVariants(rig.node), ["set_channel 6 DISABLED", "set_channel 2 DISABLED"])

        // A crash during an SOS: the public channel is there at the next connect.
        var fw = rig.node.firmware
        fw.channels[1] = Channel()
        NodeConfigStep.apply(NodeConfigSOS.add, to: &fw.channels[1])
        rig.node.firmware = fw
        rig.emit(rig.node.restart(.inPlace))
        await sessionWaitFor { events.items.contains { if case .removed(let r) = $0 { r.differs == ["channel[1].role"] } else { false } } }
        await sessionWaitFor { rig.node.firmware.channels[1].role == .disabled }
        await executor.stopConnectGuard()
    }

    func testConnectGuardLeavesAnotherCrewsNodeAlone() async throws {
        let (rig, executor) = await makeRig { Self.crewNode($0, key: self.otherCrewKey, extras: [1, 3]) }
        let before = rig.node.firmware
        let events = SessionCollector(await executor.startConnectGuard(crewKey: crewKey))
        await rig.startAndWaitReady()
        await sessionWaitFor { events.items.count >= 1 }
        XCTAssertEqual(events.items.first, .notConfiguredForCrew)
        let removal = await sessionThrownError { [crewKey] in try await executor.removeExtraChannels(crewKey: crewKey) }
        XCTAssertEqual(removal as? NodeConfigError, .notConfiguredForCrew)
        // Check-only writes nothing either.
        let check = try await executor.check(crewKey: crewKey, options: options)
        XCTAssertTrue(check.differs.contains("channel[1].role"))
        await executor.stopConnectGuard()
        XCTAssertTrue(rig.node.adminReceived.isEmpty)
        XCTAssertEqual(rig.node.firmware, before)
    }

    func testConnectGuardLeavesAFactoryNodeAlone() async throws {
        let (rig, executor) = await makeRig()
        let events = SessionCollector(await executor.startConnectGuard(crewKey: crewKey))
        await rig.startAndWaitReady()
        await sessionWaitFor { events.items.count >= 1 }
        XCTAssertEqual(events.items, [.notConfiguredForCrew])
        await executor.stopConnectGuard()
        XCTAssertTrue(rig.node.adminReceived.isEmpty)
    }

    /// Spec 13.4: a pending discard reboot is the first write after the reconnect; the
    /// guard's check runs only after the reboot's handshake, on the saved state.
    func testConnectGuardWaitsForThePendingDiscardReboot() async throws {
        let (rig, executor) = await makeRig {
            Self.crewNode($0, key: self.crewKey)
            Self.restartsAfterTwoSeconds($0)
        }
        // begin, lora, position (the link drops), bluetooth, telemetry, commit.
        let faults = MockAdminFaults(node: rig.node, failAt: 2, fault: .dropLink)
        faults.onFail { [node = rig.node] in
            // Another client adds a channel while our link is down; it is saved.
            var fw = node.firmware
            fw.channels[3].role = .secondary
            fw.channels[3].settings.name = "x3"
            fw.channels[3].settings.psk = Data([0x01])
            fw.saved?.channels[3] = fw.channels[3]
            node.firmware = fw
        }
        faults.install(on: rig.transport)
        let events = SessionCollector(await executor.startConnectGuard(crewKey: crewKey))
        await rig.startAndWaitReady()
        let error = await sessionThrownError { [crewKey, options] in
            try await self.driving(rig) { try await executor.apply(crewKey: crewKey, options: options) }
        }
        XCTAssertEqual(
            error as? NodeConfigError,
            .transactionDiscarded(step: "set_config position", reason: "link lost", reboot: .confirmed))
        await sessionWaitFor { events.items.contains { if case .removed = $0 { true } else { false } } }
        guard case .removed(let report)? = events.items.first(where: { if case .removed = $0 { true } else { false } })
        else { return XCTFail("\(events.items)") }
        XCTAssertEqual(report.differs, ["channel[3].role"])
        XCTAssertEqual(rig.transport.connectCount, 3, "the reconnect, then the restart")
        XCTAssertEqual(nodeConfigAdminNames(faults.sent), [
            "begin", "config lora", "config position", "reboot 2", "set_channel 3 DISABLED",
        ])
        XCTAssertEqual(rig.node.firmware.channels[3].role, .disabled)
        XCTAssertFalse(rig.node.firmware.inTransaction)
        await executor.stopConnectGuard()
    }

    /// Spec 13.5 runs the check after a connect or a restart, not after the executor's
    /// own re-read of the config on a live link.
    func testConnectGuardSkipsTheExecutorsOwnReReads() async throws {
        let (rig, executor) = await makeRig { Self.crewNode($0, key: self.crewKey, extras: [2]) }
        // The guard's removal of 2; the SOS adds 1, then its removal is refused.
        let faults = MockAdminFaults(node: rig.node, failAt: 2, fault: .reject(3))
        faults.install(on: rig.transport)
        let events = SessionCollector(await executor.startConnectGuard(crewKey: crewKey))
        await rig.startAndWaitReady()
        await sessionWaitFor { events.items.count >= 1 }
        guard case .removed(let first)? = events.items.first else { return XCTFail("\(events.items)") }
        XCTAssertEqual(first.differs, ["channel[2].role"])

        let sos = try await driving(rig) { try await executor.sendSOS("SOS test") }
        XCTAssertFalse(sos.channelRemoved)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(rig.node.firmware.channels[1].role, .secondary, "the SOS readback re-read was not checked")
        XCTAssertEqual(nodeConfigAdminNames(faults.sent), [
            "set_channel 2 DISABLED", "set_channel 1 SECONDARY", "set_channel 1 DISABLED",
        ])

        // A node restart is checked.
        rig.emit(rig.node.restart(.inPlace))
        await sessionWaitFor { events.items.count >= 2 }
        guard case .removed(let second)? = events.items.last else { return XCTFail("\(events.items)") }
        XCTAssertEqual(second.differs, ["channel[1].role"])
        XCTAssertEqual(rig.node.firmware.channels[1].role, .disabled)
        XCTAssertEqual(events.items.count, 2)
        await executor.stopConnectGuard()
    }

    func testConnectGuardStartedOnAReadySessionChecksAtOnce() async throws {
        let (rig, executor) = await makeRig { Self.crewNode($0, key: self.crewKey, extras: [4]) }
        await rig.startAndWaitReady()
        let events = SessionCollector(await executor.startConnectGuard(crewKey: crewKey))
        await sessionWaitFor { events.items.count >= 1 }
        guard case .removed(let report)? = events.items.first else { return XCTFail("\(events.items)") }
        XCTAssertEqual(report.differs, ["channel[4].role"])
        await executor.stopConnectGuard()
    }

    func testCheckOnlyOnACrewNodeWithExtrasWritesNothing() async throws {
        let (rig, executor) = await makeRig { Self.crewNode($0, key: self.crewKey, extras: [4]) }
        await rig.startAndWaitReady()
        let report = try await executor.check(crewKey: crewKey, options: options)
        XCTAssertTrue(report.differs.contains("channel[4].role"))
        XCTAssertTrue(rig.node.adminReceived.isEmpty)
        XCTAssertEqual(rig.node.firmware.channels[4].role, .secondary)
    }

    func testExplicitApplyOverwritesAnotherCrewsNode() async throws {
        let (rig, executor) = await makeRig { Self.crewNode($0, key: self.otherCrewKey, extras: [3]) }
        await rig.startAndWaitReady()
        let report = try await driving(rig) { [crewKey, options] in try await executor.apply(crewKey: crewKey, options: options) }
        XCTAssertTrue(report.isConfigured)
        XCTAssertEqual(Array(adminVariants(rig.node).prefix(2)), ["set_channel 0 PRIMARY", "set_channel 3 DISABLED"])
        XCTAssertEqual(rig.node.firmware.channels[0].settings.name, crewKey.channelName)
        XCTAssertEqual(rig.node.firmware.channels[3].role, .disabled)
    }

    // MARK: A write that fails inside the transaction (spec 13.4)

    private static let factorySteps = [
        "set_channel 0", "begin_edit_settings", "set_config lora", "set_config position", "set_config bluetooth",
        "set_module_config telemetry", "set_owner owner", "commit_edit_settings",
    ]
    private var ownerOptions: NodeConfigOptions {
        NodeConfigOptions(blePin: pin, ownerLongName: "Crew tracker A", ownerShortName: "FSTA")
    }

    /// An unanswered commit is not a failure (spec 13.4): see the commit tests below.
    func testFailureAtEachTransactionStepRebootsAndNeverCommits() async throws {
        for (index, step) in Self.factorySteps.enumerated() where index >= 1 {
            for fault in [MockAdminFaults.Fault.reject(3), .silent]
            where !(step == "commit_edit_settings" && fault == .silent) {
                let (rig, executor) = await makeRig(Self.restartsAfterTwoSeconds)
                let faults = MockAdminFaults(node: rig.node, failAt: index, fault: fault)
                faults.install(on: rig.transport)
                await rig.startAndWaitReady()
                let error = await sessionThrownError { [crewKey, ownerOptions] in
                    try await self.driving(rig) { try await executor.apply(crewKey: crewKey, options: ownerOptions) }
                }
                let reason = fault == .silent ? "no QueueStatus for \(step)" : "refused by the node (3)"
                XCTAssertEqual(
                    error as? NodeConfigError, .transactionDiscarded(step: step, reason: reason, reboot: .confirmed),
                    "\(step) \(fault)")
                let names = nodeConfigAdminNames(faults.sent)
                XCTAssertEqual(names.count, index + 2, "\(step): \(names)")
                XCTAssertEqual(names.last, "reboot 2", step)
                XCTAssertEqual(names.filter { $0 == "commit" }.count, step == "commit_edit_settings" ? 1 : 0, step)
                XCTAssertFalse(rig.node.adminReceived.contains { $0.commitEditSettings }, "\(step): the node committed")
                let fw = rig.node.firmware
                XCTAssertEqual(fw, faults.firmwareBeforeBegin, "\(step): the open transaction survived the reboot")
                XCTAssertEqual(fw.channels[0].settings.name, crewKey.channelName, "channel writes before it stay")
                XCTAssertEqual(fw.position.positionBroadcastSecs, 3600, "\(step): a section write was saved")
                XCTAssertEqual(rig.node.wantConfigNonces.count, 2, "\(step): one handshake after the reboot")
                await rig.stop()
            }
        }
    }

    // set_channel 0, begin, lora, position, bluetooth, telemetry, commit.
    private static let commitIndex = 6

    func testRefusedCommitSendsTheDiscardReboot() async throws {
        let (rig, executor) = await makeRig(Self.restartsAfterTwoSeconds)
        let faults = MockAdminFaults(node: rig.node, failAt: Self.commitIndex, fault: .reject(3))
        faults.install(on: rig.transport)
        await rig.startAndWaitReady()
        let error = await sessionThrownError { [crewKey, options] in
            try await self.driving(rig) { try await executor.apply(crewKey: crewKey, options: options) }
        }
        XCTAssertEqual(
            error as? NodeConfigError,
            .transactionDiscarded(step: "commit_edit_settings", reason: "refused by the node (3)", reboot: .confirmed))
        XCTAssertEqual(Array(nodeConfigAdminNames(faults.sent).suffix(2)), ["commit", "reboot 2"])
        XCTAssertEqual(rig.node.firmware, faults.firmwareBeforeBegin)
    }

    /// The node commits and reboots but the commit's QueueStatus is lost: the outcome is unknown, so
    /// a discard reboot follows (a reboot sent twice is harmless), and only its confirmation lets
    /// the readback decide (spec 13.4 "The commit").
    func testUnansweredCommitFollowedByARebootIsVerifiedByASecondConfirmedReboot() async throws {
        for reboot in [MockNode.AdminReboot.inPlace, .dropLink] {
            let (rig, executor) = await makeRig { $0.adminReboot = reboot }
            let faults = MockAdminFaults(node: rig.node, failAt: Self.commitIndex, fault: .answerLost)
            faults.scriptReboots([], then: .answer(restartAfterMs: 2000))
            faults.install(on: rig.transport, clock: rig.clock)
            await rig.startAndWaitReady()
            let report = try await driving(rig) { [crewKey, options] in
                try await executor.apply(crewKey: crewKey, options: options)
            }
            XCTAssertEqual(report.written.last, "commit_edit_settings", "\(reboot)")
            XCTAssertEqual(report.remaining, [], "\(reboot)")
            XCTAssertTrue(report.isConfigured, "\(reboot)")
            XCTAssertEqual(report.commitEvidence, .verifiedByRestart, "\(reboot)")
            XCTAssertEqual(Array(nodeConfigAdminNames(faults.sent).suffix(2)), ["commit", "reboot 2"], "\(reboot)")
            XCTAssertNil(rig.node.firmware.saved, "\(reboot): committed")
            XCTAssertEqual(rig.node.wantConfigNonces.count, 3, "\(reboot): the commit's restart, then the reboot's")
            let check = try await executor.check(crewKey: crewKey, options: options)
            XCTAssertFalse(check.transactionUnconfirmed, "\(reboot): a confirmed reboot clears the mark")
            await rig.stop()
        }
    }

    /// The commit never reached the node (no answer, nothing applied): the reboot is confirmed, the
    /// readback is the saved configuration and lists what differs. Never a success.
    func testUnansweredCommitThatNeverArrivedIsConfirmedByRebootAndReportsWhatDiffers() async throws {
        let (rig, executor) = await makeRig()
        let faults = MockAdminFaults(node: rig.node, failAt: Self.commitIndex, fault: .silent)
        faults.scriptReboots([], then: .answer(restartAfterMs: 2000))
        faults.install(on: rig.transport, clock: rig.clock)
        await rig.startAndWaitReady()
        let report = try await driving(rig) { [crewKey, options] in try await executor.apply(crewKey: crewKey, options: options) }
        XCTAssertEqual(report.commitEvidence, .verifiedByRestart)
        XCTAssertFalse(report.isConfigured)
        XCTAssertEqual(report.remaining, [
            "lora.channel_num", "position.position_broadcast_secs", "position.broadcast_smart_minimum_distance",
            "bluetooth.fixed_pin", "telemetry.environment_screen_enabled", "telemetry.device_telemetry_enabled",
            "telemetry.device_update_interval",
        ])
        XCTAssertEqual(Array(nodeConfigAdminNames(faults.sent).suffix(2)), ["commit", "reboot 2"])
        XCTAssertFalse(rig.node.firmware.inTransaction, "the reboot dropped the open transaction")
        XCTAssertEqual(rig.node.firmware, faults.firmwareBeforeBegin)
        // Confirmed: not marked, and the client did not retry by itself.
        XCTAssertEqual(adminVariants(rig.node).filter { $0 == "commit" }.count, 0)
    }

    /// An unknown commit whose discard reboot is not confirmed: unconfirmed with the reboot's state,
    /// never a success, and the node is marked.
    func testUnansweredCommitWhoseRebootIsNotConfirmedIsUnconfirmedWithTheRebootState() async throws {
        // The node never took it, or took it (saved) and did not reboot.
        let cases: [(MockAdminFaults.Fault, Bool)] = [(.silent, false), (.answerLost, true)]
        for (fault, nodeCommitted) in cases {
            let (rig, executor) = await makeRig { $0.adminReboot = .never }
            let faults = MockAdminFaults(node: rig.node, failAt: Self.commitIndex, fault: fault)
            faults.install(on: rig.transport, clock: rig.clock)
            await rig.startAndWaitReady()
            let error = await sessionThrownError { [crewKey, options] in
                try await self.driving(rig, stepMs: 1000) { try await executor.apply(crewKey: crewKey, options: options) }
            }
            XCTAssertEqual(
                error as? NodeConfigError,
                .commitUnconfirmed(reason: "no QueueStatus for commit_edit_settings", reboot: .deliveredNoRestartSeen), "\(fault)")
            let names = nodeConfigAdminNames(faults.sent)
            let firstReboot = try XCTUnwrap(names.firstIndex(of: "reboot 2"), "\(fault)")
            XCTAssertEqual(names[firstReboot - 1], "commit", "\(fault): the discard reboot follows the commit")
            XCTAssertEqual(Set(names[firstReboot...]), ["reboot 2"], "\(fault)")
            // The reboot dropped the open transaction of the node that never got the commit (its settings are
            // back to what flash held); the node that did get the commit has them saved.
            XCTAssertFalse(rig.node.firmware.inTransaction, "\(fault)")
            XCTAssertEqual(
                rig.node.firmware == faults.firmwareBeforeBegin, !nodeCommitted, "\(fault): which settings the node holds")
            XCTAssertEqual(rig.node.wantConfigNonces.count, 1, "\(fault): no re-read")
            let check = try await executor.check(crewKey: crewKey, options: options)
            XCTAssertTrue(check.transactionUnconfirmed, "\(fault)")
            XCTAssertFalse(check.isConfigured, "\(fault)")
            await rig.stop()
        }
    }

    /// The link drops at the commit and never comes back: unknown, the reboot cannot be written.
    func testCommitWhoseLinkDropsForGoodIsUnconfirmedAndTheRebootNeverDelivered() async throws {
        let (rig, executor) = await makeRig()
        let faults = MockAdminFaults(node: rig.node, failAt: Self.commitIndex, fault: .dropLink)
        faults.onFail { [transport = rig.transport] in transport.connectError = "out of range" }
        faults.install(on: rig.transport)
        await rig.startAndWaitReady()
        let error = await sessionThrownError { [crewKey, options] in
            try await self.driving(rig, stepMs: 1000) { try await executor.apply(crewKey: crewKey, options: options) }
        }
        XCTAssertEqual(
            error as? NodeConfigError,
            .commitUnconfirmed(
                reason: "link lost; reboot not sent: the link did not come back", reboot: .neverDelivered))
        XCTAssertEqual(nodeConfigAdminNames(faults.sent).last, "commit")
        XCTAssertTrue(rig.node.firmware.inTransaction)
    }

    func testFailedChannelWriteEndsTheRunWithoutAReboot() async throws {
        let (rig, executor) = await makeRig { Self.crewNode($0, key: self.otherCrewKey, extras: [2, 5]) }
        // set_channel 0, set_channel 5 DISABLED (fails), ...
        let faults = MockAdminFaults(node: rig.node, failAt: 1, fault: .reject(4))
        faults.install(on: rig.transport)
        await rig.startAndWaitReady()
        let error = await sessionThrownError { [crewKey, options] in
            try await self.driving(rig) { try await executor.apply(crewKey: crewKey, options: options) }
        }
        XCTAssertEqual(error as? NodeConfigError, .writeRejected(step: "set_channel 5 DISABLED", code: 4))
        XCTAssertEqual(nodeConfigAdminNames(faults.sent), ["set_channel 0 PRIMARY", "set_channel 5 DISABLED"])
        XCTAssertEqual(rig.node.firmware.channels[0].settings.name, crewKey.channelName, "not undone")
        XCTAssertEqual(rig.node.wantConfigNonces.count, 1)
    }

    func testLinkDownAtTheFailureSendsTheRebootAfterReconnecting() async throws {
        let (rig, executor) = await makeRig(Self.restartsAfterTwoSeconds)
        let faults = MockAdminFaults(node: rig.node, failAt: 4, fault: .dropLink)  // set_config bluetooth
        faults.install(on: rig.transport)
        await rig.startAndWaitReady()
        let error = await sessionThrownError { [crewKey, options] in
            try await self.driving(rig) { try await executor.apply(crewKey: crewKey, options: options) }
        }
        XCTAssertEqual(
            error as? NodeConfigError,
            .transactionDiscarded(step: "set_config bluetooth", reason: "link lost", reboot: .confirmed))
        XCTAssertEqual(Array(nodeConfigAdminNames(faults.sent).suffix(2)), ["config bluetooth", "reboot 2"])
        XCTAssertEqual(rig.transport.connectCount, 3, "the reconnect, then the restart")
        XCTAssertEqual(rig.node.wantConfigNonces.count, 3, "the reconnect, then the restart")
        XCTAssertEqual(rig.node.firmware, faults.firmwareBeforeBegin)
    }

    func testLinkThatNeverComesBackReportsTheTransactionMayStayOpen() async throws {
        let (rig, executor) = await makeRig()
        let faults = MockAdminFaults(node: rig.node, failAt: 3, fault: .dropLink)  // set_config position
        faults.onFail { [transport = rig.transport] in transport.connectError = "out of range" }
        faults.install(on: rig.transport)
        await rig.startAndWaitReady()
        let error = await sessionThrownError { [crewKey, options] in
            try await self.driving(rig, stepMs: 500) { try await executor.apply(crewKey: crewKey, options: options) }
        }
        XCTAssertEqual(
            error as? NodeConfigError,
            .transactionDiscarded(
                step: "set_config position",
                reason: "link lost; reboot not sent: the link did not come back",
                reboot: .neverDelivered))
        XCTAssertFalse(nodeConfigAdminNames(faults.sent).contains("reboot 2"))
        XCTAssertTrue(rig.node.firmware.inTransaction, "nothing told the node")
    }

    func testRefusedRebootIsReportedUnconfirmed() async throws {
        let (rig, executor) = await makeRig()
        let faults = MockAdminFaults(node: rig.node, failAt: 2, fault: .reject(3))  // set_config lora
        faults.onFail { [node = rig.node] in node.adminRejectWith = 5 }
        faults.install(on: rig.transport)
        await rig.startAndWaitReady()
        let error = await sessionThrownError { [crewKey, options] in
            try await self.driving(rig) { try await executor.apply(crewKey: crewKey, options: options) }
        }
        XCTAssertEqual(
            error as? NodeConfigError,
            .transactionDiscarded(
                step: "set_config lora",
                reason: "refused by the node (3); reboot refused by the node (code 5)",
                reboot: .neverDelivered))
        XCTAssertEqual(nodeConfigAdminNames(faults.sent).last, "reboot 2")
    }

    func testRebootThatNeverRestartsTheNodeIsUnconfirmed() async throws {
        let (rig, executor) = await makeRig { $0.adminReboot = .never }
        let faults = MockAdminFaults(node: rig.node, failAt: 2, fault: .reject(3))
        faults.install(on: rig.transport)
        await rig.startAndWaitReady()
        let error = await sessionThrownError { [crewKey, options] in
            try await self.driving(rig, stepMs: 1000) { try await executor.apply(crewKey: crewKey, options: options) }
        }
        XCTAssertEqual(
            error as? NodeConfigError,
            .transactionDiscarded(
                step: "set_config lora",
                reason: "refused by the node (3)",
                reboot: .deliveredNoRestartSeen))
    }

    // MARK: SOS (spec 13.6)

    func testSOSAddsSendsAndRemovesThePublicChannel() async throws {
        let (rig, executor) = await makeRig()
        await rig.startAndWaitReady()
        rig.node.resetObservations()
        let report = try await driving(rig) { try await executor.sendSOS("SOS test") }
        XCTAssertEqual(report, NodeConfigSOSReport(sent: true, channelRemoved: true, failures: []))
        let packets = rig.node.packetsReceived
        XCTAssertEqual(packets.map(\.decoded.portnum), [.adminApp, .textMessageApp, .adminApp])
        let add = try AdminMessage(serializedBytes: packets[0].decoded.payload).setChannel
        XCTAssertEqual(add.index, 1)
        XCTAssertEqual(add.role, .secondary)
        XCTAssertEqual(add.settings.name, "LongFast")
        XCTAssertEqual(add.settings.psk, Data([0x01]))
        XCTAssertTrue(add.settings.hasModuleSettings)
        XCTAssertEqual(add.settings.moduleSettings.positionPrecision, 0)
        let text = packets[1]
        XCTAssertEqual(text.to, MeshKit.broadcastNode)
        XCTAssertEqual(text.channel, 1)
        XCTAssertEqual(text.hopLimit, 3)
        XCTAssertFalse(text.wantAck)
        XCTAssertEqual(text.decoded.payload, Data("SOS test".utf8))
        let remove = try AdminMessage(serializedBytes: packets[2].decoded.payload).setChannel
        XCTAssertEqual(remove.index, 1)
        XCTAssertEqual(remove.role, .disabled)
        XCTAssertEqual(rig.node.firmware.channels[1].role, .disabled)
    }

    func testSOSRemovesTheChannelEvenIfTheSendFails() async throws {
        let (rig, executor) = await makeRig { $0.rejectWith = 9 }
        await rig.startAndWaitReady()
        let report = try await driving(rig) { try await executor.sendSOS("help") }
        XCTAssertFalse(report.sent)
        XCTAssertTrue(report.channelRemoved)
        XCTAssertEqual(report.failures.count, 1)
        XCTAssertEqual(rig.node.firmware.channels[1].role, .disabled)
    }

    /// Spec 13.6 step 4: once the channel was added, its removal and the readback are attempted
    /// whatever happens, the caller cancelling included (the public channel must not stay on).
    func testCancelledSOSStillRemovesThePublicChannelAndReportsTheSend() async throws {
        let gate = SendGate()
        let rig = await SessionRig.make(sendGate: gate)
        rig.node.emulatesAdmin = true
        let executor = NodeConfigExecutor(session: rig.session, clock: rig.clock)
        await rig.startAndWaitReady()
        rig.node.resetObservations()
        gate.holdTextPackets()
        let task = Task { try await executor.sendSOS("help") }
        let held = await eventually { gate.heldCount == 1 }
        XCTAssertTrue(held, "the SOS text never reached the transport")
        task.cancel()
        gate.releaseAll()
        let result = try await driving(rig) { await task.result }
        let report = try result.get()
        XCTAssertEqual(rig.node.firmware.channels[1].role, .disabled, "the public channel was left on")
        let removals = rig.node.packetsReceived.filter { packet in
            guard packet.decoded.portnum == .adminApp,
                  let admin = try? AdminMessage(serializedBytes: packet.decoded.payload),
                  case .setChannel(let channel)? = admin.payloadVariant else { return false }
            return channel.index == 1 && channel.role == .disabled
        }
        XCTAssertEqual(removals.count, 1)
        let adds = rig.node.packetsReceived.filter { packet in
            guard packet.decoded.portnum == .adminApp,
                  let admin = try? AdminMessage(serializedBytes: packet.decoded.payload),
                  case .setChannel(let channel)? = admin.payloadVariant else { return false }
            return channel.index == 1 && channel.role == .secondary
        }
        XCTAssertEqual(adds.count, 1)
        XCTAssertTrue(report.sent, "\(report)")
        XCTAssertTrue(report.channelRemoved, "\(report)")
    }

    func testSOSNeedsNoExtraChannelAndAValidText() async throws {
        let (rig, executor) = await makeRig { node in
            var fw = node.firmware
            fw.channels[3].role = .secondary
            node.firmware = fw
        }
        await rig.startAndWaitReady()
        let before = rig.sentToRadio.count
        let present = await sessionThrownError { try await executor.sendSOS("x") }
        XCTAssertEqual(present as? NodeConfigError, .extraChannelsPresent)
        let empty = await sessionThrownError { try await executor.sendSOS("") }
        XCTAssertEqual(empty as? NodeConfigError, .badSOSText)
        let long = await sessionThrownError { try await executor.sendSOS(String(repeating: "a", count: 201)) }
        XCTAssertEqual(long as? NodeConfigError, .badSOSText)
        XCTAssertEqual(rig.sentToRadio.count, before)
    }

    // MARK: Direct-packet guard (Session, spec 13.5)

    func testDirectPacketsAreRefusedWhileAnExtraChannelIsEnabled() async throws {
        let (rig, executor) = await makeRig { Self.crewNode($0, key: self.crewKey, extras: [1]) }
        await rig.startAndWaitReady()
        let direct = await sessionThrownError { try await rig.sendPacket(to: Fixtures.friendNodeNum, wantAck: false) }
        XCTAssertEqual(direct as? PacketSendError, .extraChannelEnabled)
        _ = try await rig.sendPacket(to: MeshKit.broadcastNode, wantAck: false)
        _ = try await driving(rig) { [crewKey] in try await executor.removeExtraChannels(crewKey: crewKey) }
        _ = try await rig.sendPacket(to: Fixtures.friendNodeNum, wantAck: false)
    }

    func testEnablingAChannelBlocksDirectPacketsBeforeTheNodeAnswers() async throws {
        let (rig, _) = await makeRig { $0.adminSilent = true }
        await rig.startAndWaitReady()
        var admin = AdminMessage()
        var channel = Channel()
        NodeConfigStep.apply(NodeConfigSOS.add, to: &channel)
        admin.setChannel = channel
        _ = try await rig.session.send(OutgoingPacket(
            portNum: Int(PortNum.adminApp.rawValue), payload: try admin.serializedData(), to: rig.ownNum))
        let direct = await sessionThrownError { try await rig.sendPacket(to: Fixtures.friendNodeNum, wantAck: false) }
        XCTAssertEqual(direct as? PacketSendError, .extraChannelEnabled)

        // Disabling counts only once the node has taken the write.
        rig.node.adminSilent = false
        let disable = try XCTUnwrap(NodeConfigStep.disableChannel(1).adminMessage(current: NodeConfigState()))
        let id = try await rig.session.send(OutgoingPacket(
            portNum: Int(PortNum.adminApp.rawValue), payload: try disable.serializedData(), to: rig.ownNum))
        await rig.senderEvents.waitForOutcome(id, .handedToNode)
        _ = try await rig.sendPacket(to: Fixtures.friendNodeNum, wantAck: false)
    }
}
