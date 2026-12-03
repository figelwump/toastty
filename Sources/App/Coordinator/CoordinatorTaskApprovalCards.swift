import ConversationUI
import CoreState
import RemoteProtocol
import SwiftUI

/// Approval questions belong to the task store and can be answered even
/// when the Coordinator agent is busy or its permission check is blocked.
struct CoordinatorTaskApprovalCards: View {
    let items: [TaskBoardItem]
    let coordinator: TaskCoordinator
    @ObservedObject var webhooks: TaskWebhookService
    @ObservedObject var sessionRuntimeStore: SessionRuntimeStore
    /// Reply: the user's words about the task's question go to the
    /// coordinator, which passes them on. `nil` shows no Reply.
    var reply: ((TaskRecord, TaskReplyRequest) -> Void)?
    @Environment(\.conversationTextScale) private var textScale
    @State private var selectedTaskID: UUID?

    var body: some View {
        let now = Date()
        let records = items.compactMap(\.record).filter { record in
            if record.pendingApprovalRequest != nil || record.fleetAnswerGrant != nil {
                return coordinator.finishedReason(record) == nil
            }
            return record.lastApprovalAnswer.map {
                $0.delivery == .sentUnconfirmed
                    && now.timeIntervalSince($0.answeredAt) < TaskApprovalAnswer.questionLifetime
            } ?? false
        }
        if let index = records.firstIndex(where: { $0.id == selectedTaskID }) ?? records.indices.first {
            let record = records[index]
            let conversationStatus = record.pendingApprovalRequest.map {
                coordinator.approvalConversationStatus(of: record, for: $0)
            } ?? .available
            Card(
                record: record,
                position: records.count > 1 ? (index + 1, records.count) : nil,
                step: { offset in
                    selectedTaskID = records[(index + offset + records.count) % records.count].id
                },
                coordinator: coordinator,
                webhooks: webhooks,
                conversationStatus: conversationStatus,
                reply: reply,
                textScale: textScale
            )
            .id(record.id)
        }
    }

    /// A neutral card with a thin amber edge and a shield: the label
    /// PERMISSION, the task that asks as its chip, the question as
    /// Markdown, and one prominent action. It has no colored band, so it
    /// does not read as one of the coordinator's message cards, such as a
    /// question card.
    private struct Card: View {
        let record: TaskRecord
        /// The card's place among the tasks that wait, when more than one does.
        let position: (index: Int, count: Int)?
        let step: (Int) -> Void
        let coordinator: TaskCoordinator
        let webhooks: TaskWebhookService
        let conversationStatus: TaskCoordinator.ApprovalConversationStatus
        let reply: ((TaskRecord, TaskReplyRequest) -> Void)?
        let textScale: Double
        @State private var candidate: GrantCandidate?
        @State private var error: String?
        @State private var questionHeight: CGFloat = 0
        @State private var showsWholeQuestion = false

        private struct GrantCandidate {
            let questionID: UUID
            let grant: TaskFleetAnswerGrant
        }

        /// A longer question shows this much and a Show All button, so the
        /// buttons stay in view.
        private var collapsedQuestionHeight: CGFloat { 120 * textScale }
        private var expandedQuestionHeight: CGFloat { 360 * textScale }

        private var taskLink: String {
            CoordinatorTaskLink.markdown(taskID: record.id, title: record.title)
        }

        /// The answer that the card shows in place of its buttons: one to the
        /// open question, or one whose delivery is still in doubt.
        private var shownAnswer: TaskApprovalAnswer? {
            guard let answer = record.lastApprovalAnswer, answer.delivery != .cancelled else { return nil }
            if let request = record.pendingApprovalRequest {
                return answer.questionID == request.approvalID ? answer : nil
            }
            return answer.delivery == .sentUnconfirmed ? answer : nil
        }

        private var openQuestion: (request: TaskReplyRequest, questionID: UUID)? {
            guard shownAnswer == nil, let request = record.pendingApprovalRequest,
                  let questionID = request.approvalID else { return nil }
            return (request, questionID)
        }

