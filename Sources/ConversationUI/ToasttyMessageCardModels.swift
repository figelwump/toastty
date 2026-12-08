import Foundation
import RemoteProtocol

// The coordinator's cards without their views: what each card shows from
// its task's record, and what a click may run. The SwiftUI views are in
// `ToasttyMessageCards.swift`; the Linux app draws the same cards in GTK.

// MARK: - What the host knows

/// What the host does with a click on a card. The actions are not compared:
/// they are the same for the life of one chat.
public struct ToasttyMessageCardActions: Sendable {
    /// Runs a card's task action, `item`, as the task's own control does:
    /// Merge or Complete Task on a review card
    /// (`ToasttyMessageCards.mainAction`), Retry, Clean Up or Archive on a
    /// stopped card (`ToasttyMessageCards.stoppedAction`), and Archive Task…
    /// on a card whose only other button is Reply
    /// (`ToasttyMessageCards.replyCardArchive`). `task` is the task as
    /// `card` showed it: the host reads the task's record again and runs
    /// nothing when the card would no longer offer that action, or when
    /// its pull request is another one.
    public var run: @MainActor (_ item: RemoteTaskActionItem, _ task: RemoteTaskSummary, _ card: CoordinatorMessageCard) -> Void
    /// Sends a question card's answers to the task that asked
    /// (`ToasttyQuestionCards.swift`). The host checks again that the task
    /// waits for the card's question. Returns a note for the card to show
    /// under its buttons, such as "Not sent. The task asked a newer
    /// question.", or `nil` once the host took the answers. The host writes
    /// "Not sent" only when it knows that nothing was sent.
    public var answer: @MainActor (_ answer: ToasttyQuestionCardAnswerRequest) async -> String?
    /// A stopped card's Show Terminal: the host shows the terminal of the
    /// session that stopped. `nil` opens the task's space, as a click on
    /// its chip does.
    public var showTerminal: (@MainActor (_ task: RemoteTaskSummary) -> Void)?
    /// Opens one of the task's Scratchpads for reading, without leaving the
    /// chat. `nil` shows no shortcuts to them.
    public var openScratchpad: (@MainActor (_ scratchpad: RemoteTaskScratchpad, _ task: RemoteTaskSummary) -> Void)?

    public init(
        run: @escaping @MainActor (_ item: RemoteTaskActionItem, _ task: RemoteTaskSummary, _ card: CoordinatorMessageCard) -> Void,
        answer: @escaping @MainActor (_ answer: ToasttyQuestionCardAnswerRequest) async -> String? = { _ in nil },
        showTerminal: (@MainActor (_ task: RemoteTaskSummary) -> Void)? = nil,
        openScratchpad: (@MainActor (_ scratchpad: RemoteTaskScratchpad, _ task: RemoteTaskSummary) -> Void)? = nil
    ) {
        self.run = run
        self.answer = answer
        self.showTerminal = showTerminal
        self.openScratchpad = openScratchpad
    }
}

/// A chat that draws the coordinator's cards: the tasks as the host's
/// records hold them now, and what a click does. Without it, a
/// `toastty-cards` block shows as its text.
///
/// The cards read the tasks when they draw, so a card follows its task's
/// record: its stage, its pull request, its checks and its buttons.
public struct ToasttyMessageCards: Equatable, Sendable {
    /// The tasks that the host knows, by ID. A card for any other task
    /// draws without buttons. A host may give only the tasks that its
    /// cards name.
    public var tasks: [UUID: RemoteTaskSummary]
    /// Whether this device may run a task's action now: the Mac always, a
    /// phone while the Mac lets it act on tasks.
    public var canActOnTasks: Bool
    public var actions: ToasttyMessageCardActions

    public init(tasks: [UUID: RemoteTaskSummary], canActOnTasks: Bool, actions: ToasttyMessageCardActions) {
        self.tasks = tasks
        self.canActOnTasks = canActOnTasks
        self.actions = actions
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.tasks == rhs.tasks && lhs.canActOnTasks == rhs.canActOnTasks
    }

    /// The tasks that the cards of the agent's messages in `events` name,
    /// for a host that gives only those tasks. It parses only messages with
    /// a block of cards.
    @MainActor
    public static func taskIDs(in events: [ConversationEvent]) -> Set<UUID> {
        ToasttyMarkdownBlock.cardTaskIDs(in: events)
    }

