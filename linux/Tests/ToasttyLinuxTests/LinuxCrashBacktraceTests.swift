import Foundation
import Glibc
import Testing
@testable import ToasttyLinuxUI

@Suite("Crash backtrace files")
struct LinuxCrashBacktraceTests {
    @Test func installedAppWritesBesideTheStateLog() {
        let environment = ["HOME": "/home/u", "XDG_STATE_HOME": "/home/u/.local/state"]
        let plan = LinuxCrashBacktrace.plan(arguments: ["toastty-linux"], environment: environment)
        let directory = "/home/u/.local/state/toastty/crashes"
        #expect(plan == .reexec(
            settings: "enable=yes,interactive=no,color=no,threads=all,registers=crashed,images=mentioned,output-to=\(directory)",
            directory: URL(filePath: directory, directoryHint: .isDirectory)
        ))
    }

    @Test func installedLauncherStartsTheBacktracer() {
        let environment = ["HOME": "/home/u", "XDG_STATE_HOME": "/home/u/.local/state"]
        let launcher = "/home/u/.local/lib/toastty/libexec/swift/linux/toastty-crash-backtrace"
        guard case .reexec(let settings, _) = LinuxCrashBacktrace.plan(
            arguments: ["toastty-linux"], environment: environment, launcherPath: launcher
        ) else {
            Issue.record("expected a re-exec plan")
            return
        }
        #expect(settings.hasSuffix(",swift-backtrace=\(launcher)"))
        #expect(LinuxCrashBacktrace.settings(directoryPath: "/d", launcherPath: "/a,b/launcher")?.contains("swift-backtrace") == false)
    }

    @Test func launcherIsFoundBesideTheInstalledBacktracer() throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "crash-install-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let linux = root.appending(path: "lib/toastty/libexec/swift/linux")
        try FileManager.default.createDirectory(at: linux, withIntermediateDirectories: true)
        let app = root.appending(path: "lib/toastty/bin/toastty-linux").path
        let launcher = linux.appending(path: "toastty-crash-backtrace").path
        #expect(LinuxCrashBacktrace.installedLauncherPath(executablePath: app) == nil)
        for name in ["toastty-crash-backtrace", "swift-backtrace"] {
            let path = linux.appending(path: name).path
            FileManager.default.createFile(atPath: path, contents: Data(), attributes: [.posixPermissions: 0o755])
            // Only the launcher: nothing to run.
            if name == "toastty-crash-backtrace" {
                #expect(LinuxCrashBacktrace.installedLauncherPath(executablePath: app) == nil)
            }
        }
        #expect(LinuxCrashBacktrace.installedLauncherPath(executablePath: app) == launcher)
    }

    /// The built launcher hands the real swift-backtrace (a script beside it
    /// here) the same arguments and only fds 0-2 and the memserver socket on
    /// fd 4, not the app's other descriptors.
    @Test func launcherKeepsOnlyTheBacktracerSocket() throws {
        let buildDirectory = try #require(URL(filePath: "/proc/self/exe").resolvingSymlinksInPath().deletingLastPathComponent() as URL?)
        let built = buildDirectory.appending(path: "toastty-crash-backtrace")
        try #require(FileManager.default.isExecutableFile(atPath: built.path), "build the toastty-crash-backtrace product")
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "crash-launcher-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let launcher = directory.appending(path: "toastty-crash-backtrace")
        try FileManager.default.copyItem(at: built, to: launcher)
        let report = directory.appending(path: "report.txt")
        let fake = directory.appending(path: "swift-backtrace")
        try """
        #!/bin/sh
        echo "args: $*" > '\(report.path)'
        for fd in /proc/$$/fd/*; do echo "fd ${fd##*/}"; done >> '\(report.path)'
        """.write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)

        var actions = posix_spawn_file_actions_t()
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        for fd: Int32 in [4, 7, 9] {
            posix_spawn_file_actions_addopen(&actions, fd, "/dev/null", O_RDONLY, 0)
        }
        let argv = [launcher.path, "--crashinfo", "0x1"].map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var pid = pid_t()
        #expect(posix_spawn(&pid, launcher.path, &actions, nil, argv, environ) == 0)
        var status: Int32 = 0
        waitpid(pid, &status, 0)

        let lines = try String(contentsOf: report, encoding: .utf8).split(separator: "\n").map(String.init)
        #expect(lines.first == "args: --crashinfo 0x1")
        let fds = Set(lines.dropFirst().map { $0.replacingOccurrences(of: "fd ", with: "") })
        #expect(fds.contains("4"))
        #expect(fds.contains("7") == false)
        #expect(fds.contains("9") == false)
    }

    @Test func isolatedRuntimeWritesBesideItsOwnLog() {
        let environment = ["HOME": "/home/u", "TOASTTY_RUNTIME_HOME": "/tmp/rt"]
        guard case .reexec(_, let directory) = LinuxCrashBacktrace.plan(arguments: ["toastty-linux"], environment: environment) else {
            Issue.record("expected a re-exec plan")
            return
        }
        #expect(directory.path == "/tmp/rt/logs/crashes")
    }

    @Test func reexecutedProcessClearsTheInheritedSettings() {
        let environment = ["HOME": "/home/u", "SWIFT_BACKTRACE": "enable=yes", "TOASTTY_CRASH_BACKTRACE_REEXEC": "1"]
        #expect(LinuxCrashBacktrace.plan(arguments: ["toastty-linux"], environment: environment) == .clearInheritedSettings)
    }

    @Test func userSettingsAndAutomationRunsAreLeftAlone() {
        let home = ["HOME": "/home/u"]
        #expect(LinuxCrashBacktrace.plan(arguments: ["toastty-linux"], environment: home.merging(["SWIFT_BACKTRACE": "enable=no"]) { $1 }) == .none)
        #expect(LinuxCrashBacktrace.plan(arguments: ["toastty-linux"], environment: home.merging(["TOASTTY_AUTOMATION": "1"]) { $1 }) == .none)
        #expect(LinuxCrashBacktrace.plan(arguments: ["toastty-linux"], environment: home.merging(["TOASTTY_LINUX_SMOKE_SCRIPT": "/s"]) { $1 }) == .none)
        #expect(LinuxCrashBacktrace.plan(arguments: ["toastty-linux", "--automation"], environment: home) == .none)
        // TOASTTY_AUTOMATION=0 is a normal session (e2e persistence runs).
        let normal = LinuxCrashBacktrace.plan(arguments: ["toastty-linux"], environment: home.merging(["TOASTTY_AUTOMATION": "0"]) { $1 })
        #expect(normal != .none)
    }

    @Test func pathsTheSettingsCannotCarryAreRefused() {
        #expect(LinuxCrashBacktrace.settings(directoryPath: "/a,b/crashes") == nil)
        #expect(LinuxCrashBacktrace.settings(directoryPath: "relative/crashes") == nil)
        let environment = ["HOME": "/home/u", "XDG_STATE_HOME": "/home/u/st,ate"]
        #expect(LinuxCrashBacktrace.plan(arguments: ["toastty-linux"], environment: environment) == .none)
    }

    @Test func reportsAreListedNewestFirst() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "crash-reports-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for (index, name) in ["toastty-linux-1-1.log", "toastty-linux-2-2.log", "notes.txt"].enumerated() {
            let url = directory.appending(path: name)
            try Data("x".utf8).write(to: url)
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: TimeInterval(1_000 + index))],
                ofItemAtPath: url.path
            )
        }
        let names = LinuxCrashBacktrace.reportsNewestFirst(in: directory).map(\.url.lastPathComponent)
        #expect(names == ["toastty-linux-2-2.log", "toastty-linux-1-1.log"])
    }
}
