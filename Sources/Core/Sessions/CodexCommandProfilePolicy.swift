import Foundation

/// Decides whether a Codex CLI invocation accepts Toastty's managed `--profile`
/// option.
///
/// Codex restricts `--profile` to runtime commands, `codex mcp`, and
/// `codex migrate-nfs-db`. Codex's own error text enumerates the supported
/// invocations:
/// `codex`, `codex exec`, `codex review`, `codex resume`, `codex queue`,
/// `codex archive`, `codex delete`, `codex unarchive`, `codex fork`,
/// `codex mcp`, `codex migrate-nfs-db`, `codex sandbox`, and
/// `codex debug prompt-input`.
///
/// Every other subcommand (such as `login`, `logout`, `doctor`, `plugin`,
/// `completion`, `features`, `help`, `debug models`, or future utility
/// subcommands) as well as help/version flags (`--help`, `-h`, `--version`,
/// `-V`) must be passed through without `--profile`.
public enum CodexCommandProfilePolicy {
    /// Top-level Codex subcommands that accept `--profile`, taken directly from
    /// Codex CLI's own error text (plus `exec`'s documented `e` alias).
    public static let allowedSubcommands: Set<String> = [
        "exec",
        "e",
        "review",
        "resume",
        "queue",
        "archive",
        "delete",
        "unarchive",
        "fork",
        "mcp",
        "migrate-nfs-db",
        "sandbox",
    ]

    /// Nested subcommands under `codex debug` that accept `--profile`.
    public static let allowedDebugSubcommands: Set<String> = [
        "prompt-input",
    ]

    /// Top-level Codex options that consume the following argv token as a value.
    private static let topLevelValueOptions: Set<String> = [
        "-c", "--config",
        "--enable",
        "--disable",
        "--remote",
        "--remote-auth-token-env",
        "--env",
        "-i", "--image",
        "-m", "--model",
        "--local-provider",
        "-p", "--profile",
        "-s", "--sandbox",
        "-C", "--cd",
        "--add-dir",
        "-a", "--ask-for-approval",
    ]

    /// Options accepted by `codex debug` before its nested subcommand that
    /// consume the following argv token as a value.
    private static let debugValueOptions: Set<String> = [
        "-c", "--config",
        "--enable",
        "--disable",
    ]

    /// Options accepted by `codex sandbox` before its inner command that
    /// consume the following argv token as a value.
    private static let sandboxValueOptions: Set<String> = [
        "-c", "--config",
        "--sandbox-state-json",
        "--enable",
        "--sandbox-state-readable-root",
        "--disable",
        "-P", "--permission-profile",
        "-p", "--profile",
        "-C", "--cd",
        "--allow-unix-socket",
    ]

    private static let helpOrVersionFlags: Set<String> = [
        "-h", "--help",
        "-V", "--version",
    ]

    /// Returns whether `argv` (starting after the `codex`/`cdx` executable)
    /// accepts `--profile`. If no `codex`/`cdx` executable token is present in
    /// `argv`, returns `true` so callers fall through to their existing
    /// wrapper/opaque-argv handling.
    public static func supportsProfile(argv: [String]) -> Bool {
        guard let executableIndex = codexExecutableIndex(in: argv) else {
            return true
        }
        return supportsProfile(argv: argv, executableIndex: executableIndex)
    }

    /// Returns whether the Codex invocation starting at `executableIndex` in
    /// `argv` accepts `--profile`.
    public static func supportsProfile(argv: [String], executableIndex: Int) -> Bool {
        guard argv.indices.contains(executableIndex) else {
            return false
        }

        let arguments = argv[(executableIndex + 1)...]
        var index = arguments.startIndex

        while index < arguments.endIndex {
            let argument = arguments[index]

            // `--` terminates option and subcommand parsing; anything after it
            // is an interactive prompt for `codex [OPTIONS] [PROMPT]`.
            if argument == "--" {
                return true
            }

            if helpOrVersionFlags.contains(argument) {
                return false
            }

            if topLevelValueOptions.contains(argument) {
                let nextIndex = arguments.index(after: index)
                if nextIndex < arguments.endIndex {
                    if helpOrVersionFlags.contains(arguments[nextIndex]) {
                        return false
                    }
                    index = arguments.index(after: nextIndex)
                } else {
                    index = nextIndex
                }
                continue
            }

            if argument.hasPrefix("-") {
                index = arguments.index(after: index)
                continue
            }

            // First positional token before `--`.
            let trailing = arguments[arguments.index(after: index)...]
            if allowedSubcommands.contains(argument) {
                if argument == "sandbox" {
                    return sandboxInvocationSupportsProfile(trailing)
                }
                if argument == "mcp", firstPositionalToken(in: trailing, valueOptions: debugValueOptions) == "help" {
                    return false
                }
                return containsHelpOrVersionFlagBeforeTerminator(in: trailing) == false
            }

            if argument == "debug" {
                return debugInvocationSupportsProfile(trailing)
            }

            // A bare lowercase CLI token not in the allowlist is a subcommand
            // that does not accept `--profile` (e.g. `login`, `logout`,
            // `doctor`, `plugin`, `completion`, `help`, or a future command).
            // Anything else (for example, a multi-word interactive prompt like
            // "Fix the tests") cannot be a subcommand and goes to interactive
            // `codex [OPTIONS] [PROMPT]`.
            if isSubcommandShapedToken(argument) {
                return false
            }

            return containsHelpOrVersionFlagBeforeTerminator(in: trailing) == false
        }

        // No subcommand and no help/version flag -> interactive `codex`.
        return true
    }

