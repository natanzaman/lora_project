import XCTest
@testable import MeshKit

final class SizeBudgetTests: XCTestCase {
    let cipher = CrewCipher(crewKey: testCrewKey())
    let node: UInt32 = 0xFFFF_FFFF
    /// Largest legal timestamp: forces the 6-byte varint the budget assumes.
    let maxSentAt: Int64 = (1 << 42) - 1
    /// Spec 6.2: the largest valid envelope (a 160-byte text).
    let maxValidEnvelope = 212

    private func seal(_ body: EnvelopeBody) throws -> Data {
        let sealed = try cipher.seal(body, fromNode: node)
        XCTAssertLessThanOrEqual(sealed.count, maxValidEnvelope)
        let opened = try cipher.open(sealed, fromNode: node)
        XCTAssertEqual(opened.body, body)
        XCTAssertEqual(try CrewCipher.serialize(opened.body), try CrewCipher.serialize(body), "byte-identical round trip")
        return sealed
    }

    // MARK: spec section 6 worst cases

    func testConstantsMatchSpec() {
        XCTAssertEqual(CrewCipher.maxTextBytes, 160)
        XCTAssertEqual(CrewCipher.maxRefBytes, 96)
        XCTAssertEqual(CrewCipher.maxPremadeCode, 65535)
        XCTAssertEqual(CrewCipher.maxEventEtaMin, 1440)
        XCTAssertEqual(CrewCipher.maxEnvelopeBytes, 219)
        XCTAssertEqual(MeshKit.maxBroadcastPayloadBytes, 231)
        XCTAssertEqual(MeshKit.maxDirectPayloadBytes, 219)
        XCTAssertEqual(MeshKit.maxToRadioPayloadBytes, 233)
    }

    func testWorstCaseSizesMatchSpecTable() throws {
        XCTAssertNotEqual(testCrewKey().keyId, 0, "table assumes key_id != 0")

        let text = try seal(.text(TextMessage(
            sentAtMs: maxSentAt, text: String(repeating: "a", count: CrewCipher.maxTextBytes))))
        XCTAssertEqual(text.count, 212)

        let receipts = try seal(.receipts(ReceiptBatch(
            sentAtMs: maxSentAt,
            receipts: (0..<10).map { Receipt(fromNode: 0xFFFF_FFF0 + UInt32($0), msgId: UInt64.max - UInt64($0)) })))
        XCTAssertEqual(receipts.count, 209)

        let roster = try seal(.rosterAnnounce(RosterAnnounce(
            sentAtMs: maxSentAt, uid: String(repeating: "u", count: 64),
            displayName: String(repeating: "n", count: 32), nodeNum: .max)))
        XCTAssertEqual(roster.count, 154)
    }

    func testHeadroomUnderBothNodeCeilings() {
        XCTAssertEqual(MeshKit.maxBroadcastPayloadBytes - maxValidEnvelope, 19)
        XCTAssertEqual(MeshKit.maxDirectPayloadBytes - maxValidEnvelope, 7)
        XCTAssertLessThanOrEqual(maxValidEnvelope, CrewCipher.maxEnvelopeBytes)
    }

    func testSmallTimestampsAreNeverLarger() throws {
        let small = try seal(.text(TextMessage(sentAtMs: 1, text: String(repeating: "a", count: 160))))
        XCTAssertEqual(small.count, 212 - 5)
    }

    // MARK: multi-byte UTF-8

    func testMultiByteTextAtTheByteLimit() throws {
        let twoByte = String(repeating: "\u{00E9}", count: 80)
        let threeByte = String(repeating: "\u{20AC}", count: 53) + "a"
        let fourByte = String(repeating: "\u{1F600}", count: 40)
        for s in [twoByte, threeByte, fourByte] {
            XCTAssertEqual(s.utf8.count, 160)
            let sealed = try seal(.text(TextMessage(sentAtMs: maxSentAt, text: s)))
            XCTAssertEqual(sealed.count, 212)
        }
    }

    /// One byte over the cap would give a 213-byte envelope (spec 6.2); it never gets that far.
    func testOver160BytesIsRejectedByValidateAndSeal() {
        let cases = [
            String(repeating: "a", count: 161),
            String(repeating: "\u{00E9}", count: 80) + "a",  // 161 bytes
            String(repeating: "\u{20AC}", count: 53) + "ab",  // 161 bytes
            String(repeating: "\u{1F600}", count: 40) + "a",  // 161 bytes
            String(repeating: "\u{1F600}", count: 41),  // 164 bytes
            String(repeating: "a", count: 180),  // the Draft 3 cap
        ]
        for s in cases {
            XCTAssertGreaterThan(s.utf8.count, 160)
            let body = EnvelopeBody.text(TextMessage(sentAtMs: 1, text: s))
            XCTAssertThrowsError(try body.validate()) { XCTAssertEqual($0 as? EnvelopeError, .invalidBody) }
            XCTAssertThrowsError(try cipher.seal(body, fromNode: node)) {
                XCTAssertEqual($0 as? EnvelopeError, .invalidBody)
            }
        }
    }

