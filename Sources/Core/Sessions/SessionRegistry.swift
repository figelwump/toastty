import RemoteProtocol
import Foundation

public struct SessionRegistry: Codable, Equatable, Sendable {
    public static let resumeProjectionGraceInterval: TimeInterval = 15

    public private(set) var sessionsByID: [String: SessionRecord]
    public private(set) var activeSessionIDByPanelID: [UUID: String]
    public private(set) var sessionOrder: [String]

    public init(
        sessionsByID: [String: SessionRecord] = [:],
        activeSessionIDByPanelID: [UUID: String] = [:],
        sessionOrder: [String] = []
    ) {
        self.sessionsByID = sessionsByID
        self.activeSessionIDByPanelID = activeSessionIDByPanelID
        self.sessionOrder = Self.normalizedSessionOrder(
            sessionOrder,
            sessionsByID: sessionsByID
        )
    }

    public mutating func startSession(
        sessionID: String,
        agent: AgentKind,
        panelID: UUID,
        windowID: UUID,
        workspaceID: UUID,
        parentSessionID: String? = nil,
        usesSessionStatusNotifications: Bool = false,
        displayTitleOverride: String? = nil,
        cwd: String?,
        repoRoot: String?,
        scopedWorkspaceIDs: Set<UUID>? = nil,
        isStartingRestore: Bool = false,
        at now: Date
    ) {
        if let existingRecord = sessionsByID[sessionID],
           activeSessionIDByPanelID[existingRecord.panelID] == sessionID {
            activeSessionIDByPanelID.removeValue(forKey: existingRecord.panelID)
        }

        if let existingActiveSessionID = activeSessionIDByPanelID[panelID],
           var existingRecord = sessionsByID[existingActiveSessionID],
           existingRecord.isActive {
            Self.endTurnIfNeeded(for: &existingRecord, at: now)
            existingRecord.stoppedAt = now
            existingRecord.updatedAt = now
            sessionsByID[existingActiveSessionID] = existingRecord
        }

        var record = SessionRecord(
            sessionID: sessionID,
            agent: agent,
            panelID: panelID,
            windowID: windowID,
            workspaceID: workspaceID,
            parentSessionID: parentSessionID,
            usesSessionStatusNotifications: usesSessionStatusNotifications,
            displayTitleOverride: displayTitleOverride,
            repoRoot: repoRoot,
            cwd: cwd,
            scopedWorkspaceIDs: scopedWorkspaceIDs,
            startedAt: now,
            updatedAt: now
        )
        record.isStartingRestore = isStartingRestore

        if let existingOrderIndex = sessionOrder.firstIndex(of: sessionID) {
            sessionOrder.remove(at: existingOrderIndex)
        }
        sessionsByID[sessionID] = record
        activeSessionIDByPanelID[panelID] = sessionID
        sessionOrder.append(sessionID)
    }

    public mutating func updateFiles(
        sessionID: String,
        files: [String],
        cwd: String?,
        repoRoot: String?,
        at now: Date
    ) {
        guard var record = sessionsByID[sessionID], record.isActive else { return }

        if let cwd {
            record.cwd = cwd
        }
        if let repoRoot {
            record.repoRoot = repoRoot
        }

        for file in files where record.touchedFiles.contains(file) == false {
            record.touchedFiles.append(file)
        }
        record.updatedAt = now
        sessionsByID[sessionID] = record
    }

    /// `fromAgent` is false for Toastty's own changes, such as collapsing a
    /// read `ready` to `idle`: they keep `agentStatusUpdatedAt`, so the task
    /// board does not move a task because the user read it.
    public mutating func updateStatus(
        sessionID: String,
        status: SessionStatus,
        fromAgent: Bool = true,
        confirmsRestoreStartup: Bool = false,
        at now: Date
    ) {
        guard var record = sessionsByID[sessionID], record.isActive else { return }
        Self.applyTurnTiming(to: &record, nextStatusKind: status.kind, at: now)
        if (record.isStartingRestore && confirmsRestoreStartup)
            || TaskAgentState(statusKind: record.status?.kind) != TaskAgentState(statusKind: status.kind) {
            record.stateChangedAt = now
        }
        if confirmsRestoreStartup { record.isStartingRestore = false }
        record.status = status
        record.statusUpdatedAt = now
        if fromAgent || record.agentStatusUpdatedAt == nil {
            record.agentStatusUpdatedAt = now
        }
        record.updatedAt = now
        sessionsByID[sessionID] = record
    }

