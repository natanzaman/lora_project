import XCTest
import MeshProto
import SwiftProtobuf
@testable import MeshKit

private let friend: UInt32 = Fixtures.friendNodeNum  // not in the handshake's NodeDB
private let known: UInt32 = 0x3000_0001  // in the handshake's NodeDB (lastHeard 1_700_000_000, hops 0)

private func hear(_ rig: SessionRig, _ message: FromRadio) {
    rig.emit(rig.node.hear(message))
}

private func lookup(_ rig: SessionRig, _ num: UInt32) async -> MeshNode? {
    await rig.session.nodes().first { $0.num == num }
}

final class SessionReceiveTests: XCTestCase {
    private func readyRig() async -> SessionRig {
        let rig = await SessionRig.make()
        await rig.startAndWaitReady()
        return rig
    }

    // MARK: Positions

    func testFriendPositionPacketEmitsPositionAndUpdatesNode() async throws {
        let rig = await readyRig()
        await rig.advance(5_000)
        hear(rig, Fixtures.positionPacket(from: friend, id: 21, latI: 374_220_000, lngI: -1_220_840_000, altitude: 12, time: 1_700_000_000))
        await sessionWaitFor { rig.events.positions.count >= 1 }

        let p = try XCTUnwrap(rig.events.positions.first)
        XCTAssertEqual(p.nodeNum, friend)
        XCTAssertEqual(p.lat, 37.422, accuracy: 1e-9)
        XCTAssertEqual(p.lng, -122.084, accuracy: 1e-9)
        XCTAssertEqual(p.altitudeM, 12)
        XCTAssertEqual(p.fixTimeMs, 1_700_000_000_000)
        XCTAssertEqual(p.receivedAtMs, rig.clock.nowMs())
        XCTAssertEqual(p.precisionBits, 32)

        let node = try sessionUnwrap(await lookup(rig, friend))
        XCTAssertEqual(node.position, p)
        XCTAssertFalse(node.isMe)
        XCTAssertTrue(rig.events.nodeUpdates.contains { $0.num == friend && $0.position == p })
        // It is a data packet too.
        XCTAssertEqual(rig.events.packets.map(\.portNum), [PortNum.positionApp.rawValue])
        await rig.stop()
    }

    func testOwnPositionPacketIsAnnouncedForTheOwnNode() async throws {
        let rig = await readyRig()
        hear(rig, Fixtures.positionPacket(from: Fixtures.ownNodeNum, id: 22, latI: 100_000_000, lngI: 200_000_000))
        await sessionWaitFor { rig.events.positions.count >= 1 }
        XCTAssertEqual(rig.events.positions.first?.nodeNum, Fixtures.ownNodeNum)
        let me = try sessionUnwrap(await lookup(rig, Fixtures.ownNodeNum))
        XCTAssertTrue(me.isMe)
        XCTAssertEqual(me.position?.lat ?? 0, 10.0, accuracy: 1e-9)
        await rig.stop()
    }

    func testPositionWithoutFixIsIgnored() async throws {
        let rig = await readyRig()
        hear(rig, Fixtures.positionPacket(from: friend, id: 23, latI: 0, lngI: 0))
        await sessionWaitFor { !rig.events.packets.isEmpty }
        await rig.settle()
        XCTAssertTrue(rig.events.positions.isEmpty)
        XCTAssertTrue(rig.positionStream.items.isEmpty)
        let node = try sessionUnwrap(await lookup(rig, friend))  // it was still heard
        XCTAssertNil(node.position)
        XCTAssertNotNil(node.lastHeardMs)
        await rig.stop()
    }

    func testPositionsStreamIsIndependentPerCall() async throws {
        let rig = await readyRig()
        let second = SessionCollector(await rig.session.positions())
        hear(rig, Fixtures.positionPacket(from: friend, id: 24))
        hear(rig, Fixtures.positionPacket(from: Fixtures.ownNodeNum, id: 25))
        await sessionWaitFor { rig.positionStream.items.count >= 2 && second.items.count >= 2 }
        XCTAssertEqual(rig.positionStream.items.map(\.nodeNum), [friend, Fixtures.ownNodeNum])
        XCTAssertEqual(second.items, rig.positionStream.items)
        await rig.stop()
    }

