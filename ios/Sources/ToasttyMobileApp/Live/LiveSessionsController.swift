import ConversationUI
import Foundation
import Observation
import RemoteProtocol
import ToasttyMobileDomain

enum LiveConnectionTerminal: Equatable, Sendable {
    case requiresAuthentication
    case authorizationDenied
    case incompatibleProtocol(version: String)
}

protocol LiveConnectionRuntime: Sendable {
    func currentCoordinatorState() async -> ConnectionCoordinator.State
    func coordinatorStates() async -> AsyncStream<ConnectionCoordinator.State>
    func sessionsStates() async -> AsyncStream<SessionsRuntime.State>
    func connectIfNeeded() async
    func resume(lifecycleSequence: UInt64, backgroundedAt: ContinuousClock.Instant?) async
    /// Returns the remaining retention grace when the stream stays open.
    func enterBackground(lifecycleSequence: UInt64) async -> Duration?
    func restart() async
    func suspend() async
    func openConversation(
        _ conversationID: RemoteConversationID, history: ConversationRuntime.History?
    ) async -> ConversationRuntime
    func closeConversation(_ conversationID: RemoteConversationID) async
    func loadOlder(_ conversationID: RemoteConversationID) async
    func updateDeviceScopes(_ scopes: [RemoteDeviceScope]) async
    func sendMessage(
        conversationID: RemoteConversationID,
        text: String,
        composerStamp: ConversationComposerStamp
    ) async -> ConversationSendOutcome
    func sendMessage(
        conversationID: RemoteConversationID,
        text: String,
        attachments: [RemoteMessageAttachment],
        composerStamp: ConversationComposerStamp
    ) async -> ConversationSendOutcome
    func answerQuestion(
        _ request: RemoteQuestionAnswerRequest
    ) async throws -> RemoteQuestionAnswerResult
    func dismissSendReceipt(
        conversationID: RemoteConversationID,
        clientRequestID: String
    ) async
    func acknowledgeConversationRead(
        _ request: RemoteConversationReadAcknowledgementRequest
    ) async throws -> RemoteConversationReadAcknowledgementResponse?
    func setWorkspaceDone(
        _ request: RemoteWorkspaceDoneRequest
    ) async throws -> RemoteWorkspaceDoneResponse?
    func setConversationFlag(
        _ request: RemoteConversationFlagRequest
    ) async throws -> RemoteConversationFlagResponse?
    func closeConversation(
        _ request: RemoteConversationCloseRequest
    ) async throws -> RemoteConversationCloseResponse?
    func updateQueue(
        _ request: RemoteConversationQueueUpdateRequest
    ) async throws -> RemoteConversationQueueUpdateResponse?
    func interrupt(
        _ request: RemoteConversationInterruptRequest
    ) async throws -> RemoteConversationInterruptResponse?
    func releaseLocalDraft(
        _ request: RemoteConversationLocalDraftReleaseRequest
    ) async throws -> RemoteConversationLocalDraftReleaseResponse?
    func sessionStartOptions(
        _ request: RemoteSessionStartOptionsRequest
    ) async throws -> RemoteSessionStartOptionsResponse?
    func startSession(
        _ request: RemoteSessionStartRequest
    ) async throws -> RemoteSessionStartResponse?
    func taskAction(
        _ request: RemoteTaskActionRequest
    ) async throws -> RemoteTaskActionResponse?
    func taskArchiveCheck(
        _ request: RemoteTaskArchiveCheckRequest
    ) async throws -> RemoteTaskArchiveCheckResponse?
    func taskCreateOptions(
        _ request: RemoteTaskCreateOptionsRequest
    ) async throws -> RemoteTaskCreateOptionsResponse?
    func createTask(
        _ request: RemoteTaskCreateRequest
    ) async throws -> RemoteTaskCreateResponse?
    func sendToCoordinator(
        _ request: RemoteCoordinatorSendRequest
    ) async throws -> RemoteCoordinatorSendResponse?
    func readCoordinatorChat(
        _ request: RemoteCoordinatorChatReadRequest
    ) async throws -> RemoteCoordinatorChatReadResponse?
    func coordinatorQuietDigests() async throws -> RemoteCoordinatorQuietDigests?
    func coordinatorQueue() async throws -> RemoteCoordinatorQueue?
    func finishedTasks() async throws -> RemoteFinishedTasks?
    func coordinatorCardMessages() async throws -> RemoteCoordinatorCardMessages?
}

extension LiveConnectionRuntime {
    func updateQueue(
        _ request: RemoteConversationQueueUpdateRequest
    ) async throws -> RemoteConversationQueueUpdateResponse? {
        nil
    }

    func interrupt(
        _ request: RemoteConversationInterruptRequest
    ) async throws -> RemoteConversationInterruptResponse? {
        nil
    }

    func releaseLocalDraft(
        _ request: RemoteConversationLocalDraftReleaseRequest
    ) async throws -> RemoteConversationLocalDraftReleaseResponse? {
        nil
    }

    func setWorkspaceDone(
        _ request: RemoteWorkspaceDoneRequest
    ) async throws -> RemoteWorkspaceDoneResponse? {
        nil
    }

    func setConversationFlag(
        _ request: RemoteConversationFlagRequest
    ) async throws -> RemoteConversationFlagResponse? {
        nil
    }

    func closeConversation(
        _ request: RemoteConversationCloseRequest
    ) async throws -> RemoteConversationCloseResponse? {
        nil
    }

    func sessionStartOptions(
        _ request: RemoteSessionStartOptionsRequest
    ) async throws -> RemoteSessionStartOptionsResponse? {
        nil
    }

    func startSession(
        _ request: RemoteSessionStartRequest
    ) async throws -> RemoteSessionStartResponse? {
        nil
    }

    func taskAction(
        _ request: RemoteTaskActionRequest
    ) async throws -> RemoteTaskActionResponse? {
        nil
    }

    func taskArchiveCheck(
        _ request: RemoteTaskArchiveCheckRequest
    ) async throws -> RemoteTaskArchiveCheckResponse? {
        nil
    }

    func taskCreateOptions(
        _ request: RemoteTaskCreateOptionsRequest
    ) async throws -> RemoteTaskCreateOptionsResponse? {
        nil
    }

    func createTask(
        _ request: RemoteTaskCreateRequest
    ) async throws -> RemoteTaskCreateResponse? {
        nil
    }

    func sendToCoordinator(
        _ request: RemoteCoordinatorSendRequest
    ) async throws -> RemoteCoordinatorSendResponse? {
        nil
    }

    func readCoordinatorChat(
        _ request: RemoteCoordinatorChatReadRequest
    ) async throws -> RemoteCoordinatorChatReadResponse? {
        nil
    }

    func coordinatorQuietDigests() async throws -> RemoteCoordinatorQuietDigests? {
        nil
    }

    func coordinatorQueue() async throws -> RemoteCoordinatorQueue? {
        nil
    }

    func finishedTasks() async throws -> RemoteFinishedTasks? {
        nil
    }

    func coordinatorCardMessages() async throws -> RemoteCoordinatorCardMessages? {
        nil
    }

    func sendMessage(
        conversationID: RemoteConversationID,
        text: String,
        attachments: [RemoteMessageAttachment],
        composerStamp: ConversationComposerStamp
    ) async -> ConversationSendOutcome {
        guard attachments.isEmpty else { return .notEnqueued(.attachmentsUnsupported) }
        return await sendMessage(conversationID: conversationID, text: text, composerStamp: composerStamp)
    }

