import RemoteProtocol
import AppKit
import CodexReconciliation
import Combine
import CoreState
import CryptoKit
import Darwin
import Foundation

enum CodexSubagentRolloutObservation: Equatable, Sendable {
    case started(CodexSessionBackgroundActivity)
    case finished(CodexSessionBackgroundActivity)
    case streamReset
}

/// Process-local proof that the current managed session owns a provider-native
/// session and transcript path observed during this Toastty launch.
///
/// Persisted resume records deliberately do not carry this authority: a fresh
/// app process must reconfirm ownership before remote input can bootstrap.
struct ManagedNativeSessionBindingConfirmation: Equatable, Sendable {
    let managedSessionID: String
    let bindingID: UUID
    let agent: AgentKind
    let panelID: UUID
    let nativeSessionID: String
    let sessionFilePath: String
    let confirmedAt: Date
}

/// Bounded, process-local provider history published by launch-scoped hooks,
/// plugins, and extensions. It supplements native Codex/Claude transcript
/// files without creating another durable transcript on disk.
struct ManagedProviderConversationFeedSnapshot: Equatable, Sendable {
    let managedSessionID: String
    let provider: AgentKind
    let nativeSessionID: String
    let snapshotID: String
    let observations: [ProviderTranscriptObservation]
    let updatedAt: Date
}

/// An accepted session event for consumers that need routing identity without
/// directory paths, status details, or conversation content.
struct ManagedSessionActionableEvent: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case turnComplete
        case needsApproval
    }

    let eventID: UUID
    let kind: Kind
    /// Emission time. A held completion uses its release time after the delay.
    let timestamp: Date
    let sessionID: String
    let agent: AgentKind
    let workspaceID: UUID
    let panelID: UUID
}

@MainActor
final class SessionRuntimeStore: ObservableObject {
    typealias SessionStatusNotificationHandler = @Sendable (
        _ title: String,
        _ body: String,
        _ workspaceID: UUID,
        _ panelID: UUID,
        _ context: DesktopNotificationContext
    ) async -> Void
    typealias ApplicationActiveHandler = @MainActor () -> Bool

    @Published private(set) var sessionRegistry = SessionRegistry() {
        // After the change, so a reader that the publisher calls before the
        // change still gets answers for the registry it can read.
        didSet {
            statusReader = nil
            workspaceStatusCache = nil
        }
    }
    /// Reads statuses from the current registry; made at the first read.
    private var statusReader: SessionRegistry.WorkspaceStatusReader?
    /// `workspaceStatuses(for:at:)` answers for the current registry; see
    /// `WorkspaceStatusCache`.
    private var workspaceStatusCache: WorkspaceStatusCache?
    private var workspaceStatusGenerationCount = 0
    @Published var programStatusRevision: UInt64 = 0
    var programStatusRuntime = TerminalProgramStatusRuntime()
    var programStatusPublicationTask: Task<Void, Never>?
    /// Counts changes to the provider conversation feeds. Not `@Published`:
    /// no view reads the feeds from this store, and a published count would
    /// draw every view that observes the store again for each transcript
    /// line. `providerConversationRevisions` sends each new count.
    private(set) var providerConversationRevision: UInt64 = 0 {
        didSet {
            guard providerConversationRevision != oldValue else { return }
            providerConversationRevisions.send(providerConversationRevision)
        }
    }
    let providerConversationRevisions = PassthroughSubject<UInt64, Never>()
    /// What each subspace's Merge button is doing, by workspace, published
    /// for the button. `WorkspaceMergeCoordinator` owns and updates them.
    @Published private(set) var workspaceMergeRequests: [UUID: WorkspaceMergeRequest] = [:]
    /// Set once at launch; runs what the Merge button asks for.
    var workspaceMergeCoordinator: WorkspaceMergeCoordinator?
    /// Set once at launch; GitHub's last answer for each pull request,
    /// which tells the Merge button whether the pull request is ready.
    var pullRequestStateCache: PullRequestStateCache?
    /// Set once at launch; a task space's Merge button asks it first, so
    /// the task's agent can check the pull request before it merges.
    weak var taskCoordinator: TaskCoordinator?
    /// Set once at launch; exits an agent after its turn on request, and
    /// closes a phone-started session's pane after a clean agent exit.
    var sessionExitController: SessionExitController?

    /// Receives accepted actionable transitions after deduplication and any
    /// child/resume delay. Delivery is independent of shell hooks and Mac focus.
    var onActionableEvent: (@MainActor (ManagedSessionActionableEvent) -> Void)?

    /// Whether the turn of this session that ends now needs no reader: the
    /// coordinator's wake turn that it marked quiet. Its end then marks
    /// nothing unread, and sends no notification or push. The app sets it
    /// from the coordinator.
    var isQuietTurnEnd: (@MainActor (String) -> Bool)?

    var claudeQuestionBroker = ClaudeQuestionBroker()
    private var claudeQuestionWatchdog: Task<Void, Never>?

    private weak var store: AppStore?
    private var storeActionObserverToken: UUID?
    private struct SessionUnreadNotice: Equatable {
        let sessionID: String
        let workspaceID: UUID
        let stateReplacementGeneration: UInt64
        var retiredFromNavigation = false
    }
    private var exclusiveSessionUnreadByPanelID: [UUID: SessionUnreadNotice] = [:]
    private let agentHookDispatcher: AgentHookDispatcher?
    private var lastAcceptedHookStatusKindBySessionID: [String: SessionStatusKind] = [:]
    private var pendingHookReadyBySessionID: [String: PendingHookReady] = [:]
    /// Process-watch rows remain active after command completion so their
    /// ready/error result stays visible. Track the independently completed hook
    /// lifecycle so no later status can follow its `session-stop` event.
    private var completedHookLifecycleSessionIDs: Set<String> = []
    private var suppressedCodexVisibleErrorDetailBySessionID: [String: String] = [:]
    private struct CodexTerminalPermissionWait {
        var workingStatus: SessionStatus
        let announced: Bool
    }
    private var codexTerminalPermissionWaits: [String: CodexTerminalPermissionWait] = [:]
    private var codexSessionsWithPermissionReports: Set<String> = []
    private var codexSessionReconciliationBySessionID: [String: CodexSessionReconciliationRuntime] = [:]
    private var codexStatusTrackingSourceBySessionID: [String: CodexStatusTrackingSource] = [:]
    private struct CursorHookCorrelationState: Equatable {
        var conversationID: String
        var generationID: String?
        var cloudHandoff: Bool
        var observedGenerationIDs: Set<String> = []
    }
    private var cursorHookCorrelationBySessionID: [String: CursorHookCorrelationState] = [:]
    private var pendingCursorPromptBySessionID: [String: CursorHookEvent] = [:]
    private var grokHookStatesBySessionID: [String: GrokHookState] = [:]
    private var antigravityTaskStatesBySessionID: [String: AntigravityTaskState] = [:]
    private var grokSessionNameSourceBySessionID: [String: ProviderSessionNameSource] = [:]
    private var nativeBindingConfirmationBySessionID: [
        String: ManagedNativeSessionBindingConfirmation
    ] = [:]
    private(set) var observedResumeConversationBySessionID: [String: String] = [:]
    private var nativeBindingIDBySessionID: [String: UUID] = [:]
    private var nativeBindingSessionIDsWithLocalInput: Set<String> = []
    private var sessionsAwaitingResumePromptStabilization: Set<String> = []
    /// A launch command that Toastty typed into a shell and that the shell has
    /// not been seen to start. While one is pending for a session, a shell at
    /// its prompt does not mean that the session's agent has ended.
    private struct PendingManagedLaunchCommand {
        let submittedAt: Date
        /// The shell showed its prompt at or after submission. Only then does
        /// a busy shell mean that it runs the typed command, and a finished
        /// command that the typed one ended. Before the first prompt, a
        /// starting shell is busy too.
        var shellShowedPrompt: Bool
        /// The shell finished the typed command during a restore: the
        /// agent's process ended, or the line never started it. A later
        /// report in the terminal can then come from another process.
        var shellFinishedTheCommand = false
    }
    private var pendingManagedLaunchCommandsBySessionID: [String: PendingManagedLaunchCommand] = [:]
    /// The sessions whose agent Toastty runs as its own process, not in the
    /// session's terminal (`DirectConversationSession`). That terminal stays
    /// at its shell prompt for the whole session, so its prompt, its
    /// commands and its keys say nothing about the agent.
    private var directSessionIDs: Set<String> = []
    /// The sessions whose agent reported its start through Toastty's
    /// hooks. A session file found on disk confirms the same binding, and
    /// says nothing about the hooks.
    private var sessionIDsWithStartReportFromHook: Set<String> = []
    /// How long a typed launch command may wait for its shell to start it.
    /// The longest wait seen on a loaded machine was 2 s. The limit leaves a
    /// wide margin, and still ends a launch whose command never starts.
    static let managedLaunchCommandStartTimeout: TimeInterval = 30
    /// When someone last typed into each panel, with or without a session.
    private var lastLocalInputAtByPanelID: [UUID: Date] = [:]
    /// When a person last typed, pasted or dropped a file into each panel.
    /// Unlike `lastLocalInputAtByPanelID`, text that Toastty or the CLI
    /// typed does not count.
    private var lastUserInputAtByPanelID: [UUID: Date] = [:]
    /// The same, without the keys a person pressed while the panel's agent
    /// waited for an approval or an answer: they answer that prompt and
    /// leave nothing in the agent's own prompt.
    private var lastPromptInputAtByPanelID: [UUID: Date] = [:]
    /// When each panel's input last asked the task system to save its time.
    private var userInputSaveRequestedAtByPanelID: [UUID: Date] = [:]
    private struct ManagedProviderConversationFeedState {
        var snapshot: ManagedProviderConversationFeedSnapshot
        var seenFingerprints: Set<String>
    }
    private var providerConversationFeedsBySessionID: [
        String: ManagedProviderConversationFeedState
    ] = [:]
    private static let maximumProviderConversationObservationCount = 20_000
    private var pendingCodexHookApprovalBySessionID: [String: PendingCodexHookApproval] = [:]
    private var pendingCodexHookApprovalTaskBySessionID: [String: Task<Void, Never>] = [:]
    private let providerSessionNameReader = ProviderSessionNameReader()
    /// Where provider name sources resolve `CODEX_HOME` and Cursor's config
    /// directory. Injected so tests can point them at a temporary directory.
    private let providerSessionNameEnvironment: [String: String]
    private var providerSessionNameRefreshTaskBySessionID: [String: Task<Void, Never>] = [:]
    private var providerSessionNameRefreshPendingSessionIDs: Set<String> = []
    /// Bumped per read so a stale continuation cannot clear or overwrite the
    /// state of a newer one after a teardown and restart under the same ID.
    private var providerSessionNameRefreshGenerationBySessionID: [String: Int] = [:]
    private var providerSessionNamePollTaskBySessionID: [String: Task<Void, Never>] = [:]
    /// Remains after the task stops: each bound conversation gets one short
    /// retry window, even if it stays unnamed across later turns.
    private var providerSessionNamePolledSourceBySessionID: [String: ProviderSessionNameSource] = [:]
    private let providerSessionNamePollIntervalNanoseconds: UInt64
    private static let maximumProviderSessionNamePolls = 15
    private var pendingPanelParentSessionIDs: [UUID: PendingPanelParentSessionID] = [:]
    private let sendSessionStatusNotification: SessionStatusNotificationHandler
    private let isApplicationActive: ApplicationActiveHandler
    private let codexHookApprovalDeferralNanoseconds: UInt64
    private let backgroundActivityReapIntervalNanoseconds: UInt64
    private let maximumBackgroundActivityAge: TimeInterval
    private var backgroundActivityReaperTask: Task<Void, Never>?
    private var resumeGraceRepublishTask: Task<Void, Never>?
    private var resumeGraceRepublishExpiry: Date?
    private let initialPromptTurnTimeoutNanoseconds: UInt64
    /// Sessions launched with their first prompt whose agent has not
    /// reported that turn yet, each with the timer that ends the wait.
    private var initialPromptTurnTimeoutTasksBySessionID: [String: Task<Void, Never>] = [:]
    /// Sessions whose wait for the first prompt's turn ran out with no
    /// report from the agent, until the agent reports a status or the
    /// session stops. Such an agent most likely waits for an answer in its
    /// terminal, as a login or a folder-trust question comes before its
    /// first report. Each change comes with a change of the session's
    /// status or a stop, so readers that follow the registry see it.
    private(set) var sessionIDsWithUnstartedFirstPrompt: Set<String> = []
    private var backgroundActivityFinishTombstonesBySessionID: [String: [String: Date]] = [:]
    private var codexSubagentReconcilerBySessionID: [String: CodexSubagentReconciler] = [:]
    /// Teammate metadata outlives each active turn so a resumed teammate can
    /// reuse its row without keeping an idle teammate in the waiting count.
    private var claudeTeammateTemplatesBySessionID: [String: [String: SessionBackgroundActivity]] = [:]
    private var claudeTeammateApprovalsBySessionID: [String: ClaudeTeammateApprovalState] = [:]
    private static let backgroundActivityFinishTombstoneTTL: TimeInterval = 120
    private static let pendingPanelParentSessionIDTTL: TimeInterval = 120
    private static let maximumPidlessSubagentBackgroundActivityAge: TimeInterval = 30 * 60

    private struct PendingPanelParentSessionID: Equatable {
        let sessionID: String
        let recordedAt: Date
    }

    /// A `turn-complete` hook event held while the session still projects as
    /// waiting on children or resuming. `previousKind` preserves the accepted
    /// kind the session transitioned from when `ready` was first requested.
    private struct PendingHookReady: Equatable {
        let id = UUID()
        let previousKind: SessionStatusKind?
    }

    private struct ClaudeTeammateApprovalKey: Hashable {
        let agentID: String
        let toolUseID: String?
    }

    private struct ClaudeTeammateApproval {
        let status: SessionStatus
        let requestedAt: Date
    }

    private struct ClaudeTeammateApprovalState {
        let priorStatus: SessionStatus?
        var pendingByKey: [ClaudeTeammateApprovalKey: ClaudeTeammateApproval]
        var lastWrittenKey: ClaudeTeammateApprovalKey
        var lastWrittenStatus: SessionStatus
        var lastWrittenAt: Date
    }

    enum CodexStatusInfoEvent: Equatable {
        case stopApplied
        case transitionedToWorking
    }

    static func codexStatusInfoEvent(
        isCodexStop: Bool,
        previousKind: SessionStatusKind?,
        currentKind: SessionStatusKind?
    ) -> CodexStatusInfoEvent? {
        if isCodexStop {
            return .stopApplied
        }
        guard let previousKind,
              previousKind != .working,
              currentKind == .working else {
            return nil
        }
        return .transitionedToWorking
    }

    static func codexRootProgressLogSource(_ observation: CodexRootProgressObservation) -> String {
        switch observation {
        case .hookWorking:
            return "hook"
        case .sessionLogWorking, .sessionLogTurnAborted:
            return "session_log"
        case .visibleTextWorking:
            return "visible_text"
        case .localInterrupt:
            return "local_interrupt"
        }
    }

    private struct WorkspaceStatusDiagnosticRow: Equatable {
        let sessionID: String
        let panelID: UUID
        let agent: AgentKind
        let statusKind: SessionStatusKind
        let projection: SessionStatusProjection
        let isActive: Bool
        let isWorkspaceScoped: Bool

        var summary: String {
            [
                panelID.uuidString,
                sessionID,
                agent.rawValue,
                statusKind.rawValue,
                Self.projectionSummary(projection),
                isActive ? "active" : "stopped",
                isWorkspaceScoped ? "scoped" : "unscoped",
            ].joined(separator: ":")
        }

        private static func projectionSummary(_ projection: SessionStatusProjection) -> String {
            switch projection {
            case .none:
                return "projection_none"
            case .waitingOnChildren(let childCount, let pendingBackgroundTaskCount):
                return "projection_waiting_children_\(childCount)_pending_\(pendingBackgroundTaskCount)"
            case .resuming:
                return "projection_resuming"
            }
        }
    }

    init(
        sendSessionStatusNotification: @escaping SessionStatusNotificationHandler = SessionRuntimeStore.defaultSendSessionStatusNotification,
        isApplicationActive: @escaping ApplicationActiveHandler = SessionRuntimeStore.defaultIsApplicationActive,
        agentHookDispatcher: AgentHookDispatcher? = nil,
        codexHookApprovalDeferralNanoseconds: UInt64 = 1_000_000_000,
        backgroundActivityReapIntervalNanoseconds: UInt64 = 10_000_000_000,
        maximumBackgroundActivityAge: TimeInterval = 8 * 60 * 60,
        providerSessionNameEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        providerSessionNamePollIntervalNanoseconds: UInt64 = 2_000_000_000,
        initialPromptTurnTimeoutNanoseconds: UInt64 = 60_000_000_000
    ) {
        self.sendSessionStatusNotification = sendSessionStatusNotification
        self.isApplicationActive = isApplicationActive
        self.agentHookDispatcher = agentHookDispatcher
        self.codexHookApprovalDeferralNanoseconds = codexHookApprovalDeferralNanoseconds
        self.backgroundActivityReapIntervalNanoseconds = backgroundActivityReapIntervalNanoseconds
        self.maximumBackgroundActivityAge = maximumBackgroundActivityAge
        self.providerSessionNameEnvironment = providerSessionNameEnvironment
        self.providerSessionNamePollIntervalNanoseconds = providerSessionNamePollIntervalNanoseconds
        self.initialPromptTurnTimeoutNanoseconds = initialPromptTurnTimeoutNanoseconds
    }

    func bind(store: AppStore) {
        self.store = store
        synchronize(with: store.state)

        guard storeActionObserverToken == nil else { return }
        storeActionObserverToken = store.addActionAppliedObserver { [weak self] action, previousState, nextState in
            self?.trackSessionUnreadNotice(action: action, previousState: previousState, nextState: nextState)
            self?.acknowledgeProgramStatusAfterRead(action: action, previousState: previousState, state: nextState)
            self?.collapseReadyStatusAfterReadIfNeeded(
                action: action,
                previousState: previousState,
                nextState: nextState
            )
            self?.synchronize(with: nextState)
        }
    }

    func unbind() {
        if let storeActionObserverToken,
           let store {
            store.removeActionAppliedObserver(storeActionObserverToken)
        }
        storeActionObserverToken = nil
        exclusiveSessionUnreadByPanelID.removeAll()
        store = nil
        resumeGraceRepublishTask?.cancel()
        resumeGraceRepublishTask = nil
        resumeGraceRepublishExpiry = nil
    }

    func reset() {
        exclusiveSessionUnreadByPanelID.removeAll()
        programStatusPublicationTask?.cancel()
        programStatusPublicationTask = nil
        programStatusRuntime = .init()
        programStatusRevision &+= 1
        claudeQuestionBroker.clear()
        claudeQuestionWatchdog?.cancel()
        claudeQuestionWatchdog = nil
        sessionRegistry = SessionRegistry()
        lastAcceptedHookStatusKindBySessionID = [:]
        pendingHookReadyBySessionID = [:]
        completedHookLifecycleSessionIDs = []
        suppressedCodexVisibleErrorDetailBySessionID = [:]
        codexTerminalPermissionWaits = [:]
        codexSessionsWithPermissionReports = []
        codexSessionReconciliationBySessionID = [:]
        codexStatusTrackingSourceBySessionID = [:]
        nativeBindingConfirmationBySessionID = [:]
        observedResumeConversationBySessionID = [:]
        nativeBindingIDBySessionID = [:]
        nativeBindingSessionIDsWithLocalInput = []
        sessionsAwaitingResumePromptStabilization = []
        pendingManagedLaunchCommandsBySessionID = [:]
        directSessionIDs = []
        sessionIDsWithStartReportFromHook = []
        providerConversationFeedsBySessionID = [:]
        providerConversationRevision = 0
        backgroundActivityFinishTombstonesBySessionID = [:]
        codexSubagentReconcilerBySessionID = [:]
        claudeTeammateTemplatesBySessionID = [:]
        claudeTeammateApprovalsBySessionID = [:]
        pendingPanelParentSessionIDs = [:]
        for task in providerSessionNameRefreshTaskBySessionID.values {
            task.cancel()
        }
        providerSessionNameRefreshTaskBySessionID = [:]
        providerSessionNameRefreshPendingSessionIDs = []
        providerSessionNameRefreshGenerationBySessionID = [:]
        for task in providerSessionNamePollTaskBySessionID.values {
            task.cancel()
        }
        providerSessionNamePollTaskBySessionID = [:]
        providerSessionNamePolledSourceBySessionID = [:]
        grokSessionNameSourceBySessionID = [:]
        removeAllPendingCodexHookApprovals()
        backgroundActivityReaperTask?.cancel()
        backgroundActivityReaperTask = nil
        resumeGraceRepublishTask?.cancel()
        resumeGraceRepublishTask = nil
        resumeGraceRepublishExpiry = nil
    }

    var codexReconciliationRuntimeSessionIDsForTesting: Set<String> {
        Set(codexSessionReconciliationBySessionID.keys)
    }

    func codexRootTurnSnapshotForTesting(sessionID: String) -> CodexRootTurnSnapshot? {
        codexSessionReconciliationBySessionID[sessionID]?.rootTurn.snapshot
    }

    func codexAutoReviewedPermissionTurnIDsForTesting(sessionID: String) -> [String] {
        codexSessionReconciliationBySessionID[sessionID]?.approval.snapshot.autoReviewedTurnIDs ?? []
    }

    func hasPendingCodexHookApprovalForTesting(sessionID: String) -> Bool {
        pendingCodexHookApprovalBySessionID[sessionID] != nil
    }

    @discardableResult
    func confirmNativeSessionBinding(
        managedSessionID: String,
        panelID: UUID,
        record: ManagedAgentResumeRecord
    ) -> Bool {
        confirmNativeSessionBinding(
            managedSessionID: managedSessionID,
            panelID: panelID,
            agent: record.agent,
            nativeSessionID: record.nativeSessionID,
            sessionFilePath: record.sessionFilePath,
            at: record.capturedAt
        )
    }

    private func confirmNativeSessionBinding(
        managedSessionID: String,
        panelID: UUID,
        agent: AgentKind,
        nativeSessionID: String,
        sessionFilePath: String,
        at date: Date
    ) -> Bool {
        guard let activeSession = sessionRegistry.activeSession(sessionID: managedSessionID),
              ProviderTranscriptSupport.isManagedProvider(agent),
              activeSession.panelID == panelID,
              activeSession.agent == agent,
              let bindingID = nativeBindingIDBySessionID[managedSessionID] else {
            return false
        }

        let candidate = ManagedNativeSessionBindingConfirmation(
            managedSessionID: managedSessionID,
            bindingID: bindingID,
            agent: agent,
            panelID: panelID,
            nativeSessionID: nativeSessionID,
            sessionFilePath: sessionFilePath,
            confirmedAt: date
        )
        if let existing = nativeBindingConfirmationBySessionID[managedSessionID],
           existing.bindingID == candidate.bindingID,
           existing.agent == candidate.agent,
           existing.panelID == candidate.panelID,
           existing.nativeSessionID == candidate.nativeSessionID,
           existing.sessionFilePath == candidate.sessionFilePath {
            // A repeated observation of the same current binding refreshes
            // persisted resume metadata but must not revoke send authority
            // merely because its capture timestamp changed.
            return true
        }
        invalidateClaudeQuestionBinding(sessionID: managedSessionID)
        // `/clear` rebinds the same managed session to a new provider
        // conversation, keeping `bindingID`. The name we already read belongs
        // to the old conversation, so drop it rather than letting it sit on
        // the new one until the provider names that one.
        let boundToADifferentConversation = nativeBindingConfirmationBySessionID[managedSessionID]
            .map { $0.nativeSessionID != candidate.nativeSessionID
                || $0.sessionFilePath != candidate.sessionFilePath } ?? false
        objectWillChange.send()
        nativeBindingConfirmationBySessionID[managedSessionID] = candidate
        if boundToADifferentConversation {
            cancelProviderSessionNameRefresh(sessionID: managedSessionID)
            cancelProviderSessionNamePolling(sessionID: managedSessionID)
            providerSessionNamePolledSourceBySessionID.removeValue(forKey: managedSessionID)
            clearProviderSessionName(sessionID: managedSessionID)
        }
        // A binding can be confirmed after the session's first turns, so read
        // the name here too rather than waiting for the next status change.
        refreshProviderSessionNameIfNeeded(sessionID: managedSessionID)
        return true
    }

    func nativeSessionBindingConfirmation(
        for managedSessionID: String
    ) -> ManagedNativeSessionBindingConfirmation? {
        nativeBindingConfirmationBySessionID[managedSessionID]
    }

    /// The native conversation the observer is looking for. It is a
    /// progress signal and does not confirm a binding for this session.
    func setObservedResumeConversation(sessionID: String, conversationID: String?) {
        guard observedResumeConversationBySessionID[sessionID] != conversationID else { return }
        objectWillChange.send()
        observedResumeConversationBySessionID[sessionID] = conversationID
    }

    /// Set before Toastty types the launch command for an ended Claude Coordinator.
    func markFirstPromptForResumeStabilization(sessionID: String) {
        sessionsAwaitingResumePromptStabilization.insert(sessionID)
    }

    func awaitsResumePromptStabilization(sessionID: String) -> Bool {
        sessionsAwaitingResumePromptStabilization.contains(sessionID)
    }

    func completeResumePromptStabilization(_ confirmation: ManagedNativeSessionBindingConfirmation) -> Bool {
        let sessionID = confirmation.managedSessionID
        guard isCurrentNativeSessionBinding(confirmation),
              let session = sessionRegistry.activeSession(sessionID: sessionID),
              sessionsAwaitingResumePromptStabilization.remove(sessionID) != nil else { return false }
        taskCoordinator?.recheckWakeAfterResume(sessionID: sessionID, workspaceID: session.workspaceID)
        return true
    }

    /// Records user- or automation-authored terminal input against the exact
    /// active session binding. Toastty's own managed launch/resume command is
    /// lifecycle control input and deliberately bypasses this path. Because
    /// this happens on the same actor as `startSession`, a later debounced
    /// projection sync cannot accidentally move the input before its safety
    /// baseline.
    func noteLocalInputForActiveSession(panelID: UUID) {
        acknowledgePresentedProgramStatusResults(panelID: panelID)
        let now = Date()
        lastLocalInputAtByPanelID[panelID] = now
        guard let activeSession = sessionRegistry.activeSession(for: panelID) else { return }
        if activeSession.status?.kind != .needsApproval {
            lastPromptInputAtByPanelID[panelID] = now
        }
        nativeBindingSessionIDsWithLocalInput.insert(activeSession.sessionID)
    }

    /// When user- or automation-authored input last reached `panelID`.
    func lastLocalInputAt(panelID: UUID) -> Date? {
        lastLocalInputAtByPanelID[panelID]
    }

    func noteUserInput(panelID: UUID) {
        let now = Date()
        lastUserInputAtByPanelID[panelID] = now
        if sessionRegistry.activeSession(for: panelID)?.status?.kind != .needsApproval {
            lastPromptInputAtByPanelID[panelID] = now
        }
        // Typing changes nothing else that the task system follows, so ask
        // it to save the time: once per save interval for each panel, and
        // outside the key event.
        guard taskCoordinator != nil,
              now.timeIntervalSince(userInputSaveRequestedAtByPanelID[panelID] ?? .distantPast)
              >= TaskStateTimes.userInputSaveInterval else { return }
        userInputSaveRequestedAtByPanelID[panelID] = now
        Task { @MainActor [weak self] in
            self?.taskCoordinator?.recordStateTimes()
        }
    }

    /// When a person last typed, pasted or dropped a file into `panelID`.
    func lastUserInputAt(panelID: UUID) -> Date? {
        lastUserInputAtByPanelID[panelID]
    }

    /// When user or automation input last reached the agent's prompt.
    /// Input in an approval or answer does not count.
    func lastPromptInputAt(panelID: UUID) -> Date? {
        lastPromptInputAtByPanelID[panelID]
    }

    /// A remote user released the Mac draft lock: they say the composer holds
    /// nothing typed locally, so the active binding counts as clean again.
    func clearLocalInputForActiveSession(panelID: UUID) {
        guard let activeSession = sessionRegistry.activeSession(for: panelID) else { return }
        nativeBindingSessionIDsWithLocalInput.remove(activeSession.sessionID)
    }

    private func acknowledgeProgramStatusAfterRead(action: AppAction, previousState: AppState, state: AppState) {
        let panelID: UUID
        switch action {
        case .focusPanel(_, let panel), .markPanelNotificationsRead(_, let panel):
            panelID = panel
        default:
            guard let focusedPanel = state.selectedWorkspaceSelection()?.workspace.focusedPanelID,
                  previousState.selectedWorkspaceSelection()?.workspace.focusedPanelID != focusedPanel else { return }
            panelID = focusedPanel
        }
        guard isApplicationActive(), isPanelCurrentlyFocused(panelID, state: state) else { return }
        acknowledgePresentedProgramStatusResults(panelID: panelID)
    }

    /// Activation can follow a notification click that already cleared unread
    /// while the app was inactive. Acknowledge the visible result in that case too.
    func acknowledgeViewedProgramStatusResults() {
        guard let store, isApplicationActive(),
              let panelID = store.state.selectedWorkspaceSelection()?.workspace.focusedPanelID else { return }
        acknowledgePresentedProgramStatusResults(panelID: panelID)
    }

    func handleProgramStatusCompletion(
        panelID: UUID,
        previousRecord: TerminalProgramStatusReport?,
        at now: Date
    ) {
        guard let store,
              let selection = store.state.workspaceSelection(containingPanelID: panelID),
              let row = programStatusRows(in: selection.workspace).first(where: { $0.panelID == panelID }),
              row.presentation.record.state == .done || row.presentation.record.state == .error,
              previousRecord != row.presentation.record,
              !(isApplicationActive() && isPanelCurrentlyFocused(panelID, state: store.state)) else { return }

        _ = store.send(.recordDesktopNotification(workspaceID: selection.workspaceID, panelID: panelID))
        let isError = row.presentation.record.state == .error

        Task { @MainActor [weak self] in
            guard let self, let store = self.store,
                  let currentSelection = store.state.workspaceSelection(containingPanelID: panelID),
                  let currentRow = self.programStatusRows(in: currentSelection.workspace).first(where: { $0.panelID == panelID }),
                  currentRow.presentation.record.state == row.presentation.record.state,
                  !(self.isApplicationActive() && self.isPanelCurrentlyFocused(panelID, state: store.state)) else { return }
            // Check and consume the limit only when the result is still
            // eligible to send. A cancelled queued send must not hide a later run.
            let lastSent = isError
                ? self.programStatusRuntime.lastErrorNotificationAtByPanel[panelID]
                : self.programStatusRuntime.lastNotificationAtByPanel[panelID]
            guard lastSent.map({ now.timeIntervalSince($0) >= 5 }) ?? true else { return }
            self.programStatusRuntime.lastNotificationAtByPanel[panelID] = now
            if isError { self.programStatusRuntime.lastErrorNotificationAtByPanel[panelID] = now }
            let body = currentRow.summary.map { currentRow.title + ": " + $0 } ?? currentRow.title
            await self.sendSessionStatusNotification(
                isError ? "Command failed" : "Command finished",
                body,
                currentSelection.workspaceID,
                panelID,
                DesktopNotificationContext(
                    workspaceTitle: currentSelection.workspace.title,
                    panelLabel: currentSelection.workspace.panelState(for: panelID)?.notificationLabel
                )
            )
        }
    }

    func isNativeSessionBindingInputClean(
        _ confirmation: ManagedNativeSessionBindingConfirmation
    ) -> Bool {
        isCurrentNativeSessionBinding(confirmation)
            && nativeBindingSessionIDsWithLocalInput.contains(confirmation.managedSessionID) == false
    }

