import Foundation
import MeshProto

/// How a commit is known to have been applied (spec 13.4 "The commit"). A commit that is neither
/// is `unconfirmed`, which is an error (`NodeConfigError.commitUnconfirmed`), not a report.
public enum NodeConfigCommitEvidence: String, Sendable, Equatable, Codable {
    /// The node answered the commit (`QueueStatus` res 0 in time) and was then seen to restart.
    case answered
    /// The commit's answer never came; a discard reboot sent after it was confirmed, so the
    /// readback is the node's saved configuration (whether the commit arrived or not).
    case verifiedByRestart
}

/// What a configuration run found and did. Setting ids only (spec 13.4): never a
/// PSK, PIN or other value.
public struct NodeConfigReport: Sendable, Equatable, Codable {
    public var layout: NodeConfigLayout
    /// Setting ids that differed before anything was written, in plan order.
    public var differs: [String]
    /// Steps written, in order (operation names only).
    public var written: [String]
    /// Setting ids that still differ after the readback; empty means configured.
    /// In check-only mode nothing is written and this equals `differs`.
    public var remaining: [String]
    public var checkOnly: Bool
    /// The development option let the node keep its own BLE PIN (spec 13.2): a client
    /// must warn, since on a factory node that is the public default.
    public var developmentKeepNodePin: Bool
    /// How the commit is known; nil when the run wrote no commit.
    public var commitEvidence: NodeConfigCommitEvidence?
    /// Check-only found a transaction open (a run is between `begin_edit_settings` and its end):
    /// nothing was compared, since the node's dump would show unsaved values (spec 13.4).
    public var transactionPending: Bool
    /// Check-only found the node marked unconfirmed (a discard or a commit ended without
    /// confirmation): nothing was compared, for the same reason.
    public var transactionUnconfirmed: Bool

    /// Never true for a node with a pending or unconfirmed transaction (spec 13.4).
    public var isConfigured: Bool { remaining.isEmpty && !transactionPending && !transactionUnconfirmed }

    public init(
        layout: NodeConfigLayout = .crewOnly, differs: [String] = [], written: [String] = [],
        remaining: [String] = [], checkOnly: Bool = false, developmentKeepNodePin: Bool = false,
        commitEvidence: NodeConfigCommitEvidence? = nil, transactionPending: Bool = false,
        transactionUnconfirmed: Bool = false
    ) {
        self.layout = layout
        self.differs = differs
        self.written = written
        self.remaining = remaining
        self.checkOnly = checkOnly
        self.developmentKeepNodePin = developmentKeepNodePin
        self.commitEvidence = commitEvidence
        self.transactionPending = transactionPending
        self.transactionUnconfirmed = transactionUnconfirmed
    }

    /// Tolerates a report stored before the commit fields existed.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        layout = try c.decode(NodeConfigLayout.self, forKey: .layout)
        differs = try c.decode([String].self, forKey: .differs)
        written = try c.decode([String].self, forKey: .written)
        remaining = try c.decode([String].self, forKey: .remaining)
        checkOnly = try c.decode(Bool.self, forKey: .checkOnly)
        developmentKeepNodePin = try c.decode(Bool.self, forKey: .developmentKeepNodePin)
        commitEvidence = try c.decodeIfPresent(NodeConfigCommitEvidence.self, forKey: .commitEvidence)
        transactionPending = try c.decodeIfPresent(Bool.self, forKey: .transactionPending) ?? false
        transactionUnconfirmed = try c.decodeIfPresent(Bool.self, forKey: .transactionUnconfirmed) ?? false
    }
}

/// The outcome of an SOS (spec 13.6). `channelRemoved == false` means the public
/// channel may still be on the node: the connect guard retries on the next connect.
public struct NodeConfigSOSReport: Sendable, Equatable, Codable {
    /// The node queued the SOS text (`QueueStatus.res` 0).
    public var sent: Bool
    /// The readback shows no channel above 0 enabled.
    public var channelRemoved: Bool
    /// What went wrong, in step order; empty on success.
    public var failures: [String]

    public init(sent: Bool = false, channelRemoved: Bool = false, failures: [String] = []) {
        self.sent = sent
        self.channelRemoved = channelRemoved
        self.failures = failures
    }
}

/// What the app shows about the executor (N38); `statusChanges()` streams it.
public struct NodeConfigStatus: Sendable, Equatable {
    /// A run holds the turn (check-only included).
    public var busy: Bool
    /// Between `begin_edit_settings` and the end of the run: the node holds unsaved values.
    public var transactionOpen: Bool
    /// The session holds the connected node as restarting (spec 13.4): sends to it are refused.
    public var nodeRestarting: Bool
    /// Nodes that may hold an open transaction: the persisted set.
    public var markedNodes: Set<UInt32>

    public init(
        busy: Bool = false, transactionOpen: Bool = false, nodeRestarting: Bool = false,
        markedNodes: Set<UInt32> = []
    ) {
        self.busy = busy
        self.transactionOpen = transactionOpen
        self.nodeRestarting = nodeRestarting
        self.markedNodes = markedNodes
    }
}

public enum NodeConfigGuardEvent: Sendable, Equatable {
    /// Extra channels were found on this crew's node after a connect and removal was attempted.
    case removed(NodeConfigReport)
    /// Channel 0 is not this crew's: nothing was written (spec 13.5).
    case notConfiguredForCrew
    case failed(NodeConfigError)
}

