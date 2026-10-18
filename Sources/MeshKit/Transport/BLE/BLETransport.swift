import Foundation

/// `MeshTransport` over Bluetooth LE (the Meshtastic `MeshBluetoothService`),
/// on top of the `BLECentral` seam, so it never touches CoreBluetooth itself.
///
/// BLE has no framing: one ToRadio write is one `ToRadio`, one FromRadio read
/// is one `FromRadio`. The node queues FromRadio messages; this transport
/// drains the queue (reads until an empty value) after the link comes up,
/// after every FromNum notification and after every ToRadio write.
///
/// FromNum, as firmware v2.7.26 implements it (nRF52 BLE and `PhoneAPI.cpp`):
/// 0 or 4 bytes, little-endian `uint32`. A 0 is a plain "has data" signal
/// (every config dump sends it); a nonzero value is the per-boot packet
/// counter. So only a nonzero value lower than the highest nonzero one seen on
/// this connection means the node rebooted, and the link is then dropped for
/// the Session to reconnect and re-handshake.
///
/// Status: software-tested against a fake `BLECentral` only; nothing has run on
/// real hardware. The firmware facts above were read from the v2.7.26 source.
/// **UNVERIFIED**: real CoreBluetooth behaviour; long reads of FromRadio values
/// larger than the MTU on ESP32 nodes; the OS pairing dialog flow (PIN entry
/// within `setupTimeoutMs`, refusal surfacing as `authenticationFailed`).
///
/// iOS: background use needs `UIBackgroundModes` `bluetooth-central`, and the
/// app must create its central with the same restore identifier early in
/// launch so the system can hand back a node it kept connected
/// (`BLETransport.restored`). A background reconnect needs a connect request
/// that waits until the node is back in range: `connectTimeoutMs` bounds only
/// the connect before this transport's first link came up, so every later
/// connect (a lost-link reconnect) waits without it. A transport that never had
/// a link, such as a relaunch's, wants `connectTimeoutMs = nil` for that.
public final class BLETransport: MeshTransport, @unchecked Sendable {
    public let peripheralID: BLEPeripheralID
    public let events: AsyncStream<TransportEvent>

    private let central: any BLECentral
    private let config: BLETransportConfig
    private let clock: any MeshClock
    private let continuation: AsyncStream<TransportEvent>.Continuation

    /// One connect in flight; every caller of `connect()` waits on `task`.
    private final class Attempt: @unchecked Sendable {
        let generation: Int
        let task: Task<Void, Error>
        /// Set once `central.connect` returned, so `disconnect()` can close it.
        var peripheral: (any BLEPeripheral)?
        init(generation: Int, task: Task<Void, Error>) {
            self.generation = generation
            self.task = task
        }
    }

    /// One live connection. The vars are guarded by the transport's `lock`.
    private final class Link: @unchecked Sendable {
        let generation: Int
        let peripheral: any BLEPeripheral
        let info: BLELinkInfo
        /// The first FromRadio read succeeded: pairing is behind us, so the
        /// short `operationTimeoutMs` applies from now on.
        var setupDone = false
        /// Highest nonzero FromNum notified on this connection.
        var highestFromNum: UInt32 = 0
        var draining = false
        /// A trigger came in during a pass: run one more.
        var drainAgain = false
        /// Not yet started, FIFO.
        var writes: [WriteRequest] = []
        var writing = false
        init(generation: Int, peripheral: any BLEPeripheral, info: BLELinkInfo) {
            self.generation = generation
            self.peripheral = peripheral
            self.info = info
        }
    }

    private final class WriteRequest: @unchecked Sendable {
        let id: Int
        let data: Data
        /// Guarded by the transport's `lock`; nil once resumed.
        var continuation: CheckedContinuation<Void, Error>?
        init(id: Int, data: Data, continuation: CheckedContinuation<Void, Error>) {
            self.id = id
            self.data = data
            self.continuation = continuation
        }
    }

    private enum Phase {
        case idle
        case connecting(Attempt)
        case connected(Link)
    }

    /// Guards everything below. Events are yielded while holding it, and every
    /// link-scoped step re-checks the generation under it, so nothing from a
    /// link can follow its `.disconnected`. Never held across an `await`.
    private let lock = NSLock()
    private var phase: Phase = .idle
    private var nextGeneration = 0
    private var nextWriteID = 0
    /// The last teardown's `peripheral.disconnect()`; a redial waits for it.
    private var closing: Task<Void, Never>?
    /// A link came up once: every later connect is a reconnect, which waits for
    /// the node without `connectTimeoutMs` (in the background iOS may never run that timer).
    private var hadLink = false

