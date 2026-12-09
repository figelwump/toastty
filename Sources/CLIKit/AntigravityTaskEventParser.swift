import CoreState
import Foundation

enum AntigravityTaskEventParser {
    static let maximumPayloadByteCount = 16 * 1024 * 1024

    static func parse(sessionID: String, panelID: UUID?, payload: Data, isTitleCommand: Bool) throws -> [CLICommand] {
        guard payload.count <= maximumPayloadByteCount else {
            throw ToasttyCLIError.runtime("Antigravity event exceeds the supported size.")
        }
        guard let object = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any] else {
            throw ToasttyCLIError.runtime("Antigravity event is malformed.")
        }
        let nativeID: String?
        let transcript: String?
        let kind: AntigravityTaskEvent.Kind
        if isTitleCommand {
            nativeID = object["conversation_id"] as? String
            // agy reports a different path here from its native CLI hook
            // transcript. Only lifecycle hooks supply the resume path.
            transcript = nil
            if object["tool_confirmation_pending"] as? Bool == true {
                kind = .approval
            } else {
                switch object["agent_state"] as? String {
                case "authenticating": kind = .authenticating
                case "idle" where (object["task_count"] as? Int ?? 0) == 0: kind = .idle
                case "working", "tool_use", "reviewing": kind = .approvalCleared
                default: return []
                }
            }
        } else {
            nativeID = object["conversationId"] as? String
            transcript = object["transcriptPath"] as? String
            switch object["hookEventName"] as? String {
            case "SessionStart": kind = .started
            case "PreInvocation": kind = .invoking
            case "Stop":
                switch object["terminationReason"] as? String {
                case "USER_CANCELED": kind = .cancelled
                case "NO_TOOL_CALL", "TERMINAL_STEP_TYPE", "INJECTED_RESPONSE": kind = .stopped
                default: kind = .failed
                }
            default: return []
            }
        }
        guard let event = AntigravityTaskEvent(
            kind: kind, conversationID: nativeID,
            transcriptPath: transcript.map { ($0 as NSString).expandingTildeInPath },
            cwd: object["cwd"] as? String
        ) else { return [] }
        return [.sessionAntigravityTaskEvent(sessionID: sessionID, panelID: panelID, event: event)]
    }
}
