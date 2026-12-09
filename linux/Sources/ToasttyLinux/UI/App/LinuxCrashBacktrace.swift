import CoreState
import Foundation
import Glibc

/// Saves each crash's backtrace to a file next to Toastty's log
/// (`$XDG_STATE_HOME/toastty/crashes/`, or `<runtime home>/logs/crashes/`).
///
/// Without it the Swift runtime's backtracer prints to the app's stdout, which
/// a desktop launch sends to the journal, mixed with everything else the app
/// prints, and apport ignores `toastty-linux` because no package owns it.
///
/// When `toastty-crash-backtrace` is installed next to swift-backtrace, the
/// runtime starts it instead, and it starts swift-backtrace. On 2026-12-09 the
/// crashed app exited mid-backtrace and swift-backtrace waited forever on its
/// memory-server socket, whose other end it had inherited, and wrote nothing;
/// the launcher closes those descriptors and stops a backtrace that runs too
/// long (see linux/Sources/ToasttyCrashBacktrace/main.c).
///
/// The runtime reads `SWIFT_BACKTRACE` once, when it loads, so it cannot be
/// set from inside a running process. `prepareProcess()` runs first in `main`:
/// it sets the variable and re-executes its own binary (the same PID and
/// arguments), and in the re-executed process removes the variable again so
/// terminals, agents and the `toastty` CLI started by Toastty do not inherit it.
public enum LinuxCrashBacktrace {
    static let settingsKey = "SWIFT_BACKTRACE"
    static let reexecMarkerKey = "TOASTTY_CRASH_BACKTRACE_REEXEC"
    static let directoryName = "crashes"
    /// Older reports are removed at startup beyond this many.
    static let keptReportCount = 20
    /// Whether this process runs with the report settings (set in the
    /// re-executed process, before any other thread starts).
    nonisolated(unsafe) public private(set) static var savesReports = false
    /// The settings the re-executed process started with.
    nonisolated(unsafe) static var activeSettings: String?
    static let launcherName = "toastty-crash-backtrace"

    enum Plan: Equatable {
        /// Set `settings`, create `directory`, and re-execute.
        case reexec(settings: String, directory: URL)
        /// This is the re-executed process: the runtime has the settings.
        case clearInheritedSettings
        /// Leave the process as it is.
        case none
    }

    /// The directory crash reports go to: a `crashes` folder beside the log.
    static func directoryURL(environment: [String: String]) -> URL {
        ToasttyRuntimePaths.resolve(environment: environment)
            .defaultLogFileURL
            .deletingLastPathComponent()
            .appending(path: directoryName, directoryHint: .isDirectory)
    }

    /// The `SWIFT_BACKTRACE` value that writes reports into `directoryPath`,
    /// started through `launcherPath` when there is one. A directory makes
    /// swift-backtrace name each file `toastty-linux-<pid>-<time>.log`. The
    /// settings are comma-separated, so a path with a comma cannot be passed.
    static func settings(directoryPath: String, launcherPath: String? = nil) -> String? {
        func usable(_ path: String) -> Bool {
            path.hasPrefix("/") && path.contains(",") == false && path.contains("\n") == false
        }
        guard usable(directoryPath) else {
            return nil
        }
        var settings = [
            "enable=yes",
            // No terminal to wait on: never pause for a debugger prompt.
            "interactive=no",
            "color=no",
            "threads=all",
            "registers=crashed",
            "images=mentioned",
            "output-to=\(directoryPath)",
        ]
        if let launcherPath, usable(launcherPath) {
            settings.append("swift-backtrace=\(launcherPath)")
        }
        return settings.joined(separator: ",")
    }

