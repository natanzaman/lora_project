#if DEBUG
import Foundation
import MeshKit
import Security

/// The simulated run's secrets (fake keys and PINs only): the Keychain under the simulated service,
/// falling back to memory when the build is unsigned (`CODE_SIGNING_ALLOWED=NO` builds get
/// `errSecMissingEntitlement` from the Simulator's Keychain). The fallback lasts for the process
/// only and is never used by a real run.
actor SimulatedSecretStore: SecretStore {
    private let keychain: SystemKeychainSecretStore
    private let memory = InMemorySecretStore()
    private var useMemory = false

    init(keychain: SystemKeychainSecretStore) {
        self.keychain = keychain
    }

    func get(_ account: String) async throws -> Data? {
        if !useMemory {
            do { return try await keychain.get(account) } catch { try fallBack(error) }
        }
        return try await memory.get(account)
    }

    func set(_ data: Data, for account: String) async throws {
        if !useMemory {
            do { return try await keychain.set(data, for: account) } catch { try fallBack(error) }
        }
        try await memory.set(data, for: account)
    }

    func remove(_ account: String) async throws {
        if !useMemory {
            do { return try await keychain.remove(account) } catch { try fallBack(error) }
        }
        try await memory.remove(account)
    }

    private func fallBack(_ error: Error) throws {
        guard let failure = error as? SystemKeychainSecretStore.KeychainError, failure.status == errSecMissingEntitlement else {
            throw error
        }
        useMemory = true
    }
}
#endif
