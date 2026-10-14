import CryptoKit
import XCTest
@testable import MeshKit

/// Any JSON value, decoded with `JSONDecoder` and handed to the accessors as the
/// Foundation types `JSONSerialization` would give (`NSNumber`, `[String: Any]`...).
enum VectorJSON: Decodable {
    case bool(Bool), int(Int64), double(Double), string(String), array([VectorJSON])
    case object([String: VectorJSON]), null

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Int64.self) { self = .int(v) }
        else if let v = try? c.decode(Double.self) { self = .double(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode([VectorJSON].self) { self = .array(v) }
        else { self = .object(try c.decode([String: VectorJSON].self)) }
    }

    var foundation: Any {
        switch self {
        case .bool(let v): return NSNumber(value: v)
        case .int(let v): return NSNumber(value: v)
        case .double(let v): return NSNumber(value: v)
        case .string(let v): return v
        case .array(let v): return v.map(\.foundation)
        case .object(let v): return v.mapValues(\.foundation)
        case .null: return NSNull()
        }
    }
}

/// Checks the shared JSON vectors exactly as spec section 10 describes. A
/// missing file skips; anything else that is off (unparsable, wrong shape,
/// mismatch) fails hard.
final class VectorTests: XCTestCase {
    struct VectorError: Error, CustomStringConvertible {
        let description: String
        init(_ d: String) { description = d }
    }

    /// A `seal_errors` body the Swift model cannot hold (an event `kind` of 0 or 9): spec 10 lets a
    /// checker with a closed enum count its own refusal to construct the body as `invalidBody`.
    struct UnconstructibleBody: Error {
        let kind: Int64
    }

    // MARK: file loading

    /// `MESHKIT_VECTOR_DIR` overrides the default `<package root>/spec/vectors`.
    static var vectorDirectory: URL {
        if let override = ProcessInfo.processInfo.environment["MESHKIT_VECTOR_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        // .../Tests/MeshKitTests/Crew/VectorTests.swift -> package root
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { url.deleteLastPathComponent() }
        return url.appendingPathComponent("spec/vectors", isDirectory: true)
    }

    func load(_ name: String) throws -> [String: Any] {
        let url = Self.vectorDirectory.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("vectors not generated yet")
        }
        let data = try Data(contentsOf: url)
        // Not JSONSerialization: it drops a U+FEFF at the start of a string value.
        let json = try JSONDecoder().decode(VectorJSON.self, from: data).foundation
        guard let obj = json as? [String: Any] else { throw VectorError("\(name): top level is not an object") }
        guard (obj["format"] as? NSNumber)?.intValue == 1 else { throw VectorError("\(name): format != 1") }
        return obj
    }

    // MARK: field accessors (strict)

    static func array(_ o: [String: Any], _ k: String) throws -> [[String: Any]] {
        guard let a = o[k] as? [[String: Any]] else { throw VectorError("missing or bad array '\(k)'") }
        return a
    }

    static func str(_ o: [String: Any], _ k: String) throws -> String {
        guard let s = o[k] as? String else { throw VectorError("missing or bad string '\(k)' in \(o)") }
        return s
    }

    static func int(_ o: [String: Any], _ k: String) throws -> Int64 {
        guard let n = o[k] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else {
            throw VectorError("missing or bad integer '\(k)' in \(o)")
        }
        guard n.doubleValue == Double(n.int64Value) else { throw VectorError("non-integer '\(k)'") }
        return n.int64Value
    }

    static func u32(_ o: [String: Any], _ k: String) throws -> UInt32 {
        let v = try int(o, k)
        guard v >= 0, v <= Int64(UInt32.max) else { throw VectorError("'\(k)' out of uint32 range: \(v)") }
        return UInt32(v)
    }

    /// Lowercase hex only, even length.
    static func hex(_ o: [String: Any], _ k: String) throws -> Data {
        try hexData(try str(o, k), field: k)
    }

