#if canImport(CoreBluetooth)
import CoreBluetooth
import Dispatch
import Foundation

/// `BLECentral` on CoreBluetooth.
///
/// Every CoreBluetooth call, every delegate callback and all mutable state live
/// on one private serial queue; public methods hop onto it and async ones
/// resume their continuation from it, exactly once.
///
/// Platform notes:
/// - macOS: the host process needs `NSBluetoothAlwaysUsageDescription` in its
///   Info.plist (a SwiftPM executable such as meshctl needs an embedded
///   `__TEXT,__info_plist` section), or TCC kills it the moment it creates a
///   `CBCentralManager`. The user must also allow Bluetooth for the app (for
///   meshctl: the terminal app) in System Settings > Privacy & Security >
///   Bluetooth; until then the state is `.unauthorized`.
/// - iOS state restoration: pass a `restoreIdentifier`, declare the
///   `UIBackgroundModes` entry `bluetooth-central`, and when the system
///   relaunches the app for Bluetooth create this central with the same
///   identifier early at launch (before the first run loop turn finishes). The
///   ids it hands back appear in `restoredPeripheralIDs`; reconnect each with
///   `connect(_:)`, which adopts a link the system still holds. Notifications
///   that arrive before that are not delivered. On macOS restoration does not
///   exist: `restoreIdentifier` is ignored and `restoredPeripheralIDs` is empty.
/// - There is no MTU request: Apple platforms negotiate it when the link comes up.
/// - Only one connection attempt per peripheral at a time: a second `connect`
///   for an id that is still connecting fails with `connectFailed`. A `connect`
///   for a peripheral that already has a live handle returns a new handle and
///   ends the old one (`.disconnected("superseded by a new connection")`)
///   without dropping the link: a `CBPeripheral` has a single delegate.
///
/// The CoreBluetooth delegate methods are public only because the protocol
/// requires it; do not call them.
///
/// Status: compile-checked only. **UNVERIFIED against real hardware** (no phone,
/// no Mac Bluetooth session and no node have exercised this code).
public final class CoreBluetoothCentral: NSObject, BLECentral, @unchecked Sendable {
    private let work = BLEWorkQueue(label: "meshkit.ble.central")
    /// Set once in `init`, on `work`; only touched on `work`.
    private var manager: CBCentralManager!

    /// Copies readable from any thread; written only on `work`.
    private let lock = NSLock()
    private var lockedState: BLECentralState = .unknown
    private var lockedRestoredIDs: [BLEPeripheralID] = []

    // Everything below is confined to `work`.

    /// Peripherals seen or looked up. CoreBluetooth needs the object to connect, and silently
    /// cancels a pending connect when it is deallocated. Bounded: see `PeripheralCache` (B1).
    private var cache = PeripheralCache<CBPeripheral>()
    private var stateObservers: [UUID: AsyncStream<BLECentralState>.Continuation] = [:]
    private var activeScan: (token: UUID, continuation: AsyncThrowingStream<BLEDiscovery, Error>.Continuation)?
    private var connecting: [UUID: ConnectAttempt] = [:]
    private var handles: [UUID: CoreBluetoothPeripheral] = [:]

    /// - Parameters:
    ///   - restoreIdentifier: iOS state restoration key (see the type comment);
    ///     ignored on macOS.
    ///   - showPowerAlert: let the system prompt the user when Bluetooth is off.
    public init(restoreIdentifier: String? = nil, showPowerAlert: Bool = false) {
        super.init()
        var options: [String: Any] = [CBCentralManagerOptionShowPowerAlertKey: showPowerAlert]
        #if os(iOS)
        if let restoreIdentifier {
            options[CBCentralManagerOptionRestoreIdentifierKey] = restoreIdentifier
        }
        #endif
        // Created on `work` so not even the first CoreBluetooth call happens elsewhere.
        // `init` cannot be running on `work` (the queue is brand new), so this cannot deadlock.
        work.sync {
            manager = CBCentralManager(delegate: self, queue: work.queue, options: options)
        }
    }

