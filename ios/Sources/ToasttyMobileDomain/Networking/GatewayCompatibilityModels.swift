import Foundation
import RemoteProtocol

public enum CompatibleInputUnavailableReason: Equatable, Sendable {
    case known(RemoteInputUnavailableReason)
    case unsupported(rawValue: String)

    public var rawValue: String {
        switch self {
        case .known(let reason): reason.rawValue
        case .unsupported(let rawValue): rawValue
        }
    }
}

public enum CompatibleInputAvailability: Equatable, Sendable {
    case unavailable(reason: CompatibleInputUnavailableReason)
    case openPrompt(epoch: RemoteInputEpoch)
    case pendingInteraction(interactionIDs: [RemotePendingInteraction.ID])
    case localDraft(epoch: RemoteInputEpoch)
    case unsupported(rawKind: String)

    public var allowsRemoteSend: Bool {
        if case .openPrompt = self { return true }
        return false
    }

    public func presentation(
        pendingInteractionPreview: RemotePendingInteractionPreview? = nil
    ) -> MobileInputAvailability {
        switch self {
        case .unavailable(let reason):
            return .unavailable(reason: reason.rawValue)
        case .openPrompt:
            return .openPrompt
        case .pendingInteraction:
            return .pendingInteraction(preview: pendingInteractionPreview?.prompt)
        case .localDraft:
            return .localDraft
        case .unsupported(let rawKind):
            return .unavailable(reason: "unsupported input state: \(rawKind)")
        }
    }
}

public enum CompatibleSessionPresentationStatus: Equatable, Sendable {
    case known(RemoteSessionPresentationStatus)
    case unsupported(rawValue: String)

    public var presentation: MobileSessionStatus {
        switch self {
        case .known(let status):
            .known(status)
        case .unsupported(let rawValue):
            .unsupported(rawValue: rawValue)
        }
    }
}

public struct CompatibleConversationSummary: Equatable, Sendable {
    public var conversationID: RemoteConversationID
    public var provider: AgentKind
    public var title: String
    public var placement: RemoteConversationPlacement
    public var cwd: String?
    public var statusDetail: String?
    public var executionProfile: RemoteSessionExecutionProfile?
    public var state: MobileSessionDisplayState
    public var presentationStatus: CompatibleSessionPresentationStatus?
    public var inputAvailability: CompatibleInputAvailability
    public var pendingInteractionPreview: RemotePendingInteractionPreview?
    public var isFlaggedForLater: Bool
    public var turnStartedAt: Date?
    public var lastTurnDuration: TimeInterval?
    /// What a waiting session waits on, from a host that sends it.
    public var waiting: SessionWaitingSummary?
    /// Queue, steer, and stop controls from a host that advertises them.
    public var inputControl: RemoteConversationInputControl?
    public var projectionGeneration: UInt64
    public var latestSequence: UInt64
    public var updatedAt: Date

    public init(
        conversationID: RemoteConversationID,
        provider: AgentKind,
        title: String,
        placement: RemoteConversationPlacement,
        cwd: String?,
        statusDetail: String? = nil,
        executionProfile: RemoteSessionExecutionProfile? = nil,
        state: MobileSessionDisplayState,
        presentationStatus: CompatibleSessionPresentationStatus? = nil,
        inputAvailability: CompatibleInputAvailability,
        pendingInteractionPreview: RemotePendingInteractionPreview? = nil,
        isFlaggedForLater: Bool = false,
        turnStartedAt: Date? = nil,
        lastTurnDuration: TimeInterval? = nil,
        waiting: SessionWaitingSummary? = nil,
        inputControl: RemoteConversationInputControl? = nil,
        projectionGeneration: UInt64,
        latestSequence: UInt64,
        updatedAt: Date
    ) {
        self.conversationID = conversationID
        self.isFlaggedForLater = isFlaggedForLater
        self.turnStartedAt = turnStartedAt
        self.lastTurnDuration = lastTurnDuration
        self.waiting = waiting
        self.inputControl = inputControl
        self.provider = provider
        self.title = title
        self.placement = placement
        if let cwd = cwd?.trimmingCharacters(in: .whitespacesAndNewlines), !cwd.isEmpty {
            self.cwd = cwd
        } else {
            self.cwd = nil
        }
        self.statusDetail = RemoteConversationSummary.normalizedStatusDetail(statusDetail)
        self.executionProfile = executionProfile.flatMap { $0.isEmpty ? nil : $0 }
        self.state = state
        self.presentationStatus = presentationStatus
        self.inputAvailability = inputAvailability
        self.pendingInteractionPreview = pendingInteractionPreview
        self.projectionGeneration = projectionGeneration
        self.latestSequence = latestSequence
        self.updatedAt = updatedAt
    }
}

