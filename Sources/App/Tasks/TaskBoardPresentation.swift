import CoreState
import RemoteProtocol
import SwiftUI

/// The words the sidebar and the Tasks view use for a task. Kept apart from
/// the views so they can be tested without hosting them.
enum TaskBoardPresentation {
    static func groupTitle(_ group: TaskStage.Group) -> String {
        switch group {
        case .needsYou: "Needs you"
        case .running: "Running"
        case .idle: "Idle"
        case .toShip: "To ship"
        case .done: "Done"
        case .archived: "Archived"
        }
    }

    /// The agent's display name, from its profile ID.
    static func agentName(_ item: TaskBoardItem) -> String {
        guard let agent = item.record?.resolved?.agent ?? item.record?.pinned.agent, agent.isEmpty == false else {
            return "The agent"
        }
        return agent.prefix(1).uppercased() + agent.dropFirst()
    }

    /// One line on what the task is doing or waiting for.
    /// What a critical task does now, in the words its red row and the
    /// coordinator's bar use: "asks you", "needs you", "recovery running",
    /// or the stage's own word. The iPhone reads the same words from the
    /// task's group and mark (`RemoteTaskSummary.criticalStateText`).
    static func criticalStateText(_ item: TaskBoardItem) -> String {
        let group: RemoteTaskGroup = switch item.stage.group {
        case .needsYou: .needsYou
        case .running: .running
        case .idle: .idle
        case .toShip: .toShip
        case .done: .done
        case .archived: .archived
        }
        return TaskCritical.stateText(group: group, asksUser: item.stage == .needsYou(.awaitingReply))
    }

    /// The critical tasks, as the coordinator's bar and the sidebar's red
    /// rows list them: the oldest outage first.
    static func criticalTasks(_ items: [TaskBoardItem]) -> [(item: TaskBoardItem, task: CriticalTaskItem)] {
        items.compactMap { item -> (item: TaskBoardItem, task: CriticalTaskItem)? in
            guard let taskID = item.taskID, let critical = item.critical else { return nil }
            return (item, CriticalTaskItem(id: taskID, title: item.title, critical: critical, state: criticalStateText(item)))
        }
        .sorted { CriticalTaskItem.precedes($0.task, $1.task) }
    }

    static func statusLine(_ item: TaskBoardItem, now: Date = Date()) -> String {
        let line = stageStatusLine(item, now: now)
        guard let until = item.cleanupHeldUntil else { return line }
        return "\(line) · \(heldCleanupPhrase(until: until, now: now))"
    }

    /// The coordinator's task chip shows the agent's activity for these stages.
    static func showsAgentActivity(_ item: TaskBoardItem) -> Bool {
        switch item.stage {
        case .running, .idle: item.agent == .working
        default: false
        }
    }

    /// Whether the task lists in Needs you for its unread finished turn
    /// while its stage is calmer, as a task whose agent ended its turn to
    /// wait on another task does. The sidebar draws its task space's row as
    /// any other unread turn, and the Tasks view draws its row the same way.
    static func showsUnreadTurnOverStage(_ item: TaskBoardItem) -> Bool {
        guard item.taskSpaceStatus == .ready else { return false }
        switch item.stage {
        case .running, .idle: return true
        case .starting, .needsYou, .toShip, .done, .archived: return false
        }
    }

    /// The Tasks view row's line: the stage's, unless the row lists for an
    /// unread finished turn; see `showsUnreadTurnOverStage`. A merge under
    /// way keeps its own line, since the merge goes on without the user, and
    /// so does a message that waits (`heldMessageLine`).
    static func tasksViewStatusLine(_ item: TaskBoardItem, now: Date = Date()) -> String {
        showsUnreadTurnOverStage(item) && item.merge == nil && heldMessageLine(item) == nil
            ? finishedTurnLine(item) : statusLine(item, now: now)
    }

    private static func finishedTurnLine(_ item: TaskBoardItem) -> String {
        "\(agentName(item)) finished · waiting for you"
    }

    /// When a held task space closes, in whole hours rounded up.
    static func heldCleanupPhrase(until: Date, now: Date) -> String {
        let remaining = until.timeIntervalSince(now)
        guard remaining > 0 else { return "task space closes soon" }
        return "task space closes in \(Int((remaining / 3_600).rounded(.up))) h"
    }

