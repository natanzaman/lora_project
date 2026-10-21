import Foundation
import MeshKit

/// Prints events as text lines or JSON objects, stamped with the injected clock.
struct CLIEventPrinter: Sendable {
    var env: CLIEnvironment
    var json: Bool
    var debug: Bool
    /// The crew key, when watching as a crew peer: crew envelopes are summarised (never their text).
    var cipher: CrewCipher?

    func session(_ event: SessionEvent) {
        let now = env.clock.nowMs()
        if json {
            if let object = CLIFormat.eventJSON(event, nowMs: now, debug: debug, cipher: cipher) {
                env.out.out(CLIFormat.jsonLine(object))
            }
        } else if let line = CLIFormat.eventLine(event, debug: debug, cipher: cipher) {
            env.out.out("[\(CLIFormat.timestamp(now))] \(line)")
        }
    }

    /// At exit with a receive context: what the receive path dropped (counts only).
    func receiveCounters(_ counters: ReceiveCounters) {
        let now = env.clock.nowMs()
        if json {
            env.out.out(CLIFormat.jsonLine(CLIFormat.receiveCountersJSON(counters, nowMs: now)))
        } else {
            env.out.out("[\(CLIFormat.timestamp(now))] \(CLIFormat.receiveCountersLine(counters))")
        }
    }

    /// `--read-after`: a read entry was queued for `text`.
    func markedRead(_ text: IncomingText) {
        let now = env.clock.nowMs()
        if json {
            env.out.out(CLIFormat.jsonLine([
                "t": now, "event": "markedRead", "from": CLIFormat.nodeId(text.fromNode),
                "msgId": CLIFormat.msgId(text.msgId),
            ]))
        } else {
            env.out.out("[\(CLIFormat.timestamp(now))] marked read \(CLIFormat.msgId(text.msgId))")
        }
    }

    /// `--json`: the ids of a receipts envelope, in either direction (nothing in text mode, where the
    /// packet line already lists them).
    func receiptEnvelope(
        direction: String, from: UInt32, packetId: UInt32, receipts: [Receipt], reads: [Receipt], isRepeat: Bool = false
    ) {
        guard json else { return }
        env.out.out(CLIFormat.jsonLine(CLIFormat.receiptEnvelopeJSON(
            direction: direction, from: from, packetId: packetId, receipts: receipts, reads: reads,
            isRepeat: isRepeat, nowMs: env.clock.nowMs())))
    }

    /// A packet from the mesh: a receipts envelope under the crew key is reported with its ids.
    func inbound(_ packet: ReceivedPacket) {
        guard json, !packet.isFromMe, packet.portNum == MeshKit.privateAppPort, let cipher,
            let opened = try? cipher.open(packet.payload, fromNode: packet.from),
            case .receipts(let batch) = opened.body
        else { return }
        receiptEnvelope(
            direction: "received", from: packet.from, packetId: packet.id, receipts: batch.receipts, reads: batch.reads)
    }

    func delivery(_ update: DeliveryUpdate) {
        // Bookkeeping for the app's crew list: one line per envelope would only add noise.
        if case .memberHeard = update { return }
        // The envelope the engine wrote, with the packet id the session gave it (`received` lines
        // come from the raw packet stream instead, so replays the engine drops show too).
        if case .receiptsSent(let node, let packetId, let receipts, let reads, let isRepeat) = update {
            receiptEnvelope(
                direction: "sent", from: node, packetId: packetId, receipts: receipts, reads: reads, isRepeat: isRepeat)
        }
        let now = env.clock.nowMs()
        if json {
            env.out.out(CLIFormat.jsonLine(CLIFormat.deliveryJSON(update, nowMs: now)))
        } else {
            env.out.out("[\(CLIFormat.timestamp(now))] \(CLIFormat.deliveryLine(update))")
        }
    }
}

