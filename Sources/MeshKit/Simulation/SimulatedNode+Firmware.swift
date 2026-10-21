import Foundation
import MeshProto

// The simulated node's side of the phone API: handshake, QueueStatus, routing results, admin
// writes, the SOS channel and the friends' replies. A public-API equivalent of the test
// fixtures `MockNode` and `MockFirmware`. Deliberate differences are listed in the report of
// the brief that introduced it. UNVERIFIED against real firmware.

extension SimulatedNode {
    // MARK: Phone API

    func respond(to toRadio: ToRadio) -> [MockTransport.Reply] {
        let stopped = locked { () -> Bool in
            state.capped(\.received, adding: [toRadio])
            return state.stopped
        }
        guard !stopped else { return [] }
        switch toRadio.payloadVariant {
        case .wantConfigID(let nonce)?:
            return handshake(nonce: nonce)
        case .packet(let packet)?:
            return accept(packet)
        case .heartbeat?:
            locked { state.heartbeatCount += 1 }
            return []
        default:
            return []
        }
    }

    private func handshake(nonce: UInt32) -> [MockTransport.Reply] {
        let (firmware, rebootCount, friends, position, metrics) = locked {
            state.capped(\.wantConfigNonces, adding: [nonce])
            return (state.firmware, state.rebootCount, state.friends, state.ownPosition, state.ownMetrics)
        }
        let now = clock.nowMs()
        var out: [FromRadio] = []
        var myInfo = MyNodeInfo()
        myInfo.myNodeNum = nodeNum
        myInfo.rebootCount = rebootCount
        myInfo.minAppVersion = 30200
        myInfo.pioEnv = "simulated-node"
        var m = FromRadio()
        m.myInfo = myInfo
        out.append(m)
        out.append(firmware.ownNodeInfo(
            num: nodeNum, position: position.map { Self.protoPosition($0, nowMs: now) }, metrics: metrics))
        var metadata = DeviceMetadata()
        metadata.firmwareVersion = Self.firmwareVersion
        metadata.deviceStateVersion = 24
        metadata.hasBluetooth_p = true
        metadata.hwModel = .trackerT1000E
        m = FromRadio()
        m.metadata = metadata
        out.append(m)
        out += firmware.channelDump + firmware.configDump + firmware.moduleConfigDump
        for friend in friends {
            m = FromRadio()
            m.nodeInfo = nodeInfo(friend, nowMs: now)
            out.append(m)
        }
        m = FromRadio()
        m.configCompleteID = nonce
        out.append(m)
        return out.map { .fromRadio($0) }
    }

