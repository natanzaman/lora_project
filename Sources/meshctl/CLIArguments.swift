import Foundation
import MeshKit

struct CLIConnection: Equatable {
    /// The serial handshake deadline, and the BLE one: the first BLE connect waits
    /// for the user in the macOS pairing dialog.
    static let serialHandshakeTimeoutSeconds = 30.0
    static let bleHandshakeTimeoutSeconds = 90.0

    /// A path, or `auto` for the only port found.
    var port = "auto"
    var baud: Int?
    /// Set: Bluetooth LE instead of serial. `auto`, a peripheral id or an advertised name.
    var ble: String?
    /// How long to scan when resolving `ble`.
    var bleScanSeconds = 10.0

    /// For sessions that keep reconnecting on their own (`watch`, `record`).
    var sessionHandshakeTimeoutMs: Int64 {
        ble == nil ? SessionConfig.defaultHandshakeTimeoutMs : CLITime.ms(Self.bleHandshakeTimeoutSeconds)
    }
}

struct NodesOptions: Equatable {
    var connection = CLIConnection()
    var timeoutSeconds = 30.0
    var json = false
}

/// Development-only receipt knobs (P4-9) for the engine a crew-mode command runs. nil: the
/// `DeliveryConfig` defaults.
struct CLIReceiptKnobs: Equatable {
    var jitterMs: Int64?
    /// `--receipt-want-ack` (true) or `--receipt-no-want-ack` (false); the default is on (P4-18).
    var wantAck: Bool?
    var repeatAfterMs: Int64?
    var priority: OutgoingPriority?

    func apply(to config: inout DeliveryConfig) {
        if let jitterMs { config.receiptJitterMs = jitterMs }
        if let wantAck { config.receiptWantAck = wantAck }
        if let repeatAfterMs { config.receiptRepeatAfterMs = repeatAfterMs }
        if let priority { config.receiptPriority = priority }
    }

    var config: DeliveryConfig {
        var c = DeliveryConfig()
        apply(to: &c)
        return c
    }
}

struct SendTextOptions: Equatable {
    var connection = CLIConnection()
    var text = ""
    var to: UInt32 = MeshKit.broadcastNode
    var channel: UInt32 = 0
    var waitAckSeconds = 0.0
    var crew: CrewInvite?
    var stateDir: String?
    /// Crew mode: the text this one answers (`--reply-to !NODE:MSGID`); the reply text limit applies.
    var replyTo: Receipt?
    /// Crew mode: how long to wait for `delivered`.
    var waitSeconds = 120.0
    /// How long to wait for the node's handshake.
    var timeoutSeconds = 30.0
    /// Crew mode: how many texts to send (1...50); above 1 each is numbered `"<text> i/N"`.
    var count = 1
    /// Crew mode: seconds between the texts of a burst (0...600).
    var everySeconds = 2.0
    /// Crew mode: one JSON object per text and a summary line on stdout, nothing else.
    var json = false
    /// Crew mode: leave the texts already in the state dir alone and send only this run's.
    var noResume = false
    /// Append every packet the node hands over to this file, one JSON line each (no payloads).
    var logPackets: String?
    /// Crew mode, development only: the receipts the engine sends while this runs.
    var receiptKnobs = CLIReceiptKnobs()
}

struct WatchOptions: Equatable {
    var connection = CLIConnection()
    var json = false
    var debug = false
    var crew: CrewInvite?
    var stateDir: String?
    var durationSeconds: Double?
    /// Crew mode: mark each accepted text read this long after it arrived (0: at once). Off by default.
    var readAfterSeconds: Double?
    /// Crew mode, development only.
    var receiptKnobs = CLIReceiptKnobs()
    /// Draft 10: the operator's own personal key, friends' keys and the node registry. Set: the
    /// session attributes received packets (spec 15.4, 16.3) and `watch` prints whose they are.
    var personal: CLIPersonalKeys?
}

struct RecordOptions: Equatable {
    var connection = CLIConnection()
    var outDirectory = ""
    var durationSeconds: Double?
    var debug = false
}

struct DecodeOptions: Equatable {
    var directory = ""
    /// Optional: with the crew key, crew envelopes in the capture are opened and summarised
    /// (never their text).
    var crew: CrewInvite?
}

struct BLEScanOptions: Equatable {
    var durationSeconds = 5.0
    var json = false
}

/// `channel-psk` / `channel-name`: values for node configuration scripts.
struct CrewChannelOptions: Equatable {
    var crew: CrewInvite
}

/// `configure-node`: the crew-only layout of spec section 13 (what tools/configure-node.sh does).
struct ConfigureNodeOptions: Equatable {
    var connection = CLIConnection()
    var crew: CrewInvite
    /// Holds the BLE PIN (read from `--ble-pin-file`, never from argv); never printed.
    var node = NodeConfigOptions()
    var checkOnly = false
    var json = false
    var timeoutSeconds = 30.0
}

