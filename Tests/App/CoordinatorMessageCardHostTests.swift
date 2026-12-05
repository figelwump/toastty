@testable import ConversationUI
import CoreState
import Foundation
import RemoteProtocol
import Testing
@testable import ToasttyApp

/// The Mac's side of the coordinator's cards: whether a card's Merge or
/// Complete Task may run when the user clicks it, and the checks that a
/// card's task carries.
///
/// Failure modes covered: a Merge that runs for a task that is gone or is
/// a watched task space; for another pull request than the card showed;
/// for a task whose Merge control no longer offers the merge with one
/// click (a blocker, a merge under way, a merged pull request) or whose
/// task space closed; a Complete Task that runs for a task that gained a
/// pull request or is no longer ready; checks of a closed or merged pull
/// request shown; a stopped card's Retry, Clean Up or Archive that runs
/// for a task that no longer stops, no longer offers it, or stops for
/// another reason, or that runs another card's action; an Archive Task…
/// on a card with only Reply that runs once the card shows another button,
/// once the record no longer offers the archive, or for another task; a
/// task's reason or
/// a release's tags left out of the summary that cards and phones read; a
/// release that has not reported its tags drawn as released.
@MainActor
struct CoordinatorMessageCardHostTests {
    private static let taskID = UUID(uuidString: "DB714709-3A70-4557-9319-0A10D54A7FC6")!
    private static let workspaceID = UUID(uuidString: "EEA35145-558A-4C0B-9DE1-B60ED4C81D60")!
    private static let merge = RemoteTaskActionItem(action: .merge, title: "Merge PR #506")

    private static func task(
        hasRecord: Bool = true,
        pullRequest: Int? = 506,
        pullRequestState: RemoteTaskPullRequestState = .open,
        taskSpaceWorkspaceID: UUID? = workspaceID,
        mergeControl: RemoteTaskMergeControl? = RemoteTaskMergeControl(kind: .merge, title: "Merge PR #506", action: merge)
    ) -> RemoteTaskSummary {
        RemoteTaskSummary(
            id: taskID, hasRecord: hasRecord, title: "Fix the dot", group: .needsYou, mark: .review,
            statusLine: "Merging PR #506…", stageTitle: "Needs you", stageReason: "review",
            taskSpaceWorkspaceID: taskSpaceWorkspaceID,
            pullRequest: pullRequest.map {
                RemoteTaskPullRequest(
                    number: $0, url: URL(string: "https://github.com/example/toastty/pull/\($0)")!, state: pullRequestState
                )
            },
            activityAt: Date(timeIntervalSince1970: 0),
            mergeControl: mergeControl
        )
    }

