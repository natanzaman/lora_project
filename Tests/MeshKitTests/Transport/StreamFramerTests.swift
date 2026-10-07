import XCTest
@testable import MeshKit

/// Deterministic RNG so failures reproduce.
private struct StreamFramerTestsRNG: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

final class StreamFramerTests: XCTestCase {
    // MARK: helpers

    private func wire(_ payload: [UInt8]) -> Data {
        // `try!` is fine: tests only call this with valid sizes.
        try! StreamFramer.frame(Data(payload))
    }

    private func text(_ s: String) -> Data { Data(s.utf8) }

    private func lossy(_ bytes: [UInt8]) -> String { String(decoding: bytes, as: UTF8.self) }

    private func pushWhole(_ data: Data) -> [StreamFrame] {
        var f = StreamFramer()
        return f.push(data)
    }

    private func pushChunks(_ data: Data, sizes: [Int]) -> [StreamFrame] {
        var f = StreamFramer()
        var out: [StreamFrame] = []
        var i = 0
        var k = 0
        while i < data.count {
            let size = max(1, sizes[k % sizes.count])
            let end = min(data.count, i + size)
            out += f.push(data.subdata(in: (data.startIndex + i)..<(data.startIndex + end)))
            i = end
            k += 1
        }
        return out
    }

