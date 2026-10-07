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

    func testRandomValidBodiesStayWithinBudgetAndRoundTrip() throws {
        var rng = SplitMix64(seed: 0xFE57_1CAB_0000_0001)
        var biggest = 0
        for i in 0..<3000 {
            let body: EnvelopeBody
            switch i % 3 {
            case 0:
                body = .text(TextMessage(
                    sentAtMs: randomSentAt(&rng), text: randomString(&rng, maxBytes: CrewCipher.maxTextBytes)))
            case 1:
                let n = Int.random(in: 1...10, using: &rng)
                body = .receipts(ReceiptBatch(sentAtMs: randomSentAt(&rng), receipts: (0..<n).map { _ in
                    Receipt(fromNode: UInt32.random(in: 0...UInt32.max, using: &rng), msgId: UInt64.random(in: 0...UInt64.max, using: &rng))
                }))
            default:
                body = .rosterAnnounce(RosterAnnounce(
                    sentAtMs: randomSentAt(&rng), uid: randomString(&rng, maxBytes: 64),
                    displayName: randomString(&rng, maxBytes: 32), nodeNum: UInt32.random(in: 1...UInt32.max, using: &rng)))
            }
            let from = UInt32.random(in: 0...UInt32.max, using: &rng)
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
}
