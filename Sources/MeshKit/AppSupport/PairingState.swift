import Foundation

/// Flat keys in `app-state.json`: `AppState` encodes and decodes the same five through this type,
/// so the demo's file and a host's lean file cannot drift apart.
extension PairingState: Codable {
    private enum CodingKeys: String, CodingKey {
        case version, crewName, crewKeyId, pairedPeripheralId, pairedNodeName, pairedNodeNum
    }

    /// Rejects a version this build does not know (as `AppState` does) and ignores every other key,
    /// so the demo's full file loads as its pairing.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let version = try c.decode(Int.self, forKey: .version)
        guard (1...Self.currentVersion).contains(version) else {
            throw DecodingError.dataCorruptedError(
                forKey: .version, in: c, debugDescription: "unsupported pairing state version")
        }
        self.init(
            crewName: try c.decodeIfPresent(String.self, forKey: .crewName),
            crewKeyId: try c.decodeIfPresent(UInt32.self, forKey: .crewKeyId),
            pairedPeripheralId: try c.decodeIfPresent(String.self, forKey: .pairedPeripheralId),
            pairedNodeName: try c.decodeIfPresent(String.self, forKey: .pairedNodeName),
            pairedNodeNum: try c.decodeIfPresent(UInt32.self, forKey: .pairedNodeNum))
    }

    /// `version` plus the keys that are set; nil keys are left out, as `AppState` always did.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(Self.currentVersion, forKey: .version)
        try encodeFields(to: encoder)
    }

    /// The five keys without `version`, for `AppState`, which writes its own version line into the
    /// same flat object.
    func encodeFields(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(crewName, forKey: .crewName)
        try c.encodeIfPresent(crewKeyId, forKey: .crewKeyId)
        try c.encodeIfPresent(pairedPeripheralId, forKey: .pairedPeripheralId)
        try c.encodeIfPresent(pairedNodeName, forKey: .pairedNodeName)
        try c.encodeIfPresent(pairedNodeNum, forKey: .pairedNodeNum)
    }
}

/// `PairingState` in one JSON file, with `FileAppStateStore`'s policy word for word: owner-only
/// (0600) atomic writes through `AtomicJSONFile`; a file that reads but does not decode is moved to
/// `<name>.corrupt-<ms>` (newest `keptCorruptFiles` kept) and loads as nil; a file that cannot be
/// read throws. A file from a NEWER version is neither moved nor overwritten: `load` and `save`
/// throw `AppStateError.newerVersion`. It may point at the demo's `app-state.json`: it reads the
/// pairing out of the full file, but a save writes only the pairing keys.
public actor FilePairingStateStore: PairingStateStore {
    public static let keptCorruptFiles = AtomicJSONFile.defaultKeptCorruptFiles

    public let url: URL
    private let file: AtomicJSONFile

    public init(url: URL, clock: MeshClock = SystemClock()) {
        self.url = url
        self.file = AtomicJSONFile(url: url, clock: clock, keptCorruptFiles: Self.keptCorruptFiles)
    }

    private struct VersionProbe: Decodable { var version: Int }

    /// The version `data` declares; nil when it does not say.
    private static func declaredVersion(_ data: Data) -> Int? {
        (try? JSONDecoder().decode(VersionProbe.self, from: data))?.version
    }

    public func load() async throws -> PairingState? {
        guard let data = try file.read() else { return nil }
        if let version = Self.declaredVersion(data), version > PairingState.currentVersion {
            throw AppStateError.newerVersion(version)
        }
        do {
            return try JSONDecoder().decode(PairingState.self, from: data)
        } catch {
            file.quarantine()
            return nil
        }
    }

    public func save(_ state: PairingState) async throws {
        // Re-checked on every save: a newer build may have written the file since `load`.
        if let data = try file.read(), let version = Self.declaredVersion(data), version > PairingState.currentVersion {
            throw AppStateError.newerVersion(version)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try file.write(encoder.encode(state))
    }
}
