import Foundation
import RemoteProtocol
import SwiftUI

// The coordinator's notes, stopped cards and released cards. As with the
// review card, the block names the task, the kind and the text, and the
// task's record decides everything else: the icon and its color, the stop's
// reason, the fix that a button runs, and the tags of a release.

// MARK: - Layout of a block

/// A block's cards as the chat lays them out: each card on its own, and
/// notes that follow each other in one box.
enum ToasttyMessageCardSegment: Identifiable {
    case card(CoordinatorMessageCard)
    case notes([CoordinatorMessageCard])

    /// The first card's ID, which is unique in its block.
    var id: String { cards.first?.id ?? "" }

    var cards: [CoordinatorMessageCard] {
        switch self {
        case .card(let card): [card]
        case .notes(let notes): notes
        }
    }

    static func segments(_ cards: [CoordinatorMessageCard]) -> [Self] {
        var segments: [Self] = []
        for card in cards {
            guard card.kind == .note else {
                segments.append(.card(card))
                continue
            }
            if case .notes(let notes)? = segments.last {
                segments[segments.count - 1] = .notes(notes + [card])
            } else {
                segments.append(.notes([card]))
            }
        }
        return segments
    }
}

// MARK: - Colors

extension ToasttyMessageCardTone {
    /// A stopped or failed task: the Mac's error mark.
    static let stopped = Self(red: 229 / 255, green: 92 / 255, blue: 92 / 255)
    /// To ship and released: the Mac's To ship mark.
    static let released = Self(red: 185 / 255, green: 140 / 255, blue: 224 / 255)
}

// MARK: - What the cards show

extension ToasttyClosedCard {
    init(task: RemoteTaskSummary, reason: Reason) {
        self.task = task
        self.reason = reason
    }
}

/// A stopped card while its task is stopped: why, and the fix that the
/// task's record offers now.
struct ToasttyStoppedCard: Equatable {
    enum Fix: Equatable {
        /// Retry or Clean Up, as the task's record offers it.
        case task(RemoteTaskActionItem)
        /// The task's agent waits in its terminal, which this device shows.
        case openTerminal
    }

    var task: RemoteTaskSummary
    var stop: RemoteTaskStop
    var fix: Fix?

    /// The card for `task` as its record is now. A task that is no longer
    /// stopped closes the card to one line: "Done" or "Archived" when the
    /// task finished, and "No longer stopped" otherwise. A stop says
    /// nothing about a merge, so the line never says that one happened.
    static func presentation(
        task: RemoteTaskSummary,
        canActOnTasks: Bool,
        canOpenTerminal: Bool
    ) -> ToasttyMessageCardPresentation {
        guard let stop = task.stop else {
            let reason: ToasttyClosedCard.Reason = switch task.group {
            case .done: .done
            case .archived: .archived
            case .needsYou, .running, .idle, .toShip: .goesOn
            }
            return .closed(ToasttyClosedCard(task: task, reason: reason))
        }
        var fix: Fix?
        if canActOnTasks, let action = ToasttyMessageCards.stoppedAction(for: task) {
            fix = .task(action)
        } else if canOpenTerminal, ToasttyMessageCards.opensTerminal(for: task) {
            fix = .openTerminal
        }
        return .stopped(Self(task: task, stop: stop, fix: fix))
    }

    /// The band's words for the stop.
    var detail: String {
        switch stop {
        case .startWaitsInTerminal: "did not start"
        case .agentError: "agent error"
        case .setupFailed: "setup failed"
        case .moveFailed: "worktree failed"
        case .cleanupStopped: "cleanup stopped"
        }
    }

    /// Where the user fixes a stop that waits in the task's terminal, on a
    /// device that cannot show that terminal.
    var hint: String? {
        guard fix == nil else { return nil }
        switch stop {
        case .startWaitsInTerminal: return "Answer in the task's terminal on your Mac."
        case .agentError: return "The error is in the task's terminal on your Mac."
        case .setupFailed, .moveFailed, .cleanupStopped: return nil
        }
    }
}