    /// The confirmation is the active session's own, and the one thing
    /// against it is that keys reached the session's terminal: they answered
    /// a question of the agent's start, or they wait in its prompt.
    func nativeSessionBindingHasOnlyLocalInputAgainstIt(
        _ confirmation: ManagedNativeSessionBindingConfirmation
    ) -> Bool {
        isCurrentNativeSessionBinding(confirmation)
            && nativeBindingSessionIDsWithLocalInput.contains(confirmation.managedSessionID)
    }

    private func isCurrentNativeSessionBinding(
        _ confirmation: ManagedNativeSessionBindingConfirmation
    ) -> Bool {
        guard ProviderTranscriptSupport.isManagedProvider(confirmation.agent),
              nativeBindingConfirmationBySessionID[confirmation.managedSessionID] == confirmation,
              nativeBindingIDBySessionID[confirmation.managedSessionID] == confirmation.bindingID,
              let activeSession = sessionRegistry.activeSession(
                sessionID: confirmation.managedSessionID
              ),
              activeSession.agent == confirmation.agent,
              activeSession.panelID == confirmation.panelID else {
            return false
        }
        return true
    }

    @discardableResult
    func resetProviderConversationFeed(
        managedSessionID: String,
        provider: AgentKind,
        nativeSessionID: String,
        snapshotID: String,
        at date: Date
    ) -> Bool {
        // A direct session reports its own turns and requests, and nothing
        // reads the feed of its hooks. Kept, that feed would stay after the
        // session as the conversation's: its last turn end would read as a
        // terminal agent's, and the start report of the agent that goes on
        // with the conversation in the terminal (Continue in Terminal)
        // would count as a rewrite of it.
        guard directSessionIDs.contains(managedSessionID) == false else { return false }
        guard let activeSession = sessionRegistry.activeSession(sessionID: managedSessionID),
              activeSession.agent == provider,
              ProviderTranscriptSupport.isManagedProvider(provider),
              let confirmation = nativeBindingConfirmationBySessionID[managedSessionID],
              confirmation.panelID == activeSession.panelID,
              confirmation.agent == provider,
              confirmation.nativeSessionID == nativeSessionID,
              nativeSessionID.isEmpty == false,
              snapshotID.isEmpty == false else {
            return false
        }

        if providerConversationFeedsBySessionID[managedSessionID] != nil {
            claudeQuestionBroker.clear(sessionID: managedSessionID)
        }
        let sessionObservation = ProviderTranscriptObservation(
            timestamp: date,
            providerIdentity: nativeSessionID,
            fingerprint: "managed-session:\(nativeSessionID)",
            payload: .providerSessionObserved(providerSessionID: nativeSessionID),
            mayAuthorizeCurrentRuntime: false
        )
        providerConversationFeedsBySessionID[managedSessionID] =
            ManagedProviderConversationFeedState(
                snapshot: ManagedProviderConversationFeedSnapshot(
                    managedSessionID: managedSessionID,
                    provider: provider,
                    nativeSessionID: nativeSessionID,
                    snapshotID: snapshotID,
                    observations: [sessionObservation],
                    updatedAt: date
                ),
                seenFingerprints: [sessionObservation.fingerprint]
            )
        providerConversationRevision &+= 1
        return true
    }

    @discardableResult
    func ingestProviderConversationObservation(
        managedSessionID: String,
        provider: AgentKind,
        nativeSessionID: String,
        snapshotID: String,
        observation: ProviderTranscriptObservation
    ) -> Bool {
        guard let activeSession = sessionRegistry.activeSession(sessionID: managedSessionID),
              activeSession.agent == provider,
              var feed = providerConversationFeedsBySessionID[managedSessionID],
              feed.snapshot.provider == provider,
              feed.snapshot.nativeSessionID == nativeSessionID,
              feed.snapshot.snapshotID == snapshotID,
              feed.seenFingerprints.insert(observation.fingerprint).inserted else {
            return false
        }

        var observations = feed.snapshot.observations
        observations.append(observation)
        if observations.count > Self.maximumProviderConversationObservationCount {
            let overflow = observations.count - Self.maximumProviderConversationObservationCount
            for dropped in observations.prefix(overflow) {
                feed.seenFingerprints.remove(dropped.fingerprint)
            }
            observations.removeFirst(overflow)
        }
        feed.snapshot = ManagedProviderConversationFeedSnapshot(
            managedSessionID: managedSessionID,
            provider: provider,
            nativeSessionID: nativeSessionID,
            snapshotID: snapshotID,
            observations: observations,
            updatedAt: max(feed.snapshot.updatedAt, observation.timestamp)
        )
        providerConversationFeedsBySessionID[managedSessionID] = feed
        providerConversationRevision &+= 1
        return true
    }

    func providerConversationFeed(
        managedSessionID: String
    ) -> ManagedProviderConversationFeedSnapshot? {
        providerConversationFeedsBySessionID[managedSessionID]?.snapshot
    }

    func providerConversationFeed(
        provider: AgentKind,
        nativeSessionID: String
    ) -> ManagedProviderConversationFeedSnapshot? {
        providerConversationFeedsBySessionID.values
            .lazy
            .map(\.snapshot)
            .filter { $0.provider == provider && $0.nativeSessionID == nativeSessionID }
            .max { $0.updatedAt < $1.updatedAt }
    }

    func startSession(
        sessionID: String,
        agent: AgentKind,
        panelID: UUID,
        windowID: UUID,
        workspaceID: UUID,
        parentSessionID: String? = nil,
        usesSessionStatusNotifications: Bool = false,
        codexStatusTrackingSource: CodexStatusTrackingSource,
        displayTitleOverride: String? = nil,
        cwd: String?,
        repoRoot: String?,
        scopedWorkspaceIDs: Set<UUID>? = nil,
        launchReason: AgentHookLaunchReason = .managed,
        isStartingRestore: Bool = false,
        at now: Date
    ) {
        exclusiveSessionUnreadByPanelID.removeValue(forKey: panelID)
        var nextRegistry = sessionRegistry
        // A start that displaces this panel's active session (or restarts an
        // active session ID) ends the old lifecycle: tear it down through the
        // shared helper so `session-stop` fires exactly once for it.
        if let displaced = sessionRegistry.activeSession(for: panelID),
           displaced.sessionID != sessionID {
            tearDownActiveSession(displaced, reason: .replacedByNewSession, registry: &nextRegistry, at: now)
        }
        if let existing = sessionRegistry.sessionsByID[sessionID], existing.isActive {
            tearDownActiveSession(existing, reason: .replacedByNewSession, registry: &nextRegistry, at: now)
        }
        suppressedCodexVisibleErrorDetailBySessionID.removeValue(forKey: sessionID)
        codexSessionReconciliationBySessionID.removeValue(forKey: sessionID)
        nativeBindingConfirmationBySessionID.removeValue(forKey: sessionID)
        nativeBindingIDBySessionID[sessionID] = UUID()
        nativeBindingSessionIDsWithLocalInput.remove(sessionID)
        sessionsAwaitingResumePromptStabilization.remove(sessionID)
        pendingManagedLaunchCommandsBySessionID.removeValue(forKey: sessionID)
        if providerConversationFeedsBySessionID.removeValue(forKey: sessionID) != nil {
            providerConversationRevision &+= 1
        }
        backgroundActivityFinishTombstonesBySessionID.removeValue(forKey: sessionID)
        codexSubagentReconcilerBySessionID.removeValue(forKey: sessionID)
        claudeTeammateTemplatesBySessionID.removeValue(forKey: sessionID)
        claudeTeammateApprovalsBySessionID.removeValue(forKey: sessionID)
        removePendingCodexHookApproval(sessionID: sessionID)
        completedHookLifecycleSessionIDs.remove(sessionID)
        clearHookTransitionState(sessionID: sessionID)
        if agent == .codex {
            codexStatusTrackingSourceBySessionID[sessionID] = codexStatusTrackingSource
            codexSubagentReconcilerBySessionID[sessionID] = CodexSubagentReconciler(
                authority: codexSubagentAuthority(for: codexStatusTrackingSource)
            )
        } else {
            codexStatusTrackingSourceBySessionID.removeValue(forKey: sessionID)
            codexSubagentReconcilerBySessionID.removeValue(forKey: sessionID)
        }
        let previousProgramRecords = programStatusRuntime.recordsByPanel
        programStatusRuntime.start(panelID: panelID, sessionID: sessionID)
        scheduleProgramStatusPublication(ifRecordsChangedFrom: previousProgramRecords)
        let displayTitleOverride = displayTitleOverride ?? store.flatMap {
            Self.coordinatorSessionTitle(agent: agent, panelID: panelID, coordinatorPanelID: $0.state.coordinator?.panelID)
        }
        nextRegistry.startSession(
            sessionID: sessionID,
            agent: agent,
            panelID: panelID,
            windowID: windowID,
            workspaceID: workspaceID,
            parentSessionID: parentSessionID,
            usesSessionStatusNotifications: usesSessionStatusNotifications,
            displayTitleOverride: displayTitleOverride,
            cwd: cwd,
            repoRoot: repoRoot,
            scopedWorkspaceIDs: scopedWorkspaceIDs,
            isStartingRestore: isStartingRestore,
            at: now
        )
        ToasttyLog.info(
            "Started managed session",
            category: .terminal,
            metadata: sessionStartMetadata(
                sessionID: sessionID,
                agent: agent,
                panelID: panelID,
                windowID: windowID,
                workspaceID: workspaceID,
                parentSessionID: parentSessionID,
                usesSessionStatusNotifications: usesSessionStatusNotifications,
                displayTitleOverride: displayTitleOverride,
                scopedWorkspaceIDs: scopedWorkspaceIDs
            )
        )
        publish(nextRegistry, reason: "start_session", at: now)
        // Only a newly launched agent is new work: not a session restored
        // after relaunch, and not a process watch on a terminal command.
        if launchReason == .managed {
            reopenDoneWorkspaceIfNeeded(workspaceID: workspaceID, sessionID: sessionID, trigger: "session_start")
        }
        synchronizePersistedResumeRecordScope(sessionID: sessionID, in: nextRegistry)
        if let startedRecord = nextRegistry.sessionsByID[sessionID] {
            enqueueHookEvent(
                kind: .sessionStart,
                record: startedRecord,
                previousStatus: nil,
                newStatus: nil,
                launchReason: launchReason,
                at: now
            )
        }
    }

    func startProcessWatch(
        sessionID: String = UUID().uuidString,
        panelID: UUID,
        windowID: UUID,
        workspaceID: UUID,
        displayTitleOverride: String,
        cwd: String?,
        repoRoot: String?,
        at now: Date
    ) {
        startSession(
            sessionID: sessionID,
            agent: .processWatch,
            panelID: panelID,
            windowID: windowID,
            workspaceID: workspaceID,
            usesSessionStatusNotifications: true,
            codexStatusTrackingSource: .externallyReported,
            displayTitleOverride: displayTitleOverride,
            cwd: cwd,
            repoRoot: repoRoot,
            launchReason: .processWatch,
            at: now
        )
        updateStatus(
            sessionID: sessionID,
            status: Self.processWatchWorkingStatus,
            at: now
        )
    }

    func updateFiles(
        sessionID: String,
        files: [String],
        cwd: String?,
        repoRoot: String?,
        at now: Date
    ) {
        var nextRegistry = sessionRegistry
        nextRegistry.updateFiles(
            sessionID: sessionID,
            files: files,
            cwd: cwd,
            repoRoot: repoRoot,
            at: now
        )
        publish(nextRegistry, reason: "update_files", at: now)
    }

    func updateStatus(
        sessionID: String,
        status: SessionStatus,
        at now: Date
    ) {
        if status.kind == .error {
            reconcileClaudeBackgroundCompletions(sessionID: sessionID, at: now)
        }
        // Claude Code reports Ready again when its prompt has been idle for
        // a minute. After a turn that an API error ended, that reminder is
        // not a result: the failure stays until the next turn starts. Only
        // Claude's StopFailure hook gives a Claude session this status.
        if status.kind == .ready,
           let record = sessionRegistry.activeSession(sessionID: sessionID),
           record.agent == .claude,
           record.status?.kind == .error {
            return
        }
        // A root event owns the status even when its payload and timestamp
        // match the last teammate approval. Later child events cannot restore
        // the status that preceded that root event.
        claudeTeammateApprovalsBySessionID.removeValue(forKey: sessionID)
        updateStatus(
            sessionID: sessionID,
            status: status,
            origin: .provider,
            isUIOnlyReadyCollapse: false,
            statusUpdateSource: "direct",
            codexHookEvent: nil,
            at: now
        )
    }

