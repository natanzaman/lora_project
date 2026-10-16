import Foundation
import MeshProto
import XCTest
@testable import MeshKit

/// The restart hold (spec 13.4 "Node restarting", 13.5): while it is on, `Session` refuses every
/// packet to the node with `nodeRestarting` except the discard reboot. `want_config_id`, heartbeats
/// and disconnects are not packets. No real node: everything here is UNVERIFIED on hardware.
final class SessionRestartHoldTests: XCTestCase {
    private func text() -> OutgoingPacket {
        OutgoingPacket(portNum: Int(PortNum.textMessageApp.rawValue), payload: Data([0xB0]), to: MeshKit.broadcastNode)
    }

    private func admin(_ rig: SessionRig) -> OutgoingPacket {
        OutgoingPacket(portNum: Int(PortNum.adminApp.rawValue), payload: Data([0x08, 0x02]), to: rig.ownNum)
    }

    func testAHeldNodeRefusesEveryPacketAndWritesNothing() async throws {
        let rig = await SessionRig.make()
        await rig.startAndWaitReady()
        await rig.session.holdSends(node: rig.ownNum)
        let before = rig.sentPackets.count
        let packets = [
            text(), admin(rig), OutgoingPacket(payload: Data([1]), to: MeshKit.broadcastNode, wantAck: true),
            OutgoingPacket(payload: Data([1]), to: Fixtures.friendNodeNum),
            OutgoingPacket(portNum: Int(PortNum.positionApp.rawValue), payload: Data([1]), channel: 1),
        ]
        for packet in packets {
            let error = await sessionThrownError { try await rig.session.send(packet) }
            XCTAssertEqual(error as? PacketSendError, .nodeRestarting, "\(packet.portNum) to \(packet.to)")
            let query = await rig.session.sendRefusal(for: packet)
            XCTAssertEqual(query, .nodeRestarting)
        }
        let pinned = await sessionThrownError { try await rig.session.send(self.admin(rig), expectingNode: rig.ownNum) }
        XCTAssertEqual(pinned as? PacketSendError, .nodeRestarting)
        XCTAssertEqual(rig.sentPackets.count, before, "nothing was written")

        // Not packets: the handshake and the heartbeat carry on.
        try await rig.session.refreshConfig()
        await rig.waitReady()
        XCTAssertEqual(rig.node.wantConfigNonces.count, 2)

        await rig.session.releaseSendHold()
        _ = try await rig.session.send(text())
        XCTAssertEqual(rig.sentPackets.count, before + 1)
    }

    /// The discard reboot is the one packet let through, and only on the pinned send.
    func testTheDiscardRebootIsExempt() async throws {
        let rig = await SessionRig.make()
        await rig.startAndWaitReady()
        await rig.session.holdSends(node: rig.ownNum)
        let id = try await rig.session.send(admin(rig), expectingNode: rig.ownNum, isDiscardReboot: true)
        XCTAssertEqual(rig.sentPackets.last?.id, id)
        let other = await sessionThrownError { try await rig.session.send(self.text(), expectingNode: rig.ownNum) }
        XCTAssertEqual(other as? PacketSendError, .nodeRestarting)
    }

    func testAHoldOnAnotherNodeRefusesNothing() async throws {
        let rig = await SessionRig.make()
        await rig.startAndWaitReady()
        await rig.session.holdSends(node: 0x2222_0002)
        _ = try await rig.session.send(text())
    }

    /// Spec 13.5: `nodeRestarting` comes last, after the send gate, the crew-channel rule and the
    /// direct-packet rule.
    func testNodeRestartingIsCheckedLast() async throws {
        let rig = await SessionRig.make()
        rig.node.emulatesAdmin = true
        await rig.session.requireCrew(try CrewKey(bytes: Data((0..<32).map { UInt8($0) })))
        await rig.startAndWaitReady()
        await rig.session.holdSends(node: rig.ownNum)
        let private1 = OutgoingPacket(payload: Data([1]), to: MeshKit.broadcastNode, channel: 0)
        let gated = await rig.session.sendRefusal(for: private1)
        XCTAssertEqual(gated, .notConfiguredForCrew, "factory node: the send gate first")
        let own = await rig.session.sendRefusal(for: admin(rig))
        XCTAssertEqual(own, .nodeRestarting, "the gate does not cover admin messages")
    }

    // MARK: Expiry and link loss

    func testATimedHoldEndsAtItsTime() async throws {
        let rig = await SessionRig.make()
        await rig.startAndWaitReady()
        await rig.session.holdSends(node: rig.ownNum, untilMs: rig.clock.nowMs() + 10_000)
        var error = await sessionThrownError { try await rig.session.send(self.text()) }
        XCTAssertEqual(error as? PacketSendError, .nodeRestarting)
        await rig.advance(9_999)
        error = await sessionThrownError { try await rig.session.send(self.text()) }
        XCTAssertEqual(error as? PacketSendError, .nodeRestarting, "still held 1 ms before the time")
        await rig.advance(1)
        error = await sessionThrownError { try await rig.session.send(self.text()) }
        XCTAssertNil(error)
        let hold = await rig.session.activeSendHold()
        XCTAssertNil(hold)
    }

