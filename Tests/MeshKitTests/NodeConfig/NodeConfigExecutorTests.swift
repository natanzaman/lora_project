import Foundation
import MeshProto
import XCTest
@testable import MeshKit

/// `NodeConfigExecutor` against `MockNode`'s firmware model (`MockFirmware`).
/// No real node: everything here is UNVERIFIED on hardware.
final class NodeConfigExecutorTests: XCTestCase {
    private let crewKey = try! CrewKey(bytes: Data((0..<32).map { UInt8($0) }))
    private let pin = 100_000 + 4711

    private func makeRig(_ configure: (MockNode) -> Void = { _ in }) async -> (SessionRig, NodeConfigExecutor) {
        let rig = await SessionRig.make()
        rig.node.emulatesAdmin = true
        configure(rig.node)
        let executor = NodeConfigExecutor(session: rig.session, clock: rig.clock)
        return (rig, executor)
    }

    /// Runs `body` while advancing the manual clock in small steps (reconnect
    /// backoff and timeouts sleep on it), until it finishes.
    private func driving<T: Sendable>(
        _ rig: SessionRig, stepMs: Int64 = 250, maxSteps: Int = 2000, _ body: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let task = Task { try await body() }
        let done = DoneFlag()
        let driver = Task {
            for _ in 0..<maxSteps {
                if done.value { return }
                await rig.clock.advance(byMs: stepMs)
                try? await Task.sleep(nanoseconds: 1_000_000)
            }
        }
        defer { driver.cancel() }
        let result = await task.result
        done.value = true
        return try result.get()
    }

    private func adminVariants(_ node: MockNode) -> [String] {
        node.adminReceived.map { admin in
            switch admin.payloadVariant {
            case .setChannel(let c)?: return "set_channel \(c.index) \(SessionProtoNames.channelRole(c.role))"
            case .beginEditSettings?: return "begin"
            case .commitEditSettings?: return "commit"
            case .setConfig(let c)?:
                switch c.payloadVariant {
                case .device?: return "config device"
                case .lora?: return "config lora"
                case .position?: return "config position"
                case .bluetooth?: return "config bluetooth"
                default: return "config other"
                }
            case .setModuleConfig?: return "module telemetry"
            case .setOwner?: return "owner"
            default: return "other"
            }
        }
    }

    // MARK: apply

    func testFactoryNodeIsConfiguredChannelsFirstAndReadsBackClean() async throws {
        let (rig, executor) = await makeRig()
        await rig.startAndWaitReady()
        let report = try await driving(rig) { [crewKey, pin] in
            try await executor.apply(crewKey: crewKey, options: NodeConfigOptions(blePin: pin))
        }
        XCTAssertEqual(report.differs, [
            "channel[0].name", "channel[0].psk", "channel[0].position_precision", "lora.channel_num",
            "position.position_broadcast_secs", "position.broadcast_smart_minimum_distance", "bluetooth.fixed_pin",
            "telemetry.environment_screen_enabled",
        ])
        XCTAssertEqual(report.written, [
            "set_channel 0", "begin_edit_settings", "set_config lora", "set_config position", "set_config bluetooth",
            "set_module_config telemetry", "commit_edit_settings",
        ])
        XCTAssertEqual(report.remaining, [])
        XCTAssertTrue(report.isConfigured)
        XCTAssertEqual(adminVariants(rig.node), [
            "set_channel 0 PRIMARY", "begin", "config lora", "config position", "config bluetooth",
            "module telemetry", "commit",
        ])
        let fw = rig.node.firmware
        XCTAssertEqual(fw.channels[0].settings.name, crewKey.channelName)
        XCTAssertEqual(fw.channels[0].settings.psk, crewKey.channelPSK)
        XCTAssertEqual(fw.position.positionBroadcastSecs, 600, "the boot check must not have raised it")
        XCTAssertEqual(fw.lora.channelNum, 20)
        XCTAssertEqual(fw.bluetooth.fixedPin, UInt32(pin))
        // Writes replace whole messages: what the plan does not name survives.
        XCTAssertEqual(fw.lora.txPower, 30)
        XCTAssertEqual(fw.telemetry.deviceUpdateInterval, 1800)
        // set_config/set_channel are admin packets to our own node on channel 0, no ack.
        for p in rig.node.packetsReceived where p.decoded.portnum == .adminApp {
            XCTAssertEqual(p.to, rig.ownNum)
            XCTAssertEqual(p.channel, 0)
            XCTAssertFalse(p.wantAck)
            XCTAssertFalse(p.decoded.wantResponse)
            XCTAssertNotEqual(p.id, 0)
        }
    }

