import Foundation
import MeshProto
import XCTest
@testable import MeshKit

/// The demo app's per-pairing link to a `SimulatedNode`, driven the way the app drives it: a
/// `Session` with `autoReconnect` on a transport from `SimulatedLink.makeTransport()`.
final class SimulatedLinkTests: XCTestCase {
    private let crewKey = SimRig.crewKey

    private func makeSession(_ transport: MeshTransport, clock: ManualClock) -> Session {
        Session(transport: transport, clock: clock, config: SessionConfig(autoReconnect: true))
    }

    private func isReady(_ session: Session) async -> Bool {
        if case .ready = await session.state() { return true } else { return false }
    }

    private func driveUntilReady(_ session: Session, clock: ManualClock) async -> Bool {
        for _ in 0..<2000 {
            if await isReady(session) { return true }
            await clock.advance(byMs: 250)
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        return await isReady(session)
    }

    func testSessionReconnectsThroughTheLinkAfterTheNodeRebootsItself() async throws {
        let clock = ManualClock()
        let node = SimulatedNode(scenario: .factory, clock: clock)
        let link = SimulatedLink(node: node)
        let session = makeSession(link.makeTransport(), clock: clock)
        await session.start()
        let first = await driveUntilReady(session, clock: clock)
        XCTAssertTrue(first)

        node.restart(.dropLink)
        // The drop reaches the session through the link's relay: wait until it has been seen.
        let seenDrop = await eventually { !(await self.isReady(session)) }
        XCTAssertTrue(seenDrop)
        let again = await driveUntilReady(session, clock: clock)
        XCTAssertTrue(again, "the session must come back on the same transport once the node has booted")
        XCTAssertEqual(node.wantConfigNonces.count, 2)
        await session.stop()
        node.stop()
    }

    func testApplyingTheCrewThroughTheLinkRestartsTheNodeAndTheSessionComesBack() async throws {
        let clock = ManualClock()
        let node = SimulatedNode(scenario: .factory, clock: clock)
        node.setCrew(crewKey)
        let link = SimulatedLink(node: node)
        let session = makeSession(link.makeTransport(), clock: clock)
        let executor = NodeConfigExecutor(session: session, clock: clock)
        await session.start()
        let first = await driveUntilReady(session, clock: clock)
        XCTAssertTrue(first)

        let applied = try await {
            let task = Task { try await executor.apply(crewKey: crewKey, options: NodeConfigOptions(blePin: SimRig.pin)) }
            let driver = Task {
                for _ in 0..<4000 {
                    await clock.advance(byMs: 250)
                    try? await Task.sleep(nanoseconds: 1_000_000)
                }
            }
            defer { driver.cancel() }
            return try await task.value
        }()
        XCTAssertTrue(applied.isConfigured, "\(applied)")
        let ready = await driveUntilReady(session, clock: clock)
        XCTAssertTrue(ready)
        XCTAssertGreaterThanOrEqual(node.rebootCount, 2)
        await session.stop()
        node.stop()
    }

    func testReconnectOnTheSameSessionAndTransportHandshakesAgain() async throws {
        let clock = ManualClock()
        let node = SimulatedNode(scenario: .factory, clock: clock)
        let link = SimulatedLink(node: node)
        let session = makeSession(link.makeTransport(), clock: clock)
        await session.start()
        let first = await driveUntilReady(session, clock: clock)
        XCTAssertTrue(first)

        // What the app's Reconnect action does.
        await session.stop()
        await session.start()
        let again = await eventually { node.wantConfigNonces.count == 2 }
        XCTAssertTrue(again)
        let ready = await driveUntilReady(session, clock: clock)
        XCTAssertTrue(ready)
        await session.stop()
        node.stop()
    }

    func testANewPairingEndsTheOldOneAndTakesTheNode() async throws {
        let clock = ManualClock()
        let node = SimulatedNode(scenario: .factory, clock: clock)
        let link = SimulatedLink(node: node)
        let old = link.makeTransport()
        let oldSession = makeSession(old, clock: clock)
        await oldSession.start()
        let first = await driveUntilReady(oldSession, clock: clock)
        XCTAssertTrue(first)
        await oldSession.stop()

        let session = makeSession(link.makeTransport(), clock: clock)
        await session.start()
        let second = await driveUntilReady(session, clock: clock)
        XCTAssertTrue(second, "unpair then pair must give a working session")
        let stale = await sessionThrownError { try await old.connect() }
        XCTAssertNotNil(stale, "the retired transport must refuse")
        await session.stop()
        node.stop()
    }
}
