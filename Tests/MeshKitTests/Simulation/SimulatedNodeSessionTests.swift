import Foundation
import MeshProto
import XCTest
@testable import MeshKit

/// `SimulatedNode` behind a real `Session`: handshake, link loss, restarts, telemetry,
/// positions, and the promise that nothing real is ever opened. UNVERIFIED against a real node.
final class SimulatedNodeSessionTests: XCTestCase {
    private let friend = SimulatedNode.sampleFriends[0]

    func testHandshakeGivesAReadySessionWithFriendsInTheNodeDB() async throws {
        let rig = await SimRig.make()
        await rig.startAndWaitReady()
        let me = await rig.session.myNode()
        XCTAssertEqual(me?.nodeNum, SimulatedNode.ownNodeNum)
        XCTAssertEqual(me?.firmwareVersion, SimulatedNode.firmwareVersion)
        let channels = await rig.session.channels()
        XCTAssertEqual(channels.count, 8)
        XCTAssertEqual(channels.filter { $0.role != "DISABLED" }.map(\.index), [0])
        let nodes = await rig.session.nodes()
        XCTAssertEqual(Set(nodes.map(\.num)), Set([SimulatedNode.ownNodeNum] + SimulatedNode.sampleFriends.map(\.nodeNum)))
        let alex = await rig.meshNode(friend.nodeNum)
        XCTAssertEqual(alex?.user?.longName, "Sim Alex")
        XCTAssertEqual(try XCTUnwrap(alex?.position?.lat), try XCTUnwrap(friend.position?.lat), accuracy: 1e-6)
        XCTAssertEqual(rig.node.wantConfigNonces.count, 1)
        await rig.stop()
    }

    func testPairingFailureKeepsTheSessionFromBecomingReadyUntilItSucceeds() async throws {
        let rig = await SimRig.make()
        rig.node.setPairingSucceeds(false)
        await rig.session.start()
        let neverReady = await rig.drive(maxSteps: 40) {
            if case .ready = await rig.session.state() { return true } else { return false }
        }
        XCTAssertFalse(neverReady)
        XCTAssertEqual(rig.transport.connectCount, 0)
        rig.node.setPairingSucceeds(true)
        await rig.drive {
            if case .ready = await rig.session.state() { return true } else { return false }
        }
        await rig.waitReady()
        await rig.stop()
    }

    func testDropLinkAndRestartHandshakeAgain() async throws {
        let rig = await SimRig.make()
        await rig.startAndWaitReady()
        rig.node.dropLink()
        var reached = await rig.drive { rig.node.wantConfigNonces.count >= 2 }
        XCTAssertTrue(reached, "no second handshake after the link dropped")
        await rig.waitReady()
        XCTAssertEqual(rig.node.rebootCount, 1, "a link loss is not a reboot")

        rig.node.restart(.dropLink)
        XCTAssertEqual(rig.node.rebootCount, 2)
        reached = await rig.drive { rig.node.wantConfigNonces.count >= 3 }
        XCTAssertTrue(reached, "no handshake after the restart")
        await rig.waitReady()
        let me = await rig.session.myNode()
        XCTAssertEqual(me?.rebootCount, 2)

        rig.node.restart(.inPlace)
        reached = await rig.drive { rig.node.wantConfigNonces.count >= 4 }
        XCTAssertTrue(reached, "no handshake after an in-place restart")
        await rig.stop()
    }

    func testARestartRefusesConnectionsWhileTheNodeBoots() async throws {
        let rig = await SimRig.make()
        rig.node.rebootDurationMs = 5_000
        await rig.startAndWaitReady()
        rig.node.restart(.dropLink)
        XCTAssertNotNil(rig.transport.connectError)
        // The boot ends on the clock, not before.
        await rig.clock.advance(byMs: 4_000)
        XCTAssertNotNil(rig.transport.connectError)
        let reached = await rig.drive { rig.node.wantConfigNonces.count >= 2 }
        XCTAssertTrue(reached)
        XCTAssertNil(rig.transport.connectError)
        await rig.stop()
    }

    func testTelemetryReachesTheMeshNode() async throws {
        let rig = await SimRig.make()
        await rig.startAndWaitReady()
        let before = await rig.meshNode(SimulatedNode.ownNodeNum)
        XCTAssertNil(before?.channelUtilization)
        rig.node.setOwnTelemetry(battery: 61, voltage: 3.8, channelUtilization: 12.5, airUtilTx: 1.25)
        await sessionWaitFor { await rig.meshNode(SimulatedNode.ownNodeNum)?.channelUtilization == 12.5 }
        let own = await rig.meshNode(SimulatedNode.ownNodeNum)
        XCTAssertEqual(own?.batteryLevel, 61)
        XCTAssertEqual(own?.airUtilTx, 1.25)
        XCTAssertEqual(own?.voltage, 3.8)

        // A later handshake carries the same metrics in the node's own NodeInfo.
        rig.node.dropLink()
        await rig.drive { rig.node.wantConfigNonces.count >= 2 }
        await rig.waitReady()
        let afterHandshake = await rig.meshNode(SimulatedNode.ownNodeNum)
        XCTAssertEqual(afterHandshake?.channelUtilization, 12.5)
        await rig.stop()
    }

