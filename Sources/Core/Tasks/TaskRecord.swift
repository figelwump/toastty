import Foundation

/// One task: what the user or an agent asked for, the choices made for it,
/// and the task space it runs in. A record exists before its task space
/// (while setup runs or after it fails) and keeps existing after the task
/// space closes, so it is stored apart from the workspace layout.
public struct TaskRecord: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    /// The caller's key for this request. A second `task.create` with the
    /// same key returns this record instead of making another one.
    public var clientRequestID: String?
    public var createdAt: Date
    /// The task exactly as written. The agent always receives it unchanged.
    public var text: String
    public var attachments: [TaskAttachment]
    /// When Toastty first saw the task finished with its task space closed;
    /// its attached files go a week later. See `TaskAttachmentRetention`.
    public var attachmentsFinishedSeenAt: Date?
    /// When Toastty removed its copies of the attached files, a week after
    /// the task finished. `attachments` keeps their names.
    public var attachmentsRemovedAt: Date?
    /// What Toastty removed of the task's temporary folders once it
    /// finished with its task space closed; see `TaskTemporaryFiles`.
    /// Optional so records saved before it existed still load.
    public var temporaryFiles: TaskTemporaryFilesCleanup?
    public var title: String
    /// Lowercase words joined by hyphens: the task space's name, and later
    /// its branch name.
    public var slug: String
    /// Set when the user or caller chose the title, so nothing renames it.
    public var titleSetByUser: Bool
    public var source: TaskSource
    /// The issue or report the task came from, such as a GitHub issue that
    /// an outside coordinator turned into a task. Set only at create.
    public var externalRef: TaskExternalRef?
    /// The fields the caller set. Nothing Toastty decides overrides them.
    public var pinned: TaskFields
    /// The launch fields, filled from the request and defaults.
    public var resolved: TaskFields?
    /// The top-level workspace the task belongs to; its task space nests
    /// under it.
    public var workspaceID: UUID?
    /// The project's root directory, from that workspace. It is the key for
    /// `[workspace."…"]` sections in tasks.toml and never changes after it
    /// is set, so later moves of the work keep the same config.
    public var projectRoot: String?
    public var setup: TaskSetupState
    /// The task whose agent created this one, when an agent split its work.
    /// Shown as "started from"; it does not nest task spaces.
    public var parentTaskID: UUID?
    /// Set when the work moves, or starts, in its own git worktree.
    public var startWork: TaskStartWork?
    /// Set when the task's agent starts as a fork of the conversation of the
    /// session that created the task (`task create --fork`). That session
    /// keeps running.
    public var forkSource: TaskStartWork.Source?
    /// The steps setup and start-work finished, saved as each one happens.
    public var operation: TaskOperation
    /// This task's requests to be told when other tasks reach a condition.
    /// Optional so records saved before watches existed still load.
    public var watches: [TaskWatch]?
    /// Messages that `task send --queue` left for the task's agent, which
    /// wait for its next open prompt, and the ones that left the queue in
    /// the last day. Optional so records saved before it existed still load.
    public var queuedMessages: [TaskQueuedMessage]?
    /// The workspace scope of the session that created the task, saved
    /// when it was created; `nil` when that session was unscoped. The
    /// task's agent gets this scope, plus its task space, even when setup
    /// runs after the creator ended.
    public var creatorScope: Set<UUID>?
    /// The task's pull request, copied from the task space's `github-pr`
    /// annotation so it outlives the task space.
    public var pullRequestURL: String?
    /// The task's Scratchpads, such as its verification report, in the order
    /// in which the task got them. Copied from the task space, so they
    /// outlive it. Optional so records saved before it existed still load.
    public var scratchpads: [TaskScratchpad]?
    /// Set by an agent whose work has no pull request, when it is ready for
    /// the user to look at.
    public var readyForReviewAt: Date?
    /// Set by an agent that ends its turn with a question for the user. It
    /// clears when an agent in the task space starts new work, which is
    /// usually the user's reply.
    public var replyRequest: TaskReplyRequest?
    public var fleetAnswerGrant: TaskFleetAnswerGrant?
    public var lastApprovalAnswer: TaskApprovalAnswer?
    /// How the latest questions without `--approval` ended, newest last:
    /// the user's answers from a coordinator's question card, or the user's
    /// own typing in the task. A card shows its question closed from it.
    /// Optional so records saved before it existed still load.
    public var questionAnswers: [TaskQuestionAnswer]?
    /// Set by an agent whose task waits on something outside Toastty, such
    /// as an email reply or a date (`task.waiting`). The task rests in Idle
    /// with the reason, and a task with child tasks does not finish through
    /// them while it is set. Unlike a reply request, it stays across turns.
    /// It clears when the agent clears or replaces it, when the task is
    /// marked ready for review, Done or archived, and when the turn that its
    /// wake started begins. Optional so records saved before it existed
    /// still load.
    public var waiting: TaskWaiting?
    /// Set while a production service that the task changed or uses is
    /// down (`task.production-down`): the task is critical
    /// (`TaskCritical`). Optional so records saved before it existed still
    /// load.
    public var productionDown: TaskProductionDown?
    /// When the pull request was seen merged, and the commit it made. The
    /// commit is what a release tag must contain for the task to ship.
    public var mergedAt: Date?
    public var mergeCommit: String?
    /// The actual PR destination and the repository release branch, saved at merge.
    /// Older records are refreshed from GitHub before this is known.
    public var mergeTarget: TaskMergeTarget?
    /// When a release tag first contained `mergeCommit`, and that tag.
    public var shippedAt: Date?
    public var releaseTag: String?
    /// Closed without finishing.
    public var archivedAt: Date?
    /// Finished by hand, for work that does not merge or ship.
    public var doneAt: Date?
    /// When the user accepted the pull request for merging: a Merge click,
    /// or the first `task.merge`. The merge itself may still be checked
    /// by the agent, or wait for GitHub's checks.
    public var mergeRequestedAt: Date?
    /// When the user cancelled a merge. A `task.merge` from the same agent
    /// turn is refused after it.
    public var mergeCancelledAt: Date?
    /// Why Toastty's last merge of the pull request stopped without
    /// merging, such as a refused `--expect-head`. A new merge clears it.
    public var mergeFailure: TaskMergeFailure?
    /// Set from a Merge that goes through the task's agent until the agent
    /// has the merge prompt: what the prompt waits for. Change it only
    /// with `apply(_:)`. Optional so records saved before it existed still
    /// load.
    public var mergePromptWait: TaskPromptWait?
    /// The steps that closed the task space and removed its worktree after
    /// a merge, an archive, or a release, and why they stopped if they did.
    public var cleanup: TaskCleanup?
    /// The lowercased URL of a pull request whose cleanup was canceled
    /// before there was a cleanup record. Later answers still record the merge.
    public var droppedMergeCleanupPullRequestURL: String?
    /// Set on a release task: the tasks it releases.
    public var release: TaskRelease?
    /// The user's request to release this task's work right after it
    /// merges, whatever the project's release rule says
    /// (`task.set-release`). Toastty only saves and shows it; whoever
    /// starts releases reads it. Optional so records saved before it existed
    /// still load.
    public var releaseAfterMerge: TaskReleaseAfterMerge?
    /// The times Toastty observed for the task: when its stage changed, a
    /// turn a quit may have cut off, pending checks, and the user's last
    /// input. Optional so records saved before it existed still load.
    public var stateTimes: TaskStateTimes?
    /// How many times setup or the move into a worktree stopped. A retry
    /// that fails again leaves the task in the stage it had; only this
    /// number says that it is a new stop. Every place that records such a
    /// stop counts it, with `stopSetup`, `stopMove` or `countStop`.
    /// Optional so records saved before it existed still load.
    public var stopCount: Int?
    /// The same for the task's cleanup, counted with `countCleanupStop`.
    public var cleanupStopCount: Int?
    /// The task space, once setup made it.
    public var taskSpaceWorkspaceID: UUID? {
        operation.taskSpace?.workspaceID
    }
    /// The task's worktree, once `git worktree add` made it.
    public var worktree: TaskOperation.Worktree? {
        operation.worktree.flatMap { $0.added ? $0 : nil }
    }
    /// The agent session that works on the task now: the one that continues
    /// in the worktree after a move, else the one setup started.
    public var currentSessionID: String? {
        operation.worktreeSession?.sessionID ?? operation.agentLaunch?.sessionID
    }

    public mutating func countStop() {
        stopCount = (stopCount ?? 0) + 1
    }

    public mutating func countCleanupStop() {
        cleanupStopCount = (cleanupStopCount ?? 0) + 1
    }

    /// Setup stopped, and with it a start in a worktree.
    public mutating func stopSetup(reason: String) {
        setup = .setupFailed(reason: reason)
        startWork?.state = .failed(reason: reason)
        countStop()
    }

    /// The move of a started task into a worktree stopped.
    public mutating func stopMove(reason: String, at date: Date) {
        startWork?.state = .failed(reason: reason)
        startWork?.stoppedAt = date
        countStop()
    }

    /// The task's agent started a turn after its move failed: it goes on
    /// where it is, so the failure no longer waits for the user. Only a
    /// failed move is set aside.
    public mutating func setAsideFailedMove() {
        guard case .failed(let reason)? = startWork?.state else { return }
        startWork?.state = .setAside(reason: reason)
    }

    public init(
        id: UUID = UUID(),
        clientRequestID: String? = nil,
        createdAt: Date,
        text: String,
        attachments: [TaskAttachment] = [],
        title: String,
        slug: String,
        titleSetByUser: Bool = false,
        source: TaskSource,
        pinned: TaskFields = TaskFields(),
        resolved: TaskFields? = nil,
        workspaceID: UUID? = nil,
        projectRoot: String? = nil,
        setup: TaskSetupState = .settingUp,
        parentTaskID: UUID? = nil,
        startWork: TaskStartWork? = nil,
        operation: TaskOperation = TaskOperation()
    ) {
        self.id = id
        self.clientRequestID = clientRequestID
        self.createdAt = createdAt
        self.text = text
        self.attachments = attachments
        self.title = title
        self.slug = slug
        self.titleSetByUser = titleSetByUser
        self.source = source
        self.pinned = pinned
        self.resolved = resolved
        self.workspaceID = workspaceID
        self.projectRoot = projectRoot
        self.setup = setup
        self.parentTaskID = parentTaskID
        self.startWork = startWork
        self.operation = operation
    }
}

