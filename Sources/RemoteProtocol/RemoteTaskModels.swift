import Foundation

/// The Mac's task board, for a client that shows tasks. The Mac computes
/// each task's stage, its wording, and the board's groups, so the
/// Mac and the client always agree. The session snapshot carries it when the
/// host advertises `tasks`; it is absent while the task system is off and
/// from older hosts.
public struct RemoteTaskBoard: Codable, Equatable, Sendable {
    /// The tasks the groups below name, every task that waits to ship, and
    /// every task whose task space is open, in the Mac sidebar's order.
    public var tasks: [RemoteTaskSummary]
    /// The board's row groups. Each lists a task under the task
    /// that started it, in the group of the more urgent of the two.
    public var needsYou: [RemoteTaskBoardEntry]
    public var running: [RemoteTaskBoardEntry]
    public var idle: [RemoteTaskBoardEntry]
    /// One lane for each project with merged tasks that wait for a release.
    public var toShip: [RemoteTaskShipLane]
    public var doneCount: Int
    /// The finished tasks of each open project, which leave its card.
    public var finishedByProject: [RemoteTaskProjectTally]
    /// Names the Mac's list of recent Done and archived tasks
    /// (`RemoteFinishedTasks`), which a device reads from
    /// `RemoteFinishedTasksPolicy.path` when the revision is new, for the
    /// chips of links to them. Absent from older hosts.
    public var finishedTasksRevision: String?

    public init(
        tasks: [RemoteTaskSummary] = [],
        needsYou: [RemoteTaskBoardEntry] = [],
        running: [RemoteTaskBoardEntry] = [],
        idle: [RemoteTaskBoardEntry] = [],
        toShip: [RemoteTaskShipLane] = [],
        doneCount: Int = 0,
        finishedByProject: [RemoteTaskProjectTally] = [],
        finishedTasksRevision: String? = nil
    ) {
        self.tasks = tasks
        self.needsYou = needsYou
        self.running = running
        self.idle = idle
        self.toShip = toShip
        self.doneCount = doneCount
        self.finishedByProject = finishedByProject
        self.finishedTasksRevision = finishedTasksRevision
    }
}

/// One row of a Status group.
public struct RemoteTaskBoardEntry: Codable, Equatable, Sendable {
    /// A `RemoteTaskSummary.id` in the same board.
    public var taskID: UUID
    /// Drawn under the task that started it.
    public var isLinkedChild: Bool
    /// The task's own stage is in a calmer group, and it lists here to keep
    /// its family together. Kept on the wire for older apps; the phone draws
    /// the row like any other.
    public var isContext: Bool

    public init(taskID: UUID, isLinkedChild: Bool = false, isContext: Bool = false) {
        self.taskID = taskID
        self.isLinkedChild = isLinkedChild
        self.isContext = isContext
    }
}

/// A project's merged tasks that wait for a release.
public struct RemoteTaskShipLane: Codable, Equatable, Sendable, Identifiable {
    /// The project's root directory, else its title. A lane groups by
    /// root, so its tasks can belong to more than one project workspace, or
    /// to none that is open. A client finds a project's To ship tasks by
    /// each task's `projectWorkspaceID`, as the Mac's project card does.
    public var id: String
    public var projectTitle: String
    public var count: Int
    /// The lane's most recently merged tasks, newest first; at most a few.
    /// Kept for older clients; `taskIDs` lists them all.
    public var recentTaskIDs: [UUID]
    /// Every task in the lane, newest merge first. The board's `tasks`
    /// lists each of them. Absent from older hosts, which send only
    /// `recentTaskIDs`.
    public var taskIDs: [UUID]?

    public init(
        id: String,
        projectTitle: String,
        count: Int,
        recentTaskIDs: [UUID] = [],
        taskIDs: [UUID]? = nil
    ) {
        self.id = id
        self.projectTitle = projectTitle
        self.count = count
        self.recentTaskIDs = recentTaskIDs
        self.taskIDs = taskIDs
    }
}

public struct RemoteTaskProjectTally: Codable, Equatable, Sendable {
    public var projectWorkspaceID: UUID
    public var toShipCount: Int
    public var doneCount: Int

    public init(projectWorkspaceID: UUID, toShipCount: Int, doneCount: Int) {
        self.projectWorkspaceID = projectWorkspaceID
        self.toShipCount = toShipCount
        self.doneCount = doneCount
    }
}

/// Where a task stands. The group follows the task's own stage.
public enum RemoteTaskGroup: String, Codable, Equatable, Sendable {
    case needsYou = "needs_you"
    case running
    case idle
    case toShip = "to_ship"
    case done
    case archived
}

