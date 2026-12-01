import RemoteProtocol
import SwiftUI

/// The notice of a turn of the coordinator's direct session that a quit of
/// Toastty or of Claude Code cut off, as the Mac's chat says it above its
/// composer.
struct ToasttyCoordinatorCutOffNotice: Equatable {
    /// Names the notice on the Mac, for its two actions.
    var id: String
    /// The first line of the turn's message, as the Mac quotes it.
    var message: String
    /// The direct session's agent, as the Mac names it.
    var agentName: String = CoordinatorCutOffText.defaultAgentName
    /// This phone may send the message again or dismiss the notice.
    var canAct: Bool
    /// An action of this phone is on its way to the Mac.
    var isActing = false
    /// Why the last action did not work.
    var failure: String?

    var text: String { CoordinatorCutOffText.turnCutOff(message: message, agentName: agentName) }
}

enum ToasttyCoordinatorCutOffAction: Equatable {
    /// Sends the same text as a new message.
    case sendAgain
    /// Stops saying that the turn was cut off, on the Mac too.
    case dismiss
}

/// The cut-off turn's notice over the coordinator's chat, with Send Again
/// and Dismiss when this phone may act.
struct ToasttyCoordinatorCutOffNoticeView: View {
    let notice: ToasttyCoordinatorCutOffNotice
    let perform: (ToasttyCoordinatorCutOffAction) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(notice.text)
                .font(.caption)
                .foregroundStyle(ToasttyDesignTokens.amberText)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("toastty-mobile-coordinator-cut-off-text")
            if let failure = notice.failure {
                Label(failure, systemImage: "exclamationmark.circle")
                    .font(.caption)
                    .foregroundStyle(ToasttyDesignTokens.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("toastty-mobile-coordinator-cut-off-failure")
            }
            if notice.canAct {
                HStack(spacing: 10) {
                    button("Send Again", key: "send-again", isPrimary: true) { perform(.sendAgain) }
                    button("Dismiss", key: "dismiss", isPrimary: false) { perform(.dismiss) }
                }
                .disabled(notice.isActing)
                .opacity(notice.isActing ? 0.5 : 1)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("toastty-mobile-coordinator-cut-off")
    }

    private func button(_ title: String, key: String, isPrimary: Bool, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .font(.footnote.weight(.semibold))
            .foregroundStyle(isPrimary ? ToasttyDesignTokens.amber : ToasttyDesignTokens.secondaryText)
            .padding(.horizontal, 12)
            .frame(minHeight: 30)
            .background(isPrimary ? ToasttyDesignTokens.amber.opacity(0.12) : Color.clear, in: Capsule())
            .overlay {
                Capsule().strokeBorder(
                    isPrimary ? ToasttyDesignTokens.amber.opacity(0.35) : ToasttyDesignTokens.border, lineWidth: 1
                )
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("toastty-mobile-coordinator-cut-off-\(key)")
    }
}
