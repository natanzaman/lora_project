import Foundation
import MeshProto
import XCTest

@testable import MeshKit
@testable import meshctl

/// Phase 4c bench harness (H2, H3, H4, H5): `meshctl` as a subprocess against a scripted node on a
/// pseudo-terminal. Only ptys are opened: never a real `/dev/cu.*` device, never Bluetooth.
private final class WarningBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []
    func append(_ s: String) { lock.withLock { stored.append(s) } }
    var items: [String] { lock.withLock { stored } }
}

final class CLIBenchHarnessTests: XCTestCase {
    private var drivers: [CLINodeDriver] = []
    private var processes: [CLIProcess] = []
    private var directories: [URL] = []

    override func setUpWithError() throws {
        _ = try CLIProcess.requireBinary()
    }

    override func tearDown() async throws {
        for p in processes { p.kill() }
        for d in drivers { d.stop() }
        for dir in directories { try? FileManager.default.removeItem(at: dir) }
        processes = []
        drivers = []
        directories = []
    }

    // MARK: Helpers

    private func makeDriver(_ configure: (MockNode) -> Void = { _ in }) throws -> CLINodeDriver {
        let node = MockNode()
        configure(node)
        let driver = try CLINodeDriver(node: node)
        driver.start()
        drivers.append(driver)
        return driver
    }

    private func start(_ arguments: [String]) throws -> CLIProcess {
        let p = try CLIProcess(arguments)
        processes.append(p)
        return p
    }

    private func tempDirectory(_ name: String) throws -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("meshctl-bench-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        directories.append(url)
        return url
    }

