import RemoteProtocol
import CoreState
import Darwin
import Foundation

struct CLIOptions: Equatable {
    var jsonOutput: Bool
    var socketPath: String
    var socketPathSourceOverride: DiagnosticsSocketPathSource?
}

struct CLIInvocation: Equatable {
    var options: CLIOptions
    var command: CLICommand
    /// Set by `toastty task create --wait`: after the task is created, poll
    /// `task.get` until its setup ends.
    var taskWait: CLITaskWait? = nil
    /// Set by `toastty task watch --wait`: poll `task.watches` until the
    /// watch fires.
    var watchWait: CLIWatchWait? = nil
    /// Set by `toastty webhook`: how to print the result, and whether to
    /// wait for the user's approval.
    var webhook: CLIWebhookOutput? = nil
}

struct CLIWebhookOutput: Equatable {
    static let defaultWaitTimeout: TimeInterval = 600
    static let pollInterval: TimeInterval = 1

    enum Kind: Equatable {
        case saved
        case list
        case test
        case removed
    }

    var kind: Kind
    var name: String?
    /// Set by `webhook add --wait`: how long to wait for approval.
    var waitTimeout: TimeInterval?
}

struct CLITaskWait: Equatable {
    static let defaultTimeout: TimeInterval = 180
    static let pollInterval: TimeInterval = 0.5

    var timeout: TimeInterval
}

struct CLIWatchWait: Equatable {
    static let pollInterval: TimeInterval = 1
    /// `nil` waits until the watch fires.
    var timeout: TimeInterval?
}

struct SessionBackgroundActivitySyncEntry: Equatable {
    var id: String
    var displayName: String?
    var command: String?
    var executionProfile: SessionAgentExecutionProfile?

    init(
        id: String,
        displayName: String? = nil,
        command: String? = nil,
        executionProfile: SessionAgentExecutionProfile? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.command = command
        self.executionProfile = executionProfile?.isEmpty == false ? executionProfile : nil
    }
}

private func appendExecutionProfile(
    _ executionProfile: SessionAgentExecutionProfile?,
    to object: inout [String: AutomationJSONValue]
) {
    guard let executionProfile else { return }
    if let modelIdentifier = executionProfile.modelIdentifier {
        object["modelIdentifier"] = .string(modelIdentifier)
    }
    if let reasoningEffort = executionProfile.reasoningEffort {
        object["reasoningEffort"] = .string(reasoningEffort)
    }
}

enum CLICommand: Equatable {
    case agentPrepareManagedLaunch(ManagedAgentLaunchRequest)
    case agentManagedLaunchPreflightDecision(token: String)
    case appControlList(kind: AppControlCommandKind)
    case appControlRun(kind: AppControlCommandKind, id: String, args: [String: AutomationJSONValue])
    case doctor(DiagnosticsDoctorOptions)
    case diagnosticsCollect(DiagnosticsCollectOptions)
    case diagnosticsSubmit(DiagnosticsSubmitOptions)
    case notify(title: String, body: String, workspaceID: UUID?, panelID: UUID?)
    case setup(SetupCommand)
    case sessionStart(sessionID: String, agent: AgentKind, panelID: UUID, cwd: String?, repoRoot: String?)
    case sessionStatus(
        sessionID: String, panelID: UUID?, kind: SessionStatusKind, summary: String, detail: String?,
        claudeFableQuotaSessionID: String? = nil
    )
    case sessionBackgroundActivity(
        sessionID: String,
        panelID: UUID?,
        phase: SessionBackgroundActivityPhase,
        activityID: String,
        kind: SessionBackgroundActivityKind,
        displayName: String?,
        command: String?,
        processID: Int32?,
        preserveWhenUnlisted: Bool,
        executionProfile: SessionAgentExecutionProfile?
    )
    case sessionBackgroundActivitySync(
        sessionID: String,
        panelID: UUID?,
        kind: SessionBackgroundActivityKind,
        entries: [SessionBackgroundActivitySyncEntry],
        pendingBackgroundTasks: [SessionPendingBackgroundTask],
        preserveUnlistedActivities: Bool
    )
    case sessionClaudeSubagentEvent(sessionID: String, panelID: UUID?, event: ClaudeSubagentEvent)
    case sessionCodexHookEvent(sessionID: String, panelID: UUID?, event: CodexHookEvent)
    case sessionCodexNotifyCompletion(sessionID: String, panelID: UUID?, completion: CodexNotifyCompletion)
    case sessionCursorHookEvent(sessionID: String, panelID: UUID?, event: CursorHookEvent)
    case sessionGrokHookEvent(sessionID: String, panelID: UUID?, event: GrokHookEvent)
    case sessionAntigravityTaskEvent(sessionID: String, panelID: UUID?, event: AntigravityTaskEvent)
    case sessionUpdateFiles(sessionID: String, panelID: UUID?, files: [String], cwd: String?, repoRoot: String?)
    case sessionUpdateResumeRecord(sessionID: String, panelID: UUID?, agent: AgentKind, nativeSessionID: String, sessionFilePath: String, cwd: String?)
    /// A session name the provider reported through Toastty's plugin or
    /// extension. The app validates `name`; the CLI forwards it unaltered.
    case sessionProviderSessionName(sessionID: String, panelID: UUID?, agent: AgentKind, nativeSessionID: String, name: String)
    case sessionProviderConversationReset(
        sessionID: String,
        panelID: UUID?,
        provider: AgentKind,
        nativeSessionID: String,
        snapshotID: String,
        at: Date
    )
    case sessionProviderConversationObservation(
        sessionID: String,
        panelID: UUID?,
        provider: AgentKind,
        nativeSessionID: String,
        snapshotID: String,
        observation: ProviderTranscriptObservation
    )
    case sessionIngestAgentEvent(sessionID: String, panelID: UUID?, source: AgentEventSource, respondToQuestions: Bool = false)
    case sessionStop(sessionID: String, panelID: UUID?, reason: String?)
    case sessionScopeShow(sessionID: String)
    case sessionScopeSetCurrent(sessionID: String, panelID: UUID)
    case sessionScopeSet(sessionID: String, workspaceIDs: [UUID])
    case sessionScopeAdd(sessionID: String, workspaceIDs: [UUID])
    case sessionScopeClear(sessionID: String)

    func makeRequestEnvelope(
        callerSessionID: String? = nil,
        requestID: String = UUID().uuidString
    ) -> AutomationRequestEnvelope? {
        switch self {
        case .agentPrepareManagedLaunch, .agentManagedLaunchPreflightDecision, .doctor, .diagnosticsCollect, .diagnosticsSubmit, .notify, .setup, .sessionStart, .sessionStatus, .sessionBackgroundActivity, .sessionBackgroundActivitySync, .sessionClaudeSubagentEvent, .sessionCodexHookEvent, .sessionCodexNotifyCompletion, .sessionCursorHookEvent, .sessionGrokHookEvent, .sessionAntigravityTaskEvent, .sessionUpdateFiles, .sessionUpdateResumeRecord, .sessionProviderSessionName, .sessionProviderConversationReset, .sessionProviderConversationObservation, .sessionIngestAgentEvent, .sessionStop:
            return nil
        case .appControlList(let kind):
            let command = kind == .action ? "app_control.list_actions" : "app_control.list_queries"
            return AutomationRequestEnvelope(
                requestID: requestID,
                command: command,
                callerSessionID: callerSessionID
            )
        case .appControlRun(let kind, let id, let args):
            let command = kind == .action ? "app_control.run_action" : "app_control.run_query"
            return AutomationRequestEnvelope(
                requestID: requestID,
                command: command,
                callerSessionID: callerSessionID,
                payload: [
                    "id": .string(id),
                    "args": .object(args),
                ]
            )
        case .sessionScopeShow(let sessionID):
            return AutomationRequestEnvelope(
                requestID: requestID,
                command: "session.scope.show",
                callerSessionID: callerSessionID,
                payload: ["sessionID": .string(sessionID)]
            )
        case .sessionScopeSetCurrent(let sessionID, let panelID):
            return AutomationRequestEnvelope(
                requestID: requestID,
                command: "session.scope.set_current",
                callerSessionID: callerSessionID,
                payload: [
                    "sessionID": .string(sessionID),
                    "panelID": .string(panelID.uuidString),
                ]
            )
        case .sessionScopeSet(let sessionID, let workspaceIDs):
            return AutomationRequestEnvelope(
                requestID: requestID,
                command: "session.scope.set",
                callerSessionID: callerSessionID,
                payload: scopePayload(sessionID: sessionID, workspaceIDs: workspaceIDs)
            )
        case .sessionScopeAdd(let sessionID, let workspaceIDs):
            return AutomationRequestEnvelope(
                requestID: requestID,
                command: "session.scope.add",
                callerSessionID: callerSessionID,
                payload: scopePayload(sessionID: sessionID, workspaceIDs: workspaceIDs)
            )
        case .sessionScopeClear(let sessionID):
            return AutomationRequestEnvelope(
                requestID: requestID,
                command: "session.scope.clear",
                callerSessionID: callerSessionID,
                payload: ["sessionID": .string(sessionID)]
            )
        }
    }

    private func scopePayload(sessionID: String, workspaceIDs: [UUID]) -> [String: AutomationJSONValue] {
        [
            "sessionID": .string(sessionID),
            "workspaceIDs": .array(workspaceIDs.map { .string($0.uuidString) }),
        ]
    }

    func makeEventEnvelope(requestID: String = UUID().uuidString) -> AutomationEventEnvelope {
        switch self {
        case .agentPrepareManagedLaunch, .agentManagedLaunchPreflightDecision, .appControlList, .appControlRun, .doctor, .diagnosticsCollect, .diagnosticsSubmit, .setup, .sessionScopeShow, .sessionScopeSetCurrent, .sessionScopeSet, .sessionScopeAdd, .sessionScopeClear:
            preconditionFailure("request-backed commands are handled as requests")

        case .notify(let title, let body, let workspaceID, let panelID):
            var payload: [String: AutomationJSONValue] = [
                "title": .string(title),
                "body": .string(body),
            ]
            if let workspaceID {
                payload["workspaceID"] = .string(workspaceID.uuidString)
            }
            if let panelID {
                payload["panelID"] = .string(panelID.uuidString)
            }
            return AutomationEventEnvelope(
                eventType: "notification.emit",
                requestID: requestID,
                payload: payload
            )

        case .sessionStart(let sessionID, let agent, let panelID, let cwd, let repoRoot):
            var payload: [String: AutomationJSONValue] = [
                "agent": .string(agent.rawValue),
            ]
            if let cwd {
                payload["cwd"] = .string(cwd)
            }
            if let repoRoot {
                payload["repoRoot"] = .string(repoRoot)
            }
            return AutomationEventEnvelope(
                eventType: "session.start",
                sessionID: sessionID,
                panelID: panelID.uuidString,
                requestID: requestID,
                payload: payload
            )

        case .sessionStatus(let sessionID, let panelID, let kind, let summary, let detail, let quotaSessionID):
            var payload: [String: AutomationJSONValue] = [
                "kind": .string(kind.rawValue),
                "summary": .string(summary),
            ]
            if let detail {
                payload["detail"] = .string(detail)
            }
            if let quotaSessionID {
                payload["claudeFableQuotaSessionID"] = .string(quotaSessionID)
            }
            return AutomationEventEnvelope(
                eventType: "session.status",
                sessionID: sessionID,
                panelID: panelID?.uuidString,
                requestID: requestID,
                payload: payload
            )

        case .sessionBackgroundActivity(
            let sessionID,
            let panelID,
            let phase,
            let activityID,
            let kind,
            let displayName,
            let command,
            let processID,
            let preserveWhenUnlisted,
            let executionProfile
        ):
            var payload: [String: AutomationJSONValue] = [
                "phase": .string(phase.rawValue),
                "activityID": .string(activityID),
                "kind": .string(kind.rawValue),
            ]
            if let displayName {
                payload["displayName"] = .string(displayName)
            }
            if let command {
                payload["command"] = .string(command)
            }
            if let processID {
                payload["processID"] = .int(Int(processID))
            }
            if preserveWhenUnlisted {
                payload["preserveWhenUnlisted"] = .bool(true)
            }
            appendExecutionProfile(executionProfile, to: &payload)
            return AutomationEventEnvelope(
                eventType: "session.background_activity",
                sessionID: sessionID,
                panelID: panelID?.uuidString,
                requestID: requestID,
                payload: payload
            )

        case .sessionBackgroundActivitySync(
            let sessionID,
            let panelID,
            let kind,
            let entries,
            let pendingBackgroundTasks,
            let preserveUnlistedActivities
        ):
            let entryValues = entries.map { entry -> AutomationJSONValue in
                var object: [String: AutomationJSONValue] = [
                    "id": .string(entry.id),
                ]
                if let displayName = entry.displayName {
                    object["displayName"] = .string(displayName)
                }
                if let command = entry.command {
                    object["command"] = .string(command)
                }
                appendExecutionProfile(entry.executionProfile, to: &object)
                return .object(object)
            }
            return AutomationEventEnvelope(
                eventType: "session.background_activity",
                sessionID: sessionID,
                panelID: panelID?.uuidString,
                requestID: requestID,
                payload: [
                    "phase": .string(SessionBackgroundActivityPhase.sync.rawValue),
                    "kind": .string(kind.rawValue),
                    "entries": .array(entryValues),
                    // Apps before typed pending tasks read only the count.
                    "pendingCount": .int(pendingBackgroundTasks.count),
                    "pendingTasks": .array(pendingBackgroundTasks.map { task in
                        var object: [String: AutomationJSONValue] = [
                            "id": .string(task.id),
                            "kind": .string(task.kind.rawValue),
                            "label": .string(task.label),
                        ]
                        if let detail = task.detail {
                            object["detail"] = .string(detail)
                        }
                        return .object(object)
                    }),
                    "preserveUnlistedActivities": .bool(preserveUnlistedActivities),
                ]
            )

        case .sessionClaudeSubagentEvent(let sessionID, let panelID, let event):
            var payload: [String: AutomationJSONValue] = [
                "phase": .string(event.phase.rawValue),
                "agentID": .string(event.agentID),
            ]
            if let toolUseID = event.toolUseID { payload["toolUseID"] = .string(toolUseID) }
            if let displayName = event.displayName { payload["displayName"] = .string(displayName) }
            if let command = event.command { payload["command"] = .string(command) }
            if let summary = event.summary { payload["summary"] = .string(summary) }
            if let detail = event.detail { payload["detail"] = .string(detail) }
            appendExecutionProfile(event.executionProfile, to: &payload)
            return AutomationEventEnvelope(
                eventType: "session.claude_subagent_event", sessionID: sessionID,
                panelID: panelID?.uuidString, requestID: requestID, payload: payload
            )

        case .sessionCodexHookEvent(let sessionID, let panelID, let event):
            var payload: [String: AutomationJSONValue] = [
                "hookEventName": .string(event.hookEventName),
            ]
            if let source = event.source {
                payload["source"] = .string(source)
            }
            if let permissionMode = event.permissionMode {
                payload["permissionMode"] = .string(permissionMode)
            }
            if let toolUseID = event.toolUseID {
                payload["toolUseID"] = .string(toolUseID)
            }
            if let callID = event.callID {
                payload["callID"] = .string(callID)
            }
            if let approvalID = event.approvalID {
                payload["approvalID"] = .string(approvalID)
            }
            if let threadID = event.threadID {
                payload["threadID"] = .string(threadID)
            }
            if let turnID = event.turnID {
                payload["turnID"] = .string(turnID)
            }
            if let promptFingerprint = event.promptFingerprint {
                payload["promptFingerprint"] = .string(promptFingerprint)
            }
            if let status = event.status {
                payload["kind"] = .string(status.kind.rawValue)
                payload["summary"] = .string(status.summary)
                if let detail = status.detail {
                    payload["detail"] = .string(detail)
                }
            }
            if let nativeSessionID = event.nativeSessionID {
                payload["nativeSessionID"] = .string(nativeSessionID)
            }
            if let sessionFilePath = event.sessionFilePath {
                payload["sessionFilePath"] = .string(sessionFilePath)
            }
            if let cwd = event.cwd {
                payload["cwd"] = .string(cwd)
            }
            if let subagentID = event.subagentID {
                payload["subagentID"] = .string(subagentID)
            }
            if let subagentType = event.subagentType {
                payload["subagentType"] = .string(subagentType)
            }
            if let spawnMetadata = event.spawnMetadata {
                payload["spawnToolUseID"] = .string(spawnMetadata.toolUseID)
                if let taskName = spawnMetadata.taskName {
                    payload["spawnTaskName"] = .string(taskName)
                }
                if let message = spawnMetadata.message {
                    payload["spawnMessage"] = .string(message)
                }
            }
            return AutomationEventEnvelope(
                eventType: "session.codex_hook_event",
                sessionID: sessionID,
                panelID: panelID?.uuidString,
                requestID: requestID,
                payload: payload
            )

        case .sessionCodexNotifyCompletion(let sessionID, let panelID, let completion):
            var payload: [String: AutomationJSONValue] = [
                "type": .string(completion.notificationType),
                "detail": .string(completion.detail),
                "inputMessageCount": .int(completion.inputMessageCount),
            ]
            if let threadID = completion.threadID {
                payload["threadID"] = .string(threadID)
            }
            if let turnID = completion.turnID {
                payload["turnID"] = .string(turnID)
            }
            if let lastInputMessageFingerprint = completion.lastInputMessageFingerprint {
                payload["lastInputMessageFingerprint"] = .string(lastInputMessageFingerprint)
            }
            return AutomationEventEnvelope(
                eventType: "session.codex_notify_completion",
                sessionID: sessionID,
                panelID: panelID?.uuidString,
                requestID: requestID,
                payload: payload
            )

        case .sessionCursorHookEvent(let sessionID, let panelID, let event):
            var payload: [String: AutomationJSONValue] = [
                "hookEventName": .string(event.hookEventName),
                "cloudHandoff": .bool(event.cloudHandoff),
            ]
            if let conversationID = event.conversationID {
                payload["conversationID"] = .string(conversationID)
            }
            if let generationID = event.generationID {
                payload["generationID"] = .string(generationID)
            }
            if let text = event.text {
                payload["text"] = .string(text)
            }
            if let modelIdentifier = event.modelIdentifier {
                payload["modelIdentifier"] = .string(modelIdentifier)
            }
            if let status = event.status {
                payload["kind"] = .string(status.kind.rawValue)
                payload["summary"] = .string(status.summary)
                if let detail = status.detail {
                    payload["detail"] = .string(detail)
                }
            }
            return AutomationEventEnvelope(
                eventType: "session.cursor_hook_event",
                sessionID: sessionID,
                panelID: panelID?.uuidString,
                requestID: requestID,
                payload: payload
            )

        case .sessionGrokHookEvent(let sessionID, let panelID, let event):
            var payload: [String: AutomationJSONValue] = [
                "kind": .string(event.kind.rawValue),
                "nativeSessionID": .string(event.nativeSessionID),
                "timestamp": .double(event.timestamp.timeIntervalSince1970),
                "isSubagent": .bool(event.isSubagent),
            ]
            if let promptID = event.promptID {
                payload["promptID"] = .string(promptID)
            }
            if let notificationType = event.notificationType {
                payload["notificationType"] = .string(notificationType)
            }
            if let toolName = event.toolName {
                payload["toolName"] = .string(toolName)
            }
            if let toolUseID = event.toolUseID {
                payload["toolUseID"] = .string(toolUseID)
            }
            if let sessionFilePath = event.sessionFilePath {
                payload["sessionFilePath"] = .string(sessionFilePath)
            }
            if let cwd = event.cwd {
                payload["cwd"] = .string(cwd)
            }
            return AutomationEventEnvelope(
                eventType: "session.grok_hook_event",
                sessionID: sessionID,
                panelID: panelID?.uuidString,
                requestID: requestID,
                payload: payload
            )

        case .sessionAntigravityTaskEvent(let sessionID, let panelID, let event):
            return AutomationEventEnvelope(
                eventType: "session.antigravity_task_event",
                sessionID: sessionID,
                panelID: panelID?.uuidString,
                requestID: requestID,
                payload: event.payload
            )

        case .sessionUpdateFiles(let sessionID, let panelID, let files, let cwd, let repoRoot):
            var payload: [String: AutomationJSONValue] = [
                "files": .array(files.map(AutomationJSONValue.string)),
            ]
            if let cwd {
                payload["cwd"] = .string(cwd)
            }
            if let repoRoot {
                payload["repoRoot"] = .string(repoRoot)
            }
            return AutomationEventEnvelope(
                eventType: "session.update_files",
                sessionID: sessionID,
                panelID: panelID?.uuidString,
                requestID: requestID,
                payload: payload
            )

        case .sessionUpdateResumeRecord(let sessionID, let panelID, let agent, let nativeSessionID, let sessionFilePath, let cwd):
            var payload: [String: AutomationJSONValue] = [
                "agent": .string(agent.rawValue),
                "nativeSessionID": .string(nativeSessionID),
                "sessionFilePath": .string(sessionFilePath),
            ]
            if let cwd {
                payload["cwd"] = .string(cwd)
            }
            return AutomationEventEnvelope(
                eventType: "session.update_resume_record",
                sessionID: sessionID,
                panelID: panelID?.uuidString,
                requestID: requestID,
                payload: payload
            )

        case .sessionProviderSessionName(let sessionID, let panelID, let agent, let nativeSessionID, let name):
            return AutomationEventEnvelope(
                eventType: "session.provider_session_name",
                sessionID: sessionID,
                panelID: panelID?.uuidString,
                requestID: requestID,
                payload: [
                    "agent": .string(agent.rawValue),
                    "nativeSessionID": .string(nativeSessionID),
                    "name": .string(name),
                ]
            )

        case .sessionProviderConversationReset(
            let sessionID,
            let panelID,
            let provider,
            let nativeSessionID,
            let snapshotID,
            let date
        ):
            return AutomationEventEnvelope(
                eventType: "session.provider_conversation.reset",
                sessionID: sessionID,
                panelID: panelID?.uuidString,
                timestamp: ISO8601DateFormatter().string(from: date),
                requestID: requestID,
                payload: [
                    "provider": .string(provider.rawValue),
                    "nativeSessionID": .string(nativeSessionID),
                    "snapshotID": .string(snapshotID),
                ]
            )

        case .sessionProviderConversationObservation(
            let sessionID,
            let panelID,
            let provider,
            let nativeSessionID,
            let snapshotID,
            let observation
        ):
            guard let data = try? JSONEncoder().encode(observation),
                  let observationJSON = String(data: data, encoding: .utf8) else {
                preconditionFailure("provider conversation observations must be JSON encodable")
            }
            return AutomationEventEnvelope(
                eventType: "session.provider_conversation.observation",
                sessionID: sessionID,
                panelID: panelID?.uuidString,
                requestID: requestID,
                payload: [
                    "provider": .string(provider.rawValue),
                    "nativeSessionID": .string(nativeSessionID),
                    "snapshotID": .string(snapshotID),
                    "observationJSON": .string(observationJSON),
                ]
            )

        case .sessionIngestAgentEvent:
            preconditionFailure("session ingest agent events are handled locally")

        case .sessionStop(let sessionID, let panelID, let reason):
            var payload: [String: AutomationJSONValue] = [:]
            if let reason {
                payload["reason"] = .string(reason)
            }
            return AutomationEventEnvelope(
                eventType: "session.stop",
                sessionID: sessionID,
                panelID: panelID?.uuidString,
                requestID: requestID,
                payload: payload
            )
        }
    }

