import XCTest
@testable import MeshKit

/// One test per normative decoding rule of spec sections 3.2 and 3.3, plus the
/// seal check order of section 7. Inputs are built with `RawWire`, never with
/// the production encoder.
final class WireDecodingTests: XCTestCase {
    let key = testCrewKey()
    let node: UInt32 = 0x1234_5678
    let nonce = [UInt8]((1...12).map { UInt8($0) })
    var cipher: CrewCipher { CrewCipher(crewKey: key) }

    private func text(_ s: String, at t: Int64 = 1_700_000_000_000) -> EnvelopeBody {
        .text(TextMessage(sentAtMs: t, text: s))
    }

    private func sealed(_ s: String = "rules") throws -> Data {
        try cipher.seal(text(s), fromNode: node, nonce: Data(nonce))
    }

    private func tag(_ number: UInt64, _ wireType: UInt64) -> [UInt8] { RawWire.varint(number << 3 | wireType) }

    /// Long `+` chains of byte arrays are too slow for the type checker.
    private func cat(_ parts: [UInt8]...) -> [UInt8] { parts.flatMap { $0 } }

    private func assertOpenFails(
        _ data: Data, _ expected: EnvelopeError, _ message: String = "", file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertThrowsError(try cipher.open(data, fromNode: node), message, file: file, line: line) {
            XCTAssertEqual($0 as? EnvelopeError, expected, message, file: file, line: line)
        }
    }

    /// Authentic envelope around an arbitrary plaintext.
    private func body(_ type: UInt8, _ plaintext: [UInt8]) throws -> Data {
        try envelopeFor(plaintext: plaintext, key: key, type: type, fromNode: node, nonce: nonce)
    }

    // MARK: spec 3.3, version first

    func testVersionTwoFollowedByAnyViolationIsUnsupportedVersion() throws {
        let v2 = RawEnvelope(version: 2, type: 1, keyId: key.keyId, nonce: nonce, ciphertext: [UInt8](repeating: 0, count: 20)).bytes()
        // Every truncation that keeps the version field complete.
        for n in 2..<v2.count {
            assertOpenFails(v2.prefix(n), .unsupportedVersion, "prefix \(n)")
        }
        let violations: [[UInt8]] = [
            [0x2a, 0x05, 0x01],  // length past the end
            [0x0b],  // group
            [0x0e, 0x00],  // wire type 6
            tag(1 << 29, 0) + [0x00],  // field number 2^29
            [0x00, 0x00],  // field number 0
            [0x78] + [UInt8](repeating: 0x80, count: 9) + [0x02],  // varint overflow
            [0x0a, 0x01, 0x01],  // version with the wrong wire type is not a version read
        ]
        for extra in violations {
            assertOpenFails(Data([0x08, 0x02] + extra), .unsupportedVersion, "\(extra)")
        }
        // The last well-formed version counts, not the first.
        assertOpenFails(Data([0x08, 0x01, 0x08, 0x02, 0xFF]), .unsupportedVersion)
        assertOpenFails(Data([0x08, 0x02, 0x08, 0x01, 0xFF]), .malformed)
    }

    func testGarbageBeforeVersionIsMalformed() throws {
        let good = try sealed()
        for garbage: [UInt8] in [[0x0c], [0x0e, 0x00], [0x00, 0x01], [0x1a, 0x01, 0x01], tag(1 << 29, 0) + [0x00]] {
            assertOpenFails(Data(garbage) + good, .malformed, "\(garbage)")
            // Even when the version that follows would be unsupported: it is never read.
            assertOpenFails(Data(garbage + [0x08, 0x02]), .malformed, "\(garbage) then v2")
        }
    }

    func testVersionRulesWithoutViolations() throws {
        assertOpenFails(Data(), .unsupportedVersion, "empty input: version absent")
        assertOpenFails(Data([0x78, 0x01]), .unsupportedVersion, "only an unknown field")
        assertOpenFails(Data([0x08, 0x00]), .unsupportedVersion, "explicit 0")
        // Full 64-bit compare: 2^32 + 1 and 2^63 + 1 are not 1.
        assertOpenFails(Data(RawWire.varintField(1, 1 << 32 | 1)), .unsupportedVersion)
        assertOpenFails(Data(RawWire.varintField(1, 1 << 63 | 1)), .unsupportedVersion)
    }

