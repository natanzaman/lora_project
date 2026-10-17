import Foundation

/// Tracked texts and events, batched receipts and untracked roster announces over a
/// `PacketSender` (policy in `DeliveryConfig`).
///
/// Two sequential loops do the timed work: the attempt loop (sends and retries,
/// oldest first) and the flush loop (batched receipts). Both are woken by
/// `DeliveryWakeSignal` whenever state changes and otherwise sleep on the
/// injected clock until the next absolute deadline. Every `await` is a possible
/// re-entrancy point: records are always re-read by `msgId` after one.
///
/// Call `stop()` when done; the loops hold the engine alive until then.
public actor DeliveryEngine {
    private let cipher: CrewCipher
    private let sender: PacketSender
    private let store: DeliveryStore
    private let clock: MeshClock
    private let config: DeliveryConfig
    private let channelIndex: UInt32
    private let random: @Sendable () -> Double
    private let nonceSource: @Sendable () -> Data
    /// Runtime airtime limits from the app (memory only, never persisted).
    private var retryLimits = DeliveryRetryLimits()

    // Persistent state
    /// False until a load succeeded. Nothing is written before that: a snapshot
    /// that could not be read must never be overwritten by an empty one.
    private var loaded = false
    private var loadTask: Task<Bool, Never>?
    private var records: [OutboundMessage] = []
    private var pending: [PendingReceipt] = []
    private var replayWindow = ReplayWindow()
    /// Texts a read entry was already sent for (or deliberately not sent for, being old), newest last.
    private var readPairs: [Receipt] = []
    private var saveTail: Task<Bool, Never>?
    /// Recent accepted inbound events, newest last (memory only): a receiver MUST NOT send a read
    /// entry for an event (spec 11), so `markRead` on one of these pairs queues nothing.
    private var inboundEventPairs: [Receipt] = []
    private static let maxInboundEventPairs = 64

    // Link and packet bookkeeping (memory only)
    private var senderState: PacketSenderState = .unavailable
    private var knownNodeNum: UInt32?
    private var sendBlockedUntilMs: Int64 = 0
    private var receiptBlockedUntilMs: Int64 = 0
    private var packetToMsg: [UInt32: UInt64] = [:]
    private var packetsByMsg: [UInt64: [UInt32]] = [:]
    /// Results that beat `sender.send`'s return (so the packet id is not mapped yet).
    private var earlyResults: [UInt32: [PacketOutcome]] = [:]
    private var sendsInFlight = 0
    /// Texts whose first save has not returned: the attempt loop skips them, since
    /// `send` fails the text (and throws) if that save fails.
    private var unsavedMsgIds: Set<UInt64> = []
    /// The `sender.send` task of the attempt being written, per record: superseding an event
    /// cancels it, so a send still waiting for a free node slot writes nothing (spec 11).
    private var inFlightSends: [UInt64: Task<UInt32, Error>] = [:]
    /// When the last re-receipt per pair was queued; entries older than the interval are pruned.
    private var reReceiptQueuedAtMs: [PairKey: Int64] = [:]
    /// The entries of the receipts envelope that is sealed and being written (memory only). They
    /// stay in `pending` until the write succeeds, so `markRead` must not convert them: the read
    /// would be lost with the envelope that is already on its way (spec 11, Upgrade).
    private var inFlightReceipts: [PendingReceipt] = []
    /// The `sender.send` task of that envelope: a refusal's hold-off cancels it, so a chunk still
    /// waiting for a free node slot is not written inside the hold-off (spec 11, N71).
    private var inFlightReceiptSend: Task<UInt32, Error>?
    /// False while the user has turned read receipts off (memory only; the app sets it at start and
    /// on change). No read entry is queued or sent meanwhile (spec 11, "Read receipts").
    private var sendsReads = true

    // Written receipts envelopes (memory only; spec 11, Receipts)
    /// Envelopes written on this connection whose first QueueStatus has not come back, for at most
    /// `receiptResultWaitMs`: a refusal puts their entries back.
    private var writtenReceipts: [WrittenReceipts] = []
    /// Write order of receipts envelopes (repeats included).
    private var receiptWriteSeq = 0
    /// The last write that carried each pair and kind, kept while a tracked envelope or a repeat
    /// older than it may ask (a refused or repeated entry that went out again is not sent twice).
    private var lastCarriedSeq: [CarriedKey: Int] = [:]
    /// The node of the current connection; any change (link loss, another node) starts a new one.
    private var connectionNode: UInt32?
    private var connection = 0
    /// No receipts envelope is written before this: the hold-off after a refusal (`10 s x J`).
    private var receiptHoldOffUntilMs: Int64 = 0
    /// Set by a refusal: when the hold-off ends, every pending entry is flushed at once. Cleared only
    /// once the hold-off is over and nothing that was pending at its end is left (`flushAllIsDue`), so
    /// a refusal that restored nothing still ends its hold-off with a flush of what queued meanwhile.
    private var flushAllAfterHoldOff = false
    /// `receiptJitterMs` drawn for the current batch, until the queue empties.
    private var batchJitterMs: Int64?
    /// The one extra copy of each written envelope (`receiptRepeatAfterMs`), oldest first.
    private var repeats: [ScheduledRepeat] = []

    // Lifecycle
    private var started = false
    /// Set by `stop()`, cleared by `start()`: a stopped engine refuses texts (its crew is gone).
    private var stopped = false
    private var attemptTask: Task<Void, Never>?
    private var flushTask: Task<Void, Never>?
    private var eventsTask: Task<Void, Never>?
    private let attemptSignal = DeliveryWakeSignal()
    private let flushSignal = DeliveryWakeSignal()
    private var subscribers: [Int: AsyncStream<DeliveryUpdate>.Continuation] = [:]
    private var nextSubscriberId = 0

    public init(
        cipher: CrewCipher, sender: PacketSender, store: DeliveryStore, clock: MeshClock,
        config: DeliveryConfig = .init(), channelIndex: UInt32 = 0,
        random: @escaping @Sendable () -> Double = { Double.random(in: 0..<1) },
        nonceSource: @escaping @Sendable () -> Data = {
            var rng = SystemRandomNumberGenerator()
            return Data((0..<12).map { _ in UInt8.random(in: 0...255, using: &rng) })
        }
    ) {
        self.cipher = cipher
        self.sender = sender
        self.store = store
        self.clock = clock
        self.config = config
        self.channelIndex = channelIndex
        self.random = random
        self.nonceSource = nonceSource
    }

    // MARK: Lifecycle

    /// Loads the store, subscribes to the sender and starts both loops.
    public func start() async {
        guard !started else { return }
        started = true
        stopped = false
        // Before any send: this engine's envelopes must never reach a node that is not this crew's (spec 13.5).
        await sender.requireCrew(cipher.crewKey)
        // A failed load is retried by the attempt loop; nothing is written until it succeeds.
        _ = await ensureLoaded()
        let stream = await sender.events()
        guard started else { return }
        let events = DeliveryEventIterator(stream)
        // The first element is always the current state: apply it before the
        // loops run so they never start from a stale `.unavailable`.
        if let first = await events.next() { await handleSenderEvent(first) }
        guard started else { return }
        eventsTask = Task { [self] in
            while let event = await events.next() {
                if Task.isCancelled { break }
                await handleSenderEvent(event)
            }
        }
        attemptTask = Task { [self] in await attemptLoop() }
        flushTask = Task { [self] in await flushLoop() }
    }

    /// Cancels the loops and persists everything, including the replay window.
    public func stop() async {
        started = false
        stopped = true
        let tasks = [attemptTask, flushTask, eventsTask].compactMap { $0 }
        attemptTask = nil
        flushTask = nil
        eventsTask = nil
        for t in tasks { t.cancel() }
        for t in tasks { await t.value }
        await persist()
    }

    // MARK: Public API

    /// Queues a text. It is persisted before anything else happens, so it
    /// survives an app kill and works while the node is down.
    ///
    /// `replyTo` names the text this one answers; the text then has the lower reply limit (spec 5).
    public func send(text: String, replyTo: Receipt? = nil) async throws -> OutboundMessage {
        guard !stopped else { throw DeliveryError.stopped }
        guard await ensureLoaded() else { throw DeliveryError.storageFailed }
        // stop() may have run during the load (leaveCrew): no await between here and the enqueue.
        guard !stopped else { throw DeliveryError.stopped }
        let now = clock.nowMs()
        do {
            try EnvelopeBody.text(TextMessage(sentAtMs: now, text: text, replyTo: replyTo)).validate()
        } catch let error as EnvelopeError {
            throw DeliveryError.invalidText(error)
        }
        // No await between this check and the append: concurrent sends cannot overshoot the cap.
        guard unfinishedCount(.text) < policy(.text).queueCap else {
            throw DeliveryError.queueFull
        }
        let (nonce, msgId) = try freshNonce(orThrow: .invalidText(.badNonceLength))
        let record = OutboundMessage(
            msgId: msgId, text: text, sentAtMs: now, state: .queued, attempts: 0,
            nextAttemptAtMs: now, updatedAtMs: now, nonce: nonce, replyTo: replyTo)
        return try await enqueue(record)
    }

    /// Queues an event (spec 5 type 4, spec 11 Events), persisted before anything else like a text.
    /// A status event (every kind but `.message`) first supersedes every unfinished earlier status
    /// event whose `ref` has the same UTF-8 bytes (`.sharingPaused` and `.sharingResumed` have none,
    /// so they supersede each other): those fail `.superseded` and are never written again. Only
    /// then is the `maxOutboundEvents` cap counted, so a superseding event is never the one too many.
    ///
    /// `sentAtMs` defaults to the engine's clock. It must be when the app queues the event, never an
    /// earlier action time (spec 5); the 2 h expiry runs from it.
    public func send(
        event kind: EventKind, ref: String? = nil, code: UInt32? = nil, etaMin: UInt32? = nil,
        sentAtMs: Int64? = nil
    ) async throws -> OutboundMessage {
        guard !stopped else { throw DeliveryError.stopped }
        guard await ensureLoaded() else { throw DeliveryError.storageFailed }
        // stop() may have run during the load (leaveCrew): no await between here and the enqueue.
        guard !stopped else { throw DeliveryError.stopped }
        let now = clock.nowMs()
        let event = EventMessage(sentAtMs: sentAtMs ?? now, kind: kind, ref: ref, code: code, etaMin: etaMin)
        do {
            try EnvelopeBody.event(event).validate()
        } catch let error as EnvelopeError {
            throw DeliveryError.invalidEvent(error)
        }
        // No await from here to the append: the supersede, the cap and the table entry are atomic.
        let superseded = supersededIndices(by: event)
        let unfinished = unfinishedCount(.event) - superseded.count
        guard unfinished < policy(.event).queueCap else { throw DeliveryError.queueFull }
        let (nonce, msgId) = try freshNonce(orThrow: .invalidEvent(.badNonceLength))
        // Kept so a failed save of the new event can put them back (`enqueue`).
        let before = superseded.map { records[$0] }
        for index in superseded {
            var record = records[index]
            fail(&record, .superseded)
            commit(record, at: index, now: now)
            inFlightSends[record.msgId]?.cancel()
        }
        let record = OutboundMessage(
            msgId: msgId, payload: .event(event), sentAtMs: event.sentAtMs, state: .queued, attempts: 0,
            nextAttemptAtMs: now, updatedAtMs: now, nonce: nonce)
        return try await enqueue(record, restoringOnFailure: before)
    }

    /// Puts superseded events back as they were before the superseding one failed to save: disk
    /// still has them unfinished, so memory must too, or a relaunch would send a status this
    /// session thought was superseded. A record that moved on meanwhile (a late receipt) is left.
    private func restoreSuperseded(_ previous: [OutboundMessage]) {
        var restoredAny = false
        for old in previous {
            guard let index = records.firstIndex(where: { $0.msgId == old.msgId }),
                  records[index].state == .failed, records[index].failure == .superseded else { continue }
            records[index] = old
            restoredAny = true
            emit(Self.update(for: old))
        }
        // The attempt loop may have parked with a deadline computed while these were terminal
        // (and the superseding event unsaved); wake it so a restored event is retried, not expired.
        if restoredAny { attemptSignal.signal() }
    }

    /// Indexes of the unfinished status events `event` supersedes (spec 11): none for `.message`.
    /// `ref` is compared as UTF-8 bytes, never with `String ==`, which would treat canonically
    /// equivalent spellings (NFC and NFD) as equal.
    private func supersededIndices(by event: EventMessage) -> [Int] {
        guard event.kind != .message else { return [] }
        let key = Array((event.ref ?? "").utf8)
        return records.indices.filter { index in
            let record = records[index]
            guard let earlier = record.event, earlier.kind != .message, !record.state.isTerminal else { return false }
            return Array((earlier.ref ?? "").utf8) == key
        }
    }

    /// A nonce whose msgId no stored record has. `invalid` is thrown for a source of the wrong length.
    private func freshNonce(orThrow invalid: DeliveryError) throws -> (nonce: Data, msgId: UInt64) {
        var attemptsLeft = 32
        while true {
            let nonce = nonceSource()
            guard nonce.count == CrewCipher.nonceLength else { throw invalid }
            let msgId = nonce.prefix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
            if !records.contains(where: { $0.msgId == msgId }) { return (nonce, msgId) }
            attemptsLeft -= 1
            guard attemptsLeft > 0 else { throw DeliveryError.nonceCollision }
        }
    }

    /// Adds a new record, publishes it and saves it; the record fails `.storageFailed` (and this
    /// throws) when the save does not succeed, and the events it superseded (`restoringOnFailure`,
    /// as they were) are put back first. Returns the record as it is after the save: it may have
    /// moved on meanwhile (superseded by a later event, say).
    private func enqueue(
        _ record: OutboundMessage, restoringOnFailure superseded: [OutboundMessage] = []
    ) async throws -> OutboundMessage {
        let msgId = record.msgId
        // Table entry and first publish happen together, before any await: the attempt
        // loop can only publish later snapshots, so subscribers never see a record go
        // backwards. The loop leaves the record alone until this save has succeeded.
        unsavedMsgIds.insert(msgId)
        records.append(record)
        emit(Self.update(for: record))
        let saved = await persist()
        unsavedMsgIds.remove(msgId)
        guard saved else {
            // Unsaved, so never sent: a restart could not resume it safely.
            restoreSuperseded(superseded)
            if let index = records.firstIndex(where: { $0.msgId == msgId }), records[index].state == .queued {
                var failed = records[index]
                fail(&failed, .storageFailed)
                commit(failed, at: index, now: clock.nowMs())
            }
            // Another save may have written it as queued meanwhile.
            await persist()
            throw DeliveryError.storageFailed
        }
        attemptSignal.signal()
        return records.first { $0.msgId == msgId } ?? record
    }

    /// Writes one roster announce now (spec 11, Roster): sealed with this session's node number
    /// (`node_num` too) and the seal time as `sent_at_ms`, broadcast with `want_ack` false. Not
    /// tracked, retried, persisted or receipted; a refusal drops it. When to announce is the
    /// caller's (`RosterAnnouncePolicy`).
    public func announce(uid: String, displayName: String) async -> AnnounceResult {
        do {
            // The context-free limits first: a bad name is reported whatever the link does.
            try EnvelopeBody.rosterAnnounce(RosterAnnounce(uid: uid, displayName: displayName, nodeNum: 1)).validate()
        } catch let error as EnvelopeError {
            return .invalid(error)
        } catch {
            return .invalid(.invalidBody)
        }
        guard !stopped, let me = sealingNodeNum else { return .notReady }
        let probe = OutgoingPacket(
            payload: Data(), to: MeshKit.broadcastNode, channel: channelIndex,
            wantAck: false, hopLimit: MeshKit.defaultHopLimit)
        if let refusal = await sender.sendRefusal(for: probe) { return .gated(refusal) }
        // The query suspended: only the node number of the session ready now may be claimed.
        guard !stopped, sealingNodeNum == me else { return .notReady }
        // The query does not throw, so a cancel that came before or during it is seen here: no seal.
        if Task.isCancelled { return .cancelled }
        let body = RosterAnnounce(sentAtMs: clock.nowMs(), uid: uid, displayName: displayName, nodeNum: me)
        let payload: Data
        do {
            // Fresh CSPRNG nonce (the default), like receipts.
            payload = try cipher.seal(.rosterAnnounce(body), fromNode: me)
        } catch {
            return .invalid((error as? EnvelopeError) ?? .invalidBody)
        }
        do {
            let packetId = try await sender.send(OutgoingPacket(
                payload: payload, to: MeshKit.broadcastNode, channel: channelIndex,
                wantAck: false, hopLimit: MeshKit.defaultHopLimit, slotReserve: config.trackedSlotReserve))
            return .sent(packetId: packetId)
        } catch PacketSendError.notReady {
            return .notReady
        } catch let error as PacketSendError {
            return .gated(error)
        } catch is CancellationError {
            // Cancelled before the write: nothing went out, and the link is not to blame.
            return .cancelled
        } catch {
            // Outside the `PacketSender` contract (it throws `PacketSendError` or cancellation).
            return .notReady
        }
    }

    /// Applies the app's airtime limits (`DeliveryRetryLimits`) from the next scheduling decision on.
    /// Attempts already scheduled keep their time, and nothing is persisted. `DeliveryRetryLimits()`
    /// restores the defaults. The 12 h expiry and the receipt path are not affected.
    public func setRetryLimits(_ limits: DeliveryRetryLimits) {
        retryLimits = limits
        // The cap moves the final-wait and verdict decisions: re-evaluate now.
        attemptSignal.signal()
    }

    /// The attempt cap in force: the runtime cap when set (at least 1, so a queued text is never
    /// failed before it was tried), else the configured one.
    private var effectiveMaxAttempts: Int {
        retryLimits.maxAttempts.map { max(1, $0) } ?? config.maxAttempts
    }

    /// The delivery policy of one payload kind (spec 11: events are delivered like texts, with
    /// their own attempts, age and cap). Every per-kind lookup goes through here.
    private enum DeliveryClass: CaseIterable {
        case text, event

        init(_ payload: MessagePayload) {
            switch payload {
            case .text: self = .text
            case .event: self = .event
            }
        }
    }

    private struct ClassPolicy {
        /// Attempts before the `noReceipt` verdict.
        var maxAttempts: Int
        /// An unfinished record this old fails `.expired`, inclusive.
        var maxAgeMs: Int64
        /// Cap on unfinished records of the class (`DeliveryError.queueFull`).
        var queueCap: Int
    }

    /// Texts: `effectiveMaxAttempts`, 12 h, `maxOutbound`. Events: `eventMaxAttempts` (lowered further
    /// by a smaller runtime cap), 2 h, `maxOutboundEvents`. Finished records of each class are kept
    /// apart too (`maxTerminalRecords` per class, `housekeep`).
    private func policy(_ kind: DeliveryClass) -> ClassPolicy {
        switch kind {
        case .text:
            return ClassPolicy(
                maxAttempts: effectiveMaxAttempts, maxAgeMs: config.maxOutboundAgeMs, queueCap: config.maxOutbound)
        case .event:
            let runtime = retryLimits.maxAttempts.map { max(1, $0) } ?? Int.max
            return ClassPolicy(
                maxAttempts: min(config.eventMaxAttempts, runtime), maxAgeMs: config.eventMaxAgeMs,
                queueCap: config.maxOutboundEvents)
        }
    }

    private func maxAttempts(for record: OutboundMessage) -> Int {
        policy(DeliveryClass(record.payload)).maxAttempts
    }

    private func maxAgeMs(for record: OutboundMessage) -> Int64 {
        policy(DeliveryClass(record.payload)).maxAgeMs
    }

    /// Queued-or-in-flight records of one class.
    private func unfinishedCount(_ kind: DeliveryClass) -> Int {
        records.filter { DeliveryClass($0.payload) == kind && !$0.state.isTerminal }.count
    }

    /// The configured delay times the runtime factor. The factor also scales the configured
    /// maximum (a 300 s cap becomes 900 s at 3), so the backoff keeps its shape. At least 1 ms.
    private func scaledRetryDelayMs(afterAttempts n: Int) -> Int64 {
        let base = config.retryDelayMs(afterAttempts: n, random: random())
        let factor = retryLimits.retryDelayFactor
        guard factor.isFinite, factor > 0, factor != 1 else { return base }
        let scaled = Double(base) * factor
        guard scaled < Double(DeliverySnapshot.maxStoredMs / 2) else { return base }
        return max(1, Int64(scaled.rounded()))
    }

    public func message(msgId: UInt64) -> OutboundMessage? {
        records.first { $0.msgId == msgId }
    }

    /// Texts, oldest first, including terminal records still within retention.
    public func outbound() -> [OutboundMessage] { records.filter { !$0.isEvent } }

    /// Events, oldest first, including terminal records still within retention.
    public func outboundEvents() -> [OutboundMessage] { records.filter(\.isEvent) }

    /// An independent stream per call.
    public func updates() -> AsyncStream<DeliveryUpdate> {
        let id = nextSubscriberId
        nextSubscriberId += 1
        let (stream, continuation) = AsyncStream<DeliveryUpdate>.makeStream()
        subscribers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeSubscriber(id) }
        }
        return stream
    }

    /// Feed every `ReceivedPacket` here; anything off the crew port is ignored. A stopped engine
    /// drops every packet silently: its crew is gone, so nothing is entered, queued or saved.
    public func handleInbound(_ packet: ReceivedPacket) async {
        guard packet.portNum == MeshKit.privateAppPort, !stopped else { return }
        // Without the persisted replay window we cannot dedupe; the sender's retry comes back.
        guard await ensureLoaded() else {
            if !stopped { emit(.dropped(fromNode: packet.from, reason: "storageFailed")) }
            return
        }
        // `stop()` may have run while the load was suspended.
        guard !stopped else { return }

        let opened: OpenedEnvelope
        do {
            opened = try cipher.open(packet.payload, fromNode: packet.from)
        } catch let error as EnvelopeError {
            emit(.dropped(fromNode: packet.from, reason: error.rawValue))
            return
        } catch {
            emit(.dropped(fromNode: packet.from, reason: EnvelopeError.malformed.rawValue))
            return
        }
        if let me = currentNodeNum, packet.from == me { return }

        // No await from here to the persist: the window check and its effects are atomic.
        let now = clock.nowMs()
        let verdict = replayWindow.check(
            fromNode: packet.from, msgId: opened.msgId, sentAtMs: opened.body.sentAtMs, nowMs: now)
        var changed = false
        switch verdict {
        case .stale, .future:
            emit(.dropped(fromNode: packet.from, reason: verdict.rawValue))
            return
        case .duplicate:
            // The sender is retrying, so our earlier receipt was probably lost (texts and events alike).
            switch opened.body {
            case .text, .event:
                changed = queueReReceipt(from: packet.from, msgId: opened.msgId, now: now)
            case .receipts, .rosterAnnounce:
                break
            }
        case .accept:
            // The window entry must be durable, or a restart accepts this packet again.
            changed = true
            // Authenticated and new: this node is in the crew and was on the air just now.
            emit(.memberHeard(node: packet.from, atMs: now))
            switch opened.body {
            case .text(let body):
                emit(.record(.incomingText(IncomingText(
                    fromNode: packet.from, msgId: opened.msgId, text: body.text,
                    sentAtMs: body.sentAtMs,
                    receivedAtMs: packet.receivedAtMs > 0 ? packet.receivedAtMs : now,
                    hopsAway: packet.hopsAway, replyTo: body.replyTo))))
                queueReceipt(from: packet.from, msgId: opened.msgId, now: now)
            case .receipts(let batch):
                emit(.receiptsReceived(
                    fromNode: packet.from, packetId: packet.id, receipts: batch.receipts, reads: batch.reads))
                _ = applyReceipts(batch, from: packet.from, now: now)
            case .rosterAnnounce(let announce):
                emit(.roster(fromNode: packet.from, announce))
            case .event(let body):
                // Receipted exactly like a text (spec 11); never given a read entry by the engine.
                emit(.record(.incomingEvent(IncomingEvent(
                    fromNode: packet.from, msgId: opened.msgId, event: body, sentAtMs: body.sentAtMs,
                    receivedAtMs: packet.receivedAtMs > 0 ? packet.receivedAtMs : now,
                    hopsAway: packet.hopsAway))))
                recordInboundEventPair(Receipt(fromNode: packet.from, msgId: opened.msgId))
                queueReceipt(from: packet.from, msgId: opened.msgId, now: now)
            }
        }
        if changed { await persist() }
        // Wakes the flush loop for a new pending receipt.
        flushSignal.signal()
    }

    // MARK: Loading and persistence

    private var currentNodeNum: UInt32? {
        sealingNodeNum ?? knownNodeNum
    }

    /// The only number anything is sealed under: a ready sender's own, never 0
    /// (spec sections 4 and 11). A `.ready(0)` counts as not knowing it.
    private var sealingNodeNum: UInt32? {
        if case .ready(let n) = senderState, n != 0 { return n }
        return nil
    }

    /// True once the store was read. A failed load is retried on the next call.
    private func ensureLoaded() async -> Bool {
        if loaded { return true }
        if let task = loadTask { return await task.value }
        let task = Task { [self] in
            let ok = await performLoad()
            // Cleared on the actor before any caller sees the result, so a caller that comes
            // after a failed load never joins it, even before the caller that started it resumes.
            if !ok { loadTask = nil }
            return ok
        }
        loadTask = task
        return await task.value
    }

    private func performLoad() async -> Bool {
        let snapshot: DeliverySnapshot?
        do {
            snapshot = try await store.load()
        } catch {
            return false
        }
        if let snapshot {
            records = snapshot.outbound
            pending = snapshot.pendingReceipts
            replayWindow = snapshot.replayWindow
            readPairs = Array(snapshot.readPairs.suffix(config.maxPendingReceipts))
        }
        loaded = true
        return true
    }

    /// Saves everything now and returns whether it reached the store. Calls are
    /// chained so snapshots reach the store in order, each built from the state
    /// at the time it runs.
    @discardableResult
    private func persist() async -> Bool {
        let previous = saveTail
        let task = Task { [self] in
            _ = await previous?.value
            return await writeSnapshot()
        }
        saveTail = task
        return await task.value
    }

    private func writeSnapshot() async -> Bool {
        guard loaded else { return false }
        let snapshot = DeliverySnapshot(
            outbound: records, pendingReceipts: pending, replayWindow: replayWindow, readPairs: readPairs)
        do {
            try await store.save(snapshot)
            return true
        } catch {
            return false
        }
    }

    // MARK: Updates

    private func emit(_ update: DeliveryUpdate) {
        for continuation in subscribers.values { continuation.yield(update) }
    }

    private func removeSubscriber(_ id: Int) {
        subscribers[id] = nil
    }

    // MARK: Sender events

    private func handleSenderEvent(_ event: PacketSenderEvent) async {
        switch event {
        case .state(let state):
            senderState = state
            var node: UInt32?
            if case .ready(let n) = state, n != 0 { node = n }
            if node != connectionNode {
                if connectionNode != nil { endConnection() }
                connectionNode = node
            }
            if case .ready(let node) = state, node != 0 {
                knownNodeNum = node
                sendBlockedUntilMs = 0
                receiptBlockedUntilMs = 0
            }
            attemptSignal.signal()
            flushSignal.signal()
        case .result(let packetId, let outcome):
            if writtenReceipts.contains(where: { $0.packetId == packetId }) {
                await applyReceiptOutcome(outcome, packetId: packetId)
                return
            }
            guard let msgId = packetToMsg[packetId] else {
                if sendsInFlight > 0 { earlyResults[packetId, default: []].append(outcome) }
                return
            }
            await apply(outcome, packetId: packetId, msgId: msgId)
        }
    }

    private func apply(_ outcome: PacketOutcome, packetId: UInt32, msgId: UInt64) async {
        guard let index = records.firstIndex(where: { $0.msgId == msgId }),
              !records[index].state.isTerminal else { return }
        let now = clock.nowMs()
        let isLatest = packetsByMsg[msgId]?.last == packetId
        var record = records[index]
        switch outcome {
        case .handedToNode:
            guard raise(&record, to: .handedToNode, now: now) else { return }
        case .heardOnMesh:
            guard raise(&record, to: .heardOnMesh, now: now) else { return }
        case .rejectedByNode:
            // The node did not take it: it never went out, so the attempt is refunded,
            // even when it answers an older attempt (refusals can come late).
            // Unmapped so a repeated refusal for the same packet is not counted twice.
            guard packetToMsg.removeValue(forKey: packetId) != nil else { return }
            record.attempts = max(0, record.attempts - 1)
            record.rejectCount += 1
            if record.rejectCount >= config.maxRejects {
                fail(&record, .rejectedByNode)
            } else if isLatest {
                record.nextAttemptAtMs = now + config.rejectedDelayMs(random: random())
            }
            // A newer attempt is in flight otherwise: its timer stands.
        case .tooLarge:
            // Our own node will never take these bytes, whichever attempt it answers (spec 11).
            fail(&record, .tooLarge)
        case .failed:
            // Nobody relayed it; the normal backoff timer already covers the retry.
            return
        case .linkLost:
            // Only a record the node never accepted is certain not to have left.
            guard isLatest, record.state == .queued else { return }
            record.attempts = max(0, record.attempts - 1)
            record.nextAttemptAtMs = now
            sendBlockedUntilMs = max(sendBlockedUntilMs, now + config.sendErrorRetryDelayMs)
        }
        commit(record, at: index, now: now)
        await persist()
        attemptSignal.signal()
    }

    /// Raises the state, never lowers it. Returns whether anything changed. The first time a
    /// record reaches a level or beyond it gets that stage's time (set once, never cleared).
    private func raise(_ record: inout OutboundMessage, to state: DeliveryState, now: Int64) -> Bool {
        guard state.rank > record.state.rank else { return false }
        record.state = state
        stampStages(&record, now: now)
        return true
    }

    /// `handedAtMs` from `handedToNode` on, `heardAtMs` from `heardOnMesh` on; only when still nil.
    private func stampStages(_ record: inout OutboundMessage, now: Int64) {
        if record.state.rank >= DeliveryState.handedToNode.rank, record.handedAtMs == nil { record.handedAtMs = now }
        if record.state.rank >= DeliveryState.heardOnMesh.rank, record.heardAtMs == nil { record.heardAtMs = now }
    }

    private func fail(_ record: inout OutboundMessage, _ reason: DeliveryFailure) {
        record.state = .failed
        record.failure = reason
        record.nextAttemptAtMs = nil
    }

    /// Stores `record` (stamping `updatedAtMs`) and tells subscribers. Every caller reads
    /// the record from `records` and commits it with no `await` in between, so what is
    /// published is always the newest in-memory state and updates for one msgId are causal.
    private func commit(_ record: OutboundMessage, at index: Int, now: Int64) {
        var record = record
        record.updatedAtMs = now
        records[index] = record
        emit(Self.update(for: record))
    }

    /// The same update for a text or an event record.
    private static func update(for record: OutboundMessage) -> DeliveryUpdate {
        .record(.outbound(record))
    }

    // MARK: Receipts in

    private func applyReceipts(_ batch: ReceiptBatch, from node: UInt32, now: Int64) -> Bool {
        guard let me = currentNodeNum else { return false }
        var changed = false
        // A pair in both lists counts as read; processing both kinds as a set gives that.
        let entries = batch.receipts.map { (receipt: $0, read: false) } + batch.reads.map { (receipt: $0, read: true) }
        for (receipt, isRead) in entries where receipt.fromNode == me {
            guard let index = records.firstIndex(where: { $0.msgId == receipt.msgId }) else { continue }
            var record = records[index]
            var touched = false
            if !record.deliveredTo.contains(node) {
                record.deliveredTo.append(node)
                touched = true
            }
            let slot: Int
            if let found = record.recipients.firstIndex(where: { $0.node == node }) {
                slot = found
            } else {
                record.recipients.append(RecipientStatus(node: node))
                slot = record.recipients.count - 1
                touched = true
            }
            if record.recipients[slot].deliveredAtMs == nil {
                record.recipients[slot].deliveredAtMs = now
                touched = true
            }
            // There is nothing to read in an event: a read entry naming one is a receipt (spec 11).
            if isRead, !record.isEvent, record.recipients[slot].readAtMs == nil {
                record.recipients[slot].readAtMs = now
                touched = true
            }
            if record.state != .delivered {
                record.state = .delivered
                record.failure = nil
                record.nextAttemptAtMs = nil
                // Delivered implies the node took it and it went out, even if we never saw those.
                if record.handedAtMs == nil { record.handedAtMs = now }
                if record.heardAtMs == nil { record.heardAtMs = now }
                touched = true
            }
            if touched {
                commit(record, at: index, now: now)
                changed = true
            }
        }
        if changed { attemptSignal.signal() }
        return changed
    }

    // MARK: Attempt loop

    private func attemptLoop() async {
        while !Task.isCancelled {
            let next = await attemptPass()
            if Task.isCancelled { break }
            await park(attemptSignal, until: next)
        }
    }

    /// One sweep: housekeeping, then every due attempt in order. Returns the next deadline.
    private func attemptPass() async -> Int64? {
        guard await ensureLoaded() else { return clock.nowMs() + config.sendErrorRetryDelayMs }
        while !Task.isCancelled {
            if housekeep() { await persist() }
            guard let me = sealingNodeNum else { break }
            let now = clock.nowMs()
            guard now >= sendBlockedUntilMs,
                  let record = records.first(where: { isDue($0, now: now) }) else { break }
            if await attempt(msgId: record.msgId, myNode: me) == false { break }
        }
        return nextAttemptDeadline()
    }

    /// Spec 11 "Expiry": at least `maxAgeMs(for:)` (inclusive) since it was queued, whatever the
    /// state of an unfinished record and whatever keeps it from finishing.
    private func isExpired(_ record: OutboundMessage, now: Int64) -> Bool {
        now - record.sentAtMs >= maxAgeMs(for: record)
    }

    private func isDue(_ record: OutboundMessage, now: Int64) -> Bool {
        !record.state.isTerminal && !isExpired(record, now: now) && record.attempts < maxAttempts(for: record)
            && (record.nextAttemptAtMs ?? Int64.max) <= now && !unsavedMsgIds.contains(record.msgId)
    }

    /// Fails expired and unanswered records, purges old terminal ones. True if anything changed.
    private func housekeep() -> Bool {
        let now = clock.nowMs()
        var changed = false
        for index in records.indices {
            var record = records[index]
            guard !record.state.isTerminal else { continue }
            // First, so that expiry wins over a retry or a verdict falling due at the same instant.
            if isExpired(record, now: now) {
                fail(&record, .expired)
            } else if record.attempts >= maxAttempts(for: record),
                      let due = record.nextAttemptAtMs, due <= now {
                fail(&record, .noReceipt)
            } else {
                continue
            }
            commit(record, at: index, now: now)
            changed = true
        }
        // Purge by age, then keep only the newest `maxTerminalRecords` terminal ones of each class.
        var purged = records.filter { $0.state.isTerminal && now - $0.updatedAtMs >= config.terminalRetentionMs }
        for kind in DeliveryClass.allCases {
            var terminal = records.filter {
                DeliveryClass($0.payload) == kind && $0.state.isTerminal && !purged.contains($0)
            }
            if terminal.count > config.maxTerminalRecords {
                terminal.sort { $0.updatedAtMs < $1.updatedAtMs }
                purged += terminal.prefix(terminal.count - config.maxTerminalRecords)
            }
        }
        if !purged.isEmpty {
            let gone = Set(purged.map(\.msgId))
            records.removeAll { gone.contains($0.msgId) }
            for id in gone {
                for packetId in packetsByMsg.removeValue(forKey: id) ?? [] { packetToMsg[packetId] = nil }
            }
            changed = true
        }
        return changed
    }

    /// One attempt for `msgId`. Returns false when the pass should stop (link trouble).
    private func attempt(msgId: UInt64, myNode: UInt32) async -> Bool {
        guard myNode != 0 else { return false }
        guard let firstIndex = records.firstIndex(where: { $0.msgId == msgId }) else { return true }

        // The AAD binds fromNode, so a nonce is never reused under another node.
        if let sealed = records[firstIndex].sealedFromNode, sealed != myNode {
            var record = records[firstIndex]
            fail(&record, .nodeChanged)
            commit(record, at: firstIndex, now: clock.nowMs())
            await persist()
            return true
        }
        // Ask before sealing: a text the send gate holds back (spec 11, 13.5) must not be sealed,
        // counted, bound to this node, published or saved, every `sendErrorRetryDelayMs`.
        if await sendIsGated() {
            sendBlockedUntilMs = max(sendBlockedUntilMs, clock.nowMs() + config.sendErrorRetryDelayMs)
            return false
        }
        // The query suspended: the link and the record are read again.
        guard case .ready(let nodeAfterQuery) = senderState, nodeAfterQuery == myNode else { return false }
        let now = clock.nowMs()
        guard let index = records.firstIndex(where: { $0.msgId == msgId }),
              isDue(records[index], now: now) else { return true }
        var record = records[index]
        let payload: Data
        do {
            payload = try cipher.seal(Self.body(of: record), fromNode: myNode, nonce: record.nonce)
        } catch {
            // Unreachable after send()'s validation; fail rather than loop forever.
            fail(&record, (error as? EnvelopeError) == .payloadTooLarge ? .tooLarge : .rejectedByNode)
            commit(record, at: index, now: now)
            await persist()
            return true
        }
        record.sealedFromNode = myNode
        record.attempts += 1
        record.nextAttemptAtMs = now + scaledRetryDelayMs(afterAttempts: record.attempts)
        commit(record, at: index, now: now)
        // `sealedFromNode` must be on disk before the nonce goes out: otherwise a restart
        // under another node number would reuse the nonce with a different AAD.
        guard await persist() else {
            refund(msgId: msgId)
            sendBlockedUntilMs = max(sendBlockedUntilMs, clock.nowMs() + config.sendErrorRetryDelayMs)
            return false
        }

        // State may have moved while persisting (expired included: after expiry nothing is written).
        guard let current = records.first(where: { $0.msgId == msgId }), !current.state.isTerminal,
              !isExpired(current, now: clock.nowMs()),
              case .ready(let nodeNow) = senderState, nodeNow == myNode else {
            refund(msgId: msgId)
            await persist()
            return false
        }

        sendsInFlight += 1
        do {
            let packetId = try await sendUntilExpiry(OutgoingPacket(
                payload: payload, to: MeshKit.broadcastNode, channel: channelIndex,
                wantAck: true, hopLimit: MeshKit.defaultHopLimit, slotReserve: config.trackedSlotReserve),
                msgId: msgId, expiresAtMs: current.sentAtMs + maxAgeMs(for: current))
            // No await between mapping and taking the early results.
            packetToMsg[packetId] = msgId
            packetsByMsg[msgId, default: []].append(packetId)
            sendsInFlight -= 1
            let early = earlyResults.removeValue(forKey: packetId) ?? []
            if sendsInFlight == 0 { earlyResults.removeAll() }
            for outcome in early { await apply(outcome, packetId: packetId, msgId: msgId) }
            return true
        } catch PacketSendError.payloadTooLarge {
            // Refused before the write (spec 6.3): final, and no attempt is counted.
            sendsInFlight -= 1
            if sendsInFlight == 0 { earlyResults.removeAll() }
            if let index = records.firstIndex(where: { $0.msgId == msgId }), !records[index].state.isTerminal {
                var refused = records[index]
                refused.attempts = max(0, refused.attempts - 1)
                fail(&refused, .tooLarge)
                commit(refused, at: index, now: clock.nowMs())
            }
            await persist()
            return true
        } catch PacketSendError.notCrewChannel {
            // Refused under the crew-channel rule (spec 11, 13.5): a caller error, final, and no
            // attempt is counted. Unreachable while `channelIndex` is 0.
            sendsInFlight -= 1
            if sendsInFlight == 0 { earlyResults.removeAll() }
            if let index = records.firstIndex(where: { $0.msgId == msgId }), !records[index].state.isTerminal {
                var refused = records[index]
                refused.attempts = max(0, refused.attempts - 1)
                fail(&refused, .notCrewChannel)
                commit(refused, at: index, now: clock.nowMs())
            }
            await persist()
            return true
        } catch {
            // It never left the phone: refund the attempt and wait for ready/time.
            sendsInFlight -= 1
            if sendsInFlight == 0 { earlyResults.removeAll() }
            // Cancelled because a newer event superseded it: nothing is wrong with the link, so the
            // pass goes on (the superseding event is usually next).
            let superseded = records.first(where: { $0.msgId == msgId })?.failure == .superseded
            refund(msgId: msgId)
            if !superseded {
                sendBlockedUntilMs = max(sendBlockedUntilMs, clock.nowMs() + config.sendErrorRetryDelayMs)
            }
            await persist()
            return superseded
        }
    }

    /// What a record seals as: its event, or its text. Always with the record's `sentAtMs`, so every
    /// attempt is the same plaintext under the same nonce (spec 11).
    private static func body(of record: OutboundMessage) -> EnvelopeBody {
        switch record.payload {
        case .text(let text):
            return .text(TextMessage(sentAtMs: record.sentAtMs, text: text, replyTo: record.replyTo))
        case .event(var event):
            event.sentAtMs = record.sentAtMs
            return .event(event)
        }
    }

    /// `sender.send` in a child task that is cancelled when the text expires (spec 11 "Expiry":
    /// after it nothing more of the text is written). The send may wait for a free node slot
    /// and for the write lock; a cancelled send writes nothing and throws `CancellationError`,
    /// which the caller treats as "never left the phone". Cancelling this task cancels it too.
    /// The send is also cancelled when its event is superseded (`inFlightSends`).
    private func sendUntilExpiry(_ packet: OutgoingPacket, msgId: UInt64, expiresAtMs: Int64) async throws -> UInt32 {
        let sender = self.sender
        let clock = self.clock
        let send = Task { try await sender.send(packet) }
        inFlightSends[msgId] = send
        let timer = Task {
            do { try await clock.sleep(untilMs: expiresAtMs) } catch { return }
            send.cancel()
        }
        defer {
            timer.cancel()
            inFlightSends[msgId] = nil
        }
        return try await withTaskCancellationHandler { try await send.value } onCancel: { send.cancel() }
    }

    /// Whether the sender holds an envelope broadcast back now: the send gate or a restarting node
    /// (spec 13.5; neither counts an attempt). Nothing is written. Any other answer is left to
    /// `send` itself, which checks again at the write.
    private func sendIsGated() async -> Bool {
        let probe = OutgoingPacket(
            payload: Data(), to: MeshKit.broadcastNode, channel: channelIndex,
            wantAck: false, hopLimit: MeshKit.defaultHopLimit)
        let refusal = await sender.sendRefusal(for: probe)
        return refusal == .notConfiguredForCrew || refusal == .nodeRestarting
    }

    private func refund(msgId: UInt64) {
        guard let index = records.firstIndex(where: { $0.msgId == msgId }),
              !records[index].state.isTerminal else { return }
        var record = records[index]
        record.attempts = max(0, record.attempts - 1)
        record.nextAttemptAtMs = clock.nowMs()
        commit(record, at: index, now: clock.nowMs())
    }

    private func nextAttemptDeadline() -> Int64? {
        var best: Int64?
        func consider(_ t: Int64) { best = min(best ?? t, t) }
        let isReady = sealingNodeNum != nil
        for record in records {
            if record.state.isTerminal {
                consider(record.updatedAtMs + config.terminalRetentionMs)
                continue
            }
            consider(record.sentAtMs + maxAgeMs(for: record))
            // `send` signals the loop once the first save is in: no busy wait meanwhile.
            guard let due = record.nextAttemptAtMs, !unsavedMsgIds.contains(record.msgId) else { continue }
            if record.attempts >= maxAttempts(for: record) {
                // The final wait for a receipt runs on its absolute deadline, link or not.
                consider(due)
            } else if isReady {
                consider(max(due, sendBlockedUntilMs))
            }
        }
        return best
    }

    // MARK: Receipt flush loop

    /// A text arrived (or its copy did): one pending receipt per pair, whose arrival restarts the debounce.
    private func queueReceipt(from node: UInt32, msgId: UInt64, now: Int64) {
        if let index = pending.firstIndex(where: { $0.fromNode == node && $0.msgId == msgId }) {
            pending[index].lastArrivedAtMs = now
            return
        }
        appendPending(PendingReceipt(fromNode: node, msgId: msgId, firstArrivedAtMs: now))
    }

    private func appendPending(_ entry: PendingReceipt) {
        pending.append(entry)
        if pending.count > config.maxPendingReceipts {
            pending.removeFirst(pending.count - config.maxPendingReceipts)
        }
    }

    private func hasSentRead(_ pair: Receipt) -> Bool {
        readPairs.contains(pair)
    }

    private func isInboundEvent(_ pair: Receipt) -> Bool {
        inboundEventPairs.contains(pair)
    }

    private func recordInboundEventPair(_ pair: Receipt) {
        guard !isInboundEvent(pair) else { return }
        inboundEventPairs.append(pair)
        if inboundEventPairs.count > Self.maxInboundEventPairs {
            inboundEventPairs.removeFirst(inboundEventPairs.count - Self.maxInboundEventPairs)
        }
    }

    private func recordReadPair(_ pair: Receipt) {
        guard !hasSentRead(pair) else { return }
        readPairs.append(pair)
        if readPairs.count > config.maxPendingReceipts {
            readPairs.removeFirst(readPairs.count - config.maxPendingReceipts)
        }
    }

    /// Whether `entry` is part of the receipts envelope that is sealed and being written.
    private func isInFlight(_ entry: PendingReceipt) -> Bool {
        inFlightReceipts.contains { $0.pair == entry.pair && $0.read == entry.read }
    }

    /// Turns read entries on or off (spec 11, "Read receipts"; default on). The app calls it at
    /// start and when the user changes the setting; nothing is persisted here. While off:
    /// `markRead` queues and remembers nothing, re-receipts are plain receipts, a pending entry
    /// with a read goes out as a plain receipt, and a pending reads-only entry is dropped. Turning
    /// it on again sends no reads for texts read meanwhile.
    public func setSendsReads(_ on: Bool) {
        guard sendsReads != on else { return }
        sendsReads = on
        flushSignal.signal()
    }

    /// While reads are off, strips them from the pending entries (not from an envelope being
    /// written, which is untouched). True if anything changed. No await: callers rely on that.
    @discardableResult
    private func applyReadSwitch() -> Bool {
        guard !sendsReads else { return false }
        let before = pending
        var kept: [PendingReceipt] = []
        for var entry in pending {
            if entry.read, !isInFlight(entry) {
                guard entry.withReceipt else { continue }
                entry.read = false
                entry.withReceipt = false
            }
            kept.append(entry)
        }
        pending = kept
        return pending != before
    }

    /// What `markRead` did.
    public enum ReadMarkOutcome: Sendable, Equatable {
        /// The engine is stopped or its store is not loaded: nothing was recorded, so the caller
        /// must not treat the text as read.
        case notRecorded
        /// A read entry was queued, or joined the text's pending receipt.
        case queued
        /// Recorded, but no read entry will go out: read entries are off, one was sent or queued
        /// already, or the text is too old (spec 11).
        case notSent
    }

    /// The user has read a text this client accepted (spec 11, "Read receipts"). Texts only: an
    /// event gets no read entry (spec 11). The pair of one of the last 64 accepted events is
    /// refused (`.notSent`); that list is not persisted, so the caller still must not pass an
    /// event's pair. False when the
    /// engine is stopped or its store is not loaded, so the caller does not mark the text read;
    /// true otherwise, also when nothing is sent (see `ReadMarkOutcome`).
    @discardableResult
    public func markRead(fromNode: UInt32, msgId: UInt64, receivedAtMs: Int64, now: Int64) async -> Bool {
        await markReadOutcome(fromNode: fromNode, msgId: msgId, receivedAtMs: receivedAtMs, now: now) != .notRecorded
    }

    /// `markRead` with the detail of what happened. At most one read entry goes out per
    /// `(fromNode, msgId)`, and none for a text received over `receiptMaxAgeMs` ago (those are only
    /// remembered). A still-pending delivery receipt for the pair gains the read, so the pair goes
    /// out in both lists of one envelope (no new packet, no new arrival); otherwise a new reads-only
    /// entry is queued and counts as an arrival. An entry in the envelope being written is left
    /// alone and a new reads-only entry is queued beside it.
    public func markReadOutcome(fromNode: UInt32, msgId: UInt64, receivedAtMs: Int64, now: Int64) async -> ReadMarkOutcome {
        guard !stopped, await ensureLoaded() else { return .notRecorded }
        guard !stopped else { return .notRecorded }
        // No await from here to the persist: the checks and the queueing are atomic.
        guard sendsReads else { return .notSent }
        let pair = Receipt(fromNode: fromNode, msgId: msgId)
        // There is nothing to read in an event (spec 11): nothing is queued or remembered.
        if isInboundEvent(pair) { return .notSent }
        if hasSentRead(pair) { return .notSent }
        if pending.contains(where: { $0.pair == pair && $0.read }) { return .notSent }
        if now - receivedAtMs > config.receiptMaxAgeMs {
            recordReadPair(pair)
            await persist()
            return .notSent
        }
        if let index = pending.firstIndex(where: { $0.pair == pair && !$0.read && !isInFlight($0) }) {
            pending[index].read = true
            pending[index].withReceipt = true
        } else {
            appendPending(PendingReceipt(fromNode: fromNode, msgId: msgId, firstArrivedAtMs: now, read: true))
        }
        await persist()
        flushSignal.signal()
        return .queued
    }

    /// A duplicate text earns a receipt again, at most once per pair per
    /// `reReceiptIntervalMs` (the first copy's receipt does not count). Returns
    /// whether a receipt was queued; anything else is absorbed.
    private func queueReReceipt(from node: UInt32, msgId: UInt64, now: Int64) -> Bool {
        let pair = Receipt(fromNode: node, msgId: msgId)
        // Already owed: the pending entry answers this copy too (it only restarts the debounce).
        if let index = pending.firstIndex(where: { $0.pair == pair && $0.carriesReceipt }) {
            pending[index].lastArrivedAtMs = now
            return true
        }
        // A read waits alone (its receipt went out earlier): the receipt joins it (spec 11, Re-receipt).
        if sendsReads, let index = pending.firstIndex(where: { $0.pair == pair && $0.read && !isInFlight($0) }) {
            pending[index].withReceipt = true
            pending[index].lastArrivedAtMs = now
            return true
        }
        let interval = config.reReceiptIntervalMs
        // A clock that went backwards drops the entry too: one extra receipt beats keeping it forever.
        reReceiptQueuedAtMs = reReceiptQueuedAtMs.filter { now >= $0.value && now - $0.value < interval }
        let key = PairKey(node: node, msgId: msgId)
        guard reReceiptQueuedAtMs[key] == nil else { return false }
        reReceiptQueuedAtMs[key] = now
        // A text the user has read gets its re-receipt in both lists (spec 11), unless reads are off.
        // An event never does: a receiver MUST NOT send a read entry for one.
        let read = sendsReads && !isInboundEvent(pair)
            && (hasSentRead(pair) || pending.contains { $0.pair == pair && $0.read })
        appendPending(PendingReceipt(fromNode: node, msgId: msgId, firstArrivedAtMs: now, read: read, withReceipt: read))
        return true
    }

    private func flushLoop() async {
        while !Task.isCancelled {
            let next = await flushPass()
            if Task.isCancelled { break }
            await park(flushSignal, until: next)
        }
    }

    private func flushPass() async -> Int64? {
        while !Task.isCancelled {
            let now = clock.nowMs()
            var changed = applyReadSwitch()
            let aged = pending.filter { isAged($0, now: now) }
            if !aged.isEmpty {
                // A read that ages out unsent is still the pair's read (spec 11, "Otherwise").
                for entry in aged where entry.read { recordReadPair(entry.pair) }
                pending.removeAll { isAged($0, now: now) }
                changed = true
            }
            if changed { await persist() }
            pruneWrittenReceipts(now: clock.nowMs())
            if pending.isEmpty { batchJitterMs = nil }

            // Spec 11 hold-off: no receipts envelope at all until it ends (repeats wait too).
            guard clock.nowMs() >= receiptHoldOffUntilMs else { break }
            // Over: what was pending at its end has gone (or never was); later arrivals use their timers.
            if !flushAllIsDue { flushAllAfterHoldOff = false }
            if flushIsDue(now: clock.nowMs()) {
                guard let me = sealingNodeNum, clock.nowMs() >= receiptBlockedUntilMs else { break }
                if await flushChunk(myNode: me) { continue }
                // A refusal during that write started a hold-off (and cancelled it): its end still
                // flushes everything.
                guard clock.nowMs() >= receiptHoldOffUntilMs else { break }
                // The rest follows the usual timers (they are due by now) once the link allows.
                flushAllAfterHoldOff = false
                break
            }
            guard let due = repeats.first, due.dueAtMs <= clock.nowMs(), clock.nowMs() >= receiptBlockedUntilMs else { break }
            repeats.removeFirst()
            await sendRepeat(due)
        }
        return nextFlushDeadline()
    }

    /// Spec 11: dropped once `receiptMaxAgeMs` has passed since it was queued, inclusive.
    private func isAged(_ entry: PendingReceipt, now: Int64) -> Bool {
        now - entry.firstArrivedAtMs >= config.receiptMaxAgeMs
    }

    /// Everything pending at the end of a hold-off, or the batch's (jittered) debounce.
    private func flushIsDue(now: Int64) -> Bool {
        if flushAllIsDue { return true }
        guard let due = flushDueAt() else { return false }
        return now >= due
    }

    /// A refusal's hold-off flushes everything at its end (spec 11): something pending now was
    /// already pending then (restored, or queued during it). An entry that arrived after the end
    /// follows its own timers. Only meaningful once the hold-off is over.
    private var flushAllIsDue: Bool {
        flushAllAfterHoldOff && pending.contains { $0.lastArrivedAtMs <= receiptHoldOffUntilMs }
    }

    /// Debounce after the last arrival, capped by the max delay after the first, plus the batch's
    /// jitter (both bounds move by it, so it is never earlier than without the knob).
    private func flushDueAt() -> Int64? {
        guard let first = pending.map(\.firstArrivedAtMs).min(),
              let last = pending.map(\.lastArrivedAtMs).max() else { return nil }
        return min(last + config.receiptDebounceMs, first + config.receiptMaxDelayMs) + batchJitter()
    }

    /// 0...`receiptJitterMs`, drawn once per batch (redrawn after the queue empties).
    private func batchJitter() -> Int64 {
        guard config.receiptJitterMs > 0 else { return 0 }
        if let jitter = batchJitterMs { return jitter }
        let drawn = Int64((Double(config.receiptJitterMs) * random()).rounded(.down))
        let jitter = min(max(0, drawn), config.receiptJitterMs)
        batchJitterMs = jitter
        return jitter
    }

    /// The oldest pending entries up to 10, counting both lists; the entries of one pair (a restored
    /// receipt and a read queued beside it) always go together (spec 11).
    private func nextChunk() -> [PendingReceipt] {
        var chunk: [PendingReceipt] = []
        var taken = Set<Int>()
        var entries = 0
        for index in pending.indices where !taken.contains(index) {
            let pair = pending[index].pair
            let group = pending.indices[index...].filter { !taken.contains($0) && pending[$0].pair == pair }
            let count = group.reduce(0) { $0 + pending[$1].entryCount }
            guard entries + count <= CrewCipher.maxReceipts else { break }
            for member in group {
                chunk.append(pending[member])
                taken.insert(member)
            }
            entries += count
        }
        return chunk
    }

    /// A receipts envelope as the knobs want it: never tracked by the node's queue (reserve 0).
    private func receiptsPacket(_ payload: Data) -> OutgoingPacket {
        OutgoingPacket(
            payload: payload, to: MeshKit.broadcastNode, channel: channelIndex,
            wantAck: config.receiptWantAck, hopLimit: MeshKit.defaultHopLimit, slotReserve: 0,
            priority: config.receiptPriority)
    }

    /// Sends the oldest `maxReceipts` pending entries, receipts and reads together. False means stop and wait.
    private func flushChunk(myNode: UInt32) async -> Bool {
        // Ask before sealing: while the gate refuses, the entries stay and nothing is sealed.
        if await sendIsGated() {
            receiptBlockedUntilMs = clock.nowMs() + config.sendErrorRetryDelayMs
            return false
        }
        guard case .ready(let nodeAfterQuery) = senderState, nodeAfterQuery == myNode else { return false }
        // A refusal handled while the gate was asked started a hold-off (spec 11): nothing is
        // sealed or written, and no 5 s block; its end flushes everything. No await from here to
        // the send handle below, so a later refusal finds it to cancel.
        guard clock.nowMs() >= receiptHoldOffUntilMs else { return false }
        // Reads may have been turned off while the gate was asked: no await up to the seal below.
        applyReadSwitch()
        let chunk = nextChunk()
        guard myNode != 0 else { return false }
        // Only if the switch just emptied the queue: the pass looks again.
        guard !chunk.isEmpty else { return pending.isEmpty }
        let batch = ReceiptBatch(
            sentAtMs: clock.nowMs(),
            receipts: chunk.filter(\.carriesReceipt).map(\.pair),
            reads: chunk.filter(\.read).map(\.pair))
        let writtenOn = connection
        sendsInFlight += 1
        do {
            // Fresh CSPRNG nonce (the default): receipts must never share one.
            let payload = try cipher.seal(.receipts(batch), fromNode: myNode)
            // From here until the write returns, `markRead` leaves these entries unconverted.
            inFlightReceipts = chunk
            let packetId = try await sendReceiptsCancellably(receiptsPacket(payload))
            let now = clock.nowMs()
            let seq = recordCarried(chunk)
            emit(.receiptsSent(
                fromNode: myNode, packetId: packetId, receipts: batch.receipts, reads: batch.reads, isRepeat: false))
            inFlightReceipts = []
            for sent in chunk where sent.read { recordReadPair(sent.pair) }
            removePending(chunk)
            if pending.isEmpty { batchJitterMs = nil }
            // Lost on the air it is not retried (the sender's retry repairs it); refused it is
            // restored, but only on the connection that wrote it.
            if connection == writtenOn {
                writtenReceipts.append(WrittenReceipts(packetId: packetId, seq: seq, writtenAtMs: now, entries: chunk))
                // The repeat carries the receipts only: at most one read entry per pair (spec 11, N70).
                let receipts = Self.receiptsOnly(chunk)
                if let delay = config.receiptRepeatAfterMs, !receipts.isEmpty {
                    repeats.append(ScheduledRepeat(
                        dueAtMs: now + max(0, delay), seq: seq, entries: receipts, connection: writtenOn))
                }
            }
            // Results that beat the write's return are its first ones: applied before anything else.
            let early = earlyResults.removeValue(forKey: packetId) ?? []
            sendsInFlight -= 1
            if sendsInFlight == 0 { earlyResults.removeAll() }
            for outcome in early { await applyReceiptOutcome(outcome, packetId: packetId) }
            await persist()
            return true
        } catch EnvelopeError.payloadTooLarge, PacketSendError.payloadTooLarge, PacketSendError.notCrewChannel {
            // Too large, or not the crew channel, is final (spec 11): retrying the same entries
            // would block receipts forever.
            inFlightReceipts = []
            sendsInFlight -= 1
            if sendsInFlight == 0 { earlyResults.removeAll() }
            removePending(chunk)
            await persist()
            return true
        } catch is CancellationError {
            // Cancelled by a refusal's hold-off (or the engine stopping): nothing was written and
            // the entries stay pending. No 5 s retry: the hold-off already blocks, and at its end
            // everything pending goes at once.
            inFlightReceipts = []
            sendsInFlight -= 1
            if sendsInFlight == 0 { earlyResults.removeAll() }
            return false
        } catch {
            inFlightReceipts = []
            sendsInFlight -= 1
            if sendsInFlight == 0 { earlyResults.removeAll() }
            receiptBlockedUntilMs = clock.nowMs() + config.sendErrorRetryDelayMs
            return false
        }
    }

    /// `sender.send` in a child task that `restore` cancels when a hold-off starts (as
    /// `sendUntilExpiry` does for texts): a cancelled send writes nothing and throws
    /// `CancellationError`; one that already wrote returns its packet id as usual.
    private func sendReceiptsCancellably(_ packet: OutgoingPacket) async throws -> UInt32 {
        let sender = self.sender
        let send = Task { try await sender.send(packet) }
        inFlightReceiptSend = send
        // Only this send's handle: a flush started by `start()` while `stop()` waited for this one
        // may have set its own since, and a refusal must still cancel that one.
        defer { if inFlightReceiptSend == send { inFlightReceiptSend = nil } }
        return try await withTaskCancellationHandler { try await send.value } onCancel: { send.cancel() }
    }

    /// Removes exactly the entries that went out (one per pair and kind): a read entry queued
    /// beside an in-flight receipt for the same text stays.
    private func removePending(_ entries: [PendingReceipt]) {
        for sent in entries {
            if let index = pending.firstIndex(where: { $0.pair == sent.pair && $0.read == sent.read }) {
                pending.remove(at: index)
            }
        }
    }

    // MARK: Written receipts envelopes (spec 11, Receipts)

    /// A written receipts envelope waiting for its first QueueStatus.
    private struct WrittenReceipts {
        var packetId: UInt32
        var seq: Int
        var writtenAtMs: Int64
        var entries: [PendingReceipt]
    }

    private struct ScheduledRepeat {
        var dueAtMs: Int64
        var seq: Int
        /// Plain receipts (`receiptsOnly`): a repeat never carries a read entry.
        var entries: [PendingReceipt]
        var connection: Int
    }

    /// One pair and one kind (`read` false: the receipt).
    private struct CarriedKey: Hashable {
        var node: UInt32
        var msgId: UInt64
        var read: Bool
    }

    /// Notes a write of `entries` and returns its sequence number.
    private func recordCarried(_ entries: [PendingReceipt]) -> Int {
        let seq = receiptWriteSeq
        receiptWriteSeq += 1
        for entry in entries {
            if entry.carriesReceipt { lastCarriedSeq[CarriedKey(node: entry.fromNode, msgId: entry.msgId, read: false)] = seq }
            if entry.read { lastCarriedSeq[CarriedKey(node: entry.fromNode, msgId: entry.msgId, read: true)] = seq }
        }
        return seq
    }

    private func carriedAfter(_ seq: Int, _ entry: PendingReceipt, read: Bool) -> Bool {
        (lastCarriedSeq[CarriedKey(node: entry.fromNode, msgId: entry.msgId, read: read)] ?? -1) > seq
    }

    /// Ends the wait of envelopes written longer than `receiptResultWaitMs` ago, and forgets the
    /// carried writes no tracked envelope or repeat can ask about any more.
    private func pruneWrittenReceipts(now: Int64) {
        writtenReceipts.removeAll { now - $0.writtenAtMs > config.receiptResultWaitMs }
        let oldest = (writtenReceipts.map(\.seq) + repeats.map(\.seq)).min()
        guard let oldest else {
            lastCarriedSeq.removeAll()
            return
        }
        lastCarriedSeq = lastCarriedSeq.filter { $0.value > oldest }
    }

    /// The link went down or now leads to another node: no QueueStatus of the old connection can
    /// come, so its envelopes are done with, and their repeats are dropped (spec 11, Receipts).
    private func endConnection() {
        connection += 1
        writtenReceipts.removeAll()
        repeats.removeAll()
        lastCarriedSeq.removeAll()
    }

    /// What the node said about a tracked receipts envelope. Only the first QueueStatus counts: res 0
    /// and res 7 (`tooLarge`, also a TOO_LARGE routing reply from our node) end the wait, as does a
    /// link loss; any other res restores the entries. Other routing replies change nothing.
    private func applyReceiptOutcome(_ outcome: PacketOutcome, packetId: UInt32) async {
        let now = clock.nowMs()
        pruneWrittenReceipts(now: now)
        guard let index = writtenReceipts.firstIndex(where: { $0.packetId == packetId }) else { return }
        switch outcome {
        case .heardOnMesh, .failed:
            return
        case .handedToNode, .tooLarge, .linkLost:
            writtenReceipts.remove(at: index)
        case .rejectedByNode:
            let refused = writtenReceipts.remove(at: index)
            await restore(refused, now: now)
        }
    }

    /// Spec 11: a refused envelope's entries become pending again as the kind they were, with their
    /// age, unless 30 min have passed, the same pair and kind is pending, or a later write carried
    /// it. Not an arrival, no re-receipt clock. A read is dropped while reads are off. Then the
    /// hold-off of `10 s x J` (J fresh) starts, after which everything pending goes at once.
    private func restore(_ refused: WrittenReceipts, now: Int64) async {
        var receipts = 0
        var reads = 0
        for entry in refused.entries where !isAged(entry, now: now) {
            let receipt = entry.carriesReceipt && !carriedAfter(refused.seq, entry, read: false)
                && !pending.contains { $0.pair == entry.pair && $0.carriesReceipt }
            let read = entry.read && sendsReads && !carriedAfter(refused.seq, entry, read: true)
                && !pending.contains { $0.pair == entry.pair && $0.read }
            guard receipt || read else { continue }
            insertByAge(PendingReceipt(
                fromNode: entry.fromNode, msgId: entry.msgId, firstArrivedAtMs: entry.firstArrivedAtMs,
                lastArrivedAtMs: entry.lastArrivedAtMs, read: read, withReceipt: read && receipt))
            if receipt { receipts += 1 }
            if read { reads += 1 }
        }
        // Its entries are pending again, so they get their own repeat when they go out.
        repeats.removeAll { $0.seq == refused.seq }
        receiptHoldOffUntilMs = max(receiptHoldOffUntilMs, now + config.rejectedDelayMs(random: random()))
        flushAllAfterHoldOff = true
        // A chunk still waiting inside `sender.send` must not be written inside the hold-off.
        inFlightReceiptSend?.cancel()
        emit(.receiptsRequeued(packetId: refused.packetId, receipts: receipts, reads: reads))
        if receipts + reads > 0 { await persist() }
        flushSignal.signal()
    }

    /// Keeps `pending` oldest first, so a restored entry goes out before younger ones.
    private func insertByAge(_ entry: PendingReceipt) {
        let index = pending.firstIndex { $0.firstArrivedAtMs > entry.firstArrivedAtMs } ?? pending.count
        pending.insert(entry, at: index)
    }

    /// The receipt entries of `entries`, as plain receipts: a pair's read is dropped, and so is an
    /// entry that was a read only.
    private static func receiptsOnly(_ entries: [PendingReceipt]) -> [PendingReceipt] {
        entries.filter(\.carriesReceipt).map {
            PendingReceipt(
                fromNode: $0.fromNode, msgId: $0.msgId, firstArrivedAtMs: $0.firstArrivedAtMs,
                lastArrivedAtMs: $0.lastArrivedAtMs)
        }
    }

    /// The extra copy of a written envelope (`receiptRepeatAfterMs`, P4-9): its receipt entries only
    /// (`receiptsOnly`), sealed afresh, never tracked or repeated, dropped (not queued) when the link
    /// is down or was replaced, when later writes carried every entry, or when anything stops the write.
    private func sendRepeat(_ due: ScheduledRepeat) async {
        guard due.connection == connection, let me = sealingNodeNum else { return }
        guard due.entries.contains(where: { !carriedAfter(due.seq, $0, read: false) }) else { return }
        if await sendIsGated() { return }
        guard due.connection == connection, sealingNodeNum == me else { return }
        let entries = due.entries
        let batch = ReceiptBatch(sentAtMs: clock.nowMs(), receipts: entries.map(\.pair), reads: [])
        do {
            let payload = try cipher.seal(.receipts(batch), fromNode: me)
            let packetId = try await sender.send(receiptsPacket(payload))
            _ = recordCarried(entries)
            emit(.receiptsSent(
                fromNode: me, packetId: packetId, receipts: batch.receipts, reads: batch.reads, isRepeat: true))
        } catch {
            return
        }
    }

    private struct PairKey: Hashable {
        var node: UInt32
        var msgId: UInt64
    }

    private func nextFlushDeadline() -> Int64? {
        var best: Int64?
        func consider(_ t: Int64) { best = min(best ?? t, t) }
        let ready = sealingNodeNum != nil
        if let due = flushAllIsDue ? receiptHoldOffUntilMs : flushDueAt() {
            if ready { consider(max(due, receiptBlockedUntilMs, receiptHoldOffUntilMs)) }
        }
        if let first = pending.map(\.firstArrivedAtMs).min() { consider(first + config.receiptMaxAgeMs) }
        // Repeats wait behind a due flush that is blocked, so they share its block.
        if ready, let due = repeats.first?.dueAtMs { consider(max(due, receiptHoldOffUntilMs, receiptBlockedUntilMs)) }
        return best
    }

    // MARK: Parking

    /// Sleeps until `deadline` (absolute, clock ms) or until `signal` fires,
    /// whichever is first. `nil` waits for the signal alone. Returns at once if
    /// the deadline has already passed, so the loop re-evaluates instead of sleeping.
    private func park(_ signal: DeliveryWakeSignal, until deadline: Int64?) async {
        let clock = self.clock
        if let deadline, deadline <= clock.nowMs() { return }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await signal.wait() }
            if let deadline {
                group.addTask {
                    // Absolute: a clock move after the check above cannot make the wake late.
                    try? await clock.sleep(untilMs: deadline)
                }
            }
            await group.next()
            group.cancelAll()
        }
    }
}

