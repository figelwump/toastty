import CoreState
import Foundation
import Testing
@testable import ToasttyApp

struct CodexConversationCopyTests {
    /// The copy reads the conversation with the fork's Codex configuration,
    /// and takes none of the options that only a turn or the terminal
    /// program uses. A prompt after `--` is never an option.
    @Test
    func copyCarriesOnlyTheConfigurationOptionsOfTheFork() {
        let command = CodexConversationCopy.command(
            launchArgv: [
                "/opt/bin/codex", "fork", "source-id", "-C", "/worktree", "--add-dir", "/queue",
                "-p", "work", "--config=a=1", "-c", "b=2", "--enable", "x", "--disable=y", "--strict-config",
                "--model", "m", "--search", "--no-alt-screen", "-s", "workspace-write",
                "--", "a prompt with -c z",
            ],
            conversationID: "source-id",
            directory: "/worktree",
            environment: ["PATH": "/bin", "TOASTTY_SESSION_ID": "s", "TOASTTY_PANEL_ID": "p", "CODEX_HOME": "/h"]
        )
        #expect(command.executablePath == "/usr/bin/env")
        #expect(command.arguments == [
            "/opt/bin/codex", "exec",
            "-p", "work", "--config=a=1", "-c", "b=2", "--enable", "x", "--disable=y", "--strict-config",
            "--skip-git-repo-check", "--json", "-C", "/worktree", "fork", "source-id",
        ])
        #expect(command.directory == "/worktree")
        #expect(command.environment == [
            "PATH": "/bin", "CODEX_HOME": "/h", ToasttyLaunchContextEnvironment.managedAgentShimBypassKey: "1",
        ])
    }

    @Test
    func copyResultIsTheNewThreadOrCodexReason() {
        func result(_ termination: TaskCommandResult.Termination, stdout: String = "", stderr: String = "") -> Result<String, AgentLaunchError> {
            CodexConversationCopy.copiedConversationID(from: TaskCommandResult(
                termination: termination, stdout: Data(stdout.utf8), stderr: Data(stderr.utf8)
            ))
        }
        let id = "01a28b5b-7de5-7f82-9162-4a236b4fd93b"
        #expect(result(.exited(0), stdout: "not json\n{\"type\":\"thread.started\",\"thread_id\":\"\(id)\"}\n") == .success(id))
        #expect(result(.exited(0), stdout: "{\"type\":\"thread.started\",\"thread_id\":\"not-a-uuid\"}\n")
            == .failure(.codexConversationCopyFailed(message: "it named no new conversation")))
        // A thread line from a run that failed is not a copy.
        #expect(result(.exited(1), stdout: "{\"type\":\"thread.started\",\"thread_id\":\"\(id)\"}\n", stderr: "Warning: x\nError: no such thread\n\n")
            == .failure(.codexConversationCopyFailed(message: "Error: no such thread")))
        #expect(result(.timedOut) == .failure(.codexConversationCopyFailed(message: "it did not finish within 60 seconds")))
        #expect(result(.launchFailed("env: codex: No such file or directory"))
            == .failure(.codexConversationCopyFailed(message: "env: codex: No such file or directory")))
    }
}
