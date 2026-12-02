import Foundation

/// The cause of a failed direct Claude turn. This is independent of the
/// terminal's model recovery rules.
public enum ClaudeStreamFailure: Equatable, Sendable {
    case signedOut
    case accessDenied(httpStatus: Int)
    case quotaExhausted(resetsAt: Date?)
    case transient(httpStatus: Int?)
    case unknown

    public var kind: String {
        switch self {
        case .signedOut: "signed_out"
        case .accessDenied: "access_denied"
        case .quotaExhausted: "quota_exhausted"
        case .transient: "transient"
        case .unknown: "unknown"
        }
    }

    public var message: String {
        switch self {
        case .signedOut:
            "Claude Code lost its Claude plan sign-in. Sign in to continue this conversation."
        case .accessDenied(let status):
            "Claude denied access (HTTP \(status))."
        case .quotaExhausted(let resetsAt):
            if let resetsAt {
                "Claude reached its usage limit. It resets \(resetsAt.formatted(date: .abbreviated, time: .shortened))."
            } else {
                "Claude reached its usage limit."
            }
        case .transient:
            "Claude had a temporary provider failure."
        case .unknown:
            "Claude did not complete the turn."
        }
    }

    var stopsPlanSession: Bool {
        switch self {
        case .signedOut, .accessDenied: true
        default: false
        }
    }
}

/// Error facts from the root stream before its result. A retry alone does
/// not end a turn. A limit notification alone does not explain a failure.
struct ClaudeStreamFailureEvidence: Sendable {
    struct Assistant: Sendable {
        let frameID: String?
        let messageIDs: Set<String>
        let error: String?
        let httpStatus: Int?
        let text: String?
        let quota: Bool
        let reset: Date?

        init(_ frame: [String: Any], messageIDs: [String], at date: Date) {
            frameID = frame["uuid"] as? String
            self.messageIDs = Set(messageIDs)
            error = frame["error"] as? String
            httpStatus = frame["api_error_status"] as? Int
            let message = frame["message"] as? [String: Any]
            let blocks = message?["content"] as? [[String: Any]]
            text = blocks?.compactMap { block in
                block["type"] as? String == "text" ? block["text"] as? String : nil
            }.joined(separator: "\n")
            let notice = error == "rate_limit" ? ClaudeStreamFailureEvidence.limitNotice(text) : nil
            quota = frame["api_error"] as? String == "usage_limit_reached" || notice != nil
            reset = ClaudeStreamFailureEvidence.resetDate(in: frame, at: date)
                ?? notice.flatMap { ClaudeFableQuota.resetDate(fromLimitNotice: $0, at: date) }
        }
    }

    private var assistants: [Assistant] = []
    var deniedOnRetry = false
    // Claude can report simultaneous windows. The reset is known only
    // when every blocking window still has one.
    private var rejectedLimits: [String: Date?] = [:]

    mutating func observeAssistant(_ frame: [String: Any], messageIDs: [String], at date: Date) {
        let assistant = Assistant(frame, messageIDs: messageIDs, at: date)
        if let id = assistant.frameID, assistants.contains(where: { $0.frameID == id }) { return }
        assistants.append(assistant)
    }

    func assistant(answering resultIDs: [String]) -> Assistant? {
        if resultIDs.isEmpty {
            // With no result IDs, an assistant can identify the send only
            // if all identified failures name the same messages.
            let identified = assistants.filter { !$0.messageIDs.isEmpty }
            guard Set(identified.map(\.messageIDs)).count <= 1 else { return nil }
            return identified.last ?? assistants.last
        }
        let ids = Set(resultIDs)
        if let matching = assistants.last(where: { !$0.messageIDs.isDisjoint(with: ids) }) {
            return matching
        }
        return assistants.last(where: { $0.messageIDs.isEmpty })
    }

    mutating func observeLimit(_ frame: [String: Any], at date: Date) {
        guard let info = frame["rate_limit_info"] as? [String: Any],
              let window = info["rateLimitType"] as? String else { return }
        let status = info["status"] as? String
        let overage = info["overageStatus"] as? String
        let canUseOverage = overage == "allowed" || overage == "allowed_warning"
            || info["isUsingOverage"] as? Bool == true || info["overageInUse"] as? Bool == true
        if status == "rejected", !canUseOverage {
            rejectedLimits[window] = .some(Self.resetDate(info, at: date))
        } else if status == "allowed" || status == "allowed_warning" || canUseOverage {
            rejectedLimits.removeValue(forKey: window)
        }
    }

    func failure(
        for result: [String: Any], assistant: Assistant?, at date: Date
    ) -> ClaudeStreamFailure {
        let status = (result["api_error_status"] as? Int) ?? assistant?.httpStatus
        if status == 401 || status == 403, let status { return .accessDenied(httpStatus: status) }
        if status == nil, deniedOnRetry, assistant?.error == "authentication_failed" {
            return .accessDenied(httpStatus: 403)
        }
        if let status, (500..<600).contains(status) { return .transient(httpStatus: status) }
        // The CLI's local diagnostic is distinct from the generic
        // authentication_failed it also writes for HTTP denials.
        if status == nil, assistant?.error == "authentication_failed", Self.isSignedOut(assistant?.text) {
            return .signedOut
        }
        if status == nil || status == 429 {
            let terminalReason = result["terminal_reason"] as? String
            let notice = terminalReason == "api_error" ? Self.limitNotice(result["result"] as? String) : nil
            let activeLimits = rejectedLimits.values.filter { $0.map { $0 > date } ?? true }
            let resets = activeLimits.compactMap { $0 }
            let windowReset = resets.count == activeLimits.count ? resets.max() : nil
            if assistant?.quota == true || result["api_error"] as? String == "usage_limit_reached" || notice != nil
                || (terminalReason == "blocking_limit" && !activeLimits.isEmpty) {
                let namedReset = Self.resetDate(in: result, at: date)
                    ?? assistant?.reset.flatMap { $0 > date ? $0 : nil }
                    ?? notice.flatMap { ClaudeFableQuota.resetDate(fromLimitNotice: $0, at: date) }
                let reset = activeLimits.count > 1 ? windowReset : windowReset ?? namedReset
                return .quotaExhausted(resetsAt: reset)
            }
        }
        if status == nil, assistant?.error == "server_error" {
            return .transient(httpStatus: nil)
        }
        return .unknown
    }

    private static func isSignedOut(_ text: String?) -> Bool {
        text == "Not logged in · Please run /login"
    }

    private static func limitNotice(_ text: String?) -> String? {
        guard let text else { return nil }
        let title = text.components(separatedBy: " · ").first?
            .replacingOccurrences(of: "’", with: "'")
        switch title {
        case "You've hit your limit", "You've hit your session limit", "You've hit your weekly limit",
             "You've hit your Fable limit":
            return text
        default:
            return nil
        }
    }

    private static func resetDate(_ info: [String: Any]?, at date: Date) -> Date? {
        guard let seconds = info?["resetsAt"] as? Double, seconds.isFinite else { return nil }
        let reset = Date(timeIntervalSince1970: seconds)
        return reset > date ? reset : nil
    }

    private static func resetDate(in frame: [String: Any], at date: Date) -> Date? {
        let parameters = frame["api_error_params"] as? [String: Any]
        return resetDate(parameters?["rate_limit_info"] as? [String: Any], at: date)
    }
}
