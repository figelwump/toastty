import Foundation
import Observation
import RemoteProtocol
import ToasttyMobileDomain

struct SelectedConversationPresentation: Identifiable, Equatable {
    let id: UUID
}

/// What the Mac said about a request to mark a subspace done or open again.
enum SubspaceDoneOutcome: Equatable, Sendable {
    /// The Mac holds the requested state, newly or already.
    case applied
    /// The Mac refused: the workspace is gone or is no longer a subspace.
    case refused
    /// The request could not be sent or answered.
    case failed
}

/// What the Mac said about a request to close a session's pane.
enum ConversationCloseOutcome: Equatable, Sendable {
    case closed
    /// The agent still works. The user decides, then the close goes again
    /// with permission to stop it.
    case confirmationRequired
    /// The session's tab is its workspace's only tab, so closing it also
    /// closes the workspace. The user decides, then the close goes again
    /// naming that workspace, with permission to stop the agent.
    case workspaceConfirmationRequired
    /// The session's tab holds a document with unsaved changes.
    case unsavedDocument
    case sessionWritesDisabled
    case notFound
    case failed
}

/// A close that waits for the user.
struct ConversationCloseConfirmation: Identifiable, Equatable {
    enum Reason: Equatable {
        /// The agent is still running.
        case agentRunning
        /// Closing the session's tab also closes its workspace on the Mac.
        case closesWorkspace(workspaceID: UUID, workspaceTitle: String)
    }

    /// The conversation's ID.
    let id: UUID
    let title: String
    let reason: Reason

    var closesWorkspace: Bool {
        if case .closesWorkspace = reason { true } else { false }
    }

    /// What the user agrees to by confirming.
    var permissions: ConversationClosePermissions {
        switch reason {
        case .agentRunning: ConversationClosePermissions(stopIfBusy: true)
        case .closesWorkspace(let workspaceID, _):
            ConversationClosePermissions(stopIfBusy: true, confirmedWorkspaceCloseID: workspaceID)
        }
    }
}

/// What the user allowed a close to do beyond closing an idle pane.
struct ConversationClosePermissions: Equatable, Sendable {
    var stopIfBusy = false
    /// The workspace the user agreed to close. The Mac closes it only while
    /// the session is still that workspace's only tab.
    var confirmedWorkspaceCloseID: UUID?
}

/// The message shown after a done or flag change, with Undo while it
/// succeeded.
struct SubspaceDoneNotice: Identifiable, Equatable {
    enum Kind: Equatable {
        case changed(workspaceID: UUID, isDone: Bool)
        case flagChanged(conversationID: UUID, isFlagged: Bool)
        /// A session started on the Mac but has not reached the list yet.
        case sessionStarted
        /// The Mac saved a task from this phone and is setting it up.
        case taskCreated
        /// The coordinator has a message from this phone, or the Mac keeps
        /// it until the coordinator's prompt takes it.
        case coordinatorMessage
        case sessionClosed
        /// The Mac ran a task action, or started it.
        case taskAction
        case failed
    }

    let id = UUID()
    let kind: Kind
    let message: String
    /// When the notice was made. A screen shows it only for a few seconds
    /// after that, so a notice made while no screen could show it, such as
    /// after an action on a session screen, does not show late.
    let createdAt = Date()

    var canUndo: Bool {
        switch kind {
        case .changed, .flagChanged: true
        case .sessionStarted, .taskCreated, .coordinatorMessage, .sessionClosed, .taskAction, .failed: false
        }
    }
}

@MainActor
@Observable
final class HomeScreenController {
    let runtimeMode: ToasttyMobileRuntimeMode
    /// What the views show: the Mac's snapshot with done changes that are
    /// still on their way to the Mac applied.
    private(set) var snapshot: MobileHomeSnapshot {
        didSet {
            let tabs = TabPresentation(snapshot)
#if DEBUG
            // A change in which tabs or which coordinator show rebuilds the
            // Coordinator tab's chat and its message field.
            let trace = ToasttyPerformanceTrace.active
            if let trace, tabPresentation != tabs {
                trace.record(.tabsChanged, detail: tabPresentation.changedParts(to: tabs))
            }
#endif
            if tabPresentation != tabs { tabPresentation = tabs }
            if taskBoard != snapshot.taskBoard { taskBoard = snapshot.taskBoard }
            let current = selectedConversationID.flatMap(lookupConversation)
            if selectedConversation != current { selectedConversation = current }
#if DEBUG
            trace?.record(.sessionListChanged)
#endif
        }
    }

    /// A change to a different session should reach Next and the app badge
    /// without rebuilding the tab stacks or the open transcript.
    struct TabPresentation: Equatable {
        let showsTasks: Bool
        let coordinatorID: UUID?
        let coordinatorMark: MobileCoordinatorMark?

        init(_ snapshot: MobileHomeSnapshot) {
            showsTasks = snapshot.taskBoard != nil
            coordinatorID = snapshot.coordinatorConversation?.id
            coordinatorMark = snapshot.coordinatorMark
        }

#if DEBUG
        /// The names of the parts that differ, for the performance trace.
        func changedParts(to other: TabPresentation) -> String {
            [
                showsTasks != other.showsTasks ? "showsTasks" : nil,
                coordinatorID != other.coordinatorID ? "coordinatorID" : nil,
                coordinatorMark != other.coordinatorMark ? "coordinatorMark" : nil,
            ].compactMap { $0 }.joined(separator: ",")
        }
#endif
    }

    private(set) var tabPresentation: TabPresentation
    private(set) var taskBoard: MobileTaskBoard?
    private(set) var selectedConversation: MobileConversation? {
        didSet {
#if DEBUG
            // The open chat shows "no longer available" without its session.
            if oldValue?.id != selectedConversation?.id {
                ToasttyPerformanceTrace.active?.record(
                    .selectedConversationChanged, detail: selectedConversation == nil ? "none" : "conversation"
                )
            }
#endif
        }
    }

    /// Navigation keeps the covered lists mounted. Hold one value for the
    /// whole visit, including Next, then show the latest snapshot on return.
    /// Actions and sheets always use the live snapshot.
    private var coveredListSnapshot: MobileHomeSnapshot?
    var listSnapshot: MobileHomeSnapshot { coveredListSnapshot ?? snapshot }

