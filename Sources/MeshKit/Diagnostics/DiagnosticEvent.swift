import Foundation

public enum DiagnosticLevel: String, Sendable, Codable, Equatable, CaseIterable {
    case info, warning, error
}

public enum DiagnosticArea: String, Sendable, Codable, Equatable, CaseIterable {
    case app, link, pairing, delivery, position, nodeConfig, storage, user
}

public enum DiagnosticScenePhase: String, Sendable, Codable, Equatable {
    case active, inactive, background
}

public enum DiagnosticLocationPermission: String, Sendable, Codable, Equatable {
    case notDetermined, denied, restricted, whenInUse, always
}

/// `SessionState` without its payloads (the node number is in `handshakeComplete`).
public enum DiagnosticLinkState: String, Sendable, Codable, Equatable {
    case stopped, connecting, handshaking, ready, waitingToReconnect
}

public enum DiagnosticDirection: String, Sendable, Codable, Equatable {
    case sent, received
}

/// The steps of setting up a node (the Setup flow of the app).
public enum DiagnosticSetupStage: String, Sendable, Codable, Equatable {
    case check, apply, restartAndSetUp, fixGps
}

/// Which of the app's files a storage failure was about. Kinds, never paths.
public enum DiagnosticStorageFile: String, Sendable, Codable, Equatable {
    case appState, deliveryQueue, nodeMarks, secrets, diagnostics
}

public enum DiagnosticStorageOperation: String, Sendable, Codable, Equatable {
    case load, save
}

/// The kind of packet that was heard, never its content.
public enum DiagnosticPort: String, Sendable, Codable, Equatable {
    /// MeshKit's private app port (the sealed envelopes).
    case crew
    /// Plain TEXT_MESSAGE_APP.
    case text
    case position, nodeinfo, telemetry, other
}

/// What happened, as a closed value. Every associated value is one of the allowed field types:
/// `NodeTag`, `DiagnosticMsgId` (alone or in lists), mesh packet ids, counts, byte sizes, ages,
/// attempt numbers, enum states,
/// radio and battery measurements (SNR, RSSI, percentages, voltage), a node-to-phone distance in
/// metres, `DiagnosticCode` and `DiagnosticVersion`. There is no `String`, `Data`, coordinate,
/// name or full node number anywhere in this enum, so nothing a user wrote or a place can be
/// logged by accident. Add a case here only with that rule.
public enum DiagnosticKind: Sendable, Codable, Equatable {
    // MARK: app
    case appLaunch(appVersion: DiagnosticVersion, build: DiagnosticVersion, os: DiagnosticVersion)
    case scenePhase(phase: DiagnosticScenePhase)
    case bluetoothState(state: BLECentralState)
    case locationPermission(permission: DiagnosticLocationPermission)
    case logsShared
    case logsDeleted
    case manualSnapshot
    /// The rolling log hit its size cap and stops writing until the next UTC hour (N44). It
    /// cannot reach the paused rolling log itself; open snapshots and the dropped count show it.
    case rollingLogPaused
    /// Leaving the crew: nothing about the crew (name, key id) is recorded.
    case leftCrew
    /// The phone's own battery, 0...100.
    case phoneBattery(level: Int, charging: Bool)

    // MARK: link
    /// `attempt` is the reconnect attempt of `waitingToReconnect`.
    case sessionState(state: DiagnosticLinkState, attempt: Int?)
    case handshakeComplete(node: NodeTag)
    case nodesReloaded(count: Int)
    /// A `Session` note: the code, the node it was about and the failure behind it.
    case sessionNote(code: SessionNote.Code, node: NodeTag?, error: DiagnosticCode?)
    /// A `sessionNote` error code seen inside an `ExpectedRestartWindow` (failed reconnects while
    /// the node reboots): the same note, a warning instead of an error, so it opens no snapshot.
    case sessionNoteDuringRestart(stage: DiagnosticSetupStage, code: SessionNote.Code, node: NodeTag?, error: DiagnosticCode?)
    /// Whether the packet sender can hand packets to the node.
    case senderAvailability(ready: Bool)
    /// My own node's device metrics (battery 0...100, 101 = externally powered).
    case nodeStats(node: NodeTag, battery: Int?, voltage: Float?, channelUtil: Float?, airUtilTx: Float?)
    /// A packet received from the mesh: who, which kind, and how well it came in. `snr` and `rssi`
    /// are nil when the packet carried no radio metrics.
    case packetHeard(from: NodeTag, port: DiagnosticPort, hops: Int?, snr: Float?, rssi: Int?)