    func successMessage(using response: AutomationResponseEnvelope) -> String {
        switch self {
        case .agentPrepareManagedLaunch(let request):
            let resolvedSessionID = response.result?.string("sessionID") ?? request.panelID.uuidString
            return resolvedSessionID
        case .agentManagedLaunchPreflightDecision:
            return "resolved managed launch preflight decision"
        case .doctor:
            return "ran Toastty doctor"
        case .diagnosticsCollect(let options):
            return "wrote diagnostics to \(options.outputPath)"
        case .diagnosticsSubmit(let options):
            return "processed diagnostics file \(options.filePath)"
        case .appControlList:
            return "listed app control commands"
        case .appControlRun(let kind, let id, _):
            if kind == .action {
                return "ran \(id)"
            }
            return "queried \(id)"
        case .notify:
            return "notification emitted"
        case .setup:
            return "ran setup command"
        case .sessionStart(let sessionID, _, _, _, _):
            let resolvedSessionID = response.result?.string("sessionID") ?? sessionID
            return resolvedSessionID
        case .sessionStatus(let sessionID, _, let kind, let summary, _, _):
            return "updated \(sessionID) to \(kind.rawValue): \(summary)"
        case .sessionBackgroundActivity(let sessionID, _, let phase, let activityID, _, _, _, _, _, _):
            return "\(phase.rawValue)ed background activity \(activityID) for \(sessionID)"
        case .sessionBackgroundActivitySync(let sessionID, _, _, let entries, let pendingBackgroundTasks, _):
            return "synced \(entries.count) background activities and \(pendingBackgroundTasks.count) pending tasks for \(sessionID)"
        case .sessionClaudeSubagentEvent(let sessionID, _, let event):
            return "processed Claude child \(event.phase.rawValue) for \(sessionID)"
        case .sessionCodexHookEvent(let sessionID, _, let event):
            return "processed Codex hook \(event.hookEventName) for \(sessionID)"
        case .sessionCodexNotifyCompletion(let sessionID, _, _):
            return "processed Codex notify completion for \(sessionID)"
        case .sessionCursorHookEvent(let sessionID, _, let event):
            return "processed Cursor hook \(event.hookEventName) for \(sessionID)"
        case .sessionAntigravityTaskEvent(let sessionID, _, let event):
            return "processed Antigravity event \(event.kind.rawValue) for \(sessionID)"
        case .sessionGrokHookEvent(let sessionID, _, let event):
            return "processed Grok hook \(event.kind.rawValue) for \(sessionID)"
        case .sessionUpdateFiles(let sessionID, _, let files, _, _):
            let queuedFiles = response.result?.int("queuedFiles") ?? files.count
            return "queued \(queuedFiles) files for \(sessionID)"
        case .sessionUpdateResumeRecord(let sessionID, _, _, _, _, _):
            return "updated resume record for \(sessionID)"
        case .sessionProviderSessionName(let sessionID, _, _, _, _):
            return "processed provider session name for \(sessionID)"
        case .sessionProviderConversationReset(let sessionID, _, _, _, _, _):
            return "reset provider conversation for \(sessionID)"
        case .sessionProviderConversationObservation(let sessionID, _, _, _, _, _):
            return "processed provider conversation event for \(sessionID)"
        case .sessionIngestAgentEvent(_, _, let source, _):
            return "processed \(source.rawValue) event"
        case .sessionStop(let sessionID, _, _):
            return "stopped \(sessionID)"
        case .sessionScopeShow:
            return "showed session scope"
        case .sessionScopeSetCurrent(let sessionID, _):
            return "set current workspace scope for \(sessionID)"
        case .sessionScopeSet(let sessionID, _):
            return "set scope for \(sessionID)"
        case .sessionScopeAdd(let sessionID, _):
            return "added scope for \(sessionID)"
        case .sessionScopeClear(let sessionID):
            return "cleared scope for \(sessionID)"
        }
    }

    var isSessionScopeCommand: Bool {
        switch self {
        case .sessionScopeShow, .sessionScopeSetCurrent, .sessionScopeSet, .sessionScopeAdd, .sessionScopeClear:
            return true
        default:
            return false
        }
    }
}

enum ToasttyCLIError: Error, LocalizedError, Equatable {
    case usage(String)
    case runtime(String)

    var errorDescription: String? {
        switch self {
        case .usage(let message), .runtime(let message):
            return message
        }
    }
}

public enum ToasttyCLI {
    public static func run(arguments: [String], environment: [String: String]) -> Int32 {
        do {
            #if os(Linux)
            // `toastty browser …` (Linux only; linux/Sources/ToasttyCLIKit/BrowserCLICommand.swift).
            let (browserOptions, browserArguments) = try parseGlobalOptions(arguments: arguments, environment: environment)
            if browserArguments.first == "browser" {
                return try BrowserCLICommand.run(
                    arguments: Array(browserArguments.dropFirst()),
                    options: browserOptions,
                    callerSessionID: callerSessionID(from: environment),
                    environment: environment
                )
            }
            #endif
            let invocation = try parse(arguments: arguments, environment: environment)
            let callerSessionID = callerSessionID(from: environment)
            switch invocation.command {
            case .agentPrepareManagedLaunch(let request):
                return try runManagedAgentPrepareCommand(
                    options: invocation.options,
                    request: request,
                    callerSessionID: callerSessionID
                )

            case .agentManagedLaunchPreflightDecision(let token):
                return try runManagedAgentPreflightDecisionCommand(
                    options: invocation.options,
                    token: token,
                    callerSessionID: callerSessionID
                )

            case .sessionIngestAgentEvent(let sessionID, let panelID, let source, let respondToQuestions):
                return try runSessionIngestAgentEvent(
                    options: invocation.options,
                    source: source,
                    sessionID: sessionID,
                    panelID: panelID,
                    respondToQuestions: respondToQuestions
                )

            case .doctor(let doctorOptions):
                return try DiagnosticsDoctorCommand.run(
                    options: doctorOptions,
                    socketPath: invocation.options.socketPath,
                    socketPathSourceOverride: invocation.options.socketPathSourceOverride,
                    jsonOutput: invocation.options.jsonOutput,
                    environment: environment
                )

            case .diagnosticsCollect(let collectOptions):
                try DiagnosticsCollectCommand.run(
                    options: collectOptions,
                    socketPath: invocation.options.socketPath,
                    socketPathSourceOverride: invocation.options.socketPathSourceOverride,
                    environment: environment
                )
                return 0

            case .diagnosticsSubmit(let submitOptions):
                try DiagnosticsSubmitCommand.run(
                    options: submitOptions,
                    environment: environment
                )
                return 0

            case .setup(let setupCommand):
                return try SetupCommandRunner.run(
                    command: setupCommand,
                    jsonOutput: invocation.options.jsonOutput,
                    environment: environment
                )

            default:
                let client: ToasttySocketClient
                if case .appControlRun(.action, "task.release-complete", _) = invocation.command {
                    // Verification reads the remote and may need to fetch commits.
                    client = ToasttySocketClient(socketPath: invocation.options.socketPath, timeoutInterval: 120)
                } else {
                    client = ToasttySocketClient(socketPath: invocation.options.socketPath)
                }
                let response: AutomationResponseEnvelope
                if let request = invocation.command.makeRequestEnvelope(callerSessionID: callerSessionID) {
                    response = try client.send(request)
                } else {
                    response = try client.send(invocation.command.makeEventEnvelope())
                }
                if let taskWait = invocation.taskWait, response.ok {
                    return try runTaskWait(
                        client: client,
                        createResponse: response,
                        wait: taskWait,
                        options: invocation.options,
                        callerSessionID: callerSessionID
                    )
                }
                if let webhook = invocation.webhook, response.ok {
                    return try runWebhookOutput(
                        client: client,
                        response: response,
                        output: webhook,
                        options: invocation.options,
                        callerSessionID: callerSessionID
                    )
                }
                if let watchWait = invocation.watchWait, response.ok {
                    return try runWatchWait(
                        client: client,
                        watchResponse: response,
                        wait: watchWait,
                        options: invocation.options,
                        callerSessionID: callerSessionID
                    )
                }

                if invocation.options.jsonOutput {
                    try writeStdout(jsonString(for: response))
                } else if case .appControlList = invocation.command {
                    try writeStdout(renderCatalogListing(response: response))
                } else if invocation.command.isSessionScopeCommand {
                    try writeStdout(renderSessionScopeResult(response: response))
                } else if response.ok {
                    switch invocation.command {
                    case .appControlRun(let kind, _, _):
                        try writeStdout(renderAppControlRunResult(response: response, kind: kind, fallback: invocation.command.successMessage(using: response)))
                    default:
                        try writeStdout(invocation.command.successMessage(using: response))
                    }
                } else if let error = response.error {
                    throw ToasttyCLIError.runtime("\(error.code): \(error.message)")
                } else {
                    throw ToasttyCLIError.runtime("request failed")
                }

                return response.ok ? 0 : 1
            }
        } catch let error as ToasttyCLIError {
            fputs((error.localizedDescription + "\n").applyingNewline(), stderr)
            if case .usage = error {
                return 64
            }
            return 1
        } catch {
            fputs((error.localizedDescription + "\n").applyingNewline(), stderr)
            return 1
        }
    }

    static func parse(arguments: [String], environment: [String: String]) throws -> CLIInvocation {
        if arguments.contains("--help") || arguments.contains("-h") {
            throw ToasttyCLIError.usage(usage)
        }

        let (options, remainingArguments) = try parseGlobalOptions(arguments: arguments, environment: environment)
        guard let command = remainingArguments.first else {
            throw ToasttyCLIError.usage(usage)
        }

        switch command {
        case "action":
            return CLIInvocation(
                options: options,
                command: try parseAppControlCommand(
                    Array(remainingArguments.dropFirst()),
                    kind: .action
                )
            )

        case "query":
            return CLIInvocation(
                options: options,
                command: try parseAppControlCommand(
                    Array(remainingArguments.dropFirst()),
                    kind: .query
                )
            )

        case "agent":
            return CLIInvocation(
                options: options,
                command: try parseAgentCommand(Array(remainingArguments.dropFirst()), environment: environment)
            )

        case "diagnostics":
            return CLIInvocation(
                options: options,
                command: try parseDiagnosticsCommand(
                    Array(remainingArguments.dropFirst()),
                    environment: environment
                )
            )

        case "doctor":
            return CLIInvocation(
                options: options,
                command: try parseDoctorCommand(Array(remainingArguments.dropFirst()))
            )

        case "notify":
            return CLIInvocation(
                options: options,
                command: try parseNotifyCommand(Array(remainingArguments.dropFirst()))
            )

        case "setup":
            return CLIInvocation(
                options: options,
                command: try parseSetupCommand(Array(remainingArguments.dropFirst()))
            )

        case "session":
            return CLIInvocation(
                options: options,
                command: try parseSessionCommand(Array(remainingArguments.dropFirst()), environment: environment)
            )

        case "task":
            return try parseTaskCommand(Array(remainingArguments.dropFirst()), options: options, environment: environment)

        case "webhook":
            return try parseWebhookCommand(Array(remainingArguments.dropFirst()), options: options, environment: environment)

        case "coordinator":
            return try parseCoordinatorCommand(Array(remainingArguments.dropFirst()), options: options, environment: environment)

        default:
            throw ToasttyCLIError.usage("unknown command: \(command)\n\n\(usage)")
        }
    }

    /// The text of a `--text-file`, read relative to the caller's directory.
    private static func textFileContents(_ file: String, environment: [String: String]) throws -> String {
        let workingDirectory = environment["PWD"] ?? FileManager.default.currentDirectoryPath
        let expanded = (file as NSString).expandingTildeInPath
        let path = expanded.hasPrefix("/")
            ? expanded
            : URL(filePath: workingDirectory, directoryHint: .isDirectory).appending(path: expanded).standardizedFileURL.path(percentEncoded: false)
        guard let data = FileManager.default.contents(atPath: path), let contents = String(data: data, encoding: .utf8) else {
            throw ToasttyCLIError.runtime("could not read --text-file \(path) as UTF-8 text")
        }
        return contents
    }

