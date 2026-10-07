import Foundation
import MeshProto

/// What a configuration run found and did. Setting ids only (spec 13.4): never a
/// PSK, PIN or other value.
public struct NodeConfigReport: Sendable, Equatable, Codable {
    public var layout: NodeConfigLayout
    /// Setting ids that differed before anything was written, in plan order.
    public var differs: [String]
    /// Steps written, in order (operation names only).
    public var written: [String]
    /// Setting ids that still differ after the readback; empty means configured.
    /// In check-only mode nothing is written and this equals `differs`.
    public var remaining: [String]
    public var checkOnly: Bool

    public var isConfigured: Bool { remaining.isEmpty }

    public init(
        layout: NodeConfigLayout = .crewOnly, differs: [String] = [], written: [String] = [],
        remaining: [String] = [], checkOnly: Bool = false
    ) {
        self.layout = layout
        self.differs = differs
        self.written = written
        self.remaining = remaining
        self.checkOnly = checkOnly
    }
}

/// The outcome of an SOS (spec 13.6). `channelRemoved == false` means the public
/// channel may still be on the node: the connect guard retries on the next connect.
public struct NodeConfigSOSReport: Sendable, Equatable, Codable {
    /// The node queued the SOS text (`QueueStatus.res` 0).
    public var sent: Bool
    /// The readback shows no channel above 0 enabled.
    public var channelRemoved: Bool
    /// What went wrong, in step order; empty on success.
    public var failures: [String]

    public init(sent: Bool = false, channelRemoved: Bool = false, failures: [String] = []) {
        self.sent = sent
        self.channelRemoved = channelRemoved
        self.failures = failures
    }
}

public enum NodeConfigGuardEvent: Sendable, Equatable {
    /// Extra channels were found after a connect and removal was attempted.
    case removed(NodeConfigReport)
    case failed(NodeConfigError)
}