    /// A turn starts when the reported status becomes `.working` and runs until
    /// the session comes to rest. Repeated `.working` updates keep the original
    /// start, so elapsed time counts the turn rather than the last hook.
    ///
    /// An approval pause stays inside the turn: the agent is waiting on the
    /// user mid-task, so resetting the count on approval would report only the
    /// fragment after it and lose the time actually spent. Elapsed is not shown
    /// while the row is waiting for approval, because the projected status is
    /// not `.working`, but it resumes from the real start once work continues.
    private static func applyTurnTiming(
        to record: inout SessionRecord,
        nextStatusKind: SessionStatusKind,
        at now: Date
    ) {
        if nextStatusKind == .working {
            guard record.turnStartedAt == nil else { return }
            record.turnStartedAt = now
        } else if Self.statusKindEndsTurn(nextStatusKind) {
            endTurnIfNeeded(for: &record, at: now)
        }
    }

    private static func statusKindEndsTurn(_ kind: SessionStatusKind) -> Bool {
        switch kind {
        case .idle, .ready, .error:
            return true
        case .working, .needsApproval:
            return false
        }
    }

    private static func endTurnIfNeeded(for record: inout SessionRecord, at now: Date) {
        guard let turnStartedAt = record.turnStartedAt else { return }
        record.lastTurnDuration = max(0, now.timeIntervalSince(turnStartedAt))
        record.lastTurnEndedAt = now
        record.turnStartedAt = nil
    }

    public mutating func updateProviderSessionName(
        sessionID: String,
        providerSessionName: String?,
        at now: Date
    ) {
        guard var record = sessionsByID[sessionID], record.isActive else { return }
        let normalized = providerSessionName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolved = normalized?.isEmpty == false ? normalized : nil
        guard record.providerSessionName != resolved else { return }
        record.providerSessionName = resolved
        record.updatedAt = now
        sessionsByID[sessionID] = record
    }

    public mutating func updateDisplayTitleOverride(
        sessionID: String,
        displayTitleOverride: String?,
        at now: Date
    ) {
        guard var record = sessionsByID[sessionID], record.isActive,
              record.displayTitleOverride != displayTitleOverride else { return }
        record.displayTitleOverride = displayTitleOverride
        record.updatedAt = now
        sessionsByID[sessionID] = record
    }

    @discardableResult
    public mutating func updateBackgroundActivity(
        sessionID: String,
        activity: SessionBackgroundActivity,
        at now: Date
    ) -> Bool {
        guard var record = activeSession(sessionID: sessionID) else { return false }
        if let existingActivity = record.backgroundActivitiesByID[activity.id] {
            guard existingActivity.kind == .subagent,
                  activity.kind == .subagent else {
                return false
            }
            let mergedActivity = Self.mergedBackgroundActivity(
                existing: existingActivity,
                incoming: activity
            )
            guard mergedActivity != existingActivity else { return false }
            record.backgroundActivitiesByID[activity.id] = mergedActivity
        } else {
            record.backgroundActivitiesByID[activity.id] = activity
        }
        record.updatedAt = now
        sessionsByID[sessionID] = record
        return true
    }

    /// Reopens a reusable sub-agent for a new run while retaining any
    /// presentation metadata learned during its previous run.
    @discardableResult
    public mutating func reopenBackgroundActivity(
        sessionID: String,
        activity: SessionBackgroundActivity,
        at now: Date
    ) -> Bool {
        guard var record = activeSession(sessionID: sessionID) else { return false }
        if let existingActivity = record.backgroundActivitiesByID[activity.id] {
            guard existingActivity.kind == .subagent,
                  activity.kind == .subagent else {
                return false
            }
            var reopenedActivity = Self.mergedBackgroundActivity(
                existing: existingActivity,
                incoming: activity
            )
            reopenedActivity.startedAt = activity.startedAt
            guard reopenedActivity != existingActivity else { return false }
            record.backgroundActivitiesByID[activity.id] = reopenedActivity
        } else {
            record.backgroundActivitiesByID[activity.id] = activity
        }
        record.updatedAt = now
        sessionsByID[sessionID] = record
        return true
    }

