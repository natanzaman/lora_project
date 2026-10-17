import Foundation

/// What a phone host must remember about its pairing between launches: the crew it joined and the
/// node it paired with. It holds NO crew key and NO PIN (those live in `AppSecrets`); `crewKeyId`
/// only lets the host notice that the Keychain no longer matches. `Codable` and the file store are
/// in `PairingState.swift`.
public struct PairingState: Sendable, Equatable {
    /// Same line as `AppState.currentVersion`: both read and write the same `app-state.json`.
    public static let currentVersion = 1

    public var crewName: String?
    public var crewKeyId: UInt32?
    /// A `BLEPeripheralID` string (a per-host id, not the node's address).
    public var pairedPeripheralId: String?
    public var pairedNodeName: String?
    public var pairedNodeNum: UInt32?

    public init(
        crewName: String? = nil, crewKeyId: UInt32? = nil, pairedPeripheralId: String? = nil,
        pairedNodeName: String? = nil, pairedNodeNum: UInt32? = nil
    ) {
        self.crewName = crewName
        self.crewKeyId = crewKeyId
        self.pairedPeripheralId = pairedPeripheralId
        self.pairedNodeName = pairedNodeName
        self.pairedNodeNum = pairedNodeNum
    }
}

/// Durable home for `PairingState`, with `AppStateStore`'s contract.
public protocol PairingStateStore: Sendable {
    /// `nil` when nothing is stored. Throws when the state cannot be read now, or is from a newer
    /// app (`AppStateError.newerVersion`): the caller must then not save over it.
    func load() async throws -> PairingState?
    func save(_ state: PairingState) async throws
}

public actor InMemoryPairingStateStore: PairingStateStore {
    public private(set) var state: PairingState?
    public private(set) var saveCount = 0

    public init(state: PairingState? = nil) {
        self.state = state
    }

    public func load() async throws -> PairingState? { state }

    public func save(_ state: PairingState) async throws {
        self.state = state
        saveCount += 1
    }
}