        var body: some View {
            let open = openQuestion
            VStack(alignment: .leading, spacing: 9) {
                if let open {
                    header
                    question(open.request)
                    if let message = conversationStatus.message {
                        Text(message)
                            .font(.system(size: 12 * textScale))
                            .foregroundStyle(ConversationDesignTokens.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("coordinator.task-approval.conversation-status")
                    } else {
                        actions(open.request, questionID: open.questionID)
                    }
                } else {
                    HStack(alignment: .top, spacing: 8) {
                        if let answer = shownAnswer {
                            answerSummary(answer)
                        } else {
                            ConversationMarkdownText(taskLink)
                        }
                        Spacer(minLength: 0)
                        pager
                    }
                }
                if let grant = record.fleetAnswerGrant {
                    HStack {
                        Text("Bot access for website \(grant.scope.version) · \(grant.webhookName)")
                            .font(.system(size: 12 * textScale))
                            .foregroundStyle(ConversationDesignTokens.secondaryText)
                        Button("Revoke bot access") {
                            perform { try coordinator.revokeFleetAnswers(taskID: record.id, grant: grant) }
                        }
                    }
                }
                if let error, error != conversationStatus.message {
                    Label(error, systemImage: "exclamationmark.circle")
                        .font(.system(size: 12 * textScale))
                        .foregroundStyle(ConversationDesignTokens.amberText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, open == nil ? 14 : 16)
            .padding(.trailing, 14)
            .padding(.top, open == nil ? 10 : 11)
            .padding(.bottom, open == nil ? 10 : 12)
            .background(ConversationDesignTokens.raisedSurface)
            .overlay(alignment: .leading) {
                if open != nil {
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                        .fill(ConversationDesignTokens.amber)
                        .frame(width: 3)
                        .padding(.vertical, 10)
                }
            }
            .overlay {
                RoundedRectangle(cornerRadius: ConversationDesignTokens.cardCornerRadius, style: .continuous)
                    .stroke(ConversationDesignTokens.border)
            }
            .clipShape(RoundedRectangle(cornerRadius: ConversationDesignTokens.cardCornerRadius, style: .continuous))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("coordinator.task-approval")
            .onChange(of: open?.questionID) {
                candidate = nil
                error = nil
            }
            .onChange(of: conversationStatus) {
                candidate = nil
                error = nil
            }
            .confirmationDialog(
                "Allow \(candidate?.grant.webhookName ?? "this bot") to answer?",
                isPresented: Binding(get: { candidate != nil }, set: { if $0 == false { candidate = nil } }),
                presenting: candidate
            ) { candidate in
                Button("Allow these checks") {
                    perform {
                        try coordinator.grantFleetAnswers(taskID: record.id, questionID: candidate.questionID, grant: candidate.grant)
                    }
                }
            } message: { candidate in
                Text(candidate.grant.scope.detail + " This applies to matching questions in this task. You can revoke access here.")
            }
        }

        /// The shield, PERMISSION and the task that asks on one line, or the
        /// task under them when the card is narrow.
        private var header: some View {
            let from = ConversationMarkdownText("from \(taskLink)", textColor: ConversationDesignTokens.secondaryText)
            return ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    kind
                    from.fixedSize()
                    pager
                    Spacer(minLength: 6)
                    waiting
                }
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        kind
                        pager
                        Spacer(minLength: 6)
                        waiting
                    }
                    from
                }
            }
        }

