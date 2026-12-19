import AppKit
import CoreState
import Foundation
import SwiftUI

/// The task actions the top bar, the sidebar and the Tasks view share:
/// each asks what it must, runs the coordinator, and shows a refusal.
@MainActor
enum TaskActions {
    static func mergeWithoutChecks(workspaceID: UUID, store: AppStore, sessionRuntimeStore: SessionRuntimeStore) {
        WorkspaceMergeController.live(store: store, sessionRuntimeStore: sessionRuntimeStore)
            .requestMerge(workspaceID: workspaceID, mode: .mergeAndCleanUp, route: .withoutChecks)
    }

    /// Asks at once about a Merge whose prompt waits because a person typed
    /// in the agent's terminal: send the merge prompt anyway, keep waiting
    /// for a new turn, or cancel the merge. Nothing to ask for other waits,
    /// which end by themselves; the task's status line names them.
    static func askAboutMergePromptDraft(_ wait: TaskMergePromptWait?, taskID: UUID, coordinator: TaskCoordinator) {
        guard let wait, wait.hold == .possibleDraft else { return }
        Task { @MainActor in
            let answer = await ModalDialogQueue.run { () -> Int in
                let alert = NSAlert()
                alert.messageText = "Is the agent's prompt empty?"
                let time = wait.typedAt.map { " at \($0.formatted(date: .omitted, time: .shortened))" } ?? ""
                alert.informativeText = "You typed in this task's terminal\(time). Toastty types the merge prompt "
                    + "only at an empty prompt, so the merge waits. If the prompt is empty, send the merge prompt now."
                alert.addButton(withTitle: "Send Merge Prompt")
                alert.addButton(withTitle: "Keep Waiting")
                alert.addButton(withTitle: "Cancel Merge")
                switch alert.runModal() {
                case .alertFirstButtonReturn: return 1
                case .alertThirdButtonReturn: return 3
                default: return 2
                }
            }
            // The answer is about this Merge only: a newer one asks again.
            guard coordinator.records.record(id: taskID)?.mergePromptWait?.since == wait.since else { return }
            switch answer {
            case 1:
                if coordinator.sendMergePromptAnyway(taskID: taskID, requestedAt: wait.since, typedAt: wait.typedAt) == false {
                    WorkspaceMergeCoordinator.presentAlert(
                        title: "The Merge Still Waits",
                        message: "The agent's prompt changed. Check it, then use Send Anyway in its terminal."
                    )
                }
            case 3:
                perform("Unable to Cancel the Merge") { try coordinator.cancelMerge(taskID: taskID) }
            default:
                break
            }
        }
    }

    /// Retry Clean Up from a task space's header or sidebar menu. A task
    /// space goes through its task, which knows when a retry would stop
    /// again and removes the worktree another way; other workspaces retry
    /// the pull request script.
    static func retryCleanup(workspaceID: UUID, sessionRuntimeStore: SessionRuntimeStore) {
        guard let coordinator = sessionRuntimeStore.taskCoordinator,
              let record = coordinator.records.record(taskSpaceWorkspaceID: workspaceID) else {
            sessionRuntimeStore.workspaceMergeCoordinator?.retryCleanup(workspaceID: workspaceID)
            return
        }
        perform("Unable to Clean Up \(record.title)") {
            try coordinator.retryCleanup(taskID: record.id)
        }
    }

    /// Reads what archiving would end and lose, asks the user, then
    /// archives with what they chose. `finalCheck` runs last before the
    /// archive changes anything, after the question; a throw stops it.
    /// `onEnd` runs once, when the archive ended, was refused or cancelled.
    static func archive(
        taskID: UUID,
        coordinator: TaskCoordinator,
        onEnd: @escaping @MainActor () -> Void = {},
        finalCheck: @escaping @MainActor () throws -> Void = {}
    ) {
        guard let record = coordinator.records.record(id: taskID) else { return onEnd() }
        Task { @MainActor in
            var asksAgain = false
            defer { if asksAgain == false { onEnd() } }
            let check: TaskArchiveCheck
            do {
                check = try await coordinator.archiveCheck(taskID: taskID)
            } catch {
                presentFailure("Unable to Archive \(record.title)", error.localizedDescription)
                return
            }
            if check.unsavedDocuments > 0 {
                presentFailure(
                    "Unable to Archive \(record.title)",
                    "The task space has unsaved documents. Save or close them, then archive."
                )
                return
            }
            // The task waits for the answer without holding the main queue.
            guard let options = await ModalDialogQueue.run({ confirmArchive(record: record, check: check) }) else {
                return
            }
            // Main-actor work runs while the question shows, so the task can
            // link another pull request by now. Archive closes the one the
            // task links, so a changed link asks again, naming it.
            if options.closePullRequest, linkedPullRequest(taskID: taskID, coordinator: coordinator) != check.pullRequest {
                asksAgain = true
                archive(taskID: taskID, coordinator: coordinator, onEnd: onEnd, finalCheck: finalCheck)
                return
            }
            do {
                try await coordinator.archive(taskID: taskID, options: options, finalCheck: finalCheck)
            } catch {
                presentFailure("Unable to Archive \(record.title)", error.localizedDescription)
            }
        }
    }

