#if os(macOS)
import Darwin
import Foundation
import MeshProto
import XCTest

@testable import MeshKit

/// A pseudo-terminal pair: the transport opens the slave path, the test plays the node on the master.
/// Never touches a real `/dev/cu.*` device.
private final class SerialPty: @unchecked Sendable {
    let master: Int32
    private var slave: Int32
    let slavePath: String
    private let lock = NSLock()
    private var masterOpen = true

    init() throws {
        var m: Int32 = -1
        var s: Int32 = -1
        var name = [CChar](repeating: 0, count: 256)
        guard openpty(&m, &s, &name, nil, nil) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        master = m
        slave = s
        slavePath = String(cString: name)
        _ = fcntl(m, F_SETFL, fcntl(m, F_GETFL) | O_NONBLOCK)
    }

    deinit { close() }

    /// Closes the master: to the transport this looks like the cable being yanked.
    func closeMaster() {
        lock.lock(); defer { lock.unlock() }
        if masterOpen {
            Darwin.close(master)
            masterOpen = false
        }
    }

    func close() {
        closeMaster()
        lock.lock(); defer { lock.unlock() }
        if slave >= 0 {
            Darwin.close(slave)
            slave = -1
        }
    }

    /// Reads exactly `count` bytes (or fewer after `timeout`).
    func read(count: Int, timeout: TimeInterval = 5) async -> Data {
        var out = Data()
        let deadline = Date().addingTimeInterval(timeout)
        var buffer = [UInt8](repeating: 0, count: 8192)
        while out.count < count, Date() < deadline, !Task.isCancelled {
            let want = min(buffer.count, count - out.count)
            let n = Darwin.read(master, &buffer, want)
            if n > 0 {
                out.append(contentsOf: buffer[0..<n])
            } else {
                try? await Task.sleep(nanoseconds: 1_000_000)
            }
        }
        return out
    }

    func write(_ data: Data) async {
        var offset = 0
        let deadline = Date().addingTimeInterval(10)
        while offset < data.count, Date() < deadline {
            let n = data.withUnsafeBytes { Darwin.write(master, $0.baseAddress! + offset, data.count - offset) }
            if n > 0 {
                offset += n
            } else {
                try? await Task.sleep(nanoseconds: 1_000_000)
            }
        }
    }
}

/// Collects a transport's events on a background task.
private final class SerialEventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [TransportEvent] = []
    private var task: Task<Void, Never>?

    init(_ transport: MeshTransport) {
        let stream = transport.events
        task = Task { [self] in
            for await event in stream { append(event) }
        }
    }

    private func append(_ event: TransportEvent) {
        lock.lock(); defer { lock.unlock() }
        _events.append(event)
    }

    deinit { task?.cancel() }

    var events: [TransportEvent] {
        lock.lock(); defer { lock.unlock() }
        return _events
    }

    /// Everything except state changes.
    var data: [TransportEvent] {
        events.filter {
            if case .state = $0 { return false }
            return true
        }
    }

    var states: [TransportState] {
        events.compactMap {
            if case .state(let s) = $0 { return s }
            return nil
        }
    }

    var disconnectedCount: Int {
        states.filter {
            if case .disconnected = $0 { return true }
            return false
        }.count
    }

    func cancel() { task?.cancel() }
}

private func serialPayload(_ seed: Int, count: Int) -> Data {
    Data((0..<count).map { UInt8(truncatingIfNeeded: seed &* 31 &+ $0 &* 7) })
}

private func serialFrame(_ payload: Data) -> Data {
    try! StreamFramer.frame(payload)
}

final class SerialTransportTests: XCTestCase {
    private var ptys: [SerialPty] = []
    private var logs: [SerialEventLog] = []
    private var transports: [SerialTransport] = []

    override func tearDown() async throws {
        for t in transports { await t.disconnect() }
        for l in logs { l.cancel() }
        for p in ptys { p.close() }
        transports = []
        logs = []
        ptys = []
    }

