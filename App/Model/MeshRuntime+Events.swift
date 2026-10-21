import CoreLocation
import Foundation
import MeshKit
import UIKit

// MeshKit streams in, `AppModel` state out.

extension MeshRuntime {
    // MARK: Client events

    /// One pump over the client's events, read in their order on the main actor.
    func startEvents() async {
        guard eventTask == nil else { return }
        let events = await client.events()
        eventTask = Task { [weak self] in
            for await event in events {
                guard let self, !Task.isCancelled else { return }
                await self.handle(clientEvent: event)
            }
        }
    }

    func handle(clientEvent event: MeshClientEvent) async {
        switch event {
        case .snapshot(let snapshot):
            // Subscribed before `start`: the launch has loaded everything else the snapshot holds.
            crewGate.observe(snapshot: snapshot)
        case .link(let link):
            await handle(link: link)
        case .pairingFailed(let failure):
            await handle(pairingFailure: failure)
        case .pairingChanged(let pairing, let epoch):
            // `DemoPairingStore` puts it into `appState` (one writer); here only the crew switch.
            if let change = crewGate.observe(pairingChanged: pairing, crewEpoch: epoch) {
                await reachedCrewSwitch(change)
            }
        case .crewKeyLost(let crewName):
            model.setBanner(Banner(
                id: "crew.keyLost", kind: .error,
                explanation: Explanation(
                    title: "Crew key lost",
                    detail: "This phone no longer has the key for the crew \"\(crewName ?? "")\". It cannot read or send crew messages until you join again.",
                    advice: ["Ask a crew member to show their invite, then join again"]),
                actions: [.joinAgain], isPersistent: true))
        case .storageFailed(let file, let operation, let code):
            log.record(.storageFailure(file: file, operation: operation, code: code))
        case .session(let sessionEvent):
            guard let ctx = await currentContext() else { return }
            await handle(sessionEvent, ctx)
        case .sender(let senderEvent):
            guard let ctx = await currentContext() else { return }
            handle(senderEvent: senderEvent, ctx)
        case .delivery(let update, let epoch):
            // `handle(_:)` does not await: the one check holds for all it writes.
            guard crewGate.accept(epoch) else { return }
            handle(update)
        case .nodeConfig(let status):
            guard let ctx = await currentContext() else { return }
            await handle(executorStatus: status, ctx)
        case .connectGuard(let guardEvent, let epoch):
            guard crewGate.accept(epoch) else { return }
            guard let ctx = await currentContext() else { return }
            await handle(guardEvent: guardEvent, ctx, crewEpoch: epoch)
        case .keysChanged:
            // Draft 10 keys: the demo starts the client in Draft 9 mode and holds none.
            break
        }
    }

    /// The context of the client's current pairing, made from the session and executor the client
    /// hands out when the first event of a pairing arrives. `checkSession` (the `.connecting` that
    /// opens every pairing): a new pairing replaces a context made for an older session.
    func currentContext(checkSession: Bool = false) async -> RuntimeContext? {
        if let ctx = context, !checkSession { return ctx }
        guard let session = await client.currentSession(), let executor = await client.currentExecutor(),
              await client.currentSession() === session
        else { return context }
        if let ctx = context, ctx.session === session { return ctx }
        let ctx = RuntimeContext(
            nodeID: pairAttempt ?? appState.pairing.pairedPeripheralId ?? "", session: session, executor: executor,
            firstHandshakePending: pairAttempt != nil)
        context = ctx
        // Each pairing starts at the normal airtime level, as its fresh governor does.
        await client.setRetryLimits(ctx.retryLimits)
        // Once the pairing's session exists the location selector is rebuilt on it.
        Task { await self.restartLocation() }
        return ctx
    }

    func handle(link: MeshClientLink) async {
        switch link {
        case .notPaired:
            await dropContext()
            // A failed pairing keeps its explanation on screen, and the unpair that `pair()` runs
            // first is not "not paired" to the user.
            if case .failed = model.link { return }
            if pairAttempt == nil { model.link = .notPaired }
        case .connecting:
            _ = await currentContext(checkSession: true)
            model.link = .connecting
        case .handshaking:
            model.link = .handshaking
        case .ready:
            model.link = .ready
        case .reconnecting(let attempt):
            model.link = .reconnecting(attempt: attempt)
        }
    }

