import CoreState
import Foundation

/// The first step of every Codex fork that Toastty starts.
///
/// Since Codex 0.178.0, `codex fork <id> -C <folder>` stops with "Cannot
/// verify saved permissions when forking into another directory" when the
/// conversation was saved in another folder (openai/codex#68847). A task's
/// fork into its new worktree always is. Codex accepts the fork when the
/// conversation's own folder is the destination, so Toastty first makes a
/// copy of the conversation in that folder with `codex exec … fork`, which
/// runs no model turn, and then forks the copy as before. The forked session
/// gets its permissions for the destination from the launch's settings, as
/// a fork in the same folder does.
///
/// The copy is a session of `codex exec`, which Codex leaves out of its
/// `resume` picker. The fork of it is an interactive session, which the
/// picker lists.
enum CodexConversationCopy {
    static let timeout: TimeInterval = 60

    /// Options of the launch that choose Codex's configuration. The copy
    /// reads the conversation with the same configuration as the fork.
    private static let configurationValueOptions: Set<String> = ["-c", "--config", "-p", "--profile", "--enable", "--disable"]
    private static let configurationSwitches: Set<String> = ["--strict-config"]

    /// The command that copies `conversationID` into `directory`.
    /// `launchArgv` is the fork's command, whose first argument is the
    /// Codex executable (`validateConversationOptions` allows no wrapper).
    static func command(
        launchArgv: [String],
        conversationID: String,
        directory: String,
        environment: [String: String]
    ) -> TaskCommand {
        var options: [String] = []
        var index = 1
        while index < launchArgv.count, launchArgv[index] != "--" {
            let argument = launchArgv[index]
            let name = String(argument.prefix(while: { $0 != "=" }))
            if configurationValueOptions.contains(argument), index + 1 < launchArgv.count {
                options += [argument, launchArgv[index + 1]]
                index += 2
                continue
            }
            if configurationSwitches.contains(argument)
                || (argument.contains("=") && configurationValueOptions.contains(name)) {
                options.append(argument)
            }
            index += 1
        }
        var environment = environment
        // The copy is not the launch's session, and reports nothing as it.
        environment.removeValue(forKey: ToasttyLaunchContextEnvironment.sessionIDKey)
        environment.removeValue(forKey: ToasttyLaunchContextEnvironment.panelIDKey)
        // Toastty's launcher for agent commands can come first on PATH.
        environment[ToasttyLaunchContextEnvironment.managedAgentShimBypassKey] = "1"
        return TaskCommand(
            executablePath: "/usr/bin/env",
            arguments: [launchArgv.first ?? "codex", "exec"] + options + [
                // A worktree that Codex does not trust yet is the usual
                // destination. The fork asks about trust, as before.
                "--skip-git-repo-check",
                "--json",
                "-C", directory,
                "fork", conversationID,
            ],
            directory: directory,
            environment: environment,
            timeout: timeout
        )
    }

    /// The copy's conversation ID, or Codex's reason why there is none.
    static func copiedConversationID(from result: TaskCommandResult) -> Result<String, AgentLaunchError> {
        if case .exited(0) = result.termination {
            for line in result.stdoutText.split(whereSeparator: \.isNewline) {
                guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      object["type"] as? String == "thread.started",
                      let threadID = object["thread_id"] as? String,
                      UUID(uuidString: threadID) != nil else {
                    continue
                }
                return .success(threadID)
            }
        }
        let reason: String = switch result.termination {
        case .timedOut:
            "it did not finish within \(Int(timeout)) seconds"
        case .cancelled:
            "the launch was cancelled"
        case .launchFailed(let message):
            message
        case .exited, .signaled:
            lastLine(of: result.stderrText) ?? "it named no new conversation"
        }
        return .failure(.codexConversationCopyFailed(message: reason))
    }

    /// Codex's own message: its last line, which is the error.
    private static func lastLine(of text: String) -> String? {
        let line = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .last { $0.isEmpty == false }
        return line.map { String($0.prefix(400)) }
    }
}
