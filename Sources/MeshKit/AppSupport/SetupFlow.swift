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

// MARK: - Status cards (P3-16)

/// A status card: an expandable one-liner. The title always shows, the bullets on a tap. Text only
/// (symbols are SF Symbol names): never a PIN, key, invite or setting value.
public struct StatusCard: Sendable, Equatable {
    public enum Tone: Sendable, Equatable {
        /// Red outline, red tint.
        case error
        /// Gray outline and background.
        case note
        /// Orange outline and tint (the phone's Bluetooth).
        case warning
    }

    public var title: String
    public var bullets: [String]
    public var symbol: String
    public var tone: Tone
    /// A full-width button under the title; it only ever opens a confirmation.
    public var buttonTitle: String?
    /// Each bullet must stay on one line (shrinks a little instead of wrapping) at normal text sizes.
    public var singleLineBullets: Bool
    /// Draws a close button in the top row's left cell; the owner decides what closing does.
    public var isClosable: Bool

    public init(
        title: String, bullets: [String], symbol: String, tone: Tone, buttonTitle: String? = nil,
        singleLineBullets: Bool = false, isClosable: Bool = false
    ) {
        self.isClosable = isClosable
        self.singleLineBullets = singleLineBullets
        self.title = title
        self.bullets = bullets
        self.symbol = symbol
        self.tone = tone
        self.buttonTitle = buttonTitle
    }
}

/// Whether a card shows its bullets. Memory only.
public struct CardExpansion: Sendable, Equatable {
    public private(set) var isExpanded: Bool

    public init(isExpanded: Bool = false) { self.isExpanded = isExpanded }

    public mutating func toggle() { isExpanded.toggle() }

    /// The small hint at the card's top right.
    public var hint: String { isExpanded ? "Tap to hide" : "Tap for details" }
}

/// Whether the Setup section's "Check node" button is enabled, and the one grey line under it.
public enum SetupCheckGate {
    public enum Caption: Sendable, Equatable {
        case savePinFirst
        case restartFirst

        public var text: String {
            switch self {
            case .savePinFirst: "Save the node's Bluetooth PIN first."
            case .restartFirst: "Restart the node first (card above), then check."
            }
        }
    }

    /// No PIN saved wins (one line only); then an unsaved-change mark with no setup run busy.
    public static func evaluate(marked: Bool, busy: Bool, pinSaved: Bool) -> (enabled: Bool, caption: Caption?) {
        if !pinSaved { return (false, .savePinFirst) }
        if marked && !busy { return (false, .restartFirst) }
        return (true, nil)
    }
}

/// Whether the "This node is (not) set up for your crew" row shows. Any sign that the node's state
/// is in doubt or already reported elsewhere hides it, and so does a freshly generated PIN that no
/// Check or Apply has dealt with yet.
public enum MatchRow {
    public static func isVisible(
        crewMatch: Bool?, setupSaysMatch: Bool, needsRestart: Bool, marked: Bool,
        differencesListed: Bool, generatedPinNotApplied: Bool
    ) -> Bool {
        crewMatch != nil && !setupSaysMatch && !needsRestart && !marked && !differencesListed
            && !generatedPinNotApplied
    }
}

/// Whether the unsaved-change card's Restart button is pressable, and the one grey line under it.
/// Nothing is pressable or said while the link is not ready; the PIN line only when it is ready.
public enum RestartButtonGate {
    public static let savePinCaption = "Save the node's Bluetooth PIN first."

    public static func evaluate(linkReady: Bool, pinSaved: Bool, busy: Bool) -> (enabled: Bool, caption: String?) {
        if !linkReady { return (false, nil) }
        if !pinSaved { return (false, savePinCaption) }
        return (!busy, nil)
    }
}

/// How long the "New PIN generated" line stays, at most.
public enum GeneratedPinNotice {
    public static let text = "New PIN generated. Use \"Check node\" (below) to check and apply the new changes."
    public static let seconds: UInt64 = 20
}

public enum StatusCards {
    public static let restartButton = "Restart and set up"
    /// The setting id the node check lists when the saved PIN is not the node's.
    public static let pinSettingId = "bluetooth.fixed_pin"

    static let restartClears = "Restart clears it, then sets the node up again"
    static let restartYourself = "Or restart the node yourself, then redo the setup"

    private static func halfSaved(plural: Bool) -> String {
        "An earlier change may be half-saved on \(plural ? "each node" : "the node")"
    }

    /// This node holds an unsaved change; its Restart button opens the confirmation first.
    public static let thisNodeUnsaved = StatusCard(
        title: "Unsaved change on this node",
        bullets: [halfSaved(plural: false), restartClears, restartYourself],
        symbol: "exclamationmark.triangle.fill", tone: .error, buttonTitle: restartButton,
        singleLineBullets: true)

