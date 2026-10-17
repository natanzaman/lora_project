import Foundation
import MeshProto
import XCTest
@testable import MeshKit

/// The privacy test of the diagnostic log: a whole simulated run goes through the mapper into a
/// recorder, and every byte that reaches the store or an export is searched for what must never be
/// there. UNVERIFIED against a real node (the run is a `SimulatedNode`).
final class DiagnosticLeakTests: XCTestCase {
    private let crewKey = SimRig.crewKey
    private let pin = 987_654
    /// Only [a-z0-9], so the sanitised forms (lowercase, separators to `_`) still contain it.
    private let marker = "zzmarkerq7x3"
    private let crewName = "Zephyr Secret Crew"
    private let longName = "Zebulon Quillfeather"
    private let alexNum: UInt32 = 0x51A0_1001
    private let boNum: UInt32 = 0x51A0_1002

    private func friends() -> [SimulatedNode.Friend] {
        [
            SimulatedNode.Friend(
                nodeNum: alexNum, longName: longName, shortName: "ZQF1",
                position: SimulatedNode.Fix(lat: 41.31415926, lng: -87.27182818)),
            SimulatedNode.Friend(nodeNum: boNum, longName: "Bo Placeholder", shortName: "BO02"),
        ]
    }

    private func pumpInbound(_ rig: SimRig, into engine: DeliveryEngine, seen: SeenCounter) async {
        let items = rig.received.items
        while seen.value < items.count {
            await engine.handleInbound(items[seen.value])
            seen.value += 1
        }
    }

