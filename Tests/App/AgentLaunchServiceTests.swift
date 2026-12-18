import CoreState
import RemoteProtocol
import Foundation
import Testing
@testable import ToasttyApp

@MainActor
struct AgentLaunchServiceTests {
    @Test
    func forksLaunchDistinctManagedChildrenAndLeaveSourceHistoryUntouched() async throws {
        for agent in [AgentKind.codex, .claude] {
            let copyID = "01a28b68-c035-7e33-a053-86b11702aa2c"
            let runner = RecordingCommandRunner(stdout: #"{"type":"thread.started","thread_id":"\#(copyID)"}"# + "\n")
            let fixture = try makeLaunchUITestFixture(commandRunner: runner)
            let root = try makeProjectRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let transcript = root.appendingPathComponent("source.jsonl")
            let history = Data("source conversation history\n".utf8)
            try history.write(to: transcript)
            let record = ManagedAgentResumeRecord(agent: agent, nativeSessionID: UUID().uuidString, sessionFilePath: transcript.path, cwd: root.path, capturedAt: Date())
            fixture.sessionRuntimeStore.startSession(
                sessionID: "source-managed", agent: agent, panelID: fixture.panelID,
                windowID: fixture.windowID, workspaceID: fixture.workspaceID,
                codexStatusTrackingSource: .externallyReported,
                cwd: root.path, repoRoot: root.path, at: record.capturedAt
            )
            #expect(fixture.sessionRuntimeStore.confirmNativeSessionBinding(managedSessionID: "source-managed", panelID: fixture.panelID, record: record))
            #expect(fixture.store.send(.updateTerminalPanelResumeRecord(panelID: fixture.panelID, resumeRecord: record)))
            #expect(fixture.store.send(.createWorkspace(windowID: fixture.windowID, title: "Child", activate: true)))
            let childWorkspace = try #require(fixture.store.selectedWorkspace)
            let forkFolder = root.appendingPathComponent("Packages/toastty").path
            let result = try await fixture.service.launchAsync(
                profileID: agent.rawValue, workspaceID: childWorkspace.id,
                cwd: forkFolder,
                model: "requested-model", reasoningEffort: "high", initialPrompt: "Continue with the task",
                forkFromSessionID: "source-managed", additionalDirectories: [root.path]
            )
            #expect(result.sessionID != "source-managed")
            #expect(result.commandLine.contains("--model requested-model"))
            #expect(result.commandLine.contains("--add-dir"))
            #expect(result.commandLine.contains("TOASTTY_SESSION_ID="))
            if agent == .codex {
                // Codex 0.178 and later refuse a fork into another folder,
                // so the fork starts from a copy made in that folder first.
                let copy = try #require(runner.commands.first)
                #expect(runner.commands.count == 1)
                #expect(copy.executablePath == "/usr/bin/env")
                #expect(copy.arguments.first == "codex")
                #expect(Array(copy.arguments.prefix(2)) == ["codex", "exec"])
                #expect(Array(copy.arguments.suffix(6)) == [
                    "--skip-git-repo-check", "--json", "-C", forkFolder, "fork", record.nativeSessionID,
                ])
                // The copy runs no turn, so the model is not its option.
                #expect(copy.arguments.contains("--model") == false)
                #expect(copy.directory == forkFolder)
                #expect(copy.environment[ToasttyLaunchContextEnvironment.sessionIDKey] == nil)
                #expect(result.commandLine.contains("fork \(copyID) -C"))
                #expect(result.commandLine.contains(record.nativeSessionID) == false)
                #expect(result.commandLine.contains("model_reasoning_effort=\"high\""))
            } else {
                #expect(runner.commands.isEmpty)
                #expect(result.commandLine.contains("--resume \(transcript.path) --fork-session --system-prompt-snapshot off"))
                #expect(result.commandLine.contains("--effort high"))
            }
            #expect(fixture.sessionRuntimeStore.sessionRegistry.activeSession(sessionID: result.sessionID)?.parentSessionID == "source-managed")
            #expect(fixture.sessionRuntimeStore.sessionRegistry.activeSession(sessionID: "source-managed")?.panelID == fixture.panelID)
            #expect(fixture.terminalRouter.sentTextByPanelID[fixture.panelID] == nil)
            #expect(try Data(contentsOf: transcript) == history)
        }
    }

    /// When Codex does not make the copy, nothing reaches the terminal, no
    /// session starts, and the error carries Codex's own reason.
    @Test
    func codexForkStopsWithCodexReasonWhenTheCopyFails() async throws {
        let runner = RecordingCommandRunner(
            stdout: "",
            stderr: "Warning: -c/--config is deprecated\nError: Failed to fork session: no rollout found\n",
            termination: .exited(1)
        )
        let fixture = try makeLaunchUITestFixture(commandRunner: runner)
        let root = try makeProjectRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let transcript = root.appendingPathComponent("source.jsonl")
        try Data("history\n".utf8).write(to: transcript)
        let record = ManagedAgentResumeRecord(agent: .codex, nativeSessionID: UUID().uuidString, sessionFilePath: transcript.path, cwd: root.path, capturedAt: Date())
        fixture.sessionRuntimeStore.startSession(
            sessionID: "source-managed", agent: .codex, panelID: fixture.panelID,
            windowID: fixture.windowID, workspaceID: fixture.workspaceID,
            codexStatusTrackingSource: .externallyReported,
            cwd: root.path, repoRoot: root.path, at: record.capturedAt
        )
        #expect(fixture.sessionRuntimeStore.confirmNativeSessionBinding(managedSessionID: "source-managed", panelID: fixture.panelID, record: record))
        #expect(fixture.store.send(.updateTerminalPanelResumeRecord(panelID: fixture.panelID, resumeRecord: record)))
        #expect(fixture.store.send(.createWorkspace(windowID: fixture.windowID, title: "Child", activate: true)))
        let childWorkspace = try #require(fixture.store.selectedWorkspace)

        await #expect(throws: AgentLaunchError.codexConversationCopyFailed(message: "Error: Failed to fork session: no rollout found")) {
            try await fixture.service.launchAsync(
                profileID: "codex", workspaceID: childWorkspace.id, cwd: root.path,
                initialPrompt: "Continue", forkFromSessionID: "source-managed"
            )
        }
        #expect(runner.commands.count == 1)
        #expect(fixture.terminalRouter.sentTextByPanelID.isEmpty)
        #expect(fixture.sessionRuntimeStore.sessionRegistry.sessionsByID.values.filter(\.isActive).map(\.sessionID) == ["source-managed"])

        // The synchronous launch cannot run the copy, and says so.
        #expect(throws: AgentLaunchError.self) {
            try fixture.service.launch(
                profileID: "codex", workspaceID: childWorkspace.id, cwd: root.path,
                forkFromSessionID: "source-managed"
            )
        }
        #expect(runner.commands.count == 1)
    }

    /// A Codex coordinator starts with a larger `project_doc_max_bytes`, so
    /// it reads all of its instructions, and with its folder's policy as
    /// its developer instructions. A Claude coordinator's settings allow
    /// its outage approval. These are on the command only. A task agent's
    /// launch gets none of them.
    @Test
    func onlyACoordinatorStartsWithItsInstructionLimitPolicyAndApproval() async throws {
        let docLimit = "--config project_doc_max_bytes=\(CoordinatorFolder.codexProjectDocMaxBytes)"
        let allowEntry = AgentLaunchInstrumentation.claudeCoordinatorAutoModeAllowEntry
        for agent in [AgentKind.codex, .claude] {
            for isCoordinator in [true, false] {
                let fixture = try makeLaunchUITestFixture()
                let root = try makeProjectRoot()
                defer { try? FileManager.default.removeItem(at: root) }
                try Data(Self.outagePolicy.utf8).write(to: root.appendingPathComponent("policy.md"))
                let result = if isCoordinator {
                    try await fixture.service.launchCoordinator(
                        profileID: agent.rawValue, workspaceID: fixture.workspaceID, panelID: fixture.panelID,
                        cwd: root.path, environment: [:], model: nil, reasoningEffort: nil, resume: nil
                    )
                } else {
                    try await fixture.service.launchAsync(
                        profileID: agent.rawValue, workspaceID: fixture.workspaceID, panelID: fixture.panelID,
                        cwd: root.path
                    )
                }
                let label = "agent: \(agent.rawValue), isCoordinator: \(isCoordinator): \(result.commandLine)"
                let isCodexCoordinator = agent == .codex && isCoordinator
                #expect(result.commandLine.contains(docLimit) == isCodexCoordinator, "\(label)")
                #expect(result.commandLine.contains("--config 'developer_instructions=\"") == isCodexCoordinator, "\(label)")
                #expect(result.commandLine.contains(Self.outagePolicyRule) == isCodexCoordinator, "\(label)")
                if agent == .claude {
                    #expect(try claudeAutoModeAllowList(inCommand: result.commandLine).contains(allowEntry) == isCoordinator, "\(label)")
                }
            }
        }
    }

    static let outagePolicyRule = "- Outage: api.example.com may take one recovery step."
    static let outagePolicy = "# Coordinator policy\n\n## Unblocking\n\(outagePolicyRule)\n"

    /// The coordinator's Resume, after its terminal agent ended by itself:
    /// the profile's command goes on with the ended conversation, with the
    /// agent's own resume arguments, and a Codex coordinator still reads
    /// all of its instructions and gets the policy, when the folder has
    /// one. A Claude coordinator keeps its outage approval. A profile of
    /// another agent cannot resume.
    @Test
    func aCoordinatorResumeTypesTheAgentsResumeCommand() async throws {
        let docLimit = "--config project_doc_max_bytes=\(CoordinatorFolder.codexProjectDocMaxBytes)"
        let cases: [(agent: AgentKind, hasPolicy: Bool)] = [(.codex, true), (.codex, false), (.claude, true)]
        for (agent, hasPolicy) in cases {
            let fixture = try makeLaunchUITestFixture()
            let root = try makeProjectRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            if hasPolicy {
                try Data(Self.outagePolicy.utf8).write(to: root.appendingPathComponent("policy.md"))
            }
            let nativeID = UUID().uuidString
            let record = ManagedAgentResumeRecord(
                agent: agent, nativeSessionID: nativeID, sessionFilePath: root.appendingPathComponent("t.jsonl").path,
                cwd: root.path, capturedAt: Date()
            )
            let result = try await fixture.service.launchCoordinator(
                profileID: agent.rawValue, workspaceID: fixture.workspaceID, panelID: fixture.panelID,
                cwd: root.path, environment: [:], model: nil, reasoningEffort: nil, resume: record
            )
            let resumeArguments = agent == .codex ? "resume \(nativeID)" : "--resume \(nativeID)"
            #expect(result.commandLine.contains(resumeArguments), "\(result.commandLine)")
            #expect(result.commandLine.contains(docLimit) == (agent == .codex), "\(result.commandLine)")
            #expect(result.commandLine.contains(Self.outagePolicyRule) == (agent == .codex && hasPolicy), "\(result.commandLine)")
            #expect(result.commandLine.contains("developer_instructions=") == (agent == .codex && hasPolicy), "\(result.commandLine)")
            if agent == .claude {
                #expect(try claudeAutoModeAllowList(inCommand: result.commandLine)
                    .contains(AgentLaunchInstrumentation.claudeCoordinatorAutoModeAllowEntry))
            }

            let other = try makeLaunchUITestFixture()
            await #expect(throws: AgentLaunchError.self) {
                try await other.service.launchCoordinator(
                    profileID: (agent == .codex ? AgentKind.claude : .codex).rawValue,
                    workspaceID: other.workspaceID, panelID: other.panelID,
                    cwd: root.path, environment: [:], model: nil, reasoningEffort: nil, resume: record
                )
            }
        }
    }

    /// The coordinator's direct session runs Claude Code as Toastty's own
    /// process. Its settings allow the outage approval, at a start and at a
    /// resume, as the settings of a coordinator in a terminal do.
    @Test
    func aCoordinatorDirectSessionPlanAllowsTheOutageApproval() async throws {
        for resumeNativeSessionID in [nil, UUID().uuidString.lowercased()] {
            let fixture = try makeLaunchUITestFixture()
            let root = try makeProjectRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let plan = try await fixture.service.planCoordinatorLaunch(
                profileID: AgentKind.claude.rawValue, workspaceID: fixture.workspaceID, panelID: fixture.panelID,
                cwd: root.path, environment: [:], model: nil, reasoningEffort: nil,
                resumeNativeSessionID: resumeNativeSessionID, scopedWorkspaceIDs: nil
            )
            defer { fixture.service.discardManagedLaunch(sessionID: plan.sessionID) }
            #expect(plan.argv.contains("--resume") == (resumeNativeSessionID != nil), "\(plan.argv)")
            #expect(try claudeAutoModeAllowList(inCommand: plan.argv.joined(separator: " "))
                .contains(AgentLaunchInstrumentation.claudeCoordinatorAutoModeAllowEntry))
        }
    }

    @Test
    func forksFailClosedForUnconfirmedStaleMissingAndMismatchedSources() async throws {
        for failure in ["inactive", "unconfirmed", "stale", "missing-file", "provider", "same-panel", "missing-cwd", "initial-commands"] {
            let runner = RecordingCommandRunner(stdout: "")
            let fixture = try makeLaunchUITestFixture(commandRunner: runner)
            let root = try makeProjectRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let transcript = root.appendingPathComponent("source.jsonl")
            if failure != "missing-file" { try Data("history".utf8).write(to: transcript) }
            let start = Date()
            let record = ManagedAgentResumeRecord(agent: .codex, nativeSessionID: UUID().uuidString, sessionFilePath: transcript.path, cwd: root.path, capturedAt: failure == "stale" ? start.addingTimeInterval(-10) : start)
            if failure != "inactive" {
                fixture.sessionRuntimeStore.startSession(sessionID: "source", agent: .codex, panelID: fixture.panelID, windowID: fixture.windowID, workspaceID: fixture.workspaceID, codexStatusTrackingSource: .externallyReported, cwd: root.path, repoRoot: root.path, at: start)
                #expect(fixture.store.send(.updateTerminalPanelResumeRecord(panelID: fixture.panelID, resumeRecord: record)))
                if failure != "unconfirmed" {
                    #expect(fixture.sessionRuntimeStore.confirmNativeSessionBinding(managedSessionID: "source", panelID: fixture.panelID, record: record))
                }
            }
            if failure != "same-panel" {
                #expect(fixture.store.send(.createWorkspace(windowID: fixture.windowID, title: "Child", activate: true)))
            }
            await #expect(throws: (any Error).self) {
                _ = try await fixture.service.launchAsync(
                    profileID: failure == "provider" ? "claude" : "codex",
                    cwd: failure == "missing-cwd" ? nil : root.path,
                    initialCommands: failure == "initial-commands" ? ["cd /tmp"] : [],
                    forkFromSessionID: "source"
                )
            }
            // A source that fails these checks is never copied.
            #expect(runner.commands.isEmpty)
            #expect(fixture.terminalRouter.sentTextByPanelID.isEmpty)
            #expect(fixture.sessionRuntimeStore.sessionRegistry.sessionsByID.count == (failure == "inactive" ? 0 : 1))
        }
    }

    @Test
    func defaultCLIExecutablePathPrefersBundledHelperCLIOverOtherFallbacks() throws {
        let fixture = try makeCLIResolutionFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }

        try makeExecutableFile(at: fixture.bundledHelperCLIURL)
        try makeExecutableFile(at: fixture.legacyBundledCLIURL)
        try makeExecutableFile(at: fixture.siblingCLIURL)

        let resolvedPath = AgentLaunchService.resolvedDefaultCLIExecutablePath(
            fileManager: .default,
            bundleURL: fixture.bundleURL,
            executableURL: fixture.executableURL
        )

        #expect(resolvedPath == fixture.bundledHelperCLIURL.path)
    }

    @Test
    func defaultCLIExecutablePathFallsBackToLegacyBundledCLIWhenHelperCopyIsMissing() throws {
        let fixture = try makeCLIResolutionFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }

        try makeExecutableFile(at: fixture.legacyBundledCLIURL)
        try makeExecutableFile(at: fixture.siblingCLIURL)

        let resolvedPath = AgentLaunchService.resolvedDefaultCLIExecutablePath(
            fileManager: .default,
            bundleURL: fixture.bundleURL,
            executableURL: fixture.executableURL
        )

        #expect(resolvedPath == fixture.legacyBundledCLIURL.path)
    }

    @Test
    func defaultCLIExecutablePathFallsBackToSiblingCLIWhenBundleCopyIsMissing() throws {
        let fixture = try makeCLIResolutionFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }

        try makeExecutableFile(at: fixture.siblingCLIURL)

        let resolvedPath = AgentLaunchService.resolvedDefaultCLIExecutablePath(
            fileManager: .default,
            bundleURL: fixture.bundleURL,
            executableURL: fixture.executableURL
        )

        #expect(resolvedPath == fixture.siblingCLIURL.path)
    }

    @Test
    func defaultCLIExecutablePathDoesNotMistakeAppExecutableForLegacyCLI() throws {
        let fixture = try makeCLIResolutionFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }

        try makeExecutableFile(at: fixture.executableURL)
        try makeExecutableFile(at: fixture.siblingCLIURL)

        let resolvedPath = AgentLaunchService.resolvedDefaultCLIExecutablePath(
            fileManager: .default,
            bundleURL: fixture.bundleURL,
            executableURL: fixture.executableURL
        )

        #expect(resolvedPath == fixture.siblingCLIURL.path)
    }

    @Test
    func defaultCLIExecutablePathSkipsNonExecutableBundledHelper() throws {
        let fixture = try makeCLIResolutionFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }

        try makeFile(at: fixture.bundledHelperCLIURL, executable: false)
        try makeExecutableFile(at: fixture.siblingCLIURL)

        let resolvedPath = AgentLaunchService.resolvedDefaultCLIExecutablePath(
            fileManager: .default,
            bundleURL: fixture.bundleURL,
            executableURL: fixture.executableURL
        )

        #expect(resolvedPath == fixture.siblingCLIURL.path)
    }

    @Test
    func defaultAgentShimExecutablePathPrefersBundledHelperCopy() throws {
        let fixture = try makeCLIResolutionFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }

        try makeExecutableFile(at: fixture.bundledHelperAgentShimURL)
        try makeExecutableFile(at: fixture.siblingAgentShimURL)

        let resolvedPath = ToasttyBundledExecutableLocator.resolvedAgentShimExecutablePath(
            fileManager: .default,
            bundleURL: fixture.bundleURL,
            executableURL: fixture.executableURL
        )

        #expect(resolvedPath == fixture.bundledHelperAgentShimURL.path)
    }

    @Test
    func defaultAgentShimExecutablePathFallsBackToUnderscoredSiblingBuildProduct() throws {
        let fixture = try makeCLIResolutionFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }

        try makeExecutableFile(at: fixture.siblingAgentShimURL)

        let resolvedPath = ToasttyBundledExecutableLocator.resolvedAgentShimExecutablePath(
            fileManager: .default,
            bundleURL: fixture.bundleURL,
            executableURL: fixture.executableURL
        )

        #expect(resolvedPath == fixture.siblingAgentShimURL.path)
    }

    @Test
    func codexStatusHookPreflightRequiresSetupForMissingOrStaleCodexHooks() {
        let missingStatus = codexHookInstallStatus(state: .notInstalled)
        let staleStatus = codexHookInstallStatus(state: .needsUpdate)

        #expect(
            CodexStatusHookLaunchPreflightResolver.state(
                profileID: "codex",
                installationStatus: missingStatus
            ) == .needsSetup(missingStatus)
        )
        #expect(
            CodexStatusHookLaunchPreflightResolver.state(
                profileID: "codex",
                installationStatus: staleStatus
            ) == .needsSetup(staleStatus)
        )
    }

    @Test
    func codexStatusHookPreflightAllowsInstalledCodexHooksAndNonCodexLaunches() {
        let installedStatus = codexHookInstallStatus(state: .installed)
        let missingStatus = codexHookInstallStatus(state: .notInstalled)

        #expect(
            CodexStatusHookLaunchPreflightResolver.state(
                profileID: "codex",
                installationStatus: installedStatus
            ) == .ready
        )
        #expect(
            CodexStatusHookLaunchPreflightResolver.state(
                profileID: "claude",
                installationStatus: missingStatus
            ) == .ready
        )
    }

    @Test
    func codexStatusHookPreflightAllowsAutomaticallyMaintainableCodexHooks() {
        let maintenanceStatus = codexHookInstallStatus(
            state: .needsUpdate,
            setupRequirement: .automaticMaintenance
        )

        #expect(
            CodexStatusHookLaunchPreflightResolver.state(
                profileID: "codex",
                installationStatus: maintenanceStatus
            ) == .ready
        )
    }

    @Test
    func codexStatusHookPreflightAllowsRestoredCodexLaunches() {
        let missingStatus = codexHookInstallStatus(state: .notInstalled)

        #expect(
            CodexStatusHookLaunchPreflightResolver.state(
                profileID: "codex",
                launchReason: .restore,
                installationStatus: missingStatus
            ) == .ready
        )
    }

    @Test
    func agentLaunchUICancelCodexHooksWarningDoesNotLaunch() throws {
        let fixture = try makeLaunchUITestFixture()
        let missingStatus = codexHookInstallStatus(state: .notInstalled)
        var observedWarningState: CodexStatusHookLaunchPreflightState?
        var observedCanOpenSetup: Bool?
        var didInstallHooks = false

        let launched = AgentLaunchUI.launch(
            profileID: "codex",
            workspaceID: fixture.workspaceID,
            originWindowID: fixture.windowID,
            agentLaunchService: fixture.service,
            codexStatusHooksPreflightProvider: { profileID in
                #expect(profileID == "codex")
                return .needsSetup(missingStatus)
            },
            codexStatusHooksWarningPresenter: { state, canOpenSetup in
                observedWarningState = state
                observedCanOpenSetup = canOpenSetup
                return .cancel
            },
            codexStatusHooksInstallAction: {
                didInstallHooks = true
            }
        )

        #expect(launched == false)
        #expect(observedWarningState == .needsSetup(missingStatus))
        #expect(observedCanOpenSetup == true)
        #expect(didInstallHooks == false)
        #expect(fixture.terminalRouter.sentTextByPanelID.isEmpty)
        #expect(fixture.sessionRuntimeStore.sessionRegistry.sessionsByID.isEmpty)
    }

    @Test
    func agentLaunchUISetUpHooksInstallsAndLaunches() async throws {
        let fixture = try makeLaunchUITestFixture()
        let missingStatus = codexHookInstallStatus(state: .notInstalled)
        var didInstallHooks = false

        let launched = AgentLaunchUI.launch(
            profileID: "codex",
            workspaceID: fixture.workspaceID,
            originWindowID: fixture.windowID,
            agentLaunchService: fixture.service,
            codexStatusHooksPreflightProvider: { _ in .needsSetup(missingStatus) },
            codexStatusHooksWarningPresenter: { _, _ in .setUpHooks },
            codexStatusHooksInstallAction: {
                didInstallHooks = true
            }
        )

        #expect(launched)
        #expect(didInstallHooks)
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while fixture.terminalRouter.sentTextByPanelID[fixture.panelID] == nil,
              ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(fixture.terminalRouter.sentTextByPanelID[fixture.panelID] != nil)
        #expect(fixture.sessionRuntimeStore.sessionRegistry.sessionsByID.count == 1)
    }

    @Test
    func agentLaunchUISetUpHooksReportsInstallFailureWithoutLaunching() throws {
        let fixture = try makeLaunchUITestFixture()
        let missingStatus = codexHookInstallStatus(state: .notInstalled)
        var presentedError: String?

        let launched = AgentLaunchUI.launch(
            profileID: "codex",
            workspaceID: fixture.workspaceID,
            originWindowID: fixture.windowID,
            agentLaunchService: fixture.service,
            codexStatusHooksPreflightProvider: { _ in .needsSetup(missingStatus) },
            codexStatusHooksWarningPresenter: { _, _ in .setUpHooks },
            codexStatusHooksInstallAction: {
                throw NSError(
                    domain: "AgentLaunchServiceTests",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Hooks file is read-only"]
                )
            },
            codexStatusHooksInstallErrorPresenter: { error in
                presentedError = error.localizedDescription
            }
        )

        #expect(launched == false)
        #expect(presentedError == "Hooks file is read-only")
        #expect(fixture.terminalRouter.sentTextByPanelID.isEmpty)
        #expect(fixture.sessionRuntimeStore.sessionRegistry.sessionsByID.isEmpty)
    }

    @Test
    func agentLaunchUIRunAnywayBypassesCodexHooksWarningAndLaunches() async throws {
        let fixture = try makeLaunchUITestFixture()
        let missingStatus = codexHookInstallStatus(state: .notInstalled)

        let launched = AgentLaunchUI.launch(
            profileID: "codex",
            workspaceID: fixture.workspaceID,
            originWindowID: fixture.windowID,
            agentLaunchService: fixture.service,
            codexStatusHooksPreflightProvider: { _ in .needsSetup(missingStatus) },
            codexStatusHooksWarningPresenter: { _, _ in .runAnyway },
            codexStatusHooksInstallAction: {
                Issue.record("Run Anyway should not install hooks")
            }
        )

        #expect(launched)
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while fixture.terminalRouter.sentTextByPanelID[fixture.panelID] == nil,
              ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(fixture.terminalRouter.sentTextByPanelID[fixture.panelID] != nil)
        #expect(fixture.sessionRuntimeStore.sessionRegistry.sessionsByID.count == 1)
    }

    @Test
    func launchInjectsToasttyContextAndStartsSession() throws {
        let store = AppStore(persistTerminalFontPreference: false)
        let sessionRuntimeStore = SessionRuntimeStore()
        sessionRuntimeStore.bind(store: store)
        let terminalRouter = TestTerminalCommandRouter()
        terminalRouter.defaultPromptState = .idleAtPrompt
        let agentCatalogProvider = TestAgentCatalogProvider()

        let workspace = try #require(store.selectedWorkspace)
        let panelID = try #require(workspace.focusedPanelID)
        let projectRoot = try makeProjectRoot()
        let cwd = projectRoot.appendingPathComponent("Packages/toastty", isDirectory: true).path
        _ = store.send(.updateTerminalPanelMetadata(panelID: panelID, title: nil, cwd: cwd))

        let service = AgentLaunchService(
            store: store,
            terminalCommandRouter: terminalRouter,
            sessionRuntimeStore: sessionRuntimeStore,
            agentCatalogProvider: agentCatalogProvider,
            nowProvider: { Date(timeIntervalSince1970: 1_700_000_000) },
            cliExecutablePathProvider: { "/bin/sh" },
            socketPathProvider: { "/tmp/toastty-tests.sock" },
            codexStatusTrackingSourceProvider: { .sessionLogFallback(reason: "test") },
            codexSkillsResolver: ImmediateCodexManagedLaunchSkillsResolver()
        )

        let result = try service.launch(profileID: "codex")
        let activeSession = try #require(sessionRuntimeStore.sessionRegistry.activeSession(sessionID: result.sessionID))

        #expect(result.agent == .codex)
        #expect(result.displayName == "Codex")
        #expect(result.panelID == panelID)
        #expect(result.cwd == cwd)
        #expect(result.repoRoot == projectRoot.path)
        #expect(activeSession.panelID == panelID)
        #expect(activeSession.cwd == cwd)
        #expect(activeSession.repoRoot == projectRoot.path)
        #expect(activeSession.usesSessionStatusNotifications)
        #expect(activeSession.status == SessionStatus(kind: .idle, summary: "Waiting", detail: "Ready for prompt"))

        let injectedCommand = try #require(terminalRouter.sentTextByPanelID[panelID])
        #expect(terminalRouter.focusPolicyByPanelID[panelID] == .focusTarget)
        #expect(injectedCommand.contains("TOASTTY_SESSION_ID=\(result.sessionID)"))
        #expect(injectedCommand.contains("TOASTTY_PANEL_ID=\(panelID.uuidString)"))
        #expect(injectedCommand.contains("TOASTTY_SOCKET_PATH=/tmp/toastty-tests.sock"))
        #expect(injectedCommand.contains("TOASTTY_CLI_PATH=/bin/sh"))
        #expect(injectedCommand.contains("TOASTTY_CWD=\(cwd)"))
        #expect(injectedCommand.contains("TOASTTY_REPO_ROOT=\(projectRoot.path)"))
        #expect(injectedCommand.contains("TOASTTY_MANAGED_AGENT_SHIM_BYPASS=1"))
        #expect(injectedCommand.contains("CODEX_TUI_RECORD_SESSION=1"))
        #expect(injectedCommand.contains("CODEX_TUI_DISABLE_KEYBOARD_ENHANCEMENT=0"))
        #expect(injectedCommand.contains("CODEX_TUI_SESSION_LOG_PATH="))
        #expect(injectedCommand.contains("codex -c "))
        #expect(injectedCommand.contains("notify=[\"/bin/sh\",\""))
        #expect(injectedCommand.contains("codex-notify.sh"))
        #expect(injectedCommand.contains("\\/") == false)
        #expect(injectedCommand.contains(" agent run ") == false)
        #expect(injectedCommand.hasPrefix("exec ") == false)
        #expect(injectedCommand.hasSuffix("\n"))
    }

    @Test
    func launchUsesRestoredLaunchWorkingDirectoryWhenLiveCWDIsEmpty() throws {
        let restoredCWD = try makeProjectRoot().path
        let restoredState = try makeStateWithFocusedTerminal(
            TerminalPanelState(
                title: "Terminal 1",
                shell: "zsh",
                cwd: "",
                launchWorkingDirectory: restoredCWD
            )
        )
        let store = AppStore(state: restoredState.state, persistTerminalFontPreference: false)
        let sessionRuntimeStore = SessionRuntimeStore()
        sessionRuntimeStore.bind(store: store)
        let terminalRouter = TestTerminalCommandRouter()
        terminalRouter.defaultPromptState = .idleAtPrompt
        let observerRegistry = SpyNativeSessionObserverRegistry()
        let agentCatalogProvider = TestAgentCatalogProvider()

        let service = AgentLaunchService(
            store: store,
            terminalCommandRouter: terminalRouter,
            sessionRuntimeStore: sessionRuntimeStore,
            agentCatalogProvider: agentCatalogProvider,
            nowProvider: { Date(timeIntervalSince1970: 1_700_000_000) },
            cliExecutablePathProvider: { "/bin/sh" },
            socketPathProvider: { "/tmp/toastty-tests.sock" },
            codexStatusTrackingSourceProvider: { .sessionLogFallback(reason: "test") },
            nativeSessionObserverRegistry: observerRegistry
        )

        let result = try service.launch(profileID: "codex")
        let activeSession = try #require(sessionRuntimeStore.sessionRegistry.activeSession(sessionID: result.sessionID))
        let observation = try #require(observerRegistry.startedObservations.first)
        let injectedCommand = try #require(terminalRouter.sentTextByPanelID[restoredState.panelID])

        #expect(result.panelID == restoredState.panelID)
        #expect(result.cwd == restoredCWD)
        #expect(result.repoRoot == restoredCWD)
        #expect(activeSession.cwd == restoredCWD)
        #expect(activeSession.repoRoot == restoredCWD)
        #expect(observation.cwd == restoredCWD)
        #expect(observation.panelID == restoredState.panelID)
        #expect(injectedCommand.contains("TOASTTY_CWD=\(restoredCWD)"))
        #expect(injectedCommand.contains("TOASTTY_REPO_ROOT=\(restoredCWD)"))
    }

    @Test
    func launchRejectsBusyPanels() throws {
        let store = AppStore(persistTerminalFontPreference: false)
        let sessionRuntimeStore = SessionRuntimeStore()
        sessionRuntimeStore.bind(store: store)
        let terminalRouter = TestTerminalCommandRouter()
        terminalRouter.defaultPromptState = .busy
        let agentCatalogProvider = TestAgentCatalogProvider()

        let service = AgentLaunchService(
            store: store,
            terminalCommandRouter: terminalRouter,
            sessionRuntimeStore: sessionRuntimeStore,
            agentCatalogProvider: agentCatalogProvider,
            cliExecutablePathProvider: { "/bin/sh" },
            socketPathProvider: { "/tmp/toastty-tests.sock" },
            codexStatusTrackingSourceProvider: { .sessionLogFallback(reason: "test") }
        )

        #expect(throws: AgentLaunchError.panelBusy(runningCommand: nil)) {
            try service.launch(profileID: "claude")
        }
    }

    @Test
    func injectedSkillsManagersAreForwardedToLaunchPlannerAndResolver() throws {
        let store = AppStore(persistTerminalFontPreference: false)
        let sessionRuntimeStore = SessionRuntimeStore()
        sessionRuntimeStore.bind(store: store)
        let terminalRouter = TestTerminalCommandRouter()
        terminalRouter.defaultPromptState = .idleAtPrompt
        let agentCatalogProvider = TestAgentCatalogProvider()
        let codexSkillsManager = CodexSkillsManager()
        let claudeSkillsBundleManager = RecordingClaudeSkillsBundleManager()
        let userSkillsHomeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("toastty-service-user-skills-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: userSkillsHomeURL) }
        let userSkillCatalog = ToasttyUserSkillCatalog(
            runtimePaths: .resolve(
                homeDirectoryPath: userSkillsHomeURL.appendingPathComponent("real-home").path,
                environment: [
                    "TOASTTY_RUNTIME_HOME": userSkillsHomeURL
                        .appendingPathComponent("runtime-home").path,
                    // Hermetic override: user skills follow the real home by
                    // default, so the fixture redirects the source explicitly.
                    "TOASTTY_USER_SKILLS_ROOT": userSkillsHomeURL
                        .appendingPathComponent("runtime-home/skills").path,
                ]
            )
        )
        let packageURL = userSkillsHomeURL.appendingPathComponent(
            "runtime-home/skills/alpha-skill",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: packageURL, withIntermediateDirectories: true)
        try "---\nname: alpha-skill\ndescription: Test skill.\n---\n".write(
            to: packageURL.appendingPathComponent("SKILL.md"),
            atomically: true,
            encoding: .utf8
        )
        let snapshot = try #require(try userSkillCatalog.refreshUserSkills())

        let service = AgentLaunchService(
            store: store,
            terminalCommandRouter: terminalRouter,
            sessionRuntimeStore: sessionRuntimeStore,
            agentCatalogProvider: agentCatalogProvider,
            codexSkillsManager: codexSkillsManager,
            claudeSkillsBundleManager: claudeSkillsBundleManager,
            userSkillCatalog: userSkillCatalog,
            cliExecutablePathProvider: { "/bin/sh" },
            socketPathProvider: { "/tmp/toastty-tests.sock" },
            codexStatusTrackingSourceProvider: { .sessionLogFallback(reason: "test") }
        )

        // The service exposes the exact injected instances (the skills sheet
        // is wired from these), and the launch-path resolver wraps the same
        // Codex manager instance.
        #expect(service.codexSkillsManager === codexSkillsManager)
        #expect(service.claudeSkillsBundleManager === claudeSkillsBundleManager)
        #expect(service.userSkillCatalog === userSkillCatalog)
        let resolver = try #require(
            service.codexSkillsResolver as? CodexManagedLaunchSkillsResolver
        )
        #expect(resolver.manager === codexSkillsManager)

        // The managed-launch planner consults the injected Claude manager and
        // the injected user skill catalog: the synchronous launch reuses the
        // catalog's existing snapshot for the second --plugin-dir.
        let result = try service.launch(profileID: "claude")
        #expect(claudeSkillsBundleManager.existingVerifiedConfigurationCallCount == 1)
        // Path form may differ (/var vs /private/var); the content-addressed
        // segment identifies the shared catalog's snapshot unambiguously.
        #expect(result.commandLine.contains(
            "\(snapshot.sourceDigest)/marketplace/plugins/toastty-user"
        ))
    }

    @Test
    func profileNotFoundErrorListsAvailableProfiles() throws {
        let store = AppStore(persistTerminalFontPreference: false)
        let sessionRuntimeStore = SessionRuntimeStore()
        sessionRuntimeStore.bind(store: store)
        let terminalRouter = TestTerminalCommandRouter()
        terminalRouter.defaultPromptState = .idleAtPrompt
        let agentCatalogProvider = TestAgentCatalogProvider(
            profiles: [
                AgentProfile(id: "codex", displayName: "Codex", argv: ["codex"]),
                AgentProfile(id: "claude", displayName: "Claude Code", argv: ["claude"]),
                AgentProfile(id: "pi", displayName: "Pi", argv: ["pi"]),
            ]
        )
        let service = AgentLaunchService(
            store: store,
            terminalCommandRouter: terminalRouter,
            sessionRuntimeStore: sessionRuntimeStore,
            agentCatalogProvider: agentCatalogProvider,
            cliExecutablePathProvider: { "/bin/sh" },
            socketPathProvider: { "/tmp/toastty-tests.sock" },
            codexStatusTrackingSourceProvider: { .sessionLogFallback(reason: "test") }
        )

        do {
            _ = try service.launch(profileID: "missing")
            Issue.record("Expected profileNotFound")
        } catch let error as AgentLaunchError {
            #expect(
                error.errorDescription ==
                    "Toastty could not find an agent profile named 'missing' in ~/.toastty/agents.toml. Available profiles: codex, claude, pi."
            )
        } catch {
            Issue.record("Expected AgentLaunchError, got \(error)")
        }
    }

    @Test
    func launchCancelsNativeSessionObservationWhenSendTextFails() throws {
        let store = AppStore(persistTerminalFontPreference: false)
        let sessionRuntimeStore = SessionRuntimeStore()
        sessionRuntimeStore.bind(store: store)
        let terminalRouter = TestTerminalCommandRouter()
        terminalRouter.defaultPromptState = .idleAtPrompt
        terminalRouter.sendSucceeds = false
        let observerRegistry = SpyNativeSessionObserverRegistry()
        let agentCatalogProvider = TestAgentCatalogProvider()

        let workspace = try #require(store.selectedWorkspace)
        let panelID = try #require(workspace.focusedPanelID)
        _ = store.send(.updateTerminalPanelMetadata(panelID: panelID, title: nil, cwd: "/tmp/repo"))

        let service = AgentLaunchService(
            store: store,
            terminalCommandRouter: terminalRouter,
            sessionRuntimeStore: sessionRuntimeStore,
            agentCatalogProvider: agentCatalogProvider,
            cliExecutablePathProvider: { "/bin/sh" },
            socketPathProvider: { "/tmp/toastty-tests.sock" },
            codexStatusTrackingSourceProvider: { .sessionLogFallback(reason: "test") },
            nativeSessionObserverRegistry: observerRegistry
        )

        #expect(throws: AgentLaunchError.terminalUnavailable(panelID: panelID)) {
            try service.launch(profileID: "codex")
        }

        let startedSessionID = try #require(observerRegistry.startedObservations.first?.managedSessionID)
        #expect(observerRegistry.cancelledSessionIDs == [startedSessionID])
        #expect(sessionRuntimeStore.sessionRegistry.activeSession(sessionID: startedSessionID) == nil)
        #expect(sessionRuntimeStore.sessionRegistry.activeSession(for: panelID) == nil)
        #expect(sessionRuntimeStore.sessionRegistry.activeSessionIDByPanelID[panelID] == nil)
        #expect(sessionRuntimeStore.sessionRegistry.sessionsByID[startedSessionID]?.stoppedAt != nil)
        #expect(terminalRouter.sendAttemptsByPanelID[panelID] == 1)
    }

    @Test
    func prepareManagedLaunchSkipsBusyPanelValidationForTypedLaunches() throws {
        let store = AppStore(persistTerminalFontPreference: false)
        let sessionRuntimeStore = SessionRuntimeStore()
        sessionRuntimeStore.bind(store: store)
        let terminalRouter = TestTerminalCommandRouter()
        terminalRouter.defaultPromptState = .busy
        let agentCatalogProvider = TestAgentCatalogProvider()

        let workspace = try #require(store.selectedWorkspace)
        let panelID = try #require(workspace.focusedPanelID)
        let service = AgentLaunchService(
            store: store,
            terminalCommandRouter: terminalRouter,
            sessionRuntimeStore: sessionRuntimeStore,
            agentCatalogProvider: agentCatalogProvider,
            cliExecutablePathProvider: { "/bin/sh" },
            socketPathProvider: { "/tmp/toastty-tests.sock" },
            codexStatusTrackingSourceProvider: { .sessionLogFallback(reason: "test") }
        )

        let plan = try service.prepareManagedLaunch(
            ManagedAgentLaunchRequest(
                agent: .codex,
                panelID: panelID,
                argv: ["codex"],
                cwd: "/tmp/repo"
            )
        )

        #expect(plan.agent == .codex)
        #expect(plan.panelID == panelID)
        #expect(plan.environment["TOASTTY_SESSION_ID"] == plan.sessionID)
        #expect(plan.environment["TOASTTY_PANEL_ID"] == panelID.uuidString)
        #expect(plan.environment["CODEX_TUI_DISABLE_KEYBOARD_ENHANCEMENT"] == "0")
    }

    // The fixture cwd is a literal /tmp path; a host with /tmp/.git makes it
    // resolve a repository root.
    @Test(.disabled(if: FileManager.default.fileExists(atPath: "/tmp/.git")))
    func launchQuotesDirectLaunchEnvironmentAndArgv() throws {
        let store = AppStore(persistTerminalFontPreference: false)
        let sessionRuntimeStore = SessionRuntimeStore()
        sessionRuntimeStore.bind(store: store)
        let terminalRouter = TestTerminalCommandRouter()
        terminalRouter.defaultPromptState = .idleAtPrompt
        let agentCatalogProvider = TestAgentCatalogProvider(
            profiles: [
                AgentProfile(
                    id: "claude",
                    displayName: "Claude Code",
                    argv: [
                        "/Applications/Claude Code.app/Contents/MacOS/cc",
                        "--append-system-prompt=review only"
                    ]
                )
            ]
        )
        let workspace = try #require(store.selectedWorkspace)
        let panelID = try #require(workspace.focusedPanelID)
        _ = store.send(
            .updateTerminalPanelMetadata(
                panelID: panelID,
                title: nil,
                cwd: "/tmp/toastty project/src"
            )
        )

        let service = AgentLaunchService(
            store: store,
            terminalCommandRouter: terminalRouter,
            sessionRuntimeStore: sessionRuntimeStore,
            agentCatalogProvider: agentCatalogProvider,
            cliExecutablePathProvider: { "/bin/sh" },
            socketPathProvider: { "/tmp/toastty sockets/test.sock" }
        )

        _ = try service.launch(profileID: "claude")

        let injectedCommand = try #require(terminalRouter.sentTextByPanelID[panelID])
        #expect(injectedCommand.contains("TOASTTY_SOCKET_PATH='/tmp/toastty sockets/test.sock'"))
        #expect(injectedCommand.contains("TOASTTY_CWD='/tmp/toastty project/src'"))
        #expect(injectedCommand.contains("TOASTTY_REPO_ROOT=") == false)
        #expect(injectedCommand.contains("'/Applications/Claude Code.app/Contents/MacOS/cc' --settings "))
        #expect(injectedCommand.contains("'--append-system-prompt=review only'"))
    }

    @Test
    func launchThreadsParentSessionIDIntoStartedSession() throws {
        let store = AppStore(persistTerminalFontPreference: false)
        let sessionRuntimeStore = SessionRuntimeStore()
        sessionRuntimeStore.bind(store: store)
        let terminalRouter = TestTerminalCommandRouter()
        terminalRouter.defaultPromptState = .idleAtPrompt
        let workspace = try #require(store.selectedWorkspace)
        let panelID = try #require(workspace.focusedPanelID)
        let windowID = try #require(store.state.windows.first?.id)
        let parentSessionID = "parent-live"
        sessionRuntimeStore.startSession(
            sessionID: parentSessionID,
            agent: .claude,
            panelID: panelID,
            windowID: windowID,
            workspaceID: workspace.id,
            codexStatusTrackingSource: .externallyReported,
            cwd: "/tmp/repo",
            repoRoot: "/tmp/repo",
            at: Date(timeIntervalSince1970: 1_000)
        )
        let service = AgentLaunchService(
            store: store,
            terminalCommandRouter: terminalRouter,
            sessionRuntimeStore: sessionRuntimeStore,
            agentCatalogProvider: TestAgentCatalogProvider(),
            cliExecutablePathProvider: { "/bin/sh" },
            socketPathProvider: { "/tmp/toastty-tests.sock" }
        )

        let result = try service.launch(
            profileID: "codex",
            parentSessionID: parentSessionID
        )

        #expect(sessionRuntimeStore.sessionRegistry.sessionsByID[result.sessionID]?.parentSessionID == parentSessionID)
    }

    @Test
    func launchUsesImplicitBuiltInProfileWhenCatalogIsEmpty() throws {
        let store = AppStore(persistTerminalFontPreference: false)
        let sessionRuntimeStore = SessionRuntimeStore()
        sessionRuntimeStore.bind(store: store)
        let terminalRouter = TestTerminalCommandRouter()
        terminalRouter.defaultPromptState = .idleAtPrompt
        let service = AgentLaunchService(
            store: store,
            terminalCommandRouter: terminalRouter,
            sessionRuntimeStore: sessionRuntimeStore,
            agentCatalogProvider: TestAgentCatalogProvider(profiles: []),
            cliExecutablePathProvider: { "/bin/sh" },
            socketPathProvider: { "/tmp/toastty-tests.sock" },
            codexStatusTrackingSourceProvider: { .hooks }
        )

        let result = try service.launch(profileID: "codex", initialPrompt: "/work-on POP-1234")
        let command = try #require(terminalRouter.sentTextByPanelID[result.panelID])

        #expect(result.agent == .codex)
        #expect(result.displayName == "Codex")
        #expect(command.contains("codex '/work-on POP-1234'"))
    }

    @Test(arguments: ["continue", "login", "review"])
    func launchDelimitsSingleWordCodexInitialPromptsWithEndOfOptionsMarker(prompt: String) throws {
        let store = AppStore(persistTerminalFontPreference: false)
        let sessionRuntimeStore = SessionRuntimeStore()
        sessionRuntimeStore.bind(store: store)
        let terminalRouter = TestTerminalCommandRouter()
        terminalRouter.defaultPromptState = .idleAtPrompt
        let service = AgentLaunchService(
            store: store,
            terminalCommandRouter: terminalRouter,
            sessionRuntimeStore: sessionRuntimeStore,
            agentCatalogProvider: TestAgentCatalogProvider(profiles: []),
            cliExecutablePathProvider: { "/bin/sh" },
            socketPathProvider: { "/tmp/toastty-tests.sock" },
            codexStatusTrackingSourceProvider: { .hooks }
        )

        let result = try service.launch(profileID: "codex", initialPrompt: prompt)
        let command = try #require(terminalRouter.sentTextByPanelID[result.panelID])

        #expect(command.contains("codex -- \(prompt)"))
    }

    @Test
    func launchWithFirstPromptShowsWorkingUntilTheAgentReportsItsTurn() throws {
        let fixture = makePromptStatusFixture()
        let (service, sessionRuntimeStore) = (fixture.service, fixture.sessionRuntimeStore)
        func status(_ sessionID: String) -> SessionStatus? {
            sessionRuntimeStore.sessionRegistry.activeSession(sessionID: sessionID)?.status
        }

        let launched = try service.launch(profileID: "claude", initialPrompt: "Fix the flaky test")
        #expect(status(launched.sessionID)?.kind == .working)
        #expect(status(launched.sessionID)?.detail == "Starting")

        // pi and Grok report idle when they start, before they read the prompt.
        sessionRuntimeStore.updateStatus(
            sessionID: launched.sessionID,
            status: SessionStatus(kind: .idle, summary: "Waiting", detail: "Grok is ready"),
            at: Date()
        )
        #expect(status(launched.sessionID)?.kind == .working)

        sessionRuntimeStore.updateStatus(
            sessionID: launched.sessionID,
            status: SessionStatus(kind: .working, summary: "Working", detail: "Using Skill"),
            at: Date()
        )
        #expect(status(launched.sessionID)?.detail == "Using Skill")

        // Once the agent reported its turn, idle means idle again.
        sessionRuntimeStore.updateStatus(
            sessionID: launched.sessionID,
            status: SessionStatus(kind: .idle, summary: "Waiting", detail: "Ready for prompt"),
            at: Date()
        )
        #expect(status(launched.sessionID)?.kind == .idle)

        // An interrupt ends the turn before the agent reports it.
        let interruptedFixture = makePromptStatusFixture()
        let interrupted = try interruptedFixture.service.launch(profileID: "claude", initialPrompt: "Fix the flaky test")
        #expect(interruptedFixture.sessionRuntimeStore.handleLocalInterruptForPanelIfActive(
            panelID: interrupted.panelID, kind: .controlC, at: Date()
        ))
        #expect(interruptedFixture.sessionRuntimeStore.sessionRegistry.activeSession(sessionID: interrupted.sessionID)?.status?.kind == .idle)

        let plainFixture = makePromptStatusFixture()
        let plain = try plainFixture.service.launch(profileID: "claude")
        #expect(plainFixture.sessionRuntimeStore.sessionRegistry.activeSession(sessionID: plain.sessionID)?.status?.kind == .idle)
    }

    @Test
    func launchWithFirstPromptFallsBackToIdleWhenTheAgentNeverReports() async throws {
        let fixture = makePromptStatusFixture(initialPromptTurnTimeoutNanoseconds: 50_000_000)
        let (service, sessionRuntimeStore) = (fixture.service, fixture.sessionRuntimeStore)
        let launched = try service.launch(profileID: "claude", initialPrompt: "Fix the flaky test")
        #expect(sessionRuntimeStore.sessionRegistry.activeSession(sessionID: launched.sessionID)?.status?.kind == .working)

        let deadline = Date().addingTimeInterval(5)
        while sessionRuntimeStore.sessionRegistry.activeSession(sessionID: launched.sessionID)?.status?.kind == .working,
              Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let status = sessionRuntimeStore.sessionRegistry.activeSession(sessionID: launched.sessionID)?.status
        #expect(status?.kind == .idle)
        #expect(status?.detail == "Ready for prompt")
    }

    /// The service holds the stores and the router weakly, so the fixture
    /// keeps them alive.
    private func makePromptStatusFixture(
        initialPromptTurnTimeoutNanoseconds: UInt64 = 60_000_000_000
    ) -> (service: AgentLaunchService, sessionRuntimeStore: SessionRuntimeStore, store: AppStore, router: TestTerminalCommandRouter) {
        let store = AppStore(persistTerminalFontPreference: false)
        let sessionRuntimeStore = SessionRuntimeStore(
            sendSessionStatusNotification: { _, _, _, _, _ in },
            initialPromptTurnTimeoutNanoseconds: initialPromptTurnTimeoutNanoseconds
        )
        sessionRuntimeStore.bind(store: store)
        let terminalRouter = TestTerminalCommandRouter()
        terminalRouter.defaultPromptState = .idleAtPrompt
        let service = AgentLaunchService(
            store: store,
            terminalCommandRouter: terminalRouter,
            sessionRuntimeStore: sessionRuntimeStore,
            agentCatalogProvider: TestAgentCatalogProvider(profiles: []),
            cliExecutablePathProvider: { "/bin/sh" },
            socketPathProvider: { "/tmp/toastty-tests.sock" }
        )
        return (service, sessionRuntimeStore, store, terminalRouter)
    }

    @Test
    func launchUsesImplicitOrDirectConfiguredGrokProfileWithOverridesAndTrailingPrompt() throws {
        for profiles in [
            [AgentProfile](),
            [AgentProfile(id: "grok", displayName: "Grok Build", argv: ["/opt/homebrew/bin/grok"])],
        ] {
            let store = AppStore(persistTerminalFontPreference: false)
            let sessionRuntimeStore = SessionRuntimeStore()
            sessionRuntimeStore.bind(store: store)
            let terminalRouter = TestTerminalCommandRouter()
            terminalRouter.defaultPromptState = .idleAtPrompt
            let service = AgentLaunchService(
                store: store,
                terminalCommandRouter: terminalRouter,
                sessionRuntimeStore: sessionRuntimeStore,
                agentCatalogProvider: TestAgentCatalogProvider(profiles: profiles),
                cliExecutablePathProvider: { "/bin/sh" },
                socketPathProvider: { "/tmp/toastty-tests.sock" }
            )

            let result = try service.launch(
                profileID: "grok", model: "grok-code-next", reasoningEffort: "high",
                initialPrompt: "Review this change"
            )
            let command = try #require(terminalRouter.sentTextByPanelID[result.panelID])
            #expect(result.agent == .grok)
            #expect(result.displayName == "Grok Build")
            #expect(command.contains("grok --model grok-code-next --reasoning-effort high 'Review this change'"))
        }
    }

    @Test
    func implicitGrokProfileSeparatesLeadingDashPromptFromOptions() throws {
        let store = AppStore(persistTerminalFontPreference: false)
        let sessionRuntimeStore = SessionRuntimeStore()
        sessionRuntimeStore.bind(store: store)
        let terminalRouter = TestTerminalCommandRouter()
        terminalRouter.defaultPromptState = .idleAtPrompt
        let service = AgentLaunchService(
            store: store, terminalCommandRouter: terminalRouter,
            sessionRuntimeStore: sessionRuntimeStore,
            agentCatalogProvider: TestAgentCatalogProvider(profiles: []),
            cliExecutablePathProvider: { "/bin/sh" },
            socketPathProvider: { "/tmp/toastty-tests.sock" }
        )

        let result = try service.launch(profileID: "grok", initialPrompt: "--help me refactor")
        let command = try #require(terminalRouter.sentTextByPanelID[result.panelID])
        #expect(command.contains("grok -- '--help me refactor'"))
    }

    @Test
    func launchUsesImplicitOrDirectConfiguredPiProfileWithTrailingPrompt() throws {
        for profiles in [
            [AgentProfile](),
            [AgentProfile(id: "pi", displayName: "Pi", argv: ["pi"])],
            [AgentProfile(id: "pi", displayName: "Pi", argv: ["/opt/homebrew/bin/pi"])],
        ] {
            for prompt in ["Review this change", "--help me refactor"] {
                let store = AppStore(persistTerminalFontPreference: false)
                let sessionRuntimeStore = SessionRuntimeStore()
                sessionRuntimeStore.bind(store: store)
                let terminalRouter = TestTerminalCommandRouter()
                terminalRouter.defaultPromptState = .idleAtPrompt
                let service = AgentLaunchService(
                    store: store, terminalCommandRouter: terminalRouter,
                    sessionRuntimeStore: sessionRuntimeStore,
                    agentCatalogProvider: TestAgentCatalogProvider(profiles: profiles),
                    cliExecutablePathProvider: { "/bin/sh" },
                    socketPathProvider: { "/tmp/toastty-tests.sock" }
                )

                let result = try service.launch(
                    profileID: "pi", model: "requested-model", reasoningEffort: "high",
                    initialPrompt: prompt
                )
                let command = try #require(terminalRouter.sentTextByPanelID[result.panelID])
                #expect(result.agent == .pi)
                let boundary = prompt.hasPrefix("-") ? " --" : ""
                #expect(command.contains("--model requested-model --thinking high\(boundary) '\(prompt)'"))
            }
        }
    }

    @Test
    func piWrapperAndConfiguredArgumentsRequireExplicitPromptPlacement() throws {
        for argv in [["safe-pi"], ["pi", "--provider", "openai"]] {
            for placement in [AgentInitialPromptPlacement?.none, .trailing] {
                let store = AppStore(persistTerminalFontPreference: false)
                let sessionRuntimeStore = SessionRuntimeStore()
                sessionRuntimeStore.bind(store: store)
                let router = TestTerminalCommandRouter()
                router.defaultPromptState = .idleAtPrompt
                let service = AgentLaunchService(
                    store: store, terminalCommandRouter: router,
                    sessionRuntimeStore: sessionRuntimeStore,
                    agentCatalogProvider: TestAgentCatalogProvider(profiles: [
                        AgentProfile(id: "pi", displayName: "Pi", argv: argv, initialPromptPlacement: placement),
                    ]),
                    cliExecutablePathProvider: { "/bin/sh" },
                    socketPathProvider: { "/tmp/toastty-tests.sock" }
                )
                if placement == nil {
                    #expect(throws: AgentLaunchError.initialPromptUnsupported(profileID: "pi")) {
                        _ = try service.launch(profileID: "pi", initialPrompt: "Review this change")
                    }
                    #expect(router.sentTextByPanelID.isEmpty)
                } else {
                    let result = try service.launch(profileID: "pi", initialPrompt: "Review this change")
                    #expect(try #require(router.sentTextByPanelID[result.panelID]).contains("'Review this change'"))
                }
            }
        }
    }

    @Test
    func launchUsesImplicitCursorProfileWithModelAndTrailingPrompt() throws {
        let store = AppStore(persistTerminalFontPreference: false)
        let sessionRuntimeStore = SessionRuntimeStore()
        sessionRuntimeStore.bind(store: store)
        let terminalRouter = TestTerminalCommandRouter()
        terminalRouter.defaultPromptState = .idleAtPrompt
        let service = AgentLaunchService(
            store: store,
            terminalCommandRouter: terminalRouter,
            sessionRuntimeStore: sessionRuntimeStore,
            agentCatalogProvider: TestAgentCatalogProvider(profiles: []),
            cliExecutablePathProvider: { "/bin/sh" },
            socketPathProvider: { "/tmp/toastty-tests.sock" }
        )

        let result = try service.launch(
            profileID: "cursor",
            model: "composer-next",
            initialPrompt: "Review this change"
        )
        let command = try #require(terminalRouter.sentTextByPanelID[result.panelID])

        #expect(result.agent == .cursor)
        #expect(result.displayName == "Cursor")
        #expect(command.contains(" --model composer-next 'Review this change'"))
        #expect(command.contains(" agent --model") == false)
    }

    @Test
    func implicitCursorProfileSeparatesLeadingDashPromptFromOptions() throws {
        let store = AppStore(persistTerminalFontPreference: false)
        let sessionRuntimeStore = SessionRuntimeStore()
        sessionRuntimeStore.bind(store: store)
        let terminalRouter = TestTerminalCommandRouter()
        terminalRouter.defaultPromptState = .idleAtPrompt
        let service = AgentLaunchService(
            store: store,
            terminalCommandRouter: terminalRouter,
            sessionRuntimeStore: sessionRuntimeStore,
            agentCatalogProvider: TestAgentCatalogProvider(profiles: []),
            cliExecutablePathProvider: { "/bin/sh" },
            socketPathProvider: { "/tmp/toastty-tests.sock" }
        )

        let result = try service.launch(
            profileID: "cursor",
            initialPrompt: "--help me refactor"
        )
        let command = try #require(terminalRouter.sentTextByPanelID[result.panelID])

        #expect(command.contains(" -- '--help me refactor'"))
    }

    @Test
    func leadingDashPromptIsSeparatedFromOptionsForFirstPartyCommandsWithArguments() throws {
        let store = AppStore(persistTerminalFontPreference: false)
        let sessionRuntimeStore = SessionRuntimeStore()
        sessionRuntimeStore.bind(store: store)
        let terminalRouter = TestTerminalCommandRouter()
        terminalRouter.defaultPromptState = .idleAtPrompt
        let service = AgentLaunchService(
            store: store,
            terminalCommandRouter: terminalRouter,
            sessionRuntimeStore: sessionRuntimeStore,
            agentCatalogProvider: TestAgentCatalogProvider(profiles: [
                AgentProfile(
                    id: "claude",
                    displayName: "Claude Code",
                    argv: ["claude", "--permission-mode", "plan"],
                    initialPromptPlacement: .trailing
                ),
                // A wrapper may not accept the boundary, so it gets none.
                AgentProfile(
                    id: "codex",
                    displayName: "Codex",
                    argv: ["scodex"],
                    initialPromptPlacement: .trailing
                ),
            ]),
            cliExecutablePathProvider: { "/bin/sh" },
            socketPathProvider: { "/tmp/toastty-tests.sock" },
            codexStatusTrackingSourceProvider: { .hooks }
        )

        let claude = try service.launch(profileID: "claude", initialPrompt: "--help me refactor")
        let claudeCommand = try #require(terminalRouter.sentTextByPanelID[claude.panelID])
        #expect(claudeCommand.contains(" --permission-mode plan -- '--help me refactor'"))

        let summaries = service.launchProfileSummaries()
        #expect(summaries.map(\.acceptsLeadingDashPrompt) == [true, false])
        #expect(summaries.map(\.acceptsInitialPrompt) == [true, true])
    }

    @Test
    func launchWithExplicitCWDAndEnvironmentRendersStructuredShellPrefix() throws {
        let store = AppStore(persistTerminalFontPreference: false)
        let sessionRuntimeStore = SessionRuntimeStore()
        sessionRuntimeStore.bind(store: store)
        let terminalRouter = TestTerminalCommandRouter()
        terminalRouter.defaultPromptState = .idleAtPrompt
        let projectRoot = try makeProjectRoot()
        defer { try? FileManager.default.removeItem(at: projectRoot) }
        let cwd = projectRoot.appendingPathComponent("Packages/toastty", isDirectory: true).path
        let workspace = try #require(store.selectedWorkspace)
        let panelID = try #require(workspace.focusedPanelID)
        _ = store.send(.updateTerminalPanelMetadata(panelID: panelID, title: nil, cwd: "/tmp/other"))
        let service = AgentLaunchService(
            store: store,
            terminalCommandRouter: terminalRouter,
            sessionRuntimeStore: sessionRuntimeStore,
            agentCatalogProvider: TestAgentCatalogProvider(),
            cliExecutablePathProvider: { "/bin/sh" },
            socketPathProvider: { "/tmp/toastty-tests.sock" },
            codexStatusTrackingSourceProvider: { .hooks }
        )

        let result = try service.launch(
            profileID: "codex",
            cwd: cwd,
            environment: [
                "TOASTTY_DEV_WORKTREE_ROOT": projectRoot.path,
                "TOASTTY_DERIVED_PATH": projectRoot.appendingPathComponent("artifacts/Derived").path,
            ],
            initialPrompt: "Read WORKTREE_HANDOFF.md"
        )
        let command = try #require(terminalRouter.sentTextByPanelID[result.panelID])
        let activeSession = try #require(sessionRuntimeStore.sessionRegistry.activeSession(sessionID: result.sessionID))

        #expect(command.hasPrefix("cd \(cwd) && "))
        #expect(command.contains("TOASTTY_DEV_WORKTREE_ROOT=\(projectRoot.path)"))
        #expect(command.contains("TOASTTY_DERIVED_PATH=\(projectRoot.path)/artifacts/Derived"))
        #expect(command.contains("TOASTTY_CWD=\(cwd)"))
        #expect(command.contains("codex 'Read WORKTREE_HANDOFF.md'"))
        #expect(result.cwd == cwd)
        #expect(activeSession.cwd == cwd)
    }

    @Test
    func launchRendersInitialCommandsBetweenCWDAndAgentCommand() throws {
        let store = AppStore(persistTerminalFontPreference: false)
        let sessionRuntimeStore = SessionRuntimeStore()
        sessionRuntimeStore.bind(store: store)
        let terminalRouter = TestTerminalCommandRouter()
        terminalRouter.defaultPromptState = .idleAtPrompt
        let projectRoot = try makeProjectRoot()
        defer { try? FileManager.default.removeItem(at: projectRoot) }
        let cwd = projectRoot.appendingPathComponent("Packages/toastty", isDirectory: true).path
        let service = AgentLaunchService(
            store: store,
            terminalCommandRouter: terminalRouter,
            sessionRuntimeStore: sessionRuntimeStore,
            agentCatalogProvider: TestAgentCatalogProvider(),
            cliExecutablePathProvider: { "/bin/sh" },
            socketPathProvider: { "/tmp/toastty-tests.sock" },
            codexStatusTrackingSourceProvider: { .hooks }
        )

        let result = try service.launch(
            profileID: "codex",
            cwd: cwd,
            environment: ["EXTRA_FLAG": "alpha beta"],
            initialPrompt: "/work-on POP-1234",
            initialCommands: ["direnv allow", "export FEATURE_FLAG=1"]
        )
        let command = try #require(terminalRouter.sentTextByPanelID[result.panelID])

        #expect(command.hasPrefix("cd \(cwd) && direnv allow && export FEATURE_FLAG=1 && "))
        #expect(command.contains("EXTRA_FLAG='alpha beta'"))
        #expect(command.contains("codex '/work-on POP-1234'"))
    }

    @Test
    func launchRejectsRelativeExplicitCWD() throws {
        let store = AppStore(persistTerminalFontPreference: false)
        let sessionRuntimeStore = SessionRuntimeStore()
        sessionRuntimeStore.bind(store: store)
        let terminalRouter = TestTerminalCommandRouter()
        terminalRouter.defaultPromptState = .idleAtPrompt
        let service = AgentLaunchService(
            store: store,
            terminalCommandRouter: terminalRouter,
            sessionRuntimeStore: sessionRuntimeStore,
            agentCatalogProvider: TestAgentCatalogProvider(),
            cliExecutablePathProvider: { "/bin/sh" },
            socketPathProvider: { "/tmp/toastty-tests.sock" }
        )

        #expect(throws: AgentLaunchError.invalidWorkingDirectory(path: "Sources")) {
            _ = try service.launch(profileID: "codex", cwd: "Sources")
        }
    }

    @Test
    func launchQuotesStructuredCWDEnvironmentAndInitialPromptMetacharacters() throws {
        let store = AppStore(persistTerminalFontPreference: false)
        let sessionRuntimeStore = SessionRuntimeStore()
        sessionRuntimeStore.bind(store: store)
        let terminalRouter = TestTerminalCommandRouter()
        terminalRouter.defaultPromptState = .idleAtPrompt
        let cwdURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("toastty agent 'quote' \(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: cwdURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: cwdURL) }
        let envValue = "alpha beta; $(echo nope) 'tail'"
        let prompt = "review 'quoted'; $(echo nope)"
        let service = AgentLaunchService(
            store: store,
            terminalCommandRouter: terminalRouter,
            sessionRuntimeStore: sessionRuntimeStore,
            agentCatalogProvider: TestAgentCatalogProvider(),
            cliExecutablePathProvider: { "/bin/sh" },
            socketPathProvider: { "/tmp/toastty-tests.sock" },
            codexStatusTrackingSourceProvider: { .hooks }
        )

        let result = try service.launch(
            profileID: "codex",
            cwd: cwdURL.path,
            environment: ["CUSTOM_VALUE": envValue],
            initialPrompt: prompt
        )
        let command = try #require(terminalRouter.sentTextByPanelID[result.panelID])

        #expect(command.hasPrefix("cd \(shellQuoteForTest(cwdURL.path)) && "))
        #expect(command.contains("CUSTOM_VALUE=\(shellQuoteForTest(envValue))"))
        #expect(command.contains("codex \(shellQuoteForTest(prompt))"))
    }

    @Test
    func launchPreservesInitialCommandShellSyntaxWhileQuotingStructuredValues() throws {
        let store = AppStore(persistTerminalFontPreference: false)
        let sessionRuntimeStore = SessionRuntimeStore()
        sessionRuntimeStore.bind(store: store)
        let terminalRouter = TestTerminalCommandRouter()
        terminalRouter.defaultPromptState = .idleAtPrompt
        let cwdURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("toastty agent command quoting \(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: cwdURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: cwdURL) }
        let service = AgentLaunchService(
            store: store,
            terminalCommandRouter: terminalRouter,
            sessionRuntimeStore: sessionRuntimeStore,
            agentCatalogProvider: TestAgentCatalogProvider(),
            cliExecutablePathProvider: { "/bin/sh" },
            socketPathProvider: { "/tmp/toastty-tests.sock" },
            codexStatusTrackingSourceProvider: { .hooks }
        )

        let result = try service.launch(
            profileID: "codex",
            cwd: cwdURL.path,
            initialPrompt: "review 'quoted'; $(echo prompt)",
            initialCommands: ["direnv allow && printf '%s\\n' ready"]
        )
        let command = try #require(terminalRouter.sentTextByPanelID[result.panelID])

        #expect(command.contains(" && direnv allow && printf '%s\\n' ready && "))
        #expect(command.contains("codex \(shellQuoteForTest("review 'quoted'; $(echo prompt)"))"))
    }

    @Test
    func launchRejectsInvalidInitialCommands() throws {
        let store = AppStore(persistTerminalFontPreference: false)
        let sessionRuntimeStore = SessionRuntimeStore()
        sessionRuntimeStore.bind(store: store)
        let terminalRouter = TestTerminalCommandRouter()
        terminalRouter.defaultPromptState = .idleAtPrompt
        let service = AgentLaunchService(
            store: store,
            terminalCommandRouter: terminalRouter,
            sessionRuntimeStore: sessionRuntimeStore,
            agentCatalogProvider: TestAgentCatalogProvider(),
            cliExecutablePathProvider: { "/bin/sh" },
            socketPathProvider: { "/tmp/toastty-tests.sock" }
        )

        #expect(throws: AgentLaunchError.invalidInitialCommands(message: "command 1 must not be blank")) {
            _ = try service.launch(profileID: "codex", initialCommands: ["  \n"])
        }
        #expect(throws: AgentLaunchError.invalidInitialCommands(message: "command 1 contains a NUL byte")) {
            _ = try service.launch(profileID: "codex", initialCommands: ["printf 'ok'\u{0}"])
        }
        #expect(throws: AgentLaunchError.invalidInitialCommands(message: "command 1 must be a single line")) {
            _ = try service.launch(profileID: "codex", initialCommands: ["direnv allow\nprintf ready"])
        }
        #expect(throws: AgentLaunchError.invalidInitialCommands(message: "at most 16 commands are supported")) {
            _ = try service.launch(profileID: "codex", initialCommands: Array(repeating: "true", count: 17))
        }
        #expect(terminalRouter.sentTextByPanelID.isEmpty)
    }

    @Test
    func launchRejectsReservedEnvironmentVariables() throws {
        let store = AppStore(persistTerminalFontPreference: false)
        let sessionRuntimeStore = SessionRuntimeStore()
        sessionRuntimeStore.bind(store: store)
        let terminalRouter = TestTerminalCommandRouter()
        terminalRouter.defaultPromptState = .idleAtPrompt
        let service = AgentLaunchService(
            store: store,
            terminalCommandRouter: terminalRouter,
            sessionRuntimeStore: sessionRuntimeStore,
            agentCatalogProvider: TestAgentCatalogProvider(),
            cliExecutablePathProvider: { "/bin/sh" },
            socketPathProvider: { "/tmp/toastty-tests.sock" }
        )

        #expect(throws: AgentLaunchError.invalidLaunchEnvironment(message: "'TOASTTY_SESSION_ID' is managed by Toastty")) {
            _ = try service.launch(
                profileID: "codex",
                environment: ["TOASTTY_SESSION_ID": "user-value"]
            )
        }
        #expect(throws: AgentLaunchError.invalidLaunchEnvironment(message: "'TOASTTY_SKILLS_ROOT' is managed by Toastty")) {
            _ = try service.launch(
                profileID: "codex",
                environment: ["TOASTTY_SKILLS_ROOT": "/tmp/user-controlled"]
            )
        }
        #expect(throws: AgentLaunchError.invalidLaunchEnvironment(message: "'TOASTTY_USER_SKILLS_ROOT' is managed by Toastty")) {
            _ = try service.launch(
                profileID: "codex",
                environment: ["TOASTTY_USER_SKILLS_ROOT": "/tmp/user-controlled"]
            )
        }
        #expect(throws: AgentLaunchError.invalidLaunchEnvironment(message: "'TOASTTY_GROK_SKILLS_OVERLAY' is managed by Toastty")) {
            _ = try service.launch(
                profileID: "grok",
                environment: ["TOASTTY_GROK_SKILLS_OVERLAY": "/tmp/user-controlled"]
            )
        }
        #expect(throws: AgentLaunchError.invalidLaunchEnvironment(message: "'TOASTTY_AGENT' is managed by Toastty")) {
            _ = try service.launch(
                profileID: "codex",
                environment: ["TOASTTY_AGENT": "claude"]
            )
        }
        #expect(throws: AgentLaunchError.invalidLaunchEnvironment(message: "'TOASTTY_MANAGED_ARTIFACT_OWNER_FILE' is managed by Toastty")) {
            _ = try service.launch(
                profileID: "codex",
                environment: ["TOASTTY_MANAGED_ARTIFACT_OWNER_FILE": "/tmp/user-controlled"]
            )
        }
    }

    @Test
    func launchRejectsInitialPromptForCustomProfileWithoutDeclaredPlacement() throws {
        let store = AppStore(persistTerminalFontPreference: false)
        let sessionRuntimeStore = SessionRuntimeStore()
        sessionRuntimeStore.bind(store: store)
        let terminalRouter = TestTerminalCommandRouter()
        terminalRouter.defaultPromptState = .idleAtPrompt
        let service = AgentLaunchService(
            store: store,
            terminalCommandRouter: terminalRouter,
            sessionRuntimeStore: sessionRuntimeStore,
            agentCatalogProvider: TestAgentCatalogProvider(
                profiles: [AgentProfile(id: "gemini", displayName: "Gemini", argv: ["gemini"])]
            ),
            cliExecutablePathProvider: { "/bin/sh" },
            socketPathProvider: { "/tmp/toastty-tests.sock" }
        )

        #expect(throws: AgentLaunchError.initialPromptUnsupported(profileID: "gemini")) {
            _ = try service.launch(profileID: "gemini", initialPrompt: "start")
        }
    }

    @Test
    func launchRejectsInitialPromptForShellHelperWithoutDeclaredPlacement() throws {
        let store = AppStore(persistTerminalFontPreference: false)
        let sessionRuntimeStore = SessionRuntimeStore()
        sessionRuntimeStore.bind(store: store)
        let terminalRouter = TestTerminalCommandRouter()
        terminalRouter.defaultPromptState = .idleAtPrompt
        let service = AgentLaunchService(
            store: store,
            terminalCommandRouter: terminalRouter,
            sessionRuntimeStore: sessionRuntimeStore,
            agentCatalogProvider: TestAgentCatalogProvider(
                profiles: [AgentProfile(id: "codex", displayName: "Codex", argv: ["scodex"])]
            ),
            cliExecutablePathProvider: { "/bin/sh" },
            socketPathProvider: { "/tmp/toastty-tests.sock" }
        )

        #expect(throws: AgentLaunchError.initialPromptUnsupported(profileID: "codex")) {
            _ = try service.launch(profileID: "codex", initialPrompt: "start")
        }
    }

    @Test
    func launchRejectsImplicitCursorPromptSemanticsForGenericAgentExecutable() throws {
        let store = AppStore(persistTerminalFontPreference: false)
        let sessionRuntimeStore = SessionRuntimeStore()
        sessionRuntimeStore.bind(store: store)
        let terminalRouter = TestTerminalCommandRouter()
        terminalRouter.defaultPromptState = .idleAtPrompt
        let service = AgentLaunchService(
            store: store,
            terminalCommandRouter: terminalRouter,
            sessionRuntimeStore: sessionRuntimeStore,
            agentCatalogProvider: TestAgentCatalogProvider(
                profiles: [AgentProfile(id: "cursor", displayName: "Cursor", argv: ["agent"])]
            ),
            cliExecutablePathProvider: { "/bin/sh" },
            socketPathProvider: { "/tmp/toastty-tests.sock" }
        )

        #expect(throws: AgentLaunchError.initialPromptUnsupported(profileID: "cursor")) {
            _ = try service.launch(profileID: "cursor", initialPrompt: "start")
        }
        #expect(terminalRouter.sentTextByPanelID.isEmpty)
    }

    @Test
    func launchRejectsInitialPromptForFirstPartyProfileWithExtraArgumentsWithoutDeclaredPlacement() throws {
        let store = AppStore(persistTerminalFontPreference: false)
        let sessionRuntimeStore = SessionRuntimeStore()
        sessionRuntimeStore.bind(store: store)
        let terminalRouter = TestTerminalCommandRouter()
        terminalRouter.defaultPromptState = .idleAtPrompt
        let service = AgentLaunchService(
            store: store,
            terminalCommandRouter: terminalRouter,
            sessionRuntimeStore: sessionRuntimeStore,
            agentCatalogProvider: TestAgentCatalogProvider(
                profiles: [AgentProfile(id: "codex", displayName: "Codex", argv: ["codex", "resume"])]
            ),
            cliExecutablePathProvider: { "/bin/sh" },
            socketPathProvider: { "/tmp/toastty-tests.sock" }
        )

        #expect(throws: AgentLaunchError.initialPromptUnsupported(profileID: "codex")) {
            _ = try service.launch(profileID: "codex", initialPrompt: "start")
        }
    }

    @Test
    func launchUsesDeclaredTrailingInitialPromptPlacementForCustomProfile() throws {
        let store = AppStore(persistTerminalFontPreference: false)
        let sessionRuntimeStore = SessionRuntimeStore()
        sessionRuntimeStore.bind(store: store)
        let terminalRouter = TestTerminalCommandRouter()
        terminalRouter.defaultPromptState = .idleAtPrompt
        let service = AgentLaunchService(
            store: store,
            terminalCommandRouter: terminalRouter,
            sessionRuntimeStore: sessionRuntimeStore,
            agentCatalogProvider: TestAgentCatalogProvider(
                profiles: [
                    AgentProfile(
                        id: "gemini",
                        displayName: "Gemini",
                        argv: ["gemini", "--prompt"],
                        initialPromptPlacement: .trailing
                    ),
                ]
            ),
            cliExecutablePathProvider: { "/bin/sh" },
            socketPathProvider: { "/tmp/toastty-tests.sock" }
        )

        let result = try service.launch(profileID: "gemini", initialPrompt: "hello world")
        let command = try #require(terminalRouter.sentTextByPanelID[result.panelID])

        #expect(command.contains("gemini --prompt 'hello world'"))
    }

    @Test
    func launchInjectsCodexOverridesAfterWrappedCodexCommand() throws {
        let store = AppStore(persistTerminalFontPreference: false)
        let sessionRuntimeStore = SessionRuntimeStore()
        sessionRuntimeStore.bind(store: store)
        let terminalRouter = TestTerminalCommandRouter()
        terminalRouter.defaultPromptState = .idleAtPrompt
        let agentCatalogProvider = TestAgentCatalogProvider(
            profiles: [
                AgentProfile(
                    id: "codex",
                    displayName: "Codex",
                    argv: [
                        "/Users/vishal/.config/sandbox-exec/run-sandboxed.sh",
                        "--workdir=/tmp/toastty project",
                        "codex",
                        "--dangerously-bypass-approvals-and-sandbox",
                    ]
                )
            ]
        )

        let service = AgentLaunchService(
            store: store,
            terminalCommandRouter: terminalRouter,
            sessionRuntimeStore: sessionRuntimeStore,
            agentCatalogProvider: agentCatalogProvider,
            cliExecutablePathProvider: { "/bin/sh" },
            socketPathProvider: { "/tmp/toastty-tests.sock" },
            codexStatusTrackingSourceProvider: { .sessionLogFallback(reason: "test") }
        )

        _ = try service.launch(profileID: "codex")

        let workspace = try #require(store.selectedWorkspace)
        let panelID = try #require(workspace.focusedPanelID)
        let injectedCommand = try #require(terminalRouter.sentTextByPanelID[panelID])
        #expect(
            injectedCommand.contains(
                "/Users/vishal/.config/sandbox-exec/run-sandboxed.sh '--workdir=/tmp/toastty project' codex -c "
            )
        )
        #expect(injectedCommand.contains("--dangerously-bypass-approvals-and-sandbox"))
    }

    @Test
    func codexHistoryInsertRefreshesWorkingDetailImmediately() async throws {
        let store = AppStore(persistTerminalFontPreference: false)
        let sessionRuntimeStore = SessionRuntimeStore()
        sessionRuntimeStore.bind(store: store)
        let terminalRouter = TestTerminalCommandRouter()
        terminalRouter.defaultPromptState = .idleAtPrompt
        let agentCatalogProvider = TestAgentCatalogProvider()

        let workspace = try #require(store.selectedWorkspace)
        let panelID = try #require(workspace.focusedPanelID)
        terminalRouter.visibleTextByPanelID[panelID] = """
        vishal@toastty ~/repo %
        """
        terminalRouter.promptStateByPanelID[panelID] = .idleAtPrompt

        let service = AgentLaunchService(
            store: store,
            terminalCommandRouter: terminalRouter,
            sessionRuntimeStore: sessionRuntimeStore,
            agentCatalogProvider: agentCatalogProvider,
            cliExecutablePathProvider: { "/bin/sh" },
            socketPathProvider: { "/tmp/toastty-tests.sock" },
            codexStatusTrackingSourceProvider: { .sessionLogFallback(reason: "test") }
        )

        let result = try service.launch(profileID: "codex")
        let injectedCommand = try #require(terminalRouter.sentTextByPanelID[result.panelID])
        terminalRouter.promptStateByPanelID[result.panelID] = .busy
        terminalRouter.visibleTextByPanelID[result.panelID] = """
        OpenAI Codex (v0.117.0)
        • Running pwd and git status --short now, then I'll return just the count.
        """
        let logURL = URL(fileURLWithPath: try #require(extractEnvironmentValue(
            key: "CODEX_TUI_SESSION_LOG_PATH",
            from: injectedCommand
        )))

        try append(
            """
            {"ts":"2026-03-27T18:46:23.170Z","dir":"from_tui","kind":"op","payload":{"type":"user_turn","items":[{"type":"text","text":"Run repo checks"}]}}
            {"ts":"2026-03-27T18:46:24.000Z","dir":"to_tui","kind":"insert_history_cell","lines":1}
            """,
            to: logURL
        )

        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            if sessionRuntimeStore.sessionRegistry.activeSession(sessionID: result.sessionID)?.status ==
                SessionStatus(
                    kind: .working,
                    summary: "Working",
                    detail: "Running pwd and git status --short now, then I'll return just the count."
                ) {
                return
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }

        Issue.record("expected insert_history_cell watcher event to refresh working detail immediately")
    }

    private func makeProjectRoot() throws -> URL {
        let projectRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("toastty-agent-tests-\(UUID().uuidString)", isDirectory: true)
        let nestedDirectory = projectRoot.appendingPathComponent("Packages/toastty", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedDirectory, withIntermediateDirectories: true)
        FileManager.default.createFile(
            atPath: projectRoot.appendingPathComponent(".git", isDirectory: false).path,
            contents: Data("gitdir: /tmp/fake-worktree".utf8)
        )
        return projectRoot
    }

    private func makeStateWithFocusedTerminal(
        _ terminalState: TerminalPanelState
    ) throws -> (state: AppState, panelID: UUID) {
        var state = AppState.bootstrap()
        let window = try #require(state.windows.first)
        let workspaceID = try #require(window.selectedWorkspaceID ?? window.workspaceIDs.first)
        var workspace = try #require(state.workspacesByID[workspaceID])
        let panelID = try #require(workspace.focusedPanelID)
        _ = workspace.updateSelectedTab { tab in
            tab.panels[panelID] = .terminal(terminalState)
        }
        state.workspacesByID[workspaceID] = workspace
        return (state, panelID)
    }

    private func makeCLIResolutionFixture() throws -> (
        rootURL: URL,
        bundleURL: URL,
        executableURL: URL,
        bundledHelperCLIURL: URL,
        legacyBundledCLIURL: URL,
        siblingCLIURL: URL,
        bundledHelperAgentShimURL: URL,
        siblingAgentShimURL: URL
    ) {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("toastty-cli-resolution-\(UUID().uuidString)", isDirectory: true)
        let bundleURL = rootURL.appendingPathComponent("Toastty.app", isDirectory: true)
        let executableURL = bundleURL
            .appendingPathComponent("Contents/MacOS", isDirectory: true)
            .appendingPathComponent("Toastty", isDirectory: false)
        let bundledHelperCLIURL = bundleURL
            .appendingPathComponent("Contents/Helpers", isDirectory: true)
            .appendingPathComponent("toastty", isDirectory: false)
        let legacyBundledCLIURL = executableURL
            .deletingLastPathComponent()
            .appendingPathComponent("toastty", isDirectory: false)
        let siblingCLIURL = rootURL.appendingPathComponent("toastty", isDirectory: false)
        let bundledHelperAgentShimURL = bundleURL
            .appendingPathComponent("Contents/Helpers", isDirectory: true)
            .appendingPathComponent("toastty-agent-shim", isDirectory: false)
        let siblingAgentShimURL = rootURL.appendingPathComponent("toastty_agent_shim", isDirectory: false)

        try FileManager.default.createDirectory(
            at: executableURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: bundledHelperCLIURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        return (
            rootURL,
            bundleURL,
            executableURL,
            bundledHelperCLIURL,
            legacyBundledCLIURL,
            siblingCLIURL,
            bundledHelperAgentShimURL,
            siblingAgentShimURL
        )
    }

    private func codexHookInstallStatus(
        state: CodexStatusHookInstallState,
        setupRequirement: CodexStatusHookSetupRequirement? = nil
    ) -> CodexStatusHookInstallStatus {
        let rootURL = URL(fileURLWithPath: "/tmp/toastty-codex-hooks-\(state.rawValue)", isDirectory: true)
        return CodexStatusHookInstallStatus(
            hooksFileURL: rootURL.appendingPathComponent("hooks.json", isDirectory: false),
            forwarderScriptURL: rootURL.appendingPathComponent("forwarder.sh", isDirectory: false),
            state: state,
            setupRequirement: setupRequirement
        )
    }

    private func makeLaunchUITestFixture(
        commandRunner: any TaskCommandRunning = RecordingCommandRunner(stdout: "")
    ) throws -> (
        store: AppStore,
        sessionRuntimeStore: SessionRuntimeStore,
        terminalRouter: TestTerminalCommandRouter,
        service: AgentLaunchService,
        windowID: UUID,
        workspaceID: UUID,
        panelID: UUID
    ) {
        let store = AppStore(persistTerminalFontPreference: false)
        let sessionRuntimeStore = SessionRuntimeStore()
        sessionRuntimeStore.bind(store: store)
        let terminalRouter = TestTerminalCommandRouter()
        terminalRouter.defaultPromptState = .idleAtPrompt
        let agentCatalogProvider = TestAgentCatalogProvider()
        let windowID = try #require(store.state.windows.first?.id)
        let workspace = try #require(store.selectedWorkspace)
        let workspaceID = workspace.id
        let panelID = try #require(workspace.focusedPanelID)
        let service = AgentLaunchService(
            store: store,
            terminalCommandRouter: terminalRouter,
            sessionRuntimeStore: sessionRuntimeStore,
            agentCatalogProvider: agentCatalogProvider,
            // Hermetic user-skill catalog: user skills follow the real user
            // home by default now, and these async launch tests must not
            // scan the operator's real ~/.toastty/skills.
            userSkillCatalog: ToasttyUserSkillCatalog(
                runtimePaths: .resolve(
                    homeDirectoryPath: FileManager.default.temporaryDirectory
                        .appendingPathComponent(
                            "toastty-launch-ui-user-skills-\(UUID().uuidString)",
                            isDirectory: true
                        ).path,
                    environment: [:]
                )
            ),
            cliExecutablePathProvider: { "/bin/sh" },
            socketPathProvider: { "/tmp/toastty-tests.sock" },
            codexStatusTrackingSourceProvider: { .sessionLogFallback(reason: "test") },
            commandRunner: commandRunner
        )

        return (store, sessionRuntimeStore, terminalRouter, service, windowID, workspaceID, panelID)
    }

    private func makeExecutableFile(at url: URL) throws {
        try makeFile(at: url, executable: true)
}

/// Answers each command with the same result, and keeps the commands.
private final class RecordingCommandRunner: TaskCommandRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [TaskCommand] = []
    private let result: TaskCommandResult

    init(stdout: String, stderr: String = "", termination: TaskCommandResult.Termination = .exited(0)) {
        result = TaskCommandResult(termination: termination, stdout: Data(stdout.utf8), stderr: Data(stderr.utf8))
    }

    var commands: [TaskCommand] { lock.withLock { recorded } }

    func run(_ command: TaskCommand) async -> TaskCommandResult {
        lock.withLock { recorded.append(command) }
        return result
    }
}