    private func accept(_ packet: MeshPacket) -> [MockTransport.Reply] {
        var p = packet
        let size: Int
        if case .decoded(let data)? = packet.payloadVariant { size = data.payload.count } else { size = 0 }
        // The firmware cannot even decode the ToRadio: no QueueStatus, no routing result.
        guard size <= MeshKit.maxToRadioPayloadBytes else { return [] }
        let s = locked { () -> State in
            if p.id == 0 {
                // The firmware assigns an id to id-less packets and reports it in QueueStatus.
                p.id = state.nextAssignedId
                state.nextAssignedId += 1
            }
            return state
        }
        let free: UInt32 = s.nodeFull ? 0 : 16
        func status(_ res: Int32) -> MockTransport.Reply {
            .fromRadio(queueStatus(res: res, free: free, packetId: p.id))
        }
        if let code = s.rejectCode { return [status(code)] }
        guard case .decoded(let data)? = p.payloadVariant else { return [status(0)] }
        if p.to == nodeNum, data.portnum == .adminApp {
            return acceptAdmin(p, data: data, status: status(0))
        }

        let isBroadcast = p.to == MeshKit.broadcastNode
        let isDirect = !isBroadcast && p.to != nodeNum
        let tooLarge = (isBroadcast && size > MeshKit.maxBroadcastPayloadBytes)
            || (isDirect && size > MeshKit.maxDirectPayloadBytes)
        let channelEnabled = (0..<8).contains(Int(p.channel)) && s.firmware.channels[Int(p.channel)].role != .disabled
        if tooLarge {
            // `Router::send` returns TOO_LARGE, `sendToMesh` puts it in the QueueStatus, and the
            // routing packet follows (spec 6.1; the order is UNVERIFIED on a node).
            return [status(Int32(Routing.Error.tooLarge.rawValue)),
                    routingResult(requestId: p.id, error: .tooLarge, from: nodeNum, channel: p.channel)]
        }
        if !channelEnabled {
            return [status(Int32(Routing.Error.noChannel.rawValue))]
        }

        var out = [status(0)]
        // The node seals a packet on its personal channel (index 0) and sends it on air.
        if p.channel == 0, p.to != nodeNum, !s.noChannelFriends.contains(p.to) {
            transmitOnAir(port: data.portnum, payload: data.payload, to: p.to, id: p.id)
        }
        // An SOS is a broadcast text on a channel that holds the public default key.
        if isBroadcast, data.portnum == .textMessageApp, p.channel != 0,
           s.firmware.channels[Int(p.channel)].settings.psk == SimulatedFirmware.publicPsk {
            let text = String(decoding: data.payload, as: UTF8.self)
            locked { state.capped(\.sosTexts, adding: [text]) }
        }
        if isDirect, s.noChannelFriends.contains(p.to) {
            let (id, channel) = (p.id, p.channel)
            schedule(afterMs: s.noChannelDelayMs) { node in
                node.emitIfLinked([
                    node.routingResult(requestId: id, error: .noChannel, from: node.nodeNum, channel: channel)
                ])
            }
            return out
        }
        if s.answerPositionRequests, isDirect, data.portnum == .positionApp, data.wantResponse {
            answerPositionRequest(p, state: s)
        }
        if s.autoReceipts, p.wantAck, data.portnum.rawValue == MeshKit.privateAppPort {
            let from = isBroadcast ? Self.relayNodeNum : p.to
            out.append(routingResult(requestId: p.id, error: .none, from: from, channel: p.channel))
        }
        if data.portnum.rawValue == MeshKit.privateAppPort, let crew = s.crew,
           let opened = try? CrewCipher(crewKey: crew).open(data.payload, fromNode: nodeNum) {
            let answer = Self.friendResponse(to: opened.body)
            if s.autoReceipts, answer.receipt {
                scheduleReceipts(
                    forMsgId: opened.msgId, delayMs: s.receiptDelayMs, readDelayMs: answer.read ? s.readDelayMs : nil)
            }
            if answer.reply { scheduleScriptedReply(toMsgId: opened.msgId) }
        }
        return out
    }

    /// What the friends do with an envelope the phone wrote, the one place that decides it by body
    /// type (festy #32, #35): texts and events are receipted alike (spec 11), only a text is read and
    /// answered (nothing to read in an event), and receipts and roster announces get nothing.
    struct FriendResponse: Equatable {
        var receipt: Bool
        var read: Bool
        var reply: Bool
    }

    static func friendResponse(to body: EnvelopeBody) -> FriendResponse {
        switch body {
        case .text: return FriendResponse(receipt: true, read: true, reply: true)
        case .event: return FriendResponse(receipt: true, read: false, reply: false)
        case .receipts, .rosterAnnounce: return FriendResponse(receipt: false, read: false, reply: false)
        }
    }

    // MARK: Friends' replies