    private static func linkedPullRequest(taskID: UUID, coordinator: TaskCoordinator) -> WorkspacePullRequestLink? {
        guard let record = coordinator.records.record(id: taskID) else { return nil }
        let taskSpace = record.taskSpaceWorkspaceID.flatMap { coordinator.store.state.workspacesByID[$0] }
        return TaskBoard.confirmedPullRequestLink(for: record, in: taskSpace)
    }

    /// Runs one of the actions the Tasks view's detail pane offers, which the
    /// command palette offers too. Archive asks first and shows its own
    /// failures; the others throw.
    ///
    /// Mark Done asks with `confirmComplete`, then completes the task, which
    /// also closes its task space.
    static func run(
        _ action: TaskBoardPresentation.DetailAction,
        taskID: UUID,
        coordinator: TaskCoordinator,
        confirmComplete: CompleteConfirmation = TaskActions.confirmComplete
    ) throws {
        switch action {
        case .merge:
            let wait = try coordinator.requestMerge(taskID: taskID)
            askAboutMergePromptDraft(wait, taskID: taskID, coordinator: coordinator)
        case .mergeWithoutChecks:
            try coordinator.requestMerge(taskID: taskID, route: .withoutChecks)
        case .cancelMerge:
            try coordinator.cancelMerge(taskID: taskID)
        case .markDone:
            try complete(taskID: taskID, coordinator: coordinator, confirm: confirmComplete)
        case .archive:
            archive(taskID: taskID, coordinator: coordinator)
        case .cleanUp:
            try coordinator.retryCleanup(taskID: taskID)
        case .keepAsIs:
            try coordinator.dismissCleanup(taskID: taskID)
        case .closeTaskSpace:
            try coordinator.cleanUpHeldTaskSpaceNow(taskID: taskID)
        }
    }

    /// Runs one item of a task's menu, as the detail pane's buttons do.
    /// `openTaskSpace` selects a task space.
    static func run(
        _ item: TaskBoardPresentation.MenuItem,
        coordinator: TaskCoordinator,
        openTaskSpace: (UUID) -> Void
    ) throws {
        switch item {
        case .openTaskSpace(let workspaceID):
            openTaskSpace(workspaceID)
        case .openPullRequest(_, let url):
            NSWorkspace.shared.open(url)
        case .trackAsTask(let workspaceID):
            _ = try coordinator.adopt(workspaceID: workspaceID)
        case .action(let action, let taskID, _):
            try run(action, taskID: taskID, coordinator: coordinator)
        case .retry(let taskID, _):
            try coordinator.retry(taskID: taskID)
        case .delete(let taskID):
            try coordinator.delete(taskID: taskID)
        #if os(Linux)
        case .continueAsNewTask(let taskID):
            coordinator.board?.continueAsNewTask?(taskID)
        #endif
        }
    }

    /// Runs a context menu's item, and shows a failure in an alert, since a
    /// menu has nowhere to show it. The task may have moved on while the
    /// menu was open, so an item its menu no longer offers does nothing.
    static func runFromMenu(
        _ item: TaskBoardPresentation.MenuItem,
        coordinator: TaskCoordinator,
        openTaskSpace: (UUID) -> Void
    ) {
        guard isOffered(item, coordinator: coordinator) else { return }
        perform(failureTitle(item, coordinator: coordinator)) {
            try run(item, coordinator: coordinator, openTaskSpace: openTaskSpace)
        }
    }

