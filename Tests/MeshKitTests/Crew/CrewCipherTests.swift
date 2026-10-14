import CryptoKit
import MeshProto
import XCTest
@testable import MeshKit

// MARK: - Raw builders (no production encoding code, only the spec's byte layouts)

enum RawWire {
    static func varint(_ value: UInt64) -> [UInt8] {
        var v = value
        var out: [UInt8] = []
        while v >= 0x80 {
            out.append(UInt8(v & 0x7F) | 0x80)
            v >>= 7
        }
        out.append(UInt8(v))
        return out
    }

    static func le32(_ v: UInt32) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: v >> UInt32(8 * $0)) } }
    static func be32(_ v: UInt32) -> [UInt8] { le32(v).reversed() }
    static func le64(_ v: UInt64) -> [UInt8] { (0..<8).map { UInt8(truncatingIfNeeded: v >> UInt64(8 * $0)) } }

    static func lenField(_ number: UInt64, _ bytes: [UInt8]) -> [UInt8] {
        varint(number << 3 | 2) + varint(UInt64(bytes.count)) + bytes
    }

    static func varintField(_ number: UInt64, _ v: UInt64) -> [UInt8] { varint(number << 3) + varint(v) }
}

/// Envelope fields as an ordered list so tests can reorder or omit them freely.
struct RawEnvelope {
    var version: UInt64? = 1
    var type: UInt64? = 1
    var keyId: UInt32?
    var nonce: [UInt8]?
    var ciphertext: [UInt8]?

    func bytes(order: [Int] = [1, 2, 3, 4, 5]) -> Data {
        var out: [UInt8] = []
        for n in order {
            switch n {
            case 1: if let version { out += RawWire.varintField(1, version) }
            case 2: if let type { out += RawWire.varintField(2, type) }
            case 3: if let keyId { out += [0x1d] + RawWire.le32(keyId) }
            case 4: if let nonce { out += RawWire.lenField(4, nonce) }
            default: if let ciphertext { out += RawWire.lenField(5, ciphertext) }
            }
        }
        return Data(out)
    }
}

/// Plain AES-GCM under the crew's derived key, so tests can authenticate arbitrary plaintext.
func sealRaw(
    plaintext: [UInt8], key: CrewKey, type: UInt8, fromNode: UInt32, nonce: [UInt8], keyIdInAAD: UInt32? = nil
) throws -> [UInt8] {
    let aad = Data([1, type] + RawWire.be32(keyIdInAAD ?? key.keyId) + RawWire.be32(fromNode))
    let box = try AES.GCM.seal(
        Data(plaintext), using: SymmetricKey(data: key.envelopeKey),
        nonce: try AES.GCM.Nonce(data: Data(nonce)), authenticating: aad)
    return Array(box.ciphertext + box.tag)
}

func envelopeFor(
    plaintext: [UInt8], key: CrewKey, type: UInt8, fromNode: UInt32, nonce: [UInt8]
) throws -> Data {
    let ct = try sealRaw(plaintext: plaintext, key: key, type: type, fromNode: fromNode, nonce: nonce)
    return RawEnvelope(version: 1, type: UInt64(type), keyId: key.keyId, nonce: nonce, ciphertext: ct).bytes()
}

// MARK: - Tests

final class CrewCipherTests: XCTestCase {
    let key = testCrewKey()
    let node: UInt32 = 0x1234_5678
    let nonce = Data((1...12).map { UInt8($0) })
    var cipher: CrewCipher { CrewCipher(crewKey: key) }

    private func text(_ s: String, at t: Int64 = 1_700_000_000_000) -> EnvelopeBody {
        .text(TextMessage(sentAtMs: t, text: s))
    }

    private func assertOpenFails(
        _ data: Data, _ expected: EnvelopeError, from: UInt32? = nil, file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertThrowsError(try cipher.open(data, fromNode: from ?? node), file: file, line: line) {
            XCTAssertEqual($0 as? EnvelopeError, expected, file: file, line: line)
        }
    }

    // MARK: byte-exact

    func testTextEnvelopeIsByteExactPerSpec() throws {
        let sentAt: Int64 = 1_700_000_000_000
        let body = text("hi", at: sentAt)
        let sealed = try cipher.seal(body, fromNode: node, nonce: nonce)

        // Spec 5: 08 <varint sent_at_ms> 12 <len> <text>
        let plaintext = RawWire.varintField(1, UInt64(sentAt)) + RawWire.lenField(2, Array("hi".utf8))
        XCTAssertEqual(plaintext.count, 1 + 6 + 1 + 1 + 2, "sent_at_ms is a 6-byte varint")
        // Spec 4: AAD = version, type, keyId BE, fromNode BE.
        let kid = RefHKDF.derive(ikm: testKeyBytes, salt: Data(), info: Data("festy-mesh/v1/key-id".utf8), count: 4)
        let aad = Data([1, 1]) + kid + Data(RawWire.be32(node))
        let ekey = RefHKDF.derive(ikm: testKeyBytes, salt: Data(), info: Data("festy-mesh/v1/envelope-key".utf8), count: 32)
        let box = try AES.GCM.seal(
            Data(plaintext), using: SymmetricKey(data: ekey),
            nonce: try AES.GCM.Nonce(data: nonce), authenticating: aad)
        let ct = Array(box.ciphertext + box.tag)
        XCTAssertEqual(ct.count, plaintext.count + 16)

        // Spec 3.1: 08 01 | 10 01 | 1d <keyId LE> | 22 0c <nonce> | 2a <len> <ct>
        let keyIdBE = [UInt8](kid)
        var expected: [UInt8] = [0x08, 0x01, 0x10, 0x01, 0x1d]
        expected += Array(keyIdBE.reversed())
        expected += [0x22, 0x0c]
        expected += [UInt8](nonce)
        expected += [0x2a, UInt8(ct.count)]
        expected += ct
        XCTAssertEqual(TestHex.string(sealed), TestHex.string(expected))
        XCTAssertEqual(sealed.count, 24 + 1 + ct.count)
    }

