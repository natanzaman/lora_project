import Foundation
import MeshProto
import XCTest
@testable import MeshKit

/// Phase 0 "Requests for the code chat" items 1 and 2: our own broadcasts come back
/// to the client, and undecryptable packets carry a channel hash, not an index.
final class SessionEchoTests: XCTestCase {
    /// A's own POSITION_APP as Phase 0 saw it: from my node, hop_start 3, no rx_snr.
    func testOwnPositionEchoIsMyPositionAndMarkedAsMine() async throws {
        let rig = await SessionRig.make()
        await rig.startAndWaitReady()
        let source = NodeLocationSource(
            positions: { await rig.session.positions() }, myNodeNum: { await rig.session.myNode()?.nodeNum })
        let fixes = SessionCollector(await source.fixes())
        await source.start()

        rig.emit([.fromRadio(Fixtures.positionPacket(
            from: rig.ownNum, id: 0x0100_0101, latI: 515_000_000, lngI: -1_000_000, hopLimit: 3, hopStart: 3,
            rxSnr: 0, rxRssi: nil))])
        await rig.received.waitForCount(1)
        let echo = try XCTUnwrap(rig.received.items.first)
        XCTAssertTrue(echo.isFromMe)
        XCTAssertEqual(echo.hopsAway, 0)
        await fixes.waitForCount(1)
        XCTAssertEqual(fixes.items.first?.lat ?? 0, 51.5, accuracy: 1e-6)
        let me = await rig.session.nodes().first { $0.isMe }
        XCTAssertNil(me?.snr, "a local echo carries no radio metrics")
        await source.stop()
    }

    func testFriendPacketIsNotMarkedAsMine() async throws {
        let rig = await SessionRig.make()
        await rig.startAndWaitReady()
        rig.emit(rig.node.inject(from: Fixtures.friendNodeNum))
        await rig.received.waitForCount(1)
        XCTAssertEqual(rig.received.items.first?.isFromMe, false)
    }

    /// Phase 0 observed channel values 157 and 165: hashes of channels the node
    /// could not decrypt. They must not reach anything that reads `channel` as an index.
    func testUndecryptablePacketsWithAChannelHashAreDropped() async throws {
        let rig = await SessionRig.make()
        await rig.startAndWaitReady()
        rig.emit([
            .fromRadio(Fixtures.encryptedPacket(id: 0x0100_0201, channel: 157)),
            .fromRadio(Fixtures.encryptedPacket(id: 0x0100_0202, channel: 165)),
        ])
        await rig.events.waitForLog("ignored packet 16777730")
        rig.emit(rig.node.inject(from: Fixtures.friendNodeNum, id: 0x0100_0203))
        await rig.received.waitForCount(1)
        XCTAssertEqual(rig.received.items.map(\.id), [0x0100_0203])
        XCTAssertTrue(rig.positionStream.items.isEmpty)
        XCTAssertTrue(rig.events.hasLog(containing: "ignored packet 16777729"))
    }
}
