import XCTest
@testable import MeshKit

/// Spec 15.4 and the registry half of 16.3: `channel.json` select (every keyring
/// order), and checklist properties P10 to P13 and P15.
final class KeySelectionTests: XCTestCase {
    private typealias V = VectorTests

    private let alice = try! CrewKey(bytes: Data(repeating: 0xA1, count: 32))
    private let bob = try! CrewKey(bytes: Data(repeating: 0xB0, count: 32))

    // MARK: vectors

    private struct SelectCase {
        let name: String
        let keys: [ChannelKey]
        let registry: NodeRegistry
        let packet: EncryptedChannelPacket
        let result: String
        let owner: String?
        let plaintext: Data?
    }

    private func selectCases() throws -> [SelectCase] {
        try V.array(try ChannelVectors.load("channel.json"), "select").map { c in
            let keys = try V.array(c, "keyring").map { ChannelKey(owner: try V.str($0, "owner"), key: try V.crewKey($0, "key")) }
            let registry = NodeRegistry(bindings: try V.array(c, "registry").map {
                NodeBinding(nodeNum: try V.u32($0, "node_num"), uid: try V.str($0, "owner"))
            })
            guard let p = c["packet"] as? [String: Any] else { throw V.VectorError("missing packet") }
            let packet = EncryptedChannelPacket(
                from: try V.u32(p, "from_node"), id: try V.u32(p, "packet_id"),
                channel: try V.u32(p, "channel"), encrypted: try V.hex(p, "encrypted")
            )
            let result = try V.str(c, "result")
            return SelectCase(
                name: try V.str(c, "name"), keys: keys, registry: registry, packet: packet, result: result,
                owner: result == "ok" ? try V.str(c, "owner") : nil,
                plaintext: result == "ok" ? try V.hex(c, "plaintext") : nil
            )
        }
    }

    private static func permutations<T>(_ a: [T]) -> [[T]] {
        guard a.count > 1 else { return [a] }
        return a.indices.flatMap { i -> [[T]] in
            var rest = a
            let head = rest.remove(at: i)
            return permutations(rest).map { [head] + $0 }
        }
    }

    private func check(_ got: KeySelectionResult, _ c: SelectCase, _ label: String) {
        switch got {
        case .ok(let s):
            XCTAssertEqual(c.result, "ok", label)
            XCTAssertTrue(s.owner.utf8.elementsEqual((c.owner ?? "").utf8), label)
            XCTAssertEqual(s.plaintext, c.plaintext, label)
            let data = ChannelLayer.validData(s.plaintext)
            XCTAssertEqual(data?.portnum, s.portnum, label)
            XCTAssertEqual(data?.payload, s.payload, label)
        case .unboundNode: XCTAssertEqual(c.result, "unboundNode", label)
        case .noKey: XCTAssertEqual(c.result, "noKey", label)
        }
    }

    func testSelectVectorsInEveryKeyringOrderAndWithEveryTrialHint() throws {
        let cases = try selectCases()
        XCTAssertFalse(cases.isEmpty)
        for c in cases {
            for (n, keys) in Self.permutations(c.keys).enumerated() {
                let label = "\(c.name) order \(n)"
                let base = KeySelection.select(c.packet, keys: keys, registry: c.registry)
                check(base, c, label)
                // P11: a trial hint (what the cache supplies) never changes the result.
                for hint in keys.map(\.owner) + ["nobody"] {
                    XCTAssertEqual(KeySelection.select(c.packet, keys: keys, registry: c.registry, tryFirst: hint), base, "\(label) hint \(hint)")
                }
                var selector = KeySelector(keys: keys, registry: c.registry)
                XCTAssertEqual(selector.select(c.packet), base, label)
                XCTAssertEqual(selector.select(c.packet), base, "\(label) cached")
            }
        }
    }

    // MARK: P10 to P13

    private func packet(_ key: CrewKey, from: UInt32, id: UInt32 = 0x1234, data: [UInt8]) throws -> EncryptedChannelPacket {
        EncryptedChannelPacket(
            from: from, id: id, channel: UInt32(ChannelLayer.channelHash(of: key)),
            encrypted: try ChannelLayer.crypt(Data(data), psk: key.channelPSK, packetId: id, from: from)
        )
    }