    public init(
        central: any BLECentral, peripheralID: BLEPeripheralID,
        config: BLETransportConfig = BLETransportConfig(), clock: any MeshClock = SystemClock()
    ) {
        self.central = central
        self.peripheralID = peripheralID
        self.config = config
        self.clock = clock
        var c: AsyncStream<TransportEvent>.Continuation!
        // Unbounded: the protocol promises no event is ever lost or reordered.
        events = AsyncStream(bufferingPolicy: .unbounded) { c = $0 }
        continuation = c
    }

    deinit {
        let peripheral: (any BLEPeripheral)? = locked {
            switch phase {
            case .idle: return nil
            case .connecting(let attempt): return attempt.peripheral
            case .connected(let link): return link.peripheral
            }
        }
        if let peripheral { Task { await peripheral.disconnect() } }
        continuation.finish()
    }

    /// Limits of the current link; nil while not connected.
    public var linkInfo: BLELinkInfo? {
        locked {
            if case .connected(let link) = phase { return link.info }
            return nil
        }
    }

    // MARK: MeshTransport

    private enum ConnectStep {
        case done
        case waitForClose(Task<Void, Never>)
        case join(Task<Void, Error>, generation: Int)
    }

    /// Cancelling a caller abandons the attempt for every caller, like `disconnect()`.
    public func connect() async throws {
        while true {
            let step: ConnectStep = locked {
                switch phase {
                case .connected:
                    return .done
                case .connecting(let attempt):
                    return .join(attempt.task, generation: attempt.generation)
                case .idle:
                    if let closing { return .waitForClose(closing) }
                    nextGeneration += 1
                    let generation = nextGeneration
                    let task = Task { try await self.runAttempt(generation: generation) }
                    phase = .connecting(Attempt(generation: generation, task: task))
                    continuation.yield(.state(.connecting))
                    return .join(task, generation: generation)
                }
            }
            switch step {
            case .done:
                return
            case .waitForClose(let task):
                await task.value
                locked { if closing == task { closing = nil } }
            case .join(let task, let generation):
                try await withTaskCancellationHandler {
                    try await task.value
                } onCancel: {
                    self.abandonAttempt(generation: generation)
                }
                return
            }
        }
    }

    public func disconnect() async {
        let (closing, attemptTask): (Task<Void, Never>?, Task<Void, Error>?) = locked {
            let attemptTask = tearDownLocked(reason: nil, closePeripheral: true)
            return (self.closing, attemptTask)
        }
        attemptTask?.cancel()
        await closing?.value
        // Let a cancelled connect unwind (and close a handle it was just given).
        _ = await attemptTask?.result
    }

