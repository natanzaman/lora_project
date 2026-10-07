import Foundation
import XCTest

@testable import MeshKit

/// `meshctl channel-psk` / `channel-name` (for node configuration scripts) and the
/// `--crew` development-only warning. No node or port is involved.
final class CLIChannelTests: XCTestCase {
    private var dirs: [URL] = []

    override func setUpWithError() throws {
        _ = try CLIProcess.requireBinary()
    }

    override func tearDown() {
        for dir in dirs { try? FileManager.default.removeItem(at: dir) }
        dirs = []
        super.tearDown()
    }

    /// `key1` of `spec/vectors/crew_key.json`.
    private static let vectorKey = Data((0..<32).map { UInt8($0) })
    private static let vectorPSKHex = "cb902a2b658ddaf6ee0521c80230213ca910ebd6d96ce9c7a6121eb77ee00b09"
    private static let vectorChannelName = "fm4febea63"

    private struct Crew {
        var key: CrewKey
        var link: String
        /// The `k=` value: the crew key as it appears in the link.
        var keyParam: String
        var file: URL
    }

    private func crew(key bytes: Data = vectorKey) throws -> Crew {
        let key = try CrewKey(bytes: bytes)
        let link = try CrewInvite(crewKey: key, crewName: "Config Test").encoded()
        let k = try XCTUnwrap(link.split(separator: "&").first { $0.hasPrefix("k=") })
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("meshctl-channel-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        dirs.append(dir)
        let file = dir.appendingPathComponent("crew.txt")
        try (link + "\n").write(to: file, atomically: true, encoding: .utf8)
        return Crew(key: key, link: link, keyParam: String(k.dropFirst(2)), file: file)
    }

    private func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

    private func assertNoSecret(_ r: CLIRunResult, _ c: Crew, file: StaticString = #filePath, line: UInt = #line) {
        for secret in [c.keyParam, c.link, c.key.rawBytes.base64EncodedString(), hex(c.key.rawBytes)] {
            XCTAssertFalse(r.stdout.contains(secret), "stdout leaks the crew key", file: file, line: line)
            XCTAssertFalse(r.stderr.contains(secret), "stderr leaks the crew key", file: file, line: line)
        }
    }

    // MARK: channel-psk

    func testChannelPSKPrintsTheDerivedPSKAndNothingElse() async throws {
        let c = try crew()
        let r = try await cliRun(["channel-psk", "--crew-file", c.file.path])
        XCTAssertEqual(r.status, 0, r.stderr)
        let expected = "base64:" + c.key.channelPSK.base64EncodedString()
        XCTAssertEqual(r.stdout, expected + "\n")
        XCTAssertEqual(r.stderr, "")
        // Standard base64 with padding: 32 bytes are 44 characters ending in one '='.
        let value = String(expected.dropFirst("base64:".count))
        XCTAssertEqual(value.count, 44)
        XCTAssertTrue(value.hasSuffix("=") && !value.hasSuffix("=="))
        let decoded = try XCTUnwrap(Data(base64Encoded: value))
        XCTAssertEqual(hex(decoded), Self.vectorPSKHex, "matches spec/vectors/crew_key.json key1")
        XCTAssertNotEqual(decoded, c.key.rawBytes, "the node gets the derived PSK, never the crew key")
        assertNoSecret(r, c)
    }

    func testChannelPSKForAnotherKeyMatchesCrewKey() async throws {
        let c = try crew(key: Data((0..<32).map { UInt8(0xC0 ^ $0) }))
        let r = try await cliRun(["channel-psk", "--crew-file=\(c.file.path)"])
        XCTAssertEqual(r.status, 0, r.stderr)
        XCTAssertEqual(r.stdout, "base64:\(c.key.channelPSK.base64EncodedString())\n")
        assertNoSecret(r, c)
    }

    func testChannelNamePrintsFmPlusKeyId() async throws {
        let c = try crew()
        let r = try await cliRun(["channel-name", "--crew-file", c.file.path])
        XCTAssertEqual(r.status, 0, r.stderr)
        XCTAssertEqual(r.stdout, Self.vectorChannelName + "\n")
        XCTAssertEqual(r.stdout, c.key.channelName + "\n")
        XCTAssertEqual(r.stderr, "")
        assertNoSecret(r, c)
    }

    func testCrewFileDashReadsTheLinkFromStdin() async throws {
        let c = try crew()
        let psk = try await cliRun(["channel-psk", "--crew-file", "-"], stdin: Data((c.link + "\n").utf8))
        XCTAssertEqual(psk.status, 0, psk.stderr)
        XCTAssertEqual(psk.stdout, "base64:\(c.key.channelPSK.base64EncodedString())\n")
        assertNoSecret(psk, c)
        let name = try await cliRun(["channel-name", "--crew-file", "-"], stdin: Data(c.link.utf8))
        XCTAssertEqual(name.status, 0, name.stderr)
        XCTAssertEqual(name.stdout, Self.vectorChannelName + "\n")
    }

    // MARK: --crew warning

    func testCrewFlagWorksButWarnsOnStderr() async throws {
        let c = try crew()
        let r = try await cliRun(["channel-name", "--crew", c.link])
        XCTAssertEqual(r.status, 0, r.stderr)
        XCTAssertEqual(r.stdout, Self.vectorChannelName + "\n", "the warning never goes to stdout")
        XCTAssertTrue(r.stderr.contains("warning"), r.stderr)
        XCTAssertTrue(r.stderr.contains("development only"), r.stderr)
        XCTAssertTrue(r.stderr.contains("--crew-file"), r.stderr)
        assertNoSecret(r, c)
    }

    func testCrewFlagWarnsForEveryCommandEvenWhenItFails() async throws {
        let c = try crew()
        let cases: [[String]] = [
            ["send-text", "", "--crew", c.link],           // usage error: empty crew text
            ["send-text", "hi", "--crew", c.link],         // runtime error: no port
            ["watch", "--crew", c.link],                   // runtime error: no port
            ["channel-psk", "--crew", c.link],             // works
        ]
        for args in cases {
            let r = try await cliRun(args)
            XCTAssertTrue(r.stderr.contains("development only"), "\(args[0]): \(r.stderr)")
            assertNoSecret(r, c)
        }
        let quiet = try await cliRun(["send-text", "hi", "--crew-file", c.file.path])
        XCTAssertFalse(quiet.stderr.contains("development only"), quiet.stderr)
    }

    func testHelpPresentsCrewFileFirstAndCrewAsDevelopmentOnly() async throws {
        let r = try await cliRun(["--help"])
        XCTAssertEqual(r.status, 0)
        for command in ["channel-psk", "channel-name"] { XCTAssertTrue(r.stdout.contains(command), command) }
        let file = try XCTUnwrap(r.stdout.range(of: "--crew-file"))
        let link = try XCTUnwrap(r.stdout.range(of: "--crew \""))
        XCTAssertLessThan(file.lowerBound, link.lowerBound)
        let crewLine = r.stdout.split(separator: "\n").first { $0.contains("--crew \"") }
        XCTAssertTrue(crewLine?.contains("Development only") == true, String(crewLine ?? ""))
    }

    // MARK: Errors never echo the key

    func testErrorsNeverEchoTheLinkOrKey() async throws {
        let c = try crew()
        let dir = c.file.deletingLastPathComponent()
        // Right key, wrong id: parses far enough to hold the key, then fails.
        let mismatched = c.link.replacingOccurrences(
            of: "id=\(c.key.channelName.dropFirst(2))", with: "id=00000000")
        XCTAssertNotEqual(mismatched, c.link)
        let mismatchedFile = dir.appendingPathComponent("mismatch.txt")
        try mismatched.write(to: mismatchedFile, atomically: true, encoding: .utf8)
        let wrongVersion = c.link.replacingOccurrences(of: "v=1", with: "v=2")
        let versionFile = dir.appendingPathComponent("version.txt")
        try wrongVersion.write(to: versionFile, atomically: true, encoding: .utf8)

        let cases: [(args: [String], stdin: Data?, expect: String)] = [
            (["channel-psk"], nil, "needs --crew-file"),
            (["channel-name"], nil, "needs --crew-file"),
            (["channel-psk", "--crew-file", mismatchedFile.path], nil, "keyIdMismatch"),
            (["channel-name", "--crew-file", versionFile.path], nil, "unsupportedVersion"),
            (["channel-psk", "--crew-file", dir.appendingPathComponent("missing").path], nil, "cannot read"),
            (["channel-psk", "--crew-file", "-"], Data(), "no crew link on stdin"),
            (["channel-psk", "--crew-file", "-"], Data(mismatched.utf8), "keyIdMismatch"),
            (["channel-psk", c.link], nil, "crew link"),
            (["channel-psk", "--crew-file", c.file.path, "extra"], nil, "unexpected argument"),
            (["channel-psk", "--crew-file", c.file.path, "--crew", c.link], nil, "not both"),
            (["channel-name", "--crew", mismatched], nil, "keyIdMismatch"),
        ]
        for (args, stdin, expect) in cases {
            let r = try await cliRun(args, stdin: stdin)
            XCTAssertEqual(r.status, 2, "\(args.first ?? "") \(expect): \(r.stderr)")
            XCTAssertEqual(r.stdout, "", "nothing on stdout for a script to mistake for a PSK")
            XCTAssertTrue(r.stderr.contains(expect), "expected '\(expect)': \(r.stderr)")
            assertNoSecret(r, c)
        }
    }
}