    /// The Mac's latest snapshot, without pending done changes.
    private(set) var hostSnapshot: MobileHomeSnapshot
    /// Whether the connected Mac accepts done changes from this device.
    private(set) var hostSupportsSubspaceDone: Bool
    /// Whether the connected Mac accepts flag changes from this device.
    private(set) var hostSupportsConversationFlag: Bool
    /// Whether the connected Mac accepts new sessions from this device.
    private(set) var hostSupportsSessionStart: Bool
    /// Whether the connected Mac accepts new tasks from this device. Home's
    /// ＋ and shared content open New Task when it does, New Session when
    /// it does not.
    private(set) var hostSupportsTaskCreate: Bool
    /// Whether the connected Mac takes messages for its coordinator from
    /// this device. New Task sends to the coordinator while the Mac also
    /// reports one in the create options.
    private(set) var hostSupportsCoordinatorSend: Bool
    /// Whether the connected Mac closes sessions for this device.
    private(set) var hostSupportsConversationClose: Bool
    /// Whether the connected Mac serves files that a session names. The
    /// Coordinator tab's … menu lists the coordinator's policy, ledger and
    /// friction notes only when it does.
    private(set) var hostSupportsLocalFilePreview: Bool
    /// Whether the connected Mac has the task system, as its capabilities
    /// say. A Mac from before tasks sends no board, and Home asks the user
    /// to update it. True until the Mac's capabilities arrive.
    private(set) var hostSupportsTasks: Bool
    /// Whether the connected Mac takes task actions from this device. The
    /// Mac's per-device Task actions switch is checked per request.
    var hostSupportsTaskActions: Bool
    /// The coordinator's agent that ended by itself, as the Mac last said
    /// with its queue. `nil` while an agent runs or starts, and with a Mac
    /// that does not say.
    var coordinatorEndedAgent: ToasttyCoordinatorEndedAgent?
    @ObservationIgnored
    var sendCoordinatorResume: (@MainActor (RemoteConversationID) async -> ToasttyCoordinatorResumeOutcome)?
    /// Tasks with an action on its way to the Mac.
    var tasksWithActionInFlight: Set<UUID> = []
    /// Merges that the user started on this phone, by task, until the Mac's
    /// board shows them. The value marks one request.
    private(set) var startedMerges: [UUID: UUID] = [:]
    /// How long a merge that the Mac started waits for the board to show it.
    @ObservationIgnored
    var startedMergeLimit: Duration = .seconds(10)
    @ObservationIgnored
    var sendTaskAction: (@MainActor (RemoteTaskActionRequest) async -> ToasttyTaskActionSendOutcome)?
    @ObservationIgnored
    var loadTaskArchiveCheck: (@MainActor (RemoteTaskArchiveCheckRequest) async -> ToasttyTaskArchiveCheckOutcome)?
    /// How long a task action waits before its one retry.
    @ObservationIgnored
    var taskActionRetryDelay: Duration = .seconds(1)
    private(set) var closeConfirmation: ConversationCloseConfirmation?
    private(set) var subspaceDoneNotice: SubspaceDoneNotice?
    var connectionState: MobileConnectionState
    var freshness: LiveProjectionFreshness
    /// What a chat shows about the connection. The live controller drives
    /// it from its own timeline, so a short reconnect shows nothing.
    var chatConnection: ToasttyChatConnection
    private(set) var latestTransportFailure: NativeTransportFailure?
    private(set) var selectedConversationID: UUID?
    private(set) var removedSelectionMessage: String?
    /// The Mac's recent Done and archived tasks, for the chips of links to
    /// them in a chat. Kept apart from the snapshot's task board, so no list
    /// or count shows them.
    var finishedTasks: ToasttyFinishedTasks {
        didSet { noteTasksLeavingBoard(from: nil, to: hostSnapshot.taskBoard) }
    }
    /// The tasks that left the board and that the phone has not read as
    /// finished yet, as the board last had them: a task's card keeps its task
    /// until it can say how the task ended.
    private(set) var tasksLeavingBoard: [UUID: RemoteTaskSummary] = [:]
    /// The tasks that the phone archived in fixture mode, newest first.
    var fixtureArchivedTasks: [RemoteFinishedTask] = []
    /// The coordinator's messages with cards that can wait for the user, from
    /// the whole conversation.
    var coordinatorCardMessages = ToasttyCoordinatorCardMessages()
    /// A task whose detail Home should show, as a tapped task alert asks.
    /// Home clears it once the detail is open.
    var requestedTaskDetailID: UUID?
    /// Whether a new-session or new-task sheet is on screen. Content shared
    /// from another app waits for it to close instead of replacing its draft.
    var isShowingNewSessionForm = false
    private var onConversationOpened: @MainActor (UUID) -> Void = { _ in }
    private var onConversationClosed: @MainActor (UUID) -> Void = { _ in }
    private var sendSubspaceDone: (@MainActor (UUID, Bool) async -> SubspaceDoneOutcome)?
    private var sendConversationFlag: (@MainActor (UUID, Bool) async -> SubspaceDoneOutcome)?
    private var sendConversationClose: (@MainActor (UUID, ConversationClosePermissions) async -> ConversationCloseOutcome)?
    /// Sessions hidden because their close is on its way to the Mac or the
    /// Mac accepted it. A row stays hidden until the Mac's snapshot omits it.
    /// After a refusal or a failure, the row is shown again only if the
    /// Mac's latest snapshot still lists it, so a close whose reply was lost
    /// cannot bring back a session that is gone.
    private var closingConversationIDs: Set<UUID> = []
    private var loadSessionStartOptions: (@MainActor (UUID) async -> ToasttySessionStartOptionsOutcome)?
    private var sendSessionStart: (@MainActor (RemoteSessionStartRequest) async -> ToasttySessionStartOutcome)?
    private var loadTaskCreateOptions: (@MainActor () async -> ToasttyTaskCreateOptionsOutcome)?
    private var sendTaskCreate: (@MainActor (RemoteTaskCreateRequest) async -> ToasttyTaskCreateOutcome)?
    /// Tasks a fixture "created", newest last, for tests.
    private(set) var fixtureCreatedTasks: [RemoteTaskCreateRequest] = []
    private var sendCoordinatorMessage: (@MainActor (RemoteCoordinatorSendRequest) async -> ToasttyCoordinatorSendOutcome)?
    /// Messages a fixture "sent" to the coordinator, newest last, for tests.
    private(set) var fixtureCoordinatorMessages: [RemoteCoordinatorSendRequest] = []
    /// Flag states the user asked for that the Mac's snapshot does not show
    /// yet, by conversation, with the same rules as `pendingSubspaceDone`.
    private var pendingConversationFlag: [UUID: PendingSubspaceDone] = [:]
    private var conversationsSendingFlag: Set<UUID> = []
    /// Done states the user asked for that the Mac's snapshot does not show
    /// yet, by subspace.
    private var pendingSubspaceDone: [UUID: PendingSubspaceDone] = [:]
    /// Subspaces with a request on its way to the Mac. Requests for one
    /// subspace go out one at a time, so the Mac ends on the last state asked
    /// for however the replies are delayed.
    private var subspacesSendingDone: Set<UUID> = []
    /// Counts the Mac's snapshots, to tell one that arrived after a reply
    /// from the same one presented again.
    private var hostSnapshotOrdinal: UInt64 = 0
    private var hostSnapshotStamp: Date?

