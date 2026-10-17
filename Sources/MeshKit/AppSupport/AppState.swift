import Foundation

/// Which source the app prefers for the "my dot" location. `.node` is the default: the phone's
/// own location is opt-in.
public enum LocationPreference: String, Sendable, Codable, Equatable {
    case node, phone
}

/// A received crew text as the app keeps it for the conversation view.
public struct StoredIncomingText: Sendable, Codable, Equatable {
    public var fromNode: UInt32
    public var msgId: UInt64
    public var text: String
    public var sentAtMs: Int64
    public var receivedAtMs: Int64
    public var hopsAway: Int?
    /// The text this one answers, when it is a reply. Files from before replies have none.
    public var replyTo: Receipt?
    /// When the user saw it (phone clock); nil while unread, and in files from before read receipts.
    public var readAtMs: Int64?

    public init(
        fromNode: UInt32, msgId: UInt64, text: String, sentAtMs: Int64, receivedAtMs: Int64, hopsAway: Int? = nil,
        replyTo: Receipt? = nil, readAtMs: Int64? = nil
    ) {
        self.fromNode = fromNode
        self.msgId = msgId
        self.text = text
        self.sentAtMs = sentAtMs
        self.receivedAtMs = receivedAtMs
        self.hopsAway = hopsAway
        self.replyTo = replyTo
        self.readAtMs = readAtMs
    }

    public init(_ text: IncomingText) {
        self.init(
            fromNode: text.fromNode, msgId: text.msgId, text: text.text, sentAtMs: text.sentAtMs,
            receivedAtMs: text.receivedAtMs, hopsAway: text.hopsAway, replyTo: text.replyTo)
    }
}

public enum AppStateError: Error, Sendable, Equatable {
    /// The stored state was written by a newer version of the app. It is left untouched.
    case newerVersion(Int)
}

/// What the demo app remembers between launches, apart from the delivery queue (`DeliverySnapshot`).
/// It holds NO crew key and NO PIN: those live in `AppSecrets`. The pairing part is a
/// `PairingState`, written flat under the same keys, so the file is the one the app always wrote
/// and a host's `FilePairingStateStore` reads it.
public struct AppState: Sendable, Codable, Equatable {
    public static let currentVersion = 1
    /// Newest received texts kept.
    public static let maxIncoming = 200
    /// Most recently heard crew members kept (a crew is a handful of phones; this only bounds a hostile flood).
    public static let maxKnownMembers = 64

    public var version: Int
    /// The crew joined and the node paired with.
    public var pairing: PairingState
    public var displayName: String?
    public var locationPreference: LocationPreference
    /// Oldest first, at most `maxIncoming`.
    public private(set) var incoming: [StoredIncomingText]
    /// Whether this phone tells senders when the user has read their texts (spec 11, "Read
    /// receipts"). On by default; the engine is told at start and on change.
    public var sendReadReceipts: Bool
    /// Crew members by node number, with the last time (phone clock) an authenticated crew envelope
    /// from them passed Open and the replay window. The members the coloured tick and Message info
    /// wait for are the ones heard within 12 h (`ConversationTimeline.knownMembers`). Belongs to
    /// the crew: it starts empty for a new crew, like `incoming`.
    public private(set) var memberLastHeard: [UInt32: Int64]
    /// Field-test mode (Status tab, Logs): runs the phone's GPS next to the node to measure its
    /// accuracy. Off by default and off after leaving a crew; a file from before it loads with it off.
    public var fieldTestMode: Bool
    /// Demo/simulation mode flag. Never stored: a relaunch is always real.
    public var simulated: Bool

    /// `pairing` has no default, so this never competes with the field-by-field init below.
    public init(
        pairing: PairingState, displayName: String? = nil,
        locationPreference: LocationPreference = .node, incoming: [StoredIncomingText] = [],
        sendReadReceipts: Bool = true, memberLastHeard: [UInt32: Int64] = [:], fieldTestMode: Bool = false,
        simulated: Bool = false
    ) {
        self.version = Self.currentVersion
        self.pairing = pairing
        self.displayName = displayName
        self.locationPreference = locationPreference
        self.incoming = Array(incoming.suffix(Self.maxIncoming))
        self.sendReadReceipts = sendReadReceipts
        self.memberLastHeard = Self.capped(memberLastHeard)
        self.fieldTestMode = fieldTestMode
        self.simulated = simulated
    }