@MainActor
private final class SpyNativeSessionObserverRegistry: ManagedAgentNativeSessionObserving {
    private(set) var startedObservations: [ManagedAgentNativeSessionObservationContext] = []
    private(set) var cancelledSessionIDs: [String] = []

    func startObservation(_ observation: ManagedAgentNativeSessionObservationContext) {
        startedObservations.append(observation)
    }

    func cancelObservation(sessionID: String) {
        cancelledSessionIDs.append(sessionID)
    }
}

private final class ImmediateCodexManagedLaunchSkillsResolver: CodexManagedLaunchSkillsResolving, @unchecked Sendable {
    func resolve(
        request: ManagedAgentLaunchRequest,
        workingDirectory: String?
    ) -> CodexManagedLaunchSkillsDecision {
        CodexManagedLaunchSkillsDecision(configuration: nil, status: nil)
    }
}

private final class RecordingClaudeSkillsBundleManager: ClaudeSkillsBundleManaging, @unchecked Sendable {
    private let lock = NSLock()
    private var existingVerifiedConfigurationCalls = 0

    var existingVerifiedConfigurationCallCount: Int {
        lock.withLock { existingVerifiedConfigurationCalls }
    }

    func existingVerifiedConfiguration() -> ClaudeSkillsLaunchConfiguration? {
        lock.withLock { existingVerifiedConfigurationCalls += 1 }
        return nil
    }