/// Configures the connected node through a `Session`: reads its state from the
/// config dump, writes only what differs (idempotent), reads back. Also the SOS
/// sequence and the extra-channel cleanup after every connect (spec 13.4 to 13.6).
///
/// Operations run one at a time; a second call waits for the first, and then for the node's
/// restarting period (spec 13.4: while it lasts the `Session` refuses every packet to the node but
/// the discard reboot). Check-only is the exception: it never waits for a transaction.
public actor NodeConfigExecutor {
    /// The timeouts of the writes, the commit and the readback. The discard reboot after
    /// a failed write inside the transaction does not use these: it keeps the spec's own
    /// fixed 10 s and 90 s (`DiscardTiming`, spec 13.4), so a caller cannot make reboots
    /// more frequent by lowering them.
    public struct Timeouts: Sendable, Equatable {
        /// For the node's QueueStatus after each admin write (not the discard reboot's). For the
        /// commit it is the 10 000 ms of spec 13.4 "The commit" when left at its default.
        public var writeMs: Int64
        /// For the link to go down after an answered `commit_edit_settings` (the firmware
        /// reboots 7 s after it); past this the commit counts as unknown from then (spec 13.4):
        /// the executor sends a discard reboot and never reports success without a restart.
        public var rebootStartMs: Int64
        /// For the session to be ready again after the commit's reboot (a first BLE
        /// pairing can take a while).
        public var reconnectMs: Int64
        /// For a fresh config dump on a live link.
        public var refreshMs: Int64
        /// For a check's re-read: it gives up sooner than other re-reads (N48). A queued SOS waits
        /// for the re-read's timeout plus the wait for the handshake to end (about twice this, three
        /// times with the spec 13.4 second re-read); the session's own 30 s handshake timeout drops
        /// the link sooner.
        public var checkRefreshMs: Int64

        public init(writeMs: Int64 = 10_000, rebootStartMs: Int64 = 20_000, reconnectMs: Int64 = 90_000,
                    refreshMs: Int64 = 30_000, checkRefreshMs: Int64 = 15_000) {
            self.writeMs = writeMs
            self.rebootStartMs = rebootStartMs
            self.reconnectMs = reconnectMs
            self.refreshMs = refreshMs
            self.checkRefreshMs = checkRefreshMs
        }
    }

    /// The discard reboot's fixed times (spec 13.4). `spec` is the only value a client
    /// uses; tests pass shorter ones through the internal `init(session:clock:timeouts:discardTiming:)`.
    struct DiscardTiming: Sendable, Equatable {
        /// How long a reboot write waits for its own QueueStatus.
        var answerWaitMs: Int64
        /// The least time between two reboot writes on a live link.
        var repeatSpacingMs: Int64
        /// How long after the failure was detected the discard is abandoned.
        var deadlineMs: Int64

        static let spec = DiscardTiming(answerWaitMs: 10_000, repeatSpacingMs: 10_000, deadlineMs: 90_000)
    }

    /// A link loss counts as the node restarting only this long after the discard
    /// reboot's `QueueStatus` or later (spec 13.4: the firmware waits 2 s).
    static let restartMinGapMs: Int64 = 1_000

    static func linkLossConfirms(answeredAtMs: Int64, lostAtMs: Int64) -> Bool {
        lostAtMs - answeredAtMs >= restartMinGapMs
    }

    /// After a discard that was not confirmed, the node is still taken to be restarting until
    /// this long after the later of the last reboot's hand-over and the answer to the last delivered
    /// reboot (spec 13.4: a reboot delivered just before the 90 s limit still resets the node about
    /// 2 s later).
    static let restartHoldAfterAnswerMs: Int64 = 10_000

    /// How a commit ended, decided by its `QueueStatus` (spec 13.4 "The commit"; the
    /// `commit_outcome` vectors).
    enum CommitVerdict: String, Sendable, Equatable {
        case delivered, failed, unknown
    }

    /// `answer`: the commit's `QueueStatus` (`res`, and ms after the hand-over); nil if none came.
    /// `linkLostAtMs`: when the link loss was processed, ms after the hand-over; nil if none.
    /// Delivered or failed only for an answer at most `limitMs` (inclusive) after the hand-over and
    /// not after the loss; anything else is unknown, and a later answer is ignored.
    static func commitOutcome(
        answer: (atMs: Int64, res: Int32)?, linkLostAtMs: Int64?, limitMs: Int64 = 10_000
    ) -> CommitVerdict {
        guard let answer, answer.atMs <= limitMs else { return .unknown }
        if let lost = linkLostAtMs, answer.atMs > lost { return .unknown }
        return answer.res == 0 ? .delivered : .failed
    }

    /// The step name of the reboot a run on a marked node starts with (spec 13.4 "An unconfirmed node").
    static let previousTransactionStep = "previous transaction"

    private let session: Session
    private let clock: MeshClock
    private let timeouts: Timeouts
    private let discardTiming: DiscardTiming
    private let markStore: NodeMarkStore?

    /// Set by `sendAndWait` once the session took the packet: tells a cancel that cut a write
    /// short (handed over, answer unknown) from one that stopped it before the node saw it.
    private var writeHandedOver = false
    private var busy = false {
        didSet { if busy != oldValue { publishStatus() } }
    }
    private struct Waiter {
        var id: Int
        /// A connect-guard check: ahead of every other waiter, first come first served among themselves.
        var priority: Bool
        var continuation: CheckedContinuation<Void, Error>
    }
    private var waiters: [Waiter] = []
    private var nextWaiterId = 0
    /// Nodes (`my_node_num`) that may still hold an open transaction (spec 13.4 "An unconfirmed
    /// node"): the persisted ones (`markStore`, merged in on first use) and this process's.
    private var unconfirmed: Set<UInt32> = [] {
        didSet { if unconfirmed != oldValue { publishStatus() } }
    }
    /// Clears the mark of a node whose delivered commit a cancel cut short, when it restarts.
    private var restartWatch: Task<Void, Never>?

    private var marksLoaded = false
    private var marksLoad: Task<Set<UInt32>, Error>?
    /// What the store holds or will hold once the saves handed to the chain finish (loaded, or the
    /// last set queued); nil when that is not known. Compared against, not last-completed, so a save
    /// still in flight cannot make a later, different set look stored.
    private var lastQueued: Set<UInt32>? = []
    /// The store was unreadable (`NodeMarkStoreError.corrupt`): which nodes were marked is lost, so
    /// every node counts as unconfirmed until a discard is confirmed (spec 13.4). Nothing is saved
    /// meanwhile: the store stays failing closed.
    private var marksUnknown = false
    private var saveTail: Task<Void, Never>?

    private var restartingMirror = false {
        didSet { if restartingMirror != oldValue { publishStatus() } }
    }
    private var lastStatus = NodeConfigStatus()
    private var statusSubscribers: [Int: AsyncStream<NodeConfigStatus>.Continuation] = [:]
    private var nextStatusId = 0
    private var statusBatch = 0
    private var statusPump: Task<Void, Never>?
    private var holdTimer: (untilMs: Int64, task: Task<Void, Never>)?
    /// From the hand-over of `begin_edit_settings` until the run ends (restarting period included):
    /// check-only reports `transactionPending` instead of waiting (spec 13.4).
    private var openTransactionNode: UInt32? {
        didSet { if openTransactionNode != oldValue { publishStatus() } }
    }
    private var isTransactionOpen: Bool { openTransactionNode != nil }
    /// The node a plan with a transaction is about to write to: on disk from before its first write
    /// (see `persistOpenMark`), so nothing saved meanwhile can leave it out.
    private var markedForOpen: UInt32? {
        didSet { if markedForOpen != oldValue { publishStatus() } }
    }
    /// Discards that have ended, and the count when the executor last read a dump that already
    /// follows them: an SOS re-reads first when they differ (spec 13.6 step 1).
    private var discardsEnded = 0
    private var dumpReadAtDiscards = 0
    /// Test seam: runs right after a delivered commit's restart was seen and the hold released.
    private var restartSeenHook: (@Sendable () async -> Void)?

    func setRestartSeenHook(_ hook: (@Sendable () async -> Void)?) { restartSeenHook = hook }
    /// Test seams: slow down the guard's loop (before it counts a handshake), a queued check (before it
    /// asks for the turn) and a run that waited for a restarting period (once the hold is gone).
    private var guardLoopHook: (@Sendable () async -> Void)?
    private var guardCheckHook: (@Sendable () async -> Void)?
    private var holdEndedHook: (@Sendable () async -> Void)?

    func setGuardLoopHook(_ hook: (@Sendable () async -> Void)?) { guardLoopHook = hook }
    func setGuardCheckHook(_ hook: (@Sendable () async -> Void)?) { guardCheckHook = hook }
    func setHoldEndedHook(_ hook: (@Sendable () async -> Void)?) { holdEndedHook = hook }
    private func runGuardLoopHook() async { await guardLoopHook?() }
    private func runGuardCheckHook() async { await guardCheckHook?() }
    private var guardTask: Task<Void, Never>?
    private var guardContinuation: AsyncStream<NodeConfigGuardEvent>.Continuation?
    /// Re-reads asked for while the guard runs whose handshake it has not seen yet.
    private var guardRereads = 0
    /// Handshakes the guard has seen, and how many of them came before the last discard
    /// that ended unconfirmed: those do not get the check (spec 13.4), since the node may
    /// still hold the open transaction.
    private var guardHandshakes = 0
    private var guardBarrier = 0
    /// Handshakes whose check the guard has queued or decided to skip.
    private var guardHandled = 0
    /// Guard checks queued and not yet started. While there is one, no other run gets the turn: the
    /// section 13.5 check on the handshake that ended a restarting period runs first (spec 13.6 step 1).
    private var guardTickets = 0
    /// The checks run one after another, off the event loop: a check waits for the run in
    /// progress, and the loop must keep counting the handshakes that arrive meanwhile.
    private var guardChecks: Task<Void, Never>?
    /// Bumped whenever the guard is started or stopped. The queued checks form a chain and only the
    /// last task is cancelled, so every check carries the generation it was queued in and does nothing
    /// (reports nothing, writes nothing) once it differs.
    private var guardGeneration = 0

    /// `markStore`: keeps the nodes that may hold an open transaction across process restarts;
    /// nil keeps them for the life of the process only.
    public init(
        session: Session, clock: MeshClock = SystemClock(), timeouts: Timeouts = .init(),
        markStore: NodeMarkStore? = nil
    ) {
        self.init(session: session, clock: clock, timeouts: timeouts, discardTiming: .spec, markStore: markStore)
    }

    /// Test-only: shorter discard times than the spec's.
    init(
        session: Session, clock: MeshClock, timeouts: Timeouts, discardTiming: DiscardTiming,
        markStore: NodeMarkStore? = nil
    ) {
        self.session = session
        self.clock = clock
        self.timeouts = timeouts
        self.discardTiming = discardTiming
        self.markStore = markStore
    }

    deinit {
        statusPump?.cancel()
        holdTimer?.task.cancel()
        for continuation in statusSubscribers.values { continuation.finish() }
        restartWatch?.cancel()
        guardTask?.cancel()
        guardChecks?.cancel()
        guardContinuation?.finish()
    }

    // MARK: Public

    /// The nodes that may hold an open transaction (what is, or would be, persisted): the marks
    /// of this process, those restored from the store once it has been read (first use of the
    /// executor, or `status()`), and a node whose transaction is open now.
    public func markedNodes() -> Set<UInt32> { persistedSet }

    /// The executor's state now. Reads the mark store if that has not happened yet.
    public func status() async -> NodeConfigStatus {
        try? await ensureMarksLoaded()
        await refreshStatus()
        return localStatus()
    }

    /// Independent per call: the first element is the current status, later ones only when it
    /// changes, and the stream finishes when the executor goes away. A timed restarting hold
    /// that ends by time, or with the link, shows as `nodeRestarting == false` without the app
    /// polling (the session posts hold changes; a timer on the clock covers the end by time).
    public func statusChanges() async -> AsyncStream<NodeConfigStatus> {
        try? await ensureMarksLoaded()
        await ensureStatusPump()
        await refreshStatus()
        let (stream, continuation) = AsyncStream<NodeConfigStatus>.makeStream(bufferingPolicy: .unbounded)
        let id = nextStatusId
        nextStatusId += 1
        statusSubscribers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeStatusSubscriber(id) }
        }
        continuation.yield(localStatus())
        return stream
    }

    /// Check-only: compares and reports, writes nothing (not even the spec 13.5
    /// removal). Needs the same inputs as `apply`. It never waits for a transaction (spec 13.4):
    /// while one is open it reports `transactionPending`, and for a node marked unconfirmed
    /// `transactionUnconfirmed`, both without comparing anything (the dump would show unsaved values).
    /// Otherwise it re-reads the node first (one `want_config`, no reboot), unless a restart hold is on.
    /// If the re-read fails (or the check is cancelled) it still waits, bounded, for the handshake to
    /// end before the turn goes on (N48).
    public func check(crewKey: CrewKey, options: NodeConfigOptions) async throws -> NodeConfigReport {
        let plan = try NodeConfigPlan(crewKey: crewKey, options: options)
        try await loadMarksOrFail()
        // No suspension between reading the flags and returning: a run may be anywhere else.
        let state = await session.state()
        if isTransactionOpen {
            return NodeConfigReport(checkOnly: true, developmentKeepNodePin: !plan.pinGiven, transactionPending: true)
        }
        if case .ready(let me) = state, isUnconfirmed(me) {
            return NodeConfigReport(checkOnly: true, developmentKeepNodePin: !plan.pinGiven, transactionUnconfirmed: true)
        }
        return try await exclusive(waitsForRestartHold: false) {
            let watcher = await NodeConfigWatcher(session: self.session, clock: self.clock)
            defer { watcher.stop() }
            // The mark first: a marked node's dump is not read (and counted as read) at all.
            let checkedNode = try await self.readyState().0
            if self.isUnconfirmed(checkedNode) {
                return NodeConfigReport(checkOnly: true, developmentKeepNodePin: !plan.pinGiven, transactionUnconfirmed: true)
            }
            // A fresh dump, so a change made on the node itself (a button toggle) shows (N45). Not
            // during a restart hold: a re-read there ends a timed hold (N39 d), so the last dump is
            // used and never re-read. Defensive: production does not reach a hold here (a timed hold
            // comes with a mark, answered above; an untimed one exists only inside an apply).
            let fresh = await self.session.activeSendHold() == nil
            let differs: [String]
            do {
                if fresh { try await self.refresh(watcher: watcher, timeoutMs: self.timeouts.checkRefreshMs) }
                let (node, state) = try await self.completeState(
                    watcher: watcher, mayReread: fresh, refreshMs: self.timeouts.checkRefreshMs)
                // The link may have come back to another node during the re-read (spec 13.4: a marked
                // node is never reported as matching).
                guard node == checkedNode else { throw NodeConfigError.notReady }
                differs = plan.diff(against: state).differs
            } catch {
                // N48: the turn must not go on while the session still re-reads (a queued SOS
                // would see `notReady`), cancelled or not.
                await self.settleHandshake(watcher: watcher)
                throw error
            }
            return NodeConfigReport(
                differs: differs, remaining: differs, checkOnly: true, developmentKeepNodePin: !plan.pinGiven)
        }
    }

    /// Writes what differs, then reads back. Throws when a write fails (after a failed
    /// write inside the transaction: `transactionDiscarded`, once the discard reboot is
    /// done; a commit that was neither answered nor followed by a confirmed reboot:
    /// `commitUnconfirmed`); a readback that still differs is reported in `remaining`, not
    /// retried. On a node marked unconfirmed it first reboots the node and waits for the
    /// restart (`transactionDiscarded` with step "previous transaction" if that is not
    /// confirmed, nothing else written).
    /// A deliberate action: it overwrites a node set up for another crew.
    public func apply(crewKey: CrewKey, options: NodeConfigOptions) async throws -> NodeConfigReport {
        let plan = try NodeConfigPlan(crewKey: crewKey, options: options)
        return try await exclusive {
            try await self.loadMarksOrFail()
            do {
                let report = try await self.run(plan)
                await self.endUntimedRestartHold()
                return report
            } catch {
                await self.endUntimedRestartHold()
                throw error
            }
        }
    }

    /// Spec 13.5: on this crew's node only, disables every enabled channel above 0,
    /// highest first, then reads back. Any other node: `notConfiguredForCrew`, nothing written.
    public func removeExtraChannels(crewKey: CrewKey) async throws -> NodeConfigReport {
        try await exclusive {
            try await self.runRemoval(crewKey: crewKey)
        }
    }

    /// Spec 13.6: adds the public channel at index 1, broadcasts `text` on it, removes
    /// it again (always attempted) and reads back. A channel an interrupted SOS left at index 1
    /// does not block it, on any node. It waits for a restarting node (spec 13.4) before it
    /// starts. Cancelling before the precondition has been checked (the wait included) throws
    /// `CancellationError` with nothing written; from then on the SOS runs to the end.
    public func sendSOS(_ text: String) async throws -> NodeConfigSOSReport {
        let payload = Data(text.utf8)
        guard (1...NodeConfigSOS.maxTextBytes).contains(payload.count) else { throw NodeConfigError.badSOSText }
        return try await exclusive {
            try await self.runSOS(payload)
        }
    }

    /// Runs `removeExtraChannels` after every handshake that follows a connect or a node
    /// restart (spec 13.5), and once at start if the session is already ready. The
    /// executor's own config re-reads on a live link are skipped. The stream reports
    /// connects that found extra channels on this crew's node, every such handshake
    /// with a node not configured for this crew, and failures.
    ///
    /// The session does not say why a handshake ran: a re-read is one the executor
    /// asked for with no connect seen since and the same `rebootCount`. A node that
    /// restarts in place during a re-read without bumping its reboot count is missed
    /// until the next connect (the direct-packet rule still holds meanwhile).
    public func startConnectGuard(crewKey: CrewKey) async -> AsyncStream<NodeConfigGuardEvent> {
        try? await ensureMarksLoaded()  // never blocks the guard: its removal does not depend on the marks
        guardTask?.cancel()
        guardChecks?.cancel()
        guardChecks = nil
        guardGeneration += 1
        let generation = guardGeneration
        guardContinuation?.finish()
        let (stream, continuation) = AsyncStream<NodeConfigGuardEvent>.makeStream(bufferingPolicy: .unbounded)
        guardContinuation = continuation
        guardRereads = 0
        guardHandshakes = 0
        guardBarrier = 0
        guardHandled = 0
        let events = await session.sessionEvents()
        let readyNow: Bool
        if case .ready = await session.state() { readyNow = true } else { readyNow = false }
        guardTask = Task { [weak self] in
            if readyNow, let serial = await self?.noteGuardHandshake() {
                await self?.enqueueGuardCheck(crewKey: crewKey, serial: serial, generation: generation)
                await self?.noteGuardHandled()
            }
            var connected = false
            var rebootCount: UInt32?
            for await event in events {
                switch event {
                case .state(.connecting):
                    connected = true
                case .handshakeComplete(let me):
                    let restarted = rebootCount.map { $0 != me.rebootCount } ?? false
                    rebootCount = me.rebootCount
                    let afterConnect = connected
                    connected = false
                    guard let self else { return }
                    await self.runGuardLoopHook()
                    let serial = await self.noteGuardHandshake()
                    let reread = await self.takeGuardReread(afterConnect: afterConnect)
                    if !reread || restarted {
                        await self.enqueueGuardCheck(crewKey: crewKey, serial: serial, generation: generation)
                    }
                    await self.noteGuardHandled()
                default:
                    continue
                }
            }
        }
        return stream
    }

    public func stopConnectGuard() {
        guardTask?.cancel()
        guardTask = nil
        guardChecks?.cancel()
        guardChecks = nil
        guardGeneration += 1
        guardContinuation?.finish()
        guardContinuation = nil
        guardRereads = 0
    }

    private func enqueueGuardCheck(crewKey: CrewKey, serial: Int, generation: Int) {
        // A loop that was stopped mid-event queues nothing for the guard that replaced it.
        guard generation == guardGeneration else { return }
        let previous = guardChecks
        // Counted now, not when the task starts: from here no other run takes the turn.
        guardTickets += 1
        guardChecks = Task { [weak self] in
            await previous?.value
            await self?.runGuardCheckHook()
            guard !Task.isCancelled else {
                await self?.guardTicketDone()
                return
            }
            await self?.connectGuardFired(crewKey: crewKey, serial: serial, generation: generation)
        }
    }

    private func noteGuardHandled() {
        guardHandled += 1
    }

    /// Lets the guard's loop decide about every handshake the run's watcher saw, so that its check is
    /// queued (and holds the turn for itself) before this run hands the turn on. Bounded: a yield is
    /// all it needs; no guard, nothing to wait for.
    private func waitForGuardToHandle(throughWatcherCount seen: Int, since start: Int) async {
        guard guardTask != nil else { return }
        var tries = 0
        while guardHandled < start + seen, tries < 1_000 {
            await Task.yield()
            tries += 1
        }
    }

    private func noteGuardHandshake() -> Int {
        guardHandshakes += 1
        return guardHandshakes
    }

    /// Sets the barrier after every handshake the run's watcher saw: first lets the guard's
    /// loop count them (bounded: a yield is all it needs; no guard, nothing to wait for).
    private func skipGuardHandshakes(throughWatcherCount seen: Int, since start: Int) async {
        guard guardTask != nil else { return }
        var tries = 0
        while guardHandshakes < start + seen, tries < 1_000 {
            await Task.yield()
            tries += 1
        }
        guardBarrier = guardHandshakes
    }

    /// Whether this handshake answers one of our re-reads. A connect supersedes any.
    private func takeGuardReread(afterConnect: Bool) -> Bool {
        if afterConnect {
            guardRereads = 0
            return false
        }
        guard guardRereads > 0 else { return false }
        guardRereads -= 1
        return true
    }

    // MARK: Runs

    /// `runPlan`, then the persisted set is brought up to date whatever the end: a run that ends
    /// with the node known clean (a confirmed discard, a delivered commit followed by the restart,
    /// a transaction that never opened) no longer lists it. A failed save is not fatal: the older,
    /// larger set stays, which is the safe direction.
    private func run(_ plan: NodeConfigPlan) async throws -> NodeConfigReport {
        do {
            let report = try await runPlan(plan)
            await saveMarksIfChanged()
            return report
        } catch {
            await saveMarksIfChanged()
            throw error
        }
    }

    private func runPlan(_ plan: NodeConfigPlan) async throws -> NodeConfigReport {
        let watcher = await NodeConfigWatcher(session: session, clock: clock)
        defer { watcher.stop() }
        defer {
            openTransactionNode = nil
            markedForOpen = nil
        }
        let guardCountAtStart = guardHandshakes
        let first = try await completeState(watcher: watcher)
        let me = first.0
        var state = first.1
        if isUnconfirmed(me) {
            // Spec 13.4 "An unconfirmed node": a new discard reboot, confirmed, before anything is
            // read or compared; if it is not confirmed nothing is written.
            let failure = NodeConfigError.writeFailed(
                step: Self.previousTransactionStep, reason: "an earlier transaction may still be open on the node")
            let error = await discardTransaction(
                stepLabel: Self.previousTransactionStep, failure, node: me, watcher: watcher,
                guardCountAtStart: guardCountAtStart, writesOnCancel: false)
            guard case .transactionDiscarded(_, _, .confirmed) = error else { throw error }
            try await awaitReady(watcher)
            state = try await completeState(watcher: watcher).1
        }
        let diff = plan.diff(against: state)
        guard !diff.writes.isEmpty else { return NodeConfigReport(developmentKeepNodePin: !plan.pinGiven) }

        // On disk before the plan writes anything, so before `begin_edit_settings` is handed over: a
        // process killed from there on comes back with the node marked. A store that cannot take it
        // fails the run with nothing written. (If the transaction never opens, the end of the run
        // saves the set without the node again.)
        if diff.writes.contains(.beginEditSettings) { try await persistOpenMark(of: me) }

        var current = state
        var written: [String] = []
        var inTransaction = false
        var commit: CommitHandedOver?
        for step in diff.writes {
            if step == .beginEditSettings {
                inTransaction = true
                openTransactionNode = me
            }
            writeHandedOver = false
            do {
                // A cancel between two writes (spec 13.4 "Cancelling"): before the transaction the
                // run just stops; inside it the cancel counts as a failure of this write (below).
                try Task.checkCancellation()
                if step == .commitEditSettings {
                    // Throws only for a commit that failed or never left (the catch below discards);
                    // once it is handed over and not refused, the outcome is `commit`, whatever follows.
                    commit = try await performCommit(step, state: current, to: me, watcher: watcher)
                    written.append(step.label)
                } else {
                    try await write(step, state: current, to: me, watcher: watcher)
                    written.append(step.label)
                    current = step.applied(to: current)
                }
            } catch let caught where inTransaction && (caught is NodeConfigError || caught is CancellationError) {
                // A cancel that stopped `begin_edit_settings` before the node saw it opened no
                // transaction: nothing to discard (spec 13.4 "Cancelling"). Every other cancel inside
                // the transaction fails the step like any other write.
                if caught is CancellationError, step == .beginEditSettings, !writeHandedOver { throw caught }
                // A partial plan is never committed; channels written before stay.
                let failure = (caught as? NodeConfigError) ?? NodeConfigError.writeFailed(step: step.label, reason: Self.describe(caught))
                throw await discardTransaction(
                    stepLabel: step.label, failure, node: me, watcher: watcher, guardCountAtStart: guardCountAtStart)
            }
        }
        guard let commit else {
            try await refresh(watcher: watcher)
            let after = try await readyState().1
            return NodeConfigReport(
                differs: diff.differs, written: written, remaining: plan.diff(against: after).differs,
                developmentKeepNodePin: !plan.pinGiven)
        }

        // The commit was handed over (spec 13.4 "The commit"): how it is known decides what follows.
        let why: String
        let baseMs: Int64
        switch commit {
        case .delivered(let answeredAtMs, let before):
            switch await awaitCommitRestart(since: before, node: me, watcher: watcher) {
            case .restarted:
                // The node saved everything and was seen to restart: the transaction is closed.
                await clearUnconfirmed(me)
                await session.releaseSendHold()
                await restartSeenHook?()
                await waitForGuardToHandle(throughWatcherCount: watcher.snapshot().handshakes, since: guardCountAtStart)
                try await awaitReady(watcher)
                let after = try await readyState()
                // The link may have come back to another node since the restart was seen.
                guard after.0 == me else { throw NodeConfigError.notReady }
                return NodeConfigReport(
                    differs: diff.differs, written: written, remaining: plan.diff(against: after.1).differs,
                    developmentKeepNodePin: !plan.pinGiven, commitEvidence: .answered)
            case .cancelled:
                // Stops waiting, no readback; the node stays marked until its restart is seen.
                unconfirmed.insert(me)
                await watchForRestart(of: me)
                await settleRestartHold(node: me, baseMs: answeredAtMs)
                throw CancellationError()
            case .neverBack:
                throw NodeConfigError.timedOut("the node did not come back after the reboot")
            case .linkStayedUp:
                why = "the node was not seen to restart after the commit"
                baseMs = answeredAtMs
            }
        case .unknown(let reason, let handedOverAtMs):
            why = reason
            baseMs = handedOverAtMs
        }

        // Unknown from here: a failed write of the transaction, whether or not the node got the
        // commit (a reboot sent twice is harmless).
        if Task.isCancelled {
            // A cancel while the commit is unknown writes no reboot (spec 13.4 "Cancelling").
            await markUnconfirmed(me)
            await settleRestartHold(node: me, baseMs: baseMs)
            let note = "reboot not sent: \(Self.cancelledReason)"
            let reason = why == Self.cancelledReason ? note : "\(why); \(note)"
            throw NodeConfigError.commitUnconfirmed(reason: reason, reboot: .neverDelivered)
        }
        let failure = NodeConfigError.writeFailed(step: NodeConfigStep.commitEditSettings.label, reason: why)
        let ended = await discardTransaction(
            stepLabel: NodeConfigStep.commitEditSettings.label, failure, node: me, watcher: watcher,
            guardCountAtStart: guardCountAtStart, writesOnCancel: false, fallbackBaseMs: baseMs)
        guard case .transactionDiscarded(_, let reason, let rebootState) = ended else { throw ended }
        guard rebootState == .confirmed else {
            throw NodeConfigError.commitUnconfirmed(reason: reason, reboot: rebootState)
        }
        // The dump of the new handshake is the node's saved configuration, whether the commit arrived or not.
        try await awaitReady(watcher)
        let after = try await readyState().1
        return NodeConfigReport(
            differs: diff.differs, written: written, remaining: plan.diff(against: after).differs,
            developmentKeepNodePin: !plan.pinGiven, commitEvidence: .verifiedByRestart)
    }

    private static let cancelledReason = "run cancelled"

    /// A commit that was handed over and not refused (spec 13.4 "The commit").
    private enum CommitHandedOver {
        /// Answered res 0 in time and before any link loss. `before`: the watcher at the hand-over.
        case delivered(answeredAtMs: Int64, before: NodeConfigWatcher.Snapshot)
        /// No such answer: the hold stays on while the discard reboot takes over. `handedOverAtMs`
        /// is the fallback for the end of the restarting period when no reboot gets written.
        case unknown(why: String, handedOverAtMs: Int64)
    }

    /// Hands `commit_edit_settings` over and decides its outcome (spec 13.4). The session starts the
    /// restart hold in the same turn as the write. Throws for a commit the node refused, one that
    /// failed to be handed over, or a cancel before it was (all failures of the write: the caller
    /// discards); after the hand-over it never throws.
    private func performCommit(
        _ step: NodeConfigStep, state: NodeConfigState, to me: UInt32, watcher: NodeConfigWatcher
    ) async throws -> CommitHandedOver {
        guard let admin = step.adminMessage(current: state), let payload = try? admin.serializedData() else {
            throw NodeConfigError.writeFailed(step: step.label, reason: "could not encode")
        }
        let packet = OutgoingPacket(
            portNum: Int(PortNum.adminApp.rawValue), payload: payload, to: me, channel: 0, wantAck: false)
        let before = watcher.snapshot()
        let id: UInt32
        do {
            id = try await session.send(packet, expectingNode: me, holdsNodeOnWrite: true)
        } catch PacketSendError.notReady {
            throw NodeConfigError.notReady
        } catch is CancellationError {
            throw CancellationError()  // not handed to the node
        } catch {
            throw NodeConfigError.writeFailed(step: step.label, reason: Self.describe(error))
        }
        writeHandedOver = true
        let handedOverAt = clock.nowMs()
        _ = await watcher.wait(timeoutMs: timeouts.writeMs) { s in
            s.outcomes[id]?.contains { $0 != .heardOnMesh } == true ? true : nil
        }

        // Decided on what the watcher holds now; an answer that arrives later is never looked at.
        let snap = watcher.snapshot()
        func sinceHandOver(_ atMs: Int64) -> Int64 { max(0, atMs - handedOverAt) }
        var answer: (atMs: Int64, res: Int32)?
        var lostAtMs = snap.linkLosses.first { $0.connection == before.connections && $0.atMs >= handedOverAt }?.atMs
        let answeredAt = snap.outcomeAtMs[id] ?? handedOverAt
        switch snap.outcomes[id]?.first(where: { $0 != .heardOnMesh }) {
        case .handedToNode?:
            answer = (sinceHandOver(answeredAt), 0)
        case .rejectedByNode(let code)?:
            answer = (sinceHandOver(answeredAt), Int32(code))
        case .failed(_, let name)?:
            throw NodeConfigError.writeFailed(step: step.label, reason: name)
        case .tooLarge?:
            throw NodeConfigError.writeFailed(step: step.label, reason: "TOO_LARGE")
        case .linkLost?:
            lostAtMs = lostAtMs ?? answeredAt  // the client stopped the session: no loss was recorded
        case .heardOnMesh?, nil:
            break
        }
        let verdict = Self.commitOutcome(
            answer: answer, linkLostAtMs: lostAtMs.map(sinceHandOver), limitMs: timeouts.writeMs)
        switch verdict {
        case .delivered:
            return .delivered(answeredAtMs: answeredAt, before: before)
        case .failed:
            throw NodeConfigError.writeRejected(step: step.label, code: Int(answer?.res ?? 0))
        case .unknown:
            let why: String
            if Task.isCancelled {
                why = Self.cancelledReason
            } else if lostAtMs != nil {
                why = "link lost"
            } else {
                why = "no QueueStatus for \(step.label)"
            }
            return .unknown(why: why, handedOverAtMs: handedOverAt)
        }
    }

    private enum CommitRestart {
        case restarted, cancelled, linkStayedUp, neverBack
    }

    /// After a delivered commit: the link goes down (not because the client stopped it) within
    /// `rebootStartMs`, then a handshake completes within `reconnectMs` (spec 13.4), on `node`: the
    /// dump of another node says nothing about this one.
    private func awaitCommitRestart(
        since before: NodeConfigWatcher.Snapshot, node: UInt32, watcher: NodeConfigWatcher
    ) async -> CommitRestart {
        let wentDown = await watcher.wait(timeoutMs: timeouts.rebootStartMs) { s in
            s.downs > before.downs ? true : nil
        }
        guard wentDown != nil else { return Task.isCancelled ? .cancelled : .linkStayedUp }
        let back = await watcher.wait(timeoutMs: timeouts.reconnectMs) { s in
            s.downs > before.downs && s.handshakes > s.handshakesAtLastDown && s.isReady
                && s.connectionNodes.last == node ? true : nil
        }
        guard back != nil else { return Task.isCancelled ? .cancelled : .neverBack }
        return .restarted
    }

    private func runRemoval(crewKey: CrewKey) async throws -> NodeConfigReport {
        try? await ensureMarksLoaded()  // the removal is not blocked by storage
        let watcher = await NodeConfigWatcher(session: session, clock: clock)
        defer { watcher.stop() }
        let (me, state) = try await completeState(watcher: watcher)
        guard let removals = state.connectRemovals(crewKey: crewKey) else { throw NodeConfigError.notConfiguredForCrew }
        guard !removals.isEmpty else { return NodeConfigReport(transactionUnconfirmed: isUnconfirmed(me)) }
        let extra = state.enabledExtraChannels
        var written: [String] = []
        for step in removals {
            try await write(step, state: state, to: me, watcher: watcher)
            written.append(step.label)
        }
        try await refresh(watcher: watcher)
        let after = try await readyState().1
        return NodeConfigReport(
            differs: extra.map { "channel[\($0)].role" }, written: written,
            remaining: after.enabledExtraChannels.map { "channel[\($0)].role" },
            transactionUnconfirmed: isUnconfirmed(me))
    }

    /// What the discard reboot did, for the end of the restarting period.
    private final class DiscardLedger {
        /// When the last reboot write returned (handed to the node).
        var lastHandOverMs: Int64?
        /// When the last delivered reboot was answered.
        var lastAnswerMs: Int64?
    }

    /// Spec 13.4: runs the discard (below) with the node held as restarting from the moment the
    /// failure is detected, and settles the hold, the unconfirmed mark and the guard when it ends.
    /// A confirmed discard releases the hold at the new handshake and clears the mark; an abandoned
    /// or cancelled one keeps the node held until the later of that moment and the earlier of the
    /// next link loss and 10 s after the later of the last reboot's hand-over and the answer to the
    /// last delivered reboot (`fallbackBaseMs` when no reboot was written) and marks it.
    /// `writesOnCancel`: a cancel already pending when the failure is detected still writes the one
    /// reboot (a failed write inside the transaction); an unknown commit or a run on a marked node
    /// writes none for a cancel.
    private func discardTransaction(
        stepLabel: String, _ failure: NodeConfigError, node: UInt32, watcher: NodeConfigWatcher,
        guardCountAtStart: Int, writesOnCancel: Bool = true, fallbackBaseMs: Int64? = nil
    ) async -> NodeConfigError {
        await session.holdSends(node: node)
        let ledger = DiscardLedger()
        let error = await runDiscard(
            stepLabel: stepLabel, failure, node: node, watcher: watcher, ledger: ledger, writesOnCancel: writesOnCancel)
        discardsEnded += 1
        if case .transactionDiscarded(_, _, .confirmed) = error {
            await clearUnconfirmed(node)
            dumpReadAtDiscards = discardsEnded
            await session.releaseSendHold()
            // The check for the handshake that confirmed it is queued before the turn goes on.
            await waitForGuardToHandle(throughWatcherCount: watcher.snapshot().handshakes, since: guardCountAtStart)
        } else {
            await markUnconfirmed(node)
            await settleRestartHold(node: node, baseMs: [ledger.lastHandOverMs, ledger.lastAnswerMs].compactMap { $0 }.max() ?? fallbackBaseMs)
            // Spec 13.4: the node may still hold the open transaction, so the check runs on no
            // handshake that completed before now, only on a later one.
            await skipGuardHandshakes(throughWatcherCount: watcher.snapshot().handshakes, since: guardCountAtStart)
        }
        return error
    }

    /// Spec 13.4: after a failed write inside the transaction, reboot the node so it
    /// drops the open transaction unsaved. The reboot is delivered by its own
    /// `QueueStatus` (res 0, its packet id) and confirmed by a node-caused link loss at
    /// least 1 s after that answer plus a new handshake with `node`. Until then it is
    /// pending: written first on every connection to `node`, and again on a live link
    /// every `DiscardTiming.repeatSpacingMs` (refused, unanswered, or no restart), until
    /// `deadlineMs` after the failure. The run holds the executor, so the connect guard's
    /// check waits (and skips the handshakes of an unconfirmed discard). The reason holds
    /// what went wrong; what to do about an open transaction is the client's to say.
    /// Cancelling (spec 13.4): a cancel while the discard is pending stops it at once and abandons
    /// it like the 90 s limit (no reboot on this or a later connection; nothing more is written
    /// and the report is where the run had got to). A run cancelled when the failure is detected
    /// (a cancel inside the transaction counts as a failure of the next write) still writes the
    /// reboot once, in a task the cancel does not reach, and reports it without waiting for the
    /// answer or the restart. Returns the error to report.
    private func runDiscard(
        stepLabel: String, _ failure: NodeConfigError, node: UInt32, watcher: NodeConfigWatcher,
        ledger: DiscardLedger, writesOnCancel: Bool
    ) async -> NodeConfigError {
        let reason = Self.describe(failure)
        func discarded(_ state: NodeConfigRebootState, _ note: String? = nil) -> NodeConfigError {
            .transactionDiscarded(step: stepLabel, reason: note.map { "\(reason); \($0)" } ?? reason, reboot: state)
        }
        // Counted from the moment the failure was detected (this call).
        let deadline = clock.nowMs() + discardTiming.deadlineMs
        let answerWaitMs = discardTiming.answerWaitMs
        let gapMs = discardTiming.repeatSpacingMs
        guard let admin = NodeConfigStep.discardReboot.adminMessage(current: NodeConfigState()),
              let payload = try? admin.serializedData()
        else { return discarded(.neverDelivered, "reboot not sent: could not encode") }

        var delivered = false
        var problem: String?
        var sawOtherNode = false
        /// Delivered on this connection and waiting for the node to restart.
        var awaiting: (connection: Int, answeredAtMs: Int64)?
        /// The connection the next two belong to.
        var current = -1
        var lastWriteAtMs: Int64?
        var answeredAtMs: Int64?
        /// The run was cancelled: the state it had reached, nothing more written.
        /// `writtenId`: a reboot that was already written, whose answer is not awaited.
        func cancelled(writtenId: UInt32? = nil) -> NodeConfigError {
            if let id = writtenId, watcher.snapshot().outcomes[id]?.contains(.handedToNode) == true {
                delivered = true
                ledger.lastAnswerMs = watcher.snapshot().outcomeAtMs[id] ?? ledger.lastAnswerMs
            }
            if delivered { return discarded(.deliveredNoRestartSeen, "run cancelled") }
            guard writtenId != nil else {
                return discarded(.neverDelivered, problem.map { "\($0); run cancelled" } ?? "reboot not sent: run cancelled")
            }
            let note = "reboot written, answer not awaited: run cancelled"
            return discarded(.neverDelivered, problem.map { "\($0); \(note)" } ?? note)
        }

        /// One reboot write, pinned to `node`: never a remote admin packet through another node
        /// the snapshot is behind on. The send may wait for a free slot in the node's queue (up
        /// to 30 s): it is cancelled at the deadline, so no reboot is written after it. In an
        /// unstructured task, so that `propagateCancel` decides whether the run's cancel reaches
        /// it (session.send throws `CancellationError` for a cancelled task).
        func writeReboot(propagateCancel: Bool) async -> Result<UInt32, Error> {
            let packet = OutgoingPacket(
                portNum: Int(PortNum.adminApp.rawValue), payload: payload, to: node, channel: 0, wantAck: false)
            let session = self.session
            let sender = Task { try await session.send(packet, expectingNode: node, isDiscardReboot: true) }
            let cutoff = Task { [clock] in
                // At `deadline`; one already past still gives the send 1 ms (the floor this timer
                // always had), so the clock is read again only for that case.
                do { try await clock.sleep(untilMs: max(deadline, clock.nowMs() + 1)) } catch { return }
                sender.cancel()
            }
            let sent: Result<UInt32, Error>
            if propagateCancel {
                sent = await withTaskCancellationHandler { await sender.result } onCancel: { sender.cancel() }
            } else {
                sent = await sender.result
            }
            cutoff.cancel()
            if case .success = sent { ledger.lastHandOverMs = clock.nowMs() }
            return sent
        }

        // Cancelled when the failure is detected: the cancel counts as a failure of the next
        // write, so the discard reboot is written once now (only on a connection to `node`),
        // with no repeat and no wait for the answer or the restart.
        if writesOnCancel, Task.isCancelled {
            let snap = watcher.snapshot()
            guard snap.isReady, snap.connections > 0, snap.connectionNodes[snap.connections - 1] == node else {
                return cancelled()
            }
            switch await writeReboot(propagateCancel: false) {
            case .success(let id): return cancelled(writtenId: id)
            case .failure(let error):
                problem = "reboot not sent: \(Self.describe(error))"
                return cancelled()
            }
        }

        while clock.nowMs() < deadline {
            if Task.isCancelled { return cancelled() }
            let snap = watcher.snapshot()
            if let waiting = awaiting {
                if let loss = snap.linkLosses.first(where: { $0.connection == waiting.connection }) {
                    if Self.linkLossConfirms(answeredAtMs: waiting.answeredAtMs, lostAtMs: loss.atMs) {
                        if snap.connections > waiting.connection {
                            if snap.connectionNodes[waiting.connection] == node { return discarded(.confirmed) }
                            awaiting = nil
                        }
                    } else {
                        awaiting = nil
                    }
                } else if snap.connections != waiting.connection {
                    awaiting = nil
                }
            }

            // Only a connection to the node whose transaction failed is written to.
            guard snap.isReady, snap.connections > 0, snap.connectionNodes[snap.connections - 1] == node else {
                if snap.isReady { sawOtherNode = true }
                _ = await watcher.wait(timeoutMs: deadline - clock.nowMs()) { s in
                    s.isReady && (s.connections != snap.connections || (snap.linkUp && !snap.isReady)) ? true : nil
                }
                continue
            }
            let connection = snap.connections
            if connection != current {
                current = connection
                lastWriteAtMs = nil
                answeredAtMs = nil
            }
            let now = clock.nowMs()
            if let last = lastWriteAtMs, now < max(last, answeredAtMs ?? last) + gapMs {
                let due = min(max(last, answeredAtMs ?? last) + gapMs, deadline)
                _ = await watcher.wait(timeoutMs: due - now) { s in
                    s.linkLosses.count > snap.linkLosses.count || s.connections != connection || !s.linkUp ? true : nil
                }
                continue
            }

            lastWriteAtMs = now
            answeredAtMs = nil
            let sent = await writeReboot(propagateCancel: true)
            if Task.isCancelled {
                if case .success(let written) = sent { return cancelled(writtenId: written) }
                return cancelled()
            }
            let id: UInt32
            do {
                id = try sent.get()
            } catch is CancellationError {
                continue
            } catch PacketSendError.notReady {
                // The link went down since the snapshot: wait for the watcher to see it.
                lastWriteAtMs = nil
                _ = await watcher.wait(timeoutMs: min(1_000, max(1, deadline - clock.nowMs()))) { s in
                    s.version != snap.version ? true : nil
                }
                continue
            } catch {
                problem = "reboot not sent: \(Self.describe(error))"
                continue
            }
            let outcome = await watcher.wait(timeoutMs: min(answerWaitMs, deadline - clock.nowMs())) { s in
                s.outcomes[id]?.first { $0 != .heardOnMesh }
            }
            // A wait cut short by the cancel is no missing answer.
            if Task.isCancelled, outcome == nil { return cancelled(writtenId: id) }
            switch outcome {
            case .handedToNode?:
                delivered = true
                let at = watcher.snapshot().outcomeAtMs[id] ?? clock.nowMs()
                answeredAtMs = at
                ledger.lastAnswerMs = at
                // The restart is measured from the earliest answer on this connection.
                if awaiting?.connection != connection { awaiting = (connection, at) }
            case .rejectedByNode(let code)?:
                problem = "reboot refused by the node (code \(code))"
            case .linkLost?:
                problem = "reboot not delivered: link lost"
            case .failed(_, let name)?:
                problem = "reboot failed: \(name)"
            case .tooLarge?:
                problem = "reboot failed: TOO_LARGE"
            case .heardOnMesh?, nil:
                problem = "reboot not answered"
            }
        }
        if delivered { return discarded(.deliveredNoRestartSeen) }
        let why = problem ?? (sawOtherNode
            ? "reboot not sent: the link came back to another node"
            : "reboot not sent: the link did not come back")
        return discarded(.neverDelivered, why)
    }

    private func runSOS(_ payload: Data) async throws -> NodeConfigSOSReport {
        try? await ensureMarksLoaded()  // an SOS is never blocked by storage
        let watcher = await NodeConfigWatcher(session: session, clock: clock)
        defer { watcher.stop() }
        // Step 1 (spec 13.6) starts on the node as it is after any restarting period (`exclusive`
        // waited for it): a discard that ended since the dump was read may have left it stale.
        if dumpReadAtDiscards != discardsEnded { try await refresh(watcher: watcher) }
        // A complete dump, and no enabled channel above 0 but the SOS
        // channel an interrupted SOS left at index 1, on any node.
        let (me, state) = try await completeState(watcher: watcher)
        guard NodeConfigSOS.preconditionHolds(state.channels) else { throw NodeConfigError.extraChannelsPresent }
        // Cancellable only until step 1 has finished: nothing is written before this point. No
        // suspension between this check and the task below.
        try Task.checkCancellation()
        // From the add on, the removal and the readback must be attempted whatever happens
        // (spec 13.6 step 4), the caller giving up included: an unstructured task does not
        // inherit its cancellation, and the caller still gets the report.
        return await Task { await self.runSOSAfterCheck(payload, me: me, state: state, watcher: watcher) }.value
    }

    private func runSOSAfterCheck(
        _ payload: Data, me: UInt32, state: NodeConfigState, watcher: NodeConfigWatcher
    ) async -> NodeConfigSOSReport {
        var report = NodeConfigSOSReport()
        var added = false
        do {
            try await write(.setChannel(NodeConfigSOS.add), state: state, to: me, watcher: watcher)
            added = true
        } catch {
            report.failures.append("add channel: \(Self.describe(error))")
        }
        if added {
            do {
                let packet = OutgoingPacket(
                    portNum: Int(PortNum.textMessageApp.rawValue), payload: payload, to: MeshKit.broadcastNode,
                    channel: UInt32(NodeConfigSOS.channelIndex), wantAck: false, hopLimit: MeshKit.defaultHopLimit)
                try await sendAndWait(packet, label: "sos text", node: me, watcher: watcher)
                report.sent = true
            } catch {
                report.failures.append("send: \(Self.describe(error))")
            }
        }
        // Attempted whatever happened above: a failed add may still have landed.
        do {
            try await write(.disableChannel(NodeConfigSOS.channelIndex), state: state, to: me, watcher: watcher)
        } catch {
            report.failures.append("remove channel: \(Self.describe(error))")
        }
        do {
            try await refresh(watcher: watcher)
            report.channelRemoved = try await readyState().1.enabledExtraChannels.isEmpty
            if !report.channelRemoved { report.failures.append("readback: a channel above 0 is still enabled") }
        } catch {
            report.failures.append("readback: \(Self.describe(error))")
        }
        return report
    }

    /// The check for the handshake numbered `serial`; skipped when a discard that ended
    /// unconfirmed came after that handshake (it ran while the discard was pending), and when the
    /// guard was stopped or restarted since it was queued. Decided once the check has the turn and
    /// before it waits for a restarting period: a check that is skipped has nothing to wait for.
    private func connectGuardFired(crewKey: CrewKey, serial: Int, generation: Int) async {
        func due() -> Bool { generation == guardGeneration && serial > guardBarrier }
        func tell(_ event: NodeConfigGuardEvent) {
            if generation == guardGeneration { guardContinuation?.yield(event) }
        }
        do {
            let report = try await exclusive(waitsForRestartHold: due(), guardCheck: true) { () -> NodeConfigReport? in
                guard due() else { return nil }
                return try await self.runRemoval(crewKey: crewKey)
            }
            if let report, !report.differs.isEmpty { tell(.removed(report)) }
        } catch is CancellationError {
            // The guard was restarted or stopped while this check waited: nothing to tell the new stream.
            return
        } catch NodeConfigError.notConfiguredForCrew {
            tell(.notConfiguredForCrew)
        } catch let error as NodeConfigError {
            tell(.failed(error))
        } catch {
            tell(.failed(.writeFailed(step: "connect guard", reason: Self.describe(error))))
        }
    }

    // MARK: Steps

    private func readyState() async throws -> (UInt32, NodeConfigState) {
        guard case .ready(let me) = await session.state(), let state = await session.nodeConfigState() else {
            throw NodeConfigError.notReady
        }
        return (me, state)
    }

    /// The ready state, re-read once if the dump lacked a channel slot or our own
    /// user: planning against defaults could disable nothing or reset `is_licensed`.
    /// `mayReread` false: an incomplete dump is final (a re-read would end a restart hold).
    private func completeState(
        watcher: NodeConfigWatcher, mayReread: Bool = true, refreshMs: Int64? = nil
    ) async throws -> (UInt32, NodeConfigState) {
        let first = try await readyState()
        if first.1.isComplete { return first }
        if !mayReread { throw NodeConfigError.incompleteConfig }
        try await refresh(watcher: watcher, timeoutMs: refreshMs)
        let second = try await readyState()
        guard second.1.isComplete else { throw NodeConfigError.incompleteConfig }
        return second
    }

    /// The session reads `.ready` a moment after the handshake the watcher counted.
    private func awaitReady(_ watcher: NodeConfigWatcher) async throws {
        let ready = await watcher.wait(timeoutMs: timeouts.refreshMs) { s in s.isReady ? true : nil }
        guard ready != nil else {
            try Task.checkCancellation()
            throw NodeConfigError.notReady
        }
    }

    /// One admin message to our own node (spec 13.4 "Sending admin messages").
    private func write(
        _ step: NodeConfigStep, state: NodeConfigState, to me: UInt32, watcher: NodeConfigWatcher
    ) async throws {
        guard let admin = step.adminMessage(current: state) else { return }
        let payload: Data
        do {
            payload = try admin.serializedData()
        } catch {
            throw NodeConfigError.writeFailed(step: step.label, reason: "could not encode")
        }
        let packet = OutgoingPacket(
            portNum: Int(PortNum.adminApp.rawValue), payload: payload, to: me, channel: 0, wantAck: false)
        try await sendAndWait(packet, label: step.label, node: me, watcher: watcher)
    }

    /// Sends and waits for the node's QueueStatus. Not handed to the node, or refused by it, always
    /// throws. `node` is the node the run is for (its dump was checked): a link that came back to
    /// another node must not receive the packet, as a remote admin packet or as the SOS text on
    /// that node's channel 1 (`notReady`). (The commit has its own wait, `performCommit`.)
    private func sendAndWait(
        _ packet: OutgoingPacket, label: String, node: UInt32, watcher: NodeConfigWatcher
    ) async throws {
        let id: UInt32
        do {
            id = try await session.send(packet, expectingNode: node)
            writeHandedOver = true
        } catch PacketSendError.notReady {
            throw NodeConfigError.notReady
        } catch is CancellationError {
            throw CancellationError()  // not handed to the node
        } catch {
            throw NodeConfigError.writeFailed(step: label, reason: Self.describe(error))
        }
        let outcome = await watcher.wait(timeoutMs: timeouts.writeMs) { snapshot in
            snapshot.outcomes[id]?.first { $0 != .heardOnMesh }
        }
        switch outcome {
        case .handedToNode?:
            return
        case .rejectedByNode(let code)?:
            throw NodeConfigError.writeRejected(step: label, code: code)
        case .linkLost?:
            throw NodeConfigError.writeFailed(step: label, reason: "link lost")
        case .failed(_, let name)?:
            throw NodeConfigError.writeFailed(step: label, reason: name)
        case .tooLarge?:
            throw NodeConfigError.writeFailed(step: label, reason: "TOO_LARGE")
        case .heardOnMesh?, nil:
            // A wait cut short by the cancel is no missing answer; the write itself was handed over.
            if Task.isCancelled { throw CancellationError() }
            throw NodeConfigError.timedOut("no QueueStatus for \(label)")
        }
    }

    /// Waits, at most `checkRefreshMs`, until the session is no longer `.handshaking` (ready again,
    /// or the link is gone). Not cut short by a cancel: the wait runs in an unstructured task, so a
    /// cancelled check still keeps the turn until the handshake is over (N48).
    private func settleHandshake(watcher: NodeConfigWatcher) async {
        // Counted before the state read: a handshake that ends in that hop must still be seen.
        let base = watcher.snapshot().handshakes
        guard case .handshaking = await session.state() else { return }
        let ms = timeouts.checkRefreshMs
        _ = await Task { () -> Bool? in
            await watcher.wait(timeoutMs: ms) { s in
                (s.handshakes > base && s.isReady) || !s.linkUp ? true : nil
            }
        }.value
    }

    private func refresh(watcher: NodeConfigWatcher, timeoutMs: Int64? = nil) async throws {
        let before = watcher.snapshot()
        // Counted before asking, so the guard cannot see the handshake first.
        if guardTask != nil { guardRereads += 1 }
        do {
            try await session.refreshConfig()
        } catch {
            if guardTask != nil { guardRereads = max(0, guardRereads - 1) }
            throw NodeConfigError.notReady
        }
        let done = await watcher.wait(timeoutMs: timeoutMs ?? timeouts.refreshMs) { s in
            s.handshakes > before.handshakes && s.isReady ? true : nil
        }
        guard done != nil else {
            // A late handshake must not pass for a re-read: let the guard check it.
            guardRereads = 0
            try Task.checkCancellation()
            throw NodeConfigError.timedOut("no fresh config dump")
        }
        dumpReadAtDiscards = discardsEnded
    }

    // MARK: Serialisation

    /// One run at a time, first come first served, except that a connect-guard check goes before every
    /// other waiting run (`guardCheck`; spec 13.6 step 1: the section 13.5 check runs first on the
    /// handshake that ended a restarting period). A caller waiting in line, or for a restarting
    /// period (`waitsForRestartHold`, spec 13.4), can be cancelled: it leaves the line and the body
    /// never runs.
    private func exclusive<T: Sendable>(
        waitsForRestartHold: @autoclosure () -> Bool = true, guardCheck: Bool = false, _ body: () async throws -> T
    ) async throws -> T {
        try await acquire(guardCheck: guardCheck)
        var owned = true
        defer { if owned { release() } }
        try Task.checkCancellation()
        // Asked once the turn is ours (a guard check decides on the state it finds then).
        if waitsForRestartHold() { try await waitForRestartHoldToEnd() }
        // A guard check that was queued meanwhile goes first; this run is next after it.
        while !guardCheck, guardTickets > 0 {
            owned = false
            release()
            try await acquire(guardCheck: false, front: true)
            owned = true
            try Task.checkCancellation()
        }
        return try await body()
    }

    private func acquire(guardCheck: Bool, front: Bool = false) async throws {
        do {
            if !busy, guardCheck || (guardTickets == 0 && waiters.isEmpty) {
                busy = true
            } else {
                try await waitInLine(priority: guardCheck, front: front)
            }
        } catch {
            if guardCheck { guardTicketDone() }
            throw error
        }
        if guardCheck { guardTickets -= 1 }
    }

    private func release() {
        batchingStatus {
            busy = false
            pump()
        }
    }

    /// Hands the free turn on: to a guard check first, else to the first waiter, unless a guard check
    /// is on its way (it takes the turn when it arrives).
    private func pump() {
        guard !busy else { return }
        if let index = waiters.firstIndex(where: \.priority) {
            grant(index)
        } else if guardTickets == 0, !waiters.isEmpty {
            grant(0)
        }
    }

    private func grant(_ index: Int) {
        busy = true
        waiters.remove(at: index).continuation.resume()  // ownership passes straight on
    }

    /// A guard check that will not need the turn after all (cancelled before it started).
    private func guardTicketDone() {
        batchingStatus {
            guardTickets -= 1
            pump()
        }
    }

    private func waitInLine(priority: Bool, front: Bool) async throws {
        let id = nextWaiterId
        nextWaiterId += 1
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let ahead = waiters.filter(\.priority).count
                let index = priority ? ahead : front ? ahead : waiters.count
                waiters.insert(Waiter(id: id, priority: priority, continuation: continuation), at: index)
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }

    private func cancelWaiter(_ id: Int) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }  // already handed the turn
        waiters.remove(at: index).continuation.resume(throwing: CancellationError())
    }

    /// A run starts once the restarting period of the one before it has ended (spec 13.4): a timed
    /// hold from an abandoned or cancelled discard (or commit) ends at its time or at the next link
    /// loss; in the latter case the run then waits for the next completed handshake with that node,
    /// at most `reconnectMs` (90 s; past that it fails as `notReady`), and lets the guard's check for
    /// that handshake go first. One executor per `Session` is assumed: an untimed hold belongs to a
    /// run of this executor, and none is going, so one found here is stale (and is released, which
    /// would also end the hold of another executor's run).
    private func waitForRestartHoldToEnd() async throws {
        guard await session.activeSendHold() != nil else { return }
        // Counted from before the watcher exists, and the watcher exists before the first wait: a
        // handshake that completes while this run is still looking at the hold is seen by both.
        let guardCountAtStart = guardHandshakes
        let watcher = await NodeConfigWatcher(session: session, clock: clock)
        defer { watcher.stop() }
        var heldNode: UInt32?
        while let hold = await session.activeSendHold() {
            guard let until = hold.untilMs else {
                await session.releaseSendHold()
                return
            }
            heldNode = hold.node
            _ = await watcher.wait(timeoutMs: until - clock.nowMs()) { s in s.isReady ? nil : true }
            try Task.checkCancellation()
        }
        await holdEndedHook?()
        guard let node = heldNode else { return }
        // Already back on that node (the hold ran out by time): this returns at once.
        let back = await watcher.wait(timeoutMs: timeouts.reconnectMs) { s in
            s.isReady && s.connectionNodes.last == node ? true : nil
        }
        guard back != nil else {
            try Task.checkCancellation()
            throw NodeConfigError.notReady
        }
        await waitForGuardToHandle(throughWatcherCount: watcher.snapshot().handshakes, since: guardCountAtStart)
    }

    // MARK: Restarting period and the unconfirmed mark (spec 13.4)

    /// Ends the hold a run leaves behind when it does not settle it: an untimed one.
    private func endUntimedRestartHold() async {
        if let hold = await session.activeSendHold(), hold.untilMs == nil { await session.releaseSendHold() }
    }

    /// The hold after a discard or a commit that was not confirmed: until `baseMs` plus 10 s (the
    /// later of the last reboot's hand-over and the answer to the last delivered one), or the next link loss. The
    /// session drops it at once if that time has passed or the link is down.
    private func settleRestartHold(node: UInt32, baseMs: Int64?) async {
        guard let baseMs else {
            await session.releaseSendHold()
            return
        }
        await session.holdSends(node: node, untilMs: baseMs + Self.restartHoldAfterAnswerMs)
    }

    private func markUnconfirmed(_ node: UInt32) async {
        unconfirmed.insert(node)
        restartWatch?.cancel()
        restartWatch = nil
        await saveMarksIfChanged()
    }

    private func clearUnconfirmed(_ node: UInt32) async {
        unconfirmed.remove(node)
        marksUnknown = false
        restartWatch?.cancel()
        restartWatch = nil
        await saveMarksIfChanged()
    }

    /// A delivered commit that a cancel cut short: the node stays marked until it is seen to restart,
    /// a link loss (not the client stopping the session) and then a handshake with it.
    private func watchForRestart(of node: UInt32) async {
        let events = await session.sessionEvents()
        restartWatch?.cancel()
        restartWatch = Task { [weak self] in
            var up = false
            var lost = false
            var first = true
            for await event in events {
                switch event {
                case .state(let state):
                    switch state {
                    case .handshaking, .ready:
                        up = true
                    case .stopped:
                        up = false
                    default:
                        // The first state is the current one: a link that is already down was lost since the commit.
                        if up || first { lost = true }
                        up = false
                    }
                    first = false
                case .handshakeComplete(let me):
                    if lost, me.nodeNum == node {
                        await self?.restartSeen(node)
                        return
                    }
                default:
                    continue
                }
            }
        }
    }

    private func restartSeen(_ node: UInt32) async {
        guard restartWatch != nil else { return }
        await clearUnconfirmed(node)
    }

    // MARK: Persisted marks (spec 13.4; the store is client behaviour, not wire)

    /// What the store should hold: the marks plus a node whose transaction is open now (a process
    /// killed mid-transaction must come back marked: its discard was still pending).
    private var persistedSet: Set<UInt32> {
        unconfirmed.union([openTransactionNode, markedForOpen].compactMap { $0 })
    }

    static let markStoreStep = "mark store"

    private func isUnconfirmed(_ node: UInt32) -> Bool { marksUnknown || unconfirmed.contains(node) }

    private static func markStoreFailure(_ error: Error) -> NodeConfigError {
        let reason = (error as? NodeMarkStoreError) == .corrupt
            ? "the mark file was unreadable and was moved aside" : error.localizedDescription
        return .writeFailed(step: markStoreStep, reason: reason)
    }

    /// Reads the store once and merges it in. A failed read is tried again at the next use (the
    /// marks stay unknown until one succeeds); callers that must not be blocked ignore the error.
    private func ensureMarksLoaded() async throws {
        guard let markStore, !marksLoaded else { return }
        let task: Task<Set<UInt32>, Error>
        if let running = marksLoad {
            task = running
        } else {
            task = Task { try await markStore.load() }
            marksLoad = task
        }
        do {
            let loaded = try await task.value
            if !marksLoaded {
                marksLoaded = true
                lastQueued = loaded
                unconfirmed.formUnion(loaded)
            }
            marksLoad = nil
        } catch NodeMarkStoreError.corrupt {
            // Not an I/O error to retry: the marks are lost, so assume the worst until a discard is confirmed.
            marksLoad = nil
            if !marksLoaded {
                marksLoaded = true
                marksUnknown = true
                lastQueued = nil
            }
        } catch {
            marksLoad = nil
            throw error
        }
    }

    /// `check` and `apply` need the marks: without them a node may be taken for clean.
    private func loadMarksOrFail() async throws {
        do { try await ensureMarksLoaded() } catch { throw Self.markStoreFailure(error) }
    }

    /// Saves in call order. `lastQueued` is set when the save is queued; a failed save forgets it.
    private func saveMarks(_ set: Set<UInt32>) async throws {
        guard let markStore else { return }
        let previous = saveTail
        lastQueued = set
        let task = Task { () throws -> Void in
            await previous?.value
            do {
                try await markStore.save(set)
            } catch {
                self.saveFailed(set)
                throw error
            }
        }
        saveTail = Task { _ = await task.result }
        try await task.value
    }

    private func saveFailed(_ set: Set<UInt32>) {
        if lastQueued == set { lastQueued = nil }
    }

    /// Saves the persisted set if the store does not hold it yet. A failure is ignored: the
    /// older set stays on disk, and a larger one is the safe direction.
    private func saveMarksIfChanged() async {
        guard markStore != nil, marksLoaded, !marksUnknown else { return }
        let set = persistedSet
        guard set != lastQueued else { return }
        try? await saveMarks(set)
    }

    /// Before `begin_edit_settings` is handed over (spec 13.4).
    private func persistOpenMark(of node: UInt32) async throws {
        guard markStore != nil else { return }
        markedForOpen = node
        let set = persistedSet
        guard set != lastQueued else { return }
        do {
            try await saveMarks(set)
        } catch {
            markedForOpen = nil
            throw Self.markStoreFailure(error)
        }
    }

    // MARK: Status (N38)

    private func localStatus() -> NodeConfigStatus {
        NodeConfigStatus(
            busy: busy, transactionOpen: isTransactionOpen, nodeRestarting: restartingMirror, markedNodes: persistedSet)
    }

    /// Tells the subscribers when the status differs from the last one told. Not while a batch
    /// runs, so a turn handed straight on does not show as idle in between.
    private func publishStatus() {
        guard statusBatch == 0 else { return }
        let status = localStatus()
        guard status != lastStatus else { return }
        lastStatus = status
        for continuation in statusSubscribers.values { continuation.yield(status) }
    }

    private func batchingStatus(_ body: () -> Void) {
        statusBatch += 1
        body()
        statusBatch -= 1
        publishStatus()
    }

    private func removeStatusSubscriber(_ id: Int) {
        statusSubscribers[id] = nil
    }

    /// One listener on the session's hold notifications for all streams, started with the first.
    private func ensureStatusPump() async {
        guard statusPump == nil else { return }
        let changes = await session.holdChanges()
        guard statusPump == nil else { return }
        statusPump = Task { [weak self] in
            for await _ in changes { await self?.refreshStatus() }
        }
    }

    /// Reads the hold from the session, and keeps one timer on the clock for a timed hold's end.
    private func refreshStatus() async {
        let info = await session.nodeRestartInfo()
        restartingMirror = info.restarting
        scheduleHoldTimer(until: info.restarting ? info.untilMs : nil)
    }

    private func scheduleHoldTimer(until: Int64?) {
        if holdTimer?.untilMs == until { return }
        holdTimer?.task.cancel()
        holdTimer = nil
        guard let until else { return }
        let task = Task { [weak self, clock] in
            do { try await clock.sleep(untilMs: until) } catch { return }
            await self?.holdTimerFired(until)
        }
        holdTimer = (until, task)
    }

    private func holdTimerFired(_ until: Int64) async {
        if holdTimer?.untilMs == until { holdTimer = nil }
        await refreshStatus()
    }

    private static func describe(_ error: Error) -> String {
        switch error {
        case NodeConfigError.notReady: return "not ready"
        case NodeConfigError.writeRejected(_, let code): return "refused by the node (\(code))"
        case NodeConfigError.writeFailed(_, let reason): return reason
        case NodeConfigError.timedOut(let what): return what
        case NodeConfigError.incompleteConfig: return "incomplete config download"
        case is CancellationError: return "cancelled"
        case let e as NodeConfigError: return String(describing: e)
        case let e as PacketSendError: return String(describing: e)
        default: return "error"
        }
    }
}