/// A merge that Toastty started and that stopped without merging.
public struct TaskMergeFailure: Codable, Equatable, Sendable {
    /// What stopped the merge. It tells a caller whether the same merge
    /// can work when it is asked for again.
    public enum Cause: String, Codable, Sendable {
        /// A check refused the merge, such as new commits, conflicts or
        /// failing checks. Something must change before a merge can work.
        case refused
        /// GitHub or a command failed, and nothing refused the merge. If
        /// the failure came after a commit was accepted, Toastty ran the
        /// merge again a few times before it stopped.
        case error
        /// The user's acceptance ended while the merge waited: a cleared
        /// done mark, a closed workspace, or another pull request in the
        /// workspace.
        case acceptanceEnded
        /// The merge prompt never reached the task's agent, so no agent
        /// checked the pull request. A new Merge can work once the reason
        /// is gone.
        case notDelivered
    }

    public var at: Date
    public var reason: String
    /// `nil` in a record saved before causes were recorded.
    public var cause: Cause?
    /// The commit that was to merge, when Toastty knew it.
    public var head: String?
    /// The target branch that was accepted with that commit, when the
    /// merge got far enough to read it.
    public var base: String?

    public init(at: Date, reason: String, cause: Cause? = nil, head: String? = nil, base: String? = nil) {
        self.at = at
        self.reason = reason
        self.cause = cause
        self.head = head
        self.base = base
    }
}

