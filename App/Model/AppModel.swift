import Foundation
import MeshKit
import Observation
import UIKit

// MARK: - Surface for the views
//
// `AppModel` is the only thing views see. It holds plain values (enums and structs from
// `AppModelTypes.swift`, plus MeshKit's `Explanation`, `StatusSummary`, `ConversationItem`), never a
// MeshKit actor, and never a secret. Views read the properties and call the `async` intents.
// Properties are written by `MeshRuntime` only; a view must not assign to them.
//
// State
//   mode, isSimulated, modeBanner      Run mode. `modeBanner` is "SIMULATED NODE" in a simulated run
//                                      (nil for a real one): draw it as a ribbon. A simulated run's
//                                      SOS goes to the simulated node only (say so on the SOS sheet).
//   scanState, scanList                Pairing: `.idle/.waitingForBluetooth/.scanning/.unavailable(Explanation)`;
//                                      listings strongest first, stale ones (15 s) dropped.
//   link, linkNotice                   `.notPaired/.connecting/.handshaking/.ready/.reconnecting(attempt)/
//                                      .failed(Explanation)`. `linkProblem` explains why a reconnect keeps
//                                      failing (Bluetooth off, pairing, PIN).
//   bluetoothState, bluetoothProblem   The phone's Bluetooth radio; `bluetoothProblem` is non-nil (and says
//                                      "Bluetooth is off on this phone ..." or "Allow Bluetooth ...") while it is
//                                      off, not allowed or unsupported: show it instead of node/USB/PIN text.
//   locationDenied                     The phone's location permission is refused or restricted.
//   pairedNodeName, pairedNodeNum      The remembered node (survives relaunch).
//   crew                               nil, or name + key id (8 hex digits) + `keyLost` ("crew key lost,
//                                      join again": the Keychain no longer has the invite).
//   crewMatch                          Whether the paired node's channel 0 is this crew's (nil: unknown).
//   pinSaved                           A Bluetooth PIN is saved for the paired node (the value never is
//                                      published: `revealPIN()` returns it on request).
//   setup, setupNote                   Join flow: `.notStarted/.checking/.differences([ids])/.applying/
//                                      .restarting/.done/.failed(Explanation)/.needsRestart(Explanation)`. `setupNote` holds the
//                                      "node restarting, about a minute" text with the PIN hint, or a
//                                      remark after a restart-verified save. `setupRequested` /
//                                      `joinRequested` flip to true when a banner action wants the
//                                      Crew tab's setup or join step shown: read, act, then set false.
//   nodeNeedsSetup                     The paired node is not configured for this crew.
//   gps                                `NodeGpsState` of the paired node (`.unknown` without a ready link): drives the Crew
//                                      card line, the Map row and the Status row. Read-only, no PIN needed.
//   nodeBroadcastSecs                  The node's own position_broadcast_secs from its last dump (nil: unknown): the
//                                      Crew card's sharing note. Not the plan's value: older setups hold 600.
//   fixGpsApplyIds                     Memory only: the ids Fix GPS's check found (only if they include position.gps_mode);
//                                      `SetupSection` shows the Apply dialog and clears it. Dropped when `setup` moves
//                                      to anything else (`FixGpsRequest.surviving`), and on crew or node changes.
//   nodeCardRequested                  Flips to true when the Map row wants the Crew tab's node card: read, act,
//                                      then set false (like `setupRequested`).
//   unsavedTransactionWarning          Non-nil while a node may hold an unsaved change: show a
//                                      persistent card (with a Restart button that asks first).
//   members, myLocation, locationSource, locationPreference
//                                      Map: crew members with a position (newest first, `ping` says
//                                      whether "Where are you?" may be pressed now), my dot, which
//                                      source feeds it ("node", "phone", "none"), the user's choice.
//   conversation, textsHeldReason      Texts, oldest first; `textsHeldReason` is non-nil while a queued
//                                      text waits for the node (not connected, restarting, not set up).
//   status                             `StatusSummary` strings for the Status tab (nil before first use).
//   airtime                            `isRaised`, ping interval, and the "channel busy ..." line.
//   fieldTestMode                      The Logs section's "Field-test mode" switch (off by default; leaving a crew turns it
//                                      off). Set it with `setFieldTestMode(_:)`.
//   sos                                `.idle/.sending/.sent(channelRemoved)/.failed(Explanation)`.
//   storageSummary                     What is stored where (no values).
//   messages                           Banners for the root view (info/warning/error + Explanation +
//                                      actions). Call `perform(_:)` for an action, `dismissBanner(_:)`
//                                      for a non-persistent banner.
//
// Intents (all `@MainActor`)
//   start()                                    Once, at launch (`.task` on the root view).
//   startScan() / stopScan()                   While the pairing list is on screen.
//   pair(_ listing) / unpair()                 Switching nodes is unpair then pair.
//   savePIN(_ digits) / generatePIN()          -> Explanation? (nil: saved). Needs a paired node.
//   revealPIN() -> String?                     Only on an explicit tap; hide it again quickly.
//   createCrew(name:confirmLeaving:) / joinCrew(link:confirmLeaving:)
//                                              -> `.done`, `.needsConfirmation(unfinishedTexts)` (ask, then
//                                                 call again with `confirmLeaving: true`) or `.failed`.
//   setSendReadReceipts(_ on)                  Persisted; texts still show as read on this phone when off.
//   leaveCrew()                                Removes the invite and the crew's texts from the phone. Saved node
//                                              PINs stay (the node keeps its PIN, P3-11).
//   revealInvite() -> String?                  The invite link, for the moment the user asks. Never keep it.
//   checkNode() / applyNode(confirming:)       Check first; apply only with the ids the model is showing.
//   fixGps()                                   The Crew card's "Fix GPS": asks for the setup section and runs
//                                              `checkNode()`; the Apply dialog then follows the check. No new write.
//   applyUnconfirmedNode()                     Only from the confirmation dialog (`.needsRestart` or a node mark): restarts the node and sets it up.
//   setupBusy                                  A check/apply/restart runs: disable Unpair, Leave crew, Reconnect.
//   resetSetup()
//   send(text:replyTo:) -> SendResult          `.failed` carries the byte count for a bad length. `replyTo` is a
//                                              row's `replyRef`; a reply may hold `maxReplyTextBytes`.
//   markRead(_ item)                           The user has seen an inbound row: remembered and told to the sender once.
//   messageInfo(for:nowMs:) -> MessageInfo?    The Message info page for a row (nil: the record is gone).
//   ping(_ member) -> PingResult               "Asked", "wait N s", or the explained refusal.
//   setLocationPreference(_)
//   setFieldTestMode(_ on)                     Persisted; runs a second phone GPS next to a ready node for the accuracy lines.
//   sendSOS()                                  ONLY after the UI's confirmation. Nothing else calls it.
//   perform(_ action) / dismissBanner(_ id)
//   refresh()                                  Call every few seconds while a screen shows ages.
//   conversation(at:)                          Items as of a time, for a ticking view.
//   appDidBecomeActive() / appDidEnterBackground()   The session keeps running either way.