        private var kind: some View {
            HStack(spacing: 7) {
                Image(systemName: "checkmark")
                    .font(.system(size: 8 * textScale, weight: .heavy))
                    .foregroundStyle(ConversationDesignTokens.amber)
                    .frame(width: 18 * textScale, height: 18 * textScale)
                    .overlay(Circle().stroke(ConversationDesignTokens.amber, lineWidth: 1.5))
                    .accessibilityHidden(true)
                Text("PERMISSION")
                    .font(.system(size: 10.5 * textScale, weight: .semibold, design: .monospaced))
                    .foregroundStyle(ConversationDesignTokens.amberText)
                    .fixedSize()
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Permission request")
        }

        private var waiting: some View {
            Text(conversationStatus == .needsNewRequest ? "Needs a new request" : "waiting")
                .font(.system(size: 10 * textScale, weight: .semibold, design: .monospaced))
                .foregroundStyle(ConversationDesignTokens.amberText)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(ConversationDesignTokens.amber.opacity(0.12), in: Capsule())
                .fixedSize()
        }

        /// Steps between the tasks that wait, when more than one does.
        @ViewBuilder
        private var pager: some View {
            if let position {
                HStack(spacing: 2) {
                    Button { step(-1) } label: { Image(systemName: "chevron.left") }
                        .accessibilityLabel("Previous task question")
                    Text("\(position.index) of \(position.count)")
                        .monospacedDigit()
                    Button { step(1) } label: { Image(systemName: "chevron.right") }
                        .accessibilityLabel("Next task question")
                }
                .buttonStyle(.plain)
                .font(.system(size: 11 * textScale, weight: .semibold))
                .foregroundStyle(ConversationDesignTokens.secondaryText)
                .accessibilityIdentifier("coordinator.task-approval.pager")
            }
        }

        /// The question as Markdown, so code spans and paragraphs read as
        /// such. A long one is cut to its first lines until Show All.
        @ViewBuilder
        private func question(_ request: TaskReplyRequest) -> some View {
            let content = VStack(alignment: .leading, spacing: 8) {
                ConversationMarkdownText(request.question ?? "", showsLinkAddresses: true)
                if let scope = request.fleetChecks {
                    Text(scope.detail)
                        .font(.system(size: 12 * textScale))
                        .foregroundStyle(ConversationDesignTokens.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { questionHeight = $0 }
            // A question only a little longer than the cut shows whole.
            let isLong = questionHeight > collapsedQuestionHeight + 30 * textScale
            if isLong == false || (showsWholeQuestion && questionHeight <= expandedQuestionHeight) {
                content
            } else {
                ScrollView { content }
                    .frame(height: showsWholeQuestion ? expandedQuestionHeight : collapsedQuestionHeight)
                    .overlay(alignment: .bottom) {
                        if showsWholeQuestion == false {
                            LinearGradient(
                                colors: [ConversationDesignTokens.raisedSurface.opacity(0),
                                         ConversationDesignTokens.raisedSurface],
                                startPoint: .top, endPoint: .bottom
                            )
                            .frame(height: 28 * textScale)
                            .allowsHitTesting(false)
                        }
                    }
            }
            if isLong {
                Button(showsWholeQuestion ? "Show less" : "Show all") { showsWholeQuestion.toggle() }
                    .buttonStyle(.plain)
                    .font(.system(size: 12 * textScale, weight: .medium))
                    .foregroundStyle(ConversationDesignTokens.amberText)
                    .accessibilityIdentifier("coordinator.task-approval.show-all")
            }
        }

        private func actions(_ request: TaskReplyRequest, questionID: UUID) -> some View {
            let note = Text("Approve and Decline go to the task’s agent.")
                .font(.system(size: 12 * textScale))
                .foregroundStyle(ConversationDesignTokens.mutedText)
            return ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    buttons(request, questionID: questionID)
                    note.padding(.leading, 4)
                }
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) { buttons(request, questionID: questionID) }
                    note
                }
                VStack(alignment: .leading, spacing: 8) {
                    buttons(request, questionID: questionID)
                    note
                }
            }
        }