    /// The pairing field by field, so callers written before `pairing` keep compiling.
    public init(
        crewName: String? = nil, crewKeyId: UInt32? = nil, pairedPeripheralId: String? = nil,
        pairedNodeName: String? = nil, pairedNodeNum: UInt32? = nil, displayName: String? = nil,
        locationPreference: LocationPreference = .node, incoming: [StoredIncomingText] = [],
        sendReadReceipts: Bool = true, memberLastHeard: [UInt32: Int64] = [:], fieldTestMode: Bool = false,
        simulated: Bool = false
    ) {
        self.init(
            pairing: PairingState(
                crewName: crewName, crewKeyId: crewKeyId, pairedPeripheralId: pairedPeripheralId,
                pairedNodeName: pairedNodeName, pairedNodeNum: pairedNodeNum),
            displayName: displayName, locationPreference: locationPreference, incoming: incoming,
            sendReadReceipts: sendReadReceipts, memberLastHeard: memberLastHeard, fieldTestMode: fieldTestMode,
            simulated: simulated)
    }

    // Forwarding to `pairing` for callers written before it (removed with the demo port).
    public var crewName: String? {
        get { pairing.crewName }
        set { pairing.crewName = newValue }
    }
    public var crewKeyId: UInt32? {
        get { pairing.crewKeyId }
        set { pairing.crewKeyId = newValue }
    }
    /// A `BLEPeripheralID` string (a per-host id, not the node's address).
    public var pairedPeripheralId: String? {
        get { pairing.pairedPeripheralId }
        set { pairing.pairedPeripheralId = newValue }
    }
    public var pairedNodeName: String? {
        get { pairing.pairedNodeName }
        set { pairing.pairedNodeName = newValue }
    }
    public var pairedNodeNum: UInt32? {
        get { pairing.pairedNodeNum }
        set { pairing.pairedNodeNum = newValue }
    }

    /// The state after leaving a crew (or dropping a stale one): no crew name or key id, field-test
    /// mode off, and, with `clearIncoming`, the old crew's texts and member times gone. The node and
    /// the choices stay. `incoming` has a private setter, so the app cannot do this itself.
    public func leavingCrew(clearIncoming: Bool = true) -> AppState {
        AppState(
            pairing: PairingState(
                pairedPeripheralId: pairing.pairedPeripheralId, pairedNodeName: pairing.pairedNodeName,
                pairedNodeNum: pairing.pairedNodeNum),
            displayName: displayName,
            locationPreference: locationPreference, incoming: clearIncoming ? [] : incoming,
            sendReadReceipts: sendReadReceipts, memberLastHeard: clearIncoming ? [:] : memberLastHeard,
            fieldTestMode: false)
    }

    /// The pairing keys are `PairingState`'s, in the same flat object.
    private enum CodingKeys: String, CodingKey {
        case version
        case displayName, locationPreference, incoming, sendReadReceipts, memberLastHeard, fieldTestMode
    }

    /// The `maxKnownMembers` most recently heard (ties: the higher node number is kept).
    private static func capped(_ heard: [UInt32: Int64]) -> [UInt32: Int64] {
        guard heard.count > maxKnownMembers else { return heard }
        let newest = heard.sorted { ($0.value, $0.key) > ($1.value, $1.key) }.prefix(maxKnownMembers)
        return Dictionary(uniqueKeysWithValues: newest.map { ($0.key, $0.value) })
    }

