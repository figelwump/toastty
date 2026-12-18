import ConversationUI
import Foundation
import Observation
import RemoteProtocol
import ToasttyMobileDomain

enum LiveConversationChange: Equatable, Sendable {
    case initial
    case append
    case prepend
    case rebuild
    case metadataOnly
}

enum LiveConversationPhase: Equatable, Sendable {
    case idle
    case loading
    case live
    case resynchronizing(reason: ConversationResnapshotReason?)
    case stale
    case failed
}

protocol LiveConversationRuntime: Sendable {
    func currentState() async -> ConversationRuntime.State
    func states() async -> AsyncStream<ConversationRuntime.State>
    func sendReconciliationStates() async -> AsyncStream<SendReconciliationState>
}

extension ConversationRuntime: LiveConversationRuntime {
    func sendReconciliationStates() async -> AsyncStream<SendReconciliationState> {
        await sendReconciliation.states()
    }
}

/// A value-only main-actor projection of one domain conversation runtime.
///
/// The domain actor remains authoritative for ordering, cursor advancement,
/// gaps, and resnapshots. This controller only publishes stable values for the
/// selected sheet and classifies how its rendered event list changed.
@MainActor
@Observable
final class LiveConversationController {
    let conversationID: UUID

    private(set) var events: [CompatibleConversationEvent] = []
    private(set) var phase: LiveConversationPhase = .idle {
        didSet { if phase != oldValue { onPhaseChange() } }
    }
    /// The chat's header shows the connection from this phase too.
    @ObservationIgnored
    var onPhaseChange: @MainActor () -> Void = {}
    var onCoveredHistoryReady: @MainActor () -> Void = {}
    private(set) var runtimePhase: ConversationRuntimePhase = .idle
    private(set) var change: LiveConversationChange = .initial
    private(set) var cursor: ConversationEventCursor?
    private(set) var projectionRunID: RemoteProjectionRunID?
    private(set) var projectionGeneration: UInt64?
    private(set) var latestSequence: UInt64 = 0
    private(set) var firstAvailableSequence: UInt64?
    private(set) var historyTruncated = false
    private(set) var hasOlder = false
    private(set) var isLoadingOlder = false
    private(set) var prependAnchorID: ToasttyTranscriptRowID?
    private(set) var transcriptPresentation: ToasttyConversationPresentationState = .loading
    /// The conversation is the coordinator's own, which the Mac names: its
    /// chat shows the messages that Toastty typed as the Mac's coordinator
    /// chat does.
    private(set) var isCoordinatorChat = false
    /// The agent of the coordinator's conversation, by the name that a held
    /// message the coordinator never took gives it.
    private(set) var coordinatorAgentName = CoordinatorCutOffText.defaultAgentName
    private(set) var composerAuthority = ConversationComposerAuthority()
    private(set) var sendReconciliation = SendReconciliationState()
    private(set) var lastSendGateFailure: ConversationSendGateFailure?
    /// Set when a send from this phone becomes a failure receipt.
    private(set) var sendFeedback: ToasttyOutcomeFeedback?
    /// The first reconciliation state is a baseline: its receipts are from
    /// earlier sends, so they must not play a haptic.
    private var hasSendReconciliationBaseline = false
    private(set) var interactionAnswerStates: [
        RemotePendingInteraction.ID: ToasttyInteractionAnswerState
    ] = [:]
    /// Queue, steer, and stop controls from the latest session snapshot.
    private(set) var inputControl: RemoteConversationInputControl?
    /// Why the last Release from this phone left the Mac draft lock in place.
    /// Cleared when the lock ends or the user taps Release again.
    private(set) var localDraftReleaseRefusal: ToasttyLocalDraftReleaseRefusal?
    /// The coordinator chat's New line: where the messages that the user
    /// has not read, on the Mac or here, start. `nil` in other chats and
    /// with a Mac that does not share the chat's read point.
    private(set) var coordinatorNewMessages: ToasttyNewMessagesMarker?
    /// A card that the coordinator's chat scrolls to.
    private(set) var cardReveal: ToasttyCardReveal?
    /// The card whose message the chat still loads for Show in chat.
    private var pendingCardReveal: PendingCardReveal?

    private struct PendingCardReveal {
        var card: ToasttyCardReveal
        /// The oldest event when the chat last asked for older ones.
        var askedBefore: UInt64?
        /// The page that it asked for is on its way.
        var isLoading = false
    }
    private(set) var chatReading = ToasttyCoordinatorChatReading()
    /// The Mac shares the coordinator chat's read point with this phone.
    private var supportsCoordinatorChatRead = false
    /// The keys of the digests whose wake turn the coordinator marked
    /// quiet, from the Mac. `nil` with a Mac that does not share them: then
    /// no turn folds.
    private(set) var quietDigestKeys: Set<String>?
    /// The Mac serves the images attached to the coordinator chat's
    /// messages: the chat shows them as thumbnails rather than names.
    private(set) var showsCoordinatorAttachedImages = false
    /// The coordinator's own queue, from a Mac that shares it, for this
    /// conversation. `nil` in other chats and with an older Mac: the chat
    /// then lists only the conversation's own queue, as before.
    private(set) var coordinatorQueue: RemoteCoordinatorQueue?
    /// This phone may let the coordinator's waiting messages go or remove
    /// them: it has send access.
    private var mayChangeCoordinatorQueue = false
    /// The entries of the coordinator's own queue whose last Remove the
    /// Mac answered `failed`: their rows say that they still wait.
    private(set) var coordinatorRemoveFailures: Set<String> = []
    /// The request IDs of this phone's sends that the Mac brought back
    /// under a new ID after a quit (`RemoteCoordinatorQueueEntry.originalID`).
    /// The row of the coordinator's queue is that message, so the send's
    /// own record does not show, and its receipt is dismissed.
    private var recoveredSendIDs: Set<String> = []
    /// The recovered sends whose receipt this controller asked to dismiss.
    private var dismissedRecoveredSendIDs: Set<String> = []
    /// The cut-off turn whose last Send Again or Dismiss from this phone
    /// did not reach the Mac or failed there, by its ID.
    private var cutOffActionFailure: (id: String, message: String)?
    /// The cut-off turn that this phone's Send Again or Dismiss is on its
    /// way to the Mac for.
    private var cutOffActionInFlight: String?
    /// The user's answers to the coordinator's offers, for the offer cards
    /// of the coordinator's chat: those in the conversation and those of
    /// the messages that wait. Empty in other chats.
    private(set) var offerAnswers = ToasttyOfferAnswers()
    /// The answers in the conversation alone, as of the last change of its
    /// events.
    private var conversationOfferAnswers = ToasttyOfferAnswers()
    /// The user's replies to the coordinator's messages, for the rows of
    /// cards that wait: those in the loaded conversation and those of the
    /// messages that wait. A card that got one waits no more. Empty in other
    /// chats.
    private(set) var cardReplies = ToasttyCardReplies()
    /// The replies in the conversation alone, as of the last change of its
    /// events.
    private var conversationCardReplies = ToasttyCardReplies()
    /// The coordinator's answer while its agent writes it, for a
    /// coordinator that the Mac runs as a direct session. The transcript's
    /// last row draws and observes its text, so a piece of the text does
    /// not update the chat's screen.
    var liveMessage: ToasttyLiveMessage { livePresenter.message }
    /// Whether the transcript draws `liveMessage`. It changes when an
    /// answer's text starts and when the transcript's row takes its place,
    /// not with the text.
    private(set) var showsLiveMessage = false
    /// The newest text from the Mac, or `nil` when the agent writes none.
    @ObservationIgnored
    private var liveText: RemoteConversationLiveText.Text?
    /// The presenter has a text to show or to hide.
    @ObservationIgnored
    private var presentsLiveText = false
    /// Shows that text with the Mac chat's rules: the pace of the draws,
    /// and the switch to the row in one pass with no text compared.
    @ObservationIgnored
    private lazy var livePresenter = ToasttyLiveMessagePresenter(
        canShow: { [weak self] in self?.canShowLiveMessage == true },
        hasRow: { [weak self] eventIDs in
            self?.events.reversed().contains { event in
                guard case .known(let known) = event else { return false }
                return eventIDs.contains(known.eventID)
            } == true
        },
        onShowsMessageChange: { [weak self] shows in self?.showsLiveMessage = shows },
        onEnd: { ToasttyDiagnosticLogger.liveMessageEnded($0) }
    )
    /// The app is active. The chat is on screen while this controller
    /// exists: it closes when another screen covers it.
    private var isSceneActive = true
    private var isCoveredBySavedPage = false
    @ObservationIgnored private(set) var reopenHistory: ConversationRuntime.History?
    @ObservationIgnored var transcriptViewport: ToasttyTranscriptViewport?
    @ObservationIgnored var returnConnectionGeneration: UInt64?

