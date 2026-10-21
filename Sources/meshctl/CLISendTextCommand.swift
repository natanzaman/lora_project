import Foundation
import MeshKit

enum CLISendTextCommand {
    /// How long the node gets to say it accepted the packet (its queue answer is fast).
    static let handoffWaitSeconds = 10.0
    /// Meshtastic `PortNum.TEXT_MESSAGE_APP`.
    static let textMessagePort = 1

    static func run(_ options: SendTextOptions, transport: MeshTransport, env: CLIEnvironment) async -> Int32 {
        // Before anything is connected or sent: a bad text or an unwritable log path ends the run here.
        if let problem = validationError(options, nowMs: env.clock.nowMs()) {
            env.out.err("error: \(problem)")
            return 2
        }
        var packetLog: CLIPacketLog?
        if let path = options.logPackets {
            let out = env.out
            switch CLIPacketLog.open(path: path, warn: { out.err($0) }) {
            case .failure(let failure):
                env.out.err("error: \(failure.message)")
                return 1
            case .success(let log):
                packetLog = log
            }
        }
        let status: Int32
        if let invite = options.crew {
            status = await runCrew(options, invite: invite, transport: transport, env: env, packetLog: packetLog)
        } else {
            status = await runPlain(options, transport: transport, env: env, packetLog: packetLog)
        }
        // After the session stopped: the packets it had handed over are written before the file closes.
        await packetLog?.finish()
        return status
    }

    /// `--log-packets`: logs what the node hands over from now until `run` finishes the log.
    private static func startPacketLog(_ log: CLIPacketLog?, session: Session) async {
        guard let log else { return }
        log.attach(await session.receivedPackets())
    }

    /// Spec 13.5: what the send gate says when the node is not this crew's.
    static let notConfiguredForCrewMessage =
        "the node is not configured for this crew (channel 0 is not the crew channel); nothing was sent. "
        + "Run configure-node first"

    /// The state `sent` (Draft 10, an event to all friends): on air, but nobody receipts it.
    static let sentNotDeliveredMessage =
        "it was sent, but a message to all friends draws no receipt, so it is not confirmed delivered"

    /// A message for a text that can never be sent (usage error), nil when it is fine.
    /// Checked before any port is looked at. A text of 220 to 233 bytes to one node is
    /// left to `Session.send`: it fits only when that node is our own (spec 6.3).
    static func validationError(_ o: SendTextOptions, nowMs: Int64) -> String? {
        let size = o.text.utf8.count
        if o.text.range(of: "festymesh://", options: .caseInsensitive) != nil {
            return "the text contains a crew link, which would broadcast the crew key (pass it with --crew-file)"
        }
        if o.crew != nil {
            let cap = DraftText.maxBytes(replying: o.replyTo != nil)
            let reply = o.replyTo != nil ? " in a reply" : ""
            do {
                try EnvelopeBody.text(TextMessage(sentAtMs: nowMs, text: o.text, replyTo: o.replyTo)).validate()
            } catch {
                return "not a valid crew text (\(error)): 1...\(cap) UTF-8 bytes allowed" + reply + ", this one has \(size)"
            }
            if o.count > 1 {
                // The longest suffix is the last one ("N/N"): check it before anything is sent.
                let suffix = numberSuffix(o.count, of: o.count)
                let longest = size + suffix.utf8.count
                if longest > cap {
                    return "with --count \(o.count) the longest numbered text (the text plus the suffix \"\(suffix)\", "
                        + "\(suffix.utf8.count) bytes) is \(longest) UTF-8 bytes; a crew text holds at most \(cap)" + reply
                }
            }
            return nil
        }
        if size == 0 { return "the text is empty" }
        if o.to == MeshKit.broadcastNode, size > MeshKit.maxBroadcastPayloadBytes {
            return "the text is \(size) UTF-8 bytes; the node sends at most \(MeshKit.maxBroadcastPayloadBytes) in a broadcast packet"
        }
        if size > MeshKit.maxToRadioPayloadBytes {
            return "the text is \(size) UTF-8 bytes; the node takes at most \(MeshKit.maxToRadioPayloadBytes) in any packet"
                + " (\(MeshKit.maxDirectPayloadBytes) in a direct packet)"
        }
        return nil
    }

    /// `" i/N"`: what a burst appends to each text.
    static func numberSuffix(_ i: Int, of n: Int) -> String { " \(i)/\(n)" }

