import Foundation
import XCTest

@testable import MeshKit
@testable import meshctl

/// `meshctl` Bluetooth paths run in-process against a fake central: no test here
/// creates a `CoreBluetoothCentral` or touches the radio. Node traffic goes to a
/// `MockTransport` with a `MockNode`, so the commands run to the end.
final class CLIBLETests: XCTestCase {
    // MARK: Target resolution: auto

    func testAutoWithOneNodeConnectsToIt() async throws {
        let h = Harness(advertisements: [ad(1, "Meshtastic_1a2b", -70), ad(1, "Meshtastic_1a2b", -55)])
        let r = await h.run(["nodes", "--ble", "auto", "--ble-timeout", "0.2", "--json"])
        XCTAssertEqual(r.status, 0, r.stderr)
        XCTAssertEqual(h.bleTargets, [pid(1)])
        XCTAssertTrue(r.stderr.contains("connecting over Bluetooth to Meshtastic_1a2b (\(pid(1)))"), r.stderr)
        XCTAssertTrue(r.stderr.contains("pairing code") && r.stderr.contains("docs/hardware.md"), r.stderr)
        XCTAssertTrue(r.stdout.contains("\"myNode\""), r.stdout)
        XCTAssertEqual(h.central.scanServices, [[MeshtasticBLE.service]], "the scan is filtered on the Meshtastic service")
        XCTAssertEqual(h.centralsMade, 1)
    }

    func testAutoWithNoNodeFailsWithAdvice() async throws {
        let h = Harness()
        let r = await h.run(["nodes", "--ble", "auto", "--ble-timeout", "0.2"])
        XCTAssertEqual(r.status, 1)
        XCTAssertTrue(r.stderr.contains("no Meshtastic node found over Bluetooth within 0.2s"), r.stderr)
        XCTAssertTrue(r.stderr.contains("--ble <id|name>"), r.stderr)
        XCTAssertTrue(h.bleTargets.isEmpty)
        XCTAssertEqual(r.stdout, "")
    }

    func testAutoWithTwoNodesListsThemInsteadOfGuessing() async throws {
        let h = Harness(advertisements: [ad(1, "Meshtastic_aaaa", -80), ad(2, "Meshtastic_bbbb", -60)])
        let r = await h.run(["watch", "--ble", "auto", "--ble-timeout", "0.2"])
        XCTAssertEqual(r.status, 1)
        XCTAssertTrue(r.stderr.contains("several Meshtastic nodes found"), r.stderr)
        XCTAssertTrue(r.stderr.contains("--ble <id>"), r.stderr)
        for id in [pid(1), pid(2)] { XCTAssertTrue(r.stderr.contains(id.description), r.stderr) }
        // Strongest first.
        let b = try XCTUnwrap(r.stderr.range(of: "Meshtastic_bbbb"))
        let a = try XCTUnwrap(r.stderr.range(of: "Meshtastic_aaaa"))
        XCTAssertLessThan(b.lowerBound, a.lowerBound)
        XCTAssertTrue(h.bleTargets.isEmpty)
    }

    /// A connected node does not advertise: auto must still count it.
    func testAutoCountsAnAlreadyConnectedNode() async throws {
        let only = Harness(connected: [looked(3, "Meshtastic_cccc")])
        let r = await only.run(["nodes", "--ble", "auto", "--ble-timeout", "0.2"])
        XCTAssertEqual(r.status, 0, r.stderr)
        XCTAssertEqual(only.bleTargets, [pid(3)])
        XCTAssertEqual(only.central.connectedServices, [[MeshtasticBLE.service]])

        let two = Harness(connected: [looked(3, "Meshtastic_cccc")], advertisements: [ad(1, "Meshtastic_aaaa", -60)])
        let r2 = await two.run(["nodes", "--ble", "auto", "--ble-timeout", "0.2"])
        XCTAssertEqual(r2.status, 1)
        XCTAssertTrue(r2.stderr.contains("several") && r2.stderr.contains("connected"), r2.stderr)
        XCTAssertTrue(two.bleTargets.isEmpty)
    }

    // MARK: Target resolution: name

