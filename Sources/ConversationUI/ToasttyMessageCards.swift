import Foundation
import RemoteProtocol
import SwiftUI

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
        var ids: Set<UUID> = []
        for event in events {
            guard case .assistantMessage(let payload) = event.payload,
                  payload.text.contains(CoordinatorMessageCardGroup.fenceMarker) else { continue }
            for block in ToasttyMarkdownText.blocks(payload.text) {
                if case .cards(let group) = block.style {
                    ids.formUnion(group.cards.map(\.taskID))
                }
            }
        }
        return ids
    }

    /// The block of cards that ends `text`, if its last block is one. The
    /// last card of that block holds the message's Copy and Reply.
    @MainActor
    static func lastCardGroup(in text: String) -> CoordinatorMessageCardGroup? {
        guard text.contains(CoordinatorMessageCardGroup.fenceMarker),
              case .cards(let group)? = ToasttyMarkdownText.blocks(text).last?.style else { return nil }
        return group
    }
}

/// The message's own Copy and Reply, which the last card holds when the
/// message ends with a block of cards. They show there in place of the
/// buttons under the message.
struct ToasttyMessageCardEndButtons: Equatable {
    var copies: Bool
    var replies: Bool
}

extension EnvironmentValues {
    /// `nil`, the default, draws no cards. Only the cards read it: it
    /// changes with the tasks' records.
    @Entry var toasttyMessageCards: ToasttyMessageCards?
    /// The chat draws the coordinator's cards. It stays the same for the
    /// life of a chat, so the text of every message can read it.
    @Entry var toasttyDrawsMessageCards = false
}

extension View {
    /// Draws the coordinator's cards in the agent's messages of the
    /// transcripts inside, from `cards`. `nil` shows each block as text.
    public func toasttyMessageCards(_ cards: ToasttyMessageCards?) -> some View {
        environment(\.toasttyMessageCards, cards)
            .environment(\.toasttyDrawsMessageCards, cards != nil)
    }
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
    /// the card's main button opens it. Only on the Mac: the phone has no
    /// terminal to show.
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
        #if os(macOS)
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

    var color: Color { Color(red: red, green: green, blue: blue) }

    /// The kind's color with `amount` of `other` mixed in.
    func mixed(with other: Self, _ amount: Double) -> Color {
        Color(
            red: red * (1 - amount) + other.red * amount,
            green: green * (1 - amount) + other.green * amount,
            blue: blue * (1 - amount) + other.blue * amount
        )
    }

    static let white = Self(red: 1, green: 1, blue: 1)
    /// The warm gray of the band's details.
    static let bandText = Self(red: 207 / 255, green: 202 / 255, blue: 194 / 255)
    static let raised = Self(red: 28 / 255, green: 25 / 255, blue: 23 / 255)

    var labelColor: Color { mixed(with: .white, 0.28) }
    var detailColor: Color { mixed(with: .bandText, 0.55) }
    var bandSurface: Color { mixed(with: .raised, 0.81) }
    var outline: Color { color.opacity(0.55) }
    var bandDivider: Color { color.opacity(0.34) }
}

// MARK: - The cards of one block

/// The cards of one block, one under the other. One-line cards next to each
/// other share one box.
struct ToasttyMessageCardGroupView: View {
    let group: CoordinatorMessageCardGroup
    /// The block is the message's last: its last card holds the message's
    /// Copy and Reply, when the row gives them (`ToasttyOfferRow.endButtons`).
    var endsMessage = false
    @Environment(\.toasttyMessageCards) private var cards
    @Environment(\.toasttyOfferRow) private var row

    var body: some View {
        if let cards, let row {
            let parts = ToasttyMessageCardPart.parts(group.cards.map { card in
                ToasttyShownCard(
                    card: card,
                    presentation: .make(card, task: cards.tasks[card.taskID], canActOnTasks: cards.canActOnTasks)
                )
            })
            VStack(alignment: .leading, spacing: 10) {
                ForEach(parts) { part in
                    let endButtons = endsMessage && part.id == parts.last?.id ? row.endButtons : nil
                    switch part {
                    case .card(let shown):
                        ToasttyMessageCardView(
                            card: shown.card, presentation: shown.presentation, actions: cards.actions,
                            row: row, endButtons: endButtons
                        )
                        .id(ToasttyMessageCardScrollID(rowID: row.rowID, cardID: shown.card.id))
                    case .rows(let rows):
                        ToasttyMessageCardRowsView(rows: rows, row: row, endButtons: endButtons)
                    }
                }
            }
        }
    }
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

/// One card.
struct ToasttyMessageCardView: View {
    let card: CoordinatorMessageCard
    let presentation: ToasttyMessageCardPresentation
    let actions: ToasttyMessageCardActions
    let row: ToasttyOfferRow
    /// The message's Copy and Reply, on the message's last card. A card
    /// with a band has its own Reply button and puts Copy in its corner; a
    /// plain card has the message's buttons under it.
    var endButtons: ToasttyMessageCardEndButtons?
    @Environment(ToasttyOfferSelections.self) private var sharedSelections: ToasttyOfferSelections?
    @Environment(\.toasttyMessageReply) private var messageReply
    @Environment(\.toasttyOpenedCard) private var opened
    @State private var ownSelections = ToasttyOfferSelections()