    /// `statusLine` without the held task space's countdown, which changes
    /// each hour.
    static func stageStatusLine(_ item: TaskBoardItem, now: Date = Date()) -> String {
        switch item.stage {
        case .starting:
            switch item.record?.setup {
            case .started?:
                return item.record.map { "Moving to worktree · \(TaskSetupPresentation.startWorkStep($0))" } ?? "Moving to worktree"
            default: return "Setting up"
            }
        case .needsYou(let attention):
            switch attention {
            case .pickWorkspace: return "⚠ pick a workspace"
            case .setupFailed: return "⚠ setup failed"
            case .moveFailed: return "⚠ worktree failed"
            case .taskSpaceClosed: return "Task space closed before the task finished"
            case .agentNeedsInput: return "\(agentName(item)) is waiting for your input"
            case .startWaitsInTerminal: return "\(agentName(item)) may be waiting in its terminal"
            case .awaitingReply: return replyLine(item)
            case .agentError: return "\(agentName(item)) stopped with an error"
            case .review, .readyForReview:
                if item.record?.mergeFailure != nil { return "⚠ merge stopped" }
                // A held message goes first, as on the sidebar row; the
                // detail pane still says why GitHub could not be read.
                if let held = heldMessageLine(item) { return held }
                if attention == .review, let problem = item.pullRequestLookupProblem { return lookupProblemLine(problem) }
                return "Ready for your review"
            case .agentFinished: return heldMessageLine(item) ?? finishedTurnLine(item)
            case .cleanupStopped:
                switch item.record?.cleanup?.kind {
                case .archive?: return "⚠ archive stopped"
                case .release?: return "Released · clean up?"
                case .merge?, nil: return "Merged · clean up?"
                }
            }
        case .running:
            switch item.merge {
            case .waitingForPrompt?:
                return item.record?.mergePromptWait.map { "Merge waits: \(promptHoldPhrase($0))" } ?? "Merging…"
            case .checking?, .merging?: return "Merging…"
            case .waitingForChecks?: return "Waiting for checks"
            case .cleaningUp?: return "Cleaning up…"
            case nil: break
            }
            if let held = heldMessageLine(item) { return held }
            switch item.agent {
            case .working: return "\(agentName(item)) · working"
            case .none: return "No agent running"
            case .starting, .finished, .idle, .needsInput, .error:
                if let waitingOn = item.waitingOnTitle {
                    return "\(agentName(item)) · waiting for \(waitingOn)"
                }
                return "\(agentName(item)) · idle"
            }
        case .idle:
            if let held = heldMessageLine(item) { return held }
            if restingWait(item) != nil {
                let agent = item.agent == TaskAgentActivity.none ? "No agent running" : agentName(item)
                return "\(agent) · \(waitingLine(item, now: now, capitalized: false))"
            }
            switch item.agent {
            case .none: return "No agent running"
            case .starting: return "\(agentName(item)) · starting"
            case .working, .finished, .idle, .needsInput, .error: return "\(agentName(item)) · idle"
            }
        case .toShip: return item.finishedThroughChildren ? "Child tasks merged · waiting for a release" : "Merged · waiting for a release"
        case .done: return item.record?.shippedAt != nil ? "Shipped" : "Done"
        case .archived: return "Archived"
        }
    }

    /// The status line of a task whose pull request Toastty cannot read
    /// from GitHub, with what to do.
    static func lookupProblemLine(_ problem: PullRequestLookupProblem) -> String {
        switch problem {
        case .ghMissing: "⚠ install gh to check the PR"
        case .notSignedIn: "⚠ run gh auth login to check the PR"
        case .other: "⚠ PR check failed"
        }
    }

    /// Why Toastty cannot read the pull request, and what to do, for the
    /// detail pane and `task get`.
    static func lookupProblemReason(_ problem: PullRequestLookupProblem) -> String {
        switch problem {
        case .ghMissing:
            "gh is not installed, or not on your login shell's PATH: install it (brew install gh), then run gh auth login"
        case .notSignedIn:
            "gh is not signed in to GitHub: run gh auth login in a terminal"
        case .other(let message):
            "gh could not read the PR: \(message)"
        }
    }

