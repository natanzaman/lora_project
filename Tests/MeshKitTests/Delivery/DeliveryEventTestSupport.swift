import Foundation
import MeshProto
import XCTest
@testable import MeshKit
@testable import meshctl

extension DeliveryHarness {
    /// A peer's sealed event envelope under the harness crew key.
    static func sealEvent(_ event: EventMessage, from node: UInt32, msgId: UInt64) throws -> Data {
        try CrewCipher(crewKey: testKey).seal(.event(event), fromNode: node, nonce: DeliveryNonces.nonce(forMsgId: msgId))
    }
}
