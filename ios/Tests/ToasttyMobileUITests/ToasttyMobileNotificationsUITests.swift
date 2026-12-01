import UIKit
import XCTest

@MainActor
final class ToasttyMobileNotificationsUITests: XCTestCase {
    func testSettingsShowsRegistrationResponseAndCooldownDiagnostics() {
        let app = launch(mode: "diagnostics")
        XCTAssertTrue(app.buttons["toastty-mobile-settings-button"].waitForExistence(timeout: 8))
        app.buttons["toastty-mobile-settings-button"].tap()
        let toggle = app.switches["toastty-mobile-notifications-toggle"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        XCTAssertEqual(toggle.value as? String, "0")
        // SwiftUI exposes the full row as a switch. Tap the visible control,
        // then verify the intent changed before looking for setup events.
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        XCTAssertEqual(toggle.value as? String, "1")
        // Each diagnostic row combines its texts into one accessibility element.
        let detail = app.descendants(matching: .any)
            .matching(identifier: "toastty-mobile-diagnostic-push_rate_limited").firstMatch
        for _ in 0..<8 where !detail.isHittable { app.swipeUp() }
        capture(app, name: "Push verification diagnostics and cooldown")
        XCTAssertTrue(detail.waitForExistence(timeout: 5))
        XCTAssertTrue(detail.label.contains("Registration 1 this run"))
        XCTAssertTrue(detail.label.contains("HTTP 429"))
        XCTAssertTrue(detail.label.contains("Relay verification limit: device token"))
        XCTAssertTrue(detail.label.contains("Retry delay: 120s"))
    }

    func testContinueReturnsToHomeAndSettingsShowsPendingWithoutAnotherScreen() {
        let app = launch(mode: "intro")
        let intro = app.descendants(matching: .any)["toastty-mobile-notifications-introduction"].firstMatch
        XCTAssertTrue(intro.waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["Alerts include the session title. Titles pass through Toastty’s notification service and Apple."].exists)
        let preview = app.descendants(matching: .any)["toastty-mobile-notifications-preview"].firstMatch
        XCTAssertTrue(preview.exists)
        XCTAssertEqual(preview.label, "Example notification: Fix checkout bug, Ready")
        XCTAssertTrue(app.buttons["toastty-mobile-notifications-continue"].isHittable)
        XCTAssertTrue(app.buttons["toastty-mobile-notifications-not-now"].isHittable)
        XCTAssertTrue(app.staticTexts["You can change this later in Settings."].exists)
        capture(app, name: "Notification introduction")
        app.buttons["toastty-mobile-notifications-continue"].tap()
        XCTAssertTrue(intro.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["toastty-mobile-settings-button"].waitForExistence(timeout: 5))
        app.buttons["toastty-mobile-settings-button"].tap()
        XCTAssertTrue(app.switches["toastty-mobile-notifications-toggle"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.switches["toastty-mobile-notifications-toggle"].value as? String, "1")
        XCTAssertTrue(app.staticTexts["Enabling alerts. Keep Toastty open and connected to your Mac."].exists)
        capture(app, name: "Home after Allow and pending Settings")
    }

    func testNotNowIsRememberedAndSettingsStillOffersOneToggle() {
        let app = launch(mode: "intro")
        let intro = app.descendants(matching: .any)["toastty-mobile-notifications-introduction"].firstMatch
        let notNowButton = app.buttons["toastty-mobile-notifications-not-now"]
        XCTAssertTrue(notNowButton.waitForExistence(timeout: 8))
        notNowButton.coordinate(withNormalizedOffset: CGVector(dx: 0.08, dy: 0.5)).tap()
        XCTAssertTrue(intro.waitForNonExistence(timeout: 5))
        app.buttons["toastty-mobile-settings-button"].tap()
        let toggle = app.switches["toastty-mobile-notifications-toggle"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        XCTAssertEqual(toggle.value as? String, "0")
        app.buttons["toastty-mobile-settings-done"].tap()
        XCTAssertFalse(app.buttons["toastty-mobile-notifications-continue"].exists)
    }

    func testIntroductionPreviewAndActionsRemainReachableAtAccessibilityXXXL() {
        let app = launch(mode: "intro", preferredContentSizeCategory: .accessibilityExtraExtraExtraLarge)
        let intro = app.descendants(matching: .any)["toastty-mobile-notifications-introduction"].firstMatch
        XCTAssertTrue(intro.waitForExistence(timeout: 8))
        capture(app, name: "Notification introduction accessibility XXXL top")

        let preview = app.descendants(matching: .any)["toastty-mobile-notifications-preview"].firstMatch
        scrollTo(preview, in: app)
        XCTAssertEqual(preview.label, "Example notification: Fix checkout bug, Ready")
        capture(app, name: "Notification introduction accessibility XXXL preview")

        let continueButton = app.buttons["toastty-mobile-notifications-continue"]
        scrollTo(continueButton, in: app)
        XCTAssertTrue(continueButton.isHittable)
        let notNowButton = app.buttons["toastty-mobile-notifications-not-now"]
        scrollTo(notNowButton, in: app)
        XCTAssertTrue(notNowButton.isHittable)
        capture(app, name: "Notification introduction accessibility XXXL actions")
        notNowButton.tap()
        XCTAssertTrue(intro.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["toastty-mobile-settings-button"].waitForExistence(timeout: 5))
    }

    func testIntroductionActionsRemainReachableAtXXXL() {
        let app = launch(mode: "intro", preferredContentSizeCategory: .extraExtraExtraLarge)
        let intro = app.descendants(matching: .any)["toastty-mobile-notifications-introduction"].firstMatch
        XCTAssertTrue(intro.waitForExistence(timeout: 8))
        capture(app, name: "Notification introduction XXXL top")

        let continueButton = app.buttons["toastty-mobile-notifications-continue"]
        scrollTo(continueButton, in: app)
        XCTAssertTrue(continueButton.isHittable)
        let notNowButton = app.buttons["toastty-mobile-notifications-not-now"]
        scrollTo(notNowButton, in: app)
        XCTAssertTrue(notNowButton.isHittable)
        capture(app, name: "Notification introduction XXXL actions")
        notNowButton.tap()
        XCTAssertTrue(intro.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["toastty-mobile-settings-button"].waitForExistence(timeout: 5))
    }

    func testSetupErrorIsSmallAndProvidesRetryInHomeAndSettings() {
        let app = launch(mode: "error")
        XCTAssertTrue(app.descendants(matching: .any)["toastty-mobile-notifications-error"].firstMatch.waitForExistence(timeout: 8))
        capture(app, name: "Small setup error on Home")
        app.buttons["toastty-mobile-settings-button"].tap()
        XCTAssertTrue(app.switches["toastty-mobile-notifications-toggle"].waitForExistence(timeout: 5))
        for _ in 0..<4 {
            if app.buttons["toastty-mobile-notifications-retry"].exists { break }
            app.swipeUp()
        }
        XCTAssertTrue(app.buttons["toastty-mobile-notifications-retry"].waitForExistence(timeout: 5))
    }

    func testRepeatedlyMissedTestNotificationsSuggestReinstallingInHomeAndSettings() {
        let app = launch(mode: "missed-proofs")
        let hint = "This iPhone isn’t receiving Toastty’s test notifications. Delete and reinstall Toastty, then allow notifications."
        XCTAssertTrue(app.descendants(matching: .any)["toastty-mobile-notifications-error"].firstMatch.waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts[hint].exists)
        XCTAssertFalse(app.buttons["toastty-mobile-notifications-banner-retry"].exists)
        capture(app, name: "Reinstall hint on Home")
        app.buttons["toastty-mobile-settings-button"].tap()
        let status = app.staticTexts["toastty-mobile-notifications-status"]
        XCTAssertTrue(status.waitForExistence(timeout: 5))
        XCTAssertEqual(status.label, hint)
        capture(app, name: "Reinstall hint in Settings")
    }

    func testDisabledAlertsBeforeOptInShowAnOffBlockedToggleAndLinkToIOSSettings() {
        let app = launch(mode: "denied")
        XCTAssertTrue(app.buttons["toastty-mobile-settings-button"].waitForExistence(timeout: 8))
        app.buttons["toastty-mobile-settings-button"].tap()
        let toggle = app.switches["toastty-mobile-notifications-toggle"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        XCTAssertEqual(toggle.value as? String, "0")
        XCTAssertFalse(toggle.isEnabled)
        XCTAssertTrue(app.staticTexts["Alerts are off in iOS Settings."].exists)
        XCTAssertTrue(app.buttons["toastty-mobile-notifications-open-settings"].exists)
        capture(app, name: "Permission denied in Settings")
    }

    /// A Focus holds a production-down alert when iOS has Time Sensitive
    /// alerts off for Toastty, so Settings says so while alerts are on.
    func testTimeSensitiveOffShowsALineAndALinkToIOSSettings() {
        let app = launch(mode: "time-sensitive-off")
        XCTAssertTrue(app.buttons["toastty-mobile-settings-button"].waitForExistence(timeout: 8))
        app.buttons["toastty-mobile-settings-button"].tap()
        let toggle = app.switches["toastty-mobile-notifications-toggle"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        XCTAssertEqual(toggle.value as? String, "1")
        let line = app.staticTexts["toastty-mobile-notifications-time-sensitive-off"]
        XCTAssertTrue(line.waitForExistence(timeout: 5))
        XCTAssertEqual(line.label, "Time Sensitive is off for Toastty in iOS Settings. A Focus can hold a production-down alert.")
        XCTAssertTrue(app.buttons["toastty-mobile-notifications-time-sensitive-settings"].exists)
        capture(app, name: "Time Sensitive off in Settings")
    }

    private func launch(mode: String, preferredContentSizeCategory: UIContentSizeCategory? = nil) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment = ["TOASTTY_MOBILE_USE_FIXTURE": "1", "TOASTTY_MOBILE_FIXTURE_NOTIFICATIONS": mode]
        if let preferredContentSizeCategory {
            app.launchArguments = ["-UIPreferredContentSizeCategoryName", preferredContentSizeCategory.rawValue]
        }
        app.launch()
        return app
    }

    private func scrollTo(_ element: XCUIElement, in app: XCUIApplication) {
        for _ in 0..<8 where !element.isHittable { app.swipeUp() }
        XCTAssertTrue(element.isHittable)
    }

    private func capture(_ app: XCUIApplication, name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
