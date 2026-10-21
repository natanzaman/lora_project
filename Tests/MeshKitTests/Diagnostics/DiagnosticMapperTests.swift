import Foundation
import XCTest
@testable import MeshKit

final class DiagnosticMapperTests: XCTestCase {
    private func outbound(
        _ state: DeliveryState, attempts: Int = 1, failure: DeliveryFailure? = nil, text: String = "hello there"
    ) -> OutboundMessage {
        OutboundMessage(msgId: 0x0123_4567_89AB_CDEF, text: text, sentAtMs: 1, state: state, attempts: attempts, failure: failure)
    }

    // MARK: Delivery

    func testEveryDeliveryStateMapsToAnOutboundKindWithTheTextSizeOnly() throws {
        for state in [DeliveryState.queued, .handedToNode, .heardOnMesh, .delivered, .failed, .sent] {
            let failure: DeliveryFailure? = state == .failed ? .noReceipt : nil
            let kinds = DiagnosticMapper.kinds(for: DeliveryUpdate.record(.outbound(outbound(state, failure: failure, text: "h\u{e9}llo"))))
            XCTAssertEqual(kinds, [.outbound(
                msgId: DiagnosticMsgId(0x0123_4567_89AB_CDEF), bytes: 6, state: state, attempt: 1,
                failure: failure.map { DiagnosticMapper.code(for: $0) })], "\(state)")
            XCTAssertEqual(kinds.first?.level, state == .failed ? .error : .info)
        }
    }

    func testAnUnchangedOutboundRecordMapsToNothingWhenThePreviousIsGiven() {
        let before = outbound(.handedToNode)
        var after = before
        after.deliveredTo = [1, 2]            // a receipt from one more member: not a state change
        after.updatedAtMs = 99
        XCTAssertTrue(DiagnosticMapper.kinds(for: DeliveryUpdate.record(.outbound(after)), previous: before).isEmpty)
        after.attempts = 2
        XCTAssertEqual(DiagnosticMapper.kinds(for: DeliveryUpdate.record(.outbound(after)), previous: before).count, 1)
        after.attempts = 1
        after.state = .heardOnMesh
        XCTAssertEqual(DiagnosticMapper.kinds(for: DeliveryUpdate.record(.outbound(after)), previous: before).count, 1)
        after.state = .handedToNode
        after.failure = .expired
        XCTAssertEqual(DiagnosticMapper.kinds(for: DeliveryUpdate.record(.outbound(after)), previous: before).count, 1)
    }

    // MARK: Events (fable-40 #29)

    private func eventRecord(
        _ state: DeliveryState, attempts: Int = 1, failure: DeliveryFailure? = nil, kind: EventKind = .going,
        ref: String? = "zzrefq7x3:secret-place"
    ) -> OutboundMessage {
        OutboundMessage(
            msgId: 0x0123_4567_89AB_CDEF, payload: .event(EventMessage(sentAtMs: 1, kind: kind, ref: ref, code: 7, etaMin: 15)),
            sentAtMs: 1, state: state, attempts: attempts, failure: failure)
    }

    func testEveryDeliveryStateOfAnEventMapsToAnOutboundEventKindWithNoRef() throws {
        for state in [DeliveryState.queued, .handedToNode, .heardOnMesh, .delivered, .failed, .sent] {
            let failure: DeliveryFailure? = state == .failed ? .superseded : nil
            let kinds = DiagnosticMapper.kinds(for: DeliveryUpdate.record(.outbound(eventRecord(state, failure: failure, kind: .checkedIn))))
            XCTAssertEqual(kinds, [.outboundEvent(
                msgId: DiagnosticMsgId(0x0123_4567_89AB_CDEF), kind: Int(EventKind.checkedIn.rawValue), state: state,
                attempt: 1, failure: failure.map { DiagnosticMapper.code(for: $0) })], "\(state)")
            let json = String(decoding: try JSONEncoder().encode(kinds), as: UTF8.self)
            XCTAssertFalse(json.contains("zzrefq7x3"), json)
            XCTAssertFalse(json.contains("secret"), json)
        }
    }

