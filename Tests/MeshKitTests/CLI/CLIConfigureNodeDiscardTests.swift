import Foundation
import MeshProto
import XCTest

@testable import MeshKit
@testable import meshctl

/// What `meshctl configure-node` says when a write inside the transaction fails, for each
/// state of the discard reboot (spec 13.4). In-process on a `MockTransport` with a
/// `ManualClock`: the discard waits up to 90 s, and a pty cannot drop and restore the
/// link, so the subprocess tests in `CLIConfigureNodeTests` cannot reach these paths
/// without a real 90 s wait. Never a real port or node.
final class CLIConfigureNodeDiscardTests: XCTestCase {
    private let crewKey = try! CrewKey(bytes: Data((0..<32).map { UInt8($0 &* 5 &+ 2) }))
    private let pin = 100_000 + 55_555
    private var directories: [URL] = []

    override func tearDown() async throws {
        for dir in directories { try? FileManager.default.removeItem(at: dir) }
        directories = []
    }

    private final class Output: CLIOutput, @unchecked Sendable {
        private let lock = NSLock()
        private var outLines: [String] = []
        private var errLines: [String] = []
        func out(_ line: String) { lock.withLock { outLines.append(line) } }
        func err(_ line: String) { lock.withLock { errLines.append(line) } }
        var stdout: String { lock.withLock { outLines.joined(separator: "\n") } }
        var stderr: String { lock.withLock { errLines.joined(separator: "\n") } }
    }