    private var selections: ToasttyOfferSelections { sharedSelections ?? ownSelections }
    private var key: ToasttyOfferSelections.CardKey { .init(rowID: row.rowID, cardID: card.id) }

    var body: some View {
        switch presentation {
        case .note, .closed:
            ToasttyMessageCardRowsView(
                rows: [ToasttyShownCard(card: card, presentation: presentation)], row: row, endButtons: endButtons
            )
        case .review, .stopped, .released, .question, .plain:
            VStack(alignment: .leading, spacing: ToasttyMessageCopyButtonMetrics.spacing) {
                cardBody
                if let endButtons = buttonsUnderCard {
                    ToasttyMessageCardEndButtonRow(endButtons: endButtons, row: row)
                }
            }
        }
    }

    /// The message's buttons under a plain card. A card with a band holds
    /// them itself.
    private var buttonsUnderCard: ToasttyMessageCardEndButtons? {
        guard let endButtons, endButtons.copies || endButtons.replies else { return nil }
        if case .plain = presentation { return endButtons }
        // A closed question card is one line in its own box, with no
        // buttons of its own.
        if case .question(let question) = presentation, question.isOpen == false { return endButtons }
        return nil
    }

    private var cardBody: some View {
        Group {
            let showsAll = selections.cardsShowingAll.contains(key)
            let copiesMessage = endButtons?.copies == true
            switch presentation {
            case .review(let review):
                ToasttyReviewCardView(
                    card: card, review: review, actions: actions, row: row,
                    showsAll: showsAll, toggleShowsAll: toggle, copiesMessage: copiesMessage
                )
            case .stopped(let stopped):
                ToasttyStoppedCardView(
                    card: card, stopped: stopped, actions: actions, row: row,
                    showsAll: showsAll, toggleShowsAll: toggle, copiesMessage: copiesMessage
                )
            case .released(let released):
                ToasttyReleasedCardView(
                    card: card, released: released, row: row,
                    showsAll: showsAll, toggleShowsAll: toggle, copiesMessage: copiesMessage
                )
            case .question(let question):
                ToasttyQuestionCardView(
                    card: card, question: question, actions: actions, row: row,
                    selections: selections, key: key,
                    copiesMessage: endButtons?.copies == true
                )
            case .plain(let task):
                ToasttyPlainCardView(card: card, task: task)
            case .note, .closed:
                EmptyView()
            }
        }
        .overlay {
            // The chat scrolled to this card.
            if selections.markedCard == key, opened == nil {
                RoundedRectangle(cornerRadius: ConversationDesignTokens.cardCornerRadius + 1.5, style: .continuous)
                    .stroke(ConversationDesignTokens.amber.opacity(0.75), lineWidth: 3)
                    .padding(-1.5)
                    .allowsHitTesting(false)
                    .transition(.opacity)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("toastty-card-\(card.id)")
    }

    private func toggle() {
        if selections.cardsShowingAll.remove(key) == nil { selections.cardsShowingAll.insert(key) }
    }
}

/// The message's Copy and Reply under a card or a box of lines.
private struct ToasttyMessageCardEndButtonRow: View {
    let endButtons: ToasttyMessageCardEndButtons
    let row: ToasttyOfferRow
    @Environment(\.toasttyMessageReply) private var messageReply

    var body: some View {
        HStack(spacing: 2) {
            if endButtons.copies {
                ToasttyMessageCopyButton(text: row.text, rowID: row.rowID)
            }
            if endButtons.replies {
                ToasttyMessageReplyIconButton(rowID: row.rowID) {
                    messageReply?.reply(ToasttyMessageReplyRequest(rowID: row.rowID, text: row.text, timestamp: row.timestamp))
                }
            }
        }
    }
}

// MARK: - Sizes

enum CardMetrics {
    #if os(macOS)
    static let detailStyle: Font.TextStyle = .callout
    static let labelStyle: Font.TextStyle = .caption
    static let buttonHeight: CGFloat = 26
    #else
    static let detailStyle: Font.TextStyle = .subheadline
    static let labelStyle: Font.TextStyle = .footnote
    static let buttonHeight: CGFloat = 34
    #endif
    static let badgeSize: CGFloat = 18
}

// MARK: - A card with a band

/// A card's frame: a band in the kind's color with the kind's badge and
/// label, the task's chip and `details`, and under it the neutral body with
/// the buttons at its end. A card that its row opened above the message field
/// (`toasttyOpenedCard`) has no outline, and only its text scrolls.
struct ToasttyMessageCardFrame<Details: View, Content: View, Buttons: View>: View {
    let card: CoordinatorMessageCard
    let task: RemoteTaskSummary
    let tone: ToasttyMessageCardTone
    /// The badge's symbol.
    let symbol: String
    /// The kind, as the band names it, such as "Review".
    let label: String
    let details: Details
    let content: Content
    let buttons: Buttons
    @Environment(\.toasttyOpenedCard) private var opened

    init(
        card: CoordinatorMessageCard,
        task: RemoteTaskSummary,
        tone: ToasttyMessageCardTone,
        symbol: String,
        label: String,
        @ViewBuilder details: () -> Details,
        @ViewBuilder content: () -> Content,
        @ViewBuilder buttons: () -> Buttons
    ) {
        self.card = card
        self.task = task
        self.tone = tone
        self.symbol = symbol
        self.label = label
        self.details = details()
        self.content = content()
        self.buttons = buttons()
    }

    var body: some View {
        if let opened {
            openedCard(opened)
        } else {
            VStack(alignment: .leading, spacing: 0) {
                band
                VStack(alignment: .leading, spacing: 10) {
                    content
                    buttons
                }
                .padding(.horizontal, 12)
                .padding(.top, 11)
                .padding(.bottom, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(ConversationDesignTokens.raisedSurface)
            .clipShape(RoundedRectangle(cornerRadius: ConversationDesignTokens.cardCornerRadius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: ConversationDesignTokens.cardCornerRadius, style: .continuous)
                    .stroke(tone.outline, lineWidth: 1)
            }
        }
    }

    private func openedCard(_ opened: ToasttyOpenedCard) -> some View {
        ToasttyCappedColumnLayout(maximumHeight: opened.maximumHeight, flexibleIndex: 1) {
            band
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 10) {
                    content
                }
                .padding(.horizontal, ToasttyWaitingCardMetrics.sidePadding)
                .padding(.top, 11)
                .padding(.bottom, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollIndicators(.automatic)
            .scrollBounceBehavior(.basedOnSize)
            VStack(alignment: .leading, spacing: 10) {
                buttons
            }
            .padding(.horizontal, ToasttyWaitingCardMetrics.sidePadding)
            .padding(.top, 4)
            .padding(.bottom, 11)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(ConversationDesignTokens.raisedSurface)
    }

    private var band: some View {
        // The band's parts wrap as the card narrows: on one line, then the
        // details under the task, then the task under the kind.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                kindLabel
                taskChip
                detailLine
                Spacer(minLength: 0)
            }
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    kindLabel
                    taskChip
                }
                detailLine
            }
            VStack(alignment: .leading, spacing: 5) {
                kindLabel
                taskChip
                detailColumn
            }
        }
        .padding(.horizontal, opened == nil ? 11 : ToasttyWaitingCardMetrics.sidePadding)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tone.bandSurface)
        .overlay(alignment: .bottom) {
            Rectangle().fill(tone.bandDivider).frame(height: 1)
        }
    }

