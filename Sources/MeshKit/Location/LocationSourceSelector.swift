import Foundation

/// Runs `LocationPolicy` (the location policy of record) on live inputs: "my location" comes from the
/// phone's GPS at launch and from the paired radio's GPS while all of A-G hold. The policy is checked
/// on every input change, every `LocationPolicy.recheckIntervalMs` on `clock` (rule 11), and at the
/// moment the hold before phone → radio ends (rule 7), when only the hold keeps the phone.
///
/// The node source is started with the selector and stays started until `stop()`. Starting it only
/// subscribes to the radio's own positions (the radio's GPS runs regardless), and the policy needs
/// them while the phone feeds, to know E and F. `Active` is the source that feeds "my location":
/// the phone source, which turns the phone's GPS on, runs only while the phone is active, and the
/// radio's fixes are passed on only while the radio is, so two GPS never feed at once (rule 13).
///
/// The map never goes blank (rules 12, 15): `latest()` / `shownFixChanges()` keep the last fix through
/// a switch, marked `.aging` until the new source's first fix, and `.lastSeen` once it is older than
/// `LocationPolicy.lastSeenAfterMs`. `myLocation()` yields only new fixes from the feeding source.
///
/// Single use: `nodeAvailability` is a one-shot stream, so create a new selector rather than
/// restarting a stopped one.
public actor LocationSourceSelector {
    public enum Active: Sendable, Equatable { case none, node, phone }

    private let node: LocationSource
    private let phone: LocationSource
    private let nodeAvailability: AsyncStream<Bool>
    private let clock: MeshClock

    private var policy = LocationPolicy()
    private var inputs: LocationPolicy.Inputs

    private let queue = LocationSerialQueue()
    private let activeOutput = LocationFanOut<Active>()
    private let fixOutput = LocationFanOut<LocationFix>()
    private let shownOutput = LocationFanOut<ShownLocationFix?>()

    private var started = false
    /// Bumped on every start and stop, so work begun by an earlier run cannot act after it.
    private var run = 0
    private var currentActive: Active = .none
    private var shown: ShownLocationFix?
    /// The radio fix last passed on while the radio feeds; nil after a switch away, so the radio's
    /// latest fix is passed on again as its first fix when it feeds again.
    private var lastFedNodeFix: LocationFix?
    private var nodeRunning = false
    private var phoneRunning = false

    private var availabilityTask: Task<Void, Never>?
    private var nodeTask: Task<Void, Never>?
    private var recheckTask: Task<Void, Never>?
    /// Wakes the policy when the hold before phone → radio ends (rule 7); `holdWakeMs` is its deadline.
    private var holdWakeTask: Task<Void, Never>?
    private var holdWakeMs: Int64?
    /// Which phone pump's fixes are accepted right now. Set before the phone starts (its first fix
    /// may arrive during `start()`), cleared before it stops.
    private var phoneAcceptToken: Int?
    private var phonePumpToken = 0
    private var phonePumpTask: Task<Void, Never>?

    /// `allowed` (rule 1), `nodePaired`, `crewMatch`, `navigating` (rule 8) and `phoneDenied`
    /// (rule 14) are the host's inputs; change them with the setters. "Connected" comes from
    /// `nodeAvailability`, the radio's fix from `node`.
    public init(
        node: LocationSource, phone: LocationSource, nodeAvailability: AsyncStream<Bool>, clock: MeshClock,
        allowed: Bool = true, nodePaired: Bool = true, crewMatch: Bool = true, navigating: Bool = false,
        phoneDenied: Bool = false
    ) {
        self.node = node
        self.phone = phone
        self.nodeAvailability = nodeAvailability
        self.clock = clock
        inputs = LocationPolicy.Inputs(
            allowed: allowed, nodePaired: nodePaired, nodeConnected: false, crewMatch: crewMatch,
            nodeFix: nil, navigating: navigating, phoneDenied: phoneDenied)
    }

    deinit {
        availabilityTask?.cancel()
        nodeTask?.cancel()
        recheckTask?.cancel()
        holdWakeTask?.cancel()
        phonePumpTask?.cancel()
    }

    /// `true` while the sender is `.ready`, `false` while `.unavailable`; repeats are dropped.
    public static func availability(from sender: PacketSender) async -> AsyncStream<Bool> {
        let events = await sender.events()
        return AsyncStream<Bool> { continuation in
            let task = Task {
                var last: Bool?
                for await event in events {
                    guard case .state(let state) = event else { continue }
                    let ready: Bool
                    switch state {
                    case .ready: ready = true
                    case .unavailable: ready = false
                    }
                    if ready != last {
                        last = ready
                        continuation.yield(ready)
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Starts on the phone (rule 2) and starts watching the radio's fixes.
    public func start() async {
        guard !started else { return }
        started = true
        run += 1
        let thisRun = run
        inputs.nodeConnected = false
        // Subscribe before the node starts, so a fix it delivers at once is not missed.
        let nodeFixes = await node.fixes()
        guard started, run == thisRun else { return }
        nodeTask = Task { [weak self] in
            for await fix in nodeFixes {
                guard let self else { return }
                await self.nodeFixArrived(fix, run: thisRun)
            }
        }
        let stream = nodeAvailability
        availabilityTask = Task { [weak self] in
            for await available in stream {
                guard let self else { return }
                await self.availabilityChanged(available, run: thisRun)
            }
        }
        let clock = clock
        recheckTask = Task { [weak self] in
            while true {
                do { try await clock.sleep(forMs: LocationPolicy.recheckIntervalMs) } catch { return }
                guard let self else { return }
                await self.recheck(run: thisRun)
            }
        }
        await queue.run { [self] in await self.startNode(run: thisRun) }
        await reevaluate()
    }

    public func stop() async {
        guard started else { return }
        started = false
        run += 1
        availabilityTask?.cancel()
        availabilityTask = nil
        nodeTask?.cancel()
        nodeTask = nil
        recheckTask?.cancel()
        recheckTask = nil
        cancelHoldWake()
        await queue.run { [self] in await self.teardown() }
    }

    public func active() -> Active { currentActive }

    /// First element is the current value.
    public func activeChanges() -> AsyncStream<Active> {
        activeOutput.subscribe(initial: currentActive)
    }

    /// Every new fix from the source feeding "my location" (what to share). An aging or old fix is
    /// never yielded again; draw from `shownFixChanges()`.
    public func myLocation() async -> AsyncStream<LocationFix> {
        fixOutput.subscribe()
    }

    /// The fix to draw and how; nil before the first fix and after `stop()`.
    public func latest() -> ShownLocationFix? { shown }

    /// First element is the current value; then every change of the shown fix or its state.
    public func shownFixChanges() -> AsyncStream<ShownLocationFix?> {
        shownOutput.subscribe(initial: shown)
    }

    // MARK: - Host inputs (each re-checks the policy)

    /// A: the host allows the radio as "my location" (rule 1).
    public func setAllowed(_ value: Bool) async {
        inputs.allowed = value
        await reevaluate()
    }

    /// B: a radio is paired.
    public func setNodePaired(_ value: Bool) async {
        inputs.nodePaired = value
        await reevaluate()
    }

    /// D: the radio is set up for this crew.
    public func setCrewMatch(_ value: Bool) async {
        inputs.crewMatch = value
        await reevaluate()
    }

    /// G: an arrow or finder is open on screen (rule 8).
    public func setNavigating(_ value: Bool) async {
        inputs.navigating = value
        await reevaluate()
    }

    /// The phone's location permission is denied or location is off (rule 14).
    public func setPhoneDenied(_ value: Bool) async {
        inputs.phoneDenied = value
        await reevaluate()
    }

    // MARK: - Inputs from the sources and the clock

    private func availabilityChanged(_ available: Bool, run thisRun: Int) async {
        guard started, run == thisRun else { return }
        inputs.nodeConnected = available
        await reevaluate()
    }

    private func nodeFixArrived(_ fix: LocationFix, run thisRun: Int) async {
        guard started, run == thisRun else { return }
        inputs.nodeFix = fix
        await reevaluate()
    }

    private func recheck(run thisRun: Int) async {
        guard started, run == thisRun else { return }
        await reevaluate()
    }

    /// Decides, then moves the sources to the decision and passes on the radio's fix if it feeds.
    private func reevaluate() async {
        guard started else { return }
        let now = clock.nowMs()
        policy.decide(inputs, nowMs: now)
        refreshShownState(nowMs: now)
        armHoldWake(nowMs: now)
        if Self.active(for: policy.source) != currentActive {
            await queue.run { [self] in await self.applyDecision() }
        }
        feedNodeFixIfFeeding()
    }

    /// When only the hold (rule 7) keeps the phone, re-checks at the moment it ends rather than on the
    /// next timer tick; any other state cancels the wake.
    private func armHoldWake(nowMs: Int64) {
        guard started, policy.source == .phone, let last = policy.lastSwitchMs,
              LocationPolicy.unmet(inputs, nowMs: nowMs).isEmpty
        else {
            cancelHoldWake()
            return
        }
        let deadline = last + LocationPolicy.switchHoldMs
        guard deadline > nowMs, deadline != holdWakeMs else { return }
        holdWakeTask?.cancel()
        holdWakeMs = deadline
        let clock = clock
        let thisRun = run
        holdWakeTask = Task { [weak self] in
            do { try await clock.sleep(untilMs: deadline) } catch { return }
            await self?.holdEnded(run: thisRun, deadline: deadline)
        }
    }

    private func holdEnded(run thisRun: Int, deadline: Int64) async {
        // A wake that fired after it was cancelled or replaced (a newer switch armed its own) does
        // nothing: clearing here would drop the newer wake's task, which `stop()` could then not cancel.
        guard run == thisRun, holdWakeMs == deadline else { return }
        holdWakeTask = nil
        holdWakeMs = nil
        await recheck(run: thisRun)
    }

    private func cancelHoldWake() {
        holdWakeTask?.cancel()
        holdWakeTask = nil
        holdWakeMs = nil
    }

    private static func active(for source: LocationSourceKind) -> Active {
        source == .node ? .node : .phone
    }

    // MARK: - Transitions (always run inside `queue`, one at a time)

    /// Moves the sources to the policy's latest decision; the decision may change during a
    /// transition's awaits, so it loops until they agree.
    private func applyDecision() async {
        while started {
            let target = Self.active(for: policy.source)
            // A switch to the radio abandoned after the phone stopped leaves `.phone` with the phone off.
            guard target != currentActive || (target == .phone && !phoneRunning) else { return }
            if target == .node { await switchToNode() } else { await switchToPhone() }
        }
    }

    private func startNode(run thisRun: Int) async {
        guard started, run == thisRun, !nodeRunning else { return }
        nodeRunning = true
        await node.start()
    }

    private func switchToNode() async {
        // Stop the phone's GPS first, so the two never feed together.
        endPhonePump()
        await stopPhone()
        // The decision may have gone back to the phone while it stopped: then do not publish `.node`.
        guard started, policy.source == .node else { return }
        currentActive = .node
        activeOutput.yield(.node)
        feedNodeFixIfFeeding()
    }

    private func switchToPhone() async {
        lastFedNodeFix = nil
        let stream = await phone.fixes()
        guard started else { return }
        endPhonePump()
        phonePumpToken += 1
        let token = phonePumpToken
        phoneAcceptToken = token
        phonePumpTask = Task { [weak self] in
            for await fix in stream {
                guard let self else { return }
                await self.phoneFixArrived(fix, token: token)
            }
        }
        if !phoneRunning {
            phoneRunning = true
            await phone.start()
        }
        // After an abandoned switch to the radio the phone was already active: nothing changed.
        guard started, currentActive != .phone else { return }
        currentActive = .phone
        activeOutput.yield(.phone)
    }

    private func teardown() async {
        endPhonePump()
        lastFedNodeFix = nil
        await stopNode()
        await stopPhone()
        if currentActive != .none {
            currentActive = .none
            activeOutput.yield(.none)
        }
        if shown != nil {
            shown = nil
            shownOutput.yield(nil)
        }
    }

    /// Late fixes from the phone pump are dropped from here on.
    private func endPhonePump() {
        phoneAcceptToken = nil
        phonePumpTask?.cancel()
        phonePumpTask = nil
    }

    private func stopNode() async {
        guard nodeRunning else { return }
        nodeRunning = false
        await node.stop()
    }

    private func stopPhone() async {
        guard phoneRunning else { return }
        phoneRunning = false
        await phone.stop()
    }

    // MARK: - Output

    private func phoneFixArrived(_ fix: LocationFix, token: Int) {
        // Once the policy has left the phone, its fixes no longer feed, even before it is stopped.
        guard started, phoneAcceptToken == token, policy.source == .phone else { return }
        deliver(fix)
    }

    /// Passes on the radio's latest fix once, while the radio feeds and the policy keeps it there.
    private func feedNodeFixIfFeeding() {
        guard started, policy.source == .node, currentActive == .node,
              let fix = inputs.nodeFix, fix != lastFedNodeFix else { return }
        lastFedNodeFix = fix
        deliver(fix)
    }

    private func deliver(_ fix: LocationFix) {
        let next = ShownLocationFix(
            fix: fix, state: LocationPolicy.fixState(of: fix, source: policy.source, nowMs: clock.nowMs()))
        if next != shown {
            shown = next
            shownOutput.yield(next)
        }
        fixOutput.yield(fix)
    }

    private func refreshShownState(nowMs: Int64) {
        guard let current = shown else { return }
        let state = LocationPolicy.fixState(of: current.fix, source: policy.source, nowMs: nowMs)
        guard state != current.state else { return }
        let next = ShownLocationFix(fix: current.fix, state: state)
        shown = next
        shownOutput.yield(next)
    }
}
