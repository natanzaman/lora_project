import Foundation
import MeshProto
import XCTest
@testable import MeshKit

/// Spec 13.6: step 1 (the precondition, with the one channel an interrupted SOS leaves) and
/// "Cancelling" (N18, N33). The vector family `sos_precondition` is in `NodeConfigVectorTests`.
/// No real node: UNVERIFIED on hardware.
final class NodeConfigSOSTests: XCTestCase {
    private let crewKey = try! CrewKey(bytes: Data((0..<32).map { UInt8($0) }))

    /// What an SOS interrupted after step 2 leaves at index 1.
    private func leftover(_ edit: (inout Channel) -> Void = { _ in }) -> Channel {
        var channel = Channel()
        NodeConfigStep.apply(NodeConfigSOS.add, to: &channel)
        edit(&channel)
        return channel
    }

    private func slots(_ extras: [Int: Channel]) -> [Int: Channel] {
        var channels: [Int: Channel] = [:]
        for index in 0..<8 {
            var c = Channel()
            c.index = Int32(index)
            channels[index] = c
        }
        for (index, channel) in extras {
            var c = channel
            c.index = Int32(index)
            channels[index] = c
        }
        return channels
    }

    // MARK: The pure precondition

    func testNoEnabledChannelPasses() {
        XCTAssertTrue(NodeConfigSOS.preconditionHolds(slots([:])))
        XCTAssertTrue(NodeConfigSOS.preconditionHolds([:]), "missing slots count as disabled for the pure function")
    }

    func testTheSOSChannelAtIndex1Passes() {
        XCTAssertTrue(NodeConfigSOS.preconditionHolds(slots([1: leftover()])))
        // A channel without module settings counts as precision 0.
        XCTAssertTrue(NodeConfigSOS.preconditionHolds(slots([1: leftover { $0.settings.clearModuleSettings() }])))
        // The other fields do not count.
        XCTAssertTrue(NodeConfigSOS.preconditionHolds(slots([1: leftover {
            $0.settings.uplinkEnabled = true
            $0.settings.downlinkEnabled = true
            $0.settings.channelNum = 5
            $0.settings.id = 7
        }])))
    }

    func testEachDifferenceOfTheLeftoverChannelRefuses() {
        let variants: [(String, (inout Channel) -> Void)] = [
            ("role PRIMARY", { $0.role = .primary }),
            ("name case", { $0.settings.name = "longfast" }),
            ("name trailing space", { $0.settings.name = "LongFast " }),
            ("name prefix", { $0.settings.name = "Long" }),
            ("name empty", { $0.settings.name = "" }),
            ("psk empty", { $0.settings.psk = Data() }),
            ("psk other byte", { $0.settings.psk = Data([0x02]) }),
            ("psk longer", { $0.settings.psk = Data([0x01, 0x01]) }),
            ("psk 32 bytes", { $0.settings.psk = Data(repeating: 0x01, count: 32) }),
            ("precision 1", { $0.settings.moduleSettings.positionPrecision = 1 }),
            ("precision 13", { $0.settings.moduleSettings.positionPrecision = 13 }),
            ("precision 32", { $0.settings.moduleSettings.positionPrecision = 32 }),
        ]
        for (label, edit) in variants {
            XCTAssertFalse(NodeConfigSOS.preconditionHolds(slots([1: leftover(edit)])), label)
        }
        // A disabled slot never refuses, whatever else it holds.
        XCTAssertTrue(NodeConfigSOS.preconditionHolds(slots([1: leftover {
            $0.role = .disabled
            $0.settings.name = "anything"
        }])))
    }

    func testAnySOSLikeOrOtherChannelAtIndex2To7Refuses() {
        for index in 2...7 {
            XCTAssertFalse(NodeConfigSOS.preconditionHolds(slots([index: leftover()])), "SOS-like channel at \(index)")
            XCTAssertFalse(NodeConfigSOS.preconditionHolds(slots([1: leftover(), index: leftover()])), "both, \(index)")
            var other = Channel()
            other.role = .secondary
            XCTAssertFalse(NodeConfigSOS.preconditionHolds(slots([index: other])), "other channel at \(index)")
        }
    }

