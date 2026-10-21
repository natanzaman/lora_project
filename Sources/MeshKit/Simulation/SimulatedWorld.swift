import Foundation

/// A scripted radio environment: a fixed set of `SimulatedNode`s behind the same `NodeDiscovery`
/// protocol as `BLENodeDiscovery`, so a host (the demo's simulated mode, festy's mock world, tests)
/// runs unchanged without Bluetooth. Which nodes exist, their friends and scenarios are the host's
/// to choose; the world only scans them and hands out one `SimulatedLink` transport per pairing.
///
/// UNVERIFIED against real firmware (see `SimulatedNode`).
public final class SimulatedWorld: NodeDiscovery, @unchecked Sendable {
    /// One node as the scan shows it.
    public struct Entry: Sendable {
        public var id: String
        public var name: String
        public var rssi: Int
        public var node: SimulatedNode

        public init(id: String, name: String, rssi: Int, node: SimulatedNode) {
            self.id = id
            self.name = name
            self.rssi = rssi
            self.node = node
        }
    }

    public let entries: [Entry]
    /// `entries` without later duplicates of an id: what the scan shows.
    private let scanned: [Entry]
    private let clock: MeshClock
    private let scanIntervalMs: Int64
    /// One link per entry: a node's `MockTransport` has a single event reader, so every pairing has
    /// to go through the same link (it retires the previous pairing's transport).
    private let links: [String: SimulatedLink]

    /// `clock` paces the scan, so a `ManualClock` drives it in tests. An id that appears twice
    /// keeps its first entry.
    public init(entries: [Entry], clock: MeshClock = SystemClock(), scanIntervalMs: Int64 = 2_000) {
        self.entries = entries
        self.clock = clock
        // A zero interval would spin without ever suspending on a clock that returns at once.
        self.scanIntervalMs = max(1, scanIntervalMs)
        var links: [String: SimulatedLink] = [:]
        var scanned: [Entry] = []
        for entry in entries where links[entry.id] == nil {
            links[entry.id] = SimulatedLink(node: entry.node)
            scanned.append(entry)
        }
        self.links = links
        self.scanned = scanned
        // Nodes that carry personal channels hear each other's packets on the air.
        let air = SimulatedAir(nodes: entries.map(\.node))
        for node in air.nodes { node.attachAir(air) }
    }

    public func entry(_ id: String) -> Entry? { entries.first { $0.id == id } }

    /// The other crew members, on every entry's node.
    public func setFriends(_ friends: [SimulatedNode.Friend]) {
        for entry in entries { entry.node.setFriends(friends) }
    }

    // MARK: NodeDiscovery

    public func waitUntilReady() async throws {}

    public func scan() -> AsyncThrowingStream<DiscoveredNode, Error> {
        let entries = scanned
        let clock = clock
        let intervalMs = scanIntervalMs
        return AsyncThrowingStream { continuation in
            let task = Task {
                var round = 0
                while !Task.isCancelled {
                    for entry in entries {
                        // The signal wobbles a little, like a real one.
                        let wobble = (round + Int(entry.rssi.magnitude)) % 5 - 2
                        continuation.yield(DiscoveredNode(id: entry.id, name: entry.name, rssi: entry.rssi + wobble))
                    }
                    round += 1
                    do { try await clock.sleep(forMs: intervalMs) } catch { break }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func transport(for id: String, crew: CrewKey?, firstPairing: Bool) -> MeshTransport? {
        guard let entry = entry(id), let link = links[id] else { return nil }
        // The simulation needs the crew to seal its friends' texts; a real node never has it.
        entry.node.setCrew(crew)
        return link.makeTransport()
    }

    public func crewChanged(id: String, crew: CrewKey?) {
        entry(id)?.node.setCrew(crew)
    }

    public func restoredTransport(matching id: String) async -> MeshTransport? { nil }

    public func release(id: String) {}
}

/// The radio between the nodes of a `SimulatedWorld`: a packet one node sends is heard by every
/// other node (spec 15). There is no range, loss or delay; each node decides what it can read.
/// Nodes are held weakly, so the air never keeps a node alive.
final class SimulatedAir: @unchecked Sendable {
    private struct Weak { weak var node: SimulatedNode? }
    private let members: [Weak]

    /// `nodes` without repeats of the same object.
    init(nodes: [SimulatedNode]) {
        var seen = Set<ObjectIdentifier>()
        members = nodes.filter { seen.insert(ObjectIdentifier($0)).inserted }.map { Weak(node: $0) }
    }

    var nodes: [SimulatedNode] { members.compactMap(\.node) }

    func transmit(_ packet: SimulatedNode.OnAirPacket, from sender: SimulatedNode) {
        for node in nodes where node !== sender { node.hear(packet) }
    }
}

extension SimulatedNode {
    func attachAir(_ air: SimulatedAir) {
        locked { state.air = air }
    }
}
