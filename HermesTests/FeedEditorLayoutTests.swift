import XCTest
@testable import Hermes

final class FeedEditorLayoutTests: XCTestCase {
    func testNormalHeightPreservesOriginalCardProportion() {
        let layout = FeedEditorLayout(screenHeight: 874, safeHeight: 780)
        XCTAssertEqual(layout.cardHeight, 874 * 0.52, accuracy: 0.001)
        XCTAssertFalse(layout.compact)
    }

    func testKeyboardKeepsFooterWithinVisibleSafeArea() {
        for height: CGFloat in [240, 300, 360, 420, 500] {
            let layout = FeedEditorLayout(screenHeight: 874, safeHeight: height)
            XCTAssertLessThanOrEqual(8 + layout.blockHeight + FeedEditorLayout.bottomMargin, height + 0.001)
            XCTAssertGreaterThanOrEqual(layout.cardHeight, 0)
        }
    }

    func testKeyboardDismissalRestoresOriginalCardSize() {
        let typing = FeedEditorLayout(screenHeight: 874, safeHeight: 420)
        let dismissed = FeedEditorLayout(screenHeight: 874, safeHeight: 780)
        XCTAssertTrue(typing.compact)
        XCTAssertFalse(dismissed.compact)
        XCTAssertGreaterThan(dismissed.cardHeight, typing.cardHeight)
    }

    func testVerySmallGeometryNeverProducesNegativeCardHeight() {
        let layout = FeedEditorLayout(screenHeight: 874, safeHeight: 0)
        XCTAssertEqual(layout.cardHeight, 0)
    }
}