    /// What a task that waits for the user's reply shows: the agent's
    /// question when it gave one.
    static func replyLine(_ item: TaskBoardItem) -> String {
        if let question = item.record?.replyRequest?.question {
            return "Asks: \(question)"
        }
        return "\(agentName(item)) is waiting for your reply"
    }

    /// The agent's `task waiting` mark while the task rests in Idle: the
    /// task waits on something outside Toastty, and its rows show a clock.
    /// A task whose agent works, or that needs the user, shows that
    /// instead.
    static func restingWait(_ item: TaskBoardItem) -> TaskWaiting? {
        item.stage == .idle ? item.record?.waiting : nil
    }

    /// What a task that waits outside Toastty waits for, and when its wake
    /// comes: "Waiting for email replies · wakes Dec 1". The sidebar row
    /// shows it under the clock; the status line adds the agent's name.
    static func waitingLine(_ item: TaskBoardItem, now: Date = Date(), capitalized: Bool = true) -> String {
        guard let waiting = item.record?.waiting else { return "" }
        let wake = waiting.hasPendingWake ? waiting.wakeAt.map { " · wakes \(wakePhrase($0, now: now))" } : nil
        return "\(capitalized ? "Waiting" : "waiting") for \(waiting.on)\(wake ?? "")"
    }

    /// When a wait's wake comes, for a row: "9:00 AM" today, "Dec 1" this
    /// year, "Feb 1, 2027" later.
    static func wakePhrase(_ date: Date, now: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDate(date, inSameDayAs: now) {
            return date.formatted(date: .omitted, time: .shortened)
        }
        if calendar.component(.year, from: date) == calendar.component(.year, from: now) {
            return date.formatted(.dateTime.month(.abbreviated).day())
        }
        return date.formatted(.dateTime.month(.abbreviated).day().year())
    }

    /// What a merge prompt or a queued message waits for, in words that
    /// start lowercase, for "Merge waits: …" and "Message waits: …", for
    /// `task get`, and for the reason when a merge prompt never got to the
    /// agent.
    static func promptHoldPhrase(_ wait: TaskPromptWait) -> String {
        switch wait.hold {
        case nil, .agentStarting?:
            return "the agent has not opened its prompt"
        case .agentWorking?:
            return "the agent is working on a turn"
        case .agentAsks?:
            return "the agent is asking something in its terminal"
        case .possibleDraft?:
            let time = wait.typedAt.map { " at \($0.formatted(date: .omitted, time: .shortened))" } ?? ""
            return "you typed in the agent's terminal\(time), and that text can still be at its prompt"
        case .otherMessage?:
            return "another message goes to the agent first"
        case .agentStopped?:
            return "the agent stopped with an error"
        case .agentNotRunning?:
            return "no agent runs in the task"
        case .taskQuestion?:
            return "the task's question waits for your answer"
        case .turnCutOff?:
            return "a quit cut off the agent's last turn, and the agent has not started a new one"
        }
    }

    /// "Message waits: …" while a queued message waits for something that
    /// does not end by itself: text that someone typed at the agent's
    /// prompt, a turn that a quit cut off, or no agent. The other holds
    /// end as the agent goes on, and the task's line already says what the
    /// agent does. `nil` in a stage whose line matters more, such as a
    /// question for the user or a finished task, and while a merge is
    /// under way or stopped.
    static func heldMessageLine(_ item: TaskBoardItem) -> String? {
        switch item.stage {
        case .running, .idle, .needsYou(.agentFinished), .needsYou(.review), .needsYou(.readyForReview): break
        default: return nil
        }
        guard item.merge == nil, let record = item.record, record.mergeFailure == nil,
              let wait = record.nextWaitingMessage?.promptWait else { return nil }
        switch wait.hold {
        case .possibleDraft?, .turnCutOff?, .agentNotRunning?: break
        default: return nil
        }
        let count = record.waitingMessages.count
        return "\(count == 1 ? "Message waits" : "\(count) messages wait"): \(promptHoldPhrase(wait))"
    }

