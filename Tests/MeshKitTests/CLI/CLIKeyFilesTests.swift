import Foundation
import MeshProto
import XCTest

@testable import MeshKit
@testable import meshctl

/// Part C1 (design D2c): `watch --key-file / --friend-file / --registry-file` and live attribution
/// (spec 15, 16.3). The keys are obviously fake. Only ptys are opened: never a real `/dev/cu.*`
/// device, never Bluetooth.
final class CLIKeyFilesTests: XCTestCase {
    private var drivers: [CLINodeDriver] = []
    private var processes: [CLIProcess] = []
    private var directories: [URL] = []

    override func tearDown() async throws {
        for p in processes { p.kill() }
        for d in drivers { d.stop() }
        for dir in directories { try? FileManager.default.removeItem(at: dir) }
        processes = []
        drivers = []
        directories = []
    }

    // MARK: Fixtures

    private let ownKey = try! CrewKey(bytes: Data(repeating: 0xC0, count: 32))
    private let aliceKey = try! CrewKey(bytes: Data(repeating: 0xA1, count: 32))
    private let bobKey = try! CrewKey(bytes: Data(repeating: 0xB2, count: 32))
    private let strangerKey = try! CrewKey(bytes: Data(repeating: 0x5E, count: 32))
    private let aliceNode: UInt32 = Fixtures.friendNodeNum
    private let strangerNode: UInt32 = 0x4444_0004

    private func link(_ key: CrewKey, uid: String) throws -> String {
        try FriendInvite(personalKey: key, uid: uid, displayName: uid.capitalized).encoded()
    }

    private func tempDirectory() throws -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("meshctl-keyfiles-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        directories.append(url)
        return url
    }

    private func file(_ name: String, _ text: String, in dir: URL) throws -> String {
        let url = dir.appendingPathComponent(name)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url.path
    }

    private func parseWatch(_ extra: [String]) throws -> WatchOptions {
        var warnings: [String] = []
        guard case .watch(let o) = try CLIArguments.parse(["watch"] + extra, warnings: &warnings).get() else {
            throw CLIUsageError("not watch")
        }
        return o
    }

    private func usageError(_ extra: [String]) -> String? {
        var warnings: [String] = []
        if case .failure(let e) = CLIArguments.parse(["watch"] + extra, warnings: &warnings) { return e.message }
        return nil
    }

    /// Every key form a leak could take: base64url, standard base64, hex of the raw bytes.
    private func keyForms(_ key: CrewKey) -> [String] {
        let raw = key.rawBytes
        let b64 = raw.base64EncodedString()
        let url = b64.replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return [url, b64, raw.map { String(format: "%02x", $0) }.joined()]
    }

    private func assertNoKey(_ text: String, _ keys: [CrewKey], file: StaticString = #filePath, line: UInt = #line) {
        for key in keys {
            for form in keyForms(key) {
                XCTAssertFalse(text.contains(form), "a key form leaked", file: file, line: line)
            }
        }
    }

    // MARK: Option parsing

