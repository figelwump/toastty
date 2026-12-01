import UIKit
import XCTest

/// Uses distinct app processes, the app's own pairing restore and saved page,
/// and a simulated Mac behind the real session and conversation controllers.
@MainActor
final class ToasttyMobileCoordinatorReopenUITests: XCTestCase {
    private let workspaceID = "A1000000-0000-0000-0000-000000000001"
    private let savedReplySequence = 22
    private let newReplySequence = 23

    override func setUp() {
        continueAfterFailure = false
    }

    func testOptInAndColdReopenWhileTheMacIsUnreachable() {
        let app = fixtureApp()
        seed(app, enablePreview: false)
        app.terminate()

        launch(app, mac: "waiting")
        XCTAssertTrue(connecting(in: app).waitForExistence(timeout: 5))
        XCTAssertFalse(previewStatus(in: app).exists)
        attachScreenshot("01-cold-reopen-without-saved-page", app)
        app.terminate()

        seed(app, enablePreview: true, captureSetting: true)
        app.terminate()

        launch(app, mac: "waiting")
        assertReadOnlyPreview(in: app)
        XCTAssertTrue(previewStatus(in: app).label.hasPrefix("Reconnecting · Saved at "))
        XCTAssertTrue(previewRow(savedReplySequence, in: app).label.contains("The Mac suite passed"))
        XCTAssertFalse(connecting(in: app).exists)
        attachScreenshot("02-cold-reopen-saved-page", app)
        app.terminate()

        launch(app, mac: "disconnected")
        assertReadOnlyPreview(in: app)
        let retry = app.buttons["toastty-mobile-coordinator-preview-retry"]
        XCTAssertTrue(retry.waitForExistence(timeout: 8))
        XCTAssertTrue(previewStatus(in: app).label.hasPrefix("Mac unreachable · Saved at "))
        attachScreenshot("03-saved-page-mac-unreachable", app)
        retry.tap()
        XCTAssertTrue(retry.waitForExistence(timeout: 8))
        XCTAssertTrue(previewRow(savedReplySequence, in: app).label.contains("The Mac suite passed"))
        XCTAssertFalse(composer(in: app).exists)
    }

    func testColdWorkspaceLinkTakesPrecedenceOverTheSavedCoordinator() throws {
        let app = fixtureApp()
        seed(app, enablePreview: true)
        app.terminate()

        setMac("returns-on-foreground", in: app)
        let link = try XCTUnwrap(URL(string: "toastty-mobile-dev://workspace/\(workspaceID)"))
        app.open(link)
        XCTAssertTrue(connecting(in: app).waitForExistence(timeout: 5))
        XCTAssertFalse(previewStatus(in: app).exists)

        returnToForeground(app)
        XCTAssertTrue(element("toastty-mobile-workspace-detail", in: app).waitForExistence(timeout: 10))
        XCTAssertTrue(app.navigationBars["toastty"].exists)
        XCTAssertFalse(previewStatus(in: app).exists)
        attachScreenshot("04-cold-workspace-link-destination", app)
    }

    func testForegroundHandoffFollowsTheLiveEdgeOnce() {
        let app = fixtureApp()
        seed(app, enablePreview: true)
        app.terminate()

        launch(app, mac: "returns-on-foreground")
        assertReadOnlyPreview(in: app)
        XCTAssertTrue(previewRow(savedReplySequence, in: app).isHittable)
        attachScreenshot("05-handoff-at-latest-before", app)

        returnToForeground(app)
        assertLiveCoordinator(in: app)
        let fresh = liveRow(newReplySequence, in: app)
        XCTAssertTrue(waitUntilHittable(fresh))
        XCTAssertEqual(
            app.descendants(matching: .any)
                .matching(identifier: "toastty-mobile-transcript-row-\(savedReplySequence)").count,
            1
        )
        XCTAssertFalse(app.buttons["toastty-mobile-transcript-jump-latest"].exists)
        attachScreenshot("06-handoff-at-latest-after", app)
    }