    func testAnUnchangedOutboundEventRecordMapsToNothingWhenThePreviousIsGiven() {
        let before = eventRecord(.handedToNode)
        var after = before
        after.deliveredTo = [1, 2]            // a receipt from one more member: not a state change
        after.updatedAtMs = 99
        XCTAssertTrue(DiagnosticMapper.kinds(for: DeliveryUpdate.record(.outbound(after)), previous: before).isEmpty)
        after.attempts = 2
        XCTAssertEqual(DiagnosticMapper.kinds(for: DeliveryUpdate.record(.outbound(after)), previous: before).count, 1)
        after.attempts = 1
        after.state = .heardOnMesh
        XCTAssertEqual(DiagnosticMapper.kinds(for: DeliveryUpdate.record(.outbound(after)), previous: before).count, 1)
        after.state = .handedToNode
        after.failure = .superseded
        XCTAssertEqual(DiagnosticMapper.kinds(for: DeliveryUpdate.record(.outbound(after)), previous: before).count, 1)
    }

    func testAnIncomingEventMapsToItsSenderIdKindAndHopsOnly() throws {
        let incoming = IncomingEvent(
            fromNode: 0x51A0_1001, msgId: 0xAB, event: EventMessage(sentAtMs: 5, kind: .here, ref: "zzrefq7x3:secret-place"),
            sentAtMs: 5, receivedAtMs: 6, hopsAway: 2)
        let kinds = DiagnosticMapper.kinds(for: DeliveryUpdate.record(.incomingEvent(incoming)))
        XCTAssertEqual(kinds, [.incomingEvent(
            from: NodeTag(0x51A0_1001), msgId: DiagnosticMsgId(0xAB), kind: Int(EventKind.here.rawValue), hops: 2)])
        XCTAssertEqual(kinds.first?.level, .info)
        let json = String(decoding: try JSONEncoder().encode(kinds), as: UTF8.self)
        XCTAssertFalse(json.contains("zzrefq7x3"), json)
    }

    func testTheTrackerEmitsAnOutboundEventOnlyWhenItChanges() {
        var tracker = DiagnosticOutboundTracker()
        let queued = eventRecord(.queued, attempts: 0)
        XCTAssertEqual(tracker.kinds(for: .record(.outbound(queued))).count, 1)
        XCTAssertTrue(tracker.kinds(for: .record(.outbound(queued))).isEmpty)
        var receipted = queued
        receipted.recipients = [RecipientStatus(node: 1)]
        XCTAssertTrue(tracker.kinds(for: .record(.outbound(receipted))).isEmpty)
        XCTAssertEqual(tracker.kinds(for: .record(.outbound(eventRecord(.handedToNode)))).count, 1)
        XCTAssertEqual(tracker.kinds(for: .record(.outbound(eventRecord(.failed, failure: .superseded)))).count, 1)
    }

    func testTheTrackerEmitsOnlyChangesAndKeepsNoText() {
        var tracker = DiagnosticOutboundTracker(capacity: 2)
        let queued = outbound(.queued, attempts: 0)
        XCTAssertEqual(tracker.kinds(for: .record(.outbound(queued))).count, 1)
        XCTAssertTrue(tracker.kinds(for: .record(.outbound(queued))).isEmpty)
        var receipted = queued
        receipted.recipients = [RecipientStatus(node: 1)]
        XCTAssertTrue(tracker.kinds(for: .record(.outbound(receipted))).isEmpty)
        XCTAssertEqual(tracker.kinds(for: .record(.outbound(outbound(.handedToNode)))).count, 1)
        XCTAssertEqual(tracker.kinds(for: .record(.outbound(outbound(.failed, failure: .noReceipt)))).count, 1)
        // The record that failed later gets a receipt and is delivered: another change.
        XCTAssertEqual(tracker.kinds(for: .record(.outbound(outbound(.delivered)))).count, 1)
        // The capacity is bounded: an old id is forgotten and reported again.
        var other = queued
        other.msgId = 2
        var third = queued
        third.msgId = 3
        XCTAssertEqual(tracker.kinds(for: .record(.outbound(other))).count, 1)
        XCTAssertEqual(tracker.kinds(for: .record(.outbound(third))).count, 1)
        XCTAssertEqual(tracker.kinds(for: .record(.outbound(queued))).count, 1)
    }