    /// A timed hold ends with the next link loss; an untimed one belongs to its run and survives it.
    func testATimedHoldEndsWhenTheSessionLeavesReadyButAnUntimedOneStays() async throws {
        let rig = await SessionRig.make()
        await rig.startAndWaitReady()
        // The backoff sleeps in a task of its own, armed just after `.waitingToReconnect` is set:
        // wait for its timer before moving the clock, or the advance wakes nothing.
        let backoff = SessionRig.quietConfig.reconnectDelayMs(attempt: 1, random: 0.5)
        await rig.session.holdSends(node: rig.ownNum, untilMs: rig.clock.nowMs() + 60_000)
        rig.transport.simulateDrop(reason: "restart")
        let ended = await eventually { await rig.session.activeSendHold() == nil }
        XCTAssertTrue(ended, "a timed hold ends with the next link loss")
        await rig.waitState(.waitingToReconnect(attempt: 1))
        await sessionAssertTrue(await rig.clock.waitForSleeper(at: rig.clock.nowMs() + backoff), "no backoff timer")
        await rig.advance(30_000)
        await rig.waitReady()
        _ = try await rig.session.send(text())

        await rig.session.holdSends(node: rig.ownNum)
        rig.transport.simulateDrop(reason: "restart")
        await rig.waitState(.waitingToReconnect(attempt: 1))
        await sessionAssertTrue(await rig.clock.waitForSleeper(at: rig.clock.nowMs() + backoff), "no backoff timer")
        await rig.advance(30_000)
        await rig.waitReady()
        let untimed = await rig.session.activeSendHold()
        XCTAssertEqual(untimed?.node, rig.ownNum)
        XCTAssertNil(untimed?.untilMs)
        let error = await sessionThrownError { try await rig.session.send(self.text()) }
        XCTAssertEqual(error as? PacketSendError, .nodeRestarting)
    }

    func testATimedHoldIsNotSetWhileNotReadyOrAlreadyPast() async throws {
        let rig = await SessionRig.make()
        await rig.session.holdSends(node: rig.ownNum, untilMs: rig.clock.nowMs() + 10_000)
        var hold = await rig.session.activeSendHold()
        XCTAssertNil(hold, "the session is not ready")
        await rig.startAndWaitReady()
        await rig.session.holdSends(node: rig.ownNum, untilMs: rig.clock.nowMs())
        hold = await rig.session.activeSendHold()
        XCTAssertNil(hold, "already past")
    }

    // MARK: At the write

    /// The refusal is made again at the write, after the wait for the write lock: a packet that was
    /// allowed when it was queued is refused if the hold started meanwhile.
    func testTheHoldIsCheckedAgainAtTheWrite() async throws {
        let gate = SendGate()
        let rig = await SessionRig.make(sendGate: gate)
        await rig.startAndWaitReady()
        gate.holdTextPackets()
        let first = Task { try? await rig.session.send(self.text()) }
        let held = await eventually { gate.heldCount == 1 }
        XCTAssertTrue(held)
        let second = Task { await sessionThrownError { try await rig.session.send(self.text()) } }
        await rig.settle()
        await rig.session.holdSends(node: rig.ownNum)
        gate.releaseAll()
        _ = await first.value
        let error = await second.value
        XCTAssertEqual(error as? PacketSendError, .nodeRestarting)
        XCTAssertEqual(rig.node.packetsReceived.count, 1, "only the first reached the node")
    }

    /// The commit starts the restarting period in the turn of its own write: the packet queued right
    /// behind it on the write lock is already refused.
    func testTheCommitsOwnWriteStartsTheHoldBeforeTheNextPacketInLine() async throws {
        let gate = SendGate()
        let rig = await SessionRig.make(sendGate: gate)
        await rig.startAndWaitReady()
        gate.hold { toRadio in
            guard case .packet(let p)? = toRadio.payloadVariant, case .decoded(let d)? = p.payloadVariant else { return false }
            return d.portnum == .adminApp
        }
        let commit = Task { try await rig.session.send(self.admin(rig), expectingNode: rig.ownNum, holdsNodeOnWrite: true) }
        let held = await eventually { gate.heldCount == 1 }
        XCTAssertTrue(held)
        let behind = Task { await sessionThrownError { try await rig.session.send(self.text()) } }
        await rig.settle()
        let early = await rig.session.activeSendHold()
        XCTAssertNil(early, "not before the write")
        gate.releaseAll()
        _ = try await commit.value
        let error = await behind.value
        XCTAssertEqual(error as? PacketSendError, .nodeRestarting)
        let hold = await rig.session.activeSendHold()
        XCTAssertEqual(hold?.node, rig.ownNum)
        XCTAssertNil(hold?.untilMs)
        XCTAssertEqual(rig.node.packetsReceived.map(\.decoded.portnum), [.adminApp])
    }

    func testAPacketThatCouldNotBeWrittenStartsNoHold() async throws {
        let rig = await SessionRig.make()
        await rig.startAndWaitReady()
        rig.transport.writeError = "dead"
        let error = await sessionThrownError {
            try await rig.session.send(self.admin(rig), expectingNode: rig.ownNum, holdsNodeOnWrite: true)
        }
        XCTAssertNotNil(error)
        let hold = await rig.session.activeSendHold()
        XCTAssertNil(hold)
    }
}