/// `sos`: the public-channel broadcast of spec 13.6.
struct SOSOptions: Equatable {
    var connection = CLIConnection()
    var text = ""
    var timeoutSeconds = 30.0
}

enum CLICommand: Equatable {
    case help
    case version
    case ports
    case bleScan(BLEScanOptions)
    case nodes(NodesOptions)
    case sendText(SendTextOptions)
    case watch(WatchOptions)
    case record(RecordOptions)
    case decode(DecodeOptions)
    case channelPSK(CrewChannelOptions)
    case channelName(CrewChannelOptions)
    case configureNode(ConfigureNodeOptions)
    case sos(SOSOptions)
}

/// Hand-written parser (no argument-parser dependency). Flags may come before or
/// after positionals; `--flag value` and `--flag=value` both work; `--` ends flags.
enum CLIArguments {
    static let commandNames = [
        "ports", "ble-scan", "nodes", "send-text", "watch", "record", "decode", "channel-psk", "channel-name",
        "configure-node", "sos", "help",
    ]

    static let crewFlagWarning =
        "warning: --crew is for development only: the crew key is now in the process list and your shell history. Use --crew-file PATH (or --crew-file - to read stdin)."

    static let devKeepNodePinWarning =
        "warning: --dev-keep-node-pin is for development only: the node keeps its current BLE PIN, which on a factory node is the public default anyone can guess. Use --ble-pin-file PATH."
    static let devKeepNodePinWithFileWarning =
        "warning: --dev-keep-node-pin is for development only; the PIN from --ble-pin-file is used."

    /// `warnings` collects what to print on stderr, whether or not parsing succeeds.
    static func parse(_ args: [String], warnings: inout [String]) -> Result<CLICommand, CLIUsageError> {
        do { return .success(try parseThrowing(args, warnings: &warnings)) } catch let error as CLIUsageError {
            return .failure(error)
        } catch {
            return .failure(CLIUsageError("\(error)"))
        }
    }

    // MARK: Dispatch