    /// Adds presentation metadata to an existing sub-agent without changing
    /// lifecycle timestamps or creating a missing activity.
    @discardableResult
    public mutating func enrichBackgroundActivityExecutionProfile(
        sessionID: String,
        activityID: String,
        executionProfile: SessionAgentExecutionProfile
    ) -> Bool {
        guard executionProfile.isEmpty == false,
              var record = activeSession(sessionID: sessionID),
              var activity = record.backgroundActivitiesByID[activityID],
              activity.kind == .subagent,
              activity.executionProfile != executionProfile else {
            return false
        }
        activity.executionProfile = executionProfile
        record.backgroundActivitiesByID[activityID] = activity
        sessionsByID[sessionID] = record
        return true
    }

    @discardableResult
    public mutating func finishBackgroundActivity(
        sessionID: String,
        activityID: String,
        at now: Date
    ) -> Bool {
        guard var record = activeSession(sessionID: sessionID),
              record.backgroundActivitiesByID.removeValue(forKey: activityID) != nil else {
            return false
        }
        record.lastActivityFinishedAt = now
        record.updatedAt = now
        sessionsByID[sessionID] = record
        return true
    }

    @discardableResult
    public mutating func syncBackgroundActivities(
        sessionID: String,
        kind: SessionBackgroundActivityKind,
        entries: [SessionBackgroundActivity],
        pendingBackgroundTasks: [SessionPendingBackgroundTask],
        preserveUnlistedActivities: Bool = false,
        at now: Date
    ) -> Bool {
        guard var record = activeSession(sessionID: sessionID) else { return false }
        var nextActivities = record.backgroundActivitiesByID.filter { _, activity in
            activity.kind != kind ||
                (preserveUnlistedActivities && activity.preserveWhenUnlisted)
        }

        for entry in entries where entry.kind == kind {
            // Do not allow a sync for one source kind to displace another
            // source's row when activity IDs collide.
            if let retainedActivity = nextActivities[entry.id], retainedActivity.kind != kind {
                continue
            }
            if let existingActivity = record.backgroundActivitiesByID[entry.id],
               existingActivity.kind == kind {
                nextActivities[entry.id] = Self.mergedBackgroundActivity(
                    existing: existingActivity,
                    incoming: entry
                )
            } else {
                nextActivities[entry.id] = entry
            }
        }

        let removedActivity = record.backgroundActivitiesByID.contains { id, activity in
            activity.kind == kind && nextActivities[id] == nil
        }
        let clearedPendingBackgroundTasks = record.pendingBackgroundTasks.isEmpty == false &&
            pendingBackgroundTasks.isEmpty
        guard record.backgroundActivitiesByID != nextActivities ||
            record.pendingBackgroundTasks != pendingBackgroundTasks else {
            return false
        }
        record.backgroundActivitiesByID = nextActivities
        record.pendingBackgroundTasks = pendingBackgroundTasks
        if removedActivity || clearedPendingBackgroundTasks {
            record.lastActivityFinishedAt = now
        }
        record.updatedAt = now
        sessionsByID[sessionID] = record
        return true
    }

    @discardableResult
    public mutating func finishPendingBackgroundTasks(sessionID: String, ids: Set<String>, at now: Date) -> Bool {
        guard var record = activeSession(sessionID: sessionID) else { return false }
        let originalCount = record.pendingBackgroundTaskCount
        record.pendingBackgroundTasks.removeAll { ids.contains($0.id) }
        guard record.pendingBackgroundTaskCount != originalCount else { return false }
        record.lastActivityFinishedAt = now
        record.updatedAt = now
        sessionsByID[sessionID] = record
        return true
    }

    @discardableResult
    public mutating func pruneBackgroundActivities(
        at now: Date,
        shouldRemove: (SessionBackgroundActivity) -> Bool
    ) -> Bool {
        pruneBackgroundActivities(at: now) { _, activity in
            shouldRemove(activity)
        }
    }

    @discardableResult
    public mutating func pruneBackgroundActivities(
        at now: Date,
        shouldRemove: (String, SessionBackgroundActivity) -> Bool
    ) -> Bool {
        var didMutate = false
        for sessionID in Array(sessionsByID.keys) {
            guard var record = activeSession(sessionID: sessionID) else { continue }
            let previousCount = record.backgroundActivitiesByID.count
            record.backgroundActivitiesByID = record.backgroundActivitiesByID.filter { _, activity in
                shouldRemove(sessionID, activity) == false
            }
            guard record.backgroundActivitiesByID.count != previousCount else { continue }
            record.lastActivityFinishedAt = now
            record.updatedAt = now
            sessionsByID[sessionID] = record
            didMutate = true
        }
        return didMutate
    }