    /// A launch that carries the agent's first prompt starts that turn at
    /// once, so the session shows working while the agent boots instead of
    /// idle. Until the agent reports another status, an idle report does not
    /// end the turn: pi and Grok report idle when they start, before they
    /// read the prompt. An interrupt does end it. An agent that reports
    /// nothing in time, for example because it stopped at a startup dialog,
    /// falls back to idle.
    func startInitialPromptTurn(sessionID: String, at now: Date) {
        updateStatus(
            sessionID: sessionID,
            status: SessionStatus(kind: .working, summary: "Working", detail: "Starting"),
            at: now
        )
        guard sessionRegistry.activeSession(sessionID: sessionID) != nil else { return }
        initialPromptTurnTimeoutTasksBySessionID[sessionID]?.cancel()
        let timeout = initialPromptTurnTimeoutNanoseconds
        initialPromptTurnTimeoutTasksBySessionID[sessionID] = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: timeout)
            guard Task.isCancelled == false else { return }
            self?.expireInitialPromptTurn(sessionID: sessionID)
        }
    }

    private func expireInitialPromptTurn(sessionID: String) {
        guard initialPromptTurnTimeoutTasksBySessionID.removeValue(forKey: sessionID) != nil,
              let record = sessionRegistry.activeSession(sessionID: sessionID) else { return }
        ToasttyLog.info(
            "Agent did not start its first prompt in time",
            category: .terminal,
            metadata: ["session_id": sessionID, "agent": record.agent.rawValue]
        )
        // Before the status changes, so that a reader of the new status
        // sees both.
        sessionIDsWithUnstartedFirstPrompt.insert(sessionID)
        updateSynthesizedStatus(sessionID: sessionID, status: Self.interruptedIdleStatus, at: Date())
    }

    private func endInitialPromptTurnWait(sessionID: String) {
        initialPromptTurnTimeoutTasksBySessionID.removeValue(forKey: sessionID)?.cancel()
    }

    private enum StatusUpdateOrigin {
        case provider
        case synthesized
    }

    /// Local terminal observations update the managed display without proving
    /// that provider status instrumentation has become available.
    private func updateSynthesizedStatus(sessionID: String, status: SessionStatus, at now: Date) {
        claudeTeammateApprovalsBySessionID.removeValue(forKey: sessionID)
        updateStatus(sessionID: sessionID, status: status, origin: .synthesized,
                     isUIOnlyReadyCollapse: false, statusUpdateSource: "local",
                     codexHookEvent: nil, at: now)
    }

    /// `isUIOnlyReadyCollapse` marks the synthetic focused/read `ready -> idle`
    /// collapse. It updates stored/UI state normally but is invisible to hook
    /// transition tracking: hooks compare accepted post-reconciliation status,
    /// and a UI-only collapse is not a provider transition.
    private func updateStatus(
        sessionID: String,
        status: SessionStatus,
        origin: StatusUpdateOrigin,
        isUIOnlyReadyCollapse: Bool,
        statusUpdateSource: String,
        codexHookEvent: CodexHookEvent?,
        at now: Date
    ) {
        let isStartingRestore = sessionRegistry.activeSession(sessionID: sessionID)?.isStartingRestore == true
        if isStartingRestore {
            // Only a report from this launch can release the restore. Shell
            // output and the time Return was typed cannot prove it started.
            guard origin == .provider, pendingManagedLaunchCommandsBySessionID[sessionID] != nil else { return }
        }
        // The agent's own report after the wait ran out: it started.
        if origin == .provider {
            sessionIDsWithUnstartedFirstPrompt.remove(sessionID)
        }
        if initialPromptTurnTimeoutTasksBySessionID[sessionID] != nil {
            guard status.kind != .idle else {
                ToasttyLog.debug(
                    "Kept the first prompt's turn working through an idle report",
                    category: .terminal,
                    metadata: ["session_id": sessionID, "status_update_source": statusUpdateSource]
                )
                return
            }
            // Only the agent's own report shows that its turn started; text
            // seen on screen may be left over from before the launch.
            if origin == .provider {
                endInitialPromptTurnWait(sessionID: sessionID)
            }
        }
        if codexTerminalPermissionWaits[sessionID] != nil, status.kind == .working {
            // Other tool activity can report progress while Codex waits.
            // Keep its latest detail for when the wait ends.
            codexTerminalPermissionWaits[sessionID]?.workingStatus = status
            return
        }
        let terminalWait = codexTerminalPermissionWaits.removeValue(forKey: sessionID)
        let priorWorkingStatus = terminalWait?.workingStatus
        var previousRecord = sessionRegistry.sessionsByID[sessionID]
        if let priorWorkingStatus {
            previousRecord?.status = priorWorkingStatus
        }
        let previousProjectedStatus = priorWorkingStatus ?? previousRecord.flatMap { record in
            sessionRegistry.panelStatus(for: record.panelID, at: now)?.status
        }
        let storedStatus = normalizedStatusForStorage(
            requestedStatus: status,
            previousRecord: previousRecord,
            state: store?.state
        )
        updateSuppressedCodexVisibleErrorDetailIfNeeded(
            previousRecord: previousRecord,
            sessionID: sessionID,
            nextStatus: storedStatus
        )
        var nextRegistry = sessionRegistry
        nextRegistry.updateStatus(
            sessionID: sessionID,
            status: storedStatus,
            fromAgent: isUIOnlyReadyCollapse == false,
            confirmsRestoreStartup: isStartingRestore,
            at: now
        )
        if isStartingRestore {
            pendingManagedLaunchCommandsBySessionID.removeValue(forKey: sessionID)
            if let record = nextRegistry.activeSession(sessionID: sessionID) {
                ToasttyLog.info("Restored managed agent reported startup", category: .terminal, metadata: [
                    "session_id": sessionID, "panel_id": record.panelID.uuidString, "agent": record.agent.rawValue,
                    "status_update_source": statusUpdateSource,
                ])
            }
        }
        if previousRecord?.turnStartedAt == nil, nextRegistry.sessionsByID[sessionID]?.turnStartedAt != nil {
            // Unread from an earlier turn must not be retired by this turn's exit.
            if let panelID = previousRecord?.panelID {
                exclusiveSessionUnreadByPanelID.removeValue(forKey: panelID)
            }
            sessionExitController?.handle(.turnStarted(sessionID: sessionID))
        }
        clearLaterFlagForMeaningfulSessionAdvanceIfNeeded(
            previousRecord: previousRecord,
            sessionID: sessionID,
            nextStatus: storedStatus,
            registry: &nextRegistry
        )
        if isUIOnlyReadyCollapse == false {
            // Compare the requested reconciled status, not `storedStatus`: the
            // focused-panel storage collapse must never hide a hook event.
            processHookStatusTransition(
                sessionID: sessionID,
                requestedKind: status.kind,
                registry: nextRegistry,
                approvalAlreadyAnnounced: terminalWait?.announced == true,
                at: now
            )
        }
        if let currentRecord = nextRegistry.sessionsByID[sessionID] {
            let transitionMetadata = sessionStatusTransitionMetadata(
                previousRecord: previousRecord,
                currentRecord: currentRecord,
                status: storedStatus,
                now: now
            )
            ToasttyLog.debug(
                "Updated managed session status",
                category: .terminal,
                metadata: transitionMetadata
            )
            logCodexStatusInfoEvent(
                Self.codexStatusInfoEvent(
                    isCodexStop: codexHookEvent?.isStop == true,
                    previousKind: previousRecord?.status?.kind,
                    currentKind: currentRecord.status?.kind
                ),
                currentRecord: currentRecord,
                requestedStatus: status,
                registry: nextRegistry,
                statusUpdateSource: statusUpdateSource,
                codexHookEvent: codexHookEvent,
                baseMetadata: transitionMetadata,
                now: now
            )
        }
        if origin == .provider, let accepted = nextRegistry.activeSession(sessionID: sessionID) {
            let previousProgramRecords = programStatusRuntime.recordsByPanel
            programStatusRuntime.claim(accepted)
            scheduleProgramStatusPublication(ifRecordsChangedFrom: previousProgramRecords)
        }
        publish(nextRegistry, reason: "update_status", at: now)
        // Read the status the registry accepted: it ignores updates for a
        // stopped session.
        if isUIOnlyReadyCollapse == false,
           let acceptedRecord = nextRegistry.activeSession(sessionID: sessionID),
           acceptedRecord.agent != .processWatch,
           let acceptedKind = acceptedRecord.status?.kind,
           Self.statusStartsNewWork(previousKind: previousRecord?.status?.kind, nextKind: acceptedKind) {
            if Self.turnStartFollowsNewInput(
                previousTurnEndedAt: previousRecord?.lastTurnEndedAt,
                previousTurnDuration: previousRecord?.lastTurnDuration,
                lastLocalInputAt: lastLocalInputAtByPanelID[acceptedRecord.panelID],
                lastPromptInputAt: lastPromptInputAtByPanelID[acceptedRecord.panelID],
                lastRemotePromptInputAt: sessionExitController?.remoteInputProbe?.lastRemotePromptDeliveryAt(
                    panelID: acceptedRecord.panelID
                )
            ) {
                reopenDoneWorkspaceIfNeeded(workspaceID: acceptedRecord.workspaceID, sessionID: sessionID, trigger: "turn_start")
            } else if store?.state.workspacesByID[acceptedRecord.workspaceID]?.doneAt != nil {
                ToasttyLog.info(
                    "Kept workspace done mark for a turn the agent started itself",
                    category: .terminal,
                    metadata: ["workspace_id": acceptedRecord.workspaceID.uuidString, "session_id": sessionID]
                )
            }
            taskCoordinator?.clearMarksForNewWork(taskSpaceWorkspaceID: acceptedRecord.workspaceID, sessionID: sessionID)
        }
        // Turn boundaries also catch later title changes after the short
        // first-turn polling window has ended.
        if previousRecord?.status?.kind != storedStatus.kind {
            refreshProviderSessionNameIfNeeded(sessionID: sessionID)
        }
        if shouldSuppressProjectedWaitingSideEffects(
            sessionID: sessionID,
            status: storedStatus,
            registry: nextRegistry
        ) {
            logProjectedWaitingSuppression(
                previousRecord: previousRecord,
                sessionID: sessionID,
                status: storedStatus,
                now: now
            )
        } else {
            clearUnreadForManagedSessionIfNeeded(
                previousRecord: previousRecord,
                sessionID: sessionID,
                status: storedStatus
            )
            handleActionableStatusTransitionIfNeeded(
                previousRecord: previousRecord,
                previousProjectedStatus: previousProjectedStatus,
                sessionID: sessionID,
                status: storedStatus
            )
        }
    }

    /// Reads the provider's generated session name off the main actor and
    /// stores it if it changed. A read that finds nothing leaves the existing
    /// name in place: the provider writes the name a turn or two in, and a
    /// transient read failure should not blank a row that already has one.
    private func refreshProviderSessionNameIfNeeded(sessionID: String) {
        guard let source = providerSessionNameSource(sessionID: sessionID) else { return }
        updateProviderSessionNamePolling(sessionID: sessionID, source: source)

        // One read in flight per session. A turn boundary arriving mid-read
        // is remembered rather than dropped, because that boundary is exactly
        // when the provider rewrites the name.
        guard providerSessionNameRefreshTaskBySessionID[sessionID] == nil else {
            providerSessionNameRefreshPendingSessionIDs.insert(sessionID)
            return
        }
        let generation = (providerSessionNameRefreshGenerationBySessionID[sessionID] ?? 0) + 1
        providerSessionNameRefreshGenerationBySessionID[sessionID] = generation
        providerSessionNameRefreshTaskBySessionID[sessionID] = Task { [weak self] in
            guard let reader = self?.providerSessionNameReader else { return }
            let name = await reader.readName(from: source)
            await MainActor.run { [weak self] in
                guard let self,
                      self.providerSessionNameRefreshGenerationBySessionID[sessionID] == generation else {
                    // A teardown, a rebind, or a newer read has superseded this
                    // one; its result and its bookkeeping are both stale.
                    return
                }
                self.providerSessionNameRefreshTaskBySessionID.removeValue(forKey: sessionID)
                let hasPendingRead = self.providerSessionNameRefreshPendingSessionIDs
                    .remove(sessionID) != nil
                if Task.isCancelled == false, let name {
                    self.applyProviderSessionName(
                        sessionID: sessionID,
                        providerSessionName: name,
                        readFrom: source
                    )
                }
                if Task.isCancelled == false, hasPendingRead {
                    self.refreshProviderSessionNameIfNeeded(sessionID: sessionID)
                }
            }
        }
    }

    /// Codex, Claude, and Grok can write their first title while a turn is still
    /// working. Retry for at most 30 seconds per bound conversation, then let
    /// the existing turn-boundary reads handle any later title changes.
    private func updateProviderSessionNamePolling(sessionID: String, source: ProviderSessionNameSource) {
        let record = sessionRegistry.activeSession(sessionID: sessionID)
        let isBusy = record?.status?.kind == .working || record?.status?.kind == .needsApproval
        guard (record?.agent == .codex || record?.agent == .claude || record?.agent == .grok),
              record?.providerSessionName == nil,
              isBusy else {
            cancelProviderSessionNamePolling(sessionID: sessionID)
            return
        }
        guard providerSessionNamePolledSourceBySessionID[sessionID] != source else { return }
        providerSessionNamePolledSourceBySessionID[sessionID] = source
        let interval = providerSessionNamePollIntervalNanoseconds
        providerSessionNamePollTaskBySessionID[sessionID] = Task { @MainActor [weak self] in
            for _ in 0 ..< Self.maximumProviderSessionNamePolls {
                do {
                    try await Task.sleep(nanoseconds: interval)
                } catch {
                    return
                }
                guard let self, self.providerSessionNameSource(sessionID: sessionID) == source,
                      let record = self.sessionRegistry.activeSession(sessionID: sessionID),
                      record.providerSessionName == nil,
                      record.status?.kind == .working || record.status?.kind == .needsApproval else {
                    return
                }
                self.refreshProviderSessionNameIfNeeded(sessionID: sessionID)
            }
            guard let self, Task.isCancelled == false else { return }
            self.providerSessionNamePollTaskBySessionID.removeValue(forKey: sessionID)
        }
    }

    private func cancelProviderSessionNamePolling(sessionID: String) {
        providerSessionNamePollTaskBySessionID.removeValue(forKey: sessionID)?.cancel()
    }

    private func cancelProviderSessionNameRefresh(sessionID: String) {
        providerSessionNameRefreshPendingSessionIDs.remove(sessionID)
        providerSessionNameRefreshTaskBySessionID.removeValue(forKey: sessionID)?.cancel()
        // Retiring the generation makes any continuation already scheduled on
        // the main actor a no-op, including its bookkeeping.
        providerSessionNameRefreshGenerationBySessionID[sessionID] =
            (providerSessionNameRefreshGenerationBySessionID[sessionID] ?? 0) + 1
    }

    /// Where the session's current provider conversation keeps its name.
    /// Transcript-supported providers use the confirmed native binding.
    /// Grok and Cursor use the root conversation accepted by their hooks.
    private func providerSessionNameSource(sessionID: String) -> ProviderSessionNameSource? {
        guard let record = sessionRegistry.activeSession(sessionID: sessionID) else { return nil }
        if record.agent == .grok {
            return grokSessionNameSourceBySessionID[sessionID]
        }
        if record.agent == .cursor {
            guard let conversationID = cursorHookCorrelationBySessionID[sessionID]?.conversationID else {
                return nil
            }
            return ProviderSessionNameReader.source(
                agent: .cursor,
                nativeSessionID: conversationID,
                sessionFilePath: "",
                environment: providerSessionNameEnvironment
            )
        }
        guard let confirmation = nativeSessionBindingConfirmation(for: sessionID),
              confirmation.agent == record.agent else {
            return nil
        }
        return ProviderSessionNameReader.source(
            agent: record.agent,
            nativeSessionID: confirmation.nativeSessionID,
            sessionFilePath: confirmation.sessionFilePath,
            environment: providerSessionNameEnvironment
        )
    }

    private func applyProviderSessionName(
        sessionID: String,
        providerSessionName: String,
        readFrom source: ProviderSessionNameSource
    ) {
        // The session may have been rebound to a different provider
        // conversation while the read was in flight. `bindingID` does not move
        // on that rebind, so the conversation's own identity, which the source
        // carries, is what decides whether this name still belongs here.
        guard providerSessionNameSource(sessionID: sessionID) == source,
              let record = sessionRegistry.activeSession(sessionID: sessionID),
              record.providerSessionName != providerSessionName else {
            return
        }
        setProviderSessionName(sessionID: sessionID, providerSessionName: providerSessionName)
    }

    /// Stores a name the provider reported through Toastty's plugin (opencode,
    /// MiMo Code) or extension (pi) rather than one Toastty reads from disk.
    /// The name must belong to the conversation this session is bound to now;
    /// the plugin forwards the binding first, so a mismatch means the name is
    /// stale or belongs to a conversation another panel owns.
    @discardableResult
    func applyReportedProviderSessionName(
        sessionID: String,
        agent: AgentKind,
        nativeSessionID: String,
        name: String
    ) -> Bool {
        guard let record = sessionRegistry.activeSession(sessionID: sessionID),
              record.agent == agent,
              let confirmation = nativeSessionBindingConfirmation(for: sessionID),
              confirmation.agent == agent,
              confirmation.nativeSessionID == nativeSessionID,
              let resolved = ProviderSessionNameParser.reportedSessionName(name, agent: agent),
              record.providerSessionName != resolved else {
            return false
        }
        setProviderSessionName(sessionID: sessionID, providerSessionName: resolved)
        return true
    }

    private func clearProviderSessionName(sessionID: String) {
        guard sessionRegistry.sessionsByID[sessionID]?.providerSessionName != nil else { return }
        setProviderSessionName(sessionID: sessionID, providerSessionName: nil)
    }

    private func setProviderSessionName(sessionID: String, providerSessionName: String?) {
        if providerSessionName != nil {
            cancelProviderSessionNamePolling(sessionID: sessionID)
        }
        let now = Date()
        var nextRegistry = sessionRegistry
        nextRegistry.updateProviderSessionName(
            sessionID: sessionID,
            providerSessionName: providerSessionName,
            at: now
        )
        publish(nextRegistry, reason: "provider_session_name", at: now)
    }

    private func logCodexStatusInfoEvent(
        _ event: CodexStatusInfoEvent?,
        currentRecord: SessionRecord,
        requestedStatus: SessionStatus,
        registry: SessionRegistry,
        statusUpdateSource: String,
        codexHookEvent: CodexHookEvent?,
        baseMetadata: [String: String],
        now: Date
    ) {
        guard currentRecord.agent == .codex,
              let event else {
            return
        }

        var metadata = baseMetadata
        let projected = registry.panelStatus(for: currentRecord.panelID, at: now)
        let state = codexLegacyPolicySnapshot(sessionID: currentRecord.sessionID)
        metadata["requested_status_kind"] = requestedStatus.kind.rawValue
        metadata["stored_status_kind"] = currentRecord.status?.kind.rawValue ?? "none"
        metadata["projected_status_kind"] = projected?.status.kind.rawValue ?? "none"
        metadata["status_projection"] = statusProjectionMetadata(projected?.projection)
        metadata["status_update_source"] = statusUpdateSource
        metadata["status_tracking_source"] = codexStatusTrackingSourceMetadata(
            sessionID: currentRecord.sessionID
        )
        metadata["root_thread_id"] = state.rootThreadID ?? "none"
        metadata["root_turn_id"] = state.rootTurnID ?? "none"
        metadata["hook_event_name"] = codexHookEvent?.hookEventName ?? "none"
        metadata["hook_thread_id"] = codexHookEvent?.threadID ?? "none"
        metadata["hook_turn_id"] = codexHookEvent?.turnID ?? "none"

        ToasttyLog.info(
            event == .stopApplied
                ? "Applied Codex Stop status"
                : "Codex session transitioned to working",
            category: .terminal,
            metadata: metadata
        )
    }

    private func statusProjectionMetadata(_ projection: SessionStatusProjection?) -> String {
        guard let projection else {
            return "none"
        }
        switch projection {
        case .none:
            return "none"
        case .waitingOnChildren(let childCount, let pendingBackgroundTaskCount):
            return "waiting_on_children(children:\(childCount),pending:\(pendingBackgroundTaskCount))"
        case .resuming:
            return "resuming"
        }
    }

    @discardableResult
    func updateBackgroundActivity(
        sessionID: String,
        activity: SessionBackgroundActivity,
        at now: Date
    ) -> Bool {
        pruneBackgroundActivityFinishTombstones(at: now)
        guard isBackgroundActivityFinishTombstoned(
            sessionID: sessionID,
            activityID: activity.id,
            at: now
        ) == false else {
            return false
        }
        var nextRegistry = sessionRegistry
        guard nextRegistry.updateBackgroundActivity(sessionID: sessionID, activity: activity, at: now) else {
            return false
        }
        ToasttyLog.debug(
            "Updated managed session background activity",
            category: .terminal,
            metadata: backgroundActivityMetadata(
                sessionID: sessionID,
                activity: activity,
                phase: .start
            )
        )
        publish(nextRegistry, reason: "update_background_activity", at: now)
        return true
    }

    @discardableResult
    func reopenBackgroundActivity(
        sessionID: String,
        activity: SessionBackgroundActivity,
        at now: Date
    ) -> Bool {
        // An authoritative lifecycle start can represent a new turn for an
        // activity ID that completed moments earlier.
        clearBackgroundActivityFinishTombstone(
            sessionID: sessionID,
            activityID: activity.id
        )
        var nextRegistry = sessionRegistry
        guard nextRegistry.reopenBackgroundActivity(
            sessionID: sessionID,
            activity: activity,
            at: now
        ) else {
            return false
        }
        ToasttyLog.debug(
            "Reopened managed session background activity",
            category: .terminal,
            metadata: backgroundActivityMetadata(
                sessionID: sessionID,
                activity: activity,
                phase: .start
            )
        )
        publish(nextRegistry, reason: "reopen_background_activity", at: now)
        return true
    }

    @discardableResult
    func syncBackgroundActivities(
        sessionID: String,
        kind: SessionBackgroundActivityKind,
        entries: [SessionBackgroundActivity],
        pendingBackgroundTasks: [SessionPendingBackgroundTask],
        preserveUnlistedActivities: Bool = false,
        at now: Date
    ) -> Bool {
        pruneBackgroundActivityFinishTombstones(at: now)
        let filteredEntries = entries.filter { entry in
            isBackgroundActivityFinishTombstoned(
                sessionID: sessionID,
                activityID: entry.id,
                at: now
            ) == false
        }
        let pendingTasks = pendingBackgroundTasks.filter {
            sessionRegistry.sessionsByID[sessionID]?.agent != .claude
                || !isBackgroundActivityFinishTombstoned(sessionID: sessionID, activityID: $0.id, at: now)
        }
        var nextRegistry = sessionRegistry
        guard nextRegistry.syncBackgroundActivities(
            sessionID: sessionID,
            kind: kind,
            entries: filteredEntries,
            pendingBackgroundTasks: pendingTasks,
            preserveUnlistedActivities: preserveUnlistedActivities,
            at: now
        ) else {
            return false
        }
        ToasttyLog.debug(
            "Synced managed session background activities",
            category: .terminal,
            metadata: [
                "session_id": sessionID,
                "activity_kind": kind.rawValue,
                "entry_count": String(filteredEntries.count),
                "skipped_tombstoned_entry_count": String(entries.count - filteredEntries.count),
                "pending_background_task_count": String(pendingTasks.count),
            ]
        )
        publish(nextRegistry, reason: "sync_background_activities", at: now)
        return true
    }

    /// StopFailure replaces the normal Stop snapshot. A finished job can
    /// still be identified by its completion notice in the bound transcript.
    private func reconcileClaudeBackgroundCompletions(sessionID: String, at now: Date) {
        guard let record = sessionRegistry.activeSession(sessionID: sessionID),
              record.agent == .claude, !record.pendingBackgroundTasks.isEmpty,
              let binding = nativeSessionBindingConfirmation(for: sessionID),
              binding.panelID == record.panelID, binding.agent == .claude,
              let nativeID = UUID(uuidString: binding.nativeSessionID),
              let attributes = try? FileManager.default.attributesOfItem(atPath: binding.sessionFilePath),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let handle = FileHandle(forReadingAtPath: binding.sessionFilePath) else { return }
        defer { try? handle.close() }
        let limit = 4 * 1024 * 1024
        guard let size = try? handle.seekToEnd() else { return }
        let offset = size > UInt64(limit) ? size - UInt64(limit) : 0
        do {
            try handle.seek(toOffset: offset)
            guard let data = try handle.read(upToCount: limit) else { return }
            var contents = String(decoding: data, as: UTF8.self)[...]
            if offset > 0 {
                guard let newline = contents.firstIndex(of: "\n") else { return }
                contents = contents[contents.index(after: newline)...]
            }
            let ids = ClaudeTranscriptParser.completedBackgroundTaskIDs(
                in: String(contents), nativeSessionID: nativeID, since: record.startedAt,
                pendingIDs: Set(record.pendingBackgroundTasks.map(\.id))
            )
            guard !ids.isEmpty else { return }
            for id in ids {
                recordBackgroundActivityFinishTombstone(sessionID: sessionID, activityID: id, at: now)
            }
            var nextRegistry = sessionRegistry
            if nextRegistry.finishPendingBackgroundTasks(sessionID: sessionID, ids: ids, at: now) {
                publish(nextRegistry, reason: "finish_claude_background_tasks", at: now)
            }
        } catch {
            // A missing or unreadable transcript proves no completion.
        }
    }

    @discardableResult
    func finishBackgroundActivity(
        sessionID: String,
        activityID: String,
        at now: Date
    ) -> Bool {
        recordBackgroundActivityFinishTombstone(
            sessionID: sessionID,
            activityID: activityID,
            at: now
        )
        let activity = sessionRegistry.sessionsByID[sessionID]?.backgroundActivitiesByID[activityID]
        var nextRegistry = sessionRegistry
        guard nextRegistry.finishBackgroundActivity(sessionID: sessionID, activityID: activityID, at: now) else {
            return false
        }
        ToasttyLog.debug(
            "Finished managed session background activity",
            category: .terminal,
            metadata: backgroundActivityMetadata(
                sessionID: sessionID,
                activityID: activityID,
                activity: activity,
                phase: .finish
            )
        )
        publish(nextRegistry, reason: "finish_background_activity", at: now)
        return true
    }

    @discardableResult
    func pruneStaleBackgroundActivities(at now: Date = Date()) -> Bool {
        var nextRegistry = sessionRegistry
        let didMutate = nextRegistry.pruneBackgroundActivities(at: now) { sessionID, activity in
            shouldPruneBackgroundActivity(sessionID: sessionID, activity, at: now)
        }
        guard didMutate else {
            updateBackgroundActivityReaperState()
            return false
        }

        for (sessionID, record) in sessionRegistry.sessionsByID {
            let nextActivities = nextRegistry.sessionsByID[sessionID]?.backgroundActivitiesByID ?? [:]
            for (activityID, activity) in record.backgroundActivitiesByID
                where nextActivities[activityID] == nil {
                ToasttyLog.info(
                    "Pruned stale managed session background activity",
                    category: .terminal,
                    metadata: backgroundActivityMetadata(
                        sessionID: sessionID,
                        activityID: activityID,
                        activity: activity,
                        phase: .finish
                    )
                )
            }
        }
        publish(nextRegistry, reason: "prune_background_activity", at: now)
        return true
    }

    func recordCodexRootTurnInput(
        sessionID: String,
        fingerprint: String?,
        threadID: String? = nil,
        turnID: String? = nil,
        approvalPolicy: String? = nil,
        approvalsReviewer: String? = nil,
        approvalPolicyField: CodexSessionLogContextField? = nil,
        approvalsReviewerField: CodexSessionLogContextField? = nil
    ) {
        guard let record = sessionRegistry.sessionsByID[sessionID],
              record.agent == .codex,
              record.usesSessionStatusNotifications else {
            return
        }

        let resolvedApprovalPolicyField = approvalPolicyField
            ?? approvalPolicy.map(CodexSessionLogContextField.string)
            ?? .unspecified
        let resolvedApprovalsReviewerField = approvalsReviewerField
            ?? approvalsReviewer.map(CodexSessionLogContextField.string)
            ?? .unspecified
        let reduction = reduceCodexRootTurnObservation(
            sessionID: sessionID,
            observation: .launchLogRootInput(
                fingerprint: fingerprint,
                threadID: threadID,
                turnID: turnID,
                context: CodexRootTurnApprovalContext(
                    approvalPolicy: resolvedApprovalPolicyField.rootTurnContextField,
                    approvalsReviewer: resolvedApprovalsReviewerField.rootTurnContextField
                )
            )
        )
        let state = codexLegacyPolicySnapshot(
            root: reduction.snapshot,
            sessionID: sessionID
        )

        ToasttyLog.debug(
            "Recorded Codex root turn input fingerprint",
            category: .terminal,
            metadata: codexNotifyMetadata(
                sessionID: sessionID,
                record: record,
                state: state,
                additional: [
                    "input_fingerprint": truncatedFingerprint(fingerprint),
                    "thread_id": threadID ?? "none",
                    "turn_id": turnID ?? "none",
                    "approval_policy": resolvedApprovalPolicyField.metadataValue,
                    "approvals_reviewer": resolvedApprovalsReviewerField.metadataValue,
                ]
            )
        )
        resolvePendingCodexHookApprovalIfPossible(
            sessionID: sessionID,
            record: record,
            state: state,
            reasonPrefix: "context_update"
        )
    }

    func recordCodexOverrideTurnContext(
        sessionID: String,
        approvalPolicy: CodexSessionLogContextField,
        approvalsReviewer: CodexSessionLogContextField
    ) {
        guard approvalPolicy.isSpecified || approvalsReviewer.isSpecified else {
            return
        }
        guard let record = sessionRegistry.sessionsByID[sessionID],
              record.agent == .codex,
              record.usesSessionStatusNotifications else {
            return
        }

        let reduction = reduceCodexRootTurnObservation(
            sessionID: sessionID,
            observation: .launchLogOverrideContext(
                CodexRootTurnApprovalContext(
                    approvalPolicy: approvalPolicy.rootTurnContextField,
                    approvalsReviewer: approvalsReviewer.rootTurnContextField
                )
            )
        )
        let state = codexLegacyPolicySnapshot(
            root: reduction.snapshot,
            sessionID: sessionID
        )

        ToasttyLog.debug(
            "Recorded Codex override turn context",
            category: .terminal,
            metadata: codexNotifyMetadata(
                sessionID: sessionID,
                record: record,
                state: state,
                additional: [
                    "approval_policy": approvalPolicy.metadataValue,
                    "approvals_reviewer": approvalsReviewer.metadataValue,
                ]
            )
        )
        resolvePendingCodexHookApprovalIfPossible(
            sessionID: sessionID,
            record: record,
            state: state,
            reasonPrefix: "context_update"
        )
    }

    func recordCodexCanonicalTurnContext(
        sessionID: String,
        turnID: String?,
        approvalPolicy: CodexSessionLogContextField,
        approvalsReviewer: CodexSessionLogContextField
    ) {
        guard let turnID = normalizedNonEmpty(turnID),
              approvalPolicy.isSpecified || approvalsReviewer.isSpecified else {
            return
        }
        guard let record = sessionRegistry.sessionsByID[sessionID],
              record.agent == .codex,
              record.usesSessionStatusNotifications else {
            return
        }

        let reduction = reduceCodexRootTurnObservation(
            sessionID: sessionID,
            observation: .canonicalTurnContext(
                turnID: turnID,
                context: CodexRootTurnApprovalContext(
                    approvalPolicy: approvalPolicy.rootTurnContextField,
                    approvalsReviewer: approvalsReviewer.rootTurnContextField
                )
            )
        )
        let state = codexLegacyPolicySnapshot(
            root: reduction.snapshot,
            sessionID: sessionID
        )

        ToasttyLog.debug(
            "Recorded canonical Codex turn approval context",
            category: .terminal,
            metadata: codexNotifyMetadata(
                sessionID: sessionID,
                record: record,
                state: state,
                additional: [
                    "turn_id": turnID,
                    "approval_policy": approvalPolicy.metadataValue,
                    "approvals_reviewer": approvalsReviewer.metadataValue,
                ]
            )
        )
        resolvePendingCodexHookApprovalIfPossible(
            sessionID: sessionID,
            record: record,
            state: state,
            reasonPrefix: "canonical_context_update"
        )
    }

    func recordCodexPendingTurnContext(
        sessionID: String,
        approvalPolicy: String?,
        approvalsReviewer: String?
    ) {
        recordCodexOverrideTurnContext(
            sessionID: sessionID,
            approvalPolicy: approvalPolicy.map(CodexSessionLogContextField.string) ?? .null,
            approvalsReviewer: approvalsReviewer.map(CodexSessionLogContextField.string) ?? .null
        )
    }

    @discardableResult
    func handleCodexNotifyCompletion(
        sessionID: String,
        completion: CodexNotifyCompletion,
        at now: Date
    ) -> Bool {
        guard takesStatusFromItsProcess(sessionID: sessionID) == false else { return false }
        guard let record = sessionRegistry.sessionsByID[sessionID] else {
            logCodexNotifyCompletionDecision(
                sessionID: sessionID,
                record: nil,
                state: .empty,
                completion: completion,
                decision: "accepted",
                reason: "missing_session_record"
            )
            updateStatus(
                sessionID: sessionID,
                status: SessionStatus(kind: .ready, summary: "Ready", detail: completion.detail),
                at: now
            )
            return true
        }
        guard record.agent == .codex else {
            logCodexNotifyCompletionDecision(
                sessionID: sessionID,
                record: record,
                state: .empty,
                completion: completion,
                decision: "accepted",
                reason: "non_codex_session"
            )
            updateStatus(
                sessionID: sessionID,
                status: SessionStatus(kind: .ready, summary: "Ready", detail: completion.detail),
                at: now
            )
            return true
        }
        guard record.usesSessionStatusNotifications else {
            logCodexNotifyCompletionDecision(
                sessionID: sessionID,
                record: record,
                state: .empty,
                completion: completion,
                decision: "accepted",
                reason: "status_notifications_disabled"
            )
            updateStatus(
                sessionID: sessionID,
                status: SessionStatus(kind: .ready, summary: "Ready", detail: completion.detail),
                at: now
            )
            return true
        }

        var state = codexLegacyPolicySnapshot(sessionID: sessionID)
        guard codexStatusTrackingSourceAllowsFallbackEvents(sessionID: sessionID) else {
            logCodexNotifyCompletionDecision(
                sessionID: sessionID,
                record: record,
                state: state,
                completion: completion,
                decision: "ignored",
                reason: "status_source_hooks"
            )
            return false
        }

        var acceptedReason = "unknown"
        if let threadID = completion.threadID {
            let reduction = reduceCodexRootTurnObservation(
                sessionID: sessionID,
                observation: .fallbackNotifyThreadCandidate(
                    threadID: threadID,
                    inputFingerprint: completion.lastInputMessageFingerprint
                )
            )
            state = codexLegacyPolicySnapshot(
                root: reduction.snapshot,
                sessionID: sessionID
            )
            switch reduction.qualification {
            case .proceed:
                if reduction.reason == .fallbackNotifyThreadLatched {
                    acceptedReason = "latched_root_thread_from_input_fingerprint"
                    ToasttyLog.debug(
                        "Latched Codex root notify thread",
                        category: .terminal,
                        metadata: codexNotifyMetadata(
                            sessionID: sessionID,
                            record: record,
                            state: state,
                            completion: completion
                        )
                    )
                } else {
                    acceptedReason = "thread_match"
                }

            case .rejectEvent:
                let reason = codexNotifyRejectionReason(reduction.reason)
                logCodexNotifyCompletionDecision(
                    sessionID: sessionID,
                    record: record,
                    state: state,
                    completion: completion,
                    decision: "ignored",
                    reason: reason
                )
                return false
            }
        } else {
            acceptedReason = "unthreaded_completion"
        }

        logCodexNotifyCompletionDecision(
            sessionID: sessionID,
            record: record,
            state: state,
            completion: completion,
            decision: "accepted",
            reason: acceptedReason
        )
        updateStatus(
            sessionID: sessionID,
            status: SessionStatus(kind: .ready, summary: "Ready", detail: completion.detail),
            at: now
        )
        return true
    }

    @discardableResult
    func handleCodexSessionLogCompletion(
        sessionID: String,
        detail: String,
        threadID: String?,
        turnID: String?,
        turnError: String? = nil,
        at now: Date
    ) -> Bool {
        guard let record = sessionRegistry.sessionsByID[sessionID],
              record.agent == .codex,
              record.usesSessionStatusNotifications else {
            logCodexSessionLogCompletionDecision(
                sessionID: sessionID,
                record: sessionRegistry.sessionsByID[sessionID],
                state: codexLegacyPolicySnapshot(sessionID: sessionID),
                threadID: threadID,
                turnID: turnID,
                decision: "ignored",
                reason: "session_not_tracking_codex_status"
            )
            return false
        }

        let state = codexLegacyPolicySnapshot(sessionID: sessionID)
        guard codexStatusTrackingSourceAllowsFallbackEvents(sessionID: sessionID) else {
            logCodexSessionLogCompletionDecision(
                sessionID: sessionID,
                record: record,
                state: state,
                threadID: threadID,
                turnID: turnID,
                decision: "ignored",
                reason: "status_source_hooks"
            )
            return false
        }

        let acceptedReason: String
        if let turnID {
            guard let rootTurnID = state.rootTurnID else {
                logCodexSessionLogCompletionDecision(
                    sessionID: sessionID,
                    record: record,
                    state: state,
                    threadID: threadID,
                    turnID: turnID,
                    decision: "ignored",
                    reason: "missing_root_turn"
                )
                return false
            }
            guard turnID == rootTurnID else {
                logCodexSessionLogCompletionDecision(
                    sessionID: sessionID,
                    record: record,
                    state: state,
                    threadID: threadID,
                    turnID: turnID,
                    decision: "ignored",
                    reason: "turn_mismatch"
                )
                return false
            }
        }

        if let threadID {
            if let rootThreadID = state.rootThreadID {
                guard threadID == rootThreadID else {
                    logCodexSessionLogCompletionDecision(
                        sessionID: sessionID,
                        record: record,
                        state: state,
                        threadID: threadID,
                        turnID: turnID,
                        decision: "ignored",
                        reason: "thread_mismatch"
                    )
                    return false
                }
                acceptedReason = "thread_match"
            } else if let turnID,
                      let rootTurnID = state.rootTurnID,
                      turnID == rootTurnID {
                acceptedReason = "turn_match_without_root_thread"
            } else {
                logCodexSessionLogCompletionDecision(
                    sessionID: sessionID,
                    record: record,
                    state: state,
                    threadID: threadID,
                    turnID: turnID,
                    decision: "ignored",
                    reason: "missing_root_thread"
                )
                return false
            }
        } else if let turnID,
                  let rootTurnID = state.rootTurnID {
            guard turnID == rootTurnID else {
                logCodexSessionLogCompletionDecision(
                    sessionID: sessionID,
                    record: record,
                    state: state,
                    threadID: threadID,
                    turnID: turnID,
                    decision: "ignored",
                    reason: "turn_mismatch"
                )
                return false
            }
            acceptedReason = "turn_match"
        } else {
            acceptedReason = "unidentified_legacy_completion"
        }

        logCodexSessionLogCompletionDecision(
            sessionID: sessionID,
            record: record,
            state: state,
            threadID: threadID,
            turnID: turnID,
            decision: "accepted",
            reason: acceptedReason
        )
        if let turnError {
            // Keep an error the visible-text parser already reported for this turn.
            if record.status?.kind != .error {
                updateStatus(
                    sessionID: sessionID,
                    status: SessionStatus(kind: .error, summary: "Error", detail: turnError),
                    at: now
                )
            }
            return true
        }
        updateStatus(
            sessionID: sessionID,
            status: SessionStatus(kind: .ready, summary: "Ready", detail: detail),
            at: now
        )
        return true
    }

    /// Without hooks, `notify` reports a finished turn, but a Codex session
    /// resumed after a relaunch may never run it, which left the session
    /// working forever. The rollout's `task_complete` backs it up. It applies
    /// only to the rollout's newest turn, only while the session is still in
    /// a turn, and only when it was written after that turn started here: a
    /// new watcher reads the rollout from its start, so older completions are
    /// replayed while a newer turn may already be working.
    /// Toastty sees a turn start a little after Codex writes it, so a short
    /// turn can finish just before `turnStartedAt`.
    static let codexRolloutCompletionClockTolerance: TimeInterval = 2

    @discardableResult
    func handleCodexRolloutTurnCompletion(
        sessionID: String,
        turnID: String?,
        latestRolloutTurnID: String?,
        completedAt: Date?,
        detail: String,
        turnError: String?,
        at now: Date
    ) -> Bool {
        guard takesStatusFromItsProcess(sessionID: sessionID) == false else { return false }
        let ignoredReason: String?
        let record = sessionRegistry.activeSession(sessionID: sessionID)
        let usesSessionLogFallback: Bool
        if case .sessionLogFallback? = codexStatusTrackingSourceBySessionID[sessionID] {
            usesSessionLogFallback = true
        } else {
            usesSessionLogFallback = false
        }
        if record?.agent != .codex || record?.usesSessionStatusNotifications != true {
            ignoredReason = "session_not_tracking_codex_status"
        } else if usesSessionLogFallback == false {
            ignoredReason = "status_source_not_session_log_fallback"
        } else if turnID == nil || turnID != latestRolloutTurnID {
            ignoredReason = "not_latest_rollout_turn"
        } else if record?.status?.kind != .working, record?.status?.kind != .needsApproval {
            ignoredReason = "not_in_turn"
        } else if let turnStartedAt = record?.turnStartedAt,
                  let completedAt,
                  completedAt >= turnStartedAt.addingTimeInterval(-Self.codexRolloutCompletionClockTolerance) {
            ignoredReason = nil
        } else {
            ignoredReason = "completed_before_turn_started"
        }
        let metadata = [
            "session_id": sessionID,
            "turn_id": turnID ?? "none",
            "latest_rollout_turn_id": latestRolloutTurnID ?? "none",
            "decision": ignoredReason == nil ? "accepted" : "ignored",
            "reason": ignoredReason ?? "latest_rollout_turn",
        ]
        guard ignoredReason == nil else {
            ToasttyLog.debug("Codex rollout turn completion decision", category: .terminal, metadata: metadata)
            return false
        }
        ToasttyLog.info("Codex rollout turn completion decision", category: .terminal, metadata: metadata)
        let status = turnError.map { SessionStatus(kind: .error, summary: "Error", detail: $0) }
            ?? SessionStatus(kind: .ready, summary: "Ready", detail: detail)
        updateStatus(sessionID: sessionID, status: status, at: now)
        return true
    }

    /// Codex records cancellation in the rollout. Only the active root turn
    /// can end hook-tracked work, since a watcher can replay an older turn.
    @discardableResult
    func handleCodexRolloutTurnAbort(
        sessionID: String,
        turnID: String?,
        at now: Date
    ) -> Bool {
        guard takesStatusFromItsProcess(sessionID: sessionID) == false,
              codexStatusTrackingSourceBySessionID[sessionID] == .hooks,
              let record = sessionRegistry.activeSession(sessionID: sessionID),
              record.agent == .codex,
              record.usesSessionStatusNotifications,
              record.status?.kind == .working || record.status?.kind == .needsApproval,
              let turnID,
              turnID == codexLegacyPolicySnapshot(sessionID: sessionID).rootTurnID else {
            return false
        }

        endInitialPromptTurnWait(sessionID: sessionID)
        removePendingCodexHookApproval(sessionID: sessionID)
        updateStatus(sessionID: sessionID, status: Self.interruptedIdleStatus, at: now)
        return true
    }

    /// Codex fires neither `Stop` nor `notify` when a turn fails, for example
    /// when the model request is rejected, so a hook-tracked session would stay
    /// working. The rollout's `task_complete` records the error instead. It
    /// applies only while its turn is still the root turn, so a failure replayed
    /// from an older turn or a previous launch cannot override newer state.
    @discardableResult
    func handleCodexRolloutTurnFailure(
        sessionID: String,
        turnID: String?,
        detail: String,
        at now: Date
    ) -> Bool {
        guard takesStatusFromItsProcess(sessionID: sessionID) == false else { return false }
        let ignoredReason: String?
        let record = sessionRegistry.activeSession(sessionID: sessionID)
        let rootTurnID = codexLegacyPolicySnapshot(sessionID: sessionID).rootTurnID
        if record?.agent != .codex || record?.usesSessionStatusNotifications != true {
            ignoredReason = "session_not_tracking_codex_status"
        } else if codexStatusTrackingSourceBySessionID[sessionID] != .hooks {
            // The fallback session log reports its own completions, failures included.
            ignoredReason = "status_source_not_hooks"
        } else if turnID == nil || turnID != rootTurnID {
            ignoredReason = "turn_mismatch"
        } else if record?.status?.kind == .error {
            // The visible-text parser may already show the same failure with
            // its full banner; replacing it would flip the detail back and forth.
            ignoredReason = "already_error"
        } else {
            ignoredReason = nil
        }
        let metadata = [
            "session_id": sessionID,
            "turn_id": turnID ?? "none",
            "root_turn_id": rootTurnID ?? "none",
            "decision": ignoredReason == nil ? "accepted" : "ignored",
            "reason": ignoredReason ?? "turn_match",
        ]
        guard ignoredReason == nil else {
            ToasttyLog.debug("Codex rollout turn failure decision", category: .terminal, metadata: metadata)
            return false
        }
        ToasttyLog.info("Codex rollout turn failure decision", category: .terminal, metadata: metadata)
        updateStatus(
            sessionID: sessionID,
            status: SessionStatus(kind: .error, summary: "Error", detail: detail),
            at: now
        )
        return true
    }

    @discardableResult
    func handleCodexSessionLogApproval(
        sessionID: String,
        detail: String,
        threadID: String?,
        turnID: String?,
        callID: String?,
        approvalID: String?,
        at now: Date
    ) -> Bool {
        guard let record = sessionRegistry.sessionsByID[sessionID],
              record.agent == .codex,
              record.usesSessionStatusNotifications else {
            logCodexSessionLogApprovalDecision(
                sessionID: sessionID,
                record: sessionRegistry.sessionsByID[sessionID],
                state: codexLegacyPolicySnapshot(sessionID: sessionID),
                threadID: threadID,
                turnID: turnID,
                callID: callID,
                approvalID: approvalID,
                decision: "ignored",
                reason: "session_not_tracking_codex_status"
            )
            return false
        }

        var state = codexLegacyPolicySnapshot(sessionID: sessionID)
        let status = SessionStatus(kind: .needsApproval, summary: "Needs approval", detail: detail)
        let event = CodexHookEvent(
            hookEventName: "PermissionRequest",
            callID: callID,
            approvalID: approvalID,
            threadID: threadID ?? state.rootThreadID,
            turnID: turnID ?? state.rootTurnID,
            promptFingerprint: nil,
            status: status,
            nativeSessionID: threadID ?? state.rootThreadID,
            sessionFilePath: nil,
            cwd: nil
        )
        let reduction = reduceCodexApproval(
            sessionID: sessionID,
            request: CodexApprovalRequest(
                source: .sessionLog,
                threadID: event.threadID,
                turnID: event.turnID,
                turnProvenance: turnID == nil ? .rootFallback : .sourceObserved
            ),
            root: state.root
        )
        state = codexLegacyPolicySnapshot(root: state.root, sessionID: sessionID)

        switch reduction.decision {
        case .accept(let reason):
            logCodexSessionLogApprovalDecision(
                sessionID: sessionID,
                record: record,
                state: state,
                threadID: threadID,
                turnID: turnID,
                callID: callID,
                approvalID: approvalID,
                decision: "accepted",
                reason: codexApprovalReason(reason, source: .sessionLog)
            )
            updateStatus(sessionID: sessionID, status: status, at: now)
            return true

        case .suppress(let reason):
            logCodexSessionLogApprovalDecision(
                sessionID: sessionID,
                record: record,
                state: state,
                threadID: threadID,
                turnID: turnID,
                callID: callID,
                approvalID: approvalID,
                decision: "suppressed",
                reason: codexApprovalReason(reason, source: .sessionLog)
            )
            return false

        case .ignore(let reason), .deferForContext(let reason):
            logCodexSessionLogApprovalDecision(
                sessionID: sessionID,
                record: record,
                state: state,
                threadID: threadID,
                turnID: turnID,
                callID: callID,
                approvalID: approvalID,
                decision: "ignored",
                reason: codexApprovalReason(reason, source: .sessionLog)
            )
            return false
        }
    }

    /// Records the durable root Codex thread named by a qualified SessionStart
    /// without treating the hook as authoritative for status or approvals.
    @discardableResult
    func observeCodexRootSessionIdentity(
        sessionID: String,
        threadID: String,
        isClear: Bool
    ) -> Bool {
        guard let record = sessionRegistry.activeSession(sessionID: sessionID),
              record.agent == .codex,
              record.usesSessionStatusNotifications else {
            return false
        }

        let previousThreadID = codexLegacyPolicySnapshot(sessionID: sessionID).rootThreadID
        let reduction = reduceCodexRootTurnObservation(
            sessionID: sessionID,
            observation: .hookSessionIdentity(
                threadID: threadID,
                isClear: isClear
            )
        )
        guard reduction.qualification == .proceed else {
            ToasttyLog.debug(
                "Ignored Codex root session identity observation",
                category: .terminal,
                metadata: [
                    "session_id": sessionID,
                    "panel_id": record.panelID.uuidString,
                    "native_session_id": threadID,
                    "reason": codexHookRejectionReason(reduction.reason),
                ]
            )
            return false
        }

        if previousThreadID != reduction.snapshot.rootThreadID {
            ToasttyLog.debug(
                "Observed Codex root session identity",
                category: .terminal,
                metadata: [
                    "session_id": sessionID,
                    "panel_id": record.panelID.uuidString,
                    "native_session_id": threadID,
                    "source": isClear ? "clear" : "session_start",
                ]
            )
        }
        return true
    }

    @discardableResult
    func handleCodexHookEvent(
        sessionID: String,
        event: CodexHookEvent,
        at now: Date
    ) -> Bool {
        guard let record = sessionRegistry.sessionsByID[sessionID] else {
            logIgnoredCodexHookCompletionIfNeeded(
                sessionID: sessionID,
                record: nil,
                state: .empty,
                event: event,
                reason: "missing_session_record"
            )
            return false
        }
        guard record.agent == .codex else {
            logIgnoredCodexHookCompletionIfNeeded(
                sessionID: sessionID,
                record: record,
                state: .empty,
                event: event,
                reason: "non_codex_session"
            )
            return false
        }
        guard record.usesSessionStatusNotifications else {
            logIgnoredCodexHookCompletionIfNeeded(
                sessionID: sessionID,
                record: record,
                state: .empty,
                event: event,
                reason: "status_notifications_disabled"
            )
            return false
        }

        let previousState = codexLegacyPolicySnapshot(sessionID: sessionID)
        let reduction = reduceCodexRootTurnObservation(
            sessionID: sessionID,
            observation: .hook(
                kind: codexRootTurnHookKind(event),
                threadID: event.threadID,
                turnID: event.turnID,
                promptFingerprint: event.promptFingerprint
            )
        )
        var state = codexLegacyPolicySnapshot(
            root: reduction.snapshot,
            sessionID: sessionID
        )
        var stateChanged = previousState != state

        guard reduction.qualification == .proceed else {
            logCodexHookEventDecision(
                sessionID: sessionID,
                record: record,
                state: state,
                event: event,
                decision: "ignored",
                reason: codexHookRejectionReason(reduction.reason)
            )
            return false
        }

        if previousState.rootThreadID == nil,
           state.rootThreadID != nil,
           event.canLatchRootHookThread {
            ToasttyLog.debug(
                "Latched Codex root hook thread",
                category: .terminal,
                metadata: codexHookMetadata(
                    sessionID: sessionID,
                    record: record,
                    state: state,
                    event: event
                )
            )
        } else if event.isClearSessionStart,
                  previousState.rootThreadID != state.rootThreadID,
                  previousState.rootThreadID != nil {
            ToasttyLog.debug(
                "Reset Codex root hook thread after clear",
                category: .terminal,
                metadata: codexHookMetadata(
                    sessionID: sessionID,
                    record: record,
                    state: state,
                    event: event
                )
            )
        }

        if let spawnMetadata = event.spawnMetadata,
           let spawnObservation = codexSubagentHookSpawnObservation(spawnMetadata) {
            stateChanged = reduceCodexSubagentObservation(
                sessionID: sessionID,
                observation: spawnObservation,
                at: now
            ) || stateChanged
        }

        if event.isSubagentStart,
           let rawSubagentID = event.subagentID,
           let subagentID = ProviderAgentID(rawSubagentID) {
            let didMutate = reduceCodexSubagentObservation(
                sessionID: sessionID,
                observation: .hookStart(
                    agentID: subagentID,
                    subagentType: event.meaningfulSubagentType
                ),
                at: now
            )
            return stateChanged || didMutate
        }

        if event.isSubagentStop,
           let rawSubagentID = event.subagentID,
           let subagentID = ProviderAgentID(rawSubagentID) {
            let didMutate = reduceCodexSubagentObservation(
                sessionID: sessionID,
                observation: .hookFinish(agentID: subagentID),
                at: now
            )
            return stateChanged || didMutate
        }

        guard let status = event.status else {
            return stateChanged
        }
        // A direct session's process reports its turns and its requests.
        // The hooks of that process go on to say which thread is the root
        // and which subagents run.
        guard takesStatusFromItsProcess(sessionID: sessionID) == false else {
            return stateChanged
        }

        if event.isPermissionRequest,
           status.kind == .needsApproval {
            let approvalReduction = reduceCodexApproval(
                sessionID: sessionID,
                request: codexHookApprovalRequest(event),
                root: state.root
            )
            state = codexLegacyPolicySnapshot(root: state.root, sessionID: sessionID)
            switch approvalReduction.decision {
            case .suppress(let reason):
                removePendingCodexHookApproval(sessionID: sessionID)
                logCodexHookEventDecision(
                    sessionID: sessionID,
                    record: record,
                    state: state,
                    event: event,
                    decision: "suppressed",
                    reason: codexApprovalReason(reason, source: .hook)
                )
                return stateChanged

            case .deferForContext(let reason):
                deferCodexHookApproval(
                    sessionID: sessionID,
                    record: record,
                    state: state,
                    event: event,
                    reason: codexApprovalReason(reason, source: .hook)
                )
                return stateChanged

            case .ignore(let reason):
                removePendingCodexHookApproval(sessionID: sessionID)
                logCodexHookEventDecision(
                    sessionID: sessionID,
                    record: record,
                    state: state,
                    event: event,
                    decision: "ignored",
                    reason: codexApprovalReason(reason, source: .hook)
                )
                return stateChanged

            case .accept(let reason):
                removePendingCodexHookApproval(sessionID: sessionID)
                logCodexHookEventDecision(
                    sessionID: sessionID,
                    record: record,
                    state: state,
                    event: event,
                    decision: "accepted",
                    reason: codexApprovalReason(reason, source: .hook)
                )
            }
        } else if status.kind != .needsApproval {
            removePendingCodexHookApprovalIfSuperseded(
                sessionID: sessionID,
                record: record,
                state: state,
                event: event,
                status: status
            )
        }

        if event.isStop {
            logCodexHookEventDecision(
                sessionID: sessionID,
                record: record,
                state: state,
                event: event,
                decision: "accepted",
                reason: codexHookCompletionAcceptedReason(
                    event: event,
                    state: state
                )
            )
        }

        if event.isRootProgressWorking,
           status.kind == .working {
            guard record.isActive else {
                return stateChanged
            }
            if codexSessionUsesFixedStatusAuthority(sessionID: sessionID) {
                let didProject = applyCodexRootProgressObservation(
                    sessionID: sessionID,
                    observation: .hookWorking(summary: status.summary, detail: status.detail),
                    codexHookEvent: event,
                    at: now
                )
                return stateChanged || didProject
            }
        }

        updateStatus(
            sessionID: sessionID,
            status: status,
            origin: .provider,
            isUIOnlyReadyCollapse: false,
            statusUpdateSource: "hook",
            codexHookEvent: event,
            at: now
        )
        return true
    }

    @discardableResult
    func handleClaudeSubagentEvent(
        sessionID: String,
        event: ClaudeSubagentEvent,
        at now: Date
    ) -> Bool {
        guard let record = sessionRegistry.activeSession(sessionID: sessionID),
              record.agent == .claude else {
            return false
        }
        discardSupersededClaudeTeammateApprovals(sessionID: sessionID)

        switch event.phase {
        case .spawned:
            let previousTemplate = claudeTeammateTemplatesBySessionID[sessionID]?[event.agentID]
            let previousActivity = previousTemplate ?? record.backgroundActivitiesByID[event.agentID]
            let executionProfile = SessionAgentExecutionProfile(
                modelIdentifier: event.executionProfile?.modelIdentifier ?? previousActivity?.executionProfile?.modelIdentifier,
                reasoningEffort: event.executionProfile?.reasoningEffort ?? previousActivity?.executionProfile?.reasoningEffort
            )
            let template = SessionBackgroundActivity(
                id: event.agentID,
                kind: .subagent,
                displayName: event.displayName ?? previousActivity?.displayName,
                command: event.command ?? previousActivity?.command,
                executionProfile: executionProfile,
                preserveWhenUnlisted: true,
                startedAt: now,
                lastUpdatedAt: now
            )
            claudeTeammateTemplatesBySessionID[sessionID, default: [:]][event.agentID] = template
            // Keep the template even when an earlier idle event tombstoned the
            // row. Only a later authoritative start can reopen that teammate.
            let didUpdate = updateBackgroundActivity(sessionID: sessionID, activity: template, at: now)
            return didUpdate || previousTemplate != template

        case .started:
            guard var activity = claudeTeammateTemplatesBySessionID[sessionID]?[event.agentID] else {
                return false
            }
            activity.startedAt = now
            activity.lastUpdatedAt = now
            return reopenBackgroundActivity(sessionID: sessionID, activity: activity, at: now)

        case .finished:
            let didFinish = finishBackgroundActivity(sessionID: sessionID, activityID: event.agentID, at: now)
            let didResolveApproval = resolveClaudeTeammateApproval(sessionID: sessionID, event: event, at: now)
            return didFinish || didResolveApproval

        case .toolUse, .toolCompleted:
            guard claudeTeammateTemplatesBySessionID[sessionID]?[event.agentID] != nil else {
                guard event.phase == .toolUse else { return false }
                // A tool call from an agent that Toastty does not track counts
                // as work only inside the main agent's turn. Claude Code's side
                // queries, such as the away summary (recap) and prompt
                // suggestions, run tools under a new agent ID outside any turn,
                // and no later hook ends them. Marking the session Working for
                // one of them would leave it busy while the agent sits at its
                // prompt. A tracked background sub-agent keeps its behavior.
                guard record.turnStartedAt != nil
                    || record.backgroundActivitiesByID[event.agentID] != nil else {
                    return false
                }
                claudeTeammateApprovalsBySessionID.removeValue(forKey: sessionID)
                updateStatus(
                    sessionID: sessionID,
                    status: SessionStatus(kind: .working, summary: "Working", detail: event.detail),
                    at: now
                )
                return true
            }
            let didResolveApproval = resolveClaudeTeammateApproval(sessionID: sessionID, event: event, at: now)
            guard var activity = sessionRegistry.sessionsByID[sessionID]?.backgroundActivitiesByID[event.agentID] else {
                return didResolveApproval
            }
            activity.lastUpdatedAt = now
            let didUpdate = updateBackgroundActivity(sessionID: sessionID, activity: activity, at: now)
            return didUpdate || didResolveApproval

        case .permission:
            let status = SessionStatus(kind: .needsApproval, summary: event.summary ?? "Needs approval", detail: event.detail)
            guard claudeTeammateTemplatesBySessionID[sessionID]?[event.agentID] != nil else {
                claudeTeammateApprovalsBySessionID.removeValue(forKey: sessionID)
                updateStatus(sessionID: sessionID, status: status, at: now)
                return true
            }
            var key = ClaudeTeammateApprovalKey(agentID: event.agentID, toolUseID: event.toolUseID)
            var approvals = claudeTeammateApprovalsBySessionID[sessionID] ?? ClaudeTeammateApprovalState(
                priorStatus: record.status,
                pendingByKey: [:],
                lastWrittenKey: key,
                lastWrittenStatus: status,
                lastWrittenAt: now
            )
            if event.toolUseID == nil {
                // Permission notifications can repeat a request without its
                // tool ID. Update that teammate's displayed or latest request
                // rather than adding an unresolvable extra approval.
                if approvals.lastWrittenKey.agentID == event.agentID,
                   approvals.pendingByKey[approvals.lastWrittenKey] != nil {
                    key = approvals.lastWrittenKey
                } else if let latest = approvals.pendingByKey
                    .filter({ $0.key.agentID == event.agentID })
                    .max(by: { $0.value.requestedAt < $1.value.requestedAt }) {
                    key = latest.key
                }
            }
            approvals.pendingByKey[key] = ClaudeTeammateApproval(
                status: status,
                requestedAt: approvals.pendingByKey[key]?.requestedAt ?? now
            )
            updateClaudeTeammateApprovalStatus(sessionID: sessionID, status: status, at: now)
            approvals.lastWrittenKey = key
            approvals.lastWrittenStatus = sessionRegistry.sessionsByID[sessionID]?.status ?? status
            approvals.lastWrittenAt = sessionRegistry.sessionsByID[sessionID]?.statusUpdatedAt ?? now
            claudeTeammateApprovalsBySessionID[sessionID] = approvals
            return true
        }
    }

    private func discardSupersededClaudeTeammateApprovals(sessionID: String) {
        guard let approvals = claudeTeammateApprovalsBySessionID[sessionID],
              let record = sessionRegistry.sessionsByID[sessionID] else { return }
        if record.status != approvals.lastWrittenStatus || record.statusUpdatedAt != approvals.lastWrittenAt {
            claudeTeammateApprovalsBySessionID.removeValue(forKey: sessionID)
        }
    }

    private func updateClaudeTeammateApprovalStatus(sessionID: String, status: SessionStatus, at now: Date) {
        updateStatus(
            sessionID: sessionID,
            status: status,
            origin: .provider,
            isUIOnlyReadyCollapse: false,
            statusUpdateSource: "claude_teammate",
            codexHookEvent: nil,
            at: now
        )
    }

    private func resolveClaudeTeammateApproval(sessionID: String, event: ClaudeSubagentEvent, at now: Date) -> Bool {
        discardSupersededClaudeTeammateApprovals(sessionID: sessionID)
        guard var approvals = claudeTeammateApprovalsBySessionID[sessionID] else {
            return false
        }
        let resolvedKeys = approvals.pendingByKey.keys.filter { key in
            key.agentID == event.agentID && (
                event.phase == .finished || key.toolUseID == nil || key.toolUseID == event.toolUseID
            )
        }
        guard resolvedKeys.isEmpty == false else { return false }
        for key in resolvedKeys {
            approvals.pendingByKey.removeValue(forKey: key)
        }
        let latestRemainingKey = approvals.pendingByKey.max { lhs, rhs in
            if lhs.value.requestedAt != rhs.value.requestedAt {
                return lhs.value.requestedAt < rhs.value.requestedAt
            }
            if lhs.key.agentID != rhs.key.agentID {
                return lhs.key.agentID < rhs.key.agentID
            }
            return (lhs.key.toolUseID ?? "") < (rhs.key.toolUseID ?? "")
        }?.key
        let remainingKey = approvals.pendingByKey[approvals.lastWrittenKey] != nil
            ? approvals.lastWrittenKey : latestRemainingKey
        guard let remainingKey, let remainingApproval = approvals.pendingByKey[remainingKey] else {
            claudeTeammateApprovalsBySessionID.removeValue(forKey: sessionID)
            updateClaudeTeammateApprovalStatus(
                sessionID: sessionID,
                status: approvals.priorStatus ?? SessionStatus(kind: .ready, summary: "Ready"),
                at: now
            )
            return true
        }
        updateClaudeTeammateApprovalStatus(sessionID: sessionID, status: remainingApproval.status, at: now)
        approvals.lastWrittenKey = remainingKey
        approvals.lastWrittenStatus = sessionRegistry.sessionsByID[sessionID]?.status ?? remainingApproval.status
        approvals.lastWrittenAt = sessionRegistry.sessionsByID[sessionID]?.statusUpdatedAt ?? now
        claudeTeammateApprovalsBySessionID[sessionID] = approvals
        return true
    }

    func trackAntigravityLaunch(sessionID: String, expectedConversationID: String?, hookWorkspaceDirectory: URL) {
        antigravityTaskStatesBySessionID[sessionID] = AntigravityTaskState(
            expectedConversationID: expectedConversationID, hookWorkspaceDirectory: hookWorkspaceDirectory
        )
    }

    func handleAntigravityTaskEvent(sessionID: String, event: AntigravityTaskEvent, at now: Date) -> Bool {
        guard let session = sessionRegistry.activeSession(sessionID: sessionID), session.agent == .antigravity,
              let cwd = ManagedAgentExecutableResolver.canonicalPath(for: session.cwd),
              let eventCWD = ManagedAgentExecutableResolver.canonicalPath(for: event.cwd),
              var state = antigravityTaskStatesBySessionID[sessionID] else { return false }
        // agy reports the added workspace directory when its plugin runs a
        // hook. The title command still reports the terminal's directory.
        guard eventCWD == cwd || (event.kind.isLifecycleHook && eventCWD == state.hookWorkspacePath),
              let update = state.apply(event) else { return false }
        antigravityTaskStatesBySessionID[sessionID] = state
        if let status = update.status {
            updateStatus(sessionID: sessionID, status: status, at: now)
        }
        return true
    }

    @discardableResult
    func handleGrokHookEvent(sessionID: String, event: GrokHookEvent, at now: Date) -> GrokHookState.Update? {
        guard sessionRegistry.activeSession(sessionID: sessionID)?.agent == .grok else { return nil }
        var state = grokHookStatesBySessionID[sessionID] ?? GrokHookState()
        let previousNativeSessionID = state.nativeSessionID
        guard let update = state.apply(event) else { return nil }
        grokHookStatesBySessionID[sessionID] = state
        // Grok has no Remote Access transcript binding. Use only the root
        // identity and path accepted by its hook state for the title reader.
        let previousSource = grokSessionNameSourceBySessionID[sessionID]
        let source: ProviderSessionNameSource? = state.nativeSessionID.flatMap { nativeSessionID in
            if let path = event.sessionFilePath,
               let source = ProviderSessionNameReader.source(
                    agent: .grok, nativeSessionID: nativeSessionID, sessionFilePath: path
               ) {
                return source
            }
            return previousNativeSessionID == nativeSessionID ? previousSource : nil
        }
        if previousSource != source || previousNativeSessionID != state.nativeSessionID {
            cancelProviderSessionNameRefresh(sessionID: sessionID)
            cancelProviderSessionNamePolling(sessionID: sessionID)
            providerSessionNamePolledSourceBySessionID.removeValue(forKey: sessionID)
            grokSessionNameSourceBySessionID[sessionID] = source
            if state.nativeSessionID != nil, previousNativeSessionID != state.nativeSessionID {
                clearProviderSessionName(sessionID: sessionID)
            }
        }
        if let status = update.status {
            updateStatus(sessionID: sessionID, status: status, at: now)
        }
        if previousSource != source {
            refreshProviderSessionNameIfNeeded(sessionID: sessionID)
        }
        return update
    }

    /// Reconciles Cursor's process-global hook stream with one managed root
    /// session. Cursor invokes each hook in a fresh process, and nested Cursor
    /// launches inherit the parent's Toastty environment, so session and panel
    /// IDs alone are not enough to prove that a terminal status belongs to the
    /// root turn.
    @discardableResult
    func handleCursorHookEvent(
        sessionID: String,
        event: CursorHookEvent,
        at now: Date
    ) -> Bool {
        guard let record = sessionRegistry.activeSession(sessionID: sessionID),
              record.agent == .cursor else {
            return false
        }

        let conversationID = normalizedNonEmpty(event.conversationID)
        let generationID = normalizedNonEmpty(event.generationID)

        switch event.hookEventName {
        case "sessionStart":
            guard let conversationID,
                  let status = event.status,
                  status.kind == .idle else {
                return false
            }
            if cursorHookCorrelationBySessionID[sessionID] != nil {
                // A later nested Cursor process must not replace the root
                // conversation claimed by this managed session.
                return false
            }
            // Keep desktop status independent of whether this panel can own
            // the remote conversation. Two panels cannot both own its input.
            let canBindRemoteConversation = !nativeBindingConfirmationBySessionID.values.contains(where: {
                $0.managedSessionID != sessionID && $0.agent == .cursor
                    && $0.nativeSessionID == conversationID
            }) && confirmNativeSessionBinding(
                managedSessionID: sessionID,
                panelID: record.panelID,
                agent: .cursor,
                nativeSessionID: conversationID,
                sessionFilePath: "",
                at: now
            ) && resetProviderConversationFeed(
                managedSessionID: sessionID,
                provider: .cursor,
                nativeSessionID: conversationID,
                snapshotID: UUID().uuidString,
                at: now
            )
            if !canBindRemoteConversation {
                nativeBindingConfirmationBySessionID.removeValue(forKey: sessionID)
                providerConversationFeedsBySessionID.removeValue(forKey: sessionID)
                providerConversationRevision &+= 1
            }
            cursorHookCorrelationBySessionID[sessionID] = CursorHookCorrelationState(
                conversationID: conversationID,
                generationID: nil,
                cloudHandoff: false
            )
            // A later root conversation under the same managed session follows
            // a `sessionEnd`, so any name already shown belongs to the previous
            // chat. A resumed chat already has its title, so read it now.
            cancelProviderSessionNameRefresh(sessionID: sessionID)
            clearProviderSessionName(sessionID: sessionID)
            refreshProviderSessionNameIfNeeded(sessionID: sessionID)
            if let pendingPrompt = pendingCursorPromptBySessionID.removeValue(forKey: sessionID),
               normalizedNonEmpty(pendingPrompt.conversationID) == conversationID {
                // Interactive Cursor can submit its initial prompt before
                // sessionStart. Confirm the root before applying that turn,
                // without publishing an idle status between the two events.
                return handleCursorHookEvent(sessionID: sessionID, event: pendingPrompt, at: now)
            }
            updateStatus(sessionID: sessionID, status: status, at: now)
            return true

        case "beforeSubmitPrompt":
            guard let conversationID,
                  let generationID else {
                return false
            }
            guard var correlation = cursorHookCorrelationBySessionID[sessionID] else {
                // Keep only the latest candidate; it cannot claim root identity
                // or change visible status until sessionStart confirms it.
                pendingCursorPromptBySessionID[sessionID] = event
                return true
            }
            guard correlation.conversationID == conversationID,
                  !correlation.observedGenerationIDs.contains(generationID) else {
                return false
            }
            if correlation.observedGenerationIDs.count < Self.maximumProviderConversationObservationCount {
                correlation.observedGenerationIDs.insert(generationID)
            } else {
                // Keep desktop status working after the bounded replay guard
                // fills, but retire remote authority until the next root chat.
                nativeBindingConfirmationBySessionID.removeValue(forKey: sessionID)
            }
            correlation.generationID = generationID
            correlation.cloudHandoff = event.cloudHandoff
            cursorHookCorrelationBySessionID[sessionID] = correlation
            if let text = event.text, !text.isEmpty {
                publishCursorObservation(
                    sessionID: sessionID, generationID: generationID, key: "prompt",
                    payload: .transcript(.userMessage(ConversationUserMessagePayload(text: text))),
                    at: now
                )
            }
            if let model = event.modelIdentifier {
                publishCursorObservation(
                    sessionID: sessionID, generationID: generationID, key: "model",
                    payload: .executionProfileReported(RemoteSessionExecutionProfile(modelIdentifier: model)),
                    at: now, mayAuthorizeCurrentRuntime: false
                )
            }
            publishCursorObservation(
                sessionID: sessionID, generationID: generationID, key: "started",
                payload: .turnStarted(turnID: generationID), at: now
            )
            let reportedStatus = event.status?.kind == .working ? event.status : nil
            updateStatus(
                sessionID: sessionID,
                status: SessionStatus(
                    kind: .working,
                    summary: reportedStatus?.summary ?? "Working",
                    detail: reportedStatus?.detail
                        ?? (event.cloudHandoff
                            ? "Handing off to Cursor Cloud"
                            : "Responding to your prompt")
                ),
                at: now
            )
            return true

        case "afterAgentResponse":
            guard let conversationID, let generationID,
                  let correlation = cursorHookCorrelationBySessionID[sessionID],
                  correlation.conversationID == conversationID,
                  correlation.observedGenerationIDs.contains(generationID),
                  let text = event.text, !text.isEmpty else { return false }
            // A delayed response can add text, but cannot reopen the composer.
            let digest = SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
            publishCursorObservation(
                sessionID: sessionID, generationID: generationID, key: "response:\(digest)",
                payload: .transcript(.assistantMessage(ConversationAssistantMessagePayload(text: text, phase: .final))),
                at: now, mayAuthorizeCurrentRuntime: false
            )
            return true

        case "preToolUse", "postToolUseFailure":
            guard cursorHookEventMatchesActiveRootTurn(
                sessionID: sessionID,
                conversationID: conversationID,
                generationID: generationID
            ), let status = event.status, status.kind == .working else {
                return false
            }
            updateStatus(sessionID: sessionID, status: status, at: now)
            return true

        case "stop":
            if cursorHookCorrelationBySessionID[sessionID] == nil,
               let conversationID, let generationID,
               let pending = pendingCursorPromptBySessionID[sessionID],
               normalizedNonEmpty(pending.conversationID) == conversationID,
               normalizedNonEmpty(pending.generationID) == generationID,
               let status = event.status,
               [.ready, .idle, .error].contains(status.kind) {
                // Do not replay a turn that ended before startup was confirmed.
                pendingCursorPromptBySessionID.removeValue(forKey: sessionID)
                return true
            }
            guard cursorHookEventMatchesActiveRootTurn(
                sessionID: sessionID,
                conversationID: conversationID,
                generationID: generationID
            ), let status = event.status else {
                return false
            }

            let correlation = cursorHookCorrelationBySessionID[sessionID]
            let reconciledStatus: SessionStatus
            switch status.kind {
            case .ready where correlation?.cloudHandoff == true:
                // Cursor's local loop completed the documented `&` handoff;
                // that is not evidence that the remote Cloud agent completed.
                reconciledStatus = SessionStatus(
                    kind: .idle,
                    summary: "Waiting",
                    detail: "Handed off to Cursor Cloud"
                )
            case .ready, .idle, .error:
                reconciledStatus = status
            case .working, .needsApproval:
                return false
            }

            publishCursorObservation(
                sessionID: sessionID, generationID: generationID, key: "ended",
                payload: .turnEnded(
                    turnID: generationID,
                    reason: reconciledStatus.kind == .ready ? .completed : .aborted
                ), at: now
            )
            clearCursorActiveGeneration(sessionID: sessionID)
            updateStatus(sessionID: sessionID, status: reconciledStatus, at: now)
            return true

        case "sessionEnd":
            if cursorHookCorrelationBySessionID[sessionID] == nil,
               let conversationID,
               let pending = pendingCursorPromptBySessionID[sessionID],
               normalizedNonEmpty(pending.conversationID) == conversationID {
                pendingCursorPromptBySessionID.removeValue(forKey: sessionID)
                return true
            }
            // SessionEnd describes the whole Cursor conversation, not a turn.
            // Retire the root latch so `/clear` and its aliases can establish
            // the next documented composer conversation. If the conversation
            // ends while a turn is still active, clear Working without
            // fabricating a completion.
            guard cursorHookEventMatchesRootConversation(
                sessionID: sessionID,
                conversationID: conversationID
            ) else {
                return false
            }
            let hadActiveGeneration = cursorHookCorrelationBySessionID[sessionID]?.generationID != nil
            nativeBindingConfirmationBySessionID.removeValue(forKey: sessionID)
            publishCursorObservation(
                sessionID: sessionID, generationID: nil, key: "session-ended",
                payload: .turnEnded(turnID: nil, reason: .aborted), at: now
            )
            cursorHookCorrelationBySessionID.removeValue(forKey: sessionID)
            if let status = event.status, status.kind == .error {
                updateStatus(sessionID: sessionID, status: status, at: now)
            } else if hadActiveGeneration {
                updateStatus(
                    sessionID: sessionID,
                    status: SessionStatus(
                        kind: .idle,
                        summary: "Stopped",
                        detail: "Cursor session ended before the turn completed"
                    ),
                    at: now
                )
            }
            return true

        default:
            return false
        }
    }

    private func publishCursorObservation(
        sessionID: String,
        generationID: String?,
        key: String,
        payload: ProviderObservationPayload,
        at date: Date,
        mayAuthorizeCurrentRuntime: Bool = true
    ) {
        guard let feed = providerConversationFeed(managedSessionID: sessionID) else { return }
        ingestProviderConversationObservation(
            managedSessionID: sessionID,
            provider: .cursor,
            nativeSessionID: feed.nativeSessionID,
            snapshotID: feed.snapshotID,
            observation: ProviderTranscriptObservation(
                timestamp: date,
                turnID: generationID,
                providerIdentity: feed.nativeSessionID,
                fingerprint: "cursor:\(generationID ?? "session"):\(key)",
                payload: payload,
                mayAuthorizeCurrentRuntime: mayAuthorizeCurrentRuntime
            )
        )
    }

    private func cursorHookEventMatchesActiveRootTurn(
        sessionID: String,
        conversationID: String?,
        generationID: String?
    ) -> Bool {
        guard let conversationID,
              let generationID,
              let correlation = cursorHookCorrelationBySessionID[sessionID] else {
            return false
        }
        return correlation.conversationID == conversationID
            && correlation.generationID == generationID
    }

    private func cursorHookEventMatchesRootConversation(
        sessionID: String,
        conversationID: String?
    ) -> Bool {
        guard let conversationID,
              let correlation = cursorHookCorrelationBySessionID[sessionID] else {
            return false
        }
        return correlation.conversationID == conversationID
    }

    private func clearCursorActiveGeneration(sessionID: String) {
        guard var correlation = cursorHookCorrelationBySessionID[sessionID] else { return }
        correlation.generationID = nil
        correlation.cloudHandoff = false
        cursorHookCorrelationBySessionID[sessionID] = correlation
    }

    @discardableResult
    func handleCodexSubagentRolloutObservation(
        sessionID: String,
        observation: CodexSubagentRolloutObservation,
        at now: Date
    ) -> Bool {
        guard let record = sessionRegistry.activeSession(sessionID: sessionID),
              record.agent == .codex,
              record.usesSessionStatusNotifications,
              codexSubagentReconcilerBySessionID[sessionID] != nil else {
            return false
        }

        if codexSessionUsesFixedStatusAuthority(sessionID: sessionID) == false {
            return applyExternallyReportedCodexSubagentRolloutObservation(
                sessionID: sessionID,
                observation: observation,
                at: now
            )
        }

        let reducerObservation: CodexSubagentObservation
        switch observation {
        case .started(let activity):
            guard activity.kind == .subagent,
                  let activityID = ActivityID(activity.activityID) else {
                return false
            }
            switch activity.turnTransition {
            case .activated:
                reducerObservation = .rolloutTurnActivated(
                    activityID: activityID,
                    providerAgentID: activity.hookActivityID.flatMap { ProviderAgentID($0) },
                    displayName: activity.displayName
                )
            case .deactivated:
                return false
            case nil:
                reducerObservation = .rolloutStart(
                    activityID: activityID,
                    spawnCallID: activity.spawnToolUseID.flatMap { SpawnCallID($0) },
                    providerAgentID: activity.hookActivityID.flatMap { ProviderAgentID($0) },
                    displayName: activity.displayName,
                    command: activity.command
                )
            }

        case .finished(let activity):
            guard activity.kind == .subagent,
                  let activityID = ActivityID(activity.activityID) else {
                return false
            }
            switch activity.turnTransition {
            case .deactivated:
                reducerObservation = .rolloutTurnDeactivated(
                    activityID: activityID,
                    providerAgentID: activity.hookActivityID.flatMap { ProviderAgentID($0) }
                )
            case .activated:
                return false
            case nil:
                reducerObservation = .rolloutFinish(activityID: activityID)
            }

        case .streamReset:
            reducerObservation = .streamReset
        }

        return reduceCodexSubagentObservation(
            sessionID: sessionID,
            observation: reducerObservation,
            at: now
        )
    }

    func usesCodexHookSubagentAuthority(sessionID: String) -> Bool {
        codexStatusTrackingSourceBySessionID[sessionID] == .hooks
    }

    /// Enriches an already-projected Codex sub-agent without participating in
    /// lifecycle authority. Missing or finished rows stay missing.
    @discardableResult
    func enrichCodexSubagentExecutionProfile(
        sessionID: String,
        rolloutActivityID: String,
        providerAgentID: String?,
        profile: SessionAgentExecutionProfile,
        at now: Date
    ) -> Bool {
        guard profile.isEmpty == false,
              let record = sessionRegistry.activeSession(sessionID: sessionID),
              record.agent == .codex,
              let reconciler = codexSubagentReconcilerBySessionID[sessionID] else {
            return false
        }

        let targetActivityID: String
        switch reconciler.authority {
        case .hooks:
            guard let providerAgentID = normalizedNonEmpty(providerAgentID) else {
                return false
            }
            targetActivityID = providerAgentID
        case .rolloutFallback:
            guard let normalizedActivityID = normalizedNonEmpty(rolloutActivityID) else {
                return false
            }
            targetActivityID = normalizedActivityID
        }

        guard record.backgroundActivitiesByID[targetActivityID] != nil else {
            return false
        }
        var nextRegistry = sessionRegistry
        guard nextRegistry.enrichBackgroundActivityExecutionProfile(
            sessionID: sessionID,
            activityID: targetActivityID,
            executionProfile: profile
        ) else {
            return false
        }
        publish(nextRegistry, reason: "enrich_background_activity_execution_profile", at: now)
        return true
    }

    @discardableResult
    func handleCodexSessionLogRootProgressObservation(
        sessionID: String,
        observation: CodexRootProgressObservation,
        at now: Date
    ) -> Bool {
        // A logged turn start or abort is the agent's own report of its turn.
        endInitialPromptTurnWait(sessionID: sessionID)
        return applyCodexRootProgressObservation(
            sessionID: sessionID,
            observation: observation,
            at: now
        )
    }

    /// External sessions report hook lifecycle and rollout display independently.
    private func applyExternallyReportedCodexSubagentRolloutObservation(
        sessionID: String,
        observation: CodexSubagentRolloutObservation,
        at now: Date
    ) -> Bool {
        switch observation {
        case .started(let activity):
            guard activity.kind == .subagent else {
                return false
            }
            return updateBackgroundActivity(
                sessionID: sessionID,
                activity: SessionBackgroundActivity(
                    id: activity.activityID,
                    kind: .subagent,
                    displayName: activity.displayName,
                    command: activity.command,
                    startedAt: now,
                    lastUpdatedAt: now
                ),
                at: now
            )

        case .finished(let activity):
            guard activity.kind == .subagent else {
                return false
            }
            return finishBackgroundActivity(
                sessionID: sessionID,
                activityID: activity.activityID,
                at: now
            )

        case .streamReset:
            return syncBackgroundActivities(
                sessionID: sessionID,
                kind: .subagent,
                entries: [],
                pendingBackgroundTasks: [],
                at: now
            )
        }
    }

    func stopSession(
        sessionID: String,
        reason: ManagedSessionStopReason = .explicit,
        at now: Date
    ) {
        let activeRecord = sessionRegistry.sessionsByID[sessionID].flatMap { $0.isActive ? $0 : nil }
        var nextRegistry = sessionRegistry
        if let record = activeRecord {
            tearDownActiveSession(record, reason: reason, registry: &nextRegistry, at: now)
        } else {
            // Stale-map cleanup for repeated stops of an already-stopped
            // session; no lifecycle hook fires here.
            clearSessionRuntimeState(sessionID: sessionID)
            removePendingPanelParentSessionIDs(parentSessionID: sessionID)
            if sessionRegistry.sessionsByID[sessionID]?.agent == .processWatch {
                nextRegistry.removeSession(sessionID: sessionID)
            } else {
                nextRegistry.stopSession(sessionID: sessionID, at: now)
            }
        }
        publish(nextRegistry, reason: "stop_session", at: now)
        if let activeRecord, !activeRecord.isStartingRestore {
            clearPersistedResumeRecord(panelID: activeRecord.panelID)
        }
    }

    func stopSessionForPanel(
        panelID: UUID,
        reason: ManagedSessionStopReason = .explicit,
        at now: Date
    ) {
        let activeRecord = sessionRegistry.activeSession(for: panelID)
        var nextRegistry = sessionRegistry
        if let record = activeRecord {
            tearDownActiveSession(record, reason: reason, registry: &nextRegistry, at: now)
        } else {
            nextRegistry.stopSessionForPanel(panelID: panelID, at: now)
        }
        publish(nextRegistry, reason: "stop_session_for_panel", at: now)
        if let activeRecord, !activeRecord.isStartingRestore {
            clearPersistedResumeRecord(panelID: panelID)
        }
    }

    /// The single teardown path for an active session. Every stop route —
    /// explicit stops, panel-based stops, panel removal synchronization, and
    /// same-panel replacement launches — funnels through here so
    /// `session-stop` is emitted exactly once per session lifecycle and all
    /// per-session runtime state is cleared together.
    private func tearDownActiveSession(
        _ record: SessionRecord,
        reason: ManagedSessionStopReason,
        registry: inout SessionRegistry,
        at now: Date
    ) {
        let previousProgramRecords = programStatusRuntime.recordsByPanel
        programStatusRuntime.stop(record)
        scheduleProgramStatusPublication(ifRecordsChangedFrom: previousProgramRecords)
        logSessionStop(record, reason: reason, at: now)
        if let status = codexTerminalPermissionWaits[record.sessionID]?.workingStatus {
            registry.updateStatus(sessionID: record.sessionID, status: status, fromAgent: false, at: now)
        }
        clearSessionRuntimeState(sessionID: record.sessionID)
        removePendingPanelParentSessionIDs(parentSessionID: record.sessionID)
        completeHookLifecycle(record: record, at: now)
        if record.agent == .processWatch {
            registry.removeSession(sessionID: record.sessionID)
        } else {
            registry.stopSession(sessionID: record.sessionID, at: now)
        }
        completedHookLifecycleSessionIDs.remove(record.sessionID)
        sessionExitController?.handle(.stopped(sessionID: record.sessionID, panelID: record.panelID, reason: reason))
    }

    private func clearSessionRuntimeState(sessionID: String) {
        endInitialPromptTurnWait(sessionID: sessionID)
        sessionIDsWithUnstartedFirstPrompt.remove(sessionID)
        invalidateClaudeQuestionBinding(sessionID: sessionID)
        suppressedCodexVisibleErrorDetailBySessionID.removeValue(forKey: sessionID)
        codexTerminalPermissionWaits.removeValue(forKey: sessionID)
        codexSessionsWithPermissionReports.remove(sessionID)
        codexSessionReconciliationBySessionID.removeValue(forKey: sessionID)
        codexStatusTrackingSourceBySessionID.removeValue(forKey: sessionID)
        cursorHookCorrelationBySessionID.removeValue(forKey: sessionID)
        pendingCursorPromptBySessionID.removeValue(forKey: sessionID)
        grokHookStatesBySessionID.removeValue(forKey: sessionID)
        antigravityTaskStatesBySessionID.removeValue(forKey: sessionID)
        grokSessionNameSourceBySessionID.removeValue(forKey: sessionID)
        nativeBindingConfirmationBySessionID.removeValue(forKey: sessionID)
        nativeBindingIDBySessionID.removeValue(forKey: sessionID)
        nativeBindingSessionIDsWithLocalInput.remove(sessionID)
        sessionsAwaitingResumePromptStabilization.remove(sessionID)
        pendingManagedLaunchCommandsBySessionID.removeValue(forKey: sessionID)
        directSessionIDs.remove(sessionID)
        sessionIDsWithStartReportFromHook.remove(sessionID)
        backgroundActivityFinishTombstonesBySessionID.removeValue(forKey: sessionID)
        codexSubagentReconcilerBySessionID.removeValue(forKey: sessionID)
        claudeTeammateTemplatesBySessionID.removeValue(forKey: sessionID)
        claudeTeammateApprovalsBySessionID.removeValue(forKey: sessionID)
        cancelProviderSessionNameRefresh(sessionID: sessionID)
        cancelProviderSessionNamePolling(sessionID: sessionID)
        providerSessionNamePolledSourceBySessionID.removeValue(forKey: sessionID)
        removePendingCodexHookApproval(sessionID: sessionID)
    }

    /// One update of the window asks for the same workspace's statuses
    /// several times: the sidebar, the task board and the menus each do. The
    /// answers are kept until the registry changes or the time reaches the
    /// next moment that changes an answer.
    func workspaceStatuses(for workspaceID: UUID, at now: Date = Date()) -> [WorkspaceSessionStatus] {
        startWorkspaceStatusCacheIfNeeded(at: now)
        if let statuses = workspaceStatusCache?.statusesByWorkspaceID[workspaceID] {
            return statuses
        }
        let statuses = currentStatusReader().statuses(for: workspaceID, at: now)
        workspaceStatusCache?.statusesByWorkspaceID[workspaceID] = statuses
        return statuses
    }

    /// A number that changes whenever `sessionRegistry` changed, or
    /// `workspaceStatuses(for:at:)` can give another answer than at the
    /// last read of this number because a resume grace period ended. Equal
    /// numbers mean an equal registry and equal statuses for every
    /// workspace. A reader that keeps what it derived from them reads the
    /// number at each use.
    func workspaceStatusGeneration(at now: Date = Date()) -> Int {
        startWorkspaceStatusCacheIfNeeded(at: now)
        return workspaceStatusGenerationCount
    }

    private func startWorkspaceStatusCacheIfNeeded(at now: Date) {
        guard workspaceStatusCache?.holds(at: now) != true else { return }
        workspaceStatusGenerationCount &+= 1
        workspaceStatusCache = WorkspaceStatusCache(
            readAt: now,
            changesAt: sessionRegistry.nextWorkspaceStatusChange(after: now)
        )
    }

    private func currentStatusReader() -> SessionRegistry.WorkspaceStatusReader {
        if let statusReader { return statusReader }
        let reader = SessionRegistry.WorkspaceStatusReader(sessionRegistry)
        statusReader = reader
        return reader
    }

    func panelStatus(for panelID: UUID, at now: Date = Date()) -> WorkspaceSessionStatus? {
        currentStatusReader().panelStatus(for: panelID, at: now)
    }

    func isLaterFlagged(sessionID: String) -> Bool {
        sessionRegistry.isLaterFlagged(sessionID: sessionID)
    }

    func scope(ofSessionID sessionID: String) -> Set<UUID>? {
        sessionRegistry.scope(ofSessionID: sessionID)
    }

    func effectiveWorkspaceScope(sessionID: String) -> Set<UUID>? {
        sessionRegistry.effectiveWorkspaceScope(sessionID: sessionID)
    }

    func isWorkspaceScoped(sessionID: String) -> Bool {
        sessionRegistry.isWorkspaceScoped(sessionID: sessionID)
    }

    func allowsWorkspaceAutomation(callerSessionID: String?, of workspaceID: UUID) -> Bool {
        sessionRegistry.allowsWorkspaceAutomation(callerSessionID: callerSessionID, of: workspaceID)
    }

    @discardableResult
    func recordPendingPanelParentSessionID(
        parentSessionID: String,
        forPanelID panelID: UUID,
        at now: Date = Date()
    ) -> Bool {
        prunePendingPanelParentSessionIDs(at: now)
        guard let parent = sessionRegistry.activeSession(sessionID: parentSessionID),
              parent.agent != .processWatch,
              parent.panelID != panelID else {
            return false
        }
        pendingPanelParentSessionIDs[panelID] = PendingPanelParentSessionID(
            sessionID: parent.sessionID,
            recordedAt: now
        )
        return true
    }

    func consumePendingPanelParentSessionID(
        forPanelID panelID: UUID,
        at now: Date = Date()
    ) -> String? {
        prunePendingPanelParentSessionIDs(at: now)
        guard let claim = pendingPanelParentSessionIDs[panelID] else {
            return nil
        }
        guard let parent = sessionRegistry.activeSession(sessionID: claim.sessionID),
              parent.agent != .processWatch,
              parent.panelID != panelID else {
            pendingPanelParentSessionIDs.removeValue(forKey: panelID)
            return nil
        }
        pendingPanelParentSessionIDs.removeValue(forKey: panelID)
        return parent.sessionID
    }

    func discardPendingPanelParentSessionID(forPanelID panelID: UUID) {
        pendingPanelParentSessionIDs.removeValue(forKey: panelID)
    }

    @discardableResult
    func setScope(sessionID: String, workspaceIDs: Set<UUID>) -> Bool {
        mutateScope(sessionID: sessionID, reason: "set_scope") { registry in
            registry.setScope(sessionID: sessionID, workspaceIDs: workspaceIDs)
        }
    }

    @discardableResult
    func addScope(sessionID: String, workspaceIDs: Set<UUID>) -> Bool {
        mutateScope(sessionID: sessionID, reason: "add_scope") { registry in
            registry.addScope(sessionID: sessionID, workspaceIDs: workspaceIDs)
        }
    }

    @discardableResult
    func clearScope(sessionID: String) -> Bool {
        mutateScope(sessionID: sessionID, reason: "clear_scope") { registry in
            registry.clearScope(sessionID: sessionID)
        }
    }

    func setLaterFlag(sessionID: String, isFlagged: Bool) {
        var nextRegistry = sessionRegistry
        nextRegistry.setLaterFlag(sessionID: sessionID, isFlagged: isFlagged)
        publish(nextRegistry, reason: "set_later_flag")
    }

    func toggleLaterFlag(sessionID: String) {
        var nextRegistry = sessionRegistry
        nextRegistry.toggleLaterFlag(sessionID: sessionID)
        publish(nextRegistry, reason: "toggle_later_flag")
    }

    @discardableResult
    func toggleLaterFlagForPanel(panelID: UUID) -> Bool {
        guard let sessionID = sessionRegistry.activeSession(for: panelID)?.sessionID else {
            return false
        }
        toggleLaterFlag(sessionID: sessionID)
        return true
    }

    func activePanelIDs(matching kinds: Set<SessionStatusKind>) -> Set<UUID> {
        Set(
            sessionRegistry.activeSessionIDByPanelID.compactMap { panelID, sessionID in
                guard let record = sessionRegistry.sessionsByID[sessionID],
                      record.isActive,
                      let status = panelStatus(for: panelID)?.status,
                      kinds.contains(status.kind) else {
                    return nil
                }
                return panelID
            }
        )
    }

    func activeLaterPanelIDs() -> Set<UUID> {
        Set(
            sessionRegistry.activeSessionIDByPanelID.compactMap { panelID, sessionID in
                guard let record = sessionRegistry.sessionsByID[sessionID],
                      record.isActive,
                      record.isFlaggedForLater else {
                    return nil
                }
                return panelID
            }
        )
    }

    func preferredUnreadStatusPanelID(in workspace: WorkspaceState) -> UUID? {
        guard workspace.unreadPanelIDs.isEmpty == false else {
            return nil
        }

        let visiblePanelIDs = Set(workspace.layoutTree.allSlotInfos.map(\.panelID))
        return sessionRegistry.workspaceStatuses(for: workspace.id)
            .filter { status in
                workspace.unreadPanelIDs.contains(status.panelID) &&
                visiblePanelIDs.contains(status.panelID)
            }
            .sorted { lhs, rhs in
                if lhs.updatedAt != rhs.updatedAt {
                    return lhs.updatedAt > rhs.updatedAt
                }
                return lhs.sessionID < rhs.sessionID
            }
            .first?.panelID
    }

    /// The coordinator's agent session is always named "Coordinator". The
    /// name its provider generates comes from the first wake digest it
    /// read, which says nothing about what the session is.
    private static func coordinatorSessionTitle(agent: AgentKind, panelID: UUID, coordinatorPanelID: UUID?) -> String? {
        guard agent != .processWatch, panelID == coordinatorPanelID else { return nil }
        return AppState.coordinatorWorkspaceTitle
    }

    private func synchronize(with state: AppState, now: Date = Date()) {
        let previousProgramRecords = programStatusRuntime.recordsByPanel
        var nextRegistry = sessionRegistry
        let coordinatorPanelID = state.coordinator?.panelID

        for record in Array(nextRegistry.sessionsByID.values) where record.isActive {
            // A restart can start the coordinator's agent in a new terminal
            // before that terminal becomes the coordinator's panel, and a
            // panel moved out of the coordinator's workspace stops being it.
            // Only process watches set their own name.
            if record.agent != .processWatch {
                let title = Self.coordinatorSessionTitle(
                    agent: record.agent,
                    panelID: record.panelID,
                    coordinatorPanelID: coordinatorPanelID
                )
                if title != nil || record.displayTitleOverride == AppState.coordinatorWorkspaceTitle {
                    nextRegistry.updateDisplayTitleOverride(sessionID: record.sessionID, displayTitleOverride: title, at: now)
                }
            }
            guard let location = state.workspaceSelection(containingPanelID: record.panelID) else {
                tearDownActiveSession(
                    record,
                    reason: .panelRemovedFromAppState,
                    registry: &nextRegistry,
                    at: now
                )
                continue
            }
            if record.windowID != location.windowID || record.workspaceID != location.workspaceID {
                nextRegistry.updatePanelLocation(
                    panelID: record.panelID,
                    windowID: location.windowID,
                    workspaceID: location.workspaceID,
                    at: now
                )
            }
        }

        let livePanelIDs = Set(state.workspacesByID.values.flatMap { $0.allTerminalPanelIDs })
        programStatusRuntime.synchronize(
            livePanelIDs: livePanelIDs,
            activeSessionIDs: Set(nextRegistry.sessionsByID.values.filter(\.isActive).map(\.sessionID))
        )
        if lastLocalInputAtByPanelID.keys.contains(where: { livePanelIDs.contains($0) == false }) {
            lastLocalInputAtByPanelID = lastLocalInputAtByPanelID.filter { livePanelIDs.contains($0.key) }
        }
        if lastUserInputAtByPanelID.keys.contains(where: { livePanelIDs.contains($0) == false }) {
            lastUserInputAtByPanelID = lastUserInputAtByPanelID.filter { livePanelIDs.contains($0.key) }
            lastPromptInputAtByPanelID = lastPromptInputAtByPanelID.filter { livePanelIDs.contains($0.key) }
            userInputSaveRequestedAtByPanelID = userInputSaveRequestedAtByPanelID.filter { livePanelIDs.contains($0.key) }
        }
        scheduleProgramStatusPublication(ifRecordsChangedFrom: previousProgramRecords)
        publish(nextRegistry, reason: "synchronize_app_state", at: now)
    }

    private func publish(
        _ nextRegistry: SessionRegistry,
        reason: String,
        at now: Date = Date(),
        force: Bool = false
    ) {
        guard force || nextRegistry != sessionRegistry else { return }
        logWorkspaceStatusSnapshotChanges(
            previousRegistry: sessionRegistry,
            nextRegistry: nextRegistry,
            reason: reason,
            at: now
        )
        sessionRegistry = nextRegistry
        updateBackgroundActivityReaperState()
        updateResumeGraceRepublishState(at: now)
        reevaluatePendingHookReadyEvents(at: now)
    }

    // MARK: - Agent hook transitions

    /// Tracks the accepted post-reconciliation status kind per session and
    /// emits hook events on kind changes. Runs on the store's main-actor
    /// isolation so rapid updates cannot race pending-state mutation.
    private func processHookStatusTransition(
        sessionID: String,
        requestedKind: SessionStatusKind,
        registry: SessionRegistry,
        approvalAlreadyAnnounced: Bool,
        at now: Date
    ) {
        guard completedHookLifecycleSessionIDs.contains(sessionID) == false,
              let record = registry.sessionsByID[sessionID], record.isActive else {
            return
        }
        let previousKind = lastAcceptedHookStatusKindBySessionID[sessionID]
        let isRepeatedKind = previousKind == requestedKind
        lastAcceptedHookStatusKindBySessionID[sessionID] = requestedKind

        switch requestedKind {
        case .idle, .working:
            // Non-emitting kinds still update transition state, and any
            // non-ready transition cancels a held ready event.
            pendingHookReadyBySessionID.removeValue(forKey: sessionID)
            if requestedKind == .idle, isRepeatedKind == false {
                sessionExitController?.handle(.turnAbandoned(sessionID: sessionID))
            }

        case .needsApproval:
            pendingHookReadyBySessionID.removeValue(forKey: sessionID)
            guard isRepeatedKind == false else { return }
            enqueueHookEvent(
                kind: .needsApproval,
                record: record,
                previousStatus: previousKind,
                newStatus: .needsApproval,
                approvalAlreadyAnnounced: approvalAlreadyAnnounced,
                at: now
            )

        case .error:
            pendingHookReadyBySessionID.removeValue(forKey: sessionID)
            guard isRepeatedKind == false else { return }
            sessionExitController?.handle(.turnAbandoned(sessionID: sessionID))
            enqueueHookEvent(
                kind: .sessionError,
                record: record,
                previousStatus: previousKind,
                newStatus: .error,
                at: now
            )

        case .ready:
            guard isRepeatedKind == false else { return }
            if hookReadyIsBlockedByProjection(record: record, registry: registry, at: now) {
                pendingHookReadyBySessionID[sessionID] = PendingHookReady(previousKind: previousKind)
            } else {
                enqueueHookEvent(
                    kind: .turnComplete,
                    record: record,
                    previousStatus: previousKind,
                    newStatus: .ready,
                    at: now
                )
            }
        }
    }

    /// Re-checks held `turn-complete` events whenever the registry publishes,
    /// so background-activity completion (including the resume-grace expiry
    /// republish) emits each held event exactly once.
    private func reevaluatePendingHookReadyEvents(at now: Date) {
        guard pendingHookReadyBySessionID.isEmpty == false else { return }
        for (sessionID, pending) in pendingHookReadyBySessionID {
            // A callback can publish again and release or replace another entry
            // from this iteration's snapshot before the outer loop reaches it.
            guard pendingHookReadyBySessionID[sessionID] == pending else { continue }
            guard let record = sessionRegistry.sessionsByID[sessionID],
                  record.isActive else {
                pendingHookReadyBySessionID.removeValue(forKey: sessionID)
                continue
            }
            guard hookReadyIsBlockedByProjection(
                record: record,
                registry: sessionRegistry,
                at: now
            ) == false else {
                continue
            }
            pendingHookReadyBySessionID.removeValue(forKey: sessionID)
            enqueueHookEvent(
                kind: .turnComplete,
                record: record,
                previousStatus: pending.previousKind,
                newStatus: .ready,
                at: now
            )
        }
    }

    private func hookReadyIsBlockedByProjection(
        record: SessionRecord,
        registry: SessionRegistry,
        at now: Date
    ) -> Bool {
        guard let projection = registry.panelStatus(for: record.panelID, at: now)?.projection else {
            return false
        }
        switch projection {
        case .none:
            return false
        case .waitingOnChildren, .resuming:
            return true
        }
    }

    private func enqueueHookEvent(
        kind: AgentHookEventKind,
        record: SessionRecord,
        previousStatus: SessionStatusKind?,
        newStatus: SessionStatusKind?,
        launchReason: AgentHookLaunchReason? = nil,
        approvalAlreadyAnnounced: Bool = false,
        at now: Date
    ) {
        // Queue the shell event before callbacks can cause nested transitions.
        agentHookDispatcher?.enqueue(
            AgentHookEvent(
                kind: kind,
                timestamp: now,
                sessionID: record.sessionID,
                agent: record.agent,
                workspaceID: record.workspaceID,
                panelID: record.panelID,
                cwd: record.cwd,
                previousStatus: previousStatus,
                newStatus: newStatus,
                launchReason: launchReason
            )
        )
        let actionableKind: ManagedSessionActionableEvent.Kind?
        switch kind {
        case .turnComplete:
            // A quiet coordinator turn sends no push to a phone either.
            actionableKind = isQuietCoordinatorTurnEnd(record, kind: .ready) ? nil : .turnComplete
            sessionExitController?.handle(.turnCompleted(sessionID: record.sessionID))
        case .needsApproval:
            actionableKind = approvalAlreadyAnnounced ? nil : .needsApproval
        case .sessionStart, .sessionError, .sessionStop:
            actionableKind = nil
        }
        if let actionableKind {
            emitActionableEvent(actionableKind, record: record, at: now)
        }
    }

    private func emitActionableEvent(_ kind: ManagedSessionActionableEvent.Kind, record: SessionRecord, at now: Date) {
        onActionableEvent?(
            ManagedSessionActionableEvent(
                eventID: UUID(),
                kind: kind,
                timestamp: now,
                sessionID: record.sessionID,
                agent: record.agent,
                workspaceID: record.workspaceID,
                panelID: record.panelID
            )
        )
    }

    private func clearHookTransitionState(sessionID: String) {
        lastAcceptedHookStatusKindBySessionID.removeValue(forKey: sessionID)
        pendingHookReadyBySessionID.removeValue(forKey: sessionID)
    }

    /// Ends hook delivery exactly once without necessarily removing the UI
    /// session record. Process watch uses this split lifecycle so its completed
    /// status can remain visible while hook consumers still receive a terminal
    /// `session-stop` event.
    private func completeHookLifecycle(record: SessionRecord, at now: Date) {
        guard completedHookLifecycleSessionIDs.insert(record.sessionID).inserted else { return }
        enqueueHookEvent(
            kind: .sessionStop,
            record: record,
            previousStatus: lastAcceptedHookStatusKindBySessionID[record.sessionID],
            newStatus: nil,
            at: now
        )
        clearHookTransitionState(sessionID: record.sessionID)
    }

    private func shouldSuppressProjectedWaitingSideEffects(
        sessionID: String,
        status: SessionStatus,
        registry: SessionRegistry
    ) -> Bool {
        guard status.kind == .ready || status.kind == .idle,
              let currentRecord = registry.sessionsByID[sessionID],
              currentRecord.isActive else {
            return false
        }
        return currentRecord.backgroundActivitiesByID.isEmpty == false ||
            currentRecord.pendingBackgroundTaskCount > 0
    }

    private func logProjectedWaitingSuppression(
        previousRecord: SessionRecord?,
        sessionID: String,
        status: SessionStatus,
        now: Date
    ) {
        guard let currentRecord = sessionRegistry.sessionsByID[sessionID] else { return }
        var metadata = sessionStatusTransitionMetadata(
            previousRecord: previousRecord,
            currentRecord: currentRecord,
            status: status,
            now: now
        )
        metadata["reason"] = "projected_waiting_suppression"
        metadata["background_activity_count"] = String(currentRecord.backgroundActivitiesByID.count)
        metadata["pending_background_task_count"] = String(currentRecord.pendingBackgroundTaskCount)
        ToasttyLog.debug(
            "Suppressed managed session actionable status transition",
            category: .terminal,
            metadata: metadata
        )
    }

    private func codexSubagentHookSpawnObservation(
        _ spawnMetadata: CodexSpawnHookMetadata
    ) -> CodexSubagentObservation? {
        guard let rawCallID = normalizedNonEmpty(spawnMetadata.toolUseID),
              let callID = SpawnCallID(rawCallID) else {
            return nil
        }
        let taskName = meaningfulCodexSubagentMetadataText(spawnMetadata.taskName, limit: 80)
        let command = normalizedCodexSubagentMetadataText(spawnMetadata.message, limit: 512)
        guard taskName != nil || command != nil else {
            return nil
        }
        return .hookSpawn(callID: callID, taskName: taskName, command: command)
    }

    private func codexSubagentAuthority(
        for source: CodexStatusTrackingSource
    ) -> CodexSubagentAuthority {
        switch source {
        case .hooks, .externallyReported:
            return .hooks
        case .sessionLogFallback:
            return .rolloutFallback
        }
    }

    @discardableResult
    private func reduceCodexSubagentObservation(
        sessionID: String,
        observation: CodexSubagentObservation,
        at now: Date
    ) -> Bool {
        guard var reconciler = codexSubagentReconcilerBySessionID[sessionID] else {
            return false
        }

        let previousReconciler = reconciler
        let reduction = reconciler.reduce(
            observation,
            projection: codexSubagentProjectionSnapshot(sessionID: sessionID),
            now: now
        )
        codexSubagentReconcilerBySessionID[sessionID] = reconciler
        logCodexSubagentDiagnostics(
            reduction.diagnostics,
            sessionID: sessionID,
            authority: reconciler.authority
        )

        var didMutateProjection = false
        for decision in reduction.decisions {
            didMutateProjection = applyCodexSubagentProjectionDecision(
                decision,
                sessionID: sessionID,
                at: now
            ) || didMutateProjection
        }
        return reconciler != previousReconciler || didMutateProjection
    }

    private func codexSubagentProjectionSnapshot(
        sessionID: String
    ) -> CodexSubagentProjectionSnapshot {
        let activeProviderAgentIDs = sessionRegistry
            .activeSession(sessionID: sessionID)?
            .backgroundActivitiesByID
            .values
            .compactMap { activity -> ProviderAgentID? in
                guard activity.kind == .subagent else { return nil }
                return ProviderAgentID(activity.id)
            } ?? []
        return CodexSubagentProjectionSnapshot(
            activeProviderAgentIDs: Set(activeProviderAgentIDs)
        )
    }

    private func applyCodexSubagentProjectionDecision(
        _ decision: CodexSubagentProjectionDecision,
        sessionID: String,
        at now: Date
    ) -> Bool {
        switch decision {
        case .fallbackUpsert(let activityID, let metadata):
            return updateBackgroundActivity(
                sessionID: sessionID,
                activity: SessionBackgroundActivity(
                    id: activityID.rawValue,
                    kind: .subagent,
                    displayName: metadata.displayName,
                    command: metadata.command,
                    startedAt: now,
                    lastUpdatedAt: now
                ),
                at: now
            )

        case .fallbackReopen(let activityID, let metadata):
            return reopenBackgroundActivity(
                sessionID: sessionID,
                activity: SessionBackgroundActivity(
                    id: activityID.rawValue,
                    kind: .subagent,
                    displayName: metadata.displayName,
                    command: metadata.command,
                    startedAt: now,
                    lastUpdatedAt: now
                ),
                at: now
            )

        case .authoritativeHookReopen(let providerAgentID, let display):
            let existingActivity = sessionRegistry
                .activeSession(sessionID: sessionID)?
                .backgroundActivitiesByID[providerAgentID.rawValue]
            let displayName: String
            switch display {
            case .replace(let replacement):
                displayName = replacement
            case .preserveExisting(let defaultValue):
                displayName = existingActivity?.displayName ?? defaultValue
            }
            return reopenBackgroundActivity(
                sessionID: sessionID,
                activity: SessionBackgroundActivity(
                    id: providerAgentID.rawValue,
                    kind: .subagent,
                    displayName: displayName,
                    command: existingActivity?.command,
                    processID: existingActivity?.processID,
                    preserveWhenUnlisted: existingActivity?.preserveWhenUnlisted ?? false,
                    // SubagentStart is the authoritative beginning of this
                    // provider thread's current run. A reusable thread may
                    // have a terminal event in its rollout from an older run.
                    startedAt: now,
                    lastUpdatedAt: now
                ),
                at: now
            )

        case .enrichExisting(let providerAgentID, let metadata):
            guard let existingActivity = sessionRegistry
                .activeSession(sessionID: sessionID)?
                .backgroundActivitiesByID[providerAgentID.rawValue],
                  existingActivity.kind == .subagent else {
                return false
            }
            return updateBackgroundActivity(
                sessionID: sessionID,
                activity: SessionBackgroundActivity(
                    id: existingActivity.id,
                    kind: existingActivity.kind,
                    displayName: metadata.displayName,
                    command: metadata.command,
                    processID: existingActivity.processID,
                    preserveWhenUnlisted: existingActivity.preserveWhenUnlisted,
                    startedAt: existingActivity.startedAt,
                    lastUpdatedAt: now
                ),
                at: now
            )

        case .finish(let activityID):
            let rawActivityID: String
            switch activityID {
            case .providerAgent(let providerAgentID):
                rawActivityID = providerAgentID.rawValue
            case .rolloutActivity(let rolloutActivityID):
                rawActivityID = rolloutActivityID.rawValue
            }
            return finishBackgroundActivity(
                sessionID: sessionID,
                activityID: rawActivityID,
                at: now
            )

        case .clearRolloutProjectedActivities:
            return syncBackgroundActivities(
                sessionID: sessionID,
                kind: .subagent,
                entries: [],
                pendingBackgroundTasks: [],
                at: now
            )
        }
    }

    private func logCodexSubagentDiagnostics(
        _ diagnostics: [CodexSubagentDiagnostic],
        sessionID: String,
        authority: CodexSubagentAuthority
    ) {
        for diagnostic in diagnostics {
            var metadata = [
                "session_id": sessionID,
                "authority": codexSubagentAuthorityCode(authority),
            ]
            switch diagnostic {
            case .ignored(let observation, let reason):
                metadata["diagnostic"] = "ignored"
                metadata["observation"] = codexSubagentObservationCode(observation)
                metadata["reason"] = codexSubagentIgnoredReasonCode(reason)
            case .evictedPendingCorrelation(let callID):
                metadata["diagnostic"] = "evicted_pending_correlation"
                metadata["call_id"] = callID.rawValue
            case .evictedResolvedMetadata(let providerAgentID):
                metadata["diagnostic"] = "evicted_resolved_metadata"
                metadata["provider_agent_id"] = providerAgentID.rawValue
            }
            ToasttyLog.debug(
                "Codex subagent reconciliation diagnostic",
                category: .terminal,
                metadata: metadata
            )
        }
    }

    private func codexSubagentAuthorityCode(_ authority: CodexSubagentAuthority) -> String {
        switch authority {
        case .hooks: "hooks"
        case .rolloutFallback: "rollout_fallback"
        }
    }

    private func codexSubagentObservationCode(_ observation: CodexSubagentObservationKind) -> String {
        switch observation {
        case .hookSpawn: "hook_spawn"
        case .hookStart: "hook_start"
        case .hookFinish: "hook_finish"
        case .rolloutStart: "rollout_start"
        case .rolloutFinish: "rollout_finish"
        case .rolloutTurnActivated: "rollout_turn_activated"
        case .rolloutTurnDeactivated: "rollout_turn_deactivated"
        case .streamReset: "stream_reset"
        case .stop: "stop"
        }
    }

    private func codexSubagentIgnoredReasonCode(_ reason: CodexSubagentIgnoredReason) -> String {
        switch reason {
        case .incompatibleWithAuthority: "incompatible_with_authority"
        case .missingExactCorrelationIdentifiers: "missing_exact_correlation_identifiers"
        case .activeFinishTombstone: "active_finish_tombstone"
        }
    }

    private func normalizedCodexSubagentMetadataText(
        _ value: String?,
        limit: Int
    ) -> String? {
        guard let normalized = normalizedNonEmpty(value),
              isLikelyEncryptedCodexAgentPayload(normalized) == false else {
            return nil
        }
        return String(normalized.prefix(limit))
    }

    private func meaningfulCodexSubagentMetadataText(
        _ value: String?,
        limit: Int = 80
    ) -> String? {
        guard let normalized = normalizedCodexSubagentMetadataText(value, limit: limit),
              normalized.caseInsensitiveCompare("default") != .orderedSame else {
            return nil
        }
        return normalized
    }

    private func recordBackgroundActivityFinishTombstone(
        sessionID: String,
        activityID: String,
        at now: Date
    ) {
        pruneBackgroundActivityFinishTombstones(at: now)
        backgroundActivityFinishTombstonesBySessionID[sessionID, default: [:]][activityID] = now
    }

    private func clearBackgroundActivityFinishTombstone(
        sessionID: String,
        activityID: String
    ) {
        backgroundActivityFinishTombstonesBySessionID[sessionID]?.removeValue(forKey: activityID)
        if backgroundActivityFinishTombstonesBySessionID[sessionID]?.isEmpty == true {
            backgroundActivityFinishTombstonesBySessionID.removeValue(forKey: sessionID)
        }
    }

    private func isBackgroundActivityFinishTombstoned(
        sessionID: String,
        activityID: String,
        at now: Date
    ) -> Bool {
        pruneBackgroundActivityFinishTombstones(at: now)
        guard let tombstonedAt = backgroundActivityFinishTombstonesBySessionID[sessionID]?[activityID] else {
            return false
        }
        return now.timeIntervalSince(tombstonedAt) < Self.backgroundActivityFinishTombstoneTTL
    }

    private func pruneBackgroundActivityFinishTombstones(at now: Date) {
        for sessionID in Array(backgroundActivityFinishTombstonesBySessionID.keys) {
            let activeTombstones = backgroundActivityFinishTombstonesBySessionID[sessionID]?.filter { _, tombstonedAt in
                now.timeIntervalSince(tombstonedAt) < Self.backgroundActivityFinishTombstoneTTL
            } ?? [:]
            if activeTombstones.isEmpty {
                backgroundActivityFinishTombstonesBySessionID.removeValue(forKey: sessionID)
            } else {
                backgroundActivityFinishTombstonesBySessionID[sessionID] = activeTombstones
            }
        }
    }

    private func prunePendingPanelParentSessionIDs(at now: Date) {
        pendingPanelParentSessionIDs = pendingPanelParentSessionIDs.filter { _, claim in
            now.timeIntervalSince(claim.recordedAt) < Self.pendingPanelParentSessionIDTTL
        }
    }

    private func removePendingPanelParentSessionIDs(parentSessionID: String) {
        pendingPanelParentSessionIDs = pendingPanelParentSessionIDs.filter { _, claim in
            claim.sessionID != parentSessionID
        }
    }

    private func updateBackgroundActivityReaperState() {
        let hasOutstandingActivity = sessionRegistry.sessionsByID.values.contains { record in
            record.isActive && record.backgroundActivitiesByID.isEmpty == false
        }
        if hasOutstandingActivity {
            scheduleBackgroundActivityReaperIfNeeded()
        } else {
            backgroundActivityReaperTask?.cancel()
            backgroundActivityReaperTask = nil
        }
    }

    private func scheduleBackgroundActivityReaperIfNeeded() {
        guard backgroundActivityReaperTask == nil else { return }
        let interval = backgroundActivityReapIntervalNanoseconds
        backgroundActivityReaperTask = Task { [weak self] in
            while Task.isCancelled == false {
                do {
                    try await Task.sleep(nanoseconds: interval)
                } catch {
                    return
                }

                let shouldContinue = await MainActor.run { () -> Bool in
                    guard let self else { return false }
                    self.pruneStaleBackgroundActivities(at: Date())
                    if self.sessionRegistry.sessionsByID.values.contains(where: {
                        $0.isActive && $0.backgroundActivitiesByID.isEmpty == false
                    }) {
                        return true
                    }
                    self.backgroundActivityReaperTask = nil
                    return false
                }
                guard shouldContinue else { return }
            }
        }
    }

    private func updateResumeGraceRepublishState(at now: Date) {
        guard let expiry = earliestResumeGraceExpiry(in: sessionRegistry, at: now) else {
            resumeGraceRepublishTask?.cancel()
            resumeGraceRepublishTask = nil
            resumeGraceRepublishExpiry = nil
            return
        }

        guard resumeGraceRepublishExpiry != expiry else { return }

        resumeGraceRepublishTask?.cancel()
        resumeGraceRepublishExpiry = expiry
        let delay = max(0, expiry.timeIntervalSince(Date()))
        let delayNanoseconds = UInt64(delay * 1_000_000_000)
        resumeGraceRepublishTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: delayNanoseconds)
            } catch {
                return
            }

            await MainActor.run { [weak self] in
                guard let self,
                      self.resumeGraceRepublishExpiry == expiry else {
                    return
                }
                self.resumeGraceRepublishTask = nil
                self.resumeGraceRepublishExpiry = nil
                self.publish(
                    self.sessionRegistry,
                    reason: "resume_grace_expired",
                    at: Date(),
                    force: true
                )
            }
        }
    }

    private func earliestResumeGraceExpiry(
        in registry: SessionRegistry,
        at now: Date
    ) -> Date? {
        registry.sessionsByID.values
            .filter { record in
                guard record.isActive,
                      let lastActivityFinishedAt = record.lastActivityFinishedAt else {
                    return false
                }
                let expiry = lastActivityFinishedAt.addingTimeInterval(SessionRegistry.resumeProjectionGraceInterval)
                return now < expiry && registry.panelStatus(for: record.panelID, at: now)?.projection == .resuming
            }
            .map { record in
                record.lastActivityFinishedAt!.addingTimeInterval(SessionRegistry.resumeProjectionGraceInterval)
            }
            .min()
    }

    private func shouldPruneBackgroundActivity(
        sessionID: String,
        _ activity: SessionBackgroundActivity,
        at now: Date
    ) -> Bool {
        if activity.kind == .subagent,
           activity.processID == nil,
           codexStatusTrackingSourceBySessionID[sessionID] == .hooks {
            // Hook lifecycle is source-authoritative. A long-running subagent
            // may be quiet for hours, so only SubagentStop or session teardown
            // should remove it.
            return false
        }
        let maximumAge = activity.kind == .subagent && activity.processID == nil
            ? Self.maximumPidlessSubagentBackgroundActivityAge
            : maximumBackgroundActivityAge
        guard now.timeIntervalSince(activity.lastUpdatedAt) < maximumAge else {
            return true
        }
        if let processID = activity.processID {
            return Self.processIsRunning(processID) == false
        }
        return false
    }

    private static func processIsRunning(_ processID: Int32) -> Bool {
        guard processID > 0 else { return false }
        let result = Darwin.kill(pid_t(processID), 0)
        if result == 0 {
            return true
        }
        return errno != ESRCH
    }

    private func logWorkspaceStatusSnapshotChanges(
        previousRegistry: SessionRegistry,
        nextRegistry: SessionRegistry,
        reason: String,
        at now: Date
    ) {
        let workspaceIDs = Set(
            previousRegistry.sessionsByID.values.map(\.workspaceID) +
                nextRegistry.sessionsByID.values.map(\.workspaceID)
        )

        // One reader for each registry: this runs for every publish, and a
        // status report changes one workspace of many.
        let previousReader = SessionRegistry.WorkspaceStatusReader(previousRegistry)
        let nextReader = SessionRegistry.WorkspaceStatusReader(nextRegistry)
        for workspaceID in workspaceIDs.sorted(by: { $0.uuidString < $1.uuidString }) {
            let previousRows = workspaceStatusDiagnosticRows(
                previousReader.statuses(for: workspaceID, at: now)
            )
            let nextRows = workspaceStatusDiagnosticRows(
                nextReader.statuses(for: workspaceID, at: now)
            )
            guard previousRows != nextRows else { continue }

            ToasttyLog.debug(
                "Workspace sidebar session status snapshot changed",
                category: .state,
                metadata: [
                    "source": "session_runtime_store",
                    "reason": reason,
                    "workspace_id": workspaceID.uuidString,
                    "previous_count": String(previousRows.count),
                    "next_count": String(nextRows.count),
                    "previous_rows": workspaceStatusDiagnosticSummary(previousRows),
                    "next_rows": workspaceStatusDiagnosticSummary(nextRows),
                ]
            )
        }
    }

    private func workspaceStatusDiagnosticRows(
        _ statuses: [WorkspaceSessionStatus]
    ) -> [WorkspaceStatusDiagnosticRow] {
        statuses.map { status in
            WorkspaceStatusDiagnosticRow(
                sessionID: status.sessionID,
                panelID: status.panelID,
                agent: status.agent,
                statusKind: status.status.kind,
                projection: status.projection,
                isActive: status.isActive,
                isWorkspaceScoped: status.isWorkspaceScoped
            )
        }
    }

    private func workspaceStatusDiagnosticSummary(
        _ rows: [WorkspaceStatusDiagnosticRow],
        limit: Int = 12
    ) -> String {
        guard rows.isEmpty == false else { return "none" }

        let visibleRows = rows.prefix(limit).map(\.summary)
        let suffix = rows.count > limit ? ["+\(rows.count - limit)"] : []
        return (visibleRows + suffix).joined(separator: ",")
    }

    @discardableResult
    private func mutateScope(
        sessionID: String,
        reason: String,
        _ mutation: (inout SessionRegistry) -> Bool
    ) -> Bool {
        let previousScope = sessionRegistry.scope(ofSessionID: sessionID)
        var nextRegistry = sessionRegistry
        guard mutation(&nextRegistry) else {
            return false
        }
        let nextScope = nextRegistry.scope(ofSessionID: sessionID)
        ToasttyLog.info(
            "Updated managed session workspace scope",
            category: .terminal,
            metadata: [
                "session_id": sessionID,
                "reason": reason,
                "previous_scope": scopeMetadata(previousScope),
                "next_scope": scopeMetadata(nextScope),
            ]
        )
        publish(nextRegistry, reason: reason)
        synchronizePersistedResumeRecordScope(sessionID: sessionID, in: nextRegistry)
        return true
    }

    private func synchronizePersistedResumeRecordScope(sessionID: String, in registry: SessionRegistry) {
        guard let record = registry.activeSession(sessionID: sessionID) else { return }
        updatePersistedResumeRecordScope(
            panelID: record.panelID,
            scopedWorkspaceIDs: record.scopedWorkspaceIDs
        )
    }

    private func updatePersistedResumeRecordScope(
        panelID: UUID,
        scopedWorkspaceIDs: Set<UUID>?
    ) {
        guard let store,
              let selection = store.state.workspaceSelection(containingPanelID: panelID),
              case .terminal(let terminalState)? = selection.workspace.panelState(for: panelID),
              var resumeRecord = terminalState.resumeRecord,
              resumeRecord.scopedWorkspaceIDs != scopedWorkspaceIDs else {
            return
        }

        resumeRecord.scopedWorkspaceIDs = scopedWorkspaceIDs
        _ = store.send(.updateTerminalPanelResumeRecord(panelID: panelID, resumeRecord: resumeRecord))
    }

    private func clearPersistedResumeRecord(panelID: UUID) {
        guard let store,
              let selection = store.state.workspaceSelection(containingPanelID: panelID),
              case .terminal(let terminalState)? = selection.workspace.panelState(for: panelID),
              terminalState.resumeRecord != nil else {
            return
        }

        _ = store.send(.updateTerminalPanelResumeRecord(panelID: panelID, resumeRecord: nil))
    }

    private func scopeMetadata(_ scope: Set<UUID>?) -> String {
        guard let scope else { return "unrestricted" }
        if scope.isEmpty { return "own_workspace_only" }
        return scope
            .map(\.uuidString)
            .sorted()
            .joined(separator: ",")
    }

    private func updateSuppressedCodexVisibleErrorDetailIfNeeded(
        previousRecord: SessionRecord?,
        sessionID: String,
        nextStatus: SessionStatus
    ) {
        guard previousRecord?.agent == .codex else {
            suppressedCodexVisibleErrorDetailBySessionID.removeValue(forKey: sessionID)
            return
        }

        guard let previousStatus = previousRecord?.status else {
            suppressedCodexVisibleErrorDetailBySessionID.removeValue(forKey: sessionID)
            return
        }

        if nextStatus.kind == .error {
            suppressedCodexVisibleErrorDetailBySessionID.removeValue(forKey: sessionID)
            return
        }

        guard previousStatus.kind == .error,
              let previousDetail = normalizedNonEmpty(previousStatus.detail) else {
            return
        }

        suppressedCodexVisibleErrorDetailBySessionID[sessionID] = previousDetail
    }

    private func clearSuppressedCodexVisibleErrorDetail(sessionID: String) {
        suppressedCodexVisibleErrorDetailBySessionID.removeValue(forKey: sessionID)
    }

    private func isSuppressedCodexVisibleError(_ status: SessionStatus, sessionID: String) -> Bool {
        guard let detail = normalizedNonEmpty(status.detail),
              let suppressedDetail = suppressedCodexVisibleErrorDetailBySessionID[sessionID] else {
            return false
        }
        return detail == suppressedDetail
    }

    private func logSessionStop(
        _ record: SessionRecord,
        reason: ManagedSessionStopReason,
        at now: Date
    ) {
        let metadata = sessionStopMetadata(record: record, reason: reason, now: now)
        if reason.isAutomatic {
            ToasttyLog.info(
                "Stopped managed session",
                category: .terminal,
                metadata: metadata
            )
        } else {
            ToasttyLog.debug(
                "Stopped managed session",
                category: .terminal,
                metadata: metadata
            )
        }
    }

    private func sessionStopMetadata(
        record: SessionRecord,
        reason: ManagedSessionStopReason,
        now: Date
    ) -> [String: String] {
        var metadata: [String: String] = [
            "session_id": record.sessionID,
            "agent": record.agent.rawValue,
            "panel_id": record.panelID.uuidString,
            "window_id": record.windowID.uuidString,
            "workspace_id": record.workspaceID.uuidString,
            "status_kind": record.status?.kind.rawValue ?? "none",
            "reason": reason.code,
            "runtime_seconds": String(format: "%.3f", now.timeIntervalSince(record.startedAt)),
        ]

        if let status = record.status {
            if let summary = truncatedLogMetadataValue(status.summary, limit: 80) {
                metadata["last_status_summary"] = summary
            }
            if let detail = truncatedLogMetadataValue(status.detail, limit: 160) {
                metadata["last_status_detail"] = detail
            }
        }

        switch reason {
        case .explicit, .panelRemovedFromAppState, .replacedByNewSession:
            break
        case .ghosttyCommandFinished(let exitCode):
            metadata["exit_code"] = exitCode.map(String.init) ?? "none"
        case .idleAtPrompt:
            break
        }

        return metadata
    }

    private func sessionStatusTransitionMetadata(
        previousRecord: SessionRecord?,
        currentRecord: SessionRecord,
        status: SessionStatus,
        now: Date
    ) -> [String: String] {
        var metadata: [String: String] = [
            "session_id": currentRecord.sessionID,
            "agent": currentRecord.agent.rawValue,
            "panel_id": currentRecord.panelID.uuidString,
            "window_id": currentRecord.windowID.uuidString,
            "workspace_id": currentRecord.workspaceID.uuidString,
            "previous_status_kind": previousRecord?.status?.kind.rawValue ?? "none",
            "next_status_kind": status.kind.rawValue,
            "uses_status_notifications": currentRecord.usesSessionStatusNotifications ? "true" : "false",
            "updated_at_epoch_ms": String(Int(now.timeIntervalSince1970 * 1000)),
        ]

        if let summary = truncatedLogMetadataValue(status.summary, limit: 80) {
            metadata["next_status_summary"] = summary
        }
        if let detail = truncatedLogMetadataValue(status.detail, limit: 160) {
            metadata["next_status_detail"] = detail
        }

        return metadata
    }

    private func logCodexNotifyCompletionDecision(
        sessionID: String,
        record: SessionRecord?,
        state: CodexLegacyPolicySnapshot,
        completion: CodexNotifyCompletion,
        decision: String,
        reason: String
    ) {
        ToasttyLog.info(
            "Codex notify completion decision",
            category: .terminal,
            metadata: codexNotifyMetadata(
                sessionID: sessionID,
                record: record,
                state: state,
                completion: completion,
                additional: codexCompletionDecisionMetadata(
                    decision: decision,
                    reason: reason,
                    hasThreadID: completion.threadID != nil,
                    hasTurnID: completion.turnID != nil,
                    rootThreadKnown: state.rootThreadID != nil,
                    rootTurnKnown: state.rootTurnID != nil
                )
            )
        )
    }

    private func logIgnoredCodexHookCompletionIfNeeded(
        sessionID: String,
        record: SessionRecord?,
        state: CodexLegacyPolicySnapshot,
        event: CodexHookEvent,
        reason: String
    ) {
        guard event.isStop else {
            return
        }
        logCodexHookEventDecision(
            sessionID: sessionID,
            record: record,
            state: state,
            event: event,
            decision: "ignored",
            reason: reason
        )
    }

    private func logCodexHookEventDecision(
        sessionID: String,
        record: SessionRecord?,
        state: CodexLegacyPolicySnapshot,
        event: CodexHookEvent,
        decision: String,
        reason: String
    ) {
        ToasttyLog.info(
            event.isStop ? "Codex hook completion decision" : "Codex hook event decision",
            category: .terminal,
            metadata: codexHookMetadata(
                sessionID: sessionID,
                record: record,
                state: state,
                event: event,
                additional: codexCompletionDecisionMetadata(
                    decision: decision,
                    reason: reason,
                    hasThreadID: event.threadID != nil,
                    hasTurnID: event.turnID != nil,
                    rootThreadKnown: state.rootThreadID != nil,
                    rootTurnKnown: state.rootTurnID != nil
                )
            )
        )
    }

    private func logCodexSessionLogCompletionDecision(
        sessionID: String,
        record: SessionRecord?,
        state: CodexLegacyPolicySnapshot,
        threadID: String?,
        turnID: String?,
        decision: String,
        reason: String
    ) {
        ToasttyLog.info(
            "Codex session log completion decision",
            category: .terminal,
            metadata: codexSessionLogCompletionMetadata(
                sessionID: sessionID,
                record: record,
                state: state,
                threadID: threadID,
                turnID: turnID,
                additional: codexCompletionDecisionMetadata(
                    decision: decision,
                    reason: reason,
                    hasThreadID: threadID != nil,
                    hasTurnID: turnID != nil,
                    rootThreadKnown: state.rootThreadID != nil,
                    rootTurnKnown: state.rootTurnID != nil
                )
            )
        )
    }

    private func logCodexSessionLogApprovalDecision(
        sessionID: String,
        record: SessionRecord?,
        state: CodexLegacyPolicySnapshot,
        threadID: String?,
        turnID: String?,
        callID: String?,
        approvalID: String?,
        decision: String,
        reason: String
    ) {
        let event = CodexHookEvent(
            hookEventName: "PermissionRequest",
            callID: callID,
            approvalID: approvalID,
            threadID: threadID,
            turnID: turnID,
            promptFingerprint: nil,
            status: SessionStatus(kind: .needsApproval, summary: "Needs approval"),
            nativeSessionID: threadID,
            sessionFilePath: nil,
            cwd: nil
        )
        ToasttyLog.info(
            "Codex session log approval decision",
            category: .terminal,
            metadata: codexHookMetadata(
                sessionID: sessionID,
                record: record,
                state: state,
                event: event,
                additional: codexCompletionDecisionMetadata(
                    decision: decision,
                    reason: reason,
                    hasThreadID: threadID != nil,
                    hasTurnID: turnID != nil,
                    rootThreadKnown: state.rootThreadID != nil,
                    rootTurnKnown: state.rootTurnID != nil
                )
            )
        )
    }

    private func codexStatusTrackingSourceAllowsFallbackEvents(sessionID: String) -> Bool {
        guard let source = codexStatusTrackingSourceBySessionID[sessionID] else {
            return true
        }
        switch source {
        case .hooks:
            return false
        case .sessionLogFallback, .externallyReported:
            return true
        }
    }

    private func codexSessionUsesFixedStatusAuthority(sessionID: String) -> Bool {
        guard let source = codexStatusTrackingSourceBySessionID[sessionID] else {
            return false
        }
        switch source {
        case .hooks, .sessionLogFallback:
            return true
        case .externallyReported:
            return false
        }
    }

    private func codexStatusTrackingSourceMetadata(sessionID: String) -> String {
        codexStatusTrackingSourceBySessionID[sessionID]?.code ?? "unspecified"
    }

    @discardableResult
    private func applyCodexRootProgressObservation(
        sessionID: String,
        observation: CodexRootProgressObservation,
        codexHookEvent: CodexHookEvent? = nil,
        at now: Date
    ) -> Bool {
        guard let source = codexStatusTrackingSourceBySessionID[sessionID],
              let authority = codexRootProgressAuthority(for: source),
              let record = sessionRegistry.activeSession(sessionID: sessionID),
              record.agent == .codex,
              record.usesSessionStatusNotifications else {
            return false
        }

        let decision = CodexRootProgressEvaluator.evaluate(
            authority: authority,
            currentRegistryKind: codexRootProgressRegistryKind(for: record.status?.kind),
            observation: observation
        )
        let origin: StatusUpdateOrigin = switch observation {
        case .localInterrupt, .visibleTextWorking: .synthesized
        case .hookWorking, .sessionLogWorking, .sessionLogTurnAborted: .provider
        }
        switch decision {
        case .projectWorking(let summary, let detail):
            updateStatus(
                sessionID: sessionID,
                status: SessionStatus(kind: .working, summary: summary, detail: detail),
                origin: origin,
                isUIOnlyReadyCollapse: false,
                statusUpdateSource: Self.codexRootProgressLogSource(observation),
                codexHookEvent: codexHookEvent,
                at: now
            )
            return true

        case .projectIdle(let detail):
            updateStatus(
                sessionID: sessionID,
                status: SessionStatus(kind: .idle, summary: "Waiting", detail: detail),
                origin: origin,
                isUIOnlyReadyCollapse: false,
                statusUpdateSource: Self.codexRootProgressLogSource(observation),
                codexHookEvent: codexHookEvent,
                at: now
            )
            return true

        case .ignored:
            return false
        }
    }

    private func codexRootProgressAuthority(
        for source: CodexStatusTrackingSource
    ) -> CodexRootProgressAuthority? {
        switch source {
        case .hooks:
            return .hooks
        case .sessionLogFallback:
            return .sessionLogFallback
        case .externallyReported:
            return nil
        }
    }

    private func codexRootProgressRegistryKind(
        for kind: SessionStatusKind?
    ) -> CodexRootProgressRegistryKind {
        switch kind {
        case nil:
            return .none
        case .idle:
            return .idle
        case .working:
            return .working
        case .needsApproval:
            return .needsApproval
        case .ready:
            return .ready
        case .error:
            return .error
        }
    }

    private func codexSessionReconciliationRuntime(
        sessionID: String
    ) -> CodexSessionReconciliationRuntime {
        if let runtime = codexSessionReconciliationBySessionID[sessionID] {
            return runtime
        }
        let rootTurnAuthority: CodexRootTurnAuthority
        let approvalAuthority: CodexApprovalAuthority
        switch codexStatusTrackingSourceBySessionID[sessionID] {
        case .hooks:
            rootTurnAuthority = .hooks
            approvalAuthority = .hooks
        case .sessionLogFallback:
            rootTurnAuthority = .sessionLogFallback
            approvalAuthority = .sessionLogFallback
        case .externallyReported, nil:
            rootTurnAuthority = .externallyReported
            approvalAuthority = .externallyReported
        }
        return CodexSessionReconciliationRuntime(
            rootTurn: CodexRootTurnReconciler(authority: rootTurnAuthority),
            approval: CodexApprovalReconciler(authority: approvalAuthority)
        )
    }

    private func codexLegacyPolicySnapshot(
        sessionID: String
    ) -> CodexLegacyPolicySnapshot {
        guard let runtime = codexSessionReconciliationBySessionID[sessionID] else {
            return .empty
        }
        return runtime.legacyPolicySnapshot
    }

    private func codexLegacyPolicySnapshot(
        root: CodexRootTurnSnapshot,
        sessionID: String
    ) -> CodexLegacyPolicySnapshot {
        CodexLegacyPolicySnapshot(
            root: root,
            autoReviewedPermissionTurnIDs: codexSessionReconciliationBySessionID[sessionID]?
                .approval.snapshot.autoReviewedTurnIDs ?? []
        )
    }

    private func reduceCodexRootTurnObservation(
        sessionID: String,
        observation: CodexRootTurnObservation
    ) -> CodexRootTurnReduction {
        var runtime = codexSessionReconciliationRuntime(sessionID: sessionID)
        let reduction = runtime.rootTurn.reduce(observation)
        guard reduction.qualification == .proceed else {
            return reduction
        }
        if reduction.shouldResetApprovalHistory {
            runtime.approval.resetTurnHistory()
        }
        codexSessionReconciliationBySessionID[sessionID] = runtime
        return reduction
    }

    private func reduceCodexApproval(
        sessionID: String,
        request: CodexApprovalRequest,
        root: CodexRootTurnSnapshot
    ) -> CodexApprovalReduction {
        var runtime = codexSessionReconciliationRuntime(sessionID: sessionID)
        let reduction = runtime.approval.reduce(request, root: root)
        if reduction.didMutateHistory {
            codexSessionReconciliationBySessionID[sessionID] = runtime
        }
        return reduction
    }

    private func codexHookApprovalRequest(
        _ event: CodexHookEvent
    ) -> CodexApprovalRequest {
        CodexApprovalRequest(
            source: .hook,
            threadID: event.threadID,
            turnID: event.turnID,
            turnProvenance: .sourceObserved
        )
    }

    private func codexRootTurnHookKind(
        _ event: CodexHookEvent
    ) -> CodexRootTurnHookKind {
        if event.hookEventName == "SessionStart" {
            return .sessionStart(isClear: event.isClearSessionStart)
        }
        if event.isUserPromptSubmit {
            return .userPromptSubmit
        }
        if event.isStop {
            return .stop
        }
        return .other
    }

    private func codexHookRejectionReason(
        _ reason: CodexRootTurnReductionReason
    ) -> String {
        switch reason {
        case .incompatibleWithAuthority:
            return "status_source_session_log_fallback"
        case .threadMismatch:
            return "thread_mismatch"
        case .missingRootThread:
            return "missing_root_thread"
        case .turnMismatch:
            return "turn_mismatch"
        default:
            return "root_turn_\(String(describing: reason))"
        }
    }

    private func codexNotifyRejectionReason(
        _ reason: CodexRootTurnReductionReason
    ) -> String {
        switch reason {
        case .threadMismatch:
            return "thread_mismatch"
        case .missingRootInputFingerprint:
            return "missing_root_input_fingerprint"
        case .missingNotifyInputFingerprint:
            return "missing_notify_input_fingerprint"
        case .inputFingerprintMismatch:
            return "input_fingerprint_mismatch"
        case .incompatibleWithAuthority:
            return "status_source_hooks"
        default:
            return "root_turn_\(String(describing: reason))"
        }
    }

    private func codexApprovalReason(
        _ reason: CodexApprovalReason,
        source: CodexApprovalSource
    ) -> String {
        switch reason {
        case .incompatibleWithAuthority:
            switch source {
            case .hook:
                return "status_source_session_log_fallback"
            case .sessionLog:
                return "status_source_hooks"
            }
        case .missingRequestThread:
            return "missing_hook_thread"
        case .missingRootThread:
            return "missing_root_thread"
        case .threadMismatch:
            return "thread_mismatch"
        case .missingRequestTurn:
            return "missing_hook_turn"
        case .missingRootTurn:
            return "missing_root_turn"
        case .autoReviewedStaleTurn:
            return "auto_reviewed_stale_turn"
        case .autoReviewContextTurnMismatch:
            return "auto_review_context_turn_mismatch"
        case .turnMismatch:
            return "turn_mismatch"
        case .awaitingRootTurnContext:
            return "awaiting_root_turn_context"
        case .missingApprovalContext:
            return "missing_approval_context"
        case .unknownApprovalsReviewer:
            return "unknown_approvals_reviewer"
        case .missingHumanApprovalPolicy:
            return "missing_human_approval_policy"
        case .humanApproval:
            return "human_approval"
        case .autoReviewApproval:
            return "auto_review_approval"
        }
    }

    private func deferCodexHookApproval(
        sessionID: String,
        record: SessionRecord,
        state: CodexLegacyPolicySnapshot,
        event: CodexHookEvent,
        reason: String
    ) {
        let token = UUID()
        removePendingCodexHookApproval(sessionID: sessionID)
        pendingCodexHookApprovalBySessionID[sessionID] = PendingCodexHookApproval(
            event: event,
            token: token
        )
        logCodexHookEventDecision(
            sessionID: sessionID,
            record: record,
            state: state,
            event: event,
            decision: "deferred",
            reason: reason
        )

        let delay = codexHookApprovalDeferralNanoseconds
        pendingCodexHookApprovalTaskBySessionID[sessionID] = Task { [weak self] in
            if delay > 0 {
                try? await Task.sleep(nanoseconds: delay)
            }
            self?.expirePendingCodexHookApproval(sessionID: sessionID, token: token)
        }
    }

    private func expirePendingCodexHookApproval(sessionID: String, token: UUID) {
        guard let pending = pendingCodexHookApprovalBySessionID[sessionID],
              pending.token == token else {
            return
        }
        guard let record = sessionRegistry.sessionsByID[sessionID],
              let status = pending.event.status else {
            removePendingCodexHookApproval(sessionID: sessionID)
            return
        }

        var state = codexLegacyPolicySnapshot(sessionID: sessionID)
        let reduction = reduceCodexApproval(
            sessionID: sessionID,
            request: codexHookApprovalRequest(pending.event),
            root: state.root
        )
        state = codexLegacyPolicySnapshot(root: state.root, sessionID: sessionID)
        switch reduction.decision {
        case .suppress(let reason):
            removePendingCodexHookApproval(sessionID: sessionID)
            logCodexHookEventDecision(
                sessionID: sessionID,
                record: record,
                state: state,
                event: pending.event,
                decision: "suppressed",
                reason: codexApprovalReason(reason, source: .hook)
            )

        case .ignore(let reason):
            removePendingCodexHookApproval(sessionID: sessionID)
            logCodexHookEventDecision(
                sessionID: sessionID,
                record: record,
                state: state,
                event: pending.event,
                decision: "ignored",
                reason: codexApprovalReason(reason, source: .hook)
            )

        case .accept(let reason):
            removePendingCodexHookApproval(sessionID: sessionID)
            logCodexHookEventDecision(
                sessionID: sessionID,
                record: record,
                state: state,
                event: pending.event,
                decision: "accepted",
                reason: codexApprovalReason(reason, source: .hook)
            )
            updateStatus(sessionID: sessionID, status: status, at: Date())

        case .deferForContext(let reason):
            // PermissionRequest runs before Codex routes the request to its
            // reviewer. Elapsed time does not prove that a person must answer.
            // Retain the request so later context can accept or suppress it.
            pendingCodexHookApprovalTaskBySessionID.removeValue(forKey: sessionID)
            logCodexHookEventDecision(
                sessionID: sessionID,
                record: record,
                state: state,
                event: pending.event,
                decision: "deferred",
                reason: "context_timeout_\(codexApprovalReason(reason, source: .hook))"
            )
        }
    }

    private func resolvePendingCodexHookApprovalIfPossible(
        sessionID: String,
        record: SessionRecord,
        state: CodexLegacyPolicySnapshot,
        reasonPrefix: String
    ) {
        guard let pending = pendingCodexHookApprovalBySessionID[sessionID],
              let status = pending.event.status else {
            return
        }

        var state = state
        let reduction = reduceCodexApproval(
            sessionID: sessionID,
            request: codexHookApprovalRequest(pending.event),
            root: state.root
        )
        state = codexLegacyPolicySnapshot(root: state.root, sessionID: sessionID)
        switch reduction.decision {
        case .deferForContext:
            return

        case .suppress(let reason):
            removePendingCodexHookApproval(sessionID: sessionID)
            logCodexHookEventDecision(
                sessionID: sessionID,
                record: record,
                state: state,
                event: pending.event,
                decision: "suppressed",
                reason: codexApprovalReason(reason, source: .hook)
            )

        case .ignore(let reason):
            removePendingCodexHookApproval(sessionID: sessionID)
            logCodexHookEventDecision(
                sessionID: sessionID,
                record: record,
                state: state,
                event: pending.event,
                decision: "ignored",
                reason: "\(reasonPrefix)_\(codexApprovalReason(reason, source: .hook))"
            )

        case .accept(let reason):
            removePendingCodexHookApproval(sessionID: sessionID)
            logCodexHookEventDecision(
                sessionID: sessionID,
                record: record,
                state: state,
                event: pending.event,
                decision: "accepted",
                reason: "\(reasonPrefix)_\(codexApprovalReason(reason, source: .hook))"
            )
            updateStatus(sessionID: sessionID, status: status, at: Date())
        }
    }

    private func removePendingCodexHookApprovalIfSuperseded(
        sessionID: String,
        record: SessionRecord,
        state: CodexLegacyPolicySnapshot,
        event: CodexHookEvent,
        status: SessionStatus
    ) {
        guard let pending = pendingCodexHookApprovalBySessionID[sessionID],
              CodexApprovalSupersession.shouldSupersede(
                  pending: CodexApprovalCorrelation(
                      threadID: pending.event.threadID,
                      turnID: pending.event.turnID
                  ),
                  incoming: CodexApprovalCorrelation(
                      threadID: event.threadID,
                      turnID: event.turnID
                  )
              ) else {
            return
        }
        removePendingCodexHookApproval(sessionID: sessionID)
        logCodexHookEventDecision(
            sessionID: sessionID,
            record: record,
            state: state,
            event: pending.event,
            decision: "ignored",
            reason: "superseded_by_\(status.kind.rawValue)"
        )
    }

    private func removePendingCodexHookApproval(sessionID: String) {
        pendingCodexHookApprovalBySessionID.removeValue(forKey: sessionID)
        pendingCodexHookApprovalTaskBySessionID.removeValue(forKey: sessionID)?.cancel()
    }

    private func removeAllPendingCodexHookApprovals() {
        pendingCodexHookApprovalBySessionID.removeAll()
        for task in pendingCodexHookApprovalTaskBySessionID.values {
            task.cancel()
        }
        pendingCodexHookApprovalTaskBySessionID.removeAll()
    }

    private func codexHookCompletionAcceptedReason(
        event: CodexHookEvent,
        state: CodexLegacyPolicySnapshot
    ) -> String {
        if let threadID = event.threadID,
           let rootThreadID = state.rootThreadID,
           threadID == rootThreadID {
            return "thread_match"
        }
        if event.threadID == nil,
           let turnID = event.turnID,
           let rootTurnID = state.rootTurnID,
           turnID == rootTurnID {
            return "turn_match"
        }
        if event.threadID == nil,
           event.turnID == nil {
            return "unidentified_legacy_stop"
        }
        if event.threadID != nil,
           state.rootThreadID == nil,
           event.canLatchRootHookThread == false {
            return "matching_root_turn_without_latched_thread"
        }
        return "status_accepted"
    }

    private func codexCompletionDecisionMetadata(
        decision: String,
        reason: String,
        hasThreadID: Bool,
        hasTurnID: Bool,
        rootThreadKnown: Bool,
        rootTurnKnown: Bool
    ) -> [String: String] {
        [
            "decision": decision,
            "decision_reason": reason,
            "reason": reason,
            "has_thread_id": boolMetadata(hasThreadID),
            "has_turn_id": boolMetadata(hasTurnID),
            "root_thread_known": boolMetadata(rootThreadKnown),
            "root_turn_known": boolMetadata(rootTurnKnown),
        ]
    }

    private func codexHookMetadata(
        sessionID: String,
        record: SessionRecord?,
        state: CodexLegacyPolicySnapshot,
        event: CodexHookEvent,
        additional: [String: String] = [:]
    ) -> [String: String] {
        var metadata: [String: String] = [
            "session_id": sessionID,
            "agent": record?.agent.rawValue ?? "none",
            "panel_id": record?.panelID.uuidString ?? "none",
            "window_id": record?.windowID.uuidString ?? "none",
            "workspace_id": record?.workspaceID.uuidString ?? "none",
            "completion_source": "codex-hooks",
            "status_tracking_source": codexStatusTrackingSourceMetadata(sessionID: sessionID),
            "event_name": event.hookEventName,
            "hook_event_name": event.hookEventName,
            "hook_source": event.source ?? "none",
            "previous_status_kind": record?.status?.kind.rawValue ?? "none",
            "root_thread_id": state.rootThreadID ?? "none",
            "root_turn_id": state.rootTurnID ?? "none",
            "root_turn_input_fingerprint": truncatedFingerprint(state.rootTurnInputFingerprint),
            "root_turn_awaiting_session_log_context": boolMetadata(state.rootTurnAwaitingSessionLogContext),
            "auto_reviewed_permission_turn_count": "\(state.autoReviewedPermissionTurnIDs.count)",
            "hook_turn_was_auto_reviewed": boolMetadata(event.turnID.map {
                state.autoReviewedPermissionTurnIDs.contains($0)
            } ?? false),
            "approval_context_known": boolMetadata(state.approvalContextKnown),
            "approval_policy": state.approvalPolicy.metadataValue,
            "approvals_reviewer": state.approvalsReviewer.metadataValue,
            "hook_thread_id": event.threadID ?? "none",
            "hook_turn_id": event.turnID ?? "none",
            "hook_permission_mode": event.permissionMode ?? "none",
            "hook_tool_use_id": event.toolUseID ?? "none",
            "hook_call_id": event.callID ?? "none",
            "hook_approval_id": event.approvalID ?? "none",
            "has_thread_id": boolMetadata(event.threadID != nil),
            "has_turn_id": boolMetadata(event.turnID != nil),
            "root_thread_known": boolMetadata(state.rootThreadID != nil),
            "root_turn_known": boolMetadata(state.rootTurnID != nil),
            "pending_input_fingerprint": truncatedFingerprint(state.pendingRootInputFingerprint),
            "pending_root_approval_context_known": boolMetadata(state.pendingRootApprovalContext != nil),
            "pending_root_approval_policy": state.pendingRootApprovalContext?.approvalPolicy.metadataValue ?? "none",
            "pending_root_approvals_reviewer": state.pendingRootApprovalContext?.approvalsReviewer.metadataValue ?? "none",
            "active_turn_approval_context_known": boolMetadata(state.activeTurnApprovalContext != nil),
            "active_turn_approval_policy": state.activeTurnApprovalContext?.approvalPolicy.metadataValue ?? "none",
            "active_turn_approvals_reviewer": state.activeTurnApprovalContext?.approvalsReviewer.metadataValue ?? "none",
            "hook_input_fingerprint": truncatedFingerprint(event.promptFingerprint),
        ]

        if let status = event.status {
            metadata["hook_status_kind"] = status.kind.rawValue
        }

        for (key, value) in additional {
            metadata[key] = value
        }

        return metadata
    }

    private func codexSessionLogCompletionMetadata(
        sessionID: String,
        record: SessionRecord?,
        state: CodexLegacyPolicySnapshot,
        threadID: String?,
        turnID: String?,
        additional: [String: String] = [:]
    ) -> [String: String] {
        var metadata: [String: String] = [
            "session_id": sessionID,
            "agent": record?.agent.rawValue ?? "none",
            "panel_id": record?.panelID.uuidString ?? "none",
            "window_id": record?.windowID.uuidString ?? "none",
            "workspace_id": record?.workspaceID.uuidString ?? "none",
            "completion_source": "codex-session-log",
            "status_tracking_source": codexStatusTrackingSourceMetadata(sessionID: sessionID),
            "event_name": "task_complete",
            "previous_status_kind": record?.status?.kind.rawValue ?? "none",
            "root_thread_id": state.rootThreadID ?? "none",
            "root_turn_id": state.rootTurnID ?? "none",
            "root_turn_input_fingerprint": truncatedFingerprint(state.rootTurnInputFingerprint),
            "root_turn_awaiting_session_log_context": boolMetadata(state.rootTurnAwaitingSessionLogContext),
            "approval_context_known": boolMetadata(state.approvalContextKnown),
            "approval_policy": state.approvalPolicy.metadataValue,
            "approvals_reviewer": state.approvalsReviewer.metadataValue,
            "session_log_thread_id": threadID ?? "none",
            "session_log_turn_id": turnID ?? "none",
            "has_thread_id": boolMetadata(threadID != nil),
            "has_turn_id": boolMetadata(turnID != nil),
            "root_thread_known": boolMetadata(state.rootThreadID != nil),
            "root_turn_known": boolMetadata(state.rootTurnID != nil),
            "pending_input_fingerprint": truncatedFingerprint(state.pendingRootInputFingerprint),
            "pending_root_approval_context_known": boolMetadata(state.pendingRootApprovalContext != nil),
            "pending_root_approval_policy": state.pendingRootApprovalContext?.approvalPolicy.metadataValue ?? "none",
            "pending_root_approvals_reviewer": state.pendingRootApprovalContext?.approvalsReviewer.metadataValue ?? "none",
            "active_turn_approval_context_known": boolMetadata(state.activeTurnApprovalContext != nil),
            "active_turn_approval_policy": state.activeTurnApprovalContext?.approvalPolicy.metadataValue ?? "none",
            "active_turn_approvals_reviewer": state.activeTurnApprovalContext?.approvalsReviewer.metadataValue ?? "none",
        ]

        for (key, value) in additional {
            metadata[key] = value
        }

        return metadata
    }

    private func codexNotifyMetadata(
        sessionID: String,
        record: SessionRecord?,
        state: CodexLegacyPolicySnapshot,
        completion: CodexNotifyCompletion? = nil,
        additional: [String: String] = [:]
    ) -> [String: String] {
        var metadata: [String: String] = [
            "session_id": sessionID,
            "agent": record?.agent.rawValue ?? "none",
            "panel_id": record?.panelID.uuidString ?? "none",
            "window_id": record?.windowID.uuidString ?? "none",
            "workspace_id": record?.workspaceID.uuidString ?? "none",
            "completion_source": "codex-notify",
            "status_tracking_source": codexStatusTrackingSourceMetadata(sessionID: sessionID),
            "event_name": "notify_completion",
            "previous_status_kind": record?.status?.kind.rawValue ?? "none",
            "root_thread_id": state.rootThreadID ?? "none",
            "root_turn_id": state.rootTurnID ?? "none",
            "root_turn_input_fingerprint": truncatedFingerprint(state.rootTurnInputFingerprint),
            "root_turn_awaiting_session_log_context": boolMetadata(state.rootTurnAwaitingSessionLogContext),
            "approval_context_known": boolMetadata(state.approvalContextKnown),
            "approval_policy": state.approvalPolicy.metadataValue,
            "approvals_reviewer": state.approvalsReviewer.metadataValue,
            "root_thread_known": boolMetadata(state.rootThreadID != nil),
            "root_turn_known": boolMetadata(state.rootTurnID != nil),
            "pending_input_fingerprint": truncatedFingerprint(state.pendingRootInputFingerprint),
            "pending_root_approval_context_known": boolMetadata(state.pendingRootApprovalContext != nil),
            "pending_root_approval_policy": state.pendingRootApprovalContext?.approvalPolicy.metadataValue ?? "none",
            "pending_root_approvals_reviewer": state.pendingRootApprovalContext?.approvalsReviewer.metadataValue ?? "none",
            "active_turn_approval_context_known": boolMetadata(state.activeTurnApprovalContext != nil),
            "active_turn_approval_policy": state.activeTurnApprovalContext?.approvalPolicy.metadataValue ?? "none",
            "active_turn_approvals_reviewer": state.activeTurnApprovalContext?.approvalsReviewer.metadataValue ?? "none",
        ]

        if let completion {
            metadata["notify_type"] = completion.notificationType
            metadata["notify_thread_id"] = completion.threadID ?? "none"
            metadata["notify_turn_id"] = completion.turnID ?? "none"
            metadata["has_thread_id"] = boolMetadata(completion.threadID != nil)
            metadata["has_turn_id"] = boolMetadata(completion.turnID != nil)
            metadata["notify_input_fingerprint"] = truncatedFingerprint(completion.lastInputMessageFingerprint)
            metadata["notify_input_message_count"] = String(completion.inputMessageCount)
        }

        for (key, value) in additional {
            metadata[key] = value
        }

        return metadata
    }

    private func boolMetadata(_ value: Bool) -> String {
        value ? "true" : "false"
    }

    private func truncatedFingerprint(_ fingerprint: String?) -> String {
        guard let fingerprint, fingerprint.isEmpty == false else {
            return "none"
        }
        return String(fingerprint.prefix(16))
    }

    private func backgroundActivityMetadata(
        sessionID: String,
        activityID: String? = nil,
        activity: SessionBackgroundActivity?,
        phase: SessionBackgroundActivityPhase
    ) -> [String: String] {
        let record = sessionRegistry.sessionsByID[sessionID]
        return [
            "session_id": sessionID,
            "agent": record?.agent.rawValue ?? "none",
            "panel_id": record?.panelID.uuidString ?? "none",
            "workspace_id": record?.workspaceID.uuidString ?? "none",
            "phase": phase.rawValue,
            "activity_id": activity?.id ?? activityID ?? "none",
            "activity_kind": activity?.kind.rawValue ?? "none",
            "display_name": activity?.displayName ?? "none",
            "has_command": boolMetadata(activity?.command != nil),
            "process_id": activity?.processID.map(String.init) ?? "none",
        ]
    }

    private func sessionStartMetadata(
        sessionID: String,
        agent: AgentKind,
        panelID: UUID,
        windowID: UUID,
        workspaceID: UUID,
        parentSessionID: String?,
        usesSessionStatusNotifications: Bool,
        displayTitleOverride: String?,
        scopedWorkspaceIDs: Set<UUID>?
    ) -> [String: String] {
        var metadata = [
            "session_id": sessionID,
            "agent": agent.rawValue,
            "panel_id": panelID.uuidString,
            "window_id": windowID.uuidString,
            "workspace_id": workspaceID.uuidString,
            "parent_session_id": parentSessionID ?? "none",
            "uses_status_notifications": usesSessionStatusNotifications ? "true" : "false",
            "workspace_scope": scopeMetadata(scopedWorkspaceIDs),
        ]
        if let displayTitleOverride = truncatedLogMetadataValue(displayTitleOverride, limit: 80) {
            metadata["display_title_override"] = displayTitleOverride
        }
        return metadata
    }

    private func clearLaterFlagForMeaningfulSessionAdvanceIfNeeded(
        previousRecord: SessionRecord?,
        sessionID: String,
        nextStatus: SessionStatus,
        registry: inout SessionRegistry
    ) {
        guard previousRecord?.isFlaggedForLater == true else {
            return
        }
        guard shouldClearLaterFlag(
            previousKind: previousRecord?.status?.kind,
            nextKind: nextStatus.kind
        ) else {
            return
        }
        registry.setLaterFlag(sessionID: sessionID, isFlagged: false)
    }

    private func handleActionableStatusTransitionIfNeeded(
        previousRecord: SessionRecord?,
        previousProjectedStatus: SessionStatus?,
        sessionID: String,
        status: SessionStatus
    ) {
        guard let store else { return }
        guard isActionableStatusKind(status.kind) else {
            return
        }
        let previousEffectiveKind = previousProjectedStatus?.kind ?? previousRecord?.status?.kind
        guard previousEffectiveKind != status.kind else {
            return
        }
        guard let currentRecord = sessionRegistry.sessionsByID[sessionID],
              currentRecord.isActive else {
            return
        }
        guard !isActionableStatusTransitionSuppressed(for: currentRecord, state: store.state),
              !isQuietCoordinatorTurnEnd(currentRecord, kind: status.kind) else {
            return
        }

        _ = store.send(
            .recordDesktopNotification(
                workspaceID: currentRecord.workspaceID,
                panelID: currentRecord.panelID,
                sessionID: sessionID
            )
        )

        guard currentRecord.usesSessionStatusNotifications else {
            return
        }

        let notificationContext = desktopNotificationContext(for: currentRecord, state: store.state)
        let title = notificationTitle(for: currentRecord, status: status)
        let body = notificationBody(for: currentRecord, status: status)
        let workspaceID = currentRecord.workspaceID
        let panelID = currentRecord.panelID
        Task {
            await sendSessionStatusNotification(
                title,
                body,
                workspaceID,
                panelID,
                notificationContext
            )
        }
    }

    /// Keep provenance only while every unread notice belongs to one session.
    /// Unknown/restored or mixed unread is deliberately ineligible for retirement.
    private func trackSessionUnreadNotice(action: AppAction, previousState: AppState, nextState: AppState) {
        guard let store else { return }
        exclusiveSessionUnreadByPanelID = exclusiveSessionUnreadByPanelID.filter { panelID, notice in
            notice.stateReplacementGeneration == store.stateReplacementGeneration
                && panelIsUnread(panelID: panelID, in: previousState.workspacesByID[notice.workspaceID])
                && panelIsUnread(panelID: panelID, in: nextState.workspacesByID[notice.workspaceID])
        }
        guard case .recordDesktopNotification(let workspaceID, let panelID?, let sessionID) = action else { return }
        let previousNotice = exclusiveSessionUnreadByPanelID[panelID]
        guard let sessionID,
              panelIsUnread(panelID: panelID, in: nextState.workspacesByID[workspaceID]),
              !panelIsUnread(panelID: panelID, in: previousState.workspacesByID[workspaceID])
                || (previousNotice?.sessionID == sessionID && previousNotice?.workspaceID == workspaceID) else {
            exclusiveSessionUnreadByPanelID.removeValue(forKey: panelID)
            return
        }
        exclusiveSessionUnreadByPanelID[panelID] = SessionUnreadNotice(
            sessionID: sessionID,
            workspaceID: workspaceID,
            stateReplacementGeneration: store.stateReplacementGeneration
        )
    }

    /// Called during synchronous teardown only after a delivered self-exit
    /// has a confirmed exit code of zero. Keep unread state and badges intact.
    func retireUnreadFromNavigationAfterSelfExit(sessionID: String, panelID: UUID) {
        guard let notice = exclusiveSessionUnreadByPanelID[panelID], notice.sessionID == sessionID,
              sessionRegistry.sessionsByID[sessionID]?.status?.kind == .ready else { return }
        exclusiveSessionUnreadByPanelID[panelID]?.retiredFromNavigation = true
        ToasttyLog.info(
            "Retired completion from navigation after self-exit",
            category: .terminal,
            metadata: ["session_id": sessionID, "panel_id": panelID.uuidString]
        )
    }

    func skipsUnreadForNextActive(panelID: UUID, workspaceID: UUID) -> Bool {
        guard let store, let notice = exclusiveSessionUnreadByPanelID[panelID],
              notice.retiredFromNavigation, notice.workspaceID == workspaceID,
              notice.stateReplacementGeneration == store.stateReplacementGeneration,
              let record = sessionRegistry.sessionsByID[notice.sessionID],
              !record.isActive, record.status?.kind == .ready,
              record.panelID == panelID, record.workspaceID == workspaceID,
              sessionRegistry.activeSession(for: panelID) == nil else { return false }
        return true
    }

    private func collapseReadyStatusAfterReadIfNeeded(
        action: AppAction,
        previousState: AppState,
        nextState: AppState,
        now: Date = Date()
    ) {
        guard let readContext = readTransitionContext(
            for: action,
            previousState: previousState,
            nextState: nextState
        ),
        let record = sessionRegistry.activeSession(for: readContext.panelID),
        record.workspaceID == readContext.workspaceID,
        let status = record.status else {
            return
        }

        if record.agent == .processWatch,
           status.kind == .ready || status.kind == .error {
            stopSession(sessionID: record.sessionID, at: now)
            return
        }

        guard status.kind == .ready else {
            return
        }

        updateStatus(
            sessionID: record.sessionID,
            status: collapsedReadyStatus(from: status),
            origin: .synthesized,
            isUIOnlyReadyCollapse: true,
            statusUpdateSource: "ui_ready_collapse",
            codexHookEvent: nil,
            at: now
        )
    }

    private func readTransitionContext(
        for action: AppAction,
        previousState: AppState,
        nextState: AppState
    ) -> (workspaceID: UUID, panelID: UUID)? {
        let workspaceID: UUID
        let panelID: UUID
        switch action {
        case .focusPanel(let readWorkspaceID, let readPanelID):
            workspaceID = readWorkspaceID
            panelID = readPanelID
        case .markPanelNotificationsRead(let readWorkspaceID, let readPanelID):
            workspaceID = readWorkspaceID
            panelID = readPanelID
        default:
            return nil
        }

        guard panelIsUnread(
            panelID: panelID,
            in: previousState.workspacesByID[workspaceID]
        ),
        !panelIsUnread(
            panelID: panelID,
            in: nextState.workspacesByID[workspaceID]
        ) else {
            return nil
        }

        return (workspaceID, panelID)
    }

    private func clearUnreadForManagedSessionIfNeeded(
        previousRecord: SessionRecord?,
        sessionID: String,
        status: SessionStatus
    ) {
        guard status.kind == .working else {
            return
        }
        guard let store,
              let currentRecord = sessionRegistry.sessionsByID[sessionID] else {
            return
        }
        let workspace = store.state.workspacesByID[currentRecord.workspaceID]
        let wasUnread = panelIsUnread(panelID: currentRecord.panelID, in: workspace)
        let applicationActive = isApplicationActive()
        let panelFocused = isPanelCurrentlyFocused(currentRecord.panelID, state: store.state)
        var cleanupReason = "previous_status_not_actionable"
        var cleanupOutcome = "skipped"
        defer {
            // Capture decisions only at the start of work with an unread panel,
            // rather than logging every progress update during the turn.
            if previousRecord?.status?.kind != .working, wasUnread {
                ToasttyLog.info(
                    "Managed session unread cleanup decision",
                    category: .terminal,
                    metadata: [
                        "session_id": sessionID,
                        "panel_id": currentRecord.panelID.uuidString,
                        "workspace_id": currentRecord.workspaceID.uuidString,
                        "session_tab_id": workspace?.tabID(containingPanelID: currentRecord.panelID)?.uuidString ?? "none",
                        "selected_tab_id": workspace?.selectedTabID?.uuidString ?? "none",
                        "previous_status_kind": previousRecord?.status?.kind.rawValue ?? "none",
                        "next_status_kind": status.kind.rawValue,
                        "panel_unread_before": boolMetadata(wasUnread),
                        "selected_tab_contains_unread_panel": boolMetadata(workspace?.unreadPanelIDs.contains(currentRecord.panelID) == true),
                        "panel_unread_after": boolMetadata(panelIsUnread(
                            panelID: currentRecord.panelID,
                            in: store.state.workspacesByID[currentRecord.workspaceID]
                        )),
                        "application_active": boolMetadata(applicationActive),
                        "panel_focused": boolMetadata(panelFocused),
                        "outcome": cleanupOutcome,
                        "reason": cleanupReason,
                    ]
                )
            }
        }
        guard let previousKind = previousRecord?.status?.kind,
              isActionableStatusKind(previousKind) else {
            return
        }
        guard currentRecord.isActive else {
            cleanupReason = "session_inactive"
            return
        }
        guard currentRecord.usesSessionStatusNotifications else {
            cleanupReason = "status_notifications_disabled"
            return
        }
        guard applicationActive || !panelFocused else {
            cleanupReason = "focused_panel_in_inactive_app"
            return
        }
        guard store.state.workspacesByID[currentRecord.workspaceID]?.unreadPanelIDs.contains(currentRecord.panelID) == true else {
            cleanupReason = "panel_not_unread_in_selected_tab"
            return
        }

        // `unreadPanelIDs` currently coalesces session-status and generic
        // terminal notification unread. Only auto-clear the managed-session
        // path, where session status is already the authoritative signal.
        _ = store.send(
            .markPanelNotificationsRead(
                workspaceID: currentRecord.workspaceID,
                panelID: currentRecord.panelID
            )
        )
        cleanupOutcome = panelIsUnread(
            panelID: currentRecord.panelID,
            in: store.state.workspacesByID[currentRecord.workspaceID]
        ) ? "retained" : "cleared"
        cleanupReason = "mark_panel_notifications_read"
    }

    private func isPanelCurrentlyFocused(_ panelID: UUID, state: AppState) -> Bool {
        // A workspace under the Tasks view or a preview is selected but not
        // seen.
        guard let selection = state.selectedWorkspaceSelection(),
              selection.window.workspaceIsCovered == false else {
            return false
        }
        guard selection.workspace.focusedPanelID == panelID else {
            return false
        }
        return selection.workspace.layoutTree.slotContaining(panelID: panelID) != nil
    }

    private func isActionableStatusTransitionSuppressed(
        for record: SessionRecord,
        state: AppState
    ) -> Bool {
        isApplicationActive() && isPanelCurrentlyFocused(record.panelID, state: state)
    }

    /// The coordinator's agent ends a wake turn that it marked quiet
    /// (`coordinator wake --quiet`): nothing needs the user, so the end of
    /// the turn marks nothing unread and sends no notification. A question
    /// or an error in that turn still does.
    private func isQuietCoordinatorTurnEnd(_ record: SessionRecord, kind: SessionStatusKind) -> Bool {
        kind == .ready && isQuietTurnEnd?(record.sessionID) == true
    }

    private func normalizedStatusForStorage(
        requestedStatus: SessionStatus,
        previousRecord: SessionRecord?,
        state: AppState?
    ) -> SessionStatus {
        guard requestedStatus.kind == .ready,
              let previousRecord,
              let state,
              isActionableStatusTransitionSuppressed(for: previousRecord, state: state)
                || isQuietCoordinatorTurnEnd(previousRecord, kind: requestedStatus.kind) else {
            return requestedStatus
        }

        return collapsedReadyStatus(from: requestedStatus)
    }

    private func isActionableStatusKind(_ kind: SessionStatusKind) -> Bool {
        kind == .needsApproval || kind == .ready || kind == .error
    }

    /// A turn that starts from rest: working or waiting on approval after
    /// being idle, ready, errored, or new. Approval inside a turn and the
    /// ready at its end do not count, so the turn that marks a workspace done
    /// (the merge skill's `task merge`, which runs while the agent works)
    /// does not reopen it.
    static func statusStartsNewWork(previousKind: SessionStatusKind?, nextKind: SessionStatusKind) -> Bool {
        func isBusy(_ kind: SessionStatusKind?) -> Bool {
            kind == .working || kind == .needsApproval
        }
        return isBusy(nextKind) && isBusy(previousKind) == false
    }

    /// Whether a turn that starts from rest follows new input, and so is new
    /// work for a workspace marked done. An agent also starts turns of its
    /// own after one ends, such as when a background command it started
    /// finishes, or a monitor or scheduled wake-up fires. Those continue the
    /// work that was accepted: after a merge, the merge skill's deploy step
    /// runs in them. New input is input that reached the agent's panel after
    /// its previous turn ended, typed, pasted, or sent by Toastty or a
    /// remote client, or prompt input during that turn, which the
    /// agent may have queued for its next one. A session with no previous
    /// turn in this run counts as new work, as before.
    ///
    /// Remote Access types phone messages and in-app sends such as steers
    /// without noting local input. `lastRemotePromptInputAt` is when it last
    /// typed one into the prompt; it counts as prompt input. A stop, a
    /// refused send and a message still in the queue do not set it.
    static func turnStartFollowsNewInput(
        previousTurnEndedAt: Date?,
        previousTurnDuration: TimeInterval?,
        lastLocalInputAt: Date?,
        lastPromptInputAt: Date?,
        lastRemotePromptInputAt: Date? = nil
    ) -> Bool {
        guard let previousTurnEndedAt else { return true }
        if let lastLocalInputAt, lastLocalInputAt > previousTurnEndedAt {
            return true
        }
        let previousTurnStartedAt = previousTurnEndedAt.addingTimeInterval(-(previousTurnDuration ?? 0))
        for promptInputAt in [lastPromptInputAt, lastRemotePromptInputAt].compactMap({ $0 })
        where promptInputAt > previousTurnStartedAt {
            return true
        }
        return false
    }

    /// A workspace marked done reopens when an agent in it starts new work,
    /// so a merged task that picks up more work stops reading as finished.
    /// A turn counts as new work only after new input
    /// (`turnStartFollowsNewInput`).
    /// While a merge waits for checks, the mark is the user's acceptance of
    /// one commit, and the merge script checks that commit and its target
    /// branch on each run. A turn alone changes neither, so the mark stays.
    private func reopenDoneWorkspaceIfNeeded(workspaceID: UUID, sessionID: String, trigger: String) {
        guard let store, store.state.workspacesByID[workspaceID]?.doneAt != nil else { return }
        if case .awaitingChecks? = workspaceMergeRequests[workspaceID]?.phase {
            ToasttyLog.info(
                "Kept workspace done mark for a merge waiting for checks",
                category: .terminal,
                metadata: [
                    "workspace_id": workspaceID.uuidString,
                    "session_id": sessionID,
                    "trigger": trigger,
                ]
            )
            return
        }
        guard store.send(.setWorkspaceDone(workspaceID: workspaceID, doneAt: nil)) else { return }
        ToasttyLog.info(
            "Cleared workspace done mark for new work",
            category: .terminal,
            metadata: [
                "workspace_id": workspaceID.uuidString,
                "session_id": sessionID,
                "trigger": trigger,
            ]
        )
    }

    func setWorkspaceMergeRequests(_ requests: [UUID: WorkspaceMergeRequest]) {
        if workspaceMergeRequests != requests {
            workspaceMergeRequests = requests
        }
    }

    private func shouldClearLaterFlag(
        previousKind: SessionStatusKind?,
        nextKind: SessionStatusKind
    ) -> Bool {
        if previousKind != .working && nextKind == .working {
            return true
        }
        if previousKind != nextKind && isActionableStatusKind(nextKind) {
            return true
        }
        return false
    }

    private func panelIsUnread(panelID: UUID, in workspace: WorkspaceState?) -> Bool {
        guard let workspace,
              let tabID = workspace.tabID(containingPanelID: panelID) else {
            return false
        }
        return workspace.tab(id: tabID)?.unreadPanelIDs.contains(panelID) == true
    }

    private func collapsedReadyStatus(from status: SessionStatus) -> SessionStatus {
        SessionStatus(
            kind: .idle,
            summary: Self.readyCollapsedIdleStatus.summary,
            detail: normalizedNonEmpty(status.detail)
        )
    }

    private static let readyCollapsedIdleStatus = SessionStatus(
        kind: .idle,
        summary: "Waiting",
        detail: nil
    )

    private static let interruptedIdleStatus = SessionStatus(
        kind: .idle,
        summary: "Waiting",
        detail: "Ready for prompt"
    )

    private static let processWatchWorkingStatus = SessionStatus(
        kind: .working,
        summary: "Working",
        detail: "Running"
    )

    private func notificationTitle(for record: SessionRecord, status: SessionStatus) -> String {
        if record.agent == .processWatch {
            switch status.kind {
            case .ready:
                return "Command finished"
            case .error:
                return "Command failed"
            case .needsApproval:
                return "Command needs approval"
            case .idle, .working:
                return record.displayTitleOverride ?? record.agent.displayName
            }
        }

        switch status.kind {
        case .needsApproval:
            return "\(record.agent.displayName) needs approval"
        case .ready:
            return "\(record.agent.displayName) is ready"
        case .error:
            return "\(record.agent.displayName) hit an error"
        case .idle, .working:
            return record.agent.displayName
        }
    }

    private func notificationBody(for record: SessionRecord, status: SessionStatus) -> String {
        if record.agent == .processWatch,
           let displayTitle = normalizedNonEmpty(record.displayTitleOverride) {
            if status.kind == .error,
               let detail = normalizedNonEmpty(status.detail) {
                return "\(displayTitle) (\(detail))"
            }
            return displayTitle
        }

        if let detail = normalizedNonEmpty(status.detail) {
            return detail
        }
        if let summary = normalizedNonEmpty(status.summary) {
            return summary
        }
        return status.summary
    }

    private func processWatchCompletionStatus(exitCode: Int?) -> SessionStatus {
        if let exitCode, exitCode != 0 {
            return SessionStatus(
                kind: .error,
                summary: "Error",
                detail: "Exit \(exitCode)"
            )
        }

        return SessionStatus(
            kind: .ready,
            summary: "Ready",
            detail: "Completed"
        )
    }

    private func desktopNotificationContext(
        for record: SessionRecord,
        state: AppState
    ) -> DesktopNotificationContext {
        guard let workspace = state.workspacesByID[record.workspaceID] else {
            return DesktopNotificationContext()
        }
        return DesktopNotificationContext(
            workspaceTitle: workspace.title,
            panelLabel: workspace.panelState(for: record.panelID)?.notificationLabel
        )
    }

    nonisolated private static func defaultSendSessionStatusNotification(
        title: String,
        body: String,
        workspaceID: UUID,
        panelID: UUID,
        context: DesktopNotificationContext
    ) async {
        await SystemNotificationSender.send(
            title: title,
            body: body,
            workspaceID: workspaceID,
            panelID: panelID,
            context: context
        )
    }

    @MainActor
    private static func defaultIsApplicationActive() -> Bool {
        NSApplication.shared.isActive
    }
}

