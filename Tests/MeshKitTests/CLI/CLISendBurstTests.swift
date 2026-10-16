import Foundation
import MeshProto
import XCTest

@testable import MeshKit
@testable import meshctl

/// `meshctl send-text --crew-file ... --count N` in-process on a `ManualClock`, with the
/// serial transport on a pty played by a scripted node. Only ptys: never a real port.
final class CLISendBurstTests: XCTestCase {
    private var drivers: [CLINodeDriver] = []
    private var directories: [URL] = []

    override func tearDown() async throws {
        for d in drivers { d.stop() }
        for dir in directories { try? FileManager.default.removeItem(at: dir) }
        drivers = []
        directories = []
    }

    // MARK: Helpers

    private final class Capture: CLIOutput, @unchecked Sendable {
        private let lock = NSLock()
        private var outLines: [String] = []
        private var errLines: [String] = []
        func out(_ line: String) { lock.withLock { outLines.append(line) } }
        func err(_ line: String) { lock.withLock { errLines.append(line) } }
        var stdoutLines: [String] { lock.withLock { outLines } }
        var stderr: String { lock.withLock { errLines.joined(separator: "\n") } }
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value: UInt32
        init(_ start: UInt32) { value = start }
        func next() -> UInt32 { lock.withLock { value += 1; return value } }
    }

    private var crewKey: CrewKey {
        try! CrewKey(bytes: Data((0..<32).map { UInt8($0 &* 3 &+ 1) }))
    }

    private func tempDirectory(_ name: String) throws -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("meshctl-burst-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        directories.append(url)
        return url
    }

    private func crewFile() throws -> String {
        let file = try tempDirectory("link").appendingPathComponent("crew.txt")
        try CrewInvite(crewKey: crewKey, crewName: "Burst Crew").encoded().write(to: file, atomically: true, encoding: .utf8)
        return file.path
    }

    /// The receipt carries the test clock's time: the replay window rejects a batch far from "now".
    private func receiptPeer(cipher: CrewCipher, clock: ManualClock) -> @Sendable (ToRadio) -> [FromRadio] {
        let counter = Counter(0x0900_0000)
        return { toRadio in
            guard case .packet(let packet)? = toRadio.payloadVariant,
                  case .decoded(let data)? = packet.payloadVariant,
                  data.portnum == .privateApp,
                  let opened = try? cipher.open(data.payload, fromNode: Fixtures.ownNodeNum),
                  case .text = opened.body else { return [] }
            let batch = ReceiptBatch(
                sentAtMs: clock.nowMs(),
                receipts: [Receipt(fromNode: Fixtures.ownNodeNum, msgId: opened.msgId)])
            let sealed = try! cipher.seal(.receipts(batch), fromNode: Fixtures.friendNodeNum)
            return [Fixtures.privateAppPacket(from: Fixtures.friendNodeNum, id: counter.next(), payload: sealed)]
        }
    }

    private func makeDriver(clock: ManualClock) throws -> CLINodeDriver {
        let key = crewKey
        let node = MockNode()
        node.ackPolicy = .ackAll
        node.useCrew(key)
        let driver = try CLINodeDriver(node: node)
        driver.setPeer(receiptPeer(cipher: CrewCipher(crewKey: key), clock: clock))
        driver.start()
        drivers.append(driver)
        return driver
    }

    private func main(driver: CLINodeDriver, clock: ManualClock, out: Capture, stop: CLIStopSignal = CLIStopSignal()) -> CLIMain {
        CLIMain(
            out: out, clock: clock, stop: stop,
            environment: ["MESHCTL_AUTO_PORTS": "", "MESHCTL_NO_BLUETOOTH": "1"],
            scanPorts: { [] },
            makeTransport: { path, _ in SerialTransport(path: path) },
            makeCentral: { FakeBLECentral() },
            makeBLETransport: { _, _ in MockTransport() })
    }

