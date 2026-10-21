import XCTest
@testable import MeshKit

/// Keyring (spec sections 2 and 16.1): properties P38, P39 and P41 of the D1 checklist,
/// and the add rules of 16.1.
final class KeyringTests: XCTestCase {
    /// Obviously fake keys: 28 bytes of 0xAA, then `n` big-endian. No 32-byte literal.
    static func fakeKey(_ n: UInt32) -> CrewKey {
        try! CrewKey(bytes: Data(repeating: 0xAA, count: 28) + withUnsafeBytes(of: n.bigEndian) { Data($0) })
    }

    /// Two fake keys that share a keyId (found by a birthday search; checked in `setUp`).
    let collidingA = fakeKey(84784)
    let collidingB = fakeKey(106847)

    let me = "uid-me"
    let alice = "uid-alice"
    let bob = "uid-bob"
    lazy var ownKey = Self.fakeKey(1)
    lazy var aliceKey = Self.fakeKey(2)
    lazy var aliceKey2 = Self.fakeKey(3)
    lazy var bobKey = Self.fakeKey(4)
    lazy var crewKey = Self.fakeKey(5)

    func ring() -> Keyring { Keyring(ownUid: me, ownKey: ownKey) }

    func scan(_ uid: String, _ key: CrewKey) -> FriendInvite {
        FriendInvite(personalKey: key, uid: uid, displayName: "n")
    }

    override func setUp() {
        super.setUp()
        XCTAssertEqual(collidingA.keyId, collidingB.keyId)
        XCTAssertNotEqual(collidingA, collidingB)
        let ids = [ownKey, aliceKey, aliceKey2, bobKey, crewKey, collidingA].map(\.keyId)
        XCTAssertEqual(Set(ids).count, ids.count)
    }

    /// Runs `body` on `k`, expects `expected`, and checks that the keyring did not change.
    private func assertRefused(
        _ k: inout Keyring, _ expected: KeyringError, file: StaticString = #filePath, line: UInt = #line,
        _ body: (inout Keyring) throws -> Void
    ) {
        let before = k
        XCTAssertThrowsError(try body(&k), file: file, line: line) {
            XCTAssertEqual($0 as? KeyringError, expected, file: file, line: line)
        }
        XCTAssertEqual(k, before, "a refusal stores nothing", file: file, line: line)
    }

    // MARK: Lookups and roles (P38, P41)

    func testRolesAreStoredWithKeys() throws {
        var k = ring()
        try k.addScannedFriend(scan(alice, aliceKey))
        try k.setFriendKeyFromHost(uid: bob, key: bobKey)
        try k.addCrewKey(crewKey)
        XCTAssertEqual(k.role(of: ownKey), .personal(owner: me))
        XCTAssertEqual(k.role(of: aliceKey), .personal(owner: alice))
        XCTAssertEqual(k.role(of: bobKey), .personal(owner: bob))
        XCTAssertEqual(k.role(of: crewKey), .crew)
        XCTAssertNil(k.role(of: aliceKey2))
        XCTAssertEqual(k.role(of: crewKey)?.kind, .crew)
        XCTAssertEqual(k.role(of: aliceKey)?.kind, .personal)
        XCTAssertEqual(k.role(of: aliceKey)?.owner, alice)
        XCTAssertEqual(KeyRole.Kind.crew.rawValue, "crew")
        XCTAssertEqual(KeyRole.Kind.personal.rawValue, "personal")

        XCTAssertEqual(k.personalKeys, [
            HeldPersonalKey(owner: me, key: ownKey, verified: true, isOwn: true),
            HeldPersonalKey(owner: alice, key: aliceKey, verified: false),
            HeldPersonalKey(owner: bob, key: bobKey, verified: true),
        ])
        XCTAssertEqual(k.crewKeys, [crewKey])
        XCTAssertEqual(k.personalKey(of: me), HeldPersonalKey(owner: me, key: ownKey, verified: true, isOwn: true))
        XCTAssertEqual(k.personalKey(of: alice)?.key, aliceKey)
        XCTAssertNil(k.personalKey(of: "uid-nobody"))
    }

