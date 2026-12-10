import RemoteProtocol
import Darwin
import CoreState
import Foundation
import Testing
@testable import ToasttyApp

struct AutomationSocketServerAppControlTests: AutomationSocketServerTestSupport {
    @Test
    func automationLaunchAgentUsesSharedLaunchService() async throws {
        let socketPath = temporarySocketPath()
        let terminalRouter = TestTerminalCommandRouter()
        await MainActor.run {
            terminalRouter.defaultPromptState = .idleAtPrompt
        }
        let server = try await MainActor.run {
            try makeServer(
                socketPath: socketPath,
                automationConfig: AutomationConfig(
                    runID: "launch-agent",
                    fixtureName: nil,
                    artifactsDirectory: nil,
                    socketPath: socketPath,
                    disableAnimations: true,
                    fixedLocaleIdentifier: nil,
                    fixedTimeZoneIdentifier: nil
                ),
                terminalCommandRouter: terminalRouter
            )
        }
        defer {
            withExtendedLifetime(server.server) {}
        }

        try waitForSocket(at: socketPath)

        let response = try sendRequest(
            AutomationRequestEnvelope(
                requestID: UUID().uuidString,
                command: "automation.launch_agent",
                payload: [
                    "profileID": .string(AgentKind.codex.rawValue),
                ]
            ),
            socketPath: socketPath
        )

        #expect(response.ok)
        let sessionID = try #require(response.result?.string("sessionID"))
        let command = try #require(response.result?.string("command"))
        #expect(response.result?.string("profileID") == AgentKind.codex.rawValue)
        #expect(response.result?.string("agent") == AgentKind.codex.rawValue)
        #expect(response.result?.string("panelID") == server.panelID.uuidString)
        #expect(response.result?.string("workspaceID") == server.workspaceID.uuidString)
        #expect(command.contains("TOASTTY_SESSION_ID=\(sessionID)"))
        #expect(command.contains("TOASTTY_PANEL_ID=\(server.panelID.uuidString)"))
        #expect(command.contains("codex -c "))
        #expect(command.contains("notify=["))
        #expect(command.contains("codex-notify.sh"))
        let activeAgent = await MainActor.run {
            server.sessionRuntimeStore.sessionRegistry.activeSession(sessionID: sessionID)?.agent
        }
        #expect(activeAgent == .codex)
    }

