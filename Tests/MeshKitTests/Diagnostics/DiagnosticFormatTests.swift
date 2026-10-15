import Foundation
import XCTest
@testable import MeshKit

final class DiagnosticFormatTests: XCTestCase {
    private let utc = TimeZone(secondsFromGMT: 0)!

    private func event(wallMs: Int64, monoMs: Int64, level: DiagnosticLevel, kind: DiagnosticKind) -> DiagnosticEvent {
        DiagnosticEvent(seq: 1, wallMs: wallMs, monoMs: monoMs, launch: "0badf00d", level: level, area: kind.area, kind: kind)
    }

    /// 2023-11-14 14:02:11.204 UTC
    private let wall: Int64 = 1_699_970_531_204

    func testTheLineIsTimeMonoLevelAreaKindAndFields() {
        let kind = DiagnosticKind.sessionNote(code: .connectFailed, node: NodeTag(0xF1B1_CEFE), error: DiagnosticCode("transport.connect_failed"))
        let line = DiagnosticFormat.line(event(wallMs: wall, monoMs: 812_345, level: .error, kind: kind), timeZone: utc)
        XCTAssertEqual(line, "14:02:11.204 +812.3 E link connect_failed reason=transport.connect_failed node=cefe")
    }

    func testTheTimeZoneIsAppliedToTheClockOnly() {
        let kind = DiagnosticKind.pairingStarted
        let plus2 = TimeZone(secondsFromGMT: 2 * 3600)!
        XCTAssertEqual(DiagnosticFormat.line(event(wallMs: wall, monoMs: 0, level: .info, kind: kind), timeZone: plus2),
                       "16:02:11.204 +0.0 I pairing pairing_started")
        let minus5 = TimeZone(secondsFromGMT: -5 * 3600)!
        XCTAssertEqual(DiagnosticFormat.line(event(wallMs: wall, monoMs: 0, level: .info, kind: kind), timeZone: minus5),
                       "09:02:11.204 +0.0 I pairing pairing_started")
    }

    func testTheClockPadsAndWrapsAroundMidnight() {
        let kind = DiagnosticKind.logsShared
        // 00:00:00.007 and 23:59:59.999 UTC
        let midnight: Int64 = 1_699_920_000_007
        XCTAssertTrue(DiagnosticFormat.line(event(wallMs: midnight, monoMs: 5, level: .info, kind: kind), timeZone: utc).hasPrefix("00:00:00.007 +0.0 "))
        XCTAssertTrue(DiagnosticFormat.line(event(wallMs: midnight - 8, monoMs: 5, level: .info, kind: kind), timeZone: utc).hasPrefix("23:59:59.999 "))
        XCTAssertEqual(DiagnosticFormat.line(event(wallMs: 0, monoMs: 5, level: .info, kind: kind), timeZone: utc).prefix(12), "00:00:00.000")
    }

    func testLevelLettersAndLongMonotonicTimes() {
        XCTAssertEqual(DiagnosticFormat.letter(.info), "I")
        XCTAssertEqual(DiagnosticFormat.letter(.warning), "W")
        XCTAssertEqual(DiagnosticFormat.letter(.error), "E")
        XCTAssertEqual(DiagnosticFormat.seconds(-5), "0.0")
        XCTAssertEqual(DiagnosticFormat.seconds(86_400_999), "86400.9")
    }

    func testFieldsOfTheMainKinds() {
        let out = event(wallMs: wall, monoMs: 1_000, level: .error, kind: .outbound(
            msgId: DiagnosticMsgId(0xAB), bytes: 12, state: .failed, attempt: 3, failure: DiagnosticCode("delivery.no_receipt")))
        XCTAssertEqual(DiagnosticFormat.line(out, timeZone: utc),
                       "14:02:11.204 +1.0 E delivery outbound id=00000000000000ab bytes=12 state=failed attempt=3 failure=delivery.no_receipt")
        let pos = event(wallMs: wall, monoMs: 1_000, level: .info, kind: .positionReceived(node: NodeTag(0x1001), present: true, ageSec: 9))
        XCTAssertTrue(DiagnosticFormat.line(pos, timeZone: utc).hasSuffix("position position_received node=1001 present=true age_s=9"))
        let state = event(wallMs: wall, monoMs: 1_000, level: .warning, kind: .sessionState(state: .waitingToReconnect, attempt: 2))
        XCTAssertTrue(DiagnosticFormat.line(state, timeZone: utc).hasSuffix("W link session_state state=waitingToReconnect attempt=2"))
    }