    /// P41: a crew key is never among the personal keys, the input of channel decryption.
    func testCrewKeyNeverListedAsPersonal() throws {
        var k = Keyring(ownUid: me)
        try k.addCrewKey(crewKey)
        try k.addCrewKey(Self.fakeKey(6))
        XCTAssertEqual(k.personalKeys, [])
        XCTAssertNil(k.personalKey(of: me))
        XCTAssertEqual(k.crewKeys, [crewKey, Self.fakeKey(6)])
        k.removeCrewKey(crewKey)
        XCTAssertEqual(k.crewKeys, [Self.fakeKey(6)])
    }

    func testFriendsOrderedByUidBytesAfterOwnKey() throws {
        var k = Keyring(ownUid: "m")
        try k.setFriendKeyFromHost(uid: "b", key: bobKey)
        try k.setFriendKeyFromHost(uid: "Z", key: aliceKey)
        try k.setFriendKeyFromHost(uid: "a", key: aliceKey2)
        XCTAssertEqual(k.personalKeys.map(\.owner), ["Z", "a", "b"])
        try k.setOwnKey(ownKey)
        XCTAssertEqual(k.personalKeys.map(\.owner), ["m", "Z", "a", "b"])
    }

    // MARK: No key twice (P38)

    func testSameBytesRefusedInEitherRoleAndUnderAnotherOwner() throws {
        var k = ring()
        try k.addScannedFriend(scan(alice, aliceKey))
        try k.addCrewKey(crewKey)
        // A friend's key as a crew key, a crew key as a friend's key.
        assertRefused(&k, .duplicateKey(heldAs: .personal(owner: alice))) { try $0.addCrewKey(aliceKey) }
        assertRefused(&k, .duplicateKey(heldAs: .crew)) { try $0.addScannedFriend(scan(bob, crewKey)) }
        assertRefused(&k, .duplicateKey(heldAs: .crew)) { try $0.setFriendKeyFromHost(uid: bob, key: crewKey) }
        // The same key under another owner, by scan and by host.
        assertRefused(&k, .duplicateKey(heldAs: .personal(owner: alice))) { try $0.addScannedFriend(scan(bob, aliceKey)) }
        assertRefused(&k, .duplicateKey(heldAs: .personal(owner: alice))) { try $0.setFriendKeyFromHost(uid: bob, key: aliceKey) }
        // The client's own key under a friend's uid, or as a crew key.
        assertRefused(&k, .duplicateKey(heldAs: .personal(owner: me))) { try $0.addScannedFriend(scan(bob, ownKey)) }
        assertRefused(&k, .duplicateKey(heldAs: .personal(owner: me))) { try $0.addCrewKey(ownKey) }
        // The same crew key twice, and rescanning the held invite.
        assertRefused(&k, .duplicateKey(heldAs: .crew)) { try $0.addCrewKey(crewKey) }
        assertRefused(&k, .duplicateKey(heldAs: .personal(owner: alice))) { try $0.addScannedFriend(scan(alice, aliceKey)) }
        // Rotating the own key to a held key.
        assertRefused(&k, .duplicateKey(heldAs: .crew)) { try $0.setOwnKey(crewKey) }
        assertRefused(&k, .duplicateKey(heldAs: .personal(owner: alice))) { try $0.setOwnKey(aliceKey) }
    }

    // MARK: The client's own key (P39)