    func answerQuestion(
        _ request: RemoteQuestionAnswerRequest
    ) async throws -> RemoteQuestionAnswerResult {
        .rejected(reason: .unsupported)
    }
}

struct ConnectionCoordinatorLiveRuntime: LiveConnectionRuntime {
    let coordinator: ConnectionCoordinator

    func currentCoordinatorState() async -> ConnectionCoordinator.State {
        await coordinator.currentState()
    }

    func coordinatorStates() async -> AsyncStream<ConnectionCoordinator.State> {
        await coordinator.states()
    }

    func sessionsStates() async -> AsyncStream<SessionsRuntime.State> {
        let sessions = await coordinator.sessionProjection()
        return await sessions.states()
    }

    func connectIfNeeded() async {
        await coordinator.connectIfNeeded()
    }

    func resume(lifecycleSequence: UInt64, backgroundedAt: ContinuousClock.Instant?) async {
        await coordinator.resume(lifecycleSequence: lifecycleSequence, backgroundedAt: backgroundedAt)
    }

    func enterBackground(lifecycleSequence: UInt64) async -> Duration? {
        await coordinator.enterBackground(lifecycleSequence: lifecycleSequence)
    }

    func restart() async {
        await coordinator.restart()
    }

    func suspend() async {
        await coordinator.suspend()
    }

    func openConversation(
        _ conversationID: RemoteConversationID, history: ConversationRuntime.History?
    ) async -> ConversationRuntime {
        await coordinator.openConversation(conversationID, history: history)
    }

    func closeConversation(_ conversationID: RemoteConversationID) async {
        await coordinator.closeConversation(conversationID)
    }

    func loadOlder(_ conversationID: RemoteConversationID) async {
        await coordinator.loadOlder(conversationID)
    }

    func updateDeviceScopes(_ scopes: [RemoteDeviceScope]) async {
        await coordinator.updateDeviceScopes(scopes)
    }

    func sendMessage(
        conversationID: RemoteConversationID,
        text: String,
        composerStamp: ConversationComposerStamp
    ) async -> ConversationSendOutcome {
        await coordinator.sendMessage(
            conversationID: conversationID,
            text: text,
            composerStamp: composerStamp
        )
    }

    func sendMessage(
        conversationID: RemoteConversationID,
        text: String,
        attachments: [RemoteMessageAttachment],
        composerStamp: ConversationComposerStamp
    ) async -> ConversationSendOutcome {
        await coordinator.sendMessage(conversationID: conversationID, text: text,
                                      attachments: attachments, composerStamp: composerStamp)
    }

    func answerQuestion(
        _ request: RemoteQuestionAnswerRequest
    ) async throws -> RemoteQuestionAnswerResult {
        try await coordinator.answerQuestion(request)
    }

    func dismissSendReceipt(
        conversationID: RemoteConversationID,
        clientRequestID: String
    ) async {
        await coordinator.dismissSendReceipt(
            conversationID: conversationID,
            clientRequestID: clientRequestID
        )
    }

    func acknowledgeConversationRead(
        _ request: RemoteConversationReadAcknowledgementRequest
    ) async throws -> RemoteConversationReadAcknowledgementResponse? {
        try await coordinator.acknowledgeConversationRead(request)
    }

    func setWorkspaceDone(
        _ request: RemoteWorkspaceDoneRequest
    ) async throws -> RemoteWorkspaceDoneResponse? {
        try await coordinator.setWorkspaceDone(request)
    }

    func setConversationFlag(
        _ request: RemoteConversationFlagRequest
    ) async throws -> RemoteConversationFlagResponse? {
        try await coordinator.setConversationFlag(request)
    }

    func closeConversation(
        _ request: RemoteConversationCloseRequest
    ) async throws -> RemoteConversationCloseResponse? {
        try await coordinator.closeConversation(request)
    }

    func updateQueue(
        _ request: RemoteConversationQueueUpdateRequest
    ) async throws -> RemoteConversationQueueUpdateResponse? {
        try await coordinator.updateQueue(request)
    }

    func interrupt(
        _ request: RemoteConversationInterruptRequest
    ) async throws -> RemoteConversationInterruptResponse? {
        try await coordinator.interrupt(request)
    }

    func releaseLocalDraft(
        _ request: RemoteConversationLocalDraftReleaseRequest
    ) async throws -> RemoteConversationLocalDraftReleaseResponse? {
        try await coordinator.releaseLocalDraft(request)
    }

    func sessionStartOptions(
        _ request: RemoteSessionStartOptionsRequest
    ) async throws -> RemoteSessionStartOptionsResponse? {
        try await coordinator.sessionStartOptions(request)
    }

    func startSession(
        _ request: RemoteSessionStartRequest
    ) async throws -> RemoteSessionStartResponse? {
        try await coordinator.startSession(request)
    }

    func taskAction(
        _ request: RemoteTaskActionRequest
    ) async throws -> RemoteTaskActionResponse? {
        try await coordinator.taskAction(request)
    }

    func taskArchiveCheck(
        _ request: RemoteTaskArchiveCheckRequest
    ) async throws -> RemoteTaskArchiveCheckResponse? {
        try await coordinator.taskArchiveCheck(request)
    }

    func taskCreateOptions(
        _ request: RemoteTaskCreateOptionsRequest
    ) async throws -> RemoteTaskCreateOptionsResponse? {
        try await coordinator.taskCreateOptions(request)
    }

    func createTask(
        _ request: RemoteTaskCreateRequest
    ) async throws -> RemoteTaskCreateResponse? {
        try await coordinator.createTask(request)
    }

    func sendToCoordinator(
        _ request: RemoteCoordinatorSendRequest
    ) async throws -> RemoteCoordinatorSendResponse? {
        try await coordinator.sendToCoordinator(request)
    }

    func readCoordinatorChat(
        _ request: RemoteCoordinatorChatReadRequest
    ) async throws -> RemoteCoordinatorChatReadResponse? {
        try await coordinator.readCoordinatorChat(request)
    }

    func coordinatorQuietDigests() async throws -> RemoteCoordinatorQuietDigests? {
        try await coordinator.coordinatorQuietDigests()
    }

    func coordinatorQueue() async throws -> RemoteCoordinatorQueue? {
        try await coordinator.coordinatorQueue()
    }

    func finishedTasks() async throws -> RemoteFinishedTasks? {
        try await coordinator.finishedTasks()
    }

    func coordinatorCardMessages() async throws -> RemoteCoordinatorCardMessages? {
        try await coordinator.coordinatorCardMessages()
    }
}

/// Main-actor presentation bridge over the domain actors.
///
/// The actors remain the source of truth. This bridge only resolves their
/// latest values into stable identifiers and small read-only presentation
/// values for SwiftUI.
@MainActor
@Observable
final class LiveSessionsController {
    let homeController: HomeScreenController

    private(set) var projectionRunID: String?
    private(set) var projectionGeneration: UInt64?
    private(set) var activeConversationController: LiveConversationController?
    private static let recentTranscriptLimit = 3
    private var recentTranscripts: [RecentTranscript] = []

    struct RecentTranscript {
        let history: ConversationRuntime.History
        let presentation: ToasttyConversationPresentationState
        let viewport: ToasttyTranscriptViewport?
        let newMessages: ToasttyNewMessagesMarker?
        // A stale or missing session list can hide a saved page temporarily.
        // Only a live list can confirm that the page must be discarded.
        var isAvailable = true

