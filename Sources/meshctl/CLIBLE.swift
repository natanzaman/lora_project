import Foundation
import MeshKit

/// One Meshtastic peripheral as the CLI reports it.
struct CLIBLENode: Sendable, Equatable {
    var id: BLEPeripheralID
    var name: String?
    /// nil for peripherals that were looked up rather than heard.
    var rssi: Int?
    /// Already connected to this Mac (by any app): it does not advertise, so a scan misses it.
    var connected: Bool

    init(_ discovery: BLEDiscovery, connected: Bool) {
        id = discovery.id
        name = discovery.name
        rssi = discovery.rssi
        self.connected = connected
    }

    /// `Meshtastic_1a2b (<id>)`, or the id alone for a nameless peripheral.
    var label: String { displayName.map { "\($0) (\(id))" } ?? id.description }

    /// Any nearby device can advertise any name: never print control characters.
    /// Matching uses the raw `name`.
    var displayName: String? { name.map(CLIFormat.clean) }
}

/// Peripherals heard so far, one entry per id. A scan reports every advertisement,
/// so the same node shows up many times.
struct CLIBLEHeard: Sendable {
    private(set) var nodes: [CLIBLENode] = []

    var isEmpty: Bool { nodes.isEmpty }

    /// Keeps the strongest RSSI (the best guess at distance) and the latest name.
    mutating func add(_ node: CLIBLENode) {
        guard let i = nodes.firstIndex(where: { $0.id == node.id }) else {
            nodes.append(node)
            return
        }
        if let name = node.name { nodes[i].name = name }
        if let rssi = node.rssi { nodes[i].rssi = max(rssi, nodes[i].rssi ?? rssi) }
        nodes[i].connected = nodes[i].connected || node.connected
    }

    func node(_ id: BLEPeripheralID) -> CLIBLENode? { nodes.first { $0.id == id } }

    /// Connected first, then strongest signal, then name: stable output for people and tests.
    var sorted: [CLIBLENode] {
        nodes.sorted { a, b in
            if a.connected != b.connected { return a.connected }
            if a.rssi != b.rssi { return (a.rssi ?? Int.min) > (b.rssi ?? Int.min) }
            return (a.name ?? "", a.id.description) < (b.name ?? "", b.id.description)
        }
    }
}

enum CLIBLE {
    /// Test hook: when set, a command that needs Bluetooth fails before a central
    /// exists, so a subprocess test can never reach the real radio or the permission prompt.
    static let disabledVariable = "MESHCTL_NO_BLUETOOTH"
    static let disabledMessage = "Bluetooth is disabled for this process (\(disabledVariable) is set)"

    /// Long enough for a first-time user to answer the macOS "allow Bluetooth" prompt.
    static let readyTimeoutSeconds = 30.0

    static let pairingHint =
        "if macOS asks for a pairing code, enter the node's Bluetooth PIN (see docs/hardware.md); the first connect can take up to a minute while the pairing dialog is open"

    /// CoreBluetooth shares one link per Mac: another app on it (the Meshtastic app)
    /// reads from the same FromRadio queue, so each side loses what the other read.
    static func sharedLinkWarning(_ node: CLIBLENode) -> String? {
        guard node.connected else { return nil }
        return "warning: \(node.label) is already connected to this Mac, probably by another app; both read the same message queue, so quit that app if messages go missing or the handshake stalls"
    }

    static func unavailableMessage(_ state: BLECentralState) -> String {
        switch state {
        case .unauthorized:
            return "Bluetooth access is not allowed for meshctl. Open System Settings > Privacy & Security > Bluetooth, allow the app you run meshctl in (Terminal, iTerm, Cursor ...), then run meshctl again."
        case .poweredOff:
            return "Bluetooth is off. Turn it on (Control Center or System Settings > Bluetooth), then run meshctl again."
        case .unsupported:
            return "this Mac has no Bluetooth LE"
        case .unknown, .resetting, .poweredOn:
            return "Bluetooth did not become ready within \(CLISession.formatSeconds(readyTimeoutSeconds)) (state: \(state.rawValue)). If macOS asked whether to allow Bluetooth, allow it and run meshctl again."
        }
    }

    static func failure(_ error: Error) -> CLIFailure {
        if case BLEError.unavailable(let state) = error { return CLIFailure(unavailableMessage(state)) }
        return CLIFailure("Bluetooth failed: \(error)")
    }