    private static func parseThrowing(_ args: [String], warnings: inout [String]) throws -> CLICommand {
        guard let first = args.first else { return .help }
        switch first {
        case "--help", "-h", "help": return .help
        case "--version": return .version
        default: break
        }
        let rest = Array(args.dropFirst())
        switch first {
        case "ports":
            let parsed = try scan(rest, values: [], bools: [])
            if parsed.help { return .help }
            try noPositionals(parsed, command: first)
            return .ports
        case "ble-scan":
            let parsed = try scan(rest, values: ["--duration"], bools: ["--json"])
            if parsed.help { return .help }
            try noPositionals(parsed, command: first)
            var o = BLEScanOptions()
            if let d = parsed.values["--duration"] { o.durationSeconds = try seconds("--duration", d, allowZero: false) }
            o.json = parsed.bools.contains("--json")
            return .bleScan(o)
        case "nodes":
            let parsed = try scan(rest, values: connectionValues + ["--timeout"], bools: ["--json"])
            if parsed.help { return .help }
            try noPositionals(parsed, command: first)
            var o = NodesOptions()
            o.connection = try connection(parsed)
            o.timeoutSeconds = try handshakeTimeout(parsed, o.connection)
            o.json = parsed.bools.contains("--json")
            return .nodes(o)
        case "send-text":
            return try parseSendText(rest, warnings: &warnings)
        case "watch":
            let parsed = try scan(
                rest,
                values: connectionValues + [
                    "--crew", "--crew-file", "--state-dir", "--duration", "--read-after", "--key-file", "--friend-file",
                    "--registry-file",
                ] + receiptKnobValues,
                bools: ["--json", "--debug"] + receiptKnobBools, repeatable: ["--friend-file"])
            warnIfCrewFlag(parsed, &warnings)
            if parsed.help { return .help }
            try noPositionals(parsed, command: first)
            var o = WatchOptions()
            o.connection = try connection(parsed)
            o.json = parsed.bools.contains("--json")
            o.debug = parsed.bools.contains("--debug")
            if parsed.values["--crew-file"] == "-", parsed.values["--key-file"] == "-" {
                throw CLIUsageError("--crew-file - and --key-file - cannot both read stdin")
            }
            // The crew peer's engine calls `requireCrew`, which would override the personal gate.
            if (parsed.values["--crew-file"] ?? parsed.values["--crew"]) != nil, parsed.values["--key-file"] != nil {
                throw CLIUsageError("--crew-file and --key-file cannot be used together; watch one or the other")
            }
            o.crew = try crew(parsed)
            o.personal = try CLIKeyFiles.load(
                keyFile: parsed.values["--key-file"], friendFiles: parsed.repeated["--friend-file"] ?? [],
                registryFile: parsed.values["--registry-file"])
            o.receiptKnobs = try receiptKnobs(parsed, crew: o.crew, warnings: &warnings)
            o.stateDir = parsed.values["--state-dir"]
            if o.stateDir != nil, o.crew == nil { throw CLIUsageError("--state-dir needs --crew-file") }
            if let d = parsed.values["--duration"] { o.durationSeconds = try seconds("--duration", d, allowZero: false) }
            if let r = parsed.values["--read-after"] {
                if o.crew == nil { throw CLIUsageError("--read-after needs --crew-file") }
                o.readAfterSeconds = try seconds("--read-after", r, allowZero: true)
            }
            return .watch(o)
        case "record":
            let parsed = try scan(rest, values: connectionValues + ["--out", "--duration"], bools: ["--debug"])
            if parsed.help { return .help }
            try noPositionals(parsed, command: first)
            var o = RecordOptions()
            o.connection = try connection(parsed)
            guard let out = parsed.values["--out"], !out.isEmpty else {
                throw CLIUsageError("record needs --out <DIR> (it never picks a directory for you)")
            }
            o.outDirectory = out
            o.debug = parsed.bools.contains("--debug")
            if let d = parsed.values["--duration"] { o.durationSeconds = try seconds("--duration", d, allowZero: false) }
            return .record(o)
        case "decode":
            let parsed = try scan(rest, values: ["--crew", "--crew-file"], bools: [])
            warnIfCrewFlag(parsed, &warnings)
            if parsed.help { return .help }
            guard parsed.positionals.count == 1 else { throw CLIUsageError("decode needs exactly one capture directory") }
            return .decode(DecodeOptions(directory: parsed.positionals[0], crew: try crew(parsed)))
        case "channel-psk", "channel-name":
            let parsed = try scan(rest, values: ["--crew", "--crew-file"], bools: [])
            warnIfCrewFlag(parsed, &warnings)
            if parsed.help { return .help }
            try noPositionals(parsed, command: first)
            guard let invite = try crew(parsed) else {
                throw CLIUsageError("\(first) needs --crew-file PATH (or --crew-file - to read the link from stdin)")
            }
            let o = CrewChannelOptions(crew: invite)
            return first == "channel-psk" ? .channelPSK(o) : .channelName(o)
        case "configure-node":
            return try parseConfigureNode(rest, warnings: &warnings)
        case "sos":
            let parsed = try scan(rest, values: connectionValues + ["--timeout"], bools: [])
            if parsed.help { return .help }
            guard parsed.positionals.count == 1 else {
                throw CLIUsageError(parsed.positionals.isEmpty ? "sos needs the text to send" : "sos takes one text argument (quote it)")
            }
            var o = SOSOptions()
            o.text = parsed.positionals[0]
            // Strangers can read this one: never let a crew link out on it.
            if o.text.range(of: "festymesh://", options: .caseInsensitive) != nil {
                throw CLIUsageError("the SOS text contains a crew link; it would be readable by anyone on LongFast")
            }
            let size = o.text.utf8.count
            guard (1...200).contains(size) else { throw CLIUsageError("the SOS text needs 1...200 UTF-8 bytes, this one has \(size)") }
            o.connection = try connection(parsed)
            o.timeoutSeconds = try handshakeTimeout(parsed, o.connection)
            return .sos(o)
        default:
            throw CLIUsageError("unknown command '\(first)'")
        }
    }

    static let maxBurstCount = 50
    static let maxBurstEverySeconds = 600.0