    private static func parseCoordinatorCommand(
        _ arguments: [String],
        options: CLIOptions,
        environment: [String: String]
    ) throws -> CLIInvocation {
        guard let verb = arguments.first else {
            throw ToasttyCLIError.usage("coordinator requires a subcommand\n\n\(usage)")
        }
        let parsed = try parseCommandArguments(
            Array(arguments.dropFirst()),
            valueOptions: ["--window", "--text", "--text-file", "--from", "--in", "--at", "--task", "--workspace", "--message", "--since"],
            flagOptions: ["--no-select", "--clear", "--quiet", "--remove"]
        )
        func windowArgs() throws -> [String: AutomationJSONValue] {
            guard let window = parsed.singleValue("--window") else { return [:] }
            guard UUID(uuidString: window) != nil else {
                throw ToasttyCLIError.usage("--window must be a window ID\n\n\(usage)")
            }
            return ["windowID": .string(window)]
        }
        let hasWakeOption = parsed.singleValue("--in") != nil || parsed.singleValue("--at") != nil
            || parsed.hasFlag("--clear") || parsed.hasFlag("--quiet")
        guard verb == "wake" || hasWakeOption == false else {
            throw ToasttyCLIError.usage("--in, --at, --clear and --quiet belong to coordinator wake\n\n\(usage)")
        }
        let hasWatchOption = parsed.singleValue("--task") != nil || parsed.singleValue("--workspace") != nil
            || parsed.hasFlag("--remove")
        guard verb == "watch" || hasWatchOption == false else {
            throw ToasttyCLIError.usage("--task, --workspace and --remove belong to coordinator watch\n\n\(usage)")
        }
        guard verb == "send" || parsed.singleValue("--from") == nil else {
            throw ToasttyCLIError.usage("--from belongs to coordinator send\n\n\(usage)")
        }
        guard verb == "replies" || (parsed.singleValue("--message") == nil && parsed.singleValue("--since") == nil) else {
            throw ToasttyCLIError.usage("--message and --since belong to coordinator replies\n\n\(usage)")
        }
        switch verb {
        case "open":
            guard parsed.positionals.isEmpty else {
                throw ToasttyCLIError.usage("usage: toastty coordinator open [--window <id>] [--no-select]\n\n\(usage)")
            }
            var args = try windowArgs()
            if parsed.hasFlag("--no-select") { args["select"] = .bool(false) }
            return CLIInvocation(options: options, command: .appControlRun(kind: .action, id: "coordinator.open", args: args))

        case "restart":
            guard parsed.positionals.isEmpty else {
                throw ToasttyCLIError.usage("usage: toastty coordinator restart [--window <id>]\n\n\(usage)")
            }
            return CLIInvocation(options: options, command: .appControlRun(kind: .action, id: "coordinator.restart", args: try windowArgs()))

        case "status":
            guard parsed.positionals.isEmpty else {
                throw ToasttyCLIError.usage("usage: toastty coordinator status\n\n\(usage)")
            }
            return CLIInvocation(options: options, command: .appControlRun(kind: .query, id: "coordinator.get", args: [:]))

        case "send":
            guard parsed.positionals.count <= 1 else {
                throw ToasttyCLIError.usage("coordinator send takes the message as one argument; quote it\n\n\(usage)")
            }
            let sources = [parsed.positionals.first, parsed.singleValue("--text"), parsed.singleValue("--text-file")].compactMap { $0 }
            guard sources.count == 1 else {
                throw ToasttyCLIError.usage("coordinator send takes the message as an argument, --text or --text-file\n\n\(usage)")
            }
            var text = sources[0]
            if let file = parsed.singleValue("--text-file") {
                text = try textFileContents(file, environment: environment)
            }
            var args: [String: AutomationJSONValue] = ["text": .string(text)]
            if let from = parsed.singleValue("--from") {
                args["from"] = .string(from)
            }
            return CLIInvocation(options: options, command: .appControlRun(kind: .action, id: "coordinator.send", args: args))

        case "reply":
            let replyUsage = "usage: toastty coordinator reply <message-id> (<text> | --text-file <path>)"
            guard (1...2).contains(parsed.positionals.count), let messageID = parsed.positionals.first else {
                throw ToasttyCLIError.usage("\(replyUsage)\n\n\(usage)")
            }
            guard UUID(uuidString: messageID) != nil else {
                throw ToasttyCLIError.usage("coordinator reply takes the message ID from the message's first line\n\n\(usage)")
            }
            let sources = [parsed.positionals.dropFirst().first, parsed.singleValue("--text"), parsed.singleValue("--text-file")].compactMap { $0 }
            guard sources.count == 1 else {
                throw ToasttyCLIError.usage("coordinator reply takes the reply as an argument, --text or --text-file\n\n\(usage)")
            }
            var text = sources[0]
            if let file = parsed.singleValue("--text-file") {
                text = try textFileContents(file, environment: environment)
            }
            return CLIInvocation(options: options, command: .appControlRun(
                kind: .action, id: "coordinator.reply", args: ["messageID": .string(messageID), "text": .string(text)]
            ))

        case "replies":
            guard parsed.positionals.isEmpty else {
                throw ToasttyCLIError.usage("usage: toastty coordinator replies [--message <message-id>] [--since <cursor>]\n\n\(usage)")
            }
            var args: [String: AutomationJSONValue] = [:]
            if let message = parsed.singleValue("--message") {
                guard UUID(uuidString: message) != nil else {
                    throw ToasttyCLIError.usage("--message must be a message ID\n\n\(usage)")
                }
                args["messageID"] = .string(message)
            }
            if let since = parsed.singleValue("--since") { args["since"] = .string(since) }
            return CLIInvocation(options: options, command: .appControlRun(kind: .query, id: "coordinator.replies", args: args))

        case "wake":
            let wakeUsage = "usage: toastty coordinator wake (--in <duration> | --at <ISO time> | --clear) [--quiet]"
            let chosen = [parsed.singleValue("--in") != nil, parsed.singleValue("--at") != nil, parsed.hasFlag("--clear")].filter { $0 }.count
            guard parsed.positionals.isEmpty, chosen == 1 else {
                throw ToasttyCLIError.usage("\(wakeUsage)\n\n\(usage)")
            }
            var args: [String: AutomationJSONValue] = [:]
            if let duration = parsed.singleValue("--in") {
                guard let seconds = durationSeconds(duration) else {
                    throw ToasttyCLIError.usage("--in takes a duration such as 90s, 20m, 2h or 1h30m\n\n\(usage)")
                }
                args["inSeconds"] = .int(seconds)
            } else if let time = parsed.singleValue("--at") {
                args["at"] = .string(time)
            } else {
                args["clear"] = .bool(true)
            }
            if parsed.hasFlag("--quiet") { args["quiet"] = .bool(true) }
            return CLIInvocation(options: options, command: .appControlRun(kind: .action, id: "coordinator.wake", args: args))

        case "watch":
            let watchUsage = "usage: toastty coordinator watch (--task <task-id> | --workspace <id>) [--remove]"
            let task = parsed.singleValue("--task")
            let workspace = parsed.singleValue("--workspace")
            guard parsed.positionals.isEmpty, (task == nil) != (workspace == nil) else {
                throw ToasttyCLIError.usage("\(watchUsage)\n\n\(usage)")
            }
            var args: [String: AutomationJSONValue] = [:]
            if let task {
                guard UUID(uuidString: task) != nil else {
                    throw ToasttyCLIError.usage("--task must be a task ID\n\n\(usage)")
                }
                args["taskID"] = .string(task)
            } else if let workspace {
                guard UUID(uuidString: workspace) != nil else {
                    throw ToasttyCLIError.usage("--workspace must be a workspace ID\n\n\(usage)")
                }
                args["workspaceID"] = .string(workspace)
            }
            if parsed.hasFlag("--remove") { args["remove"] = .bool(true) }
            return CLIInvocation(options: options, command: .appControlRun(kind: .action, id: "coordinator.watch", args: args))

        default:
            throw ToasttyCLIError.usage("unknown coordinator subcommand: \(verb)\n\n\(usage)")
        }
    }

    /// The seconds in a duration written as whole numbers with units:
    /// `90s`, `20m`, `2h`, `1d`, or several in a row such as `1h30m`.
    static func durationSeconds(_ text: String) -> Int? {
        let units: [Character: Int] = ["s": 1, "m": 60, "h": 3600, "d": 86400]
        var total = 0
        var digits = ""
        var sawUnit = false
        for character in text.lowercased() {
            if character.isASCII, character.isNumber {
                digits.append(character)
            } else if let unit = units[character], let amount = Int(digits) {
                let (product, overflowed) = amount.multipliedReportingOverflow(by: unit)
                let (sum, sumOverflowed) = total.addingReportingOverflow(product)
                guard overflowed == false, sumOverflowed == false else { return nil }
                total = sum
                digits = ""
                sawUnit = true
            } else {
                return nil
            }
        }
        return sawUnit && digits.isEmpty ? total : nil
    }

    static let usage = """
    Usage:
      toastty [--json] [--socket-path <path>] action list
      toastty [--json] [--socket-path <path>] action run <id> [--window <id>] [--workspace <id>] [--tab <id>] [--panel <id>] [key=value ...]
      toastty [--json] [--socket-path <path>] agent prepare-managed-launch --agent <id> --panel <id> --arg <value> [--arg <value> ...] [--cwd <path>] [--preflight-policy skip|interactive] [--resolved-codex-executable <path>] [--codex-home <path>] [--codex-process-path <path>]
      toastty [--json] [--socket-path <path>] agent managed-launch-preflight-decision --token <id>
      toastty [--json] [--socket-path <path>] doctor
      toastty [--socket-path <path>] diagnostics collect [--shell-probe <file>] [--note <text>] [--out <file>]
      toastty diagnostics submit --file <file> [--contact <text>] [--endpoint <url>] [--yes] [--dry-run] [--allow-secret-scan-warning]
      toastty [--json] [--socket-path <path>] notify <title> <body> [--workspace <id>] [--panel <id>]
      toastty [--json] [--socket-path <path>] query list
      toastty [--json] [--socket-path <path>] query run <id> [--window <id>] [--workspace <id>] [--tab <id>] [--panel <id>] [key=value ...]
      toastty [--json] [--socket-path <path>] task create [<text>] [--file <path> ...] [--workspace <id> | --root <dir> | --new-project <dir>] [--external-ref <id> [--external-url <url>]] [--agent <id>] [--model <id>] [--effort <level>] [--prompt <text> | --prompt-file <path>] [--title <text>] [--slug <slug>] [--request-id <id>] [--start-work [--base <ref>] [--branch-prefix <prefix>]] [--fork] [--wait [--timeout <seconds>]]
      toastty [--json] [--socket-path <path>] task start-work [--base <ref>] [--branch-prefix <prefix>] [--title <text>] [--slug <slug>]
      toastty [--json] [--socket-path <path>] task get [<task-id>]
      toastty [--json] [--socket-path <path>] task retry|delete <task-id>
      toastty [--json] [--socket-path <path>] task recover-fable <task-id> --session <session-id>
      toastty [--json] [--socket-path <path>] task restart-agent <task-id> [--conversation <provider-conversation-id>]
      toastty [--json] [--socket-path <path>] task set-workspace <task-id> (--workspace <id> | --recent <id> | --root <dir>)
      toastty [--json] [--socket-path <path>] task set-release [<task-id>] (--after-merge | --clear)
      toastty [--json] [--socket-path <path>] task list [--changed-since <cursor>] [--include-reply] [--parent <task-id>]
      toastty [--json] [--socket-path <path>] task merge [<task-id>] [--head <commit>]
      toastty [--json] [--socket-path <path>] task request-merge <task-id>
      toastty [--json] [--socket-path <path>] task cancel-merge [<task-id>]
      toastty [--json] [--socket-path <path>] task clean-up <task-id>
      toastty [--json] [--socket-path <path>] task ready-for-review [<task-id>]
      toastty [--json] [--socket-path <path>] task needs-reply [<task-id>] [--question <text>] [--approval]
      toastty [--json] [--socket-path <path>] task needs-reply --fleet-version <version> --fleet-targets <id,id>
      toastty [--json] [--socket-path <path>] task needs-reply --clear
      toastty [--json] [--socket-path <path>] task answer <task-id> <question-id> <approve|decline> --webhook <id> < signature.txt
      toastty [--json] [--socket-path <path>] task waiting [<task-id>] (--on <text> [--wake <ISO time>] | --clear)
      toastty [--json] [--socket-path <path>] task production-down [<task-id>] (--service <name> | --clear)
      toastty [--json] [--socket-path <path>] task mark-done <task-id>
      toastty [--json] [--socket-path <path>] task archive <task-id> [--close-pr] [--delete-unpushed] [--discard-changes] [--dry-run]
      toastty [--json] [--socket-path <path>] task release [--workspace <id>] [--agent <id>] [--model <id>] [--effort <level>]
      toastty [--json] [--socket-path <path>] task release-complete --text-file <report.json>
      toastty [--json] [--socket-path <path>] task workspace-choices [<task-id>] [--name <project>]
      toastty [--json] [--socket-path <path>] task send <task-id> (<text> | --text-file <path>) [--queue] [--from <name>]
      toastty [--json] [--socket-path <path>] task watch <task-id> --until <condition> [--notify <task-id> | --wait [--timeout <seconds>]]
      toastty [--json] [--socket-path <path>] task unwatch <watch-id>
      toastty [--json] [--socket-path <path>] task watches [--task <task-id>] [--notify <task-id>]
      toastty [--json] [--socket-path <path>] task adopt [--workspace <id>]
      toastty [--json] [--socket-path <path>] coordinator open [--window <id>] [--no-select]
      toastty [--json] [--socket-path <path>] coordinator restart [--window <id>]
      toastty [--json] [--socket-path <path>] coordinator status
      toastty [--json] [--socket-path <path>] coordinator send (<text> | --text-file <path>) [--from <name>]
      toastty [--json] [--socket-path <path>] coordinator reply <message-id> (<text> | --text-file <path>)
      toastty [--json] [--socket-path <path>] coordinator replies [--message <message-id>] [--since <cursor>]
      toastty [--json] [--socket-path <path>] coordinator wake (--in <duration> | --at <ISO time> | --clear) [--quiet]
      toastty [--json] [--socket-path <path>] coordinator watch (--task <task-id> | --workspace <id>) [--remove]
      toastty [--json] [--socket-path <path>] webhook add <name> <url> [--events <e,...>] [--root <dir> ...] [--external-ref-prefix <p>] [--auth bearer|header:<Name>|hmac|none] [--secret-stdin | --secret-hint <text>] [--wait [--timeout <seconds>]]
      toastty [--json] [--socket-path <path>] webhook set <name> [--url <url>] [--events <e,...>] [--root <dir> ...] [--external-ref-prefix <p>] [--auth <mode>] [--secret-stdin] [--secret-hint <text>]
      toastty [--json] [--socket-path <path>] webhook rotate-secret <name> --secret-stdin
      toastty [--json] [--socket-path <path>] webhook list [<name>]
      toastty [--json] [--socket-path <path>] webhook test|remove <name>
      toastty [--json] setup guide [--topic onboarding|workflows] [--format text|md]
      toastty [--json] setup skills list
      toastty [--json] setup install-shell-integration [--shell zsh|bash|fish] [--dry-run | --apply]
      toastty [--json] setup install-hooks --agent <id> [--dry-run | --apply]
      toastty [--json] [--socket-path <path>] session start --agent <id> --panel <id> [--session <id>] [--cwd <path>] [--repo-root <path>]
      toastty [--json] [--socket-path <path>] session status --session <id> [--panel <id>] --kind idle|working|needs_approval|ready|error --summary <text> [--detail <text>]
      toastty [--json] [--socket-path <path>] session background-activity start|finish --session <id> --activity <id> --kind child_agent|subagent [--panel <id>] [--display-name <text>] [--command <text>] [--pid <pid>]
      toastty [--json] [--socket-path <path>] session update-files --session <id> [--panel <id>] --file <path> [--file <path> ...] [--cwd <path>] [--repo-root <path>]
      toastty [--json] [--socket-path <path>] session scope show [--session <id>]
      toastty [--json] [--socket-path <path>] session scope set-current [--session <id>]
      toastty [--json] [--socket-path <path>] session scope set [--session <id>] --workspace <id> [--workspace <id> ...]
      toastty [--json] [--socket-path <path>] session scope add [--session <id>] --workspace <id> [--workspace <id> ...]
      toastty [--json] [--socket-path <path>] session scope clear [--session <id>]
      toastty [--json] [--socket-path <path>] session ingest-agent-event --source claude-hooks|codex-hooks|codex-notify|cursor-hooks|grok-hooks|antigravity-hooks|antigravity-title|opencode-plugin|mimocode-plugin|pi-extension [--session <id>] [--panel <id>] [--respond-to-questions]
      toastty [--json] [--socket-path <path>] session stop --session <id> [--panel <id>] [--reason <text>]
    """

    private static func parseGlobalOptions(
        arguments: [String],
        environment: [String: String]
    ) throws -> (CLIOptions, [String]) {
        var jsonOutput = false
        var socketPath = AutomationConfig.resolveSocketPath(environment: environment)
        var socketPathSourceOverride: DiagnosticsSocketPathSource?
        var remaining: [String] = []

        var index = 0
        while index < arguments.count {
            switch arguments[index] {
            case "--json":
                jsonOutput = true
                index += 1

            case "--socket-path":
                guard index + 1 < arguments.count else {
                    throw ToasttyCLIError.usage("missing value for --socket-path\n\n\(usage)")
                }
                socketPath = arguments[index + 1]
                socketPathSourceOverride = .cliOption
                index += 2

            default:
                remaining.append(arguments[index])
                index += 1
            }
        }

        return (
            CLIOptions(
                jsonOutput: jsonOutput,
                socketPath: socketPath,
                socketPathSourceOverride: socketPathSourceOverride
            ),
            remaining
        )
    }