    func testInviteForOwnUidRefused() throws {
        var k = ring()
        assertRefused(&k, .ownUid) { try $0.addScannedFriend(scan(me, aliceKey)) }
        assertRefused(&k, .ownUid) { try $0.addScannedFriend(scan(me, aliceKey), confirmingReplacementOf: ownKey.keyId) }
        assertRefused(&k, .ownUid) { try $0.setFriendKeyFromHost(uid: me, key: aliceKey) }
        // Also without an own key: the uid alone decides.
        var bare = Keyring(ownUid: me)
        assertRefused(&bare, .ownUid) { try $0.addScannedFriend(scan(me, aliceKey)) }
        // The own uid check comes first, before the duplicate check.
        assertRefused(&k, .ownUid) { try $0.addScannedFriend(scan(me, ownKey)) }
        XCTAssertEqual(k.ownKey, ownKey)
    }

    func testOwnKeyCreateAndRotate() throws {
        var k = Keyring(ownUid: me)
        XCTAssertNil(k.ownKey)
        try k.setOwnKey(ownKey)
        XCTAssertEqual(k.ownKey, ownKey)
        try k.setOwnKey(ownKey)  // the same key again is no change
        try k.setOwnKey(aliceKey2)
        XCTAssertEqual(k.ownKey, aliceKey2)
        XCTAssertNil(k.role(of: ownKey), "the rotated-out key is no longer held")
        XCTAssertEqual(k.personalKeys, [HeldPersonalKey(owner: me, key: aliceKey2, verified: true, isOwn: true)])
    }

    /// Uids compare as UTF-8 bytes: an NFD spelling of the own NFC uid is another person.
    func testUidsCompareAsBytes() throws {
        var k = Keyring(ownUid: "Caf\u{E9}", ownKey: ownKey)
        try k.addScannedFriend(scan("Cafe\u{301}", aliceKey))
        XCTAssertEqual(k.personalKeys.count, 2)
        XCTAssertEqual(k.personalKey(of: "Cafe\u{301}")?.key, aliceKey)
        XCTAssertEqual(k.personalKey(of: "Caf\u{E9}")?.key, ownKey)
        try k.setFriendKeyFromHost(uid: "x\u{E9}", key: bobKey)
        try k.setFriendKeyFromHost(uid: "xe\u{301}", key: crewKey)
        XCTAssertEqual(k.personalKey(of: "x\u{E9}")?.key, bobKey)
        XCTAssertEqual(k.personalKey(of: "xe\u{301}")?.key, crewKey)
        XCTAssertNotEqual(KeyRole.personal(owner: "x\u{E9}"), KeyRole.personal(owner: "xe\u{301}"))
        XCTAssertNotEqual(Keyring(ownUid: "x\u{E9}"), Keyring(ownUid: "xe\u{301}"))
    }

    // MARK: Replacing a friend's key (P39)

    func testScanForHeldUidNeedsConfirmationThenReplaces() throws {
        var k = ring()
        try k.addScannedFriend(scan(alice, aliceKey))
        let needed = KeyringError.confirmationNeeded(uid: alice, heldKeyId: aliceKey.keyId, newKeyId: aliceKey2.keyId)
        assertRefused(&k, needed) { try $0.addScannedFriend(scan(alice, aliceKey2)) }
        // A confirmation for another held key is not this one's.
        assertRefused(&k, needed) {
            try $0.addScannedFriend(scan(alice, aliceKey2), confirmingReplacementOf: aliceKey2.keyId)
        }
        try k.addScannedFriend(scan(alice, aliceKey2), confirmingReplacementOf: aliceKey.keyId)
        XCTAssertEqual(k.personalKey(of: alice), HeldPersonalKey(owner: alice, key: aliceKey2, verified: false))
        XCTAssertNil(k.role(of: aliceKey))
        XCTAssertEqual(k.personalKeys.filter { $0.owner == alice }.count, 1, "one key per person")
        XCTAssertEqual(k.replacedKeyIds(of: alice), [aliceKey.keyId])
    }

