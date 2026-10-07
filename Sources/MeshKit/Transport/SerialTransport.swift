#if os(macOS)
import Darwin
import Dispatch
import Foundation

/// `MeshTransport` over a USB serial port (`/dev/cu.usbmodem*` and friends), macOS only.
///
/// Speaks the `0x94 0xC3` stream framing through `StreamFramer`: whole `ToRadio`
/// protobufs go out, whole `FromRadio` protobufs and the node's debug log lines
/// come back, in order, on `events`.
///
/// Port hygiene for USB CDC nodes: it never opens at 1200 baud (that is the
/// "reboot into bootloader" knock), never toggles DTR/RTS itself, and clears
/// HUPCL so closing the port does not glitch DTR. The OS asserts DTR/RTS when a
/// tty is opened; that cannot be avoided and is what Meshtastic's own client
/// does too. `TIOCEXCL` keeps a second process from fighting over the port.
///
/// Status: compile-checked and software-tested over a pseudo-terminal only.
/// **UNVERIFIED on real USB serial hardware** (T1000-E / T-Echo Plus enumerate
/// as `/dev/cu.usbmodem*`).
public final class SerialTransport: MeshTransport, @unchecked Sendable {
    public let path: String
    public let baudRate: Int

    public let events: AsyncStream<TransportEvent>
    private let continuation: AsyncStream<TransportEvent>.Continuation

    /// One open port. The fd is closed by the read source's cancel handler (the
    /// only safe time), which leaves `closed` so a reconnect can wait for it.
    private final class Link: @unchecked Sendable {
        let fd: Int32
        let generation: Int
        let source: DispatchSourceRead
        let closed: DispatchGroup
        init(fd: Int32, generation: Int, source: DispatchSourceRead, closed: DispatchGroup) {
            self.fd = fd
            self.generation = generation
            self.source = source
            self.closed = closed
        }
    }

    /// Guards everything below. Events are yielded while holding it so state
    /// changes can never overtake the data before them.
    private let lock = NSLock()
    private var state: TransportState = .disconnected(reason: nil)
    private var link: Link?
    private var framer = StreamFramer()
    private var nextGeneration = 0
    /// Set while a torn-down link's fd is not really closed yet (exclusive access
    /// is only free again then); a reconnect waits for it.
    private var closing: DispatchGroup?

    private let readQueue = DispatchQueue(label: "meshkit.serial.read")
    /// Serial, so frames from concurrent senders can never interleave.
    private let writeQueue = DispatchQueue(label: "meshkit.serial.write")

    /// Meshtastic's python client sends this many START1 bytes first: a sleeping
    /// UART wakes up, and a half-received frame on the node resyncs.
    static let wakeSequence = Data(repeating: StreamFramer.startByte2, count: 32)
    static let writeTimeoutNs: UInt64 = 5_000_000_000

    public init(path: String, baudRate: Int = 115_200) {
        self.path = path
        self.baudRate = baudRate
        var c: AsyncStream<TransportEvent>.Continuation!
        // Unbounded: the protocol promises no event is ever lost or reordered.
        events = AsyncStream(bufferingPolicy: .unbounded) { c = $0 }
        continuation = c
    }

    deinit {
        link?.source.cancel()
        continuation.finish()
    }

    /// Candidate USB serial ports, sorted. Only lists directory entries; nothing is opened.
    public static func availablePorts() -> [String] {
        let patterns = [
            "/dev/cu.usbmodem*", "/dev/cu.usbserial*", "/dev/cu.wchusbserial*", "/dev/cu.SLAB_USBtoUART*",
        ]
        var found = Set<String>()
        for pattern in patterns {
            var g = glob_t()
            defer { globfree(&g) }
            guard glob(pattern, 0, nil, &g) == 0 else { continue }
            for i in 0..<Int(g.gl_pathc) {
                if let p = g.gl_pathv[i] { found.insert(String(cString: p)) }
            }
        }
        return found.sorted()
    }

    // MARK: MeshTransport