    @Test
    func appControlListsActionsWithoutAutomationMode() async throws {
        let socketPath = temporarySocketPath()
        let server = try await MainActor.run {
            try makeServer(socketPath: socketPath)
        }
        defer {
            withExtendedLifetime(server.server) {}
        }

        try waitForSocket(at: socketPath)

        let response = try sendRequest(
            AutomationRequestEnvelope(
                requestID: UUID().uuidString,
                command: "app_control.list_actions"
            ),
            socketPath: socketPath
        )

        #expect(response.ok)
        let commands: [AutomationJSONValue]
        switch response.result?["commands"] {
        case .array(let values):
            commands = values
        default:
            Issue.record("expected commands array")
            return
        }
        let ids = commands.compactMap { entry -> String? in
            guard case .object(let object) = entry else {
                return nil
            }
            return object.string("id")
        }
        #expect(ids.contains("window.create"))
        #expect(ids.contains("window.sidebar.toggle"))
        #expect(ids.contains("workspace.move"))
        #expect(ids.contains("workspace.tab.move"))
        #expect(ids.contains("panel.close"))
        #expect(ids.contains("panel.browser.reload"))
        #expect(ids.contains("agent.launch"))
        #expect(ids.contains("config.reload") == false)

        let agentLaunchDescriptor = commands.compactMap { entry -> [String: AutomationJSONValue]? in
            guard case .object(let object) = entry,
                  object.string("id") == "agent.launch" else {
                return nil
            }
            return object
        }.first
        let agentLaunchParameters: [[String: AutomationJSONValue]]
        switch agentLaunchDescriptor?["parameters"] {
        case .array(let values):
            agentLaunchParameters = values.compactMap { value in
                guard case .object(let object) = value else { return nil }
                return object
            }
        default:
            agentLaunchParameters = []
        }
        let modelParameter = agentLaunchParameters.first { $0.string("name") == "model" }
        let reasoningParameter = agentLaunchParameters.first { $0.string("name") == "reasoningEffort" }
        let forkParameter = agentLaunchParameters.first { $0.string("name") == "forkFromSessionID" }
        let directoriesParameter = agentLaunchParameters.first { $0.string("name") == "additionalDirectories" }
        #expect(forkParameter?.stringArray("supportedProfileIDs") == ["codex", "claude"])
        #expect(directoriesParameter?.stringArray("supportedProfileIDs") == ["codex", "claude"])
        #expect(directoriesParameter?["repeatable"] == .bool(true))
        #expect(modelParameter?.stringArray("supportedProfileIDs") == [
            "codex", "claude", "cursor", "grok", "antigravity", "opencode", "mimocode", "pi",
        ])
        #expect(reasoningParameter?.stringArray("supportedProfileIDs") == [
            "codex", "claude", "grok", "antigravity", "pi",
        ])

        let panelCloseDescriptor = commands.compactMap { entry -> [String: AutomationJSONValue]? in
            guard case .object(let object) = entry,
                  object.string("id") == "panel.close" else {
                return nil
            }
            return object
        }.first
        let panelCloseParameters: [AutomationJSONValue]
        switch panelCloseDescriptor?["parameters"] {
        case .array(let values):
            panelCloseParameters = values
        default:
            panelCloseParameters = []
        }
        let terminateRunningProcessParameter = panelCloseParameters.compactMap { parameter -> [String: AutomationJSONValue]? in
            guard case .object(let object) = parameter,
                  object.string("name") == "terminateRunningProcess" else {
                return nil
            }
            return object
        }.first
        #expect(terminateRunningProcessParameter?.string("valueType") == "boolean")
        #expect(terminateRunningProcessParameter?.bool("required") == false)
    }

    @Test
    func appControlRunActionCanToggleSidebarWithoutAutomationMode() async throws {
        let socketPath = temporarySocketPath()
        let server = try await MainActor.run {
            try makeServer(socketPath: socketPath)
        }
        defer {
            withExtendedLifetime(server.server) {}
        }

        try waitForSocket(at: socketPath)

        let initialSidebarVisible = await MainActor.run {
            server.store.state.windows.first?.sidebarVisible
        }
        #expect(initialSidebarVisible == true)

        let response = try sendRequest(
            AutomationRequestEnvelope(
                requestID: UUID().uuidString,
                command: "app_control.run_action",
                payload: [
                    "id": .string("window.sidebar.toggle"),
                    "args": .object([:]),
                ]
            ),
            socketPath: socketPath
        )

        #expect(response.ok)
        #expect(response.result?.int("stateVersion") == 1)
        let toggledSidebarVisible = await MainActor.run {
            server.store.state.windows.first?.sidebarVisible
        }
        #expect(toggledSidebarVisible == false)
    }

    @Test
    func appControlPanelCloseRejectsRunningTerminalWithoutPresentingAlert() async throws {
        let socketPath = temporarySocketPath()
        let server = try await MainActor.run {
            try makeServer(
                socketPath: socketPath,
                shouldConfirmPanelClose: true,
                terminalCloseAssessmentProvider: { _ in
                    TerminalCloseConfirmationAssessment(
                        requiresConfirmation: true,
                        runningCommand: "sleep 30"
                    )
                },
                runningTerminalCloseConfirmationPresenter: { _ in
                    Issue.record("app-control panel.close must not present interactive confirmation")
                    return false
                }
            )
        }
        defer {
            withExtendedLifetime(server.server) {}
        }

        try waitForSocket(at: socketPath)
        let response = try sendRequest(
            AutomationRequestEnvelope(
                requestID: UUID().uuidString,
                command: "app_control.run_action",
                payload: [
                    "id": .string("panel.close"),
                    "args": .object([
                        "workspaceID": .string(server.workspaceID.uuidString),
                    ]),
                ]
            ),
            socketPath: socketPath
        )

        #expect(response.ok == false)
        #expect(response.error?.code == "CONFIRMATION_REQUIRED")
        #expect(response.error?.message.contains("terminateRunningProcess=true") == true)
        let panelStillExists = await MainActor.run {
            server.store.state.workspaceSelection(containingPanelID: server.panelID) != nil
        }
        #expect(panelStillExists)
    }

    @Test
    func appControlPanelCloseTerminatesRunningProcessWhenExplicitlyRequested() async throws {
        let socketPath = temporarySocketPath()
        let server = try await MainActor.run {
            try makeServer(
                socketPath: socketPath,
                shouldConfirmPanelClose: true,
                terminalCloseAssessmentProvider: { _ in
                    TerminalCloseConfirmationAssessment(
                        requiresConfirmation: true,
                        runningCommand: "sleep 30"
                    )
                },
                runningTerminalCloseConfirmationPresenter: { _ in
                    Issue.record("explicit non-interactive panel.close must not present confirmation")
                    return false
                }
            )
        }
        defer {
            withExtendedLifetime(server.server) {}
        }

        try waitForSocket(at: socketPath)
        let response = try sendRequest(
            AutomationRequestEnvelope(
                requestID: UUID().uuidString,
                command: "app_control.run_action",
                payload: [
                    "id": .string("panel.close"),
                    "args": .object([
                        "workspaceID": .string(server.workspaceID.uuidString),
                        // toastty action run encodes key=value arguments as strings.
                        "terminateRunningProcess": .string("true"),
                    ]),
                ]
            ),
            socketPath: socketPath
        )

        #expect(response.ok)
        #expect(response.result?.int("stateVersion") == 1)
        let panelStillExists = await MainActor.run {
            server.store.state.workspaceSelection(containingPanelID: server.panelID) != nil
        }
        #expect(panelStillExists == false)
    }

    @Test
    func appControlPanelCloseFailsClosedWhenTerminalAssessmentIsUnavailable() async throws {
        let socketPath = temporarySocketPath()
        let server = try await MainActor.run {
            try makeServer(
                socketPath: socketPath,
                shouldConfirmPanelClose: true,
                terminalCloseAssessmentProvider: { _ in nil }
            )
        }
        defer {
            withExtendedLifetime(server.server) {}
        }

        try waitForSocket(at: socketPath)
        let response = try sendRequest(
            AutomationRequestEnvelope(
                requestID: UUID().uuidString,
                command: "app_control.run_action",
                payload: [
                    "id": .string("panel.close"),
                    "args": .object([
                        "workspaceID": .string(server.workspaceID.uuidString),
                    ]),
                ]
            ),
            socketPath: socketPath
        )

        #expect(response.ok == false)
        #expect(response.error?.code == "CLOSE_BLOCKED")
        let panelStillExists = await MainActor.run {
            server.store.state.workspaceSelection(containingPanelID: server.panelID) != nil
        }
        #expect(panelStillExists)
    }

    @Test
    func appControlPanelCloseNeverUsesTerminalForceToDiscardDirtyDocument() async throws {
        let socketPath = temporarySocketPath()
        let server = try await MainActor.run {
            let server = try makeServer(
                socketPath: socketPath,
                shouldConfirmPanelClose: true,
                localDocumentCloseConfirmationStateProvider: { _ in
                    LocalDocumentCloseConfirmationState(kind: .dirtyDraft, displayName: "README.md")
                },
                discardLocalDocumentDraftConfirmationPresenter: { _ in
                    Issue.record("app-control panel.close must not present document confirmation")
                    return false
                }
            )
            _ = server.store.send(
                .createWebPanel(
                    workspaceID: server.workspaceID,
                    panel: WebPanelState(
                        definition: .localDocument,
                        title: "README.md",
                        localDocument: LocalDocumentState(filePath: "/tmp/README.md")
                    ),
                    placement: .newTab
                )
            )
            return server
        }
        defer {
            withExtendedLifetime(server.server) {}
        }

        try waitForSocket(at: socketPath)
        let localDocumentPanelID = try await MainActor.run {
            try #require(server.store.selectedWorkspace?.focusedPanelID)
        }
        let response = try sendRequest(
            AutomationRequestEnvelope(
                requestID: UUID().uuidString,
                command: "app_control.run_action",
                payload: [
                    "id": .string("panel.close"),
                    "args": .object([
                        "workspaceID": .string(server.workspaceID.uuidString),
                        "terminateRunningProcess": .bool(true),
                    ]),
                ]
            ),
            socketPath: socketPath
        )

        #expect(response.ok == false)
        #expect(response.error?.code == "CONFIRMATION_REQUIRED")
        let panelStillExists = await MainActor.run {
            server.store.state.workspaceSelection(containingPanelID: localDocumentPanelID) != nil
        }
        #expect(panelStillExists)
    }

    @Test
    func appControlRunActionRejectsNonObjectArgs() async throws {
        let socketPath = temporarySocketPath()
        let server = try await MainActor.run {
            try makeServer(socketPath: socketPath)
        }
        defer {
            withExtendedLifetime(server.server) {}
        }

        try waitForSocket(at: socketPath)

        let response = try sendRequest(
            AutomationRequestEnvelope(
                requestID: UUID().uuidString,
                command: "app_control.run_action",
                payload: [
                    "id": .string("window.sidebar.toggle"),
                    "args": .string("not-an-object"),
                ]
            ),
            socketPath: socketPath
        )

        #expect(response.ok == false)
        #expect(response.error?.code == "INVALID_PAYLOAD")
        #expect(response.error?.message == "args must be an object")
    }

    @Test
    func appControlRunQueryReturnsWorkspaceSnapshotWithoutAutomationMode() async throws {
        let socketPath = temporarySocketPath()
        let server = try await MainActor.run {
            try makeServer(socketPath: socketPath)
        }
        defer {
            withExtendedLifetime(server.server) {}
        }

        try waitForSocket(at: socketPath)

        let response = try sendRequest(
            AutomationRequestEnvelope(
                requestID: UUID().uuidString,
                command: "app_control.run_query",
                payload: [
                    "id": .string("workspace.snapshot"),
                    "args": .object([:]),
                ]
            ),
            socketPath: socketPath
        )

        #expect(response.ok)
        #expect(response.result?.string("workspaceID") == server.workspaceID.uuidString)
        #expect(response.result?.int("panelCount") == 1)
    }

    @Test
    func appControlRunQueryReturnsAnnotationKeysWithoutAutomationMode() async throws {
        let socketPath = temporarySocketPath()
        let runtimeHomeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("toastty-socket-annotation-tests-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: runtimeHomeURL)
        }
        let annotationStyleStore = await MainActor.run {
            AnnotationStyleStore(
                runtimePaths: ToasttyRuntimePaths.resolve(
                    homeDirectoryPath: runtimeHomeURL.path,
                    environment: [ToasttyRuntimePaths.environmentKey: runtimeHomeURL.path]
                )
            )
        }
        let server = try await MainActor.run {
            try makeServer(
                socketPath: socketPath,
                annotationStyleStore: annotationStyleStore
            )
        }
        defer {
            withExtendedLifetime(server.server) {}
        }

        try waitForSocket(at: socketPath)

        let setResponse = try sendRequest(
            AutomationRequestEnvelope(
                requestID: UUID().uuidString,
                command: "app_control.run_action",
                payload: [
                    "id": .string("workspace.set-annotation"),
                    "args": .object([
                        "workspaceID": .string(server.workspaceID.uuidString),
                        "key": .string("github-pr"),
                        "text": .string("PR #4512"),
                    ]),
                ]
            ),
            socketPath: socketPath
        )
        #expect(setResponse.ok)

        let response = try sendRequest(
            AutomationRequestEnvelope(
                requestID: UUID().uuidString,
                command: "app_control.run_query",
                payload: [
                    "id": .string("annotation.keys"),
                    "args": .object([:]),
                ]
            ),
            socketPath: socketPath
        )

        #expect(response.ok)
        #expect(response.result?.stringArray("keys") == ["github-pr"])
    }

    @Test
    func appControlRunActionCanLaunchAgentWithoutAutomationMode() async throws {
        let socketPath = temporarySocketPath()
        let terminalRouter = TestTerminalCommandRouter()
        await MainActor.run {
            terminalRouter.defaultPromptState = .idleAtPrompt
        }
        let server = try await MainActor.run {
            try makeServer(socketPath: socketPath, terminalCommandRouter: terminalRouter)
        }
        defer {
            withExtendedLifetime(server.server) {}
        }

        try waitForSocket(at: socketPath)

        let response = try sendRequest(
            AutomationRequestEnvelope(
                requestID: UUID().uuidString,
                command: "app_control.run_action",
                payload: [
                    "id": .string("agent.launch"),
                    "args": .object([
                        "profileID": .string(AgentKind.codex.rawValue),
                        "model": .string("gpt-5.6-codex"),
                        "reasoningEffort": .string("high"),
                        "initialPrompt": .string("Review the launch evidence."),
                    ]),
                ]
            ),
            socketPath: socketPath
        )

        #expect(response.ok)
        let sessionID = try #require(response.result?.string("sessionID"))
        #expect(response.result?.string("panelID") == server.panelID.uuidString)
        #expect(response.result?.int("stateVersion") == 1)
        let command = try #require(response.result?.string("command"))
        #expect(command.contains("--model gpt-5.6-codex"))
        #expect(command.contains("model_reasoning_effort=\"high\""))
        #expect(command.contains("notify="))
        let modelRange = try #require(command.range(of: "--model gpt-5.6-codex"))
        let promptRange = try #require(command.range(of: "Review the launch evidence."))
        #expect(modelRange.lowerBound < promptRange.lowerBound)
        let activeAgent = await MainActor.run {
            server.sessionRuntimeStore.sessionRegistry.activeSession(sessionID: sessionID)?.agent
        }
        #expect(activeAgent == .codex)
    }

    @Test
    func appControlSplitReturnsCreatedPanelAndImmediateLaunchWaitsForItsSurface() async throws {
        let socketPath = temporarySocketPath()
        let terminalRouter = TestTerminalCommandRouter()
        await MainActor.run {
            terminalRouter.defaultPromptState = .busy
        }
        let server = try await MainActor.run {
            try makeServer(socketPath: socketPath, terminalCommandRouter: terminalRouter)
        }
        defer {
            withExtendedLifetime(server.server) {}
        }

        try waitForSocket(at: socketPath)

        let splitResponse = try sendRequest(
            AutomationRequestEnvelope(
                requestID: UUID().uuidString,
                command: "app_control.run_action",
                payload: [
                    "id": .string("workspace.split.right"),
                    "args": .object([
                        "workspaceID": .string(server.workspaceID.uuidString),
                    ]),
                ]
            ),
            socketPath: socketPath
        )

        #expect(splitResponse.ok)
        #expect(splitResponse.result?.string("workspaceID") == server.workspaceID.uuidString)
        #expect(splitResponse.result?.int("stateVersion") == 1)
        let createdPanelID = try #require(
            splitResponse.result?.string("panelID").flatMap(UUID.init(uuidString:))
        )
        #expect(createdPanelID != server.panelID)
        let focusedPanelID = await MainActor.run {
            server.store.state.workspacesByID[server.workspaceID]?.focusedPanelID
        }
        #expect(focusedPanelID == createdPanelID)

        await MainActor.run {
            terminalRouter.promptStateByPanelID[createdPanelID] = .unavailable
        }
        let surfaceReadiness = Task { @MainActor in
            try await Task.sleep(for: .milliseconds(50))
            terminalRouter.promptStateByPanelID[createdPanelID] = .idleAtPrompt
        }

        let launchResponse = try sendRequest(
            AutomationRequestEnvelope(
                requestID: UUID().uuidString,
                command: "app_control.run_action",
                payload: [
                    "id": .string("agent.launch"),
                    "args": .object([
                        "workspaceID": .string(server.workspaceID.uuidString),
                        "panelID": .string(createdPanelID.uuidString),
                        "profileID": .string(AgentKind.codex.rawValue),
                    ]),
                ]
            ),
            socketPath: socketPath
        )
        _ = await surfaceReadiness.result

        #expect(launchResponse.ok)
        #expect(launchResponse.result?.string("panelID") == createdPanelID.uuidString)
        #expect(launchResponse.result?.int("stateVersion") == 2)
        let sentPanelIDs = await MainActor.run {
            Set(terminalRouter.sentTextByPanelID.keys)
        }
        #expect(sentPanelIDs == Set([createdPanelID]))
    }

    @Test
    func appControlLaunchStillRejectsBusyTerminal() async throws {
        let socketPath = temporarySocketPath()
        let terminalRouter = TestTerminalCommandRouter()
        await MainActor.run {
            terminalRouter.defaultPromptState = .busy
        }
        let server = try await MainActor.run {
            try makeServer(socketPath: socketPath, terminalCommandRouter: terminalRouter)
        }
        defer {
            withExtendedLifetime(server.server) {}
        }

        try waitForSocket(at: socketPath)

        let response = try sendRequest(
            AutomationRequestEnvelope(
                requestID: UUID().uuidString,
                command: "app_control.run_action",
                payload: [
                    "id": .string("agent.launch"),
                    "args": .object([
                        "panelID": .string(server.panelID.uuidString),
                        "profileID": .string(AgentKind.codex.rawValue),
                    ]),
                ]
            ),
            socketPath: socketPath
        )

        #expect(response.ok == false)
        #expect(response.error?.code == "INVALID_PAYLOAD")
        #expect(response.error?.message == "The target terminal is not at an interactive prompt.")
        let remainedUnmutated = await MainActor.run {
            terminalRouter.sentTextByPanelID.isEmpty
                && server.sessionRuntimeStore.sessionRegistry.sessionsByID.isEmpty
        }
        #expect(remainedUnmutated)
    }

    @Test
    func appControlLaunchStopsWaitingWhenTargetPanelCloses() async throws {
        let socketPath = temporarySocketPath()
        let terminalRouter = TestTerminalCommandRouter()
        await MainActor.run {
            terminalRouter.defaultPromptState = .unavailable
        }
        let server = try await MainActor.run {
            try makeServer(socketPath: socketPath, terminalCommandRouter: terminalRouter)
        }
        defer {
            withExtendedLifetime(server.server) {}
        }

        try waitForSocket(at: socketPath)

        let panelClosure = Task { @MainActor in
            try await Task.sleep(for: .milliseconds(50))
            _ = server.store.send(.closePanel(panelID: server.panelID))
        }
        let response = try sendRequest(
            AutomationRequestEnvelope(
                requestID: UUID().uuidString,
                command: "app_control.run_action",
                payload: [
                    "id": .string("agent.launch"),
                    "args": .object([
                        "panelID": .string(server.panelID.uuidString),
                        "profileID": .string(AgentKind.codex.rawValue),
                    ]),
                ]
            ),
            socketPath: socketPath
        )
        _ = await panelClosure.result

        #expect(response.ok == false)
        #expect(response.error?.code == "INVALID_PAYLOAD")
        #expect(response.error?.message == "The target panel no longer exists.")
        let remainedUnmutated = await MainActor.run {
            terminalRouter.sentTextByPanelID.isEmpty
                && server.sessionRuntimeStore.sessionRegistry.sessionsByID.isEmpty
        }
        #expect(remainedUnmutated)
    }

    @Test
    func appControlLaunchRejectsMalformedExplicitUUIDSelectors() async throws {
        let socketPath = temporarySocketPath()
        let terminalRouter = TestTerminalCommandRouter()
        await MainActor.run {
            terminalRouter.defaultPromptState = .idleAtPrompt
        }
        let server = try await MainActor.run {
            try makeServer(socketPath: socketPath, terminalCommandRouter: terminalRouter)
        }
        defer {
            withExtendedLifetime(server.server) {}
        }

        try waitForSocket(at: socketPath)

        for selector in ["workspaceID", "panelID"] {
            let response = try sendRequest(
                AutomationRequestEnvelope(
                    requestID: UUID().uuidString,
                    command: "app_control.run_action",
                    payload: [
                        "id": .string("agent.launch"),
                        "args": .object([
                            selector: .string("undefined"),
                            "profileID": .string(AgentKind.codex.rawValue),
                        ]),
                    ]
                ),
                socketPath: socketPath
            )

            #expect(response.ok == false)
            #expect(response.error?.code == "INVALID_PAYLOAD")
            #expect(response.error?.message == "\(selector) must be a UUID")
        }

        let remainedUnmutated = await MainActor.run {
            terminalRouter.sentTextByPanelID.isEmpty
                && server.sessionRuntimeStore.sessionRegistry.sessionsByID.isEmpty
        }
        #expect(remainedUnmutated)
    }

    @Test
    func appControlRejectsUnsupportedReasoningBeforeManagedSessionOrTerminalMutation() async throws {
        let socketPath = temporarySocketPath()
        let terminalRouter = TestTerminalCommandRouter()
        await MainActor.run {
            terminalRouter.defaultPromptState = .busy
        }
        let server = try await MainActor.run {
            try makeServer(socketPath: socketPath, terminalCommandRouter: terminalRouter)
        }
        defer {
            withExtendedLifetime(server.server) {}
        }

        try waitForSocket(at: socketPath)

        for profileID in ["opencode", "mimocode"] {
            let response = try sendRequest(
                AutomationRequestEnvelope(
                    requestID: UUID().uuidString,
                    command: "app_control.run_action",
                    payload: [
                        "id": .string("agent.launch"),
                        "args": .object([
                            "profileID": .string(profileID),
                            "model": .string("provider/model"),
                            "reasoningEffort": .string("high"),
                        ]),
                    ]
                ),
                socketPath: socketPath
            )

            #expect(response.ok == false)
            #expect(response.error?.code == "INVALID_PAYLOAD")
            #expect(response.error?.message == "Agent profile '\(profileID)' does not support reasoningEffort.")
        }

        let remainedUnmutated = await MainActor.run {
            terminalRouter.sentTextByPanelID.isEmpty
                && server.sessionRuntimeStore.sessionRegistry.sessionsByID.isEmpty
        }
        #expect(remainedUnmutated)
    }

    @Test
    func appControlRejectsUnsafeCustomProfileArgvBeforeManagedSessionOrTerminalMutation() async throws {
        let socketPath = temporarySocketPath()
        let terminalRouter = TestTerminalCommandRouter()
        await MainActor.run {
            terminalRouter.defaultPromptState = .busy
        }
        let server = try await MainActor.run {
            try makeServer(
                socketPath: socketPath,
                terminalCommandRouter: terminalRouter,
                agentCatalogProvider: TestAgentCatalogProvider(
                    profiles: [
                        AgentProfile(
                            id: "codex",
                            displayName: "Custom Codex",
                            argv: ["custom-wrapper", "codex", "--search"]
                        ),
                    ]
                )
            )
        }
        defer {
            withExtendedLifetime(server.server) {}
        }

        try waitForSocket(at: socketPath)
        let response = try sendRequest(
            AutomationRequestEnvelope(
                requestID: UUID().uuidString,
                command: "app_control.run_action",
                payload: [
                    "id": .string("agent.launch"),
                    "args": .object([
                        "profileID": .string("codex"),
                        "model": .string("replacement-model"),
                    ]),
                ]
            ),
            socketPath: socketPath
        )

        #expect(response.ok == false)
        #expect(response.error?.code == "INVALID_PAYLOAD")
        #expect(response.error?.message.contains("argv cannot safely apply launch overrides") == true)
        let remainedUnmutated = await MainActor.run {
            terminalRouter.sentTextByPanelID.isEmpty
                && server.sessionRuntimeStore.sessionRegistry.sessionsByID.isEmpty
        }
        #expect(remainedUnmutated)
    }

    @Test
    func automationPerformActionRemainsGatedWithoutAutomationMode() async throws {
        let socketPath = temporarySocketPath()
        let server = try await MainActor.run {
            try makeServer(socketPath: socketPath)
        }
        defer {
            withExtendedLifetime(server.server) {}
        }

        try waitForSocket(at: socketPath)

        let response = try sendRequest(
            AutomationRequestEnvelope(
                requestID: UUID().uuidString,
                command: "automation.perform_action",
                payload: [
                    "action": .string("window.sidebar.toggle"),
                    "args": .object([:]),
                ]
            ),
            socketPath: socketPath
        )

        #expect(response.ok == false)
        #expect(response.error?.message == "automation.perform_action requires automation mode")
    }

    @Test
    func automationPerformActionCanToggleSidebar() async throws {
        let socketPath = temporarySocketPath()
        let server = try await MainActor.run {
            try makeServer(
                socketPath: socketPath,
                automationConfig: AutomationConfig(
                    runID: "toggle-sidebar",
                    fixtureName: nil,
                    artifactsDirectory: nil,
                    socketPath: socketPath,
                    disableAnimations: true,
                    fixedLocaleIdentifier: nil,
                    fixedTimeZoneIdentifier: nil
                )
            )
        }
        defer {
            withExtendedLifetime(server.server) {}
        }

        try waitForSocket(at: socketPath)

        let initialSidebarVisible = await MainActor.run {
            server.store.state.windows.first?.sidebarVisible
        }
        #expect(initialSidebarVisible == true)

        let response = try sendRequest(
            AutomationRequestEnvelope(
                requestID: UUID().uuidString,
                command: "automation.perform_action",
                payload: [
                    "action": .string("window.sidebar.toggle"),
                    "args": .object([:]),
                ]
            ),
            socketPath: socketPath
        )

        #expect(response.ok)
        let toggledSidebarVisible = await MainActor.run {
            server.store.state.windows.first?.sidebarVisible
        }
        #expect(toggledSidebarVisible == false)
    }

}
