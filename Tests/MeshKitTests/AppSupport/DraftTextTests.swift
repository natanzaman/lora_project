import XCTest
@testable import MeshKit

final class DraftTextTests: XCTestCase {
    func testBlankDraftsAreNotSendable() {
        for draft in ["", " ", "   ", "\n", " \t\n ", "\u{00A0}"] {
            XCTAssertFalse(DraftText.isSendable(draft), "\(draft.debugDescription)")
        }
    }

    func testTextIsSendableAndKeepsItsSpaces() {
        XCTAssertTrue(DraftText.isSendable("hi"))
        XCTAssertTrue(DraftText.isSendable("  hi  "))
        XCTAssertTrue(DraftText.isSendable("a\nb"))
    }

    func testAReplyHolds144BytesAndAPlainTextHolds160() {
        XCTAssertEqual(DraftText.maxBytes(replying: false), 160)
        XCTAssertEqual(DraftText.maxBytes(replying: true), 144)
        XCTAssertEqual(DraftText.maxBytes(replying: true), CrewCipher.maxReplyTextBytes)
        XCTAssertEqual(DraftText.maxBytes(replying: false), CrewCipher.maxTextBytes)
        // The limits are the ones the cipher enforces, so a draft at the cap always seals.
        let cipher = CrewCipher(crewKey: testCrewKey())
        for replying in [false, true] {
            let cap = DraftText.maxBytes(replying: replying)
            let ref: Receipt? = replying ? Receipt(fromNode: 1, msgId: 2) : nil
            XCTAssertNoThrow(try cipher.seal(
                .text(TextMessage(sentAtMs: 1, text: String(repeating: "a", count: cap), replyTo: ref)), fromNode: 1))
            XCTAssertThrowsError(try cipher.seal(
                .text(TextMessage(sentAtMs: 1, text: String(repeating: "a", count: cap + 1), replyTo: ref)), fromNode: 1))
        }
    }
}