extension ToasttyMessageCards {
    /// The task action that a stopped card offers for `task` as its record
    /// is now: Retry for a failed setup or move, Clean Up for a stopped
    /// cleanup. A host applies the same rule again when the user clicks.
    public static func stoppedAction(for task: RemoteTaskSummary) -> RemoteTaskActionItem? {
        guard task.hasRecord, let stop = task.stop else { return nil }
        switch stop {
        case .setupFailed, .moveFailed:
            return task.actions.first { $0.action == .retry }
        case .cleanupStopped:
            return ((task.mergeControl?.menu ?? []) + task.actions).first { $0.action == .cleanUp }
        case .agentError, .startWaitsInTerminal:
            return nil
        }
    }

    /// Whether a stopped card offers the task's terminal: the task's agent
    /// waits there or stopped there with an error, and its task space is
    /// open.
    public static func opensTerminal(for task: RemoteTaskSummary) -> Bool {
        guard task.hasRecord, task.taskSpaceWorkspaceID != nil else { return false }
        return task.stop == .startWaitsInTerminal || task.stop == .agentError
    }

    /// The task action of `action`'s kind that a card offers for `task`
    /// now: a review's Merge or Complete Task, or a stopped card's Retry or
    /// Clean Up. A host runs a card's click only when this offers it.
    public static func offeredAction(_ action: RemoteTaskAction, for task: RemoteTaskSummary) -> RemoteTaskActionItem? {
        [mainAction(for: task), stoppedAction(for: task)].compactMap { $0 }.first { $0.action == action }
    }
}

/// A released card: the release task's tags, as its record holds them.
struct ToasttyReleasedCard: Equatable {
    var task: RemoteTaskSummary
    var release: RemoteTaskRelease

    /// `nil` for a task that is not a release: a block cannot make another
    /// task look released.
    init?(task: RemoteTaskSummary) {
        guard let release = task.release else { return nil }
        self.task = task
        self.release = release
    }

    /// The release reported what it shipped.
    var isReported: Bool { release.reportedAt != nil }

    static func shipsLine(_ tag: RemoteTaskRelease.Tag) -> String {
        switch tag.taskCount {
        case 0: "ships no tracked task"
        case 1: "ships 1 task"
        default: "ships \(tag.taskCount) tasks"
        }
    }
}

/// A note's line: its icon follows the task's stage, so a note cannot say
/// that a task merged while its record says otherwise.
struct ToasttyNoteRow: Equatable {
    /// `nil` when the host does not know the task.
    var task: RemoteTaskSummary?

    var symbol: String {
        guard let task else { return "questionmark" }
        if task.stop != nil { return "exclamationmark" }
        if task.pullRequest?.state == .merged { return "checkmark" }
        switch task.group {
        case .toShip, .done: return "checkmark"
        case .archived: return "archivebox"
        case .needsYou:
            switch task.mark {
            case .review?: return "diamond"
            case .question?: return "questionmark"
            default: return "exclamationmark"
            }
        case .running: return task.mark == .starting ? "plus" : "arrow.right"
        case .idle: return task.mark == .waiting ? "clock" : "pause"
        }
    }
}

// MARK: - A card with a band

/// The frame of a card with a colored band: the kind's badge and label, the
/// task's chip and the kind's details on top, and the body under it, as the
/// review card draws them.
struct ToasttyMessageCardFrame<Details: View, Content: View>: View {
    let tone: ToasttyMessageCardTone
    let symbol: String
    let label: String
    let task: RemoteTaskSummary
    let cardID: String
    @ViewBuilder let details: () -> Details
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            band
            VStack(alignment: .leading, spacing: 10) {
                content()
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

    private var band: some View {
        // The band's parts wrap as the card narrows, as the review card's do.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                kindLabel
                taskChip
                detailsLine
                Spacer(minLength: 0)
            }
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    kindLabel
                    taskChip
                }
                detailsLine
            }
            VStack(alignment: .leading, spacing: 5) {
                kindLabel
                taskChip
                detailsLine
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
            Image(systemName: symbol)
                .conversationFont(size: 9, weight: .bold)
                .foregroundStyle(ConversationDesignTokens.inkOnAmber)
                .frame(width: CardMetrics.badgeSize, height: CardMetrics.badgeSize)
                .background(tone.color, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                .accessibilityHidden(true)
            Text(label)
                .conversationFont(CardMetrics.labelStyle, weight: .semibold, monospaced: true)
                .foregroundStyle(tone.labelColor)
                .fixedSize()
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(label.capitalized)
    }

    private var taskChip: some View {
        ToasttyMessageCardTaskChip(task: task, cardID: cardID)
    }

    private var detailsLine: some View {
        HStack(spacing: 10) {
            details()
        }
        .conversationFont(CardMetrics.detailStyle)
        .foregroundStyle(tone.detailColor)
        .lineLimit(1)
        .fixedSize()
    }
}