    func testNameMatchesExactlyInAnyCase() async throws {
        let h = Harness(advertisements: [ad(1, "Meshtastic_1a2b_x", -50), ad(2, "Meshtastic_1A2B", -70)])
        let r = await h.run(["nodes", "--ble", "meshtastic_1a2b", "--ble-timeout", "5"])
        XCTAssertEqual(r.status, 0, r.stderr)
        XCTAssertEqual(h.bleTargets, [pid(2)], "exact name, not a prefix match")
        XCTAssertTrue(r.stderr.contains("Meshtastic_1A2B (\(pid(2)))"), r.stderr)
    }

    func testUnknownNameListsWhatWasHeard() async throws {
        let h = Harness(advertisements: [ad(1, "Meshtastic_1a2b", -50)])
        let r = await h.run(["nodes", "--ble", "Meshtastic_1a", "--ble-timeout", "0.2"])
        XCTAssertEqual(r.status, 1)
        XCTAssertTrue(r.stderr.contains("no Meshtastic node named 'Meshtastic_1a' found within 0.2s"), r.stderr)
        XCTAssertTrue(r.stderr.contains("heard instead") && r.stderr.contains("Meshtastic_1a2b"), r.stderr)
        XCTAssertTrue(h.bleTargets.isEmpty)
    }

    func testAmbiguousNameListsTheCandidates() async throws {
        let h = Harness(connected: [looked(1, "Base"), looked(2, "base")])
        let r = await h.run(["nodes", "--ble", "BASE", "--ble-timeout", "0.2"])
        XCTAssertEqual(r.status, 1)
        XCTAssertTrue(r.stderr.contains("several Meshtastic nodes are named 'BASE'"), r.stderr)
        for id in [pid(1), pid(2)] { XCTAssertTrue(r.stderr.contains(id.description), r.stderr) }
        XCTAssertTrue(h.bleTargets.isEmpty)
        XCTAssertEqual(h.central.scanServices.count, 0, "decided from the connected list, no scan")
    }

    func testAConnectedNameMatchNeedsNoScan() async throws {
        let h = Harness(connected: [looked(4, "Meshtastic_dddd")])
        let r = await h.run(["send-text", "hi", "--ble", "MESHTASTIC_DDDD"])
        XCTAssertEqual(r.status, 0, r.stderr)
        XCTAssertEqual(h.bleTargets, [pid(4)])
        XCTAssertEqual(h.central.scanServices.count, 0)
        XCTAssertTrue(r.stdout.contains("handedToNode"), r.stdout)
    }

    // MARK: Target resolution: id

    func testIdComesFromConnectedThenKnownThenScan() async throws {
        let connected = Harness(connected: [looked(1, "Meshtastic_aaaa")], known: [looked(1, "cached")])
        let r1 = await connected.run(["nodes", "--ble", pid(1).description.lowercased()])
        XCTAssertEqual(r1.status, 0, r1.stderr)
        XCTAssertEqual(connected.bleTargets, [pid(1)])
        XCTAssertTrue(connected.central.knownLookups.isEmpty)
        XCTAssertEqual(connected.central.scanServices.count, 0)

        let known = Harness(known: [looked(2, "Meshtastic_bbbb")])
        let r2 = await known.run(["nodes", "--ble", pid(2).description])
        XCTAssertEqual(r2.status, 0, r2.stderr)
        XCTAssertEqual(known.bleTargets, [pid(2)])
        XCTAssertEqual(known.central.knownLookups, [[pid(2)]])
        XCTAssertEqual(known.central.scanServices.count, 0, "a known id is connected without a scan")

        let heard = Harness(advertisements: [ad(1, "Meshtastic_aaaa", -40), ad(3, "Meshtastic_cccc", -60)])
        let r3 = await heard.run(["nodes", "--ble", pid(3).description, "--ble-timeout", "5"])
        XCTAssertEqual(r3.status, 0, r3.stderr)
        XCTAssertEqual(heard.bleTargets, [pid(3)])
        XCTAssertEqual(heard.central.scanServices.count, 1)
    }

    func testUnknownIdPointsAtBleScan() async throws {
        let h = Harness(advertisements: [ad(1, "Meshtastic_aaaa", -40)])
        let r = await h.run(["nodes", "--ble", pid(9).description, "--ble-timeout", "0.2"])
        XCTAssertEqual(r.status, 1)
        XCTAssertTrue(r.stderr.contains("no Meshtastic node with id \(pid(9)) found within 0.2s"), r.stderr)
        XCTAssertTrue(r.stderr.contains("meshctl ble-scan"), r.stderr)
        XCTAssertTrue(h.bleTargets.isEmpty)
    }