    // MARK: pairing
    case pairingStarted
    case pairingFailed(code: DiagnosticCode)

    // MARK: delivery
    /// An outbound text changed state. `bytes` is the size of the text, not the text.
    case outbound(msgId: DiagnosticMsgId, bytes: Int, state: DeliveryState, attempt: Int, failure: DiagnosticCode?)
    /// `hops` is absent in older log lines.
    case incomingText(from: NodeTag, msgId: DiagnosticMsgId, bytes: Int, isReply: Bool, hops: Int?)
    /// An outbound event (spec 5, type 4) changed state: its id, `EventKind` number and delivery state.
    /// Never its `ref`, code or ETA, which are the app's text. Source: `DeliveryRecord.outbound` of an event.
    case outboundEvent(msgId: DiagnosticMsgId, kind: Int, state: DeliveryState, attempt: Int, failure: DiagnosticCode?)
    /// An event from another member: who, its id and `EventKind` number, never its `ref`. Source:
    /// `DeliveryRecord.incomingEvent`.
    case incomingEvent(from: NodeTag, msgId: DiagnosticMsgId, kind: Int, hops: Int?)
    /// The node's transmit queue: free slots of `maxLen`; `lowest` is the lowest `free` seen since the previous line.
    case txQueue(free: Int, maxLen: Int, lowest: Int?)
    /// A receipts envelope handed to the sender (`sent`) or accepted from `node` (`received`): counts of
    /// receipts and of reads in it, its mesh packet id and the msg ids it names, so a bench log joins
    /// the other side's packet log (P4-14, reversing 4a's counts only). Msg ids are random nonce
    /// prefixes already logged on `outbound` and `incomingText`; the sender node of each pair is never
    /// kept. `isRepeat`: the extra copy of the repeat knob (sent only). The four new values are nil in
    /// lines written before them. Source: `DeliveryUpdate.receiptsSent` / `.receiptsReceived`.
    case receiptsEnvelope(
        direction: DiagnosticDirection, node: NodeTag, receipts: Int, reads: Int,
        packetId: UInt32?, receiptIds: [DiagnosticMsgId]?, readIds: [DiagnosticMsgId]?, isRepeat: Bool?)
    /// The node refused the receipts envelope written as `packetId`: this many receipt and read
    /// entries are pending again (spec 11, Receipts). Source: `DeliveryUpdate.receiptsRequeued`.
    case receiptsRequeued(packetId: UInt32, receipts: Int, reads: Int)
    case rosterAnnounce(from: NodeTag, memberCount: Int?)
    case droppedEnvelope(from: NodeTag, reason: DiagnosticCode)
    case memberHeard(node: NodeTag)
    case packetResult(packetId: UInt32, outcome: DiagnosticCode)

    // MARK: position
    /// A position arrived (or a packet without a fix did). Never a coordinate; `ageSec` is how
    /// old the fix was when it arrived.
    case positionReceived(node: NodeTag, present: Bool, ageSec: Int?)
    /// How far the node's fix was from the phone's at the same time: a distance, never either coordinate.
    case positionAccuracy(node: NodeTag, distanceM: Int, phoneAccuracyM: Int, nodeFixAgeSec: Int)

