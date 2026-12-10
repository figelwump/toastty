import Foundation
import Glibc
import Testing

/// Web pages are built only while their workspace is in view, so hidden
/// workspaces hold no WebKit web process; and a closed Scratchpad comes back
/// from the empty right panel's "Recently opened" menu, as on macOS. Once
/// a workspace is marked done, it keeps only the page on screen, and that
/// page goes when it leaves the screen. Runs
/// `toastty-linux` on a private Broadway display with an isolated runtime
/// home. Screenshots land in `artifacts/manual/linux-page-release/`.
///
/// Skip with `TOASTTY_LINUX_SKIP_GUI_TESTS=1`.
@Suite("Web page release Broadway", .serialized)
struct WebPageReleaseBroadwayTests {
    typealias Smoke = PanelsBroadwaySmokeTests

    static func script(fixtures: URL) -> String {
        let f = fixtures.path
        let out = "artifacts/manual/linux-page-release"
        return """
        wait 300
        browser-open file://\(f)/page.html
        web-wait ready
        web-wait text Hello from file page
        scratchpad-open \(f)/scratch.html Kept Scratchpad
        web-wait ready
        web-wait text Scratchpad fixture
        expect rightPanelTabs=2 webPanels=2 webKind=scratchpad
        wait-web-processes 2
        screenshot \(out)/01-two-pages.png
        action workspace.create
        wait 300
        expect webPanels=0
        wait-web-processes 0
        screenshot \(out)/02-other-workspace.png
        action workspace.select-previous
        wait 300
        web-wait ready
        web-wait text Scratchpad fixture
        expect rightPanelTabs=2 webPanels=1 webKind=scratchpad
        wait-web-processes 1
        screenshot \(out)/03-back-only-shown-tab.png
        right-panel-close
        wait 300
        web-wait ready
        expect rightPanelTabs=1 webPanels=1 webKind=browser
        right-panel-close
        wait 300
        expect rightPanelTabs=0 webPanels=0
        wait-web-processes 0
        expect rightPanel=true recentEntries=2
        screenshot \(out)/04-empty-recently-opened.png
        right-panel-reopen Kept Scratchpad
        wait 300
        web-wait ready
        web-wait text Scratchpad fixture
        expect rightPanelTabs=1 webPanels=1 webKind=scratchpad webTitle=Kept_Scratchpad
        screenshot \(out)/05-reopened-scratchpad.png
        action workspace.create
        wait 300
        browser-open file://\(f)/page.html
        web-wait ready
        scratchpad-open \(f)/scratch.html Done Scratchpad
        web-wait ready
        web-wait text Scratchpad fixture
        expect rightPanelTabs=2 webPanels=2 webKind=scratchpad
        wait-web-processes 2
        workspace-done
        wait 300
        expect webPanels=1 webKind=scratchpad
        wait-web-processes 1
        screenshot \(out)/06-done-keeps-only-shown-page.png
        action window.toggle-right-panel
        wait 300
        expect webPanels=0
        wait-web-processes 0
        action window.toggle-right-panel
        wait 300
        web-wait ready
        web-wait text Scratchpad fixture
        expect webPanels=1 webKind=scratchpad
        wait-web-processes 1
        quit
        """
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["TOASTTY_LINUX_SKIP_GUI_TESTS"] != "1"))
    func hiddenAndFinishedWorkspacesReleasePagesAndClosedScratchpadsReopen() throws {
        guard let broadwayd = Smoke.which("gtk4-broadwayd") else { Issue.record("gtk4-broadwayd not installed"); return }
        guard let binary = Smoke.appBinary() else { Issue.record("toastty-linux binary not found; build it first"); return }

        let output = Smoke.repoRoot.appendingPathComponent("artifacts/manual/linux-page-release")
        try? FileManager.default.removeItem(at: output)
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("toastty-page-release-\(UUID().uuidString)")
        let fixtures = work.appendingPathComponent("fixtures")
        try Smoke.writeFixtures(fixtures)
        let scriptURL = work.appendingPathComponent("script.txt")
        try Self.script(fixtures: fixtures).write(to: scriptURL, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: work) }

        let (broadway, display) = try BroadwayLauncher.start(
            broadwayd, displays: 55..<80, environment: Smoke.environment([:]), log: work.appendingPathComponent("broadwayd.log")
        )
        defer { kill(broadway.processIdentifier, SIGKILL); _ = Smoke.waitForExit(broadway, timeout: 5) }

        let runtimeHome = work.appendingPathComponent("runtime-home")
        try FileManager.default.createDirectory(at: runtimeHome, withIntermediateDirectories: true)
        let app = try Smoke.launch(binary, [], environment: Smoke.environment([
            "GDK_BACKEND": "broadway",
            "BROADWAY_DISPLAY": ":\(display)",
            "TOASTTY_RUNTIME_HOME": runtimeHome.path,
            "TOASTTY_LINUX_EPHEMERAL_BROWSER": "1",
            "TOASTTY_LINUX_SMOKE_SCRIPT": scriptURL.path,
            "TOASTTY_LINUX_AUTOMATION_ROOT": Smoke.repoRoot.path,
            "TOASTTY_APP_RESOURCES_PATH": Smoke.repoRoot.appendingPathComponent("Sources/App/Resources").path,
        ]), log: work.appendingPathComponent("app.log"))

        let exitStatus = Smoke.waitForExit(app, timeout: 240)
        if exitStatus == nil {
            kill(app.processIdentifier, SIGKILL)
            Issue.record("toastty-linux did not quit within 240s")
        }
        let log = (try? String(contentsOf: work.appendingPathComponent("app.log"), encoding: .utf8)) ?? ""
        let failures = log.split(separator: "\n").filter { $0.contains("[automation] FAIL") }
        #expect(failures.isEmpty, "automation failures:\n\(failures.joined(separator: "\n"))")
        #expect(exitStatus == 0, "exit status \(String(describing: exitStatus)); log:\n\(log.suffix(4000))")
        for name in ["01-two-pages.png", "02-other-workspace.png", "03-back-only-shown-tab.png", "04-empty-recently-opened.png", "05-reopened-scratchpad.png", "06-done-keeps-only-shown-page.png"] {
            let size = (try? FileManager.default.attributesOfItem(atPath: output.appendingPathComponent(name).path)[.size] as? Int) ?? 0
            #expect(size > 10_000, "\(name) missing or empty")
        }
    }
}
