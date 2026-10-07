import Foundation
import MeshProto
import XCTest

@testable import MeshKit

/// The built `meshctl` binary, driven as a subprocess without any node attached.
/// Every run sets `MESHCTL_AUTO_PORTS`, so none of these can touch a real serial port.
final class CLIBasicTests: XCTestCase {
    static let commands = [
        "ports", "ble-scan", "nodes", "send-text", "watch", "record", "decode", "channel-psk", "channel-name",
    ]

    override func setUpWithError() throws {
        _ = try CLIProcess.requireBinary()
    }

    func testHelpMentionsEveryCommand() async throws {
        for args in [["--help"], ["help"], [], ["nodes", "--help"]] {
            let r = try await cliRun(args)
            XCTAssertEqual(r.status, 0, "args \(args)")
            for command in Self.commands {
                XCTAssertTrue(r.stdout.contains(command), "help for \(args) misses \(command)")
            }
        }
    }

    func testHelpMentionsEveryFlag() async throws {
        let r = try await cliRun(["--help"])
        for flag in ["--port", "--baud", "--ble", "--ble-timeout", "--to", "--channel", "--wait-ack", "--crew", "--state-dir", "--wait", "--duration",
                     "--json", "--debug", "--out", "--timeout", "--version"] {
            XCTAssertTrue(r.stdout.contains(flag), "help misses \(flag)")
        }
    }

    func testVersionPrintsWireVersion() async throws {
        let r = try await cliRun(["--version"])
        XCTAssertEqual(r.status, 0)
        XCTAssertTrue(r.stdout.contains("wire v\(MeshKit.wireVersion)"), r.stdout)
    }

    func testUnknownCommandIsUsageError() async throws {
        let r = try await cliRun(["frobnicate"])
        XCTAssertEqual(r.status, 2)
        XCTAssertTrue(r.stderr.contains("unknown command 'frobnicate'"), r.stderr)
        XCTAssertTrue(r.stderr.contains("--help"), r.stderr)
        XCTAssertEqual(r.stdout, "")
    }

    func testUnknownFlagIsUsageError() async throws {
        for args in [["--frob"], ["nodes", "--frob"], ["send-text", "hi", "--frob=1"], ["ports", "--json"]] {
            let r = try await cliRun(args)
            XCTAssertEqual(r.status, 2, "args \(args)")
            XCTAssertTrue(r.stderr.contains("--help"), r.stderr)
        }
    }

    func testBadFlagValuesAreUsageErrors() async throws {
        let cases: [[String]] = [
            ["nodes", "--timeout", "abc"],
            ["nodes", "--timeout", "0"],
            ["nodes", "--timeout"],
            ["nodes", "--baud", "fast"],
            ["nodes", "extra"],
            ["send-text"],
            ["send-text", "a", "b"],
            ["send-text", "hi", "--channel", "9"],
            ["send-text", "hi", "--to", "nobody"],
            ["send-text", "hi", "--to", "0"],
            ["send-text", "hi", "--wait-ack", "-1"],
            ["send-text", "hi", "--crew", "not-a-qr"],
            ["send-text", "hi", "--state-dir", "/tmp/x"],
            ["send-text", "hi", "--wait", "5"],
            ["watch", "--duration", "0"],
            ["watch", "--state-dir", "/tmp/x"],
            ["record"],
            ["record", "--out", ""],
            ["decode"],
            ["decode", "a", "b"],
        ]
        for args in cases {
            let r = try await cliRun(args)
            XCTAssertEqual(r.status, 2, "args \(args): \(r.stderr)")
        }
    }

    private func secretInvite() throws -> (link: String, keyParam: String) {
        let key = try CrewKey(bytes: Data((0..<32).map { UInt8(0xA0 ^ $0) }))
        let link = try CrewInvite(crewKey: key, crewName: "Leak Test").encoded()
        let k = try XCTUnwrap(link.split(separator: "&").first { $0.hasPrefix("k=") })
        return (link, String(k.dropFirst(2)))
    }

    /// A crew link typed in the wrong place must never be echoed or broadcast.
    func testMisplacedCrewLinkIsRefusedWithoutEchoingTheKey() async throws {
        let (link, k) = try secretInvite()
        for args in [["watch", link], ["send-text", link], ["send-text", "join us: \(link)"],
                     ["send-text", link, "--crew", link]] {
            let r = try await cliRun(args, env: ["MESHCTL_AUTO_PORTS": "/dev/cu.never-opened"])
            XCTAssertEqual(r.status, 2, "args \(args.count): \(r.stderr)")
            XCTAssertFalse(r.stderr.contains(k) || r.stdout.contains(k), "the key was echoed")
            XCTAssertTrue(r.stderr.contains("crew link"), r.stderr)
        }
    }

