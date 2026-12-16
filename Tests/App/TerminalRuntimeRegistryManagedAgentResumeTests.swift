import RemoteProtocol
#if TOASTTY_HAS_GHOSTTY_KIT || os(Linux)
import CoreState
import Foundation
import XCTest
@testable import ToasttyApp

@MainActor
final class TerminalRuntimeRegistryManagedAgentResumeTests: XCTestCase {
    func testAntigravityRestoreUsesTheManagedCommandForTheSavedConversation() async throws {
        let restore = try await restoreAntigravity(taskFolder: { $0.path })
        defer { try? FileManager.default.removeItem(at: restore.rootURL) }
        // agy does not ask whether to trust the task's own folder.
        XCTAssertEqual((restore.settings["trustedWorkspaces"] as? [String])?.first, restore.cwd)
    }

    func testAntigravityRestoreOutsideTheTaskFolderLeavesTheTrustQuestionToAgy() async throws {
        let restore = try await restoreAntigravity(taskFolder: {
            $0.deletingLastPathComponent().appendingPathComponent("task worktree").path
        })
        defer { try? FileManager.default.removeItem(at: restore.rootURL) }
        XCTAssertNil(restore.settings["trustedWorkspaces"])
    }

    /// Restores an Antigravity conversation in a task space whose task
    /// works in `taskFolder(conversation folder)`, and returns the launch's
    /// session settings.
    private func restoreAntigravity(
        taskFolder: (URL) -> String
    ) async throws -> (rootURL: URL, cwd: String, settings: [String: Any]) {
        let fixture = try makeRuntimeResumeFixture()
        let panelID = UUID()
        let workspaceID = UUID()
        let record = ManagedAgentResumeRecord(
            agent: .antigravity, nativeSessionID: UUID().uuidString.lowercased(),
            sessionFilePath: fixture.sessionFileURL.path, cwd: fixture.cwdURL.path, capturedAt: Date()
        )
        var state = makeRuntimeResumeState(
            windowID: UUID(), workspaceID: workspaceID, panelID: panelID, resumeRecord: record, profileBinding: nil
        )
        state.workspacesByID[workspaceID]?.taskID = UUID()
        let store = AppStore(state: state, persistTerminalFontPreference: false)
        let registry = TerminalRuntimeRegistry()
        let profiles = makeRuntimeResumeProfileProvider()
        let sessions = SessionRuntimeStore()
        sessions.bind(store: store)
        let launchesURL = fixture.rootURL.appendingPathComponent("launches")
        let planner = ManagedAgentLaunchPlanner(
            store: store, sessionRuntimeStore: sessions, cliExecutablePathProvider: { "/bin/sh" },
            socketPathProvider: { "/tmp/toastty-tests.sock" }, readVisibleText: { _ in nil },
            promptState: { _ in .unavailable },
            managedAgentLaunchArtifactStore: ManagedAgentLaunchArtifactStore(rootDirectoryURL: launchesURL)
        )
        let taskFolders = FixedTaskFolders(taskFolder(fixture.cwdURL))
        planner.taskFolders = taskFolders
        registry.setTerminalProfileProvider(profiles, restoredTerminalPanelIDs: [panelID])
        registry.setRestoredManagedLaunchPlanner(planner)
        registry.bind(sessionLifecycleTracker: sessions)
        registry.bind(store: store)
        var submitted: String?
        registry.setRestoredManagedLaunchSubmitterForTesting { command, _ in
            submitted = command
            return .delivered
        }
        let configuration = registry.surfaceLaunchConfiguration(for: panelID)
        XCTAssertNil(configuration.initialInput)
        XCTAssertEqual(configuration.workingDirectoryOverride, record.cwd)
        registry.markInitialSurfaceLaunchCompleted(for: panelID)
        await Task.yield()
        await Task.yield()
        let command = try restoredCommand(from: configuration, submittedInput: submitted)
        XCTAssertTrue(command.contains("agy --settings "))
        XCTAssertTrue(command.contains("--add-dir "))
        XCTAssertTrue(command.contains("--conversation \(record.nativeSessionID)"))
        XCTAssertEqual(sessions.sessionRegistry.activeSession(for: panelID)?.agent, .antigravity)
        let launches = try FileManager.default.contentsOfDirectory(atPath: launchesURL.path)
            .filter { $0.hasPrefix("toastty-antigravity-launch-") }
        XCTAssertEqual(launches.count, 1)
        let settingsURL = launchesURL.appendingPathComponent(try XCTUnwrap(launches.first))
            .appendingPathComponent("settings.json")
        let settings = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: settingsURL)) as? [String: Any]
        )
        withExtendedLifetime((profiles, planner, taskFolders)) {}
        return (fixture.rootURL, record.cwd, settings)
    }

    #if TOASTTY_HAS_GHOSTTY_KIT
    func testLargeRestorePrioritizesInteractivePanelsAndDrainsRemainingResumesOnce() async throws {
        let fixture = try makeRuntimeResumeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let windowID = UUID()
        let panels = (0..<13).map { _ in UUID() }
        let workspaces = panels.map { _ in UUID() }
        var state = AppState.bootstrap()
        for (index, panelID) in panels.enumerated() {
            let workspaceID = workspaces[index]
            let record = ManagedAgentResumeRecord(
                agent: .codex,
                nativeSessionID: UUID().uuidString.lowercased(),
                sessionFilePath: fixture.sessionFileURL.path,
                cwd: fixture.cwdURL.path,
                capturedAt: Date()
            )
            let single = makeRuntimeResumeState(
                windowID: windowID, workspaceID: workspaceID, panelID: panelID,
                resumeRecord: record, profileBinding: nil
            )
            if index == 0 {
                state = single
            } else {
                state.windows[0].workspaceIDs.append(workspaceID)
                state.workspacesByID[workspaceID] = single.workspacesByID[workspaceID]
            }
        }
        state.workspacesByID[workspaces[1]]?.isCoordinator = true
        state.workspacesByID[workspaces[1]]?.coordinatorPanelID = panels[1]
        let store = AppStore(state: state, persistTerminalFontPreference: false)
        let registry = TerminalRuntimeRegistry()
        let sessions = SessionRuntimeStore()
        sessions.bind(store: store)
        let profiles = makeRuntimeResumeProfileProvider()
        let planner = makeRestoredManagedLaunchPlanner(store: store, sessionRuntimeStore: sessions)
        registry.setTerminalProfileProvider(
            profiles, restoredTerminalPanelIDs: Set(panels), restoredBackgroundAgentCount: panels.count - 2
        )
        registry.bind(sessionLifecycleTracker: sessions)
        registry.setRestoredManagedLaunchPlanner(planner)
        registry.bind(store: store)
        registry.setAutomationPromptStateHandlerForTesting { _ in .idleAtPrompt }
        let delivered = expectation(description: "Each live pane submitted once")
        delivered.expectedFulfillmentCount = panels.count - 1
        var submissions: [(id: UUID, time: ContinuousClock.Instant)] = []
        registry.setAutomationSendTextHandlerForTesting { _, submit, panelID, focusPolicy in
            XCTAssertTrue(submit)
            XCTAssertEqual(focusPolicy, panelID == panels[12] ? .focusTarget : .preserveFirstResponder)
            submissions.append((panelID, .now))
            delivered.fulfill()
            return true
        }

        // All plans exist before the surfaces report completion. Deliver the
        // two priority callbacks last, then focus one waiter and close another.
        for panelID in panels {
            _ = registry.surfaceLaunchConfiguration(for: panelID)
        }
        let start = ContinuousClock.now
        for panelID in panels.dropFirst(2) + panels.prefix(2) {
            registry.markInitialSurfaceLaunchCompleted(for: panelID)
            registry.markInitialSurfaceLaunchCompleted(for: panelID)
        }
        XCTAssertTrue(store.send(.selectWorkspace(windowID: windowID, workspaceID: workspaces[12])))
        XCTAssertTrue(store.send(.closeWorkspace(workspaceID: workspaces[11])))
        await fulfillment(of: [delivered], timeout: 5)
        withExtendedLifetime((profiles, planner)) {}
        XCTAssertEqual(Set(submissions.prefix(3).map(\.id)), [panels[0], panels[1], panels[12]])
        XCTAssertEqual(Set(submissions.dropFirst(3).prefix(8).map(\.id)), Set(panels[2...9]))
        XCTAssertEqual(submissions.last?.id, panels[10])
        let last = try XCTUnwrap(submissions.last)
        XCTAssertGreaterThanOrEqual(start.duration(to: last.time), .milliseconds(500))
    }
    #endif

    /// Restoring many panes on a busy computer can keep a terminal from
    /// accepting input for more than five seconds. The agent must still resume.
    func testRestoredAgentResumesInATerminalThatIsNotReadyForSeveralSeconds() async throws {
        let fixture = try makeRuntimeResumeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let panelID = UUID()
        let record = ManagedAgentResumeRecord(
            agent: .codex,
            nativeSessionID: UUID().uuidString.lowercased(),
            sessionFilePath: fixture.sessionFileURL.path,
            cwd: fixture.cwdURL.path,
            capturedAt: Date()
        )
        let store = AppStore(
            state: makeRuntimeResumeState(
                windowID: UUID(), workspaceID: UUID(), panelID: panelID,
                resumeRecord: record, profileBinding: nil
            ),
            persistTerminalFontPreference: false
        )
        let registry = TerminalRuntimeRegistry()
        let sessions = SessionRuntimeStore()
        sessions.bind(store: store)
        let profiles = makeRuntimeResumeProfileProvider()
        let planner = makeRestoredManagedLaunchPlanner(store: store, sessionRuntimeStore: sessions)
        registry.setTerminalProfileProvider(profiles, restoredTerminalPanelIDs: [panelID])
        registry.bind(sessionLifecycleTracker: sessions)
        registry.setRestoredManagedLaunchPlanner(planner)
        registry.bind(store: store)
        let delivered = expectation(description: "The late terminal gets its resume command")
        let start = ContinuousClock.now
        registry.setRestoredManagedLaunchSubmitterForTesting { _, _ in
            guard start.duration(to: .now) > .seconds(6) else { return .unavailable }
            delivered.fulfill()
            return .delivered
        }

        _ = registry.surfaceLaunchConfiguration(for: panelID)
        registry.markInitialSurfaceLaunchCompleted(for: panelID)
        await fulfillment(of: [delivered], timeout: 15)
        withExtendedLifetime((profiles, planner)) {}
        XCTAssertEqual(sessions.sessionRegistry.activeSession(for: panelID)?.agent, .codex)
    }

    #if TOASTTY_HAS_GHOSTTY_KIT
    func testSurfaceLaunchConfigurationUsesValidManagedAgentResumeRecordForRestoredPanel() async throws {
        let fixture = try makeRuntimeResumeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let panelID = UUID()
        let workspaceID = UUID()
        let windowID = UUID()
        let record = ManagedAgentResumeRecord(
            agent: .codex,
            nativeSessionID: "019e2823-f520-7690-91b6-cd84eb52dd8a",
            sessionFilePath: fixture.sessionFileURL.path,
            cwd: fixture.cwdURL.path,
            capturedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let store = AppStore(
            state: makeRuntimeResumeState(
                windowID: windowID,
                workspaceID: workspaceID,
                panelID: panelID,
                resumeRecord: record,
                profileBinding: TerminalProfileBinding(profileID: "zmx")
            ),
            persistTerminalFontPreference: false
        )
        let registry = TerminalRuntimeRegistry()
        let profileProvider = makeRuntimeResumeProfileProvider()
        let sessionRuntimeStore = SessionRuntimeStore()
        sessionRuntimeStore.bind(store: store)
        let agentCatalogProvider = TestAgentCatalogProvider(
            profiles: [
                AgentProfile(
                    id: "codex",
                    displayName: "Codex",
                    argv: ["agent-safehouse", "--workdir=/tmp/repo", "codex"]
                ),
            ]
        )
        registry.setTerminalProfileProvider(profileProvider, restoredTerminalPanelIDs: [panelID])
        registry.setAgentCatalogProvider(agentCatalogProvider)
        registry.bind(sessionLifecycleTracker: sessionRuntimeStore)
        let restoredManagedLaunchPlanner = makeRestoredManagedLaunchPlanner(
            store: store,
            sessionRuntimeStore: sessionRuntimeStore
        )
        registry.setRestoredManagedLaunchPlanner(restoredManagedLaunchPlanner)
        registry.bind(store: store)

        var submittedCommand: String?
        registry.setRestoredManagedLaunchSubmitterForTesting { command, submittedPanelID in
            XCTAssertEqual(submittedPanelID, panelID)
            submittedCommand = command
            return .delivered
        }

        let launchConfiguration = registry.surfaceLaunchConfiguration(for: panelID)

        XCTAssertNil(launchConfiguration.initialInput)
        XCTAssertEqual(launchConfiguration.workingDirectoryOverride, fixture.cwdURL.path)
        XCTAssertEqual(launchConfiguration.environmentVariables["TOASTTY_LAUNCH_REASON"], "restore")
        XCTAssertEqual(launchConfiguration.environmentVariables["TOASTTY_MANAGED_AGENT_RESUME_PROVIDER"], "codex")
        XCTAssertEqual(launchConfiguration.environmentVariables["TOASTTY_MANAGED_AGENT_NATIVE_SESSION_ID"], record.nativeSessionID)
        XCTAssertNil(launchConfiguration.environmentVariables["TOASTTY_MANAGED_AGENT_SHIM_BYPASS"])
        XCTAssertNil(launchConfiguration.environmentVariables["TOASTTY_SESSION_ID"])
        XCTAssertNil(launchConfiguration.environmentVariables["TOASTTY_TERMINAL_PROFILE_ID"])
        let activeSession = try XCTUnwrap(sessionRuntimeStore.sessionRegistry.activeSession(for: panelID))
        XCTAssertEqual(activeSession.agent, .codex)
        XCTAssertTrue(activeSession.isStartingRestore)
        XCTAssertNil(activeSession.status)
        XCTAssertEqual(sessionRuntimeStore.panelStatus(for: panelID)?.status.detail, "Starting")
        XCTAssertTrue(registry.handleRuntimeMetadataAction(
            .commandFinished(exitCode: 1), workspaceID: workspaceID, panelID: panelID,
            state: store.state, store: store
        ))
        XCTAssertEqual(sessionRuntimeStore.sessionRegistry.activeSession(for: panelID)?.sessionID, activeSession.sessionID)
        guard case .terminal(let terminal)? = store.state.workspacesByID[workspaceID]?.panelState(for: panelID) else {
            return XCTFail("Expected a restored terminal")
        }
        XCTAssertEqual(terminal.resumeRecord, record)

        registry.markInitialSurfaceLaunchCompleted(for: panelID)
        await Task.yield()
        await Task.yield()
        let command = try restoredCommand(from: launchConfiguration, submittedInput: submittedCommand)
        XCTAssertTrue(command.contains("TOASTTY_SESSION_ID="))
        XCTAssertTrue(command.contains("TOASTTY_MANAGED_AGENT_SHIM_BYPASS=1"))
        XCTAssertTrue(command.contains("codex -c "))
        XCTAssertTrue(command.contains("resume 019e2823-f520-7690-91b6-cd84eb52dd8a"))

        let pendingConfiguration = registry.surfaceLaunchConfiguration(for: panelID)
        XCTAssertEqual(pendingConfiguration.environmentVariables["TOASTTY_MANAGED_AGENT_RESUME_PROVIDER"], "codex")
        XCTAssertEqual(pendingConfiguration.environmentVariables["TOASTTY_MANAGED_AGENT_NATIVE_SESSION_ID"], record.nativeSessionID)

        XCTAssertTrue(sessionRuntimeStore.sessionRegistry.activeSession(for: panelID)?.isStartingRestore == true)
        sessionRuntimeStore.noteStartReportFromHook(sessionID: activeSession.sessionID, nativeSessionID: UUID().uuidString)
        XCTAssertTrue(sessionRuntimeStore.sessionRegistry.activeSession(for: panelID)?.isStartingRestore == true)
        sessionRuntimeStore.noteStartReportFromHook(sessionID: activeSession.sessionID, nativeSessionID: record.nativeSessionID)
        XCTAssertEqual(sessionRuntimeStore.sessionRegistry.activeSession(for: panelID)?.status?.kind, .idle)
        XCTAssertTrue(registry.handleRuntimeMetadataAction(
            .commandFinished(exitCode: 0), workspaceID: workspaceID, panelID: panelID,
            state: store.state, store: store
        ))
        XCTAssertNil(sessionRuntimeStore.sessionRegistry.activeSession(for: panelID))
        guard case .terminal(let stopped)? = store.state.workspacesByID[workspaceID]?.panelState(for: panelID) else {
            return XCTFail("Expected a terminal after the provider exited")
        }
        XCTAssertNil(stopped.resumeRecord)
    }
    #endif

    #if TOASTTY_HAS_GHOSTTY_KIT
    /// Codex's hooks report nothing when `codex resume` opens its prompt. Its
    /// chat's idle report in the terminal ends the restore instead.
    func testRestoredCodexLeavesStartingWhenItsChatReportsIdle() async throws {
        let fixture = try makeRuntimeResumeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let windowID = UUID()
        // 0: Codex starts. 1: the resume command ends. 2: a command that ran
        // before the resume command was typed ends, then Codex starts.
        let panels = [UUID(), UUID(), UUID()]
        let workspaces = [UUID(), UUID(), UUID()]
        var state = AppState.bootstrap()
        for index in panels.indices {
            let record = ManagedAgentResumeRecord(
                agent: .codex,
                nativeSessionID: UUID().uuidString.lowercased(),
                sessionFilePath: fixture.sessionFileURL.path,
                cwd: fixture.cwdURL.path,
                capturedAt: Date(timeIntervalSince1970: 1_700_000_000)
            )
            let single = makeRuntimeResumeState(
                windowID: windowID, workspaceID: workspaces[index], panelID: panels[index],
                resumeRecord: record, profileBinding: nil
            )
            if index == 0 {
                state = single
            } else {
                state.windows[0].workspaceIDs.append(workspaces[index])
                state.workspacesByID[workspaces[index]] = single.workspacesByID[workspaces[index]]
            }
        }
        let store = AppStore(state: state, persistTerminalFontPreference: false)
        let registry = TerminalRuntimeRegistry()
        let sessions = SessionRuntimeStore()
        sessions.bind(store: store)
        let profiles = makeRuntimeResumeProfileProvider()
        let planner = makeRestoredManagedLaunchPlanner(store: store, sessionRuntimeStore: sessions)
        registry.setTerminalProfileProvider(profiles, restoredTerminalPanelIDs: Set(panels))
        registry.bind(sessionLifecycleTracker: sessions)
        registry.setRestoredManagedLaunchPlanner(planner)
        registry.bind(store: store)
        registry.setAutomationPromptStateHandlerForTesting { $0 == panels[2] ? .busy : .idleAtPrompt }
        var submitted: [UUID] = []
        registry.setRestoredManagedLaunchSubmitterForTesting { _, panelID in
            submitted.append(panelID)
            return .delivered
        }
        func send(_ intent: GhosttyRuntimeAction.Intent, to index: Int) {
            XCTAssertTrue(registry.handleRuntimeMetadataAction(
                intent, workspaceID: workspaces[index], panelID: panels[index], state: store.state, store: store
            ))
        }
        func report(_ state: TerminalProgramStatusReport.State, app: String? = "codex", id: String? = nil, to index: Int) {
            send(.programStatus(.report(.init(state: state, id: id, app: app))), to: index)
        }
        func isStarting(_ index: Int) -> Bool {
            sessions.sessionRegistry.activeSession(for: panels[index])?.isStartingRestore == true
        }

        for panelID in panels {
            _ = registry.surfaceLaunchConfiguration(for: panelID)
        }
        // Toastty has not typed the resume command, so no Codex of this launch runs.
        report(.idle, to: 0)
        XCTAssertTrue(isStarting(0))
        for panelID in panels {
            registry.markInitialSurfaceLaunchCompleted(for: panelID)
        }
        await Task.yield()
        await Task.yield()
        XCTAssertEqual(Set(submitted), Set(panels))

        // Another program's report, a child record and a running turn are not Codex's open prompt.
        report(.idle, app: nil, to: 0)
        report(.idle, app: "other", to: 0)
        report(.idle, id: "startup/trust", to: 0)
        report(.working, to: 0)
        XCTAssertTrue(isStarting(0))
        report(.idle, to: 0)
        let released = try XCTUnwrap(sessions.sessionRegistry.activeSession(for: panels[0]))
        XCTAssertFalse(released.isStartingRestore)
        XCTAssertEqual(released.status, SessionStatus(kind: .idle, summary: "Waiting", detail: "Ready for prompt"))
        // Codex 0.173 reports working while its MCP servers start, then idle
        // again. The session stays released and ready for a held message.
        report(.working, to: 0)
        report(.idle, to: 0)
        let afterStartup = try XCTUnwrap(sessions.sessionRegistry.activeSession(for: panels[0]))
        XCTAssertFalse(afterStartup.isStartingRestore)
        XCTAssertEqual(afterStartup.status, released.status)

        // The resume command ended or never started Codex, so a later report
        // can come from another process. The saved conversation stays.
        send(.commandFinished(exitCode: 1), to: 1)
        report(.idle, to: 1)
        XCTAssertTrue(isStarting(1))
        guard case .terminal(let terminal)? = store.state.workspacesByID[workspaces[1]]?.panelState(for: panels[1]) else {
            return XCTFail("Expected a restored terminal")
        }
        XCTAssertNotNil(terminal.resumeRecord)

        // The shell then shows its prompt and runs the typed resume command.
        send(.commandFinished(exitCode: 0), to: 2)
        send(.programStatus(.prompt), to: 2)
        report(.idle, to: 2)
        XCTAssertFalse(isStarting(2))
        withExtendedLifetime((profiles, planner)) {}
    }
    #endif

    func testSurfaceLaunchConfigurationRestoresWorkspaceScopeForRestoredPanel() async throws {
        let fixture = try makeRuntimeResumeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let panelID = UUID()
        let workspaceID = UUID()
        let scopedWorkspaceID = UUID()
        let staleWorkspaceID = UUID()
        let windowID = UUID()
        let record = ManagedAgentResumeRecord(
            agent: .codex,
            nativeSessionID: "019e2823-f520-7690-91b6-cd84eb52dd8a",
            sessionFilePath: fixture.sessionFileURL.path,
            cwd: fixture.cwdURL.path,
            capturedAt: Date(timeIntervalSince1970: 1_700_000_000),
            scopedWorkspaceIDs: [scopedWorkspaceID, staleWorkspaceID]
        )
        let store = AppStore(
            state: makeRuntimeResumeState(
                windowID: windowID,
                workspaceID: workspaceID,
                panelID: panelID,
                resumeRecord: record,
                profileBinding: TerminalProfileBinding(profileID: "zmx"),
                additionalWorkspaceID: scopedWorkspaceID
            ),
            persistTerminalFontPreference: false
        )
        let registry = TerminalRuntimeRegistry()
        let profileProvider = makeRuntimeResumeProfileProvider()
        let sessionRuntimeStore = SessionRuntimeStore()
        sessionRuntimeStore.bind(store: store)
        let agentCatalogProvider = TestAgentCatalogProvider(
            profiles: [
                AgentProfile(
                    id: "codex",
                    displayName: "Codex",
                    argv: ["agent-safehouse", "--workdir=/tmp/repo", "codex"]
                ),
            ]
        )
        registry.setTerminalProfileProvider(profileProvider, restoredTerminalPanelIDs: [panelID])
        registry.setAgentCatalogProvider(agentCatalogProvider)
        registry.bind(sessionLifecycleTracker: sessionRuntimeStore)
        let restoredManagedLaunchPlanner = makeRestoredManagedLaunchPlanner(
            store: store,
            sessionRuntimeStore: sessionRuntimeStore
        )
        registry.setRestoredManagedLaunchPlanner(restoredManagedLaunchPlanner)
        registry.bind(store: store)

        _ = registry.surfaceLaunchConfiguration(for: panelID)

        let activeSession = try XCTUnwrap(sessionRuntimeStore.sessionRegistry.activeSession(for: panelID))
        XCTAssertEqual(activeSession.scopedWorkspaceIDs, Set([scopedWorkspaceID]))
        XCTAssertEqual(
            sessionRuntimeStore.effectiveWorkspaceScope(sessionID: activeSession.sessionID),
            Set([workspaceID, scopedWorkspaceID])
        )
        XCTAssertTrue(sessionRuntimeStore.isWorkspaceScoped(sessionID: activeSession.sessionID))
    }

    #if TOASTTY_HAS_GHOSTTY_KIT
    func testSurfaceLaunchConfigurationUsesValidClaudeResumeRecordForRestoredPanel() async throws {
        let fixture = try makeRuntimeResumeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let panelID = UUID()
        let workspaceID = UUID()
        let windowID = UUID()
        let record = ManagedAgentResumeRecord(
            agent: .claude,
            nativeSessionID: "db4f311b-12d0-4f61-ba81-0ae44ed10492",
            sessionFilePath: fixture.sessionFileURL.path,
            cwd: fixture.cwdURL.path,
            capturedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let store = AppStore(
            state: makeRuntimeResumeState(
                windowID: windowID,
                workspaceID: workspaceID,
                panelID: panelID,
                resumeRecord: record,
                profileBinding: nil
            ),
            persistTerminalFontPreference: false
        )
        let registry = TerminalRuntimeRegistry()
        let sessionRuntimeStore = SessionRuntimeStore()
        sessionRuntimeStore.bind(store: store)
        let profileProvider = makeRuntimeResumeProfileProvider()
        registry.setTerminalProfileProvider(profileProvider, restoredTerminalPanelIDs: [panelID])
        registry.bind(sessionLifecycleTracker: sessionRuntimeStore)
        let restoredManagedLaunchPlanner = makeRestoredManagedLaunchPlanner(
            store: store,
            sessionRuntimeStore: sessionRuntimeStore
        )
        registry.setRestoredManagedLaunchPlanner(restoredManagedLaunchPlanner)
        registry.bind(store: store)

        var submittedCommand: String?
        registry.setRestoredManagedLaunchSubmitterForTesting { command, submittedPanelID in
            XCTAssertEqual(submittedPanelID, panelID)
            submittedCommand = command
            return .delivered
        }

        let launchConfiguration = registry.surfaceLaunchConfiguration(for: panelID)

        XCTAssertNil(launchConfiguration.initialInput)
        XCTAssertNil(launchConfiguration.environmentVariables["TOASTTY_MANAGED_AGENT_SHIM_BYPASS"])
        XCTAssertEqual(launchConfiguration.environmentVariables["TOASTTY_MANAGED_AGENT_RESUME_PROVIDER"], "claude")
        XCTAssertEqual(launchConfiguration.environmentVariables["TOASTTY_MANAGED_AGENT_NATIVE_SESSION_ID"], record.nativeSessionID)
        XCTAssertNil(launchConfiguration.environmentVariables["TOASTTY_SESSION_ID"])
        XCTAssertEqual(launchConfiguration.workingDirectoryOverride, fixture.cwdURL.path)
        let activeSession = try XCTUnwrap(sessionRuntimeStore.sessionRegistry.activeSession(for: panelID))
        XCTAssertEqual(activeSession.agent, .claude)
        XCTAssertTrue(activeSession.isStartingRestore)
        XCTAssertNil(activeSession.status)

        registry.markInitialSurfaceLaunchCompleted(for: panelID)
        await Task.yield()
        await Task.yield()
        let command = try restoredCommand(from: launchConfiguration, submittedInput: submittedCommand)
        XCTAssertTrue(command.contains("TOASTTY_SESSION_ID="))
        XCTAssertTrue(command.contains("TOASTTY_MANAGED_AGENT_SHIM_BYPASS=1"))
        XCTAssertTrue(command.contains("claude --settings "))
        XCTAssertTrue(command.contains("--resume db4f311b-12d0-4f61-ba81-0ae44ed10492"))
        // The shell has not started the typed command yet, so its prompt must
        // not end the restored session.
        XCTAssertTrue(sessionRuntimeStore.isAwaitingManagedLaunchCommandStart(panelID: panelID, at: Date()))
        // Only Claude's start hook ends a Claude restore, not a report in its terminal.
        for app in ["claude", "codex"] {
            XCTAssertTrue(registry.handleRuntimeMetadataAction(
                .programStatus(.report(.init(state: .idle, app: app))), workspaceID: workspaceID, panelID: panelID,
                state: store.state, store: store
            ))
        }
        XCTAssertTrue(sessionRuntimeStore.sessionRegistry.activeSession(for: panelID)?.isStartingRestore == true)
    }
    #endif

    func testSurfaceLaunchConfigurationUsesValidPiResumeRecordForRestoredPanel() throws {
        AgentLaunchInstrumentation.piExtensionPathProviderForTesting = { "/toastty/pi-extension.js" }
        defer { AgentLaunchInstrumentation.piExtensionPathProviderForTesting = nil }
        let fixture = try makeRuntimeResumeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let panelID = UUID()
        let workspaceID = UUID()
        let windowID = UUID()
        let record = ManagedAgentResumeRecord(
            agent: .pi,
            nativeSessionID: "019e31af-e0ed-718b-a695-37afddc7e494",
            sessionFilePath: fixture.sessionFileURL.path,
            cwd: fixture.cwdURL.path,
            capturedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let store = AppStore(
            state: makeRuntimeResumeState(
                windowID: windowID,
                workspaceID: workspaceID,
                panelID: panelID,
                resumeRecord: record,
                profileBinding: TerminalProfileBinding(profileID: "zmx")
            ),
            persistTerminalFontPreference: false
        )
        let registry = TerminalRuntimeRegistry()
        let profileProvider = makeRuntimeResumeProfileProvider()
        let sessionRuntimeStore = SessionRuntimeStore()
        sessionRuntimeStore.bind(store: store)
        let agentCatalogProvider = TestAgentCatalogProvider(
            profiles: [
                AgentProfile(
                    id: "pi",
                    displayName: "Pi",
                    argv: ["agent-safehouse", "--workdir=/tmp/repo", "pi"]
                ),
            ]
        )
        registry.setTerminalProfileProvider(profileProvider, restoredTerminalPanelIDs: [panelID])
        registry.setAgentCatalogProvider(agentCatalogProvider)
        registry.bind(sessionLifecycleTracker: sessionRuntimeStore)
        let restoredManagedLaunchPlanner = makeRestoredManagedLaunchPlanner(
            store: store,
            sessionRuntimeStore: sessionRuntimeStore
        )
        registry.setRestoredManagedLaunchPlanner(restoredManagedLaunchPlanner)
        registry.bind(store: store)

        let launchConfiguration = registry.surfaceLaunchConfiguration(for: panelID)

        XCTAssertNil(launchConfiguration.initialInput)
        XCTAssertEqual(launchConfiguration.workingDirectoryOverride, fixture.cwdURL.path)
        XCTAssertEqual(launchConfiguration.environmentVariables["TOASTTY_LAUNCH_REASON"], "restore")
        XCTAssertEqual(launchConfiguration.environmentVariables["TOASTTY_MANAGED_AGENT_RESUME_PROVIDER"], "pi")
        XCTAssertEqual(
            launchConfiguration.environmentVariables["TOASTTY_MANAGED_AGENT_NATIVE_SESSION_ID"],
            "019e31af-e0ed-718b-a695-37afddc7e494"
        )
        XCTAssertNil(launchConfiguration.environmentVariables["TOASTTY_MANAGED_AGENT_SHIM_BYPASS"])
        XCTAssertNil(launchConfiguration.environmentVariables["TOASTTY_SESSION_ID"])
        XCTAssertNil(launchConfiguration.environmentVariables["TOASTTY_TERMINAL_PROFILE_ID"])
        let activeSession = try XCTUnwrap(sessionRuntimeStore.sessionRegistry.activeSession(for: panelID))
        XCTAssertEqual(activeSession.agent, .pi)
        XCTAssertTrue(activeSession.isStartingRestore)
        XCTAssertNil(activeSession.status)
    }

    func testSurfaceLaunchConfigurationUsesValidOpenCodeFamilyResumeRecordsForRestoredPanel() async throws {
        for scenario in [
            (agent: AgentKind.opencode, commandName: "opencode", nativeSessionID: "ses_provider"),
            (agent: AgentKind.mimocode, commandName: "mimo", nativeSessionID: "ses_mimo"),
        ] {
            let fixture = try makeRuntimeResumeFixture()
            defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
            let panelID = UUID()
            let workspaceID = UUID()
            let windowID = UUID()
            let record = ManagedAgentResumeRecord(
                agent: scenario.agent,
                nativeSessionID: scenario.nativeSessionID,
                sessionFilePath: fixture.sessionFileURL.path,
                cwd: fixture.cwdURL.path,
                capturedAt: Date(timeIntervalSince1970: 1_700_000_000)
            )
            let store = AppStore(
                state: makeRuntimeResumeState(
                    windowID: windowID,
                    workspaceID: workspaceID,
                    panelID: panelID,
                    resumeRecord: record,
                    profileBinding: TerminalProfileBinding(profileID: "zmx")
                ),
                persistTerminalFontPreference: false
            )
            let registry = TerminalRuntimeRegistry()
            let profileProvider = makeRuntimeResumeProfileProvider()
            let sessionRuntimeStore = SessionRuntimeStore()
            sessionRuntimeStore.bind(store: store)
            let agentCatalogProvider = TestAgentCatalogProvider(
                profiles: [
                    AgentProfile(
                        id: scenario.agent.rawValue,
                        displayName: scenario.agent.displayName,
                        argv: ["agent-safehouse", "--workdir=/tmp/repo", scenario.commandName]
                    ),
                ]
            )
            registry.setTerminalProfileProvider(profileProvider, restoredTerminalPanelIDs: [panelID])
            registry.setAgentCatalogProvider(agentCatalogProvider)
            registry.bind(sessionLifecycleTracker: sessionRuntimeStore)
            let restoredManagedLaunchPlanner = makeRestoredManagedLaunchPlanner(
                store: store,
                sessionRuntimeStore: sessionRuntimeStore
            )
            registry.setRestoredManagedLaunchPlanner(restoredManagedLaunchPlanner)
            registry.bind(store: store)

            var submittedCommand: String?
            registry.setRestoredManagedLaunchSubmitterForTesting { command, submittedPanelID in
                XCTAssertEqual(submittedPanelID, panelID, scenario.commandName)
                submittedCommand = command
                return .delivered
            }

            let launchConfiguration = registry.surfaceLaunchConfiguration(for: panelID)

            XCTAssertNil(launchConfiguration.initialInput, scenario.commandName)
            XCTAssertEqual(launchConfiguration.workingDirectoryOverride, fixture.cwdURL.path, scenario.commandName)
            XCTAssertEqual(
                launchConfiguration.environmentVariables["TOASTTY_MANAGED_AGENT_RESUME_PROVIDER"],
                scenario.agent.rawValue,
                scenario.commandName
            )
            XCTAssertEqual(
                launchConfiguration.environmentVariables["TOASTTY_MANAGED_AGENT_NATIVE_SESSION_ID"],
                scenario.nativeSessionID,
                scenario.commandName
            )
            let activeSession = try XCTUnwrap(
                sessionRuntimeStore.sessionRegistry.activeSession(for: panelID),
                scenario.commandName
            )
            XCTAssertEqual(activeSession.agent, scenario.agent, scenario.commandName)

            registry.markInitialSurfaceLaunchCompleted(for: panelID)
            await Task.yield()
            await Task.yield()
            let command = try restoredCommand(from: launchConfiguration, submittedInput: submittedCommand)
            XCTAssertTrue(command.contains("TOASTTY_SESSION_ID="), scenario.commandName)
            XCTAssertTrue(command.contains("TOASTTY_MANAGED_AGENT_SHIM_BYPASS=1"), scenario.commandName)
            XCTAssertTrue(
                command.contains("\(scenario.commandName) --session \(scenario.nativeSessionID)"),
                scenario.commandName
            )
        }
    }

    func testSurfaceLaunchConfigurationReusesPendingRestoredManagedLaunchForPanel() throws {
        let fixture = try makeRuntimeResumeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let panelID = UUID()
        let workspaceID = UUID()
        let windowID = UUID()
        let record = ManagedAgentResumeRecord(
            agent: .codex,
            nativeSessionID: "019e2823-f520-7690-91b6-cd84eb52dd8a",
            sessionFilePath: fixture.sessionFileURL.path,
            cwd: fixture.cwdURL.path,
            capturedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let store = AppStore(
            state: makeRuntimeResumeState(
                windowID: windowID,
                workspaceID: workspaceID,
                panelID: panelID,
                resumeRecord: record,
                profileBinding: nil
            ),
            persistTerminalFontPreference: false
        )
        let registry = TerminalRuntimeRegistry()
        let sessionRuntimeStore = SessionRuntimeStore()
        sessionRuntimeStore.bind(store: store)
        let profileProvider = makeRuntimeResumeProfileProvider()
        registry.setTerminalProfileProvider(profileProvider, restoredTerminalPanelIDs: [panelID])
        registry.bind(sessionLifecycleTracker: sessionRuntimeStore)
        let restoredManagedLaunchPlanner = makeRestoredManagedLaunchPlanner(
            store: store,
            sessionRuntimeStore: sessionRuntimeStore
        )
        registry.setRestoredManagedLaunchPlanner(restoredManagedLaunchPlanner)
        registry.bind(store: store)

        let firstConfiguration = registry.surfaceLaunchConfiguration(for: panelID)
        let firstSessionID = try XCTUnwrap(sessionRuntimeStore.sessionRegistry.activeSession(for: panelID)?.sessionID)
        let secondConfiguration = registry.surfaceLaunchConfiguration(for: panelID)

        XCTAssertEqual(secondConfiguration, firstConfiguration)
        XCTAssertEqual(sessionRuntimeStore.sessionRegistry.sessionOrder, [firstSessionID])
    }

    func testSurfaceLaunchConfigurationStripsResumeCommandWhenManagedLaunchPlannerUnavailable() throws {
        let fixture = try makeRuntimeResumeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let panelID = UUID()
        let workspaceID = UUID()
        let windowID = UUID()
        let record = ManagedAgentResumeRecord(
            agent: .codex,
            nativeSessionID: "019e2823-f520-7690-91b6-cd84eb52dd8a",
            sessionFilePath: fixture.sessionFileURL.path,
            cwd: fixture.cwdURL.path,
            capturedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let store = AppStore(
            state: makeRuntimeResumeState(
                windowID: windowID,
                workspaceID: workspaceID,
                panelID: panelID,
                resumeRecord: record,
                profileBinding: TerminalProfileBinding(profileID: "zmx")
            ),
            persistTerminalFontPreference: false
        )
        let registry = TerminalRuntimeRegistry()
        let profileProvider = makeRuntimeResumeProfileProvider()
        registry.setTerminalProfileProvider(profileProvider, restoredTerminalPanelIDs: [panelID])
        registry.bind(store: store)

        let launchConfiguration = registry.surfaceLaunchConfiguration(for: panelID)

        XCTAssertNil(launchConfiguration.initialInput)
        XCTAssertEqual(launchConfiguration.workingDirectoryOverride, fixture.cwdURL.path)
        XCTAssertEqual(launchConfiguration.environmentVariables["TOASTTY_LAUNCH_REASON"], "restore")
        XCTAssertEqual(launchConfiguration.environmentVariables["TOASTTY_MANAGED_AGENT_RESUME_PROVIDER"], "codex")
        XCTAssertEqual(launchConfiguration.environmentVariables["TOASTTY_MANAGED_AGENT_NATIVE_SESSION_ID"], record.nativeSessionID)
        XCTAssertNil(launchConfiguration.environmentVariables["TOASTTY_TERMINAL_PROFILE_ID"])
    }

    func testSurfaceLaunchConfigurationDiscardsPendingRestoredManagedLaunchWhenRecordBecomesInvalid() throws {
        let fixture = try makeRuntimeResumeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let panelID = UUID()
        let workspaceID = UUID()
        let windowID = UUID()
        let record = ManagedAgentResumeRecord(
            agent: .codex,
            nativeSessionID: "019e2823-f520-7690-91b6-cd84eb52dd8a",
            sessionFilePath: fixture.sessionFileURL.path,
            cwd: fixture.cwdURL.path,
            capturedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let store = AppStore(
            state: makeRuntimeResumeState(
                windowID: windowID,
                workspaceID: workspaceID,
                panelID: panelID,
                resumeRecord: record,
                profileBinding: TerminalProfileBinding(profileID: "zmx")
            ),
            persistTerminalFontPreference: false
        )
        let registry = TerminalRuntimeRegistry()
        let sessionRuntimeStore = SessionRuntimeStore()
        sessionRuntimeStore.bind(store: store)
        let profileProvider = makeRuntimeResumeProfileProvider()
        registry.setTerminalProfileProvider(profileProvider, restoredTerminalPanelIDs: [panelID])
        registry.bind(sessionLifecycleTracker: sessionRuntimeStore)
        let restoredManagedLaunchPlanner = makeRestoredManagedLaunchPlanner(
            store: store,
            sessionRuntimeStore: sessionRuntimeStore
        )
        registry.setRestoredManagedLaunchPlanner(restoredManagedLaunchPlanner)
        registry.bind(store: store)

        let restoredConfiguration = registry.surfaceLaunchConfiguration(for: panelID)
        let restoredSessionID = try XCTUnwrap(sessionRuntimeStore.sessionRegistry.activeSession(for: panelID)?.sessionID)
        try FileManager.default.removeItem(at: fixture.sessionFileURL)
        let fallbackConfiguration = registry.surfaceLaunchConfiguration(for: panelID)

        XCTAssertNil(restoredConfiguration.initialInput)
        XCTAssertEqual(fallbackConfiguration.initialInput, "zmx attach toastty.$TOASTTY_PANEL_ID")
        XCTAssertNil(sessionRuntimeStore.sessionRegistry.activeSession(for: panelID))
        XCTAssertFalse(try XCTUnwrap(sessionRuntimeStore.sessionRegistry.sessionsByID[restoredSessionID]).isActive)
    }

    func testSurfaceLaunchConfigurationClearsMissingSessionFileAndFallsBackToProfileStartup() throws {
        let fixture = try makeRuntimeResumeFixture(createSessionFile: false)
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let panelID = UUID()
        let workspaceID = UUID()
        let windowID = UUID()
        let record = ManagedAgentResumeRecord(
            agent: .codex,
            nativeSessionID: "019e2823-f520-7690-91b6-cd84eb52dd8a",
            sessionFilePath: fixture.sessionFileURL.path,
            cwd: fixture.cwdURL.path,
            capturedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let store = AppStore(
            state: makeRuntimeResumeState(
                windowID: windowID,
                workspaceID: workspaceID,
                panelID: panelID,
                resumeRecord: record,
                profileBinding: TerminalProfileBinding(profileID: "zmx")
            ),
            persistTerminalFontPreference: false
        )
        let registry = TerminalRuntimeRegistry()
        let profileProvider = makeRuntimeResumeProfileProvider()
        registry.setTerminalProfileProvider(profileProvider, restoredTerminalPanelIDs: [panelID])
        registry.bind(store: store)

        let launchConfiguration = registry.surfaceLaunchConfiguration(for: panelID)

        XCTAssertEqual(launchConfiguration.initialInput, "zmx attach toastty.$TOASTTY_PANEL_ID")
        XCTAssertEqual(launchConfiguration.environmentVariables["TOASTTY_TERMINAL_PROFILE_ID"], "zmx")
        guard case .terminal(let terminalState)? = store.state.workspacesByID[workspaceID]?.panels[panelID] else {
            XCTFail("expected terminal panel")
            return
        }
        XCTAssertNil(terminalState.resumeRecord)
    }

    #if TOASTTY_HAS_GHOSTTY_KIT
    /// A missing directory skips the resume but keeps the record, so a later
    /// restore can resume once the directory is back. The pane prints why; the
    /// notice's own finish must not clear the record, a later command's does.
    func testSurfaceLaunchConfigurationKeepsRecordAndPrintsNoticeWhenWorkingDirectoryIsMissing() throws {
        let fixture = try makeRuntimeResumeFixture(createCWD: false)
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let panelID = UUID()
        let workspaceID = UUID()
        let windowID = UUID()
        let record = ManagedAgentResumeRecord(
            agent: .codex,
            nativeSessionID: "019e2823-f520-7690-91b6-cd84eb52dd8a",
            sessionFilePath: fixture.sessionFileURL.path,
            cwd: fixture.cwdURL.path,
            capturedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let store = AppStore(
            state: makeRuntimeResumeState(
                windowID: windowID,
                workspaceID: workspaceID,
                panelID: panelID,
                resumeRecord: record,
                profileBinding: nil
            ),
            persistTerminalFontPreference: false
        )
        let registry = TerminalRuntimeRegistry()
        let profileProvider = makeRuntimeResumeProfileProvider()
        registry.setTerminalProfileProvider(profileProvider, restoredTerminalPanelIDs: [panelID])
        registry.bind(store: store)

        let launchConfiguration = registry.surfaceLaunchConfiguration(for: panelID)

        XCTAssertEqual(launchConfiguration.initialInput, " printf '%s\\n' \"$TOASTTY_RESTORE_NOTICE\"")
        let notice = try XCTUnwrap(launchConfiguration.environmentVariables["TOASTTY_RESTORE_NOTICE"])
        XCTAssertTrue(notice.hasPrefix("Toastty: \(fixture.cwdURL.path) no longer exists.\n"), notice)
        XCTAssertTrue(notice.hasSuffix("To resume it: codex resume 019e2823-f520-7690-91b6-cd84eb52dd8a"), notice)

        func resumeRecord() -> ManagedAgentResumeRecord? {
            guard case .terminal(let terminalState)? = store.state.workspacesByID[workspaceID]?.panels[panelID] else {
                XCTFail("expected terminal panel")
                return nil
            }
            return terminalState.resumeRecord
        }
        XCTAssertEqual(resumeRecord(), record)

        func finishCommand() {
            _ = registry.handleRuntimeMetadataAction(
                .commandFinished(exitCode: 0),
                workspaceID: workspaceID,
                panelID: panelID,
                state: store.state,
                store: store
            )
        }
        finishCommand()
        XCTAssertEqual(resumeRecord(), record, "The notice finishing must not clear the kept record")
        finishCommand()
        XCTAssertNil(resumeRecord(), "A later command in the pane clears the record as before")
    }
    #endif

    /// After a relaunch the coordinator's agent resumes in its restored
    /// terminal through a typed command. That command sets the
    /// coordinator's git ceiling, so the shell's startup files cannot
    /// replace it. A Codex coordinator's command also raises
    /// `project_doc_max_bytes`, as its first start does, so it reads all of
    /// its instructions, and passes the policy of its folder as developer
    /// instructions. A Claude coordinator's settings allow its outage
    /// approval. Another agent that someone started in the coordinator's
    /// terminal, in a folder with its own `policy.md`, gets neither the
    /// policy nor the approval. Another restored agent's command gets none
    /// of these.
    func testRestoredCoordinatorResumeCommandSetsTheCoordinatorEnvironmentOnly() async throws {
        let docLimit = "--config project_doc_max_bytes=\(CoordinatorFolder.codexProjectDocMaxBytes)"
        let policyRule = "- Outage: api.example.com may take one recovery step."
        for agent in [AgentKind.claude, .codex] {
            for (isCoordinator, runsInCoordinatorFolder) in [(true, true), (true, false), (false, false)] {
                let label = "agent: \(agent.rawValue), isCoordinator: \(isCoordinator), "
                    + "runsInCoordinatorFolder: \(runsInCoordinatorFolder)"
                let fixture = try makeRuntimeResumeFixture()
                defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
                let coordinatorDirectoryURL = runsInCoordinatorFolder
                    ? fixture.cwdURL
                    : fixture.rootURL.appendingPathComponent("coordinator", isDirectory: true)
                let gitCeiling = try XCTUnwrap(
                    CoordinatorFolder.gitEnvironment(for: coordinatorDirectoryURL)["GIT_CEILING_DIRECTORIES"]
                )
                try Data("# Coordinator policy\n\n## Unblocking\n\(policyRule)\n".utf8)
                    .write(to: fixture.cwdURL.appendingPathComponent("policy.md"))
                let panelID = UUID()
                let workspaceID = UUID()
                let nativeSessionID = agent == .codex
                    ? "019e2823-f520-7690-91b6-cd84eb52dd8a"
                    : "db4f311b-12d0-4f61-ba81-0ae44ed10492"
                let record = ManagedAgentResumeRecord(
                    agent: agent,
                    nativeSessionID: nativeSessionID,
                    sessionFilePath: fixture.sessionFileURL.path,
                    cwd: fixture.cwdURL.path,
                    capturedAt: Date(timeIntervalSince1970: 1_700_000_000)
                )
                var state = makeRuntimeResumeState(
                    windowID: UUID(),
                    workspaceID: workspaceID,
                    panelID: panelID,
                    resumeRecord: record,
                    profileBinding: nil
                )
                if isCoordinator {
                    state.workspacesByID[workspaceID]?.isCoordinator = true
                    state.workspacesByID[workspaceID]?.coordinatorPanelID = panelID
                }
                let store = AppStore(state: state, persistTerminalFontPreference: false)
                let registry = TerminalRuntimeRegistry()
                let sessionRuntimeStore = SessionRuntimeStore()
                sessionRuntimeStore.bind(store: store)
                // The registry holds both weakly.
                let profileProvider = makeRuntimeResumeProfileProvider()
                let restoredManagedLaunchPlanner = makeRestoredManagedLaunchPlanner(
                    store: store,
                    sessionRuntimeStore: sessionRuntimeStore
                )
                registry.setTerminalProfileProvider(profileProvider, restoredTerminalPanelIDs: [panelID])
                registry.bind(sessionLifecycleTracker: sessionRuntimeStore)
                registry.setRestoredManagedLaunchPlanner(restoredManagedLaunchPlanner)
                registry.setCoordinatorDirectory(coordinatorDirectoryURL)
                registry.bind(store: store)
                var promptState = TerminalPromptState.busy
                let checkedPrompt = expectation(description: "Checked the starting shell: \(label)")
                var didCheckPrompt = false
                registry.setAutomationPromptStateHandlerForTesting { _ in
                    if !didCheckPrompt {
                        didCheckPrompt = true
                        checkedPrompt.fulfill()
                    }
                    return promptState
                }
                let submitted = expectation(description: "Submitted the resume command: \(label)")
                var submittedCommands: [String] = []
                registry.setRestoredManagedLaunchSubmitterForTesting { command, _ in
                    submittedCommands.append(command)
                    submitted.fulfill()
                    return .delivered
                }

                let launchConfiguration = registry.surfaceLaunchConfiguration(for: panelID)
                registry.markInitialSurfaceLaunchCompleted(for: panelID)
                await fulfillment(of: [checkedPrompt], timeout: 2)
                if isCoordinator {
                    XCTAssertTrue(submittedCommands.isEmpty, label)
                    promptState = .idleAtPrompt
                }
                // A task may use a shell that never reports a prompt.
                await fulfillment(of: [submitted], timeout: 2)

                XCTAssertEqual(submittedCommands.count, 1, label)
                let command = try restoredCommand(from: launchConfiguration, submittedInput: submittedCommands.first)
                withExtendedLifetime((profileProvider, restoredManagedLaunchPlanner)) {}
                XCTAssertTrue(
                    command.contains(agent == .codex ? "resume \(nativeSessionID)" : "--resume \(nativeSessionID)"),
                    command
                )
                XCTAssertEqual(
                    command.contains("GIT_CEILING_DIRECTORIES=\(gitCeiling)"),
                    isCoordinator,
                    "\(label): \(command)"
                )
                XCTAssertEqual(
                    command.contains(docLimit),
                    agent == .codex && isCoordinator,
                    "\(label): \(command)"
                )
                XCTAssertEqual(
                    command.contains("--config 'developer_instructions=\"") && command.contains(policyRule),
                    agent == .codex && runsInCoordinatorFolder,
                    "\(label): \(command)"
                )
                if agent == .claude {
                    XCTAssertEqual(
                        try claudeAutoModeAllowList(inCommand: command)
                            .contains(AgentLaunchInstrumentation.claudeCoordinatorAutoModeAllowEntry),
                        runsInCoordinatorFolder,
                        "\(label): \(command)"
                    )
                }
            }
        }
    }

    private func restoredCommand(
        from configuration: TerminalSurfaceLaunchConfiguration,
        submittedInput: String?
    ) throws -> String {
        let input = try XCTUnwrap(submittedInput)
        // Leave room for Return in the PTY's 1,024-byte startup buffer.
        // Length must not grow with the agent's paths or arguments.
        XCTAssertLessThan(input.utf8.count + 1, 128)
        let key = TerminalRuntimeRegistry.restoredAgentCommandEnvironmentKey
        XCTAssertTrue(input.contains("$\(key)"))
        let command = try XCTUnwrap(configuration.environmentVariables[key])
        XCTAssertTrue(command.contains("\(key)=''"), "The resumed agent must not inherit the command payload")
        return command
    }

    func testRestoreNoticeRunsBeforeTheProfileStartupCommand() {
        let configuration = TerminalRuntimeRegistry.addingRestoreNotice(
            "Toastty: /repo/gone no longer exists.",
            to: TerminalSurfaceLaunchConfiguration(
                environmentVariables: ["TOASTTY_TERMINAL_PROFILE_ID": "zmx"],
                initialInput: "zmx attach toastty.$TOASTTY_PANEL_ID"
            )
        )

        XCTAssertEqual(
            configuration.initialInput,
            " printf '%s\\n' \"$TOASTTY_RESTORE_NOTICE\"\nzmx attach toastty.$TOASTTY_PANEL_ID\n"
        )
        XCTAssertEqual(configuration.environmentVariables["TOASTTY_TERMINAL_PROFILE_ID"], "zmx")
        XCTAssertEqual(configuration.environmentVariables["TOASTTY_RESTORE_NOTICE"], "Toastty: /repo/gone no longer exists.")
    }
}

private func makeRuntimeResumeState(
    windowID: UUID,
    workspaceID: UUID,
    panelID: UUID,
    resumeRecord: ManagedAgentResumeRecord,
    profileBinding: TerminalProfileBinding?,
    additionalWorkspaceID: UUID? = nil
) -> AppState {
    let slotID = UUID()
    let workspace = WorkspaceState(
        id: workspaceID,
        title: "Workspace 1",
        layoutTree: .slot(slotID: slotID, panelID: panelID),
        panels: [
            panelID: .terminal(
                TerminalPanelState(
                    title: "Terminal 1",
                    shell: "zsh",
                    cwd: "",
                    launchWorkingDirectory: "/tmp/stale",
                    profileBinding: profileBinding,
                    resumeRecord: resumeRecord
                )
            ),
        ],
        focusedPanelID: panelID
    )
    var workspaceIDs = [workspaceID]
    var workspacesByID = [workspaceID: workspace]
    if let additionalWorkspaceID {
        let additionalPanelID = UUID()
        workspaceIDs.append(additionalWorkspaceID)
        workspacesByID[additionalWorkspaceID] = WorkspaceState(
            id: additionalWorkspaceID,
            title: "Workspace 2",
            layoutTree: .slot(slotID: UUID(), panelID: additionalPanelID),
            panels: [
                additionalPanelID: .terminal(
                    TerminalPanelState(
                        title: "Terminal 2",
                        shell: "zsh",
                        cwd: "/tmp/scoped"
                    )
                ),
            ],
            focusedPanelID: additionalPanelID
        )
    }

    return AppState(
        windows: [
            WindowState(
                id: windowID,
                frame: CGRectCodable(x: 0, y: 0, width: 1200, height: 800),
                workspaceIDs: workspaceIDs,
                selectedWorkspaceID: workspaceID
            ),
        ],
        workspacesByID: workspacesByID,
        selectedWindowID: windowID
    )
}

@MainActor
private func makeRuntimeResumeProfileProvider() -> RuntimeResumeProfileProvider {
    RuntimeResumeProfileProvider(
        catalog: TerminalProfileCatalog(
            profiles: [
                TerminalProfile(
                    id: "zmx",
                    displayName: "ZMX",
                    badgeLabel: "ZMX",
                    startupCommand: "zmx attach toastty.$TOASTTY_PANEL_ID"
                ),
            ]
        )
    )
}

@MainActor
private final class RuntimeResumeProfileProvider: TerminalProfileProviding {
    let catalog: TerminalProfileCatalog

    init(catalog: TerminalProfileCatalog) {
        self.catalog = catalog
    }
}

private func makeRuntimeResumeFixture(
    createSessionFile: Bool = true,
    createCWD: Bool = true
) throws -> (rootURL: URL, cwdURL: URL, sessionFileURL: URL) {
    let rootURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("toastty-runtime-resume-\(UUID().uuidString)", isDirectory: true)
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

@MainActor
private func makeRestoredManagedLaunchPlanner(
    store: AppStore,
    sessionRuntimeStore: SessionRuntimeStore
) -> ManagedAgentLaunchPlanner {
    ManagedAgentLaunchPlanner(
        store: store,
        sessionRuntimeStore: sessionRuntimeStore,
        cliExecutablePathProvider: { "/bin/sh" },
        socketPathProvider: { "/tmp/toastty-tests.sock" },
        codexStatusTrackingSourceProvider: { .sessionLogFallback(reason: "test") },
        readVisibleText: { _ in nil },
        promptState: { _ in .unavailable },
        nativeSessionObserverRegistry: StubManagedAgentNativeSessionObserver()
    )
}

@MainActor
private final class StubManagedAgentNativeSessionObserver: ManagedAgentNativeSessionObserving {
    func startObservation(_: ManagedAgentNativeSessionObservationContext) {}
    func cancelObservation(sessionID _: String) {}
}

@MainActor
private final class FixedTaskFolders: TaskFolderProviding {
    private let folder: String

    init(_ folder: String) {
        self.folder = folder
    }

    func taskFolder(taskID: UUID) -> String? {
        folder
    }
}
#endif
