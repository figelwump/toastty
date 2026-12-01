import UIKit
import Vision
import XCTest

@MainActor
final class ToasttyMobileFixtureUITests: XCTestCase {
    private let toasttyWorkspaceID = "A1000000-0000-0000-0000-000000000001"
    private let pendingInteractionID = "B1000000-0000-0000-0000-000000000001"
    private let workingConversationID = "B1000000-0000-0000-0000-000000000002"
    private let firstToasttyConversationID = "B1000000-0000-0000-0000-000000000003"
    private let fourthToasttyConversationID = "B1000000-0000-0000-0000-000000000004"
    private let researchWorkspaceID = "A1000000-0000-0000-0000-000000000002"
    /// Matches `ToasttySharedDraftFixture.draftID` in the app.
    private let sharedDraftID = "5A4E0D2A-0000-4000-8000-000000000001"
    private let activeResearchConversationID = "B1000000-0000-0000-0000-000000000005"
    private let idleResearchConversationID = "B1000000-0000-0000-0000-000000000006"
    private let releaseWorkspaceID = "A1000000-0000-0000-0000-000000000003"
    private let openPromptConversationID = "B1000000-0000-0000-0000-000000000007"
    private let panelOnlyWorkspaceID = "A1000000-0000-0000-0000-000000000004"
    private let needsApprovalSubspaceID = "A1000000-0000-0000-0000-000000000011"
    private let readySubspaceID = "A1000000-0000-0000-0000-000000000012"
    private let workingSubspaceID = "A1000000-0000-0000-0000-000000000013"
    private let doneSubspaceID = "A1000000-0000-0000-0000-000000000014"
    private let subspaceSessionID = "B1000000-0000-0000-0000-000000000009"