// MARK: - Stopped

struct ToasttyStoppedCardView: View {
    let card: CoordinatorMessageCard
    let stopped: ToasttyStoppedCard
    let actions: ToasttyMessageCardActions
    let row: ToasttyOfferRow
    /// Copy for the whole message, in the card's lower-right corner.
    let copiesMessage: Bool
    @Environment(\.toasttyMessageReply) private var messageReply

    private let tone = ToasttyMessageCardTone.stopped

    var body: some View {
        ToasttyMessageCardFrame(
            tone: tone, symbol: "exclamationmark", label: "STOPPED", task: stopped.task, cardID: card.id
        ) {
            Text(stopped.detail)
                .accessibilityIdentifier("toastty-card-\(card.id)-stop")
        } content: {
            ToasttyMessageCardText(cardID: card.id, text: card.text, tone: tone)
            if let hint = stopped.hint {
                Text(hint)
                    .conversationFont(CardMetrics.detailStyle)
                    .foregroundStyle(ConversationDesignTokens.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("toastty-card-\(card.id)-hint")
            }
            buttons
        }
    }

    /// The fix and Reply, and the message's Copy in the corner.
    @ViewBuilder
    private var buttons: some View {
        if stopped.fix != nil || messageReply != nil || copiesMessage {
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
        switch stopped.fix {
        case .task(let item)?:
            ToasttyMessageCardButton(title: item.title, style: .primary) {
                actions.run(item, stopped.task)
            }
            .accessibilityIdentifier("toastty-card-\(card.id)-\(item.action == .cleanUp ? "clean-up" : "retry")")
        case .openTerminal?:
            ToasttyMessageCardButton(title: "Open Terminal", systemImage: "terminal", style: .primary) {
                actions.openTerminal?(stopped.task)
            }
            .help("Show the task's terminal")
            .accessibilityIdentifier("toastty-card-\(card.id)-open-terminal")
        case nil:
            EmptyView()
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

// MARK: - Released

struct ToasttyReleasedCardView: View {
    let card: CoordinatorMessageCard
    let released: ToasttyReleasedCard

    private let tone = ToasttyMessageCardTone.released

    var body: some View {
        ToasttyMessageCardFrame(
            tone: tone,
            symbol: "arrowtriangle.up.fill",
            label: released.isReported ? "RELEASED" : "RELEASE",
            task: released.task,
            cardID: card.id
        ) {
            if released.isReported == false {
                Text("not reported yet")
                    .foregroundStyle(ConversationDesignTokens.amberText)
                    .accessibilityIdentifier("toastty-card-\(card.id)-not-reported")
            } else if let tag = released.release.tags.first {
                Text(tag.tag)
            }
        } content: {
            if released.release.tags.isEmpty == false {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 8) { tiles }
                    VStack(alignment: .leading, spacing: 8) { tiles }
                }
            }
            ToasttyMessageCardText(cardID: card.id, text: card.text, tone: tone)
        }
    }

    private var tiles: some View {
        ForEach(Array(released.release.tags.enumerated()), id: \.offset) { _, tag in
            VStack(alignment: .leading, spacing: 2) {
                Text(tag.tag)
                    .conversationFont(CardMetrics.tileStyle, weight: .semibold)
                    .foregroundStyle(ConversationDesignTokens.primaryText)
                    .lineLimit(1)
                Text(ToasttyReleasedCard.shipsLine(tag))
                    .conversationFont(CardMetrics.labelStyle)
                    .foregroundStyle(ConversationDesignTokens.secondaryText)
                    .lineLimit(1)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .frame(minWidth: 120, maxWidth: .infinity, alignment: .leading)
            .overlay {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .stroke(ConversationDesignTokens.chipBorder, lineWidth: 1)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("toastty-card-\(card.id)-tag-\(tag.tag)")
        }
    }
}

// MARK: - Notes

/// Notes that follow each other in a block: one quiet box with no color,
/// one line each. A click on a line opens its whole text.
struct ToasttyNoteRowsView: View {
    let notes: [CoordinatorMessageCard]
    let tasks: [UUID: RemoteTaskSummary]
    let row: ToasttyOfferRow
    /// The message's Copy and Reply, under the box when it ends the message.
    var endButtons: ToasttyMessageCardEndButtons?
    @Environment(ToasttyOfferSelections.self) private var sharedSelections: ToasttyOfferSelections?
    @Environment(\.toasttyMessageReply) private var messageReply
    @State private var ownSelections = ToasttyOfferSelections()

    private var selections: ToasttyOfferSelections { sharedSelections ?? ownSelections }

    var body: some View {
        VStack(alignment: .leading, spacing: ToasttyMessageCopyButtonMetrics.spacing) {
            VStack(alignment: .leading, spacing: 0) {
                if notes.count > 1 {
                    Text("\(notes.count) UPDATES")
                        .conversationFont(CardMetrics.labelStyle, weight: .semibold, monospaced: true)
                        .foregroundStyle(ConversationDesignTokens.mutedText)
                        .padding(.horizontal, 11)
                        .padding(.top, 7)
                        .accessibilityHidden(true)
                }
                ForEach(Array(notes.enumerated()), id: \.element.id) { index, card in
                    if index > 0 {
                        Rectangle().fill(ConversationDesignTokens.border).frame(height: 1)
                    }
                    let key = ToasttyOfferSelections.CardKey(rowID: row.rowID, cardID: card.id)
                    ToasttyNoteLineView(
                        card: card,
                        note: ToasttyNoteRow(task: tasks[card.taskID].flatMap { $0.hasRecord && $0.id == card.taskID ? $0 : nil }),
                        isOpen: selections.closedCardsShowingNote.contains(key),
                        toggle: {
                            if selections.closedCardsShowingNote.remove(key) == nil { selections.closedCardsShowingNote.insert(key) }
                        }
                    )
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(ConversationDesignTokens.raisedSurface)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(ConversationDesignTokens.border, lineWidth: 1)
            }
            if let endButtons, endButtons.copies || endButtons.replies {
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
    }
}

/// One note: the stage's icon, the coordinator's line cut to one line, and
/// the task's chip. Open, the line shows all of its text, with its links.
private struct ToasttyNoteLineView: View {
    let card: CoordinatorMessageCard
    let note: ToasttyNoteRow
    let isOpen: Bool
    let toggle: () -> Void
    @Environment(\.conversationLinkPresenter) private var linkPresenter

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if isOpen {
                icon
                ToasttyMessageCardText(cardID: card.id, text: card.text, tone: .review)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("toastty-card-\(card.id)-text")
            } else {
                Button(action: toggle) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        icon
                        Text(ToasttyMessageQuote.excerpt(of: card.text))
                            .conversationFont(CardMetrics.detailStyle)
                            .foregroundStyle(ConversationDesignTokens.secondaryText)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint("Shows the whole note")
                .accessibilityIdentifier("toastty-card-\(card.id)-line")
            }
            // At the same priority as the line, the stack gives a long chip
            // at most half of the room, and a short one what it needs.
            if let task = note.task {
                ToasttyMessageCardTaskChip(task: task, cardID: card.id)
            } else {
                Text("Task not found")
                    .conversationFont(CardMetrics.detailStyle)
                    .foregroundStyle(ConversationDesignTokens.mutedText)
                    .fixedSize()
                    .accessibilityIdentifier("toastty-card-\(card.id)-unknown-task")
            }
            Button(action: toggle) {
                Image(systemName: isOpen ? "chevron.down" : "chevron.right")
                    .conversationFont(size: 9, weight: .semibold)
                    .foregroundStyle(ConversationDesignTokens.mutedText)
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isOpen ? "Show the note on one line" : "Show the whole note")
            .accessibilityIdentifier("toastty-card-\(card.id)-toggle")
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 7)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("toastty-card-\(card.id)")
    }

    private var icon: some View {
        Image(systemName: note.symbol)
            .conversationFont(size: 10, weight: .bold)
            .foregroundStyle(iconColor)
            .frame(width: 12)
            .accessibilityHidden(true)
    }

    /// The color of the task's chip: its stage's.
    private var iconColor: Color {
        guard let task = note.task,
              case .chip(let chip)? = linkPresenter?.presentation(CoordinatorTaskLink.url(taskID: task.id))
        else { return ConversationDesignTokens.mutedText }
        return chip.markColor.color
    }
}