    /// `Data{portnum: PRIVATE_APP, payload: envelope}` with an envelope that parses and carries `keyId`.
    private func privateAppData(envelopeKeyId: UInt32, portnum: [UInt8] = [0x80, 0x02]) -> [UInt8] {
        var env: [UInt8] = [0x08, 0x01, 0x10, 0x01, 0x1D]
        for i in 0..<4 { env.append(UInt8(truncatingIfNeeded: envelopeKeyId >> UInt32(8 * i))) }
        env += [0x22, 0x0C] + [UInt8](repeating: 0x07, count: 12) + [0x2A, 0x11] + [UInt8](repeating: 0x09, count: 17)
        return [0x08] + portnum + [0x12, UInt8(env.count)] + env
    }

    func testOkCarriesOwnerKeyIdAndDecodedData() throws {
        let keys = [ChannelKey(owner: "alice", key: alice), ChannelKey(owner: "bob", key: bob)]
        let data = privateAppData(envelopeKeyId: alice.keyId)
        let got = KeySelection.select(
            try packet(alice, from: 77, data: data), keys: keys, registry: NodeRegistry([(77, "alice")])
        )
        guard case .ok(let s) = got else { return XCTFail("\(got)") }
        XCTAssertEqual(s.owner, "alice")
        XCTAssertEqual(s.keyId, alice.keyId)
        XCTAssertEqual(s.plaintext, Data(data))
        XCTAssertEqual(s.portnum, 256)
        XCTAssertTrue(s.isPrivateApp)
        XCTAssertEqual(s.payload, Data(data[5...]))
    }

    func testChannelAbove255MatchesNoKey() throws {
        var p = try packet(alice, from: 77, data: [0x08, 0x01])
        let keys = [ChannelKey(owner: "alice", key: alice)]
        let registry = NodeRegistry([(77, "alice")])
        guard case .ok = KeySelection.select(p, keys: keys, registry: registry) else { return XCTFail() }
        p.channel += 256
        XCTAssertEqual(KeySelection.select(p, keys: keys, registry: registry), .noKey)
        p.channel = UInt32.max - 255 + UInt32(ChannelLayer.channelHash(of: alice))
        XCTAssertEqual(KeySelection.select(p, keys: keys, registry: registry), .noKey)
    }

    func testNoKeyWhenNoCandidateIsValid() throws {
        let keys = [ChannelKey(owner: "alice", key: alice)]
        let registry = NodeRegistry([(77, "alice")])
        XCTAssertEqual(KeySelection.select(try packet(alice, from: 77, data: [0x08, 0x00]), keys: keys, registry: registry), .noKey)
        XCTAssertEqual(KeySelection.select(try packet(alice, from: 77, data: [0x08, 0x01]), keys: [], registry: registry), .noKey)
        var empty = try packet(alice, from: 77, data: [])
        empty.encrypted = Data()
        XCTAssertEqual(KeySelection.select(empty, keys: keys, registry: registry), .noKey)
    }

    func testValidButUnboundIsUnboundNode() throws {
        let keys = [ChannelKey(owner: "alice", key: alice)]
        let p = try packet(alice, from: 77, data: [0x08, 0x01])
        for registry in [NodeRegistry(), NodeRegistry([(77, "bob")]), NodeRegistry([(77, "alice"), (77, "bob")]), NodeRegistry([(78, "alice")])] {
            XCTAssertEqual(KeySelection.select(p, keys: keys, registry: registry), .unboundNode(UnboundNodePacket()))
        }
    }

    // MARK: 16.3 warning rule

