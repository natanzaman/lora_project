import XCTest
@testable import MeshKit

final class CrewInviteTests: XCTestCase {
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

    func qr(v: String = "1", id: String? = nil, k: String? = nil, n: String = "Crew") -> String {
        "festymesh://join?v=\(v)&id=\(id ?? keyIdHex)&k=\(k ?? keyB64URL)&n=\(n)"
    }

    private func assertDecodeFails(
        _ s: String, _ expected: CrewInviteError, file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertThrowsError(try CrewInvite(parsing: s), s, file: file, line: line) {
            XCTAssertEqual($0 as? CrewInviteError, expected, s, file: file, line: line)
        }
    }

    // MARK: encode

    func testExactEncodedString() throws {
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        let name = "Fest Crew +100%"
        let encodedName = name.addingPercentEncoding(withAllowedCharacters: unreserved)!
        XCTAssertEqual(encodedName, "Fest%20Crew%20%2B100%25")
        let expected = "festymesh://join?v=1&id=\(keyIdHex)&k=\(keyB64URL)&n=\(encodedName)"
        XCTAssertEqual(try CrewInvite(crewKey: key, crewName: name).encoded(), expected)
        XCTAssertEqual(keyB64URL.count, 43)
        XCTAssertEqual(keyIdHex.count, 8)
    }

    func testPercentEncodingIsUppercaseHexAndEncodesEverythingReserved() throws {
        let s = try CrewInvite(crewKey: key, crewName: "a b+c/é~._-").encoded()
        XCTAssertTrue(s.hasSuffix("&n=a%20b%2Bc%2F%C3%A9~._-"), s)
    }

    func testRoundTrips() throws {
        let names = ["Crew", "a", "Fest Crew", "plus+and%percent and space", "caf\u{00E9} \u{2615}", "\u{1F600}\u{1F600}",
                     "Z\u{00FC}rich", "a=b&c=d?e#f", String(repeating: "x", count: 32),
                     String(repeating: "\u{1F600}", count: 8), "\u{3053}\u{3093}\u{306B}\u{3061}\u{306F}", "  edges  "]
        for name in names {
            let invite = CrewInvite(crewKey: key, crewName: name)
            let text = try invite.encoded()
            XCTAssertTrue(text.hasPrefix("festymesh://join?v=1&id="))
            XCTAssertFalse(text.contains("#"))
            let back = try CrewInvite(parsing: text)
            XCTAssertEqual(back.crewKey, key)
            XCTAssertEqual(Array(back.crewName.utf8), Array(name.utf8), name)
            XCTAssertEqual(try back.encoded(), text, "re-encoding is stable")
        }
    }

    func testRoundTripWithRandomKeys() throws {
        for _ in 0..<50 {
            let invite = CrewInvite(crewKey: .generate(), crewName: "Rnd")
            XCTAssertEqual(try CrewInvite(parsing: try invite.encoded()), invite)
        }
    }

    func testEncodeRejectsBadNames() {
        let bad = ["", String(repeating: "x", count: 33), String(repeating: "\u{1F600}", count: 9), "a\nb", "tab\t", "nul\u{0}", "del\u{7F}", "\u{1F}"]
        for name in bad {
            XCTAssertThrowsError(try CrewInvite(crewKey: key, crewName: name).encoded(), name) {
                XCTAssertEqual($0 as? CrewInviteError, .badName)
            }
        }
        // C1 controls (U+0080..U+009F) are not forbidden by the spec.
        XCTAssertNoThrow(try CrewInvite(crewKey: key, crewName: "a\u{85}b").encoded())
    }

    // MARK: decode errors, one per spec row

    func testBadScheme() {
        let good = qr()
        assertDecodeFails("", .badScheme)
        assertDecodeFails(" " + good, .badScheme)
        assertDecodeFails(good.replacingOccurrences(of: "festymesh", with: "FestyMesh"), .badScheme)
        assertDecodeFails(good.replacingOccurrences(of: "festymesh://", with: "https://"), .badScheme)
        assertDecodeFails(good.replacingOccurrences(of: "join?", with: "join/?"), .badScheme)
        assertDecodeFails(good.replacingOccurrences(of: "join?", with: "joinx?"), .badScheme)
        assertDecodeFails(good.replacingOccurrences(of: "join?", with: "join"), .badScheme)
        assertDecodeFails("festymesh://join", .badScheme)
        assertDecodeFails("festymesh:join?v=1", .badScheme)
        assertDecodeFails("festymesh://user@join?v=1", .badScheme)
        // A combining mark after the '?' must not be absorbed into the prefix by grapheme comparison.
        assertDecodeFails("festymesh://join?\u{0301}", .malformed)
    }