    func testEachFileOptionIsParsed() throws {
        let dir = try tempDirectory()
        let key = try file("own.txt", try link(ownKey, uid: "me") + "\n", in: dir)
        let alice = try file("alice.txt", try link(aliceKey, uid: "alice"), in: dir)
        let bob = try file("bob.txt", try link(bobKey, uid: "bob"), in: dir)
        let registry = try file(
            "reg.json", #"[{"uid":"alice","nodeNum":\#(aliceNode)},{"uid":"bob","nodeNum":4660}]"#, in: dir)

        let o = try parseWatch([
            "--key-file", key, "--friend-file", alice, "--friend-file=\(bob)", "--registry-file", registry,
        ])
        let personal = try XCTUnwrap(o.personal)
        XCTAssertEqual(personal.own.uid, "me")
        XCTAssertEqual(personal.own.personalKey, ownKey)
        XCTAssertEqual(personal.friends.map(\.uid), ["alice", "bob"])
        XCTAssertEqual(
            personal.bindings, [NodeBinding(nodeNum: aliceNode, uid: "alice"), NodeBinding(nodeNum: 4660, uid: "bob")])

        let context = try personal.receiveContext()
        XCTAssertEqual(context.ownUid, "me")
        XCTAssertEqual(context.keys.map(\.owner), ["me", "alice", "bob"])
        XCTAssertEqual(context.registry.owner(of: aliceNode), "alice")

        XCTAssertNil(try parseWatch([]).personal, "no option: no receive context, Draft 9 behaviour")
        XCTAssertNil(try parseWatch(["--key-file", key]).personal?.bindings.first, "the key file alone is enough")
    }

    func testKeyFileReadsStdinAndNeverBothStdinOptions() throws {
        let invite = try link(ownKey, uid: "me")
        let personal = try CLIKeyFiles.load(
            keyFile: "-", friendFiles: [], registryFile: nil, stdin: { Data((invite + "\r\n").utf8) })
        XCTAssertEqual(personal?.own.uid, "me")

        XCTAssertThrowsError(
            try CLIKeyFiles.load(keyFile: "-", friendFiles: [], registryFile: nil, stdin: { Data() })
        ) { XCTAssertEqual(($0 as? CLIUsageError)?.message, "--key-file -: nothing on stdin") }
        XCTAssertThrowsError(
            try CLIKeyFiles.load(keyFile: "-", friendFiles: [], registryFile: nil, stdin: { nil }))

        XCTAssertEqual(
            usageError(["--crew-file", "-", "--key-file", "-"]), "--crew-file - and --key-file - cannot both read stdin")
        XCTAssertNotNil(usageError(["--key-file", "-", "--friend-file", "-"]), "friend files are not stdin")
    }

    func testCrewFileWithKeyFileIsAUsageErrorThatEchoesNoKey() throws {
        // The legacy engine's `start()` would call `requireCrew` and override the personal gate.
        let dir = try tempDirectory()
        let crew = try file("crew.txt", try CrewInvite(crewKey: strangerKey, crewName: "Crew").encoded(), in: dir)
        let key = try file("me.txt", try link(ownKey, uid: "me"), in: dir)
        let message = try XCTUnwrap(usageError(["--crew-file", crew, "--key-file", key]))
        XCTAssertTrue(message.contains("--crew-file") && message.contains("--key-file"), message)
        for form in keyForms(ownKey) + keyForms(strangerKey) { XCTAssertFalse(message.contains(form)) }
        XCTAssertNotNil(usageError(["--crew", "festymesh://not-read", "--key-file", key]), "the development flag too")
        XCTAssertNil(usageError(["--key-file", key]), "each alone stays valid")
    }

    func testMissingAndMalformedFilesAreUsageErrorsThatEchoNothing() throws {
        let dir = try tempDirectory()
        let good = try file("own.txt", try link(ownKey, uid: "me"), in: dir)
        let crewLink = try CrewInvite(crewKey: aliceKey, crewName: "Crew").encoded()
        let garbageKey = try file("junk.txt", "festymesh://friend?v=1&id=zz&k=\(keyForms(aliceKey)[0])", in: dir)
        let crew = try file("crew.txt", crewLink, in: dir)
        let badRegistry = try file("bad.json", #"{"uid":"alice","nodeNum":1}"#, in: dir)
        let badNode = try file("badnode.json", #"[{"uid":"alice","nodeNum":0}]"#, in: dir)
        let noUid = try file("nouid.json", #"[{"uid":"","nodeNum":7}]"#, in: dir)
        let missingField = try file("missing.json", #"[{"uid":"alice"}]"#, in: dir)
        let notJSON = try file("notjson.json", "not json \(keyForms(aliceKey)[0])", in: dir)
        let huge = try file("huge.txt", String(repeating: "a", count: CLIKeyFiles.maxFileBytes + 1), in: dir)
        let missing = dir.appendingPathComponent("nope.txt").path
        let sameKey = try file("samekey.txt", try link(ownKey, uid: "other"), in: dir)

        let cases: [(args: [String], expect: String)] = [
            (["--key-file", missing], "--key-file: cannot read"),
            (["--key-file", garbageKey], "--key-file: not a valid friend invite ("),
            (["--key-file", crew], "--key-file: not a valid friend invite (badScheme)"),
            (["--key-file", huge], "--key-file: file is too large"),
            (["--key-file", good, "--friend-file", missing], "--friend-file: cannot read"),
            (["--key-file", good, "--friend-file", crew], "--friend-file: not a valid friend invite (badScheme)"),
            (["--key-file", good, "--registry-file", missing], "--registry-file: cannot read"),
            (["--key-file", good, "--registry-file", badRegistry], "--registry-file: must be a JSON array"),
            (["--key-file", good, "--registry-file", notJSON], "--registry-file: must be a JSON array"),
            (["--key-file", good, "--registry-file", missingField], "--registry-file: must be a JSON array"),
            (["--key-file", good, "--registry-file", badNode], "every nodeNum must be a node number"),
            (["--key-file", good, "--registry-file", noUid], "every uid must be 1 to 64 bytes"),
            (["--friend-file", good], "--friend-file needs --key-file"),
            (["--registry-file", good], "--registry-file needs --key-file"),
            (["--key-file", good, "--friend-file", sameKey], "the same key is held twice"),
        ]
        for (args, expect) in cases {
            let message = try XCTUnwrap(usageError(args), "no error for \(args)")
            XCTAssertTrue(message.contains(expect), "\(args): \(message)")
            assertNoKey(message, [ownKey, aliceKey, bobKey])
            XCTAssertFalse(message.contains("festymesh://"), message)
        }
    }

    func testTwoInvitesForOnePersonAndForTheOwnUidAreRefused() throws {
        let dir = try tempDirectory()
        let own = try file("own.txt", try link(ownKey, uid: "me"), in: dir)
        let alice1 = try file("a1.txt", try link(aliceKey, uid: "alice"), in: dir)
        let alice2 = try file("a2.txt", try link(bobKey, uid: "alice"), in: dir)
        let me = try file("me.txt", try link(bobKey, uid: "me"), in: dir)
        XCTAssertTrue(
            try XCTUnwrap(usageError(["--key-file", own, "--friend-file", alice1, "--friend-file", alice2]))
                .contains("two invites for the same person"))
        XCTAssertTrue(
            try XCTUnwrap(usageError(["--key-file", own, "--friend-file", me])).contains("your own uid"))
    }

    func testPersonalKeysDescriptionsHoldNoKeyBytes() throws {
        let personal = CLIPersonalKeys(
            own: FriendInvite(personalKey: ownKey, uid: "me", displayName: "Me"),
            friends: [FriendInvite(personalKey: aliceKey, uid: "alice", displayName: "Alice")])
        for text in ["\(personal)", String(reflecting: personal), "\(try personal.receiveContext())"] {
            assertNoKey(text, [ownKey, aliceKey])
        }
        var dumped = ""
        dump(try personal.receiveContext(), to: &dumped)
        assertNoKey(dumped, [ownKey, aliceKey])
    }

    func testHelpListsTheOptionsWithoutAnInviteOrKey() {
        let text = CLIUsage.text
        for option in ["--key-file PATH|-", "--friend-file PATH", "--registry-file PATH"] {
            XCTAssertTrue(text.contains(option), option)
        }
        XCTAssertFalse(text.contains("festymesh://friend?v="))
    }

    // MARK: Formatting

    func testPacketLineAndJSONCarryTheAttribution() throws {
        var packet = ReceivedPacket(from: aliceNode, id: 7, portNum: 3, payload: Data())
        let plain = CLIFormat.packetLine(packet)
        XCTAssertFalse(plain.contains("["), "no attribution: the line is as before")
        XCTAssertNil(CLIFormat.packetJSON(packet, nowMs: 1, includeSummary: false)["attribution"])

        packet.attribution = .person(uid: "alice", viaChannelKey: true)
        let line = CLIFormat.packetLine(packet)
        XCTAssertTrue(line.contains("from !22220002 [person alice via channel] to broadcast"), line)
        let json = try XCTUnwrap(CLIFormat.packetJSON(packet, nowMs: 1, includeSummary: false)["attribution"] as? [String: String])
        XCTAssertEqual(json, ["kind": "person", "uid": "alice", "via": "channel"])

        packet.attribution = .person(uid: "me", viaChannelKey: false)
        XCTAssertTrue(CLIFormat.packetLine(packet).contains("[person me via node]"))

        packet.attribution = .notAttributed
        XCTAssertTrue(CLIFormat.packetLine(packet).contains("from !22220002 [not attributed] to"))
        XCTAssertEqual(
            CLIFormat.packetJSON(packet, nowMs: 1, includeSummary: false)["attribution"] as? [String: String],
            ["kind": "notAttributed"])
    }

    // MARK: watch against a scripted node on a pty

    private struct WatchRig {
        var driver: CLINodeDriver
        var process: CLIProcess
    }

    private func startWatch(json: Bool, withRegistry: Bool = true) throws -> WatchRig {
        _ = try CLIProcess.requireBinary()
        let dir = try tempDirectory()
        let node = MockNode()
        let driver = try CLINodeDriver(node: node)
        driver.start()
        drivers.append(driver)
        let registry =
            #"[{"uid":"alice","nodeNum":\#(aliceNode)}]"#
        var args = [
            "watch", "--port", driver.slavePath, "--duration", "40",
            "--key-file", try file("own.txt", try link(ownKey, uid: "me"), in: dir),
            "--friend-file", try file("alice.txt", try link(aliceKey, uid: "alice"), in: dir),
        ]
        if withRegistry { args += ["--registry-file", try file("reg.json", registry, in: dir)] }
        if json { args.append("--json") }
        let process = try CLIProcess(args)
        processes.append(process)
        return WatchRig(driver: driver, process: process)
    }

    private func varint(_ value: UInt64) -> [UInt8] {
        var v = value
        var out: [UInt8] = []
        while v >= 0x80 {
            out.append(UInt8(v & 0x7F) | 0x80)
            v >>= 7
        }
        out.append(UInt8(v))
        return out
    }

    /// A position as a node that could not decrypt it hands it over: `Data{portnum, payload}` under
    /// `key`'s channel layer, with the key's channel hash in `channel`.
    private func sealedPosition(_ key: CrewKey, from: UInt32, id: UInt32) throws -> FromRadio {
        let payload = try Fixtures.position(latI: 374_220_000, lngI: -1_220_840_000, time: 1_700_000_000).serializedData()
        var plain = Data([0x08] + varint(UInt64(PortNum.positionApp.rawValue)))
        plain.append(contentsOf: [0x12] + varint(UInt64(payload.count)))
        plain.append(payload)
        var p = MeshPacket()
        p.from = from
        p.to = MeshKit.broadcastNode
        p.id = id
        p.channel = UInt32(ChannelLayer.channelHash(of: key))
        p.encrypted = try ChannelLayer.crypt(plain, psk: key.channelPSK, packetId: id, from: from)
        p.hopLimit = 2
        p.hopStart = 3
        p.rxSnr = 4
        return Fixtures.fromRadio(p)
    }

    private func jsonObject(_ line: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any], line)
    }

    func testWatchPrintsAFriendsEncryptedPositionAttributedAndCountsTheDrops() async throws {
        let rig = try startWatch(json: true)
        let ready = await rig.process.waitForOutput("handshakeComplete")
        XCTAssertTrue(ready, rig.process.stdout + rig.process.stderr)

        // In order over the pty: a registered key from an unregistered node, a key nobody holds
        // (a stranger), then the friend's own position from the friend's node.
        await rig.driver.push([
            try sealedPosition(aliceKey, from: strangerNode, id: 0x0A00_0001),
            try sealedPosition(strangerKey, from: aliceNode, id: 0x0A00_0002),
            try sealedPosition(aliceKey, from: aliceNode, id: 0x0A00_0003),
        ])
        let attributed = await rig.process.waitForOutput("\"attribution\"")
        XCTAssertTrue(attributed, rig.process.stdout + rig.process.stderr)
        rig.process.interrupt()
        let status = await rig.process.waitForExit()
        XCTAssertEqual(status, 0, rig.process.stderr)

        let objects = try rig.process.stdoutLines.map(jsonObject)
        let packets = objects.filter { $0["event"] as? String == "packet" && $0["port"] as? String != nil }
        let friends = packets.filter { $0["from"] as? String == "!22220002" }
        XCTAssertEqual(friends.count, 1, "only the friend's own position is shown")
        let friend = try XCTUnwrap(friends.first)
        XCTAssertEqual(friend["id"] as? Int, 0x0A00_0003)
        XCTAssertEqual(friend["attribution"] as? [String: String], ["kind": "person", "uid": "alice", "via": "channel"])
        XCTAssertFalse(
            packets.contains { $0["from"] as? String == "!44440004" }, "an unregistered node's packet is never shown")
        XCTAssertTrue(objects.contains { $0["event"] as? String == "position" && $0["node"] as? String == "!22220002" })

        let counters = try XCTUnwrap(objects.last { $0["event"] as? String == "receiveCounters" })
        XCTAssertEqual(counters["unboundNode"] as? Int, 1)
        XCTAssertEqual(counters["noKey"] as? Int, 1)
        XCTAssertEqual(counters["repeated"] as? Int, 0)
        assertNoKey(rig.process.stdout + rig.process.stderr, [ownKey, aliceKey, bobKey, strangerKey])
    }

    func testWatchTextLineNamesThePersonAndTheCountersLine() async throws {
        let rig = try startWatch(json: false)
        let ready = await rig.process.waitForOutput("handshake complete")
        XCTAssertTrue(ready, rig.process.stdout + rig.process.stderr)
        await rig.driver.push([try sealedPosition(aliceKey, from: aliceNode, id: 0x0A00_0010)])
        let seen = await rig.process.waitForOutput("[person alice via channel]")
        XCTAssertTrue(seen, rig.process.stdout)
        rig.process.interrupt()
        let status = await rig.process.waitForExit()
        XCTAssertEqual(status, 0, rig.process.stderr)
        XCTAssertTrue(
            rig.process.stdout.contains("from !22220002 [person alice via channel] to broadcast"), rig.process.stdout)
        XCTAssertTrue(
            rig.process.stdout.contains("receive counters: unboundNode 0, noKey 0, repeated 0, stalePosition 0"),
            rig.process.stdout)
    }

    func testWatchWithoutARegistryAttributesNothing() async throws {
        let rig = try startWatch(json: true, withRegistry: false)
        let ready = await rig.process.waitForOutput("handshakeComplete")
        XCTAssertTrue(ready, rig.process.stdout + rig.process.stderr)
        await rig.driver.push([try sealedPosition(aliceKey, from: aliceNode, id: 0x0A00_0020)])
        let dropped = await rig.process.waitForOutput("dropped packet from")
        XCTAssertTrue(dropped, rig.process.stdout)
        rig.process.interrupt()
        let status = await rig.process.waitForExit()
        XCTAssertEqual(status, 0, rig.process.stderr)
        let objects = try rig.process.stdoutLines.map(jsonObject)
        XCTAssertFalse(objects.contains { $0["attribution"] != nil }, "nothing is attributed")
        XCTAssertEqual(objects.last { $0["event"] as? String == "receiveCounters" }?["unboundNode"] as? Int, 1)
    }

    func testWatchWithoutKeyOptionsPrintsNoAttributionAndNoCounters() async throws {
        _ = try CLIProcess.requireBinary()
        let driver = try CLINodeDriver(node: MockNode())
        driver.start()
        drivers.append(driver)
        let p = try CLIProcess(["watch", "--port", driver.slavePath, "--duration", "40", "--json"])
        processes.append(p)
        let ready = await p.waitForOutput("handshakeComplete")
        XCTAssertTrue(ready, p.stdout + p.stderr)
        p.interrupt()
        let status = await p.waitForExit()
        XCTAssertEqual(status, 0, p.stderr)
        XCTAssertFalse(p.stdout.contains("receiveCounters"))
        XCTAssertFalse(p.stdout.contains("attribution"))
    }

    func testKeyFileFromStdinIsUsedByTheProcess() async throws {
        let dir = try tempDirectory()
        let missing = dir.appendingPathComponent("nope.txt").path
        let r = try await cliRun(
            ["watch", "--key-file", "-", "--friend-file", missing], stdin: Data(try link(ownKey, uid: "me").utf8))
        XCTAssertEqual(r.status, 2, "the stdin key parsed; the missing friend file is the error")
        XCTAssertTrue(r.stderr.contains("--friend-file: cannot read"), r.stderr)
        assertNoKey(r.stdout + r.stderr, [ownKey])
    }
}
