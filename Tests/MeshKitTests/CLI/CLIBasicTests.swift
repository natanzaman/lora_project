import Foundation
import MeshProto
import XCTest

@testable import MeshKit
@testable import meshctl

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
                     "--json", "--debug", "--out", "--timeout", "--version", "--reply-to", "--read-after"] {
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

    // MARK: send-text bursts (--count, --every, --json)

    private func parseSend(_ extra: [String], crew: Bool = true) throws -> SendTextOptions {
        var warnings: [String] = []
        let link = try secretInvite().link
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("meshctl-burst-parse-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("crew.txt")
        try link.write(to: file, atomically: true, encoding: .utf8)
        let args = ["send-text", "hi"] + (crew ? ["--crew-file", file.path] : []) + extra
        guard case .sendText(let o) = try CLIArguments.parse(args, warnings: &warnings).get() else {
            throw CLIUsageError("not send-text")
        }
        return o
    }

    private func usageMessage(_ extra: [String], crew: Bool = true) -> String? {
        do { _ = try parseSend(extra, crew: crew); return nil } catch let e as CLIUsageError { return e.message } catch { return "\(error)" }
    }

    func testBurstFlagsDefaultToOneTextWithoutJSON() throws {
        let o = try parseSend([])
        XCTAssertEqual(o.count, 1)
        XCTAssertEqual(o.everySeconds, 2)
        XCTAssertFalse(o.json)
    }

    func testBurstCountRange() throws {
        XCTAssertEqual(try parseSend(["--count", "1"]).count, 1)
        XCTAssertEqual(try parseSend(["--count", "50", "--every", "0"]).count, 50)
        for bad in ["0", "51", "-1", "x", "2.5", ""] {
            XCTAssertNotNil(usageMessage(["--count", bad]), "--count \(bad)")
        }
    }

    func testBurstEveryRangeAndNeedsCountAboveOne() throws {
        XCTAssertEqual(try parseSend(["--count", "2", "--every", "0"]).everySeconds, 0)
        XCTAssertEqual(try parseSend(["--count", "2", "--every", "600"]).everySeconds, 600)
        XCTAssertEqual(try parseSend(["--count", "2", "--every", "0.5"]).everySeconds, 0.5)
        for bad in ["-1", "601", "x", "nan", "inf"] {
            XCTAssertNotNil(usageMessage(["--count", "2", "--every", bad]), "--every \(bad)")
        }
        XCTAssertEqual(usageMessage(["--every", "3"]), "--every needs --count above 1")
        XCTAssertEqual(usageMessage(["--count", "1", "--every", "3"]), "--every needs --count above 1")
        XCTAssertEqual(usageMessage(["--every", "3", "--count", "4"]), nil)
    }

    func testBurstFlagsNeedACrewFile() {
        for extra in [["--count", "3"], ["--every", "1"], ["--json"]] {
            let message = usageMessage(extra, crew: false)
            XCTAssertTrue(message?.hasSuffix("needs --crew-file") == true, "\(extra): \(message ?? "accepted")")
        }
    }

    func testJSONWithASingleTextIsAccepted() throws {
        let o = try parseSend(["--json"])
        XCTAssertTrue(o.json)
        XCTAssertEqual(o.count, 1)
    }

    func testUsageListsTheBurstFlags() {
        for flag in ["--count N", "--every SECONDS"] { XCTAssertTrue(CLIUsage.text.contains(flag), flag) }
        XCTAssertTrue(CLIUsage.text.contains("--json                     Crew mode:"))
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

    // MARK: Replies and reads (P3-17)

    private func replyInvite() throws -> String {
        try CrewInvite(crewKey: CrewKey.generate(), crewName: "Crew").encoded()
    }

    /// `--reply-to` takes `!` + 8 hex digits, `:`, 16 hex digits and only with a crew (a plain
    /// Meshtastic text has no reply field). A bad value is a usage error before any port is used.
    func testReplyToNeedsACrewAndAWellFormedReference() async throws {
        let qr = try replyInvite()
        let good = "!22220002:0102030405060708"
        let plain = try await cliRun(["send-text", "hi", "--reply-to", good, "--port", "/dev/does-not-exist-meshctl"])
        XCTAssertEqual(plain.status, 2, plain.stderr)
        XCTAssertTrue(plain.stderr.contains("--reply-to needs --crew-file"), plain.stderr)
        for bad in ["", "22220002:0102030405060708", "!2222002:0102030405060708", "!222200022:0102030405060708",
                    "!22220002:010203040506070", "!22220002:01020304050607089", "!22220002", "!22220002:",
                    "!2222000g:0102030405060708", "!22220002:010203040506070g", "!22220002:0102030405060708:1",
                    "!0x2222002:0102030405060708", "0x22220002:0102030405060708"] {
            let r = try await cliRun(["send-text", "hi", "--crew", qr, "--reply-to", bad, "--port", "/dev/does-not-exist-meshctl"])
            XCTAssertEqual(r.status, 2, "'\(bad)': \(r.stderr)")
            XCTAssertTrue(r.stderr.contains("--reply-to needs !NODE:MSGID"), r.stderr)
            XCTAssertFalse(r.stderr.contains("could not connect"), "nothing was sent: \(r.stderr)")
        }
        // Well formed values (the msgId may carry the 0x that the `msg` column prints) get as far as the port.
        for value in [good, "!22220002:0x0102030405060708", "!ABCDEF01:ABCDEF0102030405"] {
            let r = try await cliRun(["send-text", "hi", "--crew", qr, "--reply-to", value, "--port", "/dev/does-not-exist-meshctl", "--timeout", "5"])
            XCTAssertEqual(r.status, 1, "'\(value)': \(r.stderr)")
            XCTAssertTrue(r.stderr.contains("could not connect"), r.stderr)
        }
    }

    func testAReplyTextIsLimitedTo144BytesAndAPlainOneTo160() async throws {
        let qr = try replyInvite()
        let ref = "!22220002:0102030405060708"
        let tooLong = try await cliRun(["send-text", String(repeating: "a", count: 145), "--crew", qr, "--reply-to", ref])
        XCTAssertEqual(tooLong.status, 2)
        XCTAssertTrue(tooLong.stderr.contains("145") && tooLong.stderr.contains("1...144"), tooLong.stderr)
        XCTAssertFalse(tooLong.stderr.contains("no serial port"), "no port was needed to reject it: \(tooLong.stderr)")
        let fits = try await cliRun([
            "send-text", String(repeating: "a", count: 144), "--crew", qr, "--reply-to", ref,
            "--port", "/dev/does-not-exist-meshctl", "--timeout", "5",
        ])
        XCTAssertEqual(fits.status, 1, fits.stderr)
        XCTAssertTrue(fits.stderr.contains("could not connect"), fits.stderr)
        // Without --reply-to the old limit still holds.
        let plain = try await cliRun(["send-text", String(repeating: "a", count: 160), "--crew", qr, "--port", "/dev/does-not-exist-meshctl", "--timeout", "5"])
        XCTAssertEqual(plain.status, 1, plain.stderr)
    }

    func testReadAfterNeedsACrewAndANonNegativeNumber() async throws {
        let qr = try replyInvite()
        let cases: [[String]] = [
            ["watch", "--read-after", "5"],
            ["watch", "--crew", qr, "--read-after", "-1"],
            ["watch", "--crew", qr, "--read-after", "soon"],
            ["watch", "--crew", qr, "--read-after"],
            ["send-text", "hi", "--read-after", "5"],
        ]
        for args in cases {
            let r = try await cliRun(args + ["--port", "/dev/does-not-exist-meshctl"])
            XCTAssertEqual(r.status, 2, "args \(args.prefix(3)): \(r.stderr)")
        }
        let noCrew = try await cliRun(["watch", "--read-after", "5", "--port", "/dev/does-not-exist-meshctl"])
        XCTAssertTrue(noCrew.stderr.contains("--read-after needs --crew-file"), noCrew.stderr)
    }

    /// With the crew key, `decode` says who sent a crew envelope, which message it is and what it
    /// refers to, and still never prints the text.
    func testDecodeWithTheCrewKeySummarisesRepliesReceiptsAndReadsWithoutTheText() async throws {
        let key = CrewKey.generate()
        let cipher = CrewCipher(crewKey: key)
        let friend = Fixtures.friendNodeNum
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let ref = Receipt(fromNode: Fixtures.ownNodeNum, msgId: 0x0102_0304_0506_0708)
        let reply = try cipher.seal(
            .text(TextMessage(sentAtMs: now, text: "secret words", replyTo: ref)), fromNode: friend,
            nonce: Data([0, 0, 0, 0, 0, 0, 0, 9, 1, 1, 1, 1]))
        let ack = try cipher.seal(.receipts(ReceiptBatch(
            sentAtMs: now, receipts: [Receipt(fromNode: 0xAA, msgId: 0x10)], reads: [Receipt(fromNode: 0xBB, msgId: 0x20)])),
            fromNode: friend)

        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("meshctl-decode-crew-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let mock = MockTransport()
        MockNode().install(on: mock)
        let recording = RecordingTransport(wrapping: mock, directory: directory)
        try await recording.connect()
        try await recording.send(Fixtures.toRadioWantConfig(nonce: 7).fixtureWire)
        mock.emit(Fixtures.privateAppPacket(from: friend, id: 0x0900_0001, payload: reply))
        mock.emit(Fixtures.privateAppPacket(from: friend, id: 0x0900_0002, payload: ack))
        try await Task.sleep(nanoseconds: 100_000_000)
        await recording.disconnect()

        let keyFile = directory.deletingLastPathComponent().appendingPathComponent("crew-\(UUID().uuidString).txt")
        try CrewInvite(crewKey: key, crewName: "Crew").encoded().write(to: keyFile, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: keyFile) }

        let r = try await cliRun(["decode", directory.path, "--crew-file", keyFile.path])
        XCTAssertEqual(r.status, 0, r.stderr)
        XCTAssertTrue(r.stdout.contains("crew text from !22220002 msg 0x0000000000000009 reply_to !11110001:0102030405060708"), r.stdout)
        XCTAssertTrue(r.stdout.contains("crew receipts from !22220002 receipt !000000aa:0000000000000010, read !000000bb:0000000000000020"), r.stdout)
        XCTAssertFalse(r.stdout.contains("secret words"), "the text is not printed")
        // Without the key the same lines are bytes, as before.
        let blind = try await cliRun(["decode", directory.path])
        XCTAssertFalse(blind.stdout.contains("crew text"), blind.stdout)
        XCTAssertTrue(blind.stdout.contains("PRIVATE_APP"), blind.stdout)
    }
}

private extension CLIRunResult {
    var stdoutLineCount: Int { stdout.split(separator: "\n", omittingEmptySubsequences: true).count }
}
