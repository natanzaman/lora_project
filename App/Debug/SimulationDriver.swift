#if DEBUG
import Foundation
import MeshKit

/// The Debug panel's hooks and the `-SimAutoScript 1` story, played on the node the app is paired
/// to. Real time (`Task.sleep`), nothing here runs in a Release build. It talks only to a
/// `SimulatedNode`; no key or PIN passes through it.
@MainActor
final class SimulationDriver {
    let world: SimulatedWorld
    let autoScript: Bool

    private var node: SimulatedNode?
    private var story: Task<Void, Never>?
    private var telemetry: Task<Void, Never>?
    private var gpsRefresh: Task<Void, Never>?
    /// `-SimGps`: the GPS scenario, set up before the session connects (a new mode shows at the next handshake).
    private let simGps = LaunchOptions.current.simGps
    /// What the telemetry loop reports as channel utilization.
    private var utilization: Float = 10
    private var textIndex = 0
    private var friendIndex = 0

    private static let phrases = [
        "Heading to the main stage", "Found the water refill spot", "Meet at the red flag?",
        "Battery low, stay close", "Great set, you should come over", "Where are you?",
    ]

    init(world: SimulatedWorld, autoScript: Bool) {
        self.world = world
        self.autoScript = autoScript
    }

    /// The runtime paired with `nodeID` (nil: unpaired). The story stops when the node goes.
    func paired(nodeID: String?) {
        stopAll()
        node = nodeID.flatMap { world.entry($0)?.node }
        if let node, let simGps { applyGps(simGps, to: node) }
    }

    /// With `off` or `nofix` nothing may set the own position (the auto script and telemetry check this).
    private var mayReportOwnPosition: Bool { simGps != .off && simGps != .nofix }

    private func applyGps(_ scenario: SimGpsName, to node: SimulatedNode) {
        switch scenario {
        case .off:
            node.setGpsMode(.disabled)
            node.clearOwnPosition()
        case .nofix:
            node.setGpsMode(.enabled)
            node.clearOwnPosition()
        case .fix:
            node.setGpsMode(.enabled)
            node.setOwnPosition(lat: 37.7749, lng: -122.4194, satsInView: 7)
            // The node keeps reporting its fix, so "fix N s ago" stays fresh.
            gpsRefresh = Task {
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 15_000_000_000)
                    if Task.isCancelled { return }
                    node.setOwnPosition(lat: 37.7749, lng: -122.4194, satsInView: 7)
                }
            }
        }
    }

    /// The node now matches the crew (setup done, or it was configured already).
    func crewConfigured() {
        guard autoScript, story == nil, let node else { return }
        story = Task { [weak self] in await self?.play(node) }
    }

    private func stopAll() {
        story?.cancel()
        story = nil
        telemetry?.cancel()
        telemetry = nil
        gpsRefresh?.cancel()
        gpsRefresh = nil
    }

    // MARK: Story

    private func play(_ node: SimulatedNode) async {
        node.autoReceipts = true
        // The first friend answers the phone's first text as a reply, so the quote shows (P3-17).
        node.replyToFirstText = "Sounds good, see you there"
        node.answerPositionRequests = true
        if mayReportOwnPosition { node.setOwnPosition(lat: 37.7749, lng: -122.4194) }
        startTelemetry(node)
        var tick = 0
        var secondsOfStory = 0
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            secondsOfStory += 5
            tick += 1
            // Small moves, a few metres each.
            let friend = SimulatedWorld.friends[tick % SimulatedWorld.friends.count]
            let base = friend.position ?? .init(lat: 37.7749, lng: -122.4194)
            let dx = Double((tick * 7) % 11 - 5) * 0.00004
            let dy = Double((tick * 5) % 9 - 4) * 0.00004
            node.moveFriend(friend.nodeNum, to: base.lat + dx, base.lng + dy)
            if secondsOfStory % 20 == 0 { sendFriendText(node) }
            // Busy mesh from 90 s for 60 s, then quiet.
            utilization = (90..<150).contains(secondsOfStory) ? 40 : 10
        }
    }

    private func startTelemetry(_ node: SimulatedNode) {
        telemetry?.cancel()
        telemetry = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                node.setOwnTelemetry(
                    battery: 83, voltage: 3.9, channelUtilization: self.utilization, airUtilTx: 1.2)
                // The node keeps reporting its fix, so "fix N s ago" stays fresh.
                if self.autoScript, self.mayReportOwnPosition { node.setOwnPosition(lat: 37.7749, lng: -122.4194) }
                try? await Task.sleep(nanoseconds: 15_000_000_000)
            }
        }
    }

    /// `heldMs` > 0: the friend sent it that long ago and it only reaches this phone now (a text held
    /// back on the mesh), so the bubble shows the sent time and an "arrived" time.
    private func sendFriendText(_ node: SimulatedNode, heldMs: Int64 = 0) {
        let friend = SimulatedWorld.friends[friendIndex % SimulatedWorld.friends.count]
        friendIndex += 1
        let text = Self.phrases[textIndex % Self.phrases.count]
        textIndex += 1
        let sentAtMs = heldMs > 0 ? Int64(Date().timeIntervalSince1970 * 1000) - heldMs : nil
        node.receiveText(from: friend.nodeNum, text: text, sentAtMs: sentAtMs)
    }

    // MARK: Panel hooks

    func simFriendText() {
        guard let node else { return }
        sendFriendText(node)
    }

    func simHeldFriendText() {
        guard let node else { return }
        sendFriendText(node, heldMs: 360_000)
    }

    func simBusyMesh(on: Bool) {
        guard let node else { return }
        utilization = on ? 40 : 10
        if telemetry == nil { startTelemetry(node) } else {
            node.setOwnTelemetry(battery: 83, voltage: 3.9, channelUtilization: utilization, airUtilTx: 1.2)
        }
    }

    func simDropLink() { node?.dropLink() }

    func simRestartNode() { node?.restart(.dropLink) }

    func simAutoReceipts(on: Bool) { node?.autoReceipts = on }

    /// The F4 setup: direct packets to Ari are answered with `NO_CHANNEL` two seconds later.
    func armRekeyedFriend() -> UInt32? {
        guard let node else { return nil }
        let friend = SimulatedWorld.friendAri.nodeNum
        node.failDirectPacketsWithNoChannel(for: friend, after: 2_000)
        return friend
    }
}
#endif