    // MARK: spec 3.2 rule 1, varints

    func testTenByteVarintBoundary() throws {
        let good = try sealed()
        // 10th byte 0x01: 2^64 - 1, accepted in an unknown field.
        let max = [UInt8](repeating: 0xFF, count: 9) + [0x01]
        XCTAssertEqual(try cipher.open(good + [0x78] + max, fromNode: node).body, text("rules"))
        // 10th byte 0x00: non-minimal padding, accepted.
        XCTAssertEqual(try cipher.open(good + [0x78] + [UInt8](repeating: 0x80, count: 9) + [0x00], fromNode: node).body, text("rules"))
        // 10th byte 0x02 (or anything above 0x01): over 2^64 - 1.
        for last: UInt8 in [0x02, 0x03, 0x7F, 0x80, 0xFF] {
            assertOpenFails(good + [0x78] + [UInt8](repeating: 0xFF, count: 9) + [last], .malformed, "10th byte \(last)")
        }
        // 11 bytes is unfinished after 10.
        assertOpenFails(good + [0x78] + [UInt8](repeating: 0x80, count: 10) + [0x00], .malformed)
    }

    func testTenByteVarintBoundaryAppliesToVersionTagsAndLengths() throws {
        let good = [UInt8](try sealed())
        // Version 1 as a 10-byte non-minimal varint.
        let v1 = [0x08, 0x81] + [UInt8](repeating: 0x80, count: 8) + [0x00]
        XCTAssertEqual(try cipher.open(Data(v1 + good.dropFirst(2)), fromNode: node).body, text("rules"))
        // A version varint that overflows is not a version read, so nothing was read: malformed.
        let vOverflow = [0x08, 0x81] + [UInt8](repeating: 0x80, count: 8) + [0x02]
        assertOpenFails(Data(vOverflow + good.dropFirst(2)), .malformed)
        // Non-minimal tag for version (0x88 0x00 is tag 8).
        XCTAssertEqual(try cipher.open(Data([0x88, 0x00] + good.dropFirst()), fromNode: node).body, text("rules"))
        // A 10-byte length of 2^64 - 1 is compared in full against the bytes left.
        assertOpenFails(Data(good + [0x7a] + [UInt8](repeating: 0xFF, count: 9) + [0x01]), .malformed)
    }

    // MARK: rule 2, field numbers

    func testFieldNumberRange() throws {
        let good = try sealed()
        let maxNumber: UInt64 = (1 << 29) - 1
        XCTAssertEqual(try cipher.open(good + tag(maxNumber, 0) + [0x05], fromNode: node).body, text("rules"), "2^29 - 1 accepted")
        XCTAssertEqual(try cipher.open(good + tag(maxNumber, 2) + [0x00], fromNode: node).body, text("rules"))
        assertOpenFails(good + tag(1 << 29, 0) + [0x05], .malformed, "2^29")
        assertOpenFails(good + RawWire.varint(1 << 32) + [0x05], .malformed, "tag 2^32")
        assertOpenFails(good + RawWire.varint(UInt64.max) + [0x05], .malformed, "tag 2^64 - 1")
        assertOpenFails(good + [0x00, 0x05], .malformed, "field number 0")
        // Field number 0 hidden in a non-minimal tag.
        assertOpenFails(good + [0x80, 0x00, 0x05], .malformed)
    }

    // MARK: rules 3 to 6, wire types and unknown fields

    func testWireTypesOnKnownAndUnknownFields() throws {
        let good = try sealed()
        for wt: UInt64 in [3, 4, 6, 7] {
            assertOpenFails(good + tag(15, wt) + [0x00], .malformed, "unknown, wire type \(wt)")
            for known: UInt64 in 1...5 {
                assertOpenFails(good + tag(known, wt) + [0x00], .malformed, "field \(known), wire type \(wt)")
            }
        }
        // Known fields with a valid but wrong wire type.
        assertOpenFails(good + tag(1, 5) + RawWire.le32(1), .malformed, "version as fixed32")
        assertOpenFails(good + tag(2, 1) + RawWire.le64(1), .malformed, "type as fixed64")
        assertOpenFails(good + tag(3, 1) + RawWire.le64(1), .malformed, "key_id as fixed64")
        assertOpenFails(good + tag(5, 0) + [0x01], .malformed, "ciphertext as varint")
    }