    private struct PendingSubspaceDone {
        var isDone: Bool
        /// The snapshot count when the user asked. Once the Mac has accepted
        /// the state, any snapshot after this is the Mac's final word even if
        /// it disagrees, as when an agent reopened the task or cleared a flag
        /// before the reply arrived.
        var sentAtOrdinal: UInt64
        var isAccepted = false

        var overrulingOrdinal: UInt64? {
            isAccepted ? sentAtOrdinal : nil
        }

    }

    init(
        runtimeMode: ToasttyMobileRuntimeMode,
        snapshot: MobileHomeSnapshot,
        connectionState: MobileConnectionState,
        freshness: LiveProjectionFreshness? = nil,
        latestTransportFailure: NativeTransportFailure? = nil
    ) {
        self.runtimeMode = runtimeMode
        self.snapshot = snapshot
        tabPresentation = TabPresentation(snapshot)
        taskBoard = snapshot.taskBoard
        hostSnapshot = snapshot
        // Fixtures have no Mac to ask, so they apply done and flag changes
        // locally.
        hostSupportsSubspaceDone = runtimeMode == .fixture
        hostSupportsConversationFlag = runtimeMode == .fixture
        hostSupportsSessionStart = runtimeMode == .fixture
        hostSupportsTaskCreate = runtimeMode == .fixture && Self.fixtureSupportsTaskCreate
        hostSupportsCoordinatorSend = runtimeMode == .fixture && Self.fixtureSupportsTaskCreate
            && Self.fixtureSupportsCoordinatorSend
        hostSupportsConversationClose = runtimeMode == .fixture
        hostSupportsLocalFilePreview = runtimeMode == .fixture && Self.fixtureSupportsLocalFilePreview
        hostSupportsTasks = runtimeMode != .fixture || Self.fixtureSupportsTasks
        coordinatorEndedAgent = runtimeMode == .fixture ? Self.fixtureCoordinatorEndedAgent : nil
        hostSupportsTaskActions = runtimeMode == .fixture
        finishedTasks = runtimeMode == .fixture ? Self.fixtureFinishedTasks : ToasttyFinishedTasks()
#if DEBUG
        if runtimeMode == .fixture {
            coordinatorCardMessages = ToasttyCoordinatorCardMessages(ToasttyConversationFixture.unloadedCardMessages)
        }
#endif
        self.connectionState = connectionState
        let initialFreshness = freshness ?? Self.freshness(for: connectionState)
        self.freshness = initialFreshness
        chatConnection = ToasttyChatConnection(freshness: initialFreshness)
        self.latestTransportFailure = latestTransportFailure
    }

    func open(_ conversation: MobileConversation) {
        selectConversation(conversation.id)
    }

    @discardableResult
    func openConversation(id: UUID) -> Bool {
        guard conversation(id: id) != nil else { return false }
        selectConversation(id)
        return true
    }

    func dismissConversation() {
        selectConversation(nil)
    }

    /// Where a tapped task alert goes: the task's session while the
    /// snapshot has it, which means its task space is open, else the task's
    /// detail. A restored snapshot can lack what the live one has, so the
    /// tap waits for a live snapshot before it falls back or gives up.
    func taskAlertRoute(taskID: UUID, conversationID: UUID?) -> TaskAlertRoute {
        if let conversationID {
            if conversation(id: conversationID) != nil { return .conversation(conversationID) }
            if freshness != .live { return .waitForLiveSnapshot }
        }
        if snapshot.taskBoard?.task(id: taskID) != nil { return .taskDetail(taskID) }
        return freshness == .live ? .unavailable : .waitForLiveSnapshot
    }

    enum TaskAlertRoute: Equatable {
        case conversation(UUID)
        case taskDetail(UUID)
        case waitForLiveSnapshot
        /// The task is gone, or the Mac no longer runs the task system.
        case unavailable
    }

    func update(
        snapshot newSnapshot: MobileHomeSnapshot,
        connectionState: MobileConnectionState,
        freshness: LiveProjectionFreshness,
        latestTransportFailure: NativeTransportFailure? = nil,
        hostSupportsSubspaceDone: Bool? = nil,
        hostSupportsConversationFlag: Bool? = nil,
        hostSupportsSessionStart: Bool? = nil,
        hostSupportsTaskCreate: Bool? = nil,
        hostSupportsConversationClose: Bool? = nil,
        hostSupportsTaskActions: Bool? = nil,
        hostSupportsCoordinatorSend: Bool? = nil,
        hostSupportsLocalFilePreview: Bool? = nil,
        hostSupportsTasks: Bool? = nil,
        hostSnapshotStamp: Date? = nil
    ) {
        let removedConversation = selectedConversationID.flatMap { conversation(id: $0) }
        let coordinatorWorkspaceID = snapshot.coordinator?.id
        if let hostSupportsSubspaceDone {
            self.hostSupportsSubspaceDone = hostSupportsSubspaceDone
        }
        if let hostSupportsConversationFlag {
            self.hostSupportsConversationFlag = hostSupportsConversationFlag
        }
        if let hostSupportsSessionStart {
            self.hostSupportsSessionStart = hostSupportsSessionStart
        }
        if let hostSupportsTaskCreate {
            self.hostSupportsTaskCreate = hostSupportsTaskCreate
        }
        if let hostSupportsConversationClose {
            self.hostSupportsConversationClose = hostSupportsConversationClose
        }
        if let hostSupportsTaskActions {
            self.hostSupportsTaskActions = hostSupportsTaskActions
        }
        if let hostSupportsCoordinatorSend {
            self.hostSupportsCoordinatorSend = hostSupportsCoordinatorSend
        }
        if let hostSupportsLocalFilePreview {
            self.hostSupportsLocalFilePreview = hostSupportsLocalFilePreview
        }
        if let hostSupportsTasks {
            self.hostSupportsTasks = hostSupportsTasks
        }
        // The same Mac snapshot is presented again whenever the connection
        // state changes, with fresh ages, so equality cannot tell a new one.
        // The Mac stamps each snapshot; callers without a stamp replace the
        // snapshot outright.
        if hostSnapshotStamp == nil || hostSnapshotStamp != self.hostSnapshotStamp {
            hostSnapshotOrdinal += 1
        }
        self.hostSnapshotStamp = hostSnapshotStamp
        noteTasksLeavingBoard(from: hostSnapshot.taskBoard, to: newSnapshot.taskBoard)
        hostSnapshot = newSnapshot
        reconcilePendingSubspaceDone()
        reconcilePendingConversationFlag()
        reconcileClosingConversations()
        reconcileStartedMerges()
        presentSnapshot()
        self.connectionState = connectionState
        self.freshness = freshness
        self.latestTransportFailure = latestTransportFailure

        if let removedConversation, conversation(id: removedConversation.id) == nil {
            selectConversation(nil)
            // The Coordinator tab says itself when the coordinator stops,
            // and shows the new session when it restarts.
            if removedConversation.workspaceID != coordinatorWorkspaceID {
                removedSelectionMessage = "\(removedConversation.title) is no longer available on your Mac."
            }
        }
    }

