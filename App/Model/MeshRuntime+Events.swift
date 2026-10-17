import CoreLocation
import Foundation
import MeshKit
import UIKit

// MeshKit streams in, `AppModel` state out.

extension MeshRuntime {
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
            if case .waitingToReconnect = state, ctx.firstHandshakePending {
                // A first connect that fails ends the pairing attempt with the reason (wrong PIN,
                // a node used over USB, out of range); only an established link retries on its own.
                await failPairing(ctx)
                return
            }
            if case .waitingToReconnect(let attempt) = state {
                if ctx.linkDownSinceMs == nil { ctx.linkDownSinceMs = clock.nowMs() }
                ctx.lastReconnectAttempt = max(1, attempt)
            }
            if case .ready = state { ctx.linkDownSinceMs = nil }
            if case .stopped = state { ctx.linkDownSinceMs = nil }
            updateLinkProblem(ctx)
            publishLink(ctx)
            await refreshStatus()
        case .handshakeComplete(let summary):
            ctx.myNum = summary.nodeNum
            ctx.myNode = summary
            if ctx.firstHandshakePending {
                ctx.firstHandshakePending = false
                appState.pairedPeripheralId = ctx.nodeID
                appState.pairedNodeName = ctx.displayName
            }
            if appState.pairedNodeNum != summary.nodeNum {
                appState.pairedNodeNum = summary.nodeNum
            }
            persistState()
            model.pairedNodeName = appState.pairedNodeName
            model.pairedNodeNum = summary.nodeNum
            model.linkNotice = .none
            publishLink(ctx)
            await refreshNodes(ctx)
            await refreshPinState()
            await refreshStatus()
        case .nodeUpdated(let node):
            ctx.nodes[node.num] = node
            await nodesChanged(ctx, refetch: false)
        case .nodesReloaded(let nodes):
            ctx.nodes = Dictionary(nodes.map { ($0.num, $0) }, uniquingKeysWith: { _, new in new })
            await nodesChanged(ctx, refetch: false)
        case .position(let position):
            await nodesChanged(ctx, refetch: true)
            if position.nodeNum == ctx.myNum { sampleAccuracy(node: position, ctx) }
        case .log(let message):
            ctx.lastLog = message
        case .note, .packet, .queueStatus, .debugText:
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

    func publishLink(_ ctx: RuntimeContext) {
        switch ctx.sessionState {
        case .stopped: model.link = .notPaired
        // A retry after a lost link is still "reconnecting" to the user (P3-15).
        case .connecting: model.link = ctx.linkDownSinceMs == nil ? .connecting : .reconnecting(attempt: ctx.lastReconnectAttempt)
        case .handshaking: model.link = ctx.linkDownSinceMs == nil ? .handshaking : .reconnecting(attempt: ctx.lastReconnectAttempt)
        case .ready: model.link = .ready
        case .waitingToReconnect(let attempt): model.link = .reconnecting(attempt: max(1, attempt))
        }
    }

    func failPairing(_ ctx: RuntimeContext) async {
        let explanation = failureExplanation(ctx)
        log.record(.pairingFailed(code: pairingFailureCode(ctx)))
        context = nil
        updateFieldTest()
        await stopContext(ctx)
        resetNodeDerivedState()
        model.link = .failed(explanation)
        #if DEBUG
        services.driver?.paired(nodeID: nil)
        #endif
        await restartLocation()
        await refreshStatus()
    }

    /// The log's code for the same failure `failureExplanation` explains: the error's code, or a
    /// fixed code picked by looking at (never copying) the session's last log line.
    func pairingFailureCode(_ ctx: RuntimeContext) -> DiagnosticCode {
        if let error = ctx.probe?.lastConnectError { return DiagnosticCode(describing: error) }
        if ctx.lastLog?.hasPrefix("handshake timed out") == true { return DiagnosticCode("pairing.handshake_timeout") }
        return DiagnosticCode("transport.connect_failed")
    }

    /// Why the last connect did not work, in words (decisions F2: a node used over USB refuses pairing).
    func failureExplanation(_ ctx: RuntimeContext) -> Explanation {
        if let error = ctx.probe?.lastConnectError { return FailureExplainer.explain(error) }
        if ctx.lastLog?.hasPrefix("handshake timed out") == true {
            return Explanation(
                title: "The node did not answer",
                detail: "The node connected but did not send its settings in time.",
                advice: ["Check the node is switched on and in range", FailureExplainer.pairingAdvice])
        }
        return FailureExplainer.explain(TransportError.connectFailed(""))
    }

    func nodesChanged(_ ctx: RuntimeContext, refetch: Bool) async {
        if refetch { await refreshNodes(ctx); return }
        guard context === ctx else { return }
        applyNodes(ctx)
    }

