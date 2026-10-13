import Foundation
import MeshProto
import XCTest
@testable import MeshKit

/// Phase 0's real config download (`Tests/Fixtures/real/`, node A on firmware 2.7.26,
/// configured crew-only by `tools/configure-node.sh` with a throwaway key) replayed
/// through `Session` and checked against `NodeConfigPlan`. Only these may differ, each
/// for a known reason; every other setting must already match the plan:
/// - `channel[0].name`, `channel[0].psk`: the capture's crew key is not in the repo and
///   its PSK is zeroed by redaction.
/// - `bluetooth.fixed_pin` (when a PIN is given): zeroed by redaction.
/// - `telemetry.device_telemetry_enabled`, `telemetry.device_update_interval`: the
///   capture predates spec 13.3 operation 8 (device telemetry 1800 s), so the node
///   still had the values `configure-node.sh` left at the time.
/// - `position.position_broadcast_secs`: the capture predates P3-18 Part 4, so the node
///   still broadcasts every 600 s and the plan now says 120 s.
final class NodeConfigRealCaptureTests: XCTestCase {
    private let crewKey = try! CrewKey(bytes: Data((0..<32).map { UInt8($0) }))
    private let nodeA: UInt32 = 0xF1B1_CEFE

    private struct Entry: Decodable {
        let dir: String
        let file: String?
    }

    private func captureFrames(_ name: String) throws -> [FromRadio] {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Fixtures/real/\(name)").standardizedFileURL
        let index = try String(contentsOf: dir.appendingPathComponent("index.jsonl"), encoding: .utf8)
        return try index.split(separator: "\n").compactMap { line in
            let entry = try JSONDecoder().decode(Entry.self, from: Data(line.utf8))
            guard entry.dir == "from", let file = entry.file else { return nil }
            return try FromRadio(serializedBytes: Data(contentsOf: dir.appendingPathComponent(file)))
        }
    }

    private func split(_ frames: [FromRadio]) throws -> (handshake: [FromRadio], live: [FromRadio]) {
        let end = try XCTUnwrap(frames.firstIndex { if case .configCompleteID? = $0.payloadVariant { true } else { false } })
        return (Array(frames[...end]), Array(frames[(end + 1)...]))
    }

    private func readyRig(_ handshake: [FromRadio]) async -> SessionRig {
        let rig = await SessionRig.make()
        rig.node.myNodeNum = nodeA
        rig.node.scriptedHandshake = handshake
        await rig.startAndWaitReady()
        return rig
    }

    private func state0Broadcast(_ handshake: [FromRadio]) -> UInt32? {
        for frame in handshake {
            if case .config(let c)? = frame.payloadVariant, case .position(let p)? = c.payloadVariant {
                return p.positionBroadcastSecs
            }
        }
        return nil
    }

    private static let deviceTelemetry = ["telemetry.device_telemetry_enabled", "telemetry.device_update_interval"]

    func testRealCrewOnlyNodeDiffersOnlyInTheRedactedChannelTheOldBroadcastIntervalAndDeviceTelemetry() async throws {
        let (handshake, _) = try split(captureFrames("handshake-and-traffic"))
        let rig = await readyRig(handshake)
        let me = await rig.session.myNode()
        XCTAssertEqual(me?.nodeNum, nodeA)

        let executor = NodeConfigExecutor(session: rig.session, clock: rig.clock)
        let report = try await executor.check(crewKey: crewKey, options: NodeConfigOptions(developmentKeepNodePin: true))
        let broadcast = "position.position_broadcast_secs"
        XCTAssertEqual(state0Broadcast(handshake), 600, "as recorded, before P3-18 Part 4")
        XCTAssertEqual(report.differs, ["channel[0].name", "channel[0].psk", broadcast] + Self.deviceTelemetry)
        XCTAssertTrue(report.written.isEmpty)
        let withPin = try await executor.check(crewKey: crewKey, options: NodeConfigOptions(blePin: 104_711))
        XCTAssertEqual(
            withPin.differs, ["channel[0].name", "channel[0].psk", broadcast, "bluetooth.fixed_pin"] + Self.deviceTelemetry)
        XCTAssertTrue(rig.node.adminReceived.isEmpty, "check-only writes nothing")

        let current = await rig.session.nodeConfigState()
        let state = try XCTUnwrap(current)
        XCTAssertTrue(state.enabledExtraChannels.isEmpty)
        XCTAssertEqual(state.channel(0).settings.name, "fm24e06ac2")
        XCTAssertEqual(state.bluetooth.mode, .fixedPin)
        XCTAssertEqual(state.bluetooth.fixedPin, 0, "redacted")
        XCTAssertFalse(state.telemetry.deviceTelemetryEnabled, "as recorded, before operation 8")
        XCTAssertNotEqual(state.telemetry.deviceUpdateInterval, NodeConfigPlan.deviceTelemetryIntervalSecs)
        // Not a crew-match for a key that is not the capture's.
        XCTAssertFalse(state.matchesCrew(crewKey))
    }

