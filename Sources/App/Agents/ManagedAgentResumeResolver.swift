import RemoteProtocol
import CoreState
import Foundation

enum ManagedAgentResumeResolution: Equatable {
    case none
    case clearRecord(reason: ManagedAgentResumeResolver.ClearReason)
    /// The session's directory is gone. The record stays, so a later restore
    /// resumes if the directory comes back; this launch shows `notice` instead.
    case skipResume(notice: String)
    case launch(TerminalSurfaceLaunchConfiguration)
}

enum ManagedAgentResumeResolver {
    enum ClearReason: String, Equatable {
        case missingSessionFile = "missing_session_file"
    }

    static func resolve(
        panelID: UUID,
        terminalState: TerminalPanelState,
        launchReason: TerminalLaunchReason,
        baseEnvironmentVariables: [String: String] = [:],
        agentCatalog: AgentCatalog = .empty,
        fileManager: FileManager = .default
    ) -> ManagedAgentResumeResolution {
        guard launchReason == .restore,
              let record = terminalState.resumeRecord else {
            return .none
        }

        guard let argv = resumeArgv(for: record, agentCatalog: agentCatalog) else {
            return .none
        }

        guard fileManager.fileExists(atPath: record.sessionFilePath) else {
            return .clearRecord(reason: .missingSessionFile)
        }

        guard let cwd = normalizedExistingDirectory(record.cwd, fileManager: fileManager) else {
            return .skipResume(notice: missingWorkingDirectoryNotice(record: record, resumeArgv: argv))
        }

        return .launch(
            TerminalSurfaceLaunchConfiguration(
                environmentVariables: baseEnvironmentVariables.merging([
                    "TOASTTY_PANEL_ID": panelID.uuidString,
                    "TOASTTY_LAUNCH_REASON": launchReason.rawValue,
                    "TOASTTY_MANAGED_AGENT_RESUME_PROVIDER": record.agent.rawValue,
                    "TOASTTY_MANAGED_AGENT_NATIVE_SESSION_ID": record.nativeSessionID,
                ], uniquingKeysWith: { _, new in new }),
                initialInput: record.agent == .antigravity ? nil : ShellCommandRenderer.render(argv: argv),
                workingDirectoryOverride: cwd
            )
        )
    }

    /// Extracts the native session ID a launch argv resumes, if the argv is a
    /// resume-shaped command (the inverse of `resumeArgv`). Lets observation
    /// treat the launch's own session ID as the only acceptable capture.
    static func expectedNativeSessionID(agent: AgentKind, argv: [String]) -> String? {
        let resumeToken: String
        switch agent {
        case .codex:
            resumeToken = "resume"
        case .claude:
            // A fork reads the source transcript but creates a different
            // native conversation. Never bind the child to the source ID.
            guard !argv.contains("--fork-session") else { return nil }
            resumeToken = "--resume"
        case .antigravity:
            let arguments = AntigravityLaunchInstrumentation.launchArguments(argv)
            return arguments?.conversationID
        case .grok:
            // Grok forks create a new conversation even when --resume names
            // the source. Only UUID resume arguments identify this launch.
            let providerArguments = providerArguments(agent: agent, argv: argv)
            guard !providerArguments.contains("--fork-session") else { return nil }
            for (index, argument) in providerArguments.enumerated() {
                let value: String
                if argument == "--resume" || argument == "-r" {
                    guard index + 1 < providerArguments.count else { return nil }
                    value = providerArguments[index + 1]
                } else if argument.hasPrefix("--resume=") || argument.hasPrefix("-r=") {
                    value = String(argument.drop(while: { $0 != "=" }).dropFirst())
                } else {
                    continue
                }
                return UUID(uuidString: value)?.uuidString.lowercased()
            }
            return nil
        default:
            return nil
        }

        guard let tokenIndex = argv.firstIndex(of: resumeToken),
              argv.indices.contains(tokenIndex + 1) else {
            return nil
        }
        let value = argv[tokenIndex + 1].trimmingCharacters(in: .whitespacesAndNewlines)
        guard UUID(uuidString: value) != nil else { return nil }
        return value
    }

    /// Whether a launch argv goes on with the conversation of `record`.
    /// `record` is `nil` when the caller knows no saved conversation: the
    /// answer is then whether the argv resumes a named conversation at all.
    ///
    /// Most agents name the conversation by its native session ID, as
    /// `expectedNativeSessionID` reads it. Pi's resume names the session
    /// file (`--session <path>`, as `resumeArguments` writes it), so a Pi
    /// argv goes on with the record when it opens the record's file.
    static func continuesConversation(
        agent: AgentKind,
        argv: [String],
        of record: ManagedAgentResumeRecord?
    ) -> Bool {
        if agent == .pi {
            guard let sessionFile = piResumedSessionFile(argv: argv) else { return false }
            guard let record else { return true }
            return record.agent == .pi && sessionFile == standardizedPath(record.sessionFilePath)
        }
        guard let expected = expectedNativeSessionID(agent: agent, argv: argv) else { return false }
        guard let record else { return true }
        return record.agent == agent && record.nativeSessionID == expected
    }