    func testForegroundHandoffKeepsTheReadingOffsetAndJumpToLatest() throws {
        let app = fixtureApp()
        seed(app, enablePreview: true)
        app.terminate()

        launch(app, mac: "returns-on-foreground")
        assertReadOnlyPreview(in: app)
        let savedTranscript = element("toastty-mobile-coordinator-preview-transcript", in: app)
        XCTAssertTrue(waitUntilHittable(savedTranscript))
        savedTranscript.swipeDown(velocity: .slow)
        XCTAssertFalse(previewRow(savedReplySequence, in: app).isHittable)

        let viewport = savedTranscript.frame
        let savedRows = (1..<savedReplySequence).map { (sequence: $0, row: previewRow($0, in: app)) }
        let anchor = try XCTUnwrap(savedRows.first { $0.row.exists && $0.row.frame.intersects(viewport) })
        let savedOffset = anchor.row.frame.minY - viewport.minY
        attachScreenshot("07-handoff-reading-before", app)

        returnToForeground(app)
        assertLiveCoordinator(in: app)
        let liveTranscript = element("toastty-mobile-transcript", in: app)
        let liveAnchor = liveRow(anchor.sequence, in: app)
        let jump = app.buttons["toastty-mobile-transcript-jump-latest"]
        XCTAssertTrue(waitUntilHittable(jump))
        XCTAssertTrue(liveAnchor.exists)
        // The live scroll view extends behind the navigation bar.
        let liveTop = max(liveTranscript.frame.minY, app.navigationBars.firstMatch.frame.maxY)
        XCTAssertEqual(liveAnchor.frame.minY - liveTop, savedOffset, accuracy: 8)
        XCTAssertFalse(liveRow(newReplySequence, in: app).isHittable)
        attachScreenshot("08-handoff-reading-after", app)

        jump.tap()
        XCTAssertTrue(waitUntilHittable(liveRow(newReplySequence, in: app)))
        XCTAssertTrue(jump.waitForNonExistence(timeout: 5))
        attachScreenshot("09-handoff-jumped-to-latest", app)
    }

    func testForegroundWithdrawsSavedTextWhenTheMacRebuildsTheConversation() {
        let app = fixtureApp()
        seed(app, enablePreview: true)
        app.terminate()

        launch(app, mac: "rebuilt-on-foreground")
        assertReadOnlyPreview(in: app)
        XCTAssertTrue(previewRow(savedReplySequence, in: app).isHittable)
        attachScreenshot("10-rebuilt-conversation-before", app)

        returnToForeground(app)
        assertLiveCoordinator(in: app)
        let newRow = liveRow(1, in: app)
        XCTAssertTrue(waitUntilHittable(newRow))
        XCTAssertTrue(newRow.label.contains("The Mac rebuilt this conversation."))
        XCTAssertFalse(liveRow(savedReplySequence, in: app).exists)
        XCTAssertFalse(app.buttons["toastty-mobile-transcript-jump-latest"].exists)
        attachScreenshot("11-rebuilt-conversation-after", app)
    }

    func testColdLaunchRoutesAWaitingSharedDraftBeforeTheSavedCoordinator() {
        let app = fixtureApp()
        seed(app, enablePreview: true)
        app.terminate()

        app.launchEnvironment["TOASTTY_MOBILE_REOPEN_FIXTURE_SHARED_DRAFT"] = "1"
        launch(app, mac: "returns-on-foreground")
        XCTAssertTrue(connecting(in: app).waitForExistence(timeout: 5))
        XCTAssertFalse(previewStatus(in: app).exists)

        returnToForeground(app)
        let draft = app.textViews["toastty-mobile-new-task-text"]
        XCTAssertTrue(draft.waitForExistence(timeout: 10))
        XCTAssertEqual(draft.value as? String, "Toastty fixture page\nhttps://example.com/toastty")
        XCTAssertTrue(app.staticTexts["Shared screenshot.png"].exists)
        XCTAssertFalse(previewStatus(in: app).exists)
        attachScreenshot("12-cold-waiting-shared-draft", app)
    }

