import Foundation

// A thin seam over CoreBluetooth so `BLETransport` can be tested against a fake
// peripheral with no radio. `CoreBluetoothCentral` is the real implementation;
// nothing here imports CoreBluetooth or knows about Meshtastic.
//
// Rules every implementation follows (the fakes in the tests too):
// - All methods may be called from any task or thread.
// - A value update for a characteristic that has a `read` pending resolves that
//   read; every other update is a notification on `BLEPeripheral.events`.
// - Per characteristic, at most one read, one write and one notify change are
//   outstanding at a time; a second concurrent one throws `BLEError.busy`.
//   Different characteristics may overlap. The same holds for `discover`.
// - One connect attempt per peripheral at a time (a second one fails). A
//   `connect` while a handle for that peripheral is live supersedes it: the old
//   handle ends with `.disconnected`, the link itself stays up.
// - When a link drops, every pending operation throws `BLEError.disconnected`
//   and `events` yields one `.disconnected` and finishes. The relative order of
//   those two is not defined.
// - Operations cannot be cancelled: an ATT request runs until the peripheral
//   answers or the link drops. To give up, call `disconnect()`.

/// A Bluetooth LE service or characteristic UUID, in the form CoreBluetooth
/// prints it: uppercase hyphenated 128-bit, or 4 hex digits for 16-bit ones.
public struct BLEUUID: Hashable, Sendable, Codable, CustomStringConvertible {
    public let uuidString: String

    /// Any case is accepted; comparisons are on the uppercase form.
    public init(_ string: String) {
        uuidString = string.uppercased()
    }

    public var description: String { uuidString }
}

/// A peripheral as this host knows it (`CBPeripheral.identifier`). It is a
/// per-host random id, not the node's MAC address: another phone sees another id.
public struct BLEPeripheralID: Hashable, Sendable, Codable, CustomStringConvertible {
    public let uuid: UUID

    public init(_ uuid: UUID) {
        self.uuid = uuid
    }

    public init?(string: String) {
        guard let uuid = UUID(uuidString: string) else { return nil }
        self.uuid = uuid
    }

    public var description: String { uuid.uuidString }
}

/// Mirrors `CBManagerState`.
public enum BLECentralState: String, Sendable, Equatable, Codable {
    case unknown
    case resetting
    case unsupported
    /// The user (or a profile) has not allowed this app to use Bluetooth.
    case unauthorized
    case poweredOff
    case poweredOn
}

public enum BLEWriteType: Sendable, Equatable {
    case withResponse
    case withoutResponse
}

/// A peripheral found by a scan or looked up on this host.
public struct BLEDiscovery: Sendable, Equatable {
    public var id: BLEPeripheralID
    /// The advertised local name if there is one, else the name the system cached.
    public var name: String?
    /// nil for peripherals that were looked up rather than heard.
    public var rssi: Int?
    public var serviceUUIDs: [BLEUUID]
    public var isConnectable: Bool?

    public init(
        id: BLEPeripheralID, name: String? = nil, rssi: Int? = nil,
        serviceUUIDs: [BLEUUID] = [], isConnectable: Bool? = nil
    ) {
        self.id = id
        self.name = name
        self.rssi = rssi
        self.serviceUUIDs = serviceUUIDs
        self.isConnectable = isConnectable
    }
}

public enum BLEPeripheralEvent: Sendable, Equatable {
    case notification(characteristic: BLEUUID, value: Data)
    /// The peripheral's GATT table changed (for example a firmware update):
    /// discovered characteristics are no longer valid.
    case servicesChanged
    /// The last event of a connection; the stream finishes after it.
    case disconnected(reason: String?)
}

public enum BLEError: Error, Sendable, Equatable {
    /// Bluetooth cannot be used in this state: off, unsupported, resetting, or
    /// not allowed for this app (`.unauthorized`, fixed in System Settings).
    case unavailable(BLECentralState)
    /// The id is not known to this host (never scanned or looked up here).
    case peripheralNotFound(BLEPeripheralID)
    case connectFailed(String)
    /// The connection ended before or during the operation.
    case disconnected(String?)
    case serviceNotFound(BLEUUID)
    case characteristicNotFound(BLEUUID)
    /// The peripheral needs pairing or encryption and it failed or was refused
    /// (wrong PIN, dialog dismissed, pairing removed on one side).
    case authenticationFailed(String)
    case operationFailed(String)
    /// A second concurrent operation of the same kind on one characteristic.
    case busy(BLEUUID)
    case cancelled
}

/// The host's Bluetooth radio, acting as a GATT client.
public protocol BLECentral: AnyObject, Sendable {
    var state: BLECentralState { get }