    // MARK: - Subspace done

    /// The done checkbox works only against a live Mac that accepts the
    /// change. Otherwise rows show their last-known mark read-only.
    var canMarkSubspacesDone: Bool {
        hostSupportsSubspaceDone && freshness == .live
    }

    func setHostSupportsSubspaceDone(_ isSupported: Bool) {
        hostSupportsSubspaceDone = isSupported
    }

    /// Whether a done change is still waiting on the Mac.
    var hasPendingSubspaceDone: Bool {
        pendingSubspaceDone.isEmpty == false
    }

    // MARK: - Flag for Later

    /// The flag works only against a live Mac that accepts the change from
    /// this device; otherwise rows show their last-known mark read-only.
    var canFlagConversations: Bool {
        hostSupportsConversationFlag && freshness == .live
    }

    func setHostSupportsConversationFlag(_ isSupported: Bool) {
        hostSupportsConversationFlag = isSupported
    }

    var hasPendingConversationFlag: Bool {
        pendingConversationFlag.isEmpty == false
    }

    func installConversationFlag(
        _ send: @escaping @MainActor (UUID, Bool) async -> SubspaceDoneOutcome
    ) {
        sendConversationFlag = send
    }

    /// Shows the flag at once, then asks the Mac, exactly as a done change.
    func setConversationFlag(_ conversationID: UUID, isFlagged: Bool, announces: Bool = true) {
        guard canFlagConversations,
              sendConversationFlag != nil || runtimeMode == .fixture,
              let conversation = conversation(id: conversationID),
              conversation.isFlaggedForLater != isFlagged else { return }
        subspaceDoneNotice = announces
            ? SubspaceDoneNotice(
                kind: .flagChanged(conversationID: conversationID, isFlagged: isFlagged),
                message: isFlagged ? "Flagged for later" : "Flag cleared"
            )
            : nil
        guard let sendConversationFlag else {
            hostSnapshot = Self.applyingFlags([conversationID: isFlagged], to: hostSnapshot)
            presentSnapshot()
            return
        }
        pendingConversationFlag[conversationID] = PendingSubspaceDone(
            isDone: isFlagged, sentAtOrdinal: hostSnapshotOrdinal
        )
        presentSnapshot()
        guard conversationsSendingFlag.insert(conversationID).inserted else { return }
        let title = ToasttySessionRowPresentation.title(for: conversation)
        Task { @MainActor [weak self] in
            await self?.sendPendingConversationFlag(conversationID, title: title, using: sendConversationFlag)
        }
    }

    private func sendPendingConversationFlag(
        _ conversationID: UUID,
        title: String,
        using send: @MainActor (UUID, Bool) async -> SubspaceDoneOutcome
    ) async {
        defer {
            conversationsSendingFlag.remove(conversationID)
            reconcilePendingConversationFlag()
            presentSnapshot()
        }
        while let requested = pendingConversationFlag[conversationID]?.isDone {
            let outcome = await send(conversationID, requested)
            guard let pending = pendingConversationFlag[conversationID] else { return }
            if pending.isDone != requested { continue }
            switch outcome {
            case .applied:
                pendingConversationFlag[conversationID]?.isAccepted = true
            case .refused, .failed:
                pendingConversationFlag[conversationID] = nil
                subspaceDoneNotice = SubspaceDoneNotice(
                    kind: .failed,
                    message: outcome == .refused
                        ? "\(title) is no longer running on your Mac."
                        : "Couldn't update \(title). Check the connection to your Mac."
                )
            }
            return
        }
    }

    private func reconcilePendingConversationFlag() {
        pendingConversationFlag = pendingConversationFlag.filter { conversationID, pending in
            guard let conversation = hostSnapshot.activitySessions.first(where: { $0.id == conversationID }) else {
                return false
            }
            if conversationsSendingFlag.contains(conversationID) { return true }
            if conversation.isFlaggedForLater == pending.isDone { return false }
            guard let overrulingOrdinal = pending.overrulingOrdinal else { return true }
            return hostSnapshotOrdinal <= overrulingOrdinal
        }
    }

    private static func applyingFlags(_ flags: [UUID: Bool], to snapshot: MobileHomeSnapshot) -> MobileHomeSnapshot {
        guard flags.isEmpty == false else { return snapshot }
        return snapshot.withWorkspaces(snapshot.workspaces.map { workspace in
            guard workspace.conversations.contains(where: { flags[$0.id] != nil }) else { return workspace }
            return workspace.withConversations(workspace.conversations.map { conversation in
                flags[conversation.id].map(conversation.withFlaggedForLater) ?? conversation
            })
        })
    }

    // MARK: - Close session

    /// Close works only against a live Mac that accepts it from this device.
    var canCloseConversations: Bool {
        hostSupportsConversationClose && freshness == .live
    }

    func setHostSupportsConversationClose(_ isSupported: Bool) {
        hostSupportsConversationClose = isSupported
    }

    func installConversationClose(
        _ send: @escaping @MainActor (UUID, ConversationClosePermissions) async -> ConversationCloseOutcome
    ) {
        sendConversationClose = send
    }

    /// Hides the row at once, then asks the Mac. Without permission, a working
    /// agent or a workspace's only tab comes back as `closeConfirmation` for
    /// the user to decide.
    func closeConversation(_ conversationID: UUID, permissions: ConversationClosePermissions = .init()) {
        guard canCloseConversations,
              sendConversationClose != nil || runtimeMode == .fixture,
              closingConversationIDs.contains(conversationID) == false,
              let conversation = conversation(id: conversationID) else { return }
        closeConfirmation = nil
        let title = ToasttySessionRowPresentation.title(for: conversation)
        let workspace = (id: conversation.workspaceID, title: conversation.workspaceTitle)
        guard let sendConversationClose else {
            // Fixtures have no Mac, so they ask as the Mac would for an agent
            // that is still working.
            if permissions.stopIfBusy == false, [.working, .needsApproval].contains(conversation.state.bucket) {
                closeConfirmation = ConversationCloseConfirmation(id: conversationID, title: title, reason: .agentRunning)
                return
            }
            hostSnapshot = Self.removingConversations([conversationID], from: hostSnapshot)
            presentSnapshot()
            subspaceDoneNotice = SubspaceDoneNotice(kind: .sessionClosed, message: "Closed \(title)")
            return
        }
        closingConversationIDs.insert(conversationID)
        presentSnapshot()
        Task { @MainActor [weak self] in
            let outcome = await sendConversationClose(conversationID, permissions)
            self?.finishConversationClose(conversationID, title: title, workspace: workspace, outcome: outcome)
        }
    }

    func confirmConversationClose() {
        guard let closeConfirmation else { return }
        closeConversation(closeConfirmation.id, permissions: closeConfirmation.permissions)
    }