/// Wrapper types for the views that need constants.
extension AppModel {
    static let maxTextBytes = CrewCipher.maxTextBytes
    static let maxReplyTextBytes = CrewCipher.maxReplyTextBytes
    static let sosText = SOS.text
}

/// Holds a background task id for the expiry handler and the flush that both end it (once).
private final class BackgroundTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var id = UIBackgroundTaskIdentifier.invalid

    func store(_ id: UIBackgroundTaskIdentifier) {
        lock.withLock { self.id = id }
    }

    @MainActor func finish(on application: UIApplication) {
        let current = lock.withLock { () -> UIBackgroundTaskIdentifier in
            defer { id = .invalid }
            return id
        }
        if current != .invalid { application.endBackgroundTask(current) }
    }
}

@MainActor
@Observable
final class AppModel {
    let mode: RunMode

    var scanState: ScanState = .idle
    var scanList: [NodeListing] = []
    var link: LinkState = .notPaired
    /// What the node card shows besides the link row (P3-16): nothing, the error card, the restarting note.
    var linkNotice: LinkNotice = .none
    var bluetoothState: BLECentralState = .unknown
    var locationDenied = false
    var pairedNodeName: String?
    var pairedNodeNum: UInt32?
    var crew: CrewSummary?
    var crewMatch: Bool?
    /// Mirror of `AppState.sendReadReceipts` for the Crew tab's toggle.
    var sendReadReceipts = true
    var pinSaved = false
    /// A PIN was just generated and no Check or Apply has run since: the node cannot have it yet.
    /// Memory only; never the PIN.
    var generatedPinNotApplied = false
    var setup: SetupState = .notStarted {
        didSet {
            guard fixGpsApplyIds != nil else { return }
            var current: [String]?
            if case .differences(let ids) = setup { current = ids }
            fixGpsApplyIds = FixGpsRequest.surviving(requested: fixGpsApplyIds, currentDifferences: current)
        }
    }
    var setupNote: String?
    var setupRequested = false
    var joinRequested = false
    var nodeCardRequested = false
    /// The paired node's GPS as the phone can know it (P3-18).
    var gps: NodeGpsState = .unknown
    /// The node's own `position_broadcast_secs` (nil: unknown).
    var nodeBroadcastSecs: UInt32?
    /// Fix GPS's check found these ids, including the GPS mode: show the Apply dialog once. Memory only.
    var fixGpsApplyIds: [String]?
    var nodeNeedsSetup = false
    var unsavedTransactionWarning: StatusCard?
    /// The paired node holds an unsaved change (or the marks are unreadable): the setup section
    /// offers "Restart the node and set it up" at once.
    var pairedNodeMarked = false
    var members: [MemberInfo] = []
    var myLocation: MyLocationInfo?
    var locationSource = "none"
    var locationPreference: LocationPreference = .node
    var conversation: [ConversationItem] = []
    var textsHeldReason: String?
    var status: StatusSummary?
    var airtime = AirtimeInfo(isRaised: false, pingMinIntervalSecs: 30, line: nil)
    /// Mirror of `AppState.fieldTestMode` for the Logs section's switch.
    var fieldTestMode = false
    var sos: SOSState = .idle
    var storageSummary: [StorageItem] = []
    var messages: [Banner] = []

