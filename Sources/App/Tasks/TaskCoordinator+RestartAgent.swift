import CoreState
import Foundation
import RemoteProtocol

extension TaskCoordinator {
    func rememberRestoredTaskConversations() {
        let state = store.state
        records.updateEach { record in
            guard let target = restartTarget(of: record),
                  record.operation.savedConversation?.panelID != target.panelID,
                  let workspace = state.workspacesByID[target.workspaceID], workspace.taskID == record.id,
                  case .terminal(let terminal)? = workspace.panelState(for: target.panelID),
                  let resume = terminal.resumeRecord else { return }
            record.operation.savedConversation = .init(panelID: target.panelID, resume: resume)
        }
    }

    func rememberTaskConversation(panelID: UUID, state: AppState) {
        guard let workspace = state.workspaceSelection(containingPanelID: panelID)?.workspace,
              let taskID = workspace.taskID, let record = records.record(id: taskID),
              restartTarget(of: record)?.panelID == panelID,
              case .terminal(let terminal)? = workspace.panelState(for: panelID),
              let resume = terminal.resumeRecord else { return }
        // Captures can repeat throughout a turn. Save only when the
        // identity, location or scope changes.
        if let saved = record.operation.savedConversation, saved.panelID == panelID,
           saved.resume.agent == resume.agent, saved.resume.nativeSessionID == resume.nativeSessionID,
           saved.resume.sessionFilePath == resume.sessionFilePath, saved.resume.cwd == resume.cwd,
           saved.resume.scopedWorkspaceIDs == resume.scopedWorkspaceIDs { return }
        saveOrDefer(taskID: taskID) { $0.operation.savedConversation = .init(panelID: panelID, resume: resume) }
    }

    /// A task's worktree continuation takes precedence over its original
    /// panel, even if both panels still exist.
    private func restartTarget(of record: TaskRecord) -> TaskOperation.TaskSpace? {
        if let moved = record.operation.worktreeSession, moved.sessionID != nil {
            return .init(workspaceID: moved.workspaceID, panelID: moved.panelID)
        }
        return record.operation.taskSpace
    }

    func restartAgent(taskID: UUID, legacyConversationID: UUID?) async throws -> AgentLaunchResult {
        guard restartingTaskIDs.insert(taskID).inserted else {
            throw TaskError("This task's agent is already restarting.")
        }
        defer { restartingTaskIDs.remove(taskID) }
        let (record, target, workspace) = try stoppedAgentTarget(taskID: taskID)
        guard let launcher else { throw TaskError("The agent launcher is unavailable.") }
        let panel = workspace.panelState(for: target.panelID)
        let terminal: TerminalPanelState?
        if case .terminal(let existing)? = panel {
            terminal = existing
        } else {
            guard store.state.workspaceSelection(containingPanelID: target.panelID) == nil else {
                throw TaskError("The original task terminal is no longer in the task space.")
            }
            terminal = nil
        }
        let saved = record.operation.savedConversation.flatMap { $0.panelID == target.panelID ? $0.resume : nil }
        var conversation = terminal?.resumeRecord ?? saved
        let usesLegacyLookup = conversation == nil && legacyConversationID != nil
        if let legacyConversationID {
            if let conversation {
                guard UUID(uuidString: conversation.nativeSessionID) == legacyConversationID else {
                    throw TaskError("The supplied conversation ID differs from this task's saved conversation.")
                }
            } else {
                guard let agentName = record.resolved?.agent, let agent = AgentKind(rawValue: agentName),
                      let cwd = terminal?.launchWorkingDirectory ?? record.worktree?.path ?? record.projectRoot else {
                    throw TaskError("This task has no saved agent and working directory for the supplied conversation.")
                }
                try checkLegacyConversationOwner(agent: agent, nativeID: legacyConversationID, taskID: taskID)
                let scanner = ManagedAgentNativeSessionFileScanner()
                conversation = await scanner.savedTaskConversation(agent: agent, id: legacyConversationID, cwd: cwd)
                conversation?.scopedWorkspaceIDs = record.creatorScope.map { $0.union([target.workspaceID]) }
            }
        }
        guard let conversation else {
            throw TaskError("This task has no saved conversation to resume.")
        }
        if usesLegacyLookup, let legacyConversationID {
            try checkLegacyConversationOwner(agent: conversation.agent, nativeID: legacyConversationID, taskID: taskID)
        }
        try checkRestartConversation(conversation, target: target)
        let conversationKey = "\(conversation.agent.rawValue):\(conversation.nativeSessionID.lowercased())"
        guard restartingTaskConversations.insert(conversationKey).inserted else {
            throw TaskError("Toastty is already resuming this conversation.")
        }
        defer { restartingTaskConversations.remove(conversationKey) }
        let (_, currentTarget, currentWorkspace) = try stoppedAgentTarget(taskID: taskID)
        guard currentTarget == target, currentWorkspace.panelState(for: target.panelID) == panel else {
            throw TaskError("The task terminal changed while Toastty was finding its conversation. Run the command again.")
        }
        if terminal == nil {
            guard store.send(.createBackgroundTerminalTab(
                workspaceID: target.workspaceID, tabID: UUID(), panelID: target.panelID, terminalCWD: conversation.cwd
            )) else { throw TaskError("Toastty could not open a terminal in the task space.") }
            flushLayout()
        }
        let settings = record.resolved.flatMap { $0.agent == conversation.agent.rawValue ? $0 : nil }
        let result: AgentLaunchResult
        do {
            result = try await Self.launchWhenTerminalIsReady(timeout: terminalReadinessTimeout) {
                try await launcher.resumeTask(
                    workspaceID: target.workspaceID, panelID: target.panelID, conversation: conversation,
                    model: settings?.model, reasoningEffort: settings?.effort,
                    beforeDispatch: {
                        try Task.checkCancellation()
                        let (_, current, workspace) = try self.stoppedAgentTarget(taskID: taskID)
                        guard current == target, case .terminal(let terminal)? = workspace.panelState(for: target.panelID),
                              terminal.resumeRecord.map({ $0 == conversation }) ?? true else {
                            throw TaskError("The task terminal or its conversation changed. Run the command again.")
                        }
                        try self.checkRestartConversation(conversation, target: target)
                        if usesLegacyLookup, let legacyConversationID {
                            try self.checkLegacyConversationOwner(
                                agent: conversation.agent, nativeID: legacyConversationID, taskID: taskID
                            )
                        }
                    }
                )
            }
        } catch AgentLaunchError.panelBusy, AgentLaunchError.terminalUnavailable {
            throw TaskError("The task terminal is busy or its shell prompt is unavailable. Check it for a running agent.")
        } catch AgentLaunchError.commandDeliveryUncertain {
            throw TaskError("Toastty could not confirm that the resume command reached the shell. Check the terminal before trying again.")
        } catch let error as AgentLaunchError {
            throw TaskError("Toastty could not resume the conversation: \(error.localizedDescription)")
        }
        saveOrDefer(taskID: taskID) {
            if $0.operation.worktreeSession?.panelID == target.panelID {
                $0.operation.worktreeSession?.sessionID = result.sessionID
            } else {
                $0.operation.agentLaunch = .init(
                    sessionID: result.sessionID, at: now(),
                    forkConversationID: $0.operation.agentLaunch?.forkConversationID
                )
            }
            $0.operation.savedConversation = .init(panelID: target.panelID, resume: conversation)
        }
        return result
    }

