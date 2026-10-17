import Foundation
@testable import MeshKit

// A scriptable fake of the `BLECentral` / `BLEPeripheral` seam, obeying the rules in
// BLECentral.swift's header: a value update for a characteristic with a read pending
// resolves that read; a second concurrent op of one kind on one characteristic throws
// `.busy`; a dropped link fails pending ops with `.disconnected`, yields one
// `.disconnected` and finishes the stream; one connect attempt per peripheral at a
// time; a connect while a handle is live supersedes it (the old handle ends with
// `.disconnected`). No radio, no CoreBluetooth.
//
// Thread-safe: every piece of state sits behind one lock per object, never held
// across an `await`. Stream yields happen under the lock so the event order always
// matches the order of the state changes that caused them.

/// The kinds of peripheral operations a test can script.
enum FakeBLEOp: String, Sendable, Hashable, CaseIterable {
    case discover, read, write, setNotify
}

/// What one call of an operation does. Scripted steps are consumed one per call, per kind.
enum FakeBLEStep: Sendable, Equatable {
    /// Answers after a few task yields (the default).
    case proceed
    /// The peripheral answers with this error.
    case fail(BLEError)
    /// In flight until `release` (or until the link drops).
    case hold
    /// The link drops while this operation is in flight.
    case dropLink(String?)
}

/// One thing the transport did to a handle, in order. Only calls that reached a live
/// link and were not rejected as `.busy` are logged (plus every `disconnect`).
enum FakeBLELogEntry: Sendable, Equatable {
    case discover(service: BLEUUID, characteristics: [BLEUUID])
    case read(BLEUUID)
    case write(Data, BLEUUID, BLEWriteType)
    case setNotify(Bool, BLEUUID)
    case disconnect
}

struct FakeBLEWrite: Sendable, Equatable {
    var value: Data
    var characteristic: BLEUUID
    var type: BLEWriteType
}

// MARK: - Peripheral

final class FakeBLEPeripheral: BLEPeripheral, @unchecked Sendable {
    static let meshtasticServices: [BLEUUID: [BLEUUID]] = [
        MeshtasticBLE.service: [
            MeshtasticBLE.toRadio, MeshtasticBLE.fromRadio, MeshtasticBLE.fromNum, MeshtasticBLE.logRadio,
        ]
    ]

    /// Everything a connection starts with. The central copies its template into each new handle.
    struct Setup: Sendable {
        var name: String? = "Meshtastic_fake"
        var services: [BLEUUID: [BLEUUID]] = FakeBLEPeripheral.meshtasticServices
        var maxWriteWithResponse = 512
        /// ATT MTU 247 (a typical iPhone link).
        var maxWriteWithoutResponse = 244
        var fromRadio: [Data] = []
        var steps: [FakeBLEOp: [FakeBLEStep]] = [:]
        /// Every call of these kinds holds (unless a scripted step says otherwise).
        var holdAll: Set<FakeBLEOp> = []
        /// `disconnect()` suspends (the link stays up) until `releaseDisconnect()`.
        var holdDisconnect = false
        var yieldsPerOperation = 2

        init() {}
    }

    private struct Operation {
        let token: Int
        let op: FakeBLEOp
        let characteristic: BLEUUID?
        let value: Data
        let written: Data?
        let held: Bool
        var outcome: Result<Data, BLEError>?
        var continuation: CheckedContinuation<Data, Error>?
    }

    private enum Begin {
        case rejected(BLEError)
        case failed(BLEError)
        case started(token: Int, held: Bool, drop: Bool, dropReason: String?)
    }

    let id: BLEPeripheralID
    let name: String?
    /// 0 for the first handle the central handed out, 1 for the next ...
    let connectionIndex: Int
    let events: AsyncStream<BLEPeripheralEvent>
    private let continuation: AsyncStream<BLEPeripheralEvent>.Continuation

    private let lock = NSLock()
    private var setup: Setup
    private var alive = true
    private var dropReason: String?
    private var discovered: Set<BLEUUID> = []
    private var notifying: Set<BLEUUID> = []
    private var queue: [Data]
    private var fromNumValue = Data()
    private var inFlight: [Operation] = []
    private var nextToken = 0
    private var _log: [FakeBLELogEntry] = []
    private var _maxInFlight: [FakeBLEOp: Int] = [:]
    private var _busyRejections = 0
    private var _oversizeWrites = 0
    private var _callsAfterDrop = 0
    private var _disconnectCalls = 0
    private var _notificationsDelivered = 0
    private var _notificationsDropped = 0
    private var disconnectWaiters: [CheckedContinuation<Void, Never>] = []
    private var _onWriteAccepted: (@Sendable (Data) -> Void)?

