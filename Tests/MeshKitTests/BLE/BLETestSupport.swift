import Foundation
import MeshProto
import XCTest
@testable import MeshKit

// MARK: - Rig

/// One `BLETransport` over a `FakeBLECentral`, on a `ManualClock`, with its event
/// stream collected. Nothing here touches real Bluetooth.
final class BLERig: @unchecked Sendable {
    static let peripheralID = BLEPeripheralID(UUID(uuidString: "0B1E0000-0000-4000-8000-00000000BEEF")!)

    let clock: ManualClock
    let central: FakeBLECentral
    let config: BLETransportConfig
    let transport: BLETransport
    let events: SessionCollector<TransportEvent>

    init(
        config: BLETransportConfig = BLETransportConfig(), state: BLECentralState = .poweredOn,
        setup: FakeBLEPeripheral.Setup = FakeBLEPeripheral.Setup()
    ) {
        clock = ManualClock()
        central = FakeBLECentral(state: state, setup: setup)
        self.config = config
        transport = BLETransport(central: central, peripheralID: Self.peripheralID, config: config, clock: clock)
        events = SessionCollector(transport.events)
    }

    // MARK: Handles

    var handleCount: Int { central.peripherals.count }

    /// The newest handle (or the one at `index`); fails the test if there is none.
    func handle(_ index: Int? = nil, file: StaticString = #filePath, line: UInt = #line) throws -> FakeBLEPeripheral {
        let all = central.peripherals
        let i = index ?? all.count - 1
        guard all.indices.contains(i) else {
            XCTFail("no handle \(i) (have \(all.count))", file: file, line: line)
            throw BLETestError.missingHandle
        }
        return all[i]
    }

    /// Connects and waits until the first drain pass is over (one empty read, nothing in flight).
    @discardableResult
    func connectAndSettle(file: StaticString = #filePath, line: UInt = #line) async throws -> FakeBLEPeripheral {
        try await transport.connect()
        let h = try handle(file: file, line: line)
        await waitIdle(h, file: file, line: line)
        return h
    }

    /// Waits until the handle's FromRadio queue is empty, no read is in flight and
    /// the last read came back empty, then lets queued tasks run.
    func waitIdle(_ h: FakeBLEPeripheral, file: StaticString = #filePath, line: UInt = #line) async {
        let ok = await eventually {
            h.queuedFromRadio == 0 && h.inFlightCount(.read) == 0 && h.reads() >= 1
        }
        XCTAssertTrue(ok, "drain never went idle", file: file, line: line)
        await settle()
    }

    // MARK: Events

    var all: [TransportEvent] { events.items }

    var fromRadio: [Data] {
        all.compactMap { if case .fromRadio(let d) = $0 { return d } else { return nil } }
    }

    var states: [TransportState] {
        all.compactMap { if case .state(let s) = $0 { return s } else { return nil } }
    }

    var disconnects: [String?] {
        states.compactMap { if case .disconnected(let r) = $0 { return r } else { return nil } }
    }

    var connectedCount: Int { states.filter { $0 == .connected }.count }

    @discardableResult
    func waitFromRadio(_ count: Int, file: StaticString = #filePath, line: UInt = #line) async -> Bool {
        let ok = await eventually { self.fromRadio.count >= count }
        XCTAssertTrue(ok, "only \(fromRadio.count) of \(count) FromRadio values arrived", file: file, line: line)
        return ok
    }

    @discardableResult
    func waitDisconnects(_ count: Int = 1, file: StaticString = #filePath, line: UInt = #line) async -> Bool {
        let ok = await eventually { self.disconnects.count >= count }
        XCTAssertTrue(ok, "expected \(count) .disconnected events, got \(disconnects.count)", file: file, line: line)
        return ok
    }

    @discardableResult
    func waitConnected(_ count: Int = 1, file: StaticString = #filePath, line: UInt = #line) async -> Bool {
        let ok = await eventually { self.connectedCount >= count }
        XCTAssertTrue(ok, "expected \(count) .connected events, got \(connectedCount)", file: file, line: line)
        return ok
    }