    private static func parseNotifyCommand(_ arguments: [String]) throws -> CLICommand {
        let parsed = try parseCommandArguments(
            arguments,
            valueOptions: ["--workspace", "--panel"]
        )

        guard parsed.positionals.count == 2 else {
            throw ToasttyCLIError.usage("notify requires <title> and <body>\n\n\(usage)")
        }

        let workspaceID = try parseOptionalUUID(flag: "--workspace", value: parsed.singleValue("--workspace"))
        let panelID = try parseOptionalUUID(flag: "--panel", value: parsed.singleValue("--panel"))
        return .notify(
            title: parsed.positionals[0],
            body: parsed.positionals[1],
            workspaceID: workspaceID,
            panelID: panelID
        )
    }

    private static func parseSetupCommand(_ arguments: [String]) throws -> CLICommand {
        guard let subcommand = arguments.first else {
            throw ToasttyCLIError.usage("setup requires a subcommand\n\n\(usage)")
        }

        let remainingArguments = Array(arguments.dropFirst())
        switch subcommand {
        case "guide":
            let parsed = try parseCommandArguments(
                remainingArguments,
                valueOptions: ["--format", "--topic"]
            )
            guard parsed.positionals.isEmpty else {
                throw ToasttyCLIError.usage("setup guide does not accept positional arguments\n\n\(usage)")
            }
            let formatValue = parsed.singleValue("--format") ?? SetupGuideFormat.text.rawValue
            guard let format = SetupGuideFormat(rawValue: formatValue) else {
                throw ToasttyCLIError.usage("--format must be one of: text, md")
            }
            let topicValue = parsed.singleValue("--topic") ?? SetupGuideTopic.onboarding.rawValue
            guard let topic = SetupGuideTopic(rawValue: topicValue) else {
                throw ToasttyCLIError.usage("--topic must be one of: onboarding, workflows")
            }
            return .setup(.guide(topic: topic, format: format))

        case "skills":
            guard let skillsSubcommand = remainingArguments.first else {
                throw ToasttyCLIError.usage("setup skills requires a subcommand\n\n\(usage)")
            }
            let skillsRemaining = Array(remainingArguments.dropFirst())
            switch skillsSubcommand {
            case "list":
                let parsed = try parseCommandArguments(skillsRemaining, valueOptions: [])
                guard parsed.positionals.isEmpty else {
                    throw ToasttyCLIError.usage("setup skills list does not accept positional arguments\n\n\(usage)")
                }
                return .setup(.skillsList)
            default:
                throw ToasttyCLIError.usage("unknown setup skills subcommand: \(skillsSubcommand)\n\n\(usage)")
            }

        case "install-shell-integration":
            let parsed = try parseCommandArguments(
                remainingArguments,
                valueOptions: ["--shell"],
                flagOptions: ["--dry-run", "--apply"]
            )
            guard parsed.positionals.isEmpty else {
                throw ToasttyCLIError.usage("setup install-shell-integration does not accept positional arguments\n\n\(usage)")
            }
            let shell = try parsed.singleValue("--shell").map(parseSetupShell)
            return .setup(
                .installShellIntegration(
                    shell: shell,
                    apply: try parseSetupApplyFlag(parsed, subcommand: "install-shell-integration")
                )
            )

        case "install-hooks":
            let parsed = try parseCommandArguments(
                remainingArguments,
                valueOptions: ["--agent"],
                flagOptions: ["--dry-run", "--apply"]
            )
            guard parsed.positionals.isEmpty else {
                throw ToasttyCLIError.usage("setup install-hooks does not accept positional arguments\n\n\(usage)")
            }
            let agentValue = try requireValue("--agent", in: parsed)
            guard let agent = AgentKind(rawValue: agentValue) else {
                throw ToasttyCLIError.usage("--agent must be a lowercase agent ID")
            }
            return .setup(
                .installHooks(
                    agent: agent,
                    apply: try parseSetupApplyFlag(parsed, subcommand: "install-hooks")
                )
            )

        default:
            throw ToasttyCLIError.usage("unknown setup subcommand: \(subcommand)\n\n\(usage)")
        }
    }

    // --dry-run is the default behavior made explicit, so agent-composed commands
    // carry visible read-only intent; it therefore conflicts with --apply.
    private static func parseSetupApplyFlag(
        _ parsed: ParsedCommandArguments,
        subcommand: String
    ) throws -> Bool {
        if parsed.hasFlag("--dry-run"), parsed.hasFlag("--apply") {
            throw ToasttyCLIError.usage(
                "setup \(subcommand) accepts either --dry-run or --apply, not both\n\n\(usage)"
            )
        }
        return parsed.hasFlag("--apply")
    }

    private static func parseSetupShell(_ value: String) throws -> ProfileShellIntegrationShell {
        switch value {
        case "zsh":
            return .zsh
        case "bash":
            return .bash
        case "fish":
            return .fish
        default:
            throw ToasttyCLIError.usage("--shell must be one of: zsh, bash, fish")
        }
    }

    private static func parseDoctorCommand(_ arguments: [String]) throws -> CLICommand {
        let parsed = try parseCommandArguments(arguments, valueOptions: [])
        guard parsed.positionals.isEmpty else {
            throw ToasttyCLIError.usage("doctor does not accept positional arguments\n\n\(usage)")
        }
        return .doctor(DiagnosticsDoctorOptions())
    }

    private static func parseDiagnosticsCommand(
        _ arguments: [String],
        environment: [String: String]
    ) throws -> CLICommand {
        guard let subcommand = arguments.first else {
            throw ToasttyCLIError.usage("diagnostics requires a subcommand\n\n\(usage)")
        }

        let remainingArguments = Array(arguments.dropFirst())
        switch subcommand {
        case "collect":
            let parsed = try parseCommandArguments(
                remainingArguments,
                valueOptions: ["--shell-probe", "--note", "--out"]
            )
            guard parsed.positionals.isEmpty else {
                throw ToasttyCLIError.usage("diagnostics collect does not accept positional arguments\n\n\(usage)")
            }

            return .diagnosticsCollect(
                DiagnosticsCollectOptions(
                    shellProbePath: parsed.singleValue("--shell-probe"),
                    note: parsed.singleValue("--note"),
                    outputPath: parsed.singleValue("--out") ?? defaultDiagnosticsOutputPath(environment: environment)
                )
            )

        case "submit":
            let parsed = try parseCommandArguments(
                remainingArguments,
                valueOptions: ["--file", "--contact", "--endpoint"],
                flagOptions: ["--yes", "--dry-run", "--allow-secret-scan-warning"]
            )
            guard parsed.positionals.isEmpty else {
                throw ToasttyCLIError.usage("diagnostics submit does not accept positional arguments\n\n\(usage)")
            }

            return .diagnosticsSubmit(
                DiagnosticsSubmitOptions(
                    filePath: try requireValue("--file", in: parsed),
                    endpoint: parsed.singleValue("--endpoint"),
                    contact: parsed.singleValue("--contact"),
                    yes: parsed.hasFlag("--yes"),
                    dryRun: parsed.hasFlag("--dry-run"),
                    allowSecretScanWarning: parsed.hasFlag("--allow-secret-scan-warning")
                )
            )

        default:
            throw ToasttyCLIError.usage("unknown diagnostics subcommand: \(subcommand)\n\n\(usage)")
        }
    }

    private static func parseAppControlCommand(
        _ arguments: [String],
        kind: AppControlCommandKind
    ) throws -> CLICommand {
        guard let subcommand = arguments.first else {
            throw ToasttyCLIError.usage("\(kind.rawValue) requires a subcommand\n\n\(usage)")
        }

        let remainingArguments = Array(arguments.dropFirst())
        switch subcommand {
        case "list":
            let parsed = try parseCommandArguments(remainingArguments, valueOptions: [])
            guard parsed.positionals.isEmpty else {
                throw ToasttyCLIError.usage("\(kind.rawValue) list does not accept positional arguments\n\n\(usage)")
            }
            return .appControlList(kind: kind)

        case "run":
            let parsed = try parseCommandArguments(
                remainingArguments,
                valueOptions: ["--window", "--workspace", "--tab", "--panel", "--stdin"]
            )
            guard let id = parsed.positionals.first, id.isEmpty == false else {
                throw ToasttyCLIError.usage("\(kind.rawValue) run requires <id>\n\n\(usage)")
            }
            guard parsed.values("--tab").count <= 1 else {
                throw ToasttyCLIError.usage("tabID must be supplied only once\n\n\(usage)")
            }

            var args: [String: AutomationJSONValue] = [:]
            if let windowID = parsed.singleValue("--window") {
                guard UUID(uuidString: windowID) != nil else {
                    throw ToasttyCLIError.usage("--window must be a UUID\n\n\(usage)")
                }
                args["windowID"] = .string(windowID)
            }
            if let workspaceID = parsed.singleValue("--workspace") {
                guard UUID(uuidString: workspaceID) != nil else {
                    throw ToasttyCLIError.usage("--workspace must be a UUID\n\n\(usage)")
                }
                args["workspaceID"] = .string(workspaceID)
            }
            if let tabID = parsed.singleValue("--tab") {
                guard UUID(uuidString: tabID) != nil else {
                    throw ToasttyCLIError.usage("--tab must be a UUID\n\n\(usage)")
                }
                args["tabID"] = .string(tabID)
            }
            if let panelID = parsed.singleValue("--panel") {
                guard UUID(uuidString: panelID) != nil else {
                    throw ToasttyCLIError.usage("--panel must be a UUID\n\n\(usage)")
                }
                args["panelID"] = .string(panelID)
            }

            for argument in parsed.positionals.dropFirst() {
                let assignment = try parseKeyValueAssignment(argument)
                if assignment.key == "tabID", args["tabID"] != nil {
                    throw ToasttyCLIError.usage("tabID must be supplied only once\n\n\(usage)")
                }
                recordAppControlValue(.string(assignment.value), for: assignment.key, in: &args)
            }
            if let stdinKey = parsed.singleValue("--stdin") {
                let stdinData = FileHandle.standardInput.readDataToEndOfFile()
                guard let stdinValue = String(data: stdinData, encoding: .utf8) else {
                    throw ToasttyCLIError.usage("stdin must be valid UTF-8\n\n\(usage)")
                }
                recordAppControlValue(.string(stdinValue), for: stdinKey, in: &args)
            }

            return .appControlRun(kind: kind, id: id, args: args)

        default:
            throw ToasttyCLIError.usage("unknown \(kind.rawValue) subcommand: \(subcommand)\n\n\(usage)")
        }
    }

    private static func parseAgentCommand(
        _ arguments: [String],
        environment: [String: String]
    ) throws -> CLICommand {
        guard let subcommand = arguments.first else {
            throw ToasttyCLIError.usage("agent requires a subcommand\n\n\(usage)")
        }

        let remainingArguments = Array(arguments.dropFirst())
        switch subcommand {
        case "prepare-managed-launch":
            let parsed = try parseCommandArguments(
                remainingArguments,
                valueOptions: [
                    "--agent", "--panel", "--cwd", "--arg", "--preflight-policy",
                    "--resolved-codex-executable", "--codex-home", "--codex-process-path",
                ]
            )

            guard parsed.positionals.isEmpty else {
                throw ToasttyCLIError.usage("agent prepare-managed-launch does not accept positional arguments\n\n\(usage)")
            }

            let agentValue = try requireResolvedValue(
                flag: "--agent",
                environmentKey: ToasttyLaunchContextEnvironment.agentKey,
                in: parsed,
                environment: environment
            )
            guard let agent = AgentKind(rawValue: agentValue.value) else {
                throw ToasttyCLIError.usage("\(agentValue.source) must be a lowercase agent ID")
            }

            let argv = parsed.values("--arg")
            guard argv.isEmpty == false else {
                throw ToasttyCLIError.usage("agent prepare-managed-launch requires at least one --arg\n\n\(usage)")
            }
            guard argv.allSatisfy({ $0.isEmpty == false }) else {
                throw ToasttyCLIError.usage("agent prepare-managed-launch does not allow empty --arg values\n\n\(usage)")
            }
            let preflightPolicy = try parsed.singleValue("--preflight-policy").map { value in
                guard let policy = ManagedAgentLaunchPreflightPolicy(rawValue: value) else {
                    throw ToasttyCLIError.usage("--preflight-policy must be one of: skip, interactive")
                }
                return policy
            } ?? .skip

            return .agentPrepareManagedLaunch(
                ManagedAgentLaunchRequest(
                    agent: agent,
                    panelID: try parseRequiredUUID(
                        flag: "--panel",
                        environmentKey: ToasttyLaunchContextEnvironment.panelIDKey,
                        in: parsed,
                        environment: environment
                    ),
                    argv: argv,
                    cwd: parsed.singleValue("--cwd"),
                    environment: managedLaunchPlanningEnvironment(for: agent, from: environment),
                    preflightPolicy: preflightPolicy,
                    codexCapabilityHint: parsed.singleValue("--resolved-codex-executable").map {
                        ManagedCodexCapabilityHint(
                            resolvedExecutablePath: $0,
                            codexHomePath: parsed.singleValue("--codex-home"),
                            processPath: parsed.singleValue("--codex-process-path")
                        )
                    }
                )
            )

        case "managed-launch-preflight-decision":
            let parsed = try parseCommandArguments(
                remainingArguments,
                valueOptions: ["--token"]
            )
            guard parsed.positionals.isEmpty else {
                throw ToasttyCLIError.usage("agent managed-launch-preflight-decision does not accept positional arguments\n\n\(usage)")
            }
            let token = try requireValue("--token", in: parsed)
            return .agentManagedLaunchPreflightDecision(token: token)

        default:
            throw ToasttyCLIError.usage("unknown agent subcommand: \(subcommand)\n\n\(usage)")
        }
    }

    private static func parseSessionCommand(
        _ arguments: [String],
        environment: [String: String]
    ) throws -> CLICommand {
        guard let subcommand = arguments.first else {
            throw ToasttyCLIError.usage("session requires a subcommand\n\n\(usage)")
        }

        let remainingArguments = Array(arguments.dropFirst())
        switch subcommand {
        case "start":
            let parsed = try parseCommandArguments(
                remainingArguments,
                valueOptions: ["--agent", "--panel", "--session", "--cwd", "--repo-root"]
            )

            guard parsed.positionals.isEmpty else {
                throw ToasttyCLIError.usage("session start does not accept positional arguments\n\n\(usage)")
            }

            let agentValue = try requireResolvedValue(
                flag: "--agent",
                environmentKey: ToasttyLaunchContextEnvironment.agentKey,
                in: parsed,
                environment: environment
            )
            guard let agent = AgentKind(rawValue: agentValue.value) else {
                throw ToasttyCLIError.usage("\(agentValue.source) must be a lowercase agent ID")
            }
            let panelID = try parseRequiredUUID(
                flag: "--panel",
                environmentKey: ToasttyLaunchContextEnvironment.panelIDKey,
                in: parsed,
                environment: environment
            )
            let sessionID = resolvedValue(
                for: "--session",
                environmentKey: ToasttyLaunchContextEnvironment.sessionIDKey,
                in: parsed,
                environment: environment
            )?.value ?? UUID().uuidString

            return .sessionStart(
                sessionID: sessionID,
                agent: agent,
                panelID: panelID,
                cwd: resolvedValue(
                    for: "--cwd",
                    environmentKey: ToasttyLaunchContextEnvironment.cwdKey,
                    in: parsed,
                    environment: environment
                )?.nonEmptyValue,
                repoRoot: resolvedValue(
                    for: "--repo-root",
                    environmentKey: ToasttyLaunchContextEnvironment.repoRootKey,
                    in: parsed,
                    environment: environment
                )?.nonEmptyValue
            )

        case "status":
            let parsed = try parseCommandArguments(
                remainingArguments,
                valueOptions: ["--session", "--panel", "--kind", "--summary", "--detail"]
            )

            guard parsed.positionals.isEmpty else {
                throw ToasttyCLIError.usage("session status does not accept positional arguments\n\n\(usage)")
            }

            let kindValue = try requireValue("--kind", in: parsed)
            guard let kind = SessionStatusKind(rawValue: kindValue) else {
                throw ToasttyCLIError.usage("kind must be one of: idle, working, needs_approval, ready, error")
            }

            return .sessionStatus(
                sessionID: try requireValue(
                    "--session",
                    environmentKey: ToasttyLaunchContextEnvironment.sessionIDKey,
                    in: parsed,
                    environment: environment
                ),
                panelID: try parseOptionalUUID(
                    flag: "--panel",
                    environmentKey: ToasttyLaunchContextEnvironment.panelIDKey,
                    in: parsed,
                    environment: environment
                ),
                kind: kind,
                summary: try requireValue("--summary", in: parsed),
                detail: parsed.singleValue("--detail")
            )

        case "update-files":
            let parsed = try parseCommandArguments(
                remainingArguments,
                valueOptions: ["--session", "--panel", "--file", "--cwd", "--repo-root"]
            )

            guard parsed.positionals.isEmpty else {
                throw ToasttyCLIError.usage("session update-files does not accept positional arguments\n\n\(usage)")
            }

            let files = parsed.values("--file")
            guard files.isEmpty == false else {
                throw ToasttyCLIError.usage("session update-files requires at least one --file\n\n\(usage)")
            }
            guard files.allSatisfy({ $0.isEmpty == false }) else {
                throw ToasttyCLIError.usage("session update-files does not allow empty --file values\n\n\(usage)")
            }

            return .sessionUpdateFiles(
                sessionID: try requireValue(
                    "--session",
                    environmentKey: ToasttyLaunchContextEnvironment.sessionIDKey,
                    in: parsed,
                    environment: environment
                ),
                panelID: try parseOptionalUUID(
                    flag: "--panel",
                    environmentKey: ToasttyLaunchContextEnvironment.panelIDKey,
                    in: parsed,
                    environment: environment
                ),
                files: files,
                cwd: resolvedValue(
                    for: "--cwd",
                    environmentKey: ToasttyLaunchContextEnvironment.cwdKey,
                    in: parsed,
                    environment: environment
                )?.nonEmptyValue,
                repoRoot: resolvedValue(
                    for: "--repo-root",
                    environmentKey: ToasttyLaunchContextEnvironment.repoRootKey,
                    in: parsed,
                    environment: environment
                )?.nonEmptyValue
            )

        case "background-activity":
            return try parseSessionBackgroundActivityCommand(remainingArguments, environment: environment)

        case "scope":
            return try parseSessionScopeCommand(remainingArguments, environment: environment)

        case "ingest-agent-event":
            let parsed = try parseCommandArguments(
                remainingArguments,
                valueOptions: ["--source", "--session", "--panel"],
                flagOptions: ["--respond-to-questions"]
            )

            guard parsed.positionals.isEmpty else {
                throw ToasttyCLIError.usage("session ingest-agent-event does not accept positional arguments\n\n\(usage)")
            }

            let sourceValue = try requireValue("--source", in: parsed)
            guard let source = AgentEventSource(rawValue: sourceValue) else {
                throw ToasttyCLIError.usage("source must be one of: claude-hooks, codex-hooks, codex-notify, cursor-hooks, grok-hooks, antigravity-hooks, antigravity-title, opencode-plugin, mimocode-plugin, pi-extension")
            }

            return .sessionIngestAgentEvent(
                sessionID: try requireValue(
                    "--session",
                    environmentKey: ToasttyLaunchContextEnvironment.sessionIDKey,
                    in: parsed,
                    environment: environment
                ),
                panelID: try parseOptionalUUID(
                    flag: "--panel",
                    environmentKey: ToasttyLaunchContextEnvironment.panelIDKey,
                    in: parsed,
                    environment: environment
                ),
                source: source,
                respondToQuestions: parsed.hasFlag("--respond-to-questions")
            )

        case "stop":
            let parsed = try parseCommandArguments(
                remainingArguments,
                valueOptions: ["--session", "--panel", "--reason"]
            )

            guard parsed.positionals.isEmpty else {
                throw ToasttyCLIError.usage("session stop does not accept positional arguments\n\n\(usage)")
            }

            return .sessionStop(
                sessionID: try requireValue(
                    "--session",
                    environmentKey: ToasttyLaunchContextEnvironment.sessionIDKey,
                    in: parsed,
                    environment: environment
                ),
                panelID: try parseOptionalUUID(
                    flag: "--panel",
                    environmentKey: ToasttyLaunchContextEnvironment.panelIDKey,
                    in: parsed,
                    environment: environment
                ),
                reason: parsed.singleValue("--reason")
            )

        default:
            throw ToasttyCLIError.usage("unknown session subcommand: \(subcommand)\n\n\(usage)")
        }
    }