    func testCrewFileIsReadAndValidated() async throws {
        let (link, k) = try secretInvite()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("meshctl-crewfile-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let good = dir.appendingPathComponent("crew.txt")
        try (link + "\n").write(to: good, atomically: true, encoding: .utf8)
        let bad = dir.appendingPathComponent("bad.txt")
        try "festymesh://join?v=2".write(to: bad, atomically: true, encoding: .utf8)

        // Crew mode is on: an empty text is rejected as a crew text, before any port is used.
        let crewMode = try await cliRun(["send-text", "", "--crew-file", good.path])
        XCTAssertEqual(crewMode.status, 2)
        XCTAssertTrue(crewMode.stderr.contains("not a valid crew text"), crewMode.stderr)
        for args in [["send-text", "hi", "--crew-file", bad.path],
                     ["send-text", "hi", "--crew-file", dir.appendingPathComponent("missing").path],
                     ["watch", "--crew-file", good.path, "--crew", link]] {
            let r = try await cliRun(args)
            XCTAssertEqual(r.status, 2, "\(args): \(r.stderr)")
            XCTAssertFalse(r.stderr.contains(k), "the key was echoed")
        }
    }

    func testPortsListsAndExitsZero() async throws {
        // Without the override this only scans /dev; it opens nothing.
        let process = try CLIProcess(["ports"], env: ["MESHCTL_AUTO_PORTS": "/dev/cu.usbmodemA:/dev/cu.usbmodemB"])
        let exitStatus = await process.waitForExit()
        XCTAssertEqual(exitStatus, 0)
        XCTAssertEqual(process.stdoutLines, ["/dev/cu.usbmodemA", "/dev/cu.usbmodemB"])

        let scan = try CLIProcess(["ports"])
        let scanStatus = await scan.waitForExit()
        XCTAssertEqual(scanStatus, 0)
        let plain = try await cliRun(["ports"])
        XCTAssertEqual(plain.status, 0)
    }

    func testNodesWithNoPortExitsOneWithAdvice() async throws {
        let r = try await cliRun(["nodes"])
        XCTAssertEqual(r.status, 1)
        XCTAssertTrue(r.stderr.contains("no serial port found"), r.stderr)
        XCTAssertTrue(r.stderr.contains("--port"), r.stderr)
        XCTAssertEqual(r.stdout, "")
    }

    func testSeveralPortsAreListedNotGuessed() async throws {
        for command in [["nodes"], ["watch"], ["send-text", "hi"], ["record", "--out", NSTemporaryDirectory() + "meshctl-unused"]] {
            let r = try await cliRun(command, env: ["MESHCTL_AUTO_PORTS": "/dev/cu.usbmodemA:/dev/cu.usbmodemB"])
            XCTAssertEqual(r.status, 1, "\(command)")
            XCTAssertTrue(r.stderr.contains("/dev/cu.usbmodemA") && r.stderr.contains("/dev/cu.usbmodemB"), r.stderr)
        }
    }

    func testMissingPortPathFailsClearly() async throws {
        let r = try await cliRun(["nodes", "--port", "/dev/does-not-exist-meshctl", "--timeout", "5"])
        XCTAssertEqual(r.status, 1)
        XCTAssertTrue(r.stderr.contains("could not connect"), r.stderr)
        XCTAssertTrue(r.stderr.contains("/dev/does-not-exist-meshctl"), r.stderr)
    }

    func testOverlongTextsAreUsageErrorsBeforeAnyPortIsUsed() async throws {
        // Spec 6.3: 231 bytes for a broadcast, 233 for any packet. 220 to 233 bytes to one
        // node depends on whether it is our own, so that waits for the handshake.
        let plain = try await cliRun(["send-text", String(repeating: "a", count: 232), "--port", "/dev/does-not-exist-meshctl"])
        XCTAssertEqual(plain.status, 2)
        XCTAssertTrue(plain.stderr.contains("232 UTF-8 bytes") && plain.stderr.contains("at most 231 in a broadcast"), plain.stderr)
        let direct = try await cliRun(["send-text", String(repeating: "a", count: 234), "--to", "!77", "--port", "/dev/does-not-exist-meshctl"])
        XCTAssertEqual(direct.status, 2)
        XCTAssertTrue(direct.stderr.contains("234 UTF-8 bytes") && direct.stderr.contains("at most 233 in any packet"), direct.stderr)
        // Within those limits the size is fine: it gets as far as the (missing) port.
        let fits = try await cliRun(["send-text", String(repeating: "a", count: 233), "--to", "!77", "--port", "/dev/does-not-exist-meshctl", "--timeout", "5"])
        XCTAssertEqual(fits.status, 1, fits.stderr)
        XCTAssertTrue(fits.stderr.contains("could not connect"), fits.stderr)

        let empty = try await cliRun(["send-text", "", "--port", "/dev/does-not-exist-meshctl"])
        XCTAssertEqual(empty.status, 2)

        let qr = try CrewInvite(crewKey: CrewKey.generate(), crewName: "Crew").encoded()
        let crew = try await cliRun(["send-text", String(repeating: "b", count: 161), "--crew", qr])
        XCTAssertEqual(crew.status, 2)
        XCTAssertTrue(crew.stderr.contains("161") && crew.stderr.contains("1...160"), crew.stderr)
        XCTAssertFalse(crew.stderr.contains("no serial port"), "no port was needed to reject it: \(crew.stderr)")
    }

    func testRecordRefusesTheRealFixturesDirectory() async throws {
        let base = NSTemporaryDirectory() + "meshctl-protected-\(UUID().uuidString)"
        for path in [
            "Tests/Fixtures/real/run1", base + "/Tests/Fixtures/real", base + "/Tests/Fixtures/real/../real/x",
        ] {
            let r = try await cliRun(["record", "--out", path, "--port", "/dev/does-not-exist-meshctl"])
            XCTAssertEqual(r.status, 2, path)
            XCTAssertTrue(r.stderr.contains("Tests/Fixtures/real"), r.stderr)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: base))
    }