    // MARK: Through the executor

    private func makeRig(
        _ configure: (MockNode) -> Void = { _ in }, gate: SendGate? = nil
    ) async -> (SessionRig, NodeConfigExecutor) {
        let rig = await SessionRig.make(sendGate: gate)
        rig.node.emulatesAdmin = true
        configure(rig.node)
        return (rig, NodeConfigExecutor(session: rig.session, clock: rig.clock))
    }

    private func setSlot1(_ node: MockNode, _ channel: Channel) {
        var fw = node.firmware
        var c = channel
        c.index = 1
        fw.channels[1] = c
        node.firmware = fw
    }

    private func crewNode(_ node: MockNode) {
        var fw = node.firmware
        fw.channels[0] = Channel()
        NodeConfigStep.apply(
            NodeConfigChannelWrite(
                index: 0, role: .primary, name: crewKey.channelName, psk: crewKey.channelPSK, positionPrecision: 32),
            to: &fw.channels[0])
        node.firmware = fw
    }

    /// An SOS interrupted on a node that is not this crew's leaves the SOS channel at index 1,
    /// which the connect removal never deletes there: the next SOS must still run.
    func testALeftoverSOSChannelOnAFactoryNodeDoesNotBlockTheNextSOS() async throws {
        let (rig, executor) = await makeRig { self.setSlot1($0, self.leftover()) }
        await rig.startAndWaitReady()
        rig.node.resetObservations()
        let report = try await nodeConfigDriving(rig) { try await executor.sendSOS("help") }
        XCTAssertEqual(report, NodeConfigSOSReport(sent: true, channelRemoved: true, failures: []))
        XCTAssertEqual(rig.node.packetsReceived.map(\.decoded.portnum), [.adminApp, .textMessageApp, .adminApp])
        XCTAssertEqual(rig.node.firmware.channels[1].role, .disabled)
        await rig.stop()
    }

    /// Accepted on any node, a crew node included (the connect removal may not have run yet).
    func testALeftoverSOSChannelOnACrewNodeDoesNotBlockTheNextSOS() async throws {
        let (rig, executor) = await makeRig { node in
            self.crewNode(node)
            self.setSlot1(node, self.leftover { $0.settings.clearModuleSettings() })
        }
        await rig.startAndWaitReady()
        let report = try await nodeConfigDriving(rig) { try await executor.sendSOS("help") }
        XCTAssertTrue(report.sent && report.channelRemoved, "\(report)")
        XCTAssertEqual(rig.node.firmware.channels[1].role, .disabled)
        await rig.stop()
    }

    func testAnythingElseAtIndex1Or2To7RefusesBeforeAnyWrite() async throws {
        let cases: [(String, (MockNode) -> Void)] = [
            ("another name at 1", { self.setSlot1($0, self.leftover { $0.settings.name = "Other" }) }),
            ("private psk at 1", { self.setSlot1($0, self.leftover { $0.settings.psk = Data(repeating: 9, count: 32) }) }),
            ("precision 32 at 1", { self.setSlot1($0, self.leftover { $0.settings.moduleSettings.positionPrecision = 32 }) }),
            ("the SOS channel and another at 3", { node in
                self.setSlot1(node, self.leftover())
                var fw = node.firmware
                fw.channels[3].role = .secondary
                node.firmware = fw
            }),
        ]
        for (label, configure) in cases {
            let (rig, executor) = await makeRig(configure)
            await rig.startAndWaitReady()
            rig.node.resetObservations()
            let error = await sessionThrownError { try await nodeConfigDriving(rig) { try await executor.sendSOS("help") } }
            XCTAssertEqual(error as? NodeConfigError, .extraChannelsPresent, label)
            XCTAssertTrue(rig.node.packetsReceived.isEmpty, "\(label): wrote \(rig.node.packetsReceived.count) packets")
            await rig.stop()
        }
    }

    // MARK: Cancelling (N33)

