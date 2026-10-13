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

/// What the app remembers between launches, apart from the delivery queue (`DeliverySnapshot`).
/// It holds NO crew key and NO PIN: those live in `AppSecrets`. `crewKeyId` only lets the app
/// notice that the Keychain no longer matches.
public struct AppState: Sendable, Codable, Equatable {
    public static let currentVersion = 1
    /// Newest received texts kept.
    public static let maxIncoming = 200
    /// Most recently heard crew members kept (a crew is a handful of phones; this only bounds a hostile flood).
    public static let maxKnownMembers = 64

    public var version: Int
    public var crewName: String?
    public var crewKeyId: UInt32?
    /// A `BLEPeripheralID` string (a per-host id, not the node's address).
    public var pairedPeripheralId: String?
    public var pairedNodeName: String?
    public var pairedNodeNum: UInt32?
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

    public init(
        crewName: String? = nil, crewKeyId: UInt32? = nil, pairedPeripheralId: String? = nil,
        pairedNodeName: String? = nil, pairedNodeNum: UInt32? = nil, displayName: String? = nil,
        locationPreference: LocationPreference = .node, incoming: [StoredIncomingText] = [],
        sendReadReceipts: Bool = true, memberLastHeard: [UInt32: Int64] = [:], fieldTestMode: Bool = false,
        simulated: Bool = false
    ) {
        self.version = Self.currentVersion
        self.crewName = crewName
        self.crewKeyId = crewKeyId
        self.pairedPeripheralId = pairedPeripheralId
        self.pairedNodeName = pairedNodeName
        self.pairedNodeNum = pairedNodeNum
        self.displayName = displayName
        self.locationPreference = locationPreference
        self.incoming = Array(incoming.suffix(Self.maxIncoming))
        self.sendReadReceipts = sendReadReceipts
        self.memberLastHeard = Self.capped(memberLastHeard)
        self.fieldTestMode = fieldTestMode
        self.simulated = simulated
    }

    /// The state after leaving a crew (or dropping a stale one): no crew name or key id, field-test
    /// mode off, and, with `clearIncoming`, the old crew's texts and member times gone. The node and
    /// the choices stay. `incoming` has a private setter, so the app cannot do this itself.
    public func leavingCrew(clearIncoming: Bool = true) -> AppState {
        AppState(
            crewName: nil, crewKeyId: nil, pairedPeripheralId: pairedPeripheralId,
            pairedNodeName: pairedNodeName, pairedNodeNum: pairedNodeNum, displayName: displayName,
            locationPreference: locationPreference, incoming: clearIncoming ? [] : incoming,
            sendReadReceipts: sendReadReceipts, memberLastHeard: clearIncoming ? [:] : memberLastHeard,
            fieldTestMode: false)
    }

    private enum CodingKeys: String, CodingKey {
        case version, crewName, crewKeyId, pairedPeripheralId, pairedNodeName, pairedNodeNum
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
        crewName = try c.decodeIfPresent(String.self, forKey: .crewName)
        crewKeyId = try c.decodeIfPresent(UInt32.self, forKey: .crewKeyId)
        pairedPeripheralId = try c.decodeIfPresent(String.self, forKey: .pairedPeripheralId)
        pairedNodeName = try c.decodeIfPresent(String.self, forKey: .pairedNodeName)
        pairedNodeNum = try c.decodeIfPresent(UInt32.self, forKey: .pairedNodeNum)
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
        try c.encodeIfPresent(crewName, forKey: .crewName)
        try c.encodeIfPresent(crewKeyId, forKey: .crewKeyId)
        try c.encodeIfPresent(pairedPeripheralId, forKey: .pairedPeripheralId)
        try c.encodeIfPresent(pairedNodeName, forKey: .pairedNodeName)
        try c.encodeIfPresent(pairedNodeNum, forKey: .pairedNodeNum)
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

/// One JSON file, written atomically with the same rules as `FileDeliveryStore`: owner-only
/// (0600), a file that reads but does not decode is moved to `<name>.corrupt-<ms>` (newest
/// `keptCorruptFiles` kept) and treated as empty, a file that cannot be read throws. A file from a
/// NEWER version is neither moved nor overwritten: `load` and `save` throw `newerVersion`.
public actor FileAppStateStore: AppStateStore {
    public static let keptCorruptFiles = 3

    public let url: URL
    private let clock: MeshClock

    public init(url: URL, clock: MeshClock = SystemClock()) {
        self.url = url
        self.clock = clock
    }

    private struct VersionProbe: Decodable { var version: Int }

    /// The version a readable file declares; nil when it is missing or does not say.
    private func storedVersion() throws -> Int? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        return (try? JSONDecoder().decode(VersionProbe.self, from: data))?.version
    }

