import Foundation
import RemoteProtocol
import SwiftUI

// MARK: - What the host knows

/// What the host does with a click on a card. The actions are not compared:
/// they are the same for the life of one chat.
public struct ToasttyMessageCardActions: Sendable {
    /// Runs the card's main button, `item` (`ToasttyMessageCards.mainAction`),
    /// as the task's own control does: Merge or Complete Task. `task` is the
    /// task as the card showed it: the host reads the task's record again
    /// and runs nothing when the record no longer offers that action, or
    /// when its pull request is another one.
    public var run: @MainActor (_ item: RemoteTaskActionItem, _ task: RemoteTaskSummary) -> Void
    /// Shows the task's agent terminal, for a stopped card whose task waits
    /// there. `nil` on a device that has no terminal to show: the card then
    /// says where to answer.
    public var openTerminal: (@MainActor (_ task: RemoteTaskSummary) -> Void)?

    public init(
        run: @escaping @MainActor (_ item: RemoteTaskActionItem, _ task: RemoteTaskSummary) -> Void,
        openTerminal: (@MainActor (_ task: RemoteTaskSummary) -> Void)? = nil
    ) {
        self.run = run
        self.openTerminal = openTerminal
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
    /// Whether this device may run a task's merge now: the Mac always, a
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
    /// The card's ask is over: the pull request merged, or the task is
    /// done or archived. The card is one line, so that color in the chat
    /// means that something waits.
    case closed(ToasttyClosedCard)
    /// A card that cannot draw as its kind: its task is not one that the
    /// host knows, or its kind is not one that this build knows. It shows
    /// the coordinator's text, the task when the host knows it, and no
    /// button.
    case plain(task: RemoteTaskSummary?)

    /// A stopped task, with the fix that its record offers now.
    case stopped(ToasttyStoppedCard)
    /// A release task and the tags that its record holds.
    case released(ToasttyReleasedCard)
    /// One line that tells. `task` is `nil` when the host does not know it.
    case note(ToasttyNoteRow)

    static func make(
        _ card: CoordinatorMessageCard,
        task: RemoteTaskSummary?,
        canActOnTasks: Bool,
        canOpenTerminal: Bool = false
    ) -> Self {
        // A task space that Toastty only watches has no record: it is not
        // a task.
        guard let task, task.hasRecord, task.id == card.taskID else {
            return card.kind == .note ? .note(ToasttyNoteRow(task: nil)) : .plain(task: nil)
        }
        switch card.kind {
        case .review?:
            if let closed = ToasttyClosedCard(task: task) { return .closed(closed) }
            return .review(ToasttyReviewCard(task: task, canActOnTasks: canActOnTasks))
        case .stopped?:
            return ToasttyStoppedCard.presentation(task: task, canActOnTasks: canActOnTasks, canOpenTerminal: canOpenTerminal)
        case .released?:
            return ToasttyReleasedCard(task: task).map(Self.released) ?? .plain(task: task)
        case .note?:
            return .note(ToasttyNoteRow(task: task))
        case nil:
            return .plain(task: task)
        }
    }

    /// Whether the card asks the user for something that the task's record
    /// still waits for: the waiting count above the message field counts
    /// it. A review counts while the task waits for review, and a stopped
    /// card while its task is stopped. A closed card, a note, a release and
    /// a plain card ask for nothing.
    var waitsForUser: Bool {
        switch self {
        case .review(let review): review.task.group == .needsYou && review.task.mark == .review
        case .stopped: true
        case .closed, .plain, .released, .note: false
        }
    }
}

/// A review card while it waits: the task's pull request, its state, and
/// the action that the task's own control offers now.
struct ToasttyReviewCard: Equatable {
    var task: RemoteTaskSummary
    /// The task's pull request, if it has one.
    var pullRequest: RemoteTaskPullRequest? { task.pullRequest }
    /// What holds the merge or what it does now, as the task's Merge
    /// control says it, such as "Checks failing" or "Merging PR #506…".
    var status: String?
    /// The checks of the pull request, when the status does not already
    /// say them.
    var checks: RemoteTaskPullRequestChecks?
    /// The task control's one-click action now: Merge, or Complete Task
    /// for a task with no pull request. Absent while GitHub reports a
    /// blocker, while a merge runs, and on a device that may not act on
    /// tasks.
    var action: RemoteTaskActionItem?

