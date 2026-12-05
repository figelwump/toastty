import AppKit
import Combine
import ConversationUI
import CoreState
import Foundation
import RemoteProtocol

/// What the coordinator's chat shows: the conversation of the coordinator's
/// agent, read through `LocalConversationAccess`, and the messages that wait
/// to be typed.
///
/// The model reads. Every write goes through `CoordinatorController`, which
/// is the one sender into the coordinator.
///
/// The model reads the conversation only while the chat shows:
/// `show(panelID:host:)` takes a subscription and the last `hide` ends it.
/// The rows stay, so the chat does not blink when it shows again. The
/// controller holds its own subscription, for sending.
///
/// Two views can show the chat: the cover over the coordinator's terminal
/// and the dock beside the workspace. Only one is on screen at a time, but
/// while the window switches between them both can be, so each says which
/// one it is.
@MainActor
final class CoordinatorChatModel: ObservableObject {
    /// Where a view of the chat is.
    enum Host: Hashable {
        /// Over the coordinator's terminal, in its workspace: the full view.
        case panel
        /// In the dock beside the selected workspace.
        case dock
    }

    /// A message that was typed and is not in the conversation yet.
    private struct PendingSend: Equatable {
        let id: String
        let text: String
        let steered: Bool
        /// When Toastty typed it: the time its line or card shows until
        /// its row comes.
        let typedAt: Date
    }

    /// What the chat says above the composer, in place of sending.
    enum Notice: Equatable {
        /// No agent runs in the coordinator's terminal.
        case agentNotRunning(reason: String?)
        /// A direct session did not start, or ended, because Claude Code
        /// has no Claude plan sign-in. `reason` says which, and whether a
        /// message went to it. Sign In runs the sign-in in the terminal.
        case agentNeedsSignIn(reason: String)
        /// The sign-in command runs in the coordinator's terminal. The
        /// agent starts again when it ends.
        case awaitingSignIn
        /// The coordinator's agent ended by itself (`reason`): a direct
        /// session's process, or the agent in the coordinator's terminal.
        /// Toastty can go on with its conversation. Resume does; Restart
        /// Coordinator starts a new one.
        case agentEnded(reason: String)
        case agentStarting
        /// The agent's process has run for `startGrace` and the agent has
        /// not reported its session. It most likely waits for an answer
        /// that only its terminal can take: a login or a folder-trust
        /// question comes before the agent reports anything.
        case startWaitsInTerminal
        /// The agent asked a question or for a permission. The chat cannot
        /// answer it.
        case awaitingAnswerInTerminal
        /// The agent of a direct session starts. Its start passes Toastty's
        /// checks or fails with a reason; nothing of it waits in a terminal.
        case directAgentStarting
        /// The agent of a direct session asks for something that the chat
        /// has no form for. The terminal cannot answer it either: a paired
        /// iPhone can, and Stop withdraws it.
        case awaitingAnswerOutsideChat
        /// Text typed in the terminal may be in the agent's prompt. Messages
        /// and Toastty's digests wait for it. Keys that answered a question
        /// of the agent's start, before the agent reported its session, look
        /// the same to Toastty.
        case terminalDraft
        /// A message was typed but the conversation never showed it.
        case deliveryNotConfirmed
        /// Toastty quit while it typed a message. The message waits,
        /// paused, until the user sends it again or removes it.
        case typingInterrupted
        /// The same for a direct session: Toastty quit while it gave the
        /// process a message, and Claude's transcript could not be read to
        /// tell whether Claude took it.
        case directMessageInterrupted
        /// A direct session's process did not confirm that it took a
        /// message. Its terminal shows nothing of the agent. `agent` is the
        /// conversation's agent, which the notice names.
        case directDeliveryNotConfirmed(agent: AgentKind)
        /// Toastty quit, or the direct session's process ended, during the
        /// turn of this message (its display text, shortened). The agent of
        /// the conversation (`agent`) took the message, so the reply may be
        /// missing or incomplete.
        case turnCutOff(message: String, agent: AgentKind)
        /// The Codex coordinator may read only part of its instructions:
        /// its profile's arguments cannot take the raised limit.
        case instructionsMayBeCut
        case failure(String)
    }

    @Published private(set) var presentation = ToasttyConversationPresentationState(
        rows: [], phase: .live, revision: .initial, historyTruncated: false
    )
    /// The conversation's summary, or `nil` while Toastty reads none.
    @Published private(set) var summary: RemoteConversationSummary?
    @Published private(set) var interactionAnswerStates: [RemotePendingInteraction.ID: ToasttyInteractionAnswerState] = [:]
    /// The waiting requests that the chat has no form for: a permission
    /// request in a terminal, or a question that the answer form cannot
    /// show.
    @Published private(set) var pendingRequestsWithoutForm: Set<RemotePendingInteraction.ID> = []
    /// The composer's text. It is kept here so that it survives a switch to
    /// the terminal and back.
    @Published var draft = ""
    /// The coordinator's message that the composer's message answers, set
    /// by Reply on that message. It is kept with the text.
    @Published private(set) var replyTarget: CoordinatorReplyTarget?
    /// The user's answers to the coordinator's offers, for the offer cards:
    /// those in the conversation and those of the messages that wait.
    @Published private(set) var offerAnswers = ToasttyOfferAnswers()
    /// What the user chose and opened on the cards and did not send yet. The
    /// full view and the dock share it, as they share the draft, and so do
    /// the transcript and the rows above the field: a choice made in one is
    /// what Send answers sends in the others.
    let cardSelections = ToasttyOfferSelections()
    /// The answers in the conversation alone, as of the last change of its
    /// events.
    private var conversationOfferAnswers = ToasttyOfferAnswers()
    /// The tasks that the coordinator's cards in the conversation name. The
    /// chat reads only these tasks' records for the cards.
    @Published private(set) var cardTaskIDs: Set<UUID> = []
    /// The messages with cards in the whole conversation, oldest first, for
    /// the rows of cards that wait, with the cards that the user replied
    /// to. See "The cards that wait".
    @Published private(set) var cardMessages: [ToasttyCardMessage] = []
    /// The user's replies, in the whole conversation and among the messages
    /// that wait: a task's permission request that got one waits no more.
    @Published private(set) var cardReplies = ToasttyCardReplies()
    /// The messages with cards and the replies in the conversation alone,
    /// as of the last change of its messages with cards.
    private var conversationCardMessages: [ToasttyCardMessage] = []
    private var conversationCardReplies = ToasttyCardReplies()
    private var cardMessagesVersion: CardMessagesVersion?
    /// A card that the transcript scrolls to.
    @Published private(set) var cardReveal: ToasttyCardReveal?
    /// How high the user made the rows of waiting cards in each view of the
    /// chat. A view without one has the automatic height. Saved, so that it
    /// survives a relaunch.
    @Published private(set) var waitingCardsHeights: [Host: Double]
    /// The files attached to the composer's message, kept here with the
    /// text. Their changes are the model's changes.
    let attachmentDraft: DraftAttachments
    /// Take files dropped on each view's chat or composer's field. A drop
    /// gives that view's field the keyboard.
    private let panelDropTarget: AttachmentDropTarget
    private let dockDropTarget: AttachmentDropTarget
    /// A message with files is being sent: Toastty copies its files into
    /// the coordinator's folder. The composer waits until it is done.
    @Published private(set) var isSendingFiles = false
    /// The turn in which the user chose Queue on the chip. Steer is the
    /// default: the choice ends with a send, and with its turn.
    @Published private var queueChosenInTurn: RemoteInputEpoch?
    @Published var jumpToLiveEdgeRequest: UInt64 = 0
    /// Counts up each time the composer should take the keyboard.
    @Published private(set) var composerFocusRequest = 0
    /// A notice that an action left, until the next action or a dismiss.
    @Published private var transientNotice: Notice?
    /// Multiplies the size of all text in the chat. Saved, so that it
    /// survives a relaunch. See `changeTextScale`.
    @Published private(set) var textScale: Double
    /// Where the coordinator's messages that the user has not seen start.
    /// See "What the user has read".
    @Published private(set) var newMessages: ToasttyNewMessagesMarker?
    /// The coordinator's answer while its agent writes it, for a direct
    /// session. The transcript's last row draws its text. See "The answer
    /// as the agent writes it".
    var liveMessage: ToasttyLiveMessage { livePresenter.message }
    /// Whether the transcript draws `liveMessage`. It changes when an
    /// answer's text starts and when the transcript's row takes its place,
    /// not with the text.
    @Published private(set) var showsLiveMessage = false

