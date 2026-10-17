import Foundation
import XCTest
@testable import MeshKit

/// `CrewEpochGate`: the host rule on `MeshClientEvent`'s crew epochs as a pure value.
final class CrewEpochGateTests: XCTestCase {
    private let keyA: UInt32 = 0xA
    private let keyB: UInt32 = 0xB

    private func pairing(_ keyId: UInt32?, node: String? = nil) -> PairingState {
        PairingState(crewName: keyId.map { "Crew \($0)" }, crewKeyId: keyId, pairedPeripheralId: node)
    }

    func testTheSnapshotRaisesLatestWithoutASwitch() {
        var gate = CrewEpochGate()
        XCTAssertEqual(gate.latest, 0)
        gate.observe(snapshot: MeshClientSnapshot(crewEpoch: 4))
        XCTAssertEqual(gate.latest, 4)
        // Never lowered.
        gate.observe(snapshot: MeshClientSnapshot(crewEpoch: 2))
        XCTAssertEqual(gate.latest, 4)
    }

    func testAPairingChangedAboveLatestIsTheSwitchPoint() {
        var gate = CrewEpochGate(crewKeyId: keyA)
        gate.observe(snapshot: MeshClientSnapshot(crewEpoch: 1))
        let change = gate.observe(pairingChanged: pairing(keyB), crewEpoch: 2)
        XCTAssertEqual(change, CrewEpochGate.Switch(crewEpoch: 2, fromKeyId: keyA, toKeyId: keyB))
        XCTAssertEqual(change?.leftCrewKeyId, keyA)
        XCTAssertEqual(gate.latest, 2)
        XCTAssertEqual(gate.crewKeyId, keyB)
    }

    func testAPairingChangedAtLatestIsNoSwitch() {
        var gate = CrewEpochGate(crewKeyId: keyA)
        gate.observe(snapshot: MeshClientSnapshot(crewEpoch: 3))
        // The node or its name changed, the crew did not.
        XCTAssertNil(gate.observe(pairingChanged: pairing(keyA, node: "node-a"), crewEpoch: 3))
        XCTAssertEqual(gate.latest, 3)
        XCTAssertEqual(gate.crewKeyId, keyA)
    }

    func testABackAndForthSwitchLeavesTheCrewBeforeIt() {
        var gate = CrewEpochGate(crewKeyId: keyA)
        let toB = gate.observe(pairingChanged: pairing(keyB), crewEpoch: 2)
        XCTAssertEqual(toB?.leftCrewKeyId, keyA)
        // A→B→A: the same key id as two switches ago, still a switch away from B.
        let backToA = gate.observe(pairingChanged: pairing(keyA), crewEpoch: 3)
        XCTAssertEqual(backToA?.leftCrewKeyId, keyB)
        XCTAssertEqual(backToA?.fromKeyId, keyB)
    }

    func testJoiningFromNoCrewOrRejoiningTheSameCrewLeavesNoData() {
        var gate = CrewEpochGate()
        let joined = gate.observe(pairingChanged: pairing(keyA), crewEpoch: 1)
        XCTAssertNotNil(joined)
        XCTAssertNil(joined?.leftCrewKeyId, "no crew before: nothing to clear")

        // Key lost, then joined again: the mirror named A all along.
        var lost = CrewEpochGate(crewKeyId: keyA)
        let rejoined = lost.observe(pairingChanged: pairing(keyA), crewEpoch: 1)
        XCTAssertNotNil(rejoined, "still a switch point: the new engine's events start after it")
        XCTAssertNil(rejoined?.leftCrewKeyId)
    }

    func testLeavingLeavesTheOldCrew() {
        var gate = CrewEpochGate(crewKeyId: keyA)
        let left = gate.observe(pairingChanged: pairing(nil), crewEpoch: 2)
        XCTAssertEqual(left?.leftCrewKeyId, keyA)
        XCTAssertNil(gate.crewKeyId)
    }

    func testAcceptRaisesLatestAndDropsStampsBelowIt() {
        var gate = CrewEpochGate()
        XCTAssertTrue(gate.accept(1), "a stamp above latest is the current crew's")
        XCTAssertEqual(gate.latest, 1)
        XCTAssertNotNil(gate.observe(pairingChanged: pairing(keyB), crewEpoch: 2))
        XCTAssertFalse(gate.accept(1), "an older crew's event after the switch point")
        XCTAssertTrue(gate.accept(2))
        XCTAssertEqual(gate.latest, 2)
    }

    func testIsCurrentNeverRaisesLatest() {
        var gate = CrewEpochGate()
        XCTAssertTrue(gate.isCurrent(5))
        XCTAssertEqual(gate.latest, 0)
        _ = gate.observe(pairingChanged: pairing(keyA), crewEpoch: 2)
        XCTAssertFalse(gate.isCurrent(1))
        XCTAssertTrue(gate.isCurrent(2))
    }

    func testAPairingChangedBelowLatestIsNeitherASwitchNorAKeyChange() {
        var gate = CrewEpochGate(crewKeyId: keyB)
        _ = gate.accept(3)
        XCTAssertNil(gate.observe(pairingChanged: pairing(keyA), crewEpoch: 2))
        XCTAssertEqual(gate.latest, 3)
        XCTAssertEqual(gate.crewKeyId, keyB)
    }
}
