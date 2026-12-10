import CoreState
import Foundation

/// What closing a project's workspace does to its task spaces. The sidebar
/// hides a task space whose task is finished and whose agents are quiet;
/// such a space closes with its project, as if the person closed it, so a
/// merged task's worktree and local branch go too, with the usual checks.
/// Every other task space stays open as a top-level workspace, so work
/// that may still run is not ended.
struct ProjectCloseTaskSpaces: Equatable {
    /// The task spaces that close with the project, in window order.
    var closing: [UUID] = []
    /// The task spaces that become top-level workspaces.
    var staying: [UUID] = []
    /// Closing task spaces that belong to a task. The Tasks view keeps
    /// those tasks; a plain subspace leaves no entry there.
    var closingTaskCount = 0
    /// Some closing task space belongs to a merged task whose worktree is
    /// still on disk, so the close removes it unless it holds work.
    var removesMergedWorktrees = false

    /// The close confirmation's paragraph about the task spaces, or `nil`
    /// when the workspace has none.
    var confirmationText: String? {
        var sentences: [String] = []
        if closing.isEmpty == false {
            sentences.append(
                closing.count == 1
                    ? "Its finished task space closes too."
                    : "Its \(closing.count) finished task spaces close too."
            )
            if closingTaskCount > 0 {
                sentences.append(closingTaskCount == 1 ? "The task stays in the Tasks view." : "The tasks stay in the Tasks view.")
            }
            if removesMergedWorktrees {
                // What the merge teardown in TaskCoordinator+Archive does.
                sentences.append(
                    "Toastty removes the worktrees of merged tasks, with their ignored files, and their local branches. A worktree with uncommitted changes and a branch with unpushed commits stay."
                )
            }
        }
        if staying.isEmpty == false {
            sentences.append(
                staying.count == 1
                    ? "1 task space with open work stays open as a workspace."
                    : "\(staying.count) task spaces with open work stay open as workspaces."
            )
        }
        return sentences.isEmpty ? nil : sentences.joined(separator: " ")
    }
}

extension TaskBoardStore {
    /// The task spaces nested under `projectWorkspaceID`, split by whether
    /// they close with it. A finished task space with unsaved documents
    /// stays, since closing it would discard them. Without the task
    /// system, the sidebar hides nothing, so every task space stays.
    func projectCloseTaskSpaces(
        of projectWorkspaceID: UUID,
        hasUnsavedDocuments: (UUID) -> Bool
    ) -> ProjectCloseTaskSpaces {
        guard let store else { return ProjectCloseTaskSpaces() }
        let state = store.state
        var result = ProjectCloseTaskSpaces()
        for workspaceID in state.subspaceWorkspaceIDs(of: projectWorkspaceID) {
            guard let workspace = state.workspacesByID[workspaceID] else { continue }
            guard isEnabled else {
                result.staying.append(workspaceID)
                continue
            }
            let statuses = sessionRuntimeStore?.workspaceStatuses(for: workspaceID) ?? []
            let item = item(taskSpace: workspace, statuses: statuses)
            // An unread finished turn does not change a finished task's
            // row, so the unread accent is left out.
            let status = SidebarSubspacePresentation.rowStatus(
                sessionStatus: SidebarSubspacePresentation.rowStatus(
                    sessionStatuses: statuses.map { (kind: $0.status.kind, showsUnreadSessionAccent: false) }
                ),
                isDone: workspace.doneAt != nil,
                stage: item?.stage,
                waitsOutside: item?.record?.waiting != nil
            )
            let isFinished = SidebarSubspacePresentation.isHiddenAsFinished(
                status: status,
                sessionKinds: statuses.map(\.status.kind),
                isCleanupHeld: item?.cleanupHeldUntil != nil
            )
            guard isFinished, hasUnsavedDocuments(workspaceID) == false else {
                result.staying.append(workspaceID)
                continue
            }
            result.closing.append(workspaceID)
            if item?.record != nil {
                result.closingTaskCount += 1
            }
            if let record = item?.record, record.mergedAt != nil, let worktree = record.worktree,
               FileManager.default.fileExists(atPath: worktree.path) {
                result.removesMergedWorktrees = true
            }
        }
        return result
    }
}
