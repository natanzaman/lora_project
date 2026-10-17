import Foundation

/// One advertisement, reduced to what a host needs.
public struct DiscoveredNode: Sendable, Equatable {
    public var id: String
    public var name: String?
    public var rssi: Int?

    public init(id: String, name: String? = nil, rssi: Int? = nil) {
        self.id = id
        self.name = name
        self.rssi = rssi
    }
}

/// How a phone host finds and reaches nodes. One implementation talks CoreBluetooth
/// (`BLENodeDiscovery`), another a `SimulatedNode` (`SimulatedWorld`), so the host above is
/// identical in both worlds.
public protocol NodeDiscovery: AnyObject, Sendable {
    /// The phone's Bluetooth state, the current one first, then every change. nil when there is no
    /// radio to watch (a simulated run).
    func bluetoothStates() -> AsyncStream<BLECentralState>?
    /// Waits until Bluetooth is usable. Throws `BLEError.unavailable` when it is off or not allowed.
    func waitUntilReady() async throws
    /// Advertisements until the consumer stops iterating; repeats report signal changes.
    func scan() -> AsyncThrowingStream<DiscoveredNode, Error>
    /// A transport for this node. `firstPairing`: the user is waiting at the PIN dialog (bounded
    /// connect time); false means a background reconnect that may wait for the node to come back.
    func transport(for id: String, crew: CrewKey?, firstPairing: Bool) -> MeshTransport?
    /// After a launch by the system (iOS state restoration): the transport for the node the system
    /// kept connected, when it is `id`. nil when there is none.
    func restoredTransport(matching id: String) async -> MeshTransport?
    /// Called when the host stops using a node's transport.
    func release(id: String)
    /// The crew changed while the node's link stays up. Only a simulated node needs to know (it seals
    /// its friends' texts with the crew); a real one never has the key.
    func crewChanged(id: String, crew: CrewKey?)
}

extension NodeDiscovery {
    public func bluetoothStates() -> AsyncStream<BLECentralState>? { nil }
    public func crewChanged(id: String, crew: CrewKey?) {}
}