    func testNothingPrivateReachesTheStoreOrAnExport() async throws {
        let rig = await SimRig.make(.configured(crewKey, blePin: pin), friends: friends(), crew: crewKey)
        let diag = DiagnosticRig(clock: rig.clock)
        let start = rig.clock.nowMs()
        let mono = diag.mono
        let log = diag.log

        let engine = DeliveryEngine(
            cipher: CrewCipher(crewKey: crewKey), sender: rig.session, store: InMemoryDeliveryStore(), clock: rig.clock)
        let updates = SessionCollector(await engine.updates())
        await rig.startAndWaitReady()
        await engine.start()
        let seen = SeenCounter()

        // Texts out and in, a reply carrying the marker, positions with known coordinates.
        let first = try await engine.send(text: "\(marker) outgoing one")
        await sessionWaitFor { rig.node.packets(port: .privateApp).count >= 1 }
        let ref = Receipt(fromNode: SimulatedNode.ownNodeNum, msgId: first.msgId)
        rig.node.receiveText(from: alexNum, text: "\(marker) reply from a friend", replyTo: ref)
        rig.node.receiveText(from: boNum, text: "plain hello \(marker)")
        rig.node.moveFriend(alexNum, to: 41.31415926, -87.27182818)
        rig.node.setOwnPosition(lat: 48.85837009, lng: 2.29448123)
        await rig.received.wait { $0.filter { $0.portNum == MeshKit.privateAppPort }.count >= 2 }
        await rig.positions.wait { $0.count >= 2 }
        await pumpInbound(rig, into: engine, seen: seen)
        mono.set(rig.clock.nowMs() - start)

        // Nobody receipts the first text, so it runs out of attempts and fails.
        let failed = await rig.drive(stepMs: 5_000, maxSteps: 600) {
            await self.pumpInbound(rig, into: engine, seen: seen)
            return await engine.message(msgId: first.msgId)?.state == .failed
        }
        XCTAssertTrue(failed, "the text never failed")
        mono.set(rig.clock.nowMs() - start)

        // Then the link drops.
        rig.node.dropLink()
        await rig.events.wait { events in events.contains { if case .note(let n) = $0 { return n.code == .linkDown } else { return false } } }

        // Everything the layers emitted goes through the mapper, as the app will do it.
        for event in rig.events.items { log.record(DiagnosticMapper.kinds(for: event)) }
        // The field-test lines: the tracker over the same events, the sampler over known coordinates.
        var fields = DiagnosticFieldTracker()
        var tick: Int64 = 0
        for event in rig.events.items {
            tick += 1_000
            log.record(fields.kinds(for: event, nowMs: tick))
        }
        log.record(fields.flush(nowMs: tick + 1_000))
        var sampler = PositionAccuracySampler()
        let nowMs = rig.clock.nowMs()
        let nodeFix = NodePosition(nodeNum: SimulatedNode.ownNodeNum, lat: 48.85837009, lng: 2.29448123, fixTimeMs: nowMs - 2_000)
        let phoneFix = LocationFix(lat: 48.85847, lng: 2.29458, accuracyM: 6, fixTimeMs: nowMs - 1_000, source: .phone)
        let accuracy = try XCTUnwrap(sampler.sample(node: nodeFix, phone: phoneFix, nowMs: nowMs))
        log.record(accuracy)
        log.record(fields.phoneBattery(level: 71, charging: true, nowMs: tick))
        var tracker = DiagnosticOutboundTracker()
        for update in updates.items { log.record(tracker.kinds(for: update, memberCount: 2)) }
        for event in rig.senderEvents.items { log.record(DiagnosticMapper.kinds(for: event)) }
        // Errors from the layers around: their codes, never their messages.
        let leaky = "\(marker) \(pin) \(longName) 51a01001"
        log.record(.pairingFailed(code: DiagnosticCode(describing: BLEError.authenticationFailed(leaky))))
        log.record(.guardFailed(code: DiagnosticCode(describing: NodeConfigError.writeFailed(step: leaky, reason: leaky))))
        log.record(.error(area: .app, code: DiagnosticCode(describing: TransportError.connectFailed(leaky))))
        log.record(.storageFailure(file: .appState, operation: .save, code: DiagnosticCode(describing: AppSecretsError.corrupt)))
        log.record(DiagnosticMapper.kinds(for: NodeConfigGuardEvent.failed(.writeRejected(step: leaky, code: 3))))
        // Kinds the SimRig cannot produce are recorded by hand: they are closed types, so this
        // checks the redaction rule and that they reach the store and the exports.
        log.record([
            .expectedNodeRestart(stage: .apply), .setupSkipped(stage: .check, reason: DiagnosticCode("setup.no_pin")),
            .sessionNoteDuringRestart(stage: .apply, code: .connectFailed, node: nil, error: DiagnosticCode("transport.connect_failed")),
            .rollingLogPaused, .leftCrew, .sosStarted, .sosSent(channelRemoved: false), .sosCancelled,
            .receiptsEnvelope(
                direction: .sent, node: NodeTag(0xCEFE), receipts: 2, reads: 1, packetId: 0x5151,
                receiptIds: [DiagnosticMsgId(0xAB), DiagnosticMsgId(0xCD)], readIds: [DiagnosticMsgId(0xAB)], isRepeat: false),
            .receiptsEnvelope(
                direction: .received, node: NodeTag(0xCEFE), receipts: 0, reads: 3, packetId: nil, receiptIds: nil,
                readIds: nil, isRepeat: nil),
            .receiptsRequeued(packetId: 0x5151, receipts: 2, reads: 1),
            .nodeStats(node: NodeTag(SimulatedNode.ownNodeNum), battery: 61, voltage: 3.8, channelUtil: 12.5, airUtilTx: 1.25),
            .packetHeard(from: NodeTag(alexNum), port: .crew, hops: 1, snr: 6.5, rssi: -75),
            .txQueue(free: 9, maxLen: 16, lowest: 3),
        ])
        // Events: the mapper keeps the id, the kind number and the state, never the `ref`.
        let eventRef = "\(marker):secret-place"
        log.record(DiagnosticMapper.kinds(for: DeliveryUpdate.record(.outbound(OutboundMessage(
            msgId: 0xE1, payload: .event(EventMessage(sentAtMs: 1, kind: .going, ref: eventRef)), sentAtMs: 1,
            state: .heardOnMesh, attempts: 1)))))
        log.record(DiagnosticMapper.kinds(for: DeliveryUpdate.record(.incomingEvent(IncomingEvent(
            fromNode: alexNum, msgId: 0xE2, event: EventMessage(sentAtMs: 1, kind: .here, ref: eventRef),
            sentAtMs: 1, receivedAtMs: 2, hopsAway: 1)))))
        log.record(.appLaunch(appVersion: DiagnosticVersion("1.0"), build: DiagnosticVersion("1"), os: DiagnosticVersion("17.5")))
        await rig.stop()

        await log.flush()
        let snapshot = await log.saveSnapshot()
        XCTAssertNotNil(snapshot)
        let infos = await log.snapshots()
        XCTAssertFalse(infos.isEmpty, "an error event should have opened a snapshot")

        let exportURL = FileManager.default.temporaryDirectory.appendingPathComponent("diag-leak-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: exportURL) }
        try await log.export(.rolling, to: exportURL)
        let snapshotURL = FileManager.default.temporaryDirectory.appendingPathComponent("diag-leak-s-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: snapshotURL) }
        try await log.export(.snapshot(try XCTUnwrap(infos.first).id), to: snapshotURL)

        // What the run produced is really there ...
        let rolling = await log.rollingEvents()
        XCTAssertEqual(rolling.skippedLines, 0)
        let kinds = rolling.events.map(\.kind)
        XCTAssertTrue(kinds.contains { if case .outbound(_, _, .failed, _, let f) = $0 { return f != nil } else { return false } })
        XCTAssertTrue(kinds.contains { if case .incomingText(let from, _, _, true, _) = $0 { return from == NodeTag(alexNum) } else { return false } })
        XCTAssertTrue(kinds.contains { if case .positionReceived(let n, true, _) = $0 { return n == NodeTag(alexNum) } else { return false } })
        XCTAssertTrue(kinds.contains { if case .sessionNote(.linkDown, _, _) = $0 { return true } else { return false } })
        XCTAssertTrue(kinds.contains { if case .handshakeComplete = $0 { return true } else { return false } })
        XCTAssertTrue(kinds.contains(.expectedNodeRestart(stage: .apply)))
        XCTAssertTrue(kinds.contains(.setupSkipped(stage: .check, reason: DiagnosticCode("setup.no_pin"))))
        XCTAssertTrue(kinds.contains(.sosSent(channelRemoved: false)))
        XCTAssertTrue(kinds.contains(.leftCrew))
        XCTAssertTrue(kinds.contains { if case .packetHeard(let from, .crew, _, _, _) = $0 { return from == NodeTag(alexNum) } else { return false } })
        XCTAssertTrue(kinds.contains { if case .txQueue = $0 { return true } else { return false } })
        XCTAssertTrue(kinds.contains { if case .nodeStats = $0 { return true } else { return false } })
        XCTAssertTrue(kinds.contains(.phoneBattery(level: 71, charging: true)))
        XCTAssertTrue(kinds.contains(accuracy))
        XCTAssertTrue(kinds.contains { if case .outboundEvent(let id, 1, .heardOnMesh, _, _) = $0 { return id == DiagnosticMsgId(0xE1) } else { return false } })
        XCTAssertTrue(kinds.contains { if case .incomingEvent(let from, _, 3, _) = $0 { return from == NodeTag(alexNum) } else { return false } })

        // ... and none of what must stay out is in any stored or exported byte.
        var blobs: [(String, Data)] = []
        for (name, data) in await diag.store.files { blobs.append(("store/\(name)", data)) }
        blobs.append(("export", try Data(contentsOf: exportURL)))
        blobs.append(("snapshot export", try Data(contentsOf: snapshotURL)))
        XCTAssertGreaterThan(blobs.count, 3)

        let keyBytes = crewKey.rawBytes
        let invite = try CrewInvite(crewKey: crewKey, crewName: crewName).encoded()
        let forbidden: [String] = [
            marker, "secret-place", "secret_place", "outgoing one", "reply from a friend", "plain hello",
            keyBytes.map { String(format: "%02x", $0) }.joined(), keyBytes.base64EncodedString(),
            keyBytes.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: ""),
            crewKey.channelPSK.map { String(format: "%02x", $0) }.joined(), crewKey.channelPSK.base64EncodedString(),
            crewKey.channelName, String(format: "%08x", crewKey.keyId),
            invite, "festymesh", crewName,
            String(pin),
            "51a01001", "51a01002", "51a00001", "51a000fe", "!51a0", "0x51a0",
            // The same node numbers in decimal (a mapper that printed `UInt32` would leak these).
            String(alexNum), String(boNum), String(SimulatedNode.ownNodeNum),
            // The text needles as a sanitiser would write them: lowercase, separators to `_`.
            "outgoing_one", "reply_from_a_friend", "plain_hello", "\(marker)_outgoing_one",
            "\(marker)_reply_from_a_friend", "plain_hello_\(marker)", "zephyr_secret_crew", "zebulon_quillfeather",
            "bo_placeholder",
            "41.31415", "87.27182", "48.85837", "2.29448", "48.85847", "2.29458", "488584700", "22945800", "413141592", "872718281", "488583700", "22944812",
            longName, "Quillfeather", "ZQF1", "Bo Placeholder",
            "\"text\"", "\"lat\"", "\"lng\"", "\"latitude\"", "\"longitude\"", "\"altitude\"", "\"name\"",
        ]
        for (name, data) in blobs {
            for needle in forbidden {
                XCTAssertFalse(data.containsIgnoringCase(needle), "\(name) contains \(needle)")
            }
        }

        // The sources really do carry what the log must leave out (the test would be empty otherwise).
        let logLines = rig.events.logs.joined(separator: "\n")
        XCTAssertFalse(logLines.isEmpty)
        XCTAssertTrue(rig.events.items.contains { if case .position(let p) = $0 { return abs(p.lat - 41.31415926) < 1e-6 } else { return false } })
        XCTAssertTrue(updates.items.contains { if case .record(.incomingText(let t)) = $0 { return t.text.contains(marker) } else { return false } })
    }

    func testAFirmwareLogRecordLeavesOnlyItsCode() throws {
        let note = SessionNote(code: .nodeLogRecord)
        let kinds = DiagnosticMapper.kinds(for: SessionEvent.note(note))
        XCTAssertEqual(kinds, [.sessionNote(code: .nodeLogRecord, node: nil, error: nil)])
        let data = try JSONEncoder().encode(kinds)
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "[{\"sessionNote\":{\"code\":\"node_log_record\"}}]")
    }

