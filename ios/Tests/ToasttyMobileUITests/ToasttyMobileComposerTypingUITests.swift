import XCTest

@MainActor
final class ToasttyMobileComposerTypingUITests: XCTestCase {
    func testOnscreenTypingPreservesRecordedDraftAcrossLineGrowth() {
        let app = XCUIApplication()
        app.launchEnvironment["TOASTTY_MOBILE_USE_FIXTURE"] = "1"
        app.launchEnvironment["TOASTTY_MOBILE_FIXTURE_SCENARIO"] = "gated-send"
        app.launch()
        let home = app.descendants(matching: .any)["toastty-mobile-home"]
        XCTAssertTrue(home.waitForExistence(timeout: 10))
        let session = app.buttons["toastty-mobile-grouped-card-B1000000-0000-0000-0000-000000000007"]
        for _ in 0..<12 where !session.isHittable { home.swipeUp() }
        XCTAssertTrue(session.isHittable)
        session.tap()
        let input = app.descendants(matching: .any)["toastty-mobile-composer-input"]
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        input.tap()
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
        var expected = "Here’s another thought taking a step back here what if we used open claw for the coordinator. And the idea is "
        app.typeText(expected)
        let initialHeight = input.frame.height
        for character in "that this would keep the words in order " {
            let label = character == " " ? "space" : String(character)
            let lowercaseKey = keyboard.keys[label]
            let key = lowercaseKey.exists ? lowercaseKey : keyboard.keys[label.uppercased()]
            XCTAssertTrue(key.exists)
            key.tap()
            expected.append(character)
            // UIKit includes inline predictions in the accessibility value;
            // compare the typed prefix until a space commits the whole word.
            XCTAssertTrue((input.value as? String)?.lowercased().hasPrefix(expected.lowercased()) == true,
                           "Typing \(character) must retain the insertion point across a wrap")
            if character == " " {
                XCTAssertEqual((input.value as? String)?.lowercased(), expected.lowercased())
            }
        }
        XCTAssertGreaterThan(input.frame.height, initialHeight)
    }