    func deliveryStatus() async -> ClaudeSkillsDeliveryStatus {
        .unavailable(detail: "test")
    }

    func prepareForManagedLaunch() async -> ClaudeSkillsLaunchConfiguration? {
        nil
    }
}

private func makeFile(at url: URL, executable: Bool) throws {
        let contents = Data("#!/bin/sh\nexit 0\n".utf8)
        FileManager.default.createFile(atPath: url.path, contents: contents)
        let permissions: NSNumber = executable ? 0o755 : 0o644
        try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path)
    }

    private func extractEnvironmentValue(key: String, from command: String) -> String? {
        let pattern = "\(NSRegularExpression.escapedPattern(for: key))=([^\\s]+)"
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return nil
        }
        let range = NSRange(command.startIndex..<command.endIndex, in: command)
        guard let match = regex.firstMatch(in: command, range: range),
              match.numberOfRanges == 2,
              let valueRange = Range(match.range(at: 1), in: command) else {
            return nil
        }
        return String(command[valueRange]).trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
    }

    private func append(_ string: String, to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        if FileManager.default.fileExists(atPath: url.path) == false {
            FileManager.default.createFile(atPath: url.path, contents: Data())
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        let terminatedString = string.hasSuffix("\n") ? string : string + "\n"
        try handle.write(contentsOf: Data(terminatedString.utf8))
    }

    private func shellQuoteForTest(_ value: String) -> String {
        guard value.isEmpty == false else { return "''" }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789%+,-./:=@_")
        if value.unicodeScalars.allSatisfy(allowed.contains) {
            return value
        }
        let escaped = value.replacingOccurrences(of: "'", with: "'\"'\"'")
        return "'\(escaped)'"
    }
}

/// The `autoMode.allow` list of the Claude settings file that a launch's
/// command passes with `--settings`, or an empty list when the file has
/// none.
func claudeAutoModeAllowList(inCommand command: String) throws -> [String] {
    guard let path = command.firstMatch(of: #/--settings '?([^' ]+)'?/#)?.output.1 else {
        throw TaskError("The command passes no --settings file: \(command)")
    }
    let data = try Data(contentsOf: URL(fileURLWithPath: String(path)))
    let settings = try JSONSerialization.jsonObject(with: data) as? [String: Any]
    return (settings?["autoMode"] as? [String: Any])?["allow"] as? [String] ?? []
}
