import XCTest
@testable import MeshKit

final class ChatScrollPolicyTests: XCTestCase {
    /// A policy whose list is showing and has seen "a".
    private func showingPolicy() -> ChatScrollPolicy {
        var policy = ChatScrollPolicy(showing: true)
        _ = policy.firstAppear(newestId: "a")
        return policy
    }

    func testANewInboundTextAtTheBottomFollowsAnimatedAndShowsNoButton() {
        var policy = showingPolicy()
        XCTAssertTrue(policy.atBottom)
        XCTAssertEqual(policy.newestChanged(id: "b", isOwn: false), .scroll(id: "b", animated: true))
        XCTAssertFalse(policy.buttonVisible)
    }

    func testANewInboundTextAwayFromTheBottomDoesNotScrollAndShowsTheButton() {
        var policy = showingPolicy()
        policy.atBottomChanged(false)
        XCTAssertEqual(policy.newestChanged(id: "b", isOwn: false), .none)
        XCTAssertTrue(policy.buttonVisible)
    }

    func testTappingTheButtonScrollsAnimatedToTheNewestAndHidesIt() {
        var policy = showingPolicy()
        policy.atBottomChanged(false)
        _ = policy.newestChanged(id: "b", isOwn: false)
        _ = policy.newestChanged(id: "c", isOwn: false)
        XCTAssertEqual(policy.buttonTapped(), .scroll(id: "c", animated: true))
        XCTAssertFalse(policy.buttonVisible)
    }

    func testTappingWithNothingNewStillScrollsToTheNewest() {
        var policy = showingPolicy()
        policy.atBottomChanged(false)
        XCTAssertEqual(policy.buttonTapped(), .scroll(id: "a", animated: true))
        XCTAssertFalse(policy.buttonVisible)
    }

    func testTappingWithNoTextsDoesNothing() {
        var policy = ChatScrollPolicy(showing: true)
        XCTAssertEqual(policy.buttonTapped(), .none)
    }

    func testReachingTheBottomHidesTheButton() {
        var policy = showingPolicy()
        policy.atBottomChanged(false)
        _ = policy.newestChanged(id: "b", isOwn: false)
        XCTAssertTrue(policy.buttonVisible)
        policy.atBottomChanged(true)
        XCTAssertFalse(policy.buttonVisible)
        XCTAssertTrue(policy.atBottom)
    }

    func testAnOwnTextAwayFromTheBottomScrollsAndHidesTheButton() {
        var policy = showingPolicy()
        policy.atBottomChanged(false)
        _ = policy.newestChanged(id: "b", isOwn: false)
        XCTAssertTrue(policy.buttonVisible)
        XCTAssertEqual(policy.newestChanged(id: "c", isOwn: true), .scroll(id: "c", animated: true))
        XCTAssertFalse(policy.buttonVisible)
    }

    func testAnInboundTextWhileHiddenAtTheBottomScrollsOnceUnanimatedOnShow() {
        var policy = showingPolicy()
        XCTAssertEqual(policy.showingChanged(false), .none)
        XCTAssertEqual(policy.newestChanged(id: "b", isOwn: false), .none)
        XCTAssertEqual(policy.newestChanged(id: "c", isOwn: false), .none)
        XCTAssertFalse(policy.buttonVisible)
        XCTAssertEqual(policy.showingChanged(true), .scroll(id: "c", animated: false))
        XCTAssertEqual(policy.showingChanged(false), .none)
        XCTAssertEqual(policy.showingChanged(true), .none, "the pending scroll was used up")
    }

    func testAnInboundTextWhileHiddenAwayFromTheBottomShowsTheButtonAndDoesNotScrollOnShow() {
        var policy = showingPolicy()
        policy.atBottomChanged(false)
        _ = policy.showingChanged(false)
        XCTAssertEqual(policy.newestChanged(id: "b", isOwn: false), .none)
        XCTAssertTrue(policy.buttonVisible)
        XCTAssertEqual(policy.showingChanged(true), .none)
        XCTAssertTrue(policy.buttonVisible)
    }

    func testAnOwnTextWhileHiddenScrollsOnShowEvenAwayFromTheBottom() {
        var policy = showingPolicy()
        policy.atBottomChanged(false)
        _ = policy.showingChanged(false)
        XCTAssertEqual(policy.newestChanged(id: "b", isOwn: true), .none)
        XCTAssertFalse(policy.buttonVisible)
        XCTAssertEqual(policy.showingChanged(true), .scroll(id: "b", animated: false))
    }

