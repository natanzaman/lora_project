import XCTest
@testable import MeshKit

private enum TestConnectError: Error, Equatable, Sendable {
    case boom
    case superseded
}

/// A `MockTransport` whose `connect()` can be made to throw a chosen error, or to hang until
/// `disconnect()` (which then makes it throw `.superseded`).
private final class ConnectScriptTransport: MeshTransport, @unchecked Sendable {
    let inner = MockTransport()
    private let lock = NSLock()
    private var _failWith: Error?
    private var _hang = false
    private var _hanging: CheckedContinuation<Void, Error>?
    private var _attempts = 0

    var failWith: Error? {
        get { lock.withLock { _failWith } }
        set { lock.withLock { _failWith = newValue } }
    }

    var hang: Bool {
        get { lock.withLock { _hang } }
        set { lock.withLock { _hang = newValue } }
    }

    var attempts: Int { lock.withLock { _attempts } }
    var isHanging: Bool { lock.withLock { _hanging != nil } }

    var events: AsyncStream<TransportEvent> { inner.events }

    func connect() async throws {
        let (error, hang): (Error?, Bool) = lock.withLock {
            _attempts += 1
            return (_failWith, _hang)
        }
        if let error { throw error }
        if hang {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                lock.withLock { _hanging = c }
            }
            return
        }
        try await inner.connect()
    }

    func disconnect() async {
        let hanging: CheckedContinuation<Void, Error>? = lock.withLock {
            defer { _hanging = nil }
            return _hanging
        }
        hanging?.resume(throwing: TestConnectError.superseded)
        await inner.disconnect()
    }

    func send(_ toRadio: Data) async throws { try await inner.send(toRadio) }
}

private func isWaiting(_ state: SessionState) -> Bool {
    if case .waitingToReconnect = state { return true } else { return false }
}

final class SessionConnectErrorTests: XCTestCase {
    private func make() -> (Session, ConnectScriptTransport, ManualClock) {
        let transport = ConnectScriptTransport()
        MockNode().install(on: transport.inner)
        let clock = ManualClock()
        let session = Session(
            transport: transport, clock: clock, config: SessionRig.quietConfig, random: { 0.5 }, idSource: { 1000 })
        return (session, transport, clock)
    }

    func testFailedConnectIsKeptUntilAConnectSucceeds() async throws {
        let (session, transport, clock) = make()
        let failedAt = clock.nowMs()  // the connect fails before the clock moves
        let before = await session.lastConnectError()
        XCTAssertNil(before)
        transport.failWith = TestConnectError.boom
        await session.start()
        await sessionWaitFor { isWaiting(await session.state()) }
        let failed = await session.lastConnectError()
        XCTAssertEqual(failed as? TestConnectError, .boom)

        // Still there while nothing else happens.
        await clock.advance(byMs: 1)
        let kept = await session.lastConnectError()
        XCTAssertEqual(kept as? TestConnectError, .boom)

        transport.failWith = nil
        // The reconnect sleep is registered after `.waitingToReconnect` is published; advancing
        // before it parks would skip it and the session would never retry. Advance to exactly its
        // deadline, never past it: the retry's handshake timer can park while `advance` is still
        // waking, and an advance that reaches that timer times the handshake out and leaves the
        // next backoff beyond the moved clock, so the session never gets to `.ready`.
        let backoffAt = failedAt + SessionRig.quietConfig.reconnectDelayMs(attempt: 1, random: 0.5)
        await sessionAssertTrue(await clock.waitForSleeper(at: backoffAt))
        await clock.advance(byMs: backoffAt - clock.nowMs())
        await sessionWaitFor { if case .ready = await session.state() { return true } else { return false } }
        let cleared = await session.lastConnectError()
        XCTAssertNil(cleared)
        await session.stop()
    }

    func testConnectSupersededByStopIsNotRecorded() async throws {
        let (session, transport, _) = make()
        transport.hang = true
        await session.start()
        await sessionWaitFor { transport.isHanging }
        await session.stop()  // the hanging connect now throws `.superseded`
        XCTAssertFalse(transport.isHanging)
        let error = await session.lastConnectError()
        XCTAssertNil(error)
    }

    func testCancelledConnectIsNotRecorded() async throws {
        let (session, transport, _) = make()
        transport.failWith = CancellationError()
        await session.start()
        await sessionWaitFor { isWaiting(await session.state()) }
        let error = await session.lastConnectError()
        XCTAssertNil(error)
        XCTAssertEqual(transport.attempts, 1)
        await session.stop()
    }
}
