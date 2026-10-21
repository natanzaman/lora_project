import XCTest
@testable import MeshKit

/// Spec 16.2 to 16.4 steps 1 and 2, and 15.4 cases a to c / 16.3: `audience.json`
/// (`audience_gate`, `open_as` under every key order, `attribute`), and checklist
/// properties P14, P16 (pure part), P18 to P20 and P45.
final class AudienceTests: XCTestCase {
    private typealias V = VectorTests

    /// Obviously fake test keys.
    private let friendKey = try! CrewKey(bytes: Data(repeating: 0xF1, count: 32))
    private let otherFriendKey = try! CrewKey(bytes: Data(repeating: 0xF2, count: 32))
    private let ownKey = try! CrewKey(bytes: Data(repeating: 0x0E, count: 32))
    private let crewKey = try! CrewKey(bytes: Data(repeating: 0xC1, count: 32))
    private let t: Int64 = 1_800_000_000_000
    private let friendNode: UInt32 = 1_000_001

    private static func permutations<T>(_ a: [T]) -> [[T]] {
        guard a.count > 1 else { return [a] }
        return a.indices.flatMap { i -> [[T]] in
            var rest = a
            let head = rest.remove(at: i)
            return permutations(rest).map { [head] + $0 }
        }
    }

    private static func roleKind(_ s: String) throws -> KeyRole.Kind {
        guard let k = KeyRole.Kind(rawValue: s) else { throw V.VectorError("bad role \(s)") }
        return k
    }

    // MARK: audience_gate

    func testAudienceGateVectors() throws {
        let cases = try V.array(try ChannelVectors.load("audience.json"), "audience_gate")
        XCTAssertEqual(cases.count, 8)
        for c in cases {
            let name = try V.str(c, "name")
            let role = try Self.roleKind(try V.str(c, "role"))
            let type = try V.int(c, "type")
            let ok = Audience.allows(role, type: UInt64(type))
            XCTAssertEqual(ok ? "ok" : "wrongAudience", try V.str(c, "result"), name)
        }
    }

    /// P19: the full table, outside types included, and the sender's check before Seal.
    func testAudienceTableAndSenderCheck() throws {
        for type: UInt64 in [0, 5, 256, UInt64(UInt32.max) + 2, .max] {
            XCTAssertFalse(Audience.allows(.crew, type: type))
            XCTAssertFalse(Audience.allows(.personal, type: type))
        }
        let bodies: [(EnvelopeBody, crew: Bool, personal: Bool)] = [
            (.text(TextMessage(sentAtMs: t, text: "hi")), true, false),
            (.receipts(ReceiptBatch(sentAtMs: t, receipts: [Receipt(fromNode: 1, msgId: 2)])), true, false),
            (.rosterAnnounce(RosterAnnounce(sentAtMs: t, uid: "p", displayName: "P", nodeNum: friendNode)), false, true),
            (.event(EventMessage(sentAtMs: t, kind: .going, ref: "set-1")), true, true),
        ]
        for (body, crew, personal) in bodies {
            XCTAssertEqual(Audience.allows(.crew, body: body), crew)
            XCTAssertEqual(Audience.allows(.personal, body: body), personal)
            for (role, allowed) in [(KeyRole.Kind.crew, crew), (.personal, personal)] {
                if allowed {
                    XCTAssertNoThrow(try Audience.checkBeforeSeal(role, body: body))
                } else {
                    XCTAssertThrowsError(try Audience.checkBeforeSeal(role, body: body)) {
                        XCTAssertEqual($0 as? AudienceError, .wrongAudience)
                    }
                }
            }
        }
    }

    // MARK: open_as

    private struct OpenCase {
        let name: String
        let personKey: CrewKey
        let ownKey: CrewKey
        let crewKeys: [CrewKey]
        let otherKeys: [CrewKey]
        let fromNode: UInt32
        let envelope: Data
        let result: String
        let keyRole: String?
        let type: Int64?
        let msgId: UInt64?
    }