/// Records the session's results and handshakes from before the first write, so a
/// result that arrives before `send` returns is not missed.
final class NodeConfigWatcher: @unchecked Sendable {
    struct Snapshot: Sendable {
        var outcomes: [UInt32: [PacketOutcome]] = [:]
        var handshakes = 0
        /// Times the session left `.ready`.
        var leftReady = 0
        /// Times it left `.ready` and not because the client stopped it (spec 13.4: a restart the
        /// client caused is no evidence), and the handshakes counted at the last such time.
        var downs = 0
        var handshakesAtLastDown = 0
        var isReady = false
        /// Counts every change, so a waiter can ask "anything new?".
        var version = 0
        /// When the first answer other than a routing ack arrived for a packet id.
        var outcomeAtMs: [UInt32: Int64] = [:]
        /// Handshaking or ready: the link is up.
        var linkUp = false
        /// A connection runs from a completed handshake after a link loss (or the
        /// start) to the next loss; a re-read on a live link does not start one.
        var connections = 0
        /// The node of each connection, in order (`connections` entries).
        var connectionNodes: [UInt32] = []
        /// Losses that were not the client stopping the session (`.stopped`), with the
        /// connection they ended. A session without auto-reconnect also goes to
        /// `.stopped` when the node drops it: that is not told apart here, and no new
        /// handshake can follow it anyway.
        var linkLosses: [LinkLoss] = []
        var needsConnection = true
    }