    public mutating func setLaterFlag(sessionID: String, isFlagged: Bool) {
        guard var record = sessionsByID[sessionID], record.isActive else { return }
        // Watched processes already act as their own "remind me later" signal via the
        // sidebar bell, so flagging them would be redundant. Silently no-op instead
        // of mutating state; the sidebar also hides the menu affordance for them.
        guard record.agent != .processWatch else { return }
        guard record.isFlaggedForLater != isFlagged else { return }
        record.isFlaggedForLater = isFlagged
        sessionsByID[sessionID] = record
    }

    public mutating func toggleLaterFlag(sessionID: String) {
        guard let record = sessionsByID[sessionID], record.isActive else { return }
        setLaterFlag(sessionID: sessionID, isFlagged: record.isFlaggedForLater == false)
    }

    public func isLaterFlagged(sessionID: String) -> Bool {
        activeSession(sessionID: sessionID)?.isFlaggedForLater == true
    }

    public func scope(ofSessionID sessionID: String) -> Set<UUID>? {
        activeSession(sessionID: sessionID)?.scopedWorkspaceIDs
    }

    public func effectiveWorkspaceScope(sessionID: String) -> Set<UUID>? {
        guard let record = activeSession(sessionID: sessionID),
              let explicitScope = record.scopedWorkspaceIDs else {
            return nil
        }
        // Invariant: nil scope is unrestricted; an empty non-nil scope is still
        // workspace-scoped and allows only the session's live own workspace.
        return explicitScope.union([record.workspaceID])
    }

    public func isWorkspaceScoped(sessionID: String) -> Bool {
        activeSession(sessionID: sessionID)?.scopedWorkspaceIDs != nil
    }

    @discardableResult
    public mutating func setScope(sessionID: String, workspaceIDs: Set<UUID>) -> Bool {
        guard var record = activeSession(sessionID: sessionID) else { return false }
        guard record.scopedWorkspaceIDs != workspaceIDs else { return false }
        record.scopedWorkspaceIDs = workspaceIDs
        sessionsByID[sessionID] = record
        return true
    }

    @discardableResult
    public mutating func addScope(sessionID: String, workspaceIDs: Set<UUID>) -> Bool {
        guard var record = activeSession(sessionID: sessionID) else { return false }
        let nextScope = (record.scopedWorkspaceIDs ?? []).union(workspaceIDs)
        guard record.scopedWorkspaceIDs != nextScope else { return false }
        record.scopedWorkspaceIDs = nextScope
        sessionsByID[sessionID] = record
        return true
    }

    @discardableResult
    public mutating func clearScope(sessionID: String) -> Bool {
        guard var record = activeSession(sessionID: sessionID),
              record.scopedWorkspaceIDs != nil else {
            return false
        }
        record.scopedWorkspaceIDs = nil
        sessionsByID[sessionID] = record
        return true
    }

    public func allowsWorkspaceAutomation(callerSessionID: String?, of workspaceID: UUID) -> Bool {
        guard let callerSessionID,
              callerSessionID.isEmpty == false else {
            return true
        }
        return effectiveWorkspaceScope(sessionID: callerSessionID)?.contains(workspaceID) ?? true
    }

    public mutating func updatePanelLocation(
        panelID: UUID,
        windowID: UUID,
        workspaceID: UUID,
        at now: Date
    ) {
        guard let activeSessionID = activeSessionIDByPanelID[panelID],
              var record = sessionsByID[activeSessionID] else {
            return
        }

        record.windowID = windowID
        record.workspaceID = workspaceID
        record.updatedAt = now
        sessionsByID[activeSessionID] = record
    }

    public mutating func stopSession(sessionID: String, at now: Date) {
        guard var record = sessionsByID[sessionID] else { return }
        record.backgroundActivitiesByID.removeAll()
        record.pendingBackgroundTasks.removeAll()
        // A stopped session has no turn in flight, so its elapsed time must
        // not keep counting up in the sidebar. The turn it was in still
        // counts as the last turn.
        Self.endTurnIfNeeded(for: &record, at: now)
        record.stoppedAt = now
        record.updatedAt = now
        sessionsByID[sessionID] = record

        if activeSessionIDByPanelID[record.panelID] == sessionID {
            activeSessionIDByPanelID.removeValue(forKey: record.panelID)
        }
    }

