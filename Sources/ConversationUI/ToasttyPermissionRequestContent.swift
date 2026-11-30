import RemoteProtocol
import SwiftUI

/// An agent's permission request: what it would do, and one button per decision.
/// The decision is the interaction's single question; a tap selects that one
/// option and sends it, the same way a question answer is sent.
struct ToasttyPermissionRequestContent: View {
    let interaction: RemotePendingInteraction
    let permission: RemotePermissionRequestDetail
    let decision: RemoteInteractionQuestion
    /// Present only while this device can still answer.
    let answerState: ToasttyInteractionAnswerState?
    let sentOptionID: String?
    /// Who gave the decision that the resolution names, when it says so.
    let answeredBy: RemoteInteractionAnswerer?
    /// The agent of the conversation, which the line of a sent decision names.
    let agent: AgentKind
    let readOnlyMessage: String
    let onChoose: (String) -> Void
    @Environment(\.toasttyTranscriptOptions) private var options
    @Environment(\.toasttyReaderDeviceID) private var readerDeviceID

    private static let previewMaximumHeight: CGFloat = 220

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(interaction.prompt)
                .conversationFont(.body)
                .foregroundStyle(ConversationDesignTokens.primaryText)
                .fixedSize(horizontal: false, vertical: true)
            if let description = permission.description, description.isEmpty == false,
               description != interaction.prompt {
                Text(description)
                    .conversationFont(.caption)
                    .foregroundStyle(ConversationDesignTokens.mutedText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            preview

            if let answerState {
                actions(answerState)
            } else {
                outcome
            }
        }
    }

    @ViewBuilder
    private var preview: some View {
        if permission.preview.isEmpty == false {
            VStack(alignment: .leading, spacing: 4) {
                ScrollView {
                    Text(permission.preview)
                        .conversationFont(.caption, monospaced: true)
                        .foregroundStyle(ConversationDesignTokens.secondaryText)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                }
                .frame(maxHeight: Self.previewMaximumHeight)
                .fixedSize(horizontal: false, vertical: true)
                .background(ConversationDesignTokens.raisedSurface)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .accessibilityIdentifier("toastty-mobile-permission-preview-\(interaction.id.rawValue)")
                if permission.previewTruncated {
                    Label(options.shortenedPreviewMessage, systemImage: "scissors")
                        .conversationFont(.caption)
                        .foregroundStyle(ConversationDesignTokens.amberText)
                }
            }
        }
    }

    private func actions(_ state: ToasttyInteractionAnswerState) -> some View {
        let enabled = state.connectionIsLive && Self.isChoosable(state.status)
        return VStack(alignment: .leading, spacing: 8) {
            ForEach(decision.options, id: \.id) { option in
                decisionButton(option, state: state, enabled: enabled)
            }
            statusView(state)
            if options.answeringDevice == .phone {
                Label("You can also respond on the desktop", systemImage: "desktopcomputer")
                    .conversationFont(.caption)
                    .foregroundStyle(ConversationDesignTokens.mutedText)
            }
        }
    }

    private func decisionButton(
        _ option: RemotePendingInteraction.Option,
        state: ToasttyInteractionAnswerState,
        enabled: Bool
    ) -> some View {
        let kind = ClaudeDecisionKind(optionID: option.id)
        let isSending = state.status == .submitting && sentOptionID == option.id
        return Button {
            onChoose(option.id)
        } label: {
            HStack(spacing: 8) {
                VStack(alignment: kind == .allowOnce ? .center : .leading, spacing: 2) {
                    Text(option.label)
                        .conversationFont(.subheadline, weight: .semibold)
                        .multilineTextAlignment(kind == .allowOnce ? .center : .leading)
                    if let detail = option.detail, detail.isEmpty == false, kind != .allowOnce {
                        Text(detail)
                            .conversationFont(.caption)
                            .opacity(0.8)
                            .multilineTextAlignment(.leading)
                    }
                }
                .frame(maxWidth: .infinity, alignment: kind == .allowOnce ? .center : .leading)
                if isSending { ProgressView().controlSize(.small) }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, minHeight: 36)
        }
        .modifier(DecisionButtonStyle(kind: kind))
        .disabled(enabled == false)
        .accessibilityIdentifier("toastty-mobile-permission-option-\(interaction.id.rawValue)-\(option.id)")
    }