    /// The scan window runs on the injected clock: nothing gives up before it closes.
    func testScanWindowIsTheBleTimeout() async throws {
        let clock = ManualClock()
        let h = Harness(advertisements: [ad(1, "Meshtastic_aaaa", -40)])
        let main = h.main(clock: clock)
        let task = Task { await main.run(["nodes", "--ble", "Meshtastic_zzzz", "--ble-timeout", "10"]) }
        let scanning = await eventually { h.central.scanServices.count == 1 }
        XCTAssertTrue(scanning)
        let parked = await clock.waitForSleepers(1)
        XCTAssertTrue(parked)
        await clock.advance(byMs: 9_999)
        XCTAssertEqual(clock.sleeperCount, 1, "still scanning just before the window closes")
        await clock.advance(byMs: 1)
        let status = await task.value
        XCTAssertEqual(status, 1)
        XCTAssertTrue(h.stderr.contains("no Meshtastic node named 'Meshtastic_zzzz' found within 10s"), h.stderr)
        XCTAssertTrue(h.central.scanEnded, "the scan is stopped once the window closes")
    }

    func testInterruptStopsTheSearch() async throws {
        let h = Harness()
        let stop = CLIStopSignal()
        let main = h.main(stop: stop)
        let task = Task { await main.run(["nodes", "--ble", "auto", "--ble-timeout", "60"]) }
        let scanning = await eventually { h.central.scanServices.count == 1 }
        XCTAssertTrue(scanning)
        stop.trigger()
        let status = await task.value
        XCTAssertEqual(status, 1)
        XCTAssertTrue(h.stderr.contains("interrupted while looking for the node"), h.stderr)
    }

    // MARK: ble-scan

    func testBLEScanListsConnectedAndHeardNodesOncePerId() async throws {
        let h = Harness(
            connected: [looked(3, "Meshtastic_cccc")],
            advertisements: [
                ad(1, "Meshtastic_aaaa", -80), ad(2, nil, -90), ad(1, "Meshtastic_aaaa", -50), ad(1, nil, -75),
            ])
        let r = await h.run(["ble-scan", "--duration", "0.2"])
        XCTAssertEqual(r.status, 0, r.stderr)
        XCTAssertEqual(r.out.count, 3, r.stdout)
        XCTAssertTrue(r.out[0].hasPrefix(pid(3).description) && r.out[0].contains("Meshtastic_cccc"), r.out[0])
        XCTAssertTrue(r.out[0].hasSuffix("connected"), r.out[0])
        XCTAssertTrue(r.out[1].hasPrefix(pid(1).description) && r.out[1].contains("Meshtastic_aaaa"), r.out[1])
        XCTAssertTrue(r.out[1].contains("-50 dBm"), "the strongest RSSI: \(r.out[1])")
        XCTAssertFalse(r.out[1].contains("connected"), r.out[1])
        XCTAssertTrue(r.out[2].hasPrefix(pid(2).description) && r.out[2].contains("-90 dBm"), r.out[2])
        XCTAssertTrue(r.stderr.contains("scanning"), r.stderr)
        XCTAssertTrue(h.bleTargets.isEmpty, "ble-scan never connects")
        XCTAssertEqual(h.centralsMade, 1)
    }