    private func makePty() throws -> SerialPty {
        let p = try SerialPty()
        ptys.append(p)
        return p
    }

    private func makeTransport(_ pty: SerialPty) -> (SerialTransport, SerialEventLog) {
        let t = SerialTransport(path: pty.slavePath)
        let log = SerialEventLog(t)
        transports.append(t)
        logs.append(log)
        return (t, log)
    }

    /// A connected transport with the wake bytes already consumed on the master.
    private func connected() async throws -> (SerialPty, SerialTransport, SerialEventLog) {
        let pty = try makePty()
        let (t, log) = makeTransport(pty)
        try await t.connect()
        let wake = await pty.read(count: 32)
        XCTAssertEqual(wake.count, 32)
        return (pty, t, log)
    }

    // MARK: Connect

    func testConnectEventsAndWakeBytesThenFramedSend() async throws {
        let pty = try makePty()
        let (t, log) = makeTransport(pty)
        try await t.connect()
        let ok = await eventually { log.states.count >= 2 }
        XCTAssertTrue(ok)
        XCTAssertEqual(log.states, [.connecting, .connected])

        let wake = await pty.read(count: 32)
        XCTAssertEqual(wake, Data(repeating: 0xC3, count: 32))

        var msg = ToRadio()
        msg.wantConfigID = 0x1234_5678
        let payload = try msg.serializedData()
        try await t.send(payload)

        let framed = serialFrame(payload)
        let got = await pty.read(count: framed.count)
        XCTAssertEqual(got, framed)
        XCTAssertEqual(Array(got.prefix(2)), [0x94, 0xC3])
        // Nothing else follows the frame.
        let extra = await pty.read(count: 1, timeout: 0.1)
        XCTAssertTrue(extra.isEmpty)
    }

    func testWakeSequenceSentOncePerConnect() async throws {
        let (pty, t, _) = try await connected()
        try await t.send(Data([1, 2, 3]))
        try await t.send(Data([4, 5]))
        let got = await pty.read(count: 7 + 6)
        XCTAssertEqual(got, serialFrame(Data([1, 2, 3])) + serialFrame(Data([4, 5])))
    }

    func testDoubleConnectIsNoOp() async throws {
        let (pty, t, log) = try await connected()
        try await t.connect()
        _ = await eventually { log.states.count >= 2 }
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(log.states, [.connecting, .connected])
        // No second wake sequence.
        let extra = await pty.read(count: 1, timeout: 0.1)
        XCTAssertTrue(extra.isEmpty)
    }

    func testConnectToMissingPathThrowsAndEmitsDisconnected() async throws {
        let t = SerialTransport(path: "/dev/cu.meshkit-test-does-not-exist")
        let log = SerialEventLog(t)
        logs.append(log)
        transports.append(t)
        do {
            try await t.connect()
            XCTFail("expected connectFailed")
        } catch TransportError.connectFailed(let message) {
            XCTAssertTrue(message.contains("errno"), message)
        }
        let ok = await eventually { log.states.count >= 2 }
        XCTAssertTrue(ok)
        XCTAssertEqual(log.states.first, .connecting)
        guard case .disconnected(let reason)? = log.states.last else { return XCTFail("no disconnected") }
        XCTAssertNotNil(reason)
        XCTAssertEqual(log.disconnectedCount, 1)
        do {
            try await t.send(Data([1]))
            XCTFail("expected notConnected")
        } catch {
            XCTAssertEqual(error as? TransportError, .notConnected)
        }
    }

    func testRefuses1200Baud() async throws {
        let pty = try makePty()
        let t = SerialTransport(path: pty.slavePath, baudRate: 1200)
        let log = SerialEventLog(t)
        logs.append(log)
        do {
            try await t.connect()
            XCTFail("expected connectFailed")
        } catch TransportError.connectFailed(let message) {
            XCTAssertTrue(message.contains("1200"), message)
        }
        _ = await eventually { log.states.count >= 2 }
        XCTAssertEqual(log.disconnectedCount, 1)
        // Nothing was written to the port.
        let got = await pty.read(count: 1, timeout: 0.1)
        XCTAssertTrue(got.isEmpty)
    }

