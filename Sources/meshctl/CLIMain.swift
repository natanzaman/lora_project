import Foundation
import MeshKit

enum CLIPorts {
    /// Test hook: a colon-separated list that replaces the scan for `--port auto`
    /// (an empty value means "none found"). It only changes which ports are
    /// considered; the transport is always the real serial one.
    static let overrideVariable = "MESHCTL_AUTO_PORTS"

    static func candidates(environment: [String: String], scan: () -> [String]) -> [String] {
        guard let override = environment[overrideVariable] else { return scan() }
        return override.split(separator: ":").map(String.init)
    }

    /// `auto` needs exactly one candidate; anything else is used as given.
    static func resolve(requested: String, candidates: [String]) -> Result<String, CLIFailure> {
        guard requested == "auto" else { return .success(requested) }
        switch candidates.count {
        case 0:
            return .failure(CLIFailure(
                "no serial port found (looked for /dev/cu.usbmodem*, usbserial*, wchusbserial*, SLAB_USBtoUART*). Plug the node in, or pass --port <path>."))
        case 1:
            return .success(candidates[0])
        default:
            let list = candidates.map { "  \($0)" }.joined(separator: "\n")
            return .failure(CLIFailure("several serial ports found; pass --port <path> to choose one:\n\(list)"))
        }
    }
}

/// Wires parsed commands to their runners. `main.swift` only builds one of these.
struct CLIMain {
    var out: CLIOutput
    var clock: MeshClock
    var stop: CLIStopSignal
    var environment: [String: String]
    var scanPorts: @Sendable () -> [String]
    var makeTransport: @Sendable (_ path: String, _ baud: Int?) -> MeshTransport
    /// Called at most once, and only by a command that uses Bluetooth: creating the
    /// real central is what makes macOS ask for Bluetooth permission.
    var makeCentral: @Sendable () -> any BLECentral
    var makeBLETransport: @Sendable (_ central: any BLECentral, _ peripheral: BLEPeripheralID) -> MeshTransport

    func run(_ arguments: [String]) async -> Int32 {
        let command: CLICommand
        var warnings: [String] = []
        let parsed = CLIArguments.parse(arguments, warnings: &warnings)
        for warning in warnings { out.err("meshctl: \(warning)") }
        switch parsed {
        case .failure(let error):
            out.err("meshctl: \(error.message)")
            out.err(CLIUsage.hint)
            return 2
        case .success(let parsed):
            command = parsed
        }
        let env = CLIEnvironment(clock: clock, out: out, stop: stop)

        switch command {
        case .help:
            out.out(CLIUsage.text)
            return 0
        case .version:
            out.out("meshctl (MeshKit wire v\(MeshKit.wireVersion))")
            return 0
        case .ports:
            let ports = CLIPorts.candidates(environment: environment, scan: scanPorts)
            if ports.isEmpty { out.err("no candidate serial ports found") }
            for port in ports { out.out(port) }
            return 0
        case .bleScan(let options):
            guard let central = bluetoothCentral() else { return 1 }
            return await CLIBLEScanCommand.run(options, central: central, env: env)
        case .decode(let options):
            return CLIDecodeCommand.run(options, env: env)
        case .channelPSK(let options):
            // Exactly what `meshtastic --ch-set psk` accepts, and nothing else on stdout.
            out.out("base64:" + options.crew.crewKey.channelPSK.base64EncodedString())
            return 0
        case .channelName(let options):
            out.out(options.crew.crewKey.channelName)
            return 0
        case .nodes(let options):
            return await withTransport(options.connection, env) { await CLINodesCommand.run(options, transport: $0, env: env) }
        case .sendText(let options):
            // A text that can never be sent is a usage error, whatever the port situation.
            if CLISendTextCommand.validationError(options, nowMs: clock.nowMs()) != nil {
                return await CLISendTextCommand.run(options, transport: NoTransport(), env: env)
            }
            return await withTransport(options.connection, env) { await CLISendTextCommand.run(options, transport: $0, env: env) }
        case .watch(let options):
            return await withTransport(options.connection, env) { await CLIWatchCommand.run(options, transport: $0, env: env) }
        case .configureNode(let options):
            return await withTransport(options.connection, env) {
                await CLIConfigureNodeCommand.run(options, transport: $0, env: env)
            }
        case .sos(let options):
            return await withTransport(options.connection, env) {
                await CLIConfigureNodeCommand.runSOS(options, transport: $0, env: env)
            }
        case .record(let options):
            if CLIRecordCommand.isProtectedDirectory(options.outDirectory) {
                return await CLIRecordCommand.run(options, transport: NoTransport(), env: env)
            }
            return await withTransport(options.connection, env) { await CLIRecordCommand.run(options, transport: $0, env: env) }
        }
    }

    private func bluetoothCentral() -> (any BLECentral)? {
        if environment[CLIBLE.disabledVariable] != nil {
            out.err("error: \(CLIBLE.disabledMessage)")
            return nil
        }
        return makeCentral()
    }

    private func withTransport(
        _ connection: CLIConnection, _ env: CLIEnvironment, _ body: (MeshTransport) async -> Int32
    ) async -> Int32 {
        if let target = connection.ble {
            guard let central = bluetoothCentral() else { return 1 }
            switch await CLIBLE.resolve(target, scanSeconds: connection.bleScanSeconds, central: central, env: env) {
            case .failure(let failure):
                out.err("error: \(failure.message)")
                return 1
            case .success(let node):
                out.err("connecting over Bluetooth to \(node.label)")
                if let warning = CLIBLE.sharedLinkWarning(node) { out.err(warning) }
                out.err(CLIBLE.pairingHint)
                return await body(makeBLETransport(central, node.id))
            }
        }
        let candidates = CLIPorts.candidates(environment: environment, scan: scanPorts)
        switch CLIPorts.resolve(requested: connection.port, candidates: candidates) {
        case .failure(let failure):
            out.err("error: \(failure.message)")
            return 1
        case .success(let path):
            if connection.port == "auto" { out.err("using \(path)") }
            return await body(makeTransport(path, connection.baud))
        }
    }
}

/// Stands in where a command refuses before it would ever connect.
private struct NoTransport: MeshTransport {
    var events: AsyncStream<TransportEvent> { AsyncStream { $0.finish() } }
    func connect() async throws { throw TransportError.notConnected }
    func disconnect() async {}
    func send(_ toRadio: Data) async throws { throw TransportError.notConnected }
}
