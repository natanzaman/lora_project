import Foundation
import MeshKit

/// `configure-node` and `sos`: spec section 13 through `NodeConfigExecutor`.
enum CLIConfigureNodeCommand {
    /// Covers the writes, the reboot and a slow BLE reconnect (the executor's own
    /// deadlines fire first).
    static let runTimeoutSeconds = 300.0

    static func run(_ o: ConfigureNodeOptions, transport: MeshTransport, env: CLIEnvironment) async -> Int32 {
        let session: Session
        switch await CLISession.connect(
            transport: transport, env: env, timeoutSeconds: o.timeoutSeconds, autoReconnect: !o.checkOnly)
        {
        case .failure(let failure):
            env.out.err("error: \(failure.message)")
            return 1
        case .success(let connected):
            session = connected
        }
        let executor = NodeConfigExecutor(session: session, clock: env.clock)
        let me = await session.myNode().map { CLIFormat.nodeId($0.nodeNum) } ?? "unknown node"
        if !o.json { env.out.out("layout \(NodeConfigLayout.crewOnly.rawValue) on \(me)") }

        let crewKey = o.crew.crewKey
        let options = o.node
        let checkOnly = o.checkOnly
        // What the body ended with after the race cancelled it: a discard or commit that ended
        // unconfirmed is what the user must hear about, not "run --check-only" (it would show unsaved values).
        let ended = CLIBox<NodeConfigError?>(nil)
        let race = await CLIRace.run(timeoutMs: CLITime.ms(runTimeoutSeconds), clock: env.clock, stop: env.stop) {
            @Sendable () async -> Result<NodeConfigReport, NodeConfigError> in
            do {
                return .success(checkOnly
                    ? try await executor.check(crewKey: crewKey, options: options)
                    : try await executor.apply(crewKey: crewKey, options: options))
            } catch let error as NodeConfigError {
                ended.value = error
                return .failure(error)
            } catch {
                return .failure(.writeFailed(step: "configure", reason: "\(type(of: error))"))
            }
        }
        await session.stop()

        let report: NodeConfigReport
        switch race {
        case .value(.success(let r)):
            report = r
        case .value(.failure(let error)):
            env.out.err("error: \(describe(error))")
            return 1
        case .timedOut:
            if let error = ended.value, isUnconfirmed(error) {
                env.out.err("error: configuration did not finish within \(CLISession.formatSeconds(runTimeoutSeconds)); \(describe(error))")
                return 1
            }
            env.out.err("error: configuration did not finish within \(CLISession.formatSeconds(runTimeoutSeconds)); run --check-only to see the node's state")
            return 1
        case .interrupted:
            if let error = ended.value, isUnconfirmed(error) {
                env.out.err("error: interrupted; \(describe(error))")
                return 1
            }
            env.out.err("error: interrupted; run --check-only to see the node's state")
            return 1
        }

        if report.developmentKeepNodePin {
            env.out.err("warning: development option: the node keeps its current BLE PIN (on a factory node the public default)")
        }
        if o.json {
            env.out.out(json(report))
        } else {
            if report.transactionPending {
                env.out.out("a configuration transaction is open on the node: nothing was compared (its dump would show unsaved values)")
            } else if report.transactionUnconfirmed {
                env.out.out("the node may still hold an open transaction: nothing was compared (its dump would show unsaved values); "
                    + "a configuration run first reboots it")
            } else {
                env.out.out(report.differs.isEmpty ? "everything matches" : "differs: " + report.differs.joined(separator: ", "))
            }
            if report.checkOnly {
                env.out.out("check-only: nothing written")
            } else if !report.written.isEmpty {
                env.out.out("wrote: " + report.written.joined(separator: ", "))
                switch report.commitEvidence {
                case .answered?:
                    env.out.out("commit: answered by the node, then the node restarted")
                case .verifiedByRestart?:
                    env.out.out("commit: no answer from the node; a discard reboot was confirmed, so the readback is the saved configuration")
                case nil:
                    break
                }
                env.out.out(report.isConfigured
                    ? "readback: configured"
                    : "readback: still differs: " + report.remaining.joined(separator: ", "))
            }
        }
        return report.isConfigured ? 0 : 1
    }