// MARK: - Helpers

/// Airtime limits the app may set at run time (`DeliveryEngine.setRetryLimits`); the defaults change nothing.
public struct DeliveryRetryLimits: Sendable, Equatable {
    /// Multiplies the delay after each attempt (and the final wait for a receipt), cap included.
    public var retryDelayFactor: Double
    /// Replaces `DeliveryConfig.maxAttempts` (at least 1 is used) when set; an event uses the
    /// lower of it and `eventMaxAttempts`.
    public var maxAttempts: Int?

    public init(retryDelayFactor: Double = 1, maxAttempts: Int? = nil) {
        self.retryDelayFactor = retryDelayFactor
        self.maxAttempts = maxAttempts
    }
}

/// One-shot wake-up with memory: a `signal()` that arrives while nobody waits
/// makes the next `wait()` return at once, so a change during a pass is never lost.
final class DeliveryWakeSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = false
    private var continuation: CheckedContinuation<Void, Never>?

    func signal() {
        lock.lock()
        if let c = continuation {
            continuation = nil
            lock.unlock()
            c.resume()
        } else {
            pending = true
            lock.unlock()
        }
    }

    /// Returns after `signal()`; also returns (without consuming a signal) on cancellation.
    func wait() async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                lock.lock()
                if pending {
                    pending = false
                    lock.unlock()
                    c.resume()
                } else if Task.isCancelled {
                    lock.unlock()
                    c.resume()
                } else {
                    continuation = c
                    lock.unlock()
                }
            }
        } onCancel: {
            lock.lock()
            let c = continuation
            continuation = nil
            lock.unlock()
            c?.resume()
        }
    }
}

/// Lets `start()` read the first event itself and hand the rest to a task.
private final class DeliveryEventIterator: @unchecked Sendable {
    private var iterator: AsyncStream<PacketSenderEvent>.Iterator

    init(_ stream: AsyncStream<PacketSenderEvent>) {
        iterator = stream.makeAsyncIterator()
    }

    func next() async -> PacketSenderEvent? {
        await iterator.next()
    }
}