    @Test func theMergeRunsWhileTheRecordOffersItForTheSamePullRequest() {
        #expect(CoordinatorMessageCardHost.actionCheck(Self.merge, shown: Self.task(), current: Self.task())
            == .merge(workspaceID: Self.workspaceID))
    }

    @Test func theMergeRefusesWhatTheRecordNoLongerOffers() {
        let shown = Self.task()
        let refusals: [(RemoteTaskSummary?, String)] = [
            (nil, "Toastty no longer has this task."),
            (Self.task(hasRecord: false), "Toastty no longer has this task."),
            (Self.task(pullRequest: 507), "The task's pull request is now PR #507."),
            (Self.task(pullRequest: nil), "The task no longer has a pull request."),
            (Self.task(mergeControl: RemoteTaskMergeControl(
                kind: .openPullRequest, title: "Open PR #506", detail: "Checks failing", menu: [Self.merge]
            )), "The task does not offer this merge now: Merging PR #506…"),
            (Self.task(mergeControl: RemoteTaskMergeControl(kind: .merging, title: "Merging PR #506…")),
             "The task does not offer this merge now: Merging PR #506…"),
            (Self.task(mergeControl: RemoteTaskMergeControl(kind: .done, title: "Done · PR #506")),
             "The task does not offer this merge now: Merging PR #506…"),
            (Self.task(taskSpaceWorkspaceID: nil, mergeControl: nil), "The task does not offer this merge now: Merging PR #506…"),
            // Closed while the card showed it open: the top bar still reads
            // Merge, as GitHub reports no blocker for a closed pull request,
            // and the card's rule does not.
            (Self.task(pullRequestState: .closed), "The task does not offer this merge now: Merging PR #506…"),
            (Self.task(pullRequestState: .merged), "The task does not offer this merge now: Merging PR #506…"),
        ]
        for (current, message) in refusals {
            #expect(CoordinatorMessageCardHost.actionCheck(Self.merge, shown: shown, current: current) == .refuse(message))
        }
    }

    private static let complete = RemoteTaskActionItem(action: .markDone, title: "Complete Task")
    private static let completeControl = RemoteTaskMergeControl(kind: .completeTask, title: "Complete Task", action: complete)

    @Test func completeTaskRunsWhileTheRecordOffersItForATaskWithoutAPullRequest() {
        let ready = Self.task(pullRequest: nil, mergeControl: Self.completeControl)
        #expect(CoordinatorMessageCardHost.actionCheck(Self.complete, shown: ready, current: ready) == .complete(taskID: Self.taskID))

        let refusals: [(RemoteTaskSummary?, String)] = [
            (nil, "Toastty no longer has this task."),
            (Self.task(pullRequest: 512, mergeControl: Self.completeControl), "The task's pull request is now PR #512."),
            (Self.task(pullRequest: nil, mergeControl: RemoteTaskMergeControl(kind: .archive, title: "Archive Task…")),
             "The task does not offer Complete Task now: Merging PR #506…"),
            (Self.task(pullRequest: nil, mergeControl: RemoteTaskMergeControl(kind: .done, title: "Done")),
             "The task does not offer Complete Task now: Merging PR #506…"),
        ]
        for (current, message) in refusals {
            #expect(CoordinatorMessageCardHost.actionCheck(Self.complete, shown: ready, current: current) == .refuse(message))
        }
        // A card's Merge does not run a task's Complete Task, nor the other
        // way round.
        #expect(CoordinatorMessageCardHost.actionCheck(Self.merge, shown: ready, current: ready)
            == .refuse("The task does not offer this merge now: Merging PR #506…"))
        #expect(CoordinatorMessageCardHost.actionCheck(Self.complete, shown: Self.task(), current: Self.task())
            == .refuse("The task does not offer Complete Task now: Merging PR #506…"))
    }

    /// The card leaves out the checks' mark when the Merge control's
    /// blocker says the same; it compares the Mac's own words for them.
    @Test func theCardKnowsTheMacsWordsForBlockersOfTheChecks() {
        #expect(PullRequestMergeBlocker.checksFailing.label == ToasttyReviewCard.checksFailingBlocker)
        #expect(PullRequestMergeBlocker.checksRunning.label == ToasttyReviewCard.checksRunningBlocker)
    }

    /// The card shows GitHub's checks while the pull request is open.
    @Test func aTasksPullRequestCarriesItsChecksWhileOpen() {
        func item(_ state: TaskPullRequestState?) -> TaskBoardItem {
            TaskBoardItem(
                id: .task(Self.taskID),
                title: "Fix the dot",
                stage: .needsYou(.review),
                agent: .idle,
                pullRequest: WorkspacePullRequestLink(annotationURL: "https://github.com/example/toastty/pull/506"),
                pullRequestState: state,
                activityAt: Date(timeIntervalSince1970: 0)
            )
        }
        let open = TaskPullRequestState(state: .open, mergeability: PullRequestMergeability(mergeState: .clean, checks: .passing))
        #expect(RemoteTaskBoardProjection.pullRequest(item(open))?.checks == .passing)
        let failing = TaskPullRequestState(state: .open, mergeability: PullRequestMergeability(mergeState: .unstable, checks: .failing))
        #expect(RemoteTaskBoardProjection.pullRequest(item(failing))?.checks == .failing)
        let noChecks = TaskPullRequestState(state: .open, mergeability: PullRequestMergeability(mergeState: .clean))
        #expect(RemoteTaskBoardProjection.pullRequest(item(noChecks))?.checks == nil)
        let merged = TaskPullRequestState(state: .merged, mergeability: PullRequestMergeability(mergeState: .clean, checks: .passing))
        #expect(RemoteTaskBoardProjection.pullRequest(item(merged))?.checks == nil)
        #expect(RemoteTaskBoardProjection.pullRequest(item(nil))?.checks == nil)
    }

    /// After a relaunch the board has no answer from GitHub for a finished
    /// task. Its record keeps the merge, so its card still says that the
    /// pull request merged.
    @Test func aRecordedMergeIsAMergedPullRequestWithoutGitHubsAnswer() {
        var record = TaskRecord(createdAt: Date(), text: "Fix the dot", title: "Fix the dot", slug: "fix-the-dot", source: .cli)
        record.pullRequestURL = "https://github.com/example/toastty/pull/506"
        let item = TaskBoardItem(
            id: .task(record.id), record: record, title: "Fix the dot", stage: .done, agent: .idle,
            pullRequest: WorkspacePullRequestLink(annotationURL: "https://github.com/example/toastty/pull/506"),
            activityAt: Date(timeIntervalSince1970: 0)
        )
        #expect(RemoteTaskBoardProjection.pullRequest(item)?.state == nil)
        var merged = item
        merged.record?.mergedAt = Date(timeIntervalSince1970: 60)
        #expect(RemoteTaskBoardProjection.pullRequest(merged)?.state == .merged)
        // GitHub's answer, when there is one, stays the source.
        merged.pullRequestState = TaskPullRequestState(state: .closed)
        #expect(RemoteTaskBoardProjection.pullRequest(merged)?.state == .closed)
    }

    // MARK: - Stopped cards

    private static let retry = RemoteTaskActionItem(action: .retry, title: "Retry Setup")
    private static let cleanUp = RemoteTaskActionItem(action: .cleanUp, title: "Clean Up")
    private static let archive = RemoteTaskActionItem(action: .archive, title: "Archive…")

    private static func stopped(
        _ attention: RemoteTaskAttention?, group: RemoteTaskGroup = .needsYou, actions: [RemoteTaskActionItem]
    ) -> RemoteTaskSummary {
        var task = Self.task(pullRequest: nil, mergeControl: nil)
        task.group = group
        task.mark = nil
        task.statusLine = "⚠ setup failed"
        task.attention = attention
        task.actions = actions
        return task
    }

    @Test func aStoppedCardsActionRunsWhileTheTaskStillStopsAndOffersIt() {
        let setupFailed = Self.stopped(.setupFailed, actions: [Self.retry])
        #expect(CoordinatorMessageCardHost.actionCheck(Self.retry, shown: setupFailed, current: setupFailed)
            == .stopped(.retry, taskID: Self.taskID))
        let cleanup = Self.stopped(.cleanupStopped, actions: [Self.cleanUp])
        #expect(CoordinatorMessageCardHost.actionCheck(Self.cleanUp, shown: cleanup, current: cleanup)
            == .stopped(.cleanUp, taskID: Self.taskID))
        let closed = Self.stopped(.taskSpaceClosed, actions: [Self.archive])
        #expect(CoordinatorMessageCardHost.actionCheck(Self.archive, shown: closed, current: closed)
            == .stopped(.archive, taskID: Self.taskID))

        let refusals: [(RemoteTaskSummary?, String)] = [
            (nil, "Toastty no longer has this task."),
            // The retry ran from elsewhere: the task runs again.
            (Self.stopped(nil, group: .running, actions: [Self.retry]), "The task does not offer Retry Setup now: ⚠ setup failed"),
            // It stops for another reason now, which Retry does not answer.
            (Self.stopped(.agentError, actions: [Self.retry]), "The task does not offer Retry Setup now: ⚠ setup failed"),
            (Self.stopped(.setupFailed, actions: []), "The task does not offer Retry Setup now: ⚠ setup failed"),
        ]
        for (current, message) in refusals {
            #expect(CoordinatorMessageCardHost.actionCheck(Self.retry, shown: setupFailed, current: current) == .refuse(message))
        }
        // A stopped card's action does not run another stop's action, and
        // Archive is no review card's action.
        #expect(CoordinatorMessageCardHost.actionCheck(Self.cleanUp, shown: setupFailed, current: Self.stopped(.setupFailed, actions: [Self.retry, Self.cleanUp]))
            == .refuse("The task does not offer Clean Up now: ⚠ setup failed"))
        #expect(CoordinatorMessageCardHost.actionCheck(Self.archive, shown: Self.task(), current: Self.task())
            == .refuse("The task does not offer Archive now: Merging PR #506…"))
    }

    // MARK: - Archive Task… on a card with only Reply

    private static let archiveTask = RemoteTaskActionItem(action: .archive, title: "Archive Task…")
    private static let reviewCard = CoordinatorMessageCard(id: "review-dot", taskID: taskID, kindName: "review", text: "")

    @Test func archiveTaskRunsWhileTheCardStillShowsOnlyReply() {
        let failing = Self.task(mergeControl: RemoteTaskMergeControl(
            kind: .openPullRequest, title: "Open PR #506", detail: "Checks failing", menu: [Self.merge, Self.archiveTask]
        ))
        #expect(CoordinatorMessageCardHost.actionCheck(Self.archiveTask, shown: failing, current: failing, card: Self.reviewCard)
            == .stopped(.archive, taskID: Self.taskID))
        let noPullRequest = Self.task(pullRequest: nil, mergeControl: RemoteTaskMergeControl(
            kind: .archive, title: "Archive Task…", action: Self.archiveTask
        ))
        #expect(CoordinatorMessageCardHost.actionCheck(Self.archiveTask, shown: noPullRequest, current: noPullRequest, card: Self.reviewCard)
            == .stopped(.archive, taskID: Self.taskID))

        let refusals: [(RemoteTaskSummary?, String)] = [
            (nil, "Toastty no longer has this task."),
            // The checks passed: the card offers Merge now.
            (Self.task(mergeControl: RemoteTaskMergeControl(kind: .merge, title: "Merge PR #506", action: Self.merge, menu: [Self.archiveTask])),
             "The card now offers Merge PR #506 instead. Nothing was archived."),
            (Self.task(pullRequest: 507), "The task's pull request is now PR #507."),
            // The record no longer offers the archive.
            (Self.task(mergeControl: RemoteTaskMergeControl(kind: .openPullRequest, title: "Open PR #506", menu: [Self.merge])),
             "The task does not offer Archive Task now: Merging PR #506…"),
        ]
        for (current, message) in refusals {
            #expect(CoordinatorMessageCardHost.actionCheck(Self.archiveTask, shown: failing, current: current, card: Self.reviewCard)
                == .refuse(message))
        }
        // A card of another task never archives this one.
        let other = CoordinatorMessageCard(id: "other", taskID: UUID(), kindName: "review", text: "")
        #expect(CoordinatorMessageCardHost.actionCheck(Self.archiveTask, shown: failing, current: failing, card: other)
            == .refuse("The task does not offer Archive Task now: Merging PR #506…"))
        // A stopped card's own Archive keeps its rule.
        let closed = Self.stopped(.taskSpaceClosed, actions: [Self.archive])
        let stoppedCard = CoordinatorMessageCard(id: "stopped-dot", taskID: Self.taskID, kindName: "stopped", text: "")
        #expect(CoordinatorMessageCardHost.actionCheck(Self.archive, shown: closed, current: closed, card: stoppedCard)
            == .stopped(.archive, taskID: Self.taskID))
    }

    /// Cards and phones read why a task needs the user, and a release task's
    /// tags, from the summary.
    /// Show Terminal focuses the session that made the task stop, also when
    /// another agent shares the task space: the board reads an approval
    /// wait, an error or an unstarted first prompt from any of its sessions.
    @Test func showTerminalFocusesTheSessionThatStopped() {
        let idle = UUID(), asking = UUID(), failed = UUID(), late = UUID()
        func status(_ id: String, _ panel: UUID, _ kind: SessionStatusKind) -> WorkspaceSessionStatus {
            WorkspaceSessionStatus(
                sessionID: id, panelID: panel, agent: .claude, status: SessionStatus(kind: kind, summary: "\(kind)"),
                cwd: nil, updatedAt: Date(timeIntervalSince1970: 0), isActive: true
            )
        }
        let statuses = [
            status("recorded", idle, .idle), status("asking", asking, .needsApproval),
            status("helper", failed, .error), status("late", late, .idle),
        ]
        #expect(CoordinatorMessageCardHost.stoppedPanel(.agentNeedsInput, statuses: statuses, unstartedSessionIDs: ["late"]) == asking)
        #expect(CoordinatorMessageCardHost.stoppedPanel(.agentError, statuses: statuses, unstartedSessionIDs: ["late"]) == failed)
        #expect(CoordinatorMessageCardHost.stoppedPanel(.startWaitsInTerminal, statuses: statuses, unstartedSessionIDs: ["late"]) == late)
        // No such session: the task's space opens without a focus change.
        #expect(CoordinatorMessageCardHost.stoppedPanel(.startWaitsInTerminal, statuses: statuses, unstartedSessionIDs: []) == nil)
        #expect(CoordinatorMessageCardHost.stoppedPanel(.setupFailed, statuses: statuses, unstartedSessionIDs: ["late"]) == nil)
    }

    @Test func theSummaryCarriesTheTasksReasonAndItsRelease() {
        var record = TaskRecord(createdAt: Date(), text: "Release toastty", title: "Release toastty", slug: "release-toastty", source: .cli)
        record.release = TaskRelease(childTaskIDs: [])
        let context = RemoteTaskBoardProjection.Context(state: AppState.bootstrap())
        func item(_ stage: TaskStage, record: TaskRecord) -> TaskBoardItem {
            TaskBoardItem(id: .task(record.id), record: record, title: record.title, stage: stage, agent: .idle, activityAt: Date(timeIntervalSince1970: 0))
        }
        let stopped = RemoteTaskBoardProjection.summary(item(.needsYou(.startWaitsInTerminal), record: record), context: context)
        #expect(stopped.attention == .startWaitsInTerminal)
        // A release that has not reported, as one that waits for "Publish
        // now?", is not released yet.
        #expect(stopped.release == nil)
        #expect(RemoteTaskBoardProjection.summary(item(.needsYou(.cleanupStopped(reason: "busy")), record: record), context: context)
            .attention == .cleanupStopped)
        #expect(RemoteTaskBoardProjection.summary(item(.running, record: record), context: context).attention == nil)

        record.release?.completion = TaskRelease.Completion(
            reportedAt: Date(), tags: [TaskRelease.Tag(tag: "v0.10.1", taskIDs: []), TaskRelease.Tag(tag: "ios-v0.1.0", taskIDs: [])]
        )
        #expect(RemoteTaskBoardProjection.summary(item(.done, record: record), context: context).release
            == RemoteTaskRelease(tags: ["v0.10.1", "ios-v0.1.0"]))
        #expect(RemoteTaskBoardProjection.finishedTasks([item(.done, record: record)]).first?.release
            == RemoteTaskRelease(tags: ["v0.10.1", "ios-v0.1.0"]))
        // A task that is not a release has none.
        var plain = record
        plain.release = nil
        #expect(RemoteTaskBoardProjection.summary(item(.done, record: plain), context: context).release == nil)
    }
}