    func testBottomReportsWhileHiddenAreIgnored() {
        // Hiding the tab removes its rows, so the sentinel "disappears": that is not the user scrolling up.
        var policy = showingPolicy()
        _ = policy.showingChanged(false)
        policy.atBottomChanged(false)
        XCTAssertTrue(policy.atBottom)
        XCTAssertEqual(policy.newestChanged(id: "b", isOwn: false), .none)
        XCTAssertFalse(policy.buttonVisible, "a hidden sentinel must not make the button show")
        XCTAssertEqual(policy.showingChanged(true), .scroll(id: "b", animated: false))
    }

    func testTheFirstAppearScrollsUnanimatedToTheNewestOnly() {
        var policy = ChatScrollPolicy(showing: true)
        XCTAssertEqual(policy.firstAppear(newestId: "z"), .scroll(id: "z", animated: false))
        XCTAssertEqual(policy.firstAppear(newestId: "y"), .none)
    }

    func testTheFirstAppearWithNoTextsDoesNothingAndTheFirstTextFollows() {
        var policy = ChatScrollPolicy(showing: true)
        XCTAssertEqual(policy.firstAppear(newestId: nil), .none)
        XCTAssertEqual(policy.newestChanged(id: "a", isOwn: false), .scroll(id: "a", animated: true))
    }

    func testTheFirstAppearWhileHiddenScrollsWhenItShows() {
        var policy = ChatScrollPolicy(showing: false)
        XCTAssertEqual(policy.firstAppear(newestId: "z"), .none)
        XCTAssertEqual(policy.showingChanged(true), .scroll(id: "z", animated: false))
        XCTAssertEqual(policy.showingChanged(false), .none)
        XCTAssertEqual(policy.showingChanged(true), .none)
    }

    func testAFirstAppearTextIsNotNewAndShowsNoButton() {
        var policy = ChatScrollPolicy(showing: true)
        policy.atBottomChanged(false)
        _ = policy.firstAppear(newestId: "z")
        XCTAssertFalse(policy.buttonVisible)
        XCTAssertEqual(policy.newestChanged(id: "z", isOwn: false), .none, "the same id is not new")
    }

    func testANilIdOnAnEmptyPolicyDoesNothing() {
        var policy = ChatScrollPolicy(showing: true)
        XCTAssertEqual(policy.newestChanged(id: nil, isOwn: false), .none)
        XCTAssertEqual(policy.newestChanged(id: nil, isOwn: true), .none)
        XCTAssertFalse(policy.buttonVisible)
        XCTAssertNil(policy.newestId)
    }

    func testAnEmptiedConversationResetsTheListToTheBottom() {
        var policy = showingPolicy()
        policy.atBottomChanged(false)
        _ = policy.newestChanged(id: "b", isOwn: false)
        XCTAssertTrue(policy.buttonVisible)
        XCTAssertEqual(policy.newestChanged(id: nil, isOwn: false), .none)
        XCTAssertNil(policy.newestId)
        XCTAssertFalse(policy.buttonVisible)
        XCTAssertTrue(policy.atBottom)
        XCTAssertEqual(policy.newestChanged(id: "a", isOwn: false), .scroll(id: "a", animated: true),
                       "the first text of a new list follows")
    }

    func testTheSameIdTwiceDoesNothing() {
        var policy = showingPolicy()
        XCTAssertEqual(policy.newestChanged(id: "b", isOwn: false), .scroll(id: "b", animated: true))
        XCTAssertEqual(policy.newestChanged(id: "b", isOwn: false), .none)
        XCTAssertEqual(policy.newestChanged(id: "b", isOwn: true), .none)
    }

    func testAwayThenNewTextThenBottomHidesTheButtonWithoutAScroll() {
        var policy = showingPolicy()
        policy.atBottomChanged(false)
        XCTAssertEqual(policy.newestChanged(id: "b", isOwn: false), .none)
        XCTAssertTrue(policy.buttonVisible)
        policy.atBottomChanged(true)
        XCTAssertFalse(policy.buttonVisible)
    }

    func testRepeatedShowingValuesAreIgnored() {
        var policy = showingPolicy()
        XCTAssertEqual(policy.showingChanged(true), .none)
        _ = policy.showingChanged(false)
        _ = policy.newestChanged(id: "b", isOwn: false)
        XCTAssertEqual(policy.showingChanged(false), .none)
        XCTAssertEqual(policy.showingChanged(true), .scroll(id: "b", animated: false))
    }

    // MARK: A scroll in flight (R2)

