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
        XCTAssertEqual(lines.count, 4, lines.joined(separator: "\n"))
        let objs = try objects(lines)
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
        let objs = try objects(r.out.stdoutLines)
        XCTAssertEqual(objs.first?["state"] as? String, "heardOnMesh", "text 1 is reported with its state")
    }

    func testOneFailingTextGivesExitOneAndAFailedLine() async throws {
        let clock = ManualClock()
        let driver = try makeDriver(clock: clock)
        var limited = false
        let r = try await run(["--count", "3", "--every", "1", "--wait", "30", "--json"], driver: driver, clock: clock) { elapsed, _ in
            // Text 2 is queued and the clock waits for text 3: the node now refuses what text 3 needs.
            guard !limited, elapsed >= 1000 else { return }
            let delivered = await waitUntil {
                driver.toRadio.filter {
                    if case .packet(let p)? = $0.payloadVariant, case .decoded(let d)? = p.payloadVariant {
                        return d.portnum == .privateApp
                    }
                    return false
                }.count >= 2
            }
            XCTAssertTrue(delivered)
            try? await Task.sleep(nanoseconds: 300_000_000)
            driver.node.broadcastPayloadLimit = 10
            limited = true
        }
        XCTAssertEqual(r.status, 1, r.out.stderr)
        let objs = try objects(r.out.stdoutLines)
        XCTAssertEqual(objs.count, 4)
        XCTAssertEqual(objs.prefix(3).map { $0["state"] as? String }, ["delivered", "delivered", "failed"])
        XCTAssertEqual(objs[2]["failure"] as? String, "tooLarge")
        XCTAssertTrue(objs[2]["deliveredMs"] is NSNull)
        XCTAssertTrue(objs[2]["heardMs"] is NSNull)
        XCTAssertEqual(objs[3]["summary"] as? [String: Int], ["n": 3, "delivered": 2, "failed": 1, "pending": 0])
        let errors = r.out.stderr.split(separator: "\n").filter { $0.hasPrefix("error:") }
        XCTAssertEqual(errors.count, 1, r.out.stderr)
        XCTAssertTrue(errors[0].contains("text 3 of 3") && errors[0].contains("delivery failed (tooLarge)"), r.out.stderr)
    }
}