    /// A pairing attempt (or the reconnect to the saved node at launch) did not get a node.
    func handle(pairingFailure failure: MeshPairingFailure) async {
        // An older attempt's failure (the user picked another node meanwhile) is not this one's.
        guard failure.nodeID == (pairAttempt ?? appState.pairing.pairedPeripheralId) else { return }
        let firstPairing = pairAttempt == failure.nodeID
        if firstPairing { pairAttempt = nil }
        if failure.nodeNotFound {
            if firstPairing {
                log.record(.pairingFailed(code: failure.code))
                model.link = .failed(Explanation(
                    title: "Node not found", detail: "This node is not known to the phone any more.",
                    advice: ["Scan again and pick it from the list"]))
                #if DEBUG
                services.driver?.paired(nodeID: nil)
                #endif
            } else {
                // The client keeps the saved node: it may come back.
                model.link = .failed(Explanation(
                    title: "Node not found", detail: "The saved node is not known to this phone any more.",
                    advice: ["Forget the node and pair again"]))
            }
            return
        }
        // A first connect that failed ended the attempt (wrong PIN, a node used over USB, out of
        // range); the client has stopped it and saved nothing.
        log.record(.pairingFailed(code: failure.code))
        context = nil
        linkErrorTask?.cancel()
        linkErrorTask = nil
        updateFieldTest()
        resetNodeDerivedState()
        model.link = .failed(failureExplanation(failure))
        #if DEBUG
        services.driver?.paired(nodeID: nil)
        #endif
        await restartLocation()
        await refreshStatus()
    }

    /// Why the first connect did not work, in words (decisions F2: a node used over USB refuses
    /// pairing), from the same facts the client's `code` is picked from.
    func failureExplanation(_ failure: MeshPairingFailure) -> Explanation {
        if let error = failure.error { return FailureExplainer.explain(error) }
        if failure.handshakeTimedOut {
            return Explanation(
                title: "The node did not answer",
                detail: "The node connected but did not send its settings in time.",
                advice: ["Check the node is switched on and in range", FailureExplainer.pairingAdvice])
        }
        return FailureExplainer.explain(TransportError.connectFailed(""))
    }

    // MARK: Session

    func handle(_ event: SessionEvent, _ ctx: RuntimeContext) async {
        guard context === ctx else { return }
        // Through the mapper: `.log` text and node names never reach the log.
        // A link-down while a setup stage restarts the node is the plan, not an error.
        log.record(DiagnosticMapper.kinds(for: event, expectedRestart: restartWindow.openStage))
        // What the mapper leaves out: my node's stats, the transmit queue, every packet heard.
        log.record(fieldTracker.kinds(for: event, nowMs: clock.nowMs()))
        scheduleQueueFlush()
        if case .state(.ready) = event { restartWindow.sessionReady() }
        switch event {
        case .state(let state):
            ctx.sessionState = state
            updateFieldTest()
            // A first connect that fails ends the attempt: the client's `.pairingFailed` follows.
            if case .waitingToReconnect = state, ctx.firstHandshakePending { return }
            if case .waitingToReconnect(let attempt) = state {
                if ctx.linkDownSinceMs == nil { ctx.linkDownSinceMs = clock.nowMs() }
                ctx.lastReconnectAttempt = max(1, attempt)
            }
            if case .ready = state { ctx.linkDownSinceMs = nil }
            if case .stopped = state { ctx.linkDownSinceMs = nil }
            updateLinkProblem(ctx)
            await refreshStatus()
        case .handshakeComplete(let summary):
            ctx.myNum = summary.nodeNum
            ctx.myNode = summary
            ctx.firstHandshakePending = false
            if pairAttempt == ctx.nodeID { pairAttempt = nil }
            // The client saves the node (id, name, number) through `DemoPairingStore`.
            model.linkNotice = .none
            // The client's table, kept from the session's node events: no fetch from the session.
            let list = await client.nodes()
            guard context === ctx else { return }
            ctx.nodes = Dictionary(list.map { ($0.num, $0) }, uniquingKeysWith: { _, new in new })
            applyNodes(ctx)
            await refreshPinState()
            await refreshStatus()
        case .nodeUpdated(let node):
            ctx.nodes[node.num] = node
            applyNodes(ctx)
        case .nodesReloaded(let nodes):
            ctx.nodes = Dictionary(nodes.map { ($0.num, $0) }, uniquingKeysWith: { _, new in new })
            applyNodes(ctx)
        case .position(let position):
            // The node event before it already put the position in the table (R5).
            applyNodes(ctx)
            if position.nodeNum == ctx.myNum { sampleAccuracy(node: position, ctx) }
        case .note, .packet, .queueStatus, .debugText, .log:
            break
        }
    }

