import XCTest
@testable import MeshKit

/// The event body of Draft 9 (spec 5, `type` 4): the per-kind table, presence by value,
/// the `ref` rules, byte-exact encoding, and the roster `node_num == fromNode` check that
/// arrived with it (spec 7).
final class EventBodyTests: XCTestCase {
    let key = testCrewKey()
    let node: UInt32 = 0x1234_5678
    let nonce = Data((1...12).map { UInt8($0) })
    var cipher: CrewCipher { CrewCipher(crewKey: key) }

    private func event(_ kind: EventKind, ref: String? = nil, code: UInt32? = nil, eta: UInt32? = nil, at: Int64 = 5) -> EnvelopeBody {
        .event(EventMessage(sentAtMs: at, kind: kind, ref: ref, code: code, etaMin: eta))
    }

    private func assertInvalid(_ body: EnvelopeBody, _ message: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try body.validate(), message, file: file, line: line) {
            XCTAssertEqual($0 as? EnvelopeError, .invalidBody, message, file: file, line: line)
        }
        XCTAssertThrowsError(try cipher.seal(body, fromNode: node, nonce: nonce), message, file: file, line: line) {
            XCTAssertEqual($0 as? EnvelopeError, .invalidBody, message, file: file, line: line)
        }
    }

    private func assertValid(_ body: EnvelopeBody, _ message: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertNoThrow(try body.validate(), message, file: file, line: line)
        XCTAssertNoThrow(try cipher.seal(body, fromNode: node, nonce: nonce), message, file: file, line: line)
    }

    // MARK: the enum and the constants

    func testEventKindRawValuesAreTheProtoValues() {
        XCTAssertEqual(EventKind.allCases.map(\.rawValue), [1, 2, 3, 4, 5, 6, 7, 8])
        XCTAssertEqual(EventKind.allCases, [.going, .maybe, .here, .checkedIn, .cleared, .message, .sharingPaused, .sharingResumed])
        XCTAssertNil(EventKind(rawValue: 0), "UNSPECIFIED is never valid")
        XCTAssertNil(EventKind(rawValue: 9))
    }

    func testConstantsMatchSpec() {
        XCTAssertEqual(CrewCipher.maxRefBytes, 96)
        XCTAssertEqual(CrewCipher.maxPremadeCode, 65535)
        XCTAssertEqual(CrewCipher.maxEventEtaMin, 1440)
    }

    // MARK: the per-kind table

    func testPerKindPresenceTable() {
        let statusOnly: [EventKind] = [.maybe, .here, .checkedIn, .cleared]
        // GOING: ref required, code absent, eta optional.
        assertValid(event(.going, ref: "pin1"), "going")
        assertValid(event(.going, ref: "pin1", eta: 1), "going eta 1")
        assertValid(event(.going, ref: "pin1", eta: 1440), "going eta 1440")
        assertInvalid(event(.going), "going without ref")
        assertInvalid(event(.going, eta: 5), "going eta without ref")
        assertInvalid(event(.going, ref: "pin1", code: 1), "code on going")
        assertInvalid(event(.going, ref: "pin1", code: 1, eta: 1), "code on going with eta")
        // MAYBE, HERE, CHECKED_IN, CLEARED: ref required, nothing else.
        for k in statusOnly {
            assertValid(event(k, ref: "pin1"), "\(k)")
            assertInvalid(event(k), "\(k) without ref")
            assertInvalid(event(k, ref: "pin1", eta: 1), "eta on \(k)")
            assertInvalid(event(k, ref: "pin1", code: 1), "code on \(k)")
        }
        // MESSAGE: code required, ref optional, eta absent.
        assertValid(event(.message, code: 1), "message")
        assertValid(event(.message, ref: "pin1", code: 65535), "message with ref")
        assertInvalid(event(.message), "message without code")
        assertInvalid(event(.message, ref: "pin1"), "message with ref but no code")
        assertInvalid(event(.message, code: 1, eta: 1), "eta on message")
        // SHARING_PAUSED, SHARING_RESUMED: nothing.
        for k in [EventKind.sharingPaused, .sharingResumed] {
            assertValid(event(k), "\(k)")
            assertInvalid(event(k, ref: "pin1"), "ref on \(k)")
            assertInvalid(event(k, code: 1), "code on \(k)")
            assertInvalid(event(k, eta: 1), "eta on \(k)")
        }
    }

    func testPresenceIsByValueSoEmptyAndZeroAreAbsent() {
        // "" and 0 are the absent field: they pass where absent passes and fail where it is required.
        assertValid(event(.sharingPaused, ref: "", code: 0, eta: 0), "sharing with empty values")
        assertValid(event(.here, ref: "p", code: 0, eta: 0), "here with zero code and eta")
        assertValid(event(.message, ref: "", code: 7), "message with empty ref")
        assertInvalid(event(.going, ref: ""), "going with empty ref")
        assertInvalid(event(.going, ref: "", eta: 1), "going eta with empty ref")
        assertInvalid(event(.message, ref: "p", code: 0), "message with code 0")
        // The canonical encoding omits them, so the bytes equal the nil form.
        XCTAssertEqual(try CrewCipher.serialize(event(.sharingPaused, ref: "", code: 0, eta: 0)),
                       try CrewCipher.serialize(event(.sharingPaused)))
        XCTAssertEqual(try CrewCipher.serialize(event(.message, ref: "", code: 7)), try CrewCipher.serialize(event(.message, code: 7)))
    }

    func testRangesOfRefCodeAndEta() {
        assertValid(event(.going, ref: String(repeating: "r", count: 96)), "ref 96")
        assertValid(event(.going, ref: String(repeating: "\u{00E9}", count: 48)), "ref 96 in two-byte characters")
        assertInvalid(event(.going, ref: String(repeating: "r", count: 97)), "ref 97")
        assertInvalid(event(.going, ref: String(repeating: "\u{00E9}", count: 48) + "a"), "ref 97 bytes, 49 characters")
        assertInvalid(event(.going, ref: String(repeating: "\u{1F600}", count: 25)), "ref 100 bytes, 25 characters")
        assertValid(event(.message, code: 1), "code 1")
        assertValid(event(.message, code: 65535), "code 65535")
        assertInvalid(event(.message, code: 65536), "code 65536")
        assertInvalid(event(.message, code: .max), "code 2^32 - 1")
        assertValid(event(.going, ref: "p", eta: 1440), "eta 1440")
        assertInvalid(event(.going, ref: "p", eta: 1441), "eta 1441")
        assertInvalid(event(.going, ref: "p", eta: .max), "eta 2^32 - 1")
        // sent_at_ms as for every body.
        assertValid(event(.here, ref: "p", at: 0), "sent_at_ms 0")
        assertValid(event(.here, ref: "p", at: (1 << 42) - 1), "sent_at_ms 2^42 - 1")
        assertInvalid(event(.here, ref: "p", at: 1 << 42), "sent_at_ms 2^42")
        assertInvalid(event(.here, ref: "p", at: -1), "sent_at_ms -1")
    }

    func testRefControlCharactersAreInvalidBodyAndC1ControlsAreAllowed() {
        for scalar in (0x00...0x1F).map({ UInt32($0) }) + [0x7F] {
            let s = "a" + String(Unicode.Scalar(scalar)!) + "b"
            assertInvalid(event(.going, ref: s), String(format: "U+%04X", scalar))
            assertInvalid(event(.message, ref: String(Unicode.Scalar(scalar)!), code: 1), String(format: "U+%04X alone", scalar))
        }
        assertValid(event(.going, ref: "a\u{0080}\u{009F}b"), "C1 controls")
        assertValid(event(.going, ref: " \u{00A0}\u{FEFF}\u{FFFF}\u{10FFFF}"), "space, NBSP, BOM, noncharacters")
        assertValid(event(.going, ref: "poi:\u{1F600}/caf\u{00E9}"), "festy-style ref")
    }

    // MARK: bytes

    func testEventBodiesAreByteExactAndZeroFieldsAreOmitted() throws {
        // 08 05 | 10 01 | 1a 04 "pin1" | 28 1e (eta 30)
        XCTAssertEqual([UInt8](try CrewCipher.serialize(event(.going, ref: "pin1", eta: 30))),
                       [0x08, 0x05, 0x10, 0x01, 0x1a, 0x04, 0x70, 0x69, 0x6e, 0x31, 0x28, 0x1e])
        // MESSAGE with code 65535: 20 ff ff 03, a 3-byte varint.
        XCTAssertEqual([UInt8](try CrewCipher.serialize(event(.message, code: 65535, at: 0))),
                       [0x10, 0x06, 0x20, 0xff, 0xff, 0x03])
        // eta 1440: 28 a0 0b, a 2-byte varint.
        XCTAssertEqual([UInt8](try CrewCipher.serialize(event(.going, ref: "r", eta: 1440, at: 0))),
                       [0x10, 0x01, 0x1a, 0x01, 0x72, 0x28, 0xa0, 0x0b])
        // Nothing but the kind.
        XCTAssertEqual([UInt8](try CrewCipher.serialize(event(.sharingResumed, at: 0))), [0x10, 0x08])
        // Every kind's wire value.
        for k in EventKind.allCases {
            XCTAssertEqual([UInt8](try CrewCipher.serialize(.event(EventMessage(sentAtMs: 0, kind: k)))), [0x10, UInt8(k.rawValue)])
        }
    }

    func testEventEnvelopeHasTypeFourInTheFrameAndTheAAD() throws {
        let sealed = try cipher.seal(event(.here, ref: "p"), fromNode: node, nonce: nonce)
        XCTAssertEqual(Array(sealed.prefix(4)), [0x08, 0x01, 0x10, 0x04])
        XCTAssertEqual(CrewCipher.aad(type: .event, keyId: key.keyId, fromNode: node)[1], 4)
        XCTAssertEqual(CrewCipher.payloadType(of: event(.here, ref: "p")), .event)
        // The type is authenticated: relabelled as a text it fails, not "malformedBody".
        var relabelled = [UInt8](sealed)
        relabelled[3] = 1
        XCTAssertThrowsError(try cipher.open(Data(relabelled), fromNode: node)) { XCTAssertEqual($0 as? EnvelopeError, .authFailed) }
    }

    func testEventsRoundTripThroughSealAndOpen() throws {
        let bodies: [EnvelopeBody] = [
            event(.going, ref: "pin1"),
            event(.going, ref: "pin1", eta: 1440),
            event(.maybe, ref: "poi:caf\u{00E9}"),
            event(.here, ref: String(repeating: "r", count: 96), at: (1 << 42) - 1),
            event(.checkedIn, ref: "p", at: 0),
            event(.cleared, ref: "p"),
            event(.message, code: 1),
            event(.message, ref: "p", code: 65535),
            event(.sharingPaused),
            event(.sharingResumed),
        ]
        for body in bodies {
            let sealed = try cipher.seal(body, fromNode: node, nonce: nonce)
            let opened = try cipher.open(sealed, fromNode: node)
            XCTAssertEqual(opened.body, body, "\(body)")
            XCTAssertEqual(opened.msgId, 0x0102_0304_0506_0708)
            XCTAssertEqual(opened.body.sentAtMs, body.sentAtMs)
        }
        // Open returns nil, never "" or 0, for an absent field.
        guard case .event(let paused) = try cipher.open(try cipher.seal(event(.sharingPaused, ref: "", code: 0, eta: 0), fromNode: node, nonce: nonce), fromNode: node).body else { return XCTFail() }
        XCTAssertNil(paused.ref)
        XCTAssertNil(paused.code)
        XCTAssertNil(paused.etaMin)
    }

    func testEverySingleByteMutationOfAnEventEnvelopeIsRejected() throws {
        let valid = try cipher.seal(event(.message, ref: "p", code: 300), fromNode: node, nonce: nonce)
        for i in 0..<valid.count {
            for mask: UInt8 in [0x01, 0x80, 0xFF] {
                var m = valid
                m[i] ^= mask
                XCTAssertThrowsError(try cipher.open(m, fromNode: node), "byte \(i) mask \(mask)") {
                    XCTAssertTrue($0 is EnvelopeError)
                }
            }
        }
    }

    func testEventCodableRoundTrip() throws {
        for body in [event(.going, ref: "p", eta: 3), event(.message, code: 9), event(.sharingPaused)] {
            let data = try JSONEncoder().encode(OpenedEnvelope(msgId: .max, body: body))
            XCTAssertEqual(try JSONDecoder().decode(OpenedEnvelope.self, from: data), OpenedEnvelope(msgId: .max, body: body))
        }
        XCTAssertEqual(try JSONDecoder().decode(EventKind.self, from: Data("4".utf8)), .checkedIn)
        XCTAssertThrowsError(try JSONDecoder().decode(EventKind.self, from: Data("0".utf8)))
    }

    // MARK: the roster node rule (spec 7 step 1 and check 9)

    func testRosterNodeNumMustEqualTheSealingNode() throws {
        let announce = RosterAnnounce(sentAtMs: 5, uid: "u", displayName: "n", nodeNum: node)
        let body = EnvelopeBody.rosterAnnounce(announce)
        // Context-free validation does not know the node; the fromNode form does.
        XCTAssertNoThrow(try body.validate())
        XCTAssertNoThrow(try body.validate(fromNode: node))
        XCTAssertThrowsError(try body.validate(fromNode: node ^ 1)) { XCTAssertEqual($0 as? EnvelopeError, .invalidBody) }
        XCTAssertNoThrow(try cipher.seal(body, fromNode: node, nonce: nonce))
        for other: UInt32 in [node ^ 1, 0, .max, node + 1] {
            XCTAssertThrowsError(try cipher.seal(body, fromNode: other, nonce: nonce), "\(other)") {
                XCTAssertEqual($0 as? EnvelopeError, .invalidBody)
            }
        }
        // Step 1 comes before the nonce check.
        XCTAssertThrowsError(try cipher.seal(body, fromNode: node ^ 1, nonce: Data(repeating: 1, count: 11))) {
            XCTAssertEqual($0 as? EnvelopeError, .invalidBody)
        }
        // Only roster bodies look at fromNode.
        for other in [event(.here, ref: "p"), .text(TextMessage(sentAtMs: 1, text: "t")), .receipts(ReceiptBatch(sentAtMs: 1, receipts: [Receipt()]))] {
            XCTAssertNoThrow(try other.validate(fromNode: 0))
            XCTAssertNoThrow(try cipher.seal(other, fromNode: 0xDEAD_BEEF, nonce: nonce))
        }
    }

    func testOpenRejectsAnAuthenticAnnounceForAnotherNode() throws {
        // Sealed by hand under `node`, claiming node + 1: authentic, well-formed, and invalidBody.
        var m = RawRosterBody.body(uid: "u", name: "n", nodeNum: node + 1)
        var env = try envelopeFor(plaintext: m, key: key, type: 3, fromNode: node, nonce: [UInt8](nonce))
        XCTAssertThrowsError(try cipher.open(env, fromNode: node)) { XCTAssertEqual($0 as? EnvelopeError, .invalidBody) }
        // The same body opened by the node it names: that is a wrong fromNode for the AAD, so authFailed.
        XCTAssertThrowsError(try cipher.open(env, fromNode: node + 1)) { XCTAssertEqual($0 as? EnvelopeError, .authFailed) }
        // Matching node: opens.
        m = RawRosterBody.body(uid: "u", name: "n", nodeNum: node)
        env = try envelopeFor(plaintext: m, key: key, type: 3, fromNode: node, nonce: [UInt8](nonce))
        XCTAssertEqual(try cipher.open(env, fromNode: node).body, .rosterAnnounce(RosterAnnounce(sentAtMs: 5, uid: "u", displayName: "n", nodeNum: node)))
        // Wire violations and other limits still win over the node check (7 and 8 before 9).
        let badUTF8 = RawWire.varintField(1, 5) + RawWire.lenField(2, [0xFF]) + RawWire.lenField(3, [0x6e]) + [0x25] + RawWire.le32(node + 1)
        XCTAssertThrowsError(try cipher.open(try envelopeFor(plaintext: badUTF8, key: key, type: 3, fromNode: node, nonce: [UInt8](nonce)), fromNode: node)) {
            XCTAssertEqual($0 as? EnvelopeError, .malformedBody)
        }
        let nodeZero = RawRosterBody.body(uid: "u", name: "n", nodeNum: 0)
        XCTAssertThrowsError(try cipher.open(try envelopeFor(plaintext: nodeZero, key: key, type: 3, fromNode: node, nonce: [UInt8](nonce)), fromNode: node)) {
            XCTAssertEqual($0 as? EnvelopeError, .invalidBody)
        }
    }
}

/// Roster plaintext from the spec's byte layout (no production encoder).
enum RawRosterBody {
    static func body(uid: String, name: String, nodeNum: UInt32, at: UInt64 = 5) -> [UInt8] {
        var out = RawWire.varintField(1, at) + RawWire.lenField(2, Array(uid.utf8)) + RawWire.lenField(3, Array(name.utf8))
        if nodeNum != 0 { out += [0x25] + RawWire.le32(nodeNum) }
        return out
    }
}
