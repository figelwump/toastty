import CoreState
import Foundation

/// Which task the Tasks view and the command palette act on.
extension TaskBoardStore {
    /// The task a window's Tasks view shows in its detail pane: the chosen
    /// row, or else the first row in display order.
    func tasksViewSelection(windowID: UUID, items: [TaskBoardItem]? = nil) -> TaskBoardItem? {
        let items = items ?? self.items()
        if let chosen = selectionByWindowID[windowID], let item = items.first(where: { $0.id == chosen }) {
            return item
        }
        return TasksViewSections.make(items).all.first?.item
    }

    /// Shows a window's Tasks view. `subject`, when given, becomes its
    /// selected row, and a selected task in the collapsed Done or Archived
    /// group opens that group. `group`, when given, is the group the view
    /// expands and scrolls to instead.
    func showTasksView(
        windowID: UUID,
        selecting subject: TaskBoardItem.Subject?,
        revealing group: TaskStage.Group? = nil,
        store: AppStore,
        source: AppActionSource
    ) {
        if let subject {
            selectionByWindowID[windowID] = subject
        }
        let subjectGroup = subject.flatMap { subject in items().first { $0.id == subject }?.stage.group }
        let collapsedGroup = subjectGroup == .done || subjectGroup == .archived ? subjectGroup : nil
        if let reveal = group ?? collapsedGroup {
            revealGroupByWindowID[windowID] = reveal
            if group == nil {
                revealsSelectedRowWindowIDs.insert(windowID)
            } else {
                revealsSelectedRowWindowIDs.remove(windowID)
            }
        }
        _ = store.send(.setTasksViewShown(windowID: windowID, shown: true), source: source)
    }

    /// Opens a task from a link to it, such as a task space card's Parent
    /// button and child tasks or the top bar's task family: its task space
    /// in the window that holds it, else the task in `windowID`'s Tasks
    /// view. The sidebar keeps its segment, as other ways of opening a task
    /// space do, so in Needs you the task can open without a row of its own.
    func openTask(
        taskID: UUID,
        from windowID: UUID,
        store: AppStore,
        sessionRuntimeStore: SessionRuntimeStore,
        source: AppActionSource
    ) {
        guard let task = item(taskID: taskID) else { return }
        guard let taskSpaceID = task.taskSpaceWorkspaceID,
              let holderWindowID = store.state.windows.first(where: { $0.workspaceIDs.contains(taskSpaceID) })?.id,
              let taskSpace = store.state.workspacesByID[taskSpaceID] else {
            showTasksView(windowID: windowID, selecting: task.id, store: store, source: source)
            return
        }
        if holderWindowID == windowID {
            // As a click on the task's row would.
            store.selectWorkspace(
                windowID: windowID,
                workspaceID: taskSpaceID,
                preferringUnreadSessionPanelIn: sessionRuntimeStore
            )
        } else if let panelID = sessionRuntimeStore.preferredUnreadStatusPanelID(in: taskSpace) ?? taskSpace.focusedPanelID {
            // Selecting a workspace does not raise its window; focusing a
            // panel there does.
            store.focusExplicitlyNavigatedPanel(windowID: holderWindowID, workspaceID: taskSpaceID, panelID: panelID)
        }
    }

    /// Keeps a window's Tasks view selection in the list it shows. When the
    /// selected row leaves it, for example once archived or marked done into
    /// the collapsed Done group, its neighbour takes the selection. A view
    /// that opens again compares with the list it showed last.
    func tasksViewListDidChange(windowID: UUID, visible: [TaskBoardItem.Subject]) {
        let before = tasksViewListByWindowID[windowID] ?? []
        tasksViewListByWindowID[windowID] = visible
        guard let chosen = selectionByWindowID[windowID], visible.contains(chosen) == false,
              let next = TasksViewSections.selection(replacing: chosen, before: before, after: visible) else { return }
        selectionByWindowID[windowID] = next
    }

    /// The task commands act on in a window: the Tasks view's selected row
    /// while the view shows, otherwise the task whose task space is the
    /// selected workspace. `nil` when neither applies.
    func currentTask(in selection: WindowCommandSelection, statuses: (UUID) -> [WorkspaceSessionStatus]) -> TaskBoardCurrentTask? {
        guard isEnabled else { return nil }
        if selection.window.showsTasksView {
            return tasksViewSelection(windowID: selection.windowID).map { TaskBoardCurrentTask(item: $0, source: .tasksView) }
        }
        let workspace = selection.workspace
        guard let state = coordinator?.store.state,
              workspace.taskID != nil || state.subspaceParentIDsByWorkspaceID()[workspace.id] != nil,
              let item = item(taskSpace: workspace, statuses: statuses(workspace.id)) else { return nil }
        // The top bar's Merge button, and its shortcut, read the pull
        // request from the task space's annotation, not the record.
        return TaskBoardCurrentTask(
            item: item,
            source: .selectedTaskSpace,
            hasMergeButton: TaskBoard.pullRequestLink(workspace) != nil
        )
    }
}

struct TaskBoardCurrentTask: Equatable {
    enum Source: Equatable {
        /// The row selected in the Tasks view.
        case tasksView
        /// The task space selected in the window, which the top bar's
        /// controls and their shortcuts act on too.
        case selectedTaskSpace
    }

    let item: TaskBoardItem
    let source: Source
    /// Whether the selected task space's top bar has a Merge button, which
    /// Option+Shift+M presses.
    var hasMergeButton = false
}