/// Workspace statuses read from one registry value. A status depends on the
/// registry and, during a resume grace period, on the time: the answers
/// hold from the time they were first read until the registry's next
/// time-driven change.
private struct WorkspaceStatusCache {
    let readAt: Date
    /// `nil` when no answer changes with the time alone.
    let changesAt: Date?
    var statusesByWorkspaceID: [UUID: [WorkspaceSessionStatus]] = [:]

    func holds(at time: Date) -> Bool {
        guard time >= readAt else { return false }
        return changesAt.map { time < $0 } ?? true
    }
}

private struct CodexSessionReconciliationRuntime {
    var rootTurn: CodexRootTurnReconciler
    var approval: CodexApprovalReconciler

    var legacyPolicySnapshot: CodexLegacyPolicySnapshot {
        CodexLegacyPolicySnapshot(
            root: rootTurn.snapshot,
            autoReviewedPermissionTurnIDs: approval.snapshot.autoReviewedTurnIDs
        )
    }
}

private struct CodexLegacyPolicySnapshot: Equatable {
    let root: CodexRootTurnSnapshot
    let autoReviewedPermissionTurnIDs: [String]

    static let empty = CodexLegacyPolicySnapshot(
        root: .empty,
        autoReviewedPermissionTurnIDs: []
    )