    /// Every friend receipts the text; then, with a `readDelayMs`, the first friend alone reads it
    /// that much later, so Message info has both a "read by" and a "delivered to" row.
    private func scheduleReceipts(forMsgId msgId: UInt64, delayMs: Int64, readDelayMs: Int64?) {
        schedule(afterMs: delayMs) { node in
            let friends = node.locked { node.state.friends }
            for friend in friends {
                guard let packet = node.receiptPacket(from: friend.nodeNum, msgIds: [msgId]) else { continue }
                node.emitIfLinked([.fromRadio(packet)])
            }
            guard let readDelayMs, let reader = friends.first else { return }
            node.schedule(afterMs: readDelayMs) { node in
                guard let packet = node.receiptPacket(from: reader.nodeNum, msgIds: [], reads: [msgId]) else { return }
                node.emitIfLinked([.fromRadio(packet)])
            }
        }
    }

    /// The first friend answers the phone's FIRST text, once, as a reply to it (`replyToFirstText`).
    private func scheduleScriptedReply(toMsgId msgId: UInt64) {
        let plan = locked { () -> (text: String, friend: UInt32, delayMs: Int64)? in
            guard !state.scriptedReplyDone, let text = state.replyToFirstText,
                  let friend = state.friends.first?.nodeNum else { return nil }
            state.scriptedReplyDone = true
            return (text, friend, state.replyDelayMs)
        }
        guard let plan else { return }
        schedule(afterMs: plan.delayMs) { node in
            // The node sealed the phone's text under its own number, which is what a reply names.
            node.receiveText(
                from: plan.friend, text: plan.text, replyTo: Receipt(fromNode: node.nodeNum, msgId: msgId))
        }
    }

    /// Native replies are limited to one per 3 minutes per node (`PositionModule::allocReply`).
    private func answerPositionRequest(_ p: MeshPacket, state s: State) {
        let now = clock.nowMs()
        let fix: Fix? = locked {
            guard let fix = state.friends.first(where: { $0.nodeNum == p.to })?.position else { return nil }
            if let last = state.lastPositionReplyMs[p.to], now - last < 180_000 { return nil }
            state.lastPositionReplyMs[p.to] = now
            state.positionRepliesScheduled += 1
            return fix
        }
        guard let fix else { return }
        let (id, friend) = (p.id, p.to)
        schedule(afterMs: s.positionReplyDelayMs) { node in
            var reply = node.positionPacket(from: friend, to: node.nodeNum, fix: fix)
            reply.packet.decoded.requestID = id
            node.emitIfLinked([.fromRadio(reply)])
        }
    }

    // MARK: Admin (AdminModule.cpp)

    /// The UTC seconds of every `set_time_only` the phone wrote, oldest first (rule 17). The node
    /// takes it and answers only with its QueueStatus; the simulation keeps its own clock.
    public var radioClockSets: [UInt32] {
        adminMessages.compactMap { if case .setTimeOnly(let secs)? = $0.payloadVariant { return secs } else { return nil } }
    }


    /// A local admin message: QueueStatus, then the firmware's effect (MeshService sends a
    /// QueueStatus for every client packet, including ones to itself).
    private func acceptAdmin(_ p: MeshPacket, data: DataMessage, status: MockTransport.Reply) -> [MockTransport.Reply] {
        guard let admin = try? AdminMessage(serializedBytes: data.payload) else { return [status] }
        locked { state.capped(\.admin, adding: [admin]) }
        if let response = adminResponse(to: admin, requestId: p.id) { return [status, response] }
        let effect = locked { () -> SimulatedFirmware.Effect in
            let before = state.firmware
            let effect = state.firmware.apply(admin)
            state.capped(\.settingIds, adding: SimulatedFirmware.changedSettingIds(from: before, to: state.firmware))
            return effect
        }
        switch effect {
        case .none:
            return [status]
        case .commit:
            // BLE goes down at once and the node reboots with what it saved (spec 13.4).
            locked { state.firmware.reboot() }
            beginReboot()
            return [status, .disconnect(reason: "node rebooting after commit")]
        case .reboot(let seconds):
            guard seconds >= 0 else { return [status] }
            if seconds == 0 {
                performReboot(.dropLink)
                return [status]
            }
            schedule(afterMs: Int64(seconds) * 1000, needsLink: false) { node in node.performReboot(.dropLink) }
            return [status]
        }
    }

