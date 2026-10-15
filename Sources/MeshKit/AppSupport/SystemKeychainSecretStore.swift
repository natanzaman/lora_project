import Foundation
import Security

/// The four `SecItem*` calls the store makes, behind a seam so tests check the exact queries
/// without touching the real Keychain.
protocol KeychainAPI: Sendable {
    func copyMatching(_ query: [String: Any]) -> (status: OSStatus, result: AnyObject?)
    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus
    func add(_ attributes: [String: Any]) -> OSStatus
    func delete(_ query: [String: Any]) -> OSStatus
}

/// The real Keychain.
struct SystemKeychainAPI: KeychainAPI {
    func copyMatching(_ query: [String: Any]) -> (status: OSStatus, result: AnyObject?) {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        return (status, result)
    }

    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus {
        SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
    }

    func add(_ attributes: [String: Any]) -> OSStatus {
        SecItemAdd(attributes as CFDictionary, nil)
    }

    func delete(_ query: [String: Any]) -> OSStatus {
        SecItemDelete(query as CFDictionary)
    }
}

/// `SecretStore` on the system Keychain: generic passwords, readable after the first unlock, never
/// synced (`...ThisDeviceOnly`: items may sit in an encrypted backup but cannot be restored to
/// another device; on macOS, without `kSecUseDataProtectionKeychain`, they go to the login keychain).
/// One `service` per run mode, so a simulated run cannot read or wipe the real crew invite or PIN.
///
/// The queries match the demo app's earlier private store exactly, so items it already saved on a
/// phone stay readable. Named so an app's own `KeychainSecretStore` keeps compiling next to it.
/// Errors carry only the `OSStatus` number: never the account's value.
public struct SystemKeychainSecretStore: SecretStore {
    public struct KeychainError: Error, Sendable, Equatable, CustomStringConvertible {
        public var status: OSStatus
        public var description: String { "Keychain error \(status)" }

        public init(status: OSStatus) {
            self.status = status
        }
    }

    public let service: String
    private let api: any KeychainAPI

    public init(service: String) {
        self.init(service: service, api: SystemKeychainAPI())
    }

    init(service: String, api: any KeychainAPI) {
        self.service = service
        self.api = api
    }

    private func baseQuery(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    public func get(_ account: String) async throws -> Data? {
        var query = baseQuery(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let (status, result) = api.copyMatching(query)
        switch status {
        case errSecSuccess: return result as? Data
        case errSecItemNotFound: return nil
        default: throw KeychainError(status: status)
        }
    }

    /// Update first, add only when missing: the accessibility class is set once, on add.
    public func set(_ data: Data, for account: String) async throws {
        let status = api.update(baseQuery(account), attributes: [kSecValueData as String: data])
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw KeychainError(status: status) }
        var add = baseQuery(account)
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let addStatus = api.add(add)
        guard addStatus == errSecSuccess else { throw KeychainError(status: addStatus) }
    }

    /// Idempotent: removing what is not there succeeds.
    public func remove(_ account: String) async throws {
        let status = api.delete(baseQuery(account))
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
    }

    /// Everything under this service (a simulated run's reset). Never call it on the real service.
    public func removeEverything() throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
        ]
        let status = api.delete(query)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
    }
}
