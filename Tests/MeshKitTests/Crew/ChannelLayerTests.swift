import XCTest
@testable import MeshKit

/// Loads a Draft 10 vector file like `VectorTests.load` (missing file skips).
enum ChannelVectors {
    static func load(_ name: String) throws -> [String: Any] {
        let url = VectorTests.vectorDirectory.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: url.path) else { throw XCTSkip("vectors not generated yet") }
        // Not JSONSerialization: it drops a U+FEFF at the start of a string value.
        let json = try JSONDecoder().decode(VectorJSON.self, from: Data(contentsOf: url)).foundation
        guard let obj = json as? [String: Any], (obj["format"] as? NSNumber)?.intValue == 1 else {
            throw VectorTests.VectorError("\(name): not a format 1 object")
        }
        return obj
    }

    static func bool(_ o: [String: Any], _ k: String) throws -> Bool {
        guard let n = o[k] as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else {
            throw VectorTests.VectorError("missing or bad bool '\(k)'")
        }
        return n.boolValue
    }
}

/// Spec section 15.1 to 15.3: `channel.json` hash, key_hash, cipher and data,
/// and checklist properties P2 to P9.
final class ChannelLayerTests: XCTestCase {
    private typealias V = VectorTests

    /// Obviously fake test PSK.
    private let psk = Data(repeating: 0x5C, count: 32)

    // MARK: vectors

    func testHashVectors() throws {
        let cases = try V.array(try ChannelVectors.load("channel.json"), "hash")
        XCTAssertFalse(cases.isEmpty)
        for c in cases {
            let name = try V.str(c, "name")
            let got = ChannelLayer.channelHash(name: Data(try V.str(c, "channel_name").utf8), psk: try V.hex(c, "psk"))
            XCTAssertEqual(Int64(got), try V.int(c, "hash"), name)
        }
    }

    func testKeyHashVectors() throws {
        let cases = try V.array(try ChannelVectors.load("channel.json"), "key_hash")
        XCTAssertFalse(cases.isEmpty)
        for c in cases {
            let name = try V.str(c, "name")
            let key = try V.crewKey(c, "key")
            XCTAssertEqual(String(format: "%08x", key.keyId), try V.keyIdString(c, "key_id"), name)
            XCTAssertEqual(key.channelName, try V.str(c, "channel_name"), name)
            XCTAssertEqual(Int64(ChannelLayer.channelHash(of: key)), try V.int(c, "hash"), name)
            XCTAssertEqual(Int64(ChannelKey(owner: "x", key: key).channelHash), try V.int(c, "hash"), name)
        }
    }

    func testCipherVectors() throws {
        let cases = try V.array(try ChannelVectors.load("channel.json"), "cipher")
        XCTAssertFalse(cases.isEmpty)
        for c in cases {
            let name = try V.str(c, "name")
            let key = try V.hex(c, "psk")
            let id = try V.u32(c, "packet_id"), from = try V.u32(c, "from_node")
            let plain = try V.hex(c, "plaintext"), cipher = try V.hex(c, "ciphertext")
            XCTAssertEqual(try ChannelLayer.crypt(plain, psk: key, packetId: id, from: from), cipher, name)
            XCTAssertEqual(try ChannelLayer.crypt(cipher, psk: key, packetId: id, from: from), plain, name)
        }
    }

    func testDataVectors() throws {
        let cases = try V.array(try ChannelVectors.load("channel.json"), "data")
        XCTAssertFalse(cases.isEmpty)
        for c in cases {
            let name = try V.str(c, "name")
            let got = ChannelLayer.validData(try V.hex(c, "plaintext"))
            guard try ChannelVectors.bool(c, "valid") else {
                XCTAssertNil(got, name)
                XCTAssertNil(c["portnum"], name)
                continue
            }
            guard let got else { XCTFail("\(name): expected valid"); continue }
            let portnum: UInt64
            if let s = c["portnum"] as? String {
                guard s.count == 16, let v = UInt64(s, radix: 16), v >= 1 << 53 else {
                    throw V.VectorError("\(name): bad hex portnum \(s)")
                }
                portnum = v
            } else {
                let v = try V.int(c, "portnum")
                guard v >= 0, v < 1 << 53 else { throw V.VectorError("\(name): integer portnum out of range") }
                portnum = UInt64(v)
            }
            XCTAssertEqual(got.portnum, portnum, name)
            XCTAssertEqual(got.payload, try V.hex(c, "payload"), name)
        }
    }