    func testWarnableOnlyForPrivateAppEnvelopeUnderThatKeysKeyId() throws {
        let keys = [ChannelKey(owner: "alice", key: alice)]
        let registry = NodeRegistry([(77, "bob")])
        func unbound(_ data: [UInt8]) throws -> KeySelectionResult {
            KeySelection.select(try packet(alice, from: 77, data: data), keys: keys, registry: registry)
        }
        XCTAssertEqual(try unbound(privateAppData(envelopeKeyId: alice.keyId)), .unboundNode(UnboundNodePacket(warnableOwners: ["alice"])))
        XCTAssertEqual(try unbound(privateAppData(envelopeKeyId: alice.keyId &+ 1)), .unboundNode(UnboundNodePacket()))
        // Port 2^32 + 256 is not PRIVATE_APP; port 1 carries no envelope.
        XCTAssertEqual(try unbound(privateAppData(envelopeKeyId: alice.keyId, portnum: [0x80, 0x82, 0x80, 0x80, 0x10])), .unboundNode(UnboundNodePacket()))
        XCTAssertEqual(try unbound(privateAppData(envelopeKeyId: alice.keyId, portnum: [0x01])), .unboundNode(UnboundNodePacket()))
        // A payload that is not a parsable envelope gives no key_id to match.
        XCTAssertEqual(try unbound([0x08, 0x80, 0x02, 0x12, 0x02, 0xFF, 0xFF]), .unboundNode(UnboundNodePacket()))
    }

    // MARK: P11 cache

    func testCacheOnlyOrdersTrialsAndNeverSelectsByFrom() throws {
        let keys = [ChannelKey(owner: "alice", key: alice), ChannelKey(owner: "bob", key: bob)]
        var selector = KeySelector(keys: keys, registry: NodeRegistry([(77, "alice"), (88, "bob")]))
        guard case .ok = selector.select(try packet(alice, from: 77, data: [0x08, 0x01])) else { return XCTFail() }
        XCTAssertEqual(selector.cachedOwner(for: 77), "alice")

        // Node 77 now sends under bob's key: bob is not its owner, so unbound, cache or not.
        let underBob = try packet(bob, from: 77, data: [0x08, 0x01])
        XCTAssertEqual(selector.select(underBob), .unboundNode(UnboundNodePacket()))
        // The host moves node 77 to bob: the stale cache entry does not stop bob's key.
        selector.registry = NodeRegistry([(77, "bob")])
        guard case .ok(let s) = selector.select(underBob) else { return XCTFail() }
        XCTAssertEqual(s.owner, "bob")
        XCTAssertEqual(selector.cachedOwner(for: 77), "bob")
        // And alice's key from 77 is now unbound even though alice was cached before.
        XCTAssertEqual(selector.select(try packet(alice, from: 77, data: [0x08, 0x01])), .unboundNode(UnboundNodePacket()))
        // Failures never enter the cache.
        _ = selector.select(try packet(alice, from: 99, data: [0x08, 0x01]))
        XCTAssertNil(selector.cachedOwner(for: 99))
    }

    // MARK: 16.3 own-node rule

    /// The client's own node counts as registered to the client's own person whatever
    /// the registry says, and to no one else; nil `own` keeps the registry alone.
    func testOwnNodeIsBoundToOwnPersonWhateverTheRegistrySays() throws {
        let keys = [ChannelKey(owner: "me", key: alice), ChannelKey(owner: "bob", key: bob)]
        let own = OwnNode(nodeNum: 5, uid: "me")
        let fromOwnUnderMine = try packet(alice, from: 5, data: [0x08, 0x01])
        let fromOwnUnderBob = try packet(bob, from: 5, data: [0x08, 0x01])
        for registry in [NodeRegistry(), NodeRegistry([(5, "bob")]), NodeRegistry([(5, "me"), (5, "bob")])] {
            XCTAssertEqual(KeySelection.select(fromOwnUnderMine, keys: keys, registry: registry), .unboundNode(UnboundNodePacket()))
            guard case .ok(let s) = KeySelection.select(fromOwnUnderMine, keys: keys, registry: registry, own: own) else {
                return XCTFail("own node under own key")
            }
            XCTAssertEqual(s.owner, "me")
            XCTAssertEqual(KeySelection.select(fromOwnUnderBob, keys: keys, registry: registry, own: own), .unboundNode(UnboundNodePacket()))
            var selector = KeySelector(keys: keys, registry: registry, own: own)
            guard case .ok = selector.select(fromOwnUnderMine) else { return XCTFail("selector own node") }
        }
        // Another node of mine still needs the registry; uids compare as bytes.
        let fromSecond = try packet(alice, from: 6, data: [0x08, 0x01])
        guard case .ok = KeySelection.select(fromSecond, keys: keys, registry: NodeRegistry([(6, "me")]), own: own) else { return XCTFail() }
        XCTAssertEqual(KeySelection.select(fromSecond, keys: keys, registry: NodeRegistry(), own: own), .unboundNode(UnboundNodePacket()))
        let nfd = OwnNode(nodeNum: 5, uid: "cafe\u{301}")
        let nfcKeys = [ChannelKey(owner: "caf\u{E9}", key: alice)]
        XCTAssertEqual(KeySelection.select(fromOwnUnderMine, keys: nfcKeys, registry: NodeRegistry(), own: nfd), .unboundNode(UnboundNodePacket()))
        XCTAssertTrue(NodeRegistry().isBound(5, to: "cafe\u{301}", own: nfd))
        XCTAssertFalse(NodeRegistry([(5, "caf\u{E9}")]).isBound(5, to: "caf\u{E9}", own: nfd))
    }