    /// The absolute session file that a Pi argv opens, in the form that
    /// `resumeArguments` writes: the last `--session <path>`, as Pi itself
    /// takes the last one. `nil` for an argv that names no file, that
    /// forks a session into a new one, or that keeps no session.
    private static func piResumedSessionFile(argv: [String]) -> String? {
        let providerArguments = providerArguments(agent: .pi, argv: argv)
        guard !providerArguments.contains("--fork"), !providerArguments.contains("--no-session") else {
            return nil
        }
        var session: String?
        for (index, argument) in providerArguments.enumerated()
            where argument == "--session" && index + 1 < providerArguments.count {
            session = providerArguments[index + 1]
        }
        // An ID or a relative path depends on where Pi looks it up.
        guard let session, session.hasPrefix("/") else { return nil }
        return standardizedPath(session)
    }

    /// The agent's own arguments in a launch argv: those after its
    /// executable, up to a `--`.
    private static func providerArguments(agent: AgentKind, argv: [String]) -> [String] {
        Array(argv.dropFirst(
            ManagedAgentCommandResolver.launchInsertionIndex(for: agent, argv: argv) + 1
        ).prefix(while: { $0 != "--" }))
    }

    private static func standardizedPath(_ path: String) -> String {
        ((path as NSString).expandingTildeInPath as NSString).standardizingPath
    }

    /// The arguments that make the agent go on with the record's
    /// conversation. `nil` for an agent that Toastty cannot resume.
    static func resumeArguments(for record: ManagedAgentResumeRecord) -> [String]? {
        switch record.agent {
        case .codex:
            ["resume", record.nativeSessionID]
        case .claude, .grok:
            ["--resume", record.nativeSessionID]
        case .antigravity:
            UUID(uuidString: record.nativeSessionID).map { ["--conversation", $0.uuidString.lowercased()] }
        case .opencode, .mimocode:
            ["--session", record.nativeSessionID]
        case .pi:
            ["--session", record.sessionFilePath]
        default:
            nil
        }
    }

    /// A launch argv of the record's agent, changed so that it goes on with
    /// the record's conversation: the resume arguments follow the agent's
    /// executable, as in `resumeArgv`. `nil` for an agent that Toastty
    /// cannot resume, or an argv without the agent's executable.
    static func argv(_ argv: [String], resuming record: ManagedAgentResumeRecord) -> [String]? {
        guard let resumeArguments = resumeArguments(for: record) else { return nil }
        let insertionIndex = ManagedAgentCommandResolver.launchInsertionIndex(for: record.agent, argv: argv)
        guard argv.indices.contains(insertionIndex) else { return nil }
        return Array(argv.prefix(insertionIndex + 1))
            + resumeArguments
            + Array(argv.dropFirst(insertionIndex + 1))
    }

    static func resumeArgv(
        for record: ManagedAgentResumeRecord,
        agentCatalog: AgentCatalog
    ) -> [String]? {
        guard let resumeArguments = resumeArguments(for: record) else { return nil }

        guard let profile = agentCatalog.profile(id: record.agent.rawValue),
              profile.argv.isEmpty == false else {
            return [defaultResumeExecutableName(for: record.agent)] + resumeArguments
        }

        return argv(profile.argv, resuming: record)
            ?? [defaultResumeExecutableName(for: record.agent)] + resumeArguments
    }
}

extension ManagedAgentResumeResolver {
    /// The Claude transcript that actually holds `nativeSessionID`. Claude
    /// reports `transcript_path` under the project folder for its current
    /// directory, but a session resumed from a different directory keeps
    /// writing to the folder it started in. When the reported file is
    /// missing, look for the session in the sibling project folders.
    static func existingClaudeTranscriptPath(
        reported path: String,
        nativeSessionID: String,
        fileManager: FileManager = .default
    ) -> String {
        guard fileManager.fileExists(atPath: path) == false else { return path }
        let fileName = "\(nativeSessionID).jsonl"
        let projectsDirectory = URL(filePath: path).deletingLastPathComponent().deletingLastPathComponent()
        guard URL(filePath: path).lastPathComponent == fileName,
              let projects = try? fileManager.contentsOfDirectory(
                  at: projectsDirectory,
                  includingPropertiesForKeys: [.contentModificationDateKey]
              ) else {
            return path
        }
        let matches = projects
            .map { $0.appendingPathComponent(fileName, isDirectory: false) }
            .filter { fileManager.fileExists(atPath: $0.path) }
        let newest = matches.max { lhs, rhs in
            let lhsDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            let rhsDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            return (lhsDate ?? .distantPast) < (rhsDate ?? .distantPast)
        }
        return newest?.path ?? path
    }
}

private extension ManagedAgentResumeResolver {
    static func missingWorkingDirectoryNotice(record: ManagedAgentResumeRecord, resumeArgv: [String]) -> String {
        let path = record.cwd.trimmingCharacters(in: .whitespacesAndNewlines)
        if record.agent == .antigravity {
            return "Toastty: \(path) no longer exists. Restore that directory, then use Restart Agent in the task."
        }
        return """
        Toastty: \(path) no longer exists.
        \(record.agent.displayName) session \(record.nativeSessionID) was not resumed. \
        To resume it: \(ShellCommandRenderer.render(argv: resumeArgv))
        """
    }

    static func defaultResumeExecutableName(for agent: AgentKind) -> String {
        if agent == .antigravity {
            return "agy"
        }
        if agent == .mimocode {
            return "mimo"
        }
        return agent.rawValue
    }

    static func normalizedExistingDirectory(_ path: String, fileManager: FileManager) -> String? {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty == false else { return nil }
        let expanded = (trimmed as NSString).expandingTildeInPath
        let normalized = (expanded as NSString).standardizingPath
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: normalized, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            return nil
        }
        return normalized
    }
}
