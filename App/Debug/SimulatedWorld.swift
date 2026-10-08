#if DEBUG
import Foundation
import MeshKit

/// The "Simulated node" mode's radio environment: no Bluetooth, nothing real. Two nodes that pair
/// like FSTA and FSTB, and one that behaves like a node used over USB (decisions F2: its
/// Bluetooth pairing is refused). Every node is a MeshKit `SimulatedNode`, so crew
/// configuration runs through the real `NodeConfigExecutor`.
///
/// UNVERIFIED against real firmware (see `SimulatedNode`).
final class SimulatedWorld: NodeDiscovery, @unchecked Sendable {
    struct Entry: Sendable {
        var id: String
        var name: String
        var rssi: Int
        var node: SimulatedNode
        var link: SimulatedLink
    }

    static let friendAri = SimulatedNode.Friend(
        nodeNum: 0x51A0_2001, longName: "Ari", shortName: "ARI",
        position: .init(lat: 37.7749 + 0.0012, lng: -122.4194 + 0.0008))
    static let friendBo = SimulatedNode.Friend(
        nodeNum: 0x51A0_2002, longName: "Bo", shortName: "BO",
        position: .init(lat: 37.7749 - 0.0020, lng: -122.4194 + 0.0015))
    static let friendCy = SimulatedNode.Friend(
        nodeNum: 0x51A0_2003, longName: "Cy", shortName: "CY",
        position: .init(lat: 37.7749 + 0.0005, lng: -122.4194 - 0.0025))
    static let friends = [friendAri, friendBo, friendCy]

    let entries: [Entry]

    /// `demoInvite` and `demoPin` are fake values made for this run (the `configured` and
    /// `othercrew` scenarios need a crew the app already holds); `factory` ignores them.
    init(scenario: SimScenarioName, demoInvite: CrewInvite?, demoPin: Int?, clock: MeshClock = SystemClock()) {
        func makeNode() -> SimulatedNode {
            let node: SimulatedNode
            switch scenario {
            case .factory:
                node = SimulatedNode(scenario: .factory, clock: clock)
            case .configured:
                if let demoInvite, let demoPin {
                    node = SimulatedNode(scenario: .configured(demoInvite.crewKey, blePin: demoPin), clock: clock)
                } else {
                    node = SimulatedNode(scenario: .factory, clock: clock)
                }
            case .othercrew:
                node = SimulatedNode(scenario: .otherCrew, clock: clock)
            }
            node.setFriends(Self.friends)
            return node
        }
        let usb = SimulatedNode(scenario: .factory, clock: clock)
        usb.setPairingSucceeds(false)
        entries = [
            Self.entry(id: "5A000000-0000-4000-8000-00000000000A", name: "FSTA (simulated)", rssi: -52, node: makeNode()),
            Self.entry(id: "5A000000-0000-4000-8000-00000000000B", name: "FSTB (simulated)", rssi: -71, node: makeNode()),
            Self.entry(id: "5A000000-0000-4000-8000-00000000000C", name: "FSTX (simulated, used over USB)", rssi: -80, node: usb),
        ]
    }

    private static func entry(id: String, name: String, rssi: Int, node: SimulatedNode) -> Entry {
        Entry(id: id, name: name, rssi: rssi, node: node, link: SimulatedLink(node: node))
    }

    func entry(_ id: String) -> Entry? { entries.first { $0.id == id } }

    func waitUntilReady() async throws {}

    func scan() -> AsyncThrowingStream<DiscoveredNode, Error> {
        let entries = entries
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
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func transport(for id: String, crew: CrewKey?, firstPairing: Bool) -> MeshTransport? {
        guard let entry = entry(id) else { return nil }
        // The simulation needs the crew to seal its friends' texts; a real node never has it.
        entry.node.setCrew(crew)
        return ProbingTransport(entry.link.makeTransport())
    }

    func crewChanged(id: String, crew: CrewKey?) {
        entry(id)?.node.setCrew(crew)
    }

    func restoredTransport(matching id: String) async -> MeshTransport? { nil }

    func release(id: String) {}
}
#endif
