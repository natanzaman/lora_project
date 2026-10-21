import XCTest
@testable import MeshKit

/// Friend invite (spec section 8.1): `person.json` and properties P34 to P37 of the D1 checklist.
final class FriendInviteTests: XCTestCase {
    let key = testCrewKey()

    // Independent building blocks: Foundation base64 and CharacterSet percent-encoding, plus the by-hand HKDF.
    var keyIdHex: String {
        TestHex.string(RefHKDF.derive(ikm: testKeyBytes, salt: Data(), info: Data("festy-mesh/v1/key-id".utf8), count: 4))
    }
    var keyB64URL: String {
        testKeyBytes.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
    static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    func invite(v: String = "1", id: String? = nil, k: String? = nil, u: String = "uid-a", n: String = "Ann") -> String {
        "festymesh://friend?v=\(v)&id=\(id ?? keyIdHex)&k=\(k ?? keyB64URL)&u=\(u)&n=\(n)"
    }

    private func assertDecodeFails(
        _ s: String, _ expected: FriendInviteError, file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertThrowsError(try FriendInvite(parsing: s), s, file: file, line: line) {
            XCTAssertEqual($0 as? FriendInviteError, expected, s, file: file, line: line)
        }
    }

    // MARK: person.json

    private func loadVectors(_ name: String) throws -> [String: Any] {
        let url = VectorTests.vectorDirectory.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: url.path) else { throw XCTSkip("vectors not generated yet") }
        // Not JSONSerialization: it drops a U+FEFF at the start of a string value.
        let json = try JSONDecoder().decode(VectorJSON.self, from: Data(contentsOf: url)).foundation
        guard let obj = json as? [String: Any], (obj["format"] as? NSNumber)?.intValue == 1 else {
            throw VectorTests.VectorError("\(name): not a format 1 object")
        }
        return obj
    }

    func testPersonVectors() throws {
        let file = try loadVectors("person.json")
        let encode = try VectorTests.array(file, "encode")
        let decodeOk = try VectorTests.array(file, "decode_ok")
        let decodeErrors = try VectorTests.array(file, "decode_errors")
        XCTAssertGreaterThanOrEqual(encode.count, 14)
        XCTAssertGreaterThanOrEqual(decodeOk.count, 37)
        XCTAssertGreaterThanOrEqual(decodeErrors.count, 76)
        for c in encode {
            let name = try VectorTests.str(c, "name")
            let fi = FriendInvite(
                personalKey: try CrewKey(bytes: try VectorTests.hex(c, "key")),
                uid: try VectorTests.str(c, "uid"),
                displayName: try VectorTests.str(c, "display_name")
            )
            let expected = try VectorTests.str(c, "invite")
            XCTAssertEqual(try fi.encoded(), expected, name)
            // P35 on every vector input.
            XCTAssertEqual(try FriendInvite(parsing: expected), fi, name)
        }
        for c in decodeOk {
            let name = try VectorTests.str(c, "name")
            let fi = try FriendInvite(parsing: try VectorTests.str(c, "invite"))
            XCTAssertEqual(fi.personalKey, try CrewKey(bytes: try VectorTests.hex(c, "key")), name)
            XCTAssertEqual(String(format: "%08x", fi.personalKey.keyId), try VectorTests.keyIdString(c, "key_id"), name)
            XCTAssertEqual(Array(fi.uid.utf8), Array(try VectorTests.str(c, "uid").utf8), name)
            XCTAssertEqual(Array(fi.displayName.utf8), Array(try VectorTests.str(c, "display_name").utf8), name)
        }
        for c in decodeErrors {
            let name = try VectorTests.str(c, "name")
            let expected = try VectorTests.str(c, "expect_error")
            do {
                _ = try FriendInvite(parsing: try VectorTests.str(c, "invite"))
                XCTFail("\(name): decode succeeded, expected \(expected)")
            } catch let e as FriendInviteError {
                XCTAssertEqual(e.rawValue, expected, name)
            }
        }
    }

