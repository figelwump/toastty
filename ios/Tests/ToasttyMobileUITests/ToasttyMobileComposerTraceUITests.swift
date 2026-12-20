import XCTest

@MainActor
final class ToasttyMobileComposerTraceUITests: XCTestCase {
    override func setUpWithError() throws { continueAfterFailure = false }

    func testTypingTraceExportOpensFilesOnlyInDiagnosticLaunch() {
        let app = launchFixture(traceEnabled: true)
        let home = app.descendants(matching: .any)["toastty-mobile-home"]
        let session = app.buttons["toastty-mobile-grouped-card-B1000000-0000-0000-0000-000000000007"]
        for _ in 0..<12 where !session.isHittable { home.swipeUp() }
        XCTAssertTrue(session.isHittable)
        session.tap()
        let input = app.descendants(matching: .any)["toastty-mobile-composer-input"]
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        input.tap()
        app.typeText("This is filler text for a typing trace.")
        XCTAssertEqual(input.value as? String, "This is filler text for a typing trace.")
        let back = app.navigationBars.firstMatch.buttons.firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: 5))
        back.tap()
        openSettings(app)
        let export = app.buttons["toastty-mobile-save-typing-trace"]
        XCTAssertTrue(export.waitForExistence(timeout: 5))
        export.tap()
        // Save only this test's trace inside the disposable simulator.
        let save = app.buttons["Save"]
        let picker = XCTAttachment(screenshot: app.screenshot())
        picker.name = "typing-trace-files-picker"
        picker.lifetime = .keepAlways
        add(picker)
        XCTAssertTrue(save.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(save.isHittable)
        save.tap()
        XCTAssertTrue(save.waitForNonExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(export.waitForExistence(timeout: 5))
        XCTAssertFalse(app.alerts["Could not save typing trace"].exists)
    }

    func testNormalLaunchDoesNotOfferTypingTraceExport() {
        let app = launchFixture(traceEnabled: false)
        openSettings(app)
        XCTAssertFalse(app.buttons["toastty-mobile-save-typing-trace"].exists)
    }

    #if DEBUG
    func testPerformanceTraceStartsStopsAndExportsOnlyOnRequest() {
        let app = launchFixture(traceEnabled: false)
        let start = app.buttons["toastty-mobile-start-performance-trace"]
        let stop = app.buttons["toastty-mobile-stop-performance-trace"]
        let export = app.buttons["toastty-mobile-save-performance-trace"]
        openSettings(app, control: start)
        XCTAssertFalse(export.exists)
        start.tap()
        XCTAssertTrue(stop.waitForExistence(timeout: 5))
        app.buttons["toastty-mobile-settings-done"].tap()
        openSettings(app, control: stop)
        stop.tap()
        XCTAssertTrue(export.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Save"].exists)
        export.tap()
        let save = app.buttons["Save"]
        XCTAssertTrue(save.waitForExistence(timeout: 10))
        save.tap()
        XCTAssertTrue(save.waitForNonExistence(timeout: 10))
        XCTAssertFalse(app.alerts["Could not save performance trace"].exists)
        XCTAssertTrue(export.waitForExistence(timeout: 5))
        app.buttons["toastty-mobile-discard-performance-trace"].tap()
        XCTAssertTrue(start.waitForExistence(timeout: 5))
        XCTAssertFalse(export.exists)
    }

    /// The steps that the person with the iPhone takes: start in Settings,
    /// type in a chat, lose the keyboard, and see that the trace caught it.
    func testKeyboardTraceCountsTheKeyboardClosingInAChat() {
        let app = launchFixture(traceEnabled: false)
        let start = app.buttons["toastty-mobile-start-keyboard-trace"]
        let stop = app.buttons["toastty-mobile-stop-keyboard-trace"]
        openSettings(app, control: start)
        start.tap()
        XCTAssertTrue(stop.waitForExistence(timeout: 5))
        app.buttons["toastty-mobile-settings-done"].tap()

        let home = app.descendants(matching: .any)["toastty-mobile-home"]
        let session = app.buttons["toastty-mobile-grouped-card-B1000000-0000-0000-0000-000000000007"]
        for _ in 0..<12 where !session.isHittable { home.swipeUp() }
        session.tap()
        let input = app.descendants(matching: .any)["toastty-mobile-composer-input"]
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        input.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        app.typeText("Filler text")
        let transcript = app.scrollViews["toastty-mobile-transcript"]
        transcript.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)).press(
            forDuration: 0.1,
            thenDragTo: transcript.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9)),
            withVelocity: .slow,
            thenHoldForDuration: 0.1
        )
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        app.navigationBars.firstMatch.buttons.firstMatch.tap()

        openSettings(app, control: stop)
        stop.tap()
        let summary = app.staticTexts["toastty-mobile-keyboard-trace-summary"]
        XCTAssertTrue(summary.waitForExistence(timeout: 5))
        XCTAssertEqual(summary.label, "The keyboard closed 1 time while recording.")
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH 'Also saved'")).firstMatch.exists)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "keyboard-trace-finished"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        app.buttons["toastty-mobile-discard-keyboard-trace"].tap()
        XCTAssertTrue(start.waitForExistence(timeout: 5))
    }
    #endif

    private func launchFixture(traceEnabled: Bool) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["TOASTTY_MOBILE_USE_FIXTURE"] = "1"
        app.launchEnvironment["TOASTTY_MOBILE_FIXTURE_SCENARIO"] = "gated-send"
        app.launchEnvironment["TOASTTY_MOBILE_COMPOSER_TRACE"] = traceEnabled ? "1" : "0"
        app.launch()
        XCTAssertTrue(app.descendants(matching: .any)["toastty-mobile-home"].waitForExistence(timeout: 10))
        return app
    }

    private func openSettings(_ app: XCUIApplication, control: XCUIElement? = nil) {
        let settings = app.buttons["toastty-mobile-settings-button"]
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        settings.tap()
        let export = control ?? app.buttons["toastty-mobile-save-typing-trace"]
        let list = app.descendants(matching: .any)["toastty-mobile-settings"]
        for _ in 0..<5 where !export.isHittable { list.swipeUp() }
    }
}