    private(set) var pageConfirmedAt: Date?
    private(set) var resnapshotCount: UInt64 = 0
    var hasRequestedResnapshot: Bool {
        if case .resnapshotRequired = runtimePhase { return true }
        return false
    }
    var confirmedConnectionGeneration: UInt64 { connectionGeneration }

    func setCoveredBySavedPage(_ covered: Bool) {
        guard isCoveredBySavedPage != covered else { return }
        isCoveredBySavedPage = covered
        if !covered { chatReading.userCameBack() }
        updateChatReading()
    }
    private var chatReadReportTask: Task<Void, Never>?
    /// Reads of messages that arrive together go to the Mac together.
    static let chatReadReportDelay: Duration = .seconds(1)

    private let runtime: any LiveConversationRuntime
    private let loadOlderAction: @Sendable () async -> Void
    private let sendAction: @Sendable (String, ConversationComposerStamp) async -> ConversationSendOutcome
    private let sendAttachmentsAction: (@Sendable (String, [RemoteMessageAttachment], ConversationComposerStamp) async -> ConversationSendOutcome)?
    private let dismissSendReceiptAction: @Sendable (String) async -> Void
    private let answerQuestionAction: @Sendable (
        RemoteQuestionAnswerRequest
    ) async throws -> RemoteQuestionAnswerResult
    private let acknowledgeReadAction: @Sendable (
        RemoteConversationReadAcknowledgementRequest
    ) async throws -> RemoteConversationReadAcknowledgementResponse?
    private let updateQueueAction: @Sendable (
        RemoteConversationQueueUpdateRequest
    ) async throws -> RemoteConversationQueueUpdateResponse?
    private let interruptAction: @Sendable (
        RemoteConversationInterruptRequest
    ) async throws -> RemoteConversationInterruptResponse?
    private let releaseLocalDraftAction: @Sendable (
        RemoteConversationLocalDraftReleaseRequest
    ) async throws -> RemoteConversationLocalDraftReleaseResponse?
    private let readCoordinatorChatAction: @Sendable (
        RemoteCoordinatorChatReadRequest
    ) async throws -> RemoteCoordinatorChatReadResponse?
    private var stateTask: Task<Void, Never>?
    private var sendReconciliationTask: Task<Void, Never>?
    private var readAcknowledgementTask: Task<Void, Never>?
    private var readAcknowledgementBoundary: ReadBoundary?
    private var lastAcknowledgedBoundary: ReadBoundary?
    private var connectionPhase: ConnectionCoordinatorPhase = .idle
    private(set) var supportsAttachments = false
    private var supportsQuestionAnswers = false
    private var supportsLocalDraftRelease = false
    private var connectionGeneration: UInt64 = 0
    private var runtimeRevision: UInt64 = 0
    private var hasConsumedState = false
    private var canonicalRequestIDs: Set<String> = []
    var onDiagnosticEvent: @MainActor (ToasttyConnectionDiagnosticEvent) -> Void = { _ in }

    init(
        conversationID: UUID,
        runtime: any LiveConversationRuntime,
        loadOlder: @escaping @Sendable () async -> Void = {},
        send: @escaping @Sendable (String, ConversationComposerStamp) async -> ConversationSendOutcome = { _, _ in
            .notEnqueued(.conversationNotOpen)
        },
        sendAttachments: (@Sendable (String, [RemoteMessageAttachment], ConversationComposerStamp) async -> ConversationSendOutcome)? = nil,
        answerQuestion: @escaping @Sendable (
            RemoteQuestionAnswerRequest
        ) async throws -> RemoteQuestionAnswerResult = { _ in
            .rejected(reason: .unsupported)
        },
        dismissSendReceipt: @escaping @Sendable (String) async -> Void = { _ in },
        acknowledgeRead: @escaping @Sendable (
            RemoteConversationReadAcknowledgementRequest
        ) async throws -> RemoteConversationReadAcknowledgementResponse? = { _ in nil },
        updateQueue: @escaping @Sendable (
            RemoteConversationQueueUpdateRequest
        ) async throws -> RemoteConversationQueueUpdateResponse? = { _ in nil },
        interrupt: @escaping @Sendable (
            RemoteConversationInterruptRequest
        ) async throws -> RemoteConversationInterruptResponse? = { _ in nil },
        releaseLocalDraft: @escaping @Sendable (
            RemoteConversationLocalDraftReleaseRequest
        ) async throws -> RemoteConversationLocalDraftReleaseResponse? = { _ in nil },
        readCoordinatorChat: @escaping @Sendable (
            RemoteCoordinatorChatReadRequest
        ) async throws -> RemoteCoordinatorChatReadResponse? = { _ in nil }
    ) {
        self.conversationID = conversationID
        self.runtime = runtime
        loadOlderAction = loadOlder
        sendAction = send
        sendAttachmentsAction = sendAttachments
        answerQuestionAction = answerQuestion
        dismissSendReceiptAction = dismissSendReceipt
        acknowledgeReadAction = acknowledgeRead
        updateQueueAction = updateQueue
        interruptAction = interrupt
        releaseLocalDraftAction = releaseLocalDraft
        readCoordinatorChatAction = readCoordinatorChat
    }

    func start() async {
        guard stateTask == nil else { return }
        consume(await runtime.currentState())
        stateTask = Task { @MainActor [weak self, runtime] in
            let states = await runtime.states()
            for await state in states {
                guard let self, !Task.isCancelled else { return }
                consume(state)
            }
        }
        sendReconciliationTask = Task { @MainActor [weak self, runtime] in
            let states = await runtime.sendReconciliationStates()
            for await state in states {
                guard let self, !Task.isCancelled else { return }
                consumeSendReconciliation(state)
            }
        }
    }