    /// The "Phone location is off" banner was closed: stays closed until the permission changes.
    /// Previews only: the Message info page per row id (a preview has no runtime to build it).
    @ObservationIgnored var previewInfo: [String: MessageInfo] = [:]
    @ObservationIgnored var locationBannerDismissal = LocationBannerDismissal()
    @ObservationIgnored private(set) var runtime: MeshRuntime?
    @ObservationIgnored private var ble: BLENodeDiscovery?
    @ObservationIgnored private var started = false
    /// The pairing list asked for a scan. Kept so a request made before the runtime exists (the
    /// list can appear while `start()` is still creating it) is honoured as soon as it does.
    @ObservationIgnored private var scanWanted = false

    init(mode: RunMode) {
        self.mode = mode
    }

    /// The app's one model. The Bluetooth central is created here, at launch, because iOS hands the
    /// connected node back to the central it created with the restore identifier.
    static let shared: AppModel = {
        let launch = LaunchOptions.current
        let model = AppModel(mode: launch.runMode)
        if !launch.simulated { model.ble = BLENodeDiscovery.shared(restoreIdentifier: AppServices.bleRestoreIdentifier) }
        return model
    }()

    /// Why the phone cannot use Bluetooth, nil while it can (or is still starting).
    var bluetoothProblem: Explanation? { FailureExplainer.bluetoothProblem(bluetoothState) }

    var isSimulated: Bool { mode.isSimulated }
    var modeBanner: String? { isSimulated ? "SIMULATED NODE" : nil }

    // MARK: Lifecycle

    func start() async {
        guard !started else { return }
        started = true
        let launch = LaunchOptions.current
        let services = await AppServices.make(launch: launch, ble: ble)
        let runtime = MeshRuntime(model: self, services: services)
        self.runtime = runtime
        if scanWanted { runtime.startScan() }
        await runtime.start()
        // A scan asked for during `runtime.start()` already ran; this covers one that `start()` held
        // back (it is a no-op while a scan runs or a node is connected).
        if scanWanted { runtime.startScan() }
        #if DEBUG
        if launch.fieldTest, isSimulated {
            fieldTestMode = true
            runtime.setFieldTestMode(true)
        }
        if launch.quickJoin, isSimulated { await runQuickJoin() }
        #endif
    }

    /// The session keeps running when the scene goes inactive or to the background (the
    /// `bluetooth-central` background mode). UNVERIFIED on a device.
    func appDidBecomeActive() async { await runtime?.refresh() }