    /// What the node card says about a lost link (P3-15, P3-16). The restarting note only while an
    /// apply or restart-and-set-up is running (the node restarts after the commit, on purpose). Any
    /// other lost link is an ordinary reconnect: the error card comes through `LinkRowPolicy` once
    /// the link has been down `LinkErrorGate.errorAfterMs` (and not just after Bluetooth turned on).
    func updateLinkProblem(_ ctx: RuntimeContext) {
        guard context === ctx else { return }
        linkErrorTask?.cancel()
        linkErrorTask = nil
        guard let down = ctx.linkDownSinceMs else {
            model.linkNotice = .none
            return
        }
        if ctx.applyRunning {
            model.linkNotice = .nodeRestarting
            return
        }
        let row = LinkRowPolicy.decide(
            nowMs: clock.nowMs(), linkDownSinceMs: down, bluetoothOnSinceMs: bluetoothOnSinceMs,
            phase: LinkPhase(session: ctx.sessionState))
        model.linkNotice = row == .errorCard ? .unreachable : .none
        let wait = LinkErrorGate.msUntilDue(
            nowMs: clock.nowMs(), linkDownSinceMs: down, bluetoothOnSinceMs: bluetoothOnSinceMs) ?? 0
        guard wait > 0 else { return }
        linkErrorTask = Task { [weak self] in
            try? await self?.clock.sleep(forMs: wait)
            guard let self, !Task.isCancelled else { return }
            self.updateLinkProblem(ctx)
        }
    }

    private func applyNodes(_ ctx: RuntimeContext) {
        if let me = ctx.nodes.values.first(where: { $0.isMe }) ?? ctx.myNum.flatMap({ ctx.nodes[$0] }) {
            feedAirtime(ctx, me: me)
        }
        refreshMembers()
        rebuildConversation()
        Task { await self.refreshStatus() }
    }

    // MARK: Airtime

    /// On every own-node update the governor sees the channel utilization; a level change retunes the
    /// engine's retries. The node's position interval is NOT written (it needs a spec decision).
    private func feedAirtime(_ ctx: RuntimeContext, me: MeshNode) {
        let isNewSample = ctx.airtimeSamples.isNew(
            channelUtilization: me.channelUtilization, sampleTimeMs: me.lastHeardMs)
        let decision = isNewSample
            ? ctx.governor.update(channelUtilizationPercent: me.channelUtilization, nowMs: clock.nowMs())
            : ctx.governor.decision
        if decision.level != ctx.airtimeLevel {
            ctx.airtimeLevel = decision.level
            ctx.retryLimits = decision.retryLimits
            let client = client
            Task { await client.setRetryLimits(decision.retryLimits) }
        }
        let secs = Int(decision.positionBroadcastSecs)
        model.airtime = AirtimeInfo(
            isRaised: decision.level == .raised, pingMinIntervalSecs: Int(decision.pingMinIntervalMs / 1000),
            line: decision.level == .raised
                ? "channel busy: the node's position interval would be raised to \(secs) s (NOT applied yet: it needs a spec decision, see decisions.md)"
                : nil)
    }

    // MARK: Executor

    func handle(executorStatus status: NodeConfigStatus, _ ctx: RuntimeContext) async {
        guard context === ctx else { return }
        log.record(DiagnosticMapper.kind(for: status))
        ctx.executorStatus = status
        markedNodes = status.markedNodes
        publishMarks()
        if ctx.applyRunning {
            model.setup = status.nodeRestarting ? .restarting : .applying
            model.setupNote = status.nodeRestarting ? SetupText.restarting : nil
        }
        await refreshStatus()
    }