    func stop() {
        // The chat closes: what the user read goes to the Mac now.
        flushChatReadReport()
        stateTask?.cancel()
        stateTask = nil
        sendReconciliationTask?.cancel()
        sendReconciliationTask = nil
        readAcknowledgementTask?.cancel()
        readAcknowledgementTask = nil
        readAcknowledgementBoundary = nil
    }

    func loadOlder() async {
        guard hasOlder, isLoadingOlder == false else { return }
        await loadOlderAction()
    }

    /// `deliveryMode` chooses between queue and steer while the agent works;
    /// it is ignored at an open prompt, which always sends now.
    func send(
        _ text: String,
        attachments: [RemoteMessageAttachment] = [],
        deliveryMode: RemoteMessageDeliveryMode? = nil
    ) async -> ConversationSendOutcome {
        guard var stamp = composerAuthority.stamp else {
            let failure = composerAuthority.gateFailure ?? .staleComposerAuthority
            lastSendGateFailure = failure
            return .notEnqueued(failure)
        }
        if let deliveryMode, stamp.deliveryMode != .prompt {
            if deliveryMode == .steer, composerAuthority.canSteer == false {
                lastSendGateFailure = .inputUnavailable
                return .notEnqueued(.inputUnavailable)
            }
            stamp = stamp.withDeliveryMode(deliveryMode)
        }
        let submittedAtRuntimeRevision = runtimeRevision
        let outcome: ConversationSendOutcome
        if attachments.isEmpty {
            outcome = await sendAction(text, stamp)
        } else if supportsAttachments, let sendAttachmentsAction {
            outcome = await sendAttachmentsAction(text, attachments, stamp)
        } else {
            outcome = .notEnqueued(.attachmentsUnsupported)
        }
        if case .enqueued = outcome, readsCoordinatorChat {
            // The user answered: what is above the composer is read.
            chatReading.userSent(rows: transcriptPresentation.rows)
            coordinatorNewMessages = nil
            scheduleChatReadReport()
        }
        guard runtimeRevision == submittedAtRuntimeRevision else { return outcome }
        switch outcome {
        case .enqueued:
            // An open prompt takes one send; a running turn takes more, so
            // the composer stays open for the next queued message.
            if stamp.deliveryMode == .prompt {
                lastSendGateFailure = .sendAlreadyReserved
            }
        case .notEnqueued(let failure):
            lastSendGateFailure = failure
        }
        return outcome
    }

    /// Asks the Mac to drop one queued message, from whichever of the
    /// coordinator's queues holds it. True only when the Mac confirmed it
    /// was still queued; a message already typed or gone returns false so
    /// the caller does not act on stale text. When the Mac could not remove
    /// a message of the coordinator's own queue, its row stays and says so.
    func removeQueuedMessage(_ clientRequestID: String) async -> Bool {
        let inCoordinatorQueue = coordinatorQueue?.entries.contains { $0.id == clientRequestID } == true
        let request = RemoteConversationQueueUpdateRequest(
            conversationID: RemoteConversationID(rawValue: conversationID),
            action: inCoordinatorQueue ? .coordinatorRemove : .remove,
            clientRequestID: clientRequestID
        )
        let result = try? await updateQueueAction(request)?.result
        if inCoordinatorQueue {
            noteCoordinatorRemove(clientRequestID, failed: result == .failed)
        }
        return result == .updated
    }

    private func noteCoordinatorRemove(_ clientRequestID: String, failed: Bool) {
        var failures = coordinatorRemoveFailures
        if failed {
            // Only a row that still shows can say so.
            guard coordinatorQueue?.entries.contains(where: { $0.id == clientRequestID }) == true else { return }
            failures.insert(clientRequestID)
        } else {
            failures.remove(clientRequestID)
        }
        guard failures != coordinatorRemoveFailures else { return }
        coordinatorRemoveFailures = failures
        guard isCoordinatorChat else { return }
        change = .metadataOnly
        refreshTranscriptPresentation()
    }

    /// The turn of the coordinator's chat that a quit cut off, as the Mac
    /// last said with its queue. `nil` in other chats, when there is none,
    /// and with an older Mac.
    var cutOffNotice: ToasttyCoordinatorCutOffNotice? {
        guard isCoordinatorChat, let turn = coordinatorQueue?.cutOffTurn else { return nil }
        return ToasttyCoordinatorCutOffNotice(
            id: turn.id,
            message: turn.message,
            agentName: turn.agentName ?? CoordinatorCutOffText.defaultAgentName,
            canAct: mayChangeCoordinatorQueue,
            isActing: cutOffActionInFlight == turn.id,
            failure: cutOffActionFailure?.id == turn.id ? cutOffActionFailure?.message : nil
        )
    }

    /// Send Again or Dismiss on the cut-off turn's notice, as the Mac
    /// chat's buttons: the Mac sends the same text as a new message, or
    /// stops saying that the turn was cut off. The request names the notice
    /// that this phone shows. The notice goes with the Mac's next queue.
    func actOnCutOffTurn(_ action: ToasttyCoordinatorCutOffAction) async {
        guard let notice = cutOffNotice, notice.canAct, cutOffActionInFlight == nil else { return }
        cutOffActionInFlight = notice.id
        cutOffActionFailure = nil
        let response = try? await updateQueueAction(RemoteConversationQueueUpdateRequest(
            conversationID: RemoteConversationID(rawValue: conversationID),
            action: action == .sendAgain ? .coordinatorSendCutOffAgain : .coordinatorDismissCutOff,
            clientRequestID: notice.id
        ))
        cutOffActionInFlight = nil
        switch response?.result {
        case .updated, .unchanged, .stale:
            // Unchanged or stale: the Mac's notice changed since this phone
            // read it, and the next read shows it.
            break
        case .failed:
            cutOffActionFailure = (notice.id, "The Mac could not send the message again.")
        case .sessionWritesDisabled:
            cutOffActionFailure = (notice.id, "Remote input is off for the coordinator. Enable it on the Mac.")
        case .conversationNotFound, .startNotAllowed, nil:
            cutOffActionFailure = (notice.id, "The Mac did not answer. Try again.")
        }
    }

    /// A message that waits in the Mac's queue, as this phone sent it. Its
    /// bubble can show other text, such as a reply without its quote.
    func queuedMessageText(_ clientRequestID: String) -> String? {
        inputControl?.queuedMessages.first { $0.clientRequestID == clientRequestID }?.text
    }

    /// Lets the held messages go. With a Mac that shares the coordinator's
    /// own queue, one Resume lets go everything that the Stop holds, in both
    /// of the coordinator's queues, by the Stop's token; before this phone
    /// has the token, nothing is sent, so the Resume never lets go only the
    /// conversation's queue.
    func resumeQueue() async {
        let conversation = RemoteConversationID(rawValue: conversationID)
        let request: RemoteConversationQueueUpdateRequest
        if let coordinatorQueue {
            guard let token = coordinatorQueue.heldSetToken else { return }
            request = RemoteConversationQueueUpdateRequest(
                conversationID: conversation, action: .coordinatorResume, heldSetToken: token
            )
        } else {
            request = RemoteConversationQueueUpdateRequest(conversationID: conversation, action: .resume)
        }
        _ = try? await updateQueueAction(request)
    }