/// What keeps a message of Toastty's from the task agent's prompt now:
/// the merge prompt of a Merge, or a queued message. Toastty types one
/// only at an open prompt that holds no text and no other message.
public enum TaskPromptHold: String, Codable, Equatable, Sendable {
    /// The agent starts or resumes, or has not reported its state yet.
    case agentStarting
    /// The agent works on a turn.
    case agentWorking
    /// The agent shows a permission prompt, a question or a dialog.
    case agentAsks
    /// A person typed into the agent's terminal after its latest turn
    /// started, so that text can still be at the prompt. Only a new turn,
    /// or the user's word that the prompt is empty, ends this.
    case possibleDraft
    /// Another message of Toastty's goes to this prompt first, or a
    /// message that Toastty typed may still be there without its Return.
    case otherMessage
    /// An error ended the agent's turn. A `--queue` message waits for a
    /// turn that ends without one.
    case agentStopped
    /// No agent runs in the task.
    case agentNotRunning
    /// The task's question waits for the user's answer. A `--queue`
    /// message waits for it.
    case taskQuestion
    /// A quit cut off the agent's turn. A `--queue` message waits until
    /// the agent starts another turn.
    case turnCutOff
}

/// A message of Toastty's that waits for the task agent's prompt: the
/// merge prompt of a Merge (`TaskRecord.mergePromptWait`), or a queued
/// message (`TaskQueuedMessage.promptWait`).
public struct TaskPromptWait: Codable, Equatable, Sendable {
    /// When it began to wait: when the user asked for the merge, or when
    /// the message was queued.
    public var since: Date
    /// What the prompt waits for. `nil` while Toastty types it.
    public var hold: TaskPromptHold?
    /// With `possibleDraft`: when the person typed there. For a merge
    /// prompt, the last key, which a Send Anyway must match; for a queued
    /// message, the first key of that hold, so typing saves nothing more.
    public var typedAt: Date?

    public init(since: Date, hold: TaskPromptHold?, typedAt: Date? = nil) {
        self.since = since
        self.hold = hold
        self.typedAt = typedAt
    }
}

/// What can happen to the merge prompt of a Merge that goes through the
/// task's agent. `TaskRecord.apply(_:)` is the one place that changes it.
///
/// - `requested`: no prompt waits → waiting (`mergePromptWait` set).
/// - `held`: waiting → waiting, with a new reason.
/// - `delivered`: waiting → the agent checks the merge
///   (`mergeRequestedAt` set, `mergePromptWait` gone).
/// - `notDelivered`: waiting → stopped, with the reason in
///   `mergeFailure`.
/// - `cancelled`: waiting → cancelled by the user.
/// - `dropped`: waiting → gone without a failure: the task was archived
///   or released, or its pull request changed.
public enum TaskMergePromptEvent: Equatable, Sendable {
    case requested(at: Date, hold: TaskPromptHold?, typedAt: Date?)
    case held(TaskPromptHold?, typedAt: Date?)
    case delivered(at: Date)
    case notDelivered(at: Date, reason: String)
    case cancelled(at: Date)
    case dropped
}

