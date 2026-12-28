import XCTest
import UIKit

/// The conversation as it is actually drawn: the production `ChatView` over a
/// stand-in host, in light and dark, with the geometry a person sees measured
/// from the rendered pixels. Every scenario is also captured as a screenshot,
/// attached to the result and written to `/tmp/hermes-ui-shots` so it can be
/// set beside the design references.
final class ConversationUITests: XCTestCase {

    override func setUpWithError() throws { continueAfterFailure = false }

    /// The scenario, and the words of the last thing it says (the page
    /// scrolls to the end, so the start of a long one is not on screen).
    static let scenarios: [(name: String, last: String)] = [
        ("messages", "Done. I put it"),
        ("markdown", "That is all of it."),
        ("attachments", "Please summarise these notes"),
        ("images", "All of these, please"),
        ("streaming", "Here is where things stand."),
        ("commentary", "The toggle is wired"),
        ("replay", "Hello there, nice to meet you."),
    ]

    @MainActor func testProfileRespondingHeaderIsStationaryAcrossOperations() {
        let app = XCUIApplication()
        app.launchArguments = ["-uiHarness", "YES", "-harnessPage", "activity", "-harnessScenario", "profileResponding"]
        app.launch()
        let advance = app.buttons["Advance profile work"]
        appear(advance, "profile fixture controls")
        advance.tap()
        let header = app.descendants(matching: .any)["profile.responding"]
        appear(header, "stationary responding header")
        XCTAssertTrue(header.label.contains("is responding"))
        let initialLabel = header.label
        let initialFrame = header.frame
        let first = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Reading Layout.swift")).firstMatch
        appear(first, "first real Activity operation")
        advance.tap()
        let second = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Reading Model.swift")).firstMatch
        appear(second, "next real Activity operation")
        XCTAssertEqual(header.label, initialLabel, "The profile must not narrate individual operations")
        XCTAssertEqual(header.frame.midX, initialFrame.midX, accuracy: 1)
        XCTAssertEqual(header.frame.midY, initialFrame.midY, accuracy: 1)
        XCTAssertEqual(header.frame.width, initialFrame.width, accuracy: 1)
        XCTAssertTrue(first.waitForNonExistence(timeout: 3), "The Activity row retained a finished operation")
        capture(app, "Profile responding remains stable as Activity updates")
        advance.tap()
        XCTAssertTrue(header.waitForNonExistence(timeout: 3), "Completed response still shows the responding header")
    }

    @MainActor func testActivityFeedTitlesWorkBeforeTheTurnFinishes() {
        let app = XCUIApplication()
        app.launchArguments = ["-uiHarness", "YES", "-harnessPage", "activity", "-harnessScenario", "liveActivityTitles"]
        app.launch()
        let advance = app.buttons["Advance fixture work"]
        advance.tap()
        let active = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Review project files, Reading Layout.swift")).firstMatch
        appear(active, "Activity headline and current operation before completion")
        capture(app, "Activity live headline")
        advance.tap()
        let finished = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Review project files, Complete, Read Layout.swift")).firstMatch
        appear(finished, "Same Activity headline and one confirmed result")
        capture(app, "Activity confirmed result")
        XCTAssertTrue(active.waitForNonExistence(timeout: 3))
    }

    @MainActor func testConversationEntryTitleRevealsAvatarWithoutMovingControls() {
        let app = XCUIApplication()
        app.launchArguments = ["-offlineChromeFixture"]
        app.launch()
        let title = app.staticTexts["Demo conversation"]
        appear(title, "Conversation title on entry")
        let menu = app.buttons["Menu"]
        let options = app.buttons["Chat options"]
        appear(menu, "Menu")
        appear(options, "Chat options")
        let menuFrame = menu.frame
        let optionsFrame = options.frame
        let avatar = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Hermes")).firstMatch
        appear(avatar, "Avatar after title")
        XCTAssertEqual(menu.frame.midX, menuFrame.midX, accuracy: 1)
        XCTAssertEqual(options.frame.midX, optionsFrame.midX, accuracy: 1)
    }

    @MainActor func testUnresolvedConversationDoesNotRevealAvatar() {
        let app = XCUIApplication()
        app.launchArguments = ["-uiHarness", "YES", "-harnessPage", "header", "-harnessScenario", "unresolvedHeader"]
        app.launch()
        appear(app.staticTexts["Alpha"], "Placeholder title while identity is unresolved")
        let avatar = app.buttons["header.avatar"]
        XCTAssertFalse(avatar.waitForExistence(timeout: 3), "An unresolved conversation must not reveal the avatar")
        capture(app, "unresolved-header")
    }

    @MainActor func testConversationSwitchCancelsPendingHeaderEntrance() {
        let app = XCUIApplication()
        app.launchArguments = ["-uiHarness", "YES", "-harnessPage", "header", "-harnessScenario", "headerTransition"]
        app.launch()
        appear(app.staticTexts["Alpha"], "First conversation title")
        app.buttons["Open Beta"].tap()
        appear(app.staticTexts["Beta"], "Second conversation title")
        app.buttons["Open Alpha"].tap()
        appear(app.staticTexts["Alpha"], "Returned conversation title")
        let avatar = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Hermes")).firstMatch
        appear(avatar, "Avatar after the final conversation's hold")
    }

    @MainActor func testSidebarFloatingFooterAndConversationRows() {
        checkSidebarAppearance(mode: "light")
    }

    @MainActor func testSidebarFloatingFooterDark() {
        checkSidebarAppearance(mode: "dark")
    }