    func testAnIncomingTextIsItsSenderTagIdSizeAndWhetherItIsAReply() {
        let text = IncomingText(fromNode: 0x51A0_1001, msgId: 7, text: "caf\u{e9} \u{1F600}", sentAtMs: 1, receivedAtMs: 2,
                                replyTo: Receipt(fromNode: 5, msgId: 6))
        XCTAssertEqual(DiagnosticMapper.kinds(for: DeliveryUpdate.record(.incomingText(text))), [
            .incomingText(from: NodeTag(0x1001), msgId: DiagnosticMsgId(7), bytes: 10, isReply: true, hops: nil)])
        var plain = text
        plain.replyTo = nil
        XCTAssertEqual(DiagnosticMapper.kinds(for: DeliveryUpdate.record(.incomingText(plain))), [
            .incomingText(from: NodeTag(0x1001), msgId: DiagnosticMsgId(7), bytes: 10, isReply: false, hops: nil)])
    }

    func testAnIncomingTextCarriesTheHopsItArrivedWith() {
        let text = IncomingText(fromNode: 0x51A0_1001, msgId: 7, text: "hi", sentAtMs: 1, receivedAtMs: 2, hopsAway: 2)
        XCTAssertEqual(DiagnosticMapper.kinds(for: DeliveryUpdate.record(.incomingText(text))), [
            .incomingText(from: NodeTag(0x1001), msgId: DiagnosticMsgId(7), bytes: 2, isReply: false, hops: 2)])
    }

    func testARosterAnnounceKeepsTheSenderAndTheMemberCountOnly() throws {
        let announce = RosterAnnounce(sentAtMs: 1, uid: "uid-secret", displayName: "Zebulon", nodeNum: 0x51A0_1001)
        let kinds = DiagnosticMapper.kinds(for: DeliveryUpdate.roster(fromNode: 0x51A0_1001, announce), memberCount: 4)
        XCTAssertEqual(kinds, [.rosterAnnounce(from: NodeTag(0x1001), memberCount: 4)])
        let json = String(decoding: try JSONEncoder().encode(kinds), as: UTF8.self)
        XCTAssertFalse(json.contains("Zebulon"))
        XCTAssertFalse(json.contains("uid-secret"))
    }

    func testADroppedEnvelopeKeepsOnlyAKnownReasonAsACode() {
        XCTAssertEqual(DiagnosticMapper.kinds(for: DeliveryUpdate.dropped(fromNode: 0x1234_ABCD, reason: "authFailed")),
                       [.droppedEnvelope(from: NodeTag(0xABCD), reason: DiagnosticCode("envelope.auth_failed"))])
        XCTAssertEqual(DiagnosticMapper.kinds(for: DeliveryUpdate.dropped(fromNode: 1, reason: "duplicate")),
                       [.droppedEnvelope(from: NodeTag(1), reason: DiagnosticCode("replay.duplicate"))])
        XCTAssertEqual(DiagnosticMapper.kinds(for: DeliveryUpdate.dropped(fromNode: 1, reason: "storageFailed")),
                       [.droppedEnvelope(from: NodeTag(1), reason: DiagnosticCode("delivery.storage_failed"))])
        XCTAssertEqual(DiagnosticMapper.kinds(for: DeliveryUpdate.dropped(fromNode: 1, reason: "hello my pin is 1234")),
                       [.droppedEnvelope(from: NodeTag(1), reason: DiagnosticCode("other.unknown_reason"))])
    }

