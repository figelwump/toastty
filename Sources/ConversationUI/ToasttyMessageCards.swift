import Foundation
import RemoteProtocol
import SwiftUI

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

extension ToasttyMessageCardTone {
    var color: Color { Color(red: red, green: green, blue: blue) }

    /// The kind's color with `amount` of `other` mixed in.
    func mixed(with other: Self, _ amount: Double) -> Color {
        blended(with: other, amount).color
    }

    var labelColor: Color { label.color }
    var detailColor: Color { detail.color }
    var bandSurface: Color { band.color }
    var outline: Color { color.opacity(0.55) }
    var bandDivider: Color { color.opacity(0.34) }
}

// MARK: - The cards of one block

private extension ToasttyMessageCards {
    /// SwiftUI compares the value at the environment key path. A block
    /// needs only the records of its own cards, even when one disappears.
    subscript(taskIDs ids: [UUID]) -> Self {
        var result = self
        result.tasks = [:]
        for id in ids { result.tasks[id] = tasks[id] }
        return result
    }
}

/// The cards of one block, one under the other. One-line cards next to each
/// other share one box.
struct ToasttyMessageCardGroupView: View {
    let group: CoordinatorMessageCardGroup
    /// The block is the message's last: its last card holds the message's
    /// Copy and Reply, when the row gives them (`ToasttyOfferRow.endButtons`).
    var endsMessage = false
    @Environment private var cards: ToasttyMessageCards?
    @Environment(\.toasttyOfferRow) private var row

    init(group: CoordinatorMessageCardGroup, endsMessage: Bool) {
        self.group = group
        self.endsMessage = endsMessage
        let ids = group.cards.map(\.taskID)
        _cards = Environment(\.toasttyMessageCards?[taskIDs: ids])
    }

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
            // Scratchpad shortcuts inside the block read the same scope.
            .environment(\.toasttyMessageCards, cards)
        }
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
        .animation(selections.markedCard == key ? nil : .easeOut(duration: 0.95), value: selections.markedCard == key)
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
            let firstCount = ToasttyMessageCardTextFold.firstBlockCount(blocks)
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
