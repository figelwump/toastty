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
/// of the task's top bar, Merge or Complete Task, or the fix of a stopped
/// task, Retry or Clean Up, and the Mac and the phone draw the same card.
/// Only the Mac shows a task's terminal: its stopped card's Open Terminal.
@MainActor
enum CoordinatorMessageCardHost {
    static func cards(
        taskIDs: Set<UUID>,
        items: [TaskBoardItem],
        board: TaskBoardStore,
        store: AppStore,
        sessionRuntimeStore: SessionRuntimeStore,
        openTaskSpace: @escaping @MainActor (UUID) -> Void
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
                openTerminal: { [weak board, weak store, weak sessionRuntimeStore] shown in
                    guard let board, let store, let sessionRuntimeStore else { return }
                    openTerminal(of: shown, board: board, store: store, sessionRuntimeStore: sessionRuntimeStore,
                                 openTaskSpace: openTaskSpace)
                }
            )
        )
    }

    /// A stopped card's Open Terminal: the task's space opens beside the
    /// chat, as a click on its chip does. While the task's record, read
    /// again now, still offers the terminal, the terminal of the session
    /// that stopped takes the focus: the one with the error, or the one
    /// whose first prompt never began, as the board finds them.
    static func openTerminal(
        of shown: RemoteTaskSummary,
        board: TaskBoardStore,
        store: AppStore,
        sessionRuntimeStore: SessionRuntimeStore,
        openTaskSpace: (UUID) -> Void
    ) {
        guard let item = board.items().first(where: { $0.id == .task(shown.id) }),
              let workspaceID = item.taskSpaceWorkspaceID,
              store.state.workspacesByID[workspaceID] != nil else { return }
        let current = RemoteTaskBoardProjection.summary(
            item, context: projectionContext(store: store, sessionRuntimeStore: sessionRuntimeStore)
        )
        ToasttyLog.info("Opening a stopped task's terminal from a card in the coordinator chat", category: .tasks, metadata: [
            "task_id": shown.id.uuidString,
            "stop": current.stop?.rawValue ?? "none",
        ])
        openTaskSpace(workspaceID)
        guard ToasttyMessageCards.opensTerminal(for: current), let stop = current.stop,
              let panelID = stoppedPanel(
                  stop,
                  statuses: sessionRuntimeStore.workspaceStatuses(for: workspaceID),
                  unstartedSessionIDs: sessionRuntimeStore.sessionIDsWithUnstartedFirstPrompt
              ) else { return }
        _ = store.send(.focusPanel(workspaceID: workspaceID, panelID: panelID))
    }

    /// The terminal of the task space's session that made the task stop, as
    /// `TaskBoard` reads the stop: a session with an error, or one whose
    /// first prompt never began.
    static func stoppedPanel(
        _ stop: RemoteTaskStop,
        statuses: [WorkspaceSessionStatus],
        unstartedSessionIDs: Set<String>
    ) -> UUID? {
        switch stop {
        case .agentError: statuses.first { $0.status.kind == .error }?.panelID
        case .startWaitsInTerminal: statuses.first { unstartedSessionIDs.contains($0.sessionID) }?.panelID
        case .setupFailed, .moveFailed, .cleanupStopped: nil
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
        case .retry(let taskID):
            guard let coordinator = board.coordinator else { return }
            ToasttyLog.info("Retrying a stopped task from a card in the coordinator chat", category: .tasks, metadata: [
                "task_id": taskID.uuidString,
            ])
            // As the task's menu: Retry Setup or Retry Move.
            TaskActions.perform("Unable to \(item.title)") {
                try coordinator.retry(taskID: taskID)
            }
        case .cleanUp(let taskID):
            guard let coordinator = board.coordinator else { return }
            ToasttyLog.info("Cleaning up a stopped task from a card in the coordinator chat", category: .tasks, metadata: [
                "task_id": taskID.uuidString,
            ])
            TaskActions.perform("Unable to Clean Up") {
                try TaskActions.run(.cleanUp, taskID: taskID, coordinator: coordinator)
            }
        case .refuse(let message):
            WorkspaceMergeCoordinator.presentAlert(title: refusalTitle(item, shown: shown), message: message)
        }
    }

    private static func refusalTitle(_ item: RemoteTaskActionItem, shown: RemoteTaskSummary) -> String {
        switch item.action {
        case .markDone: "Unable to Complete Task"
        case .merge: shown.pullRequest.map { "Unable to Merge PR #\($0.number)" } ?? "Unable to Merge"
        default: "Unable to \(item.title)"
        }
    }

    enum ActionCheck: Equatable {
        /// Run the Merge button of this task space.
        case merge(workspaceID: UUID)
        /// Run the task's Complete Task.
        case complete(taskID: UUID)
        /// Retry the task's failed setup or move.
        case retry(taskID: UUID)
        /// Try the task's stopped cleanup again.
        case cleanUp(taskID: UUID)
        case refuse(String)
    }

    /// Whether the card's main button may run, from the task as the card
    /// showed it and as its record is now: the card's own rule
    /// (`ToasttyMessageCards.mainAction`, or `stoppedAction` for a stopped
    /// card) must offer the same action now, for the same pull request, as
    /// for a phone's action (`RemoteTaskActionRunner`).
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
        case .retry, .cleanUp:
            guard ToasttyMessageCards.stoppedAction(for: current)?.action == item.action else {
                return .refuse("The task does not offer \(item.title) now: \(current.statusLine)")
            }
            return item.action == .retry ? .retry(taskID: current.id) : .cleanUp(taskID: current.id)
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