    // MARK: seeded property test

    /// Random valid string of 1...maxBytes UTF-8 bytes built from 1- to 4-byte scalars.
    private func randomString(_ rng: inout SplitMix64, maxBytes: Int) -> String {
        let target = Int.random(in: 1...maxBytes, using: &rng)
        var s = ""
        var used = 0
        while used < target {
            let width = Int.random(in: 1...4, using: &rng)
            let range: ClosedRange<UInt32>
            switch width {
            case 1: range = 0x20...0x7E
            case 2: range = 0x80...0x7FF
            case 3: range = Bool.random(using: &rng) ? 0x800...0xD7FF : 0xE000...0xFFFD
            default: range = 0x10000...0x10FFFF
            }
            let scalar = Unicode.Scalar(UInt32.random(in: range, using: &rng))!
            let w = String(scalar).utf8.count
            guard used + w <= maxBytes else { break }
            s.unicodeScalars.append(scalar)
            used += w
        }
        return s.isEmpty ? "a" : s
    }

    private func randomSentAt(_ rng: inout SplitMix64) -> Int64 {
        switch Int.random(in: 0..<4, using: &rng) {
        case 0: return Int64.random(in: 0..<(1 << 42), using: &rng)
        case 1: return (1 << 42) - 1 - Int64.random(in: 0..<1000, using: &rng)
        case 2: return Int64.random(in: 1_600_000_000_000...1_900_000_000_000, using: &rng)
        default: return Int64.random(in: 0..<128, using: &rng)
        }
    }

    /// A valid event of a random kind, with the fields its kind allows (spec 5 table).
    private func randomEvent(_ rng: inout SplitMix64) -> EventMessage {
        let kind = EventKind.allCases.randomElement(using: &rng)!
        var e = EventMessage(sentAtMs: randomSentAt(&rng), kind: kind)
        switch kind {
        case .going:
            e.ref = randomString(&rng, maxBytes: CrewCipher.maxRefBytes)
            if Bool.random(using: &rng) { e.etaMin = UInt32.random(in: 1...CrewCipher.maxEventEtaMin, using: &rng) }
        case .maybe, .here, .checkedIn, .cleared:
            e.ref = randomString(&rng, maxBytes: CrewCipher.maxRefBytes)
        case .message:
            e.code = UInt32.random(in: 1...CrewCipher.maxPremadeCode, using: &rng)
            if Bool.random(using: &rng) { e.ref = randomString(&rng, maxBytes: CrewCipher.maxRefBytes) }
        case .sharingPaused, .sharingResumed:
            break
        }
        return e
    }

    func testRandomValidBodiesStayWithinBudgetAndRoundTrip() throws {
        var rng = SplitMix64(seed: 0xFE57_1CAB_0000_0001)
        var biggest = 0
        for i in 0..<4000 {
            let body: EnvelopeBody
            switch i % 4 {
            case 0:
                body = .text(TextMessage(
                    sentAtMs: randomSentAt(&rng), text: randomString(&rng, maxBytes: CrewCipher.maxTextBytes)))
            case 1:
                let n = Int.random(in: 1...10, using: &rng)
                body = .receipts(ReceiptBatch(sentAtMs: randomSentAt(&rng), receipts: (0..<n).map { _ in
                    Receipt(fromNode: UInt32.random(in: 0...UInt32.max, using: &rng), msgId: UInt64.random(in: 0...UInt64.max, using: &rng))
                }))
            case 2:
                body = .rosterAnnounce(RosterAnnounce(
                    sentAtMs: randomSentAt(&rng), uid: randomString(&rng, maxBytes: 64),
                    displayName: randomString(&rng, maxBytes: 32), nodeNum: UInt32.random(in: 1...UInt32.max, using: &rng)))
            default:
                body = .event(randomEvent(&rng))
            }
            // A roster announce can only be sealed by the node it names (spec 7).
            var from = UInt32.random(in: 0...UInt32.max, using: &rng)
            if case .rosterAnnounce(let a) = body { from = a.nodeNum }
            let sealed = try cipher.seal(body, fromNode: from)
            biggest = max(biggest, sealed.count)
            XCTAssertLessThanOrEqual(sealed.count, maxValidEnvelope, "iteration \(i)")
            let opened = try cipher.open(sealed, fromNode: from)
            XCTAssertEqual(opened.body, body, "iteration \(i)")
            XCTAssertEqual(try CrewCipher.serialize(opened.body), try CrewCipher.serialize(body), "iteration \(i)")
        }
        XCTAssertLessThanOrEqual(biggest, maxValidEnvelope)
    }