    var rootThreadID: String? { root.rootThreadID }
    var rootTurnID: String? { root.rootTurnID }
    var rootTurnInputFingerprint: String? { root.rootTurnInputFingerprint }
    var rootTurnAwaitingSessionLogContext: Bool { root.isAwaitingSessionLogContext }
    var pendingRootInputFingerprint: String? { root.pendingRootInputFingerprint }
    var pendingRootApprovalContext: CodexRootTurnApprovalContext? { root.pendingApprovalContext }
    var activeTurnApprovalContext: CodexRootTurnApprovalContext? { root.activeApprovalContext }
    var approvalContextKnown: Bool { root.currentApprovalContext != nil }
    var approvalPolicy: CodexSessionLogContextField {
        root.currentApprovalContext?.approvalPolicy.sessionLogContextField ?? .unspecified
    }
    var approvalsReviewer: CodexSessionLogContextField {
        root.currentApprovalContext?.approvalsReviewer.sessionLogContextField ?? .unspecified
    }
}

private extension CodexSessionLogContextField {
    var rootTurnContextField: CodexRootTurnContextField {
        switch self {
        case .unspecified:
            return .unspecified
        case .null:
            return .null
        case .string(let value):
            return .string(value)
        }
    }
}

private extension CodexRootTurnContextField {
    var sessionLogContextField: CodexSessionLogContextField {
        switch self {
        case .unspecified:
            return .unspecified
        case .null:
            return .null
        case .string(let value):
            return .string(value)
        }
    }