/// What a task's stage adds to its task space's status mark. An agent that
/// works, waits for approval, or stopped with an error still shows first;
/// without a mark, the task space's sessions decide.
public enum RemoteTaskMark: String, Codable, Equatable, Sendable {
    /// The agent asked the user a question and waits for the reply.
    case question
    /// A pull request, or work marked ready, waits for the user's review.
    case review
    case toShip = "to_ship"
    case done
    /// Setup or the move into a worktree is under way.
    case starting
    /// The task rests in Idle while it waits on something outside Toastty,
    /// such as an email reply or a date (`task waiting`): a still clock.
    /// A phone that does not know it reads it as no mark.
    case waiting
}

/// Why a task in Needs you needs the user, as `task get` names the reason
/// of its stage. A reason that this build does not know reads as none.
public enum RemoteTaskAttention: String, Codable, Equatable, Sendable {
    /// Triage could not place the task; the user picks a workspace.
    case pickWorkspace = "pick_workspace"
    case setupFailed = "setup_failed"
    /// The move into a worktree failed.
    case moveFailed = "move_failed"
    /// The task space closed before the task finished.
    case taskSpaceClosed = "task_space_closed"
    /// The agent waits at its prompt for an answer or an approval.
    case agentNeedsInput = "agent_needs_input"
    /// The agent never began the task's first prompt: it most likely waits
    /// in its terminal, such as for a login or a folder-trust question.
    case startWaitsInTerminal = "start_waits_in_terminal"
    /// The agent asked a question and waits for the reply.
    case awaitingReply = "awaiting_reply"
    case agentError = "agent_error"
    case review
    case readyForReview = "ready_for_review"
    /// The agent finished a turn that the user has not read yet.
    case agentFinished = "agent_finished"
    /// The cleanup after a merge, an archive or a release stopped.
    case cleanupStopped = "cleanup_stopped"

    /// The task stopped, and only the user can move it on: its setup, its
    /// move, its agent or its cleanup. A question, a review and a turn
    /// that the user has not read are not stops.
    public var isStop: Bool {
        switch self {
        case .pickWorkspace, .setupFailed, .moveFailed, .taskSpaceClosed, .agentNeedsInput, .startWaitsInTerminal,
             .agentError, .cleanupStopped: true
        case .awaitingReply, .review, .readyForReview, .agentFinished: false
        }
    }

    /// The user answers the stop in the task's terminal.
    public var waitsInTerminal: Bool {
        switch self {
        case .agentNeedsInput, .startWaitsInTerminal, .agentError: true
        case .pickWorkspace, .setupFailed, .moveFailed, .taskSpaceClosed, .awaitingReply, .review, .readyForReview,
             .agentFinished, .cleanupStopped: false
        }
    }
}

/// A release task's finished release, as its record holds it: present only
/// after the release agent reported it.
public struct RemoteTaskRelease: Codable, Equatable, Sendable {
    /// A release holds at most this many tags.
    public static let maximumTagCount = 20

    /// The tags that the release agent reported and Toastty found on the
    /// remote, in its order.
    public var tags: [String]

    public init(tags: [String]) {
        self.tags = tags.prefix(Self.maximumTagCount).map(RemoteTaskSummary.bounded)
    }

    private enum CodingKeys: String, CodingKey {
        case tags
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(tags: try container.decode([String].self, forKey: .tags))
    }
}

/// One of a task's Scratchpads, such as its verification report. A client
/// reads it with `RemotePreviewTarget.taskScratchpad`, also after the
/// task's space closed.
public struct RemoteTaskScratchpad: Codable, Equatable, Sendable, Identifiable {
    /// A summary holds at most this many: the newest.
    public static let maximumCount = 20

    public var id: UUID { documentID }
    public var documentID: UUID
    public var title: String

    public init(documentID: UUID, title: String) {
        self.documentID = documentID
        self.title = RemoteTaskSummary.bounded(title)
    }
}

public enum RemoteTaskPullRequestState: String, Codable, Equatable, Sendable {
    case open
    case draft
    case merged
    case closed
}

/// The checks of an open pull request's head commit, taken together, as
/// GitHub last reported them.
public enum RemoteTaskPullRequestChecks: String, Codable, Equatable, Sendable {
    case passing
    case running
    case failing
}

public struct RemoteTaskPullRequest: Codable, Equatable, Sendable {
    public var number: Int
    public var url: URL
    /// Absent until the Mac has asked GitHub.
    public var state: RemoteTaskPullRequestState?
    /// The head commit's checks while the pull request is open. Absent
    /// when it has none, before the Mac has asked GitHub, and from older
    /// hosts. A value that this build does not know reads as absent.
    public var checks: RemoteTaskPullRequestChecks?

