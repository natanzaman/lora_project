import Foundation
import MeshProto
import XCTest
@testable import MeshKit

/// A `Session` around a `SimulatedNode`'s transport on a `ManualClock`, with the event
/// streams collected. Nothing here touches Bluetooth or a serial port.
final class SimRig: @unchecked Sendable {
    static let crewKey = try! CrewKey(bytes: Data((0..<32).map { UInt8($0) }))
    static let pin = 100_000 + 4711

    let node: SimulatedNode
    let clock: ManualClock
    let transport: MockTransport
    let session: Session
    let events: SessionCollector<SessionEvent>
    let senderEvents: SessionCollector<PacketSenderEvent>
    let received: SessionCollector<ReceivedPacket>
    let positions: SessionCollector<NodePosition>

    private init(node: SimulatedNode, clock: ManualClock, session: Session, crew: CrewKey?) async {
        self.node = node
        self.clock = clock
        transport = node.makeTransport()
        self.session = session
        events = SessionCollector(await session.sessionEvents())
        senderEvents = SessionCollector(await session.events())
        received = SessionCollector(await session.receivedPackets())
        positions = SessionCollector(await session.positions())
        if let crew { await session.requireCrew(crew) }
    }

    /// `crew`: the crew the session acts for and the simulation seals friends' texts with.
    static func make(
        _ scenario: SimulatedNode.Scenario = .factory, friends: [SimulatedNode.Friend] = SimulatedNode.sampleFriends,
        crew: CrewKey? = nil
    ) async -> SimRig {
        let clock = ManualClock()
        let node = SimulatedNode(scenario: scenario, clock: clock)
        node.setFriends(friends)
        if let crew { node.setCrew(crew) }
        let ids = SessionIdSource()
        let session = Session(
            transport: node.makeTransport(), clock: clock, config: SessionConfig(heartbeatIntervalMs: 0),
            random: { 0.5 }, idSource: { ids.take() })
        return await SimRig(node: node, clock: clock, session: session, crew: crew)
    }

    func startAndWaitReady(file: StaticString = #filePath, line: UInt = #line) async {
        await session.start()
        await waitReady(file: file, line: line)
    }

    func waitReady(file: StaticString = #filePath, line: UInt = #line) async {
        let ok = await eventually { [session] in
            if case .ready = await session.state() { return true } else { return false }
        }
        let actual = await session.state()
        XCTAssertTrue(ok, "session never became ready; state: \(actual)", file: file, line: line)
    }

    /// Advances the manual clock in steps until `condition` holds (reconnect backoff, node
    /// reboot and scripted delays sleep on it). False if it never does.
    @discardableResult
    func drive(
        stepMs: Int64 = 250, maxSteps: Int = 2000, until condition: @Sendable () async -> Bool
    ) async -> Bool {
        for _ in 0..<maxSteps {
            if await condition() { return true }
            await clock.advance(byMs: stepMs)
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        return await condition()
    }

    /// Runs `body` while the manual clock advances, until it finishes.
    func driving<T: Sendable>(_ body: @escaping @Sendable () async throws -> T) async throws -> T {
        let task = Task { try await body() }
        let done = NodeConfigDoneFlag()
        let driver = Task { [clock] in
            for _ in 0..<2000 {
                if done.value { return }
                await clock.advance(byMs: 250)
                try? await Task.sleep(nanoseconds: 1_000_000)
            }
        }
        defer { driver.cancel() }
        let result = await task.result
        done.value = true
        return try result.get()
    }

    func stop() async {
        await session.stop()
        node.stop()
    }

    func meshNode(_ num: UInt32) async -> MeshNode? {
        await session.nodes().first { $0.num == num }
    }

    /// A broadcast or direct packet of one port, as the app would write it.
    func send(port: PortNum, payload: Data = Data(), to: UInt32 = MeshKit.broadcastNode, channel: UInt32 = 0,
              wantAck: Bool = false, wantResponse: Bool = false) async throws -> UInt32 {
        try await session.send(OutgoingPacket(
            portNum: Int(port.rawValue), payload: payload, to: to, channel: channel, wantAck: wantAck,
            wantResponse: wantResponse))
    }
}