/// Configures the connected node through a `Session`: reads its state from the
/// config dump, writes only what differs (idempotent), reads back. Also the SOS
/// sequence and the extra-channel cleanup after every connect (spec 13.4 to 13.6).
///
/// Operations run one at a time; a second call waits for the first.
public actor NodeConfigExecutor {
    public struct Timeouts: Sendable, Equatable {
        /// For the node's QueueStatus after each admin write.
        public var writeMs: Int64
        /// For the link to go down after `commit_edit_settings` (the firmware reboots
        /// 7 s after it); past this the executor re-reads on the live link instead.
        public var rebootStartMs: Int64
        /// For the session to be ready again after the reboot (a first BLE pairing
        /// can take a while).
        public var reconnectMs: Int64
        /// For a fresh config dump on a live link.
        public var refreshMs: Int64

        public init(writeMs: Int64 = 10_000, rebootStartMs: Int64 = 20_000, reconnectMs: Int64 = 90_000,
                    refreshMs: Int64 = 30_000) {
            self.writeMs = writeMs
            self.rebootStartMs = rebootStartMs
            self.reconnectMs = reconnectMs
            self.refreshMs = refreshMs
        }
    }

    private let session: Session
    private let clock: MeshClock
    private let timeouts: Timeouts

    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var guardTask: Task<Void, Never>?
    private var guardContinuation: AsyncStream<NodeConfigGuardEvent>.Continuation?

    public init(session: Session, clock: MeshClock = SystemClock(), timeouts: Timeouts = .init()) {
        self.session = session
        self.clock = clock
        self.timeouts = timeouts
    }

    deinit {
        guardTask?.cancel()
        guardContinuation?.finish()
    }

    // MARK: Public

    /// Check-only: compares and reports, writes nothing.
    public func check(crewKey: CrewKey, options: NodeConfigOptions = .init()) async throws -> NodeConfigReport {
        let plan = try NodeConfigPlan(crewKey: crewKey, options: options)
        return try await exclusive {
            let watcher = await NodeConfigWatcher(session: self.session, clock: self.clock)
            defer { watcher.stop() }
            let (_, state) = try await self.completeState(watcher: watcher)
            let differs = plan.diff(against: state).differs
            return NodeConfigReport(differs: differs, remaining: differs, checkOnly: true)
        }
    }

    /// Writes what differs, then reads back. Throws when a write fails; a readback
    /// that still differs is reported in `remaining`, not retried.
    public func apply(crewKey: CrewKey, options: NodeConfigOptions = .init()) async throws -> NodeConfigReport {
        let plan = try NodeConfigPlan(crewKey: crewKey, options: options)
        return try await exclusive {
            try await self.run(plan)
        }
    }

    /// Spec 13.5: disables every enabled channel above 0, highest first, then reads back.
    public func removeExtraChannels() async throws -> NodeConfigReport {
        try await exclusive {
            try await self.runRemoval()
        }
    }

    /// Spec 13.6: adds the public channel at index 1, broadcasts `text` on it, removes
    /// it again (always attempted) and reads back.
    public func sendSOS(_ text: String) async throws -> NodeConfigSOSReport {
        let payload = Data(text.utf8)
        guard (1...NodeConfigSOS.maxTextBytes).contains(payload.count) else { throw NodeConfigError.badSOSText }
        return try await exclusive {
            try await self.runSOS(payload)
        }
    }

    /// Runs `removeExtraChannels` after every completed handshake (spec 13.5). The
    /// stream reports only connects that found extra channels, and failures.
    public func startConnectGuard() async -> AsyncStream<NodeConfigGuardEvent> {
        guardTask?.cancel()
        guardContinuation?.finish()
        let (stream, continuation) = AsyncStream<NodeConfigGuardEvent>.makeStream(bufferingPolicy: .unbounded)
        guardContinuation = continuation
        let events = await session.sessionEvents()
        guardTask = Task { [weak self] in
            for await event in events {
                guard case .handshakeComplete = event else { continue }
                guard let self else { return }
                await self.connectGuardFired()
            }
        }
        return stream
    }

    public func stopConnectGuard() {
        guardTask?.cancel()
        guardTask = nil
        guardContinuation?.finish()
        guardContinuation = nil
    }

    // MARK: Runs

    private func run(_ plan: NodeConfigPlan) async throws -> NodeConfigReport {
        let watcher = await NodeConfigWatcher(session: session, clock: clock)
        defer { watcher.stop() }
        let (me, state) = try await completeState(watcher: watcher)
        let diff = plan.diff(against: state)
        guard !diff.writes.isEmpty else { return NodeConfigReport() }

        var current = state
        var written: [String] = []
        var committed = false
        for step in diff.writes {
            if step == .commitEditSettings {
                let before = watcher.snapshot()
                try await write(step, state: current, to: me, watcher: watcher, linkLossOK: true)
                written.append(step.label)
                committed = true
                try await waitForReboot(since: before, watcher: watcher)
            } else {
                try await write(step, state: current, to: me, watcher: watcher)
                written.append(step.label)
                current = step.applied(to: current)
            }
        }
        if !committed { try await refresh(watcher: watcher) }
        let after = try await readyState().1
        return NodeConfigReport(differs: diff.differs, written: written, remaining: plan.diff(against: after).differs)
    }

    private func runRemoval() async throws -> NodeConfigReport {
        let watcher = await NodeConfigWatcher(session: session, clock: clock)
        defer { watcher.stop() }
        let (me, state) = try await completeState(watcher: watcher)
        let extra = state.enabledExtraChannels
        guard !extra.isEmpty else { return NodeConfigReport() }
        var written: [String] = []
        for index in extra.reversed() {
            let step = NodeConfigStep.disableChannel(index)
            try await write(step, state: state, to: me, watcher: watcher)
            written.append(step.label)
        }
        try await refresh(watcher: watcher)
        let after = try await readyState().1
        return NodeConfigReport(
            differs: extra.map { "channel[\($0)].role" }, written: written,
            remaining: after.enabledExtraChannels.map { "channel[\($0)].role" })
    }

    private func runSOS(_ payload: Data) async throws -> NodeConfigSOSReport {
        let watcher = await NodeConfigWatcher(session: session, clock: clock)
        defer { watcher.stop() }
        let (me, state) = try await completeState(watcher: watcher)
        guard state.enabledExtraChannels.isEmpty else { throw NodeConfigError.extraChannelsPresent }

        var report = NodeConfigSOSReport()
        var added = false
        do {
            try await write(.setChannel(NodeConfigSOS.add), state: state, to: me, watcher: watcher)
            added = true
        } catch {
            report.failures.append("add channel: \(Self.describe(error))")
        }
        if added {
            do {
                let packet = OutgoingPacket(
                    portNum: Int(PortNum.textMessageApp.rawValue), payload: payload, to: MeshKit.broadcastNode,
                    channel: UInt32(NodeConfigSOS.channelIndex), wantAck: false, hopLimit: MeshKit.defaultHopLimit)
                try await sendAndWait(packet, label: "sos text", watcher: watcher)
                report.sent = true
            } catch {
                report.failures.append("send: \(Self.describe(error))")
            }
        }
        // Attempted whatever happened above: a failed add may still have landed.
        do {
            try await write(.disableChannel(NodeConfigSOS.channelIndex), state: state, to: me, watcher: watcher)
        } catch {
            report.failures.append("remove channel: \(Self.describe(error))")
        }
        do {
            try await refresh(watcher: watcher)
            report.channelRemoved = try await readyState().1.enabledExtraChannels.isEmpty
            if !report.channelRemoved { report.failures.append("readback: a channel above 0 is still enabled") }
        } catch {
            report.failures.append("readback: \(Self.describe(error))")
        }
        return report
    }

    private func connectGuardFired() async {
        do {
            let report = try await removeExtraChannels()
            if !report.differs.isEmpty { guardContinuation?.yield(.removed(report)) }
        } catch let error as NodeConfigError {
            guardContinuation?.yield(.failed(error))
        } catch {
            guardContinuation?.yield(.failed(.writeFailed(step: "connect guard", reason: Self.describe(error))))
        }
    }

    // MARK: Steps

    private func readyState() async throws -> (UInt32, NodeConfigState) {
        guard case .ready(let me) = await session.state(), let state = await session.nodeConfigState() else {
            throw NodeConfigError.notReady
        }
        return (me, state)
    }

    /// The ready state, re-read once if the dump lacked a channel slot or our own
    /// user: planning against defaults could disable nothing or reset `is_licensed`.
    private func completeState(watcher: NodeConfigWatcher) async throws -> (UInt32, NodeConfigState) {
        let first = try await readyState()
        if first.1.isComplete { return first }
        try await refresh(watcher: watcher)
        let second = try await readyState()
        guard second.1.isComplete else { throw NodeConfigError.incompleteConfig }
        return second
    }

    /// One admin message to our own node (spec 13.4 "Sending admin messages").
    private func write(
        _ step: NodeConfigStep, state: NodeConfigState, to me: UInt32, watcher: NodeConfigWatcher,
        linkLossOK: Bool = false
    ) async throws {
        guard let admin = step.adminMessage(current: state) else { return }
        let payload: Data
        do {
            payload = try admin.serializedData()
        } catch {
            throw NodeConfigError.writeFailed(step: step.label, reason: "could not encode")
        }
        let packet = OutgoingPacket(
            portNum: Int(PortNum.adminApp.rawValue), payload: payload, to: me, channel: 0, wantAck: false)
        try await sendAndWait(packet, label: step.label, watcher: watcher, linkLossOK: linkLossOK)
    }

    /// Sends and waits for the node's QueueStatus. `linkLossOK`: BLE goes down at
    /// `commit_edit_settings`, possibly before its QueueStatus.
    private func sendAndWait(
        _ packet: OutgoingPacket, label: String, watcher: NodeConfigWatcher, linkLossOK: Bool = false
    ) async throws {
        let id: UInt32
        do {
            id = try await session.send(packet)
        } catch PacketSendError.notReady {
            throw NodeConfigError.notReady
        } catch {
            throw NodeConfigError.writeFailed(step: label, reason: Self.describe(error))
        }
        let outcome = await watcher.wait(timeoutMs: timeouts.writeMs) { snapshot in
            snapshot.outcomes[id]?.first { $0 != .heardOnMesh }
        }
        switch outcome {
        case .handedToNode?:
            return
        case .rejectedByNode(let code)?:
            throw NodeConfigError.writeRejected(step: label, code: code)
        case .linkLost?:
            if linkLossOK { return }
            throw NodeConfigError.writeFailed(step: label, reason: "link lost")
        case .failed(_, let name)?:
            throw NodeConfigError.writeFailed(step: label, reason: name)
        case .heardOnMesh?, nil:
            throw NodeConfigError.timedOut("no QueueStatus for \(label)")
        }
    }

    /// The commit reboots the node: wait for the link (or the handshake) to go, then
    /// for a new handshake. A node that never goes down is re-read in place.
    private func waitForReboot(since before: NodeConfigWatcher.Snapshot, watcher: NodeConfigWatcher) async throws {
        let wentDown = await watcher.wait(timeoutMs: timeouts.rebootStartMs) { s in
            s.leftReady > before.leftReady ? true : nil
        }
        guard wentDown != nil else {
            try await refresh(watcher: watcher)
            return
        }
        let back = await watcher.wait(timeoutMs: timeouts.reconnectMs) { s in
            s.handshakes > before.handshakes && s.isReady ? true : nil
        }
        guard back != nil else { throw NodeConfigError.timedOut("the node did not come back after the reboot") }
    }

    private func refresh(watcher: NodeConfigWatcher) async throws {
        let before = watcher.snapshot()
        do {
            try await session.refreshConfig()
        } catch {
            throw NodeConfigError.notReady
        }
        let done = await watcher.wait(timeoutMs: timeouts.refreshMs) { s in
            s.handshakes > before.handshakes && s.isReady ? true : nil
        }
        guard done != nil else { throw NodeConfigError.timedOut("no fresh config dump") }
    }

    // MARK: Serialisation

    private func exclusive<T: Sendable>(_ body: () async throws -> T) async throws -> T {
        while busy {
            await withCheckedContinuation { waiters.append($0) }
        }
        busy = true
        defer {
            busy = false
            if !waiters.isEmpty { waiters.removeFirst().resume() }
        }
        return try await body()
    }

    private static func describe(_ error: Error) -> String {
        switch error {
        case NodeConfigError.notReady: return "not ready"
        case NodeConfigError.writeRejected(_, let code): return "refused by the node (\(code))"
        case NodeConfigError.writeFailed(_, let reason): return reason
        case NodeConfigError.timedOut(let what): return what
        case NodeConfigError.incompleteConfig: return "incomplete config download"
        case let e as NodeConfigError: return String(describing: e)
        case let e as PacketSendError: return String(describing: e)
        default: return "error"
        }
    }
}