    struct LinkLoss: Sendable {
        var atMs: Int64
        var connection: Int
    }

    private struct Waiter {
        var check: @Sendable (Snapshot) -> Any?
        var continuation: CheckedContinuation<Any?, Never>
        var timer: Task<Void, Never>?
    }

    private let lock = NSLock()
    private let clock: MeshClock
    private var state = Snapshot()
    private var waiters: [Int: Waiter] = [:]
    private var nextId = 0
    private var tasks: [Task<Void, Never>] = []

    init(session: Session, clock: MeshClock) async {
        self.clock = clock
        let sender = await session.events()
        let events = await session.sessionEvents()
        switch await session.state() {
        case .ready(let node):
            state.isReady = true
            state.linkUp = true
            state.connections = 1
            state.connectionNodes = [node]
            state.needsConnection = false
        case .handshaking:
            state.linkUp = true
        default:
            break
        }
        tasks.append(Task { [weak self] in
            for await event in sender {
                guard case .result(let id, let outcome) = event, let self else { continue }
                let now = self.clock.nowMs()
                self.update {
                    $0.outcomes[id, default: []].append(outcome)
                    if outcome != .heardOnMesh, $0.outcomeAtMs[id] == nil { $0.outcomeAtMs[id] = now }
                }
            }
        })
        tasks.append(Task { [weak self] in
            for await event in events {
                guard let self else { return }
                let now = self.clock.nowMs()
                switch event {
                case .handshakeComplete(let me):
                    self.update { snapshot in
                        snapshot.handshakes += 1
                        if snapshot.needsConnection {
                            snapshot.needsConnection = false
                            snapshot.connections += 1
                            snapshot.connectionNodes.append(me.nodeNum)
                        }
                    }
                case .state(let s):
                    self.update { snapshot in
                        let ready: Bool
                        if case .ready = s { ready = true } else { ready = false }
                        if snapshot.isReady, !ready {
                            snapshot.leftReady += 1
                            if s != .stopped {
                                snapshot.downs += 1
                                snapshot.handshakesAtLastDown = snapshot.handshakes
                            }
                        }
                        snapshot.isReady = ready
                        let up: Bool
                        switch s {
                        case .handshaking, .ready: up = true
                        default: up = false
                        }
                        if snapshot.linkUp, !up {
                            if s != .stopped { snapshot.linkLosses.append(LinkLoss(atMs: now, connection: snapshot.connections)) }
                            snapshot.needsConnection = true
                        }
                        snapshot.linkUp = up
                    }
                default: break
                }
            }
        })
    }

