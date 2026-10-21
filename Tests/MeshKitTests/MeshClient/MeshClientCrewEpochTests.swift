import Foundation
import XCTest
@testable import MeshKit

/// `MeshClient.crewEpoch` (decision F40-2B-3): a host drops `.delivery`/`.connectGuard` events of
/// an older crew by their stamp, which a crew key id cannot do on A→B→A or a rejoin of A.
/// UNVERIFIED against a real node.
final class MeshClientCrewEpochTests: XCTestCase {
    private let crewA = MeshClientRig.crewA
    private let crewB = MeshClientRig.crewB

    func testEpochCountsEveryCrewChangeAndANoOpKeepsIt() async {
        let rig = MeshClientRig()
        let client = rig.client()
        var epoch = await client.crewEpoch
        XCTAssertEqual(epoch, 0)
        // Before `start` nothing changes.
        epoch = await client.setCrew(crewA)
        XCTAssertEqual(epoch, 0)

        await client.start(crew: crewA)
        epoch = await client.crewEpoch
        XCTAssertEqual(epoch, 1)
        var snapshot = await client.snapshot()
        XCTAssertEqual(snapshot.crewEpoch, 1)

        epoch = await client.setCrew(crewB)
        XCTAssertEqual(epoch, 2)
        // Back to A is a new epoch, not A's old one.
        epoch = await client.setCrew(crewA)
        XCTAssertEqual(epoch, 3)
        // The same invite again is a no-op.
        epoch = await client.setCrew(crewA)
        XCTAssertEqual(epoch, 3)
        epoch = await client.crewEpoch
        XCTAssertEqual(epoch, 3)
        snapshot = await client.snapshot()
        XCTAssertEqual(snapshot.crewEpoch, 3)

        epoch = await client.setCrew(nil)
        XCTAssertEqual(epoch, 4)
        await client.stop()
    }

    func testStartWithoutACrewStaysAtZero() async {
        let rig = MeshClientRig()
        let (client, events) = await rig.startedClient(crew: nil)
        let epoch = await client.crewEpoch
        XCTAssertEqual(epoch, 0)
        XCTAssertEqual(events.snapshotCrewEpoch, 0)
        let joined = await client.setCrew(crewA)
        XCTAssertEqual(joined, 1)
        await client.stop()
    }

    func testStopThenSetCrewReturnsTheLastEpoch() async {
        let rig = MeshClientRig()
        let (client, _) = await rig.startedClient(crew: crewA)
        let switched = await client.setCrew(crewB)
        XCTAssertEqual(switched, 2)
        await client.stop()
        // `stop()` does not reset it, and a stopped client changes nothing.
        let afterStop = await client.setCrew(crewA)
        XCTAssertEqual(afterStop, 2)
        let epoch = await client.crewEpoch
        XCTAssertEqual(epoch, 2)
        let snapshot = await client.snapshot()
        XCTAssertEqual(snapshot.crewEpoch, 2)
    }