    // MARK: nodeConfig
    case setupStarted(stage: DiagnosticSetupStage)
    case setupResult(stage: DiagnosticSetupStage, ok: Bool, code: DiagnosticCode, differing: Int?)
    case guardRemoved(written: Int)
    case guardNotConfiguredForCrew
    case guardFailed(code: DiagnosticCode)
    case executorStatus(busy: Bool, transactionOpen: Bool, nodeRestarting: Bool, markedNodes: Int)
    /// A setup stage returned early without touching the node (no PIN, nothing to check).
    case setupSkipped(stage: DiagnosticSetupStage, reason: DiagnosticCode)
    /// The link went down while a setup stage that restarts the node was running or had just
    /// ended (`ExpectedRestartWindow`): a planned restart, not an incident.
    case expectedNodeRestart(stage: DiagnosticSetupStage)

    // MARK: user
    /// The SOS flow: the user confirmed it, the node took it, the user backed out. Never its text.
    case sosStarted
    case sosSent(channelRemoved: Bool)
    case sosCancelled

    // MARK: storage
    case storageFailure(file: DiagnosticStorageFile, operation: DiagnosticStorageOperation, code: DiagnosticCode)

    // MARK: error
    /// A general failure the app wants on record: the area it belongs to and a code.
    case error(area: DiagnosticArea, code: DiagnosticCode)
}

/// One line of the log. `wallMs` is ms since epoch (retention), `monoMs` is ms on a
/// monotonic clock since launch (snapshot windows), `launch` is 8 random hex characters per
/// launch, and `seq` counts events in the launch.
public struct DiagnosticEvent: Sendable, Codable, Equatable {
    public var seq: UInt64
    public var wallMs: Int64
    public var monoMs: Int64
    public var launch: String
    public var level: DiagnosticLevel
    public var area: DiagnosticArea
    public var kind: DiagnosticKind

    public init(
        seq: UInt64, wallMs: Int64, monoMs: Int64, launch: String,
        level: DiagnosticLevel, area: DiagnosticArea, kind: DiagnosticKind
    ) {
        self.seq = seq
        self.wallMs = wallMs
        self.monoMs = monoMs
        self.launch = launch
        self.level = level
        self.area = area
        self.kind = kind
    }
}

extension DiagnosticKind {
    /// The area a kind belongs to.
    public var area: DiagnosticArea {
        switch self {
        case .appLaunch, .scenePhase, .bluetoothState, .locationPermission, .logsShared, .logsDeleted,
            .manualSnapshot, .rollingLogPaused, .leftCrew, .phoneBattery:
            return .app
        case .sessionState, .handshakeComplete, .nodesReloaded, .sessionNote, .sessionNoteDuringRestart, .senderAvailability,
            .nodeStats, .packetHeard:
            return .link
        case .pairingStarted, .pairingFailed:
            return .pairing
        case .outbound, .incomingText, .outboundEvent, .incomingEvent, .receiptsEnvelope, .receiptsRequeued, .rosterAnnounce, .droppedEnvelope,
            .memberHeard, .packetResult, .txQueue:
            return .delivery
        case .positionReceived, .positionAccuracy:
            return .position
        case .setupStarted, .setupResult, .guardRemoved, .guardNotConfiguredForCrew, .guardFailed, .executorStatus,
            .setupSkipped, .expectedNodeRestart:
            return .nodeConfig
        case .sosStarted, .sosSent, .sosCancelled:
            return .user
        case .storageFailure:
            return .storage
        case .error(let area, _):
            return area
        }
    }

    // MARK: Level rule