    private static func parseSessionScopeCommand(
        _ arguments: [String],
        environment: [String: String]
    ) throws -> CLICommand {
        guard let subcommand = arguments.first else {
            throw ToasttyCLIError.usage("session scope requires a subcommand\n\n\(usage)")
        }

        let remainingArguments = Array(arguments.dropFirst())
        switch subcommand {
        case "show":
            let parsed = try parseCommandArguments(
                remainingArguments,
                valueOptions: ["--session"]
            )
            guard parsed.positionals.isEmpty else {
                throw ToasttyCLIError.usage("session scope show does not accept positional arguments\n\n\(usage)")
            }
            return .sessionScopeShow(
                sessionID: try scopeCommandSessionID(in: parsed, environment: environment)
            )

        case "set":
            let parsed = try parseCommandArguments(
                remainingArguments,
                valueOptions: ["--session", "--workspace"]
            )
            guard parsed.positionals.isEmpty else {
                throw ToasttyCLIError.usage("session scope set does not accept positional arguments\n\n\(usage)")
            }
            return .sessionScopeSet(
                sessionID: try scopeCommandSessionID(in: parsed, environment: environment),
                workspaceIDs: try scopeCommandWorkspaceIDs(in: parsed)
            )

        case "set-current":
            let parsed = try parseCommandArguments(
                remainingArguments,
                valueOptions: ["--session"]
            )
            guard parsed.positionals.isEmpty else {
                throw ToasttyCLIError.usage("session scope set-current does not accept positional arguments\n\n\(usage)")
            }
            let sessionID = try scopeCommandSessionID(in: parsed, environment: environment)
            if let callerSessionID = callerSessionID(from: environment),
               let explicitSessionID = parsed.singleValue("--session"),
               explicitSessionID != callerSessionID {
                throw ToasttyCLIError.usage("session scope set-current can only target the current session; use set --workspace for another session\n\n\(usage)")
            }
            return .sessionScopeSetCurrent(
                sessionID: sessionID,
                panelID: try scopeCommandCurrentPanelID(environment: environment)
            )

        case "add":
            let parsed = try parseCommandArguments(
                remainingArguments,
                valueOptions: ["--session", "--workspace"]
            )
            guard parsed.positionals.isEmpty else {
                throw ToasttyCLIError.usage("session scope add does not accept positional arguments\n\n\(usage)")
            }
            return .sessionScopeAdd(
                sessionID: try scopeCommandSessionID(in: parsed, environment: environment),
                workspaceIDs: try scopeCommandWorkspaceIDs(in: parsed)
            )

        case "clear":
            let parsed = try parseCommandArguments(
                remainingArguments,
                valueOptions: ["--session"]
            )
            guard parsed.positionals.isEmpty else {
                throw ToasttyCLIError.usage("session scope clear does not accept positional arguments\n\n\(usage)")
            }
            return .sessionScopeClear(
                sessionID: try scopeCommandSessionID(in: parsed, environment: environment)
            )

        default:
            throw ToasttyCLIError.usage("unknown session scope subcommand: \(subcommand)\n\n\(usage)")
        }
    }

    private static func parseSessionBackgroundActivityCommand(
        _ arguments: [String],
        environment: [String: String]
    ) throws -> CLICommand {
        guard let rawPhase = arguments.first,
              let phase = SessionBackgroundActivityPhase(rawValue: rawPhase),
              phase != .sync else {
            throw ToasttyCLIError.usage("session background-activity requires start or finish\n\n\(usage)")
        }
        let parsed = try parseCommandArguments(
            Array(arguments.dropFirst()),
            valueOptions: ["--session", "--panel", "--activity", "--kind", "--display-name", "--command", "--pid"]
        )

        guard parsed.positionals.isEmpty else {
            throw ToasttyCLIError.usage("session background-activity does not accept positional arguments\n\n\(usage)")
        }

        let kindValue = try requireValue("--kind", in: parsed)
        guard let kind = SessionBackgroundActivityKind(rawValue: kindValue) else {
            throw ToasttyCLIError.usage("kind must be one of: child_agent, subagent")
        }
        let processID = try parsed.singleValue("--pid").map { value in
            guard let intValue = Int32(value), intValue > 0 else {
                throw ToasttyCLIError.usage("--pid must be a positive 32-bit integer")
            }
            return intValue
        }

        return .sessionBackgroundActivity(
            sessionID: try requireValue(
                "--session",
                environmentKey: ToasttyLaunchContextEnvironment.sessionIDKey,
                in: parsed,
                environment: environment
            ),
            panelID: try parseOptionalUUID(
                flag: "--panel",
                environmentKey: ToasttyLaunchContextEnvironment.panelIDKey,
                in: parsed,
                environment: environment
            ),
            phase: phase,
            activityID: try requireValue("--activity", in: parsed),
            kind: kind,
            displayName: parsed.singleValue("--display-name"),
            command: parsed.singleValue("--command"),
            processID: processID,
            preserveWhenUnlisted: false,
            executionProfile: nil
        )
    }

    private static func scopeCommandSessionID(
        in parsed: ParsedCommandArguments,
        environment: [String: String]
    ) throws -> String {
        do {
            return try requireValue(
                "--session",
                environmentKey: ToasttyLaunchContextEnvironment.sessionIDKey,
                in: parsed,
                environment: environment
            )
        } catch let error as ToasttyCLIError {
            guard case .usage = error else { throw error }
            throw ToasttyCLIError.usage("--session is required when TOASTTY_SESSION_ID is unavailable\n\n\(usage)")
        }
    }

    private static func scopeCommandWorkspaceIDs(
        in parsed: ParsedCommandArguments
    ) throws -> [UUID] {
        let values = parsed.values("--workspace")
        guard values.isEmpty == false else {
            throw ToasttyCLIError.usage("session scope requires at least one --workspace\n\n\(usage)")
        }
        return try values.map { value in
            guard let workspaceID = UUID(uuidString: value) else {
                throw ToasttyCLIError.usage("--workspace must be a UUID")
            }
            return workspaceID
        }
    }