    /// The same download with the capture's own channel values put back as the plan's,
    /// device telemetry as operation 8 now writes it and the broadcast interval at 120 s:
    /// nothing differs, so the rest of
    /// the plan matches what `configure-node.sh` wrote on a real node.
    func testRealCrewOnlyNodeMatchesThePlanWhenTheChannelMatches() async throws {
        var (handshake, _) = try split(captureFrames("handshake-and-traffic"))
        var patchedTelemetry = 0
        var patchedPosition = 0
        for i in handshake.indices {
            switch handshake[i].payloadVariant {
            case .channel(var c)? where c.index == 0:
                c.settings.name = crewKey.channelName
                c.settings.psk = crewKey.channelPSK
                handshake[i].channel = c
            case .config(var c)?:
                guard case .position(var p)? = c.payloadVariant else { continue }
                XCTAssertEqual(p.positionBroadcastSecs, 600, "the capture is a 600 s node")
                p.positionBroadcastSecs = 120
                c.position = p
                handshake[i].config = c
                patchedPosition += 1
            case .moduleConfig(var m)?:
                guard case .telemetry(var t)? = m.payloadVariant else { continue }
                t.deviceTelemetryEnabled = true
                t.deviceUpdateInterval = NodeConfigPlan.deviceTelemetryIntervalSecs
                m.telemetry = t
                handshake[i].moduleConfig = m
                patchedTelemetry += 1
            default:
                continue
            }
        }
        XCTAssertEqual(patchedTelemetry, 1)
        XCTAssertEqual(patchedPosition, 1)
        let rig = await readyRig(handshake)
        let report = try await NodeConfigExecutor(session: rig.session, clock: rig.clock)
            .check(crewKey: crewKey, options: NodeConfigOptions(developmentKeepNodePin: true))
        XCTAssertEqual(report.differs, [])
        XCTAssertTrue(report.isConfigured)
        let state = await rig.session.nodeConfigState()
        XCTAssertEqual(state?.matchesCrew(crewKey), true)
    }

    /// A dump that lost a channel frame: the slot may be enabled (an SOS channel), so
    /// direct packets stay refused, and the executor will not plan against the gap.
    func testMissingChannelSlotBlocksDirectPacketsAndConfig() async throws {
        let (full, _) = try split(captureFrames("handshake-and-traffic"))
        let handshake = full.filter { if case .channel(let c)? = $0.payloadVariant { c.index != 1 } else { true } }
        XCTAssertEqual(handshake.count, full.count - 1)
        let rig = await readyRig(handshake)
        rig.node.emulatesAdmin = true

        let direct = await sessionThrownError { try await rig.sendPacket(to: Fixtures.friendNodeNum, wantAck: false) }
        XCTAssertEqual(direct as? PacketSendError, .extraChannelEnabled)
        _ = try await rig.sendPacket(to: MeshKit.broadcastNode, wantAck: false)

        let executor = NodeConfigExecutor(session: rig.session, clock: rig.clock)
        let check = await sessionThrownError {
            _ = try await executor.check(crewKey: self.crewKey, options: NodeConfigOptions(blePin: 104_711))
        }
        XCTAssertEqual(check as? NodeConfigError, .incompleteConfig)
        let removal = await sessionThrownError { _ = try await executor.removeExtraChannels(crewKey: self.crewKey) }
        XCTAssertEqual(removal as? NodeConfigError, .incompleteConfig)
        // Handshake, the check's fresh read and its one re-read (spec 13.4), the removal's re-read.
        XCTAssertEqual(rig.node.wantConfigNonces.count, 4)
        XCTAssertTrue(rig.node.adminReceived.isEmpty)
    }

    /// Without our own `NodeInfo.user`, `set_owner` would send a guessed `is_licensed`.
    func testMissingOwnUserWritesNothing() async throws {
        let (full, _) = try split(captureFrames("handshake-and-traffic"))
        let handshake = full.filter { if case .nodeInfo(let n)? = $0.payloadVariant { n.num != nodeA } else { true } }
        XCTAssertEqual(handshake.count, full.count - 1)
        let rig = await readyRig(handshake)
        rig.node.emulatesAdmin = true

        let executor = NodeConfigExecutor(session: rig.session, clock: rig.clock)
        let error = await sessionThrownError {
            _ = try await executor.apply(
                crewKey: self.crewKey,
                options: NodeConfigOptions(blePin: 104_711, ownerLongName: "Crew A", ownerShortName: "CRWA"))
        }
        XCTAssertEqual(error as? NodeConfigError, .incompleteConfig)
        XCTAssertTrue(rig.node.adminReceived.isEmpty)
    }

    /// Live traffic from the same capture: strangers' undecryptable packets (channel
    /// hashes) never surface, and anything from node A is marked as our own echo.
    func testRealLiveTrafficEchoesAndChannelHashes() async throws {
        let (handshake, live) = try split(captureFrames("handshake-and-traffic"))
        let rig = await readyRig(handshake)
        let packets = live.filter { if case .packet? = $0.payloadVariant { true } else { false } }
        let ownBroadcasts = packets.filter { $0.packet.from == nodeA }.count
        XCTAssertGreaterThan(ownBroadcasts, 0, "the capture holds A's own telemetry echoes")
        XCTAssertGreaterThan(packets.count, ownBroadcasts, "and strangers' undecryptable packets")
        rig.emit(live.map { .fromRadio($0) })
        await rig.received.waitForCount(packets.filter { if case .decoded? = $0.packet.payloadVariant { true } else { false } }.count)
        XCTAssertFalse(rig.received.items.contains { $0.channel > 7 })
        XCTAssertEqual(rig.received.items.filter(\.isFromMe).count, ownBroadcasts)
        XCTAssertTrue(rig.received.items.filter { $0.from != nodeA }.allSatisfy { !$0.isFromMe })
    }
}