    /// THE LEVEL RULE. The one place that decides what is an error, and so what opens a
    /// snapshot. Reviewers check this switch and nothing else.
    ///
    /// error   a connect or handshake failure (`connectFailed`, `wantConfigWriteFailed`,
    ///         `handshakeTimeout`, `handshakeWithoutMyInfo`), a link down nobody asked for
    ///         (`linkDown`: `Session` notes it only while the link was up and the app had not
    ///         called `stop()`; inside an `ExpectedRestartWindow` the mapper turns it into the
    ///         info kind `expectedNodeRestart`, and the connect and handshake failures into the
    ///         warning kind `sessionNoteDuringRestart`), a failed text (`outbound` in state `failed`), a failed event other than
    ///         superseded (`outboundEvent` in state `failed`),
    ///         a failed pairing or setup stage (a stage that fails records its error `setupResult`,
    ///         which opens a snapshot even inside the window), a storage failure, a guard failure, and the app's own `error`.
    /// warning something odd that the app copes with: a node still reconnecting, a node
    ///         restart, a packet the node refused, a dropped envelope, parse failures,
    ///         Bluetooth or location unusable.
    /// info    everything else.
    public var level: DiagnosticLevel {
        switch self {
        // error
        case .pairingFailed, .storageFailure, .guardFailed, .error:
            return .error
        case .outbound(_, _, let state, _, _):
            return state == .failed ? .error : .info
        case .outboundEvent(_, _, let state, _, let failure):
            // Only `superseded` (a newer status replaced it) is a normal end; any other failure is an error.
            guard state == .failed else { return .info }
            return failure == DiagnosticCode("delivery.superseded") ? .warning : .error
        case .setupResult(_, let ok, _, _):
            return ok ? .info : .error
        case .sessionNote(let code, _, _):
            switch code {
            case .linkDown, .connectFailed, .wantConfigWriteFailed, .handshakeTimeout, .handshakeWithoutMyInfo:
                return .error
            case .heartbeatFailed, .malformedFromRadio, .rebootedInPlace, .staleConfigComplete,
                .undecodablePosition, .undecodableNodeInfo, .undecodableTelemetry, .undecodableRouting,
                .unexpectedConfigComplete:
                return .warning
            case .ignoredBeforeLink, .ignoredMyInfo, .nodeLogRecord, .emptyFromRadio, .ignoredPacket,
                .positionWithoutFix, .ignoredRouteDiscovery, .unknownRoutingResult, .queueProbe, .unboundNode:
                return .info
            // A node not registered to the owner uses the owner's key (16.3): the user may want to know.
            case .unboundNodeWarnable:
                return .warning
            }
        // warning
        case .sessionNoteDuringRestart:
            return .warning
        case .sessionState(let state, _):
            return state == .waitingToReconnect ? .warning : .info
        case .bluetoothState(let state):
            switch state {
            case .poweredOff, .unauthorized, .unsupported, .resetting: return .warning
            case .unknown, .poweredOn: return .info
            }
        case .locationPermission(let permission):
            return permission == .denied || permission == .restricted ? .warning : .info
        case .droppedEnvelope, .guardNotConfiguredForCrew, .rollingLogPaused:
            return .warning
        case .packetResult(_, let outcome):
            return DiagnosticKind.packetOutcomeIsInfo(outcome) ? .info : .warning
        // info
        case .appLaunch, .scenePhase, .logsShared, .logsDeleted, .manualSnapshot, .handshakeComplete,
            .nodesReloaded, .senderAvailability, .pairingStarted, .incomingText, .incomingEvent, .receiptsEnvelope, .receiptsRequeued,
            .rosterAnnounce, .memberHeard, .positionReceived, .setupStarted, .guardRemoved, .executorStatus,
            .setupSkipped, .expectedNodeRestart, .leftCrew, .sosStarted, .sosSent, .sosCancelled, .nodeStats, .packetHeard,
            .txQueue, .phoneBattery, .positionAccuracy:
            return .info
        }
    }

    /// The two packet outcomes that are normal progress; every other outcome is a warning.
    static func packetOutcomeIsInfo(_ outcome: DiagnosticCode) -> Bool {
        outcome == DiagnosticCode("packet.handed_to_node") || outcome == DiagnosticCode("packet.heard_on_mesh")
    }
}