    func testNewerPositionReplacesTheOlder() async throws {
        let rig = await readyRig()
        hear(rig, Fixtures.positionPacket(from: friend, id: 26, latI: 100_000_000, lngI: 100_000_000))
        hear(rig, Fixtures.positionPacket(from: friend, id: 27, latI: 200_000_000, lngI: 300_000_000))
        await sessionWaitFor { rig.events.positions.count >= 2 }
        let node = try sessionUnwrap(await lookup(rig, friend))
        XCTAssertEqual(node.position?.lat ?? 0, 20.0, accuracy: 1e-9)
        XCTAssertEqual(node.position?.lng ?? 0, 30.0, accuracy: 1e-9)
        await rig.stop()
    }

    // MARK: NodeInfo and telemetry packets

    func testNodeInfoPacketFillsTheUser() async throws {
        let rig = await readyRig()
        hear(rig, Fixtures.nodeInfoPacket(from: 0x5555, id: 31, longName: "Alice", shortName: "ALC"))
        await sessionWaitFor { rig.events.nodeUpdates.contains { $0.num == 0x5555 } }
        let node = try sessionUnwrap(await lookup(rig, 0x5555))
        XCTAssertEqual(node.user, MeshUser(id: "!00005555", longName: "Alice", shortName: "ALC", hwModel: "TBEAM"))
        XCTAssertEqual(rig.events.packets.map(\.portNum), [PortNum.nodeinfoApp.rawValue])
        await rig.stop()
    }

    func testTelemetryPacketUpdatesBattery() async throws {
        let rig = await readyRig()
        hear(rig, Fixtures.telemetryPacket(from: known, id: 32, batteryLevel: 55, voltage: 3.9))
        await sessionWaitFor { rig.events.nodeUpdates.contains { $0.num == known } }
        let node = try sessionUnwrap(await lookup(rig, known))
        XCTAssertEqual(node.batteryLevel, 55)
        XCTAssertEqual(node.voltage, 3.9)
        XCTAssertNotNil(node.user)  // merged into the handshake entry
        XCTAssertNil(node.channelUtilization)
        await rig.stop()
    }

    func testTelemetryWithUtilisationAndPoweredBattery() async throws {
        let rig = await readyRig()
        var metrics = DeviceMetrics()
        metrics.batteryLevel = 101
        metrics.channelUtilization = 20.5
        metrics.airUtilTx = 3.5
        var t = Telemetry()
        t.deviceMetrics = metrics
        hear(rig, Fixtures.meshPacket(from: friend, id: 33, portNum: .telemetryApp, payload: try t.serializedData()))
        await sessionWaitFor { rig.events.nodeUpdates.contains { $0.num == friend } }
        let node = try sessionUnwrap(await lookup(rig, friend))
        XCTAssertEqual(node.batteryLevel, 101)
        XCTAssertEqual(node.channelUtilization, 20.5)
        XCTAssertEqual(node.airUtilTx, 3.5)
        XCTAssertNil(node.voltage)  // not reported: not invented
        await rig.stop()
    }

    func testNonDeviceTelemetryLeavesBatteryAlone() async throws {
        let rig = await readyRig()
        hear(rig, Fixtures.telemetryPacket(from: friend, id: 34, batteryLevel: 60))
        var env = Telemetry()
        env.environmentMetrics.temperature = 21
        hear(rig, Fixtures.meshPacket(from: friend, id: 35, portNum: .telemetryApp, payload: try env.serializedData()))
        await sessionWaitFor { rig.events.packets.count >= 2 }
        await rig.settle()
        let node = try sessionUnwrap(await lookup(rig, friend))
        XCTAssertEqual(node.batteryLevel, 60)
        await rig.stop()
    }

    // MARK: Hops, SNR, last heard

    func testHopsSnrAndLastHeardFromPackets() async throws {
        let rig = await readyRig()
        hear(rig, Fixtures.privateAppPacket(from: friend, id: 41, hopLimit: 1, hopStart: 3, rxSnr: 7.25, rxTime: 1_700_000_500))
        await sessionWaitFor { rig.events.nodeUpdates.contains { $0.num == friend } }
        let node = try sessionUnwrap(await lookup(rig, friend))
        XCTAssertEqual(node.hopsAway, 2)
        XCTAssertEqual(node.snr, 7.25)
        XCTAssertEqual(node.lastHeardMs, 1_700_000_500_000)
        XCTAssertEqual(rig.events.nodeUpdates.last, node)
        await rig.stop()
    }