    func testDeliveryEventsCarryTheEpochOfTheEngineThatMadeThem() async throws {
        let rig = MeshClientRig()
        let (client, events) = await rig.readyClient(crew: crewA)
        XCTAssertEqual(events.snapshotCrewEpoch, 0)
        // A host that reads its stream only later: its events stay buffered across both switches.
        let unread = await client.events()

        _ = try await client.send(text: "in A")
        let inA = await events.wait { _ in events.stampedDeliveries.contains { $0.crewEpoch == 1 } }
        XCTAssertTrue(inA)

        let toB = await client.setCrew(crewB)
        XCTAssertEqual(toB, 2)
        _ = try await client.send(text: "in B")
        let inB = await events.wait { _ in events.stampedDeliveries.contains { $0.crewEpoch == 2 } }
        XCTAssertTrue(inB)

        let backToA = await client.setCrew(crewA)
        XCTAssertEqual(backToA, 3)
        _ = try await client.send(text: "in A again")
        let inAAgain = await events.wait { _ in events.stampedDeliveries.contains { $0.crewEpoch == 3 } }
        XCTAssertTrue(inAAgain)

        // Each engine's updates carry its own epoch; none of an older one comes after a newer one.
        let stamps = events.stampedDeliveries.map(\.crewEpoch)
        XCTAssertEqual(stamps, stamps.sorted(), "stamps out of order: \(stamps)")
        XCTAssertEqual(Set(stamps), [1, 2, 3])
        let texts = events.stampedDeliveries.compactMap { item -> (String, Int)? in
            if case .record(.outbound(let message)) = item.update { return (message.text, item.crewEpoch) }
            return nil
        }
        XCTAssertEqual(texts.first { $0.0 == "in A" }?.1, 1)
        XCTAssertEqual(texts.first { $0.0 == "in B" }?.1, 2)
        XCTAssertEqual(texts.first { $0.0 == "in A again" }?.1, 3)

        // The host rule on the late reader, in stream order and seeded from its snapshot only: each
        // switch point clears what the host kept, so A's first engine's text does not survive,
        // although it is crew A's like the current one.
        let late = SessionCollector(unread)
        let drained = await late.wait { _ in late.stampedDeliveries.contains { $0.crewEpoch == 3 } }
        XCTAssertTrue(drained)
        XCTAssertEqual(late.snapshotCrewEpoch, 1)
        var gate = CrewEpochGate(crewKeyId: crewA.crewKey.keyId)
        var kept: [(text: String, crewEpoch: Int)] = []
        var stale: [Int] = []
        var switches: [CrewEpochGate.Switch] = []
        for item in late.items {
            switch item {
            case .snapshot(let snapshot):
                gate.observe(snapshot: snapshot)
            case .pairingChanged(let pairing, let epoch):
                guard let change = gate.observe(pairingChanged: pairing, crewEpoch: epoch) else { break }
                switches.append(change)
                if change.leftCrewKeyId != nil { kept.removeAll() }
            case .delivery(let update, let epoch):
                guard gate.accept(epoch) else {
                    stale.append(epoch)
                    break
                }
                if case .record(.outbound(let message)) = update { kept.append((message.text, epoch)) }
            default:
                break
            }
        }
        XCTAssertEqual(switches.map(\.crewEpoch), [2, 3])
        XCTAssertEqual(switches.map(\.leftCrewKeyId), [crewA.crewKey.keyId, crewB.crewKey.keyId])
        XCTAssertEqual(Set(kept.map(\.text)), ["in A again"], "kept: \(kept)")
        XCTAssertTrue(kept.allSatisfy { $0.crewEpoch == 3 }, "kept: \(kept)")
        // In stream order the client never sends an older crew's event after a switch point.
        XCTAssertTrue(stale.isEmpty, "stale stamps after a switch point: \(stale)")
        await client.stop()
    }

    func testConnectGuardEventsAreStampedLikeDeliveries() async {
        // A node set up for no crew: every attached guard reports it.
        let rig = MeshClientRig(scenario: .factory)
        let (client, events) = await rig.readyClient(crew: crewA)
        let first = await events.wait { _ in
            events.stampedGuardEvents.contains { $0.event == .notConfiguredForCrew && $0.crewEpoch == 1 }
        }
        XCTAssertTrue(first)

        let toB = await client.setCrew(crewB)
        XCTAssertEqual(toB, 2)
        let second = await events.wait { _ in
            events.stampedGuardEvents.contains { $0.event == .notConfiguredForCrew && $0.crewEpoch == 2 }
        }
        XCTAssertTrue(second)
        let stamps = events.stampedGuardEvents.map(\.crewEpoch)
        XCTAssertEqual(stamps, stamps.sorted(), "stamps out of order: \(stamps)")
        XCTAssertEqual(Set(stamps), [1, 2])
        await client.stop()
    }

    // MARK: `.pairingChanged` (I-8)

    /// The switch to `epoch` in stream order: its `.pairingChanged` is the first element stamped
    /// `epoch`, everything before it is stamped below, and an event of the new crew follows it.
    private func assertSwitchOrder(
        _ items: [MeshClientEvent], epoch: Int, file: StaticString = #filePath, line: UInt = #line
    ) {
        guard let switchIndex = items.firstIndex(where: {
            if case .pairingChanged(_, let stamp) = $0 { return stamp == epoch } else { return false }
        }) else {
            XCTFail("no .pairingChanged with epoch \(epoch)", file: file, line: line)
            return
        }
        XCTAssertEqual(items.firstIndex { crewEpochStamp($0) == epoch }, switchIndex, file: file, line: line)
        let before = items[..<switchIndex].compactMap(crewEpochStamp)
        XCTAssertTrue(before.allSatisfy { $0 < epoch }, "before the switch: \(before)", file: file, line: line)
        let newCrew = items[(switchIndex + 1)...].contains {
            if case .pairingChanged = $0 { return false }
            return crewEpochStamp($0) == epoch
        }
        XCTAssertTrue(newCrew, "no event of the new crew after the switch", file: file, line: line)
    }

