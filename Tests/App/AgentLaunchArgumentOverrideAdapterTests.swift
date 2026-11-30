import CoreState
import Foundation
import RemoteProtocol
import Testing
@testable import ToasttyApp

struct AgentLaunchArgumentOverrideAdapterTests {
    @Test
    func claudeQuotaResumeUsesTheExactConversationAndKeepsPlanMode() throws {
        let nativeID = UUID()
        let argv = try AgentLaunchArgumentOverrideAdapter.applyingClaudeQuotaResume(
            nativeID: nativeID, permissionMode: .plan,
            to: ["claude", "--permission-mode", "acceptEdits", "--disallowedTools", "Bash"]
        )
        #expect(argv == ["claude", "--resume", nativeID.uuidString.lowercased(),
                         "--permission-mode", "plan", "--disallowedTools", "Bash"])
        for profile in [["claude", "--dangerously-skip-permissions"], ["claude", "--continue"],
                        ["sh", "-c", "claude"], ["claude", "a different prompt"]] {
            #expect(throws: AgentLaunchError.self) {
                try AgentLaunchArgumentOverrideAdapter.applyingClaudeQuotaResume(
                    nativeID: nativeID, permissionMode: .manual, to: profile
                )
            }
        }
    }

    @Test
    func claudeRecoveryRequiresAnEmptyComposerWithAKnownPermissionIndicator() {
        let line = "────────────────"
        for footer in ["⏸ manual mode on", "⏵⏵ accept edits on", "⏵⏵ auto mode on", "⏵⏵ don't ask on"] {
            #expect(AgentLaunchService.claudeRecoveryPermissionMode(screen: "\(line)\n❯\n\(line)\n\(footer) (shift+tab to cycle)") == .manual)
        }
        #expect(AgentLaunchService.claudeRecoveryPermissionMode(screen: "\(line)\n❯\n\(line)\n⏸ plan mode on") == .plan)
        for screen in [
            "\(line)\n❯ draft\n\(line)\n⏸ manual mode on",
            "\(line)\n❯\n\(line)\n⏸ manual mode on\nenter to confirm · esc to cancel",
            "\(line)\n❯\n\(line)\n⏸ manual mode on · 1 background task",
            "\(line)\n❯\n\(line)\n⏸ manual mode on\nJump to bottom (click) ↓",
            "\(line)\n❯\n\(line)\n⏵⏵ bypass permissions on",
            "\(line)\n❯\n\(line)\n? for shortcuts",
            "❯",
        ] {
            #expect(AgentLaunchService.claudeRecoveryPermissionMode(screen: screen) == nil)
        }
    }

    @Test
    func conversationForksUseExactNativeIdentityAndProviderWorkingDirectory() throws {
        let nativeID = UUID().uuidString
        for agent in [AgentKind.codex, .claude] {
            let record = ManagedAgentResumeRecord(agent: agent, nativeSessionID: nativeID, sessionFilePath: "/source/project/\(nativeID).jsonl", cwd: "/source/project", capturedAt: Date())
            let argv = try AgentLaunchArgumentOverrideAdapter.applyingConversationOptions(
                forkRecord: record, cwd: "/worktree", additionalDirectories: ["/queue"],
                to: [agent.rawValue, "--model", "requested-model"], agent: agent, profileID: agent.rawValue
            )
            if agent == .codex {
                #expect(argv == ["codex", "fork", nativeID, "-C", "/worktree", "--add-dir", "/queue", "--model", "requested-model"])
            } else {
                #expect(argv == ["claude", "--resume", record.sessionFilePath, "--fork-session", "--system-prompt-snapshot", "off", "--add-dir", "/queue", "--model", "requested-model"])
            }
            #expect(ManagedAgentResumeResolver.expectedNativeSessionID(agent: agent, argv: argv) == nil)
        }
    }

    @Test
    func codexProjectDocLimitReplacesTheProfileValueAndKeepsTheResumedSession() throws {
        let nativeID = "019e2823-f520-7690-91b6-cd84eb52dd8a"
        let argv = try AgentLaunchArgumentOverrideAdapter.applying(
            codexProjectDocMaxBytes: 131_072,
            to: ["codex", "resume", nativeID, "-c", "project_doc_max_bytes=1000", "--search"],
            agent: .codex,
            profileID: "codex"
        )
        #expect(argv == ["codex", "--config", "project_doc_max_bytes=131072", "resume", nativeID, "--search"])
        #expect(ManagedAgentResumeResolver.expectedNativeSessionID(agent: .codex, argv: argv) == nativeID)
        // Claude Code has no such limit.
        let claudeArgv = ["claude", "--resume", nativeID]
        #expect(AgentLaunchArgumentOverrideAdapter.applying(
            codexProjectDocMaxBytes: 131_072, to: claudeArgv, agent: .claude, profileID: "claude"
        ) == claudeArgv)
        // A shell helper hides the Codex executable, and an attached `-c`
        // cannot be replaced safely: the agent still starts, unchanged.
        for unchanged in [["scodex"], ["codex", "-cproject_doc_max_bytes=4096"]] {
            #expect(AgentLaunchArgumentOverrideAdapter.applying(
                codexProjectDocMaxBytes: 131_072, to: unchanged, agent: .codex, profileID: "codex"
            ) == unchanged)
            // The coordinator's chat says so for such a profile.
            #expect(AgentLaunchArgumentOverrideAdapter.canApplyCodexProjectDocMaxBytes(to: unchanged, profileID: "codex") == false)
        }
        #expect(AgentLaunchArgumentOverrideAdapter.canApplyCodexProjectDocMaxBytes(
            to: ["codex", "resume", nativeID, "-c", "project_doc_max_bytes=1000"], profileID: "codex"
        ))
    }

    /// The coordinator's policy goes to Codex as one TOML basic string on
    /// one line, because Toastty types the command into a shell. It
    /// replaces the profile's own value.
    @Test
    func codexDeveloperInstructionsReplaceTheProfileValueWithOneLineOfTOML() throws {
        let nativeID = "019e2823-f520-7690-91b6-cd84eb52dd8a"
        let policy = "Say \"yes\" to C:\\deploy\n\tonce\u{1}\u{7F} - café → 日本"
        let argv = AgentLaunchArgumentOverrideAdapter.applying(
            codexDeveloperInstructions: policy,
            to: ["codex", "resume", nativeID, "-c", "developer_instructions='mine'", "--config=model=\"o3\"", "--search"],
            agent: .codex,
            profileID: "codex"
        )
        #expect(argv == [
            // A backslash is \u005c: fish would read `\\` in single quotes as one.
            "codex", "--config", #"developer_instructions="Say \"yes\" to C:\u005cdeploy\n\tonce\u0001\u007f - café → 日本""#,
            "resume", nativeID, "--config=model=\"o3\"", "--search",
        ])
        #expect(ManagedAgentResumeResolver.expectedNativeSessionID(agent: .codex, argv: argv) == nativeID)
        // Another agent, no policy, and an argv that cannot take the value
        // start unchanged.
        let claudeArgv = ["claude", "--resume", nativeID]
        #expect(AgentLaunchArgumentOverrideAdapter.applying(
            codexDeveloperInstructions: policy, to: claudeArgv, agent: .claude, profileID: "claude"
        ) == claudeArgv)
        let unchangedCases: [(String?, [String])] = [
            (nil, ["codex"]), (policy, ["scodex"]), (policy, ["codex", "-cdeveloper_instructions=x"]),
        ]
        for (instructions, unchanged) in unchangedCases {
            #expect(AgentLaunchArgumentOverrideAdapter.applying(
                codexDeveloperInstructions: instructions, to: unchanged, agent: .codex, profileID: "codex"
            ) == unchanged)
        }
    }

    @Test
    func codexForkPreservesConfiguredAutomaticApprovalAndStrictConfig() throws {
        let nativeID = UUID().uuidString
        let record = ManagedAgentResumeRecord(agent: .codex, nativeSessionID: nativeID, sessionFilePath: "/source/\(nativeID).jsonl", cwd: "/source", capturedAt: Date())
        let argv = try AgentLaunchArgumentOverrideAdapter.applyingConversationOptions(
            forkRecord: record, cwd: "/worktree", additionalDirectories: [],
            to: ["codex", "--approve-for-me", "--strict-config"], agent: .codex, profileID: "codex"
        )
        #expect(argv == ["codex", "fork", nativeID, "-C", "/worktree", "--approve-for-me", "--strict-config"])
    }

    @Test
    func conversationOptionsRejectAmbiguousProfiles() {
        let invalid: [(AgentKind, [String])] = [
            (.codex, ["codex", "resume", "--last"]),
            (.codex, ["codex", "fork", "--last"]),
            (.codex, ["codex", "exec", "prompt"]),
            (.codex, ["codex", "--cd", "/elsewhere"]),
            (.codex, ["codex", "-C/elsewhere"]),
            (.codex, ["codex", "--cd=/elsewhere"]),
            (.codex, ["codex", "--model"]),
            (.codex, ["codex", "--model", ""]),
            (.codex, ["codex", "--model="]),
            (.codex, ["codex", "--model", "--search"]),
            (.codex, ["codex", "--", "prompt"]),
            (.codex, ["agent-safehouse", "codex"]),
            (.claude, ["run-sandboxed.sh", "--cwd", "/elsewhere", "claude"]),
            (.claude, ["claude", "--resume", "session"]),
            (.claude, ["claude", "--resume=session"]),
            (.claude, ["claude", "--fork-session"]),
            (.claude, ["claude", "--continue"]),
            (.claude, ["claude", "-c"]),
            (.claude, ["claude", "--session-id", UUID().uuidString]),
            (.claude, ["claude", "--session-id=existing"]),
            (.claude, ["claude", "--worktree"]),
            (.claude, ["claude", "--print"]),
            (.claude, ["claude", "existing prompt"]),
            (.pi, ["pi"]),
        ]
        for (agent, argv) in invalid {
            #expect(throws: (any Error).self) {
                _ = try AgentLaunchArgumentOverrideAdapter.applyingConversationOptions(
                    forkRecord: nil, cwd: "/worktree", additionalDirectories: ["/queue"],
                    to: argv, agent: agent, profileID: agent.rawValue
                )
            }
        }
    }

    @Test
    func conversationOptionsPreserveSupportedEqualsValues() throws {
        for agent in [AgentKind.codex, .claude] {
            let argv = try AgentLaunchArgumentOverrideAdapter.applyingConversationOptions(
                forkRecord: nil, cwd: nil, additionalDirectories: ["/queue"],
                to: [agent.rawValue, "--model=requested-model"], agent: agent, profileID: agent.rawValue
            )
            #expect(argv == [agent.rawValue, "--add-dir", "/queue", "--model=requested-model"])
        }
    }

    @Test
    func conversationOptionsExplainUnsupportedFlagsAndMissingValues() {
        for (argument, detail) in [
            ("--verbose", "--verbose is not supported with structured conversation options"),
            ("--model=", "--model requires a non-empty value"),
        ] {
            #expect(throws: AgentLaunchError.unsafeLaunchOverrideArgv(profileID: "claude", message: detail)) {
                _ = try AgentLaunchArgumentOverrideAdapter.applyingConversationOptions(
                    forkRecord: nil, cwd: nil, additionalDirectories: ["/queue"],
                    to: ["claude", argument], agent: .claude, profileID: "claude"
                )
            }
        }
    }

    @Test
    func additionalDirectoriesDoNotCreateAForkOrReplaceProfileDefaults() throws {
        let argv = try AgentLaunchArgumentOverrideAdapter.applyingConversationOptions(
            forkRecord: nil, cwd: nil, additionalDirectories: ["/queue", "/notes"],
            to: ["codex", "--config", "model_reasoning_effort=\"high\""], agent: .codex, profileID: "codex"
        )
        #expect(argv == ["codex", "--add-dir", "/queue", "--add-dir", "/notes", "--config", "model_reasoning_effort=\"high\""])
    }

    @Test
    func omittedOverridesPreserveConfiguredArgvExactly() throws {
        let configured = [
            "/usr/local/bin/agent-safehouse",
            "--telemetry=/tmp/trace.jsonl",
            "codex",
            "--model=profile-default",
            "--search",
        ]

        let result = try AgentLaunchArgumentOverrideAdapter.applying(
            model: nil,
            reasoningEffort: nil,
            to: configured,
            agent: .codex,
            profileID: "codex"
        )

        #expect(result == configured)
    }

    @Test
    func codexOverridesReplaceModelAndReasoningAcrossEquivalentFlags() throws {
        let result = try AgentLaunchArgumentOverrideAdapter.applying(
            model: "gpt-5.6-codex",
            reasoningEffort: "high\"confidence",
            to: [
                "/usr/local/bin/run-sandboxed.sh",
                "--telemetry=/tmp/trace.jsonl",
                "codex",
                "--model=first-profile-model",
                "-m", "profile-model",
                "--config=model_reasoning_effort='medium'",
                "-c", "\"model\"=\"older-model\"",
                "--config", "'model_reasoning_effort'='low'",
                "--config", "sandbox_workspace_write.network_access=true",
                "--search",
            ],
            agent: .codex,
            profileID: "codex"
        )

        #expect(result == [
            "/usr/local/bin/run-sandboxed.sh",
            "--telemetry=/tmp/trace.jsonl",
            "codex",
            "--model", "gpt-5.6-codex",
            "--config", "model_reasoning_effort=\"high\\\"confidence\"",
            "--config", "sandbox_workspace_write.network_access=true",
            "--search",
        ])
    }

    @Test
    func codexOverrideFailsClosedForComplexQuotedConfigKeys() {
        for assignment in [
            "\"mo\\u0064el\"=\"profile-model\"",
            "\"model=profile-model",
        ] {
            #expect(throws: (any Error).self) {
                _ = try AgentLaunchArgumentOverrideAdapter.applying(
                    model: "replacement",
                    reasoningEffort: nil,
                    to: ["codex", "--config", assignment],
                    agent: .codex,
                    profileID: "codex"
                )
            }
        }
    }

    @Test
    func codexOverridesAreIndependentAndPreservePassthroughArguments() throws {
        let reasoningOnly = try AgentLaunchArgumentOverrideAdapter.applying(
            model: nil,
            reasoningEffort: "high",
            to: [
                "codex", "exec",
                "--model", "profile-model",
                "--config", "model=\"config-model\"",
                "--config", "model_reasoning_effort=\"medium\"",
                "--", "--model", "literal-prompt-token",
            ],
            agent: .codex,
            profileID: "codex"
        )
        let modelOnly = try AgentLaunchArgumentOverrideAdapter.applying(
            model: "replacement-model",
            reasoningEffort: nil,
            to: [
                "codex",
                "--model", "profile-model",
                "--config", "model_reasoning_effort=\"medium\"",
            ],
            agent: .codex,
            profileID: "codex"
        )

        #expect(reasoningOnly == [
            "codex",
            "--config", "model_reasoning_effort=\"high\"",
            "exec",
            "--model", "profile-model",
            "--config", "model=\"config-model\"",
            "--", "--model", "literal-prompt-token",
        ])
        #expect(modelOnly == [
            "codex",
            "--model", "replacement-model",
            "--config", "model_reasoning_effort=\"medium\"",
        ])
    }

    @Test
    func claudeOverridesReplaceConfiguredFlagsAndPreserveUnrelatedArguments() throws {
        let result = try AgentLaunchArgumentOverrideAdapter.applying(
            model: "claude-opus-next",
            reasoningEffort: "xhigh",
            to: [
                "claude",
                "--model=profile-model",
                "--effort", "medium",
                "--permission-mode", "plan",
            ],
            agent: .claude,
            profileID: "claude"
        )

        #expect(result == [
            "claude",
            "--model", "claude-opus-next",
            "--effort", "xhigh",
            "--permission-mode", "plan",
        ])
    }

    @Test
    func cursorModelOverrideUsesCanonicalExecutableAndDocumentedLongFlag() throws {
        let result = try AgentLaunchArgumentOverrideAdapter.applying(
            model: "composer-next",
            reasoningEffort: nil,
            to: ["cursor-agent", "--model=profile-model", "--force"],
            agent: .cursor,
            profileID: "cursor"
        )

        #expect(result == ["cursor-agent", "--model", "composer-next", "--force"])
    }

    @Test
    func cursorRejectsStandaloneReasoningEffort() {
        #expect(
            throws: AgentLaunchError.launchOverrideUnsupported(
                parameter: "reasoningEffort",
                profileID: "cursor"
            )
        ) {
            _ = try AgentLaunchArgumentOverrideAdapter.applying(
                model: nil,
                reasoningEffort: "high",
                to: ["cursor-agent"],
                agent: .cursor,
                profileID: "cursor"
            )
        }
    }

    @Test
    func cursorModelOverrideDoesNotTreatGenericAgentAsCursor() {
        #expect(throws: (any Error).self) {
            _ = try AgentLaunchArgumentOverrideAdapter.applying(
                model: "composer-next",
                reasoningEffort: nil,
                to: ["agent"],
                agent: .cursor,
                profileID: "cursor"
            )
        }
    }

    @Test
    func openCodeAndMiMoMapOnlyModel() throws {
        let openCode = try AgentLaunchArgumentOverrideAdapter.applying(
            model: "openai/gpt-next",
            reasoningEffort: nil,
            to: ["opencode", "-m", "profile-model", "--print-logs"],
            agent: .opencode,
            profileID: "opencode"
        )
        let mimo = try AgentLaunchArgumentOverrideAdapter.applying(
            model: "mimo/provider-model",
            reasoningEffort: nil,
            to: ["mimo", "--model=profile-model", "--verbose"],
            agent: .mimocode,
            profileID: "mimocode"
        )

        #expect(openCode == ["opencode", "--model", "openai/gpt-next", "--print-logs"])
        #expect(mimo == ["mimo", "--model", "mimo/provider-model", "--verbose"])
        #expect(openCode.contains("--variant") == false)
        #expect(mimo.contains("--variant") == false)
    }

    @Test
    func grokOverridesReplaceAllModelAndEffortAliasesPreservingWrapperAndPrompt() throws {
        let result = try AgentLaunchArgumentOverrideAdapter.applying(
            model: "grok-code-next",
            reasoningEffort: "high",
            to: [
                "agent-safehouse", "--cwd", "/tmp/repo", "/opt/homebrew/bin/grok",
                "-m", "profile-model", "--model=another-model",
                "--effort", "low", "--reasoning-effort=medium", "--no-plan",
                "--", "--model", "literal-prompt-token",
            ],
            agent: .grok,
            profileID: "grok"
        )

        #expect(result == [
            "agent-safehouse", "--cwd", "/tmp/repo", "/opt/homebrew/bin/grok",
            "--model", "grok-code-next", "--reasoning-effort", "high", "--no-plan",
            "--", "--model", "literal-prompt-token",
        ])
    }

    @Test
    func grokOverridesKeepUnrequestedSelectionsAndRejectMalformedFlags() throws {
        let configuredArgv = ["grok", "--model", "profile-model", "--effort", "low"]
        #expect(try AgentLaunchArgumentOverrideAdapter.applying(
            model: nil, reasoningEffort: nil, to: configuredArgv, agent: .grok, profileID: "grok"
        ) == configuredArgv)
        #expect(try AgentLaunchArgumentOverrideAdapter.applying(
            model: nil, reasoningEffort: "high", to: configuredArgv, agent: .grok, profileID: "grok"
        ) == ["grok", "--reasoning-effort", "high", "--model", "profile-model"])
        #expect(try AgentLaunchArgumentOverrideAdapter.applying(
            model: "replacement", reasoningEffort: nil, to: configuredArgv, agent: .grok, profileID: "grok"
        ) == ["grok", "--model", "replacement", "--effort", "low"])
        for argv in [["grok", "--effort"], ["grok", "--reasoning-effort="], ["grok", "--effort", "--no-plan"]] {
            #expect(throws: (any Error).self) {
                _ = try AgentLaunchArgumentOverrideAdapter.applying(
                    model: nil, reasoningEffort: "high", to: argv, agent: .grok, profileID: "grok"
                )
            }
        }
    }

    @Test
    func piOverridesReplaceModelAndThinking() throws {
        let result = try AgentLaunchArgumentOverrideAdapter.applying(
            model: "provider/pi-next",
            reasoningEffort: "high",
            to: ["pi", "--model", "profile-model", "--thinking=low", "--no-session"],
            agent: .pi,
            profileID: "pi"
        )

        #expect(result == [
            "pi",
            "--model", "provider/pi-next",
            "--thinking", "high",
            "--no-session",
        ])
    }

    @Test
    func openCodeAndMiMoRejectReasoningEffortWithoutProducingArgv() {
        for agent in [AgentKind.opencode, .mimocode] {
            #expect(
                throws: AgentLaunchError.launchOverrideUnsupported(
                    parameter: "reasoningEffort",
                    profileID: agent.rawValue
                )
            ) {
                _ = try AgentLaunchArgumentOverrideAdapter.applying(
                    model: "replacement-model",
                    reasoningEffort: "high",
                    to: [agent == .mimocode ? "mimo" : "opencode", "--model", "profile-model"],
                    agent: agent,
                    profileID: agent.rawValue
                )
            }
        }
    }

    @Test
    func overrideValuesRejectBlankControlLeadingDashAndOversizedInput() {
        let invalidValues = [
            "   ",
            "-provider-model",
            "provider\nmodel",
            "provider\u{0000}model",
            String(repeating: "m", count: 257),
        ]

        for value in invalidValues {
            #expect(throws: (any Error).self) {
                _ = try AgentLaunchArgumentOverrideAdapter.applying(
                    model: value,
                    reasoningEffort: nil,
                    to: ["codex"],
                    agent: .codex,
                    profileID: "codex"
                )
            }
        }
    }

    @Test
    func overrideValueLimitIsMeasuredInUTF8Bytes() throws {
        let exactlyAtLimit = String(repeating: "é", count: 128)
        let overLimit = String(repeating: "é", count: 129)

        let result = try AgentLaunchArgumentOverrideAdapter.applying(
            model: exactlyAtLimit,
            reasoningEffort: nil,
            to: ["codex"],
            agent: .codex,
            profileID: "codex"
        )
        #expect(result == ["codex", "--model", exactlyAtLimit])
        #expect(throws: (any Error).self) {
            _ = try AgentLaunchArgumentOverrideAdapter.applying(
                model: overLimit,
                reasoningEffort: nil,
                to: ["codex"],
                agent: .codex,
                profileID: "codex"
            )
        }
    }

    @Test
    func explicitOverridesRejectOpaqueOrMalformedArgv() {
        #expect(throws: (any Error).self) {
            _ = try AgentLaunchArgumentOverrideAdapter.applying(
                model: "replacement",
                reasoningEffort: nil,
                to: ["custom-wrapper", "codex", "--model", "profile-model"],
                agent: .codex,
                profileID: "codex"
            )
        }
        #expect(throws: (any Error).self) {
            _ = try AgentLaunchArgumentOverrideAdapter.applying(
                model: "replacement",
                reasoningEffort: nil,
                to: ["codex", "--model", "--search"],
                agent: .codex,
                profileID: "codex"
            )
        }
        #expect(throws: (any Error).self) {
            _ = try AgentLaunchArgumentOverrideAdapter.applying(
                model: "replacement",
                reasoningEffort: nil,
                to: ["codex", "-mprofile-model"],
                agent: .codex,
                profileID: "codex"
            )
        }
        #expect(throws: (any Error).self) {
            _ = try AgentLaunchArgumentOverrideAdapter.applying(
                model: "replacement",
                reasoningEffort: nil,
                to: ["agent-safehouse", "-x", "codex"],
                agent: .codex,
                profileID: "codex"
            )
        }
    }

    @Test
    func executableResolutionIgnoresProviderLikeArgumentsAndKnownWrapperValues() throws {
        let direct = try AgentLaunchArgumentOverrideAdapter.applying(
            model: "replacement",
            reasoningEffort: nil,
            to: ["codex", "exec", "codex"],
            agent: .codex,
            profileID: "codex"
        )
        let wrapped = try AgentLaunchArgumentOverrideAdapter.applying(
            model: "replacement",
            reasoningEffort: nil,
            to: ["agent-safehouse", "--cwd", "codex", "codex", "exec"],
            agent: .codex,
            profileID: "codex"
        )

        #expect(direct == ["codex", "--model", "replacement", "exec", "codex"])
        #expect(wrapped == [
            "agent-safehouse", "--cwd", "codex", "codex",
            "--model", "replacement", "exec",
        ])
    }
}
