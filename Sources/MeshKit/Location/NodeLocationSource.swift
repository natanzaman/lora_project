import Foundation

/// "My location" from the paired node's GPS: filters the Session's stream of every
/// `NodePosition` (mine and friends') down to my own node. A fix's time is the rule 10 time
/// (`NodePosition.myFixTimeMs(nowMs:)`, read with `clock`): a position without one is dropped.
public actor NodeLocationSource: LocationSource {
    public nonisolated let kind: LocationSourceKind = .node

    private let positions: @Sendable () async -> AsyncStream<NodePosition>
    private let myNodeNum: @Sendable () async -> UInt32?
    private let clock: MeshClock
    private let queue = LocationSerialQueue()
    private let output = LocationFanOut<LocationFix>()

    private var task: Task<Void, Never>?
    /// Bumped on every start/stop so a position still in flight from an old
    /// subscription cannot be emitted after `stop()`.
    private var generation = 0
    private var lastEmitted: (nodeNum: UInt32, timeMs: Int64)?

    public init(
        positions: @escaping @Sendable () async -> AsyncStream<NodePosition>,
        myNodeNum: @escaping @Sendable () async -> UInt32?,
        clock: MeshClock = SystemClock()
    ) {
        self.positions = positions
        self.myNodeNum = myNodeNum
        self.clock = clock
    }

    deinit { task?.cancel() }

    public func start() async {
        await queue.run { [self] in await self.doStart() }
    }

    public func stop() async {
        await queue.run { [self] in await self.doStop() }
    }

    public func fixes() async -> AsyncStream<LocationFix> {
        output.subscribe()
    }

    private func doStart() async {
        guard task == nil else { return }
        generation += 1
        let gen = generation
        // A fresh subscription may replay the node's last position; do not let a
        // timestamp from a previous run swallow it.
        lastEmitted = nil
        let stream = await positions()
        task = Task { [weak self] in
            for await position in stream {
                guard let self else { return }
                await self.handle(position, generation: gen)
            }
        }
    }

    private func doStop() {
        generation += 1
        task?.cancel()
        task = nil
    }

    private func handle(_ position: NodePosition, generation gen: Int) async {
        // Positions seen before our node number is known are ignored, not buffered.
        guard let mine = await myNodeNum() else { return }
        guard gen == generation, position.nodeNum == mine else { return }
        // Rule 10: a NodeDB copy with no plausible, recent stamp is dropped (R3): its receive time is
        // when the dump arrived, so it would pass a fix of unknown age off as fresh "my location". A
        // stamp from a node clock running ahead is not trusted either.
        guard let time = position.myFixTimeMs(nowMs: clock.nowMs()) else { return }
        if let last = lastEmitted, last.nodeNum == mine, time <= last.timeMs { return }
        lastEmitted = (mine, time)
        output.yield(LocationFix(
            lat: position.lat, lng: position.lng,
            altitudeM: position.altitudeM,
            accuracyM: position.coarseAccuracyM,
            fixTimeMs: time, source: .node, nodeNum: mine,
            precisionBits: position.precisionBits > 0 ? position.precisionBits : nil
        ))
    }
}
