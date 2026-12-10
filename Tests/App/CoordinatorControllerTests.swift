import CoreState
import Foundation
import RemoteProtocol
import Testing
@testable import ToasttyApp

/// The coordinator through the real reducer, store, session store and agent
/// launcher, with a fake terminal in place of Ghostty. Text reaches the
/// session store through a real terminal registry, as in the app.
@MainActor
struct CoordinatorControllerTests {
    @MainActor
    final class Fixture {
        let tasks: TaskCoordinatorTests.Fixture
        let terminals = TerminalRuntimeRegistry()
        let directory: URL
        let controller: CoordinatorController
        /// What the controller typed, in order.
        private(set) var typed: [(text: String, panelID: UUID)] = []
        var typingSucceeds = true
        /// The next delivery types the text but does not confirm Return.
        var nextSubmitIsUnconfirmed = false
        let restore = RestoreState()
        private let deliveryOverride = DeliveryOverride()
        /// The lines the controller scrolled document panels to, in order.
        let reveals = RevealRecorder()
        /// The setting for a direct session, for every agent. A test can
        /// turn it off, as the user does in Settings.
        let directSessionSetting = DirectSessionSetting()

        @MainActor
        final class DirectSessionSetting {
            var isOn = false
        }

        /// Lets the closure the controller holds read a fixture setting.
        @MainActor
        final class DeliveryOverride {
            var result: (() -> TerminalInputDeliveryResult?)?
        }

        @MainActor
        final class RestoreState {
            var panelID: UUID?

            func state(for panelID: UUID) -> TerminalManagedAgentRestoreState {
                self.panelID == panelID ? .pending : .inactive
            }
        }

        @MainActor
        final class RevealRecorder {
            var lines: [(panelID: UUID, lineNumber: Int)] = []
        }

        /// What Toastty ships as the coordinator's instructions; a test can
        /// change it, as an update of Toastty does. `nil` is an app that
        /// cannot read them.
        let instructions = CoordinatorFolderTests.Instructions()
        /// Where the controller saves the user's waiting messages, as the
        /// app does.
        let queueFileURL: URL
        /// The controller's user defaults, as the app's.
        let defaults = UserDefaults(suiteName: "CoordinatorControllerTests-\(UUID().uuidString)")!

        /// `trustFolder` is the app's step that tells the agent that the
        /// coordinator's folder is trusted.
        /// With `directSession`, the setting for a direct session is on, as
        /// `CoordinatorDirectSessionSetting` turns it on in the app, and the
        /// controller saves where the coordinator lives.
        init(
            readinessTimeout: Duration = .seconds(3),
            directSession: Bool = false,
            directSessionEnabled: @escaping (AgentKind) -> Bool = { _ in false },
            directSessionStartTimeout: Duration = .seconds(10),
            trustFolder: @escaping @MainActor (_ profileID: String, _ directory: String) async -> Void = { _, _ in }
        ) throws {
            let tasks = try TaskCoordinatorTests.Fixture()
            self.tasks = tasks
            directory = tasks.root.appendingPathComponent("runtime-home/coordinator", isDirectory: true)
            queueFileURL = tasks.root.appendingPathComponent("runtime-home/coordinator-queue.json")
            let folder = CoordinatorFolderTests.folder(at: directory, instructions: instructions)
            terminals.bind(sessionLifecycleTracker: tasks.sessionRuntimeStore)
            let terminals = terminals
            let deliveryOverride = deliveryOverride
            let restore = restore
            let reveals = reveals
            let directSessionSetting = directSessionSetting
            directSessionSetting.isOn = directSession
            controller = CoordinatorController(
                store: tasks.store,
                sessionRuntimeStore: tasks.sessionRuntimeStore,
                launcher: tasks.launcher,
                directoryURL: directory,
                folder: folder,
                queueFileURL: queueFileURL,
                workspaceFileURL: directSession
                    ? tasks.root.appendingPathComponent("runtime-home/coordinator-workspace.json")
                    : nil,
                configLoader: { [unowned tasks] in
                    if let configError = tasks.configError { throw configError }
                    return tasks.config
                },
                trustFolder: trustFolder,
                deliverText: { text, panelID in
                    let result = terminals.sendTextResult(text, submit: true, panelID: panelID, focusPolicy: .preserveFirstResponder)
                    return result == .delivered ? (deliveryOverride.result?() ?? result) : result
                },
                promptState: { [unowned tasks] panelID in tasks.router.promptState(panelID: panelID) },
                managedAgentRestoreState: restore.state,
                revealDocumentLine: { panelID, lineNumber in
                    reveals.lines.append((panelID, lineNumber))
                    return true
                },
                terminalReadinessTimeout: readinessTimeout,
                defaults: defaults,
                directSessionEnabled: { directSessionSetting.isOn || directSessionEnabled($0) },
                directSessionStartTimeout: directSessionStartTimeout
            )
            tasks.coordinator.coordinatorController = controller
            terminals.setAutomationSendTextHandlerForTesting { [unowned self] text, submit, panelID, _ in
                guard typingSucceeds else { return false }
                #expect(submit)
                typed.append((text, panelID))
                return true
            }
            deliveryOverride.result = { [unowned self] in
                guard nextSubmitIsUnconfirmed else { return nil }
                nextSubmitIsUnconfirmed = false
                return .uncertain
            }
        }

        var store: AppStore { tasks.store }
        var sessions: SessionRuntimeStore { tasks.sessionRuntimeStore }
        var typedTexts: [String] { typed.map(\.text) }

        func status() throws -> CoordinatorController.Status {
            try #require(controller.status)
        }

        /// Takes an agent's command away, as on a Mac without that agent.
        func uninstall(_ agent: String) throws {
            try FileManager.default.removeItem(at: tasks.root.appendingPathComponent("bin/\(agent)"))
        }

        func session() throws -> SessionRecord {
            try #require(controller.session)
        }

