import Foundation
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