    init(id: BLEPeripheralID, setup: Setup, connectionIndex: Int) {
        self.id = id
        self.name = setup.name
        self.connectionIndex = connectionIndex
        self.setup = setup
        self.queue = setup.fromRadio
        (events, continuation) = AsyncStream<BLEPeripheralEvent>.makeStream(bufferingPolicy: .unbounded)
    }

    // MARK: Scripting

    /// Called with every write the peripheral acknowledges, just before the write
    /// returns (the scripted node's hook: it may enqueue, notify or drop the link).
    var onWriteAccepted: (@Sendable (Data) -> Void)? {
        get { lock.withLock { _onWriteAccepted } }
        set { lock.withLock { _onWriteAccepted = newValue } }
    }

    func script(_ op: FakeBLEOp, _ steps: FakeBLEStep...) {
        lock.withLock { setup.steps[op, default: []].append(contentsOf: steps) }
    }

    func hold(_ op: FakeBLEOp) { lock.withLock { _ = setup.holdAll.insert(op) } }

    func stopHolding(_ op: FakeBLEOp) { lock.withLock { _ = setup.holdAll.remove(op) } }

    func setMaximumWriteLength(_ length: Int, for type: BLEWriteType) {
        lock.withLock {
            switch type {
            case .withResponse: setup.maxWriteWithResponse = length
            case .withoutResponse: setup.maxWriteWithoutResponse = length
            }
        }
    }

    /// Answers up to `count` held operations of `op`, oldest first, with success or
    /// `error`. Returns how many it answered.
    @discardableResult
    func release(_ op: FakeBLEOp, count: Int = 1, failing error: BLEError? = nil) -> Int {
        let tokens: [Int] = lock.withLock {
            Array(inFlight.filter { $0.op == op && $0.held && $0.outcome == nil }.prefix(count).map(\.token))
        }
        for token in tokens {
            if let error { resolve(token, .failure(error)) } else { succeed(token) }
        }
        return tokens.count
    }

    /// Stops holding `op` and answers everything held so far.
    @discardableResult
    func releaseAll(_ op: FakeBLEOp, failing error: BLEError? = nil) -> Int {
        stopHolding(op)
        return release(op, count: .max, failing: error)
    }

    // MARK: Peripheral side

    /// Appends to the node's FromRadio queue (no notification: call `notifyFromNum`).
    func enqueue(_ values: Data...) { enqueue(contentsOf: values) }

    func enqueue(contentsOf values: [Data]) {
        lock.withLock { queue.append(contentsOf: values) }
    }

    /// A FromNum notification carrying `value` as a little-endian uint32.
    func notifyFromNum(_ value: UInt32) {
        notify(MeshtasticBLE.fromNum, value: bleFromNumBytes(value))
    }

    /// A value update for `characteristic`: resolves a pending read of it, else is
    /// delivered as a notification if the client subscribed.
    func notify(_ characteristic: BLEUUID = MeshtasticBLE.fromNum, value: Data) {
        let pendingRead: Int? = lock.withLock {
            guard alive else {
                _notificationsDropped += 1
                return nil
            }
            if characteristic == MeshtasticBLE.fromNum { fromNumValue = value }
            if let read = inFlight.first(where: { $0.op == .read && $0.characteristic == characteristic && $0.outcome == nil }) {
                return read.token
            }
            guard notifying.contains(characteristic) else {
                _notificationsDropped += 1
                return nil
            }
            _notificationsDelivered += 1
            continuation.yield(.notification(characteristic: characteristic, value: value))
            return nil
        }
        if let pendingRead { resolve(pendingRead, .success(value)) }
    }

    func servicesChanged() {
        lock.withLock {
            guard alive else { return }
            discovered = []
            notifying = []
            continuation.yield(.servicesChanged)
        }
    }

