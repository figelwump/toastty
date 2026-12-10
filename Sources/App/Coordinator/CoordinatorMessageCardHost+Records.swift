import ConversationUI
import CoreState
import Foundation
import RemoteProtocol

/// The desktop side of the coordinator's cards in its chat: each task that
/// a card names, as Toastty shows it to a paired phone, and the checks that
/// a click on a card passes before it runs.
///
/// A card draws from the same task summary that a phone gets
/// (`RemoteTaskBoardProjection.summary`), so its main button is the task's
/// own: the top bar's Merge or Complete Task on a review card, and the
/// task menu's Retry, Clean Up or Archive on a stopped card. The Mac, Linux
/// and the phone draw the same card. Only the desktop shows a task's
/// terminal: a stopped card's Show Terminal. What a click opens or runs is
/// each desktop's own (`CoordinatorMessageCardHost.swift` on the Mac).
@MainActor
enum CoordinatorMessageCardHost {
    /// The cards draw the tasks in `taskIDs`. Those in `askingTaskIDs` are
    /// the tasks of every card in the conversation that can ask the user for
    /// something: only an unfinished one can still wait.
    static func summaries(
        taskIDs: Set<UUID>,
        askingTaskIDs: Set<UUID> = [],
        items: [TaskBoardItem],
        board: TaskBoardStore,
        store: AppStore,
        sessionRuntimeStore: SessionRuntimeStore
    ) -> [UUID: RemoteTaskSummary] {
        guard !taskIDs.isEmpty || !askingTaskIDs.isEmpty else { return [:] }
        let context = projectionContext(board: board, store: store, sessionRuntimeStore: sessionRuntimeStore)
        var tasks: [UUID: RemoteTaskSummary] = [:]
        for item in items {
            guard case .task(let taskID) = item.id,
                  taskIDs.contains(taskID) || (askingTaskIDs.contains(taskID) && !isFinished(item))
            else { continue }
            tasks[taskID] = RemoteTaskBoardProjection.summary(item, context: context)
        }
        return tasks
    }

    /// No card of a finished task waits for the user.
    static func isFinished(_ item: TaskBoardItem) -> Bool {
        switch item.stage.group {
        case .toShip, .done, .archived: true
        default: false
        }
    }

    /// A stopped card's Show Terminal. While the task's record, read again
    /// now, still waits in a terminal, the terminal of the session that
    /// made it stop opens with the keyboard (`showTerminalPanel`), beside
    /// the chat. Otherwise the task's space opens, as a click on its chip
    /// does.
    static func showTerminal(
        of shown: RemoteTaskSummary,
        board: TaskBoardStore,
        store: AppStore,
        sessionRuntimeStore: SessionRuntimeStore,
        openTaskSpace: (UUID) -> Void,
        showTerminalPanel: (UUID) -> Bool
    ) {
        guard let current = currentSummary(of: shown.id, board: board, store: store, sessionRuntimeStore: sessionRuntimeStore),
              let workspaceID = current.taskSpaceWorkspaceID,
              store.state.workspacesByID[workspaceID] != nil else { return }
        ToasttyLog.info("Showing a stopped task's terminal from a card in the coordinator chat", category: .tasks, metadata: [
            "task_id": shown.id.uuidString,
            "attention": current.attention?.rawValue ?? "none",
        ])
        if current.group == .needsYou, let attention = current.attention, attention.waitsInTerminal,
           let panelID = stoppedPanel(
               attention,
               statuses: sessionRuntimeStore.workspaceStatuses(for: workspaceID),
               unstartedSessionIDs: sessionRuntimeStore.sessionIDsWithUnstartedFirstPrompt
           ),
           showTerminalPanel(panelID) {
            return
        }
        openTaskSpace(workspaceID)
    }

    /// The terminal of the task space's session that made the task stop, as
    /// `TaskBoard` reads the stop from any of its sessions: one that waits
    /// for an approval, one with an error, or one whose first prompt never
    /// began.
    static func stoppedPanel(
        _ attention: RemoteTaskAttention,
        statuses: [WorkspaceSessionStatus],
        unstartedSessionIDs: Set<String>
    ) -> UUID? {
        switch attention {
        case .agentNeedsInput: statuses.first { $0.status.kind == .needsApproval }?.panelID
        case .agentError: statuses.first { $0.status.kind == .error }?.panelID
        case .startWaitsInTerminal: statuses.first { unstartedSessionIDs.contains($0.sessionID) }?.panelID
        case .pickWorkspace, .setupFailed, .moveFailed, .taskSpaceClosed, .awaitingReply, .review, .readyForReview,
             .agentFinished, .cleanupStopped: nil
        }
    }

