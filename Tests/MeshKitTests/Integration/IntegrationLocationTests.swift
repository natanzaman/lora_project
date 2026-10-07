import Foundation
import MeshProto
import XCTest
@testable import MeshKit

/// Counts how many sources run at once.
final class IntegrationRunTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var running = 0
    private var maxRunning = 0
    func began() { lock.lock(); running += 1; maxRunning = max(maxRunning, running); lock.unlock() }
    func ended() { lock.lock(); running -= 1; lock.unlock() }
    var peak: Int { lock.lock(); defer { lock.unlock() }; return maxRunning }
    var current: Int { lock.lock(); defer { lock.unlock() }; return running }
}

/// Stands in for the phone's GPS: records start/stop, yields only what a test emits.
final class IntegrationFakePhone: LocationSource, @unchecked Sendable {
    let kind: LocationSourceKind = .phone
    private let tracker: IntegrationRunTracker
    private let fanOut = LocationFanOut<LocationFix>()
    private let lock = NSLock()
    private var log: [String] = []
    private var isRunning = false

    init(tracker: IntegrationRunTracker) { self.tracker = tracker }

    func start() async {
        let was = lock.withLock { () -> Bool in
            log.append("start")
            let was = isRunning
            isRunning = true
            return was
        }
        if !was { tracker.began() }
    }

    func stop() async {
        let was = lock.withLock { () -> Bool in
            log.append("stop")
            let was = isRunning
            isRunning = false
            return was
        }
        if was { tracker.ended() }
    }

    func fixes() async -> AsyncStream<LocationFix> { fanOut.subscribe() }
    func emit(_ fix: LocationFix) { fanOut.yield(fix) }

    var calls: [String] { lock.lock(); defer { lock.unlock() }; return log }
}

/// Wraps the real `NodeLocationSource` so its start/stop are visible to the tracker.
final class IntegrationNodeProbe: LocationSource, @unchecked Sendable {
    let kind: LocationSourceKind = .node
    private let inner: NodeLocationSource
    private let tracker: IntegrationRunTracker
    private let lock = NSLock()
    private var log: [String] = []
    private var isRunning = false

    init(_ inner: NodeLocationSource, tracker: IntegrationRunTracker) {
        self.inner = inner
        self.tracker = tracker
    }

    func start() async {
        let was = lock.withLock { () -> Bool in
            log.append("start")
            let was = isRunning
            isRunning = true
            return was
        }
        if !was { tracker.began() }
        await inner.start()
    }

    func stop() async {
        let was = lock.withLock { () -> Bool in
            log.append("stop")
            let was = isRunning
            isRunning = false
            return was
        }
        await inner.stop()
        if was { tracker.ended() }
    }

    func fixes() async -> AsyncStream<LocationFix> { await inner.fixes() }

    var calls: [String] { lock.lock(); defer { lock.unlock() }; return log }
}

/// Session positions -> NodeLocationSource -> LocationSourceSelector, with a real Session
/// on a scripted node and a fake phone GPS.
final class IntegrationLocationTests: IntegrationTestCase {
    private func nodeFix(
        _ endpoint: IntegrationEndpoint, id: UInt32, latI: Int32, lngI: Int32, time: UInt32
    ) {
        endpoint.transport.emit(endpoint.node.hear(
            Fixtures.positionPacket(from: endpoint.nodeNum, id: id, latI: latI, lngI: lngI, time: time)))
    }