    func testAMemberHeardKeepsTheTagOnly() {
        XCTAssertEqual(DiagnosticMapper.kinds(for: DeliveryUpdate.memberHeard(node: 0xF1B1_CEFE, atMs: 5)),
                       [.memberHeard(node: NodeTag(0xCEFE))])
    }

    /// P4-14: the packet id and the msg ids join the phone's log to the other side's packet log;
    /// the sender node of each pair is never copied (only the envelope's node, as a tag).
    func testReceiptsEventsMapToTheEnvelopeKindWithPacketAndMsgIds() {
        let pairs = [Receipt(fromNode: 0xAAAA_0001, msgId: 0xAB), Receipt(fromNode: 0xAAAA_0001, msgId: 0xCD),
                     Receipt(fromNode: 0xBBBB_0002, msgId: 0xEF)]
        XCTAssertEqual(
            DiagnosticMapper.kinds(for: DeliveryUpdate.receiptsSent(
                fromNode: 0xF1B1_CEFE, packetId: 0x1234, receipts: pairs, reads: [pairs[0]], isRepeat: true)),
            [.receiptsEnvelope(
                direction: .sent, node: NodeTag(0xCEFE), receipts: 3, reads: 1, packetId: 0x1234,
                receiptIds: [DiagnosticMsgId(0xAB), DiagnosticMsgId(0xCD), DiagnosticMsgId(0xEF)],
                readIds: [DiagnosticMsgId(0xAB)], isRepeat: true)])
        XCTAssertEqual(
            DiagnosticMapper.kinds(for: DeliveryUpdate.receiptsReceived(
                fromNode: 0xF1B1_CEFE, packetId: 0x99, receipts: [], reads: Array(pairs.prefix(2)))),
            [.receiptsEnvelope(
                direction: .received, node: NodeTag(0xCEFE), receipts: 0, reads: 2, packetId: 0x99,
                receiptIds: [], readIds: [DiagnosticMsgId(0xAB), DiagnosticMsgId(0xCD)], isRepeat: nil)])
    }

    func testARequeuedEnvelopeMapsToItsCounts() {
        XCTAssertEqual(DiagnosticMapper.kinds(for: DeliveryUpdate.receiptsRequeued(packetId: 0x42, receipts: 3, reads: 1)),
                       [.receiptsRequeued(packetId: 0x42, receipts: 3, reads: 1)])
    }

    // MARK: Packet sender

    func testPacketOutcomesBecomeCodesWithoutNames() {
        XCTAssertEqual(DiagnosticMapper.kinds(for: PacketSenderEvent.result(packetId: 9, outcome: .handedToNode)),
                       [.packetResult(packetId: 9, outcome: DiagnosticCode("packet.handed_to_node"))])
        XCTAssertEqual(DiagnosticMapper.code(for: PacketOutcome.heardOnMesh).rawValue, "packet.heard_on_mesh")
        XCTAssertEqual(DiagnosticMapper.code(for: PacketOutcome.rejectedByNode(code: 3)).rawValue, "packet.rejected.3")
        XCTAssertEqual(DiagnosticMapper.code(for: PacketOutcome.tooLarge).rawValue, "packet.too_large")
        XCTAssertEqual(DiagnosticMapper.code(for: PacketOutcome.failed(code: 5, name: "MAX_RETRANSMIT")).rawValue, "packet.failed.5")
        XCTAssertEqual(DiagnosticMapper.code(for: PacketOutcome.linkLost).rawValue, "packet.link_lost")
        XCTAssertEqual(DiagnosticMapper.kinds(for: PacketSenderEvent.state(.ready(myNodeNum: 0x51A0_0001))), [.senderAvailability(ready: true)])
        XCTAssertEqual(DiagnosticMapper.kinds(for: PacketSenderEvent.state(.unavailable)), [.senderAvailability(ready: false)])
    }

    // MARK: Session