    /// The last 4 hex digits of a node number, lowercase, zero padded. Never the full number.
    public static func nodeTag(_ num: UInt32) -> String {
        let hex = String(num & 0xffff, radix: 16)
        return String(repeating: "0", count: 4 - hex.count) + hex
    }

    /// Tags sorted ascending, at most 3 listed, then "and N more".
    public static func nodeTags(_ nums: Set<UInt32>) -> String {
        let sorted = nums.sorted()
        let tags = sorted.prefix(3).map(nodeTag).joined(separator: ", ")
        let more = sorted.count - 3
        return more > 0 ? "\(tags) and \(more) more" : tags
    }

    /// One card per mark, for the same cases as `MarksWarning.card`; nil while a run is active or
    /// nothing is marked. Only the paired node (or unreadable marks) gets the Restart button.
    public static func unsavedChange(
        marked: Set<UInt32>, unknown: Bool, pairedNodeNum: UInt32?, pairedNodeName: String?,
        runActive: Bool
    ) -> StatusCard? {
        if runActive { return nil }
        let symbol = "exclamationmark.triangle.fill"
        if unknown {
            return StatusCard(
                title: "Some nodes may hold an unsaved change",
                bullets: ["The phone can't tell which nodes are marked", restartClears, restartYourself],
                symbol: symbol, tone: .error, buttonTitle: restartButton,
        singleLineBullets: true)
        }
        if marked.isEmpty { return nil }
        let others = marked.filter { $0 != pairedNodeNum }
        if let paired = pairedNodeNum, marked.contains(paired) {
            if others.isEmpty { return thisNodeUnsaved }
            let name = pairedNodeName ?? "this node"
            return StatusCard(
                title: "Unsaved change on \(name) and \(others.count > 1 ? "nodes" : "node") \(nodeTags(others))",
                bullets: [halfSaved(plural: true), restartClears, restartYourself],
                symbol: symbol, tone: .error, buttonTitle: restartButton,
        singleLineBullets: true)
        }
        let plural = others.count > 1
        let title = "Unsaved change on \(plural ? "nodes" : "node") \(nodeTags(others))"
        var bullets = [halfSaved(plural: plural), "Restart it yourself, then set it up again"]
        if pairedNodeNum != nil { bullets.append("Your paired node is not affected") }
        return StatusCard(
            title: title, bullets: bullets, symbol: symbol, tone: .error, singleLineBullets: true)
    }

    /// The phone's Bluetooth is off or not allowed: the explanation's title, then its detail and advice.
    public static func bluetoothProblem(_ e: Explanation, isClosable: Bool = false) -> StatusCard {
        StatusCard(
            title: e.title, bullets: (e.detail.isEmpty ? [] : [e.detail]) + e.advice,
            symbol: "antenna.radiowaves.left.and.right.slash", tone: .warning, isClosable: isClosable)
    }

    public static let cantReachNode = StatusCard(
        title: "Can't reach your node",
        bullets: [
            "Check it's switched on and nearby",
            "If it was plugged in by USB since it last started, switch it off and on",
        ],
        symbol: "powerplug.fill", tone: .error)

    public static let nodeRestarting = StatusCard(
        title: "Node restarting, about a minute",
        bullets: [
            "The node saves the change and restarts",
            "The app reconnects by itself",
            "iOS may ask for the node's new six-digit Bluetooth PIN: enter the one you set",
        ],
        symbol: "arrow.triangle.2.circlepath", tone: .note)

    /// The Check node result lists the PIN setting: the PIN saved on the phone is not the node's.
    public static func savedPinDiffers(differences: [String]) -> StatusCard? {
        guard differences.contains(pinSettingId) else { return nil }
        return StatusCard(
            title: "Saved PIN differs from the node",
            bullets: [
                "The PIN saved on this phone isn't on the node",
                "Tap Apply to write the saved PIN to the node",
                "Or enter the node's current PIN and tap Save PIN",
            ],
            symbol: "key.fill", tone: .note, singleLineBullets: true)
    }

    /// Any other failure or result as a card: the title, then the detail and each advice line as
    /// bullets (nothing dropped, so a power-cycle advice survives).
    public static func card(for explanation: Explanation, tone: StatusCard.Tone, symbol: String) -> StatusCard {
        StatusCard(
            title: explanation.title,
            bullets: (explanation.detail.isEmpty ? [] : [explanation.detail]) + explanation.advice,
            symbol: symbol, tone: tone)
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
