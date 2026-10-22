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
    /// Draft 9 "legacy single-key mode" (decision 2a): the one key, a permissive audience table,
    /// packets need no attribution, and it is also the gate key. Nil in Draft 10 mode, where the
    /// `keyring` and `registry` below decide. Deleted with `init(cipher:)` in the cleanup phase.
    private let legacyCipher: CrewCipher?
    /// Draft 10 mode: the keys the client holds (spec 16.1) and the host's node registry (16.3). Both
    /// are replaced as a whole by `updateKeys`. Unused in legacy mode.
    private var keyring: Keyring
    private var registry: NodeRegistry
    /// Ciphers of the held keys, rebuilt from `keyring` (the derivation is not free): crew keys by
    /// `keyId`, and the own personal key.
    private var crewCiphers: [UInt32: CrewCipher] = [:]
    private var ownCipher: CrewCipher?
    /// The crew key id a version 1 to 4 snapshot belonged to (decision 4a), used once on load.
    private let legacyCrewKeyId: UInt32?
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
    /// Legacy mode's window. Draft 10 mode saves it empty (the keyed window replaces it).
    private var replayWindow = ReplayWindow()
    /// Draft 10 mode's window: one for all keys, entries keyed by the opening key (spec 9).
    private var keyedWindow = KeyedReplayWindow()
    /// Crew keys removed by `updateKeys` before the store was loaded; their records, pending entries and
    /// window entries are purged as soon as it is (memory only).
    private var purgeOnLoad: Set<UInt32> = []
    /// The newest `sent_at_ms` of a friend's roster announce per node (memory only), so only a newer
    /// one changes the shown name (spec 11, Draft 10 Roster).
    private var friendProfileAtMs: [UInt32: Int64] = [:]
    /// Friends events whose last counted attempt was written, until its `QueueStatus` comes back or
    /// `flowControlWaitMs` passes without one (memory only): the event is then `sent` (spec 11, Draft 10).
    private var sentWatches: [UInt64: SentWatch] = [:]
    private struct SentWatch {
        var packetId: UInt32
        var deadlineMs: Int64
    }
    /// A write whose `QueueStatus` has not come back within 5 s stops counting (spec 11, Flow control).
    private static let flowControlWaitMs: Int64 = 5_000
    /// Texts a read entry was already sent for (or deliberately not sent for, being old), newest last.
    /// Filed per crew key (a pair under two keys is two texts, spec 9 Draft 10); an entry loaded from a
    /// file has no key (the file stores the pair alone) and matches under every key.
    private var readPairs: [ReadPair] = []
    private var saveTail: Task<Bool, Never>?
    /// Recent accepted inbound events, newest last (memory only): a receiver MUST NOT send a read
    /// entry for an event (spec 11), so `markRead` on one of these pairs queues nothing.
    private var inboundEventPairs: [KeyedPair] = []
    /// Events to all friends received (personal key): they get no read entry under any crew key.
    private var inboundPersonalEventPairs: [Receipt] = []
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
    /// When the last re-receipt per pair and crew key was queued; entries older than the interval are pruned.
    private var reReceiptQueuedAtMs: [KeyedPair: Int64] = [:]
    /// Pending entries receipt suppression must leave alone (memory only; spec 11 Draft 10): a re-receipt,
    /// or a first receipt a duplicate of its pair already matched. Pruned with the pending entry.
    /// Whether the host knows that `holderUid` holds the personal key of `ofUid` (receipt suppression,
    /// spec 11 Draft 10). Nil, the default: never suppress.
    private var receiptSuppression: (@Sendable (_ holderUid: String, _ ofUid: String) -> Bool)?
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
    /// No receipts envelope of a crew key is written before its entry here: the hold-off after a refusal
    /// of one of its envelopes (`10 s x J`), per crew key (spec 11, Draft 10 "Receipts per crew").
    private var receiptHoldOffUntilMs: [UInt32: Int64] = [:]
    /// Set by a refusal: when the key's hold-off ends, every pending entry of that key is flushed at once.
    /// Cleared only once the hold-off is over and nothing that was pending at its end is left
    /// (`flushAllIsDue`), so a refusal that restored nothing still ends its hold-off with a flush of what
    /// queued meanwhile.
    private var flushAllAfterHoldOff: Set<UInt32> = []
    /// `receiptJitterMs` drawn for the current batch of each crew key, until its queue empties.
    private var batchJitterMs: [UInt32: Int64] = [:]
    /// Draft 10 mode: the quiet delay (`receiptQuietMinMs...receiptQuietMaxMs`) drawn for the current
    /// batch of each crew key, until its queue empties.
    private var batchQuietMs: [UInt32: Int64] = [:]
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
    private var taggedSubscribers: [Int: AsyncStream<(crewEpoch: Int, update: DeliveryUpdate)>.Continuation] = [:]
    /// The host's crew epoch, as of the last key swap (`updateKeys(..., crewEpoch:)`): every update is
    /// tagged with the value current when the engine emitted it, so the host can tell an update of
    /// departed keys from a current one however late it reads it.
    private var keysTag: Int
    private var nextSubscriberId = 0

    /// Draft 10 engine (decision 1a): one engine per paired node whenever the client holds any key.
    /// `keyring` and `registry` are replaced as a whole by `updateKeys`. `legacyCrewKeyId` is the crew key
    /// id a version 1 to 4 snapshot belonged to (decision 4a): such a file is migrated once on load.
    /// `crewEpoch` is the host's epoch for the first keys; it only tags the engine's internal update
    /// stream (`taggedUpdates()`).
    public init(
        keyring: Keyring, registry: NodeRegistry, sender: PacketSender, store: DeliveryStore, clock: MeshClock,
        config: DeliveryConfig = .init(), channelIndex: UInt32 = 0,
        random: @escaping @Sendable () -> Double = { Double.random(in: 0..<1) },
        nonceSource: @escaping @Sendable () -> Data = {
            var rng = SystemRandomNumberGenerator()
            return Data((0..<12).map { _ in UInt8.random(in: 0...255, using: &rng) })
        },
        legacyCrewKeyId: UInt32? = nil, crewEpoch: Int = 0
    ) {
        self.legacyCipher = nil
        self.keysTag = crewEpoch
        self.keyring = keyring
        self.registry = registry
        self.legacyCrewKeyId = legacyCrewKeyId
        self.sender = sender
        self.store = store
        self.clock = clock
        self.config = config
        self.channelIndex = channelIndex
        self.random = random
        self.nonceSource = nonceSource
        (crewCiphers, ownCipher) = Self.ciphers(of: keyring)
    }

    /// Draft 9 legacy single-key mode (decision 2a): one key, a permissive audience table, no
    /// attribution needed, the key is also the gate key. Kept as the regression net for D2.
    public init(
        cipher: CrewCipher, sender: PacketSender, store: DeliveryStore, clock: MeshClock,
        config: DeliveryConfig = .init(), channelIndex: UInt32 = 0,
        random: @escaping @Sendable () -> Double = { Double.random(in: 0..<1) },
        nonceSource: @escaping @Sendable () -> Data = {
            var rng = SystemRandomNumberGenerator()
            return Data((0..<12).map { _ in UInt8.random(in: 0...255, using: &rng) })
        }
    ) {
        self.legacyCipher = cipher
        self.keysTag = 0
        self.keyring = Keyring(ownUid: "")
        self.registry = NodeRegistry()
        self.legacyCrewKeyId = nil
        self.sender = sender
        self.store = store
        self.clock = clock
        self.config = config
        self.channelIndex = channelIndex
        self.random = random
        self.nonceSource = nonceSource
    }

    private static func ciphers(of keyring: Keyring) -> ([UInt32: CrewCipher], CrewCipher?) {
        (Dictionary(
            keyring.crewKeys.map { ($0.keyId, CrewCipher(crewKey: $0)) }, uniquingKeysWith: { first, _ in first }),
         keyring.ownKey.map { CrewCipher(crewKey: $0) })
    }

    /// The cipher a record of `audience` is sealed with (spec 16.2): the legacy key; our personal key
    /// for friends; the named crew key. Nil when that key is not held.
    private func sealingCipher(for audience: DeliveryAudience) -> CrewCipher? {
        if let legacyCipher { return legacyCipher }
        switch audience {
        case .friends: return ownCipher
        case .crew(let keyId): return crewCiphers[keyId]
        }
    }

    /// The cipher of the crew key `keyId` (receipts, spec 11 "Receipts per crew").
    private func crewCipher(keyId: UInt32) -> CrewCipher? {
        legacyCipher ?? crewCiphers[keyId]
    }

    /// What the send gate is told (spec 13.5, Draft 10): the own personal key decides the match; a
    /// client with only crew keys has no personal channel, so the match never holds; no key is a tool.
    private var gateIdentity: SendGateIdentity {
        if let own = keyring.ownKey { return .ownPersonal(own) }
        return keyring.crewKeys.isEmpty ? .none : .crewKeysOnly
    }

    /// Whether this engine can seal `record` and pass the send gate now. Legacy mode has its one key. In
    /// Draft 10 mode the gate always uses the own personal key (spec 13.5), so without one nothing is
    /// written and the gate is not polled (decision 6); the record's own audience key must be held too.
    /// A record that cannot be sealed is never due, so it cannot hold up the others.
    private func canSeal(_ record: OutboundMessage) -> Bool {
        legacyCipher != nil || (ownCipher != nil && sealingCipher(for: record.audience) != nil)
    }

    /// The audience a new record is sealed for, and the checks before it is queued (spec 16.2, decision 6).
    /// `requested` nil means "the sole crew": `noCrewKey` for none, `ambiguousCrew` for several. A named
    /// crew key that is not held, or a body its key's role may not carry (a text for all friends), is
    /// `wrongAudience`; no own personal key is `noPersonalKey`. Nothing is sealed or written on a throw.
    /// Legacy mode has one key and no personal audience.
    private func resolveAudience(_ requested: DeliveryAudience?, body: EnvelopeBody) throws -> DeliveryAudience {
        if legacyCipher != nil {
            if requested == .friends { throw DeliveryError.wrongAudience }
            return requested ?? .crew(keyId: 0)
        }
        let audience: DeliveryAudience
        switch requested {
        case nil:
            let crews = keyring.crewKeys
            guard let first = crews.first else { throw DeliveryError.noCrewKey }
            guard crews.count == 1 else { throw DeliveryError.ambiguousCrew }
            audience = .crew(keyId: first.keyId)
        case .friends?:
            audience = .friends
        case .crew(let keyId)?:
            guard crewCiphers[keyId] != nil else { throw DeliveryError.wrongAudience }
            audience = .crew(keyId: keyId)
        }
        let role: KeyRole.Kind = audience == .friends ? .personal : .crew
        guard Audience.allows(role, body: body) else { throw DeliveryError.wrongAudience }
        guard ownCipher != nil else { throw DeliveryError.noPersonalKey }
        return audience
    }

    // MARK: Lifecycle

    /// Loads the store, subscribes to the sender and starts both loops.
    public func start() async {
        guard !started else { return }
        started = true
        stopped = false
        // Before any send: this engine's envelopes must never reach a node that is not this client's (spec 13.5).
        if let legacyCipher {
            await sender.requireCrew(legacyCipher.crewKey)
        } else {
            await sender.requireGate(gateIdentity)
        }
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

    /// Replaces the keys and the node registry as a whole (decision 1a; the client owns the
    /// `Keyring`). A crew key that is gone takes its records, pending receipts and window entries
    /// with it, and the result is saved (leaving a crew purges only that crew). The send gate is told
    /// the new identity, and the loops wake: an added own key lets queued friends events go. No effect
    /// in legacy mode, which has one fixed key.
    public func updateKeys(keyring newKeyring: Keyring, registry newRegistry: NodeRegistry) async {
        await updateKeys(keyring: newKeyring, registry: newRegistry, crewEpoch: keysTag)
    }

    /// `updateKeys` that also sets the tag of every later update, in the same synchronous step as the
    /// key swap (before any suspension): the host passes the crew epoch the new keys belong to.
    func updateKeys(keyring newKeyring: Keyring, registry newRegistry: NodeRegistry, crewEpoch: Int) async {
        guard legacyCipher == nil else { return }
        keysTag = crewEpoch
        let gone = Set(keyring.crewKeys.filter { !newKeyring.crewKeys.contains($0) }.map(\.keyId))
        keyring = newKeyring
        registry = newRegistry
        (crewCiphers, ownCipher) = Self.ciphers(of: newKeyring)
        // No await from the assignments above to the purge: the swap and the purge are atomic.
        var purged = false
        if !gone.isEmpty {
            if loaded {
                purged = purgeCrews(gone)
            } else {
                purgeOnLoad.formUnion(gone)
            }
        }
        attemptSignal.signal()
        flushSignal.signal()
        if started, !stopped { await sender.requireGate(gateIdentity) }
        if purged { await persist() }
    }

    /// Drops everything that belongs to the crews `keyIds` (memory only; the caller saves).
    /// True if anything changed.
    private func purgeCrews(_ keyIds: Set<UInt32>) -> Bool {
        let before = (records.count, pending.count, keyedWindow)
        let goneRecords = records.filter { if case .crew(let id) = $0.audience { return keyIds.contains(id) } else { return false } }
        for record in goneRecords {
            inFlightSends[record.msgId]?.cancel()
            unsavedMsgIds.remove(record.msgId)
            for packetId in packetsByMsg.removeValue(forKey: record.msgId) ?? [] { packetToMsg[packetId] = nil }
        }
        let goneIds = Set(goneRecords.map(\.msgId))
        records.removeAll { goneIds.contains($0.msgId) }
        pending.removeAll { keyIds.contains($0.crewKeyId) }
        inFlightReceipts.removeAll { keyIds.contains($0.crewKeyId) }
        for index in writtenReceipts.indices { writtenReceipts[index].entries.removeAll { keyIds.contains($0.crewKeyId) } }
        for index in repeats.indices { repeats[index].entries.removeAll { keyIds.contains($0.crewKeyId) } }
        repeats.removeAll { $0.entries.isEmpty }
        for id in keyIds {
            receiptHoldOffUntilMs[id] = nil
            flushAllAfterHoldOff.remove(id)
            batchJitterMs[id] = nil
            batchQuietMs[id] = nil
        }
        readPairs.removeAll { $0.crewKeyId.map(keyIds.contains) ?? false }
        inboundEventPairs.removeAll { keyIds.contains($0.crewKeyId) }
        reReceiptQueuedAtMs = reReceiptQueuedAtMs.filter { !keyIds.contains($0.key.crewKeyId) }
        for id in keyIds { keyedWindow = keyedWindow.removingEntries(of: ReplayKey(role: .crew, keyId: id)) }
        return before.0 != records.count || before.1 != pending.count || before.2 != keyedWindow || !goneRecords.isEmpty
    }

    // MARK: Public API

    /// Queues a text for the sole crew (`noCrewKey` / `ambiguousCrew` otherwise; `noPersonalKey` when the
    /// client has no personal key of its own, spec 13.5). It is persisted before anything else happens,
    /// so it survives an app kill and works while the node is down.
    ///
    /// `replyTo` names the text this one answers; the text then has the lower reply limit (spec 5).
    public func send(text: String, replyTo: Receipt? = nil) async throws -> OutboundMessage {
        try await queueText(text, replyTo: replyTo, audience: nil)
    }

    /// Queues a text for the crew with crew key `keyId` (`wrongAudience` if that key is not held).
    public func send(text: String, replyTo: Receipt? = nil, crew keyId: UInt32) async throws -> OutboundMessage {
        try await queueText(text, replyTo: replyTo, audience: .crew(keyId: keyId))
    }

    /// Any audience, for tests of the sender's table (spec 16.2): a text for `.friends` is `wrongAudience`.
    func send(text: String, replyTo: Receipt? = nil, audience: DeliveryAudience) async throws -> OutboundMessage {
        try await queueText(text, replyTo: replyTo, audience: audience)
    }

    private func queueText(_ text: String, replyTo: Receipt?, audience requested: DeliveryAudience?) async throws
        -> OutboundMessage
    {
        guard !stopped else { throw DeliveryError.stopped }
        guard await ensureLoaded() else { throw DeliveryError.storageFailed }
        // stop() may have run during the load (leaveCrew): no await between here and the enqueue.
        guard !stopped else { throw DeliveryError.stopped }
        let now = clock.nowMs()
        let body = EnvelopeBody.text(TextMessage(sentAtMs: now, text: text, replyTo: replyTo))
        do {
            try body.validate()
        } catch let error as EnvelopeError {
            throw DeliveryError.invalidText(error)
        }
        let audience = try resolveAudience(requested, body: body)
        // No await between this check and the append: concurrent sends cannot overshoot the cap.
        guard unfinishedCount(.text) < policy(.text).queueCap else {
            throw DeliveryError.queueFull
        }
        let (nonce, msgId) = try freshNonce(orThrow: .invalidText(.badNonceLength))
        let record = OutboundMessage(
            msgId: msgId, text: text, sentAtMs: now, state: .queued, attempts: 0,
            nextAttemptAtMs: now, updatedAtMs: now, nonce: nonce, replyTo: replyTo,
            audience: audience)
        return try await enqueue(record)
    }

    /// Queues an event for the sole crew (spec 5 type 4, spec 11 Events), persisted before anything else
    /// like a text. A status event (every kind but `.message`) first supersedes every unfinished earlier
    /// status event of the same audience whose `ref` has the same UTF-8 bytes (`.sharingPaused` and
    /// `.sharingResumed` have none, so they supersede each other): those fail `.superseded` and are never
    /// written again. Only then is the `maxOutboundEvents` cap counted, so a superseding event is never
    /// the one too many.
    ///
    /// `sentAtMs` defaults to the engine's clock. It must be when the app queues the event, never an
    /// earlier action time (spec 5); the 2 h expiry runs from it.
    public func send(
        event kind: EventKind, ref: String? = nil, code: UInt32? = nil, etaMin: UInt32? = nil,
        sentAtMs: Int64? = nil
    ) async throws -> OutboundMessage {
        try await queueEvent(kind, ref: ref, code: code, etaMin: etaMin, sentAtMs: sentAtMs, audience: nil)
    }

    /// Queues an event for `audience` (spec 16.2): `.friends` seals it with our personal key and writes it
    /// twice (spec 11, Draft 10); `.crew(keyId:)` seals it with that crew key. Superseding is per audience.
    public func send(
        event kind: EventKind, ref: String? = nil, code: UInt32? = nil, etaMin: UInt32? = nil,
        sentAtMs: Int64? = nil, audience: DeliveryAudience
    ) async throws -> OutboundMessage {
        try await queueEvent(kind, ref: ref, code: code, etaMin: etaMin, sentAtMs: sentAtMs, audience: audience)
    }

    private func queueEvent(
        _ kind: EventKind, ref: String?, code: UInt32?, etaMin: UInt32?, sentAtMs: Int64?,
        audience requested: DeliveryAudience?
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
        let audience = try resolveAudience(requested, body: .event(event))
        // No await from here to the append: the supersede, the cap and the table entry are atomic.
        let superseded = supersededIndices(by: event, audience: audience)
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
            nextAttemptAtMs: now, updatedAtMs: now, nonce: nonce, audience: audience)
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
    /// Only events of the same `audience` count (spec 11, Draft 10): a status to all friends and one to
    /// a crew are two envelopes that never supersede each other. A `sent` event is finished.
    private func supersededIndices(by event: EventMessage, audience: DeliveryAudience) -> [Int] {
        guard event.kind != .message else { return [] }
        let key = Array((event.ref ?? "").utf8)
        return records.indices.filter { index in
            let record = records[index]
            guard let earlier = record.event, earlier.kind != .message, !record.state.isTerminal,
                  record.audience == audience else { return false }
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
        // Draft 10 (spec 11 Roster, 8.1): a uid with a control character breaks the `u` rules. A caller
        // error checked before Seal, which stays unchanged (the 1 to 64 byte limit is Seal's own).
        if legacyCipher == nil, uid.utf8.contains(where: { $0 < 0x20 || $0 == 0x7F }) { return .invalid(.invalidBody) }
        guard !stopped, let me = sealingNodeNum else { return .notReady }
        // Draft 10 seals it with the own personal key (spec 16.2); without one the client has no
        // personal channel, which is what `notConfiguredForCrew` says.
        guard let cipher = legacyCipher ?? ownCipher else { return .gated(.notConfiguredForCrew) }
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
        // An event to all friends is written `friendEventAttempts` times and then `sent`, not retried
        // until a receipt (spec 11, Draft 10 "writes twice"): the runtime cap, which spares the air for
        // crew traffic, does not shorten it.
        if record.audience == .friends { return config.friendEventAttempts }
        return policy(DeliveryClass(record.payload)).maxAttempts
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
        scaled(config.retryDelayMs(afterAttempts: n, random: random()))
    }

    /// `friendEventSecondAttemptMs x J` (spec 11, Draft 10), `J` the retry schedule's jitter.
    private func scaledFriendEventDelayMs() -> Int64 {
        let jitter = 1 + config.jitterFraction * (2 * random() - 1)
        return scaled(Int64((Double(config.friendEventSecondAttemptMs) * jitter).rounded()))
    }

    private func scaled(_ base: Int64) -> Int64 {
        let factor = retryLimits.retryDelayFactor
        guard factor.isFinite, factor > 0, factor != 1 else { return base }
        let product = Double(base) * factor
        guard product < Double(DeliverySnapshot.maxStoredMs / 2) else { return base }
        return max(1, Int64(product.rounded()))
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

    /// `updates()` with the host's crew epoch current when each update was emitted (see `keysTag`).
    /// For `MeshClient`'s one pump per engine.
    func taggedUpdates() -> AsyncStream<(crewEpoch: Int, update: DeliveryUpdate)> {
        let id = nextSubscriberId
        nextSubscriberId += 1
        let (stream, continuation) = AsyncStream<(crewEpoch: Int, update: DeliveryUpdate)>.makeStream()
        taggedSubscribers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeSubscriber(id) }
        }
        return stream
    }

    /// The key that opened an inbound envelope: legacy mode has one anonymous key; Draft 10 names
    /// the role and `keyId` (the replay window's identity) and, for a personal key, its owner.
    private enum InboundKey {
        case legacy
        case crew(keyId: UInt32)
        case personal(owner: String, keyId: UInt32)
    }

    /// The reason string of `.dropped` when a packet is not attributed to a person (spec 16.3).
    static let unattributedReason = "unattributed"

    /// Feed every `ReceivedPacket` here; anything off the crew port is ignored. A stopped engine
    /// drops every packet silently: its crew is gone, so nothing is entered, queued or saved.
    ///
    /// Draft 10 (spec 16.4): the packet must carry a person's attribution (the session's binding rule,
    /// 16.3); the envelope is opened with that person's key or a crew key (steps 1 and 2); then the
    /// echo rule, then the keyed replay window, then the receipts. A packet that fails any step before
    /// the window never touches it. Legacy mode needs no attribution and has the one key.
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
        let key: InboundKey
        let attributedUid: String?
        if let legacyCipher {
            do {
                opened = try legacyCipher.open(packet.payload, fromNode: packet.from)
            } catch let error as EnvelopeError {
                emit(.dropped(fromNode: packet.from, reason: error.rawValue))
                return
            } catch {
                emit(.dropped(fromNode: packet.from, reason: EnvelopeError.malformed.rawValue))
                return
            }
            key = .legacy
            attributedUid = nil
        } else {
            // Only a packet the session attributed to a person is ever opened (spec 16.3, 15.4).
            guard case .person(let uid, _)? = packet.attribution else {
                emit(.dropped(fromNode: packet.from, reason: Self.unattributedReason))
                return
            }
            do {
                let result = try EnvelopeOpening.open(
                    packet.payload, fromNode: packet.from, sender: uid, keyring: keyring)
                opened = result.envelope
                switch result.role {
                case .crew: key = .crew(keyId: result.keyId)
                case .personal(let owner): key = .personal(owner: owner, keyId: result.keyId)
                }
            } catch let error as EnvelopeOpenError {
                emit(.dropped(fromNode: packet.from, reason: error.identifier))
                return
            } catch {
                emit(.dropped(fromNode: packet.from, reason: EnvelopeError.malformed.rawValue))
                return
            }
            attributedUid = uid
        }
        if let me = currentNodeNum, packet.from == me { return }

        // No await from here to the persist: the window check and its effects are atomic.
        let now = clock.nowMs()
        let verdict: ReplayVerdict
        switch key {
        case .legacy:
            verdict = replayWindow.check(
                fromNode: packet.from, msgId: opened.msgId, sentAtMs: opened.body.sentAtMs, nowMs: now)
        case .crew(let keyId):
            verdict = keyedWindow.check(
                key: ReplayKey(role: .crew, keyId: keyId), fromNode: packet.from, msgId: opened.msgId,
                sentAtMs: opened.body.sentAtMs, nowMs: now)
        case .personal(_, let keyId):
            verdict = keyedWindow.check(
                key: ReplayKey(role: .personal, keyId: keyId), fromNode: packet.from, msgId: opened.msgId,
                sentAtMs: opened.body.sentAtMs, nowMs: now)
        }
        var changed = false
        switch verdict {
        case .stale, .future:
            emit(.dropped(fromNode: packet.from, reason: verdict.rawValue))
            return
        case .duplicate:
            // The sender is retrying, so our earlier receipt was probably lost (texts and events alike).
            // An envelope of a personal key draws nothing, a duplicate included (spec 11, Draft 10).
            if case .personal = key { break }
            switch opened.body {
            case .text, .event:
                changed = queueReReceipt(from: packet.from, msgId: opened.msgId, now: now, crewKeyId: crewKeyId(of: key))
            case .receipts, .rosterAnnounce:
                break
            }
        case .accept:
            // The window entry must be durable, or a restart accepts this packet again.
            changed = true
            // Authenticated and new under a crew key: this node is in the crew and was on the air just now.
            // A personal-key envelope (a friend's event or announce) says nothing about crew membership.
            if case .personal = key {} else { emit(.memberHeard(node: packet.from, atMs: now)) }
            switch key {
            case .legacy, .crew:
                acceptCrewBody(
                    opened, from: packet, key: key, attributedUid: attributedUid, now: now)
            case .personal(let owner, _):
                acceptPersonalBody(opened, from: packet, owner: owner, attributedUid: attributedUid, now: now)
            }
        }
        if changed { await persist() }
        // Wakes the flush loop for a new pending receipt.
        flushSignal.signal()
    }

    /// The crew key id a pending receipt is filed under: the opening crew key, 0 in legacy mode.
    private func crewKeyId(of key: InboundKey) -> UInt32 {
        if case .crew(let keyId) = key { return keyId }
        return 0
    }

    /// An accepted envelope of the legacy key or a crew key: shown and receipted as before.
    private func acceptCrewBody(
        _ opened: OpenedEnvelope, from packet: ReceivedPacket, key: InboundKey, attributedUid: String?, now: Int64
    ) {
        let keyId = crewKeyId(of: key)
        let role: KeyRole? = { if case .crew = key { return .crew } else { return nil } }()
        switch opened.body {
        case .text(let body):
            emit(.record(.incomingText(IncomingText(
                fromNode: packet.from, msgId: opened.msgId, text: body.text,
                sentAtMs: body.sentAtMs,
                receivedAtMs: packet.receivedAtMs > 0 ? packet.receivedAtMs : now,
                hopsAway: packet.hopsAway, replyTo: body.replyTo, ownerUid: attributedUid, key: role,
                crewKeyId: role == nil ? nil : keyId))))
            queueReceipt(from: packet.from, msgId: opened.msgId, now: now, crewKeyId: keyId)
        case .receipts(let batch):
            emit(.receiptsReceived(
                fromNode: packet.from, packetId: packet.id, receipts: batch.receipts, reads: batch.reads))
            // Draft 10: a receipt counts only for a record sealed with the key that opened it (P28);
            // legacy mode has the one key and no audience to compare.
            let openedWith: UInt32? = { if case .crew(let id) = key { return id } else { return nil } }()
            _ = applyReceipts(batch, from: packet.from, now: now, crewKeyId: openedWith)
            if let openedWith, let attributedUid {
                suppressPendingReceipts(listedIn: batch, from: packet.from, owner: attributedUid, crewKeyId: openedWith)
            }
        case .rosterAnnounce(let announce):
            // Only the legacy key carries one here: a crew key may not (spec 16.2), and never opens one.
            if case .legacy = key { emit(.roster(fromNode: packet.from, announce)) }
        case .event(let body):
            // Receipted exactly like a text (spec 11); never given a read entry by the engine.
            emit(.record(.incomingEvent(IncomingEvent(
                fromNode: packet.from, msgId: opened.msgId, event: body, sentAtMs: body.sentAtMs,
                receivedAtMs: packet.receivedAtMs > 0 ? packet.receivedAtMs : now,
                hopsAway: packet.hopsAway, ownerUid: attributedUid, key: role,
                crewKeyId: role == nil ? nil : keyId))))
            recordInboundEventPair(Receipt(fromNode: packet.from, msgId: opened.msgId), crewKeyId: keyId)
            queueReceipt(from: packet.from, msgId: opened.msgId, now: now, crewKeyId: keyId)
        }
    }

    /// An accepted envelope of a person's personal key (spec 11, Draft 10): an event to all friends
    /// or a roster announce. It queues no receipt and no read entry, ever (P24).
    private func acceptPersonalBody(
        _ opened: OpenedEnvelope, from packet: ReceivedPacket, owner: String, attributedUid: String?, now: Int64
    ) {
        switch opened.body {
        case .event(let body):
            emit(.record(.incomingEvent(IncomingEvent(
                fromNode: packet.from, msgId: opened.msgId, event: body, sentAtMs: body.sentAtMs,
                receivedAtMs: packet.receivedAtMs > 0 ? packet.receivedAtMs : now,
                hopsAway: packet.hopsAway, ownerUid: attributedUid ?? owner, key: .personal(owner: owner)))))
            recordInboundPersonalEventPair(Receipt(fromNode: packet.from, msgId: opened.msgId))
        case .rosterAnnounce(let announce):
            // The registry, not the announce, decides whom the node belongs to (spec 16.3): a uid that
            // differs from the registry's, byte for byte, changes nothing. A valid one refreshes only the
            // shown name, and only when it is newer than the last one from that node.
            guard registry.isRegistered(packet.from, to: announce.uid) else { return }
            if let last = friendProfileAtMs[packet.from], announce.sentAtMs <= last { return }
            friendProfileAtMs[packet.from] = announce.sentAtMs
            emit(.friendProfile(
                owner: announce.uid, displayName: announce.displayName, nodeNum: packet.from,
                sentAtMs: announce.sentAtMs))
        case .text, .receipts:
            break // Unreachable: the audience check refuses them for a personal key (16.4 step 2).
        }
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
        if var snapshot {
            // A version 1 to 4 file belonged to one crew key (decision 4a): re-key it once. Legacy mode
            // keeps its Draft 9 window and records as they are.
            if legacyCipher == nil, snapshot.version < 5, let id = legacyCrewKeyId {
                snapshot = snapshot.migrated(legacyCrewKeyId: id)
            }
            records = snapshot.outbound
            pending = snapshot.pendingReceipts
            replayWindow = snapshot.replayWindow
            keyedWindow = snapshot.keyedReplayWindow
            readPairs = snapshot.readPairs.suffix(config.maxPendingReceipts).map { ReadPair(crewKeyId: nil, pair: $0) }
            // A friends event that was written for the last time before the restart never learned whether
            // the node took it (the watch is memory only): it gets that attempt again rather than a `sent`
            // nobody saw. An extra identical copy costs a little airtime and changes nothing for readers.
            let now = clock.nowMs()
            for index in records.indices where records[index].audience == .friends && !records[index].state.isTerminal
                && records[index].attempts >= config.friendEventAttempts {
                records[index].attempts = config.friendEventAttempts - 1
                records[index].nextAttemptAtMs = now
            }
        }
        // A crew that left while the app was closed: the file still names its key, the keyring no longer
        // holds it, so its records, pending receipts and window entries go now, as `updateKeys` does for
        // a crew that leaves while running. Legacy mode has one fixed key and keeps what it loads.
        if legacyCipher == nil {
            var named = Set(pending.map(\.crewKeyId))
            named.formUnion(keyedWindow.crewKeyIds)
            for case .crew(let id) in records.map(\.audience) { named.insert(id) }
            purgeOnLoad.formUnion(named.subtracting(keyring.crewKeys.map(\.keyId)))
        }
        // Crews that left before this load (`updateKeys`): their data goes now.
        if !purgeOnLoad.isEmpty {
            let gone = purgeOnLoad
            purgeOnLoad = []
            _ = purgeCrews(gone)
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
        // Draft 10 mode saves the Draft 9 window empty: the keyed one replaces it (a migration already
        // re-keyed its entries), and keeping both would store every entry twice.
        // The legacy engine keeps writing version 4: its records and receipts carry the placeholder key id 0,
        // so a version 5 file from it would never be migrated and a Draft 10 engine would purge it as a
        // departed crew. Version 4 is migrated on the first Draft 10 load (decision 4a).
        let snapshot = DeliverySnapshot(
            version: legacyCipher == nil ? DeliverySnapshot.currentVersion : DeliverySnapshot.legacyEngineVersion,
            outbound: records, pendingReceipts: pending,
            replayWindow: legacyCipher == nil ? ReplayWindow() : replayWindow,
            readPairs: readPairs.map(\.pair), keyedReplayWindow: keyedWindow)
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
        for continuation in taggedSubscribers.values { continuation.yield((keysTag, update)) }
    }

    private func removeSubscriber(_ id: Int) {
        subscribers[id] = nil
        taggedSubscribers[id] = nil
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
        guard let index = records.firstIndex(where: { $0.msgId == msgId }) else { return }
        // A `sent` event stands, but a late refusal still refunds its attempt (spec 11, Draft 10).
        if records[index].state.isTerminal {
            guard records[index].state == .sent, case .rejectedByNode = outcome else { return }
        }
        let now = clock.nowMs()
        let isLatest = packetsByMsg[msgId]?.last == packetId
        var record = records[index]
        switch outcome {
        case .handedToNode, .heardOnMesh:
            let target: DeliveryState = outcome == .handedToNode ? .handedToNode : .heardOnMesh
            let raised = raise(&record, to: target, now: now)
            // The last counted attempt of an event to all friends was taken by the node: `sent`.
            let completes = sentWatches[msgId]?.packetId == packetId
                && record.attempts >= maxAttempts(for: record) && record.audience == .friends
            if sentWatches[msgId]?.packetId == packetId { sentWatches[msgId] = nil }
            guard raised || completes else { return }
            if completes { markSent(&record, now: now) }
        case .rejectedByNode:
            // The node did not take it: it never went out, so the attempt is refunded,
            // even when it answers an older attempt (refusals can come late).
            // Unmapped so a repeated refusal for the same packet is not counted twice.
            guard packetToMsg.removeValue(forKey: packetId) != nil else { return }
            if sentWatches[msgId]?.packetId == packetId { sentWatches[msgId] = nil }
            record.attempts = max(0, record.attempts - 1)
            record.rejectCount += 1
            let finished = record.state == .sent
            if record.rejectCount >= config.maxRejects {
                // A `sent` event stands: only its extra attempt stops.
                if finished { record.nextAttemptAtMs = nil } else { fail(&record, .rejectedByNode) }
            } else if isLatest || finished || (record.audience == .friends && record.nextAttemptAtMs == nil) {
                // A friends event that wrote its last attempt has no retry timer standing.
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
            if sentWatches[msgId]?.packetId == packetId {
                // The last copy of an event to all friends: without its `QueueStatus` it may not have gone
                // out, so it is not `sent`; the attempt is refunded and written again with the link.
                sentWatches[msgId] = nil
                record.attempts = max(0, record.attempts - 1)
                record.nextAttemptAtMs = now
                sendBlockedUntilMs = max(sendBlockedUntilMs, now + config.sendErrorRetryDelayMs)
                break
            }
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

    /// An event to all friends is finished once its last counted attempt is on air: `sent` says no
    /// more (spec 11, Draft 10). It is not `heardOnMesh`, so `heardAtMs` stays as it is.
    private func markSent(_ record: inout OutboundMessage, now: Int64) {
        record.state = .sent
        record.failure = nil
        record.nextAttemptAtMs = nil
        if record.handedAtMs == nil { record.handedAtMs = now }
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

    /// `crewKeyId` is the crew key that opened the envelope (nil in legacy mode): only a record sealed
    /// for that crew counts (spec 11, "Receipts per crew"), and a friends event never does.
    private func applyReceipts(_ batch: ReceiptBatch, from node: UInt32, now: Int64, crewKeyId: UInt32?) -> Bool {
        guard let me = currentNodeNum else { return false }
        var changed = false
        // A pair in both lists counts as read; processing both kinds as a set gives that.
        let entries = batch.receipts.map { (receipt: $0, read: false) } + batch.reads.map { (receipt: $0, read: true) }
        for (receipt, isRead) in entries where receipt.fromNode == me {
            guard let index = records.firstIndex(where: {
                $0.msgId == receipt.msgId && (crewKeyId == nil || $0.audience == .crew(keyId: crewKeyId!))
            }) else { continue }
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

    /// A `sent` event normally has nothing left to write; only a late refusal of one of its copies
    /// gives it one more attempt (`apply`), so it is due like an unfinished record then.
    private func mayWrite(_ record: OutboundMessage) -> Bool {
        !record.state.isTerminal || record.state == .sent
    }

    private func isDue(_ record: OutboundMessage, now: Int64) -> Bool {
        mayWrite(record) && !isExpired(record, now: now) && record.attempts < maxAttempts(for: record)
            && (record.nextAttemptAtMs ?? Int64.max) <= now && !unsavedMsgIds.contains(record.msgId)
            && canSeal(record)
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
            } else if record.audience != .friends, record.attempts >= maxAttempts(for: record),
                      let due = record.nextAttemptAtMs, due <= now {
                // An event to all friends has no verdict: it is `sent`, or it expires.
                fail(&record, .noReceipt)
            } else {
                continue
            }
            commit(record, at: index, now: now)
            changed = true
        }
        // An event to all friends whose last copy got no `QueueStatus` within 5 s is `sent` (after expiry,
        // which wins at the same instant).
        for (msgId, watch) in sentWatches where watch.deadlineMs <= now {
            sentWatches[msgId] = nil
            guard let index = records.firstIndex(where: { $0.msgId == msgId }),
                  !records[index].state.isTerminal, records[index].attempts >= maxAttempts(for: records[index])
            else { continue }
            var record = records[index]
            markSent(&record, now: now)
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
        // The key of the record's audience is gone (its crew left, or the own key was replaced): the
        // record sits until it expires, and the loop looks again after the usual 5 s.
        guard let cipher = sealingCipher(for: record.audience) else {
            sendBlockedUntilMs = max(sendBlockedUntilMs, now + config.sendErrorRetryDelayMs)
            return false
        }
        let payload: Data
        do {
            // Spec 16.2: the sender never seals a body its key's role may not carry (send() already refused it).
            if legacyCipher == nil {
                let role: KeyRole.Kind = record.audience == .friends ? .personal : .crew
                try Audience.checkBeforeSeal(role, body: Self.body(of: record))
            }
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
        if record.audience == .friends {
            // The next copy `30 s x J` later; after the last one nothing is due: `sent` ends it.
            record.nextAttemptAtMs = record.attempts < maxAttempts(for: record) ? now + scaledFriendEventDelayMs() : nil
        } else {
            record.nextAttemptAtMs = now + scaledRetryDelayMs(afterAttempts: record.attempts)
        }
        commit(record, at: index, now: now)
        // `sealedFromNode` must be on disk before the nonce goes out: otherwise a restart
        // under another node number would reuse the nonce with a different AAD.
        guard await persist() else {
            refund(msgId: msgId)
            sendBlockedUntilMs = max(sendBlockedUntilMs, clock.nowMs() + config.sendErrorRetryDelayMs)
            return false
        }

        // State may have moved while persisting (expired included: after expiry nothing is written).
        guard let current = records.first(where: { $0.msgId == msgId }), mayWrite(current),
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
            // Before the early results are applied: one of them may be this copy's `QueueStatus`.
            if let written = records.first(where: { $0.msgId == msgId }), written.audience == .friends,
               written.attempts >= maxAttempts(for: written) {
                sentWatches[msgId] = SentWatch(
                    packetId: packetId, deadlineMs: clock.nowMs() + Self.flowControlWaitMs)
            }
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
              mayWrite(records[index]) else { return }
        var record = records[index]
        record.attempts = max(0, record.attempts - 1)
        record.nextAttemptAtMs = clock.nowMs()
        commit(record, at: index, now: clock.nowMs())
    }

    private func nextAttemptDeadline() -> Int64? {
        var best: Int64?
        func consider(_ t: Int64) { best = min(best ?? t, t) }
        let isReady = sealingNodeNum != nil
        for watch in sentWatches.values { consider(watch.deadlineMs) }
        for record in records {
            if record.state.isTerminal {
                consider(record.updatedAtMs + config.terminalRetentionMs)
                // A `sent` event with a refused copy to write again.
                if record.state == .sent, isReady, canSeal(record), record.attempts < maxAttempts(for: record),
                   let due = record.nextAttemptAtMs {
                    consider(max(due, sendBlockedUntilMs))
                }
                continue
            }
            consider(record.sentAtMs + maxAgeMs(for: record))
            // `send` signals the loop once the first save is in: no busy wait meanwhile.
            guard let due = record.nextAttemptAtMs, !unsavedMsgIds.contains(record.msgId) else { continue }
            if record.attempts >= maxAttempts(for: record) {
                // The final wait for a receipt runs on its absolute deadline, link or not.
                consider(due)
            } else if isReady, canSeal(record) {
                // A record without its key waits for `updateKeys`, which wakes the loop.
                consider(max(due, sendBlockedUntilMs))
            }
        }
        return best
    }

    // MARK: Receipt flush loop

    /// A text arrived (or its copy did): one pending receipt per pair, whose arrival restarts the debounce.
    /// `crewKeyId` is the crew key that opened it (0 in legacy mode): its receipt is sealed with that key.
    private func queueReceipt(from node: UInt32, msgId: UInt64, now: Int64, crewKeyId: UInt32) {
        if let index = pending.firstIndex(where: {
            $0.fromNode == node && $0.msgId == msgId && $0.crewKeyId == crewKeyId
        }) {
            pending[index].lastArrivedAtMs = now
            return
        }
        appendPending(PendingReceipt(fromNode: node, msgId: msgId, firstArrivedAtMs: now, crewKeyId: crewKeyId))
    }

    private func appendPending(_ entry: PendingReceipt) {
        pending.append(entry)
        if pending.count > config.maxPendingReceipts {
            pending.removeFirst(pending.count - config.maxPendingReceipts)
        }
    }

    /// A pair under one crew key: the key is part of the identity (spec 9 Draft 10), so the same
    /// `(fromNode, msgId)` under two keys is two texts. `crewKeyId` is 0 in legacy mode.
    private struct KeyedPair: Hashable {
        var crewKeyId: UInt32
        var node: UInt32
        var msgId: UInt64

        init(crewKeyId: UInt32, node: UInt32, msgId: UInt64) {
            self.crewKeyId = crewKeyId
            self.node = node
            self.msgId = msgId
        }
    }

    /// A pair a read entry was sent for. `crewKeyId` nil: loaded from a file, which stores the pair
    /// alone, so it matches under every key.
    private struct ReadPair {
        var crewKeyId: UInt32?
        var pair: Receipt
    }

    /// `crewKeyId` nil asks about any key (the caller does not know the text's crew).
    private func hasSentRead(_ pair: Receipt, crewKeyId: UInt32?) -> Bool {
        readPairs.contains { $0.pair == pair && ($0.crewKeyId == nil || crewKeyId == nil || $0.crewKeyId == crewKeyId) }
    }

    private func isInboundEvent(_ pair: Receipt, crewKeyId: UInt32?) -> Bool {
        // A friends event has no crew: refused whichever crew key the caller names.
        if inboundPersonalEventPairs.contains(pair) { return true }
        return inboundEventPairs.contains {
            $0.node == pair.fromNode && $0.msgId == pair.msgId && (crewKeyId == nil || $0.crewKeyId == crewKeyId)
        }
    }

    private func recordInboundEventPair(_ pair: Receipt, crewKeyId: UInt32) {
        guard !isInboundEvent(pair, crewKeyId: crewKeyId) else { return }
        inboundEventPairs.append(KeyedPair(crewKeyId: crewKeyId, node: pair.fromNode, msgId: pair.msgId))
        if inboundEventPairs.count > Self.maxInboundEventPairs {
            inboundEventPairs.removeFirst(inboundEventPairs.count - Self.maxInboundEventPairs)
        }
    }

    private func recordInboundPersonalEventPair(_ pair: Receipt) {
        guard !inboundPersonalEventPairs.contains(pair) else { return }
        inboundPersonalEventPairs.append(pair)
        if inboundPersonalEventPairs.count > Self.maxInboundEventPairs {
            inboundPersonalEventPairs.removeFirst(inboundPersonalEventPairs.count - Self.maxInboundEventPairs)
        }
    }

    private func recordReadPair(_ pair: Receipt, crewKeyId: UInt32?) {
        guard !hasSentRead(pair, crewKeyId: crewKeyId) else { return }
        readPairs.append(ReadPair(crewKeyId: crewKeyId, pair: pair))
        if readPairs.count > config.maxPendingReceipts {
            readPairs.removeFirst(readPairs.count - config.maxPendingReceipts)
        }
    }

    /// Whether `entry` is part of the receipts envelope that is sealed and being written.
    private func isInFlight(_ entry: PendingReceipt) -> Bool {
        inFlightReceipts.contains { $0.pair == entry.pair && $0.read == entry.read && $0.crewKeyId == entry.crewKeyId }
    }

    /// The pending entries of one crew key.
    private func pendingEntries(of keyId: UInt32) -> [PendingReceipt] {
        pending.filter { $0.crewKeyId == keyId }
    }

    /// The crew keys with something pending, in the order of their oldest entry.
    private var pendingKeyIds: [UInt32] {
        var seen: [UInt32] = []
        for entry in pending where !seen.contains(entry.crewKeyId) { seen.append(entry.crewKeyId) }
        return seen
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

    /// Receipt suppression (spec 11, Draft 10; SHOULD): `knows(holderUid, ofUid)` says whether the host
    /// knows that the person `holderUid` holds the personal key of `ofUid`. With it, the first receipt
    /// for a pair still pending is dropped when another member's `Receipts` envelope under the same crew
    /// key already lists the pair, but only if the pair's sender can read that member (a receipt the
    /// sender cannot attribute is never counted). Nil, the default: never suppress.
    public func setReceiptSuppression(_ knows: (@Sendable (_ holderUid: String, _ ofUid: String) -> Bool)?) {
        receiptSuppression = knows
    }

    /// An accepted `Receipts` envelope under crew key `crewKeyId` from `node` (owned by `owner`) lists
    /// pairs: drop our pending FIRST receipt for each, if the host knows the pair's sender holds the
    /// personal key of `owner`. Never: a re-receipt, a pending first receipt a duplicate already matched,
    /// an entry being written, one with a read joined, a read-only entry (reads are never suppressed), a
    /// pair whose sender is the envelope's own node or ours. No await: `handleInbound` saves after.
    private func suppressPendingReceipts(
        listedIn batch: ReceiptBatch, from node: UInt32, owner: String, crewKeyId: UInt32
    ) {
        guard let knows = receiptSuppression, node != currentNodeNum else { return }
        for pair in batch.receipts + batch.reads where pair.fromNode != node && pair.fromNode != currentNodeNum {
            guard let index = pending.firstIndex(where: {
                      $0.pair == pair && $0.crewKeyId == crewKeyId && !$0.read && !isInFlight($0)
                  }), !pending[index].reReceipt,
                  let holder = registry.owner(of: pair.fromNode),
                  knows(holder, owner) else { continue }
            pending.remove(at: index)
        }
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
    public func markRead(
        fromNode: UInt32, msgId: UInt64, receivedAtMs: Int64, now: Int64, crewKeyId: UInt32? = nil
    ) async -> Bool {
        await markReadOutcome(
            fromNode: fromNode, msgId: msgId, receivedAtMs: receivedAtMs, now: now, crewKeyId: crewKeyId
        ) != .notRecorded
    }

    /// The crew key id of the only crew key held (0 in legacy mode and with none): where a read entry
    /// goes when the caller does not name the crew of the text.
    private var soleCrewKeyId: UInt32 { keyring.crewKeys.count == 1 ? keyring.crewKeys[0].keyId : 0 }

    /// `markRead` with the detail of what happened. At most one read entry goes out per
    /// `(fromNode, msgId)`, and none for a text received over `receiptMaxAgeMs` ago (those are only
    /// remembered). A still-pending delivery receipt for the pair gains the read, so the pair goes
    /// out in both lists of one envelope (no new packet, no new arrival); otherwise a new reads-only
    /// entry is queued and counts as an arrival. An entry in the envelope being written is left
    /// alone and a new reads-only entry is queued beside it.
    ///
    /// `crewKeyId` names the crew the text came in (the host knows it: `IncomingText` carries only the
    /// role); without it the read follows
    /// the pair's pending entry, else the only crew key held.
    public func markReadOutcome(
        fromNode: UInt32, msgId: UInt64, receivedAtMs: Int64, now: Int64, crewKeyId: UInt32? = nil
    ) async -> ReadMarkOutcome {
        guard !stopped, await ensureLoaded() else { return .notRecorded }
        guard !stopped else { return .notRecorded }
        // No await from here to the persist: the checks and the queueing are atomic.
        guard sendsReads else { return .notSent }
        let pair = Receipt(fromNode: fromNode, msgId: msgId)
        // The crew of the text: named by the caller, else the one of its pending entry. Nil: unknown,
        // and the checks below match under any key.
        let known = crewKeyId ?? pending.first(where: { $0.pair == pair })?.crewKeyId
        // There is nothing to read in an event (spec 11): nothing is queued or remembered.
        if isInboundEvent(pair, crewKeyId: known) { return .notSent }
        if hasSentRead(pair, crewKeyId: known) { return .notSent }
        if pending.contains(where: { $0.pair == pair && $0.read && (known == nil || $0.crewKeyId == known) }) {
            return .notSent
        }
        if now - receivedAtMs > config.receiptMaxAgeMs {
            recordReadPair(pair, crewKeyId: known)
            await persist()
            return .notSent
        }
        if let index = pending.firstIndex(where: {
            $0.pair == pair && !$0.read && !isInFlight($0) && (known == nil || $0.crewKeyId == known)
        }) {
            pending[index].read = true
            pending[index].withReceipt = true
        } else {
            appendPending(PendingReceipt(
                fromNode: fromNode, msgId: msgId, firstArrivedAtMs: now, read: true,
                crewKeyId: known ?? soleCrewKeyId))
        }
        await persist()
        flushSignal.signal()
        return .queued
    }

    /// A duplicate text earns a receipt again, at most once per pair per
    /// `reReceiptIntervalMs` (the first copy's receipt does not count). Returns
    /// whether a receipt was queued; anything else is absorbed.
    private func queueReReceipt(from node: UInt32, msgId: UInt64, now: Int64, crewKeyId: UInt32) -> Bool {
        let pair = Receipt(fromNode: node, msgId: msgId)
        let keyed = KeyedPair(crewKeyId: crewKeyId, node: node, msgId: msgId)
        // Already owed: the pending entry answers this copy too (it only restarts the debounce). A
        // duplicate has matched it, so suppression leaves it alone (spec 11, Draft 10).
        if let index = pending.firstIndex(where: { $0.pair == pair && $0.crewKeyId == crewKeyId && $0.carriesReceipt }) {
            pending[index].lastArrivedAtMs = now
            pending[index].reReceipt = true
            return true
        }
        // A read waits alone (its receipt went out earlier): the receipt joins it (spec 11, Re-receipt).
        if sendsReads, let index = pending.firstIndex(where: {
            $0.pair == pair && $0.crewKeyId == crewKeyId && $0.read && !isInFlight($0)
        }) {
            pending[index].withReceipt = true
            pending[index].lastArrivedAtMs = now
            pending[index].reReceipt = true
            return true
        }
        let interval = config.reReceiptIntervalMs
        // A clock that went backwards drops the entry too: one extra receipt beats keeping it forever.
        reReceiptQueuedAtMs = reReceiptQueuedAtMs.filter { now >= $0.value && now - $0.value < interval }
        guard reReceiptQueuedAtMs[keyed] == nil else { return false }
        reReceiptQueuedAtMs[keyed] = now
        // A text the user has read gets its re-receipt in both lists (spec 11), unless reads are off.
        // An event never does: a receiver MUST NOT send a read entry for one.
        let read = sendsReads && !isInboundEvent(pair, crewKeyId: crewKeyId)
            && (hasSentRead(pair, crewKeyId: crewKeyId)
                || pending.contains { $0.pair == pair && $0.crewKeyId == crewKeyId && $0.read })
        // A re-receipt is never suppressed: the duplicate shows the earlier receipts did not reach the sender.
        appendPending(PendingReceipt(
            fromNode: node, msgId: msgId, firstArrivedAtMs: now, read: read, withReceipt: read, crewKeyId: crewKeyId,
            reReceipt: true))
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
                for entry in aged where entry.read { recordReadPair(entry.pair, crewKeyId: entry.crewKeyId) }
                pending.removeAll { isAged($0, now: now) }
                changed = true
            }
            if changed { await persist() }
            pruneWrittenReceipts(now: clock.nowMs())
            pruneBatchState()

            // Spec 11 hold-off, per crew key: no receipts envelope of that key until it ends (its repeats
            // wait too). Once over, what was pending at its end has gone (or never was); later arrivals
            // use their timers.
            for keyId in flushAllAfterHoldOff where clock.nowMs() >= holdOffEnd(keyId) && !flushAllIsDue(keyId) {
                flushAllAfterHoldOff.remove(keyId)
            }
            // No own personal key: the gate refuses every write, and 13.5 says not to retry until the key
            // arrives (`updateKeys` wakes this loop). The entries stay owed and still age out above.
            guard canSealReceipts else { break }
            if let keyId = pendingKeyIds.first(where: { clock.nowMs() >= holdOffEnd($0) && flushIsDue(keyId: $0, now: clock.nowMs()) }) {
                guard let me = sealingNodeNum, clock.nowMs() >= receiptBlockedUntilMs else { break }
                if await flushChunk(myNode: me, keyId: keyId) { continue }
                // A refusal during that write started a hold-off (and cancelled it): its end still
                // flushes everything of that key.
                guard clock.nowMs() >= holdOffEnd(keyId) else { break }
                // The rest follows the usual timers (they are due by now) once the link allows.
                flushAllAfterHoldOff.remove(keyId)
                break
            }
            guard let due = repeats.first(where: { clock.nowMs() >= holdOffEnd($0.entries.first?.crewKeyId ?? 0) }),
                  due.dueAtMs <= clock.nowMs(), clock.nowMs() >= receiptBlockedUntilMs else { break }
            repeats.removeAll { $0.seq == due.seq }
            await sendRepeat(due)
        }
        return nextFlushDeadline()
    }

    /// Receipts go out under a crew key but pass the personal send gate, which needs the own key
    /// (spec 13.5, Draft 10); the legacy engine has its one key.
    private var canSealReceipts: Bool { legacyCipher != nil || ownCipher != nil }

    /// When the hold-off of `keyId` ends (0: none).
    private func holdOffEnd(_ keyId: UInt32) -> Int64 { receiptHoldOffUntilMs[keyId] ?? 0 }

    /// Forgets the batch timers and the suppression marks of what is no longer pending.
    private func pruneBatchState() {
        let live = Set(pending.map(\.crewKeyId))
        batchJitterMs = batchJitterMs.filter { live.contains($0.key) }
        batchQuietMs = batchQuietMs.filter { live.contains($0.key) }
    }

    /// Spec 11: dropped once `receiptMaxAgeMs` has passed since it was queued, inclusive.
    private func isAged(_ entry: PendingReceipt, now: Int64) -> Bool {
        now - entry.firstArrivedAtMs >= config.receiptMaxAgeMs
    }

    /// Everything pending at the end of a key's hold-off, or the key's batch (jittered) quiet delay.
    private func flushIsDue(keyId: UInt32, now: Int64) -> Bool {
        if flushAllIsDue(keyId) { return true }
        guard let due = flushDueAt(keyId: keyId) else { return false }
        return now >= due
    }

    /// A refusal's hold-off flushes everything of its key at its end (spec 11): something pending now was
    /// already pending then (restored, or queued during it). An entry that arrived after the end
    /// follows its own timers. Only meaningful once the hold-off is over.
    private func flushAllIsDue(_ keyId: UInt32) -> Bool {
        flushAllAfterHoldOff.contains(keyId)
            && pending.contains { $0.crewKeyId == keyId && $0.lastArrivedAtMs <= holdOffEnd(keyId) }
    }

    /// Quiet delay after the last arrival, capped by the max delay after the first, plus the batch's
    /// jitter (both bounds move by it, so it is never earlier than without the knob). Of one crew key.
    private func flushDueAt(keyId: UInt32) -> Int64? {
        let entries = pendingEntries(of: keyId)
        guard let first = entries.map(\.firstArrivedAtMs).min(),
              let last = entries.map(\.lastArrivedAtMs).max() else { return nil }
        return min(last + quietDelay(keyId: keyId), first + config.receiptMaxDelayMs) + batchJitter(keyId: keyId)
    }

    /// The quiet delay of the key's batch: `receiptDebounceMs` in legacy mode; in Draft 10 mode drawn
    /// uniformly from `receiptQuietMinMs...receiptQuietMaxMs` once per batch, so that receivers do not
    /// flush together (spec 11, Draft 10), and kept until the key's queue empties.
    private func quietDelay(keyId: UInt32) -> Int64 {
        guard legacyCipher == nil else { return config.receiptDebounceMs }
        if let drawn = batchQuietMs[keyId] { return drawn }
        let low = config.receiptQuietMinMs
        let high = max(low, config.receiptQuietMaxMs)
        let span = Double(high - low + 1)
        let quiet = min(high, max(low, low + Int64((span * random()).rounded(.down))))
        batchQuietMs[keyId] = quiet
        return quiet
    }

    /// 0...`receiptJitterMs`, drawn once per batch of the key (redrawn after its queue empties).
    private func batchJitter(keyId: UInt32) -> Int64 {
        guard config.receiptJitterMs > 0 else { return 0 }
        if let jitter = batchJitterMs[keyId] { return jitter }
        let drawn = Int64((Double(config.receiptJitterMs) * random()).rounded(.down))
        let jitter = min(max(0, drawn), config.receiptJitterMs)
        batchJitterMs[keyId] = jitter
        return jitter
    }

    /// The oldest pending entries of `keyId` up to 10, counting both lists; the entries of one pair (a
    /// restored receipt and a read queued beside it) always go together (spec 11). One envelope is
    /// sealed with one crew key, so it lists only that key's pairs (spec 11, Draft 10 "Receipts per crew").
    private func nextChunk(keyId: UInt32) -> [PendingReceipt] {
        var chunk: [PendingReceipt] = []
        var taken = Set<Int>()
        var entries = 0
        for index in pending.indices where !taken.contains(index) && pending[index].crewKeyId == keyId {
            let pair = pending[index].pair
            let group = pending.indices[index...].filter {
                !taken.contains($0) && pending[$0].pair == pair && pending[$0].crewKeyId == keyId
            }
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
    private func flushChunk(myNode: UInt32, keyId: UInt32) async -> Bool {
        // Ask before sealing: while the gate refuses, the entries stay and nothing is sealed.
        if await sendIsGated() {
            receiptBlockedUntilMs = clock.nowMs() + config.sendErrorRetryDelayMs
            return false
        }
        guard case .ready(let nodeAfterQuery) = senderState, nodeAfterQuery == myNode else { return false }
        // A refusal handled while the gate was asked started a hold-off (spec 11): nothing is
        // sealed or written, and no 5 s block; its end flushes everything. No await from here to
        // the send handle below, so a later refusal finds it to cancel.
        guard clock.nowMs() >= holdOffEnd(keyId) else { return false }
        // Reads may have been turned off while the gate was asked: no await up to the seal below.
        applyReadSwitch()
        let chunk = nextChunk(keyId: keyId)
        guard myNode != 0 else { return false }
        // Only if the switch just emptied the queue: the pass looks again.
        guard !chunk.isEmpty else { return pendingEntries(of: keyId).isEmpty }
        let batch = ReceiptBatch(
            sentAtMs: clock.nowMs(),
            receipts: chunk.filter(\.carriesReceipt).map(\.pair),
            reads: chunk.filter(\.read).map(\.pair))
        // Its crew key is gone (`updateKeys` purges these, so this is a race): nobody can read it.
        guard let cipher = crewCipher(keyId: keyId) else {
            removePending(chunk)
            await persist()
            return true
        }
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
            for sent in chunk where sent.read { recordReadPair(sent.pair, crewKeyId: sent.crewKeyId) }
            removePending(chunk)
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
            if let index = pending.firstIndex(where: {
                $0.pair == sent.pair && $0.read == sent.read && $0.crewKeyId == sent.crewKeyId
            }) {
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
        var crewKeyId: UInt32
        var node: UInt32
        var msgId: UInt64
        var read: Bool
    }

    /// Notes a write of `entries` and returns its sequence number.
    private func recordCarried(_ entries: [PendingReceipt]) -> Int {
        let seq = receiptWriteSeq
        receiptWriteSeq += 1
        for entry in entries {
            if entry.carriesReceipt { lastCarriedSeq[CarriedKey(crewKeyId: entry.crewKeyId, node: entry.fromNode, msgId: entry.msgId, read: false)] = seq }
            if entry.read { lastCarriedSeq[CarriedKey(crewKeyId: entry.crewKeyId, node: entry.fromNode, msgId: entry.msgId, read: true)] = seq }
        }
        return seq
    }

    private func carriedAfter(_ seq: Int, _ entry: PendingReceipt, read: Bool) -> Bool {
        (lastCarriedSeq[CarriedKey(crewKeyId: entry.crewKeyId, node: entry.fromNode, msgId: entry.msgId, read: read)] ?? -1) > seq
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
                && !pending.contains { $0.pair == entry.pair && $0.crewKeyId == entry.crewKeyId && $0.carriesReceipt }
            let read = entry.read && sendsReads && !carriedAfter(refused.seq, entry, read: true)
                && !pending.contains { $0.pair == entry.pair && $0.crewKeyId == entry.crewKeyId && $0.read }
            guard receipt || read else { continue }
            insertByAge(PendingReceipt(
                fromNode: entry.fromNode, msgId: entry.msgId, firstArrivedAtMs: entry.firstArrivedAtMs,
                lastArrivedAtMs: entry.lastArrivedAtMs, read: read, withReceipt: read && receipt,
                crewKeyId: entry.crewKeyId, reReceipt: entry.reReceipt))
            if receipt { receipts += 1 }
            if read { reads += 1 }
        }
        // Its entries are pending again, so they get their own repeat when they go out.
        repeats.removeAll { $0.seq == refused.seq }
        // Per crew key: the refused envelope's key waits, another crew's batches do not (spec 11, Draft 10).
        let refusedKeyId = refused.entries.first?.crewKeyId ?? 0
        receiptHoldOffUntilMs[refusedKeyId] = max(
            holdOffEnd(refusedKeyId), now + config.rejectedDelayMs(random: random()))
        flushAllAfterHoldOff.insert(refusedKeyId)
        // A chunk of this key still waiting inside `sender.send` must not be written inside the hold-off.
        if inFlightReceipts.first.map({ $0.crewKeyId == refusedKeyId }) ?? true { inFlightReceiptSend?.cancel() }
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
                lastArrivedAtMs: $0.lastArrivedAtMs, crewKeyId: $0.crewKeyId)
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
        guard let first = entries.first, let cipher = crewCipher(keyId: first.crewKeyId) else { return }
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

    private func nextFlushDeadline() -> Int64? {
        var best: Int64?
        func consider(_ t: Int64) { best = min(best ?? t, t) }
        let ready = sealingNodeNum != nil && canSealReceipts
        for keyId in pendingKeyIds {
            if let due = flushAllIsDue(keyId) ? holdOffEnd(keyId) : flushDueAt(keyId: keyId) {
                if ready { consider(max(due, receiptBlockedUntilMs, holdOffEnd(keyId))) }
            }
        }
        if let first = pending.map(\.firstArrivedAtMs).min() { consider(first + config.receiptMaxAgeMs) }
        // Repeats wait behind a due flush that is blocked, so they share its block.
        if ready {
            for due in repeats {
                consider(max(due.dueAtMs, holdOffEnd(due.entries.first?.crewKeyId ?? 0), receiptBlockedUntilMs))
            }
        }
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

extension KeyedReplayWindow {
    /// The crew key ids that have entries, read the same way as `removingEntries(of:)`.
    var crewKeyIds: Set<UInt32> {
        guard count > 0,
              let data = try? JSONEncoder().encode(self),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let entries = object["entries"] as? [[String: Any]] else { return [] }
        return Set(entries.compactMap { entry in
            entry["role"] as? String == KeyRole.Kind.crew.rawValue ? (entry["keyId"] as? NSNumber)?.uint32Value : nil
        })
    }

    /// The window without the entries of `key` (a crew that was left). `KeyedReplayWindow` keeps its
    /// entries private, so this goes through its stable, validated JSON shape; a window that cannot be
    /// re-read comes back empty (spec 9: never trust a stored window).
    func removingEntries(of key: ReplayKey) -> KeyedReplayWindow {
        guard count > 0,
              let data = try? JSONEncoder().encode(self),
              var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let entries = object["entries"] as? [[String: Any]] else { return self }
        object["entries"] = entries.filter {
            !($0["role"] as? String == key.role.rawValue && ($0["keyId"] as? NSNumber)?.uint32Value == key.keyId)
        }
        guard let rewritten = try? JSONSerialization.data(withJSONObject: object),
              let window = try? JSONDecoder().decode(KeyedReplayWindow.self, from: rewritten) else {
            return KeyedReplayWindow(capacity: capacity)
        }
        return window
    }
}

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