    func testSessionStatesLoseTheirNodeNumber() {
        XCTAssertEqual(DiagnosticMapper.kinds(for: SessionEvent.state(.stopped)), [.sessionState(state: .stopped, attempt: nil)])
        XCTAssertEqual(DiagnosticMapper.kinds(for: SessionEvent.state(.connecting)), [.sessionState(state: .connecting, attempt: nil)])
        XCTAssertEqual(DiagnosticMapper.kinds(for: SessionEvent.state(.handshaking)), [.sessionState(state: .handshaking, attempt: nil)])
        XCTAssertEqual(DiagnosticMapper.kinds(for: SessionEvent.state(.ready(myNodeNum: 0x51A0_0001))), [.sessionState(state: .ready, attempt: nil)])
        XCTAssertEqual(DiagnosticMapper.kinds(for: SessionEvent.state(.waitingToReconnect(attempt: 3))),
                       [.sessionState(state: .waitingToReconnect, attempt: 3)])
    }

    func testHandshakeCompleteIsTheOwnNodeTagAndNodesReloadedIsACount() {
        XCTAssertEqual(DiagnosticMapper.kinds(for: SessionEvent.handshakeComplete(MyNodeSummary(nodeNum: 0xF1B1_CEFE, firmwareVersion: "2.7.0"))),
                       [.handshakeComplete(node: NodeTag(0xCEFE))])
        XCTAssertEqual(DiagnosticMapper.kinds(for: SessionEvent.nodesReloaded([])), [.nodesReloaded(count: 0)])
    }

    func testSessionNotesKeepTheirCodeTagAndErrorCode() {
        let note = SessionNote(code: .undecodablePosition, node: 0x51A0_1001, error: DiagnosticCode("other.decoding_error"))
        XCTAssertEqual(DiagnosticMapper.kinds(for: SessionEvent.note(note)),
                       [.sessionNote(code: .undecodablePosition, node: NodeTag(0x1001), error: DiagnosticCode("other.decoding_error"))])
        XCTAssertEqual(DiagnosticMapper.kinds(for: SessionEvent.note(SessionNote(code: .linkDown))),
                       [.sessionNote(code: .linkDown, node: nil, error: nil)])
    }

    func testAPositionWithoutAFixIsMissingNotACoordinate() {
        let kinds = DiagnosticMapper.kinds(for: SessionEvent.note(SessionNote(code: .positionWithoutFix, node: 0x51A0_1001)))
        XCTAssertEqual(kinds, [.positionReceived(node: NodeTag(0x1001), present: false, ageSec: nil)])
    }

    func testAPositionKeepsPresentAndTheAgeInSecondsAndNoCoordinates() throws {
        let position = NodePosition(
            nodeNum: 0x51A0_1001, lat: 41.31415926, lng: -87.27182818, altitudeM: 321, fixTimeMs: 1_000_000,
            receivedAtMs: 1_090_500, satsInView: 7)
        let kinds = DiagnosticMapper.kinds(for: SessionEvent.position(position))
        XCTAssertEqual(kinds, [.positionReceived(node: NodeTag(0x1001), present: true, ageSec: 90)])
        let json = String(decoding: try JSONEncoder().encode(kinds), as: UTF8.self)
        for forbidden in ["41.3", "87.2", "321", "lat", "lng", "altitude", "satsInView"] {
            XCTAssertFalse(json.contains(forbidden), "\(forbidden) in \(json)")
        }
        // The GPS timestamp wins over the send time when the node gave one.
        var stamped = position
        stamped.gpsTimestampMs = 1_060_000
        XCTAssertEqual(DiagnosticMapper.kinds(for: SessionEvent.position(stamped)),
                       [.positionReceived(node: NodeTag(0x1001), present: true, ageSec: 30)])
        // No usable time: no age.
        var untimed = position
        untimed.fixTimeMs = 0
        XCTAssertEqual(DiagnosticMapper.kinds(for: SessionEvent.position(untimed)),
                       [.positionReceived(node: NodeTag(0x1001), present: true, ageSec: nil)])
    }