    /// `crewEpoch`: the event's stamp, checked again (without raising the gate) after every await,
    /// before anything is written to the model.
    func handle(guardEvent event: NodeConfigGuardEvent, _ ctx: RuntimeContext, crewEpoch: Int) async {
        guard context === ctx, crewGate.isCurrent(crewEpoch) else { return }
        log.record(DiagnosticMapper.kinds(for: event))
        switch event {
        case .removed:
            model.setBanner(Banner(
                id: "guard.removed", kind: .info,
                explanation: Explanation(
                    title: "Removed an extra channel",
                    detail: "Your node had a channel besides the crew channel (left over from an SOS). It was removed.")))
            model.removeBanner(id: "sos.channel")
        case .notConfiguredForCrew:
            // Decisions N23: a dump that lost its slot-0 frame keeps the send gate shut, and looks
            // like "not configured". So the first time on a connection the banner also offers
            // Reconnect; if it shows again after that, the node is blamed.
            let holds = await ctx.session.crewMatchHolds()
            // Another pairing meanwhile: not this guard's to report. A crew switch is read later by
            // the pump, and its `resetCrewNodeState` clears anything written here for the old crew.
            guard context === ctx, crewGate.isCurrent(crewEpoch) else { return }
            if holds == true { return }
            model.nodeNeedsSetup = true
            let base = FailureExplainer.explain(NodeConfigError.notConfiguredForCrew)
            if reconnectOfferedFor != ctx.nodeID {
                reconnectOfferedFor = ctx.nodeID
                model.setBanner(Banner(
                    id: "node.notConfigured", kind: .warning,
                    explanation: Explanation(
                        title: base.title, detail: base.detail,
                        advice: ["If you just set this node up, try Reconnect first: its settings may have been read incompletely"]
                            + base.advice),
                    actions: [.reconnect, .setUpNode], isPersistent: true))
            } else {
                model.setBanner(Banner(
                    id: "node.notConfigured", kind: .warning, explanation: base,
                    actions: [.setUpNode], isPersistent: true))
            }
        case .failed(let error):
            model.setBanner(Banner(
                id: "guard.failed", kind: .error, explanation: FailureExplainer.explain(error)))
        }
    }

    // MARK: Packet results (decisions F4)

    func handle(senderEvent event: PacketSenderEvent, _ ctx: RuntimeContext) {
        guard context === ctx else { return }
        log.record(DiagnosticMapper.kinds(for: event))
        guard case .result(let packetId, let outcome) = event,
              var watched = ctx.watched[packetId] else { return }
        let now = clock.nowMs()
        switch outcome {
        case .handedToNode:
            watched.handedOffAtMs = now
            ctx.watched[packetId] = watched
        case .failed(let code, let name):
            ctx.watched[packetId] = nil
            let seconds = watched.handedOffAtMs.map { Double(now - $0) / 1000 }
            if let explanation = FailureExplainer.explainPacketFailure(
                code: code, name: name, wasDirect: true, secondsAfterHandOff: seconds)
            {
                model.setBanner(Banner(id: "packet.\(watched.node)", kind: .warning, explanation: explanation))
            }
        case .heardOnMesh, .rejectedByNode, .tooLarge, .linkLost:
            ctx.watched[packetId] = nil
        }
    }

    // MARK: Delivery

    func handle(_ update: DeliveryUpdate) {
        // A roster announce carries one member, not a count, so no member count is passed.
        log.record(outboundTracker.kinds(for: update))
        switch update {
        case .record(.outbound(let message)) where !message.isEvent:
            outbound[message.msgId] = message
            if outbound.count > 400 {
                // Keep the newest; the engine prunes its own table the same way.
                let keep = outbound.values.sorted { $0.sentAtMs > $1.sentAtMs }.prefix(300)
                outbound = Dictionary(keep.map { ($0.msgId, $0) }, uniquingKeysWith: { a, _ in a })
            }
            rebuildConversation()
        case .record(.incomingText(let text)):
            if appState.record(text) {
                persistState()
                rebuildConversation()
            }
        case .memberHeard(let node, let atMs):
            // Saved only for a new node or a move of a minute: not on every receipt.
            let before = appState.memberLastHeard[node]
            if appState.recordMember(node: node, atMs: atMs) {
                if before == nil || atMs - (before ?? 0) >= 60_000 { persistState() }
                rebuildConversation()
            }
        case .roster, .dropped, .receiptsSent, .receiptsReceived, .receiptsRequeued, .friendProfile:
            // `.friendProfile` (Draft 10 roster) is festy's: the demo app has no friends yet.
            break
        case .record(.outbound), .record(.incomingEvent):
            // The demo app sends and shows no events (festy does).
            break
        }
    }