    /// `get_config_request` and friends: the response carries the session passkey (8 bytes). A
    /// local client does not need it (spec 13.4), so nothing checks it back.
    private func adminResponse(to admin: AdminMessage, requestId: UInt32) -> MockTransport.Reply? {
        var response = AdminMessage()
        let firmware = locked { state.firmware }
        switch admin.payloadVariant {
        case .getConfigRequest(let type)?:
            var config = Config()
            switch type {
            case .deviceConfig: config.device = firmware.device
            case .positionConfig: config.position = firmware.position
            case .loraConfig: config.lora = firmware.lora
            case .bluetoothConfig: config.bluetooth = firmware.bluetooth
            case .securityConfig: config.security = firmware.security
            default: break
            }
            response.getConfigResponse = config
        case .getOwnerRequest?:
            response.getOwnerResponse = firmware.owner
        case .getChannelRequest(let oneBased)?:
            guard (1...8).contains(Int(oneBased)) else { return nil }
            response.getChannelResponse = firmware.channels[Int(oneBased) - 1]
        default:
            return nil
        }
        let counter = locked { () -> UInt32 in
            state.passkeyCounter += 1
            return state.passkeyCounter
        }
        var passkey = Data("simkey".utf8)
        passkey.append(UInt8(truncatingIfNeeded: counter >> 8))
        passkey.append(UInt8(truncatingIfNeeded: counter))
        response.sessionPasskey = passkey
        guard let payload = try? response.serializedData() else { return nil }
        var packet = meshPacket(
            from: nodeNum, to: nodeNum, port: .adminApp, payload: payload, local: true)
        packet.packet.decoded.requestID = requestId
        return .fromRadio(packet)
    }

    // MARK: Reboots

    /// A scripted or scheduled reboot: the transaction is dropped unsaved, then the node restarts.
    func performReboot(_ mode: RestartMode) {
        locked { state.firmware.reboot() }
        switch mode {
        case .dropLink:
            beginReboot()
            transport.simulateDrop(reason: "node rebooted")
        case .inPlace:
            locked { state.rebootCount += 1 }
            var m = FromRadio()
            m.rebooted = true
            emitIfLinked([.fromRadio(m)])
        }
    }

    /// The reboot counter goes up and the node refuses connections until it has booted.
    private func beginReboot() {
        let (generation, durationMs) = locked { () -> (Int, Int64) in
            state.rebootCount += 1
            state.booting = true
            state.bootGeneration += 1
            return (state.bootGeneration, state.rebootDurationMs)
        }
        refreshConnectError()
        schedule(afterMs: durationMs, needsLink: false) { node in
            let current = node.locked { () -> Bool in
                guard node.state.bootGeneration == generation else { return false }
                node.state.booting = false
                return true
            }
            if current { node.refreshConnectError() }
        }
    }

    // MARK: Message builders

    func queueStatus(res: Int32, free: UInt32, packetId: UInt32) -> FromRadio {
        var q = QueueStatus()
        q.res = res
        q.free = free
        q.maxlen = 16
        q.meshPacketID = packetId
        var m = FromRadio()
        m.queueStatus = q
        return m
    }

    /// A routing ack (`error` NONE) or failure for `requestId`, as ROUTING_APP.
    func routingResult(requestId: UInt32, error: Routing.Error, from: UInt32, channel: UInt32) -> MockTransport.Reply {
        var routing = Routing()
        routing.errorReason = error
        var packet = meshPacket(
            from: from, to: nodeNum, port: .routingApp, payload: (try? routing.serializedData()) ?? Data(),
            channel: channel, local: true)
        packet.packet.decoded.requestID = requestId
        packet.packet.priority = .ack
        return .fromRadio(packet)
    }