    func testSecondApplyWritesNothing() async throws {
        let (rig, executor) = await makeRig()
        await rig.startAndWaitReady()
        _ = try await driving(rig) { [crewKey] in try await executor.apply(crewKey: crewKey) }
        let count = rig.node.adminReceived.count
        let report = try await driving(rig) { [crewKey] in try await executor.apply(crewKey: crewKey) }
        XCTAssertEqual(report, NodeConfigReport())
        XCTAssertEqual(rig.node.adminReceived.count, count)
    }

    /// Regression for the order rule: channels written after the commit would let the
    /// firmware's boot check turn 600 s into 3600 s.
    func testWritingChannelsAfterTheCommitWouldBeCoerced() {
        var fw = MockFirmware.factory()
        var position = fw.position
        position.positionBroadcastSecs = 600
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
        _ = try await driving(rig) { [crewKey] in try await executor.apply(crewKey: crewKey) }
        // Something sets the public channel back; the next boot coerces.
        var fw = rig.node.firmware
        fw.channels[0] = MockFirmware.factory().channels[0]
        fw.boot()
        rig.node.firmware = fw
        rig.emit(rig.node.restart(.inPlace))
        try await Task.sleep(nanoseconds: 50_000_000)
        await rig.waitReady()
        let report = try await executor.check(crewKey: crewKey)
        XCTAssertTrue(report.differs.contains("position.position_broadcast_secs"))
        XCTAssertTrue(report.checkOnly)
    }

    func testCheckOnlyWritesNothing() async throws {
        let (rig, executor) = await makeRig()
        await rig.startAndWaitReady()
        let before = rig.sentToRadio.count
        let report = try await executor.check(crewKey: crewKey, options: NodeConfigOptions(blePin: pin))
        XCTAssertTrue(report.checkOnly)
        XCTAssertEqual(report.remaining, report.differs)
        XCTAssertFalse(report.differs.isEmpty)
        XCTAssertEqual(report.written, [])
        XCTAssertEqual(rig.sentToRadio.count, before)
        XCTAssertEqual(rig.node.adminReceived.count, 0)
    }

    func testExtraChannelsAreRemovedHighestFirst() async throws {
        let (rig, executor) = await makeRig { node in
            var fw = node.firmware
            for i in [1, 2, 5] {
                fw.channels[i].role = .secondary
                fw.channels[i].settings.name = "x\(i)"
                fw.channels[i].settings.psk = Data([0x01])
            }
            node.firmware = fw
        }
        await rig.startAndWaitReady()
        let report = try await driving(rig) { [crewKey] in try await executor.apply(crewKey: crewKey) }
        XCTAssertEqual(Array(adminVariants(rig.node).prefix(4)), [
            "set_channel 0 PRIMARY", "set_channel 5 DISABLED", "set_channel 2 DISABLED", "set_channel 1 DISABLED",
        ])
        XCTAssertEqual(report.remaining, [])
        XCTAssertEqual(rig.node.firmware.channels.filter { $0.role != .disabled }.map(\.index), [0])
        // A removal is written fresh: no settings left in the slot.
        XCTAssertFalse(rig.node.firmware.channels[5].hasSettings)
    }

    func testCommitThatDropsTheLinkReconnectsAndReadsBack() async throws {
        let (rig, executor) = await makeRig { $0.adminReboot = .dropLink }
        await rig.startAndWaitReady()
        let report = try await driving(rig) { [crewKey] in try await executor.apply(crewKey: crewKey) }
        XCTAssertEqual(report.remaining, [])
        XCTAssertGreaterThanOrEqual(rig.transport.connectCount, 2)
    }