    /// The block of cards that ends `text`, if its last block is one. The
    /// last card of that block holds the message's Copy and Reply.
    @MainActor
    static func lastCardGroup(in text: String) -> CoordinatorMessageCardGroup? {
        guard text.contains(CoordinatorMessageCardGroup.fenceMarker),
              case .cards(let group)? = ToasttyMarkdownParser.cachedBlocks(text).last?.style else { return nil }
        return group
    }

#if os(Linux)
    /// The cards in `blocks` that still ask the user for something, as
    /// their tasks' records are now: the count above the message field.
    /// Cards of one task and one kind show the same state, so they count
    /// once. The oldest is the first of them in the transcript. `nil` when
    /// none waits.
    func waitingCards(in blocks: [ToasttyTranscriptCardBlock]) -> ToasttyWaitingCards? {
        struct Key: Hashable {
            var taskID: UUID
            var kind: String
        }
        var keys: Set<Key> = []
        var oldest: (blockID: ToasttyTranscriptBlockID, cardID: String)?
        for block in blocks {
            for card in block.group.cards {
                let presentation = ToasttyMessageCardPresentation.make(
                    card, task: tasks[card.taskID], canActOnTasks: canActOnTasks
                )
                guard presentation.isWaiting else { continue }
                keys.insert(Key(taskID: card.taskID, kind: card.kindName))
                if oldest == nil { oldest = (block.blockID, card.id) }
            }
        }
        guard let oldest else { return nil }
        return ToasttyWaitingCards(count: keys.count, oldestBlockID: oldest.blockID, oldestCardID: oldest.cardID)
    }
#endif
}

// MARK: - What a card shows

/// What one card shows, from the block and the task's record as the host
/// holds it now. The block chooses the task, the kind and the text; the
/// record chooses everything else.
enum ToasttyMessageCardPresentation: Equatable {
    /// A review that waits for the user.
    case review(ToasttyReviewCard)
    /// A task that stopped and waits for the user.
    case stopped(ToasttyStoppedCard)
    /// A release task's release.
    case released(ToasttyReleasedCard)
    /// A note that only tells: one line, which opens to the text.
    case note(ToasttyNoteRow)
    /// A task's question, open or answered.
    case question(ToasttyQuestionCard)
    /// The card's ask is over: the pull request merged, the task is done
    /// or archived, or the task no longer stops. The card is one line, so
    /// that color in the chat means that something waits.
    case closed(ToasttyClosedCard)
    /// A card that cannot draw as its kind: its task is not one that the
    /// host knows, its kind is not one that this build knows, or a released
    /// card names a task that is not a release. It shows the coordinator's
    /// text, the task when the host knows it, and no button.
    case plain(task: RemoteTaskSummary?)

    static func make(_ card: CoordinatorMessageCard, task: RemoteTaskSummary?, canActOnTasks: Bool) -> Self {
        // A task space that Toastty only watches has no record: it is not
        // a task.
        guard let task, task.hasRecord, task.id == card.taskID else { return .plain(task: nil) }
        switch card.kind {
        case .review?:
            if let closed = ToasttyClosedCard(task: task) { return .closed(closed) }
            return .review(ToasttyReviewCard(task: task, canActOnTasks: canActOnTasks))
        case .stopped?:
            // A cleanup that stopped after a merge is a stop, also though
            // the pull request merged.
            if let stopped = ToasttyStoppedCard(task: task, canActOnTasks: canActOnTasks) { return .stopped(stopped) }
            return .closed(ToasttyClosedCard(task: task) ?? ToasttyClosedCard(task: task, reason: .resolved))
        case .released?:
            guard let release = task.release else { return .plain(task: task) }
            return .released(ToasttyReleasedCard(task: task, tags: release.tags))
        case .note?:
            return .note(ToasttyNoteRow(task: task))
        case .question?:
            return ToasttyQuestionCard(card, task: task, canActOnTasks: canActOnTasks).map(Self.question) ?? .plain(task: task)
        case nil:
            return .plain(task: task)
        }
    }