    func testRandomBodiesAreDeterministicForASeed() {
        var a = SplitMix64(seed: 7), b = SplitMix64(seed: 7)
        XCTAssertEqual(randomString(&a, maxBytes: 160), randomString(&b, maxBytes: 160))
        // Known SplitMix64 first output for seed 0 (reference constant from the algorithm's author).
        var z = SplitMix64(seed: 0)
        XCTAssertEqual(z.next(), 0xE220_A839_7B1D_CDAF)
    }

    // MARK: Draft 8: replies and reads

    private let fullRef = Receipt(fromNode: 0xFFFF_FFF0, msgId: UInt64.max - 3)

    func testReplyAndMixedReceiptSizesMatchSpecTable() throws {
        XCTAssertEqual(CrewCipher.maxReplyTextBytes, 144)
        let reply = try seal(.text(TextMessage(
            sentAtMs: maxSentAt, text: String(repeating: "a", count: 144), replyTo: fullRef)))
        XCTAssertEqual(reply.count, 212)
        // Multi-byte text at the reply cap.
        for s in [String(repeating: "\u{00E9}", count: 72), String(repeating: "\u{20AC}", count: 48),
                  String(repeating: "\u{1F600}", count: 36)] {
            XCTAssertEqual(s.utf8.count, 144)
            XCTAssertEqual(try seal(.text(TextMessage(sentAtMs: maxSentAt, text: s, replyTo: fullRef))).count, 212)
        }
        // 10 entries in any split of the two lists: still 209.
        for reads in 0...10 {
            let r = (0..<(10 - reads)).map { Receipt(fromNode: 0xFFFF_FFF0 + UInt32($0), msgId: UInt64.max - UInt64($0)) }
            let w = (0..<reads).map { Receipt(fromNode: 0xFFFF_FF00 + UInt32($0), msgId: UInt64.max - 50 - UInt64($0)) }
            let sealed = try seal(.receipts(ReceiptBatch(sentAtMs: maxSentAt, receipts: r, reads: w)))
            XCTAssertEqual(sealed.count, 209, "\(10 - reads) receipts + \(reads) reads")
        }
    }

    /// One byte over the reply cap would give 213 (spec 6.2); the zero reference costs only 2 bytes
    /// but the cap does not depend on it.
    func testReplyOver144BytesIsRejectedWhateverTheReference() {
        for ref in [fullRef, Receipt(), Receipt(fromNode: 1, msgId: 0)] {
            for s in [String(repeating: "a", count: 145), String(repeating: "\u{00E9}", count: 72) + "a", String(repeating: "\u{1F600}", count: 37)] {
                let body = EnvelopeBody.text(TextMessage(sentAtMs: 1, text: s, replyTo: ref))
                XCTAssertThrowsError(try body.validate()) { XCTAssertEqual($0 as? EnvelopeError, .invalidBody) }
                XCTAssertThrowsError(try cipher.seal(body, fromNode: node)) { XCTAssertEqual($0 as? EnvelopeError, .invalidBody) }
            }
        }
    }

    // MARK: Draft 9: events

    private let maxRef = String(repeating: "r", count: 96)

    /// The three event rows of the spec 6.2 table: the two valid worst cases seal to 151 and 152
    /// (a 1-byte ciphertext length); the all-fields upper bound is 156 and never seals.
    func testEventWorstCaseSizesMatchSpecTable() throws {
        let going = try seal(.event(EventMessage(sentAtMs: maxSentAt, kind: .going, ref: maxRef, etaMin: 1440)))
        XCTAssertEqual(going.count, 151)
        XCTAssertEqual(try CrewCipher.serialize(.event(EventMessage(sentAtMs: maxSentAt, kind: .going, ref: maxRef, etaMin: 1440))).count, 110)
        let message = try seal(.event(EventMessage(sentAtMs: maxSentAt, kind: .message, ref: maxRef, code: 65535)))
        XCTAssertEqual(message.count, 152)
        XCTAssertEqual(try CrewCipher.serialize(.event(EventMessage(sentAtMs: maxSentAt, kind: .message, ref: maxRef, code: 65535))).count, 111)
        // Multi-byte refs at the cap give the same sizes.
        for s in [String(repeating: "\u{00E9}", count: 48), String(repeating: "\u{20AC}", count: 32), String(repeating: "\u{1F600}", count: 24)] {
            XCTAssertEqual(s.utf8.count, 96)
            XCTAssertEqual(try seal(.event(EventMessage(sentAtMs: maxSentAt, kind: .going, ref: s, etaMin: 1440))).count, 151)
            XCTAssertEqual(try seal(.event(EventMessage(sentAtMs: maxSentAt, kind: .message, ref: s, code: 65535))).count, 152)
        }

        // The upper bound: every field at its maximum is an invalid combination (code on a GOING with
        // an eta), so it is refused by Seal and by Open; by hand its envelope is 156 bytes.
        let bound = EnvelopeBody.event(EventMessage(sentAtMs: maxSentAt, kind: .going, ref: maxRef, code: 65535, etaMin: 1440))
        let plaintext = [UInt8](try CrewCipher.serialize(bound))
        XCTAssertEqual(plaintext.count, 114)
        XCTAssertThrowsError(try cipher.seal(bound, fromNode: node)) { XCTAssertEqual($0 as? EnvelopeError, .invalidBody) }
        let envelope = try envelopeFor(plaintext: plaintext, key: testCrewKey(), type: 4, fromNode: node, nonce: (1...12).map { UInt8($0) })
        XCTAssertEqual(envelope.count, 156)
        XCTAssertThrowsError(try cipher.open(envelope, fromNode: node)) { XCTAssertEqual($0 as? EnvelopeError, .invalidBody) }
        // Draft 9 changes no limit: events sit at least 56 bytes under the 212 cap.
        XCTAssertEqual(212 - envelope.count, 56)
        XCTAssertEqual(CrewCipher.maxEnvelopeBytes, 219)
    }

