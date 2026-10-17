import Foundation
import MeshKit

// What the user can do. Each returns a value the view can show; none prints a secret.

extension MeshRuntime {
    // MARK: Crew

    func createCrew(name: String, confirmLeaving: Bool) async -> CrewActionResult {
        let invite = CrewInvite(
            crewKey: CrewKey.generate(), crewName: name.trimmingCharacters(in: .whitespacesAndNewlines))
        do {
            _ = try invite.encoded()
        } catch {
            return .failed(FailureExplainer.explain(error))
        }
        return await adopt(invite, confirmLeaving: confirmLeaving)
    }

    func joinCrew(link: String, confirmLeaving: Bool) async -> CrewActionResult {
        let invite: CrewInvite
        do {
            invite = try CrewInvite(parsing: link.trimmingCharacters(in: .whitespacesAndNewlines))
        } catch {
            // The explanation names the kind of problem, never the text that was pasted.
            return .failed(FailureExplainer.explain(error))
        }
        return await adopt(invite, confirmLeaving: confirmLeaving)
    }

    /// One crew per session (decisions N22): changing crew drops the old crew's texts, so it is
    /// refused while some are unfinished unless the user confirmed leaving.
    private func adopt(_ invite: CrewInvite, confirmLeaving: Bool) async -> CrewActionResult {
        let newKeyId = invite.crewKey.keyId
        if appState.pairing.crewKeyId == newKeyId, self.invite != nil { return .done }
        let oldKeyId = appState.pairing.crewKeyId
        if oldKeyId != nil, oldKeyId != newKeyId {
            let unfinished = outbound.values.filter { !$0.state.isTerminal }.count
            if unfinished > 0, !confirmLeaving { return .needsConfirmation(unfinishedTexts: unfinished) }
        }
        do {
            try await secrets.saveInvite(invite)
        } catch {
            logStorage(.secrets, .save, error)
            return .failed(FailureExplainer.explain(error))
        }
        // The client counts one epoch per crew change, so this switch makes `epochBefore + 1`.
        let epochBefore = await client.crewEpoch
        self.invite = invite
        // From here the pump drops what the old crew's engine and guard still send (crew gate), so
        // its data can go now, before the new crew's first text can arrive. Raised before the switch,
        // not from its result: the pump keeps reading while the client switches.
        let gateBefore = latestCrewEpoch
        latestCrewEpoch = max(latestCrewEpoch, epochBefore + 1)
        if let oldKeyId, oldKeyId != newKeyId { dropCrewData() }
        resetCrewNodeState()
        // The link stays up (decisions N22): the client takes the old crew's engine and guard off the
        // live session, removes the old crew's delivery file once the engine has saved, saves the
        // crew mirror and puts the new crew's engine and guard on.
        let epoch = await client.setCrew(invite)
        if epoch == epochBefore, latestCrewEpoch == epochBefore + 1 {
            // Nothing changed (or the client stopped): the current crew's events are not stale.
            latestCrewEpoch = max(gateBefore, epoch)
        } else {
            latestCrewEpoch = max(latestCrewEpoch, epoch)
        }
        model.removeBanner(id: "crew.keyLost")
        reconnectOfferedFor = nil
        publishCrew()
        updateFieldTest()
        rebuildConversation()
        await crewSwitched()
        return .done
    }

    /// Stops the engine, removes the invite and the crew's texts from the phone. Saved node PINs stay.
    func leaveCrew() async {
        log.record(.leftCrew)
        // Before the invite goes: the client stops the engine (it saves its queue), then removes the
        // crew's delivery file and clears the crew mirror. The link stays up. The old crew's events
        // the pump reads after this are below the gate; its data goes below anyway.
        let epoch = await client.setCrew(nil)
        latestCrewEpoch = max(latestCrewEpoch, epoch)
        do {
            // P3-11: the node keeps its PIN when the app leaves, so the saved PINs stay on the phone.
            try await secrets.removeInvite()
        } catch {
            logStorage(.secrets, .save, error)
            model.report(error, id: "crew.leave", kind: .error, persistent: false)
        }
        // The crew's texts go last, once the engine and the invite are gone. Also turns field-test
        // mode off: the second phone GPS stops with the crew.
        dropCrewData()
        resetCrewNodeState()
        invite = nil
        model.removeBanner(id: "crew.keyLost")
        await refreshPinState()
        model.generatedPinNotApplied = false
        model.setup = .notStarted
        model.nodeNeedsSetup = false
        model.removeBanner(id: "node.notConfigured")
        reconnectOfferedFor = nil
        publishCrew()
        updateFieldTest()
        rebuildConversation()
        await crewSwitched()
    }