        func matches(_ snapshot: CompatibleSessionListSnapshot) -> Bool {
            history.cursor.projectionRunID == snapshot.projectionRunID
                && snapshot.conversations.contains {
                    $0.conversationID == history.conversationID
                        && $0.projectionGeneration == history.cursor.projectionGeneration
                }
        }
    }

    func recentTranscript(for conversationID: UUID) -> RecentTranscript? {
        guard deviceScopes.contains(.read),
              let recent = recentTranscripts.first(where: { $0.history.conversationID.rawValue == conversationID }),
              recent.isAvailable else { return nil }
        if let chat = activeConversationController, chat.conversationID == conversationID {
            guard !chat.hasRequestedResnapshot, chat.resnapshotCount == 0,
                  chat.projectionRunID == nil || chat.projectionRunID == recent.history.cursor.projectionRunID,
                  chat.projectionGeneration == nil
                    || chat.projectionGeneration == recent.history.cursor.projectionGeneration
            else { return nil }
        }
        return recent
    }

    func discardRecentTranscripts() {
        recentTranscripts.removeAll()
    }

    private func rememberTranscript(_ chat: LiveConversationController) {
        if chat.hasRequestedResnapshot || chat.resnapshotCount > 0
            || chat.events.count > ConversationRuntime.History.maximumEvents {
            recentTranscripts.removeAll { $0.history.conversationID.rawValue == chat.conversationID }
        }
        guard deviceScopes.contains(.read), let snapshot = sessionsState.snapshot else { return }
        let recent: RecentTranscript
        if let history = chat.reopenHistory, !chat.transcriptPresentation.rows.isEmpty {
            recent = RecentTranscript(
                history: history,
                presentation: chat.transcriptPresentation.updatingMetadata(
                    sendItems: [], phase: .resyncing, revision: .initial,
                    historyTruncated: chat.historyTruncated, hasOlder: chat.hasOlder,
                    isLoadingOlder: false, prependAnchorID: nil
                ),
                viewport: chat.transcriptViewport,
                newMessages: chat.coordinatorNewMessages
            )
        } else if let previous = recentTranscript(for: chat.conversationID) {
            // A reader can move again before the Mac confirms the next page.
            recent = RecentTranscript(
                history: previous.history, presentation: previous.presentation,
                viewport: chat.transcriptViewport, newMessages: previous.newMessages
            )
        } else {
            return
        }
        guard recent.matches(snapshot) else { return }
        recentTranscripts.removeAll { $0.history.conversationID == recent.history.conversationID }
        recentTranscripts.append(recent)
        if recentTranscripts.count > Self.recentTranscriptLimit { recentTranscripts.removeFirst() }
    }

    /// Whether the app is active, for the conversation that opens next.
    private var isSceneActive = true
    private var isCoveredBySavedPage = false

    var coordinatorPreviewSnapshot: CoordinatorPreviewSnapshot? {
        guard [.awaitingSocket, .awaitingFreshSnapshot, .live].contains(sessionsState.phase),
              sessionsState.connectionGeneration == coordinatorState.connectionGeneration,
              let snapshot = sessionsState.snapshot else { return nil }
        let id = homeController.snapshot.coordinatorConversation?.id
        let conversation = snapshot.conversations.first { $0.conversationID.rawValue == id }
        return CoordinatorPreviewSnapshot(conversationID: conversation?.conversationID.rawValue,
                                          runID: snapshot.projectionRunID,
                                          generation: conversation?.projectionGeneration)
    }

    @ObservationIgnored private weak var coordinatorPreview: CoordinatorPreviewCache?

    func installCoordinatorPreview(_ cache: CoordinatorPreviewCache) {
        coordinatorPreview = cache
    }

    func setCoveredBySavedPage(_ covered: Bool) {
        isCoveredBySavedPage = covered
        activeConversationController?.setCoveredBySavedPage(covered)
    }

    var activeConversationCursor: UInt64? {
        activeConversationController?.cursor?.afterSequence
    }

    var supportsPushNotifications: Bool {
        coordinatorState.capabilities.contains(.pushNotifications) && deviceScopes.contains(.read)
    }

    var connectionGeneration: UInt64 { coordinatorState.connectionGeneration }

    var onDiagnosticEvent: @MainActor (ToasttyConnectionDiagnosticEvent) -> Void = { _ in }

    private let runtime: any LiveConnectionRuntime
    private let hostName: String
    private let onFreshness: @MainActor (LiveProjectionFreshness) -> Void
    private let onTerminal: @MainActor (LiveConnectionTerminal) -> Void
    private let connectionPresentationDelay: Duration
    private var coordinatorTask: Task<Void, Never>?
    private var sessionsTask: Task<Void, Never>?
    private var coordinatorState = ConnectionCoordinator.State()
    private var deviceScopes: [RemoteDeviceScope] = []
    private var sessionsState = SessionsRuntime.State()
    /// Carries per-session bucket-entry anchors across snapshots so home
    /// lists reorder only on status transitions, not on streamed activity.
    private var stateTransitions = MobileStateTransitionTracker()
    private var connectionPresentationTask: Task<Void, Never>?
    private var suppressesConnectionDowngrade = false
    /// When the chat's connection signal changes; see `chatConnection`.
    private var chatConnectionTimeline: ToasttyChatConnectionTimeline
    private var chatConnectionTask: Task<Void, Never>?
    private var chatConnectionWake: ContinuousClock.Instant?
    private var wasBackgrounded = false
    private var desiredConversationID: UUID?
    private var conversationRequestID = UUID()
    private var conversationOpenOperations: [UUID: ConversationOpenOperation] = [:]
    private var conversationRuntimeOwners: [RemoteConversationID: UUID] = [:]
    /// Which of the coordinator's wake turns are quiet, as the Mac last
    /// answered. Its chat folds them.
    private var quietDigests = ToasttyCoordinatorQuietDigests()
    private var quietDigestsReadTask: Task<Void, Never>?
    /// The coordinator's own queue, as the Mac last answered. Its chat
    /// lists it with the conversation's queue.
    private var coordinatorQueueReads = ToasttyMacRevisionedRead<RemoteCoordinatorQueue>()
    /// The request IDs of sends that the Mac brought back under new IDs
    /// after a quit, from every read of the coordinator's queue
    /// (`RemoteCoordinatorQueueEntry.originalID`). The coordinator's chat
    /// shows such a send as its new row, also when it opens after the row
    /// left the queue.
    private var recoveredCoordinatorSendIDs: Set<String> = []
    private var coordinatorQueueReadTask: Task<Void, Never>?
    /// The Mac's recent Done and archived tasks, as it last answered. Every
    /// chat draws chips for links to them.
    private var finishedTaskReads = ToasttyMacRevisionedRead<RemoteFinishedTasks>()
    private var finishedTasksReadTask: Task<Void, Never>?
    /// The coordinator's messages with cards, as the Mac last answered. Its
    /// chat lists the cards in them that wait.
    private var cardMessageReads = ToasttyMacRevisionedRead<RemoteCoordinatorCardMessages>()
    private var cardMessagesReadTask: Task<Void, Never>?