    @MainActor private func checkSidebarAppearance(mode: String) {
        let app = XCUIApplication()
        app.launchArguments = ["-offlineChromeFixture", "-sidebarAppearanceFixture", "-appMode", mode]
        app.launch()
        app.buttons["Menu"].tap()
        let selected = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "A selected conversation")).firstMatch
        appear(selected, "Selected conversation")
        XCTAssertEqual(selected.frame.height, 44, accuracy: 1)
        XCTAssertFalse(app.staticTexts["just now"].exists)
        let first = XCTAttachment(screenshot: app.screenshot())
        first.name = "Sidebar selected"
        first.lifetime = .keepAlways
        add(first)
        capture(app, "Sidebar footer content")
        let scroll = app.scrollViews.firstMatch
        print("SIDEBAR APP", app.frame)
        print("SIDEBAR SCROLL", scroll.frame)
        print("SIDEBAR SETTINGS", app.buttons["Settings"].frame)
        print("SIDEBAR NEWCHAT", app.buttons["New chat"].frame)
        scroll.swipeUp()
        Thread.sleep(forTimeInterval: 0.2)
        let second = XCTAttachment(screenshot: app.screenshot())
        second.name = "Sidebar scrolling"
        second.lifetime = .keepAlways
        add(second)
        capture(app, "Sidebar footer scrolling")
        let last = app.buttons["Conversation 18"]
        for _ in 0..<4 where !last.isHittable { scroll.swipeUp() }
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertTrue(last.isHittable, "The final conversation remains accessible")
        XCTAssertTrue(app.buttons["Settings"].isHittable)
        XCTAssertTrue(app.buttons["New chat"].isHittable)
        print("SIDEBAR LAST", last.frame)
        print("SIDEBAR SETTINGS END", app.buttons["Settings"].frame)
        capture(app, "Sidebar footer empty")
    }

    @MainActor func testSidebarDismissalPreservesTapsAndVerticalScroll() {
        let app = XCUIApplication()
        app.launchArguments = ["-offlineChromeFixture", "-sidebarAppearanceFixture"]
        app.launch()
        let menu = app.buttons["Menu"]
        appear(menu, "Menu")
        let closedX = menu.frame.midX
        menu.tap()
        let settings = app.buttons["Settings"].firstMatch
        appear(settings, "Open sidebar footer")
        XCTAssertTrue(settings.isHittable, "A pan recognizer must not cover the sidebar controls")
        let openX = menu.frame.midX
        XCTAssertGreaterThan(openX, closedX + app.frame.width * 0.6)

        let last = app.buttons["Conversation 18"].firstMatch
        let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.40, dy: 0.75))
        let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.40, dy: 0.25))
        for _ in 0..<5 where !last.isHittable {
            from.press(forDuration: 0.05, thenDragTo: to)
        }
        XCTAssertTrue(last.isHittable, "Vertical scrolling must remain available while the sidebar is open")
        XCTAssertEqual(menu.frame.midX, openX, accuracy: 3,
                       "Vertical scrolling must not move the foreground window")
        // A genuine tap, not just an accessibility existence check.
        settings.tap()
        XCTAssertTrue(app.buttons["Close"].firstMatch.waitForExistence(timeout: 3),
                      "The settings sheet must open when its footer button is tapped")
    }

    @MainActor func testSidebarDismissalFromEitherSurfaceAndShortDrag() {
        let app = XCUIApplication()
        app.launchArguments = ["-offlineChromeFixture", "-sidebarAppearanceFixture", "-sidebarGestureProbe"]
        app.launch()
        let menu = app.buttons["Menu"]
        appear(menu, "Menu")
        let closedX = menu.frame.midX
        let w = app.frame.width

        func point(_ x: CGFloat, _ y: CGFloat = 0.52) -> XCUICoordinate {
            app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y))
        }
        func drag(from x: CGFloat, to end: CGFloat) {
            point(x).press(forDuration: 0.05, thenDragTo: point(end),
                           withVelocity: .slow, thenHoldForDuration: 0.25)
        }
        func expectOpen(_ message: String) {
            XCTAssertGreaterThan(menu.frame.midX, closedX + w * 0.6, message)
        }
        func expectClosed(_ message: String) {
            XCTAssertEqual(menu.frame.midX, closedX, accuracy: 3, message)
        }

        var lastGeneration = 0
        func expectDirectManipulation() {
            let trace = (menu.value as? String ?? "").split(separator: "|")
            guard trace.count == 3, let generation = Int(trace[0]),
                  let samples = Int(trace[1]), let error = Double(trace[2]) else {
                XCTFail("Missing real dismissal pan trace; check gesture routing, not just the final position")
                return
            }
            XCTAssertEqual(generation, lastGeneration + 1, "Each dismissal must deliver a new pan trace, not reuse an old result")
            lastGeneration = generation
            XCTAssertGreaterThan(samples, 1, "A real drag must deliver multiple pan samples")
            XCTAssertLessThanOrEqual(error, 0.5,
                "The actual window offset must follow the original gesture origin; repeated rebasing causes runaway motion")
        }

        // The pre-existing edge-opening gesture is a protected baseline.
        drag(from: 0.02, to: 0.65)
        expectOpen("Opening from the left edge must still work")
        drag(from: 0.55, to: 0.55 - 35 / w)
        expectOpen("A slow 35-point dismissal must cancel on release")
        expectDirectManipulation()
        drag(from: 0.55, to: 0.15)
        expectClosed("A committed dismissal from the exposed sidebar must close it")
        expectDirectManipulation()

        menu.tap()
        expectOpen("Menu tap reopens the sidebar")
        drag(from: 0.94, to: 0.45)
        expectClosed("A committed dismissal from the displaced foreground must close it")
        expectDirectManipulation()

        menu.tap()
        expectOpen("Sidebar remains usable after repeated pans")
        point(0.94).tap()
        expectClosed("The displaced foreground must still dismiss on tap")
    }

    @MainActor func testSidebarRootCompositionAndContrast() {
        for mode in ["light", "dark"] {
            XCUIDevice.shared.appearance = mode == "dark" ? .dark : .light
            var closedX: CGFloat?
            for progress in [0.0, 0.5, 1.0] {
                let app = XCUIApplication()
                app.launchArguments = ["-offlineChromeFixture", "-sidebarAppearanceFixture", "-appMode", mode,
                                       "-sidebarPreviewProgress", String(progress)]
                app.launch()
                let menu = app.buttons["Menu"]
                appear(menu, "Conversation chrome")
                if progress == 0 { closedX = menu.frame.midX }
                guard let baseline = closedX else { XCTFail("Missing closed geometry baseline"); return }
                // Independent reference-derived width contract: do not import the
                // production panel-width calculation into the assertion.
                let expectedX = baseline + app.frame.width * 0.81 * CGFloat(progress)
                let reached = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                    abs(menu.frame.midX - expectedX) <= 3
                }, object: nil)
                XCTAssertEqual(XCTWaiter.wait(for: [reached], timeout: 5), .completed,
                               "Sidebar \(mode) \(progress): expected Menu x=\(expectedX), actual=\(menu.frame.midX). Fixture must reach the requested state.")
                XCTAssertEqual(menu.frame.midX, expectedX, accuracy: 3)
                if progress == 1 {
                    XCTAssertTrue(app.buttons["Settings"].isHittable, "Open fixture must expose real sidebar controls")
                }
                capture(app, "Sidebar \(mode) \(progress)")
                app.terminate()
            }
        }
    }

    @MainActor func testSidebarEmptyFooterBlendsIntoCanvasInBothAppearances() throws {
        for mode in ["light", "dark"] {
            XCUIDevice.shared.appearance = mode == "dark" ? .dark : .light
            let app = XCUIApplication()
            app.launchArguments = ["-offlineChromeFixture", "-sidebarAppearanceFixture",
                                   "-sidebarEmptyAppearanceFixture", "-appMode", mode, "-openPanel"]
            app.launch()
            let settings = app.buttons["Settings"]
            appear(settings, "Open sidebar footer")
            XCTAssertTrue(settings.isHittable)
            XCTAssertFalse(app.buttons["Conversation 18"].exists, "Pixel test requires an empty conversation fixture")
            let frame = app.frame
            let button = settings.frame
            XCTAssertGreaterThanOrEqual(button.minX - frame.minX, 16, "Need a clear left margin outside the glass control")
            XCTAssertLessThanOrEqual(button.maxY, frame.maxY, "Footer must be on screen")
            // Compare the same clear left margin at the footer's center
            // and well above the bar. Neither region contains text or glass.
            let x = frame.minX + 6
            let upper = CGRect(x: x, y: frame.minY + frame.height * 0.26, width: 5, height: 12)
            let lower = CGRect(x: x, y: button.midY - 6, width: 5, height: 12)
            let shot = app.screenshot()
            let attachment = XCTAttachment(screenshot: shot)
            attachment.name = "Sidebar empty footer \(mode)"
            attachment.lifetime = .keepAlways
            add(attachment)
            let canvas = try SidebarPixelSample.medianRGB(in: shot.image, rect: upper, screen: frame)
            let footer = try SidebarPixelSample.medianRGB(in: shot.image, rect: lower, screen: frame)
            // Prove the requested appearance was actually rendered.
            if mode == "dark" {
                XCTAssertLessThanOrEqual(canvas.maxChannel, 32, "Dark fixture did not render a dark canvas: \(canvas)")
            } else {
                XCTAssertGreaterThanOrEqual(canvas.minChannel, 223, "Light fixture did not render a light canvas: \(canvas)")
            }
            let delta = SidebarFooterColorRule.delta(canvas, footer)
            XCTAssertLessThanOrEqual(delta, SidebarFooterColorRule.maxDelta,
                "\(mode) footer is a tinted panel: canvas=\(canvas), footer=\(footer), max RGB delta=\(delta). Empty space must blend into the sidebar; use the native soft scroll edge.")
            app.terminate()
        }
    }

    @MainActor func testSidebarPixelSamplerRejectsTintedFooter() throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 40), format: format).image { context in
            UIColor.black.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 40, height: 40))
            UIColor(white: 28.0 / 255.0, alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: 20, width: 40, height: 20))
        }
        let frame = CGRect(x: 0, y: 0, width: 40, height: 40)
        let upper = try SidebarPixelSample.medianRGB(in: image, rect: CGRect(x: 5, y: 5, width: 5, height: 5), screen: frame)
        let lower = try SidebarPixelSample.medianRGB(in: image, rect: CGRect(x: 5, y: 30, width: 5, height: 5), screen: frame)
        XCTAssertEqual(upper, SidebarRGB(r: 0, g: 0, b: 0), "Pixel sampler must read the intended top region")
        XCTAssertGreaterThan(SidebarFooterColorRule.delta(upper, lower), SidebarFooterColorRule.maxDelta,
                             "The known #1C1C1C footer regression must be rejected")
        XCTAssertEqual(SidebarFooterColorRule.delta(upper, upper), 0)
    }

    @MainActor func testSidebarNativeAccessibilityAudit() throws {
        for mode in ["light", "dark"] {
            XCUIDevice.shared.appearance = mode == "dark" ? .dark : .light
            let app = XCUIApplication()
            app.launchArguments = ["-offlineChromeFixture", "-sidebarAppearanceFixture", "-appMode", mode, "-openPanel"]
            app.launch()
            appear(app.buttons["Settings"], "Open sidebar for accessibility audit")
            XCTAssertTrue(app.buttons["Settings"].isHittable)
            // The native audit reports the element and reason for each issue.
            // No ignore handler: failures must be diagnosed, not hidden.
            try app.performAccessibilityAudit(for: [.hitRegion, .sufficientElementDescription])
            app.terminate()
        }
    }

    @MainActor func testSidebarDensityAndGeometry() {
        let app = XCUIApplication()
        app.launchArguments = ["-offlineChromeFixture"]
        app.launch()
        let menu = app.buttons["Menu"]
        appear(menu, "Menu")
        menu.tap()
        let heading = app.staticTexts["TABS"]
        appear(heading, "Sidebar")
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Sidebar geometry"
        shot.lifetime = .keepAlways
        add(shot)
        XCTAssertTrue(app.buttons["Connectors"].firstMatch.isHittable)
        for name in ["Cancel", "Save"] {
            let button = app.buttons[name].firstMatch
            if button.exists {
                XCTAssertFalse(button.frame.intersects(app.frame), "Closed feed sheet \(name) must be offscreen")
            }
        }
        let settings = app.buttons["Settings"].firstMatch
        XCTAssertTrue(settings.exists)
        XCTAssertGreaterThanOrEqual(settings.frame.minY, app.frame.minY)
        XCTAssertLessThanOrEqual(settings.frame.maxY, app.frame.maxY)
        let main = app.buttons["Main chat"].firstMatch
        let feed = app.buttons["Feed"].firstMatch
        let connectors = app.buttons["Connectors"].firstMatch
        let skills = app.buttons["Skills"].firstMatch
        XCTAssertEqual(main.frame.height, 44, accuracy: 0.01)
        XCTAssertGreaterThanOrEqual(connectors.frame.height, 44)
        XCTAssertEqual(feed.frame.midY - main.frame.midY, 44, accuracy: 1)
        XCTAssertEqual(skills.frame.midY - connectors.frame.midY, 44, accuracy: 1)
        if abs(app.frame.width - 402) < 1 && abs(app.frame.height - 874) < 1 {
            let headingY = heading.frame.midY
            XCTAssertEqual(main.frame.midY - headingY, 38, accuracy: 1)
            XCTAssertEqual(app.staticTexts["MORE"].frame.midY - headingY, 273, accuracy: 5)
            XCTAssertEqual(connectors.frame.midY - app.staticTexts["MORE"].frame.midY, 38, accuracy: 1)
            XCTAssertEqual(app.staticTexts["SIDE CHATS"].frame.midY - connectors.frame.midY, 190, accuracy: 5)
        }
    }

    @MainActor func testProductionRootChatOptionsAfterCloseAndReopen() {
        let app = XCUIApplication()
        for attempt in 0..<4 {
            app.launch()
            let options = app.buttons["Chat options"]
            appear(options, "Chat options after app launch \(attempt + 1)")
            XCTAssertTrue(options.isHittable)
            options.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            appear(app.buttons["New Chat"], "Chat options menu after app launch \(attempt + 1)")
            app.terminate()
        }
    }

    @MainActor func testChatOptionsRemainUsableAcrossNavigationAndResume() {
        let app = XCUIApplication()
        app.launchArguments = ["-offlineChromeFixture"]
        app.launch()
        let options = app.buttons["Chat options"]
        func checkOptions(_ stage: String) {
            appear(options, "Chat options \(stage)")
            XCTAssertTrue(options.isHittable, "Chat options must be tappable \(stage)")
            options.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            appear(app.buttons["New Chat"], "Menu opens \(stage)")
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            XCTAssertTrue(app.buttons["New Chat"].waitForNonExistence(timeout: 3))
        }
        checkOptions("on launch")
        let message = app.staticTexts["This is a demo conversation."]
        appear(message, "Conversation message")
        message.press(forDuration: 1.0)
        appear(app.buttons["More reactions"], "Message actions")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.6)).tap()
        XCTAssertTrue(app.buttons["More reactions"].waitForNonExistence(timeout: 3))
        checkOptions("after closing message actions")
        app.buttons["Menu"].tap()
        app.buttons["Feed"].firstMatch.tap()
        app.buttons["Menu"].tap()
        app.buttons["Main chat"].firstMatch.tap()
        checkOptions("after switching tabs")
        XCUIDevice.shared.press(.home)
        app.activate()
        checkOptions("after returning to the app")
        app.terminate()
        app.launch()
        checkOptions("after relaunch")
    }

    @MainActor func testChatHeaderControlsSurviveSidebarAndRelaunch() {
        let app = XCUIApplication()
        app.launchArguments = ["-offlineChromeFixture"]
        let menu = app.buttons["Menu"]
        let options = app.buttons["Chat options"]
        let sidebarHeading = app.staticTexts["TABS"]
        for launch in 0..<2 {
            app.launch()
            appear(menu, "Sidebar button on launch \(launch + 1)")
            appear(options, "Chat options on launch \(launch + 1)")
            XCTAssertTrue(options.isHittable)
            menu.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            XCTAssertTrue(sidebarHeading.waitForExistence(timeout: 3))
            XCTAssertTrue(sidebarHeading.isHittable, "Sidebar must be in front and tappable after pressing Menu")
            XCTAssertLessThan(sidebarHeading.frame.midX, app.windows.firstMatch.frame.midX)
            app.buttons["Connectors"].firstMatch.tap()
            XCTAssertTrue(app.textFields["Search connectors"].waitForExistence(timeout: 3))
            app.buttons["Back"].tap()
            XCTAssertTrue(app.textFields["Search connectors"].waitForNonExistence(timeout: 3))
            app.terminate()
        }
        app.launch()
        appear(options, "Chat options after closing and reopening twice")
        options.tap()
        appear(app.buttons["New Chat"], "Native menu opens after relaunch")
    }

    func testNativeMenuSitsBesideTheRealChatHeader() {
        let app = XCUIApplication()
        app.launchArguments = ["-offlineChromeFixture"]
        app.launch()
        let options = app.buttons["Chat options"]
        let sidebar = app.buttons["Menu"]
        appear(options, "Native toolbar menu")
        appear(sidebar, "Chat sidebar button")
        XCTAssertEqual(options.frame.midY, sidebar.frame.midY, accuracy: 18)
        XCTAssertGreaterThan(options.frame.midX, app.windows.firstMatch.frame.midX)
        XCTAssertGreaterThan(composerTop(app), app.windows.firstMatch.frame.height * 0.65)
        options.tap()
        appear(app.buttons["New Chat"], "New Chat option")
        XCTAssertTrue(app.buttons["Archive Chat"].exists)
        XCTAssertTrue(app.buttons["Delete Chat"].exists)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Native Chat Options"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    func testRealModelPickerPresentsBeforeCatalogAndCanBeReopened() {
        let app = XCUIApplication()
        app.launchArguments = ["-offlineChromeFixture", "-modelPickerFixture"]
        app.launch()
        let menu = app.buttons["Chat options"]
        appear(menu, "Real chat toolbar menu")
        for _ in 0..<2 {
            menu.tap()
            let item = app.buttons["Change Model"]
            appear(item, "Change Model menu item")
            item.tap()
            let page = app.navigationBars["Change Model"]
            XCTAssertTrue(page.waitForExistence(timeout: 3), "MODEL-SHEET-01: no picker page before the deliberately slow 20-second catalog. Present the page from one item state, independent of host I/O.")
            XCTAssertTrue(app.descendants(matching: .any)["modelPicker.loading"].firstMatch.waitForExistence(timeout: 2), "Picker shell must show loading instead of a blank page.")
            let done = app.buttons["Done"]
            XCTAssertTrue(done.exists && done.isEnabled, "Loading must not trap the user in the sheet.")
            done.tap()
            XCTAssertTrue(page.waitForNonExistence(timeout: 3), "Cancel/dismiss must not wait for the catalog request.")
            appear(menu, "Chat menu after cancelling model load")
        }
    }

    func testRealModelPickerShowsRecoverableFailure() {
        let app = XCUIApplication()
        app.launchArguments = ["-offlineChromeFixture", "-modelPickerFixture", "-modelPickerFixtureFailure"]
        app.launch()
        let menu = app.buttons["Chat options"]
        appear(menu, "Real chat toolbar menu")
        menu.tap()
        let item = app.buttons["Change Model"]
        appear(item, "Change Model menu item")
        item.tap()
        XCTAssertTrue(app.navigationBars["Change Model"].waitForExistence(timeout: 3), "MODEL-SHEET-02: failed catalog must not hide the entire sheet.")
        let error = app.staticTexts["modelPicker.error"]
        appear(error, "Recoverable catalog failure")
        let retry = app.buttons["Try Again"]
        appear(retry, "Retry control")
        XCTAssertTrue(retry.isEnabled)
        retry.tap()
        appear(error, "Retry failure remains readable")
        XCTAssertTrue(app.buttons["Done"].isEnabled)
        app.buttons["Done"].tap()
        XCTAssertTrue(app.navigationBars["Change Model"].waitForNonExistence(timeout: 3))
    }

    func testChatMenuFiltersModelsByProvider() {
        let app = XCUIApplication()
        app.launchArguments = ["-uiHarness", "YES", "-harnessPage", "header", "-harnessScenario", "chatMenu"]
        app.launch()
        let menu = app.buttons["Chat options"]
        appear(menu, "Chat options")
        menu.tap()
        let change = app.buttons["Change Model"]
        appear(change, "Change Model menu item")
        XCTAssertTrue(app.buttons["Compact Chat"].exists)
        XCTAssertTrue(app.buttons["New Chat"].exists)
        change.tap()
        appear(app.staticTexts["Claude Opus 4.7"], "Normalized Claude model")
        XCTAssertFalse(app.buttons["GPT 5.5"].exists)
        let provider = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Provider'")).firstMatch
        appear(provider, "Provider picker")
        provider.tap()
        let openAI = app.buttons["OpenAI"]
        appear(openAI, "OpenAI provider")
        openAI.tap()
        appear(app.buttons["GPT 5.5"], "Normalized OpenAI model")
        XCTAssertFalse(app.staticTexts["Claude Opus 4.7"].exists)
        app.buttons["GPT 5.5"].tap()
        XCTAssertTrue(app.navigationBars["Change Model"].waitForNonExistence(timeout: 5))
        menu.tap()
        app.buttons["Compact Chat"].tap()
        appear(app.staticTexts["Compact this conversation?"], "Compaction confirmation")
    }

    // MARK: Helpers

    @discardableResult
    private func launch(_ scenario: String, dark: Bool = false) -> XCUIApplication {
        XCUIDevice.shared.appearance = dark ? .dark : .light
        let app = XCUIApplication()
        app.launchArguments = ["-uiHarness", "YES", "-harnessPage", "conversation", "-harnessScenario", scenario]
        app.launch()
        return app
    }

    private func text(_ app: XCUIApplication, _ label: String) -> XCUIElement { app.staticTexts[label] }

    private func text(_ app: XCUIApplication, startingWith prefix: String) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", prefix)).firstMatch
    }

    private func appear(_ element: XCUIElement, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(element.waitForExistence(timeout: 20), "\(what) never appeared", file: file, line: line)
    }

    private func capture(_ app: XCUIApplication, _ name: String) {
        let screenshot = app.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        let folder = URL(fileURLWithPath: "/tmp/hermes-ui-shots", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? screenshot.pngRepresentation.write(to: folder.appendingPathComponent("\(name).png"))
    }

    private func screenWidth(_ app: XCUIApplication) -> CGFloat { app.windows.firstMatch.frame.width }

    /// Where the conversation ends and the composer begins.
    private func composerTop(_ app: XCUIApplication) -> CGFloat {
        let field = app.textFields.firstMatch.exists ? app.textFields.firstMatch : app.textViews.firstMatch
        return field.exists ? field.frame.minY - 14 : app.windows.firstMatch.frame.height - 160
    }

    /// The rows on screen between two heights, read from the pixels.
    private func rendered(_ app: XCUIApplication) -> [RenderedBlock] {
        RenderedBlock.find(in: app.screenshot(), pointWidth: screenWidth(app), from: 90, to: composerTop(app))
    }

    // MARK: Every state, in both appearances

    /// The screenshots the reference comparison is made from.
    @MainActor func testEveryScenarioLightAndDark() {
        for dark in [false, true] {
            for (scenario, last) in Self.scenarios {
                let app = launch(scenario, dark: dark)
                appear(text(app, startingWith: last), "\(scenario): its last line")
                sleep(1)
                capture(app, "\(scenario)-\(dark ? "dark" : "light")")
                app.terminate()
            }
        }
    }

    @MainActor func testReturnGeometry() {
        let app = launch("returning")
        appear(text(app, "Morning notes"), "first delta")
        let body = app.descendants(matching: .any)["Rendered body"]
        let initialHeight = body.frame.height
        app.buttons["Grow reply"].tap()
        let last = text(app, "End of schedule.")
        appear(last, "Markdown growth")
        capture(app, "growth")
        print("STREAM", text(app, "What is on today?").frame, text(app, "Morning notes").frame, last.frame)
        let row = app.descendants(matching: .any)["Allocated row 3"]
        XCTAssertTrue(row.exists)
        print("ALLOCATED", row.frame)
        continueAfterFailure = true
        XCTAssertLessThanOrEqual(row.frame.minY, body.frame.minY - 11)
        XCTAssertGreaterThanOrEqual(row.frame.maxY, body.frame.maxY + 11)
        XCTAssertGreaterThanOrEqual(row.frame.maxY, last.frame.maxY + 11)
        XCTAssertGreaterThan(last.frame.maxY - text(app, "Morning notes").frame.minY, initialHeight + 100)
        for index in 0..<3 {
            app.buttons["Switch chat"].tap()
            appear(text(app, "Other answer"), "second conversation")
            XCTAssertFalse(last.exists)
            XCTAssertTrue(app.buttons["Reconcile"].exists)
            app.buttons["Switch chat"].tap()
            appear(text(app, "The local train."), "short history")
            XCTAssertFalse(last.exists)
            app.buttons["Reconcile"].tap()
            appear(last, "full history")
            checkReturn(app, phase: "return-\(index)")
        }
        app.terminate()
        checkReturn(launch("coldReturn", dark: true), phase: "cold")
    }

    @MainActor private func checkReturn(_ app: XCUIApplication, phase: String) {
        appear(text(app, "The local train."), "following reply")
        capture(app, phase)
        let frames = (0..<6).map { app.descendants(matching: .any)["Allocated row \($0)"].frame }
        print("GEOMETRY \(phase) \(frames)")
        for (index, frame) in frames.enumerated() {
            XCTAssertGreaterThanOrEqual(frame.height, 43, "\(phase): empty bubble \(index)")
            if index > 0 {
                XCTAssertGreaterThanOrEqual(frame.minY - frames[index-1].maxY, 15, "\(phase): rows collide at \(index)")
            }
        }
        let first = app.descendants(matching: .any)["Rendered body"].frame
        let last = text(app, "End of schedule.").frame
        XCTAssertGreaterThanOrEqual(frames[3].maxY, first.maxY + 11)
        XCTAssertLessThanOrEqual(frames[3].minY, first.minY - 11)
        XCTAssertGreaterThanOrEqual(frames[3].maxY, last.maxY + 11)
        XCTAssertGreaterThan(last.maxY - first.minY, 200)
        XCTAssertLessThanOrEqual(frames[5].maxY, composerTop(app), "\(phase): reply behind composer")
        XCTAssertTrue(text(app, "The local train.").isHittable)
    }

    @MainActor private func snapshotDescendants(_ root: XCUIElementSnapshot) -> [XCUIElementSnapshot] {
        [root] + root.children.flatMap { snapshotDescendants($0) }
    }

    @MainActor func testKeyboardSubmissionAndSwipe() throws {
        let app = launch("keyboard")
        let tail = text(app, "Line 13")
        appear(tail, "initial bottom")
        let field = app.textFields.firstMatch.exists ? app.textFields.firstMatch : app.textViews.firstMatch
        let resting = field.frame.minY
        field.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        XCTAssertLessThan(field.frame.minY, resting - 100)
        XCTAssertLessThan(tail.frame.maxY, field.frame.minY)
        capture(app, "keyboard-open")
        field.typeText("Follow up")
        app.buttons["Send"].tap()
        let sent = text(app, "Follow up")
        appear(sent, "submitted row")
        // Send itself dismisses the keyboard. Do not tap the transcript to
        // force it away, or compare accessibility frames from different ticks.
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        XCTAssertEqual(field.frame.minY, resting, accuracy: 3)
        capture(app, "keyboard-closed")
        let snapshot = try app.snapshot()
        let texts = snapshotDescendants(snapshot).filter { $0.elementType == .staticText }
        guard let before = texts.first(where: { $0.label == "Line 13" }),
              let after = texts.first(where: { $0.label == "Follow up" }) else {
            return XCTFail("Missing a neighbor in the post-send frame")
        }
        XCTAssertGreaterThan(after.frame.minY, before.frame.maxY)
        XCTAssertLessThan(after.frame.maxY, field.frame.minY)
        XCTAssertTrue(sent.isHittable)
        tail.swipeRight()
        XCTAssertTrue(app.buttons["Cancel reply"].waitForExistence(timeout: 4))
    }

    @MainActor func testSendLongMessage() throws {
        let app = launch("keyboard")
        let field = app.textFields.firstMatch.exists ? app.textFields.firstMatch : app.textViews.firstMatch
        let resting = field.frame.minY
        field.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        let longText = "Follow up on this with a few more details so the answer is clear and complete"
        field.typeText(longText)
        XCTAssertGreaterThan(field.frame.height, 40, "the composer grew for the long text")
        app.buttons["Send"].tap()
        let sent = text(app, longText)
        appear(sent, "submitted long row")
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        XCTAssertEqual(field.frame.minY, resting, accuracy: 3)
        XCTAssertEqual(field.frame.height, 24, accuracy: 2, "the composer returned to its resting height")
        let dots = app.descendants(matching: .any)["Hermes is typing"].firstMatch
        XCTAssertTrue(dots.waitForExistence(timeout: 4))
        // Accessibility row frames include padding and can share an edge.
        XCTAssertLessThanOrEqual(text(app, "Line 13").frame.maxY, sent.frame.minY)
        XCTAssertLessThanOrEqual(sent.frame.maxY, dots.frame.minY)
        XCTAssertLessThan(dots.frame.maxY, field.frame.minY)
        XCTAssertTrue(sent.isHittable)
    }

    @MainActor func testManualScrollDuringGrowth() throws {
        let app = launch("reader")
        appear(text(app, "Morning notes"), "first delta")
        let list = app.collectionViews.firstMatch
        list.swipeDown(velocity: .slow)
        let jump = app.buttons["Scroll to bottom"]
        XCTAssertTrue(jump.waitForExistence(timeout: 5))
        let anchor = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Line '")).allElementsBoundByIndex
            .first { $0.frame.midY > 200 && $0.frame.midY < 450 }
        guard let label = anchor?.label else { return XCTFail("No visible reading anchor") }
        let y = text(app, label).frame.minY
        app.buttons["Grow reply"].tap()
        capture(app, "manual-reading")
        XCTAssertEqual(text(app, label).frame.minY, y, accuracy: 2)
        XCTAssertTrue(jump.isHittable)
        jump.tap()
        let last = text(app, "End of schedule.")
        appear(last, "end after explicit follow")
        XCTAssertLessThanOrEqual(last.frame.maxY, composerTop(app))
        XCTAssertTrue(last.isHittable)
    }

    // MARK: Geometry

    /// Short and long, his and Hermes's: one margin, one width rule, one rhythm.
    @MainActor func testBubblesShareOneGeometry() {
        for dark in [false, true] {
            let app = launch("messages", dark: dark)
            appear(text(app, startingWith: "Done. I put it"), "the last reply")
            sleep(1)
            let screen = screenWidth(app)
            let blocks = rendered(app)
            capture(app, "geometry-messages-\(dark ? "dark" : "light")")

            // Six messages, six bubbles: no empty one, no duplicate.
            XCTAssertEqual(blocks.count, 6, "expected six bubbles, found \(blocks.map(\.summary))")
            guard blocks.count == 6 else { return }
            let mine = [0, 2, 4], hers = [1, 3, 5]

            // The same margin on both sides, from the same metric: hers start 16 points
            // from the left edge, his end 16 points from the right.
            for index in hers { XCTAssertEqual(blocks[index].minX, 16, accuracy: 1, "her reply \(index) is off the margin: \(blocks[index].summary)") }
            for index in mine { XCTAssertEqual(blocks[index].maxX, screen - 16, accuracy: 1, "his message \(index) is off the margin: \(blocks[index].summary)") }

            // Wrapped at 85% of the row, never wider; the long ones do fill it.
            let limit = BubbleRule.width(in: screen - 32)
            for block in blocks { XCTAssertLessThanOrEqual(block.width, limit + 1, "wider than a bubble may be: \(block.summary)") }
            for index in [2, 3] { XCTAssertGreaterThan(blocks[index].width, limit - 60, "long bubble \(index) wraps far short of the limit") }

            // The reference sets a minimum height, not an exact height: text metrics
            // plus padding may produce a taller single-line bubble.
            XCTAssertGreaterThanOrEqual(blocks[0].height, 43, "a short message is below the minimum height")
            XCTAssertLessThan(blocks[0].height, 52, "a short message has excessive vertical space")
            XCTAssertEqual(blocks[4].height, blocks[0].height, accuracy: 1, "blank lines are left inside a bubble")

            // An even rhythm down the screen.
            let gaps = zip(blocks, blocks.dropFirst()).map { $1.minY - $0.maxY }
            let mean = gaps.reduce(0, +) / CGFloat(gaps.count)
            for gap in gaps { XCTAssertEqual(gap, mean, accuracy: 2, "uneven spacing: \(gaps)") }

            app.terminate()
        }
    }

    /// Cards and the bubble they came with hang from one edge and share one width.
    @MainActor func testAttachmentsShareTheBubbleEdge() {
        let app = launch("attachments")
        appear(text(app, "Please summarise these notes"), "his words")
        sleep(1)
        let screen = screenWidth(app)
        let blocks = rendered(app)
        capture(app, "geometry-attachments")
        XCTAssertEqual(blocks.count, 3, "a paste card, a file card and a bubble: \(blocks.map(\.summary))")
        for block in blocks { XCTAssertEqual(block.maxX, screen - 16, accuracy: 1, "off his edge: \(block.summary)") }
        if blocks.count == 3 {
            XCTAssertEqual(blocks[0].width, blocks[1].width, accuracy: 1, "the two cards differ in width")
        }
    }

    /// A picture is the picture: its own corners, its own edge, within its bounds, and it opens.
    @MainActor func testPicturesShareTheEdgeAndOpen() {
        let app = launch("images")
        appear(text(app, "All of these, please"), "his words")
        sleep(1)
        let screen = screenWidth(app)
        let blocks = rendered(app)
        capture(app, "geometry-images")
        // Whatever the top edge of the screen is fading out is not measured.
        let whole = blocks.filter { !$0.cutAtTop }
        XCTAssertGreaterThanOrEqual(whole.count, 3, "pictures, cards and a bubble: \(blocks.map(\.summary))")
        for block in whole {
            let hers = abs(block.minX - 16) <= 1, his = abs(block.maxX - (screen - 16)) <= 1
            XCTAssertTrue(hers || his, "on neither edge: \(block.summary)")
            XCTAssertLessThanOrEqual(block.width, BubbleRule.width(in: screen - 32) + 1, "wider than a bubble may be: \(block.summary)")
        }
        XCTAssertTrue(whole.contains { $0.maxX > screen - 17 && $0.width <= 262 && $0.height > 100 }, "no picture thumbnail on his edge: \(whole.map(\.summary))")

        let pictures = app.buttons.matching(identifier: "Image, wide.jpg")
        let visible = pictures.allElementsBoundByIndex.first(where: { $0.isHittable })
        XCTAssertNotNil(visible, "no visible wide picture")
        guard let visible else { return }
        visible.tap()
        let done = app.buttons["Done"]
        appear(done, "the viewer")
        sleep(1)
        capture(app, "images-viewer")
        done.tap()
        XCTAssertTrue(text(app, "All of these, please").waitForExistence(timeout: 5), "the conversation did not come back")
    }

    // MARK: What the conversation holds

    @MainActor func testReplayedFramesPaintOneReply() {
        let app = launch("replay")
        let reply = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'nice to meet you'"))
        appear(reply.firstMatch, "the reply")
        sleep(2)
        XCTAssertEqual(reply.count, 1, "a replayed frame painted a second reply")
        let blocks = rendered(app)
        XCTAssertEqual(blocks.count, 2, "his message and one reply: \(blocks.map(\.summary))")
    }

    @MainActor func testRemarksStayOutOfTheChat() {
        let app = launch("commentary")
        appear(text(app, startingWith: "The toggle is wired"), "the answer")
        sleep(2)
        XCTAssertFalse(text(app, startingWith: "BSD sed rejected").exists, "a progress remark is in the chat")
        XCTAssertFalse(text(app, startingWith: "The host has a process.list").exists, "a progress remark is in the chat")
        XCTAssertEqual(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'The toggle is wired'")).count, 1)
    }

    @MainActor func testUnfinishedTableWaits() {
        let app = launch("streaming")
        appear(text(app, "Here is where things stand."), "the intro")
        appear(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Ledger")).firstMatch, "the finished row")
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Markd")).firstMatch.exists, "a half-typed table row is on screen")
        XCTAssertFalse(app.buttons["conversation.table.expand"].exists)
    }

    // MARK: Keyboard and scrolling

    @MainActor private func composerField(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)["composer-message-field"].firstMatch
    }

    @MainActor private func pasteChip(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", "Pasted content")).firstMatch
    }

    @MainActor private func nativePaste(_ app: XCUIApplication, field: XCUIElement) {
        let keyboard = app.keyboards.firstMatch
        field.press(forDuration: 0.9)
        let menu = app.menuItems["Paste"]
        let button = app.buttons["Paste"]
        let paste = menu.waitForExistence(timeout: 3) ? menu : button
        appear(paste, "native Paste action after holding the composer")
        XCTAssertTrue(keyboard.exists, "Long press dismissed the keyboard")
        paste.tap()
        XCTAssertFalse(keyboard.waitForNonExistence(timeout: 1), "Paste dismissed the keyboard")
    }

    @MainActor func testComposerRetapPreservesKeyboard() {
        for dark in [false, true] {
            let app = launch("keyboard", dark: dark)
            let field = composerField(app)
            appear(field, "the composer field")
            field.tap()
            let keyboard = app.keyboards.firstMatch
            XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
            field.typeText("Draft for pasting")
            field.tap()
            XCTAssertFalse(keyboard.waitForNonExistence(timeout: 1), "Retapping the field dismissed its keyboard")
            field.typeText(" more")
            XCTAssertTrue((field.value as? String ?? "").contains("more"))
            let tail = text(app, "Line 11")
            appear(tail, "transcript outside composer")
            tail.tap()
            XCTAssertTrue(keyboard.waitForNonExistence(timeout: 5), "Tapping transcript should still dismiss keyboard")
            field.tap()
            XCTAssertTrue(keyboard.waitForExistence(timeout: 5), "The composer cannot regain focus")
            XCTAssertTrue((field.value as? String ?? "").contains("more"), "Draft lost on refocus")
            app.terminate()
        }
    }

    @MainActor func testExpandedComposerRetapsPreserveKeyboard() {
        for dark in [false, true] {
            let app = launch("keyboard", dark: dark)
            let field = composerField(app)
            appear(field, "the composer field")
            field.tap()
            let keyboard = app.keyboards.firstMatch
            appear(keyboard, "keyboard")
            field.typeText("First line\nSecond line\nThird line")
            XCTAssertGreaterThan(field.frame.height, 40, "Fixture must expand the composer")
            for y in [0.18, 0.5, 0.82] {
                field.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: CGFloat(y))).tap()
                XCTAssertFalse(keyboard.waitForNonExistence(timeout: 1), "Expanded composer tap at \(y) dismissed keyboard")
            }
            field.typeText("Z42")
            let value = field.value as? String ?? ""
            XCTAssertTrue(value.contains("Z42"), "The field stopped accepting edits")
            XCTAssertTrue(value.contains("First line"), "Original draft was lost")
            app.terminate()
        }
    }

    @MainActor func testComposerNativeShortPaste() {
        for dark in [false, true] {
            let app = launch("keyboardPasteShort", dark: dark)
            let field = composerField(app)
            appear(field, "the composer field")
            field.tap()
            appear(app.keyboards.firstMatch, "keyboard")
            field.tap()
            XCTAssertFalse(app.keyboards.firstMatch.waitForNonExistence(timeout: 1))
            nativePaste(app, field: field)
            XCTAssertEqual(field.value as? String, "Native paste fixture 42")
            XCTAssertFalse(pasteChip(app).exists, "Short paste became an attachment")
            app.terminate()
        }
    }

    @MainActor func testComposerNativeLongPasteAndRetap() {
        for dark in [false, true] {
            let app = launch("keyboardPasteLong", dark: dark)
            let field = composerField(app)
            appear(field, "the composer field")
            field.tap()
            appear(app.keyboards.firstMatch, "keyboard")
            nativePaste(app, field: field)
            appear(pasteChip(app), "long-paste attachment chip")
            XCTAssertFalse((field.value as? String ?? "").contains("Synthetic long paste fixture"), "Long paste stayed in the text field")
            field.tap()
            XCTAssertFalse(app.keyboards.firstMatch.waitForNonExistence(timeout: 1), "Retap after attachment changed composer height dismissed keyboard")
            field.typeText("Attachment draft")
            XCTAssertEqual(field.value as? String, "Attachment draft")
            XCTAssertTrue(pasteChip(app).exists, "Typing lost the attachment")
            app.terminate()
        }
    }

    @MainActor func testKeyboardLeavesTheLatestMessageVisible() {
        let app = launch("messages")
        let last = text(app, startingWith: "Done. I put it")
        appear(last, "the last reply")
        let field = app.textFields.firstMatch.exists ? app.textFields.firstMatch : app.textViews.firstMatch
        appear(field, "the composer")
        field.tap()
        let keyboard = app.keyboards.firstMatch
        appear(keyboard, "the keyboard")
        sleep(1)
        XCTAssertLessThanOrEqual(last.frame.maxY, keyboard.frame.minY, "the keyboard covers the latest message")
        XCTAssertTrue(last.isHittable, "the latest message is not reachable with the keyboard up")
        capture(app, "keyboard-messages")
    }

    @MainActor func testScrollingBackAndReturning() {
        let app = launch("markdown")
        let last = text(app, "That is all of it.")
        appear(last, "the end of the reply")
        app.swipeDown(velocity: .fast); app.swipeDown(velocity: .fast)
        let back = app.buttons["Scroll to bottom"]
        appear(back, "the way back")
        capture(app, "scrolled-up-markdown")
        back.tap()
        XCTAssertTrue(last.waitForExistence(timeout: 5))
        sleep(1)
        XCTAssertTrue(last.isHittable, "did not return to the latest message")
    }
}