    deinit {
        // Nothing else references us any more, so `work`-confined state is safe to touch.
        for continuation in stateObservers.values { continuation.finish() }
        activeScan?.continuation.finish()
    }

    // MARK: BLECentral

    public var state: BLECentralState {
        lock.lock()
        defer { lock.unlock() }
        return lockedState
    }

    public var restoredPeripheralIDs: [BLEPeripheralID] {
        lock.lock()
        defer { lock.unlock() }
        return lockedRestoredIDs
    }

    public func stateUpdates() -> AsyncStream<BLECentralState> {
        AsyncStream(bufferingPolicy: .unbounded) { continuation in
            let token = UUID()
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                self.work.async { self.stateObservers[token] = nil }
            }
            // Registering and yielding the current state in one queue turn: no
            // change can slip in between.
            work.async {
                self.stateObservers[token] = continuation
                continuation.yield(self.state)
            }
        }
    }

    public func scan(services: [BLEUUID]?) -> AsyncThrowingStream<BLEDiscovery, Error> {
        // Bounded: with duplicates on, a slow consumer must not grow memory without
        // limit; a dropped advertisement is repeated a moment later anyway.
        AsyncThrowingStream(bufferingPolicy: .bufferingNewest(1000)) { continuation in
            let token = UUID()
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                self.work.async { self.endScan(token) }
            }
            work.async { self.startScan(token, services: services, continuation: continuation) }
        }
    }

    public func connectedPeripherals(services: [BLEUUID]) -> [BLEDiscovery] {
        work.sync {
            guard manager.state == .poweredOn else { return [] }
            let found = manager.retrieveConnectedPeripherals(withServices: services.compactMap(cbUUID))
            for p in found { cache.pin(p.identifier, p) }
            return found.map(Self.lookedUp)
        }
    }

    public func knownPeripherals(ids: [BLEPeripheralID]) -> [BLEDiscovery] {
        work.sync {
            let found: [CBPeripheral]
            if manager.state == .poweredOn {
                found = manager.retrievePeripherals(withIdentifiers: ids.map(\.uuid))
                for p in found { cache.pin(p.identifier, p) }
            } else {
                // CoreBluetooth refuses lookups unless powered on; answer from what we hold.
                found = ids.compactMap { cache.peripheral(for: $0.uuid) }
                for p in found { cache.pin(p.identifier, p) }
            }
            return found.map(Self.lookedUp)
        }
    }

    public func connect(_ id: BLEPeripheralID) async throws -> any BLEPeripheral {
        let attempt = ConnectAttempt(id: id.uuid)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<any BLEPeripheral, Error>) in
                work.async { self.startConnect(attempt, continuation: c) }
            }
        } onCancel: {
            // May run before `startConnect` (task already cancelled); the flag covers that.
            work.async { self.cancelConnect(attempt) }
        }
    }

    // MARK: Scanning (on `work`)

    private func startScan(
        _ token: UUID, services: [BLEUUID]?,
        continuation: AsyncThrowingStream<BLEDiscovery, Error>.Continuation
    ) {
        guard manager.state == .poweredOn else {
            continuation.finish(throwing: BLEError.unavailable(Self.mapState(manager.state)))
            return
        }
        if let previous = activeScan {
            // Its `onTermination` then finds another token and leaves the radio scanning.
            activeScan = nil
            previous.continuation.finish()
        }
        activeScan = (token, continuation)
        manager.scanForPeripherals(
            withServices: services?.compactMap(cbUUID),
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
        )
    }

    private func endScan(_ token: UUID) {
        guard activeScan?.token == token else { return }
        activeScan = nil
        if manager.state == .poweredOn { manager.stopScan() }
    }

    // MARK: Connecting (on `work`)

    private func startConnect(_ attempt: ConnectAttempt, continuation: CheckedContinuation<any BLEPeripheral, Error>) {
        let id = BLEPeripheralID(attempt.id)
        if attempt.cancelled {
            continuation.resume(throwing: BLEError.cancelled)
            return
        }
        guard manager.state == .poweredOn else {
            continuation.resume(throwing: BLEError.unavailable(Self.mapState(manager.state)))
            return
        }
        guard let peripheral = cachedOrRetrieved(attempt.id) else {
            continuation.resume(throwing: BLEError.peripheralNotFound(id))
            return
        }
        guard connecting[attempt.id] == nil else {
            continuation.resume(throwing: BLEError.connectFailed("a connection to \(id) is already being set up"))
            return
        }
        if peripheral.state == .connected {
            continuation.resume(returning: adopt(peripheral))
            return
        }
        attempt.continuation = continuation
        attempt.peripheral = peripheral
        connecting[attempt.id] = attempt
        manager.connect(peripheral, options: nil)
    }

    private func cancelConnect(_ attempt: ConnectAttempt) {
        attempt.cancelled = true
        guard connecting[attempt.id] === attempt, let continuation = attempt.take() else { return }
        connecting[attempt.id] = nil
        if manager.state == .poweredOn, let peripheral = attempt.peripheral {
            manager.cancelPeripheralConnection(peripheral)
        }
        continuation.resume(throwing: BLEError.cancelled)
    }

    private func cachedOrRetrieved(_ id: UUID) -> CBPeripheral? {
        if let p = cache.peripheral(for: id) {
            cache.pin(id, p)
            return p
        }
        guard let p = manager.retrievePeripherals(withIdentifiers: [id]).first else { return nil }
        cache.pin(id, p)
        return p
    }

    /// One live handle per peripheral: the new one takes over the delegate.
    private func adopt(_ peripheral: CBPeripheral) -> CoreBluetoothPeripheral {
        handles[peripheral.identifier]?.end(reason: "superseded by a new connection")
        let handle = CoreBluetoothPeripheral(peripheral: peripheral, central: self, work: work)
        handles[peripheral.identifier] = handle
        cache.pin(peripheral.identifier, peripheral)
        return handle
    }

    // MARK: Called by handles (on `work`)

    fileprivate func cancelConnection(_ peripheral: CBPeripheral) {
        guard manager.state == .poweredOn else { return }
        manager.cancelPeripheralConnection(peripheral)
    }

    fileprivate func handleDidEnd(_ handle: CoreBluetoothPeripheral) {
        if handles[handle.id.uuid] === handle {
            handles[handle.id.uuid] = nil
            // Evictable again: a later connect retrieves it if it was dropped meanwhile.
            cache.unpin(handle.id.uuid)
        }
    }

    // MARK: Radio state (on `work`)

    private func setState(_ new: BLECentralState) {
        lock.lock()
        lockedState = new
        lock.unlock()
    }

    /// CoreBluetooth does not call `didDisconnectPeripheral` when the radio goes
    /// away, so live links, pending connects and the scan are ended here.
    private func radioLost(_ new: BLECentralState) {
        if let scan = activeScan {
            activeScan = nil
            scan.continuation.finish(throwing: BLEError.unavailable(new))
        }
        let attempts = Array(connecting.values)
        connecting.removeAll()
        for attempt in attempts { attempt.take()?.resume(throwing: BLEError.unavailable(new)) }
        let reason = Self.linkLostReason(new)
        for handle in Array(handles.values) { handle.end(reason: reason) }
        switch new {
        case .unknown, .resetting, .unsupported, .unauthorized:
            // Below `.poweredOff` every `CBPeripheral` from this manager is invalid.
            cache.removeAll()
        case .poweredOff, .poweredOn:
            break
        }
    }

    // MARK: Mapping

    static func mapState(_ state: CBManagerState) -> BLECentralState {
        switch state {
        case .unknown: return .unknown
        case .resetting: return .resetting
        case .unsupported: return .unsupported
        case .unauthorized: return .unauthorized
        case .poweredOff: return .poweredOff
        case .poweredOn: return .poweredOn
        @unknown default: return .unknown
        }
    }

    static func linkLostReason(_ state: BLECentralState) -> String {
        switch state {
        case .poweredOff: return "Bluetooth turned off"
        case .resetting: return "Bluetooth is resetting"
        case .unauthorized: return "Bluetooth permission revoked"
        case .unsupported: return "Bluetooth unsupported"
        case .unknown, .poweredOn: return "Bluetooth unavailable"
        }
    }

    /// Maps a CoreBluetooth error from a GATT operation. `context` names the
    /// operation; the system's description follows it.
    static func mapError(_ error: Error?, context: String) -> BLEError {
        guard let error else { return .operationFailed(context) }
        let ns = error as NSError
        let message = ns.localizedDescription.isEmpty ? context : "\(context): \(ns.localizedDescription)"
        if ns.domain == CBATTErrorDomain, let code = CBATTError.Code(rawValue: ns.code) {
            switch code {
            case .insufficientAuthentication, .insufficientEncryption, .insufficientEncryptionKeySize,
                .insufficientAuthorization:
                return .authenticationFailed(message)
            default:
                break
            }
        }
        if ns.domain == CBErrorDomain, let code = CBError.Code(rawValue: ns.code) {
            switch code {
            case .peerRemovedPairingInformation, .encryptionTimedOut:
                return .authenticationFailed(message)
            case .peripheralDisconnected, .connectionTimeout, .connectionFailed:
                return .disconnected(message)
            default:
                break
            }
        }
        return .operationFailed(message)
    }

    /// Like `mapError`, but a failed connect is `connectFailed` unless pairing was the cause.
    static func mapConnectError(_ error: Error?, context: String) -> BLEError {
        switch mapError(error, context: context) {
        case .authenticationFailed(let message): return .authenticationFailed(message)
        case .disconnected(let message?), .operationFailed(let message): return .connectFailed(message)
        default: return .connectFailed(context)
        }
    }

    private static func lookedUp(_ p: CBPeripheral) -> BLEDiscovery {
        BLEDiscovery(
            id: BLEPeripheralID(p.identifier), name: p.name,
            serviceUUIDs: (p.services ?? []).map { BLEUUID($0.uuid.uuidString) }
        )
    }
}

