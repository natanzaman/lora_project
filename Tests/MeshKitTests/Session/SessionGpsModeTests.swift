import Foundation
import MeshProto
import XCTest
@testable import MeshKit

/// `Session.nodeGpsModeRaw()`: the node's `gps_mode` from the last config dump, only while ready
/// and only when the dump carried a position section.
final class SessionGpsModeTests: XCTestCase {
    /// What the next dump's position section holds; nil leaves the section out.
    private final class DumpMode: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Int?
        init(_ mode: Int?) { stored = mode }
        var value: Int? {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
    }

    private static func isPositionSection(_ reply: MockTransport.Reply) -> Bool {
        if case .fromRadio(let m) = reply, case .config(let c)? = m.payloadVariant,
           case .position? = c.payloadVariant { return true }
        return false
    }

    private static func positionFrame(rawMode: Int, broadcastSecs: UInt32 = 0) -> FromRadio {
        var p = Config.PositionConfig()
        p.gpsMode = Config.PositionConfig.GpsMode(rawValue: rawMode) ?? .disabled
        p.positionBroadcastSecs = broadcastSecs
        var c = Config()
        c.position = p
        var m = FromRadio()
        m.config = c
        return m
    }

    /// A rig whose handshakes carry `mode` in the position section (or none).
    private func makeRig(_ mode: DumpMode) async -> SessionRig {
        let rig = await SessionRig.make()
        let node = rig.node
        rig.transport.responder = { toRadio in
            let replies = node.respond(to: toRadio)
            guard Fixtures.wantConfigId(from: toRadio) != nil else { return replies }
            return replies.compactMap { reply in
                guard Self.isPositionSection(reply) else { return reply }
                return mode.value.map { .fromRadio(Self.positionFrame(rawMode: $0)) }
            }
        }
        return rig
    }

    func testNilBeforeTheFirstHandshake() async {
        let rig = await makeRig(DumpMode(1))
        let before = await rig.session.nodeGpsModeRaw()
        XCTAssertNil(before)
        await rig.stop()
    }

    func testRawValueAfterADumpWithAPositionSection() async {
        for raw in [0, 1, 2, 7] {
            let rig = await makeRig(DumpMode(raw))
            await rig.startAndWaitReady()
            let value = await rig.session.nodeGpsModeRaw()
            XCTAssertEqual(value, raw, "raw gps_mode \(raw)")
            await rig.stop()
        }
    }

    func testNilAfterADumpWithoutAPositionSection() async {
        // Without a section `NodeConfigState.position` is a default whose gps_mode is DISABLED (0):
        // that must not read as "off".
        let rig = await makeRig(DumpMode(nil))
        await rig.startAndWaitReady()
        let value = await rig.session.nodeGpsModeRaw()
        XCTAssertNil(value)
        await rig.stop()
    }

    func testNilWhileTheSessionIsNotReady() async {
        let rig = await makeRig(DumpMode(1))
        await rig.startAndWaitReady()
        let ready = await rig.session.nodeGpsModeRaw()
        XCTAssertEqual(ready, 1)

        rig.transport.connectError = "no radio"
        rig.transport.simulateDrop(reason: "walked away")
        await rig.waitState(.waitingToReconnect(attempt: 1))
        let reconnecting = await rig.session.nodeGpsModeRaw()
        XCTAssertNil(reconnecting, "the old dump must not answer while the link is down")

        rig.transport.connectError = nil
        await sessionAssertTrue(await rig.clock.waitForSleepers(1))
        await rig.advance(1000)
        await rig.waitReady()
        let again = await rig.session.nodeGpsModeRaw()
        XCTAssertEqual(again, 1)
        await rig.stop()
    }

    func testTheNextHandshakeRefreshesTheValue() async {
        let mode = DumpMode(0)
        let rig = await makeRig(mode)
        await rig.startAndWaitReady()
        let first = await rig.session.nodeGpsModeRaw()
        XCTAssertEqual(first, 0)

        mode.value = 1
        rig.transport.simulateDrop(reason: "walked away")
        await rig.waitState(.waitingToReconnect(attempt: 1))
        await sessionAssertTrue(await rig.clock.waitForSleepers(1))
        await rig.advance(1000)
        await rig.events.waitForHandshakeCompletes(2)
        await rig.waitReady()
        let second = await rig.session.nodeGpsModeRaw()
        XCTAssertEqual(second, 1)

        // A later dump without the section forgets the value again.
        mode.value = nil
        rig.transport.simulateDrop(reason: "walked away")
        await rig.waitState(.waitingToReconnect(attempt: 1))
        await sessionAssertTrue(await rig.clock.waitForSleepers(1))
        await rig.advance(1000)
        await rig.events.waitForHandshakeCompletes(3)
        await rig.waitReady()
        let third = await rig.session.nodeGpsModeRaw()
        XCTAssertNil(third)
        await rig.stop()
    }

    func testALivePositionConfigFrameOutsideAHandshakeSetsIt() async {
        let rig = await makeRig(DumpMode(nil))
        await rig.startAndWaitReady()
        let none = await rig.session.nodeGpsModeRaw()
        XCTAssertNil(none)
        rig.emit([.fromRadio(Self.positionFrame(rawMode: 1))])
        await sessionWaitFor { await rig.session.nodeGpsModeRaw() == 1 }
        await rig.stop()
    }

    func testBroadcastSecsRawComesFromTheDump() async {
        let rig = await SessionRig.make()
        let node = rig.node
        rig.transport.responder = { toRadio in
            let replies = node.respond(to: toRadio)
            guard Fixtures.wantConfigId(from: toRadio) != nil else { return replies }
            return replies.compactMap { reply in
                guard Self.isPositionSection(reply) else { return reply }
                return .fromRadio(Self.positionFrame(rawMode: 1, broadcastSecs: 600))
            }
        }
        let before = await rig.session.nodePositionBroadcastSecsRaw()
        XCTAssertNil(before, "handshaking")
        await rig.startAndWaitReady()
        let value = await rig.session.nodePositionBroadcastSecsRaw()
        XCTAssertEqual(value, 600)
        await rig.stop()
    }

    func testBroadcastSecsRawIsNilWithoutAPositionSectionAndWhileNotReady() async {
        let rig = await makeRig(DumpMode(nil))
        await rig.startAndWaitReady()
        let none = await rig.session.nodePositionBroadcastSecsRaw()
        XCTAssertNil(none)
        await rig.stop()

        let rig2 = await makeRig(DumpMode(1))
        await rig2.startAndWaitReady()
        rig2.transport.connectError = "no radio"
        rig2.transport.simulateDrop(reason: "walked away")
        await rig2.waitState(.waitingToReconnect(attempt: 1))
        let reconnecting = await rig2.session.nodePositionBroadcastSecsRaw()
        XCTAssertNil(reconnecting)
        await rig2.stop()
    }

    func testNothingIsSentToTheNodeToReadIt() async {
        let rig = await makeRig(DumpMode(1))
        await rig.startAndWaitReady()
        let sentBefore = rig.sentToRadio.count
        _ = await rig.session.nodeGpsModeRaw()
        XCTAssertEqual(rig.sentToRadio.count, sentBefore)
        await rig.stop()
    }
}
