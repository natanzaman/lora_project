import Foundation
import MeshKit

/// Prints events as text lines or JSON objects, stamped with the injected clock.
struct CLIEventPrinter: Sendable {
    var env: CLIEnvironment
    var json: Bool
    var debug: Bool

    func session(_ event: SessionEvent) {
        let now = env.clock.nowMs()
        if json {
            if let object = CLIFormat.eventJSON(event, nowMs: now, debug: debug) {
                env.out.out(CLIFormat.jsonLine(object))
            }
        } else if let line = CLIFormat.eventLine(event, debug: debug) {
            env.out.out("[\(CLIFormat.timestamp(now))] \(line)")
        }
    }

    func delivery(_ update: DeliveryUpdate) {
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
        let printer = CLIEventPrinter(env: env, json: o.json, debug: o.debug)
        let events = await session.sessionEvents()
        // Subscribed before `start()` so nothing between start and handshake is missed.
        let crewInputs: (setup: AsyncStream<SessionEvent>, packets: AsyncStream<ReceivedPacket>)?
        if o.crew != nil {
            crewInputs = (await session.sessionEvents(), await session.receivedPackets())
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
                            packets: crewInputs.packets, printer: printer, engineBox: engineBox, lockBox: lockBox,
                            env: env)
                    }
                }
                await group.waitForAll()
            }
        }

        if let engine = engineBox.value { await engine.stop() }
        lockBox.value?.release()
        await session.stop()
        return 0
    }

    private static func runCrewPeer(
        session: Session, invite: CrewInvite, stateDir: String?, setup: AsyncStream<SessionEvent>,
        packets: AsyncStream<ReceivedPacket>, printer: CLIEventPrinter, engineBox: CLIBox<DeliveryEngine?>,
        lockBox: CLIBox<CLIStateLock?>, env: CLIEnvironment
    ) async {
        // The crew channel index is only known after the handshake.
        for await event in setup {
            if case .handshakeComplete = event { break }
        }
        if Task.isCancelled { return }
        let channel = await CLISession.crewChannelIndex(session: session, invite: invite, env: env)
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
        let engine = DeliveryEngine(
            cipher: CrewCipher(crewKey: invite.crewKey), sender: session,
            store: FileDeliveryStore(url: storeURL, clock: env.clock), clock: env.clock, channelIndex: channel)
        engineBox.value = engine
        let updates = await engine.updates()
        await engine.start()
        env.out.err("crew peer running on channel \(channel) (state in \(storeURL.path))")
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for await update in updates { printer.delivery(update) }
            }
            group.addTask {
                // Packets that arrived since the subscription are buffered, so none are lost.
                for await packet in packets { await engine.handleInbound(packet) }
            }
            await group.waitForAll()
        }
    }
}