    /// Once a `.pairingChanged` has been read, every `.delivery`/`.connectGuard` carries exactly the
    /// epoch of the last one before it.
    private func assertStampsFollowPairingChanges(
        _ items: [MeshClientEvent], file: StaticString = #filePath, line: UInt = #line
    ) {
        var current: Int?
        for item in items {
            if case .pairingChanged(_, let epoch) = item {
                if let current { XCTAssertGreaterThanOrEqual(epoch, current, file: file, line: line) }
                current = epoch
            } else if let stamp = crewEpochStamp(item), let current {
                XCTAssertEqual(stamp, current, "a stamp that is not the current switch's", file: file, line: line)
            }
        }
    }

    // I-8 1
    func testPairingChangedCarriesTheEpochCurrentWhenItIsSent() async {
        let rig = MeshClientRig()
        let nodeID = MeshClientRig.nodeID
        let (client, events) = await rig.readyClient(crew: crewA)
        let paired = await events.wait { _ in events.pairingChanges.contains { $0.pairedPeripheralId == nodeID } }
        XCTAssertTrue(paired)
        let toB = await client.setCrew(crewB)
        let toA = await client.setCrew(crewA)
        XCTAssertEqual([toB, toA], [2, 3])
        await client.unpair()
        let unpaired = await events.wait { _ in
            events.stampedPairingChanges.contains { $0.pairing.pairedPeripheralId == nil && $0.crewEpoch == 3 }
        }
        XCTAssertTrue(unpaired)

        let changes = events.stampedPairingChanges
        let keyA = crewA.crewKey.keyId
        let keyB = crewB.crewKey.keyId
        // The start's crew mirror: the crew changed, so the bumped epoch.
        XCTAssertEqual(changes.first?.pairing.crewKeyId, keyA)
        XCTAssertEqual(changes.first?.crewEpoch, 1)
        // The handshake and the unpair change the node only: the epoch stays.
        XCTAssertTrue(changes.contains {
            $0.pairing.pairedPeripheralId == nodeID && $0.pairing.crewKeyId == keyA && $0.crewEpoch == 1
        })
        XCTAssertTrue(changes.contains { $0.pairing.crewKeyId == keyB && $0.crewEpoch == 2 })
        XCTAssertTrue(changes.contains {
            $0.pairing.crewKeyId == keyA && $0.pairing.pairedPeripheralId == nodeID && $0.crewEpoch == 3
        })
        XCTAssertNil(changes.last?.pairing.pairedPeripheralId)
        XCTAssertEqual(changes.last?.crewEpoch, 3)
        let epochs = changes.map(\.crewEpoch)
        XCTAssertEqual(epochs, epochs.sorted(), "epochs: \(epochs)")
        await client.stop()
    }

    // I-8 2
    func testASwitchsPairingChangedComesBeforeEveryEventOfTheNewCrew() async throws {
        // Set up for B: B's texts pass, and A's guard finds the node not set up.
        let rig = MeshClientRig(scenario: .configured(crewB.crewKey, blePin: SimRig.pin))
        let (client, events) = await rig.readyClient(crew: crewA)
        let guardedA = await events.wait { _ in
            events.stampedGuardEvents.contains { $0.event == .notConfiguredForCrew && $0.crewEpoch == 1 }
        }
        XCTAssertTrue(guardedA)

        let beforeB = await client.crewEpoch
        let toB = await client.setCrew(crewB)
        XCTAssertEqual(toB, beforeB + 1)
        // The node seals its friends' texts with B from the switch on.
        let msgId = try XCTUnwrap(rig.node.receiveText(from: MeshClientRig.alex.nodeNum, text: "in B"))
        let arrived = await events.wait { _ in
            events.stampedDeliveries.contains {
                if case .record(.incomingText(let text)) = $0.update { return text.msgId == msgId && $0.crewEpoch == toB }
                return false
            }
        }
        XCTAssertTrue(arrived, "B's engine did not stamp the text with B's epoch")
        assertSwitchOrder(events.items, epoch: toB)

        // B→A: A's guard is attached inside the same call, and reports the node.
        let beforeA = await client.crewEpoch
        let toA = await client.setCrew(crewA)
        XCTAssertEqual(toA, beforeA + 1)
        let guardedAgain = await events.wait { _ in
            events.stampedGuardEvents.contains { $0.event == .notConfiguredForCrew && $0.crewEpoch == toA }
        }
        XCTAssertTrue(guardedAgain)
        assertSwitchOrder(events.items, epoch: toA)
        assertStampsFollowPairingChanges(events.items)
        await client.stop()
    }

