import RemoteProtocol
import SwiftUI

public struct ToasttyInteractionAnswerKey: Hashable, Sendable {
    public let interactionID: RemotePendingInteraction.ID
    public let responseID: String
    public let inputEpoch: RemoteInputEpoch

    public init(interactionID: RemotePendingInteraction.ID, responseID: String, inputEpoch: RemoteInputEpoch) {
        self.interactionID = interactionID
        self.responseID = responseID
        self.inputEpoch = inputEpoch
    }
}

public struct ToasttyInteractionQuestionDraft: Equatable, Sendable {
    public var selectedOptionIDs: Set<String>
    public var usesCustomText: Bool
    public var customText: String

    public init(selectedOptionIDs: Set<String> = [], usesCustomText: Bool = false, customText: String = "") {
        self.selectedOptionIDs = selectedOptionIDs
        self.usesCustomText = usesCustomText
        self.customText = customText
    }
}

public enum ToasttyInteractionAnswerStatus: Equatable, Sendable {
    case editing
    case submitting
    case awaitingAgent
    case failed(String)
    case unavailable(String)
    case resolved([RemoteInteractionAnswer])
}

public enum ToasttyInteractionAnswerEdit: Equatable, Sendable {
    case toggleOption(questionID: String, optionID: String)
    /// Makes this option the only answer, as a permission decision button does.
    case selectOnly(questionID: String, optionID: String)
    case toggleCustomText(questionID: String)
    case setCustomText(questionID: String, text: String)
}

public struct ToasttyInteractionAnswerState: Equatable, Sendable {
    public let key: ToasttyInteractionAnswerKey
    public let questions: [RemoteInteractionQuestion]
    public var drafts: [String: ToasttyInteractionQuestionDraft]
    public var status: ToasttyInteractionAnswerStatus
    public var connectionIsLive: Bool
    public var retryRequest: RemoteQuestionAnswerRequest?
    /// Set when a phone submission finishes; drives the answer haptic.
    public var lastSubmission: ToasttyOutcomeFeedback?

    public init(
        key: ToasttyInteractionAnswerKey,
        questions: [RemoteInteractionQuestion],
        status: ToasttyInteractionAnswerStatus = .editing,
        connectionIsLive: Bool = true
    ) {
        self.key = key
        self.questions = questions
        drafts = Dictionary(uniqueKeysWithValues: questions.map {
            ($0.id, ToasttyInteractionQuestionDraft())
        })
        self.status = status
        self.connectionIsLive = connectionIsLive
        retryRequest = nil
    }

    public var canonicalAnswers: [RemoteInteractionAnswer]? {
        let answers = questions.map { question in
            let draft = drafts[question.id] ?? ToasttyInteractionQuestionDraft()
            return RemoteInteractionAnswer(
                questionID: question.id,
                selectedOptionIDs: question.options.map(\.id).filter {
                    draft.selectedOptionIDs.contains($0)
                },
                text: draft.usesCustomText ? draft.customText : nil
            )
        }
        return RemoteQuestionAnswerValidation.canonicalAnswers(answers, for: questions)
    }

    public var canSubmit: Bool {
        guard connectionIsLive, canonicalAnswers != nil else { return false }
        return switch status {
        case .editing, .failed: true
        case .submitting, .awaitingAgent, .unavailable, .resolved: false
        }
    }