    private func openCases() throws -> [OpenCase] {
        try V.array(try ChannelVectors.load("audience.json"), "open_as").map { c in
            let result = try V.str(c, "result")
            return OpenCase(
                name: try V.str(c, "name"), personKey: try V.crewKey(c, "person_key"), ownKey: try V.crewKey(c, "own_key"),
                crewKeys: try (c["crew_keys"] as? [String] ?? []).map { try CrewKey(bytes: try V.hexData($0, field: "crew_keys")) },
                otherKeys: try (c["other_personal_keys"] as? [String] ?? []).map {
                    try CrewKey(bytes: try V.hexData($0, field: "other_personal_keys"))
                },
                fromNode: try V.u32(c, "from_node"), envelope: try V.hex(c, "envelope"), result: result,
                keyRole: result == "ok" ? try V.str(c, "key_role") : nil,
                type: result == "ok" ? try V.int(c, "type") : nil,
                msgId: result == "ok" ? try V.msgId(c, "msg_id") : nil
            )
        }
    }

    private func check(_ run: () throws -> OpenedAs, _ c: OpenCase, sender: String, _ label: String) {
        do {
            let got = try run()
            XCTAssertEqual(c.result, "ok", label)
            XCTAssertEqual(got.role.kind.rawValue, c.keyRole, label)
            if got.role.kind == .personal {
                XCTAssertTrue(got.role.owner?.utf8.elementsEqual(sender.utf8) == true, label)
                XCTAssertEqual(got.keyId, c.personKey.keyId, label)
            }
            XCTAssertEqual(Int64(got.type), c.type, label)
            XCTAssertEqual(got.envelope.msgId, c.msgId, label)
        } catch let e as EnvelopeOpenError {
            XCTAssertEqual(e.identifier, c.result, label)
        } catch {
            XCTFail("\(label): unexpected \(error)")
        }
    }

    /// The pure function with P's key and the crew keys: every order of `crew_keys`.
    func testOpenAsVectorsInEveryCrewKeyOrder() throws {
        let cases = try openCases()
        XCTAssertGreaterThanOrEqual(cases.count, 64)
        for c in cases {
            for (n, crew) in Self.permutations(c.crewKeys).enumerated() {
                check({
                    try EnvelopeOpening.open(c.envelope, fromNode: c.fromNode, sender: "p", senderKey: c.personKey, crewKeys: crew)
                }, c, sender: "p", "\(c.name) crew order \(n)")
            }
        }
    }

    /// Through a keyring that also holds the own key and the other friends' keys, added
    /// in every order of `crew_keys` and of `other_personal_keys` (P18: those are never tried).
    func testOpenAsVectorsThroughKeyringInEveryOrder() throws {
        for c in try openCases() {
            let ownPerson = c.personKey == c.ownKey
            let sender = ownPerson ? "me" : "p"
            let others = c.otherKeys.enumerated().map { (uid: "friend-\($0.offset)", key: $0.element) }
            for (n, crew) in Self.permutations(c.crewKeys).enumerated() {
                for (m, friends) in Self.permutations(others).enumerated() {
                    var keyring = Keyring(ownUid: "me", ownKey: c.ownKey)
                    for f in friends { try keyring.setFriendKeyFromHost(uid: f.uid, key: f.key) }
                    if !ownPerson { try keyring.setFriendKeyFromHost(uid: sender, key: c.personKey) }
                    for k in crew { try keyring.addCrewKey(k) }
                    check({
                        try EnvelopeOpening.open(c.envelope, fromNode: c.fromNode, sender: sender, keyring: keyring)
                    }, c, sender: sender, "\(c.name) crew order \(n) friends order \(m)")
                }
            }
        }
    }

    // MARK: P18 to P20

    private func seal(_ body: EnvelopeBody, _ key: CrewKey, from: UInt32? = nil, nonce: UInt8 = 1) throws -> Data {
        try CrewCipher(crewKey: key).seal(body, fromNode: from ?? friendNode, nonce: Data(repeating: nonce, count: 12))
    }

    private func openError(_ run: () throws -> OpenedAs) -> EnvelopeOpenError? {
        do {
            _ = try run()
            return nil
        } catch {
            return error as? EnvelopeOpenError
        }
    }

