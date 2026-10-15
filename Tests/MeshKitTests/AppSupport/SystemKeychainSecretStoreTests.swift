import Foundation
import Security
import XCTest
@testable import MeshKit

/// Records every `SecItem*` call and answers with scripted statuses, so the exact queries the store
/// sends can be checked without touching the real Keychain.
private final class FakeKeychainAPI: KeychainAPI, @unchecked Sendable {
    enum Call: Equatable {
        case copyMatching(NSDictionary)
        case update(NSDictionary, NSDictionary)
        case add(NSDictionary)
        case delete(NSDictionary)
    }

    private let lock = NSLock()
    private var _calls: [Call] = []
    var copyStatus: OSStatus = errSecSuccess
    var copyResult: AnyObject?
    var updateStatus: OSStatus = errSecSuccess
    var addStatus: OSStatus = errSecSuccess
    var deleteStatus: OSStatus = errSecSuccess

    var calls: [Call] { lock.withLock { _calls } }

    private func record(_ call: Call) { lock.withLock { _calls.append(call) } }

    func copyMatching(_ query: [String: Any]) -> (status: OSStatus, result: AnyObject?) {
        record(.copyMatching(query as NSDictionary))
        return lock.withLock { (copyStatus, copyResult) }
    }

    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus {
        record(.update(query as NSDictionary, attributes as NSDictionary))
        return lock.withLock { updateStatus }
    }

    func add(_ attributes: [String: Any]) -> OSStatus {
        record(.add(attributes as NSDictionary))
        return lock.withLock { addStatus }
    }

    func delete(_ query: [String: Any]) -> OSStatus {
        record(.delete(query as NSDictionary))
        return lock.withLock { deleteStatus }
    }
}

final class SystemKeychainSecretStoreTests: XCTestCase {
    private let service = "test.meshkit.fake-service"
    private let account = "fake-account"
    /// Obviously fake bytes, never a real secret.
    private let payload = Data("not-a-secret".utf8)

    private func makeStore() -> (SystemKeychainSecretStore, FakeKeychainAPI) {
        let api = FakeKeychainAPI()
        return (SystemKeychainSecretStore(service: service, api: api), api)
    }

    private func base() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    // MARK: get

    func testGetSendsExactQueryAndReturnsData() async throws {
        let (store, api) = makeStore()
        api.copyResult = payload as NSData
        let value = try await store.get(account)
        XCTAssertEqual(value, payload)
        var expected = base()
        expected[kSecReturnData as String] = true
        expected[kSecMatchLimit as String] = kSecMatchLimitOne
        XCTAssertEqual(api.calls, [.copyMatching(expected as NSDictionary)])
    }

    func testGetQueryHasNoAccessibleAttribute() async throws {
        let (store, api) = makeStore()
        api.copyResult = payload as NSData
        _ = try await store.get(account)
        guard case .copyMatching(let query) = api.calls.first else { return XCTFail("no query") }
        XCTAssertNil(query[kSecAttrAccessible as String])
    }

    func testGetReturnsNilWhenNotFound() async throws {
        let (store, api) = makeStore()
        api.copyStatus = errSecItemNotFound
        let value = try await store.get(account)
        XCTAssertNil(value)
    }

    func testGetThrowsStatusOnOtherFailure() async {
        let (store, api) = makeStore()
        api.copyStatus = errSecInteractionNotAllowed
        do {
            _ = try await store.get(account)
            XCTFail("expected a throw")
        } catch {
            XCTAssertEqual(error as? SystemKeychainSecretStore.KeychainError, .init(status: errSecInteractionNotAllowed))
        }
    }

    // MARK: set

    func testSetUpdatesWhenPresentWithoutAdding() async throws {
        let (store, api) = makeStore()
        try await store.set(payload, for: account)
        let attributes: [String: Any] = [kSecValueData as String: payload]
        XCTAssertEqual(api.calls, [.update(base() as NSDictionary, attributes as NSDictionary)])
    }

    func testSetAddsWithAccessibilityWhenNotFound() async throws {
        let (store, api) = makeStore()
        api.updateStatus = errSecItemNotFound
        try await store.set(payload, for: account)
        var add = base()
        add[kSecValueData as String] = payload
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let attributes: [String: Any] = [kSecValueData as String: payload]
        XCTAssertEqual(api.calls, [
            .update(base() as NSDictionary, attributes as NSDictionary),
            .add(add as NSDictionary),
        ])
    }