    func testLocationFollowsNodeThenPhoneThenNodeAgain() async throws {
        let own = Fixtures.position(latI: 374_220_000, lngI: -1_220_840_000, time: 1_700_000_000)
        let mesh = await makeMesh(nodes: 1, startEngines: false) { _, node in node.ownPosition = own }
        let a = mesh.a

        let tracker = IntegrationRunTracker()
        let nodeSource = NodeLocationSource(
            positions: { await a.session.positions() },
            myNodeNum: { await a.session.myNode()?.nodeNum })
        let nodeProbe = IntegrationNodeProbe(nodeSource, tracker: tracker)
        let phone = IntegrationFakePhone(tracker: tracker)
        let selector = LocationSourceSelector(
            node: nodeProbe, phone: phone,
            nodeAvailability: await LocationSourceSelector.availability(from: a.session),
            clock: mesh.clock, handoverDelayMs: 15_000)
        let fixes = IntegrationCollector(await selector.myLocation())
        defer { fixes.cancel() }
        await selector.start()
        await mesh.waitFor("node becomes the active source") { await selector.active() == .node }
        XCTAssertTrue(phone.calls.isEmpty, "the phone GPS must stay off while the node is ready")
        XCTAssertEqual(nodeProbe.calls, ["start"])

        // My node's own position packet -> a node fix.
        nodeFix(a, id: 0x0100_1001, latI: 374_230_000, lngI: -1_220_850_000, time: 1_700_000_100)
        await mesh.waitFor("first node fix") { fixes.items.count >= 1 }
        var fix = try XCTUnwrap(fixes.items.last)
        XCTAssertEqual(fix.source, .node)
        XCTAssertEqual(fix.nodeNum, a.nodeNum)
        XCTAssertEqual(fix.lat, 37.423, accuracy: 1e-6)
        XCTAssertEqual(fix.lng, -122.085, accuracy: 1e-6)
        XCTAssertEqual(fix.fixTimeMs, 1_700_000_100_000)

        // A friend's position must not become "my location".
        a.transport.emit(a.node.hear(Fixtures.positionPacket(
            from: Fixtures.friendNodeNum, id: 0x0100_1002, latI: 100_000_000, lngI: 200_000_000, time: 1_700_000_150)))
        await mesh.waitFor("session learned the friend's position") {
            await a.session.nodes().first { $0.num == Fixtures.friendNodeNum }?.position != nil
        }
        await mesh.settle()
        XCTAssertEqual(fixes.items.count, 1, "a friend's position leaked into my location")

        // My node's NodeInfo with a newer position is a fix too.
        a.transport.emit(a.node.hear(Fixtures.nodeInfo(
            num: a.nodeNum, position: Fixtures.position(latI: 375_000_000, lngI: -1_221_000_000, time: 1_700_000_200))))
        await mesh.waitFor("fix from NodeInfo") { fixes.items.count >= 2 }
        fix = try XCTUnwrap(fixes.items.last)
        XCTAssertEqual(fix.source, .node)
        XCTAssertEqual(fix.lat, 37.5, accuracy: 1e-6)

        // Link drops: nothing happens for the 15 s grace, then the phone takes over.
        a.transport.connectError = "node out of range"
        a.transport.simulateDrop(reason: "out of range")
        let both = await mesh.clock.waitForSleepers(2)  // session backoff + the selector's handover timer
        XCTAssertTrue(both)
        await mesh.advance(byMs: 14_000)
        XCTAssertTrue(phone.calls.isEmpty, "phone GPS started before the handover delay")
        let active = await selector.active()
        XCTAssertEqual(active, .node)
        await mesh.advance(byMs: 1_500)
        await mesh.waitFor("phone becomes active") { await selector.active() == .phone }
        XCTAssertEqual(phone.calls, ["start"])
        XCTAssertEqual(nodeProbe.calls, ["start", "stop"])
        phone.emit(LocationFix(lat: 1.5, lng: 2.5, fixTimeMs: 1_700_000_300_000, source: .phone))
        await mesh.waitFor("phone fix") { fixes.items.last?.source == .phone }
        let beforeReturn = fixes.items.count

        // The node returns: phone off, node fixes flow again.
        a.transport.connectError = nil
        let back = await mesh.advance(until: { await a.isReady() }, maxMs: 120_000, stepMs: 1_000)
        XCTAssertTrue(back, "session never reconnected")
        await mesh.waitFor("node active again") { await selector.active() == .node }
        XCTAssertEqual(phone.calls, ["start", "stop"])
        XCTAssertEqual(nodeProbe.calls, ["start", "stop", "start"])
        nodeFix(a, id: 0x0100_1003, latI: 374_300_000, lngI: -1_220_900_000, time: 1_700_000_400)
        await mesh.waitFor("node fix after the node came back") { fixes.items.count > beforeReturn }
        fix = try XCTUnwrap(fixes.items.last)
        XCTAssertEqual(fix.source, .node)
        XCTAssertEqual(fix.lat, 37.43, accuracy: 1e-6)

        XCTAssertLessThanOrEqual(tracker.peak, 1, "node and phone sources ran at the same time")
        XCTAssertFalse(fixes.items.contains { $0.lat == 10 || $0.lng == 20 }, "friend coordinates in my fixes")
        XCTAssertTrue(fixes.items.filter { $0.source == .node }.allSatisfy { $0.nodeNum == a.nodeNum })
        await selector.stop()
        XCTAssertEqual(tracker.current, 0)
    }

    func testNodeFlapShorterThanTheGraceNeverStartsThePhone() async throws {
        let own = Fixtures.position(latI: 374_220_000, lngI: -1_220_840_000, time: 1_700_000_000)
        let mesh = await makeMesh(nodes: 1, startEngines: false) { _, node in node.ownPosition = own }
        let a = mesh.a
        let tracker = IntegrationRunTracker()
        let nodeProbe = IntegrationNodeProbe(
            NodeLocationSource(
                positions: { await a.session.positions() }, myNodeNum: { await a.session.myNode()?.nodeNum }),
            tracker: tracker)
        let phone = IntegrationFakePhone(tracker: tracker)
        let selector = LocationSourceSelector(
            node: nodeProbe, phone: phone,
            nodeAvailability: await LocationSourceSelector.availability(from: a.session),
            clock: mesh.clock, handoverDelayMs: 15_000)
        await selector.start()
        await mesh.waitFor("node active") { await selector.active() == .node }

        // The node drops and the session is back after one backoff (1 s).
        a.transport.simulateDrop(reason: "glitch")
        let both = await mesh.clock.waitForSleepers(2)
        XCTAssertTrue(both)
        let back = await mesh.advance(until: { await a.isReady() }, maxMs: 10_000, stepMs: 500)
        XCTAssertTrue(back)
        await mesh.advance(byMs: 30_000)
        XCTAssertTrue(phone.calls.isEmpty, "a short flap must not wake the phone GPS")
        let active = await selector.active()
        XCTAssertEqual(active, .node)
        await selector.stop()
    }
}