    func testReceiptsAndRosterBodiesAreByteExact() throws {
        let r = ReceiptBatch(sentAtMs: 5, receipts: [Receipt(fromNode: 0xAABB_CCDD, msgId: 0x0102_0304_0506_0708), Receipt(fromNode: 0, msgId: 9)])
        let rp = try CrewCipher.serialize(.receipts(r))
        // 08 05 | 12 0d 0d <from LE> 11 <id LE> | 12 0a ... (zero from_node omitted)
        var expR: [UInt8] = [0x08, 0x05, 0x12, 0x0e, 0x0d]
        expR += RawWire.le32(0xAABB_CCDD)
        expR += [0x11]
        expR += RawWire.le64(0x0102_0304_0506_0708)
        expR += [0x12, 0x09, 0x11]
        expR += RawWire.le64(9)
        XCTAssertEqual([UInt8](rp), expR)

        let ro = RosterAnnounce(sentAtMs: 0, uid: "u1", displayName: "Zed", nodeNum: 0x0A0B_0C0D)
        let op = try CrewCipher.serialize(.rosterAnnounce(ro))
        // sent_at_ms == 0 is omitted. 12 uid | 1a name | 25 node_num LE
        var expO: [UInt8] = [0x12, 0x02, 0x75, 0x31, 0x1a, 0x03, 0x5a, 0x65, 0x64, 0x25]
        expO += RawWire.le32(0x0A0B_0C0D)
        XCTAssertEqual([UInt8](op), expO)
    }

    func testEnvelopeWithZeroKeyIdOmitsTheField() throws {
        // Hand-assembled envelope for keyId 0 is not reachable with a real key; check the
        // generated encoder's omission rule on the outer frame instead.
        var e = FestyMesh_FestyEnvelope()
        e.version = 1
        e.type = .text
        e.nonce = Data(repeating: 1, count: 12)
        e.ciphertext = Data(repeating: 2, count: 20)
        let bytes = [UInt8](try e.serializedData())
        XCTAssertEqual(Array(bytes.prefix(4)), [0x08, 0x01, 0x10, 0x01])
        XCTAssertEqual(bytes[4], 0x22, "key_id (tag 1d) must be omitted when 0")
        XCTAssertEqual(bytes.count, 19 + 1 + 20)
    }

    func testSealOutputMatchesRawBuilderLayout() throws {
        let sealed = try cipher.seal(text("layout"), fromNode: node, nonce: nonce)
        let ct = Array(sealed.suffix(sealed.count - 25))
        let raw = RawEnvelope(version: 1, type: 1, keyId: key.keyId, nonce: [UInt8](nonce), ciphertext: ct).bytes()
        XCTAssertEqual(sealed, raw)
    }

    // MARK: round trips

    func testRoundTripAllBodyTypes() throws {
        let bodies: [EnvelopeBody] = [
            text("hello, crew \u{1F600} \u{00E9}"),
            .receipts(ReceiptBatch(sentAtMs: 42, receipts: [Receipt(fromNode: 1, msgId: .max), Receipt(fromNode: .max, msgId: 0)])),
            .rosterAnnounce(RosterAnnounce(sentAtMs: 0, uid: "firebase-uid-123", displayName: "Nat", nodeNum: node)),
            .event(EventMessage(sentAtMs: 42, kind: .going, ref: "pin1", etaMin: 30)),
        ]
        for body in bodies {
            let sealed = try cipher.seal(body, fromNode: node, nonce: nonce)
            let opened = try cipher.open(sealed, fromNode: node)
            XCTAssertEqual(opened.body, body)
            XCTAssertEqual(opened.msgId, 0x0102_0304_0506_0708)
        }
    }

    func testRandomNonceIsFreshAndMsgIdFollowsIt() throws {
        let body = text("x")
        let a = try cipher.seal(body, fromNode: node)
        let b = try cipher.seal(body, fromNode: node)
        XCTAssertNotEqual(a, b)
        let oa = try cipher.open(a, fromNode: node), ob = try cipher.open(b, fromNode: node)
        XCTAssertNotEqual(oa.msgId, ob.msgId)
    }

    func testExplicitNonceMustBe12Bytes() {
        for n in [0, 11, 13, 16] {
            XCTAssertThrowsError(try cipher.seal(text("x"), fromNode: node, nonce: Data(repeating: 1, count: n))) {
                XCTAssertEqual($0 as? EnvelopeError, .badNonceLength)
            }
        }
    }

    func testMsgIdIsBigEndianOfFirstEightNonceBytes() throws {
        let n = Data([0xFF, 0, 0, 0, 0, 0, 0, 1, 0xAA, 0xBB, 0xCC, 0xDD])
        let opened = try cipher.open(try cipher.seal(text("x"), fromNode: node, nonce: n), fromNode: node)
        XCTAssertEqual(opened.msgId, 0xFF00_0000_0000_0001)
    }

    // MARK: mutation

