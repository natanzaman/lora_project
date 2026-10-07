import Foundation
import MeshKit

enum CLIRecordCommand {
    /// Message counts of a capture directory, read cheaply from the index.
    struct Count: Equatable, Sendable {
        var fromNode = 0
        var toNode = 0
        var total: Int { fromNode + toNode }
    }

    /// Fixtures from real hardware belong to another workflow: never write there by accident.
    static func isProtectedDirectory(_ path: String) -> Bool {
        let expanded = (path as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded).standardizedFileURL.resolvingSymlinksInPath()
        let parts = url.pathComponents
        guard parts.count >= 3 else { return false }
        for i in 0...(parts.count - 3)
        where parts[i] == "Tests" && parts[i + 1] == "Fixtures" && parts[i + 2] == "real" {
            return true
        }
        return false
    }

    static func count(directory: URL) -> Count {
        let index = directory.appendingPathComponent(RecordingTransport.indexFileName)
        guard let data = try? Data(contentsOf: index) else { return Count() }
        var c = Count()
        let decoder = JSONDecoder()
        struct Line: Decodable { var dir: CaptureEntry.Direction }
        for line in data.split(separator: 0x0A, omittingEmptySubsequences: true) {
            guard let entry = try? decoder.decode(Line.self, from: Data(line)) else { continue }
            switch entry.dir {
            case .from: c.fromNode += 1
            case .to: c.toNode += 1
            case .state, .debug: break
            }
        }
        return c
    }

    static func countText(_ c: Count) -> String {
        "captured \(c.total) messages (\(c.fromNode) from the node, \(c.toNode) to it)"
    }

    static func run(_ o: RecordOptions, transport: MeshTransport, env: CLIEnvironment) async -> Int32 {
        guard !isProtectedDirectory(o.outDirectory) else {
            env.out.err(
                "error: refusing to record into Tests/Fixtures/real (\(o.outDirectory)): that directory belongs to the real-capture workflow. Choose another --out.")
            return 2
        }
        let directory = URL(fileURLWithPath: (o.outDirectory as NSString).expandingTildeInPath, isDirectory: true)
        let recording = RecordingTransport(wrapping: transport, directory: directory, clock: env.clock)
        if let problem = recording.lastRecordingError {
            env.out.err("error: \(problem)")
            return 1
        }

        let session = Session(
            transport: recording, clock: env.clock,
            config: SessionConfig(handshakeTimeoutMs: o.connection.sessionHandshakeTimeoutMs))
        let events = await session.sessionEvents()
        env.out.err("recording to \(directory.path)")
        await session.start()

        let printer = CLIEventPrinter(env: env, json: false, debug: o.debug)
        let clock = env.clock
        let out = env.out
        _ = await CLIRace.run(
            timeoutMs: o.durationSeconds.map(CLITime.ms), clock: clock, stop: env.stop
        ) { @Sendable in
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    // Only the link's story: packet traffic goes to the capture, not the screen.
                    for await event in events {
                        switch event {
                        case .state, .handshakeComplete, .debugText, .log: printer.session(event)
                        default: break
                        }
                    }
                }
                group.addTask {
                    var last = Count()
                    while !Task.isCancelled {
                        let now = count(directory: directory)
                        if now != last {
                            last = now
                            out.out("[" + CLIFormat.timestamp(clock.nowMs()) + "] " + countText(now))
                        }
                        do { try await clock.sleep(forMs: 1_000) } catch { return }
                    }
                }
                await group.waitForAll()
            }
        }
        await session.stop()

        let final = count(directory: directory)
        env.out.out("\(countText(final)) in \(directory.path)")
        if let problem = recording.lastRecordingError {
            env.out.err("error: the capture is incomplete: \(problem)")
            return 1
        }
        return 0
    }
}
