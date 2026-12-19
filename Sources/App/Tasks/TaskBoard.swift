import Combine
import CoreState
import Foundation
import RemoteProtocol

/// One task on the board: a task with a record, or a task space without one
/// that Toastty only watches until someone adopts it.
struct TaskBoardItem: Identifiable, Equatable {
    enum Subject: Hashable {
        case task(UUID)
        case taskSpace(UUID)
    }

    let id: Subject
    var record: TaskRecord?
    var title: String
    /// The task space while it is open.
    var taskSpaceWorkspaceID: UUID?
    /// The top-level workspace the task belongs to, while it is open.
    var projectWorkspaceID: UUID?
    var projectTitle: String?
    var stage: TaskStage
    /// The task has no pull request of its own and reached To ship or Done
    /// because its child tasks finished: it has no merge to release.
    var finishedThroughChildren = false
    var agent: TaskAgentActivity
    /// At least one live agent is at a prompt and no live agent in the
    /// space is mid-turn. Unlike Idle, this is false when no agent runs.
    var hasOpenAgentPrompt = false

    /// When the latest turn that failed in the task space ended, while its
    /// agent still shows the error.
    var agentErrorAt: Date? = nil
    /// A finished turn the user has not looked at yet, as the sidebar marks.
    var hasUnreadTurn = false
    /// The status the sidebar's row for the open task space shows, from its
    /// sessions and the stage; see `TaskBoard.taskSpaceStatus`. `nil` unless
    /// the task space is open under its project: a task space that became a
    /// top-level workspace, such as when its project closed, has no such
    /// row, and the sidebar lists the task by its stage alone.
    var taskSpaceStatus: SidebarSubspacePresentation.RowStatus? = nil
    /// The task this one's agent waits on through a pending watch.
    var waitingOnTitle: String?
    var pullRequest: WorkspacePullRequestLink?
    var pullRequestState: TaskPullRequestState?
    /// A release task's old link remains visible until its agent confirms it.
    var allowsPullRequestActions = true
    /// Why GitHub has not answered about the pull request, while it has
    /// not: the task then waits for review only as far as Toastty can tell.
    var pullRequestLookupProblem: PullRequestLookupProblem? = nil
    var branch: String?
    var parentTaskID: UUID?
    /// An accepted merge that is still under way.
    var merge: TaskMergeActivity?
    /// When the merged task's open task space gets its cleanup, while
    /// Toastty holds it so the user can still look at the task.
    var cleanupHeldUntil: Date? = nil
    /// The latest change Toastty knows of, for ordering within a group.
    var activityAt: Date

    var taskID: UUID? { record?.id }

    /// Which stop the task is in, for a stage that a retry can return to
    /// within the settle time; see `TaskWebhookTaskState.Key.stop`.
    var stop: Int {
        guard case .needsYou(let attention) = stage else { return 0 }
        switch attention {
        case .pickWorkspace, .setupFailed, .moveFailed:
            return record?.stopCount ?? 0
        case .cleanupStopped:
            return record?.cleanupStopCount ?? 0
        case .agentError:
            return agentErrorAt.map { Int($0.timeIntervalSince1970 * 1000) } ?? 0
        case .taskSpaceClosed, .agentNeedsInput, .startWaitsInTerminal, .awaitingReply, .review, .readyForReview,
             .agentFinished:
            return 0
        }
    }

    /// The task's critical level, next to its stage: set while it has the
    /// production-down mark and is not Done or archived.
    var critical: TaskCritical? {
        record.flatMap { TaskCritical.level(of: $0, stage: stage) }
    }

    /// Whether the task's work merged: its own pull request, or for a task
    /// that finished through its child tasks, theirs.
    var hasMerged: Bool {
        guard record?.release == nil else { return false }
        return record?.mergedAt != nil || pullRequestState?.state == .merged || finishedThroughChildren
    }

    /// Whether the task has a pull request GitHub has not merged or closed.
    /// A link Toastty has not asked about yet counts as open.
    var hasOpenPullRequest: Bool {
        pullRequest != nil && record?.mergedAt == nil && pullRequestState?.state != .merged && pullRequestState?.state != .closed
    }

    /// Linux requires a live agent waiting at its prompt. Mac adoption
    /// also needs to cover its separate close-task-space confirmation.
    var permitsMarkDoneAtPrompt: Bool {
        #if os(Linux)
        guard hasOpenAgentPrompt, !stage.isBeforeStart else { return false }
        switch stage {
        case .running, .needsYou(.startWaitsInTerminal), .needsYou(.agentNeedsInput), .needsYou(.agentError):
            return false
        default:
            return true
        }
        #else
        true
        #endif
    }

    /// A tracked task with an open PR or merge finishes through Merge or
    /// Archive. An untracked space keeps its checkbox, and clearing a mark
    /// remains allowed.
    var acceptsDoneMark: Bool {
        record == nil || (!hasOpenPullRequest && merge == nil && permitsMarkDoneAtPrompt)
    }
}

/// Builds the board from what Toastty already holds: task records, the
/// workspace tree, live session statuses, and cached pull request answers.
/// Nothing here runs `gh` or `git`.
@MainActor
enum TaskBoard {
    struct Inputs {
        var state: AppState
        var records: [TaskRecord]
        var statuses: (UUID) -> [WorkspaceSessionStatus]
        var pullRequestState: (WorkspacePullRequestLink) -> TaskPullRequestState?
        var pullRequestLookupProblem: (WorkspacePullRequestLink) -> PullRequestLookupProblem? = { _ in nil }
        /// Whether a session's wait for the turn of its first prompt ran
        /// out with no report from its agent.
        var firstPromptNotStarted: (String) -> Bool = { _ in false }
        var config: TasksConfig?
        var homeDirectory: String = NSHomeDirectory()
        var sessionRegistry = SessionRegistry()
        var repositoryRoots: [String: String] = [:]
        /// The merge Toastty runs for a task space, if any.
        var mergeRequest: (UUID) -> WorkspaceMergeRequest? = { _ in nil }
    }