    /// Send answers on a question card: the task's coordinator checks that
    /// the task still waits for the card's question, saves the answers and
    /// types them into the task's agent. Returns why it refused, which the
    /// card shows: when the task no longer waits, the card closes at its
    /// next drawing, and the note says why in the meantime.
    static func answer(_ request: ToasttyQuestionCardAnswerRequest, coordinator: TaskCoordinator) -> String? {
        do {
            try coordinator.answerQuestion(
                taskID: request.task.id, requestID: request.requestID, cardID: request.cardID, answers: request.answers
            )
            return nil
        } catch {
            ToasttyLog.info("Refused a question card's answers", category: .tasks, metadata: [
                "task_id": request.task.id.uuidString,
                "request_id": request.requestID.uuidString,
                "reason": error.localizedDescription,
            ])
            return "Not sent. \(error.localizedDescription)"
        }
    }

    /// The title of the alert that says why a card's click ran nothing.
    static func refusalTitle(_ item: RemoteTaskActionItem, shown: RemoteTaskSummary) -> String {
        switch item.action {
        case .markDone: "Unable to Complete Task"
        case .retry: "Unable to Retry"
        case .cleanUp: "Unable to Clean Up"
        case .archive: "Unable to Archive"
        default: shown.pullRequest.map { "Unable to Merge PR #\($0.number)" } ?? "Unable to Merge"
        }
    }

    enum ActionCheck: Equatable {
        /// Run the Merge button of this task space.
        case merge(workspaceID: UUID)
        /// Run the task's Complete Task.
        case complete(taskID: UUID)
        /// Run the task's own action for its stop: Retry, Clean Up or
        /// Archive.
        case stopped(RemoteTaskAction, taskID: UUID)
        case refuse(String)
    }

    /// Whether the card's main button may run, from the task as the card
    /// showed it and as its record is now: the card's own rule
    /// (`ToasttyMessageCards.mainAction` for a review card,
    /// `ToasttyMessageCards.stoppedAction` for a stopped card, and
    /// `ToasttyMessageCards.replyCardArchive` for Archive Task… on `card`)
    /// must offer the same action now, for the same pull request, as for a
    /// phone's action (`RemoteTaskActionRunner`).
    static func actionCheck(
        _ item: RemoteTaskActionItem,
        shown: RemoteTaskSummary,
        current: RemoteTaskSummary?,
        card: CoordinatorMessageCard? = nil
    ) -> ActionCheck {
        guard let current, current.hasRecord else {
            return .refuse("Toastty no longer has this task.")
        }
        guard current.pullRequest?.number == shown.pullRequest?.number else {
            return .refuse(current.pullRequest.map { "The task's pull request is now PR #\($0.number)." }
                ?? "The task no longer has a pull request.")
        }
        let offered = ToasttyMessageCards.mainAction(for: current)
        switch item.action {
        case .merge:
            guard offered?.action == .merge, let workspaceID = current.taskSpaceWorkspaceID else {
                return .refuse("The task does not offer this merge now: \(current.statusLine)")
            }
            return .merge(workspaceID: workspaceID)
        case .markDone:
            guard offered?.action == .markDone else {
                return .refuse("The task does not offer Complete Task now: \(current.statusLine)")
            }
            return .complete(taskID: current.id)
        case .archive where card != nil:
            // The card's Archive, or its Archive Task… when Reply is its
            // only other button: the clicked card must still show it.
            if let card, let message = ToasttyMessageCards.cardArchiveRefusal(card, current: current, canActOnTasks: true) {
                return .refuse(message)
            }
            return .stopped(.archive, taskID: current.id)
        case .retry, .cleanUp, .archive:
            guard ToasttyMessageCards.stoppedAction(for: current)?.action == item.action else {
                let name = item.title.trimmingCharacters(in: CharacterSet(charactersIn: "…"))
                return .refuse("The task does not offer \(name) now: \(current.statusLine)")
            }
            return .stopped(item.action, taskID: current.id)
        default:
            return .refuse("A card does not run this action.")
        }
    }

    /// The task as its record is now.
    static func currentSummary(
        of taskID: UUID,
        board: TaskBoardStore,
        store: AppStore,
        sessionRuntimeStore: SessionRuntimeStore
    ) -> RemoteTaskSummary? {
        board.items().first { $0.id == .task(taskID) }.map {
            RemoteTaskBoardProjection.summary(
                $0, context: projectionContext(board: board, store: store, sessionRuntimeStore: sessionRuntimeStore)
            )
        }
    }

    /// As `RemoteAccessService` reads the Merge control and the task's
    /// actions for a phone.
    static func projectionContext(
        board: TaskBoardStore,
        store: AppStore,
        sessionRuntimeStore: SessionRuntimeStore
    ) -> RemoteTaskBoardProjection.Context {
        RemoteTaskBoardProjection.Context(
            state: store.state,
            mergeRequest: { [weak sessionRuntimeStore] workspaceID in sessionRuntimeStore?.workspaceMergeRequests[workspaceID] },
            isMergeStarting: { [weak coordinator = board.coordinator] in coordinator?.isMergeStarting(taskID: $0) ?? false }
        )
    }
}