    public init(number: Int, url: URL, state: RemoteTaskPullRequestState? = nil, checks: RemoteTaskPullRequestChecks? = nil) {
        self.number = number
        self.url = url
        self.state = state
        self.checks = checks
    }

    private enum CodingKeys: String, CodingKey {
        case number, url, state, checks
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        number = try container.decode(Int.self, forKey: .number)
        url = try container.decode(URL.self, forKey: .url)
        state = try container.decodeIfPresent(RemoteTaskPullRequestState.self, forKey: .state)
        checks = (try? container.decodeIfPresent(String.self, forKey: .checks)).flatMap(RemoteTaskPullRequestChecks.init(rawValue:))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(number, forKey: .number)
        try container.encode(url, forKey: .url)
        try container.encodeIfPresent(state, forKey: .state)
        try container.encodeIfPresent(checks, forKey: .checks)
    }
}

/// How many of a parent task's child tasks have merged, as the Mac's
/// sidebar labels a parent's row: "2/3 merged". Archived children do not
/// count.
public struct RemoteTaskChildProgress: Codable, Equatable, Sendable {
    /// Children that are To ship or Done.
    public var merged: Int
    public var total: Int

    public init(merged: Int, total: Int) {
        self.merged = merged
        self.total = total
    }
}

public struct RemoteTaskSummary: Codable, Equatable, Sendable, Identifiable {
    /// Text fields hold at most this many characters.
    public static let maximumTextLength = 280

    /// The task's ID, or the workspace ID of a task space that Toastty only
    /// watches because it has no task record.
    public var id: UUID
    /// A watched task space has no record, and so no task actions.
    public var hasRecord: Bool
    public var title: String
    public var group: RemoteTaskGroup
    public var mark: RemoteTaskMark?
    /// Whether the Mac's task chip shows a spinner for the agent. Older
    /// hosts omit this field, which reads as false.
    public var showsAgentActivity: Bool
    /// One line on what the task is doing or waiting for, as the Mac's
    /// Status rows word it.
    public var statusLine: String
    /// Replaces the sessions' summary on the task space's row: the agent's
    /// question, or how setup is going.
    public var rowSummary: String?
    /// The stage's name and why, as the Mac's task detail shows them.
    public var stageTitle: String
    public var stageReason: String
    public var projectWorkspaceID: UUID?
    public var projectTitle: String?
    /// The task space while it is open.
    public var taskSpaceWorkspaceID: UUID?
    public var pullRequest: RemoteTaskPullRequest?
    /// The latest change the Mac knows of.
    public var activityAt: Date
    /// The Merge control under the task space's title, as the Mac's top bar
    /// shows it. Present while the task space is open; absent from older
    /// hosts.
    public var mergeControl: RemoteTaskMergeControl?
    /// The actions the Mac's task menu and detail offer now, in its order.
    /// Actions that stay on the Mac are left out. A client acts only on a
    /// host that advertises `task_actions`.
    public var actions: [RemoteTaskActionItem]
    /// When the user asked to release this task right after it merges,
    /// while the Mac's rows mark it: until the task is Done or archived.
    /// Absent without a request, and from older hosts.
    public var releaseAfterMergeRequestedAt: Date?
    /// The task that started this one, with its title, while the Mac still
    /// has it. The title travels with the ID because a Done or archived
    /// parent is not on the board. Absent from older hosts.
    public var parentTaskID: UUID?
    public var parentTaskTitle: String?
    /// Present on a parent task with child tasks that are not archived.
    /// Absent from older hosts.
    public var childProgress: RemoteTaskChildProgress?
    /// What the user must do on the Mac before the task can go on, when no
    /// task action can do it from a client: picking the task's workspace.
    /// A client shows it with the task's detail. Absent otherwise, and from
    /// older hosts.
    public var macStep: String?
    /// The task's critical level, next to `group`: present while the task
    /// has the production-down mark. Absent otherwise, and from older
    /// hosts. An older client ignores it and reads the group as before.
    public var critical: TaskCritical?
    /// Why the task needs the user, while it is in Needs you. Absent
    /// otherwise, and from older hosts.
    public var attention: RemoteTaskAttention?
    /// A release task's finished release. Absent on other tasks, before the
    /// release reported, and from older hosts.
    public var release: RemoteTaskRelease?
    /// The task's open question that a coordinator's question card can
    /// answer (`RemoteTaskQuestion`). Absent otherwise, and from older
    /// hosts.
    public var question: RemoteTaskQuestion?
    /// How the task's latest questions ended, newest last, for the cards
    /// that answered them (`RemoteTaskQuestionAnswer`). Empty from older
    /// hosts.
    public var questionAnswers: [RemoteTaskQuestionAnswer]
    /// The task's Scratchpads, the newest first, for the shortcuts on the
    /// coordinator's cards. Empty from older hosts.
    public var scratchpads: [RemoteTaskScratchpad]