    @ViewBuilder
    private func statusView(_ state: ToasttyInteractionAnswerState) -> some View {
        switch state.status {
        case .editing where state.connectionIsLive == false:
            Label("Reconnect to your Mac to respond", systemImage: "wifi.slash")
                .conversationFont(.caption)
                .foregroundStyle(ConversationDesignTokens.mutedText)
        case .submitting:
            Text("Sending…")
                .conversationFont(.caption)
                .foregroundStyle(ConversationDesignTokens.mutedText)
        case .awaitingAgent:
            Label(ToasttyInteractionOutcomeText.decisionSent(sentLabel, waitingFor: agent), systemImage: "hourglass")
                .conversationFont(.caption)
                .foregroundStyle(ConversationDesignTokens.amberText)
        case .failed(let message), .unavailable(let message):
            Label(message, systemImage: "exclamationmark.circle")
                .conversationFont(.caption)
                .foregroundStyle(ConversationDesignTokens.amberText)
                .fixedSize(horizontal: false, vertical: true)
        case .editing, .resolved:
            EmptyView()
        }
    }

    /// A resolution that names the decision gives the line: the answer
    /// that the agent took, and where it was given. Without it, no fact says
    /// which answer the agent took when another device answered at the same
    /// moment, so the device reports only what it sent.
    @ViewBuilder
    private var outcome: some View {
        if let takenOption {
            let allowed = ClaudeDecisionKind(optionID: takenOption.id) != .deny
            Label(
                ToasttyInteractionOutcomeText.line(
                    ToasttyInteractionOutcomeText.decision(optionID: takenOption.id, label: takenOption.label),
                    place: ToasttyInteractionOutcomeText.place(
                        of: answeredBy, reader: options.answeringDevice, readerDeviceID: readerDeviceID
                    )
                ),
                systemImage: allowed ? "checkmark.circle.fill" : "xmark.circle.fill"
            )
            .conversationFont(.caption, weight: .semibold)
            .foregroundStyle(allowed ? ConversationDesignTokens.green : ConversationDesignTokens.red)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("toastty-mobile-permission-decision-\(interaction.id.rawValue)")
        } else if let sentLabel {
            let device = options.answeringDevice == .phone
                ? (name: "iPhone", icon: "iphone") : (name: "this Mac", icon: "desktopcomputer")
            Label("Sent from \(device.name): \(sentLabel)", systemImage: device.icon)
                .conversationFont(.caption, weight: .semibold)
                .foregroundStyle(interaction.state == .pending
                    ? ConversationDesignTokens.amberText : ConversationDesignTokens.secondaryText)
        } else if interaction.state == .pending {
            Label(readOnlyMessage, systemImage: "desktopcomputer")
                .conversationFont(.caption, weight: .semibold)
                .foregroundStyle(ConversationDesignTokens.amberText)
        }
    }

    /// The option that the agent got, from a resolved request's resolution.
    private var takenOption: RemotePendingInteraction.Option? {
        guard interaction.state == .resolved,
              let answer = interaction.answers?.first(where: { $0.questionID == decision.id }),
              answer.selectedOptionIDs.count == 1 else { return nil }
        return decision.options.first { $0.id == answer.selectedOptionIDs[0] }
    }

    private var sentLabel: String? {
        guard let sentOptionID else { return nil }
        return decision.options.first { $0.id == sentOptionID }?.label
    }

    private static func isChoosable(_ status: ToasttyInteractionAnswerStatus) -> Bool {
        switch status {
        case .editing, .failed: true
        case .submitting, .awaitingAgent, .unavailable, .resolved: false
        }
    }
}

enum ClaudeDecisionKind {
    case allowOnce, alwaysAllow, deny

    init(optionID: String) {
        switch ClaudePermissionOptionID(rawValue: optionID) {
        case .allow: self = .allowOnce
        case .deny: self = .deny
        case nil: self = .alwaysAllow
        }
    }
}

/// Option IDs the Mac assigns to a Claude permission decision. Any other
/// option is one of Claude's "always allow" suggestions.
private enum ClaudePermissionOptionID: String {
    case allow
    case deny
}

private struct DecisionButtonStyle: ViewModifier {
    let kind: ClaudeDecisionKind

    func body(content: Content) -> some View {
        switch kind {
        case .allowOnce:
            content
                .buttonStyle(.borderedProminent)
                .tint(ConversationDesignTokens.amber)
                .foregroundStyle(ConversationDesignTokens.inkOnAmber)
        case .alwaysAllow:
            content
                .buttonStyle(.bordered)
                .tint(ConversationDesignTokens.amberText)
        case .deny:
            content
                .buttonStyle(.bordered)
                .tint(ConversationDesignTokens.red)
        }
    }
}