    /// The card still asks the user for something: it has a row above the
    /// message field. A review asks nothing while a merge that the user
    /// started runs; it asks again when the merge stops without a merged
    /// pull request.
    var isWaiting: Bool {
        switch self {
        case .review(let review): ToasttyMessageCards.mergingTitle(for: review.task) == nil
        case .stopped: true
        case .question(let question): question.isOpen
        case .released, .note, .closed, .plain: false
        }
    }

    /// The Archive Task… of a card that shows no other button for its task
    /// (`ToasttyMessageCards.replyCardArchive`).
    var archiveAction: RemoteTaskActionItem? {
        switch self {
        case .review(let review): review.archive
        case .stopped(let stopped): stopped.archive
        case .question(let question): question.archive
        case .released, .note, .closed, .plain: nil
        }
    }

    /// The task's actions that the card's buttons run now: its main
    /// button's and its Archive Task….
    var offeredActions: [RemoteTaskActionItem] {
        switch self {
        case .review(let review): [review.action, review.archive].compactMap { $0 }
        case .stopped(let stopped): [stopped.action, stopped.archive].compactMap { $0 }
        case .question(let question): [question.archive].compactMap { $0 }
        case .released, .note, .closed, .plain: []
        }
    }

    /// The title of the task's button that the card shows, other than
    /// Archive Task…, Reply, Copy and the shortcuts.
    var otherButtonTitle: String? {
        switch self {
        case .review(let review): review.buttonTitle
        case .stopped(let stopped): stopped.action?.title ?? (stopped.showsTerminal ? "Show Terminal" : nil)
        case .question(let question): question.sendTitle
        case .released, .note, .closed, .plain: nil
        }
    }

    /// The card draws as one line. Lines next to each other in a block
    /// share one box.
    var isRow: Bool {
        switch self {
        case .note, .closed: true
        case .review, .stopped, .released, .question, .plain: false
        }
    }
}

#if os(Linux)
/// How many of the coordinator's cards still ask the user for something,
/// and where the oldest of them is.
struct ToasttyWaitingCards: Equatable {
    var count: Int
    var oldestBlockID: ToasttyTranscriptBlockID
    var oldestCardID: String

    /// Where the transcript scrolls to show the oldest card.
    var oldestScrollID: ToasttyMessageCardScrollID {
        ToasttyMessageCardScrollID(rowID: oldestBlockID.rowID, cardID: oldestCardID)
    }

    /// "2 cards wait for you".
    var title: String {
        count == 1 ? "1 card waits for you" : "\(count) cards wait for you"
    }
}

#endif

/// A review card while it waits: the task's pull request, its state, and
/// the action that the task's own control offers now.
struct ToasttyReviewCard: Equatable {
    var task: RemoteTaskSummary
    /// The task's pull request, if it has one.
    var pullRequest: RemoteTaskPullRequest? { task.pullRequest }
    /// What holds the merge, as the task's Merge control says it, such as
    /// "Checks failing". While a merge runs, the main button says so
    /// (`mergingTitle`); a device that draws no button says it here.
    var status: String?
    /// The checks of the pull request, when the status does not already
    /// say them.
    var checks: RemoteTaskPullRequestChecks?
    /// The task control's one-click action now: Merge, or Complete Task
    /// for a task with no pull request. Absent while GitHub reports a
    /// blocker, while a merge runs, and on a device that may not act on
    /// tasks.
    var action: RemoteTaskActionItem?
    /// The title of the disabled main button while a merge runs, such as
    /// "Merging PR #506…". Absent on a device that may not act on tasks.
    var mergingTitle: String?
    /// The main button's title. Without an `action` the button is disabled.
    var buttonTitle: String? { mergingTitle ?? action?.title }
    /// Archive Task…, while the card has no main button and the task
    /// offers its archive (`ToasttyMessageCards.replyCardArchive`).
    var archive: RemoteTaskActionItem?

