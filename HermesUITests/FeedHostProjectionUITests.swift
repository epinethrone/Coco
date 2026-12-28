import XCTest

final class FeedHostProjectionUITests: XCTestCase {
    private func fixture(_ extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-feedAcceptanceFixture", "-feedHostProjectionFixture",
                               "-feedFixtureRun", UUID().uuidString] + extra
        app.launch()
        return app
    }

    func testHostProjectionRendersContentAndLoadsEarlierEditions() throws {
        let app = fixture()
        XCTAssertTrue(app.staticTexts["Workshop planning session"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Room 4"].firstMatch.exists)
        let earlier = app.buttons["feed.host.loadEarlier"]
        for _ in 0..<18 {
            if earlier.exists && earlier.isHittable { break }
            app.swipeUp()
        }
        XCTAssertTrue(earlier.exists && earlier.isHittable)
        earlier.tap()
        let archived = app.staticTexts["Archived workshop notes"].firstMatch
        for _ in 0..<8 {
            if archived.exists && archived.isHittable { break }
            app.swipeUp()
        }
        XCTAssertTrue(archived.waitForExistence(timeout: 5))
    }

    func testCalendarPreviewUsesNonlocalSourceZone() throws {
        let app = fixture()
        XCTAssertTrue(app.staticTexts["Workshop planning session"].firstMatch.waitForExistence(timeout: 10))
        let zone = app.staticTexts["America/Los_Angeles"].firstMatch
        for _ in 0..<5 {
            if zone.exists && zone.isHittable { break }
            app.swipeUp()
        }
        XCTAssertTrue(zone.exists && zone.isHittable)
    }

    /// Reference pattern: the publisher hero spans the full text
    /// column at 16:9 below the body and is itself the article link —
    /// no source line under it, no small thumbnail in a grey card.
    func testPublisherHeroIsFullColumnWithPlainSourceLine() throws {
        try assertPublisherHero(appearance: "Light")
    }

    func testPublisherHeroIsFullColumnWithPlainSourceLineDark() throws {
        try assertPublisherHero(appearance: "Dark")
    }

    private func assertPublisherHero(appearance: String) throws {
        let app = fixture(["-AppleInterfaceStyle", appearance])
        XCTAssertTrue(app.staticTexts["Workshop planning session"].firstMatch
            .waitForExistence(timeout: 10))
        let hero = app.buttons["feed.post.publisherHero"]
        for _ in 0..<24 {
            if hero.exists && hero.isHittable { break }
            app.swipeUp()
        }
        XCTAssertTrue(hero.waitForExistence(timeout: 5), "hero missing")
        XCTAssertTrue(hero.isHittable, "hero not hittable")
        // Full text column, not a card thumbnail: most of the screen
        // width, 16:9, starting right of the leading artwork column.
        XCTAssertGreaterThan(hero.frame.width, app.frame.width * 0.6)
        XCTAssertEqual(hero.frame.height / hero.frame.width, 9.0 / 16.0,
                       accuracy: 0.03)
        XCTAssertGreaterThan(hero.frame.minX, 40)
        XCTAssertFalse(app.buttons["feed.post.publisherLink"].exists,
                       "source line must not render under a hero")
        // Bring the whole hero above the tab bar
        // for the screenshot, then give the allowlisted fixture image
        // a moment to land so it shows the hero, not its placeholder.
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45))
        start.press(forDuration: 0.1, thenDragTo: end)
        Thread.sleep(forTimeInterval: 3)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "publisher-hero-\(appearance.lowercased())"
        shot.lifetime = .keepAlways
        add(shot)
    }

    /// The info icon slides down with the footer as the stationary
    /// explanation is revealed, and the same tap closes it again.
    func testWhyThisPostSlidesInfoIconAndRevealsExplanation() throws {
        let app = fixture()
        XCTAssertTrue(app.staticTexts["Workshop planning session"].firstMatch
            .waitForExistence(timeout: 10))
        let info = app.buttons["feed.post.info"].firstMatch
        XCTAssertTrue(info.waitForExistence(timeout: 5))
        let closedY = info.frame.minY
        info.tap()
        let heading = app.staticTexts["Why I created this post"].firstMatch
        XCTAssertTrue(heading.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts[
            "This synthetic record is relevant to the workshop fixture."]
            .firstMatch.waitForExistence(timeout: 5))
        // Reference expansion: heading with the post menu (Delete)
        // at its trailing edge, explanation, then the date line —
        // and no extra sources row between explanation and date.
        XCTAssertTrue(app.buttons["feed.post.more"].firstMatch.exists)
        let date = app.staticTexts.matching(NSPredicate(
            format: "label MATCHES %@",
            "^(Monday|Tuesday|Wednesday|Thursday|Friday|Saturday|Sunday) at [0-9]{2}:[0-9]{2}$"))
            .firstMatch
        XCTAssertTrue(date.waitForExistence(timeout: 5), "date line missing")
        XCTAssertFalse(app.buttons["feed.post.sources"].exists)
        Thread.sleep(forTimeInterval: 1)
        XCTAssertGreaterThan(info.frame.minY, closedY + 40,
                             "info icon did not slide down with the footer")
        let open = XCTAttachment(screenshot: app.screenshot())
        open.name = "why-this-post-open"
        open.lifetime = .keepAlways
        add(open)
        // Best-effort mid-animation capture on the way closed.
        info.tap()
        let mid = XCTAttachment(screenshot: app.screenshot())
        mid.name = "why-this-post-mid-animation"
        mid.lifetime = .keepAlways
        add(mid)
    }

    func testHostProjectionAuthorizationRequiredDoesNotDisplayCachedRows() throws {
        let app = fixture(["-feedHostProjectionAuthorizationRequired"])
        XCTAssertTrue(app.staticTexts["Authorization required"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["Workshop planning session"].exists)
    }

    func testHostProjectionReportsOfflineAndCanRetry() throws {
        let app = fixture(["-feedHostProjectionOffline"])
        XCTAssertTrue(app.staticTexts["You're offline"].waitForExistence(timeout: 10))
        // No refresh row and no last-checked line: pulling down at
        // the top is the only refresh affordance.
        XCTAssertFalse(app.buttons["feed.host.refresh"].exists)
        XCTAssertFalse(app.buttons["Check for updates"].exists)
        XCTAssertFalse(app.staticTexts.matching(
            NSPredicate(format: "label BEGINSWITH %@", "Last checked")).firstMatch.exists)
        XCTAssertFalse(app.buttons["feed.personalization"].exists)
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8))
        start.press(forDuration: 0.1, thenDragTo: end)
        XCTAssertTrue(app.staticTexts["You're offline"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["Workshop planning session"].exists)
    }

    func testHostProjectionReportsFailureInsteadOfShowingSampleContent() throws {
        let app = fixture(["-feedHostProjectionFailure"])
        XCTAssertTrue(app.staticTexts["Couldn't load your feed"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["Workshop planning session"].exists)
    }
}

