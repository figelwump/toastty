import Foundation
import RemoteProtocol

/// The coordinator's agent that ended by itself on the Mac, as the
/// Coordinator tab says it while the coordinator does not run.
struct ToasttyCoordinatorEndedAgent: Equatable {
    /// Why, as the Mac's chat says it: "Claude Code ended (status 9)."
    var reason: String
    /// The conversation that the Mac can go on with, which Resume names.
    /// `nil` when the Mac has no transcript to go on with.
    var resumableConversationID: RemoteConversationID?
    /// This phone may ask the Mac to go on: it has send access.
    var mayResume: Bool

    /// Resume shows on this phone.
    var offersResume: Bool { resumableConversationID != nil && mayResume }

    /// What the tab says under its title.
    var message: String {
        if offersResume {
            return "\(reason) Resume goes on with its conversation."
        }
        if resumableConversationID != nil {
            return "\(reason) Choose Resume or Restart Coordinator in the Mac's chat."
        }
        // Only the Mac can go on: Restart Coordinator, or a sign-in that
        // the reason names.
        return "\(reason) The coordinator starts on your Mac."
    }

    static let restartHint = "To start a new conversation, choose Restart Coordinator on your Mac."
}

/// How the Mac answered this phone's Resume of the coordinator.
enum ToasttyCoordinatorResumeOutcome: Equatable {
    /// The Mac starts the agent. The tab shows the chat once it runs.
    case requested
    /// The Mac did not start it, with what the tab says.
    case failed(String)

    static let unreachable = ToasttyCoordinatorResumeOutcome.failed("The Mac did not answer. Try again.")

    init(_ result: RemoteConversationQueueUpdateResult?) {
        self = switch result {
        case .updated, .unchanged, .stale:
            // Unchanged or stale: the coordinator's state changed on the
            // Mac since this phone read it, and the next read shows it.
            .requested
        case .sessionWritesDisabled:
            .failed("Remote input is off for the coordinator. Enable it on the Mac.")
        case .startNotAllowed:
            .failed("Your Mac didn't let this iPhone start the agent. Check Toastty → Settings → Remote Access on your Mac.")
        case .conversationNotFound, .failed:
            .failed("The Mac could not resume the coordinator.")
        case nil:
            .unreachable
        }
    }
}

extension HomeScreenController {
    func setCoordinatorEndedAgent(_ ended: ToasttyCoordinatorEndedAgent?) {
        guard coordinatorEndedAgent != ended else { return }
        coordinatorEndedAgent = ended
    }

    func installCoordinatorResume(
        _ resume: @escaping @MainActor (RemoteConversationID) async -> ToasttyCoordinatorResumeOutcome
    ) {
        sendCoordinatorResume = resume
    }

    /// Asks the Mac to go on with the conversation of the coordinator's
    /// ended agent, as Resume in the Mac's chat does.
    func resumeCoordinatorAgent() async -> ToasttyCoordinatorResumeOutcome {
        guard let ended = coordinatorEndedAgent, ended.offersResume,
              let conversationID = ended.resumableConversationID else {
            return .failed("The coordinator's state changed on the Mac.")
        }
        if let sendCoordinatorResume {
            return await sendCoordinatorResume(conversationID)
        }
        guard runtimeMode == .fixture else { return .unreachable }
#if DEBUG
        // A pause that stands in for the Mac's answer.
        try? await Task.sleep(for: .milliseconds(300))
        if ProcessInfo.processInfo.environment["TOASTTY_MOBILE_FIXTURE_COORDINATOR_ENDED_RESUME"] == "fails" {
            return ToasttyCoordinatorResumeOutcome(.failed)
        }
#endif
        return .requested
    }
}