    /// When a wait's wake comes, for the detail pane: "on Dec 1 at 9:00 AM".
    static func wakeDetailPhrase(_ date: Date, now: Date) -> String {
        let time = date.formatted(date: .omitted, time: .shortened)
        if Calendar.current.isDate(date, inSameDayAs: now) { return "today at \(time)" }
        return "on \(wakePhrase(date, now: now)) at \(time)"
    }

    /// What the mark of a task the user asked to release right after its
    /// merge says, in tooltips and spoken labels.
    static let releaseAfterMergeLabel = "release right after merge"

    /// When the user asked to release the task right after it merges, while
    /// the request still waits: `nil` once the task is Done or archived.
    static func releaseAfterMergeRequestedAt(_ item: TaskBoardItem) -> Date? {
        item.stage.isFinished ? nil : item.record?.releaseAfterMerge?.requestedAt
    }

    /// `label`, with the request's mark added when the task's rows show it.
    static func addingReleaseAfterMerge(to label: String, _ item: TaskBoardItem) -> String {
        releaseAfterMergeRequestedAt(item) == nil ? label : "\(label), \(releaseAfterMergeLabel)"
    }

    /// The stage's name and why, for the detail pane.
    static func stageDescription(_ item: TaskBoardItem, now: Date = Date()) -> (stage: String, why: String) {
        let description = stageDescriptionWithoutHold(item, now: now)
        guard let until = item.cleanupHeldUntil else { return description }
        return (description.stage, "\(description.why), \(heldCleanupPhrase(until: until, now: now))")
    }

    /// `stageDescription` without the held task space's countdown, which
    /// changes each hour.
    static func stageDescriptionWithoutHold(_ item: TaskBoardItem, now: Date = Date()) -> (stage: String, why: String) {
        switch item.stage {
        case .starting: return ("Starting", statusLine(item))
        case .needsYou(let attention):
            switch attention {
            case .pickWorkspace(let reason), .setupFailed(let reason), .moveFailed(let reason):
                return ("Needs you", reason)
            case .taskSpaceClosed: return ("Needs you", "task space closed")
            case .agentNeedsInput: return ("Needs you", "the agent asked for input")
            case .startWaitsInTerminal:
                return ("Needs you", "the agent has not started its first prompt; it may wait for an answer in its terminal, such as a login or a folder-trust question")
            case .awaitingReply: return ("Needs you", "the agent asked a question")
            case .agentError: return ("Needs you", "the agent stopped with an error")
            case .review, .readyForReview:
                if let failure = item.record?.mergeFailure {
                    return ("Review", "the last merge stopped: \(failure.reason)")
                }
                if attention == .readyForReview { return ("Review", "marked ready, agent idle") }
                if let problem = item.pullRequestLookupProblem { return ("Review", lookupProblemReason(problem)) }
                return ("Review", item.pullRequestState == nil ? "PR linked, agent idle" : "PR open, agent idle")
            case .agentFinished: return ("Needs you", "the agent finished its turn")
            case .cleanupStopped(let reason): return ("Needs you", reason)
            }
        case .running: return ("Running", statusLine(item, now: now))
        case .idle:
            if let waiting = restingWait(item) {
                let wake = waiting.hasPendingWake
                    ? waiting.wakeAt.map { "; Toastty wakes the agent \(wakeDetailPhrase($0, now: now))" } : nil
                return ("Idle", "waiting for \(waiting.on)\(wake ?? "")")
            }
            return ("Idle", statusLine(item, now: now))
        case .toShip:
            return ("To ship", item.finishedThroughChildren ? "child tasks merged, waiting for a release tag" : "merged, waiting for a release tag")
        case .done:
            if item.finishedThroughChildren { return ("Done", "child tasks finished") }
            if let tags = shippedTags(item.record) { return ("Done", "shipped in \(tags)") }
            return ("Done", item.record?.mergedAt != nil || item.pullRequestState?.state == .merged ? "merged" : "marked done")
        case .archived: return ("Archived", "closed without finishing")
        }
    }

    private static func shippedTags(_ record: TaskRecord?) -> String? {
        guard let record else { return nil }
        if record.shippedAt != nil, let completion = record.release?.completion {
            return completion.tags.map(\.tag).joined(separator: ", ")
        }
        return record.releaseTag
    }

