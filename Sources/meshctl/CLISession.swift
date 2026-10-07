import Foundation
import MeshKit

/// Shared plumbing for commands that talk to a node through a `Session`.
enum CLISession {
    private enum Outcome: Sendable {
        case ready
        case stopped
        case ended
    }

    private struct Progress: Sendable {
        var state = "starting"
        var lastLog: String?
    }

    /// Starts a session and waits for the handshake. `autoReconnect` is off: a
    /// one-shot command must report a dead port, not retry it forever.
    /// On success the caller owns the session and must `stop()` it.
    static func connect(
        transport: MeshTransport, env: CLIEnvironment, timeoutSeconds: Double
    ) async -> Result<Session, CLIFailure> {
        let timeoutMs = CLITime.ms(timeoutSeconds)
        // Our own deadline decides, so the session's handshake timer must not fire first.
        let config = SessionConfig(handshakeTimeoutMs: timeoutMs + 5_000, autoReconnect: false)
        let session = Session(transport: transport, clock: env.clock, config: config)
        let progress = CLIBox(Progress())
        let events = await session.sessionEvents()
        await session.start()

        let result = await CLIRace.run(timeoutMs: timeoutMs, clock: env.clock, stop: env.stop) { @Sendable in
            var sawActive = false
            for await event in events {
                switch event {
                case .state(let state):
                    progress.update { $0.state = CLIFormat.stateText(state) }
                    if state == .stopped {
                        // The first element is the state from before `start()`.
                        if sawActive { return Outcome.stopped }
                    } else {
                        sawActive = true
                    }
                case .log(let message):
                    progress.update { $0.lastLog = message }
                case .handshakeComplete:
                    return Outcome.ready
                default:
                    break
                }
            }
            return Outcome.ended
        }

        let seen = progress.value
        let failure: CLIFailure
        switch result {
        case .value(.ready):
            return .success(session)
        case .value:
            var reason = seen.lastLog ?? "the session ended"
            if reason.hasPrefix("connect failed: ") { reason = String(reason.dropFirst("connect failed: ".count)) }
            failure = CLIFailure("could not connect: \(reason)")
        case .timedOut:
            var message = "no completed handshake within \(formatSeconds(timeoutSeconds)) (last state: \(seen.state)"
            if let log = seen.lastLog { message += "; last log: \(log)" }
            failure = CLIFailure(message + ")")
        case .interrupted:
            failure = CLIFailure("interrupted before the handshake finished")
        }
        await session.stop()
        return .failure(failure)
    }

    /// `30` for 30.0, `0.5` for 0.5.
    static func formatSeconds(_ seconds: Double) -> String {
        let text = seconds == seconds.rounded() ? String(Int(seconds)) : String(seconds)
        return text + "s"
    }

    /// The node channel slot named like the crew channel, or 0 with a warning.
    static func crewChannelIndex(session: Session, invite: CrewInvite, env: CLIEnvironment) async -> UInt32 {
        let name = invite.crewKey.channelName
        let channels = await session.channels()
        if let match = channels.first(where: { $0.name == name && $0.role != "DISABLED" }) {
            return UInt32(match.index)
        }
        env.out.err("warning: no channel named '\(name)' on the node; using channel 0")
        return 0
    }

    /// `<stateDir>/delivery.json`, default `~/.meshctl/<keyId hex>/`.
    static func deliveryStoreURL(invite: CrewInvite, stateDir: String?) -> URL {
        let directory: URL
        if let stateDir {
            directory = URL(fileURLWithPath: (stateDir as NSString).expandingTildeInPath, isDirectory: true)
        } else {
            let keyIdHex = String(invite.crewKey.channelName.dropFirst(2))
            directory = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".meshctl", isDirectory: true)
                .appendingPathComponent(keyIdHex, isDirectory: true)
        }
        return directory.appendingPathComponent("delivery.json")
    }
}
