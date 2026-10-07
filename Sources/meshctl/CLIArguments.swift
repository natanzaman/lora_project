import Foundation
import MeshKit

struct CLIConnection: Equatable {
    /// A path, or `auto` for the only port found.
    var port = "auto"
    var baud: Int?
}

struct NodesOptions: Equatable {
    var connection = CLIConnection()
    var timeoutSeconds = 30.0
    var json = false
}

struct SendTextOptions: Equatable {
    var connection = CLIConnection()
    var text = ""
    var to: UInt32 = MeshKit.broadcastNode
    var channel: UInt32 = 0
    var waitAckSeconds = 0.0
    var crew: CrewInvite?
    var stateDir: String?
    /// Crew mode: how long to wait for `delivered`.
    var waitSeconds = 120.0
    /// How long to wait for the node's handshake.
    var timeoutSeconds = 30.0
}

struct WatchOptions: Equatable {
    var connection = CLIConnection()
    var json = false
    var debug = false
    var crew: CrewInvite?
    var stateDir: String?
    var durationSeconds: Double?
}

struct RecordOptions: Equatable {
    var connection = CLIConnection()
    var outDirectory = ""
    var durationSeconds: Double?
    var debug = false
}

struct DecodeOptions: Equatable {
    var directory = ""
}

enum CLICommand: Equatable {
    case help
    case version
    case ports
    case nodes(NodesOptions)
    case sendText(SendTextOptions)
    case watch(WatchOptions)
    case record(RecordOptions)
    case decode(DecodeOptions)
}

/// Hand-written parser (no argument-parser dependency). Flags may come before or
/// after positionals; `--flag value` and `--flag=value` both work; `--` ends flags.
enum CLIArguments {
    static let commandNames = ["ports", "nodes", "send-text", "watch", "record", "decode", "help"]

    static func parse(_ args: [String]) -> Result<CLICommand, CLIUsageError> {
        do { return .success(try parseThrowing(args)) } catch let error as CLIUsageError { return .failure(error) } catch {
            return .failure(CLIUsageError("\(error)"))
        }
    }

    // MARK: Dispatch