    static func items(_ inputs: Inputs) -> [TaskBoardItem] {
        let state = inputs.state
        let recordsByID = Dictionary(inputs.records.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let builder = ItemBuilder(inputs: inputs)
        var items = inputs.records.map(builder.item(for:))
        // Task spaces without a record, and those whose record is gone.
        for (workspaceID, parentID) in state.subspaceParentIDsByWorkspaceID() {
            guard let workspace = state.workspacesByID[workspaceID] else { continue }
            if let taskID = workspace.taskID, recordsByID[taskID] != nil { continue }
            items.append(observedItem(
                workspace: workspace, parentID: parentID, isNested: true, inputs: inputs, releaseTags: builder.releaseTags
            ))
        }
        // Sorts the positions by the two keys, then takes the items once:
        // sorting the items themselves copies every large item many times
        // over, on the main thread at each change of a task. Both sorts are
        // stable, so the order is the same.
        let keys = items.map { (activityAt: $0.activityAt, title: $0.title) }
        let order = keys.indices.sorted { lhs, rhs in
            keys[lhs].activityAt != keys[rhs].activityAt
                ? keys[lhs].activityAt > keys[rhs].activityAt
                : keys[lhs].title < keys[rhs].title
        }
        return order.map { items[$0] }
    }

    /// The items a window's sidebar shows: those whose task space, or else
    /// whose project, is in the window. A task with neither open anywhere
    /// shows in every window.
    static func items(_ items: [TaskBoardItem], in windowID: UUID, state: AppState) -> [TaskBoardItem] {
        guard let window = state.windows.first(where: { $0.id == windowID }) else { return [] }
        let here = Set(window.workspaceIDs)
        let anywhere = Set(state.windows.flatMap(\.workspaceIDs))
        return items.filter { item in
            if let taskSpace = item.taskSpaceWorkspaceID, anywhere.contains(taskSpace) {
                return here.contains(taskSpace)
            }
            if let project = item.projectWorkspaceID, anywhere.contains(project) {
                return here.contains(project)
            }
            return true
        }
    }

    /// The item for one open task space: its task's, or a watched one's.
    static func item(taskSpace workspace: WorkspaceState, record: TaskRecord?, inputs: Inputs) -> TaskBoardItem {
        let builder = ItemBuilder(inputs: inputs)
        if let record {
            return builder.item(for: record)
        }
        return observedItem(
            workspace: workspace, parentID: workspace.parentWorkspaceID ?? workspace.id,
            isNested: builder.nestedWorkspaceIDs.contains(workspace.id),
            inputs: inputs, releaseTags: builder.releaseTags
        )
    }

    /// Builds each record's item once. A task that coordinates child tasks
    /// finishes through them, so its item can need theirs first: `items`
    /// and the single item of a task space both build children here, and so
    /// agree on every stage.
    @MainActor
    private final class ItemBuilder {
        private let inputs: Inputs
        private var built: [UUID: TaskBoardItem] = [:]
        let releaseTags: ReleaseTagsLookup
        /// Looked up for every record, so read from the records once.
        private lazy var recordsByID = Dictionary(
            inputs.records.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }
        )
        /// Each task's child records, in the records' order. A record that
        /// names itself as its parent is no child.
        private lazy var childRecordsByParentID = Dictionary(
            grouping: inputs.records.filter { $0.parentTaskID != nil && $0.parentTaskID != $0.id },
            by: { $0.parentTaskID ?? $0.id }
        )

        /// Task spaces the sidebar lists as rows under their project; see
        /// `TaskBoardItem.taskSpaceStatus`.
        lazy var nestedWorkspaceIDs = Set(inputs.state.subspaceParentIDsByWorkspaceID().keys)

        init(inputs: Inputs) {
            self.inputs = inputs
            releaseTags = ReleaseTagsLookup(inputs: inputs)
        }

        func item(for record: TaskRecord) -> TaskBoardItem {
            if let item = built[record.id] { return item }
            let item = TaskBoard.item(
                for: record, inputs: inputs, releaseTags: releaseTags,
                isNested: { [unowned self] in nestedWorkspaceIDs.contains($0) },
                childRecords: { [unowned self] in childRecordsByParentID[record.id] ?? [] },
                children: { [unowned self] in childrenOutcome(of: record) }
            )
            built[record.id] = item
            return item
        }

        /// `nil` for a task without children or with one still open. A task
        /// whose parents lead back to itself, which no command makes, never
        /// finishes through its children, whatever order the records are in.
        private func childrenOutcome(of record: TaskRecord) -> TaskChildrenOutcome? {
            let children = childRecordsByParentID[record.id] ?? []
            guard children.isEmpty == false, isInParentLoop(record) == false else { return nil }
            return TaskChildrenOutcome(children: children.map { child in
                let item = item(for: child)
                return (item.stage, item.hasMerged)
            })
        }

        private func isInParentLoop(_ record: TaskRecord) -> Bool {
            var seen: Set<UUID> = [record.id]
            var next = record.parentTaskID
            while let id = next {
                if seen.contains(id) { return id == record.id }
                seen.insert(id)
                next = recordsByID[id]?.parentTaskID
            }
            return false
        }
    }

    struct ChildProgress: Hashable {
        var total = 0
        var finished = 0
        var merged = 0

        var outcomeLabel: String { finished == merged ? "merged" : "finished" }
        var label: String { "\(finished)/\(total) \(outcomeLabel)" }

        mutating func count(_ child: TaskBoardItem) {
            total += 1
            if child.stage == .toShip || child.stage == .done {
                finished += 1
                if child.hasMerged { merged += 1 }
            }
        }
    }

    static func childProgress(of taskID: UUID, items: [TaskBoardItem]) -> ChildProgress? {
        childProgressByParentTaskID(items.lazy.filter { $0.parentTaskID == taskID })[taskID]
    }

    /// `childProgress` for every task that has children, from one pass over
    /// the items.
    static func childProgressByParentTaskID(
        _ items: some Sequence<TaskBoardItem>
    ) -> [UUID: ChildProgress] {
        var progress: [UUID: ChildProgress] = [:]
        for item in items where item.stage != .archived {
            guard let parentTaskID = item.parentTaskID else { continue }
            progress[parentTaskID, default: ChildProgress()].count(item)
        }
        return progress
    }

    /// The most urgent thing a task space's agents are doing. A session that
    /// waits on its sub-agents or is resuming is working. Only a finished
    /// turn the user has not read counts as finished, as the sidebar's ready
    /// mark shows it: once the user reads it, the agent is idle.
    static func agentActivity(_ statuses: [WorkspaceSessionStatus], in workspace: WorkspaceState?) -> TaskAgentActivity {
        guard statuses.isEmpty == false else { return .none }
        let kinds = Set(statuses.map(\.status.kind))
        if kinds.contains(.needsApproval) { return .needsInput }
        if kinds.contains(.error) { return .error }
        if kinds.contains(.working) || statuses.contains(where: { $0.projection != .none }) { return .working }
        if hasUnreadTurn(statuses, in: workspace) { return .finished }
        return statuses.contains(where: \.isStartingRestore) ? .starting : .idle
    }

    static func hasOpenAgentPrompt(_ statuses: [WorkspaceSessionStatus]) -> Bool {
        var foundAgent = false
        for status in statuses where status.isActive && status.agent != .processWatch {
            guard status.projection == .none, status.status.kind == .idle || status.status.kind == .ready else {
                return false
            }
            foundAgent = true
        }
        return foundAgent
    }

    /// Whether an agent in the task space was started with its first prompt
    /// and never reported that it began it. An agent there that works or
    /// asks for something comes first; see `TaskStage`.
    static func startWaitsInTerminal(_ statuses: [WorkspaceSessionStatus], inputs: Inputs) -> Bool {
        statuses.contains { inputs.firstPromptNotStarted($0.sessionID) }
    }

