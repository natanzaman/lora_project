import Foundation

/// Where the app keeps secrets (the crew invite, node PINs). `SystemKeychainSecretStore` is the Keychain-backed
/// store; `InMemorySecretStore` is for tests and previews. Accounts are plain names, never secrets.
public protocol SecretStore: Sendable {
    func get(_ account: String) async throws -> Data?
    func set(_ data: Data, for account: String) async throws
    func remove(_ account: String) async throws
}

/// For tests and previews. Never prints what it holds.
public actor InMemorySecretStore: SecretStore, CustomStringConvertible, CustomReflectable {
    private var items: [String: Data] = [:]

    public init() {}

    public func get(_ account: String) async throws -> Data? { items[account] }
    public func set(_ data: Data, for account: String) async throws { items[account] = data }
    public func remove(_ account: String) async throws { items[account] = nil }

    /// Accounts only, for tests that check what was written where.
    public func accounts() -> [String] { items.keys.sorted() }

    public nonisolated var description: String { "InMemorySecretStore" }
    public nonisolated var customMirror: Mirror { Mirror(self, children: [], displayStyle: .class) }
}

public enum AppSecretsError: Error, Sendable, Equatable {
    /// What is stored does not parse any more (never says what it was).
    case corrupt
}

/// The crew invite (it holds the crew key) and the per-node BLE PIN, on top of a `SecretStore`.
/// Nothing printed from this type, its errors or its mirror shows a key or a PIN.
public struct AppSecrets: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    static let inviteAccount = "crew.invite"
    static let indexAccount = "node.pin.index"
    static func pinAccount(_ node: UInt32) -> String { "node.pin." + String(node, radix: 16) }

    private let store: SecretStore

    public init(store: SecretStore) {
        self.store = store
    }

    public func saveInvite(_ invite: CrewInvite) async throws {
        // `encoded()` re-checks the name; the stored form is the QR payload, which parses back fully.
        try await store.set(Data(try invite.encoded().utf8), for: Self.inviteAccount)
    }

    /// `nil` when none is saved; `AppSecretsError.corrupt` when what is saved no longer parses.
    public func loadInvite() async throws -> CrewInvite? {
        guard let data = try await store.get(Self.inviteAccount) else { return nil }
        guard let text = String(data: data, encoding: .utf8), let invite = try? CrewInvite(parsing: text) else {
            throw AppSecretsError.corrupt
        }
        return invite
    }

    /// Same rules as the node configuration (spec 13.2): `NodeConfigError.badPin` otherwise.
    public func savePIN(_ pin: Int, forNode node: UInt32) async throws {
        try NodeConfigOptions(blePin: pin).validate()
        // The index goes first: a PIN is never stored without `removeAll` knowing about it.
        try await store.set(Data(Self.encodeIndex(try await pinNodes().union([node])).utf8), for: Self.indexAccount)
        try await store.set(Data(String(pin).utf8), for: Self.pinAccount(node))
    }

    public func loadPIN(forNode node: UInt32) async throws -> Int? {
        guard let data = try await store.get(Self.pinAccount(node)) else { return nil }
        guard let text = String(data: data, encoding: .utf8), let pin = Int(text),
              (try? NodeConfigOptions(blePin: pin).validate()) != nil else { throw AppSecretsError.corrupt }
        return pin
    }

    public func removePIN(forNode node: UInt32) async throws {
        try await store.remove(Self.pinAccount(node))
        try await store.set(Data(Self.encodeIndex(try await pinNodes().subtracting([node])).utf8), for: Self.indexAccount)
    }

    /// Leaving a crew (P3-11): only the invite goes. The node keeps its PIN when the app leaves, and
    /// after a forgotten Bluetooth bond a fresh pairing needs it, so the saved PINs stay.
    public func removeInvite() async throws {
        try await store.remove(Self.inviteAccount)
    }

    /// The invite and every PIN saved through this type (the store has no listing, so an index of
    /// node numbers, which are not secret, is kept next to them).
    public func removeAll() async throws {
        let nodes = try await pinNodes()
        try await store.remove(Self.inviteAccount)
        for node in nodes { try await store.remove(Self.pinAccount(node)) }
        try await store.remove(Self.indexAccount)
    }

    /// Unreadable parts of the index are skipped: it only serves `removeAll`, and a bad one must
    /// not block saving a PIN or forgetting the crew.
    private func pinNodes() async throws -> Set<UInt32> {
        guard let data = try await store.get(Self.indexAccount) else { return [] }
        let text = String(decoding: data, as: UTF8.self)
        return Set(text.split(separator: ",").compactMap { UInt32($0, radix: 16) })
    }

    private static func encodeIndex(_ nodes: Set<UInt32>) -> String {
        nodes.sorted().map { String($0, radix: 16) }.joined(separator: ",")
    }

    public var description: String { "AppSecrets(<redacted>)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}