    static func hexData(_ s: String, field: String) throws -> Data {
        guard s.count % 2 == 0, s.utf8.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }) else {
            throw VectorError("field '\(field)' is not lowercase hex: \(s)")
        }
        return TestHex.data(s)
    }

    /// `key_id`: exactly 8 lowercase hex digits.
    static func keyIdString(_ o: [String: Any], _ k: String) throws -> String {
        let s = try str(o, k)
        guard s.count == 8, (try? hexData(s, field: k)) != nil else { throw VectorError("'\(k)' must be 8 lowercase hex digits: \(s)") }
        return s
    }

    /// 64-bit ids are 16-digit lowercase hex strings (JSON numbers cannot hold them).
    static func msgId(_ o: [String: Any], _ k: String) throws -> UInt64 {
        let s = try str(o, k)
        guard s.count == 16, (try? hexData(s, field: k)) != nil, let v = UInt64(s, radix: 16) else {
            throw VectorError("'\(k)' must be 16 lowercase hex digits: \(s)")
        }
        return v
    }

    static func crewKey(_ o: [String: Any], _ k: String = "crew_key") throws -> CrewKey {
        do {
            return try CrewKey(bytes: try hex(o, k))
        } catch let e as VectorError {
            throw e
        } catch {
            throw VectorError("'\(k)' is not a 32-byte key")
        }
    }

    // MARK: bodies

    static func parseBody(type: String, _ b: [String: Any]) throws -> EnvelopeBody {
        let sentAt = try int(b, "sent_at_ms")
        switch type {
        case "text":
            // An absent "reply_to" is not a reply; a present one (zeros included) is.
            var reply: Receipt?
            if let r = b["reply_to"] {
                guard let o = r as? [String: Any] else { throw VectorError("reply_to is not an object") }
                reply = Receipt(fromNode: try u32(o, "from_node"), msgId: try msgId(o, "msg_id"))
            }
            return .text(TextMessage(sentAtMs: sentAt, text: try str(b, "text"), replyTo: reply))
        case "receipts":
            func entries(_ key: String) throws -> [Receipt] {
                try array(b, key).map { Receipt(fromNode: try u32($0, "from_node"), msgId: try msgId($0, "msg_id")) }
            }
            // "receipts" is always present; "reads" only when the case has read entries (or "[]").
            let reads = b["reads"] == nil ? [] : try entries("reads")
            return .receipts(ReceiptBatch(sentAtMs: sentAt, receipts: try entries("receipts"), reads: reads))
        case "roster_announce":
            return .rosterAnnounce(RosterAnnounce(
                sentAtMs: sentAt, uid: try str(b, "uid"), displayName: try str(b, "display_name"),
                nodeNum: try u32(b, "node_num")))
        case "event":
            // `kind` is always present, 0 to 2^32 - 1; an absent key, "" and 0 mean the same absent field.
            let kindValue = try int(b, "kind")
            guard kindValue >= 0, kindValue <= Int64(UInt32.max) else { throw VectorError("'kind' out of uint32 range: \(kindValue)") }
            guard let kind = EventKind(rawValue: UInt32(kindValue)) else { throw UnconstructibleBody(kind: kindValue) }
            let ref = b["ref"] == nil ? nil : try str(b, "ref")
            let code = b["code"] == nil ? nil : try u32(b, "code")
            let eta = b["eta_min"] == nil ? nil : try u32(b, "eta_min")
            return .event(EventMessage(
                sentAtMs: sentAt, kind: kind, ref: ref.flatMap { $0.isEmpty ? nil : $0 },
                code: code.flatMap { $0 == 0 ? nil : $0 }, etaMin: eta.flatMap { $0 == 0 ? nil : $0 }))
        default:
            throw VectorError("unknown type '\(type)'")
        }
    }

    static func typeName(_ body: EnvelopeBody) -> String {
        switch body {
        case .text: return "text"
        case .receipts: return "receipts"
        case .rosterAnnounce: return "roster_announce"
        case .event: return "event"
        }
    }

    // MARK: coverage guard (so an empty or truncated vector file cannot pass vacuously)

    private func requireAtLeast(_ minimum: Int, _ cases: [[String: Any]], _ group: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertGreaterThanOrEqual(cases.count, minimum, "\(group): only \(cases.count) cases, expected >= \(minimum)", file: file, line: line)
        print("VECTORS \(group): checked \(cases.count) cases")
    }

    // MARK: crew_key.json

    func testCrewKeyVectors() throws {
        let file = try load("crew_key.json")
        let cases = try Self.array(file, "cases")
        requireAtLeast(11, cases, "crew_key")
        for c in cases {
            let name = try Self.str(c, "name")
            let key = try Self.crewKey(c)
            XCTAssertEqual(String(format: "%08x", key.keyId), try Self.keyIdString(c, "key_id"), name)
            let psk = try Self.hex(c, "channel_psk")
            let envelopeKey = try Self.hex(c, "envelope_key")
            XCTAssertEqual(psk.count, 32, "\(name): channel_psk length")
            XCTAssertEqual(key.channelPSK, psk, "\(name): channel_psk")
            XCTAssertEqual(key.envelopeKey, envelopeKey, "\(name): envelope_key")
            XCTAssertEqual(key.channelName, try Self.str(c, "channel_name"), name)
            // Spec 10: the three keys are pairwise different, checked on the vector's own values.
            let crewKeyBytes = try Self.hex(c, "crew_key")
            XCTAssertNotEqual(psk, envelopeKey, "\(name): channel_psk == envelope_key")
            XCTAssertNotEqual(psk, crewKeyBytes, "\(name): channel_psk == crew_key")
            XCTAssertNotEqual(envelopeKey, crewKeyBytes, "\(name): envelope_key == crew_key")
        }
    }

    // MARK: envelope.json

    func testEnvelopeVectors() throws {
        let file = try load("envelope.json")
        let sealOpen = try Self.array(file, "seal_open")
        let openOk = try Self.array(file, "open_ok")
        let openErrors = try Self.array(file, "open_errors")
        let sealErrors = try Self.array(file, "seal_errors")
        requireAtLeast(68, sealOpen, "envelope.seal_open")
        requireAtLeast(90, openOk, "envelope.open_ok")
        requireAtLeast(238, openErrors, "envelope.open_errors")
        requireAtLeast(69, sealErrors, "envelope.seal_errors")
        for c in sealOpen { try checkSealOpen(c) }
        for c in openOk { try checkOpenOk(c) }
        for c in openErrors { try checkOpenError(c) }
        for c in sealErrors { try checkSealError(c) }
    }

    /// Open enforces no size limit (spec 3.2 rule 12): envelopes at, around and past
    /// every send ceiling are in `open_ok`, and `checkOpenOk` must have accepted them.
    func testOpenOkCoversEnvelopesAboveTheSendLimits() throws {
        let openOk = try Self.array(try load("envelope.json"), "open_ok")
        let sizes = Set(try openOk.map { try Self.hex($0, "envelope").count })
        for size in [214, 219, 220, 231, 232, 233, 234, 244] {
            XCTAssertTrue(sizes.contains(size), "open_ok has no \(size)-byte envelope")
        }
    }

    /// Decoder tolerance: non-canonical but valid input must open to exactly this result.
    private func checkOpenOk(_ c: [String: Any]) throws {
        let name = try Self.str(c, "name")
        let cipher = CrewCipher(crewKey: try Self.crewKey(c))
        let type = try Self.str(c, "type")
        guard let bodyJSON = c["body"] as? [String: Any] else { throw VectorError("\(name): body is not an object") }
        let expected = try Self.parseBody(type: type, bodyJSON)
        let opened = try cipher.open(try Self.hex(c, "envelope"), fromNode: try Self.u32(c, "from_node"))
        XCTAssertEqual(Self.typeName(opened.body), type, "\(name): type")
        XCTAssertEqual(opened.msgId, try Self.msgId(c, "msg_id"), "\(name): msg_id")
        XCTAssertEqual(opened.body, expected, "\(name): body")
        XCTAssertEqual(try CrewCipher.serialize(opened.body), try CrewCipher.serialize(expected), "\(name): body bytes")
    }

    private func checkSealOpen(_ c: [String: Any]) throws {
        let name = try Self.str(c, "name")
        let key = try Self.crewKey(c)
        let cipher = CrewCipher(crewKey: key)
        let from = try Self.u32(c, "from_node")
        let nonce = try Self.hex(c, "nonce")
        let type = try Self.str(c, "type")
        guard let bodyJSON = c["body"] as? [String: Any] else { throw VectorError("\(name): body is not an object") }
        let body = try Self.parseBody(type: type, bodyJSON)
        let expectedEnvelope = try Self.hex(c, "envelope")

        // (1) seal with the given nonce and compare every intermediate byte for byte.
        let sealed = try cipher.seal(body, fromNode: from, nonce: nonce)
        XCTAssertEqual(TestHex.string(try CrewCipher.serialize(body)), try Self.str(c, "body_plaintext"), "\(name): body_plaintext")
        let aad = CrewCipher.aad(type: CrewCipher.payloadType(of: body), keyId: key.keyId, fromNode: from)
        XCTAssertEqual(TestHex.string(aad), try Self.str(c, "aad"), "\(name): aad")
        XCTAssertEqual(TestHex.string(sealed), try Self.str(c, "envelope"), "\(name): envelope")

        // Vector ciphertext must also equal plain AES-GCM over the vector's own plaintext and aad.
        let expectedCt = try Self.hex(c, "ciphertext")
        let box = try AES.GCM.seal(
            try Self.hex(c, "body_plaintext"), using: SymmetricKey(data: key.envelopeKey),
            nonce: try AES.GCM.Nonce(data: nonce), authenticating: try Self.hex(c, "aad"))
        XCTAssertEqual(Data(box.ciphertext + box.tag), expectedCt, "\(name): ciphertext")
        XCTAssertTrue(sealed.range(of: expectedCt) != nil, "\(name): envelope embeds the ciphertext")

        // (2) open the vector envelope and compare type, msg_id and body.
        let opened = try cipher.open(expectedEnvelope, fromNode: from)
        XCTAssertEqual(Self.typeName(opened.body), type, "\(name): type")
        XCTAssertEqual(opened.msgId, try Self.msgId(c, "msg_id"), "\(name): msg_id")
        XCTAssertEqual(opened.body, body, "\(name): body")
        XCTAssertEqual(try CrewCipher.serialize(opened.body), try CrewCipher.serialize(body), "\(name): body bytes")

        // (3) length bookkeeping.
        XCTAssertEqual(Int(try Self.int(c, "envelope_length")), expectedEnvelope.count, "\(name): envelope_length")
        XCTAssertLessThanOrEqual(expectedEnvelope.count, 212, "\(name): <= 212 (spec 6.2)")
    }

    private func checkOpenError(_ c: [String: Any]) throws {
        let name = try Self.str(c, "name")
        let cipher = CrewCipher(crewKey: try Self.crewKey(c))
        let expected = try Self.str(c, "expect_error")
        do {
            _ = try cipher.open(try Self.hex(c, "envelope"), fromNode: try Self.u32(c, "from_node"))
            XCTFail("\(name): open succeeded, expected \(expected)")
        } catch let e as EnvelopeError {
            XCTAssertEqual(e.rawValue, expected, name)
        }
    }

    private func checkSealError(_ c: [String: Any]) throws {
        let name = try Self.str(c, "name")
        let cipher = CrewCipher(crewKey: try Self.crewKey(c))
        let expected = try Self.str(c, "expect_error")
        guard let bodyJSON = c["body"] as? [String: Any] else { throw VectorError("\(name): body is not an object") }
        let body: EnvelopeBody
        do {
            body = try Self.parseBody(type: try Self.str(c, "type"), bodyJSON)
        } catch let u as UnconstructibleBody {
            // The closed `EventKind` refuses such a body before Seal could: that refusal is invalidBody (spec 10).
            XCTAssertEqual(EnvelopeError.invalidBody.rawValue, expected, "\(name): kind \(u.kind) is unconstructible")
            return
        }
        do {
            _ = try cipher.seal(body, fromNode: try Self.u32(c, "from_node"), nonce: try Self.hex(c, "nonce"))
            XCTFail("\(name): seal succeeded, expected \(expected)")
        } catch let e as EnvelopeError {
            XCTAssertEqual(e.rawValue, expected, name)
        }
    }

    // MARK: qr.json

    func testQRVectors() throws {
        let file = try load("qr.json")
        let encode = try Self.array(file, "encode")
        let decodeOk = try Self.array(file, "decode_ok")
        let decodeErrors = try Self.array(file, "decode_errors")
        requireAtLeast(17, encode, "qr.encode")
        requireAtLeast(38, decodeOk, "qr.decode_ok")
        requireAtLeast(97, decodeErrors, "qr.decode_errors")
        for c in encode {
            let name = try Self.str(c, "name")
            let invite = CrewInvite(crewKey: try Self.crewKey(c), crewName: try Self.str(c, "crew_name"))
            XCTAssertEqual(try invite.encoded(), try Self.str(c, "qr"), name)
        }
        for c in decodeOk {
            let name = try Self.str(c, "name")
            let invite = try CrewInvite(parsing: try Self.str(c, "qr"))
            XCTAssertEqual(invite.crewKey, try Self.crewKey(c), name)
            XCTAssertEqual(String(format: "%08x", invite.crewKey.keyId), try Self.keyIdString(c, "key_id"), name)
            XCTAssertEqual(Array(invite.crewName.utf8), Array(try Self.str(c, "crew_name").utf8), name)
        }
        for c in decodeErrors {
            let name = try Self.str(c, "name")
            let expected = try Self.str(c, "expect_error")
            do {
                _ = try CrewInvite(parsing: try Self.str(c, "qr"))
                XCTFail("\(name): decode succeeded, expected \(expected)")
            } catch let e as CrewInviteError {
                XCTAssertEqual(e.rawValue, expected, name)
            }
        }
    }

    // MARK: replay.json

    func testReplayVectors() throws {
        let file = try load("replay.json")
        XCTAssertEqual(try Self.int(file, "max_age_ms"), ReplayWindow.maxAgeMs)
        XCTAssertEqual(try Self.int(file, "max_future_ms"), ReplayWindow.maxFutureMs)
        let scenarios = try Self.array(file, "scenarios")
        requireAtLeast(19, scenarios, "replay.scenarios")
        for scenario in scenarios {
            let name = try Self.str(scenario, "name")
            var window = ReplayWindow(capacity: Int(try Self.int(scenario, "capacity")))
            for (i, step) in try Self.array(scenario, "steps").enumerated() {
                let verdict = window.check(
                    fromNode: try Self.u32(step, "from_node"),
                    msgId: try Self.msgId(step, "msg_id"),
                    sentAtMs: try Self.int(step, "sent_at_ms"),
                    nowMs: try Self.int(step, "now_ms"))
                XCTAssertEqual(verdict.rawValue, try Self.str(step, "expect"), "\(name) step \(i)")
                XCTAssertEqual(window.count, Int(try Self.int(step, "expect_size")), "\(name) step \(i) size")
            }
        }
    }
}