    public mutating func removeSession(sessionID: String) {
        guard var record = sessionsByID.removeValue(forKey: sessionID) else { return }
        record.backgroundActivitiesByID.removeAll()
        record.pendingBackgroundTasks.removeAll()
        if activeSessionIDByPanelID[record.panelID] == sessionID {
            activeSessionIDByPanelID.removeValue(forKey: record.panelID)
        }
        sessionOrder.removeAll { $0 == sessionID }
    }

    public mutating func stopSessionForPanel(panelID: UUID, at now: Date) {
        guard let activeSessionID = activeSessionIDByPanelID[panelID] else { return }
        stopSession(sessionID: activeSessionID, at: now)
    }

    public func activeSession(for panelID: UUID) -> SessionRecord? {
        guard let sessionID = activeSessionIDByPanelID[panelID],
              let record = sessionsByID[sessionID],
              record.isActive else {
            return nil
        }
        return record
    }

    public func activeSession(sessionID: String) -> SessionRecord? {
        guard let record = sessionsByID[sessionID], record.isActive else {
            return nil
        }
        guard activeSessionIDByPanelID[record.panelID] == sessionID else {
            return nil
        }
        return record
    }

    public func panelStatus(for panelID: UUID, at now: Date = Date()) -> WorkspaceSessionStatus? {
        panelStatus(for: panelID, activeRecordsByID: activeRecordsByID(), at: now)
    }

    private func panelStatus(
        for panelID: UUID,
        activeRecordsByID: [String: SessionRecord],
        at now: Date
    ) -> WorkspaceSessionStatus? {
        if let activeRecord = activeSession(for: panelID) {
            return workspaceSessionStatus(
                from: activeRecord,
                activeRecordsByID: activeRecordsByID,
                at: now
            )
        }

        return sessionsByID.values
            .filter { record in
                record.panelID == panelID && Self.shouldPresentStoppedPanelStatus(for: record)
            }
            .sorted(by: stoppedWorkspaceStatusSort)
            .compactMap { record in
                workspaceSessionStatus(
                    from: record,
                    activeRecordsByID: activeRecordsByID,
                    at: now
                )
            }
            .first
    }

    public func workspaceStatuses(for workspaceID: UUID, at now: Date = Date()) -> [WorkspaceSessionStatus] {
        WorkspaceStatusReader(self).statuses(for: workspaceID, at: now)
    }

    /// Reads the statuses of workspaces and panels from one registry value.
    /// Each read needs the registry's active records and the order of its
    /// sessions. A reader works them out once, for a caller that reads many
    /// workspaces or panels of the same registry.
    public struct WorkspaceStatusReader: Sendable {
        private let registry: SessionRegistry
        private let activeRecordsByID: [String: SessionRecord]
        private let orderBySessionID: [String: Int]
        /// Only records that can have a row: a stopped session has none.
        private let liveRecordsByWorkspaceID: [UUID: [SessionRecord]]

        public init(_ registry: SessionRegistry) {
            self.registry = registry
            activeRecordsByID = registry.activeRecordsByID()
            orderBySessionID = Dictionary(
                uniqueKeysWithValues: registry.sessionOrder.enumerated().map { offset, sessionID in
                    (sessionID, offset)
                }
            )
            liveRecordsByWorkspaceID = Dictionary(
                grouping: registry.sessionsByID.values.filter(\.isActive),
                by: \.workspaceID
            )
        }

        public func panelStatus(for panelID: UUID, at now: Date = Date()) -> WorkspaceSessionStatus? {
            registry.panelStatus(for: panelID, activeRecordsByID: activeRecordsByID, at: now)
        }

        public func statuses(for workspaceID: UUID, at now: Date = Date()) -> [WorkspaceSessionStatus] {
            (liveRecordsByWorkspaceID[workspaceID] ?? [])
                .filter { record in
                    SessionRegistry.projectedStatus(from: record, at: now) != nil
                }
                // Keep sidebar session rows stable as tabs switch or session
                // statuses change. New sessions append by creation time.
                .sorted { lhs, rhs in
                    SessionRegistry.stableWorkspaceStatusSort(
                        lhs,
                        rhs,
                        orderBySessionID: orderBySessionID
                    )
                }
                .compactMap { record in
                    registry.workspaceSessionStatus(
                        from: record,
                        activeRecordsByID: activeRecordsByID,
                        at: now
                    )
                }
        }
    }