        /// The agent's own start report, as Claude's SessionStart hook sends it.
        func reportAgentStarted() throws {
            let session = try session()
            #expect(sessions.confirmNativeSessionBinding(
                managedSessionID: session.sessionID,
                panelID: session.panelID,
                record: ManagedAgentResumeRecord(
                    agent: session.agent,
                    nativeSessionID: "native-\(UUID().uuidString)",
                    sessionFilePath: tasks.root.appendingPathComponent("transcript-\(session.sessionID).jsonl").path,
                    cwd: directory.path,
                    capturedAt: Date()
                )
            ))
        }

        func setStatus(_ kind: SessionStatusKind) throws {
            sessions.updateStatus(
                sessionID: try session().sessionID,
                status: SessionStatus(kind: kind, summary: kind.rawValue),
                at: Date()
            )
        }

        /// Opens the coordinator and brings its agent to its first prompt.
        @discardableResult
        func openAtPrompt() async throws -> CoordinatorController.StartResult {
            let result = try await controller.open()
            try reportAgentStarted()
            return result
        }

        func waitUntil(_ description: String, timeout: Duration = .seconds(5), _ condition: () -> Bool) async {
            await tasks.waitUntil(description, timeout: timeout, condition)
        }

        /// Long enough for a queued entry to go in, were the prompt open.
        func settle() async {
            try? await Task.sleep(for: .seconds(CoordinatorSendGate.promptSettleInterval + 0.4))
        }
    }

    // MARK: - Open

    @Test func openCreatesTheWorkspaceOnceSelectsItAndStartsTheAgent() async throws {
        let fixture = try Fixture()
        #expect(fixture.controller.status == nil)
        let projectID = fixture.tasks.workspaceID

        let first = try await fixture.controller.open()
        #expect(first.createdWorkspace)
        #expect(first.startedAgent)
        let location = first.location
        let panelID = try #require(location.panelID)
        let workspace = try #require(fixture.store.state.workspacesByID[location.workspaceID])
        #expect(workspace.isCoordinator)
        #expect(workspace.title == "Coordinator")
        // Pinned outside the project cards, selected, in its own folder.
        #expect(fixture.store.state.topLevelWorkspaceIDs(in: location.windowID) == [projectID])
        #expect(fixture.store.selectedWorkspaceID(in: location.windowID) == location.workspaceID)
        var isDirectory: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: fixture.directory.path, isDirectory: &isDirectory) && isDirectory.boolValue)
        guard case .terminal(let terminal)? = workspace.panelState(for: panelID) else {
            Issue.record("the coordinator's panel is not a terminal")
            return
        }
        #expect(terminal.cwd == fixture.directory.path)
        // The agent runs in that terminal, with no first message.
        let session = try fixture.session()
        #expect(session.sessionID == first.sessionID)
        #expect(session.panelID == panelID)
        #expect(session.agent == .claude)
        #expect(try fixture.status().agentState == .running)
        let command = try #require(fixture.tasks.router.sentTextByPanelID[panelID])
        #expect(command.contains("/bin/claude"))
        #expect(command.contains("--model") == false)
        #expect(fixture.tasks.router.sendAttemptCount == 1)

        // A second call only selects.
        _ = fixture.store.selectWorkspace(windowID: location.windowID, workspaceID: projectID, preferringUnreadSessionPanelIn: nil)
        let second = try await fixture.controller.open()
        #expect(second.createdWorkspace == false)
        #expect(second.startedAgent == false)
        #expect(second.sessionID == session.sessionID)
        #expect(second.location == location)
        #expect(fixture.store.selectedWorkspaceID(in: location.windowID) == location.workspaceID)
        #expect(fixture.store.state.workspacesByID.values.filter(\.isCoordinator).count == 1)
        #expect(fixture.tasks.router.sendAttemptCount == 1)
    }

    /// The default agent is `claude`, and this user has only Codex.
    @Test func anAgentThatIsNotInstalledLeavesNoWorkspaceAndNamesTheSetting() async throws {
        let fixture = try Fixture()
        try fixture.uninstall("claude")
        do {
            try await fixture.controller.open()
            Issue.record("expected the start to fail")
        } catch let error as CoordinatorError {
            #expect(error.message.hasPrefix("The coordinator's agent claude is not installed"))
            #expect(error.message.hasSuffix(
                "Install it, or set agent under [coordinator] in ~/.toastty/tasks.toml to an agent profile that is installed, such as codex."
            ))
            #expect(error.alternativeAgent == CoordinatorAgentChoice(profileID: "codex", displayName: "Codex", configuredProfileID: "claude"))
        }
        #expect(fixture.controller.location == nil)
        #expect(fixture.store.state.workspacesByID.values.contains(where: \.isCoordinator) == false)
        #expect(FileManager.default.fileExists(atPath: fixture.directory.path) == false)
        #expect(fixture.tasks.router.sendAttemptCount == 0)

        // A profile that does not exist, with no other agent installed.
        try fixture.uninstall("codex")
        fixture.tasks.config.coordinator = TasksConfig.Coordinator(agent: "nobody")
        do {
            try await fixture.controller.restart()
            Issue.record("expected the start to fail")
        } catch let error as CoordinatorError {
            #expect(error.message == "The coordinator's agent nobody is not an agent profile. Set agent under [coordinator] in ~/.toastty/tasks.toml to an agent profile that is installed.")
            #expect(error.alternativeAgent == nil)
        }
        #expect(fixture.controller.location == nil)
    }

    /// The agent a person chose in place of the configured one runs with
    /// its own model and effort, and the setting stays as it was.
    @Test func aStartWithTheOfferedAgentUsesItsOwnModel() async throws {
        let fixture = try Fixture()
        fixture.tasks.config.coordinator = TasksConfig.Coordinator(agent: "claude", model: "claude-opus-5-5", effort: "high")
        try fixture.uninstall("claude")
        let result = try await fixture.controller.open(agent: "codex")
        #expect(result.startedAgent)
        #expect(try fixture.session().agent == .codex)
        let commandPanelID = try #require(result.location.panelID)
        let command = try #require(fixture.tasks.router.sentTextByPanelID[commandPanelID])
        #expect(command.contains("/bin/codex"))
        #expect(command.contains("claude-opus-5-5") == false)
        #expect(command.contains("reasoning_effort") == false)
    }

    /// A codex profile whose command is a shell helper cannot take the
    /// raised `project_doc_max_bytes`: the chat says so for the session that
    /// started with it, until the user chooses not to see it again for
    /// that profile.
    @Test func aCodexProfileThatCannotTakeTheDocLimitIsNamedInTheChat() async throws {
        let fixture = try Fixture()
        fixture.tasks.config.coordinator = TasksConfig.Coordinator(agent: "codex")
        let editable = fixture.tasks.agentCatalog.catalog
        let helper = fixture.tasks.root.appendingPathComponent("bin/scodex")
        FileManager.default.createFile(atPath: helper.path, contents: Data("#!/bin/sh\nexec codex \"$@\"\n".utf8))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
        func useHelper(_ argv: [String]) {
            fixture.tasks.agentCatalog.catalog = AgentCatalog(profiles: editable.profiles.map {
                $0.id == "codex" ? AgentProfile(id: "codex", displayName: "Codex", argv: argv) : $0
            })
        }
        useHelper([helper.path])

        let first = try await fixture.controller.open()
        let firstCommandPanelID = try #require(first.location.panelID)
        let firstCommand = try #require(fixture.tasks.router.sentTextByPanelID[firstCommandPanelID])
        #expect(firstCommand.contains("/bin/scodex"))
        #expect(firstCommand.contains("project_doc_max_bytes") == false)
        #expect(fixture.controller.mayReadPartOfItsInstructions)
        #if os(macOS)
        // The chat view is macOS-only.
        if #available(macOS 15.0, *) {
            let text = CoordinatorChatView.text(for: .instructionsMayBeCut)
            #expect(text.contains("first 32 KiB"))
            #expect(text.contains("~/.toastty/agents.toml"))
            #expect(text.contains("project_doc_max_bytes = \(CoordinatorFolder.codexProjectDocMaxBytes)"))
        }
        #endif
        // A fixed profile does not change what the running session got.
        fixture.tasks.agentCatalog.catalog = editable
        #expect(fixture.controller.mayReadPartOfItsInstructions)

        // With a profile Toastty can edit, the next session reads it all.
        let restarted = try await fixture.controller.restart()
        let restartedCommandPanelID = try #require(restarted.location.panelID)
        let restartedCommand = try #require(fixture.tasks.router.sentTextByPanelID[restartedCommandPanelID])
        #expect(restartedCommand.contains("project_doc_max_bytes=\(CoordinatorFolder.codexProjectDocMaxBytes)"))
        #expect(try fixture.session().sessionID == restarted.sessionID)
        #expect(fixture.controller.mayReadPartOfItsInstructions == false)

        // The helper sets the limit itself: the user hides the notice, and
        // it stays hidden for later sessions with the same profile.
        useHelper([helper.path])
        try await fixture.controller.restart()
        #expect(fixture.controller.mayReadPartOfItsInstructions)
        fixture.controller.hideInstructionsNotice()
        #expect(fixture.controller.mayReadPartOfItsInstructions == false)
        try await fixture.controller.restart()
        #expect(fixture.controller.mayReadPartOfItsInstructions == false)
        #expect(fixture.defaults.stringArray(forKey: CoordinatorController.instructionsNoticeHiddenArgvKey) == [helper.path])

        // Another profile argv is checked again.
        useHelper([helper.path, "--profile", "fast"])
        try await fixture.controller.restart()
        #expect(fixture.controller.mayReadPartOfItsInstructions)
    }

    /// The coordinator runs; then its agent goes away and the user restarts.
    @Test func aRestartWithoutTheAgentKeepsTheRunningOneAndSaysWhy() async throws {
        let fixture = try Fixture()
        let first = try await fixture.controller.open()
        try fixture.uninstall("claude")
        do {
            try await fixture.controller.restart()
            Issue.record("expected the restart to fail")
        } catch let error as CoordinatorError {
            #expect(error.message.contains("claude is not installed"))
            #expect(error.alternativeAgent?.profileID == "codex")
        }
        #expect(try fixture.session().sessionID == first.sessionID)
        // The old agent runs on, so the chat shows no failed start.
        #expect(try fixture.status().agentState == .running)
        #expect(try fixture.status().startFailure == nil)
        #expect(fixture.tasks.router.sendAttemptCount == 1)
    }

    /// The bug this guards: after a return to v0.9.2 and forward again, the
    /// coordinator's workspace was an ordinary one, and its folder kept
    /// Toastty from offering a new coordinator.
    @Test func aLayoutSavedByV092KeepsTheCoordinatorThroughTheSavedRecord() throws {
        let fixture = try Fixture()
        let recordURL = fixture.tasks.root.appendingPathComponent("runtime-home/coordinator-workspace.json")
        func launch() -> CoordinatorController {
            CoordinatorController(
                store: fixture.store,
                sessionRuntimeStore: fixture.sessions,
                launcher: nil,
                directoryURL: fixture.directory,
                queueFileURL: fixture.queueFileURL,
                workspaceFileURL: recordURL,
                configLoader: { TasksConfig() },
                deliverText: { _, _ in .unavailable },
                promptState: { _ in .unavailable }
            )
        }
        let first = launch()
        let windowID = try #require(fixture.store.state.windows.first?.id)
        let workspaceID = UUID()
        let firstPanelID = UUID()
        #expect(fixture.store.send(.createCoordinatorWorkspace(
            windowID: windowID, workspaceID: workspaceID, panelID: firstPanelID, terminalCWD: fixture.directory.path)))
        #expect(CoordinatorWorkspaceRecord.load(from: recordURL) == CoordinatorWorkspaceRecord(workspaceID: workspaceID, panelID: firstPanelID))
        // A restart moved the agent to a new terminal; the record follows.
        #expect(fixture.store.send(.createBackgroundTerminalTab(
            workspaceID: workspaceID, tabID: UUID(), panelID: UUID(), terminalCWD: fixture.directory.path)))
        let panelID = try #require(fixture.store.state.workspacesByID[workspaceID]?.allPanelsByID.keys.first { $0 != firstPanelID })
        #expect(fixture.store.send(.setCoordinatorPanel(panelID: panelID)))
        #expect(CoordinatorWorkspaceRecord.load(from: recordURL)?.panelID == panelID)
        #expect(first.location?.panelID == panelID)
        // A message of the user's waits for the coordinator's prompt.
        try CoordinatorQueueSnapshot(
            workspaceID: workspaceID, queued: [.init(id: "waiting", text: "Create the export task")], paused: []
        ).save(to: fixture.queueFileURL)

        fixture.store.replaceState(try TaskCoordinatorTests.layoutSavedByV092(fixture.store.state))
        #expect(fixture.store.state.coordinator == nil)

        // The next launch: the coordinator and its waiting message are back.
        let relaunched = launch()
        #expect(relaunched.location == CoordinatorLocation(windowID: windowID, workspaceID: workspaceID, panelID: panelID))
        #expect(fixture.store.state.topLevelWorkspaceIDs(in: windowID) == [fixture.tasks.workspaceID])
        #expect(relaunched.queuedEntries.map(\.id) == ["waiting"])

        // A coordinator closed in v0.9.2 stays closed, and its record goes.
        fixture.store.replaceState(try TaskCoordinatorTests.layoutSavedByV092(fixture.store.state))
        #expect(fixture.store.send(.closeWorkspace(workspaceID: workspaceID)))
        _ = launch()
        #expect(fixture.store.state.coordinator == nil)
        #expect(FileManager.default.fileExists(atPath: recordURL.path) == false)
    }

    @Test func openWithoutSelectLeavesTheSelectionAlone() async throws {
        let fixture = try Fixture()
        let result = try await fixture.controller.open(select: false)
        #expect(result.startedAgent)
        #expect(fixture.store.selectedWorkspaceID(in: result.location.windowID) == fixture.tasks.workspaceID)
    }

    @Test func directRestoreUsesTheSavedAgentSettingAndOnlyTheCoordinatorFolder() throws {
        let fixture = try Fixture(directSessionEnabled: { $0 == .claude })
        let windowID = try #require(fixture.store.state.windows.first?.id)
        let workspaceID = UUID()
        let panelID = UUID()
        try #require(fixture.store.send(.createCoordinatorWorkspace(
            windowID: windowID, workspaceID: workspaceID, panelID: panelID, terminalCWD: fixture.directory.path
        )))
        let transcript = fixture.tasks.root.appendingPathComponent("conversation.jsonl")
        try Data().write(to: transcript)
        var record = ManagedAgentResumeRecord(
            agent: .claude, nativeSessionID: UUID().uuidString, sessionFilePath: transcript.path,
            cwd: fixture.directory.path, capturedAt: Date()
        )

        #expect(fixture.controller.resumesAsDirectSession(panelID: panelID) == false)
        try #require(fixture.store.send(.updateTerminalPanelResumeRecord(panelID: panelID, resumeRecord: record)))
        #expect(fixture.controller.resumesAsDirectSession(panelID: panelID))

        record.agent = .codex
        try #require(fixture.store.send(.updateTerminalPanelResumeRecord(panelID: panelID, resumeRecord: record)))
        #expect(fixture.controller.resumesAsDirectSession(panelID: panelID) == false)

        record.agent = .claude
        record.cwd = fixture.tasks.root.path
        try #require(fixture.store.send(.updateTerminalPanelResumeRecord(panelID: panelID, resumeRecord: record)))
        #expect(fixture.controller.resumesAsDirectSession(panelID: panelID) == false)

        record.cwd = fixture.directory.path
        record.sessionFilePath = fixture.tasks.root.appendingPathComponent("missing.jsonl").path
        try #require(fixture.store.send(.updateTerminalPanelResumeRecord(panelID: panelID, resumeRecord: record)))
        #expect(fixture.controller.resumesAsDirectSession(panelID: panelID) == false)
    }

    @Test func theAgentModelAndEffortComeFromTheCoordinatorTable() async throws {
        let fixture = try Fixture()
        // The task defaults name another agent; the coordinator ignores them.
        fixture.tasks.config.defaults.agent = "codex"
        fixture.tasks.config.coordinator = TasksConfig.Coordinator(agent: "claude", model: "claude-opus-5-5", effort: "high")
        let result = try await fixture.controller.open()
        let panelID = try #require(result.location.panelID)
        let command = try #require(fixture.tasks.router.sentTextByPanelID[panelID])
        #expect(command.contains("/bin/claude"))
        #expect(command.contains("--model claude-opus-5-5"))
        #expect(command.contains("--effort high"))
    }

    @Test func aStartThatFailsKeepsTheWorkspaceAndSaysWhy() async throws {
        let fixture = try Fixture()
        // The agent's command may not have reached the terminal.
        fixture.tasks.router.failingSendCount = 1
        fixture.tasks.router.sendFailure = .uncertain
        do {
            try await fixture.controller.open()
            Issue.record("expected the start to fail")
        } catch let error as CoordinatorError {
            #expect(error.message.contains("may not have reached the terminal"))
        }
        var status = try fixture.status()
        #expect(status.agentState == .notRunning)
        #expect(status.startFailure?.contains("may not have reached the terminal") == true)
        #expect(fixture.store.state.workspacesByID.values.filter(\.isCoordinator).count == 1)

        // The next start reaches it, and the same workspace gets its agent.
        let result = try await fixture.controller.open()
        #expect(result.createdWorkspace == false)
        #expect(result.startedAgent)
        status = try fixture.status()
        #expect(status.agentState == .running)
        #expect(status.startFailure == nil)
    }

    @Test func openStartsTheAgentAgainAfterItExited() async throws {
        let fixture = try Fixture()
        let first = try await fixture.controller.open()
        let panelID = try #require(first.location.panelID)
        // The agent exits; its terminal is back at the shell prompt.
        #expect(fixture.sessions.handleCommandFinished(panelID: panelID, exitCode: 0, at: Date()))
        #expect(try fixture.status().agentState == .notRunning)
        #expect(try fixture.status().session == nil)

        let second = try await fixture.controller.open()
        #expect(second.startedAgent)
        #expect(second.createdWorkspace == false)
        #expect(second.location == first.location)
        #expect(second.sessionID != first.sessionID)
        #expect(try fixture.session().panelID == panelID)
    }

    /// The agent in the coordinator's terminal ends by itself after it
    /// reported its conversation. The terminal drops the saved conversation
    /// when the command finishes; the controller read it while the agent
    /// ran. Open (and the chat's Resume) types the agent's resume command
    /// in the same terminal. Restart starts a new conversation.
    @Test func openGoesOnWithTheConversationOfAnAgentThatEndedByItself() async throws {
        let fixture = try Fixture()
        fixture.tasks.config.coordinator = TasksConfig.Coordinator(agent: "claude")
        let first = try await fixture.openAtPrompt()
        let panelID = try #require(first.location.panelID)
        let session = try fixture.session()
        #expect(fixture.sessions.awaitsResumePromptStabilization(sessionID: session.sessionID) == false)
        let binding = try #require(fixture.sessions.nativeSessionBindingConfirmation(for: session.sessionID))
        try Data("{}\n".utf8).write(to: URL(filePath: binding.sessionFilePath))
        // A real agent's native session ID is a UUID: the launch keeps the
        // phone's conversation ID only for a resume of one.
        let record = ManagedAgentResumeRecord(
            agent: session.agent, nativeSessionID: UUID().uuidString.lowercased(), sessionFilePath: binding.sessionFilePath,
            cwd: fixture.directory.path, capturedAt: Date()
        )
        #expect(fixture.store.send(.updateTerminalPanelResumeRecord(panelID: panelID, resumeRecord: record)))
        // A paired phone knows the conversation by this ID.
        let phoneID = RemoteConversationID(rawValue: UUID())
        #expect(fixture.store.send(.updateTerminalPanelRemoteConversationID(panelID: panelID, remoteConversationID: phoneID)))
        // A narrower workspace scope, saved after the session store's change.
        var narrowed = record
        narrowed.scopedWorkspaceIDs = [first.location.workspaceID]
        #expect(fixture.store.send(.updateTerminalPanelResumeRecord(panelID: panelID, resumeRecord: narrowed)))
        // The setting names another agent now; Resume goes on with Claude's.
        fixture.tasks.config.coordinator = TasksConfig.Coordinator(agent: "codex")

        #expect(fixture.sessions.handleCommandFinished(panelID: panelID, exitCode: 0, at: Date()))
        #expect(try fixture.status().agentState == .notRunning)
        #expect(fixture.controller.endedAgentName == session.agent.displayName)
        #expect(fixture.controller.canResumeEndedAgent)
        #expect(try fixture.status().startFailure == "\(session.agent.displayName) ended.")
        // A paired device reads the same end, and may resume it.
        #expect(fixture.controller.endedAgentReason == "\(session.agent.displayName) ended.")
        #expect(fixture.controller.canResumeEndedAgentFromDevice)

        let resumed = try await fixture.controller.open()
        #expect(resumed.startedAgent)
        #expect(resumed.location == first.location)
        let resumedSessionID = try #require(resumed.sessionID)
        #expect(fixture.sessions.awaitsResumePromptStabilization(sessionID: resumedSessionID))
        let typed = try #require(fixture.tasks.router.sentTextByPanelID[panelID])
        let resumeArguments = session.agent == .codex ? "resume \(record.nativeSessionID)" : "--resume \(record.nativeSessionID)"
        #expect(typed.contains(resumeArguments), "\(typed)")
        #expect(typed.contains("/bin/claude"), "\(typed)")
        #expect(fixture.controller.endedAgentName == nil)
        #expect(fixture.sessions.sessionRegistry.activeSession(for: panelID)?.scopedWorkspaceIDs == [first.location.workspaceID])
        let terminal = fixture.store.state.workspacesByID[first.location.workspaceID]?.panelState(for: panelID)
        guard case .terminal(let resumedTerminal)? = terminal else {
            Issue.record("The coordinator's terminal is gone")
            return
        }
        #expect(resumedTerminal.remoteConversationID == phoneID)
        // The resumed conversation is not a new one: no introduction.
        #expect(fixture.controller.hasNewConversation == false)

        // The resumed agent ends by itself too; Restart starts afresh.
        #expect(fixture.sessions.handleCommandFinished(panelID: panelID, exitCode: 0, at: Date()))
        let restarted = try await fixture.controller.restart()
        #expect(restarted.startedAgent)
        #expect(fixture.controller.hasNewConversation)
        #expect(fixture.controller.endedAgentName == nil)
    }

    /// An agent that ends before it reported a conversation leaves nothing
    /// to go on with: the chat says it ended, and Open starts a new one.
    @Test func anAgentThatEndsBeforeItsReportHasNothingToResume() async throws {
        let fixture = try Fixture()
        let first = try await fixture.controller.open()
        let panelID = try #require(first.location.panelID)
        #expect(fixture.sessions.handleCommandFinished(panelID: panelID, exitCode: 1, at: Date()))
        #expect(fixture.controller.endedAgentName != nil)
        #expect(fixture.controller.canResumeEndedAgent == false)
        // A paired device reads the end, with nothing to resume.
        #expect(fixture.controller.endedAgentReason != nil)
        #expect(fixture.controller.canResumeEndedAgentFromDevice == false)

        let second = try await fixture.controller.open()
        #expect(second.startedAgent)
        let typed = try #require(fixture.tasks.router.sentTextByPanelID[panelID])
        #expect(typed.contains("--resume") == false && typed.contains(" resume ") == false, "\(typed)")
        #expect(fixture.controller.hasNewConversation)
    }

    @Test func openLeavesATerminalThatIsBusyWithSomethingElse() async throws {
        let fixture = try Fixture(readinessTimeout: .milliseconds(300))
        let first = try await fixture.controller.open()
        let panelID = try #require(first.location.panelID)
        fixture.sessions.stopSessionForPanel(panelID: panelID, at: Date())
        // Something the user started runs there now.
        fixture.tasks.router.promptStateByPanelID[panelID] = .busy
        let attempts = fixture.tasks.router.sendAttemptCount

        do {
            try await fixture.controller.open()
            Issue.record("expected the start to fail")
        } catch let error as CoordinatorError {
            #expect(error.message.contains("busy"))
        }
        #expect(fixture.tasks.router.sendAttemptCount == attempts)
        #expect(fixture.store.state.coordinator == first.location)
        #expect(try fixture.status().startFailure?.contains("Restart Coordinator") == true)

        // Restart is the explicit way out: a new terminal, the old one closed.
        let restarted = try await fixture.controller.restart()
        let newPanelID = try #require(restarted.location.panelID)
        #expect(newPanelID != panelID)
        #expect(fixture.store.state.workspacesByID[first.location.workspaceID]?.panelState(for: panelID) == nil)
        #expect(try fixture.session().panelID == newPanelID)
    }

    @Test func openWaitsForTheResumeAfterARelaunchInsteadOfStartingASecondAgent() async throws {
        let fixture = try Fixture()
        let first = try await fixture.controller.open()
        let panelID = try #require(first.location.panelID)
        // As after a relaunch: no session runs, the terminal has a
        // conversation to resume, and its surface is not up yet.
        fixture.sessions.stopSessionForPanel(panelID: panelID, at: Date())
        #expect(fixture.store.send(.updateTerminalPanelResumeRecord(
            panelID: panelID,
            resumeRecord: ManagedAgentResumeRecord(
                agent: .claude, nativeSessionID: "native-1", sessionFilePath: "/tmp/native-1.jsonl",
                cwd: fixture.directory.path, capturedAt: Date()
            )
        )))
        fixture.restore.panelID = panelID
        fixture.tasks.router.promptStateByPanelID[panelID] = .unavailable
        let attempts = fixture.tasks.router.sendAttemptCount

        #expect(try fixture.status().agentState == .starting)
        let opened = try await fixture.controller.open()
        #expect(opened.startedAgent == false)
        #expect(opened.location == first.location)
        #expect(fixture.tasks.router.sendAttemptCount == attempts)
        // The prompt is visible while the registry still owns the handoff.
        fixture.tasks.router.promptStateByPanelID[panelID] = .idleAtPrompt
        #expect(try fixture.status().agentState == .starting)
        #expect(try await fixture.controller.open().startedAgent == false)
        #expect(fixture.tasks.router.sendAttemptCount == attempts)
        // A message waits for the resumed agent.
        #expect(try fixture.controller.send("after relaunch") == .queued(position: 1, hold: .noSession))

        // Restart does not wait: a new terminal, and the old one closes with
        // its pending resume.
        let restarted = try await fixture.controller.restart()
        #expect(restarted.location.panelID != panelID)
        #expect(fixture.store.state.workspacesByID[first.location.workspaceID]?.panelState(for: panelID) == nil)
        try fixture.reportAgentStarted()
        await fixture.waitUntil("the message reaches the restarted agent") { fixture.typedTexts == ["after relaunch"] }

        // A terminal that is up with a record but no session did not resume;
        // Open starts the agent there.
        let newPanelID = try #require(restarted.location.panelID)
        #expect(fixture.sessions.handleCommandFinished(panelID: newPanelID, exitCode: 0, at: Date()))
        #expect(fixture.store.send(.updateTerminalPanelResumeRecord(
            panelID: newPanelID,
            resumeRecord: ManagedAgentResumeRecord(
                agent: .claude, nativeSessionID: "native-2", sessionFilePath: "/tmp/native-2.jsonl",
                cwd: fixture.directory.path, capturedAt: Date()
            )
        )))
        #expect(try fixture.status().agentState == .notRunning)
        #expect(try await fixture.controller.open().startedAgent)
    }

    // MARK: - Folder trust

    /// What the trust step saw when it ran.
    @MainActor
    private final class TrustStep {
        weak var fixture: Fixture?
        var commandsSentBeforeTheWrite: Int?
    }

    @Test func aStartTellsClaudeCodeThatTheCoordinatorsFolderIsTrustedBeforeTheAgentRuns() async throws {
        // Claude Code's config file of a user who trusted their own
        // folders, in a home of this test.
        let home = try ClaudeFolderTrustTests.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: home) }
        let config = home.appending(path: ".claude.json")
        try Data(#"{"numStartups": 3, "projects": {"/Users/someone/repos": {"hasTrustDialogAccepted": true}}}"#.utf8)
            .write(to: config)
        let environment = ["HOME": home.path]
        let step = TrustStep()
        let fixture = try Fixture(trustFolder: { [step] profileID, directory in
            // The app's step.
            await ClaudeFolderTrust.trustCoordinatorFolder(
                directory, profileID: profileID, profileArgv: [], environment: environment
            )
            step.commandsSentBeforeTheWrite = step.fixture?.tasks.router.sendAttemptCount
        })
        step.fixture = fixture

        try await fixture.controller.open()
        // The entry was there before the agent's command went to the
        // terminal, so the agent never asks.
        #expect(step.commandsSentBeforeTheWrite == 0)
        #expect(fixture.tasks.router.sendAttemptCount == 1)
        let folderKey = try #require(ClaudeFolderTrust.folderKey(for: fixture.directory))
        func document() throws -> [String: Any] {
            try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: config)) as? [String: Any])
        }
        // The coordinator's own folder and no other: not the folder above
        // it, and the user's entries are as they were.
        #expect(try document()["projects"] as? [String: [String: Bool]] == [
            "/Users/someone/repos": ["hasTrustDialogAccepted": true],
            folderKey: ["hasTrustDialogAccepted": true],
        ])
        #expect(try document()["numStartups"] as? Int == 3)

        // A restart finds the folder trusted and leaves the file alone.
        let text = try String(contentsOf: config, encoding: .utf8)
        try await fixture.controller.restart()
        #expect(try String(contentsOf: config, encoding: .utf8) == text)

        // Another agent has no such file to write.
        fixture.tasks.config.coordinator.agent = "codex"
        try Data(#"{"projects": {}}"#.utf8).write(to: config)
        try await fixture.controller.restart()
        #expect(try String(contentsOf: config, encoding: .utf8) == #"{"projects": {}}"#)
    }

    // MARK: - Restart

    @Test func restartAfterTheAgentExitedStartsAFreshSessionInTheSameTerminal() async throws {
        let fixture = try Fixture()
        let first = try await fixture.controller.open()
        let panelID = try #require(first.location.panelID)
        #expect(fixture.sessions.handleCommandFinished(panelID: panelID, exitCode: 1, at: Date()))

        let restarted = try await fixture.controller.restart()
        #expect(restarted.startedAgent)
        #expect(restarted.createdWorkspace == false)
        #expect(restarted.location == first.location)
        #expect(restarted.sessionID != first.sessionID)
        #expect(try fixture.status().agentState == .running)
        #expect(fixture.store.state.workspacesByID[first.location.workspaceID]?.tabIDs.count == 1)
    }

    @Test func restartWhileTheAgentRunsEndsItAndUsesANewTerminalInTheSameWorkspace() async throws {
        let fixture = try Fixture()
        let first = try await fixture.controller.open()
        let oldPanelID = try #require(first.location.panelID)
        let oldSessionID = try #require(first.sessionID)

        let restarted = try await fixture.controller.restart()
        let newPanelID = try #require(restarted.location.panelID)
        #expect(restarted.location.workspaceID == first.location.workspaceID)
        #expect(newPanelID != oldPanelID)
        #expect(restarted.sessionID != oldSessionID)
        // The old terminal and its session are gone; one terminal remains.
        let workspace = try #require(fixture.store.state.workspacesByID[first.location.workspaceID])
        #expect(workspace.panelState(for: oldPanelID) == nil)
        #expect(workspace.allTerminalPanelIDs == [newPanelID])
        #expect(workspace.tabID(containingPanelID: newPanelID) == workspace.resolvedSelectedTabID)
        #expect(fixture.sessions.sessionRegistry.activeSession(sessionID: oldSessionID) == nil)
        #expect(try fixture.session().panelID == newPanelID)
        #expect(fixture.store.state.workspacesByID.values.filter(\.isCoordinator).count == 1)
        guard case .terminal(let terminal)? = workspace.panelState(for: newPanelID) else {
            Issue.record("the new panel is not a terminal")
            return
        }
        #expect(terminal.cwd == fixture.directory.path)
    }

    /// Git in the agent's commands stops at the coordinator's folder, also
    /// when Restart starts the agent in a new terminal.
    @Test func everyStartPutsAGitCeilingAboveTheFolderOnTheAgentsCommand() async throws {
        let fixture = try Fixture()
        let ceiling = "GIT_CEILING_DIRECTORIES=\(fixture.directory.deletingLastPathComponent().path)"
        let first = try await fixture.openAtPrompt()
        let firstPanelID = try #require(first.location.panelID)
        #expect(try #require(fixture.tasks.router.sentTextByPanelID[firstPanelID]).contains(ceiling))

        let restarted = try await fixture.controller.restart()
        let newPanelID = try #require(restarted.location.panelID)
        #expect(newPanelID != firstPanelID)
        #expect(try #require(fixture.tasks.router.sentTextByPanelID[newPanelID]).contains(ceiling))
    }

    // MARK: - Documents

    /// The policy shows in the coordinator's right panel, from any workspace,
    /// and a second open shows the same panel.
    @Test func openPolicyShowsThePolicyFileInTheCoordinatorsRightPanel() async throws {
        let fixture = try Fixture()
        let opened = try await fixture.controller.open()
        let location = opened.location
        let policyPath = fixture.directory.appending(path: "policy.md").resolvingSymlinksInPath().path
        _ = fixture.store.selectWorkspace(windowID: location.windowID, workspaceID: fixture.tasks.workspaceID, preferringUnreadSessionPanelIn: nil)

        try fixture.controller.openDocument(.policy)

        #expect(fixture.store.selectedWorkspaceID(in: location.windowID) == location.workspaceID)
        let workspace = try #require(fixture.store.state.workspacesByID[location.workspaceID])
        let documents = workspace.rightAuxPanel.tabIDs.compactMap { tabID -> (UUID, LocalDocumentState)? in
            guard let tab = workspace.rightAuxPanel.tabsByID[tabID],
                  case .web(let web) = tab.panelState,
                  let document = web.localDocument else { return nil }
            return (tab.panelID, document)
        }
        #expect(documents.map(\.1.filePath) == [policyPath])
        #expect(documents.first?.1.format == .markdown)
        #expect(workspace.rightAuxPanel.isVisible)
        // The coordinator's terminal stays where it was.
        #expect(workspace.allTerminalPanelIDs == [try #require(location.panelID)])

        // Each tab has its own right panel. From another tab of the
        // workspace, Open Policy goes back to the coordinator's tab and
        // shows the same panel.
        let coordinatorTabID = try #require(workspace.resolvedSelectedTabID)
        let otherTabID = UUID()
        #expect(fixture.store.send(.createBackgroundTerminalTab(
            workspaceID: location.workspaceID, tabID: otherTabID, panelID: UUID(), terminalCWD: fixture.directory.path
        )))
        #expect(fixture.store.send(.selectWorkspaceTab(workspaceID: location.workspaceID, tabID: otherTabID)))
        try fixture.controller.openDocument(.policy)
        let again = try #require(fixture.store.state.workspacesByID[location.workspaceID])
        #expect(again.resolvedSelectedTabID == coordinatorTabID)
        #expect(again.rightAuxPanel.tabIDs == workspace.rightAuxPanel.tabIDs)
        let otherTab = try #require(again.tab(id: otherTabID))
        #expect(otherTab.rightAuxPanel.tabIDs.isEmpty)
    }

    /// A file the user deleted comes back with its headings, so each menu
    /// item always shows a file.
    @Test(arguments: CoordinatorDocument.allCases)
    func openDocumentCreatesAMissingFile(_ document: CoordinatorDocument) async throws {
        let fixture = try Fixture()
        try await fixture.controller.open()
        let url = fixture.directory.appending(path: document.fileName)
        try FileManager.default.removeItem(at: url)

        try fixture.controller.openDocument(document)

        let template = switch document {
        case .policy: CoordinatorFolder.policyTemplate
        case .ledger: CoordinatorFolder.ledgerTemplate
        case .friction: CoordinatorFolder.frictionTemplate
        }
        #expect(try String(contentsOf: url, encoding: .utf8) == template)
        let location = try #require(fixture.controller.location)
        let workspace = try #require(fixture.store.state.workspacesByID[location.workspaceID])
        let paths = workspace.rightAuxPanel.tabIDs.compactMap { tabID -> String? in
            guard case .web(let web)? = workspace.rightAuxPanel.tabsByID[tabID]?.panelState else { return nil }
            return web.localDocument?.filePath
        }
        #expect(paths == [url.resolvingSymlinksInPath().path])
    }

    /// The ledger opens at its last line, where the newest entry is. A
    /// second open uses the same panel and goes to the line the file ends
    /// at now. The policy and the friction notes open at the top.
    @Test func openLedgerShowsItsLastLineAndTheOtherFilesTheirTop() async throws {
        let fixture = try Fixture()
        try await fixture.controller.open()
        let ledgerURL = fixture.directory.appending(path: "ledger.md")
        try "# Coordinator ledger\n- one\n- two\n".write(to: ledgerURL, atomically: true, encoding: .utf8)

        try fixture.controller.openDocument(.policy)
        try fixture.controller.openDocument(.friction)
        #expect(fixture.reveals.lines.isEmpty)

        try fixture.controller.openDocument(.ledger)
        let first = try #require(fixture.reveals.lines.last)
        #expect(first.lineNumber == 3)
        let workspaceID = try #require(fixture.controller.location).workspaceID
        let tabIDs = try #require(fixture.store.state.workspacesByID[workspaceID]).rightAuxPanel.tabIDs

        try "# Coordinator ledger\n- one\n- two\n- three".write(to: ledgerURL, atomically: true, encoding: .utf8)
        try fixture.controller.openDocument(.ledger)
        #expect(fixture.reveals.lines.map(\.lineNumber) == [3, 4])
        #expect(fixture.reveals.lines.last?.panelID == first.panelID)
        #expect(try #require(fixture.store.state.workspacesByID[workspaceID]).rightAuxPanel.tabIDs == tabIDs)
    }

    @Test(arguments: [
        ("", 1), ("a", 1), ("a\n", 1), ("a\nb", 2), ("a\nb\n", 2), ("a\r\nb\r\n", 2), ("a\rb\r", 2), ("\n\n", 2),
    ])
    func lastLineNumberCountsTheTextsLines(_ text: String, _ expected: Int) {
        #expect(CoordinatorController.lastLineNumber(of: text) == expected)
    }

    #if os(macOS)
    // The header menu is an AppKit view.
    /// Each item of the "…" menu in the coordinator's header does what it
    /// says.
    @Test func headerMenuOpensEachFileAndRestarts() {
        let button = CoordinatorActionsMenuButton.Coordinator()
        var opened: [CoordinatorDocument] = []
        var restarts = 0
        var handoffs = 0
        button.openDocument = { opened.append($0) }
        button.restart = { restarts += 1 }
        button.continueInTerminal = { handoffs += 1 }

        // A coordinator that runs in its terminal: the menu is as it was.
        var menu = button.menu()
        #expect(menu.items.map(\.title) == [
            "Open Policy", "Open Ledger", "Open Friction Notes", "", "Restart Coordinator",
        ])
        for index in menu.items.indices where menu.items[index].isSeparatorItem == false {
            menu.performActionForItem(at: index)
        }

        #expect(opened == [.policy, .ledger, .friction])
        #expect(restarts == 1)
        #expect(handoffs == 0)

        // A coordinator that is a direct session: Continue in Terminal
        // comes before Restart Coordinator.
        button.offersContinueInTerminal = { true }
        menu = button.menu()
        #expect(menu.items.map(\.title) == [
            "Open Policy", "Open Ledger", "Open Friction Notes", "", "Continue in Terminal", "Restart Coordinator",
        ])
        menu.performActionForItem(at: 4)
        #expect(handoffs == 1)
        #expect(restarts == 1)
    }
    #endif

    @Test func openPolicyWithoutACoordinatorSaysSo() throws {
        let fixture = try Fixture()
        #expect(throws: CoordinatorError("There is no coordinator. Open Coordinator first.")) {
            try fixture.controller.openDocument(.policy)
        }
    }

    @Test func restartWithAnUnknownAgentLeavesTheRunningAgentAlone() async throws {
        let fixture = try Fixture()
        let first = try await fixture.controller.open()
        fixture.tasks.config.coordinator = TasksConfig.Coordinator(agent: "nobody")
        do {
            try await fixture.controller.restart()
            Issue.record("expected the restart to fail")
        } catch let error as CoordinatorError {
            #expect(error.message.contains("nobody"))
        }
        // The agent that ran keeps its terminal; the one made for the new
        // session is gone.
        #expect(fixture.store.state.coordinator == first.location)
        #expect(try fixture.session().sessionID == first.sessionID)
        #expect(try fixture.status().agentState == .running)
        let workspace = try #require(fixture.store.state.workspacesByID[first.location.workspaceID])
        #expect(workspace.allTerminalPanelIDs == [try #require(first.location.panelID)])
        #expect(workspace.tabIDs.count == 1)
    }

    @Test func closingAndReopeningDuringAStartGivesTheNewCoordinatorItsOwnAgent() async throws {
        let fixture = try Fixture(readinessTimeout: .seconds(2))
        // The first coordinator's terminal never gets ready.
        fixture.tasks.router.defaultPromptState = .unavailable
        let firstStart = Task { try await fixture.controller.open() }
        await fixture.waitUntil("the first start is under way") { fixture.controller.isStarting }
        let firstID = try #require(fixture.store.state.coordinatorWorkspaceID)
        #expect(fixture.store.send(.closeWorkspace(workspaceID: firstID)))
        #expect(fixture.controller.isStarting == false)

        fixture.tasks.router.defaultPromptState = .idleAtPrompt
        let second = try await fixture.controller.open()
        #expect(second.createdWorkspace)
        #expect(second.startedAgent)
        #expect(second.location.workspaceID != firstID)
        do {
            _ = try await firstStart.value
            Issue.record("the start of the closed coordinator should fail")
        } catch is CoordinatorError {}
        // The first start's end does not touch the second coordinator.
        let status = try fixture.status()
        #expect(status.agentState == .running)
        #expect(status.startFailure == nil)
        #expect(status.session?.sessionID == second.sessionID)
    }

    @Test func restartMakesTheCoordinatorWhenThereIsNone() async throws {
        let fixture = try Fixture()
        let restarted = try await fixture.controller.restart()
        #expect(restarted.createdWorkspace)
        #expect(restarted.startedAgent)
        // Restart does not take the selection.
        #expect(fixture.store.selectedWorkspaceID(in: restarted.location.windowID) == fixture.tasks.workspaceID)
    }

    // MARK: - Send

    @Test func sendTypesAtAnOpenPromptAsProgrammaticInput() async throws {
        let fixture = try Fixture()
        try await fixture.openAtPrompt()
        let panelID = try #require(fixture.store.state.coordinator?.panelID)

        #expect(try fixture.controller.send("  Two tasks changed stage.\n") == .sent)
        #expect(fixture.typedTexts == ["Two tasks changed stage."])
        #expect(fixture.typed.first?.panelID == panelID)
        #expect(try fixture.status().queuedCount == 0)
        // Typed by Toastty, not by the user.
        #expect(fixture.sessions.lastLocalInputAt(panelID: panelID) != nil)
        #expect(fixture.sessions.lastUserInputAt(panelID: panelID) == nil)
    }

    @Test func sendWaitsWhileTheAgentWorksThenTypesOneEntryForEachPromptInOrder() async throws {
        let fixture = try Fixture()
        try await fixture.openAtPrompt()
        try fixture.setStatus(.working)

        #expect(try fixture.controller.send("first") == .queued(position: 1, hold: .busy))
        #expect(try fixture.controller.send("second") == .queued(position: 2, hold: .busy))
        #expect(try fixture.controller.send("third") == .queued(position: 3, hold: .busy))
        #expect(fixture.typedTexts.isEmpty)
        #expect(try fixture.status().hold == .busy)

        // An approval prompt is not an open prompt.
        try fixture.setStatus(.needsApproval)
        await fixture.settle()
        #expect(fixture.typedTexts.isEmpty)

        // The turn ends: the first entry goes in after the settle time, and
        // only that one.
        try fixture.setStatus(.idle)
        #expect(fixture.typedTexts.isEmpty)
        await fixture.waitUntil("the first entry is typed") { fixture.typedTexts == ["first"] }
        await fixture.settle()
        #expect(fixture.typedTexts == ["first"])
        #expect(try fixture.status().queuedCount == 2)
        #expect(try fixture.status().hold == .awaitingTurn)

        // Each next entry waits for the turn the one before it started.
        try fixture.setStatus(.working)
        await fixture.settle()
        #expect(fixture.typedTexts == ["first"])
        try fixture.setStatus(.ready)
        await fixture.waitUntil("the second entry is typed") { fixture.typedTexts == ["first", "second"] }
        try fixture.setStatus(.working)
        try fixture.setStatus(.idle)
        await fixture.waitUntil("the third entry is typed") { fixture.typedTexts == ["first", "second", "third"] }
        #expect(try fixture.status().queuedCount == 0)
        #expect(try fixture.status().hold == nil)
    }

    @Test func sendNeverTypesOverTheUsersDraft() async throws {
        let fixture = try Fixture()
        try await fixture.openAtPrompt()
        let panelID = try #require(fixture.store.state.coordinator?.panelID)

        // The user types in the coordinator's terminal and has not sent it.
        fixture.terminals.handleLocalInput(for: panelID, kind: .key)
        #expect(try fixture.controller.send("wake") == .queued(position: 1, hold: .userDraft))
        await fixture.settle()
        #expect(fixture.typedTexts.isEmpty)
        #expect(try fixture.status().hold == .userDraft)

        // They send their message: that turn runs, then the entry goes in.
        try fixture.setStatus(.working)
        try fixture.setStatus(.idle)
        await fixture.waitUntil("the entry is typed after the user's turn") { fixture.typedTexts == ["wake"] }

        // Text typed during a turn is still in the composer when it ends.
        try fixture.setStatus(.working)
        fixture.terminals.handleLocalInput(for: panelID, kind: .paste)
        try fixture.setStatus(.idle)
        #expect(try fixture.controller.send("second wake") == .queued(position: 1, hold: .settling))
        await fixture.settle()
        #expect(fixture.typedTexts == ["wake"])
        #expect(try fixture.status().hold == .userDraft)
    }

    @Test func sendWithNoAgentWaitsForOpenAndForTheAgentToReportItsStart() async throws {
        let fixture = try Fixture()
        let first = try await fixture.controller.open()
        let panelID = try #require(first.location.panelID)
        #expect(fixture.sessions.handleCommandFinished(panelID: panelID, exitCode: 0, at: Date()))

        #expect(try fixture.controller.send("while you were out") == .queued(position: 1, hold: .noSession))
        #expect(try fixture.status().queuedCount == 1)

        // Open starts the agent. Its process is not up yet, so nothing is
        // typed into the shell that launches it.
        try await fixture.controller.open()
        await fixture.settle()
        #expect(fixture.typedTexts.isEmpty)
        #expect(try fixture.status().hold == .agentStarting)

        try fixture.reportAgentStarted()
        await fixture.waitUntil("the entry is typed once the agent is up") { fixture.typedTexts == ["while you were out"] }
        #expect(fixture.typed.first?.panelID == panelID)
    }

    @Test func theQueueSurvivesARestartAndGoesToTheNewSession() async throws {
        let fixture = try Fixture()
        try await fixture.openAtPrompt()
        let oldPanelID = try #require(fixture.store.state.coordinator?.panelID)
        try fixture.setStatus(.working)
        #expect(try fixture.controller.send("one") == .queued(position: 1, hold: .busy))
        #expect(try fixture.controller.send("two") == .queued(position: 2, hold: .busy))

        let restarted = try await fixture.controller.restart()
        let newPanelID = try #require(restarted.location.panelID)
        #expect(newPanelID != oldPanelID)
        #expect(try fixture.status().queuedCount == 2)
        try fixture.reportAgentStarted()
        await fixture.waitUntil("the first entry reaches the new session") { fixture.typedTexts == ["one"] }
        #expect(fixture.typed.first?.panelID == newPanelID)
        try fixture.setStatus(.working)
        try fixture.setStatus(.idle)
        await fixture.waitUntil("the second entry follows") { fixture.typedTexts == ["one", "two"] }
        #expect(fixture.typed.allSatisfy { $0.panelID == newPanelID })
    }

    @Test func anUnconfirmedSubmitHoldsTheNextEntryUntilATurnRuns() async throws {
        let fixture = try Fixture()
        try await fixture.openAtPrompt()
        // The text went in, but the terminal did not confirm Return. It is
        // not typed again, and nothing is typed after it.
        fixture.nextSubmitIsUnconfirmed = true
        #expect(try fixture.controller.send("one") == .sentUnconfirmed)
        #expect(try fixture.controller.send("two") == .queued(position: 1, hold: .awaitingTurn))
        await fixture.settle()
        #expect(fixture.typedTexts == ["one"])
        #expect(try fixture.status().hold == .awaitingTurn)

        // The user submits what is in the composer: after that turn, the
        // next entry goes in.
        try fixture.setStatus(.working)
        try fixture.setStatus(.idle)
        await fixture.waitUntil("the next entry is typed after the turn") { fixture.typedTexts == ["one", "two"] }
    }

    @Test func textSentDuringARestartWaitsForTheNewAgent() async throws {
        let fixture = try Fixture(readinessTimeout: .seconds(5))
        try await fixture.openAtPrompt()
        let oldPanelID = try #require(fixture.store.state.coordinator?.panelID)
        // The agent that runs is at an open prompt. The terminal for the new
        // session is not ready yet, so the restart waits.
        fixture.tasks.router.promptStateByPanelID[oldPanelID] = .idleAtPrompt
        fixture.tasks.router.defaultPromptState = .unavailable
        let restart = Task { try await fixture.controller.restart() }
        await fixture.waitUntil("the restart is under way") { fixture.controller.isStarting }

        // Text typed now would go to the agent that is about to end.
        #expect(try fixture.controller.send("a wake", queueWhenHeld: false) == .held(.agentStarting))
        #expect(try fixture.controller.send("a message") == .queued(position: 1, hold: .agentStarting))
        await fixture.settle()
        #expect(fixture.typedTexts.isEmpty)

        fixture.tasks.router.defaultPromptState = .idleAtPrompt
        let restarted = try await restart.value
        #expect(restarted.location.panelID != oldPanelID)
        try fixture.reportAgentStarted()
        await fixture.waitUntil("the message reaches the new agent") { fixture.typedTexts == ["a message"] }
        #expect(fixture.typed.first?.panelID == restarted.location.panelID)
    }

    @Test func closingTheCoordinatorsTerminalHoldsTheQueueUntilARestart() async throws {
        let fixture = try Fixture()
        let opened = try await fixture.openAtPrompt()
        let panelID = try #require(opened.location.panelID)
        // Another tab keeps the workspace open.
        #expect(fixture.store.send(.createBackgroundTerminalTab(
            workspaceID: opened.location.workspaceID, tabID: UUID(), panelID: UUID(), terminalCWD: fixture.directory.path
        )))
        try fixture.setStatus(.working)
        #expect(try fixture.controller.send("kept") == .queued(position: 1, hold: .busy))
        #expect(fixture.store.send(.closePanel(panelID: panelID)))

        var status = try fixture.status()
        #expect(status.location.panelID == nil)
        #expect(status.agentState == .notRunning)
        await fixture.waitUntil("the queue waits for an agent") { fixture.controller.hold == .noSession }
        #expect(fixture.typedTexts.isEmpty)

        let restarted = try await fixture.controller.restart()
        #expect(restarted.location.workspaceID == opened.location.workspaceID)
        try fixture.reportAgentStarted()
        await fixture.waitUntil("the entry reaches the new terminal") { fixture.typedTexts == ["kept"] }
        status = try fixture.status()
        #expect(status.location.panelID == restarted.location.panelID)
        #expect(fixture.typed.first?.panelID == restarted.location.panelID)
    }

    @Test func aTerminalThatRefusesTheTextKeepsTheEntry() async throws {
        let fixture = try Fixture()
        try await fixture.openAtPrompt()
        fixture.typingSucceeds = false
        #expect(try fixture.controller.send("later") == .queued(position: 1, hold: .terminalUnavailable))
        fixture.typingSucceeds = true
        await fixture.waitUntil("the entry is typed when the terminal takes it") { fixture.typedTexts == ["later"] }
    }

    @Test func sendRefusesWhatItCannotKeep() async throws {
        let fixture = try Fixture()
        func expectError(_ mention: String, _ text: String, sourceLocation: SourceLocation = #_sourceLocation) {
            do {
                try fixture.controller.send(text)
                Issue.record("expected an error", sourceLocation: sourceLocation)
            } catch let error as CoordinatorError {
                #expect(error.message.contains(mention), sourceLocation: sourceLocation)
            } catch {
                Issue.record("unexpected error \(error)", sourceLocation: sourceLocation)
            }
        }
        expectError("no coordinator", "hello")

        try await fixture.openAtPrompt()
        expectError("empty", " \n ")
        try fixture.setStatus(.working)
        for index in 0..<CoordinatorController.maximumQueuedEntries {
            #expect(try fixture.controller.send("entry \(index)") == .queued(position: index + 1, hold: .busy))
        }
        expectError("50 messages", "one too many")

        // Closing the workspace removes the coordinator and its queue.
        let workspaceID = try #require(fixture.store.state.coordinatorWorkspaceID)
        #expect(fixture.store.send(.closeWorkspace(workspaceID: workspaceID)))
        #expect(fixture.controller.status == nil)
        expectError("no coordinator", "hello")
        try await fixture.openAtPrompt()
        #expect(try fixture.status().queuedCount == 0)
        #expect(fixture.typedTexts.isEmpty)
    }
}