    func testBLEStyleCommitWithoutQueueStatusStillSucceeds() async throws {
        let (rig, executor) = await makeRig { $0.adminReboot = .dropLinkBeforeStatus }
        await rig.startAndWaitReady()
        let report = try await driving(rig) { [crewKey] in try await executor.apply(crewKey: crewKey) }
        XCTAssertEqual(report.remaining, [])
        XCTAssertEqual(report.written.last, "commit_edit_settings")
    }

    func testNodeThatNeverRebootsIsReReadInPlace() async throws {
        let (rig, executor) = await makeRig { $0.adminReboot = .never }
        await rig.startAndWaitReady()
        let report = try await driving(rig, stepMs: 1000) { [crewKey] in try await executor.apply(crewKey: crewKey) }
        XCTAssertEqual(report.remaining, [])
        XCTAssertEqual(rig.node.wantConfigNonces.count, 2)
    }

    func testOnlyChannelChangesAreReadBackWithoutAReboot() async throws {
        let (rig, executor) = await makeRig()
        await rig.startAndWaitReady()
        _ = try await driving(rig) { [crewKey] in try await executor.apply(crewKey: crewKey) }
        var fw = rig.node.firmware
        fw.channels[0].settings.uplinkEnabled = true
        rig.node.firmware = fw
        rig.emit(rig.node.restart(.inPlace))
        try await Task.sleep(nanoseconds: 50_000_000)
        await rig.waitReady()
        let reboots = rig.node.rebootCount
        let report = try await driving(rig) { [crewKey] in try await executor.apply(crewKey: crewKey) }
        XCTAssertEqual(report.written, ["set_channel 0"])
        XCTAssertEqual(report.remaining, [])
        XCTAssertEqual(rig.node.rebootCount, reboots)
    }

    func testRefusedWriteFails() async throws {
        let (rig, executor) = await makeRig { $0.adminRejectWith = 3 }
        await rig.startAndWaitReady()
        let error = await sessionThrownError { [crewKey] in
            try await self.driving(rig) { try await executor.apply(crewKey: crewKey) }
        }
        XCTAssertEqual(error as? NodeConfigError, .writeRejected(step: "set_channel 0", code: 3))
    }

    func testMissingQueueStatusTimesOut() async throws {
        let (rig, executor) = await makeRig { $0.adminSilent = true }
        await rig.startAndWaitReady()
        let error = await sessionThrownError { [crewKey] in
            try await self.driving(rig, stepMs: 1000) { try await executor.apply(crewKey: crewKey) }
        }
        XCTAssertEqual(error as? NodeConfigError, .timedOut("no QueueStatus for set_channel 0"))
    }

    func testManagedNodeReportsWhatStillDiffers() async throws {
        let (rig, executor) = await makeRig { node in
            var fw = node.firmware
            fw.isManaged = true
            node.firmware = fw
        }
        await rig.startAndWaitReady()
        let report = try await driving(rig, stepMs: 1000) { [crewKey] in try await executor.apply(crewKey: crewKey) }
        XCTAssertEqual(report.remaining, report.differs)
        XCTAssertFalse(report.isConfigured)
    }

    func testLicensedOwnerLosesThePskAndTheReadbackSaysSo() async throws {
        let (rig, executor) = await makeRig { node in
            var fw = node.firmware
            fw.owner.isLicensed = true
            node.firmware = fw
        }
        await rig.startAndWaitReady()
        let report = try await driving(rig) { [crewKey] in
            try await executor.apply(crewKey: crewKey, options: NodeConfigOptions(ownerLongName: "Crew A", ownerShortName: "CA"))
        }
        XCTAssertTrue(report.remaining.contains("channel[0].psk"))
        // set_owner keeps the node's other User fields.
        let owner = rig.node.adminReceived.compactMap { admin -> User? in
            if case .setOwner(let u)? = admin.payloadVariant { return u } else { return nil }
        }
        XCTAssertEqual(owner.map(\.isLicensed), [true])
        XCTAssertEqual(owner.map(\.hwModel), [.trackerT1000E])
    }