    func testFragmentIsMalformed() {
        assertDecodeFails(qr() + "#frag", .malformed)
        assertDecodeFails(qr() + "#", .malformed)
        assertDecodeFails(qr(n: "a#b"), .malformed)
        assertDecodeFails(qr(v: "2") + "#", .malformed)
    }

    func testStructuralMalformed() {
        let good = qr()
        assertDecodeFails("festymesh://join?", .malformed)  // one empty item
        assertDecodeFails(good + "&", .malformed)  // trailing empty item
        assertDecodeFails(good.replacingOccurrences(of: "&k=", with: "&&k="), .malformed)
        assertDecodeFails(good + "&flag", .malformed)  // no '='
        assertDecodeFails(good + "&=value", .malformed)  // empty name
        assertDecodeFails(good + "&v=1", .malformed)  // duplicate parameter
        assertDecodeFails(good + "&n=Other", .malformed)
        assertDecodeFails(good + "&extra=1&extra=2", .malformed)  // duplicates of ignored parameters count too
        assertDecodeFails("festymesh://join?v=1&id", .malformed)
        // Malformed is reported before a missing field.
        assertDecodeFails("festymesh://join?v=1&oops", .malformed)
    }

    func testMissingField() {
        let full: [(String, String)] = [("v", "1"), ("id", keyIdHex), ("k", keyB64URL), ("n", "Crew")]
        for skip in 0..<full.count {
            let q = full.enumerated().filter { $0.offset != skip }.map { "\($0.element.0)=\($0.element.1)" }.joined(separator: "&")
            assertDecodeFails("festymesh://join?" + q, .missingField)
        }
        assertDecodeFails("festymesh://join?x=1", .missingField)
        // Parameter names are case-sensitive.
        assertDecodeFails("festymesh://join?V=1&id=\(keyIdHex)&k=\(keyB64URL)&n=Crew", .missingField)
    }

    func testUnsupportedVersion() {
        for v in ["2", "0", "01", "1.0", "", "v1", " 1", "1 "] {
            assertDecodeFails(qr(v: v), .unsupportedVersion)
        }
        // Version is checked before the key.
        assertDecodeFails(qr(v: "2", k: "bad"), .unsupportedVersion)
    }

    func testBadKey() {
        assertDecodeFails(qr(k: ""), .badKey)
        assertDecodeFails(qr(k: String(keyB64URL.dropLast())), .badKey)  // 42 chars -> 31 bytes
        assertDecodeFails(qr(k: keyB64URL + "A"), .badKey)  // 44 chars without padding -> 33 bytes
        assertDecodeFails(qr(k: keyB64URL + "%3D"), .badKey)  // an escaped '=' reaches the key check
        assertDecodeFails(qr(k: String(repeating: "A", count: 44)), .badKey)
        assertDecodeFails(qr(k: String(repeating: "A", count: 42)), .badKey)
        assertDecodeFails(qr(k: String(repeating: "A", count: 41)), .badKey)  // 41 % 4 == 1
        assertDecodeFails(qr(k: "!" + keyB64URL.dropFirst()), .badKey)
        assertDecodeFails(qr(k: "\u{00E9}" + keyB64URL.dropFirst(2)), .badKey)
        // The key is checked before the id.
        assertDecodeFails(qr(id: "00000000", k: "short"), .badKey)
    }

    func testStandardAlphabetCharactersAreRejected() {
        // Use a key whose standard base64 contains '+' and '/' (0xfb, 0xff, ... groups).
        let raw = Data([0xfb, 0xff, 0xbe] + [UInt8](repeating: 0xfb, count: 29))
        let std = raw.base64EncodedString().replacingOccurrences(of: "=", with: "")
        XCTAssertTrue(std.contains("+") || std.contains("/"))
        let k = try! CrewKey(bytes: raw)
        let id = String(format: "%08x", k.keyId)
        assertDecodeFails(qr(id: id, k: std), .badKey)
        let url = std.replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        XCTAssertNoThrow(try CrewInvite(parsing: qr(id: id, k: url)))
        XCTAssertEqual(try CrewInvite(parsing: qr(id: id, k: url)).crewKey, k)
        // Mixed: only one of the two substituted.
        assertDecodeFails(qr(id: id, k: std.replacingOccurrences(of: "+", with: "-")), .badKey)
    }