    private struct TranscriptScrollTraceSample: Decodable {
        let elapsed: Double
        let contentHeight: CGFloat
        let visibleMaxY: CGFloat
        let visibleHeight: CGFloat
        let topInset: CGFloat
        let bottomInset: CGFloat
        let containerHeight: CGFloat
        let hasSendItems: Bool
        let layoutPasses: Int
        let intermediateDistances: [CGFloat]
        var distanceFromBottom: CGFloat { contentHeight - visibleMaxY }
    }

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    func testFixtureNavigationShowsWorkspaceAndReadOnlyInteraction() {
        let app = launchFixtureApp()

        let home = app.descendants(matching: .any)["toastty-mobile-home"]
        XCTAssertTrue(home.waitForExistence(timeout: 10))
        XCTAssertFalse(app.segmentedControls["toastty-mobile-home-mode"].exists)
        let filter = app.segmentedControls["toastty-mobile-workspace-session-filter"]
        XCTAssertTrue(filter.waitForExistence(timeout: 5))
        let all = filter.buttons["All"]
        let active = filter.buttons["Active"]
        XCTAssertTrue(all.exists)
        XCTAssertTrue(active.exists)
        XCTAssertLessThan(all.frame.minX, active.frame.minX)
        XCTAssertTrue(filter.buttons["All"].isSelected)
        XCTAssertFalse(app.staticTexts["toastty-mobile-ready-section"].exists)
        XCTAssertFalse(app.staticTexts["toastty-mobile-needs-approval-section"].exists)
        let readyCard = app.buttons[
            "toastty-mobile-grouped-card-\(openPromptConversationID)"
        ]
        XCTAssertTrue(scrollHomeTo(readyCard, in: app))
        XCTAssertTrue(readyCard.label.contains("Which build number should I use?"))
        XCTAssertTrue(readyCard.label.contains("release 0.9.0"))
        XCTAssertFalse(app.buttons["toastty-mobile-open-\(openPromptConversationID)"].exists)
        XCTAssertFalse(app.buttons["toastty-mobile-reply-\(openPromptConversationID)"].exists)
        attachScreenshot(named: "fixture-home", of: app)

        let approvalCard = app.buttons[
            "toastty-mobile-grouped-card-\(pendingInteractionID)"
        ]
        XCTAssertTrue(scrollHomeTo(approvalCard, in: app))
        XCTAssertTrue(approvalCard.label.contains("Allow Toastty to run the focused iOS tests?"))
        approvalCard.tap()

        let conversationTitle = app.staticTexts["toastty-mobile-conversation-title"]
        XCTAssertTrue(conversationTitle.waitForExistence(timeout: 5))
        XCTAssertLessThan(
            conversationTitle.frame.minY,
            app.frame.height * 0.2,
            "The pushed conversation screen should place its header near the top of the screen"
        )
        XCTAssertFalse(app.keyboards.firstMatch.waitForExistence(timeout: 1))

        let readOnlyInteraction = app.descendants(matching: .any)["toastty-mobile-readonly-interaction"]
        XCTAssertTrue(readOnlyInteraction.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Respond on the desktop"].exists)
        XCTAssertEqual(
            app.descendants(matching: .any)["toastty-mobile-composer-status"].label,
            "Composer locked. Respond to the pending interaction on the Mac"
        )
        XCTAssertFalse(app.buttons["Approve"].exists)
        XCTAssertFalse(app.buttons["Deny"].exists)
        XCTAssertFalse(app.staticTexts["Reply shortcut preview — sending arrives in the gated-send milestone"].exists)
        attachScreenshot(named: "fixture-conversation-screen", of: app)

        // Popping via the navigation back button must clear the selection so
        // tapping the same card reopens the conversation.
        let back = app.navigationBars.firstMatch.buttons.firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: 5))
        back.tap()
        XCTAssertTrue(home.waitForExistence(timeout: 5))
        XCTAssertTrue(conversationTitle.waitForNonExistence(timeout: 5))
        XCTAssertTrue(scrollHomeTo(approvalCard, in: app))
        approvalCard.tap()
        XCTAssertTrue(conversationTitle.waitForExistence(timeout: 5))
    }

    func testConnectingScenarioShowsUnifiedLoadingScreen() {
        let app = launchFixtureApp(
            environment: ["TOASTTY_MOBILE_FIXTURE_SCENARIO": "connecting"]
        )

        let loading = app.descendants(matching: .any)["toastty-mobile-session-connecting"]
        XCTAssertTrue(loading.waitForExistence(timeout: 10))
        XCTAssertEqual(loading.label, "Connecting to mac-studio…")
        XCTAssertEqual(loading.value as? String, "In progress")
        XCTAssertFalse(app.descendants(matching: .any)["toastty-mobile-home"].exists)
        attachScreenshot(named: "fixture-connecting-loading", of: app)
    }

    func testReconnectingNoticeShowsGuidanceAndRetry() {
        let app = launchFixtureApp(
            environment: ["TOASTTY_MOBILE_FIXTURE_SCENARIO": "reconnecting"]
        )

        let notice = app.descendants(matching: .any)["toastty-mobile-connection-notice"]
        XCTAssertTrue(notice.waitForExistence(timeout: 10))
        XCTAssertEqual(
            notice.label,
            "Reconnecting. Toastty is still trying to connect to your Mac. Make sure the Mac is awake, Toastty is running with Remote Access enabled, and Tailscale is connected on both devices. If those are already true, restart Toastty. After making changes, tap Retry or wait for Toastty to try automatically."
        )
        XCTAssertEqual(notice.value as? String, "In progress")

        let workingCard = app.buttons[
            "toastty-mobile-grouped-card-\(workingConversationID)"
        ]
        XCTAssertTrue(scrollHomeTo(workingCard, in: app))
        XCTAssertTrue(workingCard.label.contains("Last seen working. Updates paused."))
        workingCard.tap()

        let conversationStatus = app.descendants(matching: .any)[
            "toastty-mobile-conversation-status"
        ]
        XCTAssertTrue(conversationStatus.waitForExistence(timeout: 5))
        // The chat's header says it reconnects, in place of the status.
        XCTAssertEqual(conversationStatus.label, "Reconnecting to your Mac")
        app.navigationBars.firstMatch.buttons.firstMatch.tap()
        XCTAssertTrue(notice.waitForExistence(timeout: 5))

        let retry = app.buttons["toastty-mobile-connection-retry"]
        XCTAssertTrue(retry.waitForExistence(timeout: 5))
        XCTAssertEqual(retry.label, "Retry connection")
        XCTAssertTrue(retry.isHittable)
        retry.tap()
        XCTAssertTrue(notice.exists)
        attachScreenshot(named: "fixture-reconnecting-progress", of: app)
    }

    func testFixtureWorkspaceReflowsAtAccessibilityTextSize() {
        let app = launchFixtureApp(
            launchArguments: [
                "-UIPreferredContentSizeCategoryName",
                UIContentSizeCategory.accessibilityExtraExtraExtraLarge.rawValue,
            ]
        )

        openWorkspace(toasttyWorkspaceID, in: app)

        assertToasttyWorkspace(in: app)
        attachScreenshot(named: "fixture-workspace-accessibility-xxxl", of: app)

        let firstSession = app.buttons[
            "toastty-mobile-workspace-session-\(firstToasttyConversationID)"
        ]
        XCTAssertTrue(scrollWorkspaceTo(firstSession, in: app))
        firstSession.tap()
        XCTAssertTrue(app.staticTexts["toastty-mobile-conversation-title"].waitForExistence(timeout: 5))
    }

    func testConversationHeaderTapShowsFullDetails() {
        let app = launchFixtureConversation()
        app.staticTexts["toastty-mobile-conversation-title"].tap()

        let details = app.descendants(matching: .any)["toastty-conversation-details"]
        XCTAssertTrue(details.waitForExistence(timeout: 5))
        func value(_ field: String) -> String {
            app.descendants(matching: .any)["toastty-conversation-details-\(field)"].label
        }
        XCTAssertEqual(value("title"), "Mobile gateway design")
        // The header drops these; the popover shows each in full.
        XCTAssertEqual(value("path"), "~/GiantThings/repos/toastty")
        XCTAssertEqual(
            value("workspace"),
            "toastty › Release preparation — changelog, signing, and TestFlight verification"
        )
        XCTAssertEqual(
            value("agent"),
            "claude · claude-opus-long-provider-model-identifier-for-accessibility-layout · high reasoning"
        )
        XCTAssertTrue(app.buttons["toastty-conversation-details-copy-path"].exists)
        attachScreenshot(named: "conversation-header-details", of: app)

        // A task space's session names its parent workspace first.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9)).tap()
        XCTAssertTrue(details.waitForNonExistence(timeout: 5))
        app.navigationBars.firstMatch.buttons.firstMatch.tap()
        app.navigationBars.firstMatch.buttons.firstMatch.tap()
        let subspace = app.buttons["toastty-subspace-row-\(needsApprovalSubspaceID)"]
        XCTAssertTrue(scrollHomeTo(subspace, in: app))
        subspace.tap()
        let session = app.buttons["toastty-mobile-workspace-session-\(subspaceSessionID)"]
        XCTAssertTrue(scrollWorkspaceTo(session, in: app))
        session.tap()
        let title = app.staticTexts["toastty-mobile-conversation-title"]
        XCTAssertTrue(waitForLabel(title, "Implement compact rows"))
        title.tap()
        XCTAssertTrue(details.waitForExistence(timeout: 5))
        XCTAssertEqual(value("workspace"), "toastty › compact-session-rows")
        XCTAssertEqual(value("path"), "~/GiantThings/repos/toastty-compact-session-rows")
        attachScreenshot(named: "conversation-header-details-task-space", of: app)
    }

    func testConversationDetailsFitAtAccessibilityTextSize() {
        let app = launchFixtureApp(
            launchArguments: [
                "-UIPreferredContentSizeCategoryName",
                UIContentSizeCategory.accessibilityExtraExtraExtraLarge.rawValue,
            ]
        )
        openFixtureConversation(in: app)
        app.staticTexts["toastty-mobile-conversation-title"].tap()

        let title = app.descendants(matching: .any)["toastty-conversation-details-title"]
        let agent = app.descendants(matching: .any)["toastty-conversation-details-agent"]
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        // Too tall for the screen, the card opens at its top and scrolls to
        // its last row.
        XCTAssertTrue(title.isHittable)
        attachScreenshot(named: "conversation-header-details-accessibility-xxxl", of: app)
        // The card's frame runs past the screen, so drag within the part of
        // the card that is on screen.
        let lower = app.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.8))
        let upper = app.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.35))
        for _ in 0..<8 where !agent.isHittable {
            lower.press(forDuration: 0.05, thenDragTo: upper)
        }
        XCTAssertTrue(agent.isHittable)
        attachScreenshot(named: "conversation-header-details-accessibility-xxxl-scrolled", of: app)
    }

    func testWorkingConversationExposesIndeterminateComposerStatus() {
        let app = launchFixtureApp()
        openWorkspace(toasttyWorkspaceID, in: app)
        attachScreenshot(named: "fixture-workspace-shared-cards", of: app)

        let session = app.buttons[
            "toastty-mobile-workspace-session-\(workingConversationID)"
        ]
        XCTAssertTrue(scrollWorkspaceTo(session, in: app))
        session.tap()

        let status = app.descendants(matching: .any)["toastty-mobile-composer-status"]
        XCTAssertTrue(status.waitForExistence(timeout: 5))
        XCTAssertEqual(status.label, "Agent working. Composer locked.")
        XCTAssertEqual(status.value as? String, "In progress")
        XCTAssertEqual(composerInput(in: app).value as? String, "Agent working…")
        // The locked composer already shows the working state; the
        // transcript does not repeat it.
        XCTAssertFalse(app.descendants(matching: .any)["toastty-mobile-transcript-working"].exists)
        attachScreenshot(named: "fixture-conversation-working", of: app)

        // A conversation pushed from a workspace pops back to that workspace,
        // not home.
        app.navigationBars.firstMatch.buttons.firstMatch.tap()
        XCTAssertTrue(app.navigationBars["toastty"].waitForExistence(timeout: 5))
        XCTAssertTrue(
            app.descendants(matching: .any)["toastty-mobile-workspace-detail"].exists
        )
    }

    func testFixtureReadyCardDoesNotFocusComposerUntilTapped() {
        let app = launchFixtureApp(
            environment: ["TOASTTY_MOBILE_FIXTURE_SCENARIO": "gated-send"]
        )
        let home = app.descendants(matching: .any)["toastty-mobile-home"]
        XCTAssertTrue(home.waitForExistence(timeout: 10))

        let readyCard = app.buttons[
            "toastty-mobile-grouped-card-\(openPromptConversationID)"
        ]
        XCTAssertTrue(scrollHomeTo(readyCard, in: app))
        XCTAssertTrue(readyCard.label.contains("Which build number should I use?"))
        readyCard.tap()

        let input = composerInput(in: app)
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        let keyboard = app.keyboards.firstMatch
        XCTAssertFalse(
            keyboard.waitForExistence(timeout: 2),
            "Opening a reply-capable conversation should not present the keyboard"
        )
        XCTAssertEqual(input.value as? String, "Message Codex…")
        XCTAssertFalse(app.buttons["toastty-mobile-composer-send"].isEnabled)
        attachScreenshot(named: "fixture-ready-composer-unfocused", of: app)

        input.tap()
        XCTAssertTrue(
            keyboard.waitForExistence(timeout: 5),
            "Tapping the composer should present the keyboard"
        )
        attachScreenshot(named: "fixture-ready-composer-focused", of: app)
    }

    func testQuestionFixtureSubmitsSingleMultiAndCustomAnswersThenShowsAcceptedResult() {
        let app = launchFixtureApp(
            environment: ["TOASTTY_MOBILE_FIXTURE_SCENARIO": "interaction-answer"]
        )
        openGatedSendConversation(in: app)
        let transcript = app.scrollViews["toastty-mobile-transcript"]
        let prefix = "toastty-mobile-interaction-fixture-question-interaction-question-"
        for _ in 0..<4 { transcript.swipeDown() }
        attachScreenshot(named: "fixture-question-answer-form", of: app)

        func tap(_ identifier: String) {
            let button = app.buttons[identifier]
            XCTAssertTrue(button.waitForExistence(timeout: 5), identifier)
            // XCUITest can report a partially clipped row as hittable even
            // when its synthesized tap lands below the composer inset.
            for _ in 0..<8 {
                let status = app.descendants(matching: .any)["toastty-mobile-composer-status"].firstMatch
                let bottom = min(transcript.frame.maxY, status.exists ? status.frame.minY : transcript.frame.maxY) - 16
                let top = transcript.frame.minY + 8
                if button.isHittable, button.frame.minY >= top, button.frame.maxY <= bottom { break }
                if button.frame.minY < top { transcript.swipeDown() } else { transcript.swipeUp() }
            }
            XCTAssertTrue(button.isHittable, identifier)
            button.tap()
        }

        tap("\(prefix)0-option-0")
        tap("\(prefix)1-option-0")
        tap("\(prefix)1-option-1")
        tap("\(prefix)2-custom")

        let custom = app.textFields["\(prefix)2-custom-text"]
        XCTAssertTrue(custom.waitForExistence(timeout: 5))
        XCTAssertEqual(app.buttons["\(prefix)2-custom"].value as? String, "Selected")
        custom.tap()
        custom.typeText("Mention the semantic answer flow")

        tap("toastty-mobile-interaction-submit-fixture-question-interaction")
        XCTAssertTrue(
            app.descendants(matching: .any)[
                "toastty-mobile-interaction-accepted-fixture-question-interaction"
            ].waitForExistence(timeout: 5)
        )
        // The fixture's conversation is a Codex conversation: the card
        // names its agent.
        XCTAssertTrue(app.staticTexts["Codex accepted"].exists)
        XCTAssertTrue(app.staticTexts["Approach"].exists)
        XCTAssertTrue(app.staticTexts["Checks"].exists)
        XCTAssertTrue(app.staticTexts["Release note"].exists)
        XCTAssertTrue(app.staticTexts["Small change"].exists)
        XCTAssertTrue(app.staticTexts["Domain tests, UI test"].exists)
        XCTAssertTrue(app.staticTexts["Mention the semantic answer flow"].exists)
        attachScreenshot(named: "fixture-question-answer-accepted", of: app)
    }

    func testPermissionFixtureShowsPreviewAndSendsOneTapDecision() {
        let app = launchFixtureApp(environment: [
            "TOASTTY_MOBILE_FIXTURE_SCENARIO": "interaction-answer",
            "TOASTTY_MOBILE_FIXTURE_PERMISSION": "1",
        ])
        openGatedSendConversation(in: app)
        let transcript = app.scrollViews["toastty-mobile-transcript"]
        for _ in 0..<4 { transcript.swipeDown() }

        let preview = app.descendants(matching: .any)[
            "toastty-mobile-permission-preview-fixture-question-interaction"
        ]
        XCTAssertTrue(preview.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Run the permission broker tests"].exists)
        let prefix = "toastty-mobile-permission-option-fixture-question-interaction-"
        for option in ["allow", "always:0", "deny"] {
            XCTAssertTrue(app.buttons["\(prefix)\(option)"].exists, option)
        }
        attachScreenshot(named: "fixture-permission-request", of: app)

        let always = app.buttons["\(prefix)always:0"]
        for _ in 0..<8 where always.isHittable == false { transcript.swipeUp() }
        XCTAssertTrue(always.isHittable)
        always.tap()

        let sent = app.staticTexts["Sent from iPhone: Always allow Bash(xcodebuild -workspace:*)"]
        XCTAssertTrue(sent.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["\(prefix)deny"].exists)
        attachScreenshot(named: "fixture-permission-sent", of: app)
    }

    /// A direct session's resolution names the decision that Claude took
    /// and who gave it. The card shows that, also when the Mac's answer
    /// came before this phone's.
    func testPermissionFixtureShowsTheDecisionThatItsResolutionNames() {
        let prefix = "toastty-mobile-permission-option-fixture-question-interaction-"
        let cases = [
            (answerer: "phone", option: "always:0",
             line: "Always allowed: Bash(xcodebuild -workspace:*) · on this iPhone"),
            (answerer: "mac", option: "allow", line: "Denied · on the Mac"),
            // Claude asked twice for the tool call. The replaced card
            // shows nothing of the answer to the newer request.
            (answerer: "phone-replaced", option: "allow", line: "Allowed once · on this iPhone"),
        ]
        for testCase in cases {
            let app = launchFixtureApp(environment: [
                "TOASTTY_MOBILE_FIXTURE_SCENARIO": "interaction-answer",
                "TOASTTY_MOBILE_FIXTURE_PERMISSION": "1",
                "TOASTTY_MOBILE_FIXTURE_PERMISSION_ANSWERER": testCase.answerer,
            ])
            openGatedSendConversation(in: app)
            let transcript = app.scrollViews["toastty-mobile-transcript"]
            for _ in 0..<4 { transcript.swipeDown() }
            let button = app.buttons["\(prefix)\(testCase.option)"]
            XCTAssertTrue(button.waitForExistence(timeout: 5), testCase.answerer)
            for _ in 0..<8 where button.isHittable == false { transcript.swipeUp() }
            XCTAssertTrue(button.isHittable, testCase.answerer)
            button.tap()

            let decisions = app.staticTexts.matching(
                identifier: "toastty-mobile-permission-decision-fixture-question-interaction"
            )
            let decision = decisions.firstMatch
            XCTAssertTrue(decision.waitForExistence(timeout: 5), testCase.answerer)
            XCTAssertEqual(decision.label, testCase.line)
            XCTAssertEqual(decisions.count, 1, testCase.answerer)
            XCTAssertFalse(app.buttons["\(prefix)deny"].exists)
            XCTAssertFalse(
                app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Sent from")).firstMatch.exists,
                "The card shows the resolution's line in place of what this phone sent"
            )
            attachScreenshot(named: "fixture-permission-decision-\(testCase.answerer)", of: app)
            app.terminate()
        }
    }

    func testFixtureCurrentBuildDeepLinksRouteWorkspaceAndConversation() throws {
        let app = XCUIApplication()
        app.launchEnvironment["TOASTTY_MOBILE_USE_FIXTURE"] = "1"
        app.launchEnvironment["TOASTTY_MOBILE_FIXTURE_SCENARIO"] = "gated-send"

        let workspaceURL = try XCTUnwrap(URL(
            string: "toastty-mobile-dev://workspace/\(releaseWorkspaceID)"
        ))
        app.open(workspaceURL)

        XCTAssertTrue(
            app.descendants(matching: .any)["toastty-mobile-workspace-detail"]
                .waitForExistence(timeout: 10)
        )
        XCTAssertTrue(app.navigationBars["release 0.9.0"].exists)

        let conversationURL = try XCTUnwrap(URL(
            string: "toastty-mobile-dev://conversation/\(openPromptConversationID)"
        ))
        app.open(conversationURL)

        XCTAssertTrue(
            app.staticTexts["toastty-mobile-conversation-title"].waitForExistence(timeout: 10)
        )
        XCTAssertTrue(composerInput(in: app).exists)
        XCTAssertFalse(app.keyboards.firstMatch.waitForExistence(timeout: 1))
        XCTAssertFalse(app.buttons["toastty-mobile-composer-send"].isEnabled)
        attachScreenshot(named: "fixture-current-build-deep-link", of: app)
    }

    func testFixtureHomeShowsEverySessionWithoutInlineExpander() {
        let app = launchFixtureApp()
        let home = app.descendants(matching: .any)["toastty-mobile-home"]
        XCTAssertTrue(home.waitForExistence(timeout: 10))

        XCTAssertTrue(
            app.buttons["toastty-mobile-workspace-\(toasttyWorkspaceID)"]
                .waitForExistence(timeout: 5)
        )

        let fourthSession = app.buttons[
            "toastty-mobile-grouped-card-\(fourthToasttyConversationID)"
        ]
        XCTAssertTrue(scrollHomeTo(fourthSession, in: app))
        XCTAssertTrue(fourthSession.label.contains("Release note generation failed"))
        XCTAssertFalse(
            app.buttons["toastty-mobile-workspace-more-toggle-\(toasttyWorkspaceID)"].exists
        )
    }

    func testWorkspaceAnnotationsFoldIntoHomeHeaderAndOpenLinksInBrowserSheet() {
        let app = launchFixtureApp()
        let header = app.buttons["toastty-mobile-workspace-\(toasttyWorkspaceID)"]
        XCTAssertTrue(header.waitForExistence(timeout: 10))
        XCTAssertEqual(
            header.label,
            "toastty, build: build 0.8.3-35, git-branch: feat/ios-workspace-annotations-and-chip-colors, "
                + "github-pr: PR #12, review: review: 2 open, task-status: Working, 4 sessions"
        )
        attachScreenshot(named: "fixture-home-annotations", of: app)

        // The chips share the header line above the sessions.
        header.tap()
        let block = app.descendants(matching: .any)["toastty-workspace-header"]
        XCTAssertTrue(block.waitForExistence(timeout: 5))
        XCTAssertEqual(
            app.descendants(matching: .any)["toastty-workspace-annotation-review"].label,
            "review: review: 2 open"
        )
        XCTAssertEqual(app.buttons["toastty-workspace-annotation-github-pr"].label, "github-pr: PR #12, link")
        attachScreenshot(named: "fixture-workspace-annotations-with-panels", of: app)
        app.navigationBars.firstMatch.buttons.firstMatch.tap()

        // A workspace without annotations keeps its original header.
        let research = app.buttons["toastty-mobile-workspace-\(researchWorkspaceID)"]
        XCTAssertTrue(scrollHomeTo(research, in: app))
        XCTAssertEqual(research.label, "herdr research, 2 sessions")
        attachScreenshot(named: "fixture-home-unannotated-workspace", of: app)

        openWorkspace(releaseWorkspaceID, in: app)
        XCTAssertTrue(block.waitForExistence(timeout: 5))
        attachScreenshot(named: "fixture-workspace-annotations", of: app)

        // An address only the Mac can reach shows the browser fallback.
        app.buttons["toastty-workspace-annotation-preview"].tap()
        XCTAssertTrue(app.staticTexts["Browser unavailable"].waitForExistence(timeout: 5))
        attachScreenshot(named: "fixture-annotation-link-fallback", of: app)
        app.buttons["toastty-preview-close"].tap()
        XCTAssertTrue(block.waitForExistence(timeout: 5))
    }

    func testWorkspaceFilterDefaultsToAllAndIsSharedWithWorkspaceDetail() throws {
        let app = launchFixtureApp()

        var filter = app.segmentedControls["toastty-mobile-workspace-session-filter"]
        XCTAssertTrue(filter.waitForExistence(timeout: 5))
        XCTAssertTrue(filter.buttons["All"].isSelected)

        let groupedIdle = app.buttons[
            "toastty-mobile-grouped-card-\(idleResearchConversationID)"
        ]
        XCTAssertTrue(scrollHomeTo(groupedIdle, in: app))

        filter = app.segmentedControls["toastty-mobile-workspace-session-filter"]
        filter.buttons["Active"].tap()
        XCTAssertTrue(groupedIdle.waitForNonExistence(timeout: 5))

        let workspaceURL = try XCTUnwrap(URL(
            string: "toastty-mobile-dev://workspace/\(researchWorkspaceID)"
        ))
        app.open(workspaceURL)
        XCTAssertTrue(
            app.descendants(matching: .any)["toastty-mobile-workspace-detail"]
                .waitForExistence(timeout: 10)
        )

        let detailFilter = app.buttons["toastty-mobile-workspace-detail-session-filter"]
        XCTAssertTrue(detailFilter.waitForExistence(timeout: 5))
        XCTAssertEqual(detailFilter.value as? String, "Active")
        XCTAssertEqual(app.descendants(matching: .any)["toastty-mobile-workspace-context"].label, "1 of 2 sessions")
        XCTAssertTrue(app.buttons[
            "toastty-mobile-workspace-session-\(activeResearchConversationID)"
        ].exists)
        XCTAssertFalse(app.buttons[
            "toastty-mobile-workspace-session-\(idleResearchConversationID)"
        ].exists)

        // Only the menu's own label opens it, not the rest of the header row.
        app.descendants(matching: .any)["toastty-mobile-workspace-context"].tap()
        let allChoice = app.buttons["All"]
        XCTAssertFalse(allChoice.waitForExistence(timeout: 1))
        detailFilter.tap()
        XCTAssertTrue(allChoice.waitForExistence(timeout: 5))
        allChoice.tap()
        XCTAssertEqual(detailFilter.value as? String, "All")
        let detailIdle = app.buttons[
            "toastty-mobile-workspace-session-\(idleResearchConversationID)"
        ]
        XCTAssertTrue(scrollWorkspaceTo(detailIdle, in: app))
    }

    func testWorkspaceSessionsShowFiveThenExpand() throws {
        let app = launchFixtureApp()
        showAllSessions(in: app)
        // The working subspace has one working and five idle sessions.
        let workspaceURL = try XCTUnwrap(URL(
            string: "toastty-mobile-dev://workspace/\(workingSubspaceID)"
        ))
        app.open(workspaceURL)
        let context = app.descendants(matching: .any)["toastty-mobile-workspace-context"]
        XCTAssertTrue(context.waitForExistence(timeout: 10))
        XCTAssertEqual(context.label, "6 sessions")
        let rows = app.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "toastty-mobile-workspace-session-")
        )
        XCTAssertEqual(rows.count, 5)
        // Activity order keeps the working session in the first five.
        XCTAssertEqual(rows.element(boundBy: 0).identifier, "toastty-mobile-workspace-session-B1000000-0000-0000-0000-000000000011")
        let toggle = app.buttons["toastty-workspace-sessions-toggle"]
        XCTAssertTrue(scrollWorkspaceTo(toggle, in: app))
        XCTAssertEqual(toggle.label, "Show 1 more")
        attachScreenshot(named: "fixture-workspace-sessions-capped", of: app)
        toggle.tap()
        XCTAssertTrue(app.buttons[
            "toastty-mobile-workspace-session-B1000000-0000-0000-0000-000000000018"
        ].waitForExistence(timeout: 5))
        XCTAssertEqual(rows.count, 6)
        XCTAssertEqual(toggle.label, "Show less")
        toggle.tap()
        XCTAssertTrue(app.buttons[
            "toastty-mobile-workspace-session-B1000000-0000-0000-0000-000000000018"
        ].waitForNonExistence(timeout: 5))
    }

    func testFixtureWorkspaceFilterPersistsAcrossRelaunch() {
        var app = launchFixtureApp()

        var filter = app.segmentedControls["toastty-mobile-workspace-session-filter"]
        XCTAssertTrue(filter.waitForExistence(timeout: 10))
        XCTAssertTrue(filter.buttons["All"].isSelected)
        filter.buttons["Active"].tap()
        XCTAssertTrue(filter.buttons["Active"].isSelected)
        app.terminate()

        app = launchFixtureApp()
        filter = app.segmentedControls["toastty-mobile-workspace-session-filter"]
        XCTAssertTrue(filter.waitForExistence(timeout: 10))
        XCTAssertTrue(filter.buttons["Active"].isSelected)
        XCTAssertFalse(
            app.buttons["toastty-mobile-grouped-card-\(idleResearchConversationID)"].exists
        )
        XCTAssertTrue(app.buttons["toastty-mobile-workspace-\(toasttyWorkspaceID)"].exists)

        filter.buttons["All"].tap()
    }

    func testActiveHidesWorkspacesWithNothingActiveAndCountsHiddenSessions() {
        let app = launchFixtureApp()
        let filter = app.segmentedControls["toastty-mobile-workspace-session-filter"]
        XCTAssertTrue(filter.waitForExistence(timeout: 10))
        XCTAssertTrue(filter.buttons["All"].isSelected)
        let hiddenFooter = app.staticTexts["toastty-mobile-hidden-sessions"]
        let panelOnlyHeader = app.buttons["toastty-mobile-workspace-\(panelOnlyWorkspaceID)"]
        XCTAssertTrue(scrollHomeTo(panelOnlyHeader, in: app))
        XCTAssertFalse(hiddenFooter.exists)
        attachScreenshot(named: "fixture-home-all-rows", of: app)

        filter.buttons["Active"].tap()
        XCTAssertTrue(panelOnlyHeader.waitForNonExistence(timeout: 5))
        XCTAssertFalse(
            app.buttons["toastty-mobile-grouped-card-\(idleResearchConversationID)"].exists
        )
        // The research workspace keeps its header for its working session.
        XCTAssertTrue(scrollHomeTo(
            app.buttons["toastty-mobile-grouped-card-\(activeResearchConversationID)"], in: app
        ))
        XCTAssertTrue(scrollHomeTo(hiddenFooter, in: app))
        XCTAssertEqual(hiddenFooter.label, "1 idle session and 1 done task space hidden")
        attachScreenshot(named: "fixture-home-active-rows", of: app)

        filter.buttons["All"].tap()
    }

    func testSubspacesNestUnderTheirParentAndActiveHidesQuietOnes() {
        let app = launchFixtureApp()
        showAllSessions(in: app)
        let group = app.buttons["toastty-subspaces-group-\(toasttyWorkspaceID)"]
        XCTAssertTrue(scrollHomeTo(group, in: app))
        XCTAssertEqual(group.label, "Task Spaces, 4, 1 ready, 1 needs approval")
        XCTAssertEqual(group.value as? String, "Expanded")

        let approval = app.buttons["toastty-subspace-row-\(needsApprovalSubspaceID)"]
        let done = app.buttons["toastty-subspace-row-\(doneSubspaceID)"]
        XCTAssertTrue(scrollHomeTo(approval, in: app))
        XCTAssertEqual(
            approval.label,
            "compact-session-rows, task space, needs approval, Push feat/compact-session-rows?, github-pr: PR #36"
        )
        // The primary annotation is the row's one chip.
        XCTAssertTrue(
            app.buttons["toastty-subspace-row-\(readySubspaceID)"].label.hasSuffix("ticket: TOAST-45")
        )
        XCTAssertTrue(scrollHomeTo(done, in: app))
        XCTAssertTrue(done.label.contains("task space, done"))
        // A subspace is a row under its parent, not a workspace of its own.
        XCTAssertFalse(app.buttons["toastty-mobile-workspace-\(needsApprovalSubspaceID)"].exists)
        attachScreenshot(named: "fixture-home-subspaces", of: app)

        // Collapsing folds the rows away until a subspace needs the user;
        // one does here, so the group stays open.
        group.tap()
        XCTAssertTrue(approval.exists)

        app.segmentedControls["toastty-mobile-workspace-session-filter"].buttons["Active"].tap()
        XCTAssertTrue(done.waitForNonExistence(timeout: 5))
        XCTAssertTrue(scrollHomeTo(group, in: app))
        XCTAssertEqual(group.label, "Task Spaces, 3/4, 1 ready, 1 needs approval")
        attachScreenshot(named: "fixture-home-subspaces-active", of: app)
        app.segmentedControls["toastty-mobile-workspace-session-filter"].buttons["All"].tap()
        group.tap()
    }

    func testSubspaceCheckboxMarksDoneAndUndoRestoresIt() {
        let app = launchFixtureApp()
        showAllSessions(in: app)
        let row = app.buttons["toastty-subspace-row-\(readySubspaceID)"]
        let checkbox = app.buttons["toastty-subspace-done-\(readySubspaceID)"]
        XCTAssertTrue(scrollHomeTo(checkbox, in: app))
        XCTAssertEqual(checkbox.label, "Mark as Done")
        // A row that is working or waiting on approval has a status mark,
        // not a checkbox.
        XCTAssertFalse(app.buttons["toastty-subspace-done-\(needsApprovalSubspaceID)"].exists)
        XCTAssertFalse(app.buttons["toastty-subspace-done-\(workingSubspaceID)"].exists)

        checkbox.tap()
        let notice = app.staticTexts["toastty-subspace-done-notice"]
        XCTAssertTrue(notice.waitForExistence(timeout: 5))
        XCTAssertEqual(notice.label, "Marked done")
        XCTAssertTrue(waitForLabel(checkbox, "Mark as Not Done"))
        XCTAssertTrue(row.label.contains("task space, done"))
        // Checking the box does not open the subspace.
        XCTAssertFalse(app.descendants(matching: .any)["toastty-mobile-workspace-detail"].exists)
        XCTAssertEqual(
            app.buttons["toastty-subspaces-group-\(toasttyWorkspaceID)"].label,
            "Task Spaces, 4, 1 needs approval"
        )
        attachScreenshot(named: "fixture-subspace-marked-done", of: app)

        app.buttons["toastty-subspace-done-undo"].tap()
        XCTAssertTrue(waitForLabel(checkbox, "Mark as Done"))
        XCTAssertTrue(row.label.contains("task space, ready"))
        XCTAssertTrue(notice.waitForNonExistence(timeout: 5))
    }

    func testSpawnerChipFiltersItsSubspacesAndARowOpensTheSubspace() {
        let app = launchFixtureApp()
        showAllSessions(in: app)
        let chip = app.buttons["toastty-session-subspaces-\(pendingInteractionID)"]
        XCTAssertTrue(scrollHomeTo(chip, in: app))
        XCTAssertEqual(chip.label, "3 task spaces")
        // The session row under the chip still opens the conversation.
        XCTAssertTrue(app.buttons["toastty-mobile-grouped-card-\(pendingInteractionID)"].isHittable)

        chip.tap()
        let clear = app.buttons["toastty-subspaces-filter-clear"]
        XCTAssertTrue(clear.waitForExistence(timeout: 5))
        XCTAssertEqual(clear.label, "Only task spaces from Mobile gateway design")
        XCTAssertFalse(app.buttons["toastty-subspace-row-\(workingSubspaceID)"].exists)
        XCTAssertEqual(
            app.buttons["toastty-subspaces-group-\(toasttyWorkspaceID)"].label,
            "Task Spaces, 3/4, 1 ready, 1 needs approval"
        )
        attachScreenshot(named: "fixture-subspaces-filtered", of: app)
        XCTAssertTrue(scrollHomeTo(clear, in: app))
        clear.tap()
        XCTAssertTrue(
            scrollHomeTo(app.buttons["toastty-subspace-row-\(workingSubspaceID)"], in: app)
        )

        let subspace = app.buttons["toastty-subspace-row-\(needsApprovalSubspaceID)"]
        XCTAssertTrue(scrollHomeTo(subspace, in: app))
        subspace.tap()
        XCTAssertTrue(app.navigationBars["compact-session-rows"].waitForExistence(timeout: 5))
        let breadcrumb = app.staticTexts["toastty-mobile-workspace-breadcrumb"]
        XCTAssertTrue(breadcrumb.exists)
        XCTAssertEqual(breadcrumb.label, "Task space of toastty")
        let session = app.buttons["toastty-mobile-workspace-session-\(subspaceSessionID)"]
        XCTAssertTrue(scrollWorkspaceTo(session, in: app))
        attachScreenshot(named: "fixture-subspace-screen", of: app)
        session.tap()
        XCTAssertTrue(waitForLabel(
            app.staticTexts["toastty-mobile-conversation-title"], "Implement compact rows"
        ))

        // Back returns to the subspace, then to Home.
        app.navigationBars.firstMatch.buttons.firstMatch.tap()
        XCTAssertTrue(app.navigationBars["compact-session-rows"].waitForExistence(timeout: 5))
        app.navigationBars.firstMatch.buttons.firstMatch.tap()
        XCTAssertTrue(app.descendants(matching: .any)["toastty-mobile-home"].waitForExistence(timeout: 5))

        // A subspace with one session opens that session, and Back returns
        // straight to Home.
        let single = app.buttons["toastty-subspace-row-\(doneSubspaceID)"]
        XCTAssertTrue(scrollHomeTo(single, in: app))
        single.tap()
        XCTAssertTrue(waitForLabel(
            app.staticTexts["toastty-mobile-conversation-title"], "Mark subspaces done"
        ))
        XCTAssertFalse(app.descendants(matching: .any)["toastty-mobile-workspace-detail"].exists)
        attachScreenshot(named: "fixture-single-session-subspace-opens-chat", of: app)
        app.navigationBars.firstMatch.buttons.firstMatch.tap()
        XCTAssertTrue(app.descendants(matching: .any)["toastty-mobile-home"].waitForExistence(timeout: 5))
    }

    func testSwipeFlagsASessionAndUndoClearsIt() throws {
        let app = launchFixtureApp()
        showAllSessions(in: app)
        // "Sparkle updater fix" is working and unflagged in the fixture.
        let row = app.buttons["toastty-mobile-grouped-card-\(workingConversationID)"]
        XCTAssertTrue(scrollHomeTo(row, in: app))
        XCTAssertFalse(row.label.contains("flagged for later"))
        // A working row shows its turn's running time instead of an age.
        let elapsed = app.staticTexts["toastty-session-elapsed-\(workingConversationID)"]
        XCTAssertTrue(elapsed.exists)
        // The fixture's turn started 3m 41s before launch and keeps running.
        let first = try XCTUnwrap(elapsedSeconds(elapsed.label), elapsed.label)
        XCTAssertTrue((221...400).contains(first), elapsed.label)
        XCTAssertTrue(
            waitUntil(timeout: 5) { (self.elapsedSeconds(elapsed.label) ?? 0) > first },
            "The elapsed time should tick"
        )

        row.swipeLeft()
        let flag = app.buttons["toastty-session-swipe-flag-\(workingConversationID)"]
        XCTAssertTrue(flag.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["toastty-session-swipe-info-\(workingConversationID)"].exists)
        attachScreenshot(named: "fixture-session-swipe-actions", of: app)
        flag.tap()

        let notice = app.staticTexts["toastty-subspace-done-notice"]
        XCTAssertTrue(notice.waitForExistence(timeout: 5))
        XCTAssertEqual(notice.label, "Flagged for later")
        XCTAssertTrue(waitForLabelContaining(row, "flagged for later"))
        attachScreenshot(named: "fixture-session-flagged", of: app)

        app.buttons["toastty-subspace-done-undo"].tap()
        XCTAssertTrue(notice.waitForNonExistence(timeout: 5))
        XCTAssertFalse(row.label.contains("flagged for later"))

        // The fixture's flagged session carries the mark in its label.
        let flagged = app.buttons["toastty-mobile-grouped-card-\(firstToasttyConversationID)"]
        XCTAssertTrue(scrollHomeTo(flagged, in: app))
        XCTAssertTrue(flagged.label.hasSuffix("flagged for later"))
    }

    func testSwipeCloseAsksForAWorkingSessionAndRemovesTheRow() {
        let app = launchFixtureApp()
        showAllSessions(in: app)
        // "Sparkle updater fix" is working in the fixture, so Close asks first.
        let row = app.buttons["toastty-mobile-grouped-card-\(workingConversationID)"]
        XCTAssertTrue(scrollHomeTo(row, in: app))

        row.swipeLeft()
        let close = app.buttons["toastty-session-swipe-close-\(workingConversationID)"]
        XCTAssertTrue(close.waitForExistence(timeout: 5))
        attachScreenshot(named: "fixture-session-swipe-close", of: app)
        close.tap()

        // The dialog's buttons can appear twice in the accessibility tree.
        let confirm = app.buttons.matching(identifier: "toastty-session-close-confirm").firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        XCTAssertTrue(row.exists, "The row stays while the user decides")
        attachScreenshot(named: "fixture-session-close-confirmation", of: app)
        confirm.tap()

        XCTAssertTrue(row.waitForNonExistence(timeout: 5))
        let notice = app.staticTexts["toastty-subspace-done-notice"]
        XCTAssertTrue(notice.waitForExistence(timeout: 5))
        XCTAssertTrue(notice.label.hasPrefix("Closed "), notice.label)
        XCTAssertFalse(app.buttons["toastty-subspace-done-undo"].exists)
        attachScreenshot(named: "fixture-session-closed", of: app)
    }

    func testNewSessionFromAWorkspaceStartsAndOpensTheConversation() {
        let app = launchFixtureApp()
        openWorkspace(toasttyWorkspaceID, in: app)

        let newSession = app.buttons["toastty-mobile-workspace-new-session"]
        XCTAssertTrue(newSession.waitForExistence(timeout: 5))
        attachScreenshot(named: "fixture-new-session-workspace", of: app)
        newSession.tap()

        let start = app.buttons["toastty-mobile-new-session-start"]
        XCTAssertTrue(start.waitForExistence(timeout: 5))
        let claude = app.buttons["toastty-mobile-new-session-agent-claude"]
        XCTAssertTrue(claude.waitForExistence(timeout: 5))
        // The last agent used is remembered across launches, so pick one.
        claude.tap()
        // An agent the Mac cannot start explains itself only when tapped.
        let agentNote = app.descendants(matching: .any)["toastty-mobile-new-session-agent-note"]
        XCTAssertFalse(agentNote.exists)
        app.buttons["toastty-mobile-new-session-agent-pi"].tap()
        XCTAssertTrue(agentNote.waitForExistence(timeout: 5))
        attachScreenshot(named: "fixture-new-session-agent-unavailable", of: app)
        claude.tap()
        XCTAssertTrue(agentNote.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["toastty-mobile-new-session-model"].exists)
        XCTAssertTrue(app.buttons["toastty-mobile-new-session-effort"].exists)
        XCTAssertFalse(start.isEnabled)

        // New sessions use the same source chooser as conversation messages.
        let attach = app.buttons["toastty-mobile-attachment-add"]
        XCTAssertTrue(attach.waitForExistence(timeout: 5))
        XCTAssertTrue(attach.isEnabled)
        attach.tap()
        XCTAssertTrue(app.buttons["Photo Library"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Take Photo"].exists)
        XCTAssertTrue(app.buttons["Choose File"].exists)
        // The sheet also has a Cancel button. Tap its inert title so the
        // chooser closes without discarding the new-session draft.
        app.navigationBars["New session"].tap()
        XCTAssertTrue(app.buttons["Photo Library"].waitForNonExistence(timeout: 5))
        XCTAssertFalse(start.isEnabled)
        XCTAssertFalse(app.buttons["toastty-mobile-attachment-remove"].exists)

        let message = app.textViews["toastty-mobile-new-session-message"]
        XCTAssertTrue(message.waitForExistence(timeout: 5))
        message.tap()
        message.typeText("Fix the flaky picker test")
        XCTAssertTrue(start.isEnabled)
        attachScreenshot(named: "fixture-new-session-form", of: app)
        start.tap()

        let conversationTitle = app.staticTexts["toastty-mobile-conversation-title"]
        XCTAssertTrue(conversationTitle.waitForExistence(timeout: 15))
        XCTAssertEqual(conversationTitle.label, "New Claude session")
        XCTAssertFalse(start.exists)
        attachScreenshot(named: "fixture-new-session-opened", of: app)

        // The new session is listed in the workspace it started in.
        app.navigationBars.firstMatch.buttons.firstMatch.tap()
        XCTAssertTrue(app.descendants(matching: .any)["toastty-mobile-workspace-detail"].waitForExistence(timeout: 5))
        XCTAssertTrue(
            app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "New Claude session"))
                .firstMatch.waitForExistence(timeout: 5)
        )
    }

    func testNewSessionAttachmentPreviewRemovalAndAttachmentOnlyStart() {
        let app = launchFixtureApp(environment: [
            "TOASTTY_MOBILE_FIXTURE_NEW_SESSION_ATTACHMENT_DRAFT": "2",
        ])
        openWorkspace(toasttyWorkspaceID, in: app)
        let newSession = app.buttons["toastty-mobile-workspace-new-session"]
        XCTAssertTrue(newSession.waitForExistence(timeout: 5))
        newSession.tap()
        let start = app.buttons["toastty-mobile-new-session-start"]
        XCTAssertTrue(start.waitForExistence(timeout: 5))
        let claude = app.buttons["toastty-mobile-new-session-agent-claude"]
        XCTAssertTrue(claude.waitForExistence(timeout: 5))
        claude.tap()
        XCTAssertTrue(app.staticTexts["fixture-notes.txt"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["fixture-notes-2.txt"].exists)
        XCTAssertTrue(start.isEnabled, "Files alone can start a session")
        attachScreenshot(named: "fixture-new-session-attachments", of: app)

        // A swipe must keep the files until the person chooses Cancel or Start.
        app.navigationBars["New session"].swipeDown()
        XCTAssertTrue(start.exists)
        let removals = app.buttons.matching(identifier: "toastty-mobile-attachment-remove")
        XCTAssertEqual(removals.count, 2)
        removals.element(boundBy: 0).tap()
        XCTAssertTrue(app.staticTexts["fixture-notes.txt"].waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["fixture-notes-2.txt"].exists)
        XCTAssertTrue(start.isEnabled)
        removals.firstMatch.tap()
        XCTAssertTrue(app.staticTexts["fixture-notes-2.txt"].waitForNonExistence(timeout: 5))
        XCTAssertFalse(start.isEnabled, "Removing the last file leaves an empty draft")

        app.buttons["toastty-mobile-new-session-cancel"].tap()
        XCTAssertTrue(start.waitForNonExistence(timeout: 5))
        newSession.tap()
        XCTAssertTrue(start.waitForExistence(timeout: 5))
        claude.tap()
        XCTAssertTrue(app.staticTexts["fixture-notes.txt"].waitForExistence(timeout: 5))
        app.buttons.matching(identifier: "toastty-mobile-attachment-remove").element(boundBy: 0).tap()
        XCTAssertTrue(app.staticTexts["fixture-notes.txt"].waitForNonExistence(timeout: 5))
        XCTAssertTrue(start.isEnabled)
        start.tap()

        let title = app.staticTexts["toastty-mobile-conversation-title"]
        XCTAssertTrue(title.waitForExistence(timeout: 15))
        XCTAssertEqual(title.label, "New Claude session")
        app.navigationBars.firstMatch.buttons.firstMatch.tap()
        let session = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "New Claude session")).firstMatch
        XCTAssertTrue(session.waitForExistence(timeout: 5))
        XCTAssertTrue(session.label.contains("fixture-notes-2.txt"), "The remaining file reached the start request")
        attachScreenshot(named: "fixture-new-session-attachment-only-started", of: app)
    }

    func testNewCursorSessionStartsWithTheSelectedModelAndOpensTheConversation() {
        let app = launchFixtureApp()
        openWorkspace(toasttyWorkspaceID, in: app)
        let newSession = app.buttons["toastty-mobile-workspace-new-session"]
        XCTAssertTrue(newSession.waitForExistence(timeout: 5))
        newSession.tap()

        let start = app.buttons["toastty-mobile-new-session-start"]
        XCTAssertTrue(start.waitForExistence(timeout: 5))
        let cursor = app.buttons["toastty-mobile-new-session-agent-cursor"]
        XCTAssertTrue(cursor.waitForExistence(timeout: 5))
        cursor.tap()
        XCTAssertFalse(app.buttons["toastty-mobile-new-session-effort"].exists)
        let model = app.buttons["toastty-mobile-new-session-model"]
        XCTAssertTrue(model.exists)
        model.tap()
        let auto = app.buttons["auto"]
        XCTAssertTrue(auto.waitForExistence(timeout: 5))
        auto.tap()
        XCTAssertTrue(waitUntil(timeout: 5) { model.value as? String == "auto" })
        XCTAssertFalse(start.isEnabled)

        let message = app.textViews["toastty-mobile-new-session-message"]
        XCTAssertTrue(message.waitForExistence(timeout: 5))
        message.tap()
        message.typeText("Fix the flaky Cursor picker test")
        XCTAssertTrue(waitUntil(timeout: 5) { start.isEnabled })
        attachScreenshot(named: "fixture-new-cursor-session-form", of: app)
        start.tap()

        let conversationTitle = app.staticTexts["toastty-mobile-conversation-title"]
        XCTAssertTrue(conversationTitle.waitForExistence(timeout: 15))
        XCTAssertEqual(conversationTitle.label, "New Cursor session")
        XCTAssertFalse(start.exists)
        let profile = app.staticTexts["toastty-mobile-session-execution-profile"]
        XCTAssertTrue(profile.waitForExistence(timeout: 5))
        XCTAssertEqual(profile.label, "Model: auto")
        attachScreenshot(named: "fixture-new-cursor-session-opened", of: app)

        app.navigationBars.firstMatch.buttons.firstMatch.tap()
        XCTAssertTrue(app.descendants(matching: .any)["toastty-mobile-workspace-detail"].waitForExistence(timeout: 5))
        let session = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "New Cursor session"))
            .firstMatch
        XCTAssertTrue(session.waitForExistence(timeout: 5))
        XCTAssertTrue(session.label.contains("Fix the flaky Cursor picker test"))
    }

    /// A Mac without task creation keeps Home's ＋ on New Session.
    func testNewSessionFromHomeStartsInTheChosenWorkspace() {
        // Starts are remembered across launches, so pin the last workspace
        // for this launch to make the switch below a real one.
        let app = launchFixtureApp(
            launchArguments: ["-toastty-mobile-new-session-last-workspace", toasttyWorkspaceID],
            environment: ["TOASTTY_MOBILE_FIXTURE_TASK_CREATE": "unsupported"]
        )
        let newSession = app.buttons["toastty-mobile-home-new-session"]
        XCTAssertTrue(newSession.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["toastty-mobile-home-new-task"].exists)
        attachScreenshot(named: "fixture-new-session-home", of: app)
        newSession.tap()

        let start = app.buttons["toastty-mobile-new-session-start"]
        XCTAssertTrue(start.waitForExistence(timeout: 5))
        let workspace = app.buttons["toastty-mobile-new-session-workspace"]
        XCTAssertTrue(workspace.waitForExistence(timeout: 5))
        XCTAssertEqual(workspace.value as? String, "toastty")
        workspace.tap()
        let research = app.buttons["herdr research"]
        XCTAssertTrue(research.waitForExistence(timeout: 5))
        attachScreenshot(named: "fixture-new-session-home-workspace-menu", of: app)
        research.tap()
        XCTAssertTrue(waitUntil(timeout: 5) { workspace.value as? String == "herdr research" })

        // The last agent used is remembered across launches, so pick one.
        let claude = app.buttons["toastty-mobile-new-session-agent-claude"]
        XCTAssertTrue(claude.waitForExistence(timeout: 5))
        claude.tap()
        let message = app.textViews["toastty-mobile-new-session-message"]
        XCTAssertTrue(message.waitForExistence(timeout: 5))
        message.tap()
        message.typeText("Summarize the herdr notes")
        XCTAssertTrue(waitUntil(timeout: 5) { start.isEnabled })
        attachScreenshot(named: "fixture-new-session-home-form", of: app)
        start.tap()

        let conversationTitle = app.staticTexts["toastty-mobile-conversation-title"]
        XCTAssertTrue(conversationTitle.waitForExistence(timeout: 15))
        XCTAssertEqual(conversationTitle.label, "New Claude session")

        // The new session is listed in the workspace that was picked.
        app.navigationBars.firstMatch.buttons.firstMatch.tap()
        openWorkspace(researchWorkspaceID, in: app)
        XCTAssertTrue(app.descendants(matching: .any)["toastty-mobile-workspace-detail"].waitForExistence(timeout: 5))
        XCTAssertTrue(
            app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "New Claude session"))
                .firstMatch.waitForExistence(timeout: 5)
        )
        attachScreenshot(named: "fixture-new-session-home-listed", of: app)
    }

    func testNewTaskFromHomeChoosesAgentModelAndEffortAndCreatesATask() {
        let app = launchFixtureApp()
        let newTask = app.buttons["toastty-mobile-home-new-task"]
        XCTAssertTrue(newTask.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["toastty-mobile-home-new-session"].exists)
        newTask.tap()

        let create = app.buttons["toastty-mobile-new-task-create"]
        XCTAssertTrue(create.waitForExistence(timeout: 5))
        XCTAssertFalse(create.isEnabled, "A task needs its text")
        let workspace = app.buttons["toastty-mobile-new-task-workspace"]
        XCTAssertEqual(workspace.value as? String, "toastty")
        // The Mac's quick entry choice: its last preset, one pill per part.
        let agent = app.buttons["toastty-mobile-new-task-agent"]
        let model = app.buttons["toastty-mobile-new-task-model"]
        let effort = app.buttons["toastty-mobile-new-task-effort"]
        func pillValues() -> [String?] { [agent, model, effort].map { $0.value as? String } }
        XCTAssertEqual(pillValues(), ["Codex", "gpt-6.1-sol", "high"])
        XCTAssertTrue(app.descendants(matching: .any)["toastty-mobile-new-task-footer"].exists)
        attachScreenshot(named: "fixture-new-task-empty", of: app)

        // A Frequent chip sets all three.
        app.buttons["toastty-mobile-new-task-frequent-0"].tap()
        XCTAssertTrue(waitUntil(timeout: 5) { pillValues() == ["Claude", "opus-5.5", "xhigh"] })

        // Effort is one tap away and lists only Claude's efforts.
        effort.tap()
        let maxEffort = app.buttons["max"]
        XCTAssertTrue(maxEffort.waitForExistence(timeout: 5))
        attachScreenshot(named: "fixture-new-task-effort-menu", of: app)
        maxEffort.tap()
        XCTAssertTrue(waitUntil(timeout: 5) { effort.value as? String == "max" })

        model.tap()
        let sonnet = app.buttons["sonnet-5.5"]
        XCTAssertTrue(sonnet.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Other…"].exists)
        attachScreenshot(named: "fixture-new-task-model-menu", of: app)
        sonnet.tap()
        XCTAssertTrue(waitUntil(timeout: 5) { pillValues() == ["Claude", "sonnet-5.5", "max"] })

        // Codex lists neither sonnet nor max, so both go back to Default.
        agent.tap()
        let codex = app.buttons["Codex"]
        XCTAssertTrue(codex.waitForExistence(timeout: 5))
        attachScreenshot(named: "fixture-new-task-agent-menu", of: app)
        codex.tap()
        XCTAssertTrue(waitUntil(timeout: 5) { pillValues() == ["Codex", "Default", "Default"] })
        effort.tap()
        XCTAssertTrue(app.buttons["xhigh"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["max"].exists, "Codex does not take max")
        app.buttons["xhigh"].tap()
        XCTAssertTrue(waitUntil(timeout: 5) { effort.value as? String == "xhigh" })

        workspace.tap()
        let research = app.buttons["herdr research"]
        XCTAssertTrue(research.waitForExistence(timeout: 5))
        research.tap()
        XCTAssertTrue(waitUntil(timeout: 5) { workspace.value as? String == "herdr research" })

        let text = app.textViews["toastty-mobile-new-task-text"]
        text.tap()
        text.typeText("Composer keeps a blank line after send on iPad split view.")
        XCTAssertTrue(waitUntil(timeout: 5) { create.isEnabled })
        attachScreenshot(named: "fixture-new-task-filled", of: app)
        create.tap()

        let notice = app.staticTexts["toastty-subspace-done-notice"]
        XCTAssertTrue(notice.waitForExistence(timeout: 10))
        XCTAssertEqual(notice.label, "Task saved on your Mac. It's setting up now.")
        XCTAssertTrue(app.descendants(matching: .any)["toastty-mobile-new-task-sheet"].waitForNonExistence(timeout: 5))
        attachScreenshot(named: "fixture-new-task-created", of: app)

        // New Session stays on the workspace screen's ＋.
        openWorkspace(toasttyWorkspaceID, in: app)
        let newSession = app.buttons["toastty-mobile-workspace-new-session"]
        XCTAssertTrue(newSession.waitForExistence(timeout: 5))
        newSession.tap()
        XCTAssertTrue(app.buttons["toastty-mobile-new-session-start"].waitForExistence(timeout: 5))
    }

    func testSharedDraftLinkOpensThePrefilledNewTaskSheet() throws {
        let app = launchFixtureApp(environment: ["TOASTTY_MOBILE_FIXTURE_SHARED_DRAFT": "link"])
        XCTAssertTrue(app.descendants(matching: .any)["toastty-mobile-home"].waitForExistence(timeout: 10))
        let create = app.buttons["toastty-mobile-new-task-create"]
        XCTAssertFalse(create.exists, "A draft opened by its link waits for the link")

        let link = try XCTUnwrap(URL(string: "toastty-mobile-dev://shared-draft/\(sharedDraftID)"))
        app.open(link)
        XCTAssertTrue(create.waitForExistence(timeout: 10))
        let text = app.textViews["toastty-mobile-new-task-text"]
        XCTAssertTrue(text.waitForExistence(timeout: 5))
        XCTAssertEqual(text.value as? String, "Toastty fixture page\nhttps://example.com/toastty")
        XCTAssertTrue(app.staticTexts["Shared screenshot.png"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["toastty-mobile-new-task-error"].exists,
                      "The sheet says what the share left out")
        XCTAssertTrue(waitUntil(timeout: 5) { create.isEnabled })
        attachScreenshot(named: "fixture-new-task-shared-draft", of: app)
        create.tap()

        let notice = app.staticTexts["toastty-subspace-done-notice"]
        XCTAssertTrue(notice.waitForExistence(timeout: 10))
        XCTAssertEqual(notice.label, "Task saved on your Mac. It's setting up now.")
    }

    /// A Mac without task creation opens shared content in New Session, and
    /// the link an earlier share extension built still works.
    func testSharedDraftLinkOpensThePrefilledNewSessionSheet() throws {
        let app = launchFixtureApp(environment: [
            "TOASTTY_MOBILE_FIXTURE_SHARED_DRAFT": "link",
            "TOASTTY_MOBILE_FIXTURE_TASK_CREATE": "unsupported",
        ])
        XCTAssertTrue(app.descendants(matching: .any)["toastty-mobile-home"].waitForExistence(timeout: 10))
        let start = app.buttons["toastty-mobile-new-session-start"]
        XCTAssertFalse(start.exists, "A draft opened by its link waits for the link")

        let link = try XCTUnwrap(URL(string: "toastty-mobile-dev://new-session/\(sharedDraftID)"))
        app.open(link)
        XCTAssertTrue(start.waitForExistence(timeout: 10))
        let message = app.textViews["toastty-mobile-new-session-message"]
        XCTAssertTrue(message.waitForExistence(timeout: 5))
        XCTAssertEqual(message.value as? String, "Toastty fixture page\nhttps://example.com/toastty")
        XCTAssertTrue(app.staticTexts["Shared screenshot.png"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["toastty-mobile-new-session-error"].exists,
                      "The sheet says what the share left out")
        let claude = app.buttons["toastty-mobile-new-session-agent-claude"]
        XCTAssertTrue(claude.waitForExistence(timeout: 5))
        claude.tap()
        XCTAssertTrue(waitUntil(timeout: 5) { start.isEnabled })
        attachScreenshot(named: "fixture-shared-draft-sheet", of: app)
        start.tap()

        let title = app.staticTexts["toastty-mobile-conversation-title"]
        XCTAssertTrue(title.waitForExistence(timeout: 15))
        XCTAssertEqual(title.label, "New Claude session")
    }

    func testWaitingSharedDraftOpensWhenTheAppStarts() {
        let app = launchFixtureApp(environment: ["TOASTTY_MOBILE_FIXTURE_SHARED_DRAFT": "waiting"])
        let create = app.buttons["toastty-mobile-new-task-create"]
        XCTAssertTrue(create.waitForExistence(timeout: 10))
        let text = app.textViews["toastty-mobile-new-task-text"]
        XCTAssertTrue(text.waitForExistence(timeout: 5))
        XCTAssertEqual(text.value as? String, "Toastty fixture page\nhttps://example.com/toastty")
        XCTAssertTrue(app.staticTexts["Shared screenshot.png"].exists)
        attachScreenshot(named: "fixture-shared-draft-waiting", of: app)

        app.buttons["toastty-mobile-new-task-cancel"].tap()
        XCTAssertTrue(create.waitForNonExistence(timeout: 5))
    }

    func testSwipeInfoOpensTheDetailSheet() {
        let app = launchFixtureApp()
        showAllSessions(in: app)
        let row = app.buttons["toastty-mobile-grouped-card-\(pendingInteractionID)"]
        XCTAssertTrue(scrollHomeTo(row, in: app))
        row.swipeLeft()
        let info = app.buttons["toastty-session-swipe-info-\(pendingInteractionID)"]
        XCTAssertTrue(info.waitForExistence(timeout: 5))
        info.tap()

        let sheet = app.descendants(matching: .any)["toastty-session-info-sheet"]
        XCTAssertTrue(sheet.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["~/GiantThings/repos/toastty"].exists)
        XCTAssertTrue(app.staticTexts["needs approval"].exists)
        attachScreenshot(named: "fixture-session-info-sheet", of: app)
        sheet.swipeDown()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
        XCTAssertFalse(app.descendants(matching: .any)["toastty-mobile-workspace-detail"].exists)
    }

    func testSwipeRightMarksASubspaceDone() {
        let app = launchFixtureApp()
        showAllSessions(in: app)
        let row = app.buttons["toastty-subspace-row-\(readySubspaceID)"]
        XCTAssertTrue(scrollHomeTo(row, in: app))
        // A full swipe performs Done itself; a shorter one reveals the button.
        row.swipeRight()
        let done = app.buttons["toastty-subspace-swipe-done-\(readySubspaceID)"]
        if done.waitForExistence(timeout: 2) { done.tap() }

        let notice = app.staticTexts["toastty-subspace-done-notice"]
        XCTAssertTrue(notice.waitForExistence(timeout: 5))
        XCTAssertEqual(notice.label, "Marked done")
        XCTAssertTrue(waitForLabelContaining(row, "task space, done"))
        app.buttons["toastty-subspace-done-undo"].tap()
        XCTAssertTrue(waitForLabelContaining(row, "task space, ready"))

        // A working subspace's mark is not a checkbox, so it has no swipe.
        let working = app.buttons["toastty-subspace-row-\(workingSubspaceID)"]
        XCTAssertTrue(scrollHomeTo(working, in: app))
        working.swipeRight()
        XCTAssertFalse(app.buttons["toastty-subspace-swipe-done-\(workingSubspaceID)"].waitForExistence(timeout: 2))
    }

    func testSessionRowLongPressShowsDetailCard() {
        let app = launchFixtureApp()
        let row = app.buttons["toastty-mobile-grouped-card-\(pendingInteractionID)"]
        XCTAssertTrue(scrollHomeTo(row, in: app))
        row.press(forDuration: 1.2)

        // The preview's container identifier is not reliably exposed, but its
        // menu and text are; context-menu previews expose text as generic
        // elements rather than static texts.
        XCTAssertTrue(app.buttons["Copy Path"].waitForExistence(timeout: 5))
        for label in ["needs approval", "~/GiantThings/repos/toastty", "claude"] {
            XCTAssertTrue(
                app.descendants(matching: .any)
                    .matching(NSPredicate(format: "label == %@", label)).firstMatch.exists,
                "The detail card should show \(label)"
            )
        }
        attachScreenshot(named: "fixture-session-detail-card", of: app)

        app.buttons["Open"].tap()
        XCTAssertTrue(waitForLabel(app.staticTexts["toastty-mobile-conversation-title"], "Mobile gateway design"))
    }

    func testWaitingSessionRowAndCardSayWhatItWaitsOn() {
        let app = launchFixtureApp()
        let row = app.buttons["toastty-mobile-grouped-card-\(activeResearchConversationID)"]
        XCTAssertTrue(scrollHomeTo(row, in: app))
        // The row stays a working row and says what it waits on.
        XCTAssertTrue(row.label.contains("working, waiting on 2 sub-agents · 1 background process"), row.label)
        attachScreenshot(named: "fixture-waiting-row", of: app)

        row.press(forDuration: 1.2)
        XCTAssertTrue(app.buttons["Open"].waitForExistence(timeout: 5))
        for label in ["Waiting on 2 sub-agents · 1 process", "reviewer", "npm test -- unread"] {
            XCTAssertTrue(
                app.descendants(matching: .any)
                    .matching(NSPredicate(format: "label CONTAINS %@", label)).firstMatch.exists,
                "The detail card should show \(label)"
            )
        }
        attachScreenshot(named: "fixture-waiting-detail-card", of: app)
    }

    func testNextButtonSitsBesidePanelsAndOpensSessionsThatNeedYou() {
        let app = launchFixtureApp()
        let row = app.buttons["toastty-mobile-grouped-card-\(openPromptConversationID)"]
        XCTAssertTrue(scrollHomeTo(row, in: app))
        row.tap()

        let title = app.staticTexts["toastty-mobile-conversation-title"]
        XCTAssertTrue(waitForLabel(title, "Changelog + tag"))
        assertReadyMessageStartsWithContext(in: app)
        attachScreenshot(named: "fixture-ready-message-start-from-home", of: app)
        let panels = app.buttons["toastty-conversation-panels"]
        let next = app.buttons["toastty-conversation-next"]
        XCTAssertTrue(panels.waitForExistence(timeout: 5))
        XCTAssertTrue(next.exists)
        XCTAssertTrue(panels.isHittable)
        XCTAssertTrue(next.isHittable)
        XCTAssertGreaterThanOrEqual(next.frame.minX, panels.frame.maxX)
        XCTAssertEqual(next.value as? String, "6 need you")
        attachScreenshot(named: "fixture-conversation-next-and-panels", of: app)

        let jumpToLatest = app.buttons["toastty-mobile-transcript-jump-latest"]
        jumpToLatest.tap()
        XCTAssertTrue(jumpToLatest.waitForNonExistence(timeout: 5))

        // Tap opens the most urgent session: the one waiting on approval.
        next.tap()
        XCTAssertTrue(waitForLabel(title, "Mobile gateway design"))

        // Touch and hold lists the queue to choose from.
        next.press(forDuration: 1.2)
        // Native menu actions expose their visible title on iOS 27, but do
        // not retain the SwiftUI accessibility identifier.
        let choice = app.buttons.matching(
            NSPredicate(format: "label CONTAINS %@", "Changelog + tag")
        ).firstMatch
        XCTAssertTrue(choice.waitForExistence(timeout: 5))
        attachScreenshot(named: "fixture-conversation-next-menu", of: app)
        choice.tap()
        XCTAssertTrue(waitForLabel(title, "Changelog + tag"))
        assertReadyMessageStartsWithContext(in: app)
        attachScreenshot(named: "fixture-ready-message-start-from-next", of: app)

        // Next replaced the conversation instead of pushing, so Back
        // returns straight to Home.
        app.navigationBars.firstMatch.buttons.firstMatch.tap()
        XCTAssertTrue(app.descendants(matching: .any)["toastty-mobile-home"].waitForExistence(timeout: 5))
        XCTAssertTrue(title.waitForNonExistence(timeout: 5))
    }

    func testNextWaitsForCatchUpThenOpensTheLatestResponseStart() {
        let app = openEntryLoadingConversation(mode: "catch-up")
        let latest = app.descendants(matching: .any)["toastty-mobile-transcript-row-4"]
        XCTAssertFalse(latest.exists)
        app.buttons["toastty-mobile-fixture-entry-load-0"].tap()
        XCTAssertTrue(latest.waitForExistence(timeout: 5))
        // The phone shows no banner while it catches up, so the chat does
        // not move.
        XCTAssertFalse(app.descendants(matching: .any)["toastty-mobile-transcript-resyncing"].exists)
        app.buttons["toastty-mobile-fixture-entry-load-1"].tap()
        assertReadyMessageStartsWithContext(in: app, sequence: 4)
        attachScreenshot(named: "entry-catch-up-latest-response", of: app)
    }

    func testNextResolvesPhaseOnlyRebuildAndOfflineEntryCompletion() {
        for mode in ["phase-only", "rebuilt", "reconnect"] {
            let app = openEntryLoadingConversation(mode: mode)
            app.buttons["toastty-mobile-fixture-entry-load-0"].tap()
            assertReadyMessageStartsWithContext(in: app, sequence: 4)
            attachScreenshot(named: "entry-\(mode)-latest-response", of: app)
            app.terminate()
        }
    }

    func testReaderScrollDuringNextCatchUpKeepsTheChosenPosition() {
        let app = openEntryLoadingConversation(mode: "catch-up")
        let transcript = app.scrollViews["toastty-mobile-transcript"]
        let previous = app.descendants(matching: .any)["toastty-mobile-transcript-row-2"]
        transcript.swipeDown()
        transcript.swipeDown()
        XCTAssertTrue(previous.isHittable)
        let previousFrame = previous.frame
        let previousViewport = transcript.frame
        let previousTop = max(previousViewport.minY, app.navigationBars.firstMatch.frame.maxY)
        attachScreenshot(named: "entry-reader-before-completion", of: app)
        app.buttons["toastty-mobile-fixture-entry-load-0"].tap()
        app.buttons["toastty-mobile-fixture-entry-load-1"].tap()
        XCTAssertTrue(app.buttons["toastty-mobile-fixture-entry-load-1"].waitForNonExistence(timeout: 5))
        let latest = app.descendants(matching: .any)["toastty-mobile-transcript-row-4"]
        XCTAssertTrue(latest.waitForExistence(timeout: 5))
        XCTAssertTrue(waitUntil(timeout: 5) {
            previous.isHittable && latest.frame.minY > transcript.frame.maxY
        })
        // The scroll view extends under navigation once the banner disappears.
        // Compare against the visible top in both states, as entry tests do.
        let currentTop = max(transcript.frame.minY, app.navigationBars.firstMatch.frame.maxY)
        XCTAssertEqual(previous.frame.minY - currentTop, previousFrame.minY - previousTop, accuracy: 12)
        attachScreenshot(named: "entry-reader-position-preserved", of: app)
    }

    func testJumpToLatestDuringNextCatchUpKeepsTheExplicitDestination() {
        let app = openEntryLoadingConversation(mode: "catch-up")
        let transcript = app.scrollViews["toastty-mobile-transcript"]
        transcript.swipeDown()
        transcript.swipeDown()
        let jump = app.buttons["toastty-mobile-transcript-jump-latest"]
        XCTAssertTrue(jump.waitForExistence(timeout: 5))
        jump.tap()
        XCTAssertTrue(jump.waitForNonExistence(timeout: 5))
        app.buttons["toastty-mobile-fixture-entry-load-0"].tap()
        app.buttons["toastty-mobile-fixture-entry-load-1"].tap()
        let latestChunks = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "toastty-mobile-transcript-row-4")
        )
        XCTAssertTrue(waitUntil(timeout: 5) { latestChunks.allElementsBoundByIndex.last?.isHittable == true })
        XCTAssertFalse(jump.exists)
        attachScreenshot(named: "entry-explicit-jump-preserved", of: app)
    }

    private func openEntryLoadingConversation(mode: String) -> XCUIApplication {
        let app = launchFixtureApp(environment: ["TOASTTY_MOBILE_FIXTURE_ENTRY_LOAD": mode])
        let row = app.buttons["toastty-mobile-grouped-card-\(pendingInteractionID)"]
        XCTAssertTrue(scrollHomeTo(row, in: app))
        row.tap()
        let next = app.buttons["toastty-conversation-next"]
        XCTAssertTrue(next.waitForExistence(timeout: 5))
        // The fixture has exactly one other unread session, so this exercises
        // the primary Next tap, including the conversation identity change.
        next.tap()
        XCTAssertTrue(waitForLabel(app.staticTexts["toastty-mobile-conversation-title"], "Changelog + tag"))
        XCTAssertTrue(app.buttons["toastty-mobile-fixture-entry-load-0"].waitForExistence(timeout: 5))
        return app
    }

    func testReadyResponseOpensWithItsCollapsedWorkCardAboveIt() {
        for historyCount in [0, 200] {
            let app = launchFixtureApp(environment: [
                "TOASTTY_MOBILE_FIXTURE_READY_WORK": "1",
                "TOASTTY_MOBILE_FIXTURE_READY_HISTORY": historyCount > 0 ? "1" : "0",
            ])
            let row = app.buttons["toastty-mobile-grouped-card-\(openPromptConversationID)"]
            XCTAssertTrue(scrollHomeTo(row, in: app))
            row.tap()

            let message = app.descendants(matching: .any)["toastty-mobile-transcript-row-\(historyCount + 15)"]
            let work = app.buttons["toastty-mobile-transcript-turn-\(historyCount + 12)"]
            XCTAssertTrue(message.waitForExistence(timeout: 5))
            XCTAssertTrue(work.waitForExistence(timeout: 5))
            let showsWorkContext = waitUntil(timeout: 5) {
                let top = max(
                    app.scrollViews["toastty-mobile-transcript"].frame.minY,
                    app.navigationBars.firstMatch.frame.maxY
                )
                return work.isHittable && work.frame.minY >= top - 2
                    && work.frame.minY <= top + 16
                    // The work button's touch bounds include its vertical padding.
                    && message.frame.minY >= work.frame.maxY - 8
                    && message.frame.minY <= top + 100
            }
            print("ENTRY_WORK_FRAMES work=\(work.frame) response=\(message.frame) transcript=\(app.scrollViews["toastty-mobile-transcript"].frame) navigation=\(app.navigationBars.firstMatch.frame)")
            attachScreenshot(named: "fixture-ready-response-with-work-card", of: app)
            XCTAssertTrue(showsWorkContext, "The unread response should open below its visible work card")
            XCTAssertEqual(work.value as? String, "Collapsed")

            // Expanding and collapsing the card must not restart entry scrolling.
            work.tap()
            XCTAssertTrue(waitUntil(timeout: 5) { work.value as? String == "Expanded" })
            work.tap()
            XCTAssertTrue(waitUntil(timeout: 5) { work.value as? String == "Collapsed" })
            let latest = app.buttons["toastty-mobile-transcript-jump-latest"]
            XCTAssertTrue(latest.waitForExistence(timeout: 5))
            latest.tap()
            XCTAssertTrue(latest.waitForNonExistence(timeout: 5))
        }
    }

    func testReadyResponseInLongHistoryShowsPrecedingContext() {
        let app = launchFixtureApp(environment: ["TOASTTY_MOBILE_FIXTURE_READY_HISTORY": "1"])
        let row = app.buttons["toastty-mobile-grouped-card-\(openPromptConversationID)"]
        XCTAssertTrue(scrollHomeTo(row, in: app))
        row.tap()
        assertReadyMessageStartsWithContext(in: app, sequence: 213)
        // Late lazy estimates must not move a reader after the entry settles.
        let settledAt = Date().addingTimeInterval(2.5)
        XCTAssertTrue(waitUntil(timeout: 4) { Date() >= settledAt })
        assertReadyMessageStartsWithContext(in: app, sequence: 213)
        attachScreenshot(named: "fixture-ready-response-long-history", of: app)

        let latest = app.buttons["toastty-mobile-transcript-jump-latest"]
        latest.tap()
        XCTAssertTrue(latest.waitForNonExistence(timeout: 5))
        app.navigationBars.firstMatch.buttons.firstMatch.tap()
        XCTAssertTrue(scrollHomeTo(row, in: app))
        row.tap()
        assertReadyMessageStartsWithContext(in: app, sequence: 213)
    }

    func testWorkingSessionStillOpensAtLiveEdge() {
        let app = launchFixtureApp()
        let row = app.buttons["toastty-mobile-grouped-card-\(workingConversationID)"]
        XCTAssertTrue(scrollHomeTo(row, in: app))
        row.tap()
        XCTAssertTrue(app.staticTexts["toastty-mobile-conversation-title"].waitForExistence(timeout: 5))

        let tail = app.descendants(matching: .any)["toastty-mobile-transcript-row-14"]
        XCTAssertTrue(tail.waitForExistence(timeout: 5))
        XCTAssertTrue(waitUntil(timeout: 5) { tail.isHittable })
        XCTAssertFalse(app.buttons["toastty-mobile-transcript-jump-latest"].exists)
        attachScreenshot(named: "fixture-working-session-live-edge", of: app)
    }

    func testShortReadyResponseKeepsLiveEdgeWhenKeyboardOpens() {
        let app = launchFixtureApp(
            environment: [
                "TOASTTY_MOBILE_FIXTURE_SCENARIO": "gated-send",
                "TOASTTY_MOBILE_FIXTURE_SHORT_READY_RESPONSE": "1",
            ]
        )
        openGatedSendConversation(in: app)
        let response = app.descendants(matching: .any)["toastty-mobile-transcript-row-13"]
        XCTAssertTrue(response.waitForExistence(timeout: 5))
        XCTAssertTrue(response.isHittable)

        composerInput(in: app).tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(waitUntil(timeout: 5) {
            response.isHittable && response.frame.maxY <= composerInput(in: app).frame.minY + 2
        }, "A short ready response should keep its bottom above the composer after the keyboard opens")
        XCTAssertFalse(app.buttons["toastty-mobile-transcript-jump-latest"].exists)
        attachScreenshot(named: "fixture-short-ready-response-keyboard", of: app)
    }

    func testFixtureHomeAtEveryAccessibilityContentSize() {
        for category in accessibilityContentSizeCategories {
            let app = launchFixtureApp(
                launchArguments: ["-UIPreferredContentSizeCategoryName", category.rawValue]
            )

            let home = app.descendants(matching: .any)["toastty-mobile-home"]
            XCTAssertTrue(
                home.waitForExistence(timeout: 10),
                "Home must load at \(category.rawValue)"
            )
            XCTAssertTrue(app.buttons["toastty-mobile-settings-button"].isHittable)
            XCTAssertEqual(
                app.descendants(matching: .any)["toastty-mobile-connection"].label,
                "Connection live to mac-studio"
            )
            let approvalCard = app.buttons[
                "toastty-mobile-grouped-card-\(pendingInteractionID)"
            ]
            XCTAssertTrue(scrollHomeTo(approvalCard, in: app))
            XCTAssertTrue(approvalCard.label.contains("needs approval"))
            XCTAssertTrue(approvalCard.label.contains("Allow Toastty to run the focused iOS tests?"))
            XCTAssertTrue(approvalCard.label.contains("~/GiantThings/repos/toastty"))
            app.terminate()
        }
    }

    func testTranscriptUserMessageSupportsSelectionAndCopy() {
        assertTranscriptSelectionAndCopy(sequence: 12, isUser: true)
    }

    func testTranscriptAssistantMessageSupportsSelectionAndCopy() {
        assertTranscriptSelectionAndCopy(sequence: 11, isUser: false)
    }

    func testTranscriptSelectionAndCopyWhileComposerIsFocused() {
        assertTranscriptSelectionAndCopy(sequence: 12, isUser: true, focusComposer: true)
    }

    private func assertTranscriptSelectionAndCopy(sequence: Int, isUser: Bool, focusComposer: Bool = false) {
        UIPasteboard.general.string = ""
        let app = launchFixtureApp(
            environment: ["TOASTTY_MOBILE_FIXTURE_SCENARIO": "gated-send"]
        )
        openGatedSendConversation(in: app)
        let row = app.descendants(matching: .any)["toastty-mobile-transcript-row-\(sequence)"]
        XCTAssertTrue(scrollToOlder(row, in: app))
        let text = row.textViews.firstMatch
        XCTAssertTrue(text.waitForExistence(timeout: 5))
        XCTAssertFalse(text.otherElements.matching(NSPredicate(format: "label CONTAINS 'scroll bar'")).firstMatch.exists,
                       "Non-scrolling transcript text must not expose its own scroll controls")
        // A row can be hittable under an overlay. Move its first line into the
        // visible area, with extra space if the keyboard will open.
        let transcript = app.scrollViews["toastty-mobile-transcript"]
        let top = app.navigationBars.firstMatch.frame.maxY + 30
        let bottom = focusComposer ? top + 130 : composerInput(in: app).frame.minY - 30
        for _ in 0..<10 {
            let selectionY = text.frame.minY + 11
            if (top...bottom).contains(selectionY) { break }
            let start = transcript.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 5, dy: 350))
            let end = start.withOffset(CGVector(dx: 0, dy: selectionY < top ? 80 : -80))
            // Hold at the endpoint to stop momentum from carrying the text
            // behind navigation after the drag ends.
            start.press(forDuration: 0.1, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.5)
        }
        if focusComposer {
            composerInput(in: app).tap()
            XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        }
        let selectionY = text.frame.minY + 11
        XCTAssertGreaterThan(selectionY, app.navigationBars.firstMatch.frame.maxY)
        XCTAssertLessThan(selectionY, composerInput(in: app).frame.minY, "The selected line must be above the composer")
        let point = text.coordinate(withNormalizedOffset: .zero).withOffset(
            CGVector(dx: text.frame.width * 0.25, dy: 11)
        )
        point.press(forDuration: 1.2)
        let copy = app.menuItems["Copy"]
        guard copy.waitForExistence(timeout: 5) else {
            return XCTFail("Copy menu did not open: \(app.debugDescription)")
        }
        XCTAssertFalse(app.keyboards.firstMatch.exists, "Selecting transcript text must not edit it")
        attachScreenshot(named: "transcript-\(isUser ? "user" : "assistant")-selection", of: app)
        copy.tap()

        let input = composerInput(in: app)
        input.tap()
        input.press(forDuration: 1.2)
        let paste = app.menuItems["Paste"]
        guard paste.waitForExistence(timeout: 5) else {
            return XCTFail("Paste menu did not open: \(app.debugDescription)")
        }
        paste.tap()
        let copied = input.value as? String ?? ""
        let source = isUser ? "This message came from a paired mobile device." : "Transcript ready"
        XCTAssertFalse(copied.isEmpty)
        XCTAssertTrue(source.contains(copied), "Copy must preserve the selected transcript text: \(copied)")
        XCTAssertLessThan(copied.count, source.count, "A long press must select part of the message")
        attachScreenshot(named: "transcript-\(isUser ? "user" : "assistant")-copied", of: app)
    }

    func testFixtureTranscriptPreservesContentWithoutHistoricalStatusRows() {
        let app = launchFixtureConversation()
        let transcript = app.descendants(matching: .any)["toastty-mobile-transcript"]
        XCTAssertTrue(transcript.waitForExistence(timeout: 5))

        XCTAssertFalse(app.buttons["toastty-mobile-transcript-expand-13"].exists)

        // The settled turn's work opens folded behind its strip; expand it so
        // every event row is reachable, then return to the live tail.
        let workStrip = app.buttons["toastty-mobile-transcript-turn-2"]
        XCTAssertTrue(scrollToOlder(workStrip, in: app))
        XCTAssertTrue(workStrip.label.contains("worked"))
        XCTAssertTrue(workStrip.label.contains("1 tool call"))
        XCTAssertFalse(
            app.descendants(matching: .any)["toastty-mobile-transcript-row-3"].exists,
            "Folded work rows stay out of the transcript until expanded"
        )
        workStrip.tap()
        XCTAssertTrue(
            app.descendants(matching: .any)["toastty-mobile-transcript-row-3"]
                .waitForExistence(timeout: 5),
            "Expanding the strip must reveal the turn's work rows"
        )
        let jumpToLatest = app.buttons["toastty-mobile-transcript-jump-latest"]
        XCTAssertTrue(jumpToLatest.waitForExistence(timeout: 5))
        jumpToLatest.tap()
        XCTAssertTrue(jumpToLatest.waitForNonExistence(timeout: 5))

        let expectedRows: [(UInt64, String)] = [
            (1, "session connected"),
            (2, "Extract the gateway protocol"),
            (3, "inspect the shared contract"),
            (6, "Transcript QA"),
            (7, "Choose the safe rollout strategy"),
            (9, "interaction resolved"),
            (10, "session resumed"),
            (11, "Transcript ready"),
            (12, "sent remotely"),
            (13, "Full transcript tail remains visible"),
            (14, "Choose the safe rollout strategy"),
        ]
        for (sequence, labelFragment) in expectedRows.reversed() {
            let row = app.descendants(matching: .any)["toastty-mobile-transcript-row-\(sequence)"]
            XCTAssertTrue(
                scrollToOlder(row, in: app, requireHittable: false),
                "Expected stable transcript row identifier for sequence \(sequence)"
            )
            XCTAssertTrue(
                row.label.localizedCaseInsensitiveContains(labelFragment),
                "Sequence \(sequence) should expose its semantic content to accessibility; got \(row.label)"
            )
        }
        XCTAssertFalse(app.descendants(matching: .any)["toastty-mobile-transcript-row-8"].exists)
        let oldestRow = app.descendants(matching: .any)["toastty-mobile-transcript-row-1"]
        XCTAssertTrue(
            scrollToOlder(oldestRow, in: app),
            "Scrolling forward should start from a visible oldest-row anchor"
        )
        let toolDisclosure = app.buttons["toastty-mobile-transcript-tool-4"]
        XCTAssertTrue(scrollToNewer(toolDisclosure, in: app))
        XCTAssertTrue(toolDisclosure.label.contains("1 tool call"))

        let interaction = app.descendants(matching: .any)["toastty-mobile-readonly-interaction"]
        XCTAssertTrue(scrollToNewer(interaction, in: app))
        XCTAssertTrue(interaction.label.contains("Respond on the desktop"))
        XCTAssertFalse(app.buttons["Canary"].exists)
        XCTAssertFalse(app.buttons["All workspaces"].exists)
        attachScreenshot(named: "fixture-transcript-event-kinds", of: app)
    }

    func testFixtureToolCardExpandsDetailsInlineWithoutPresentingSheet() {
        let app = launchFixtureApp(
            environment: ["TOASTTY_MOBILE_FIXTURE_SCENARIO": "tool-activity"]
        )
        openFixtureConversation(in: app)
        let toolDisclosure = app.buttons["toastty-mobile-transcript-tool-4"]
        XCTAssertTrue(toolDisclosure.waitForExistence(timeout: 5))
        XCTAssertTrue(toolDisclosure.isHittable)
        XCTAssertTrue(toolDisclosure.label.contains("1 tool call"))

        toolDisclosure.tap()

        let toolStarted = app.descendants(matching: .any)["toastty-mobile-transcript-row-4"]
        let toolFinished = app.descendants(matching: .any)["toastty-mobile-transcript-row-5"]
        XCTAssertTrue(toolStarted.waitForExistence(timeout: 5))
        XCTAssertTrue(toolStarted.label.contains("Read · running"))
        XCTAssertTrue(toolFinished.waitForExistence(timeout: 5))
        XCTAssertTrue(toolFinished.label.contains("Read · succeeded"))
        XCTAssertFalse(
            app.descendants(matching: .any)["toastty-mobile-tool-activity-sheet"].exists
        )
        attachScreenshot(named: "fixture-tool-activity-inline", of: app)

        toolDisclosure.tap()
        XCTAssertTrue(toolStarted.waitForNonExistence(timeout: 5))
        XCTAssertTrue(toolFinished.waitForNonExistence(timeout: 5))
    }

    func testSlowReaderKeepsPositionAndCanJumpBackToLiveTail() {
        let app = launchFixtureConversation()
        let jumpToLatest = app.buttons["toastty-mobile-transcript-jump-latest"]
        let newestRow = app.descendants(matching: .any)["toastty-mobile-transcript-row-14"]
        XCTAssertTrue(newestRow.waitForExistence(timeout: 5))
        XCTAssertTrue(newestRow.isHittable, "The conversation should open at its live tail")
        XCTAssertFalse(
            jumpToLatest.waitForExistence(timeout: 1),
            "Opening at the live tail must not show the jump affordance"
        )

        XCTAssertFalse(app.descendants(matching: .any)["toastty-mobile-transcript-row-8"].exists)
        let oldestRow = app.descendants(matching: .any)["toastty-mobile-transcript-row-1"]
        XCTAssertTrue(scrollToOlder(oldestRow, in: app))

        XCTAssertTrue(jumpToLatest.waitForExistence(timeout: 5))
        XCTAssertTrue(oldestRow.exists, "Showing the jump affordance must not move a slow reader")
        jumpToLatest.tap()
        XCTAssertTrue(jumpToLatest.waitForNonExistence(timeout: 5))

        XCTAssertTrue(newestRow.waitForExistence(timeout: 5))
        XCTAssertTrue(newestRow.isHittable)
        let liveEdgeY = newestRow.frame.minY
        let transcript = app.descendants(matching: .any)["toastty-mobile-transcript"]
        transcript.swipeUp()
        XCTAssertEqual(
            newestRow.frame.minY,
            liveEdgeY,
            accuracy: 4,
            "The live-edge target should leave no remaining downward scroll travel"
        )
        attachScreenshot(named: "fixture-transcript-jumped-to-latest", of: app)
    }

    func testLongMessageChunksScrollIndependentlyAndJumpToLatestRecovers() {
        let app = launchFixtureApp(
            environment: ["TOASTTY_MOBILE_FIXTURE_SCENARIO": "transcript-long-message"]
        )
        openFixtureConversation(in: app)

        let newestRow = app.descendants(matching: .any)["toastty-mobile-transcript-row-4"]
        let jumpToLatest = app.buttons["toastty-mobile-transcript-jump-latest"]
        XCTAssertTrue(newestRow.waitForExistence(timeout: 5))
        XCTAssertTrue(newestRow.isHittable, "The conversation should open at its live tail")

        // Scrolling up through the giant message must keep moving backwards —
        // the message renders as independent chunks instead of one cell whose
        // deferred measurement snaps the reader back down.
        // The first chunk retains the bare row ID. Later chunks can already
        // intersect the viewport at the live tail as semantic chunk sizes vary.
        let earlyChunk = app.descendants(matching: .any)["toastty-mobile-transcript-row-3"]
        XCTAssertTrue(
            scrollToOlder(earlyChunk, in: app),
            "An early chunk of the giant message should be visible after scrolling up"
        )

        XCTAssertTrue(jumpToLatest.waitForExistence(timeout: 5))
        jumpToLatest.tap()
        XCTAssertTrue(
            jumpToLatest.waitForNonExistence(timeout: 5),
            "The jump affordance must dismiss once the live tail is reached"
        )
        XCTAssertTrue(newestRow.waitForExistence(timeout: 5))
        XCTAssertTrue(newestRow.isHittable)
        attachScreenshot(named: "fixture-transcript-long-message-jump", of: app)
    }

    func testBackwardPagingPrependsStableRowsWithoutMovingTheReader() {
        let app = launchFixtureApp(
            environment: ["TOASTTY_MOBILE_FIXTURE_SCENARIO": "transcript-paging"]
        )
        openFixtureConversation(in: app)

        let loadEarlier = app.buttons["toastty-mobile-transcript-load-older"]
        XCTAssertTrue(scrollToOlder(loadEarlier, in: app))
        let anchorRow = app.descendants(matching: .any)["toastty-mobile-transcript-row-9"]
        XCTAssertTrue(anchorRow.exists)
        let anchorYBeforePrepend = anchorRow.frame.minY

        loadEarlier.tap()

        XCTAssertTrue(loadEarlier.waitForNonExistence(timeout: 5))
        XCTAssertTrue(anchorRow.waitForExistence(timeout: 5))
        XCTAssertTrue(anchorRow.isHittable)
        XCTAssertEqual(
            anchorRow.frame.minY,
            anchorYBeforePrepend,
            accuracy: 2,
            "Loading earlier activity should keep the row at its previous screen coordinate"
        )
        XCTAssertFalse(app.descendants(matching: .any)["toastty-mobile-transcript-loading-older"].exists)

        XCTAssertFalse(app.descendants(matching: .any)["toastty-mobile-transcript-row-8"].exists)
        let oldestRow = app.descendants(matching: .any)["toastty-mobile-transcript-row-1"]
        XCTAssertTrue(scrollToOlder(oldestRow, in: app))
        XCTAssertTrue(oldestRow.label.localizedCaseInsensitiveContains("session connected"))
        attachScreenshot(named: "fixture-transcript-backward-paging", of: app)
    }

    func testFiveThousandRowFixtureReportsSimulatorReadiness() {
        let app = launchFixtureApp(
            environment: ["TOASTTY_MOBILE_FIXTURE_SCENARIO": "transcript-performance"]
        )
        let clock = ContinuousClock()
        let startedAt = clock.now
        openFixtureConversation(in: app)

        let readiness = app.descendants(matching: .any)["toastty-mobile-transcript-ready-5000"]
        XCTAssertTrue(readiness.waitForExistence(timeout: 10))
        let elapsed = startedAt.duration(to: clock.now)
        print("TOASTTY_TRANSCRIPT_SIMULATOR_READINESS rows=5000 elapsed=\(elapsed)")

        let attachment = XCTAttachment(
            string: "Fixture rows: 5000\nOpen-to-readiness elapsed: \(elapsed)\nTarget: remote iOS Simulator (not physical-device Instruments evidence)."
        )
        attachment.name = "fixture-transcript-5000-readiness"
        attachment.lifetime = .keepAlways
        add(attachment)
        attachScreenshot(named: "fixture-transcript-5000", of: app)
    }

    func testTranscriptRecoveryFixturesKeepTheChatStillAndShowTruncatedHistory() {
        // The phone's header shows the connection: a paused or resyncing
        // transcript draws no banner above the messages, which would move
        // them. Truncated history keeps its banner.
        let scenarios = [
            (
                name: "transcript-resyncing",
                identifier: "toastty-mobile-transcript-resyncing",
                showsBanner: false,
                screenshot: "fixture-transcript-resyncing"
            ),
            (
                name: "transcript-stale",
                identifier: "toastty-mobile-transcript-stale",
                showsBanner: false,
                screenshot: "fixture-transcript-stale"
            ),
            (
                name: "transcript-truncated",
                identifier: "toastty-mobile-transcript-history-truncated",
                showsBanner: true,
                screenshot: "fixture-transcript-history-truncated"
            ),
        ]

        for scenario in scenarios {
            let app = launchFixtureApp(
                environment: ["TOASTTY_MOBILE_FIXTURE_SCENARIO": scenario.name]
            )
            openFixtureConversation(in: app)

            let banner = app.descendants(matching: .any)[scenario.identifier]
            XCTAssertTrue(
                app.descendants(matching: .any)["toastty-mobile-transcript-row-13"].waitForExistence(timeout: 5)
            )
            XCTAssertEqual(
                banner.exists, scenario.showsBanner,
                "Fixture scenario \(scenario.name): banner \(scenario.identifier)"
            )
            XCTAssertTrue(
                app.descendants(matching: .any)["toastty-mobile-transcript-row-13"].exists,
                "Recovery UX should keep the transcript readable"
            )
            attachScreenshot(named: scenario.screenshot, of: app)
            app.terminate()
        }
    }

    func testAttachIconSitsInsideComposerFieldWithoutItsOwnRow() {
        let app = launchFixtureApp(environment: ["TOASTTY_MOBILE_FIXTURE_SCENARIO": "gated-send"])
        openGatedSendConversation(in: app)
        let input = composerInput(in: app)
        let attach = app.buttons["toastty-mobile-attachment-add"]
        let send = app.buttons["toastty-mobile-composer-send"]
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        XCTAssertTrue(attach.waitForExistence(timeout: 5))
        XCTAssertEqual(attach.label, "Attach")
        XCTAssertFalse(app.staticTexts["Attach"].exists,
                       "The paperclip replaces the labelled Attach row")
        XCTAssertGreaterThanOrEqual(attach.frame.width, 44)
        XCTAssertGreaterThanOrEqual(attach.frame.height, 44)
        // The icon occupies the field's trailing inset: right of the text, left
        // of Send, and sharing the field's row rather than sitting above it.
        XCTAssertGreaterThanOrEqual(attach.frame.minX, input.frame.maxX - 1)
        XCTAssertLessThanOrEqual(attach.frame.maxX, send.frame.minX + 1)
        XCTAssertGreaterThan(attach.frame.maxY, input.frame.minY)
        XCTAssertLessThanOrEqual(attach.frame.maxY, send.frame.maxY + 1)
        let profile = app.staticTexts["toastty-mobile-session-execution-profile"]
        XCTAssertTrue(profile.exists)
        XCTAssertLessThanOrEqual(profile.frame.maxY, attach.frame.minY,
                                 "No attachment row may separate the metadata line from the field")
        attachScreenshot(named: "composer-inline-attach-icon", of: app)
        XCTAssertTrue(attach.isEnabled)
        attach.tap()
        XCTAssertTrue(app.buttons["Photo Library"].waitForExistence(timeout: 5))
        attachScreenshot(named: "composer-inline-attach-icon-chooser", of: app)
    }

    func testAttachmentChooserCancelLeavesDraftUnchanged() {
        let app = launchFixtureApp(environment: ["TOASTTY_MOBILE_FIXTURE_SCENARIO": "gated-send"])
        openGatedSendConversation(in: app)
        let attach = app.buttons["toastty-mobile-attachment-add"]
        XCTAssertTrue(attach.waitForExistence(timeout: 5))
        attach.tap()
        XCTAssertTrue(app.buttons["Photo Library"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Take Photo"].exists)
        XCTAssertTrue(app.buttons["Choose File"].exists)
        attachScreenshot(named: "fixture-attachment-chooser", of: app)
        if app.buttons["Cancel"].exists {
            app.buttons["Cancel"].tap()
        } else {
            // iOS 26 presents this as a popover without a Cancel action.
            // Tapping the inert title dismisses it without choosing a source.
            app.staticTexts["toastty-mobile-conversation-title"].tap()
        }
        XCTAssertTrue(app.buttons["Photo Library"].waitForNonExistence(timeout: 5))
        XCTAssertTrue(attach.isEnabled)
        XCTAssertFalse(app.buttons["toastty-mobile-composer-send"].isEnabled)
        XCTAssertFalse(app.buttons["toastty-mobile-attachment-remove"].exists)
    }

    func testAttachmentFilesPickerCancelLeavesDraftUnchanged() {
        let app = launchFixtureApp(environment: ["TOASTTY_MOBILE_FIXTURE_SCENARIO": "gated-send"])
        openGatedSendConversation(in: app)
        app.buttons["toastty-mobile-attachment-add"].tap()
        let files = app.buttons["Choose File"].firstMatch
        XCTAssertTrue(files.waitForExistence(timeout: 5))
        files.tap()
        let cancel = app.buttons["Cancel"].firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout: 10), app.debugDescription)
        attachScreenshot(named: "fixture-attachment-system-files", of: app)
        cancel.tap()
        XCTAssertTrue(cancel.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["toastty-mobile-attachment-add"].isEnabled)
        XCTAssertFalse(app.buttons["toastty-mobile-attachment-remove"].exists)
        XCTAssertFalse(app.buttons["toastty-mobile-composer-send"].isEnabled)
    }

    func testAttachmentPhotoLibraryCancelLeavesDraftUnchanged() {
        let app = launchFixtureApp(environment: ["TOASTTY_MOBILE_FIXTURE_SCENARIO": "gated-send"])
        openGatedSendConversation(in: app)
        app.buttons["toastty-mobile-attachment-add"].tap()
        let photos = app.buttons["Photo Library"].firstMatch
        XCTAssertTrue(photos.waitForExistence(timeout: 5))
        photos.tap()
        let close = app.buttons.matching(NSPredicate(format: "label == 'Cancel' OR label == 'Close'")).firstMatch
        XCTAssertTrue(close.waitForExistence(timeout: 10), app.debugDescription)
        attachScreenshot(named: "fixture-attachment-system-photos", of: app)
        close.tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["toastty-mobile-attachment-add"].isEnabled)
        XCTAssertFalse(app.buttons["toastty-mobile-attachment-remove"].exists)
        XCTAssertFalse(app.buttons["toastty-mobile-composer-send"].isEnabled)
    }

    func testAttachmentCameraUnavailableExplainsAlternativeSources() {
        let app = launchFixtureApp(environment: ["TOASTTY_MOBILE_FIXTURE_SCENARIO": "gated-send"])
        openGatedSendConversation(in: app)
        app.buttons["toastty-mobile-attachment-add"].tap()
        let camera = app.buttons["Take Photo"].firstMatch
        XCTAssertTrue(camera.waitForExistence(timeout: 5))
        camera.tap()
        let message = app.staticTexts["This device has no available camera. Choose Photo Library or Files instead."]
        XCTAssertTrue(message.waitForExistence(timeout: 5), app.debugDescription)
        attachScreenshot(named: "fixture-attachment-camera-unavailable", of: app)
        app.alerts.buttons["OK"].tap()
        XCTAssertTrue(app.buttons["toastty-mobile-attachment-add"].isEnabled)
        XCTAssertFalse(app.buttons["toastty-mobile-composer-send"].isEnabled)
    }

    func testAttachmentPreviewRemovalAndEnablesAttachmentOnlySend() {
        let app = launchFixtureApp(environment: [
            "TOASTTY_MOBILE_FIXTURE_SCENARIO": "gated-send",
            "TOASTTY_MOBILE_FIXTURE_ATTACHMENT_DRAFT": "1"
        ])
        openGatedSendConversation(in: app)
        let remove = app.buttons["toastty-mobile-attachment-remove"]
        attachScreenshot(named: "fixture-attachment-preview-before-removal", of: app)
        XCTAssertTrue(app.staticTexts["fixture-notes.txt"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(remove.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.buttons["toastty-mobile-composer-send"].isEnabled)
        attachScreenshot(named: "fixture-attachment-preview", of: app)
        remove.tap()
        XCTAssertFalse(remove.exists)
        XCTAssertFalse(app.buttons["toastty-mobile-composer-send"].isEnabled)
    }

    func testGatedSendClearsDraftOnlyAfterEnqueueAndShowsOptimisticBubble() {
        let app = launchFixtureApp(
            environment: ["TOASTTY_MOBILE_FIXTURE_SCENARIO": "gated-send"]
        )
        openGatedSendConversation(in: app)

        let input = composerInput(in: app)
        let send = app.buttons["toastty-mobile-composer-send"]
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        XCTAssertTrue(input.isEnabled)
        XCTAssertFalse(send.isEnabled)

        input.tap()
        input.typeText("Use build 413")
        XCTAssertTrue(send.isEnabled)
        send.tap()

        let optimistic = app.descendants(matching: .any)[
            "toastty-mobile-send-optimistic-fixture-enqueued-1"
        ]
        XCTAssertTrue(optimistic.waitForExistence(timeout: 5))
        XCTAssertTrue(optimistic.label.contains("Use build 413"))
        XCTAssertTrue(optimistic.label.contains("Sending"))
        XCTAssertEqual(input.value as? String, "Sending message…")
        XCTAssertFalse(input.isEnabled)
        XCTAssertFalse(send.isEnabled)
        let status = app.descendants(matching: .any)["toastty-mobile-composer-status"]
        XCTAssertTrue(status.exists)
        XCTAssertEqual(
            status.label,
            "Composer locked. A message is already being sent at this prompt"
        )
        attachScreenshot(named: "fixture-gated-send-optimistic", of: app)
    }

    func testMacDraftReleaseConfirmsShowsARefusalAndReopensTheComposer() {
        let app = launchFixtureApp(
            environment: ["TOASTTY_MOBILE_FIXTURE_SCENARIO": "local-draft-release"]
        )
        openWorkspace(releaseWorkspaceID, in: app)
        let session = app.buttons["toastty-mobile-workspace-session-B1000000-0000-0000-0000-000000000008"]
        XCTAssertTrue(scrollWorkspaceTo(session, in: app))
        session.tap()

        let input = composerInput(in: app)
        let status = app.descendants(matching: .any)["toastty-mobile-composer-status"]
        let release = app.buttons["toastty-mobile-composer-release-draft"]
        XCTAssertTrue(release.waitForExistence(timeout: 5))
        XCTAssertFalse(input.isEnabled)
        XCTAssertEqual(status.label, "Composer locked. A draft is in progress on the Mac.")
        XCTAssertLessThan(status.frame.maxX, release.frame.minX)
        attachScreenshot(named: "fixture-local-draft-release-paused", of: app)

        // Release always asks first. The fixture Mac refuses the first
        // release as if it was typed on after the phone showed the lock.
        let confirm = app.buttons.matching(NSPredicate(
            format: "identifier == %@ OR label == %@", "toastty-mobile-confirm-release-draft", "Release"
        )).firstMatch
        release.tap()
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        attachScreenshot(named: "fixture-local-draft-release-confirm", of: app)
        confirm.tap()
        XCTAssertTrue(confirm.waitForNonExistence(timeout: 5))
        let refusedLabel = "Composer locked. Mac was typed on again — still paused"
        XCTAssertTrue(waitForLabel(refusedLabel, of: status))
        XCTAssertFalse(input.isEnabled)
        attachScreenshot(named: "fixture-local-draft-release-refused", of: app)

        release.tap()
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()
        XCTAssertTrue(release.waitForNonExistence(timeout: 5))
        XCTAssertTrue(input.isEnabled)
        XCTAssertEqual(input.value as? String, "Message Claude…")
        attachScreenshot(named: "fixture-local-draft-release-open", of: app)
    }

    private func waitForLabel(_ label: String, of element: XCUIElement) -> Bool {
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label == %@", label),
            object: element
        )
        return XCTWaiter.wait(for: [expectation], timeout: 5) == .completed
    }

    func testWorkingTurnSteersByDefaultStopsAndOffersQueue() {
        let app = launchFixtureApp(
            environment: ["TOASTTY_MOBILE_FIXTURE_SCENARIO": "queue-steer"]
        )
        let workingCard = app.buttons["toastty-mobile-grouped-card-\(workingConversationID)"]
        XCTAssertTrue(scrollHomeTo(workingCard, in: app))
        workingCard.tap()
        XCTAssertTrue(app.staticTexts["toastty-mobile-conversation-title"].waitForExistence(timeout: 5))

        // Collapsed while working: the field is open and Stop is the only
        // button next to it. The composer no longer repeats "Agent working".
        let input = composerInput(in: app)
        let stop = app.buttons["toastty-mobile-composer-stop"]
        let send = app.buttons["toastty-mobile-composer-send"]
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        XCTAssertTrue(input.isEnabled)
        XCTAssertTrue(stop.exists)
        XCTAssertFalse(send.exists)
        XCTAssertFalse(app.descendants(matching: .any)["toastty-mobile-composer-status"].exists)
        assertComposerCollapsed(input: input, stop: stop)

        // The transcript's tail says the agent is working, with the turn's
        // running time, above anything still waiting in the queue.
        let working = app.descendants(matching: .any)["toastty-mobile-transcript-working"]
        XCTAssertTrue(working.waitForExistence(timeout: 5))
        XCTAssertEqual(working.label, "Agent working")
        XCTAssertNotNil(
            (working.value as? String)?.range(of: #"^\d+m \d{2}s$"#, options: .regularExpression),
            "Unexpected elapsed time: \(String(describing: working.value))"
        )

        // Typing expands the card: attach, then the mode chip next to Send.
        // Send replaces Stop while the field is open. Steer is the default
        // while the agent works.
        input.tap()
        input.typeText("Use 300 ms, not 400")
        let mode = app.buttons["toastty-mobile-composer-mode"]
        XCTAssertTrue(mode.waitForExistence(timeout: 5))
        XCTAssertEqual(mode.label, "Steer selected")
        XCTAssertTrue(send.waitForExistence(timeout: 5))
        XCTAssertEqual(send.label, "Steer message")
        XCTAssertFalse(stop.exists)
        XCTAssertLessThan(mode.frame.maxX, send.frame.minX)
        XCTAssertLessThan(send.frame.minX - mode.frame.maxX, 16)
        attachScreenshot(named: "fixture-queue-steer-expanded", of: app)

        send.tap()
        let steered = app.descendants(matching: .any)["toastty-mobile-send-optimistic-fixture-queued-1"]
        XCTAssertTrue(steered.waitForExistence(timeout: 5))
        // Steering never locks the composer the way a prompt send does, but
        // the send still ends the edit: the keyboard leaves and the card
        // folds back to the one-line field.
        XCTAssertTrue(input.isEnabled)
        XCTAssertEqual(input.value as? String, "Message Codex…")
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        XCTAssertTrue(mode.waitForNonExistence(timeout: 5))
        assertComposerCollapsed(input: input, stop: stop)
        attachScreenshot(named: "fixture-queue-steer-collapsed-after-send", of: app)

        // The chip offers Queue; choosing it changes what Send does, and the
        // choice returns to Steer after the send.
        let queueChoice = app.buttons["toastty-mobile-composer-mode-queue"]
        func chooseQueue() {
            mode.tap()
            XCTAssertTrue(queueChoice.waitForExistence(timeout: 5))
            queueChoice.tap()
            XCTAssertTrue(waitForLabel("Queue selected", of: mode))
            XCTAssertEqual(send.label, "Queue message")
        }
        input.tap()
        input.typeText("Also add a UI test")
        chooseQueue()
        attachScreenshot(named: "fixture-queue-steer-queue-selected", of: app)
        send.tap()
        let queued = app.descendants(matching: .any)["toastty-mobile-send-queued-fixture-queued-2"]
        XCTAssertTrue(queued.waitForExistence(timeout: 5))
        XCTAssertTrue(queued.label.contains("Also add a UI test"))
        XCTAssertTrue(queued.label.contains("Queued"))
        XCTAssertLessThan(working.frame.maxY, queued.frame.minY)
        input.tap()
        input.typeText("x")
        XCTAssertTrue(waitForLabel("Steer selected", of: mode))
        app.buttons["toastty-mobile-queued-remove-fixture-queued-2"].tap()
        XCTAssertFalse(queued.waitForExistence(timeout: 2))

        // Edit puts the queued text back into the field.
        app.keys["delete"].tap()
        input.typeText("Then run the suite")
        chooseQueue()
        send.tap()
        let second = app.descendants(matching: .any)["toastty-mobile-send-queued-fixture-queued-3"]
        XCTAssertTrue(second.waitForExistence(timeout: 5))
        app.buttons["toastty-mobile-queued-edit-fixture-queued-3"].tap()
        XCTAssertFalse(second.waitForExistence(timeout: 2))
        XCTAssertEqual(input.value as? String, "Then run the suite")
        // Edit opens the keyboard again so the text can change right away.
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(waitForLabel("Queue selected", of: mode))
        send.tap()
        let third = app.descendants(matching: .any)["toastty-mobile-send-queued-fixture-queued-4"]
        XCTAssertTrue(third.waitForExistence(timeout: 5))

        // Back to the one-line field: Stop is back and Send is gone.
        XCTAssertTrue(stop.waitForExistence(timeout: 5))
        XCTAssertFalse(send.exists)
        assertComposerCollapsed(input: input, stop: stop)

        // Stop holds the queue; the paused row offers to send it next.
        stop.tap()
        XCTAssertFalse(stop.waitForExistence(timeout: 2))
        XCTAssertTrue(third.label.contains("Paused"))
        let resume = app.buttons["toastty-mobile-queued-resume-fixture-queued-4"]
        XCTAssertTrue(resume.waitForExistence(timeout: 5))
        attachScreenshot(named: "fixture-queue-steer-stopped", of: app)
        resume.tap()
        XCTAssertFalse(resume.waitForExistence(timeout: 2))
        XCTAssertTrue(third.label.contains("Queued"))
    }

    /// The collapsed composer keeps Stop beside the one-line field; the
    /// expanded card moves it into the button bar under the text.
    private func assertComposerCollapsed(
        input: XCUIElement,
        stop: XCUIElement,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertTrue(stop.waitForExistence(timeout: 5), file: file, line: line)
        XCTAssertGreaterThanOrEqual(stop.frame.minX, input.frame.maxX, file: file, line: line)
        XCTAssertLessThan(stop.frame.minY, input.frame.maxY, file: file, line: line)
    }

    func testGatedSendWithChangingComposerHeightJumpsToLiveEdgeAndFollowsAppendedTail() {
        let app = launchFixtureApp(
            environment: [
                "TOASTTY_MOBILE_FIXTURE_SCENARIO": "gated-send",
                "TOASTTY_MOBILE_FIXTURE_SCROLL_TRACE": "1",
            ]
        )
        openGatedSendConversation(in: app)

        let transcript = app.scrollViews["toastty-mobile-transcript"]
        let jumpToLatest = app.buttons["toastty-mobile-transcript-jump-latest"]
        XCTAssertTrue(transcript.waitForExistence(timeout: 5))
        transcript.swipeDown()
        XCTAssertTrue(jumpToLatest.waitForExistence(timeout: 5))

        let input = composerInput(in: app)
        let send = app.buttons["toastty-mobile-composer-send"]
        XCTAssertTrue(input.isHittable)
        input.tap()
        input.typeText("Send from the older transcript position\nwith a changing composer height")
        XCTAssertTrue(send.isEnabled)
        send.tap()

        let optimistic = app.descendants(matching: .any)[
            "toastty-mobile-send-optimistic-fixture-enqueued-1"
        ]
        XCTAssertTrue(optimistic.waitForExistence(timeout: 5))
        XCTAssertTrue(optimistic.label.contains("with a changing composer height"))
        XCTAssertTrue(
            jumpToLatest.waitForNonExistence(timeout: 5),
            "Sending must jump from a slow-reader position to the live edge"
        )
        XCTAssertTrue(
            optimistic.isHittable,
            "The newly appended optimistic message should remain visible at the live edge"
        )
        assertSendStayedAtBottom(in: app, startedAtBottom: false)
        attachScreenshot(named: "fixture-gated-send-from-slow-reader", of: app)

        transcript.swipeDown()
        XCTAssertTrue(jumpToLatest.waitForExistence(timeout: 5))
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        XCTAssertTrue(jumpToLatest.exists, "A deliberate drag must release post-send following")
    }

    func testGatedSendKeepsCompletedWorkCollapsedWhenStatusArrivesFirst() {
        assertCompletedWorkStaysCollapsedDuringSend(order: "status-first")
    }

    func testGatedSendKeepsCompletedWorkCollapsedWhenEchoArrivesFirst() {
        assertCompletedWorkStaysCollapsedDuringSend(order: "echo-first")
    }

    private func assertCompletedWorkStaysCollapsedDuringSend(order: String) {
        let app = launchFixtureApp(environment: [
            "TOASTTY_MOBILE_FIXTURE_SCENARIO": "gated-send",
            "TOASTTY_MOBILE_FIXTURE_SEND_EVENT_ORDER": order,
        ])
        openGatedSendConversation(in: app)
        let previousWork = app.buttons["toastty-mobile-transcript-turn-1"]
        XCTAssertTrue(previousWork.waitForExistence(timeout: 5))
        XCTAssertEqual(previousWork.value as? String, "Collapsed")
        let input = composerInput(in: app)
        input.tap()
        input.typeText("Keep the previous work collapsed")
        app.buttons["toastty-mobile-composer-send"].tap()
        let optimistic = app.descendants(matching: .any)["toastty-mobile-send-optimistic-fixture-enqueued-1"]
        XCTAssertTrue(optimistic.waitForExistence(timeout: 5))

        for update in 0..<5 {
            let advance = app.buttons["toastty-mobile-fixture-send-update-\(update)"]
            XCTAssertTrue(advance.waitForExistence(timeout: 5))
            advance.tap()
            XCTAssertTrue(advance.waitForNonExistence(timeout: 5))
            XCTAssertEqual(previousWork.value as? String, "Collapsed", "Previous work reopened after update \(update + 1)")
            XCTAssertFalse(app.descendants(matching: .any)["toastty-mobile-transcript-row-2"].exists)
            if update >= 1 {
                XCTAssertFalse(optimistic.exists)
                let canonical = app.descendants(matching: .any)["toastty-mobile-transcript-row-4"]
                XCTAssertTrue(canonical.exists)
                XCTAssertTrue(canonical.label.contains("Keep the previous work collapsed"))
            }
            if update >= 2 {
                let newWork = app.buttons["toastty-mobile-transcript-turn-4"]
                XCTAssertTrue(newWork.exists)
                XCTAssertEqual(newWork.value as? String, update == 4 ? "Collapsed" : "Expanded")
            }
            if update == 1 || update == 3 || update == 4 {
                attachScreenshot(named: "fixture-send-\(order)-update-\(update + 1)", of: app)
            }
        }
    }

    func testGatedSendControlledOptimisticRowKeepsTranscriptStableWhileComposerCollapses() {
        let app = launchFixtureApp(
            environment: [
                "TOASTTY_MOBILE_FIXTURE_SCENARIO": "gated-send",
                "TOASTTY_MOBILE_FIXTURE_CONTROLLED_SUBMIT": "1",
                "TOASTTY_MOBILE_FIXTURE_SCROLL_TRACE": "1",
            ]
        )
        openGatedSendConversation(in: app)

        let newestStableRow = app.descendants(matching: .any)[
            "toastty-mobile-transcript-row-13"
        ]
        let optimistic = app.descendants(matching: .any)[
            "toastty-mobile-send-optimistic-fixture-enqueued-1"
        ]
        let jumpToLatest = app.buttons["toastty-mobile-transcript-jump-latest"]
        let input = composerInput(in: app)
        let send = app.buttons["toastty-mobile-composer-send"]
        let publish = app.buttons["toastty-mobile-fixture-publish-optimistic"]
        let finish = app.buttons["toastty-mobile-fixture-finish-submit"]
        let draft = "Line 01\nLine 02\nLine 03\nLine 04\nLine 05"

        XCTAssertTrue(jumpToLatest.waitForExistence(timeout: 5))
        jumpToLatest.tap()
        XCTAssertTrue(jumpToLatest.waitForNonExistence(timeout: 5))
        XCTAssertTrue(newestStableRow.waitForExistence(timeout: 5))
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        input.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        input.typeText(draft)
        XCTAssertTrue(send.isEnabled)
        XCTAssertTrue(newestStableRow.isHittable)
        XCTAssertFalse(jumpToLatest.exists)
        let expandedComposerHeight = input.frame.height

        send.tap()
        XCTAssertTrue(publish.waitForExistence(timeout: 10))
        XCTAssertTrue(finish.waitForNonExistence(timeout: 5))
        XCTAssertFalse(send.isEnabled)
        XCTAssertEqual(input.value as? String, draft)
        XCTAssertFalse(optimistic.exists)
        assertStateDoesNotChange(for: 3.5, description: "before optimistic publication") {
            (input.value as? String) != draft
                || optimistic.exists
                || finish.exists
                || abs(input.frame.height - expandedComposerHeight) > 2
        }

        publish.tap()
        XCTAssertTrue(optimistic.waitForExistence(timeout: 10))
        XCTAssertTrue(finish.waitForExistence(timeout: 10))
        XCTAssertTrue(publish.waitForNonExistence(timeout: 5))
        XCTAssertFalse(send.isEnabled)
        XCTAssertEqual(input.value as? String, draft)
        XCTAssertEqual(input.frame.height, expandedComposerHeight, accuracy: 2)
        XCTAssertTrue(optimistic.label.contains("Line 05"))
        assertStateDoesNotChange(for: 3.5, description: "after optimistic publication") {
            (input.value as? String) != draft
                || optimistic.exists == false
                || finish.exists == false
                || abs(input.frame.height - expandedComposerHeight) > 2
        }

        finish.tap()
        let draftCleared = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value != %@", draft),
            object: input
        )
        XCTAssertEqual(XCTWaiter().wait(for: [draftCleared], timeout: 10), .completed)
        XCTAssertTrue(publish.waitForNonExistence(timeout: 5))
        XCTAssertTrue(finish.waitForNonExistence(timeout: 5))
        assertSendStayedAtBottom(in: app, startedAtBottom: true)
        XCTAssertLessThan(
            input.frame.height,
            expandedComposerHeight - 20,
            "The five-line draft should collapse only after the optimistic row is presented"
        )
        XCTAssertTrue(optimistic.exists)
        XCTAssertTrue(optimistic.isHittable)
        XCTAssertFalse(
            jumpToLatest.exists,
            "Controlled submission must finish at the live edge"
        )
    }

    private func assertStateDoesNotChange(
        for duration: TimeInterval,
        description: String,
        violation: @escaping () -> Bool
    ) {
        let unexpectedChange = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in violation() },
            object: nil
        )
        unexpectedChange.isInverted = true
        XCTAssertEqual(
            XCTWaiter().wait(for: [unexpectedChange], timeout: duration),
            .completed,
            "The controlled fixture changed \(description) without its advance action"
        )
    }

    func testGatedSendAtBottomKeepsMultilineSubmitPinned() {
        let app = launchFixtureApp(environment: [
            "TOASTTY_MOBILE_FIXTURE_SCENARIO": "gated-send",
            "TOASTTY_MOBILE_FIXTURE_SCROLL_TRACE": "1",
        ])
        openGatedSendConversation(in: app)
        let jumpToLatest = app.buttons["toastty-mobile-transcript-jump-latest"]
        XCTAssertTrue(jumpToLatest.waitForExistence(timeout: 5))
        jumpToLatest.tap()
        XCTAssertTrue(jumpToLatest.waitForNonExistence(timeout: 5))
        let input = composerInput(in: app)
        input.tap()
        input.typeText("Line 01\nLine 02\nLine 03\nLine 04\nLine 05")
        XCTAssertFalse(app.buttons["toastty-mobile-transcript-jump-latest"].exists)
        app.buttons["toastty-mobile-composer-send"].tap()

        let optimistic = app.descendants(matching: .any)[
            "toastty-mobile-send-optimistic-fixture-enqueued-1"
        ]
        XCTAssertTrue(optimistic.waitForExistence(timeout: 5))
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        XCTAssertTrue(optimistic.isHittable)
        assertSendStayedAtBottom(in: app, startedAtBottom: true)
    }

    private func assertSendStayedAtBottom(
        in app: XCUIApplication,
        startedAtBottom: Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let trace = app.descendants(matching: .any)["toastty-mobile-transcript-scroll-trace"]
        guard let json = trace.value as? String,
              let samples = try? JSONDecoder().decode(
                  [TranscriptScrollTraceSample].self,
                  from: Data(json.utf8)
              )
        else {
            XCTFail("Missing coherent send geometry trace", file: file, line: line)
            return
        }
        let attachment = XCTAttachment(string: json)
        attachment.name = "post-send-scroll-geometry"
        attachment.lifetime = .keepAlways
        add(attachment)
        XCTAssertGreaterThan(samples.count, 1, file: file, line: line)
        guard let acquisition = samples.firstIndex(where: { $0.distanceFromBottom <= 1 }) else {
            XCTFail("Submit never acquired the bottom: \(json)", file: file, line: line)
            return
        }
        if startedAtBottom {
            XCTAssertEqual(acquisition, 0, "Fixture must begin at the bottom", file: file, line: line)
        }
        let followed = samples[acquisition...]
        let baseline = samples[acquisition].distanceFromBottom
        for sample in followed {
            XCTAssertEqual(
                sample.distanceFromBottom,
                baseline,
                accuracy: 3,
                "Submit moved away from its acquired bottom during layout: \(json)",
                file: file,
                line: line
            )
        }
        XCTAssertTrue(samples.contains(where: \.hasSendItems), file: file, line: line)
        XCTAssertGreaterThan(
            (samples.map(\.visibleHeight).max() ?? 0) - (samples.map(\.visibleHeight).min() ?? 0),
            20,
            "The trace must cover keyboard dismissal and composer resize",
            file: file,
            line: line
        )
    }

    func testGatedSendBackgroundResumeDoesNotRestoreKeyboard() {
        let app = launchFixtureApp(
            environment: ["TOASTTY_MOBILE_FIXTURE_SCENARIO": "gated-send"]
        )
        openGatedSendConversation(in: app)

        let input = composerInput(in: app)
        let keyboard = app.keyboards.firstMatch
        let draft = "Keep this unsent draft"
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        input.tap()
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
        input.typeText(draft)

        XCUIDevice.shared.press(.home)
        XCTAssertTrue(
            app.wait(for: .runningBackground, timeout: 5)
                || app.wait(for: .runningBackgroundSuspended, timeout: 5),
            "The fixture app should leave the foreground"
        )
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5))
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        XCTAssertFalse(
            keyboard.waitForExistence(timeout: 2),
            "Returning from the background must not restore composer focus"
        )
        XCTAssertEqual(
            input.value as? String,
            draft,
            "Background focus suppression must preserve the draft"
        )

        input.tap()
        XCTAssertTrue(
            keyboard.waitForExistence(timeout: 5),
            "The composer should focus normally after an explicit tap"
        )
    }

    func testGatedSendUnconfirmedReceiptShowsAttemptedTextAndDismisses() {
        let app = launchFixtureApp(
            environment: ["TOASTTY_MOBILE_FIXTURE_SCENARIO": "gated-send-receipt"]
        )
        openGatedSendConversation(in: app)

        let receipt = app.descendants(matching: .any)[
            "toastty-mobile-send-receipt-fixture-delivery-unconfirmed"
        ]
        let dismiss = app.buttons[
            "toastty-mobile-send-receipt-dismiss-fixture-delivery-unconfirmed"
        ]
        XCTAssertTrue(receipt.waitForExistence(timeout: 5))
        XCTAssertTrue(
            app.staticTexts[
                "The Mac accepted this send, but it did not appear in the session transcript"
            ]
                .waitForExistence(timeout: 5)
        )
        XCTAssertTrue(
            app.staticTexts["Use build 413 and keep the release as a draft."]
                .waitForExistence(timeout: 5)
        )
        if dismiss.isHittable == false {
            let jumpToLatest = app.buttons["toastty-mobile-transcript-jump-latest"]
            XCTAssertTrue(jumpToLatest.waitForExistence(timeout: 5))
            jumpToLatest.tap()
        }
        XCTAssertTrue(dismiss.isHittable)
        let copy = app.buttons["toastty-mobile-send-receipt-copy-fixture-delivery-unconfirmed"]
        XCTAssertTrue(copy.isHittable)
        copy.tap()
        XCTAssertTrue(receipt.exists, "Copying must keep the delivery receipt available")
        attachScreenshot(named: "fixture-gated-send-unconfirmed-receipt", of: app)

        dismiss.tap()
        XCTAssertTrue(receipt.waitForNonExistence(timeout: 5))
        XCTAssertTrue(composerInput(in: app).isEnabled)
    }

    func testGatedSendTranscriptDragDismissesKeyboard() {
        let app = launchFixtureApp(
            environment: ["TOASTTY_MOBILE_FIXTURE_SCENARIO": "gated-send"]
        )
        openGatedSendConversation(in: app)

        let input = composerInput(in: app)
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        input.tap()
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))

        let transcript = app.scrollViews["toastty-mobile-transcript"]
        XCTAssertTrue(transcript.waitForExistence(timeout: 5))
        XCTAssertTrue(transcript.isHittable)
        let dragStart = transcript.coordinate(
            withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)
        )
        let dragEnd = transcript.coordinate(
            withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9)
        )
        dragStart.press(
            forDuration: 0.1,
            thenDragTo: dragEnd,
            withVelocity: .slow,
            thenHoldForDuration: 0.1
        )

        XCTAssertTrue(
            keyboard.waitForNonExistence(timeout: 5),
            "Dragging the transcript down should interactively dismiss the keyboard"
        )
    }

    func testGatedSendComposerDragDoesNotFocus() {
        let app = launchFixtureApp(
            environment: ["TOASTTY_MOBILE_FIXTURE_SCENARIO": "gated-send"]
        )
        openGatedSendConversation(in: app)

        let input = composerInput(in: app)
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        XCTAssertTrue(input.isHittable)
        let start = input.coordinate(
            withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)
        )
        let end = input.coordinate(
            withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)
        )
        start.press(
            forDuration: 0.1,
            thenDragTo: end,
            withVelocity: .fast,
            thenHoldForDuration: 0
        )

        XCTAssertFalse(
            app.keyboards.firstMatch.waitForExistence(timeout: 1),
            "Dragging away from the composer should cancel its touch-down focus request"
        )
    }

    func testGatedSendFocusedComposerDragKeepsFocus() {
        let app = launchFixtureApp(
            environment: ["TOASTTY_MOBILE_FIXTURE_SCENARIO": "gated-send"]
        )
        openGatedSendConversation(in: app)

        let input = composerInput(in: app)
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        XCTAssertTrue(input.isHittable)
        input.tap()
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))

        // A rightward drag can invoke iOS navigation back. Drag left so
        // this checks composer focus without requesting a page transition.
        let start = input.coordinate(
            withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5)
        )
        let end = input.coordinate(
            withNormalizedOffset: CGVector(dx: 0.4, dy: 0.5)
        )
        start.press(
            forDuration: 0.1,
            thenDragTo: end,
            withVelocity: .fast,
            thenHoldForDuration: 0
        )

        XCTAssertTrue(
            keyboard.waitForExistence(timeout: 1),
            "Dragging within a focused composer should preserve keyboard focus"
        )
    }

    func testGatedSendComposerKeepsLatestLineVisibleAfterOverflow() throws {
        let app = launchFixtureApp(
            environment: ["TOASTTY_MOBILE_FIXTURE_SCENARIO": "gated-send"]
        )
        openGatedSendConversation(in: app)

        let input = composerInput(in: app)
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        input.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))

        input.typeText("Line 01\nLine 02\nLine 03\nLine 04\nLine 05")
        let cappedHeight = input.frame.height
        input.typeText("\nLine 06\nLine 07\nZEBRA888")

        XCTAssertEqual(
            input.frame.height,
            cappedHeight,
            accuracy: 2,
            "The composer should stop growing after five visible lines"
        )
        let screenshot = input.screenshot()
        attachScreenshot(named: "fixture-gated-send-composer-overflow", screenshot: screenshot)
        let visibleText = try recognizedText(in: screenshot)
        XCTAssertTrue(
            visibleText.contains("ZEBRA888"),
            "The composer should scroll to reveal its latest line; visible text was: \(visibleText)"
        )

        input.swipeDown()
        let oldestScreenshot = input.screenshot()
        let oldestVisibleText = try recognizedText(in: oldestScreenshot)
        XCTAssertTrue(
            oldestVisibleText.contains("Line 01"),
            "The focused composer should scroll to its oldest line; visible text was: \(oldestVisibleText)"
        )
        XCTAssertTrue(app.keyboards.firstMatch.exists)

        input.swipeUp()
        let latestScreenshot = input.screenshot()
        let latestVisibleText = try recognizedText(in: latestScreenshot)
        XCTAssertTrue(
            latestVisibleText.contains("ZEBRA888"),
            "The focused composer should scroll back to its latest line; visible text was: \(latestVisibleText)"
        )
        XCTAssertTrue(app.keyboards.firstMatch.exists)
    }

    func testGatedSendComposerKeepsLatestWrappedTextVisibleInLongDraft() throws {
        let app = launchFixtureApp(
            environment: ["TOASTTY_MOBILE_FIXTURE_SCENARIO": "gated-send"]
        )
        openGatedSendConversation(in: app)

        let input = composerInput(in: app)
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        input.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))

        input.typeText(String(repeating: "alpha beta gamma delta ", count: 12))
        let cappedHeight = input.frame.height
        input.typeText(
            String(repeating: "epsilon zeta eta theta ", count: 60)
                + " ZEBRA888"
        )

        XCTAssertEqual(
            input.frame.height,
            cappedHeight,
            accuracy: 2,
            "A long naturally wrapping draft should keep the composer clamped"
        )
        let screenshot = input.screenshot()
        attachScreenshot(
            named: "fixture-gated-send-composer-long-wrapped-overflow",
            screenshot: screenshot
        )
        let visibleText = try recognizedText(in: screenshot)
        XCTAssertTrue(
            visibleText.contains("ZEBRA888"),
            "The long draft should keep its latest wrapped text visible; visible text was: \(visibleText)"
        )
    }

    func testGatedSendKeyboardPresentationKeepsLiveTailVisible() {
        let app = launchFixtureApp(
            environment: ["TOASTTY_MOBILE_FIXTURE_SCENARIO": "gated-send"]
        )
        openGatedSendConversation(in: app)

        let newestRow = app.descendants(matching: .any)[
            "toastty-mobile-transcript-row-13"
        ]
        let jumpToLatest = app.buttons["toastty-mobile-transcript-jump-latest"]
        XCTAssertTrue(jumpToLatest.waitForExistence(timeout: 5))
        jumpToLatest.tap()
        XCTAssertTrue(jumpToLatest.waitForNonExistence(timeout: 5))
        XCTAssertTrue(newestRow.waitForExistence(timeout: 5))
        XCTAssertTrue(newestRow.isHittable)
        XCTAssertFalse(jumpToLatest.exists)
        let tailMaxYBeforeKeyboard = newestRow.frame.maxY

        let input = composerInput(in: app)
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(input.isHittable)
        input.tap()
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))

        XCTAssertTrue(newestRow.isHittable)
        XCTAssertLessThan(
            newestRow.frame.maxY,
            tailMaxYBeforeKeyboard,
            "The live tail should move up when the keyboard reduces the transcript viewport"
        )
        XCTAssertLessThanOrEqual(
            newestRow.frame.maxY,
            input.frame.minY + 1,
            "The live tail should remain visible above the focused composer"
        )
        XCTAssertFalse(
            jumpToLatest.exists,
            "Keyboard presentation should preserve live-edge following"
        )
    }

    func testGatedSendJumpButtonStaysAboveFocusedComposer() {
        let app = launchFixtureApp(
            environment: ["TOASTTY_MOBILE_FIXTURE_SCENARIO": "gated-send"]
        )
        openGatedSendConversation(in: app)

        let transcript = app.scrollViews["toastty-mobile-transcript"]
        let jumpToLatest = app.buttons["toastty-mobile-transcript-jump-latest"]
        XCTAssertTrue(transcript.waitForExistence(timeout: 5))
        transcript.swipeDown()
        XCTAssertTrue(jumpToLatest.waitForExistence(timeout: 5))

        let input = composerInput(in: app)
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(input.isHittable)
        input.tap()
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
        XCTAssertTrue(jumpToLatest.isHittable)
        XCTAssertLessThanOrEqual(
            jumpToLatest.frame.maxY,
            input.frame.minY,
            "The floating jump control must remain above the focused composer"
        )
    }

    func testFourAttachmentsRemainScrollableAboveKeyboardAtAccessibilityXXXL() throws {
        let app = launchFixtureApp(
            launchArguments: [
                "-UIPreferredContentSizeCategoryName",
                UIContentSizeCategory.accessibilityExtraExtraExtraLarge.rawValue,
            ],
            environment: [
                "TOASTTY_MOBILE_FIXTURE_SCENARIO": "gated-send",
                "TOASTTY_MOBILE_FIXTURE_ATTACHMENT_DRAFT": "4",
            ]
        )
        openGatedSendConversation(in: app)
        let input = composerInput(in: app)
        let send = app.buttons["toastty-mobile-composer-send"]
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        XCTAssertTrue(input.isHittable)
        // XCTest selected the text view's fractional top edge on CI. Tap its
        // visible center so the gesture lands inside the editor's bounds.
        input.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        attachScreenshot(named: "fixture-attachment-composer-after-tap-accessibility-xxxl", of: app)
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
        input.typeText("Review these files")
        let list = app.scrollViews["toastty-mobile-attachment-list"]
        XCTAssertTrue(list.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertLessThanOrEqual(list.frame.height, 133)
        let tab = app.staticTexts["toastty-mobile-workspace-tab"]
        XCTAssertTrue(tab.isHittable, "Tab context must remain visible with attachments and the keyboard")
        XCTAssertEqual(tab.label, "Mac tab: Release preparation — changelog, signing, and TestFlight verification")
        XCTAssertLessThanOrEqual(tab.frame.maxY, list.frame.minY)
        let scaledBodyFont = UIFont.preferredFont(
            forTextStyle: .body,
            compatibleWith: UITraitCollection(preferredContentSizeCategory: .accessibilityExtraExtraExtraLarge)
        )
        XCTAssertGreaterThanOrEqual(
            input.frame.height, ceil(scaledBodyFont.lineHeight),
            "The UIKit text field must retain at least one scaled line instead of overflowing a compressed border"
        )
        let attach = app.buttons["toastty-mobile-attachment-add"]
        XCTAssertEqual(attach.label, "Attach")
        XCTAssertGreaterThanOrEqual(attach.frame.width, 44)
        XCTAssertGreaterThanOrEqual(attach.frame.height, 44)
        XCTAssertTrue(input.isHittable)
        XCTAssertTrue(send.isHittable)
        XCTAssertTrue(send.isEnabled)
        let keyboardTop = topOfKeyboardObstruction(keyboard)
        XCTAssertLessThanOrEqual(input.frame.maxY, keyboardTop + 1)
        XCTAssertLessThanOrEqual(send.frame.maxY, keyboardTop + 1)
        let removeLast = app.buttons["Remove fixture-notes-4.txt"]
        for _ in 0..<6 where !removeLast.isHittable || !list.frame.insetBy(dx: -1, dy: -1).contains(removeLast.frame) {
            list.swipeUp()
        }
        XCTAssertTrue(removeLast.isHittable, app.debugDescription)
        XCTAssertTrue(list.frame.insetBy(dx: -1, dy: -1).contains(removeLast.frame),
                      "The complete 44-point Remove control must fit inside the attachment list")
        let filenameLast = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "fixture-notes-4.txt")).firstMatch
        XCTAssertTrue(filenameLast.isHittable)
        XCTAssertTrue(list.frame.insetBy(dx: -1, dy: -1).contains(filenameLast.frame),
                      "The attachment filename must remain visible alongside Remove")
        attachScreenshot(named: "fixture-four-attachments-keyboard-accessibility-xxxl", of: app)
        removeLast.tap()
        XCTAssertTrue(removeLast.waitForNonExistence(timeout: 5))
        XCTAssertTrue(keyboard.exists)
        XCTAssertTrue(app.buttons["toastty-mobile-attachment-add"].isEnabled)
        XCTAssertTrue(input.isHittable)
        XCTAssertTrue(send.isHittable)

        let twoLineHeight = input.frame.height
        input.typeText("\n3\n4\n5\n6\nFOX7")
        XCTAssertEqual(input.frame.height, twoLineHeight, accuracy: 2,
                       "Accessibility drafts with attachments must scroll after two visible lines")
        XCTAssertTrue(try recognizedText(in: input.screenshot()).contains("FOX7"),
                      "The capped composer must scroll to its newest text")
        XCTAssertLessThanOrEqual(input.frame.maxY, topOfKeyboardObstruction(keyboard) + 1)
        XCTAssertLessThanOrEqual(send.frame.maxY, topOfKeyboardObstruction(keyboard) + 1)
        XCTAssertLessThanOrEqual(attach.frame.maxY, topOfKeyboardObstruction(keyboard) + 1)
        attachScreenshot(named: "fixture-attachments-long-draft-accessibility-xxxl", of: app)

        let expectedDraft = "Review these files\n3\n4\n5\n6\nFOX7"
        XCTAssertEqual(input.value as? String, expectedDraft)
        input.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: expectedDraft.count))
        // The editor exposes its placeholder only when the text is empty.
        // Confirm deletion before checking layout so a remaining draft cannot
        // be misreported as a failure to collapse.
        let cleared = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == %@", "Message Codex…"),
            object: input
        )
        XCTAssertEqual(XCTWaiter.wait(for: [cleared], timeout: 3), .completed,
                       "Backspaces must clear the draft; value=\(String(describing: input.value)), height=\(input.frame.height)")
        XCTAssertEqual(input.frame.height, ceil(scaledBodyFont.lineHeight), accuracy: 2,
                       "Clearing a long draft must return the composer to one visible line")
        XCTAssertTrue(keyboard.exists)
        XCTAssertTrue(input.isHittable)
        XCTAssertTrue(send.isHittable)
        XCTAssertTrue(send.isEnabled, "The remaining attachments allow an attachment-only send")
        attachScreenshot(named: "fixture-attachments-cleared-draft-accessibility-xxxl", of: app)
    }

    func testGatedSendComposerReflowsAtAccessibilityXXXL() {
        let app = launchFixtureApp(
            launchArguments: [
                "-UIPreferredContentSizeCategoryName",
                UIContentSizeCategory.accessibilityExtraExtraExtraLarge.rawValue,
            ],
            environment: ["TOASTTY_MOBILE_FIXTURE_SCENARIO": "gated-send"]
        )
        openGatedSendConversation(in: app)

        let input = composerInput(in: app)
        let send = app.buttons["toastty-mobile-composer-send"]
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        let keyboard = app.keyboards.firstMatch
        XCTAssertFalse(
            keyboard.waitForExistence(timeout: 2),
            "Opening a conversation should not focus the composer"
        )
        XCTAssertTrue(input.isHittable)
        input.tap()
        XCTAssertTrue(
            keyboard.waitForExistence(timeout: 5),
            "Tapping the composer should present the keyboard"
        )
        input.typeText("Accessible send")
        let title = app.staticTexts["toastty-mobile-conversation-title"]
        let back = app.navigationBars.firstMatch.buttons.firstMatch
        attachScreenshot(named: "fixture-gated-send-accessibility-xxxl", of: app)
        XCTAssertEqual(title.label, "Changelog + tag")
        XCTAssertTrue(title.isHittable)
        XCTAssertTrue(back.isHittable)
        let keyboardObstructionTop = topOfKeyboardObstruction(keyboard)
        XCTAssertLessThanOrEqual(
            input.frame.maxY,
            keyboardObstructionTop + 1,
            "The focused message field must remain fully visible above the keyboard and prediction bar"
        )
        XCTAssertTrue(send.isHittable)
        XCTAssertTrue(send.isEnabled)
        XCTAssertGreaterThan(
            send.frame.minX,
            input.frame.minX,
            "The compact Send control should follow the message field visually"
        )
        XCTAssertLessThanOrEqual(
            send.frame.maxY,
            keyboardObstructionTop + 1,
            "Send must remain fully visible above the keyboard and prediction bar"
        )
    }

    func testExecutionProfileRemainsAboveComposerWithKeyboardAndDisabledNotice() {
        let app = launchFixtureApp(
            environment: ["TOASTTY_MOBILE_FIXTURE_SCENARIO": "gated-send"]
        )
        openGatedSendConversation(in: app)
        let profile = app.staticTexts["toastty-mobile-session-execution-profile"]
        let input = composerInput(in: app)
        XCTAssertTrue(profile.waitForExistence(timeout: 5))
        XCTAssertEqual(profile.label, "Model: gpt-6. Reasoning: xhigh")
        XCTAssertLessThanOrEqual(profile.frame.maxY, input.frame.minY)
        input.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        input.typeText("Use build 413")
        XCTAssertTrue(profile.isHittable)
        XCTAssertLessThanOrEqual(profile.frame.maxY, input.frame.minY)
        let tab = app.staticTexts["toastty-mobile-workspace-tab"]
        XCTAssertEqual(tab.label, "Mac tab: Release preparation — changelog, signing, and TestFlight verification")
        XCTAssertTrue(tab.isHittable)
        XCTAssertGreaterThanOrEqual(tab.frame.minX, profile.frame.maxX)
        XCTAssertLessThanOrEqual(tab.frame.maxY, input.frame.minY)
        XCTAssertEqual(input.value as? String, "Use build 413")
        attachScreenshot(named: "execution-profile-keyboard", of: app)
        app.buttons["toastty-mobile-composer-send"].tap()
        let status = app.descendants(matching: .any)["toastty-mobile-composer-status"]
        XCTAssertTrue(status.waitForExistence(timeout: 5))
        XCTAssertTrue(profile.exists)
        XCTAssertLessThanOrEqual(profile.frame.maxY, input.frame.minY)
        XCTAssertLessThanOrEqual(input.frame.maxY, status.frame.minY)
        attachScreenshot(named: "execution-profile-disabled-notice", of: app)
    }

    func testLongExecutionProfileWrapsAtAccessibilityXXXLAboveDisabledComposer() {
        let app = launchFixtureApp(launchArguments: [
            "-UIPreferredContentSizeCategoryName",
            UIContentSizeCategory.accessibilityExtraExtraExtraLarge.rawValue,
        ])
        openFixtureConversation(in: app)
        let profile = app.staticTexts["toastty-mobile-session-execution-profile"]
        let input = composerInput(in: app)
        let status = app.descendants(matching: .any)["toastty-mobile-composer-status"]
        XCTAssertTrue(profile.waitForExistence(timeout: 5))
        XCTAssertEqual(profile.label,
                       "Model: claude-opus-long-provider-model-identifier-for-accessibility-layout. Reasoning: high")
        XCTAssertGreaterThan(profile.frame.height, 40, "The long identifier should wrap at accessibility size")
        XCTAssertGreaterThanOrEqual(profile.frame.minX, 0)
        XCTAssertLessThanOrEqual(profile.frame.maxX, app.frame.maxX)
        XCTAssertLessThanOrEqual(profile.frame.maxY, input.frame.minY)
        XCTAssertTrue(status.exists)
        XCTAssertLessThanOrEqual(input.frame.maxY, status.frame.minY)
        let tab = app.staticTexts["toastty-mobile-workspace-tab"]
        XCTAssertTrue(tab.exists)
        XCTAssertGreaterThan(tab.frame.width, 0)
        XCTAssertLessThanOrEqual(tab.frame.maxX, app.frame.maxX)
        XCTAssertLessThanOrEqual(tab.frame.maxY, input.frame.minY)
        attachScreenshot(named: "execution-profile-accessibility-xxxl", of: app)
    }

    func testUnreportedExecutionProfileHasNoComposerRow() {
        let app = launchFixtureApp()
        openWorkspace(toasttyWorkspaceID, in: app)
        let session = app.buttons["toastty-mobile-workspace-session-\(workingConversationID)"]
        XCTAssertTrue(scrollWorkspaceTo(session, in: app))
        session.tap()
        XCTAssertTrue(composerInput(in: app).waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["toastty-mobile-session-execution-profile"].exists)
        XCTAssertFalse(app.staticTexts["toastty-mobile-workspace-tab"].exists)
    }

    func testTabWithoutExecutionProfileUsesTrailingComposerRow() {
        let app = launchFixtureApp()
        openWorkspace(releaseWorkspaceID, in: app)
        let session = app.buttons["toastty-mobile-workspace-session-B1000000-0000-0000-0000-000000000008"]
        XCTAssertTrue(scrollWorkspaceTo(session, in: app))
        session.tap()
        let input = composerInput(in: app)
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        let tab = app.staticTexts["toastty-mobile-workspace-tab"]
        XCTAssertTrue(tab.exists)
        XCTAssertFalse(app.staticTexts["toastty-mobile-session-execution-profile"].exists)
        XCTAssertGreaterThan(tab.frame.midX, app.frame.midX)
        XCTAssertLessThanOrEqual(tab.frame.maxY, input.frame.minY)
        attachScreenshot(named: "tab-only-composer-row", of: app)
    }

    func testReconnectingKeepsExecutionProfileAndWorkspaceTabLabels() {
        let app = launchFixtureApp(
            environment: ["TOASTTY_MOBILE_FIXTURE_SCENARIO": "reconnecting"]
        )
        openFixtureConversation(in: app)

        let status = app.descendants(matching: .any)["toastty-mobile-conversation-status"]
        XCTAssertTrue(status.waitForExistence(timeout: 5))
        XCTAssertEqual(status.label, "Reconnecting to your Mac")

        let profile = app.staticTexts["toastty-mobile-session-execution-profile"]
        XCTAssertTrue(profile.waitForExistence(timeout: 5))
        XCTAssertEqual(
            profile.label,
            "Model: claude-opus-long-provider-model-identifier-for-accessibility-layout. Reasoning: high"
        )
        XCTAssertEqual(
            app.staticTexts["toastty-mobile-workspace-tab"].label,
            "Mac tab: Release preparation — changelog, signing, and TestFlight verification"
        )
    }

    private func topOfKeyboardObstruction(_ keyboard: XCUIElement) -> CGFloat {
        var top = keyboard.frame.minY
        for element in keyboard.descendants(matching: .any).allElementsBoundByIndex {
            let frame = element.frame
            if frame.isEmpty == false, frame.minY > 0 {
                top = min(top, frame.minY)
            }
        }
        return top
    }

    private func assertReadyMessageStartsWithContext(in app: XCUIApplication, sequence: UInt64 = 13) {
        let message = app.descendants(matching: .any)["toastty-mobile-transcript-row-\(sequence)"]
        XCTAssertTrue(message.waitForExistence(timeout: 5))
        let showsResponseContext = waitUntil(timeout: 5) {
            let top = max(
                app.scrollViews["toastty-mobile-transcript"].frame.minY,
                app.navigationBars.firstMatch.frame.maxY
            )
            // The navigation bar extends below the scroll content's top
            // inset. Require visible context, not an exact inset measurement.
            return message.frame.minY >= top + 12 && message.frame.minY <= top + 44
        }
        print("ENTRY_RESPONSE_FRAMES response=\(message.frame) transcript=\(app.scrollViews["toastty-mobile-transcript"].frame) navigation=\(app.navigationBars.firstMatch.frame)")
        attachScreenshot(named: "fixture-ready-response-context-\(sequence)", of: app)
        XCTAssertTrue(showsResponseContext, "The ready session should show some context above its latest response", file: #filePath, line: #line)
        XCTAssertTrue(app.buttons["toastty-mobile-transcript-jump-latest"].waitForExistence(timeout: 5))
    }

    private func launchFixtureApp(
        launchArguments: [String] = [],
        environment: [String: String] = [:]
    ) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["TOASTTY_MOBILE_USE_FIXTURE"] = "1"
        for (key, value) in environment {
            app.launchEnvironment[key] = value
        }
        app.launchArguments += launchArguments
        app.launch()
        return app
    }

    private func launchFixtureConversation() -> XCUIApplication {
        let app = launchFixtureApp()
        openFixtureConversation(in: app)
        return app
    }

    private func composerInput(in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)["toastty-mobile-composer-input"]
    }

    private var accessibilityContentSizeCategories: [UIContentSizeCategory] {
        [
            .accessibilityMedium,
            .accessibilityLarge,
            .accessibilityExtraLarge,
            .accessibilityExtraExtraLarge,
            .accessibilityExtraExtraExtraLarge,
        ]
    }

    private func openFixtureConversation(in app: XCUIApplication) {
        openWorkspace(toasttyWorkspaceID, in: app)

        let sessionButton = app.buttons["toastty-mobile-workspace-session-\(pendingInteractionID)"]
        XCTAssertTrue(scrollWorkspaceTo(sessionButton, in: app))
        sessionButton.tap()
        XCTAssertTrue(app.staticTexts["toastty-mobile-conversation-title"].waitForExistence(timeout: 5))
    }

    private func openGatedSendConversation(in app: XCUIApplication) {
        let readyCard = app.buttons[
            "toastty-mobile-grouped-card-\(openPromptConversationID)"
        ]
        XCTAssertTrue(scrollHomeTo(readyCard, in: app))
        readyCard.tap()
        XCTAssertTrue(
            app.staticTexts["toastty-mobile-conversation-title"].waitForExistence(timeout: 5)
        )
    }

    private func openWorkspace(
        _ workspaceID: String,
        in app: XCUIApplication,
        attempts: Int = 12
    ) {
        let home = app.descendants(matching: .any)["toastty-mobile-home"]
        XCTAssertTrue(home.waitForExistence(timeout: 10))

        let workspace = app.buttons["toastty-mobile-workspace-\(workspaceID)"]
        for _ in 0..<attempts {
            if workspace.exists, workspace.isHittable {
                workspace.tap()
                return
            }
            home.swipeUp()
        }

        XCTFail("Workspace \(workspaceID) was not reachable from Home after \(attempts) swipes")
    }

    private func scrollHomeTo(
        _ element: XCUIElement,
        in app: XCUIApplication,
        attempts: Int = 12
    ) -> Bool {
        let home = app.descendants(matching: .any)["toastty-mobile-home"]
        for _ in 0..<attempts {
            if element.exists, element.isHittable { return true }
            home.swipeUp()
        }
        // The element may sit above what an earlier scroll reached.
        for _ in 0..<attempts {
            if element.exists, element.isHittable { return true }
            home.swipeDown()
        }
        return element.exists && element.isHittable
    }

    private func scrollWorkspaceTo(
        _ element: XCUIElement,
        in app: XCUIApplication,
        attempts: Int = 12
    ) -> Bool {
        for _ in 0..<attempts {
            if element.exists, element.isHittable { return true }
            app.swipeUp()
        }
        return element.exists && element.isHittable
    }

    private func scrollToOlder(
        _ element: XCUIElement,
        in app: XCUIApplication,
        attempts: Int = 12,
        requireHittable: Bool = true
    ) -> Bool {
        let transcript = app.descendants(matching: .any)["toastty-mobile-transcript"]
        for _ in 0..<attempts {
            if element.exists, requireHittable == false || element.isHittable { return true }
            transcript.swipeDown()
        }
        return element.exists && (requireHittable == false || element.isHittable)
    }

    private func scrollToNewer(
        _ element: XCUIElement,
        in app: XCUIApplication,
        attempts: Int = 12
    ) -> Bool {
        let transcript = app.descendants(matching: .any)["toastty-mobile-transcript"]
        for _ in 0..<attempts {
            if element.exists, element.isHittable { return true }
            transcript.swipeUp()
        }
        return element.exists && element.isHittable
    }

    private func assertToasttyWorkspace(in app: XCUIApplication) {
        let detail = app.descendants(matching: .any)["toastty-mobile-workspace-detail"]
        let context = app.descendants(matching: .any)["toastty-mobile-workspace-context"]

        XCTAssertTrue(detail.waitForExistence(timeout: 5))
        XCTAssertTrue(app.navigationBars["toastty"].exists)
        // The list is lazy, so at large text sizes the count sits below the
        // panels until scrolled to.
        XCTAssertTrue(scrollWorkspaceTo(context, in: app))
        XCTAssertEqual(context.label, "4 sessions")
    }

    /// The session filter persists across launches of the installed app, so
    /// a test that needs All selects it rather than assuming it.
    private func showAllSessions(in app: XCUIApplication) {
        let all = app.segmentedControls["toastty-mobile-workspace-session-filter"].buttons["All"]
        XCTAssertTrue(all.waitForExistence(timeout: 10))
        if all.isSelected == false { all.tap() }
    }

    /// Seconds in a `4m 12s` or `45s` label.
    private func elapsedSeconds(_ label: String) -> Int? {
        let parts = label.split(separator: " ")
        var seconds = 0
        for part in parts {
            if part.hasSuffix("m"), let minutes = Int(part.dropLast()) {
                seconds += minutes * 60
            } else if part.hasSuffix("s"), let value = Int(part.dropLast()) {
                seconds += value
            } else {
                return nil
            }
        }
        return parts.isEmpty ? nil : seconds
    }

    private func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        }
        return condition()
    }

    private func waitForLabelContaining(
        _ element: XCUIElement,
        _ text: String,
        timeout: TimeInterval = 5
    ) -> Bool {
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label CONTAINS %@", text),
            object: element
        )
        return XCTWaiter().wait(for: [expectation], timeout: timeout) == .completed
    }

    private func waitForLabel(
        _ element: XCUIElement,
        _ label: String,
        timeout: TimeInterval = 5
    ) -> Bool {
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label == %@", label),
            object: element
        )
        return XCTWaiter().wait(for: [expectation], timeout: timeout) == .completed
    }

    private func attachScreenshot(named name: String, of app: XCUIApplication) {
        attachScreenshot(named: name, screenshot: app.screenshot())
    }

    private func attachScreenshot(named name: String, screenshot: XCUIScreenshot) {
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func recognizedText(in screenshot: XCUIScreenshot) throws -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        guard let image = screenshot.image.cgImage else {
            XCTFail("The composer screenshot did not contain a CGImage")
            return ""
        }

        try VNImageRequestHandler(cgImage: image).perform([request])
        return (request.results ?? [])
            .compactMap { $0.topCandidates(1).first?.string }
            .joined(separator: " ")
    }
}
