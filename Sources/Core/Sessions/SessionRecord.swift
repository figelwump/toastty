import RemoteProtocol
import Foundation

public struct HunkRef: Codable, Equatable, Hashable, Sendable {
    public var filePath: String
    public var oldStart: Int
    public var oldLength: Int
    public var newStart: Int
    public var newLength: Int

    public init(filePath: String, oldStart: Int, oldLength: Int, newStart: Int, newLength: Int) {
        self.filePath = filePath
        self.oldStart = oldStart
        self.oldLength = oldLength
        self.newStart = newStart
        self.newLength = newLength
    }
}

public struct SessionRecord: Codable, Equatable, Sendable {
    public var sessionID: String
    public var agent: AgentKind
    public var panelID: UUID
    public var windowID: UUID
    public var workspaceID: UUID
    public var parentSessionID: String?
    public var isFlaggedForLater: Bool
    public var usesSessionStatusNotifications: Bool
    /// Runtime-only. This session owns its pane while its saved agent starts.
    public var isStartingRestore = false
    public var status: SessionStatus?
    public var statusUpdatedAt: Date?
    /// When the agent itself last reported a status. Toastty's own changes,
    /// such as collapsing a read `ready` to `idle`, move `statusUpdatedAt`
    /// but not this. Runtime-only, like `statusUpdatedAt`.
    public var agentStatusUpdatedAt: Date?
    /// When the session last moved between its states: at rest (`idle` or
    /// `ready`), working, waiting for an approval, and error. Unlike
    /// `statusUpdatedAt`, a report that repeats the state, or the collapse
    /// of a read `ready` to `idle`, does not move it. `nil` while the
    /// session has been at rest since it started. Runtime-only.
    public var stateChangedAt: Date?
    public var backgroundActivitiesByID: [String: SessionBackgroundActivity]
    /// Provider work outside agents, such as background shells, that the
    /// session still waits on. Kept in the provider's reported order.
    public var pendingBackgroundTasks: [SessionPendingBackgroundTask]
    public var lastActivityFinishedAt: Date?
    /// When the session's reported status last became `.working`, i.e. the
    /// start of the current turn. `startedAt` covers the whole session and
    /// `updatedAt` is rewritten on every status change, so neither answers
    /// "how long has this turn been running".
    public var turnStartedAt: Date?
    /// How long the previous turn took, for rows that are now at rest.
    public var lastTurnDuration: TimeInterval?
    /// When the previous turn ended. Like the other turn timing, it is
    /// runtime-only: a restored session has not finished a turn yet.
    public var lastTurnEndedAt: Date?
    public var displayTitleOverride: String?
    /// The short name the provider CLI generated for this session (Claude's
    /// `ai-title`, Codex's `thread_name`). Kept separate from
    /// `displayTitleOverride` so a caller-supplied or user-chosen title still
    /// wins, and so process-watch rows and automation keep owning that field.
    public var providerSessionName: String?
    public var repoRoot: String?
    public var cwd: String?
    public var touchedFiles: [String]
    public var touchedHunks: [HunkRef]
    public var scopedWorkspaceIDs: Set<UUID>?
    public var startedAt: Date
    public var updatedAt: Date
    public var stoppedAt: Date?

    public init(
        sessionID: String,
        agent: AgentKind,
        panelID: UUID,
        windowID: UUID,
        workspaceID: UUID,
        parentSessionID: String? = nil,
        isFlaggedForLater: Bool = false,
        usesSessionStatusNotifications: Bool = false,
        status: SessionStatus? = nil,
        statusUpdatedAt: Date? = nil,
        backgroundActivitiesByID: [String: SessionBackgroundActivity] = [:],
        pendingBackgroundTasks: [SessionPendingBackgroundTask] = [],
        lastActivityFinishedAt: Date? = nil,
        turnStartedAt: Date? = nil,
        lastTurnDuration: TimeInterval? = nil,
        lastTurnEndedAt: Date? = nil,
        displayTitleOverride: String? = nil,
        providerSessionName: String? = nil,
        repoRoot: String? = nil,
        cwd: String? = nil,
        touchedFiles: [String] = [],
        touchedHunks: [HunkRef] = [],
        scopedWorkspaceIDs: Set<UUID>? = nil,
        startedAt: Date,
        updatedAt: Date,
        stoppedAt: Date? = nil
    ) {
        self.sessionID = sessionID
        self.agent = agent
        self.panelID = panelID
        self.windowID = windowID
        self.workspaceID = workspaceID
        self.parentSessionID = Self.normalizedOptionalText(parentSessionID)
        self.isFlaggedForLater = isFlaggedForLater
        self.usesSessionStatusNotifications = usesSessionStatusNotifications
        self.status = status
        self.statusUpdatedAt = statusUpdatedAt
        self.backgroundActivitiesByID = backgroundActivitiesByID
        self.pendingBackgroundTasks = pendingBackgroundTasks
        self.lastActivityFinishedAt = lastActivityFinishedAt
        self.turnStartedAt = turnStartedAt
        self.lastTurnDuration = lastTurnDuration
        self.lastTurnEndedAt = lastTurnEndedAt
        self.displayTitleOverride = Self.normalizedOptionalText(displayTitleOverride)
        self.providerSessionName = Self.normalizedOptionalText(providerSessionName)
        self.repoRoot = repoRoot
        self.cwd = cwd
        self.touchedFiles = touchedFiles
        self.touchedHunks = touchedHunks
        self.scopedWorkspaceIDs = scopedWorkspaceIDs
        self.startedAt = startedAt
        self.updatedAt = updatedAt
        self.stoppedAt = stoppedAt
    }