    private static func parseSendText(_ rest: [String], warnings: inout [String]) throws -> CLICommand {
        let parsed = try scan(
            rest,
            values: connectionValues + [
                "--to", "--channel", "--wait-ack", "--crew", "--crew-file", "--state-dir", "--wait", "--timeout",
                "--reply-to", "--count", "--every", "--log-packets",
            ] + receiptKnobValues,
            bools: ["--json", "--no-resume"] + receiptKnobBools)
        warnIfCrewFlag(parsed, &warnings)
        if parsed.help { return .help }
        guard parsed.positionals.count == 1 else {
            throw CLIUsageError(
                parsed.positionals.isEmpty
                    ? "send-text needs the text to send" : "send-text takes one text argument (quote it)")
        }
        var o = SendTextOptions()
        o.text = parsed.positionals[0]
        o.connection = try connection(parsed)
        o.crew = try crew(parsed)
        o.timeoutSeconds = try handshakeTimeout(parsed, o.connection)
        if let path = parsed.values["--log-packets"] {
            guard !path.isEmpty else { throw CLIUsageError("--log-packets needs a file path") }
            o.logPackets = path
        }
        o.receiptKnobs = try receiptKnobs(parsed, crew: o.crew, warnings: &warnings)
        if o.crew != nil {
            o.noResume = parsed.bools.contains("--no-resume")
            for plain in ["--to", "--channel", "--wait-ack"] where parsed.values[plain] != nil {
                throw CLIUsageError("\(plain) does not apply to crew texts (they are broadcast on the crew channel)")
            }
            o.stateDir = parsed.values["--state-dir"]
            if let w = parsed.values["--wait"] { o.waitSeconds = try seconds("--wait", w, allowZero: true) }
            if let r = parsed.values["--reply-to"] { o.replyTo = try messageRef("--reply-to", r) }
            if let c = parsed.values["--count"] {
                guard let n = Int(c), (1...maxBurstCount).contains(n) else {
                    throw CLIUsageError("--count needs a whole number from 1 to \(maxBurstCount), got '\(c)'")
                }
                o.count = n
            }
            if let e = parsed.values["--every"] {
                guard o.count > 1 else { throw CLIUsageError("--every needs --count above 1") }
                guard let v = Double(e), v.isFinite, (0...maxBurstEverySeconds).contains(v) else {
                    throw CLIUsageError("--every needs a number of seconds from 0 to \(Int(maxBurstEverySeconds)), got '\(e)'")
                }
                o.everySeconds = v
            }
            o.json = parsed.bools.contains("--json")
        } else {
            for crewOnly in ["--state-dir", "--wait", "--reply-to", "--count", "--every"] where parsed.values[crewOnly] != nil {
                throw CLIUsageError("\(crewOnly) needs --crew-file")
            }
            if parsed.bools.contains("--json") { throw CLIUsageError("--json needs --crew-file") }
            if parsed.bools.contains("--no-resume") { throw CLIUsageError("--no-resume needs --crew-file") }
            if let t = parsed.values["--to"] { o.to = try node("--to", t) }
            if let c = parsed.values["--channel"] { o.channel = try channel(c) }
            if let w = parsed.values["--wait-ack"] { o.waitAckSeconds = try seconds("--wait-ack", w, allowZero: true) }
        }
        return .sendText(o)
    }

    private static func parseConfigureNode(_ rest: [String], warnings: inout [String]) throws -> CLICommand {
        let parsed = try scan(
            rest,
            values: connectionValues + ["--crew", "--crew-file", "--layout", "--owner", "--short", "--ble-pin-file", "--timeout"],
            bools: ["--check-only", "--json", "--dev-keep-node-pin"])
        warnIfCrewFlag(parsed, &warnings)
        let keepNodePin = parsed.bools.contains("--dev-keep-node-pin")
        if keepNodePin {
            warnings.append(parsed.values["--ble-pin-file"] == nil ? devKeepNodePinWarning : devKeepNodePinWithFileWarning)
        }
        if parsed.help { return .help }
        try noPositionals(parsed, command: "configure-node")
        if let layout = parsed.values["--layout"], layout != NodeConfigLayout.crewOnly.rawValue {
            throw CLIUsageError("--layout: only 'crew-only' is supported (got '\(layout)')")
        }
        if parsed.values["--crew-file"] == "-", parsed.values["--ble-pin-file"] == "-" {
            throw CLIUsageError("--crew-file - and --ble-pin-file - cannot both read stdin")
        }
        guard let invite = try crew(parsed) else {
            throw CLIUsageError("configure-node needs --crew-file PATH (or --crew-file - to read the link from stdin)")
        }
        // Spec 13.2: check-only builds the same plan, so it needs the PIN too.
        if parsed.values["--ble-pin-file"] == nil, !keepNodePin {
            throw CLIUsageError(
                "configure-node needs --ble-pin-file PATH (or - for stdin) holding the node's new BLE PIN: 6 digits, 100000...999999, not the firmware default")
        }
        var o = ConfigureNodeOptions(crew: invite)
        o.connection = try connection(parsed)
        o.timeoutSeconds = try handshakeTimeout(parsed, o.connection)
        o.checkOnly = parsed.bools.contains("--check-only")
        o.json = parsed.bools.contains("--json")
        if let file = parsed.values["--ble-pin-file"] { o.node.blePin = try blePin(file) }
        o.node.developmentKeepNodePin = keepNodePin
        o.node.ownerLongName = parsed.values["--owner"]
        o.node.ownerShortName = parsed.values["--short"]
        do {
            try o.node.validate()
        } catch NodeConfigError.badOwnerName {
            throw CLIUsageError(
                "--owner and --short go together: long name 1...39 UTF-8 bytes, short name 1...4, no control characters, not only spaces")
        } catch let error as NodeConfigError {
            throw CLIUsageError(CLIConfigureNodeCommand.describe(error))
        }
        return .configureNode(o)
    }

