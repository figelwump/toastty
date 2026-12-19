import CoreState
import Foundation
import Testing
@testable import ToasttyApp

/// How the board reads a merge that is under way, and what the Tasks view
/// offers for it. These have many cases that the end-to-end tests cannot
/// reach cheaply.
@MainActor
struct TaskLifecyclePresentationTests {
    private let requestedAt = Date(timeIntervalSince1970: 1_800_000_000)
    private let link = WorkspacePullRequestLink(annotationURL: "https://github.com/example/toastty/pull/7")!

    private func record(mergeRequested: Bool = true) -> TaskRecord {
        var record = TaskRecord(createdAt: requestedAt.addingTimeInterval(-600), text: "fix", title: "fix", slug: "fix", source: .cli, setup: .started)
        record.mergeRequestedAt = mergeRequested ? requestedAt : nil
        record.pullRequestURL = link.url
        return record
    }

    private func status(_ kind: SessionStatusKind, at date: Date) -> WorkspaceSessionStatus {
        WorkspaceSessionStatus(
            sessionID: "s",
            panelID: UUID(),
            workspaceID: UUID(),
            agent: .claude,
            status: SessionStatus(kind: kind, summary: kind.rawValue),
            cwd: nil,
            updatedAt: date,
            statusUpdatedAt: date,
            isActive: true
        )
    }

    private func activity(
        _ record: TaskRecord,
        phase: WorkspaceMergeRequest.Phase? = nil,
        agent: TaskAgentActivity = .idle,
        statuses: [WorkspaceSessionStatus] = [],
        pullRequest: TaskPullRequestState? = nil
    ) -> TaskMergeActivity? {
        TaskBoard.mergeActivity(
            record: record,
            request: phase.map { WorkspaceMergeRequest(pullRequest: link, repoPath: "/tmp", phase: $0) },
            pullRequestState: pullRequest,
            agent: agent,
            statuses: statuses
        )
    }

    @Test
    func theMergeOwnersRequestSaysWhatToasttyIsDoing() {
        let task = record()
        #expect(activity(task, phase: .merging(thenCleanUp: true)) == .merging)
        #expect(activity(task, phase: .awaitingChecks(acceptedHead: "abc", thenCleanUp: true)) == .waitingForChecks)
        #expect(activity(task, phase: .awaitingMerge) == .cleaningUp)
        #expect(activity(task, phase: .cleaningUp) == .cleaningUp)
        // A stopped cleanup is not activity; the stage reads its reason.
        #expect(activity(task, phase: .failed(reason: "dirty")) == nil)
    }

    @Test
    func theAgentChecksUntilItEndsATurnAfterTheRequest() {
        let task = record()
        // The prompt is queued: the agent's last status is older.
        #expect(activity(task, statuses: [status(.ready, at: requestedAt.addingTimeInterval(-5))]) == .checking)
        #expect(activity(task, agent: .working, statuses: [status(.working, at: requestedAt.addingTimeInterval(5))]) == .checking)
        // The skill reported back and stopped: the user decides again.
        #expect(activity(task, statuses: [status(.ready, at: requestedAt.addingTimeInterval(30))]) == nil)
        #expect(activity(task, agent: .needsInput, statuses: [status(.needsApproval, at: requestedAt.addingTimeInterval(5))]) == nil)
        #expect(activity(task, agent: .none) == nil)
        // A restored agent that has not reported yet is idle since its start:
        // only a merge accepted after that still waits for it.
        func starting(at date: Date) -> WorkspaceSessionStatus {
            var status = self.status(.idle, at: date)
            status.isStartingRestore = true
            status.startedAt = date
            status.statusUpdatedAt = nil
            return status
        }
        #expect(activity(task, agent: .starting, statuses: [starting(at: requestedAt.addingTimeInterval(30))]) == nil)
        #expect(activity(task, agent: .starting, statuses: [starting(at: requestedAt.addingTimeInterval(-5))]) == .checking)
        // Nothing to check once there is no acceptance, or GitHub merged it.
        #expect(activity(record(mergeRequested: false), agent: .working) == nil)
        #expect(activity(task, agent: .working, pullRequest: TaskPullRequestState(state: .merged)) == nil)
    }

