import Foundation
import XCTest
@testable import MeshKit

/// `BLETransport.send`: FIFO with-response writes, the size limit, and what each
/// kind of write failure does to the caller and to the link.
final class BLETransportSendTests: XCTestCase {
    // MARK: Basics

    func testSendWhileDownThrowsNotConnected() async throws {
        let rig = BLERig()
        let before = await bleThrown { try await rig.transport.send(Data([1])) }
        XCTAssertEqual(before as? TransportError, .notConnected)

        try await rig.connectAndSettle()
        await rig.transport.disconnect()
        let after = await bleThrown { try await rig.transport.send(Data([1])) }
        XCTAssertEqual(after as? TransportError, .notConnected)
    }

    func testSendWritesWithResponseToToRadio() async throws {
        let rig = BLERig()
        let h = try await rig.connectAndSettle()
        try await rig.transport.send(Data([1, 2, 3]))
        try await rig.transport.send(Data([4]))
        XCTAssertEqual(h.writes, [
            FakeBLEWrite(value: Data([1, 2, 3]), characteristic: MeshtasticBLE.toRadio, type: .withResponse),
            FakeBLEWrite(value: Data([4]), characteristic: MeshtasticBLE.toRadio, type: .withResponse),
        ])
    }

    func testTwentyConcurrentSendersAreWrittenInOrderOneAtATime() async throws {
        let rig = BLERig()
        let h = try await rig.connectAndSettle()
        h.hold(.write)
        let payloads = (0..<20).map { bleBlob($0, size: 20) }
        var senders: [BLEPending] = []
        for (i, payload) in payloads.enumerated() {
            senders.append(BLEPending { try await rig.transport.send(payload) })
            if i == 0 {
                await h.waitHeld(.write)
            } else {
                // Lets this sender reach the queue before the next one starts.
                try? await Task.sleep(nanoseconds: 2_000_000)
            }
        }
        await rig.settle()
        for i in 0..<20 {
            let one = await eventually { h.writes.count == i + 1 && h.heldCount(.write) == 1 }
            XCTAssertTrue(one, "write \(i) not alone in flight: \(h.writes.count) written, \(h.heldCount(.write)) held")
            XCTAssertEqual(h.writes.last?.value, payloads[i], "write \(i) out of order")
            XCTAssertFalse(senders[i].isFinished, "send \(i) returned before its write response")
            await rig.settle(ms: 3)
            XCTAssertEqual(h.writes.count, i + 1, "a write went out before the previous response")
            h.release(.write)
            let sender = senders[i]
            let finished = await eventually { sender.isFinished }
            XCTAssertTrue(finished)
            XCTAssertNil(sender.error)
        }
        for s in senders {
            let error = await s.wait()
            XCTAssertNil(error)
        }
        XCTAssertEqual(h.writes.map(\.value), payloads)
        XCTAssertTrue(h.writes.allSatisfy { $0.type == .withResponse && $0.characteristic == MeshtasticBLE.toRadio })
        XCTAssertEqual(h.maxInFlight(.write), 1)
        XCTAssertEqual(h.busyRejections, 0)
    }

    func testFailedWriteDoesNotBreakTheQueue() async throws {
        let rig = BLERig()
        let h = try await rig.connectAndSettle()
        h.script(.write, .fail(.operationFailed("Unknown ATT error.")))
        let a = BLEPending { try await rig.transport.send(Data([0xA])) }
        try? await Task.sleep(nanoseconds: 2_000_000)
        let b = BLEPending { try await rig.transport.send(Data([0xB])) }
        let errorA = await a.wait()
        let errorB = await b.wait()
        guard case .writeFailed? = errorA as? TransportError else {
            return XCTFail("expected writeFailed, got \(String(describing: errorA))")
        }
        XCTAssertNil(errorB)
        XCTAssertEqual(h.writes.map(\.value), [Data([0xA]), Data([0xB])])
    }

    // MARK: Size limit

    func testSizeLimitFollowsASmallLink() async throws {
        try await assertSizeLimit(stackMax: 182, limit: 182)
    }

    func testSizeLimitAt512() async throws {
        try await assertSizeLimit(stackMax: 512, limit: 512)
    }

    func testSizeLimitNeverExceeds512() async throws {
        try await assertSizeLimit(stackMax: 600, limit: 512)
    }

    func testLinkInfoReflectsTheLink() async throws {
        var setup = FakeBLEPeripheral.Setup()
        setup.maxWriteWithResponse = 182
        setup.maxWriteWithoutResponse = 182
        let rig = BLERig(setup: setup)
        try await rig.connectAndSettle()
        XCTAssertEqual(rig.transport.linkInfo, BLELinkInfo(maxWriteWithResponse: 182, maxWriteWithoutResponse: 182))
        XCTAssertEqual(rig.transport.linkInfo?.attMTU, 185)
    }

    // MARK: Write failures

    func testOrdinaryWriteErrorIsWriteFailedAndTheLinkStays() async throws {
        let rig = BLERig()
        let h = try await rig.connectAndSettle()
        h.script(.write, .fail(.operationFailed("The request is not supported.")))
        let error = await bleThrown { try await rig.transport.send(Data([1])) }
        guard case .writeFailed? = error as? TransportError else {
            return XCTFail("expected writeFailed, got \(String(describing: error))")
        }
        await rig.settle()
        XCTAssertTrue(rig.disconnects.isEmpty)
        XCTAssertTrue(h.isConnected)
        try await rig.transport.send(Data([2]))
        XCTAssertEqual(h.writes.last?.value, Data([2]))
    }

