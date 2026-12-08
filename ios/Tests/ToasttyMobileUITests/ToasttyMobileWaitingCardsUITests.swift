import XCTest

/// The coordinator's cards that wait for the user, as rows between the chat
/// and its message field.
///
/// Failure modes covered: a card that the phone has not loaded and that gets
/// no row; an arrow that moves when its card opens, so that a second tap
/// reaches one of the card's buttons; rows that stay high, or a card that
/// stays open, while the keyboard is up; a chat that leaves its end, or that
/// moves under a reader who scrolled up, when the rows change height; an
/// answered card that goes at once, or never; a height that does not survive a
/// relaunch.
@MainActor
final class ToasttyMobileWaitingCardsUITests: XCTestCase {
    override func setUp() async throws {
        continueAfterFailure = false
    }

    private static let rows = ["lock", "alerts", "setup", "quiet", "jobs", "google", "live", "fresh"]

    func testEachCardThatWaitsIsARowAndTheRowsTakeWhatTheyNeed() {
        for count in [0, 1, 3, 8] {
            // The phone has loaded the newest card's message alone.
            let app = launch(cards: count, loaded: min(1, count))
            if count == 0 {
                XCTAssertFalse(area(app).exists)
            } else {
                XCTAssertTrue(row(Self.rows[0], in: app).waitForExistence(timeout: 5))
                XCTAssertEqual(area(app).label, count == 1 ? "1 card waits for you" : "\(count) cards wait for you")
                // The oldest card is nearest to the message field.
                XCTAssertEqual(row(Self.rows[0], in: app).frame.height, 40, accuracy: 0.5)
                XCTAssertLessThan(
                    app.textViews["toastty-mobile-composer-input"].frame.minY - row(Self.rows[0], in: app).frame.maxY, 30
                )
                if count == 3 {
                    XCTAssertLessThan(row("setup", in: app).frame.minY, row("alerts", in: app).frame.minY)
                    XCTAssertEqual(
                        row("lock", in: app).frame.maxY - row("setup", in: app).frame.minY, 3 * 41 - 1, accuracy: 1
                    )
                }
                // Four rows fit; the others need a scroll.
                if count == 8 { XCTAssertEqual(height(app), 14 + 12 + 4 * 41, accuracy: 1) }
                XCTAssertTrue(isAtTheChatsEnd(app))
            }
            attachScreenshot(named: "waiting-cards-\(count)", of: app)
            app.terminate()
        }
    }

    func testTheSameArrowOpensAndClosesACardInTheSamePlace() {
        let app = launch(cards: 8, loaded: 2)
        for id in Self.rows.prefix(3) {
            let row = row(id, in: app)
            XCTAssertTrue(row.waitForExistence(timeout: 5))
            let place = row.frame
            let arrow = row.coordinate(withNormalizedOffset: CGVector(dx: 0.96, dy: 0.5))
            arrow.tap()
            let card = app.descendants(matching: .any)["toastty-waiting-card-open"]
            XCTAssertTrue(card.waitForExistence(timeout: 3))
            XCTAssertEqual(row.frame.minY, place.minY, accuracy: 1, "The arrow of \(id) stays where it is")
            XCTAssertEqual(card.frame.maxY, row.frame.minY, accuracy: 1)
            XCTAssertGreaterThan(card.frame.minY, app.navigationBars.firstMatch.frame.maxY)
            attachScreenshot(named: "waiting-card-open-\(id)", of: app)
            row.coordinate(withNormalizedOffset: CGVector(dx: 0.96, dy: 0.5)).tap()
            XCTAssertTrue(card.waitForNonExistence(timeout: 3))
            XCTAssertEqual(row.frame.minY, place.minY, accuracy: 1)
            XCTAssertEqual(app.alerts.count, 0, "No tap reached a card's button")
        }
        XCTAssertTrue(isAtTheChatsEnd(app))
    }