    func cancelConversationClose() {
        closeConfirmation = nil
    }

    private func finishConversationClose(
        _ conversationID: UUID,
        title: String,
        workspace: (id: UUID, title: String),
        outcome: ConversationCloseOutcome
    ) {
        defer { presentSnapshot() }
        guard outcome != .closed else {
            reconcileClosingConversations()
            subspaceDoneNotice = SubspaceDoneNotice(kind: .sessionClosed, message: "Closed \(title)")
            return
        }
        closingConversationIDs.remove(conversationID)
        // The Mac's snapshot already dropped the session, so the close took
        // effect whatever the reply said, as when the reply was lost.
        guard hostSnapshot.workspaces.contains(where: { $0.conversations.contains { $0.id == conversationID } }) else {
            return
        }
        let failureMessage: String?
        switch outcome {
        case .closed, .notFound:
            // A missing session is already gone; the next snapshot drops it.
            failureMessage = nil
        case .confirmationRequired:
            closeConfirmation = ConversationCloseConfirmation(id: conversationID, title: title, reason: .agentRunning)
            failureMessage = nil
        case .workspaceConfirmationRequired:
            closeConfirmation = ConversationCloseConfirmation(
                id: conversationID, title: title,
                reason: .closesWorkspace(workspaceID: workspace.id, workspaceTitle: workspace.title)
            )
            failureMessage = nil
        case .unsavedDocument:
            failureMessage = "\(title)'s tab on your Mac has a document with unsaved changes. Save or close it there first."
        case .sessionWritesDisabled:
            failureMessage = "Your Mac doesn't accept changes to \(title) from this device."
        case .failed:
            failureMessage = "Couldn't close \(title). Check the connection to your Mac."
        }
        if let failureMessage {
            subspaceDoneNotice = SubspaceDoneNotice(kind: .failed, message: failureMessage)
        }
    }

    private func reconcileClosingConversations() {
        guard closingConversationIDs.isEmpty == false else { return }
        let listedIDs = Set(hostSnapshot.workspaces.lazy.flatMap(\.conversations).map(\.id))
        closingConversationIDs.formIntersection(listedIDs)
    }

    private static func removingConversations(
        _ conversationIDs: Set<UUID>,
        from snapshot: MobileHomeSnapshot
    ) -> MobileHomeSnapshot {
        guard conversationIDs.isEmpty == false else { return snapshot }
        return snapshot.withWorkspaces(snapshot.workspaces.map { workspace in
            guard workspace.conversations.contains(where: { conversationIDs.contains($0.id) }) else {
                return workspace
            }
            return workspace.withConversations(
                workspace.conversations.filter { conversationIDs.contains($0.id) == false }
            )
        })
    }

    // MARK: - New session

    /// New sessions start only against a live Mac that accepts them from
    /// this device. Whether this device's start permission is on is a
    /// separate answer that the start options carry.
    var canStartSessions: Bool {
        hostSupportsSessionStart && freshness == .live
    }

    /// Where a new session from Home starts: the workspace of the last
    /// session this phone started, while the Mac still lists it, otherwise
    /// the workspace Home lists first.
    func defaultSessionStartWorkspace(lastUsed: UUID?) -> MobileWorkspace? {
        // A session does not start in the coordinator's workspace, which
        // the workspace list leaves out.
        lastUsed.flatMap(workspace(id:)).flatMap { $0.id == snapshot.coordinator?.id ? nil : $0 }
            ?? snapshot.topLevelWorkspaces.first
    }

    func sessionStartWorkspaces(keeping keptWorkspaceIDs: Set<UUID>) -> [ToasttyNewSessionWorkspace] {
        snapshot.topLevelWorkspaces.flatMap { workspace in
            [ToasttyNewSessionWorkspace(id: workspace.id, title: workspace.title, parentTitle: nil)]
                + snapshot.subspaceRows(of: workspace.id)
                .filter { keptWorkspaceIDs.contains($0.id) }
                .map { ToasttyNewSessionWorkspace(id: $0.id, title: $0.workspace.title, parentTitle: workspace.title) }
        }
    }

    func setHostSupportsSessionStart(_ isSupported: Bool) {
        hostSupportsSessionStart = isSupported
    }

    func installSessionStart(
        options: @escaping @MainActor (UUID) async -> ToasttySessionStartOptionsOutcome,
        start: @escaping @MainActor (RemoteSessionStartRequest) async -> ToasttySessionStartOutcome
    ) {
        loadSessionStartOptions = options
        sendSessionStart = start
    }

    func sessionStartOptions(workspaceID: UUID) async -> ToasttySessionStartOptionsOutcome {
        if let loadSessionStartOptions {
            return await loadSessionStartOptions(workspaceID)
        }
        guard runtimeMode == .fixture else { return .unreachable }
        return .loaded(ToasttyMobileFixture.sessionStartOptions(for: workspace(id: workspaceID)))
    }

    func startSession(_ request: RemoteSessionStartRequest) async -> ToasttySessionStartOutcome {
        if let sendSessionStart {
            return await sendSessionStart(request)
        }
        guard runtimeMode == .fixture else { return .unconfirmed }
        return await startFixtureSession(request)
    }

    /// Says that a started session has not reached the list yet, for when
    /// the phone gives up waiting to open it.
    func announceStartedSessionPending(agentName: String) {
        subspaceDoneNotice = SubspaceDoneNotice(
            kind: .sessionStarted,
            message: "\(agentName) started on your Mac. The session will appear in the list."
        )
    }

    /// Fixture mode has no Mac, so a start adds the session to the snapshot
    /// itself after a short pause that stands in for the launch.
    private func startFixtureSession(_ request: RemoteSessionStartRequest) async -> ToasttySessionStartOutcome {
        try? await Task.sleep(for: .milliseconds(600))
        let options = ToasttyMobileFixture.sessionStartOptions(for: workspace(id: request.workspaceID))
        guard let workspace = hostSnapshot.workspaces.first(where: { $0.id == request.workspaceID }) else {
            return .answered(.rejected(reason: .workspaceNotFound))
        }
        guard let agent = options.agents.first(where: { $0.profileID == request.profileID }),
              agent.availability == .available else {
            return .answered(.rejected(reason: .agentUnavailable))
        }
        let conversation = ToasttyMobileFixture.startedConversation(
            id: UUID(),
            request: request,
            agentDisplayName: agent.displayName,
            workspace: workspace
        )
        hostSnapshot = hostSnapshot.withWorkspaces(hostSnapshot.workspaces.map {
            $0.id == workspace.id ? $0.withConversations([conversation] + $0.conversations) : $0
        })
        presentSnapshot()
        return .answered(.started(conversationID: RemoteConversationID(rawValue: conversation.id)))
    }

    // MARK: - New task