    // MARK: Presentation

    func nameFor(_ node: UInt32) -> String? {
        guard let user = context?.nodes[node]?.user else { return nil }
        if !user.longName.isEmpty { return user.longName }
        return user.shortName.isEmpty ? nil : user.shortName
    }

    /// The other crew members the phone knows (the Status tab's rows).
    func crewRows(nowMs: Int64) -> [CrewMemberRow] {
        guard let ctx = context else { return [] }
        return CrewMemberRow.rows(
            nodes: Array(ctx.nodes.values), myNodeNum: ctx.myNum, nowMs: nowMs, nameFor: { self.nameFor($0) })
    }

    func refreshMembers() {
        guard let ctx = context else {
            model.members = []
            return
        }
        let now = clock.nowMs()
        let rows = crewRows(nowMs: now)
        model.members = rows.map { row in
            MemberInfo(
                nodeNum: row.nodeNum, name: row.name, shortName: row.shortName, lat: row.lat, lng: row.lng,
                ageText: row.ageText, isStale: row.isStale, hopsAway: row.hopsAway,
                ping: pingAvailability(row.nodeNum, ctx, nowMs: now))
        }
    }

    /// Without taking a turn: the gate is a value type, so a copy answers "would this be allowed".
    func pingAvailability(_ node: UInt32, _ ctx: RuntimeContext, nowMs: Int64) -> PingAvailability {
        guard case .ready = ctx.sessionState else { return .unavailable("The node is not connected") }
        if model.crewMatch == false { return .unavailable("This node is not set up for your crew") }
        if ctx.executorStatus.nodeRestarting { return .unavailable("The node is restarting") }
        var probe = ctx.pingGate
        switch probe.allow(nodeNum: node, nowMs: nowMs, minIntervalMs: ctx.governor.decision.pingMinIntervalMs) {
        case .allowed: return .available
        case .wait(let until): return .waitSeconds(Int(((until - nowMs) + 999) / 1000))
        }
    }

    /// Nodes that sent this phone an authenticated crew envelope in the last 12 h (not NodeDB-only ones).
    func knownMembers(nowMs: Int64) -> Set<UInt32> {
        ConversationTimeline.knownMembers(
            lastHeard: appState.memberLastHeard, myNodeNum: appState.pairing.pairedNodeNum, nowMs: nowMs)
    }

    /// Items as of `nowMs` (relative times, retry countdowns).
    func timeline(nowMs: Int64) -> [ConversationItem] {
        ConversationTimeline.items(
            outbound: Array(outbound.values), incoming: appState.incoming,
            myNodeNum: appState.pairing.pairedNodeNum, nowMs: nowMs,
            retryLimits: context?.retryLimits ?? DeliveryRetryLimits(),
            crewNodes: knownMembers(nowMs: nowMs), nameFor: { self.nameFor($0) })
    }

    /// The Message info page for one row as of `nowMs`; nil when its record is gone.
    func info(for item: ConversationItem, nowMs: Int64) -> MessageInfo? {
        ConversationTimeline.info(
            for: item, outbound: Array(outbound.values), incoming: appState.incoming,
            knownMembers: knownMembers(nowMs: nowMs), myNodeNum: appState.pairing.pairedNodeNum, nowMs: nowMs,
            retryLimits: context?.retryLimits ?? DeliveryRetryLimits(), nameFor: { self.nameFor($0) })
    }

    func rebuildConversation() {
        model.conversation = timeline(nowMs: clock.nowMs())
    }

