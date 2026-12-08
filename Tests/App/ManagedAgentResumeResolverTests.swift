import RemoteProtocol
import CoreState
import Foundation
import Testing
@testable import ToasttyApp

struct ManagedAgentResumeResolverTests {
    @Test
    func resolveReturnsCodexResumeLaunchForValidRestoredRecord() throws {
        let fixture = try makeResumeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let panelID = UUID()
        let record = ManagedAgentResumeRecord(
            agent: .codex,
            nativeSessionID: "019e2823-f520-7690-91b6-cd84eb52dd8a",
            sessionFilePath: fixture.sessionFileURL.path,
            cwd: fixture.cwdURL.path,
            capturedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )

        let resolution = ManagedAgentResumeResolver.resolve(
            panelID: panelID,
            terminalState: TerminalPanelState(
                title: "Terminal 1",
                shell: "zsh",
                cwd: "",
                launchWorkingDirectory: "/tmp/stale",
                profileBinding: TerminalProfileBinding(profileID: "zmx"),
                resumeRecord: record
            ),
            launchReason: .restore,
            baseEnvironmentVariables: ["PATH": "/tmp/bin:/usr/bin"]
        )

        guard case .launch(let configuration) = resolution else {
            Issue.record("expected resume launch configuration")
            return
        }
        #expect(configuration.initialInput == "codex resume 019e2823-f520-7690-91b6-cd84eb52dd8a")
        #expect(configuration.workingDirectoryOverride == fixture.cwdURL.path)
        #expect(configuration.environmentVariables["PATH"] == "/tmp/bin:/usr/bin")
        #expect(configuration.environmentVariables["TOASTTY_PANEL_ID"] == panelID.uuidString)
        #expect(configuration.environmentVariables["TOASTTY_LAUNCH_REASON"] == "restore")
        #expect(configuration.environmentVariables["TOASTTY_MANAGED_AGENT_RESUME_PROVIDER"] == "codex")
    }

    @Test
    func resolveReturnsClaudeResumeLaunchForValidRestoredRecord() throws {
        let fixture = try makeResumeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let record = ManagedAgentResumeRecord(
            agent: .claude,
            nativeSessionID: "db4f311b-12d0-4f61-ba81-0ae44ed10492",
            sessionFilePath: fixture.sessionFileURL.path,
            cwd: fixture.cwdURL.path,
            capturedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )

        let resolution = ManagedAgentResumeResolver.resolve(
            panelID: UUID(),
            terminalState: TerminalPanelState(
                title: "Terminal 1",
                shell: "zsh",
                cwd: "",
                resumeRecord: record
            ),
            launchReason: .restore
        )

        guard case .launch(let configuration) = resolution else {
            Issue.record("expected resume launch configuration")
            return
        }
        #expect(configuration.initialInput == "claude --resume db4f311b-12d0-4f61-ba81-0ae44ed10492")
        #expect(configuration.workingDirectoryOverride == fixture.cwdURL.path)
    }

