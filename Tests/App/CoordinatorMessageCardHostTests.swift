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
/// request shown.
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

    private static let retry = RemoteTaskActionItem(action: .retry, title: "Retry Setup")
    private static let cleanUp = RemoteTaskActionItem(action: .cleanUp, title: "Clean Up")

    private static func stopped(_ stop: RemoteTaskStop?, actions: [RemoteTaskActionItem], pullRequest: Int? = nil) -> RemoteTaskSummary {
        var task = Self.task(pullRequest: pullRequest, mergeControl: nil)
        task.stop = stop
        task.actions = actions
        task.statusLine = "⚠ setup failed"
        return task
    }

    /// A stopped card's Retry or Clean Up runs only while the task is still
    /// stopped and its record offers that fix.
    @Test func aStoppedCardsFixRunsWhileTheRecordOffersIt() {
        let failed = Self.stopped(.setupFailed, actions: [Self.retry])
        #expect(CoordinatorMessageCardHost.actionCheck(Self.retry, shown: failed, current: failed) == .retry(taskID: Self.taskID))
        let cleanup = Self.stopped(.cleanupStopped, actions: [Self.cleanUp], pullRequest: 91)
        #expect(CoordinatorMessageCardHost.actionCheck(Self.cleanUp, shown: cleanup, current: cleanup) == .cleanUp(taskID: Self.taskID))

        let refusals: [(RemoteTaskSummary?, RemoteTaskActionItem, String)] = [
            (nil, Self.retry, "Toastty no longer has this task."),
            // Retried in the meantime: it runs again.
            (Self.stopped(nil, actions: [Self.retry]), Self.retry, "The task does not offer Retry Setup now: ⚠ setup failed"),
            (Self.stopped(.setupFailed, actions: []), Self.retry, "The task does not offer Retry Setup now: ⚠ setup failed"),
            // A fix of another stop.
            (Self.stopped(.setupFailed, actions: [Self.retry, Self.cleanUp]), Self.cleanUp, "The task does not offer Clean Up now: ⚠ setup failed"),
            (Self.stopped(.cleanupStopped, actions: [Self.retry]), Self.retry, "The task does not offer Retry Setup now: ⚠ setup failed"),
        ]
        for (current, item, message) in refusals {
            #expect(CoordinatorMessageCardHost.actionCheck(item, shown: failed, current: current) == .refuse(message))
        }
        // Delete is in a failed task's menu, and no card offers it.
        let delete = RemoteTaskActionItem(action: .delete, title: "Delete Task")
        #expect(CoordinatorMessageCardHost.actionCheck(delete, shown: failed, current: Self.stopped(.setupFailed, actions: [delete]))
            == .refuse("A card does not run this action."))
    }

    /// Open Terminal focuses the session that made the task stop, also when
    /// another agent shares the task space: the board reads an error or an
    /// unstarted first prompt from any of its sessions.
    @Test func openTerminalFocusesTheSessionThatStopped() {
        let idle = UUID(), failed = UUID(), waiting = UUID()
        let statuses = [
            WorkspaceSessionStatus(sessionID: "recorded", panelID: idle, agent: .claude, status: SessionStatus(kind: .idle, summary: "Idle")),
            WorkspaceSessionStatus(sessionID: "helper", panelID: failed, agent: .codex, status: SessionStatus(kind: .error, summary: "Error")),
            WorkspaceSessionStatus(sessionID: "late", panelID: waiting, agent: .codex, status: SessionStatus(kind: .idle, summary: "Idle")),
        ]
        #expect(CoordinatorMessageCardHost.stoppedPanel(.agentError, statuses: statuses, unstartedSessionIDs: ["late"]) == failed)
        #expect(CoordinatorMessageCardHost.stoppedPanel(.startWaitsInTerminal, statuses: statuses, unstartedSessionIDs: ["late"]) == waiting)
        #expect(CoordinatorMessageCardHost.stoppedPanel(.startWaitsInTerminal, statuses: statuses, unstartedSessionIDs: []) == nil)
        #expect(CoordinatorMessageCardHost.stoppedPanel(.setupFailed, statuses: statuses, unstartedSessionIDs: ["late"]) == nil)
    }

    /// Why a task stopped goes on the wire for the stops that a stopped
    /// card is about, and nothing else.
    @Test func theStopsOfAStoppedCard() {
        #expect(RemoteTaskBoardProjection.stop(.needsYou(.agentError)) == .agentError)
        #expect(RemoteTaskBoardProjection.stop(.needsYou(.setupFailed(reason: "x"))) == .setupFailed)
        #expect(RemoteTaskBoardProjection.stop(.needsYou(.moveFailed(reason: "x"))) == .moveFailed)
        #expect(RemoteTaskBoardProjection.stop(.needsYou(.cleanupStopped(reason: "x"))) == .cleanupStopped)
        #expect(RemoteTaskBoardProjection.stop(.needsYou(.startWaitsInTerminal)) == .startWaitsInTerminal)
        for stage: TaskStage in [
            .needsYou(.review), .needsYou(.readyForReview), .needsYou(.awaitingReply), .needsYou(.agentNeedsInput),
            .needsYou(.agentFinished), .needsYou(.taskSpaceClosed), .needsYou(.pickWorkspace(reason: "x")),
            .starting, .running, .idle, .toShip, .done, .archived,
        ] {
            #expect(RemoteTaskBoardProjection.stop(stage) == nil, "\(stage)")
        }
    }

    /// A release task's record gives its reported tags and the number of
    /// tasks each ships; any other task gives none.
    @Test func aReleaseGivesItsReportedTags() {
        var record = TaskRecord(
            createdAt: Date(timeIntervalSince1970: 0), text: "Release toastty", title: "Release toastty",
            slug: "release-toastty", source: .cli, resolved: TaskFields(agent: "codex"), setup: .started
        )
        #expect(RemoteTaskBoardProjection.release(record) == nil)
        #expect(RemoteTaskBoardProjection.release(nil) == nil)
        record.release = TaskRelease(childTaskIDs: [UUID(), UUID()])
        #expect(RemoteTaskBoardProjection.release(record) == RemoteTaskRelease(tags: [], reportedAt: nil))
        let reportedAt = Date(timeIntervalSince1970: 100)
        record.release?.completion = TaskRelease.Completion(reportedAt: reportedAt, tags: [
            TaskRelease.Tag(tag: "v0.10.1", taskIDs: [UUID(), UUID(), UUID()]),
            TaskRelease.Tag(tag: "ios-v0.1.0", taskIDs: []),
        ])
        #expect(RemoteTaskBoardProjection.release(record) == RemoteTaskRelease(
            tags: [.init(tag: "v0.10.1", taskCount: 3), .init(tag: "ios-v0.1.0", taskCount: 0)], reportedAt: reportedAt
        ))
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
}