    func testWriteFailingWithDisconnectedIsNotConnected() async throws {
        let rig = BLERig()
        let h = try await rig.connectAndSettle()
        h.script(.write, .dropLink("The specified device has disconnected from us."))
        let error = await bleThrown { try await rig.transport.send(Data([1])) }
        XCTAssertEqual(error as? TransportError, .notConnected)
        await rig.waitDisconnects(1)
        await rig.settle()
        XCTAssertEqual(rig.disconnects, ["The specified device has disconnected from us."])
        rig.assertGrammar()
    }

    func testWriteAuthenticationFailureDropsTheLink() async throws {
        let rig = BLERig()
        let h = try await rig.connectAndSettle()
        h.script(.write, .fail(.authenticationFailed("Encryption is insufficient.")))
        let error = await bleThrown { try await rig.transport.send(Data([1])) }
        guard case .writeFailed? = error as? TransportError else {
            return XCTFail("expected writeFailed, got \(String(describing: error))")
        }
        await rig.waitDisconnects(1)
        let closed = await eventually { !h.isConnected }
        XCTAssertTrue(closed, "the handle must be disconnected")
        let next = await bleThrown { try await rig.transport.send(Data([2])) }
        XCTAssertEqual(next as? TransportError, .notConnected)
        await rig.settle()
        XCTAssertEqual(rig.disconnects.count, 1)
        XCTAssertNotNil(rig.disconnects.first ?? nil)
        rig.assertGrammar()
    }

    func testWriteTimeoutDropsTheLink() async throws {
        let rig = BLERig()
        let h = try await rig.connectAndSettle()
        h.hold(.write)
        let send = BLEPending { try await rig.transport.send(Data([1])) }
        await h.waitHeld(.write)
        await rig.clock.waitForSleepers(1)
        await rig.settle(ms: 10)
        await rig.clock.advance(byMs: rig.config.operationTimeoutMs - 1)
        await rig.settle()
        XCTAssertFalse(send.isFinished, "gave up before operationTimeoutMs")
        XCTAssertTrue(rig.disconnects.isEmpty)

        await rig.clock.advance(byMs: 1)
        let error = await send.wait()
        XCTAssertNotNil(error as? TransportError, "\(String(describing: error))")
        await rig.waitDisconnects(1)
        let closed = await eventually { !h.isConnected }
        XCTAssertTrue(closed, "the handle must be disconnected")
        await rig.settle()
        XCTAssertEqual(rig.disconnects.count, 1)
        rig.assertGrammar()
    }

    func testQueuedWritesFailWhenTheLinkDropsAndAreNeverWritten() async throws {
        try await assertQueuedWritesDie { h, _ in h.dropLink(reason: "out of range") }
    }

    func testQueuedWritesFailOnDisconnectAndAreNeverWritten() async throws {
        try await assertQueuedWritesDie { _, rig in await rig.transport.disconnect() }
    }

    // MARK: Helpers

    private func assertSizeLimit(
        stackMax: Int, limit: Int, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        var setup = FakeBLEPeripheral.Setup()
        setup.maxWriteWithResponse = stackMax
        let rig = BLERig(setup: setup)
        let h = try await rig.connectAndSettle(file: file, line: line)
        XCTAssertEqual(rig.transport.linkInfo?.maxWriteWithResponse, stackMax, file: file, line: line)

        let exact = Data(repeating: 0x5A, count: limit)
        try await rig.transport.send(exact)
        let over = await bleThrown { try await rig.transport.send(Data(repeating: 0x5B, count: limit + 1)) }
        guard case .writeFailed? = over as? TransportError else {
            return XCTFail("\(limit + 1) bytes: expected writeFailed, got \(String(describing: over))", file: file, line: line)
        }
        XCTAssertEqual(h.writes.map(\.value), [exact], "an oversized message must not be written", file: file, line: line)
        XCTAssertEqual(h.oversizeWrites, 0, file: file, line: line)

        try await rig.transport.send(Data([1]))
        await rig.settle()
        XCTAssertTrue(rig.disconnects.isEmpty, "a size error must not drop the link", file: file, line: line)
        XCTAssertEqual(h.writes.count, 2, file: file, line: line)
    }

    private func assertQueuedWritesDie(
        file: StaticString = #filePath, line: UInt = #line,
        _ end: @escaping @Sendable (FakeBLEPeripheral, BLERig) async -> Void
    ) async throws {
        let rig = BLERig()
        let h = try await rig.connectAndSettle(file: file, line: line)
        h.hold(.write)
        let a = BLEPending { try await rig.transport.send(Data([0xA])) }
        await h.waitHeld(.write)
        try? await Task.sleep(nanoseconds: 2_000_000)
        let b = BLEPending { try await rig.transport.send(Data([0xB])) }
        try? await Task.sleep(nanoseconds: 2_000_000)
        let c = BLEPending { try await rig.transport.send(Data([0xC])) }
        await rig.settle()
        XCTAssertEqual(h.writes.count, 1, file: file, line: line)

        await end(h, rig)
        for (name, s) in [("A", a), ("B", b), ("C", c)] {
            let error = await s.wait(file: file, line: line)
            XCTAssertEqual(error as? TransportError, .notConnected, "send \(name)", file: file, line: line)
        }
        XCTAssertEqual(h.writes.map(\.value), [Data([0xA])], "queued writes must never be written", file: file, line: line)

        // Nor on the next link.
        let h2 = try await rig.connectAndSettle(file: file, line: line)
        await rig.settle()
        XCTAssertTrue(h2.writes.isEmpty, file: file, line: line)
        XCTAssertEqual(rig.disconnects.count, 1, file: file, line: line)
        rig.assertGrammar(file: file, line: line)
    }
}
