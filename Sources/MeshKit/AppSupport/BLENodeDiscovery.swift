import Foundation

/// Real Bluetooth for a phone host. Use one central per process (`shared(restoreIdentifier:)`):
/// iOS hands a node it kept connected back to the central created with the restore identifier,
/// and a second central with the same identifier would compete with the first for it.
public final class BLENodeDiscovery: NodeDiscovery {
    let central: any BLECentral
    /// Bounds the Bluetooth-ready, connect and restore waits; tests pass a manual clock.
    let clock: any MeshClock

    public convenience init(central: any BLECentral) {
        self.init(central: central, clock: SystemClock())
    }

    init(central: any BLECentral, clock: any MeshClock) {
        self.central = central
        self.clock = clock
    }

    #if canImport(CoreBluetooth)
    /// The process-wide discovery for `restoreIdentifier`; its `CoreBluetoothCentral` is built on
    /// the first call and reused by every later one (a host that builds one per crew or per screen
    /// still gets the same central).
    public static func shared(restoreIdentifier: String) -> BLENodeDiscovery {
        shared(restoreIdentifier: restoreIdentifier) { CoreBluetoothCentral(restoreIdentifier: restoreIdentifier) }
    }
    #endif

    /// The cache behind `shared(restoreIdentifier:)`; `make` runs at most once per identifier.
    static func shared(restoreIdentifier: String, make: () -> any BLECentral) -> BLENodeDiscovery {
        cache.discovery(for: restoreIdentifier) { BLENodeDiscovery(central: make()) }
    }

    private static let cache = SharedCache()

    private final class SharedCache: @unchecked Sendable {
        private let lock = NSLock()
        private var discoveries: [String: BLENodeDiscovery] = [:]

        func discovery(for identifier: String, make: () -> BLENodeDiscovery) -> BLENodeDiscovery {
            lock.withLock {
                if let existing = discoveries[identifier] { return existing }
                let made = make()
                discoveries[identifier] = made
                return made
            }
        }
    }

    // MARK: NodeDiscovery

    public func bluetoothStates() -> AsyncStream<BLECentralState>? { central.stateUpdates() }

    public func waitUntilReady() async throws {
        try await central.waitUntilPoweredOn(timeoutMs: 30_000, clock: clock)
    }

    public func scan() -> AsyncThrowingStream<DiscoveredNode, Error> {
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

    public func transport(for id: String, crew: CrewKey?, firstPairing: Bool) -> MeshTransport? {
        guard let peripheral = BLEPeripheralID(string: id) else { return nil }
        return BLETransport(
            central: central, peripheralID: peripheral, config: Self.config(firstPairing: firstPairing), clock: clock)
    }

    /// A first pairing gives up after the default 20 s (the PIN dialog has its own, longer limit);
    /// a reconnect waits for the node indefinitely, which iOS can do in the background.
    static func config(firstPairing: Bool) -> BLETransportConfig {
        firstPairing ? BLETransportConfig() : BLETransportConfig(connectTimeoutMs: nil)
    }

    /// A restored link is a reconnect: it waits for the node like one, without the 20 s limit.
    public func restoredTransport(matching id: String) async -> MeshTransport? {
        guard let peripheral = BLEPeripheralID(string: id) else { return nil }
        return await BLETransport.restored(
            central: central, matching: peripheral, config: Self.config(firstPairing: false), clock: clock)
    }

    public func release(id: String) {}
}
