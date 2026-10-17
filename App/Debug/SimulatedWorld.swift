#if DEBUG
import Foundation
import MeshKit

/// The "Simulated node" mode's radio environment, built on MeshKit's `SimulatedWorld`: no
/// Bluetooth, nothing real. Two nodes that pair like FSTA and FSTB, and one that behaves like a
/// node used over USB (decisions F2: its Bluetooth pairing is refused). Every node is a MeshKit
/// `SimulatedNode`, so crew configuration runs through the real `NodeConfigExecutor`.
///
/// UNVERIFIED against real firmware (see `SimulatedNode`).
enum DemoWorld {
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

    /// `demoInvite` and `demoPin` are fake values made for this run (the `configured` and
    /// `othercrew` scenarios need a crew the app already holds); `factory` ignores them.
    static func make(
        scenario: SimScenarioName, demoInvite: CrewInvite?, demoPin: Int?, clock: MeshClock = SystemClock()
    ) -> SimulatedWorld {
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
            node.setFriends(friends)
            return node
        }
        // The USB node has no friends: its pairing never gets that far.
        let usb = SimulatedNode(scenario: .factory, clock: clock)
        usb.setPairingSucceeds(false)
        return SimulatedWorld(
            entries: [
                .init(id: "5A000000-0000-4000-8000-00000000000A", name: "FSTA (simulated)", rssi: -52, node: makeNode()),
                .init(id: "5A000000-0000-4000-8000-00000000000B", name: "FSTB (simulated)", rssi: -71, node: makeNode()),
                .init(id: "5A000000-0000-4000-8000-00000000000C", name: "FSTX (simulated, used over USB)", rssi: -80, node: usb),
            ],
            clock: clock)
    }
}
#endif