    func testUnknownLengthDelimitedContentIsNeverInspected() throws {
        let good = try sealed()
        // Invalid UTF-8, a broken nested message and a group tag, all opaque.
        for content: [UInt8] in [[0xFF, 0xFE], [0x0b, 0x0c], [0x12, 0x7F]] {
            XCTAssertEqual(try cipher.open(good + RawWire.lenField(15, content), fromNode: node).body, text("rules"))
        }
        let pt = cat(RawWire.varintField(1, 9), RawWire.lenField(2, Array("ok".utf8)), RawWire.lenField(7, [0xC0, 0x80]))
        XCTAssertEqual(try cipher.open(try body(1, pt), fromNode: node).body, text("ok", at: 9))
    }

    // MARK: rule 7, last wins and repetition

    func testSingularBodyFieldsTakeTheLastValue() throws {
        let t = cat(RawWire.varintField(1, 1), RawWire.lenField(2, Array("first".utf8)),
                    RawWire.varintField(1, 2), RawWire.lenField(2, Array("second".utf8)))
        XCTAssertEqual(try cipher.open(try body(1, t), fromNode: node).body, text("second", at: 2))

        let r = cat(RawWire.lenField(2, Array("u1".utf8)), RawWire.lenField(3, Array("n1".utf8)), [0x25], RawWire.le32(1),
                    RawWire.lenField(3, Array("n2".utf8)), [0x25], RawWire.le32(7), RawWire.lenField(2, Array("u2".utf8)))
        XCTAssertEqual(try cipher.open(try body(3, r), fromNode: node).body,
                       .rosterAnnounce(RosterAnnounce(sentAtMs: 0, uid: "u2", displayName: "n2", nodeNum: 7)))

        // Inside a Receipt too.
        let entry = cat([0x0d], RawWire.le32(1), [0x11], RawWire.le64(1), [0x0d], RawWire.le32(5), [0x11], RawWire.le64(6))
        XCTAssertEqual(try cipher.open(try body(2, RawWire.lenField(2, entry)), fromNode: node).body,
                       .receipts(ReceiptBatch(sentAtMs: 0, receipts: [Receipt(fromNode: 5, msgId: 6)])))
    }

    func testDuplicateReceiptsAreKeptInWireOrder() throws {
        func entry(_ from: UInt32, _ id: UInt64) -> [UInt8] {
            RawWire.lenField(2, cat([0x0d], RawWire.le32(from), [0x11], RawWire.le64(id)))
        }
        let a = Receipt(fromNode: 1, msgId: 10), b = Receipt(fromNode: 2, msgId: 20)
        // sent_at_ms in the middle: entries still collect in order around it.
        let pt = cat(entry(1, 10), entry(2, 20), RawWire.varintField(1, 3), entry(1, 10), entry(1, 10), [0x12, 0x00])
        XCTAssertEqual(try cipher.open(try body(2, pt), fromNode: node).body,
                       .receipts(ReceiptBatch(sentAtMs: 3, receipts: [a, b, a, a, Receipt()])))

        // The 1-to-10 limit counts duplicates.
        let ten = [UInt8]((0..<10).flatMap { _ in entry(1, 10) })
        XCTAssertEqual(try cipher.open(try body(2, ten), fromNode: node).body,
                       .receipts(ReceiptBatch(sentAtMs: 0, receipts: Array(repeating: a, count: 10))))
        assertOpenFails(try body(2, ten + entry(1, 10)), .invalidBody, "11 identical entries")
    }

