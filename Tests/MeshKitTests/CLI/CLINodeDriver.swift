import Darwin
import Foundation
import MeshProto
import XCTest

@testable import MeshKit

/// A pseudo-terminal pair: `meshctl --port <slavePath>` opens the slave and the test
/// plays the node on the master. Never touches a real `/dev/cu.*` device.
final class CLIPty: @unchecked Sendable {
    let master: Int32
    private var slave: Int32
    let slavePath: String
    private let lock = NSLock()
    private var open = true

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

    /// Both ends stay open until here, so the CLI never sees a hang-up early.
    func close() {
        lock.lock()
        defer { lock.unlock() }
        guard open else { return }
        open = false
        Darwin.close(master)
        Darwin.close(slave)
    }

    /// Bytes available now (empty when none).
    func readAvailable() -> Data {
        lock.lock()
        defer { lock.unlock() }
        guard open else { return Data() }
        var buffer = [UInt8](repeating: 0, count: 8192)
        let n = Darwin.read(master, &buffer, buffer.count)
        return n > 0 ? Data(buffer[0..<n]) : Data()
    }

    func write(_ data: Data) async {
        var offset = 0
        let deadline = Date().addingTimeInterval(10)
        while offset < data.count, Date() < deadline {
            let n = writeSome(data, from: offset)
            if n > 0 {
                offset += n
            } else {
                try? await Task.sleep(nanoseconds: 1_000_000)
            }
        }
    }

    private func writeSome(_ data: Data, from offset: Int) -> Int {
        lock.lock()
        defer { lock.unlock() }
        guard open else { return 0 }
        return data.withUnsafeBytes { Darwin.write(master, $0.baseAddress! + offset, data.count - offset) }
    }
}

/// Plays a `MockNode` over a `CLIPty`: parses the CLI's framed `ToRadio` bytes, hands each
/// to the scripted node and writes its replies back as framed `FromRadio` bytes.
final class CLINodeDriver: @unchecked Sendable {
    let pty: CLIPty
    let node: MockNode
    /// Extra replies for a `ToRadio` (a fake crew peer reacting to what the CLI sent).
    private var peer: (@Sendable (ToRadio) -> [FromRadio])?
    /// Answers in place of `node` (for example `MockAdminFaults.respond`).
    private var responder: (@Sendable (ToRadio) -> [MockTransport.Reply])?
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var _toRadio: [ToRadio] = []
    private var _debugLines: [String] = []

    init(node: MockNode = MockNode(), pty: CLIPty? = nil) throws {
        self.node = node
        self.pty = try pty ?? CLIPty()
    }

    var slavePath: String { pty.slavePath }

    deinit { stop() }

    func setPeer(_ peer: (@Sendable (ToRadio) -> [FromRadio])?) {
        lock.lock()
        defer { lock.unlock() }
        self.peer = peer
    }

    func setResponder(_ responder: (@Sendable (ToRadio) -> [MockTransport.Reply])?) {
        lock.lock()
        defer { lock.unlock() }
        self.responder = responder
    }

    /// Every `ToRadio` the CLI wrote, in order.
    var toRadio: [ToRadio] { lock.lock(); defer { lock.unlock() }; return _toRadio }

    func start() {
        task = Task.detached { [self] in
            var framer = StreamFramer()
            while !Task.isCancelled {
                let data = pty.readAvailable()
                if data.isEmpty {
                    try? await Task.sleep(nanoseconds: 2_000_000)
                    continue
                }
                for frame in framer.push(data) {
                    guard case .packet(let bytes) = frame, let message = try? ToRadio(serializedBytes: bytes) else {
                        continue
                    }
                    await handle(message)
                }
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        pty.close()
    }

    private func handle(_ message: ToRadio) async {
        let (currentPeer, currentResponder) = {
            lock.lock()
            defer { lock.unlock() }
            _toRadio.append(message)
            return (peer, responder)
        }()
        var out = Data()
        for reply in currentResponder?(message) ?? node.respond(to: message) {
            switch reply {
            case .fromRadio(let m): out.append(Self.frame(m))
            case .rawFromRadio(let d): out.append((try? StreamFramer.frame(d)) ?? Data())
            case .debugText(let text): out.append(Data((text + "\r\n").utf8))
            case .disconnect: break
            }
        }
        for m in currentPeer?(message) ?? [] { out.append(Self.frame(m)) }
        if !out.isEmpty { await pty.write(out) }
    }

    /// Unsolicited traffic: something the node "heard" on the mesh.
    func push(_ messages: [FromRadio]) async {
        var out = Data()
        for m in messages { out.append(Self.frame(m)) }
        await pty.write(out)
    }

    func pushDebugText(_ text: String) async {
        await pty.write(Data((text + "\r\n").utf8))
    }

    static func frame(_ message: FromRadio) -> Data {
        try! StreamFramer.frame(message.fixtureWire)
    }

    /// Polls `condition` until true; false after `timeout`.
    func waitFor(timeout: TimeInterval = 15, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return condition()
    }
}