    func stop() {
        for task in tasks { task.cancel() }
        let pending: [Waiter] = locked {
            let all = Array(waiters.values)
            waiters.removeAll()
            return all
        }
        for waiter in pending {
            waiter.timer?.cancel()
            waiter.continuation.resume(returning: nil)
        }
    }

    func snapshot() -> Snapshot { locked { state } }

    /// Waits until `check` returns non-nil, or nil after `timeoutMs` or when the task is cancelled.
    func wait<T: Sendable>(timeoutMs: Int64, _ check: @escaping @Sendable (Snapshot) -> T?) async -> T? {
        let waiterId: Int = locked {
            nextId += 1
            return nextId
        }
        let result: Any? = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Any?, Never>) in
                let ready: Any?? = locked {
                    if let value = check(state) { return .some(value) }
                    // Cancelled before the handler could find a waiter to end.
                    if Task.isCancelled { return .some(nil) }
                    // The deadline is fixed now, not when the task first runs: a clock that moved
                    // in between must not push the timeout out.
                    let until = clock.nowMs() + timeoutMs
                    let timer = Task { [weak self, clock] in
                        do { try await clock.sleep(untilMs: until) } catch { return }
                        self?.expire(waiterId)
                    }
                    waiters[waiterId] = Waiter(check: { check($0) }, continuation: continuation, timer: timer)
                    return .none
                }
                if case .some(let value) = ready { continuation.resume(returning: value) }
            }
        } onCancel: {
            guard let waiter = locked({ waiters.removeValue(forKey: waiterId) }) else { return }
            waiter.timer?.cancel()
            waiter.continuation.resume(returning: nil)
        }
        return result as? T
    }

    private func update(_ change: (inout Snapshot) -> Void) {
        let fired: [(Waiter, Any)] = locked {
            change(&state)
            state.version += 1
            var out: [(Waiter, Any)] = []
            for (id, waiter) in waiters {
                if let value = waiter.check(state) {
                    waiters[id] = nil
                    out.append((waiter, value))
                }
            }
            return out
        }
        for (waiter, value) in fired {
            waiter.timer?.cancel()
            waiter.continuation.resume(returning: value)
        }
    }

    private func expire(_ id: Int) {
        guard let waiter = locked({ waiters.removeValue(forKey: id) }) else { return }
        waiter.continuation.resume(returning: nil)
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}