// MARK: - Reading the picture

/// The reference design's bubble rule, written out again here on purpose: the test must not
/// import the code it checks.
private enum BubbleRule {
    static func width(in row: CGFloat) -> CGFloat { min((row * 0.85).rounded(.down), 540) }
}

/// A run of rows of the screen that differ from the page: one bubble, card or
/// picture, in points.
private struct RenderedBlock {
    let minX: CGFloat, maxX: CGFloat, minY: CGFloat, maxY: CGFloat
    var width: CGFloat { maxX - minX }
    var height: CGFloat { maxY - minY }
    /// Starts at the first row read: the screen's top edge may be fading it out.
    var cutAtTop = false
    var summary: String { String(format: "x %.0f–%.0f y %.0f–%.0f", minX, maxX, minY, maxY) }

    /// Reads the screenshot row by row. The page colour is taken from the
    /// margin of each row, so a gradient behind the conversation does not
    /// count as content; anything darker or lighter than it by a visible
    /// amount does. Blocks shorter than 40 points (a timestamp, a hairline)
    /// are not bubbles.
    static func find(in screenshot: XCUIScreenshot, pointWidth: CGFloat, from top: CGFloat, to bottom: CGFloat) -> [RenderedBlock] {
        guard let image = screenshot.image.cgImage, pointWidth > 0 else { return [] }
        let width = image.width, height = image.height
        let scale = CGFloat(width) / pointWidth
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return [] }