    /// The link drops (out of range, node powered off). Pending operations fail with
    /// `.disconnected(reason)`; with `deferOperationFailures` they fail only when the
    /// returned closure is called, after the `.disconnected` event (the seam leaves
    /// the relative order open). Idempotent.
    @discardableResult
    func dropLink(reason: String?, deferOperationFailures: Bool = false) -> @Sendable () -> Void {
        let pending: [Int]? = lock.withLock {
            guard alive else { return nil }
            alive = false
            dropReason = reason
            discovered = []
            notifying = []
            return inFlight.filter { $0.outcome == nil }.map(\.token)
        }
        guard let pending else { return {} }
        let failAll: @Sendable () -> Void = { [self] in
            for token in pending { resolve(token, .failure(.disconnected(reason))) }
        }
        if !deferOperationFailures { failAll() }
        let waiters: [CheckedContinuation<Void, Never>] = lock.withLock {
            continuation.yield(.disconnected(reason: reason))
            continuation.finish()
            defer { disconnectWaiters.removeAll() }
            return disconnectWaiters
        }
        for waiter in waiters { waiter.resume() }
        if deferOperationFailures { return failAll }
        return {}
    }

    /// Lets a held `disconnect()` go on (it then drops the link with reason nil).
    func releaseDisconnect() {
        let waiters: [CheckedContinuation<Void, Never>] = lock.withLock {
            setup.holdDisconnect = false
            defer { disconnectWaiters.removeAll() }
            return disconnectWaiters
        }
        for waiter in waiters { waiter.resume() }
    }

    func setHoldDisconnect(_ hold: Bool) { lock.withLock { setup.holdDisconnect = hold } }

    // MARK: Observations

    var log: [FakeBLELogEntry] { lock.withLock { _log } }
    var isConnected: Bool { lock.withLock { alive } }
    var queuedFromRadio: Int { lock.withLock { queue.count } }
    var busyRejections: Int { lock.withLock { _busyRejections } }
    var oversizeWrites: Int { lock.withLock { _oversizeWrites } }
    /// Operations attempted on this handle after its link was gone.
    var callsAfterDrop: Int { lock.withLock { _callsAfterDrop } }
    var disconnectCalls: Int { lock.withLock { _disconnectCalls } }
    var notificationsDelivered: Int { lock.withLock { _notificationsDelivered } }
    var isSubscribedToFromNum: Bool { lock.withLock { notifying.contains(MeshtasticBLE.fromNum) } }

    func maxInFlight(_ op: FakeBLEOp) -> Int { lock.withLock { _maxInFlight[op] ?? 0 } }

    func inFlightCount(_ op: FakeBLEOp) -> Int { lock.withLock { inFlight.filter { $0.op == op }.count } }

    func heldCount(_ op: FakeBLEOp) -> Int {
        lock.withLock { inFlight.filter { $0.op == op && $0.held && $0.outcome == nil }.count }
    }

    func reads(of characteristic: BLEUUID = MeshtasticBLE.fromRadio) -> Int {
        log.filter { $0 == .read(characteristic) }.count
    }

    var writes: [FakeBLEWrite] {
        log.compactMap {
            if case .write(let v, let c, let t) = $0 { return FakeBLEWrite(value: v, characteristic: c, type: t) }
            return nil
        }
    }

    var notifyChanges: [FakeBLELogEntry] {
        log.filter { if case .setNotify = $0 { return true } else { return false } }
    }

    /// Polls (real time, ~2 s) until `count` operations of `op` are held.
    @discardableResult
    func waitHeld(_ op: FakeBLEOp, count: Int = 1) async -> Bool {
        await eventually { self.heldCount(op) >= count }
    }

    // MARK: BLEPeripheral

    func discover(service: BLEUUID, characteristics: [BLEUUID]) async throws {
        _ = try await perform(.discover, service, .discover(service: service, characteristics: characteristics)) {
            guard let available = self.setup.services[service] else { throw BLEError.serviceNotFound(service) }
            if let missing = characteristics.first(where: { !available.contains($0) }) {
                throw BLEError.characteristicNotFound(missing)
            }
            self.discovered = Set(characteristics)
            return Data()
        }
    }

    func read(_ characteristic: BLEUUID) async throws -> Data {
        try await perform(.read, characteristic, .read(characteristic)) {
            guard self.discovered.contains(characteristic) else { throw BLEError.characteristicNotFound(characteristic) }
            switch characteristic {
            case MeshtasticBLE.fromRadio: return self.queue.isEmpty ? Data() : self.queue.removeFirst()
            case MeshtasticBLE.fromNum: return self.fromNumValue
            default: return Data()
            }
        }
    }