extension TaskRecord {
    /// Moves the merge prompt's wait as `event` says, with the fields
    /// that go with it. Returns `false`, changing nothing, for an event
    /// that the current state does not allow, such as a delivery when no
    /// prompt waits.
    @discardableResult
    public mutating func apply(_ event: TaskMergePromptEvent) -> Bool {
        switch (mergePromptWait, event) {
        case (nil, .requested(let at, let hold, let typedAt)):
            mergePromptWait = TaskPromptWait(since: at, hold: hold, typedAt: typedAt)
            mergeRequestedAt = at
            mergeCancelledAt = nil
            mergeFailure = nil
        case (var wait?, .held(let hold, let typedAt)):
            wait.hold = hold
            wait.typedAt = typedAt
            mergePromptWait = wait
        case (_?, .delivered(let at)):
            // The request starts when the agent can read it, so its earlier
            // statuses do not count as its answer.
            mergePromptWait = nil
            mergeRequestedAt = at
        case (_?, .notDelivered(let at, let reason)):
            mergePromptWait = nil
            mergeRequestedAt = nil
            mergeFailure = TaskMergeFailure(at: at, reason: reason, cause: .notDelivered)
        case (_?, .cancelled(let at)):
            mergePromptWait = nil
            mergeRequestedAt = nil
            mergeCancelledAt = at
        case (_?, .dropped):
            mergePromptWait = nil
            mergeRequestedAt = nil
        default:
            return false
        }
        return true
    }
}

/// What closing a task's task space and worktree got done. Each step is
/// saved as it finishes, so a retry skips what is done and a stop stays
/// visible after the task space closes.
public struct TaskCleanup: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        /// After the pull request merged.
        case merge
        /// Closing the task without merging.
        case archive
        /// After a release shipped.
        case release
    }

    public var kind: Kind
    /// What was done, in order, as the user reads it.
    public var stepsDone: [String]
    /// Why the cleanup stopped; `nil` while it runs and once it finished.
    public var problem: String?
    public var finishedAt: Date?
    /// What the user chose for an archive, so a retry does the same.
    public var archiveOptions: TaskArchiveOptions?
    /// A merge's cleanup that Toastty runs itself, with an archive's
    /// checks, because the pull request script could not match the
    /// worktree's branch to the pull request. A retry continues it.
    public var removesWorktreeDirectly: Bool?

    public init(
        kind: Kind,
        stepsDone: [String] = [],
        problem: String? = nil,
        finishedAt: Date? = nil,
        archiveOptions: TaskArchiveOptions? = nil
    ) {
        self.kind = kind
        self.stepsDone = stepsDone
        self.problem = problem
        self.finishedAt = finishedAt
        self.archiveOptions = archiveOptions
    }
}

/// Where a task came from outside Toastty: an issue tracker's ID for it,
/// such as `github:owner/repo#123` or `linear:acme:ENG-42`, and its page.
public struct TaskExternalRef: Codable, Equatable, Sendable {
    public static let maximumIDLength = 128

    public var id: String
    public var url: String?

    public init(id: String, url: String? = nil) {
        self.id = id
        self.url = url
    }
}

/// An agent's mark that its turn ended with a question for the user
/// (`task.needs-reply`).
public struct TaskReplyRequest: Codable, Equatable, Sendable {
    public struct Origin: Codable, Equatable, Sendable {
        public let sessionID: String
        public let conversationID: String?
        public let provider: String

        public init(sessionID: String, conversationID: String?, provider: String) {
            self.sessionID = sessionID
            self.conversationID = conversationID
            self.provider = provider
        }

        /// The same conversation: when both conversation IDs are known,
        /// they decide, since `/clear` keeps the managed session and starts
        /// another conversation in it, and a resume keeps the conversation
        /// under a new session. Otherwise the session decides.
        public func matches(sessionID: String, conversationID: String?, provider: String) -> Bool {
            guard self.provider == provider else { return false }
            if let mine = self.conversationID, let theirs = conversationID {
                return mine == theirs
            }
            return self.sessionID == sessionID
        }
    }

    /// Names this question, so a coordinator's question card answers it
    /// and no later one. `nil` for a question saved before Toastty gave
    /// questions an ID: no card answers it.
    public var id: UUID?
    public var askedAt: Date
    /// The question in a few words, which the task's row shows.
    public var question: String?
    /// Only explicit approval questions take a checked Approve or Decline.
    public var approvalID: UUID?
    public var fleetChecks: TaskFleetChecks?
    /// The conversation that asked. An approval needs it; a question
    /// without `--approval` has it when its agent ran, and a card's answer
    /// goes only to that conversation.
    public var approvalOrigin: Origin?

    public init(
        id: UUID? = nil, askedAt: Date, question: String? = nil, approvalID: UUID? = nil,
        fleetChecks: TaskFleetChecks? = nil, approvalOrigin: Origin? = nil
    ) {
        self.id = id
        self.askedAt = askedAt
        self.question = question
        self.approvalID = approvalID
        self.fleetChecks = fleetChecks
        self.approvalOrigin = approvalOrigin
    }
}

/// An agent's mark that its task waits on something outside Toastty
/// (`task.waiting`).
public struct TaskWaiting: Codable, Equatable, Sendable {
    /// What the task waits for, in the agent's words. The task's row shows
    /// it.
    public var on: String
    public var since: Date
    /// When Toastty sends the agent one line to go on with the work, such
    /// as the date of dated work. `nil` for a wait with no date.
    public var wakeAt: Date?
    /// When Toastty began to give the agent that line. The mark then
    /// clears when the agent's next turn starts: the turn the line started.
    public var wokenAt: Date?