    func testMovingAFriendAndTheOwnPositionArriveAsPositions() async throws {
        let rig = await SimRig.make()
        await rig.startAndWaitReady()
        rig.node.moveFriend(friend.nodeNum, to: 37.5, -122.25)
        rig.node.setOwnPosition(lat: 37.7, lng: -122.4)
        await rig.positions.wait { $0.count >= 2 }
        let moved = rig.positions.items.first { $0.nodeNum == friend.nodeNum }
        XCTAssertEqual(try XCTUnwrap(moved).lat, 37.5, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(moved).lng, -122.25, accuracy: 1e-6)
        let own = rig.positions.items.first { $0.nodeNum == SimulatedNode.ownNodeNum }
        XCTAssertEqual(try XCTUnwrap(own).lat, 37.7, accuracy: 1e-6)
        let node = await rig.meshNode(friend.nodeNum)
        XCTAssertEqual(try XCTUnwrap(node?.position).lat, 37.5, accuracy: 1e-6)
        await rig.stop()
    }

    /// An out-of-range position is clamped and NaN is ignored; neither traps the scaled Int32.
    func testOutOfRangeAndNaNPositionsDoNotTrapAndAreClamped() async throws {
        let rig = await SimRig.make()
        await rig.startAndWaitReady()
        rig.node.moveFriend(friend.nodeNum, to: .nan, 10)
        rig.node.setOwnPosition(lat: 5, lng: .nan)
        rig.node.moveFriend(friend.nodeNum, to: 95, 1e12)
        rig.node.setOwnPosition(lat: -.infinity, lng: -500)
        var odd = friend
        odd.position = SimulatedNode.Fix(lat: 1e300, lng: -1e300)
        rig.node.setFriends([odd])
        await rig.positions.wait { $0.count >= 2 }
        let moved = try XCTUnwrap(rig.positions.items.first { $0.nodeNum == friend.nodeNum })
        XCTAssertEqual(moved.lat, 90, accuracy: 1e-6)
        XCTAssertEqual(moved.lng, 180, accuracy: 1e-6)
        let own = try XCTUnwrap(rig.positions.items.first { $0.nodeNum == SimulatedNode.ownNodeNum })
        XCTAssertEqual(own.lat, -90, accuracy: 1e-6)
        XCTAssertEqual(own.lng, -180, accuracy: 1e-6)
        XCTAssertEqual(rig.positions.items.count, 2, "the NaN calls were ignored")
        XCTAssertEqual(rig.node.friends.first?.position?.lat, 90)
        // Direct field writes skip the entry points; the wire conversion still must not trap.
        let wild = SimulatedNode.protoPosition(SimulatedNode.Fix(lat: .nan, lng: 1e300), nowMs: 0)
        XCTAssertEqual(wild.latitudeI, 0)
        await rig.stop()
    }

    func testScriptsAreDroppedWhileTheLinkIsDown() async throws {
        let rig = await SimRig.make(crew: SimRig.crewKey)
        // Not started yet: there is no link to talk on.
        XCTAssertNotNil(rig.node.receiveText(from: friend.nodeNum, text: "hello"))
        rig.node.setOwnPosition(lat: 1, lng: 2)
        rig.node.moveFriend(friend.nodeNum, to: 3, 4)
        await rig.startAndWaitReady()
        XCTAssertTrue(rig.received.items.filter { $0.portNum == MeshKit.privateAppPort }.isEmpty)
        XCTAssertTrue(rig.received.items.filter { $0.portNum == Int(PortNum.positionApp.rawValue) }.isEmpty)
        await rig.stop()
    }

    func testFriendsSetOnALiveLinkAreAnnounced() async throws {
        let rig = await SimRig.make(friends: [])
        await rig.startAndWaitReady()
        let none = await rig.meshNode(friend.nodeNum)
        XCTAssertNil(none)
        rig.node.setFriends([friend])
        let num = friend.nodeNum
        await sessionWaitFor { await rig.meshNode(num)?.user?.shortName == "ALX1" }
        await rig.stop()
    }

    // MARK: Nothing real

    func testTheNodeOnlyEverUsesTheInMemoryTransport() async throws {
        let node = SimulatedNode()
        XCTAssertTrue(node.makeTransport() === node.transport)
        XCTAssertTrue(node.makeTransport() === node.makeTransport())
        XCTAssertTrue(type(of: node.transport) == MockTransport.self)
        try await node.transport.connect()
        XCTAssertTrue(node.transport.isConnected)
        await node.transport.disconnect()
    }

    func testTheSimulationSourcesImportNothingReal() throws {
        // Tests/MeshKitTests/Simulation/<this file> -> repo root.
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { root.deleteLastPathComponent() }
        let folder = root.appendingPathComponent("Sources/MeshKit/Simulation")
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".swift") }
        XCTAssertGreaterThanOrEqual(files.count, 3)
        let forbidden = ["import CoreBluetooth", "import IOKit", "import Network", "SerialTransport", "BLETransport",
                         "CoreBluetoothCentral", "URLSession", "@testable", "/dev/cu"]
        for file in files {
            let text = try String(contentsOf: folder.appendingPathComponent(file), encoding: .utf8)
            for word in forbidden {
                XCTAssertFalse(text.contains(word), "\(file) mentions \(word)")
            }
        }
    }
}