    /// The first moment after `now` at which `workspaceStatuses(for:at:)` can
    /// give another answer for this same registry: the end of a resume grace
    /// period that runs at `now`. `nil` when no answer depends on the time.
    /// An answer read at `now` holds for any later time before this moment.
    public func nextWorkspaceStatusChange(after now: Date) -> Date? {
        sessionsByID.values
            .compactMap { record -> Date? in
                guard record.isActive, Self.shouldProjectResuming(record: record, now: now) else { return nil }
                return record.lastActivityFinishedAt?.addingTimeInterval(Self.resumeProjectionGraceInterval)
            }
            .min()
    }

    public mutating func pruneStoppedSessions(olderThan cutoff: Date) {
        for (sessionID, record) in sessionsByID where record.stoppedAt.map({ $0 < cutoff }) == true {
            sessionsByID.removeValue(forKey: sessionID)
        }
        sessionOrder = Self.normalizedSessionOrder(sessionOrder, sessionsByID: sessionsByID)

        activeSessionIDByPanelID = activeSessionIDByPanelID.filter { panelID, sessionID in
            guard let record = sessionsByID[sessionID], record.isActive else {
                return false
            }
            return record.panelID == panelID
        }
    }

    private func workspaceSessionStatus(
        from record: SessionRecord,
        activeRecordsByID: [String: SessionRecord],
        at now: Date
    ) -> WorkspaceSessionStatus? {
        guard let projected = Self.projectedStatus(from: record, at: now) else { return nil }
        return WorkspaceSessionStatus(
            sessionID: record.sessionID,
            panelID: record.panelID,
            workspaceID: record.workspaceID,
            parentSessionID: record.parentSessionID,
            agent: record.agent,
            status: projected.status,
            isStartingRestore: record.isActive && record.isStartingRestore,
            startedAt: record.startedAt,
            projection: projected.projection,
            waitingSummary: projected.projection.isWaitingOnChildren
                ? Self.waitingSummary(for: record)
                : nil,
            children: record.isActive
                ? childRows(for: record, activeRecordsByID: activeRecordsByID, at: now)
                : [],
            displayTitleOverride: record.displayTitleOverride,
            providerSessionName: record.providerSessionName,
            cwd: record.cwd,
            updatedAt: record.updatedAt,
            statusUpdatedAt: record.statusUpdatedAt,
            agentStatusUpdatedAt: record.agentStatusUpdatedAt,
            turnStartedAt: projected.status.kind == .working ? record.turnStartedAt : nil,
            lastTurnDuration: record.lastTurnDuration,
            lastTurnEndedAt: record.lastTurnEndedAt,
            isActive: record.isActive,
            scopedWorkspaceIDs: record.scopedWorkspaceIDs,
            effectiveScopedWorkspaceIDs: record.scopedWorkspaceIDs.map { $0.union([record.workspaceID]) }
        )
    }

    private func childRows(
        for record: SessionRecord,
        activeRecordsByID: [String: SessionRecord],
        at now: Date
    ) -> [SessionChildRow] {
        let ancestorIDs = Self.ancestorSessionIDs(
            of: record.sessionID,
            activeRecordsByID: activeRecordsByID
        )
        let activityRows = record.backgroundActivitiesByID.values.map { activity in
            SessionChildRow(
                id: activity.id,
                source: .activity,
                displayName: activity.displayName ?? Self.defaultActivityDisplayName(for: activity.kind),
                context: activity.command,
                executionProfile: activity.executionProfile,
                startedAt: activity.startedAt
            )
        }

        // Sessions in this workspace have their own full rows. Keep mirrors
        // only for child sessions whose panels live in another workspace.
        let sessionRows = activeRecordsByID.values.compactMap { candidate -> SessionChildRow? in
            guard candidate.parentSessionID == record.sessionID,
                  candidate.workspaceID != record.workspaceID,
                  candidate.sessionID != record.sessionID,
                  ancestorIDs.contains(candidate.sessionID) == false else {
                return nil
            }
            return SessionChildRow(
                id: candidate.sessionID,
                source: .session,
                displayName: candidate.displayTitleOverride
                    ?? candidate.providerSessionName
                    ?? candidate.agent.displayName,
                context: candidate.status?.detail,
                startedAt: candidate.startedAt,
                statusKind: Self.projectedStatus(from: candidate, at: now)?.status.kind,
                panelID: candidate.panelID,
                workspaceID: candidate.workspaceID,
                sessionID: candidate.sessionID
            )
        }

        return (activityRows + sessionRows).sorted { lhs, rhs in
            if lhs.startedAt != rhs.startedAt {
                return lhs.startedAt < rhs.startedAt
            }
            return lhs.id < rhs.id
        }
    }