    private func stoppedAgentTarget(taskID: UUID) throws -> (TaskRecord, TaskOperation.TaskSpace, WorkspaceState) {
        guard let record = records.record(id: taskID) else {
            throw TaskError("No task has ID \(taskID.uuidString).")
        }
        guard record.setup == .started, setupAttempts[taskID] == nil, startWorkAttempts[taskID] == nil else {
            throw TaskError("This task must finish setup or its move into a worktree before it can restart an agent.")
        }
        if let reason = finishedReason(record) {
            throw TaskError("Toastty cannot restart the agent because \(reason).")
        }
        guard let target = restartTarget(of: record),
              let workspace = store.state.workspacesByID[target.workspaceID], workspace.taskID == taskID else {
            throw TaskError("This task's task space is closed or missing.")
        }
        guard sessions != nil else { throw TaskError("Toastty cannot check for a running agent.") }
        guard liveAgentSession(of: record) == nil,
              recoveringFableTaskPanels[taskID] == nil else {
            throw TaskError("This task already has a running or recovering agent.")
        }
        return (record, target, workspace)
    }

    private func checkRestartConversation(_ conversation: ManagedAgentResumeRecord, target: TaskOperation.TaskSpace) throws {
        guard !conversation.nativeSessionID.isEmpty,
              ManagedAgentResumeResolver.resumeArguments(for: conversation) != nil else {
            throw TaskError("Toastty cannot resume the saved conversation for \(conversation.agent.displayName).")
        }
        guard fileManager.isReadableFile(atPath: conversation.sessionFilePath), !isDirectory(conversation.sessionFilePath) else {
            throw TaskError("The saved conversation file is missing or unreadable.")
        }
        guard isDirectory(conversation.cwd) else {
            throw TaskError("The saved conversation's working directory is missing: \(conversation.cwd).")
        }
        if let owner = store.state.panelIDOwningManagedAgentResumeRecord(
            agent: conversation.agent, nativeSessionID: conversation.nativeSessionID
        ), owner != target.panelID {
            throw TaskError("The saved conversation already belongs to another terminal.")
        }
    }

    private func checkLegacyConversationOwner(agent: AgentKind, nativeID: UUID, taskID: UUID) throws {
        guard !records.records.contains(where: { record in
            guard record.id != taskID, let resume = record.operation.savedConversation?.resume else { return false }
            return resume.agent == agent && UUID(uuidString: resume.nativeSessionID) == nativeID
        }) else {
            throw TaskError("The supplied conversation already belongs to another task.")
        }
    }
}
