import Foundation
import Testing

@Suite("Linux appearance", .serialized)
struct AppearanceBroadwayTests {
    @Test(
        .enabled(if: ProcessInfo.processInfo.environment["TOASTTY_LINUX_SKIP_GUI_TESTS"] != "1"),
        .disabled(if: RestartTestHarness.restylingDropsBroadwayConnection, "GTK before 4.16 can drop the Broadway connection when the window restyles")
    )
    func appearanceFollowsSystemAndUpdatesOpenPanels() throws {
        // Libadwaita's simulated desktop preference does not touch the user's
        // GNOME settings and works without a session portal in the test display.
        guard let harness = try RestartTestHarness(
            name: "appearance", extraEnvironment: ["ADW_DEBUG_COLOR_SCHEME": "prefer-dark"]
        ) else { return }
        let fixtures = harness.work.appendingPathComponent("fixtures")
        try PanelsBroadwaySmokeTests.writeFixtures(fixtures)
        try harness.run("live-themes", """
        expect prefStyle=system effectiveStyle=dark
        action app.preferences
        wait 200
        preferences style light
        expect prefStyle=light effectiveStyle=light prefsDialogStyle=light
        close-dialog
        perform browser.create
        web-wait text Press
        web-expect getComputedStyle(document.body).backgroundColor => "rgb(250, 250, 251)"
        web-eval window.appearanceTest = true
        color-scheme system
        wait 300
        expect prefStyle=system effectiveStyle=dark
        web-expect getComputedStyle(document.body).backgroundColor => "rgb(36, 36, 36)"
        web-expect window.appearanceTest => true
        action help.getting-started
        web-wait text Get Started with Toastty
        web-expect getComputedStyle(document.documentElement).colorScheme => "dark"
        color-scheme light
        wait 300
        web-expect getComputedStyle(document.documentElement).colorScheme => "light"
        doc-open \(fixtures.path)/notes.md
        web-wait ready
        web-wait text Rendered
        web-expect window.ToasttyLocalDocumentPanel.getCurrentBootstrap().theme => "light"
        color-scheme dark
        wait 300
        web-expect window.ToasttyLocalDocumentPanel.getCurrentBootstrap().theme => "dark"
        scratchpad-open \(fixtures.path)/scratch.html Fixture Scratchpad
        web-wait ready
        web-wait text Scratchpad fixture
        web-expect document.documentElement.dataset.theme => "dark"
        color-scheme light
        wait 300
        web-expect document.documentElement.dataset.theme => "light"
        web-expect document.querySelector("iframe").srcdoc.includes('dataset.toasttyTheme="light"') => true
        web-expect window.ToasttyScratchpadPanel.getCurrentBootstrap().revision => 1
        quit
        """)
    }
}