    public func send(_ toRadio: Data) async throws {
        let id: Int = locked {
            nextWriteID += 1
            return nextWriteID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                lock.lock()
                defer { lock.unlock() }
                guard case .connected(let link) = phase else {
                    c.resume(throwing: TransportError.notConnected)
                    return
                }
                // BLE has no framing, so a message that does not fit one write cannot be sent.
                let limit = min(MeshtasticBLE.maxMessageLength, link.info.maxWriteWithResponse)
                guard toRadio.count <= limit else {
                    c.resume(throwing: TransportError.writeFailed(
                        "ToRadio of \(toRadio.count) bytes is longer than this link allows: \(limit) bytes "
                            + "(Meshtastic limit \(MeshtasticBLE.maxMessageLength), "
                            + "Bluetooth write limit \(link.info.maxWriteWithResponse))"))
                    return
                }
                guard !Task.isCancelled else {
                    c.resume(throwing: CancellationError())
                    return
                }
                link.writes.append(WriteRequest(id: id, data: toRadio, continuation: c))
                startWriterLocked(link)
            }
        } onCancel: {
            self.cancelQueuedWrite(id: id)
        }
    }

    // MARK: Connect

    private func runAttempt(generation: Int) async throws {
        var peripheral: (any BLEPeripheral)?
        do {
            do {
                try await central.waitUntilPoweredOn(
                    timeoutMs: config.bluetoothReadyTimeoutMs, waitsWhilePoweredOff: true, clock: clock)
            } catch {
                throw SetupFailure(Self.radioMessage(error))
            }
            let p = try await dial(timeoutMs: locked { hadLink } ? nil : config.connectTimeoutMs)
            peripheral = p
            guard adopt(p, generation: generation) else { throw CancellationError() }
            try await setupStep("discovering the Meshtastic service") {
                try await p.discover(
                    service: MeshtasticBLE.service,
                    characteristics: [MeshtasticBLE.toRadio, MeshtasticBLE.fromRadio, MeshtasticBLE.fromNum])
            }
            try await setupStep("subscribing to FromNum") {
                try await p.setNotify(true, for: MeshtasticBLE.fromNum)
            }
            let info = BLELinkInfo(
                maxWriteWithResponse: p.maximumWriteLength(.withResponse),
                maxWriteWithoutResponse: p.maximumWriteLength(.withoutResponse))
            guard goLive(p, info: info, generation: generation) else { throw CancellationError() }
        } catch {
            let current = locked { isAttempt(generation) }
            // Not current: `disconnect()` or a cancelled caller already reported the end.
            let message = current ? Self.describe(error) : "connect cancelled"
            if let peripheral { await Self.close(peripheral, ms: config.operationTimeoutMs, clock: clock) }
            locked {
                guard isAttempt(generation) else { return }
                phase = .idle
                continuation.yield(.state(.disconnected(reason: message)))
            }
            throw TransportError.connectFailed(message)
        }
    }

    private enum DialStep: Sendable {
        case connected(any BLEPeripheral)
        case failed(Error)
        case timedOut
        case timerStopped
    }

    /// `central.connect`, bounded by `timeoutMs` when there is one. The request itself
    /// never expires, so a timeout cancels it; a handle that still slips through is closed.
    private func dial(timeoutMs: Int64?) async throws -> any BLEPeripheral {
        let central = central, id = peripheralID, clock = clock
        guard let ms = timeoutMs else { return try await central.connect(id) }
        let (peripheral, failure, timedOut) = await withTaskGroup(of: DialStep.self) {
            group -> ((any BLEPeripheral)?, Error?, Bool) in
            group.addTask {
                do { return .connected(try await central.connect(id)) } catch { return .failed(error) }
            }
            group.addTask {
                do { try await clock.sleep(forMs: ms) } catch { return .timerStopped }
                return .timedOut
            }
            var peripheral: (any BLEPeripheral)?
            var failure: Error?
            var timedOut = false
            for await step in group {
                switch step {
                case .connected(let p):
                    peripheral = p
                    group.cancelAll()
                case .failed(let error):
                    failure = error
                    group.cancelAll()
                case .timedOut:
                    if peripheral == nil { timedOut = true }
                    group.cancelAll()
                case .timerStopped:
                    break
                }
            }
            return (peripheral, failure, timedOut)
        }
        if timedOut {
            if let peripheral { await Self.close(peripheral, ms: config.operationTimeoutMs, clock: clock) }
            throw SetupFailure("node \(id) did not connect within \(ms) ms (out of range or switched off?)")
        }
        if let peripheral { return peripheral }
        throw failure ?? BLEError.cancelled
    }

    private func setupStep(_ what: String, _ operation: @escaping @Sendable () async throws -> Void) async throws {
        let ms = config.setupTimeoutMs
        switch await Self.withDeadline(ms: ms, clock: clock, operation) {
        case .success:
            return
        case .failure(is OperationTimeout):
            throw SetupFailure(
                "Bluetooth setup timed out after \(ms) ms while \(what) (if a pairing dialog is open, enter the node's PIN)")
        case .failure(let error):
            throw error
        }
    }

    private func isAttempt(_ generation: Int) -> Bool {
        if case .connecting(let attempt) = phase, attempt.generation == generation { return true }
        return false
    }

    private func adopt(_ peripheral: any BLEPeripheral, generation: Int) -> Bool {
        locked {
            guard case .connecting(let attempt) = phase, attempt.generation == generation else { return false }
            attempt.peripheral = peripheral
            return true
        }
    }

    private func goLive(_ peripheral: any BLEPeripheral, info: BLELinkInfo, generation: Int) -> Bool {
        locked {
            guard isAttempt(generation) else { return false }
            let link = Link(generation: generation, peripheral: peripheral, info: info)
            phase = .connected(link)
            hadLink = true
            continuation.yield(.state(.connected))
            // Both start under the lock: no data can precede `.connected`.
            startEventsLocked(link)
            triggerDrainLocked(link)
            return true
        }
    }

    private func abandonAttempt(generation: Int) {
        let task: Task<Void, Error>? = locked {
            guard isAttempt(generation) else { return nil }
            return tearDownLocked(reason: "connect cancelled", closePeripheral: true)
        }
        task?.cancel()
    }

    // MARK: Link end

    /// Ends the current attempt or link and emits its one `.disconnected`.
    /// Caller holds `lock`. `closePeripheral` is false when the peripheral itself
    /// reported the end. Returns an aborted attempt's task, for the caller to
    /// cancel once unlocked (cancellation runs handlers synchronously).
    @discardableResult
    private func tearDownLocked(reason: String?, closePeripheral: Bool) -> Task<Void, Error>? {
        var peripheral: (any BLEPeripheral)?
        var attemptTask: Task<Void, Error>?
        switch phase {
        case .idle:
            return nil
        case .connecting(let attempt):
            peripheral = attempt.peripheral
            attemptTask = attempt.task
        case .connected(let link):
            peripheral = link.peripheral
            let queued = link.writes
            link.writes.removeAll()
            for request in queued {
                request.continuation?.resume(throwing: TransportError.notConnected)
                request.continuation = nil
            }
        }
        phase = .idle
        if closePeripheral, let peripheral {
            closing = Task { [ms = config.operationTimeoutMs, clock] in
                await Self.close(peripheral, ms: ms, clock: clock)
            }
        }
        continuation.yield(.state(.disconnected(reason: reason)))
        return attemptTask
    }

    /// `peripheral.disconnect()` waits for the stack's disconnect callback; if that
    /// never comes, `disconnect()` (so `Session.stop()`) and every redial would hang.
    private static func close(_ peripheral: any BLEPeripheral, ms: Int64, clock: any MeshClock) async {
        _ = await withDeadline(ms: ms, clock: clock) {
            await peripheral.disconnect()
        }
    }

    /// The current link if it is `generation`. Caller holds `lock`.
    private func liveLink(_ generation: Int) -> Link? {
        if case .connected(let link) = phase, link.generation == generation { return link }
        return nil
    }

    // MARK: Peripheral events

    private func startEventsLocked(_ link: Link) {
        let generation = link.generation
        let stream = link.peripheral.events
        Task { [weak self] in
            for await event in stream {
                guard let self else { return }
                self.handle(event, generation: generation)
            }
        }
    }

    private func handle(_ event: BLEPeripheralEvent, generation: Int) {
        lock.lock()
        defer { lock.unlock() }
        // Events of an older handle (after a reconnect) are stale.
        guard let link = liveLink(generation) else { return }
        switch event {
        case .notification(let characteristic, let value):
            guard characteristic == MeshtasticBLE.fromNum else { return }
            // 0 and odd lengths are only "has data"; they never mean a reboot.
            if let number = Self.fromNum(value), number != 0 {
                if number < link.highestFromNum {
                    tearDownLocked(
                        reason: "node rebooted (FromNum went from \(link.highestFromNum) to \(number))",
                        closePeripheral: true)
                    return
                }
                link.highestFromNum = number
            }
            triggerDrainLocked(link)
        case .servicesChanged:
            tearDownLocked(reason: "node's Bluetooth services changed", closePeripheral: true)
        case .disconnected(let reason):
            tearDownLocked(reason: reason ?? "Bluetooth link lost", closePeripheral: false)
        }
    }

    // MARK: Drain (FromRadio)

    /// Starts a pass, or asks the running one for exactly one more. Caller holds `lock`.
    private func triggerDrainLocked(_ link: Link) {
        if link.draining {
            link.drainAgain = true
            return
        }
        link.draining = true
        let generation = link.generation
        let peripheral = link.peripheral
        let clock = clock
        Task { [weak self] in
            while let timeoutMs = self?.drainReadTimeout(generation) {
                let result = await Self.withDeadline(ms: timeoutMs, clock: clock) {
                    try await peripheral.read(MeshtasticBLE.fromRadio)
                }
                guard self?.drainStep(result, timeoutMs: timeoutMs, generation: generation) == true else { return }
            }
        }
    }

    private func drainReadTimeout(_ generation: Int) -> Int64? {
        locked { liveLink(generation).map(operationTimeout) }
    }

    /// Handles one read; true when the drain should read again.
    private func drainStep(_ result: Result<Data, Error>, timeoutMs: Int64, generation: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let link = liveLink(generation) else { return false }
        switch result {
        case .success(let value):
            link.setupDone = true
            if !value.isEmpty {
                continuation.yield(.fromRadio(value))
                return true
            }
            // Checked in the same critical section as the trigger sets it: none is lost.
            if link.drainAgain {
                link.drainAgain = false
                return true
            }
            link.draining = false
            return false
        case .failure(let error):
            link.draining = false
            if case BLEError.disconnected = error { return false }
            let reason: String
            if error is OperationTimeout {
                reason = "FromRadio read timed out after \(timeoutMs) ms"
                    + (link.setupDone ? "" : " (pairing not completed?)")
            } else {
                reason = "FromRadio read failed: \(Self.describe(error))"
            }
            tearDownLocked(reason: reason, closePeripheral: true)
            return false
        }
    }

    // MARK: Writes (ToRadio)

    /// Caller holds `lock`.
    private func startWriterLocked(_ link: Link) {
        guard !link.writing, !link.writes.isEmpty else { return }
        link.writing = true
        let generation = link.generation
        let peripheral = link.peripheral
        let clock = clock
        Task { [weak self] in
            while let next = self?.nextWrite(generation) {
                let (request, timeoutMs) = next
                let data = request.data
                let result = await Self.withDeadline(ms: timeoutMs, clock: clock) {
                    try await peripheral.write(data, to: MeshtasticBLE.toRadio, type: .withResponse)
                }
                guard let self else {
                    request.continuation?.resume(throwing: TransportError.notConnected)
                    request.continuation = nil
                    return
                }
                self.finishWrite(request, result: result, timeoutMs: timeoutMs, generation: generation)
            }
        }
    }

    /// Takes the next queued write off the queue (from now on it cannot be cancelled).
    private func nextWrite(_ generation: Int) -> (WriteRequest, Int64)? {
        locked {
            guard let link = liveLink(generation) else { return nil }
            guard !link.writes.isEmpty else {
                link.writing = false
                return nil
            }
            return (link.writes.removeFirst(), operationTimeout(link))
        }
    }

    private func finishWrite(_ request: WriteRequest, result: Result<Void, Error>, timeoutMs: Int64, generation: Int) {
        lock.lock()
        defer { lock.unlock() }
        let c = request.continuation
        request.continuation = nil
        let link = liveLink(generation)
        switch result {
        case .success:
            // The firmware queues its answer (a whole config dump, say) without always notifying.
            if let link { triggerDrainLocked(link) }
            c?.resume()
        case .failure(let error):
            if case BLEError.disconnected = error {
                c?.resume(throwing: TransportError.notConnected)
                return
            }
            let message: String
            var dropLink = false
            if error is OperationTimeout {
                message = "ToRadio write timed out after \(timeoutMs) ms"
                dropLink = true
            } else {
                if case BLEError.authenticationFailed = error { dropLink = true }
                message = "ToRadio write failed: \(Self.describe(error))"
            }
            if dropLink, link != nil { tearDownLocked(reason: message, closePeripheral: true) }
            c?.resume(throwing: TransportError.writeFailed(message))
        }
    }

    private func cancelQueuedWrite(id: Int) {
        locked {
            guard case .connected(let link) = phase,
                  let index = link.writes.firstIndex(where: { $0.id == id })
            else { return }
            let request = link.writes.remove(at: index)
            request.continuation?.resume(throwing: CancellationError())
            request.continuation = nil
        }
    }

    // MARK: Helpers

    private func operationTimeout(_ link: Link) -> Int64 {
        link.setupDone ? config.operationTimeoutMs : config.setupTimeoutMs
    }

    /// FromNum as a little-endian `uint32`; nil unless exactly 4 bytes.
    private static func fromNum(_ value: Data) -> UInt32? {
        guard value.count == 4 else { return nil }
        return value.reversed().reduce(0) { $0 << 8 | UInt32($1) }
    }

    private static func radioMessage(_ error: Error) -> String {
        guard case BLEError.unavailable(let state) = error else { return describe(error) }
        switch state {
        case .unauthorized:
            return "Bluetooth access is not allowed for this app: allow it under Settings > Privacy & Security > Bluetooth "
                + "(macOS: System Settings > Privacy & Security > Bluetooth; for meshctl, allow the terminal app it runs in)"
        case .poweredOff:
            return "Bluetooth is off"
        case .unsupported:
            return "this device has no Bluetooth LE"
        case .unknown, .resetting, .poweredOn:
            return "Bluetooth is not ready (state: \(state.rawValue))"
        }
    }

    private static func describe(_ error: Error) -> String {
        if let failure = error as? SetupFailure { return failure.message }
        if error is CancellationError { return "connect cancelled" }
        guard let error = error as? BLEError else { return "\(error)" }
        switch error {
        case .unavailable:
            return radioMessage(error)
        case .peripheralNotFound(let id):
            return "node \(id) is not known to this host (scan for it first)"
        case .connectFailed(let message):
            return "Bluetooth connect failed: \(message)"
        case .disconnected(let reason):
            return reason.map { "Bluetooth link lost: \($0)" } ?? "Bluetooth link lost"
        case .serviceNotFound(let uuid):
            return "the device does not offer the Meshtastic Bluetooth service (\(uuid))"
        case .characteristicNotFound(let uuid):
            return "the node's Meshtastic Bluetooth service lacks characteristic \(uuid)"
        case .authenticationFailed(let message):
            return "Bluetooth pairing failed or was refused (\(message)): check the node's PIN; "
                + "on macOS remove the node under System Settings > Bluetooth and pair again"
        case .operationFailed(let message):
            return message
        case .busy(let uuid):
            return "a Bluetooth operation on \(uuid) is already in progress"
        case .cancelled:
            return "connect cancelled"
        }
    }

    /// Races `operation` against `ms` on `clock` without waiting for the loser.
    /// BLE operations cannot be cancelled: a timed-out one runs on until the
    /// caller drops the link, and its result is discarded.
    private static func withDeadline<T: Sendable>(
        ms: Int64, clock: any MeshClock, _ operation: @escaping @Sendable () async throws -> T
    ) async -> Result<T, Error> {
        await withCheckedContinuation { (c: CheckedContinuation<Result<T, Error>, Never>) in
            let race = DeadlineRace(c)
            // The timer is registered before the operation starts, so a quick
            // operation always finds it to cancel (no sleeper is left on the clock).
            race.setTimer(Task {
                do { try await clock.sleep(forMs: ms) } catch { return }
                race.finish(.failure(OperationTimeout()))
            })
            Task {
                do { race.finish(.success(try await operation())) } catch { race.finish(.failure(error)) }
            }
        }
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }
}