    @Test
    func theDetailPaneOffersWhatFitsTheStage() {
        func item(_ stage: TaskStage, merge: TaskMergeActivity? = nil, pullRequest: Bool = true, record: TaskRecord? = nil) -> TaskBoardItem {
            TaskBoardItem(
                id: .task(UUID()),
                record: record ?? self.record(mergeRequested: false),
                title: "fix",
                taskSpaceWorkspaceID: UUID(),
                stage: stage,
                agent: .idle,
                hasOpenAgentPrompt: true,
                pullRequest: pullRequest ? link : nil,
                merge: merge,
                activityAt: requestedAt
            )
        }
        typealias Action = TaskBoardPresentation.DetailAction
        #expect(TaskBoardPresentation.detailActions(item(.needsYou(.review))) == [.merge, .mergeWithoutChecks, .archive])
        #expect(TaskBoardPresentation.detailActions(item(.running)) == [.merge, .mergeWithoutChecks, .archive])
        #expect(TaskBoardPresentation.detailActions(item(.running, merge: .checking)) == [.cancelMerge])
        #expect(TaskBoardPresentation.detailActions(item(.running, merge: .waitingForChecks)) == [.cancelMerge])
        #expect(TaskBoardPresentation.detailActions(item(.running, merge: .merging)) == [Action]())
        #expect(TaskBoardPresentation.detailActions(item(.needsYou(.readyForReview), pullRequest: false)) == [.markDone, .archive])
        #expect(TaskBoardPresentation.detailActions(item(.needsYou(.cleanupStopped(reason: "dirty")))) == [.cleanUp, .keepAsIs])
        #expect(TaskBoardPresentation.detailActions(item(.needsYou(.taskSpaceClosed))) == [.archive])
        for finished in [TaskStage.toShip, .done, .archived] {
            #expect(TaskBoardPresentation.detailActions(item(finished)).isEmpty)
        }
        // A managed release finishes through the agent's report.
        var release = record(mergeRequested: false)
        release.release = TaskRelease(childTaskIDs: [])
        #expect(TaskBoardPresentation.detailActions(item(.running, pullRequest: false, record: release)) == [.archive])

        // The done checkbox follows the same rule: a task the detail pane
        // offers to merge, or whose merge is under way, takes no done mark.
        #expect(item(.needsYou(.review)).acceptsDoneMark == false)
        #expect(item(.running, merge: .checking).acceptsDoneMark == false)
        #expect(item(.needsYou(.readyForReview), pullRequest: false).acceptsDoneMark)
        var closed = item(.needsYou(.review))
        closed.pullRequestState = TaskPullRequestState(state: .closed)
        closed.stage = .idle
        #expect(closed.acceptsDoneMark)
        // Cleanup after a merge GitHub reported is still the merge.
        var cleaningUp = item(.toShip, merge: .cleaningUp)
        cleaningUp.pullRequestState = TaskPullRequestState(state: .merged)
        #expect(cleaningUp.acceptsDoneMark == false)
        // A task space without a record keeps its checkbox.
        var watched = item(.needsYou(.review))
        watched.record = nil
        #expect(watched.acceptsDoneMark)

        var noAgent = item(.idle, pullRequest: false)
        noAgent.hasOpenAgentPrompt = false
        #if os(Linux)
        #expect(TaskBoardPresentation.detailActions(noAgent) == [.archive])
        #else
        #expect(TaskBoardPresentation.detailActions(noAgent) == [.markDone, .archive])
        #endif
    }

