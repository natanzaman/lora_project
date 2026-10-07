#if os(macOS)
import Darwin
import Foundation
import MeshProto
import XCTest
@testable import MeshKit

/// A pseudo-terminal pair. The transport opens the slave path; the test plays the node on
/// the master. Only ever `openpty`: this file never opens a real `/dev/cu.*` or `/dev/tty.*`.
private final class IntegrationPty: @unchecked Sendable {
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

    /// To the transport this looks like the cable being yanked.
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
}

/// The node's side of the cable: reads framed `ToRadio` from the master, lets a `MockNode`
/// answer, writes framed `FromRadio` back.
private final class IntegrationPtyNode: @unchecked Sendable {
    private let pty: IntegrationPty
    let node: MockNode
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var _toRadio: [ToRadio] = []
    private var _raw = Data()
    private var stopped = false

    init(pty: IntegrationPty, node: MockNode) {
        self.pty = pty
        self.node = node
    }

    func start() {
        task = Task.detached { [self] in await run() }
    }

    func stop() async {
        lock.withLock { stopped = true }
        task?.cancel()
        await task?.value
    }

    var toRadio: [ToRadio] { lock.withLock { _toRadio } }
    var rawBytes: Data { lock.withLock { _raw } }

    private var isStopped: Bool { lock.withLock { stopped } }

    private func run() async {
        var framer = StreamFramer()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while !Task.isCancelled, !isStopped {
            let n = Darwin.read(pty.master, &buffer, buffer.count)
            if n > 0 {
                let chunk = Data(buffer[0..<n])
                lock.withLock { _raw.append(chunk) }
                for frame in framer.push(chunk) {
                    guard case .packet(let data) = frame, let message = try? ToRadio(serializedBytes: data) else { continue }
                    lock.withLock { _toRadio.append(message) }
                    for reply in node.respond(to: message) {
                        if case .fromRadio(let fromRadio) = reply, let bytes = try? fromRadio.serializedData(),
                           let framed = try? StreamFramer.frame(bytes) {
                            await write(framed)
                        }
                    }
                }
            } else {
                try? await Task.sleep(nanoseconds: 1_000_000)
            }
        }
    }

    private func write(_ data: Data) async {
        var offset = 0
        let deadline = Date().addingTimeInterval(5)
        while offset < data.count, Date() < deadline, !isStopped {
            let n = data.withUnsafeBytes { Darwin.write(pty.master, $0.baseAddress! + offset, data.count - offset) }
            if n > 0 {
                offset += n
            } else {
                try? await Task.sleep(nanoseconds: 1_000_000)
            }
        }
    }
}

/// A real `Session` over a real `SerialTransport` on a pseudo-terminal.
final class IntegrationSerialTests: XCTestCase {
    func testHandshakeSendAckAndCableYankOverPty() async throws {
        let pty = try IntegrationPty()
        defer { pty.close() }
        let node = MockNode()
        node.ackPolicy = .ackAll
        let ptyNode = IntegrationPtyNode(pty: pty, node: node)
        ptyNode.start()

        let transport = SerialTransport(path: pty.slavePath)
        let clock = ManualClock()
        let ids = IntegrationIdSource(start: 5_000)
        let session = Session(
            transport: transport, clock: clock, config: IntegrationMesh.quietSession,
            random: { 0.5 }, idSource: { ids.take() })
        let senderEvents = IntegrationCollector(await session.events())
        let sessionEvents = IntegrationCollector(await session.sessionEvents())
        defer {
            senderEvents.cancel()
            sessionEvents.cancel()
        }

        // Full handshake over the framed serial line.
        await session.start()
        let ready = await eventually {
            if case .ready = await session.state() { return true }
            return false
        }
        let stateNow = await session.state()
        XCTAssertTrue(ready, "never ready: \(stateNow)")
        XCTAssertEqual(stateNow, .ready(myNodeNum: Fixtures.ownNodeNum))
        XCTAssertEqual(ptyNode.node.wantConfigNonces.count, 1)
        let summary = await session.myNode()
        XCTAssertEqual(summary?.nodeNum, Fixtures.ownNodeNum)

        // A packet goes out as one framed ToRadio; QueueStatus and the ack come back as results.
        let payload = Data([0x01, 0x02, 0x03, 0x04])
        let id = try await session.send(OutgoingPacket(payload: payload, wantAck: true))
        let resolved = await eventually {
            let outcomes = senderEvents.items.compactMap { event -> PacketOutcome? in
                if case .result(let pid, let outcome) = event, pid == id { return outcome }
                return nil
            }
            return outcomes.contains(.handedToNode) && outcomes.contains(.heardOnMesh)
        }
        XCTAssertTrue(resolved, "results never arrived over the serial line")
        let sentPackets = Fixtures.packets(in: ptyNode.toRadio)
        XCTAssertEqual(sentPackets.count, 1)
        XCTAssertEqual(sentPackets.first?.id, id)
        XCTAssertEqual(sentPackets.first?.decoded.payload, payload)
        XCTAssertEqual(sentPackets.first?.wantAck, true)
        // On the wire it really is a 0x94 0xC3 length-prefixed frame (after the 32-byte wake sequence).
        let raw = ptyNode.rawBytes
        XCTAssertEqual(Array(raw.prefix(32)), [UInt8](repeating: StreamFramer.startByte2, count: 32))
        let lastToRadio = try XCTUnwrap(ptyNode.toRadio.last)
        let expectedFrame = try StreamFramer.frame(try lastToRadio.serializedData())
        XCTAssertEqual(raw.suffix(expectedFrame.count), expectedFrame)
        XCTAssertEqual(Array(expectedFrame.prefix(2)), [0x94, 0xC3])

        // Cable yanked: the session notices and starts backing off.
        await ptyNode.stop()
        pty.closeMaster()
        let waiting = await eventually {
            if case .waitingToReconnect = await session.state() { return true }
            return false
        }
        let afterYank = await session.state()
        XCTAssertTrue(waiting, "session did not notice the dead cable: \(afterYank)")
        XCTAssertEqual(afterYank, .waitingToReconnect(attempt: 1))
        let senderStates = senderEvents.items.compactMap { event -> PacketSenderState? in
            if case .state(let s) = event { return s }
            return nil
        }
        XCTAssertEqual(senderStates.last, .unavailable)
        do {
            _ = try await session.send(OutgoingPacket(payload: payload))
            XCTFail("send must fail while the cable is dead")
        } catch {
            XCTAssertEqual(error as? PacketSendError, .notReady)
        }

        await session.stop()
        let final = await session.state()
        XCTAssertEqual(final, .stopped)
    }
}
#endif