    func testLastHeardFallsBackToTheLocalClock() async throws {
        let rig = await readyRig()
        await rig.advance(7_000)
        hear(rig, Fixtures.privateAppPacket(from: friend, id: 42, rxTime: 0))
        await sessionWaitFor { rig.events.nodeUpdates.contains { $0.num == friend } }
        let node = try sessionUnwrap(await lookup(rig, friend))
        XCTAssertEqual(node.lastHeardMs, rig.clock.nowMs())
        XCTAssertEqual(rig.received.items.first?.receivedAtMs, rig.clock.nowMs())
        await rig.stop()
    }

    func testPacketWithoutHopStartDoesNotInventHops() async throws {
        let rig = await readyRig()
        hear(rig, Fixtures.privateAppPacket(from: friend, id: 43, hopLimit: 2, hopStart: 0))
        await sessionWaitFor { rig.events.nodeUpdates.contains { $0.num == friend } }
        let fresh = try sessionUnwrap(await lookup(rig, friend))
        XCTAssertNil(fresh.hopsAway)

        // An existing value is not clobbered either (handshake said 0 hops).
        hear(rig, Fixtures.privateAppPacket(from: known, id: 44, hopLimit: 2, hopStart: 0))
        await sessionWaitFor { rig.events.nodeUpdates.contains { $0.num == known } }
        let old = try sessionUnwrap(await lookup(rig, known))
        XCTAssertEqual(old.hopsAway, 0)
        await rig.stop()
    }

    func testOwnEchoIsProcessedLikeAnyPacket() async throws {
        let rig = await readyRig()
        hear(rig, Fixtures.privateAppPacket(from: Fixtures.ownNodeNum, id: 45))
        await sessionWaitFor { rig.events.packets.count >= 1 }
        XCTAssertEqual(rig.events.packets.first?.from, Fixtures.ownNodeNum)
        let me = try sessionUnwrap(await lookup(rig, Fixtures.ownNodeNum))
        XCTAssertTrue(me.isMe)
        XCTAssertNotNil(me.lastHeardMs)
        await rig.stop()
    }

    // MARK: NodeInfo records outside a handshake

    func testLiveNodeInfoAddsAndUpdatesNodes() async throws {
        let rig = await readyRig()
        hear(
            rig,
            Fixtures.nodeInfo(
                num: 0x4444, longName: "Bob", shortName: "BOB", lastHeardSec: 1_700_001_000, snr: -3.5,
                hopsAway: 2, position: Fixtures.position(), batteryLevel: 40))
        await sessionWaitFor { rig.events.nodeUpdates.contains { $0.num == 0x4444 } }
        let bob = try sessionUnwrap(await lookup(rig, 0x4444))
        XCTAssertEqual(bob.user?.longName, "Bob")
        XCTAssertEqual(bob.lastHeardMs, 1_700_001_000_000)
        XCTAssertEqual(bob.snr, -3.5)
        XCTAssertEqual(bob.hopsAway, 2)
        XCTAssertEqual(bob.batteryLevel, 40)
        XCTAssertEqual(bob.position?.nodeNum, 0x4444)
        XCTAssertEqual(rig.events.positions.map(\.nodeNum), [0x4444])
        XCTAssertEqual(rig.events.nodeUpdates.last, bob)
        let count = await rig.session.nodes().count
        XCTAssertEqual(count, 5)

        // An update that carries less keeps what we know.
        hear(rig, Fixtures.nodeInfo(num: 0x4444, longName: "Robert", lastHeardSec: 0, snr: 0, hopsAway: nil))
        await sessionWaitFor { rig.events.nodeUpdates.contains { $0.user?.longName == "Robert" } }
        let robert = try sessionUnwrap(await lookup(rig, 0x4444))
        XCTAssertEqual(robert.user?.longName, "Robert")
        XCTAssertEqual(robert.lastHeardMs, 1_700_001_000_000)
        XCTAssertEqual(robert.snr, -3.5)
        XCTAssertEqual(robert.hopsAway, 2)
        XCTAssertEqual(robert.position, bob.position)
        await rig.stop()
    }