    static func runSOS(_ o: SOSOptions, transport: MeshTransport, env: CLIEnvironment) async -> Int32 {
        let session: Session
        switch await CLISession.connect(transport: transport, env: env, timeoutSeconds: o.timeoutSeconds) {
        case .failure(let failure):
            env.out.err("error: \(failure.message)")
            return 1
        case .success(let connected):
            session = connected
        }
        let executor = NodeConfigExecutor(session: session, clock: env.clock)
        let text = o.text
        let race = await CLIRace.run(timeoutMs: CLITime.ms(runTimeoutSeconds), clock: env.clock, stop: env.stop) {
            @Sendable () async -> Result<NodeConfigSOSReport, NodeConfigError> in
            do {
                return .success(try await executor.sendSOS(text))
            } catch let error as NodeConfigError {
                return .failure(error)
            } catch {
                return .failure(.writeFailed(step: "sos", reason: "\(type(of: error))"))
            }
        }
        await session.stop()
        switch race {
        case .value(.success(let report)):
            env.out.out(report.sent ? "sos: sent on the public LongFast channel" : "sos: NOT sent")
            env.out.out(report.channelRemoved
                ? "public channel removed"
                : "public channel may STILL be on the node: run configure-node (or reconnect) to remove it")
            for failure in report.failures { env.out.err("error: \(failure)") }
            return report.sent && report.channelRemoved ? 0 : 1
        case .value(.failure(let error)):
            env.out.err("error: \(describe(error))")
            return 1
        case .timedOut, .interrupted:
            env.out.err("error: the SOS did not finish; the public channel may still be on the node")
            return 1
        }
    }

    static func describe(_ error: NodeConfigError) -> String {
        switch error {
        case .missingPin: return "no BLE PIN: pass --ble-pin-file PATH"
        case .badPin: return "the BLE PIN must be 100000...999999 and not the firmware default"
        case .notConfiguredForCrew:
            return "the node is not configured for this crew (channel 0 is not the crew channel); nothing was written"
        case .transactionDiscarded(let step, let reason, let reboot):
            let head = "\(step) failed inside the configuration transaction (\(reason)); nothing was committed. "
            switch reboot {
            case .confirmed:
                return head + "The node rebooted and dropped the half-written settings (channel writes before them stay); run --check-only to see its state"
            case .deliveredNoRestartSeen:
                return head + "The discard reboot reached the node but it was not seen to restart: the node may still hold the open transaction until it restarts. "
                    + "Restart the node (power cycle) to drop it, then run --check-only"
            case .neverDelivered:
                return head + "The discard reboot never reached the node: the node may still hold the open transaction until it restarts. "
                    + "Restart the node (power cycle) to drop it, then run --check-only"
            }
        case .commitUnconfirmed(let reason, let reboot):
            let head = "commit_edit_settings was sent but its outcome is not confirmed (\(reason)); it may or may not have saved the settings. "
            let state: String
            switch reboot {
            case .confirmed: state = "The discard reboot after it was confirmed."
            case .deliveredNoRestartSeen: state = "A discard reboot reached the node but it was not seen to restart."
            case .neverDelivered: state = "No discard reboot reached the node."
            }
            return head + state + " The node may hold unsaved values until it is power cycled: restart it, then run --check-only. "
                + "The node is marked unconfirmed in this process: a configuration run here first reboots it"
        case .badOwnerName: return "bad owner names"
        case .notReady: return "the node link is not ready"
        case .extraChannelsPresent:
            return "a channel above 0 is enabled on the node; run configure-node first"
        case .badSOSText: return "the SOS text needs 1...200 UTF-8 bytes"
        case .writeRejected(let step, let code): return "the node refused \(step) (code \(code))"
        case .writeFailed(let step, let reason): return "\(step) failed: \(reason)"
        case .timedOut(let what): return "timed out: \(what)"
        case .incompleteConfig:
            return "the node's config download was incomplete twice (missing channel slots or its own user); reconnect and retry"
        }
    }

    /// A run that ended with the node possibly holding an open transaction.
    private static func isUnconfirmed(_ error: NodeConfigError) -> Bool {
        switch error {
        case .transactionDiscarded, .commitUnconfirmed: return true
        default: return false
        }
    }

    /// Setting ids and step names only: the report holds no values.
    static func json(_ report: NodeConfigReport) -> String {
        struct Out: Encodable {
            var layout: String
            var checkOnly: Bool
            var configured: Bool
            var differs: [String]
            var written: [String]
            var remaining: [String]
            var developmentKeepNodePin: Bool
            var commitEvidence: String?
            var transactionPending: Bool
            var transactionUnconfirmed: Bool
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let out = Out(
            layout: report.layout.rawValue, checkOnly: report.checkOnly, configured: report.isConfigured,
            differs: report.differs, written: report.written, remaining: report.remaining,
            developmentKeepNodePin: report.developmentKeepNodePin, commitEvidence: report.commitEvidence?.rawValue,
            transactionPending: report.transactionPending, transactionUnconfirmed: report.transactionUnconfirmed)
        return (try? String(decoding: encoder.encode(out), as: UTF8.self)) ?? "{}"
    }
}
