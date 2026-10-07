import Foundation
import XCTest

@testable import MeshKit
@testable import meshctl

/// `meshctl nodes` over Bluetooth reports the write limits the link negotiated, so the
/// first live session records what macOS really gives a node. Everything runs in
/// process: a real `BLETransport` over the fake peripheral, `MockNode` as the firmware.
final class CLIBLELimitsTests: XCTestCase {
    private static let target = "0B1E0000-0000-4000-8000-00000000BEEF"

    func testNodesOverBluetoothPrintsTheNegotiatedLimits() async throws {
        let h = LimitsHarness(withResponse: 244, withoutResponse: 182)
        let r = await h.run(["nodes", "--ble", Self.target, "--ble-timeout", "5"])
        XCTAssertEqual(r.status, 0, r.stderr)
        XCTAssertEqual(
            r.out.filter { $0.hasPrefix("bluetooth:") },
            ["bluetooth: max write with response 244 bytes, without response 182 bytes (ATT MTU 185)"], r.stdout)
        // Right after the my-node line.
        let myNode = try XCTUnwrap(r.out.firstIndex { $0.hasPrefix("my node:") })
        XCTAssertTrue(r.out[myNode + 1].hasPrefix("bluetooth:"), r.stdout)
    }

    func testNodesJSONOverBluetoothHasTheLimitsObject() async throws {
        let h = LimitsHarness(withResponse: 244, withoutResponse: 182)
        let r = await h.run(["nodes", "--json", "--ble", Self.target, "--ble-timeout", "5"])
        XCTAssertEqual(r.status, 0, r.stderr)
        XCTAssertEqual(r.out.count, 1, r.stdout)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(r.out[0].utf8)) as? [String: Any])
        let limits = try XCTUnwrap(object["bluetooth"] as? [String: Any], r.stdout)
        XCTAssertEqual(limits["maxWriteWithResponse"] as? Int, 244)
        XCTAssertEqual(limits["maxWriteWithoutResponse"] as? Int, 182)
        XCTAssertEqual(limits["attMTU"] as? Int, 185)
        XCTAssertEqual(Set(limits.keys), ["maxWriteWithResponse", "maxWriteWithoutResponse", "attMTU"])
        XCTAssertNotNil(object["myNode"])
        XCTAssertNotNil(object["nodes"])
    }

    func testNodesOverSerialHasNoBluetoothLineOrKey() async throws {
        let h = LimitsHarness(withResponse: 244, withoutResponse: 182)
        let text = await h.run(["nodes", "--port", "/dev/cu.fake-meshctl"])
        XCTAssertEqual(text.status, 0, text.stderr)
        XCTAssertFalse(text.stdout.contains("bluetooth"), text.stdout)
        XCTAssertTrue(text.out.contains { $0.hasPrefix("my node:") }, text.stdout)

        let json = await h.run(["nodes", "--json", "--port", "/dev/cu.fake-meshctl"])
        XCTAssertEqual(json.status, 0, json.stderr)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.out[0].utf8)) as? [String: Any])
        XCTAssertNil(object["bluetooth"])
        XCTAssertNotNil(object["myNode"])
    }
}

// MARK: - Harness

private final class LimitsOutput: CLIOutput, @unchecked Sendable {
    private let lock = NSLock()
    private var outLines: [String] = []
    private var errLines: [String] = []

    func out(_ line: String) { lock.withLock { outLines.append(line) } }
    func err(_ line: String) { lock.withLock { errLines.append(line) } }
    var stdout: [String] { lock.withLock { outLines } }
    var stderr: [String] { lock.withLock { errLines } }
    func reset() { lock.withLock { outLines = []; errLines = [] } }
}

private struct LimitsRun {
    var status: Int32
    var out: [String]
    var err: [String]
    var stdout: String { out.joined(separator: "\n") }
    var stderr: String { err.joined(separator: "\n") }
}

/// A `BLETransport` over a fake peripheral with chosen write limits and a `MockNode`
/// behind it for Bluetooth; a `MockTransport` with the same node for serial.
private final class LimitsHarness: @unchecked Sendable {
    private let central: FakeBLECentral
    private let meshNode: FakeMeshtasticNode
    private let output = LimitsOutput()

    init(withResponse: Int, withoutResponse: Int) {
        var setup = FakeBLEPeripheral.Setup()
        setup.maxWriteWithResponse = withResponse
        setup.maxWriteWithoutResponse = withoutResponse
        central = FakeBLECentral(setup: setup)
        meshNode = FakeMeshtasticNode(node: MockNode(), central: central)
    }

    func run(_ args: [String]) async -> LimitsRun {
        output.reset()
        let central = self.central
        let main = CLIMain(
            out: output, clock: SystemClock(), stop: CLIStopSignal(), environment: [:],
            scanPorts: { [] },
            makeTransport: { _, _ in
                let transport = MockTransport()
                MockNode().install(on: transport)
                return transport
            },
            makeCentral: { central },
            makeBLETransport: { central, peripheral in BLETransport(central: central, peripheralID: peripheral) })
        let status = await main.run(args)
        return LimitsRun(status: status, out: output.stdout, err: output.stderr)
    }
}
