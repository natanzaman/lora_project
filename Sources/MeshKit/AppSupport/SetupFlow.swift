import Foundation

/// What the app does next with a check-only report. Pure, so the mapping from the executor's
/// report to the setup card is tested without the app.
public enum SetupCheckOutcome: Sendable, Equatable {
    /// The node matches the crew setup.
    case matches
    /// These setting ids differ (never values); the user may apply them.
    case differences([String])
    /// The node may hold an unconfirmed earlier change: the only way forward is the discard
    /// reboot that `executor.apply` starts with (spec 13.4), so offer "restart the node and set it up".
    case restartAndSetUp
    /// Nothing can be done now but explain (a restart is pending, ...).
    case failed(Explanation)

    public static func outcome(for report: NodeConfigReport) -> SetupCheckOutcome {
        // A pending restart first: applying while one is open would only be refused.
        if report.transactionPending, let explanation = FailureExplainer.explain(report: report) {
            return .failed(explanation)
        }
        if report.transactionUnconfirmed { return .restartAndSetUp }
        return report.differs.isEmpty ? .matches : .differences(report.differs)
    }
}

/// A short title and one body line (the same sentence is never said twice).
public struct MarksCard: Sendable, Equatable {
    public var title: String
    public var body: String
}

/// The persistent "restart the node before setup" card. Pure text selection.
public enum MarksWarning {
    public static let restartAdvice = "use \"Restart the node and set it up\" below, or switch it off and on yourself, then set it up again."

    /// The card for the same cases as `text`, as title and body.
    public static func card(
        marked: Set<UInt32>, unknown: Bool, pairedNodeNum: UInt32?, runActive: Bool
    ) -> MarksCard? {
        if runActive { return nil }
        let advice = restartAdvice.prefix(1).uppercased() + restartAdvice.dropFirst()
        if unknown {
            return MarksCard(
                title: "Some nodes may hold an unsaved change",
                body: "The list of nodes that may hold an unsaved change could not be read, so every node counts as one. Before you set up, \(restartAdvice)")
        }
        if marked.isEmpty { return nil }
        guard let paired = pairedNodeNum else {
            return MarksCard(title: "A node may hold an unsaved change", body: advice)
        }
        if marked.contains(paired) {
            return MarksCard(title: "This node may hold an unsaved change", body: advice)
        }
        return MarksCard(
            title: "Another node may hold an unsaved change",
            body: "Switch it off and on, then set it up again. Your paired node is not affected.")
    }

    /// Whether the paired node counts as marked (the card offers its restart button at once).
    public static func pairedNodeMarked(
        marked: Set<UInt32>, unknown: Bool, pairedNodeNum: UInt32?, runActive: Bool
    ) -> Bool {
        if runActive { return false }
        if unknown { return true }
        guard let paired = pairedNodeNum else { return false }
        return marked.contains(paired)
    }

    /// nil while a run is active (an open transaction marks the node on purpose) or nothing is marked.
    /// `unknown` is the mark file being unreadable: every node counts as marked then.
    public static func text(
        marked: Set<UInt32>, unknown: Bool, pairedNodeNum: UInt32?, runActive: Bool
    ) -> String? {
        if runActive { return nil }
        if unknown {
            return "The list of nodes that may hold an unsaved change could not be read, so every node counts as one. Before you set up, \(restartAdvice)"
        }
        if marked.isEmpty { return nil }
        guard let paired = pairedNodeNum else {
            return "A node may hold an unsaved change: \(restartAdvice)"
        }
        if marked.contains(paired) {
            return "This node may hold an unsaved change: \(restartAdvice)"
        }
        return "Another node may hold an unsaved change: switch it off and on, then set it up again. Your paired node is not affected."
    }
}

/// Old-crew data after the Keychain's crew differs from the one the state file remembers.
public enum CrewSwitch {
    /// The key id whose stored data (received texts, delivery file) is stale, or nil when the
    /// stored crew is the invite's (or there was none).
    public static func staleKeyId(stored: UInt32?, inviteKeyId: UInt32) -> UInt32? {
        guard let stored, stored != inviteKeyId else { return nil }
        return stored
    }
}

/// Lets the governor see each channel-utilization reading once. The session re-publishes the own
/// node on every update (position, battery ...), carrying the same reading; only a new sample time
/// is a new reading.
public struct AirtimeSampleFilter: Sendable, Equatable {
    private var lastTimeMs: Int64?
    private var lastValue: Float?

    public init() {}

    /// `sampleTimeMs`: the own node's last-heard time. Without one, a changed value counts.
    public mutating func isNew(channelUtilization: Float?, sampleTimeMs: Int64?) -> Bool {
        guard let value = channelUtilization else { return false }
        defer { lastValue = value }
        if let time = sampleTimeMs {
            defer { lastTimeMs = time }
            return time != lastTimeMs
        }
        return value != lastValue
    }
}
