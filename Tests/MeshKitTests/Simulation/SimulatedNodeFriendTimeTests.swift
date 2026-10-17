import Foundation
import XCTest
@testable import MeshKit

/// `Friend.positionTimeMs`: the handshake's node-info dump says when a friend's position was
/// taken, not "now", so the host's NodeDB age is right.
final class SimulatedNodeFriendTimeTests: XCTestCase {
    private let num: UInt32 = 0x51A0_1001
    private let fix = SimulatedNode.Fix(lat: 37.8, lng: -122.4)

    private func friend(position: SimulatedNode.Fix?, positionTimeMs: Int64?) -> SimulatedNode.Friend {
        SimulatedNode.Friend(
            nodeNum: num, longName: "Sim Alex", shortName: "ALX1", position: position, positionTimeMs: positionTimeMs)
    }

    func testAFriendWithAPositionTimeIsDumpedWithThatTime() async throws {
        let rig = await SimRig.make(friends: [])
        rig.node.setFriends([friend(position: fix, positionTimeMs: rig.clock.nowMs() - 600_000)])
        await rig.startAndWaitReady()
        let node = await rig.meshNode(num)
        XCTAssertEqual(node?.lastHeardMs, rig.clock.nowMs() - 600_000)
        XCTAssertEqual(try XCTUnwrap(node?.position).fixTimeMs, rig.clock.nowMs() - 600_000)
        await rig.stop()
    }

    /// Regression pin: no time known, so the dump keeps stamping "now".
    func testAFriendWithAPositionButNoTimeIsStampedNow() async throws {
        let rig = await SimRig.make(friends: [friend(position: fix, positionTimeMs: nil)])
        await rig.startAndWaitReady()
        let node = await rig.meshNode(num)
        XCTAssertEqual(node?.lastHeardMs, rig.clock.nowMs())
        XCTAssertEqual(try XCTUnwrap(node?.position).fixTimeMs, rig.clock.nowMs())
        await rig.stop()
    }

    func testMoveFriendRecordsWhenItMovedAndALaterConnectReportsIt() async throws {
        let rig = await SimRig.make(friends: [friend(position: fix, positionTimeMs: nil)])
        let movedAt = rig.clock.nowMs()
        rig.node.moveFriend(num, to: 37.9, -122.5)
        XCTAssertEqual(rig.node.friends.first?.positionTimeMs, movedAt)
        await rig.clock.advance(byMs: 900_000)
        await rig.startAndWaitReady()
        let node = await rig.meshNode(num)
        XCTAssertEqual(node?.lastHeardMs, movedAt)
        XCTAssertEqual(try XCTUnwrap(node?.position).fixTimeMs, movedAt)
        XCTAssertNotEqual(movedAt, rig.clock.nowMs())
        await rig.stop()
    }

    /// Without a position there is no fix time to report; the friend still counts as heard now.
    func testAFriendWithoutAPositionKeepsLastHeardNow() async throws {
        let rig = await SimRig.make(friends: [])
        rig.node.setFriends([friend(position: nil, positionTimeMs: rig.clock.nowMs() - 600_000)])
        await rig.startAndWaitReady()
        let node = await rig.meshNode(num)
        XCTAssertEqual(node?.lastHeardMs, rig.clock.nowMs())
        XCTAssertNil(node?.position)
        await rig.stop()
    }
}