    /// Not shown in the views' state: the Logs section and the Debug panel read and write the log
    /// through this one handle. nil before the runtime exists (and in previews).
    var diagnosticLog: DiagnosticLog? { runtime?.log }

    /// Scene phase changes go to the log; going to the background also writes everything waiting
    /// (and an open snapshot, marked incomplete) under a background task, so iOS lets it finish.
    func sceneDidChange(_ phase: DiagnosticScenePhase) {
        guard let log = runtime?.log else { return }
        log.record(.scenePhase(phase: phase))
        runtime?.sceneChanged(active: phase == .active)
        guard phase == .background else { return }
        let application = UIApplication.shared
        let box = BackgroundTaskBox()
        box.store(application.beginBackgroundTask(withName: "meshkit.log.flush") {
            // iOS calls this on the main thread. End the task now: a `Task` hop could run after
            // the time is up and the app is suspended.
            MainActor.assumeIsolated { box.finish(on: application) }
        })
        Task {
            await log.flush()
            box.finish(on: application)
        }
    }

    func appDidEnterBackground() {}

    // MARK: Pairing

    func startScan() {
        scanWanted = true
        runtime?.startScan()
    }

    func stopScan() {
        scanWanted = false
        runtime?.stopScan()
    }

    func pair(_ listing: NodeListing) async { await runtime?.pair(listing.id, name: listing.name) }
    func unpair() async { await runtime?.unpair() }

    // MARK: PIN

    func savePIN(_ digits: String) async -> Explanation? { await runtime?.savePIN(digits: digits) }
    func generatePIN() async -> Explanation? { await runtime?.generatePIN() }
    func revealPIN() async -> String? { await runtime?.revealPIN() }

    // MARK: Crew

    func createCrew(name: String, confirmLeaving: Bool = false) async -> CrewActionResult {
        await runtime?.createCrew(name: name, confirmLeaving: confirmLeaving) ?? .done
    }

    func joinCrew(link: String, confirmLeaving: Bool = false) async -> CrewActionResult {
        await runtime?.joinCrew(link: link, confirmLeaving: confirmLeaving) ?? .done
    }

    func leaveCrew() async { await runtime?.leaveCrew() }

    /// The Read receipts toggle: saved, shown at once, and told to the engine.
    func setSendReadReceipts(_ on: Bool) {
        sendReadReceipts = on
        guard let runtime else { return }
        Task { await runtime.setSendReadReceipts(on) }
    }
    func revealInvite() async -> String? { await runtime?.revealInvite() }

    /// The Field-test mode switch: saved, shown at once, and the second phone GPS follows.
    func setFieldTestMode(_ on: Bool) {
        fieldTestMode = on
        runtime?.setFieldTestMode(on)
    }

    // MARK: Node setup

    func checkNode() async { await runtime?.checkNode() }
    func applyNode(confirming ids: [String]) async { await runtime?.applyNode(confirmed: ids) }
    func applyUnconfirmedNode() async { await runtime?.applyUnconfirmedNode() }
    func resetSetup() { runtime?.resetSetup() }

    /// "Fix GPS": the existing Check node, with the setup section scrolled into view. When the check finds
    /// something to apply, `SetupSection` shows its usual Apply dialog; nothing is written before the user confirms.
    func fixGps() async {
        guard let runtime else { return }
        fixGpsApplyIds = nil
        setupRequested = true
        await runtime.checkNode(stage: .fixGps)
        // Only differences that include the GPS mode ask for the dialog; others stay listed on screen.
        if case .differences(let ids) = setup { fixGpsApplyIds = FixGpsRequest.idsToRequest(afterCheck: ids) }
    }

    /// A check, an apply or a node restart is running: Unpair, Leave crew and Reconnect wait.
    var setupBusy: Bool {
        switch setup {
        case .checking, .applying, .restarting: true
        default: false
        }
    }

    // MARK: Texts, pings, location, SOS

    func send(text: String, replyTo: Receipt? = nil) async -> SendResult {
        await runtime?.send(text: text, replyTo: replyTo) ?? .queued
    }

    /// An inbound row came into view while the user could see it. Safe to call again: only the first
    /// call per text does anything.
    func markRead(_ item: ConversationItem) {
        guard item.direction == .inbound, !item.isRead, let node = item.node, let runtime else { return }
        Task { await runtime.markRead(fromNode: node, msgId: item.msgId) }
    }