    /// The PIN comes from a file (or stdin) so it stays out of `ps` and shell history.
    /// The message never contains what was read.
    private static func blePin(_ file: String) throws -> Int {
        let data: Data?
        if file == "-" {
            data = try? FileHandle.standardInput.readToEnd()
        } else {
            data = FileManager.default.contents(atPath: (file as NSString).expandingTildeInPath)
        }
        guard let data else { throw CLIUsageError("--ble-pin-file: cannot read \(file)") }
        // Spec 13.2: exactly six ASCII digits after dropping one trailing LF or CRLF;
        // no other trimming, so a sign, a space or another script's digits are refused.
        var bytes = [UInt8](data)
        if bytes.last == 0x0A {
            bytes.removeLast()
            if bytes.last == 0x0D { bytes.removeLast() }
        }
        let digits = bytes.allSatisfy { (0x30...0x39).contains($0) }
        guard bytes.count == 6, digits, let pin = Int(String(decoding: bytes, as: UTF8.self)),
              (100_000...999_999).contains(pin) else {
            throw CLIUsageError(
                "--ble-pin-file must hold exactly 6 digits from 100000 to 999999 (ASCII 0-9 only, at most one trailing line ending; the firmware drops a leading zero)")
        }
        guard pin != 123_456 else {
            throw CLIUsageError("--ble-pin-file holds the firmware's default PIN, which anyone can guess; choose another")
        }
        return pin
    }

    // MARK: Scanning

    private static let connectionValues = ["--port", "--baud", "--ble", "--ble-timeout"]

    private struct Scanned {
        var positionals: [String] = []
        var values: [String: String] = [:]
        /// Every occurrence, in order, of the flags listed as `repeatable`.
        var repeated: [String: [String]] = [:]
        var bools: Set<String> = []
        var help = false
    }

    private static func scan(
        _ args: [String], values: [String], bools: [String], repeatable: [String] = []
    ) throws -> Scanned {
        var out = Scanned()
        var i = 0
        var flagsEnded = false
        while i < args.count {
            let arg = args[i]
            i += 1
            if flagsEnded || arg == "-" || !arg.hasPrefix("-") {
                out.positionals.append(arg)
                continue
            }
            if arg == "--" {
                flagsEnded = true
                continue
            }
            if arg == "-h" || arg == "--help" {
                out.help = true
                continue
            }
            guard arg.hasPrefix("--") else {
                throw CLIUsageError("unknown flag '\(arg)' (put -- before text that starts with a dash)")
            }
            var name = arg
            var inline: String?
            if let eq = arg.firstIndex(of: "=") {
                name = String(arg[arg.startIndex..<eq])
                inline = String(arg[arg.index(after: eq)...])
            }
            if values.contains(name) {
                let value: String
                if let inline {
                    value = inline
                } else {
                    guard i < args.count else { throw CLIUsageError("flag \(name) needs a value") }
                    value = args[i]
                    i += 1
                }
                if repeatable.contains(name) {
                    out.repeated[name, default: []].append(value)
                } else {
                    out.values[name] = value
                }
            } else if bools.contains(name) {
                guard inline == nil else { throw CLIUsageError("flag \(name) takes no value") }
                out.bools.insert(name)
            } else {
                throw CLIUsageError("unknown flag '\(name)'")
            }
        }
        return out
    }

    private static func noPositionals(_ parsed: Scanned, command: String) throws {
        if let extra = parsed.positionals.first {
            // Never echo a crew link: the error text ends up in terminals and logs.
            if extra.range(of: "festymesh://", options: .caseInsensitive) != nil {
                throw CLIUsageError("unexpected crew link for \(command) (pass it with --crew-file)")
            }
            throw CLIUsageError("unexpected argument '\(extra)' for \(command)")
        }
    }

    static let receiptKnobValues = ["--receipt-jitter-ms", "--receipt-repeat-after-ms", "--receipt-priority"]
    static let receiptKnobBools = ["--receipt-want-ack", "--receipt-no-want-ack"]
    static let receiptKnobWarning =
        "warning: --receipt-* flags are development/bench knobs: they change how receipts go on the air and are not the shipped behaviour."

