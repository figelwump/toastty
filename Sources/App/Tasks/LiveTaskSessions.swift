import Combine
import CoreState
import RemoteProtocol
import Foundation

/// The live sessions behind `TaskSessionProviding`: the session registry,
/// local and phone input, and the pane close that a moved session uses.
@MainActor
final class LiveTaskSessions: TaskSessionProviding {
    private weak var sessionRuntimeStore: SessionRuntimeStore?
    private let closeController: SessionCloseController
    private weak var exitController: SessionExitController?
    private let sendText: @MainActor (_ text: String, _ panelID: UUID) -> Bool
    /// Types a message and reports whether it was submitted, so a caller
    /// never types it twice after a Return that may not have gone through.
    private let deliverText: @MainActor (_ text: String, _ panelID: UUID) -> TerminalInputDeliveryResult
    /// Whether Claude Code shows one of its own dialogs in the panel, such
    /// as the compact offer. It reports no interaction for them, and Return
    /// picks a choice there.
    private let claudeHasNativeDialog: @MainActor (_ panelID: UUID) -> Bool
    private let replyReader = TaskAgentReplyReader()
    /// Types for `deliverSteering`.
    private(set) lazy var steerSender = TaskSteerSender { [weak self] panelID in
        guard let self, let session = self.activeSession(panelID: panelID) else { return nil }
        return TaskSteerAgentView(
            sessionID: session.sessionID,
            state: session.isStartingRestore ? .starting : TaskAgentState(statusKind: session.status?.kind),
            latestTurnStartedAt: session.latestTurnStartedAt,
            userTypedAt: self.sessionRuntimeStore?.lastPromptInputAt(panelID: panelID),
            showsDialog: session.agent == .claude && self.claudeHasNativeDialog(panelID)
        )
    }
    /// Ends the follow of a panel whose agent ended.
    private var endedAgentObservation: AnyCancellable?
    /// The conversations of the agents' panels, for checked sends and watches.
    weak var conversationAccess: (any LocalConversationAccess)? {
        get { steerSender.access }
        set { steerSender.access = newValue }
    }

    init(
        sessionRuntimeStore: SessionRuntimeStore,
        closeController: SessionCloseController,
        exitController: SessionExitController?,
        sendText: @escaping @MainActor (String, UUID) -> Bool,
        deliverText: (@MainActor (String, UUID) -> TerminalInputDeliveryResult)? = nil,
        claudeHasNativeDialog: @escaping @MainActor (UUID) -> Bool = { _ in false }
    ) {
        self.sessionRuntimeStore = sessionRuntimeStore
        self.closeController = closeController
        self.exitController = exitController
        self.sendText = sendText
        self.deliverText = deliverText ?? { text, panelID in sendText(text, panelID) ? .delivered : .unavailable }
        self.claudeHasNativeDialog = claudeHasNativeDialog
        endedAgentObservation = sessionRuntimeStore.$sessionRegistry
            .debounce(for: .seconds(1), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.steerSender.releasePanels { self.activeSession(panelID: $0) == nil }
            }
    }