    func testSetThrowsOnOtherUpdateStatusWithoutAdding() async {
        let (store, api) = makeStore()
        api.updateStatus = errSecInteractionNotAllowed
        do {
            try await store.set(payload, for: account)
            XCTFail("expected a throw")
        } catch {
            XCTAssertEqual(error as? SystemKeychainSecretStore.KeychainError, .init(status: errSecInteractionNotAllowed))
        }
        XCTAssertEqual(api.calls.count, 1)
    }

    func testSetThrowsOnAddFailure() async {
        let (store, api) = makeStore()
        api.updateStatus = errSecItemNotFound
        api.addStatus = errSecDuplicateItem
        do {
            try await store.set(payload, for: account)
            XCTFail("expected a throw")
        } catch {
            XCTAssertEqual(error as? SystemKeychainSecretStore.KeychainError, .init(status: errSecDuplicateItem))
        }
    }

    // MARK: remove

    func testRemoveSendsExactQuery() async throws {
        let (store, api) = makeStore()
        try await store.remove(account)
        XCTAssertEqual(api.calls, [.delete(base() as NSDictionary)])
    }

    func testRemoveIsIdempotentWhenNotFound() async throws {
        let (store, api) = makeStore()
        api.deleteStatus = errSecItemNotFound
        try await store.remove(account)
    }

    func testRemoveThrowsOnOtherStatus() async {
        let (store, api) = makeStore()
        api.deleteStatus = errSecInteractionNotAllowed
        do {
            try await store.remove(account)
            XCTFail("expected a throw")
        } catch {
            XCTAssertEqual(error as? SystemKeychainSecretStore.KeychainError, .init(status: errSecInteractionNotAllowed))
        }
    }

    // MARK: removeEverything

    func testRemoveEverythingDeletesByServiceOnly() throws {
        let (store, api) = makeStore()
        try store.removeEverything()
        let expected: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
        ]
        XCTAssertEqual(api.calls, [.delete(expected as NSDictionary)])
    }

    func testRemoveEverythingIsIdempotentAndThrowsOnOtherStatus() throws {
        let (store, api) = makeStore()
        api.deleteStatus = errSecItemNotFound
        try store.removeEverything()
        api.deleteStatus = errSecInteractionNotAllowed
        XCTAssertThrowsError(try store.removeEverything()) { error in
            XCTAssertEqual(error as? SystemKeychainSecretStore.KeychainError, .init(status: errSecInteractionNotAllowed))
        }
    }

    // MARK: error text

    func testErrorDescriptionCarriesOnlyTheStatus() async {
        let (store, api) = makeStore()
        api.updateStatus = errSecInteractionNotAllowed
        do {
            try await store.set(payload, for: account)
            XCTFail("expected a throw")
        } catch {
            let texts = [String(describing: error), "\(error)", String(reflecting: error), error.localizedDescription]
            for text in texts {
                XCTAssertFalse(text.contains(account), text)
                XCTAssertFalse(text.contains("not-a-secret"), text)
            }
            XCTAssertEqual(String(describing: error), "Keychain error \(errSecInteractionNotAllowed)")
        }
    }

    // MARK: live (opt-in, never in the gate)

    /// Real Keychain round trip under a throwaway service. Off unless `MESHKIT_KEYCHAIN_TESTS=1`.
    func testLiveRoundTripOptIn() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MESHKIT_KEYCHAIN_TESTS"] == "1")
        let store = SystemKeychainSecretStore(service: "test.meshkit.live.\(UUID().uuidString)")
        defer { try? store.removeEverything() }
        let before = try await store.get(account)
        XCTAssertNil(before)
        try await store.set(payload, for: account)
        let first = try await store.get(account)
        XCTAssertEqual(first, payload)
        try await store.set(Data("still-not-a-secret".utf8), for: account)
        let second = try await store.get(account)
        XCTAssertEqual(second, Data("still-not-a-secret".utf8))
        try await store.remove(account)
        try await store.remove(account)
        let after = try await store.get(account)
        XCTAssertNil(after)
        try store.removeEverything()
    }
}
