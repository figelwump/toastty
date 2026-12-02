import Foundation
import RemoteProtocol
import SwiftUI

// MARK: - What a click sends

/// A question card's answers, as the host gets them from a click: the task
/// as the card showed it, the question that the card answers, and each
/// answer in the words the card showed.
public struct ToasttyQuestionCardAnswerRequest: Equatable, Sendable {
    public var task: RemoteTaskSummary
    public var cardID: String
    public var requestID: UUID
    public var answers: [CoordinatorQuestionCardAnswer]

    public init(task: RemoteTaskSummary, cardID: String, requestID: UUID, answers: [CoordinatorQuestionCardAnswer]) {
        self.task = task
        self.cardID = cardID
        self.requestID = requestID
        self.answers = answers
    }
}

// MARK: - What a card shows

/// A question card: the block's questions, and where the task's question
/// stands now, from the task's record as the host holds it. The card takes
/// a click only while the task waits for the question that the card names.
struct ToasttyQuestionCard: Equatable {
    enum State: Equatable {
        /// The task waits for this question. `canAnswer` is false on a
        /// device that may not act on tasks.
        case open(canAnswer: Bool)
        /// The user answered on a card: these answers, and where they are.
        case answered([CoordinatorQuestionCardAnswer], RemoteTaskQuestionAnswer.Delivery?)
        /// The user typed in the task, and the question ended.
        case answeredInTask
        /// The task asked another question since.
        case newerQuestion
        /// The task does not wait for this question any more.
        case noLongerWaits
    }

    var task: RemoteTaskSummary
    var content: CoordinatorQuestionCardContent
    var state: State

    /// `nil` for a card that draws plain: its questions break a rule, or
    /// the task's question is an approval, which its approval card answers.
    init?(_ card: CoordinatorMessageCard, task: RemoteTaskSummary, canActOnTasks: Bool) {
        guard let content = card.question else { return nil }
        self.task = task
        self.content = content
        if let answer = task.questionAnswers.last(where: { $0.requestID == content.requestID }) {
            switch answer.outcome {
            case .card: state = .answered(answer.answers, answer.delivery)
            case .inTask: state = .answeredInTask
            case .unknown: state = .noLongerWaits
            }
        } else if let question = task.question {
            guard question.isApproval == false || question.id != content.requestID else { return nil }
            state = question.id == content.requestID ? .open(canAnswer: canActOnTasks) : .newerQuestion
        } else {
            state = .noLongerWaits
        }
    }

    var isOpen: Bool {
        if case .open = state { return true }
        return false
    }

    /// The task's own words for the question that the card answers, from
    /// its record.
    var taskQuestion: String? {
        guard isOpen, let question = task.question, question.id == content.requestID else { return nil }
        return question.text
    }

    /// The closed line's words, such as "You answered A" or "You answered
    /// B, No". The task's title follows them on the line.
    var closedText: String {
        switch state {
        case .open: ""
        case .answered(let answers, _):
            "You answered " + answers.enumerated().map { shortChoice($1, question: $0) }.joined(separator: ", ")
        case .answeredInTask: "Answered in the task"
        case .newerQuestion: "The task asked a newer question"
        case .noLongerWaits: "No longer waits for this answer"
        }
    }

    /// An answer as the closed line names it: the choice's key, such as
    /// "A" of "A: Toast", when the card drew one, else the whole choice.
    private func shortChoice(_ answer: CoordinatorQuestionCardAnswer, question index: Int) -> String {
        guard content.questions.indices.contains(index) else { return answer.choice }
        let item = content.questions[index]
        guard let choice = item.choices.firstIndex(of: answer.choice), let key = item.keyedChoices[choice].key else {
            return answer.choice
        }
        return key
    }

    var wasCancelled: Bool {
        if case .answered(_, .cancelled?) = state { return true }
        return false
    }