    func refreshStatus() async {
        let now = clock.nowMs()
        guard let ctx = context else {
            model.status = StatusSummary.make(
                session: .stopped, me: nil, myNode: nil, active: activeSource, crewMatch: nil, nowMs: now)
            model.crewMatch = nil
            model.gps = .unknown
            model.nodeBroadcastSecs = nil
            model.fixGpsApplyIds = nil
            applyLocationPermission(nil)
            return
        }
        let match = await ctx.session.crewMatchHolds()
        guard context === ctx else { return }
        // D of the location policy: the radio feeds "my location" only once it is set up for this crew.
        await selector?.setCrewMatch(match == true)
        guard context === ctx else { return }
        let me = ctx.nodes.values.first(where: { $0.isMe }) ?? ctx.myNum.flatMap { ctx.nodes[$0] }
        model.status = StatusSummary.make(
            session: ctx.sessionState, me: me, myNode: ctx.myNode, active: activeSource, crewMatch: match, nowMs: now)
        // Re-reading (Check node): the session is handshaking and holds no match; keep the last one.
        var sessionReady = false
        if case .ready = ctx.sessionState { sessionReady = true }
        model.crewMatch = CrewMatchDisplay.shown(
            fresh: match, previous: model.crewMatch, rereading: model.setup == .checking, sessionReady: sessionReady)
        let rawGps = await ctx.session.nodeGpsModeRaw()
        guard context === ctx else { return }
        let broadcastSecs = await ctx.session.nodePositionBroadcastSecsRaw()
        guard context === ctx else { return }
        // An open transaction dumps unsaved values (spec 13.4): do not report them as the node's state.
        let unsettled = model.pairedNodeMarked || ctx.executorStatus.nodeRestarting
        // While Check node re-reads the config the session reports no mode for a moment: keep the
        // last state and interval so the node card does not shrink (N42).
        let rereading = model.setup == .checking
        model.gps = NodeGpsState.make(
            rawGpsMode: rawGps, ownPosition: me?.position, nowMs: now, nodeUnsettled: unsettled,
            previous: model.gps, rereading: rereading)
        model.nodeBroadcastSecs = NodeGpsState.broadcastSecs(
            raw: broadcastSecs, previous: model.nodeBroadcastSecs, rereading: rereading, nodeUnsettled: unsettled)
        applyLocationPermission(ctx)
        if match == true {
            model.nodeNeedsSetup = false
            model.removeBanner(id: "node.notConfigured")
            #if DEBUG
            services.driver?.crewConfigured()
            #endif
        }
        // Why a text would wait: the engine holds it back without an attempt (spec 13.5). The client
        // has an engine while a node is paired and a crew is set.
        if invite != nil {
            if case .ready = ctx.sessionState {
                if ctx.executorStatus.nodeRestarting {
                    model.textsHeldReason = "The node is restarting (up to about a minute)."
                } else if match == false {
                    model.textsHeldReason = "This node is not set up for your crew yet."
                } else {
                    model.textsHeldReason = nil
                }
            } else {
                model.textsHeldReason = "Waiting for the node to connect."
            }
        } else {
            model.textsHeldReason = nil
        }
        refreshMembers()
        refreshMyLocationAge()
    }

    /// P3-12: with the phone's location refused, "Source in use" must not say "phone", and a banner
    /// points to Settings while the phone's position would be the one wanted (the node is not
    /// feeding the dot). Run on every status refresh, so coming back from Settings clears it.
    func applyLocationPermission(_ ctx: RuntimeContext?) {
        let permission = services.mode.isSimulated ? nil : phonePermission()
        let denied = permission == .denied || permission == .restricted
        // The location policy decides who feeds the dot; with the phone refused the radio may feed even
        // with the arrow open (rule 14), but only when the preference allows it (rule 1).
        let feeding = activeSource == .node
        let source = LocationSourceText.sourceInUse(active: activeSource, phoneDenied: denied, nodeFeeding: feeding)
        model.locationDenied = denied
        logLocationPermission(permission)
        model.locationSource = source
        model.status?.locationSource = source
        // Shown whenever refused, unless the user closed it since the permission last changed.
        if model.locationBannerDismissal.shows(denied: denied) {
            let explanation = FailureExplainer.locationDenied(
                nodePaired: appState.pairing.pairedPeripheralId != nil, nodeFeeding: feeding)
            model.setBanner(Banner(
                id: "location.denied", kind: .warning, explanation: explanation, isPersistent: true,
                isClosable: true))
        } else {
            model.removeBanner(id: "location.denied")
        }
        // The choice (or return) of the phone's permission is a policy input (rule 14).
        if denied != selectorBuiltDenied, let selector {
            selectorBuiltDenied = denied
            Task { await selector.setPhoneDenied(denied) }
        }
    }