    func testKeyIdChecks() throws {
        let upper = keyIdHex.uppercased()
        XCTAssertEqual(try CrewInvite(parsing: qr(id: upper)).crewKey, key, "uppercase hex id is accepted")
        let mixed = String(keyIdHex.prefix(4)) + String(keyIdHex.suffix(4)).uppercased()
        XCTAssertNoThrow(try CrewInvite(parsing: qr(id: mixed)))

        // Well-formed but wrong.
        var wrong = Array(keyIdHex)
        wrong[0] = wrong[0] == "0" ? "1" : "0"
        assertDecodeFails(qr(id: String(wrong)), .keyIdMismatch)
        assertDecodeFails(qr(id: "00000000"), .keyIdMismatch)
        assertDecodeFails(qr(id: "ffffffff"), .keyIdMismatch)

        // Not exactly 8 hex digits.
        assertDecodeFails(qr(id: String(keyIdHex.dropFirst())), .malformed)  // 7 digits
        assertDecodeFails(qr(id: keyIdHex + "0"), .malformed)  // 9 digits
        assertDecodeFails(qr(id: ""), .malformed)
        assertDecodeFails(qr(id: "zzzzzzzz"), .malformed)
        assertDecodeFails(qr(id: "0x" + keyIdHex.dropFirst(2)), .malformed)
        assertDecodeFails(qr(id: "+" + keyIdHex.dropFirst()), .malformed)
        assertDecodeFails(qr(id: "%61%62%63%64"), .malformed)  // ids are not percent-decoded
        // Mismatch is reported before a bad name.
        assertDecodeFails(qr(id: "00000000", n: ""), .keyIdMismatch)
    }

    func testNameDecoding() throws {
        func name(_ n: String) throws -> String { try CrewInvite(parsing: qr(n: n)).crewName }
        XCTAssertEqual(try name("a+b"), "a+b", "+ is a literal plus, never a space")
        XCTAssertEqual(try name("%2B"), "+")
        XCTAssertEqual(try name("%2b"), "+", "lowercase escapes are accepted")
        XCTAssertEqual(try name("a%20b"), "a b")
        XCTAssertEqual(try name("%C3%A9"), "\u{00E9}")
        XCTAssertEqual(try name("%c3%a9"), "\u{00E9}")
        XCTAssertEqual(try name("%25"), "%")
        XCTAssertEqual(try name("%F0%9F%98%80"), "\u{1F600}")
        XCTAssertEqual(try name(String(repeating: "x", count: 32)), String(repeating: "x", count: 32))
        XCTAssertEqual(try name("a%3Db%3dc"), "a=b=c", "an escaped '=' is fine in the name")
        XCTAssertEqual(try name("%41%42"), "AB", "unreserved characters may be escaped")
        XCTAssertEqual(try name("a b/c?d\u{00E9}"), "a b/c?d\u{00E9}", "raw space, '/', '?' and non-ASCII are accepted")
    }

    // MARK: strict split (spec 8): exactly one '=' per item

    func testRawEqualsInsideAnyValueIsMalformed() {
        let std = testKeyBytes.base64EncodedString()  // 44 chars ending in '=', standard alphabet
        XCTAssertEqual(std.count, 44)
        XCTAssertTrue(std.hasSuffix("="))
        assertDecodeFails(qr(k: std), .malformed)  // padded key: the split fails before the key check
        assertDecodeFails(qr(k: keyB64URL + "="), .malformed)
        assertDecodeFails(qr(n: "a=b"), .malformed)
        assertDecodeFails(qr(n: "a=b=c"), .malformed)
        assertDecodeFails(qr(n: "="), .malformed)
        assertDecodeFails(qr(v: "1="), .malformed)
        assertDecodeFails(qr(v: "=1"), .malformed)
        assertDecodeFails(qr(id: keyIdHex + "="), .malformed)
        assertDecodeFails(qr() + "&x=a=b", .malformed)  // ignored parameters too
        assertDecodeFails(qr() + "&x==", .malformed)
        assertDecodeFails(qr() + "&==", .malformed)
        // The split runs before the field checks, so it beats an unsupported version or a missing field.
        assertDecodeFails(qr(v: "2", k: std), .malformed)
        assertDecodeFails("festymesh://join?v=1&n=a=b", .malformed)
    }

