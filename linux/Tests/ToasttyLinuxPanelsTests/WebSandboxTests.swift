import Foundation
import Glibc
import Testing
@testable import ToasttyLinuxUI

@Suite("Web sandbox check")
struct WebSandboxTests {
    private static func tries(_ environment: [String: String] = [:], files: Set<String> = ["/usr/bin/bwrap"]) -> Bool {
        WebSandbox.shouldTry(environment: environment, fileExists: files.contains, program: "/usr/bin/bwrap")
    }

    @Test func triesOnlyWhereWebKitStartsBwrapItself() {
        #expect(Self.tries())
        #expect(Self.tries(files: []) == false)
        #expect(Self.tries(["WEBKIT_DISABLE_SANDBOX_THIS_IS_DANGEROUS": "1"]) == false)
        #expect(Self.tries(["SNAP": "/snap/toastty/1"]) == false)
        for marker in ["/.flatpak-info", "/.dockerenv", "/run/.containerenv"] {
            #expect(Self.tries(files: ["/usr/bin/bwrap", marker]) == false)
        }
    }

    @Test func reportsWhatTheSandboxProgramSays() throws {
        #expect(WebSandbox.failure(of: "/usr/bin/true") == nil)
        #expect(WebSandbox.failure(of: "/usr/bin/false") == "/usr/bin/false ended with status 256")
        #expect(WebSandbox.failure(of: "/nonexistent/bwrap")?.isEmpty == false)
    }

    @Test func readsUbuntusRestriction() {
        #expect(WebSandboxNotice.isRestrictedByAppArmor(restriction: "1\n"))
        #expect(WebSandboxNotice.isRestrictedByAppArmor(restriction: "0\n") == false)
        #expect(WebSandboxNotice.isRestrictedByAppArmor(restriction: nil) == false)
    }
}

/// With a sandbox that cannot start, a web panel shows the notice and the
/// app keeps running; Try Again opens the page once the sandbox works. Runs
/// `toastty-linux` on a private Broadway display with a stand-in for `bwrap`.
/// Screenshots land in `artifacts/manual/linux-web-sandbox/`.
///
/// Skip with `TOASTTY_LINUX_SKIP_GUI_TESTS=1`. Skipped in a container, where
/// WebKit starts no sandbox and the app has nothing to try.
@Suite("Web sandbox Broadway", .serialized)
struct WebSandboxBroadwayTests {
    typealias Smoke = PanelsBroadwaySmokeTests

    private static let isInContainer = ["/.dockerenv", "/run/.containerenv"].contains(where: FileManager.default.fileExists)

    @Test(
        .enabled(if: ProcessInfo.processInfo.environment["TOASTTY_LINUX_SKIP_GUI_TESTS"] != "1"),
        .disabled(if: isInContainer, "WebKit starts no sandbox in a container: run this test in a VM or on a PC")
    )
    func aBlockedSandboxShowsTheNoticeUntilItWorks() throws {
        guard Smoke.which("gtk4-broadwayd") != nil else { Issue.record("gtk4-broadwayd not installed"); return }
        guard let binary = Smoke.appBinary() else { Issue.record("toastty-linux binary not found; build it first"); return }

        let out = "artifacts/manual/linux-web-sandbox"
        let output = Smoke.repoRoot.appendingPathComponent(out)
        try? FileManager.default.removeItem(at: output)
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("toastty-web-sandbox-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: work) }
        let fixtures = work.appendingPathComponent("fixtures")
        try Smoke.writeFixtures(fixtures)
        // Refuses as Ubuntu 24.04 does until the file `allowed` exists.
        let allowed = work.appendingPathComponent("allowed")
        let bwrap = work.appendingPathComponent("bwrap")
        try """
        #!/bin/sh
        [ -e '\(allowed.path)' ] && exit 0
        echo 'bwrap: setting up uid map: Permission denied' >&2
        exit 1
        """.write(to: bwrap, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bwrap.path)
        let scriptURL = work.appendingPathComponent("script.txt")
        try """
        wait 300
        browser-open file://\(fixtures.path)/page.html
        wait 300
        expect rightPanelTabs=1 webPanels=0 webProcesses=0 webSandboxNotice=true
        screenshot \(out)/01-notice.png
        click web-sandbox-notice.try-again
        wait 300
        expect webPanels=0 webSandboxNotice=true
        file-write \(allowed.path) yes
        click web-sandbox-notice.try-again
        web-wait ready
        web-wait text Hello from file page
        expect webPanels=1 webKind=browser webSandboxNotice=false
        screenshot \(out)/02-opened.png
        quit
        """.write(to: scriptURL, atomically: true, encoding: .utf8)

        let (broadway, display) = try BroadwayLauncher.start(
            displays: 55..<80, environment: Smoke.environment([:]), log: work.appendingPathComponent("broadwayd.log")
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
            WebSandbox.testVariable: bwrap.path,
        ]), log: work.appendingPathComponent("app.log"))

        let exitStatus = Smoke.waitForExit(app, timeout: 120)
        if exitStatus == nil {
            kill(app.processIdentifier, SIGKILL)
            Issue.record("toastty-linux did not quit within 120s")
        }
        let log = (try? String(contentsOf: work.appendingPathComponent("app.log"), encoding: .utf8)) ?? ""
        let failures = log.split(separator: "\n").filter { $0.contains("[automation] FAIL") }
        #expect(failures.isEmpty, "automation failures:\n\(failures.joined(separator: "\n"))")
        #expect(exitStatus == 0, "exit status \(String(describing: exitStatus)); log:\n\(log.suffix(4000))")
        for name in ["01-notice.png", "02-opened.png"] {
            let size = (try? FileManager.default.attributesOfItem(atPath: output.appendingPathComponent(name).path)[.size] as? Int) ?? 0
            #expect(size > 5_000, "\(name) missing or empty")
        }
    }
}