    @Test
    func resolveRestoresGrokWithNativeUUIDAndConfiguredProfilePrefix() throws {
        let fixture = try makeResumeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let nativeID = UUID().uuidString
        let record = ManagedAgentResumeRecord(
            agent: .grok, nativeSessionID: nativeID,
            sessionFilePath: fixture.sessionFileURL.path, cwd: fixture.cwdURL.path,
            capturedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let terminalState = TerminalPanelState(title: "Terminal 1", shell: "zsh", cwd: "", resumeRecord: record)
        for catalog in [
            AgentCatalog.empty,
            AgentCatalog(profiles: [AgentProfile(
                id: "grok", displayName: "Grok Build",
                argv: ["agent-safehouse", "--workdir=/tmp/repo", "/opt/homebrew/bin/grok", "--model", "grok-code"]
            )]),
        ] {
            let resolution = ManagedAgentResumeResolver.resolve(
                panelID: UUID(), terminalState: terminalState,
                launchReason: .restore, agentCatalog: catalog
            )
            guard case .launch(let configuration) = resolution else {
                Issue.record("expected Grok resume launch")
                continue
            }
            let expected = catalog.profiles.isEmpty
                ? "grok --resume \(nativeID)"
                : "agent-safehouse --workdir=/tmp/repo /opt/homebrew/bin/grok --resume \(nativeID) --model grok-code"
            #expect(configuration.initialInput == expected)
            #expect(configuration.workingDirectoryOverride == fixture.cwdURL.path)
            #expect(configuration.environmentVariables["TOASTTY_MANAGED_AGENT_RESUME_PROVIDER"] == "grok")
            #expect(configuration.environmentVariables["TOASTTY_MANAGED_AGENT_NATIVE_SESSION_ID"] == nativeID)
        }
    }

    @Test
    func resolveReturnsPiSessionLaunchForValidRestoredRecord() throws {
        let fixture = try makeResumeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let record = ManagedAgentResumeRecord(
            agent: .pi,
            nativeSessionID: "019e31af-e0ed-718b-a695-37afddc7e494",
            sessionFilePath: fixture.sessionFileURL.path,
            cwd: fixture.cwdURL.path,
            capturedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )

        let resolution = ManagedAgentResumeResolver.resolve(
            panelID: UUID(),
            terminalState: TerminalPanelState(
                title: "Terminal 1",
                shell: "zsh",
                cwd: "",
                resumeRecord: record
            ),
            launchReason: .restore
        )

        guard case .launch(let configuration) = resolution else {
            Issue.record("expected resume launch configuration")
            return
        }
        #expect(configuration.initialInput == "pi --session \(fixture.sessionFileURL.path)")
        #expect(configuration.workingDirectoryOverride == fixture.cwdURL.path)
    }

    @Test
    func resolveReturnsOpenCodeSessionLaunchForValidRestoredRecord() throws {
        let fixture = try makeResumeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let record = ManagedAgentResumeRecord(
            agent: .opencode,
            nativeSessionID: "ses_provider",
            sessionFilePath: fixture.sessionFileURL.path,
            cwd: fixture.cwdURL.path,
            capturedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )

        let resolution = ManagedAgentResumeResolver.resolve(
            panelID: UUID(),
            terminalState: TerminalPanelState(
                title: "Terminal 1",
                shell: "zsh",
                cwd: "",
                resumeRecord: record
            ),
            launchReason: .restore
        )

        guard case .launch(let configuration) = resolution else {
            Issue.record("expected resume launch configuration")
            return
        }
        #expect(configuration.initialInput == "opencode --session ses_provider")
        #expect(configuration.workingDirectoryOverride == fixture.cwdURL.path)
    }

    @Test
    func resolveReturnsMiMoSessionLaunchForValidRestoredRecord() throws {
        let fixture = try makeResumeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let record = ManagedAgentResumeRecord(
            agent: .mimocode,
            nativeSessionID: "ses_mimo",
            sessionFilePath: fixture.sessionFileURL.path,
            cwd: fixture.cwdURL.path,
            capturedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )

        let resolution = ManagedAgentResumeResolver.resolve(
            panelID: UUID(),
            terminalState: TerminalPanelState(
                title: "Terminal 1",
                shell: "zsh",
                cwd: "",
                resumeRecord: record
            ),
            launchReason: .restore
        )

        guard case .launch(let configuration) = resolution else {
            Issue.record("expected resume launch configuration")
            return
        }
        #expect(configuration.initialInput == "mimo --session ses_mimo")
        #expect(configuration.workingDirectoryOverride == fixture.cwdURL.path)
    }

    @Test
    func resolveUsesConfiguredAgentProfileWrapperForResumeCommand() throws {
        let fixture = try makeResumeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let record = ManagedAgentResumeRecord(
            agent: .codex,
            nativeSessionID: "019e2823-f520-7690-91b6-cd84eb52dd8a",
            sessionFilePath: fixture.sessionFileURL.path,
            cwd: fixture.cwdURL.path,
            capturedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )

        let resolution = ManagedAgentResumeResolver.resolve(
            panelID: UUID(),
            terminalState: TerminalPanelState(title: "Terminal 1", shell: "zsh", cwd: "", resumeRecord: record),
            launchReason: .restore,
            agentCatalog: AgentCatalog(
                profiles: [
                    AgentProfile(
                        id: "codex",
                        displayName: "Codex",
                        argv: [
                            "agent-safehouse",
                            "--workdir=/tmp/repo",
                            "/opt/homebrew/bin/codex",
                            "--dangerously-bypass-approvals-and-sandbox",
                        ]
                    ),
                ]
            )
        )

        guard case .launch(let configuration) = resolution else {
            Issue.record("expected resume launch configuration")
            return
        }
        #expect(
            configuration.initialInput ==
                "agent-safehouse --workdir=/tmp/repo /opt/homebrew/bin/codex resume 019e2823-f520-7690-91b6-cd84eb52dd8a --dangerously-bypass-approvals-and-sandbox"
        )
    }

