import XCTest
import UIKit

/// Semantic Activity history and detail, driven through the DEBUG-only
/// harness (`-harnessScenario semanticActivity`). Every record is built by
/// the real reducer from offline fixtures; no host and no model are used.
/// The decorative row artwork is exposed to these tests only by the
/// harness geometry probe (`activity.row.artwork`).
final class SemanticActivityUITests: XCTestCase {
    override func setUpWithError() throws { continueAfterFailure = false }

    /// Keywords that identify each fixture row, top to bottom.
    private enum Fixture: String, CaseIterable {
        case research = "e-bikes"
        case stages = "sidebar offset"
        case mail = "meeting notes"
        case delegated = "release branches"
        case files = "expense report"
        case long = "household budget"
        case fallback = "backup status"
        case monitor = "nightly sync"

        var name: String { "\(self)" }
    }

    private func launch(dark: Bool) -> XCUIApplication {
        XCUIDevice.shared.appearance = dark ? .dark : .light
        let app = XCUIApplication()
        app.launchArguments = ["-uiHarness", "YES", "-harnessPage", "activity", "-harnessScenario", "semanticActivity"]
        app.launch()
        XCTAssertTrue(row(app, .research).waitForExistence(timeout: 20), "the semantic fixtures are listed")
        return app
    }

