import Foundation
import MeshProto
import XCTest
@testable import MeshKit

/// The simulated node's GPS: every `NodeGpsState` through a real `Session`, and the one-field
/// change `Check node` then `Apply` makes. UNVERIFIED against a real node.
final class SimulatedNodeGpsTests: XCTestCase {
    private let crewKey = SimRig.crewKey
    private var options: NodeConfigOptions { NodeConfigOptions(blePin: SimRig.pin) }

    private func gpsState(_ rig: SimRig) async -> NodeGpsState {
        let raw = await rig.session.nodeGpsModeRaw()
        let own = await rig.meshNode(SimulatedNode.ownNodeNum)?.position
        return NodeGpsState.make(rawGpsMode: raw, ownPosition: own, nowMs: rig.clock.nowMs())
    }

    // MARK: States through a session

    func testGpsOffGivesOffEvenWithAPosition() async {
        let rig = await SimRig.make()
        rig.node.setGpsMode(.disabled)
        rig.node.setOwnPosition(lat: 37.7, lng: -122.4, satsInView: 5)
        await rig.startAndWaitReady()
        let state = await gpsState(rig)
        XCTAssertEqual(state, .off)
        await rig.stop()
    }

    func testGpsOnWithoutAPositionGivesNoFix() async {
        let rig = await SimRig.make()
        await rig.startAndWaitReady()
        let state = await gpsState(rig)
        XCTAssertEqual(state, .onNoFix, "a fresh node has GPS on and no position")
        await rig.stop()
    }

    func testClearingThePositionGivesNoFixAtTheNextHandshake() async {
        let rig = await SimRig.make()
        rig.node.setOwnPosition(lat: 37.7, lng: -122.4)
        rig.node.clearOwnPosition()
        await rig.startAndWaitReady()
        let state = await gpsState(rig)
        XCTAssertEqual(state, .onNoFix)
        await rig.stop()
    }

    func testAZeroZeroBroadcastOnALiveLinkIsSentAndIgnoredByTheSession() async throws {
        let rig = await SimRig.make()
        await rig.startAndWaitReady()
        rig.node.clearOwnPosition()
        await rig.received.wait { $0.contains { $0.portNum == Int(PortNum.positionApp.rawValue) } }
        let packet = try XCTUnwrap(rig.received.items.first { $0.portNum == Int(PortNum.positionApp.rawValue) })
        let position = try Position(serializedBytes: packet.payload)
        XCTAssertEqual(position.latitudeI, 0)
        XCTAssertEqual(position.longitudeI, 0)
        let state = await gpsState(rig)
        XCTAssertEqual(state, .onNoFix)
        await rig.stop()
    }

    func testGpsOnWithAFixCarriesSatellitesAndAge() async {
        let rig = await SimRig.make()
        rig.node.setOwnPosition(lat: 37.7, lng: -122.4, satsInView: 7)
        await rig.startAndWaitReady()
        let state = await gpsState(rig)
        XCTAssertEqual(state, .onFix(sats: 7, fixAgeMs: 0, ageIsSendTime: true))
        await rig.clock.advance(byMs: 120_000)
        let later = await gpsState(rig)
        XCTAssertEqual(later, .onFix(sats: 7, fixAgeMs: 120_000, ageIsSendTime: true))
        XCTAssertEqual(later.crewCardLine, "GPS on, position sent 2 min ago, 7 satellites")
        await rig.stop()
    }

    func testAFixWithoutASatelliteCountHasNoSats() async {
        let rig = await SimRig.make()
        rig.node.setOwnPosition(lat: 37.7, lng: -122.4)
        await rig.startAndWaitReady()
        let state = await gpsState(rig)
        XCTAssertEqual(state, .onFix(sats: nil, fixAgeMs: 0, ageIsSendTime: true))
        await rig.stop()
    }

    func testALiveFixWithSatellitesReachesTheSession() async {
        let rig = await SimRig.make()
        await rig.startAndWaitReady()
        rig.node.setOwnPosition(lat: 37.7, lng: -122.4, satsInView: 9)
        await sessionWaitFor { await rig.meshNode(SimulatedNode.ownNodeNum)?.position?.satsInView == 9 }
        let state = await gpsState(rig)
        XCTAssertEqual(state, .onFix(sats: 9, fixAgeMs: 0, ageIsSendTime: true))
        await rig.stop()
    }

    func testNoGpsHardwareGivesNotPresent() async {
        let rig = await SimRig.make()
        rig.node.setGpsMode(.notPresent)
        await rig.startAndWaitReady()
        let state = await gpsState(rig)
        XCTAssertEqual(state, .notPresent)
        await rig.stop()
    }