    func testBadInputsFailBeforeTouchingTheNode() async throws {
        let (rig, executor) = await makeRig()
        await rig.startAndWaitReady()
        let before = rig.sentToRadio.count
        let badPin = await sessionThrownError { [crewKey] in
            try await executor.apply(crewKey: crewKey, options: NodeConfigOptions(blePin: 99_999))
        }
        XCTAssertEqual(badPin as? NodeConfigError, .badPin)
        let badOwner = await sessionThrownError { [crewKey] in
            try await executor.apply(crewKey: crewKey, options: NodeConfigOptions(ownerLongName: "only long"))
        }
        XCTAssertEqual(badOwner as? NodeConfigError, .badOwnerName)
        XCTAssertEqual(rig.sentToRadio.count, before)
    }

    func testNotReadyWithoutASession() async throws {
        let (_, executor) = await makeRig()
        let error = await sessionThrownError { [crewKey] in try await executor.check(crewKey: crewKey) }
        XCTAssertEqual(error as? NodeConfigError, .notReady)
    }

    // MARK: Secrets

    func testStateAndOptionsNeverPrintSecrets() async throws {
        let (rig, executor) = await makeRig()
        await rig.startAndWaitReady()
        _ = try await driving(rig) { [crewKey, pin] in
            try await executor.apply(crewKey: crewKey, options: NodeConfigOptions(blePin: pin))
        }
        let snapshot = await rig.session.nodeConfigState()
        let state = try XCTUnwrap(snapshot)
        let pskHex = crewKey.channelPSK.map { String(format: "%02x", $0) }.joined()
        for text in ["\(state)", String(reflecting: state), "\(NodeConfigOptions(blePin: pin))",
                     String(reflecting: NodeConfigOptions(blePin: pin))] {
            XCTAssertFalse(text.contains(pskHex))
            XCTAssertFalse(text.contains(String(pin)))
        }
        XCTAssertTrue(Mirror(reflecting: state).children.isEmpty)
        // Session logs carry no admin payloads.
        for log in rig.events.logs { XCTAssertFalse(log.contains(String(pin)), log) }
    }

    // MARK: Connect guard (spec 13.5)

    func testConnectGuardRemovesExtraChannelsAfterEveryHandshake() async throws {
        let (rig, executor) = await makeRig { node in
            var fw = node.firmware
            fw.channels[2].role = .secondary
            fw.channels[2].settings.psk = Data([0x01])
            node.firmware = fw
        }
        let events = SessionCollector(await executor.startConnectGuard())
        await rig.startAndWaitReady()
        await sessionWaitFor { events.items.count >= 1 }
        guard case .removed(let report)? = events.items.first else { return XCTFail("\(events.items)") }
        XCTAssertEqual(report.differs, ["channel[2].role"])
        XCTAssertEqual(report.remaining, [])
        XCTAssertEqual(rig.node.firmware.channels[2].role, .disabled)

        // A crash during an SOS: the public channel is there at the next connect.
        var fw = rig.node.firmware
        fw.channels[1] = Channel()
        NodeConfigStep.apply(NodeConfigSOS.add, to: &fw.channels[1])
        rig.node.firmware = fw
        rig.emit(rig.node.restart(.inPlace))
        await sessionWaitFor { events.items.count >= 2 }
        guard case .removed(let second)? = events.items.last else { return XCTFail("\(events.items)") }
        XCTAssertEqual(second.differs, ["channel[1].role"])
        XCTAssertEqual(rig.node.firmware.channels[1].role, .disabled)
        await executor.stopConnectGuard()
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
        let (rig, executor) = await makeRig { node in
            var fw = node.firmware
            fw.channels[1].role = .secondary
            node.firmware = fw
        }
        await rig.startAndWaitReady()
        let direct = await sessionThrownError { try await rig.sendPacket(to: Fixtures.friendNodeNum, wantAck: false) }
        XCTAssertEqual(direct as? PacketSendError, .extraChannelEnabled)
        _ = try await rig.sendPacket(to: MeshKit.broadcastNode, wantAck: false)
        _ = try await driving(rig) { try await executor.removeExtraChannels() }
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

private final class DoneFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var value: Bool {
        get { lock.lock(); defer { lock.unlock() }; return flag }
        set { lock.lock(); defer { lock.unlock() }; flag = newValue }
    }
}