    /// The composer's text view of the view that showed last, so that
    /// keyboard focus meant for the terminal under the chat can go to it.
    var composerTextView: NSTextView? {
        get {
            if let activeHost, let view = composerTextViews[activeHost]?.view { return view }
            return composerTextViews.values.lazy.compactMap(\.view).first
        }
        set { setComposerTextView(newValue, host: .panel) }
    }

    /// Each view's composer text view, held weakly.
    private var composerTextViews: [Host: WeakTextView] = [:]
    /// The views on screen now, with the panel each reads.
    private var viewers: [Host: UUID] = [:]
    /// The view that showed last. Its composer takes the keyboard.
    private(set) var activeHost: Host?
    /// The view whose composer takes the keyboard when it shows.
    private var focusOnShow: Host?

    static let pageSize = 200

    private weak var controller: CoordinatorController?
    private let access: any LocalConversationAccess
    private let now: () -> Date
    /// Whether Toastty is the active app: a chat on screen behind another
    /// app is not read.
    private let isAppActive: () -> Bool
    /// Makes Toastty the active app.
    private let activateApp: () -> Void
    /// The user left the chat, or has not read it yet in this run: the next
    /// read of the rows places the new messages' line again.
    private var placesNewMessagesLine = true
    /// The line marks the rows after this read point until the user leaves
    /// the chat again. `nil` while the chat draws no line.
    private var newMessagesAfter: RemoteCoordinatorChatReadPoint?
    /// Older pages are being read so that the line can go where the user
    /// stopped reading.
    private var isLoadingOlderForReadPoint = false
    /// The most older pages read to place the line after a relaunch.
    static let maximumOlderPagesForReadPoint = CoordinatorChatReadPoint.maximumOlderPages
    /// Where the text size is saved, or `nil` for a run that saves no
    /// preferences, such as an automation run.
    private let defaults: UserDefaults?
    private var subscription: (any LocalConversationSubscription)?
    private var observer: Task<Void, Never>?
    private var cancellables: Set<AnyCancellable> = []

    private var events: [ConversationEvent] = []
    private var loaded: LoadedPage?
    private var loadedTranscriptReadID: UUID?
    /// The file read whose verified page is on screen. Its old sequence
    /// numbers must never be used to fetch history or acknowledge a read.
    private var previewReadID: UUID?
    private var pendingSends: [PendingSend] = []
    private var lastJumpRequest: UInt64 = 0
    /// How long the agent's process may run without a report of its session
    /// before the chat says that it may wait in the terminal. Claude Code
    /// reports within a few seconds of its start.
    static let startGrace: TimeInterval = 8
    /// Shows the notice again once `startGrace` is over for this session.
    private var startGraceWake: (sessionID: String, task: Task<Void, Never>)?
    /// The newest text that the direct session in `panelID` reported.
    private var livePartial: (panelID: UUID, text: DirectSessionPartialText)?
    /// Shows that text at the chat's pace, until its row is in the
    /// transcript. The iPhone's chat uses the same rules.
    private lazy var livePresenter = ToasttyLiveMessagePresenter(
        canShow: { [weak self] in
            guard let self, let live = self.livePartial else { return false }
            return self.viewers.isEmpty == false && self.subscription?.panelID == live.panelID
        },
        hasRow: { [weak self] eventIDs in
            guard let self, self.loaded != nil else { return false }
            return self.events.reversed().contains { eventIDs.contains($0.eventID) }
        },
        onShowsMessageChange: { [weak self] shows in self?.showsLiveMessage = shows },
        onStart: { id in
            ToasttyLog.info("The chat shows the coordinator's answer while its agent writes it", category: .tasks, metadata: [
                "session": id.session,
                "serial": String(id.serial),
            ])
        },
        onEnd: { shown in
            let metadata = [
                "session": shown.id.session,
                "serial": String(shown.id.serial),
                "reason": shown.reason,
                "draws": String(shown.draws),
                "text_bytes": String(shown.textBytes),
                "shown_ms": String(Int(shown.duration / .milliseconds(1))),
            ]
            if shown.reason == "row_did_not_come" {
                ToasttyLog.warning("The chat stopped showing the coordinator's live answer", category: .tasks, metadata: metadata)
            } else {
                ToasttyLog.info("The chat stopped showing the coordinator's live answer", category: .tasks, metadata: metadata)
            }
        }
    )

    /// The sequence space the loaded events belong to.
    fileprivate struct LoadedPage: Equatable {
        var conversationID: RemoteConversationID
        var projectionRunID: RemoteProjectionRunID
        var projectionGeneration: UInt64
        var firstAvailableSequence: UInt64
    }