    var metadataValue: String {
        switch self {
        case .unspecified:
            return "unknown"
        case .null:
            return "none"
        case .string(let value):
            return value
        }
    }
}

private struct PendingCodexHookApproval {
    let event: CodexHookEvent
    let token: UUID
}

extension SessionRuntimeStore: TerminalSessionLifecycleTracking {
    func isStartingRestoredSession(panelID: UUID) -> Bool {
        sessionRegistry.activeSession(for: panelID)?.isStartingRestore == true
    }

    func canSubmitRestoredManagedLaunch(sessionID: String, panelID: UUID) -> Bool {
        guard let session = sessionRegistry.activeSession(for: panelID) else { return false }
        return session.sessionID == sessionID && session.isStartingRestore
    }

    func activeSessionUsesStatusNotifications(panelID: UUID) -> Bool {
        sessionRegistry.activeSession(for: panelID)?.usesSessionStatusNotifications == true
    }

    @discardableResult
    func refreshManagedSessionStatusFromVisibleTextIfNeeded(
        panelID: UUID,
        visibleText: String,
        promptState: TerminalPromptState,
        at now: Date
    ) -> Bool {
        guard let record = sessionRegistry.activeSession(for: panelID),
              !programStatusRuntime.fallbackSessionIDs.contains(record.sessionID),
              record.agent == .codex,
              record.usesSessionStatusNotifications,
              // The terminal of a direct session shows nothing of its agent.
              directSessionIDs.contains(record.sessionID) == false,
              let currentStatus = record.status else {
            return false
        }

        if promptState == .busy,
           !codexSessionsWithPermissionReports.contains(record.sessionID) {
            let waiting = CodexVisibleTextStatusParser.hasComputerUseApprovalPrompt(in: visibleText)
            if waiting || !visibleText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               updateCodexTerminalPermissionWait(waiting, record: record, at: now) {
                return true
            }
        }

        if let nextStatus = CodexVisibleTextStatusParser.fatalErrorStatus(from: visibleText) {
            guard currentStatus.kind == .working || currentStatus.kind == .error,
                  isSuppressedCodexVisibleError(nextStatus, sessionID: record.sessionID) == false,
                  nextStatus != currentStatus else {
                return false
            }

            updateSynthesizedStatus(sessionID: record.sessionID, status: nextStatus, at: now)
            return true
        }

        guard let nextStatus = refreshedWorkingCodexStatus(
            currentStatus: currentStatus,
            visibleText: visibleText,
            promptState: promptState
        ) else {
            return false
        }

        // Keep suppressing a recovered fatal banner until Codex surfaces a
        // recognizable working detail again. Generic non-error text can be a
        // transient scroll or render gap, not evidence that the stale banner
        // is truly gone.
        clearSuppressedCodexVisibleErrorDetail(sessionID: record.sessionID)

        guard nextStatus != currentStatus else {
            return false
        }

        if codexSessionUsesFixedStatusAuthority(sessionID: record.sessionID) {
            guard let detail = nextStatus.detail else {
                return false
            }
            return applyCodexRootProgressObservation(
                sessionID: record.sessionID,
                observation: .visibleTextWorking(detail: detail),
                at: now
            )
        }

        updateSynthesizedStatus(sessionID: record.sessionID, status: nextStatus, at: now)
        return true
    }