    public mutating func apply(_ edit: ToasttyInteractionAnswerEdit) {
        guard case .editing = editableStatus else { return }
        switch edit {
        case .toggleOption(let questionID, let optionID):
            guard let question = questions.first(where: { $0.id == questionID }),
                  question.options.contains(where: { $0.id == optionID }) else { return }
            var draft = drafts[questionID] ?? ToasttyInteractionQuestionDraft()
            if draft.selectedOptionIDs.contains(optionID) {
                draft.selectedOptionIDs.remove(optionID)
            } else {
                if question.multiSelect == false {
                    draft.selectedOptionIDs.removeAll()
                    draft.usesCustomText = false
                    draft.customText = ""
                }
                draft.selectedOptionIDs.insert(optionID)
            }
            drafts[questionID] = draft
        case .selectOnly(let questionID, let optionID):
            guard let question = questions.first(where: { $0.id == questionID }),
                  question.options.contains(where: { $0.id == optionID }) else { return }
            drafts[questionID] = ToasttyInteractionQuestionDraft(selectedOptionIDs: [optionID])
        case .toggleCustomText(let questionID):
            guard let question = questions.first(where: { $0.id == questionID }) else { return }
            var draft = drafts[questionID] ?? ToasttyInteractionQuestionDraft()
            draft.usesCustomText.toggle()
            if draft.usesCustomText, question.multiSelect == false {
                draft.selectedOptionIDs.removeAll()
            }
            if draft.usesCustomText == false { draft.customText = "" }
            drafts[questionID] = draft
        case .setCustomText(let questionID, let text):
            guard let question = questions.first(where: { $0.id == questionID }) else { return }
            var draft = drafts[questionID] ?? ToasttyInteractionQuestionDraft()
            draft.usesCustomText = true
            draft.customText = text
            if question.multiSelect == false { draft.selectedOptionIDs.removeAll() }
            drafts[questionID] = draft
        }
        retryRequest = nil
        if case .failed = status { status = .editing }
    }

    private var editableStatus: ToasttyInteractionAnswerStatus {
        if case .failed = status { return .editing }
        return status
    }

    /// The decision this device sent for a permission request, if any.
    public var sentOptionID: String? {
        retryRequest?.answers.first?.selectedOptionIDs.first
    }
}

/// Maps a change of one card's answer state to feedback for the user, such as
/// the iPhone app's haptics.
public typealias ToasttyInteractionAnswerFeedback = (
    _ old: ToasttyInteractionAnswerState?,
    _ new: ToasttyInteractionAnswerState?
) -> SensoryFeedback?

struct ToasttyInteractionCard: View {
    let presentation: ToasttyInteractionPresentation
    /// The agent of the conversation, from the card's row: the card names it.
    let agent: AgentKind
    /// The host's answer state for the interaction's ID.
    let interactionAnswerState: ToasttyInteractionAnswerState?
    let answerFeedback: ToasttyInteractionAnswerFeedback
    let onEdit: (ToasttyInteractionAnswerEdit) -> Void
    let onSubmit: () -> Void
    @Environment(\.toasttyTranscriptOptions) private var options
    @Environment(\.toasttyReaderDeviceID) private var readerDeviceID
    @Environment(\.showQuestionTerminal) private var showQuestionTerminal

    private var interaction: RemotePendingInteraction { presentation.interaction }