    /// The `--receipt-*` development knobs; each needs a crew (only a crew peer sends receipts).
    private static func receiptKnobs(_ parsed: Scanned, crew: CrewInvite?, warnings: inout [String]) throws -> CLIReceiptKnobs {
        var knobs = CLIReceiptKnobs()
        var used = false
        // `--receipt-want-ack` alone asks for the shipped default (P4-18): no bench-knob warning.
        var bench = false
        func milliseconds(_ flag: String) throws -> Int64? {
            guard let text = parsed.values[flag] else { return nil }
            guard let v = Int64(text), v >= 0, v <= 3_600_000 else {
                throw CLIUsageError("\(flag) needs whole milliseconds from 0 to 3600000, got '\(text)'")
            }
            used = true
            bench = true
            return v
        }
        knobs.jitterMs = try milliseconds("--receipt-jitter-ms")
        // 0 means off, as in the app (-ReceiptRepeatAfterMs 0): no repeat, not "repeat now".
        if let ms = try milliseconds("--receipt-repeat-after-ms"), ms > 0 { knobs.repeatAfterMs = ms }
        let ackOn = parsed.bools.contains("--receipt-want-ack")
        let ackOff = parsed.bools.contains("--receipt-no-want-ack")
        if ackOn, ackOff { throw CLIUsageError("pass --receipt-want-ack or --receipt-no-want-ack, not both") }
        if ackOn || ackOff {
            knobs.wantAck = ackOn
            used = true
            if ackOff { bench = true }
        }
        if let text = parsed.values["--receipt-priority"] {
            guard let p = OutgoingPriority(rawValue: text) else {
                throw CLIUsageError("--receipt-priority needs default, reliable or high, got '\(text)'")
            }
            knobs.priority = p
            used = true
            bench = true
        }
        if used {
            guard crew != nil else { throw CLIUsageError("the --receipt-* flags need --crew-file") }
            if bench { warnings.append(receiptKnobWarning) }
        }
        return knobs
    }

    private static func warnIfCrewFlag(_ parsed: Scanned, _ warnings: inout [String]) {
        if parsed.values["--crew"] != nil { warnings.append(crewFlagWarning) }
    }

    /// `--crew-file PATH` (`-` is stdin) keeps the key out of `ps` and shell history;
    /// `--crew LINK` is for development only.
    private static func crew(_ parsed: Scanned) throws -> CrewInvite? {
        let link = parsed.values["--crew"]
        let file = parsed.values["--crew-file"]
        if link != nil, file != nil { throw CLIUsageError("pass --crew-file or --crew, not both") }
        if let link { return try invite(link, from: "--crew") }
        guard let file else { return nil }
        let data: Data
        if file == "-" {
            guard let read = try? FileHandle.standardInput.readToEnd(), !read.isEmpty else {
                throw CLIUsageError("--crew-file -: no crew link on stdin")
            }
            data = read
        } else {
            let path = (file as NSString).expandingTildeInPath
            guard let read = FileManager.default.contents(atPath: path) else {
                throw CLIUsageError("--crew-file: cannot read \(path)")
            }
            data = read
        }
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return try invite(text, from: "--crew-file")
    }

    // MARK: Values

    private static func connection(_ parsed: Scanned) throws -> CLIConnection {
        var c = CLIConnection()
        if let target = parsed.values["--ble"] {
            for serial in ["--port", "--baud"] where parsed.values[serial] != nil {
                throw CLIUsageError("\(serial) is for serial; pass --port/--baud or --ble, not both")
            }
            guard !target.trimmingCharacters(in: .whitespaces).isEmpty else {
                throw CLIUsageError("--ble needs 'auto', a peripheral id (see ble-scan) or a node name")
            }
            c.ble = target
            if let t = parsed.values["--ble-timeout"] {
                c.bleScanSeconds = try seconds("--ble-timeout", t, allowZero: false)
            }
            return c
        }
        if parsed.values["--ble-timeout"] != nil { throw CLIUsageError("--ble-timeout needs --ble") }
        if let p = parsed.values["--port"] {
            guard !p.isEmpty else { throw CLIUsageError("--port needs a path or 'auto'") }
            c.port = p
        }
        if let b = parsed.values["--baud"] {
            guard let n = Int(b), n > 0 else { throw CLIUsageError("--baud needs a positive integer, got '\(b)'") }
            c.baud = n
        }
        return c
    }

    /// `--timeout` as given, else the default for the link.
    private static func handshakeTimeout(_ parsed: Scanned, _ connection: CLIConnection) throws -> Double {
        if let t = parsed.values["--timeout"] { return try seconds("--timeout", t, allowZero: false) }
        return connection.ble == nil
            ? CLIConnection.serialHandshakeTimeoutSeconds : CLIConnection.bleHandshakeTimeoutSeconds
    }

    private static func seconds(_ flag: String, _ text: String, allowZero: Bool) throws -> Double {
        guard let v = Double(text), v.isFinite, v >= 0, allowZero || v > 0 else {
            throw CLIUsageError("\(flag) needs \(allowZero ? "a number of seconds (0 or more)" : "a positive number of seconds"), got '\(text)'")
        }
        return v
    }

    private static func channel(_ text: String) throws -> UInt32 {
        guard let v = UInt32(text), v <= 7 else { throw CLIUsageError("--channel needs 0...7, got '\(text)'") }
        return v
    }