    /// Runs `send-text`. Once the first text is queued the clock steps by exactly `--every`, and
    /// only when the CLI is parked waiting for the next text (a sleeper at that very deadline), so
    /// text i is queued at `start + (i - 1) * every` to the millisecond, however loaded the machine
    /// is. After the last text the clock steps 100 ms at a time until the CLI is done.
    /// `beforeStep` runs before each step with the ms since the first text was queued.
    private func run(
        _ extra: [String], driver: CLINodeDriver, clock: ManualClock = ManualClock(), stateDirectory: URL? = nil,
        beforeStep: (Int64, Capture) async -> Void = { _, _ in }
    ) async throws -> (status: Int32, out: Capture, startMs: Int64) {
        let out = Capture()
        let main = main(driver: driver, clock: clock, out: out)
        let args = ["send-text", "hello"] + extra + [
            "--crew-file", try crewFile(), "--port", driver.slavePath,
            "--state-dir", try (stateDirectory ?? tempDirectory("state")).path,
        ]
        let done = NodeConfigDoneFlag()
        let task = Task {
            let status = await main.run(args)
            done.value = true
            return status
        }
        // Wait for the first text to be queued (the clock is frozen until then).
        let json = extra.contains("--json")
        let queued = await waitUntil {
            // Not --json: a "queued" line. --json prints nothing until the end, so use the pty.
            json ? driver.node.packetsReceived.contains { $0.decoded.portnum == .privateApp }
                 : out.stdoutLines.contains { $0.hasPrefix("queued") }
        }
        XCTAssertTrue(queued, out.stderr)
        let startMs = clock.nowMs()
        func value(after flag: String) -> Double? { extra.firstIndex(of: flag).flatMap { Double(extra[$0 + 1]) } }
        let count = Int(value(after: "--count") ?? 1)
        let everyMs = Int64((value(after: "--every") ?? 0) * 1000)
        for i in 1..<max(count, 1) {
            let target = startMs + Int64(i) * everyMs
            // The CLI's own sleep until the next text is the earliest thing parked on the clock.
            let parked = await waitUntil {
                driver.node.packetsReceived.filter { $0.decoded.portnum == .privateApp }.count >= i
                    && clock.nextDeadline == target
            }
            XCTAssertTrue(parked, "the CLI did not park for text \(i + 1)")
            await beforeStep(clock.nowMs() - startMs, out)
            await clock.advance(byMs: target - clock.nowMs())
        }
        // The last text is queued once the CLI starts its --wait on the clock (nothing else is due
        // before it), or has already finished because every receipt came back first.
        if let waitSeconds = value(after: "--wait") {
            let lastQueued = startMs + Int64(max(count, 1) - 1) * everyMs
            let waiting = await waitUntil { done.value || clock.nextDeadline == lastQueued + Int64(waitSeconds * 1000) }
            XCTAssertTrue(waiting, "the CLI did not start waiting after the last text: next \(String(describing: clock.nextDeadline.map { $0 - startMs })) sleepers \(clock.sleeperCount)")
        }
        var steps = 0
        while !done.value, steps < 30_000 {
            await beforeStep(clock.nowMs() - startMs, out)
            await clock.advance(byMs: 100)
            try? await Task.sleep(nanoseconds: 1_000_000)
            steps += 1
        }
        let status = await task.value
        return (status, out, startMs)
    }