    func write(_ value: Data, to characteristic: BLEUUID, type: BLEWriteType) async throws {
        _ = try await perform(.write, characteristic, .write(value, characteristic, type), written: value) {
            guard self.discovered.contains(characteristic) else { throw BLEError.characteristicNotFound(characteristic) }
            let limit = type == .withResponse ? self.setup.maxWriteWithResponse : self.setup.maxWriteWithoutResponse
            if value.count > limit {
                self._oversizeWrites += 1
                throw BLEError.operationFailed("write of \(value.count) bytes exceeds \(limit)")
            }
            return Data()
        }
    }

    func setNotify(_ enabled: Bool, for characteristic: BLEUUID) async throws {
        _ = try await perform(.setNotify, characteristic, .setNotify(enabled, characteristic)) {
            guard self.discovered.contains(characteristic) else { throw BLEError.characteristicNotFound(characteristic) }
            if enabled { self.notifying.insert(characteristic) } else { self.notifying.remove(characteristic) }
            return Data()
        }
    }

    func maximumWriteLength(_ type: BLEWriteType) -> Int {
        lock.withLock { type == .withResponse ? setup.maxWriteWithResponse : setup.maxWriteWithoutResponse }
    }

    func disconnect() async {
        let wait: Bool = lock.withLock {
            _disconnectCalls += 1
            _log.append(.disconnect)
            return alive && setup.holdDisconnect
        }
        if wait {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                let now: Bool = lock.withLock {
                    guard alive, setup.holdDisconnect else { return true }
                    disconnectWaiters.append(c)
                    return false
                }
                if now { c.resume() }
            }
        }
        dropLink(reason: nil)
    }

    // MARK: Machinery

    /// `prepare` runs under the lock (it may touch state directly) when the request
    /// reaches the peripheral; what it returns is the success value.
    private func perform(
        _ op: FakeBLEOp, _ characteristic: BLEUUID?, _ entry: FakeBLELogEntry, written: Data? = nil,
        _ prepare: () throws -> Data
    ) async throws -> Data {
        let begin: Begin = lock.withLock {
            guard alive else {
                _callsAfterDrop += 1
                return .rejected(.disconnected(dropReason))
            }
            if let characteristic, inFlight.contains(where: { $0.op == op && $0.characteristic == characteristic }) {
                _busyRejections += 1
                return .rejected(.busy(characteristic))
            }
            _log.append(entry)
            var step: FakeBLEStep = .proceed
            if var scripted = setup.steps[op], !scripted.isEmpty {
                step = scripted.removeFirst()
                setup.steps[op] = scripted
            }
            if step == .proceed, setup.holdAll.contains(op) { step = .hold }
            if case .fail(let error) = step { return .failed(error) }
            let value: Data
            do {
                value = try prepare()
            } catch {
                return .failed(error as? BLEError ?? .operationFailed("\(error)"))
            }
            nextToken += 1
            var drop = false
            var reason: String?
            if case .dropLink(let r) = step {
                drop = true
                reason = r
            }
            inFlight.append(Operation(
                token: nextToken, op: op, characteristic: characteristic, value: value, written: written,
                held: step == .hold))
            _maxInFlight[op] = max(_maxInFlight[op] ?? 0, inFlight.filter { $0.op == op }.count)
            return .started(token: nextToken, held: step == .hold, drop: drop, dropReason: reason)
        }
        switch begin {
        case .rejected(let error):
            throw error
        case .failed(let error):
            await yields()
            throw error
        case .started(let token, let held, let drop, let reason):
            if drop {
                await yields()
                dropLink(reason: reason)
            } else if !held {
                await yields()
                succeed(token)
            }
            return try await outcome(of: token)
        }
    }

    private func yields() async {
        let n = lock.withLock { setup.yieldsPerOperation }
        for _ in 0..<n { await Task.yield() }
    }

    private func succeed(_ token: Int) {
        let pending: Operation? = lock.withLock { inFlight.first { $0.token == token && $0.outcome == nil } }
        guard let pending else { return }
        if pending.op == .write, let written = pending.written, let hook = onWriteAccepted {
            hook(written)
        }
        resolve(token, .success(pending.value))
    }

    private func resolve(_ token: Int, _ outcome: Result<Data, BLEError>) {
        let waiting: CheckedContinuation<Data, Error>? = lock.withLock {
            guard let i = inFlight.firstIndex(where: { $0.token == token }), inFlight[i].outcome == nil else { return nil }
            if let c = inFlight[i].continuation {
                inFlight.remove(at: i)
                return c
            }
            inFlight[i].outcome = outcome
            return nil
        }
        waiting?.resume(with: outcome.mapError { $0 as Error })
    }

    private func outcome(of token: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Data, Error>) in
            let ready: Result<Data, BLEError>? = lock.withLock {
                guard let i = inFlight.firstIndex(where: { $0.token == token }) else {
                    return .failure(.disconnected(dropReason))
                }
                if let outcome = inFlight[i].outcome {
                    inFlight.remove(at: i)
                    return outcome
                }
                inFlight[i].continuation = c
                return nil
            }
            if let ready { c.resume(with: ready.mapError { $0 as Error }) }
        }
    }
}