    func testEverySingleByteMutationIsRejected() throws {
        for body in [text("mutate me"),
                     .receipts(ReceiptBatch(sentAtMs: 9, receipts: [Receipt(fromNode: 5, msgId: 6)])),
                     .rosterAnnounce(RosterAnnounce(sentAtMs: 9, uid: "u", displayName: "n", nodeNum: node))] {
            let valid = try cipher.seal(body, fromNode: node, nonce: nonce)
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
    }

    func testEverySingleByteMutationOfAReplyOrAReadsEnvelopeIsRejected() throws {
        let ref = Receipt(fromNode: 5, msgId: 6)
        for body in [EnvelopeBody.text(TextMessage(sentAtMs: 9, text: "re", replyTo: ref)),
                     .receipts(ReceiptBatch(sentAtMs: 9, receipts: [ref], reads: [Receipt(fromNode: 7, msgId: 8)]))] {
            let valid = try cipher.seal(body, fromNode: node, nonce: nonce)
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
    }

    func testTruncationsAreRejected() throws {
        let valid = try cipher.seal(text("truncate"), fromNode: node, nonce: nonce)
        for n in 1..<valid.count {
            XCTAssertThrowsError(try cipher.open(valid.prefix(n), fromNode: node), "prefix \(n)")
        }
    }

    // MARK: spec section 7 error table

    func testMalformedEnvelope() throws {
        assertOpenFails(Data([0xFF]), .malformed)
        assertOpenFails(Data([0x08]), .malformed)  // tag without value
        assertOpenFails(Data([0x2a, 0x05, 0x01]), .malformed)  // length exceeds input
        assertOpenFails(Data([0x80]), .malformed)  // unterminated varint
        assertOpenFails(Data([0x00, 0x01]), .malformed)  // field number 0
        assertOpenFails(Data([0x0e, 0x01]), .malformed)  // wire type 6
        assertOpenFails(Data([0x0c]), .malformed)  // stray end-group
        // Wire-type mismatch on a known field: version sent as length-delimited.
        assertOpenFails(Data([0x0a, 0x01, 0x01]), .malformed)
        // nonce sent as varint.
        assertOpenFails(Data([0x20, 0x01]), .malformed)
        // key_id as varint rather than fixed32.
        assertOpenFails(Data([0x18, 0x01]), .malformed)
        // A violation after a correct version is malformed; after a wrong one it is
        // unsupportedVersion (spec 3.3, covered in WireDecodingTests).
        assertOpenFails(Data([0x08, 0x01, 0xFF]), .malformed)
        assertOpenFails(Data([0x08, 0x02, 0xFF]), .unsupportedVersion)
    }

    func testEmptyInputIsUnsupportedVersionBecauseVersionDefaultsToZero() {
        assertOpenFails(Data(), .unsupportedVersion)
    }

    func testUnsupportedVersion() throws {
        let ct = [UInt8](repeating: 0, count: 20)
        for v: UInt64? in [0, 2, 255, 1 << 32 | 1, nil] {
            let env = RawEnvelope(version: v, type: 1, keyId: key.keyId, nonce: [UInt8](nonce), ciphertext: ct).bytes()
            assertOpenFails(env, .unsupportedVersion)
        }
        // Version is checked before anything else that is wrong.
        let allWrong = RawEnvelope(version: 2, type: 9, keyId: 1, nonce: [1], ciphertext: []).bytes()
        assertOpenFails(allWrong, .unsupportedVersion)
    }

    func testUnknownType() {
        let ct = [UInt8](repeating: 0, count: 20)
        // Draft 9 knows type 4; 5 and above, 0, absent, and anything past 32 bits are unknown.
        for t: UInt64? in [0, 5, 99, nil, 1 << 32 | 1, 1 << 32 | 4] {
            let env = RawEnvelope(version: 1, type: t, keyId: key.keyId, nonce: [UInt8](nonce), ciphertext: ct).bytes()
            assertOpenFails(env, .unknownType)
        }
        let rest = RawEnvelope(version: 1, type: 7, keyId: 1, nonce: [1], ciphertext: []).bytes()
        assertOpenFails(rest, .unknownType)
    }

    func testBadNonceLength() {
        let ct = [UInt8](repeating: 0, count: 20)
        for n in [0, 11, 13, 24] {
            let env = RawEnvelope(version: 1, type: 1, keyId: key.keyId, nonce: [UInt8](repeating: 1, count: n), ciphertext: ct).bytes()
            assertOpenFails(env, .badNonceLength)
        }
        let absent = RawEnvelope(version: 1, type: 1, keyId: key.keyId, nonce: nil, ciphertext: ct).bytes()
        assertOpenFails(absent, .badNonceLength)
        // Beats keyIdMismatch.
        let both = RawEnvelope(version: 1, type: 1, keyId: key.keyId &+ 1, nonce: [1], ciphertext: ct).bytes()
        assertOpenFails(both, .badNonceLength)
    }

    func testKeyIdMismatch() throws {
        let ct = [UInt8](repeating: 0, count: 20)
        let other = RawEnvelope(version: 1, type: 1, keyId: key.keyId ^ 1, nonce: [UInt8](nonce), ciphertext: ct).bytes()
        assertOpenFails(other, .keyIdMismatch)
        // An absent key_id means 0, which differs from this crew's id.
        XCTAssertNotEqual(key.keyId, 0)
        let absent = RawEnvelope(version: 1, type: 1, keyId: nil, nonce: [UInt8](nonce), ciphertext: ct).bytes()
        assertOpenFails(absent, .keyIdMismatch)
        // Beats ciphertextTooShort.
        let short = RawEnvelope(version: 1, type: 1, keyId: key.keyId ^ 1, nonce: [UInt8](nonce), ciphertext: []).bytes()
        assertOpenFails(short, .keyIdMismatch)
        // A genuine envelope from another crew.
        let foreign = try CrewCipher(crewKey: testCrewKey(0x77)).seal(text("x"), fromNode: node, nonce: nonce)
        assertOpenFails(foreign, .keyIdMismatch)
    }

    func testCiphertextTooShort() {
        for n in [0, 1, 16] {
            let env = RawEnvelope(version: 1, type: 1, keyId: key.keyId, nonce: [UInt8](nonce), ciphertext: [UInt8](repeating: 0, count: n)).bytes()
            assertOpenFails(env, .ciphertextTooShort)
        }
        let absent = RawEnvelope(version: 1, type: 1, keyId: key.keyId, nonce: [UInt8](nonce), ciphertext: nil).bytes()
        assertOpenFails(absent, .ciphertextTooShort)
        // 17 bytes is long enough to reach authentication.
        let ok17 = RawEnvelope(version: 1, type: 1, keyId: key.keyId, nonce: [UInt8](nonce), ciphertext: [UInt8](repeating: 0, count: 17)).bytes()
        assertOpenFails(ok17, .authFailed)
    }

    func testAuthFailedForWrongFromNodeAndWrongKeyAndTamperedHeader() throws {
        let sealed = try cipher.seal(text("auth"), fromNode: node, nonce: nonce)
        assertOpenFails(sealed, .authFailed, from: node ^ 1)
        assertOpenFails(sealed, .authFailed, from: 0)

        // Wrong key whose key_id field claims our id (a real different key would hit keyIdMismatch first).
        let other = testCrewKey(0x55)
        let pt = RawWire.varintField(1, 1) + RawWire.lenField(2, Array("x".utf8))
        let ct = try sealRaw(plaintext: pt, key: other, type: 1, fromNode: node, nonce: [UInt8](nonce), keyIdInAAD: key.keyId)
        let forged = RawEnvelope(version: 1, type: 1, keyId: key.keyId, nonce: [UInt8](nonce), ciphertext: ct).bytes()
        assertOpenFails(forged, .authFailed)

        // The type is authenticated: relabel a text envelope as receipts.
        var parts = [UInt8](sealed)
        XCTAssertEqual(parts[2], 0x10)
        parts[3] = 2
        assertOpenFails(Data(parts), .authFailed)
    }

    func testMalformedBodyInsideAuthenticEnvelope() throws {
        let n = [UInt8](nonce)
        let bad: [(UInt8, [UInt8])] = [
            (1, RawWire.varintField(1, 5) + RawWire.lenField(2, [0xC3, 0x28])),  // invalid UTF-8
            (1, RawWire.varintField(1, 5) + RawWire.lenField(2, [0xED, 0xA0, 0x80])),  // surrogate
            (1, RawWire.varintField(1, 5) + RawWire.lenField(2, [0xC0, 0x80])),  // overlong NUL
            (1, [0x12, 0x05, 0x61]),  // truncated length-delimited
            (1, [0x0a, 0x01, 0x61]),  // sent_at_ms as length-delimited
            (1, [0x08]),  // truncated varint tag value
            (2, RawWire.varintField(1, 5) + [0x12, 0x03, 0x0d, 0x01]),  // truncated Receipt
            (2, RawWire.varintField(1, 5) + RawWire.lenField(2, [0x08, 0x01])),  // Receipt field as varint
            (3, RawWire.varintField(1, 5) + RawWire.lenField(2, [0xFF]) + RawWire.lenField(3, [0x61]) + [0x25] + RawWire.le32(1)),
            (3, RawWire.varintField(1, 5) + RawWire.lenField(2, [0x61]) + RawWire.varintField(4, 1)),  // node_num as varint
        ]
        for (i, (type, pt)) in bad.enumerated() {
            let env = try envelopeFor(plaintext: pt, key: key, type: type, fromNode: node, nonce: n)
            XCTAssertThrowsError(try cipher.open(env, fromNode: node), "case \(i)") {
                XCTAssertEqual($0 as? EnvelopeError, .malformedBody, "case \(i)")
            }
        }
    }

    func testInvalidBodyInsideAuthenticEnvelope() throws {
        let n = [UInt8](nonce)
        func textPT(_ at: Int64, _ s: String) throws -> [UInt8] {
            var m = FestyMesh_TextBody(); m.sentAtMs = at; m.text = s
            return [UInt8](try m.serializedData())
        }
        func receiptsPT(_ count: Int) throws -> [UInt8] {
            var m = FestyMesh_ReceiptsBody(); m.sentAtMs = 5
            m.receipts = (0..<count).map { var r = FestyMesh_Receipt(); r.fromNode = UInt32($0 + 1); r.msgID = UInt64($0 + 1); return r }
            return [UInt8](try m.serializedData())
        }
        func rosterPT(uid: String, name: String, node: UInt32, at: Int64 = 5) throws -> [UInt8] {
            var m = FestyMesh_RosterAnnounceBody(); m.sentAtMs = at; m.uid = uid; m.displayName = name; m.nodeNum = node
            return [UInt8](try m.serializedData())
        }
        func eventPT(_ kind: UInt32, ref: String = "", code: UInt32 = 0, eta: UInt32 = 0, at: Int64 = 5) throws -> [UInt8] {
            var m = FestyMesh_EventBody(); m.sentAtMs = at; m.kind = FestyMesh_EventKind(rawValue: Int(kind)) ?? .unspecified
            m.ref = ref; m.code = code; m.etaMin = eta
            return [UInt8](try m.serializedData())
        }
        let cases: [(String, UInt8, [UInt8])] = [
            ("empty text", 1, try textPT(5, "")),
            ("text 161", 1, try textPT(5, String(repeating: "a", count: 161))),
            ("text 180, the Draft 3 cap", 1, try textPT(5, String(repeating: "a", count: 180))),
            ("negative sentAt", 1, try textPT(-1, "x")),
            ("sentAt 2^42", 1, try textPT(1 << 42, "x")),
            ("sentAt int64 max", 1, try textPT(.max, "x")),
            ("0 receipts", 2, try receiptsPT(0)),
            ("11 receipts", 2, try receiptsPT(11)),
            ("receipts sentAt 2^42", 2, RawWire.varintField(1, 1 << 42) + RawWire.lenField(2, [0x0d, 1, 0, 0, 0])),
            ("empty uid", 3, try rosterPT(uid: "", name: "n", node: node)),
            ("uid 65", 3, try rosterPT(uid: String(repeating: "u", count: 65), name: "n", node: node)),
            ("empty name", 3, try rosterPT(uid: "u", name: "", node: node)),
            ("name 33", 3, try rosterPT(uid: "u", name: String(repeating: "n", count: 33), node: node)),
            ("node 0", 3, try rosterPT(uid: "u", name: "n", node: 0)),
            ("node not the sender", 3, try rosterPT(uid: "u", name: "n", node: node ^ 1)),
            ("roster sentAt 2^42", 3, try rosterPT(uid: "u", name: "n", node: node, at: 1 << 42)),
            ("no fields at all", 1, [0x78, 0x01]),  // only an unknown field: text is empty
            ("event kind 0", 4, try eventPT(0, ref: "p")),
            ("event kind 9", 4, RawWire.varintField(2, 9) + RawWire.lenField(3, [0x70])),
            ("going without ref", 4, try eventPT(1)),
            ("ref 97", 4, try eventPT(1, ref: String(repeating: "r", count: 97))),
            ("control character in ref", 4, try eventPT(1, ref: "p\u{0000}")),
            ("code on going", 4, try eventPT(1, ref: "p", code: 1)),
            ("message without code", 4, try eventPT(6, ref: "p")),
            ("code 65536", 4, try eventPT(6, code: 65536)),
            ("eta on here", 4, try eventPT(3, ref: "p", eta: 1)),
            ("eta 1441", 4, try eventPT(1, ref: "p", eta: 1441)),
            ("ref on sharing paused", 4, try eventPT(7, ref: "p")),
            ("event sentAt 2^42", 4, try eventPT(8, at: 1 << 42)),
        ]
        for (name, type, pt) in cases {
            let env = try envelopeFor(plaintext: pt, key: key, type: type, fromNode: node, nonce: n)
            XCTAssertThrowsError(try cipher.open(env, fromNode: node), name) {
                XCTAssertEqual($0 as? EnvelopeError, .invalidBody, name)
            }
        }
        // Boundaries just inside the limits do open.
        for (name, type, pt) in [
            ("text 160", UInt8(1), try textPT((1 << 42) - 1, String(repeating: "a", count: 160))),
            ("10 receipts", 2, try receiptsPT(10)),
            ("roster max", 3, try rosterPT(uid: String(repeating: "u", count: 64), name: String(repeating: "n", count: 32), node: node)),
            ("going max", 4, try eventPT(1, ref: String(repeating: "r", count: 96), eta: 1440, at: (1 << 42) - 1)),
            ("message max", 4, try eventPT(6, ref: String(repeating: "r", count: 96), code: 65535)),
            ("sharing resumed", 4, try eventPT(8)),
        ] {
            let env = try envelopeFor(plaintext: pt, key: key, type: type, fromNode: node, nonce: n)
            XCTAssertNoThrow(try cipher.open(env, fromNode: node), name)
        }
    }

    // MARK: seal-side validation

    func testSealRejectsInvalidBodies() {
        let bad: [EnvelopeBody] = [
            .text(TextMessage(sentAtMs: 0, text: "")),
            .text(TextMessage(sentAtMs: 0, text: String(repeating: "a", count: 161))),
            .text(TextMessage(sentAtMs: -1, text: "x")),
            .text(TextMessage(sentAtMs: 1 << 42, text: "x")),
            .receipts(ReceiptBatch(sentAtMs: 0, receipts: [])),
            .receipts(ReceiptBatch(sentAtMs: 0, receipts: Array(repeating: Receipt(fromNode: 1, msgId: 1), count: 11))),
            .rosterAnnounce(RosterAnnounce(sentAtMs: 0, uid: "", displayName: "n", nodeNum: node)),
            .rosterAnnounce(RosterAnnounce(sentAtMs: 0, uid: "u", displayName: "", nodeNum: node)),
            .rosterAnnounce(RosterAnnounce(sentAtMs: 0, uid: "u", displayName: "n", nodeNum: 0)),
            .rosterAnnounce(RosterAnnounce(sentAtMs: 0, uid: String(repeating: "u", count: 65), displayName: "n", nodeNum: node)),
            .rosterAnnounce(RosterAnnounce(sentAtMs: 0, uid: "u", displayName: String(repeating: "n", count: 33), nodeNum: node)),
            .event(EventMessage(sentAtMs: 0, kind: .going)),
            .event(EventMessage(sentAtMs: 0, kind: .message)),
            .event(EventMessage(sentAtMs: -1, kind: .sharingPaused)),
        ]
        for body in bad {
            XCTAssertThrowsError(try cipher.seal(body, fromNode: node, nonce: nonce), "\(body)") {
                XCTAssertEqual($0 as? EnvelopeError, .invalidBody)
            }
            XCTAssertThrowsError(try body.validate())
        }
    }

    func testLimitsCountBytesNotCharacters() {
        // 81 two-byte characters is 162 bytes: over the limit despite being only 81 characters.
        XCTAssertThrowsError(try cipher.seal(text(String(repeating: "\u{00E9}", count: 81)), fromNode: node))
        XCTAssertNoThrow(try cipher.seal(text(String(repeating: "\u{00E9}", count: 80)), fromNode: node))
    }

    func testErrorRawValuesAreTheSpecStrings() {
        let all: [EnvelopeError] = [.malformed, .unsupportedVersion, .unknownType, .badNonceLength, .keyIdMismatch,
                                    .ciphertextTooShort, .authFailed, .malformedBody, .invalidBody, .payloadTooLarge]
        XCTAssertEqual(all.map(\.rawValue), ["malformed", "unsupportedVersion", "unknownType", "badNonceLength", "keyIdMismatch",
                                             "ciphertextTooShort", "authFailed", "malformedBody", "invalidBody", "payloadTooLarge"])
    }

    // MARK: decoder tolerance (spec 3.2)

    func testDecoderAcceptsAnyFieldOrder() throws {
        let sealed = try cipher.seal(text("order"), fromNode: node, nonce: nonce)
        let ct = Array(sealed.suffix(sealed.count - 25))
        for order in [[5, 4, 3, 2, 1], [3, 5, 1, 4, 2], [2, 1, 5, 3, 4]] {
            let env = RawEnvelope(version: 1, type: 1, keyId: key.keyId, nonce: [UInt8](nonce), ciphertext: ct).bytes(order: order)
            XCTAssertEqual(try cipher.open(env, fromNode: node).body, text("order"))
        }
    }

    func testDecoderSkipsUnknownFields() throws {
        let sealed = try cipher.seal(text("unknown"), fromNode: node, nonce: nonce)
        let extras: [[UInt8]] = [
            [0x78, 0x05],  // field 15 varint
            RawWire.lenField(15, [1, 2, 3]),
            [0x7d] + RawWire.le32(7),  // field 15 fixed32
            [0x79] + RawWire.le64(7),  // field 15 fixed64
            RawWire.lenField(6, []),  // next unused field number
        ]
        for extra in extras {
            XCTAssertEqual(try cipher.open(sealed + extra, fromNode: node).body, text("unknown"), "\(extra)")
            XCTAssertEqual(try cipher.open(Data(extra) + sealed, fromNode: node).body, text("unknown"), "\(extra)")
        }
    }

    func testGroupsAndReservedWireTypesAreMalformedEvenWhenUnknown() throws {
        let sealed = try cipher.seal(text("groups"), fromNode: node, nonce: nonce)
        let bad: [[UInt8]] = [
            [0x7b, 0x08, 0x01, 0x7c],  // field 15 group
            [0x7b],  // lone start-group
            [0x7c],  // lone end-group
            [0x7e, 0x00],  // wire type 6
            [0x7f, 0x00],  // wire type 7
            [0x00, 0x00],  // field number 0
        ]
        for extra in bad {
            assertOpenFails(sealed + extra, .malformed)
        }
        // A varint of 11 bytes is malformed; 10 bytes is fine.
        let ten = [UInt8](repeating: 0x80, count: 9) + [0x00]
        XCTAssertEqual(try cipher.open(sealed + [0x78] + ten, fromNode: node).body, text("groups"))
        assertOpenFails(sealed + [0x78] + [UInt8](repeating: 0x80, count: 10) + [0x00], .malformed)
    }

    func testDecoderAcceptsRepeatedFieldsLastWinsAndNonMinimalVarints() throws {
        let sealed = try cipher.seal(text("last"), fromNode: node, nonce: nonce)
        // A leading wrong version is overridden by the later correct one.
        XCTAssertEqual(try cipher.open(Data([0x08, 0x02]) + sealed, fromNode: node).body, text("last"))
        // And the reverse is rejected: the last value wins.
        assertOpenFails(sealed + Data([0x08, 0x02]), .unsupportedVersion)
        // Non-minimal varint for version 1 (0x81 0x00) is legal on input.
        var rest = sealed
        rest.removeFirst(2)
        XCTAssertEqual(try cipher.open(Data([0x08, 0x81, 0x00]) + rest, fromNode: node).body, text("last"))
    }

    func testBodyDecoderToleratesUnknownFieldsAndOrder() throws {
        let n = [UInt8](nonce)
        // text body with fields reversed plus an unknown field.
        let pt = RawWire.lenField(2, Array("tolerant".utf8)) + RawWire.varintField(9, 3) + RawWire.varintField(1, 77)
        let env = try envelopeFor(plaintext: pt, key: key, type: 1, fromNode: node, nonce: n)
        XCTAssertEqual(try cipher.open(env, fromNode: node).body, text("tolerant", at: 77))
        // Absent sent_at_ms is 0, which is valid.
        let env0 = try envelopeFor(plaintext: RawWire.lenField(2, Array("z".utf8)), key: key, type: 1, fromNode: node, nonce: n)
        XCTAssertEqual(try cipher.open(env0, fromNode: node).body, text("z", at: 0))
    }

    // MARK: validate() directly

    func testValidateAcceptsBoundaries() throws {
        try EnvelopeBody.text(TextMessage(sentAtMs: 0, text: "a")).validate()
        try EnvelopeBody.text(TextMessage(sentAtMs: (1 << 42) - 1, text: String(repeating: "a", count: 160))).validate()
        try EnvelopeBody.receipts(ReceiptBatch(sentAtMs: 1, receipts: [Receipt()])).validate()
        try EnvelopeBody.rosterAnnounce(RosterAnnounce(sentAtMs: 1, uid: "u", displayName: "n", nodeNum: 1)).validate()
        try EnvelopeBody.event(EventMessage(sentAtMs: 0, kind: .sharingPaused)).validate()
        try EnvelopeBody.event(EventMessage(sentAtMs: (1 << 42) - 1, kind: .going, ref: String(repeating: "r", count: 96), etaMin: 1440)).validate()
    }

    func testBodyCodableRoundTrip() throws {
        let bodies: [EnvelopeBody] = [
            text("c"),
            .receipts(ReceiptBatch(sentAtMs: 1, receipts: [Receipt(fromNode: 2, msgId: .max)])),
            .rosterAnnounce(RosterAnnounce(sentAtMs: 1, uid: "u", displayName: "n", nodeNum: 4)),
            .event(EventMessage(sentAtMs: 1, kind: .message, ref: "p", code: 2)),
        ]
        for b in bodies {
            let data = try JSONEncoder().encode(OpenedEnvelope(msgId: .max, body: b))
            XCTAssertEqual(try JSONDecoder().decode(OpenedEnvelope.self, from: data), OpenedEnvelope(msgId: .max, body: b))
        }
    }

    // MARK: replies and reads (Draft 8)

    private func refEntry(_ number: UInt64, from: UInt32, id: UInt64) -> [UInt8] {
        var inner: [UInt8] = []
        if from != 0 { inner += [0x0d] + RawWire.le32(from) }
        if id != 0 { inner += [0x11] + RawWire.le64(id) }
        return RawWire.lenField(number, inner)
    }

    func testReplyTextBodyIsByteExactAndZeroFieldsAreOmitted() throws {
        let full = TextMessage(sentAtMs: 5, text: "hi", replyTo: Receipt(fromNode: 0xAABB_CCDD, msgId: 0x0102_0304_0506_0708))
        let expected = RawWire.varintField(1, 5) + RawWire.lenField(2, Array("hi".utf8))
            + refEntry(3, from: 0xAABB_CCDD, id: 0x0102_0304_0506_0708)
        XCTAssertEqual([UInt8](try CrewCipher.serialize(.text(full))), expected)
        XCTAssertEqual(Array(expected.suffix(16).prefix(2)), [0x1a, 0x0e], "tag 1a, 14 bytes of content")

        // A zero field is omitted inside the reference; a fully zero one is the empty entry `1a 00`.
        let partial = TextMessage(sentAtMs: 5, text: "hi", replyTo: Receipt(fromNode: 0, msgId: 9))
        let partialBytes = [UInt8](try CrewCipher.serialize(.text(partial)))
        XCTAssertEqual(Array(partialBytes.suffix(11)), [0x1a, 0x09, 0x11] + RawWire.le64(9))
        let zero = TextMessage(sentAtMs: 5, text: "hi", replyTo: Receipt())
        XCTAssertEqual(Array([UInt8](try CrewCipher.serialize(.text(zero))).suffix(2)), [0x1a, 0x00])
        // Absent is not a reply: no field 3 at all, and the bytes are those of Draft 7.
        let plain = TextMessage(sentAtMs: 5, text: "hi")
        XCTAssertEqual([UInt8](try CrewCipher.serialize(.text(plain))), RawWire.varintField(1, 5) + RawWire.lenField(2, Array("hi".utf8)))
    }

    func testReceiptsBodyPutsEveryReceiptBeforeEveryRead() throws {
        let a = Receipt(fromNode: 1, msgId: 10), b = Receipt(fromNode: 2, msgId: 20), c = Receipt(fromNode: 3, msgId: 30)
        let both = ReceiptBatch(sentAtMs: 5, receipts: [a, b], reads: [c, a])
        let expected = RawWire.varintField(1, 5) + refEntry(2, from: 1, id: 10) + refEntry(2, from: 2, id: 20)
            + refEntry(3, from: 3, id: 30) + refEntry(3, from: 1, id: 10)
        XCTAssertEqual([UInt8](try CrewCipher.serialize(.receipts(both))), expected)
        // Reads only (a valid body): no `12` entry at all.
        let readsOnly = ReceiptBatch(sentAtMs: 5, reads: [c])
        XCTAssertEqual([UInt8](try CrewCipher.serialize(.receipts(readsOnly))), RawWire.varintField(1, 5) + refEntry(3, from: 3, id: 30))
        // Receipts only: byte-identical to Draft 7.
        let old = ReceiptBatch(sentAtMs: 5, receipts: [a, b])
        XCTAssertEqual([UInt8](try CrewCipher.serialize(.receipts(old))), RawWire.varintField(1, 5) + refEntry(2, from: 1, id: 10) + refEntry(2, from: 2, id: 20))
    }

    func testRepliesAndReadsRoundTripThroughSealAndOpen() throws {
        let a = Receipt(fromNode: 1, msgId: 10), b = Receipt(fromNode: 2, msgId: 20)
        let bodies: [EnvelopeBody] = [
            .text(TextMessage(sentAtMs: 9, text: "re", replyTo: a)),
            .text(TextMessage(sentAtMs: 9, text: "re zero", replyTo: Receipt())),
            .text(TextMessage(sentAtMs: 9, text: "no reply")),
            .receipts(ReceiptBatch(sentAtMs: 9, receipts: [a], reads: [b])),
            .receipts(ReceiptBatch(sentAtMs: 9, reads: [a, b, a])),
            .receipts(ReceiptBatch(sentAtMs: 9, receipts: [a], reads: [a])),
        ]
        for body in bodies {
            let opened = try cipher.open(try cipher.seal(body, fromNode: node, nonce: nonce), fromNode: node)
            XCTAssertEqual(opened.body, body)
        }
        // Open tells an absent reply_to from an all-zero one.
        guard case .text(let zero) = bodies[1], case .text(let none) = bodies[2] else { return XCTFail() }
        XCTAssertEqual(zero.replyTo, Receipt())
        XCTAssertNil(none.replyTo)
    }

    func testReplyAndReadsLimitsOnValidateAndSeal() throws {
        let ref = Receipt(fromNode: 1, msgId: 2)
        func reply(_ n: Int, _ r: Receipt? = ref) -> EnvelopeBody {
            .text(TextMessage(sentAtMs: 1, text: String(repeating: "a", count: n), replyTo: r))
        }
        XCTAssertEqual(CrewCipher.maxReplyTextBytes, 144)
        for ok in [reply(1), reply(144), reply(144, Receipt()), .text(TextMessage(sentAtMs: 1, text: String(repeating: "a", count: 160)))] {
            XCTAssertNoThrow(try ok.validate())
        }
        // The cap follows the presence of reply_to, not the size of the reference.
        for bad in [reply(0), reply(145), reply(145, Receipt()), reply(160), reply(161, nil)] {
            XCTAssertThrowsError(try bad.validate()) { XCTAssertEqual($0 as? EnvelopeError, .invalidBody) }
            XCTAssertThrowsError(try cipher.seal(bad, fromNode: node, nonce: nonce)) { XCTAssertEqual($0 as? EnvelopeError, .invalidBody) }
        }
        // 1 to 10 entries in total across both lists.
        func batch(_ r: Int, _ w: Int) -> EnvelopeBody {
            .receipts(ReceiptBatch(sentAtMs: 1, receipts: Array(repeating: ref, count: r), reads: Array(repeating: ref, count: w)))
        }
        for (r, w) in [(10, 0), (0, 10), (5, 5), (1, 9), (0, 1), (9, 1)] { XCTAssertNoThrow(try batch(r, w).validate(), "\(r)+\(w)") }
        for (r, w) in [(0, 0), (6, 5), (0, 11), (11, 0), (10, 1), (1, 10)] {
            XCTAssertThrowsError(try batch(r, w).validate(), "\(r)+\(w)") { XCTAssertEqual($0 as? EnvelopeError, .invalidBody) }
        }
    }

    func testOpenAppliesTheReplyAndReadsLimitsToAuthenticBodies() throws {
        let n = [UInt8](nonce)
        let long = RawWire.lenField(2, [UInt8](repeating: 0x61, count: 145)) + refEntry(3, from: 1, id: 2)
        XCTAssertThrowsError(try cipher.open(try envelopeFor(plaintext: long, key: key, type: 1, fromNode: node, nonce: n), fromNode: node)) {
            XCTAssertEqual($0 as? EnvelopeError, .invalidBody)
        }
        // The same 145 bytes without a reply_to are fine.
        let plain = RawWire.lenField(2, [UInt8](repeating: 0x61, count: 145))
        XCTAssertNoThrow(try cipher.open(try envelopeFor(plaintext: plain, key: key, type: 1, fromNode: node, nonce: n), fromNode: node))
        let eleven = (0..<6).flatMap { _ in refEntry(2, from: 1, id: 2) } + (0..<5).flatMap { _ in refEntry(3, from: 1, id: 2) }
        XCTAssertThrowsError(try cipher.open(try envelopeFor(plaintext: eleven, key: key, type: 2, fromNode: node, nonce: n), fromNode: node)) {
            XCTAssertEqual($0 as? EnvelopeError, .invalidBody)
        }
    }

    func testTextAndReceiptModelsDecodeJSONWrittenBeforeRepliesAndReads() throws {
        let oldText = Data(#"{"sentAtMs":5,"text":"hi"}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(TextMessage.self, from: oldText), TextMessage(sentAtMs: 5, text: "hi"))
        let withReply = TextMessage(sentAtMs: 5, text: "hi", replyTo: Receipt())
        XCTAssertEqual(try JSONDecoder().decode(TextMessage.self, from: JSONEncoder().encode(withReply)), withReply)

        // A batch written before `reads` existed has no such key: `reads` is empty.
        let oldBatch = Data(#"{"sentAtMs":5,"receipts":[{"fromNode":1,"msgId":2}]}"#.utf8)
        let batch = try JSONDecoder().decode(ReceiptBatch.self, from: oldBatch)
        XCTAssertEqual(batch, ReceiptBatch(sentAtMs: 5, receipts: [Receipt(fromNode: 1, msgId: 2)], reads: []))
        let oldBody = Data(#"{"receipts":{"_0":{"sentAtMs":5,"receipts":[{"fromNode":1,"msgId":2}]}}}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(EnvelopeBody.self, from: oldBody), .receipts(batch))
        // With reads it still round-trips.
        let both = ReceiptBatch(sentAtMs: 5, receipts: [Receipt(fromNode: 1, msgId: 2)], reads: [Receipt(fromNode: 1, msgId: 2)])
        XCTAssertEqual(try JSONDecoder().decode(ReceiptBatch.self, from: JSONEncoder().encode(both)), both)
    }
}
