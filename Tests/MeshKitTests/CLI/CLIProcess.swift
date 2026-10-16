import Darwin
import Foundation
import XCTest

/// Runs the built `meshctl` binary as a subprocess (an executable target cannot be imported).
/// The binary sits next to the test bundle, in the same build directory.
final class CLIProcess: @unchecked Sendable {
    private let process = Process()
    private let outPipe = Pipe()
    private let errPipe = Pipe()
    private let lock = NSLock()
    private var outBuffer = Data()
    private var errBuffer = Data()
    /// Left by each pipe reader at end of file, so `drain` knows every byte is in the buffers.
    private let readers = DispatchGroup()
    private var started = false

    static func binaryURL() -> URL {
        Bundle(for: CLIProcess.self).bundleURL.deletingLastPathComponent().appendingPathComponent("meshctl")
    }

    /// Skips (loudly) when the binary was not built.
    static func requireBinary() throws -> URL {
        let url = binaryURL()
        try XCTSkipUnless(
            FileManager.default.isExecutableFile(atPath: url.path),
            "meshctl is not built at \(url.path): run `swift build` first")
        return url
    }

    /// `MESHCTL_AUTO_PORTS` is always set (empty by default) so a test can never scan, let
    /// alone open, a real `/dev/cu.*` device, and `MESHCTL_NO_BLUETOOTH` so it can never
    /// create a real Bluetooth central. `stdin` is written and closed (default: /dev/null).
    init(_ arguments: [String], env: [String: String] = [:], stdin: Data? = nil) throws {
        process.executableURL = try Self.requireBinary()
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("MESHCTL_") }
        environment["MESHCTL_AUTO_PORTS"] = ""
        environment["MESHCTL_NO_BLUETOOTH"] = "1"
        for (key, value) in env { environment[key] = value }
        process.environment = environment
        process.standardOutput = outPipe
        process.standardError = errPipe
        let inPipe = stdin.map { _ in Pipe() }
        process.standardInput = inPipe ?? FileHandle.nullDevice
        if let inPipe, let stdin {
            // Written before launch (small inputs fit the pipe buffer): a child that exits
            // without reading can then never SIGPIPE the test process.
            try inPipe.fileHandleForWriting.write(contentsOf: stdin)
            try inPipe.fileHandleForWriting.close()
        }
        try process.run()
        started = true
        read(outPipe.fileHandleForReading, toErr: false)
        read(errPipe.fileHandleForReading, toErr: true)
    }

    /// One blocking reader thread per pipe, to end of file. Not `readabilityHandler`: a handler
    /// that had already taken bytes could append them after `drain` returned, so a test that read
    /// the output right after the exit sometimes saw it empty (seen under load).
    private func read(_ handle: FileHandle, toErr: Bool) {
        readers.enter()
        let readers = self.readers
        Thread.detachNewThread { [weak self] in
            while true {
                let data = handle.availableData
                if data.isEmpty { break }
                self?.append(data, toErr: toErr)
            }
            readers.leave()
        }
    }

    deinit { kill() }

    private func append(_ data: Data, toErr: Bool) {
        guard !data.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        if toErr { errBuffer.append(data) } else { outBuffer.append(data) }
    }

    var stdout: String { lock.lock(); defer { lock.unlock() }; return String(decoding: outBuffer, as: UTF8.self) }
    var stderr: String { lock.lock(); defer { lock.unlock() }; return String(decoding: errBuffer, as: UTF8.self) }
    var stdoutLines: [String] { stdout.split(separator: "\n", omittingEmptySubsequences: true).map(String.init) }

    var isRunning: Bool { process.isRunning }

    /// Polls until `stdout` contains `text`; false on timeout or when the process ended without it.
    func waitForOutput(_ text: String, timeout: TimeInterval = 15) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if stdout.contains(text) { return true }
            if !process.isRunning {
                drain()
                return stdout.contains(text)
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return stdout.contains(text)
    }

    /// Waits for exit and returns the status; kills the process after `timeout` (and returns -9).
    @discardableResult
    func waitForExit(timeout: TimeInterval = 20) async -> Int32 {
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning {
            if Date() >= deadline {
                kill()
                return -9
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        drain()
        return process.terminationStatus
    }

    func interrupt() { if process.isRunning { Darwin.kill(process.processIdentifier, SIGINT) } }
    func terminate() { if process.isRunning { Darwin.kill(process.processIdentifier, SIGTERM) } }

    func kill() {
        guard started else { return }
        if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) }
        // Not `waitUntilExit()`: it needs a run loop and can hang forever on a pool thread.
        let deadline = Date().addingTimeInterval(5)
        while process.isRunning, Date() < deadline { usleep(2_000) }
        drain()
    }

    /// Waits until both readers reached end of file (the exited child closed its ends); bounded so a
    /// pipe held open by something else cannot hang the test.
    private func drain() {
        if readers.wait(timeout: .now() + 10) == .timedOut {
            XCTFail("meshctl output pipes still open 10 s after exit: the output read so far may be partial")
        }
    }
}

struct CLIRunResult {
    var status: Int32
    var stdout: String
    var stderr: String
}

/// Runs to completion (at most `timeout`).
func cliRun(
    _ arguments: [String], env: [String: String] = [:], stdin: Data? = nil, timeout: TimeInterval = 20
) async throws -> CLIRunResult {
    let process = try CLIProcess(arguments, env: env, stdin: stdin)
    let status = await process.waitForExit(timeout: timeout)
    return CLIRunResult(status: status, stdout: process.stdout, stderr: process.stderr)
}