// MARK: - Central

final class FakeBLECentral: BLECentral, @unchecked Sendable {
    enum ConnectStep: Sendable, Equatable {
        case succeed
        case fail(BLEError)
        /// Pending until the calling task is cancelled (throws `.cancelled`) or `releaseConnects`.
        case hang
    }

    private struct Hanging {
        var token: Int
        var id: BLEPeripheralID
        var continuation: CheckedContinuation<FakeBLEPeripheral, Error>
    }

    private let lock = NSLock()
    private var _state: BLECentralState
    private var stateContinuations: [Int: AsyncStream<BLECentralState>.Continuation] = [:]
    private var nextStateSubscriber = 0
    private var _setup: FakeBLEPeripheral.Setup
    private var _connectSteps: [ConnectStep] = []
    private var _defaultConnect: ConnectStep = .succeed
    private var _peripherals: [FakeBLEPeripheral] = []
    private var _connectCalls: [BLEPeripheralID] = []
    private var _cancelledConnects = 0
    private var hanging: [Hanging] = []
    private var nextHang = 0
    private var _onConnect: (@Sendable (FakeBLEPeripheral) -> Void)?
    private var attempting: Set<BLEPeripheralID> = []
    private var _concurrentConnectRejections = 0
    private var _restoredPeripheralIDs: [BLEPeripheralID] = []

    /// The `.disconnected` reason of a handle replaced by a newer connect.
    static let supersededReason = "superseded by a new connection"

    init(state: BLECentralState = .poweredOn, setup: FakeBLEPeripheral.Setup = FakeBLEPeripheral.Setup()) {
        _state = state
        _setup = setup
    }

    // MARK: Scripting

    func setState(_ state: BLECentralState) {
        lock.withLock {
            _state = state
            for c in stateContinuations.values { c.yield(state) }
        }
    }

    /// Template copied into every new handle (change it between connections).
    var setup: FakeBLEPeripheral.Setup {
        get { lock.withLock { _setup } }
        set { lock.withLock { _setup = newValue } }
    }

    /// Used once the scripted `connectSteps` run out.
    var defaultConnect: ConnectStep {
        get { lock.withLock { _defaultConnect } }
        set { lock.withLock { _defaultConnect = newValue } }
    }

    func scriptConnects(_ steps: ConnectStep...) {
        lock.withLock { _connectSteps.append(contentsOf: steps) }
    }

    /// Runs for every new handle before `connect` returns it (a scripted node attaches here).
    var onConnect: (@Sendable (FakeBLEPeripheral) -> Void)? {
        get { lock.withLock { _onConnect } }
        set { lock.withLock { _onConnect = newValue } }
    }

    /// Answers every hanging `connect` with `step` (`.hang` is treated as `.succeed`).
    @discardableResult
    func releaseConnects(_ step: ConnectStep = .succeed) -> Int {
        let waiting: [Hanging] = lock.withLock {
            defer { hanging.removeAll() }
            return hanging
        }
        for h in waiting {
            if case .fail(let error) = step {
                h.continuation.resume(throwing: error)
            } else {
                h.continuation.resume(returning: makePeripheral(h.id))
            }
        }
        return waiting.count
    }

    // MARK: Observations

    var peripherals: [FakeBLEPeripheral] { lock.withLock { _peripherals } }
    var current: FakeBLEPeripheral? { peripherals.last }
    var connectCalls: Int { lock.withLock { _connectCalls.count } }
    var connectedIDs: [BLEPeripheralID] { lock.withLock { _connectCalls } }
    var cancelledConnects: Int { lock.withLock { _cancelledConnects } }
    var hangingConnects: Int { lock.withLock { hanging.count } }
    /// `connect` calls refused because another attempt for that peripheral was in progress.
    var concurrentConnectRejections: Int { lock.withLock { _concurrentConnectRejections } }