    public init(
        id: UUID,
        hasRecord: Bool = true,
        title: String,
        group: RemoteTaskGroup,
        mark: RemoteTaskMark? = nil,
        showsAgentActivity: Bool = false,
        statusLine: String,
        rowSummary: String? = nil,
        stageTitle: String,
        stageReason: String,
        projectWorkspaceID: UUID? = nil,
        projectTitle: String? = nil,
        taskSpaceWorkspaceID: UUID? = nil,
        pullRequest: RemoteTaskPullRequest? = nil,
        activityAt: Date,
        mergeControl: RemoteTaskMergeControl? = nil,
        actions: [RemoteTaskActionItem] = [],
        releaseAfterMergeRequestedAt: Date? = nil,
        parentTaskID: UUID? = nil,
        parentTaskTitle: String? = nil,
        childProgress: RemoteTaskChildProgress? = nil,
        macStep: String? = nil,
        critical: TaskCritical? = nil,
        attention: RemoteTaskAttention? = nil,
        release: RemoteTaskRelease? = nil,
        question: RemoteTaskQuestion? = nil,
        questionAnswers: [RemoteTaskQuestionAnswer] = [],
        scratchpads: [RemoteTaskScratchpad] = []
    ) {
        self.id = id
        self.hasRecord = hasRecord
        self.title = Self.bounded(title)
        self.group = group
        self.mark = mark
        self.showsAgentActivity = showsAgentActivity
        self.statusLine = Self.bounded(statusLine)
        self.rowSummary = rowSummary.map(Self.bounded)
        self.stageTitle = Self.bounded(stageTitle)
        self.stageReason = Self.bounded(stageReason)
        self.projectWorkspaceID = projectWorkspaceID
        self.projectTitle = projectTitle.map(Self.bounded)
        self.taskSpaceWorkspaceID = taskSpaceWorkspaceID
        self.pullRequest = pullRequest
        self.activityAt = activityAt
        self.mergeControl = mergeControl
        self.actions = actions
        self.releaseAfterMergeRequestedAt = releaseAfterMergeRequestedAt
        self.parentTaskID = parentTaskID
        self.parentTaskTitle = parentTaskTitle.map(Self.bounded)
        self.childProgress = childProgress
        self.macStep = macStep.map(Self.bounded)
        self.critical = critical.map {
            TaskCritical(reason: $0.reason, service: Self.bounded($0.service), since: $0.since)
        }
        self.attention = attention
        self.release = release
        self.question = question
        self.questionAnswers = Array(questionAnswers.suffix(RemoteTaskQuestionAnswer.maximumCount))
        self.scratchpads = Array(scratchpads.prefix(RemoteTaskScratchpad.maximumCount))
    }