    /// Rejects a version this build does not know (older than 1 or newer than `currentVersion`), so a
    /// newer file is never read half-understood, and keeps only the newest `maxIncoming` texts.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let version = try c.decode(Int.self, forKey: .version)
        guard (1...Self.currentVersion).contains(version) else {
            throw DecodingError.dataCorruptedError(
                forKey: .version, in: c, debugDescription: "unsupported app state version")
        }
        self.version = version
        pairing = try PairingState(from: decoder)
        displayName = try c.decodeIfPresent(String.self, forKey: .displayName)
        locationPreference = try c.decodeIfPresent(LocationPreference.self, forKey: .locationPreference) ?? .node
        let stored = try c.decodeIfPresent([StoredIncomingText].self, forKey: .incoming) ?? []
        for t in stored where !(0..<DeliverySnapshot.maxStoredMs).contains(t.sentAtMs)
            || !(0..<DeliverySnapshot.maxStoredMs).contains(t.receivedAtMs)
            || !(t.readAtMs.map { (0..<DeliverySnapshot.maxStoredMs).contains($0) } ?? true) {
            throw DecodingError.dataCorruptedError(
                forKey: .incoming, in: c, debugDescription: "incoming text out of range")
        }
        incoming = Array(stored.suffix(Self.maxIncoming))
        sendReadReceipts = try c.decodeIfPresent(Bool.self, forKey: .sendReadReceipts) ?? true
        // JSON object keys are strings: the node number in decimal.
        let heard = try c.decodeIfPresent([String: Int64].self, forKey: .memberLastHeard) ?? [:]
        var members: [UInt32: Int64] = [:]
        for (key, ms) in heard {
            guard let node = UInt32(key), node != 0, (0..<DeliverySnapshot.maxStoredMs).contains(ms) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .memberLastHeard, in: c, debugDescription: "member entry out of range")
            }
            members[node] = ms
        }
        memberLastHeard = Self.capped(members)
        fieldTestMode = try c.decodeIfPresent(Bool.self, forKey: .fieldTestMode) ?? false
        simulated = false
    }

    /// Without the in-memory `simulated` flag, and with the member map keyed by decimal strings.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(version, forKey: .version)
        try pairing.encodeFields(to: encoder)
        try c.encodeIfPresent(displayName, forKey: .displayName)
        try c.encode(locationPreference, forKey: .locationPreference)
        try c.encode(incoming, forKey: .incoming)
        try c.encode(sendReadReceipts, forKey: .sendReadReceipts)
        try c.encode(Dictionary(uniqueKeysWithValues: memberLastHeard.map { (String($0.key), $0.value) }), forKey: .memberLastHeard)
        try c.encode(fieldTestMode, forKey: .fieldTestMode)
    }

    /// Adds a received text. False for a duplicate `(fromNode, msgId)`: it is not shown twice.
    /// Over the cap the oldest is dropped.
    @discardableResult
    public mutating func record(_ text: IncomingText) -> Bool {
        guard !incoming.contains(where: { $0.fromNode == text.fromNode && $0.msgId == text.msgId }) else {
            return false
        }
        incoming.append(StoredIncomingText(text))
        if incoming.count > Self.maxIncoming { incoming.removeFirst(incoming.count - Self.maxIncoming) }
        return true
    }

    /// Notes that an authenticated crew envelope from `node` was accepted at `atMs` (phone clock).
    /// Keeps the latest time per node; false when nothing changed (an older or equal time, node 0, a
    /// time outside what a file may hold, or a node too old for the `maxKnownMembers` newest).
    @discardableResult
    public mutating func recordMember(node: UInt32, atMs: Int64) -> Bool {
        guard node != 0, (0..<DeliverySnapshot.maxStoredMs).contains(atMs) else { return false }
        if let known = memberLastHeard[node], known >= atMs { return false }
        memberLastHeard[node] = atMs
        memberLastHeard = Self.capped(memberLastHeard)
        return memberLastHeard[node] != nil
    }

    /// Marks a received text read at `atMs`. False when it is unknown or already read, so the caller
    /// sends a read entry only once.
    @discardableResult
    public mutating func markRead(fromNode: UInt32, msgId: UInt64, atMs: Int64) -> Bool {
        guard let index = incoming.firstIndex(where: { $0.fromNode == fromNode && $0.msgId == msgId }),
              incoming[index].readAtMs == nil else { return false }
        incoming[index].readAtMs = atMs
        return true
    }
}

/// Durable home for `AppState`.
public protocol AppStateStore: Sendable {
    /// `nil` when nothing is stored. Throws when the state cannot be read now, or is from a newer
    /// app (`AppStateError.newerVersion`): the caller must then not save over it.
    func load() async throws -> AppState?
    func save(_ state: AppState) async throws
}

public actor InMemoryAppStateStore: AppStateStore {
    public private(set) var state: AppState?
    public private(set) var saveCount = 0

    public init(state: AppState? = nil) {
        self.state = state
    }

    public func load() async throws -> AppState? { state }

    public func save(_ state: AppState) async throws {
        self.state = state
        saveCount += 1
    }
}

/// One JSON file through `AtomicJSONFile`: owner-only (0600) atomic writes, a file that reads but
/// does not decode is moved to `<name>.corrupt-<ms>` (newest `keptCorruptFiles` kept) and treated as
/// empty, a file that cannot be read throws. A file from a NEWER version is neither moved nor
/// overwritten: `load` and `save` throw `newerVersion`.
public actor FileAppStateStore: AppStateStore {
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

    public func load() async throws -> AppState? {
        guard let data = try file.read() else { return nil }
        if let version = Self.declaredVersion(data), version > AppState.currentVersion {
            throw AppStateError.newerVersion(version)
        }
        do {
            return try JSONDecoder().decode(AppState.self, from: data)
        } catch {
            file.quarantine()
            return nil
        }
    }

    public func save(_ state: AppState) async throws {
        // Re-checked on every save: a newer build may have written the file since `load`.
        if let data = try file.read(), let version = Self.declaredVersion(data), version > AppState.currentVersion {
            throw AppStateError.newerVersion(version)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try file.write(encoder.encode(state))
    }
}