    /// The task actions the detail pane offers, in order.
    enum DetailAction: Hashable, CustomStringConvertible {
        case merge
        case mergeWithoutChecks
        case cancelMerge
        case markDone
        case archive
        case cleanUp
        case keepAsIs
        /// A merged task whose task space Toastty holds open: clean up now.
        case closeTaskSpace

        var title: String {
            switch self {
            case .merge: "Merge"
            case .mergeWithoutChecks: "Merge Without Checks"
            case .cancelMerge: "Cancel Merge"
            case .markDone: "Mark Done"
            case .archive: "Archive…"
            case .cleanUp: "Clean Up"
            case .keepAsIs: "Keep As Is"
            case .closeTaskSpace: "Close Task Space"
            }
        }

        var isPrimary: Bool { self == .merge || self == .cleanUp }

        var help: String {
            switch self {
            case .merge: "The task's agent checks the pull request, then merges it; Toastty then closes the task space and removes its worktree"
            case .mergeWithoutChecks: "Merge the pull request now, without the agent's checks"
            case .cancelMerge: "Stop the merge: the agent's check, or Toastty's wait for GitHub's checks"
            case .markDone: "Finish the task without a merge"
            case .archive: "Close the task without merging"
            case .cleanUp: "Try the cleanup again"
            case .keepAsIs: "Leave the task space and worktree as they are"
            case .closeTaskSpace: "Close the task space, remove its worktree and delete its branches now, instead of a day after the merge"
            }
        }

        /// The start of a failure alert's title, before the task's title.
        var failureTitle: String {
            switch self {
            case .merge, .mergeWithoutChecks: "Unable to Merge"
            case .cancelMerge: "Unable to Cancel the Merge of"
            case .markDone: "Unable to Mark Done"
            case .archive: "Unable to Archive"
            case .cleanUp: "Unable to Clean Up"
            case .keepAsIs: "Unable to Keep As Is"
            case .closeTaskSpace: "Unable to Close the Task Space of"
            }
        }

        var description: String {
            switch self {
            case .merge: "merge"
            case .mergeWithoutChecks: "mergeWithoutChecks"
            case .cancelMerge: "cancelMerge"
            case .markDone: "markDone"
            case .archive: "archive"
            case .cleanUp: "cleanUp"
            case .keepAsIs: "keepAsIs"
            case .closeTaskSpace: "closeTaskSpace"
            }
        }
    }

    static func detailActions(_ item: TaskBoardItem) -> [DetailAction] {
        guard let record = item.record else { return [] }
        if case .needsYou(.cleanupStopped) = item.stage {
            return [.cleanUp, .keepAsIs]
        }
        switch item.merge {
        case .waitingForPrompt?, .checking?, .waitingForChecks?:
            return [.cancelMerge]
        case .merging?, .cleaningUp?:
            return []
        case nil:
            break
        }
        if item.cleanupHeldUntil != nil {
            return [.closeTaskSpace]
        }
        switch item.stage {
        case .needsYou(let attention) where attention.isBeforeStart == false && attention != .taskSpaceClosed:
            break
        case .running, .idle:
            break
        case .needsYou(.taskSpaceClosed):
            return [.archive]
        default:
            return []
        }
        var actions: [DetailAction] = []
        if item.allowsPullRequestActions, item.hasOpenPullRequest, item.taskSpaceWorkspaceID != nil {
            actions += [.merge, .mergeWithoutChecks]
        } else if record.release == nil, item.permitsMarkDoneAtPrompt {
            actions.append(.markDone)
        }
        actions.append(.archive)
        return actions
    }

    /// One item of a task's menu, with what it acts on. The detail pane
    /// shows these as buttons, and a task's rows show them as a context menu.
    enum MenuItem: Hashable {
        case openTaskSpace(workspaceID: UUID)
        case openPullRequest(number: Int, url: URL)
        case trackAsTask(workspaceID: UUID)
        /// `showsShortcut` while Option+Shift+M would run this action: the
        /// task space is the one the window shows.
        case action(DetailAction, taskID: UUID, showsShortcut: Bool = false)
        case retry(taskID: UUID, title: String)
        case delete(taskID: UUID)
        #if os(Linux)
        /// A finished task: opens New Task with the task's saved context
        /// attached (Linux-first).
        case continueAsNewTask(taskID: UUID)
        #endif