    init(task: RemoteTaskSummary, canActOnTasks: Bool) {
        self.task = task
        let control = task.mergeControl
        let merging = ToasttyMessageCards.mergingTitle(for: task)
        switch control?.kind {
        case .openPullRequest?:
            status = control?.detail
        case .cleanupStopped?:
            status = control?.title
        case .merge?, .merging?, .completeTask?, .done?, .archive?, nil:
            status = nil
        }
        switch task.pullRequest?.state {
        case .closed?: status = "Closed"
        case .draft?: status = status ?? "Draft"
        case .open?, .merged?, nil: break
        }
        if let merging {
            status = canActOnTasks ? nil : merging
        }
        mergingTitle = canActOnTasks ? merging : nil
        // A blocker that names the checks says what their mark would say.
        let checks = task.pullRequest?.state == .closed ? nil : task.pullRequest?.checks
        let statusSaysChecks = switch checks {
        case .failing?: status == Self.checksFailingBlocker
        case .running?: status == Self.checksRunningBlocker
        case .passing?, nil: false
        }
        self.checks = statusSaysChecks ? nil : checks
        action = canActOnTasks ? ToasttyMessageCards.mainAction(for: task) : nil
        archive = canActOnTasks && mergingTitle == nil && action == nil ? ToasttyMessageCards.offeredArchive(for: task) : nil
    }

    /// The Mac's words for a blocker of the checks, as its Merge control
    /// gives them (`PullRequestMergeBlocker.label`).
    static let checksFailingBlocker = "Checks failing"
    static let checksRunningBlocker = "Checks running"
}

extension ToasttyMessageCards {
    /// The main button that a review card offers for `task` as its record
    /// is now: the one-click action of the task's own control. That is the
    /// Merge control's merge while the pull request is not closed, or
    /// Complete Task for a task that is ready for review with no pull
    /// request. A host applies the same rule again when the user clicks.
    public static func mainAction(for task: RemoteTaskSummary) -> RemoteTaskActionItem? {
        guard task.hasRecord, ToasttyClosedCard(task: task) == nil,
              mergingTitle(for: task) == nil,
              let control = task.mergeControl, let action = control.action else { return nil }
        switch (control.kind, action.action) {
        case (.merge, .merge):
            return task.pullRequest?.state == .closed ? nil : action
        case (.completeTask, .markDone):
            return task.pullRequest == nil ? action : nil
        default:
            return nil
        }
    }

    /// What a review card says while a merge of `task` runs or starts, as
    /// the task's Merge control says it: "Merging PR #506…". `nil` while
    /// none does.
    static func mergingTitle(for task: RemoteTaskSummary) -> String? {
        guard let control = task.mergeControl, task.pullRequest?.state != .closed else { return nil }
        if control.kind == .merging { return control.title }
        guard control.isMergeStarting == true else { return nil }
        return task.pullRequest.map { "Merging PR #\($0.number)…" } ?? "Merging…"
    }

    /// The button that a stopped card offers for `task` as its record is
    /// now: the task's own action for its stop, while the task offers it.
    /// Retry for a setup, a move or a triage that failed, Clean Up for a
    /// stopped cleanup, and Archive for a task whose task space closed. A
    /// stop that the user answers in the task's terminal has none. A host
    /// applies the same rule again when the user clicks.
    public static func stoppedAction(for task: RemoteTaskSummary) -> RemoteTaskActionItem? {
        guard task.hasRecord, task.group == .needsYou, let attention = task.attention, attention.isStop else { return nil }
        let action: RemoteTaskAction
        switch attention {
        case .setupFailed, .moveFailed, .pickWorkspace: action = .retry
        case .cleanupStopped: action = .cleanUp
        case .taskSpaceClosed: action = .archive
        case .agentNeedsInput, .startWaitsInTerminal, .agentError, .awaitingReply, .review, .readyForReview,
             .agentFinished: return nil
        }
        return task.actions.first { $0.action == action } ?? task.mergeControl?.menu.first { $0.action == action }
    }

    /// The action that runs `action` for `task` now, for a host that checks
    /// a click: one of the buttons that `card` shows for the task now, or,
    /// without a card, the review or the stopped card's rule.
    public static func cardAction(
        _ action: RemoteTaskAction, for task: RemoteTaskSummary, card: CoordinatorMessageCard? = nil
    ) -> RemoteTaskActionItem? {
        let offered = card.map { ToasttyMessageCardPresentation.make($0, task: task, canActOnTasks: true).offeredActions }
            ?? [mainAction(for: task), stoppedAction(for: task)].compactMap { $0 }
        return offered.first { $0.action == action }
    }

    /// The title of the Archive button on a card whose only other button
    /// is Reply.
    static let archiveTaskTitle = "Archive Task…"

