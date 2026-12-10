import ConversationUI
import CoreState
import Foundation
import RemoteProtocol

/// The Mac's side of the coordinator's cards: what a click opens or runs.
/// The checks and the task records that the cards draw from are shared
/// with Linux (`CoordinatorMessageCardHost+Records.swift`).
@MainActor
extension CoordinatorMessageCardHost {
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
        return ToasttyMessageCards(
            tasks: summaries(
                taskIDs: taskIDs, askingTaskIDs: askingTaskIDs, items: items,
                board: board, store: store, sessionRuntimeStore: sessionRuntimeStore
            ),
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
}
