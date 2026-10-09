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
}
