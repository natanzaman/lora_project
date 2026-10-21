import Foundation
import XCTest
@testable import MeshKit

final class DiagnosticRedactionTests: XCTestCase {
    // MARK: NodeTag

    func testANodeTagKeepsOnlyTheLastFourHexCharacters() {
        XCTAssertEqual(NodeTag(0xf1b1_cefe).value, "cefe")
        XCTAssertEqual(NodeTag(0x0000_000a).value, "000a")
        XCTAssertEqual(NodeTag(0xFFFF_FFFF).value, "ffff")
        XCTAssertEqual(NodeTag(0x51A0_1001).description, "1001")
    }

    func testANodeTagEncodesAsThatFourCharacterStringAlone() throws {
        let json = String(decoding: try JSONEncoder().encode([NodeTag(0xf1b1_cefe)]), as: UTF8.self)
        XCTAssertEqual(json, "[\"cefe\"]")
        XCTAssertFalse(json.contains("f1b1"))
        XCTAssertEqual(try JSONDecoder().decode([NodeTag].self, from: Data(json.utf8)), [NodeTag(0x1234_cefe)])
    }

    func testANodeTagRefusesAnythingButFourHexCharacters() {
        for bad in ["\"cefef\"", "\"cef\"", "\"CEFE\"", "\"!cef\"", "\"\""] {
            XCTAssertThrowsError(try JSONDecoder().decode([NodeTag].self, from: Data("[\(bad)]".utf8)), bad)
        }
    }

    // MARK: DiagnosticCode

    func testTheCodeValidatorAcceptsOnlyTheAllowedAlphabetAndLength() {
        XCTAssertTrue(DiagnosticCode.isValid("transport.connect_failed"))
        XCTAssertTrue(DiagnosticCode.isValid("a"))
        XCTAssertTrue(DiagnosticCode.isValid(String(repeating: "a", count: 48)))
        XCTAssertFalse(DiagnosticCode.isValid(""))
        XCTAssertFalse(DiagnosticCode.isValid(String(repeating: "a", count: 49)))
        for bad in ["Upper", "has space", "dash-ed", "colon:", "slash/", "tab\t", "caf\u{e9}", "quote\"", "\n"] {
            XCTAssertFalse(DiagnosticCode.isValid(bad), bad)
        }
    }

    func testACodeFromALiteralKeepsItsText() {
        XCTAssertEqual(DiagnosticCode("pairing.timeout").rawValue, "pairing.timeout")
    }

    func testDecodingACodeChecksTheAlphabet() throws {
        XCTAssertEqual(try JSONDecoder().decode([DiagnosticCode].self, from: Data("[\"a.b_c1\"]".utf8)).first?.rawValue, "a.b_c1")
        XCTAssertThrowsError(try JSONDecoder().decode([DiagnosticCode].self, from: Data("[\"Hello World\"]".utf8)))
    }

    func testAnUnknownErrorIsOtherDotItsTypeNameAndNothingElse() {
        struct MyOddError: Error, CustomStringConvertible {
            var description: String { "secret message text" }
        }
        enum HiddenFailure: Error { case boom(String) }
        XCTAssertEqual(DiagnosticCode(describing: MyOddError()).rawValue, "other.my_odd_error")
        XCTAssertEqual(DiagnosticCode(describing: HiddenFailure.boom("hello world")).rawValue, "other.hidden_failure")
        XCTAssertEqual(DiagnosticCode(describing: CancellationError()).rawValue, "other.cancellation_error")
    }

    func testSystemErrorsBecomeNserrorDomainSuffixAndCode() {
        let cb = NSError(domain: "CBErrorDomain", code: 14, userInfo: [NSLocalizedDescriptionKey: "Peer removed pairing information"])
        XCTAssertEqual(DiagnosticCode(describing: cb).rawValue, "nserror.cberrordomain.14")
        let negative = NSError(domain: "NSURLErrorDomain", code: -1009, userInfo: nil)
        XCTAssertEqual(DiagnosticCode(describing: negative).rawValue, "nserror.nsurlerrordomain.n1009")
        let dotted = NSError(domain: "com.apple.CoreBluetooth Domain", code: 3, userInfo: nil)
        XCTAssertTrue(DiagnosticCode.isValid(DiagnosticCode(describing: dotted).rawValue))
        XCTAssertFalse(DiagnosticCode(describing: cb).rawValue.contains("pairing"))
    }