    /// P37 on the vectors: every valid invite of one kind is `badScheme` to the other decoder.
    func testEachDecoderAnswersTheOtherVectorsWithBadScheme() throws {
        let person = try loadVectors("person.json")
        for c in try VectorTests.array(person, "decode_ok") {
            let s = try VectorTests.str(c, "invite")
            XCTAssertThrowsError(try CrewInvite(parsing: s), s) { XCTAssertEqual($0 as? CrewInviteError, .badScheme) }
        }
        let qr = try loadVectors("qr.json")
        for c in try VectorTests.array(qr, "decode_ok") {
            assertDecodeFails(try VectorTests.str(c, "qr"), .badScheme)
        }
    }

    // MARK: P34 encode

    func testExactEncodedString() throws {
        let uid = "a b+c/é%"
        let name = "Ann & Bo"
        let encUid = uid.addingPercentEncoding(withAllowedCharacters: Self.unreserved)!
        let encName = name.addingPercentEncoding(withAllowedCharacters: Self.unreserved)!
        XCTAssertEqual(encUid, "a%20b%2Bc%2F%C3%A9%25")
        let expected = "festymesh://friend?v=1&id=\(keyIdHex)&k=\(keyB64URL)&u=\(encUid)&n=\(encName)"
        XCTAssertEqual(try FriendInvite(personalKey: key, uid: uid, displayName: name).encoded(), expected)
    }

    func testEncodeRefusesBadNameBeforeBadUid() {
        func encodeError(uid: String, name: String) -> FriendInviteError? {
            do {
                _ = try FriendInvite(personalKey: key, uid: uid, displayName: name).encoded()
                return nil
            } catch { return error as? FriendInviteError }
        }
        XCTAssertEqual(encodeError(uid: "", name: ""), .badName)
        XCTAssertEqual(encodeError(uid: "ok", name: String(repeating: "x", count: 33)), .badName)
        XCTAssertEqual(encodeError(uid: "", name: "Ann"), .badUid)
        XCTAssertEqual(encodeError(uid: String(repeating: "x", count: 65), name: "Ann"), .badUid)
        XCTAssertEqual(encodeError(uid: String(repeating: "\u{E9}", count: 33), name: "Ann"), .badUid)  // 66 bytes
        XCTAssertEqual(encodeError(uid: "a\tb", name: "Ann"), .badUid)
        XCTAssertEqual(encodeError(uid: "a\u{7F}", name: "Ann"), .badUid)
        XCTAssertNil(encodeError(uid: String(repeating: "x", count: 64), name: String(repeating: "y", count: 32)))
        XCTAssertNil(encodeError(uid: "a\u{85}b", name: "Ann"), "C1 controls are allowed")
    }

    // MARK: P35 round trip

    func testRoundTrips() throws {
        let uids = ["u", "uid-alice", "a b+c=d&e/f?g#h%", "Caf\u{E9}", "Cafe\u{301}", "\u{1F389}", " ",
                    String(repeating: "x", count: 64), String(repeating: "\u{E9}", count: 32), "100%+1", "\u{FEFF}lead"]
        let names = ["n", "Ann", "caf\u{E9} \u{2615}", String(repeating: "\u{1F600}", count: 8), "  edges  "]
        for uid in uids {
            for name in names {
                let fi = FriendInvite(personalKey: key, uid: uid, displayName: name)
                let text = try fi.encoded()
                XCTAssertTrue(text.allSatisfy(\.isASCII), text)
                let back = try FriendInvite(parsing: text)
                XCTAssertEqual(back.personalKey, key)
                XCTAssertEqual(back.personalKey.keyId, key.keyId)
                XCTAssertEqual(Array(back.uid.utf8), Array(uid.utf8), uid)
                XCTAssertEqual(Array(back.displayName.utf8), Array(name.utf8), name)
                XCTAssertEqual(try back.encoded(), text, "re-encoding is stable")
            }
        }
        for _ in 0..<50 {
            let fi = FriendInvite(personalKey: .generate(), uid: "rnd", displayName: "Rnd")
            XCTAssertEqual(try FriendInvite(parsing: try fi.encoded()), fi)
        }
    }