    func testEveryValidRefLengthAndEtaStaysWithin152() throws {
        for n in 1...CrewCipher.maxRefBytes {
            let ref = String(repeating: "r", count: n)
            XCTAssertLessThanOrEqual(try seal(.event(EventMessage(sentAtMs: maxSentAt, kind: .going, ref: ref, etaMin: 1440))).count, 151, "going \(n)")
            XCTAssertLessThanOrEqual(try seal(.event(EventMessage(sentAtMs: maxSentAt, kind: .message, ref: ref, code: 65535))).count, 152, "message \(n)")
        }
        for eta: UInt32 in [1, 127, 128, 1440] {
            XCTAssertLessThanOrEqual(try seal(.event(EventMessage(sentAtMs: maxSentAt, kind: .going, ref: maxRef, etaMin: eta))).count, 151, "eta \(eta)")
        }
        for code: UInt32 in [1, 127, 128, 16383, 16384, 65535] {
            XCTAssertLessThanOrEqual(try seal(.event(EventMessage(sentAtMs: maxSentAt, kind: .message, ref: maxRef, code: code))).count, 152, "code \(code)")
        }
        // The smallest valid event: kind only, sent_at_ms 0.
        XCTAssertEqual(try seal(.event(EventMessage(sentAtMs: 0, kind: .sharingPaused))).count, 24 + 1 + 2 + 16)
    }

    /// One byte over the ref cap would give 152 or 153; it never gets that far (spec 6.2).
    func testRefOver96BytesIsRejectedByValidateAndSeal() {
        for s in [String(repeating: "r", count: 97), String(repeating: "\u{00E9}", count: 48) + "a", String(repeating: "\u{1F600}", count: 25)] {
            XCTAssertGreaterThan(s.utf8.count, 96)
            for body in [EnvelopeBody.event(EventMessage(sentAtMs: 1, kind: .going, ref: s)), .event(EventMessage(sentAtMs: 1, kind: .message, ref: s, code: 1))] {
                XCTAssertThrowsError(try body.validate()) { XCTAssertEqual($0 as? EnvelopeError, .invalidBody) }
                XCTAssertThrowsError(try cipher.seal(body, fromNode: node)) { XCTAssertEqual($0 as? EnvelopeError, .invalidBody) }
            }
        }
    }

    /// Every valid reply or mixed-receipt body, at every length and split, stays within 212 (P16).
    func testEveryValidReplyLengthAndEverySplitStaysWithin212() throws {
        let refs = [fullRef, Receipt(), Receipt(fromNode: 7, msgId: 0), Receipt(fromNode: 0, msgId: 0x0102_0304_0506_0708)]
        for ref in refs {
            for n in 1...144 {
                let body = EnvelopeBody.text(TextMessage(sentAtMs: maxSentAt, text: String(repeating: "a", count: n), replyTo: ref))
                XCTAssertLessThanOrEqual(try cipher.seal(body, fromNode: node).count, 212, "\(n) bytes, \(ref)")
            }
        }
        for total in 1...10 {
            for reads in 0...total {
                let r = Array(repeating: fullRef, count: total - reads)
                let body = EnvelopeBody.receipts(ReceiptBatch(sentAtMs: maxSentAt, receipts: r, reads: Array(repeating: fullRef, count: reads)))
                XCTAssertLessThanOrEqual(try cipher.seal(body, fromNode: node).count, 209, "\(total - reads)+\(reads)")
            }
        }
    }
}