        let first = max(0, Int(top * scale)), last = min(height - 1, Int(bottom * scale))
        guard first < last else { return [] }
        let inset = Int(6 * scale), edge = Int(8 * scale)
        var extents: [(y: Int, minX: Int, maxX: Int)] = []
        for y in first ... last {
            let row = y * width * 4
            let bg = (Int(pixels[row + 3 * 4]), Int(pixels[row + 3 * 4 + 1]), Int(pixels[row + 3 * 4 + 2]))
            var lo = Int.max, hi = -1
            var x = inset
            while x < width - edge {
                let p = row + x * 4
                let difference = abs(Int(pixels[p]) - bg.0) + abs(Int(pixels[p + 1]) - bg.1) + abs(Int(pixels[p + 2]) - bg.2)
                if difference > 16 { lo = min(lo, x); hi = max(hi, x) }
                x += 1
            }
            if hi >= 0 { extents.append((y, lo, hi)) }
        }

        var blocks: [RenderedBlock] = []
        var run: [(y: Int, minX: Int, maxX: Int)] = []
        func close() {
            guard let a = run.first, let b = run.last else { return }
            let block = RenderedBlock(minX: CGFloat(run.map(\.minX).min()!) / scale, maxX: (CGFloat(run.map(\.maxX).max()!) + 1) / scale,
                                      minY: CGFloat(a.y) / scale, maxY: (CGFloat(b.y) + 1) / scale, cutAtTop: a.y == first)
            if block.height >= 40 { blocks.append(block) }
            run = []
        }
        let join = Int(2 * scale)
        for extent in extents {
            if let previous = run.last, extent.y - previous.y > join { close() }
            run.append(extent)
        }
        close()
        return blocks
    }
}
