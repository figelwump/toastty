import RemoteProtocol
import Foundation

public struct ManagedAgentLaunchRequest: Codable, Equatable, Sendable {
    public let agent: AgentKind
    public let panelID: UUID
    public let argv: [String]
    public let cwd: String?
    public let environment: [String: String]
    public let preflightPolicy: ManagedAgentLaunchPreflightPolicy
    public let parentSessionID: String?
    public let codexCapabilityHint: ManagedCodexCapabilityHint?
    /// Whether `argv` carries the agent's first prompt, so the agent starts
    /// a turn as soon as it boots. Older clients omit this field.
    public let startsWithPrompt: Bool
    /// Whether this launch starts or resumes the coordinator's agent. Only
    /// Toastty's own coordinator launches set it. Older requests omit it.
    public let isCoordinator: Bool
    /// The launch goes on with the conversation that the panel's last agent
    /// had, by the caller's own record of it, so the panel keeps the
    /// identity that paired devices know the conversation by. Set only in
    /// this process, and not part of the request on the wire: a launch from
    /// the CLI proves the same with the panel's saved resume record.
    public var continuesPanelConversation = false

    private enum CodingKeys: String, CodingKey {
        case agent
        case panelID
        case argv
        case cwd
        case environment
        case preflightPolicy
        case parentSessionID
        case codexCapabilityHint
        case startsWithPrompt
        case isCoordinator
    }

    public init(
        agent: AgentKind,
        panelID: UUID,
        argv: [String],
        cwd: String?,
        environment: [String: String] = [:],
        preflightPolicy: ManagedAgentLaunchPreflightPolicy = .skip,
        parentSessionID: String? = nil,
        codexCapabilityHint: ManagedCodexCapabilityHint? = nil,
        startsWithPrompt: Bool = false,
        isCoordinator: Bool = false
    ) {
        self.agent = agent
        self.panelID = panelID
        self.argv = argv
        self.cwd = cwd
        self.environment = environment
        self.preflightPolicy = preflightPolicy
        self.parentSessionID = Self.normalizedOptionalText(parentSessionID)
        self.codexCapabilityHint = codexCapabilityHint
        self.startsWithPrompt = startsWithPrompt
        self.isCoordinator = isCoordinator
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        agent = try container.decode(AgentKind.self, forKey: .agent)
        panelID = try container.decode(UUID.self, forKey: .panelID)
        argv = try container.decode([String].self, forKey: .argv)
        cwd = try container.decodeIfPresent(String.self, forKey: .cwd)
        environment = try container.decodeIfPresent([String: String].self, forKey: .environment) ?? [:]
        preflightPolicy = try container.decodeIfPresent(
            ManagedAgentLaunchPreflightPolicy.self,
            forKey: .preflightPolicy
        ) ?? .skip
        parentSessionID = Self.normalizedOptionalText(
            try container.decodeIfPresent(String.self, forKey: .parentSessionID)
        )
        codexCapabilityHint = try container.decodeIfPresent(
            ManagedCodexCapabilityHint.self,
            forKey: .codexCapabilityHint
        )
        startsWithPrompt = try container.decodeIfPresent(Bool.self, forKey: .startsWithPrompt) ?? false
        isCoordinator = try container.decodeIfPresent(Bool.self, forKey: .isCoordinator) ?? false
    }
}

/// A best-effort hint from the process that resolved the real Codex executable.
/// Older clients omit this field, so the app must continue to resolve capabilities
/// from the launch argv when it is absent.
public struct ManagedCodexCapabilityHint: Codable, Equatable, Sendable {
    public let resolvedExecutablePath: String
    public let codexHomePath: String?
    public let processPath: String?

    public init(
        resolvedExecutablePath: String,
        codexHomePath: String? = nil,
        processPath: String? = nil
    ) {
        self.resolvedExecutablePath = resolvedExecutablePath
        self.codexHomePath = codexHomePath
        self.processPath = processPath
    }
}

private extension ManagedAgentLaunchRequest {
    static func normalizedOptionalText(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              trimmed.isEmpty == false else {
            return nil
        }
        return trimmed
    }
}

public enum ManagedAgentLaunchPreflightPolicy: String, Codable, Equatable, Sendable {
    case skip
    case interactive
}

public struct ManagedAgentLaunchPlan: Codable, Equatable, Sendable {
    public let sessionID: String
    public let agent: AgentKind
    public let panelID: UUID
    public let windowID: UUID
    public let workspaceID: UUID
    public let cwd: String?
    public let repoRoot: String?
    public let argv: [String]
    public let environment: [String: String]

    public init(
        sessionID: String,
        agent: AgentKind,
        panelID: UUID,
        windowID: UUID,
        workspaceID: UUID,
        cwd: String?,
        repoRoot: String?,
        argv: [String],
        environment: [String: String]
    ) {
        self.sessionID = sessionID
        self.agent = agent
        self.panelID = panelID
        self.windowID = windowID
        self.workspaceID = workspaceID
        self.cwd = cwd
        self.repoRoot = repoRoot
        self.argv = argv
        self.environment = environment
    }
}

public enum ManagedAgentLaunchPreparationKind: String, Codable, Equatable, Sendable {
    case plan
    case preflightRequired
}

public struct ManagedAgentLaunchPreparation: Codable, Equatable, Sendable {
    public let kind: ManagedAgentLaunchPreparationKind
    public let plan: ManagedAgentLaunchPlan?
    public let preflight: ManagedAgentLaunchPreflight?

    public init(plan: ManagedAgentLaunchPlan) {
        self.kind = .plan
        self.plan = plan
        self.preflight = nil
    }

    public init(preflight: ManagedAgentLaunchPreflight) {
        self.kind = .preflightRequired
        self.plan = nil
        self.preflight = preflight
    }
}

public struct ManagedAgentLaunchPreflight: Codable, Equatable, Sendable {
    public let token: String
    public let agent: AgentKind
    public let panelID: UUID
    public let windowID: UUID?
    public let title: String
    public let message: String
    public let canOpenSetup: Bool
    public let pollIntervalMilliseconds: Int

    public init(
        token: String,
        agent: AgentKind,
        panelID: UUID,
        windowID: UUID?,
        title: String,
        message: String,
        canOpenSetup: Bool,
        pollIntervalMilliseconds: Int
    ) {
        self.token = token
        self.agent = agent
        self.panelID = panelID
        self.windowID = windowID
        self.title = title
        self.message = message
        self.canOpenSetup = canOpenSetup
        self.pollIntervalMilliseconds = pollIntervalMilliseconds
    }
}

public enum ManagedAgentLaunchPreflightDecisionKind: String, Codable, Equatable, Sendable {
    case pending
    case runAnyway
    case setUpHooks
    case cancel
    case expired
    case notFound
}

public struct ManagedAgentLaunchPreflightDecision: Codable, Equatable, Sendable {
    public let kind: ManagedAgentLaunchPreflightDecisionKind
    public let message: String?

    public init(kind: ManagedAgentLaunchPreflightDecisionKind, message: String? = nil) {
        self.kind = kind
        self.message = message
    }
}