    func testBLEScanJSON() async throws {
        let h = Harness(
            connected: [looked(3, "Meshtastic_cccc")],
            advertisements: [ad(1, "Meshtastic_aaaa", -80), ad(1, "Meshtastic_aaaa", -60)])
        let r = await h.run(["ble-scan", "--duration", "0.2", "--json"])
        XCTAssertEqual(r.status, 0, r.stderr)
        let objects = try r.out.map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any], $0)
        }
        XCTAssertEqual(objects.count, 2)
        XCTAssertEqual(objects[0]["id"] as? String, pid(3).description)
        XCTAssertEqual(objects[0]["connected"] as? Bool, true)
        XCTAssertNil(objects[0]["rssi"])
        XCTAssertEqual(objects[1]["id"] as? String, pid(1).description)
        XCTAssertEqual(objects[1]["name"] as? String, "Meshtastic_aaaa")
        XCTAssertEqual(objects[1]["rssi"] as? Int, -60)
        XCTAssertEqual(objects[1]["connected"] as? Bool, false)
    }

    func testBLEScanWithNothingFoundExitsZero() async throws {
        let h = Harness()
        let r = await h.run(["ble-scan", "--duration", "0.2"])
        XCTAssertEqual(r.status, 0)
        XCTAssertEqual(r.stdout, "")
        XCTAssertTrue(r.stderr.contains("no Meshtastic node found"), r.stderr)
    }

    // MARK: Bluetooth state

    func testUnauthorizedExplainsWhereToAllowBluetooth() async throws {
        for args in [["ble-scan"], ["nodes", "--ble", "auto"], ["record", "--out", NSTemporaryDirectory() + "meshctl-unused", "--ble", "auto"]] {
            let h = Harness(state: .unauthorized)
            let r = await h.run(args)
            XCTAssertEqual(r.status, 1, "\(args)")
            XCTAssertTrue(r.stderr.contains("Bluetooth access is not allowed"), r.stderr)
            XCTAssertTrue(r.stderr.contains("System Settings > Privacy & Security > Bluetooth"), r.stderr)
            XCTAssertTrue(r.stderr.contains("Terminal, iTerm, Cursor"), r.stderr)
            XCTAssertEqual(h.central.scanServices.count, 0)
            XCTAssertTrue(h.bleTargets.isEmpty)
            XCTAssertEqual(r.stdout, "")
        }
    }

    func testUnsupportedSaysNoBluetoothLE() async throws {
        let h = Harness(state: .unsupported)
        let r = await h.run(["nodes", "--ble", "auto"])
        XCTAssertEqual(r.status, 1)
        XCTAssertTrue(r.stderr.contains("no Bluetooth LE"), r.stderr)
    }

    /// A radio that is off may still come on, so it is reported after the ready wait.
    func testPoweredOffAsksToTurnBluetoothOn() async throws {
        let clock = ManualClock()
        let h = Harness(state: .poweredOff)
        let main = h.main(clock: clock)
        let task = Task { await main.run(["ble-scan"]) }
        let parked = await clock.waitForSleepers(1)
        XCTAssertTrue(parked)
        await clock.advance(byMs: CLITime.ms(CLIBLE.readyTimeoutSeconds))
        let status = await task.value
        XCTAssertEqual(status, 1)
        XCTAssertTrue(h.stderr.contains("Bluetooth is off. Turn it on"), h.stderr)
        XCTAssertEqual(h.central.scanServices.count, 0)
    }

    func testScanFailureIsReported() async throws {
        let h = Harness(scanError: BLEError.unavailable(.poweredOff))
        let r = await h.run(["nodes", "--ble", "auto", "--ble-timeout", "5"])
        XCTAssertEqual(r.status, 1)
        XCTAssertTrue(r.stderr.contains("Bluetooth is off"), r.stderr)
        let scan = await Harness(scanError: BLEError.unavailable(.unauthorized)).run(["ble-scan", "--duration", "5"])
        XCTAssertEqual(scan.status, 1)
        XCTAssertTrue(scan.stderr.contains("Privacy & Security"), scan.stderr)
    }

    // MARK: Commands over BLE

    func testWatchAndRecordRunOverBLE() async throws {
        let h = Harness(advertisements: [ad(1, "Meshtastic_aaaa", -40)])
        let watch = await h.run(["watch", "--ble", "Meshtastic_aaaa", "--duration", "1"])
        XCTAssertEqual(watch.status, 0, watch.stderr)
        XCTAssertTrue(watch.stdout.contains("state ready (!11110001)"), watch.stdout)

        let out = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("meshctl-ble-record-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: out) }
        let h2 = Harness(advertisements: [ad(1, "Meshtastic_aaaa", -40)])
        let record = await h2.run(["record", "--out", out.path, "--ble", pid(1).description, "--duration", "1"])
        XCTAssertEqual(record.status, 0, record.stderr)
        XCTAssertFalse(try RecordingTransport.readCapture(directory: out).isEmpty)
    }

    func testBLEHandshakeDeadlinesLeaveRoomForThePairingDialog() throws {
        func parse(_ args: [String]) throws -> CLICommand {
            var warnings: [String] = []
            return try CLIArguments.parse(args, warnings: &warnings).get()
        }
        guard case .nodes(let serial) = try parse(["nodes"]),
              case .nodes(let ble) = try parse(["nodes", "--ble", "auto"]),
              case .nodes(let explicit) = try parse(["nodes", "--ble", "auto", "--timeout", "5"]),
              case .sendText(let text) = try parse(["send-text", "hi", "--ble=Meshtastic_aaaa", "--ble-timeout=3"]),
              case .watch(let watch) = try parse(["watch", "--ble", "auto"]),
              case .watch(let serialWatch) = try parse(["watch"])
        else { return XCTFail("unexpected commands") }
        XCTAssertEqual(serial.timeoutSeconds, 30)
        XCTAssertNil(serial.connection.ble)
        XCTAssertEqual(ble.timeoutSeconds, 90)
        XCTAssertEqual(ble.connection.ble, "auto")
        XCTAssertEqual(ble.connection.bleScanSeconds, 10)
        XCTAssertEqual(explicit.timeoutSeconds, 5)
        XCTAssertEqual(text.timeoutSeconds, 90)
        XCTAssertEqual(text.connection.ble, "Meshtastic_aaaa")
        XCTAssertEqual(text.connection.bleScanSeconds, 3)
        XCTAssertEqual(watch.connection.sessionHandshakeTimeoutMs, 90_000)
        XCTAssertEqual(serialWatch.connection.sessionHandshakeTimeoutMs, SessionConfig.defaultHandshakeTimeoutMs)
    }

    // MARK: Untrusted names, shared links

    /// Any nearby device can advertise the Meshtastic service with any name.
    func testHostileAdvertisedNamesNeverReachTheTerminalRaw() async throws {
        let hostile = "x\u{1B}]0;pwn\u{07}\nerror: fake\u{9B}2J"
        func assertClean(_ text: String, file: StaticString = #filePath, line: UInt = #line) {
            for bad in ["\u{1B}", "\u{07}", "\u{9B}", "\nerror: fake"] {
                XCTAssertFalse(text.contains(bad), "raw \(bad.debugDescription) in \(text.debugDescription)", file: file, line: line)
            }
        }
        let scan = Harness(advertisements: [ad(1, hostile, -50)])
        let r1 = await scan.run(["ble-scan", "--duration", "0.2"])
        XCTAssertEqual(r1.status, 0, r1.stderr)
        XCTAssertEqual(r1.out.count, 1, r1.stdout.debugDescription)
        assertClean(r1.stdout)

        let byName = Harness(advertisements: [ad(1, hostile, -50)])
        let r2 = await byName.run(["nodes", "--ble", hostile, "--ble-timeout", "5"])
        XCTAssertEqual(r2.status, 0, r2.stderr)
        XCTAssertEqual(byName.bleTargets, [pid(1)], "matching still uses the raw name")
        XCTAssertTrue(r2.stderr.contains("connecting over Bluetooth to"), r2.stderr)
        assertClean(r2.stderr)

        let heardInstead = Harness(advertisements: [ad(1, hostile, -50)])
        let r3 = await heardInstead.run(["nodes", "--ble", "Meshtastic_zzzz", "--ble-timeout", "0.2"])
        XCTAssertEqual(r3.status, 1)
        XCTAssertTrue(r3.stderr.contains("heard instead"), r3.stderr)
        assertClean(r3.stderr)

        let several = Harness(advertisements: [ad(1, hostile, -50), ad(2, "Meshtastic_bbbb", -60)])
        let r4 = await several.run(["nodes", "--ble", "auto", "--ble-timeout", "0.2"])
        XCTAssertEqual(r4.status, 1)
        assertClean(r4.stderr)
    }

    func testAnAlreadyConnectedNodeWarnsAboutTheSharedQueue() async throws {
        let shared = Harness(connected: [looked(3, "Meshtastic_cccc")])
        let r = await shared.run(["nodes", "--ble", "auto", "--ble-timeout", "0.2"])
        XCTAssertEqual(r.status, 0, r.stderr)
        XCTAssertTrue(r.stderr.contains("already connected to this Mac"), r.stderr)
        XCTAssertTrue(r.stderr.contains("Meshtastic_cccc"), r.stderr)

        let advertising = Harness(advertisements: [ad(1, "Meshtastic_aaaa", -50)])
        let r2 = await advertising.run(["nodes", "--ble", "auto", "--ble-timeout", "0.2"])
        XCTAssertEqual(r2.status, 0, r2.stderr)
        XCTAssertFalse(r2.stderr.contains("already connected"), r2.stderr)
    }

    func testDisabledBluetoothFailsBeforeACentralExists() async throws {
        let h = Harness(advertisements: [ad(1, "Meshtastic_aaaa", -50)])
        for args in [["ble-scan", "--duration", "0.2"], ["nodes", "--ble", "auto"], ["send-text", "hi", "--ble", "x"]] {
            let r = await h.run(args, environment: [CLIBLE.disabledVariable: "1"])
            XCTAssertEqual(r.status, 1, "\(args)")
            XCTAssertTrue(r.stderr.contains(CLIBLE.disabledVariable), r.stderr)
        }
        XCTAssertEqual(h.centralsMade, 0)
        let serial = await h.run(["nodes", "--port", "/dev/cu.fake-meshctl"], environment: [CLIBLE.disabledVariable: "1"])
        XCTAssertEqual(serial.status, 0, serial.stderr)
    }

    // MARK: Serial never touches Bluetooth

    func testSerialAndOfflineCommandsNeverCreateACentral() async throws {
        let h = Harness()
        let cases: [(args: [String], status: Int32)] = [
            (["nodes", "--port", "/dev/cu.fake-meshctl"], 0),
            (["send-text", "hi", "--port", "/dev/cu.fake-meshctl"], 0),
            (["ports"], 0),
            (["--help"], 0),
            (["--version"], 0),
            (["nodes"], 1),  // no serial port found
            (["nodes", "--ble", "auto", "--port", "/dev/cu.fake-meshctl"], 2),
            (["send-text", "", "--ble", "auto"], 2),  // never sendable: refused before any link
            (["record", "--out", "Tests/Fixtures/real/x", "--ble", "auto"], 2),
            (["ble-scan", "extra"], 2),
        ]
        for (args, status) in cases {
            let r = await h.run(args)
            XCTAssertEqual(r.status, status, "\(args): \(r.stderr)")
        }
        XCTAssertEqual(h.centralsMade, 0)
        XCTAssertTrue(h.bleTargets.isEmpty)
        XCTAssertEqual(h.serialPaths, ["/dev/cu.fake-meshctl", "/dev/cu.fake-meshctl"])
    }
}

