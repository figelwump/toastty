import Foundation
import Glibc
import Testing
@testable import ToasttyLinuxUI

@Suite("Web process recovery policy")
struct WebProcessRecoveryPolicyTests {
    @Test func reloadsOnceThenShowsTheNotice() {
        let now = Date()
        #expect(WebProcessRecovery.decide(reloadsAutomatically: true, lastAutomaticReload: nil, now: now) == .reload)
        // A process that ends again soon after the automatic reload.
        #expect(WebProcessRecovery.decide(reloadsAutomatically: true, lastAutomaticReload: now.addingTimeInterval(-5), now: now) == .showNotice)
        #expect(WebProcessRecovery.decide(reloadsAutomatically: true, lastAutomaticReload: now.addingTimeInterval(-59), now: now) == .showNotice)
        // A later, unrelated crash reloads by itself again.
        #expect(WebProcessRecovery.decide(reloadsAutomatically: true, lastAutomaticReload: now.addingTimeInterval(-60), now: now) == .reload)
    }

    @Test func browserPagesOnlyShowTheNotice() {
        #expect(WebProcessRecovery.decide(reloadsAutomatically: false, lastAutomaticReload: nil, now: Date()) == .showNotice)
    }

    @Test func namesTerminationReasons() {
        #expect(WebProcessRecovery.reasonName(0) == "crashed")
        #expect(WebProcessRecovery.reasonName(1) == "exceeded-memory-limit")
        #expect(WebProcessRecovery.reasonName(2) == "terminated-by-api")
        #expect(WebProcessRecovery.reasonName(9) == "unknown-9")
    }
}

/// A Scratchpad whose web process is killed reloads by itself once; killed
/// again at once, it shows the stopped notice, whose Reload brings the
/// document back. A browser page shows the notice at once. Runs
/// `toastty-linux` on a private Broadway display with an isolated runtime
/// home. Screenshots land in `artifacts/manual/linux-web-process-recovery/`.
///
/// Skip with `TOASTTY_LINUX_SKIP_GUI_TESTS=1`.
@Suite("Web process recovery Broadway", .serialized)
struct WebProcessRecoveryBroadwayTests {
    typealias Smoke = PanelsBroadwaySmokeTests

    static let screenshots = [
        "01-scratchpad.png", "02-reloaded-by-itself.png", "03-stopped-notice.png",
        "04-reloaded-from-notice.png", "05-browser-stopped-notice.png", "06-browser-reloaded.png",
    ]

    static func script(fixtures: URL) -> String {
        let f = fixtures.path
        let out = "artifacts/manual/linux-web-process-recovery"
        return """
        wait 300
        scratchpad-open \(f)/scratch.html Crash Scratchpad
        web-wait ready
        web-wait text Scratchpad fixture
        wait-web-processes 1
        screenshot \(out)/01-scratchpad.png
        web-crash
        web-wait ready
        web-wait text Scratchpad fixture
        expect webKind=scratchpad webTerminations=1 webStoppedNotice=false
        wait-web-processes 1
        screenshot \(out)/02-reloaded-by-itself.png
        web-crash
        wait 500
        expect webKind=scratchpad webTerminations=2 webStoppedNotice=true
        screenshot \(out)/03-stopped-notice.png
        web-notice-reload
        web-wait ready
        web-wait text Scratchpad fixture
        expect webTerminations=2 webStoppedNotice=false
        wait-web-processes 1
        screenshot \(out)/04-reloaded-from-notice.png
        right-panel-close
        wait 300
        wait-web-processes 0
        browser-open file://\(f)/page.html
        web-wait ready
        web-wait text Hello from file page
        wait-web-processes 1
        web-crash
        wait 500
        expect webKind=browser webTerminations=1 webStoppedNotice=true
        screenshot \(out)/05-browser-stopped-notice.png
        web-notice-reload
        web-wait ready
        web-wait text Hello from file page
        expect webStoppedNotice=false
        screenshot \(out)/06-browser-reloaded.png
        quit
        """
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["TOASTTY_LINUX_SKIP_GUI_TESTS"] != "1"))
    func killedPagesReloadOnceThenShowTheStoppedNotice() throws {
        guard let broadwayd = Smoke.which("gtk4-broadwayd") else { Issue.record("gtk4-broadwayd not installed"); return }
        guard let binary = Smoke.appBinary() else { Issue.record("toastty-linux binary not found; build it first"); return }

        let output = Smoke.repoRoot.appendingPathComponent("artifacts/manual/linux-web-process-recovery")
        try? FileManager.default.removeItem(at: output)
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("toastty-web-recovery-\(UUID().uuidString)")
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
        // The runtime-isolated log records each termination and what the panel did.
        let appLog = (try? String(contentsOf: runtimeHome.appendingPathComponent("logs/toastty.log"), encoding: .utf8))
            ?? Self.firstLog(under: runtimeHome) ?? ""
        #expect(appLog.contains("A web panel's page process ended"), "termination not logged")
        #expect(appLog.contains("\"recovery\":\"reload\""), "automatic reload not logged")
        #expect(appLog.contains("\"recovery\":\"show-notice\""), "stopped notice not logged")
        for name in Self.screenshots {
            let size = (try? FileManager.default.attributesOfItem(atPath: output.appendingPathComponent(name).path)[.size] as? Int) ?? 0
            #expect(size > 10_000, "\(name) missing or empty")
        }
    }

    /// `toastty.log` anywhere in the isolated runtime home.
    static func firstLog(under root: URL) -> String? {
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { return nil }
        for case let url as URL in walker where url.lastPathComponent == "toastty.log" {
            return try? String(contentsOf: url, encoding: .utf8)
        }
        return nil
    }
}
