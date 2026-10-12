import Foundation

/// File names and the small time arithmetic behind them. Rolling segments are one per UTC
/// hour (`log-YYYYMMDD-HH.jsonl`); snapshots are `incident-<wallMs>-<trigger>.jsonl`.
enum DiagnosticFiles {
    static let hourMs: Int64 = 3_600_000
    static let dayMs: Int64 = 86_400_000

    // MARK: Rolling segments

    static func segmentName(wallMs: Int64) -> String {
        let ms = max(0, wallMs)
        let days = ms / dayMs
        let hour = ms % dayMs / hourMs
        let (y, m, d) = civil(fromDays: days)
        return "log-" + pad(y, 4) + pad(m, 2) + pad(d, 2) + "-" + pad(hour, 2) + ".jsonl"
    }

    /// The start of the hour a segment covers, from its name; nil for any other file.
    static func segmentStartMs(name: String) -> Int64? {
        let b = Array(name.utf8)
        // log-YYYYMMDD-HH.jsonl
        guard name.hasPrefix("log-"), name.hasSuffix(".jsonl"), b.count == 4 + 8 + 1 + 2 + 6, b[12] == 0x2D,
            let y = Int64(String(decoding: b[4..<8], as: UTF8.self)),
            let m = Int64(String(decoding: b[8..<10], as: UTF8.self)),
            let d = Int64(String(decoding: b[10..<12], as: UTF8.self)),
            let h = Int64(String(decoding: b[13..<15], as: UTF8.self)),
            (1...12).contains(m), (1...31).contains(d), (0...23).contains(h)
        else { return nil }
        return daysFromCivil(y, m, d) * dayMs + h * hourMs
    }

    // MARK: Snapshots

    static func snapshotName(wallMs: Int64, trigger: DiagnosticCode) -> String {
        "incident-\(max(0, wallMs))-\(trigger.rawValue).jsonl"
    }

    /// (wall time of the trigger, trigger code) from a snapshot file name.
    static func parseSnapshotName(_ name: String) -> (wallMs: Int64, trigger: String)? {
        guard name.hasPrefix("incident-"), name.hasSuffix(".jsonl") else { return nil }
        let middle = name.dropFirst("incident-".count).dropLast(".jsonl".count)
        guard let dash = middle.firstIndex(of: "-"), let wall = Int64(middle[..<dash]) else { return nil }
        let trigger = String(middle[middle.index(after: dash)...])
        guard DiagnosticCode.isValid(trigger) else { return nil }
        return (wall, trigger)
    }

    // MARK: Civil dates (proleptic Gregorian, days since 1970-01-01)

    static func civil(fromDays days: Int64) -> (Int64, Int64, Int64) {
        let z = days + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365
        let y = yoe + era * 400
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let d = doy - (153 * mp + 2) / 5 + 1
        let m = mp < 10 ? mp + 3 : mp - 9
        return (m <= 2 ? y + 1 : y, m, d)
    }

    static func daysFromCivil(_ year: Int64, _ month: Int64, _ day: Int64) -> Int64 {
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let doy = (153 * (month > 2 ? month - 3 : month + 9) + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }

    private static func pad(_ value: Int64, _ width: Int) -> String {
        let digits = String(value)
        return String(repeating: "0", count: max(0, width - digits.count)) + digits
    }
}

/// The events of the last few minutes, oldest first, bounded by age (against the newest event)
/// and count. A head index instead of `removeFirst`, so an append stays cheap.
struct DiagnosticEventWindow {
    private var items: [DiagnosticEvent] = []
    private var head = 0

    var events: ArraySlice<DiagnosticEvent> { items[head...] }

    mutating func append(_ event: DiagnosticEvent, beforeMs: Int64, cap: Int) {
        items.append(event)
        while head < items.count - 1,
            event.monoMs - items[head].monoMs > beforeMs || items.count - head > cap {
            head += 1
        }
        if head >= 1024, head * 2 >= items.count {
            items.removeFirst(head)
            head = 0
        }
    }

    mutating func removeAll() {
        items.removeAll()
        head = 0
    }
}