    private var kindLabel: some View {
        HStack(spacing: 7) {
            Image(systemName: symbol)
                .conversationFont(size: 9, weight: .bold)
                .foregroundStyle(ConversationDesignTokens.inkOnAmber)
                .frame(width: CardMetrics.badgeSize, height: CardMetrics.badgeSize)
                .background(tone.color, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                .accessibilityHidden(true)
            Text(label.uppercased())
                .conversationFont(CardMetrics.labelStyle, weight: .semibold, monospaced: true)
                .foregroundStyle(tone.labelColor)
                .fixedSize()
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(label)
    }

    private var taskChip: some View {
        ToasttyMessageCardTaskChip(task: task, cardID: card.id)
    }

    private var detailLine: some View {
        HStack(spacing: 10) {
            details
        }
        .conversationFont(CardMetrics.detailStyle)
        .lineLimit(1)
        .fixedSize()
    }

    /// The details one under the other, each wrapping to the band's width:
    /// the band's last layout, for the narrowest card.
    private var detailColumn: some View {
        VStack(alignment: .leading, spacing: 2) {
            details
        }
        .conversationFont(CardMetrics.detailStyle)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// A card's buttons: the task's own button in amber, when the card has
/// one, then Reply, and the message's Copy in the card's corner.
struct ToasttyMessageCardButtons<Primary: View>: View {
    let card: CoordinatorMessageCard
    let row: ToasttyOfferRow
    /// Copy for the whole message, in the card's lower-right corner.
    let copiesMessage: Bool
    let hasPrimary: Bool
    /// What Reply quotes. `nil` quotes the whole message.
    let replyQuote: String?
    /// Runs the card's Archive Task…, after Reply, on a card with no main
    /// button (`ToasttyMessageCards.replyCardArchive`).
    let archive: (() -> Void)?
    let primary: Primary
    @Environment(\.toasttyMessageReply) private var messageReply
    @Environment(\.toasttyOpenedCard) private var opened

    init(
        card: CoordinatorMessageCard, row: ToasttyOfferRow, copiesMessage: Bool, hasPrimary: Bool,
        replyQuote: String? = nil, archive: (() -> Void)? = nil, @ViewBuilder primary: () -> Primary
    ) {
        self.card = card
        self.row = row
        self.copiesMessage = copiesMessage
        self.hasPrimary = hasPrimary
        self.replyQuote = replyQuote
        self.archive = archive
        self.primary = primary()
    }

    var body: some View {
        if hasPrimary || archive != nil || messageReply != nil || copiesMessage || opened != nil {
            HStack(alignment: .bottom, spacing: 8) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { buttonRow }
                    VStack(alignment: .leading, spacing: 6) { buttonRow }
                }
                Spacer(minLength: 0)
                if let showInChat = opened?.showInChat {
                    ToasttyShowCardInChatButton(cardID: card.id, action: showInChat)
                }
                if copiesMessage {
                    ToasttyMessageCopyButton(text: row.text, rowID: row.rowID, alignment: .trailing)
                        .frame(height: CardMetrics.buttonHeight)
                }
            }
        }
    }

    @ViewBuilder
    private var buttonRow: some View {
        if let ending = opened?.ending {
            ToasttyAnsweredCardBadge(text: ending)
        } else {
            answerButtons
        }
    }

    @ViewBuilder
    private var answerButtons: some View {
        if hasPrimary {
            primary
        }
        if let messageReply {
            ToasttyMessageCardButton(title: "Reply", systemImage: "arrowshape.turn.up.left", style: .secondary) {
                messageReply.reply(
                    ToasttyMessageReplyRequest(rowID: row.rowID, text: replyQuote ?? row.text, timestamp: row.timestamp)
                )
            }
            .help("Reply to this message")
            .accessibilityIdentifier("toastty-card-\(card.id)-reply")
        }
        if let archive {
            // Not amber: amber marks the step that takes the task forward.
            // The host asks the archive's own question first.
            ToasttyMessageCardButton(
                title: ToasttyMessageCards.archiveTaskTitle, systemImage: "archivebox", style: .secondary, action: archive
            )
            .help("Archive the task. Toastty asks first.")
            .accessibilityIdentifier("toastty-card-\(card.id)-archive-task")
        }
    }
}

// MARK: - Review

private struct ToasttyReviewCardView: View {
    let card: CoordinatorMessageCard
    let review: ToasttyReviewCard
    let actions: ToasttyMessageCardActions
    let row: ToasttyOfferRow
    let showsAll: Bool
    let toggleShowsAll: () -> Void
    let copiesMessage: Bool

    private let tone = ToasttyMessageCardTone.review

    var body: some View {
        ToasttyMessageCardFrame(card: card, task: review.task, tone: tone, symbol: "diamond", label: "Review") {
            details
        } content: {
            ToasttyMessageCardText(cardID: card.id, text: card.text, showsAll: showsAll, toggle: toggleShowsAll, tone: tone)
            ToasttyMessageCardShortcuts(card: card, task: review.task, row: row)
        } buttons: {
            ToasttyMessageCardButtons(
                card: card, row: row, copiesMessage: copiesMessage, hasPrimary: review.buttonTitle != nil,
                replyQuote: ToasttyMessageCards.replyQuote(for: card, task: review.task, messageText: row.text),
                archive: review.archive.map { item in { actions.run(item, review.task, card) } }
            ) {
                if let title = review.buttonTitle {
                    // One button for the merge before and while it runs, so
                    // that it stays in its place.
                    ToasttyMessageCardButton(title: title, style: review.action == nil ? .busy : .primary) {
                        guard let action = review.action else { return }
                        actions.run(action, review.task, card)
                    }
                    .disabled(review.action == nil)
                    .accessibilityIdentifier("toastty-card-\(card.id)-\(review.action?.action == .markDone ? "complete" : "merge")")
                }
            }
        }
    }

    @ViewBuilder
    private var details: some View {
        if let pullRequest = review.pullRequest {
            Text("PR #\(pullRequest.number)")
                .foregroundStyle(tone.detailColor)
        } else {
            Text("No pull request")
                .foregroundStyle(tone.detailColor)
                .accessibilityIdentifier("toastty-card-\(card.id)-no-pull-request")
        }
        if let checks = review.checks {
            checksMark(checks)
        }
        if let status = review.status {
            Text(status)
                .foregroundStyle(ConversationDesignTokens.amberText)
                .accessibilityIdentifier("toastty-card-\(card.id)-status")
        }
    }

    private func checksMark(_ checks: RemoteTaskPullRequestChecks) -> some View {
        let text: String, color: Color, spoken: String
        switch checks {
        case .passing: (text, color, spoken) = ("✓ checks", ConversationDesignTokens.green, "Checks pass")
        case .running: (text, color, spoken) = ("checks running", tone.detailColor, "Checks running")
        case .failing: (text, color, spoken) = ("✗ checks", ConversationDesignTokens.red, "Checks failing")
        }
        return Text(text)
            .foregroundStyle(color)
            .accessibilityLabel(spoken)
    }
}

// MARK: - Stopped

/// A task that stopped: why, the coordinator's text, and the task's own
/// action for the stop, or Show Terminal for a stop that waits there.
private struct ToasttyStoppedCardView: View {
    let card: CoordinatorMessageCard
    let stopped: ToasttyStoppedCard
    let actions: ToasttyMessageCardActions
    let row: ToasttyOfferRow
    let showsAll: Bool
    let toggleShowsAll: () -> Void
    let copiesMessage: Bool
    @Environment(\.openURL) private var openURL

    private let tone = ToasttyMessageCardTone.stopped

    var body: some View {
        ToasttyMessageCardFrame(card: card, task: stopped.task, tone: tone, symbol: "exclamationmark", label: "Stopped") {
            Text(stopped.reason)
                .foregroundStyle(tone.detailColor)
                .accessibilityIdentifier("toastty-card-\(card.id)-stop-reason")
        } content: {
            ToasttyMessageCardText(cardID: card.id, text: card.text, showsAll: showsAll, toggle: toggleShowsAll, tone: tone)
            if let hint = stopped.hint {
                Text(hint)
                    .conversationFont(CardMetrics.detailStyle)
                    .foregroundStyle(ConversationDesignTokens.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("toastty-card-\(card.id)-hint")
            }
        } buttons: {
            ToasttyMessageCardButtons(
                card: card, row: row, copiesMessage: copiesMessage,
                hasPrimary: stopped.action != nil || stopped.showsTerminal,
                replyQuote: ToasttyMessageCards.replyQuote(for: card, task: stopped.task, messageText: row.text),
                archive: stopped.archive.map { item in { actions.run(item, stopped.task, card) } }
            ) {
                if let action = stopped.action {
                    ToasttyMessageCardButton(title: action.title, style: .primary) {
                        actions.run(action, stopped.task, card)
                    }
                    .accessibilityIdentifier("toastty-card-\(card.id)-\(Self.identifier(action.action))")
                } else if stopped.showsTerminal {
                    // The task's space, with the terminal that waits focused
                    // when the host can show it; else what a click on the
                    // task's chip opens.
                    ToasttyMessageCardButton(title: "Show Terminal", systemImage: "terminal", style: .primary) {
                        if let showTerminal = actions.showTerminal {
                            showTerminal(stopped.task)
                        } else {
                            openURL(CoordinatorTaskLink.url(taskID: stopped.task.id))
                        }
                    }
                    .help("Open the task's space, where its terminal waits")
                    .accessibilityIdentifier("toastty-card-\(card.id)-terminal")
                }
            }
        }
    }

    private static func identifier(_ action: RemoteTaskAction) -> String {
        switch action {
        case .retry: "retry"
        case .cleanUp: "clean-up"
        case .archive: "archive"
        default: action.rawValue
        }
    }
}

// MARK: - Released

/// A release task's release: the tags that its record holds, and the
/// coordinator's text.
private struct ToasttyReleasedCardView: View {
    let card: CoordinatorMessageCard
    let released: ToasttyReleasedCard
    let row: ToasttyOfferRow
    let showsAll: Bool
    let toggleShowsAll: () -> Void
    let copiesMessage: Bool

    private let tone = ToasttyMessageCardTone.released

    var body: some View {
        ToasttyMessageCardFrame(
            card: card, task: released.task, tone: tone, symbol: "arrowtriangle.up.fill", label: "Released"
        ) {
            if released.tags.isEmpty == false {
                Text(released.tags.joined(separator: " · "))
                    .foregroundStyle(tone.detailColor)
                    .accessibilityLabel("Tags: " + released.tags.joined(separator: ", "))
                    .accessibilityIdentifier("toastty-card-\(card.id)-tags")
            }
        } content: {
            ToasttyMessageCardText(cardID: card.id, text: card.text, showsAll: showsAll, toggle: toggleShowsAll, tone: tone)
            ToasttyMessageCardShortcuts(card: card, task: released.task, row: row)
        } buttons: {
            ToasttyMessageCardButtons(card: card, row: row, copiesMessage: copiesMessage, hasPrimary: false) {
                EmptyView()
            }
        }
    }
}

// MARK: - One-line cards

/// One-line cards next to each other: notes and closed cards, in one quiet
/// box, with the message's Copy and Reply under it when the box ends the
/// message. Each line opens to the coordinator's text.
struct ToasttyMessageCardRowsView: View {
    let rows: [ToasttyShownCard]
    let row: ToasttyOfferRow
    var endButtons: ToasttyMessageCardEndButtons?
    @Environment(ToasttyOfferSelections.self) private var sharedSelections: ToasttyOfferSelections?
    @State private var ownSelections = ToasttyOfferSelections()

    private var selections: ToasttyOfferSelections { sharedSelections ?? ownSelections }

    var body: some View {
        VStack(alignment: .leading, spacing: ToasttyMessageCopyButtonMetrics.spacing) {
            VStack(alignment: .leading, spacing: 0) {
                if rows.count > 1 {
                    Text("\(rows.count) UPDATES")
                        .conversationFont(CardMetrics.labelStyle, weight: .semibold, monospaced: true)
                        .foregroundStyle(ConversationDesignTokens.mutedText)
                        .padding(.horizontal, 11)
                        .padding(.top, 7)
                        .accessibilityLabel("\(rows.count) updates")
                }
                ForEach(rows) { shown in
                    line(shown)
                        .overlay(alignment: .top) {
                            if shown.id != rows.first?.id {
                                Rectangle().fill(ConversationDesignTokens.border).frame(height: 1)
                            }
                        }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(ConversationDesignTokens.raisedSurface)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(ConversationDesignTokens.border, lineWidth: 1)
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("toastty-card-rows-\(rows.first?.id ?? "")")
            if let endButtons, endButtons.copies || endButtons.replies {
                ToasttyMessageCardEndButtonRow(endButtons: endButtons, row: row)
            }
        }
    }

    @ViewBuilder
    private func line(_ shown: ToasttyShownCard) -> some View {
        let key = ToasttyOfferSelections.CardKey(rowID: row.rowID, cardID: shown.card.id)
        let isOpen = selections.closedCardsShowingNote.contains(key)
        let toggle = {
            if selections.closedCardsShowingNote.remove(key) == nil { selections.closedCardsShowingNote.insert(key) }
        }
        Group {
            switch shown.presentation {
            case .closed(let closed):
                ToasttyClosedCardLine(card: shown.card, closed: closed, isOpen: isOpen, toggle: toggle)
            case .note(let note):
                ToasttyNoteLine(card: shown.card, note: note, isOpen: isOpen, toggle: toggle)
            case .review, .stopped, .released, .question, .plain:
                EmptyView()
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("toastty-card-\(shown.card.id)")
        .id(ToasttyMessageCardScrollID(rowID: row.rowID, cardID: shown.card.id))
    }
}

/// A line's frame: the icon, the line itself, the button that opens the
/// coordinator's text, and the text while it is open.
private struct ToasttyCardLine<Line: View, Opened: View>: View {
    let card: CoordinatorMessageCard
    let symbol: String
    let symbolColor: Color
    let isOpen: Bool
    let toggle: () -> Void
    let line: Line
    /// Shown above the text while the line is open.
    let opened: Opened

    init(
        card: CoordinatorMessageCard, symbol: String, symbolColor: Color, isOpen: Bool, toggle: @escaping () -> Void,
        @ViewBuilder line: () -> Line,
        @ViewBuilder opened: () -> Opened
    ) {
        self.card = card
        self.symbol = symbol
        self.symbolColor = symbolColor
        self.isOpen = isOpen
        self.toggle = toggle
        self.line = line()
        self.opened = opened()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: symbol)
                    .conversationFont(size: 10, weight: .bold)
                    .foregroundStyle(symbolColor)
                    .frame(width: 12)
                    .accessibilityHidden(true)
                line
                Spacer(minLength: 4)
                if card.text.isEmpty == false {
                    Button(action: toggle) {
                        Image(systemName: isOpen ? "chevron.down" : "chevron.right")
                            .conversationFont(size: 9, weight: .semibold)
                            .foregroundStyle(ConversationDesignTokens.mutedText)
                            .frame(width: 22, height: 18)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(isOpen ? "Hide the coordinator's note" : "Show the coordinator's note")
                    .accessibilityIdentifier("toastty-card-\(card.id)-toggle")
                }
            }
            if isOpen {
                VStack(alignment: .leading, spacing: 8) {
                    opened
                    ToasttyMessageCardText(cardID: card.id, text: card.text, tone: .review)
                }
                .padding(.leading, 20)
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension ToasttyCardLine where Opened == EmptyView {
    init(
        card: CoordinatorMessageCard, symbol: String, symbolColor: Color, isOpen: Bool, toggle: @escaping () -> Void,
        @ViewBuilder line: () -> Line
    ) {
        self.init(card: card, symbol: symbol, symbolColor: symbolColor, isOpen: isOpen, toggle: toggle, line: line) {
            EmptyView()
        }
    }
}

/// A card whose ask is over: "PR #506 merged · title", which opens to the
/// coordinator's text.
private struct ToasttyClosedCardLine: View {
    let card: CoordinatorMessageCard
    let closed: ToasttyClosedCard
    let isOpen: Bool
    let toggle: () -> Void

    var body: some View {
        ToasttyCardLine(card: card, symbol: symbol, symbolColor: symbolColor, isOpen: isOpen, toggle: toggle) {
            Text(closed.text)
                .conversationFont(CardMetrics.detailStyle)
                .foregroundStyle(ConversationDesignTokens.secondaryText)
                .fixedSize()
                .accessibilityIdentifier("toastty-card-\(card.id)-closed")
            Text("·")
                .conversationFont(CardMetrics.detailStyle)
                .foregroundStyle(ConversationDesignTokens.mutedText)
                .accessibilityHidden(true)
            ToasttyMessageCardTaskTitle(task: closed.task, cardID: card.id)
        }
    }

    private var symbol: String {
        closed.reason == .archived ? "archivebox" : "checkmark"
    }

    private var symbolColor: Color {
        switch closed.reason {
        case .merged, .done: ToasttyMessageCardTone.done.color
        case .archived, .resolved: ConversationDesignTokens.mutedText
        }
    }
}

/// A note: its first line, which opens to the whole text, and the task's
/// title when the text does not name the task.
private struct ToasttyNoteLine: View {
    let card: CoordinatorMessageCard
    let note: ToasttyNoteRow
    let isOpen: Bool
    let toggle: () -> Void

    var body: some View {
        let line = ToasttyNoteRow.line(of: card.text, task: note.task)
        ToasttyCardLine(card: card, symbol: symbol, symbolColor: symbolColor, isOpen: isOpen, toggle: toggle) {
            Button(action: toggle) {
                Text(line.text)
                    .conversationFont(CardMetrics.detailStyle)
                    .foregroundStyle(ConversationDesignTokens.secondaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(card.text.isEmpty)
            .accessibilityIdentifier("toastty-card-\(card.id)-note")
        } opened: {
            // The task's own way to it, when the text has no link to it.
            if line.namesTask == false {
                ToasttyMessageCardTaskChip(task: note.task, cardID: card.id)
            }
        }
    }

    private var symbol: String {
        switch note.icon {
        case .merged: "arrow.triangle.merge"
        case .done: "checkmark"
        case .archived: "archivebox"
        case .new: "plus"
        case .other: "arrow.right"
        }
    }

    private var symbolColor: Color {
        switch note.icon {
        case .merged, .done: ToasttyMessageCardTone.done.color
        case .archived, .new, .other: ConversationDesignTokens.mutedText
        }
    }
}

// MARK: - Plain

/// A card that cannot draw as its kind: a quiet box with the task, when the
/// host knows it, and the coordinator's text. It has no button, and no
/// color or label of a kind, so it cannot pass as a card that Toastty drew
/// from its own record.
private struct ToasttyPlainCardView: View {
    let card: CoordinatorMessageCard
    let task: RemoteTaskSummary?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let task {
                ToasttyMessageCardTaskChip(task: task, cardID: card.id)
            } else {
                Label("Task not found", systemImage: "questionmark.circle")
                    .conversationFont(CardMetrics.detailStyle)
                    .foregroundStyle(ConversationDesignTokens.mutedText)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Task not found")
                    .accessibilityIdentifier("toastty-card-\(card.id)-unknown-task")
            }
            if card.text.isEmpty == false {
                ToasttyMessageCardText(cardID: card.id, text: card.text, tone: .review)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ConversationDesignTokens.raisedSurface)
        .clipShape(RoundedRectangle(cornerRadius: ConversationDesignTokens.cardCornerRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: ConversationDesignTokens.cardCornerRadius, style: .continuous)
                .stroke(ConversationDesignTokens.border, lineWidth: 1)
        }
    }
}

// MARK: - Parts

/// The coordinator's words on a card: Markdown, with its links and task
/// chips. A text of several blocks shows its first block and "Show all". A
/// list at the start counts as one block, so that the short labeled lines
/// of the coordinator's card text all show.
struct ToasttyMessageCardText: View {
    let cardID: String
    let text: String
    var showsAll = true
    /// Shows all of a folded text, or folds it again. `nil` shows all of it,
    /// with no button.
    var toggle: (() -> Void)?
    let tone: ToasttyMessageCardTone

    var body: some View {
        if text.isEmpty == false {
            let blocks = ToasttyMarkdownText.blocks(text)
            let firstCount = Self.firstBlockCount(blocks)
            let folds = toggle != nil && blocks.count > firstCount && showsAll == false
            VStack(alignment: .leading, spacing: 8) {
                ToasttyMarkdownText(text: text, preparedBlocks: folds ? Array(blocks.prefix(firstCount)) : nil)
                    // A block of offers or cards inside a card stays text.
                    .environment(\.toasttyOfferRow, nil)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let toggle, blocks.count > firstCount {
                    Button(action: toggle) {
                        Text(showsAll ? "Show less" : "Show all")
                            .conversationFont(CardMetrics.detailStyle)
                            .foregroundStyle(tone.color)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("toastty-card-\(cardID)-show-all")
                }
            }
        }
    }

    /// How many blocks a folded text shows: its first block, or each item
    /// of the list that it starts with.
    static func firstBlockCount(_ blocks: [ToasttyMarkdownBlock]) -> Int {
        guard case .list? = blocks.first?.style else { return min(blocks.count, 1) }
        return blocks.prefix { block in
            if case .list = block.style { return true }
            return false
        }.count
    }
}

/// The task's chip, as the chat's text draws a link to it: its stage's dot
/// and its title. A click opens the task as a click on its link does. On
/// the Mac it lights up under the pointer and shows a chevron, since it is
/// the card's way to the task.
struct ToasttyMessageCardTaskChip: View {
    let task: RemoteTaskSummary
    let cardID: String
    @Environment(\.conversationLinkPresenter) private var linkPresenter
    @Environment(\.openURL) private var openURL
    @State private var isHovering = false

    /// The chip that the host draws for a link to the task.
    private var chip: ConversationLinkChip? {
        guard let presentation = linkPresenter?.presentation(CoordinatorTaskLink.url(taskID: task.id)),
              case .chip(let chip) = presentation else { return nil }
        return chip
    }

    var body: some View {
        let url = CoordinatorTaskLink.url(taskID: task.id)
        let chip = self.chip
        Button {
            openURL(url)
        } label: {
            HStack(spacing: 6) {
                Circle()
                    .fill(chip?.markColor.color ?? ConversationDesignTokens.mutedText)
                    .frame(width: 7, height: 7)
                Text(chip?.title ?? ConversationLinkChip.taskTitle(task.title))
                    .conversationFont(CardMetrics.detailStyle, weight: .medium)
                    .foregroundStyle(ConversationDesignTokens.primaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)
                #if os(macOS)
                // Its room is kept, so the band does not move under the
                // pointer.
                Image(systemName: "chevron.right")
                    .conversationFont(size: 8, weight: .bold)
                    .foregroundStyle(ConversationDesignTokens.mutedText)
                    .padding(.leading, -2)
                    .opacity(isHovering ? 1 : 0)
                    .accessibilityHidden(true)
                #endif
            }
            .padding(.leading, 6)
            .padding(.trailing, 8)
            .padding(.vertical, 2)
            .background(isHovering ? Color.white.opacity(0.13) : ConversationDesignTokens.chipSurface, in: Capsule())
            .overlay(Capsule().stroke(isHovering ? Color.white.opacity(0.28) : ConversationDesignTokens.chipBorder, lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        #if os(macOS)
        .onHover { isHovering = $0 }
        .help("Open the task")
        #endif
        .accessibilityLabel("Task: \(task.title)")
        .accessibilityIdentifier("toastty-card-\(cardID)-task")
    }
}

/// The task's title in a one-line card. A click opens the task.
struct ToasttyMessageCardTaskTitle: View {
    let task: RemoteTaskSummary
    let cardID: String
    @Environment(\.openURL) private var openURL

    var body: some View {
        Button {
            openURL(CoordinatorTaskLink.url(taskID: task.id))
        } label: {
            Text(ConversationLinkChip.taskTitle(task.title))
                .conversationFont(CardMetrics.detailStyle, weight: .semibold)
                .foregroundStyle(ConversationDesignTokens.primaryText)
                .lineLimit(1)
                .truncationMode(.tail)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Task: \(task.title)")
        .accessibilityIdentifier("toastty-card-\(cardID)-task")
    }
}

/// A card's button: the main one in the app's amber, the same one disabled
/// while what it started runs, or a bordered one.
struct ToasttyMessageCardButton: View {
    enum Style {
        case primary
        /// Disabled, with a title to read.
        case busy
        case secondary
    }

    let title: String
    var systemImage: String?
    let style: Style
    let action: () -> Void

    var body: some View {
        Group {
            if style == .busy {
                button.buttonStyle(ToasttyUndimmedButtonStyle())
            } else {
                button.buttonStyle(.plain)
            }
        }
        .fixedSize()
        .accessibilityLabel(title)
    }

    private var button: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .conversationFont(CardMetrics.labelStyle, weight: .semibold)
                        .accessibilityHidden(true)
                }
                Text(title)
                    .conversationFont(CardMetrics.detailStyle, weight: .semibold)
                    .lineLimit(1)
            }
            .foregroundStyle(foreground)
            .padding(.horizontal, 12)
            .frame(minHeight: CardMetrics.buttonHeight)
            .background(background, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay {
                if style == .secondary {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(Color.white.opacity(0.12), lineWidth: 1)
                }
            }
            .contentShape(Rectangle())
        }
    }

    private var foreground: Color {
        switch style {
        case .primary: ConversationDesignTokens.inkOnAmber
        case .busy: ConversationDesignTokens.amberText
        case .secondary: ConversationDesignTokens.primaryText
        }
    }

    private var background: Color {
        switch style {
        case .primary: ConversationDesignTokens.amber
        case .busy: ConversationDesignTokens.amber.opacity(0.18)
        case .secondary: Color.white.opacity(0.07)
        }
    }
}

/// Draws a disabled button's label as it is. The plain style dims it.
private struct ToasttyUndimmedButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
    }
}
