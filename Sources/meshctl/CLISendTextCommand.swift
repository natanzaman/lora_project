import Foundation
import MeshKit

enum CLISendTextCommand {
    /// How long the node gets to say it accepted the packet (its queue answer is fast).
    static let handoffWaitSeconds = 10.0
    /// Meshtastic `PortNum.TEXT_MESSAGE_APP`.
    static let textMessagePort = 1

    static func run(_ options: SendTextOptions, transport: MeshTransport, env: CLIEnvironment) async -> Int32 {
        if let invite = options.crew {
            return await runCrew(options, invite: invite, transport: transport, env: env)
        }
        return await runPlain(options, transport: transport, env: env)
    }

    /// Spec 13.5: what the send gate says when the node is not this crew's.
    static let notConfiguredForCrewMessage =
        "the node is not configured for this crew (channel 0 is not the crew channel); nothing was sent. "
        + "Run configure-node first"

    /// A message for a text that can never be sent (usage error), nil when it is fine.
    /// Checked before any port is looked at. A text of 220 to 233 bytes to one node is
    /// left to `Session.send`: it fits only when that node is our own (spec 6.3).
    static func validationError(_ o: SendTextOptions, nowMs: Int64) -> String? {
        let size = o.text.utf8.count
        if o.text.range(of: "festymesh://", options: .caseInsensitive) != nil {
            return "the text contains a crew link, which would broadcast the crew key (pass it with --crew-file)"
        }
        if o.crew != nil {
            do {
                try EnvelopeBody.text(TextMessage(sentAtMs: nowMs, text: o.text, replyTo: o.replyTo)).validate()
            } catch {
                let cap = DraftText.maxBytes(replying: o.replyTo != nil)
                return "not a valid crew text (\(error)): 1...\(cap) UTF-8 bytes allowed" + (o.replyTo != nil ? " in a reply" : "")
                    + ", this one has \(size)"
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

    private static func runPlain(_ o: SendTextOptions, transport: MeshTransport, env: CLIEnvironment) async -> Int32 {
        if let problem = validationError(o, nowMs: env.clock.nowMs()) {
            env.out.err("error: \(problem)")
            return 2
        }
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
                        do { try await clock.sleep(forMs: waitAckMs - (clock.nowMs() - sentAtMs)) } catch { return }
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

    private struct CrewProgress: Sendable {
        var last: OutboundMessage?
        var printed = ""
    }

    private static func runCrew(
        _ o: SendTextOptions, invite: CrewInvite, transport: MeshTransport, env: CLIEnvironment
    ) async -> Int32 {
        if let problem = validationError(o, nowMs: env.clock.nowMs()) {
            env.out.err("error: \(problem)")
            return 2
        }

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
        let engine = DeliveryEngine(
            cipher: CrewCipher(crewKey: invite.crewKey), sender: session,
            store: FileDeliveryStore(url: storeURL, clock: env.clock), clock: env.clock, channelIndex: channel)
        let updates = await engine.updates()
        // Receipts come back as ordinary packets: the engine must see them.
        let packets = await session.receivedPackets()
        await engine.start()
        let forwarder = Task {
            for await packet in packets { await engine.handleInbound(packet) }
        }
        func shutDown() async {
            forwarder.cancel()
            await engine.stop()
            await session.stop()
        }

        let record: OutboundMessage
        do {
            record = try await engine.send(text: o.text, replyTo: o.replyTo)
        } catch DeliveryError.invalidText(let reason) {
            env.out.err("error: not a valid crew text (\(reason.rawValue))")
            await shutDown()
            return 2
        } catch {
            env.out.err("error: could not queue the text: \(error)")
            await shutDown()
            return 1
        }
        env.out.out("queued \(CLIFormat.msgId(record.msgId)) on channel \(channel) (state in \(storeURL.path))")

        let progress = CLIBox(CrewProgress())
        let clock = env.clock
        let out = env.out
        let race = await CLIRace.run(timeoutMs: CLITime.ms(o.waitSeconds), clock: clock, stop: env.stop) { @Sendable in
            for await update in updates {
                guard case .outbound(let r) = update, r.msgId == record.msgId else { continue }
                // The engine can publish a stale snapshot just after a newer one (same state, fewer attempts).
                if let seen = progress.value.last, r.state == seen.state, r.attempts < seen.attempts,
                   r.updatedAtMs <= seen.updatedAtMs { continue }
                let text = CLIFormat.deliveryStateText(r)
                progress.update { $0.last = r }
                if progress.value.printed != text {
                    progress.update { $0.printed = text }
                    out.out("[" + CLIFormat.timestamp(clock.nowMs()) + "] msg \(CLIFormat.msgId(r.msgId)) \(text)")
                }
                if r.state == .delivered || r.state == .failed { return }
            }
        }
        // Read before `shutDown()`: a stopped session no longer vouches for the node.
        let matchStillHolds = await session.crewMatchHolds()
        await shutDown()

        let final = progress.value.last ?? record
        switch final.state {
        case .delivered:
            return 0
        case .failed where final.failure == .tooLarge:
            env.out.err("error: delivery failed (tooLarge): the envelope is over the node's packet size limit, so it was not retried")
        case .failed:
            env.out.err("error: delivery failed (\(final.failure?.rawValue ?? "unknown"))")
        default:
            if final.state == .queued, matchStillHolds == false {
                // The node changed under us: the gate holds the text back (spec 11), nothing was sent.
                env.out.err("error: \(notConfiguredForCrewMessage) (state: queued)")
            } else if case .interrupted = race {
                env.out.err("error: interrupted (state: \(final.state.rawValue))")
            } else {
                env.out.err("error: not delivered within \(CLISession.formatSeconds(o.waitSeconds)) (state: \(final.state.rawValue))")
            }
        }
        return 1
    }
}