    public init(on: String, since: Date, wakeAt: Date? = nil, wokenAt: Date? = nil) {
        self.on = on
        self.since = since
        self.wakeAt = wakeAt
        self.wokenAt = wokenAt
    }

    /// Whether the wake is still to come: it has a time, and Toastty has
    /// not sent its line.
    public var hasPendingWake: Bool {
        wakeAt != nil && wokenAt == nil
    }

    /// Whether the wake's time has come and Toastty has not sent its line.
    public func wakeIsDue(at date: Date) -> Bool {
        guard let wakeAt, wokenAt == nil else { return false }
        return wakeAt <= date
    }
}

/// What an archive may do beyond closing the task space and removing a
/// clean worktree. Each is off unless the user chose it.
public struct TaskArchiveOptions: Codable, Equatable, Sendable {
    /// Close the pull request on GitHub. Its branch stays there either way.
    public var closePullRequest: Bool
    /// Delete the local branch even when some of its commits are on no
    /// remote branch, or remove a detached worktree whose commit is on no
    /// remote branch or tag.
    public var deleteUnpushedCommits: Bool
    /// Remove the worktree even with uncommitted changes.
    public var discardChanges: Bool

    public init(closePullRequest: Bool = false, deleteUnpushedCommits: Bool = false, discardChanges: Bool = false) {
        self.closePullRequest = closePullRequest
        self.deleteUnpushedCommits = deleteUnpushedCommits
        self.discardChanges = discardChanges
    }
}

/// A request to release one task's work right after it merges.
public struct TaskReleaseAfterMerge: Codable, Equatable, Sendable {
    /// When the request was first made. Asking again keeps it.
    public var requestedAt: Date

    public init(requestedAt: Date) {
        self.requestedAt = requestedAt
    }
}

/// The work offered to a release agent and the delivery it confirmed.
public struct TaskRelease: Codable, Equatable, Sendable {
    public struct Tag: Codable, Equatable, Sendable {
        public var tag: String
        public var taskIDs: [UUID]

        public init(tag: String, taskIDs: [UUID]) {
            self.tag = tag
            self.taskIDs = taskIDs
        }
    }

    public struct Completion: Codable, Equatable, Sendable {
        public var reportedAt: Date
        public var tags: [Tag]

        public init(reportedAt: Date, tags: [Tag]) {
            self.reportedAt = reportedAt
            self.tags = tags
        }
    }

    /// The project's To ship tasks when the release started.
    public var childTaskIDs: [UUID]
    /// The PR explicitly linked from a managed session in this release's task space.
    /// Older saved annotations have no such confirmation.
    public var preparationPullRequestURL: String?
    public var completion: Completion?

    public init(childTaskIDs: [UUID]) {
        self.childTaskIDs = childTaskIDs
    }
}

/// A request to give a task its own git worktree, and how far it got.
///
/// Two callers make one. `task.start-work` moves a running task: Toastty
/// makes the worktree, forks the agent's conversation into a new terminal
/// there, and closes the old one. `task.create --start-work` makes the
/// worktree during setup, and the task's agent starts there fresh.
public struct TaskStartWork: Codable, Equatable, Sendable {
    /// The session whose conversation moves into the worktree, or that a
    /// new task's agent forks. `nil` when the task's agent starts fresh in
    /// the worktree.
    public struct Source: Codable, Equatable, Sendable {
        /// Updated when Toastty restores the session under a new ID after
        /// a relaunch.
        public var sessionID: String
        public var panelID: UUID
        /// An agent profile ID.
        public var agent: String
        /// The provider conversation, when known: how a session restored in
        /// the same pane is recognized as this one.
        public var conversationID: String?

        public init(sessionID: String, panelID: UUID, agent: String, conversationID: String? = nil) {
            self.sessionID = sessionID
            self.panelID = panelID
            self.agent = agent
            self.conversationID = conversationID
        }
    }

    /// The first part of the branch name; the slug follows it.
    public var branchPrefix: String
    /// What the caller asked to start from: a branch name on the remote,
    /// or a local commit. `nil` means the remote's default branch.
    public var base: String?
    public var source: Source?
    public var requestedAt: Date
    public var state: TaskStartWorkState
    /// When the move last stopped (`TaskRecord.stopMove`): a turn that the
    /// agent starts after it sets the failure aside. `nil` for a move that
    /// failed before Toastty saved the time.
    public var stoppedAt: Date?
    /// A worktree on no branch, at the pinned commit: what a release task
    /// builds from.
    public var detached: Bool?

    public init(
        branchPrefix: String,
        base: String? = nil,
        source: Source? = nil,
        requestedAt: Date,
        state: TaskStartWorkState = .running,
        detached: Bool? = nil
    ) {
        self.branchPrefix = branchPrefix
        self.base = base
        self.source = source
        self.requestedAt = requestedAt
        self.state = state
        self.detached = detached
    }

    public static let defaultBranchPrefix = "task"
    public static let maximumBranchPrefixLength = 40

    /// Whether `prefix` can start a branch name: lowercase ASCII words,
    /// digits, hyphens and slashes, with no empty part.
    public static func isValidBranchPrefix(_ prefix: String) -> Bool {
        guard prefix.isEmpty == false, prefix.count <= maximumBranchPrefixLength else { return false }
        return prefix.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { part in
            TaskRecord.sanitizedSlug(String(part)) == String(part)
        }
    }
}