extension FeedHostProjectionUITests {
    /// The stream must stay inside the screen at the largest
    /// non-accessibility Dynamic Type size: title, headline and the
    /// footer info button all within the app frame. (Regression: an
    /// incompressible footer once widened the whole column and
    /// clipped both edges.)
    func testFeedStreamStaysWithinScreenAtLargeType() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-feedAcceptanceFixture", "-feedHostProjectionFixture",
                               "-feedFixtureRun", UUID().uuidString,
                               "-UIPreferredContentSizeCategoryName",
                               "UICTContentSizeCategoryExtraExtraExtraLarge",
                               "-AppleInterfaceStyle", "Dark"]
        app.launch()
        let headline = app.staticTexts["Workshop planning session"].firstMatch
        XCTAssertTrue(headline.waitForExistence(timeout: 10))
        let title = app.staticTexts["Feed"].firstMatch
        XCTAssertTrue(title.exists)
        XCTAssertGreaterThanOrEqual(title.frame.minX, 8,
                                    "Feed title clipped at the leading edge")
        // At rest the heading clears the floating menu button
        // (spec section 03: menu 44x44 at top-left, heading below
        // the header), and the customize pill shows the standing
        // instructions without a duplicated word.
        let menu = app.buttons["Menu"].firstMatch
        XCTAssertTrue(menu.exists)
        XCTAssertGreaterThanOrEqual(title.frame.minY, menu.frame.maxY,
                                    "Feed title overlaps the menu button at rest")
        let pill = app.buttons["feed.instructions"]
        XCTAssertTrue(pill.waitForExistence(timeout: 5))
        let pillText = pill.value as? String ?? ""
        XCTAssertTrue(pillText.contains("Make me a feed about my interests"),
                      "pill does not show the standing instructions: \(pillText)")
        XCTAssertFalse(pillText.contains("about about"),
                       "pill text duplicates a word: \(pillText)")
        XCTAssertGreaterThanOrEqual(headline.frame.minX, 40,
                                    "headline lost its artwork column")
        XCTAssertLessThanOrEqual(headline.frame.maxX, app.frame.width + 1,
                                 "headline clipped at the trailing edge")
        let info = app.buttons["feed.post.info"].firstMatch
        XCTAssertTrue(info.waitForExistence(timeout: 5))
        XCTAssertLessThanOrEqual(info.frame.maxX, app.frame.width + 1,
                                 "info button clipped at the trailing edge")
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "feed-large-type-dark"
        shot.lifetime = .keepAlways
        add(shot)
    }

    /// One Discuss affordance per post: bubble + "Discuss" words in
    /// the footer even when the post carries a contextual action
    /// (the words used to vanish, leaving a bare bubble beside a
    /// separate sparkle action). Like and info stay in the row.
    func testFooterHasSingleDiscussAffordance() throws {
        let app = fixture(["-AppleInterfaceStyle", "Dark"])
        XCTAssertTrue(app.staticTexts["Workshop planning session"].firstMatch
            .waitForExistence(timeout: 10))
        let discuss = app.buttons["feed.post.discuss"].firstMatch
        XCTAssertTrue(discuss.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Discuss"].firstMatch.exists,
                      "Discuss words missing from the footer")
        XCTAssertTrue(app.buttons["feed.post.like"].firstMatch.exists)
        let info = app.buttons["feed.post.info"].firstMatch
        XCTAssertTrue(info.exists)
        XCTAssertLessThan(discuss.frame.minX, info.frame.minX)
        XCTAssertLessThanOrEqual(info.frame.maxX, app.frame.width + 1)
        // Reference footer is heart / Discuss / age / info only: the
        // contextual action ("Help me apply" on the fixture post,
        // "Set a reminder" in production) is not a footer button and
        // does not push the age out.
        XCTAssertTrue(app.staticTexts["now"].firstMatch.exists,
                      "age missing from the footer")
        XCTAssertFalse(app.buttons["feed.post.action"].firstMatch.isHittable,
                       "contextual action rendered in the footer")
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "feed-footer-dark"
        shot.lifetime = .keepAlways
        add(shot)
        // The action remains reachable in the why-this-post
        // disclosure of the post that carries it.
        let applyHeadline = app.staticTexts["Apply for the workshop coordinator role"]
            .firstMatch
        for _ in 0..<18 where !applyHeadline.isHittable { app.swipeUp() }
        XCTAssertTrue(applyHeadline.isHittable)
        XCTAssertFalse(app.buttons["feed.post.action"].firstMatch.isHittable,
                       "contextual action visible before opening the disclosure")
        let infos = app.buttons.matching(identifier: "feed.post.info")
            .allElementsBoundByIndex
            .filter { $0.frame.minY > applyHeadline.frame.minY }
            .sorted { $0.frame.minY < $1.frame.minY }
        let applyInfo = try XCTUnwrap(infos.first)
        applyInfo.tap()
        let action = app.buttons["feed.post.action"].firstMatch
        XCTAssertTrue(action.waitForExistence(timeout: 5))
        Thread.sleep(forTimeInterval: 1)
        // Frame-guided reveal with settle time: counting swipes
        // overshoots (momentum). Steer by the action frame into
        // the band between the floating chrome and the tab bar.
        func inBand(_ frame: CGRect) -> Bool {
            frame.minY > 180 && frame.maxY < app.frame.height - 110
        }
        for _ in 0..<12 where !inBand(action.frame) {
            if action.frame.maxY >= app.frame.height - 110 {
                app.swipeUp(velocity: XCUIGestureVelocity(rawValue: 250))
            } else {
                app.swipeDown(velocity: XCUIGestureVelocity(rawValue: 250))
            }
            Thread.sleep(forTimeInterval: 0.6)
        }
        let shot2 = XCTAttachment(screenshot: app.screenshot())
        shot2.name = "footer-disclosure-action"
        shot2.lifetime = .keepAlways
        add(shot2)
        XCTAssertTrue(inBand(action.frame),
                      "contextual action not reachable in the disclosure frame=\(action.frame)")
        XCTAssertEqual(action.label, "Help me apply")
        XCTAssertGreaterThanOrEqual(action.frame.height, 44)
        // The button keeps the same onAction wiring as the old
        // footer action; the fixture has no conversation to stage
        // a draft into, so existence, label and hit-area height
        // are the assertable contract here. (XCUI reports the
        // button not hittable inside the clipped disclosure frame
        // even when fully visible on screen.)
    }
}