    init(
        controller: CoordinatorController,
        access: any LocalConversationAccess,
        defaults: UserDefaults? = nil,
        now: @escaping () -> Date = Date.init,
        isAppActive: @escaping () -> Bool = { NSApplication.shared.isActive },
        // A drop from another app is the user's move into Toastty, as a
        // file dropped on a terminal is.
        activateApp: @escaping () -> Void = { NSApp.activate(ignoringOtherApps: true) },
        attachmentStagingURL: URL = FileManager.default.temporaryDirectory
            .appending(path: "toastty-coordinator-composer/\(UUID().uuidString)", directoryHint: .isDirectory)
    ) {
        self.controller = controller
        self.access = access
        self.defaults = defaults
        self.now = now
        self.isAppActive = isAppActive
        self.activateApp = activateApp
        textScale = (defaults?.object(forKey: Self.textScaleDefaultsKey) as? Double)
            .map(Self.normalizedTextScale) ?? Self.defaultTextScale
        waitingCardsHeights = Self.savedWaitingCardsHeights(in: defaults)
        let attachmentDraft = DraftAttachments(stagingDirectoryURL: attachmentStagingURL)
        self.attachmentDraft = attachmentDraft
        panelDropTarget = AttachmentDropTarget(attachments: attachmentDraft)
        dockDropTarget = AttachmentDropTarget(attachments: attachmentDraft)
        attachmentDraft.isEditable = { [weak self] in self?.isSendingFiles == false }
        attachmentDraft.onError = { [weak self] message in
            self?.transientNotice = .failure(message)
            self?.publishMetadata()
        }
        panelDropTarget.onDrop = { [weak self] in self?.takeKeyboardAfterDrop(host: .panel) }
        dockDropTarget.onDrop = { [weak self] in self?.takeKeyboardAfterDrop(host: .dock) }
        attachmentDraft.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        // Leaving Toastty for another app is leaving the chat.
        Publishers.Merge(
            NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification),
            NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)
        )
        .sink { [weak self] _ in
            MainActor.assumeIsolated { self?.appActivityChanged() }
        }
        .store(in: &cancellables)
        // The draft's own copies go with the app. Files that a waiting
        // message holds are the controller's.
        NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)
            .sink { [weak attachmentDraft] _ in
                MainActor.assumeIsolated { attachmentDraft?.removeStagingDirectoryNow() }
            }
            .store(in: &cancellables)
        // What waits, and why, changes the tail of the chat and the notice.
        // `sink` runs before the new value is stored.
        controller.objectWillChange
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in self?.publishMetadata() }
            }
            .store(in: &cancellables)
        controller.typedEntries
            .sink { [weak self] entry in self?.noteTyped(entry) }
            .store(in: &cancellables)
    }

    deinit {
        observer?.cancel()
        startGraceWake?.task.cancel()
    }

    // MARK: - Lifetime

    /// The panel whose conversation the model reads now.
    var shownPanelID: UUID? { subscription?.panelID }

    /// Starts to read the conversation in `panelID`, the coordinator's
    /// terminal, for the view at `host`. Call it while that view is on
    /// screen.
    func show(panelID: UUID, host: Host = .panel) {
        if viewers.isEmpty { placesNewMessagesLine = true }
        viewers[host] = panelID
        activeHost = host
        subscribe(to: panelID)
        updateLiveMessage()
        if let focusOnShow {
            self.focusOnShow = nil
            if focusOnShow == host { requestComposerFocus() }
        }
    }

    /// Stops reading the conversation in `panelID` for the view at `host`.
    /// After a restart the coordinator has a new terminal, and the view of
    /// the old one goes away after the view of the new one showed: it must
    /// not end the new view's reading. While another view shows, the model
    /// reads on for that view.
    func hide(panelID: UUID, host: Host = .panel) {
        guard viewers[host] == panelID else { return }
        viewers[host] = nil
        if activeHost == host {
            activeHost = viewers.keys.first
        }
        if let activeHost, let shownPanelID = viewers[activeHost] {
            subscribe(to: shownPanelID)
        } else {
            placesNewMessagesLine = true
            endSubscription()
        }
        updateLiveMessage()
    }

    /// Stops reading, for every view. The rows stay as they are, and so do
    /// the messages that wait for their echo: the next `show` reads on from
    /// here.
    func hide() {
        viewers.removeAll()
        activeHost = nil
        placesNewMessagesLine = true
        endSubscription()
        updateLiveMessage()
    }

    /// The composer's text view of the view at `host`.
    func setComposerTextView(_ textView: NSTextView?, host: Host) {
        composerTextViews[host] = textView.map(WeakTextView.init)
    }

    /// Whether the composer of the view at `host` has the keyboard in its
    /// window.
    func composerHasKeyboard(host: Host) -> Bool {
        guard let view = composerTextViews[host]?.view, let window = view.window else { return false }
        return window.firstResponder === view
    }

    private func subscribe(to panelID: UUID) {
        guard subscription?.panelID != panelID else { return }
        endSubscription()
        let subscription = access.subscribeToConversation(inPanel: panelID)
        self.subscription = subscription
        let changes = subscription.changes
        observer = Task { @MainActor [weak self] in
            for await _ in changes {
                self?.refresh()
            }
        }
        refresh()
    }

    private func endSubscription() {
        observer?.cancel()
        observer = nil
        subscription?.cancel()
        subscription = nil
    }

    // MARK: - Reading

    private func refresh() {
        guard let subscription else { return }
        let snapshot = subscription.snapshot(at: now())
        // A new event leaves the summary as it was; publish it only when it
        // changed, so the chat does not draw again for an equal value.
        if summary != snapshot?.summary {
            summary = snapshot?.summary
        }
        reconcileQuestionAnswers(snapshot?.pendingInteractions ?? [])
        // Replay batches are historical output, not new live messages.
        // Wait for the reader's boundary instead of guessing from a pause;
        // a long transcript can take seconds and have gaps between batches.
        guard subscription.isReadingInitialTranscript == false else {
            showVerifiedPage(from: subscription)
            return
        }
        previewReadID = nil
        guard let summary = snapshot?.summary else {
            // The coordinator's agent ended by itself: the chat keeps that
            // conversation's rows until the next start, so the user sees
            // where it stopped, and while Resume goes on with it. A message
            // that waited for its echo does not get one.
            if controller?.keepsEndedConversation == true, loaded != nil {
                pendingSends.removeAll()
                publishMetadata()
                return
            }
            // No agent conversation in the terminal: none started yet, or
            // Toastty cannot read this agent's.
            if events.isEmpty == false || loaded != nil || presentation.rows.isEmpty == false
                || presentation.phase != .live {
                events = []
                loaded = nil
                pendingSends.removeAll()
                updateCardMessages([], runID: nil, generation: 0)
                publishRows(revision: .rebuilt)
            } else {
                publishMetadata()
            }
            return
        }
        if let loaded, loaded.conversationID == summary.conversationID,
           loadedTranscriptReadID == subscription.transcriptReadID {
            appendNewEvents(from: subscription, loaded: loaded)
        } else {
            loadNewestPage(from: subscription)
        }
    }

    private func showVerifiedPage(from subscription: any LocalConversationSubscription) {
        if let readID = subscription.transcriptReadID, let verified = subscription.verifiedInitialPage,
           case let page = verified.events,
           !page.events.isEmpty, page.conversationID == subscription.conversationID {
            guard previewReadID != readID else { return }
            previewReadID = readID
            events = []
            loaded = nil
            updateCardMessages(verified.cardMessages, runID: page.projectionRunID, generation: page.projectionGeneration)
            cardTaskIDs = ToasttyMessageCards.taskIDs(in: page.events)
            conversationOfferAnswers = ToasttyOfferAnswers(events: page.events)
            updateOfferAnswers()
            presentation = ToasttyConversationPresentationState(
                rows: rows(for: page.events, runID: page.projectionRunID, generation: page.projectionGeneration),
                sendItems: sendItems(), phase: .live, revision: .initial, historyTruncated: false
            )
        } else if presentation.phase != .loading || !presentation.rows.isEmpty {
            previewReadID = nil
            events = []
            loaded = nil
            updateCardMessages([], runID: nil, generation: 0)
            conversationOfferAnswers = ToasttyOfferAnswers()
            updateOfferAnswers()
            presentation = ToasttyConversationPresentationState(
                rows: [], sendItems: sendItems(), phase: .loading, revision: .initial, historyTruncated: false
            )
        }
    }

    /// Gives each waiting request that the chat can answer its form. A
    /// question has one. A permission request has one only while the agent
    /// is a direct session: a terminal's permission prompt takes its answer
    /// in the terminal, and Toastty does not type it there.
    private func reconcileQuestionAnswers(_ pending: [RemotePendingInteraction]) {
        var updated: [RemotePendingInteraction.ID: ToasttyInteractionAnswerState] = [:]
        var withoutForm: Set<RemotePendingInteraction.ID> = []
        defer {
            if withoutForm != pendingRequestsWithoutForm { pendingRequestsWithoutForm = withoutForm }
        }
        let answersPermissions = controller?.status?.agentIsDirectSession == true
        for interaction in pending where interaction.state == .pending {
            let hasForm = switch interaction.kind {
            case .question: true
            case .permission: answersPermissions && interaction.permission != nil
            case .structuredChoice, .freeForm: false
            }
            guard hasForm,
                  let responseID = interaction.responseID, !responseID.isEmpty,
                  let questions = interaction.questions, RemoteQuestionAnswerValidation.supports(questions) else {
                withoutForm.insert(interaction.id)
                continue
            }
            let key = ToasttyInteractionAnswerKey(
                interactionID: interaction.id, responseID: responseID, inputEpoch: interaction.inputEpoch
            )
            if let current = interactionAnswerStates[interaction.id], current.key == key {
                updated[interaction.id] = current
            } else {
                updated[interaction.id] = ToasttyInteractionAnswerState(key: key, questions: questions)
            }
        }
        // An answered request keeps no state here: a direct session's
        // resolution names the decision and who gave it, and the card
        // shows that.
        if updated != interactionAnswerStates { interactionAnswerStates = updated }
    }

    func editQuestionAnswer(_ id: RemotePendingInteraction.ID, _ edit: ToasttyInteractionAnswerEdit) {
        guard var state = interactionAnswerStates[id] else { return }
        state.apply(edit)
        if state != interactionAnswerStates[id] { interactionAnswerStates[id] = state }
    }

    func submitQuestionAnswer(_ id: RemotePendingInteraction.ID) {
        guard let subscription, let conversationID = subscription.conversationID,
              var state = interactionAnswerStates[id], state.canSubmit,
              let answers = state.canonicalAnswers else { return }
        let request = RemoteQuestionAnswerRequest(
            conversationID: conversationID,
            interactionID: state.key.interactionID,
            responseID: state.key.responseID,
            expectedInputEpoch: state.key.inputEpoch,
            clientRequestID: UUID().uuidString.lowercased(),
            answers: answers
        )
        switch subscription.answerQuestion(request) {
        case .submitted, .duplicate:
            state.status = .awaitingAgent
            // Until the request's resolution comes, the card names the
            // decision that this Mac sent.
            state.retryRequest = request
        case .rejected(reason: .invalidAnswers):
            state.status = .failed("Review every answer and try again.")
        case .rejected:
            state.status = .unavailable("This answer is no longer available in chat.")
        }
        interactionAnswerStates[id] = state
    }

    private func loadNewestPage(from subscription: any LocalConversationSubscription) {
        loadedTranscriptReadID = subscription.transcriptReadID
        let wasEmpty = presentation.rows.isEmpty
        guard case .page(let page) = subscription.events(before: nil, limit: Self.pageSize) else {
            events = []
            loaded = nil
            publishRows(revision: .rebuilt)
            return
        }
        events = page.events
        loaded = LoadedPage(page)
        updateCardMessages(from: subscription)
        reconcilePendingSends(with: page.events)
        // Replay can fill this page with history after a receipt arrived.
        // Keep the temporary row only if the host still waits for its echo.
        pendingSends.removeAll { subscription.awaitsSendConfirmation(clientRequestID: $0.id) == false }
        publishRows(revision: wasEmpty ? .initial : .rebuilt)
    }

    private func appendNewEvents(from subscription: any LocalConversationSubscription, loaded: LoadedPage) {
        var appended: [ConversationEvent] = []
        var afterSequence = events.last?.sequence ?? 0
        // Bounded, so a conversation that grows faster than it is read
        // cannot hold the main actor. The next change continues.
        for _ in 0 ..< 20 {
            let cursor = ConversationEventCursor(
                projectionRunID: loaded.projectionRunID,
                projectionGeneration: loaded.projectionGeneration,
                afterSequence: afterSequence
            )
            guard case .page(let page) = subscription.events(after: cursor, limit: Self.pageSize) else {
                // The event sequence restarted: read the conversation anew.
                pendingSends.removeAll()
                loadNewestPage(from: subscription)
                return
            }
            self.loaded?.firstAvailableSequence = page.firstAvailableSequence ?? loaded.firstAvailableSequence
            guard let last = page.events.last else { break }
            appended.append(contentsOf: page.events)
            afterSequence = last.sequence
            if last.sequence >= page.latestSequence { break }
        }
        guard appended.isEmpty == false else {
            publishMetadata()
            updateReadPoint()
            return
        }
        events.append(contentsOf: appended)
        updateCardMessages(from: subscription)
        reconcilePendingSends(with: appended)
        publishRows(revision: .appended)
    }

    /// Reads the page before the oldest loaded event, or every page back to
    /// the event `sequence`.
    func loadOlder(through sequence: UInt64? = nil) {
        guard let subscription, subscription.isReadingInitialTranscript == false,
              let loaded, let first = events.first else { return }
        var older: [ConversationEvent] = []
        var firstSequence = first.sequence
        repeat {
            let cursor = ConversationEventBackwardCursor(
                projectionRunID: loaded.projectionRunID,
                projectionGeneration: loaded.projectionGeneration,
                beforeSequence: firstSequence
            )
            guard case .page(let page) = subscription.events(before: cursor, limit: Self.pageSize) else {
                refresh()
                return
            }
            self.loaded?.firstAvailableSequence = page.firstAvailableSequence ?? loaded.firstAvailableSequence
            guard let pageFirst = page.events.first else { break }
            older.insert(contentsOf: page.events, at: 0)
            firstSequence = pageFirst.sequence
        } while sequence.map { firstSequence > $0 } ?? false
        guard older.isEmpty == false else {
            publishMetadata()
            return
        }
        let anchor = presentation.rows.first?.id
        events.insert(contentsOf: older, at: 0)
        publishRows(revision: .prepended, prependAnchorID: anchor)
    }

    private var hasOlder: Bool {
        guard let loaded, let first = events.first else { return false }
        return first.sequence > loaded.firstAvailableSequence
    }

    /// Toastty keeps a bounded number of events. Say so once the reader
    /// reached the oldest one it has.
    private var historyTruncated: Bool {
        guard let loaded else { return false }
        return hasOlder == false && loaded.firstAvailableSequence > 1
    }

    // MARK: - Publishing

    private func rows(
        for events: [ConversationEvent], runID: RemoteProjectionRunID, generation: UInt64
    ) -> [ToasttyTranscriptRow] {
        CoordinatorChatTranscript.rows(
            from: events, projectionRunID: runID, projectionGeneration: generation,
            isSentFromThisMac: { [weak controller] id in controller?.didType(messageID: id) ?? false },
            isQuietDigest: { [weak controller] text in controller?.isQuietDigest(text) ?? false },
            timeText: Self.timeText
        )
    }

    private func publishRows(revision: ToasttyTranscriptRevision, prependAnchorID: ToasttyTranscriptRowID? = nil) {
        let rows = loaded.map { self.rows(for: events, runID: $0.projectionRunID, generation: $0.projectionGeneration) } ?? []
        conversationOfferAnswers = ToasttyOfferAnswers(events: loaded == nil ? [] : events)
        updateOfferAnswers()
        let cardTaskIDs = ToasttyMessageCards.taskIDs(in: loaded == nil ? [] : events)
        if cardTaskIDs != self.cardTaskIDs { self.cardTaskIDs = cardTaskIDs }
        presentation = ToasttyConversationPresentationState(
            rows: rows,
            sendItems: sendItems(),
            phase: .live,
            revision: revision,
            historyTruncated: historyTruncated,
            hasOlder: hasOlder,
            prependAnchorID: prependAnchorID
        )
        // In the same pass: the row of the answer that the agent wrote
        // takes the live text's place.
        updateLiveMessage()
        updateReadPoint()
    }

    /// Publishes what changed around the rows: the waiting messages and the
    /// notice.
    private func publishMetadata() {
        let next = presentation.updatingMetadata(
            sendItems: sendItems(),
            phase: presentation.phase,
            revision: .metadataOnly,
            historyTruncated: historyTruncated,
            hasOlder: hasOlder,
            isLoadingOlder: false,
            prependAnchorID: nil
        )
        if next != presentation { presentation = next }
        updateOfferAnswers()
    }

    /// An answer counts from the click on Send answers: its message can
    /// wait for the coordinator's prompt, and the conversation shows it
    /// only after Toastty typed it. A waiting message that the user removes
    /// gives the card its buttons back. A reply to a card counts from its
    /// Send in the same way: its row leaves, and comes back when the user
    /// takes the message back.
    private func updateOfferAnswers() {
        var waiting = pendingSends.map(\.text)
        if let controller {
            waiting += (controller.pausedEntries + controller.queuedEntries).map(\.text)
        }
        waiting += summary?.inputControl?.queuedMessages.map(\.text) ?? []
        let next = conversationOfferAnswers.adding(waitingMessages: waiting)
        if next != offerAnswers { offerAnswers = next }
        let replies = conversationCardReplies.adding(waitingMessages: waiting + (subscription?.typedReplies ?? []))
        if replies != cardReplies { cardReplies = replies }
        let messages = replies.marking(conversationCardMessages, timeText: Self.timeText)
        if messages != cardMessages { cardMessages = messages }
    }

    /// How the chat shows a time, such as a digest line's.
    private static func timeText(_ date: Date) -> String {
        CoordinatorChatTranscript.timeText(date)
    }

    /// The tail of the chat: messages typed but not shown yet, then the
    /// messages that wait, in the order they will be typed.
    private func sendItems() -> [ToasttySendPresentationItem] {
        // A waiting message shows as its row will: a quick entry message
        // without Toastty's first line, and a digest or a message from
        // `coordinator send` as its line or card.
        var items = pendingSends.map { pending in
            let parts = CoordinatorMessageHeader.displayParts(of: pending.text)
            return ToasttySendPresentationItem(
                clientRequestID: pending.id,
                text: parts.text,
                content: .optimistic(response: .accepted),
                // The caption its row will show, so the bubble keeps its
                // size when the row replaces it.
                sentCaption: pending.steered
                    ? ToasttyUserMessageCaption.text(origin: .local, deliveryMode: .steer)
                    : nil,
                quote: CoordinatorChatTranscript.quote(of: pending.text),
                attachments: parts.attachmentPaths.map { URL(fileURLWithPath: $0) },
                hostMessage: CoordinatorChatTranscript.hostMessage(pending.text, timeText: Self.timeText(pending.typedAt))
            )
        }
        guard let controller else { return items }
        // A waiting message's line or card says so in place of a time.
        let waitingTime = "waiting"
        // Only a message the user wrote in the chat can go into the running
        // turn.
        let turnTakesSteer = controller.canSteer
        // A message that the coordinator never took names the agent of its
        // conversation, as a phone's chat names it. After the agent ended,
        // the chat has no conversation: the name is the ended agent's.
        let notSentWarning = Self.quitBeforeTakenWarning(
            agentName: summary?.provider.productName
                ?? controller.endedAgentName
                ?? controller.directSessionAgent?.productName
                ?? CoordinatorCutOffText.defaultAgentName
        )
        for (index, entry) in controller.pausedEntries.enumerated() {
            items.append(ToasttySendPresentationItem(
                clientRequestID: entry.id,
                text: CoordinatorMessageHeader.displayText(of: entry.text),
                content: .queued(ToasttyQueuedSendPresentation(
                    position: index + 1,
                    attachmentCount: Self.attachmentCount(of: entry.text),
                    isPaused: true,
                    canSteer: turnTakesSteer && entry.canBeSteered,
                    warning: entry.quitBeforeTaken ? notSentWarning : nil
                )),
                quote: CoordinatorChatTranscript.quote(of: entry.text),
                hostMessage: CoordinatorChatTranscript.hostMessage(entry.text, timeText: waitingTime)
            ))
        }
        // A phone's queue is in the conversation. Its messages go first:
        // Toastty types them as the prompt opens, before the controller
        // looks. The chat cannot change them. A phone's reply shows with
        // its quote, as the Mac's own does.
        var position = 0
        let control = summary?.inputControl
        for message in control?.queuedMessages ?? [] {
            position += 1
            items.append(ToasttySendPresentationItem(
                clientRequestID: message.clientRequestID,
                text: CoordinatorMessageHeader.displayText(of: message.text),
                content: .queued(ToasttyQueuedSendPresentation(
                    position: position,
                    attachmentCount: message.attachmentCount,
                    isPaused: control?.isQueuePaused ?? false,
                    canSteer: false,
                    canChange: false
                )),
                quote: CoordinatorChatTranscript.quote(of: message.text)
            ))
        }
        if control?.isQueuePaused == true { position = 0 }
        for entry in controller.queuedEntries {
            position += 1
            items.append(ToasttySendPresentationItem(
                clientRequestID: entry.id,
                text: CoordinatorMessageHeader.displayText(of: entry.text),
                content: .queued(ToasttyQueuedSendPresentation(
                    position: position,
                    attachmentCount: Self.attachmentCount(of: entry.text),
                    isPaused: false,
                    canSteer: turnTakesSteer && entry.canBeSteered,
                    waitingCaption: Self.waitingCaption(position: position, hold: controller.hold)
                )),
                quote: CoordinatorChatTranscript.quote(of: entry.text),
                hostMessage: CoordinatorChatTranscript.hostMessage(entry.text, timeText: waitingTime)
            ))
        }
        return items
    }

    /// On a paused message that the coordinator's agent never took: a
    /// direct session's process got it before Toastty quit, or it waited
    /// for a conversation that ended. `agentName` names the conversation's
    /// agent.
    static func quitBeforeTakenWarning(agentName: String) -> String {
        CoordinatorCutOffText.notSent(agentName: agentName) + " Send it, edit it, or remove it."
    }

    /// The files that a waiting message names, as Toastty wrote them.
    static func attachmentCount(of text: String) -> Int {
        CoordinatorMessageHeader.attachedFiles(in: text)?.paths.count ?? 0
    }

    /// Why a message waits, when that is not the running turn.
    static func waitingCaption(position: Int, hold: CoordinatorSendHold?) -> String? {
        switch hold {
        case .busy, .awaitingTurn, .settling, nil:
            nil
        case .noSession:
            "Queued \(position) · waits for the agent"
        case .agentStarting:
            "Queued \(position) · waits for the agent to start"
        case .userDraft:
            "Queued \(position) · waits for the text in the terminal"
        case .terminalDialog:
            "Queued \(position) · waits for your answer in the terminal"
        case .terminalUnavailable, .promptNotOpen:
            "Queued \(position) · waits for the prompt"
        case .notSaved:
            "Queued \(position) · Toastty could not save it, and tries again"
        }
    }

    /// The chat shows Toasty's introduction in place of an empty
    /// transcript while the conversation is new and has no message: for a
    /// new coordinator, and after Restart. A conversation that a relaunch
    /// resumes never shows it, so it cannot show while that one loads.
    var showsIntroduction: Bool {
        guard controller?.hasNewConversation == true, presentation.sendItems.isEmpty else { return false }
        switch presentation.phase {
        case .live, .loading: break
        case .resyncing, .stale, .failure: return false
        }
        // A new conversation starts with the marker of its binding to the
        // terminal, which is no message.
        return presentation.rows.allSatisfy { row in
            if case .sessionBindingChanged = row.content { return true }
            return false
        }
    }

    /// What the chat says above the composer now. It reads the session's
    /// state, so a view that shows it also observes the session store.
    var notice: Notice? {
        transientNotice ?? standingNotice()
    }

    private func standingNotice() -> Notice? {
        guard let controller, let status = controller.status else { return nil }
        switch status.agentState {
        case .notRunning:
            if status.awaitsSignIn { return .awaitingSignIn }
            // Before Resume: a start with no sign-in fails again, and the
            // start after Sign In goes on with the same conversation.
            if status.startFailureNeedsSignIn, let reason = status.startFailure {
                return .agentNeedsSignIn(reason: reason)
            }
            if controller.canResumeEndedAgent, let reason = status.startFailure {
                return .agentEnded(reason: reason)
            }
            return .agentNotRunning(reason: status.startFailure)
        case .starting:
            return status.agentIsDirectSession ? .directAgentStarting : .agentStarting
        case .running:
            break
        }
        // The terminal of a direct session is a plain shell. Each notice
        // that sends the user there is wrong for it.
        if status.agentIsDirectSession {
            return directSessionNotice(controller: controller)
        }
        if status.hold == .terminalDialog { return .awaitingAnswerInTerminal }
        if status.session?.status?.kind == .needsApproval {
            return needsTerminalForPendingAnswer ? .awaitingAnswerInTerminal : nil
        }
        // The agent's process runs, but the agent has not reported its
        // session. Toastty then has no conversation of its to read, or only
        // the one Toastty made when it launched the agent, which stays in
        // `starting` until the agent's first report. A login or a
        // folder-trust prompt in the terminal looks like this. An agent
        // that Toastty does not follow reports nothing, so its state says
        // nothing about its start.
        guard let summary else {
            return startNotice(for: status.session)
        }
        if summary.state == .starting, ProviderTranscriptSupport.isManagedProvider(summary.provider) {
            return startNotice(for: status.session)
        }
        switch summary.inputAvailability {
        case .pendingInteraction:
            return needsTerminalForPendingAnswer ? .awaitingAnswerInTerminal : nil
        case .localDraft:
            return .terminalDraft
        default:
            if controller.hasInterruptedEntry { return .typingInterrupted }
            return controller.mayReadPartOfItsInstructions ? .instructionsMayBeCut : nil
        }
    }

    /// What the chat says while the agent is a direct session and runs.
    /// The session's process says what waits, so the notice reads only the
    /// conversation: a request with a form in the chat needs no notice.
    private func directSessionNotice(controller: CoordinatorController) -> Notice? {
        guard let summary else { return .directAgentStarting }
        if summary.state == .starting, ProviderTranscriptSupport.isManagedProvider(summary.provider) {
            return .directAgentStarting
        }
        if case .pendingInteraction(let ids) = summary.inputAvailability {
            return ids.contains(where: pendingRequestsWithoutForm.contains) ? .awaitingAnswerOutsideChat : nil
        }
        if let cutOff = controller.cutOffMessage {
            // The saved record keeps the cut-off message with the agent
            // of its conversation.
            return .turnCutOff(
                message: Self.excerpt(of: cutOff.text),
                agent: controller.directSessionAgent ?? summary.provider
            )
        }
        if controller.hasInterruptedEntry { return .directMessageInterrupted }
        return nil
    }

    /// The first line of a message's display text, shortened for a notice.
    static func excerpt(of text: String, limit: Int = 80) -> String {
        var display = CoordinatorMessageHeader.displayText(of: text)
        switch CoordinatorMessageHeader.kind(of: text) {
        case .fromSender, .digest:
            // Toastty's first line names the sender: the text is after it.
            display = display.firstIndex(where: \.isNewline).map { String(display[display.index(after: $0)...]) } ?? display
        default:
            break
        }
        display = display.trimmingCharacters(in: .whitespacesAndNewlines)
        let line = display.split(whereSeparator: \.isNewline).first.map(String.init) ?? display
        guard line.count > limit || line.count < display.count else { return line }
        return String(line.prefix(limit)).trimmingCharacters(in: .whitespaces) + "…"
    }

    private var needsTerminalForPendingAnswer: Bool {
        guard case .pendingInteraction(let ids) = summary?.inputAvailability, !ids.isEmpty else { return true }
        return ids.contains { id in
            guard let state = interactionAnswerStates[id] else { return true }
            if case .unavailable = state.status { return true }
            return false
        }
    }

    /// What the chat says while the agent's process runs and the agent has
    /// not reported its session: that it starts, and after `startGrace`
    /// that it may wait in the terminal.
    private func startNotice(for session: SessionRecord?) -> Notice {
        guard let session else { return .agentStarting }
        let remaining = session.startedAt.addingTimeInterval(Self.startGrace).timeIntervalSince(now())
        guard remaining > 0 else { return .startWaitsInTerminal }
        // Nothing changes when the time is over, so the model says that
        // the notice changed.
        if startGraceWake?.sessionID != session.sessionID {
            startGraceWake?.task.cancel()
            startGraceWake = (session.sessionID, Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(for: .seconds(remaining))
                } catch {
                    return
                }
                self?.objectWillChange.send()
            })
        }
        return .agentStarting
    }

    // MARK: - Messages that were typed

    private func noteTyped(_ entry: CoordinatorController.TypedEntry) {
        // Without the conversation there is no echo to wait for.
        guard entry.echoesInConversation, subscription != nil else { return }
        guard events.contains(where: { Self.echoedRequestID($0) == entry.id }) == false else { return }
        pendingSends.append(PendingSend(id: entry.id, text: entry.text, steered: entry.steered, typedAt: now()))
        publishMetadata()
    }

    /// Drops each pending message that the conversation now shows, and
    /// reports each one that the conversation gave up on.
    private func reconcilePendingSends(with newEvents: [ConversationEvent]) {
        guard pendingSends.isEmpty == false else { return }
        for event in newEvents {
            if let id = Self.echoedRequestID(event) {
                pendingSends.removeAll { $0.id == id }
            } else if case .sendDeliveryUnconfirmed(let payload) = event.payload,
                      pendingSends.contains(where: { $0.id == payload.clientRequestID }) {
                pendingSends.removeAll { $0.id == payload.clientRequestID }
                transientNotice = controller?.status?.agentIsDirectSession == true
                    ? .directDeliveryNotConfirmed(agent: event.provider)
                    : .deliveryNotConfirmed
            }
        }
    }

    private static func echoedRequestID(_ event: ConversationEvent) -> String? {
        guard case .userMessage(let payload) = event.payload else { return nil }
        return payload.clientRequestID
    }

    // MARK: - The composer's actions

    /// The composer has text or files, and no file is still being copied.
    var canSend: Bool {
        isSendingFiles == false
            && attachmentDraft.pendingCount == 0
            && (draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                || attachmentDraft.attachments.isEmpty == false)
    }

    /// A turn runs that Stop can end.
    var canStop: Bool {
        summary?.inputControl?.canInterrupt == true
    }

    /// While a turn runs, what Send does with the composer's text: Steer
    /// when the turn can take it and the user did not choose Queue, Queue
    /// otherwise. `nil` while no turn runs: Send then types at the open
    /// prompt, or the message waits as before.
    var delivery: CoordinatorComposerDelivery? {
        guard let controller else { return nil }
        let turnIsUnderWay = summary.map(Self.turnIsUnderWay)
            // Toastty reads no conversation of this agent: the status it
            // reports says whether it works.
            ?? (controller.session?.status?.kind == .working)
        guard turnIsUnderWay else { return nil }
        let canSteer = controller.canSteer
        return CoordinatorComposerDelivery(steers: canSteer && queueSelected == false, canSteer: canSteer)
    }

    /// The user chose Queue on the chip in the turn that runs now.
    var queueSelected: Bool {
        get {
            guard let queueChosenInTurn else { return false }
            return queueChosenInTurn == summary?.inputControl?.turnEpoch
        }
        set {
            queueChosenInTurn = newValue ? summary?.inputControl?.turnEpoch : nil
        }
    }

    /// A turn runs, or waits within itself for the user's answer to a
    /// question or a permission. The answer belongs in the terminal, so a
    /// message then queues.
    private static func turnIsUnderWay(_ summary: RemoteConversationSummary) -> Bool {
        if case .pendingInteraction = summary.inputAvailability { return true }
        return summary.inputControl?.turnEpoch != nil
    }

    /// Sends the composer's text as the user's message, with its files.
    /// While a turn runs it goes into that turn, unless the user chose
    /// Queue or `queueing` is set (Command-Return), or the turn cannot take
    /// it when Toastty types it.
    func send(queueing: Bool = false) {
        guard canSend, let controller else { return }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let steering = queueing == false && queueSelected == false
        let reply = replyTarget
        guard attachmentDraft.attachments.isEmpty == false else {
            do {
                try controller.sendUserText(reply?.message(text: text) ?? text, steering: steering)
                draft = ""
                replyTarget = nil
                didSend()
            } catch {
                transientNotice = .failure(error.localizedDescription)
            }
            publishMetadata()
            return
        }
        // Files that a waiting message holds are in the coordinator's
        // folder already. The draft's own copies are copied there first.
        let attachments = attachmentDraft.attachments
        let message = CoordinatorUserMessage(
            text: text,
            files: attachments.filter(\.isDraftCopy).map(\.url),
            stagedFiles: attachments.filter { $0.isDraftCopy == false }.map(\.url),
            reply: reply
        )
        isSendingFiles = true
        Task { @MainActor [weak self] in
            do {
                _ = try await controller.sendUserMessage(message, steering: steering)
                guard let self else { return }
                isSendingFiles = false
                draft = ""
                if replyTarget == reply { replyTarget = nil }
                attachmentDraft.clear()
                didSend()
            } catch {
                self?.isSendingFiles = false
                self?.transientNotice = .failure(error.localizedDescription)
            }
            self?.publishMetadata()
        }
    }

    private func didSend() {
        // The user answered: what is above the composer is read.
        markAllRead()
        // The next message steers again, as the default.
        queueSelected = false
        transientNotice = nil
        lastJumpRequest &+= 1
        jumpToLiveEdgeRequest = lastJumpRequest
    }

    /// **Files…** in the composer's ＋ menu.
    func chooseFiles() {
        guard attachmentDraft.canEdit, attachmentDraft.canAttachMore else { return }
        let openPanel = DraftAttachments.makeOpenPanel()
        let finish: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            MainActor.assumeIsolated {
                guard let self else { return }
                if response == .OK {
                    self.attachmentDraft.attachFiles(openPanel.urls)
                }
                self.requestComposerFocus()
            }
        }
        if let window = composerTextView?.window {
            openPanel.beginSheetModal(for: window, completionHandler: finish)
        } else {
            openPanel.begin(completionHandler: finish)
        }
    }

    /// Reply on one of the coordinator's messages: the composer's message
    /// answers it, and the composer takes the keyboard. A second Reply
    /// replaces the first.
    func reply(to request: ToasttyMessageReplyRequest) {
        guard isSendingFiles == false else { return }
        // The field holds another sender's message, taken back with Edit.
        // As a reply it would read as the user's.
        guard CoordinatorMessageHeader.hasOtherHeader(draft) == false else {
            transientNotice = .failure(Self.otherHeaderReplyRefusal)
            return
        }
        replyTarget = CoordinatorReplyTarget(request)
        requestComposerFocus()
    }

    /// Reply on a task's approval card: the composer's message answers
    /// the task's question, which the reply quotes with the task's link, so
    /// the coordinator reads which task and question the user means. The
    /// reply's time is when the task asked: it names this request, also
    /// when the task asks the same question again while the reply waits
    /// (`ToasttyCardReplies.repliedToQuestion`).
    func reply(toApprovalOf taskID: UUID, title: String, question: String, askedAt: Date) {
        guard isSendingFiles == false else { return }
        guard CoordinatorMessageHeader.hasOtherHeader(draft) == false else {
            transientNotice = .failure(Self.otherHeaderReplyRefusal)
            return
        }
        replyTarget = CoordinatorReplyTarget(
            text: CoordinatorMessageHeader.quoteText(
                CoordinatorMessageHeader.taskQuestionQuote(taskID: taskID, title: title, question: question)
            ),
            time: CoordinatorMessageHeader.replyTime(Self.timeText(askedAt))
        )
        requestComposerFocus()
    }

    static let otherHeaderReplyRefusal =
        "The message you are writing starts with Toastty's line for another sender, so it cannot be a reply. "
            + "Send or clear it first."

    /// Send answers on the offer cards: the user's choices go to the
    /// coordinator as one message, with Toastty's first line for answers.
    /// It steers or waits as a message from the composer does. The
    /// composer's own text and reply stay as they are. False when nothing
    /// was sent.
    func sendOfferAnswers(_ answers: [CoordinatorOfferAnswer], offeredAt: Date) -> Bool {
        guard answers.isEmpty == false, let controller else { return false }
        let text = CoordinatorMessageHeader.answersMessage(answers, time: Self.timeText(offeredAt))
        defer { publishMetadata() }
        do {
            try controller.sendUserText(text, steering: queueSelected == false)
            didSend()
            return true
        } catch {
            transientNotice = .failure(error.localizedDescription)
            return false
        }
    }

    /// Ask on an offer card: the composer's message answers that offer, as
    /// Reply does for a whole message, and the composer takes the keyboard.
    func ask(about offer: CoordinatorOffer, offeredAt: Date) {
        guard isSendingFiles == false else { return }
        guard CoordinatorMessageHeader.hasOtherHeader(draft) == false else {
            transientNotice = .failure(Self.otherHeaderReplyRefusal)
            return
        }
        replyTarget = CoordinatorReplyTarget(offer: offer, offeredAt: offeredAt)
        requestComposerFocus()
    }

    /// The composer's message answers no message anymore.
    func cancelReply() {
        guard isSendingFiles == false else { return }
        replyTarget = nil
    }

    func stop() {
        do {
            try controller?.stopTurn()
            transientNotice = nil
        } catch {
            transientNotice = .failure(error.localizedDescription)
        }
        publishMetadata()
    }

    /// The user said that the terminal holds none of their text.
    func sendPastTerminalDraft() {
        controller?.releaseUserDraft()
        publishMetadata()
    }

    func dismissNotice() {
        transientNotice = nil
    }

    /// Send Again on the notice of a turn that a quit cut off.
    func sendCutOffMessageAgain() {
        do {
            try controller?.sendCutOffMessageAgain()
            transientNotice = nil
        } catch {
            transientNotice = .failure(error.localizedDescription)
        }
    }

    func perform(_ action: ToasttyQueuedMessageAction) {
        switch action {
        case .edit(let id, _):
            // Back into the composer, in front of what is there. It is the
            // text as it would be typed, so a quick entry message keeps
            // Toastty's first line. Its files come back as attachments and
            // stay in their folder, which the sent message then owns; when
            // one cannot, the text keeps every path instead.
            guard isSendingFiles == false, let controller,
                  let entry = (controller.queuedEntries + controller.pausedEntries).first(where: { $0.id == id }) else { return }
            // A reply comes back as a reply. The composer answers one
            // message at most.
            let reply = CoordinatorMessageHeader.replyParts(of: entry.text)
            let entryTarget = reply.map { CoordinatorReplyTarget(text: $0.quote, time: $0.time) }
            if let entryTarget, let replyTarget, entryTarget != replyTarget {
                transientNotice = .failure(
                    "This message is a reply, and the message you are writing replies to another message. "
                        + "Remove that reply first."
                )
                break
            }
            if replyTarget != nil, CoordinatorMessageHeader.hasOtherHeader(entry.text) {
                transientNotice = .failure(
                    "This message starts with Toastty's line for another sender, and the message you are writing "
                        + "is a reply. Remove the reply first."
                )
                break
            }
            // Its files must fit next to the composer's: a message has at
            // most 10. Otherwise the message keeps waiting as it is. Files
            // that would not come back, such as a list pasted from another
            // message, stay text and need no room.
            let room = TaskRecord.maximumAttachmentCount - attachmentDraft.attachments.count - attachmentDraft.pendingCount
            if let files = Self.editParts(
                of: entry.text, attachments: controller.attachments, owned: entry.attachmentFolders, room: .max
            )?.files, files.count > room {
                let count = files.count
                transientNotice = .failure(
                    "This message has \(count) files, and a message can have at most \(TaskRecord.maximumAttachmentCount). "
                        + "Remove files from the message you are writing first."
                )
                break
            }
            let removed: CoordinatorController.QueuedEntry
            do {
                guard let entry = try controller.removeQueuedEntry(id: id) else { return }
                removed = entry
            } catch {
                transientNotice = .failure(error.localizedDescription)
                break
            }
            let body = CoordinatorMessageHeader.replyParts(of: removed.text)?.body ?? removed.text
            var text = body
            if let parts = Self.editParts(
                of: body, attachments: controller.attachments, owned: removed.attachmentFolders, room: room
            ) {
                text = parts.text
                attachmentDraft.restore(parts.files)
            }
            if let entryTarget {
                replyTarget = entryTarget
            }
            draft = draft.isEmpty ? text : (text.isEmpty ? draft : text + "\n" + draft)
            composerFocusRequest += 1
        case .remove(let id):
            do {
                try controller?.removeQueuedEntry(id: id, discardingAttachments: true)
            } catch {
                transientNotice = .failure(error.localizedDescription)
            }
        case .resume:
            controller?.resumeQueue()
        case .steer(let id, _):
            do {
                try controller?.steerQueuedEntry(id: id)
                transientNotice = nil
                lastJumpRequest &+= 1
                jumpToLiveEdgeRequest = lastJumpRequest
            } catch {
                transientNotice = .failure(error.localizedDescription)
            }
        }
        publishMetadata()
    }

    func requestComposerFocus() {
        composerFocusRequest += 1
    }

    /// Gives the keyboard to the composer of the view at `host`. A view
    /// that is not on screen yet takes it when it shows.
    func requestComposerFocus(host: Host) {
        if viewers[host] != nil {
            focusOnShow = nil
            requestComposerFocus()
        } else {
            focusOnShow = host
        }
    }

    /// Takes files dropped on the chat or on the composer's field of the
    /// view at `host`.
    func attachmentDropTarget(host: Host) -> AttachmentDropTarget {
        switch host {
        case .panel: panelDropTarget
        case .dock: dockDropTarget
        }
    }

    /// Files were dropped on the view at `host`, perhaps from another app:
    /// Toastty becomes the active app, the view's window comes to the
    /// front, and the view's field takes the keyboard, so that the user can
    /// type the message that goes with the files.
    func takeKeyboardAfterDrop(host: Host) {
        if host == .panel {
            // Another panel in the coordinator's workspace, such as
            // policy.md's, can have the focus.
            controller?.focusPanelForDrop()
        }
        composerTextViews[host]?.view?.window?.makeKeyAndOrderFront(nil)
        activateApp()
        requestComposerFocus(host: host)
    }

    /// A waiting message's text without its list of files, and the files,
    /// for Edit. `nil` when the files cannot come back as attachments: a
    /// file that is not a copy in a folder that the message owns (`owned`),
    /// such as a list pasted from another message, or more files than
    /// `room`. The text then keeps its paths.
    static func editParts(
        of text: String,
        attachments: CoordinatorAttachments,
        owned: [String],
        room: Int
    ) -> (text: String, files: [URL])? {
        guard let (rest, paths) = CoordinatorMessageHeader.attachedFiles(in: text), paths.count <= room else {
            return nil
        }
        let files = paths.map { URL(filePath: $0) }
        guard files.allSatisfy({ attachments.folderName(of: $0).map(owned.contains) == true }) else { return nil }
        return (rest, files)
    }

    // MARK: - What the user has read

    /// The user reads the chat while it is on screen and Toastty is the
    /// active app.
    private var isReading: Bool { viewers.isEmpty == false && isAppActive() }

    /// Places the new messages' line after the newest row the user read,
    /// and keeps it in place while the user reads: rows that arrive then
    /// are read at once, and the line moves the next time the user comes
    /// back to the chat.
    private func updateReadPoint() {
        // Only rows that were read to the newest can place the line: not
        // while Toastty replays the transcript after a launch.
        guard loaded != nil, subscription?.isReadingInitialTranscript != true,
              isLoadingOlderForReadPoint == false else { return }
        // The read point is the coordinator's: a read on a paired device
        // moves it too. On screen, the line stays where it was placed.
        let readThrough = controller?.chatReadThrough.point
        if placesNewMessagesLine, let readThrough {
            // After a relaunch the chat reads only the newest page. The
            // line goes where the user stopped, so read back to it.
            isLoadingOlderForReadPoint = true
            for _ in 0 ..< Self.maximumOlderPagesForReadPoint {
                guard hasOlder, CoordinatorChatReadPoint.needsOlderRows(presentation.rows, toReach: readThrough) else {
                    break
                }
                loadOlder()
            }
            isLoadingOlderForReadPoint = false
        }
        let rows = presentation.rows
        if placesNewMessagesLine {
            newMessagesAfter = CoordinatorChatReadPoint.marker(in: rows, after: readThrough) == nil ? nil : readThrough
        }
        let marker = newMessagesAfter.flatMap { CoordinatorChatReadPoint.marker(in: rows, after: $0) }
        if newMessages != marker { newMessages = marker }
        guard isReading else {
            placesNewMessagesLine = true
            return
        }
        placesNewMessagesLine = false
        noteRead(through: rows)
    }

    private func markAllRead() {
        newMessagesAfter = nil
        if newMessages != nil { newMessages = nil }
        noteRead(through: presentation.rows)
    }

    /// The user saw `rows` through the newest. A later read, here or on a
    /// paired device, stays.
    private func noteRead(through rows: [ToasttyTranscriptRow]) {
        guard let readPoint = CoordinatorChatReadPoint.readPoint(through: rows) else { return }
        controller?.chatReadThrough.advance(to: readPoint) { CoordinatorChatReadPoint.index(of: $0, in: rows) }
    }

    /// Toastty became the active app or stopped being it. Leaving it for
    /// another app leaves the chat; coming back places the line again.
    func appActivityChanged() {
        guard isReading else {
            placesNewMessagesLine = true
            return
        }
        // Read what the conversation has now, not only what the last
        // change notice brought: a reply that arrived just before is new.
        if subscription != nil {
            refresh()
        } else {
            updateReadPoint()
        }
    }

    // MARK: - Text size

    static let textScaleDefaultsKey = "toastty.coordinator.chatTextScale"
    static let defaultTextScale: Double = 1
    static let minimumTextScale: Double = 0.8
    static let maximumTextScale: Double = 2
    static let textScaleStep: Double = 0.1

    /// Increases, decreases or resets the chat's text size. The menu items
    /// and Command-plus, Command-minus and Command-zero call it while the
    /// chat covers the coordinator's terminal.
    func changeTextScale(_ change: TextScaleChange) {
        let next = Self.textScale(after: change, from: textScale)
        guard next != textScale else { return }
        textScale = next
        if next == Self.defaultTextScale {
            defaults?.removeObject(forKey: Self.textScaleDefaultsKey)
        } else {
            defaults?.set(next, forKey: Self.textScaleDefaultsKey)
        }
    }

    enum TextScaleChange: Equatable {
        case increase
        case decrease
        case reset
    }

    /// The scale after one change, kept in range and on whole steps.
    static func textScale(after change: TextScaleChange, from scale: Double) -> Double {
        switch change {
        case .reset:
            return defaultTextScale
        case .increase:
            return normalizedTextScale(scale + textScaleStep)
        case .decrease:
            return normalizedTextScale(scale - textScaleStep)
        }
    }

    static func normalizedTextScale(_ scale: Double) -> Double {
        guard scale.isFinite else { return defaultTextScale }
        let stepped = (scale / textScaleStep).rounded() * textScaleStep
        let clamped = min(max(stepped, minimumTextScale), maximumTextScale)
        // One decimal, so that ten steps up and ten down end at 1 exactly.
        return (clamped * 10).rounded() / 10
    }

    // MARK: - The cards that wait

    // The rows above the composer show every card of the conversation that
    // waits for the user, also one in a message that the transcript has not
    // loaded. Toastty keeps those messages apart from the conversation's
    // events (`RemoteConversationProjectionStore.cardMessages`).

    /// Names one list of messages with cards, so that each new event of the
    /// conversation does not parse them again.
    private struct CardMessagesVersion: Equatable {
        var runID: RemoteProjectionRunID?
        var generation: UInt64
        var count: Int
        var lastSequence: UInt64?
    }

    private func updateCardMessages(from subscription: any LocalConversationSubscription) {
        guard let loaded else { return }
        updateCardMessages(
            subscription.cardMessages, runID: loaded.projectionRunID, generation: loaded.projectionGeneration
        )
    }

    /// `events` are the conversation's messages with cards and the user's
    /// replies.
    private func updateCardMessages(_ events: [ConversationEvent], runID: RemoteProjectionRunID?, generation: UInt64) {
        let version = CardMessagesVersion(
            runID: runID, generation: generation, count: events.count, lastSequence: events.last?.sequence
        )
        guard version != cardMessagesVersion else { return }
        cardMessagesVersion = version
        conversationCardMessages = runID.map { runID in
            events.compactMap { ToasttyCardMessage(event: $0, projectionRunID: runID, projectionGeneration: generation) }
        } ?? []
        conversationCardReplies = runID == nil ? ToasttyCardReplies() : ToasttyCardReplies(events: events)
        updateOfferAnswers()
    }

    /// Scrolls the transcript to a card of `message`, and reads the older
    /// pages that it needs. `nil` for a message that the Mac no longer
    /// keeps with its conversation.
    func showInChat(_ message: ToasttyCardMessage, cardID: String) -> (@MainActor () -> Void)? {
        guard canShow(message) else { return nil }
        return { [weak self] in
            guard let self, canShow(message) else { return }
            if let first = events.first, message.rowID.sequence < first.sequence {
                loadOlder(through: message.rowID.sequence)
            }
            cardReveal = ToasttyCardReveal(id: (cardReveal?.id ?? 0) + 1, rowID: message.rowID, cardID: cardID)
        }
    }

    private func canShow(_ message: ToasttyCardMessage) -> Bool {
        guard let loaded else { return false }
        return message.rowID.projectionRunID == loaded.projectionRunID.rawValue
            && message.rowID.projectionGeneration == loaded.projectionGeneration
            && message.rowID.sequence >= loaded.firstAvailableSequence
    }

    static func waitingCardsHeightDefaultsKey(_ host: Host) -> String {
        switch host {
        case .panel: "toastty.coordinator.waitingCardsHeight.fullView"
        case .dock: "toastty.coordinator.waitingCardsHeight.dock"
        }
    }

    private static func savedWaitingCardsHeights(in defaults: UserDefaults?) -> [Host: Double] {
        var heights: [Host: Double] = [:]
        for host in [Host.panel, .dock] {
            guard let height = defaults?.object(forKey: waitingCardsHeightDefaultsKey(host)) as? Double,
                  height.isFinite, height > 0 else { continue }
            heights[host] = height
        }
        return heights
    }

    /// The user dragged the rows' divider, or chose the automatic height
    /// with a double-click (`nil`).
    func setWaitingCardsHeight(_ height: Double?, host: Host) {
        guard waitingCardsHeights[host] != height else { return }
        waitingCardsHeights[host] = height
        if let height {
            defaults?.set(height, forKey: Self.waitingCardsHeightDefaultsKey(host))
        } else {
            defaults?.removeObject(forKey: Self.waitingCardsHeightDefaultsKey(host))
        }
    }

    // MARK: - The keyboard

    /// Gives the composer the keyboard, in place of the terminal under the
    /// chat. Returns whether the chat has the keyboard now. A reader who
    /// selects text in the transcript keeps the keyboard there, so that
    /// Copy still copies the selection.
    @discardableResult
    func focusComposer() -> Bool {
        guard let composerTextView, let window = composerTextView.window else { return false }
        if window.firstResponder === composerTextView || window.firstResponder is ToasttyTranscriptTextView {
            return true
        }
        return window.makeFirstResponder(composerTextView)
    }

    // MARK: - The answer as the agent writes it

    // A direct session reports the text of the coordinator's answer while
    // its agent writes it. The text is no part of the conversation: the chat
    // draws it after the last row, as it will draw the answer's row, until
    // that row is in the transcript. `ToasttyLiveMessagePresenter` holds
    // the rules, which the iPhone's chat shares: the pace of the draws,
    // and the switch to the row in one pass with no text compared.

    /// Takes the text that the direct session in `panelID` writes now, or
    /// `nil` when it has none. Called for each piece of the text.
    func noteDirectSessionPartialText(_ partial: DirectSessionPartialText?, panelID: UUID) {
        if let partial {
            livePartial = (panelID, partial)
        } else if let live = livePartial, live.panelID == panelID {
            // A text that the session gave to the conversation waits for
            // its row, also when the session ends right after: the row is
            // on its way to this chat.
            guard live.text.isInTranscript == false else { return }
            livePartial = nil
        } else {
            return
        }
        updateLiveMessage()
    }

    /// Shows, changes or hides the live text; see
    /// `ToasttyLiveMessagePresenter.update`.
    private func updateLiveMessage() {
        livePresenter.text = livePartial.map { live in
            ToasttyLiveMessagePresenter.Text(
                id: .init(session: live.text.id.session, serial: live.text.id.serial),
                text: live.text.text,
                rowEventIDs: live.text.rowEventIDs
            )
        }
        livePresenter.update()
    }

    // MARK: - What the transcript needs about the session

    var sessionStatus: ToasttyTranscriptSessionStatus? {
        guard let summary else { return nil }
        switch summary.state {
        case .working: return .working
        case .ready: return .ready
        default: return ToasttyTranscriptSessionStatus(activity: .other, epoch: summary.state.rawValue)
        }
    }

    var workingIndicator: ToasttyTranscriptWorkingIndicator? {
        guard let summary, summary.state == .working else { return nil }
        return ToasttyTranscriptWorkingIndicator(turnElapsed: summary.turnStartedAt.map { startedAt in
            ToasttyTranscriptWorkingIndicator.TurnElapsed(
                secondsAtReceipt: Int(max(0, now().timeIntervalSince(startedAt))),
                receivedAtMonotonicTime: ProcessInfo.processInfo.systemUptime
            )
        })
    }
}

/// A text view held weakly, so a view that goes away takes its composer
/// with it.
private struct WeakTextView {
    weak var view: NSTextView?
}

private extension CoordinatorChatModel.LoadedPage {
    init(_ page: ConversationEventPage) {
        self.init(
            conversationID: page.conversationID,
            projectionRunID: page.projectionRunID,
            projectionGeneration: page.projectionGeneration,
            firstAvailableSequence: page.firstAvailableSequence ?? 1
        )
    }
}
