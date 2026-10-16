import Foundation
import MeshProto
import XCTest

@testable import MeshKit

/// `meshctl` as a subprocess against a scripted node on a pseudo-terminal.
/// Only ptys are opened: never a real `/dev/cu.*` or `/dev/tty.*` device.
final class CLIEndToEndTests: XCTestCase {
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

    /// A fresh pty and node per CLI run: the CLI takes the port exclusively (TIOCEXCL).
    private func makeDriver(_ configure: (MockNode) -> Void = { _ in }) throws -> CLINodeDriver {
        let node = MockNode()
        configure(node)
        let driver = try CLINodeDriver(node: node)
        driver.start()
        drivers.append(driver)
        return driver
    }

    private func start(_ arguments: [String], env: [String: String] = [:]) throws -> CLIProcess {
        let p = try CLIProcess(arguments, env: env)
        processes.append(p)
        return p
    }

    private func tempDirectory(_ name: String) -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("meshctl-test-\(name)-\(UUID().uuidString)", isDirectory: true)
        directories.append(url)
        return url
    }

    private func jsonObject(_ line: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any], line)
    }

    private var crewKey: CrewKey {
        try! CrewKey(bytes: Data((0..<32).map { UInt8($0 &* 3 &+ 1) }))
    }

    private func crewQR() throws -> String {
        try CrewInvite(crewKey: crewKey, crewName: "Test Crew").encoded()
    }

    /// The crew link in a file, the way it is meant to be passed (`--crew` warns).
    private func crewFile() throws -> String {
        let dir = tempDirectory("crew-link")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("crew.txt")
        try crewQR().write(to: file, atomically: true, encoding: .utf8)
        return file.path
    }

    // MARK: nodes

    func testNodesJSONPrintsMyNodeAndNodeDB() async throws {
        let d = try makeDriver {
            $0.ownBatteryLevel = 77
            $0.ownPosition = Fixtures.position()
            $0.nodeCount = 3
        }
        let r = try await cliRun(["nodes", "--port", d.slavePath, "--json"])
        XCTAssertEqual(r.status, 0, r.stderr)
        let lines = r.stdout.split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.count, 1, "one JSON object")
        let json = try jsonObject(lines[0])
        let me = try XCTUnwrap(json["myNode"] as? [String: Any])
        XCTAssertEqual(me["num"] as? Int, Int(Fixtures.ownNodeNum))
        XCTAssertEqual(me["id"] as? String, "!11110001")
        let nodes = try XCTUnwrap(json["nodes"] as? [[String: Any]])
        XCTAssertEqual(nodes.count, 4)
        let mine = try XCTUnwrap(nodes.first { $0["isMe"] as? Bool == true })
        XCTAssertEqual(mine["num"] as? Int, Int(Fixtures.ownNodeNum))
        XCTAssertEqual(mine["batteryLevel"] as? Int, 77)
        XCTAssertEqual(try XCTUnwrap(mine["lat"] as? Double), 37.422, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(mine["lng"] as? Double), -122.084, accuracy: 1e-6)
        let friend = try XCTUnwrap(nodes.first { $0["num"] as? Int == 0x3000_0001 })
        XCTAssertEqual(friend["id"] as? String, "!30000001")
        XCTAssertEqual(friend["hopsAway"] as? Int, 0)
        XCTAssertEqual(friend["snr"] as? Double, 6.5)
        XCTAssertNotNil(friend["lastHeardMs"])
        let channels = try XCTUnwrap(json["channels"] as? [[String: Any]])
        XCTAssertEqual(channels.count, 8)
        XCTAssertEqual(channels.first?["name"] as? String, "crew")

        // It asked for the config once and left the node alone otherwise.
        XCTAssertEqual(d.node.wantConfigNonces.count, 1)
    }

    func testNodesTablePicksTheOnlyPortAutomatically() async throws {
        let d = try makeDriver { $0.nodeCount = 2 }
        let r = try await cliRun(["nodes"], env: ["MESHCTL_AUTO_PORTS": d.slavePath])
        XCTAssertEqual(r.status, 0, r.stderr)
        XCTAssertTrue(r.stderr.contains("using \(d.slavePath)"), r.stderr)
        let lines = r.stdout.split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.count, 2 + 1 + 3, r.stdout)
        XCTAssertTrue(lines[0].contains("my node: !11110001"), lines[0])
        XCTAssertTrue(lines[1].hasPrefix("3 nodes"), lines[1])
        let header = lines[2]
        for column in ["NUM", "ID", "LONG", "SHORT", "HW", "BATT", "LAT", "LNG", "HOPS", "SNR", "HEARD"] {
            XCTAssertTrue(header.contains(column), header)
        }
        let rows = Array(lines[3...])
        XCTAssertTrue(rows.contains { $0.hasPrefix("*") && $0.contains("0x11110001") && $0.contains("Mock Own") }, r.stdout)
        XCTAssertTrue(rows.contains { $0.contains("0x30000001") && $0.contains("!30000001") }, r.stdout)
        XCTAssertTrue(rows.allSatisfy { $0.contains("TBEAM") }, r.stdout)
    }

    func testNodesWithoutHandshakeTimesOut() async throws {
        let d = try makeDriver { $0.neverComplete = true }
        let started = Date()
        let r = try await cliRun(["nodes", "--port", d.slavePath, "--timeout", "1"])
        XCTAssertEqual(r.status, 1)
        XCTAssertTrue(r.stderr.contains("no completed handshake within 1s"), r.stderr)
        XCTAssertTrue(r.stderr.contains("handshaking"), r.stderr)
        XCTAssertEqual(r.stdout, "")
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
    }

    // MARK: send-text (plain)

    func testSendTextBroadcastWithAck() async throws {
        let d = try makeDriver { $0.ackPolicy = .ackAll }
        let r = try await cliRun(["send-text", "hello mesh", "--port", d.slavePath, "--wait-ack", "5"])
        XCTAssertEqual(r.status, 0, r.stderr)

        let packets = d.node.packetsReceived
        XCTAssertEqual(packets.count, 1)
        let p = try XCTUnwrap(packets.first)
        XCTAssertEqual(p.to, MeshKit.broadcastNode)
        XCTAssertEqual(p.channel, 0)
        XCTAssertTrue(p.wantAck)
        XCTAssertEqual(p.decoded.portnum, .textMessageApp)
        XCTAssertEqual(String(decoding: p.decoded.payload, as: UTF8.self), "hello mesh")

        XCTAssertTrue(r.stdout.contains("sent packet id " + String(format: "0x%08x", p.id)), r.stdout)
        let handed = try XCTUnwrap(r.stdout.range(of: "handedToNode"))
        let heard = try XCTUnwrap(r.stdout.range(of: "heardOnMesh"))
        XCTAssertLessThan(handed.lowerBound, heard.lowerBound)
    }

    func testSendTextUnicastOnAChannel() async throws {
        let d = try makeDriver { $0.ackPolicy = .ackAll }
        let r = try await cliRun(
            ["send-text", "--channel", "2", "psst", "--to", "!22220002", "--port", d.slavePath, "--wait-ack", "5"])
        XCTAssertEqual(r.status, 0, r.stderr)
        let p = try XCTUnwrap(d.node.packetsReceived.first)
        XCTAssertEqual(p.to, Fixtures.friendNodeNum)
        XCTAssertEqual(p.channel, 2)
        XCTAssertTrue(r.stdout.contains("to !22220002 on channel 2"), r.stdout)

        // The same destination as a decimal node number.
        let d2 = try makeDriver { $0.ackPolicy = .ackAll }
        let r2 = try await cliRun(["send-text", "x", "--to", String(Fixtures.friendNodeNum), "--port", d2.slavePath])
        XCTAssertEqual(r2.status, 0, r2.stderr)
        XCTAssertEqual(d2.node.packetsReceived.first?.to, Fixtures.friendNodeNum)
    }

    func testSendTextDirectLimitDependsOnWhetherTheNodeIsOurOwn() async throws {
        // Spec 6.3: 233 bytes to our own node, 219 to any other.
        let own = try makeDriver()
        let r = try await cliRun(
            ["send-text", String(repeating: "a", count: 230), "--to", String(Fixtures.ownNodeNum), "--port", own.slavePath])
        XCTAssertEqual(r.status, 0, r.stderr)
        XCTAssertEqual(own.node.packetsReceived.first?.decoded.payload.count, 230)

        let other = try makeDriver()
        let r2 = try await cliRun(
            ["send-text", String(repeating: "a", count: 220), "--to", String(Fixtures.friendNodeNum), "--port", other.slavePath])
        XCTAssertEqual(r2.status, 1)
        XCTAssertTrue(r2.stderr.contains("220 UTF-8 bytes") && r2.stderr.contains("at most 219 in a direct"), r2.stderr)
        XCTAssertTrue(other.node.packetsReceived.filter { $0.decoded.portnum == .textMessageApp }.isEmpty)
    }

    func testSendTextHandedToNodeIsEnoughWithoutWaitAck() async throws {
        let d = try makeDriver()
        let r = try await cliRun(["send-text", "quiet", "--port", d.slavePath])
        XCTAssertEqual(r.status, 0, r.stderr)
        XCTAssertTrue(r.stdout.contains("handedToNode"), r.stdout)
        XCTAssertFalse(r.stdout.contains("heardOnMesh"), r.stdout)
    }

    func testSendTextWithoutAckFailsWhenAckWasRequested() async throws {
        let d = try makeDriver()  // ack policy .none: nobody relays
        let began = Date()
        let r = try await cliRun(["send-text", "anyone?", "--port", d.slavePath, "--wait-ack", "1"])
        XCTAssertEqual(r.status, 1)
        XCTAssertLessThan(Date().timeIntervalSince(began), 5, "the ack window is 1 s, not the hand-off wait")
        XCTAssertTrue(r.stdout.contains("handedToNode"), r.stdout)
        XCTAssertTrue(r.stderr.contains("no mesh ack within 1s"), r.stderr)
    }

    func testSendTextRejectedByNodeExitsOne() async throws {
        let d = try makeDriver { $0.rejectWith = 3 }
        let r = try await cliRun(["send-text", "no room", "--port", d.slavePath])
        XCTAssertEqual(r.status, 1)
        XCTAssertTrue(r.stdout.contains("rejectedByNode (code 3)"), r.stdout)
    }

    func testSendTextRoutingFailureExitsOne() async throws {
        let d = try makeDriver { $0.ackPolicy = .failAll(.maxRetransmit) }
        let r = try await cliRun(["send-text", "lost", "--port", d.slavePath, "--wait-ack", "5"])
        XCTAssertEqual(r.status, 1)
        XCTAssertTrue(r.stdout.contains("failed: MAX_RETRANSMIT"), r.stdout)
    }

    func testSendTextTooLargeFromTheNodeExitsOne() async throws {
        let d = try makeDriver { $0.broadcastPayloadLimit = 5 }
        // The mock's QueueStatus comes first, so only a routing wait sees the TOO_LARGE.
        let r = try await cliRun(["send-text", "longer than five", "--port", d.slavePath, "--wait-ack", "5"])
        XCTAssertEqual(r.status, 1)
        XCTAssertTrue(r.stdout.contains("tooLarge (the node refused the packet as too large"), r.stdout)
    }

    func testCrewSendFailsTooLargeAtOnceOnASmallerNode() async throws {
        let key = crewKey
        let d = try makeDriver {
            $0.useCrew(key)
            $0.broadcastPayloadLimit = 100
        }
        let began = Date()
        let r = try await cliRun([
            "send-text", String(repeating: "x", count: 120), "--crew-file", try crewFile(), "--port", d.slavePath,
            "--state-dir", tempDirectory("crew-too-large").path, "--wait", "15",
        ])
        XCTAssertEqual(r.status, 1)
        XCTAssertLessThan(Date().timeIntervalSince(began), 10, "it fails at once, it does not wait out --wait")
        XCTAssertTrue(r.stdout.contains("failed (attempt 1) [tooLarge]"), r.stdout)
        XCTAssertTrue(r.stderr.contains("delivery failed (tooLarge)"), r.stderr)
        XCTAssertEqual(d.node.packetsReceived.filter { $0.decoded.portnum == .privateApp }.count, 1)
    }

    // MARK: send-text --crew

    /// A crew peer that acknowledges every crew text the CLI sends with a receipt.
    private func receiptPeer(cipher: CrewCipher) -> @Sendable (ToRadio) -> [FromRadio] {
        let counter = CLIPacketCounter(0x0900_0000)
        return { toRadio in
            guard case .packet(let packet)? = toRadio.payloadVariant,
                  case .decoded(let data)? = packet.payloadVariant,
                  data.portnum == .privateApp,
                  let opened = try? cipher.open(data.payload, fromNode: Fixtures.ownNodeNum),
                  case .text = opened.body else { return [] }
            let batch = ReceiptBatch(
                sentAtMs: Int64(Date().timeIntervalSince1970 * 1000),
                receipts: [Receipt(fromNode: Fixtures.ownNodeNum, msgId: opened.msgId)])
            let sealed = try! cipher.seal(.receipts(batch), fromNode: Fixtures.friendNodeNum)
            return [Fixtures.privateAppPacket(from: Fixtures.friendNodeNum, id: counter.next(), payload: sealed)]
        }
    }

    func testCrewSendReachesDelivered() async throws {
        let key = crewKey
        let d = try makeDriver {
            $0.ackPolicy = .ackAll
            $0.useCrew(key)
        }
        d.setPeer(receiptPeer(cipher: CrewCipher(crewKey: key)))
        let state = tempDirectory("crew-send")
        let r = try await cliRun([
            "send-text", "hi crew", "--crew-file", try crewFile(), "--port", d.slavePath, "--state-dir", state.path,
            "--wait", "15",
        ])
        XCTAssertEqual(r.status, 0, r.stderr)
        XCTAssertFalse(r.stderr.contains("warning"), r.stderr)
        XCTAssertTrue(r.stdout.contains("queued"), r.stdout)
        // The receipt arrives on the inbound stream, the node's results on the sender's: either can
        // win, so handedToNode and heardOnMesh may be skipped (a state never goes back); handedToNode
        // is only ever shown before delivered.
        let delivered = r.stdout.range(of: "delivered (attempt 1) to !22220002")
        XCTAssertNotNil(delivered, "missing delivered in \(r.stdout)")
        if let handed = r.stdout.range(of: "handedToNode"), let delivered {
            XCTAssertLessThan(handed.lowerBound, delivered.lowerBound, r.stdout)
        }
        // Each transition is a timestamped line.
        let transitions = r.stdout.split(separator: "\n").filter { $0.hasPrefix("[") }
        XCTAssertGreaterThanOrEqual(transitions.count, 2, r.stdout)

        // One PRIVATE_APP envelope, broadcast, wantAck, on the crew channel; no plaintext on the wire.
        let packets = d.node.packetsReceived.filter { $0.decoded.portnum == .privateApp }
        let sent = try XCTUnwrap(packets.first)
        XCTAssertEqual(sent.to, MeshKit.broadcastNode)
        XCTAssertEqual(sent.channel, 0)
        XCTAssertTrue(sent.wantAck)
        XCTAssertFalse(String(decoding: sent.decoded.payload, as: UTF8.self).contains("hi crew"))

        // The delivery state was persisted in --state-dir.
        let snapshot = try await FileDeliveryStore(url: state.appendingPathComponent("delivery.json")).load()
        let record = try XCTUnwrap(snapshot?.outbound.first)
        XCTAssertEqual(record.text, "hi crew")
        XCTAssertEqual(record.state, .delivered)
        XCTAssertEqual(record.deliveredTo, [Fixtures.friendNodeNum])
    }

    func testCrewSendWithReplyToSealsTheReference() async throws {
        let key = crewKey
        let d = try makeDriver {
            $0.ackPolicy = .ackAll
            $0.useCrew(key)
        }
        d.setPeer(receiptPeer(cipher: CrewCipher(crewKey: key)))
        let r = try await cliRun([
            "send-text", "agreed", "--reply-to", "!22220002:00000000000000a1", "--crew-file", try crewFile(),
            "--port", d.slavePath, "--state-dir", tempDirectory("crew-reply").path, "--wait", "15",
        ])
        XCTAssertEqual(r.status, 0, r.stderr)
        let packet = try XCTUnwrap(d.node.packetsReceived.first { $0.decoded.portnum == .privateApp })
        let opened = try CrewCipher(crewKey: key).open(packet.decoded.payload, fromNode: Fixtures.ownNodeNum)
        guard case .text(let body) = opened.body else { return XCTFail("\(opened.body)") }
        XCTAssertEqual(body.text, "agreed")
        XCTAssertEqual(body.replyTo, Receipt(fromNode: 0x2222_0002, msgId: 0xa1))
    }

    /// `watch --read-after 0` marks every accepted text read at once, so the pending receipt
    /// becomes a read entry: one envelope with `reads` and no `receipts`. The reply and the
    /// receipts of a friend are shown with their references, never with the text of the envelope.
    func testWatchReadAfterSendsOneEnvelopeCarryingTheReceiptAndTheReadAndShowsReferences() async throws {
        let key = crewKey
        let cipher = CrewCipher(crewKey: key)
        let d = try makeDriver { $0.useCrew(key) }
        let p = try start([
            "watch", "--crew-file", try crewFile(), "--read-after", "0", "--port", d.slavePath,
            "--state-dir", tempDirectory("crew-read").path, "--duration", "30",
        ])
        let up = await p.waitForOutput("state ready")
        XCTAssertTrue(up, p.stdout + p.stderr)
        let running = try await waitForStderr(p, "crew peer running")
        XCTAssertTrue(running, p.stderr)

        let friend = Fixtures.friendNodeNum
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let ref = Receipt(fromNode: Fixtures.ownNodeNum, msgId: 0x0000_0000_0000_00a1)
        let reply = try cipher.seal(.text(TextMessage(sentAtMs: now, text: "see you", replyTo: ref)), fromNode: friend)
        let replyId = try cipher.open(reply, fromNode: friend).msgId
        let acks = try cipher.seal(.receipts(ReceiptBatch(
            sentAtMs: now, receipts: [Receipt(fromNode: 0xAA, msgId: 0x10)], reads: [Receipt(fromNode: 0xBB, msgId: 0x20)])),
            fromNode: friend)
        await d.push([
            Fixtures.privateAppPacket(from: friend, id: 0x0900_0001, payload: reply),
            Fixtures.privateAppPacket(from: friend, id: 0x0900_0002, payload: acks),
        ])
        let readLine = String(format: "marked read 0x%016llx", replyId)
        for fragment in [
            "crew text from !22220002 msg " + String(format: "0x%016llx", replyId) + " reply_to !11110001:00000000000000a1",
            "text from !22220002 (msg " + String(format: "0x%016llx", replyId) + ") \"see you\" reply_to !11110001:00000000000000a1",
            "crew receipts from !22220002 receipt !000000aa:0000000000000010, read !000000bb:0000000000000020",
            readLine,
        ] {
            let found = await p.waitForOutput(fragment)
            XCTAssertTrue(found, "missing '\(fragment)' in:\n\(p.stdout)")
        }

        let sent = await d.waitFor(timeout: 12) { d.node.packetsReceived.contains { $0.decoded.portnum == .privateApp } }
        XCTAssertTrue(sent, "no receipts envelope reached the node")
        p.interrupt()
        let exitStatus = await p.waitForExit(timeout: 10)
        XCTAssertEqual(exitStatus, 0, p.stderr)
        let envelopes = d.node.packetsReceived.filter { $0.decoded.portnum == .privateApp }
        XCTAssertEqual(envelopes.count, 1)
        let opened = try cipher.open(try XCTUnwrap(envelopes.first).decoded.payload, fromNode: Fixtures.ownNodeNum)
        guard case .receipts(let batch) = opened.body else { return XCTFail("\(opened.body)") }
        // The read met the pending receipt: the pair is in both lists of the one envelope.
        XCTAssertEqual(batch.receipts, [Receipt(fromNode: friend, msgId: replyId)])
        XCTAssertEqual(batch.reads, [Receipt(fromNode: friend, msgId: replyId)])
        XCTAssertFalse(p.stdout.contains("crew member heard"), "member bookkeeping is not printed")
    }

    /// `--json` is one JSON object per line: the read-after confirmation is an object too, and is
    /// printed once, for the read that was queued.
    func testWatchJsonReadAfterWritesOnlyJSONLinesAndOneMarkedReadObject() async throws {
        let key = crewKey
        let cipher = CrewCipher(crewKey: key)
        let d = try makeDriver { $0.useCrew(key) }
        let p = try start([
            "watch", "--crew-file", try crewFile(), "--json", "--read-after", "0", "--port", d.slavePath,
            "--state-dir", tempDirectory("crew-read-json").path, "--duration", "30",
        ])
        let running = try await waitForStderr(p, "crew peer running")
        XCTAssertTrue(running, p.stderr)

        let friend = Fixtures.friendNodeNum
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let text = try cipher.seal(.text(TextMessage(sentAtMs: now, text: "json read")), fromNode: friend)
        let textId = try cipher.open(text, fromNode: friend).msgId
        await d.push([Fixtures.privateAppPacket(from: friend, id: 0x0900_0011, payload: text)])
        let marked = await p.waitForOutput("\"event\":\"markedRead\"")
        XCTAssertTrue(marked, p.stdout)
        let sent = await d.waitFor(timeout: 12) { d.node.packetsReceived.contains { $0.decoded.portnum == .privateApp } }
        XCTAssertTrue(sent, "no receipts envelope reached the node")
        p.interrupt()
        let exitStatus = await p.waitForExit(timeout: 10)
        XCTAssertEqual(exitStatus, 0, p.stderr)

        let objects = try p.stdoutLines.map(jsonObject)
        let markers = objects.filter { $0["event"] as? String == "markedRead" }
        XCTAssertEqual(markers.count, 1)
        XCTAssertEqual(markers.first?["msgId"] as? String, String(format: "0x%016llx", textId))
        XCTAssertEqual(markers.first?["from"] as? String, "!22220002")
        XCTAssertNil(objects.first { $0["event"] as? String == "memberHeard" }, "bookkeeping is not printed")
        XCTAssertFalse(p.stdout.contains("marked read"), "no plain text in the JSON stream")
    }

    /// Spec 13.5: a node whose channel 0 is not this crew's gets nothing from a crew send.
    func testCrewSendToANodeThatIsNotThisCrewsIsRefusedAndWritesNothing() async throws {
        let d = try makeDriver { $0.ackPolicy = .ackAll }  // channel 0 is called "crew", not fm<keyId>
        let state = tempDirectory("crew-noreceipt")
        let r = try await cliRun([
            "send-text", "anyone", "--crew-file", try crewFile(), "--port", d.slavePath, "--state-dir", state.path,
            "--wait", "2",
        ])
        XCTAssertEqual(r.status, 1)
        XCTAssertTrue(r.stderr.contains("error: the node is not configured for this crew"), r.stderr)
        XCTAssertTrue(r.stderr.contains("nothing was sent"), r.stderr)
        XCTAssertFalse(r.stdout.contains("queued"), r.stdout)
        XCTAssertTrue(d.node.packetsReceived.isEmpty, "nothing may reach the node")
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: state.appendingPathComponent("delivery.json").path),
            "nothing was queued")
    }

    /// A slot 0 with the crew's name and PSK that is not PRIMARY does not match (N12).
    func testCrewSendToASlot0ThatIsCrewNamedButNotPrimaryIsRefused() async throws {
        let key = crewKey
        let d = try makeDriver {
            $0.useCrew(key)
            $0.ackPolicy = .ackAll
            $0.emulatesAdmin = true
            var fw = MockFirmware.factory()
            NodeConfigStep.apply(
                NodeConfigChannelWrite(index: 0, role: .secondary, name: key.channelName, psk: key.channelPSK, positionPrecision: 32),
                to: &fw.channels[0])
            $0.firmware = fw
        }
        let r = try await cliRun([
            "send-text", "anyone", "--crew-file", try crewFile(), "--port", d.slavePath,
            "--state-dir", tempDirectory("crew-secondary").path, "--wait", "2",
        ])
        XCTAssertEqual(r.status, 1)
        XCTAssertTrue(r.stderr.contains("not configured for this crew"), r.stderr)
        XCTAssertTrue(d.node.packetsReceived.isEmpty)
    }

    /// No crew, no gate: the plain text goes out, and the command says so.
    func testPlainSendTextWarnsThatItIsNotGated() async throws {
        let d = try makeDriver()
        let r = try await cliRun(["send-text", "plain", "--port", d.slavePath, "--wait-ack", "0"])
        XCTAssertEqual(r.status, 0, r.stderr)
        XCTAssertTrue(r.stderr.contains("warning: no --crew-file, so the send gate is off"), r.stderr)
        XCTAssertEqual(d.node.packetsReceived.count, 1)
    }

    /// A node that never answers a PRIVATE_APP write: the text stays `queued` for the whole wait.
    private func silentOnEnvelopes(_ d: CLINodeDriver) {
        let node = d.node
        d.setResponder { toRadio in
            if case .packet(let packet)? = toRadio.payloadVariant, case .decoded(let data)? = packet.payloadVariant,
               data.portnum == .privateApp { return [] }
            return node.respond(to: toRadio)
        }
    }

    /// The node still matches at the end: the wait simply ran out.
    func testCrewSendThatIsNotAnsweredReportsNotDeliveredWithinTheWait() async throws {
        let d = try makeDriver { $0.useCrew(self.crewKey) }
        silentOnEnvelopes(d)
        let r = try await cliRun([
            "send-text", "unanswered", "--crew-file", try crewFile(), "--port", d.slavePath,
            "--state-dir", tempDirectory("crew-unanswered").path, "--wait", "3",
        ])
        XCTAssertEqual(r.status, 1, r.stderr)
        XCTAssertTrue(r.stderr.contains("error: not delivered within 3s (state: queued)"), r.stderr)
        XCTAssertFalse(r.stderr.contains("not configured for this crew"), r.stderr)
    }

    /// The node changed under a queued text: the command says the gate holds it, not that time ran out.
    func testCrewSendQueuedOnANodeReconfiguredUnderItReportsNotConfiguredForCrew() async throws {
        let d = try makeDriver { $0.useCrew(self.crewKey) }
        silentOnEnvelopes(d)
        let p = try start([
            "send-text", "held", "--crew-file", try crewFile(), "--port", d.slavePath,
            "--state-dir", tempDirectory("crew-reconfigured").path, "--wait", "6",
        ])
        let queued = await p.waitForOutput("queued")
        XCTAssertTrue(queued, p.stdout + p.stderr)
        d.node.configure { $0.crewChannelName = "someone-else" }
        await d.push([Fixtures.rebooted()])
        let status = await p.waitForExit(timeout: 20)
        XCTAssertEqual(status, 1, p.stderr)
        XCTAssertTrue(p.stderr.contains("error: the node is not configured for this crew"), p.stderr)
        XCTAssertTrue(p.stderr.contains("(state: queued)"), p.stderr)
        XCTAssertFalse(p.stderr.contains("not delivered within"), p.stderr)
    }

    /// Two engines on one state file overwrite each other (and could seal one nonce twice).
    func testCrewSendRefusesAStateDirectoryInUse() async throws {
        let d = try makeDriver { $0.useCrew(self.crewKey) }
        let state = tempDirectory("crew-locked")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        let fd = open(state.appendingPathComponent("lock").path, O_CREAT | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(fd, 0)
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        defer { close(fd) }
        let r = try await cliRun([
            "send-text", "hi", "--crew-file", try crewFile(), "--port", d.slavePath, "--state-dir", state.path,
            "--wait", "2",
        ])
        XCTAssertEqual(r.status, 1, r.stderr)
        XCTAssertTrue(r.stderr.contains("another meshctl is using"), r.stderr)
        XCTAssertFalse(FileManager.default.fileExists(atPath: state.appendingPathComponent("delivery.json").path))
        XCTAssertTrue(d.node.packetsReceived.filter { $0.decoded.portnum == .privateApp }.isEmpty)
    }

    // MARK: watch

    private static let stampedLine = try! NSRegularExpression(pattern: #"^\[\d\d:\d\d:\d\d\.\d{3}\] "#)

    func testWatchPrintsEveryEventForTheDuration() async throws {
        let d = try makeDriver { $0.nodeCount = 2 }
        let began = Date()
        let p = try start(["watch", "--port", d.slavePath, "--duration", "3"])
        let ready = await p.waitForOutput("state ready (!11110001)")
        XCTAssertTrue(ready, p.stdout + p.stderr)

        let friend = Fixtures.friendNodeNum
        await d.push([
            Fixtures.textPacket(from: friend, text: "hello from friend"),
            Fixtures.positionPacket(from: friend),
            Fixtures.nodeInfoPacket(from: friend, longName: "Friendly", shortName: "FRND"),
            Fixtures.telemetryPacket(from: friend, batteryLevel: 55),
            Fixtures.privateAppPacket(from: friend),
        ])
        let sawAll = await p.waitForOutput("deadbeef")
        XCTAssertTrue(sawAll, p.stdout)
        await d.pushDebugText("INFO | booted fine")

        let status = await p.waitForExit(timeout: 15)
        XCTAssertEqual(status, 0, p.stderr)
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(began), 2.5, "it must run for the duration")
        let out = p.stdout
        for fragment in [
            "state connecting", "state handshaking", "handshake complete: my node: !11110001",
            "nodes reloaded: 3 nodes",
            "packet TEXT_MESSAGE_APP from !22220002 to broadcast", "text \"hello from friend\"", "hops=1", "snr=5.5",
            "packet POSITION_APP", "position 37.42200, -122.08400 alt 12m",
            "packet NODEINFO_APP", "nodeinfo long \"Friendly\" short \"FRND\"",
            "packet TELEMETRY_APP", "telemetry battery 55% 4.05V",
            "packet PRIVATE_APP", "4 bytes deadbeef",
            "node updated !22220002",
        ] {
            XCTAssertTrue(out.contains(fragment), "missing '\(fragment)' in:\n\(out)")
        }
        XCTAssertFalse(out.contains("booted fine"), "node debug text needs --debug")
        for line in p.stdoutLines {
            let range = NSRange(line.startIndex..., in: line)
            XCTAssertNotNil(Self.stampedLine.firstMatch(in: line, range: range), "no timestamp: \(line)")
        }
    }

    func testWatchJSONAndDebug() async throws {
        let d = try makeDriver()
        let p = try start(["watch", "--port", d.slavePath, "--json", "--debug", "--duration", "3"])
        let ready = await p.waitForOutput("\"state\":\"ready (!11110001)\"")
        XCTAssertTrue(ready, p.stdout + p.stderr)
        await d.push([Fixtures.textPacket(text: "json hello"), Fixtures.privateAppPacket()])
        await d.pushDebugText("INFO | booted fine")
        let seen = await p.waitForOutput("booted fine")
        XCTAssertTrue(seen, p.stdout)
        let exitStatus = await p.waitForExit(timeout: 15)
        XCTAssertEqual(exitStatus, 0, p.stderr)

        let objects = try p.stdoutLines.map(jsonObject)
        XCTAssertFalse(objects.isEmpty)
        for o in objects {
            XCTAssertNotNil(o["event"] as? String, "\(o)")
            XCTAssertNotNil(o["t"] as? Int, "\(o)")
        }
        let text = try XCTUnwrap(objects.first { $0["port"] as? String == "TEXT_MESSAGE_APP" })
        XCTAssertEqual(text["event"] as? String, "packet")
        XCTAssertEqual(text["from"] as? String, "!22220002")
        XCTAssertEqual(text["to"] as? String, "broadcast")
        XCTAssertEqual(text["summary"] as? String, "text \"json hello\"")
        XCTAssertEqual(text["hops"] as? Int, 1)
        let priv = try XCTUnwrap(objects.first { $0["portNum"] as? Int == 256 })
        XCTAssertEqual(priv["payloadBytes"] as? Int, 4)
        XCTAssertTrue(objects.contains { $0["event"] as? String == "debugText" && $0["text"] as? String == "INFO | booted fine" })
        XCTAssertTrue(objects.contains { $0["event"] as? String == "handshakeComplete" })
    }

    func testWatchStopsCleanlyOnInterruptAndTerminate() async throws {
        for signal in ["interrupt", "terminate"] {
            let d = try makeDriver()
            let p = try start(["watch", "--port", d.slavePath])
            let ready = await p.waitForOutput("state ready")
            XCTAssertTrue(ready, p.stdout + p.stderr)
            if signal == "interrupt" { p.interrupt() } else { p.terminate() }
            let exitStatus = await p.waitForExit(timeout: 10)
            XCTAssertEqual(exitStatus, 0, "\(signal): \(p.stderr)")
        }
    }

    func testWatchCrewPeerReadsTextsAndSendsReceipts() async throws {
        let key = crewKey
        let cipher = CrewCipher(crewKey: key)
        let d = try makeDriver { $0.useCrew(key) }
        let state = tempDirectory("crew-watch")
        let p = try start([
            "watch", "--crew-file", try crewFile(), "--port", d.slavePath, "--state-dir", state.path, "--duration", "30",
        ])
        let up = await p.waitForOutput("state ready")
        XCTAssertTrue(up, p.stdout + p.stderr)
        // The engine starts after the handshake; its banner goes to stderr.
        let deadline = Date().addingTimeInterval(10)
        while !p.stderr.contains("crew peer running"), Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(p.stderr.contains("crew peer running on channel 0"), p.stderr)
        XCTAssertFalse(p.stderr.contains("warning"), p.stderr)

        let friend = Fixtures.friendNodeNum
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let text = try cipher.seal(.text(TextMessage(sentAtMs: now, text: "hello crew")), fromNode: friend)
        let textMsgId = try cipher.open(text, fromNode: friend).msgId
        let roster = try cipher.seal(
            .rosterAnnounce(RosterAnnounce(sentAtMs: now, uid: "uid-1", displayName: "Alice", nodeNum: friend)),
            fromNode: friend)
        await d.push([
            Fixtures.privateAppPacket(from: friend, id: 0x0900_0001, payload: text),
            Fixtures.privateAppPacket(from: friend, id: 0x0900_0002, payload: roster),
            Fixtures.privateAppPacket(from: friend, id: 0x0900_0003, payload: Data(repeating: 0x42, count: 40)),
        ])
        for fragment in ["text from !22220002", "\"hello crew\"", "roster announce from !22220002", "\"Alice\"",
                         "dropped envelope from !22220002"] {
            let found = await p.waitForOutput(fragment)
            XCTAssertTrue(found, "missing '\(fragment)' in:\n\(p.stdout)")
        }

        // Debounced (3 s), then one batched receipt for the text goes back through the node.
        let receiptSent = await d.waitFor(timeout: 12) {
            d.node.packetsReceived.contains { $0.decoded.portnum == .privateApp }
        }
        XCTAssertTrue(receiptSent, "no receipt reached the node")
        let packet = try XCTUnwrap(d.node.packetsReceived.first { $0.decoded.portnum == .privateApp })
        XCTAssertTrue(packet.wantAck, "receipts go with want_ack by default (P4-18)")
        let opened = try cipher.open(packet.decoded.payload, fromNode: Fixtures.ownNodeNum)
        guard case .receipts(let batch) = opened.body else { return XCTFail("not a receipt: \(opened.body)") }
        XCTAssertEqual(batch.receipts, [Receipt(fromNode: friend, msgId: textMsgId)])

        p.interrupt()
        let exitStatus = await p.waitForExit(timeout: 10)
        XCTAssertEqual(exitStatus, 0, p.stderr)
        // Stopping flushed the store: the replay window knows the text.
        let snapshot = try await FileDeliveryStore(url: state.appendingPathComponent("delivery.json")).load()
        XCTAssertNotNil(snapshot)
    }

    /// Polls `stderr` (`waitForOutput` reads stdout).
    private func waitForStderr(_ p: CLIProcess, _ text: String, timeout: TimeInterval = 15) async throws -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !p.stderr.contains(text), Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        return p.stderr.contains(text)
    }

    /// `index` carries the crew's name and PSK with `role`.
    private func crewSlot(_ key: CrewKey, index: Int, role: Channel.Role, in fw: inout MockFirmware) {
        fw.channels[index] = Channel()
        NodeConfigStep.apply(
            NodeConfigChannelWrite(index: index, role: role, name: key.channelName, psk: key.channelPSK, positionPrecision: 32),
            to: &fw.channels[index])
    }

    /// Spec 13.5: texts are shown but receipts are held on a node that is not this crew's, silently
    /// before; now the command warns once, and nothing reaches the node.
    func testWatchCrewOnANodeThatIsNotThisCrewsWarnsAndHoldsReceipts() async throws {
        let key = crewKey
        let cipher = CrewCipher(crewKey: key)
        let d = try makeDriver()  // channel 0 is called "crew", not fm<keyId>
        let p = try start([
            "watch", "--crew-file", try crewFile(), "--port", d.slavePath,
            "--state-dir", tempDirectory("crew-watch-factory").path, "--duration", "30",
        ])
        let warned = try await waitForStderr(p, "warning: the node is not configured for this crew")
        XCTAssertTrue(warned, p.stderr)
        XCTAssertTrue(p.stderr.contains("receipts are held"), p.stderr)
        XCTAssertTrue(p.stderr.contains("Run configure-node first"), p.stderr)

        let friend = Fixtures.friendNodeNum
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let text = try cipher.seal(.text(TextMessage(sentAtMs: now, text: "anyone there")), fromNode: friend)
        await d.push([Fixtures.privateAppPacket(from: friend, id: 0x0900_0001, payload: text)])
        let shown = await p.waitForOutput("\"anyone there\"")
        XCTAssertTrue(shown, "the text is still shown:\n\(p.stdout)")
        // The receipt is due after 3 s of quiet; give it time to (wrongly) go out.
        let leaked = await d.waitFor(timeout: 5) {
            d.node.packetsReceived.contains { $0.decoded.portnum == .privateApp }
        }
        XCTAssertFalse(leaked, "no PRIVATE_APP may reach a node that is not this crew's")
        XCTAssertEqual(p.stderr.components(separatedBy: "warning: the node is not configured").count - 1, 1, p.stderr)

        // Every later handshake is checked again (a node restart on the same link).
        await d.push([Fixtures.rebooted()])
        let again = await d.waitFor(timeout: 10) {
            p.stderr.components(separatedBy: "warning: the node is not configured").count - 1 == 2
        }
        XCTAssertTrue(again, p.stderr)

        p.interrupt()
        let status = await p.waitForExit(timeout: 10)
        XCTAssertEqual(status, 0, p.stderr)
    }

    /// The crew match needs the crew channel at slot 0, so envelopes always use channel 0: a crew
    /// channel found at slot 2 on a node that is not yet the crew's must not pin the engine there.
    func testWatchCrewEnvelopesUseChannel0EvenWhenTheCrewChannelWasFoundAtAnotherSlot() async throws {
        let key = crewKey
        let cipher = CrewCipher(crewKey: key)
        let d = try makeDriver { node in
            node.emulatesAdmin = true
            var fw = MockFirmware.factory()
            self.crewSlot(key, index: 2, role: .secondary, in: &fw)
            node.firmware = fw
        }
        let p = try start([
            "watch", "--crew-file", try crewFile(), "--port", d.slavePath,
            "--state-dir", tempDirectory("crew-watch-slot2").path, "--duration", "30",
        ])
        let up = try await waitForStderr(p, "crew peer running")
        XCTAssertTrue(up, p.stderr)
        XCTAssertTrue(p.stderr.contains("crew peer running on channel 0"), p.stderr)
        XCTAssertFalse(p.stderr.contains("no channel named"), p.stderr)

        // A receipt is owed, then the node is configured (slot 0 the crew's, slot 2 disabled).
        let friend = Fixtures.friendNodeNum
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let text = try cipher.seal(.text(TextMessage(sentAtMs: now, text: "configure me")), fromNode: friend)
        await d.push([Fixtures.privateAppPacket(from: friend, id: 0x0900_0001, payload: text)])
        let shown = await p.waitForOutput("\"configure me\"")
        XCTAssertTrue(shown, p.stdout)
        var fw = d.node.firmware
        crewSlot(key, index: 0, role: .primary, in: &fw)
        fw.channels[2] = Channel()
        fw.channels[2].index = 2
        d.node.firmware = fw
        await d.push([Fixtures.rebooted()])

        let sent = await d.waitFor(timeout: 15) {
            d.node.packetsReceived.contains { $0.decoded.portnum == .privateApp }
        }
        XCTAssertTrue(sent, "the receipt never went out once the node became the crew's:\n\(p.stderr)")
        let packet = try XCTUnwrap(d.node.packetsReceived.first { $0.decoded.portnum == .privateApp })
        XCTAssertEqual(packet.channel, 0, "never the slot the crew channel had earlier")
        XCTAssertEqual(p.stderr.components(separatedBy: "warning: the node is not configured").count - 1, 1, p.stderr)

        p.interrupt()
        let status = await p.waitForExit(timeout: 10)
        XCTAssertEqual(status, 0, p.stderr)
    }

    // MARK: record

    func testRecordWritesAFullCapture() async throws {
        let d = try makeDriver { $0.nodeCount = 3 }
        let out = tempDirectory("record")
        let r = try await cliRun(["record", "--out", out.path, "--port", d.slavePath, "--duration", "2"])
        XCTAssertEqual(r.status, 0, r.stderr)

        let entries = try RecordingTransport.readCapture(directory: out)
        let from = entries.filter { $0.dir == .from }
        let to = entries.filter { $0.dir == .to }
        XCTAssertGreaterThan(from.count, 15, "the whole handshake is in the capture")
        XCTAssertGreaterThanOrEqual(to.count, 1)
        let first = try ToRadio(serializedBytes: try XCTUnwrap(to.first?.data))
        XCTAssertNotNil(Fixtures.wantConfigId(from: first))
        let last = try FromRadio(serializedBytes: try XCTUnwrap(from.last?.data))
        XCTAssertEqual(last.configCompleteID, Fixtures.wantConfigId(from: first))
        XCTAssertTrue(entries.contains { $0.dir == .state && $0.note == "connected" })

        // The final line reports the same count the directory holds, and names it.
        let final = try XCTUnwrap(r.stdout.split(separator: "\n").last.map(String.init))
        XCTAssertTrue(final.contains("captured \(from.count + to.count) messages"), final)
        XCTAssertTrue(final.contains(out.path), final)
        XCTAssertTrue(r.stderr.contains("recording to"), r.stderr)

        // And decode can read what record wrote.
        let decoded = try await cliRun(["decode", out.path])
        XCTAssertEqual(decoded.status, 0, decoded.stderr)
        XCTAssertTrue(decoded.stdout.contains("want_config_id"), decoded.stdout)
        XCTAssertTrue(decoded.stdout.contains("config_complete_id"), decoded.stdout)
    }

    func testRecordEndsCleanlyOnInterrupt() async throws {
        let d = try makeDriver()
        let out = tempDirectory("record-int")
        let p = try start(["record", "--out", out.path, "--port", d.slavePath])
        let ready = await p.waitForOutput("state ready")
        XCTAssertTrue(ready, p.stdout + p.stderr)
        p.interrupt()
        let exitStatus = await p.waitForExit(timeout: 10)
        XCTAssertEqual(exitStatus, 0, p.stderr)
        let entries = try RecordingTransport.readCapture(directory: out)
        XCTAssertTrue(entries.contains { $0.dir == .from })
        XCTAssertTrue(p.stdout.contains("captured"), p.stdout)
    }
}

/// Unique packet ids for a fake peer's replies.
private final class CLIPacketCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt32

    init(_ start: UInt32) { value = start }

    func next() -> UInt32 {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return value
    }
}
