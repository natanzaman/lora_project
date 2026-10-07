import Foundation

/// Decides which source feeds "my location": the node's GPS whenever a node is paired
/// and ready, the phone's GPS only when there is no node. This keeps the phone GPS
/// off all day. Never runs both sources at once.
///
/// Single use: `nodeAvailability` is a one-shot stream, so create a new selector
/// rather than restarting a stopped one.
public actor LocationSourceSelector {
    public enum Active: Sendable, Equatable { case none, node, phone }

    private let node: LocationSource
    private let phone: LocationSource
    private let nodeAvailability: AsyncStream<Bool>
    private let clock: MeshClock
    private let handoverDelayMs: Int64
    private let nodePaired: Bool

    private let queue = LocationSerialQueue()
    private let activeOutput = LocationFanOut<Active>()
    private let fixOutput = LocationFanOut<LocationFix>()

    private var started = false
    private var currentActive: Active = .none
    private var newest: LocationFix?
    /// Latest availability seen; false until the node says otherwise.
    private var nodeAvailable = false
    private var nodeRunning = false
    private var phoneRunning = false

    private var availabilityTask: Task<Void, Never>?
    private var handoverTask: Task<Void, Never>?
    /// Invalidates a pending handover (cancelled, or superseded) even if its sleep already finished.
    private var handoverToken = 0
    /// Which source's fixes are accepted right now. Set before the source starts
    /// (its first fix may arrive during `start()`), cleared before the old one stops.
    private var acceptToken: Int?
    private var pumpToken = 0
    private var pumpTask: Task<Void, Never>?

    public init(
        node: LocationSource, phone: LocationSource, nodeAvailability: AsyncStream<Bool>,
        clock: MeshClock, handoverDelayMs: Int64 = 15_000, nodePaired: Bool = true
    ) {
        self.node = node
        self.phone = phone
        self.nodeAvailability = nodeAvailability
        self.clock = clock
        self.handoverDelayMs = handoverDelayMs
        self.nodePaired = nodePaired
    }

    deinit {
        availabilityTask?.cancel()
        handoverTask?.cancel()
        pumpTask?.cancel()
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

    public func start() async {
        guard !started else { return }
        started = true
        nodeAvailable = false
        let stream = nodeAvailability
        availabilityTask = Task { [weak self] in
            for await available in stream {
                guard let self else { return }
                await self.handle(available: available)
            }
        }
        // Until the node says it is ready we treat it as absent: the delay clock
        // starts now, so launching before the BLE link is up does not wake the phone GPS.
        await handle(available: false)
    }

    public func stop() async {
        guard started else { return }
        started = false
        availabilityTask?.cancel()
        availabilityTask = nil
        cancelHandover()
        await queue.run { [self] in await self.teardown() }
    }

    public func active() -> Active { currentActive }

    /// First element is the current value.
    public func activeChanges() -> AsyncStream<Active> {
        activeOutput.subscribe(initial: currentActive)
    }

    public func myLocation() async -> AsyncStream<LocationFix> {
        fixOutput.subscribe()
    }

    public func latest() -> LocationFix? { newest }

    // MARK: - Availability handling

    private func handle(available: Bool) async {
        guard started else { return }
        nodeAvailable = available
        if available {
            cancelHandover()
            await queue.run { [self] in await self.switchTo(.node) }
        } else if currentActive == .phone {
            // Already on the phone; nothing to wait for.
            cancelHandover()
        } else if !nodePaired && currentActive == .none {
            // No node was ever paired: nothing to wait for.
            await queue.run { [self] in await self.switchTo(.phone) }
        } else if handoverTask == nil {
            scheduleHandover()
        }
    }

    private func scheduleHandover() {
        handoverToken += 1
        let token = handoverToken
        let delay = handoverDelayMs
        let clock = clock
        handoverTask = Task { [weak self] in
            do { try await clock.sleep(forMs: delay) } catch { return }
            await self?.handoverElapsed(token: token)
        }
    }

    private func cancelHandover() {
        handoverToken += 1
        handoverTask?.cancel()
        handoverTask = nil
    }

    private func handoverElapsed(token: Int) async {
        guard token == handoverToken else { return }
        await queue.run { [self] in
            // Re-checked inside the queue: the node may have returned while we waited our turn.
            guard await self.handoverStillWanted(token: token) else { return }
            await self.switchTo(.phone)
        }
    }

    private func handoverStillWanted(token: Int) -> Bool {
        guard token == handoverToken, started, !nodeAvailable else { return false }
        handoverTask = nil
        return true
    }

    // MARK: - Transitions (always run inside `queue`, one at a time)

    private func switchTo(_ target: Active) async {
        guard started, target != currentActive else { return }
        // The facts may have changed while this waited in the queue.
        if target == .node && !nodeAvailable { return }
        if target == .phone && nodeAvailable { return }

        beginTransition()
        // Stop the old source first so the two are never running together.
        if target == .node { await stopPhone() } else { await stopNode() }
        guard started else { return }

        let source: LocationSource = target == .node ? node : phone
        let stream = await source.fixes()
        pumpToken += 1
        let token = pumpToken
        acceptToken = token
        pumpTask = Task { [weak self] in
            for await fix in stream {
                guard let self else { return }
                await self.deliver(fix, token: token)
            }
        }
        if target == .node { nodeRunning = true } else { phoneRunning = true }
        await source.start()

        currentActive = target
        activeOutput.yield(target)
    }

    private func teardown() async {
        beginTransition()
        await stopNode()
        await stopPhone()
        if currentActive != .none {
            currentActive = .none
            activeOutput.yield(.none)
        }
    }

    /// Late fixes from the outgoing source are dropped from here on, and `latest()` clears.
    private func beginTransition() {
        acceptToken = nil
        pumpTask?.cancel()
        pumpTask = nil
        newest = nil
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

    private func deliver(_ fix: LocationFix, token: Int) {
        guard acceptToken == token else { return }
        newest = fix
        fixOutput.yield(fix)
    }
}