    /// Uids are compared as UTF-8 bytes: NFC and NFD spellings are different invites.
    func testEqualityIsByteWise() {
        let nfc = FriendInvite(personalKey: key, uid: "Caf\u{E9}", displayName: "n")
        let nfd = FriendInvite(personalKey: key, uid: "Cafe\u{301}", displayName: "n")
        XCTAssertEqual("Caf\u{E9}", "Cafe\u{301}", "Swift's String == is canonical")
        XCTAssertNotEqual(nfc, nfd)
        XCTAssertNotEqual(
            FriendInvite(personalKey: key, uid: "u", displayName: "Caf\u{E9}"),
            FriendInvite(personalKey: key, uid: "u", displayName: "Cafe\u{301}")
        )
    }

    // MARK: P36 check order

    func testCheckOrder() {
        // badScheme beats a fragment.
        assertDecodeFails("festymesh://friends?v=1#x", .badScheme)
        // A fragment beats a missing field.
        assertDecodeFails("festymesh://friend?v=1#", .malformed)
        // The split beats a missing field and a bad version.
        assertDecodeFails("festymesh://friend?v=2&oops", .malformed)
        assertDecodeFails(invite() + "&u=other", .malformed)
        // Each of v, id, k, u, n is required.
        let full: [(String, String)] = [("v", "1"), ("id", keyIdHex), ("k", keyB64URL), ("u", "uid-a"), ("n", "Ann")]
        for skip in 0..<full.count {
            let q = full.enumerated().filter { $0.offset != skip }.map { "\($0.element.0)=\($0.element.1)" }
            assertDecodeFails("festymesh://friend?" + q.joined(separator: "&"), .missingField)
        }
        // missingField beats a bad version; the version beats a bad key.
        assertDecodeFails("festymesh://friend?v=2&id=\(keyIdHex)&k=\(keyB64URL)&n=Ann", .missingField)
        assertDecodeFails(invite(v: "2", k: "bad"), .unsupportedVersion)
        // The key beats the id, the id beats the name, the name beats the uid.
        assertDecodeFails(invite(id: "zz", k: "short", u: "", n: ""), .badKey)
        assertDecodeFails(invite(id: "zz", u: "", n: ""), .malformed)
        assertDecodeFails(invite(id: "00000000", u: "", n: ""), keyIdHex == "00000000" ? .badName : .keyIdMismatch)
        assertDecodeFails(invite(u: "", n: ""), .badName)
        assertDecodeFails(invite(u: "%zz", n: "%zz"), .badName)
        assertDecodeFails(invite(u: "%zz"), .badUid)
        assertDecodeFails(invite(u: ""), .badUid)
        assertDecodeFails(invite(u: String(repeating: "x", count: 65)), .badUid)
        XCTAssertNoThrow(try FriendInvite(parsing: invite(u: String(repeating: "x", count: 64))))
        // Parameters in any order; `u` is percent-decoded with `+` literal.
        let reordered = "festymesh://friend?n=Ann&u=a+b%20c&k=\(keyB64URL)&id=\(keyIdHex.uppercased())&v=1&extra=z"
        XCTAssertEqual(try FriendInvite(parsing: reordered).uid, "a+b c")
    }

    // MARK: P37 schemes

    func testEachDecoderAnswersTheOtherWithBadScheme() throws {
        let friend = try FriendInvite(personalKey: key, uid: "uid-a", displayName: "Ann").encoded()
        let crew = try CrewInvite(crewKey: key, crewName: "Ann").encoded()
        XCTAssertThrowsError(try CrewInvite(parsing: friend)) { XCTAssertEqual($0 as? CrewInviteError, .badScheme) }
        assertDecodeFails(crew, .badScheme)
        // A crew URI carrying a `u` is still a crew URI.
        assertDecodeFails(crew + "&u=uid-a", .badScheme)
        XCTAssertNoThrow(try CrewInvite(parsing: crew + "&u=uid-a"), "u is an unknown parameter to the crew decoder")
    }

    // MARK: Redaction

    func testKeyNeverInDescriptions() throws {
        let fi = FriendInvite(personalKey: key, uid: "uid-a", displayName: "Ann")
        var dumped = ""
        dump(fi, to: &dumped)
        for s in [String(describing: fi), String(reflecting: fi), dumped] {
            XCTAssertFalse(s.contains(keyB64URL), s)
            XCTAssertFalse(s.contains(TestHex.string(testKeyBytes)), s)
        }
    }
}