    /// Each call returns a new stream: the current state first, then every change.
    func stateUpdates() -> AsyncStream<BLECentralState>

    /// Peripherals the system handed back when it relaunched the app (iOS state
    /// restoration). Always empty on macOS. Final once `stateUpdates()` has
    /// yielded a state other than `.unknown`.
    var restoredPeripheralIDs: [BLEPeripheralID] { get }

    /// Scans until the consumer stops iterating. Fails with
    /// `BLEError.unavailable` unless powered on. One scan at a time: starting a
    /// new one finishes the previous stream. Duplicates are reported (RSSI updates).
    func scan(services: [BLEUUID]?) -> AsyncThrowingStream<BLEDiscovery, Error>

    /// Peripherals already connected to this host (by any app) that offer one of
    /// `services`. A connected Meshtastic node stops advertising, so a scan
    /// cannot see it.
    func connectedPeripherals(services: [BLEUUID]) -> [BLEDiscovery]

    /// Peripherals this host has seen before, looked up by id without radio traffic.
    func knownPeripherals(ids: [BLEPeripheralID]) -> [BLEDiscovery]

    /// Connects and returns the handle for this one connection. Returns at once
    /// if the system already holds the link (state restoration). Never times
    /// out by itself (a CoreBluetooth connect request waits until the
    /// peripheral is in range); cancel the calling task to give up, which
    /// withdraws the request and throws `BLEError.cancelled`.
    func connect(_ id: BLEPeripheralID) async throws -> any BLEPeripheral
}

/// One connection to one peripheral. Dead once disconnected: every call then
/// throws `BLEError.disconnected`, and reconnecting yields a new handle.
///
/// There is no MTU request: Apple platforms negotiate the largest ATT MTU both
/// sides support when the link comes up. `maximumWriteLength(.withoutResponse)`
/// is that MTU minus 3.
public protocol BLEPeripheral: AnyObject, Sendable {
    var id: BLEPeripheralID { get }
    var name: String? { get }

    /// Notifications and the end of this connection, in arrival order. Single
    /// consumer, unbounded, finishes after `.disconnected`.
    var events: AsyncStream<BLEPeripheralEvent> { get }

    /// Discovers `service` and the given characteristics, all of which must
    /// exist (`serviceNotFound`, `characteristicNotFound`). Required before
    /// `read`, `write` and `setNotify`; calling it again re-discovers.
    func discover(service: BLEUUID, characteristics: [BLEUUID]) async throws

    /// The characteristic's current value. An empty value is `Data()`, never nil.
    func read(_ characteristic: BLEUUID) async throws -> Data

    /// `.withResponse` returns once the peripheral acknowledged the write;
    /// `.withoutResponse` once the stack accepted it.
    func write(_ value: Data, to characteristic: BLEUUID, type: BLEWriteType) async throws

    /// Returns once the peripheral confirmed the subscription change.
    func setNotify(_ enabled: Bool, for characteristic: BLEUUID) async throws

    /// Largest single write of `type`. With response it may exceed the MTU
    /// (the stack does a long write).
    func maximumWriteLength(_ type: BLEWriteType) -> Int

    /// Ends the connection. Returns after `.disconnected` was delivered on
    /// `events`. Idempotent.
    func disconnect() async
}

extension BLECentral {
    /// Waits for `.poweredOn`. Fails at once when Bluetooth is unsupported or not
    /// allowed for this app, and with the last state seen after `timeoutMs` (so, unless
    /// `waitsWhilePoweredOff` is set, a radio that is switched off is reported as `.poweredOff`).
    ///
    /// `waitsWhilePoweredOff`: a radio that reports `.poweredOff` has no deadline, since the user
    /// can switch it on any time and failing only makes the caller's reconnect loop spin. Only an
    /// unsettled one (`.unknown`, `.resetting`) times out. Cancelling throws `CancellationError`.
    public func waitUntilPoweredOn(
        timeoutMs: Int64, waitsWhilePoweredOff: Bool = false, clock: any MeshClock = SystemClock()
    ) async throws {
        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    for await state in self.stateUpdates() {
                        switch state {
                        case .poweredOn: return
                        case .unsupported, .unauthorized: throw BLEError.unavailable(state)
                        case .unknown, .resetting, .poweredOff: continue
                        }
                    }
                    throw BLEError.cancelled
                }
                group.addTask {
                    try await clock.sleep(forMs: timeoutMs)
                    while waitsWhilePoweredOff, self.state == .poweredOff { try await clock.sleep(forMs: timeoutMs) }
                    throw BLEError.unavailable(self.state)
                }
                defer { group.cancelAll() }
                _ = try await group.next()
            }
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw error
        }
    }
}