    /// `!1234abcd`, `0x1234abcd`, a decimal node number, or `broadcast`.
    static func node(_ flag: String, _ text: String) throws -> UInt32 {
        let bad = CLIUsageError("\(flag) needs !hex, 0xhex, a decimal node number or 'broadcast', got '\(text)'")
        if text.lowercased() == "broadcast" { return MeshKit.broadcastNode }
        var value: UInt32?
        if text.hasPrefix("!") {
            value = UInt32(text.dropFirst(), radix: 16)
        } else if text.lowercased().hasPrefix("0x") {
            value = UInt32(text.dropFirst(2), radix: 16)
        } else {
            value = UInt32(text)
        }
        guard let v = value, v != 0 else { throw bad }
        return v
    }

    /// `!NODE:MSGID` as the watch output prints it: `!` and 8 hex digits, `:`, 16 hex digits (a `0x`
    /// in front of the msgId, as the `msg` column prints it, is accepted too).
    static func messageRef(_ flag: String, _ text: String) throws -> Receipt {
        let bad = CLIUsageError("\(flag) needs !NODE:MSGID (! and 8 hex digits, a colon, 16 hex digits), got '\(text)'")
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0].hasPrefix("!") else { throw bad }
        let nodeDigits = parts[0].dropFirst()
        var msgDigits = parts[1]
        if msgDigits.lowercased().hasPrefix("0x") { msgDigits = msgDigits.dropFirst(2) }
        func isHex(_ s: Substring) -> Bool { s.allSatisfy(\.isHexDigit) }
        guard nodeDigits.count == 8, isHex(nodeDigits), msgDigits.count == 16, isHex(msgDigits),
              let node = UInt32(nodeDigits, radix: 16), let msgId = UInt64(msgDigits, radix: 16)
        else { throw bad }
        return Receipt(fromNode: node, msgId: msgId)
    }

    /// Never echoes `text`: the message names only the error, so the key stays out of terminals and logs.
    private static func invite(_ text: String, from flag: String) throws -> CrewInvite {
        do { return try CrewInvite(parsing: text) } catch {
            let id = (error as? CrewInviteError)?.rawValue ?? "unreadable"
            throw CLIUsageError("\(flag) is not a valid crew QR link (\(id))")
        }
    }
}

