import Darwin
import Foundation

public struct ManagedAgentBasePathResolver {
    struct ProbeOutput {
        let exitCode: Int32
        let stdout: String
        let stderr: String
    }

    public struct ExecutableResolution {
        public let executablePath: String
        public let path: String?

        public init(executablePath: String, path: String?) {
            self.executablePath = executablePath
            self.path = path
        }
    }

    typealias LoginShellPathProvider = @Sendable () -> String?
    typealias ShellCommandRunner = @Sendable (_ shellPath: String, _ arguments: [String], _ environment: [String: String], _ timeout: TimeInterval) -> ProbeOutput?

    private static let startMarker = "__TOASTTY_AGENT_BASE_PATH_START__"
    private static let endMarker = "__TOASTTY_AGENT_BASE_PATH_END__"
    private static let executableStartMarker = "__TOASTTY_AGENT_EXECUTABLE_PATH_START__"
    private static let executableEndMarker = "__TOASTTY_AGENT_EXECUTABLE_PATH_END__"

    let environment: [String: String]
    let fallbackPath: String?
    let timeout: TimeInterval
    let loginShellPathProvider: LoginShellPathProvider
    let shellCommandRunner: ShellCommandRunner

    public init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fallbackPath: String? = ProcessInfo.processInfo.environment["PATH"],
        timeout: TimeInterval = 3
    ) {
        self.init(
            environment: environment,
            fallbackPath: fallbackPath,
            timeout: timeout,
            loginShellPathProvider: Self.loginShellPath,
            shellCommandRunner: Self.runShellCommand
        )
    }

    init(
        environment: [String: String],
        fallbackPath: String?,
        timeout: TimeInterval,
        loginShellPathProvider: @escaping LoginShellPathProvider,
        shellCommandRunner: @escaping ShellCommandRunner
    ) {
        self.environment = environment
        self.fallbackPath = fallbackPath
        self.timeout = timeout
        self.loginShellPathProvider = loginShellPathProvider
        self.shellCommandRunner = shellCommandRunner
    }

    public func resolve() -> String? {
        guard let shellPath = loginShellPathProvider(),
              let arguments = Self.probeArguments(forShellPath: shellPath),
              let output = shellCommandRunner(
                  shellPath,
                  arguments,
                  Self.sanitizedEnvironment(from: environment),
                  timeout
              ),
              let resolvedPath = Self.extractedPath(from: output.stdout) else {
            return fallbackPath
        }

        return resolvedPath
    }

    public func resolveExecutable(commandName: String) -> ExecutableResolution? {
        guard let shellPath = loginShellPathProvider(),
              let arguments = Self.executableProbeArguments(
                  forShellPath: shellPath,
                  commandName: commandName
              ),
              let output = shellCommandRunner(
                  shellPath,
                  arguments,
                  Self.sanitizedEnvironment(from: environment),
                  timeout
              ),
              let executablePath = Self.extractedExecutablePath(from: output.stdout) else {
            return nil
        }

        return ExecutableResolution(
            executablePath: executablePath,
            path: Self.extractedPath(from: output.stdout)
        )
    }

    static func probeArguments(forShellPath shellPath: String) -> [String]? {
        let probeScript: String
        let shellName = normalizedShellName(from: shellPath)

        switch shellName {
        case "fish":
            probeScript = "printf '%s' '\(startMarker)'; string join ':' $PATH; printf '%s' '\(endMarker)'"
            return ["-ilc", probeScript]
        case "bash", "zsh":
            probeScript = "printf '%s' '\(startMarker)'; printf '%s' \"$PATH\"; printf '%s' '\(endMarker)'"
            return ["-ilc", probeScript]
        default:
            probeScript = "printf '%s' '\(startMarker)'; printf '%s' \"$PATH\"; printf '%s' '\(endMarker)'"
            return ["-lc", probeScript]
        }
    }

    static func executableProbeArguments(
        forShellPath shellPath: String,
        commandName: String
    ) -> [String]? {
        let shellName = normalizedShellName(from: shellPath)
        let quotedCommandName = shellSingleQuoted(commandName)
        let probeScript: String

        switch shellName {
        case "fish":
            probeScript = """
            printf '%s' '\(startMarker)'; string join ':' $PATH; printf '%s' '\(endMarker)'; set -l resolved (command -v \(quotedCommandName) 2>/dev/null); if test -n "$resolved"; printf '%s' '\(executableStartMarker)'; printf '%s' "$resolved"; printf '%s' '\(executableEndMarker)'; end
            """
            return ["-ilc", probeScript]
        case "bash", "zsh":
            probeScript = """
            printf '%s' '\(startMarker)'; printf '%s' "$PATH"; printf '%s' '\(endMarker)'; resolved=$(command -v \(quotedCommandName) 2>/dev/null || true); if [ -n "$resolved" ]; then printf '%s' '\(executableStartMarker)'; printf '%s' "$resolved"; printf '%s' '\(executableEndMarker)'; fi
            """
            return ["-ilc", probeScript]
        default:
            probeScript = """
            printf '%s' '\(startMarker)'; printf '%s' "$PATH"; printf '%s' '\(endMarker)'; resolved=$(command -v \(quotedCommandName) 2>/dev/null || true); if [ -n "$resolved" ]; then printf '%s' '\(executableStartMarker)'; printf '%s' "$resolved"; printf '%s' '\(executableEndMarker)'; fi
            """
            return ["-lc", probeScript]
        }
    }

    static func extractedPath(from output: String) -> String? {
        let path = extractedValue(
            from: output,
            startMarker: startMarker,
            endMarker: endMarker
        )
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedPath = path
            .split(separator: ":")
            .map(String.init)
            .filter { $0.isEmpty == false }
            .joined(separator: ":")
        return normalizedPath.isEmpty ? nil : normalizedPath
    }

    static func extractedExecutablePath(from output: String) -> String? {
        let rawExecutablePath = extractedValue(
            from: output,
            startMarker: executableStartMarker,
            endMarker: executableEndMarker
        )
        let firstLine = rawExecutablePath
            .split(whereSeparator: \.isNewline)
            .first
            .map(String.init)?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard let firstLine,
              firstLine.isEmpty == false,
              firstLine.hasPrefix("/") else {
            return nil
        }

        return firstLine
    }

    static func sanitizedEnvironment(from environment: [String: String]) -> [String: String] {
        environment.filter { key, _ in
            key.hasPrefix("TOASTTY_") == false
        }
    }

    static func loginShellPath() -> String? {
        guard let passwdEntry = getpwuid(getuid()),
              let shellPointer = passwdEntry.pointee.pw_shell else {
            return nil
        }

        let shellPath = String(cString: shellPointer)
        return shellPath.isEmpty ? nil : shellPath
    }

    private static func normalizedShellName(from shellPath: String) -> String {
        let shellName = URL(fileURLWithPath: shellPath).lastPathComponent
        return shellName.hasPrefix("-")
            ? String(shellName.dropFirst()).lowercased()
            : shellName.lowercased()
    }

    private static func extractedValue(
        from output: String,
        startMarker: String,
        endMarker: String
    ) -> String {
        guard let startRange = output.range(of: startMarker),
              let endRange = output.range(
                  of: endMarker,
                  range: startRange.upperBound..<output.endIndex
              ) else {
            return ""
        }

        return String(output[startRange.upperBound..<endRange.lowerBound])
    }

    private static func shellSingleQuoted(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "'\"'\"'"))'"
    }

    #if os(Linux)
    /// Runs the shell in a session of its own, with no terminal.
    ///
    /// A Toastty started from a terminal would otherwise share it with this
    /// interactive shell, which is not the terminal's foreground job. Linux
    /// then stops the shell as soon as it sets up job control, and a stopped
    /// process outlives SIGINT and SIGTERM: the probe took its whole time
    /// limit, found no path, and left the stopped shell behind.
    static func runShellCommand(
        shellPath: String,
        arguments: [String],
        environment: [String: String],
        timeout: TimeInterval
    ) -> ProbeOutput? {
        var stdoutPipe: [Int32] = [-1, -1]
        var stderrPipe: [Int32] = [-1, -1]
        defer { for descriptor in stdoutPipe + stderrPipe where descriptor >= 0 { close(descriptor) } }
        guard pipe(&stdoutPipe) == 0, pipe(&stderrPipe) == 0 else { return nil }
        // Keeps the pipes out of other processes Toastty starts meanwhile.
        for descriptor in stdoutPipe + stderrPipe { _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC) }

        var actions = posix_spawn_file_actions_t()
        var attributes = posix_spawnattr_t()
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attributes)
        defer {
            posix_spawn_file_actions_destroy(&actions)
            posix_spawnattr_destroy(&attributes)
        }
        posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, stdoutPipe[1], STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&actions, stderrPipe[1], STDERR_FILENO)
        posix_spawn_file_actions_addclosefrom_np(&actions, 3)
        // Glibc's POSIX_SPAWN_SETSID, which Swift does not import.
        let newSession: Int32 = 0x80
        posix_spawnattr_setflags(&attributes, Int16(newSession | Int32(POSIX_SPAWN_SETSIGDEF) | Int32(POSIX_SPAWN_SETSIGMASK)))
        var defaultSignals = sigset_t()
        sigfillset(&defaultSignals)
        posix_spawnattr_setsigdefault(&attributes, &defaultSignals)
        var noSignals = sigset_t()
        sigemptyset(&noSignals)
        posix_spawnattr_setsigmask(&attributes, &noSignals)

        var argv: [UnsafeMutablePointer<CChar>?] = ([shellPath] + arguments).map { strdup($0) } + [nil]
        var envp: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { (argv + envp).forEach { free($0) } }
        var processID = pid_t()
        guard posix_spawn(&processID, shellPath, &actions, &attributes, &argv, &envp) == 0 else { return nil }
        close(stdoutPipe[1]); stdoutPipe[1] = -1
        close(stderrPipe[1]); stderrPipe[1] = -1

        var stdout = Data()
        var stderr = Data()
        var openDescriptors: Set<Int32> = [stdoutPipe[0], stderrPipe[0]]
        for descriptor in openDescriptors {
            _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
        }
        // Reads what is there now, so output never fills a pipe and blocks
        // the shell.
        func readAvailable() {
            var buffer = [UInt8](repeating: 0, count: 16 * 1024)
            for descriptor in openDescriptors {
                while true {
                    let count = read(descriptor, &buffer, buffer.count)
                    if count > 0 {
                        if descriptor == stdoutPipe[0] { stdout.append(contentsOf: buffer[..<count]) } else { stderr.append(contentsOf: buffer[..<count]) }
                    } else if count < 0, errno == EINTR {
                        continue
                    } else {
                        if count == 0 { openDescriptors.remove(descriptor) }
                        break
                    }
                }
            }
        }

        let deadline = DispatchTime.now() + timeout
        var status: Int32 = 0
        while true {
            let result = waitpid(processID, &status, WNOHANG)
            if result == processID { break }
            if result < 0, errno != EINTR { return nil }
            guard DispatchTime.now() < deadline else {
                // SIGKILL also ends a stopped shell, and the group is what
                // the shell started.
                kill(-processID, SIGKILL)
                while waitpid(processID, &status, 0) < 0, errno == EINTR {}
                return nil
            }
            var descriptors = openDescriptors.map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
            // A short wait: the shell's exit does not wake `poll` while
            // something it started in the background holds the pipes open.
            poll(&descriptors, nfds_t(descriptors.count), descriptors.isEmpty ? 2 : 20)
            readAvailable()
        }
        // The shell's own output is in the pipes by now. What it left
        // running may keep them open, so do not wait for their end.
        readAvailable()
        return ProbeOutput(
            exitCode: status & 0x7F == 0 ? (status >> 8) & 0xFF : 128 + (status & 0x7F),
            stdout: String(decoding: stdout, as: UTF8.self),
            stderr: String(decoding: stderr, as: UTF8.self)
        )
    }
    #else
    private static func runShellCommand(
        shellPath: String,
        arguments: [String],
        environment: [String: String],
        timeout: TimeInterval
    ) -> ProbeOutput? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shellPath)
        process.arguments = arguments
        process.environment = environment

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        defer {
            stdoutPipe.closeSubprocessHandles()
            stderrPipe.closeSubprocessHandles()
        }
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let exitGroup = DispatchGroup()
        exitGroup.enter()
        process.terminationHandler = { _ in
            exitGroup.leave()
        }

        do {
            try process.run()
        } catch {
            return nil
        }

        if exitGroup.wait(timeout: .now() + timeout) == .timedOut {
            process.interrupt()
            process.terminate()
            _ = exitGroup.wait(timeout: .now() + 1)
            return nil
        }

        let stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        return ProbeOutput(
            exitCode: process.terminationStatus,
            stdout: String(data: stdoutData, encoding: .utf8) ?? "",
            stderr: String(data: stderrData, encoding: .utf8) ?? ""
        )
    }
    #endif
}