public struct CompatibleSessionListSnapshot: Equatable, Sendable {
    public var projectionRunID: RemoteProjectionRunID
    public var conversations: [CompatibleConversationSummary]
    public var workspaces: [RemoteWorkspaceSummary]
    public var generatedAt: Date
    /// The Mac's task board; absent from hosts without the task system.
    public var tasks: RemoteTaskBoard?

    public init(
        projectionRunID: RemoteProjectionRunID,
        conversations: [CompatibleConversationSummary],
        workspaces: [RemoteWorkspaceSummary] = [],
        generatedAt: Date,
        tasks: RemoteTaskBoard? = nil
    ) {
        self.projectionRunID = projectionRunID
        self.conversations = conversations
        self.workspaces = workspaces
        self.generatedAt = generatedAt
        self.tasks = tasks
    }

    public func presentation(
        hostName: String = "Toastty Mac",
        receivedAtMonotonicTime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> MobileHomeSnapshot {
        var stateTransitions = MobileStateTransitionTracker()
        return presentation(
            hostName: hostName,
            receivedAtMonotonicTime: receivedAtMonotonicTime,
            stateTransitions: &stateTransitions
        )
    }

    /// Presents the snapshot while `stateTransitions` carries bucket-entry
    /// anchors across successive snapshots, keeping list order stable while
    /// agents stream activity within an unchanged status bucket.
    public func presentation(
        hostName: String = "Toastty Mac",
        receivedAtMonotonicTime: TimeInterval = ProcessInfo.processInfo.systemUptime,
        stateTransitions: inout MobileStateTransitionTracker
    ) -> MobileHomeSnapshot {
        let mobileConversations = conversations.map { summary in
            let workspaceID = summary.placement.workspaceID ?? Self.ungroupedWorkspaceID
            let workspaceTitle = summary.placement.workspaceTitle ?? "Ungrouped"
            let availability = summary.inputAvailability.presentation(
                pendingInteractionPreview: summary.pendingInteractionPreview
            )
            let status = summary.presentationStatus?.presentation
                ?? Self.legacyPresentationStatus(
                    for: summary.state,
                    inputAvailability: summary.inputAvailability
                )
            let activityAge = MobileActivityAge(
                secondsAtReceipt: Self.relativeAgeSeconds(
                    from: summary.updatedAt,
                    receivedAt: generatedAt
                ),
                receivedAtMonotonicTime: receivedAtMonotonicTime
            )
            return MobileConversation(
                id: summary.conversationID.rawValue,
                workspaceID: workspaceID,
                workspaceTitle: workspaceTitle,
                cwd: summary.cwd,
                agent: summary.provider,
                title: summary.title,
                state: status,
                inputAvailability: availability,
                age: Self.relativeAge(from: summary.updatedAt, receivedAt: generatedAt),
                activityAge: activityAge,
                stateEnteredAge: stateTransitions.stateEnteredAge(
                    for: summary.conversationID.rawValue,
                    state: status,
                    activityAge: activityAge,
                    receivedAtMonotonicTime: receivedAtMonotonicTime
                ),
                lastActivity: Self.lastActivity(
                    statusDetail: summary.statusDetail,
                    availability: availability,
                    status: status
                ),
                executionProfile: summary.executionProfile,
                workspaceTabID: summary.placement.workspaceTabID,
                workspaceTabTitle: summary.placement.workspaceTabTitle,
                isFlaggedForLater: summary.isFlaggedForLater,
                // Only a working session has a running turn; a stale field
                // from a status the Mac has moved past is dropped.
                turnElapsed: status.bucket == .working
                    ? summary.turnStartedAt.map { startedAt in
                        MobileActivityAge(
                            secondsAtReceipt: Self.relativeAgeSeconds(from: startedAt, receivedAt: generatedAt),
                            receivedAtMonotonicTime: receivedAtMonotonicTime
                        )
                    }
                    : nil,
                lastTurnDuration: summary.lastTurnDuration,
                // Waiting is a kind of working; a stale field from a status
                // the Mac has moved past is dropped.
                waiting: status.bucket == .working
                    ? summary.waiting.map { waiting in
                        MobileWaitingSummary(
                            summary: waiting,
                            elapsedByItemID: Dictionary(
                                waiting.items.compactMap { item in
                                    item.startedAt.map { startedAt in
                                        (item.id, MobileActivityAge(
                                            secondsAtReceipt: Self.relativeAgeSeconds(
                                                from: startedAt,
                                                receivedAt: generatedAt
                                            ),
                                            receivedAtMonotonicTime: receivedAtMonotonicTime
                                        ))
                                    }
                                },
                                uniquingKeysWith: { first, _ in first }
                            )
                        )
                    }
                    : nil,
                inputControl: summary.inputControl
            )
        }
        stateTransitions.retain(mobileConversations.map(\.id))
        let grouped = Dictionary(grouping: mobileConversations, by: \.workspaceID)
        var metadata: [UUID: RemoteWorkspaceSummary] = [:]
        // The Mac lists workspaces in its sidebar's order, which Home's
        // project cards keep.
        var sidebarPosition: [UUID: Int] = [:]
        for (index, workspace) in workspaces.enumerated() {
            metadata[workspace.id] = workspace
            if sidebarPosition[workspace.id] == nil { sidebarPosition[workspace.id] = index }
        }
        let ids = Set(grouped.keys).union(metadata.keys)
        let workspaces = ids.map { id in
            MobileWorkspace(
                id: id,
                title: metadata[id]?.title ?? grouped[id]?.first?.workspaceTitle ?? "Workspace",
                conversations: (grouped[id] ?? []).sorted {
                    let titleOrder = $0.title.localizedCaseInsensitiveCompare($1.title)
                    if titleOrder != .orderedSame { return titleOrder == .orderedAscending }
                    return $0.id.uuidString < $1.id.uuidString
                },
                panels: metadata[id]?.panels ?? [],
                annotations: metadata[id]?.annotations ?? [],
                parentWorkspaceID: metadata[id]?.parentWorkspaceID,
                spawningConversationID: metadata[id]?.spawningConversationID?.rawValue,
                primaryAnnotationKey: metadata[id]?.primaryAnnotationKey,
                isDone: metadata[id]?.doneAt != nil,
                acceptsDoneMark: metadata[id]?.acceptsDoneMark ?? true,
                isCoordinator: metadata[id]?.isCoordinator ?? false,
                coordinatorConversationID: metadata[id]?.coordinatorConversationID?.rawValue,
                coordinatorChatRead: metadata[id]?.coordinatorChatRead,
                coordinatorQuietDigestsRevision: metadata[id]?.coordinatorQuietDigestsRevision,
                coordinatorQueueRevision: metadata[id]?.coordinatorQueueRevision,
                coordinatorCardMessagesRevision: metadata[id]?.coordinatorCardMessagesRevision
            )
        }.sorted {
            // A workspace known only from its sessions follows, by title.
            let left = sidebarPosition[$0.id] ?? .max, right = sidebarPosition[$1.id] ?? .max
            if left != right { return left < right }
            let titleOrder = $0.title.localizedCaseInsensitiveCompare($1.title)
            if titleOrder != .orderedSame { return titleOrder == .orderedAscending }
            return $0.id.uuidString < $1.id.uuidString
        }
        return MobileHomeSnapshot(hostName: hostName, workspaces: workspaces, taskBoard: tasks.map(MobileTaskBoard.init))
    }

    private static func lastActivity(
        statusDetail: String?,
        availability: MobileInputAvailability,
        status: MobileSessionStatus
    ) -> String {
        if let statusDetail { return statusDetail }
        if case .pendingInteraction(let preview?) = availability,
           let preview = nonemptyTrimmed(preview) {
            return preview
        }
        return status.bucket == .idle
            ? "Conversation readable"
            : availability.inputReason
    }

    private static func nonemptyTrimmed(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static let ungroupedWorkspaceID = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!

    private static func legacyPresentationStatus(
        for state: MobileSessionDisplayState,
        inputAvailability: CompatibleInputAvailability
    ) -> MobileSessionStatus {
        switch state {
        case .known(let state):
            // Older hosts exposed only lifecycle plus input availability. A
            // pending interaction is the one authoritative legacy fact that
            // distinguishes desktop needs-approval from a completed turn
            // whose prompt is ready again.
            if state == .awaitingInput,
               case .pendingInteraction = inputAvailability {
                return .needsApproval
            }
            return .known(state.presentationStatusFallback)
        case .unsupported(let rawValue):
            return .unsupported(rawValue: rawValue)
        }
    }

    private static func relativeAge(from date: Date, receivedAt: Date) -> String {
        relativeAgeLabel(seconds: relativeAgeSeconds(from: date, receivedAt: receivedAt))
    }

    private static func relativeAgeSeconds(from date: Date, receivedAt: Date) -> Int {
        max(0, Int(receivedAt.timeIntervalSince(date)))
    }

    private static func relativeAgeLabel(seconds: Int) -> String {
        if seconds < 60 { return "now" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours)h" }
        return "\(hours / 24)d"
    }
}

public struct CompatibleStatusChangedEvent: Equatable, Sendable {
    public var conversationID: RemoteConversationID
    public var sequence: UInt64
    public var eventID: String
    public var schemaVersion: Int
    public var timestamp: Date
    public var provider: AgentKind
    public var providerIdentity: String?
    public var turnID: String?
    public var state: MobileSessionDisplayState
    public var inputAvailability: CompatibleInputAvailability

    public init(
        conversationID: RemoteConversationID,
        sequence: UInt64,
        eventID: String,
        schemaVersion: Int,
        timestamp: Date,
        provider: AgentKind,
        providerIdentity: String?,
        turnID: String?,
        state: MobileSessionDisplayState,
        inputAvailability: CompatibleInputAvailability
    ) {
        self.conversationID = conversationID
        self.sequence = sequence
        self.eventID = eventID
        self.schemaVersion = schemaVersion
        self.timestamp = timestamp
        self.provider = provider
        self.providerIdentity = providerIdentity
        self.turnID = turnID
        self.state = state
        self.inputAvailability = inputAvailability
    }
}

public enum CompatibleConversationEvent: Equatable, Sendable {
    case known(ConversationEvent)
    case statusChanged(CompatibleStatusChangedEvent)
    case unknown(conversationID: RemoteConversationID, sequence: UInt64, kind: String)

    public var conversationID: RemoteConversationID {
        switch self {
        case .known(let event): event.conversationID
        case .statusChanged(let event): event.conversationID
        case .unknown(let conversationID, _, _): conversationID
        }
    }

    public var sequence: UInt64 {
        switch self {
        case .known(let event): event.sequence
        case .statusChanged(let event): event.sequence
        case .unknown(_, let sequence, _): sequence
        }
    }

    public var kind: String {
        switch self {
        case .known(let event): event.kind.rawValue
        case .statusChanged: ConversationEventKind.statusChanged.rawValue
        case .unknown(_, _, let kind): kind
        }
    }
}

public struct CompatibleConversationEventPage: Equatable, Sendable {
    public var conversationID: RemoteConversationID
    public var projectionRunID: RemoteProjectionRunID
    public var projectionGeneration: UInt64
    public var events: [CompatibleConversationEvent]
    public var latestSequence: UInt64
    public var firstAvailableSequence: UInt64?
    public var historyTruncated: Bool

    public init(
        conversationID: RemoteConversationID,
        projectionRunID: RemoteProjectionRunID,
        projectionGeneration: UInt64,
        events: [CompatibleConversationEvent],
        latestSequence: UInt64,
        firstAvailableSequence: UInt64?,
        historyTruncated: Bool
    ) {
        self.conversationID = conversationID
        self.projectionRunID = projectionRunID
        self.projectionGeneration = projectionGeneration
        self.events = events
        self.latestSequence = latestSequence
        self.firstAvailableSequence = firstAvailableSequence
        self.historyTruncated = historyTruncated
    }

    public var hasMore: Bool {
        guard let sequence = events.last?.sequence else { return false }
        return sequence < latestSequence
    }

    public var continuationCursor: ConversationEventCursor? {
        guard let sequence = events.last?.sequence else { return nil }
        return ConversationEventCursor(
            projectionRunID: projectionRunID,
            projectionGeneration: projectionGeneration,
            afterSequence: sequence
        )
    }
}

public enum CompatibleGatewayEventsResponse: Equatable, Sendable {
    case page(CompatibleConversationEventPage)
    case resnapshotRequired
    case conversationNotFound
}

public enum CompatibleGatewayStreamMessage: Equatable, Sendable {
    case sessionList(CompatibleSessionListSnapshot)
    case conversationEvents(CompatibleConversationEventPage)
    case resnapshotRequired(conversationID: RemoteConversationID)
    /// The text of an answer while the agent writes it; in no event.
    case conversationLiveText(RemoteConversationLiveText)
    case ignoredUnknown(type: String)
}
