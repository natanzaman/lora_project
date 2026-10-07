import Foundation
import MeshProto
import XCTest

@testable import MeshKit

/// `meshctl configure-node` and `meshctl sos` as subprocesses against `MockNode`'s
/// firmware model on a pseudo-terminal. Never a real port or node.
final class CLIConfigureNodeTests: XCTestCase {
    private var drivers: [CLINodeDriver] = []
    private var directories: [URL] = []
    private let crewKey = try! CrewKey(bytes: Data((0..<32).map { UInt8($0 &* 5 &+ 2) }))
    private let pin = 100_000 + 55_555

    override func setUpWithError() throws {
        _ = try CLIProcess.requireBinary()
    }

    override func tearDown() async throws {
        for d in drivers { d.stop() }
        for dir in directories { try? FileManager.default.removeItem(at: dir) }
        drivers = []
        directories = []
    }

    private func makeDriver(_ configure: (MockNode) -> Void = { _ in }) throws -> CLINodeDriver {
        let node = MockNode()
        node.emulatesAdmin = true
        node.adminReboot = .inPlace
        configure(node)
        let driver = try CLINodeDriver(node: node)
        driver.start()
        drivers.append(driver)
        return driver
    }

    private func file(_ name: String, _ contents: String) throws -> String {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("meshctl-cfg-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        directories.append(dir)
        let url = dir.appendingPathComponent(name)
        try contents.write(to: url, atomically: true, encoding: .utf8)
        return url.path
    }

    private func crewFile() throws -> String {
        try file("crew.txt", try CrewInvite(crewKey: crewKey, crewName: "Cfg Crew").encoded())
    }

    private var secrets: [String] {
        [String(pin), crewKey.channelPSK.map { String(format: "%02x", $0) }.joined(),
         crewKey.channelPSK.base64EncodedString()]
    }

    private func assertNoSecrets(_ r: CLIRunResult, file: StaticString = #filePath, line: UInt = #line) {
        for secret in secrets {
            XCTAssertFalse(r.stdout.contains(secret), "stdout leaks a secret", file: file, line: line)
            XCTAssertFalse(r.stderr.contains(secret), "stderr leaks a secret", file: file, line: line)
        }
    }

    // MARK: configure-node

    func testConfiguresAFactoryNodeAndReadsBack() async throws {
        let d = try makeDriver()
        let r = try await cliRun([
            "configure-node", "--port", d.slavePath, "--crew-file", try crewFile(),
            "--ble-pin-file", try file("pin", "\(pin)\n"), "--owner", "Crew tracker A", "--short", "FSTA",
        ])
        XCTAssertEqual(r.status, 0, r.stderr + r.stdout)
        XCTAssertTrue(r.stdout.contains("layout crew-only on !11110001"), r.stdout)
        XCTAssertTrue(r.stdout.contains("wrote: set_channel 0, begin_edit_settings"), r.stdout)
        XCTAssertTrue(r.stdout.contains("readback: configured"), r.stdout)
        assertNoSecrets(r)
        let fw = d.node.firmware
        XCTAssertEqual(fw.channels[0].settings.psk, crewKey.channelPSK)
        XCTAssertEqual(fw.channels[0].settings.name, crewKey.channelName)
        XCTAssertEqual(fw.bluetooth.fixedPin, UInt32(pin))
        XCTAssertEqual(fw.owner.longName, "Crew tracker A")
        XCTAssertEqual(fw.position.positionBroadcastSecs, 600)
    }

    func testCheckOnlyReportsAndWritesNothing() async throws {
        let d = try makeDriver()
        let r = try await cliRun([
            "configure-node", "--port", d.slavePath, "--crew-file", try crewFile(), "--check-only",
            "--ble-pin-file", try file("pin", "\(pin)"),
        ])
        XCTAssertEqual(r.status, 1, r.stderr)
        XCTAssertTrue(r.stdout.contains("differs: channel[0].name, channel[0].psk"), r.stdout)
        XCTAssertTrue(r.stdout.contains("bluetooth.fixed_pin"), r.stdout)
        XCTAssertTrue(r.stdout.contains("check-only: nothing written"), r.stdout)
        XCTAssertTrue(d.node.adminReceived.isEmpty)
        assertNoSecrets(r)
    }

    func testCheckOnlyOnAConfiguredNodeExitsZeroAndJSON() async throws {
        let d = try makeDriver()
        let crew = try crewFile()
        let pinFile = try file("pin", "\(pin)")
        let first = try await cliRun(["configure-node", "--port", d.slavePath, "--crew-file", crew, "--ble-pin-file", pinFile])
        XCTAssertEqual(first.status, 0, first.stderr)
        d.stop()
        let d2 = try makeDriver { $0.firmware = d.node.firmware }
        let r = try await cliRun([
            "configure-node", "--port", d2.slavePath, "--crew-file", crew, "--check-only", "--json", "--ble-pin-file", pinFile,
        ])
        XCTAssertEqual(r.status, 0, r.stderr)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(r.stdout.utf8)) as? [String: Any])
        XCTAssertEqual(json["configured"] as? Bool, true)
        XCTAssertEqual(json["checkOnly"] as? Bool, true)
        XCTAssertEqual(json["layout"] as? String, "crew-only")
        XCTAssertEqual(json["differs"] as? [String], [])
        XCTAssertEqual(json["developmentKeepNodePin"] as? Bool, false)
        XCTAssertTrue(d2.node.adminReceived.isEmpty)
        assertNoSecrets(r)
    }

    func testRefusesWithoutAPinFile() async throws {
        let crew = try crewFile()
        for extra in [[], ["--check-only"]] {
            let r = try await cliRun(["configure-node", "--port", "/nonexistent", "--crew-file", crew] + extra)
            XCTAssertEqual(r.status, 2, "\(extra)")
            XCTAssertTrue(r.stderr.contains("needs --ble-pin-file"), r.stderr)
        }
    }

    func testDevKeepNodePinWarnsAndKeepsTheNodePin() async throws {
        let d = try makeDriver()
        let factoryPin = d.node.firmware.bluetooth.fixedPin
        let r = try await cliRun(["configure-node", "--port", d.slavePath, "--crew-file", try crewFile(), "--dev-keep-node-pin"])
        XCTAssertEqual(r.status, 0, r.stderr + r.stdout)
        XCTAssertTrue(r.stderr.contains("--dev-keep-node-pin is for development only"), r.stderr)
        XCTAssertTrue(r.stderr.contains("the node keeps its current BLE PIN"), r.stderr)
        XCTAssertTrue(r.stdout.contains("readback: configured"), r.stdout)
        XCTAssertFalse(r.stdout.contains("bluetooth.fixed_pin"), r.stdout)
        XCTAssertEqual(d.node.firmware.bluetooth.fixedPin, factoryPin)
        XCTAssertEqual(d.node.firmware.bluetooth.mode, .fixedPin)
    }

    func testPinFileWithTheFirmwareDefaultIsRefused() async throws {
        let r = try await cliRun([
            "configure-node", "--port", "/nonexistent", "--crew-file", try crewFile(),
            "--ble-pin-file", try file("pin", "123456\n"),
        ])
        XCTAssertEqual(r.status, 2)
        XCTAssertTrue(r.stderr.contains("firmware's default PIN"), r.stderr)
        XCTAssertFalse(r.stdout.contains("123456") || r.stderr.contains("123456"), r.stderr)
    }

    func testFailedWriteInsideTheTransactionIsDiscardedAndReported() async throws {
        let d = try makeDriver()
        // set_channel 0, begin, lora, position, bluetooth (carries the PIN): refused.
        let faults = MockAdminFaults(node: d.node, failAt: 4, fault: .reject(3))
        d.setResponder { faults.respond(to: $0) }
        let r = try await cliRun([
            "configure-node", "--port", d.slavePath, "--crew-file", try crewFile(),
            "--ble-pin-file", try file("pin", "\(pin)"),
        ])
        XCTAssertEqual(r.status, 1, r.stderr + r.stdout)
        XCTAssertTrue(r.stderr.contains("set_config bluetooth failed inside the configuration transaction"), r.stderr)
        XCTAssertTrue(r.stderr.contains("nothing was committed"), r.stderr)
        XCTAssertTrue(r.stderr.contains("The node rebooted"), r.stderr)
        XCTAssertEqual(nodeConfigAdminNames(faults.sent).last, "reboot 2")
        XCTAssertFalse(d.node.adminReceived.contains { $0.commitEditSettings })
        XCTAssertEqual(d.node.firmware, faults.firmwareBeforeBegin)
        assertNoSecrets(r)
    }

    func testUsageErrorsNeverEchoThePin() async throws {
        let crew = try crewFile()
        let leading = try file("pin", "012345")
        let r = try await cliRun(["configure-node", "--port", "/nonexistent", "--crew-file", crew, "--ble-pin-file", leading])
        XCTAssertEqual(r.status, 2)
        XCTAssertTrue(r.stderr.contains("100000 to 999999"), r.stderr)
        XCTAssertFalse(r.stderr.contains("012345"))

        let layout = try await cliRun(["configure-node", "--port", "/nonexistent", "--crew-file", crew, "--layout", "secondary"])
        XCTAssertEqual(layout.status, 2)
        XCTAssertTrue(layout.stderr.contains("only 'crew-only'"), layout.stderr)

        let owner = try await cliRun([
            "configure-node", "--port", "/nonexistent", "--crew-file", crew, "--owner", "A", "--ble-pin-file", try file("pin", "\(pin)"),
        ])
        XCTAssertEqual(owner.status, 2)
        XCTAssertTrue(owner.stderr.contains("--owner and --short go together"), owner.stderr)
        XCTAssertFalse(owner.stderr.contains(String(pin)))

        let noCrew = try await cliRun(["configure-node", "--port", "/nonexistent"])
        XCTAssertEqual(noCrew.status, 2)
        XCTAssertTrue(noCrew.stderr.contains("needs --crew-file"), noCrew.stderr)

        let bothStdin = try await cliRun(["configure-node", "--crew-file", "-", "--ble-pin-file", "-"])
        XCTAssertEqual(bothStdin.status, 2)
    }

    /// Spec 13.2: exactly six ASCII digits; a file may drop one trailing line ending.
    func testPinFileTextRule() async throws {
        let crew = try crewFile()
        let refused = [
            "+12345", "+104711", "-104711", " 104711", "104711 ", "104711\t", "104711\n\n", "104711\r", "104711\r\n\r\n",
            "\n104711", "104 711", "104_711", "١٠٤٧١١", "۱۰۴۷۱۱", "１０４７１１", "\u{FEFF}104711", "0104711", "1047110",
            "10471", "", "\n", "012345",
        ]
        for text in refused {
            let r = try await cliRun([
                "configure-node", "--port", "/nonexistent", "--crew-file", crew, "--ble-pin-file", try file("pin", text),
            ])
            XCTAssertEqual(r.status, 2, "\(text.debugDescription): \(r.stderr)")
            XCTAssertTrue(r.stderr.contains("--ble-pin-file must hold exactly 6 digits"), "\(text.debugDescription): \(r.stderr)")
            for leak in ["104711", "12345", "104 711", "١٠٤٧١١", "１０４７１１"] {
                XCTAssertFalse(r.stderr.contains(leak) || r.stdout.contains(leak), "\(text.debugDescription) leaks")
            }
        }
        for text in ["104711", "104711\n", "104711\r\n"] {
            let d = try makeDriver()
            let r = try await cliRun([
                "configure-node", "--port", d.slavePath, "--crew-file", crew, "--ble-pin-file", try file("pin", text),
            ])
            XCTAssertEqual(r.status, 0, "\(text.debugDescription): \(r.stderr)")
            XCTAssertEqual(d.node.firmware.bluetooth.fixedPin, 104_711, text.debugDescription)
            XCTAssertFalse(r.stdout.contains("104711") || r.stderr.contains("104711"), text.debugDescription)
        }
    }

    /// The node's stored PIN, read from its dump, is never shown either (spec 13.2).
    func testTheNodesStoredPinIsNeverShown() async throws {
        let stored: UInt32 = 987_654
        let crew = try crewFile()
        let d = try makeDriver { node in
            var fw = node.firmware
            fw.bluetooth.fixedPin = stored
            node.firmware = fw
        }
        let check = try await cliRun([
            "configure-node", "--port", d.slavePath, "--crew-file", crew, "--check-only", "--json",
            "--ble-pin-file", try file("pin", "\(pin)"),
        ])
        XCTAssertEqual(check.status, 1, check.stderr)
        XCTAssertTrue(check.stdout.contains("bluetooth.fixed_pin"), check.stdout)
        d.stop()
        let d2 = try makeDriver { $0.firmware = d.node.firmware }
        let dev = try await cliRun(["configure-node", "--port", d2.slavePath, "--crew-file", crew, "--dev-keep-node-pin"])
        XCTAssertEqual(dev.status, 0, dev.stderr + dev.stdout)
        XCTAssertEqual(d2.node.firmware.bluetooth.fixedPin, stored)
        for r in [check, dev] {
            XCTAssertFalse(r.stdout.contains(String(stored)) || r.stderr.contains(String(stored)), r.stdout + r.stderr)
            assertNoSecrets(r)
        }
        // Not persisted: the next run needs a PIN again.
        let next = try await cliRun(["configure-node", "--port", "/nonexistent", "--crew-file", crew])
        XCTAssertEqual(next.status, 2)
        XCTAssertTrue(next.stderr.contains("needs --ble-pin-file"), next.stderr)
    }

    // MARK: sos

    func testSOSAddsBroadcastsAndRemovesThePublicChannel() async throws {
        let d = try makeDriver()
        let r = try await cliRun(["sos", "need help at stage B", "--port", d.slavePath])
        XCTAssertEqual(r.status, 0, r.stderr + r.stdout)
        XCTAssertTrue(r.stdout.contains("sos: sent"), r.stdout)
        XCTAssertTrue(r.stdout.contains("public channel removed"), r.stdout)
        let packets = d.node.packetsReceived
        XCTAssertEqual(packets.map(\.decoded.portnum), [.adminApp, .textMessageApp, .adminApp])
        XCTAssertEqual(packets[1].channel, 1)
        XCTAssertEqual(d.node.firmware.channels[1].role, .disabled)
    }

    func testSOSRefusesACrewLink() async throws {
        let link = try CrewInvite(crewKey: crewKey, crewName: "x").encoded()
        let r = try await cliRun(["sos", "join \(link)", "--port", "/nonexistent"])
        XCTAssertEqual(r.status, 2)
        XCTAssertFalse(r.stderr.contains(link))
    }
}