    /// The task's own Archive while its record offers one, as the task's
    /// menu or its Merge control does.
    static func offeredArchive(for task: RemoteTaskSummary) -> RemoteTaskActionItem? {
        guard task.hasRecord else { return nil }
        if let item = task.actions.first(where: { $0.action == .archive }) { return item }
        guard let control = task.mergeControl else { return nil }
        return ([control.action].compactMap { $0 } + control.menu).first { $0.action == .archive }
    }

    /// The Archive Task… that `card` offers for `task` as its record is
    /// now: on a review, stopped or open question card that shows no other
    /// button for the task, such as Merge, Complete Task, a merge that
    /// runs, Retry, Clean Up, Archive, Show Terminal or choices to send,
    /// while the task offers its archive and this device may act on tasks.
    /// Reply, Copy and the shortcuts do not count. A host applies the same
    /// rule again when the user clicks.
    public static func replyCardArchive(
        _ card: CoordinatorMessageCard, task: RemoteTaskSummary, canActOnTasks: Bool
    ) -> RemoteTaskActionItem? {
        ToasttyMessageCardPresentation.make(card, task: task, canActOnTasks: canActOnTasks).archiveAction
    }

    /// Why a click on `card`'s Archive, or its Archive Task…, does not
    /// archive the task as its record is now, `current`; `nil` while the
    /// card still shows a button that archives it.
    public static func cardArchiveRefusal(
        _ card: CoordinatorMessageCard, current: RemoteTaskSummary?, canActOnTasks: Bool
    ) -> String? {
        guard let current, current.hasRecord else { return "Toastty no longer has this task." }
        let presentation = ToasttyMessageCardPresentation.make(card, task: current, canActOnTasks: canActOnTasks)
        if presentation.offeredActions.contains(where: { $0.action == .archive }) { return nil }
        if let other = presentation.otherButtonTitle {
            return "The card now offers \(other) instead. Nothing was archived."
        }
        return "The task does not offer Archive Task now: \(current.statusLine)"
    }
}

/// A stopped card while its task stops: why, and the task's own action for
/// the stop.
struct ToasttyStoppedCard: Equatable {
    var task: RemoteTaskSummary
    var attention: RemoteTaskAttention
    /// Retry, Clean Up or Archive (`ToasttyMessageCards.stoppedAction`).
    /// Absent when the task offers none, and on a device that may not act
    /// on tasks.
    var action: RemoteTaskActionItem?
    /// The stop waits in the task's terminal and its task space is open:
    /// the card's main button opens it on either desktop. The phone has
    /// no terminal to show.
    var showsTerminal: Bool
    /// Where the user answers a stop that waits in the task's terminal, on
    /// a device that cannot show that terminal.
    var hint: String?
    /// Archive Task…, while the card shows neither `action` nor Show
    /// Terminal and the task offers its archive
    /// (`ToasttyMessageCards.replyCardArchive`).
    var archive: RemoteTaskActionItem?

    /// `nil` while the task does not stop.
    init?(task: RemoteTaskSummary, canActOnTasks: Bool) {
        guard task.group == .needsYou, let attention = task.attention, attention.isStop else { return nil }
        self.task = task
        self.attention = attention
        action = canActOnTasks ? ToasttyMessageCards.stoppedAction(for: task) : nil
        #if os(macOS) || os(Linux)
        showsTerminal = attention.waitsInTerminal && task.taskSpaceWorkspaceID != nil
        hint = nil
        #else
        showsTerminal = false
        hint = Self.hint(for: attention)
        #endif
        archive = canActOnTasks && action == nil && showsTerminal == false ? ToasttyMessageCards.offeredArchive(for: task) : nil
    }

    /// The phone's words for a stop that waits in the task's terminal.
    static func hint(for attention: RemoteTaskAttention) -> String? {
        switch attention {
        case .agentNeedsInput, .startWaitsInTerminal: "Answer in the task's terminal on your Mac."
        case .agentError: "The error is in the task's terminal on your Mac."
        case .pickWorkspace, .setupFailed, .moveFailed, .taskSpaceClosed, .awaitingReply, .review, .readyForReview,
             .agentFinished, .cleanupStopped: nil
        }
    }