    private func row(_ app: XCUIApplication, _ fixture: Fixture) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", fixture.rawValue)).firstMatch
    }

    private func artwork(in row: XCUIElement) -> XCUIElement {
        row.descendants(matching: .any).matching(identifier: "activity.row.artwork").firstMatch
    }

    private func title(in row: XCUIElement) -> XCUIElement {
        row.staticTexts.element(boundBy: 0)
    }

    private func sheetCloseButton(_ app: XCUIApplication) -> XCUIElement {
        app.navigationBars.buttons.matching(NSPredicate(format: "label == 'Close'")).firstMatch
    }

    private func shot(_ name: String, _ app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// Brings an element into the upper part of the screen, clear of the
    /// harness page picker at the bottom, with short drags.
    private func reveal(_ element: XCUIElement, in app: XCUIApplication) {
        let height = app.windows.firstMatch.frame.height
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45))
        for _ in 0..<8 where !element.isHittable || element.frame.maxY > height * 0.82 {
            start.press(forDuration: 0.05, thenDragTo: end)
        }
        XCTAssertTrue(element.isHittable, "could not reach \(element)")
    }

    /// Row geometry: 44pt circular artwork at x16, the text column at x70
    /// after a 10pt gap, artwork on the first text line, and an 84pt
    /// rhythm for a one-line description that grows when text wraps.
    private func assertRowGeometry(_ app: XCUIApplication, _ fixture: Fixture, file: StaticString = #filePath, line: UInt = #line) {
        let row = row(app, fixture)
        let art = artwork(in: row)
        let heading = title(in: row)
        XCTAssertTrue(art.exists, "\(fixture.name): artwork probe", file: file, line: line)
        XCTAssertEqual(art.frame.minX, 16, accuracy: 2, "\(fixture.name): artwork leading", file: file, line: line)
        XCTAssertEqual(art.frame.width, 44, accuracy: 1, "\(fixture.name): artwork width", file: file, line: line)
        XCTAssertEqual(art.frame.height, 44, accuracy: 1, "\(fixture.name): artwork height", file: file, line: line)
        XCTAssertEqual(heading.frame.minX, 70, accuracy: 2, "\(fixture.name): text column", file: file, line: line)
        XCTAssertEqual(heading.frame.minX - art.frame.maxX, 10, accuracy: 2, "\(fixture.name): icon-to-text gap", file: file, line: line)
        XCTAssertEqual(art.frame.minY, heading.frame.minY, accuracy: 6, "\(fixture.name): artwork aligns with the first text line", file: file, line: line)
    }

    @MainActor func testSemanticActivityHistoryGeometryLightAndDark() throws {
        for dark in [false, true] {
            let tag = dark ? "dark" : "light"
            let app = launch(dark: dark)
            sleep(1)
            shot("semantic-history-top-\(tag)", app)

            let research = row(app, .research)
            XCTAssertTrue(research.label.contains("Compare battery range"), research.label)
            XCTAssertEqual(artwork(in: research).label, "Artwork working", "live work keeps the working artwork")
            for fixture in [Fixture.research, .stages, .mail] { assertRowGeometry(app, fixture) }

            // A one-line description keeps the compact rhythm.
            let stages = row(app, .stages), mail = row(app, .mail)
            let pitch = artwork(in: mail).frame.minY - artwork(in: stages).frame.minY
            let stageTexts = stages.staticTexts.allElementsBoundByIndex
            if stageTexts.count == 3, stageTexts[1].frame.height < 26 {
                XCTAssertEqual(pitch, 84, accuracy: 6, "one-line description row rhythm")
            } else {
                XCTAssertGreaterThan(pitch, 84, "a wrapped description grows the row")
            }

            // The semantic subtitle is shown, never the title again, and the
            // failed send is not hidden behind the draft that succeeded.
            XCTAssertTrue(stages.label.contains("depth calculation"), stages.label)
            XCTAssertTrue(mail.label.contains("failed"), mail.label)
            XCTAssertFalse(mail.label.contains("sent"), mail.label)
            XCTAssertEqual(artwork(in: mail).label, "Artwork task", "a failed send never shows sent-mail artwork")
            XCTAssertEqual(artwork(in: stages).label, "Artwork task")

            let fallback = row(app, .fallback)
            reveal(fallback, in: app)
            for fixture in [Fixture.delegated, .files, .long, .fallback] { assertRowGeometry(app, fixture) }
            XCTAssertNotEqual(artwork(in: row(app, .files)).label, "Artwork mail-sent")
            XCTAssertEqual(artwork(in: row(app, .delegated)).label, "Artwork task")

            // The long record wraps and its row grows instead of clipping.
            let long = row(app, .long)
            let longPitch = artwork(in: fallback).frame.minY - artwork(in: long).frame.minY
            XCTAssertGreaterThan(longPitch, 90, "wrapped title and description extend the row")
            XCTAssertGreaterThan(title(in: long).frame.height, 30, "the long title wraps to a second line")
            shot("semantic-history-bottom-\(tag)", app)

            // The monitoring record sits below the fallback; scroll to it.
            reveal(row(app, .monitor), in: app)
            // Every row is one accessible button that names its content.
            for fixture in Fixture.allCases {
                let element = row(app, fixture)
                XCTAssertTrue(element.exists, fixture.name)
                XCTAssertFalse(element.label.isEmpty)
            }
            try app.performAccessibilityAudit(for: [.hitRegion, .sufficientElementDescription])
            app.terminate()
        }
    }

    @MainActor func testSemanticActivityDetailsLightAndDark() {
        for dark in [false, true] {
            let tag = dark ? "dark" : "light"
            let app = launch(dark: dark)
            sleep(1)
            for fixture in Fixture.allCases {
                let target = row(app, fixture)
                reveal(target, in: app)
                target.tap()
                let summary = app.staticTexts["activity.summary"]
                XCTAssertTrue(summary.waitForExistence(timeout: 5), "\(fixture.name): detail opened")
                XCTAssertTrue(sheetCloseButton(app).waitForExistence(timeout: 5))
                check(fixture, app: app, summary: summary, tag: tag)
                sheetCloseButton(app).tap()
                XCTAssertTrue(row(app, fixture).waitForExistence(timeout: 5), "\(fixture.name): back on the history")
            }
            app.terminate()
        }
    }

    private func element(_ app: XCUIApplication, _ identifier: String) -> XCUIElement {
        app.descendants(matching: .any)[identifier]
    }

    private func check(_ fixture: Fixture, app: XCUIApplication, summary: XCUIElement, tag: String) {
        // The detail is one MAIN timeline now: no highlights, files or
        // retrospective sections. Every transition is a step with its own
        // status, files are steps, and failures are red steps in MAIN.
        switch fixture {
        case .research:
            // In progress: the paragraph says it is still working, and the
            // newest step carries the in-progress state.
            XCTAssertTrue(summary.label.contains("working"), summary.label)
            XCTAssertEqual(element(app, "activity.detail.step.1").value as? String, "In progress")
            shot("semantic-detail-research-\(tag)", app)
        case .stages:
            // One MAIN timeline: every recorded step in order, confirmed.
            for index in 0..<6 {
                let step = element(app, "activity.detail.step.\(index)")
                XCTAssertTrue(step.exists, "step \(index)")
                XCTAssertEqual(step.value as? String, "Complete", "step \(index)")
            }
            XCTAssertTrue(summary.label.contains("sidebar offset"), summary.label)
            shot("semantic-detail-stages-\(tag)", app)
            // A step opens its detail inside the sheet and returns.
            let first = element(app, "activity.detail.step.0")
            reveal(first, in: app)
            first.tap()
            XCTAssertTrue(app.staticTexts["activity.step.action"].waitForExistence(timeout: 5),
                          "the step opens inside the sheet")
            XCTAssertFalse(summary.exists)
            let back = app.navigationBars.buttons["Back"]
            XCTAssertTrue(back.exists)
            back.tap()
            XCTAssertTrue(summary.waitForExistence(timeout: 5))
        case .mail:
            XCTAssertTrue(summary.label.contains("failed"), summary.label)
            XCTAssertFalse(summary.label.lowercased().contains("sent the"), summary.label)
            // The failed send is a red step in MAIN, visible without expanding anything.
            let failedStep = app.descendants(matching: .any).matching(
                NSPredicate(format: "identifier BEGINSWITH 'activity.detail.step.' AND value == 'Failed'")).firstMatch
            XCTAssertTrue(failedStep.exists, "the failed step is visible in MAIN")
            XCTAssertEqual(app.staticTexts["activity.outcome"].label, "Complete")
            shot("semantic-detail-failed-send-\(tag)", app)
        case .delegated:
            // The agent's own claim is reported, not confirmed, in the paragraph.
            XCTAssertTrue(summary.label.contains("reported"), summary.label)
            shot("semantic-detail-delegated-\(tag)", app)
        case .files:
            // Files are ordinary steps in MAIN; the report and summary writes
            // are the second and third steps.
            XCTAssertTrue(element(app, "activity.detail.step.1").exists, "the report write is a step")
            XCTAssertTrue(element(app, "activity.detail.step.2").exists, "the summary write is a step")
            shot("semantic-detail-deliverables-\(tag)", app)
            let file = element(app, "activity.detail.step.1")
            reveal(file, in: app)
            file.tap()
            XCTAssertTrue(app.staticTexts["activity.step.action"].waitForExistence(timeout: 5),
                          "a file step opens the step that wrote it")
            let back = app.navigationBars.buttons["Back"]
            XCTAssertTrue(back.exists)
            back.tap()
            XCTAssertTrue(summary.waitForExistence(timeout: 5))
        case .long:
            XCTAssertTrue(summary.label.contains("savings tab"), summary.label)
            XCTAssertTrue(element(app, "activity.subtitle").label.contains("unexplained transfers"),
                          "the flagged transfers stay visible in the subtitle")
            shot("semantic-detail-long-\(tag)", app)
        case .monitor:
            // Eight status checks collapse into one row of the one MAIN
            // timeline. The failed and the unconfirmed check stay visible
            // as their own rows, and the group row surfaces the failure.
            let group = element(app, "activity.detail.group.1")
            XCTAssertTrue(group.waitForExistence(timeout: 5), "the status checks are one group")
            XCTAssertTrue(group.label.contains("8 background status checks"), group.label)
            let collapsed = group.value as? String ?? ""
            XCTAssertTrue(collapsed.contains("Collapsed") && collapsed.contains("1 failed"), collapsed)
            XCTAssertTrue(element(app, "activity.detail.step.0").exists, "the launch stays its own step")
            XCTAssertFalse(element(app, "activity.detail.step.1").exists, "confirmed checks are collapsed")
            XCTAssertEqual(element(app, "activity.detail.step.7").value as? String, "Failed", "the failed check is never hidden")
            XCTAssertEqual(element(app, "activity.detail.step.8").value as? String, "Unconfirmed", "the unconfirmed check is never hidden")
            shot("semantic-detail-status-group-collapsed-\(tag)", app)
            reveal(group, in: app)
            group.tap()
            XCTAssertTrue(element(app, "activity.detail.step.1").waitForExistence(timeout: 5), "expanding lists every check")
            XCTAssertEqual(element(app, "activity.detail.step.1").value as? String, "Complete")
            XCTAssertTrue((group.value as? String ?? "").contains("Expanded"))
            shot("semantic-detail-status-group-expanded-\(tag)", app)
            // Each check still opens its own step detail.
            let check = element(app, "activity.detail.step.1")
            reveal(check, in: app)
            check.tap()
            XCTAssertTrue(app.staticTexts["activity.step.action"].waitForExistence(timeout: 5), "a grouped check opens its detail")
            app.navigationBars.buttons["Back"].tap()
            XCTAssertTrue(summary.waitForExistence(timeout: 5))
            group.tap()
            XCTAssertFalse(element(app, "activity.detail.step.1").waitForExistence(timeout: 1), "collapsing hides the confirmed checks again")
        case .fallback:
            // The deterministic fallback normalizes the title and summary and
            // never echoes the request as "Set out to …".
            XCTAssertFalse(summary.label.contains("Set out to"), summary.label)
            XCTAssertTrue(element(app, "activity.detail.step.0").exists)
            shot("semantic-detail-fallback-\(tag)", app)
        }
    }
}