    func testTheTriggerCodeNamesASnapshotAfterTheErrorOrTheKind() {
        XCTAssertEqual(DiagnosticKind.error(area: .app, code: DiagnosticCode("test.boom")).triggerCode.rawValue, "test.boom")
        XCTAssertEqual(DiagnosticKind.sessionNote(code: .linkDown, node: nil, error: nil).triggerCode.rawValue, "link_down")
        XCTAssertEqual(DiagnosticKind.pairingFailed(code: DiagnosticCode("x")).triggerCode.rawValue, "pairing_failed")
        XCTAssertEqual(DiagnosticKind.guardFailed(code: DiagnosticCode("x")).triggerCode.rawValue, "guard_failed")
    }

    func testTheNewKindsHaveNamesFieldsLevelsAndAreas() {
        let rows: [(DiagnosticKind, String, DiagnosticLevel, DiagnosticArea)] = [
            (.expectedNodeRestart(stage: .apply), "nodeConfig expected_node_restart stage=apply", .info, .nodeConfig),
            (.sessionNoteDuringRestart(stage: .apply, code: .connectFailed, node: NodeTag(0xF1B1_CEFE), error: DiagnosticCode("transport.connect_failed")),
             "link connect_failed stage=apply reason=transport.connect_failed node=cefe", .warning, .link),
            (.setupSkipped(stage: .check, reason: DiagnosticCode("setup.no_pin")),
             "nodeConfig setup_skipped stage=check reason=setup.no_pin", .info, .nodeConfig),
            (.rollingLogPaused, "app rolling_log_paused", .warning, .app),
            (.leftCrew, "app left_crew", .info, .app),
            (.sosStarted, "user sos_started", .info, .user),
            (.sosSent(channelRemoved: true), "user sos_sent channel_removed=true", .info, .user),
            (.sosCancelled, "user sos_cancelled", .info, .user),
        ]
        for (kind, text, level, area) in rows {
            XCTAssertEqual(kind.level, level, text)
            XCTAssertEqual(kind.area, area, text)
            let line = DiagnosticFormat.line(event(wallMs: wall, monoMs: 0, level: kind.level, kind: kind), timeZone: utc)
            XCTAssertTrue(line.hasSuffix(text), line)
            let data = try? JSONEncoder().encode(kind)
            XCTAssertEqual(data.flatMap { try? JSONDecoder().decode(DiagnosticKind.self, from: $0) }, kind)
        }
    }

    // MARK: Field-test kinds

    func testTheFieldTestKindsHaveNamesFieldsLevelsAndAreas() throws {
        let rows: [(DiagnosticKind, String, DiagnosticLevel, DiagnosticArea)] = [
            (.nodeStats(node: NodeTag(0xF1B1_CEFE), battery: 87, voltage: 3.94, channelUtil: 12.34, airUtilTx: 0.5),
             "link node_stats node=cefe battery=87 voltage=3.9 ch_util=12.3 air_tx=0.5", .info, .link),
            (.nodeStats(node: NodeTag(0xCEFE), battery: nil, voltage: nil, channelUtil: 2, airUtilTx: nil),
             "link node_stats node=cefe ch_util=2.0", .info, .link),
            (.packetHeard(from: NodeTag(0x1001), port: .crew, hops: 1, snr: -3.25, rssi: -97),
             "link packet_heard from=1001 port=crew hops=1 snr=-3.2 rssi=-97", .info, .link),
            (.packetHeard(from: NodeTag(0x1001), port: .other, hops: nil, snr: nil, rssi: nil),
             "link packet_heard from=1001 port=other", .info, .link),
            (.txQueue(free: 14, maxLen: 16, lowest: 9), "delivery tx_queue free=14 max=16 low=9", .info, .delivery),
            (.txQueue(free: 16, maxLen: 16, lowest: nil), "delivery tx_queue free=16 max=16", .info, .delivery),
            (.incomingText(from: NodeTag(0x1001), msgId: DiagnosticMsgId(0xAB), bytes: 12, isReply: false, hops: 2),
             "delivery incoming_text from=1001 id=00000000000000ab bytes=12 reply=false hops=2", .info, .delivery),
            (.incomingText(from: NodeTag(0x1001), msgId: DiagnosticMsgId(0xAB), bytes: 12, isReply: true, hops: nil),
             "delivery incoming_text from=1001 id=00000000000000ab bytes=12 reply=true", .info, .delivery),
            (.phoneBattery(level: 64, charging: true), "app phone_battery level=64 charging=true", .info, .app),
            (.positionAccuracy(node: NodeTag(0x1001), distanceM: 18, phoneAccuracyM: 5, nodeFixAgeSec: 22),
             "position position_accuracy node=1001 dist_m=18 phone_acc_m=5 node_age_s=22", .info, .position),
        ]
        for (kind, text, level, area) in rows {
            XCTAssertEqual(kind.level, level, text)
            XCTAssertEqual(kind.area, area, text)
            let line = DiagnosticFormat.line(event(wallMs: wall, monoMs: 0, level: kind.level, kind: kind), timeZone: utc)
            XCTAssertTrue(line.hasSuffix(text), line)
            let data = try JSONEncoder().encode(kind)
            XCTAssertEqual(try JSONDecoder().decode(DiagnosticKind.self, from: data), kind, text)
        }
    }