/// Records the session's results and handshakes from before the first write, so a
/// result that arrives before `send` returns is not missed.
final class NodeConfigWatcher: @unchecked Sendable {
    struct Snapshot: Sendable {
        var outcomes: [UInt32: [PacketOutcome]] = [:]
        var handshakes = 0
        /// Times the session left `.ready`.
        var leftReady = 0
        var isReady = false
    }

    private struct Waiter {
        var check: @Sendable (Snapshot) -> Any?
        var continuation: CheckedContinuation<Any?, Never>
        var timer: Task<Void, Never>?
    }

    private let lock = NSLock()
    private let clock: MeshClock
    private var state = Snapshot()
    private var waiters: [Int: Waiter] = [:]
    private var nextId = 0
    private var tasks: [Task<Void, Never>] = []

    init(session: Session, clock: MeshClock) async {
        self.clock = clock
        let sender = await session.events()
        let events = await session.sessionEvents()
        if case .ready = await session.state() { state.isReady = true }
        tasks.append(Task { [weak self] in
            for await event in sender {
                if case .result(let id, let outcome) = event { self?.update { $0.outcomes[id, default: []].append(outcome) } }
            }
        })
        tasks.append(Task { [weak self] in
            for await event in events {
                switch event {
                case .handshakeComplete: self?.update { $0.handshakes += 1 }
                case .state(let s):
                    self?.update { snapshot in
                        let ready: Bool
                        if case .ready = s { ready = true } else { ready = false }
                        if snapshot.isReady, !ready { snapshot.leftReady += 1 }
                        snapshot.isReady = ready
                    }
                default: break
                }
            }
        })
    }