    /// The stop in a few words, for the card's band.
    var reason: String {
        switch attention {
        case .pickWorkspace: "Needs a workspace"
        case .setupFailed: "Setup failed"
        case .moveFailed: "Worktree failed"
        case .taskSpaceClosed: "Task space closed"
        case .agentNeedsInput: "Waits for your input"
        case .startWaitsInTerminal: "Did not start"
        case .agentError: "Stopped with an error"
        case .cleanupStopped: "Cleanup stopped"
        case .awaitingReply, .review, .readyForReview, .agentFinished: "Needs you"
        }
    }
}

/// A release task's release: the tags that its record holds.
struct ToasttyReleasedCard: Equatable {
    var task: RemoteTaskSummary
    var tags: [String]
}

/// A note about a task: an icon from the task's stage, and one line of the
/// coordinator's text.
struct ToasttyNoteRow: Equatable {
    enum Icon: Equatable {
        case merged
        case done
        case archived
        /// Setup or the move into a worktree is under way.
        case new
        case other
    }

    var task: RemoteTaskSummary
    var icon: Icon

    init(task: RemoteTaskSummary) {
        self.task = task
        if task.pullRequest?.state == .merged || task.group == .toShip {
            icon = .merged
        } else if task.group == .done {
            icon = .done
        } else if task.group == .archived {
            icon = .archived
        } else if task.mark == .starting {
            icon = .new
        } else {
            icon = .other
        }
    }

    /// The note on one line: the first paragraph of `text`, with its line
    /// breaks as spaces and its links as bold titles that do not open. A
    /// link to the note's task shows the task's title now. A text that does
    /// not link the task starts with the task's title, so that the line
    /// always names its task, and stays one text that truncates at its end.
    /// `namesTask` when the text links the task.
    static func line(of text: String, task: RemoteTaskSummary) -> (text: AttributedString, namesTask: Bool) {
        let paragraph = text.components(separatedBy: "\n\n").first ?? text
        let oneLine = paragraph.split(whereSeparator: \.isNewline).joined(separator: " ")
        let parsed = (try? AttributedString(
            markdown: oneLine,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace, failurePolicy: .returnPartiallyParsedIfPossible)
        )) ?? AttributedString(oneLine)
        var line = AttributedString()
        var namesTask = false
        var previousLink: URL?
        for run in parsed.runs {
            var piece = AttributedString(parsed[run.range])
            if let url = run.link {
                defer { previousLink = url }
                piece.link = nil
                if CoordinatorTaskLink.taskID(in: url) == task.id {
                    namesTask = true
                    // One link can span runs: its title replaces the first.
                    guard previousLink != url else { continue }
                    piece = AttributedString(ConversationLinkChip.taskTitle(task.title))
                }
                piece.inlinePresentationIntent = .stronglyEmphasized
            } else {
                previousLink = nil
            }
            line.append(piece)
        }
        guard namesTask == false else { return (line, true) }
        var title = AttributedString(ConversationLinkChip.taskTitle(task.title))
        title.inlinePresentationIntent = .stronglyEmphasized
        return (line.characters.isEmpty ? title : title + AttributedString(" · ") + line, false)
    }
}

/// The one line of a card whose ask is over.
struct ToasttyClosedCard: Equatable {
    enum Reason: Equatable {
        case merged
        case done
        case archived
        /// The task no longer stops.
        case resolved
    }

    var task: RemoteTaskSummary
    var reason: Reason

    /// `nil` while the card's ask is open.
    init?(task: RemoteTaskSummary) {
        self.task = task
        if task.pullRequest?.state == .merged || task.group == .toShip {
            reason = .merged
        } else if task.group == .done {
            reason = .done
        } else if task.group == .archived {
            reason = .archived
        } else {
            return nil
        }
    }

    init(task: RemoteTaskSummary, reason: Reason) {
        self.task = task
        self.reason = reason
    }

    /// "PR #506 merged", "Done", "Archived" or "Resolved".
    var text: String {
        switch reason {
        case .merged: task.pullRequest.map { "PR #\($0.number) merged" } ?? "Merged"
        case .done: "Done"
        case .archived: "Archived"
        case .resolved: "Resolved"
        }
    }
}

