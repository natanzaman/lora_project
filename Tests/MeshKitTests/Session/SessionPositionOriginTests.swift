import XCTest
import MeshProto
@testable import MeshKit

/// Where each position comes from (`PositionOrigin`) and the NodeDB replay on subscribe.
private let friendA: UInt32 = 0x0000_00AA  // below our own number, so "own first" is not just sort order
private let friendB: UInt32 = 0x3333_0003

final class SessionPositionOriginTests: XCTestCase {
    private func hear(_ rig: SessionRig, _ message: FromRadio) {
        rig.emit(rig.node.hear(message))
    }

    private func dumpRig() async -> SessionRig {
        let rig = await SessionRig.make()
        rig.node.ownPosition = Fixtures.position(latI: 100_000_000, lngI: 100_000_000, time: 1_700_000_100)
        rig.node.otherNodes = [
            Fixtures.nodeInfo(num: friendB, position: Fixtures.position(latI: 300_000_000, lngI: 300_000_000)),
            Fixtures.nodeInfo(num: friendA, position: Fixtures.position(latI: 200_000_000, lngI: 200_000_000)),
            Fixtures.nodeInfo(num: 0x4444_0004),  // no position: nothing to replay
        ]
        await rig.startAndWaitReady()
        return rig
    }

    func testHandshakeDumpPositionIsNodeInfo() async throws {
        let rig = await dumpRig()
        await sessionWaitFor { rig.positionStream.items.count >= 1 }
        XCTAssertEqual(rig.positionStream.items.map(\.origin), [.nodeInfo])
        XCTAssertEqual(rig.positionStream.items.first?.nodeNum, Fixtures.ownNodeNum)
        let me = await rig.session.nodes().first { $0.isMe }
        XCTAssertEqual(me?.position?.origin, .nodeInfo)
        await rig.stop()
    }

    func testLiveNodeInfoPushIsNodeInfo() async throws {
        let rig = await SessionRig.make()
        await rig.startAndWaitReady()
        hear(rig, Fixtures.nodeInfo(num: friendB, position: Fixtures.position(latI: 50_000_000, lngI: 60_000_000)))
        await sessionWaitFor { rig.positionStream.items.contains { $0.nodeNum == friendB } }
        XCTAssertEqual(rig.positionStream.items.filter { $0.nodeNum == friendB }.map(\.origin), [.nodeInfo])
        await rig.stop()
    }

    func testPositionPacketIsPacket() async throws {
        let rig = await SessionRig.make()
        await rig.startAndWaitReady()
        hear(rig, Fixtures.positionPacket(from: friendB, id: 41))
        await sessionWaitFor { rig.positionStream.items.contains { $0.nodeNum == friendB } }
        XCTAssertEqual(rig.positionStream.items.filter { $0.nodeNum == friendB }.map(\.origin), [.packet])
        let node = await rig.session.nodes().first { $0.num == friendB }
        XCTAssertEqual(node?.position?.origin, .packet)
        await rig.stop()
    }

    func testReplayCurrentReplaysNodeDBOwnFirstThenLive() async throws {
        let rig = await dumpRig()
        // A friend's NodeDB position replaced by a live packet is replayed too (as `.replayed`).
        hear(rig, Fixtures.positionPacket(from: friendB, id: 42, latI: 310_000_000, lngI: 310_000_000))
        await sessionWaitFor { rig.positionStream.items.contains { $0.nodeNum == friendB } }

        let replay = SessionCollector(await rig.session.positions(replayCurrent: true))
        hear(rig, Fixtures.positionPacket(from: friendA, id: 43, latI: 210_000_000, lngI: 210_000_000))
        await sessionWaitFor { replay.items.count >= 4 }
        let items = replay.items
        XCTAssertEqual(items.map(\.nodeNum), [Fixtures.ownNodeNum, friendA, friendB, friendA])
        XCTAssertEqual(items.map(\.origin), [.replayed, .replayed, .replayed, .packet])
        XCTAssertEqual(items[0].lat, 10, accuracy: 1e-9)
        XCTAssertEqual(items[0].fixTimeMs, 1_700_000_100_000)
        XCTAssertEqual(items[1].lat, 20, accuracy: 1e-9)
        XCTAssertEqual(items[2].lat, 31, accuracy: 1e-9)
        XCTAssertEqual(items[3].lat, 21, accuracy: 1e-9)
        // The NodeDB itself keeps the real origin.
        let a = await rig.session.nodes().first { $0.num == friendB }
        XCTAssertEqual(a?.position?.origin, .packet)
        await rig.stop()
    }

