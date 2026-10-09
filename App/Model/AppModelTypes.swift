import Foundation
import MeshKit

// Plain value types the views see. No MeshKit actors, no secrets.

/// Which world the app runs in. `.simulated` exists only in Debug builds (launch argument
/// `-SimulatedNode`); a Release build is always `.real`.
enum RunMode: Equatable {
    case real
    case simulated(SimScenarioName)

    var isSimulated: Bool {
        if case .simulated = self { return true }
        return false
    }
}

/// `-SimScenario factory|configured|othercrew`.
enum SimScenarioName: String, Equatable {
    case factory, configured, othercrew
}

/// The link to the paired node, as one value for the Crew and Status screens.
enum LinkState: Equatable {
    case notPaired
    case connecting
    /// Connected; reading the node's configuration.
    case handshaking
    case ready
    /// The link dropped after it had worked; the session retries with backoff (1-based attempt).
    case reconnecting(attempt: Int)
    /// A pairing attempt ended: wrong PIN, node used over USB (decisions F2), out of range, Bluetooth off.
    case failed(Explanation)
}

enum ScanState: Equatable {
    case idle
    /// Bluetooth is not powered on yet (the permission prompt may be open).
    case waitingForBluetooth
    case scanning
    /// Bluetooth off, not allowed or unsupported.
    case unavailable(Explanation)
}

/// One node in the scan list.
struct NodeListing: Identifiable, Equatable {
    var id: String
    var name: String
    var rssi: Int?
    /// 0 to 4, from the RSSI (0: unknown).
    var signalBars: Int
    var isSimulated: Bool
}

struct CrewSummary: Equatable {
    var name: String
    /// The 8 hex digits of the crew key id (not secret: it is in every channel name).
    var keyIdHex: String
    /// The Keychain no longer has the invite for this crew (reinstall, restore): join again.
    var keyLost: Bool
}

/// The join flow's state machine (`checkNode`, `applyNode`).
enum SetupState: Equatable {
    case notStarted
    case checking
    /// Setting ids that differ from the crew setup, in plan order. Never values.
    case differences([String])
    case applying
    /// The node is restarting after the save (about a minute).
    case restarting
    case done
    case failed(Explanation)
    /// The node may hold an unconfirmed earlier change: only a restart-and-set-up (the discard
    /// reboot that `apply` starts with) gets it out of that state.
    case needsRestart(Explanation)
}

enum SOSState: Equatable {
    case idle
    case sending
    /// The text was queued by the node; `channelRemoved == false` also raises a warning banner.
    case sent(channelRemoved: Bool)
    case failed(Explanation)
}

/// How a "Where are you?" request stands for one member.
enum PingAvailability: Equatable {
    case available
    case waitSeconds(Int)
    case unavailable(String)
}

struct MemberInfo: Identifiable, Equatable {
    var id: UInt32 { nodeNum }
    var nodeNum: UInt32
    var name: String
    var shortName: String?
    var lat: Double
    var lng: Double
    var ageText: String
    var isStale: Bool
    var hopsAway: Int?
    var ping: PingAvailability
}

/// My own dot on the map.
struct MyLocationInfo: Equatable {
    var lat: Double
    var lng: Double
    /// "node" or "phone".
    var source: String
    var accuracyM: Double?
    var ageText: String
}

enum PingResult: Equatable {
    /// "Asked": the answer arrives as an ordinary position.
    case asked
    case wait(seconds: Int)
    case refused(Explanation)
}

enum SendResult: Equatable {
    case queued
    case failed(Explanation)
}

enum CrewActionResult: Equatable {
    case done
    /// A different crew's texts are unfinished; call again with `confirmLeaving: true` to drop them.
    case needsConfirmation(unfinishedTexts: Int)
    case failed(Explanation)
}

/// What the airtime governor decided (plan Phase 3).
struct AirtimeInfo: Equatable {
    var isRaised: Bool
    /// Seconds between two "Where are you?" requests to one member.
    var pingMinIntervalSecs: Int
    /// The Status line, nil while the channel is not busy.
    var line: String?
}

/// One line for the Status screen: what is stored where. No values.
struct StorageItem: Equatable, Identifiable {
    var id: String { title }
    var title: String
    var location: String
    var detail: String
}

/// A message the root view shows above the tabs.
struct Banner: Identifiable, Equatable {
    enum Kind: Equatable { case info, warning, error }
    enum Action: Equatable {
        /// Open the node setup (the model sets `setupRequested`).
        case setUpNode
        /// Drop the link and connect again (decisions N23).
        case reconnect
        /// Try again to remove the public SOS channel (decisions N2).
        case retryRemoval
        /// The crew key is gone: join with the invite again.
        case joinAgain
    }

    var id: String
    var kind: Kind
    var explanation: Explanation
    var actions: [Action] = []
    /// A persistent banner has no dismiss button: it goes away when its cause does.
    var isPersistent: Bool = false
    /// A close button although persistent; the model remembers the close (memory only) until the
    /// cause changes. Drawn in the compact layout: title, then short smaller lines.
    var isClosable: Bool = false
}

/// "node restarting, about a minute" and the PIN hint, shown while a setup run waits for the reboot.
enum SetupText {
    /// Shown instead of a connection failure while the node restarts after a commit (expected, no PIN value).
    static let restartingLink = Explanation(
        title: "The node is restarting",
        detail: "It saves the change and restarts, which takes up to about a minute. The app reconnects by itself; iOS may ask for the new Bluetooth PIN.",
        advice: [])
    static let restarting = "Node restarting, about a minute. iOS may ask for the node's NEW six-digit Bluetooth PIN: enter the one you set."
}

/// The fixed SOS text (decisions N4: plain text on the public channel, not a protocol).
enum SOS {
    static let text = "SOS: I need help. Sent from the Festy crew app."
}