    /// Where an answer is that did not plainly reach the task, under the
    /// closed line.
    var deliveryNote: String? {
        guard case .answered(_, let delivery) = state else { return nil }
        return switch delivery {
        case .queued?: "Waits for the task’s prompt."
        case .sentUnconfirmed?: "Toastty could not confirm that the task got it. Check the task’s terminal."
        case .cancelled?: "Not sent: the task went on before it could take the answer."
        case .sent?, .unknown?, nil: nil
        }
    }
}

extension ToasttyMessageCardTone {
    /// The stage color of "an agent asked you", as the sidebar draws it
    /// (`ToastyTheme.sessionNeedsApprovalText`, #E8A635).
    static let question = Self(red: 232 / 255, green: 166 / 255, blue: 53 / 255)
}

// MARK: - The card

/// A question card: the open card with its choices, or one closed line.
struct ToasttyQuestionCardView: View {
    let card: CoordinatorMessageCard
    let question: ToasttyQuestionCard
    let actions: ToasttyMessageCardActions
    let row: ToasttyOfferRow
    let selections: ToasttyOfferSelections
    let key: ToasttyOfferSelections.CardKey
    /// Copy for the whole message, in the open card's lower-right corner.
    let copiesMessage: Bool

    var body: some View {
        if question.isOpen {
            ToasttyOpenQuestionCardView(
                card: card, question: question, actions: actions, row: row,
                selections: selections, key: key, copiesMessage: copiesMessage
            )
        } else {
            ToasttyClosedQuestionCardView(
                card: card, question: question,
                isOpen: selections.closedCardsShowingNote.contains(key),
                toggle: {
                    if selections.closedCardsShowingNote.remove(key) == nil { selections.closedCardsShowingNote.insert(key) }
                }
            )
        }
    }
}

private struct ToasttyOpenQuestionCardView: View {
    let card: CoordinatorMessageCard
    let question: ToasttyQuestionCard
    let actions: ToasttyMessageCardActions
    let row: ToasttyOfferRow
    let selections: ToasttyOfferSelections
    let key: ToasttyOfferSelections.CardKey
    let copiesMessage: Bool
    @Environment(\.toasttyMessageReply) private var messageReply