    // MARK: BLECentral

    var state: BLECentralState { lock.withLock { _state } }

    func stateUpdates() -> AsyncStream<BLECentralState> {
        let (stream, continuation) = AsyncStream<BLECentralState>.makeStream(bufferingPolicy: .unbounded)
        let id: Int = lock.withLock {
            nextStateSubscriber += 1
            stateContinuations[nextStateSubscriber] = continuation
            continuation.yield(_state)
            return nextStateSubscriber
        }
        continuation.onTermination = { [weak self] _ in
            guard let self else { return }
            _ = self.lock.withLock { self.stateContinuations.removeValue(forKey: id) }
        }
        return stream
    }

    /// What state restoration handed back. Empty unless a test sets it (as on macOS).
    var restoredPeripheralIDs: [BLEPeripheralID] {
        get { lock.withLock { _restoredPeripheralIDs } }
        set { lock.withLock { _restoredPeripheralIDs = newValue } }
    }

    func scan(services: [BLEUUID]?) -> AsyncThrowingStream<BLEDiscovery, Error> {
        let current = state
        return AsyncThrowingStream { c in
            if current == .poweredOn { c.finish() } else { c.finish(throwing: BLEError.unavailable(current)) }
        }
    }

    func connectedPeripherals(services: [BLEUUID]) -> [BLEDiscovery] { [] }

    func knownPeripherals(ids: [BLEPeripheralID]) -> [BLEDiscovery] {
        let name = setup.name
        return ids.map { BLEDiscovery(id: $0, name: name) }
    }

    func connect(_ id: BLEPeripheralID) async throws -> any BLEPeripheral {
        let step: ConnectStep? = lock.withLock {
            _connectCalls.append(id)
            if attempting.contains(id) {
                _concurrentConnectRejections += 1
                return nil
            }
            attempting.insert(id)
            return _connectSteps.isEmpty ? _defaultConnect : _connectSteps.removeFirst()
        }
        guard let step else { throw BLEError.connectFailed("a connect to \(id) is already in progress") }
        defer { lock.withLock { _ = attempting.remove(id) } }
        await Task.yield()
        switch step {
        case .fail(let error):
            throw error
        case .succeed:
            let now = state
            guard now == .poweredOn else { throw BLEError.unavailable(now) }
            return makePeripheral(id)
        case .hang:
            return try await hang(id)
        }
    }

    // MARK: Private

    private func makePeripheral(_ id: BLEPeripheralID) -> FakeBLEPeripheral {
        let (peripheral, superseded, hook):
            (FakeBLEPeripheral, [FakeBLEPeripheral], (@Sendable (FakeBLEPeripheral) -> Void)?) = lock.withLock {
                let p = FakeBLEPeripheral(id: id, setup: _setup, connectionIndex: _peripherals.count)
                let old = _peripherals.filter { $0.id == id }
                _peripherals.append(p)
                return (p, old, _onConnect)
            }
        for old in superseded { old.dropLink(reason: FakeBLECentral.supersededReason) }
        hook?(peripheral)
        return peripheral
    }

    private func hang(_ id: BLEPeripheralID) async throws -> FakeBLEPeripheral {
        let token: Int = lock.withLock {
            nextHang += 1
            return nextHang
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<FakeBLEPeripheral, Error>) in
                let cancelled: Bool = lock.withLock {
                    if Task.isCancelled {
                        _cancelledConnects += 1
                        return true
                    }
                    hanging.append(Hanging(token: token, id: id, continuation: c))
                    return false
                }
                if cancelled { c.resume(throwing: BLEError.cancelled) }
            }
        } onCancel: {
            let c: CheckedContinuation<FakeBLEPeripheral, Error>? = lock.withLock {
                guard let i = hanging.firstIndex(where: { $0.token == token }) else { return nil }
                _cancelledConnects += 1
                return hanging.remove(at: i).continuation
            }
            c?.resume(throwing: BLEError.cancelled)
        }
    }
}

/// FromNum's wire form: a little-endian uint32.
func bleFromNumBytes(_ value: UInt32) -> Data {
    withUnsafeBytes(of: value.littleEndian) { Data($0) }
}