    func handleCodexTerminalPermissionReport(_ event: TerminalProgramStatusEvent, record: SessionRecord, at now: Date) {
        guard record.agent == .codex,
              record.usesSessionStatusNotifications,
              // A program in the shell of a direct session's terminal is
              // not the session's agent.
              directSessionIDs.contains(record.sessionID) == false,
              !programStatusRuntime.fallbackSessionIDs.contains(record.sessionID) else { return }

        if case .report(let report) = event {
            guard report.id == nil || report.id == "" else { return }
            if report.app == "codex", report.state == .blocked, report.kind == .permission {
                codexSessionsWithPermissionReports.insert(record.sessionID)
                _ = updateCodexTerminalPermissionWait(true, record: record, at: now)
                return
            }
            guard codexSessionsWithPermissionReports.contains(record.sessionID),
                  report.app == "codex" || (report.state == .clear && report.app == nil) else { return }
        }
        _ = updateCodexTerminalPermissionWait(false, record: record, at: now)
    }

    /// A terminal report describes a wait. It carries no provider approval
    /// identity and can only update status and send a standard phone alert.
    @discardableResult
    private func updateCodexTerminalPermissionWait(_ waiting: Bool, record: SessionRecord, at now: Date) -> Bool {
        let sessionID = record.sessionID
        let nextStatus: SessionStatus
        let shouldAnnounce: Bool
        if waiting {
            guard codexTerminalPermissionWaits[sessionID] == nil,
                  let status = record.status, status.kind == .working else { return false }
            shouldAnnounce = store?.state.workspacesByID[record.workspaceID]?.taskID != nil
            codexTerminalPermissionWaits[sessionID] = .init(workingStatus: status, announced: shouldAnnounce)
            nextStatus = SessionStatus(kind: .needsApproval, summary: "Needs approval", detail: "Answer in the terminal")
        } else {
            guard let wait = codexTerminalPermissionWaits.removeValue(forKey: sessionID) else { return false }
            nextStatus = wait.workingStatus
            shouldAnnounce = false
        }
        var nextRegistry = sessionRegistry
        nextRegistry.updateStatus(sessionID: sessionID, status: nextStatus, at: now)
        publish(nextRegistry, reason: "codex_terminal_permission_wait", at: now)
        if shouldAnnounce {
            emitActionableEvent(.needsApproval, record: record, at: now)
        }
        return true
    }

