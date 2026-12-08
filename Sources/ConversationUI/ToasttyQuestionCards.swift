import Foundation
import RemoteProtocol
import SwiftUI

// MARK: - The card

/// A question card: the open card with its choices, or with Reply alone for a
/// question that the user answers in their own words; or one closed line.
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

    private let tone = ToasttyMessageCardTone.question
    private var canAnswer: Bool { question.state == .open(canAnswer: true) }

    var body: some View {
        ToasttyMessageCardFrame(card: card, task: question.task, tone: tone, symbol: "questionmark", label: "Question") {
            count
        } content: {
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
            ToasttyMessageCardShortcuts(card: card, task: question.task, row: row)
        } buttons: {
            ToasttyMessageCardButtons(
                card: card, row: row, copiesMessage: copiesMessage,
                hasPrimary: question.sendTitle != nil,
                replyQuote: question.replyQuote ?? ToasttyMessageCards.replyQuote(
                    for: card, task: question.task, taskQuestion: question.taskQuestion, messageText: row.text
                ),
                archive: question.archive.map { item in { actions.run(item, question.task, card) } }
            ) {
                sendButton
            }
            if let refusal = selections.questionRefusals[refusalKey] {
                refusalNote(refusal)
            }
        }
    }

    // MARK: Band

    /// "2 questions" in the band, for a card of more than one question.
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
        .init(
            cardID: card.id, requestID: question.content.requestID, question: index,
            choices: question.content.questions[index].choices
        )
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
        .init(cardID: card.id, requestID: question.content.requestID)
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
    private var sendButton: some View {
        let answers = pendingAnswers
        ToasttyMessageCardButton(title: question.sendTitle ?? "", style: .primary) {
            guard let answers else { return }
            send(answers)
        }
        .disabled(answers == nil || isSending)
        .opacity(answers == nil || isSending ? 0.45 : 1)
        .accessibilityIdentifier("toastty-card-\(card.id)-send")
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
        case .archived: ("archivebox", ConversationDesignTokens.mutedText)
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