    func testFreeTextAndBulkEventsAreDropped() {
        XCTAssertTrue(DiagnosticMapper.kinds(for: SessionEvent.log("link down: 51a01001 said hello")).isEmpty)
        XCTAssertTrue(DiagnosticMapper.kinds(for: SessionEvent.debugText("node log text")).isEmpty)
        XCTAssertTrue(DiagnosticMapper.kinds(for: SessionEvent.queueStatus(free: 1, maxlen: 16)).isEmpty)
        XCTAssertTrue(DiagnosticMapper.kinds(for: SessionEvent.nodeUpdated(MeshNode(num: 5))).isEmpty)
    }

    // MARK: Node configuration

    func testGuardEventsAndExecutorStatusKeepCountsAndCodes() {
        XCTAssertEqual(DiagnosticMapper.kinds(for: NodeConfigGuardEvent.notConfiguredForCrew), [.guardNotConfiguredForCrew])
        XCTAssertEqual(DiagnosticMapper.kinds(for: NodeConfigGuardEvent.failed(.writeRejected(step: "secret step", code: 2))),
                       [.guardFailed(code: DiagnosticCode("node_config.write_rejected"))])
        XCTAssertEqual(DiagnosticMapper.kind(for: NodeConfigStatus(busy: true, transactionOpen: false, nodeRestarting: true, markedNodes: [1, 2])),
                       .executorStatus(busy: true, transactionOpen: false, nodeRestarting: true, markedNodes: 2))
    }

    // MARK: The level rule

    func testTheLevelRuleMatchesThePlan() {
        let errors: [DiagnosticKind] = [
            .sessionNote(code: .connectFailed, node: nil, error: nil), .sessionNote(code: .wantConfigWriteFailed, node: nil, error: nil),
            .sessionNote(code: .handshakeTimeout, node: nil, error: nil), .sessionNote(code: .handshakeWithoutMyInfo, node: nil, error: nil),
            .sessionNote(code: .linkDown, node: nil, error: nil),
            .outbound(msgId: DiagnosticMsgId(1), bytes: 1, state: .failed, attempt: 3, failure: DiagnosticCode("delivery.no_receipt")),
            .pairingFailed(code: DiagnosticCode("x")), .setupResult(stage: .apply, ok: false, code: DiagnosticCode("x"), differing: nil),
            .storageFailure(file: .appState, operation: .load, code: DiagnosticCode("x")), .guardFailed(code: DiagnosticCode("x")),
            .error(area: .user, code: DiagnosticCode("x")),
        ]
        for kind in errors { XCTAssertEqual(kind.level, .error, "\(kind)") }
        let notErrors: [DiagnosticKind] = [
            .sessionState(state: .waitingToReconnect, attempt: 1), .sessionState(state: .ready, attempt: nil),
            .outbound(msgId: DiagnosticMsgId(1), bytes: 1, state: .delivered, attempt: 1, failure: nil),
            .setupResult(stage: .check, ok: true, code: DiagnosticCode("x"), differing: 2),
            .pairingStarted, .manualSnapshot, .incomingText(from: NodeTag(1), msgId: DiagnosticMsgId(1), bytes: 1, isReply: false, hops: nil),
            .droppedEnvelope(from: NodeTag(1), reason: DiagnosticCode("x")), .guardNotConfiguredForCrew,
            .packetResult(packetId: 1, outcome: DiagnosticCode("packet.too_large")),
            .sessionNote(code: .nodeLogRecord, node: nil, error: nil), .sessionNote(code: .heartbeatFailed, node: nil, error: nil),
            .bluetoothState(state: .poweredOff), .locationPermission(permission: .denied),
        ]
        for kind in notErrors { XCTAssertNotEqual(kind.level, .error, "\(kind)") }
        XCTAssertEqual(DiagnosticKind.sessionNote(code: .nodeLogRecord, node: nil, error: nil).level, .info)
        XCTAssertEqual(DiagnosticKind.sessionState(state: .waitingToReconnect, attempt: 2).level, .warning)
        XCTAssertEqual(DiagnosticKind.packetResult(packetId: 1, outcome: DiagnosticCode("packet.handed_to_node")).level, .info)
    }

