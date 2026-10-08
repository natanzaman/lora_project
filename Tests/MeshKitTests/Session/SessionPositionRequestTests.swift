import Foundation
import MeshProto
import XCTest
@testable import MeshKit

/// The app's "where are you" ping is the node's own position request (N4): an empty POSITION_APP
/// packet to one node with `want_response`. It is a direct packet, so the send gate (spec 13.5)
/// applies to it like to any other. No real node: UNVERIFIED on hardware (docs/hardware.md step 5).
final class SessionPositionRequestTests: XCTestCase {
    private let crewKey = try! CrewKey(bytes: Data((0..<32).map { UInt8($0) }))

    /// Channel 0 is the crew's PRIMARY channel, plus SECONDARY channels at `extras`.
    private func makeRig(extras: [Int] = []) async -> SessionRig {
        let rig = await SessionRig.make()
        rig.node.emulatesAdmin = true
        var fw = rig.node.firmware
        fw.channels[0] = Channel()
        NodeConfigStep.apply(
            NodeConfigChannelWrite(
                index: 0, role: .primary, name: crewKey.channelName, psk: crewKey.channelPSK, positionPrecision: 32),
            to: &fw.channels[0])
        for i in extras {
            fw.channels[i].role = .secondary
            fw.channels[i].settings.name = "x\(i)"
            fw.channels[i].settings.psk = Data([0x01])
        }
        rig.node.firmware = fw
        await rig.session.requireCrew(crewKey)
        return rig
    }

    func testFactoryShapeOfTheRequest() {
        let request = OutgoingPacket.positionRequest(to: Fixtures.friendNodeNum)
        XCTAssertEqual(request.portNum, Int(PortNum.positionApp.rawValue))
        XCTAssertEqual(request.portNum, 3)
        XCTAssertTrue(request.payload.isEmpty)
        XCTAssertEqual(request.to, Fixtures.friendNodeNum)
        XCTAssertEqual(request.channel, 0)
        XCTAssertFalse(request.wantAck)
        XCTAssertTrue(request.wantResponse)
        XCTAssertEqual(request.hopLimit, MeshKit.defaultHopLimit)
        let custom = OutgoingPacket.positionRequest(to: 7, channel: 2, hopLimit: 5)
        XCTAssertEqual([custom.channel, custom.hopLimit, UInt32(custom.to)], [2, 5, 7])
        XCTAssertFalse(OutgoingPacket(payload: Data()).wantResponse, "off by default")
    }

    /// `want_response` and `to` reach the wire; nothing else about the packet asks for an ack.
    func testTheRequestIsWrittenWithWantResponseAndTo() async throws {
        let rig = await makeRig()
        await rig.startAndWaitReady()
        let id = try await rig.session.send(.positionRequest(to: Fixtures.friendNodeNum))
        let sent = try XCTUnwrap(rig.node.packetsReceived.last)
        XCTAssertEqual(sent.id, id)
        XCTAssertEqual(sent.to, Fixtures.friendNodeNum)
        XCTAssertEqual(sent.channel, 0)
        XCTAssertEqual(sent.decoded.portnum, .positionApp)
        XCTAssertTrue(sent.decoded.payload.isEmpty)
        XCTAssertTrue(sent.decoded.wantResponse)
        XCTAssertFalse(sent.wantAck)
        await rig.stop()
    }

    func testAPacketWithoutTheFlagDoesNotAskForAnAnswer() async throws {
        let rig = await makeRig()
        await rig.startAndWaitReady()
        _ = try await rig.session.send(OutgoingPacket(
            portNum: Int(PortNum.positionApp.rawValue), payload: Data(), to: Fixtures.friendNodeNum))
        XCTAssertFalse(try XCTUnwrap(rig.node.packetsReceived.last).decoded.wantResponse)
        await rig.stop()
    }

    /// A node that is not this crew's: the send gate refuses the request and nothing is written.
    func testNodeNotConfiguredForTheCrewRefusesTheRequest() async throws {
        let rig = await SessionRig.make()
        rig.node.emulatesAdmin = true
        await rig.session.requireCrew(crewKey)
        await rig.startAndWaitReady()
        let request = OutgoingPacket.positionRequest(to: Fixtures.friendNodeNum)
        let refusal = await rig.session.sendRefusal(for: request)
        XCTAssertEqual(refusal, .notConfiguredForCrew)
        let error = await sessionThrownError { try await rig.session.send(request) }
        XCTAssertEqual(error as? PacketSendError, .notConfiguredForCrew)
        XCTAssertTrue(rig.node.packetsReceived.isEmpty)
        await rig.stop()
    }

    /// While the SOS channel exists the firmware could send a direct packet on it (spec 13.5).
    func testWhileAnExtraChannelExistsTheRequestIsRefused() async throws {
        let rig = await makeRig(extras: [1])
        await rig.startAndWaitReady()
        let request = OutgoingPacket.positionRequest(to: Fixtures.friendNodeNum)
        let refusal = await rig.session.sendRefusal(for: request)
        XCTAssertEqual(refusal, .extraChannelEnabled)
        let error = await sessionThrownError { try await rig.session.send(request) }
        XCTAssertEqual(error as? PacketSendError, .extraChannelEnabled)
        XCTAssertTrue(rig.node.packetsReceived.isEmpty)
        await rig.stop()
    }

    /// A restarting node writes nothing either (spec 13.4).
    func testWhileTheNodeRestartsTheRequestIsRefused() async throws {
        let rig = await makeRig()
        await rig.startAndWaitReady()
        await rig.session.holdSends(node: rig.ownNum)
        let error = await sessionThrownError { try await rig.session.send(.positionRequest(to: Fixtures.friendNodeNum)) }
        XCTAssertEqual(error as? PacketSendError, .nodeRestarting)
        XCTAssertTrue(rig.node.packetsReceived.isEmpty)
        await rig.stop()
    }
}