    private func refreshedWorkingCodexStatus(
        currentStatus: SessionStatus,
        visibleText: String,
        promptState _: TerminalPromptState
    ) -> SessionStatus? {
        switch currentStatus.kind {
        case .working:
            return CodexVisibleTextStatusParser.workingStatus(from: visibleText)
        case .idle, .ready, .needsApproval:
            // Safe containment: do not resurrect non-working Codex rows from
            // visible text until we can distinguish Codex's own ready prompt
            // from a truly active turn.
            return nil
        case .error:
            return nil
        }
    }

    /// Says that the session's agent is a process of Toastty's own. Call it
    /// right after the launch is planned, before the terminal is looked at
    /// again.
    func markDirectSession(sessionID: String) {
        guard sessionRegistry.activeSession(sessionID: sessionID) != nil else { return }
        directSessionIDs.insert(sessionID)
    }

    func isDirectSession(sessionID: String) -> Bool {
        directSessionIDs.contains(sessionID)
    }

    /// The status of a direct session while a request waits for the user's
    /// answer, with the texts that a terminal session's request has.
    static func directSessionWaitingStatus(permissionSummary: String?, agentName: String) -> SessionStatus {
        permissionSummary.map {
            SessionStatus(kind: .needsApproval, summary: "Needs approval", detail: $0)
        } ?? SessionStatus(kind: .needsApproval, summary: "Needs input",
                           detail: "\(agentName) is waiting for your answers")
    }

    /// The agent of a direct session asks for a permission or an answer
    /// (`waiting`), or no request of its waits any more (`nil`). The
    /// agent's process is the one source of this for a direct session: it
    /// also says when a request has its answer, which no hook reports, so
    /// the status does not stay at "needs approval" until the agent's next
    /// tool call. A hook's report of the same request is dropped; see
    /// `takesWaitingRequestsFromItsProcess`.
    func noteDirectSessionWaitingRequest(sessionID: String, waiting status: SessionStatus?, at now: Date) {
        guard directSessionIDs.contains(sessionID),
              let record = sessionRegistry.activeSession(sessionID: sessionID) else { return }
        if let status {
            updateStatus(sessionID: sessionID, status: status, at: now)
            return
        }
        // The turn goes on after the answer. A turn that ended has its own
        // status already, which stays.
        guard record.status?.kind == .needsApproval else { return }
        updateStatus(sessionID: sessionID, status: Self.directSessionWorkingStatus(record.agent), at: now)
    }

    private static func directSessionWorkingStatus(_ agent: AgentKind) -> SessionStatus {
        SessionStatus(kind: .working, summary: "Working", detail: "Working inside \(agent.displayName)")
    }

    /// The agent of a direct session began a turn, for an agent whose
    /// process is the one source of its status (`takesStatusFromItsProcess`).
    func noteDirectSessionTurnStarted(sessionID: String, at now: Date) {
        guard takesStatusFromItsProcess(sessionID: sessionID),
              let record = sessionRegistry.activeSession(sessionID: sessionID),
              record.status?.kind != .working, record.status?.kind != .needsApproval else { return }
        updateStatus(sessionID: sessionID, status: Self.directSessionWorkingStatus(record.agent), at: now)
    }

    /// The agent of a direct session ended a turn that nobody stopped, for
    /// an agent whose process is the one source of its status. `detail` is
    /// the agent's last message, or its error when the turn failed.
    func noteDirectSessionTurnEnded(sessionID: String, failed: Bool, detail: String?, at now: Date) {
        guard takesStatusFromItsProcess(sessionID: sessionID),
              sessionRegistry.activeSession(sessionID: sessionID) != nil else { return }
        updateStatus(
            sessionID: sessionID,
            status: failed
                ? SessionStatus(kind: .error, summary: "Error", detail: detail ?? "The turn failed")
                : SessionStatus(kind: .ready, summary: "Ready", detail: detail),
            at: now
        )
    }

    /// A direct session of Codex reports its turns itself, and the session
    /// store takes its status from nothing else: Codex's hooks, its notify
    /// command and its rollout file say the same things later, and a late
    /// "ready" would land in the turn that follows. Its terminal shows
    /// nothing of it. A direct session of Claude Code gets its turns from
    /// Claude's hooks, which report at once.
    func takesStatusFromItsProcess(sessionID: String) -> Bool {
        directSessionIDs.contains(sessionID) && sessionRegistry.sessionsByID[sessionID]?.agent == .codex
    }

    /// A direct session reports its waiting requests itself
    /// (`noteDirectSessionWaitingRequest`), so a hook's "needs approval"
    /// report for it is not taken.
    func takesWaitingRequestsFromItsProcess(sessionID: String) -> Bool {
        directSessionIDs.contains(sessionID)
    }

    /// A hook of the session's agent reported the agent's own session.
    func noteStartReportFromHook(sessionID: String, nativeSessionID: String? = nil, at now: Date = Date()) {
        guard let record = sessionRegistry.activeSession(sessionID: sessionID) else { return }
        sessionIDsWithStartReportFromHook.insert(sessionID)
        if record.isStartingRestore,
           let nativeSessionID,
           pendingManagedLaunchCommandsBySessionID[sessionID] != nil,
           case .terminal(let terminal)? = store?.state.workspacesByID[record.workspaceID]?.panelState(for: record.panelID),
           terminal.resumeRecord?.nativeSessionID.caseInsensitiveCompare(nativeSessionID) == .orderedSame {
            if record.agent == .claude {
                // Its startup hook can precede the first terminal composer.
                markFirstPromptForResumeStabilization(sessionID: sessionID)
            }
            updateStatus(sessionID: sessionID, status: Self.interruptedIdleStatus, at: now)
        }
    }

    /// A terminal's program status (OSC 7501) while its restored session
    /// starts, after this launch typed its resume command.
    ///
    /// Codex's hooks report nothing when `codex resume` opens its prompt:
    /// its first hook comes with the first turn. Its chat screen reports its
    /// state in the terminal instead. The root record's `idle` comes only
    /// from that screen, after any onboarding question, so Codex then takes
    /// input. The report names no conversation, so it does not count after
    /// the shell finished the typed command.
    func noteProgramStatusDuringRestore(_ event: TerminalProgramStatusEvent, record: SessionRecord, at now: Date) {
        guard record.isStartingRestore, var pending = pendingManagedLaunchCommandsBySessionID[record.sessionID] else {
            return
        }
        switch event {
        case .prompt:
            // The shell runs the typed command next, so the next command
            // that it finishes is that one.
            pending.shellShowedPrompt = true
            pendingManagedLaunchCommandsBySessionID[record.sessionID] = pending
        case .report(let report):
            guard record.agent == .codex, report.app == "codex", report.id?.isEmpty != false,
                  report.state == .idle, !pending.shellFinishedTheCommand else { return }
            // A session without Codex's hooks shows this terminal status in
            // their place (`allowProgramStatusFallback`). Codex's own report
            // there does not end that.
            let showsTerminalStatus = programStatusRuntime.fallbackSessionIDs.contains(record.sessionID)
            updateStatus(
                sessionID: record.sessionID,
                status: Self.interruptedIdleStatus,
                origin: .provider,
                isUIOnlyReadyCollapse: false,
                statusUpdateSource: "codex_program_status",
                codexHookEvent: nil,
                at: now
            )
            if showsTerminalStatus {
                allowProgramStatusFallback(sessionID: record.sessionID)
            }
        case .reset, .exit:
            return
        }
    }

    func hasStartReportFromHook(sessionID: String) -> Bool {
        sessionIDsWithStartReportFromHook.contains(sessionID)
    }

    /// The agent of a direct session reported that an interrupt ended its
    /// turn. No hook reports that end.
    @discardableResult
    func noteDirectSessionTurnInterrupted(sessionID: String, at now: Date) -> Bool {
        guard directSessionIDs.contains(sessionID),
              let record = sessionRegistry.activeSession(sessionID: sessionID) else { return false }
        if takesStatusFromItsProcess(sessionID: sessionID) {
            // Codex's status rules do not take an Escape key as the end of
            // a turn: in a terminal, Codex's own report follows. Here the
            // process's report is this call.
            guard record.status?.kind == .working || record.status?.kind == .needsApproval else { return false }
            updateStatus(sessionID: sessionID, status: Self.interruptedIdleStatus, at: now)
            return true
        }
        return handleLocalInterrupt(record: record, kind: .escape, at: now)
    }

    func handleLocalInterruptForPanelIfActive(
        panelID: UUID,
        kind: TerminalLocalInterruptKind,
        at now: Date
    ) -> Bool {
        guard let record = sessionRegistry.activeSession(for: panelID),
              // A key in the terminal of a direct session does not reach
              // its agent.
              directSessionIDs.contains(record.sessionID) == false else {
            return false
        }
        return handleLocalInterrupt(record: record, kind: kind, at: now)
    }

    private func handleLocalInterrupt(
        record: SessionRecord,
        kind: TerminalLocalInterruptKind,
        at now: Date
    ) -> Bool {
        guard let currentStatus = record.status,
              currentStatus.kind == .working || currentStatus.kind == .needsApproval else {
            return false
        }

        if record.agent == .codex,
           codexSessionUsesFixedStatusAuthority(sessionID: record.sessionID) {
            if codexStatusTrackingSourceBySessionID[record.sessionID] != .hooks {
                endInitialPromptTurnWait(sessionID: record.sessionID)
            }
            let interrupt: CodexRootProgressInterrupt = switch kind {
            case .escape:
                .escape
            case .controlC:
                .controlC
            }
            return applyCodexRootProgressObservation(
                sessionID: record.sessionID,
                observation: .localInterrupt(interrupt),
                at: now
            )
        }

        if kind == .escape,
           record.agent == .codex,
           codexStatusTrackingSourceAllowsFallbackEvents(sessionID: record.sessionID) {
            // Codex logs explicit interrupt events for Esc and other turn
            // cancellations when session-log fallback is active. Let that
            // watcher-driven signal drive idle transitions to avoid clearing
            // the spinner on every in-TUI Escape press.
            return false
        }

        endInitialPromptTurnWait(sessionID: record.sessionID)
        updateSynthesizedStatus(
            sessionID: record.sessionID,
            status: Self.interruptedIdleStatus,
            at: now
        )
        return true
    }

    func stopSessionForPanelIfActive(
        panelID: UUID,
        reason: ManagedSessionStopReason,
        at now: Date
    ) -> Bool {
        guard sessionRegistry.activeSession(for: panelID) != nil else {
            return false
        }
        stopSessionForPanel(panelID: panelID, reason: reason, at: now)
        return true
    }

    func handleCommandFinished(panelID: UUID, exitCode: Int?, at now: Date) -> Bool {
        guard let record = sessionRegistry.activeSession(for: panelID),
              !record.isStartingRestore,
              directSessionIDs.contains(record.sessionID) == false else {
            return false
        }

        guard record.agent == .processWatch else {
            stopSessionForPanel(
                panelID: panelID,
                reason: .ghosttyCommandFinished(exitCode: exitCode),
                at: now
            )
            return true
        }

        guard record.status?.kind == .working else {
            return true
        }

        updateStatus(
            sessionID: record.sessionID,
            status: processWatchCompletionStatus(exitCode: exitCode),
            at: now
        )
        completeHookLifecycle(record: record, at: now)
        return true
    }

    func stopSessionForPanelIfOlderThan(
        panelID: UUID,
        minimumRuntime: TimeInterval,
        reason: ManagedSessionStopReason,
        at now: Date
    ) -> Bool {
        guard let record = sessionRegistry.activeSession(for: panelID),
              now.timeIntervalSince(record.startedAt) >= minimumRuntime else {
            return false
        }
        // The agent of a direct session never ran in this terminal, so the
        // shell's prompt is not the agent's end.
        if reason == .idleAtPrompt, directSessionIDs.contains(record.sessionID) {
            return false
        }

        if record.agent == .processWatch,
           let status = record.status {
            if status.kind == .ready || status.kind == .error {
                return false
            }

            if reason == .idleAtPrompt,
               status.kind == .working {
                updateStatus(
                    sessionID: record.sessionID,
                    status: processWatchCompletionStatus(exitCode: nil),
                    at: now
                )
                completeHookLifecycle(record: record, at: now)
                return true
            }
        }

        stopSessionForPanel(panelID: panelID, reason: reason, at: now)
        return true
    }

    func noteManagedLaunchCommandSubmitted(sessionID: String, shellWasAtPrompt: Bool, at now: Date) {
        guard sessionRegistry.activeSession(sessionID: sessionID) != nil else {
            return
        }
        pendingManagedLaunchCommandsBySessionID[sessionID] = PendingManagedLaunchCommand(
            submittedAt: now,
            shellShowedPrompt: shellWasAtPrompt
        )
    }

    func noteCommandFinishedDuringRestore(panelID: UUID) {
        guard let record = sessionRegistry.activeSession(for: panelID), record.isStartingRestore,
              var pending = pendingManagedLaunchCommandsBySessionID[record.sessionID],
              // Before that prompt, the shell finished a command that ran
              // before the typed one.
              pending.shellShowedPrompt else { return }
        pending.shellFinishedTheCommand = true
        pendingManagedLaunchCommandsBySessionID[record.sessionID] = pending
    }

    func isAwaitingManagedLaunchCommandStart(panelID: UUID, at now: Date) -> Bool {
        guard let record = sessionRegistry.activeSession(for: panelID) else { return false }
        guard var pending = pendingManagedLaunchCommandsBySessionID[record.sessionID] else { return record.isStartingRestore }
        if record.isStartingRestore {
            // A shell that is still at its prompt after this interval never
            // handed the terminal to the agent. Keep the saved conversation.
            return now.timeIntervalSince(pending.submittedAt) < Self.managedLaunchCommandStartTimeout
        }
        let waited = now.timeIntervalSince(pending.submittedAt)
        guard waited < Self.managedLaunchCommandStartTimeout else {
            // The command never started: for example the user cleared the
            // typed line. The prompt now counts as the end of the session.
            pendingManagedLaunchCommandsBySessionID.removeValue(forKey: record.sessionID)
            ToasttyLog.warning(
                "Managed launch command did not start in time",
                category: .terminal,
                metadata: [
                    "session_id": record.sessionID,
                    "panel_id": panelID.uuidString,
                    "agent": record.agent.rawValue,
                    "waited_seconds": String(format: "%.3f", waited),
                ]
            )
            return false
        }
        if pending.shellShowedPrompt == false {
            pending.shellShowedPrompt = true
            pendingManagedLaunchCommandsBySessionID[record.sessionID] = pending
        }
        return true
    }

    func noteShellLeftPrompt(panelID: UUID, at now: Date) {
        guard let record = sessionRegistry.activeSession(for: panelID),
              !record.isStartingRestore,
              let pending = pendingManagedLaunchCommandsBySessionID[record.sessionID] else {
            return
        }
        let waited = now.timeIntervalSince(pending.submittedAt)
        guard pending.shellShowedPrompt else {
            // The shell has not shown a prompt since the command was typed, so
            // it may still run its own startup. Keep waiting, up to the limit.
            if waited >= Self.managedLaunchCommandStartTimeout {
                pendingManagedLaunchCommandsBySessionID.removeValue(forKey: record.sessionID)
            }
            return
        }
        pendingManagedLaunchCommandsBySessionID.removeValue(forKey: record.sessionID)
        ToasttyLog.info(
            "Managed launch command started",
            category: .terminal,
            metadata: [
                "session_id": record.sessionID,
                "panel_id": panelID.uuidString,
                "agent": record.agent.rawValue,
                "waited_seconds": String(format: "%.3f", waited),
            ]
        )
    }
}

private extension CodexHookEvent {
    var isClearSessionStart: Bool {
        hookEventName == "SessionStart" && source == "clear"
    }

    var isStop: Bool {
        hookEventName == "Stop"
    }

    var isUserPromptSubmit: Bool {
        hookEventName == "UserPromptSubmit"
    }

    var isRootProgressWorking: Bool {
        hookEventName == "UserPromptSubmit" || hookEventName == "PreToolUse"
    }

    var isPermissionRequest: Bool {
        hookEventName == "PermissionRequest"
    }

    var isSubagentStart: Bool {
        hookEventName == "SubagentStart"
    }

    var isSubagentStop: Bool {
        hookEventName == "SubagentStop"
    }

    var meaningfulSubagentType: String? {
        guard let normalizedType = normalizedNonEmpty(subagentType),
              normalizedType.caseInsensitiveCompare("default") != .orderedSame else {
            return nil
        }
        return normalizedType
    }

    var canLatchRootHookThread: Bool {
        hookEventName == "SessionStart" || hookEventName == "UserPromptSubmit"
    }
}

private func normalizedNonEmpty(_ value: String?) -> String? {
    guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
          trimmed.isEmpty == false else {
        return nil
    }
    return trimmed
}

private func truncatedLogMetadataValue(_ value: String?, limit: Int) -> String? {
    guard let normalized = normalizedNonEmpty(value) else { return nil }
    guard normalized.count > limit else { return normalized }
    let endIndex = normalized.index(normalized.startIndex, offsetBy: limit - 3)
    return String(normalized[..<endIndex]) + "..."
}


extension SessionRuntimeStore {
    private func invalidateClaudeQuestionBinding(sessionID: String) {
        claudeQuestionBroker.invalidate(sessionID: sessionID, reason: .notBound)
        publishClaudeQuestionChanges(at: Date())
        claudeQuestionBroker.clear(sessionID: sessionID)
    }

    func claudeQuestionIdentity(sessionID: String, panelID: UUID) -> ClaudeQuestionBroker.Identity? {
        guard let active = sessionRegistry.activeSession(sessionID: sessionID),
              active.agent == .claude, active.panelID == panelID,
              let binding = nativeSessionBindingConfirmation(for: sessionID),
              binding.agent == .claude, binding.panelID == panelID else { return nil }
        return .init(sessionID: sessionID, bindingID: binding.bindingID, panelID: panelID,
                     nativeSessionID: binding.nativeSessionID, transcriptPath: binding.sessionFilePath)
    }

    func handleClaudeQuestion(_ request: ClaudeQuestionHookRequest, at now: Date = Date()) -> ClaudeQuestionHookReply {
        // A direct session gets each question and permission request from
        // its process and answers it there. The hook must not wait for an
        // answer of its own: Claude asks its host once the hook returns.
        guard directSessionIDs.contains(request.sessionID) == false else {
            return .init(status: .unavailable)
        }
        guard let identity = claudeQuestionIdentity(sessionID: request.sessionID, panelID: request.panelID) else {
            return .init(status: .unavailable)
        }
        if providerConversationFeed(managedSessionID: request.sessionID) == nil {
            _ = resetProviderConversationFeed(managedSessionID: request.sessionID, provider: .claude,
                nativeSessionID: identity.nativeSessionID, snapshotID: "claude-hook:\(identity.bindingID)", at: now)
        }
        let reply = claudeQuestionBroker.handle(request, identity: identity, at: now)
        if request.phase == .begin, reply.status == .pending {
            let status = request.event?.permission.map {
                SessionStatus(kind: .needsApproval, summary: "Needs approval", detail: $0.summary)
            } ?? SessionStatus(kind: .needsApproval, summary: "Needs input",
                               detail: "Claude Code is waiting for your answers")
            updateStatus(sessionID: request.sessionID, status: status, at: now)
        }
        publishClaudeQuestionChanges(at: now)
        if claudeQuestionWatchdog == nil, !claudeQuestionBroker.entries.isEmpty {
            claudeQuestionWatchdog = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(1)) } catch { break }
                    guard let self else { return }
                    self.claudeQuestionBroker.expire(at: Date())
                    self.publishClaudeQuestionChanges(at: Date())
                    if self.claudeQuestionBroker.entries.isEmpty {
                        self.claudeQuestionWatchdog = nil
                        return
                    }
                }
            }
        }
        return reply
    }

    func reconcileClaudeQuestionTranscript(_ observations: [ProviderTranscriptObservation], sessionID: String, panelID: UUID) {
        guard let identity = claudeQuestionIdentity(sessionID: sessionID, panelID: panelID) else { return }
        let now = Date()
        claudeQuestionBroker.reconcile(observations, identity: identity, at: now)
        publishClaudeQuestionChanges(at: now)
        // Claude records an interrupt (Esc, or "No" to a permission request,
        // including a phone Deny) only in the transcript; no hook reports it.
        if observations.contains(where: {
            guard $0.mayAuthorizeCurrentRuntime, case .turnEnded(_, .aborted) = $0.payload else { return false }
            return true
        }) {
            _ = handleLocalInterruptForPanelIfActive(panelID: panelID, kind: .escape, at: now)
        }
    }

    func submitClaudeQuestion(_ request: RemoteQuestionAnswerRequest, sessionID: String, panelID: UUID,
                              at now: Date = Date()) -> RemoteQuestionAnswerResult {
        guard let identity = claudeQuestionIdentity(sessionID: sessionID, panelID: panelID) else {
            return .rejected(reason: .notBound)
        }
        let result = claudeQuestionBroker.submit(request, identity: identity, at: now)
        publishClaudeQuestionChanges(at: now)
        return result
    }

    private func publishClaudeQuestionChanges(at now: Date) {
        for change in claudeQuestionBroker.drainChanges() {
            guard let feed = providerConversationFeed(managedSessionID: change.identity.sessionID),
                  feed.nativeSessionID == change.identity.nativeSessionID else { continue }
            let suffix: String
            switch change.payload {
            case .interactionPresented: suffix = "presented"
            case .transcript(.interactionResolved): suffix = "resolved"
            default: suffix = "closed"
            }
            _ = ingestProviderConversationObservation(managedSessionID: change.identity.sessionID,
                provider: .claude, nativeSessionID: change.identity.nativeSessionID, snapshotID: feed.snapshotID,
                observation: .init(timestamp: now, providerIdentity: change.identity.nativeSessionID,
                    fingerprint: "claude-question:\(change.providerCallID):\(change.responseID ?? "native"):\(suffix)",
                    payload: change.payload, mayAuthorizeCurrentRuntime: true))
        }
    }
}