    init(
        runtime: any LiveConnectionRuntime,
        hostName: String,
        homeController: HomeScreenController,
        onTerminal: @escaping @MainActor (LiveConnectionTerminal) -> Void = { _ in },
        onFreshness: @escaping @MainActor (LiveProjectionFreshness) -> Void = { _ in },
        connectionPresentationDelay: Duration = .milliseconds(750),
        chatConnectionTimeline: ToasttyChatConnectionTimeline = ToasttyChatConnectionTimeline()
    ) {
        self.runtime = runtime
        self.hostName = hostName
        self.homeController = homeController
        self.onFreshness = onFreshness
        self.onTerminal = onTerminal
        self.connectionPresentationDelay = connectionPresentationDelay
        self.chatConnectionTimeline = chatConnectionTimeline
        homeController.installSubspaceDone { [runtime] workspaceID, isDone in
            do {
                let response = try await runtime.setWorkspaceDone(
                    RemoteWorkspaceDoneRequest(workspaceID: workspaceID, done: isDone, knowsOpenPullRequestResult: true)
                )
                switch response?.result {
                case .updated?, .unchanged?: return .applied
                case .notSubspace?, .workspaceNotFound?, .workInProgress?, .hasOpenPullRequest?: return .refused
                // The connection dropped or the Mac stopped accepting the
                // change between the tap and the request.
                case nil: return .failed
                }
            } catch {
                return .failed
            }
        }
        homeController.installConversationFlag { [runtime] conversationID, isFlagged in
            do {
                let response = try await runtime.setConversationFlag(
                    RemoteConversationFlagRequest(
                        conversationID: RemoteConversationID(rawValue: conversationID), flagged: isFlagged
                    )
                )
                switch response?.result {
                case .updated?, .unchanged?: return .applied
                case .conversationNotFound?: return .refused
                case nil: return .failed
                }
            } catch {
                return .failed
            }
        }
        homeController.installConversationClose { [runtime] conversationID, permissions in
            do {
                let response = try await runtime.closeConversation(
                    RemoteConversationCloseRequest(
                        conversationID: RemoteConversationID(rawValue: conversationID),
                        stopIfBusy: permissions.stopIfBusy,
                        confirmedWorkspaceCloseID: permissions.confirmedWorkspaceCloseID
                    )
                )
                switch response?.result {
                case .closed?: return .closed
                case .confirmationRequired?: return .confirmationRequired
                case .workspaceConfirmationRequired?: return .workspaceConfirmationRequired
                case .unsavedDocument?: return .unsavedDocument
                case .sessionWritesDisabled?: return .sessionWritesDisabled
                case .conversationNotFound?: return .notFound
                case .failed?, nil: return .failed
                }
            } catch {
                return .failed
            }
        }
        homeController.installSessionStart(
            options: { [runtime] workspaceID in
                do {
                    let response = try await runtime.sessionStartOptions(
                        RemoteSessionStartOptionsRequest(workspaceID: workspaceID)
                    )
                    return response.map(ToasttySessionStartOptionsOutcome.loaded) ?? .unreachable
                } catch {
                    return .unreachable
                }
            },
            start: { [runtime] request in
                // Any failure leaves it unknown whether the Mac started the
                // session, so the caller retries with the same request ID.
                do {
                    let response = try await runtime.startSession(request)
                    return response.map { .answered($0.result) } ?? .unconfirmed
                } catch {
                    return .unconfirmed
                }
            }
        )
        homeController.installTaskActions(
            perform: { [runtime] request in
                do {
                    let response = try await runtime.taskAction(request)
                    return response.map { .answered($0.result) } ?? .notSent
                } catch {
                    // Whether the Mac ran it is not known.
                    return .unconfirmed
                }
            },
            archiveCheck: { [runtime] request in
                do {
                    let response = try await runtime.taskArchiveCheck(request)
                    return response.map { .answered($0.result) } ?? .unreachable
                } catch {
                    return .unreachable
                }
            }
        )
        homeController.installTaskCreate(
            options: { [runtime] in
                do {
                    let response = try await runtime.taskCreateOptions(RemoteTaskCreateOptionsRequest())
                    return response.map(ToasttyTaskCreateOptionsOutcome.loaded) ?? .unreachable
                } catch {
                    return .unreachable
                }
            },
            create: { [runtime] request in
                // Any failure leaves it unknown whether the Mac saved the
                // task, so the caller retries with the same request ID.
                do {
                    let response = try await runtime.createTask(request)
                    return response.map { .answered($0.result) } ?? .unconfirmed
                } catch {
                    return .unconfirmed
                }
            }
        )
        homeController.installCoordinatorResume { [runtime] conversationID in
            // Nothing is sent again here: a Resume that did not arrive
            // leaves the button, and the user taps it again.
            let response = try? await runtime.updateQueue(RemoteConversationQueueUpdateRequest(
                conversationID: conversationID, action: .coordinatorResumeAgent
            ))
            return ToasttyCoordinatorResumeOutcome(response?.result)
        }
        homeController.installCoordinatorSend { [runtime] request in
            // Any failure leaves it unknown whether the Mac sent the
            // message, so the caller retries with the same request ID.
            do {
                let response = try await runtime.sendToCoordinator(request)
                return response.map { .answered($0.result) } ?? .unconfirmed
            } catch {
                return .unconfirmed
            }
        }
        homeController.installConversationLifecycle(
            onOpen: { [weak self] conversationID in
                Task { @MainActor [weak self] in
                    await self?.openConversation(conversationID)
                }
            },
            onClose: { [weak self] conversationID in
                Task { @MainActor [weak self] in
                    await self?.closeConversation(conversationID)
                }
            }
        )
    }

    convenience init(
        coordinator: ConnectionCoordinator,
        hostName: String,
        homeController: HomeScreenController,
        onTerminal: @escaping @MainActor (LiveConnectionTerminal) -> Void = { _ in },
        onFreshness: @escaping @MainActor (LiveProjectionFreshness) -> Void = { _ in }
    ) {
        self.init(
            runtime: ConnectionCoordinatorLiveRuntime(coordinator: coordinator),
            hostName: hostName,
            homeController: homeController,
            onTerminal: onTerminal,
            onFreshness: onFreshness
        )
    }

    func start() async {
        startObservingIfNeeded()
        await runtime.connectIfNeeded()
    }

    func composerPresentation(for conversation: MobileConversation) -> ToasttyComposerPresentation? {
        guard let controller = activeConversationController,
              controller.conversationID == conversation.id else { return nil }
        return ToasttyComposerPresentation.make(
            agentDisplayName: conversation.agent.displayName.capitalized,
            authority: controller.presentedComposerAuthority,
            releasableLocalDraftEpoch: controller.releasableLocalDraftEpoch,
            localDraftReleaseRefusal: controller.localDraftReleaseRefusal
        )
    }

    /// A short return probes the retained stream; a disconnected or expired
    /// stream takes the coordinator's normal fresh-snapshot path.
    func foreground(lifecycleSequence: UInt64, backgroundedAt: ContinuousClock.Instant? = nil) async {
        startObservingIfNeeded()
        if (wasBackgrounded || backgroundedAt != nil), homeController.freshness == .live {
            beginConnectionPresentationGracePeriod()
        }
        wasBackgrounded = false
        chatConnectionTimeline.enterForeground(now: .now)
        applyChatConnection()
        await runtime.resume(lifecycleSequence: lifecycleSequence, backgroundedAt: backgroundedAt)
        if let desiredConversationID {
            await openConversation(desiredConversationID)
        }
    }

    func refresh() async {
        startObservingIfNeeded()
        if homeController.freshness == .live {
            beginConnectionPresentationGracePeriod()
        } else {
            endConnectionPresentationGracePeriod()
        }
        chatConnectionTimeline.retry(now: .now)
        applyChatConnection()
        await runtime.restart()
    }