    func testSealAcceptsDuplicateReceiptsAsGiven() throws {
        let a = Receipt(fromNode: 1, msgId: 10), b = Receipt(fromNode: 2, msgId: 20)
        let batch = EnvelopeBody.receipts(ReceiptBatch(sentAtMs: 5, receipts: [a, b, a]))
        let env = try cipher.seal(batch, fromNode: node, nonce: Data(nonce))
        XCTAssertEqual(try cipher.open(env, fromNode: node).body, batch)
        let full = EnvelopeBody.receipts(ReceiptBatch(sentAtMs: 5, receipts: Array(repeating: a, count: 10)))
        XCTAssertNoThrow(try cipher.seal(full, fromNode: node, nonce: Data(nonce)))
    }

    // MARK: rule 9, integers

    func testTypeIsComparedAsAFull64BitValue() throws {
        let ct = [UInt8](repeating: 0, count: 20)
        for t: UInt64 in [1 << 32 | 1, 1 << 32 | 2, 1 << 63 | 3, .max] {
            let env = RawEnvelope(version: 1, type: t, keyId: key.keyId, nonce: nonce, ciphertext: ct).bytes()
            assertOpenFails(env, .unknownType, "\(t)")
        }
    }

    func testSentAtIsTheUnsigned64BitValue() throws {
        // 2^63 and 2^64 - 1 are 10-byte varints; as unsigned they exceed 2^42.
        for v: UInt64 in [1 << 42, 1 << 63, .max] {
            assertOpenFails(try body(1, RawWire.varintField(1, v) + RawWire.lenField(2, [0x61])), .invalidBody, "\(v)")
        }
        // A 10th byte above 0x01 is a varint violation, so malformedBody, not invalidBody.
        let overflow = cat([0x08], [UInt8](repeating: 0xFF, count: 9), [0x02], RawWire.lenField(2, [0x61]))
        assertOpenFails(try body(1, overflow), .malformedBody)
        XCTAssertEqual(try cipher.open(try body(1, RawWire.varintField(1, (1 << 42) - 1) + RawWire.lenField(2, [0x61])), fromNode: node).body,
                       text("a", at: (1 << 42) - 1))
    }

    // MARK: rule 10, strings

    func testEveryOccurrenceOfAStringFieldMustBeValidUTF8() throws {
        // An invalid first occurrence replaced by a valid one is still malformedBody.
        let t = cat(RawWire.varintField(1, 1), RawWire.lenField(2, [0xFF]), RawWire.lenField(2, Array("ok".utf8)))
        assertOpenFails(try body(1, t), .malformedBody, "text")
        let uid = cat(RawWire.lenField(2, [0xED, 0xA0, 0x80]), RawWire.lenField(2, Array("u".utf8)),
                      RawWire.lenField(3, Array("n".utf8)), [0x25], RawWire.le32(1))
        assertOpenFails(try body(3, uid), .malformedBody, "uid")
        let name = cat(RawWire.lenField(2, Array("u".utf8)), RawWire.lenField(3, [0xC3]),
                       RawWire.lenField(3, Array("n".utf8)), [0x25], RawWire.le32(1))
        assertOpenFails(try body(3, name), .malformedBody, "display_name")
        // Invalid UTF-8 that would also break a limit is malformedBody, never invalidBody.
        assertOpenFails(try body(1, RawWire.lenField(2, [UInt8](repeating: 0xFF, count: 200))), .malformedBody)
    }

    func testNoncharactersAndBOMAreKept() throws {
        let s = "\u{FEFF}a\u{FFFF}\u{10FFFF}"
        XCTAssertEqual(try cipher.open(try body(1, RawWire.lenField(2, Array(s.utf8))), fromNode: node).body, text(s, at: 0))
    }

    // MARK: rule 11, embedded Receipt entries

    func testReceiptEntriesFollowTheSameRules() throws {
        let bad: [(String, [UInt8])] = [
            ("group in entry", [0x0b, 0x0c]),
            ("wire type 6 in entry", [0x0e, 0x00]),
            ("field number 0 in entry", [0x00, 0x00]),
            ("field number 2^29 in entry", tag(1 << 29, 0) + [0x00]),
            ("varint overflow in entry", [0x18] + [UInt8](repeating: 0xFF, count: 9) + [0x02]),
            ("from_node as fixed64", [0x09] + RawWire.le64(1)),
            ("msg_id as fixed32", [0x15] + RawWire.le32(1)),
            ("truncated msg_id", [0x11, 0x01, 0x02]),
        ]
        for (name, entry) in bad {
            assertOpenFails(try body(2, RawWire.lenField(2, entry)), .malformedBody, name)
        }
        // Unknown fields inside an entry are skipped.
        let entry = cat([0x0d], RawWire.le32(3), RawWire.lenField(9, [0xFF]), [0x11], RawWire.le64(4))
        XCTAssertEqual(try cipher.open(try body(2, RawWire.lenField(2, entry)), fromNode: node).body,
                       .receipts(ReceiptBatch(sentAtMs: 0, receipts: [Receipt(fromNode: 3, msgId: 4)])))
    }