    /// nil once powered on. Everything else (lookups, scans) needs that state.
    static func waitForBluetooth(_ central: any BLECentral, env: CLIEnvironment) async -> CLIFailure? {
        let clock = env.clock
        let result = await CLIRace.run(timeoutMs: nil, clock: clock, stop: env.stop) { @Sendable () -> CLIFailure? in
            do {
                try await central.waitUntilPoweredOn(timeoutMs: CLITime.ms(readyTimeoutSeconds), clock: clock)
                return nil
            } catch {
                return failure(error)
            }
        }
        switch result {
        case .value(let failure): return failure
        case .timedOut, .interrupted: return CLIFailure("interrupted while waiting for Bluetooth")
        }
    }

    // MARK: Scanning

    struct ScanOutcome: Sendable {
        var heard = CLIBLEHeard()
        var matched: CLIBLENode?
        var failure: CLIFailure?
        var interrupted = false
    }

    /// Scans for Meshtastic nodes until `timeoutMs`, Ctrl-C, or `stopAt` returns
    /// true for an entry (as merged with what was heard before).
    static func scan(
        _ central: any BLECentral, timeoutMs: Int64, env: CLIEnvironment,
        seed: CLIBLEHeard = CLIBLEHeard(),
        stopAt: @escaping @Sendable (CLIBLENode) -> Bool = { _ in false }
    ) async -> ScanOutcome {
        let box = CLIBox(ScanOutcome(heard: seed))
        let race = await CLIRace.run(timeoutMs: timeoutMs, clock: env.clock, stop: env.stop) { @Sendable in
            do {
                for try await discovery in central.scan(services: [MeshtasticBLE.service]) {
                    var merged: CLIBLENode?
                    box.update {
                        $0.heard.add(CLIBLENode(discovery, connected: false))
                        merged = $0.heard.node(discovery.id)
                    }
                    if let merged, stopAt(merged) {
                        box.update { $0.matched = merged }
                        return
                    }
                }
            } catch {
                box.update { $0.failure = failure(error) }
            }
        }
        if case .interrupted = race { box.update { $0.interrupted = true } }
        return box.value
    }

    // MARK: Target resolution

    /// `auto`, a peripheral id, or an advertised name (exact, any case), to one node.
    /// Already-connected nodes come first: they do not advertise.
    static func resolve(
        _ target: String, scanSeconds: Double, central: any BLECentral, env: CLIEnvironment
    ) async -> Result<CLIBLENode, CLIFailure> {
        if let failure = await waitForBluetooth(central, env: env) { return .failure(failure) }
        var connected = CLIBLEHeard()
        for discovery in central.connectedPeripherals(services: [MeshtasticBLE.service]) {
            connected.add(CLIBLENode(discovery, connected: true))
        }
        let scanMs = CLITime.ms(scanSeconds)
        let window = CLISession.formatSeconds(scanSeconds)

        if target.lowercased() == "auto" {
            if connected.nodes.count > 1 { return .failure(several(connected.sorted)) }
            // Only a full scan can show that no second node is around.
            let outcome = await scan(central, timeoutMs: scanMs, env: env, seed: connected)
            if let failure = outcome.failure ?? interruptedFailure(outcome) { return .failure(failure) }
            switch outcome.heard.nodes.count {
            case 0:
                return .failure(CLIFailure(
                    "no Meshtastic node found over Bluetooth within \(window). Check that the node is on, in range and has Bluetooth enabled; a node connected to a phone stops advertising (disconnect it there). Or pass --ble <id|name>, or a longer --ble-timeout."))
            case 1:
                return .success(outcome.heard.nodes[0])
            default:
                return .failure(several(outcome.heard.sorted))
            }
        }

        if let id = BLEPeripheralID(string: target) {
            if let node = connected.node(id) { return .success(node) }
            if let known = central.knownPeripherals(ids: [id]).first(where: { $0.id == id }) {
                return .success(CLIBLENode(known, connected: false))
            }
            let outcome = await scan(central, timeoutMs: scanMs, env: env) { $0.id == id }
            if let matched = outcome.matched { return .success(matched) }
            if let failure = outcome.failure ?? interruptedFailure(outcome) { return .failure(failure) }
            return .failure(CLIFailure(
                "no Meshtastic node with id \(id) found within \(window). Ids are specific to this Mac: run 'meshctl ble-scan' to list the ones it sees."))
        }

        let wanted = target.lowercased()
        let byName: @Sendable (CLIBLENode) -> Bool = { $0.name?.lowercased() == wanted }
        let connectedMatches = connected.sorted.filter(byName)
        if connectedMatches.count == 1 { return .success(connectedMatches[0]) }
        if connectedMatches.count > 1 { return .failure(ambiguous(target, connectedMatches)) }
        let outcome = await scan(central, timeoutMs: scanMs, env: env, stopAt: byName)
        if let matched = outcome.matched { return .success(matched) }
        if let failure = outcome.failure ?? interruptedFailure(outcome) { return .failure(failure) }
        var message = "no Meshtastic node named '\(target)' found within \(window)"
        let others = connected.sorted + outcome.heard.sorted
        if others.isEmpty {
            message += "; none was heard at all (is the node on and in range?)"
        } else {
            message += "; heard instead:\n" + rows(others).map { "  " + $0 }.joined(separator: "\n")
        }
        return .failure(CLIFailure(message))
    }