    func testScanOfHostKeyNeedsConfirmationToo() throws {
        var k = ring()
        try k.setFriendKeyFromHost(uid: alice, key: aliceKey)
        assertRefused(&k, .confirmationNeeded(uid: alice, heldKeyId: aliceKey.keyId, newKeyId: aliceKey2.keyId)) {
            try $0.addScannedFriend(scan(alice, aliceKey2))
        }
    }

    func testRolledBackQRRefused() throws {
        var k = ring()
        try k.addScannedFriend(scan(alice, aliceKey))
        try k.setFriendKeyFromHost(uid: alice, key: aliceKey2)
        XCTAssertEqual(k.replacedKeyIds(of: alice), [aliceKey.keyId])
        assertRefused(&k, .replacedKey(uid: alice, keyId: aliceKey.keyId)) { try $0.addScannedFriend(scan(alice, aliceKey)) }
        assertRefused(&k, .replacedKey(uid: alice, keyId: aliceKey.keyId)) {
            try $0.addScannedFriend(scan(alice, aliceKey), confirmingReplacementOf: aliceKey2.keyId)
        }
        // Only for the same uid: another person may present that key (it is not held).
        try k.addScannedFriend(scan(bob, aliceKey))
        XCTAssertEqual(k.personalKey(of: bob)?.key, aliceKey)
        // A removed friend's replaced keys are still refused for that uid.
        k.removeFriend(uid: alice)
        XCTAssertNil(k.personalKey(of: alice))
        k.removeFriend(uid: bob)
        assertRefused(&k, .replacedKey(uid: alice, keyId: aliceKey.keyId)) { try $0.addScannedFriend(scan(alice, aliceKey)) }
    }

    func testHostKeyReplacesAndIsVerified() throws {
        var k = ring()
        try k.addScannedFriend(scan(alice, aliceKey))
        XCTAssertEqual(k.personalKey(of: alice)?.verified, false)
        try k.setFriendKeyFromHost(uid: alice, key: aliceKey2)
        XCTAssertEqual(k.personalKey(of: alice), HeldPersonalKey(owner: alice, key: aliceKey2, verified: true))
        // The host may hand back a key it replaced earlier; it leaves the replaced list.
        try k.setFriendKeyFromHost(uid: alice, key: aliceKey)
        XCTAssertEqual(k.personalKey(of: alice)?.key, aliceKey)
        XCTAssertEqual(k.replacedKeyIds(of: alice), [aliceKey2.keyId])
        // The host sending the held key confirms it.
        try k.addScannedFriend(scan(bob, bobKey))
        try k.setFriendKeyFromHost(uid: bob, key: bobKey)
        XCTAssertEqual(k.personalKey(of: bob), HeldPersonalKey(owner: bob, key: bobKey, verified: true))
        XCTAssertEqual(k.replacedKeyIds(of: bob), [])
    }

    func testHostConfirmsAndRefusesUnverifiedKey() throws {
        var k = ring()
        try k.addScannedFriend(scan(alice, aliceKey))
        try k.addScannedFriend(scan(bob, bobKey))
        // Answers about a key that is not the held one change nothing.
        assertRefused(&k, .notHeld(uid: alice, keyId: aliceKey2.keyId)) { try $0.hostConfirms(uid: alice, keyId: aliceKey2.keyId) }
        assertRefused(&k, .notHeld(uid: alice, keyId: bobKey.keyId)) { try $0.hostRefuses(uid: alice, keyId: bobKey.keyId) }
        assertRefused(&k, .notHeld(uid: "uid-nobody", keyId: 1)) { try $0.hostConfirms(uid: "uid-nobody", keyId: 1) }
        assertRefused(&k, .notHeld(uid: me, keyId: ownKey.keyId)) { try $0.hostRefuses(uid: me, keyId: ownKey.keyId) }

        try k.hostConfirms(uid: alice, keyId: aliceKey.keyId)
        XCTAssertEqual(k.personalKey(of: alice)?.verified, true)
        try k.hostRefuses(uid: bob, keyId: bobKey.keyId)
        XCTAssertNil(k.personalKey(of: bob))
        XCTAssertNil(k.role(of: bobKey))
        XCTAssertEqual(k.personalKeys.map(\.owner), [me, alice])
    }