    func testBodyViolationsAreMalformedBody() throws {
        let cases: [(String, UInt8, [UInt8])] = [
            ("group", 1, RawWire.lenField(2, [0x61]) + [0x7b, 0x7c]),
            ("wire type 7", 1, RawWire.lenField(2, [0x61]) + [0x7f, 0x00]),
            ("field number 2^29", 1, RawWire.lenField(2, [0x61]) + tag(1 << 29, 0) + [0x00]),
            ("text as varint", 1, RawWire.varintField(2, 1)),
            ("receipts as varint", 2, RawWire.varintField(2, 1)),
            ("uid as fixed32", 3, [0x15] + RawWire.le32(1)),
            ("display_name as varint", 3, RawWire.varintField(3, 1)),
            ("node_num as fixed64", 3, [0x21] + RawWire.le64(1)),
            ("sent_at_ms as fixed64", 2, [0x09] + RawWire.le64(1)),
        ]
        for (name, type, pt) in cases {
            assertOpenFails(try body(type, pt), .malformedBody, name)
        }
    }

    // MARK: seal order (spec 7)

    func testSealChecksBodyBeforeNonceLength() {
        let invalid = text("")
        for n in [0, 11, 13] {
            XCTAssertThrowsError(try cipher.seal(invalid, fromNode: node, nonce: Data(repeating: 1, count: n))) {
                XCTAssertEqual($0 as? EnvelopeError, .invalidBody, "length \(n)")
            }
        }
    }

    // MARK: StrictUTF8 (spec 0)

    func testStrictUTF8KnownCases() {
        let valid: [[UInt8]] = [
            [], [0x00], [0x7F], [0xC2, 0x80], [0xDF, 0xBF], [0xE0, 0xA0, 0x80], [0xED, 0x9F, 0xBF], [0xEE, 0x80, 0x80],
            [0xEF, 0xBF, 0xBF], [0xEF, 0xBB, 0xBF], [0xF0, 0x90, 0x80, 0x80], [0xF4, 0x8F, 0xBF, 0xBF],
        ]
        let invalid: [[UInt8]] = [
            [0x80], [0xBF], [0xC0, 0x80], [0xC1, 0xBF], [0xE0, 0x80, 0x80], [0xE0, 0x9F, 0xBF], [0xED, 0xA0, 0x80],
            [0xED, 0xBF, 0xBF], [0xF0, 0x80, 0x80, 0x80], [0xF0, 0x8F, 0xBF, 0xBF], [0xF4, 0x90, 0x80, 0x80],
            [0xF5, 0x80, 0x80, 0x80], [0xFF], [0xC2], [0xE2, 0x82], [0xF0, 0x9F, 0x98], [0xC2, 0x41], [0xE2, 0x28, 0xA1],
            [0x61, 0xF0, 0x9F, 0x98, 0x80, 0x80],
        ]
        for b in valid { XCTAssertTrue(StrictUTF8.isValid(b), TestHex.string(b)) }
        for b in invalid { XCTAssertFalse(StrictUTF8.isValid(b), TestHex.string(b)) }
    }

    /// Seeded cross-check against the platform decoder on short random byte strings.
    func testStrictUTF8AgreesWithRoundTripOnRandomBytes() {
        var rng = SplitMix64(seed: 0x0075_7466_3800_0001)
        let interesting: [UInt8] = [0x00, 0x41, 0x7F, 0x80, 0x8F, 0x90, 0x9F, 0xA0, 0xBF, 0xC0, 0xC1, 0xC2, 0xDF,
                                    0xE0, 0xE1, 0xED, 0xEE, 0xEF, 0xF0, 0xF1, 0xF4, 0xF5, 0xFF]
        for _ in 0..<20_000 {
            let n = Int.random(in: 0...6, using: &rng)
            let b = (0..<n).map { _ in interesting.randomElement(using: &rng)! }
            let roundTrip = Array(String(decoding: b, as: UTF8.self).utf8) == b
            XCTAssertEqual(StrictUTF8.isValid(b), roundTrip, TestHex.string(b))
        }
    }