// MARK: - CBCentralManagerDelegate (called on `work`)

extension CoreBluetoothCentral: CBCentralManagerDelegate {
    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let new = Self.mapState(central.state)
        setState(new)
        if new != .poweredOn { radioLost(new) }
        for continuation in stateObservers.values { continuation.yield(new) }
    }

    #if os(iOS)
    public func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        let restored = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? []
        for p in restored { cache.pin(p.identifier, p) }
        lock.lock()
        lockedRestoredIDs = restored.map { BLEPeripheralID($0.identifier) }
        lock.unlock()
    }
    #endif

    public func centralManager(
        _ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any], rssi RSSI: NSNumber
    ) {
        cache.seen(peripheral.identifier, peripheral)
        guard let scan = activeScan else { return }
        let services = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        // 127 is CoreBluetooth's "RSSI not available".
        let rssi = RSSI.intValue == 127 ? nil : RSSI.intValue
        scan.continuation.yield(BLEDiscovery(
            id: BLEPeripheralID(peripheral.identifier),
            name: advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name,
            rssi: rssi,
            serviceUUIDs: services.map { BLEUUID($0.uuidString) },
            isConnectable: (advertisementData[CBAdvertisementDataIsConnectable] as? NSNumber)?.boolValue
        ))
    }

    public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        // No attempt: a restored link the system completed, or a connect we just
        // cancelled. Left alone; `connect(_:)` adopts it if asked.
        guard let attempt = connecting.removeValue(forKey: peripheral.identifier),
              let continuation = attempt.take() else { return }
        continuation.resume(returning: adopt(peripheral))
    }

    public func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard let attempt = connecting.removeValue(forKey: peripheral.identifier),
              let continuation = attempt.take() else { return }
        continuation.resume(throwing: Self.mapConnectError(error, context: "connect to \(peripheral.identifier)"))
    }

    public func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        let reason = error?.localizedDescription
        if let handle = handles[peripheral.identifier] {
            // A pending reconnect (issued while this link was going down) waits for its own answer.
            handle.end(reason: reason)
        } else if let attempt = connecting.removeValue(forKey: peripheral.identifier) {
            attempt.take()?.resume(throwing: Self.mapConnectError(error, context: "connect to \(peripheral.identifier)"))
        }
    }
}

