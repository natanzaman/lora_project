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

    private func nowS(_ mesh: IntegrationMesh) -> UInt32 { UInt32(mesh.clock.nowMs() / 1000) }

    private func makeSelector(
        _ mesh: IntegrationMesh, tracker: IntegrationRunTracker
    ) async -> (LocationSourceSelector, IntegrationNodeProbe, IntegrationFakePhone) {
        let a = mesh.a
        let nodeSource = NodeLocationSource(
            positions: { await a.session.positions() },
            myNodeNum: { await a.session.myNode()?.nodeNum },
            clock: mesh.clock)
        let nodeProbe = IntegrationNodeProbe(nodeSource, tracker: tracker)
        let phone = IntegrationFakePhone(tracker: tracker)
        let selector = LocationSourceSelector(
            node: nodeProbe, phone: phone,
            nodeAvailability: await LocationSourceSelector.availability(from: a.session),
            clock: mesh.clock)
        return (selector, nodeProbe, phone)
    }

    func testLocationStartsOnThePhoneFollowsTheRadioAndFallsBackAtOnce() async throws {
        let own = Fixtures.position(latI: 374_220_000, lngI: -1_220_840_000, time: 1_700_000_000)
        let mesh = await makeMesh(nodes: 1, startEngines: false) { _, node in node.ownPosition = own }
        let a = mesh.a
        let tracker = IntegrationRunTracker()
        let (selector, nodeProbe, phone) = await makeSelector(mesh, tracker: tracker)
        let fixes = IntegrationCollector(await selector.myLocation())
        defer { fixes.cancel() }
        await selector.start()
        await mesh.waitFor("the phone feeds at launch (rule 2)") { await selector.active() == .phone }
        XCTAssertEqual(phone.calls, ["start"])
        XCTAssertEqual(nodeProbe.calls, ["start"], "the radio is watched from the start")

        // My node's own position packet, stamped now: all of A-G hold, so the radio feeds.
        let t1 = nowS(mesh)
        nodeFix(a, id: 0x0100_1001, latI: 374_230_000, lngI: -1_220_850_000, time: t1)
        await mesh.waitFor("the radio feeds") { await selector.active() == .node }
        await mesh.waitFor("first node fix") { fixes.items.contains { $0.source == .node } }
        XCTAssertEqual(phone.calls, ["start", "stop"])
        var fix = try XCTUnwrap(fixes.items.last)
        XCTAssertEqual(fix.source, .node)
        XCTAssertEqual(fix.nodeNum, a.nodeNum)
        XCTAssertEqual(fix.lat, 37.423, accuracy: 1e-6)
        XCTAssertEqual(fix.lng, -122.085, accuracy: 1e-6)
        XCTAssertEqual(fix.fixTimeMs, Int64(t1) * 1000)
        let nodeFixCount = fixes.items.count

        // A friend's position must not become "my location".
        a.transport.emit(a.node.hear(Fixtures.positionPacket(
            from: Fixtures.friendNodeNum, id: 0x0100_1002, latI: 100_000_000, lngI: 200_000_000, time: t1)))
        await mesh.waitFor("session learned the friend's position") {
            await a.session.nodes().first { $0.num == Fixtures.friendNodeNum }?.position != nil
        }
        await mesh.settle()
        XCTAssertEqual(fixes.items.count, nodeFixCount, "a friend's position leaked into my location")

        // My node's NodeInfo with a newer position is a fix too.
        await mesh.advance(byMs: 2_000)
        a.transport.emit(a.node.hear(Fixtures.nodeInfo(
            num: a.nodeNum, position: Fixtures.position(latI: 375_000_000, lngI: -1_221_000_000, time: nowS(mesh)))))
        await mesh.waitFor("fix from NodeInfo") { fixes.items.count > nodeFixCount }
        fix = try XCTUnwrap(fixes.items.last)
        XCTAssertEqual(fix.source, .node)
        XCTAssertEqual(fix.lat, 37.5, accuracy: 1e-6)

        // Link drops: the phone takes over at once, without moving the clock (rule 5).
        a.transport.connectError = "node out of range"
        a.transport.simulateDrop(reason: "out of range")
        await mesh.waitFor("phone at once") { await selector.active() == .phone }
        let droppedAt = mesh.clock.nowMs()
        XCTAssertEqual(phone.calls, ["start", "stop", "start"])
        XCTAssertEqual(nodeProbe.calls, ["start"])
        phone.emit(LocationFix(lat: 1.5, lng: 2.5, fixTimeMs: droppedAt, source: .phone))
        await mesh.waitFor("phone fix") { fixes.items.last?.source == .phone }
        let beforeReturn = fixes.items.count

        // The node returns with a fresh fix: the radio feeds again, after the 60 s hold (rule 7).
        a.transport.connectError = nil
        let back = await mesh.advance(until: { await a.isReady() }, maxMs: 120_000, stepMs: 1_000)
        XCTAssertTrue(back, "session never reconnected")
        nodeFix(a, id: 0x0100_1003, latI: 374_300_000, lngI: -1_220_900_000, time: nowS(mesh))
        let returned = await mesh.advance(until: { await selector.active() == .node }, maxMs: 120_000, stepMs: 1_000)
        XCTAssertTrue(returned, "the radio never fed again")
        XCTAssertGreaterThanOrEqual(mesh.clock.nowMs() - droppedAt, LocationPolicy.switchHoldMs)
        XCTAssertEqual(phone.calls, ["start", "stop", "start", "stop"])
        XCTAssertEqual(nodeProbe.calls, ["start"])
        await mesh.waitFor("node fix after the node came back") { fixes.items.count > beforeReturn }
        fix = try XCTUnwrap(fixes.items.last)
        XCTAssertEqual(fix.source, .node)
        XCTAssertEqual(fix.lat, 37.43, accuracy: 1e-6)

        XCTAssertFalse(fixes.items.contains { $0.lat == 10 || $0.lng == 20 }, "friend coordinates in my fixes")
        XCTAssertTrue(fixes.items.filter { $0.source == .node }.allSatisfy { $0.nodeNum == a.nodeNum })
        await selector.stop()
        XCTAssertEqual(tracker.current, 0)
    }

    func testRule10AnOldStoredOwnPositionNeverMakesTheRadioFeed() async throws {
        let mesh = await makeMesh(nodes: 1, startEngines: false)
        let a = mesh.a
        let tracker = IntegrationRunTracker()
        let (selector, _, phone) = await makeSelector(mesh, tracker: tracker)
        let fixes = IntegrationCollector(await selector.myLocation())
        defer { fixes.cancel() }
        await selector.start()
        await mesh.waitFor("phone at launch") { await selector.active() == .phone }

        // My node's NodeDB entry pushed with a fix stamped 20 min ago: its arrival is not its age.
        a.transport.emit(a.node.hear(Fixtures.nodeInfo(
            num: a.nodeNum, position: Fixtures.position(latI: 375_000_000, lngI: -1_221_000_000, time: nowS(mesh) - 1_200))))
        await mesh.waitFor("session learned my stored position") {
            await a.session.nodes().first { $0.num == a.nodeNum }?.position?.lat == 37.5
        }
        await mesh.settle()
        var active = await selector.active()
        XCTAssertEqual(active, .phone, "an old stored fix made the radio feed")
        XCTAssertTrue(fixes.items.isEmpty)

        // A live packet stamped now does.
        nodeFix(a, id: 0x0100_2001, latI: 374_230_000, lngI: -1_220_850_000, time: nowS(mesh))
        await mesh.waitFor("the radio feeds") { await selector.active() == .node }
        active = await selector.active()
        XCTAssertEqual(active, .node)
        XCTAssertEqual(phone.calls, ["start", "stop"])
        await selector.stop()
    }
}