    // MARK: Plain Meshtastic text

    private struct PlainResult: Sendable {
        var handed = false
        var acked = false
        var failure: String?
    }

    private static func outcomeText(_ outcome: PacketOutcome) -> String {
        switch outcome {
        case .handedToNode: return "handedToNode"
        case .heardOnMesh: return "heardOnMesh"
        case .rejectedByNode(let code): return "rejectedByNode (code \(code))"
        case .tooLarge: return "tooLarge (the node refused the packet as too large; it will not be retried)"
        case .failed(let code, let name): return "failed: \(name) (code \(code))"
        case .linkLost: return "linkLost (the link dropped before the packet's fate was known)"
        }
    }

    private static func runPlain(
        _ o: SendTextOptions, transport: MeshTransport, env: CLIEnvironment, packetLog: CLIPacketLog?
    ) async -> Int32 {
        let payload = Data(o.text.utf8)
        // No crew key, so not a client acting for a crew: the send gate of spec 13.5 does not apply.
        env.out.err("warning: no --crew-file, so the send gate is off: this plain text goes out on channel \(o.channel) of whatever node is connected, readable by anyone on that channel")

        let session: Session
        switch await CLISession.connect(transport: transport, env: env, timeoutSeconds: o.timeoutSeconds) {
        case .failure(let failure):
            env.out.err("error: \(failure.message)")
            return 1
        case .success(let connected):
            session = connected
        }

        await startPacketLog(packetLog, session: session)
        // Results are not replayed, so subscribe before sending.
        let events = await session.events()
        let packetId: UInt32
        do {
            packetId = try await session.send(OutgoingPacket(
                portNum: textMessagePort, payload: payload, to: o.to, channel: o.channel, wantAck: true))
        } catch PacketSendError.payloadTooLarge {
            // The checks above leave only spec 6.3's direct limit, which needs our own node number.
            env.out.err("error: the text is \(payload.count) UTF-8 bytes; the node sends at most \(MeshKit.maxDirectPayloadBytes) in a direct packet")
            await session.stop()
            return 1
        } catch {
            env.out.err("error: could not send: \(error)")
            await session.stop()
            return 1
        }
        let sentAtMs = env.clock.nowMs()
        env.out.out("sent packet id \(CLIFormat.packetId(packetId)) (\(packetId)) to \(CLIFormat.destination(o.to)) on channel \(o.channel)")

        let waitAckMs = CLITime.ms(o.waitAckSeconds)
        let box = CLIBox(PlainResult())
        let clock = env.clock
        let out = env.out
        let totalMs = max(waitAckMs, CLITime.ms(handoffWaitSeconds))
        let race = await CLIRace.run(timeoutMs: totalMs, clock: clock, stop: env.stop) { @Sendable in
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    for await event in events {
                        guard case .result(let id, let outcome) = event, id == packetId else { continue }
                        out.out("[" + CLIFormat.timestamp(clock.nowMs()) + "] " + outcomeText(outcome))
                        box.update { r in
                            switch outcome {
                            case .handedToNode: r.handed = true
                            case .heardOnMesh: r.handed = true; r.acked = true
                            default: r.failure = outcomeText(outcome)
                            }
                        }
                        let r = box.value
                        if r.failure != nil { return }
                        if r.handed, waitAckMs == 0 || r.acked { return }
                        if r.handed, clock.nowMs() - sentAtMs >= waitAckMs { return }
                    }
                }
                if waitAckMs > 0 {
                    // The ack window closes on its own: no event arrives to say so.
                    group.addTask {
                        do { try await clock.sleep(untilMs: sentAtMs + waitAckMs) } catch { return }
                        if box.value.handed { return }
                        // Not handed over yet: the hand-off wait (the race deadline) still rules.
                        while !Task.isCancelled {
                            do { try await clock.sleep(forMs: 3_600_000) } catch { return }
                        }
                    }
                }
                await group.next()
                group.cancelAll()
            }
        }
        await session.stop()

        let result = box.value
        if result.failure != nil { return 1 }
        if case .interrupted = race {
            env.out.err("error: interrupted")
            return 1
        }
        guard result.handed else {
            env.out.err("error: the node did not accept the packet within \(CLISession.formatSeconds(handoffWaitSeconds))")
            return 1
        }
        if waitAckMs > 0, !result.acked {
            env.out.err("error: no mesh ack within \(CLISession.formatSeconds(o.waitAckSeconds))")
            return 1
        }
        return 0
    }

    // MARK: Crew text (tracked, through DeliveryEngine)

    /// What the CLI saw of one queued text of the run.
    private struct BurstText: Sendable {
        var i: Int
        var bytes: Int
        var sentMs: Int64
        var heardMs: Int64?
        var deliveredMs: Int64?
        var last: OutboundMessage
        var printed = ""
    }

    /// Follows every text of one run: progress lines, and the CLI-clock times for `--json`.
    private final class BurstTracker: @unchecked Sendable {
        let n: Int
        let json: Bool
        let clock: MeshClock
        let out: CLIOutput
        let done: AsyncStream<Void>
        private let doneContinuation: AsyncStream<Void>.Continuation
        private let lock = NSLock()
        private var texts: [UInt64: BurstText] = [:]
        /// Updates that arrived before `register` knew their msgId.
        private var early: [UInt64: [(OutboundMessage, Int64)]] = [:]

        init(n: Int, json: Bool, clock: MeshClock, out: CLIOutput) {
            self.n = n
            self.json = json
            self.clock = clock
            self.out = out
            (done, doneContinuation) = AsyncStream<Void>.makeStream()
        }

        var snapshot: [BurstText] { lock.withLock { texts.values.sorted { $0.i < $1.i } } }

        func handle(_ r: OutboundMessage) {
            let now = clock.nowMs()
            let seen: Seen? = lock.withLock {
                guard var t = texts[r.msgId] else {
                    early[r.msgId, default: []].append((r, now))
                    return nil
                }
                let seen = Self.observe(r, atMs: now, into: &t, n: n)
                texts[r.msgId] = t
                return seen
            }
            if let seen { emit(seen) }
            checkDone()
        }

        /// Called once the engine accepted text `i`.
        func register(_ record: OutboundMessage, i: Int, bytes: Int, sentMs: Int64) {
            let seen: [Seen] = lock.withLock {
                var t = BurstText(i: i, bytes: bytes, sentMs: sentMs, last: record)
                var seen: [Seen] = []
                // --json shows the queued state too, even when the engine's own update came first.
                if json, let first = Self.observe(record, atMs: sentMs, into: &t, n: n) { seen.append(first) }
                for (r, at) in early.removeValue(forKey: record.msgId) ?? [] {
                    if let one = Self.observe(r, atMs: at, into: &t, n: n) { seen.append(one) }
                }
                texts[record.msgId] = t
                return seen
            }
            for one in seen { emit(one) }
            checkDone()
        }

        /// A state change as the progress line and as the `--json` state line.
        private struct Seen {
            var line: String
            var json: String
        }

        /// One line per state change, written (and flushed by the writer) as it happens.
        private func emit(_ seen: Seen) { out.out(json ? seen.json : seen.line) }

        private func checkDone() {
            let finished = lock.withLock { texts.count == n && texts.values.allSatisfy { $0.last.state.isTerminal } }
            if finished { doneContinuation.yield() }
        }

        /// The lines for a state change, nil when there is nothing new to print.
        private static func observe(_ r: OutboundMessage, atMs: Int64, into t: inout BurstText, n: Int) -> Seen? {
            // A text that ended stays ended in the output.
            if t.last.state.isTerminal { return nil }
            // The engine can publish a stale snapshot just after a newer one (same state, fewer attempts).
            if r.state == t.last.state, r.attempts < t.last.attempts, r.updatedAtMs <= t.last.updatedAtMs { return nil }
            t.last = r
            if r.state == .heardOnMesh, t.heardMs == nil { t.heardMs = atMs }
            if r.state == .delivered {
                if t.deliveredMs == nil { t.deliveredMs = atMs }
                if t.heardMs == nil { t.heardMs = t.deliveredMs }
            }
            let text = CLIFormat.deliveryStateText(r)
            guard t.printed != text else { return nil }
            t.printed = text
            return Seen(
                line: "[" + CLIFormat.timestamp(atMs) + "] msg \(CLIFormat.msgId(r.msgId)) \(text)",
                json: CLIFormat.sendStateLine(
                    i: t.i, n: n, msgId: r.msgId, atMs: atMs, state: r.state, attempts: r.attempts, failure: r.failure))
        }
    }

    /// `--no-resume`: how many earlier texts in the state dir are still unfinished (would have been
    /// resumed). Read without the store, which would move an unreadable file aside; 0 when there is no
    /// readable file (nothing known to skip).
    private static func unfinishedEarlierTexts(in storeURL: URL) -> Int {
        guard let data = try? Data(contentsOf: storeURL),
            let snapshot = try? JSONDecoder().decode(DeliverySnapshot.self, from: data)
        else { return 0 }
        return snapshot.outbound.filter { !$0.state.isTerminal }.count
    }

    /// The run's own delivery file for `--no-resume`, next to the untouched `delivery.json`.
    static let noResumeStoreName = "delivery-noresume.json"

    private static func runCrew(
        _ o: SendTextOptions, invite: CrewInvite, transport: MeshTransport, env: CLIEnvironment,
        packetLog: CLIPacketLog?
    ) async -> Int32 {
        let session: Session
        switch await CLISession.connect(transport: transport, env: env, timeoutSeconds: o.timeoutSeconds) {
        case .failure(let failure):
            env.out.err("error: \(failure.message)")
            return 1
        case .success(let connected):
            session = connected
        }

        // Gate every envelope on this crew (the engine does too), and refuse up front on a node that
        // is not this crew's: the text would otherwise wait queued until --wait runs out.
        await session.requireCrew(invite.crewKey)
        guard await session.crewMatchHolds() == true else {
            env.out.err("error: \(notConfiguredForCrewMessage)")
            await session.stop()
            return 1
        }
        let channel = CLISession.crewChannel
        let nodeNum = await session.myNode()?.nodeNum ?? 0
        let storeURL = CLISession.deliveryStoreURL(invite: invite, nodeNum: nodeNum, stateDir: o.stateDir)
        let stateLock: CLIStateLock
        switch CLISession.lockState(for: storeURL) {
        case .failure(let failure):
            env.out.err("error: \(failure.message)")
            await session.stop()
            return 1
        case .success(let lock):
            stateLock = lock
        }
        defer { stateLock.release() }
        // `--no-resume`: the engine works on its own file, so the earlier queue is neither sent nor changed.
        var skippedEarlier: Int?
        var engineStoreURL = storeURL
        if o.noResume {
            skippedEarlier = unfinishedEarlierTexts(in: storeURL)
            engineStoreURL = storeURL.deletingLastPathComponent().appendingPathComponent(noResumeStoreName)
            try? FileManager.default.removeItem(at: engineStoreURL)
        }
        await startPacketLog(packetLog, session: session)
        let engine = DeliveryEngine(
            cipher: CrewCipher(crewKey: invite.crewKey), sender: session,
            store: FileDeliveryStore(url: engineStoreURL, clock: env.clock), clock: env.clock,
            config: o.receiptKnobs.config, channelIndex: channel)
        let updates = await engine.updates()
        // Receipts come back as ordinary packets: the engine must see them.
        let packets = await session.receivedPackets()
        await engine.start()
        let n = o.count
        let clock = env.clock
        let out = env.out
        let tracker = BurstTracker(n: n, json: o.json, clock: clock, out: out)
        let forwarder = Task {
            for await packet in packets { await engine.handleInbound(packet) }
        }
        let json = o.json
        let collector = Task {
            for await update in updates {
                if case .record(.outbound(let r)) = update, !r.isEvent {
                    tracker.handle(r)
                } else if json, case .receiptsReceived = update {
                    // The bench report counts these (applied: after Open and the replay window).
                    out.out(CLIFormat.jsonLine(CLIFormat.deliveryJSON(update, nowMs: clock.nowMs())))
                }
            }
        }
        func shutDown() async {
            forwarder.cancel()
            collector.cancel()
            await engine.stop()
            await session.stop()
        }

        // Text i is queued at start + (i - 1) * every, on the CLI clock.
        let startMs = clock.nowMs()
        let everyMs = CLITime.ms(o.everySeconds)
        var interrupted = false
        var queueFailure: Int32?
        for i in 1...n {
            if i > 1 {
                let wait = startMs + Int64(i - 1) * everyMs - clock.nowMs()
                if wait > 0 {
                    let slept = await CLIRace.run(timeoutMs: wait, clock: clock, stop: env.stop) { @Sendable in
                        // Only the deadline or Ctrl-C ends this wait.
                        do { try await clock.sleep(forMs: 3_600_000_000) } catch {}
                    }
                    if case .interrupted = slept { interrupted = true }
                } else if env.stop.isTriggered {
                    interrupted = true
                }
                if interrupted { break }
            }
            let body = n > 1 ? o.text + numberSuffix(i, of: n) : o.text
            let which = n > 1 ? " (text \(i) of \(n))" : ""
            let record: OutboundMessage
            do {
                record = try await engine.send(text: body, replyTo: o.replyTo)
            } catch DeliveryError.invalidText(let reason) {
                env.out.err("error: not a valid crew text (\(reason.rawValue))\(which)")
                queueFailure = 2
                break
            } catch {
                env.out.err("error: could not queue the text\(which): \(error)")
                queueFailure = 1
                break
            }
            tracker.register(record, i: i, bytes: body.utf8.count, sentMs: clock.nowMs())
            if !o.json {
                env.out.out("queued \(CLIFormat.msgId(record.msgId)) on channel \(channel) (state in \(engineStoreURL.path))")
            }
        }

        var race: CLIRaceResult<Void>?
        if !interrupted, queueFailure == nil {
            // --wait counts from the last text queued.
            race = await CLIRace.run(timeoutMs: CLITime.ms(o.waitSeconds), clock: clock, stop: env.stop) { @Sendable in
                for await _ in tracker.done { return }
            }
        }
        // Read before `shutDown()`: a stopped session no longer vouches for the node.
        let matchStillHolds = await session.crewMatchHolds()
        await shutDown()

        let texts = tracker.snapshot
        let wasInterrupted: Bool
        if case .interrupted? = race { wasInterrupted = true } else { wasInterrupted = interrupted }
        var delivered = 0
        var failed = 0
        for t in texts {
            let final = t.last
            if o.json {
                out.out(CLIFormat.sendBurstLine(
                    i: t.i, n: n, msgId: final.msgId, bytes: t.bytes, sentMs: t.sentMs, heardMs: t.heardMs,
                    deliveredMs: t.deliveredMs, state: final.state, attempts: final.attempts, failure: final.failure))
            }
            let prefix = n > 1 ? "text \(t.i) of \(n) (\(CLIFormat.msgId(final.msgId))): " : ""
            switch final.state {
            case .delivered:
                delivered += 1
            case .sent:
                // Never reached for a crew text (only an event to all friends ends `sent`): a record
                // that went on air with no receipt to wait for is not "delivered".
                env.out.err("error: \(prefix)\(Self.sentNotDeliveredMessage)")
            case .failed where final.failure == .tooLarge:
                failed += 1
                env.out.err("error: \(prefix)delivery failed (tooLarge): the envelope is over the node's packet size limit, so it was not retried")
            case .failed:
                failed += 1
                env.out.err("error: \(prefix)delivery failed (\(final.failure?.rawValue ?? "unknown"))")
            default:
                if final.state == .queued, matchStillHolds == false {
                    // The node changed under us: the gate holds the text back (spec 11), nothing was sent.
                    env.out.err("error: \(prefix)\(notConfiguredForCrewMessage) (state: queued)")
                } else if queueFailure != nil {
                    // No --wait ran: a later text could not be queued, and this one stays in the state dir's queue.
                    env.out.err("error: \(prefix)not delivered yet (state: \(final.state.rawValue)); no wait ran because a later text could not be queued, and it stays queued in \(engineStoreURL.path)")
                } else if wasInterrupted {
                    env.out.err("error: \(prefix)interrupted (state: \(final.state.rawValue))")
                } else {
                    env.out.err("error: \(prefix)not delivered within \(CLISession.formatSeconds(o.waitSeconds)) (state: \(final.state.rawValue))")
                }
            }
        }
        if interrupted, texts.count < n {
            env.out.err("error: interrupted before the other \(n - texts.count) of \(n) texts were queued")
        }
        if o.json {
            out.out(CLIFormat.sendBurstSummary(
                n: n, delivered: delivered, failed: failed, pending: n - delivered - failed,
                skippedEarlier: skippedEarlier))
        } else if let skippedEarlier {
            out.out("--no-resume: skipped \(skippedEarlier) earlier unfinished text(s) in \(storeURL.path)")
        }
        if let queueFailure { return queueFailure }
        return delivered == n ? 0 : 1
    }
}