// MARK: - Connection handle

/// One connection. Owns the `CBPeripheral`'s delegate while live; once ended it
/// drops the peripheral and the central so nothing outlives the link.
private final class CoreBluetoothPeripheral: NSObject, BLEPeripheral, @unchecked Sendable {
    let id: BLEPeripheralID
    let events: AsyncStream<BLEPeripheralEvent>
    private let eventsContinuation: AsyncStream<BLEPeripheralEvent>.Continuation
    private let work: BLEWorkQueue

    private let lock = NSLock()
    private var lockedName: String?

    // Everything below is confined to `work`.

    /// Both nil once the handle is dead. The central is held strongly only
    /// while the link is up: the link needs its manager.
    private var peripheral: CBPeripheral?
    private var central: CoreBluetoothCentral?
    private var deadError: BLEError?

    private struct Discovery {
        let service: CBUUID
        let characteristics: [CBUUID]
        let continuation: CheckedContinuation<Void, Error>
    }

    private var discovery: Discovery?
    /// Discovered characteristics by service, keyed by CoreBluetooth's UUID strings.
    private var discovered: [BLEUUID: [BLEUUID: CBCharacteristic]] = [:]
    private var reads: [BLEUUID: CheckedContinuation<Data, Error>] = [:]
    private var writes: [BLEUUID: CheckedContinuation<Void, Error>] = [:]
    private var notifies: [BLEUUID: CheckedContinuation<Void, Error>] = [:]
    /// Writes without response waiting for `peripheralIsReady`, in call order.
    private var readyQueue: [(key: BLEUUID, characteristic: CBCharacteristic, value: Data)] = []
    private var disconnectWaiters: [CheckedContinuation<Void, Never>] = []
    private var disconnectRequested = false