    // MARK: Draft 8: reply_to and reads (rules 5, 7, 11)

    private func refEntry(_ number: UInt64, _ inner: [UInt8]) -> [UInt8] { RawWire.lenField(number, inner) }
    private func ref(_ from: UInt32, _ id: UInt64) -> [UInt8] { cat([0x0d], RawWire.le32(from), [0x11], RawWire.le64(id)) }

    func testRepeatedReplyToReplacesTheEarlierOneEntirelyNeverMerging() throws {
        // The later reply_to has only from_node: the earlier msg_id must NOT survive.
        let pt = cat(RawWire.lenField(2, Array("re".utf8)), refEntry(3, ref(1, 2)), refEntry(3, cat([0x0d], RawWire.le32(5))))
        guard case .text(let t) = try cipher.open(try body(1, pt), fromNode: node).body else { return XCTFail() }
        XCTAssertEqual(t.replyTo, Receipt(fromNode: 5, msgId: 0))
        // A later empty entry replaces a full one with a present, all-zero reference.
        let toZero = cat(RawWire.lenField(2, Array("re".utf8)), refEntry(3, ref(1, 2)), [0x1a, 0x00])
        guard case .text(let z) = try cipher.open(try body(1, toZero), fromNode: node).body else { return XCTFail() }
        XCTAssertEqual(z.replyTo, Receipt())
        // Inside one Receipt a repeated field takes the last value.
        let twice = cat(RawWire.lenField(2, Array("re".utf8)), refEntry(3, cat([0x0d], RawWire.le32(1), [0x0d], RawWire.le32(9))))
        guard case .text(let l) = try cipher.open(try body(1, twice), fromNode: node).body else { return XCTFail() }
        XCTAssertEqual(l.replyTo, Receipt(fromNode: 9, msgId: 0))
    }

    func testEveryReplyToOccurrenceIsParsedEvenOneThatIsReplaced() throws {
        let violation = refEntry(3, [0x09] + RawWire.le64(1))  // from_node as fixed64
        let valid = refEntry(3, ref(1, 2))
        let text = RawWire.lenField(2, Array("re".utf8))
        assertOpenFails(try body(1, cat(text, violation, valid)), .malformedBody, "bad first")
        assertOpenFails(try body(1, cat(text, valid, violation)), .malformedBody, "bad last")
    }

    func testFieldThreeIsKnownSoItsContentIsNotSkipped() throws {
        let text = RawWire.lenField(2, Array("re".utf8))
        // Valid unknown-field content under Draft 7, but not a valid Receipt.
        assertOpenFails(try body(1, text + RawWire.lenField(3, Array("bc".utf8))), .malformedBody, "string")
        assertOpenFails(try body(1, text + RawWire.varintField(3, 1)), .malformedBody, "varint")
        assertOpenFails(try body(1, text + [0x1d] + RawWire.le32(1)), .malformedBody, "fixed32")
        assertOpenFails(try body(1, text + [0x19] + RawWire.le64(1)), .malformedBody, "fixed64")
        assertOpenFails(try body(1, text + [0x1a, 0x05, 0x0d, 0x01]), .malformedBody, "truncated")
        // A receipts body: field 3 is `reads` there.
        assertOpenFails(try body(2, RawWire.varintField(3, 1)), .malformedBody, "reads as varint")
        assertOpenFails(try body(2, refEntry(3, [0x15] + RawWire.le32(1))), .malformedBody, "reads entry msg_id as fixed32")
        assertOpenFails(try body(2, refEntry(3, [0x0b, 0x0c])), .malformedBody, "group inside a reads entry")
        // Field 4 and up stay unknown and are skipped, in both bodies and inside every Receipt.
        XCTAssertEqual(try cipher.open(try body(1, text + RawWire.lenField(4, [0xFF, 0xFE])), fromNode: node).body, self.text("re", at: 0))
        let unknownInside = cat([0x0d], RawWire.le32(3), RawWire.lenField(9, [0xFF]), [0x11], RawWire.le64(4))
        let expected = Receipt(fromNode: 3, msgId: 4)
        XCTAssertEqual(try cipher.open(try body(1, text + refEntry(3, unknownInside)), fromNode: node).body,
                       .text(TextMessage(sentAtMs: 0, text: "re", replyTo: expected)))
        XCTAssertEqual(try cipher.open(try body(2, refEntry(3, unknownInside) + refEntry(2, unknownInside) + RawWire.lenField(4, [0x00])), fromNode: node).body,
                       .receipts(ReceiptBatch(sentAtMs: 0, receipts: [expected], reads: [expected])))
    }