    private func waitUntil(_ condition: @Sendable () -> Bool) async -> Bool {
        for _ in 0..<10_000 {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        return false
    }

    private func objects(_ lines: [String]) throws -> [[String: Any]] {
        try lines.map { try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any], $0) }
    }

    /// The per-text lines and the summary: `--json` also streams `"event":"state"` lines before them.
    private func finals(_ lines: [String]) throws -> [[String: Any]] {
        try objects(lines).filter { $0["event"] == nil }
    }

    // MARK: The length check

    /// Fits alone, not with " 50/50": refused with exit 2 before anything is connected or written.
    func testBodyThatFitsAloneButNotNumberedIsRefusedBeforeConnecting() async throws {
        let driver = try makeDriver(clock: ManualClock())
        let cap = DraftText.maxBytes(replying: false)
        let text = String(repeating: "a", count: cap - 5)  // " 50/50" is 6 bytes
        var alone = SendTextOptions()
        alone.crew = CrewInvite(crewKey: crewKey, crewName: "Burst Crew")
        alone.text = text
        XCTAssertNil(CLISendTextCommand.validationError(alone, nowMs: 0), "it fits as a single text")

        let out = Capture()
        let made = Counter(0)
        let main = CLIMain(
            out: out, clock: ManualClock(), stop: CLIStopSignal(),
            environment: ["MESHCTL_AUTO_PORTS": "", "MESHCTL_NO_BLUETOOTH": "1"],
            scanPorts: { [] },
            makeTransport: { path, _ in _ = made.next(); return SerialTransport(path: path) },
            makeCentral: { FakeBLECentral() },
            makeBLETransport: { _, _ in MockTransport() })
        let status = await main.run([
            "send-text", text, "--count", "50", "--crew-file", try crewFile(), "--port", driver.slavePath,
            "--state-dir", try tempDirectory("state").path,
        ])
        XCTAssertEqual(status, 2, out.stderr)
        XCTAssertTrue(out.stderr.contains("\" 50/50\""), out.stderr)
        XCTAssertTrue(out.stderr.contains("at most \(cap)"), out.stderr)
        XCTAssertFalse(out.stderr.contains(text), "the text is never echoed")
        XCTAssertEqual(made.next(), 1, "no transport was made")
        XCTAssertTrue(driver.toRadio.isEmpty, "nothing was written to the pty")
        XCTAssertTrue(out.stdoutLines.isEmpty)
    }

    func testReplyLimitAppliesToTheNumberedBody() async throws {
        var o = SendTextOptions()
        o.crew = CrewInvite(crewKey: crewKey, crewName: "Burst Crew")
        o.replyTo = Receipt(fromNode: 0x2222_0002, msgId: 0xa1)
        o.count = 10
        let cap = DraftText.maxBytes(replying: true)
        o.text = String(repeating: "a", count: cap - 5)  // " 10/10" is 6 bytes
        let message = try XCTUnwrap(CLISendTextCommand.validationError(o, nowMs: 0))
        XCTAssertTrue(message.contains("at most \(cap)") && message.contains("in a reply"), message)
        o.text = String(repeating: "a", count: cap - 6)
        XCTAssertNil(CLISendTextCommand.validationError(o, nowMs: 0))
    }

    // MARK: A burst on the wire

    func testBurstQueuesThreeNumberedTextsAtTheRightTimes() async throws {
        let clock = ManualClock()
        let driver = try makeDriver(clock: clock)
        let r = try await run(["--count", "3", "--every", "1", "--wait", "30"], driver: driver, clock: clock)
        XCTAssertEqual(r.status, 0, r.out.stderr)
        let lines = r.out.stdoutLines
        XCTAssertEqual(lines.filter { $0.hasPrefix("queued") }.count, 3, lines.joined(separator: "\n"))
        XCTAssertEqual(lines.filter { $0.contains("delivered (attempt 1)") }.count, 3, lines.joined(separator: "\n"))

        // Text i is queued at exactly start + (i - 1) * 1 s: its first progress line carries that time.
        var firstSeen: [String: String] = [:]
        var order: [String] = []
        for line in lines where line.hasPrefix("[") {
            let parts = line.split(separator: " ", maxSplits: 3).map(String.init)
            guard parts.count >= 3, parts[1] == "msg", firstSeen[parts[2]] == nil else { continue }
            firstSeen[parts[2]] = String(parts[0].dropFirst().dropLast())
            order.append(parts[2])
        }
        XCTAssertEqual(order.count, 3, lines.joined(separator: "\n"))
        XCTAssertEqual(
            order.map { firstSeen[$0] },
            (0..<3).map { CLIFormat.timestamp(r.startMs + Int64($0) * 1000) },
            lines.joined(separator: "\n"))

        // Three envelopes, bodies numbered 1/3, 2/3, 3/3, in that order.
        let cipher = CrewCipher(crewKey: crewKey)
        let bodies: [String] = try driver.node.packetsReceived.filter { $0.decoded.portnum == .privateApp }.map {
            guard case .text(let t) = try cipher.open($0.decoded.payload, fromNode: Fixtures.ownNodeNum).body else { return "?" }
            return t.text
        }
        XCTAssertEqual(bodies, ["hello 1/3", "hello 2/3", "hello 3/3"])
    }

    func testBurstJSONHasOneLinePerTextAndASummary() async throws {
        let clock = ManualClock()
        let driver = try makeDriver(clock: clock)
        let r = try await run(["--count", "3", "--every", "1", "--wait", "30", "--json"], driver: driver, clock: clock)
        XCTAssertEqual(r.status, 0, r.out.stderr)
        let lines = r.out.stdoutLines
        let objs = try finals(lines)
        XCTAssertEqual(objs.count, 4, lines.joined(separator: "\n"))
        for (index, o) in objs.prefix(3).enumerated() {
            XCTAssertEqual(
                Set(o.keys),
                ["i", "n", "msgId", "bytes", "sentMs", "heardMs", "deliveredMs", "state", "attempts", "failure"])
            XCTAssertEqual(o["i"] as? Int, index + 1)
            XCTAssertEqual(o["n"] as? Int, 3)
            XCTAssertEqual(o["state"] as? String, "delivered")
            XCTAssertEqual(o["bytes"] as? Int, "hello 1/3".utf8.count)
            XCTAssertEqual(o["attempts"] as? Int, 1)
            XCTAssertTrue(o["failure"] is NSNull)
            let id = try XCTUnwrap(o["msgId"] as? String)
            // The phone log's form: 16 hex digits, no prefix.
            XCTAssertTrue(id.count == 16 && id.allSatisfy(\.isHexDigit) && !id.hasPrefix("0x"), id)
            let sent = try XCTUnwrap(o["sentMs"] as? Int64)
            let delivered = try XCTUnwrap(o["deliveredMs"] as? Int64)
            let heard = try XCTUnwrap(o["heardMs"] as? Int64)
            // Queued at exactly start + index * 1000 ms on the CLI clock.
            XCTAssertEqual(sent, r.startMs + Int64(index) * 1000)
            XCTAssertGreaterThanOrEqual(delivered, sent)
            XCTAssertLessThanOrEqual(heard, delivered)
        }
        let ids = Set(try objs.prefix(3).map { try XCTUnwrap($0["msgId"] as? String) })
        XCTAssertEqual(ids.count, 3)
        let summary = try XCTUnwrap(objs[3]["summary"] as? [String: Int])
        XCTAssertEqual(summary, ["n": 3, "delivered": 3, "failed": 0, "pending": 0])
        XCTAssertFalse(lines.joined().contains("hello"), "the text is never printed")
        XCTAssertFalse(lines.joined().contains("festymesh"), "the crew link is never printed")
    }

    /// A later text that cannot be queued ends the run without a wait: the earlier ones are still in
    /// the state dir's queue, and are reported as that, not as a timeout.
    func testAQueueErrorMidBurstReportsEarlierTextsAsStillQueuedNotAsATimeout() async throws {
        let clock = ManualClock()
        let driver = try makeDriver(clock: clock)
        driver.setPeer { _ in [] }  // no receipts: text 1 stays undelivered
        let state = try tempDirectory("state")
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: state.path) }
        var blocked = false
        let r = try await run(
            ["--count", "2", "--every", "1", "--wait", "30", "--json"], driver: driver, clock: clock, stateDirectory: state
        ) { _, _ in
            // Text 1 is queued; from here the engine cannot save text 2.
            guard !blocked else { return }
            blocked = true
            try? FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: state.path)
        }
        XCTAssertEqual(r.status, 1, r.out.stderr)
        XCTAssertFalse(r.out.stderr.contains("not delivered within"), r.out.stderr)
        XCTAssertTrue(r.out.stderr.contains("could not queue the text (text 2 of 2)"), r.out.stderr)
        XCTAssertTrue(r.out.stderr.contains("text 1 of 2"), r.out.stderr)
        XCTAssertTrue(r.out.stderr.contains("stays queued in \(state.path)"), r.out.stderr)
        let objs = try finals(r.out.stdoutLines)
        XCTAssertEqual(objs.first?["state"] as? String, "heardOnMesh", "text 1 is reported with its state")
    }

    func testOneFailingTextGivesExitOneAndAFailedLine() async throws {
        let clock = ManualClock()
        let driver = try makeDriver(clock: clock)
        var limited = false
        let r = try await run(["--count", "3", "--every", "1", "--wait", "30", "--json"], driver: driver, clock: clock) { elapsed, out in
            // Text 2 is queued and the clock waits for text 3: the node now refuses what text 3 needs.
            guard !limited, elapsed >= 1000 else { return }
            // Text 2 is fully done (its state line says so), not just written: no sleep needed.
            let delivered = await waitUntil {
                out.stdoutLines.contains { $0.contains("\"i\":2") && $0.contains("\"state\":\"delivered\"") && $0.contains("\"event\"") }
            }
            XCTAssertTrue(delivered, out.stdoutLines.joined(separator: "\n"))
            driver.node.broadcastPayloadLimit = 10
            limited = true
        }
        XCTAssertEqual(r.status, 1, r.out.stderr)
        let objs = try finals(r.out.stdoutLines)
        guard objs.count == 4 else { return XCTFail("expected 3 text lines and a summary:\n\(r.out.stdoutLines.joined(separator: "\n"))") }
        XCTAssertEqual(objs.prefix(3).map { $0["state"] as? String }, ["delivered", "delivered", "failed"])
        XCTAssertEqual(objs[2]["failure"] as? String, "tooLarge")
        XCTAssertTrue(objs[2]["deliveredMs"] is NSNull)
        XCTAssertTrue(objs[2]["heardMs"] is NSNull)
        XCTAssertEqual(objs[3]["summary"] as? [String: Int], ["n": 3, "delivered": 2, "failed": 1, "pending": 0])
        let errors = r.out.stderr.split(separator: "\n").filter { $0.hasPrefix("error:") }
        XCTAssertEqual(errors.count, 1, r.out.stderr)
        XCTAssertTrue(errors[0].contains("text 3 of 3") && errors[0].contains("delivery failed (tooLarge)"), r.out.stderr)
    }

    // MARK: Phase 4c harness (H1, H4)

    /// H4: a state line is written when the state changes, long before the run ends, and the
    /// summary comes last.
    func testBurstJSONStreamsStateLinesAsTheyHappen() async throws {
        let clock = ManualClock()
        let driver = try makeDriver(clock: clock)
        var seenEarly: [[String: Any]] = []
        let r = try await run(["--count", "2", "--every", "1", "--wait", "30", "--json"], driver: driver, clock: clock) { elapsed, out in
            // Text 1 is delivered and the CLI waits for the clock to reach text 2: its lines are out already.
            guard seenEarly.isEmpty, elapsed < 1000 else { return }
            let got = await waitUntil { out.stdoutLines.contains { $0.contains("\"state\":\"delivered\"") } }
            XCTAssertTrue(got, out.stdoutLines.joined(separator: "\n"))
            seenEarly = (try? self.objects(out.stdoutLines)) ?? []
        }
        XCTAssertEqual(r.status, 0, r.out.stderr)
        XCTAssertFalse(seenEarly.isEmpty, "no line was written before the run ended")
        XCTAssertTrue(
            seenEarly.allSatisfy { ["state", "receiptsReceived"].contains($0["event"] as? String) && $0["summary"] == nil }, "\(seenEarly)")
        let all = try objects(r.out.stdoutLines)
        XCTAssertNotNil(all.last?["summary"], "the summary is the last line")
        let states = all.filter { $0["event"] as? String == "state" }
        for i in 1...2 {
            let mine = states.filter { $0["i"] as? Int == i }
            XCTAssertEqual(mine.first?["state"] as? String, "queued", "\(mine)")
            XCTAssertEqual(mine.last?["state"] as? String, "delivered", "\(mine)")
            XCTAssertEqual(Set(mine.compactMap { $0["msgId"] as? String }).count, 1)
            XCTAssertEqual(mine.first?["n"] as? Int, 2)
            XCTAssertTrue(mine.allSatisfy { $0["t"] is Int64 || $0["t"] is Int })
        }
        XCTAssertFalse(r.out.stdoutLines.joined().contains("hello"), "the text is never printed")
    }

    /// H1: earlier texts stay as they are, only this run's text goes out, the count is reported.
    func testNoResumeLeavesEarlierTextsUntouchedAndReportsHowManyWereSkipped() async throws {
        let clock = ManualClock()
        let driver = try makeDriver(clock: clock)
        let state = try tempDirectory("state")
        let storeURL = state.appendingPathComponent("delivery.json")
        // Two unfinished texts from an earlier run and one that was delivered.
        let old = DeliverySnapshot(outbound: [
            OutboundMessage(msgId: 0xa1, text: "old one", sentAtMs: 1_000, state: .queued, nonce: Data(repeating: 1, count: 12)),
            OutboundMessage(msgId: 0xa2, text: "old two", sentAtMs: 2_000, state: .heardOnMesh, attempts: 1, nonce: Data(repeating: 2, count: 12)),
            OutboundMessage(msgId: 0xa3, text: "old three", sentAtMs: 3_000, state: .delivered, attempts: 1, nonce: Data(repeating: 3, count: 12)),
        ])
        try await FileDeliveryStore(url: storeURL, clock: clock).save(old)
        let before = try Data(contentsOf: storeURL)

        let r = try await run(["--no-resume", "--wait", "30", "--json"], driver: driver, clock: clock, stateDirectory: state)
        XCTAssertEqual(r.status, 0, r.out.stderr)
        let sent = driver.node.packetsReceived.filter { $0.decoded.portnum == .privateApp }
        XCTAssertEqual(sent.count, 1, "only this run's text goes out")
        XCTAssertEqual(try Data(contentsOf: storeURL), before, "delivery.json is not touched")
        let objs = try finals(r.out.stdoutLines)
        XCTAssertEqual(objs.count, 2)
        XCTAssertEqual(objs[1]["summary"] as? [String: Int], ["n": 1, "delivered": 1, "failed": 0, "pending": 0, "skippedEarlier": 2])
    }

    func testNoResumeSkipCountIsInTheTextSummaryToo() async throws {
        let clock = ManualClock()
        let driver = try makeDriver(clock: clock)
        let state = try tempDirectory("state")
        try await FileDeliveryStore(url: state.appendingPathComponent("delivery.json"), clock: clock).save(
            DeliverySnapshot(outbound: [OutboundMessage(msgId: 0xa1, text: "old", sentAtMs: 1, nonce: Data(repeating: 1, count: 12))]))
        let r = try await run(["--no-resume", "--wait", "30"], driver: driver, clock: clock, stateDirectory: state)
        XCTAssertEqual(r.status, 0, r.out.stderr)
        XCTAssertTrue(r.out.stdoutLines.contains { $0.contains("--no-resume: skipped 1 earlier unfinished text") }, r.out.stdoutLines.joined(separator: "\n"))
    }

    func testWithoutNoResumeSummaryHasNoSkipKey() async throws {
        let clock = ManualClock()
        let driver = try makeDriver(clock: clock)
        let r = try await run(["--wait", "30", "--json"], driver: driver, clock: clock)
        let summary = try XCTUnwrap(try finals(r.out.stdoutLines).last?["summary"] as? [String: Int])
        XCTAssertNil(summary["skippedEarlier"])
    }

    func testNoResumeAndLogPacketsFlagsParse() throws {
        var warnings: [String] = []
        let ok = try CLIArguments.parse(
            ["send-text", "hi", "--crew-file", try crewFile(), "--no-resume", "--log-packets", "p.jsonl"], warnings: &warnings
        ).get()
        guard case .sendText(let o) = ok else { return XCTFail("\(ok)") }
        XCTAssertTrue(o.noResume)
        XCTAssertEqual(o.logPackets, "p.jsonl")
        // --no-resume only makes sense with a crew; --log-packets works for plain texts too.
        XCTAssertThrowsError(try CLIArguments.parse(["send-text", "hi", "--no-resume"], warnings: &warnings).get())
        let plain = try CLIArguments.parse(["send-text", "hi", "--log-packets", "p.jsonl"], warnings: &warnings).get()
        guard case .sendText(let p) = plain else { return XCTFail("\(plain)") }
        XCTAssertEqual(p.logPackets, "p.jsonl")
        XCTAssertFalse(p.noResume)
    }

    // MARK: Phase 4c A2: receipt knobs

    func testReceiptKnobFlagsParseWarnAndMapToTheConfig() throws {
        var warnings: [String] = []
        let file = try crewFile()
        let parsed = try CLIArguments.parse([
            "send-text", "hi", "--crew-file", file, "--receipt-jitter-ms", "700", "--receipt-want-ack",
            "--receipt-repeat-after-ms", "4000", "--receipt-priority", "high",
        ], warnings: &warnings).get()
        guard case .sendText(let o) = parsed else { return XCTFail("\(parsed)") }
        XCTAssertEqual(warnings.filter { $0.contains("--receipt-") }.count, 1, "\(warnings)")
        let config = o.receiptKnobs.config
        XCTAssertEqual(config.receiptJitterMs, 700)
        XCTAssertTrue(config.receiptWantAck)
        XCTAssertEqual(config.receiptRepeatAfterMs, 4000)
        XCTAssertEqual(config.receiptPriority, .high)

        // Absent: the defaults, and no warning.
        warnings = []
        let plain = try CLIArguments.parse(["watch", "--crew-file", file], warnings: &warnings).get()
        guard case .watch(let w) = plain else { return XCTFail("\(plain)") }
        XCTAssertTrue(warnings.isEmpty)
        XCTAssertEqual(w.receiptKnobs.config, DeliveryConfig())
        let watched = try CLIArguments.parse(
            ["watch", "--crew-file", file, "--receipt-priority", "reliable"], warnings: &warnings).get()
        guard case .watch(let w2) = watched else { return XCTFail("\(watched)") }
        XCTAssertEqual(w2.receiptKnobs.priority, .reliable)
        XCTAssertEqual(warnings.count, 1)
    }

    func testReceiptRepeatAfterZeroMeansOffLikeTheApp() throws {
        var warnings: [String] = []
        let parsed = try CLIArguments.parse(
            ["send-text", "hi", "--crew-file", try crewFile(), "--receipt-repeat-after-ms", "0"], warnings: &warnings).get()
        guard case .sendText(let o) = parsed else { return XCTFail("\(parsed)") }
        XCTAssertNil(o.receiptKnobs.repeatAfterMs)
        XCTAssertEqual(o.receiptKnobs.config.receiptRepeatAfterMs, DeliveryConfig().receiptRepeatAfterMs)
    }

    func testReceiptKnobFlagsRejectBadValuesAndAMissingCrew() throws {
        var warnings: [String] = []
        let file = try crewFile()
        for bad in [
            ["--receipt-jitter-ms", "-1"], ["--receipt-jitter-ms", "abc"], ["--receipt-repeat-after-ms", "99999999"],
            ["--receipt-priority", "urgent"],
        ] {
            XCTAssertThrowsError(try CLIArguments.parse(["send-text", "hi", "--crew-file", file] + bad, warnings: &warnings).get(), "\(bad)")
        }
        XCTAssertThrowsError(try CLIArguments.parse(["watch", "--receipt-want-ack"], warnings: &warnings).get())
        XCTAssertThrowsError(try CLIArguments.parse(["watch", "--receipt-no-want-ack"], warnings: &warnings).get())
    }

    func testReceiptNoWantAckTurnsTheDefaultOff() throws {
        var warnings: [String] = []
        let file = try crewFile()
        let parsed = try CLIArguments.parse(
            ["watch", "--crew-file", file, "--receipt-no-want-ack"], warnings: &warnings).get()
        guard case .watch(let w) = parsed else { return XCTFail("\(parsed)") }
        XCTAssertEqual(w.receiptKnobs.wantAck, false)
        XCTAssertFalse(w.receiptKnobs.config.receiptWantAck)
        XCTAssertEqual(warnings, [CLIArguments.receiptKnobWarning])

        // --receipt-want-ack sets the (already on) default explicitly; absent leaves it unset.
        let on = try CLIArguments.parse(
            ["send-text", "hi", "--crew-file", file, "--receipt-want-ack"], warnings: &warnings).get()
        guard case .sendText(let o) = on else { return XCTFail("\(on)") }
        XCTAssertEqual(o.receiptKnobs.wantAck, true)
        XCTAssertTrue(o.receiptKnobs.config.receiptWantAck)
        let plain = try CLIArguments.parse(["send-text", "hi", "--crew-file", file], warnings: &warnings).get()
        guard case .sendText(let p) = plain else { return XCTFail("\(plain)") }
        XCTAssertNil(p.receiptKnobs.wantAck)
        XCTAssertTrue(p.receiptKnobs.config.receiptWantAck)
    }

    /// Exit review M2: `--receipt-want-ack` alone asks for the shipped default (P4-18), so it is
    /// not a bench knob and gets no warning; any other receipt knob, `--receipt-no-want-ack`
    /// included, still warns, also next to it. It still needs a crew.
    func testReceiptWantAckAloneDoesNotWarnButOtherReceiptKnobsDo() throws {
        let file = try crewFile()
        for command in [["send-text", "hi"], ["watch"]] {
            var warnings: [String] = []
            _ = try CLIArguments.parse(command + ["--crew-file", file, "--receipt-want-ack"], warnings: &warnings).get()
            XCTAssertEqual(warnings, [], "\(command)")
            for knob in [
                ["--receipt-no-want-ack"], ["--receipt-jitter-ms", "700"], ["--receipt-priority", "high"],
                ["--receipt-repeat-after-ms", "4000"], ["--receipt-want-ack", "--receipt-jitter-ms", "700"],
            ] {
                warnings = []
                _ = try CLIArguments.parse(command + ["--crew-file", file] + knob, warnings: &warnings).get()
                XCTAssertEqual(warnings, [CLIArguments.receiptKnobWarning], "\(command) \(knob)")
            }
        }
        var warnings: [String] = []
        XCTAssertThrowsError(try CLIArguments.parse(["send-text", "hi", "--receipt-want-ack"], warnings: &warnings).get())
    }

    func testReceiptWantAckAndNoWantAckTogetherAreAUsageError() throws {
        var warnings: [String] = []
        let file = try crewFile()
        for command in [["send-text", "hi"], ["watch"]] {
            XCTAssertThrowsError(try CLIArguments.parse(
                command + ["--crew-file", file, "--receipt-want-ack", "--receipt-no-want-ack"], warnings: &warnings).get()
            ) { error in
                XCTAssertTrue("\(error)".contains("not both"), "\(error)")
            }
        }
    }

    // MARK: Phase 4c A2: the packet log tail

    func testPacketLogFinishWritesEveryPacketAlreadyHandedToTheStream() async throws {
        let url = try tempDirectory("tail").appendingPathComponent("p.jsonl")
        let log: CLIPacketLog
        switch CLIPacketLog.open(path: url.path) {
        case .success(let l): log = l
        case .failure(let f): return XCTFail(f.message)
        }
        let (stream, continuation) = AsyncStream<ReceivedPacket>.makeStream()
        log.attach(stream)
        for i in 1...300 { continuation.yield(ReceivedPacket(from: 0x2222_0002, id: UInt32(i), receivedAtMs: Int64(i))) }
        // The stream never ends (a stopped session leaves it open), so finish() must drain it itself.
        await log.finish()
        let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(lines.count, 300)
    }
}