    /// Runs on `work`.
    init(peripheral: CBPeripheral, central: CoreBluetoothCentral, work: BLEWorkQueue) {
        id = BLEPeripheralID(peripheral.identifier)
        lockedName = peripheral.name
        self.peripheral = peripheral
        self.central = central
        self.work = work
        var c: AsyncStream<BLEPeripheralEvent>.Continuation!
        events = AsyncStream(bufferingPolicy: .unbounded) { c = $0 }
        eventsContinuation = c
        super.init()
        peripheral.delegate = self
    }

    var name: String? {
        lock.lock()
        defer { lock.unlock() }
        return lockedName
    }

    func discover(service: BLEUUID, characteristics: [BLEUUID]) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            work.async { self.startDiscover(service, characteristics, c) }
        }
    }

    func read(_ characteristic: BLEUUID) async throws -> Data {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Data, Error>) in
            work.async { self.startRead(characteristic, c) }
        }
    }

    func write(_ value: Data, to characteristic: BLEUUID, type: BLEWriteType) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            work.async { self.startWrite(value, characteristic, type, c) }
        }
    }

    func setNotify(_ enabled: Bool, for characteristic: BLEUUID) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            work.async { self.startSetNotify(enabled, characteristic, c) }
        }
    }

    func maximumWriteLength(_ type: BLEWriteType) -> Int {
        work.sync {
            // A dead link: the ATT minimum, or CoreBluetooth's long-write limit.
            guard let peripheral else { return type == .withResponse ? 512 : 20 }
            return peripheral.maximumWriteValueLength(for: Self.cbWriteType(type))
        }
    }

    func disconnect() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            work.async { self.startDisconnect(c) }
        }
    }

    // MARK: Starting operations (on `work`)

    /// The live peripheral and the discovered characteristic, or the error to throw.
    private func target(_ uuid: BLEUUID) -> Result<(CBPeripheral, CBCharacteristic, BLEUUID), BLEError> {
        if let deadError { return .failure(deadError) }
        guard let peripheral else { return .failure(.disconnected(nil)) }
        guard let cb = cbUUID(uuid) else { return .failure(.characteristicNotFound(uuid)) }
        let key = BLEUUID(cb.uuidString)
        for characteristics in discovered.values {
            if let characteristic = characteristics[key] { return .success((peripheral, characteristic, key)) }
        }
        return .failure(.characteristicNotFound(key))
    }

    private func startDiscover(_ service: BLEUUID, _ characteristics: [BLEUUID], _ c: CheckedContinuation<Void, Error>) {
        if let deadError { return c.resume(throwing: deadError) }
        guard let peripheral else { return c.resume(throwing: BLEError.disconnected(nil)) }
        guard discovery == nil else { return c.resume(throwing: BLEError.busy(service)) }
        guard let cbService = cbUUID(service) else { return c.resume(throwing: BLEError.serviceNotFound(service)) }
        var cbCharacteristics: [CBUUID] = []
        for uuid in characteristics {
            guard let cb = cbUUID(uuid) else { return c.resume(throwing: BLEError.characteristicNotFound(uuid)) }
            cbCharacteristics.append(cb)
        }
        discovery = Discovery(service: cbService, characteristics: cbCharacteristics, continuation: c)
        peripheral.discoverServices([cbService])
    }

    private func startRead(_ uuid: BLEUUID, _ c: CheckedContinuation<Data, Error>) {
        switch target(uuid) {
        case .failure(let error):
            c.resume(throwing: error)
        case .success(let (peripheral, characteristic, key)):
            guard reads[key] == nil else { return c.resume(throwing: BLEError.busy(key)) }
            reads[key] = c
            peripheral.readValue(for: characteristic)
        }
    }

    private func startWrite(_ value: Data, _ uuid: BLEUUID, _ type: BLEWriteType, _ c: CheckedContinuation<Void, Error>) {
        switch target(uuid) {
        case .failure(let error):
            c.resume(throwing: error)
        case .success(let (peripheral, characteristic, key)):
            guard writes[key] == nil else { return c.resume(throwing: BLEError.busy(key)) }
            switch type {
            case .withResponse:
                writes[key] = c
                peripheral.writeValue(value, for: characteristic, type: .withResponse)
            case .withoutResponse:
                // CoreBluetooth drops these silently (no callback) when they cannot be sent as is.
                guard characteristic.properties.contains(.writeWithoutResponse) else {
                    return c.resume(throwing: BLEError.operationFailed("\(key) does not accept writes without response"))
                }
                let limit = peripheral.maximumWriteValueLength(for: .withoutResponse)
                guard value.count <= limit else {
                    return c.resume(throwing: BLEError.operationFailed(
                        "write of \(value.count) bytes to \(key) exceeds the \(limit)-byte limit"))
                }
                if readyQueue.isEmpty, peripheral.canSendWriteWithoutResponse {
                    peripheral.writeValue(value, for: characteristic, type: .withoutResponse)
                    c.resume()
                } else {
                    writes[key] = c
                    readyQueue.append((key, characteristic, value))
                }
            }
        }
    }

    private func startSetNotify(_ enabled: Bool, _ uuid: BLEUUID, _ c: CheckedContinuation<Void, Error>) {
        switch target(uuid) {
        case .failure(let error):
            c.resume(throwing: error)
        case .success(let (peripheral, characteristic, key)):
            guard notifies[key] == nil else { return c.resume(throwing: BLEError.busy(key)) }
            guard characteristic.properties.contains(.notify) || characteristic.properties.contains(.indicate) else {
                return c.resume(throwing: BLEError.operationFailed("\(key) does not support notifications"))
            }
            // Already in the requested state: CoreBluetooth may not call back at all.
            if characteristic.isNotifying == enabled { return c.resume() }
            notifies[key] = c
            peripheral.setNotifyValue(enabled, for: characteristic)
        }
    }

    private func startDisconnect(_ c: CheckedContinuation<Void, Never>) {
        guard deadError == nil, let peripheral else { return c.resume() }
        disconnectWaiters.append(c)
        guard !disconnectRequested else { return }
        disconnectRequested = true
        // `didDisconnectPeripheral` (or the radio going away) ends the handle and resumes the waiters.
        central?.cancelConnection(peripheral)
    }

    private func drainReadyQueue() {
        guard let peripheral else { return }
        while !readyQueue.isEmpty, peripheral.canSendWriteWithoutResponse {
            let next = readyQueue.removeFirst()
            peripheral.writeValue(next.value, for: next.characteristic, type: .withoutResponse)
            writes.removeValue(forKey: next.key)?.resume()
        }
    }

    // MARK: End of the link (on `work`)

    /// Fails everything pending, yields `.disconnected` once, finishes `events`
    /// and lets go of the peripheral and the central. Idempotent.
    func end(reason: String?) {
        guard deadError == nil else { return }
        let error = BLEError.disconnected(reason)
        deadError = error
        discovery?.continuation.resume(throwing: error)
        discovery = nil
        for c in reads.values { c.resume(throwing: error) }
        for c in writes.values { c.resume(throwing: error) }
        for c in notifies.values { c.resume(throwing: error) }
        reads.removeAll()
        writes.removeAll()
        notifies.removeAll()
        readyQueue.removeAll()
        discovered.removeAll()
        if let peripheral, peripheral.delegate === self { peripheral.delegate = nil }
        peripheral = nil
        eventsContinuation.yield(.disconnected(reason: reason))
        eventsContinuation.finish()
        let waiters = disconnectWaiters
        disconnectWaiters.removeAll()
        for c in waiters { c.resume() }
        let central = self.central
        self.central = nil
        central?.handleDidEnd(self)
    }

    private static func cbWriteType(_ type: BLEWriteType) -> CBCharacteristicWriteType {
        switch type {
        case .withResponse: return .withResponse
        case .withoutResponse: return .withoutResponse
        }
    }
}