    /// Whether a session in the task space ended a turn whose panel is still
    /// unread.
    static func hasUnreadTurn(_ statuses: [WorkspaceSessionStatus], in workspace: WorkspaceState?) -> Bool {
        guard let workspace else { return false }
        return statuses.contains { isUnread($0, in: workspace) }
    }

    private static func isUnread(_ status: WorkspaceSessionStatus, in workspace: WorkspaceState) -> Bool {
        guard status.status.kind == .ready, let tabID = workspace.tabID(containingPanelID: status.panelID) else {
            return false
        }
        return workspace.tab(id: tabID)?.unreadPanelIDs.contains(status.panelID) == true
    }

    /// The status of the task space's row, as the sidebar combines its
    /// sessions with the task's stage. The sidebar lists the row by it, and
    /// the Tasks view lists the task by it too.
    static func taskSpaceStatus(
        _ statuses: [WorkspaceSessionStatus],
        in workspace: WorkspaceState?,
        stage: TaskStage,
        waitsOutside: Bool = false
    ) -> SidebarSubspacePresentation.RowStatus? {
        guard let workspace else { return nil }
        return SidebarSubspacePresentation.rowStatus(
            sessionStatus: SidebarSubspacePresentation.rowStatus(sessionStatuses: statuses.map { status in
                (kind: status.status.kind, showsUnreadSessionAccent: isUnread(status, in: workspace))
            }),
            isDone: workspace.doneAt != nil,
            stage: stage,
            waitsOutside: waitsOutside
        )
    }

    /// The title of the first task `record` waits on through a pending watch.
    /// A watch made with `--wait` holds the agent's turn open, so the agent
    /// shows as working instead and needs no entry here.
    static func waitingOnTitle(_ record: TaskRecord, records: [TaskRecord]) -> String? {
        guard let watch = record.watches?.first(where: \.isPending) else { return nil }
        return records.first { $0.id == watch.targetTaskID }?.title ?? "another task"
    }

    /// The title of a task, or of an open task space without a record: its
    /// agent session's name (see `sessionTitle`), then the task's title,
    /// then the workspace's name. The sidebar's rows and the top bar show it.
    static func title(record: TaskRecord?, taskSpace: WorkspaceState?, registry: SessionRegistry) -> String {
        sessionTitle(record: record, workspaceID: taskSpace?.id, registry: registry)
            ?? record?.title ?? taskSpace?.title ?? ""
    }

    /// Uses the task's own pane, including a session restored there under a
    /// new ID. Stopped entries keep the name if a session exits before the
    /// board copies it. Other agents in a recorded task cannot rename it.
    static func sessionTitle(record: TaskRecord?, workspaceID: UUID?, registry: SessionRegistry) -> String? {
        guard record?.titleSetByUser != true, let workspaceID else { return nil }
        func session(panelID: UUID?, sessionID: String?) -> SessionRecord? {
            func eligible(_ candidate: SessionRecord?) -> SessionRecord? {
                guard let candidate, candidate.workspaceID == workspaceID, candidate.agent != .processWatch else { return nil }
                return candidate
            }
            if let active = panelID.flatMap({ registry.activeSession(for: $0) }).flatMap(eligible) { return active }
            // A restored session can receive a name and exit before the
            // deferred sync. Its saved task may still name the old ID.
            if let panelID, let last = registry.sessionOrder.reversed().lazy.compactMap({ registry.sessionsByID[$0] }).first(where: {
                $0.panelID == panelID && eligible($0) != nil
            }) { return last }
            return sessionID.flatMap { eligible(registry.sessionsByID[$0]) }
        }
        func title(_ owner: SessionRecord?) -> String? {
            [owner?.displayTitleOverride, owner?.providerSessionName].compactMap { value in
                value.flatMap { taskNonEmpty($0) }
            }.first
        }
        if let record {
            let owner = record.operation.worktreeSession.flatMap { session(panelID: $0.panelID, sessionID: $0.sessionID) }
                ?? session(panelID: record.operation.taskSpace?.panelID, sessionID: record.operation.agentLaunch?.sessionID)
            return title(owner)
        }
        // Older task spaces have no saved owner. Use the first named
        // agent's pane in registry order, which is stable across turns.
        return registry.sessionOrder.lazy.compactMap { registry.sessionsByID[$0] }.filter {
            $0.workspaceID == workspaceID && $0.agent != .processWatch
        }.compactMap {
            title(session(panelID: $0.panelID, sessionID: $0.sessionID))
        }.first
    }

    private static func item(
        for record: TaskRecord,
        inputs: Inputs,
        releaseTags: ReleaseTagsLookup,
        isNested: (UUID) -> Bool,
        childRecords: () -> [TaskRecord],
        children: () -> TaskChildrenOutcome?
    ) -> TaskBoardItem {
        let state = inputs.state
        let waitingOn = waitingOnTitle(record, records: inputs.records)
        let taskSpaceID = record.taskSpaceWorkspaceID.flatMap { state.workspacesByID[$0] == nil ? nil : $0 }
        let taskSpace = taskSpaceID.flatMap { state.workspacesByID[$0] }
        let statuses = taskSpaceID.map(inputs.statuses) ?? []
        let link = pullRequestLink(for: record, in: taskSpace)
        let allowsPullRequestActions = record.release == nil
            || confirmedPullRequestLink(for: record, in: taskSpace) != nil
        let pullRequestState = allowsPullRequestActions ? link.flatMap(inputs.pullRequestState) : nil
        let agent = agentActivity(statuses, in: taskSpace)
        let project = record.workspaceID.flatMap { state.workspacesByID[$0] }
        let root = record.projectRoot ?? project?.rootDirectory
        var facts = TaskStageFacts(record: record)
        if record.readyForReviewAt != nil {
            facts.newestChildCreatedAt = childRecords().map(\.createdAt).max()
        }
        let request = taskSpaceID.flatMap(inputs.mergeRequest)
        // While the task space is open, its done mark is the live answer;
        // the record keeps a copy for after it closes. A merge sets the mark
        // too, as the user's acceptance; that is not the work being done.
        if let taskSpace, isInMergeFlow(record, request: request) == false {
            facts.doneAt = taskSpace.doneAt
        }
        var cleanupProblem: String?
        var cleanupHeldUntil: Date?
        switch request?.phase {
        case .failed(let reason)?: cleanupProblem = reason
        case .holdingCleanup(let until)?: cleanupHeldUntil = until
        default: break
        }
        let merge = mergeActivity(
            record: record,
            request: request,
            pullRequestState: pullRequestState,
            agent: agent,
            statuses: statuses
        )
        let derived = TaskStage.derivation(
            facts,
            live: TaskLiveFacts(
                taskSpaceOpen: taskSpace != nil,
                agent: agent,
                pullRequest: pullRequestState,
                hasPullRequestLink: link != nil && allowsPullRequestActions && record.mergedAt == nil,
                merge: merge,
                cleanupProblem: cleanupProblem,
                waitsOnTask: waitingOn != nil,
                startWaitsInTerminal: startWaitsInTerminal(statuses, inputs: inputs)
            ),
            releaseTagsConfigured: releaseTags.configured(root: root, repositoryRoot: record.operation.worktree?.checkoutRoot),
            children: children
        )
        let dates = [
            record.createdAt, record.readyForReviewAt, record.replyRequest?.askedAt, record.mergedAt,
            record.shippedAt, record.archivedAt, record.doneAt,
        ].compactMap { $0 } + statuses.compactMap(Self.agentActivityAt)
        return TaskBoardItem(
            id: .task(record.id),
            record: record,
            title: title(record: record, taskSpace: taskSpace, registry: inputs.sessionRegistry),
            taskSpaceWorkspaceID: taskSpaceID,
            projectWorkspaceID: project?.id,
            projectTitle: project?.title ?? root.map { ($0 as NSString).lastPathComponent },
            stage: derived.stage,
            finishedThroughChildren: derived.finishedThroughChildren,
            agent: agent,
            hasOpenAgentPrompt: hasOpenAgentPrompt(statuses),
            agentErrorAt: statuses.filter { $0.status.kind == .error }.compactMap(\.lastTurnEndedAt).max(),
            hasUnreadTurn: hasUnreadTurn(statuses, in: taskSpace),
            taskSpaceStatus: taskSpaceID.map(isNested) == true
                ? taskSpaceStatus(statuses, in: taskSpace, stage: derived.stage, waitsOutside: record.waiting != nil) : nil,
            waitingOnTitle: waitingOn,
            pullRequest: link,
            pullRequestState: pullRequestState,
            allowsPullRequestActions: allowsPullRequestActions,
            pullRequestLookupProblem: pullRequestState == nil ? link.flatMap(inputs.pullRequestLookupProblem) : nil,
            branch: record.worktree.flatMap { $0.isDetached ? nil : $0.branch },
            parentTaskID: record.parentTaskID,
            merge: merge,
            cleanupHeldUntil: cleanupHeldUntil,
            activityAt: dates.max() ?? record.createdAt
        )
    }

