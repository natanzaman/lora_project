import Foundation
import MeshProto
import XCTest
@testable import MeshKit

final class SimulatedNodeHistoryTests: XCTestCase {
    private func heartbeat() -> ToRadio {
        var t = ToRadio()
        t.heartbeat = Heartbeat()
        return t
    }

    func testTheDefaultLimitIsTheNamedConstant() {
        XCTAssertEqual(SimulatedNode.defaultHistoryLimit, 500)
        let node = SimulatedNode(clock: ManualClock())
        for _ in 0..<(SimulatedNode.defaultHistoryLimit + 20) { _ = node.respond(to: heartbeat()) }
        XCTAssertEqual(node.received.count, SimulatedNode.defaultHistoryLimit)
        XCTAssertEqual(node.heartbeatCount, SimulatedNode.defaultHistoryLimit + 20, "behaviour is not trimmed")
    }

    func testEveryHistoryKeepsTheNewestEntries() {
        let cap = 5
        let node = SimulatedNode(clock: ManualClock(), historyLimit: cap)
        for i in 0..<(cap + 7) {
            var want = ToRadio()
            want.wantConfigID = UInt32(i)
            _ = node.respond(to: want)
        }
        XCTAssertEqual(node.wantConfigNonces, (7..<12).map { UInt32($0) })
        XCTAssertEqual(node.received.count, cap)
        let ids = node.received.compactMap { r -> UInt32? in
            if case .wantConfigID(let n)? = r.payloadVariant { return n } else { return nil }
        }
        XCTAssertEqual(ids, (7..<12).map { UInt32($0) })

        // Admin messages and setting ids: alternate the hop limit so every write changes it.
        for i in 0..<(cap + 4) {
            var cfg = Config()
            cfg.lora.hopLimit = i % 2 == 0 ? 4 : 5
            var admin = AdminMessage()
            admin.setConfig = cfg
            var data = DataMessage()
            data.portnum = .adminApp
            data.payload = try! admin.serializedData()
            var packet = MeshPacket()
            packet.to = SimulatedNode.ownNodeNum
            packet.id = UInt32(100 + i)
            packet.decoded = data
            var t = ToRadio()
            t.packet = packet
            _ = node.respond(to: t)
        }
        XCTAssertEqual(node.adminMessages.count, cap)
        XCTAssertEqual(node.settingIdsWritten.count, cap)
        XCTAssertEqual(node.settingIdsWritten.last, "lora.hop_limit")
        XCTAssertEqual(node.packetsReceived.map(\.id), (104..<109).map { UInt32($0) }, "newest packets kept, oldest dropped")
    }
}
