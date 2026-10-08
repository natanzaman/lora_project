import Foundation
import MeshProto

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

    public var isConfigured: Bool { remaining.isEmpty }

    public init(
        layout: NodeConfigLayout = .crewOnly, differs: [String] = [], written: [String] = [],
        remaining: [String] = [], checkOnly: Bool = false, developmentKeepNodePin: Bool = false
    ) {
        self.layout = layout
        self.differs = differs
        self.written = written
        self.remaining = remaining
        self.checkOnly = checkOnly
        self.developmentKeepNodePin = developmentKeepNodePin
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
/// Operations run one at a time; a second call waits for the first.
public actor NodeConfigExecutor {
    /// The timeouts of the writes, the commit and the readback. The discard reboot after
    /// a failed write inside the transaction does not use these: it keeps the spec's own
    /// fixed 10 s and 90 s (`DiscardTiming`, spec 13.4), so a caller cannot make reboots
    /// more frequent by lowering them.
    public struct Timeouts: Sendable, Equatable {
        /// For the node's QueueStatus after each admin write (not the discard reboot's).
        public var writeMs: Int64
        /// For the link to go down after `commit_edit_settings` (the firmware reboots
        /// 7 s after it); past this the executor re-reads on the live link after an
        /// accepted commit, and otherwise reports the commit unconfirmed.
        public var rebootStartMs: Int64
        /// For the session to be ready again after the commit's reboot (a first BLE
        /// pairing can take a while).
        public var reconnectMs: Int64
        /// For a fresh config dump on a live link.
        public var refreshMs: Int64

        public init(writeMs: Int64 = 10_000, rebootStartMs: Int64 = 20_000, reconnectMs: Int64 = 90_000,
                    refreshMs: Int64 = 30_000) {
            self.writeMs = writeMs
            self.rebootStartMs = rebootStartMs
            self.reconnectMs = reconnectMs
            self.refreshMs = refreshMs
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

    private let session: Session
    private let clock: MeshClock
    private let timeouts: Timeouts
    private let discardTiming: DiscardTiming

    /// Set by `sendAndWait` once the session took the packet: tells a cancel that cut a write
    /// short (handed over, answer unknown) from one that stopped it before the node saw it.
    private var writeHandedOver = false
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var guardTask: Task<Void, Never>?
    private var guardContinuation: AsyncStream<NodeConfigGuardEvent>.Continuation?
    /// Re-reads asked for while the guard runs whose handshake it has not seen yet.
    private var guardRereads = 0
    /// Handshakes the guard has seen, and how many of them came before the last discard
    /// that ended unconfirmed: those do not get the check (spec 13.4), since the node may
    /// still hold the open transaction.
    private var guardHandshakes = 0
    private var guardBarrier = 0
    /// The checks run one after another, off the event loop: a check waits for the run in
    /// progress, and the loop must keep counting the handshakes that arrive meanwhile.
    private var guardChecks: Task<Void, Never>?

    public init(session: Session, clock: MeshClock = SystemClock(), timeouts: Timeouts = .init()) {
        self.init(session: session, clock: clock, timeouts: timeouts, discardTiming: .spec)
    }

    /// Test-only: shorter discard times than the spec's.
    init(session: Session, clock: MeshClock, timeouts: Timeouts, discardTiming: DiscardTiming) {
        self.session = session
        self.clock = clock
        self.timeouts = timeouts
        self.discardTiming = discardTiming
    }

    deinit {
        guardTask?.cancel()
        guardChecks?.cancel()
        guardContinuation?.finish()
    }

    // MARK: Public

    /// Check-only: compares and reports, writes nothing (not even the spec 13.5
    /// removal). Needs the same inputs as `apply`.
    public func check(crewKey: CrewKey, options: NodeConfigOptions) async throws -> NodeConfigReport {
        let plan = try NodeConfigPlan(crewKey: crewKey, options: options)
        return try await exclusive {
            let watcher = await NodeConfigWatcher(session: self.session, clock: self.clock)
            defer { watcher.stop() }
            let (_, state) = try await self.completeState(watcher: watcher)
            let differs = plan.diff(against: state).differs
            return NodeConfigReport(
                differs: differs, remaining: differs, checkOnly: true, developmentKeepNodePin: !plan.pinGiven)
        }
    }

    /// Writes what differs, then reads back. Throws when a write fails (after a failed
    /// write inside the transaction: `transactionDiscarded`, once the discard reboot is
    /// done; a commit with no answer and no reboot after it: `commitUnconfirmed`); a
    /// readback that still differs is reported in `remaining`, not retried.
    /// A deliberate action: it overwrites a node set up for another crew.
    public func apply(crewKey: CrewKey, options: NodeConfigOptions) async throws -> NodeConfigReport {
        let plan = try NodeConfigPlan(crewKey: crewKey, options: options)
        return try await exclusive {
            try await self.run(plan)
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
    /// does not block it, on any node. Cancelling before the precondition has been checked
    /// throws `CancellationError` with nothing written; from then on the SOS runs to the end.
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
        guardTask?.cancel()
        guardChecks?.cancel()
        guardChecks = nil
        guardContinuation?.finish()
        let (stream, continuation) = AsyncStream<NodeConfigGuardEvent>.makeStream(bufferingPolicy: .unbounded)
        guardContinuation = continuation
        guardRereads = 0
        guardHandshakes = 0
        guardBarrier = 0
        let events = await session.sessionEvents()
        let readyNow: Bool
        if case .ready = await session.state() { readyNow = true } else { readyNow = false }
        guardTask = Task { [weak self] in
            if readyNow, let serial = await self?.noteGuardHandshake() {
                await self?.enqueueGuardCheck(crewKey: crewKey, serial: serial)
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
                    let serial = await self.noteGuardHandshake()
                    let reread = await self.takeGuardReread(afterConnect: afterConnect)
                    if reread, !restarted { continue }
                    await self.enqueueGuardCheck(crewKey: crewKey, serial: serial)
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
        guardContinuation?.finish()
        guardContinuation = nil
        guardRereads = 0
    }

    private func enqueueGuardCheck(crewKey: CrewKey, serial: Int) {
        let previous = guardChecks
        guardChecks = Task { [weak self] in
            await previous?.value
            guard !Task.isCancelled else { return }
            await self?.connectGuardFired(crewKey: crewKey, serial: serial)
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

    private func run(_ plan: NodeConfigPlan) async throws -> NodeConfigReport {
        let watcher = await NodeConfigWatcher(session: session, clock: clock)
        defer { watcher.stop() }
        let guardCountAtStart = guardHandshakes
        let (me, state) = try await completeState(watcher: watcher)
        let diff = plan.diff(against: state)
        guard !diff.writes.isEmpty else { return NodeConfigReport(developmentKeepNodePin: !plan.pinGiven) }

        var current = state
        var written: [String] = []
        var inTransaction = false
        var committed = false
        for step in diff.writes {
            if step == .beginEditSettings { inTransaction = true }
            writeHandedOver = false
            do {
                // A cancel between two writes (spec 13.4 "Cancelling"): before the transaction the
                // run just stops; inside it the cancel counts as a failure of this write (below).
                try Task.checkCancellation()
                if step == .commitEditSettings {
                    // Refused, or never handed over, is a failure (the catch below
                    // discards). Handed over with no answer is not: the readback decides.
                    let before = watcher.snapshot()
                    let answer = try await write(step, state: current, to: me, watcher: watcher, answerMayBeLost: true)
                    written.append(step.label)
                    committed = true
                    switch answer {
                    case .accepted:
                        try await waitForReboot(since: before, watcher: watcher)
                    case .unknown(let why):
                        guard await waitForRestart(since: before, watcher: watcher) else {
                            throw NodeConfigError.commitUnconfirmed(reason: why)
                        }
                    }
                } else {
                    try await write(step, state: current, to: me, watcher: watcher)
                    written.append(step.label)
                    current = step.applied(to: current)
                }
            } catch let caught where inTransaction && !committed && (caught is NodeConfigError || caught is CancellationError) {
                // A cancel that stopped `begin_edit_settings` before the node saw it opened no
                // transaction: nothing to discard (spec 13.4 "Cancelling"). Every other cancel inside
                // the transaction fails the step like any other write.
                if caught is CancellationError, step == .beginEditSettings, !writeHandedOver { throw caught }
                // A partial plan is never committed; channels written before stay.
                let failure = (caught as? NodeConfigError) ?? NodeConfigError.writeFailed(step: step.label, reason: Self.describe(caught))
                let error = await discardTransaction(failedAt: step, failure, node: me, watcher: watcher)
                if case .transactionDiscarded(_, _, let state) = error, state != .confirmed {
                    // Spec 13.4: the node may still hold the open transaction, so the check
                    // runs on no handshake that completed before now, only on a later one.
                    await skipGuardHandshakes(throughWatcherCount: watcher.snapshot().handshakes, since: guardCountAtStart)
                }
                throw error
            }
        }
        if !committed { try await refresh(watcher: watcher) }
        let after = try await readyState().1
        return NodeConfigReport(
            differs: diff.differs, written: written, remaining: plan.diff(against: after).differs,
            developmentKeepNodePin: !plan.pinGiven)
    }

    private func runRemoval(crewKey: CrewKey) async throws -> NodeConfigReport {
        let watcher = await NodeConfigWatcher(session: session, clock: clock)
        defer { watcher.stop() }
        let (me, state) = try await completeState(watcher: watcher)
        guard let removals = state.connectRemovals(crewKey: crewKey) else { throw NodeConfigError.notConfiguredForCrew }
        guard !removals.isEmpty else { return NodeConfigReport() }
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
            remaining: after.enabledExtraChannels.map { "channel[\($0)].role" })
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
    private func discardTransaction(
        failedAt step: NodeConfigStep, _ failure: NodeConfigError, node: UInt32, watcher: NodeConfigWatcher
    ) async -> NodeConfigError {
        let reason = Self.describe(failure)
        func discarded(_ state: NodeConfigRebootState, _ note: String? = nil) -> NodeConfigError {
            .transactionDiscarded(step: step.label, reason: note.map { "\(reason); \($0)" } ?? reason, reboot: state)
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
            if let id = writtenId, watcher.snapshot().outcomes[id]?.contains(.handedToNode) == true { delivered = true }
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
            let sender = Task { try await session.send(packet, expectingNode: node) }
            let cutoff = Task { [clock] in
                do { try await clock.sleep(forMs: max(1, deadline - clock.nowMs())) } catch { return }
                sender.cancel()
            }
            let sent: Result<UInt32, Error>
            if propagateCancel {
                sent = await withTaskCancellationHandler { await sender.result } onCancel: { sender.cancel() }
            } else {
                sent = await sender.result
            }
            cutoff.cancel()
            return sent
        }

        // Cancelled when the failure is detected: the cancel counts as a failure of the next
        // write, so the discard reboot is written once now (only on a connection to `node`),
        // with no repeat and no wait for the answer or the restart.
        if Task.isCancelled {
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
        let watcher = await NodeConfigWatcher(session: session, clock: clock)
        defer { watcher.stop() }
        // Step 1 (spec 13.6): a complete dump, and no enabled channel above 0 but the SOS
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
    /// unconfirmed came after that handshake (it ran while the discard was pending).
    private func connectGuardFired(crewKey: CrewKey, serial: Int) async {
        do {
            let report = try await exclusive { () -> NodeConfigReport? in
                if serial <= self.guardBarrier { return nil }
                return try await self.runRemoval(crewKey: crewKey)
            }
            if let report, !report.differs.isEmpty { guardContinuation?.yield(.removed(report)) }
        } catch NodeConfigError.notConfiguredForCrew {
            guardContinuation?.yield(.notConfiguredForCrew)
        } catch let error as NodeConfigError {
            guardContinuation?.yield(.failed(error))
        } catch {
            guardContinuation?.yield(.failed(.writeFailed(step: "connect guard", reason: Self.describe(error))))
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
    private func completeState(watcher: NodeConfigWatcher) async throws -> (UInt32, NodeConfigState) {
        let first = try await readyState()
        if first.1.isComplete { return first }
        try await refresh(watcher: watcher)
        let second = try await readyState()
        guard second.1.isComplete else { throw NodeConfigError.incompleteConfig }
        return second
    }

    /// How a write that was handed to the node ended, when a lost answer is not a failure.
    private enum Answer {
        case accepted
        /// No QueueStatus, or the link dropped: the node may or may not have acted on it.
        case unknown(String)
    }

    /// One admin message to our own node (spec 13.4 "Sending admin messages").
    @discardableResult
    private func write(
        _ step: NodeConfigStep, state: NodeConfigState, to me: UInt32, watcher: NodeConfigWatcher,
        answerMayBeLost: Bool = false
    ) async throws -> Answer {
        guard let admin = step.adminMessage(current: state) else { return .accepted }
        let payload: Data
        do {
            payload = try admin.serializedData()
        } catch {
            throw NodeConfigError.writeFailed(step: step.label, reason: "could not encode")
        }
        let packet = OutgoingPacket(
            portNum: Int(PortNum.adminApp.rawValue), payload: payload, to: me, channel: 0, wantAck: false)
        return try await sendAndWait(packet, label: step.label, node: me, watcher: watcher, answerMayBeLost: answerMayBeLost)
    }

    /// Sends and waits for the node's QueueStatus. `answerMayBeLost`: the commit and the
    /// discard reboot take the link down, possibly before their QueueStatus, so a
    /// missing answer or a lost link is `.unknown` instead of an error. Not handed to
    /// the node, or refused by it, always throws. `node` is the node the run is for (its dump
    /// was checked): a link that came back to another node must not receive the packet, as a
    /// remote admin packet or as the SOS text on that node's channel 1 (`notReady`).
    @discardableResult
    private func sendAndWait(
        _ packet: OutgoingPacket, label: String, node: UInt32, watcher: NodeConfigWatcher, answerMayBeLost: Bool = false
    ) async throws -> Answer {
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
            return .accepted
        case .rejectedByNode(let code)?:
            throw NodeConfigError.writeRejected(step: label, code: code)
        case .linkLost?:
            if answerMayBeLost { return .unknown("link lost") }
            throw NodeConfigError.writeFailed(step: label, reason: "link lost")
        case .failed(_, let name)?:
            throw NodeConfigError.writeFailed(step: label, reason: name)
        case .tooLarge?:
            throw NodeConfigError.writeFailed(step: label, reason: "TOO_LARGE")
        case .heardOnMesh?, nil:
            // A wait cut short by the cancel is no missing answer; the write itself was handed over.
            if Task.isCancelled {
                if answerMayBeLost { return .unknown("cancelled") }
                throw CancellationError()
            }
            if answerMayBeLost { return .unknown("no QueueStatus for \(label)") }
            throw NodeConfigError.timedOut("no QueueStatus for \(label)")
        }
    }

    /// An accepted commit reboots the node: wait for the link (or the handshake) to go,
    /// then for a new handshake. A node that never goes down is re-read in place.
    private func waitForReboot(since before: NodeConfigWatcher.Snapshot, watcher: NodeConfigWatcher) async throws {
        let wentDown = await watcher.wait(timeoutMs: timeouts.rebootStartMs) { s in
            s.leftReady > before.leftReady ? true : nil
        }
        guard wentDown != nil else {
            // Cancelled: no re-read request to a node that is about to reboot.
            try Task.checkCancellation()
            try await refresh(watcher: watcher)
            return
        }
        let back = await watcher.wait(timeoutMs: timeouts.reconnectMs) { s in
            s.handshakes > before.handshakes && s.isReady ? true : nil
        }
        guard back != nil else {
            try Task.checkCancellation()
            throw NodeConfigError.timedOut("the node did not come back after the reboot")
        }
    }

    /// The discard reboot is confirmed only by the link going down and a new handshake.
    private func waitForRestart(since before: NodeConfigWatcher.Snapshot, watcher: NodeConfigWatcher) async -> Bool {
        let wentDown = await watcher.wait(timeoutMs: timeouts.rebootStartMs) { s in
            s.leftReady > before.leftReady ? true : nil
        }
        guard wentDown != nil else { return false }
        let back = await watcher.wait(timeoutMs: timeouts.reconnectMs) { s in
            s.handshakes > before.handshakes && s.isReady ? true : nil
        }
        return back != nil
    }

    private func refresh(watcher: NodeConfigWatcher) async throws {
        let before = watcher.snapshot()
        // Counted before asking, so the guard cannot see the handshake first.
        if guardTask != nil { guardRereads += 1 }
        do {
            try await session.refreshConfig()
        } catch {
            if guardTask != nil { guardRereads = max(0, guardRereads - 1) }
            throw NodeConfigError.notReady
        }
        let done = await watcher.wait(timeoutMs: timeouts.refreshMs) { s in
            s.handshakes > before.handshakes && s.isReady ? true : nil
        }
        guard done != nil else {
            // A late handshake must not pass for a re-read: let the guard check it.
            guardRereads = 0
            try Task.checkCancellation()
            throw NodeConfigError.timedOut("no fresh config dump")
        }
    }

    // MARK: Serialisation

    private func exclusive<T: Sendable>(_ body: () async throws -> T) async throws -> T {
        while busy {
            await withCheckedContinuation { waiters.append($0) }
        }
        busy = true
        defer {
            busy = false
            if !waiters.isEmpty { waiters.removeFirst().resume() }
        }
        return try await body()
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
                        if snapshot.isReady, !ready { snapshot.leftReady += 1 }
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
                        do { try await clock.sleep(forMs: until - clock.nowMs()) } catch { return }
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