        var title: String {
            switch self {
            case .openTaskSpace: "Open Task Space"
            case .openPullRequest(let number, _): "Open PR #\(number)"
            case .trackAsTask: "Track as Task"
            case .action(let action, _, let showsShortcut):
                showsShortcut ? ToasttyKeyboardShortcuts.mergeWorkspacePullRequest.menuTitle(action.title) : action.title
            case .retry(_, let title): title
            case .delete: "Delete Task"
            #if os(Linux)
            case .continueAsNewTask: "Continue as New Task"
            #endif
            }
        }

        var isDestructive: Bool {
            if case .delete = self { return true }
            return false
        }

        /// The item without its shortcut hint, to compare a menu built
        /// earlier with the task's menu now.
        var withoutShortcut: Self {
            if case .action(let action, let taskID, true) = self {
                return .action(action, taskID: taskID)
            }
            return self
        }
    }

    /// The task's menu, in sections: where to go, then what to do. The
    /// detail pane's actions come in its order; one that does not apply now
    /// is left out, as in the command palette. Open Task Space is left out
    /// when `currentWorkspaceID` is the task space, which the window already
    /// shows. `showsMergeShortcut` when Option+Shift+M would merge it there.
    static func menuItems(
        _ item: TaskBoardItem,
        currentWorkspaceID: UUID? = nil,
        showsMergeShortcut: Bool = false
    ) -> [[MenuItem]] {
        if item.stage.isBeforeStart {
            guard let record = item.record else { return [] }
            return [setupMenuItems(record)]
        }
        var navigation: [MenuItem] = []
        let isCurrent = item.taskSpaceWorkspaceID != nil && item.taskSpaceWorkspaceID == currentWorkspaceID
        if let workspaceID = item.taskSpaceWorkspaceID, isCurrent == false {
            navigation.append(.openTaskSpace(workspaceID: workspaceID))
        }
        if let link = item.pullRequest, let url = URL(string: link.url) {
            navigation.append(.openPullRequest(number: link.number, url: url))
        }
        if case .taskSpace(let workspaceID) = item.id {
            navigation.append(.trackAsTask(workspaceID: workspaceID))
        }
        var actions: [MenuItem] = []
        if let record = item.record {
            actions = detailActions(item).map { action in
                .action(action, taskID: record.id, showsShortcut: action == .merge && isCurrent && showsMergeShortcut)
            }
            if item.stage == .needsYou(.taskSpaceClosed) {
                actions.append(.delete(taskID: record.id))
            }
            #if os(Linux)
            if canContinueAsNewTask(item) {
                actions.append(.continueAsNewTask(taskID: record.id))
            }
            #endif
        }
        return [navigation, actions].filter { $0.isEmpty == false }
    }

    #if os(Linux)
    /// A task whose work finished, merged or marked done, can hand its
    /// context to a new task. An archived task's work was dropped.
    static func canContinueAsNewTask(_ item: TaskBoardItem) -> Bool {
        guard item.record != nil else { return false }
        switch item.stage.group {
        case .done, .toShip: return true
        case .needsYou, .running, .idle, .archived: return false
        }
    }
    #endif

    /// A task that has not started yet: retry what failed, or delete it.
    static func setupMenuItems(_ record: TaskRecord) -> [MenuItem] {
        var items: [MenuItem] = []
        if TaskSetupPresentation.canRetry(record) {
            items.append(.retry(taskID: record.id, title: record.setup.isStarted ? "Retry Move" : "Retry Setup"))
        }
        items.append(.delete(taskID: record.id))
        return items
    }

    static func pullRequestLine(_ item: TaskBoardItem) -> String? {
        guard let link = item.pullRequest else { return nil }
        guard let state = item.pullRequestState else { return "PR #\(link.number)" }
        if state.state == .open, state.isDraft {
            return "PR #\(link.number) · draft"
        }
        return "PR #\(link.number) · \(state.state.rawValue)"
    }