    /// Lets queued tasks run (real time, short) before asserting that something did NOT happen.
    func settle(ms: UInt64 = 30) async {
        for _ in 0..<20 { await Task.yield() }
        try? await Task.sleep(nanoseconds: ms * 1_000_000)
    }

    /// Advances the clock in steps until `condition` holds; false if `maxMs` ran out.
    @discardableResult
    func advance(until condition: @Sendable () async -> Bool, maxMs: Int64, stepMs: Int64 = 250) async -> Bool {
        var elapsed: Int64 = 0
        while true {
            if await condition() { return true }
            if elapsed >= maxMs { return false }
            await clock.advance(byMs: stepMs)
            await settle(ms: 2)
            elapsed += stepMs
        }
    }

    func assertGrammar(file: StaticString = #filePath, line: UInt = #line) {
        if let problem = bleEventGrammarViolation(all) {
            XCTFail("transport events out of order: \(problem)\n\(all.map(bleDescribe))", file: file, line: line)
        }
    }
}

enum BLETestError: Error { case missingHandle }

// MARK: - Event invariants

/// Every link is `connecting (connected fromRadio*)? disconnected`; the last may be open.
/// So: no `.fromRadio` outside a connected link, exactly one `.disconnected` per
/// attempt, nothing between links.
func bleEventGrammarViolation(_ events: [TransportEvent]) -> String? {
    enum Phase { case idle, connecting, connected }
    var phase = Phase.idle
    for (i, event) in events.enumerated() {
        switch (phase, event) {
        case (.idle, .state(.connecting)): phase = .connecting
        case (.connecting, .state(.connected)): phase = .connected
        case (.connecting, .state(.disconnected)), (.connected, .state(.disconnected)): phase = .idle
        case (.connected, .fromRadio): break
        default: return "event #\(i) \(bleDescribe(event)) while \(phase)"
        }
    }
    return nil
}

func bleDescribe(_ event: TransportEvent) -> String {
    switch event {
    case .fromRadio(let d): return "fromRadio(\(d.count)B)"
    case .state(let s): return "\(s)"
    case .debugText(let t): return "debugText(\(t))"
    }
}

// MARK: - Small helpers

/// Distinct, recognisable payloads: `size` bytes starting with the big-endian index.
func bleBlob(_ index: Int, size: Int = 8) -> Data {
    var d = Data([UInt8(truncatingIfNeeded: index >> 8), UInt8(truncatingIfNeeded: index)])
    while d.count < size { d.append(UInt8(truncatingIfNeeded: index &* 31 &+ d.count)) }
    return d.prefix(size)
}

func bleConnectFailure(_ error: Error?) -> String? {
    if case .connectFailed(let message)? = error as? TransportError { return message }
    return nil
}

/// Runs `operation` and returns its error (nil on success).
func bleThrown(_ operation: () async throws -> Void) async -> Error? {
    do {
        try await operation()
        return nil
    } catch {
        return error
    }
}