    public func load() async throws -> AppState? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        if let version = (try? JSONDecoder().decode(VersionProbe.self, from: data))?.version,
           version > AppState.currentVersion {
            throw AppStateError.newerVersion(version)
        }
        do {
            return try JSONDecoder().decode(AppState.self, from: data)
        } catch {
            moveAside()
            return nil
        }
    }

    public func save(_ state: AppState) async throws {
        if let version = try storedVersion(), version > AppState.currentVersion {
            throw AppStateError.newerVersion(version)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(state)
        let directory = url.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        try Self.writeOwnerOnly(data, to: url)
    }

    /// Temp file created 0600 next to `url`, synced, then renamed over it (atomic replace).
    private static func writeOwnerOnly(_ data: Data, to url: URL) throws {
        let temp = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).tmp-\(UUID().uuidString)")
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw posixError() }
        var isOpen = true
        do {
            guard fchmod(fd, 0o600) == 0 else { throw posixError() }
            #if os(iOS) || os(tvOS) || os(watchOS) || os(visionOS)
            try FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: temp.path)
            #endif
            try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                var offset = 0
                while offset < raw.count {
                    let n = write(fd, raw.baseAddress! + offset, raw.count - offset)
                    if n < 0 {
                        if errno == EINTR { continue }
                        throw posixError()
                    }
                    offset += n
                }
            }
            guard fsync(fd) == 0 else { throw posixError() }
            isOpen = false
            guard close(fd) == 0 else { throw posixError() }
            guard rename(temp.path, url.path) == 0 else { throw posixError() }
        } catch {
            if isOpen { close(fd) }
            unlink(temp.path)
            throw error
        }
    }

    private static func posixError() -> Error {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    private func moveAside() {
        let fm = FileManager.default
        let directory = url.deletingLastPathComponent()
        let base = url.lastPathComponent + ".corrupt-\(clock.nowMs())"
        var aside = directory.appendingPathComponent(base)
        var n = 1
        while fm.fileExists(atPath: aside.path) {
            aside = directory.appendingPathComponent("\(base)-\(n)")
            n += 1
        }
        do {
            try fm.moveItem(at: url, to: aside)
        } catch {
            try? fm.copyItem(at: url, to: aside)
        }
        chmod(aside.path, 0o600)
        pruneCorruptFiles()
    }

    /// Keeps the newest `keptCorruptFiles` quarantined files.
    private func pruneCorruptFiles() {
        let fm = FileManager.default
        let directory = url.deletingLastPathComponent()
        let prefix = url.lastPathComponent + ".corrupt-"
        guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else { return }
        let ours: [(ms: Int64, n: Int, name: String)] = names.compactMap { name in
            guard name.hasPrefix(prefix) else { return nil }
            let parts = name.dropFirst(prefix.count).split(separator: "-", omittingEmptySubsequences: false)
            guard let ms = parts.first.flatMap({ Int64($0) }), parts.count <= 2 else { return nil }
            let n = parts.count == 2 ? Int(parts[1]) : 0
            guard let n else { return nil }
            return (ms, n, name)
        }
        let oldestFirst = ours.sorted { ($0.ms, $0.n) < ($1.ms, $1.n) }
        for old in oldestFirst.dropLast(Self.keptCorruptFiles) {
            try? fm.removeItem(at: directory.appendingPathComponent(old.name))
        }
    }
}