    /// The phone's location permission, read from one `CLLocationManager` that is made on first
    /// use (`PhoneLocationProvider` does not report it). nil for a status this build does not know.
    private func phonePermission() -> DiagnosticLocationPermission? {
        let manager = permissionProbe ?? CLLocationManager()
        permissionProbe = manager
        switch manager.authorizationStatus {
        case .notDetermined: return .notDetermined
        case .restricted: return .restricted
        case .denied: return .denied
        case .authorizedAlways: return .always
        case .authorizedWhenInUse: return .whenInUse
        @unknown default: return nil
        }
    }

    /// The phone's permission, written when it changes. A simulated run has no real permission (nil).
    private func logLocationPermission(_ permission: DiagnosticLocationPermission?) {
        guard let permission else { return }
        guard loggedLocationPermission != permission else { return }
        loggedLocationPermission = permission
        log.record(.locationPermission(permission: permission))
    }

    /// Re-derives everything that shows a relative time. Cheap; the views call it every few seconds.
    func refresh() async {
        rebuildConversation()
        await refreshStatus()
    }

    // MARK: Location

    func makeSelector(session: Session?) async -> LocationSourceSelector {
        let phone = PhoneLocationSource(provider: services.phone)
        let permission = services.mode.isSimulated ? nil : phonePermission()
        let denied = permission == .denied || permission == .restricted
        selectorBuiltDenied = denied
        // MeshKit's location policy decides (rules 1-15): the preference is rule 1's "allowed"; without a
        // session there is no radio (B fails), so the phone feeds. The crew match follows in `refreshStatus`.
        let node: NodeLocationSource
        let availability: AsyncStream<Bool>
        if let session {
            node = NodeLocationSource(
                positions: { await session.positions() }, myNodeNum: { await session.myNode()?.nodeNum },
                clock: clock)
            availability = await LocationSourceSelector.availability(from: session)
        } else {
            node = NodeLocationSource(positions: { AsyncStream { $0.finish() } }, myNodeNum: { nil }, clock: clock)
            availability = AsyncStream { $0.finish() }
        }
        return LocationSourceSelector(
            node: node, phone: phone, nodeAvailability: availability, clock: clock,
            allowed: appState.locationPreference == .node, nodePaired: session != nil,
            crewMatch: model.crewMatch == true, phoneDenied: denied)
    }

    func restartLocation() async {
        locationGeneration += 1
        let generation = locationGeneration
        for task in locationTasks { task.cancel() }
        locationTasks.removeAll()
        let old = selector
        selector = nil
        await old?.stop()
        shownFix = nil
        model.myLocation = nil
        let next = await makeSelector(session: await client.currentSession())
        guard generation == locationGeneration else { return }
        selector = next
        let active = await next.activeChanges()
        let shown = await next.shownFixChanges()
        locationTasks = [
            Task { [weak self] in
                for await value in active {
                    if Task.isCancelled { return }
                    self?.activeSource = value
                    await self?.refreshStatus()
                }
            },
            Task { [weak self] in
                for await value in shown {
                    if Task.isCancelled { return }
                    self?.shownFix = value
                    self?.refreshMyLocationAge()
                }
            },
        ]
        await next.start()
    }

    // MARK: Field tests (4a)

    /// One flush of a held `txQueue` line about a second after the event that held it. At most one
    /// task is pending; a flush that is not due yet schedules itself again.
    func scheduleQueueFlush() {
        guard fieldTracker.hasPendingQueue, queueFlushTask == nil else { return }
        queueFlushTask = Task { [weak self] in
            try? await self?.clock.sleep(forMs: 1_100)
            guard let self, !Task.isCancelled else { return }
            self.queueFlushTask = nil
            self.log.record(self.fieldTracker.flush(nowMs: self.clock.nowMs()))
            self.scheduleQueueFlush()
        }
    }

