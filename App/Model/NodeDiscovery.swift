import Foundation
import MeshKit

/// One advertisement, reduced to what the model needs.
struct DiscoveredNode: Sendable, Equatable {
    var id: String
    var name: String?
    var rssi: Int?
}

/// How the runtime finds and reaches nodes. One implementation talks CoreBluetooth, the other a
/// `SimulatedNode`, so the model above is identical in both worlds.
protocol NodeDiscovery: AnyObject, Sendable {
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
    /// Called when the runtime stops using a node's transport.
    func release(id: String)
    /// The crew changed while the node's link stays up. Only a simulated node needs to know (it seals
    /// its friends' texts with the crew); a real one never has the key.
    func crewChanged(id: String, crew: CrewKey?)
}

extension NodeDiscovery {
    func bluetoothStates() -> AsyncStream<BLECentralState>? { nil }
    func crewChanged(id: String, crew: CrewKey?) {}
}

/// Remembers the last error a transport's `connect()` threw, so the runtime can explain a failed
/// connect (the session only logs its text).
final class ProbingTransport: MeshTransport, @unchecked Sendable {
    private let inner: MeshTransport
    private let lock = NSLock()
    private var failure: Error?

    var events: AsyncStream<TransportEvent> { inner.events }

    init(_ inner: MeshTransport) {
        self.inner = inner
    }

    var lastConnectError: Error? { lock.withLock { failure } }

    func connect() async throws {
        do {
            try await inner.connect()
            lock.withLock { failure = nil }
        } catch {
            lock.withLock { failure = error }
            throw error
        }
    }

    func disconnect() async { await inner.disconnect() }

    func send(_ toRadio: Data) async throws { try await inner.send(toRadio) }
}

/// Real Bluetooth. The central is created once at launch with the restore identifier, because
/// iOS hands the connected node back to it when it relaunches the app.
final class BLENodeDiscovery: NodeDiscovery, @unchecked Sendable {
    static let restoreIdentifier = "com.natanzaman.meshkitdemo.central"

    let central: CoreBluetoothCentral

    init() {
        central = CoreBluetoothCentral(restoreIdentifier: Self.restoreIdentifier)
    }

    func bluetoothStates() -> AsyncStream<BLECentralState>? { central.stateUpdates() }

    func waitUntilReady() async throws {
        try await central.waitUntilPoweredOn(timeoutMs: 30_000)
    }

    func scan() -> AsyncThrowingStream<DiscoveredNode, Error> {
        let central = central
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await found in central.scan(services: [MeshtasticBLE.service]) {
                        continuation.yield(DiscoveredNode(id: found.id.description, name: found.name, rssi: found.rssi))
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func transport(for id: String, crew: CrewKey?, firstPairing: Bool) -> MeshTransport? {
        guard let peripheral = BLEPeripheralID(string: id) else { return nil }
        // A first pairing gives up after the default 20 s (the PIN dialog has its own, longer limit);
        // a reconnect waits for the node indefinitely, which iOS can do in the background.
        let config = firstPairing ? BLETransportConfig() : BLETransportConfig(connectTimeoutMs: nil)
        return ProbingTransport(BLETransport(central: central, peripheralID: peripheral, config: config))
    }

    func restoredTransport(matching id: String) async -> MeshTransport? {
        // The restored list is final only once the central reported a state other than `.unknown`.
        let central = central
        _ = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for await state in central.stateUpdates() where state != .unknown { return true }
                return false
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        guard let restored = BLETransport.restored(central: central),
              restored.peripheralID.description == id
        else { return nil }
        return ProbingTransport(restored)
    }

    func release(id: String) {}
}