/// A result slot a background task fills in; readable from `eventually`.
final class BLEBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T
    init(_ value: T) { stored = value }
    var value: T {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

final class BLEWeakBox<T: AnyObject>: @unchecked Sendable {
    private let lock = NSLock()
    private weak var stored: T?
    init(_ value: T?) { stored = value }
    var value: T? { lock.withLock { stored } }
}

/// Starts `operation` in a task and records how it ended: nil while running,
/// then `.some(nil)` on success or `.some(error)`.
final class BLEPending: @unchecked Sendable {
    private let box = BLEBox<Error??>(nil)
    let task: Task<Void, Never>

    init(_ operation: @escaping @Sendable () async throws -> Void) {
        let box = self.box
        task = Task {
            do {
                try await operation()
                box.value = .some(nil)
            } catch {
                box.value = .some(error)
            }
        }
    }

    var isFinished: Bool { box.value != nil }
    /// The error it threw; nil while running or on success.
    var error: Error? { box.value ?? nil }

    @discardableResult
    func wait(file: StaticString = #filePath, line: UInt = #line) async -> Error? {
        let ok = await eventually { self.isFinished }
        XCTAssertTrue(ok, "operation never finished", file: file, line: line)
        return error
    }
}

// MARK: - Scripted Meshtastic node behind the fake peripheral

/// Plays a Meshtastic node over the fake GATT table: every `ToRadio` written goes to
/// `MockNode.respond(to:)`, the replies are appended to the FromRadio queue and a
/// FromNum notification follows, like the firmware. FromNum (v2.7.26 behaviour):
/// 0 for every notification during a config dump, otherwise a nonzero counter that
/// grows by the number of queued messages and restarts on a node boot.
final class FakeMeshtasticNode: @unchecked Sendable {
    let node: MockNode
    let central: FakeBLECentral

    private let lock = NSLock()
    private var counter: UInt32 = 0
    private var _notified: [UInt32] = []
    private var _resetCounterOnRestart = false

    init(node: MockNode, central: FakeBLECentral) {
        self.node = node
        self.central = central
        central.onConnect = { [weak self] peripheral in self?.attach(peripheral) }
    }

    /// When true, `restartInPlace` restarts the FromNum counter like a real boot does.
    var resetCounterOnRestart: Bool {
        get { lock.withLock { _resetCounterOnRestart } }
        set { lock.withLock { _resetCounterOnRestart = newValue } }
    }

    /// Every FromNum value notified, in order, across connections.
    var notified: [UInt32] { lock.withLock { _notified } }

    var counterValue: UInt32 { lock.withLock { counter } }

    private func attach(_ peripheral: FakeBLEPeripheral) {
        peripheral.onWriteAccepted = { [weak self, weak peripheral] data in
            guard let self, let peripheral else { return }
            self.handleWrite(data, on: peripheral)
        }
    }

    private func handleWrite(_ data: Data, on peripheral: FakeBLEPeripheral) {
        guard let toRadio = try? ToRadio(serializedBytes: data) else { return }
        let replies = node.respond(to: toRadio)
        var configDump = false
        if case .wantConfigID? = toRadio.payloadVariant { configDump = true }
        deliver(replies, on: peripheral, configDump: configDump)
    }

    /// Node-originated traffic (acks, heard packets) on the current link.
    func push(_ replies: [MockTransport.Reply]) {
        guard let peripheral = central.current else { return }
        deliver(replies, on: peripheral, configDump: false)
    }

    /// The node reboots but the BLE link stays up: it announces `rebooted = true`.
    func restartInPlace() {
        let replies = node.restart(.inPlace)
        guard let peripheral = central.current else { return }
        lock.withLock { if _resetCounterOnRestart { counter = 0 } }
        // A node that just booted is not counting yet: the notice goes out with 0.
        deliver(replies, on: peripheral, configDump: true)
    }

    private func deliver(_ replies: [MockTransport.Reply], on peripheral: FakeBLEPeripheral, configDump: Bool) {
        var values: [Data] = []
        var dropReason: String??
        for reply in replies {
            switch reply {
            case .fromRadio(let message):
                if let d = try? message.serializedData() { values.append(d) }
            case .rawFromRadio(let d):
                values.append(d)
            case .debugText:
                break
            case .disconnect(let reason):
                dropReason = .some(reason)
            }
            if dropReason != nil { break }
        }
        // Counter, queue and notification move together so notifications from the
        // write hook and from the test can never overtake each other.
        lock.withLock {
            guard !values.isEmpty else { return }
            peripheral.enqueue(contentsOf: values)
            var value: UInt32 = 0
            if !configDump {
                counter &+= UInt32(values.count)
                value = counter
            }
            _notified.append(value)
            peripheral.notifyFromNum(value)
        }
        if let dropReason { peripheral.dropLink(reason: dropReason) }
    }
}