    /// Whether the task's done mark records a merge's acceptance rather
    /// than finished work.
    static func isInMergeFlow(_ record: TaskRecord, request: WorkspaceMergeRequest?) -> Bool {
        record.release == nil && (record.mergeRequestedAt != nil || record.mergedAt != nil || request != nil)
    }

    /// Where an accepted merge stands. The merge coordinator's request says
    /// what Toastty itself does. Before that, a task whose Merge sent the
    /// merge prompt is checking while its agent works on it, or has not yet
    /// reacted: its last status is older than the request. Once the agent
    /// reports a status after the request and is idle, the skill stopped.
    static func mergeActivity(
        record: TaskRecord,
        request: WorkspaceMergeRequest?,
        pullRequestState: TaskPullRequestState?,
        agent: TaskAgentActivity,
        statuses: [WorkspaceSessionStatus]
    ) -> TaskMergeActivity? {
        switch request?.phase {
        case .merging?, .closing?: return .merging
        case .awaitingChecks?: return .waitingForChecks
        case .awaitingMerge?, .cleaningUp?: return .cleaningUp
        case .holdingCleanup?, .failed?: return nil
        case nil: break
        }
        if record.mergePromptWait != nil, record.mergedAt == nil, pullRequestState?.state != .merged {
            return .waitingForPrompt
        }
        guard let requestedAt = record.mergeRequestedAt,
              record.mergedAt == nil,
              pullRequestState?.state != .merged else { return nil }
        switch agent {
        case .working:
            return .checking
        case .idle, .finished, .starting:
            // A restored agent that has not reported yet is idle since its start.
            let lastStatus = statuses.compactMap { $0.isStartingRestore ? $0.startedAt : $0.statusUpdatedAt }.max() ?? .distantPast
            return lastStatus < requestedAt ? .checking : nil
        case .none, .needsInput, .error:
            return nil
        }
    }

    private static func observedItem(
        workspace: WorkspaceState,
        parentID: UUID,
        isNested: Bool,
        inputs: Inputs,
        releaseTags: ReleaseTagsLookup
    ) -> TaskBoardItem {
        let statuses = inputs.statuses(workspace.id)
        let link = pullRequestLink(workspace)
        let pullRequestState = link.flatMap(inputs.pullRequestState)
        let agent = agentActivity(statuses, in: workspace)
        let project = inputs.state.workspacesByID[parentID]
        let stage = TaskStage.derive(
            .observed(doneAt: workspace.doneAt),
            live: TaskLiveFacts(
                taskSpaceOpen: true,
                agent: agent,
                pullRequest: pullRequestState,
                hasPullRequestLink: link != nil,
                startWaitsInTerminal: startWaitsInTerminal(statuses, inputs: inputs)
            ),
            releaseTagsConfigured: releaseTags.configured(root: project?.rootDirectory)
        )
        let dates = statuses.compactMap(Self.agentActivityAt) + [workspace.doneAt].compactMap { $0 }
        return TaskBoardItem(
            id: .taskSpace(workspace.id),
            record: nil,
            title: title(record: nil, taskSpace: workspace, registry: inputs.sessionRegistry),
            taskSpaceWorkspaceID: workspace.id,
            projectWorkspaceID: parentID,
            projectTitle: project?.title,
            stage: stage,
            agent: agent,
            hasUnreadTurn: hasUnreadTurn(statuses, in: workspace),
            taskSpaceStatus: isNested ? taskSpaceStatus(statuses, in: workspace, stage: stage) : nil,
            pullRequest: link,
            pullRequestState: pullRequestState,
            pullRequestLookupProblem: pullRequestState == nil ? link.flatMap(inputs.pullRequestLookupProblem) : nil,
            branch: nil,
            parentTaskID: nil,
            merge: nil,
            activityAt: dates.max() ?? .distantPast
        )
    }

    /// When a session's agent last reported, for ordering: reading its turn
    /// is not activity, so a task the user clicks keeps its place.
    static func agentActivityAt(_ status: WorkspaceSessionStatus) -> Date? {
        status.agentStatusUpdatedAt ?? status.statusUpdatedAt
    }

    static func pullRequestLink(_ workspace: WorkspaceState) -> WorkspacePullRequestLink? {
        WorkspacePullRequestLink(annotationURL: workspace.annotations[SidebarSubspacePresentation.annotationKeyPullRequest]?.url)
    }

    static func pullRequestLink(for record: TaskRecord, in workspace: WorkspaceState?) -> WorkspacePullRequestLink? {
        workspace.flatMap(pullRequestLink) ?? WorkspacePullRequestLink(annotationURL: record.pullRequestURL)
    }

    static func confirmedPullRequestLink(for record: TaskRecord, in workspace: WorkspaceState?) -> WorkspacePullRequestLink? {
        guard let release = record.release else { return pullRequestLink(for: record, in: workspace) }
        if let workspace, workspace.taskID != record.id { return nil }
        let link = workspace == nil ? WorkspacePullRequestLink(annotationURL: record.pullRequestURL) : workspace.flatMap(pullRequestLink)
        guard let link, release.preparationPullRequestURL == link.url else { return nil }
        return link
    }