// MARK: - Fakes

private func pid(_ n: Int) -> BLEPeripheralID {
    BLEPeripheralID(string: String(format: "5EC0A1B2-0000-4000-8000-%012X", n))!
}

/// An advertisement as a scan reports it.
private func ad(_ n: Int, _ name: String?, _ rssi: Int) -> BLEDiscovery {
    BLEDiscovery(id: pid(n), name: name, rssi: rssi, serviceUUIDs: [MeshtasticBLE.service], isConnectable: true)
}

/// A peripheral looked up (connected or known): no RSSI.
private func looked(_ n: Int, _ name: String) -> BLEDiscovery {
    BLEDiscovery(id: pid(n), name: name)
}

/// Fixed state, fixed lookups, and a scan that yields its advertisements and then
/// stays open until the consumer stops. Connecting is never expected.
private final class FakeCentral: BLECentral, @unchecked Sendable {
    private let lock = NSLock()
    private let fixedState: BLECentralState
    private let connected: [BLEDiscovery]
    private let known: [BLEDiscovery]
    private let advertisements: [BLEDiscovery]
    private let scanError: Error?
    private var _scanServices: [[BLEUUID]] = []
    private var _connectedServices: [[BLEUUID]] = []
    private var _knownLookups: [[BLEPeripheralID]] = []
    private var _scanEnded = false