    // MARK: Every MeshKit error

    /// One value of every case of every MeshKit error enum, with text in the associated values.
    private var everyError: [Error] {
        let secret = "SECRET-TEXT-7777"
        var errors: [Error] = [
            TransportError.notConnected, TransportError.connectFailed(secret), TransportError.writeFailed(secret),
            BLEError.unavailable(.poweredOff), BLEError.peripheralNotFound(BLEPeripheralID(UUID())),
            BLEError.connectFailed(secret), BLEError.disconnected(secret), BLEError.disconnected(nil),
            BLEError.serviceNotFound(BLEUUID(secret)), BLEError.characteristicNotFound(BLEUUID(secret)),
            BLEError.authenticationFailed(secret), BLEError.operationFailed(secret),
            BLEError.busy(BLEUUID(secret)), BLEError.cancelled,
            StreamFramerError.payloadTooLarge, AppStateError.newerVersion(9), AppSecretsError.corrupt,
            NodeMarkStoreError.corrupt,
            DeliveryError.invalidText(.malformed), DeliveryError.queueFull, DeliveryError.nonceCollision,
            DeliveryError.storageFailed, DeliveryError.stopped,
            DeliveryError.noCrewKey, DeliveryError.ambiguousCrew, DeliveryError.noPersonalKey, DeliveryError.wrongAudience,
            PacketSendError.notReady, PacketSendError.payloadTooLarge, PacketSendError.transportFailed(secret),
            PacketSendError.extraChannelEnabled, PacketSendError.notConfiguredForCrew,
            PacketSendError.notCrewChannel, PacketSendError.nodeRestarting,
            NodeConfigError.missingPin, NodeConfigError.badPin, NodeConfigError.badOwnerName,
            NodeConfigError.notReady, NodeConfigError.extraChannelsPresent, NodeConfigError.badSOSText,
            NodeConfigError.writeRejected(step: secret, code: 4),
            NodeConfigError.writeFailed(step: secret, reason: secret), NodeConfigError.timedOut(secret),
            NodeConfigError.incompleteConfig, NodeConfigError.notConfiguredForCrew,
            NodeConfigError.transactionDiscarded(step: secret, reason: secret, reboot: .confirmed),
            NodeConfigError.commitUnconfirmed(reason: secret, reboot: .neverDelivered),
        ]
        errors += [CrewKeyError.badLength]
        let envelope: [EnvelopeError] = [
            .malformed, .unsupportedVersion, .unknownType, .badNonceLength, .keyIdMismatch, .ciphertextTooShort,
            .authFailed, .malformedBody, .invalidBody, .payloadTooLarge,
        ]
        let invite: [CrewInviteError] = [.badScheme, .malformed, .missingField, .unsupportedVersion, .badKey, .keyIdMismatch, .badName]
        errors += envelope as [Error]
        errors += invite as [Error]
        return errors
    }

    func testEveryMeshKitErrorMapsToAValidCodeWithoutItsText() {
        for error in everyError {
            let code = DiagnosticCode(describing: error).rawValue
            XCTAssertTrue(DiagnosticCode.isValid(code), "\(error) -> \(code)")
            XCTAssertFalse(code.hasPrefix("other."), "\(error) fell through to \(code)")
            XCTAssertFalse(code.contains("7777"), "\(error) -> \(code)")
        }
    }