// MARK: - CBPeripheralDelegate (called on `work`)

extension CoreBluetoothPeripheral: CBPeripheralDelegate {
    func peripheralDidUpdateName(_ peripheral: CBPeripheral) {
        lock.lock()
        lockedName = peripheral.name
        lock.unlock()
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let pending = discovery else { return }
        let serviceKey = BLEUUID(pending.service.uuidString)
        if let error {
            discovery = nil
            return pending.continuation.resume(
                throwing: CoreBluetoothCentral.mapError(error, context: "discover service \(serviceKey)"))
        }
        guard let service = peripheral.services?.first(where: { $0.uuid == pending.service }) else {
            discovery = nil
            return pending.continuation.resume(throwing: BLEError.serviceNotFound(serviceKey))
        }
        peripheral.discoverCharacteristics(pending.characteristics.isEmpty ? nil : pending.characteristics, for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard let pending = discovery, service.uuid == pending.service else { return }
        discovery = nil
        let serviceKey = BLEUUID(service.uuid.uuidString)
        if let error {
            return pending.continuation.resume(
                throwing: CoreBluetoothCentral.mapError(error, context: "discover characteristics of \(serviceKey)"))
        }
        var found: [BLEUUID: CBCharacteristic] = [:]
        for characteristic in service.characteristics ?? [] {
            let key = BLEUUID(characteristic.uuid.uuidString)
            if found[key] == nil { found[key] = characteristic }
        }
        if let missing = pending.characteristics.map({ BLEUUID($0.uuidString) }).first(where: { found[$0] == nil }) {
            return pending.continuation.resume(throwing: BLEError.characteristicNotFound(missing))
        }
        discovered[serviceKey] = found
        pending.continuation.resume()
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        let key = BLEUUID(characteristic.uuid.uuidString)
        if let read = reads.removeValue(forKey: key) {
            if let error {
                read.resume(throwing: CoreBluetoothCentral.mapError(error, context: "read \(key)"))
            } else {
                read.resume(returning: characteristic.value ?? Data())
            }
        } else if error == nil, deadError == nil {
            eventsContinuation.yield(.notification(characteristic: key, value: characteristic.value ?? Data()))
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        let key = BLEUUID(characteristic.uuid.uuidString)
        // A write without response still waiting for `peripheralIsReady` is not answered here.
        guard !readyQueue.contains(where: { $0.key == key }), let write = writes.removeValue(forKey: key) else { return }
        if let error {
            write.resume(throwing: CoreBluetoothCentral.mapError(error, context: "write \(key)"))
        } else {
            write.resume()
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        let key = BLEUUID(characteristic.uuid.uuidString)
        guard let notify = notifies.removeValue(forKey: key) else { return }
        if let error {
            notify.resume(throwing: CoreBluetoothCentral.mapError(error, context: "set notify on \(key)"))
        } else {
            notify.resume()
        }
    }

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        drainReadyQueue()
    }

    func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        // Pending operations are left alone: CoreBluetooth still answers requests already sent.
        var changed = false
        for service in invalidatedServices {
            if discovered.removeValue(forKey: BLEUUID(service.uuid.uuidString)) != nil { changed = true }
        }
        if changed, deadError == nil { eventsContinuation.yield(.servicesChanged) }
    }
}

// MARK: - Helpers

/// A `connect` call, shared by its operation and its cancellation handler.
/// Confined to `work`.
private final class ConnectAttempt: @unchecked Sendable {
    let id: UUID
    var cancelled = false
    var peripheral: CBPeripheral?
    var continuation: CheckedContinuation<any BLEPeripheral, Error>?

