import Foundation
import MeshProto
import XCTest
@testable import MeshKit

/// `Session.send(_:expectingNode:)`: an admin packet addressed to a node is written only
/// while the session is ready on that node (the discard reboot of spec 13.4 must not go
/// out as a remote admin packet through another node).
final class SessionNodePinnedSendTests: XCTestCase {
    private func admin(to node: UInt32) -> OutgoingPacket {
        OutgoingPacket(portNum: Int(PortNum.adminApp.rawValue), payload: Data([0x08, 0x02]), to: node)
    }

    func testRefusesWhenTheSessionIsReadyOnAnotherNode() async throws {
        let rig = await SessionRig.make()
        await rig.startAndWaitReady()
        let before = rig.sentPackets.count
        let error = await sessionThrownError { try await rig.session.send(self.admin(to: 0x2222_0002), expectingNode: 0x2222_0002) }
        XCTAssertEqual(error as? PacketSendError, .notReady, "ready on \(rig.ownNum), not on the node it was meant for")
        XCTAssertEqual(rig.sentPackets.count, before, "nothing was written")
    }

    func testWritesWhenTheSessionIsReadyOnThatNode() async throws {
        let rig = await SessionRig.make()
        await rig.startAndWaitReady()
        let id = try await rig.session.send(admin(to: rig.ownNum), expectingNode: rig.ownNum)
        XCTAssertNotEqual(id, 0)
        XCTAssertEqual(rig.sentPackets.last?.id, id)
    }

    func testRefusesWhileNotReady() async throws {
        let rig = await SessionRig.make()
        let error = await sessionThrownError { try await rig.session.send(self.admin(to: rig.ownNum), expectingNode: rig.ownNum) }
        XCTAssertEqual(error as? PacketSendError, .notReady)
    }
}