    private static func parseThrowing(_ args: [String]) throws -> CLICommand {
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
        case "nodes":
            let parsed = try scan(rest, values: connectionValues + ["--timeout"], bools: ["--json"])
            if parsed.help { return .help }
            try noPositionals(parsed, command: first)
            var o = NodesOptions()
            o.connection = try connection(parsed)
            if let t = parsed.values["--timeout"] { o.timeoutSeconds = try seconds("--timeout", t, allowZero: false) }
            o.json = parsed.bools.contains("--json")
            return .nodes(o)
        case "send-text":
            return try parseSendText(rest)
        case "watch":
            let parsed = try scan(
                rest, values: connectionValues + ["--crew", "--crew-file", "--state-dir", "--duration"],
                bools: ["--json", "--debug"])
            if parsed.help { return .help }
            try noPositionals(parsed, command: first)
            var o = WatchOptions()
            o.connection = try connection(parsed)
            o.json = parsed.bools.contains("--json")
            o.debug = parsed.bools.contains("--debug")
            o.crew = try crew(parsed)
            o.stateDir = parsed.values["--state-dir"]
            if o.stateDir != nil, o.crew == nil { throw CLIUsageError("--state-dir needs --crew") }
            if let d = parsed.values["--duration"] { o.durationSeconds = try seconds("--duration", d, allowZero: false) }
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
            let parsed = try scan(rest, values: [], bools: [])
            if parsed.help { return .help }
            guard parsed.positionals.count == 1 else { throw CLIUsageError("decode needs exactly one capture directory") }
            return .decode(DecodeOptions(directory: parsed.positionals[0]))
        default:
            throw CLIUsageError("unknown command '\(first)'")
        }
    }

    private static func parseSendText(_ rest: [String]) throws -> CLICommand {
        let parsed = try scan(
            rest,
            values: connectionValues + [
                "--to", "--channel", "--wait-ack", "--crew", "--crew-file", "--state-dir", "--wait", "--timeout",
            ],
            bools: [])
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
        if let t = parsed.values["--timeout"] { o.timeoutSeconds = try seconds("--timeout", t, allowZero: false) }
        if o.crew != nil {
            for plain in ["--to", "--channel", "--wait-ack"] where parsed.values[plain] != nil {
                throw CLIUsageError("\(plain) does not apply with --crew (crew texts are broadcast on the crew channel)")
            }
            o.stateDir = parsed.values["--state-dir"]
            if let w = parsed.values["--wait"] { o.waitSeconds = try seconds("--wait", w, allowZero: true) }
        } else {
            for crewOnly in ["--state-dir", "--wait"] where parsed.values[crewOnly] != nil {
                throw CLIUsageError("\(crewOnly) needs --crew")
            }
            if let t = parsed.values["--to"] { o.to = try node("--to", t) }
            if let c = parsed.values["--channel"] { o.channel = try channel(c) }
            if let w = parsed.values["--wait-ack"] { o.waitAckSeconds = try seconds("--wait-ack", w, allowZero: true) }
        }
        return .sendText(o)
    }

    // MARK: Scanning

    private static let connectionValues = ["--port", "--baud"]

    private struct Scanned {
        var positionals: [String] = []
        var values: [String: String] = [:]
        var bools: Set<String> = []
        var help = false
    }

    private static func scan(_ args: [String], values: [String], bools: [String]) throws -> Scanned {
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
                if let inline {
                    out.values[name] = inline
                } else {
                    guard i < args.count else { throw CLIUsageError("flag \(name) needs a value") }
                    out.values[name] = args[i]
                    i += 1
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
                throw CLIUsageError("unexpected crew link for \(command) (pass it with --crew or --crew-file)")
            }
            throw CLIUsageError("unexpected argument '\(extra)' for \(command)")
        }
    }

    /// `--crew LINK` or `--crew-file PATH` (keeps the key out of `ps` and shell history).
    private static func crew(_ parsed: Scanned) throws -> CrewInvite? {
        let link = parsed.values["--crew"]
        let file = parsed.values["--crew-file"]
        if link != nil, file != nil { throw CLIUsageError("pass --crew or --crew-file, not both") }
        if let link { return try invite(link) }
        guard let file else { return nil }
        let path = (file as NSString).expandingTildeInPath
        guard let data = FileManager.default.contents(atPath: path) else {
            throw CLIUsageError("--crew-file: cannot read \(path)")
        }
        return try invite(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    // MARK: Values

    private static func connection(_ parsed: Scanned) throws -> CLIConnection {
        var c = CLIConnection()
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

    private static func invite(_ text: String) throws -> CrewInvite {
        do { return try CrewInvite(parsing: text) } catch {
            let id = (error as? CrewInviteError)?.rawValue ?? "\(error)"
            throw CLIUsageError("--crew is not a valid crew QR link (\(id))")
        }
    }
}

enum CLIUsage {
    static let text = """
        meshctl: desktop test tool for MeshKit (Meshtastic nodes over USB serial)

        Usage:
          meshctl <command> [options]

        Commands:
          ports                      List candidate serial ports (opens nothing).
          nodes                      Connect, handshake, print my node and the NodeDB, exit.
            --timeout SECONDS          Handshake deadline (default 30).
            --json                     One JSON object instead of a table.
          send-text "<text>"         Send a text message and report what the node says about it.
            --to !hex|decimal|broadcast  Destination (default broadcast).
            --channel N                Channel index 0...7 (default 0).
            --wait-ack SECONDS         Keep listening for the mesh ack (default 0: only the node hand-off).
            --timeout SECONDS          Handshake deadline (default 30).
            --crew "<festymesh://join?...>"
                                       Send a tracked crew text (encrypted envelope, delivery receipts).
            --crew-file PATH           Same, with the crew link read from a file (keeps the key out of ps).
            --state-dir DIR            Crew mode: delivery state directory
                                       (default ~/.meshctl/<keyId>/<node>; one meshctl per directory).
            --wait SECONDS             Crew mode: wait this long for 'delivered' (default 120).
          watch                      Print every event, one line each, until Ctrl-C.
            --json                     One JSON object per line.
            --debug                    Also print the node's debug log text.
            --crew "<festymesh://join?...>"
                                       Act as a crew peer: decrypt texts, send receipts.
            --crew-file PATH           Same, with the crew link read from a file.
            --state-dir DIR            Crew mode: delivery state directory.
            --duration SECONDS         Stop after this long.
          record --out DIR           Write a full capture (handshake and traffic) to DIR.
            --duration SECONDS         Stop after this long.
            --debug                    Also print the node's debug log text.
          decode DIR                 Print one summary line per message of a capture.

        Options for every command that talks to a node:
          --port PATH|auto           Serial device (default auto: the only port found).
          --baud N                   Serial speed (default 115200).

        Other:
          --help, help               This text.
          --version                  Print the MeshKit wire version.

        Exit codes: 0 ok, 1 runtime failure, 2 usage error.
        """

    static let hint = "Run 'meshctl --help' for usage."
}