    private func jsonObject(_ line: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any], line)
    }

    private var crewKey: CrewKey {
        try! CrewKey(bytes: Data((0..<32).map { UInt8($0 &* 3 &+ 1) }))
    }

    private func crewFile() throws -> String {
        let file = try tempDirectory("link").appendingPathComponent("crew.txt")
        try CrewInvite(crewKey: crewKey, crewName: "Bench Crew").encoded().write(to: file, atomically: true, encoding: .utf8)
        return file.path
    }

    private func waitForStderr(_ p: CLIProcess, _ text: String, timeout: TimeInterval = 15) async throws -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !p.stderr.contains(text), Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        return p.stderr.contains(text)
    }

    // MARK: H2 nodes --json

    func testNodesJSONCarriesChannelUtilizationAndAirUtilTxWhenKnown() async throws {
        var withMetrics = Fixtures.nodeInfo(num: 0x3000_0001, batteryLevel: 80)
        withMetrics.nodeInfo.deviceMetrics.channelUtilization = 12.5
        withMetrics.nodeInfo.deviceMetrics.airUtilTx = 1.25
        let without = Fixtures.nodeInfo(num: 0x3000_0002)
        let d = try makeDriver { $0.otherNodes = [withMetrics, without] }
        let r = try await cliRun(["nodes", "--port", d.slavePath, "--json"])
        XCTAssertEqual(r.status, 0, r.stderr)
        let json = try jsonObject(try XCTUnwrap(r.stdout.split(separator: "\n").first.map(String.init)))
        let nodes = try XCTUnwrap(json["nodes"] as? [[String: Any]])
        let known = try XCTUnwrap(nodes.first { $0["num"] as? Int == 0x3000_0001 })
        XCTAssertEqual(known["channelUtilization"] as? Double, 12.5)
        XCTAssertEqual(known["airUtilTx"] as? Double, 1.25)
        let unknown = try XCTUnwrap(nodes.first { $0["num"] as? Int == 0x3000_0002 })
        XCTAssertNil(unknown["channelUtilization"])
        XCTAssertNil(unknown["airUtilTx"])
        // Existing keys stay.
        XCTAssertEqual(known["batteryLevel"] as? Int, 80)
        XCTAssertEqual(known["id"] as? String, "!30000001")
    }

    func testNodeJSONForOwnNodeAndTableColumns() {
        let me = MeshNode(num: 0x1111_0001, channelUtilization: 7.5, airUtilTx: 0.5, isMe: true)
        let json = CLIFormat.nodeJSON(me)
        XCTAssertEqual(json["isMe"] as? Bool, true)
        XCTAssertEqual(json["channelUtilization"] as? Double, 7.5)
        XCTAssertEqual(json["airUtilTx"] as? Double, 0.5)
        XCTAssertNil(CLIFormat.nodeJSON(MeshNode(num: 5))["airUtilTx"])
        let table = CLIFormat.nodeTable([me], nowMs: 0)
        XCTAssertTrue(table[0].hasSuffix("CHUTIL  AIRTX"), table[0])
        XCTAssertTrue(table[1].hasSuffix("7.5     0.5"), table[1])
    }

    // MARK: H4 flushing

    /// A process whose run is still going has already written its state lines to the pipe.
    func testSendTextJSONLinesReachThePipeBeforeTheProcessExits() async throws {
        let key = crewKey
        let d = try makeDriver { $0.useCrew(key); $0.ackPolicy = .ackAll }  // nobody sends a receipt
        let p = try start([
            "send-text", "hello", "--crew-file", try crewFile(), "--port", d.slavePath,
            "--state-dir", try tempDirectory("state").path, "--wait", "6", "--json",
        ])
        let queued = await p.waitForOutput("\"state\":\"queued\"")
        XCTAssertTrue(queued, p.stdout + p.stderr)
        let heard = await p.waitForOutput("\"state\":\"heardOnMesh\"")
        XCTAssertTrue(heard, p.stdout + p.stderr)
        XCTAssertTrue(p.isRunning, "the lines were read while the process was still waiting")
        XCTAssertFalse(p.stdout.contains("\"summary\""))
        let status = await p.waitForExit(timeout: 20)
        XCTAssertEqual(status, 1, "no receipt: not delivered")
        let objects = try p.stdoutLines.map(jsonObject)
        XCTAssertNotNil(objects.last?["summary"])
    }

    // MARK: H3 watch --json receipt lines

    func testWatchJSONReportsReceiptEnvelopeIdsBothWays() async throws {
        let key = crewKey
        let cipher = CrewCipher(crewKey: key)
        let d = try makeDriver { $0.useCrew(key) }
        let p = try start([
            "watch", "--crew-file", try crewFile(), "--json", "--read-after", "0", "--port", d.slavePath,
            "--state-dir", try tempDirectory("state").path, "--duration", "40",
        ])
        let running = try await waitForStderr(p, "crew peer running")
        XCTAssertTrue(running, p.stderr)
        let friend = Fixtures.friendNodeNum
        let now = Int64(Date().timeIntervalSince1970 * 1000)

        // Received: a friend's receipts envelope for two of our texts, and one read.
        let batch = ReceiptBatch(
            sentAtMs: now,
            receipts: [
                Receipt(fromNode: Fixtures.ownNodeNum, msgId: 0x0123_4567_89ab_cdef),
                Receipt(fromNode: Fixtures.ownNodeNum, msgId: 0xff),
            ],
            reads: [Receipt(fromNode: Fixtures.ownNodeNum, msgId: 0x0123_4567_89ab_cdef)])
        await d.push([Fixtures.privateAppPacket(
            from: friend, id: 0x0900_0022, payload: try cipher.seal(.receipts(batch), fromNode: friend))])
        let gotReceived = await p.waitForOutput("\"direction\":\"received\"")
        XCTAssertTrue(gotReceived, p.stdout)

        // Sent: this Mac receipts and reads a friend's text.
        let text = try cipher.seal(.text(TextMessage(sentAtMs: now, text: "bench text")), fromNode: friend)
        let textId = try cipher.open(text, fromNode: friend).msgId
        await d.push([Fixtures.privateAppPacket(from: friend, id: 0x0900_0023, payload: text)])
        let sentOut = await d.waitFor(timeout: 15) { d.node.packetsReceived.contains { $0.decoded.portnum == .privateApp } }
        XCTAssertTrue(sentOut, "no receipts envelope reached the node")
        let gotSent = await p.waitForOutput("\"direction\":\"sent\"")
        XCTAssertTrue(gotSent, p.stdout)
        p.interrupt()
        let status = await p.waitForExit(timeout: 10)
        XCTAssertEqual(status, 0, p.stderr)

        let lines = try p.stdoutLines.map(jsonObject).filter { $0["event"] as? String == "receiptEnvelope" }
        let received = try XCTUnwrap(lines.first { $0["direction"] as? String == "received" })
        XCTAssertEqual(received["packetId"] as? Int, 0x0900_0022)
        XCTAssertEqual(received["receipts"] as? [String], ["0123456789abcdef", "00000000000000ff"])
        XCTAssertEqual(received["reads"] as? [String], ["0123456789abcdef"])
        XCTAssertEqual(received["from"] as? String, "!22220002")

        let sent = try XCTUnwrap(lines.first { $0["direction"] as? String == "sent" })
        let wirePacket = try XCTUnwrap(d.node.packetsReceived.last { $0.decoded.portnum == .privateApp })
        XCTAssertEqual(sent["packetId"] as? Int, Int(wirePacket.id))
        XCTAssertNotEqual(sent["packetId"] as? Int, 0)
        XCTAssertEqual(sent["reads"] as? [String], [DiagnosticMsgId(textId).description])
        XCTAssertEqual(sent["from"] as? String, "!11110001")
        // The existing count lines stay.
        let all = try p.stdoutLines.map(jsonObject)
        let counted = try XCTUnwrap(all.first { $0["event"] as? String == "receiptsReceived" })
        XCTAssertEqual(counted["receipts"] as? Int, 2)
        XCTAssertEqual(counted["reads"] as? Int, 1)
        XCTAssertTrue(all.contains { $0["event"] as? String == "receiptsSent" })
    }

    // MARK: F2 applied receipts

    /// `send-text --json` writes a `receiptsReceived` line (with the packetId) for a receipts envelope the
    /// engine applied, and none for a replayed copy of it (the bench report counts these as "applied").
    func testSendTextJSONWritesReceiptsReceivedWithPacketIdOnceNotForAReplay() async throws {
        let key = crewKey
        let cipher = CrewCipher(crewKey: key)
        let d = try makeDriver { $0.useCrew(key); $0.ackPolicy = .ackAll }
        let p = try start([
            "send-text", "hello", "--crew-file", try crewFile(), "--port", d.slavePath,
            "--state-dir", try tempDirectory("state").path, "--wait", "8", "--json",
        ])
        let queued = await p.waitForOutput("\"state\":\"queued\"")
        XCTAssertTrue(queued, p.stdout + p.stderr)
        let friend = Fixtures.friendNodeNum
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let batch = ReceiptBatch(
            sentAtMs: now,
            receipts: [Receipt(fromNode: Fixtures.ownNodeNum, msgId: 0x0123_4567_89ab_cdef)], reads: [])
        let payload = try cipher.seal(.receipts(batch), fromNode: friend)
        await d.push([Fixtures.privateAppPacket(from: friend, id: 0x0900_0031, payload: payload)])
        let first = await p.waitForOutput("\"event\":\"receiptsReceived\"")
        XCTAssertTrue(first, p.stdout + p.stderr)
        // The same envelope again under another packet id: the engine drops it as a replay.
        await d.push([Fixtures.privateAppPacket(from: friend, id: 0x0900_0032, payload: payload)])
        let status = await p.waitForExit(timeout: 20)
        XCTAssertNotNil(status)
        let lines = try p.stdoutLines.map(jsonObject).filter { $0["event"] as? String == "receiptsReceived" }
        XCTAssertEqual(lines.count, 1, p.stdout)
        XCTAssertEqual(lines.first?["packetId"] as? Int, 0x0900_0031)
    }

    func testReceiptsRequeuedJSONHasOnlyPacketId() {
        let d = CLIFormat.deliveryJSON(.receiptsRequeued(packetId: 7, receipts: 1, reads: 2), nowMs: 0)
        XCTAssertEqual(d["packetId"] as? Int, 7)
        XCTAssertNil(d["packet"])
    }

    /// Draft 10: the new `friendProfile` update has a line and a JSON object of its own.
    func testFriendProfileHasALineAndAJSONObject() {
        let update = DeliveryUpdate.friendProfile(owner: "uid-ann", displayName: "Ann", nodeNum: 0x51A0_1001, sentAtMs: 9)
        let line = CLIFormat.deliveryLine(update)
        XCTAssertTrue(line.hasPrefix("friend profile"), line)
        XCTAssertTrue(line.contains("Ann") && line.contains("uid-ann"), line)
        let d = CLIFormat.deliveryJSON(update, nowMs: 3)
        XCTAssertEqual(d["event"] as? String, "friendProfile")
        XCTAssertEqual(d["uid"] as? String, "uid-ann")
        XCTAssertEqual(d["displayName"] as? String, "Ann")
        XCTAssertEqual(d["sentAtMs"] as? Int64, 9)
        XCTAssertEqual(d["t"] as? Int64, 3)
    }

    /// Draft 10: an outbound event in `sent` prints its state name; `send-text` words it as "not confirmed".
    func testASentRecordPrintsItsStateAndSendTextDoesNotCallItDelivered() {
        let record = OutboundMessage(msgId: 4, text: "x", sentAtMs: 1, state: .sent, attempts: 2)
        XCTAssertTrue(CLIFormat.deliveryStateText(record).hasPrefix("sent (attempt 2)"), CLIFormat.deliveryStateText(record))
        XCTAssertEqual(CLIFormat.deliveryJSON(.record(.outbound(record)), nowMs: 0)["state"] as? String, "sent")
        XCTAssertTrue(CLISendTextCommand.sentNotDeliveredMessage.contains("not confirmed delivered"))
    }

    func testPacketLogWarnsOnceOnTheFirstFailedWrite() throws {
        // A read-only handle: every write fails.
        let url = try tempDirectory("readonly").appendingPathComponent("p.jsonl")
        try Data().write(to: url)
        let warnings = WarningBox()
        let log = CLIPacketLog(
            handle: try FileHandle(forReadingFrom: url), warn: { message in warnings.append(message) })
        log.append("{}")
        log.append("{}")
        let got = warnings.items
        XCTAssertEqual(got.count, 1, "\(got)")
        XCTAssertTrue(got.first?.contains("--log-packets") == true, "\(got)")
    }

    // MARK: H5 --log-packets

    func testLogPacketsWritesOneLinePerPacketIncludingOnesItCannotOpenAndNeverABody() async throws {
        let key = crewKey
        let d = try makeDriver { $0.useCrew(key); $0.ackPolicy = .ackAll }
        let log = try tempDirectory("log").appendingPathComponent("packets.jsonl")
        let p = try start([
            "send-text", "hello", "--crew-file", try crewFile(), "--port", d.slavePath,
            "--state-dir", try tempDirectory("state").path, "--wait", "8", "--json", "--log-packets", log.path,
        ])
        let queued = await p.waitForOutput("\"state\":\"queued\"")
        XCTAssertTrue(queued, p.stdout + p.stderr)
        await d.push([
            // On the crew port but not an envelope of this crew (garbage), with signal data.
            Fixtures.privateAppPacket(from: 0x4444_0004, id: 0x0A00_0001, payload: Data(repeating: 0x5A, count: 40), rxSnr: -3.5, rxRssi: -101),
            Fixtures.textPacket(text: "secret words"),
        ])
        let wrote = await d.waitFor(timeout: 15) {
            ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").count >= 2
        }
        XCTAssertTrue(wrote, (try? String(contentsOf: log, encoding: .utf8)) ?? "no file")
        p.interrupt()
        _ = await p.waitForExit(timeout: 15)

        let text = try String(contentsOf: log, encoding: .utf8)
        XCTAssertFalse(text.contains("secret words"), "no text body in the log")
        let objects = try text.split(separator: "\n").map { try jsonObject(String($0)) }
        let garbage = try XCTUnwrap(objects.first { $0["id"] as? Int == 0x0A00_0001 })
        XCTAssertEqual(garbage["event"] as? String, "packet")
        XCTAssertEqual(garbage["from"] as? String, "!44440004")
        XCTAssertEqual(garbage["port"] as? String, "PRIVATE_APP")
        XCTAssertEqual(garbage["hops"] as? Int, 1)
        XCTAssertEqual(garbage["snr"] as? Double, -3.5)
        XCTAssertEqual(garbage["rssi"] as? Int, -101)
        XCTAssertEqual(garbage["payloadBytes"] as? Int, 40)
        XCTAssertNotNil(garbage["t"] as? Int)
        XCTAssertNil(garbage["summary"], "a summary could hold a body")
        XCTAssertEqual(objects.filter { $0["port"] as? String == "TEXT_MESSAGE_APP" }.count, 1)
        let attributes = try FileManager.default.attributesOfItem(atPath: log.path)
        XCTAssertEqual((attributes[.posixPermissions] as? Int).map { $0 & 0o777 }, 0o600)
    }

    func testLogPacketsAppendsToAnExistingFile() async throws {
        let key = crewKey
        let d = try makeDriver { $0.useCrew(key); $0.ackPolicy = .ackAll }
        let log = try tempDirectory("log").appendingPathComponent("packets.jsonl")
        try "{\"earlier\":true}\n".write(to: log, atomically: true, encoding: .utf8)
        let p = try start([
            "send-text", "hello", "--crew-file", try crewFile(), "--port", d.slavePath,
            "--state-dir", try tempDirectory("state").path, "--wait", "5", "--log-packets", log.path,
        ])
        let queued = await p.waitForOutput("queued")
        XCTAssertTrue(queued, p.stdout + p.stderr)
        await d.push([Fixtures.privateAppPacket(id: 0x0A00_0002)])
        let wrote = await d.waitFor(timeout: 15) {
            ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").count >= 2
        }
        XCTAssertTrue(wrote)
        p.interrupt()
        _ = await p.waitForExit(timeout: 15)
        XCTAssertEqual(try String(contentsOf: log, encoding: .utf8).split(separator: "\n").first, "{\"earlier\":true}")
    }

    func testUnwritableLogPathFailsBeforeAnythingIsConnectedOrSent() async throws {
        let key = crewKey
        let d = try makeDriver { $0.useCrew(key); $0.ackPolicy = .ackAll }
        let bad = try tempDirectory("none").appendingPathComponent("missing-dir/packets.jsonl").path
        for extra in [["--crew-file", try crewFile()], []] {
            let r = try await cliRun(["send-text", "hello", "--port", d.slavePath, "--log-packets", bad] + extra)
            XCTAssertEqual(r.status, 1, r.stderr)
            XCTAssertTrue(r.stderr.contains("cannot write --log-packets file"), r.stderr)
            XCTAssertTrue(r.stderr.contains(bad), r.stderr)
            XCTAssertTrue(d.node.packetsReceived.isEmpty, "nothing was sent")
            XCTAssertTrue(d.node.wantConfigNonces.isEmpty, "the node was not even connected")
        }
    }

    /// A2: with a repeat knob the engine's second copy is its own `sent` line, flagged `repeat`.
    func testWatchJSONSentLinesCarryRepeatForTheExtraCopyAndTheKnobWarns() async throws {
        let key = crewKey
        let cipher = CrewCipher(crewKey: key)
        let d = try makeDriver { $0.useCrew(key) }
        let p = try start([
            "watch", "--crew-file", try crewFile(), "--json", "--port", d.slavePath,
            "--state-dir", try tempDirectory("state").path, "--duration", "40",
            "--receipt-repeat-after-ms", "500", "--receipt-priority", "high",
        ])
        let running = try await waitForStderr(p, "crew peer running")
        XCTAssertTrue(running, p.stderr)
        XCTAssertTrue(p.stderr.contains("--receipt-* flags are development/bench knobs"), p.stderr)
        let friend = Fixtures.friendNodeNum
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let text = try cipher.seal(.text(TextMessage(sentAtMs: now, text: "repeat me")), fromNode: friend)
        await d.push([Fixtures.privateAppPacket(from: friend, id: 0x0900_0031, payload: text)])
        let twice = await d.waitFor(timeout: 20) {
            p.stdoutLines.filter { $0.contains("\"direction\":\"sent\"") }.count >= 2
        }
        XCTAssertTrue(twice, p.stdout)
        p.interrupt()
        _ = await p.waitForExit(timeout: 10)
        let sent = try p.stdoutLines.map(jsonObject).filter { $0["direction"] as? String == "sent" }
        XCTAssertNil(sent[0]["repeat"])
        XCTAssertEqual(sent[1]["repeat"] as? Bool, true)
        XCTAssertEqual(sent[0]["receipts"] as? [String], sent[1]["receipts"] as? [String])
        XCTAssertNotEqual(sent[0]["packetId"] as? Int, sent[1]["packetId"] as? Int)
    }
}