    func testOnscreenKeyboardTapsPreserveWordOrderAcrossFirstWrap() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["TOASTTY_MOBILE_USE_FIXTURE"] = "1"
        app.launchEnvironment["TOASTTY_MOBILE_FIXTURE_SCENARIO"] = "gated-send"
        // The keyboard can preview extra words or replace a word on Space.
        // Check the literal taps through the wrap with both features disabled.
        app.launchEnvironment["TOASTTY_MOBILE_FIXTURE_LITERAL_COMPOSER_TYPING"] = "1"
        app.launch()
        let home = app.descendants(matching: .any)["toastty-mobile-home"]
        XCTAssertTrue(home.waitForExistence(timeout: 10))
        let session = app.buttons["toastty-mobile-grouped-card-B1000000-0000-0000-0000-000000000007"]
        for _ in 0..<12 where !session.isHittable { home.swipeUp() }
        XCTAssertTrue(session.isHittable)
        session.tap()
        let input = app.descendants(matching: .any)["toastty-mobile-composer-input"]
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        input.tap()
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
        let initialHeight = input.frame.height
        var expected = ""
        for word in "this is a normal message with several words on the second line".split(separator: " ") {
            for character in word {
                let lowercaseKey = keyboard.keys[String(character)]
                let key = lowercaseKey.exists ? lowercaseKey : keyboard.keys[String(character).uppercased()]
                XCTAssertTrue(key.exists, "Expected the standard keyboard key for \(character)")
                key.tap()
            }
            keyboard.keys["space"].tap()
            expected += word + " "
            let committedWord = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "value ==[c] %@", expected),
                object: input
            )
            XCTAssertEqual(
                XCTWaiter.wait(for: [committedWord], timeout: 15), .completed,
                "After tapping Space, expected \(expected.debugDescription), found \(String(describing: input.value))"
            )
        }
        XCTAssertGreaterThan(input.frame.height, initialHeight, "The draft must cross a soft-wrap boundary")
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "composer-onscreen-key-taps-after-wrap"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// A keystroke updates the composer only. Each key used to run the
    /// app's root view, the conversation screen and the transcript again,
    /// and in a long chat that made typing slow. The app counts the
    /// transcript's body runs (`TOASTTY_MOBILE_FIXTURE_RENDER_COUNTS`).
    func testTypingDoesNotRunTheTranscriptAgainForEachKey() throws {
        let app = XCUIApplication()
        app.launchEnvironment["TOASTTY_MOBILE_USE_FIXTURE"] = "1"
        app.launchEnvironment["TOASTTY_MOBILE_FIXTURE_TASKS"] = "1"
        app.launchEnvironment["TOASTTY_MOBILE_FIXTURE_COORDINATOR"] = "working"
        app.launchEnvironment["TOASTTY_MOBILE_FIXTURE_RENDER_COUNTS"] = "1"
        app.launchArguments += ["-toastty-mobile-collapsed-project-cards", ""]
        app.launch()
        XCTAssertTrue(app.buttons["toastty-mobile-home-segment-all"].waitForExistence(timeout: 10))
        app.tabBars.buttons["Coordinator"].tap()
        let input = app.descendants(matching: .any)["toastty-mobile-composer-input"]
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        input.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        // The first key turns Stop into Send; count from the second.
        app.typeText("S")
        Thread.sleep(forTimeInterval: 1)
        let count = app.descendants(matching: .any)["toastty-mobile-fixture-transcript-body-count"]
        XCTAssertTrue(count.waitForExistence(timeout: 5))
        let before = try XCTUnwrap(Int(count.value as? String ?? ""))
        // One key at a time, so that each key gets its own update, and short
        // enough that the field does not grow a line.
        let keys = "hip it today"
        for key in keys {
            app.typeText(String(key))
            Thread.sleep(forTimeInterval: 0.1)
        }
        Thread.sleep(forTimeInterval: 1)
        let after = try XCTUnwrap(Int(count.value as? String ?? ""))
        // UIKit can add an inline prediction to the value after the last word.
        XCTAssertTrue((input.value as? String)?.lowercased().hasPrefix("ship it today") == true)
        XCTAssertLessThanOrEqual(after - before, 2, "\(keys.count) keys ran the transcript's body \(after - before) times")

        // Keys that change the search while the list of tasks to mention
        // shows update the list, not the transcript.
        app.typeText(" @")
        let mentions = app.descendants(matching: .any)["toastty-mobile-mention-list"]
        XCTAssertTrue(mentions.waitForExistence(timeout: 5))
        Thread.sleep(forTimeInterval: 1)
        let listOpen = try XCTUnwrap(Int(count.value as? String ?? ""))
        for key in "spl" {
            app.typeText(String(key))
            Thread.sleep(forTimeInterval: 0.1)
        }
        Thread.sleep(forTimeInterval: 1)
        XCTAssertTrue(mentions.exists)
        let listKeys = try XCTUnwrap(Int(count.value as? String ?? ""))
        XCTAssertLessThanOrEqual(listKeys - listOpen, 1, "3 keys with the list open ran the transcript's body \(listKeys - listOpen) times")
        for _ in 0..<4 { app.typeText(XCUIKeyboardKey.delete.rawValue) }
        XCTAssertTrue(mentions.waitForNonExistence(timeout: 5))

        // The app keeps the draft, not the composer: it is still there after
        // another tab shows. A slow drag down the transcript drops the
        // keyboard, which covers the tab bar.
        let transcript = app.scrollViews["toastty-mobile-transcript"]
        transcript.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)).press(
            forDuration: 0.1,
            thenDragTo: transcript.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9)),
            withVelocity: .slow,
            thenHoldForDuration: 0.1
        )
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        app.tabBars.buttons["Home"].tap()
        XCTAssertTrue(app.buttons["toastty-mobile-home-segment-all"].waitForExistence(timeout: 5))
        app.tabBars.buttons["Coordinator"].tap()
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        XCTAssertTrue((input.value as? String)?.lowercased().hasPrefix("ship it today") == true)
    }

    func testTypingThroughFirstWrapAndContinuedLinesPreservesTextOrder() {
        let app = XCUIApplication()
        app.launchEnvironment["TOASTTY_MOBILE_USE_FIXTURE"] = "1"
        app.launchEnvironment["TOASTTY_MOBILE_FIXTURE_SCENARIO"] = "gated-send"
        app.launch()
        let home = app.descendants(matching: .any)["toastty-mobile-home"]
        XCTAssertTrue(home.waitForExistence(timeout: 10))
        let session = app.buttons["toastty-mobile-grouped-card-B1000000-0000-0000-0000-000000000007"]
        for _ in 0..<12 where !session.isHittable { home.swipeUp() }
        XCTAssertTrue(session.isHittable)
        session.tap()
        let input = app.descendants(matching: .any)["toastty-mobile-composer-input"]
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        input.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        var expected = ""
        for part in ["This is a message that grows", " past the first line and keeps", " each new word in its original order.",
                     " The second sentence continues across several more lines without moving the insertion point."] {
            app.typeText(part)
            expected += part
            XCTAssertEqual(input.value as? String, expected)
        }
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "composer-sustained-wrapped-typing"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    // MARK: - What the Mac sends while the user types

    /// The coordinator's chat, the Coordinator tab's own screen: a response
    /// and the turn's end leave the keyboard and the draft where the user
    /// had them. A field that was made again would drop the keyboard, which
    /// the keyboard log counts.
    func testTheKeyboardStaysWhileAResponseArrivesInTheCoordinatorsChat() {
        let app = launchIncomingFixture(taskSession: false)
        app.tabBars.buttons["Coordinator"].tap()
        assertTheKeyboardStaysWhileTheMacAnswers(in: app, name: "coordinator", expectsStableLayout: true)

        app.buttons["toastty-mobile-attachment-add"].tap()
        XCTAssertTrue(app.staticTexts["Update Toastty on your Mac to attach files."].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Mention a Task"].exists)
    }

    func testTypingThroughRepliesInALongCoordinatorChat() {
        let app = launchIncomingFixture(taskSession: false, wakeTurns: 40)
        app.tabBars.buttons["Coordinator"].tap()
        assertTheKeyboardStaysWhileTheMacAnswers(in: app, name: "long-coordinator", expectsStableLayout: true)
    }

    func testANewCoordinatorTurnKeepsTheReaderOnTheSameMessage() throws {
        // The four opening turns and 28 wakes put the next turn across
        // the layout boundary. The content offset alone can stay the same
        // while the paragraph at that offset changes.
        let app = launchIncomingFixture(taskSession: false, wakeTurns: 28, startsNewTurn: true)
        app.tabBars.buttons["Coordinator"].tap()
        let feed = app.scrollViews["toastty-mobile-transcript"].firstMatch
        XCTAssertTrue(feed.waitForExistence(timeout: 10))
        let upper = feed.coordinate(withNormalizedOffset: CGVector(dx: 0.42, dy: 0.29))
        let lower = feed.coordinate(withNormalizedOffset: CGVector(dx: 0.42, dy: 0.74))
        for _ in 0..<2 {
            upper.press(forDuration: 0.08, thenDragTo: lower, withVelocity: .slow, thenHoldForDuration: 0.25)
        }
        let jump = app.buttons["toastty-mobile-transcript-jump-latest"]
        XCTAssertTrue(jump.waitForExistence(timeout: 5))
        let viewport = feed.frame.insetBy(dx: 10, dy: 110)
        let paragraph = try XCTUnwrap(feed.textViews.allElementsBoundByIndex.first {
            $0.frame.intersects(viewport) && ($0.value as? String)?.hasPrefix("Wake ") == true
        })
        let text = try XCTUnwrap(paragraph.value as? String)
        let y = paragraph.frame.minY
        deliver("response", in: app)
        let same = feed.textViews.matching(NSPredicate(format: "value == %@", text)).firstMatch
        XCTAssertEqual(same.frame.minY, y, accuracy: 2)
        jump.tap()
        XCTAssertTrue(waitForTranscriptText("Incoming response 1", in: app))
    }

    /// The same in a task's session, under its task bar.
    func testTheKeyboardStaysWhileAResponseArrivesInATaskSession() {
        let app = launchIncomingFixture(taskSession: true)
        app.tabBars.buttons["Tasks"].tap()
        let row = app.buttons["toastty-subspace-row-A1000000-0000-0000-0000-000000000012"]
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
        XCTAssertTrue(app.descendants(matching: .any)["toastty-task-bar"].waitForExistence(timeout: 5))
        assertTheKeyboardStaysWhileTheMacAnswers(in: app, name: "task-session")
    }

    /// The agent works while the user types. A response arrives, then the
    /// last one with the turn's end, and the prompt stays closed until the
    /// Mac opens it, as the Mac holds a Claude prompt closed for a moment
    /// after a turn. Send waits for the prompt; typing does not.
    private func assertTheKeyboardStaysWhileTheMacAnswers(
        in app: XCUIApplication,
        name: String,
        expectsStableLayout: Bool = false
    ) {
        let input = app.descendants(matching: .any)["toastty-mobile-composer-input"]
        let keyboard = app.keyboards.firstMatch
        let send = app.buttons["toastty-mobile-composer-send"]
        let log = app.descendants(matching: .any)["toastty-mobile-fixture-keyboard-log"]
        XCTAssertTrue(input.waitForExistence(timeout: 10))
        input.tap()
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
        input.typeText("One ")
        XCTAssertEqual(input.value as? String, "One ")

        deliver("response", in: app)
        XCTAssertTrue(waitForTranscriptText("Incoming response 1", in: app))
        XCTAssertTrue(keyboard.exists, "A response took the keyboard")
        input.typeText("two ")
        XCTAssertEqual(input.value as? String, "One two ")
        let fieldBeforeLock = input.frame
        let transcriptHeightBeforeLock = expectsStableLayout ? visibleTranscriptHeight(in: app) : nil

        deliver("turn-end", in: app)
        XCTAssertTrue(waitForTranscriptText("Incoming response 2", in: app))
        let status = app.descendants(matching: .any)["toastty-mobile-composer-status"]
        XCTAssertTrue(status.waitForExistence(timeout: 5))
        XCTAssertTrue(status.label.contains("Input is not available"), status.label)
        if let transcriptHeightBeforeLock {
            XCTAssertEqual(input.frame.minY, fieldBeforeLock.minY, accuracy: 1)
            XCTAssertEqual(visibleTranscriptHeight(in: app), transcriptHeightBeforeLock, accuracy: 1)
        }
        XCTAssertFalse(send.isEnabled)
        XCTAssertTrue(keyboard.exists, "The turn's end took the keyboard")
        input.typeText("three ")
        XCTAssertEqual(input.value as? String, "One two three ")
        attachScreenshot(named: "\(name)-typing-while-the-prompt-is-closed", of: app)

        deliver("prompt-opens", in: app)
        XCTAssertTrue(status.waitForNonExistence(timeout: 5))
        if let transcriptHeightBeforeLock {
            XCTAssertEqual(input.frame.minY, fieldBeforeLock.minY, accuracy: 1)
            XCTAssertEqual(visibleTranscriptHeight(in: app), transcriptHeightBeforeLock, accuracy: 1)
        }
        XCTAssertTrue(send.isEnabled)
        XCTAssertTrue(keyboard.exists, "The prompt's opening took the keyboard")
        input.typeText("four ")
        XCTAssertEqual(input.value as? String, "One two three four ")
        XCTAssertEqual(log.value as? String, "0", "The keyboard went down: \(log.label)")
        attachScreenshot(named: "\(name)-after-the-prompt-opens", of: app)
    }

    private func visibleTranscriptHeight(in app: XCUIApplication) -> Double {
        let element = app.descendants(matching: .any)["toastty-mobile-transcript-scroll-metrics"]
        guard let value = element.value as? String,
              let metrics = try? JSONSerialization.jsonObject(with: Data(value.utf8)) as? [String: Any],
              let height = metrics["visibleHeight"] as? Double else {
            XCTFail("The transcript did not report its visible height")
            return 0
        }
        return height
    }

    private func launchIncomingFixture(
        taskSession: Bool, wakeTurns: Int = 0, startsNewTurn: Bool = false
    ) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["TOASTTY_MOBILE_USE_FIXTURE"] = "1"
        app.launchEnvironment["TOASTTY_MOBILE_FIXTURE_TASKS"] = "1"
        app.launchEnvironment["TOASTTY_MOBILE_FIXTURE_COORDINATOR"] = "working"
        app.launchEnvironment["TOASTTY_MOBILE_FIXTURE_INCOMING"] = "1"
        if startsNewTurn { app.launchEnvironment["TOASTTY_MOBILE_FIXTURE_INCOMING_NEW_TURN"] = "1" }
        if wakeTurns > 0 {
            app.launchEnvironment["TOASTTY_MOBILE_FIXTURE_COORDINATOR_WAKE_TURNS"] = String(wakeTurns)
            app.launchEnvironment["TOASTTY_MOBILE_FIXTURE_COORDINATOR_CHAT_READ"] = "unsupported"
        }
        if taskSession {
            app.launchEnvironment["TOASTTY_MOBILE_FIXTURE_TASK_SESSION_SEND"] = "1"
        } else {
            app.launchEnvironment["TOASTTY_MOBILE_FIXTURE_SCROLL_TRACE"] = "1"
        }
        app.launchArguments += ["-toastty-mobile-collapsed-project-cards", ""]
        app.launch()
        XCTAssertTrue(app.buttons["toastty-mobile-home-segment-all"].waitForExistence(timeout: 10))
        return app
    }

    /// Taps the fixture Mac's step and leaves time for a keyboard that
    /// would go down to do so.
    private func deliver(_ step: String, in app: XCUIApplication) {
        let button = app.buttons["toastty-mobile-fixture-incoming-\(step)"]
        XCTAssertTrue(button.waitForExistence(timeout: 5), step)
        button.tap()
        RunLoop.current.run(until: Date().addingTimeInterval(1))
    }

    /// A message shows as selectable text, whose value is the text, or as
    /// a label.
    private func waitForTranscriptText(_ text: String, in app: XCUIApplication) -> Bool {
        let asValue = app.textViews.matching(NSPredicate(format: "value CONTAINS %@", text)).firstMatch
        let asLabel = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
        let deadline = Date().addingTimeInterval(5)
        repeat {
            if asValue.exists || asLabel.exists { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        } while Date() < deadline
        return false
    }

    private func attachScreenshot(named name: String, of app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
