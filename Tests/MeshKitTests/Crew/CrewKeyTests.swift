import CryptoKit
import XCTest
@testable import MeshKit

// MARK: - Helpers shared by the Crew tests (this is the only place to put them)

enum TestHex {
    static func data(_ hex: String) -> Data {
        precondition(hex.count % 2 == 0, "odd hex length")
        var out = Data()
        var idx = hex.startIndex
        while idx < hex.endIndex {
            let next = hex.index(idx, offsetBy: 2)
            out.append(UInt8(hex[idx..<next], radix: 16)!)
            idx = next
        }
        return out
    }

    static func string(_ d: some Sequence<UInt8>) -> String {
        d.map { String(format: "%02x", $0) }.joined()
    }
}

/// Small deterministic PRNG so property tests are reproducible.
struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// RFC 5869 written out with plain HMAC, independent of `HKDF<SHA256>`.
enum RefHKDF {
    static func derive(ikm: Data, salt: Data, info: Data, count: Int) -> Data {
        let realSalt = salt.isEmpty ? Data(repeating: 0, count: 32) : salt
        let prk = Data(HMAC<SHA256>.authenticationCode(for: ikm, using: SymmetricKey(data: realSalt)))
        var okm = Data()
        var t = Data()
        var counter: UInt8 = 1
        while okm.count < count {
            var input = t
            input.append(info)
            input.append(counter)
            t = Data(HMAC<SHA256>.authenticationCode(for: input, using: SymmetricKey(data: prk)))
            okm.append(t)
            counter += 1
        }
        return okm.prefix(count)
    }
}

/// Bytes 00 01 02 ... 1f: a recognisable fixed crew key for tests.
let testKeyBytes = Data((0..<32).map { UInt8($0) })

func testCrewKey(_ fill: UInt8? = nil) -> CrewKey {
    try! CrewKey(bytes: fill.map { Data(repeating: $0, count: 32) } ?? testKeyBytes)
}

// MARK: - Tests

final class CrewKeyTests: XCTestCase {
    func testDerivationIsDeterministicAndMatchesIndependentHKDF() {
        let key = testCrewKey()
        XCTAssertEqual(key.envelopeKey, testCrewKey().envelopeKey)
        XCTAssertEqual(key.keyId, testCrewKey().keyId)

        let env = RefHKDF.derive(ikm: testKeyBytes, salt: Data(), info: Data("festy-mesh/v1/envelope-key".utf8), count: 32)
        XCTAssertEqual(key.envelopeKey, env)
        XCTAssertEqual(key.envelopeKey.count, 32)
        XCTAssertNotEqual(key.envelopeKey, key.rawBytes, "envelope key must not be the crew key")
        XCTAssertEqual(key.rawBytes, testKeyBytes)
    }

    /// Known answers for key 00..1f, computed outside Swift (Python stdlib HMAC and
    /// `openssl kdf ... HKDF` agree), so a shared mistake in both Swift HKDFs shows.
    func testDerivationsMatchExternalKnownAnswers() {
        let key = testCrewKey()
        XCTAssertEqual(TestHex.string(key.channelPSK), "cb902a2b658ddaf6ee0521c80230213ca910ebd6d96ce9c7a6121eb77ee00b09")
        XCTAssertEqual(TestHex.string(key.envelopeKey), "2cfe0e28bdcdbd2d5c1403cba50bd9f7a67fede57d01c5dfefab1e61cf774e9b")
        XCTAssertEqual(key.keyId, 0x4feb_ea63)
    }