    init(id: UUID) { self.id = id }

    /// The continuation, at most once.
    func take() -> CheckedContinuation<any BLEPeripheral, Error>? {
        defer { continuation = nil }
        return continuation
    }
}

/// The serial queue that owns all CoreBluetooth state. `sync` runs inline when
/// already on it, so a synchronous API can never deadlock against a callback.
private final class BLEWorkQueue: @unchecked Sendable {
    let queue: DispatchQueue
    private let key = DispatchSpecificKey<Void>()

    init(label: String) {
        queue = DispatchQueue(label: label)
        queue.setSpecific(key: key, value: ())
    }

    func async(_ body: @escaping @Sendable () -> Void) {
        queue.async(execute: body)
    }

    func sync<T>(_ body: () -> T) -> T {
        DispatchQueue.getSpecific(key: key) != nil ? body() : queue.sync(execute: body)
    }
}

/// `CBUUID(string:)` raises an Objective-C exception on malformed input, so
/// only well-formed strings reach it.
private func cbUUID(_ uuid: BLEUUID) -> CBUUID? {
    let s = uuid.uuidString
    if let parsed = UUID(uuidString: s) { return CBUUID(nsuuid: parsed) }
    let isHex = s.utf8.allSatisfy { (48...57).contains($0) || (65...70).contains($0) }
    guard isHex, s.utf8.count == 4 || s.utf8.count == 8 else { return nil }
    return CBUUID(string: s)
}
#endif