    /// New tasks go only to a live Mac that accepts them from this device.
    /// Whether this device's start permission is on is a separate answer
    /// that the create options carry.
    var canCreateTasks: Bool {
        hostSupportsTaskCreate && freshness == .live
    }

    /// A fixture launch with this set to "unsupported" stands in for a Mac
    /// without task creation.
    private static var fixtureSupportsTaskCreate: Bool {
#if DEBUG
        ProcessInfo.processInfo.environment["TOASTTY_MOBILE_FIXTURE_TASK_CREATE"] != "unsupported"
#else
        true
#endif
    }

    func setHostSupportsTaskCreate(_ isSupported: Bool) {
        hostSupportsTaskCreate = isSupported
    }

    func installTaskCreate(
        options: @escaping @MainActor () async -> ToasttyTaskCreateOptionsOutcome,
        create: @escaping @MainActor (RemoteTaskCreateRequest) async -> ToasttyTaskCreateOutcome
    ) {
        loadTaskCreateOptions = options
        sendTaskCreate = create
    }

    func taskCreateOptions() async -> ToasttyTaskCreateOptionsOutcome {
        if let loadTaskCreateOptions {
            return await loadTaskCreateOptions()
        }
        guard runtimeMode == .fixture else { return .unreachable }
        var options = ToasttyMobileFixture.taskCreateOptions(workspaces: hostSnapshot.topLevelWorkspaces)
        // As the Mac does: the coordinator's state while it has one.
        if hostSupportsCoordinatorSend, hostSnapshot.coordinator != nil {
            options.coordinator = RemoteCoordinatorSendState(
                agent: hostSnapshot.coordinatorConversation == nil ? .notRunning : .running,
                waitingCount: fixtureCoordinatorWaitingCount
            )
        }
        return .loaded(options)
    }

    func createTask(_ request: RemoteTaskCreateRequest) async -> ToasttyTaskCreateOutcome {
        if let sendTaskCreate {
            return await sendTaskCreate(request)
        }
        guard runtimeMode == .fixture else { return .unconfirmed }
        // A pause that stands in for the Mac saving the task.
        try? await Task.sleep(for: .milliseconds(400))
        guard hostSnapshot.topLevelWorkspaces.contains(where: { $0.id == request.workspaceID }) else {
            return .answered(.rejected(reason: .workspaceNotFound, message: nil))
        }
        fixtureCreatedTasks.append(request)
        return .answered(.created(taskID: UUID()))
    }

    // MARK: - Message to the coordinator

    /// Messages to the coordinator go only to a live Mac that takes them
    /// from this device. The create options say whether it has a
    /// coordinator now.
    var supportsCoordinatorSend: Bool {
        hostSupportsCoordinatorSend && freshness == .live
    }

    /// Home asks the user to update the Mac while a live Mac from before
    /// tasks sends no task board.
    var asksToUpdateMacForTasks: Bool {
        hostSupportsTasks == false && freshness == .live && snapshot.taskBoard == nil
    }

    /// `TOASTTY_MOBILE_FIXTURE_COORDINATOR_ENDED` plays a Mac whose
    /// coordinator's agent ended by itself: `resumable` with a conversation
    /// to go on with, `read-only` the same on a phone without send access,
    /// and `restart-only` without a transcript. Use it with the
    /// `not-running` coordinator fixture.
    private static var fixtureCoordinatorEndedAgent: ToasttyCoordinatorEndedAgent? {
#if DEBUG
        let reason = "Claude Code ended (status 9)."
        let conversation = RemoteConversationID(rawValue: ToasttyMobileFixture.coordinatorConversationID)
        return switch ProcessInfo.processInfo.environment["TOASTTY_MOBILE_FIXTURE_COORDINATOR_ENDED"] {
        case "resumable":
            ToasttyCoordinatorEndedAgent(reason: reason, resumableConversationID: conversation, mayResume: true)
        case "read-only":
            ToasttyCoordinatorEndedAgent(reason: reason, resumableConversationID: conversation, mayResume: false)
        case "restart-only":
            ToasttyCoordinatorEndedAgent(reason: reason, resumableConversationID: nil, mayResume: true)
        default:
            nil
        }
#else
        nil
#endif
    }

    /// `unsupported` plays a Mac from before tasks.
    private static var fixtureSupportsTasks: Bool {
#if DEBUG
        ProcessInfo.processInfo.environment["TOASTTY_MOBILE_FIXTURE_HOST_TASKS"] != "unsupported"
#else
        true
#endif
    }

    /// A fixture launch with this set to "unsupported" stands in for a Mac
    /// with a coordinator that cannot take a message from the phone, such
    /// as one from before the phone could send to it.
    private static var fixtureSupportsCoordinatorSend: Bool {
#if DEBUG
        ProcessInfo.processInfo.environment["TOASTTY_MOBILE_FIXTURE_COORDINATOR_SEND"] != "unsupported"
#else
        true
#endif
    }

    private func noteTasksLeavingBoard(from old: MobileTaskBoard?, to new: MobileTaskBoard?) {
        var leaving: [UUID: RemoteTaskSummary] = [:]
        if let new, let revision = new.finishedTasksRevision, revision != finishedTasks.revision {
            leaving = tasksLeavingBoard
            for task in old?.tasks ?? [] where task.hasRecord { leaving[task.id] = task }
            for task in new.tasks { leaving[task.id] = nil }
        }
        if leaving != tasksLeavingBoard { tasksLeavingBoard = leaving }
    }

    func setHostSupportsCoordinatorSend(_ isSupported: Bool) {
        hostSupportsCoordinatorSend = isSupported
    }

    func setHostSupportsLocalFilePreview(_ isSupported: Bool) {
        hostSupportsLocalFilePreview = isSupported
    }

    /// The fixture Mac's finished tasks; `none` plays a Mac that shares
    /// none, and `undated` one that shares them without `doneAt`.
    private static var fixtureFinishedTasks: ToasttyFinishedTasks {
        ToasttyFinishedTasks(fixtureFinishedAnswer())
    }

    /// The fixture Mac's answer for its finished tasks, with the tasks that
    /// the phone archived first, as a Mac lists an archived task.
    static func fixtureFinishedAnswer(archived: [RemoteFinishedTask] = []) -> RemoteFinishedTasks? {
#if DEBUG
        switch ProcessInfo.processInfo.environment["TOASTTY_MOBILE_FIXTURE_FINISHED_TASKS"] {
        case "none":
            return nil
        case "undated":
            var finished = ToasttyMobileFixture.finishedTasks
            for index in finished.tasks.indices { finished.tasks[index].doneAt = nil }
            return finished
        default:
            var finished = ToasttyMobileFixture.finishedTasks
            if ToasttyMobileRootView.fixtureCoordinatorStoppedCards {
                finished.tasks.append(ToasttyMobileFixture.releaseFinishedTask)
            }
            if archived.isEmpty == false {
                finished.tasks = archived + finished.tasks
                finished.revision += "-\(archived.count)"
            }
            return finished
        }
#else
        nil
#endif
    }