    /// In rows that the user scrolled to the newest cards, an arrow also keeps
    /// its place, and the rows are where they were when the card closes.
    func testAScrolledRowOpensAndClosesInItsPlace() {
        let app = launch(cards: 8, loaded: 1)
        let quiet = row("quiet", in: app)
        XCTAssertTrue(quiet.waitForExistence(timeout: 5))
        XCTAssertEqual(divider(app).value as? String, "4 more")
        let lowest = row("lock", in: app).frame
        quiet.press(forDuration: 0.05, thenDragTo: row("lock", in: app), withVelocity: .slow, thenHoldForDuration: 0.3)
        let place = quiet.frame
        XCTAssertGreaterThan(place.minY, lowest.minY - 42, "The rows scrolled")
        attachScreenshot(named: "waiting-cards-scrolled", of: app)
        let arrow = quiet.coordinate(withNormalizedOffset: CGVector(dx: 0.96, dy: 0.5))
        arrow.tap()
        let card = app.descendants(matching: .any)["toastty-waiting-card-open"]
        XCTAssertTrue(card.waitForExistence(timeout: 3))
        XCTAssertEqual(quiet.frame.minY, place.minY, accuracy: 1.5)
        attachScreenshot(named: "waiting-cards-scrolled-open", of: app)
        quiet.coordinate(withNormalizedOffset: CGVector(dx: 0.96, dy: 0.5)).tap()
        XCTAssertTrue(card.waitForNonExistence(timeout: 3))
        XCTAssertEqual(quiet.frame.minY, place.minY, accuracy: 1.5)
    }

    func testTheRowsAreOneLineWhileTheKeyboardIsUp() {
        let app = launch(cards: 3, loaded: 1)
        let lock = row("lock", in: app)
        XCTAssertTrue(lock.waitForExistence(timeout: 5))
        let height = height(app)
        attachScreenshot(named: "waiting-cards-before-the-keyboard", of: app)

        let field = app.textViews["toastty-mobile-composer-input"]
        field.tap()
        let summary = app.buttons["toastty-waiting-cards-summary"]
        XCTAssertTrue(summary.waitForExistence(timeout: 5))
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        XCTAssertEqual(summary.label, "3 cards wait for you")
        XCTAssertEqual(summary.frame.height, 40, accuracy: 1)
        XCTAssertFalse(lock.isHittable)
        XCTAssertTrue(wait { self.isAtTheChatsEnd(app) }, "\(String(describing: scrollMetrics(in: app)))")
        attachScreenshot(named: "waiting-cards-keyboard", of: app)

        // The line gives the rows back their room.
        summary.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        XCTAssertTrue(wait { lock.isHittable && summary.exists == false })
        XCTAssertTrue(wait { abs(self.height(app) - height) <= 1 })
        XCTAssertTrue(wait { self.isAtTheChatsEnd(app) }, "\(String(describing: scrollMetrics(in: app)))")

        // An open card comes back with the rows. Reply in it takes the field.
        lock.tap()
        let card = app.descendants(matching: .any)["toastty-waiting-card-open"]
        XCTAssertTrue(card.waitForExistence(timeout: 3))
        let reply = card.buttons["toastty-card-lock-reply"]
        reply.tap()
        XCTAssertTrue(summary.waitForExistence(timeout: 5))
        XCTAssertFalse(reply.isHittable)
        XCTAssertTrue(app.descendants(matching: .any)["toastty-mobile-composer-reply"].exists)
        attachScreenshot(named: "waiting-cards-reply", of: app)
        summary.tap()
        XCTAssertTrue(wait { reply.isHittable })
    }