    func refreshNodes(_ ctx: RuntimeContext) async {
        let list = await ctx.session.nodes()
        guard context === ctx else { return }
        ctx.nodes = Dictionary(list.map { ($0.num, $0) }, uniquingKeysWith: { _, new in new })
        applyNodes(ctx)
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
            if let engine = ctx.engine {
                Task { await engine.setRetryLimits(decision.retryLimits) }
            }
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

    func handle(guardEvent event: NodeConfigGuardEvent, _ ctx: RuntimeContext) async {
        guard context === ctx else { return }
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
            if await ctx.session.crewMatchHolds() == true { return }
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

    func handle(_ update: DeliveryUpdate, _ ctx: RuntimeContext) {
        guard context === ctx else { return }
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
        case .roster, .dropped, .receiptsSent, .receiptsReceived, .receiptsRequeued:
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
            lastHeard: appState.memberLastHeard, myNodeNum: appState.pairedNodeNum, nowMs: nowMs)
    }

    /// Items as of `nowMs` (relative times, retry countdowns).
    func timeline(nowMs: Int64) -> [ConversationItem] {
        ConversationTimeline.items(
            outbound: Array(outbound.values), incoming: appState.incoming,
            myNodeNum: appState.pairedNodeNum, nowMs: nowMs,
            retryLimits: context?.retryLimits ?? DeliveryRetryLimits(),
            crewNodes: knownMembers(nowMs: nowMs), nameFor: { self.nameFor($0) })
    }

    /// The Message info page for one row as of `nowMs`; nil when its record is gone.
    func info(for item: ConversationItem, nowMs: Int64) -> MessageInfo? {
        ConversationTimeline.info(
            for: item, outbound: Array(outbound.values), incoming: appState.incoming,
            knownMembers: knownMembers(nowMs: nowMs), myNodeNum: appState.pairedNodeNum, nowMs: nowMs,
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
        // Why a text would wait: the engine holds it back without an attempt (spec 13.5).
        if ctx.engine != nil {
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
        var nodeReady = false
        if let ctx, case .ready = ctx.sessionState { nodeReady = true }
        // With the phone refused, the node feeds the dot whatever the preference says.
        let feeding = nodeReady && (appState.locationPreference == .node || denied)
        let source = LocationSourceText.sourceInUse(active: activeSource, phoneDenied: denied, nodeFeeding: feeding)
        model.locationDenied = denied
        logLocationPermission(permission)
        model.locationSource = source
        model.status?.locationSource = source
        // Shown whenever refused, unless the user closed it since the permission last changed.
        if model.locationBannerDismissal.shows(denied: denied) {
            let explanation = FailureExplainer.locationDenied(
                nodePaired: appState.pairedPeripheralId != nil, nodeFeeding: feeding)
            model.setBanner(Banner(
                id: "location.denied", kind: .warning, explanation: explanation, isPersistent: true,
                isClosable: true))
        } else {
            model.removeBanner(id: "location.denied")
        }
        // The choice (or return) of the phone's permission changes which source can work: rebuild.
        if denied != selectorBuiltDenied, appState.locationPreference == .phone, ctx != nil {
            Task { await restartLocation() }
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
        // Phone chosen but refused: use the node's position for the dot (P3-12 fallback).
        if let session, appState.locationPreference == .node || denied {
            let node = NodeLocationSource(
                positions: { await session.positions() }, myNodeNum: { await session.myNode()?.nodeNum })
            return LocationSourceSelector(
                node: node, phone: phone, nodeAvailability: await LocationSourceSelector.availability(from: session),
                clock: clock, nodePaired: true)
        }
        // No node, or the user chose the phone: the node source never becomes available.
        let node = NodeLocationSource(positions: { AsyncStream { $0.finish() } }, myNodeNum: { nil })
        return LocationSourceSelector(
            node: node, phone: phone, nodeAvailability: AsyncStream { $0.finish() }, clock: clock,
            handoverDelayMs: 0, nodePaired: false)
    }

    func restartLocation() async {
        locationGeneration += 1
        let generation = locationGeneration
        for task in locationTasks { task.cancel() }
        locationTasks.removeAll()
        let old = selector
        selector = nil
        await old?.stop()
        lastFix = nil
        model.myLocation = nil
        let next = await makeSelector(session: context?.session)
        guard generation == locationGeneration else { return }
        selector = next
        let active = await next.activeChanges()
        let fixes = await next.myLocation()
        locationTasks = [
            Task { [weak self] in
                for await value in active {
                    if Task.isCancelled { return }
                    self?.activeSource = value
                    await self?.refreshStatus()
                }
            },
            Task { [weak self] in
                for await fix in fixes {
                    if Task.isCancelled { return }
                    self?.lastFix = fix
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
        guard let fix = lastFix else {
            model.myLocation = nil
            return
        }
        let age = max(0, clock.nowMs() - fix.fixTimeMs)
        model.myLocation = MyLocationInfo(
            lat: fix.lat, lng: fix.lng, source: fix.source.rawValue, accuracyM: fix.accuracyM,
            ageText: fix.fixTimeMs > 0 ? Self.ago(ms: age) : "unknown")
    }

    static func ago(ms: Int64) -> String {
        let secs = max(0, ms) / 1000
        if secs < 1 { return "just now" }
        if secs < 60 { return "\(secs) s ago" }
        if secs < 3600 { return "\(secs / 60) min ago" }
        return "\(secs / 3600) h ago"
    }
}