    private static var fixtureSupportsLocalFilePreview: Bool {
#if DEBUG
        ProcessInfo.processInfo.environment["TOASTTY_MOBILE_FIXTURE_FILE_PREVIEW"] != "unsupported"
#else
        true
#endif
    }

    func installCoordinatorSend(
        _ send: @escaping @MainActor (RemoteCoordinatorSendRequest) async -> ToasttyCoordinatorSendOutcome
    ) {
        sendCoordinatorMessage = send
    }

    func sendToCoordinator(_ request: RemoteCoordinatorSendRequest) async -> ToasttyCoordinatorSendOutcome {
        if let sendCoordinatorMessage {
            return await sendCoordinatorMessage(request)
        }
        guard runtimeMode == .fixture else { return .unconfirmed }
        // A pause that stands in for the Mac copying the files.
        try? await Task.sleep(for: .milliseconds(400))
        guard hostSnapshot.coordinator != nil else {
            return .answered(.rejected(reason: .noCoordinator, message: nil))
        }
        // As the Mac does, a repeat sends nothing new.
        if fixtureCoordinatorMessages.contains(where: { $0.clientRequestID == request.clientRequestID }) == false {
            fixtureCoordinatorMessages.append(request)
        }
        let result: RemoteCoordinatorSendResult = switch hostSnapshot.coordinatorMark {
        case .notRunning?: .waiting(reason: .notRunning)
        case .working?, .needsApproval?: .waiting(reason: .working)
        case .quiet?, .unread?, .error?, nil: .sent
        }
        return .answered(result)
    }

    /// Messages that wait in the fixture Mac's coordinator queue: those a
    /// coordinator that does not run or works could not take yet.
    private var fixtureCoordinatorWaitingCount: Int {
        switch hostSnapshot.coordinatorMark {
        case .notRunning?, .working?, .needsApproval?: fixtureCoordinatorMessages.count
        case .quiet?, .unread?, .error?, nil: 0
        }
    }

    /// Says that the coordinator has the message, or why the Mac keeps it.
    func announceCoordinatorSend(_ result: RemoteCoordinatorSendResult) {
        subspaceDoneNotice = SubspaceDoneNotice(
            kind: .coordinatorMessage,
            message: ToasttyNewTaskModel.sentNotice(result)
        )
    }

    /// Says that the Mac has the task. Its task space appears in the list
    /// once setup makes it.
    func announceTaskCreated() {
        subspaceDoneNotice = SubspaceDoneNotice(
            kind: .taskCreated,
            message: "Task saved on your Mac. It's setting up now."
        )
    }

    func installSubspaceDone(
        _ send: @escaping @MainActor (UUID, Bool) async -> SubspaceDoneOutcome
    ) {
        sendSubspaceDone = send
    }

    /// Shows the change at once, then asks the Mac. The Mac's snapshot
    /// confirms it; a refusal or failure puts the row back and says so.
    func setSubspaceDone(_ workspaceID: UUID, isDone: Bool, announces: Bool = true) {
        guard canMarkSubspacesDone,
              sendSubspaceDone != nil || runtimeMode == .fixture,
              let row = snapshot.subspaceRow(id: workspaceID),
              row.workspace.isDone != isDone,
              isDone == false || row.workspace.acceptsDoneMark else { return }
        subspaceDoneNotice = announces
            ? SubspaceDoneNotice(
                kind: .changed(workspaceID: workspaceID, isDone: isDone),
                message: isDone ? "Marked done" : "Marked not done"
            )
            : nil
        guard let sendSubspaceDone else {
            // Fixture mode: there is no Mac, so the change is the snapshot.
            hostSnapshot = hostSnapshot.withWorkspaces(hostSnapshot.workspaces.map {
                $0.id == workspaceID ? $0.withDone(isDone) : $0
            })
            presentSnapshot()
            return
        }
        // Stamped when the user asks, not when the request goes out, so a
        // snapshot that arrives in between counts as after the request.
        pendingSubspaceDone[workspaceID] = PendingSubspaceDone(isDone: isDone, sentAtOrdinal: hostSnapshotOrdinal)
        presentSnapshot()
        guard subspacesSendingDone.insert(workspaceID).inserted else {
            // The request already on its way finishes first; its loop then
            // sends this newer state.
            return
        }
        let title = row.workspace.title
        Task { @MainActor [weak self] in
            await self?.sendPendingSubspaceDone(workspaceID, title: title, using: sendSubspaceDone)
        }
    }

    private func sendPendingSubspaceDone(
        _ workspaceID: UUID,
        title: String,
        using send: @MainActor (UUID, Bool) async -> SubspaceDoneOutcome
    ) async {
        defer {
            subspacesSendingDone.remove(workspaceID)
            reconcilePendingSubspaceDone()
            presentSnapshot()
        }
        while let requested = pendingSubspaceDone[workspaceID]?.isDone {
            let outcome = await send(workspaceID, requested)
            guard let pending = pendingSubspaceDone[workspaceID] else { return }
            // The user changed their mind while this was on its way.
            if pending.isDone != requested { continue }
            switch outcome {
            case .applied:
                pendingSubspaceDone[workspaceID]?.isAccepted = true
            case .refused, .failed:
                pendingSubspaceDone[workspaceID] = nil
                subspaceDoneNotice = SubspaceDoneNotice(
                    kind: .failed,
                    message: outcome == .refused
                        ? "\(title) can't be marked done right now."
                        : "Couldn't update \(title). Check the connection to your Mac."
                )
            }
            return
        }
    }

    /// Drops pending states the Mac's snapshot has caught up with or
    /// overruled. A subspace with a request on its way keeps its pending
    /// state, since the snapshot may predate that request.
    private func reconcilePendingSubspaceDone() {
        pendingSubspaceDone = pendingSubspaceDone.filter { workspaceID, pending in
            guard let workspace = hostSnapshot.workspaces.first(where: { $0.id == workspaceID }) else {
                return false
            }
            if subspacesSendingDone.contains(workspaceID) { return true }
            if workspace.isDone == pending.isDone { return false }
            guard let overrulingOrdinal = pending.overrulingOrdinal else { return true }
            return hostSnapshotOrdinal <= overrulingOrdinal
        }
    }

    func undoSubspaceDoneNotice() {
        switch subspaceDoneNotice?.kind {
        case .changed(let workspaceID, let isDone)?:
            subspaceDoneNotice = nil
            setSubspaceDone(workspaceID, isDone: !isDone, announces: false)
        case .flagChanged(let conversationID, let isFlagged)?:
            subspaceDoneNotice = nil
            setConversationFlag(conversationID, isFlagged: !isFlagged, announces: false)
        case .sessionStarted?, .taskCreated?, .coordinatorMessage?, .sessionClosed?, .taskAction?, .failed?, nil:
            break
        }
    }

