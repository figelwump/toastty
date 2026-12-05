import ConversationUI
import CoreState
import Foundation
import RemoteProtocol

/// The Mac's side of the coordinator's cards in its chat: each task that a
/// card names, as the Mac shows it to a paired phone, and what the card's
/// main button does.
///
/// A card draws from the same task summary that a phone gets
/// (`RemoteTaskBoardProjection.summary`), so its main button is the task's
/// own: the top bar's Merge or Complete Task on a review card, and the
/// task menu's Retry, Clean Up or Archive on a stopped card. The Mac and
/// the phone draw the same card. Only the Mac shows a task's terminal: a
/// stopped card's Show Terminal.
@MainActor
enum CoordinatorMessageCardHost {
    /// The cards draw the tasks in `taskIDs`. Those in `askingTaskIDs` are
    /// the tasks of every card in the conversation that can ask the user for
    /// something: only an unfinished one can still wait.
    static func cards(
        taskIDs: Set<UUID>,
        askingTaskIDs: Set<UUID> = [],
        items: [TaskBoardItem],
        board: TaskBoardStore,
        store: AppStore,
        sessionRuntimeStore: SessionRuntimeStore,
        openTaskSpace: @escaping @MainActor (UUID) -> Void,
        showTerminalPanel: @escaping @MainActor (UUID) -> Bool,
        openScratchpad: @escaping @MainActor (_ scratchpad: RemoteTaskScratchpad, _ taskID: UUID) -> Void,
        closeScratchpads: @escaping @MainActor (_ taskID: UUID) -> Void
    ) -> ToasttyMessageCards {
        let context = projectionContext(board: board, store: store, sessionRuntimeStore: sessionRuntimeStore)
        var tasks: [UUID: RemoteTaskSummary] = [:]
        if taskIDs.isEmpty == false || askingTaskIDs.isEmpty == false {
            for item in items {
                guard case .task(let taskID) = item.id,
                      taskIDs.contains(taskID) || (askingTaskIDs.contains(taskID) && isFinished(item) == false)
                else { continue }
                tasks[taskID] = RemoteTaskBoardProjection.summary(item, context: context)
            }
        }
        return ToasttyMessageCards(
            tasks: tasks,
            canActOnTasks: true,
            actions: ToasttyMessageCardActions(
                run: { [weak board, weak store, weak sessionRuntimeStore] item, shown, card in
                    guard let board, let store, let sessionRuntimeStore else { return }
                    run(item, shown: shown, card: card, board: board, store: store, sessionRuntimeStore: sessionRuntimeStore,
                        closeScratchpads: closeScratchpads)
                },
                answer: { [weak board] request in
                    guard let coordinator = board?.coordinator else { return "Not sent. Toastty could not reach the task." }
                    return answer(request, coordinator: coordinator)
                },
                showTerminal: { [weak board, weak store, weak sessionRuntimeStore] shown in
                    guard let board, let store, let sessionRuntimeStore else { return }
                    showTerminal(of: shown, board: board, store: store, sessionRuntimeStore: sessionRuntimeStore,
                                 openTaskSpace: openTaskSpace, showTerminalPanel: showTerminalPanel)
                },
                openScratchpad: { scratchpad, shown in openScratchpad(scratchpad, shown.id) }
            )
        )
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

    /// The card's main button, or its Archive Task…: the task's own action,
    /// after the task's record, read again now, still offers that action on
    /// `card` for the pull request that the card showed. The card follows the record, so a
    /// refusal is rare: the record changed between the card's drawing and
    /// the click. Once the task's merge starts, or the task is marked done,
    /// the user is finished with its reports (`closeScratchpads`).
    static func run(
        _ item: RemoteTaskActionItem,
        shown: RemoteTaskSummary,
        card: CoordinatorMessageCard? = nil,
        board: TaskBoardStore,
        store: AppStore,
        sessionRuntimeStore: SessionRuntimeStore,
        confirmComplete: TaskActions.CompleteConfirmation = TaskActions.confirmComplete,
        closeScratchpads: @escaping @MainActor (_ taskID: UUID) -> Void
    ) {
        let current = currentSummary(of: shown.id, board: board, store: store, sessionRuntimeStore: sessionRuntimeStore)
        switch actionCheck(item, shown: shown, current: current, card: card) {
        case .merge(let workspaceID):
            ToasttyLog.info("Merging a task from a review card in the coordinator chat", category: .tasks, metadata: [
                "task_id": shown.id.uuidString,
                "pull_request": shown.pullRequest.map { String($0.number) } ?? "none",
            ])
            WorkspaceMergeController.live(store: store, sessionRuntimeStore: sessionRuntimeStore) { closeScratchpads(shown.id) }
                .requestMerge(workspaceID: workspaceID, mode: store.workspaceMergeMode)
        case .complete(let taskID):
            guard let coordinator = board.coordinator else { return }
            ToasttyLog.info("Completing a task from a review card in the coordinator chat", category: .tasks, metadata: [
                "task_id": taskID.uuidString,
            ])
            // As the top bar's Complete Task: it asks first.
            TaskActions.perform("Unable to Complete Task") {
                var confirmed = false
                // Also when the task is done but its space could not close.
                defer {
                    if confirmed, coordinator.records.record(id: taskID)?.doneAt != nil { closeScratchpads(taskID) }
                }
                try TaskActions.run(.markDone, taskID: taskID, coordinator: coordinator) { record, check in
                    confirmed = confirmComplete(record, check)
                    return confirmed
                }
            }
        case .stopped(let action, let taskID):
            guard let coordinator = board.coordinator else { return }
            ToasttyLog.info("Running a task's action from a stopped card in the coordinator chat", category: .tasks, metadata: [
                "task_id": taskID.uuidString,
                "action": action.rawValue,
            ])
            switch action {
            case .retry:
                TaskActions.perform("Unable to Retry \(shown.title)") {
                    try coordinator.retry(taskID: taskID)
                }
            case .cleanUp:
                TaskActions.perform("Unable to Clean Up \(shown.title)") {
                    try TaskActions.run(.cleanUp, taskID: taskID, coordinator: coordinator)
                }
            case .archive:
                // As the task menu's Archive: it asks first. The task can
                // move on while the question shows, so the archive checks
                // the card's rule again before it changes anything, as it
                // does for a phone's Archive. That holds for a stopped
                // card's Archive and for Archive Task… on a card with only
                // Reply. A second click while the first one's question is
                // on its way or shows asks nothing more.
                guard archivesAsking.insert(taskID).inserted else { return }
                TaskActions.archive(taskID: taskID, coordinator: coordinator, onEnd: { archivesAsking.remove(taskID) }) {
                    [weak board, weak store, weak sessionRuntimeStore] in
                    guard let board, let store, let sessionRuntimeStore else { throw TaskError("Toastty no longer has this task.") }
                    let current = currentSummary(of: shown.id, board: board, store: store, sessionRuntimeStore: sessionRuntimeStore)
                    if case .refuse(let message) = actionCheck(item, shown: shown, current: current, card: card) {
                        throw TaskError(message)
                    }
                }
            default:
                return
            }
        case .refuse(let message):
            WorkspaceMergeCoordinator.presentAlert(title: refusalTitle(item, shown: shown), message: message)
        }
    }

    /// The tasks whose archive a card started and whose question has not
    /// ended yet.
    private static var archivesAsking: Set<UUID> = []

    private static func refusalTitle(_ item: RemoteTaskActionItem, shown: RemoteTaskSummary) -> String {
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
    private static func currentSummary(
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
    private static func projectionContext(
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