public enum TaskStartWorkState: Codable, Equatable, Sendable {
    case running
    case failed(reason: String)
    /// The move failed, and then the task's agent started a turn where it
    /// was: it goes on in its old session. The task's stage follows the
    /// agent again, and a retry can still move it.
    case setAside(reason: String)
    /// The agent works in the worktree.
    case finished

    private enum Kind: String, Codable {
        case running
        case failed
        case finished
    }

    /// `setAside` is saved as a failed move with `setAside: true`, so an
    /// older Toastty, which knows no such kind and would drop the whole
    /// task, reads it as the failed move it was.
    private enum CodingKeys: String, CodingKey {
        case kind
        case reason
        case setAside
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Kind.self, forKey: .kind) {
        case .running:
            self = .running
        case .failed:
            let reason = try container.decode(String.self, forKey: .reason)
            let setAside = try container.decodeIfPresent(Bool.self, forKey: .setAside) ?? false
            self = setAside ? .setAside(reason: reason) : .failed(reason: reason)
        case .finished:
            self = .finished
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .running:
            try container.encode(Kind.running, forKey: .kind)
        case .failed(let reason):
            try container.encode(Kind.failed, forKey: .kind)
            try container.encode(reason, forKey: .reason)
        case .setAside(let reason):
            try container.encode(Kind.failed, forKey: .kind)
            try container.encode(reason, forKey: .reason)
            try container.encode(true, forKey: .setAside)
        case .finished:
            try container.encode(Kind.finished, forKey: .kind)
        }
    }
}

/// The choices that place and start a task. Each one is optional: the
/// caller may set some, and setup fills the rest.
public struct TaskFields: Codable, Equatable, Sendable {
    public var workspaceID: UUID?
    /// An agent profile ID from agents.toml.
    public var agent: String?
    public var model: String?
    public var effort: String?
    /// The first prompt, sent before the task text.
    public var prompt: String?
    /// A title and slug the caller chose.
    public var title: String?
    public var slug: String?
    /// The skill the first message names before everything else:
    /// `start_skill`, or `release_skill` for a release.
    public var skill: String?
    /// `start_prompt` from tasks.toml, sent after the skill line. A release
    /// has none: its `release_prompt` is its first prompt.
    public var startPrompt: String?

    public init(
        workspaceID: UUID? = nil,
        agent: String? = nil,
        model: String? = nil,
        effort: String? = nil,
        prompt: String? = nil,
        title: String? = nil,
        slug: String? = nil,
        skill: String? = nil,
        startPrompt: String? = nil
    ) {
        self.workspaceID = workspaceID
        self.agent = agent
        self.model = model
        self.effort = effort
        self.prompt = prompt
        self.title = title
        self.slug = slug
        self.skill = skill
        self.startPrompt = startPrompt
    }
}

/// A file attached to a task. Toastty keeps its own copy, so the original
/// can move or disappear.
public struct TaskAttachment: Codable, Equatable, Sendable {
    /// The copy, as an absolute path.
    public var path: String
    /// The original file name.
    public var displayName: String

    public init(path: String, displayName: String) {
        self.path = path
        self.displayName = displayName
    }
}

/// Where a task came from.
public enum TaskSource: Codable, Equatable, Sendable {
    /// `toastty task create` from a shell that is not a managed agent.
    case cli
    /// A managed agent session, through the CLI.
    case agent(sessionID: String)
    /// The quick entry panel in the Mac app.
    case quickEntry
    /// Rebuilt from a task space whose record was missing.
    case recovered
    /// Made for a task space that existed before it had a record, when the
    /// user or an agent chose to track it.
    case adopted
    /// A paired device, such as Toastty Mobile, through Remote Access.
    /// Builds before this case read it as `.cli`.
    case remoteDevice(deviceID: UUID)

    private enum Kind: String, Codable {
        case cli
        case agent
        case quickEntry
        case recovered
        case adopted
        case remoteDevice
    }

    private enum CodingKeys: String, CodingKey {
        case kind
        case sessionID
        case deviceID
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // An unknown kind from a newer version reads as `.cli` rather than
        // dropping the whole record.
        switch (try? container.decode(Kind.self, forKey: .kind)) ?? .cli {
        case .cli:
            self = .cli
        case .agent:
            self = .agent(sessionID: try container.decode(String.self, forKey: .sessionID))
        case .quickEntry:
            self = .quickEntry
        case .recovered:
            self = .recovered
        case .adopted:
            self = .adopted
        case .remoteDevice:
            self = .remoteDevice(deviceID: try container.decode(UUID.self, forKey: .deviceID))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .cli:
            try container.encode(Kind.cli, forKey: .kind)
        case .agent(let sessionID):
            try container.encode(Kind.agent, forKey: .kind)
            try container.encode(sessionID, forKey: .sessionID)
        case .quickEntry:
            try container.encode(Kind.quickEntry, forKey: .kind)
        case .recovered:
            try container.encode(Kind.recovered, forKey: .kind)
        case .adopted:
            try container.encode(Kind.adopted, forKey: .kind)
        case .remoteDevice(let deviceID):
            try container.encode(Kind.remoteDevice, forKey: .kind)
            try container.encode(deviceID, forKey: .deviceID)
        }
    }
}