    func testLiveNodeInfoForOwnNodeKeepsIsMe() async throws {
        let rig = await readyRig()
        hear(rig, Fixtures.ownNodeInfo(longName: "Renamed", shortName: "NEW1"))
        await sessionWaitFor { rig.events.nodeUpdates.contains { $0.user?.longName == "Renamed" } }
        let me = try sessionUnwrap(await lookup(rig, Fixtures.ownNodeNum))
        XCTAssertTrue(me.isMe)
        XCTAssertEqual(me.user?.shortName, "NEW1")
        let all = await rig.session.nodes()
        XCTAssertEqual(all.filter(\.isMe).count, 1)
        await rig.stop()
    }

    // MARK: Garbage in

    func testUndecodablePayloadsAreLoggedButStillDelivered() async throws {
        let rig = await readyRig()
        let garbage = Data([0xFF, 0xFF])
        hear(rig, Fixtures.meshPacket(from: 0x6666, id: 51, portNum: .positionApp, payload: garbage))
        hear(rig, Fixtures.meshPacket(from: 0x6666, id: 52, portNum: .nodeinfoApp, payload: garbage))
        hear(rig, Fixtures.meshPacket(from: 0x6666, id: 53, portNum: .telemetryApp, payload: garbage))
        await sessionWaitFor { rig.events.packets.count >= 3 }
        XCTAssertEqual(rig.events.packets.map(\.id), [51, 52, 53])
        XCTAssertTrue(rig.events.hasLog(containing: "undecodable POSITION_APP"))
        XCTAssertTrue(rig.events.hasLog(containing: "undecodable NODEINFO_APP"))
        XCTAssertTrue(rig.events.hasLog(containing: "undecodable TELEMETRY_APP"))
        XCTAssertTrue(rig.events.positions.isEmpty)
        let node = try sessionUnwrap(await lookup(rig, 0x6666))
        XCTAssertNil(node.position)
        XCTAssertNil(node.user)
        let state = await rig.session.state()
        XCTAssertEqual(state, .ready(myNodeNum: Fixtures.ownNodeNum))
        await rig.stop()
    }

    func testEncryptedOnlyPacketsAreIgnored() async throws {
        let rig = await readyRig()
        hear(rig, Fixtures.encryptedPacket(from: 0x7777, id: 61))
        await sessionAssertTrue(await rig.events.waitForLog("not decoded"))
        await rig.settle()
        XCTAssertTrue(rig.events.packets.isEmpty)
        XCTAssertTrue(rig.received.items.isEmpty)
        XCTAssertTrue(rig.events.nodeUpdates.isEmpty)
        let heard = await lookup(rig, 0x7777)
        XCTAssertNil(heard)
        await rig.stop()
    }

    func testMalformedBytesAreLoggedAndTheLinkSurvives() async throws {
        let rig = await readyRig()
        rig.transport.emitRaw(Data([0xFF, 0xFF, 0xFF]))
        rig.transport.emitRaw(Data([0x0A]))  // length-delimited field cut short
        await sessionAssertTrue(await rig.events.waitForLog("malformed FromRadio (3 bytes)"))
        hear(rig, Fixtures.privateAppPacket(from: friend, id: 71))
        await sessionWaitFor { rig.events.packets.count >= 1 }
        XCTAssertEqual(rig.events.packets.first?.id, 71)
        XCTAssertEqual(rig.transport.dropCount, 0)
        XCTAssertEqual(rig.transport.connectCount, 1)
        let state = await rig.session.state()
        XCTAssertEqual(state, .ready(myNodeNum: Fixtures.ownNodeNum))
        await rig.stop()
    }

    func testEmptyFromRadioIsHarmless() async throws {
        let rig = await readyRig()
        rig.transport.emitRaw(Data())
        await sessionAssertTrue(await rig.events.waitForLog("empty FromRadio"))
        let state = await rig.session.state()
        XCTAssertEqual(state, .ready(myNodeNum: Fixtures.ownNodeNum))
        await rig.stop()
    }

    func testBytesBeforeTheLinkIsUpAreIgnored() async throws {
        let rig = await SessionRig.make(installNode: false)
        // Left over from an earlier link: queued before the transport reports `connected`.
        rig.transport.emit(Fixtures.privateAppPacket(from: friend, id: 72))
        await rig.start()
        await sessionAssertTrue(await rig.events.waitForLog("before the link was up"))
        XCTAssertTrue(rig.events.packets.isEmpty)
        await rig.stop()
    }