enum CLIWatchCommand {
    /// Prints every event until Ctrl-C or `--duration`. With a crew invite it also
    /// runs a `DeliveryEngine`, so this Mac is a real crew peer (reads texts, sends receipts).
    static func run(_ o: WatchOptions, transport: MeshTransport, env: CLIEnvironment) async -> Int32 {
        // Keeps reconnecting on its own: a watch should survive a cable wiggle.
        let session = Session(
            transport: transport, clock: env.clock,
            config: SessionConfig(handshakeTimeoutMs: o.connection.sessionHandshakeTimeoutMs))
        // Before `start()`: the keys and the registry decide what the first packet is (spec 15.4, 16.3).
        if let personal = o.personal {
            do {
                await session.requireGate(.ownPersonal(personal.own.personalKey))
                await session.setReceiveContext(try personal.receiveContext())
            } catch {
                env.out.err("error: the personal keys were refused")
                return 1
            }
        }
        let printer = CLIEventPrinter(
            env: env, json: o.json, debug: o.debug, cipher: o.crew.map { CrewCipher(crewKey: $0.crewKey) })
        let events = await session.sessionEvents()
        // Subscribed before `start()` so nothing between start and handshake is missed.
        let crewInputs: (
            setup: AsyncStream<SessionEvent>, handshakes: AsyncStream<SessionEvent>,
            packets: AsyncStream<ReceivedPacket>
        )?
        if o.crew != nil {
            crewInputs = (await session.sessionEvents(), await session.sessionEvents(), await session.receivedPackets())
        } else {
            crewInputs = nil
        }
        await session.start()

        let engineBox = CLIBox<DeliveryEngine?>(nil)
        let lockBox = CLIBox<CLIStateLock?>(nil)
        let crew = o.crew
        let stateDir = o.stateDir
        _ = await CLIRace.run(
            timeoutMs: o.durationSeconds.map(CLITime.ms), clock: env.clock, stop: env.stop
        ) { @Sendable in
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    for await event in events { printer.session(event) }
                }
                if let crew, let crewInputs {
                    group.addTask {
                        await runCrewPeer(
                            session: session, invite: crew, stateDir: stateDir, setup: crewInputs.setup,
                            handshakes: crewInputs.handshakes, packets: crewInputs.packets, printer: printer,
                            engineBox: engineBox, lockBox: lockBox, readAfterSeconds: o.readAfterSeconds,
                            receiptKnobs: o.receiptKnobs, env: env)
                    }
                }
                await group.waitForAll()
            }
        }

        if let engine = engineBox.value { await engine.stop() }
        lockBox.value?.release()
        if o.personal != nil { printer.receiveCounters(await session.receiveCounters()) }
        await session.stop()
        return 0
    }

    private static func runCrewPeer(
        session: Session, invite: CrewInvite, stateDir: String?, setup: AsyncStream<SessionEvent>,
        handshakes: AsyncStream<SessionEvent>, packets: AsyncStream<ReceivedPacket>, printer: CLIEventPrinter,
        engineBox: CLIBox<DeliveryEngine?>, lockBox: CLIBox<CLIStateLock?>, readAfterSeconds: Double?,
        receiptKnobs: CLIReceiptKnobs, env: CLIEnvironment
    ) async {
        // The state directory is per node, so the node number is only known after the handshake.
        for await event in setup {
            if case .handshakeComplete = event { break }
        }
        if Task.isCancelled { return }
        let channel = CLISession.crewChannel
        let nodeNum = await session.myNode()?.nodeNum ?? 0
        let storeURL = CLISession.deliveryStoreURL(invite: invite, nodeNum: nodeNum, stateDir: stateDir)
        let stateLock: CLIStateLock
        switch CLISession.lockState(for: storeURL) {
        case .failure(let failure):
            env.out.err("error: \(failure.message); crew peer not started")
            return
        case .success(let lock):
            stateLock = lock
        }
        // Released by the caller after `engine.stop()` wrote the last snapshot.
        lockBox.value = stateLock
        let cipher = CrewCipher(crewKey: invite.crewKey)
        let engine = DeliveryEngine(
            cipher: cipher, sender: session,
            store: FileDeliveryStore(url: storeURL, clock: env.clock), clock: env.clock,
            config: receiptKnobs.config, channelIndex: channel)
        engineBox.value = engine
        let updates = await engine.updates()
        await engine.start()
        env.out.err("crew peer running on channel \(channel) (state in \(storeURL.path))")
        await warnIfNotCrewNode(session: session, env: env)
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                // The first handshake was warned about above; every later one (a reconnect, a
                // node restart) may find a node somebody reconfigured.
                var first = true
                for await event in handshakes {
                    guard case .handshakeComplete = event else { continue }
                    if first {
                        first = false
                        continue
                    }
                    await warnIfNotCrewNode(session: session, env: env)
                }
            }
            group.addTask {
                // `--read-after`: every text accepted while watching is marked read later, like a
                // user opening the chat, so a second phone sees read receipts from this Mac.
                await withTaskGroup(of: Void.self) { readers in
                    for await update in updates {
                        printer.delivery(update)
                        guard let delay = readAfterSeconds, case .record(.incomingText(let text)) = update else { continue }
                        readers.addTask {
                            if delay > 0 {
                                do { try await env.clock.sleep(forMs: CLITime.ms(delay)) } catch { return }
                            }
                            let outcome = await engine.markReadOutcome(
                                fromNode: text.fromNode, msgId: text.msgId, receivedAtMs: text.receivedAtMs,
                                now: env.clock.nowMs())
                            // Only a read that was really queued is reported.
                            if outcome == .queued { printer.markedRead(text) }
                        }
                    }
                }
            }
            group.addTask {
                // Packets that arrived since the subscription are buffered, so none are lost.
                for await packet in packets {
                    printer.inbound(packet)
                    await engine.handleInbound(packet)
                }
            }
            await group.waitForAll()
        }
    }

    static let heldReceiptsWarning =
        "warning: the node is not configured for this crew (channel 0 is not the crew channel); "
        + "texts are shown but receipts are held. Run configure-node first"

    /// A crew peer on a node that is not this crew's would show texts but never receipt them
    /// (the send gate, spec 13.5), silently: say so.
    private static func warnIfNotCrewNode(session: Session, env: CLIEnvironment) async {
        guard case .ready = await session.state(), await session.crewMatchHolds() == false else { return }
        env.out.err(heldReceiptsWarning)
    }
}