    init(task: RemoteTaskSummary, canActOnTasks: Bool) {
        self.task = task
        let control = task.mergeControl
        switch control?.kind {
        case .openPullRequest?:
            status = control?.detail
        case .merging?, .cleanupStopped?:
            status = control?.title
        case .merge?, .completeTask?, .done?, .archive?, nil:
            status = nil
        }
        switch task.pullRequest?.state {
        case .closed?: status = "Closed"
        case .draft?: status = status ?? "Draft"
        case .open?, .merged?, nil: break
        }
        // A blocker that names the checks says what their mark would say.
        let checks = task.pullRequest?.state == .closed ? nil : task.pullRequest?.checks
        let statusSaysChecks = switch checks {
        case .failing?: status == Self.checksFailingBlocker
        case .running?: status == Self.checksRunningBlocker
        case .passing?, nil: false
        }
        self.checks = statusSaysChecks ? nil : checks
        action = canActOnTasks ? ToasttyMessageCards.mainAction(for: task) : nil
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
}

/// The one line of a card whose ask is over.
struct ToasttyClosedCard: Equatable {
    enum Reason: Equatable {
        case merged
        case done
        case archived
        /// A stopped card's task is no longer stopped and not finished.
        case goesOn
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

    /// "PR #506 merged", "Done" or "Archived".
    var text: String {
        switch reason {
        case .merged: task.pullRequest.map { "PR #\($0.number) merged" } ?? "Merged"
        case .done: "Done"
        case .archived: "Archived"
        case .goesOn: "No longer stopped"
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

/// The cards of one block, one under the other.
struct ToasttyMessageCardGroupView: View {
    let group: CoordinatorMessageCardGroup
    /// The block is the message's last: its last card holds the message's
    /// Copy and Reply, when the row gives them (`ToasttyOfferRow.endButtons`).
    var endsMessage = false
    @Environment(\.toasttyMessageCards) private var cards
    @Environment(\.toasttyOfferRow) private var row

    var body: some View {
        if let cards, let row {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(ToasttyMessageCardSegment.segments(group.cards)) { segment in
                    let endButtons = endsMessage && segment.cards.last?.id == group.cards.last?.id ? row.endButtons : nil
                    switch segment {
                    case .card(let card):
                        ToasttyMessageCardView(
                            card: card,
                            presentation: .make(
                                card,
                                task: cards.tasks[card.taskID],
                                canActOnTasks: cards.canActOnTasks,
                                canOpenTerminal: cards.actions.openTerminal != nil
                            ),
                            actions: cards.actions,
                            row: row,
                            endButtons: endButtons
                        )
                    case .notes(let notes):
                        ToasttyNoteRowsView(notes: notes, tasks: cards.tasks, row: row, endButtons: endButtons)
                    }
                }
            }
        }
    }
}

/// One card.
struct ToasttyMessageCardView: View {
    let card: CoordinatorMessageCard
    let presentation: ToasttyMessageCardPresentation
    let actions: ToasttyMessageCardActions
    let row: ToasttyOfferRow
    /// The message's Copy and Reply, on the message's last card. A review
    /// card has its own Reply button and puts Copy in its corner; a closed
    /// or plain card has the message's buttons under it.
    var endButtons: ToasttyMessageCardEndButtons?
    @Environment(ToasttyOfferSelections.self) private var sharedSelections: ToasttyOfferSelections?
    @Environment(\.toasttyMessageReply) private var messageReply
    @State private var ownSelections = ToasttyOfferSelections()

    private var selections: ToasttyOfferSelections { sharedSelections ?? ownSelections }
    private var key: ToasttyOfferSelections.CardKey { .init(rowID: row.rowID, cardID: card.id) }

    var body: some View {
        VStack(alignment: .leading, spacing: ToasttyMessageCopyButtonMetrics.spacing) {
            cardBody
            if let endButtons = buttonsUnderCard {
                HStack(spacing: 2) {
                    if endButtons.copies {
                        ToasttyMessageCopyButton(text: row.text, rowID: row.rowID)
                    }
                    if endButtons.replies {
                        ToasttyMessageReplyIconButton(rowID: row.rowID, reply: reply)
                    }
                }
            }
        }
    }

    /// The message's buttons under a closed or plain card. A review card
    /// holds them itself.
    private var buttonsUnderCard: ToasttyMessageCardEndButtons? {
        guard let endButtons, endButtons.copies || endButtons.replies else { return nil }
        switch presentation {
        case .review, .stopped: return nil
        case .closed, .plain, .released, .note: return endButtons
        }
    }

    private func reply() {
        messageReply?.reply(ToasttyMessageReplyRequest(rowID: row.rowID, text: row.text, timestamp: row.timestamp))
    }

    private var cardBody: some View {
        Group {
            switch presentation {
            case .review(let review):
                ToasttyReviewCardView(
                    card: card, review: review, actions: actions, row: row,
                    showsAll: selections.cardsShowingAll.contains(key),
                    toggleShowsAll: toggle,
                    copiesMessage: endButtons?.copies == true
                )
            case .closed(let closed):
                ToasttyClosedCardView(
                    card: card, closed: closed,
                    isOpen: selections.closedCardsShowingNote.contains(key),
                    toggle: {
                        if selections.closedCardsShowingNote.remove(key) == nil { selections.closedCardsShowingNote.insert(key) }
                    }
                )
            case .plain(let task):
                ToasttyPlainCardView(card: card, task: task)
            case .stopped(let stopped):
                ToasttyStoppedCardView(
                    card: card, stopped: stopped, actions: actions, row: row,
                    copiesMessage: endButtons?.copies == true
                )
            case .released(let released):
                ToasttyReleasedCardView(card: card, released: released)
            case .note(let note):
                // A note alone in its block, as `ToasttyMessageCardGroupView`
                // draws a run of them.
                ToasttyNoteRowsView(notes: [card], tasks: note.task.map { [$0.id: $0] } ?? [:], row: row)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("toastty-card-\(card.id)")
    }

    private func toggle() {
        if selections.cardsShowingAll.remove(key) == nil { selections.cardsShowingAll.insert(key) }
    }
}

// MARK: - Sizes

enum CardMetrics {
    #if os(macOS)
    static let detailStyle: Font.TextStyle = .callout
    static let labelStyle: Font.TextStyle = .caption
    /// A release's tag on its tile.
    static let tileStyle: Font.TextStyle = .body
    static let buttonHeight: CGFloat = 26
    #else
    static let detailStyle: Font.TextStyle = .subheadline
    static let labelStyle: Font.TextStyle = .footnote
    static let tileStyle: Font.TextStyle = .callout
    static let buttonHeight: CGFloat = 34
    #endif
    static let badgeSize: CGFloat = 18
}

// MARK: - Review

private struct ToasttyReviewCardView: View {
    let card: CoordinatorMessageCard
    let review: ToasttyReviewCard
    let actions: ToasttyMessageCardActions
    let row: ToasttyOfferRow
    let showsAll: Bool
    let toggleShowsAll: () -> Void
    /// Copy for the whole message, in the card's lower-right corner.
    let copiesMessage: Bool
    @Environment(\.toasttyMessageReply) private var messageReply

    private let tone = ToasttyMessageCardTone.review

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            band
            VStack(alignment: .leading, spacing: 10) {
                ToasttyMessageCardText(cardID: card.id, text: card.text, showsAll: showsAll, toggle: toggleShowsAll, tone: tone)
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

    // MARK: Band

    private var band: some View {
        // The band's parts wrap as the card narrows: on one line, then the
        // pull request's line under the task, then the task under the kind.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                kindLabel
                taskChip
                details
                Spacer(minLength: 0)
            }
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    kindLabel
                    taskChip
                }
                details
            }
            VStack(alignment: .leading, spacing: 5) {
                kindLabel
                taskChip
                details
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tone.bandSurface)
        .overlay(alignment: .bottom) {
            Rectangle().fill(tone.bandDivider).frame(height: 1)
        }
    }

    private var kindLabel: some View {
        HStack(spacing: 7) {
            Image(systemName: "diamond")
                .conversationFont(size: 9, weight: .bold)
                .foregroundStyle(ConversationDesignTokens.inkOnAmber)
                .frame(width: CardMetrics.badgeSize, height: CardMetrics.badgeSize)
                .background(tone.color, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                .accessibilityHidden(true)
            Text("REVIEW")
                .conversationFont(CardMetrics.labelStyle, weight: .semibold, monospaced: true)
                .foregroundStyle(tone.labelColor)
                .fixedSize()
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Review")
    }

    private var taskChip: some View {
        ToasttyMessageCardTaskChip(task: review.task, cardID: card.id)
    }

    private var details: some View {
        HStack(spacing: 10) {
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
        .conversationFont(CardMetrics.detailStyle)
        .lineLimit(1)
        .fixedSize()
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

    // MARK: Buttons

    /// The task's action and Reply, and the message's Copy in the corner.
    @ViewBuilder
    private var buttons: some View {
        if review.action != nil || messageReply != nil || copiesMessage {
            HStack(alignment: .bottom, spacing: 8) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { buttonRow }
                    VStack(alignment: .leading, spacing: 6) { buttonRow }
                }
                Spacer(minLength: 0)
                if copiesMessage {
                    ToasttyMessageCopyButton(text: row.text, rowID: row.rowID, alignment: .trailing)
                        .frame(height: CardMetrics.buttonHeight)
                }
            }
        }
    }

    @ViewBuilder
    private var buttonRow: some View {
        if let action = review.action {
            ToasttyMessageCardButton(title: action.title, style: .primary) {
                actions.run(action, review.task)
            }
            .accessibilityIdentifier("toastty-card-\(card.id)-\(action.action == .markDone ? "complete" : "merge")")
        }
        if let messageReply {
            ToasttyMessageCardButton(title: "Reply", systemImage: "arrowshape.turn.up.left", style: .secondary) {
                messageReply.reply(ToasttyMessageReplyRequest(rowID: row.rowID, text: row.text, timestamp: row.timestamp))
            }
            .help("Reply to this message")
            .accessibilityIdentifier("toastty-card-\(card.id)-reply")
        }
    }
}

// MARK: - Closed

/// A card whose ask is over: one quiet line, which opens to the
/// coordinator's text.
struct ToasttyClosedCardView: View {
    let card: CoordinatorMessageCard
    let closed: ToasttyClosedCard
    let isOpen: Bool
    let toggle: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: closed.reason == .archived ? "archivebox" : "checkmark")
                    .conversationFont(size: 10, weight: .bold)
                    .foregroundStyle(closed.reason == .archived ? ConversationDesignTokens.mutedText : ConversationDesignTokens.green)
                    .accessibilityHidden(true)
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
                ToasttyMessageCardText(cardID: card.id, text: card.text, tone: .review)
                    .padding(.leading, 18)
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ConversationDesignTokens.raisedSurface)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(ConversationDesignTokens.border, lineWidth: 1)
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
/// chips. A text of several blocks shows its first block and "Show all".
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
            let folds = toggle != nil && blocks.count > 1 && showsAll == false
            VStack(alignment: .leading, spacing: 8) {
                ToasttyMarkdownText(text: text, preparedBlocks: folds ? Array(blocks.prefix(1)) : nil)
                    // A block of offers or cards inside a card stays text.
                    .environment(\.toasttyOfferRow, nil)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let toggle, blocks.count > 1 {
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

/// The task's title in a closed card's line. A click opens the task.
private struct ToasttyMessageCardTaskTitle: View {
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

/// A card's button: the main one in the app's amber, or a bordered one.
struct ToasttyMessageCardButton: View {
    enum Style {
        case primary
        case secondary
    }

    let title: String
    var systemImage: String?
    let style: Style
    let action: () -> Void

    var body: some View {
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
        .buttonStyle(.plain)
        .fixedSize()
        .accessibilityLabel(title)
    }

    private var foreground: Color {
        switch style {
        case .primary: ConversationDesignTokens.inkOnAmber
        case .secondary: ConversationDesignTokens.primaryText
        }
    }

    private var background: Color {
        switch style {
        case .primary: ConversationDesignTokens.amber
        case .secondary: Color.white.opacity(0.07)
        }
    }
}
