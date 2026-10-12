import Foundation
import MeshProto
import XCTest
@testable import MeshKit

/// The real `NodeConfigExecutor` against `SimulatedNode`'s firmware model, and the admin
/// plumbing around it. UNVERIFIED against a real node.
final class SimulatedNodeConfigTests: XCTestCase {
    private let crewKey = SimRig.crewKey
    private var options: NodeConfigOptions { NodeConfigOptions(blePin: SimRig.pin) }
    private let settingId = try! NSRegularExpression(
        pattern: #"^(channel\[[0-7]\]\.[a-z_]+|(device|lora|position|bluetooth|telemetry|owner)\.[a-z_]+)$"#)

    private func isSettingId(_ id: String) -> Bool {
        settingId.firstMatch(in: id, range: NSRange(id.startIndex..., in: id)) != nil
    }

    private func envelopeWrite(_ rig: SimRig) async throws -> UInt32 {
        try await rig.send(port: .privateApp, payload: Data([1, 2, 3]))
    }

    // MARK: Scenarios

    func testFactoryCheckShowsSettingIdsThenApplyThenCheckIsClean() async throws {
        let rig = await SimRig.make(.factory, crew: crewKey)
        let executor = NodeConfigExecutor(session: rig.session, clock: rig.clock)
        await rig.startAndWaitReady()

        let matchBefore = await rig.session.crewMatchHolds()
        XCTAssertEqual(matchBefore, false)
        let gated = await sessionThrownError { try await self.envelopeWrite(rig) }
        XCTAssertEqual(gated as? PacketSendError, .notConfiguredForCrew)

        let before = try await executor.check(crewKey: crewKey, options: options)
        XCTAssertFalse(before.isConfigured)
        XCTAssertTrue(before.checkOnly)
        XCTAssertFalse(before.differs.isEmpty)
        XCTAssertTrue(before.differs.allSatisfy(isSettingId), "\(before.differs)")
        for id in ["channel[0].name", "channel[0].psk", "channel[0].position_precision", "lora.channel_num",
                   "position.position_broadcast_secs", "bluetooth.fixed_pin", "telemetry.device_telemetry_enabled"] {
            XCTAssertTrue(before.differs.contains(id), "\(id) should differ on a factory node: \(before.differs)")
        }
        XCTAssertFalse(before.differs.contains("lora.region"))
        XCTAssertTrue(rig.node.adminMessages.isEmpty, "check writes nothing")

        let applied = try await rig.driving { [crewKey, options] in
            try await executor.apply(crewKey: crewKey, options: options)
        }
        XCTAssertTrue(applied.isConfigured, "\(applied)")
        XCTAssertEqual(applied.commitEvidence, .answered)
        XCTAssertEqual(rig.node.rebootCount, 2, "the commit rebooted the node")
        XCTAssertGreaterThanOrEqual(rig.node.wantConfigNonces.count, 2, "the session reconnected")
        XCTAssertFalse(rig.node.isInTransaction)
        XCTAssertEqual(rig.node.enabledChannelIndexes, [0])
        XCTAssertEqual(rig.node.channel0Name, crewKey.channelName)
        XCTAssertTrue(rig.node.settingIdsWritten.contains("lora.channel_num"))
        XCTAssertTrue(rig.node.settingIdsWritten.contains("channel[0].name"))

        await rig.waitReady()
        let after = try await rig.driving { [crewKey, options] in
            try await executor.check(crewKey: crewKey, options: options)
        }
        XCTAssertTrue(after.differs.isEmpty, "\(after.differs)")
        XCTAssertTrue(after.isConfigured)
        let matchAfter = await rig.session.crewMatchHolds()
        XCTAssertEqual(matchAfter, true, "the send gate opens")
        _ = try await envelopeWrite(rig)
        XCTAssertEqual(rig.node.packets(port: .privateApp).count, 1)
        await rig.stop()
    }

    func testAFactoryNodeIsNotCoercedWhenTheCrewChannelIsWrittenFirst() async throws {
        // Spec 13.3 "Order is normative": 120 s must survive the boot after the commit.
        let rig = await SimRig.make(.factory, crew: crewKey)
        let executor = NodeConfigExecutor(session: rig.session, clock: rig.clock)
        await rig.startAndWaitReady()
        let before = try await executor.check(crewKey: crewKey, options: options)
        XCTAssertTrue(before.differs.contains("position.position_broadcast_secs"), "3600 s on the factory node")
        let applied = try await rig.driving { [crewKey, options] in
            try await executor.apply(crewKey: crewKey, options: options)
        }
        XCTAssertTrue(applied.remaining.isEmpty, "\(applied.remaining)")
        await rig.stop()
    }

    func testConfiguredNodePassesCheckAndTheSendGateIsOpen() async throws {
        let rig = await SimRig.make(.configured(crewKey, blePin: SimRig.pin), crew: crewKey)
        let executor = NodeConfigExecutor(session: rig.session, clock: rig.clock)
        await rig.startAndWaitReady()
        let report = try await executor.check(crewKey: crewKey, options: options)
        XCTAssertTrue(report.differs.isEmpty, "\(report.differs)")
        XCTAssertTrue(report.isConfigured)
        let matches = await rig.session.crewMatchHolds()
        XCTAssertEqual(matches, true)
        // Applying again writes nothing.
        let applied = try await rig.driving { [crewKey, options] in
            try await executor.apply(crewKey: crewKey, options: options)
        }
        XCTAssertTrue(applied.written.isEmpty, "\(applied.written)")
        XCTAssertTrue(rig.node.adminMessages.isEmpty)
        await rig.stop()
    }

    func testAConfiguredNodeWithAnotherPinDiffersOnlyInThePin() async throws {
        let rig = await SimRig.make(.configured(crewKey, blePin: SimRig.pin), crew: crewKey)
        let executor = NodeConfigExecutor(session: rig.session, clock: rig.clock)
        await rig.startAndWaitReady()
        let report = try await executor.check(crewKey: crewKey, options: NodeConfigOptions(blePin: SimRig.pin + 1))
        XCTAssertEqual(report.differs, ["bluetooth.fixed_pin"])
        await rig.stop()
    }

    func testAnotherCrewsNodeIsNotConfiguredForThisCrewAndWritesNothing() async throws {
        let rig = await SimRig.make(.otherCrew, crew: crewKey)
        let executor = NodeConfigExecutor(session: rig.session, clock: rig.clock)
        await rig.startAndWaitReady()
        let matches = await rig.session.crewMatchHolds()
        XCTAssertEqual(matches, false)
        let removal = await sessionThrownError { try await executor.removeExtraChannels(crewKey: self.crewKey) }
        XCTAssertEqual(removal as? NodeConfigError, .notConfiguredForCrew)
        XCTAssertTrue(rig.node.adminMessages.isEmpty)

        // An engine text is held, not written (spec 13.5).
        let engine = DeliveryEngine(
            cipher: CrewCipher(crewKey: crewKey), sender: rig.session, store: InMemoryDeliveryStore(), clock: rig.clock)
        await engine.start()
        let message = try await engine.send(text: "held")
        await rig.drive(maxSteps: 60) { false }
        XCTAssertTrue(rig.node.packets(port: .privateApp).isEmpty)
        let record = await engine.message(msgId: message.msgId)
        XCTAssertEqual(record?.state, .queued)
        XCTAssertEqual(record?.attempts, 0)
        await engine.stop()
        await rig.stop()
    }

    // MARK: SOS

    func testSOSOnTheSimulatedNodeWritesOneTextOnThePublicChannelAndRemovesIt() async throws {
        let rig = await SimRig.make(.configured(crewKey, blePin: SimRig.pin), crew: crewKey)
        let executor = NodeConfigExecutor(session: rig.session, clock: rig.clock)
        await rig.startAndWaitReady()
        XCTAssertEqual(rig.node.sosWrittenCount, 0)
        let report = try await rig.driving { try await executor.sendSOS("help here") }
        XCTAssertTrue(report.sent, "\(report)")
        XCTAssertTrue(report.channelRemoved, "\(report)")
        XCTAssertEqual(rig.node.sosWrittenCount, 1)
        XCTAssertEqual(rig.node.sosTexts, ["help here"])
        let texts = rig.node.packets(port: .textMessageApp)
        XCTAssertEqual(texts.count, 1)
        XCTAssertEqual(texts.first?.channel, 1)
        XCTAssertEqual(texts.first?.to, MeshKit.broadcastNode)
        XCTAssertEqual(rig.node.enabledChannelIndexes, [0], "the public channel is gone again")
        XCTAssertTrue(rig.node.packets(port: .privateApp).isEmpty, "no envelope went near the public channel")
        await rig.stop()
    }

    func testATextOnADisabledChannelIsRefusedAndNotCountedAsAnSOS() async throws {
        let rig = await SimRig.make(.configured(crewKey, blePin: SimRig.pin), crew: crewKey)
        await rig.startAndWaitReady()
        let id = try await rig.send(port: .textMessageApp, payload: Data("x".utf8), channel: 1)
        await rig.senderEvents.wait { $0.contains { if case .result(id, .rejectedByNode(code: 6)) = $0 { return true } else { return false } } }
        XCTAssertEqual(rig.senderEvents.outcomes(for: id), [.rejectedByNode(code: 6)])
        XCTAssertEqual(rig.node.sosWrittenCount, 0)
        await rig.stop()
    }

    // MARK: Raw admin

    func testTheSessionPasskeyComesBackInAGetConfigResponse() async throws {
        let rig = await SimRig.make(.configured(crewKey, blePin: SimRig.pin), crew: crewKey)
        await rig.startAndWaitReady()
        var request = AdminMessage()
        request.getConfigRequest = .sessionkeyConfig
        _ = try await rig.send(port: .adminApp, payload: try request.serializedData(), to: SimulatedNode.ownNodeNum)
        await rig.received.wait { $0.contains { $0.portNum == Int(PortNum.adminApp.rawValue) } }
        let packet = try XCTUnwrap(rig.received.items.first { $0.portNum == Int(PortNum.adminApp.rawValue) })
        XCTAssertEqual(packet.from, SimulatedNode.ownNodeNum)
        let response = try AdminMessage(serializedBytes: packet.payload)
        XCTAssertEqual(response.sessionPasskey.count, 8)
        guard case .getConfigResponse? = response.payloadVariant else { return XCTFail("\(response)") }
        await rig.stop()
    }

    func testARebootBeforeTheCommitDropsTheTransaction() async throws {
        let rig = await SimRig.make(.configured(crewKey, blePin: SimRig.pin), crew: crewKey)
        await rig.startAndWaitReady()
        let owner = SimulatedNode.ownNodeNum
        var begin = AdminMessage()
        begin.beginEditSettings = true
        _ = try await rig.send(port: .adminApp, payload: try begin.serializedData(), to: owner)
        var lora = Config()
        lora.lora = rig.node.state.firmware.lora
        lora.lora.hopLimit = 7
        var write = AdminMessage()
        write.setConfig = lora
        _ = try await rig.send(port: .adminApp, payload: try write.serializedData(), to: owner)
        XCTAssertTrue(rig.node.isInTransaction)
        XCTAssertEqual(rig.node.state.firmware.lora.hopLimit, 7)
        XCTAssertEqual(rig.node.settingIdsWritten, ["lora.hop_limit"])

        var reboot = AdminMessage()
        reboot.rebootSeconds = 2
        _ = try await rig.send(port: .adminApp, payload: try reboot.serializedData(), to: owner)
        XCTAssertEqual(rig.node.rebootCount, 1, "not yet: 2 s on the clock")
        await rig.clock.waitForSleepers()
        let reconnected = await rig.drive { rig.node.wantConfigNonces.count >= 2 }
        XCTAssertTrue(reconnected)
        XCTAssertEqual(rig.node.rebootCount, 2)
        XCTAssertFalse(rig.node.isInTransaction)
        XCTAssertEqual(rig.node.state.firmware.lora.hopLimit, 3, "the unsaved write is gone")
        await rig.stop()
    }

    func testAWriteOutsideATransactionSavesAndRebootsLikeACommit() async throws {
        let rig = await SimRig.make(.configured(crewKey, blePin: SimRig.pin), crew: crewKey)
        await rig.startAndWaitReady()
        var module = ModuleConfig()
        module.telemetry = rig.node.state.firmware.telemetry
        module.telemetry.deviceUpdateInterval = 900
        var write = AdminMessage()
        write.setModuleConfig = module
        _ = try await rig.send(port: .adminApp, payload: try write.serializedData(), to: SimulatedNode.ownNodeNum)
        XCTAssertEqual(rig.node.rebootCount, 2)
        XCTAssertEqual(rig.node.settingIdsWritten, ["telemetry.device_update_interval"])
        let reconnected = await rig.drive { rig.node.wantConfigNonces.count >= 2 }
        XCTAssertTrue(reconnected)
        XCTAssertEqual(rig.node.state.firmware.telemetry.deviceUpdateInterval, 900, "saved")
        await rig.stop()
    }
}
