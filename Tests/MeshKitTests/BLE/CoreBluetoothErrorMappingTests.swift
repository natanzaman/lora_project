#if canImport(CoreBluetooth)
import CoreBluetooth
import XCTest
@testable import MeshKit

/// Only the pure mapping functions: these tests must never create a
/// `CBCentralManager` (TCC kills a test process without a Bluetooth usage string).
final class CoreBluetoothErrorMappingTests: XCTestCase {
    private func attError(_ code: CBATTError.Code, _ text: String = "ATT says no") -> NSError {
        NSError(domain: CBATTErrorDomain, code: code.rawValue, userInfo: [NSLocalizedDescriptionKey: text])
    }

    private func cbError(_ code: CBError.Code, _ text: String = "CB says no") -> NSError {
        NSError(domain: CBErrorDomain, code: code.rawValue, userInfo: [NSLocalizedDescriptionKey: text])
    }

    private func map(_ error: Error?) -> BLEError {
        CoreBluetoothCentral.mapError(error, context: "read X")
    }

    func testPairingAndEncryptionFailuresAreAuthenticationFailed() {
        let errors: [NSError] = [
            attError(.insufficientAuthentication),
            attError(.insufficientEncryption),
            attError(.insufficientEncryptionKeySize),
            attError(.insufficientAuthorization),
            cbError(.peerRemovedPairingInformation),
            cbError(.encryptionTimedOut),
        ]
        for error in errors {
            guard case .authenticationFailed = map(error) else {
                return XCTFail("\(error.domain) \(error.code) mapped to \(map(error))")
            }
        }
    }

    func testLinkLossIsDisconnected() {
        for code in [CBError.Code.peripheralDisconnected, .connectionTimeout, .connectionFailed] {
            guard case .disconnected(let message?) = map(cbError(code)) else {
                return XCTFail("\(code) mapped to \(map(cbError(code)))")
            }
            XCTAssertTrue(message.contains("CB says no"))
        }
    }

    func testEverythingElseIsOperationFailed() {
        XCTAssertEqual(map(attError(.readNotPermitted, "Reading is not permitted.")),
                       .operationFailed("read X: Reading is not permitted."))
        XCTAssertEqual(map(attError(.invalidHandle)), .operationFailed("read X: ATT says no"))
        XCTAssertEqual(map(cbError(.operationCancelled)), .operationFailed("read X: CB says no"))
        XCTAssertEqual(map(cbError(.unknown)), .operationFailed("read X: CB says no"))
        let other = NSError(domain: NSPOSIXErrorDomain, code: 5, userInfo: [NSLocalizedDescriptionKey: "I/O"])
        XCTAssertEqual(map(other), .operationFailed("read X: I/O"))
    }

    func testDescriptionIsKept() {
        XCTAssertEqual(map(attError(.insufficientEncryption, "Encryption is insufficient.")),
                       .authenticationFailed("read X: Encryption is insufficient."))
    }

    func testBridgedSwiftErrorsMapLikeNSErrors() {
        let bridged = CBError(.peerRemovedPairingInformation, userInfo: [NSLocalizedDescriptionKey: "Peer removed pairing information"])
        XCTAssertEqual(map(bridged), .authenticationFailed("read X: Peer removed pairing information"))
        let att = CBATTError(.insufficientAuthentication, userInfo: [NSLocalizedDescriptionKey: "Authentication is insufficient."])
        XCTAssertEqual(map(att), .authenticationFailed("read X: Authentication is insufficient."))
    }

    func testNilErrorFallsBackToContext() {
        XCTAssertEqual(map(nil), .operationFailed("read X"))
    }

    func testConnectFailuresAreConnectFailedUnlessPairing() {
        XCTAssertEqual(CoreBluetoothCentral.mapConnectError(cbError(.connectionFailed), context: "connect"),
                       .connectFailed("connect: CB says no"))
        XCTAssertEqual(CoreBluetoothCentral.mapConnectError(cbError(.unknown), context: "connect"),
                       .connectFailed("connect: CB says no"))
        XCTAssertEqual(CoreBluetoothCentral.mapConnectError(cbError(.peerRemovedPairingInformation), context: "connect"),
                       .authenticationFailed("connect: CB says no"))
        XCTAssertEqual(CoreBluetoothCentral.mapConnectError(nil, context: "connect"), .connectFailed("connect"))
    }

    func testStateMappingIsOneToOne() {
        let pairs: [(CBManagerState, BLECentralState)] = [
            (.unknown, .unknown), (.resetting, .resetting), (.unsupported, .unsupported),
            (.unauthorized, .unauthorized), (.poweredOff, .poweredOff), (.poweredOn, .poweredOn),
        ]
        for (cb, expected) in pairs {
            XCTAssertEqual(CoreBluetoothCentral.mapState(cb), expected)
        }
    }
}
#endif