    private var keyring: Keyring {
        var k = Keyring(ownUid: "me", ownKey: ownKey)
        try! k.setFriendKeyFromHost(uid: "p", key: friendKey)
        try! k.setFriendKeyFromHost(uid: "q", key: otherFriendKey)
        try! k.addCrewKey(crewKey)
        return k
    }

    /// P18: on P's channel only P's key and the crew keys are tried; the own key only when P is the client.
    func testOnlyPsKeyAndCrewKeysAreTried() throws {
        let event = EnvelopeBody.event(EventMessage(sentAtMs: t, kind: .going, ref: "set-1"))
        let byQ = try seal(event, otherFriendKey)
        let byOwn = try seal(event, ownKey)
        let byP = try seal(event, friendKey)
        let byCrew = try seal(event, crewKey)
        let ring = keyring

        XCTAssertEqual(openError { try EnvelopeOpening.open(byQ, fromNode: friendNode, sender: "p", keyring: ring) }, .open(.keyIdMismatch))
        XCTAssertEqual(openError { try EnvelopeOpening.open(byOwn, fromNode: friendNode, sender: "p", keyring: ring) }, .open(.keyIdMismatch))
        let asP = try EnvelopeOpening.open(byP, fromNode: friendNode, sender: "p", keyring: ring)
        XCTAssertEqual(asP.role, .personal(owner: "p"))
        XCTAssertEqual(asP.keyId, friendKey.keyId)
        let asCrew = try EnvelopeOpening.open(byCrew, fromNode: friendNode, sender: "p", keyring: ring)
        XCTAssertEqual(asCrew.role, .crew)
        XCTAssertEqual(asCrew.replayKey, ReplayKey(role: .crew, keyId: crewKey.keyId))
        // P is the client itself: its own key opens; a friend's key does not.
        let asMe = try EnvelopeOpening.open(byOwn, fromNode: friendNode, sender: "me", keyring: ring)
        XCTAssertEqual(asMe.role, .personal(owner: "me"))
        XCTAssertEqual(openError { try EnvelopeOpening.open(byP, fromNode: friendNode, sender: "me", keyring: ring) }, .open(.keyIdMismatch))
        // A sender with no held key: only the crew keys are allowed.
        XCTAssertEqual(try EnvelopeOpening.open(byCrew, fromNode: friendNode, sender: "stranger", keyring: ring).role, .crew)
        XCTAssertEqual(openError { try EnvelopeOpening.open(byP, fromNode: friendNode, sender: "stranger", keyring: ring) }, .open(.keyIdMismatch))
    }

    /// P19: a key's role decides the audience; the Open error wins over the role.
    func testWrongAudienceAfterOpenOnly() throws {
        let ring = keyring
        let text = try seal(.text(TextMessage(sentAtMs: t, text: "hi")), friendKey)
        XCTAssertEqual(openError { try EnvelopeOpening.open(text, fromNode: friendNode, sender: "p", keyring: ring) }, .wrongAudience)
        let roster = try seal(.rosterAnnounce(RosterAnnounce(sentAtMs: t, uid: "p", displayName: "P", nodeNum: friendNode)), crewKey)
        XCTAssertEqual(openError { try EnvelopeOpening.open(roster, fromNode: friendNode, sender: "p", keyring: ring) }, .wrongAudience)
        // Seal refuses a bad body, so "the Open error wins" (checks 7 to 9 before step 2) is
        // covered by the open_as vectors `*_beats_wrong_audience_*`.
        XCTAssertEqual(EnvelopeOpenError.wrongAudience.identifier, "wrongAudience")
        XCTAssertEqual(EnvelopeOpenError.open(.authFailed).identifier, "authFailed")
    }