    /// `toastty-crash-backtrace` in the install's `libexec/swift/linux`
    /// (`<bin>/../libexec/swift/linux`), next to the swift-backtrace it runs.
    /// Found from the app binary rather than from the runtime's own lookup:
    /// a build linked on this machine loads libswiftCore from the toolchain
    /// (its RUNPATH lists the toolchain first), and the runtime then picks the
    /// toolchain's swift-backtrace. Dev builds have no launcher.
    static func installedLauncherPath(executablePath: String) -> String? {
        let linux = URL(filePath: executablePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appending(path: "libexec/swift/linux", directoryHint: .isDirectory)
        let launcher = linux.appending(path: launcherName, directoryHint: .notDirectory).path
        let backtracer = linux.appending(path: "swift-backtrace", directoryHint: .notDirectory).path
        guard access(launcher, X_OK) == 0, access(backtracer, X_OK) == 0 else {
            return nil
        }
        return launcher
    }

    static func plan(
        arguments: [String],
        environment: [String: String],
        launcherPath: @autoclosure () -> String? = nil
    ) -> Plan {
        if environment[reexecMarkerKey] == "1" {
            return .clearInheritedSettings
        }
        // Settings the user chose win.
        if environment[settingsKey] != nil {
            return .none
        }
        // Scripted and automation runs keep the backtrace in their output,
        // where test harnesses look for it.
        if AutomationConfig.parse(arguments: arguments, environment: environment) != nil
            || environment["TOASTTY_LINUX_SMOKE_SCRIPT"] != nil {
            return .none
        }
        let directory = directoryURL(environment: environment)
        guard let settings = settings(directoryPath: directory.path, launcherPath: launcherPath()) else {
            return .none
        }
        return .reexec(settings: settings, directory: directory)
    }

    /// Call first in `main`, before any other thread starts. Returns only if
    /// the process was not re-executed.
    public static func prepareProcess() {
        let environment = ProcessInfo.processInfo.environment
        switch plan(arguments: CommandLine.arguments, environment: environment, launcherPath: (try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/exe"))
            .flatMap { installedLauncherPath(executablePath: $0) }) {
        case .none:
            return
        case .clearInheritedSettings:
            savesReports = true
            activeSettings = environment[settingsKey]
            unsetenv(settingsKey)
            unsetenv(reexecMarkerKey)
        case .reexec(let settings, let directory):
            do {
                try FileManager.default.createDirectory(
                    at: directory,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            } catch {
                return
            }
            // The resolved path, not /proc/self/exe: exec names the process
            // after the file, and `exe` would break `pgrep -x toastty-linux`,
            // `journalctl _COMM=toastty-linux` and the report file names.
            guard let executablePath = try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/exe"),
                  executablePath.hasPrefix("/"),
                  executablePath.hasSuffix(" (deleted)") == false else {
                return
            }
            setenv(settingsKey, settings, 1)
            setenv(reexecMarkerKey, "1", 1)
            execv(executablePath, CommandLine.unsafeArgv)
            // exec failed: run on without a report file.
            unsetenv(settingsKey)
            unsetenv(reexecMarkerKey)
        }
    }

    /// Logs where reports go and the newest one, then keeps only the newest
    /// `keptReportCount`. Call once logging is configured.
    public static func logStartup(environment: [String: String] = ProcessInfo.processInfo.environment) {
        guard savesReports else { return }
        let directory = directoryURL(environment: environment)
        let reports = reportsNewestFirst(in: directory)
        let launcher = activeSettings?
            .split(separator: ",")
            .first { $0.hasPrefix("swift-backtrace=") }
            .map { String($0.dropFirst("swift-backtrace=".count)) }
        var metadata = [
            "directory": directory.path,
            "report_count": String(reports.count),
            "launcher": launcher ?? "none",
        ]
        if let newest = reports.first {
            metadata["newest_report"] = newest.url.lastPathComponent
            metadata["newest_report_at"] = ISO8601DateFormatter().string(from: newest.modified)
        }
        ToasttyLog.info("Crash backtraces are saved to a file", category: .bootstrap, metadata: metadata)
        for stale in reports.dropFirst(keptReportCount) {
            try? FileManager.default.removeItem(at: stale.url)
        }
    }

    static func reportsNewestFirst(in directory: URL) -> [(url: URL, modified: Date)] {
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        return urls
            .filter { $0.pathExtension == "log" }
            .map { url in
                let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate ?? .distantPast
                return (url, modified)
            }
            .sorted { $0.modified > $1.modified }
    }
}