    /// The invite string, only for the moment the user asks to see it. Never stored.
    func revealInvite() async -> String? {
        do {
            return try await secrets.loadInvite()?.encoded()
        } catch {
            logStorage(.secrets, .load, error)
            return nil
        }
    }

    // MARK: PIN

    /// The paired node's number, the key of its PIN in the Keychain.
    private var pinNode: UInt32? { appState.pairing.pairedNodeNum }

    func refreshPinState() async {
        guard let node = pinNode else {
            model.pinSaved = false
            model.generatedPinNotApplied = false
            return
        }
        model.pinSaved = ((try? await secrets.loadPIN(forNode: node)) ?? nil) != nil
        if !model.pinSaved { model.generatedPinNotApplied = false }
    }

    /// Six digits typed by the user.
    func savePIN(digits: String) async -> Explanation? {
        guard let node = pinNode else { return Self.pairFirst }
        guard digits.count == 6, digits.allSatisfy(\.isASCII), let pin = Int(digits) else {
            return FailureExplainer.explain(NodeConfigError.badPin)
        }
        return await store(pin: pin, node: node, generated: false)
    }

    /// Six random digits from the system generator, never the factory 123456.
    func generatePIN() async -> Explanation? {
        guard let node = pinNode else { return Self.pairFirst }
        var rng = SystemRandomNumberGenerator()
        var pin = Int.random(in: 100_000...999_999, using: &rng)
        while pin == 123_456 { pin = Int.random(in: 100_000...999_999, using: &rng) }
        return await store(pin: pin, node: node, generated: true)
    }

    private func store(pin: Int, node: UInt32, generated: Bool) async -> Explanation? {
        do {
            try await secrets.savePIN(pin, forNode: node)
            model.pinSaved = true
            model.generatedPinNotApplied = generated
            return nil
        } catch {
            logStorage(.secrets, .save, error)
            return FailureExplainer.explain(error)
        }
    }

    /// Only on an explicit user action.
    func revealPIN() async -> String? {
        guard let node = pinNode else { return nil }
        guard let pin = (try? await secrets.loadPIN(forNode: node)) ?? nil else { return nil }
        return String(pin)
    }

    private static let pairFirst = Explanation(
        title: "Pair a node first", detail: "The Bluetooth PIN belongs to a node, and no node is paired.",
        advice: ["Pair your node, then set its PIN"])

    // MARK: Setting up the node