    private func payload(_ n: Int, seed: UInt8 = 1) -> [UInt8] {
        (0..<n).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ Int(seed)) }
    }

    /// Text, frames (one with 94 C3 inside its payload), a lone 0x94 in text,
    /// a 512-byte frame, and a trailing partial line before a last frame.
    private func mixedStream() -> (data: Data, expected: [StreamFrame]) {
        let a: [UInt8] = [0x01, 0x94, 0xC3, 0x00, 0x05, 0x02]
        let b = payload(512, seed: 9)
        let c: [UInt8] = [0xAA]
        let d: [UInt8] = [0x10, 0x20, 0x30]
        var data = Data()
        data.append(text("boot\r\n"))
        data.append(wire(a))
        data.append(text("log line\n"))
        data.append(wire(b))
        data.append(Data([0x78, 0x94, 0x79, 0x0A]))   // "x<94>y\n"
        data.append(wire(c))
        data.append(text("tail"))                      // partial line, no terminator
        data.append(wire(d))
        let expected: [StreamFrame] = [
            .debugText("boot"),
            .packet(Data(a)),
            .debugText("log line"),
            .packet(Data(b)),
            .debugText("x\u{FFFD}y"),
            .packet(Data(c)),
            .debugText("tail"),
            .packet(Data(d)),
        ]
        return (data, expected)
    }

    // MARK: basics

    func testConstants() {
        XCTAssertEqual(StreamFramer.startByte1, 0x94)
        XCTAssertEqual(StreamFramer.startByte2, 0xC3)
        XCTAssertEqual(StreamFramer.maxPayloadBytes, 512)
    }

    func testSingleFrame() {
        var f = StreamFramer()
        let out = f.push(Data([0x94, 0xC3, 0x00, 0x03, 1, 2, 3]))
        XCTAssertEqual(out, [.packet(Data([1, 2, 3]))])
        XCTAssertEqual(f.resyncCount, 0)
    }

    func testConcatenatedFramesAndText() {
        let (data, expected) = mixedStream()
        XCTAssertEqual(pushWhole(data), expected)
    }

    func testBackToBackFramesOnly() {
        var data = Data()
        for i in 1...5 { data.append(wire(payload(i * 3, seed: UInt8(i)))) }
        let out = pushWhole(data)
        XCTAssertEqual(out, (1...5).map { .packet(Data(payload($0 * 3, seed: UInt8($0)))) })
    }

    func testEmptyPushIsNoOp() {
        var f = StreamFramer()
        XCTAssertEqual(f.push(Data()), [])
        XCTAssertEqual(f.flush(), [])
    }

    // MARK: fragmentation

    func testByteAtATimeMatchesWhole() {
        let (data, expected) = mixedStream()
        XCTAssertEqual(pushChunks(data, sizes: [1]), expected)
    }

    func testEveryTwoWaySplitMatchesWhole() {
        let (data, expected) = mixedStream()
        for cut in 0...data.count {
            var f = StreamFramer()
            var out = f.push(data.prefix(cut))
            out += f.push(data.suffix(from: data.startIndex + cut))
            XCTAssertEqual(out, expected, "split at \(cut)")
            if out != expected { return }
        }
    }

    func testRandomChunkingSeeded() {
        let (data, expected) = mixedStream()
        var rng = StreamFramerTestsRNG(seed: 0xC0FFEE)
        for _ in 0..<300 {
            let sizes = (0..<8).map { _ in Int.random(in: 1...64, using: &rng) }
            XCTAssertEqual(pushChunks(data, sizes: sizes), expected, "sizes \(sizes)")
        }
    }

    func testHeaderSplitAcrossPushes() {
        let whole = Array(wire([7, 8, 9]))
        for cut in 1...3 {   // after 94, after C3, after hi
            var f = StreamFramer()
            XCTAssertEqual(f.push(Data(whole[0..<cut])), [], "cut \(cut) must hold back")
            XCTAssertEqual(f.push(Data(whole[cut...])), [.packet(Data([7, 8, 9]))], "cut \(cut)")
            XCTAssertEqual(f.resyncCount, 0)
        }
    }

    func testBodySplitAcrossPushes() {
        var f = StreamFramer()
        XCTAssertEqual(f.push(Data([0x94, 0xC3, 0x00, 0x04, 1, 2])), [])
        XCTAssertEqual(f.push(Data([3])), [])
        XCTAssertEqual(f.push(Data([4])), [.packet(Data([1, 2, 3, 4]))])
    }

    func testTrailingFirstStartByteIsHeldBackNotEmittedAsText() {
        var f = StreamFramer()
        XCTAssertEqual(f.push(Data([0x41, 0x0A, 0x94])), [.debugText("A")])
        XCTAssertEqual(f.push(Data([0xC3, 0x00, 0x01, 0x55])), [.packet(Data([0x55]))])
        XCTAssertEqual(f.resyncCount, 0)
    }

    // MARK: resynchronization

    func test94FollowedByNonC3IsJunkText() {
        var f = StreamFramer()
        let out = f.push(Data([0x94, 0x41, 0x0A]))
        XCTAssertEqual(out, [.debugText("\u{FFFD}A")])
        XCTAssertEqual(f.resyncCount, 1)
    }

    func test9494C3StillYieldsPacket() {
        var f = StreamFramer()
        let out = f.push(Data([0x94, 0x94, 0xC3, 0x00, 0x01, 0xEE]))
        // The first 0x94 is junk text, flushed before the frame to keep order.
        XCTAssertEqual(out, [.debugText("\u{FFFD}"), .packet(Data([0xEE]))])
        XCTAssertEqual(f.resyncCount, 1)
    }

    func test9494C3SplitByteAtATime() {
        let data = Data([0x94, 0x94, 0xC3, 0x00, 0x01, 0xEE])
        XCTAssertEqual(pushChunks(data, sizes: [1]), pushWhole(data))
    }

    func testLength513IsRejectedAndRealFrameAfterIsParsed() {
        var data = Data([0x94, 0xC3, 0x02, 0x01])
        data.append(wire([1, 2, 3]))
        var f = StreamFramer()
        let out = f.push(data)
        XCTAssertEqual(out, [.debugText(lossy([0x94, 0xC3, 0x02, 0x01])), .packet(Data([1, 2, 3]))])
        XCTAssertEqual(f.resyncCount, 1)
    }

    func testRealFrameStartInsideRejectedHeaderIsFound() {
        // 94 C3 02 94 reads as length 0x0294 = 660 (rejected); the real frame starts at the 4th byte.
        var f = StreamFramer()
        let out = f.push(Data([0x94, 0xC3, 0x02, 0x94, 0xC3, 0x00, 0x01, 0x77]))
        XCTAssertEqual(out, [.debugText(lossy([0x94, 0xC3, 0x02])), .packet(Data([0x77]))])
        XCTAssertEqual(f.resyncCount, 1)
    }

    func testLength512AcceptedAnd513Rejected() {
        let ok = payload(512)
        XCTAssertEqual(pushWhole(wire(ok)), [.packet(Data(ok))])

        var f = StreamFramer()
        var bad = Data([0x94, 0xC3, 0x02, 0x01])
        bad.append(Data(payload(513)))
        let out = f.push(bad)
        XCTAssertFalse(out.contains { if case .packet = $0 { return true } else { return false } })
        XCTAssertGreaterThanOrEqual(f.resyncCount, 1)
    }

    func testHugeLengthRejected() {
        var f = StreamFramer()
        let out = f.push(Data([0x94, 0xC3, 0xFF, 0xFF, 0x0A]))
        XCTAssertEqual(out, [.debugText(lossy([0x94, 0xC3, 0xFF, 0xFF]))])
        XCTAssertEqual(f.resyncCount, 1)
    }

    func testZeroLengthFrameIsDroppedAndCounted() {
        var f = StreamFramer()
        var data = Data([0x94, 0xC3, 0x00, 0x00])
        data.append(wire([5]))
        XCTAssertEqual(f.push(data), [.packet(Data([5]))])
        XCTAssertEqual(f.resyncCount, 1)
    }

    func testZeroLengthFrameFlushesPartialTextFirst() {
        var f = StreamFramer()
        XCTAssertEqual(f.push(Data([0x61, 0x94, 0xC3, 0x00, 0x00, 0x62, 0x0A])),
                       [.debugText("a"), .debugText("b")])
    }

    func testTruncatedFrameSwallowsFollowingBytesThenResyncs() {
        // Documented limitation: a length that is too long eats the next frame's bytes.
        var data = Data([0x94, 0xC3, 0x00, 0x08, 1, 2])
        data.append(wire([9]))         // 5 bytes: total body 7, one short
        data.append(text("ok\n"))      // completes the 8-byte body ("o"), "k\n" is text
        data.append(wire([4, 4]))
        var f = StreamFramer()
        let out = f.push(data)
        XCTAssertEqual(out.last, .packet(Data([4, 4])))
        XCTAssertEqual(out.first, .packet(Data([1, 2, 0x94, 0xC3, 0x00, 0x01, 9, 0x6F])))
    }

    func testTruncatedFrameThenFlushCountsAndNextFrameParses() {
        var f = StreamFramer()
        XCTAssertEqual(f.push(Data([0x94, 0xC3, 0x00, 0x10, 1, 2, 3])), [])
        XCTAssertEqual(f.resyncCount, 0)
        XCTAssertEqual(f.flush(), [])
        XCTAssertEqual(f.resyncCount, 1)
        XCTAssertEqual(f.push(wire([6, 6])), [.packet(Data([6, 6]))])
    }

    func testTruncatedHeaderThenFlushCounts() {
        for partial in [[0x94], [0x94, 0xC3], [0x94, 0xC3, 0x00]] as [[UInt8]] {
            var f = StreamFramer()
            XCTAssertEqual(f.push(Data(partial)), [])
            XCTAssertEqual(f.flush(), [])
            XCTAssertEqual(f.resyncCount, 1, "\(partial)")
        }
    }

    // MARK: debug text

    func testTextLineEndings() {
        var f = StreamFramer()
        XCTAssertEqual(f.push(text("one\r\ntwo\nthree\r\n")),
                       [.debugText("one"), .debugText("two"), .debugText("three")])
    }

    func testEmptyLinesAreSkipped() {
        var f = StreamFramer()
        XCTAssertEqual(f.push(text("\r\n\n\r\na\n\n")), [.debugText("a")])
    }

    func testCRLFSplitBetweenPushes() {
        var f = StreamFramer()
        XCTAssertEqual(f.push(text("hi\r")), [])
        XCTAssertEqual(f.push(text("\n")), [.debugText("hi")])
    }

    func testPartialLineAcrossPushesIsJoined() {
        var f = StreamFramer()
        XCTAssertEqual(f.push(text("hel")), [])
        XCTAssertEqual(f.push(text("lo\n")), [.debugText("hello")])
    }

    func testPartialLineIsEmittedBeforeFrame() {
        var f = StreamFramer()
        XCTAssertEqual(f.push(text("partial")), [])
        XCTAssertEqual(f.push(wire([1])), [.debugText("partial"), .packet(Data([1]))])
    }

    func testTextLineCapAt1024() {
        var f = StreamFramer()
        let out = f.push(Data(repeating: 0x61, count: 2500) + text("\n"))
        XCTAssertEqual(out, [
            .debugText(String(repeating: "a", count: 1024)),
            .debugText(String(repeating: "a", count: 1024)),
            .debugText(String(repeating: "a", count: 452)),
        ])
    }

    func testLineExactlyAtCapThenNewlineHasNoEmptyLine() {
        var f = StreamFramer()
        let out = f.push(Data(repeating: 0x62, count: 1024) + text("\nz\n"))
        XCTAssertEqual(out, [.debugText(String(repeating: "b", count: 1024)), .debugText("z")])
    }

    func testBinaryJunkWithoutNewlineStaysBounded() {
        var f = StreamFramer()
        var emitted = 0
        for _ in 0..<100 {
            for case .debugText(let s) in f.push(Data(repeating: 0x41, count: 1000)) {
                XCTAssertLessThanOrEqual(s.utf8.count, 1024)
                emitted += s.utf8.count
            }
        }
        XCTAssertGreaterThan(emitted, 90_000)
    }

    func testInvalidUTF8BecomesReplacementCharacter() {
        var f = StreamFramer()
        let out = f.push(Data([0x68, 0xFF, 0xFE, 0x69, 0x0A]))
        XCTAssertEqual(out, [.debugText("h\u{FFFD}\u{FFFD}i")])
    }

    func testValidMultibyteUTF8SurvivesAnyChunking() {
        let data = text("héllo ✓ 日本\n")
        XCTAssertEqual(pushChunks(data, sizes: [1]), [.debugText("héllo ✓ 日本")])
    }

    func testTextLineContainingLone0x94() {
        var f = StreamFramer()
        let out = f.push(Data([0x61, 0x94, 0x62, 0x0A]))
        XCTAssertEqual(out, [.debugText("a\u{FFFD}b")])
        XCTAssertEqual(f.resyncCount, 1)
    }

    func testNULBytesAreDropped() {
        var f = StreamFramer()
        XCTAssertEqual(f.push(Data([0x61, 0x00, 0x62, 0x0A, 0x00, 0x00, 0x0A])), [.debugText("ab")])
    }

    // MARK: flush / reset

    func testFlushEmitsPartialTextOnce() {
        var f = StreamFramer()
        XCTAssertEqual(f.push(text("dangling\r")), [])
        XCTAssertEqual(f.flush(), [.debugText("dangling")])
        XCTAssertEqual(f.flush(), [])
        XCTAssertEqual(f.resyncCount, 0)
    }

    func testFlushDiscardsIncompleteFrameButKeepsPartialText() {
        var f = StreamFramer()
        _ = f.push(text("abc"))
        XCTAssertEqual(f.push(Data([0x94, 0xC3, 0x00, 0x09, 1])), [])
        XCTAssertEqual(f.flush(), [.debugText("abc")])
        XCTAssertEqual(f.resyncCount, 1)
        // The discarded frame must not leak into the next one.
        XCTAssertEqual(f.push(wire([2])), [.packet(Data([2]))])
    }

    func testResetDropsBuffersButKeepsCounters() {
        var f = StreamFramer()
        _ = f.push(Data([0x94, 0x41]))
        XCTAssertEqual(f.resyncCount, 1)
        _ = f.push(text("partial"))
        _ = f.push(Data([0x94, 0xC3, 0x00, 0x09, 1]))
        f.reset()
        XCTAssertEqual(f.flush(), [])
        XCTAssertEqual(f.resyncCount, 1)
        XCTAssertEqual(f.push(wire([3])), [.packet(Data([3]))])
    }

    // MARK: frame()

    func testFrameLayout() throws {
        XCTAssertEqual(try StreamFramer.frame(Data([1, 2, 3])), Data([0x94, 0xC3, 0x00, 0x03, 1, 2, 3]))
        let big = try StreamFramer.frame(Data(payload(512)))
        XCTAssertEqual(Array(big.prefix(4)), [0x94, 0xC3, 0x02, 0x00])
        XCTAssertEqual(big.count, 516)
    }

    func testFrameEmptyPayloadIsHeaderOnly() throws {
        XCTAssertEqual(try StreamFramer.frame(Data()), Data([0x94, 0xC3, 0x00, 0x00]))
    }

    func testFrameRejects513() {
        XCTAssertThrowsError(try StreamFramer.frame(Data(payload(513)))) {
            XCTAssertEqual($0 as? StreamFramerError, .payloadTooLarge)
        }
    }

    func testFrameRoundTripsThroughPush() throws {
        for n in [1, 2, 127, 128, 255, 256, 257, 511, 512] {
            let p = Data(payload(n, seed: UInt8(n & 0xFF)))
            var f = StreamFramer()
            XCTAssertEqual(f.push(try StreamFramer.frame(p)), [.packet(p)], "size \(n)")
        }
    }

    // MARK: fuzz

    func testFuzzRandomBytesNeverBreakInvariants() {
        var rng = StreamFramerTestsRNG(seed: 42)
        var f = StreamFramer()
        var lastCount = 0
        for _ in 0..<2000 {
            let n = Int.random(in: 0...700, using: &rng)
            var bytes = (0..<n).map { _ in UInt8.random(in: 0...255, using: &rng) }
            // Bias towards the interesting bytes so headers actually occur.
            for k in stride(from: 0, to: bytes.count, by: 13) {
                bytes[k] = [0x94, 0xC3, 0x00, 0x01, 0x02, 0x0A][Int.random(in: 0..<6, using: &rng)]
            }
            for frame in f.push(Data(bytes)) {
                if case .packet(let p) = frame {
                    XCTAssertTrue((1...512).contains(p.count))
                }
            }
            XCTAssertGreaterThanOrEqual(f.resyncCount, lastCount)
            lastCount = f.resyncCount
            if Int.random(in: 0..<20, using: &rng) == 0 {
                _ = f.flush()
                XCTAssertGreaterThanOrEqual(f.resyncCount, lastCount)
                lastCount = f.resyncCount
            }
        }
    }

    func testFuzzValidFramesInJunkWithoutStartByteAreRecovered() {
        var rng = StreamFramerTestsRNG(seed: 7)
        for round in 0..<50 {
            var data = Data()
            var expected: [Data] = []
            for _ in 0..<Int.random(in: 1...12, using: &rng) {
                // Junk may hold any byte except 0x94 so it can never fake a header.
                let junk = (0..<Int.random(in: 0...40, using: &rng)).map { _ -> UInt8 in
                    var b = UInt8.random(in: 0...255, using: &rng)
                    if b == 0x94 { b = 0x95 }
                    return b
                }
                data.append(contentsOf: junk)
                // Terminate junk lines so text never merges into a frame boundary decision.
                data.append(0x0A)
                let p = Data((0..<Int.random(in: 1...512, using: &rng)).map { _ in UInt8.random(in: 0...255, using: &rng) })
                expected.append(p)
                data.append(wire(Array(p)))
            }
            let whole = pushWhole(data).compactMap { frame -> Data? in
                if case .packet(let p) = frame { return p } else { return nil }
            }
            XCTAssertEqual(whole, expected, "round \(round) whole")

            let sizes = (0..<6).map { _ in Int.random(in: 1...97, using: &rng) }
            let chunked = pushChunks(data, sizes: sizes).compactMap { frame -> Data? in
                if case .packet(let p) = frame { return p } else { return nil }
            }
            XCTAssertEqual(chunked, expected, "round \(round) chunked")
        }
    }
}