    /// A queued message that waits for something that does not end by
    /// itself says why on the task's line, in the words of a waiting merge.
    /// A wait that ends as the agent goes on, a stage whose own line matters
    /// more, and a merge keep the line as it was.
    @Test func aHeldMessageSaysWhyOnTheTasksLine() {
        let typedAt = requestedAt.addingTimeInterval(-30)
        let time = typedAt.formatted(date: .omitted, time: .shortened)
        func item(
            _ stage: TaskStage, hold: TaskPromptHold?, count: Int = 1, merge: TaskMergeActivity? = nil, mergeFailed: Bool = false
        ) -> TaskBoardItem {
            var record = self.record(mergeRequested: false)
            record.queuedMessages = (0..<count).map { index in
                var message = TaskQueuedMessage(text: "Rebase on main", from: "the coordinator", queuedAt: requestedAt)
                if let hold {
                    message.promptWait = TaskPromptWait(
                        since: requestedAt, hold: index == 0 ? hold : .otherMessage, typedAt: hold == .possibleDraft ? typedAt : nil
                    )
                }
                return message
            }
            if mergeFailed {
                record.mergeFailure = TaskMergeFailure(at: requestedAt, reason: "checks failed", cause: .refused)
            }
            return TaskBoardItem(
                id: .task(record.id), record: record, title: "fix", taskSpaceWorkspaceID: UUID(), stage: stage,
                agent: .idle, hasOpenAgentPrompt: true, pullRequest: link, merge: merge, activityAt: requestedAt
            )
        }
        let typed = "Message waits: you typed in the agent's terminal at \(time), and that text can still be at its prompt"
        for stage in [TaskStage.running, .idle, .needsYou(.agentFinished), .needsYou(.review), .needsYou(.readyForReview)] {
            #expect(TaskBoardPresentation.statusLine(item(stage, hold: .possibleDraft)) == typed, "\(stage)")
            #expect(TaskBoardPresentation.tasksViewStatusLine(item(stage, hold: .possibleDraft)) == typed, "\(stage)")
            #expect(RemoteTaskBoardProjection.rowSummary(item(stage, hold: .possibleDraft)) == typed, "\(stage)")
        }
        #expect(TaskBoardPresentation.statusLine(item(.idle, hold: .possibleDraft, count: 3)).hasPrefix("3 messages wait: you typed"))
        #expect(TaskBoardPresentation.statusLine(item(.idle, hold: .agentNotRunning)) == "Message waits: no agent runs in the task")
        #expect(TaskBoardPresentation.statusLine(item(.idle, hold: .turnCutOff))
            == "Message waits: a quit cut off the agent's last turn, and the agent has not started a new one")