    /// Agents in the order they started, then provider tasks in the order the
    /// provider listed them. Item IDs are namespaced by source and tasks also
    /// by position, so an activity and a task, or two tasks the provider gave
    /// the same ID, never share an identity.
    private static func waitingSummary(for record: SessionRecord) -> SessionWaitingSummary {
        let agentItems = record.backgroundActivitiesByID.values
            .sorted { lhs, rhs in
                lhs.startedAt != rhs.startedAt ? lhs.startedAt < rhs.startedAt : lhs.id < rhs.id
            }
            .map { activity in
                SessionWaitingSummary.Item(
                    id: "agent:\(activity.id)",
                    kind: .agent,
                    label: activity.displayName ?? Self.defaultActivityDisplayName(for: activity.kind),
                    detail: activity.command,
                    startedAt: activity.startedAt
                )
            }
        let taskItems = record.pendingBackgroundTasks.enumerated().map { offset, task in
            SessionWaitingSummary.Item(
                id: "task:\(offset):\(task.id)",
                kind: task.kind,
                label: task.label,
                detail: task.detail
            )
        }
        return SessionWaitingSummary(items: agentItems + taskItems)
    }

    private func activeRecordsByID() -> [String: SessionRecord] {
        Dictionary(uniqueKeysWithValues: sessionsByID.compactMap { element -> (String, SessionRecord)? in
            let (sessionID, record) = element
            return record.isActive && activeSessionIDByPanelID[record.panelID] == sessionID
                ? (sessionID, record)
                : nil
        })
    }

    private static func stableWorkspaceStatusSort(
        _ lhs: SessionRecord,
        _ rhs: SessionRecord,
        orderBySessionID: [String: Int]
    ) -> Bool {
        let lhsOrder = orderBySessionID[lhs.sessionID] ?? Int.max
        let rhsOrder = orderBySessionID[rhs.sessionID] ?? Int.max
        if lhsOrder != rhsOrder {
            return lhsOrder < rhsOrder
        }
        if lhs.startedAt != rhs.startedAt {
            return lhs.startedAt < rhs.startedAt
        }
        return lhs.sessionID < rhs.sessionID
    }

    private func stoppedWorkspaceStatusSort(_ lhs: SessionRecord, _ rhs: SessionRecord) -> Bool {
        if lhs.updatedAt != rhs.updatedAt {
            return lhs.updatedAt > rhs.updatedAt
        }
        return lhs.startedAt > rhs.startedAt
    }

    private static func shouldPresentStoppedPanelStatus(for record: SessionRecord) -> Bool {
        guard record.isActive == false,
              let status = record.status else {
            return false
        }
        // Stopped sessions should not keep rendering a live working spinner in
        // the panel header after the active sidebar entry disappears.
        return status.kind != .idle && status.kind != .working
    }

    private static func projectedStatus(
        from record: SessionRecord,
        at now: Date
    ) -> (status: SessionStatus, projection: SessionStatusProjection)? {
        guard record.isActive else {
            return record.status.map { ($0, .none) }
        }
        if record.isStartingRestore {
            // The agent has no turn yet, so it lists as an idle one does.
            // `isStartingRestore` is what holds messages back.
            return (SessionStatus(kind: .idle, summary: "Starting", detail: "Starting"), .none)
        }

        let outstandingCount = record.backgroundActivitiesByID.count
        let pendingBackgroundTaskCount = record.pendingBackgroundTaskCount

        switch record.status?.kind {
        case .needsApproval, .error, .working:
            return record.status.map { ($0, .none) }
        case .idle, .ready, nil:
            if outstandingCount > 0 || pendingBackgroundTaskCount > 0 {
                return (
                    SessionStatus(
                        kind: .working,
                        summary: "Working",
                        detail: record.status?.detail
                    ),
                    .waitingOnChildren(
                        childCount: outstandingCount,
                        pendingBackgroundTaskCount: pendingBackgroundTaskCount
                    )
                )
            }

            guard let rawStatus = record.status else {
                return nil
            }
            if shouldProjectResuming(record: record, now: now) {
                return (
                    SessionStatus(
                        kind: .working,
                        summary: "Working",
                        detail: "Resuming…"
                    ),
                    .resuming
                )
            }
            return (rawStatus, .none)
        }
    }