    func testReceiptsAndReadsKeepWireOrderPerListWhateverTheInterleaving() throws {
        let a = Receipt(fromNode: 1, msgId: 10), b = Receipt(fromNode: 2, msgId: 20), c = Receipt(fromNode: 3, msgId: 30)
        let pt = cat(refEntry(3, ref(3, 30)), refEntry(2, ref(1, 10)), refEntry(3, ref(1, 10)), RawWire.varintField(1, 4),
                     refEntry(2, ref(2, 20)), refEntry(3, ref(2, 20)))
        XCTAssertEqual(try cipher.open(try body(2, pt), fromNode: node).body,
                       .receipts(ReceiptBatch(sentAtMs: 4, receipts: [a, b], reads: [c, a, b])))
        // The same pair in both lists is valid and kept in both.
        let both = cat(refEntry(2, ref(1, 10)), refEntry(3, ref(1, 10)))
        XCTAssertEqual(try cipher.open(try body(2, both), fromNode: node).body,
                       .receipts(ReceiptBatch(sentAtMs: 0, receipts: [a], reads: [a])))
        // The limit counts both lists, duplicates across them included: 6 + 5 is 11.
        let eleven = (0..<6).flatMap { _ in refEntry(2, ref(1, 10)) } + (0..<5).flatMap { _ in refEntry(3, ref(1, 10)) }
        assertOpenFails(try body(2, eleven), .invalidBody, "6 + 5")
        assertOpenFails(try body(2, [] as [UInt8] + RawWire.varintField(1, 1)), .invalidBody, "no entries")
        XCTAssertNoThrow(try cipher.open(try body(2, refEntry(3, ref(1, 10))), fromNode: node), "reads only")
    }

    func testAbsentReplyToIsNotAReplyAndAnEmptyOneIs() throws {
        let text = RawWire.lenField(2, Array("re".utf8))
        XCTAssertEqual(try cipher.open(try body(1, text), fromNode: node).body, self.text("re", at: 0))
        XCTAssertEqual(try cipher.open(try body(1, text + [0x1a, 0x00]), fromNode: node).body,
                       .text(TextMessage(sentAtMs: 0, text: "re", replyTo: Receipt())))
        // Non-canonical order: reply_to before sent_at_ms.
        XCTAssertEqual(try cipher.open(try body(1, cat(refEntry(3, ref(1, 2)), text, RawWire.varintField(1, 8))), fromNode: node).body,
                       .text(TextMessage(sentAtMs: 8, text: "re", replyTo: Receipt(fromNode: 1, msgId: 2))))
    }

    func testSealChecksReplyAndReadsBodiesBeforeNonceLength() {
        let badReply = EnvelopeBody.text(TextMessage(sentAtMs: 1, text: String(repeating: "a", count: 145), replyTo: Receipt()))
        let badReads = EnvelopeBody.receipts(ReceiptBatch(sentAtMs: 1))
        for bad in [badReply, badReads] {
            for n in [0, 11, 13] {
                XCTAssertThrowsError(try cipher.seal(bad, fromNode: node, nonce: Data(repeating: 0, count: n))) {
                    XCTAssertEqual($0 as? EnvelopeError, .invalidBody, "nonce \(n)")
                }
            }
        }
    }
}
