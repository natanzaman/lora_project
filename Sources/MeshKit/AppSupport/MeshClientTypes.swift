import Foundation

/// Where a `MeshClient` keeps what outlives the process. Secrets are not here: the host keeps the
/// invite and the PINs in `AppSecrets` and hands the client the `CrewInvite`.
public struct MeshClientStorage: Sendable {
    public var pairing: any PairingStateStore
    /// Shared by every pairing's executor, so a node marked by one pairing stays marked for the next.
    public var marks: any NodeMarkStore
    /// The delivery file of one crew, by its key id (for example `delivery-%08x.json`). Draft 9
    /// (legacy) mode, and where a Draft 10 client finds a file to migrate.
    public var deliveryURL: @Sendable (UInt32) -> URL
    /// Draft 10 mode (decision 4a): the one delivery file of the client, whatever crews and keys it
    /// holds. nil falls back to `deliveryURL(0)`, so a host that has not set it still works.
    public var deliveryFileURL: (@Sendable () -> URL)?

    public init(
        pairing: any PairingStateStore, marks: any NodeMarkStore, deliveryURL: @escaping @Sendable (UInt32) -> URL,
        deliveryFileURL: (@Sendable () -> URL)? = nil
    ) {
        self.pairing = pairing
        self.marks = marks
        self.deliveryURL = deliveryURL
        self.deliveryFileURL = deliveryFileURL
    }

    /// Where a Draft 10 client's single delivery file is.
    var keyedDeliveryURL: URL { deliveryFileURL?() ?? deliveryURL(0) }
}

public struct MeshClientConfig: Sendable, Equatable {
    /// Every session the client makes. `autoReconnect` is always on, whatever is set here: a failed
    /// first pairing is told apart by its `.waitingToReconnect`, and a lost link retries on its own.
    public var session: SessionConfig
    public var delivery: DeliveryConfig

    public init(session: SessionConfig = SessionConfig(autoReconnect: true), delivery: DeliveryConfig = DeliveryConfig()) {
        self.session = session
        self.delivery = delivery
    }
}

public enum MeshClientError: Error, Sendable, Equatable {
    /// The client was stopped; it is single use.
    case stopped
    /// No crew is set (or no node is paired), so there is no engine to seal with.
    case noCrew
}

/// Why a key call on `MeshClient` was refused before it reached the keyring (the keyring's own
/// refusals are `KeyringError`). Nothing changed.
public enum MeshClientKeyError: Error, Sendable, Equatable {
    /// The client was not started with `start(crew:keyring:registry:)` (Draft 9 legacy mode), or
    /// was stopped: it holds no keyring.
    case unavailable
    /// `setOwnIdentity` with another key while one is held. Rotating the own key is not supported
    /// in this phase (spec 12, 13.5 rotation).
    case ownKeyAlreadySet
    /// `setOwnIdentity` with another uid while friends' keys are held: a new account starts from a
    /// new keyring.
    case ownUidLocked
}

/// What a host may show about its keys: no key bytes, only ids and flags (`.keysChanged`).
public struct KeyringSummary: Sendable, Equatable {
    public struct Friend: Sendable, Equatable {
        public var uid: String
        public var keyId: UInt32
        /// False for a key stored from a scanned invite until the host confirms it (spec 16.1).
        public var verified: Bool

        public init(uid: String, keyId: UInt32, verified: Bool) {
            self.uid = uid
            self.keyId = keyId
            self.verified = verified
        }
    }

    public var ownUid: String
    /// The own personal key's id, nil until the app made one.
    public var ownKeyId: UInt32?
    /// By uid bytes.
    public var friends: [Friend]
    public var crewKeyIds: [UInt32]

    public init(ownUid: String = "", ownKeyId: UInt32? = nil, friends: [Friend] = [], crewKeyIds: [UInt32] = []) {
        self.ownUid = ownUid
        self.ownKeyId = ownKeyId
        self.friends = friends
        self.crewKeyIds = crewKeyIds
    }

    public init(_ keyring: Keyring) {
        self.init(
            ownUid: keyring.ownUid, ownKeyId: keyring.ownKey?.keyId,
            friends: keyring.personalKeys.filter { !$0.isOwn }.map {
                Friend(uid: $0.owner, keyId: $0.keyId, verified: $0.verified)
            },
            crewKeyIds: keyring.crewKeys.map(\.keyId))
    }
}

/// The link as a host shows it. A retry after a lost link reads as reconnecting, even while it is
/// connecting or handshaking again (P3-15).
public enum MeshClientLink: Sendable, Equatable {
    case notPaired
    /// `firstPairing`: the user waits at the PIN dialog (a failure ends the pairing).
    case connecting(firstPairing: Bool)
    case handshaking
    case ready(MyNodeSummary)
    case reconnecting(attempt: Int)