    // MARK: P2, P3 channel hash

    func testHashIsPlainXorOfAnyByteStrings() {
        XCTAssertEqual(ChannelLayer.channelHash(name: Data(), psk: Data()), 0)
        // No preset name for an empty name, no expansion of a 1-byte PSK.
        XCTAssertEqual(ChannelLayer.channelHash(name: Data(), psk: Data([0x01])), 0x01)
        XCTAssertEqual(ChannelLayer.channelHash(name: Data([0x0F, 0xF0]), psk: Data([0xAA, 0x55, 0x01])), 0xFF ^ 0xFF ^ 0x01)
    }

    func testKeyHashUsesZeroPaddedNameAndChannelPSK() throws {
        let key = try CrewKey(bytes: Data(repeating: 0x11, count: 32))
        let expected = ChannelLayer.channelHash(name: Data(CrewKey.channelName(keyId: key.keyId).utf8), psk: key.channelPSK)
        XCTAssertEqual(key.channelName.utf8.count, 10)
        XCTAssertEqual(ChannelLayer.channelHash(of: key), expected)
    }

    // MARK: P4 to P6 cipher

    func testCryptRoundTripsAndKeepsLengthUpTo239Bytes() throws {
        for n in 0...239 {
            let plain = Data((0..<n).map { UInt8(truncatingIfNeeded: $0 &* 37 &+ 5) })
            let enc = try ChannelLayer.crypt(plain, psk: psk, packetId: 0xDEADBEEF, from: 0x01020304)
            XCTAssertEqual(enc.count, n)
            XCTAssertEqual(try ChannelLayer.crypt(enc, psk: psk, packetId: 0xDEADBEEF, from: 0x01020304), plain)
            if n >= 16 { XCTAssertNotEqual(enc, plain) }
        }
    }

    func testCryptRefusesANonAES256Key() {
        for len in [0, 1, 16, 24, 31, 33] {
            XCTAssertThrowsError(try ChannelLayer.crypt(Data([1]), psk: Data(count: len), packetId: 1, from: 1)) {
                XCTAssertEqual($0 as? ChannelLayer.CipherError, .badKeyLength)
            }
        }
    }

    func testCounterBlockLayoutHasNoSignExtension() {
        let block = ChannelLayer.counterBlock(packetId: 0x8000_0001, from: 0xFFFE_FDFC)
        XCTAssertEqual(block, [0x01, 0x00, 0x00, 0x80, 0, 0, 0, 0, 0xFC, 0xFD, 0xFE, 0xFF, 0, 0, 0, 0])
    }

    func testIdOrFromChangesWholeKeystream() throws {
        let zeros = Data(count: 64)
        let base = try ChannelLayer.crypt(zeros, psk: psk, packetId: 7, from: 9)
        for other in [
            try ChannelLayer.crypt(zeros, psk: psk, packetId: 8, from: 9),
            try ChannelLayer.crypt(zeros, psk: psk, packetId: 7, from: 10),
            try ChannelLayer.crypt(zeros, psk: psk, packetId: 9, from: 7),
        ] {
            for block in 0..<4 {
                let r = (block * 16)..<(block * 16 + 16)
                XCTAssertNotEqual(base[r], other[r], "block \(block)")
            }
        }
        // Each 16-byte block of the keystream differs (the counter increments).
        XCTAssertEqual(Set((0..<4).map { base[($0 * 16)..<($0 * 16 + 16)] }).count, 4)
    }