    /// Check-only: compares and writes nothing. Publishes setting ids, never values.
    /// `stage` is `.fixGps` when the Crew card's Fix GPS started the check (the same check).
    func checkNode(stage: DiagnosticSetupStage = .check) async {
        defer { model.generatedPinNotApplied = false }
        guard let ctx = context, let invite else {
            log.record(.setupSkipped(stage: stage, reason: DiagnosticCode("setup.nothing_to_check")))
            model.setup = .failed(Explanation(
                title: "Nothing to check",
                detail: "Checking needs a paired node and a crew.",
                advice: ["Pair your node and create or join a crew first"]))
            return
        }
        guard let pin = await currentPIN() else {
            log.record(.setupSkipped(stage: stage, reason: DiagnosticCode("setup.no_pin")))
            model.setup = .failed(FailureExplainer.explain(NodeConfigError.missingPin))
            return
        }
        model.setup = .checking
        model.setupNote = nil
        log.record(.setupStarted(stage: stage))
        do {
            let report = try await ctx.executor.check(crewKey: invite.crewKey, options: NodeConfigOptions(blePin: pin))
            guard context === ctx else { return }
            switch SetupCheckOutcome.outcome(for: report) {
            case .matches:
                model.setup = .done
                log.record(.setupResult(stage: stage, ok: true, code: DiagnosticCode("setup.matches"), differing: 0))
            case .differences(let ids):
                model.setup = .differences(ids)
                log.record(.setupResult(stage: stage, ok: true, code: DiagnosticCode("setup.differences"), differing: ids.count))
            case .restartAndSetUp:
                log.record(.setupResult(stage: stage, ok: true, code: DiagnosticCode("setup.needs_restart"), differing: nil))
                // Applying starts with the discard reboot, the only thing that clears the mark.
                model.setup = .needsRestart(FailureExplainer.explain(report: report) ?? Explanation(
                    title: "The node did not confirm an earlier change",
                    detail: "An earlier change may be half-saved.", advice: ["Restart the node and set it up"]))
            case .failed(let explanation):
                model.setup = .failed(explanation)
                log.record(.setupResult(stage: stage, ok: false, code: DiagnosticCode("setup.check_failed"), differing: nil))
            }
        } catch {
            // The user may have unpaired or switched node while this ran: not this node's result.
            guard context === ctx else { return }
            log.record(.setupResult(stage: stage, ok: false, code: DiagnosticCode(describing: error), differing: nil))
            model.setup = .failed(FailureExplainer.explain(error))
        }
        await syncMarks(ctx)
        // The check is over, whatever its outcome: drop the GPS state held while it re-read (N42),
        // so a failed or cancelled check cannot leave an old value on the card.
        await refreshStatus()
    }

    /// Writes the crew setup. Only after the user confirmed the differences that `checkNode` showed:
    /// `confirmed` must be exactly the ids the model is showing.
    func applyNode(confirmed: [String]) async {
        guard let ctx = context, let invite, case .differences(let shown) = model.setup, shown == confirmed else {
            return
        }
        await runApply(ctx, invite, stage: .apply)
    }

    /// "Restart the node and set it up": for a node the check found unconfirmed. Runs the same
    /// apply (its discard reboot comes first). Only from `.needsRestart`; `applyNode(confirmed:)`
    /// keeps its own guard on the differences the user was shown.
    func applyUnconfirmedNode() async {
        guard let ctx = context, let invite else { return }
        // From the check's answer, or at once when a node mark exists (P3-15).
        if case .needsRestart = model.setup {} else if !model.pairedNodeMarked { return }
        await runApply(ctx, invite, stage: .restartAndSetUp)
    }

    private func runApply(_ ctx: RuntimeContext, _ invite: CrewInvite, stage: DiagnosticSetupStage) async {
        model.generatedPinNotApplied = false
        guard let pin = await currentPIN() else {
            log.record(.setupSkipped(stage: stage, reason: DiagnosticCode("setup.no_pin")))
            model.setup = .failed(FailureExplainer.explain(NodeConfigError.missingPin))
            return
        }
        ctx.applyRunning = true
        publishMarks()
        model.setup = .applying
        model.setupNote = nil
        log.record(.setupStarted(stage: stage))
        // The node restarts during this stage: the link-down that follows is expected.
        restartWindow.begin(stage: stage)
        do {
            // `developmentKeepNodePin` stays false: the node always gets the PIN the user set.
            let report = try await ctx.executor.apply(crewKey: invite.crewKey, options: NodeConfigOptions(blePin: pin))
            restartWindow.end()
            ctx.applyRunning = false
            updateLinkProblem(ctx)
            guard context === ctx else { return }
            log.record(.setupResult(
                stage: stage, ok: report.isConfigured,
                code: DiagnosticCode(report.isConfigured ? "setup.configured" : "setup.not_configured"), differing: nil))
            if report.isConfigured {
                model.setup = .done
                model.setupNote = FailureExplainer.explain(report: report)?.detail
            } else {
                model.setup = .failed(FailureExplainer.explain(report: report) ?? Explanation(
                    title: "The node is not fully set up", detail: "Some settings still differ after saving.",
                    advice: ["Check the node again"]))
            }
        } catch {
            restartWindow.end()
            ctx.applyRunning = false
            updateLinkProblem(ctx)
            guard context === ctx else { return }
            log.record(.setupResult(stage: stage, ok: false, code: DiagnosticCode(describing: error), differing: nil))
            model.setup = .failed(FailureExplainer.explain(error))
            model.setupNote = nil
        }
        await syncMarks(ctx)
        await refreshStatus()
    }

