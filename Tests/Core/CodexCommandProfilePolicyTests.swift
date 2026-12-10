import CoreState
import Testing

struct CodexCommandProfilePolicyTests {
    @Test
    func allowsAllProfileSubcommandsFromCodexErrorTextAndInteractiveLaunches() {
        let allowedInvocations: [[String]] = [
            ["codex"],
            ["cdx"],
            ["/opt/homebrew/bin/codex"],
            ["codex", "--search"],
            ["codex", "--yolo"],
            ["codex", "-m", "gpt-5.4"],
            ["codex", "-C", "login"],
            ["codex", "-m", "gpt-5.4", "-c", "model_reasoning_effort=\"high\"", "Use the toastty-task-start skill."],
            ["codex", "-i", "a.png", "b.png", "Describe"],
            ["codex", "Fix the failing tests"],
            ["codex", "--", "login"],
            ["codex", "--", "--version"],
            ["codex", "exec", "prompt"],
            ["codex", "e", "prompt"],
            ["codex", "exec", "--", "--help"],
            ["codex", "review"],
            ["codex", "resume", "thread-id"],
            ["codex", "queue", "thread-id"],
            ["codex", "archive", "thread-id"],
            ["codex", "delete", "thread-id"],
            ["codex", "unarchive", "thread-id"],
            ["codex", "fork", "thread-id"],
            ["codex", "mcp", "list"],
            ["codex", "mcp", "login", "server-name"],
            ["codex", "migrate-nfs-db"],
            ["codex", "sandbox", "ls", "-h"],
            ["codex", "sandbox", "--log-denials", "ls", "--help"],
            ["codex", "sandbox", "--", "ls", "--help"],
            ["codex", "debug", "prompt-input"],
            ["codex", "debug", "-c", "foo=bar", "prompt-input"],
            ["codex", "debug", "--enable", "feature", "prompt-input"],
            ["run-sandboxed.sh", "codex", "resume", "--last"],
            ["agent-safehouse", "--cwd", "/tmp/codex", "codex", "fork", "abc"],
        ]

        for argv in allowedInvocations {
            #expect(
                CodexCommandProfilePolicy.supportsProfile(argv: argv),
                "Expected --profile support for \(argv)"
            )
        }
    }

    @Test
    func rejectsNonProfileSubcommandsAndHelpOrVersionFlags() {
        let disallowedInvocations: [[String]] = [
            ["codex", "login"],
            ["codex", "login", "status"],
            ["codex", "login", "--device-auth"],
            ["cdx", "login", "status"],
            ["codex", "logout"],
            ["codex", "--version"],
            ["codex", "-V"],
            ["codex", "--help"],
            ["codex", "-h"],
            ["codex", "help"],
            ["codex", "help", "exec"],
            ["codex", "-m", "gpt-5", "login", "status"],
            ["codex", "--model=gpt-5", "login", "status"],
            ["codex", "-C", "/tmp/repo", "login", "status"],
            ["codex", "-C", "/tmp/codex", "login", "status"],
            ["codex", "-c", "foo=bar", "login"],
            ["codex", "--no-alt-screen", "login"],
            ["codex", "-m", "gpt-5", "--version"],
            ["codex", "-m", "gpt-5", "--help"],
            ["codex", "Fix the bug", "--version"],
            ["codex", "Fix the bug", "--help"],
            ["codex", "exec", "--help"],
            ["codex", "exec", "--version"],
            ["codex", "resume", "--help"],
            ["codex", "mcp", "--help"],
            ["codex", "mcp", "help"],
            ["codex", "sandbox", "--help"],
            ["codex", "sandbox", "-h"],
            ["codex", "sandbox", "help"],
            ["codex", "debug"],
            ["codex", "debug", "--help"],
            ["codex", "debug", "models"],
            ["codex", "debug", "app-server"],
            ["codex", "debug", "help"],
            ["codex", "debug", "prompt-input", "--help"],
            ["codex", "doctor"],
            ["codex", "plugin", "list"],
            ["codex", "completion", "zsh"],
            ["codex", "features", "list"],
            ["codex", "app-server"],
            ["codex", "remote-control"],
            ["codex", "update"],
            ["codex", "app"],
            ["codex", "migrate-rollouts"],
            ["codex", "exec-server"],
            ["codex", "agents"],
            ["codex", "future-utility-subcommand"],
            ["run-sandboxed.sh", "codex", "login", "status"],
            ["agent-safehouse", "--cwd", "/tmp/codex", "codex", "login", "status"],
        ]

        for argv in disallowedInvocations {
            #expect(
                CodexCommandProfilePolicy.supportsProfile(argv: argv) == false,
                "Expected --profile to be skipped for \(argv)"
            )
        }
    }
}