    // MARK: keyId collisions

    func testPersonalKeyIdCollisionRefusedNamingHeldKey() throws {
        var k = ring()
        try k.addScannedFriend(scan(alice, collidingA))
        let collision = KeyringError.keyIdCollision(keyId: collidingA.keyId, heldAs: .personal(owner: alice))
        assertRefused(&k, collision) { try $0.addScannedFriend(scan(bob, collidingB)) }
        assertRefused(&k, collision) { try $0.setFriendKeyFromHost(uid: bob, key: collidingB) }
        assertRefused(&k, collision) { try $0.setOwnKey(collidingB) }
        // The collision is checked before asking for confirmation.
        try k.addScannedFriend(scan(bob, bobKey))
        assertRefused(&k, collision) { try $0.addScannedFriend(scan(bob, collidingB)) }
    }

    func testCollisionWithOwnKeyRefused() throws {
        var k = Keyring(ownUid: me, ownKey: collidingA)
        let collision = KeyringError.keyIdCollision(keyId: collidingA.keyId, heldAs: .personal(owner: me))
        assertRefused(&k, collision) { try $0.addScannedFriend(scan(alice, collidingB)) }
        assertRefused(&k, collision) { try $0.setFriendKeyFromHost(uid: alice, key: collidingB) }
        // Rotating the own key to one with the same keyId replaces it, so it is allowed.
        try k.setOwnKey(collidingB)
        XCTAssertEqual(k.ownKey, collidingB)
    }

    func testReplacedKeyMayShareItsKeyId() throws {
        var k = ring()
        try k.addScannedFriend(scan(alice, collidingA))
        try k.addScannedFriend(scan(alice, collidingB), confirmingReplacementOf: collidingA.keyId)
        XCTAssertEqual(k.personalKey(of: alice)?.key, collidingB)
        try k.setFriendKeyFromHost(uid: bob, key: bobKey)
        try k.setFriendKeyFromHost(uid: alice, key: collidingA)
        XCTAssertEqual(k.personalKey(of: alice)?.key, collidingA)
    }

    func testCrewKeyIdCollisionRefusedAcrossRolesAllowed() throws {
        var k = ring()
        try k.addCrewKey(collidingA)
        assertRefused(&k, .keyIdCollision(keyId: collidingA.keyId, heldAs: .crew)) { try $0.addCrewKey(collidingB) }
        // Keys of different roles may share a keyId.
        try k.addScannedFriend(scan(alice, collidingB))
        XCTAssertEqual(k.role(of: collidingA), .crew)
        XCTAssertEqual(k.role(of: collidingB), .personal(owner: alice))
    }

    // MARK: Redaction

    func testKeysNeverInDescriptions() throws {
        var k = ring()
        try k.addScannedFriend(scan(alice, aliceKey))
        try k.addCrewKey(crewKey)
        var dumped = ""
        dump(k, to: &dumped)
        var dumpedEntries = ""
        dump(k.personalKeys, to: &dumpedEntries)
        let texts = [String(describing: k), String(reflecting: k), dumped, dumpedEntries,
                     String(describing: k.personalKeys), String(reflecting: k.personalKeys)]
        for key in [ownKey, aliceKey, crewKey] {
            let hex = TestHex.string(key.rawBytes)
            let b64 = key.rawBytes.base64EncodedString()
            for t in texts {
                XCTAssertFalse(t.contains(hex), t)
                XCTAssertFalse(t.contains(b64), t)
                XCTAssertFalse(t.contains(String(hex.suffix(16))), t)
            }
        }
        XCTAssertEqual(String(describing: k), "Keyring(own key: yes, friends: 1, crew keys: 1)")
    }
}