    func resetSetup() {
        if case .applying = model.setup { return }
        if case .restarting = model.setup { return }
        model.setup = .notStarted
        model.setupNote = nil
        model.fixGpsApplyIds = nil
    }

    private func currentPIN() async -> Int? {
        guard let node = pinNode else { return nil }
        return (try? await secrets.loadPIN(forNode: node)) ?? nil
    }

    private func syncMarks(_ ctx: RuntimeContext) async {
        markedNodes = await ctx.executor.markedNodes()
        // Still unknown: look again (it reads fine once a save has replaced the lost file).
        if marksUnknown { await reloadMarks() }
        publishMarks()
    }

    // MARK: Texts

    /// `replyTo` names the text this one answers; a reply has the lower length limit (spec 5).
    func send(text: String, replyTo: Receipt? = nil) async -> SendResult {
        guard DraftText.isSendable(text) else {
            return .failed(Explanation(title: "Nothing to send", detail: "The message is empty.", advice: ["Type a message first"]))
        }
        do {
            _ = try await client.send(text: text, replyTo: replyTo)
            return .queued
        } catch MeshClientError.noCrew {
            let missing = context == nil ? PacketSendError.notReady : PacketSendError.notConfiguredForCrew
            return .failed(FailureExplainer.explain(missing))
        } catch MeshClientError.stopped {
            return .failed(FailureExplainer.explain(PacketSendError.notReady))
        } catch {
            var explanation = FailureExplainer.explain(error)
            if case DeliveryError.invalidText = error {
                explanation.detail += " (\(text.utf8.count) bytes; the limit is \(DraftText.maxBytes(replying: replyTo != nil)).)"
            }
            return .failed(explanation)
        }
    }

    /// The user has seen an inbound text: remember it, and tell the sender once (spec 11). The
    /// engine decides what goes on the air (a read older than 30 min is only recorded).
    func markRead(fromNode: UInt32, msgId: UInt64) async {
        guard let received = appState.incoming.first(where: { $0.fromNode == fromNode && $0.msgId == msgId })?.receivedAtMs
        else { return }
        // Without an engine the read could never be sent, so leave the text unread and try again later.
        guard context != nil, invite != nil else { return }
        let crew = invite?.crewKey.keyId
        let now = clock.nowMs()
        // `readsInFlight` is set and cleared on the main actor around the await, so a second call
        // for the same row cannot queue twice.
        guard let row = appState.incoming.first(where: { $0.fromNode == fromNode && $0.msgId == msgId }),
              row.readAtMs == nil, readsInFlight.insert(ReadKey(node: fromNode, msgId: msgId)).inserted
        else { return }
        defer { readsInFlight.remove(ReadKey(node: fromNode, msgId: msgId)) }
        // The engine first: a text it could not take (stopped, store not loaded) stays unread here.
        guard await client.markRead(fromNode: fromNode, msgId: msgId, receivedAtMs: received) else { return }
        // Another crew meanwhile: this text went with the old crew's data.
        guard invite?.crewKey.keyId == crew, appState.markRead(fromNode: fromNode, msgId: msgId, atMs: now) else { return }
        persistState()
        rebuildConversation()
    }

    /// Changes the Read receipts choice: saved, then given to the engine (a no-op without one).
    func setSendReadReceipts(_ on: Bool) async {
        guard appState.sendReadReceipts != on else { return }
        appState.sendReadReceipts = on
        model.sendReadReceipts = on
        persistState()
        await client.setSendsReads(on)
    }

    // MARK: Pings