    func session(_ sessionID: String) -> TaskSessionInfo? {
        guard let sessionRuntimeStore,
              let record = sessionRuntimeStore.sessionRegistry.sessionsByID[sessionID] else { return nil }
        // Only a binding confirmed for this session in this panel names its
        // conversation.
        let binding = sessionRuntimeStore.nativeSessionBindingConfirmation(for: sessionID)
            .flatMap { $0.agent == record.agent && $0.panelID == record.panelID ? $0 : nil }
        return TaskSessionInfo(
            sessionID: record.sessionID,
            agent: record.agent,
            panelID: record.panelID,
            workspaceID: record.workspaceID,
            cwd: record.cwd,
            isActive: sessionRuntimeStore.sessionRegistry.activeSession(sessionID: sessionID) != nil,
            isStartingRestore: record.isStartingRestore,
            isInTurn: [.working, .needsApproval].contains(record.status?.kind),
            hasBackgroundWork: record.backgroundActivitiesByID.isEmpty == false
                || record.pendingBackgroundTaskCount > 0
                || (sessionRuntimeStore.panelStatus(for: record.panelID)?.projection ?? .none) != .none,
            nativeConversationID: binding?.nativeSessionID,
            observedResumeConversationID: sessionRuntimeStore.observedResumeConversationBySessionID[sessionID],
            title: record.displayTitleOverride ?? record.providerSessionName,
            status: record.status,
            statusUpdatedAt: record.statusUpdatedAt,
            stateChangedAt: record.stateChangedAt ?? record.startedAt,
            lastTurnEndedAt: record.lastTurnEndedAt,
            turnStartedAt: record.turnStartedAt,
            transcriptPath: binding.flatMap { $0.sessionFilePath.isEmpty ? nil : $0.sessionFilePath },
            latestTurnStartedAt: record.turnStartedAt
                ?? record.lastTurnEndedAt?.addingTimeInterval(-(record.lastTurnDuration ?? 0))
                ?? record.startedAt,
            repoRoot: record.repoRoot,
            startedAt: record.startedAt
        )
    }

    func activeSession(panelID: UUID) -> TaskSessionInfo? {
        guard let sessionID = sessionRuntimeStore?.sessionRegistry.activeSession(for: panelID)?.sessionID else { return nil }
        return session(sessionID)
    }

    func activeSessions(workspaceID: UUID) -> [TaskSessionInfo] {
        guard let registry = sessionRuntimeStore?.sessionRegistry else { return [] }
        return registry.sessionsByID.values
            .filter { $0.workspaceID == workspaceID && $0.agent != .processWatch && registry.activeSession(sessionID: $0.sessionID) != nil }
            .compactMap { session($0.sessionID) }
    }

    func deliver(_ text: String, panelID: UUID) -> TerminalInputDeliveryResult {
        guard sessionRuntimeStore?.isStartingRestoredSession(panelID: panelID) != true else { return .unavailable }
        return deliverText(text, panelID)
    }

    func canUsePrompt(in session: TaskSessionInfo) -> Bool {
        guard !session.isStartingRestore else { return false }
        guard sessionRuntimeStore?.awaitsResumePromptStabilization(sessionID: session.sessionID) == true else { return true }
        // Follow the resumed terminal even when Remote Access is off. Its
        // first prompt uses the same settling check as a Coordinator resume.
        steerSender.follow(panelID: session.panelID)
        return false
    }

    func deliverSteering(
        _ text: String, panelID: UUID, didSubmit: @MainActor (TaskSteerDelivery) -> Void = { _ in },
        mayType: @escaping @MainActor (TaskSteerTarget) -> Bool
    ) async -> Result<TaskSteerDelivery, TaskSteerFailure> {
        steerSender.releasePanels { activeSession(panelID: $0) == nil }
        return await steerSender.send(text, panelID: panelID, didSubmit: didSubmit, mayType: mayType)
    }

    func lastSteerTypedAt(panelID: UUID) -> Date? {
        steerSender.lastTypedAt(panelID: panelID)
    }

    func lastReply(sessionID: String) -> TaskAgentReply? {
        guard let info = session(sessionID) else { return nil }
        if let path = info.transcriptPath {
            return replyReader.lastReply(agent: info.agent, transcriptPath: path)
        }
        // Agents without a transcript file publish their history through
        // Toastty's extension instead.
        guard let feed = sessionRuntimeStore?.providerConversationFeed(managedSessionID: sessionID) else { return nil }
        return TaskAgentReplyReader.lastReply(in: feed.observations)
    }

