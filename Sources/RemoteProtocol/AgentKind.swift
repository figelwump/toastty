import Foundation

public struct AgentKind: RawRepresentable, Codable, Hashable, Equatable, Sendable {
    public let rawValue: String

    public init?(rawValue: String) {
        let normalized = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalized.isEmpty == false else { return nil }
        guard normalized == normalized.lowercased() else { return nil }

        let leading = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz")
        guard let firstScalar = normalized.unicodeScalars.first,
              leading.contains(firstScalar) else {
            return nil
        }

        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-_")
        guard normalized.unicodeScalars.dropFirst().allSatisfy(allowed.contains) else { return nil }
        self.rawValue = normalized
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let rawValue = try container.decode(String.self)
        guard let parsed = Self(rawValue: rawValue) else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid agent ID: \(rawValue)"
            )
        }
        self = parsed
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public static let claude = Self(rawValue: "claude")!
    public static let codex = Self(rawValue: "codex")!
    public static let cursor = Self(rawValue: "cursor")!
    public static let grok = Self(rawValue: "grok")!
    public static let antigravity = Self(rawValue: "antigravity")!
    public static let mimocode = Self(rawValue: "mimocode")!
    public static let opencode = Self(rawValue: "opencode")!
    public static let pi = Self(rawValue: "pi")!
    public static let processWatch = Self(rawValue: "process-watch")!
}

public extension AgentKind {
    /// The agent's name as Toastty writes it in a sentence on the Mac and
    /// on a paired phone: "Claude Code", "Codex".
    var productName: String {
        switch self {
        case .claude:
            return "Claude Code"
        case .codex:
            return "Codex"
        case .cursor:
            return "Cursor"
        case .grok:
            return "Grok Build"
        case .antigravity:
            return "Google Antigravity"
        case .mimocode:
            return "MiMo Code"
        case .opencode:
            return "OpenCode"
        case .pi:
            return "Pi"
        case .processWatch:
            return "Process Watch"
        default:
            return rawValue
                .split(separator: "-")
                .map { component in
                    component.prefix(1).uppercased() + component.dropFirst()
                }
                .joined(separator: " ")
        }
    }
}