    // MARK: P15 registry

    func testRegistryConflictsAndDuplicates() {
        let r = NodeRegistry([(1, "alice"), (2, "alice"), (2, "alice"), (3, "alice"), (3, "bob"), (3, "alice"), (4, "bob")])
        XCTAssertEqual(r.owner(of: 1), "alice")
        XCTAssertEqual(r.owner(of: 2), "alice", "twice under one person is one registration")
        XCTAssertNil(r.owner(of: 3), "under two persons it is registered to none")
        XCTAssertFalse(r.isRegistered(3, to: "alice"))
        XCTAssertFalse(r.isRegistered(3, to: "bob"))
        XCTAssertTrue(r.isRegistered(4, to: "bob"))
        XCTAssertFalse(r.isRegistered(4, to: "alice"))
        XCTAssertNil(r.owner(of: 5))
        XCTAssertEqual(NodeRegistry(bindings: [NodeBinding(nodeNum: 1, uid: "alice")]), NodeRegistry([(1, "alice")]))
    }

    func testRegistryComparesUidsAsUTF8Bytes() throws {
        let composed = "caf\u{E9}", decomposed = "cafe\u{301}"
        XCTAssertEqual(composed, decomposed, "Swift String == is canonical equivalence")
        let r = NodeRegistry([(1, composed)])
        XCTAssertTrue(r.isRegistered(1, to: composed))
        XCTAssertFalse(r.isRegistered(1, to: decomposed))
        XCTAssertTrue(r.owner(of: 1)!.utf8.elementsEqual(composed.utf8))
        XCTAssertNil(NodeRegistry([(2, composed), (2, decomposed)]).owner(of: 2), "different bytes are different persons")

        // Key selection binds by bytes too.
        let p = try packet(alice, from: 1, data: [0x08, 0x01])
        XCTAssertEqual(KeySelection.select(p, keys: [ChannelKey(owner: decomposed, key: alice)], registry: r), .unboundNode(UnboundNodePacket()))
        guard case .ok = KeySelection.select(p, keys: [ChannelKey(owner: composed, key: alice)], registry: r) else { return XCTFail() }
    }

    // MARK: redaction

    func testChannelKeyNeverPrintsKeyMaterial() {
        let k = ChannelKey(owner: "alice", key: alice)
        let secrets = [alice.channelPSK, Data(repeating: 0xA1, count: 32)].map { $0.map { String(format: "%02x", $0) }.joined() }
        var dumped = ""
        dump(k, to: &dumped)
        for text in [k.description, k.debugDescription, String(describing: k), String(reflecting: k), dumped, "\(KeySelector(keys: [k]))"] {
            for s in secrets { XCTAssertFalse(text.contains(s), text) }
            XCTAssertFalse(text.contains("161"), "no decimal key bytes: \(text)")
        }
        XCTAssertNotEqual(ChannelKey(owner: "alice", key: alice), ChannelKey(owner: "alice", key: bob))
    }
}