    private func file(_ name: String, _ contents: String) throws -> String {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("meshctl-discard-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        directories.append(dir)
        let url = dir.appendingPathComponent(name)
        try contents.write(to: url, atomically: true, encoding: .utf8)
        return url.path
    }

    /// Runs `configure-node` against a fake node whose begin_edit_settings write is
    /// refused and whose discard reboot is scripted; returns the exit status and output.
    private func run(
        restartsAfterMs: Int64? = 2000, reboots: [MockAdminFaults.RebootAction] = [],
        then rest: MockAdminFaults.RebootAction? = nil, interruptAfterFirstReboot: Bool = false
    ) async throws -> (status: Int32, stdout: String, stderr: String, faults: MockAdminFaults, node: MockNode) {
        let clock = ManualClock()
        let transport = MockTransport()
        let node = MockNode()
        node.emulatesAdmin = true
        node.adminReboot = .dropLink
        node.adminRebootDelayMs = restartsAfterMs ?? 0
        node.deferReplies = { [weak transport] delayMs, replies in
            let due = clock.nowMs() + delayMs
            Task {
                let wait = due - clock.nowMs()
                if wait > 0 {
                    do { try await clock.sleep(forMs: wait) } catch { return }
                }
                transport?.emit(replies)
            }
        }
        // set_channel 0, begin (refused).
        let faults = MockAdminFaults(node: node, failAt: 1, fault: .reject(3))
        faults.scriptReboots(reboots, then: rest)
        faults.install(on: transport, clock: clock)

        let output = Output()
        let stop = CLIStopSignal()
        let main = CLIMain(
            out: output, clock: clock, stop: stop,
            environment: ["MESHCTL_AUTO_PORTS": "", "MESHCTL_NO_BLUETOOTH": "1"],
            scanPorts: { [] },
            makeTransport: { _, _ in transport },
            makeCentral: { FakeBLECentral() },
            makeBLETransport: { _, _ in transport })
        let crew = try file("crew.txt", try CrewInvite(crewKey: crewKey, crewName: "Cfg Crew").encoded())
        let pinFile = try file("pin", "\(pin)")
        let done = NodeConfigDoneFlag()
        let task = Task {
            let status = await main.run(["configure-node", "--port", "/dev/fake", "--crew-file", crew, "--ble-pin-file", pinFile])
            done.value = true
            return status
        }
        var steps = 0
        while !done.value, steps < 3000 {
            if interruptAfterFirstReboot, !faults.reboots.isEmpty { stop.trigger() }
            await clock.advance(byMs: 250)
            try? await Task.sleep(nanoseconds: 1_000_000)
            steps += 1
        }
        let status = await task.value
        return (status, output.stdout, output.stderr, faults, node)
    }

    func testConfirmedRebootSaysTheNodeRebootedAndDroppedTheSettings() async throws {
        let r = try await run()
        XCTAssertEqual(r.status, 1, r.stderr)
        XCTAssertTrue(r.stderr.contains("begin_edit_settings failed inside the configuration transaction"), r.stderr)
        XCTAssertTrue(r.stderr.contains("nothing was committed"), r.stderr)
        XCTAssertTrue(r.stderr.contains("The node rebooted and dropped the half-written settings"), r.stderr)
        XCTAssertFalse(r.stderr.contains("may still hold the open transaction"), r.stderr)
        XCTAssertEqual(nodeConfigAdminNames(r.faults.sent).last, "reboot 2")
        XCTAssertEqual(r.faults.reboots.count, 1)
        XCTAssertFalse(r.node.firmware.inTransaction)
        XCTAssertFalse(r.node.adminReceived.contains { $0.commitEditSettings })
        XCTAssertEqual(r.node.firmware, r.faults.firmwareBeforeBegin)
        XCTAssertFalse(r.stderr.contains(String(pin)) || r.stdout.contains(String(pin)))
    }

    /// Delivered (res 0) but the node was not seen to restart: it may still hold the transaction.
    func testDeliveredButNoRestartSeenTellsThePowerCycle() async throws {
        let r = try await run(restartsAfterMs: nil, then: .answer(restartAfterMs: nil))
        XCTAssertEqual(r.status, 1, r.stderr)
        XCTAssertTrue(r.stderr.contains("begin_edit_settings failed inside the configuration transaction"), r.stderr)
        XCTAssertTrue(r.stderr.contains("the node may still hold the open transaction until it restarts"), r.stderr)
        XCTAssertTrue(r.stderr.contains("power cycle"), r.stderr)
        XCTAssertTrue(r.stderr.contains("reached the node but it was not seen to restart"), r.stderr)
        XCTAssertFalse(r.stderr.contains("The node rebooted"), r.stderr)
        XCTAssertEqual(r.stderr.components(separatedBy: "may still hold the open transaction").count - 1, 1, r.stderr)
        XCTAssertFalse(r.stderr.contains("did not restart"), r.stderr)
        XCTAssertGreaterThan(r.faults.reboots.count, 1, "written again while the link stayed up")
    }

    /// Refused every time: never delivered.
    func testNeverDeliveredTellsThePowerCycle() async throws {
        let r = try await run(restartsAfterMs: nil, then: .refuse(5))
        XCTAssertEqual(r.status, 1, r.stderr)
        XCTAssertTrue(r.stderr.contains("the node may still hold the open transaction until it restarts"), r.stderr)
        XCTAssertTrue(r.stderr.contains("power cycle"), r.stderr)
        XCTAssertTrue(r.stderr.contains("never reached the node"), r.stderr)
        XCTAssertFalse(r.stderr.contains("The node rebooted"), r.stderr)
        XCTAssertFalse(r.stderr.contains("reached the node but"), r.stderr)
        XCTAssertEqual(r.stderr.components(separatedBy: "may still hold the open transaction").count - 1, 1, r.stderr)
    }

    /// Ctrl-C during the discard: the user hears about the node that may still hold the open
    /// transaction (power cycle), not "run --check-only" (which would show unsaved values).
    func testInterruptDuringTheDiscardTellsThePowerCycle() async throws {
        let r = try await run(restartsAfterMs: nil, then: .answer(restartAfterMs: nil), interruptAfterFirstReboot: true)
        XCTAssertEqual(r.status, 1, r.stderr)
        XCTAssertTrue(r.stderr.contains("interrupted"), r.stderr)
        XCTAssertTrue(r.stderr.contains("the node may still hold the open transaction until it restarts"), r.stderr)
        XCTAssertTrue(r.stderr.contains("power cycle"), r.stderr)
        XCTAssertFalse(r.stderr.contains("run --check-only to see the node's state"), r.stderr)
        XCTAssertEqual(r.faults.reboots.count, 1, "written again after the interrupt")
    }
}