    func dismissSubspaceDoneNotice(_ notice: SubspaceDoneNotice) {
        if subspaceDoneNotice?.id == notice.id {
            subspaceDoneNotice = nil
        }
    }

    /// Fixture mode has no Mac, so a task action changes the snapshot
    /// itself.
    func applyFixtureHostSnapshot(_ transform: (MobileHomeSnapshot) -> MobileHomeSnapshot) {
        guard runtimeMode == .fixture else { return }
        hostSnapshot = transform(hostSnapshot)
        reconcileStartedMerges()
        presentSnapshot()
    }

    /// Marks a merge that the user started here. Returns the mark for
    /// `endMergeRequest`.
    func beginMerge(of taskID: UUID) -> UUID {
        let mark = UUID()
        startedMerges[taskID] = mark
        return mark
    }

    /// The request ended. A merge that the Mac started stays marked until
    /// the board shows it, for a limited time: a merge that stops at once
    /// may never show there.
    func endMergeRequest(of taskID: UUID, mark: UUID, started: Bool) {
        guard started else { return dropStartedMerge(of: taskID, mark: mark) }
        Task { @MainActor [weak self, startedMergeLimit] in
            try? await Task.sleep(for: startedMergeLimit)
            self?.dropStartedMerge(of: taskID, mark: mark)
        }
    }

    private func dropStartedMerge(of taskID: UUID, mark: UUID) {
        if startedMerges[taskID] == mark { startedMerges[taskID] = nil }
    }

    /// Drops the marks of the merges that the Mac's board shows. The card
    /// then follows the board, also when the merge stops.
    private func reconcileStartedMerges() {
        guard startedMerges.isEmpty == false else { return }
        startedMerges = startedMerges.filter { taskID, _ in
            guard let control = hostSnapshot.taskBoard?.task(id: taskID)?.mergeControl else { return false }
            return (control.kind == .merge || control.kind == .openPullRequest) && control.isMergeStarting != true
        }
    }

    func announceTaskAction(_ message: String) {
        subspaceDoneNotice = SubspaceDoneNotice(kind: .taskAction, message: message)
    }

    private func presentSnapshot() {
        guard pendingSubspaceDone.isEmpty == false || pendingConversationFlag.isEmpty == false
            || closingConversationIDs.isEmpty == false else {
            if snapshot != hostSnapshot { snapshot = hostSnapshot }
            return
        }
        let withDone = hostSnapshot.withWorkspaces(hostSnapshot.workspaces.map { workspace in
            pendingSubspaceDone[workspace.id].map { workspace.withDone($0.isDone) } ?? workspace
        })
        let updated = Self.removingConversations(
            closingConversationIDs,
            from: Self.applyingFlags(pendingConversationFlag.mapValues(\.isDone), to: withDone)
        )
        if snapshot != updated { snapshot = updated }
    }

    func workspace(id: UUID) -> MobileWorkspace? {
        snapshot.workspaces.first { $0.id == id }
    }

    func conversation(id: UUID) -> MobileConversation? {
        if id == selectedConversationID { return selectedConversation }
        return lookupConversation(id)
    }

    func listConversation(id: UUID) -> MobileConversation? {
        lookupConversation(id, in: listSnapshot)
    }

    private func lookupConversation(_ id: UUID) -> MobileConversation? {
        lookupConversation(id, in: snapshot)
    }

    private func lookupConversation(_ id: UUID, in source: MobileHomeSnapshot) -> MobileConversation? {
        source.workspaces
            .lazy
            .flatMap(\.conversations)
            .first { $0.id == id }
    }

    /// Sessions that want the user, for the app badge and the conversation
    /// screen's Next button. Approvals come first because they
    /// block an agent, then errors, then unread finished turns; within a
    /// status, Home's recency order applies. Next excludes its current session.
    func sessionsNeedingAttention(excluding conversationID: UUID? = nil) -> [MobileConversation] {
#if DEBUG
        let trace = ToasttyPerformanceTrace.active
        trace?.record(.attentionListBegan)
        defer { trace?.record(.attentionListEnded) }
#endif
        let doneSubspaceIDs = snapshot.doneSubspaceIDs
        let others = snapshot.activitySessions.filter {
            $0.id != conversationID
                && ($0.state.bucket == .ready && doneSubspaceIDs.contains($0.workspaceID)) == false
        }
        return [MobileSessionBucket.needsApproval, .error, .ready].flatMap { bucket in
            others.filter { $0.state.bucket == bucket }
        }
    }

    var selectedConversationPresentation: SelectedConversationPresentation? {
        get {
            selectedConversationID.map(SelectedConversationPresentation.init(id:))
        }
        set {
            selectConversation(newValue?.id)
        }
    }

    func installConversationLifecycle(
        onOpen: @escaping @MainActor (UUID) -> Void,
        onClose: @escaping @MainActor (UUID) -> Void
    ) {
        onConversationOpened = onOpen
        onConversationClosed = onClose
        if let selectedConversationID {
            onConversationOpened(selectedConversationID)
        }
    }

    func dismissRemovalMessage() {
        removedSelectionMessage = nil
    }

    var connectionNoticeMessage: String? {
        guard freshness != .live else { return nil }
        guard let latestTransportFailure else { return freshness.message }

        let detail = switch latestTransportFailure {
        case .offline:
            "This iPhone appears to be offline. Check its internet connection and make sure Tailscale is connected."
        case .dns:
            "Toastty couldn't find your Mac. Make sure Tailscale is connected on both devices and both are using the same tailnet."
        case .tls:
            "Toastty couldn't establish a secure connection to your Mac. Check Tailscale and confirm the Tailnet hostname in Toastty's Remote Access settings."
        case .cannotConnect, .timedOut, .connectionLost:
            "Toastty can't reach your Mac. Make sure the Mac is awake, Toastty is running, and Remote Access is enabled. If those are already true, restart Toastty."
        case .other:
            "Toastty couldn't connect to your Mac. Check Tailscale on both devices, then make sure Toastty is running with Remote Access enabled. If so, restart Toastty."
        }
        return "\(detail) After making changes, tap Retry or wait for Toastty to try automatically."
    }

    private func selectConversation(_ conversationID: UUID?) {
        guard selectedConversationID != conversationID else { return }
        if let selectedConversationID {
            onConversationClosed(selectedConversationID)
        }
        if conversationID == nil {
            coveredListSnapshot = nil
        } else if selectedConversationID == nil {
            coveredListSnapshot = snapshot
        }
        selectedConversationID = conversationID
        selectedConversation = conversationID.flatMap(lookupConversation)
        if let conversationID {
            onConversationOpened(conversationID)
        }
    }

    private static func freshness(for state: MobileConnectionState) -> LiveProjectionFreshness {
        switch state {
        case .live: .live
        case .reconnecting: .reconnecting
        case .offline: .unreachable
        }
    }
}