    func testAvailablePortsOnlyListsCuDevices() {
        let ports = SerialTransport.availablePorts()
        XCTAssertEqual(ports, ports.sorted())
        for p in ports { XCTAssertTrue(p.hasPrefix("/dev/cu."), p) }
    }

    // MARK: Sending

    func testSendWhenNotConnectedThrows() async {
        let t = SerialTransport(path: "/dev/cu.meshkit-test-does-not-exist")
        do {
            try await t.send(Data([1]))
            XCTFail("expected notConnected")
        } catch {
            XCTAssertEqual(error as? TransportError, .notConnected)
        }
    }

    func testOversizedSendRejectedAndMaxSizeAccepted() async throws {
        let (pty, t, _) = try await connected()
        do {
            try await t.send(Data(repeating: 1, count: 513))
            XCTFail("expected writeFailed")
        } catch {
            XCTAssertEqual(error as? TransportError, .writeFailed("payload too large"))
        }
        let big = serialPayload(1, count: 512)
        try await t.send(big)
        let framed = serialFrame(big)
        let got = await pty.read(count: framed.count)
        XCTAssertEqual(got, framed)
    }

    func testConcurrentSendsDoNotInterleave() async throws {
        let (pty, t, _) = try await connected()
        let tasks = 20
        let perTask = 10
        var expected = Set<Data>()
        var expectedBytes = 0
        for task in 0..<tasks {
            for i in 0..<perTask {
                let p = serialPayload(task * 1000 + i, count: 1 + (task * 37 + i * 101) % 512)
                expected.insert(p)
                expectedBytes += p.count + 4
            }
        }
        XCTAssertEqual(expected.count, tasks * perTask)

        let reader = Task { await pty.read(count: expectedBytes, timeout: 20) }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for task in 0..<tasks {
                group.addTask {
                    for i in 0..<perTask {
                        try await t.send(serialPayload(task * 1000 + i, count: 1 + (task * 37 + i * 101) % 512))
                    }
                }
            }
            try await group.waitForAll()
        }
        let bytes = await reader.value
        XCTAssertEqual(bytes.count, expectedBytes)
        var framer = StreamFramer()
        var seen = Set<Data>()
        for frame in framer.push(bytes) {
            switch frame {
            case .packet(let p): seen.insert(p)
            case .debugText(let text): XCTFail("junk between frames: \(text)")
            }
        }
        XCTAssertEqual(seen, expected)
        XCTAssertEqual(framer.resyncCount, 0)
    }

    func testBurstOf200LargeFramesArrivesIntact() async throws {
        let (pty, t, _) = try await connected()
        let payloads = (0..<200).map { serialPayload($0, count: 300 + ($0 * 13) % 213) }
        let total = payloads.reduce(0) { $0 + $1.count + 4 }
        let reader = Task { await pty.read(count: total, timeout: 20) }
        for p in payloads { try await t.send(p) }
        let bytes = await reader.value
        var framer = StreamFramer()
        let frames = framer.push(bytes)
        XCTAssertEqual(frames, payloads.map { .packet($0) })
    }

    // MARK: Receiving

    func testReceivesWholeFrameAndDebugTextInOrder() async throws {
        let (pty, _, log) = try await connected()
        let p1 = serialPayload(1, count: 40)
        let p2 = serialPayload(2, count: 17)
        await pty.write(
            Data("INFO | boot\r\n".utf8) + serialFrame(p1) + Data("DEBUG x\n".utf8) + serialFrame(p2))
        let expected: [TransportEvent] = [
            .debugText("INFO | boot"), .fromRadio(p1), .debugText("DEBUG x"), .fromRadio(p2),
        ]
        let ok = await eventually { log.data.count >= expected.count }
        XCTAssertTrue(ok)
        XCTAssertEqual(log.data, expected)
    }

    func testReceivesFrameFragmentedByteByByte() async throws {
        let (pty, _, log) = try await connected()
        let p1 = serialPayload(3, count: 60)
        let stream = Data("hello\n".utf8) + serialFrame(p1) + Data("bye\n".utf8)
        for byte in stream {
            await pty.write(Data([byte]))
            try? await Task.sleep(nanoseconds: 200_000)
        }
        let expected: [TransportEvent] = [.debugText("hello"), .fromRadio(p1), .debugText("bye")]
        let ok = await eventually { log.data.count >= expected.count }
        XCTAssertTrue(ok)
        XCTAssertEqual(log.data, expected)
    }

    func testReceivesTwoFramesAtOnceAndJunk() async throws {
        let (pty, _, log) = try await connected()
        let p1 = serialPayload(4, count: 5)
        let p2 = serialPayload(5, count: 500)
        // 0x94 followed by a non-0xC3 byte is junk, handed through as lossy text.
        let junk = Data([0x78, 0x78, 0x94, 0x79, 0x79, 0x0A])
        await pty.write(serialFrame(p1) + serialFrame(p2) + junk + serialFrame(p1))
        let expected: [TransportEvent] = [
            .fromRadio(p1), .fromRadio(p2), .debugText("xx\u{FFFD}yy"), .fromRadio(p1),
        ]
        let ok = await eventually { log.data.count >= expected.count }
        XCTAssertTrue(ok)
        XCTAssertEqual(log.data, expected)
    }

    func testStateEventsStayOrderedWithData() async throws {
        let (pty, t, log) = try await connected()
        let p = serialPayload(6, count: 9)
        await pty.write(serialFrame(p))
        _ = await eventually { log.data.count >= 1 }
        await t.disconnect()
        _ = await eventually { log.disconnectedCount >= 1 }
        XCTAssertEqual(log.events, [.state(.connecting), .state(.connected), .fromRadio(p), .state(.disconnected(reason: nil))])
    }

    // MARK: Disconnect and drops

    func testDisconnectIsIdempotentAndEmitsOneDisconnected() async throws {
        let (_, t, log) = try await connected()
        await t.disconnect()
        await t.disconnect()
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(log.states, [.connecting, .connected, .disconnected(reason: nil)])
        do {
            try await t.send(Data([1]))
            XCTFail("expected notConnected")
        } catch {
            XCTAssertEqual(error as? TransportError, .notConnected)
        }
    }

    func testDisconnectWithoutConnectEmitsNothing() async {
        let t = SerialTransport(path: "/dev/cu.meshkit-test-does-not-exist")
        let log = SerialEventLog(t)
        logs.append(log)
        await t.disconnect()
        try? await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertTrue(log.events.isEmpty)
    }

    func testClosingMasterEmitsOneDisconnectedAndSendThrows() async throws {
        let (pty, t, log) = try await connected()
        let p = serialPayload(7, count: 11)
        await pty.write(serialFrame(p) + Data("partial text".utf8))
        // Closing the master discards bytes the slave has not read yet, so let them arrive first.
        _ = await eventually { log.data.count >= 1 }
        try? await Task.sleep(nanoseconds: 100_000_000)
        pty.closeMaster()
        let ok = await eventually { log.disconnectedCount >= 1 }
        XCTAssertTrue(ok)
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(log.disconnectedCount, 1)
        // The unterminated text line is flushed before the state change.
        XCTAssertEqual(log.events.dropLast().suffix(2), [.fromRadio(p), .debugText("partial text")])
        guard case .disconnected(let reason)? = log.states.last else { return XCTFail("no disconnected") }
        XCTAssertNotNil(reason)
        do {
            try await t.send(Data([1]))
            XCTFail("expected notConnected")
        } catch {
            XCTAssertEqual(error as? TransportError, .notConnected)
        }
        // An explicit disconnect after a drop is not another transition.
        await t.disconnect()
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(log.disconnectedCount, 1)
    }

    func testReconnectAfterDropOnFreshPty() async throws {
        let first = try makePty()
        let t = SerialTransport(path: first.slavePath)
        let log = SerialEventLog(t)
        logs.append(log)
        transports.append(t)
        try await t.connect()
        _ = await first.read(count: 32)
        first.closeMaster()
        let dropped = await eventually { log.disconnectedCount >= 1 }
        XCTAssertTrue(dropped)

        // The dead pty's path is gone with it, so reconnecting means a fresh pty and a fresh transport
        // (the Session owns the reconnect policy); the drop must not leave the exclusive lock or fd behind.
        let second = try makePty()
        let t2 = SerialTransport(path: second.slavePath)
        let log2 = SerialEventLog(t2)
        logs.append(log2)
        transports.append(t2)
        try await t2.connect()
        let wake = await second.read(count: 32)
        XCTAssertEqual(wake, Data(repeating: 0xC3, count: 32))
        // The log is filled by a pump task, so wait for the events rather than racing it.
        let sawStates = await eventually { log2.states.count >= 2 }
        XCTAssertTrue(sawStates)
        XCTAssertEqual(log2.states.prefix(2), [.connecting, .connected])
    }

    func testReconnectOnSamePortAfterDisconnectSendsWakeAgain() async throws {
        let (pty, t, log) = try await connected()
        await t.disconnect()
        try await t.connect()
        let wake = await pty.read(count: 32)
        XCTAssertEqual(wake, Data(repeating: 0xC3, count: 32))
        let p = serialPayload(8, count: 12)
        await pty.write(serialFrame(p))
        let ok = await eventually { log.data.count >= 1 }
        XCTAssertTrue(ok)
        XCTAssertEqual(log.data, [.fromRadio(p)])
        XCTAssertEqual(
            log.states,
            [.connecting, .connected, .disconnected(reason: nil), .connecting, .connected])
    }

    // MARK: End to end

    func testFullHandshakeAgainstMockNodeOverPty() async throws {
        let (pty, t, log) = try await connected()
        let node = MockNode()

        // The "node": parse framed ToRadio off the master, answer with framed FromRadio.
        let nodeTask = Task {
            var framer = StreamFramer()
            while !Task.isCancelled {
                let chunk = await pty.read(count: 1, timeout: 0.05)
                if chunk.isEmpty { continue }
                for frame in framer.push(chunk) {
                    guard case .packet(let payload) = frame, let toRadio = try? ToRadio(serializedBytes: payload)
                    else { continue }
                    for reply in node.respond(to: toRadio) {
                        if case .fromRadio(let message) = reply, let data = try? message.serializedData() {
                            await pty.write(serialFrame(data))
                        }
                    }
                }
            }
        }

        let nonce: UInt32 = 69_420
        var want = ToRadio()
        want.wantConfigID = nonce
        try await t.send(try want.serializedData())

        @Sendable func decoded() -> [FromRadio] {
            log.data.compactMap {
                if case .fromRadio(let d) = $0 { return try? FromRadio(serializedBytes: d) }
                return nil
            }
        }
        let done = await eventually {
            decoded().contains { $0.configCompleteID == nonce }
        }
        XCTAssertTrue(done)
        // Stop the node before the pty closes: a stale reader would otherwise read a reused fd number.
        nodeTask.cancel()
        await nodeTask.value
        let messages = decoded()
        XCTAssertGreaterThan(messages.count, 10)
        XCTAssertEqual(node.wantConfigNonces, [nonce])
        if case .myInfo? = messages.first?.payloadVariant {} else { XCTFail("first message is not my_info") }
        if case .configCompleteID(let id)? = messages.last?.payloadVariant {
            XCTAssertEqual(id, nonce)
        } else {
            XCTFail("last message is not config_complete_id")
        }
    }
}
#endif
