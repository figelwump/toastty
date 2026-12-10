import Foundation

/// The fields Toastty accepts from agy's hooks and title command. User
/// prompts, tool arguments, account identifiers, and raw errors stay in agy.
public struct AntigravityTaskEvent: Sendable, Equatable {
    public enum Kind: String, Sendable {
        case started, invoking, stopped, cancelled, failed
        case authenticating, idle, approval, approvalCleared

        public var isLifecycleHook: Bool {
            switch self {
            case .started, .invoking, .stopped, .cancelled, .failed: true
            case .authenticating, .idle, .approval, .approvalCleared: false
            }
        }
    }

    public let kind: Kind
    public let conversationID: String?
    public let transcriptPath: String?
    public let cwd: String

    public init?(kind: Kind, conversationID: String?, transcriptPath: String?, cwd: String?) {
        guard let cwd, Self.validPath(cwd) else { return nil }
        if let conversationID, !conversationID.isEmpty {
            guard let uuid = UUID(uuidString: conversationID) else { return nil }
            self.conversationID = uuid.uuidString.lowercased()
        } else {
            guard kind == .authenticating else { return nil }
            self.conversationID = nil
        }
        self.kind = kind
        self.cwd = cwd
        self.transcriptPath = transcriptPath.flatMap { Self.validPath($0) ? $0 : nil }
    }

    public init?(payload: [String: AutomationJSONValue]) {
        guard let rawKind = payload.string("kind"), let kind = Kind(rawValue: rawKind) else { return nil }
        self.init(
            kind: kind, conversationID: payload.string("conversationID"),
            transcriptPath: payload.string("transcriptPath"), cwd: payload.string("cwd")
        )
    }

    public var payload: [String: AutomationJSONValue] {
        var fields: [String: AutomationJSONValue] = ["kind": .string(kind.rawValue), "cwd": .string(cwd)]
        if let conversationID { fields["conversationID"] = .string(conversationID) }
        if let transcriptPath { fields["transcriptPath"] = .string(transcriptPath) }
        return fields
    }

    private static func validPath(_ value: String) -> Bool {
        value.hasPrefix("/") && value.utf8.count <= 4096 && !value.utf8.contains(0)
    }
}