    /// Returns the remaining grace while the coordinator keeps the stream
    /// open, or nil once it suspended instead.
    @discardableResult
    func background(lifecycleSequence: UInt64) async -> Duration? {
        wasBackgrounded = true
        endConnectionPresentationGracePeriod()
        chatConnectionTimeline.enterBackground()
        // Keep the conversation controller and readable projection. The
        // coordinator chooses stream reuse or suspension and owns all cleanup.
        return await runtime.enterBackground(lifecycleSequence: lifecycleSequence)
    }

    func openConversation(_ conversationID: UUID) async {
        desiredConversationID = conversationID

        while desiredConversationID == conversationID {
            if activeConversationController?.conversationID == conversationID {
                return
            }
            if let operation = conversationOpenOperations[conversationID] {
                await operation.task.value
                continue
            }
            break
        }
        guard desiredConversationID == conversationID else { return }

        if activeConversationController != nil {
            await tearDownActiveConversation(clearDesiredConversation: false)
        }
        guard desiredConversationID == conversationID else { return }

        conversationRequestID = UUID()
        let requestID = conversationRequestID

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await performOpenConversation(conversationID, requestID: requestID)
            if conversationOpenOperations[conversationID]?.requestID == requestID {
                conversationOpenOperations[conversationID] = nil
            }
        }
        conversationOpenOperations[conversationID] = ConversationOpenOperation(
            requestID: requestID,
            task: task
        )
        await task.value
    }

    private func performOpenConversation(
        _ conversationID: UUID,
        requestID: UUID
    ) async {
        let remoteID = RemoteConversationID(rawValue: conversationID)
        let recent = recentTranscript(for: conversationID)
        if let recent {
            recentTranscripts.removeAll { $0.history.conversationID == remoteID }
            recentTranscripts.append(recent)
        }
        let conversationRuntime = await runtime.openConversation(remoteID, history: recent?.history)
        conversationRuntimeOwners[remoteID] = requestID
        guard conversationRequestID == requestID,
              desiredConversationID == conversationID else {
            await closeConversationRuntime(remoteID, ownedBy: requestID)
            return
        }

        let controller = LiveConversationController(
            conversationID: conversationID,
            runtime: conversationRuntime,
            loadOlder: { [runtime] in
                await runtime.loadOlder(remoteID)
            },
            send: { [runtime] text, stamp in
                await runtime.sendMessage(
                    conversationID: remoteID,
                    text: text,
                    composerStamp: stamp
                )
            },
            sendAttachments: { [runtime] text, attachments, stamp in
                await runtime.sendMessage(conversationID: remoteID, text: text,
                                          attachments: attachments, composerStamp: stamp)
            },
            answerQuestion: { [runtime] request in
                try await runtime.answerQuestion(request)
            },
            dismissSendReceipt: { [runtime] clientRequestID in
                await runtime.dismissSendReceipt(
                    conversationID: remoteID,
                    clientRequestID: clientRequestID
                )
            },
            acknowledgeRead: { [runtime] request in
                try await runtime.acknowledgeConversationRead(request)
            },
            updateQueue: { [runtime] request in
                try await runtime.updateQueue(request)
            },
            interrupt: { [runtime] request in
                try await runtime.interrupt(request)
            },
            releaseLocalDraft: { [runtime] request in
                try await runtime.releaseLocalDraft(request)
            },
            readCoordinatorChat: { [runtime] request in
                try await runtime.readCoordinatorChat(request)
            }
        )
        controller.onDiagnosticEvent = { [weak self] event in self?.onDiagnosticEvent(event) }
        controller.onPhaseChange = { [weak self, weak controller] in
            guard let self, let controller, self.activeConversationController === controller else { return }
            self.applyChatConnection()
        }
        controller.onCoveredHistoryReady = { [weak self, weak controller] in
            guard let self, let controller, activeConversationController === controller else { return }
            coordinatorPreview?.macHistoryDidUpdate()
        }
        controller.transcriptViewport = recent?.viewport
        if recent != nil, resolvedFreshness == .live {
            controller.returnConnectionGeneration = coordinatorState.connectionGeneration
        }
        controller.setCoveredBySavedPage(isCoveredBySavedPage)
        controller.consumeConnectionState(coordinatorState)
        controller.consumeInputControl(inputControl(for: conversationID))
        controller.consumeIsCoordinatorChat(isCoordinatorConversation(conversationID), agent: provider(of: conversationID))
        controller.consumeSceneActivity(isActive: isSceneActive)
        controller.consumeCoordinatorChatRead(
            isSupported: acceptsCoordinatorChatRead,
            readPoint: homeController.snapshot.coordinatorChatRead
        )
        controller.consumeCoordinatorQuietDigests(quietDigests.keys)
        controller.consumeCoordinatorAttachedImages(isSupported: acceptsCoordinatorAttachmentImages)
        controller.consumeCoordinatorQueue(coordinatorQueueReads.answer, mayChange: mayChangeCoordinatorQueue)
        controller.consumeRecoveredSendIDs(recoveredCoordinatorSendIDs)
        activeConversationController = controller
        applyChatConnection()
        await controller.start()

        guard conversationRequestID == requestID,
              desiredConversationID == conversationID else {
            controller.stop()
            if activeConversationController === controller {
                activeConversationController = nil
            }
            await closeConversationRuntime(remoteID, ownedBy: requestID)
            return
        }
    }

    func closeConversation(_ conversationID: UUID) async {
        guard desiredConversationID == conversationID
                || activeConversationController?.conversationID == conversationID else {
            return
        }
        await tearDownActiveConversation(clearDesiredConversation: true)
    }

    func updateDeviceScopes(_ scopes: [RemoteDeviceScope]) async {
        deviceScopes = scopes
        if !scopes.contains(.read) { discardRecentTranscripts() }
        homeController.setHostSupportsSubspaceDone(acceptsSubspaceDone)
        homeController.setHostSupportsConversationFlag(acceptsConversationFlag)
        homeController.setHostSupportsConversationClose(acceptsConversationClose)
        homeController.setHostSupportsSessionStart(acceptsSessionStart)
        homeController.setHostSupportsTaskActions(acceptsTaskActions)
        homeController.setHostSupportsTaskCreate(acceptsTaskCreate)
        homeController.setHostSupportsCoordinatorSend(acceptsCoordinatorSend)
        if let acceptsLocalFilePreview {
            homeController.setHostSupportsLocalFilePreview(acceptsLocalFilePreview)
        }
        activeConversationController?.consumeCoordinatorChatRead(
            isSupported: acceptsCoordinatorChatRead,
            readPoint: homeController.snapshot.coordinatorChatRead
        )
        activeConversationController?.consumeCoordinatorAttachedImages(isSupported: acceptsCoordinatorAttachmentImages)
        updateQuietDigests()
        updateCoordinatorQueue()
        await runtime.updateDeviceScopes(scopes)
    }

    /// A first message is a send, so only a device allowed to send sees
    /// the entry point. The Mac's per-device start permission is checked
    /// when the sheet loads its options.
    private var acceptsSessionStart: Bool {
        coordinatorState.capabilities.contains(.sessionStart) && deviceScopes.contains(.send)
    }

    /// A task action changes the Mac, so only a device allowed to send
    /// sees the controls. The Mac's per-device Task actions switch is
    /// checked when the request arrives.
    private var acceptsTaskActions: Bool {
        coordinatorState.capabilities.contains(.taskActions) && deviceScopes.contains(.send)
    }
    /// A task starts an agent with the task as its first message, so it is
    /// gated like a session start.
    private var acceptsTaskCreate: Bool {
        coordinatorState.capabilities.contains(.taskCreate) && deviceScopes.contains(.send)
    }
    /// The Mac shares the coordinator chat's read point. Showing the chat
    /// needs only read access.
    private var acceptsCoordinatorChatRead: Bool {
        coordinatorState.capabilities.contains(.coordinatorChatRead) && deviceScopes.contains(.read)
    }

    /// The Mac shares which wake turns are quiet. Showing the chat needs
    /// only read access.
    private var acceptsCoordinatorQuietDigests: Bool {
        coordinatorState.capabilities.contains(.coordinatorQuietDigests) && deviceScopes.contains(.read)
    }

    /// The Mac shares the coordinator's own queue. Showing its messages
    /// needs only read access; letting them go or removing them needs send
    /// access, which the Mac checks again.
    private var acceptsCoordinatorQueue: Bool {
        coordinatorState.capabilities.contains(.coordinatorQueue) && deviceScopes.contains(.read)
    }

    private var mayChangeCoordinatorQueue: Bool {
        deviceScopes.contains(.send)
    }

    /// The Mac serves the images attached to the coordinator chat's
    /// messages. Showing the chat needs only read access.
    private var acceptsCoordinatorAttachmentImages: Bool {
        coordinatorState.capabilities.contains(.coordinatorAttachmentImages) && deviceScopes.contains(.read)
    }

    /// Whether the Mac has the task system, once its capabilities are
    /// known. Nil before the first hello and between connections, so Home
    /// keeps what it knew.
    private var hostHasTasks: Bool? {
        coordinatorState.capabilities.isEmpty ? nil : coordinatorState.capabilities.contains(.tasks)
    }

    /// The coordinator makes a task from the message, so it is gated as a
    /// task create is.
    private var acceptsCoordinatorSend: Bool {
        coordinatorState.capabilities.contains(.coordinatorSend) && deviceScopes.contains(.send)
    }

    /// A file preview is a read. Nil before the first hello and between
    /// connections, so the Coordinator tab's menu keeps its files while the
    /// phone reconnects; the sheet then shows its usual error and Retry.
    private var acceptsLocalFilePreview: Bool? {
        coordinatorState.capabilities.isEmpty
            ? nil
            : coordinatorState.capabilities.contains(.localFilePreview) && deviceScopes.contains(.read)
    }

    private var acceptsConversationFlag: Bool {
        coordinatorState.capabilities.contains(.conversationFlag) && deviceScopes.contains(.send)
    }

    private var acceptsConversationClose: Bool {
        coordinatorState.capabilities.contains(.conversationClose) && deviceScopes.contains(.send)
    }

    /// The Mac takes a done change only from a device allowed to send, so a
    /// read-only device shows the mark without a checkbox.
    private var acceptsSubspaceDone: Bool {
        coordinatorState.capabilities.contains(.workspaceDone) && deviceScopes.contains(.send)
    }

    func stopObserving() {
        discardRecentTranscripts()
        endConnectionPresentationGracePeriod()
        chatConnectionTask?.cancel()
        chatConnectionTask = nil
        chatConnectionWake = nil
        coordinatorTask?.cancel()
        sessionsTask?.cancel()
        coordinatorTask = nil
        sessionsTask = nil
        conversationRequestID = UUID()
        desiredConversationID = nil
        let activeConversationID = activeConversationController?.conversationID
        activeConversationController?.stop()
        activeConversationController = nil
        quietDigestsReadTask?.cancel()
        quietDigestsReadTask = nil
        quietDigests = ToasttyCoordinatorQuietDigests()
        coordinatorQueueReadTask?.cancel()
        coordinatorQueueReadTask = nil
        coordinatorQueueReads = ToasttyMacRevisionedRead()
        recoveredCoordinatorSendIDs = []
        publishCoordinatorQueueState()
        // An unpaired phone, or one paired again, keeps no finished task.
        finishedTasksReadTask?.cancel()
        finishedTasksReadTask = nil
        finishedTaskReads = ToasttyMacRevisionedRead()
        publishFinishedTasks()
        cardMessagesReadTask?.cancel()
        cardMessagesReadTask = nil
        cardMessageReads = ToasttyMacRevisionedRead()
        publishCoordinatorCardMessages()
        if let activeConversationID {
            conversationRuntimeOwners[RemoteConversationID(rawValue: activeConversationID)] = nil
        }
        // Dropping the UI observers is not enough: an unpaired or replaced
        // controller must also close its socket and cancel in-flight REST.
        Task { [runtime] in
            if let activeConversationID {
                await runtime.closeConversation(RemoteConversationID(rawValue: activeConversationID))
            }
            await runtime.suspend()
        }
    }

    private func startObservingIfNeeded() {
        if coordinatorTask == nil {
            coordinatorTask = Task { @MainActor [weak self, runtime] in
                let states = await runtime.coordinatorStates()
                for await state in states {
                    guard let self, !Task.isCancelled else { return }
                    consumeCoordinatorState(state)
                }
            }
        }

        if sessionsTask == nil {
            sessionsTask = Task { @MainActor [weak self, runtime] in
                let states = await runtime.sessionsStates()
                for await state in states {
                    guard let self, !Task.isCancelled else { return }
                    consumeSessionsState(state)
                }
            }
        }
    }

    func consumeCoordinatorState(_ state: ConnectionCoordinator.State) {
#if DEBUG
        let trace = ToasttyPerformanceTrace.active
        trace?.record(.connectionUpdateBegan)
        defer { trace?.record(.connectionUpdateEnded) }
#endif
        let repeatsLiveConnection = state.phase == .live && state == coordinatorState && sessionsState.phase == .live
        coordinatorState = state
        if state.latestTransportFailure != nil {
            endConnectionPresentationGracePeriod()
        } else {
            finishConnectionPresentationGraceIfNeeded(for: state.phase)
        }
        activeConversationController?.consumeConnectionState(state)
        // Each session list also publishes the connection. The list observer
        // owns the new snapshot in either delivery order. Don't sort it again
        // or reset its activity ages for an unchanged live connection.
        if repeatsLiveConnection {
            applyChatConnection()
            onFreshness(.live)
        } else {
            applyPresentation()
        }
        activeConversationController?.consumeCoordinatorChatRead(
            isSupported: acceptsCoordinatorChatRead,
            readPoint: homeController.snapshot.coordinatorChatRead
        )
        activeConversationController?.consumeCoordinatorAttachedImages(isSupported: acceptsCoordinatorAttachmentImages)
        updateQuietDigests()
        updateCoordinatorQueue()
        updateFinishedTasks()
        updateCoordinatorCardMessages()
        // Terminal admission/authorization state must be the final callback.
        // In particular, the stale projection presented for a retained 403
        // must not overwrite the paired authorization-denied explanation.
        handleTerminal(state.phase)
    }

    func consumeSessionsState(_ state: SessionsRuntime.State) {
#if DEBUG
        let trace = ToasttyPerformanceTrace.active
        trace?.record(.sessionUpdateBegan)
        defer { trace?.record(.sessionUpdateEnded) }
#endif
        sessionsState = state
        // The open chat reads its saved viewport. Keep that read independent
        // of unrelated session changes, even on a warm return to this chat.
        for index in recentTranscripts.indices.reversed() {
            let matches = state.snapshot.map(recentTranscripts[index].matches) ?? false
            if !matches, state.phase == .live, state.snapshot != nil {
                recentTranscripts.remove(at: index)
            } else if recentTranscripts[index].isAvailable != matches {
                recentTranscripts[index].isAvailable = matches
            }
        }
        if let snapshot = state.snapshot {
            projectionRunID = snapshot.projectionRunID.rawValue.uuidString
            projectionGeneration = snapshot.conversations
                .map(\.projectionGeneration)
                .max()
        }
        if let controller = activeConversationController {
            controller.consumeInputControl(inputControl(for: controller.conversationID))
        }
        applyPresentation()
        if let controller = activeConversationController {
            controller.consumeIsCoordinatorChat(
                isCoordinatorConversation(controller.conversationID), agent: provider(of: controller.conversationID)
            )
            controller.consumeCoordinatorChatRead(
                isSupported: acceptsCoordinatorChatRead,
                readPoint: homeController.snapshot.coordinatorChatRead
            )
            controller.consumeCoordinatorAttachedImages(isSupported: acceptsCoordinatorAttachmentImages)
        }
        updateQuietDigests()
        updateCoordinatorQueue()
        updateFinishedTasks()
        updateCoordinatorCardMessages()
    }

    /// Reads the coordinator's messages with cards when the snapshot names a
    /// revision this phone does not have. Without one, the phone keeps its
    /// list: the Mac names none while it reads the coordinator's transcript,
    /// as after its relaunch. A card in the list still shows only what the
    /// task board says of its task.
    private func updateCoordinatorCardMessages() {
        if let revision = homeController.snapshot.coordinatorCardMessagesRevision,
           cardMessageReads.consume(revision: revision) {
            readCoordinatorCardMessages()
        }
        publishCoordinatorCardMessages()
    }

    private func readCoordinatorCardMessages() {
        cardMessageReads.willRead()
        cardMessagesReadTask = Task { @MainActor [weak self, runtime] in
            let answer = try? await runtime.coordinatorCardMessages()
            guard let self, Task.isCancelled == false else { return }
            cardMessagesReadTask = nil
            let readsAgain = cardMessageReads.didRead(answer)
            publishCoordinatorCardMessages()
            if readsAgain { readCoordinatorCardMessages() }
        }
    }

    /// A task that finished leaves the Mac's list with its messages. The list
    /// waits until the phone knows how the task ended, so that its row can say
    /// it.
    private func publishCoordinatorCardMessages() {
        let answer = cardMessageReads.answer
        guard answer == nil || homeController.tasksLeavingBoard.isEmpty else { return }
        guard homeController.coordinatorCardMessages.revision != answer?.revision else { return }
        homeController.coordinatorCardMessages = ToasttyCoordinatorCardMessages(answer)
    }

    /// Reads the Mac's finished tasks when its task board names a revision
    /// this phone does not have. A board without one, from an older Mac or
    /// a Mac without tasks, clears them. A reconnect keeps the last answer
    /// until the Mac answers again.
    private func updateFinishedTasks() {
        if finishedTaskReads.consume(revision: homeController.snapshot.taskBoard?.finishedTasksRevision) {
            readFinishedTasks()
        }
        publishFinishedTasks()
    }

    private func readFinishedTasks() {
        finishedTaskReads.willRead()
        finishedTasksReadTask = Task { @MainActor [weak self, runtime] in
            let answer = try? await runtime.finishedTasks()
            guard let self, Task.isCancelled == false else { return }
            finishedTasksReadTask = nil
            let readsAgain = finishedTaskReads.didRead(answer)
            publishFinishedTasks()
            publishCoordinatorCardMessages()
            if readsAgain { readFinishedTasks() }
        }
    }

    /// Gives the chats the answer, only when it changed.
    private func publishFinishedTasks() {
        let answer = finishedTaskReads.answer
        guard homeController.finishedTasks.revision != answer?.revision else { return }
        homeController.finishedTasks = ToasttyFinishedTasks(answer)
    }

    /// Reads the coordinator's own queue when the snapshot names a revision
    /// this phone does not have, and gives the open chat the queue it has.
    /// A reconnect starts without one, so it reads again.
    private func updateCoordinatorQueue() {
        let revision = acceptsCoordinatorQueue ? homeController.snapshot.coordinatorQueueRevision : nil
        if coordinatorQueueReads.consume(revision: revision) {
            readCoordinatorQueue()
        }
        activeConversationController?.consumeCoordinatorQueue(
            coordinatorQueueReads.answer, mayChange: mayChangeCoordinatorQueue
        )
        publishCoordinatorQueueState()
    }

    /// Passes on what comes with the coordinator's queue beyond its rows:
    /// the sends that the Mac recovered under new IDs, to the open chat,
    /// and the Mac's word on an agent that ended by itself, to the
    /// Coordinator tab, which shows it while the coordinator has no
    /// session.
    private func publishCoordinatorQueueState() {
        let recovered = Set(coordinatorQueueReads.answer?.entries.compactMap(\.originalID) ?? [])
        if recovered.isSubset(of: recoveredCoordinatorSendIDs) == false {
            recoveredCoordinatorSendIDs.formUnion(recovered)
            activeConversationController?.consumeRecoveredSendIDs(recoveredCoordinatorSendIDs)
        }
        homeController.setCoordinatorEndedAgent(coordinatorQueueReads.answer?.endedAgent.map {
            ToasttyCoordinatorEndedAgent(
                reason: $0.reason,
                resumableConversationID: $0.resumableConversationID,
                mayResume: mayChangeCoordinatorQueue
            )
        })
    }

    private func readCoordinatorQueue() {
        coordinatorQueueReads.willRead()
        coordinatorQueueReadTask = Task { @MainActor [weak self, runtime] in
            let answer = try? await runtime.coordinatorQueue()
            guard let self, Task.isCancelled == false else { return }
            coordinatorQueueReadTask = nil
            let readsAgain = coordinatorQueueReads.didRead(answer)
            activeConversationController?.consumeCoordinatorQueue(
                coordinatorQueueReads.answer, mayChange: mayChangeCoordinatorQueue
            )
            publishCoordinatorQueueState()
            if readsAgain { readCoordinatorQueue() }
        }
    }

    /// Reads the quiet turns' keys when the snapshot names a revision this
    /// phone does not have, and gives the open chat the keys it has.
    private func updateQuietDigests() {
        // Between connections, the capabilities are empty and the snapshot
        // can still be the old one or the REST seed. Only a live connection
        // and its stream snapshot can say the Mac no longer shares marks.
        let hasLiveSnapshot = resolvedFreshness == .live
            && coordinatorState.connectionGeneration == sessionsState.connectionGeneration
        guard hasLiveSnapshot || !deviceScopes.contains(.read) else { return }
        let revision = acceptsCoordinatorQuietDigests ? homeController.snapshot.coordinatorQuietDigestsRevision : nil
        if quietDigests.consume(revision: revision) {
            readQuietDigests()
        }
        activeConversationController?.consumeCoordinatorQuietDigests(quietDigests.keys)
    }

    private func readQuietDigests() {
        quietDigests.willRead()
        quietDigestsReadTask = Task { @MainActor [weak self, runtime] in
            let answer = try? await runtime.coordinatorQuietDigests()
            guard let self, Task.isCancelled == false else { return }
            quietDigestsReadTask = nil
            let readsAgain = quietDigests.didRead(answer)
            activeConversationController?.consumeCoordinatorQuietDigests(quietDigests.keys)
            if readsAgain { readQuietDigests() }
        }
    }

    /// The app became active, or stopped being active: a chat on screen
    /// behind another app, or under Notification Center, is not read.
    func sceneActivityChanged(isActive: Bool) {
        isSceneActive = isActive
        activeConversationController?.consumeSceneActivity(isActive: isActive)
    }

    /// Whether the conversation is the coordinator's own, as the Coordinator
    /// tab sees it.
    private func isCoordinatorConversation(_ conversationID: UUID) -> Bool {
        homeController.snapshot.coordinatorConversation?.id == conversationID
    }

    /// The conversation's agent, from the latest session snapshot.
    private func provider(of conversationID: UUID) -> AgentKind? {
        sessionsState.snapshot?.conversations.first { $0.conversationID.rawValue == conversationID }?.provider
    }

    /// The host's queue, steer, and stop controls for a conversation from
    /// the latest session snapshot, only when the host advertises them.
    private func inputControl(for conversationID: UUID) -> RemoteConversationInputControl? {
        guard coordinatorState.capabilities.contains(.conversationInputControl) else { return nil }
        return sessionsState.snapshot?.conversations
            .first { $0.conversationID.rawValue == conversationID }?
            .inputControl
    }

    private func handleTerminal(_ phase: ConnectionCoordinatorPhase) {
        switch phase {
        case .requiresAuthentication:
            onTerminal(.requiresAuthentication)
        case .authorizationDenied:
            onTerminal(.authorizationDenied)
        case .incompatibleProtocol(let version):
            onTerminal(.incompatibleProtocol(version: version))
        case .idle, .connecting, .awaitingFreshSessionSnapshot, .checkingConnection, .live,
             .reconnecting, .suspended, .failed:
            break
        }
    }

    private func applyPresentation(freshnessOverride: LiveProjectionFreshness? = nil) {
        applyChatConnection()
        let freshness = freshnessOverride ?? resolvedFreshness
        if freshnessOverride == nil,
           suppressesConnectionDowngrade,
           homeController.freshness == .live,
           freshness != .live {
            return
        }
        let connectionState: MobileConnectionState = switch freshness {
        case .live: .live
        case .connecting, .reconnecting: .reconnecting
        case .stale, .unreachable: .offline
        }

        let snapshot = sessionsState.snapshot?.presentation(
            hostName: hostName,
            stateTransitions: &stateTransitions
        ) ?? homeController.hostSnapshot
        homeController.update(
            snapshot: snapshot,
            connectionState: connectionState,
            freshness: freshness,
            latestTransportFailure: coordinatorState.latestTransportFailure,
            hostSupportsSubspaceDone: acceptsSubspaceDone,
            hostSupportsConversationFlag: acceptsConversationFlag,
            hostSupportsSessionStart: acceptsSessionStart,
            hostSupportsTaskCreate: acceptsTaskCreate,
            hostSupportsConversationClose: acceptsConversationClose,
            hostSupportsTaskActions: acceptsTaskActions,
            hostSupportsCoordinatorSend: acceptsCoordinatorSend,
            hostSupportsLocalFilePreview: acceptsLocalFilePreview,
            hostSupportsTasks: hostHasTasks,
            hostSnapshotStamp: sessionsState.snapshot?.generatedAt
        )
        onFreshness(freshness)
    }

    private func finishConnectionPresentationGraceIfNeeded(for phase: ConnectionCoordinatorPhase) {
        guard suppressesConnectionDowngrade else { return }
        switch phase {
        case .idle, .connecting, .awaitingFreshSessionSnapshot, .checkingConnection, .live:
            // Connection and conversation observers can deliver separately.
            // Keep the bounded grace through success so a restored connection
            // cannot expose the previous composer gate before it catches up.
            break
        case .reconnecting, .suspended, .requiresAuthentication,
             .authorizationDenied, .incompatibleProtocol, .failed:
            endConnectionPresentationGracePeriod()
        }
    }

    /// Moves the chat's connection signal along its timeline, from the
    /// connection's own freshness: the Home grace does not hold it.
    private func applyChatConnection() {
        let wake = chatConnectionTimeline.update(freshness: chatFreshness, now: .now)
        if homeController.chatConnection != chatConnectionTimeline.connection {
            homeController.chatConnection = chatConnectionTimeline.connection
        }
        guard wake != chatConnectionWake else { return }
        chatConnectionTask?.cancel()
        chatConnectionTask = nil
        chatConnectionWake = wake
        guard let wake else { return }
        chatConnectionTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(until: wake, clock: .continuous)
            } catch {
                return
            }
            guard let self, Task.isCancelled == false, self.chatConnectionWake == wake else { return }
            self.chatConnectionWake = nil
            self.chatConnectionTask = nil
            self.applyChatConnection()
        }
    }

    /// The connection as the open chat sees it: the session list can be
    /// live while the chat still catches up, and Send waits for the chat.
    private var chatFreshness: LiveProjectionFreshness {
        let freshness = resolvedFreshness
        guard freshness == .live, let chat = activeConversationController else { return freshness }
        return switch chat.phase {
        case .resynchronizing(reason: nil) where chat.returnConnectionGeneration == connectionGeneration:
            // A return fetch is running on the same live stream. Keep the
            // normal connected status while the runtime checks Send.
            .live
        case .stale, .resynchronizing: .reconnecting
        case .failed: .unreachable
        case .idle, .loading, .live: .live
        }
    }

    private func beginConnectionPresentationGracePeriod() {
        connectionPresentationTask?.cancel()
        suppressesConnectionDowngrade = true
        connectionPresentationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await Task.sleep(for: connectionPresentationDelay)
            } catch {
                return
            }
            guard Task.isCancelled == false else { return }
            suppressesConnectionDowngrade = false
            connectionPresentationTask = nil
            applyPresentation()
        }
    }

    private func endConnectionPresentationGracePeriod() {
        suppressesConnectionDowngrade = false
        connectionPresentationTask?.cancel()
        connectionPresentationTask = nil
    }

    private func tearDownActiveConversation(
        clearDesiredConversation: Bool
    ) async {
        conversationRequestID = UUID()
        if clearDesiredConversation {
            desiredConversationID = nil
        }
        guard let controller = activeConversationController else { return }
        rememberTranscript(controller)
        activeConversationController = nil
        controller.stop()
        let remoteID = RemoteConversationID(rawValue: controller.conversationID)
        conversationRuntimeOwners[remoteID] = nil
        await runtime.closeConversation(remoteID)
    }

    private func closeConversationRuntime(
        _ conversationID: RemoteConversationID,
        ownedBy requestID: UUID
    ) async {
        guard conversationRuntimeOwners[conversationID] == requestID else { return }
        conversationRuntimeOwners[conversationID] = nil
        await runtime.closeConversation(conversationID)
    }

    private struct ConversationOpenOperation {
        let requestID: UUID
        let task: Task<Void, Never>
    }

    private var resolvedFreshness: LiveProjectionFreshness {
        switch coordinatorState.phase {
        case .live:
            sessionsState.phase == .live ? .live : .stale
        case .reconnecting, .checkingConnection:
            .reconnecting
        case .suspended:
            .stale
        // A first attempt with no projection yet is connecting, not
        // unreachable: nothing has failed and there is no stale data to show.
        case .idle, .connecting, .awaitingFreshSessionSnapshot:
            sessionsState.snapshot == nil ? .connecting : .stale
        case .requiresAuthentication, .incompatibleProtocol, .failed:
            .unreachable
        case .authorizationDenied:
            .stale
        }
    }
}