    private enum CodingKeys: String, CodingKey {
        case id, hasRecord, title, group, mark, showsAgentActivity, statusLine, rowSummary, stageTitle, stageReason
        case projectWorkspaceID, projectTitle, taskSpaceWorkspaceID, pullRequest, activityAt, mergeControl, actions
        case releaseAfterMergeRequestedAt, parentTaskID, parentTaskTitle, childProgress, macStep, critical
        case attention
        case release
        case question, questionAnswers
        case scratchpads
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        hasRecord = try container.decode(Bool.self, forKey: .hasRecord)
        title = try container.decode(String.self, forKey: .title)
        group = try container.decode(RemoteTaskGroup.self, forKey: .group)
        mark = try container.decodeIfPresent(RemoteTaskMark.self, forKey: .mark)
        showsAgentActivity = try container.decodeIfPresent(Bool.self, forKey: .showsAgentActivity) ?? false
        statusLine = try container.decode(String.self, forKey: .statusLine)
        rowSummary = try container.decodeIfPresent(String.self, forKey: .rowSummary)
        stageTitle = try container.decode(String.self, forKey: .stageTitle)
        stageReason = try container.decode(String.self, forKey: .stageReason)
        projectWorkspaceID = try container.decodeIfPresent(UUID.self, forKey: .projectWorkspaceID)
        projectTitle = try container.decodeIfPresent(String.self, forKey: .projectTitle)
        taskSpaceWorkspaceID = try container.decodeIfPresent(UUID.self, forKey: .taskSpaceWorkspaceID)
        pullRequest = try container.decodeIfPresent(RemoteTaskPullRequest.self, forKey: .pullRequest)
        activityAt = try container.decode(Date.self, forKey: .activityAt)
        mergeControl = try container.decodeIfPresent(RemoteTaskMergeControl.self, forKey: .mergeControl)
        actions = try container.decodeIfPresent([RemoteTaskActionItem].self, forKey: .actions) ?? []
        releaseAfterMergeRequestedAt = try container.decodeIfPresent(Date.self, forKey: .releaseAfterMergeRequestedAt)
        parentTaskID = try container.decodeIfPresent(UUID.self, forKey: .parentTaskID)
        parentTaskTitle = try container.decodeIfPresent(String.self, forKey: .parentTaskTitle)
        childProgress = try container.decodeIfPresent(RemoteTaskChildProgress.self, forKey: .childProgress)
        macStep = try container.decodeIfPresent(String.self, forKey: .macStep)
        critical = try container.decodeIfPresent(TaskCritical.self, forKey: .critical)
        // A reason, a release, a question or an answer that this build
        // cannot read reads as none: its cards then draw closed or plain.
        attention = (try? container.decodeIfPresent(String.self, forKey: .attention)).flatMap(RemoteTaskAttention.init(rawValue:))
        release = try? container.decodeIfPresent(RemoteTaskRelease.self, forKey: .release)
        question = (try? container.decodeIfPresent(RemoteTaskQuestion.self, forKey: .question)) ?? nil
        questionAnswers = (try? container.decodeIfPresent([RemoteTaskQuestionAnswer].self, forKey: .questionAnswers)) ?? []
        scratchpads = (try? container.decodeIfPresent([RemoteTaskScratchpad].self, forKey: .scratchpads)) ?? []
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(hasRecord, forKey: .hasRecord)
        try container.encode(title, forKey: .title)
        try container.encode(group, forKey: .group)
        try container.encodeIfPresent(mark, forKey: .mark)
        if showsAgentActivity { try container.encode(true, forKey: .showsAgentActivity) }
        try container.encode(statusLine, forKey: .statusLine)
        try container.encodeIfPresent(rowSummary, forKey: .rowSummary)
        try container.encode(stageTitle, forKey: .stageTitle)
        try container.encode(stageReason, forKey: .stageReason)
        try container.encodeIfPresent(projectWorkspaceID, forKey: .projectWorkspaceID)
        try container.encodeIfPresent(projectTitle, forKey: .projectTitle)
        try container.encodeIfPresent(taskSpaceWorkspaceID, forKey: .taskSpaceWorkspaceID)
        try container.encodeIfPresent(pullRequest, forKey: .pullRequest)
        try container.encode(activityAt, forKey: .activityAt)
        try container.encodeIfPresent(mergeControl, forKey: .mergeControl)
        if actions.isEmpty == false { try container.encode(actions, forKey: .actions) }
        try container.encodeIfPresent(releaseAfterMergeRequestedAt, forKey: .releaseAfterMergeRequestedAt)
        try container.encodeIfPresent(parentTaskID, forKey: .parentTaskID)
        try container.encodeIfPresent(parentTaskTitle, forKey: .parentTaskTitle)
        try container.encodeIfPresent(childProgress, forKey: .childProgress)
        try container.encodeIfPresent(macStep, forKey: .macStep)
        try container.encodeIfPresent(critical, forKey: .critical)
        try container.encodeIfPresent(attention, forKey: .attention)
        try container.encodeIfPresent(release, forKey: .release)
        try container.encodeIfPresent(question, forKey: .question)
        if questionAnswers.isEmpty == false { try container.encode(questionAnswers, forKey: .questionAnswers) }
        if scratchpads.isEmpty == false { try container.encode(scratchpads, forKey: .scratchpads) }
    }

    /// What the task does now, in the words a critical row and bar use;
    /// see `TaskCritical.stateText(group:asksUser:)`.
    public var criticalStateText: String {
        TaskCritical.stateText(group: group, asksUser: mark == .question)
    }

    /// Whether the Mac offers `action` for this task now: in its action
    /// list or in its Merge control.
    public func offers(_ action: RemoteTaskAction) -> Bool {
        actions.contains { $0.action == action } || mergeControl?.offeredActions.contains(action) == true
    }

    /// Cuts text past the limit and ends it with "…".
    public static func bounded(_ text: String) -> String {
        guard text.count > maximumTextLength else { return text }
        return String(text.prefix(maximumTextLength - 1)) + "…"
    }
}
