import ConversationUI
import CoreState
import Foundation
import RemoteProtocol

/// The Mac's side of the coordinator's cards in its chat: each task that a
/// card names, as the Mac shows it to a paired phone, and what the card's
/// main button does.
///
/// A card draws from the same task summary that a phone gets
/// (`RemoteTaskBoardProjection.summary`), so its main button is the control
/// of the task's top bar, Merge or Complete Task, and the Mac and the phone
/// draw the same card.
@MainActor
enum CoordinatorMessageCardHost {
    static func cards(
        taskIDs: Set<UUID>,
        items: [TaskBoardItem],
        board: TaskBoardStore,
        store: AppStore,
        sessionRuntimeStore: SessionRuntimeStore
    ) -> ToasttyMessageCards {
        let context = projectionContext(store: store, sessionRuntimeStore: sessionRuntimeStore)
        var tasks: [UUID: RemoteTaskSummary] = [:]
        if taskIDs.isEmpty == false {
            for item in items {
                guard case .task(let taskID) = item.id, taskIDs.contains(taskID) else { continue }
                tasks[taskID] = RemoteTaskBoardProjection.summary(item, context: context)
            }
        }
        return ToasttyMessageCards(
            tasks: tasks,
            canActOnTasks: true,
            actions: ToasttyMessageCardActions(
                run: { [weak board, weak store, weak sessionRuntimeStore] item, shown in
                    guard let board, let store, let sessionRuntimeStore else { return }
                    run(item, shown: shown, board: board, store: store, sessionRuntimeStore: sessionRuntimeStore)
                },
                answer: { [weak board] request in
                    guard let coordinator = board?.coordinator else { return "Not sent. Toastty could not reach the task." }
                    return answer(request, coordinator: coordinator)
                }
            )
        )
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

    /// The card's main button: the task's own control, after the task's
    /// record, read again now, still offers that action for the pull
    /// request that the card showed. The card follows the record, so a
    /// refusal is rare: the record changed between the card's drawing and
    /// the click.
    static func run(
        _ item: RemoteTaskActionItem,
        shown: RemoteTaskSummary,
        board: TaskBoardStore,
        store: AppStore,
        sessionRuntimeStore: SessionRuntimeStore
    ) {
        let current = board.items().first { $0.id == .task(shown.id) }.map {
            RemoteTaskBoardProjection.summary($0, context: projectionContext(store: store, sessionRuntimeStore: sessionRuntimeStore))
        }
        switch actionCheck(item, shown: shown, current: current) {
        case .merge(let workspaceID):
            ToasttyLog.info("Merging a task from a review card in the coordinator chat", category: .tasks, metadata: [
                "task_id": shown.id.uuidString,
                "pull_request": shown.pullRequest.map { String($0.number) } ?? "none",
            ])
            WorkspaceMergeController.live(store: store, sessionRuntimeStore: sessionRuntimeStore)
                .requestMerge(workspaceID: workspaceID, mode: store.workspaceMergeMode)
        case .complete(let taskID):
            guard let coordinator = board.coordinator else { return }
            ToasttyLog.info("Completing a task from a review card in the coordinator chat", category: .tasks, metadata: [
                "task_id": taskID.uuidString,
            ])
            // As the top bar's Complete Task: it asks first.
            TaskActions.perform("Unable to Complete Task") {
                try TaskActions.run(.markDone, taskID: taskID, coordinator: coordinator)
            }
        case .refuse(let message):
            WorkspaceMergeCoordinator.presentAlert(
                title: item.action == .markDone
                    ? "Unable to Complete Task"
                    : shown.pullRequest.map { "Unable to Merge PR #\($0.number)" } ?? "Unable to Merge",
                message: message
            )
        }
    }

    enum ActionCheck: Equatable {
        /// Run the Merge button of this task space.
        case merge(workspaceID: UUID)
        /// Run the task's Complete Task.
        case complete(taskID: UUID)
        case refuse(String)
    }

    /// Whether the card's main button may run, from the task as the card
    /// showed it and as its record is now: the card's own rule
    /// (`ToasttyMessageCards.mainAction`) must offer the same action now,
    /// for the same pull request, as for a phone's action
    /// (`RemoteTaskActionRunner`).
    static func actionCheck(
        _ item: RemoteTaskActionItem,
        shown: RemoteTaskSummary,
        current: RemoteTaskSummary?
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
        default:
            return .refuse("A card does not run this action.")
        }
    }

    /// As `RemoteAccessService` reads the Merge control for a phone.
    private static func projectionContext(
        store: AppStore,
        sessionRuntimeStore: SessionRuntimeStore
    ) -> RemoteTaskBoardProjection.Context {
        RemoteTaskBoardProjection.Context(
            state: store.state,
            mergeRequest: { [weak sessionRuntimeStore] workspaceID in sessionRuntimeStore?.workspaceMergeRequests[workspaceID] }
        )
    }
}