    /// Whether tasks.toml sets `release_tags` for a project root, for one
    /// build of the board. The answer compares paths after resolving
    /// symbolic links on disk, and most tasks share a few projects, so each
    /// root is looked up once for a build.
    @MainActor
    private final class ReleaseTagsLookup {
        private struct Key: Hashable {
            var root: String
            var repositoryRoot: String?
        }

        private let inputs: Inputs
        private var answers: [Key: Bool] = [:]

        init(inputs: Inputs) {
            self.inputs = inputs
        }

        func configured(root: String?, repositoryRoot: String? = nil) -> Bool {
            guard let root, let config = inputs.config else { return false }
            let key = Key(root: root, repositoryRoot: repositoryRoot ?? inputs.repositoryRoots[root])
            if let answer = answers[key] { return answer }
            let answer = config.releaseWorkspace(
                forProjectRoot: key.root, repositoryRoot: key.repositoryRoot, homeDirectoryPath: inputs.homeDirectory
            )?.tracksShipping == true
            answers[key] = answer
            return answer
        }
    }
}

/// The quick entry shortcut as the task views show it.
struct NewTaskShortcutHint: Equatable {
    /// Such as "⌥⇧T".
    let label: String
    /// True when macOS delivers the shortcut while another app is active.
    /// It is false when another app holds the keys.
    let isGlobal: Bool
}

/// Keeps the inputs of the board current and tells views when they change:
/// task records, pull request answers, and tasks.toml. It also asks GitHub
/// about pending task pull requests every 15 seconds and settled ones every
/// two minutes, at launch, when an agent's turn ends, and when the Tasks view
/// opens, and copies the pull request link and merge onto the records.
@MainActor
final class TaskBoardStore: ObservableObject {
    static let pullRequestRefreshInterval: Duration = .seconds(15)

    let coordinator: TaskCoordinator?
    let pullRequests: PullRequestStateCache?
    @Published private(set) var config: TasksConfig?
    /// Main checkouts found by Git, never by directory-name matching.
    @Published private(set) var repositoryRoots: [String: String] = [:]
    private var repositoryRootRefresh: Task<Void, Never>?
    /// Why tasks.toml could not be read; shown in the Tasks view.
    @Published private(set) var configError: String?
    /// The task each window's Tasks view shows in its detail pane.
    @Published var selectionByWindowID: [UUID: TaskBoardItem.Subject] = [:]
    /// The rows each window's Tasks view showed last, in order; see
    /// `tasksViewListDidChange`.
    var tasksViewListByWindowID: [UUID: [TaskBoardItem.Subject]] = [:]
    /// A group each window's Tasks view should show next, set by the
    /// sidebar's To ship and Done counts, and by `showTasksView` for a
    /// selected done or archived task. The view expands Done or Archived,
    /// scrolls to the group, and clears the request.
    @Published var revealGroupByWindowID: [UUID: TaskStage.Group] = [:]
    /// Windows whose reveal request came from selecting a task in the
    /// group: the view then also scrolls that task's row into view.
    var revealsSelectedRowWindowIDs: Set<UUID> = []
    /// Opens the quick entry panel, for the sidebar's ＋ and the Tasks
    /// view's New Task. `nil` hides them.
    var newTask: (@MainActor () -> Void)?
    #if os(Linux)
    /// Opens the quick entry panel with a finished task's context attached,
    /// for Continue as New Task. `nil` does nothing.
    var continueAsNewTask: (@MainActor (UUID) -> Void)?
    #endif
    /// The quick entry shortcut, shown on New Task, the sidebar's ＋ and the
    /// empty Tasks view; nil when it is off. Published so a configuration
    /// reload redraws them.
    @Published private(set) var newTaskShortcut: NewTaskShortcutHint?

    /// Shows the quick entry shortcut, and follows it when a configuration
    /// reload changes it or another app takes its keys.
    func showShortcut(of quickEntry: QuickEntryController) {
        quickEntry.$shortcut
            .combineLatest(quickEntry.$isShortcutGlobal)
            .map { shortcut, isGlobal in
                shortcut.map { NewTaskShortcutHint(label: $0.symbolLabel, isGlobal: isGlobal) }
            }
            .removeDuplicates()
            .assign(to: &$newTaskShortcut)
    }

    private(set) weak var store: AppStore?
    private(set) weak var sessionRuntimeStore: SessionRuntimeStore?
    private let now: () -> Date
    private var cancellables: Set<AnyCancellable> = []
    private var storeObserverToken: UUID?
    private var refreshLoop: Task<Void, Never>?
    private var releaseLoop: Task<Void, Never>?
    private var workingTaskSpaceIDs: Set<UUID> = []
    private var isTurnCheckScheduled = false
    private var isStateTimesPassScheduled = false
    /// The board that `currentBoard()` built last.
    private var builtBoard: BuiltBoard?
    /// Counts `reloadConfig()` calls. A build compares project paths after
    /// resolving symbolic links on disk, which no other input reports, so
    /// each reload ends the kept board.
    private var configReloadCount = 0
    /// The items at the last session check, which the views that observe
    /// the board have drawn; see `scheduleSessionCheck`. `nil` at launch,
    /// and after a publish for another source, whose new items are not
    /// known yet when it is sent.
    private var itemsAtLastSessionCheck: [TaskBoardItem]?

    /// A board with no task system, for windows and tests without one.
    static let disabled = TaskBoardStore()

    var isEnabled: Bool { coordinator != nil }

    private init() {
        coordinator = nil
        pullRequests = nil
        now = Date.init
    }