    func testEveryKindHasTheAreaTheModelPromises() {
        XCTAssertEqual(DiagnosticKind.error(area: .user, code: DiagnosticCode("x")).area, .user)
        XCTAssertEqual(DiagnosticKind.pairingStarted.area, .pairing)
        XCTAssertEqual(DiagnosticKind.positionReceived(node: NodeTag(1), present: true, ageSec: nil).area, .position)
        XCTAssertEqual(DiagnosticKind.guardNotConfiguredForCrew.area, .nodeConfig)
        XCTAssertEqual(DiagnosticKind.storageFailure(file: .secrets, operation: .save, code: DiagnosticCode("x")).area, .storage)
        XCTAssertEqual(DiagnosticKind.logsShared.area, .app)
        XCTAssertEqual(DiagnosticKind.memberHeard(node: NodeTag(1)).area, .delivery)
        XCTAssertEqual(DiagnosticKind.senderAvailability(ready: true).area, .link)
    }

    func testEveryKindSurvivesAJsonRoundTrip() throws {
        let kinds: [DiagnosticKind] = [
            .appLaunch(appVersion: DiagnosticVersion("1.0"), build: DiagnosticVersion("2"), os: DiagnosticVersion("17.5")),
            .scenePhase(phase: .background), .bluetoothState(state: .poweredOn), .locationPermission(permission: .whenInUse),
            .logsShared, .logsDeleted, .manualSnapshot, .sessionState(state: .waitingToReconnect, attempt: 4),
            .handshakeComplete(node: NodeTag(0xABCD)), .nodesReloaded(count: 3),
            .sessionNote(code: .connectFailed, node: NodeTag(1), error: DiagnosticCode("transport.connect_failed")),
            .sessionNoteDuringRestart(stage: .apply, code: .connectFailed, node: NodeTag(1), error: DiagnosticCode("transport.connect_failed")),
            .senderAvailability(ready: false), .pairingStarted, .pairingFailed(code: DiagnosticCode("ble.authentication_failed")),
            .outbound(msgId: DiagnosticMsgId(0xFF), bytes: 5, state: .failed, attempt: 2, failure: DiagnosticCode("delivery.no_receipt")),
            .incomingText(from: NodeTag(2), msgId: DiagnosticMsgId(1), bytes: 3, isReply: true, hops: nil),
            .receiptsEnvelope(
                direction: .received, node: NodeTag(3), receipts: 2, reads: 1, packetId: nil, receiptIds: nil,
                readIds: nil, isRepeat: nil),
            .receiptsEnvelope(
                direction: .sent, node: NodeTag(3), receipts: 1, reads: 1, packetId: 9,
                receiptIds: [DiagnosticMsgId(1)], readIds: [DiagnosticMsgId(1)], isRepeat: false),
            .receiptsRequeued(packetId: 9, receipts: 1, reads: 0),
            .rosterAnnounce(from: NodeTag(4), memberCount: nil), .droppedEnvelope(from: NodeTag(5), reason: DiagnosticCode("x")),
            .memberHeard(node: NodeTag(6)), .packetResult(packetId: 77, outcome: DiagnosticCode("packet.failed.5")),
            .positionReceived(node: NodeTag(7), present: true, ageSec: 12),
            .setupStarted(stage: .restartAndSetUp), .setupResult(stage: .fixGps, ok: true, code: DiagnosticCode("ok"), differing: 4),
            .guardRemoved(written: 2), .guardNotConfiguredForCrew, .guardFailed(code: DiagnosticCode("x")),
            .executorStatus(busy: true, transactionOpen: true, nodeRestarting: false, markedNodes: 1),
            .storageFailure(file: .deliveryQueue, operation: .save, code: DiagnosticCode("delivery.storage_failed")),
            .error(area: .user, code: DiagnosticCode("user.test")),
        ]
        for kind in kinds {
            let event = DiagnosticEvent(seq: 1, wallMs: 2, monoMs: 3, launch: "0badf00d", level: kind.level, area: kind.area, kind: kind)
            let data = try JSONEncoder().encode(event)
            XCTAssertEqual(try JSONDecoder().decode(DiagnosticEvent.self, from: data), event, "\(kind)")
            XCTAssertFalse(DiagnosticFormat.line(event, timeZone: TimeZone(secondsFromGMT: 0)!).isEmpty)
        }
    }