enum CLIUsage {
    static let text = """
        meshctl: desktop test tool for MeshKit (Meshtastic nodes over USB serial or Bluetooth LE)

        Usage:
          meshctl <command> [options]

        Commands:
          ports                      List candidate serial ports (opens nothing).
          ble-scan                   List Meshtastic nodes over Bluetooth LE (id, name, RSSI),
                                     including ones already connected to this Mac.
            --duration SECONDS         How long to scan (default 5).
            --json                     One JSON object per node.
          nodes                      Connect, handshake, print my node and the NodeDB, exit.
            --timeout SECONDS          Handshake deadline (default 30; 90 with --ble).
            --json                     One JSON object instead of a table.
          send-text "<text>"         Send a text message and report what the node says about it.
            --to !hex|decimal|broadcast  Destination (default broadcast).
            --channel N                Channel index 0...7 (default 0).
            --wait-ack SECONDS         Keep listening for the mesh ack (default 0: only the node hand-off).
            --timeout SECONDS          Handshake deadline (default 30; 90 with --ble).
            --crew-file PATH|-         Send a tracked crew text (encrypted envelope, delivery receipts),
                                       with the crew link read from PATH, or from stdin for '-'.
            --state-dir DIR            Crew mode: delivery state directory
                                       (default ~/.meshctl/<keyId>/<node>; one meshctl per directory).
            --wait SECONDS             Crew mode: wait this long for 'delivered' (default 120).
            --reply-to !NODE:MSGID     Crew mode: send the text as a reply to that message (! and 8 hex
                                       digits, a colon, 16 hex digits, as watch prints them). A reply
                                       holds at most 144 UTF-8 bytes (160 otherwise).
            --count N                  Crew mode: send N texts (1...50, default 1), numbered "<text> i/N";
                                       the longest must still fit the text limit.
            --every SECONDS            Crew mode: seconds between the texts of a burst (0...600, default 2;
                                       needs --count above 1).
            --json                     Crew mode: JSON lines on stdout, flushed as they happen: one "event":"state"
                                       line per state change of a text, one "receiptsReceived" line (with the
                                       envelope's packetId) per receipts envelope applied, then one line per
                                       text and a summary line.
            --no-resume                Crew mode: leave the texts already in the state dir alone (not sent,
                                       not changed) and send only this run's; reports how many were skipped. Starts from an
                                       empty state and discards the previous --no-resume run's state
                                       (delivery-noresume.json), which is not counted.
            --log-packets FILE         Append every packet the node hands over to FILE, one JSON line each
                                       (watch --json format; no payload bytes or text), flushed per line.
          watch                      Print every event, one line each, until Ctrl-C.
            --json                     One JSON object per line, flushed per line. In crew mode receipt
                                       envelopes also get a "receiptEnvelope" line (packetId, msg ids), and an
                                       applied one a "receiptsReceived" line (packetId).
            --debug                    Also print the node's debug log text.
            --crew-file PATH|-         Act as a crew peer: decrypt texts, send receipts.
            --state-dir DIR            Crew mode: delivery state directory.
            --key-file PATH|-          Draft 10: your own friend invite (festymesh://friend?...), read from
                                       a file or stdin. Packets from friends' nodes are decrypted and
                                       attributed to the person whose key opened them (spec 15, 16.3);
                                       a packet from a node not in the registry is dropped, and the
                                       drop counts are printed at exit.
            --friend-file PATH         A friend's invite, one per file; repeat the option (needs --key-file).
            --registry-file PATH       JSON [{"uid": "...", "nodeNum": N}]: which node belongs to which
                                       person (needs --key-file).
            --duration SECONDS         Stop after this long.
            --read-after SECONDS       Crew mode: mark each accepted text read this long after it
                                       arrived (0: at once) and send the read receipt (default: never).
          record --out DIR           Write a full capture (handshake and traffic) to DIR.
            --duration SECONDS         Stop after this long.
            --debug                    Also print the node's debug log text.
          decode DIR                 Print one summary line per message of a capture.
            --crew-file PATH|-         Also summarise crew envelopes (sender, message id, reply_to,
                                       receipt and read entries; never the text).
          channel-psk --crew-file PATH|-
                                     Print the crew channel PSK as base64:<...> (for meshtastic --ch-set psk).
          channel-name --crew-file PATH|-
                                     Print the crew channel name (fm + keyId hex).
          configure-node --crew-file PATH|- --ble-pin-file PATH|-
                                     Set the node up for the crew (layout crew-only: the crew channel
                                     alone at index 0), writing only what differs, then read it back.
                                     The node reboots once if any setting outside the channels changes.
                                     If a write fails mid-way, nothing is committed: the node is
                                     rebooted to drop the half-written settings (channels stay).
            --ble-pin-file PATH|-      Required: the fixed BLE PIN, 6 digits 100000...999999 and not
                                       the firmware default 123456, read from a file or stdin
                                       (never printed).
            --dev-keep-node-pin        Development only (warns): no PIN file; the node keeps its current
                                       PIN, which on a factory node is the public default.
            --layout crew-only         The only supported layout (default).
            --owner NAME --short NAME  Also set the owner names (together; 1...39 and 1...4 bytes).
            --check-only               Compare and report; write nothing (exit 1 if anything differs).
                                       Needs the same PIN input.
            --json                     One JSON object (setting names only, never values).
            --timeout SECONDS          Handshake deadline (default 30; 90 with --ble).
          sos "<text>"               Add the public LongFast channel, broadcast the text on it (anyone
                                     can read it), and remove the channel again.
            --timeout SECONDS          Handshake deadline (default 30; 90 with --ble).

        Crew link options:
          --crew-file PATH|-         Read the crew link (festymesh://join?...) from a file or stdin.
          --receipt-jitter-ms N | --receipt-want-ack | --receipt-no-want-ack |
          --receipt-repeat-after-ms N | --receipt-priority default|reliable|high
                                     Development only (warn; send-text and watch, need --crew-file): the
                                     receipt knobs of DeliveryConfig (jitter before a receipt goes out,
                                     want_ack on or off (default on), one repeat N ms after, the node's
                                     transmit priority).
                                     --receipt-repeat-after-ms 0 means no repeat, as in the app.
                                     Unset: the shipped defaults. --receipt-want-ack alone sets the
                                     shipped default and does not warn.
          --crew "<festymesh://...>" Development only: the key ends up in ps and shell history (warns).

        Options for every command that talks to a node:
          --port PATH|auto           Serial device (default auto: the only port found).
          --baud N                   Serial speed (default 115200).
          --ble auto|ID|NAME         Bluetooth LE instead of serial (not with --port/--baud):
                                     auto (the only Meshtastic node found), a peripheral id
                                     as ble-scan prints it, or the advertised name (exact, any case).
          --ble-timeout SECONDS      How long to scan for the --ble node (default 10).

        Bluetooth on macOS:
          Allow the app meshctl runs in (Terminal, iTerm, Cursor ...) under System Settings >
          Privacy & Security > Bluetooth. The first connect to a node with PIN pairing shows
          the macOS pairing dialog; the handshake deadline is 90 s over Bluetooth to leave time
          for it. Nodes are matched by the id that ble-scan prints, which is specific to this
          Mac (another computer or phone sees another id for the same node).

        Other:
          --help, help               This text.
          --version                  Print the MeshKit wire version.

        Exit codes: 0 ok, 1 runtime failure, 2 usage error.
        """

    static let hint = "Run 'meshctl --help' for usage."
}