/// How far setup got. A task is Starting until it has started.
public enum TaskSetupState: Codable, Equatable, Sendable {
    /// Legacy records saved before the workspace and launch fields were resolved.
    case routing
    /// No open workspace was chosen; the user picks one.
    case needsWorkspace(reason: String)
    case settingUp
    case setupFailed(reason: String)
    case started

    public var isStarted: Bool {
        self == .started
    }

    private enum Kind: String, Codable {
        case routing
        case needsWorkspace
        case settingUp
        case setupFailed
        case started
    }

    private enum CodingKeys: String, CodingKey {
        case kind
        case reason
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Kind.self, forKey: .kind) {
        case .routing:
            self = .routing
        case .needsWorkspace:
            self = .needsWorkspace(reason: try container.decode(String.self, forKey: .reason))
        case .settingUp:
            self = .settingUp
        case .setupFailed:
            self = .setupFailed(reason: try container.decode(String.self, forKey: .reason))
        case .started:
            self = .started
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .routing:
            try container.encode(Kind.routing, forKey: .kind)
        case .needsWorkspace(let reason):
            try container.encode(Kind.needsWorkspace, forKey: .kind)
            try container.encode(reason, forKey: .reason)
        case .settingUp:
            try container.encode(Kind.settingUp, forKey: .kind)
        case .setupFailed(let reason):
            try container.encode(Kind.setupFailed, forKey: .kind)
            try container.encode(reason, forKey: .reason)
        case .started:
            try container.encode(Kind.started, forKey: .kind)
        }
    }
}

/// The setup steps that changed something outside the record, with what
/// each one made. Saved to disk before and after each step, so a retry
/// after a failure or a crash continues from the last finished step
/// instead of starting over.
public struct TaskOperation: Codable, Equatable, Sendable {
    public struct TaskSpace: Codable, Equatable, Sendable {
        public var workspaceID: UUID
        /// The terminal the agent starts in.
        public var panelID: UUID

        public init(workspaceID: UUID, panelID: UUID) {
            self.workspaceID = workspaceID
            self.panelID = panelID
        }
    }

    public struct AgentLaunch: Codable, Equatable, Sendable {
        public var sessionID: String
        public var at: Date
        /// For an agent that forks its creator's conversation: the fork's
        /// own conversation, once the provider reported it. Its presence
        /// confirms the fork.
        public var forkConversationID: String?

        public init(sessionID: String, at: Date, forkConversationID: String? = nil) {
            self.sessionID = sessionID
            self.at = at
            self.forkConversationID = forkConversationID
        }
    }

    /// The commit a worktree starts from.
    public struct Base: Codable, Equatable, Sendable {
        public var sha: String
        /// Where the commit came from, such as `origin/main`, or the local
        /// commit or ref the caller named.
        public var ref: String
        /// Whether a fetch just returned `sha`. `false` with a `note` means
        /// the fetch failed and the last fetched commit was used.
        public var fetched: Bool
        public var note: String?

        public init(sha: String, ref: String, fetched: Bool, note: String? = nil) {
            self.sha = sha
            self.ref = ref
            self.fetched = fetched
            self.note = note
        }
    }

    public struct Worktree: Codable, Equatable, Sendable {
        public var path: String
        /// The branch the worktree is on. A detached worktree keeps the name
        /// it was given, but no branch of that name exists.
        public var branch: String
        /// The repository's main checkout, where git commands for the
        /// worktree run.
        public var checkoutRoot: String
        /// `false` while the names are reserved and `git worktree add` has
        /// not finished.
        public var added: Bool
        /// On no branch: `git worktree add --detach`.
        public var detached: Bool?

        public var isDetached: Bool { detached == true }

        public init(path: String, branch: String, checkoutRoot: String, added: Bool, detached: Bool? = nil) {
            self.path = path
            self.branch = branch
            self.checkoutRoot = checkoutRoot
            self.added = added
            self.detached = detached
        }
    }

    /// The agent session that continues a moved task in its worktree.
    public struct WorktreeSession: Codable, Equatable, Sendable {
        public var workspaceID: UUID
        public var panelID: UUID
        /// Saved once the launch command reached the terminal.
        public var sessionID: String?
        /// Whether the session forks the source's conversation, or starts
        /// fresh because the source's agent cannot be forked.
        public var forked: Bool
        /// The new conversation's own ID, once the provider reported it.
        /// Its presence confirms the fork.
        public var nativeConversationID: String?

        public init(
            workspaceID: UUID,
            panelID: UUID,
            sessionID: String? = nil,
            forked: Bool,
            nativeConversationID: String? = nil
        ) {
            self.workspaceID = workspaceID
            self.panelID = panelID
            self.sessionID = sessionID
            self.forked = forked
            self.nativeConversationID = nativeConversationID
        }
    }

    /// What happened to the session the work moved from.
    public enum SourceOutcome: Codable, Equatable, Sendable {
        case closed
        /// Its pane was the workspace's last, so its agent exited instead
        /// and the shell stays.
        case exited
        case kept(reason: String)