    init(
        coordinator: TaskCoordinator,
        store: AppStore,
        sessionRuntimeStore: SessionRuntimeStore,
        pullRequests: PullRequestStateCache,
        refreshInterval: Duration? = TaskBoardStore.pullRequestRefreshInterval,
        releaseCheckInterval: Duration? = TaskCoordinator.releaseCheckInterval,
        now: @escaping () -> Date = Date.init
    ) {
        self.coordinator = coordinator
        self.pullRequests = pullRequests
        self.store = store
        self.sessionRuntimeStore = sessionRuntimeStore
        self.now = now
        coordinator.records.objectWillChange
            .sink { [weak self] _ in
                self?.publishForAnotherSource()
                self?.scheduleSessionCheck()
                self?.scheduleStateTimesPass()
            }
            .store(in: &cancellables)
        pullRequests.objectWillChange
            .sink { [weak self] _ in
                self?.publishForAnotherSource()
                self?.scheduleStateTimesPass()
            }
            .store(in: &cancellables)
        sessionRuntimeStore.$workspaceMergeRequests
            .removeDuplicates()
            .sink { [weak self] _ in
                self?.publishForAnotherSource()
                self?.scheduleStateTimesPass()
            }
            .store(in: &cancellables)
        sessionRuntimeStore.$sessionRegistry
            .sink { [weak self] _ in
                // The registry publishes before it changes; read it after,
                // once for a burst of changes.
                self?.scheduleSessionCheck()
                self?.scheduleStateTimesPass()
            }
            .store(in: &cancellables)
        pullRequests.answerObserver = { [weak self] link, state in
            self?.recordAnswer(link: link, state: state)
        }
        storeObserverToken = store.addActionAppliedObserver { [weak self] action, previousState, nextState in
            // A terminal's title or folder is in no task record, and shells
            // report one at each prompt.
            if case .updateTerminalPanelMetadata = action {} else { self?.syncRecords(state: nextState) }
            if Self.stageInputsChanged(from: previousState, to: nextState) {
                self?.scheduleStateTimesPass()
            }
            self?.handleClosedTaskSpaces(after: action, from: previousState, to: nextState)
        }
        reloadConfig()
        syncRecords(state: store.state)
        syncSessionTitles()
        scheduleStateTimesPass()
        coordinator.removeExpiredAttachments()
        if let refreshInterval {
            refreshOpenPullRequests()
            refreshLoop = Task { [weak self] in
                while Task.isCancelled == false {
                    do { try await Task.sleep(for: refreshInterval) }
                    catch { return }
                    guard let self else { return }
                    self.reloadConfig()
                    self.refreshOpenPullRequests(onlyIfDue: true)
                }
            }
        }
        if let releaseCheckInterval {
            releaseLoop = Task { [weak self] in
                while Task.isCancelled == false {
                    try? await Task.sleep(for: releaseCheckInterval)
                    await self?.coordinator?.checkReleases()
                    self?.coordinator?.removeExpiredAttachments()
                }
            }
        }
    }

    deinit {
        refreshLoop?.cancel()
        releaseLoop?.cancel()
        repositoryRootRefresh?.cancel()
    }

    /// Every item, or those a window's sidebar shows.
    func items(windowID: UUID? = nil) -> [TaskBoardItem] {
        guard let store, let all = currentBoard()?.items else { return [] }
        guard let windowID else { return all }
        return TaskBoard.items(all, in: windowID, state: store.state)
    }

    /// The item for one task, from the kept board.
    func item(taskID: UUID) -> TaskBoardItem? {
        currentBoard()?.item(.task(taskID))
    }

    /// The item for one open task space, given the statuses the caller
    /// already read. `nil` when the task system is off. A task that
    /// coordinates child tasks reads their task spaces' statuses too, since
    /// its stage follows theirs.
    func item(taskSpace workspace: WorkspaceState, statuses: [WorkspaceSessionStatus]) -> TaskBoardItem? {
        guard let coordinator, let store else { return nil }
        let record = workspace.taskID.flatMap(coordinator.records.record(id:))
        if let item = builtItem(taskSpace: workspace, record: record, statuses: statuses) {
            return item
        }
        return TaskBoard.item(taskSpace: workspace, record: record, inputs: boardInputs(
            state: store.state,
            records: coordinator.records.records,
            statuses: { [weak sessionRuntimeStore] workspaceID in
                workspaceID == workspace.id ? statuses : sessionRuntimeStore?.workspaceStatuses(for: workspaceID) ?? []
            }
        ))
    }

    /// What `TaskBoard.items` reads from the board's sources now.
    private func boardInputs(
        state: AppState,
        records: [TaskRecord],
        statuses: @escaping (UUID) -> [WorkspaceSessionStatus]
    ) -> TaskBoard.Inputs {
        TaskBoard.Inputs(
            state: state,
            records: records,
            statuses: statuses,
            pullRequestState: { [weak pullRequests] link in pullRequests?.state(for: link) },
            pullRequestLookupProblem: { [weak pullRequests] link in pullRequests?.lookupProblem(for: link) },
            firstPromptNotStarted: { [weak sessionRuntimeStore] sessionID in
                sessionRuntimeStore?.sessionIDsWithUnstartedFirstPrompt.contains(sessionID) ?? false
            },
            config: config,
            sessionRegistry: sessionRuntimeStore?.sessionRegistry ?? SessionRegistry(),
            repositoryRoots: repositoryRoots,
            mergeRequest: { [weak sessionRuntimeStore] workspaceID in
                sessionRuntimeStore?.workspaceMergeRequests[workspaceID]
            }
        )
    }

    /// The board for what its sources hold now. One update of the window
    /// asks for the items several times (the sidebar, the Coordinator chat,
    /// the menus), and so do passes that run each second, so the board is
    /// built once and kept while `BoardInputs` compares equal.
    ///
    /// The inputs are read here, at each call, and never from a publisher's
    /// notification: the sources publish before they change, so a board
    /// dropped on a notification could be built again from the old values
    /// and then kept for the new ones.
    private func currentBoard() -> BuiltBoard? {
        guard let coordinator, let store else { return nil }
        let inputs = BoardInputs(
            state: store.state,
            records: coordinator.records.records,
            mergeRequests: sessionRuntimeStore?.workspaceMergeRequests ?? [:],
            config: config,
            repositoryRoots: repositoryRoots,
            sessionStatusGeneration: sessionRuntimeStore?.workspaceStatusGeneration(),
            pullRequestStateRevision: pullRequests?.stateRevision,
            configReloadCount: configReloadCount
        )
        if let builtBoard, builtBoard.inputs == inputs {
            return builtBoard
        }
        let board = BuiltBoard(inputs: inputs, items: TaskBoard.items(boardInputs(
            state: inputs.state,
            records: inputs.records,
            statuses: { [weak sessionRuntimeStore] workspaceID in
                sessionRuntimeStore?.workspaceStatuses(for: workspaceID) ?? []
            }
        )))
        builtBoard = board
        return board
    }

    /// The kept board's item for a task space, when the caller's workspace
    /// and statuses are those the board read. An item depends on its task
    /// space's statuses as a set (the most urgent kind, any unread turn, the
    /// latest time), so their order does not matter: the sidebar passes
    /// them in its own order.
    private func builtItem(
        taskSpace workspace: WorkspaceState,
        record: TaskRecord?,
        statuses: [WorkspaceSessionStatus]
    ) -> TaskBoardItem? {
        guard let sessionRuntimeStore, let board = currentBoard(),
              board.inputs.state.workspacesByID[workspace.id] == workspace else { return nil }
        let read = sessionRuntimeStore.workspaceStatuses(for: workspace.id)
        guard statuses.count == read.count,
              statuses.allSatisfy(read.contains), read.allSatisfy(statuses.contains) else { return nil }
        return board.item(record.map { .task($0.id) } ?? .taskSpace(workspace.id))
    }

    /// A task's merge that is under way. Only a task whose task space is
    /// open can have one.
    func mergeActivity(taskID: UUID) -> TaskMergeActivity? {
        guard let coordinator, let store,
              let workspaceID = coordinator.records.record(id: taskID)?.taskSpaceWorkspaceID,
              let workspace = store.state.workspacesByID[workspaceID] else { return nil }
        return item(taskSpace: workspace, statuses: sessionRuntimeStore?.workspaceStatuses(for: workspaceID) ?? [])?.merge
    }