    /// Stops the turn the composer currently shows as running.
    @discardableResult
    func interrupt() async -> RemoteConversationInterruptResult? {
        guard composerAuthority.canInterrupt,
              let turnEpoch = composerAuthority.inputControl?.turnEpoch else { return nil }
        let request = RemoteConversationInterruptRequest(
            conversationID: RemoteConversationID(rawValue: conversationID),
            expectedTurnEpoch: turnEpoch
        )
        return try? await interruptAction(request)?.result
    }

    /// The Mac draft epoch a Release would name, while a Mac draft holds the
    /// prompt closed and this phone may release it.
    var releasableLocalDraftEpoch: RemoteInputEpoch? {
        supportsLocalDraftRelease ? composerAuthority.releasableLocalDraftEpoch : nil
    }

    /// Reopens the prompt after the user says the Mac draft is gone. The
    /// request names the draft epoch the user confirmed, not a newer one that
    /// arrived meanwhile, so Mac typing since then refuses it. Nothing is
    /// typed on the Mac; the host's next session list opens the composer.
    @discardableResult
    func releaseLocalDraft(
        expectedDraftEpoch: RemoteInputEpoch
    ) async -> RemoteConversationLocalDraftReleaseResult? {
        guard releasableLocalDraftEpoch != nil else { return nil }
        localDraftReleaseRefusal = nil
        let request = RemoteConversationLocalDraftReleaseRequest(
            conversationID: RemoteConversationID(rawValue: conversationID),
            expectedDraftEpoch: expectedDraftEpoch
        )
        let result: RemoteConversationLocalDraftReleaseResult?
        do {
            result = try await releaseLocalDraftAction(request)?.result
        } catch {
            result = nil
        }
        // A later snapshot may already have ended the lock while this ran.
        guard composerAuthority.releasableLocalDraftEpoch != nil else { return result }
        switch result {
        case .released:
            break
        case .rejected(.draftChanged):
            localDraftReleaseRefusal = .macTypedAgain
        case .rejected(.noLocalDraft), .rejected(.sendScopeDenied), .rejected(.sessionWritesDisabled):
            // The host's fresh session list explains the new state.
            break
        case .rejected(.notBound), .rejected(.unsupported), nil:
            localDraftReleaseRefusal = .failed
        }
        return result
    }

    /// `agent` is the conversation's agent, as the session list names it.
    func consumeIsCoordinatorChat(_ isCoordinatorChat: Bool, agent: AgentKind? = nil) {
        let agentName = agent?.productName ?? CoordinatorCutOffText.defaultAgentName
        if self.isCoordinatorChat != isCoordinatorChat {
            self.isCoordinatorChat = isCoordinatorChat
            coordinatorAgentName = agentName
            change = .rebuild
            refreshTranscriptPresentation(contentChanged: true)
            updateLiveMessage()
        } else if coordinatorAgentName != agentName {
            // Only the held rows' warning says the name.
            coordinatorAgentName = agentName
            guard isCoordinatorChat else { return }
            change = .metadataOnly
            refreshTranscriptPresentation()
        }
    }

    /// Whether the Mac shares the coordinator chat's read point, and the
    /// read point it sent last.
    func consumeCoordinatorChatRead(isSupported: Bool, readPoint: RemoteCoordinatorChatReadPoint?) {
        guard supportsCoordinatorChatRead != isSupported || chatReading.macReadPoint != readPoint else { return }
        supportsCoordinatorChatRead = isSupported
        chatReading.consumeMacReadPoint(readPoint)
        updateChatReading()
    }

    /// The quiet wake turns that the Mac shares. A mark that comes or goes
    /// folds or opens its turn in place, as a new row would change it,
    /// without moving the reader.
    func consumeCoordinatorQuietDigests(_ keys: Set<String>?) {
        guard quietDigestKeys != keys else { return }
        quietDigestKeys = keys
        guard isCoordinatorChat else { return }
        change = .append
        refreshTranscriptPresentation(contentChanged: true)
    }

    /// The coordinator's own queue, as the Mac last answered, and whether
    /// this phone may change it. A queue for another conversation, from an
    /// earlier agent of the coordinator, is not this chat's.
    func consumeCoordinatorQueue(_ queue: RemoteCoordinatorQueue?, mayChange: Bool) {
        let queue = queue.flatMap { $0.conversationID?.rawValue == conversationID ? $0 : nil }
        guard coordinatorQueue != queue || mayChangeCoordinatorQueue != mayChange else { return }
        coordinatorQueue = queue
        mayChangeCoordinatorQueue = mayChange
        // A failed Remove is said on its row while the row shows.
        let shown = Set(queue?.entries.map(\.id) ?? [])
        coordinatorRemoveFailures.formIntersection(shown)
        if cutOffActionFailure?.id != queue?.cutOffTurn?.id { cutOffActionFailure = nil }
        recoveredSendIDs.formUnion(queue?.entries.compactMap(\.originalID) ?? [])
        dismissRecoveredSendReceipts()
        guard isCoordinatorChat else { return }
        change = .metadataOnly
        refreshTranscriptPresentation()
    }

    /// Whether the Mac serves the images attached to the coordinator
    /// chat's messages. The bubbles that have files change in place.
    func consumeCoordinatorAttachedImages(isSupported: Bool) {
        guard showsCoordinatorAttachedImages != isSupported else { return }
        showsCoordinatorAttachedImages = isSupported
        guard isCoordinatorChat else { return }
        change = .append
        refreshTranscriptPresentation(contentChanged: true)
    }

    /// The app became active, or stopped being active. Coming back places
    /// the coordinator chat's New line again, as on the Mac.
    func consumeSceneActivity(isActive: Bool) {
        guard isSceneActive != isActive else { return }
        isSceneActive = isActive
        if isActive { chatReading.userCameBack() }
        updateChatReading()
        // iOS suspends the app soon after it leaves the foreground.
        if isActive == false { flushChatReadReport() }
    }

    func consumeInputControl(_ control: RemoteConversationInputControl?) {
        guard inputControl != control else { return }
        inputControl = control
        change = .metadataOnly
        refreshTranscriptPresentation()
    }

    func dismissSendReceipt(_ clientRequestID: String) async {
        await dismissSendReceiptAction(clientRequestID)
    }

    /// Readable retained content is not permission to write during the
    /// foreground probe. The view observes readiness to retry its live edge.
    var canAcknowledgeRead: Bool {
        !isCoveredBySavedPage && connectionPhase == .live && phase == .live
    }

