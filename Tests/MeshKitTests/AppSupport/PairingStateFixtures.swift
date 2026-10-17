import Foundation
@testable import MeshKit

/// The demo's full `app-state.json` as `AppState` wrote it before `PairingState` existed (every
/// key present, `.sortedKeys`, as `FileAppStateStore` saves it). Captured from the pre-2B encoder;
/// the bytes must never change, because festy and the demo read this file. Fake values only: no
/// crew key, no PIN.
enum PairingStateFixtures {
    static let fullAppStateJSON = #"{"crewKeyId":3735928559,"crewName":"Fixture Crew","displayName":"Tester","fieldTestMode":true,"incoming":[{"fromNode":287454020,"hopsAway":2,"msgId":9007199254740993,"readAtMs":1760000050000,"receivedAtMs":1760000000500,"sentAtMs":1760000000000,"text":"hello \/ crew"},{"fromNode":572662306,"msgId":18446744073709551615,"receivedAtMs":1760000100250,"replyTo":{"fromNode":287454020,"msgId":9007199254740993},"sentAtMs":1760000100000,"text":"reply"}],"locationPreference":"phone","memberLastHeard":{"287454020":1760000000500,"572662306":1760000100250},"pairedNodeName":"Fake Node","pairedNodeNum":4027448014,"pairedPeripheralId":"00000000-0000-4000-8000-00000000F00D","sendReadReceipts":false,"version":1}"#

    /// The values the fixture holds, built through the pre-2B memberwise init so it keeps compiling
    /// across the change.
    static func fullAppState() -> AppState {
        var state = AppState(
            crewName: "Fixture Crew", crewKeyId: 3_735_928_559,
            pairedPeripheralId: "00000000-0000-4000-8000-00000000F00D",
            pairedNodeName: "Fake Node", pairedNodeNum: 4_027_448_014, displayName: "Tester",
            locationPreference: .phone, sendReadReceipts: false, fieldTestMode: true)
        state.record(IncomingText(
            fromNode: 287_454_020, msgId: 9_007_199_254_740_993, text: "hello / crew",
            sentAtMs: 1_760_000_000_000, receivedAtMs: 1_760_000_000_500, hopsAway: 2))
        state.record(IncomingText(
            fromNode: 572_662_306, msgId: 18_446_744_073_709_551_615, text: "reply",
            sentAtMs: 1_760_000_100_000, receivedAtMs: 1_760_000_100_250, hopsAway: nil,
            replyTo: Receipt(fromNode: 287_454_020, msgId: 9_007_199_254_740_993)))
        state.markRead(fromNode: 287_454_020, msgId: 9_007_199_254_740_993, atMs: 1_760_000_050_000)
        state.recordMember(node: 287_454_020, atMs: 1_760_000_000_500)
        state.recordMember(node: 572_662_306, atMs: 1_760_000_100_250)
        return state
    }

    /// `.sortedKeys` only, exactly as `FileAppStateStore.save` encodes.
    static func sortedJSON<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }
}
