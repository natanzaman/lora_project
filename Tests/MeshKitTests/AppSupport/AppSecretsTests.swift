import XCTest
@testable import MeshKit

final class AppSecretsTests: XCTestCase {
    /// A recognisable fake: never a real PIN.
    private let digits = 731_942
    private let fakeKey = try! CrewKey(bytes: Data(repeating: 0x42, count: 32))

    private func invite() -> CrewInvite { CrewInvite(crewKey: fakeKey, crewName: "Test Crew") }

    func testInviteRoundTrip() async throws {
        let secrets = AppSecrets(store: InMemorySecretStore())
        let none = try await secrets.loadInvite()
        XCTAssertNil(none)
        try await secrets.saveInvite(invite())
        let loaded = try await secrets.loadInvite()
        XCTAssertEqual(loaded, invite())
    }

    func testPINRoundTripPerNode() async throws {
        let secrets = AppSecrets(store: InMemorySecretStore())
        try await secrets.savePIN(digits, forNode: 0xAB)
        try await secrets.savePIN(digits + 1, forNode: 0xCD)
        let a = try await secrets.loadPIN(forNode: 0xAB)
        let b = try await secrets.loadPIN(forNode: 0xCD)
        let c = try await secrets.loadPIN(forNode: 0xEF)
        XCTAssertEqual(a, digits)
        XCTAssertEqual(b, digits + 1)
        XCTAssertNil(c)
        try await secrets.removePIN(forNode: 0xAB)
        let gone = try await secrets.loadPIN(forNode: 0xAB)
        XCTAssertNil(gone)
    }

    func testBadPINsAreRefusedAndNothingIsStored() async throws {
        let store = InMemorySecretStore()
        let secrets = AppSecrets(store: store)
        for bad in [123_456, 99_999, 1_000_000, 0, -731_942] {
            do {
                try await secrets.savePIN(bad, forNode: 1)
                XCTFail("accepted \(bad)")
            } catch {
                XCTAssertEqual(error as? NodeConfigError, .badPin)
            }
        }
        let accounts = await store.accounts()
        XCTAssertTrue(accounts.isEmpty)
    }

    func testRemoveAllForgetsTheInviteAndEveryPIN() async throws {
        let store = InMemorySecretStore()
        let secrets = AppSecrets(store: store)
        try await secrets.saveInvite(invite())
        try await secrets.savePIN(digits, forNode: 1)
        try await secrets.savePIN(digits, forNode: 2)
        try await secrets.removePIN(forNode: 2)
        try await secrets.savePIN(digits, forNode: 3)
        try await secrets.removeAll()
        let accounts = await store.accounts()
        XCTAssertTrue(accounts.isEmpty, "\(accounts)")
        let invite = try await secrets.loadInvite()
        XCTAssertNil(invite)
    }

    /// P3-11: leaving a crew drops the invite only; the node keeps its PIN, so the phone does too.
    func testRemoveInviteKeepsEveryPIN() async throws {
        let store = InMemorySecretStore()
        let secrets = AppSecrets(store: store)
        try await secrets.saveInvite(invite())
        try await secrets.savePIN(digits, forNode: 1)
        try await secrets.savePIN(digits + 1, forNode: 2)
        try await secrets.removeInvite()
        let invite = try await secrets.loadInvite()
        XCTAssertNil(invite)
        let a = try await secrets.loadPIN(forNode: 1)
        let b = try await secrets.loadPIN(forNode: 2)
        XCTAssertEqual(a, digits)
        XCTAssertEqual(b, digits + 1)
        // The index survives too, so a later removeAll still finds the PINs.
        try await secrets.removeAll()
        let accounts = await store.accounts()
        XCTAssertTrue(accounts.isEmpty, "\(accounts)")
    }

    func testCorruptStoredValuesThrowCorrupt() async throws {
        let store = InMemorySecretStore()
        let secrets = AppSecrets(store: store)
        try await store.set(Data("not an invite".utf8), for: AppSecrets.inviteAccount)
        try await store.set(Data("123456".utf8), for: AppSecrets.pinAccount(1))
        try await store.set(Data("xyz".utf8), for: AppSecrets.pinAccount(2))
        do {
            _ = try await secrets.loadInvite()
            XCTFail("expected corrupt")
        } catch { XCTAssertEqual(error as? AppSecretsError, .corrupt) }
        for node: UInt32 in [1, 2] {
            do {
                _ = try await secrets.loadPIN(forNode: node)
                XCTFail("expected corrupt")
            } catch { XCTAssertEqual(error as? AppSecretsError, .corrupt) }
        }
    }

    func testNothingPrintedShowsAKeyOrAPIN() async throws {
        let store = InMemorySecretStore()
        let secrets = AppSecrets(store: store)
        try await secrets.saveInvite(invite())
        try await secrets.savePIN(digits, forNode: 7)
        let encoded = try invite().encoded()
        let keyPart = try XCTUnwrap(encoded.components(separatedBy: "&k=").last?.components(separatedBy: "&").first)
        var errors: [Error] = [AppSecretsError.corrupt]
        do { try await secrets.savePIN(123_456, forNode: 1) } catch { errors.append(error) }

        var texts = [String(describing: secrets), String(reflecting: secrets), String(describing: store)]
        var dumped = ""
        dump(secrets, to: &dumped)
        dump(store, to: &dumped)
        texts.append(dumped)
        for e in errors {
            texts.append(String(describing: e))
            texts.append(String(reflecting: e))
            dump(e, to: &dumped)
        }
        texts.append(dumped)
        for text in texts {
            XCTAssertFalse(text.contains(String(digits)), text)
            XCTAssertFalse(text.contains(keyPart), text)
            XCTAssertFalse(text.contains("festymesh"), text)
        }
    }
}