    /// Called by the view after it has established that the selected sheet is
    /// active and visibly at the live edge. Networking stays here so retries
    /// cannot outlive the controller or be duplicated by SwiftUI updates.
    func acknowledgeVisibleTranscript(presentationStatus: MobileSessionStatus) {
        guard canAcknowledgeRead,
              let projectionRunID,
              let projectionGeneration,
              let observedThroughSequence = cursor?.afterSequence else {
            return
        }
        let boundary = ReadBoundary(
            projectionRunID: projectionRunID,
            projectionGeneration: projectionGeneration,
            observedThroughSequence: observedThroughSequence,
            presentationStatus: presentationStatus
        )
        guard boundary != lastAcknowledgedBoundary,
              boundary != readAcknowledgementBoundary else { return }

        readAcknowledgementTask?.cancel()
        readAcknowledgementBoundary = boundary
        let request = RemoteConversationReadAcknowledgementRequest(
            conversationID: RemoteConversationID(rawValue: conversationID),
            projectionRunID: boundary.projectionRunID,
            projectionGeneration: boundary.projectionGeneration,
            observedThroughSequence: boundary.observedThroughSequence
        )
        readAcknowledgementTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await runReadAcknowledgement(request, boundary: boundary)
            if Task.isCancelled == false, readAcknowledgementBoundary == boundary {
                readAcknowledgementBoundary = nil
            }
        }
    }

    func draftDidChange() {
        if lastSendGateFailure == .emptyText || lastSendGateFailure == .cancelled
            || lastSendGateFailure == .messageTooLarge || lastSendGateFailure == .requestEncodingFailed {
            lastSendGateFailure = nil
        }
    }

    func editInteractionAnswer(
        interactionID: RemotePendingInteraction.ID,
        edit: ToasttyInteractionAnswerEdit
    ) {
        guard var state = interactionAnswerStates[interactionID] else { return }
        state.apply(edit)
        interactionAnswerStates[interactionID] = state
    }

    func submitInteractionAnswer(
        interactionID: RemotePendingInteraction.ID
    ) async {
        guard var answerState = interactionAnswerStates[interactionID],
              answerState.canSubmit,
              let answers = answerState.canonicalAnswers else { return }
        let request = answerState.retryRequest ?? RemoteQuestionAnswerRequest(
            conversationID: RemoteConversationID(rawValue: conversationID),
            interactionID: answerState.key.interactionID,
            responseID: answerState.key.responseID,
            expectedInputEpoch: answerState.key.inputEpoch,
            clientRequestID: UUID().uuidString.lowercased(),
            answers: answers
        )
        answerState.retryRequest = request
        answerState.status = .submitting
        interactionAnswerStates[interactionID] = answerState

        let result: Result<RemoteQuestionAnswerResult, Error>
        do {
            result = .success(try await answerQuestionAction(request))
        } catch {
            result = .failure(error)
        }

        guard var current = interactionAnswerStates[interactionID],
              current.key == answerState.key,
              current.retryRequest == request,
              current.status == .submitting else { return }
        switch result {
        case .success(.submitted), .success(.duplicate):
            current.status = .awaitingAgent
            current.lastSubmission = .next(after: current.lastSubmission, .success)
        case .success(.rejected(let reason)):
            current.retryRequest = nil
            current.status = questionRejectionStatus(reason)
            current.lastSubmission = .next(after: current.lastSubmission, .failure)
        case .failure:
            current.status = .failed("Answer could not be sent. Try again.")
            current.lastSubmission = .next(after: current.lastSubmission, .failure)
        }
        interactionAnswerStates[interactionID] = current
    }

    func consumeConnectionState(_ state: ConnectionCoordinator.State) {
        supportsQuestionAnswers = state.capabilities.contains(.questionAnswers)
        supportsAttachments = state.capabilities.contains(.messageAttachments)
        supportsLocalDraftRelease = state.capabilities.contains(.localDraftRelease)
        consumeConnectionPhase(state.phase)
    }

    func consumeConnectionPhase(_ phase: ConnectionCoordinatorPhase) {
        if connectionPhase != phase {
            runtimeRevision &+= 1
            lastSendGateFailure = nil
        }
        connectionPhase = phase
        if phase != .live {
            // A retained transcript can stay readable during the foreground
            // probe. Cancel its prior attempt so readiness can retry the same
            // boundary without waiting for an obsolete request to finish.
            readAcknowledgementTask?.cancel()
            readAcknowledgementTask = nil
            readAcknowledgementBoundary = nil
        }
        resolvePhase()
        refreshTranscriptPresentation()
        updateLiveMessage()
        reconcileInteractionAnswerStates()
    }

    func consume(_ state: ConversationRuntime.State) {
        guard state.conversationID.rawValue == conversationID,
              state.connectionGeneration >= connectionGeneration else {
            return
        }

        reopenHistory = state.reopenHistory
        pageConfirmedAt = state.pageConfirmedAt
        resnapshotCount = state.resnapshotCount
        let contentChanged = !hasConsumedState || state.events != events
            || state.projectionRunID != projectionRunID
            || state.projectionGeneration != projectionGeneration
        let previousEvents = events
        let previousRunID = projectionRunID
        let previousProjectionGeneration = projectionGeneration
        let didChangeRuntime = hasConsumedState && (
            state.connectionGeneration > connectionGeneration
                || contentChanged
                || state.cursor != cursor
                || state.latestSequence != latestSequence
                || state.firstAvailableSequence != firstAvailableSequence
                || state.historyTruncated != historyTruncated
                || state.isLoadingOlder != isLoadingOlder
                || state.phase != runtimePhase
        )
        let didChangeComposerAuthority = composerAuthority != state.composerAuthority

        let didChangeLiveText = liveText != state.liveText
        liveText = state.liveText
#if DEBUG
        if didChangeLiveText { ToasttyPerformanceTrace.active?.record(.chatLiveText) }
#endif
        if hasConsumedState, didChangeLiveText, didChangeRuntime == false, didChangeComposerAuthority == false,
           state.hasOlder == hasOlder {
            // Only the text that the agent writes changed. The transcript
            // and the composer stay as they are: a piece of the answer
            // draws its own row and nothing else.
            updateLiveMessage()
            return
        }

        if didChangeRuntime || didChangeComposerAuthority {
            runtimeRevision &+= 1
            lastSendGateFailure = nil
        }

        connectionGeneration = state.connectionGeneration
        projectionRunID = state.projectionRunID
        projectionGeneration = state.projectionGeneration
        events = state.events
        runtimePhase = state.phase
        cursor = state.cursor
        latestSequence = state.latestSequence
        firstAvailableSequence = state.firstAvailableSequence
        historyTruncated = state.historyTruncated
        composerAuthority = state.composerAuthority
        if composerAuthority.releasableLocalDraftEpoch == nil {
            localDraftReleaseRefusal = nil
        }
        hasOlder = state.hasOlder
        isLoadingOlder = state.isLoadingOlder
        change = contentChanged ? classifyChange(
            previousEvents: previousEvents,
            previousRunID: previousRunID,
            previousProjectionGeneration: previousProjectionGeneration,
            hasConsumedState: hasConsumedState
        ) : .metadataOnly
#if DEBUG
        if let trace = ToasttyPerformanceTrace.active {
            switch change {
            case .initial: trace.record(.chatInitial)
            case .append: trace.record(.chatAppend)
            case .prepend: trace.record(.chatPrepend)
            case .rebuild: trace.record(.chatRebuild)
            case .metadataOnly: trace.record(contentChanged ? .chatMetadataRebuilt : .chatMetadata)
            }
        }
#endif
        // Anchor to the previous visible rows; status events have no transcript row.
        prependAnchorID = change == .prepend ? transcriptPresentation.rows.first?.id : nil
        hasConsumedState = true
        resolvePhase()
        if contentChanged {
            canonicalRequestIDs = events.reduce(into: Set<String>()) { ids, event in
                guard case .known(let known) = event,
                      case .userMessage(let payload) = known.payload,
                      let requestID = payload.clientRequestID else { return }
                ids.insert(requestID)
            }
        }
        refreshTranscriptPresentation(contentChanged: contentChanged)
        // In the same pass: the row of the answer that the agent wrote
        // takes the live text's place.
        updateLiveMessage()
        reconcileInteractionAnswerStates()
        continueCardReveal()
        if isCoveredBySavedPage, phase == .live, pageConfirmedAt != nil {
            onCoveredHistoryReady()
        }
    }

    /// The sends that the Mac brought back under new IDs, as every read of
    /// the coordinator's queue named them, also while this chat was closed:
    /// a row that left the queue before the chat opened still has its
    /// message in the transcript under the new ID.
    func consumeRecoveredSendIDs(_ ids: Set<String>) {
        guard ids.isSubset(of: recoveredSendIDs) == false else { return }
        recoveredSendIDs.formUnion(ids)
        dismissRecoveredSendReceipts()
        change = .metadataOnly
        refreshTranscriptPresentation()
    }

    /// Dismisses the receipt of each send that the Mac brought back under a
    /// new ID, once the receipt is final: the Mac's row is the message now.
    /// Without this, the receipt would show again when the row leaves the
    /// queue, after Resume or Remove.
    private func dismissRecoveredSendReceipts() {
        for record in sendReconciliation.records
        where recoveredSendIDs.contains(record.clientRequestID) && record.deliveryState.isDismissible
            && dismissedRecoveredSendIDs.insert(record.clientRequestID).inserted {
            let clientRequestID = record.clientRequestID
            Task { [dismissSendReceiptAction] in await dismissSendReceiptAction(clientRequestID) }
        }
    }

    // MARK: - Show in chat

    /// Scrolls the chat to a card of `message`, and loads the older messages
    /// that it needs. `nil` for a message that the chat cannot show: the Mac
    /// no longer keeps it with the conversation, or read its transcript again
    /// since.
    func showInChat(_ message: ToasttyCardMessage, cardID: String) -> (@MainActor () -> Void)? {
        guard canShow(message.rowID) else { return nil }
        return { [weak self] in
            guard let self, canShow(message.rowID) else { return }
            let id = max(cardReveal?.id ?? 0, pendingCardReveal?.card.id ?? 0) + 1
            pendingCardReveal = PendingCardReveal(card: ToasttyCardReveal(id: id, rowID: message.rowID, cardID: cardID))
            continueCardReveal()
        }
    }

    private func canShow(_ rowID: ToasttyTranscriptRowID) -> Bool {
        guard rowID.conversationID == conversationID, rowID.projectionRunID == projectionRunID?.rawValue,
              rowID.projectionGeneration == projectionGeneration, let oldest = oldestSequence else { return false }
        return rowID.sequence >= oldest
            || (hasOlder && phase == .live && rowID.sequence >= firstAvailableSequence ?? 0)
    }

    private var oldestSequence: UInt64? {
        eventIdentities(events.prefix(1)).first?.sequence
    }

    /// Scrolls to the card once its message is loaded, one older page at a
    /// time. A page that does not come ends it.
    private func continueCardReveal() {
        guard let pending = pendingCardReveal else { return }
        guard isLoadingOlder == false else {
            pendingCardReveal?.isLoading = true
            return
        }
        guard let oldest = oldestSequence, canShow(pending.card.rowID) else {
            pendingCardReveal = nil
            return
        }
        if pending.card.rowID.sequence >= oldest {
            // The Mac's list can have a message before the chat does.
            guard transcriptPresentation.rows.contains(where: { $0.id == pending.card.rowID }) else { return }
            pendingCardReveal = nil
            cardReveal = pending.card
        } else if pending.askedBefore != oldest {
            pendingCardReveal?.askedBefore = oldest
            pendingCardReveal?.isLoading = false
            Task { @MainActor [weak self] in await self?.loadOlder() }
        } else if pending.isLoading {
            pendingCardReveal = nil
        }
    }

    // MARK: - The answer as the agent writes it

    /// Only the coordinator's chat has live text, and only a transcript
    /// that is connected shows it: a text does not outlive its connection.
    private var canShowLiveMessage: Bool {
        guard isCoordinatorChat else { return false }
        switch phase {
        case .live, .resynchronizing: return true
        case .idle, .loading, .stale, .failed: return false
        }
    }

    /// Shows, changes or hides the live text; see
    /// `ToasttyLiveMessagePresenter.update`.
    private func updateLiveMessage() {
        // Most chats never get a text: they make no presenter.
        guard liveText != nil || presentsLiveText else { return }
        presentsLiveText = liveText != nil
        livePresenter.text = liveText
        livePresenter.update()
    }

    func consumeSendReconciliation(_ state: SendReconciliationState) {
        if hasSendReconciliationBaseline,
           let outcome = ToasttyHapticFeedback.sendOutcome(from: sendReconciliation, to: state) {
            sendFeedback = .next(after: sendFeedback, outcome)
        }
        hasSendReconciliationBaseline = true
        for event in ToasttyAppDiagnosticProjection.events(from: sendReconciliation, to: state) {
            onDiagnosticEvent(event)
        }
        let stateChanged = sendReconciliation != state
        sendReconciliation = state
        dismissRecoveredSendReceipts()
        if stateChanged && lastSendGateFailure == .tooManyUnresolvedSends {
            lastSendGateFailure = nil
        }
        change = .metadataOnly
        refreshTranscriptPresentation()
    }

    var presentedComposerAuthority: ConversationComposerAuthority {
        guard let lastSendGateFailure else { return composerAuthority }
        return ConversationComposerAuthority(
            stamp: composerAuthority.stamp,
            inputAvailability: composerAuthority.inputAvailability,
            gateFailure: lastSendGateFailure
        )
    }

    private func classifyChange(
        previousEvents: [CompatibleConversationEvent],
        previousRunID: RemoteProjectionRunID?,
        previousProjectionGeneration: UInt64?,
        hasConsumedState: Bool
    ) -> LiveConversationChange {
        guard hasConsumedState else { return .initial }
        guard previousRunID == projectionRunID,
              previousProjectionGeneration == projectionGeneration else {
            return previousEvents.isEmpty && events.isEmpty ? .metadataOnly : .rebuild
        }
        let previousIdentities = eventIdentities(previousEvents)
        let newIdentities = eventIdentities(events)
        guard events.count != previousEvents.count else {
            return newIdentities == previousIdentities
                ? .metadataOnly
                : .rebuild
        }
        guard events.count > previousEvents.count else { return .rebuild }
        if Array(newIdentities.prefix(previousIdentities.count)) == previousIdentities {
            return .append
        }
        if Array(newIdentities.suffix(previousIdentities.count)) == previousIdentities {
            return .prepend
        }
        return .rebuild
    }

    private func eventIdentities<S: Sequence>(
        _ values: S
    ) -> [EventIdentity] where S.Element == CompatibleConversationEvent {
        values.map { event in
            switch event {
            case .known(let known):
                EventIdentity(sequence: known.sequence, eventID: known.eventID)
            case .statusChanged(let status):
                EventIdentity(sequence: status.sequence, eventID: status.eventID)
            case .unknown(_, let sequence, let kind):
                EventIdentity(sequence: sequence, eventID: "unknown:\(kind)")
            }
        }
    }

    private func resolvePhase() {
        switch connectionPhase {
        case .requiresAuthentication, .authorizationDenied, .incompatibleProtocol, .failed:
            phase = .failed
            return
        case .reconnecting, .suspended:
            phase = .stale
            return
        case .idle, .connecting, .awaitingFreshSessionSnapshot, .checkingConnection, .live:
            break
        }

        switch runtimePhase {
        case .idle:
            phase = .idle
        case .catchingUp:
            phase = events.isEmpty ? .loading : .resynchronizing(reason: nil)
        case .live:
            returnConnectionGeneration = nil
            phase = .live
        case .resnapshotRequired(let reason):
            phase = .resynchronizing(reason: reason)
        case .suspended:
            phase = .stale
        }
    }

    /// The messages this phone sent that have no row yet, then the
    /// messages that wait on the Mac, in the order they are typed. In the
    /// coordinator's chat that is both of the coordinator's queues; an
    /// entry whose echo is a row already is left out.
    private var sendItemsForPresentation: [ToasttySendPresentationItem] {
        var shownQueue = isCoordinatorChat ? self.coordinatorQueue : nil
        shownQueue?.entries.removeAll { canonicalRequestIDs.contains($0.id) }
        return ToasttySendPresentationAdapter.makeItems(
            from: sendReconciliationForPresentation,
            inputControl: inputControl,
            readsCoordinatorMessages: isCoordinatorChat,
            coordinatorQueue: shownQueue.map {
                .init(
                    queue: $0,
                    mayChange: mayChangeCoordinatorQueue && inputControl?.canQueue == true,
                    removeFailures: coordinatorRemoveFailures,
                    agentName: coordinatorAgentName
                )
            }
        )
    }

    private func refreshTranscriptPresentation(contentChanged: Bool = false) {
        guard contentChanged else {
            transcriptPresentation = transcriptPresentation.updatingMetadata(
                sendItems: sendItemsForPresentation,
                phase: transcriptPhase,
                revision: transcriptRevision,
                historyTruncated: historyTruncated,
                hasOlder: hasOlder,
                isLoadingOlder: isLoadingOlder,
                prependAnchorID: prependAnchorID
            )
            updateOfferAnswers()
            updateChatReading()
            return
        }
        conversationOfferAnswers = isCoordinatorChat
            ? ToasttyConversationPresentationAdapter.offerAnswers(events: events)
            : ToasttyOfferAnswers()
        conversationCardReplies = isCoordinatorChat
            ? ToasttyConversationPresentationAdapter.cardReplies(events: events)
            : ToasttyCardReplies()
        updateOfferAnswers()
        transcriptPresentation = ToasttyConversationPresentationAdapter.makeState(
            events: events,
            projectionRunID: projectionRunID,
            projectionGeneration: projectionGeneration,
            phase: transcriptPhase,
            revision: transcriptRevision,
            historyTruncated: historyTruncated,
            sendItems: sendItemsForPresentation,
            hasOlder: hasOlder,
            isLoadingOlder: isLoadingOlder,
            prependAnchorID: prependAnchorID,
            coordinatorMessages: isCoordinatorChat
                ? ToasttyConversationPresentationAdapter.coordinatorMessages(
                    quietDigestKeys: quietDigestKeys, showsAttachedImages: showsCoordinatorAttachedImages)
                : nil,
            reusing: transcriptPresentation.preparedTranscript
        )
        updateChatReading()
    }

    /// An answer counts from the tap on Send answers, as on the Mac. Its
    /// message waits among this phone's sends, and in the conversation's
    /// queue on the Mac while the coordinator works; both hold the text as
    /// sent. A send that failed, and a waiting message that the user
    /// removed, give the cards their buttons back. The coordinator's own
    /// queue holds display text only, so answers sent from the Mac count
    /// here once the conversation shows them.
    private func updateOfferAnswers() {
        var waiting: [String] = []
        if isCoordinatorChat {
            waiting = sendReconciliationForPresentation.records.compactMap { record in
                switch record.deliveryState {
                case .pending, .confirmed: record.text
                case .rejected, .uncertain, .operationFailed, .deliveryUnconfirmed: nil
                }
            }
            waiting += inputControl?.queuedMessages.map(\.text) ?? []
        }
        let next = conversationOfferAnswers.adding(waitingMessages: waiting)
        if next != offerAnswers { offerAnswers = next }
        // A reply counts from its Send in the same way. One that waits on
        // the Mac counts from the Mac's list of cards.
        let replies = conversationCardReplies.adding(waitingMessages: waiting)
        if replies != cardReplies { cardReplies = replies }
    }

    // MARK: - The coordinator chat's read point

    /// The coordinator's chat, with a Mac that shares its read point.
    var readsCoordinatorChat: Bool {
        isCoordinatorChat && supportsCoordinatorChatRead
    }

    /// Places or keeps the New line, and notes what the user read. Only
    /// live rows count, as on the Mac, where rows that are still being read
    /// from the transcript do not.
    private func updateChatReading() {
        guard readsCoordinatorChat && !isCoveredBySavedPage else {
            if coordinatorNewMessages != nil { coordinatorNewMessages = nil }
            return
        }
        guard phase == .live else { return }
        let step = chatReading.update(
            rows: transcriptPresentation.rows,
            hasOlder: hasOlder,
            isLoadingOlder: isLoadingOlder,
            isReading: isSceneActive
        )
        if coordinatorNewMessages != chatReading.newMessages {
            coordinatorNewMessages = chatReading.newMessages
        }
        if step == .loadOlder {
            Task { @MainActor [weak self] in await self?.loadOlder() }
        }
        scheduleChatReadReport()
    }

    /// Sends this phone's newest read to the Mac after a short wait, so
    /// that the messages that arrive together take one request.
    private func scheduleChatReadReport() {
        guard chatReadReportTask == nil,
              readsCoordinatorChat,
              chatReading.report(in: transcriptPresentation.rows) != nil else { return }
        chatReadReportTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.chatReadReportDelay)
            guard let self, Task.isCancelled == false else { return }
            let answered = await sendChatReadReport()
            guard Task.isCancelled == false else { return }
            chatReadReportTask = nil
            // A read that came meanwhile. A failed send waits for the next
            // read, so a lost connection does not send in a loop.
            if answered { scheduleChatReadReport() }
        }
    }

    private func sendChatReadReport() async -> Bool {
        guard !isCoveredBySavedPage, let report = chatReading.report(in: transcriptPresentation.rows) else { return false }
        do {
            guard try await readCoordinatorChatAction(chatReadRequest(report)) != nil else { return false }
            // The Mac moved its read point, had it, or cannot take it.
            chatReading.didReport(report)
            return true
        } catch {
            return false
        }
    }

    /// Sends the newest read now: the chat closes, or the app leaves the
    /// foreground.
    private func flushChatReadReport() {
        chatReadReportTask?.cancel()
        chatReadReportTask = nil
        guard !isCoveredBySavedPage, readsCoordinatorChat, let report = chatReading.report(in: transcriptPresentation.rows) else { return }
        let request = chatReadRequest(report)
        let action = readCoordinatorChatAction
        Task { _ = try? await action(request) }
    }

    private func chatReadRequest(_ report: ToasttyCoordinatorChatReading.Report) -> RemoteCoordinatorChatReadRequest {
        RemoteCoordinatorChatReadRequest(
            conversationID: RemoteConversationID(rawValue: conversationID),
            eventID: report.eventID,
            projectionRunID: RemoteProjectionRunID(rawValue: report.rowID.projectionRunID),
            projectionGeneration: report.rowID.projectionGeneration
        )
    }

    private func reconcileInteractionAnswerStates() {
        var updated: [RemotePendingInteraction.ID: ToasttyInteractionAnswerState] = [:]
        var sawInteractionCard = false
        for row in transcriptPresentation.rows {
            guard case .interaction(let presentation) = row.content else { continue }
            sawInteractionCard = true
            let interaction = presentation.interaction
            guard let questions = interaction.questions,
                  RemoteQuestionAnswerValidation.supports(questions) else { continue }

            if interaction.state == .resolved {
                if var existing = interactionAnswerStates[interaction.id] {
                    existing.status = .resolved(interaction.answers ?? [])
                    existing.connectionIsLive = connectionPhase == .live
                    updated[interaction.id] = existing
                }
                continue
            }

            if let reason = presentation.responseClosedReason {
                if var existing = interactionAnswerStates[interaction.id] {
                    existing.status = .unavailable(questionRejectionMessage(reason))
                    existing.connectionIsLive = false
                    updated[interaction.id] = existing
                }
                continue
            }

            guard interaction.state == .pending,
                  let responseID = interaction.responseID,
                  responseID.isEmpty == false else { continue }
            let key = ToasttyInteractionAnswerKey(
                interactionID: interaction.id,
                responseID: responseID,
                inputEpoch: interaction.inputEpoch
            )
            var state: ToasttyInteractionAnswerState
            if let existing = interactionAnswerStates[interaction.id], existing.key == key {
                state = existing
            } else {
                guard supportsQuestionAnswers else { continue }
                state = ToasttyInteractionAnswerState(key: key, questions: questions)
            }
            state.connectionIsLive = connectionPhase == .live && supportsQuestionAnswers
            updated[interaction.id] = state
        }
        if sawInteractionCard == false, phase != .live {
            for (id, var state) in interactionAnswerStates {
                state.connectionIsLive = false
                updated[id] = state
            }
        }
        interactionAnswerStates = updated
    }

    private func questionRejectionStatus(
        _ reason: RemoteQuestionAnswerRejectionReason
    ) -> ToasttyInteractionAnswerStatus {
        switch reason {
        case .invalidAnswers:
            .failed("Review every answer and try again.")
        case .approvalsDisabled:
            // Turning the switch on at the Mac fixes this; keep the buttons.
            .failed(questionRejectionMessage(reason))
        default:
            .unavailable(questionRejectionMessage(reason))
        }
    }

    private func questionRejectionMessage(
        _ reason: RemoteQuestionAnswerRejectionReason
    ) -> String {
        switch reason {
        case .expired: "The answer window closed. Respond on the desktop."
        case .sendScopeDenied: "This device cannot send answers."
        case .sessionWritesDisabled: "Remote answers are disabled for this session."
        case .notBound, .epochMismatch, .notPending, .alreadySubmitted:
            "This answer is no longer available on iPhone."
        case .invalidAnswers: "Review every answer and try again."
        case .unsupported: "Update Toastty on your Mac to answer here."
        case .approvalsDisabled:
            "Approving from this iPhone is off. Turn on Approve requests for it in Toastty's Remote Access settings on the Mac."
        }
    }

    /// The canonical conversation stream and send-reconciliation stream are
    /// observed independently. Keep a confirmed optimistic row visible until
    /// the exact host-echoed request ID is present in the canonical events, so
    /// SwiftUI never renders an intermediate frame with neither row. The same
    /// exact-ID check also prevents a duplicate frame if the canonical event
    /// reaches this controller before the reconciliation update.
    private var sendReconciliationForPresentation: SendReconciliationState {
        guard sendReconciliation.records.isEmpty == false else {
            return sendReconciliation
        }
        return SendReconciliationState(records: sendReconciliation.records.compactMap { record in
            guard canonicalRequestIDs.contains(record.clientRequestID) == false,
                  recoveredSendIDs.contains(record.clientRequestID) == false else {
                return nil
            }
            guard case .confirmed = record.deliveryState else { return record }
            guard record.projectionRunID == projectionRunID else {
                return nil
            }
            return SendReconciliationRecord(
                clientRequestID: record.clientRequestID,
                text: record.text,
                projectionRunID: record.projectionRunID,
                deliveryState: .pending(.accepted),
                deliveryMode: record.deliveryMode
            )
        })
    }

    private func runReadAcknowledgement(
        _ request: RemoteConversationReadAcknowledgementRequest,
        boundary: ReadBoundary
    ) async {
        // One immediate attempt plus two bounded transient retries. A newer
        // visible boundary cancels this task and takes precedence.
        for attempt in 0..<3 {
            guard Task.isCancelled == false else { return }
            do {
                guard let response = try await acknowledgeReadAction(request) else {
                    return
                }
                guard Task.isCancelled == false else { return }
                switch response.result {
                case .acknowledged, .alreadyRead:
                    lastAcknowledgedBoundary = boundary
                case .staleBoundary, .conversationNotFound:
                    break
                }
                return
            } catch is CancellationError {
                return
            } catch let failure as GatewayFailure where failure.isRetryable {
                guard attempt < 2 else { return }
                do {
                    try await ContinuousClock().sleep(
                        for: .milliseconds(250 * (attempt + 1))
                    )
                } catch {
                    return
                }
            } catch {
                return
            }
        }
    }

    private var transcriptPhase: ToasttyConversationPresentationPhase {
        switch phase {
        case .idle, .loading:
            .loading
        case .live:
            .live
        case .resynchronizing:
            .resyncing
        case .stale:
            .stale
        case .failed:
            .failure(message: "Transcript unavailable. Check the connection to your Mac.")
        }
    }

    private var transcriptRevision: ToasttyTranscriptRevision {
        switch change {
        case .initial: .initial
        case .append: .appended
        case .prepend: .prepended
        case .rebuild: .rebuilt
        case .metadataOnly: .metadataOnly
        }
    }

    private struct EventIdentity: Equatable {
        var sequence: UInt64
        var eventID: String
    }
    private struct ReadBoundary: Equatable {
        var projectionRunID: RemoteProjectionRunID
        var projectionGeneration: UInt64
        var observedThroughSequence: UInt64
        var presentationStatus: MobileSessionStatus
    }
}