    private static func shouldProjectResuming(
        record: SessionRecord,
        now: Date
    ) -> Bool {
        guard record.backgroundActivitiesByID.isEmpty,
              record.pendingBackgroundTaskCount == 0,
              let rawStatusKind = record.status?.kind,
              rawStatusKind == .idle || rawStatusKind == .ready,
              let lastActivityFinishedAt = record.lastActivityFinishedAt,
              record.statusUpdatedAt.map({ $0 < lastActivityFinishedAt }) ?? true else {
            return false
        }
        return now < lastActivityFinishedAt.addingTimeInterval(Self.resumeProjectionGraceInterval)
    }
}

private extension SessionRegistry {
    enum CodingKeys: String, CodingKey {
        case sessionsByID
        case activeSessionIDByPanelID
        case sessionOrder
    }

    static func normalizedSessionOrder(
        _ sessionOrder: [String],
        sessionsByID: [String: SessionRecord]
    ) -> [String] {
        let knownSessionIDs = Set(sessionsByID.keys)
        var seenSessionIDs = Set<String>()
        var normalizedOrder = sessionOrder.filter { sessionID in
            guard knownSessionIDs.contains(sessionID) else {
                return false
            }
            return seenSessionIDs.insert(sessionID).inserted
        }

        let missingSessionIDs = sessionsByID.values
            .sorted { lhs, rhs in
                if lhs.startedAt != rhs.startedAt {
                    return lhs.startedAt < rhs.startedAt
                }
                return lhs.sessionID < rhs.sessionID
            }
            .map(\.sessionID)
            .filter { seenSessionIDs.contains($0) == false }
        normalizedOrder.append(contentsOf: missingSessionIDs)
        return normalizedOrder
    }

    static func mergedBackgroundActivity(
        existing: SessionBackgroundActivity,
        incoming: SessionBackgroundActivity
    ) -> SessionBackgroundActivity {
        SessionBackgroundActivity(
            id: existing.id,
            kind: existing.kind,
            displayName: incoming.displayName ?? existing.displayName,
            command: incoming.command ?? existing.command,
            executionProfile: mergedExecutionProfile(
                existing: existing.executionProfile,
                incoming: incoming.executionProfile
            ),
            processID: incoming.processID ?? existing.processID,
            preserveWhenUnlisted: existing.preserveWhenUnlisted || incoming.preserveWhenUnlisted,
            startedAt: existing.startedAt,
            lastUpdatedAt: incoming.lastUpdatedAt
        )
    }

    static func mergedExecutionProfile(
        existing: SessionAgentExecutionProfile?,
        incoming: SessionAgentExecutionProfile?
    ) -> SessionAgentExecutionProfile? {
        guard let incoming else { return existing }
        let merged = SessionAgentExecutionProfile(
            modelIdentifier: incoming.modelIdentifier ?? existing?.modelIdentifier,
            reasoningEffort: incoming.reasoningEffort ?? existing?.reasoningEffort
        )
        return merged.isEmpty ? nil : merged
    }

    static func defaultActivityDisplayName(for kind: SessionBackgroundActivityKind) -> String {
        switch kind {
        case .childAgent:
            return "Child agent"
        case .subagent:
            return "Sub-agent"
        }
    }

    static func ancestorSessionIDs(
        of sessionID: String,
        activeRecordsByID: [String: SessionRecord]
    ) -> Set<String> {
        var ancestors = Set<String>()
        var visited = Set<String>([sessionID])
        var nextParentID = activeRecordsByID[sessionID]?.parentSessionID

        while let parentID = nextParentID {
            ancestors.insert(parentID)
            guard visited.insert(parentID).inserted else {
                break
            }
            nextParentID = activeRecordsByID[parentID]?.parentSessionID
        }

        return ancestors
    }
}

extension SessionRegistry {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let sessionsByID = try container.decodeIfPresent([String: SessionRecord].self, forKey: .sessionsByID) ?? [:]
        let activeSessionIDByPanelID = try container.decodeIfPresent(
            [UUID: String].self,
            forKey: .activeSessionIDByPanelID
        ) ?? [:]
        let sessionOrder = try container.decodeIfPresent([String].self, forKey: .sessionOrder) ?? []
        self.init(
            sessionsByID: sessionsByID,
            activeSessionIDByPanelID: activeSessionIDByPanelID,
            sessionOrder: sessionOrder
        )
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(sessionsByID, forKey: .sessionsByID)
        try container.encode(activeSessionIDByPanelID, forKey: .activeSessionIDByPanelID)
        try container.encode(sessionOrder, forKey: .sessionOrder)
    }
}