    /// One card is one line as it is: it stays, and opens as the keyboard goes.
    func testASingleCardStaysWhileTheKeyboardIsUp() {
        let app = launch(cards: 1, loaded: 1)
        let lock = row("lock", in: app)
        XCTAssertTrue(lock.waitForExistence(timeout: 5))
        app.textViews["toastty-mobile-composer-input"].tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(wait { lock.isHittable && lock.frame.maxY < app.keyboards.firstMatch.frame.minY })
        XCTAssertFalse(app.buttons["toastty-waiting-cards-summary"].exists)
        lock.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.descendants(matching: .any)["toastty-waiting-card-open"].waitForExistence(timeout: 5))
    }

    /// The card's button answers for both places: the row and the card in the
    /// chat. The row stays for a moment and says what became of the card.
    func testAnAnsweredCardStaysAMomentAndClosesInBothPlaces() {
        let app = launch(cards: 6, loaded: 6)
        // The fixture Mac runs a Retry at once.
        let setup = row("setup", in: app)
        XCTAssertTrue(setup.waitForExistence(timeout: 5))
        setup.tap()
        let card = app.descendants(matching: .any)["toastty-waiting-card-open"]
        XCTAssertTrue(card.waitForExistence(timeout: 3))
        card.buttons["toastty-card-setup-retry"].tap()
        let answered = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Resolved'")).firstMatch
        XCTAssertTrue(answered.waitForExistence(timeout: 3))
        attachScreenshot(named: "waiting-card-answered", of: app)
        XCTAssertTrue(setup.waitForNonExistence(timeout: 4))
        XCTAssertEqual(area(app).label, "5 cards wait for you")
        XCTAssertFalse(app.buttons["toastty-card-setup-retry"].exists, "The card in the chat closed too")

        // Complete Task, which the phone asks before. The task leaves the
        // board, and its row still says how it ended.
        let google = row("google", in: app)
        google.tap()
        card.buttons["toastty-card-google-complete"].tap()
        app.alerts.firstMatch.buttons["Complete Task"].tap()
        XCTAssertTrue(google.waitForNonExistence(timeout: 5))
        XCTAssertEqual(area(app).label, "4 cards wait for you")
    }

    func testShowInChatScrollsToTheCard() {
        let app = launch(cards: 4, loaded: 3)
        // A message that the phone cannot load has no Show in chat.
        let lock = row("lock", in: app)
        XCTAssertTrue(lock.waitForExistence(timeout: 5))
        lock.tap()
        let card = app.descendants(matching: .any)["toastty-waiting-card-open"]
        XCTAssertTrue(card.waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["toastty-card-lock-show-in-chat"].exists)
        lock.tap()

        row("alerts", in: app).tap()
        let show = app.buttons["toastty-card-alerts-show-in-chat"]
        XCTAssertTrue(show.waitForExistence(timeout: 3))
        show.tap()
        XCTAssertTrue(card.waitForNonExistence(timeout: 3))
        let shown = app.descendants(matching: .any)["toastty-card-alerts"]
        XCTAssertTrue(wait {
            shown.exists && shown.frame.minY >= app.navigationBars.firstMatch.frame.maxY - 1
                && shown.frame.minY < self.area(app).frame.minY - 60
        }, "\(shown.frame)")
        attachScreenshot(named: "waiting-card-shown-in-chat", of: app)
    }

    /// A reader who scrolled up keeps their place: the text does not move when
    /// the rows change height or the keyboard comes and goes.
    func testTheTextStaysStillForAReaderWhoScrolledUp() throws {
        let app = launch(cards: 3, loaded: 1, environment: ["TOASTTY_MOBILE_FIXTURE_COORDINATOR_WAKE_TURNS": "60"])
        let lock = row("lock", in: app)
        XCTAssertTrue(lock.waitForExistence(timeout: 5))
        let closedHeight = height(app)
        let transcript = app.scrollViews["toastty-mobile-transcript"]
        let upper = transcript.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
        let lower = transcript.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.55))
        for _ in 0 ..< 3 { upper.press(forDuration: 0.05, thenDragTo: lower, withVelocity: .slow, thenHoldForDuration: 0.3) }
        XCTAssertTrue(app.buttons["toastty-mobile-transcript-jump-latest"].waitForExistence(timeout: 5))
        let start = try XCTUnwrap(visibleTop(app))
        func expectStill(_ step: String) {
            let stayedStill = wait {
                guard let top = self.visibleTop(app) else { return false }
                return abs(top - start) <= 1.5
            }
            XCTAssertTrue(stayedStill, "\(step): \(String(describing: visibleTop(app))), was \(start)")
        }
        let card = app.descendants(matching: .any)["toastty-waiting-card-open"]
        lock.tap()
        XCTAssertTrue(card.waitForExistence(timeout: 3))
        expectStill("a card opened")
        lock.tap()
        XCTAssertTrue(card.waitForNonExistence(timeout: 3))
        expectStill("it closed")
        app.textViews["toastty-mobile-composer-input"].tap()
        let keyboard = app.keyboards.firstMatch
        let summary = app.buttons["toastty-waiting-cards-summary"]
        XCTAssertTrue(summary.waitForExistence(timeout: 5))
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
        expectStill("the keyboard came")
        attachScreenshot(named: "waiting-cards-reader-keyboard", of: app)
        summary.tap()
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 5), "Tapping the summary dismisses the keyboard")
        XCTAssertTrue(summary.waitForNonExistence(timeout: 5), "The waiting rows replace the summary")
        XCTAssertTrue(wait { lock.isHittable })
        XCTAssertTrue(wait { abs(self.height(app) - closedHeight) <= 1 }, "The waiting rows return to their full height")
        expectStill("the keyboard went")
        attachScreenshot(named: "waiting-cards-reader-restored", of: app)
        lock.tap()
        XCTAssertTrue(card.waitForExistence(timeout: 3), "A restored row still opens its card")
        expectStill("a restored card opened")
    }

    func testTheDividerIsDraggedAndItsPlaceIsSaved() {
        var app = launch(cards: 8, loaded: 1)
        XCTAssertTrue(divider(app).waitForExistence(timeout: 5))
        let automatic = height(app)
        func drag(by distance: CGFloat) {
            let start = divider(app).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            start.press(
                forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: distance)), withVelocity: .slow,
                thenHoldForDuration: 0.2
            )
        }
        drag(by: -90)
        XCTAssertTrue(wait { self.height(app) > automatic + 60 })
        let dragged = height(app)
        attachScreenshot(named: "waiting-cards-dragged", of: app)

        app.terminate()
        app = launch(cards: 8, loaded: 1)
        XCTAssertTrue(wait { abs(self.height(app) - dragged) <= 1 })
        // Down to one line, and back to the automatic height.
        drag(by: 400)
        let summary = app.buttons["toastty-waiting-cards-summary"]
        XCTAssertTrue(summary.waitForExistence(timeout: 3))
        attachScreenshot(named: "waiting-cards-one-line", of: app)
        summary.tap()
        XCTAssertTrue(wait { abs(self.height(app) - automatic) <= 1 })
    }

    // MARK: - Support

    private func launch(cards: Int, loaded: Int, environment: [String: String] = [:]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment = [
            "TOASTTY_MOBILE_USE_FIXTURE": "1",
            "TOASTTY_MOBILE_FIXTURE_TASKS": "1",
            "TOASTTY_MOBILE_FIXTURE_COORDINATOR": "quiet",
            "TOASTTY_MOBILE_FIXTURE_SCROLL_TRACE": "1",
            "TOASTTY_MOBILE_FIXTURE_WAITING_CARDS": "\(cards)",
            "TOASTTY_MOBILE_FIXTURE_WAITING_CARDS_LOADED": "\(loaded)",
        ].merging(environment) { _, new in new }
        app.launch()
        app.tabBars.buttons["Coordinator"].tap()
        XCTAssertTrue(app.staticTexts["toastty-mobile-coordinator-title"].waitForExistence(timeout: 10))
        return app
    }

    private func area(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)["toastty-waiting-cards"]
    }

    private func divider(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)["toastty-waiting-cards-divider"]
    }

    /// The rows' height, with the divider and its touch area. The area's own
    /// frame also has what the rows scroll under the message field.
    private func height(_ app: XCUIApplication) -> CGFloat {
        row(Self.rows[0], in: app).frame.maxY - divider(app).frame.minY
    }

    private func row(_ id: String, in app: XCUIApplication) -> XCUIElement {
        app.buttons["toastty-waiting-row-\(id)"]
    }

    /// The transcript's latest scroll geometry.
    private func scrollMetrics(in app: XCUIApplication) -> [String: Double]? {
        let element = app.descendants(matching: .any)["toastty-mobile-transcript-scroll-metrics"]
        guard element.exists, let value = element.value as? String,
              let object = try? JSONSerialization.jsonObject(with: Data(value.utf8)) as? [String: Any]
        else { return nil }
        return object.compactMapValues { ($0 as? NSNumber)?.doubleValue }
    }

    private func isAtTheChatsEnd(_ app: XCUIApplication) -> Bool {
        guard let metrics = scrollMetrics(in: app), let content = metrics["contentHeight"], let bottom = metrics["visibleMaxY"]
        else { return false }
        return abs(content - bottom) <= 2
    }

    /// Where in the text the top of the screen is.
    private func visibleTop(_ app: XCUIApplication) -> Double? {
        guard let metrics = scrollMetrics(in: app), let bottom = metrics["visibleMaxY"], let height = metrics["visibleHeight"]
        else { return nil }
        return bottom - height
    }

    private func wait(timeout: TimeInterval = 5, for condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        } while Date() < deadline
        return condition()
    }

    private func attachScreenshot(named name: String, of app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