    func messageInfo(for item: ConversationItem, nowMs: Int64) -> MessageInfo? {
        guard let runtime else { return previewInfo[item.id] }
        return runtime.info(for: item, nowMs: nowMs)
    }

    func ping(_ member: MemberInfo) async -> PingResult {
        await runtime?.ping(member.nodeNum) ?? .wait(seconds: 0)
    }

    func setLocationPreference(_ preference: LocationPreference) async {
        await runtime?.setLocationPreference(preference)
    }

    /// Sends the fixed SOS text on the PUBLIC channel through the node. Call it only from the
    /// confirmation sheet's final button: no other code path, preview or script calls it.
    func sendSOS() async { await runtime?.sendSOS() }

    /// The user backed out of the SOS sheet without sending (logged; the sheet's Cancel calls it).
    func sosCancelled() { runtime?.log.record(.sosCancelled) }

    func refresh() async { await runtime?.refresh() }

    func conversation(at nowMs: Int64) -> [ConversationItem] {
        runtime?.timeline(nowMs: nowMs) ?? conversation
    }

    // MARK: Banners

    func perform(_ action: Banner.Action) async { await runtime?.perform(action) }

    func dismissBanner(_ id: String) {
        if messages.contains(where: { $0.id == id && $0.isClosable }), id == "location.denied" {
            locationBannerDismissal.dismiss()
        }
        messages.removeAll { $0.id == id && (!$0.isPersistent || $0.isClosable) }
    }

    // MARK: Written by the runtime

    /// `first`: a new banner goes on top, so the collapsed stack shows it (the radio being off).
    func setBanner(_ banner: Banner, first: Bool = false) {
        if let i = messages.firstIndex(where: { $0.id == banner.id }) {
            messages[i] = banner
        } else if first {
            messages.insert(banner, at: 0)
        } else {
            messages.append(banner)
        }
    }

    func removeBanner(id: String) {
        messages.removeAll { $0.id == id }
    }

    func removeBanners(prefix: String) {
        messages.removeAll { $0.id.hasPrefix(prefix) }
    }

    /// An error as a banner, through the explainer (no value of the error is shown).
    func report(_ error: Error, id: String, kind: Banner.Kind, persistent: Bool) {
        setBanner(Banner(id: id, kind: kind, explanation: FailureExplainer.explain(error), isPersistent: persistent))
    }
}

// MARK: - Previews