    /// The demo's `publishLink` rule as a pure function. `linkDownSinceMs` is set once a link that
    /// was up is lost and cleared when the node is ready again. `myNode` fills `.ready` (the
    /// session state carries only the node number); `firstPairing` fills `.connecting`.
    public static func derive(
        state: SessionState, linkDownSinceMs: Int64?, lastAttempt: Int, firstPairing: Bool = false,
        myNode: MyNodeSummary? = nil
    ) -> MeshClientLink {
        switch state {
        case .stopped:
            return .notPaired
        case .connecting:
            return linkDownSinceMs == nil ? .connecting(firstPairing: firstPairing) : .reconnecting(attempt: lastAttempt)
        case .handshaking:
            return linkDownSinceMs == nil ? .handshaking : .reconnecting(attempt: lastAttempt)
        case .ready(let num):
            if let myNode, myNode.nodeNum == num { return .ready(myNode) }
            return .ready(MyNodeSummary(nodeNum: num))
        case .waitingToReconnect(let attempt):
            return .reconnecting(attempt: max(1, attempt))
        }
    }
}

/// What the client knows right now; the first element of every `events()` stream.
public struct MeshClientSnapshot: Sendable, Equatable {
    public var pairing: PairingState
    public var link: MeshClientLink
    /// nil while no node is paired (or its pairing has not started).
    public var sessionState: SessionState?
    public var myNode: MyNodeSummary?
    /// The node table kept from the session's node events, sorted by node number.
    public var nodes: [MeshNode]
    /// `start(crew: nil)` while the saved pairing names a crew: the key is gone from this phone.
    public var crewKeyLost: Bool
    /// `MeshClient.crewEpoch` now: where a host's `latestEpoch` starts, then raised by every
    /// `.pairingChanged`, `.delivery` and `.connectGuard` stamp (the rule is on `MeshClientEvent`).
    public var crewEpoch: Int

    public init(
        pairing: PairingState = PairingState(), link: MeshClientLink = .notPaired, sessionState: SessionState? = nil,
        myNode: MyNodeSummary? = nil, nodes: [MeshNode] = [], crewKeyLost: Bool = false, crewEpoch: Int = 0
    ) {
        self.pairing = pairing
        self.link = link
        self.sessionState = sessionState
        self.myNode = myNode
        self.nodes = nodes
        self.crewKeyLost = crewKeyLost
        self.crewEpoch = crewEpoch
    }
}

/// Why a pairing attempt (or the reconnect to a saved node at launch) did not get a node.
public struct MeshPairingFailure: Sendable {
    public var nodeID: String
    /// The session's last connect error (a wrong PIN, a node used over USB ...), when there was one.
    public var error: (any Error)?
    /// The node connected but did not send its settings in time (`SessionNote` `.handshakeTimeout`).
    public var handshakeTimedOut: Bool
    /// The discovery had no transport for the node.
    public var nodeNotFound: Bool
    /// The diagnostic log's code for it: the error's code, `pairing.handshake_timeout`,
    /// `pairing.node_not_found` or `transport.connect_failed`.
    public var code: DiagnosticCode

    public init(
        nodeID: String, error: (any Error)? = nil, handshakeTimedOut: Bool = false, nodeNotFound: Bool = false,
        code: DiagnosticCode
    ) {
        self.nodeID = nodeID
        self.error = error
        self.handshakeTimedOut = handshakeTimedOut
        self.nodeNotFound = nodeNotFound
        self.code = code
    }
}

/// Everything a host hears from a `MeshClient`, on one stream. The primitives' events of the
/// current pairing pass through unchanged (one source's order is kept; sources are not ordered
/// against each other), plus the client's own events.
///
/// `.pairingChanged` carries the `crewEpoch` current when it is sent; `.delivery` and
/// `.connectGuard` the one their engine or guard was made in. A crew key id cannot tell A's old
/// engine from A's new one (A→B→A, leave and rejoin), and the new crew's first events can come
/// before `setCrew` returns. Host rule (`CrewEpochGate` implements it): keep
/// `latestEpoch = max(snapshot.crewEpoch, every .pairingChanged stamp, every .delivery/.connectGuard
/// stamp seen)`. A `.pairingChanged` whose stamp is above `latestEpoch` is the switch point:
/// everything before it in the stream belongs to the old crew, everything after it to the new one;
/// clear the old crew's host data there, then set `latestEpoch`. Drop a `.delivery`/`.connectGuard`
/// whose stamp is below `latestEpoch`.
public enum MeshClientEvent: Sendable {
    /// First element of every `events()` stream.
    case snapshot(MeshClientSnapshot)
    /// The derived link phase, on change.
    case link(MeshClientLink)
    case pairingFailed(MeshPairingFailure)
    /// The pairing as it now is (paired, node number learned, unpaired, crew mirror). `crewEpoch`
    /// is one higher than the last when the crew changed, the same when only the node or the node's name did (a crew name change is a crew change).
    case pairingChanged(PairingState, crewEpoch: Int)
    case crewKeyLost(crewName: String?)
    case storageFailed(file: DiagnosticStorageFile, operation: DiagnosticStorageOperation, code: DiagnosticCode)
    case session(SessionEvent)
    case sender(PacketSenderEvent)
    case delivery(DeliveryUpdate, crewEpoch: Int)
    case nodeConfig(NodeConfigStatus)
    case connectGuard(NodeConfigGuardEvent, crewEpoch: Int)
    /// Draft 10: the client's keys changed (a friend added, confirmed, removed, the own key or a crew
    /// key set ...), and once at `start(crew:keyring:registry:)`. Ids and flags only, never key bytes.
    case keysChanged(KeyringSummary)
}