    // I-8 3
    func testBackToBackSwitchesStepTheEpochByOneInStreamOrder() async {
        // A node set up for no crew: every attached guard reports it.
        let rig = MeshClientRig(scenario: .factory)
        let crewC = MeshClientRig.crewC
        let (client, events) = await rig.readyClient(crew: crewA)
        let guarded = await events.wait { _ in events.stampedGuardEvents.contains { $0.crewEpoch == 1 } }
        XCTAssertTrue(guarded)

        async let first = client.setCrew(crewB)
        async let second = client.setCrew(crewC)
        let results = await [first, second]
        XCTAssertEqual(results.sorted(), [2, 3])
        let last = await events.wait { _ in events.stampedGuardEvents.contains { $0.crewEpoch == 3 } }
        XCTAssertTrue(last)

        let switches = events.stampedPairingChanges.filter { $0.crewEpoch >= 2 }
        XCTAssertEqual(switches.map(\.crewEpoch), [2, 3])
        // Each mirror is the crew whose `setCrew` returned that epoch.
        let keyB = crewB.crewKey.keyId
        let keyC = crewC.crewKey.keyId
        let expected = results[0] == 2 ? [keyB, keyC] : [keyC, keyB]
        XCTAssertEqual(switches.map(\.pairing.crewKeyId), expected)
        assertSwitchOrder(events.items, epoch: 3)
        assertStampsFollowPairingChanges(events.items)
        await client.stop()
    }

    // I-8 4
    func testAKeyLostStartStaysAtZeroThenLeavingAndRejoiningCountOneEach() async {
        let rig = MeshClientRig(pairing: PairingState(crewName: "Crew A", crewKeyId: crewA.crewKey.keyId))
        let (client, events) = await rig.startedClient(crew: nil)
        let epoch = await client.crewEpoch
        XCTAssertEqual(epoch, 0)
        let snapshot = await client.snapshot()
        XCTAssertTrue(snapshot.crewKeyLost)
        // The client yields the event before `start` returns, but the collector reads its stream in a task of
        // its own: wait for it instead of reading `items` at once (N77: that read raced the collector).
        let lostSeen = await events.wait { $0.contains { if case .crewKeyLost = $0 { return true } else { return false } } }
        XCTAssertTrue(lostSeen)
        XCTAssertTrue(events.stampedPairingChanges.isEmpty)

        let left = await client.setCrew(nil)
        XCTAssertEqual(left, 1)
        let rejoined = await client.setCrew(crewA)
        XCTAssertEqual(rejoined, 2)
        let changes = events.stampedPairingChanges
        XCTAssertEqual(changes.map(\.crewEpoch), [1, 2])
        XCTAssertEqual(changes.map(\.pairing.crewKeyId), [nil, crewA.crewKey.keyId])
        await client.stop()
    }

    // I-8 5
    func testAFailedFirstPairingThenARepairKeepsTheEpoch() async throws {
        let rig = MeshClientRig()
        rig.node.setPairingSucceeds(false)
        let (client, events) = await rig.startedClient(crew: crewA)
        await client.pair(nodeID: MeshClientRig.nodeID, name: "Node A")
        let failed = await events.wait { _ in !events.failures.isEmpty && events.links.last == .notPaired }
        XCTAssertTrue(failed)
        var epoch = await client.crewEpoch
        XCTAssertEqual(epoch, 1)

        rig.node.setPairingSucceeds(true)
        await client.pair(nodeID: MeshClientRig.nodeID, name: "Node A")
        let ready = await events.waitReady()
        XCTAssertTrue(ready)
        let sent = try await client.send(text: "after the re-pair")
        let stamped = await events.wait { _ in
            events.stampedDeliveries.contains {
                if case .record(.outbound(let message)) = $0.update { return message.msgId == sent.msgId }
                return false
            }
        }
        XCTAssertTrue(stamped)
        epoch = await client.crewEpoch
        XCTAssertEqual(epoch, 1)
        XCTAssertEqual(Set(events.items.compactMap(crewEpochStamp)), [1])
        await client.stop()
    }