    func testASecondTextDuringAFollowAnimationFollowsToo() {
        var policy = showingPolicy()
        XCTAssertEqual(policy.newestChanged(id: "b", isOwn: false), .scroll(id: "b", animated: true))
        policy.atBottomChanged(false) // the inserted row pushed the sentinel out
        XCTAssertEqual(policy.newestChanged(id: "c", isOwn: false), .scroll(id: "c", animated: true))
        XCTAssertFalse(policy.buttonVisible)
        XCTAssertTrue(policy.atBottom)
    }

    func testASecondTextDuringTheButtonScrollFollowsToo() {
        var policy = showingPolicy()
        policy.atBottomChanged(false)
        _ = policy.newestChanged(id: "b", isOwn: false)
        XCTAssertEqual(policy.buttonTapped(), .scroll(id: "b", animated: true))
        policy.atBottomChanged(false)
        XCTAssertEqual(policy.newestChanged(id: "c", isOwn: false), .scroll(id: "c", animated: true))
        XCTAssertFalse(policy.buttonVisible)
    }

    func testTheSentinelComingBackEndsTheFollowAndScrollingUpWorksAgain() {
        var policy = showingPolicy()
        _ = policy.newestChanged(id: "b", isOwn: false)
        policy.atBottomChanged(false)
        policy.atBottomChanged(true)
        policy.atBottomChanged(false) // now the user scrolled up
        XCTAssertFalse(policy.atBottom)
        XCTAssertEqual(policy.newestChanged(id: "c", isOwn: false), .none)
        XCTAssertTrue(policy.buttonVisible)
    }

    func testHidingTheListEndsTheFollowSoScrollingUpWorksAfterTheReturn() {
        var policy = showingPolicy()
        _ = policy.newestChanged(id: "b", isOwn: false)
        _ = policy.showingChanged(false)
        _ = policy.showingChanged(true)
        policy.atBottomChanged(false)
        XCTAssertFalse(policy.atBottom)
        XCTAssertEqual(policy.newestChanged(id: "c", isOwn: false), .none)
        XCTAssertTrue(policy.buttonVisible)
    }

    // MARK: Composer focus (m3)

    func testFocusingTheComposerAtTheBottomScrollsAndKeepsFollowingThroughTheKeyboardResize() {
        var policy = showingPolicy()
        XCTAssertEqual(policy.composerFocused(), .scroll(id: "a", animated: true))
        policy.atBottomChanged(false) // the keyboard shrank the list
        XCTAssertTrue(policy.atBottom)
        XCTAssertFalse(policy.buttonVisible)
        XCTAssertEqual(policy.newestChanged(id: "b", isOwn: false), .scroll(id: "b", animated: true))
    }

    func testFocusingTheComposerAwayFromTheBottomOrWithNoTextsOrHiddenDoesNothing() {
        var away = showingPolicy()
        away.atBottomChanged(false)
        XCTAssertEqual(away.composerFocused(), .none)
        var empty = ChatScrollPolicy(showing: true)
        XCTAssertEqual(empty.composerFocused(), .none)
        var hidden = showingPolicy()
        _ = hidden.showingChanged(false)
        XCTAssertEqual(hidden.composerFocused(), .none)
    }

    // MARK: The latch cannot stay set (R2b)

    func testAFollowWhoseSentinelNeverLeftEndsWithFollowSettledAndScrollingUpWorks() {
        var policy = showingPolicy()
        XCTAssertEqual(policy.newestChanged(id: "b", isOwn: false), .scroll(id: "b", animated: true))
        // Short list: the sentinel stayed on screen, so no appear/disappear came.
        policy.followSettled()
        policy.atBottomChanged(false)
        XCTAssertFalse(policy.atBottom)
        XCTAssertEqual(policy.newestChanged(id: "c", isOwn: false), .none)
        XCTAssertTrue(policy.buttonVisible)
    }

    func testAFollowThatStoppedShortIsNotAtTheBottomOnceSettled() {
        var policy = showingPolicy()
        _ = policy.newestChanged(id: "b", isOwn: false)
        policy.atBottomChanged(false) // pushed out by the insertion, never came back
        XCTAssertTrue(policy.atBottom, "still following")
        policy.followSettled()
        XCTAssertFalse(policy.atBottom)
        XCTAssertEqual(policy.newestChanged(id: "c", isOwn: false), .none)
        XCTAssertTrue(policy.buttonVisible)
    }

    func testFollowSettledWithTheSentinelOnScreenStaysAtTheBottom() {
        var policy = showingPolicy()
        _ = policy.newestChanged(id: "b", isOwn: false)
        policy.followSettled()
        XCTAssertTrue(policy.atBottom)
        XCTAssertEqual(policy.newestChanged(id: "c", isOwn: false), .scroll(id: "c", animated: true))
    }
}