    /// The answer state of this card's own request. A replaced card has
    /// none: the state under its ID is the newer request's.
    private var answerState: ToasttyInteractionAnswerState? {
        presentation.isReplaced ? nil : interactionAnswerState
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            if interaction.kind == .permission, let permission = interaction.permission,
               let decision = interaction.questions?.first {
                ToasttyPermissionRequestContent(
                    interaction: interaction,
                    permission: permission,
                    decision: decision,
                    answerState: interaction.state == .pending && presentation.responseClosedReason == nil
                        ? answerState : nil,
                    sentOptionID: answerState?.sentOptionID,
                    answeredBy: presentation.answeredBy,
                    agent: agent,
                    readOnlyMessage: readOnlyMessage,
                    onChoose: { optionID in
                        onEdit(.selectOnly(questionID: decision.id, optionID: optionID))
                        onSubmit()
                    }
                )
            } else {
                standardContent
            }
        }
        .padding(14)
        .background(ConversationDesignTokens.interactionSurface)
        .overlay {
            RoundedRectangle(
                cornerRadius: ConversationDesignTokens.cardCornerRadius,
                style: .continuous
            )
            .stroke(accentColor.opacity(0.35))
        }
        .clipShape(RoundedRectangle(
            cornerRadius: ConversationDesignTokens.cardCornerRadius,
            style: .continuous
        ))
        .accessibilityElement(children: answerState == nil ? .combine : .contain)
        .sensoryFeedback(trigger: answerState) { old, new in
            answerFeedback(old, new)
        }
    }

    @ViewBuilder
    private var standardContent: some View {
        if interaction.questions == nil {
            Text(interaction.prompt)
                .conversationFont(.body)
                .foregroundStyle(ConversationDesignTokens.primaryText)
                .fixedSize(horizontal: false, vertical: true)
        }

        if interaction.state == .resolved, let answers = interaction.answers {
            resolvedAnswers(answers)
        } else if let answerState,
                  interaction.state == .pending,
                  presentation.responseClosedReason == nil {
            questionForm(answerState)
        } else {
            readOnlyContent
        }
    }

    private var header: some View {
        HStack(spacing: 7) {
            Label(kindLabel, systemImage: kindIcon)
                .conversationFont(.caption, weight: .semibold, monospaced: true)
                .foregroundStyle(accentColor)
            Spacer(minLength: 6)
            Text(interaction.state.rawValue)
                .conversationFont(.caption2, weight: .semibold, monospaced: true)
                .foregroundStyle(stateColor)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(stateColor.opacity(0.12), in: Capsule())
        }
    }

    private func questionForm(_ state: ToasttyInteractionAnswerState) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            ForEach(state.questions) { question in
                questionView(question, state: state)
            }

            statusView(state)

            if let showQuestionTerminal {
                HStack(spacing: 8) {
                    submitButton(state)
                    Button(action: showQuestionTerminal) {
                        Text("Show Terminal").frame(minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                    .fixedSize(horizontal: true, vertical: false)
                    .accessibilityIdentifier("coordinator.chat.question.show-terminal")
                }
            } else {
                submitButton(state)
                if options.answeringDevice == .phone {
                    Label("You can also answer on the desktop", systemImage: "desktopcomputer")
                        .conversationFont(.caption)
                        .foregroundStyle(ConversationDesignTokens.mutedText)
                }
            }
        }
    }

    private func submitButton(_ state: ToasttyInteractionAnswerState) -> some View {
        Button(action: onSubmit) {
            HStack(spacing: 8) {
                if state.status == .submitting { ProgressView().controlSize(.small) }
                Text(submitTitle(state.status))
            }
            .conversationFont(.subheadline, weight: .semibold)
            .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.borderedProminent)
        .tint(ConversationDesignTokens.amber)
        .disabled(state.canSubmit == false)
        .accessibilityIdentifier("toastty-mobile-interaction-submit-\(interaction.id.rawValue)")
    }

    private func questionView(
        _ question: RemoteInteractionQuestion,
        state: ToasttyInteractionAnswerState
    ) -> some View {
        let draft = state.drafts[question.id] ?? ToasttyInteractionQuestionDraft()
        return VStack(alignment: .leading, spacing: 8) {
            Text(question.header)
                .conversationFont(.caption, weight: .semibold, monospaced: true)
                .foregroundStyle(ConversationDesignTokens.amberText)
            Text(question.question)
                .conversationFont(.subheadline, weight: .medium)
                .foregroundStyle(ConversationDesignTokens.primaryText)
                .fixedSize(horizontal: false, vertical: true)

            ForEach(question.options, id: \.id) { option in
                optionButton(option, question: question, selected: draft.selectedOptionIDs.contains(option.id))
            }

            Button {
                onEdit(.toggleCustomText(questionID: question.id))
            } label: {
                answerChoiceLabel(
                    title: "Other",
                    detail: "Enter a custom answer",
                    selected: draft.usesCustomText,
                    multiSelect: question.multiSelect
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isEditingDisabled(state.status))
            .accessibilityValue(draft.usesCustomText ? "Selected" : "Not selected")
            .accessibilityIdentifier(questionID(question, suffix: "custom"))

            if draft.usesCustomText {
                TextField(
                    "Custom answer",
                    text: Binding(
                        get: { draft.customText },
                        set: { onEdit(.setCustomText(questionID: question.id, text: $0)) }
                    ),
                    axis: .vertical
                )
                .lineLimit(2...5)
                .textFieldStyle(.roundedBorder)
                .disabled(isEditingDisabled(state.status))
                .accessibilityIdentifier(questionID(question, suffix: "custom-text"))
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(questionID(question, suffix: "question"))
    }

    private func optionButton(
        _ option: RemotePendingInteraction.Option,
        question: RemoteInteractionQuestion,
        selected: Bool
    ) -> some View {
        Button {
            onEdit(.toggleOption(questionID: question.id, optionID: option.id))
        } label: {
            VStack(alignment: .leading, spacing: 7) {
                answerChoiceLabel(
                    title: option.label,
                    detail: option.detail,
                    selected: selected,
                    multiSelect: question.multiSelect
                )
                if let preview = option.preview, preview.isEmpty == false {
                    Text(preview)
                        .conversationFont(.caption, monospaced: true)
                        .foregroundStyle(ConversationDesignTokens.secondaryText)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(ConversationDesignTokens.raisedSurface)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(answerState.map { isEditingDisabled($0.status) } ?? true)
        .accessibilityValue(selected ? "Selected" : "Not selected")
        .accessibilityIdentifier(questionID(question, suffix: "option-\(option.id)"))
    }

    private func answerChoiceLabel(
        title: String,
        detail: String?,
        selected: Bool,
        multiSelect: Bool
    ) -> some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: multiSelect
                ? (selected ? "checkmark.square.fill" : "square")
                : (selected ? "largecircle.fill.circle" : "circle"))
                .foregroundStyle(selected ? ConversationDesignTokens.amberText : ConversationDesignTokens.mutedText)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).conversationFont(.subheadline, weight: .medium)
                if let detail, detail.isEmpty == false {
                    Text(detail).conversationFont(.caption).foregroundStyle(ConversationDesignTokens.mutedText)
                }
            }
            .foregroundStyle(ConversationDesignTokens.secondaryText)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
    }

    @ViewBuilder
    private func statusView(_ state: ToasttyInteractionAnswerState) -> some View {
        switch state.status {
        case .editing where state.connectionIsLive == false:
            Label("Reconnect to your Mac to answer", systemImage: "wifi.slash")
                .foregroundStyle(ConversationDesignTokens.mutedText)
        case .editing where state.canonicalAnswers == nil:
            Text("Answer every question to continue")
                .foregroundStyle(ConversationDesignTokens.mutedText)
        case .submitting:
            Text("Sending answer…").foregroundStyle(ConversationDesignTokens.mutedText)
        case .awaitingAgent:
            Label(ToasttyInteractionOutcomeText.answerSent(waitingFor: agent), systemImage: "hourglass")
                .foregroundStyle(ConversationDesignTokens.amberText)
        case .failed(let message), .unavailable(let message):
            Label(message, systemImage: "exclamationmark.circle")
                .foregroundStyle(ConversationDesignTokens.amberText)
        case .editing, .resolved:
            EmptyView()
        }
    }

    private var readOnlyContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let questions = interaction.questions {
                ForEach(questions) { question in
                    VStack(alignment: .leading, spacing: 5) {
                        Text(question.header).conversationFont(.caption, weight: .semibold, monospaced: true)
                        Text(question.question).conversationFont(.subheadline)
                        ForEach(question.options, id: \.id) { option in
                            Text("• \(option.label)").conversationFont(.caption)
                        }
                    }
                }
            } else if interaction.options.isEmpty == false {
                ForEach(interaction.options, id: \.id) { option in
                    Text(option.label).conversationFont(.subheadline, weight: .medium)
                }
            }
            if interaction.state == .pending {
                Label(readOnlyMessage, systemImage: "desktopcomputer")
                    .conversationFont(.caption, weight: .semibold)
                    .foregroundStyle(ConversationDesignTokens.amberText)
            }
        }
    }

    private func resolvedAnswers(_ answers: [RemoteInteractionAnswer]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(
                ToasttyInteractionOutcomeText.line(ToasttyInteractionOutcomeText.accepted(by: agent), place: ToasttyInteractionOutcomeText.place(
                    of: presentation.answeredBy, reader: options.answeringDevice, readerDeviceID: readerDeviceID
                )),
                systemImage: "checkmark.circle.fill"
            )
                .conversationFont(.caption, weight: .semibold)
                .foregroundStyle(ConversationDesignTokens.green)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(answers, id: \.questionID) { answer in
                let question = interaction.questions?.first { $0.id == answer.questionID }
                let labels = question?.options.filter {
                    answer.selectedOptionIDs.contains($0.id)
                }.map(\.label) ?? answer.selectedOptionIDs
                VStack(alignment: .leading, spacing: 4) {
                    if let question {
                        Text(question.header)
                            .conversationFont(.caption, weight: .semibold, monospaced: true)
                            .foregroundStyle(ConversationDesignTokens.amberText)
                        Text(question.question)
                            .conversationFont(.caption)
                            .foregroundStyle(ConversationDesignTokens.mutedText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    // Someone other than the user answered through Toastty,
                    // which put a line that names them before the text.
                    let fromSender = answer.text.flatMap(CoordinatorMessageHeader.senderParts(of:))
                    if let fromSender {
                        Label("Answered by \(fromSender.sender)", systemImage: "arrow.turn.down.right")
                            .conversationFont(.caption, weight: .semibold)
                            .foregroundStyle(ConversationDesignTokens.mutedText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text(([labels.joined(separator: ", "), fromSender?.text ?? answer.text]
                        .compactMap { $0 }
                        .filter { $0.isEmpty == false }
                        .joined(separator: ", ")))
                        .conversationFont(.subheadline)
                        .foregroundStyle(ConversationDesignTokens.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .accessibilityIdentifier("toastty-mobile-interaction-accepted-\(interaction.id.rawValue)")
    }

    private var readOnlyMessage: String {
        guard options.answeringDevice == .phone, let reason = presentation.responseClosedReason else {
            return options.readOnlyInteractionMessage
        }
        return switch reason {
        case .expired: "Answer window closed on iPhone · respond on the desktop"
        default: "This answer is no longer available on iPhone · respond on the desktop"
        }
    }

    private func submitTitle(_ status: ToasttyInteractionAnswerStatus) -> String {
        if case .failed = status { return "Retry answer" }
        return "Submit answer"
    }

    private func isEditingDisabled(_ status: ToasttyInteractionAnswerStatus) -> Bool {
        switch status {
        case .editing, .failed: false
        case .submitting, .awaitingAgent, .unavailable, .resolved: true
        }
    }

    private func questionID(_ question: RemoteInteractionQuestion, suffix: String) -> String {
        "toastty-mobile-interaction-\(interaction.id.rawValue)-question-\(question.id)-\(suffix)"
    }

    private var kindLabel: String {
        switch interaction.kind {
        case .permission: "Permission request"
        case .question: "Question"
        case .structuredChoice: "Choose on Mac"
        case .freeForm: "Response requested"
        }
    }

    private var kindIcon: String {
        switch interaction.kind {
        case .permission: "lock.shield"
        case .question: "questionmark.bubble"
        case .structuredChoice: "list.bullet.circle"
        case .freeForm: "text.bubble"
        }
    }

    private var accentColor: Color {
        interaction.state == .pending ? ConversationDesignTokens.amber : ConversationDesignTokens.secondaryText
    }

    private var stateColor: Color {
        switch interaction.state {
        case .pending: ConversationDesignTokens.amberText
        case .resolved: ConversationDesignTokens.green
        case .superseded: ConversationDesignTokens.mutedText
        }
    }
}