    func reloadConfig() {
        guard let coordinator else { return }
        configReloadCount &+= 1
        refreshRepositoryRoots()
        do {
            let loaded = try coordinator.configLoader()
            if config != loaded { config = loaded }
            if configError != nil { configError = nil }
        } catch {
            let message = error.localizedDescription
            if configError != message { configError = message }
        }
    }

    /// Resolve new project directories off the main actor through the existing
    /// checkout discovery. Stages read the resulting cache only.
    func refreshRepositoryRoots() {
        guard repositoryRootRefresh == nil, let coordinator, let store else { return }
        let roots = Set(coordinator.records.records.compactMap(\.projectRoot)
            + store.state.workspacesByID.values.compactMap(\.rootDirectory))
            .filter { repositoryRoots[$0] == nil }
        guard roots.isEmpty == false else { return }
        repositoryRootRefresh = Task { [weak self] in
            defer { self?.repositoryRootRefresh = nil }
            for root in roots {
                guard Task.isCancelled == false else { return }
                if let checkout = try? await coordinator.worktreeCreator.checkout(for: root) {
                    self?.repositoryRoots[root] = checkout.root
                    self?.scheduleStateTimesPass()
                }
            }
        }
    }

    /// Asks GitHub about every pull request whose task is not finished.
    func refreshOpenPullRequests(onlyIfDue: Bool = false) {
        guard let pullRequests else { return }
        for item in items() {
            // A closed pull request can be reopened, so only a merge stops
            // the checks.
            let needsMergeDetails = item.record?.mergedAt != nil
                && (item.record?.mergeTarget == nil || (item.record?.release != nil && item.record?.mergeCommit == nil))
                && item.record?.archivedAt == nil && item.record?.doneAt == nil && item.record?.shippedAt == nil
            guard item.allowsPullRequestActions, item.stage.isFinished == false || needsMergeDetails,
                  let link = item.pullRequest,
                  item.pullRequestState?.state != .merged || needsMergeDetails else { continue }
            if onlyIfDue {
                pullRequests.refreshIfNeeded(link)
            } else {
                pullRequests.refresh(link)
            }
        }
    }

    /// When the Tasks view opens: read tasks.toml again, ask GitHub, and
    /// look for release tags.
    func tasksViewDidOpen() {
        reloadConfig()
        refreshOpenPullRequests()
        Task { [weak coordinator] in
            await coordinator?.checkReleases()
        }
    }

    /// Publishes for a change of the records, the pull request answers or
    /// the merges. These sources publish before they change, so the items
    /// that the views draw next are not known here.
    private func publishForAnotherSource() {
        itemsAtLastSessionCheck = nil
        objectWillChange.send()
    }

    /// Runs the checks that follow a session change, once for a burst of
    /// changes, and then tells the views when the board is not what they
    /// drew. The registry publishes before it changes, so this runs on a
    /// later turn of the main actor. A status report that moves no item,
    /// such as one for a session outside a task space, publishes nothing:
    /// views that show sessions observe the session store themselves. The
    /// items can also change with the time alone, when a grace period ends;
    /// the session store publishes its registry again at that moment, and
    /// the comparison with the items of the last check finds the change.
    private func scheduleSessionCheck() {
        guard isTurnCheckScheduled == false else { return }
        isTurnCheckScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.isTurnCheckScheduled = false
            self.syncSessionTitles()
            self.refreshAfterTurnsEnded()
            self.coordinator?.finishReportedReleases()
            let items = self.items()
            let drawn = self.itemsAtLastSessionCheck
            self.itemsAtLastSessionCheck = items
            if items != drawn {
                self.objectWillChange.send()
            }
        }
    }

    /// Records the times of state changes once after a burst of changes to
    /// what a stage depends on; see `TaskCoordinator.recordStateTimes`. The
    /// publishers call this before their value changes, so the pass runs on
    /// a later turn of the main actor.
    private func scheduleStateTimesPass() {
        guard isStateTimesPassScheduled == false else { return }
        isStateTimesPassScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.isStateTimesPassScheduled = false
            self.coordinator?.recordStateTimes()
        }
    }

    /// Whether an action changed what a stage reads from the workspaces and
    /// nothing else announces: a task space opened or closed, or a turn in
    /// one became read or unread. A done mark and a pull request link reach
    /// the record through `syncRecords`.
    private static func stageInputsChanged(from previous: AppState, to next: AppState) -> Bool {
        guard previous.workspacesByID.count == next.workspacesByID.count else { return true }
        for (workspaceID, workspace) in next.workspacesByID where workspace.taskID != nil {
            guard let before = previous.workspacesByID[workspaceID] else { return true }
            if before.unreadPanelIDs != workspace.unreadPanelIDs { return true }
        }
        return false
    }

    private func syncSessionTitles() {
        guard let coordinator, let sessionRuntimeStore else { return }
        for record in coordinator.records.records {
            guard let workspaceID = record.taskSpaceWorkspaceID,
                  let title = TaskBoard.sessionTitle(record: record, workspaceID: workspaceID, registry: sessionRuntimeStore.sessionRegistry),
                  title != record.title else { continue }
            _ = coordinator.records.update(id: record.id) { $0.title = title }
        }
    }

    private func refreshAfterTurnsEnded() {
        guard let pullRequests, let store, let sessionRuntimeStore, let coordinator else { return }
        var working: Set<UUID> = []
        var links: [UUID: WorkspacePullRequestLink] = [:]
        for workspaceID in store.state.subspaceParentIDsByWorkspaceID().keys {
            guard let workspace = store.state.workspacesByID[workspaceID],
                  let link = TaskBoard.pullRequestLink(workspace) else { continue }
            if let record = workspace.taskID.flatMap(coordinator.records.record(id:)),
               TaskBoard.confirmedPullRequestLink(for: record, in: workspace) == nil { continue }
            links[workspaceID] = link
            if TaskBoard.agentActivity(sessionRuntimeStore.workspaceStatuses(for: workspaceID), in: workspace) == .working {
                working.insert(workspaceID)
            }
        }
        for workspaceID in workingTaskSpaceIDs.subtracting(working) {
            if let link = links[workspaceID] {
                pullRequests.refresh(link)
            }
        }
        workingTaskSpaceIDs = working
    }

    /// Copies what an open task space shows onto its record, so the task
    /// keeps it after the task space closes: the pull request link, the
    /// Scratchpads, and the done mark. A new link drops the old pull request's merge, and a merge
    /// GitHub already reported for the link is recorded at once.
    private func syncRecords(state: AppState) {
        guard let records = coordinator?.records else { return }
        for record in records.records {
            var next = record
            let workspace = record.taskSpaceWorkspaceID.flatMap { state.workspacesByID[$0] }
            if let workspaceID = record.taskSpaceWorkspaceID,
               let workspace = state.workspacesByID[workspaceID] {
                if record.release == nil,
                   let link = TaskBoard.pullRequestLink(workspace), next.pullRequestURL != link.url {
                    next.pullRequestURL = link.url
                    next.mergedAt = nil
                    next.mergeCommit = nil
                    next.mergeTarget = nil
                    next.apply(.dropped)
                    next.mergeRequestedAt = nil
                    next.mergeFailure = nil
                }
                let scratchpads = TaskScratchpad.updated(record.scratchpads ?? [], shown: workspace.scratchpads)
                next.scratchpads = scratchpads.isEmpty ? nil : scratchpads
                let request = sessionRuntimeStore?.workspaceMergeRequests[workspaceID]
                if TaskBoard.isInMergeFlow(next, request: request) == false {
                    next.doneAt = workspace.doneAt
                }
            }
            if let link = TaskBoard.confirmedPullRequestLink(for: next, in: workspace),
               let answer = pullRequests?.state(for: link), answer.state == .merged {
                if next.mergedAt == nil {
                    next.mergedAt = now()
                    next.mergeCommit = answer.mergeCommit
                    next.mergeFailure = nil
                }
                next.mergeCommit = next.mergeCommit ?? answer.mergeCommit
                if let target = answer.mergeTarget {
                    next.mergeTarget = target
                }
            }
            if next != record {
                _ = records.update(id: record.id) { $0 = next }
            }
        }
    }

    /// Tells the coordinator about task spaces that closed, after the other
    /// observers of the same change ran: the merge coordinator drops the
    /// closed workspace's request first. Only closes count: moving the last
    /// pane out also removes the workspace, but its terminal lives on.
    private func handleClosedTaskSpaces(after action: AppAction, from previousState: AppState, to nextState: AppState) {
        switch action {
        case .closeWorkspace, .closeWorkspaceTab, .closePanel, .closeWindow: break
        default: return
        }
        guard previousState.workspacesByID.count > nextState.workspacesByID.count else { return }
        let closedSpaces = previousState.workspacesByID.values
            .filter { $0.taskID != nil && nextState.workspacesByID[$0.id] == nil }
        guard closedSpaces.isEmpty == false else { return }
        let closed = closedSpaces.map(\.id)
        let tasks = Set(closedSpaces.compactMap(\.taskID))
        Task { @MainActor [weak self] in
            for workspaceID in closed {
                self?.coordinator?.mergedTaskSpaceClosed(workspaceID: workspaceID)
            }
            // A finished task ends when its task space closes: its
            // temporary folders go once its sessions have exited.
            self?.coordinator?.scheduleTemporaryFilesPass(for: tasks)
        }
    }

    /// Records a merge on the tasks whose pull request it is, then has the
    /// coordinator clean up those that merged on GitHub, where it is safe.
    /// A merge Toastty ran cleans up through its own request.
    private func recordAnswer(link: WorkspacePullRequestLink, state: TaskPullRequestState) {
        guard state.state == .merged, let store, let coordinator else { return }
        syncRecords(state: store.state)
        let merged = coordinator.records.records
            .filter { $0.release == nil && $0.pullRequestURL == link.url }
            .map(\.id)
        coordinator.cleanUpMergedTasks(merged)
    }
}