    /// A decoded packet heard on the mesh; `local` ones carry no radio metrics.
    func meshPacket(
        from: UInt32, to: UInt32, port: PortNum, payload: Data, channel: UInt32 = 0, local: Bool = false
    ) -> FromRadio {
        var data = DataMessage()
        data.portnum = port
        data.payload = payload
        var p = MeshPacket()
        p.from = from
        p.to = to
        p.id = locked { () -> UInt32 in
            defer { state.nextMeshId += 1 }
            return state.nextMeshId
        }
        p.channel = channel
        p.decoded = data
        p.hopLimit = 3
        p.hopStart = 3
        p.rxTime = UInt32(clamping: max(0, clock.nowMs() / 1000))
        if !local {
            p.rxSnr = 6.5
            p.rxRssi = -75
        }
        var m = FromRadio()
        m.packet = p
        return m
    }

    func envelopePacket(from friend: UInt32, envelope: Data) -> FromRadio {
        meshPacket(from: friend, to: MeshKit.broadcastNode, port: .privateApp, payload: envelope)
    }

    func receiptPacket(from friend: UInt32, msgIds: [UInt64], reads: [UInt64] = []) -> FromRadio? {
        guard let crew = locked({ state.crew }), !(msgIds.isEmpty && reads.isEmpty) else { return nil }
        let body = EnvelopeBody.receipts(ReceiptBatch(
            sentAtMs: clock.nowMs(),
            receipts: msgIds.map { Receipt(fromNode: nodeNum, msgId: $0) },
            reads: reads.map { Receipt(fromNode: nodeNum, msgId: $0) }))
        guard let envelope = try? CrewCipher(crewKey: crew).seal(body, fromNode: friend) else { return nil }
        return envelopePacket(from: friend, envelope: envelope)
    }

    func positionPacket(from node: UInt32, to: UInt32, fix: Fix) -> FromRadio {
        let payload = (try? Self.protoPosition(fix, nowMs: clock.nowMs()).serializedData()) ?? Data()
        return meshPacket(from: node, to: to, port: .positionApp, payload: payload, local: node == nodeNum)
    }

    func nodeInfoPacket(_ friend: Friend) -> FromRadio {
        var user = User()
        user.id = String(format: "!%08x", friend.nodeNum)
        user.longName = friend.longName
        user.shortName = friend.shortName
        user.hwModel = .trackerT1000E
        return meshPacket(
            from: friend.nodeNum, to: MeshKit.broadcastNode, port: .nodeinfoApp,
            payload: (try? user.serializedData()) ?? Data())
    }

    func nodeInfo(_ friend: Friend, nowMs: Int64) -> NodeInfo {
        var info = NodeInfo()
        info.num = friend.nodeNum
        var user = User()
        user.id = String(format: "!%08x", friend.nodeNum)
        user.longName = friend.longName
        user.shortName = friend.shortName
        user.hwModel = .trackerT1000E
        info.user = user
        // A friend's position time is when it was taken; with none known (or no position) it is "now".
        let heardMs = friend.position != nil ? (friend.positionTimeMs ?? nowMs) : nowMs
        info.lastHeard = UInt32(clamping: max(0, heardMs / 1000))
        info.snr = 6.5
        info.hopsAway = 0
        if let fix = friend.position { info.position = Self.protoPosition(fix, nowMs: heardMs) }
        return info
    }

    static func protoPosition(_ fix: Fix, nowMs: Int64) -> Position {
        // A `Fix` has public fields, so one that skipped the entry points still must not trap.
        let fix = fix.clamped() ?? Fix(lat: 0, lng: 0, altitudeM: fix.altitudeM)
        var p = Position()
        p.latitudeI = Int32((fix.lat * 1e7).rounded())
        p.longitudeI = Int32((fix.lng * 1e7).rounded())
        p.altitude = fix.altitudeM
        p.time = UInt32(clamping: max(0, nowMs / 1000))
        p.precisionBits = 32
        if let sats = fix.satsInView { p.satsInView = sats }
        return p
    }
}