    func testTheCodePerCaseIsTheDocumentedOne() {
        XCTAssertEqual(DiagnosticCode(describing: TransportError.connectFailed("x")).rawValue, "transport.connect_failed")
        XCTAssertEqual(DiagnosticCode(describing: TransportError.writeFailed("x")).rawValue, "transport.write_failed")
        XCTAssertEqual(DiagnosticCode(describing: TransportError.notConnected).rawValue, "transport.not_connected")
        XCTAssertEqual(DiagnosticCode(describing: DeliveryError.queueFull).rawValue, "delivery.queue_full")
        XCTAssertEqual(DiagnosticCode(describing: DeliveryError.noCrewKey).rawValue, "delivery.no_crew_key")
        XCTAssertEqual(DiagnosticCode(describing: DeliveryError.ambiguousCrew).rawValue, "delivery.ambiguous_crew")
        XCTAssertEqual(DiagnosticCode(describing: DeliveryError.noPersonalKey).rawValue, "delivery.no_personal_key")
        XCTAssertEqual(DiagnosticCode(describing: DeliveryError.wrongAudience).rawValue, "delivery.wrong_audience")
        XCTAssertEqual(DiagnosticCode(describing: PacketSendError.nodeRestarting).rawValue, "send.node_restarting")
        XCTAssertEqual(DiagnosticCode(describing: NodeConfigError.writeRejected(step: "s", code: 1)).rawValue, "node_config.write_rejected")
    }

    func testTheCodesOfOneEnumAreDistinct() {
        let node: [Error] = [
            NodeConfigError.missingPin, NodeConfigError.badPin, NodeConfigError.badOwnerName, NodeConfigError.notReady,
            NodeConfigError.extraChannelsPresent, NodeConfigError.badSOSText, NodeConfigError.writeRejected(step: "", code: 0),
            NodeConfigError.writeFailed(step: "", reason: ""), NodeConfigError.timedOut(""), NodeConfigError.incompleteConfig,
            NodeConfigError.notConfiguredForCrew,
            NodeConfigError.transactionDiscarded(step: "", reason: "", reboot: .confirmed),
            NodeConfigError.commitUnconfirmed(reason: "", reboot: .confirmed),
        ]
        XCTAssertEqual(Set(node.map { DiagnosticCode(describing: $0) }).count, node.count)
    }

    func testStringRawErrorsUseTheirRawValueInSnakeCase() {
        XCTAssertEqual(DiagnosticCode(describing: CrewKeyError.badLength).rawValue, "crew_key." + DiagnosticCode.snake(CrewKeyError.badLength.rawValue))
        XCTAssertEqual(DiagnosticCode(describing: CrewInviteError.badScheme).rawValue, "invite.bad_scheme")
        XCTAssertEqual(DiagnosticCode(describing: EnvelopeError.authFailed).rawValue, "envelope.auth_failed")
    }

    func testEveryEnvelopeErrorAndDeliveryFailureAndDropReasonIsAValidCode() {
        for raw in ["authFailed", "storageFailed", "stale", "duplicate", "future", "nonsense with spaces", "Z"] {
            let code = DiagnosticMapper.dropCode(raw)
            XCTAssertTrue(DiagnosticCode.isValid(code.rawValue), raw)
        }
        XCTAssertEqual(DiagnosticMapper.dropCode("a user typed this").rawValue, "other.unknown_reason")
        for failure in [DeliveryFailure.noReceipt, .expired, .rejectedByNode, .nodeChanged, .storageFailed, .tooLarge, .notCrewChannel] {
            XCTAssertTrue(DiagnosticCode.isValid(DiagnosticMapper.code(for: failure).rawValue))
        }
    }

    func testAVersionKeepsAtMostAShortSafeAlphabet() {
        XCTAssertEqual(DiagnosticVersion("1.4.2-beta+7").value, "1.4.2-beta+7")
        XCTAssertEqual(DiagnosticVersion("hello world, secret!").value, "helloworldsecret")
        XCTAssertEqual(DiagnosticVersion(String(repeating: "9", count: 100)).value.count, 24)
        XCTAssertEqual(DiagnosticVersion("").value, "unknown")
    }

    /// Review minor 6: the app gets its version strings from MeshKit, not by building versions from text.
    func testTheCurrentAppInfoCarriesTheOsVersionAndOnlyVersionCharacters() {
        let info = DiagnosticAppInfo.current()
        let os = ProcessInfo.processInfo.operatingSystemVersion
        XCTAssertEqual(info.os.value, "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)")
        for version in [info.appVersion, info.build, info.os] {
            XCTAssertLessThanOrEqual(version.value.utf8.count, DiagnosticVersion.maxLength)
            XCTAssertNoThrow(try JSONDecoder().decode(DiagnosticVersion.self, from: JSONEncoder().encode(version)))
        }
    }
}