    /// P20: checks 1 to 3 run before any key is chosen, even with no key at all; then
    /// keyIdMismatch, then ciphertextTooShort; an absent key_id is 0.
    func testKeyIndependentChecksComeFirst() throws {
        let event = EnvelopeBody.event(EventMessage(sentAtMs: t, kind: .going, ref: "set-1"))
        let good = try seal(event, crewKey)
        func open(_ bytes: [UInt8], crew: [CrewKey] = []) -> EnvelopeOpenError? {
            openError { try EnvelopeOpening.open(Data(bytes), fromNode: friendNode, sender: "p", senderKey: nil, crewKeys: crew) }
        }
        // version 1, type 5, no key held.
        XCTAssertEqual(open([0x08, 0x01, 0x10, 0x05]), .open(.unknownType))
        XCTAssertEqual(open([0x08, 0x02]), .open(.unsupportedVersion))
        XCTAssertEqual(open([0x0F]), .open(.malformed))
        // type 4, nonce of 11 bytes, no key held.
        XCTAssertEqual(open([0x08, 0x01, 0x10, 0x04, 0x22, 0x0B] + [UInt8](repeating: 1, count: 11)), .open(.badNonceLength))
        XCTAssertEqual(open(Array(good)), .open(.keyIdMismatch))
        XCTAssertNoThrow(try EnvelopeOpening.open(good, fromNode: friendNode, sender: "p", senderKey: nil, crewKeys: [crewKey]))
        // Absent key_id, 16-byte ciphertext: only a held key with keyId 0 makes it ciphertextTooShort.
        let short: [UInt8] = [0x08, 0x01, 0x10, 0x04, 0x22, 0x0C] + [UInt8](repeating: 1, count: 12) + [0x2A, 0x10]
            + [UInt8](repeating: 2, count: 16)
        XCTAssertEqual(open(short, crew: [crewKey]), crewKey.keyId == 0 ? .open(.ciphertextTooShort) : .open(.keyIdMismatch))
        let withId = [0x08, 0x01, 0x10, 0x04, 0x1D] + (0..<4).map { UInt8(truncatingIfNeeded: crewKey.keyId >> UInt32(8 * $0)) }
            + Array(short[4...])
        XCTAssertEqual(open(withId, crew: [crewKey]), .open(.ciphertextTooShort))
        // A wrong fromNode under the right keyId: authFailed.
        XCTAssertEqual(openError { try EnvelopeOpening.open(good, fromNode: friendNode + 1, sender: "p", senderKey: nil, crewKeys: [crewKey]) }, .open(.authFailed))
    }

    // MARK: attribute

    func testAttributeVectors() throws {
        let cases = try V.array(try ChannelVectors.load("audience.json"), "attribute")
        XCTAssertGreaterThanOrEqual(cases.count, 33)
        for c in cases {
            let name = try V.str(c, "name")
            let registry = NodeRegistry(bindings: try V.array(c, "registry").map {
                NodeBinding(nodeNum: try V.u32($0, "node_num"), uid: try V.str($0, "owner"))
            })
            guard let p = c["packet"] as? [String: Any] else { throw V.VectorError("missing packet") }
            let packet = ReceivedPacketHeader(
                from: try V.u32(p, "from_node"), decoded: try ChannelVectors.bool(p, "decoded"),
                channel: try V.u32(p, "channel"), pkiEncrypted: try ChannelVectors.bool(p, "pki_encrypted")
            )
            let own = OwnNode(nodeNum: try V.u32(c, "own_node"), uid: try V.str(c, "own_uid"))
            let got = Attribution.attribute(packet, own: own, registry: registry, personalMatch: try ChannelVectors.bool(c, "personal_match"))
            switch try V.str(c, "result") {
            case "owner": XCTAssertEqual(got, .owner(try V.str(c, "owner")), name)
            case "unboundNode": XCTAssertEqual(got, .unboundNode, name)
            case "notAttributed": XCTAssertEqual(got, .notAttributed, name)
            case let other: XCTFail("\(name): unknown result \(other)")
            }
        }
    }

    // MARK: P14, P45, P16

    private let own = OwnNode(nodeNum: 5, uid: "me")
    private let registry = NodeRegistry([(5, "me"), (6, "me"), (7, "p")])