    /// A task that is already cancelled when it calls `sendSOS`: step 1 never finishes, so
    /// nothing is written and no SOS goes out.
    func testACallerCancelledBeforeStep1WritesNothing() async throws {
        let (rig, executor) = await makeRig()
        await rig.startAndWaitReady()
        rig.node.resetObservations()
        let task = Task { () -> NodeConfigSOSReport in
            while !Task.isCancelled { await Task.yield() }
            return try await executor.sendSOS("help")
        }
        task.cancel()
        let result = await task.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
        await rig.settle()
        XCTAssertTrue(rig.node.packetsReceived.isEmpty, "wrote \(rig.node.packetsReceived.count) packets")
        XCTAssertEqual(rig.node.firmware.channels[1].role, .disabled)
        await rig.stop()
    }

    /// A leftover SOS channel that step 1 would have accepted is left as it was by a cancel.
    func testACancelledSOSLeavesALeftoverChannelAsItWas() async throws {
        let (rig, executor) = await makeRig { self.setSlot1($0, self.leftover()) }
        await rig.startAndWaitReady()
        rig.node.resetObservations()
        let task = Task { () -> NodeConfigSOSReport in
            while !Task.isCancelled { await Task.yield() }
            return try await executor.sendSOS("help")
        }
        task.cancel()
        let result = await task.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
        await rig.settle()
        XCTAssertTrue(rig.node.packetsReceived.isEmpty)
        XCTAssertEqual(rig.node.firmware.channels[1].role, .secondary, "the leftover channel was touched")
        await rig.stop()
    }

    // MARK: The node the run is for

    /// Step 1 checked node A's dump. If the link comes back to node B before step 2 is written, the
    /// add `set_channel` (to A) must not go out on B as a direct packet, nor the SOS text on B's
    /// channel 1: every write of the run is pinned to A.
    func testALinkThatCameBackToAnotherNodeReceivesNeitherTheSOSChannelNorTheText() async throws {
        let gate = SendGate()
        let other: UInt32 = 0x2222_0002
        let rig = await SessionRig.make(ids: SessionIdSource(script: [5000, 5001, 5002]), sendGate: gate)
        rig.node.emulatesAdmin = true
        let executor = NodeConfigExecutor(session: rig.session, clock: rig.clock)
        await rig.startAndWaitReady()
        // Another send keeps the write lock; the add set_channel queues behind it.
        gate.holdTextPackets()
        let holder = Task {
            try? await rig.session.send(OutgoingPacket(
                portNum: Int(PortNum.textMessageApp.rawValue), payload: Data([0xB0]), to: MeshKit.broadcastNode,
                channel: 0, wantAck: false))
        }
        await sessionWaitFor { gate.heldCount == 1 }
        let sos = Task { try await executor.sendSOS("help") }
        await rig.settle(ms: 100)
        // A re-read is answered by another node: the session is ready on B by the time the add gets the lock.
        let reread = Task { try? await rig.session.refreshConfig() }
        await sessionWaitFor { await rig.session.state() == .handshaking }
        // Node B's complete dump (all 8 slots, none enabled): the direct-packet rule has no reason to refuse.
        rig.node.myNodeNum = other
        var wantConfig = ToRadio()
        wantConfig.wantConfigID = 5002
        rig.emit(rig.node.respond(to: wantConfig))
        await rig.waitState(.ready(myNodeNum: other))
        gate.releaseAll()
        _ = await holder.value
        _ = await reread.value

        let report = try await nodeConfigDriving(rig) { try await sos.value }
        let written = rig.sentPackets.map(\.decoded.portnum)
        XCTAssertEqual(written.filter { $0 == .adminApp }.count, 0, "an admin write reached the link that came back to another node")
        XCTAssertEqual(written.filter { $0 == .textMessageApp }.count, 1, "only the other send's text (the SOS text went out)")
        XCTAssertFalse(report.sent)
        XCTAssertTrue(report.failures.contains { $0.hasPrefix("add channel") }, "\(report.failures)")
        await rig.stop()
    }
}
