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

    /// Starts a session and waits for the handshake. `autoReconnect` is off by
    /// default: a one-shot command must report a dead port, not retry it forever.
    /// `configure-node` turns it on to ride out the node's reboot.
    /// On success the caller owns the session and must `stop()` it.
    static func connect(
        transport: MeshTransport, env: CLIEnvironment, timeoutSeconds: Double, autoReconnect: Bool = false
    ) async -> Result<Session, CLIFailure> {
        let timeoutMs = CLITime.ms(timeoutSeconds)
        // Our own deadline decides, so the session's handshake timer must not fire first.
        let config = SessionConfig(handshakeTimeoutMs: timeoutMs + 5_000, autoReconnect: autoReconnect)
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

    /// `<stateDir>/delivery.json`, default `~/.meshctl/<keyId hex>/<node hex>/`: one per
    /// node, so two meshctl processes on two nodes of one crew never share a queue.
    static func deliveryStoreURL(invite: CrewInvite, nodeNum: UInt32, stateDir: String?) -> URL {
        let directory: URL
        if let stateDir {
            directory = URL(fileURLWithPath: (stateDir as NSString).expandingTildeInPath, isDirectory: true)
        } else {
            let keyIdHex = String(invite.crewKey.channelName.dropFirst(2))
            directory = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".meshctl", isDirectory: true)
                .appendingPathComponent(keyIdHex, isDirectory: true)
                .appendingPathComponent(String(format: "%08x", nodeNum), isDirectory: true)
        }
        return directory.appendingPathComponent("delivery.json")
    }

    /// Takes the state directory for this process. Two engines on one store overwrite
    /// each other's snapshots, and could seal one queued nonce under two node numbers.
    static func lockState(for storeURL: URL) -> Result<CLIStateLock, CLIFailure> {
        let directory = storeURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            return .failure(CLIFailure("cannot create the state directory \(directory.path): \(error)"))
        }
        let path = directory.appendingPathComponent("lock").path
        let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            return .failure(CLIFailure("cannot open \(path): \(String(cString: strerror(errno)))"))
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            return .failure(CLIFailure(
                "another meshctl is using \(directory.path); stop it or pass a different --state-dir"))
        }
        return .success(CLIStateLock(fd: fd))
    }
}

/// Held for as long as an engine uses the state directory; the OS drops it on exit.
final class CLIStateLock: @unchecked Sendable {
    private let lock = NSLock()
    private var fd: Int32

    init(fd: Int32) { self.fd = fd }

    func release() {
        lock.withLock {
            guard fd >= 0 else { return }
            close(fd)
            fd = -1
        }
    }

    deinit { release() }
}