    // I-8 5
    func testASetCrewQueuedBehindAFailedPairingsTeardownStepsTheEpochByOne() async {
        let rig = MeshClientRig()
        rig.node.setPairingSucceeds(false)
        let (client, events) = await rig.startedClient(crew: crewA)
        let before = await client.crewEpoch
        let stream = await client.events()
        let crewB = crewB
        let result = EpochBox()
        let reading = Task {
            await readClientEvents(stream) { event in
                guard case .session(.state(.waitingToReconnect)) = event else { return false }
                // Queued behind the teardown that this failure has just queued.
                result.value = await client.setCrew(crewB)
                return true
            }
        }
        await client.pair(nodeID: MeshClientRig.nodeID, name: "Node A")
        let switched = await reading.value
        XCTAssertTrue(switched)
        XCTAssertEqual(result.value, before + 1)
        let failed = await events.wait { _ in !events.failures.isEmpty }
        XCTAssertTrue(failed)
        XCTAssertEqual(events.stampedPairingChanges.last?.crewEpoch, before + 1)
        XCTAssertEqual(events.stampedPairingChanges.last?.pairing.crewKeyId, crewB.crewKey.keyId)
        await client.stop()
    }

    /// A start over a saved mirror that already names the invite's crew still bumps the epoch, and
    /// that bump has its switch point too: one `.pairingChanged` at the new epoch, with no save
    /// (nothing in the pairing changed).
    func testAStartOverAMirrorOfTheSameCrewSendsItsSwitchPointWithoutASave() async {
        let mirror = PairingState(crewName: "Crew A", crewKeyId: crewA.crewKey.keyId)
        let rig = MeshClientRig(pairing: mirror)
        let (client, events) = await rig.startedClient(crew: crewA)
        let epoch = await client.crewEpoch
        XCTAssertEqual(epoch, 1)
        XCTAssertEqual(events.snapshotCrewEpoch, 0)
        let sent = await events.wait { _ in !events.stampedPairingChanges.isEmpty }
        XCTAssertTrue(sent)
        let changes = events.stampedPairingChanges
        XCTAssertEqual(changes.map(\.crewEpoch), [1])
        XCTAssertEqual(changes.map(\.pairing), [mirror])
        await client.stop()
        let saves = await rig.memoryPairing?.saveCount
        XCTAssertEqual(saves, 0, "an unchanged pairing was written")
    }

    /// The same launch through the host rule: the start's switch point names the same crew on both
    /// sides, so nothing is cleared, and the handshake's `.pairingChanged` is no switch.
    func testALaunchOverTheSameCrewIsOneSwitchThatClearsNothing() async {
        let keyA = crewA.crewKey.keyId
        let rig = MeshClientRig(pairing: PairingState(crewName: "Crew A", crewKeyId: keyA))
        let nodeID = MeshClientRig.nodeID
        let (client, events) = await rig.readyClient(crew: crewA)
        let paired = await events.wait { _ in events.pairingChanges.contains { $0.pairedPeripheralId == nodeID } }
        XCTAssertTrue(paired)

        var gate = CrewEpochGate(crewKeyId: keyA)
        var switches: [CrewEpochGate.Switch] = []
        var switchedBeforePairing: Bool?
        for item in events.items {
            switch item {
            case .snapshot(let snapshot):
                gate.observe(snapshot: snapshot)
            case .pairingChanged(let pairing, let epoch):
                guard let change = gate.observe(pairingChanged: pairing, crewEpoch: epoch) else { break }
                switches.append(change)
                switchedBeforePairing = pairing.pairedPeripheralId == nil
            case .delivery(_, let epoch), .connectGuard(_, let epoch):
                XCTAssertTrue(gate.accept(epoch))
            default:
                break
            }
        }
        XCTAssertEqual(switches, [CrewEpochGate.Switch(crewEpoch: 1, fromKeyId: keyA, toKeyId: keyA)])
        XCTAssertNil(switches.first?.leftCrewKeyId)
        // The start's, not the handshake's read as one.
        XCTAssertEqual(switchedBeforePairing, true)
        await client.stop()
    }
}

/// A value set inside a reader task and read by the test afterwards.
private final class EpochBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Int?

    var value: Int? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}