    func testTheFieldTestKindsEncodeTheirLabelsAndKeepFloats() throws {
        func json(_ kind: DiagnosticKind) throws -> String {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            return String(decoding: try encoder.encode(kind), as: UTF8.self)
        }
        XCTAssertEqual(try json(.txQueue(free: 14, maxLen: 16, lowest: nil)),
                       "{\"txQueue\":{\"free\":14,\"maxLen\":16}}")
        XCTAssertEqual(try json(.phoneBattery(level: 5, charging: false)),
                       "{\"phoneBattery\":{\"charging\":false,\"level\":5}}")
        XCTAssertEqual(try json(.positionAccuracy(node: NodeTag(0x1001), distanceM: 18, phoneAccuracyM: 5, nodeFixAgeSec: 22)),
                       "{\"positionAccuracy\":{\"distanceM\":18,\"node\":\"1001\",\"nodeFixAgeSec\":22,\"phoneAccuracyM\":5}}")
        XCTAssertEqual(try json(.packetHeard(from: NodeTag(0x1001), port: .telemetry, hops: 0, snr: 6.5, rssi: -75)),
                       "{\"packetHeard\":{\"from\":\"1001\",\"hops\":0,\"port\":\"telemetry\",\"rssi\":-75,\"snr\":6.5}}")
        XCTAssertEqual(try json(.nodeStats(node: NodeTag(0xCEFE), battery: 87, voltage: 3.9, channelUtil: nil, airUtilTx: 0.25)),
                       "{\"nodeStats\":{\"airUtilTx\":0.25,\"battery\":87,\"node\":\"cefe\",\"voltage\":3.9}}")
        // The float survives a round trip exactly; the text line only rounds for display.
        let kind = DiagnosticKind.nodeStats(node: NodeTag(0xCEFE), battery: nil, voltage: 3.94, channelUtil: nil, airUtilTx: nil)
        let back = try JSONDecoder().decode(DiagnosticKind.self, from: JSONEncoder().encode(kind))
        XCTAssertEqual(back, kind)
    }

    // MARK: Event kinds (fable-40 #29)

    func testTheEventKindsHaveNamesFieldsLevelsAndAreas() throws {
        let rows: [(DiagnosticKind, String, DiagnosticLevel)] = [
            (.outboundEvent(msgId: DiagnosticMsgId(0xAB), kind: 3, state: .handedToNode, attempt: 1, failure: nil),
             "delivery outbound_event id=00000000000000ab kind=3 state=handedToNode attempt=1", .info),
            (.outboundEvent(msgId: DiagnosticMsgId(0xAB), kind: 3, state: .failed, attempt: 2, failure: DiagnosticCode("delivery.superseded")),
             "delivery outbound_event id=00000000000000ab kind=3 state=failed attempt=2 failure=delivery.superseded", .warning),
            (.outboundEvent(msgId: DiagnosticMsgId(0xAB), kind: 3, state: .failed, attempt: 2, failure: DiagnosticCode("delivery.no_receipt")),
             "delivery outbound_event id=00000000000000ab kind=3 state=failed attempt=2 failure=delivery.no_receipt", .error),
            (.outboundEvent(msgId: DiagnosticMsgId(0xAB), kind: 3, state: .failed, attempt: 2, failure: DiagnosticCode("delivery.storage_failed")),
             "delivery outbound_event id=00000000000000ab kind=3 state=failed attempt=2 failure=delivery.storage_failed", .error),
            (.incomingEvent(from: NodeTag(0x1001), msgId: DiagnosticMsgId(0xAB), kind: 6, hops: 2),
             "delivery incoming_event from=1001 id=00000000000000ab kind=6 hops=2", .info),
            (.incomingEvent(from: NodeTag(0x1001), msgId: DiagnosticMsgId(0xAB), kind: 6, hops: nil),
             "delivery incoming_event from=1001 id=00000000000000ab kind=6", .info),
        ]
        for (kind, text, level) in rows {
            XCTAssertEqual(kind.level, level, text)
            XCTAssertEqual(kind.area, .delivery, text)
            let line = DiagnosticFormat.line(event(wallMs: wall, monoMs: 0, level: kind.level, kind: kind), timeZone: utc)
            XCTAssertTrue(line.hasSuffix(text), line)
            XCTAssertEqual(try JSONDecoder().decode(DiagnosticKind.self, from: JSONEncoder().encode(kind)), kind, text)
        }
    }