        private enum Kind: String, Codable {
            case closed
            case exited
            case kept
        }

        private enum CodingKeys: String, CodingKey {
            case kind
            case reason
        }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            switch try container.decode(Kind.self, forKey: .kind) {
            case .closed:
                self = .closed
            case .exited:
                self = .exited
            case .kept:
                self = .kept(reason: try container.decode(String.self, forKey: .reason))
            }
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case .closed:
                try container.encode(Kind.closed, forKey: .kind)
            case .exited:
                try container.encode(Kind.exited, forKey: .kind)
            case .kept(let reason):
                try container.encode(Kind.kept, forKey: .kind)
                try container.encode(reason, forKey: .reason)
            }
        }
    }

    /// Saved before the task space is made, so a crash in between finds
    /// the IDs instead of making a second one.
    public var taskSpace: TaskSpace?
    /// Saved once the launch command reached the task space's terminal.
    public var agentLaunch: AgentLaunch?
    /// Saved once the base commit is pinned, so a retry starts from the
    /// same commit.
    public var base: Base?
    /// Saved with `added == false` before `git worktree add` runs, then
    /// with `added == true` after it.
    public var worktree: Worktree?
    /// Set once `create_hook` succeeded, or when there is none.
    public var hookFinishedAt: Date?
    /// Saved before its terminal is made, like `taskSpace`.
    public var worktreeSession: WorktreeSession?
    public var sourceOutcome: SourceOutcome?
    /// The last conversation confirmed in the task's agent panel. The
    /// layout drops its auto-resume record on exit, but an explicit restart
    /// can still reopen the conversation.
    public var savedConversation: SavedConversation?

    public struct SavedConversation: Codable, Equatable, Sendable {
        public var panelID: UUID
        public var resume: ManagedAgentResumeRecord

        public init(panelID: UUID, resume: ManagedAgentResumeRecord) {
            self.panelID = panelID
            self.resume = resume
        }
    }

    public init(
        taskSpace: TaskSpace? = nil,
        agentLaunch: AgentLaunch? = nil,
        base: Base? = nil,
        worktree: Worktree? = nil,
        hookFinishedAt: Date? = nil,
        worktreeSession: WorktreeSession? = nil,
        sourceOutcome: SourceOutcome? = nil
    ) {
        self.taskSpace = taskSpace
        self.agentLaunch = agentLaunch
        self.base = base
        self.worktree = worktree
        self.hookFinishedAt = hookFinishedAt
        self.worktreeSession = worktreeSession
        self.sourceOutcome = sourceOutcome
    }
}

public extension TaskRecord {
    static let maximumTitleLength = 80
    static let maximumSlugLength = 40
    static let maximumAttachmentCount = 10
    static let maximumClientRequestIDLength = 128

    /// The first non-empty line of `text`, trimmed and cut to
    /// `maximumTitleLength` characters; `nil` when there is none.
    static func defaultTitle(for text: String) -> String? {
        let line = text
            .split(whereSeparator: \.isNewline)
            .lazy
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { $0.isEmpty == false }
        guard let line else { return nil }
        guard line.count > maximumTitleLength else { return line }
        return String(line.prefix(maximumTitleLength - 1)).trimmingCharacters(in: .whitespaces) + "…"
    }

    /// Lowercase ASCII words joined by single hyphens, at most
    /// `maximumSlugLength` characters; `nil` when nothing is left.
    static func sanitizedSlug(_ raw: String) -> String? {
        var words: [String] = []
        var current = ""
        for scalar in raw.lowercased().unicodeScalars {
            if scalar.isASCII, CharacterSet.alphanumerics.contains(scalar) {
                current.unicodeScalars.append(scalar)
            } else if current.isEmpty == false {
                words.append(current)
                current = ""
            }
        }
        if current.isEmpty == false { words.append(current) }
        var slug = ""
        for word in words {
            let candidate = slug.isEmpty ? word : slug + "-" + word
            if candidate.count > maximumSlugLength {
                if slug.isEmpty { slug = String(word.prefix(maximumSlugLength)) }
                break
            }
            slug = candidate
        }
        return slug.isEmpty ? nil : slug
    }

    /// `slug`, or `slug-2`, `slug-3`… when it is taken.
    static func uniqueSlug(_ slug: String, taken: Set<String>) -> String {
        guard taken.contains(slug) else { return slug }
        var number = 2
        while true {
            let suffix = "-\(number)"
            // A cut that ends on a hyphen would give "--2", which is not a slug.
            var stem = slug.prefix(maximumSlugLength - suffix.count)
            while stem.hasSuffix("-") { stem = stem.dropLast() }
            let candidate = String(stem) + suffix
            if taken.contains(candidate) == false { return candidate }
            number += 1
        }
    }
}

/// A merged PR's destination, independent of the checkout or worktree base.
/// Releases start from the repository's default branch.
public struct TaskMergeTarget: Codable, Equatable, Sendable {
    public var baseBranch: String
    public var releaseBranch: String

    public init(baseBranch: String, releaseBranch: String) {
        self.baseBranch = baseBranch
        self.releaseBranch = releaseBranch
    }

    public var waitsForRelease: Bool { baseBranch == releaseBranch }
}