    func lastOutputAt(sessionID: String) -> Date? {
        guard let info = session(sessionID) else { return nil }
        if let path = info.transcriptPath {
            return (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
        }
        return sessionRuntimeStore?.providerConversationFeed(managedSessionID: sessionID)?
            .observations.map(\.timestamp).max()
    }

    func lastUserInputAt(panelID: UUID) -> Date? {
        [
            sessionRuntimeStore?.lastUserInputAt(panelID: panelID),
            exitController?.remoteInputProbe?.lastRemoteUserInputAt(panelID: panelID),
        ].compactMap { $0 }.max()
    }

    func lastPromptInputAt(panelID: UUID) -> Date? {
        let probe = exitController?.remoteInputProbe
        return [
            sessionRuntimeStore?.lastPromptInputAt(panelID: panelID),
            probe?.lastRemoteUserInputAt(panelID: panelID),
            probe?.lastUnconfirmedRemoteDeliveryAt(panelID: panelID),
        ].compactMap { $0 }.max()
    }

    func localPromptDraft(in session: TaskSessionInfo) -> TaskLocalPromptDraft? {
        let panelID = session.panelID
        let turnStart = session.latestTurnStartedAt ?? .distantPast
        let probe = exitController?.remoteInputProbe
        guard let typedAt = sessionRuntimeStore?.lastPromptInputAt(panelID: panelID), typedAt > turnStart,
              (probe?.lastRemoteUserInputAt(panelID: panelID) ?? .distantPast) <= turnStart,
              (probe?.lastUnconfirmedRemoteDeliveryAt(panelID: panelID) ?? .distantPast) <= turnStart else {
            return nil
        }
        let epoch: RemoteInputEpoch?
        if case .localDraft(let draftEpoch)? = conversationAccess?.inputAvailability(
            panelID: panelID, sessionID: session.sessionID
        ) {
            epoch = draftEpoch
        } else {
            epoch = nil
        }
        return TaskLocalPromptDraft(
            typedAt: typedAt,
            lastTerminalInputAt: sessionRuntimeStore?.lastLocalInputAt(panelID: panelID),
            epoch: epoch
        )
    }

    func promptView(in session: TaskSessionInfo) -> TaskPromptView {
        var view = TaskPromptView()
        if session.agent == .claude, claudeHasNativeDialog(session.panelID) {
            view.showsInteraction = true
        }
        switch conversationAccess?.inputAvailability(panelID: session.panelID, sessionID: session.sessionID) {
        case .pendingInteraction?:
            view.showsInteraction = true
        case .openPrompt?:
            view.openPromptFollowedSince = conversationAccess?.followedSince(panelID: session.panelID)
        default:
            // A local draft, which Toastty's own typing also marks, or no
            // open prompt: the typing times decide.
            break
        }
        return view
    }

    /// The effective scope: an empty explicit scope still allows the
    /// session's own workspace.
    func scope(sessionID: String) -> Set<UUID>? {
        guard let sessionRuntimeStore, sessionRuntimeStore.sessionRegistry.activeSession(sessionID: sessionID) != nil else { return nil }
        return sessionRuntimeStore.effectiveWorkspaceScope(sessionID: sessionID)
    }

    func hasInput(panelID: UUID, since date: Date) -> Bool {
        if let typedAt = sessionRuntimeStore?.lastLocalInputAt(panelID: panelID), typedAt > date {
            return true
        }
        return exitController?.remoteInputProbe?.hasRemoteInput(panelID: panelID, since: date) == true
    }

    func closeMovedSessionPane(panelID: UUID, agent: AgentKind) -> TaskOperation.SourceOutcome {
        switch closeController.closeMovedSessionPane(panelID: panelID) {
        case .closed:
            return .closed
        case .workspaceCloseConfirmationRequired:
            // The pane is its workspace's last: end the agent and keep the
            // shell, so the workspace stays as it was before the agent ran.
            guard let exitCommand = SessionExitController.nativeExitCommand(for: agent),
                  sendText(exitCommand, panelID) else {
                return .kept(reason: "This was its workspace's last pane, so it stays open.")
            }
            return .exited
        case .unsavedDocument(let name):
            return .kept(reason: "Its tab has unsaved changes in \(name ?? "a document").")
        case .confirmationRequired, .notFound, .failed:
            return .kept(reason: "Toastty could not close it.")
        }
    }
}