    private static func scopeCommandCurrentPanelID(environment: [String: String]) throws -> UUID {
        guard let rawPanelID = environment[ToasttyLaunchContextEnvironment.panelIDKey],
              rawPanelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
            throw ToasttyCLIError.usage("TOASTTY_PANEL_ID is required for session scope set-current\n\n\(usage)")
        }
        guard let panelID = UUID(uuidString: rawPanelID) else {
            throw ToasttyCLIError.usage("TOASTTY_PANEL_ID must be a UUID")
        }
        return panelID
    }

    private static func parseCommandArguments(
        _ arguments: [String],
        valueOptions: Set<String>,
        flagOptions: Set<String> = []
    ) throws -> ParsedCommandArguments {
        var parsed = ParsedCommandArguments()
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            if flagOptions.contains(argument) {
                parsed.recordFlag(argument)
                index += 1
                continue
            }

            if valueOptions.contains(argument) {
                guard index + 1 < arguments.count else {
                    throw ToasttyCLIError.usage("missing value for \(argument)\n\n\(usage)")
                }
                parsed.recordValue(arguments[index + 1], for: argument)
                index += 2
                continue
            }

            if argument.hasPrefix("--") {
                throw ToasttyCLIError.usage("unknown option: \(argument)\n\n\(usage)")
            }

            parsed.positionals.append(argument)
            index += 1
        }

        return parsed
    }

    /// `toastty webhook <verb>`: a shorter form of `action run webhook.<verb>`
    /// and `query run webhook.list`. The secret only comes from stdin, so it
    /// never shows in a process list or shell history.
    private static func parseWebhookCommand(
        _ arguments: [String],
        options: CLIOptions,
        environment: [String: String]
    ) throws -> CLIInvocation {
        guard let verb = arguments.first else {
            throw ToasttyCLIError.usage("webhook requires a subcommand\n\n\(usage)")
        }
        let parsed = try parseCommandArguments(
            Array(arguments.dropFirst()),
            valueOptions: ["--url", "--events", "--root", "--external-ref-prefix", "--auth", "--secret-hint", "--timeout"],
            flagOptions: ["--secret-stdin", "--wait"]
        )
        func readSecret() throws -> String? {
            guard parsed.hasFlag("--secret-stdin") else { return nil }
            let data = FileHandle.standardInput.readDataToEndOfFile()
            guard let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  text.isEmpty == false else {
                throw ToasttyCLIError.usage("--secret-stdin read nothing; pipe the secret in, for example: pbpaste | toastty webhook add ...")
            }
            return text
        }
        func settings(into args: inout [String: AutomationJSONValue]) throws {
            if let url = parsed.singleValue("--url") { args["url"] = .string(url) }
            let events = parsed.values("--events")
            if events.isEmpty == false { args["events"] = .array(events.map(AutomationJSONValue.string)) }
            let roots = parsed.values("--root")
            if roots.isEmpty == false {
                let workingDirectory = environment["PWD"] ?? FileManager.default.currentDirectoryPath
                args["roots"] = .array(roots.map { root in
                    let expanded = (root as NSString).expandingTildeInPath
                    guard expanded.hasPrefix("/") == false else { return .string(expanded) }
                    return .string(URL(filePath: workingDirectory, directoryHint: .isDirectory)
                        .appending(path: expanded).standardizedFileURL.path(percentEncoded: false))
                })
            }
            if let prefix = parsed.singleValue("--external-ref-prefix") { args["externalRefPrefix"] = .string(prefix) }
            if let auth = parsed.singleValue("--auth") { args["auth"] = .string(auth) }
            if let hint = parsed.singleValue("--secret-hint") { args["secretHint"] = .string(hint) }
            if let secret = try readSecret() { args["secret"] = .string(secret) }
        }
        func requireName(count: Int, _ form: String) throws -> String {
            guard parsed.positionals.count == count, let name = parsed.positionals.first else {
                throw ToasttyCLIError.usage("usage: toastty webhook \(form)\n\n\(usage)")
            }
            return name
        }
        switch verb {
        case "add":
            let name = try requireName(count: 2, "add <name> <url> [options]")
            var args: [String: AutomationJSONValue] = ["name": .string(name), "url": .string(parsed.positionals[1])]
            guard parsed.singleValue("--url") == nil else {
                throw ToasttyCLIError.usage("webhook add takes the URL as its second argument, not --url\n\n\(usage)")
            }
            try settings(into: &args)
            var timeout: TimeInterval?
            if parsed.hasFlag("--wait") {
                timeout = CLIWebhookOutput.defaultWaitTimeout
                if let raw = parsed.singleValue("--timeout") {
                    guard let value = TimeInterval(raw), value > 0 else {
                        throw ToasttyCLIError.usage("--timeout must be a number of seconds\n\n\(usage)")
                    }
                    timeout = value
                }
            } else if parsed.singleValue("--timeout") != nil {
                throw ToasttyCLIError.usage("--timeout needs --wait\n\n\(usage)")
            }
            return CLIInvocation(
                options: options,
                command: .appControlRun(kind: .action, id: "webhook.add", args: args),
                webhook: CLIWebhookOutput(kind: .saved, name: name, waitTimeout: timeout)
            )
        case "set":
            let name = try requireName(count: 1, "set <name> [options]")
            var args: [String: AutomationJSONValue] = ["name": .string(name)]
            try settings(into: &args)
            guard args.count > 1 else {
                throw ToasttyCLIError.usage("webhook set needs something to change\n\n\(usage)")
            }
            return CLIInvocation(
                options: options,
                command: .appControlRun(kind: .action, id: "webhook.set", args: args),
                webhook: CLIWebhookOutput(kind: .saved, name: name)
            )
        case "rotate-secret":
            let name = try requireName(count: 1, "rotate-secret <name> --secret-stdin")
            guard let secret = try readSecret() else {
                throw ToasttyCLIError.usage("webhook rotate-secret reads the new secret from stdin with --secret-stdin\n\n\(usage)")
            }
            return CLIInvocation(
                options: options,
                command: .appControlRun(kind: .action, id: "webhook.set", args: ["name": .string(name), "secret": .string(secret)]),
                webhook: CLIWebhookOutput(kind: .saved, name: name)
            )
        case "list":
            guard parsed.positionals.count <= 1 else { throw ToasttyCLIError.usage("usage: toastty webhook list [<name>]\n\n\(usage)") }
            var args: [String: AutomationJSONValue] = [:]
            if let name = parsed.positionals.first { args["name"] = .string(name) }
            return CLIInvocation(
                options: options,
                command: .appControlRun(kind: .query, id: "webhook.list", args: args),
                webhook: CLIWebhookOutput(kind: .list)
            )
        case "test", "remove":
            let name = try requireName(count: 1, "\(verb) <name>")
            return CLIInvocation(
                options: options,
                command: .appControlRun(kind: .action, id: "webhook.\(verb)", args: ["name": .string(name)]),
                webhook: CLIWebhookOutput(kind: verb == "test" ? .test : .removed, name: name)
            )
        default:
            throw ToasttyCLIError.usage("unknown webhook subcommand: \(verb)\n\n\(usage)")
        }
    }

    private static func runWebhookOutput(
        client: ToasttySocketClient,
        response: AutomationResponseEnvelope,
        output: CLIWebhookOutput,
        options: CLIOptions,
        callerSessionID: String?
    ) throws -> Int32 {
        if options.jsonOutput, output.waitTimeout == nil {
            try writeStdout(jsonString(for: response))
            return 0
        }
        let result = response.result ?? [:]
        switch output.kind {
        case .list:
            guard case .array(let items)? = result["webhooks"] else { throw ToasttyCLIError.runtime("webhook.list returned no webhooks") }
            let webhooks = items.compactMap { item -> [String: AutomationJSONValue]? in
                guard case .object(let object) = item else { return nil }
                return object
            }
            try writeStdout(renderWebhookTable(webhooks))
            return 0
        case .test:
            let summary = result.string("result") ?? "no response"
            let delivered = result.bool("delivered") ?? false
            try writeStdout(delivered ? "Delivered: \(summary)" : "Not delivered: \(summary)")
            return delivered ? 0 : 1
        case .removed:
            try writeStdout("Removed webhook \(output.name ?? "").")
            return 0
        case .saved:
            break
        }
        let name = result.string("name") ?? output.name ?? ""
        let webhookID = result.string("id")
        let status = result.string("status") ?? ""
        if options.jsonOutput == false {
            try writeStdout(renderSavedWebhook(result, name: name, status: status))
        }
        guard let timeout = output.waitTimeout, status == "pendingApproval" else {
            if options.jsonOutput { try writeStdout(jsonString(for: response)) }
            return 0
        }
        if options.jsonOutput == false {
            try writeStdout("Waiting for approval in Toastty…")
        }
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            Thread.sleep(forTimeInterval: CLIWebhookOutput.pollInterval)
            guard let request = CLICommand.appControlRun(kind: .query, id: "webhook.list", args: [:])
                .makeRequestEnvelope(callerSessionID: callerSessionID) else {
                throw ToasttyCLIError.runtime("could not build the request")
            }
            let poll = try client.send(request)
            guard poll.ok, case .array(let items)? = poll.result?["webhooks"] else {
                throw ToasttyCLIError.runtime(poll.error.map { "\($0.code): \($0.message)" } ?? "webhook.list failed")
            }
            let current = items.compactMap { item -> [String: AutomationJSONValue]? in
                // The ID, not the name: a webhook removed and added again
                // under the same name is a different webhook.
                guard case .object(let object) = item, object.string("id") == webhookID else { return nil }
                return object
            }.first
            guard let current else {
                if options.jsonOutput { try writeStdout(#"{"name":"\#(name)","status":"denied"}"#) }
                else { try writeStdout("Denied in Toastty. The webhook and its secret were removed.") }
                return 3
            }
            let state = current.string("status") ?? ""
            if state == "approved" {
                if options.jsonOutput { try writeStdout(#"{"name":"\#(name)","status":"approved"}"#) }
                else { try writeStdout("Approved. Toastty now sends task events to \(current.string("host") ?? "the webhook").") }
                return 0
            }
            if state != "pendingApproval" || Date() >= deadline {
                if options.jsonOutput { try writeStdout(#"{"name":"\#(name)","status":"\#(state)"}"#) }
                else { try writeStdout("Still waiting for approval in Toastty. The webhook stays pending.") }
                return 4
            }
        }
    }

    private static func renderSavedWebhook(_ result: [String: AutomationJSONValue], name: String, status: String) -> String {
        var lines: [String] = []
        switch status {
        case "pendingApproval":
            lines.append("Webhook \"\(name)\" is waiting for approval in Toastty.")
            lines.append("It receives no events until you approve it in the Tasks view (Review…).")
            if result.string("auth") != "none", result["hasSecret"] == .bool(false) {
                lines.append("Toastty has no key for it yet: the user pastes the key in the review sheet.")
            }
        case "approved":
            lines.append("Webhook \"\(name)\" is approved.")
        case "disabled":
            lines.append("Webhook \"\(name)\" is stopped (\(result.string("disabledReason") ?? "refused")).")
        default:
            lines.append("Webhook \"\(name)\": \(status).")
        }
        lines.append("  destination  \(result.string("host") ?? "")")
        lines.append("  events       \(webhookStrings(result["events"]).joined(separator: ", "))")
        lines.append("  tasks        \(webhookTaskFilter(result))")
        lines.append("  auth         \(result.string("auth") ?? "")")
        return lines.joined(separator: "\n")
    }

    private static func renderWebhookTable(_ webhooks: [[String: AutomationJSONValue]]) -> String {
        guard webhooks.isEmpty == false else { return "No webhooks." }
        let header = ["NAME", "STATUS", "DESTINATION", "EVENTS", "TASKS", "LAST DELIVERY"]
        let rows = webhooks.map { webhook -> [String] in
            var status = webhook.string("status") ?? ""
            switch status {
            case "pendingApproval": status = "waiting for approval"
            case "disabled": status = "stopped (\(webhook.string("disabledReason") ?? "refused"))"
            default: break
            }
            var last = "—"
            if case .object(let delivery)? = webhook["lastDelivery"] {
                last = [delivery.string("result"), delivery.string("at")].compactMap { $0 }.joined(separator: " · ")
            }
            return [
                webhook.string("name") ?? "",
                status,
                webhook.string("host") ?? "",
                webhookStrings(webhook["events"]).joined(separator: ","),
                webhookTaskFilter(webhook),
                last,
            ]
        }
        let widths = header.indices.map { column in
            ([header] + rows).map { $0[column].count }.max() ?? 0
        }
        return ([header] + rows).map { row in
            row.enumerated().map { column, cell in
                column == row.count - 1 ? cell : cell.padding(toLength: widths[column], withPad: " ", startingAt: 0)
            }.joined(separator: "  ")
        }.joined(separator: "\n")
    }

    private static func webhookStrings(_ value: AutomationJSONValue?) -> [String] {
        guard case .array(let items)? = value else { return [] }
        return items.compactMap { item in
            guard case .string(let string) = item else { return nil }
            return string
        }
    }

    private static func webhookTaskFilter(_ webhook: [String: AutomationJSONValue]) -> String {
        var parts: [String] = []
        let roots = webhookStrings(webhook["roots"])
        parts.append(roots.isEmpty ? "all projects" : roots.joined(separator: ", "))
        if let prefix = webhook.string("externalRefPrefix") { parts.append("external ref \(prefix)*") }
        return parts.joined(separator: " · ")
    }

    /// `toastty task <verb>`: a shorter form of `action run task.<verb>` and
    /// `query run task.<verb>`, with file paths resolved here.
    private static func parseTaskCommand(
        _ arguments: [String],
        options: CLIOptions,
        environment: [String: String]
    ) throws -> CLIInvocation {
        guard let verb = arguments.first else {
            throw ToasttyCLIError.usage("task requires a subcommand\n\n\(usage)")
        }
        let remaining = Array(arguments.dropFirst())
        switch verb {
        case "create":
            let parsed = try parseCommandArguments(
                remaining,
                valueOptions: [
                    "--text", "--file", "--workspace", "--agent", "--model", "--effort",
                    "--prompt", "--prompt-file", "--title", "--slug", "--request-id", "--timeout",
                    "--base", "--branch-prefix", "--root", "--new-project", "--external-ref", "--external-url",
                ],
                flagOptions: ["--wait", "--start-work", "--fork"]
            )
            guard parsed.positionals.count <= 1 else {
                throw ToasttyCLIError.usage("task create takes the task text as one argument; quote it\n\n\(usage)")
            }
            guard parsed.positionals.isEmpty || parsed.singleValue("--text") == nil else {
                throw ToasttyCLIError.usage("pass the task text as an argument or with --text, not both\n\n\(usage)")
            }
            guard parsed.singleValue("--prompt") == nil || parsed.singleValue("--prompt-file") == nil else {
                throw ToasttyCLIError.usage("pass --prompt or --prompt-file, not both\n\n\(usage)")
            }
            let workingDirectory = environment["PWD"] ?? FileManager.default.currentDirectoryPath
            func absolutePath(_ path: String) -> String {
                let expanded = (path as NSString).expandingTildeInPath
                guard expanded.hasPrefix("/") == false else { return expanded }
                return URL(filePath: workingDirectory, directoryHint: .isDirectory)
                    .appending(path: expanded)
                    .standardizedFileURL
                    .path(percentEncoded: false)
            }

            var args: [String: AutomationJSONValue] = [:]
            if let text = parsed.positionals.first ?? parsed.singleValue("--text") {
                args["text"] = .string(text)
            }
            let files = parsed.values("--file").map(absolutePath)
            if files.isEmpty == false {
                args["files"] = .array(files.map(AutomationJSONValue.string))
            }
            if let workspace = parsed.singleValue("--workspace") {
                guard UUID(uuidString: workspace) != nil else {
                    throw ToasttyCLIError.usage("--workspace must be a workspace ID\n\n\(usage)")
                }
                args["workspace"] = .string(workspace)
            }
            if let root = parsed.singleValue("--root") {
                guard parsed.singleValue("--workspace") == nil else {
                    throw ToasttyCLIError.usage("pass --workspace or --root, not both\n\n\(usage)")
                }
                args["rootDirectory"] = .string(absolutePath(root))
            }
            if let folder = parsed.singleValue("--new-project") {
                guard parsed.singleValue("--workspace") == nil, parsed.singleValue("--root") == nil else {
                    throw ToasttyCLIError.usage("pass one of --workspace, --root or --new-project\n\n\(usage)")
                }
                args["rootDirectory"] = .string(absolutePath(folder))
                args["newProject"] = .bool(true)
            }
            if parsed.singleValue("--external-url") != nil, parsed.singleValue("--external-ref") == nil {
                throw ToasttyCLIError.usage("--external-url needs --external-ref\n\n\(usage)")
            }
            let valueKeys = [
                "--agent": "agent", "--model": "model", "--effort": "effort", "--prompt": "prompt",
                "--title": "title", "--slug": "slug", "--request-id": "clientRequestID",
                "--base": "base", "--branch-prefix": "branchPrefix",
                "--external-ref": "externalRef", "--external-url": "externalURL",
            ]
            for (flag, key) in valueKeys {
                if let value = parsed.singleValue(flag) {
                    args[key] = .string(value)
                }
            }
            if parsed.hasFlag("--start-work") {
                args["startWork"] = .bool(true)
            } else if parsed.singleValue("--base") != nil || parsed.singleValue("--branch-prefix") != nil {
                throw ToasttyCLIError.usage("--base and --branch-prefix need --start-work\n\n\(usage)")
            }
            if parsed.hasFlag("--fork") {
                // The fork starts after the caller's turn ends, and --wait
                // would hold that turn open.
                guard parsed.hasFlag("--wait") == false else {
                    throw ToasttyCLIError.usage("--fork starts the agent after this session's turn ends, so it cannot --wait\n\n\(usage)")
                }
                args["fork"] = .bool(true)
            }
            if let promptFile = parsed.singleValue("--prompt-file") {
                let path = absolutePath(promptFile)
                guard let data = FileManager.default.contents(atPath: path),
                      let prompt = String(data: data, encoding: .utf8) else {
                    throw ToasttyCLIError.runtime("could not read --prompt-file \(path) as UTF-8 text")
                }
                args["prompt"] = .string(prompt)
            }

            var taskWait: CLITaskWait?
            if parsed.hasFlag("--wait") {
                var timeout = CLITaskWait.defaultTimeout
                if let rawTimeout = parsed.singleValue("--timeout") {
                    guard let seconds = TimeInterval(rawTimeout), seconds > 0 else {
                        throw ToasttyCLIError.usage("--timeout must be a positive number of seconds\n\n\(usage)")
                    }
                    timeout = seconds
                }
                taskWait = CLITaskWait(timeout: timeout)
            } else if parsed.singleValue("--timeout") != nil {
                throw ToasttyCLIError.usage("--timeout needs --wait\n\n\(usage)")
            }
            return CLIInvocation(
                options: options,
                command: .appControlRun(kind: .action, id: "task.create", args: args),
                taskWait: taskWait
            )

        case "start-work":
            let parsed = try parseCommandArguments(
                remaining,
                valueOptions: ["--base", "--branch-prefix", "--title", "--slug"]
            )
            guard parsed.positionals.isEmpty else {
                throw ToasttyCLIError.usage("task start-work takes no arguments; run it from the agent session whose work moves\n\n\(usage)")
            }
            var args: [String: AutomationJSONValue] = [:]
            for (flag, key) in ["--base": "base", "--branch-prefix": "branchPrefix", "--title": "title", "--slug": "slug"] {
                if let value = parsed.singleValue(flag) {
                    args[key] = .string(value)
                }
            }
            return CLIInvocation(options: options, command: .appControlRun(kind: .action, id: "task.start-work", args: args))

        case "get" where remaining.isEmpty:
            // A task's agent reads its own task.
            return CLIInvocation(options: options, command: .appControlRun(kind: .query, id: "task.get", args: [:]))

        case "recover-fable":
            let parsed = try parseCommandArguments(remaining, valueOptions: ["--session"])
            guard parsed.positionals.count == 1, let taskID = parsed.positionals.first, UUID(uuidString: taskID) != nil,
                  let sessionID = parsed.singleValue("--session"), !sessionID.isEmpty else {
                throw ToasttyCLIError.usage("task recover-fable requires a task ID and --session <session-id>\n\n\(usage)")
            }
            return CLIInvocation(options: options, command: .appControlRun(kind: .action, id: "task.recover-fable", args: [
                "taskID": .string(taskID),
                "expectedSessionID": .string(sessionID),
            ]))

        case "restart-agent":
            let parsed = try parseCommandArguments(remaining, valueOptions: ["--conversation"])
            guard parsed.positionals.count == 1, let taskID = parsed.positionals.first, UUID(uuidString: taskID) != nil else {
                throw ToasttyCLIError.usage("task restart-agent requires one task ID\n\n\(usage)")
            }
            var args: [String: AutomationJSONValue] = ["taskID": .string(taskID)]
            if let conversationID = parsed.singleValue("--conversation") {
                guard UUID(uuidString: conversationID) != nil else {
                    throw ToasttyCLIError.usage("--conversation must be a provider conversation UUID\n\n\(usage)")
                }
                args["conversationID"] = .string(conversationID)
            }
            return CLIInvocation(options: options, command: .appControlRun(kind: .action, id: "task.restart-agent", args: args))

        case "get", "retry", "delete":
            let parsed = try parseCommandArguments(remaining, valueOptions: [])
            guard parsed.positionals.count == 1, let taskID = parsed.positionals.first, UUID(uuidString: taskID) != nil else {
                throw ToasttyCLIError.usage("task \(verb) requires one task ID\n\n\(usage)")
            }
            return CLIInvocation(
                options: options,
                command: .appControlRun(
                    kind: verb == "get" ? .query : .action,
                    id: "task.\(verb)",
                    args: ["taskID": .string(taskID)]
                )
            )

        case "set-workspace":
            let parsed = try parseCommandArguments(remaining, valueOptions: ["--workspace", "--recent", "--root"])
            guard parsed.positionals.count == 1, let taskID = parsed.positionals.first, UUID(uuidString: taskID) != nil else {
                throw ToasttyCLIError.usage("task set-workspace requires one task ID\n\n\(usage)")
            }
            var args: [String: AutomationJSONValue] = ["taskID": .string(taskID)]
            if let root = parsed.singleValue("--root") {
                guard parsed.singleValue("--workspace") == nil, parsed.singleValue("--recent") == nil else {
                    throw ToasttyCLIError.usage("task set-workspace takes one of --workspace, --recent or --root\n\n\(usage)")
                }
                // Relative to where the command runs, as a shell user expects.
                let path = root.hasPrefix("/") || root.hasPrefix("~")
                    ? root
                    : URL(filePath: root, relativeTo: URL(filePath: FileManager.default.currentDirectoryPath, directoryHint: .isDirectory))
                        .standardizedFileURL.path(percentEncoded: false)
                args["rootDirectory"] = .string(path)
                return CLIInvocation(options: options, command: .appControlRun(kind: .action, id: "task.set-workspace", args: args))
            }
            switch (parsed.singleValue("--workspace"), parsed.singleValue("--recent")) {
            case (let workspace?, nil):
                guard UUID(uuidString: workspace) != nil else {
                    throw ToasttyCLIError.usage("--workspace must be a workspace ID\n\n\(usage)")
                }
                args["workspace"] = .string(workspace)
            case (nil, let recent?):
                guard UUID(uuidString: recent) != nil else {
                    throw ToasttyCLIError.usage("--recent must be an ID from task workspace-choices\n\n\(usage)")
                }
                args["recentWorkspace"] = .string(recent)
            default:
                throw ToasttyCLIError.usage("task set-workspace takes one of --workspace, --recent or --root\n\n\(usage)")
            }
            return CLIInvocation(options: options, command: .appControlRun(kind: .action, id: "task.set-workspace", args: args))

        case "set-release":
            let parsed = try parseCommandArguments(remaining, valueOptions: [], flagOptions: ["--after-merge", "--clear"])
            guard parsed.positionals.count <= 1 else {
                throw ToasttyCLIError.usage("task set-release takes at most one task ID\n\n\(usage)")
            }
            guard parsed.hasFlag("--after-merge") != parsed.hasFlag("--clear") else {
                throw ToasttyCLIError.usage("task set-release takes one of --after-merge or --clear\n\n\(usage)")
            }
            var args: [String: AutomationJSONValue] = ["afterMerge": .bool(parsed.hasFlag("--after-merge"))]
            if let taskID = parsed.positionals.first {
                guard UUID(uuidString: taskID) != nil else {
                    throw ToasttyCLIError.usage("task set-release takes a task ID\n\n\(usage)")
                }
                args["taskID"] = .string(taskID)
            }
            return CLIInvocation(options: options, command: .appControlRun(kind: .action, id: "task.set-release", args: args))

        case "waiting":
            let parsed = try parseCommandArguments(remaining, valueOptions: ["--on", "--wake"], flagOptions: ["--clear"])
            guard parsed.positionals.count <= 1 else {
                throw ToasttyCLIError.usage("task waiting takes at most one task ID\n\n\(usage)")
            }
            let reason = parsed.singleValue("--on")
            let wake = parsed.singleValue("--wake")
            var args: [String: AutomationJSONValue] = [:]
            if parsed.hasFlag("--clear") {
                guard reason == nil, wake == nil else {
                    throw ToasttyCLIError.usage("task waiting takes --clear alone, or --on with an optional --wake\n\n\(usage)")
                }
                args["clear"] = .bool(true)
            } else {
                guard let reason else {
                    throw ToasttyCLIError.usage("task waiting requires --on <what the task waits for>, or --clear\n\n\(usage)")
                }
                args["on"] = .string(reason)
                if let wake {
                    args["wakeAt"] = .string(wake)
                }
            }
            if let taskID = parsed.positionals.first {
                guard UUID(uuidString: taskID) != nil else {
                    throw ToasttyCLIError.usage("task waiting takes a task ID\n\n\(usage)")
                }
                args["taskID"] = .string(taskID)
            }
            return CLIInvocation(options: options, command: .appControlRun(kind: .action, id: "task.waiting", args: args))

        case "production-down":
            let parsed = try parseCommandArguments(remaining, valueOptions: ["--service"], flagOptions: ["--clear"])
            guard parsed.positionals.count <= 1 else {
                throw ToasttyCLIError.usage("task production-down takes at most one task ID\n\n\(usage)")
            }
            let service = parsed.singleValue("--service")
            guard parsed.hasFlag("--clear") != (service != nil) else {
                throw ToasttyCLIError.usage(
                    "task production-down takes --service <the service that is down>, or --clear alone\n\n\(usage)"
                )
            }
            var args: [String: AutomationJSONValue] = service.map { ["service": .string($0)] } ?? ["clear": .bool(true)]
            if let taskID = parsed.positionals.first {
                guard UUID(uuidString: taskID) != nil else {
                    throw ToasttyCLIError.usage("task production-down takes a task ID\n\n\(usage)")
                }
                args["taskID"] = .string(taskID)
            }
            return CLIInvocation(options: options, command: .appControlRun(kind: .action, id: "task.production-down", args: args))

        case "adopt":
            let parsed = try parseCommandArguments(remaining, valueOptions: ["--workspace"])
            guard parsed.positionals.isEmpty else {
                throw ToasttyCLIError.usage("task adopt takes --workspace, or adopts the calling agent's task space\n\n\(usage)")
            }
            var args: [String: AutomationJSONValue] = [:]
            if let workspace = parsed.singleValue("--workspace") {
                guard UUID(uuidString: workspace) != nil else {
                    throw ToasttyCLIError.usage("--workspace must be a workspace ID\n\n\(usage)")
                }
                args["workspaceID"] = .string(workspace)
            }
            return CLIInvocation(options: options, command: .appControlRun(kind: .action, id: "task.adopt", args: args))

        case "list":
            let parsed = try parseCommandArguments(remaining, valueOptions: ["--changed-since", "--parent"], flagOptions: ["--include-reply"])
            guard parsed.positionals.isEmpty else {
                throw ToasttyCLIError.usage("task list does not accept arguments\n\n\(usage)")
            }
            var args: [String: AutomationJSONValue] = [:]
            if let parent = parsed.singleValue("--parent") {
                guard UUID(uuidString: parent) != nil else {
                    throw ToasttyCLIError.usage("--parent must be a task ID\n\n\(usage)")
                }
                args["parent"] = .string(parent)
            }
            if let cursor = parsed.singleValue("--changed-since") {
                args["changedSince"] = .string(cursor)
            }
            if parsed.hasFlag("--include-reply") {
                args["includeReply"] = .bool(true)
            }
            return CLIInvocation(options: options, command: .appControlRun(kind: .query, id: "task.list", args: args))

        case "workspace-choices":
            let parsed = try parseCommandArguments(remaining, valueOptions: ["--name"])
            guard parsed.positionals.count <= 1 else {
                throw ToasttyCLIError.usage("task workspace-choices takes at most one task ID\n\n\(usage)")
            }
            var args: [String: AutomationJSONValue] = [:]
            if let name = parsed.singleValue("--name") {
                guard name.trimmingCharacters(in: .whitespaces).isEmpty == false else {
                    throw ToasttyCLIError.usage("--name takes a project name\n\n\(usage)")
                }
                args["name"] = .string(name)
            }
            if let taskID = parsed.positionals.first {
                guard UUID(uuidString: taskID) != nil else {
                    throw ToasttyCLIError.usage("task workspace-choices takes a task ID\n\n\(usage)")
                }
                args["taskID"] = .string(taskID)
            }
            return CLIInvocation(options: options, command: .appControlRun(kind: .query, id: "task.workspace-choices", args: args))

        case "merge", "cancel-merge", "ready-for-review", "needs-reply":
            let valueOptions: Set<String> = switch verb {
            case "merge": ["--head"]
            case "needs-reply": ["--question", "--fleet-version", "--fleet-targets"]
            default: []
            }
            let parsed = try parseCommandArguments(
                remaining, valueOptions: valueOptions, flagOptions: verb == "needs-reply" ? ["--approval", "--clear"] : []
            )
            guard parsed.positionals.count <= 1 else {
                throw ToasttyCLIError.usage("task \(verb) takes at most one task ID\n\n\(usage)")
            }
            var args: [String: AutomationJSONValue] = [:]
            if let taskID = parsed.positionals.first {
                guard UUID(uuidString: taskID) != nil else {
                    throw ToasttyCLIError.usage("task \(verb) takes a task ID\n\n\(usage)")
                }
                args["taskID"] = .string(taskID)
            }
            if let head = parsed.singleValue("--head") {
                args["head"] = .string(head)
            }
            if let question = parsed.singleValue("--question") {
                args["question"] = .string(question)
            }
            if parsed.hasFlag("--approval") { args["approval"] = .bool(true) }
            if let version = parsed.singleValue("--fleet-version") { args["fleetVersion"] = .string(version) }
            if let targets = parsed.singleValue("--fleet-targets") { args["fleetTargets"] = .string(targets) }
            if parsed.hasFlag("--clear") {
                guard args.keys.allSatisfy({ $0 == "taskID" }) else {
                    throw ToasttyCLIError.usage("task needs-reply --clear does not take a question, approval, or fleet checks\n\n\(usage)")
                }
                args["clear"] = .bool(true)
            }
            return CLIInvocation(options: options, command: .appControlRun(kind: .action, id: "task.\(verb)", args: args))

        case "answer":
            let parsed = try parseCommandArguments(remaining, valueOptions: ["--webhook"])
            guard parsed.positionals.count == 3,
                  UUID(uuidString: parsed.positionals[0]) != nil, UUID(uuidString: parsed.positionals[1]) != nil,
                  ["approve", "decline"].contains(parsed.positionals[2]),
                  let webhook = parsed.singleValue("--webhook"), UUID(uuidString: webhook) != nil else {
                throw ToasttyCLIError.usage("task answer requires a task ID, question ID, approve or decline, --webhook, and a signature on stdin\n\n\(usage)")
            }
            let data = FileHandle.standardInput.readDataToEndOfFile()
            guard data.count <= 66, let signature = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .newlines), signature.utf8.count == 64 else {
                throw ToasttyCLIError.usage("task answer requires a 64-character hex signature on stdin")
            }
            return CLIInvocation(options: options, command: .appControlRun(kind: .action, id: "task.answer", args: [
                "taskID": .string(parsed.positionals[0]), "questionID": .string(parsed.positionals[1]),
                "decision": .string(parsed.positionals[2]), "webhookID": .string(webhook), "signature": .string(signature),
            ]))

        case "clean-up", "mark-done", "request-merge":
            let parsed = try parseCommandArguments(remaining, valueOptions: [])
            guard parsed.positionals.count == 1, let taskID = parsed.positionals.first, UUID(uuidString: taskID) != nil else {
                throw ToasttyCLIError.usage("task \(verb) requires a task ID\n\n\(usage)")
            }
            return CLIInvocation(options: options, command: .appControlRun(kind: .action, id: "task.\(verb)", args: ["taskID": .string(taskID)]))

        case "archive":
            let parsed = try parseCommandArguments(
                remaining,
                valueOptions: [],
                flagOptions: ["--close-pr", "--delete-unpushed", "--discard-changes", "--dry-run"]
            )
            guard parsed.positionals.count == 1, let taskID = parsed.positionals.first, UUID(uuidString: taskID) != nil else {
                throw ToasttyCLIError.usage("task archive requires a task ID\n\n\(usage)")
            }
            return CLIInvocation(options: options, command: .appControlRun(kind: .action, id: "task.archive", args: [
                "taskID": .string(taskID),
                "closePullRequest": .bool(parsed.hasFlag("--close-pr")),
                "deleteUnpushedCommits": .bool(parsed.hasFlag("--delete-unpushed")),
                "discardChanges": .bool(parsed.hasFlag("--discard-changes")),
                "dryRun": .bool(parsed.hasFlag("--dry-run")),
            ]))

        case "release":
            let parsed = try parseCommandArguments(remaining, valueOptions: ["--workspace", "--agent", "--model", "--effort"])
            guard parsed.positionals.isEmpty else {
                throw ToasttyCLIError.usage("task release takes --workspace, or releases the calling agent's project\n\n\(usage)")
            }
            var args: [String: AutomationJSONValue] = [:]
            if let workspace = parsed.singleValue("--workspace") {
                guard UUID(uuidString: workspace) != nil else {
                    throw ToasttyCLIError.usage("--workspace must be a workspace ID\n\n\(usage)")
                }
                args["workspaceID"] = .string(workspace)
            }
            for (flag, key) in ["--agent": "agent", "--model": "model", "--effort": "effort"] {
                if let value = parsed.singleValue(flag) {
                    args[key] = .string(value)
                }
            }
            return CLIInvocation(options: options, command: .appControlRun(kind: .action, id: "task.release", args: args))

        case "release-complete":
            let parsed = try parseCommandArguments(remaining, valueOptions: ["--text-file"])
            guard parsed.positionals.isEmpty, parsed.values("--text-file").count == 1,
                  let file = parsed.singleValue("--text-file") else {
                throw ToasttyCLIError.usage("task release-complete requires one --text-file with the release report\n\n\(usage)")
            }
            let report = try textFileContents(file, environment: environment)
            return CLIInvocation(options: options, command: .appControlRun(kind: .action, id: "task.release-complete", args: ["report": .string(report)]))

        case "send":
            let parsed = try parseCommandArguments(
                remaining, valueOptions: ["--text", "--text-file", "--from"], flagOptions: ["--steer", "--queue"]
            )
            guard let taskID = parsed.positionals.first, UUID(uuidString: taskID) != nil else {
                throw ToasttyCLIError.usage("task send requires a task ID\n\n\(usage)")
            }
            guard parsed.positionals.count <= 2 else {
                throw ToasttyCLIError.usage("task send takes the message as one argument; quote it\n\n\(usage)")
            }
            let sources = [parsed.positionals.dropFirst().first, parsed.singleValue("--text"), parsed.singleValue("--text-file")].compactMap { $0 }
            guard sources.count == 1 else {
                throw ToasttyCLIError.usage("task send takes the message as an argument, --text or --text-file\n\n\(usage)")
            }
            var text = sources[0]
            if let file = parsed.singleValue("--text-file") {
                text = try textFileContents(file, environment: environment)
            }
            var args: [String: AutomationJSONValue] = ["taskID": .string(taskID), "text": .string(text)]
            guard parsed.hasFlag("--steer") == false || parsed.hasFlag("--queue") == false else {
                throw ToasttyCLIError.usage("task send takes --steer or --queue, not both\n\n\(usage)")
            }
            // `--steer` names the default. It is still passed on, so that an
            // older app checks the agent before it types.
            if parsed.hasFlag("--steer") {
                args["steer"] = .bool(true)
            }
            if parsed.hasFlag("--queue") {
                args["queue"] = .bool(true)
            }
            if let from = parsed.singleValue("--from") {
                args["from"] = .string(from)
            }
            return CLIInvocation(options: options, command: .appControlRun(kind: .action, id: "task.send", args: args))

        case "watch":
            let parsed = try parseCommandArguments(remaining, valueOptions: ["--until", "--notify", "--timeout"], flagOptions: ["--wait"])
            guard parsed.positionals.count == 1, let taskID = parsed.positionals.first, UUID(uuidString: taskID) != nil else {
                throw ToasttyCLIError.usage("task watch requires one task ID\n\n\(usage)")
            }
            guard let condition = parsed.singleValue("--until") else {
                throw ToasttyCLIError.usage("task watch requires --until <condition>\n\n\(usage)")
            }
            var args: [String: AutomationJSONValue] = ["taskID": .string(taskID), "until": .string(condition)]
            if let notify = parsed.singleValue("--notify") {
                guard UUID(uuidString: notify) != nil else {
                    throw ToasttyCLIError.usage("--notify must be a task ID\n\n\(usage)")
                }
                guard parsed.hasFlag("--wait") == false else {
                    throw ToasttyCLIError.usage("pass --notify or --wait, not both\n\n\(usage)")
                }
                args["notifyTaskID"] = .string(notify)
            }
            var watchWait: CLIWatchWait?
            if parsed.hasFlag("--wait") {
                args["wait"] = .bool(true)
                var timeout: TimeInterval?
                if let rawTimeout = parsed.singleValue("--timeout") {
                    guard let seconds = TimeInterval(rawTimeout), seconds > 0 else {
                        throw ToasttyCLIError.usage("--timeout must be a positive number of seconds\n\n\(usage)")
                    }
                    timeout = seconds
                }
                watchWait = CLIWatchWait(timeout: timeout)
            } else if parsed.singleValue("--timeout") != nil {
                throw ToasttyCLIError.usage("--timeout needs --wait\n\n\(usage)")
            }
            return CLIInvocation(
                options: options,
                command: .appControlRun(kind: .action, id: "task.watch", args: args),
                watchWait: watchWait
            )

        case "unwatch":
            let parsed = try parseCommandArguments(remaining, valueOptions: [])
            guard parsed.positionals.count == 1, let watchID = parsed.positionals.first, UUID(uuidString: watchID) != nil else {
                throw ToasttyCLIError.usage("task unwatch requires one watch ID\n\n\(usage)")
            }
            return CLIInvocation(options: options, command: .appControlRun(kind: .action, id: "task.unwatch", args: ["watchID": .string(watchID)]))

        case "watches":
            let parsed = try parseCommandArguments(remaining, valueOptions: ["--task", "--notify"])
            guard parsed.positionals.isEmpty else {
                throw ToasttyCLIError.usage("task watches does not accept arguments\n\n\(usage)")
            }
            var args: [String: AutomationJSONValue] = [:]
            for (flag, key) in ["--task": "taskID", "--notify": "notifyTaskID"] {
                guard let value = parsed.singleValue(flag) else { continue }
                guard UUID(uuidString: value) != nil else {
                    throw ToasttyCLIError.usage("\(flag) must be a task ID\n\n\(usage)")
                }
                args[key] = .string(value)
            }
            return CLIInvocation(options: options, command: .appControlRun(kind: .query, id: "task.watches", args: args))

        default:
            throw ToasttyCLIError.usage("unknown task subcommand: \(verb)\n\n\(usage)")
        }
    }

    /// Polls `task.get` until the created task has started, its setup
    /// failed, or it waits for a workspace, then prints the task. Exits 1
    /// unless it started.
    private static func runTaskWait(
        client: ToasttySocketClient,
        createResponse: AutomationResponseEnvelope,
        wait: CLITaskWait,
        options: CLIOptions,
        callerSessionID: String?
    ) throws -> Int32 {
        guard case .string(let taskID)? = createResponse.result?["taskID"] else {
            throw ToasttyCLIError.runtime("task.create did not return a taskID")
        }
        let deadline = Date().addingTimeInterval(wait.timeout)
        var response = createResponse
        while true {
            if case .object(let setup)? = response.result?["setup"],
               case .string(let state)? = setup["state"],
               state != "settingUp", state != "routing" {
                if options.jsonOutput {
                    try writeStdout(jsonString(for: response))
                } else {
                    try writeStdout(renderAppControlRunResult(response: response, kind: .query, fallback: "task \(taskID)"))
                }
                if state == "setupFailed" {
                    var reason = "setup failed"
                    if case .string(let detail)? = setup["reason"] { reason = detail }
                    fputs("task \(taskID) setup failed: \(reason)\n", stderr)
                    return 1
                }
                if state == "needsWorkspace" {
                    var reason = "it has no workspace"
                    if case .string(let detail)? = setup["reason"] { reason = detail }
                    fputs("task \(taskID) needs a workspace: \(reason)\nPick one in the Tasks view, or run: toastty task set-workspace \(taskID) --workspace <id>\n", stderr)
                    return 1
                }
                return 0
            }
            guard Date() < deadline else {
                fputs("task \(taskID) is still setting up after \(Int(wait.timeout)) s; check it with: toastty task get \(taskID)\n", stderr)
                return 1
            }
            Thread.sleep(forTimeInterval: CLITaskWait.pollInterval)
            let query = CLICommand.appControlRun(kind: .query, id: "task.get", args: ["taskID": .string(taskID)])
            guard let request = query.makeRequestEnvelope(callerSessionID: callerSessionID) else {
                throw ToasttyCLIError.runtime("could not build the task.get request")
            }
            response = try client.send(request)
            guard response.ok else {
                if let error = response.error {
                    throw ToasttyCLIError.runtime("\(error.code): \(error.message)")
                }
                throw ToasttyCLIError.runtime("task.get failed")
            }
        }
    }

    /// Polls `task.watches` until the watch fires, then prints it. Exits 0
    /// when its condition held, 1 when it can never hold or on timeout; a
    /// timed-out watch is cancelled.
    private static func runWatchWait(
        client: ToasttySocketClient,
        watchResponse: AutomationResponseEnvelope,
        wait: CLIWatchWait,
        options: CLIOptions,
        callerSessionID: String?
    ) throws -> Int32 {
        guard case .string(let watchID)? = watchResponse.result?["watchID"] else {
            throw ToasttyCLIError.runtime("task.watch did not return a watchID")
        }
        let deadline = wait.timeout.map { Date().addingTimeInterval($0) }
        func send(_ command: CLICommand) throws -> AutomationResponseEnvelope {
            guard let request = command.makeRequestEnvelope(callerSessionID: callerSessionID) else {
                throw ToasttyCLIError.runtime("could not build the request")
            }
            let response = try client.send(request)
            guard response.ok else {
                if let error = response.error {
                    throw ToasttyCLIError.runtime("\(error.code): \(error.message)")
                }
                throw ToasttyCLIError.runtime("the request failed")
            }
            return response
        }
        while true {
            let response = try send(.appControlRun(kind: .query, id: "task.watches", args: ["watchID": .string(watchID)]))
            guard case .array(let watches)? = response.result?["watches"],
                  case .object(let watch)? = watches.first else {
                throw ToasttyCLIError.runtime("watch \(watchID) is gone; Toastty may have relaunched")
            }
            if case .string(let state)? = watch["state"], state != "pending" {
                if options.jsonOutput {
                    try writeStdout(jsonString(for: response))
                } else {
                    var reason = state
                    if case .string(let detail)? = watch["reason"] { reason = detail }
                    var target = ""
                    if case .string(let taskID)? = watch["taskID"] { target = taskID }
                    try writeStdout("task \(target) \(reason)")
                }
                return state == "fired" ? 0 : 1
            }
            if let deadline, Date() >= deadline {
                _ = try? send(.appControlRun(kind: .action, id: "task.unwatch", args: ["watchID": .string(watchID)]))
                fputs("watch \(watchID) did not fire within \(Int(wait.timeout ?? 0)) s; it was cancelled\n", stderr)
                return 1
            }
            Thread.sleep(forTimeInterval: CLIWatchWait.pollInterval)
        }
    }

    private static func parseKeyValueAssignment(_ value: String) throws -> (key: String, value: String) {
        guard let separatorIndex = value.firstIndex(of: "=") else {
            throw ToasttyCLIError.usage("expected key=value argument, got: \(value)\n\n\(usage)")
        }
        let key = String(value[..<separatorIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard key.isEmpty == false else {
            throw ToasttyCLIError.usage("argument key must not be empty: \(value)\n\n\(usage)")
        }
        let assignmentValue = String(value[value.index(after: separatorIndex)...])
        return (key, assignmentValue)
    }

    private static func recordAppControlValue(
        _ value: AutomationJSONValue,
        for key: String,
        in args: inout [String: AutomationJSONValue]
    ) {
        switch args[key] {
        case nil:
            args[key] = value
        case .array(let existing):
            args[key] = .array(existing + [value])
        case .some(let existing):
            args[key] = .array([existing, value])
        }
    }

    private static func requireValue(_ flag: String, in parsed: ParsedCommandArguments) throws -> String {
        guard let value = parsed.singleValue(flag), value.isEmpty == false else {
            throw ToasttyCLIError.usage("\(flag) is required\n\n\(usage)")
        }
        return value
    }

    private static func requireValue(
        _ flag: String,
        environmentKey: String,
        in parsed: ParsedCommandArguments,
        environment: [String: String]
    ) throws -> String {
        try requireResolvedValue(
            flag: flag,
            environmentKey: environmentKey,
            in: parsed,
            environment: environment
        ).value
    }

    private static func parseRequiredUUID(flag: String, in parsed: ParsedCommandArguments) throws -> UUID {
        let value = try requireValue(flag, in: parsed)
        guard let uuid = UUID(uuidString: value) else {
            throw ToasttyCLIError.usage("\(flag) must be a UUID")
        }
        return uuid
    }

    private static func parseRequiredUUID(
        flag: String,
        environmentKey: String,
        in parsed: ParsedCommandArguments,
        environment: [String: String]
    ) throws -> UUID {
        let resolved = try requireResolvedValue(
            flag: flag,
            environmentKey: environmentKey,
            in: parsed,
            environment: environment
        )
        guard let uuid = UUID(uuidString: resolved.value) else {
            throw ToasttyCLIError.usage("\(resolved.source) must be a UUID")
        }
        return uuid
    }

    private static func parseOptionalUUID(flag: String, value: String?) throws -> UUID? {
        guard let value else { return nil }
        guard let uuid = UUID(uuidString: value) else {
            throw ToasttyCLIError.usage("\(flag) must be a UUID")
        }
        return uuid
    }

    private static func parseOptionalUUID(
        flag: String,
        environmentKey: String,
        in parsed: ParsedCommandArguments,
        environment: [String: String]
    ) throws -> UUID? {
        guard let resolved = resolvedValue(
            for: flag,
            environmentKey: environmentKey,
            in: parsed,
            environment: environment
        ) else {
            return nil
        }
        guard let value = resolved.nonEmptyValue else {
            if resolved.source == flag {
                throw ToasttyCLIError.usage("\(flag) must be a UUID")
            }
            return nil
        }
        guard let uuid = UUID(uuidString: value) else {
            throw ToasttyCLIError.usage("\(resolved.source) must be a UUID")
        }
        return uuid
    }

    private static func requireResolvedValue(
        flag: String,
        environmentKey: String,
        in parsed: ParsedCommandArguments,
        environment: [String: String]
    ) throws -> ResolvedArgumentValue {
        guard let resolved = resolvedValue(
            for: flag,
            environmentKey: environmentKey,
            in: parsed,
            environment: environment
        ) else {
            throw ToasttyCLIError.usage("\(flag) is required\n\n\(usage)")
        }
        guard let nonEmptyValue = resolved.nonEmptyValue else {
            throw ToasttyCLIError.usage("\(resolved.source) is required\n\n\(usage)")
        }
        return ResolvedArgumentValue(value: nonEmptyValue, source: resolved.source)
    }

    private static func resolvedValue(
        for flag: String,
        environmentKey: String,
        in parsed: ParsedCommandArguments,
        environment: [String: String]
    ) -> ResolvedArgumentValue? {
        if let explicitValue = parsed.singleValue(flag) {
            return ResolvedArgumentValue(value: explicitValue, source: flag)
        }

        guard let environmentValue = environment[environmentKey] else {
            return nil
        }
        return ResolvedArgumentValue(value: environmentValue, source: environmentKey)
    }

    private static func managedLaunchPlanningEnvironment(
        for agent: AgentKind,
        from environment: [String: String]
    ) -> [String: String] {
        let key: String?
        switch agent {
        case .mimocode:
            key = "MIMOCODE_CONFIG_CONTENT"
        case .opencode:
            key = "OPENCODE_CONFIG_CONTENT"
        default:
            key = nil
        }

        guard let key,
              let value = environment[key],
              value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
            return [:]
        }
        return [key: value]
    }

    private static func defaultDiagnosticsOutputPath(environment: [String: String]) -> String {
        URL(fileURLWithPath: environment["TMPDIR"] ?? NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("toastty-diag-\(getpid()).json", isDirectory: false)
            .path
    }

    private static func callerSessionID(from environment: [String: String]) -> String? {
        guard let value = environment[ToasttyLaunchContextEnvironment.sessionIDKey] else {
            return nil
        }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func jsonString(for response: AutomationResponseEnvelope) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(response)
        guard let string = String(data: data, encoding: .utf8) else {
            throw ToasttyCLIError.runtime("failed to encode response")
        }
        return string
    }

    private static func writeStdout(_ string: String) throws {
        FileHandle.standardOutput.write((string.applyingNewline()).data(using: .utf8) ?? Data())
    }

    private static func renderCatalogListing(response: AutomationResponseEnvelope) throws -> String {
        guard response.ok else {
            if let error = response.error {
                throw ToasttyCLIError.runtime("\(error.code): \(error.message)")
            }
            throw ToasttyCLIError.runtime("request failed")
        }
        let listing: AppControlCatalogListing = try decodeAutomationResult(response)
        return listing.commands
            .map { descriptor in
                "\(descriptor.id)\t\(descriptor.summary)"
            }
            .joined(separator: "\n")
    }

    private static func renderAppControlRunResult(
        response: AutomationResponseEnvelope,
        kind: AppControlCommandKind,
        fallback: String
    ) throws -> String {
        guard response.ok else {
            if let error = response.error {
                throw ToasttyCLIError.runtime("\(error.code): \(error.message)")
            }
            throw ToasttyCLIError.runtime("request failed")
        }

        guard let result = response.result, result.isEmpty == false else {
            return fallback
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(result)
        guard let string = String(data: data, encoding: .utf8) else {
            throw ToasttyCLIError.runtime("failed to encode response")
        }
        if kind == .query || result.keys.contains(where: { $0 != "stateVersion" }) {
            return string
        }
        return fallback
    }

    private static func renderSessionScopeResult(response: AutomationResponseEnvelope) throws -> String {
        guard response.ok else {
            if let error = response.error {
                throw ToasttyCLIError.runtime("\(error.code): \(error.message)")
            }
            throw ToasttyCLIError.runtime("request failed")
        }
        guard let result = response.result,
              let sessionID = result.string("sessionID"),
              let isScoped = result.bool("isScoped") else {
            throw ToasttyCLIError.runtime("missing session scope result")
        }
        guard isScoped else {
            return "\(sessionID): unrestricted"
        }
        let workspaceIDs = result.stringArray("workspaceIDs")
        let explicitScope = workspaceIDs.isEmpty
            ? "own workspace only"
            : workspaceIDs.joined(separator: ",")
        let effectiveWorkspaceIDs: [String]
        if case .array(let values)? = result["effectiveWorkspaceIDs"] {
            effectiveWorkspaceIDs = values.compactMap { value in
                guard case .string(let string) = value else { return nil }
                return string
            }
        } else {
            effectiveWorkspaceIDs = []
        }
        if effectiveWorkspaceIDs.isEmpty {
            return "\(sessionID): workspace-scoped \(explicitScope)"
        }
        return "\(sessionID): workspace-scoped \(explicitScope) (effective: \(effectiveWorkspaceIDs.joined(separator: ",")))"
    }

    private static func decodeAutomationResult<T: Decodable>(_ response: AutomationResponseEnvelope) throws -> T {
        guard let result = response.result else {
            throw ToasttyCLIError.runtime("missing response result")
        }
        let data = try JSONEncoder().encode(result)
        return try JSONDecoder().decode(T.self, from: data)
    }

    private static func runSessionIngestAgentEvent(
        options: CLIOptions,
        source: AgentEventSource,
        sessionID: String,
        panelID: UUID?,
        respondToQuestions: Bool
    ) throws -> Int32 {
        let payload = try readAgentEventPayload(source: source)
        let questionResult: ClaudeQuestionHookRunner.Result
        if respondToQuestions && source == .claudeHooks {
            questionResult = ClaudeQuestionHookRunner(
                send: ClaudeQuestionHookRunner.socketTransport(socketPath: options.socketPath)
            ).run(payload: payload, sessionID: sessionID, panelID: panelID)
        } else {
            questionResult = .init()
        }
        if questionResult.suppressTelemetry {
            if let response = questionResult.providerResponse { try writeStdout(response) }
            return 0
        }
        let eventSummary = ingestEventSummary(source: source, payload: payload)
        let commands: [CLICommand]
        do {
            commands = try AgentEventIngestor.commands(
                for: source,
                sessionID: sessionID,
                panelID: panelID,
                payload: payload
            )
        } catch {
            throw ToasttyCLIError.runtime(
                "failed to parse \(source.rawValue) event for session \(sessionID) panel \(panelID?.uuidString ?? "<none>"): \(eventSummary): \(error.localizedDescription)"
            )
        }

        if let request = try ingestRequest(for: commands) {
            let response = try ToasttySocketClient(socketPath: options.socketPath).send(request)
            if response.ok == false {
                if let error = response.error {
                    throw ToasttyCLIError.runtime(
                        "failed to process \(source.rawValue) event for session \(sessionID) panel \(panelID?.uuidString ?? "<none>"): \(eventSummary): \(error.code): \(error.message)"
                    )
                }
                throw ToasttyCLIError.runtime(
                    "failed to process \(source.rawValue) event for session \(sessionID) panel \(panelID?.uuidString ?? "<none>"): \(eventSummary): request failed"
                )
            }
        }

        // Hook response mode reserves stdout exclusively for provider JSON.
        if respondToQuestions && source == .claudeHooks { return 0 }

        let result = SessionIngestResult(processedCount: commands.count)
        if options.jsonOutput {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            guard let string = String(data: try encoder.encode(result), encoding: .utf8) else {
                throw ToasttyCLIError.runtime("failed to encode response")
            }
            try writeStdout(string)
        } else {
            try writeStdout("processed \(result.processedCount) updates")
        }

        return 0
    }

    /// The one socket request for all the updates of one agent hook event.
    /// Separate requests can lose updates: each waits for its own response,
    /// and the CLI stops at the first timeout. A Claude Stop once delivered
    /// its Ready status but not its turn end, so the conversation stayed
    /// "working" after the turn had ended.
    static func ingestRequest(for commands: [CLICommand]) throws -> AutomationEventEnvelope? {
        let events = commands.map { $0.makeEventEnvelope() }
        guard events.count > 1 else { return events.first }
        return try AutomationEventEnvelope.batch(events, requestID: UUID().uuidString)
    }

    /// Cursor and Grok own their hook producers, so read no more than the parser's limit
    /// plus one sentinel byte. This preserves a precise oversized-payload
    /// error without buffering an unbounded provider payload in the short-lived
    /// hook process. Existing provider adapters retain their current input
    /// behavior until their separate contracts adopt the same boundary.
    private static func readAgentEventPayload(source: AgentEventSource) throws -> Data {
        let maximumPayloadByteCount: Int
        switch source {
        case .cursorHooks:
            maximumPayloadByteCount = CursorHookEventParser.maximumPayloadByteCount
        case .grokHooks:
            maximumPayloadByteCount = GrokHookEventParser.maximumPayloadByteCount
        case .antigravityHooks, .antigravityTitle:
            maximumPayloadByteCount = AntigravityTaskEventParser.maximumPayloadByteCount
        default:
            return FileHandle.standardInput.readDataToEndOfFile()
        }

        let maximumReadCount = maximumPayloadByteCount + 1
        var payload = Data()
        while payload.count < maximumReadCount {
            let remainingCount = maximumReadCount - payload.count
            guard let chunk = try FileHandle.standardInput.read(
                upToCount: min(8 * 1024, remainingCount)
            ), chunk.isEmpty == false else {
                break
            }
            payload.append(chunk)
        }
        if payload.count > maximumPayloadByteCount {
            // Providers write hook JSON to this process over a pipe. Drain
            // excess bytes without retaining them so the provider never sees
            // EPIPE merely because Toastty rejected an oversized observation.
            while let chunk = try FileHandle.standardInput.read(upToCount: 8 * 1024),
                  chunk.isEmpty == false {}
        }
        return payload
    }

    private static func runManagedAgentPrepareCommand(
        options: CLIOptions,
        request: ManagedAgentLaunchRequest,
        callerSessionID: String?
    ) throws -> Int32 {
        let preparation = try ManagedAgentLaunchSocketClient.prepareManagedLaunch(
            request,
            socketPath: options.socketPath,
            callerSessionID: callerSessionID
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let payload: Data
        switch preparation.kind {
        case .plan:
            guard let plan = preparation.plan else {
                throw ToasttyCLIError.runtime("managed launch preparation did not include a plan")
            }
            payload = try encoder.encode(plan)
        case .preflightRequired:
            payload = try encoder.encode(preparation)
        }
        guard let string = String(data: payload, encoding: .utf8) else {
            throw ToasttyCLIError.runtime("failed to encode managed launch preparation")
        }
        try writeStdout(string)
        return 0
    }

    private static func runManagedAgentPreflightDecisionCommand(
        options: CLIOptions,
        token: String,
        callerSessionID: String?
    ) throws -> Int32 {
        let decision = try ManagedAgentLaunchSocketClient.managedLaunchPreflightDecision(
            token: token,
            socketPath: options.socketPath,
            callerSessionID: callerSessionID
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let string = String(data: try encoder.encode(decision), encoding: .utf8) else {
            throw ToasttyCLIError.runtime("failed to encode managed launch preflight decision")
        }
        try writeStdout(string)
        return 0
    }

    private static func ingestEventSummary(source: AgentEventSource, payload: Data) -> String {
        guard payload.isEmpty == false else {
            return "payload=empty"
        }

        guard let object = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any] else {
            return "payload_bytes=\(payload.count) payload=parse_failed"
        }

        switch source {
        case .claudeHooks:
            var components = ["hook_event_name=\(normalizedEventField(object["hook_event_name"]) ?? "unknown")"]
            if let notificationType = normalizedEventField(object["notification_type"]) {
                components.append("notification_type=\(notificationType)")
            }
            if let toolName = normalizedEventField(object["tool_name"]) {
                components.append("tool_name=\(toolName)")
            }
            return components.joined(separator: " ")

        case .codexHooks:
            var components = ["hook_event_name=\(normalizedEventField(object["hook_event_name"]) ?? "unknown")"]
            if let permissionMode = normalizedEventField(object["permission_mode"]) {
                components.append("permission_mode=\(permissionMode)")
            }
            if let toolName = normalizedEventField(object["tool_name"]) {
                components.append("tool_name=\(toolName)")
            }
            return components.joined(separator: " ")

        case .codexNotify:
            return "type=\(normalizedEventField(object["type"]) ?? "unknown")"

        case .cursorHooks:
            var components = ["hook_event_name=\(normalizedEventField(object["hook_event_name"]) ?? "unknown")"]
            for (label, key) in [
                ("tool_name", "tool_name"),
                ("status", "status"),
                ("reason", "reason"),
                ("failure_type", "failure_type"),
            ] {
                if let value = normalizedEventField(object[key]) {
                    components.append("\(label)=\(value)")
                }
            }
            return components.joined(separator: " ")

        case .grokHooks:
            // Use only recognized metadata in errors. Raw prompts, tools and
            // provider failure messages never enter CLI diagnostics.
            let kind = (object["hookEventName"] as? String).flatMap(GrokHookEvent.Kind.init(rawValue:))
            return "hook_event_name=\(kind?.rawValue ?? "unknown") payload_bytes=\(payload.count)"

        case .antigravityHooks, .antigravityTitle:
            return "payload_bytes=\(payload.count)"

        case .mimocodePlugin, .opencodePlugin:
            let event = (object["event"] as? [String: Any]) ?? object
            return "type=\(normalizedEventField(event["type"]) ?? "unknown")"

        case .piExtension:
            var components = ["event=\(normalizedEventField(object["event"]) ?? "unknown")"]
            if let toolName = normalizedEventField(object["toolName"]) {
                components.append("tool_name=\(toolName)")
            }
            return components.joined(separator: " ")
        }
    }

    private static func normalizedEventField(_ value: Any?) -> String? {
        guard let string = value as? String else { return nil }
        let collapsed = string
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { $0.isEmpty == false }
            .joined(separator: " ")
        return collapsed.isEmpty ? nil : collapsed
    }
}

private struct SessionIngestResult: Codable, Equatable {
    let processedCount: Int
}

private struct ParsedCommandArguments {
    var positionals: [String] = []
    private var optionValues: [String: [String]] = [:]
    private var flags: Set<String> = []

    mutating func recordValue(_ value: String, for flag: String) {
        optionValues[flag, default: []].append(value)
    }

    mutating func recordFlag(_ flag: String) {
        flags.insert(flag)
    }

    func singleValue(_ flag: String) -> String? {
        optionValues[flag]?.last
    }

    func values(_ flag: String) -> [String] {
        optionValues[flag] ?? []
    }

    func hasFlag(_ flag: String) -> Bool {
        flags.contains(flag)
    }
}

private struct ResolvedArgumentValue {
    let value: String
    let source: String

    var nonEmptyValue: String? {
        value.isEmpty ? nil : value
    }
}

private extension String {
    func applyingNewline() -> String {
        hasSuffix("\n") ? self : self + "\n"
    }
}
