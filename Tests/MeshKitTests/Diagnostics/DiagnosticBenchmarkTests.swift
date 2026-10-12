import Foundation
import XCTest
@testable import MeshKit

/// Prints the cost of the recorder. Does nothing unless `MESHKIT_BENCH=1`; it asserts no timing.
/// `MESHKIT_BENCH=1 swift test --scratch-path .build-impl-1 --filter DiagnosticBenchmark`
final class DiagnosticBenchmarkTests: XCTestCase {
    func testRecordFiftyThousandEventsIntoAFileStore() async throws {
        // A plain return, not `XCTSkip`: check.sh reads "with 0 failures", which a skip count breaks.
        guard ProcessInfo.processInfo.environment["MESHKIT_BENCH"] == "1" else { return }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("diag-bench-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        var config = DiagnosticLogConfig()
        config.streamCapacity = 100_000          // measure the cost, not the drop policy
        let log = DiagnosticLog(store: FileDiagnosticStore(directory: directory), config: config)
        let total = 50_000
        let kinds: [DiagnosticKind] = [
            .outbound(msgId: DiagnosticMsgId(0x0123_4567_89AB_CDEF), bytes: 42, state: .heardOnMesh, attempt: 1, failure: nil),
            .incomingText(from: NodeTag(0xCEFE), msgId: DiagnosticMsgId(0x1111_2222_3333_4444), bytes: 17, isReply: false),
            .sessionState(state: .ready, attempt: nil),
            .positionReceived(node: NodeTag(0x1001), present: true, ageSec: 12),
            .packetResult(packetId: 123_456, outcome: DiagnosticCode("packet.handed_to_node")),
        ]

        let clock = ContinuousClock()
        let recordStart = clock.now
        for i in 0..<total { log.record(kinds[i % kinds.count]) }
        let recordTime = clock.now - recordStart
        let writeStart = clock.now
        await log.flush()
        let writeTime = clock.now - writeStart

        let counters = await log.counters()
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])
        let bytes = try files.reduce(0) { $0 + (try $1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) }
        let perCallNs = Double(recordTime.components.attoseconds) / 1e9 / Double(total)
            + Double(recordTime.components.seconds) * 1e9 / Double(total)
        let writeMs = Double(writeTime.components.seconds) * 1e3 + Double(writeTime.components.attoseconds) / 1e15
        print("""
            DiagnosticBenchmark: events=\(total) written=\(counters.written) dropped=\(counters.dropped) \
            writeFailures=\(counters.writeFailures)
            DiagnosticBenchmark: record() average on the caller = \(Int(perCallNs)) ns
            DiagnosticBenchmark: flush after the loop (rest of the writes) = \(Int(writeMs)) ms
            DiagnosticBenchmark: bytes on disk = \(bytes), per event = \(bytes / max(1, counters.written))
            """)
    }
}