    /// P14: PKI packets are attributed to no one, whatever decoded, channel, node or match;
    /// a decoded packet is never sent to key selection; only an encrypted non-PKI one is.
    func testPkiNeverAttributedAndOnlyEncryptedPacketsGoToKeySelection() {
        for from: UInt32 in [5, 6, 7, 8] {
            for channel: UInt32 in [0, 1, 7, 8, 255, 256, .max] {
                for match in [true, false] {
                    for decoded in [true, false] {
                        let pki = ReceivedPacketHeader(from: from, decoded: decoded, channel: channel, pkiEncrypted: true)
                        XCTAssertEqual(Attribution.attribute(pki, own: own, registry: registry, personalMatch: match), .notAttributed)
                    }
                    let decoded = ReceivedPacketHeader(from: from, decoded: true, channel: channel, pkiEncrypted: false)
                    XCTAssertNotEqual(Attribution.attribute(decoded, own: own, registry: registry, personalMatch: match), .needsKeySelection)
                    let encrypted = ReceivedPacketHeader(from: from, decoded: false, channel: channel, pkiEncrypted: false)
                    XCTAssertEqual(Attribution.attribute(encrypted, own: own, registry: registry, personalMatch: match), .needsKeySelection)
                }
            }
        }
    }

    /// P45: a decoded packet on any channel index but 0 is never attributed.
    func testDecodedOffChannelZeroIsNeverAttributed() {
        for from: UInt32 in [5, 6, 7, 8] {
            for channel: UInt32 in [1, 2, 7, 8, 256, .max] {
                for match in [true, false] {
                    let p = ReceivedPacketHeader(from: from, decoded: true, channel: channel, pkiEncrypted: false)
                    XCTAssertEqual(Attribution.attribute(p, own: own, registry: registry, personalMatch: match), .notAttributed)
                }
            }
        }
        // On channel 0 the own nodes are the own person's, the friend's node is unbound.
        let ch0 = { (from: UInt32) in ReceivedPacketHeader(from: from, decoded: true, channel: 0, pkiEncrypted: false) }
        XCTAssertEqual(Attribution.attribute(ch0(5), own: own, registry: NodeRegistry(), personalMatch: true), .owner("me"))
        XCTAssertEqual(Attribution.attribute(ch0(6), own: own, registry: registry, personalMatch: true), .owner("me"))
        XCTAssertEqual(Attribution.attribute(ch0(7), own: own, registry: registry, personalMatch: true), .unboundNode)
        XCTAssertEqual(Attribution.attribute(ch0(5), own: own, registry: registry, personalMatch: false), .unboundNode)
    }

    /// P16 (pure part): an unbound result carries nothing that could be opened or shown:
    /// no plaintext, payload or owner beyond the warning's owner list.
    func testUnboundResultsCarryNoContent() throws {
        XCTAssertEqual(Mirror(reflecting: UnboundNodePacket(warnableOwners: ["p"])).children.map(\.label), ["warnableOwners"])
        guard case .unboundNode = Attribution.attribute(
            ReceivedPacketHeader(from: 7, decoded: true, channel: 0, pkiEncrypted: false), own: own, registry: registry, personalMatch: true
        ) else { return XCTFail() }

        // A valid channel decryption from an unbound node keeps no part of its plaintext.
        let envelope = try seal(.event(EventMessage(sentAtMs: t, kind: .going, ref: "secret-ref")), friendKey, from: 99)
        let data: [UInt8] = [0x08, 0x80, 0x02, 0x12, UInt8(envelope.count)] + Array(envelope)
        let packet = EncryptedChannelPacket(
            from: 99, id: 0x1234, channel: UInt32(ChannelLayer.channelHash(of: friendKey)),
            encrypted: try ChannelLayer.crypt(Data(data), psk: friendKey.channelPSK, packetId: 0x1234, from: 99)
        )
        let got = KeySelection.select(packet, keys: [ChannelKey(owner: "p", key: friendKey)], registry: registry)
        XCTAssertEqual(got, .unboundNode(UnboundNodePacket(warnableOwners: ["p"])))
        var dumped = ""
        dump(got, to: &dumped)
        XCTAssertFalse(dumped.contains("secret-ref"))
        XCTAssertFalse(dumped.contains(envelope.map { String(format: "%02x", $0) }.joined()))
    }
}