        // Waits that end as the agent goes on, or that the stage's line
        // already explains.
        for hold in [TaskPromptHold.agentStarting, .agentWorking, .agentAsks, .otherMessage, .agentStopped, .taskQuestion, nil] {
            #expect(TaskBoardPresentation.statusLine(item(.idle, hold: hold)) == "The agent · idle", "\(String(describing: hold))")
        }
        // A stage whose own line matters more, a merge and a stopped merge.
        #expect(TaskBoardPresentation.statusLine(item(.needsYou(.agentError), hold: .possibleDraft)) == "The agent stopped with an error")
        #expect(TaskBoardPresentation.statusLine(item(.done, hold: .agentNotRunning)) == "Done")
        #expect(TaskBoardPresentation.statusLine(item(.running, hold: .possibleDraft, merge: .checking)) == "Merging…")
        #expect(TaskBoardPresentation.statusLine(item(.needsYou(.review), hold: .possibleDraft, mergeFailed: true)) == "⚠ merge stopped")
        // It goes before a pull request that GitHub could not read, as on the
        // sidebar row; the detail pane still says why.
        var unread = item(.needsYou(.review), hold: .possibleDraft)
        unread.pullRequestLookupProblem = .ghMissing
        #expect(TaskBoardPresentation.statusLine(unread) == typed)
        #expect(TaskBoardPresentation.stageDescription(unread).why.hasPrefix("gh is not installed"))
        unread = item(.needsYou(.review), hold: .agentWorking)
        unread.pullRequestLookupProblem = .ghMissing
        #expect(TaskBoardPresentation.statusLine(unread) == "⚠ install gh to check the PR")
    }

    @Test func markDoneRequiresLiveAgentsAtAnOpenPrompt() {
        let ready = status(.ready, at: requestedAt)
        let idle = status(.idle, at: requestedAt)
        var stopped = ready
        stopped.isActive = false
        var process = ready
        process.agent = .processWatch
        var resuming = ready
        resuming.projection = .resuming
        #expect(TaskBoard.hasOpenAgentPrompt([ready, idle]))
        #expect(TaskBoard.hasOpenAgentPrompt([idle, process, stopped]))
        #expect(!TaskBoard.hasOpenAgentPrompt([]))
        #expect(!TaskBoard.hasOpenAgentPrompt([process, stopped]))
        #expect(!TaskBoard.hasOpenAgentPrompt([ready, resuming]))
        for kind in [SessionStatusKind.working, .needsApproval, .error] {
            #expect(!TaskBoard.hasOpenAgentPrompt([idle, status(kind, at: requestedAt)]))
        }
    }

    @Test func aMergedPreparePullRequestLeavesTheReleaseRunning() {
        var release = record(mergeRequested: false)
        release.release = TaskRelease(childTaskIDs: [])
        release.mergedAt = requestedAt
        let live = TaskLiveFacts(taskSpaceOpen: true, agent: .working, pullRequest: TaskPullRequestState(state: .merged))
        #expect(TaskStage.derive(TaskStageFacts(record: release), live: live, releaseTagsConfigured: true) == .running)

        release.shippedAt = requestedAt
        release.release?.completion = .init(reportedAt: requestedAt, tags: [
            .init(tag: "worker-v1", taskIDs: []),
            .init(tag: "bundle-v1", taskIDs: []),
        ])
        let item = TaskBoardItem(
            id: .task(release.id), record: release, title: release.title, stage: .done,
            agent: .idle, activityAt: requestedAt
        )
        #expect(TaskBoardPresentation.stageDescription(item).why == "shipped in worker-v1, bundle-v1")
    }

    /// The sidebar's and the Tasks view's context menus, and the detail
    /// pane's buttons, all come from this one list.
    @Test
    func aTasksMenuOffersWhereToGoAndTheDetailPanesActions() {
        typealias Menu = TaskBoardPresentation.MenuItem
        let space = UUID()
        let task = record(mergeRequested: false)
        let pullRequest = Menu.openPullRequest(number: 7, url: URL(string: link.url)!)
        func item(
            _ stage: TaskStage,
            merge: TaskMergeActivity? = nil,
            pullRequest: Bool = true,
            taskSpace: UUID? = space,
            record: TaskRecord? = nil
        ) -> TaskBoardItem {
            let record = record ?? task
            return TaskBoardItem(
                id: .task(record.id), record: record, title: "fix", taskSpaceWorkspaceID: taskSpace,
                stage: stage, agent: .idle, hasOpenAgentPrompt: true,
                pullRequest: pullRequest ? link : nil, merge: merge, activityAt: requestedAt
            )
        }
        func menu(_ item: TaskBoardItem, current: UUID? = nil, mergeShortcut: Bool = false) -> [[Menu]] {
            TaskBoardPresentation.menuItems(item, currentWorkspaceID: current, showsMergeShortcut: mergeShortcut)
        }

        // Running with a pull request: go to the task space or the PR, then
        // merge or archive.
        #expect(menu(item(.running)) == [
            [.openTaskSpace(workspaceID: space), pullRequest],
            [.action(.merge, taskID: task.id), .action(.mergeWithoutChecks, taskID: task.id), .action(.archive, taskID: task.id)],
        ])
        // The window shows the task space: no Open Task Space, and Merge
        // shows Option+Shift+M, which runs it there.
        #expect(menu(item(.running), current: space, mergeShortcut: true) == [
            [pullRequest],
            [.action(.merge, taskID: task.id, showsShortcut: true), .action(.mergeWithoutChecks, taskID: task.id), .action(.archive, taskID: task.id)],
        ])
        // Without a ready Merge button the shortcut does nothing, so the
        // hint stays off.
        #expect(menu(item(.running), current: space).joined().contains(.action(.merge, taskID: task.id)))
        // On Linux, a working or approval-pending agent only gets Archive.
        #if os(Linux)
        #expect(menu(item(.running, pullRequest: false)) == [
            [.openTaskSpace(workspaceID: space)],
            [.action(.archive, taskID: task.id)],
        ])
        #expect(menu(item(.needsYou(.agentNeedsInput), pullRequest: false)) == [
            [.openTaskSpace(workspaceID: space)],
            [.action(.archive, taskID: task.id)],
        ])
        #else
        for stage in [TaskStage.running, .needsYou(.agentNeedsInput)] {
            #expect(menu(item(stage, pullRequest: false)) == [
                [.openTaskSpace(workspaceID: space)],
                [.action(.markDone, taskID: task.id), .action(.archive, taskID: task.id)],
            ])
        }
        #endif
        #expect(menu(item(.needsYou(.awaitingReply), pullRequest: false)) == [
            [.openTaskSpace(workspaceID: space)],
            [.action(.markDone, taskID: task.id), .action(.archive, taskID: task.id)],
        ])
        // The task space closed: archive or delete the task.
        #expect(menu(item(.needsYou(.taskSpaceClosed), taskSpace: nil)) == [
            [pullRequest],
            [.action(.archive, taskID: task.id), .delete(taskID: task.id)],
        ])
        // Nothing to run while Toastty merges, or once the task finished.
        #expect(menu(item(.running, merge: .merging)) == [[.openTaskSpace(workspaceID: space), pullRequest]])
        #if os(Linux)
        // On Linux a finished task, merged or marked done, can hand its
        // context to a new task; an archived one cannot.
        #expect(menu(item(.done, pullRequest: false, taskSpace: nil)) == [[.continueAsNewTask(taskID: task.id)]])
        #expect(menu(item(.toShip, taskSpace: nil)) == [[pullRequest], [.continueAsNewTask(taskID: task.id)]])
        #else
        #expect(menu(item(.done, pullRequest: false, taskSpace: nil)).isEmpty)
        #endif
        #expect(menu(item(.archived, taskSpace: nil)) == [[pullRequest]])
        // Each stage's actions are the detail pane's, in its order.
        for stage in [TaskStage.running, .needsYou(.review), .needsYou(.cleanupStopped(reason: "dirty")), .toShip] {
            let actions = menu(item(stage)).flatMap { $0 }.compactMap { menuItem -> TaskBoardPresentation.DetailAction? in
                if case .action(let action, _, _) = menuItem { return action }
                return nil
            }
            #expect(actions == TaskBoardPresentation.detailActions(item(stage)))
        }

        // A task space without a task record can become a task.
        let untracked = TaskBoardItem(
            id: .taskSpace(space), record: nil, title: "scratch", taskSpaceWorkspaceID: space,
            stage: .running, agent: .idle, activityAt: requestedAt
        )
        #expect(menu(untracked) == [[.openTaskSpace(workspaceID: space), .trackAsTask(workspaceID: space)]])
    }

    @Test
    func aStartingTasksMenuRetriesWhatFailedOrDeletesIt() {
        typealias Menu = TaskBoardPresentation.MenuItem
        let base = record(mergeRequested: false)
        func setupMenu(_ setup: TaskSetupState, startWork: TaskStartWorkState? = nil) -> [[Menu]] {
            var task = base
            task.setup = setup
            if let startWork {
                task.startWork = TaskStartWork(branchPrefix: "feat", requestedAt: requestedAt)
                task.startWork?.state = startWork
            }
            let stage = TaskStage.derive(TaskStageFacts(record: task), live: TaskLiveFacts(taskSpaceOpen: true), releaseTagsConfigured: false)
            #expect(stage.isBeforeStart)
            let item = TaskBoardItem(id: .task(task.id), record: task, title: "fix", stage: stage, agent: .none, activityAt: requestedAt)
            return TaskBoardPresentation.menuItems(item)
        }
        let id = base.id
        #expect(setupMenu(.setupFailed(reason: "no agent")) == [[.retry(taskID: id, title: "Retry Setup"), .delete(taskID: id)]])
        #expect(setupMenu(.needsWorkspace(reason: "pick one")) == [[.delete(taskID: id)]])
        #expect(setupMenu(.routing) == [[.delete(taskID: id)]])
        #expect(setupMenu(.started, startWork: .failed(reason: "fork failed")) == [[.retry(taskID: id, title: "Retry Move"), .delete(taskID: id)]])
    }

    @Test
    func theTasksViewSelectionMovesThroughTheRowsItShows() {
        let rows = (0..<4).map { _ in TaskBoardItem.Subject.task(UUID()) }
        let hidden = TaskBoardItem.Subject.task(UUID())
        func move(_ selected: TaskBoardItem.Subject?, _ offset: Int) -> TaskBoardItem.Subject? {
            TasksViewSections.selection(movingFrom: selected, by: offset, in: rows)
        }
        #expect(move(rows[1], 1) == rows[2])
        #expect(move(rows[1], -1) == rows[0])
        // Nothing past either end.
        #expect(move(rows[3], 1) == nil)
        #expect(move(rows[0], -1) == nil)
        // A selection the list does not show starts from an end.
        #expect(move(hidden, 1) == rows[0])
        #expect(move(nil, -1) == rows[3])

        func replace(_ selected: TaskBoardItem.Subject, after: [TaskBoardItem.Subject]) -> TaskBoardItem.Subject? {
            TasksViewSections.selection(replacing: selected, before: rows, after: after)
        }
        // The next row takes over, or the previous one for the last row.
        #expect(replace(rows[1], after: [rows[0], rows[2], rows[3]]) == rows[2])
        #expect(replace(rows[3], after: [rows[0], rows[1], rows[2]]) == rows[2])
        // A next row that left too is skipped.
        #expect(replace(rows[1], after: [rows[0], rows[3]]) == rows[3])
        #expect(replace(rows[1], after: []) == nil)
        // A row the list never showed keeps its selection.
        #expect(replace(hidden, after: rows) == nil)
    }

    @Test
    func projectsWithTheSameTitleKeepSeparateReleaseLanes() {
        func shipped(root: String, workspaceID: UUID) -> TaskBoardItem {
            var task = record(mergeRequested: false)
            task.projectRoot = root
            return TaskBoardItem(
                id: .task(UUID()), record: task, title: "fix", projectWorkspaceID: workspaceID,
                projectTitle: "app", stage: .toShip, agent: .none, activityAt: requestedAt
            )
        }
        let first = UUID(), second = UUID()
        let items = [shipped(root: "/a/app", workspaceID: first), shipped(root: "/b/app", workspaceID: second)]
        let sidebar = SidebarStatusSections.make(items)
        #expect(Set(sidebar.toShip.map(\.id)) == ["/a/app", "/b/app"])
        let view = TasksViewSections.make(items)
        #expect(Set(view.toShip.map(\.id)) == ["/a/app", "/b/app"])
    }

    @Test
    func theSidebarListsEachProjectsLatestTasksToShip() {
        let toastty = UUID(), website = UUID()
        func shipped(
            _ title: String,
            mergedMinutesAgo: Double?,
            project: UUID = toastty,
            root: String = "/repos/toastty",
            taskSpace: UUID? = nil,
            stage: TaskStage = .toShip
        ) -> TaskBoardItem {
            var task = TaskRecord(createdAt: requestedAt.addingTimeInterval(-86_400), text: title, title: title, slug: title, source: .cli, setup: .started)
            task.projectRoot = root
            task.mergedAt = mergedMinutesAgo.map { requestedAt.addingTimeInterval(-$0 * 60) }
            return TaskBoardItem(
                id: .task(task.id), record: task, title: title, taskSpaceWorkspaceID: taskSpace,
                projectWorkspaceID: project, projectTitle: (root as NSString).lastPathComponent,
                stage: stage, agent: .none, activityAt: requestedAt.addingTimeInterval(-90 * 60)
            )
        }
        func titles(_ items: [TaskBoardItem]) -> [String] { items.map(\.title) }
        func card(_ items: [TaskBoardItem], projectWorkspaceID: UUID, shownTaskSpaceIDs: Set<UUID> = []) -> SidebarRecentToShip {
            SidebarRecentToShip.card(items, projectWorkspaceID: projectWorkspaceID, shownTaskSpaceIDs: shownTaskSpaceIDs)
        }

        // No To ship tasks: no rows, and no lane.
        let done = shipped("released", mergedMinutesAgo: 1, stage: .done)
        #expect(card([done], projectWorkspaceID: toastty) == SidebarRecentToShip())
        #expect(SidebarStatusSections.make([done]).toShip.isEmpty)

        // One task, and three: every task shows and nothing is hidden.
        let one = card([shipped("menus", mergedMinutesAgo: 5), done], projectWorkspaceID: toastty)
        #expect(titles(one.shown) == ["menus"])
        #expect(one.hidden.isEmpty)
        let three = [
            shipped("oldest", mergedMinutesAgo: 60),
            shipped("newest", mergedMinutesAgo: 1),
            shipped("middle", mergedMinutesAgo: 30),
        ]
        #expect(titles(card(three, projectWorkspaceID: toastty).shown) == ["newest", "middle", "oldest"])
        #expect(card(three, projectWorkspaceID: toastty).hidden.isEmpty)

        // Five: the three newest merges show and "Show 2 more" selects the
        // newest of the rest. A task without a merge time uses its latest
        // change, here 90 minutes ago.
        let five = three + [shipped("no merge time", mergedMinutesAgo: nil), shipped("ancient", mergedMinutesAgo: 600)]
        let fiveCard = card(five, projectWorkspaceID: toastty)
        #expect(titles(fiveCard.shown) == ["newest", "middle", "oldest"])
        #expect(titles(fiveCard.hidden) == ["no merge time", "ancient"])

        // A task whose task space row the card shows, such as one whose
        // agent works, is left out of the card's rows. A quiet task space
        // leaves the card, so its task gets a row. In Status the task is one
        // of the lane's rows, drawn as its task space row.
        let openSpace = UUID()
        let open = shipped("still open", mergedMinutesAgo: 0, taskSpace: openSpace)
        let withOpen = card(five + [open], projectWorkspaceID: toastty, shownTaskSpaceIDs: [openSpace])
        #expect(titles(withOpen.shown) == ["newest", "middle", "oldest"])
        #expect(withOpen.hidden.count == 2)
        let withQuiet = card(five + [open], projectWorkspaceID: toastty)
        #expect(titles(withQuiet.shown) == ["still open", "newest", "middle"])
        #expect(withQuiet.hidden.count == 3)
        let lane = SidebarStatusSections.make(five + [open]).toShip.first
        #expect(lane?.count == 6)
        #expect(lane.map { titles($0.recent.shown) } == ["still open", "newest", "middle"])
        #expect(lane?.recent.hidden.count == 3)

        // Two projects keep their own rows, in the card and in Status.
        let other = shipped("pricing", mergedMinutesAgo: 2, project: website, root: "/repos/website")
        let both = five + [other]
        #expect(titles(card(both, projectWorkspaceID: website).shown) == ["pricing"])
        #expect(titles(card(both, projectWorkspaceID: toastty).shown) == ["newest", "middle", "oldest"])
        let lanes = SidebarStatusSections.make(both).toShip
        #expect(lanes.map(\.projectTitle) == ["toastty", "website"])
        #expect(lanes.map { titles($0.recent.shown) } == [["newest", "middle", "oldest"], ["pricing"]])
        #expect(lanes.map(\.recent.hidden.count) == [2, 0])
    }

    @Test
    func statusLinesNameTheMergeAndTheStoppedCleanup() {
        var item = TaskBoardItem(
            id: .task(UUID()),
            record: record(),
            title: "fix",
            stage: .running,
            agent: .working,
            merge: .waitingForChecks,
            activityAt: requestedAt
        )
        #expect(TaskBoardPresentation.statusLine(item) == "Waiting for checks")
        item.merge = .checking
        #expect(TaskBoardPresentation.statusLine(item) == "Merging…")
        item.merge = nil
        item.stage = .needsYou(.cleanupStopped(reason: "dirty"))
        #expect(TaskBoardPresentation.statusLine(item) == "Merged · clean up?")
        item.record?.cleanup = TaskCleanup(kind: .archive, problem: "dirty")
        #expect(TaskBoardPresentation.statusLine(item) == "⚠ archive stopped")
        #expect(TaskBoardPresentation.stageDescription(item) == ("Needs you", "dirty"))
    }

    @Test
    func theArchiveAlertSaysWhatGoesAndWhatStays() {
        let task = TaskRecord(
            createdAt: requestedAt,
            text: "fix",
            title: "fix",
            slug: "fix",
            source: .cli,
            setup: .started,
            operation: TaskOperation(taskSpace: TaskOperation.TaskSpace(workspaceID: UUID(), panelID: UUID()))
        )
        var check = TaskArchiveCheck(
            hasWorktree: true,
            detached: false,
            branch: "fix/fix",
            uncommittedFiles: 0,
            unpushedCommits: 0,
            pullRequest: link,
            agentSessions: 1,
            unsavedDocuments: 0
        )
        #expect(TaskActions.archiveSummary(record: task, check: check) == [
            "Closes the task space and ends its 1 agent session.",
            "Removes the worktree.",
            "Deletes the local branch fix/fix. It stays on the remote.",
        ])
        check.uncommittedFiles = 2
        check.unpushedCommits = 3
        check.agentSessions = 0
        #expect(TaskActions.archiveSummary(record: task, check: check) == [
            "Closes the task space.",
            "Removes the worktree and its 2 uncommitted files.",
            "Keeps the branch fix/fix: 3 of its commits are on no remote branch.",
        ])
        #expect(TaskCoordinator.archiveRefusal(check, options: TaskArchiveOptions())?.contains("2 uncommitted files") == true)
        #expect(TaskCoordinator.archiveRefusal(check, options: TaskArchiveOptions(discardChanges: true)) == nil)
        // Unpushed commits on the branch only keep the branch; commits that
        // only the worktree's HEAD holds stop the archive.
        check.uncommittedFiles = 0
        #expect(TaskCoordinator.archiveRefusal(check, options: TaskArchiveOptions()) == nil)
        check.orphanedCommits = 2
        #expect(TaskCoordinator.archiveRefusal(check, options: TaskArchiveOptions())?.contains("2 commits on no branch") == true)
        #expect(TaskCoordinator.archiveRefusal(check, options: TaskArchiveOptions(deleteUnpushedCommits: true)) == nil)
        #expect(TaskActions.archiveSummary(record: task, check: check).contains("2 commits at the worktree's HEAD are on no branch, remote branch or tag."))
    }

    @Test func completeSummaryNamesWhatClosesAndWhatStays() {
        #expect(TaskActions.completeSummary(TaskCoordinator.CompleteCheck(
            hasTaskSpace: true, agentSessions: 1, unsavedDocuments: 0, worktreePath: nil
        )) == ["Moves the task to Done.", "Closes the task space and ends its 1 agent session."])
        #expect(TaskActions.completeSummary(TaskCoordinator.CompleteCheck(
            hasTaskSpace: false, agentSessions: 0, unsavedDocuments: 0, worktreePath: "/repo-fix"
        )) == ["Moves the task to Done.", "Keeps the worktree at /repo-fix."])
    }

    @Test
    func remoteTagsMapToTheCommitsTheyName() {
        let output = """
        1111111111111111111111111111111111111111\trefs/tags/v1.0
        2222222222222222222222222222222222222222\trefs/tags/v1.1
        3333333333333333333333333333333333333333\trefs/tags/v1.1^{}
        4444444444444444444444444444444444444444\trefs/heads/main
        """
        #expect(TaskCoordinator.remoteTagCommits(output) == [
            "v1.0": "1111111111111111111111111111111111111111",
            "v1.1": "3333333333333333333333333333333333333333",
        ])
    }
}