    public var isActive: Bool {
        stoppedAt == nil
    }

    public var pendingBackgroundTaskCount: Int {
        pendingBackgroundTasks.count
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        sessionID = try container.decode(String.self, forKey: .sessionID)
        agent = try container.decode(AgentKind.self, forKey: .agent)
        panelID = try container.decode(UUID.self, forKey: .panelID)
        windowID = try container.decode(UUID.self, forKey: .windowID)
        workspaceID = try container.decode(UUID.self, forKey: .workspaceID)
        parentSessionID = Self.normalizedOptionalText(
            try container.decodeIfPresent(String.self, forKey: .parentSessionID)
        )
        isFlaggedForLater = try container.decodeIfPresent(Bool.self, forKey: .isFlaggedForLater) ?? false
        usesSessionStatusNotifications = try container.decodeIfPresent(
            Bool.self,
            forKey: .usesSessionStatusNotifications
        ) ?? false
        status = try container.decodeIfPresent(SessionStatus.self, forKey: .status)
        statusUpdatedAt = nil
        stateChangedAt = nil
        // Background activity is runtime-only. Do not restore it from persisted
        // registry snapshots, because child processes from an old app run cannot
        // safely keep a restored sidebar row in a working state.
        backgroundActivitiesByID = [:]
        pendingBackgroundTasks = []
        lastActivityFinishedAt = nil
        // Turn timing is runtime-only for the same reason as background
        // activity: a turn recorded by an old app run cannot be resumed as if
        // it were still counting up.
        turnStartedAt = nil
        lastTurnDuration = nil
        lastTurnEndedAt = nil
        displayTitleOverride = Self.normalizedOptionalText(
            try container.decodeIfPresent(String.self, forKey: .displayTitleOverride)
        )
        providerSessionName = Self.normalizedOptionalText(
            try container.decodeIfPresent(String.self, forKey: .providerSessionName)
        )
        repoRoot = try container.decodeIfPresent(String.self, forKey: .repoRoot)
        cwd = try container.decodeIfPresent(String.self, forKey: .cwd)
        touchedFiles = try container.decodeIfPresent([String].self, forKey: .touchedFiles) ?? []
        touchedHunks = try container.decodeIfPresent([HunkRef].self, forKey: .touchedHunks) ?? []
        scopedWorkspaceIDs = try container.decodeIfPresent(Set<UUID>.self, forKey: .scopedWorkspaceIDs)
        startedAt = try container.decode(Date.self, forKey: .startedAt)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        stoppedAt = try container.decodeIfPresent(Date.self, forKey: .stoppedAt)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(sessionID, forKey: .sessionID)
        try container.encode(agent, forKey: .agent)
        try container.encode(panelID, forKey: .panelID)
        try container.encode(windowID, forKey: .windowID)
        try container.encode(workspaceID, forKey: .workspaceID)
        try container.encodeIfPresent(parentSessionID, forKey: .parentSessionID)
        try container.encode(isFlaggedForLater, forKey: .isFlaggedForLater)
        try container.encode(usesSessionStatusNotifications, forKey: .usesSessionStatusNotifications)
        try container.encodeIfPresent(status, forKey: .status)
        try container.encodeIfPresent(displayTitleOverride, forKey: .displayTitleOverride)
        try container.encodeIfPresent(providerSessionName, forKey: .providerSessionName)
        try container.encodeIfPresent(repoRoot, forKey: .repoRoot)
        try container.encodeIfPresent(cwd, forKey: .cwd)
        try container.encode(touchedFiles, forKey: .touchedFiles)
        try container.encode(touchedHunks, forKey: .touchedHunks)
        try container.encodeIfPresent(scopedWorkspaceIDs, forKey: .scopedWorkspaceIDs)
        try container.encode(startedAt, forKey: .startedAt)
        try container.encode(updatedAt, forKey: .updatedAt)
        try container.encodeIfPresent(stoppedAt, forKey: .stoppedAt)
    }
}

private extension SessionRecord {
    enum CodingKeys: String, CodingKey {
        case sessionID
        case agent
        case panelID
        case windowID
        case workspaceID
        case parentSessionID
        case isFlaggedForLater
        case usesSessionStatusNotifications
        case status
        case displayTitleOverride
        case providerSessionName
        case repoRoot
        case cwd
        case touchedFiles
        case touchedHunks
        case scopedWorkspaceIDs
        case startedAt
        case updatedAt
        case stoppedAt
    }

    static func normalizedOptionalText(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              trimmed.isEmpty == false else {
            return nil
        }
        return trimmed
    }
}