    private static func debugInvocationSupportsProfile(_ arguments: ArraySlice<String>) -> Bool {
        var index = arguments.startIndex
        while index < arguments.endIndex {
            let argument = arguments[index]
            if argument == "--" {
                return false
            }
            if helpOrVersionFlags.contains(argument) {
                return false
            }
            if debugValueOptions.contains(argument) {
                let nextIndex = arguments.index(after: index)
                if nextIndex < arguments.endIndex {
                    if helpOrVersionFlags.contains(arguments[nextIndex]) {
                        return false
                    }
                    index = arguments.index(after: nextIndex)
                } else {
                    index = nextIndex
                }
                continue
            }
            if argument.hasPrefix("-") {
                index = arguments.index(after: index)
                continue
            }

            guard allowedDebugSubcommands.contains(argument) else {
                return false
            }
            let trailing = arguments[arguments.index(after: index)...]
            return containsHelpOrVersionFlagBeforeTerminator(in: trailing) == false
        }
        return false
    }

    private static func sandboxInvocationSupportsProfile(_ arguments: ArraySlice<String>) -> Bool {
        var index = arguments.startIndex
        while index < arguments.endIndex {
            let argument = arguments[index]
            if argument == "--" {
                return true
            }
            if helpOrVersionFlags.contains(argument) {
                return false
            }
            if sandboxValueOptions.contains(argument) {
                let nextIndex = arguments.index(after: index)
                if nextIndex < arguments.endIndex {
                    if helpOrVersionFlags.contains(arguments[nextIndex]) {
                        return false
                    }
                    index = arguments.index(after: nextIndex)
                } else {
                    index = nextIndex
                }
                continue
            }
            if argument.hasPrefix("-") {
                index = arguments.index(after: index)
                continue
            }

            // First positional token is either `codex sandbox help` or the
            // inner command to run inside the sandbox (whose own flags such as
            // `-h` belong to that command, not Codex).
            return argument != "help"
        }
        return true
    }

    private static func firstPositionalToken(
        in arguments: ArraySlice<String>,
        valueOptions: Set<String>
    ) -> String? {
        var index = arguments.startIndex
        while index < arguments.endIndex {
            let argument = arguments[index]
            if argument == "--" {
                return nil
            }
            if valueOptions.contains(argument) {
                let nextIndex = arguments.index(after: index)
                index = nextIndex < arguments.endIndex ? arguments.index(after: nextIndex) : nextIndex
                continue
            }
            if argument.hasPrefix("-") {
                index = arguments.index(after: index)
                continue
            }
            return argument
        }
        return nil
    }

    private static func containsHelpOrVersionFlagBeforeTerminator(
        in arguments: ArraySlice<String>
    ) -> Bool {
        for argument in arguments {
            if argument == "--" {
                return false
            }
            if helpOrVersionFlags.contains(argument) {
                return true
            }
        }
        return false
    }

    /// Returns whether `token` has the shape of a CLI subcommand name
    /// (lowercase ASCII identifier with optional digits, hyphens, or
    /// underscores) and could therefore be interpreted as a Codex subcommand
    /// unless preceded by `--`.
    public static func isSubcommandShapedToken(_ token: String) -> Bool {
        guard let first = token.unicodeScalars.first,
              first >= "a" && first <= "z" else {
            return false
        }
        return token.unicodeScalars.allSatisfy { scalar in
            (scalar >= "a" && scalar <= "z")
                || (scalar >= "0" && scalar <= "9")
                || scalar == "-"
                || scalar == "_"
        }
    }

    private static func codexExecutableIndex(in argv: [String]) -> Int? {
        guard argv.isEmpty == false else { return nil }
        if isCodexExecutableBasename(argv[0]) {
            return 0
        }
        var skipNextArgument = false
        for index in argv.indices.dropFirst() {
            let trimmed = argv[index].trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.isEmpty == false else { continue }
            if skipNextArgument {
                skipNextArgument = false
                continue
            }
            if trimmed == "--" {
                return nil
            }
            if trimmed.hasPrefix("--") {
                if trimmed.contains("=") == false {
                    skipNextArgument = true
                }
                continue
            }
            if trimmed.hasPrefix("-") {
                continue
            }
            return isCodexExecutableBasename(trimmed) ? index : nil
        }
        return nil
    }

    private static func isCodexExecutableBasename(_ token: String) -> Bool {
        let basename = URL(fileURLWithPath: token).lastPathComponent.lowercased()
        return basename == "codex" || basename == "cdx"
    }
}