extension AppModel {
    /// A model with sample data and no runtime, for SwiftUI previews. Nothing real is created and
    /// every intent does nothing.
    static func preview(
        link: LinkState = .ready, simulated: Bool = false, withCrew: Bool = true
    ) -> AppModel {
        let model = AppModel(mode: simulated ? .simulated(.factory) : .real)
        model.link = link
        model.pairedNodeName = "FSTA (simulated)"
        model.pairedNodeNum = 0x51A0_0001
        if withCrew { model.crew = CrewSummary(name: "Demo crew", keyIdHex: "0badcafe", keyLost: false) }
        model.crewMatch = withCrew
        model.pinSaved = true
        model.gps = .onFix(sats: 7, fixAgeMs: 5_000)
        model.scanState = .scanning
        model.scanList = [
            NodeListing(id: "a", name: "FSTA (simulated)", rssi: -52, signalBars: 4, isSimulated: true),
            NodeListing(id: "b", name: "FSTB (simulated)", rssi: -71, signalBars: 2, isSimulated: true),
        ]
        model.members = [
            MemberInfo(
                nodeNum: 1, name: "Ari", shortName: "ARI", lat: 37.7761, lng: -122.4186, ageText: "12 s ago",
                isStale: false, hopsAway: 1, ping: .available),
            MemberInfo(
                nodeNum: 2, name: "Bo", shortName: "BO", lat: 37.7729, lng: -122.4179, ageText: "2 h ago",
                isStale: true, hopsAway: 2, ping: .waitSeconds(40)),
        ]
        model.myLocation = MyLocationInfo(lat: 37.7749, lng: -122.4194, source: "node", accuracyM: nil, ageText: "5 s ago")
        model.locationSource = "node"
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let minute: Int64 = 60_000
        let me: UInt32 = 0x51A0_0001
        let flag = ConversationItem(
            direction: .inbound, node: 1, senderName: "Ari", msgId: 1, text: "Meet at the red flag?",
            sentAtMs: now - 40 * minute, hopsAway: 1, receivedAtMs: now - 40 * minute, isRead: true)
        let onMyWay = ConversationItem(
            direction: .outbound, node: me, senderName: nil, msgId: 2, text: "On my way",
            sentAtMs: now - 38 * minute, delivery: DeliveryPresentation(label: "Delivered to 2", isFinal: true),
            tick: .read, replyRef: Receipt(fromNode: me, msgId: 2))
        let answer = ConversationItem(
            direction: .inbound, node: 2, senderName: "Bo", msgId: 3, text: "See you there, bring water",
            sentAtMs: now - 30 * minute, hopsAway: 2, receivedAtMs: now - 30 * minute,
            replyTo: Receipt(fromNode: me, msgId: 2),
            quote: Quote(senderName: nil, text: "On my way", targetId: onMyWay.id, isMine: true))
        let reply = ConversationItem(
            direction: .outbound, node: me, senderName: nil, msgId: 4, text: "Got it, the red one",
            sentAtMs: now - 5 * minute, delivery: DeliveryPresentation(label: "Delivered to 1", isFinal: true),
            replyTo: Receipt(fromNode: 1, msgId: 1),
            quote: Quote(senderName: "Ari", text: "Meet at the red flag?", targetId: flag.id, isMine: false),
            tick: .delivered, replyRef: Receipt(fromNode: me, msgId: 4))
        let failed = ConversationItem(
            direction: .outbound, node: me, senderName: nil, msgId: 5, text: "Anyone near the east gate?",
            sentAtMs: now - minute,
            delivery: DeliveryPresentation(
                label: "Failed: no receipt",
                detail: "No crew member confirmed it after 5 attempts. It may still have arrived.", isFinal: true),
            tick: .failed, replyRef: Receipt(fromNode: me, msgId: 5))
        model.conversation = [flag, onMyWay, answer, reply, failed]
        model.previewInfo = [
            onMyWay.id: MessageInfo(
                direction: .outbound, queuedAtMs: onMyWay.sentAtMs, sentAtMs: onMyWay.sentAtMs + 2_000,
                heardAtMs: onMyWay.sentAtMs + 6_000, delivery: onMyWay.delivery,
                readBy: [MessageInfo.Row(
                    node: 1, name: "Ari", deliveredAtMs: onMyWay.sentAtMs + 20_000, readAtMs: onMyWay.sentAtMs + 90_000)],
                deliveredTo: [MessageInfo.Row(node: 2, name: "Bo", deliveredAtMs: onMyWay.sentAtMs + 25_000)]),
            reply.id: MessageInfo(
                direction: .outbound, queuedAtMs: reply.sentAtMs, sentAtMs: reply.sentAtMs + 1_000,
                heardAtMs: reply.sentAtMs + 4_000, delivery: reply.delivery,
                deliveredTo: [MessageInfo.Row(node: 1, name: "Ari", deliveredAtMs: reply.sentAtMs + 15_000)],
                waiting: [MessageInfo.Row(node: 2, name: "Bo")]),
            failed.id: MessageInfo(
                direction: .outbound, queuedAtMs: failed.sentAtMs, sentAtMs: failed.sentAtMs + 1_000,
                delivery: failed.delivery,
                waiting: [MessageInfo.Row(node: 1, name: "Ari"), MessageInfo.Row(node: 2, name: "Bo")]),
            flag.id: MessageInfo(
                direction: .inbound, senderName: "Ari", sentAtMs: flag.sentAtMs - 3_000,
                receivedAtMs: flag.sentAtMs, hopsAway: 1),
            answer.id: MessageInfo(
                direction: .inbound, senderName: "Bo", sentAtMs: answer.sentAtMs - 3_000,
                receivedAtMs: answer.sentAtMs, hopsAway: 2),
        ]
        model.status = StatusSummary(
            link: "Connected", locationSource: "node", nodeName: "FSTA (simulated)", battery: "83%",
            gpsFix: "fix 5 s ago", channelUtilization: "10.0%", airUtilTx: "1.2%", hopsAway: 0,
            lastHeard: "3 s ago", crewMatch: true, crewText: "Set up for your crew")
        model.storageSummary = MeshRuntime.storageSummary(simulated: simulated)
        return model
    }
}