    @Test
    func resolveUsesConfiguredOpenCodeProfileWrapperForSessionLaunch() throws {
        let fixture = try makeResumeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let record = ManagedAgentResumeRecord(
            agent: .opencode,
            nativeSessionID: "ses_provider",
            sessionFilePath: fixture.sessionFileURL.path,
            cwd: fixture.cwdURL.path,
            capturedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )

        let resolution = ManagedAgentResumeResolver.resolve(
            panelID: UUID(),
            terminalState: TerminalPanelState(title: "Terminal 1", shell: "zsh", cwd: "", resumeRecord: record),
            launchReason: .restore,
            agentCatalog: AgentCatalog(
                profiles: [
                    AgentProfile(
                        id: "opencode",
                        displayName: "OpenCode",
                        argv: [
                            "agent-safehouse",
                            "--workdir=/tmp/repo",
                            "opencode",
                            "--model",
                            "anthropic/claude-sonnet-4",
                        ]
                    ),
                ]
            )
        )

        guard case .launch(let configuration) = resolution else {
            Issue.record("expected resume launch configuration")
            return
        }
        #expect(
            configuration.initialInput ==
                "agent-safehouse --workdir=/tmp/repo opencode --session ses_provider --model anthropic/claude-sonnet-4"
        )
    }

    @Test
    func resolveUsesConfiguredPiProfileWrapperForSessionLaunch() throws {
        let fixture = try makeResumeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let record = ManagedAgentResumeRecord(
            agent: .pi,
            nativeSessionID: "019e31af-e0ed-718b-a695-37afddc7e494",
            sessionFilePath: fixture.sessionFileURL.path,
            cwd: fixture.cwdURL.path,
            capturedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )

        let resolution = ManagedAgentResumeResolver.resolve(
            panelID: UUID(),
            terminalState: TerminalPanelState(title: "Terminal 1", shell: "zsh", cwd: "", resumeRecord: record),
            launchReason: .restore,
            agentCatalog: AgentCatalog(
                profiles: [
                    AgentProfile(
                        id: "pi",
                        displayName: "Pi",
                        argv: [
                            "agent-safehouse",
                            "--workdir=/tmp/repo",
                            "pi",
                            "--thinking",
                            "high",
                        ]
                    ),
                ]
            )
        )

        guard case .launch(let configuration) = resolution else {
            Issue.record("expected resume launch configuration")
            return
        }
        #expect(
            configuration.initialInput ==
                "agent-safehouse --workdir=/tmp/repo pi --session \(fixture.sessionFileURL.path) --thinking high"
        )
    }

    @Test
    func resolveClearsMissingSessionFileBeforeFallingBack() throws {
        let fixture = try makeResumeFixture(createSessionFile: false)
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let record = ManagedAgentResumeRecord(
            agent: .codex,
            nativeSessionID: "019e2823-f520-7690-91b6-cd84eb52dd8a",
            sessionFilePath: fixture.sessionFileURL.path,
            cwd: fixture.cwdURL.path,
            capturedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )

        let resolution = ManagedAgentResumeResolver.resolve(
            panelID: UUID(),
            terminalState: TerminalPanelState(title: "Terminal 1", shell: "zsh", cwd: "", resumeRecord: record),
            launchReason: .restore
        )

        #expect(resolution == .clearRecord(reason: .missingSessionFile))
    }

    @Test
    func resolveKeepsRecordAndExplainsWhenWorkingDirectoryIsMissing() throws {
        let fixture = try makeResumeFixture(createCWD: false)
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let record = ManagedAgentResumeRecord(
            agent: .codex,
            nativeSessionID: "019e2823-f520-7690-91b6-cd84eb52dd8a",
            sessionFilePath: fixture.sessionFileURL.path,
            cwd: fixture.cwdURL.path,
            capturedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )

        let resolution = ManagedAgentResumeResolver.resolve(
            panelID: UUID(),
            terminalState: TerminalPanelState(title: "Terminal 1", shell: "zsh", cwd: "", resumeRecord: record),
            launchReason: .restore
        )

        #expect(resolution == .skipResume(notice: """
        Toastty: \(fixture.cwdURL.path) no longer exists.
        Codex session 019e2823-f520-7690-91b6-cd84eb52dd8a was not resumed. \
        To resume it: codex resume 019e2823-f520-7690-91b6-cd84eb52dd8a
        """))
    }

    @Test
    func resolveIgnoresRecordsForFreshCreates() throws {
        let fixture = try makeResumeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let record = ManagedAgentResumeRecord(
            agent: .codex,
            nativeSessionID: "019e2823-f520-7690-91b6-cd84eb52dd8a",
            sessionFilePath: fixture.sessionFileURL.path,
            cwd: fixture.cwdURL.path,
            capturedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )

        let resolution = ManagedAgentResumeResolver.resolve(
            panelID: UUID(),
            terminalState: TerminalPanelState(title: "Terminal 1", shell: "zsh", cwd: "", resumeRecord: record),
            launchReason: .create
        )

        #expect(resolution == .none)
    }

    @Test
    func resolveIgnoresUnsupportedAgentRecordsBeforeStorageValidation() throws {
        let fixture = try makeResumeFixture(createSessionFile: false, createCWD: false)
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let record = ManagedAgentResumeRecord(
            agent: AgentKind(rawValue: "custom")!,
            nativeSessionID: "custom-session",
            sessionFilePath: fixture.sessionFileURL.path,
            cwd: fixture.cwdURL.path,
            capturedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )

        let resolution = ManagedAgentResumeResolver.resolve(
            panelID: UUID(),
            terminalState: TerminalPanelState(title: "Terminal 1", shell: "zsh", cwd: "", resumeRecord: record),
            launchReason: .restore
        )

        #expect(resolution == .none)
    }

    @Test
    func expectedNativeSessionIDParsesCodexResumeArgv() {
        let sessionID = "019e2823-f520-7690-91b6-cd84eb52dd8a"

        #expect(
            ManagedAgentResumeResolver.expectedNativeSessionID(
                agent: .codex,
                argv: ["codex", "resume", sessionID]
            ) == sessionID
        )
        #expect(
            ManagedAgentResumeResolver.expectedNativeSessionID(
                agent: .codex,
                argv: ["codex", "--yolo", "resume", sessionID, "--search"]
            ) == sessionID
        )
    }

    @Test
    func expectedNativeSessionIDParsesClaudeResumeArgv() {
        let sessionID = "db4f311b-12d0-4f61-ba81-0ae44ed10492"

        #expect(
            ManagedAgentResumeResolver.expectedNativeSessionID(
                agent: .claude,
                argv: ["claude", "--resume", sessionID]
            ) == sessionID
        )
    }

    @Test
    func expectedNativeSessionIDParsesGrokUUIDResumesAndExcludesForksOrTitles() {
        let nativeID = UUID().uuidString
        for resumeArguments in [["--resume", nativeID], ["-r", nativeID], ["--resume=\(nativeID)"], ["-r=\(nativeID)"]] {
            let argv = ["agent-safehouse", "--cwd", "/tmp/repo", "grok"] + resumeArguments
            #expect(ManagedAgentResumeResolver.expectedNativeSessionID(agent: .grok, argv: argv) == nativeID.lowercased())
            #expect(ManagedAgentResumeResolver.expectedNativeSessionID(agent: .grok, argv: argv + ["--", "--fork-session"]) == nativeID.lowercased())
            #expect(ManagedAgentResumeResolver.expectedNativeSessionID(agent: .grok, argv: argv + ["--fork-session"]) == nil)
            #expect(ManagedAgentResumeResolver.expectedNativeSessionID(
                agent: .grok, argv: argv + ["--fork-session", "--session-id", UUID().uuidString]
            ) == nil)
        }
        for arguments in [["--resume"], ["--resume", "My session title"], ["--resume="], ["--continue"], ["--session-id", nativeID], ["--", "--resume", nativeID]] {
            #expect(ManagedAgentResumeResolver.expectedNativeSessionID(agent: .grok, argv: ["grok"] + arguments) == nil)
        }
    }

    @Test
    func piArgvContinuesTheRecordThatItsSessionArgumentNames() {
        let record = ManagedAgentResumeRecord(
            agent: .pi,
            nativeSessionID: "0195ffff-0000-7000-8000-000000000001",
            sessionFilePath: "/tmp/pi-sessions/one.jsonl",
            cwd: "/tmp/repo",
            capturedAt: Date(timeIntervalSince1970: 1_786_000_000)
        )
        let continuing: [[String]] = [
            ["pi", "--session", record.sessionFilePath],
            ["safehouse", "--cwd", "/tmp/repo", "pi", "--session", "/tmp/pi-sessions/./one.jsonl", "--model", "x"],
            // Pi takes the last --session.
            ["pi", "--session", "/tmp/pi-sessions/two.jsonl", "--session", record.sessionFilePath],
        ]
        for argv in continuing {
            #expect(ManagedAgentResumeResolver.continuesConversation(agent: .pi, argv: argv, of: record), "\(argv)")
            #expect(ManagedAgentResumeResolver.continuesConversation(agent: .pi, argv: argv, of: nil), "\(argv)")
        }
        let notContinuing: [[String]] = [
            ["pi"],
            ["pi", "--session"],
            ["pi", "--session", "/tmp/pi-sessions/two.jsonl"],
            ["pi", "--session", record.sessionFilePath, "--session", "/tmp/pi-sessions/two.jsonl"],
            // Pi reads no `=` form of these flags.
            ["pi", "--session=\(record.sessionFilePath)"],
            // An ID or a relative path depends on where Pi looks it up.
            ["pi", "--session", record.nativeSessionID],
            ["pi", "--session-id", record.nativeSessionID],
            ["pi", "--session", "pi-sessions/one.jsonl"],
            ["pi", "--fork", record.sessionFilePath],
            ["pi", "--session", record.sessionFilePath, "--no-session"],
            ["pi", "--", "--session", record.sessionFilePath],
        ]
        for argv in notContinuing {
            #expect(!ManagedAgentResumeResolver.continuesConversation(agent: .pi, argv: argv, of: record), "\(argv)")
        }
        // Another agent's record with the same file is not this conversation.
        var claudeRecord = record
        claudeRecord.agent = .claude
        #expect(!ManagedAgentResumeResolver.continuesConversation(
            agent: .pi, argv: ["pi", "--session", record.sessionFilePath], of: claudeRecord
        ))
    }

    @Test
    func forksNeverClaimTheSourceNativeSession() {
        let sourceID = UUID().uuidString
        #expect(ManagedAgentResumeResolver.expectedNativeSessionID(agent: .claude, argv: ["claude", "--resume", sourceID, "--fork-session"]) == nil)
        #expect(ManagedAgentResumeResolver.expectedNativeSessionID(agent: .codex, argv: ["codex", "fork", sourceID]) == nil)
    }

    @Test
    func expectedNativeSessionIDRejectsNonResumeOrMalformedArgv() {
        #expect(
            ManagedAgentResumeResolver.expectedNativeSessionID(agent: .codex, argv: ["codex"]) == nil
        )
        #expect(
            ManagedAgentResumeResolver.expectedNativeSessionID(
                agent: .codex,
                argv: ["codex", "resume", "--last"]
            ) == nil
        )
        #expect(
            ManagedAgentResumeResolver.expectedNativeSessionID(
                agent: .claude,
                argv: ["claude", "--resume"]
            ) == nil
        )
        #expect(
            ManagedAgentResumeResolver.expectedNativeSessionID(
                agent: .claude,
                argv: ["claude", "--resume", "not-a-uuid"]
            ) == nil
        )
        #expect(
            ManagedAgentResumeResolver.expectedNativeSessionID(
                agent: .opencode,
                argv: ["opencode", "--session", "db4f311b-12d0-4f61-ba81-0ae44ed10492"]
            ) == nil
        )
    }

    /// Claude resumed from a subdirectory reports a transcript under that
    /// directory's project folder, but keeps writing to the original one.
    @Test
    func claudeTranscriptPathFallsBackToTheFolderHoldingTheSession() throws {
        let projects = FileManager.default.temporaryDirectory
            .appendingPathComponent("toastty-claude-projects-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: projects) }
        let sessionID = "11795aef-468a-40df-9fee-f01bf83997c6"
        let original = projects.appendingPathComponent("-home-user-plan", isDirectory: true)
        let resumedFrom = projects.appendingPathComponent("-home-user-plan-source", isDirectory: true)
        try FileManager.default.createDirectory(at: original, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: resumedFrom, withIntermediateDirectories: true)
        let actual = original.appendingPathComponent("\(sessionID).jsonl")
        try Data("{}\n".utf8).write(to: actual)
        let reported = resumedFrom.appendingPathComponent("\(sessionID).jsonl").path

        // The directory listing can name the file through a symlinked
        // ancestor (/var -> /private/var on macOS).
        let found = ManagedAgentResumeResolver.existingClaudeTranscriptPath(
            reported: reported, nativeSessionID: sessionID)
        #expect(URL(fileURLWithPath: found).resolvingSymlinksInPath().path
            == actual.resolvingSymlinksInPath().path)
        // A reported file that exists is used as is.
        #expect(ManagedAgentResumeResolver.existingClaudeTranscriptPath(
            reported: actual.path, nativeSessionID: sessionID) == actual.path)
        // With no copy anywhere, the reported path stands (Claude may create it).
        let other = resumedFrom.appendingPathComponent("other-session.jsonl").path
        #expect(ManagedAgentResumeResolver.existingClaudeTranscriptPath(
            reported: other, nativeSessionID: "other-session") == other)
    }
}

private func makeResumeFixture(
    createSessionFile: Bool = true,
    createCWD: Bool = true
) throws -> (rootURL: URL, cwdURL: URL, sessionFileURL: URL) {
    let rootURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("toastty-resume-resolver-\(UUID().uuidString)", isDirectory: true)
    let cwdURL = rootURL.appendingPathComponent("repo", isDirectory: true)
    let sessionFileURL = rootURL.appendingPathComponent("session.jsonl", isDirectory: false)
    try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
    if createCWD {
        try FileManager.default.createDirectory(at: cwdURL, withIntermediateDirectories: true)
    }
    if createSessionFile {
        try Data("{}".utf8).write(to: sessionFileURL)
    }
    return (rootURL, cwdURL, sessionFileURL)
}