    // MARK: The node's side

    func testTheGpsModeSurvivesARebootLikeATriplePress() async {
        let rig = await SimRig.make()
        rig.node.setGpsMode(.disabled)
        XCTAssertEqual(rig.node.gpsMode, .disabled)
        await rig.startAndWaitReady()
        rig.node.restart(.dropLink)
        await rig.drive { rig.node.wantConfigNonces.count >= 2 }
        await rig.waitReady()
        let state = await gpsState(rig)
        XCTAssertEqual(state, .off)
        await rig.stop()
    }

    func testTheSavedCopyOfAnOpenTransactionTakesTheModeToo() {
        var firmware = SimulatedFirmware.factory()
        _ = firmware.apply({ var m = AdminMessage(); m.beginEditSettings = true; return m }())
        XCTAssertNotNil(firmware.saved)
        firmware.setGpsMode(.disabled)
        firmware.reboot()  // the open transaction is dropped; flash holds the triple press
        XCTAssertEqual(firmware.position.gpsMode, .disabled)

        var plain = SimulatedFirmware.factory()
        _ = plain.apply({ var m = AdminMessage(); m.beginEditSettings = true; return m }())
        plain.position.gpsMode = .disabled  // RAM only: a reboot undoes it
        plain.reboot()
        XCTAssertEqual(plain.position.gpsMode, .enabled)
    }

    func testPacketsWithoutASatelliteCountAreUnchanged() throws {
        let now: Int64 = 1_700_000_000_000
        var expected = Position()
        expected.latitudeI = 377_000_000
        expected.longitudeI = -1_224_000_000
        expected.altitude = 10
        expected.time = UInt32(now / 1000)
        expected.precisionBits = 32
        let plain = SimulatedNode.protoPosition(SimulatedNode.Fix(lat: 37.7, lng: -122.4), nowMs: now)
        XCTAssertEqual(try plain.serializedData(), try expected.serializedData())
        XCTAssertEqual(plain.satsInView, 0)

        let counted = SimulatedNode.protoPosition(
            SimulatedNode.Fix(lat: 37.7, lng: -122.4, satsInView: 7), nowMs: now)
        XCTAssertEqual(counted.satsInView, 7)
        expected.satsInView = 7
        XCTAssertEqual(try counted.serializedData(), try expected.serializedData())
    }

    func testTheOwnPositionBroadcastWithoutSatsIsUnchangedOnTheWire() async throws {
        let rig = await SimRig.make()
        await rig.startAndWaitReady()
        rig.node.setOwnPosition(lat: 37.7, lng: -122.4)
        await rig.received.wait { $0.contains { $0.portNum == Int(PortNum.positionApp.rawValue) } }
        let packet = try XCTUnwrap(rig.received.items.first { $0.portNum == Int(PortNum.positionApp.rawValue) })
        let position = try Position(serializedBytes: packet.payload)
        XCTAssertEqual(position.satsInView, 0)
        XCTAssertEqual(position.latitudeI, 377_000_000)
        await rig.stop()
    }

    // MARK: Check node and Apply

    func testAConfiguredNodeWithGpsOffDiffersOnlyInGpsModeAndApplyTurnsItOn() async throws {
        let rig = await SimRig.make(.configured(crewKey, blePin: SimRig.pin), crew: crewKey)
        let executor = NodeConfigExecutor(session: rig.session, clock: rig.clock)
        rig.node.setGpsMode(.disabled)
        await rig.startAndWaitReady()
        let off = await gpsState(rig)
        XCTAssertEqual(off, .off)

        let report = try await executor.check(crewKey: crewKey, options: options)
        XCTAssertEqual(report.differs, ["position.gps_mode"])

        let applied = try await rig.driving { [crewKey, options] in
            try await executor.apply(crewKey: crewKey, options: options)
        }
        XCTAssertTrue(applied.isConfigured, "\(applied)")
        XCTAssertEqual(applied.written, ["begin_edit_settings", "set_config position", "commit_edit_settings"])
        XCTAssertEqual(nodeConfigAdminNames(rig.node.adminMessages), ["begin", "config position", "commit"])
        XCTAssertEqual(rig.node.settingIdsWritten, ["position.gps_mode"])
        XCTAssertEqual(rig.node.gpsMode, .enabled)

        await rig.waitReady()
        let on = await gpsState(rig)
        XCTAssertEqual(on, .onNoFix)
        await rig.stop()
    }
}