    init(
        state: BLECentralState, connected: [BLEDiscovery], known: [BLEDiscovery],
        advertisements: [BLEDiscovery], scanError: Error?
    ) {
        fixedState = state
        self.connected = connected
        self.known = known
        self.advertisements = advertisements
        self.scanError = scanError
    }

    var scanServices: [[BLEUUID]] { lock.withLock { _scanServices } }
    var connectedServices: [[BLEUUID]] { lock.withLock { _connectedServices } }
    var knownLookups: [[BLEPeripheralID]] { lock.withLock { _knownLookups } }
    var scanEnded: Bool { lock.withLock { _scanEnded } }

    var state: BLECentralState { fixedState }
    var restoredPeripheralIDs: [BLEPeripheralID] { [] }

    func stateUpdates() -> AsyncStream<BLECentralState> {
        let state = fixedState
        return AsyncStream { $0.yield(state) }
    }

    func scan(services: [BLEUUID]?) -> AsyncThrowingStream<BLEDiscovery, Error> {
        lock.withLock { _scanServices.append(services ?? []) }
        let ads = advertisements
        let error = scanError
        return AsyncThrowingStream { continuation in
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                self.lock.withLock { self._scanEnded = true }
            }
            for ad in ads { continuation.yield(ad) }
            if let error { continuation.finish(throwing: error) }
        }
    }

    func connectedPeripherals(services: [BLEUUID]) -> [BLEDiscovery] {
        lock.withLock { _connectedServices.append(services) }
        return connected
    }

    func knownPeripherals(ids: [BLEPeripheralID]) -> [BLEDiscovery] {
        lock.withLock { _knownLookups.append(ids) }
        return known.filter { ids.contains($0.id) }
    }

    func connect(_ id: BLEPeripheralID) async throws -> any BLEPeripheral {
        throw BLEError.connectFailed("the fake central never connects")
    }
}