    func testReplayCurrentFalseReplaysNothing() async throws {
        let rig = await dumpRig()
        let live = SessionCollector(await rig.session.positions(replayCurrent: false))
        let defaulted = SessionCollector(await rig.session.positions())
        hear(rig, Fixtures.positionPacket(from: friendA, id: 44))
        await sessionWaitFor { live.items.count >= 1 && defaulted.items.count >= 1 }
        await rig.settle()
        XCTAssertEqual(live.items.map(\.nodeNum), [friendA])
        XCTAssertEqual(live.items.map(\.origin), [.packet])
        XCTAssertEqual(defaulted.items, live.items)
        await rig.stop()
    }

    func testPositionArrivingAsWeSubscribeAppearsExactlyOnce() async throws {
        let rig = await SessionRig.make()
        await rig.startAndWaitReady()
        // Not awaited: the packet is handled just before or just after the subscribe, never in between.
        hear(rig, Fixtures.positionPacket(from: friendB, id: 45, latI: 400_000_000, lngI: 400_000_000))
        let replay = SessionCollector(await rig.session.positions(replayCurrent: true))
        await sessionWaitFor { replay.items.contains { $0.nodeNum == friendB } }
        // A later packet marks the end, so nothing of the first is still in flight.
        hear(rig, Fixtures.positionPacket(from: friendA, id: 46))
        await sessionWaitFor { replay.items.contains { $0.nodeNum == friendA } }
        XCTAssertEqual(replay.items.filter { $0.nodeNum == friendB }.count, 1)
        await rig.stop()
    }

    // F40-FR-7
    func testReplayedLivePacketKeepsTheTrustedTimeItHad() async throws {
        let rig = await SessionRig.make()
        await rig.startAndWaitReady()
        hear(rig, Fixtures.positionPacket(from: friendB, id: 47, time: 0))
        await sessionWaitFor { rig.positionStream.items.contains { $0.nodeNum == friendB } }
        let live = try XCTUnwrap(rig.positionStream.items.first { $0.nodeNum == friendB })
        let liveTrusted = try XCTUnwrap(live.trustedFixTimeMs)

        let replay = SessionCollector(await rig.session.positions(replayCurrent: true))
        await sessionWaitFor { replay.items.contains { $0.nodeNum == friendB } }
        let replayed = try XCTUnwrap(replay.items.first { $0.nodeNum == friendB })
        XCTAssertEqual(replayed.origin, .replayed)
        XCTAssertEqual(replayed.trustedFixTimeMs, liveTrusted)
        await rig.stop()
    }

    // F40-FR-7: a live stamp clamped to the arrival (rule 10) must not read "last seen <old>" once replayed.
    func testReplayedLivePacketWithAnImplausibleStampKeepsTheCheckedTimeItHad() async throws {
        let rig = await SessionRig.make()
        await rig.startAndWaitReady()
        // A node clock a day behind the phone's.
        let stale = UInt32(rig.clock.nowMs() / 1000) - 86_400
        hear(rig, Fixtures.positionPacket(from: friendB, id: 48, time: stale))
        await sessionWaitFor { rig.positionStream.items.contains { $0.nodeNum == friendB } }
        let live = try XCTUnwrap(rig.positionStream.items.first { $0.nodeNum == friendB })
        let now = rig.clock.nowMs()
        XCTAssertEqual(live.checkedFixTimeMs(nowMs: now), live.receivedAtMs, "clamped to the arrival live")

        let replay = SessionCollector(await rig.session.positions(replayCurrent: true))
        await sessionWaitFor { replay.items.contains { $0.nodeNum == friendB } }
        let replayed = try XCTUnwrap(replay.items.first { $0.nodeNum == friendB })
        XCTAssertEqual(replayed.origin, .replayed)
        XCTAssertEqual(replayed.checkedFixTimeMs(nowMs: now), live.checkedFixTimeMs(nowMs: now))
        await rig.stop()
    }
}