    func testFlagsMayComeBeforeOrAfterThePositional() async throws {
        // Both orders reach the same place: a connect failure, not a usage error.
        let before = try await cliRun(["send-text", "--port", "/dev/does-not-exist-meshctl", "--timeout", "3", "hi"])
        let after = try await cliRun(["send-text", "hi", "--timeout=3", "--port=/dev/does-not-exist-meshctl"])
        XCTAssertEqual(before.status, 1, before.stderr)
        XCTAssertEqual(after.status, 1, after.stderr)
    }

    func testDecodeReadsACapture() async throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("meshctl-decode-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let mock = MockTransport()
        let node = MockNode()
        node.install(on: mock)
        let recording = RecordingTransport(wrapping: mock, directory: directory)
        try await recording.connect()
        try await recording.send(Fixtures.toRadioWantConfig(nonce: 1234).fixtureWire)
        mock.emit(Fixtures.textPacket(text: "hello decode"))
        mock.emit(Fixtures.positionPacket())
        mock.emit(Fixtures.privateAppPacket())
        try await Task.sleep(nanoseconds: 100_000_000)
        await recording.disconnect()

        let r = try await cliRun(["decode", directory.path])
        XCTAssertEqual(r.status, 0, r.stderr)
        XCTAssertTrue(r.stdout.contains("want_config_id 1234"), r.stdout)
        XCTAssertTrue(r.stdout.contains("my_info node !11110001"), r.stdout)
        XCTAssertTrue(r.stdout.contains("TEXT_MESSAGE_APP"), r.stdout)
        XCTAssertTrue(r.stdout.contains("\"hello decode\""), r.stdout)
        XCTAssertTrue(r.stdout.contains("POSITION_APP"), r.stdout)
        XCTAssertTrue(r.stdout.contains("PRIVATE_APP"), r.stdout)
        XCTAssertTrue(r.stdout.contains("config_complete_id 1234"), r.stdout)
        XCTAssertEqual(r.stdoutLineCount, try RecordingTransport.readCapture(directory: directory).count)

        let missing = try await cliRun(["decode", directory.path + "-nope"])
        XCTAssertEqual(missing.status, 1)
        XCTAssertTrue(missing.stderr.contains("cannot read a capture"), missing.stderr)
    }
}

private extension CLIRunResult {
    var stdoutLineCount: Int { stdout.split(separator: "\n", omittingEmptySubsequences: true).count }
}