/// What `TaskBoard.items` reads, apart from the time. Two sources also
/// change their answers with the time alone, at the end of a grace period:
/// the session statuses and the pull request states. Each gives a number
/// that changes with its values and with those moments, so equal inputs
/// here always give equal items.
private struct BoardInputs: Equatable {
    var state: AppState
    var records: [TaskRecord]
    var mergeRequests: [UUID: WorkspaceMergeRequest]
    var config: TasksConfig?
    var repositoryRoots: [String: String]
    /// Covers the session registry: the statuses, and the session titles.
    var sessionStatusGeneration: Int?
    var pullRequestStateRevision: Int?
    var configReloadCount: Int
}

/// A board and the inputs it was built from.
private struct BuiltBoard {
    let inputs: BoardInputs
    let items: [TaskBoardItem]
    private let indexBySubject: [TaskBoardItem.Subject: Int]

    init(inputs: BoardInputs, items: [TaskBoardItem]) {
        self.inputs = inputs
        self.items = items
        indexBySubject = Dictionary(
            items.enumerated().map { ($0.element.id, $0.offset) },
            uniquingKeysWith: { first, _ in first }
        )
    }

    func item(_ subject: TaskBoardItem.Subject) -> TaskBoardItem? {
        indexBySubject[subject].map { items[$0] }
    }
}

extension SessionRuntimeStore {
    func workspaceAllowsPullRequestActions(_ workspace: WorkspaceState) -> Bool {
        guard let record = workspace.taskID.flatMap({ taskCoordinator?.records.record(id: $0) }),
              record.release != nil else { return true }
        return TaskBoard.confirmedPullRequestLink(for: record, in: workspace) != nil
    }

    /// Whether a task space's task has a merge its agent is checking, which
    /// the Merge button shows as under way.
    func isCheckingTaskMerge(workspaceID: UUID) -> Bool {
        guard let board = taskCoordinator?.board,
              let workspace = taskCoordinator?.store.state.workspacesByID[workspaceID],
              workspace.taskID != nil else { return false }
        let merge = board.item(taskSpace: workspace, statuses: workspaceStatuses(for: workspaceID))?.merge
        return merge == .checking || merge == .waitingForPrompt
    }

    /// Whether a task space takes a done mark from its checkbox, on the Mac
    /// or from a remote client; see `TaskBoardItem.acceptsDoneMark`.
    func taskSpaceAcceptsDoneMark(workspaceID: UUID) -> Bool {
        taskSpaceDoneMarkItem(workspaceID: workspaceID)?.acceptsDoneMark ?? true
    }

    func taskSpaceDoneMarkItem(workspaceID: UUID) -> TaskBoardItem? {
        guard let board = taskCoordinator?.board,
              let workspace = taskCoordinator?.store.state.workspacesByID[workspaceID],
              workspace.taskID != nil else { return nil }
        return board.item(taskSpace: workspace, statuses: workspaceStatuses(for: workspaceID))
    }

    /// Whether a task space's task has merged, through Toastty or on
    /// GitHub. Its Merge button then shows the merge as done instead of
    /// offering it again while the task space stays open.
    func isTaskMerged(workspaceID: UUID) -> Bool {
        guard let coordinator = taskCoordinator,
              let taskID = coordinator.store.state.workspacesByID[workspaceID]?.taskID else { return false }
        return coordinator.records.record(id: taskID)?.mergedAt != nil
    }

    /// Whether the workspace is a task space with a task record, whose
    /// Merge goes through the task.
    func isTaskSpaceWithRecord(workspaceID: UUID) -> Bool {
        guard let coordinator = taskCoordinator,
              let taskID = coordinator.store.state.workspacesByID[workspaceID]?.taskID else { return false }
        return coordinator.records.record(id: taskID) != nil
    }
}