    /// Turns on the phone's battery monitoring and logs its level and charging state at start and on
    /// every change (the tracker decides what is worth a line). The Simulator reports -1: not logged.
    func watchPhoneBattery() {
        guard batteryObservers.isEmpty else { return }
        UIDevice.current.isBatteryMonitoringEnabled = true
        feedPhoneBattery()
        // Block observers on the main queue (not an async sequence of `Notification`, which is not Sendable).
        batteryObservers = [UIDevice.batteryLevelDidChangeNotification, UIDevice.batteryStateDidChangeNotification]
            .map { name in
                NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.feedPhoneBattery() }
                }
            }
    }

    func stopWatchingPhoneBattery() {
        for observer in batteryObservers { NotificationCenter.default.removeObserver(observer) }
        batteryObservers.removeAll()
        UIDevice.current.isBatteryMonitoringEnabled = false
    }

    private func feedPhoneBattery() {
        let device = UIDevice.current
        guard let percent = FieldTestPolicy.batteryPercent(level: device.batteryLevel) else { return }
        let charging = device.batteryState == .charging || device.batteryState == .full
        log.record(fieldTracker.phoneBattery(level: percent, charging: charging, nowMs: clock.nowMs()))
    }

    /// The scene went active or away (from the root view's scene phase).
    func sceneChanged(active: Bool) {
        sceneActive = active
        updateFieldTest()
    }

    func setFieldTestMode(_ on: Bool) {
        guard appState.fieldTestMode != on else { return }
        appState.fieldTestMode = on
        model.fieldTestMode = on
        persistState()
        updateFieldTest()
    }

    /// Starts or stops the field-test phone GPS so it matches `FieldTestPolicy`. Synchronous: the
    /// state flips now, the provider's calls follow in order. Called on every change of any input.
    func updateFieldTest() {
        var linkReady = false
        if let ctx = context, case .ready = ctx.sessionState { linkReady = true }
        let want = FieldTestPolicy.shouldRunPhoneGps(
            modeOn: appState.fieldTestMode, linkReady: linkReady, sceneActive: sceneActive)
        guard want != fieldTestActive else { return }
        fieldTestActive = want
        fieldTestGeneration += 1
        let generation = fieldTestGeneration
        let provider = services.fieldTestPhone
        fieldTestFixTask?.cancel()
        fieldTestFixTask = nil
        fieldTestPhoneFix = nil
        let previous = fieldTestTail
        if want {
            sampler = PositionAccuracySampler()
            fieldTestTail = Task { [weak self] in
                await previous?.value
                guard let self, self.fieldTestGeneration == generation else { return }
                let fixes = await provider.fixes()
                guard self.fieldTestGeneration == generation else { return }
                self.fieldTestFixTask = Task { [weak self] in
                    for await fix in fixes {
                        guard let self, !Task.isCancelled, self.fieldTestGeneration == generation else { return }
                        self.fieldTestPhoneFix = fix
                        self.sampleAccuracy(node: nil, self.context)
                    }
                }
                await provider.start()
            }
        } else {
            fieldTestTail = Task {
                await previous?.value
                await provider.stop()
            }
        }
    }

    /// One comparison of my node's fix with the phone's: `node` is a position that just arrived, or
    /// nil for the node's latest one. The sampler decides whether the two are fresh enough; what it
    /// returns is a distance, never a coordinate.
    private func sampleAccuracy(node: NodePosition?, _ ctx: RuntimeContext?) {
        guard fieldTestActive, let ctx, context === ctx, let phone = fieldTestPhoneFix else { return }
        let mine = node ?? ctx.myNum.flatMap { ctx.nodes[$0]?.position }
        guard let kind = sampler.sample(node: mine, phone: phone, nowMs: clock.nowMs()) else { return }
        log.record(kind)
    }

    func refreshMyLocationAge() {
        guard let shown = shownFix else {
            model.myLocation = nil
            return
        }
        let fix = shown.fix
        let age = max(0, clock.nowMs() - fix.fixTimeMs)
        let ageText: String
        switch shown.state {
        case .live: ageText = fix.fixTimeMs > 0 ? Self.ago(ms: age) : "unknown"
        // Kept through a switch until the new source's first fix (rule 12).
        case .aging: ageText = "\(Self.ago(ms: age)), switching source"
        // Never hidden; labelled with its time (rule 15).
        case .lastSeen:
            let time = Date(timeIntervalSince1970: Double(fix.fixTimeMs) / 1000)
            ageText = "last seen \(time.formatted(date: .omitted, time: .shortened))"
        }
        model.myLocation = MyLocationInfo(
            lat: fix.lat, lng: fix.lng, source: fix.source.rawValue, accuracyM: fix.accuracyM, ageText: ageText)
    }

    static func ago(ms: Int64) -> String {
        let secs = max(0, ms) / 1000
        if secs < 1 { return "just now" }
        if secs < 60 { return "\(secs) s ago" }
        if secs < 3600 { return "\(secs / 60) min ago" }
        return "\(secs / 3600) h ago"
    }
}
