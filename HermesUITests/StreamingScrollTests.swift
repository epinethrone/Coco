import XCTest

/// Focused checks for the conversation scroll state that lives outside
/// SwiftUI state: following stays pinned while a reply grows, and the
/// reader's own scroll still takes over.
final class StreamingScrollTests: XCTestCase {

    override func setUpWithError() throws { continueAfterFailure = false }

    @MainActor
    func testFollowingStaysPinnedWhileReplyGrows() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-uiHarness", "YES", "-harnessPage", "conversation",
                               "-harnessScenario", "reader"]
        app.launch()

        let opening = app.staticTexts["Morning notes"]
        XCTAssertTrue(opening.waitForExistence(timeout: 5), "streamed opening should appear")

        app.buttons["Grow reply"].tap()

        let grown = app.staticTexts["End of schedule."]
        XCTAssertTrue(grown.waitForExistence(timeout: 5), "grown reply should appear")
        XCTAssertLessThan(grown.frame.maxY, composerTop(app),
                          "a following reader should stay pinned to the bottom")
        XCTAssertTrue(grown.isHittable, "the end of the grown reply should be usable")
    }

    @MainActor
    func testScrollingUpInterruptsFollowWhileReplyGrows() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-uiHarness", "YES", "-harnessPage", "conversation",
                               "-harnessScenario", "reader"]
        app.launch()

        let opening = app.staticTexts["Morning notes"]
        XCTAssertTrue(opening.waitForExistence(timeout: 5), "streamed opening should appear")

        let list = app.collectionViews.firstMatch
        list.swipeDown(velocity: .slow)
        let jump = app.buttons["Scroll to bottom"]
        XCTAssertTrue(jump.waitForExistence(timeout: 5), "scrolling up should offer a jump")

        let anchors = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Line '"))
            .allElementsBoundByIndex
        let anchor = anchors.first { $0.frame.midY > 200 && $0.frame.midY < 450 }
        guard let label = anchor?.label else {
            XCTFail("No visible reading anchor")
            return
        }
        let y = text(app, label).frame.minY

        app.buttons["Grow reply"].tap()
        // Give the grown row a moment to settle, then check the reader's
        // anchor before moving to the bottom.
        Thread.sleep(forTimeInterval: 1)
        XCTAssertEqual(text(app, label).frame.minY, y, accuracy: 2,
                       "a reader who scrolled up should keep their anchor")
        XCTAssertTrue(jump.exists && jump.isHittable, "the jump back should remain available")

        jump.tap()
        let end = app.staticTexts["End of schedule."]
        XCTAssertTrue(end.waitForExistence(timeout: 5), "grown reply should appear after following")
        XCTAssertLessThan(end.frame.maxY, composerTop(app),
                          "explicit follow should pin the grown reply")
    }

    private func composerTop(_ app: XCUIApplication) -> CGFloat {
        let field = app.textFields.firstMatch.exists ? app.textFields.firstMatch : app.textViews.firstMatch
        return field.exists ? field.frame.minY - 14 : app.windows.firstMatch.frame.height - 160
    }

    private func text(_ app: XCUIApplication, _ label: String) -> XCUIElement {
        app.staticTexts[label]
    }
}