    public func connect() async throws {
        await waitForClose()
        try connectNow()
    }

    public func disconnect() async {
        disconnectNow()
        await waitForClose()
    }

    public func send(_ toRadio: Data) async throws {
        guard let generation = currentGeneration() else { throw TransportError.notConnected }
        let framed: Data
        do {
            framed = try StreamFramer.frame(toRadio)
        } catch {
            throw TransportError.writeFailed("payload too large")
        }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            writeQueue.async {
                do {
                    try self.writeNow(framed, generation: generation)
                    c.resume()
                } catch {
                    c.resume(throwing: error)
                }
            }
        }
    }

    // MARK: Connect / disconnect (synchronous: every step is a quick syscall)

    private func connectNow() throws {
        lock.lock()
        defer { lock.unlock() }
        if state == .connected { return }

        state = .connecting
        continuation.yield(.state(.connecting))
        do {
            let fd = try openPort()
            nextGeneration += 1
            let generation = nextGeneration
            let group = DispatchGroup()
            group.enter()
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: readQueue)
            source.setEventHandler { [weak self] in
                self?.readable(fd: fd, generation: generation)
            }
            source.setCancelHandler {
                close(fd)
                group.leave()
            }
            link = Link(fd: fd, generation: generation, source: source, closed: group)
            closing = nil
            framer.reset()
            state = .connected
            continuation.yield(.state(.connected))
            // Resumed last, still under the lock: no data can precede `.connected`.
            source.resume()
        } catch {
            let message = (error as? SerialSetupError)?.message ?? "\(error)"
            state = .disconnected(reason: message)
            continuation.yield(.state(state))
            throw TransportError.connectFailed(message)
        }
    }

    private func disconnectNow() {
        lock.lock()
        defer { lock.unlock() }
        guard link != nil else {
            // Nothing open (never connected, or already dropped): not a transition.
            return
        }
        tearDownLocked(reason: nil)
    }

    /// Opens and configures the port, then sends the wake sequence. Runs under `lock`.
    private func openPort() throws -> Int32 {
        // 1200 baud is the USB CDC "enter bootloader" knock: never even try it.
        guard baudRate > 1200 else {
            throw SerialSetupError("refusing baud rate \(baudRate): 1200 or less resets USB CDC nodes into their bootloader")
        }
        let fd = open(path, O_RDWR | O_NOCTTY | O_NONBLOCK)
        guard fd >= 0 else { throw SerialSetupError("open \(path): \(errnoText(errno))") }
        do {
            // Exclusive access; a pty or odd driver may not support it (EBUSY would mean a real conflict).
            if ioctl(fd, UInt(TIOCEXCL)) != 0 {
                let e = errno
                if e == EBUSY { throw SerialSetupError("\(path) is in use by another process") }
            }
            var t = termios()
            guard tcgetattr(fd, &t) == 0 else { throw SerialSetupError("tcgetattr \(path): \(errnoText(errno))") }
            cfmakeraw(&t)
            t.c_cflag |= tcflag_t(CLOCAL | CREAD | CS8)
            t.c_cflag &= ~tcflag_t(HUPCL | CRTSCTS | PARENB | CSTOPB)
            // With O_NONBLOCK an empty read is EAGAIN, so a 0-byte read is a real EOF.
            withUnsafeMutableBytes(of: &t.c_cc) {
                $0[Int(VMIN)] = 1
                $0[Int(VTIME)] = 0
            }
            guard cfsetspeed(&t, speed_t(baudRate)) == 0 else {
                throw SerialSetupError("cfsetspeed \(baudRate): \(errnoText(errno))")
            }
            guard tcsetattr(fd, TCSANOW, &t) == 0 else {
                throw SerialSetupError("tcsetattr \(path): \(errnoText(errno))")
            }
            try writeAllUnlinked(fd: fd, data: Self.wakeSequence)
        } catch {
            close(fd)
            throw error
        }
        return fd
    }

    /// Blocking-with-timeout write for a port that is not published yet.
    private func writeAllUnlinked(fd: Int32, data: Data) throws {
        let deadline = DispatchTime.now().uptimeNanoseconds + Self.writeTimeoutNs
        var offset = 0
        while offset < data.count {
            let n = data.withUnsafeBytes { write(fd, $0.baseAddress! + offset, data.count - offset) }
            if n > 0 {
                offset += n
            } else if n < 0, errno == EAGAIN || errno == EINTR {
                guard DispatchTime.now().uptimeNanoseconds < deadline else {
                    throw SerialSetupError("wake sequence write timed out")
                }
                waitWritable(fd: fd)
            } else {
                throw SerialSetupError("wake sequence write: \(errnoText(errno))")
            }
        }
    }

    /// Closes the current link and emits one `.disconnected`. Caller holds `lock`.
    private func tearDownLocked(reason: String?) {
        guard let l = link else { return }
        // A pending partial debug line is still worth delivering before the state change.
        for frame in framer.flush() { yield(frame) }
        link = nil
        closing = l.closed
        state = .disconnected(reason: reason)
        l.source.cancel()
        continuation.yield(.state(state))
    }

    private func waitForClose() async {
        let group = locked { closing }
        guard let group else { return }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            group.notify(queue: .global()) { c.resume() }
        }
    }

    private func currentGeneration() -> Int? {
        locked { state == .connected ? link?.generation : nil }
    }

    // MARK: Reading (runs on `readQueue`)

    private func readable(fd: Int32, generation: Int) {
        // The fd is still open here: the cancel handler runs on this same serial queue, after us.
        var buffer = [UInt8](repeating: 0, count: 4096)
        let n = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
        let err = errno

        lock.lock()
        defer { lock.unlock() }
        guard link?.generation == generation else { return }
        if n > 0 {
            for frame in framer.push(Data(buffer[0..<n])) { yield(frame) }
        } else if n == 0 {
            tearDownLocked(reason: "serial port closed (end of file)")
        } else if err == EAGAIN || err == EINTR {
            return
        } else {
            tearDownLocked(reason: "serial read failed: \(errnoText(err))")
        }
    }

    private func yield(_ frame: StreamFrame) {
        switch frame {
        case .packet(let data): continuation.yield(.fromRadio(data))
        case .debugText(let line): continuation.yield(.debugText(line))
        }
    }

    // MARK: Writing (runs on `writeQueue`)

    private enum WriteStep {
        case wrote(Int)
        case wouldBlock(Int32)
        case failed(String)
        case gone
    }

    private func writeNow(_ data: Data, generation: Int) throws {
        let deadline = DispatchTime.now().uptimeNanoseconds + Self.writeTimeoutNs
        var offset = 0
        while offset < data.count {
            // The write itself happens under the lock so the fd cannot be closed
            // under it; the port is non-blocking, so this never waits.
            let step: WriteStep = locked {
                guard let l = link, l.generation == generation, state == .connected else { return .gone }
                let n = data.withUnsafeBytes { write(l.fd, $0.baseAddress! + offset, data.count - offset) }
                if n >= 0 { return .wrote(n) }
                let e = errno
                if e == EAGAIN || e == EINTR { return .wouldBlock(l.fd) }
                return .failed(errnoText(e))
            }
            switch step {
            case .wrote(let n):
                offset += n
            case .wouldBlock(let fd):
                guard DispatchTime.now().uptimeNanoseconds < deadline else {
                    throw TransportError.writeFailed("write timed out")
                }
                // The fd may be closed meanwhile; the next lap notices through the generation check.
                waitWritable(fd: fd)
            case .failed(let message):
                throw TransportError.writeFailed(message)
            case .gone:
                throw TransportError.notConnected
            }
        }
    }

    private func waitWritable(fd: Int32) {
        var p = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        _ = poll(&p, 1, 20)
    }

    // MARK: Helpers

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}

private struct SerialSetupError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

private func errnoText(_ e: Int32) -> String {
    "\(String(cString: strerror(e))) (errno \(e))"
}
#endif