private final class CapturedOutput: CLIOutput, @unchecked Sendable {
    private let lock = NSLock()
    private var outLines: [String] = []
    private var errLines: [String] = []

    func out(_ line: String) { lock.withLock { outLines.append(line) } }
    func err(_ line: String) { lock.withLock { errLines.append(line) } }

    var stdout: [String] { lock.withLock { outLines } }
    var stderr: [String] { lock.withLock { errLines } }

    func reset() { lock.withLock { outLines = []; errLines = [] } }
}

private struct InProcessRun {
    var status: Int32
    var out: [String]
    var err: [String]
    var stdout: String { out.joined(separator: "\n") }
    var stderr: String { err.joined(separator: "\n") }
}

/// One fake central (handed out by `makeCentral`) and a fresh `MockNode` behind every
/// transport, serial or BLE. Records what the CLI asked for.
private final class Harness: @unchecked Sendable {
    let central: FakeCentral
    private let output = CapturedOutput()
    private let lock = NSLock()
    private var _centralsMade = 0
    private var _bleTargets: [BLEPeripheralID] = []
    private var _serialPaths: [String] = []

    init(
        state: BLECentralState = .poweredOn, connected: [BLEDiscovery] = [], known: [BLEDiscovery] = [],
        advertisements: [BLEDiscovery] = [], scanError: Error? = nil
    ) {
        central = FakeCentral(
            state: state, connected: connected, known: known, advertisements: advertisements, scanError: scanError)
    }

    var centralsMade: Int { lock.withLock { _centralsMade } }
    var bleTargets: [BLEPeripheralID] { lock.withLock { _bleTargets } }
    var serialPaths: [String] { lock.withLock { _serialPaths } }
    var stderr: String { output.stderr.joined(separator: "\n") }

    func main(
        clock: MeshClock = SystemClock(), stop: CLIStopSignal = CLIStopSignal(), environment: [String: String] = [:]
    ) -> CLIMain {
        CLIMain(
            out: output, clock: clock, stop: stop, environment: environment,
            scanPorts: { [] },
            makeTransport: { path, _ in
                self.lock.withLock { self._serialPaths.append(path) }
                return Self.mockNodeTransport()
            },
            makeCentral: {
                self.lock.withLock { self._centralsMade += 1 }
                return self.central
            },
            makeBLETransport: { central, peripheral in
                XCTAssertTrue(central === self.central, "the BLE transport uses the central that resolved the node")
                self.lock.withLock { self._bleTargets.append(peripheral) }
                return Self.mockNodeTransport()
            })
    }

    func run(_ args: [String], environment: [String: String] = [:]) async -> InProcessRun {
        output.reset()
        let status = await main(environment: environment).run(args)
        return InProcessRun(status: status, out: output.stdout, err: output.stderr)
    }

    private static func mockNodeTransport() -> MeshTransport {
        let transport = MockTransport()
        MockNode().install(on: transport)
        return transport
    }
}