    private static func interruptedFailure(_ outcome: ScanOutcome) -> CLIFailure? {
        outcome.interrupted ? CLIFailure("interrupted while looking for the node") : nil
    }

    private static func several(_ nodes: [CLIBLENode]) -> CLIFailure {
        CLIFailure(
            "several Meshtastic nodes found over Bluetooth; pass --ble <id> to choose one:\n"
                + rows(nodes).map { "  " + $0 }.joined(separator: "\n"))
    }

    private static func ambiguous(_ name: String, _ nodes: [CLIBLENode]) -> CLIFailure {
        CLIFailure(
            "several Meshtastic nodes are named '\(name)'; pass --ble <id> to choose one:\n"
                + rows(nodes).map { "  " + $0 }.joined(separator: "\n"))
    }

    // MARK: Output

    /// `<id>  <name>  <rssi> dBm  connected`, columns aligned.
    static func rows(_ nodes: [CLIBLENode]) -> [String] {
        let cells = nodes.map { n in
            [n.id.description, n.displayName ?? "-", n.rssi.map { "\($0) dBm" } ?? "-", n.connected ? "connected" : ""]
        }
        var widths = [0, 0, 0, 0]
        for row in cells {
            for (i, cell) in row.enumerated() { widths[i] = max(widths[i], cell.count) }
        }
        return cells.map { row in
            row.enumerated().map { i, cell in cell + String(repeating: " ", count: widths[i] - cell.count) }
                .joined(separator: "  ").trimmingCharacters(in: .whitespaces)
        }
    }

    static func json(_ node: CLIBLENode) -> [String: Any] {
        var object: [String: Any] = ["id": node.id.description, "connected": node.connected]
        if let name = node.name { object["name"] = name }
        if let rssi = node.rssi { object["rssi"] = rssi }
        return object
    }
}

enum CLIBLEScanCommand {
    /// Lists connected and advertising Meshtastic nodes. Finding none is not an error.
    static func run(_ o: BLEScanOptions, central: any BLECentral, env: CLIEnvironment) async -> Int32 {
        if let failure = await CLIBLE.waitForBluetooth(central, env: env) {
            env.out.err("error: \(failure.message)")
            return 1
        }
        var connected = CLIBLEHeard()
        for discovery in central.connectedPeripherals(services: [MeshtasticBLE.service]) {
            connected.add(CLIBLENode(discovery, connected: true))
        }
        env.out.err("scanning for Meshtastic nodes for \(CLISession.formatSeconds(o.durationSeconds))")
        let outcome = await CLIBLE.scan(
            central, timeoutMs: CLITime.ms(o.durationSeconds), env: env, seed: connected)
        if let failure = outcome.failure {
            env.out.err("error: \(failure.message)")
            return 1
        }
        let nodes = outcome.heard.sorted
        if o.json {
            for node in nodes { env.out.out(CLIFormat.jsonLine(CLIBLE.json(node))) }
        } else {
            for row in CLIBLE.rows(nodes) { env.out.out(row) }
        }
        if nodes.isEmpty {
            env.out.err(
                "no Meshtastic node found over Bluetooth (is it on and in range? a node connected to a phone stops advertising)")
        }
        return 0
    }
}