/// The colors of one kind of card. The band and the outline take the kind's
/// color; the body stays neutral.
struct ToasttyMessageCardTone: Equatable {
    var red: Double
    var green: Double
    var blue: Double

    /// The review stage's color, `ConversationDesignTokens.taskReview`.
    static let review = Self(red: 110 / 255, green: 159 / 255, blue: 230 / 255)
    /// Stopped or failed, as the Mac's sidebar draws an error.
    static let stopped = Self(red: 229 / 255, green: 92 / 255, blue: 92 / 255)
    /// To ship and released, as the Mac's sidebar draws To ship.
    static let released = Self(red: 185 / 255, green: 140 / 255, blue: 224 / 255)
    /// Done and merged, as the Mac's sidebar draws Done.
    static let done = Self(red: 124 / 255, green: 196 / 255, blue: 127 / 255)

    static let white = Self(red: 1, green: 1, blue: 1)
    /// The warm gray of the band's details.
    static let bandText = Self(red: 207 / 255, green: 202 / 255, blue: 194 / 255)
    static let raised = Self(red: 28 / 255, green: 25 / 255, blue: 23 / 255)

    /// The kind's color with `amount` of `other` mixed in.
    func blended(with other: Self, _ amount: Double) -> Self {
        Self(
            red: red * (1 - amount) + other.red * amount,
            green: green * (1 - amount) + other.green * amount,
            blue: blue * (1 - amount) + other.blue * amount
        )
    }

    /// The band's kind label.
    var label: Self { blended(with: .white, 0.28) }
    /// The band's details.
    var detail: Self { blended(with: .bandText, 0.55) }
    /// The band's surface.
    var band: Self { blended(with: .raised, 0.81) }
}

/// The scroll target of one of the coordinator's cards: the card in its
/// message's row.
struct ToasttyMessageCardScrollID: Hashable {
    var rowID: ToasttyTranscriptRowID
    var cardID: String
}

/// A card with what it shows now.
struct ToasttyShownCard: Equatable, Identifiable {
    var card: CoordinatorMessageCard
    var presentation: ToasttyMessageCardPresentation
    var id: String { card.id }
}

/// A card, or a run of one-line cards that share a box.
enum ToasttyMessageCardPart: Equatable, Identifiable {
    case card(ToasttyShownCard)
    case rows([ToasttyShownCard])

    /// A card's ID and a box's ID differ in kind, so that no card's ID can
    /// pass for a box's.
    enum ID: Hashable {
        case card(String)
        /// A box, by its first card.
        case rows(String)
    }

    var id: ID {
        switch self {
        case .card(let shown): .card(shown.card.id)
        case .rows(let rows): .rows(rows.first?.card.id ?? "")
        }
    }

    static func parts(_ cards: [ToasttyShownCard]) -> [Self] {
        var parts: [Self] = []
        for shown in cards {
            if shown.presentation.isRow {
                if case .rows(let rows)? = parts.last {
                    parts[parts.count - 1] = .rows(rows + [shown])
                } else {
                    parts.append(.rows([shown]))
                }
            } else {
                parts.append(.card(shown))
            }
        }
        return parts
    }
}

/// The shortcuts that a card shows: its task's Scratchpads, the newest
/// first, and a control for the rest when there are many.
struct ToasttyMessageCardShortcutList: Equatable {
    /// A card shows this many before its "+N more".
    static let limit = 3

    var shown: [RemoteTaskScratchpad]
    /// How many "+N more" adds. 0 shows no such control.
    var moreCount: Int

    init(_ scratchpads: [RemoteTaskScratchpad], showsAll: Bool) {
        shown = showsAll ? scratchpads : Array(scratchpads.prefix(Self.limit))
        moreCount = scratchpads.count - shown.count
    }
}

/// How much of the coordinator's words a folded card shows.
enum ToasttyMessageCardTextFold {
    /// How many blocks a folded text shows: its first block, or each item
    /// of the list that it starts with, so that the short labeled lines of
    /// the coordinator's card text all show.
    static func firstBlockCount(_ blocks: [ToasttyMarkdownBlock]) -> Int {
        guard case .list? = blocks.first?.style else { return min(blocks.count, 1) }
        return blocks.prefix { block in
            if case .list = block.style { return true }
            return false
        }.count
    }
}
