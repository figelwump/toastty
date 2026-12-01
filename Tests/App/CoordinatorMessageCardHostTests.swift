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