    private let tone = ToasttyMessageCardTone.question
    private var canAnswer: Bool { question.state == .open(canAnswer: true) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            band
            VStack(alignment: .leading, spacing: 10) {
                if let taskQuestion = question.taskQuestion {
                    taskQuestionLine(taskQuestion)
                }
                if card.text.isEmpty == false {
                    ToasttyMessageCardText(
                        cardID: card.id, text: card.text, showsAll: selections.cardsShowingAll.contains(key),
                        toggle: {
                            if selections.cardsShowingAll.remove(key) == nil { selections.cardsShowingAll.insert(key) }
                        },
                        tone: tone
                    )
                }
                ForEach(Array(question.content.questions.enumerated()), id: \.offset) { index, item in
                    questionView(item, index: index)
                }
                buttons
                if let refusal = selections.questionRefusals[refusalKey] {
                    refusalNote(refusal)
                }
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
        // As the review card's band: on one line, then the count under the
        // task, then the task under the kind.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                kindLabel
                ToasttyMessageCardTaskChip(task: question.task, cardID: card.id)
                count
                Spacer(minLength: 0)
            }
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    kindLabel
                    ToasttyMessageCardTaskChip(task: question.task, cardID: card.id)
                }
                count
            }
            VStack(alignment: .leading, spacing: 5) {
                kindLabel
                ToasttyMessageCardTaskChip(task: question.task, cardID: card.id)
                count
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
            Image(systemName: "questionmark")
                .conversationFont(size: 9, weight: .bold)
                .foregroundStyle(ConversationDesignTokens.inkOnAmber)
                .frame(width: CardMetrics.badgeSize, height: CardMetrics.badgeSize)
                .background(tone.color, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                .accessibilityHidden(true)
            Text("QUESTION")
                .conversationFont(CardMetrics.labelStyle, weight: .semibold, monospaced: true)
                .foregroundStyle(tone.labelColor)
                .fixedSize()
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Question")
    }

    @ViewBuilder
    private var count: some View {
        let count = question.content.questions.count
        if count > 1 {
            Text("\(count) questions")
                .conversationFont(CardMetrics.detailStyle)
                .foregroundStyle(tone.detailColor)
                .fixedSize()
        }
    }

    // MARK: Body

    /// The task's own question, from its record: the click answers this
    /// question, whatever the coordinator's words say.
    private func taskQuestionLine(_ text: String) -> some View {
        (Text("The task asks: ").foregroundStyle(ConversationDesignTokens.secondaryText)
            + Text(text).foregroundStyle(ConversationDesignTokens.primaryText))
            .conversationFont(CardMetrics.detailStyle)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
            .accessibilityIdentifier("toastty-card-\(card.id)-task-question")
    }

    private func choiceKey(_ index: Int) -> ToasttyOfferSelections.QuestionKey {
        .init(card: key, requestID: question.content.requestID, question: index)
    }

    private func chosen(_ index: Int) -> Int? {
        selections.questionChoices[choiceKey(index)] ?? question.content.questions[index].suggested
    }

    /// The first question is the task's own question and always draws as
    /// rows, also when it is yes or no. A side question with two short
    /// choices draws as one small segmented control.
    @ViewBuilder
    private func questionView(_ item: CoordinatorQuestionCardContent.Question, index: Int) -> some View {
        if index > 0, item.isSmall {
            HStack(alignment: .center, spacing: 10) {
                Text(item.text ?? "")
                    .conversationFont(CardMetrics.detailStyle)
                    .foregroundStyle(ConversationDesignTokens.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                HStack(spacing: 0) {
                    ForEach(Array(item.choices.enumerated()), id: \.offset) { choice, text in
                        segment(text, question: index, choice: choice, suggested: item.suggested == choice)
                    }
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .stroke(Color.white.opacity(0.12), lineWidth: 1)
                }
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .fixedSize()
            }
        } else {
            VStack(alignment: .leading, spacing: 5) {
                if let text = item.text {
                    Text(text)
                        .conversationFont(CardMetrics.detailStyle)
                        .foregroundStyle(ConversationDesignTokens.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                ForEach(Array(item.keyedChoices.enumerated()), id: \.offset) { choice, keyed in
                    choiceRow(
                        keyed, whole: item.choices[choice], question: index, choice: choice,
                        suggested: item.suggested == choice
                    )
                }
            }
        }
    }

    private func choose(_ choice: Int, question index: Int) {
        selections.questionChoices[choiceKey(index)] = choice
        selections.questionChoiceRevisions[refusalKey, default: 0] += 1
        selections.questionRefusals[refusalKey] = nil
    }

    private var isSending: Bool { selections.questionCardsSending.contains(refusalKey) }

    private var refusalKey: ToasttyOfferSelections.QuestionCardKey {
        .init(card: key, requestID: question.content.requestID)
    }

    /// Sends the answers. When the host does not take them, such as when
    /// the task asked a newer question in the meantime, the card shows the
    /// host's note under its buttons, unless the user chose again since.
    private func send(_ answers: [CoordinatorQuestionCardAnswer]) {
        let selections = selections
        let refusalKey = refusalKey
        guard selections.questionCardsSending.insert(refusalKey).inserted else { return }
        let request = ToasttyQuestionCardAnswerRequest(
            task: question.task, cardID: card.id, requestID: question.content.requestID, answers: answers
        )
        let revision = selections.questionChoiceRevisions[refusalKey, default: 0]
        let answer = actions.answer
        selections.questionRefusals[refusalKey] = nil
        Task { @MainActor in
            let note = await answer(request)
            selections.questionCardsSending.remove(refusalKey)
            if let note, selections.questionChoiceRevisions[refusalKey, default: 0] == revision {
                selections.questionRefusals[refusalKey] = note
            }
        }
    }

    /// One choice as a row: its key in a column, its words, and the
    /// coordinator's suggestion marked. The chosen row has the kind's
    /// outline, as in the approved mockup.
    private func choiceRow(
        _ keyed: (key: String?, text: String), whole: String, question index: Int, choice: Int, suggested: Bool
    ) -> some View {
        let isChosen = chosen(index) == choice
        return Button { choose(choice, question: index) } label: {
            HStack(alignment: .firstTextBaseline, spacing: 9) {
                if let key = keyed.key {
                    Text(key)
                        .conversationFont(CardMetrics.detailStyle, weight: .bold, monospaced: true)
                        .foregroundStyle(ConversationDesignTokens.primaryText)
                        .fixedSize()
                        .accessibilityHidden(true)
                }
                Text(keyed.text)
                    .conversationFont(CardMetrics.detailStyle)
                    .foregroundStyle(ConversationDesignTokens.primaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if suggested {
                    Text("SUGGESTED")
                        .conversationFont(size: 9, weight: .semibold)
                        .foregroundStyle(tone.labelColor)
                        .fixedSize()
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(isChosen ? tone.color.opacity(0.09) : Color.clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(isChosen ? tone.outline : Color.white.opacity(0.1), lineWidth: 1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(canAnswer == false)
        .accessibilityLabel(suggested ? "\(whole), suggested" : whole)
        .accessibilityAddTraits(isChosen ? .isSelected : [])
        .accessibilityIdentifier("toastty-card-\(card.id)-q\(index)-c\(choice)")
    }

    private func segment(_ text: String, question index: Int, choice: Int, suggested: Bool) -> some View {
        let isChosen = chosen(index) == choice
        return Button { choose(choice, question: index) } label: {
            Text(text)
                .conversationFont(CardMetrics.detailStyle, weight: isChosen ? .semibold : .regular)
                .foregroundStyle(isChosen ? ConversationDesignTokens.inkOnAmber : ConversationDesignTokens.secondaryText)
                .padding(.horizontal, 10)
                .frame(minHeight: CardMetrics.buttonHeight - 4)
                .background(isChosen ? tone.color : Color.clear)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(canAnswer == false)
        .accessibilityLabel(suggested ? "\(text), suggested" : text)
        .accessibilityAddTraits(isChosen ? .isSelected : [])
        .accessibilityIdentifier("toastty-card-\(card.id)-q\(index)-c\(choice)")
    }

    private func refusalNote(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "exclamationmark.circle")
                .conversationFont(size: 10, weight: .semibold)
                .accessibilityHidden(true)
            Text(text)
                .conversationFont(CardMetrics.detailStyle)
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(ConversationDesignTokens.amberText)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("toastty-card-\(card.id)-refusal")
    }

    // MARK: Buttons

    /// The answers that Send answers sends: one for each question, or
    /// `nil` while a question has no choice.
    private var pendingAnswers: [CoordinatorQuestionCardAnswer]? {
        var answers: [CoordinatorQuestionCardAnswer] = []
        for (index, item) in question.content.questions.enumerated() {
            guard let choice = chosen(index), item.choices.indices.contains(choice) else { return nil }
            answers.append(CoordinatorQuestionCardAnswer(question: item.text, choice: item.choices[choice]))
        }
        return answers
    }

    @ViewBuilder
    private var buttons: some View {
        HStack(alignment: .bottom, spacing: 8) {
            HStack(spacing: 8) {
                if canAnswer {
                    let answers = pendingAnswers
                    let title = question.content.questions.count == 1 ? "Send answer" : "Send answers"
                    ToasttyMessageCardButton(title: title, style: .primary) {
                        guard let answers else { return }
                        send(answers)
                    }
                    .disabled(answers == nil || isSending)
                    .opacity(answers == nil || isSending ? 0.45 : 1)
                    .accessibilityIdentifier("toastty-card-\(card.id)-send")
                }
                if let messageReply {
                    ToasttyMessageCardButton(title: "Reply", systemImage: "arrowshape.turn.up.left", style: .secondary) {
                        messageReply.reply(ToasttyMessageReplyRequest(rowID: row.rowID, text: row.text, timestamp: row.timestamp))
                    }
                    .help("Reply to this message")
                    .accessibilityIdentifier("toastty-card-\(card.id)-reply")
                }
            }
            Spacer(minLength: 0)
            if copiesMessage {
                ToasttyMessageCopyButton(text: row.text, rowID: row.rowID, alignment: .trailing)
                    .frame(height: CardMetrics.buttonHeight)
            }
        }
    }
}

// MARK: - Closed

/// A question card whose question is over: one quiet line, which opens to
/// the coordinator's text.
private struct ToasttyClosedQuestionCardView: View {
    let card: CoordinatorMessageCard
    let question: ToasttyQuestionCard
    let isOpen: Bool
    let toggle: () -> Void

    private var closedText: some View {
        Text(question.closedText)
            .conversationFont(CardMetrics.detailStyle)
            .foregroundStyle(ConversationDesignTokens.secondaryText)
            .lineLimit(1)
            .truncationMode(.tail)
            .accessibilityIdentifier("toastty-card-\(card.id)-closed")
    }

    private var separator: some View {
        Text("·")
            .conversationFont(CardMetrics.detailStyle)
            .foregroundStyle(ConversationDesignTokens.mutedText)
            .accessibilityHidden(true)
    }

    private var place: some View {
        ToasttyMessageCardTaskTitle(task: question.task, cardID: card.id)
    }

    private var symbol: (name: String, color: Color) {
        switch question.state {
        case .answered(_, .cancelled?): ("xmark", ConversationDesignTokens.mutedText)
        case .answered(_, .sentUnconfirmed?): ("exclamationmark", ConversationDesignTokens.amberText)
        case .answered, .answeredInTask: ("checkmark", ConversationDesignTokens.green)
        case .open, .newerQuestion, .noLongerWaits: ("minus", ConversationDesignTokens.mutedText)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: symbol.name)
                    .conversationFont(size: 10, weight: .bold)
                    .foregroundStyle(symbol.color)
                    .accessibilityHidden(true)
                // On one line when it fits; else the answer on its own
                // line, cut short, and the task under it, so the task's
                // title always shows.
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        closedText.fixedSize()
                        separator
                        place
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        closedText
                        place
                    }
                }
                Spacer(minLength: 4)
                Button(action: toggle) {
                    Image(systemName: isOpen ? "chevron.down" : "chevron.right")
                        .conversationFont(size: 9, weight: .semibold)
                        .foregroundStyle(ConversationDesignTokens.mutedText)
                        .frame(width: 22, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isOpen ? "Hide the card" : "Show the card")
                .accessibilityIdentifier("toastty-card-\(card.id)-toggle")
            }
            if let note = question.deliveryNote {
                Text(note)
                    .conversationFont(CardMetrics.detailStyle)
                    .foregroundStyle(question.wasCancelled ? ConversationDesignTokens.mutedText : ConversationDesignTokens.amberText)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 18)
                    .accessibilityIdentifier("toastty-card-\(card.id)-delivery")
            }
            if isOpen {
                VStack(alignment: .leading, spacing: 6) {
                    if case .answered(let answers, _) = question.state {
                        ForEach(Array(answers.enumerated()), id: \.offset) { _, answer in
                            Text(answer.question.map { "\($0) \(answer.choice)" } ?? answer.choice)
                                .conversationFont(CardMetrics.detailStyle)
                                .foregroundStyle(ConversationDesignTokens.primaryText)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    ToasttyMessageCardText(cardID: card.id, text: card.text, tone: .question)
                }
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