    func testFlippedCiphertextByteFlipsOnlyThatPlaintextByte() throws {
        let plain = Data((0..<40).map { UInt8($0) })
        var enc = try ChannelLayer.crypt(plain, psk: psk, packetId: 3, from: 4)
        enc[20] ^= 0x5A
        let dec = try ChannelLayer.crypt(enc, psk: psk, packetId: 3, from: 4)
        for i in 0..<40 { XCTAssertEqual(dec[i], i == 20 ? plain[i] ^ 0x5A : plain[i], "byte \(i)") }
    }

    // MARK: P7 to P9 valid Data

    func testPortnumRules() {
        XCTAssertNil(ChannelLayer.validData(Data()))
        XCTAssertNil(ChannelLayer.validData(Data([0x12, 0x01, 0x41])), "portnum absent")
        XCTAssertNil(ChannelLayer.validData(Data([0x08, 0x00])), "portnum 0")
        XCTAssertNil(ChannelLayer.validData(Data([0x08, 0x01, 0x08, 0x00])), "last occurrence 0")
        XCTAssertEqual(ChannelLayer.validData(Data([0x08, 0x00, 0x08, 0x80, 0x02]))?.portnum, 256)
        // 2^32 + 256: not PRIVATE_APP even though its low 32 bits are 256.
        let wide = ChannelLayer.validData(Data([0x08, 0x80, 0x82, 0x80, 0x80, 0x10]))
        XCTAssertEqual(wide?.portnum, (1 << 32) + 256)
        XCTAssertEqual(wide?.isPrivateApp, false)
        XCTAssertEqual(ChannelLayer.validData(Data([0x08, 0x80, 0x02]))?.isPrivateApp, true)
    }

    func testKnownFieldWithWrongWireTypeIsInvalidAndUnknownFieldsAreSkipped() {
        let expected: [UInt8: UInt8] = [1: 0, 2: 2, 3: 0, 4: 5, 5: 5, 6: 5, 7: 5, 8: 5, 9: 0]
        let valueFor: [UInt8: [UInt8]] = [0: [0x01], 1: [UInt8](repeating: 0xEE, count: 8), 2: [0x02, 0xC3, 0x28], 5: [0xEE, 0xEE, 0xEE, 0xEE]]
        let portnum: [UInt8] = [0x08, 0x01]
        for field: UInt8 in 1...9 {
            for wt: UInt8 in [0, 1, 2, 5] {
                let fieldBytes = [field << 3 | wt] + valueFor[wt]!
                let valid = ChannelLayer.validData(Data(portnum + fieldBytes + portnum))
                if wt == expected[field] {
                    XCTAssertNotNil(valid, "field \(field) wire type \(wt)")
                } else {
                    XCTAssertNil(valid, "field \(field) wire type \(wt)")
                }
            }
        }
        // Unknown fields of each legal wire type, holding anything (invalid UTF-8 included).
        for wt: UInt8 in [0, 1, 2, 5] {
            XCTAssertEqual(ChannelLayer.validData(Data(portnum + [10 << 3 | wt] + valueFor[wt]!))?.portnum, 1, "unknown wire type \(wt)")
        }
    }

    func testEnvelopeReaderRulesApply() {
        let portnum: [UInt8] = [0x08, 0x01]
        let bad: [(String, [UInt8])] = [
            ("varint 10th byte 0x02", [0x08] + [UInt8](repeating: 0xFF, count: 9) + [0x02]),
            ("group start", portnum + [0x53]),
            ("wire type 6", portnum + [0x56]),
            ("field number 0", [0x00, 0x01] + portnum),
            ("truncated length", portnum + [0x12, 0x05, 0x00]),
            ("length 2^63", portnum + [0x12, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x01]),
            ("truncated fixed32", portnum + [0x25, 0x00]),
        ]
        for (name, bytes) in bad { XCTAssertNil(ChannelLayer.validData(Data(bytes)), name) }
        // Non-minimal varints are fine; the payload's last occurrence wins.
        let ok = ChannelLayer.validData(Data([0x88, 0x00, 0x81, 0x00, 0x12, 0x01, 0x41, 0x12, 0x01, 0x42]))
        XCTAssertEqual(ok, ChannelData(portnum: 1, payload: Data([0x42])))
    }
}
