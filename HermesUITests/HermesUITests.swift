import XCTest
import UIKit

/// Drives the DEBUG-only UI harness (-uiHarness YES) with real taps.
/// The cards on screen are the production RequestCard; only the host is
/// stood in for.
final class HermesUITests: XCTestCase {

    override func setUpWithError() throws { continueAfterFailure = false }

    private func launch(page: String = "cards", dark: Bool = false, scenario: String = "static") -> XCUIApplication {
        XCUIDevice.shared.appearance = dark ? .dark : .light
        let app = XCUIApplication()
        app.launchArguments = ["-uiHarness", "YES", "-harnessPage", page, "-harnessScenario", scenario]
        app.launch()
        add(XCTAttachment(string: app.debugDescription))
        if page == "cards" {
            XCTAssertTrue(app.descendants(matching: .any)["harness.cards"].waitForExistence(timeout: 20))
        } else if page == "activity", scenario == "singleApproval" {
            XCTAssertTrue(app.buttons["profile.header.close"].waitForExistence(timeout: 20),
                          "The native approval profile did not present.")
        }
        return app
    }

    private func card(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any)["harness.card.\(id)"]
    }

    private func hostLog(_ app: XCUIApplication) -> String {
        let log = app.staticTexts["harness.log"]
        if !log.isHittable { app.swipeUp(velocity: .fast); app.swipeUp(velocity: .fast) }
        return log.label
    }

    private func attach(_ name: String, _ element: XCUIElement) {
        let shot = XCTAttachment(screenshot: element.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    // Real RootView/FeedView and isolated FeedDisk, with no configured host.
    private func launchFeed(run: UUID, dark: Bool = false, post: Bool = false) -> XCUIApplication {
        XCUIDevice.shared.appearance = dark ? .dark : .light
        let app = XCUIApplication()
        app.launchArguments = ["-uiHarness", "NO", "-feedAcceptanceFixture", "-feedFixtureRun", run.uuidString]
        if post { app.launchArguments.append("-feedFixturePost") }
        app.launch()
        XCTAssertTrue(app.buttons["feed.options"].waitForExistence(timeout: 15))
        return app
    }

    private func reveal(_ element: XCUIElement, in app: XCUIApplication) {
        for _ in 0..<5 where !element.isHittable { app.swipeUp() }
        XCTAssertTrue(element.isHittable, "Control could not be reached: \(element)")
    }

    @MainActor func testFeedInstructionsKeyboardAndPersistence() {
        for dark in [false, true] {
            let run = UUID()
            let app = launchFeed(run: run, dark: dark)
            // Customize pill under the Feed title opens the sheet.
            let pill = app.buttons["feed.instructions"]
            XCTAssertTrue(pill.waitForExistence(timeout: 10), "Customize pill is missing under the Feed title.")
            XCTAssertTrue((pill.value as? String ?? "").contains("Make me a feed about my interests"),
                          "Pill does not show the standing instructions.")
            XCTAssertGreaterThanOrEqual(pill.frame.height, 44)
            attach(dark ? "feed-customize-pill-dark" : "feed-customize-pill-light", app)
            pill.tap()
            let editor = app.textViews["feedInstructions.text"]
            XCTAssertTrue(editor.waitForExistence(timeout: 10))
            attach(dark ? "feed-instructions-sheet-open-dark" : "feed-instructions-sheet-open-light", app)
            let marker = " Feed acceptance marker."
            editor.tap()
            editor.typeText(marker)
            let keyboard = app.keyboards.firstMatch
            XCTAssertTrue(keyboard.waitForExistence(timeout: 10), "A software keyboard is required for this regression.")
            let cancel = app.buttons["feedInstructions.cancel"]
            let save = app.buttons["feedInstructions.save"]
            XCTAssertTrue(save.isEnabled)
            XCTAssertTrue(cancel.isHittable)
            XCTAssertTrue(save.isHittable)
            XCTAssertLessThanOrEqual(save.frame.maxY, keyboard.frame.minY + 2)
            XCTAssertLessThanOrEqual(cancel.frame.maxY, keyboard.frame.minY + 2)
            attach(dark ? "feed-editor-keyboard-dark" : "feed-editor-keyboard-light", app)

            let hide = app.buttons["feedInstructions.hideKeyboard"]
            XCTAssertTrue(hide.isHittable)
            hide.tap()
            let gone = NSPredicate(format: "exists == false")
            expectation(for: gone, evaluatedWith: keyboard)
            waitForExpectations(timeout: 8)
            let edited = editor.value as? String ?? ""
            XCTAssertTrue(edited.contains(marker.trimmingCharacters(in: .whitespacesAndNewlines)),
                          "Hiding the keyboard discarded the draft.")
            // Save intentionally trims boundary whitespace. Compare the entire
            // normalized draft, not a substring that may begin at offset zero.
            let expected = edited.trimmingCharacters(in: .whitespacesAndNewlines)
            XCTAssertTrue(save.isHittable)
            save.tap()
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: gone, object: editor)], timeout: 8), .completed)
            XCTAssertTrue(app.buttons["feed.options"].waitForExistence(timeout: 8))
            attach(dark ? "feed-after-save-dark" : "feed-after-save-light", app)
            app.terminate()

            let reopened = launchFeed(run: run, dark: dark)
            // Top-right sliders opens the same sheet directly (no menu).
            reopened.buttons["feed.options"].tap()
            let restored = reopened.textViews["feedInstructions.text"]
            XCTAssertTrue(restored.waitForExistence(timeout: 8))
            let savedValue = NSPredicate(format: "value == %@", expected)
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: savedValue, object: restored)], timeout: 8),
                           .completed, "Saved instructions differ from the normalized draft after process restart.")
            restored.tap()
            restored.typeText(" Cancel this edit.")
            let reopenedCancel = reopened.buttons["feedInstructions.cancel"]
            XCTAssertTrue(reopenedCancel.isHittable)
            reopenedCancel.tap()
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: gone, object: restored)], timeout: 8), .completed)
            XCTAssertTrue(reopened.buttons["feed.options"].waitForExistence(timeout: 8))
            attach(dark ? "feed-after-cancel-dark" : "feed-after-cancel-light", reopened)
            reopened.buttons["feed.options"].tap()
            XCTAssertTrue(restored.waitForExistence(timeout: 8))
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: savedValue, object: restored)], timeout: 8),
                           .completed, "Cancel changed the saved instructions.")
            XCTAssertFalse((restored.value as? String ?? "").contains("Cancel this edit."))
            reopened.terminate()
        }
    }

    @MainActor func testFeedEmptyStateAndReversibleFeedback() {
        let empty = launchFeed(run: UUID())
        let emptyNotice = empty.staticTexts["Nothing in your feed yet"]
        reveal(emptyNotice, in: empty)
        XCTAssertFalse(empty.buttons["feed.generate"].exists, "Feed generation must be automatic.")
        XCTAssertFalse(empty.staticTexts["Fixture post"].exists)
        attach("feed-real-empty-state", empty)
        empty.terminate()

        let run = UUID()
        let app = launchFeed(run: run, dark: true, post: true)
        let like = app.buttons["feed.post.like"]
        reveal(like, in: app)
        XCTAssertGreaterThanOrEqual(like.frame.width, 44)
        XCTAssertGreaterThanOrEqual(like.frame.height, 44)
        like.tap()
        XCTAssertEqual(like.value as? String, "Liked")
        let info = app.buttons["feed.post.info"]
        reveal(info, in: app)
        info.tap()
        let more = app.buttons["feed.post.more"]
        reveal(more, in: app)
        attach("feed-post-explanation", app)
        more.tap()
        let hide = app.buttons["Delete"]
        XCTAssertTrue(hide.waitForExistence(timeout: 5))
        hide.tap()
        let undo = app.buttons["feed.undoHide"]
        // The empty state and Undo are near the top after removing the row.
        for _ in 0..<4 where !undo.isHittable { app.swipeDown() }
        XCTAssertTrue(undo.isHittable)
        undo.tap()
        reveal(like, in: app)
        XCTAssertEqual(like.value as? String, "Liked")
        app.terminate()

        let reopened = launchFeed(run: run, dark: true, post: true)
        let restored = reopened.buttons["feed.post.like"]
        reveal(restored, in: reopened)
        XCTAssertEqual(restored.value as? String, "Liked", "Reaction must persist across process restart.")
        reopened.terminate()
    }

    // The Ideas fixture opens the production RootView and uses an isolated
    // on-disk IdeaStore. Its context responses are synthetic and local.
    // No Hermes send, model request, or real account data is involved.
    private func launchIdeas(run: UUID, dark: Bool = false, history: Bool = false) -> XCUIApplication {
        XCUIDevice.shared.appearance = dark ? .dark : .light
        let app = XCUIApplication()
        app.launchArguments = ["-uiHarness", "NO", "-ideasAcceptanceFixture", "-ideasFixtureRun", run.uuidString]
        if history { app.launchArguments.append("-ideasFixtureHistory") }
        app.launch()
        XCTAssertTrue(app.staticTexts["ideas.title"].waitForExistence(timeout: 20))
        XCTAssertFalse(app.buttons["ideas.personalization"].exists, "Ideas must not contain inline personalization controls.")
        return app
    }

    @MainActor func testDynamicIdeasDetailRequirementsAndConfirmation() {
        for garden in [false, true] {
            XCUIDevice.shared.appearance = garden ? .dark : .light
            let app = XCUIApplication()
            app.launchArguments = ["-uiHarness", "NO", "-ideasAcceptanceFixture", "-ideasDynamicFixture",
                                   "-ideasFixtureRun", UUID().uuidString]
            if garden { app.launchArguments += ["-ideasGardenFixture", "-ideasMissingConnectionFixture"] }
            app.launch()
            let row = app.buttons[garden ? "ideas.row.proposal-garden-roster" : "ideas.row.proposal-studio-release"]
            XCTAssertTrue(row.waitForExistence(timeout: 20))
            XCTAssertFalse(app.buttons["ideas.personalization"].exists)
            XCTAssertFalse(app.buttons[garden ? "ideas.row.proposal-studio-release" : "ideas.row.proposal-garden-roster"].exists)
            attach("ideas-dynamic-list-\(garden ? "dark" : "light")", app)
            row.tap()
            let title = app.staticTexts["ideas.detail.title"]
            XCTAssertTrue(title.waitForExistence(timeout: 10))
            XCTAssertEqual(title.label, garden ? "Build next month's garden volunteer roster" : "Prepare the EP release checklist")
            let rationale = app.staticTexts["ideas.detail.rationale"]
            reveal(rationale, in: app)
            XCTAssertTrue(rationale.label.contains(garden ? "volunteer calendar" : "three unfinished mixes"))
            let readiness = app.staticTexts["ideas.detail.readiness"]
            reveal(readiness, in: app)
            XCTAssertEqual(readiness.label, garden ? "Needs a connection" : "Ready to start")
            attach("ideas-dynamic-detail-\(garden ? "dark" : "light")", app)
            let start = app.buttons["ideas.run"]
            XCTAssertEqual(start.isEnabled, !garden)
            if !garden {
                start.tap()
                let confirm = app.buttons["Start idea"]
                XCTAssertTrue(confirm.waitForExistence(timeout: 10))
                app.buttons["Cancel"].tap()
                XCTAssertTrue(title.exists)
            }
            app.terminate()
        }
    }

    private func openIdeasPersonalization(_ app: XCUIApplication) {
        let menu = app.buttons["Menu"]
        XCTAssertTrue(menu.waitForExistence(timeout: 10))
        menu.tap()
        let settings = app.buttons["Settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 10))
        settings.tap()
        let data = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", "Data controls")).firstMatch
        reveal(data, in: app)
        data.tap()
        let personalization = app.buttons["ideas.personalization"]
        reveal(personalization, in: app)
        personalization.tap()
        XCTAssertTrue(app.switches["ideas.consent"].waitForExistence(timeout: 10))
    }

    private func closeIdeasPersonalization(_ app: XCUIApplication) {
        app.buttons["Back"].tap()
        let dataHeading = app.staticTexts["Data controls"]
        XCTAssertTrue(dataHeading.waitForExistence(timeout: 10))
        app.buttons["Back"].tap()
        let close = app.buttons["Close"]
        XCTAssertTrue(close.waitForExistence(timeout: 10))
        close.tap()
        // Settings dismisses onto the open sidebar. Tap the displaced window.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.96, dy: 0.45)).tap()
        XCTAssertTrue(app.staticTexts["ideas.title"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["ideas.personalization"].exists)
    }

    @MainActor func testLibraryBrowsePreviewAndMediaGallery() {
        for dark in [false, true] {
            XCUIDevice.shared.appearance = dark ? .dark : .light
            let app = XCUIApplication()
            app.launchArguments = ["-uiHarness", "NO", "-libraryAcceptanceFixture"]
            app.launch()
            let search = app.textFields["library.search"]
            XCTAssertTrue(app.staticTexts["Notes.txt"].waitForExistence(timeout: 20))
            XCTAssertFalse(search.exists)
            app.buttons["tab.moreOptions"].tap()
            app.buttons["Search files"].tap()
            XCTAssertTrue(search.waitForExistence(timeout: 10))
            XCTAssertTrue(app.staticTexts["Notes.txt"].waitForExistence(timeout: 10))
            XCTAssertTrue(app.staticTexts["Poster.png"].exists)
            attach("library-files-\(dark)", app)
            app.staticTexts["Notes.txt"].tap()
            XCTAssertTrue(app.staticTexts["Synthetic library notes."].waitForExistence(timeout: 10))
            XCTAssertTrue(app.buttons["library.share.original"].exists)
            attach("library-preview-\(dark)", app)
            app.buttons["Done"].tap()
            let media = app.buttons["library.segment.media"]
            XCTAssertTrue(media.waitForExistence(timeout: 10))
            media.tap()
            let image = app.buttons["library.media.image.Poster.png"]
            XCTAssertTrue(image.waitForExistence(timeout: 15))
            assertIdeasState(NSPredicate(format: "value == %@", "Preview loaded"), element: image, in: app,
                             message: "The gallery must discover and render the image automatically.")
            XCTAssertFalse(app.buttons["library.media.thumbnails"].exists)
            XCTAssertFalse(app.buttons["Find recent media"].exists)
            attach("library-media-\(dark)", app)
            let files = app.buttons["library.segment.files"]
            files.tap()
            XCTAssertTrue(search.waitForExistence(timeout: 10))
            media.tap()
            XCTAssertTrue(image.waitForExistence(timeout: 15))
            assertIdeasState(NSPredicate(format: "value == %@", "Preview loaded"), element: image, in: app,
                             message: "Returning to Media must reload previews automatically.")
            app.terminate()
        }
    }

    private func assertIdeasState(_ predicate: NSPredicate, element: XCUIElement,
                                  in app: XCUIApplication, message: String,
                                  file: StaticString = #filePath, line: UInt = #line) {
        let result = XCTWaiter.wait(for: [
            XCTNSPredicateExpectation(predicate: predicate, object: element)
        ], timeout: 10)
        if result != .completed {
            attach("ideas-failure-screen", app)
            let hierarchy = XCTAttachment(string: app.debugDescription)
            hierarchy.name = "ideas-failure-hierarchy"
            hierarchy.lifetime = .keepAlways
            add(hierarchy)
            print("IDEAS FAILURE HIERARCHY:\n\(app.debugDescription)")
        }
        XCTAssertEqual(result, .completed, message, file: file, line: line)
    }

    private func ideaGone(_ element: XCUIElement) {
        XCTAssertEqual(XCTWaiter.wait(for: [
            XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: element)
        ], timeout: 10), .completed, "Expected the Ideas element to be removed: \(element)")
    }

    @MainActor func testIdeasDetailAndFeedbackPersistence() {
        for dark in [false, true] {
            let mode = dark ? "dark" : "light"
            let run = UUID()
            let app = launchIdeas(run: run, dark: dark)
            let row = app.buttons["ideas.row.plan-week-v1"]
            reveal(row, in: app)
            XCTAssertGreaterThanOrEqual(row.frame.height, 44)
            attach("ideas-list-\(mode)", app)

            row.tap()
            let title = app.staticTexts["ideas.detail.title"]
            let close = app.buttons["ideas.detail.close"]
            let start = app.buttons["ideas.run"]
            assertIdeasState(NSPredicate(format: "exists == true"), element: title, in: app,
                             message: "Tapping a visible idea must present its actual detail.")
            XCTAssertEqual(title.label, "Make a realistic plan for the week")
            XCTAssertTrue(start.isHittable)
            XCTAssertGreaterThanOrEqual(start.frame.height, 44)
            XCTAssertGreaterThanOrEqual(close.frame.height, 44)
            XCTAssertGreaterThanOrEqual(close.frame.width, 44)
            attach("ideas-detail-\(mode)", app)
            close.tap()
            ideaGone(title)
            reveal(row, in: app)

            for hideAgain in [false, true] {
                row.tap()
                XCTAssertTrue(title.waitForExistence(timeout: 10))
                let more = app.buttons["ideas.detail.more"]
                XCTAssertTrue(more.isHittable)
                more.tap()
                let hide = app.buttons["Dismiss idea"]
                XCTAssertTrue(hide.waitForExistence(timeout: 5))
                hide.tap()
                ideaGone(title)
                ideaGone(row)
                let undo = app.buttons["ideas.undo"]
                XCTAssertTrue(undo.waitForExistence(timeout: 10))
                if !hideAgain {
                    for _ in 0..<4 where !undo.isHittable { app.swipeDown() }
                    XCTAssertTrue(undo.isHittable)
                    undo.tap()
                    XCTAssertTrue(row.waitForExistence(timeout: 10))
                    reveal(row, in: app)
                }
            }
            app.terminate()

            let reopened = launchIdeas(run: run, dark: dark)
            XCTAssertFalse(reopened.buttons["ideas.row.plan-week-v1"].exists,
                           "A dismissed idea returned after process restart.")
            let hidden = reopened.buttons["ideas.hidden.toggle"]
            reveal(hidden, in: reopened)
            hidden.tap()
            let restore = reopened.buttons["ideas.restore.plan-week-v1"]
            reveal(restore, in: reopened)
            restore.tap()
            for _ in 0..<5 where !reopened.buttons["ideas.row.plan-week-v1"].isHittable { reopened.swipeDown() }
            XCTAssertTrue(reopened.buttons["ideas.row.plan-week-v1"].isHittable)
            reopened.terminate()
        }
    }

    @MainActor func testIdeasConsentAndSourceExplanation() {
        let run = UUID()
        let app = launchIdeas(run: run, dark: true)
        let candidate = app.buttons["ideas.row.context-creative-v1"]
        assertIdeasState(NSPredicate(format: "exists == true"), element: candidate, in: app,
                         message: "Personalization must analyze and suggest automatically, without opening settings.")
        openIdeasPersonalization(app)
        let consent = app.switches["ideas.consent"]
        XCTAssertTrue(consent.waitForExistence(timeout: 10))
        XCTAssertEqual(consent.value as? String, "1")
        let find = app.buttons["ideas.findConversations"]
        XCTAssertTrue(find.exists)
        let source = app.buttons["ideas.source.creative-fixture"]
        XCTAssertTrue(source.waitForExistence(timeout: 15))
        reveal(source, in: app)
        assertIdeasState(NSPredicate(format: "value == %@", "Selected"), element: source, in: app,
                         message: "Recent eligible conversations must be selected by default.")
        let refresh = app.buttons["ideas.refresh"]
        reveal(refresh, in: app)
        assertIdeasState(NSPredicate(format: "enabled == true"), element: refresh, in: app,
                         message: "A saved selection must enable Refresh ideas.")
        // Avoid tapping through the floating navigation controls when a
        // scrollable button is only partially visible near the bottom.
        for _ in 0..<4 where refresh.frame.midY > app.frame.maxY - 140 { app.swipeUp() }
        XCTAssertTrue(refresh.isHittable)
        refresh.tap()
        let analyzed = app.staticTexts["ideas.analysis.complete"]
        assertIdeasState(NSPredicate(format: "exists == true"), element: analyzed, in: app,
                         message: "Refresh must complete the real source analysis.")
        closeIdeasPersonalization(app)
        assertIdeasState(NSPredicate(format: "exists == true"), element: candidate, in: app,
                         message: "Two verified creative messages must produce the creative suggestion after returning from Settings.")
        // The For you section is at the top of Ideas.
        for _ in 0..<8 where !candidate.isHittable { app.swipeDown() }
        XCTAssertTrue(candidate.isHittable, "The personalized suggestion must be reachable above personalization.")
        candidate.tap()
        let title = app.staticTexts["ideas.detail.title"]
        assertIdeasState(NSPredicate(format: "exists == true"), element: title, in: app,
                         message: "The personalized idea must present its actual detail.")
        XCTAssertEqual(title.label, "Develop a creative concept")
        let why = app.staticTexts["ideas.detail.rationale"]
        reveal(why, in: app)
        XCTAssertTrue(why.label.contains("2 recent messages"))
        XCTAssertTrue(app.descendants(matching: .any)["ideas.detail.source.0"].exists)
        attach("ideas-personalized-detail", app)
        // The real source verification runs, but offline fixture admission
        // is deliberately refused. No success may be fabricated.
        app.buttons["ideas.run"].tap()
        let error = app.staticTexts["ideas.detail.error"]
        XCTAssertTrue(error.waitForExistence(timeout: 15))
        XCTAssertTrue(title.exists)
        let close = app.buttons["ideas.detail.close"]
        for _ in 0..<4 where !close.isHittable { app.swipeDown() }
        XCTAssertTrue(close.isHittable)
        close.tap()
        ideaGone(title)
        app.terminate()

        let reopened = launchIdeas(run: run, dark: true)
        openIdeasPersonalization(reopened)
        let restored = reopened.switches["ideas.consent"]
        XCTAssertTrue(restored.waitForExistence(timeout: 10))
        XCTAssertEqual(restored.value as? String, "1")
        XCTAssertTrue(reopened.staticTexts["1 selected"].waitForExistence(timeout: 15))
        restored.tap()
        XCTAssertFalse(reopened.buttons["ideas.refresh"].exists)
        closeIdeasPersonalization(reopened)
        XCTAssertFalse(reopened.buttons["ideas.row.context-creative-v1"].exists)
        reopened.terminate()

        let revoked = launchIdeas(run: run, dark: true)
        openIdeasPersonalization(revoked)
        XCTAssertEqual(revoked.switches["ideas.consent"].value as? String, "0")
        XCTAssertFalse(revoked.buttons["ideas.findConversations"].exists)
        closeIdeasPersonalization(revoked)
        XCTAssertFalse(revoked.buttons["ideas.row.context-creative-v1"].exists)
        revoked.terminate()
    }

    // Real Goals view with a unique, restartable local store and no host I/O.
    @MainActor func testGoalsCreateCancelCompleteAndReopen() {
        for dark in [false, true] {
            let run = UUID()
            XCUIDevice.shared.appearance = dark ? .dark : .light
            func launch() -> XCUIApplication {
                let app = XCUIApplication()
                app.launchArguments = ["-uiHarness", "NO", "-goalsAcceptanceFixture", "-goalsFixtureRun", run.uuidString]
                app.launch()
                XCTAssertTrue(app.buttons["goals.create"].waitForExistence(timeout: 20))
                return app
            }
            func rows(_ app: XCUIApplication) -> XCUIElementQuery {
                app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "goals.row."))
            }
            let app = launch()
            XCTAssertEqual(rows(app).count, 0)
            let create = app.buttons["goals.create"]
            reveal(create, in: app)
            create.tap()
            let title = app.textFields["goals.title"]
            XCTAssertTrue(title.waitForExistence(timeout: 10))
            let close = app.buttons["Close"]
            close.tap()
            XCTAssertTrue(create.waitForExistence(timeout: 10))
            XCTAssertEqual(rows(app).count, 0)
            reveal(create, in: app)
            create.tap()
            XCTAssertTrue(title.waitForExistence(timeout: 10))
            let plan = app.descendants(matching: .any).matching(identifier: "goals.plan").firstMatch
            let save = app.buttons["goals.save"]
            XCTAssertFalse(save.isEnabled)
            title.tap()
            title.typeText("Practice piano")
            let next = app.buttons["goals.keyboardNext"]
            if next.waitForExistence(timeout: 3), next.isHittable {
                next.tap()
            } else {
                // The system keyboard may be hidden when a hardware keyboard
                // is connected. Exercise the title's native Next action.
                title.typeText("\n")
            }
            XCTAssertTrue(plan.waitForExistence(timeout: 10))
            let visible = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hittable == true"), object: plan)
            XCTAssertEqual(XCTWaiter.wait(for: [visible], timeout: 10), .completed,
                           "Next must expose the plan field above the keyboard.")
            plan.tap()
            plan.typeText("Learn one piece")
            XCTAssertEqual(plan.value as? String, "Learn one piece")
            let keyboardDone = app.buttons["goals.keyboardDone"]
            if keyboardDone.waitForExistence(timeout: 3), keyboardDone.isHittable { keyboardDone.tap() }
            reveal(save, in: app)
            XCTAssertTrue(save.isEnabled)
            save.tap()
            let row = rows(app).firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 10))
            reveal(row, in: app)
            let rowID = row.identifier
            let goalID = String(rowID.dropFirst("goals.row.".count))
            XCTAssertFalse(goalID.isEmpty)
            attach("goals-saved-\(dark ? "dark" : "light")", app)
            app.terminate()

            let reopened = launch()
            let persisted = reopened.buttons[rowID]
            reveal(persisted, in: reopened)
            let complete = reopened.buttons["goals.complete." + goalID]
            XCTAssertEqual(complete.label, "Complete Practice piano")
            complete.tap()
            let history = reopened.buttons["goals.history"]
            reveal(history, in: reopened)
            XCTAssertTrue(complete.waitForExistence(timeout: 10))
            XCTAssertEqual(complete.label, "Reopen Practice piano")
            reopened.terminate()

            let completed = launch()
            let showHistory = completed.buttons["goals.history"]
            reveal(showHistory, in: completed)
            showHistory.tap()
            let reopen = completed.buttons["goals.complete." + goalID]
            reveal(reopen, in: completed)
            XCTAssertEqual(reopen.label, "Reopen Practice piano")
            reopen.tap()
            let active = completed.buttons["goals.complete." + goalID]
            reveal(active, in: completed)
            XCTAssertEqual(active.label, "Complete Practice piano")
            completed.terminate()
        }
    }

    @MainActor func testIdeasExecutionHistoryAndRepeatProtection() {
        let run = UUID()
        let app = launchIdeas(run: run, history: true)
        XCTAssertFalse(app.buttons["ideas.row.plan-week-v1"].exists)
        XCTAssertFalse(app.buttons["ideas.row.sort-notes-v1"].exists)
        let history = app.buttons["ideas.history.toggle"]
        reveal(history, in: app)
        history.tap()
        let pending = app.staticTexts["Submission or outcome unconfirmed"]
        let finished = app.staticTexts["Chat turn completed"]
        reveal(pending, in: app)
        reveal(finished, in: app)
        let repeats = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "ideas.execution.repeat."))
        XCTAssertEqual(repeats.count, 1, "Unconfirmed work must not have a repeat action.")
        let repeatButton = repeats.firstMatch
        reveal(repeatButton, in: app)
        attach("ideas-execution-history", app)
        repeatButton.tap()
        ideaGone(repeatButton)
        app.terminate()

        let reopened = launchIdeas(run: run)
        XCTAssertTrue(reopened.buttons["ideas.row.plan-week-v1"].waitForExistence(timeout: 10))
        XCTAssertFalse(reopened.buttons["ideas.row.sort-notes-v1"].exists)
        let restoredHistory = reopened.buttons["ideas.history.toggle"]
        reveal(restoredHistory, in: reopened)
        restoredHistory.tap()
        let restoredPending = reopened.staticTexts["Submission or outcome unconfirmed"]
        reveal(restoredPending, in: reopened)
        XCTAssertEqual(reopened.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "ideas.execution.repeat.")).count, 0)
        reopened.terminate()
    }

    @MainActor func testPendingCardOffersEveryChoice() {
        let app = launch()
        let pending = card(app, "req-pending")
        XCTAssertTrue(pending.waitForExistence(timeout: 10))
        for label in ["Allow", "Allow for session", "Always allow", "Deny"] {
            XCTAssertTrue(pending.buttons[label].exists, "missing \(label)")
        }
        add(XCTAttachment(string: app.debugDescription))
    }

    @MainActor func testAllowSubmitsOnceAndDenySubmitsDeny() {
        let app = launch()
        let one = card(app, "req-multi-1"), three = card(app, "req-multi-3")
        one.buttons["Deny"].tap()
        three.buttons["Allow"].tap()
        let log = hostLog(app)
        XCTAssertTrue(log.contains("req-multi-1 choice=deny"), log)
        XCTAssertTrue(log.contains("req-multi-3 choice=once"), log)
        XCTAssertFalse(log.contains("req-multi-3 choice=deny"), log)
        // The untouched card is still open.
        XCTAssertTrue(card(app, "req-multi-2").buttons["Allow"].exists)
        XCTAssertFalse(one.buttons["Deny"].exists)
        XCTAssertFalse(three.buttons["Allow"].exists)
    }

    @MainActor func testHostWithdrawalSettlesOnlyThatCard() {
        let app = launch()
        app.buttons["Host cancels simultaneous 2"].tap()
        XCTAssertFalse(card(app, "req-multi-2").buttons["Allow"].exists)
        XCTAssertTrue(card(app, "req-multi-1").buttons["Allow"].exists)
        XCTAssertTrue(card(app, "req-multi-3").buttons["Allow"].exists)
    }

    @MainActor func testFailedSendKeepsTheCardOpenAndRetryWorks() {
        let app = launch()
        let failed = card(app, "req-fail")
        XCTAssertTrue(failed.buttons["Allow"].exists, "a refused answer must leave the card answerable")
        app.switches["Host refuses the failing card"].tap()
        failed.buttons["Allow"].tap()
        XCTAssertFalse(failed.buttons["Allow"].exists)
    }

    @MainActor func testInFlightAnswerShowsBusyStateThenSettles() {
        let app = launch()
        let held = card(app, "req-await")
        XCTAssertTrue(held.staticTexts["Sending your answer…"].waitForExistence(timeout: 5),
                      "a card whose answer is in flight must say it is sending")
        for label in ["Allow", "Deny"] where held.buttons[label].exists {
            XCTAssertFalse(held.buttons[label].isEnabled, "\(label) must not be tappable while sending")
        }
        app.buttons["Release the held reply"].tap()
        XCTAssertFalse(held.staticTexts["Sending your answer…"].waitForExistence(timeout: 3))
        XCTAssertFalse(held.buttons["Allow"].exists)
    }

    /// The same busy state on the Activity surface: a pending request opened
    /// from the list offers no live buttons while its answer is in flight.
    @MainActor func testActivityRequestShowsBusyState() {
        for dark in [false, true] {
            let app = launch(page: "activity", dark: dark)
            app.buttons["Permissions"].tap()
            let row = app.buttons.matching(NSPredicate(format: "label CONTAINS 'push your changes' AND label CONTAINS 'Waiting'")).firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 15), "the awaiting request is listed")
            for _ in 0..<6 where !row.isHittable { app.swipeUp() }
            row.tap()
            sleep(2)
            let early = XCTAttachment(screenshot: app.screenshot())
            early.name = "after-tap"; early.lifetime = .keepAlways; add(early)
            XCTAssertTrue(app.staticTexts["Sending your answer…"].waitForExistence(timeout: 5))
            for label in ["Allow", "Deny"] where app.buttons[label].exists {
                XCTAssertFalse(app.buttons[label].isEnabled, "\(label) must not be tappable while sending")
            }
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = "\(dark ? "dark" : "light")-activity-request-busy"
            shot.lifetime = .keepAlways
            add(shot)
            app.terminate()
        }
    }

    /// An actual pending approval owns the conditional section; persistent
    /// permission management is reached through Settings instead.
    @MainActor func testPermissionSpaceNavigationAndScreenshots() {
        for dark in [false, true] {
            let mode = dark ? "dark" : "light"
            let app = launch(page: "activity", dark: dark, scenario: "singleApproval")
            app.buttons["Permissions"].tap()
            let active = app.staticTexts["Active approvals"]
            XCTAssertTrue(active.waitForExistence(timeout: 10))
            XCTAssertFalse(app.staticTexts["Host command grants"].exists)
            XCTAssertFalse(app.buttons["permission-space-active"].exists)
            attach(mode + "-active-approval", app)

            let pending = app.buttons.matching(NSPredicate(format: "label CONTAINS 'list your documents' AND label CONTAINS 'Waiting'")).firstMatch
            XCTAssertTrue(pending.waitForExistence(timeout: 10))
            pending.tap()
            let deny = app.buttons["profile.permission.choice.deny"]
            XCTAssertTrue(deny.waitForExistence(timeout: 10))
            XCTAssertEqual(deny.label, "Deny")
            XCTAssertTrue(deny.isHittable)
            deny.tap()
            XCTAssertTrue(app.staticTexts["Approvals history"].waitForExistence(timeout: 10))
            XCTAssertFalse(active.exists, "resolved approvals must leave the active section")
            attach(mode + "-approval-history", app)
            app.terminate()

            let settings = launch(page: "settings", dark: dark, scenario: "permissionSettings")
            settings.buttons["Permissions"].tap()
            XCTAssertTrue(settings.staticTexts["Approvals"].waitForExistence(timeout: 10))
            XCTAssertTrue(settings.staticTexts["Rules"].exists)
            XCTAssertFalse(settings.staticTexts["Approvals history"].exists)
            attach(mode + "-permission-settings", settings)
            settings.buttons["permission-settings-back"].tap()
            XCTAssertTrue(settings.buttons["Permissions"].waitForExistence(timeout: 10))
            settings.terminate()
        }
    }

    /// Screenshot-grounded Settings layout; missing host policy scopes
    /// must never look like an authoritative selection or empty inventory.
    @MainActor func testPermissionsSettingsReferenceLayout() throws {
        let offline = launch(page: "settings")
        offline.buttons["Permissions"].tap()
        XCTAssertTrue(offline.buttons["permission-settings-back"].waitForExistence(timeout: 10))
        for mode in ["manual", "smart", "off"] {
            XCTAssertFalse(offline.buttons["permission-mode-" + mode].exists,
                           "Without a host, no approval mode may be shown: " + mode)
        }
        XCTAssertFalse(offline.staticTexts["Rules"].exists, "Unread rules must not look like an empty list")
        offline.terminate()

        for dark in [false, true] {
            let app = launch(page: "settings", dark: dark, scenario: "permissionSettings")
            app.buttons["Permissions"].tap()
            let back = app.buttons["permission-settings-back"]
            XCTAssertTrue(back.waitForExistence(timeout: 10))
            XCTAssertEqual(back.frame.width, 44, accuracy: 3)
            XCTAssertEqual(back.frame.height, 44, accuracy: 3)
            XCTAssertEqual(back.frame.minX, app.frame.minX + 16, accuracy: 3)

            func heading(_ title: String) -> XCUIElement {
                app.staticTexts.matching(NSPredicate(format: "label == %@", title)).firstMatch
            }
            let approvals = heading("Approvals")
            let unattended = heading("When you're not there to ask")
            let rules = heading("Rules")
            XCTAssertTrue(approvals.waitForExistence(timeout: 5))
            XCTAssertTrue(unattended.exists)
            XCTAssertTrue(rules.exists)
            XCTAssertEqual(approvals.frame.minX, app.frame.minX + 28, accuracy: 4)
            XCTAssertEqual(unattended.frame.minX, approvals.frame.minX, accuracy: 3)
            XCTAssertEqual(rules.frame.minX, approvals.frame.minX, accuracy: 3)
            XCTAssertGreaterThan(unattended.frame.minY, approvals.frame.maxY)
            XCTAssertGreaterThan(rules.frame.minY, unattended.frame.maxY)
            for mode in ["manual", "smart", "off"] {
                XCTAssertEqual(app.buttons["permission-mode-" + mode].isSelected, mode == "smart",
                               "Only the host's mode may look chosen: " + mode)
            }
            for title in ["Ask for some actions", "Always ask", "Connectors",
                          "Websites", "Spaces", "Direct network protocols"] {
                XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch.exists,
                               "Unsupported scope must not be an actionable control: " + title)
            }

            XCTAssertTrue(app.switches.matching(NSPredicate(format: "label BEGINSWITH %@", "Scheduled tasks")).firstMatch.exists)

            // Sample the open canvas and solid group interior, clear of text
            // and rounded corners. Reference values are from the dark screenshot.
            if dark {
                let frame = app.frame
                let y = approvals.frame.maxY + 45
                let image = app.screenshot().image
                let page = try SidebarPixelSample.medianRGB(in: image,
                    rect: CGRect(x: frame.minX + 4, y: y, width: 5, height: 6), screen: frame)
                let group = try SidebarPixelSample.medianRGB(in: image,
                    rect: CGRect(x: frame.minX + 24, y: y, width: 5, height: 6), screen: frame)
                XCTAssertLessThanOrEqual(SidebarFooterColorRule.delta(page, SidebarRGB(r: 26, g: 26, b: 26)), 5)
                XCTAssertLessThanOrEqual(SidebarFooterColorRule.delta(group, SidebarRGB(r: 50, g: 50, b: 50)), 5)
            }
            attach("permission-settings-reference-\(dark)", app)

            for title in ["Always allowed", "Blocked commands", "Blocked websites"] {
                let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
                for _ in 0..<6 where !row.isHittable { app.swipeUp() }
                XCTAssertTrue(row.isHittable, "The host's rules remain reachable: " + title)
            }
            attach("permission-settings-host-\(dark)", app)
            XCTAssertTrue(back.isHittable)
            back.tap()
            XCTAssertTrue(app.buttons["Permissions"].waitForExistence(timeout: 5))
            app.terminate()
        }
    }

    @MainActor func testApprovalSurfacesStaySynchronized() {
        for fromChat in [true, false] {
            let app = launch(page: fromChat ? "cards" : "activity", scenario: "singleApproval")
            let chatCard = card(app, "req-approved")
            if fromChat {
                XCTAssertTrue(chatCard.waitForExistence(timeout: 10))
                chatCard.buttons["Allow"].tap()
                XCTAssertTrue(chatCard.staticTexts["Allowed once"].waitForExistence(timeout: 10))
                app.buttons["harness.openApprovalProfile"].tap()
                XCTAssertTrue(app.buttons["profile.header.close"].waitForExistence(timeout: 10))
                app.buttons["profile.tab.permissions"].tap()
                XCTAssertTrue(app.staticTexts["Approvals history"].waitForExistence(timeout: 10))
                XCTAssertFalse(app.staticTexts["Active approvals"].exists)
                let allowed = app.buttons.matching(NSPredicate(format: "label CONTAINS 'list your documents' AND label CONTAINS 'Allowed once'")).firstMatch
                XCTAssertTrue(allowed.waitForExistence(timeout: 10), "Permission history did not record the allowance.")
            } else {
                app.buttons["profile.tab.permissions"].tap()
                XCTAssertTrue(app.staticTexts["Active approvals"].waitForExistence(timeout: 10))
                let pending = app.buttons.matching(NSPredicate(format: "label CONTAINS 'list your documents' AND label CONTAINS 'Waiting'")).firstMatch
                XCTAssertTrue(pending.waitForExistence(timeout: 10))
                pending.tap()
                let close = app.buttons["profile.detail.close"]
                XCTAssertTrue(close.waitForExistence(timeout: 10))
                let deny = app.buttons["profile.permission.choice.deny"]
                XCTAssertTrue(deny.waitForExistence(timeout: 10))
                XCTAssertEqual(deny.label, "Deny")
                XCTAssertTrue(deny.isHittable)
                deny.tap()
                let dismissed = NSPredicate(format: "exists == false")
                XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: dismissed, object: close)], timeout: 10),
                               .completed, "Approval detail did not close after settlement.")
                XCTAssertTrue(app.staticTexts["Approvals history"].waitForExistence(timeout: 10))
                XCTAssertFalse(app.staticTexts["Active approvals"].exists)
                let history = app.buttons.matching(NSPredicate(format: "label CONTAINS 'list your documents' AND label CONTAINS 'Denied'")).firstMatch
                XCTAssertTrue(history.waitForExistence(timeout: 10), "Permission history did not record the denial.")
                // Exercise the real Profile close control, rather than a
                // debug-only segmented picker outside the profile.
                let profileClose = app.buttons["profile.header.close"]
                XCTAssertTrue(profileClose.waitForExistence(timeout: 10))
                XCTAssertTrue(profileClose.isHittable)
                profileClose.tap()
                XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: dismissed, object: profileClose)], timeout: 10),
                               .completed, "The native profile cover did not dismiss.")
                XCTAssertTrue(app.descendants(matching: .any)["harness.cards"].waitForExistence(timeout: 10),
                              "Closing the profile did not return to the chat cards.")
                XCTAssertTrue(chatCard.waitForExistence(timeout: 10), "The original approval card disappeared.")
                add(XCTAttachment(string: app.debugDescription))
                XCTAssertTrue(chatCard.staticTexts["Denied"].waitForExistence(timeout: 10))
                XCTAssertFalse(chatCard.buttons["Allow"].exists)
                let log = hostLog(app)
                XCTAssertEqual(log.components(separatedBy: "req-approved choice=deny").count - 1, 1,
                               "Exactly one denial must reach the host.")
            }
            app.terminate()
        }
    }

    /// Step states inside an activity: done, failed and unconfirmed are told apart.
    @MainActor func testStepStatesAreDistinct() {
        for dark in [false, true] {
            let app = launch(page: "activity", dark: dark)
            let row = app.staticTexts["Checked the build"]
            XCTAssertTrue(row.waitForExistence(timeout: 15))
            for _ in 0..<6 where !row.isHittable { app.swipeUp() }
            row.tap()
            XCTAssertTrue(app.staticTexts["Ran the tests"].waitForExistence(timeout: 5))
            XCTAssertTrue(app.staticTexts["Wrote the report"].exists)
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = "\(dark ? "dark" : "light")-steps"
            shot.lifetime = .keepAlways
            add(shot)
            app.terminate()
        }
    }

    /// The sub-agent card: every state is named, and the header folds the rows.
    @MainActor func testDelegationCardShowsEveryState() {
        for dark in [false, true] {
            let app = launch(page: "delegation", dark: dark)
            let header = app.buttons["delegation.header"]
            XCTAssertTrue(header.waitForExistence(timeout: 15))
            XCTAssertTrue(header.label.contains("2 subagents working"), header.label)
            for goal in ["Read the changelog", "Run the unit tests", "Check the lockfile", "Fetch the release notes", "Summarise the diff", "Draft the reply"] {
                XCTAssertTrue(app.staticTexts[goal].exists, goal)
            }
            let failed = app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Run the unit tests' AND value CONTAINS 'Failed'"))
            XCTAssertGreaterThan(failed.count, 0)
            XCTAssertGreaterThan(app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Check the lockfile' AND value CONTAINS 'Timed out'")).count, 0)
            XCTAssertGreaterThan(app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Draft the reply' AND value CONTAINS 'Interrupted'")).count, 0)
            XCTAssertGreaterThan(app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Fetch the release notes' AND value CONTAINS 'web_extract'")).count, 0)
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = "\(dark ? "dark" : "light")-delegation"
            shot.lifetime = .keepAlways
            add(shot)
            header.tap()
            XCTAssertFalse(app.staticTexts["Read the changelog"].waitForExistence(timeout: 2))
            header.tap()
            XCTAssertTrue(app.staticTexts["Read the changelog"].waitForExistence(timeout: 5))
            app.terminate()
        }
    }

    /// Brings a card to the upper part of the screen, clear of the
    /// harness bar, so a full-screen capture shows it whole.
    private func scrollIntoView(_ app: XCUIApplication, _ element: XCUIElement) {
        let window = app.windows.firstMatch.frame
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2))
        for _ in 0..<8 where element.frame.minY > window.height * 0.25 {
            start.press(forDuration: 0.05, thenDragTo: end)
        }
        sleep(1)
    }

    @MainActor func testCaptureAllStatesLightAndDark() {
        let ids = ["req-pending", "req-await", "req-fail", "req-approved", "req-denied",
                   "req-withdrawn", "req-expired", "req-multi-1", "req-multi-2", "req-multi-3"]
        for dark in [false, true] {
            let tag = dark ? "dark" : "light"
            var app = launch(dark: dark)
            for id in ids {
                let element = card(app, id)
                XCTAssertTrue(element.exists, id)
                scrollIntoView(app, element)
                let shot = XCTAttachment(screenshot: app.screenshot())
                shot.name = "\(tag)-\(id)"
                shot.lifetime = .keepAlways
                add(shot)
            }
            app.terminate()
            app = launch(page: "activity", dark: dark)
            sleep(3)
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = "\(tag)-activity"
            shot.lifetime = .keepAlways
            add(shot)
            app.terminate()
        }
    }

    // MARK: - B7 targeted regression tests (checkpoint 4, reply 12)
    //
    // These exercise the ACTUAL ProfileView presentation bindings with
    // real taps: the standalone Activity sheet (activityItem) versus the
    // fractional profile detail sheet (detail). They are UI tests, kept
    // separate from the deterministic HermesTests state-level suite.

    /// The sheet's circular close: the only "Close" button inside the
    /// sheet's navigation bar (the profile header's own close sits
    /// underneath the sheet and is not hittable while it is up).
    private func sheetCloseButton(_ app: XCUIApplication) -> XCUIElement {
        // firstMatch: during sheet transitions the query can briefly see
        // two navigation bars; the hittable close is the first match.
        app.navigationBars.buttons.matching(NSPredicate(format: "label == 'Close'")).firstMatch
    }

    /// The profile's own tab button for a title. The harness's bottom
    /// page picker also carries an "Activity" button, so a bare
    /// app.buttons["Activity"] query is ambiguous; the profile tab bar
    /// sits above it in the hierarchy and is the first match.
    private func profileTabButton(_ app: XCUIApplication, _ title: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label == %@", title)).element(boundBy: 0)
    }

    private func openActivitySheet(_ app: XCUIApplication, row title: String = "Checked the build") {
        let row = app.staticTexts[title]
        XCTAssertTrue(row.waitForExistence(timeout: 15), "activity row \(title) is listed")
        for _ in 0..<6 where !row.isHittable { app.swipeUp() }
        row.tap()
        XCTAssertTrue(app.staticTexts["Ran the tests"].waitForExistence(timeout: 5)
                      || app.staticTexts["Checked the build, ran the tests, and wrote the report"].waitForExistence(timeout: 5),
                      "the Activity sheet opened on the detail, not the profile list")
        XCTAssertTrue(sheetCloseButton(app).waitForExistence(timeout: 5), "the sheet carries its circular close")
    }

    private func swipeDismissSheet(_ app: XCUIApplication) {
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.95))
        start.press(forDuration: 0.05, thenDragTo: end)
    }

    /// Closing the Activity sheet (circular close) leaves the profile on
    /// the same tab, scrolled to the same place it was before opening.
    @MainActor func testB7ClosePreservesProfileTabAndScroll() {
        let app = launch(page: "activity")
        sleep(3)
        // Scroll the profile list until the last row is on screen, then
        // remember where that MARKER row sits. The marker is not the row
        // that opens the sheet, so the opening tap cannot auto-scroll it
        // and move the very thing being measured.
        let marker = app.staticTexts["Drafted the follow-up to Sam"]
        XCTAssertTrue(marker.waitForExistence(timeout: 15))
        for _ in 0..<6 where !marker.isHittable { app.swipeUp() }
        sleep(1)
        let beforeY = marker.frame.minY
        openActivitySheet(app)
        sheetCloseButton(app).tap()
        XCTAssertTrue(app.staticTexts["Checked the build"].waitForExistence(timeout: 5), "dismissal returns to the profile list")
        XCTAssertTrue(profileTabButton(app, "Activity").isSelected, "the Activity tab is still the selected tab")
        XCTAssertLessThan(abs(marker.frame.minY - beforeY), 60,
                          "the list kept its scroll position across the sheet (before \(beforeY), after \(marker.frame.minY))")
        app.terminate()
    }

    /// Opening a step pushes INSIDE the Activity sheet: the sheet stays
    /// up, its close stays, and going back lands on the activity detail,
    /// not on the profile list.
    @MainActor func testB7StepNavigationStaysInsideActivitySheet() {
        let app = launch(page: "activity")
        sleep(3)
        openActivitySheet(app)
        let step = app.staticTexts["Ran the tests"]
        XCTAssertTrue(step.waitForExistence(timeout: 5))
        step.tap()
        // The step's own detail (its command and outcome text) replaces
        // the timeline while the sheet itself remains presented.
        XCTAssertTrue(app.staticTexts["Exited with code 1"].waitForExistence(timeout: 5),
                      "the step detail pushed inside the sheet")
        XCTAssertFalse(app.staticTexts["Wrote the report"].exists,
                       "the timeline is replaced by the step page, so the push really happened")
        // The pushed step page carries the stack's back button (the
        // root's toolbar close belongs to the root page) — its presence
        // plus the step content proves the push happened inside the
        // still-presented sheet, and back below proves the sheet stayed.
        XCTAssertTrue(app.navigationBars.buttons.firstMatch.exists, "the in-sheet stack shows its back button")
        // Back returns to the activity detail root.
        let back = app.navigationBars.buttons.firstMatch
        XCTAssertTrue(back.exists)
        back.tap()
        XCTAssertTrue(app.staticTexts["Wrote the report"].waitForExistence(timeout: 5),
                      "back from a step lands on the activity detail, not the profile")
        XCTAssertTrue(sheetCloseButton(app).exists, "the sheet is still up after returning from the step")
        app.terminate()
    }

    @MainActor func testMainActivityShowsRetrospectiveAndOpensEachRecordedStep() {
        for dark in [true, false] {
            let tag = dark ? "dark" : "light"
            let app = launch(page: "activity", dark: dark)
            let row = app.staticTexts["Review checkpoint files"]
            XCTAssertTrue(row.waitForExistence(timeout: 15))
            for _ in 0..<6 where !row.isHittable { app.swipeUp() }
            row.tap()
            let paragraph = app.staticTexts["activity.summary"]
            XCTAssertTrue(paragraph.waitForExistence(timeout: 5))
            XCTAssertEqual(paragraph.label, "I read GOAL.md and searched for Swift files, which returned no matches.")
            let main = app.staticTexts["MAIN"]
            XCTAssertTrue(main.exists)
            XCTAssertLessThan(paragraph.frame.maxY, main.frame.minY)
            XCTAssertFalse(app.staticTexts["PLAN"].exists)
            XCTAssertFalse(app.staticTexts["Unrun fixture objective"].exists)
            attach("\(tag)-activity-main", app)

            for (index, title, actionWords, bullet, name) in [
                (0, "Read GOAL.md", ["Read", "GOAL.md"], "The file was read.", "read"),
                (1, "Searched for Swift files", ["Searched", "Swift files"], "No matches were found.", "search")
            ] {
                // The summary row can also contain the step title. Select
                // the actual detail link, not an ambiguous global text query.
                let step = app.descendants(matching: .any)["activity.detail.step.\(index)"]
                XCTAssertTrue(step.waitForExistence(timeout: 5), "Missing detail step \(title)")
                XCTAssertTrue(step.label.contains(title), "Wrong detail step at index \(index): \(step.label)")
                step.tap()
                // The step page states what was done (with the argument as
                // inline code) and what the result showed; raw output and
                // exit-code prose are never the content.
                let action = app.staticTexts["activity.step.action"]
                XCTAssertTrue(action.waitForExistence(timeout: 5))
                for word in actionWords { XCTAssertTrue(action.label.contains(word), "action missing \(word): \(action.label)") }
                XCTAssertTrue(app.staticTexts[bullet].waitForExistence(timeout: 5), "missing result bullet: \(bullet)")
                XCTAssertFalse(action.label.contains("exit code") && action.label.contains("ms"),
                               "step detail led with command outcome prose: \(action.label)")
                XCTAssertFalse(app.staticTexts["PRIVATE FIXTURE OUTPUT"].exists)
                XCTAssertFalse(main.exists)
                let back = app.navigationBars.buttons["Back"]
                XCTAssertTrue(back.exists)
                XCTAssertFalse(sheetCloseButton(app).exists)
                attach("\(tag)-activity-step-\(name)", app)
                back.tap()
                XCTAssertTrue(main.waitForExistence(timeout: 5))
            }
            sheetCloseButton(app).tap()
            XCTAssertTrue(row.waitForExistence(timeout: 5))
            app.terminate()
        }
    }

    @MainActor func testOrdinaryConversationStaysOutOfActivityHistory() {
        let app = launch(page: "activity", dark: true)
        XCTAssertTrue(app.staticTexts["Review checkpoint files"].waitForExistence(timeout: 15))
        XCTAssertFalse(app.staticTexts["Good morning!"].exists)
        app.terminate()
    }

    /// Requests keep the profile detail sheet: opening one from the
    /// Permissions tab shows its detail with the toolbar status pill,
    /// and closing it returns to the Permissions tab untouched — and an
    /// Activity sheet cycle beforehand must not disturb that.
    @MainActor func testB7OtherDetailTypesKeepTheirPresentation() {
        let app = launch(page: "activity")
        sleep(3)
        // First an Activity cycle, so the test also proves dismissing
        // the Activity sheet cannot clear or corrupt the other sheet.
        openActivitySheet(app)
        sheetCloseButton(app).tap()
        XCTAssertTrue(app.staticTexts["Checked the build"].waitForExistence(timeout: 5))

        app.buttons["Permissions"].tap()
        let row = app.buttons.matching(NSPredicate(format: "label CONTAINS 'push your changes' AND label CONTAINS 'Waiting'")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15), "the awaiting request is listed on Permissions")
        for _ in 0..<6 where !row.isHittable { app.swipeUp() }
        row.tap()
        XCTAssertTrue(app.staticTexts["Sending your answer…"].waitForExistence(timeout: 8)
                      || app.buttons["Allow"].waitForExistence(timeout: 8),
                      "the request detail presented in its own sheet")
        sheetCloseButton(app).tap()
        XCTAssertTrue(row.waitForExistence(timeout: 5), "closing the request returns to the Permissions list")
        XCTAssertTrue(app.buttons["Permissions"].isSelected, "the Permissions tab is still selected")
        app.terminate()
    }

    /// Circular close and swipe dismissal leave equivalent state, over
    /// repeated open → navigate → dismiss → reopen cycles: reopening
    /// always lands on the activity detail root with no stale step
    /// navigation, on the same tab.
    @MainActor func testB7DismissalParityAndReopeningCycles() {
        let app = launch(page: "activity")
        sleep(3)
        for cycle in 0..<2 {
            openActivitySheet(app)
            // Navigate inside the sheet, then return to its root before
            // dismissing, so a stale push is what reopening must not keep.
            let step = app.staticTexts["Ran the tests"]
            XCTAssertTrue(step.waitForExistence(timeout: 5))
            step.tap()
            XCTAssertTrue(app.staticTexts["Exited with code 1"].waitForExistence(timeout: 5))
            XCTAssertFalse(app.staticTexts["Wrote the report"].exists, "cycle \(cycle): the step page replaced the timeline")
            app.navigationBars.buttons.firstMatch.tap()
            XCTAssertTrue(app.staticTexts["Wrote the report"].waitForExistence(timeout: 5))
            if cycle == 0 {
                sheetCloseButton(app).tap()
            } else {
                swipeDismissSheet(app)
            }
            let row = app.staticTexts["Checked the build"]
            XCTAssertTrue(row.waitForExistence(timeout: 5), "cycle \(cycle): dismissal returns to the profile list")
            XCTAssertTrue(profileTabButton(app, "Activity").isSelected, "cycle \(cycle): Activity tab still selected")
            XCTAssertFalse(app.staticTexts["Exited with code 1"].exists,
                           "cycle \(cycle): no stale step detail survives dismissal")
        }
        // One final reopen: it must open at the detail root.
        openActivitySheet(app)
        XCTAssertTrue(app.staticTexts["Wrote the report"].waitForExistence(timeout: 5),
                      "reopening shows the activity detail root")
        XCTAssertEqual(app.navigationBars.buttons.firstMatch.label, "Close",
                       "reopening does not restore the old step push (no back button at the root)")
        sheetCloseButton(app).tap()
        app.terminate()
    }

    /// Evidence package (checkpoint 4, reply 20): the production chat
    /// header (TopChrome) at rest and when working, dark and light.
    /// Fixture tool events are not genuine host execution.
    @MainActor func testHeaderCapture() {
        for dark in [false, true] {
            let tag = dark ? "dark" : "light"
            for scenario in ["rest", "working"] {
                let app = launch(page: "header", dark: dark,
                                 scenario: scenario == "working" ? "working" : "static")
                sleep(3)
                XCTAssertTrue(app.descendants(matching: .any)["harness.header"].waitForExistence(timeout: 15),
                              "the header harness page is up")
                if scenario == "working" {
                    XCTAssertTrue(app.staticTexts["Waiting 15 seconds"].waitForExistence(timeout: 5))
                }
                let shot = XCTAttachment(screenshot: app.screenshot())
                shot.name = "\(tag)-header-\(scenario)"
                shot.lifetime = .keepAlways
                add(shot)
                app.terminate()
            }
        }
    }

    @MainActor func testActivityOutcomeBadgeFitsAndAlignsWithClose() {
        let app = launch(page: "activity", dark: true)
        openActivitySheet(app)
        let badge = app.staticTexts["activity.outcome"]
        XCTAssertTrue(badge.waitForExistence(timeout: 5))
        XCTAssertEqual(badge.label, "Complete")
        XCTAssertGreaterThan(badge.frame.width, 48, "The toolbar must not compress the badge to an icon")
        XCTAssertEqual(badge.frame.midY, sheetCloseButton(app).frame.midY, accuracy: 3)
        attach("dark-detail-build", app)
    }



    /// The Activity profile canvas (not the detail sheet) is the accepted
    /// visual baseline. Tabs may replace only the scrolling page content.
    @MainActor func testProfileTabsShareActivityChrome() throws {
        for dark in [false, true] {
            let app = launch(page: "activity", dark: dark)
            let activity = app.buttons["profile.tab.activity"]
            XCTAssertTrue(activity.waitForExistence(timeout: 15))
            activity.tap()
            let tabs = ["activity", "permissions", "computer", "scheduled", "identity"]
            let identifiers = ["profile.header.close", "profile.header.share",
                               "profile.header.avatar", "profile.header.name"]
                + tabs.map { "profile.tab.\($0)" }
            let elements = identifiers.map { app.descendants(matching: .any)[$0].firstMatch }
            for element in elements { XCTAssertTrue(element.waitForExistence(timeout: 5)) }
            // Let the selected capsule and any entry animations settle.
            sleep(1)
            let baseline = elements.map(\.frame)
            let screen = app.frame
            let firstTab = activity.frame
            let samples = [
                CGRect(x: screen.minX + 4, y: firstTab.minY + 12, width: 5, height: 8),
                CGRect(x: screen.minX + 4, y: firstTab.maxY + 40, width: 5, height: 8),
                CGRect(x: screen.midX - 3, y: firstTab.minY - 3, width: 6, height: 2)
            ]
            let image = app.screenshot().image
            let reference = try samples.map { try SidebarPixelSample.medianRGB(in: image, rect: $0, screen: screen) }
            attach("profile-chrome-activity-\(dark)", app)
            for tab in tabs.dropFirst() + ["activity"] {
                let button = app.buttons["profile.tab.\(tab)"]
                button.tap()
                XCTAssertTrue(button.isSelected)
                sleep(1)
                for (index, element) in elements.enumerated() {
                    let actual = element.frame, expected = baseline[index]
                    XCTAssertEqual(actual.minX, expected.minX, accuracy: 3, identifiers[index] + " moved on " + tab)
                    XCTAssertEqual(actual.minY, expected.minY, accuracy: 3, identifiers[index] + " moved on " + tab)
                    XCTAssertEqual(actual.width, expected.width, accuracy: 3)
                    XCTAssertEqual(actual.height, expected.height, accuracy: 3)
                }
                let image = app.screenshot().image
                for (index, rect) in samples.enumerated() {
                    let actual = try SidebarPixelSample.medianRGB(in: image, rect: rect, screen: screen)
                    XCTAssertLessThanOrEqual(SidebarFooterColorRule.delta(actual, reference[index]), 12,
                                              "Profile canvas/tab background changed on " + tab)
                }
                attach("profile-chrome-\(tab)-\(dark)", app)
            }
            app.terminate()
        }
    }

    /// The user's accepted Activity sheet is the geometry baseline for
    /// approvals, approval history, scheduled work and identity.
    @MainActor func testUnifiedProfileDetailSheetGeometry() {
        for dark in [false, true] {
            let app = launch(page: "activity", dark: dark, scenario: "profileDetailParity")
            openActivitySheet(app)
            let baseline = sheetCloseButton(app).frame
            let activityBadge = app.staticTexts["activity.outcome"]
            XCTAssertTrue(activityBadge.waitForExistence(timeout: 5))
            let badgeFrame = activityBadge.frame
            attach("unified-activity-\(dark)", app)
            sheetCloseButton(app).tap()

            func checkDetail(_ name: String, badge: String) {
                let close = sheetCloseButton(app)
                XCTAssertTrue(close.waitForExistence(timeout: 5))
                let status = app.staticTexts["profile.detail.badge"]
                XCTAssertTrue(status.waitForExistence(timeout: 5))
                XCTAssertEqual(status.label, badge)
                XCTAssertEqual(close.frame.midX, baseline.midX, accuracy: 3)
                XCTAssertEqual(close.frame.midY, baseline.midY, accuracy: 3)
                XCTAssertEqual(close.frame.width, baseline.width, accuracy: 3)
                XCTAssertEqual(close.frame.height, baseline.height, accuracy: 3)
                XCTAssertEqual(status.frame.midY, badgeFrame.midY, accuracy: 3)
                attach("unified-\(name)-\(dark)", app)
                close.tap()
            }

            app.buttons["Permissions"].tap()
            let pending = app.buttons.matching(NSPredicate(format: "label CONTAINS 'push your changes' AND label CONTAINS 'Waiting'")).firstMatch
            XCTAssertTrue(pending.waitForExistence(timeout: 10))
            for _ in 0..<6 where !pending.isHittable { app.swipeUp() }
            pending.tap()
            checkDetail("approval", badge: "Waiting")

            let history = app.buttons.matching(NSPredicate(format: "label CONTAINS 'list your documents' AND label CONTAINS 'Allowed'")).firstMatch
            XCTAssertTrue(history.waitForExistence(timeout: 10))
            for _ in 0..<8 where !history.isHittable { app.swipeUp() }
            history.tap()
            checkDetail("history", badge: "Allowed once")

            app.buttons["Scheduled"].tap()
            let job = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Review tomorrow's tasks")).firstMatch
            XCTAssertTrue(job.waitForExistence(timeout: 5))
            job.tap()
            checkDetail("schedule", badge: "One time")

            app.buttons["Identity"].tap()
            let soul = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "SOUL")).firstMatch
            XCTAssertTrue(soul.waitForExistence(timeout: 5))
            soul.tap()
            XCTAssertTrue(app.buttons["Save"].waitForExistence(timeout: 5))
            checkDetail("soul", badge: "SOUL")
            let memory = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "MEMORY")).firstMatch
            XCTAssertTrue(memory.waitForExistence(timeout: 5))
            memory.tap()
            checkDetail("memory", badge: "MEMORY")
            app.terminate()
        }
    }

    /// Opens each seeded history entry and captures its detail.
    @MainActor func testActivityDetailsCapture() {
        for dark in [false, true] {
            let tag = dark ? "dark" : "light"
            let app = launch(page: "activity", dark: dark)
            sleep(3)
            // Visual step 2: capture the main Activity list itself at
            // the same viewport, before opening any detail.
            let mainShot = XCTAttachment(screenshot: app.screenshot())
            mainShot.name = "\(tag)-main"
            mainShot.lifetime = .keepAlways
            add(mainShot)
            let titles = ["Searching mail for the bike quote", "Summarised today's inbox",
                          "Synced the calendar", "Drafted the follow-up to Sam"]
            for (index, title) in titles.enumerated() {
                let row = app.staticTexts[title]
                XCTAssertTrue(row.waitForExistence(timeout: 10), title)
                row.tap()
                sleep(2)
                let shot = XCTAttachment(screenshot: app.screenshot())
                shot.name = "\(tag)-detail-\(index)"
                shot.lifetime = .keepAlways
                add(shot)
                add(XCTAttachment(string: app.debugDescription))
                // Back to the list: the first navigation or close button.
                let back = app.navigationBars.buttons.firstMatch
                if back.exists { back.tap() } else { app.swipeRight() }
                sleep(1)
            }
            app.terminate()
        }
    }
}