    func ping(_ nodeNum: UInt32) async -> PingResult {
        guard let ctx = context, case .ready = ctx.sessionState else {
            return .refused(FailureExplainer.explain(PacketSendError.notReady))
        }
        let packet = OutgoingPacket.positionRequest(to: nodeNum)
        // Ask the session first (not a turn of the gate): a refusal must not use up the interval.
        if let refusal = await ctx.session.sendRefusal(for: packet) {
            return .refused(FailureExplainer.explain(refusal))
        }
        let now = clock.nowMs()
        // The interval is taken here and given back below if the send fails.
        switch ctx.pingGate.allow(
            nodeNum: nodeNum, nowMs: now, minIntervalMs: ctx.governor.decision.pingMinIntervalMs)
        {
        case .wait(let until):
            return .wait(seconds: Int(((until - now) + 999) / 1000))
        case .allowed:
            break
        }
        do {
            let id = try await ctx.session.send(packet)
            watch(packetId: id, node: nodeNum, ctx)
            refreshMembers()
            return .asked
        } catch {
            ctx.pingGate.forget(nodeNum: nodeNum)
            return .refused(FailureExplainer.explain(error))
        }
    }

    func watch(packetId: UInt32, node: UInt32, _ ctx: RuntimeContext) {
        if ctx.watched.count > 64 { ctx.watched.removeAll() }
        ctx.watched[packetId] = RuntimeContext.WatchedPacket(node: node)
    }

    // MARK: Location preference

    func setLocationPreference(_ preference: LocationPreference) async {
        guard appState.locationPreference != preference else { return }
        appState.locationPreference = preference
        persistState()
        model.locationPreference = preference
        await restartLocation()
    }

    // MARK: SOS

    /// Reachable only through `AppModel.sendSOS()`, which the UI calls after its confirmation.
    /// Nothing else calls it. In a simulated run the text goes to the simulated node only.
    func sendSOS() async {
        // The user confirmed (the hold button). Never the text: it is fixed, and not logged.
        log.record(.sosStarted)
        guard let ctx = context else {
            log.record(.error(area: .user, code: DiagnosticCode(describing: NodeConfigError.notReady)))
            model.sos = .failed(FailureExplainer.explain(NodeConfigError.notReady))
            return
        }
        model.sos = .sending
        do {
            let report = try await ctx.executor.sendSOS(SOS.text)
            if report.sent {
                log.record(.sosSent(channelRemoved: report.channelRemoved))
                model.sos = .sent(channelRemoved: report.channelRemoved)
            } else {
                log.record(.error(area: .user, code: DiagnosticCode("sos.not_sent")))
                model.sos = .failed(Explanation(
                    title: "The SOS was not sent",
                    detail: "The node did not accept the SOS text.",
                    advice: ["Check the node and try again"]))
            }
            if report.channelRemoved {
                model.removeBanner(id: "sos.channel")
            } else {
                // Decisions N2: until the public channel is gone, direct packets stay blocked.
                model.setBanner(Banner(
                    id: "sos.channel", kind: .warning,
                    explanation: Explanation(
                        title: "The public SOS channel may still be on",
                        detail: "The node may still have the public channel enabled. Until it is removed, direct messages and pings are blocked.",
                        advice: ["Retry the removal", "Or restart the app near the node: it checks on every connect"]),
                    actions: invite == nil ? [] : [.retryRemoval], isPersistent: true))
            }
        } catch {
            log.record(.error(area: .user, code: DiagnosticCode(describing: error)))
            model.sos = .failed(FailureExplainer.explain(error))
        }
        await syncMarks(ctx)
    }

    func retryRemoval() async {
        guard let ctx = context, let invite else { return }
        do {
            _ = try await ctx.executor.removeExtraChannels(crewKey: invite.crewKey)
            let stillOn = await ctx.session.channels().contains { $0.index > 0 && $0.role != "DISABLED" }
            if stillOn {
                model.report(NodeConfigError.writeFailed(step: "channel removal", reason: ""), id: "sos.retry", kind: .error, persistent: false)
            } else {
                model.removeBanner(id: "sos.channel")
            }
        } catch {
            model.report(error, id: "sos.retry", kind: .error, persistent: false)
        }
    }

    // MARK: Banner actions

    func perform(_ action: Banner.Action) async {
        switch action {
        case .setUpNode:
            model.setupRequested = true
            resetSetup()
        case .reconnect:
            await reconnect()
        case .retryRemoval:
            await retryRemoval()
        case .joinAgain:
            model.joinRequested = true
        }
    }
}