    private static func isOffered(_ item: TaskBoardPresentation.MenuItem, coordinator: TaskCoordinator) -> Bool {
        let subject: TaskBoardItem.Subject
        switch item {
        case .openTaskSpace, .openPullRequest: return true
        case .trackAsTask(let workspaceID): subject = .taskSpace(workspaceID)
        case .action(_, let taskID, _), .retry(let taskID, _), .delete(let taskID):
            subject = .task(taskID)
        #if os(Linux)
        case .continueAsNewTask(let taskID):
            subject = .task(taskID)
        #endif
        }
        guard let board = coordinator.board,
              let current = board.items().first(where: { $0.id == subject }) else { return false }
        return TaskBoardPresentation.menuItems(current)
            .joined()
            .contains(item.withoutShortcut)
    }

    private static func failureTitle(_ item: TaskBoardPresentation.MenuItem, coordinator: TaskCoordinator) -> String {
        let taskID: UUID
        let start: String
        switch item {
        case .openTaskSpace, .openPullRequest: return "Unable to Open"
        case .trackAsTask: return "Unable to Track as Task"
        case .action(let action, let id, _): (start, taskID) = (action.failureTitle, id)
        case .retry(let id, _): (start, taskID) = ("Unable to Retry", id)
        case .delete(let id): (start, taskID) = ("Unable to Delete", id)
        #if os(Linux)
        case .continueAsNewTask(let id): (start, taskID) = ("Unable to Continue", id)
        #endif
        }
        guard let title = coordinator.records.record(id: taskID)?.title else { return start }
        return "\(start) \(title)"
    }

    /// Selects the task space in the window that holds it, or else in
    /// `fallbackWindowID`, which also hides that window's Tasks view.
    static func openTaskSpace(
        workspaceID: UUID,
        fallbackWindowID: UUID,
        store: AppStore,
        sessionRuntimeStore: SessionRuntimeStore
    ) {
        let windowID = store.state.windows.first { $0.workspaceIDs.contains(workspaceID) }?.id ?? fallbackWindowID
        store.selectWorkspace(
            windowID: windowID,
            workspaceID: workspaceID,
            preferringUnreadSessionPanelIn: sessionRuntimeStore
        )
    }

    static func perform(_ failureTitle: String, _ body: () throws -> Void) {
        do {
            try body()
        } catch {
            presentFailure(failureTitle, error.localizedDescription)
        }
    }

    /// The lines the archive alert shows: what closes, what goes, and what
    /// stays. Kept apart from the alert so it can be tested.
    static func archiveSummary(
        record: TaskRecord, check: TaskArchiveCheck, options: TaskArchiveOptions = TaskArchiveOptions()
    ) -> [String] {
        var lines: [String] = []
        if record.taskSpaceWorkspaceID != nil {
            let sessions = check.agentSessions == 0 ? "" :
                " and ends its \(check.agentSessions) agent \(check.agentSessions == 1 ? "session" : "sessions")"
            lines.append("Closes the task space\(sessions).")
        }
        if check.orphanedCommits > 0 {
            lines.append("\(check.orphanedCommits) \(check.orphanedCommits == 1 ? "commit" : "commits") at the worktree's HEAD \(check.orphanedCommits == 1 ? "is" : "are") on no branch, remote branch or tag.")
        }
        if check.hasWorktree {
            if check.uncommittedFiles > 0 {
                lines.append("Removes the worktree and its \(check.uncommittedFiles) uncommitted \(check.uncommittedFiles == 1 ? "file" : "files").")
            } else {
                lines.append("Removes the worktree.")
            }
        }
        if let branch = check.branch {
            if check.unpushedCommits > 0, options.deleteUnpushedCommits {
                lines.append("Deletes the local branch \(branch) and its \(check.unpushedCommits) \(check.unpushedCommits == 1 ? "commit" : "commits") on no remote branch.")
            } else if check.unpushedCommits > 0 {
                lines.append("Keeps the branch \(branch): \(check.unpushedCommits) of its commits are on no remote branch.")
            } else {
                lines.append("Deletes the local branch \(branch). It stays on the remote.")
            }
        }
        if record.mergedAt != nil {
            let pullRequest = check.pullRequest.map { "\($0.displayName) merged" } ?? "The pull request merged"
            lines.append("\(pullRequest), but the task shows as Archived, not Done.")
        }
        return lines
    }

