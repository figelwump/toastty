import CoreState
import Foundation

/// One agy terminal launch owns one conversation. The title command observes
/// the interactive prompt and approval dialog, while hooks report execution.
struct AntigravityTaskState {
    private enum Phase {
        case starting, idle, working, approval, stopping, promptIdle
    }

    private var phase = Phase.starting
    private var conversationID: String?
    let hookWorkspacePath: String?

    init(expectedConversationID: String?, hookWorkspaceDirectory: URL) {
        conversationID = expectedConversationID
        hookWorkspacePath = ManagedAgentExecutableResolver.canonicalPath(for: hookWorkspaceDirectory.path)
    }

    struct Update {
        var status: SessionStatus?
    }

    mutating func apply(_ event: AntigravityTaskEvent) -> Update? {
        if event.kind == .authenticating {
            guard phase == .starting, event.conversationID == nil else { return nil }
            return Update(status: SessionStatus(kind: .idle, summary: "Sign in to Antigravity"))
        }
        guard let nativeID = event.conversationID,
              conversationID == nil || conversationID == nativeID else { return nil }
        // Only an identity report from the launch itself can claim a new
        // conversation. A late tool, approval, or Stop event cannot claim it.
        if conversationID == nil {
            guard event.kind == .started else { return nil }
            conversationID = nativeID
        }
        let status: SessionStatus?
        switch (phase, event.kind) {
        case (.starting, .started):
            status = SessionStatus(kind: .idle, summary: "Waiting")
        case (.starting, .idle):
            phase = .idle
            status = SessionStatus(kind: .idle, summary: "Waiting")
        case (.starting, .invoking), (.idle, .invoking), (.stopping, .invoking), (.promptIdle, .invoking):
            phase = .working
            status = SessionStatus(kind: .working, summary: "Working")
        case (.working, .approval):
            phase = .approval
            status = SessionStatus(kind: .needsApproval, summary: "Antigravity needs approval")
        case (.approval, .approvalCleared):
            phase = .working
            status = SessionStatus(kind: .working, summary: "Working")
        case (.working, .stopped), (.approval, .stopped):
            // Other Stop hooks can extend execution, and agy can have work
            // in the background. Its idle title confirms it is done.
            phase = .stopping
            status = SessionStatus(kind: .working, summary: "Working")
        case (.working, .idle), (.approval, .idle):
            phase = .promptIdle
            status = nil
        case (.stopping, .idle), (.promptIdle, .stopped):
            phase = .idle
            status = SessionStatus(kind: .ready, summary: "Ready")
        case (.starting, .cancelled), (.working, .cancelled), (.approval, .cancelled),
             (.stopping, .cancelled), (.promptIdle, .cancelled):
            phase = .idle
            status = SessionStatus(kind: .idle, summary: "Cancelled")
        case (.starting, .failed), (.working, .failed), (.approval, .failed),
             (.stopping, .failed), (.promptIdle, .failed), (.idle, .failed):
            phase = .idle
            status = SessionStatus(kind: .error, summary: "Antigravity stopped", detail: "See the task terminal")
        default:
            status = nil
        }
        return Update(status: status)
    }
}