    func testSessionLogRecordsReachTheNoteWithoutTheirText() async throws {
        let rig = await SimRig.make(.configured(crewKey, blePin: pin), friends: friends(), crew: crewKey)
        await rig.startAndWaitReady()
        rig.node.dropLink()
        await rig.events.wait { events in events.contains { if case .note(let n) = $0 { return n.code == .linkDown } else { return false } } }
        await rig.stop()
        let notes = rig.events.items.compactMap { event -> SessionNote? in
            if case .note(let n) = event { return n } else { return nil }
        }
        XCTAssertTrue(notes.contains { $0.code == .linkDown })
        for note in notes {
            let json = String(decoding: try JSONEncoder().encode(DiagnosticMapper.kinds(for: SessionEvent.note(note))), as: UTF8.self)
            XCTAssertFalse(json.contains("link down:"), json)
        }
    }

    /// The scan itself: a needle in the bytes is found whatever its case, and a near miss is not.
    func testTheByteScanFindsWhatItIsAskedFor() {
        let data = Data("xx {\"Text\":\"ZZMarkerQ7X3\"} yy".utf8)
        XCTAssertTrue(data.containsIgnoringCase("zzmarkerq7x3"))
        XCTAssertTrue(data.containsIgnoringCase("\"text\""))
        XCTAssertFalse(data.containsIgnoringCase("zzmarkerq7x4"))
        XCTAssertFalse(Data().containsIgnoringCase("a"))
    }
}
