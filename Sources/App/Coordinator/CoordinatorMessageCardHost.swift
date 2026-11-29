import ConversationUI
import CoreState
import Foundation
import RemoteProtocol

/// The Mac's side of the coordinator's cards in its chat: each task that a
/// card names, as the Mac shows it to a paired phone, and what the card's
/// Merge does.
///
/// A card draws from the same task summary that a phone gets
/// (`RemoteTaskBoardProjection.summary`), so its Merge button is the Merge
/// control of the task's top bar, and the Mac and the phone draw the same
/// card.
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
            actions: ToasttyMessageCardActions(merge: { [weak board, weak store, weak sessionRuntimeStore] shown in
                guard let board, let store, let sessionRuntimeStore else { return }
                merge(shown, board: board, store: store, sessionRuntimeStore: sessionRuntimeStore)
            })
        )
    }

    /// The card's Merge: the task's Merge button, after the task's record,
    /// read again now, still offers that merge for the pull request that
    /// the card showed. The card follows the record, so a refusal is rare:
    /// the record changed between the card's drawing and the click.
    static func merge(
        _ shown: RemoteTaskSummary,
        board: TaskBoardStore,
        store: AppStore,
        sessionRuntimeStore: SessionRuntimeStore
    ) {
        let current = board.items().first { $0.id == .task(shown.id) }.map {
            RemoteTaskBoardProjection.summary($0, context: projectionContext(store: store, sessionRuntimeStore: sessionRuntimeStore))
        }
        switch mergeCheck(shown: shown, current: current) {
        case .merge(let workspaceID):
            ToasttyLog.info("Merging a task from a review card in the coordinator chat", category: .tasks, metadata: [
                "task_id": shown.id.uuidString,
                "pull_request": shown.pullRequest.map { String($0.number) } ?? "none",
            ])
            WorkspaceMergeController.live(store: store, sessionRuntimeStore: sessionRuntimeStore)
                .requestMerge(workspaceID: workspaceID, mode: store.workspaceMergeMode)
        case .refuse(let message):
            WorkspaceMergeCoordinator.presentAlert(
                title: shown.pullRequest.map { "Unable to Merge PR #\($0.number)" } ?? "Unable to Merge",
                message: message
            )
        }
    }

    enum MergeCheck: Equatable {
        /// Run the Merge button of this task space.
        case merge(workspaceID: UUID)
        case refuse(String)
    }

    /// Whether the card's Merge may run, from the task as the card showed
    /// it and as its record is now. As for a phone's merge
    /// (`RemoteTaskActionRunner`), the record must offer the merge now and
    /// name the same pull request.
    static func mergeCheck(shown: RemoteTaskSummary, current: RemoteTaskSummary?) -> MergeCheck {
        guard let current, current.hasRecord else {
            return .refuse("Toastty no longer has this task.")
        }
        guard current.pullRequest?.number == shown.pullRequest?.number else {
            return .refuse(current.pullRequest.map { "The task's pull request is now PR #\($0.number)." }
                ?? "The task no longer has a pull request.")
        }
        guard let control = current.mergeControl, control.kind == .merge, control.action?.action == .merge,
              let workspaceID = current.taskSpaceWorkspaceID else {
            return .refuse("The task does not offer this merge now: \(current.statusLine)")
        }
        return .merge(workspaceID: workspaceID)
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