    func stop() {
        for task in tasks { task.cancel() }
        let pending: [Waiter] = locked {
            let all = Array(waiters.values)
            waiters.removeAll()
            return all
        }
        for waiter in pending {
            waiter.timer?.cancel()
            waiter.continuation.resume(returning: nil)
        }
    }

    func snapshot() -> Snapshot { locked { state } }

    /// Waits until `check` returns non-nil, or nil after `timeoutMs`.
    func wait<T: Sendable>(timeoutMs: Int64, _ check: @escaping @Sendable (Snapshot) -> T?) async -> T? {
        let result: Any? = await withCheckedContinuation { (continuation: CheckedContinuation<Any?, Never>) in
            let ready: Any?? = locked {
                if let value = check(state) { return .some(value) }
                let id = nextId
                nextId += 1
                let timer = Task { [weak self, clock] in
                    do { try await clock.sleep(forMs: timeoutMs) } catch { return }
                    self?.expire(id)
                }
                waiters[id] = Waiter(check: { check($0) }, continuation: continuation, timer: timer)
                return .none
            }
            if case .some(let value) = ready { continuation.resume(returning: value) }
        }
        return result as? T
    }

    private func update(_ change: (inout Snapshot) -> Void) {
        let fired: [(Waiter, Any)] = locked {
            change(&state)
            var out: [(Waiter, Any)] = []
            for (id, waiter) in waiters {
                if let value = waiter.check(state) {
                    waiters[id] = nil
                    out.append((waiter, value))
                }
            }
            return out
        }
        for (waiter, value) in fired {
            waiter.timer?.cancel()
            waiter.continuation.resume(returning: value)
        }
    }

    private func expire(_ id: Int) {
        guard let waiter = locked({ waiters.removeValue(forKey: id) }) else { return }
        waiter.continuation.resume(returning: nil)
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}