    /// Spec 2 and 12: the node only ever gets `channelPSK`, which must not be, or
    /// reveal, the crew key or the envelope key.
    func testChannelPSKIsSeparateFromCrewKeyAndEnvelopeKey() {
        let key = testCrewKey()
        let psk = key.channelPSK
        XCTAssertEqual(psk.count, 32, "32 bytes selects AES-256 in the firmware")
        XCTAssertEqual(psk, testCrewKey().channelPSK, "deterministic")
        XCTAssertNotEqual(psk, key.rawBytes)
        XCTAssertNotEqual(psk, key.envelopeKey)

        // CryptoKit's HKDF called directly, not through `CrewKey.hkdfSHA256`.
        let direct = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: testKeyBytes),
            info: Data("festy-mesh/v1/channel-psk".utf8),
            outputByteCount: 32
        ).withUnsafeBytes { Data($0) }
        XCTAssertEqual(psk, direct)
        XCTAssertEqual(psk, RefHKDF.derive(ikm: testKeyBytes, salt: Data(), info: Data("festy-mesh/v1/channel-psk".utf8), count: 32))

        for fill: UInt8 in [0x00, 0x11, 0xFF] {
            let k = testCrewKey(fill)
            XCTAssertNotEqual(k.channelPSK, k.rawBytes)
            XCTAssertNotEqual(k.channelPSK, k.envelopeKey)
            XCTAssertNotEqual(k.channelPSK, key.channelPSK)
        }
    }

    func testKeyIdIsBigEndianReadingOfFourHkdfBytes() {
        let key = testCrewKey()
        let b = RefHKDF.derive(ikm: testKeyBytes, salt: Data(), info: Data("festy-mesh/v1/key-id".utf8), count: 4)
        XCTAssertEqual(b.count, 4)
        let be = UInt32(b[0]) << 24 | UInt32(b[1]) << 16 | UInt32(b[2]) << 8 | UInt32(b[3])
        let le = UInt32(b[3]) << 24 | UInt32(b[2]) << 16 | UInt32(b[1]) << 8 | UInt32(b[0])
        XCTAssertEqual(key.keyId, be)
        XCTAssertNotEqual(be, le, "pick a key whose BE and LE readings differ, or this test proves nothing")
    }

    func testDifferentKeysGiveDifferentDerivations() {
        let a = testCrewKey(0x11), b = testCrewKey(0x12)
        XCTAssertNotEqual(a.envelopeKey, b.envelopeKey)
        XCTAssertNotEqual(a.keyId, b.keyId)
    }

    func testChannelNameFormat() {
        XCTAssertEqual(CrewKey.channelName(keyId: 0xa1b2_c3d4), "fma1b2c3d4")
        XCTAssertEqual(CrewKey.channelName(keyId: 0), "fm00000000")
        XCTAssertEqual(CrewKey.channelName(keyId: 1), "fm00000001")
        XCTAssertEqual(CrewKey.channelName(keyId: .max), "fmffffffff")

        let key = testCrewKey()
        let name = key.channelName
        XCTAssertEqual(name.count, 10)
        XCTAssertLessThanOrEqual(name.utf8.count, 11)
        XCTAssertTrue(name.hasPrefix("fm"))
        let hex = name.dropFirst(2)
        XCTAssertEqual(hex.count, 8)
        XCTAssertTrue(hex.allSatisfy { "0123456789abcdef".contains($0) }, "lowercase hex only")
        XCTAssertEqual(UInt32(hex, radix: 16), key.keyId)
    }

    func testKeyLengthValidation() throws {
        for n in [0, 1, 16, 31, 33, 64] {
            XCTAssertThrowsError(try CrewKey(bytes: Data(repeating: 7, count: n)), "length \(n)") {
                XCTAssertEqual($0 as? CrewKeyError, .badLength)
            }
        }
        XCTAssertNoThrow(try CrewKey(bytes: Data(repeating: 7, count: 32)))
    }

    func testSliceInputIsRebased() throws {
        let big = Data(repeating: 0xEE, count: 4) + testKeyBytes
        let key = try CrewKey(bytes: big.dropFirst(4))
        XCTAssertEqual(key, testCrewKey())
        XCTAssertEqual(key.keyId, testCrewKey().keyId)
    }

    func testGenerateGivesDistinct32ByteKeys() {
        let a = CrewKey.generate(), b = CrewKey.generate()
        XCTAssertEqual(a.rawBytes.count, 32)
        XCTAssertNotEqual(a, b)
    }

    func testDescriptionIsRedacted() {
        let key = testCrewKey()
        let b64 = testKeyBytes.base64EncodedString()
        for text in ["\(key)", String(describing: key), String(reflecting: key), key.description, key.debugDescription] {
            XCTAssertFalse(text.contains(TestHex.string(testKeyBytes)))
            XCTAssertFalse(text.contains(b64))
            XCTAssertFalse(text.contains("0102030405"))
            XCTAssertTrue(text.contains("redacted"))
        }
    }

    /// `dump` and `Mirror` bypass `description`: they must not reach the bytes either.
    func testReflectionIsRedacted() {
        let key = testCrewKey()
        let decimals = testKeyBytes.prefix(6).map { "\($0)" }.joined(separator: "\n")
        var texts: [String] = []
        for subject in [key, CrewInvite(crewKey: key, crewName: "crew"), CrewCipher(crewKey: key)] as [Any] {
            var s = ""
            dump(subject, to: &s)
            texts.append(s)
            texts.append(String(describing: Mirror(reflecting: subject).children.map { "\($0.label ?? ""): \($0.value)" }))
        }
        XCTAssertTrue(Mirror(reflecting: key).children.isEmpty)
        let envelopeKey = key.envelopeKey
        for text in texts {
            XCTAssertFalse(text.contains(TestHex.string(envelopeKey)), text)
            XCTAssertFalse(text.contains(TestHex.string(key.channelPSK)), text)
            XCTAssertFalse(text.contains("\(envelopeKey[0])\n") && text.contains("\(envelopeKey[1])\n"), text)
            XCTAssertFalse(text.contains(TestHex.string(testKeyBytes)), text)
            XCTAssertFalse(text.contains(testKeyBytes.base64EncodedString()), text)
            XCTAssertFalse(text.contains("- 1\n") && text.contains("- 2\n") && text.contains("- 3\n"), text)
            XCTAssertFalse(text.replacingOccurrences(of: "  ", with: "").contains(decimals), text)
        }
    }

    /// RFC 5869 Appendix A.3: SHA-256, empty salt, empty info. Runs through the
    /// same helper the production derivations use.
    func testHkdfRfc5869TestCase3() {
        let ikm = Data(repeating: 0x0b, count: 22)
        let okm = CrewKey.hkdfSHA256(ikm: ikm, salt: Data(), info: Data(), count: 42)
        XCTAssertEqual(
            TestHex.string(okm),
            "8da4e775a563c18f715f802a063c5a31b8a11f5c5ee1879ec3454e5f3c738d2d9d201395faa4b61a96c8")
        // The by-hand HKDF used elsewhere in these tests agrees with the RFC too.
        XCTAssertEqual(RefHKDF.derive(ikm: ikm, salt: Data(), info: Data(), count: 42), okm)
    }

    /// RFC 5869 A.1 exercises salt and info, guarding the helper's parameter order.
    func testHkdfRfc5869TestCase1() {
        let ikm = Data(repeating: 0x0b, count: 22)
        let salt = TestHex.data("000102030405060708090a0b0c")
        let info = TestHex.data("f0f1f2f3f4f5f6f7f8f9")
        let okm = CrewKey.hkdfSHA256(ikm: ikm, salt: salt, info: info, count: 42)
        XCTAssertEqual(
            TestHex.string(okm),
            "3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865")
    }
}