    /// Asks before Complete marks the task done and closes its task space.
    typealias CompleteConfirmation = @MainActor (TaskRecord, TaskCoordinator.CompleteCheck) -> Bool

    /// Reads what completing closes, asks, then completes. Cancel changes
    /// nothing.
    static func complete(
        taskID: UUID,
        coordinator: TaskCoordinator,
        confirm: CompleteConfirmation = TaskActions.confirmComplete
    ) throws {
        guard let record = coordinator.records.record(id: taskID) else { return }
        let check = try coordinator.completeCheck(taskID: taskID)
        if check.unsavedDocuments > 0 {
            throw TaskError("The task space has unsaved documents. Save or close them, then complete the task.")
        }
        guard confirm(record, check) else { return }
        try coordinator.complete(taskID: taskID)
    }

    /// The lines the Complete alert shows. Kept apart from the alert so it
    /// can be tested.
    static func completeSummary(_ check: TaskCoordinator.CompleteCheck) -> [String] {
        var lines = ["Moves the task to Done."]
        if check.hasTaskSpace {
            let sessions = check.agentSessions == 0 ? "" :
                " and ends its \(check.agentSessions) agent \(check.agentSessions == 1 ? "session" : "sessions")"
            lines.append("Closes the task space\(sessions).")
        }
        if let path = check.worktreePath {
            lines.append("Keeps the worktree at \(path).")
        }
        return lines
    }

    static func confirmComplete(record: TaskRecord, check: TaskCoordinator.CompleteCheck) -> Bool {
        let alert = NSAlert()
        alert.messageText = "Complete \u{201C}\(record.title)\u{201D}?"
        alert.informativeText = completeSummary(check).joined(separator: "\n")
        alert.alertStyle = .informational
        alert.addConfiguredButton(withTitle: "Complete Task", behavior: .defaultAction)
        alert.addConfiguredButton(withTitle: "Cancel", behavior: .cancelAction)
        return alert.runModal() == .alertFirstButtonReturn
    }

    private static func confirmArchive(record: TaskRecord, check: TaskArchiveCheck) -> TaskArchiveOptions? {
        let alert = NSAlert()
        alert.messageText = "Archive \(record.title)?"
        alert.informativeText = archiveSummary(record: record, check: check).joined(separator: "\n")
        alert.alertStyle = .warning
        alert.addButton(withTitle: check.uncommittedFiles > 0 ? "Archive and Discard Changes" : "Archive")
        alert.addButton(withTitle: "Cancel")

        var checkboxes: [NSButton] = []
        var closePullRequest: NSButton?
        if let pullRequest = check.pullRequest {
            let box = NSButton(checkboxWithTitle: "Close \(pullRequest.displayName) on GitHub", target: nil, action: nil)
            closePullRequest = box
            checkboxes.append(box)
        }
        var deleteUnpushed: NSButton?
        if check.unpushedCommits > 0 || check.orphanedCommits > 0 {
            let count = max(check.unpushedCommits, check.orphanedCommits)
            let box = NSButton(checkboxWithTitle: "Also delete the \(count) unpushed \(count == 1 ? "commit" : "commits")", target: nil, action: nil)
            deleteUnpushed = box
            checkboxes.append(box)
        }
        #if os(Linux)
        // GTK draws them under the text (`AdwAlertDialog`'s extra child).
        alert.accessoryCheckboxes = checkboxes
        #else
        if checkboxes.isEmpty == false {
            let stack = NSStackView(views: checkboxes)
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.spacing = 6
            stack.frame = NSRect(x: 0, y: 0, width: 320, height: CGFloat(checkboxes.count) * 22)
            alert.accessoryView = stack
        }
        #endif
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let options = TaskArchiveOptions(
            closePullRequest: closePullRequest?.state == .on,
            deleteUnpushedCommits: deleteUnpushed?.state == .on,
            discardChanges: check.uncommittedFiles > 0
        )
        if check.orphanedCommits > 0, options.deleteUnpushedCommits == false {
            presentFailure(
                "Unable to Archive \(record.title)",
                "The worktree's HEAD has commits on no branch, remote branch or tag. Push or branch them, or choose to delete them."
            )
            return nil
        }
        return options
    }

    static func presentFailure(_ title: String, _ message: String) {
        WorkspaceMergeCoordinator.presentAlert(title: title, message: message)
    }
}
