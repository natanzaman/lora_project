import Foundation

/// The 4c receipt bench knobs the demo app takes as Debug launch arguments (`-ReceiptJitterMs N`,
/// `-ReceiptWantAck 1`, `-ReceiptRepeatAfterMs N`, `-ReceiptPriority default|reliable|high`). Pure
/// parsing, so it can be tested here; the app only calls it in Debug builds. A nil knob keeps the
/// `DeliveryConfig` default.
public struct ReceiptKnobs: Sendable, Equatable {
    public var jitterMs: Int64?
    public var wantAck: Bool?
    public var repeatAfterMs: Int64?
    /// `-ReceiptRepeatAfterMs 0`: the repeat is switched off explicitly (it is off by default).
    public var repeatOff = false
    public var priority: OutgoingPriority?

    public init() {}

    public var isEmpty: Bool { self == ReceiptKnobs() }

    public struct Parsed: Sendable, Equatable {
        public var knobs: ReceiptKnobs
        /// One line per ignored argument.
        public var warnings: [String]
    }

    /// Largest accepted millisecond value (an hour): anything above is a typo, not an experiment.
    public static let maxMs: Int64 = 3_600_000

    public static func parse(_ arguments: [String]) -> Parsed {
        var knobs = ReceiptKnobs()
        var warnings: [String] = []

        func value(_ name: String) -> (present: Bool, value: String?) {
            guard let i = arguments.firstIndex(of: name) else { return (false, nil) }
            guard i + 1 < arguments.count, !arguments[i + 1].hasPrefix("-") else { return (true, nil) }
            return (true, arguments[i + 1])
        }
        func milliseconds(_ name: String) -> Int64? {
            let (present, raw) = value(name)
            guard present else { return nil }
            guard let raw, let ms = Int64(raw), (0...maxMs).contains(ms) else {
                warnings.append("ignored \(name) \(raw ?? "(no value)"): expected whole milliseconds 0...\(maxMs)")
                return nil
            }
            return ms
        }

        knobs.jitterMs = milliseconds("-ReceiptJitterMs")
        if let ms = milliseconds("-ReceiptRepeatAfterMs") {
            if ms == 0 { knobs.repeatOff = true } else { knobs.repeatAfterMs = ms }
        }
        let (ackPresent, ack) = value("-ReceiptWantAck")
        if ackPresent {
            switch ack?.lowercased() {
            case nil, "1", "true", "yes": knobs.wantAck = true
            case "0", "false", "no": knobs.wantAck = false
            default: warnings.append("ignored -ReceiptWantAck \(ack ?? ""): expected 1 or 0")
            }
        }
        let (priorityPresent, name) = value("-ReceiptPriority")
        if priorityPresent {
            if let name, let priority = OutgoingPriority(rawValue: name.lowercased()) {
                knobs.priority = priority
            } else {
                warnings.append("ignored -ReceiptPriority \(name ?? "(no value)"): expected default, reliable or high")
            }
        }
        return Parsed(knobs: knobs, warnings: warnings)
    }

    /// `config` with the knobs that were given.
    public func applied(to config: DeliveryConfig) -> DeliveryConfig {
        var config = config
        if let jitterMs { config.receiptJitterMs = jitterMs }
        if let wantAck { config.receiptWantAck = wantAck }
        if repeatOff { config.receiptRepeatAfterMs = nil }
        if let repeatAfterMs { config.receiptRepeatAfterMs = repeatAfterMs }
        if let priority { config.receiptPriority = priority }
        return config
    }

    /// One log line: only the knobs that were given.
    public var summary: String {
        var parts: [String] = []
        if let jitterMs { parts.append("jitterMs=\(jitterMs)") }
        if let wantAck { parts.append("wantAck=\(wantAck)") }
        if repeatOff { parts.append("repeatAfterMs=off") }
        if let repeatAfterMs { parts.append("repeatAfterMs=\(repeatAfterMs)") }
        if let priority { parts.append("priority=\(priority.rawValue)") }
        return "receipt knobs: " + (parts.isEmpty ? "defaults" : parts.joined(separator: " "))
    }
}