    func testTheEventKindsEncodeExactlyTheseKeys() throws {
        func json(_ kind: DiagnosticKind) throws -> String {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            return String(decoding: try encoder.encode(kind), as: UTF8.self)
        }
        XCTAssertEqual(
            try json(.outboundEvent(msgId: DiagnosticMsgId(0xAB), kind: 3, state: .delivered, attempt: 1, failure: nil)),
            "{\"outboundEvent\":{\"attempt\":1,\"kind\":3,\"msgId\":\"00000000000000ab\",\"state\":\"delivered\"}}")
        XCTAssertEqual(
            try json(.incomingEvent(from: NodeTag(0x1001), msgId: DiagnosticMsgId(0xAB), kind: 6, hops: nil)),
            "{\"incomingEvent\":{\"from\":\"1001\",\"kind\":6,\"msgId\":\"00000000000000ab\"}}")
    }

    // MARK: Receipt envelopes (P4-14)

    func testTheReceiptsEnvelopeLineCarriesThePacketAndTheMsgIds() throws {
        let rows: [(DiagnosticKind, String)] = [
            (.receiptsEnvelope(
                direction: .sent, node: NodeTag(0xCEFE), receipts: 2, reads: 1, packetId: 4_660,
                receiptIds: [DiagnosticMsgId(0xAB), DiagnosticMsgId(0xCD)], readIds: [DiagnosticMsgId(0xAB)], isRepeat: true),
             "I delivery receipts_envelope dir=sent node=cefe receipts=2 reads=1 packet=4660 "
                + "ids=00000000000000ab,00000000000000cd read_ids=00000000000000ab repeat=true"),
            (.receiptsEnvelope(
                direction: .received, node: NodeTag(0x1001), receipts: 0, reads: 1, packetId: 7,
                receiptIds: [], readIds: [DiagnosticMsgId(0xAB)], isRepeat: nil),
             "I delivery receipts_envelope dir=received node=1001 receipts=0 reads=1 packet=7 read_ids=00000000000000ab"),
            (.receiptsEnvelope(
                direction: .sent, node: NodeTag(0x1001), receipts: 1, reads: 0, packetId: nil, receiptIds: nil,
                readIds: nil, isRepeat: nil),
             "I delivery receipts_envelope dir=sent node=1001 receipts=1 reads=0"),
            (.receiptsRequeued(packetId: 4_660, receipts: 3, reads: 1),
             "I delivery receipts_requeued packet=4660 receipts=3 reads=1"),
        ]
        for (kind, text) in rows {
            XCTAssertEqual(kind.level, .info, text)
            XCTAssertEqual(kind.area, .delivery, text)
            let line = DiagnosticFormat.line(event(wallMs: wall, monoMs: 0, level: kind.level, kind: kind), timeZone: utc)
            XCTAssertTrue(line.hasSuffix(text), line)
            XCTAssertEqual(try JSONDecoder().decode(DiagnosticKind.self, from: JSONEncoder().encode(kind)), kind, text)
        }
    }

    func testAnOldReceiptsEnvelopeLineWithoutTheNewKeysStillDecodes() throws {
        let old = #"{"receiptsEnvelope":{"direction":"sent","node":"cefe","receipts":2,"reads":1}}"#
        let kind = try JSONDecoder().decode(DiagnosticKind.self, from: Data(old.utf8))
        XCTAssertEqual(kind, .receiptsEnvelope(
            direction: .sent, node: NodeTag(0xCEFE), receipts: 2, reads: 1, packetId: nil, receiptIds: nil,
            readIds: nil, isRepeat: nil))
        let line = #"{"seq":3,"wallMs":5,"monoMs":4,"launch":"0badf00d","level":"info","area":"delivery","kind":{"receiptsEnvelope":{"direction":"received","node":"1001","receipts":0,"reads":3}}}"#
        XCTAssertNoThrow(try JSONDecoder().decode(DiagnosticEvent.self, from: Data(line.utf8)))
    }

    func testAnOldIncomingTextLineWithoutHopsStillDecodes() throws {
        let old = #"{"incomingText":{"from":"1001","msgId":"00000000000000ab","bytes":12,"isReply":true}}"#
        let kind = try JSONDecoder().decode(DiagnosticKind.self, from: Data(old.utf8))
        XCTAssertEqual(kind, .incomingText(from: NodeTag(0x1001), msgId: DiagnosticMsgId(0xAB), bytes: 12, isReply: true, hops: nil))
        // A whole event line in the old shape.
        let line = #"{"seq":3,"wallMs":5,"monoMs":4,"launch":"0badf00d","level":"info","area":"delivery","kind":{"incomingText":{"from":"1001","msgId":"00000000000000ab","bytes":12,"isReply":false}}}"#
        XCTAssertNoThrow(try JSONDecoder().decode(DiagnosticEvent.self, from: Data(line.utf8)))
    }
}
