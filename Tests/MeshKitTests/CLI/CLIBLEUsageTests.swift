import Foundation
import XCTest

/// `meshctl` Bluetooth options as a subprocess: parse errors and help only. Every
/// case here exits before Bluetooth is touched; the commands themselves are
/// tested in-process against a fake central (`CLIBLETests`).
final class CLIBLEUsageTests: XCTestCase {
    override func setUpWithError() throws {
        _ = try CLIProcess.requireBinary()
    }

    func testBLEUsageErrorsExitTwo() async throws {
        let cases: [(args: [String], expect: String)] = [
            (["nodes", "--ble", "auto", "--port", "/dev/cu.never-opened"], "not both"),
            (["watch", "--baud", "9600", "--ble", "auto"], "not both"),
            (["send-text", "hi", "--ble=auto", "--port=/dev/cu.never-opened"], "not both"),
            (["nodes", "--ble-timeout", "5"], "--ble-timeout needs --ble"),
            (["nodes", "--ble", "auto", "--ble-timeout", "abc"], "--ble-timeout needs a positive number"),
            (["record", "--out", "/tmp/x", "--ble", "auto", "--ble-timeout", "0"], "--ble-timeout needs a positive number"),
            (["nodes", "--ble", ""], "--ble needs"),
            (["nodes", "--ble"], "flag --ble needs a value"),
            (["ble-scan", "extra"], "unexpected argument 'extra' for ble-scan"),
            (["ble-scan", "--duration", "0"], "--duration needs a positive number"),
            (["ble-scan", "--ble", "auto"], "unknown flag '--ble'"),
            (["ble-scan", "--port", "/dev/cu.never-opened"], "unknown flag '--port'"),
        ]
        for (args, expect) in cases {
            let r = try await cliRun(args)
            XCTAssertEqual(r.status, 2, "\(args): \(r.stderr)")
            XCTAssertTrue(r.stderr.contains(expect), "\(args): expected '\(expect)' in \(r.stderr)")
            XCTAssertTrue(r.stderr.contains("--help"), r.stderr)
            XCTAssertFalse(r.stderr.contains("connecting over Bluetooth"), r.stderr)
            XCTAssertEqual(r.stdout, "")
        }
    }

    func testHelpDescribesBluetooth() async throws {
        let r = try await cliRun(["--help"])
        XCTAssertEqual(r.status, 0)
        for fragment in ["ble-scan", "--ble auto|ID|NAME", "--ble-timeout SECONDS", "--duration SECONDS",
                         "Privacy & Security > Bluetooth", "pairing dialog", "90 with --ble", "Bluetooth LE"] {
            XCTAssertTrue(r.stdout.contains(fragment), "help misses '\(fragment)'")
        }
        let first = r.stdout.split(separator: "\n").first.map(String.init) ?? ""
        XCTAssertTrue(first.contains("USB serial or Bluetooth LE"), first)
    }
}