    func testParameterNamesAreNeverPercentDecoded() throws {
        // `%76` is an unknown parameter named "%76", not `v`.
        assertDecodeFails("festymesh://join?%76=1&id=\(keyIdHex)&k=\(keyB64URL)&n=Crew", .missingField)
        assertDecodeFails("festymesh://join?v=1&id=\(keyIdHex)&k=\(keyB64URL)&%6E=Crew", .missingField)
        XCTAssertEqual(try CrewInvite(parsing: qr() + "&%76=2").crewName, "Crew", "unknown, so ignored")
        // So it is not a duplicate of `v` either, but it is a duplicate of itself.
        XCTAssertNoThrow(try CrewInvite(parsing: qr() + "&%76=1"))
        assertDecodeFails(qr() + "&%76=1&%76=1", .malformed)
        XCTAssertNoThrow(try CrewInvite(parsing: qr() + "&%76=1&%56=1"), "names are byte-exact, case included")
    }

    func testEncoderEscapesEqualsAndAmpersand() throws {
        let s = try CrewInvite(crewKey: key, crewName: "a=b&c").encoded()
        XCTAssertTrue(s.hasSuffix("&n=a%3Db%26c"), s)
        XCTAssertEqual(s.filter { $0 == "=" }.count, 4, "one '=' per parameter, none inside a value")
        XCTAssertEqual(try CrewInvite(parsing: s).crewName, "a=b&c")
    }

    func testBadName() {
        assertDecodeFails(qr(n: ""), .badName)
        assertDecodeFails(qr(n: String(repeating: "x", count: 33)), .badName)
        assertDecodeFails(qr(n: String(repeating: "%F0%9F%98%80", count: 9)), .badName)  // 36 bytes
        assertDecodeFails(qr(n: "%00"), .badName)
        assertDecodeFails(qr(n: "a%0Ab"), .badName)
        assertDecodeFails(qr(n: "%1F"), .badName)
        assertDecodeFails(qr(n: "%7F"), .badName)
        assertDecodeFails(qr(n: "%7f"), .badName)
        assertDecodeFails(qr(n: "a%zzb"), .badName)
        assertDecodeFails(qr(n: "%"), .badName)
        assertDecodeFails(qr(n: "%4"), .badName)
        assertDecodeFails(qr(n: "abc%4"), .badName)
        assertDecodeFails(qr(n: "%G1"), .badName)
        assertDecodeFails(qr(n: "%FF"), .badName)  // invalid UTF-8
        assertDecodeFails(qr(n: "%C3"), .badName)  // truncated sequence
        assertDecodeFails(qr(n: "%C0%80"), .badName)  // overlong
        assertDecodeFails(qr(n: "%ED%A0%80"), .badName)  // surrogate
    }

    func testUnknownExtraParametersAreIgnored() throws {
        let s = qr() + "&utm=whatever&x=%zz&y="
        XCTAssertEqual(try CrewInvite(parsing: s).crewKey, key)
        let front = "festymesh://join?zzz=1&v=1&id=\(keyIdHex)&k=\(keyB64URL)&n=Crew"
        XCTAssertEqual(try CrewInvite(parsing: front).crewName, "Crew")
        // Parameter order is free on input.
        let shuffled = "festymesh://join?n=Crew&k=\(keyB64URL)&id=\(keyIdHex)&v=1"
        XCTAssertEqual(try CrewInvite(parsing: shuffled).crewName, "Crew")
    }

    func testNoWhitespaceTrimming() throws {
        // A trailing space belongs to the name; nothing is trimmed.
        XCTAssertEqual(try CrewInvite(parsing: qr() + " ").crewName, "Crew ")
        assertDecodeFails(qr(id: keyIdHex + " "), .malformed)
        assertDecodeFails(qr(k: keyB64URL + " "), .badKey)
        XCTAssertEqual(try CrewInvite(parsing: qr(n: " ")).crewName, " ", "a whitespace-only name is still a name")
    }

    func testErrorRawValuesAreTheSpecStrings() {
        let all: [CrewInviteError] = [.badScheme, .malformed, .missingField, .unsupportedVersion, .badKey, .keyIdMismatch, .badName]
        XCTAssertEqual(all.map(\.rawValue),
                       ["badScheme", "malformed", "missingField", "unsupportedVersion", "badKey", "keyIdMismatch", "badName"])
    }

    /// The replacement for Codable: the invite string is what gets stored.
    func testEncodedStringIsTheStorageFormat() throws {
        let invite = CrewInvite(crewKey: key, crewName: "Crew \u{2615}")
        XCTAssertEqual(try CrewInvite(parsing: try invite.encoded()), invite)
    }
}