    /// Review minor f: an announce carries one member, so the mapper invents no member count.
    func testARosterAnnounceHasNoMemberCountUnlessTheCallerGivesOne() {
        let announce = RosterAnnounce(sentAtMs: 1, uid: "u", displayName: "n", nodeNum: 0x51A0_1001)
        let kinds = DiagnosticMapper.kinds(for: DeliveryUpdate.roster(fromNode: 0x51A0_1001, announce))
        XCTAssertEqual(kinds, [.rosterAnnounce(from: NodeTag(0x1001), memberCount: nil)])
        var tracker = DiagnosticOutboundTracker()
        XCTAssertEqual(
            tracker.kinds(for: DeliveryUpdate.roster(fromNode: 0x51A0_1001, announce)),
            [.rosterAnnounce(from: NodeTag(0x1001), memberCount: nil)])
    }

    // MARK: Draft 10

    func testASentEventIsAnInfoOutboundEventKindWithStateSent() {
        let kinds = DiagnosticMapper.kinds(for: DeliveryUpdate.record(.outbound(eventRecord(.sent, attempts: 2, kind: .going))))
        XCTAssertEqual(kinds.count, 1)
        XCTAssertEqual(kinds.first?.level, .info)
        guard case .outboundEvent(_, _, let state, let attempt, let failure)? = kinds.first else { return XCTFail("\(kinds)") }
        XCTAssertEqual(state, .sent)
        XCTAssertEqual(attempt, 2)
        XCTAssertNil(failure)
        XCTAssertTrue(kinds[0].fields.contains { $0.key == "state" && $0.value == "sent" }, "\(kinds[0].fields)")
    }

    func testAFriendProfileMapsToTheRosterAnnounceKindWithNoUidOrName() throws {
        let update = DeliveryUpdate.friendProfile(owner: "uid-secret", displayName: "Zebulon", nodeNum: 0x51A0_1001, sentAtMs: 5)
        let kinds = DiagnosticMapper.kinds(for: update, memberCount: 3)
        XCTAssertEqual(kinds, [.rosterAnnounce(from: NodeTag(0x1001), memberCount: 3)])
        let json = String(decoding: try JSONEncoder().encode(kinds), as: UTF8.self)
        XCTAssertFalse(json.contains("Zebulon"))
        XCTAssertFalse(json.contains("uid-secret"))
        // The tracker has no record to compare: it passes the mapping through, every time.
        var tracker = DiagnosticOutboundTracker()
        XCTAssertEqual(tracker.kinds(for: update), [.rosterAnnounce(from: NodeTag(0x1001), memberCount: nil)])
        XCTAssertEqual(tracker.kinds(for: update), [.rosterAnnounce(from: NodeTag(0x1001), memberCount: nil)])
    }

    func testTheTrackerReportsTheMoveToSentOnce() {
        var tracker = DiagnosticOutboundTracker()
        let handed = eventRecord(.handedToNode, attempts: 2, kind: .going)
        XCTAssertEqual(tracker.kinds(for: DeliveryUpdate.record(.outbound(handed))).count, 1)
        let sent = eventRecord(.sent, attempts: 2, kind: .going)
        XCTAssertEqual(tracker.kinds(for: DeliveryUpdate.record(.outbound(sent))).count, 1)
        XCTAssertEqual(tracker.kinds(for: DeliveryUpdate.record(.outbound(sent))), [])
    }
}