    func testDebugTextIsForwarded() async throws {
        let rig = await readyRig()
        rig.transport.emitDebugText("INFO  | GPS lock")
        await sessionWaitFor { !rig.events.debugTexts.isEmpty }
        XCTAssertEqual(rig.events.debugTexts, ["INFO  | GPS lock"])
        await rig.stop()
    }

    func testNodeLogRecordsBecomeLogEvents() async throws {
        let rig = await readyRig()
        hear(rig, Fixtures.logRecord(message: "radio busy", source: "lora"))
        await sessionAssertTrue(await rig.events.waitForLog("radio busy"))
        XCTAssertTrue(rig.events.hasLog(containing: "lora"))
        await rig.stop()
    }

    // MARK: Streams

    func testPacketEventAndReceivedPacketsCarryEveryField() async throws {
        let rig = await readyRig()
        await rig.advance(1_234)
        hear(
            rig,
            Fixtures.privateAppPacket(
                from: friend, to: 0x99, id: 0x1234, channel: 2, payload: Data([1, 2, 3]), hopLimit: 1, hopStart: 3,
                rxSnr: 4.5, rxRssi: -91))
        await rig.received.waitForCount(1)
        let expected = ReceivedPacket(
            from: friend, to: 0x99, id: 0x1234, channel: 2, portNum: MeshKit.privateAppPort,
            payload: Data([1, 2, 3]), hopLimit: 1, hopStart: 3, rxSnr: 4.5, rxRssi: -91,
            receivedAtMs: rig.clock.nowMs())
        XCTAssertEqual(rig.received.items, [expected])
        await sessionWaitFor { !rig.events.packets.isEmpty }
        XCTAssertEqual(rig.events.packets, [expected])
        XCTAssertEqual(expected.hopsAway, 2)
        await rig.stop()
    }

    func testMultipleSessionEventSubscribersAllReceiveEverything() async throws {
        let rig = await SessionRig.make()
        let a = SessionCollector(await rig.session.sessionEvents())
        let b = SessionCollector(await rig.session.sessionEvents())
        await rig.startAndWaitReady()
        hear(rig, Fixtures.textPacket(from: friend, id: 81))
        await sessionWaitFor { rig.events.packets.count >= 1 && a.packets.count >= 1 && b.packets.count >= 1 }
        XCTAssertEqual(a.items, rig.events.items)
        XCTAssertEqual(b.items, rig.events.items)
        XCTAssertEqual(a.items.first, .state(.stopped))
        await rig.stop()
    }

    func testMultipleReceivedPacketSubscribers() async throws {
        let rig = await readyRig()
        let second = SessionCollector(await rig.session.receivedPackets())
        hear(rig, Fixtures.textPacket(from: friend, id: 82, text: "one"))
        hear(rig, Fixtures.privateAppPacket(from: friend, id: 83))
        await sessionWaitFor { rig.received.items.count >= 2 && second.items.count >= 2 }
        XCTAssertEqual(rig.received.items.map(\.id), [82, 83])
        XCTAssertEqual(second.items, rig.received.items)
        XCTAssertEqual(rig.received.items[0].payload, Data("one".utf8))
        XCTAssertEqual(rig.received.items[0].portNum, PortNum.textMessageApp.rawValue)
        await rig.stop()
    }

    func testCancelledSubscribersDoNotDisturbTheSession() async throws {
        let rig = await readyRig()
        let throwaway = SessionCollector(await rig.session.sessionEvents())
        let throwawayPackets = SessionCollector(await rig.session.receivedPackets())
        throwaway.cancel()
        throwawayPackets.cancel()
        await rig.settle()
        for i in 0..<5 { hear(rig, Fixtures.privateAppPacket(from: friend, id: UInt32(90 + i))) }
        await sessionWaitFor { rig.received.items.count >= 5 }
        XCTAssertEqual(rig.received.items.count, 5)
        await rig.stop()
    }

    func testSubscribersSurviveStopAndRestart() async throws {
        let rig = await readyRig()
        await rig.stop()
        await rig.startAndWaitReady()
        hear(rig, Fixtures.privateAppPacket(from: friend, id: 95))
        await sessionWaitFor { rig.received.items.count >= 1 }
        XCTAssertEqual(rig.received.items.map(\.id), [95])
        await rig.stop()
    }
}