extension BLETransport {
    /// After iOS relaunches the app for a Bluetooth event (state restoration),
    /// the central, created at launch with a restore identifier, knows which
    /// node the system kept connected. Returns a transport for it (`matching`
    /// wherever it is in the restored list, or without one the first restored
    /// id), or nil. connect() then adopts the live link (the seam returns it at
    /// once) and re-discovers and re-subscribes, because a relaunched process
    /// has no GATT state.
    ///
    /// The restored list is final only once the central reported a state other
    /// than `.unknown`, so this waits for that, or `waitMs` on `clock`, whichever
    /// comes first (cancelling ends the wait at once), then reads the list.
    /// Builds on every platform: on macOS the list is always empty.
    public static func restored(
        central: any BLECentral, matching wanted: BLEPeripheralID? = nil,
        config: BLETransportConfig = BLETransportConfig(), clock: any MeshClock = SystemClock(),
        waitMs: Int64 = 5_000
    ) async -> BLETransport? {
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                // AsyncStream iteration ends on cancellation, so this never outlives the group.
                for await state in central.stateUpdates() where state != .unknown { return }
            }
            group.addTask {
                try? await clock.sleep(forMs: waitMs)
            }
            await group.next()
            group.cancelAll()
        }
        // iOS may hand back several nodes; the one we paired need not be the first.
        let ids = central.restoredPeripheralIDs
        guard let id = wanted.map({ ids.contains($0) ? $0 : nil }) ?? ids.first else { return nil }
        return BLETransport(central: central, peripheralID: id, config: config, clock: clock)
    }
}

/// A connect step failed with a message already written for people.
private struct SetupFailure: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

private struct OperationTimeout: Error {}

/// First of operation and timer wins; the other's outcome is dropped.
private final class DeadlineRace<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Result<T, Error>, Never>?
    private var timer: Task<Void, Never>?

    init(_ continuation: CheckedContinuation<Result<T, Error>, Never>) {
        self.continuation = continuation
    }

    func setTimer(_ task: Task<Void, Never>) {
        lock.lock()
        guard continuation != nil else {
            lock.unlock()
            task.cancel()
            return
        }
        timer = task
        lock.unlock()
    }

    func finish(_ result: Result<T, Error>) {
        lock.lock()
        let c = continuation
        continuation = nil
        let t = timer
        timer = nil
        lock.unlock()
        t?.cancel()
        c?.resume(returning: result)
    }
}