    /// "Created from the CLI · 2d ago · toastty".
    static func originLine(_ item: TaskBoardItem, now: Date) -> String {
        guard let record = item.record else {
            return ["Task space without a task record", item.projectTitle].compactMap { $0 }.joined(separator: " · ")
        }
        let source: String
        switch record.source {
        case .cli: source = "Created from the CLI"
        case .agent: source = "Created by an agent"
        case .recovered: source = "Rebuilt from its task space"
        case .adopted: source = "Tracked from an existing task space"
        case .quickEntry: source = "Created from quick entry"
        case .remoteDevice: source = "Created from Toastty Mobile"
        }
        let age = TaskAge.label(since: record.createdAt, now: now)
        return [source, age == "now" ? "just now" : "\(age) ago", item.projectTitle].compactMap { $0 }.joined(separator: " · ")
    }

    /// What happened to the task, oldest first.
    static func history(_ item: TaskBoardItem) -> [String] {
        guard let record = item.record else { return [] }
        var lines = ["Created" + (record.attachments.isEmpty ? "" : ", with \(record.attachments.count) \(record.attachments.count == 1 ? "attachment" : "attachments")")]
        if let worktree = record.worktree {
            if worktree.isDetached {
                let at = record.operation.base.map { " at \($0.ref) (\($0.sha.prefix(8)))" } ?? ""
                lines.append("Started in a worktree on no branch\(at)")
            } else {
                lines.append("Moved to worktree \(worktree.branch)")
            }
        }
        if let link = item.pullRequest {
            lines.append("PR #\(link.number) opened")
        }
        if record.readyForReviewAt != nil { lines.append("Marked ready for review") }
        if record.mergeRequestedAt != nil { lines.append("Merge accepted") }
        if record.mergeCancelledAt != nil, record.mergeRequestedAt == nil { lines.append("Merge cancelled") }
        if let release = record.release {
            lines.append("Releasing \(release.childTaskIDs.count) \(release.childTaskIDs.count == 1 ? "task" : "tasks")")
        }
        if record.mergedAt != nil { lines.append("Merged") }
        if let tags = shippedTags(record) { lines.append("Shipped in \(tags)") }
        if record.doneAt != nil { lines.append("Marked done") }
        if record.archivedAt != nil { lines.append("Archived") }
        if record.attachmentsRemovedAt != nil { lines.append("Attached files removed a week after it finished") }
        if let cleanup = record.cleanup {
            lines.append(contentsOf: cleanup.stepsDone.map { $0.prefix(1).uppercased() + $0.dropFirst() })
        }
        return lines
    }
}

/// Where a task's setup or its move into a worktree stands, for the
/// Starting rows and the setup card.
enum TaskSetupPresentation {
    /// Whether setup has not finished, or the move into a worktree is
    /// running or failed: the setup card's controls apply.
    static func isSettingUp(_ record: TaskRecord) -> Bool {
        guard record.setup.isStarted else { return true }
        switch record.startWork?.state {
        case .running?, .failed?: return true
        case .setAside?, .finished?, nil: return false
        }
    }

    /// What a move into a worktree is doing now, from the steps it saved.
    static func startWorkStep(_ record: TaskRecord) -> String {
        let operation = record.operation
        if record.worktree == nil {
            return "making the worktree"
        }
        if operation.hookFinishedAt == nil {
            return "running create_hook"
        }
        guard let session = operation.worktreeSession, session.sessionID != nil else {
            return "waiting for the agent's turn to end"
        }
        if session.forked, session.nativeConversationID == nil {
            return "waiting for the forked agent"
        }
        return "closing the old session"
    }

    /// Whether Retry applies: setup or a move into a worktree failed, also
    /// a failed move that the agent went on without.
    static func canRetry(_ record: TaskRecord) -> Bool {
        if case .setupFailed = record.setup { return true }
        return record.setup.isStarted && failedMoveReason(record) != nil
    }

    /// Why setup or the move failed.
    static func failureReason(_ record: TaskRecord) -> String? {
        if case .setupFailed(let reason) = record.setup { return reason }
        return record.setup.isStarted ? failedMoveReason(record) : nil
    }

    private static func failedMoveReason(_ record: TaskRecord) -> String? {
        switch record.startWork?.state {
        case .failed(let reason)?, .setAside(let reason)?: reason
        case .running?, .finished?, nil: nil
        }
    }
}