    private func fixtureApp() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["TOASTTY_MOBILE_REOPEN_FIXTURE_PAIRING"] = UUID().uuidString
        return app
    }

    private func setMac(_ mac: String, in app: XCUIApplication) {
        app.launchEnvironment["TOASTTY_MOBILE_REOPEN_FIXTURE"] = mac
    }

    private func launch(_ app: XCUIApplication, mac: String) {
        setMac(mac, in: app)
        app.launch()
    }

    private func seed(_ app: XCUIApplication, enablePreview: Bool, captureSetting: Bool = false) {
        launch(app, mac: "seed")
        let coordinator = app.tabBars.buttons["Coordinator"]
        XCTAssertTrue(coordinator.waitForExistence(timeout: 10))
        XCTAssertTrue(app.tabBars.buttons["Home"].isSelected)

        let settings = app.buttons["toastty-mobile-settings-button"]
        XCTAssertTrue(waitUntilHittable(settings))
        settings.tap()
        let saveHistory = app.switches["toastty-mobile-coordinator-preview-opt-in"]
        XCTAssertTrue(waitUntilHittable(saveHistory))
        XCTAssertEqual(saveHistory.value as? String, "0")
        if captureSetting { attachScreenshot("00-settings-coordinator-history-default-off", app) }
        if enablePreview {
            saveHistory.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
            let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == '1'"), object: saveHistory)
            XCTAssertEqual(XCTWaiter().wait(for: [enabled], timeout: 5), .completed)
        }
        app.buttons["toastty-mobile-settings-done"].tap()

        coordinator.tap()
        assertLiveCoordinator(in: app)
        XCTAssertTrue(waitUntilHittable(liveRow(savedReplySequence, in: app)))
        if enablePreview {
            // Let the production coalesced cache write finish before ending
            // the process. This test never creates or restores the file itself.
            RunLoop.current.run(until: Date().addingTimeInterval(1))
        }
    }

    private func returnToForeground(_ app: XCUIApplication) {
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(
            app.wait(for: .runningBackground, timeout: 5)
                || app.wait(for: .runningBackgroundSuspended, timeout: 5)
        )
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5))
    }

    private func assertReadOnlyPreview(in app: XCUIApplication) {
        guard previewStatus(in: app).waitForExistence(timeout: 8) else {
            let tree = XCTAttachment(string: app.debugDescription)
            tree.name = "Accessibility tree on saved page lookup"
            add(tree)
            attachScreenshot("missing-saved-status", app)
            XCTFail("The saved Coordinator status was unavailable")
            return
        }
        XCTAssertEqual(
            app.staticTexts["toastty-mobile-coordinator-preview-read-only"].label,
            "Read-only until your Mac confirms this chat"
        )
        XCTAssertFalse(composer(in: app).exists)
        XCTAssertFalse(app.tabBars.firstMatch.exists)
    }

    private func assertLiveCoordinator(in app: XCUIApplication) {
        XCTAssertTrue(app.staticTexts["toastty-mobile-coordinator-title"].waitForExistence(timeout: 10))
        XCTAssertTrue(waitUntilHittable(composer(in: app)))
        XCTAssertFalse(previewStatus(in: app).exists)
    }

    private func composer(in app: XCUIApplication) -> XCUIElement {
        element("toastty-mobile-composer-input", in: app)
    }

    private func connecting(in app: XCUIApplication) -> XCUIElement {
        element("toastty-mobile-session-connecting", in: app)
    }

    private func previewStatus(in app: XCUIApplication) -> XCUIElement {
        app.staticTexts["toastty-mobile-coordinator-preview-status"]
    }

    private func previewRow(_ sequence: Int, in app: XCUIApplication) -> XCUIElement {
        element("toastty-mobile-coordinator-preview-row-\(sequence)", in: app)
    }

    private func liveRow(_ sequence: Int, in app: XCUIApplication) -> XCUIElement {
        element("toastty-mobile-transcript-row-\(sequence)", in: app)
    }

    private func element(_ id: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    private func waitUntilHittable(_ element: XCUIElement) -> Bool {
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true AND hittable == true"), object: element
        )
        return XCTWaiter().wait(for: [expectation], timeout: 5) == .completed
    }

    private func attachScreenshot(_ name: String, _ app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "coordinator-reopen-\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