        @ViewBuilder
        private func buttons(_ request: TaskReplyRequest, questionID: UUID) -> some View {
            Button(request.fleetChecks == nil ? "Approve" : "Approve these checks") {
                perform { try coordinator.answerApproval(taskID: record.id, questionID: questionID, decision: .approve) }
            }
            .buttonStyle(CardButtonStyle(isPrimary: true, textScale: textScale))
            .accessibilityIdentifier("coordinator.task-approval.approve")
            Button("Decline") {
                perform { try coordinator.answerApproval(taskID: record.id, questionID: questionID, decision: .decline) }
            }
            .buttonStyle(CardButtonStyle(isPrimary: false, textScale: textScale))
            .accessibilityIdentifier("coordinator.task-approval.decline")
            if let reply {
                Button {
                    reply(record, request)
                } label: {
                    Label("Reply", systemImage: "arrowshape.turn.up.left")
                }
                .buttonStyle(CardButtonStyle(isPrimary: false, textScale: textScale))
                .help("Reply to the coordinator about this question")
                .accessibilityIdentifier("coordinator.task-approval.reply")
            }
            if let scope = request.fleetChecks {
                let eligible = webhooks.webhooks.compactMap { webhooks.fleetAnswerGrant(for: $0, task: record, scope: scope) }
                if eligible.isEmpty == false {
                    Menu("Allow a bot to answer") {
                        ForEach(eligible, id: \.webhookID) { grant in
                            Button(grant.webhookName) { candidate = GrantCandidate(questionID: questionID, grant: grant) }
                        }
                    }
                    .fixedSize()
                    .accessibilityIdentifier("coordinator.task-approval.allow-bot")
                }
            }
        }

        /// What was answered, for which task, and where the answer is. The
        /// first line of the question says what the answer was to.
        private func answerSummary(_ answer: TaskApprovalAnswer) -> some View {
            let approved = answer.decision == .approve
            let status: String? = switch answer.delivery {
            case .queued:
                conversationStatus == .checking ? conversationStatus.message : "Waiting for the task’s prompt."
            case .sentUnconfirmed: "Toastty could not confirm that the task received it. Check the task’s terminal."
            case .sent, .cancelled: nil
            }
            let firstLine = answer.question.split(whereSeparator: \.isNewline).first.map(String.init) ?? answer.question
            return VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .center, spacing: 7) {
                    Image(systemName: approved ? "checkmark" : "xmark")
                        .font(.system(size: 12 * textScale, weight: .bold))
                        .foregroundStyle(approved ? ConversationDesignTokens.green : ConversationDesignTokens.mutedText)
                        .accessibilityHidden(true)
                    ConversationMarkdownText(
                        "\(approved ? "Approved" : "Declined") \(answer.displaySource) for \(taskLink)",
                        textColor: ConversationDesignTokens.secondaryText
                    )
                }
                Text(Self.inlineMarkdown(firstLine))
                    .font(.system(size: 12 * textScale))
                    .foregroundStyle(ConversationDesignTokens.mutedText)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let status {
                    Text(status)
                        .font(.system(size: 12 * textScale))
                        .foregroundStyle(ConversationDesignTokens.amberText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }

        /// One line of Markdown as styled text, such as a code span in
        /// monospace without its backticks.
        private static func inlineMarkdown(_ line: String) -> AttributedString {
            (try? AttributedString(
                markdown: line, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
            )) ?? AttributedString(line)
        }

        private func perform(_ action: () throws -> Void) {
            do {
                try action()
                error = nil
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

/// Approve filled in amber and Decline outlined. A system bordered button
/// turns gray in a window that is not key, and Approve must stay the one
/// prominent action wherever the chat is.
private struct CardButtonStyle: ButtonStyle {
    let isPrimary: Bool
    let textScale: Double

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        configuration.label
            .font(.system(size: 13 * textScale, weight: .semibold))
            .foregroundStyle(isPrimary ? ConversationDesignTokens.inkOnAmber : ConversationDesignTokens.primaryText)
            .padding(.horizontal, 13 * textScale)
            .frame(minHeight: 26 * textScale)
            .background(isPrimary ? ConversationDesignTokens.amber : Color.white.opacity(0.07), in: shape)
            .overlay { shape.stroke(isPrimary ? Color.clear : Color.white.opacity(0.12)) }
            .opacity(configuration.isPressed ? 0.75 : 1)
            .contentShape(shape)
            .fixedSize()
    }
}

private extension TaskRecord {
    /// The receipt stays in the task store for the receiving agent to verify.
    var pendingApprovalRequest: TaskReplyRequest? {
        guard let request = replyRequest, let questionID = request.approvalID else { return nil }
        if let answer = lastApprovalAnswer, answer.questionID == questionID, answer.delivery == .sent {
            return nil
        }
        return request
    }
}
