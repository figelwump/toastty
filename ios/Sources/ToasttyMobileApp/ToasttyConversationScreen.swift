import ConversationUI
import RemoteProtocol
import SwiftUI
import ToasttyMobileDomain
import UIKit

/// Each selectable text view reads openURL. Keep that action stable across
/// replies and forward taps to the current task chips and file preview.
private struct ConversationLinks: ViewModifier {
    @MainActor
    private final class Router {
        var handle: ((URL) -> OpenURLAction.Result)?
        lazy var action = OpenURLAction { [weak self] url in self?.handle?(url) ?? .discarded }
    }

    let handle: (URL) -> OpenURLAction.Result
    @State private var router = Router()

    func body(content: Content) -> some View {
        router.handle = handle
        return content.environment(\.openURL, router.action)
    }
}

struct ToasttyConversationScreen: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.toasttyPreviewService) private var previewService
    @State private var selectedPreview: ToasttyPreviewSelection?
    /// The attached image that the full-screen view shows.
    @State private var openedImage: ToasttyAttachedImage?
    @State private var isComposerFocused = false
    @State private var composerFocusLifecycle = ToasttyComposerFocusLifecyclePolicy()
    @State private var jumpToLiveEdgeRequest: UInt64 = 0
    @State private var isShowingDetails = false
    @State private var isShowingTaskAction = false
    @State private var isConfirmingLocalDraftRelease = false
    /// The task detail that a task chip, the critical bar or the task's
    /// details opened, for a task with no task space to open.
    @State private var taskDetail: ToasttyTaskDetailSelection?
    /// The task's details, which the title opens in a task space's session.
    @State private var isShowingTaskDetails = false
    /// The task a tap in the task's details picked, as the sheet showed it,
    /// opened once the sheet has closed: its detail is a sheet too.
    @State private var detailsTaskToOpen: RemoteTaskSummary?
    /// The coordinator chat's list of tasks to mention. Only the list and
    /// the message field read it, so a key that changes the search does not
    /// update this screen.
    @State private var mentionPicker = ToasttyMentionPicker()

    let conversationID: UUID
    let controller: HomeScreenController
    let presentation: ToasttyConversationPresentationState?
    let composer: ToasttyComposerPresentation?
    /// The drafts. This view reads only whether a send is under way; the
    /// composer reads the rest, so typing does not update this view.
    let drafts: ToasttyComposerDraftStore
    let draftDidChange: (String, UInt64) -> Void
    let draftReplacementCompleted: (ToasttyComposerReplacementResult) -> Void
    let supportsAttachments: Bool
    let addAttachments: ([RemoteMessageAttachment]) -> String?
    let removeAttachment: (UUID) -> Void
    let loadOlder: () -> Void
    /// The mode matters only while the agent works; nil at an open prompt.
    let submitDraft: (RemoteMessageDeliveryMode?) -> Bool
    let interrupt: () -> Void
    let releaseLocalDraft: (RemoteInputEpoch) -> Void
    let dismissSendReceipt: (String) -> Void
    let queuedMessageAction: (ToasttyQueuedMessageAction) -> Void
    let sendFeedback: ToasttyOutcomeFeedback?
    let interactionAnswerStates: [RemotePendingInteraction.ID: ToasttyInteractionAnswerState]
    let editInteractionAnswer: (RemotePendingInteraction.ID, ToasttyInteractionAnswerEdit) -> Void
    let submitInteractionAnswer: (RemotePendingInteraction.ID) -> Void
    let canAcknowledgeRead: Bool
    let onVisibleLiveEdge: (MobileSessionStatus) -> Void
    /// Leaves this conversation for a task space.
    let openTaskSpace: (UUID) -> Void
    /// The coordinator's chat as the Coordinator tab's own screen: its
    /// title shows Toasty, and the tab bar stays, because Back has nowhere
    /// to go. Its messages have Copy, and the coordinator's have Reply, as
    /// in the Mac's coordinator chat.
    let isCoordinatorRoot: Bool
    /// The turn of the coordinator's chat that a quit cut off, while the
    /// Mac says so, and its two actions.
    let coordinatorCutOff: ToasttyCoordinatorCutOffNotice?
    let coordinatorCutOffAction: (ToasttyCoordinatorCutOffAction) -> Void
    /// Reply on a coordinator's message. False when the draft cannot
    /// become a reply; `replyNotice` then says why.
    let replyToMessage: (CoordinatorReplyTarget) -> Bool
    let cancelReply: () -> Void
    /// The user's answers to the coordinator's offers, for the offer cards
    /// of the coordinator's chat.
    let offerAnswers: ToasttyOfferAnswers
    /// The user's replies to the coordinator's messages, for the rows of
    /// cards that wait: a card that got one waits no more.
    let cardReplies: ToasttyCardReplies
    /// Send answers on the offer cards: the answers go to the coordinator
    /// as one message, apart from the draft. False when nothing was sent.
    let sendOfferAnswers: ([CoordinatorOfferAnswer], _ offeredAt: Date) -> Bool
    /// The coordinator chat's New line, from the read point the Mac shares.
    let newMessages: ToasttyNewMessagesMarker?
    /// Retry on the notice that shows while the chat is offline.
    let retryConnection: () async -> Void
    /// The coordinator's answer while its agent writes it, or `nil` when
    /// the chat shows none. The transcript's last row observes its text.
    let liveMessage: ToasttyLiveMessage?
    /// A card that the coordinator's chat scrolls to.
    let cardReveal: ToasttyCardReveal?
    /// Show in chat on a card that its row opened, or `nil` for a message
    /// that the chat cannot show.
    let showInChat: @MainActor (_ message: ToasttyCardMessage, _ cardID: String) -> (@MainActor () -> Void)?
    let transcriptHandoff: ToasttyTranscriptHandoff?
    let returnViewport: ToasttyTranscriptViewport?
    let onTranscriptViewportChange: ((ToasttyTranscriptViewport) -> Void)?
    let isScreenConversation: Bool
    let transcriptResnapshotCount: UInt64

    private struct TranscriptIdentity: Hashable {
        let hasPresentation: Bool
        let isOnScreen: Bool
        let resnapshotCount: UInt64
    }
    let onCoordinatorOverlayChanged: (Bool) -> Void

    init(
        conversationID: UUID,
        controller: HomeScreenController,
        presentation: ToasttyConversationPresentationState? = nil,
        composer: ToasttyComposerPresentation? = nil,
        drafts: ToasttyComposerDraftStore,
        draftDidChange: @escaping (String, UInt64) -> Void = { _, _ in },
        draftReplacementCompleted: @escaping (ToasttyComposerReplacementResult) -> Void = { _ in },
        supportsAttachments: Bool = false,
        addAttachments: @escaping ([RemoteMessageAttachment]) -> String? = { _ in nil },
        removeAttachment: @escaping (UUID) -> Void = { _ in },
        loadOlder: @escaping () -> Void = {},
        submitDraft: @escaping (RemoteMessageDeliveryMode?) -> Bool = { _ in false },
        interrupt: @escaping () -> Void = {},
        releaseLocalDraft: @escaping (RemoteInputEpoch) -> Void = { _ in },
        dismissSendReceipt: @escaping (String) -> Void = { _ in },
        queuedMessageAction: @escaping (ToasttyQueuedMessageAction) -> Void = { _ in },
        sendFeedback: ToasttyOutcomeFeedback? = nil,
        interactionAnswerStates: [RemotePendingInteraction.ID: ToasttyInteractionAnswerState] = [:],
        editInteractionAnswer: @escaping (
            RemotePendingInteraction.ID,
            ToasttyInteractionAnswerEdit
        ) -> Void = { _, _ in },
        submitInteractionAnswer: @escaping (RemotePendingInteraction.ID) -> Void = { _ in },
        canAcknowledgeRead: Bool,
        onVisibleLiveEdge: @escaping (MobileSessionStatus) -> Void = { _ in },
        openTaskSpace: @escaping (UUID) -> Void = { _ in },
        isCoordinatorRoot: Bool = false,
        coordinatorCutOff: ToasttyCoordinatorCutOffNotice? = nil,
        coordinatorCutOffAction: @escaping (ToasttyCoordinatorCutOffAction) -> Void = { _ in },
        replyToMessage: @escaping (CoordinatorReplyTarget) -> Bool = { _ in false },
        cancelReply: @escaping () -> Void = {},
        offerAnswers: ToasttyOfferAnswers = ToasttyOfferAnswers(),
        cardReplies: ToasttyCardReplies = ToasttyCardReplies(),
        sendOfferAnswers: @escaping ([CoordinatorOfferAnswer], _ offeredAt: Date) -> Bool = { _, _ in false },
        newMessages: ToasttyNewMessagesMarker? = nil,
        retryConnection: @escaping () async -> Void = {},
        liveMessage: ToasttyLiveMessage? = nil,
        cardReveal: ToasttyCardReveal? = nil,
        showInChat: @escaping @MainActor (ToasttyCardMessage, String) -> (@MainActor () -> Void)? = { _, _ in nil },
        transcriptHandoff: ToasttyTranscriptHandoff? = nil,
        returnViewport: ToasttyTranscriptViewport? = nil,
        onTranscriptViewportChange: ((ToasttyTranscriptViewport) -> Void)? = nil,
        isScreenConversation: Bool = true,
        transcriptResnapshotCount: UInt64 = 0,
        onCoordinatorOverlayChanged: @escaping (Bool) -> Void = { _ in }
    ) {
        self.conversationID = conversationID
        self.controller = controller
        self.presentation = presentation
        self.composer = composer
        self.drafts = drafts
        self.draftDidChange = draftDidChange
        self.draftReplacementCompleted = draftReplacementCompleted
        self.supportsAttachments = supportsAttachments
        self.addAttachments = addAttachments
        self.removeAttachment = removeAttachment
        self.loadOlder = loadOlder
        self.submitDraft = submitDraft
        self.interrupt = interrupt
        self.releaseLocalDraft = releaseLocalDraft
        self.dismissSendReceipt = dismissSendReceipt
        self.queuedMessageAction = queuedMessageAction
        self.sendFeedback = sendFeedback
        self.interactionAnswerStates = interactionAnswerStates
        self.editInteractionAnswer = editInteractionAnswer
        self.submitInteractionAnswer = submitInteractionAnswer
        self.canAcknowledgeRead = canAcknowledgeRead
        self.onVisibleLiveEdge = onVisibleLiveEdge
        self.openTaskSpace = openTaskSpace
        self.isCoordinatorRoot = isCoordinatorRoot
        self.coordinatorCutOff = coordinatorCutOff
        self.coordinatorCutOffAction = coordinatorCutOffAction
        self.replyToMessage = replyToMessage
        self.cancelReply = cancelReply
        self.offerAnswers = offerAnswers
        self.cardReplies = cardReplies
        self.sendOfferAnswers = sendOfferAnswers
        self.newMessages = newMessages
        self.retryConnection = retryConnection
        self.liveMessage = liveMessage
        self.cardReveal = cardReveal
        self.showInChat = showInChat
        self.transcriptHandoff = transcriptHandoff
        self.returnViewport = returnViewport
        self.onTranscriptViewportChange = onTranscriptViewportChange
        self.isScreenConversation = isScreenConversation
        self.transcriptResnapshotCount = transcriptResnapshotCount
        self.onCoordinatorOverlayChanged = onCoordinatorOverlayChanged
    }

    /// The coordinator's offers as cards, as in the Mac's coordinator chat.
    /// Send answers sends them apart from the draft, which stays with its
    /// reply, and shows the chat's end, where the message waits. Ask makes
    /// the draft a reply to the offer, as Reply does for a message.
    private var offerCards: ToasttyOfferCards {
        ToasttyOfferCards(answers: offerAnswers, actions: ToasttyOfferActions(
            send: { answers, offeredAt in
                guard sendOfferAnswers(answers, offeredAt) else { return false }
                jumpToLiveEdgeRequest &+= 1
                return true
            },
            ask: { offer, offeredAt in
#if DEBUG
                ToasttyPerformanceTrace.active?.record(.replyRequested)
#endif
                if replyToMessage(CoordinatorReplyTarget(offer: offer, offeredAt: offeredAt)) { isComposerFocused = true }
            }
        ))
    }

    /// Reply on a message or a card. The field takes the keyboard, as on the
    /// Mac.
    private func reply(_ request: ToasttyMessageReplyRequest) {
#if DEBUG
        ToasttyPerformanceTrace.active?.record(.replyRequested)
#endif
        if replyToMessage(CoordinatorReplyTarget(request)) { isComposerFocused = true }
    }

    /// The coordinator's chat has Copy under each message, always shown on
    /// a phone, as the Mac's coordinator chat has it under the pointer. As
    /// on the Mac, a turn's work stays folded under one line while it runs.
    static let coordinatorTranscriptOptions = ToasttyTranscriptOptions(
        showsMessageCopyButton: true,
        foldsRunningWork: true,
        showsConnectionStatus: false,
        showsHistoryNoticeAtOldestActivity: true
    )
    /// The header shows the connection; see `ToasttyChatConnection`.
    static let sessionTranscriptOptions = ToasttyTranscriptOptions(showsConnectionStatus: false)

    /// A chat can stay mounted under another session or in an inactive tab.
    /// While another chat is open, draw from the same snapshot as the covered
    /// lists so unrelated session changes don't rebuild this transcript.
    /// Actions and sheets still look up the live conversation.
    private var displayedConversation: MobileConversation? {
        if controller.selectedConversationID == conversationID {
            return controller.selectedConversation
        }
        return controller.listConversation(id: conversationID)
    }

    var body: some View {
#if DEBUG
        let _ = ToasttyPerformanceTrace.active?.record(.chatBody)
#endif
        let taskChips = ToasttyTaskLinkChips(board: controller.taskBoard, finished: controller.finishedTasks)
        // The coordinator's chat mentions tasks, as the Mac's does. A task's
        // session keeps its plain field.
        let mentionCandidates = isCoordinatorRoot
            ? CoordinatorMentionCandidate.candidates(
                from: controller.taskBoard, finished: controller.finishedTasks
            ) : []
        Group {
            if let conversation = displayedConversation {
                let composer = composer ?? Self.lockedComposerFallback(conversation)
                ToasttyTranscriptView(
                    state: resolvedPresentation,
                    isSubmitting: drafts.isSubmitting(conversationID),
                    loadOlder: loadOlder,
                    dismissSendReceipt: dismissSendReceipt,
                    queuedMessageAction: { action in
                        // Edit returns the text for more typing; the send that
                        // queued it had dismissed the keyboard.
                        if case .edit = action { isComposerFocused = true }
                        queuedMessageAction(action)
                    },
                    interactionAnswerStates: interactionAnswerStates,
                    editInteractionAnswer: editInteractionAnswer,
                    submitInteractionAnswer: submitInteractionAnswer,
                    interactionAnswerFeedback: ToasttyHapticFeedback.interactionAnswer,
                    readAcknowledgementEpoch: ToasttyTranscriptSessionStatus(conversation.state),
                    workingIndicator: transcriptWorkingIndicator(conversation, gate: composer.gate),
                    jumpToLiveEdgeRequest: $jumpToLiveEdgeRequest,
                    canAcknowledgeRead: canAcknowledgeRead,
                    onVisibleLiveEdge: {
                        onVisibleLiveEdge(conversation.state)
                    },
                    options: isCoordinatorRoot ? Self.coordinatorTranscriptOptions : Self.sessionTranscriptOptions,
                    replyToMessage: isCoordinatorRoot ? reply : nil,
                    offers: isCoordinatorRoot ? offerCards : nil,
                    newMessages: newMessages,
                    liveMessage: isCoordinatorRoot ? liveMessage : nil,
                    cardReveal: isCoordinatorRoot ? cardReveal : nil,
                    transcriptHandoff: isCoordinatorRoot ? transcriptHandoff : nil,
                    returnViewport: returnViewport,
                    onViewportChange: onTranscriptViewportChange
                )
#if DEBUG
                .modifier(ToasttyPerformanceTraceScroll())
#endif
                // Reset the view for a new visit or a rebuilt journal. A
                // warm visit starts from the saved viewport and keeps this
                // identity when the live runtime takes over.
                .id(TranscriptIdentity(
                    hasPresentation: presentation != nil,
                    isOnScreen: isScreenConversation,
                    resnapshotCount: transcriptResnapshotCount
                ))
                // The coordinator's cards that wait, as rows between the chat
                // and the composer. The cards draw from the tasks' records, in
                // the scope of the task action presenter, which asks before a
                // merge. They keep their state over the reset above.
                .modifier(ToasttyOptionalCoordinatorCards(
                    controller: isCoordinatorRoot ? controller : nil,
                    openScratchpad: openTaskScratchpad,
                    waitingCards: ToasttyCoordinatorWaitingCards(
                        controller: controller,
                        conversationID: conversationID,
                        loadedMessages: isCoordinatorRoot ? resolvedPresentation.preparedTranscript.cardMessages : [],
                        cardReplies: cardReplies,
                        reply: reply,
                        showInChat: showInChat,
                        dismissKeyboard: dismissKeyboard
                    )
                ))
                // The tasks to mention, above the composer and over the
                // chat. In the chat's safe area, so the list ends at the
                // composer and does not move the chat.
                .overlay(alignment: .bottom) {
                    if isCoordinatorRoot {
                        ToasttyMentionListOverlay(picker: mentionPicker)
                    }
                }
                // Notices float over the chat so they never resize its
                // viewport or move the field in the bottom inset.
                .overlay(alignment: .top) {
                    VStack(spacing: 8) {
                        if controller.chatConnection == .offline {
                            ToasttyChatOfflineNotice(retry: retryConnection)
                                .transition(.opacity)
                        }
                        if isCoordinatorRoot {
                            ToasttyComposerStatus(
                                presentation: composer,
                                floatsOverChat: true,
                                releaseLocalDraft: releaseLocalDraft,
                                onConfirmationChange: { isConfirmingLocalDraftRelease = $0 }
                            )
                            if let coordinatorCutOff {
                                ToasttyCoordinatorCutOffNoticeView(
                                    notice: coordinatorCutOff, perform: coordinatorCutOffAction
                                )
                                .modifier(ToasttyFloatingNoticeBackground(enabled: true))
                                .transition(.opacity)
                            }
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.top, 10)
                }
                .animation(.easeOut(duration: 0.2), value: controller.chatConnection == .offline)
                .animation(.easeOut(duration: 0.2), value: coordinatorCutOff?.id)
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    ToasttyConversationComposerBar(
                        conversation: conversation,
                        composer: composer,
                        isLastReported: controller.chatConnection == .offline,
                        drafts: drafts,
                        draftDidChange: draftDidChange,
                        draftReplacementCompleted: draftReplacementCompleted,
                        supportsAttachments: supportsAttachments,
                        addAttachments: addAttachments,
                        removeAttachment: removeAttachment,
                        submitDraft: submitDraft,
                        interrupt: interrupt,
                        releaseLocalDraft: releaseLocalDraft,
                        isCoordinatorRoot: isCoordinatorRoot,
                        cancelReply: cancelReply,
                        isComposerFocused: $isComposerFocused,
                        jumpToLiveEdgeRequest: $jumpToLiveEdgeRequest,
                        mentionPicker: isCoordinatorRoot ? mentionPicker : nil,
                        mentionCandidates: mentionCandidates
                    )
                }
                // The task bar, like the Mac's top bar, for a session in a
                // task space. The coordinator's chat opens on its critical
                // tasks instead, as on the Mac, while any task is critical.
                .safeAreaInset(edge: .top, spacing: 0) {
                    if isCoordinatorRoot, let criticalTasks = controller.taskBoard?.criticalTasks,
                       criticalTasks.isEmpty == false {
                        CoordinatorCriticalBar(tasks: criticalTasks, open: { showTask($0) })
                    } else if let task = task(for: conversation) {
                        VStack(spacing: 0) {
                            ToasttyTaskBar(task: task, controller: controller)
                            // The last reported state: the chat keeps its
                            // layout while offline.
                            if conversation.agent == .codex, conversation.state.bucket == .needsApproval {
                                Label("Open this task’s terminal on your Mac to answer.", systemImage: "macwindow")
                                    .font(.footnote)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 8)
                                    .background(.bar)
                            }
                        }
                    }
                }
            } else {
                ContentUnavailableView(
                    "Conversation no longer available",
                    systemImage: "bubble.left.and.exclamationmark.bubble.right",
                    description: Text("It was removed from Toastty on your Mac.")
                )
                .foregroundStyle(ToasttyDesignTokens.secondaryText)
            }
        }
        .environment(\.conversationLinkPresenter, taskChips.presenter)
        .modifier(ConversationLinks { url in
            if CoordinatorTaskLink.isToasttyURL(url) {
                // The text is an agent's: only a task chip opens anything.
                guard let taskID = taskChips.taskID(for: url) else { return .discarded }
                showTask(taskID)
                return .handled
            }
            guard let reference = ToasttyPreviewURLPolicy.localFileReference(url) else { return .systemAction }
            selectedPreview = ToasttyPreviewSelection(
                target: .conversationFile(conversationID: RemoteConversationID(rawValue: conversationID), fileReference: reference),
                title: (reference as NSString).lastPathComponent)
            return .handled
        })
        .sheet(item: $selectedPreview) { selection in
            ToasttyPreviewSheet(selection: selection, detents: previewDetents(for: selection))
        }
        // The images attached to the coordinator chat's messages come from
        // the Mac. Other chats show the files by name.
        .environment(\.toasttyAttachmentImageSource, attachmentImageSource)
        .environment(\.toasttyOpenAttachedImage, { openedImage = $0 })
        .fullScreenCover(item: $openedImage) { image in
            ToasttyAttachmentImageViewer(image: image, source: attachmentImageSource)
        }
        .background(ToasttyDesignTokens.elevatedSurface)
        .sensoryFeedback(trigger: sendFeedback) { _, new in new?.sensoryFeedback }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        // A session takes the whole screen, as a chat does. The tab bar
        // comes back on the list that Back returns to. The coordinator's
        // chat is its tab's own screen, so it keeps the bar. It leaves the
        // bar to the default rather than `.visible`, which would also show
        // the bar over a session pushed onto the chat.
        .toolbar(isCoordinatorRoot ? .automatic : .hidden, for: .tabBar)
        .toolbarBackground(ToasttyDesignTokens.elevatedSurface, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .principal) {
                if let conversation = displayedConversation {
                    navigationBarHeader(conversation)
                }
            }
            // Next sits rightmost, with Panels just inside it. Each shows
            // only when it has somewhere to go. The coordinator's tab has a
            // … menu in Panels' place, which also lists the panels.
            ToolbarItemGroup(placement: .topBarTrailing) {
                NavigationActions(screen: self)
            }
        }
        .sheet(item: $taskDetail) { selection in
            // The task as the Mac lists it now: on the board, or among its
            // finished tasks; else as it was when the sheet opened.
            if let task = controller.taskBoard?.task(id: selection.id)
                ?? controller.finishedTasks.summary(id: selection.id) ?? selection.fallback {
                ToasttyTaskDetailSheet(
                    task: task,
                    canOpenTaskSpace: false,
                    openTaskSpace: { _ in },
                    controller: controller
                )
            }
        }
        .sheet(isPresented: $isShowingTaskDetails, onDismiss: {
            guard let task = detailsTaskToOpen else { return }
            detailsTaskToOpen = nil
            // The task as the sheet showed it, for when the Mac stopped
            // listing it while the sheet closed.
            showTask(task.id, fallback: task)
        }) {
            let conversation = controller.conversation(id: conversationID)
            ToasttyTaskTitleSheet(
                task: conversation.flatMap(task(for:)),
                path: conversation?.cwd,
                controller: controller,
                open: { detailsTaskToOpen = $0 }
            )
        }
        .toasttyTaskActionPresenter(controller, onPresentationChange: isCoordinatorRoot ? {
            isShowingTaskAction = $0
        } : nil)
#if DEBUG
        .onAppear {
            ToasttyPerformanceTrace.active?.record(isCoordinatorRoot ? .coordinatorOpened : .sessionOpened)
        }
#endif
        .onChange(of: scenePhase) { _, newPhase in
            handleScenePhaseChange(newPhase)
        }
        .onChange(of: coordinatorOverlayIsPresented, initial: true) { _, isPresented in
            if isCoordinatorRoot { onCoordinatorOverlayChanged(isPresented) }
        }
    }

    /// Panels and Next follow the whole session list. Keep their updates
    /// inside the toolbar so they do not recreate the transcript.
    private struct NavigationActions: View {
        let screen: ToasttyConversationScreen

        var body: some View {
            if screen.isCoordinatorRoot {
                screen.coordinatorMenuButton
            } else {
                screen.panelsButton
            }
            screen.nextSessionButton
        }
    }

    private var coordinatorOverlayIsPresented: Bool {
        selectedPreview != nil || openedImage != nil || isShowingDetails || isShowingTaskDetails || taskDetail != nil
            || isShowingTaskAction || isConfirmingLocalDraftRelease
    }

    /// Asks the Mac for an attached image by its message and its place in
    /// the message's list of files.
    private var attachmentImageSource: ToasttyAttachmentImageSource {
        let service = previewService
        return .remote { image, size in
            guard let conversationID = image.conversationID, let eventID = image.eventID else { return nil }
            return try? await service.attachmentImage(RemoteCoordinatorAttachmentImageRequest(
                conversationID: RemoteConversationID(rawValue: conversationID),
                eventID: eventID,
                attachmentIndex: image.index,
                size: size == .full ? .full : .thumbnail
            ))
        }
    }

    /// Opens a task from a chip, the critical bar or the task's details: its
    /// space, as its row does (its one session, or its screen), or the
    /// task's detail when the phone has no task space to open, as for a Done
    /// or archived task.
    private func showTask(_ taskID: UUID, fallback: RemoteTaskSummary? = nil) {
        let task = controller.taskBoard?.task(id: taskID)
        if let task, let taskSpaceID = controller.snapshot.openableTaskSpaceID(of: task) {
            openTaskSpace(taskSpaceID)
        } else {
            taskDetail = ToasttyTaskDetailSelection(
                id: taskID, fallback: task ?? controller.finishedTasks.summary(id: taskID) ?? fallback
            )
        }
    }

    /// The task whose task space holds this session.
    private func task(for conversation: MobileConversation) -> RemoteTaskSummary? {
        controller.taskBoard?.task(taskSpaceID: conversation.workspaceID)
    }

    private var resolvedPresentation: ToasttyConversationPresentationState {
        if let presentation { return presentation }
        return .loading
    }

    /// Lists the workspace's panels as its workspace page does, plus any
    /// Scratchpad of this session that lives in another workspace. A lone
    /// panel opens on tap.
    @ViewBuilder
    private var panelsButton: some View {
        let sections = ToasttyConversationPanels.sections(in: controller.snapshot, for: conversationID)
        let panels = sections.flatMap(\.panels)
        if panels.count == 1, let panel = panels.first {
            Button { openPanel(panel) } label: {
                Label("Panels", systemImage: "square.on.square")
            }
            .accessibilityHint("Opens \(panel.panel.title)")
            .accessibilityIdentifier("toastty-conversation-panels")
        } else if panels.count > 1 {
            Menu {
                panelMenuSections(sections) { section in
                    // Only a menu that spans workspaces names them.
                    sections.count > 1 ? section.workspaceTitle : nil
                }
            } label: {
                Label("Panels", systemImage: "square.on.square")
            }
            .accessibilityIdentifier("toastty-conversation-panels")
        }
    }

    @ViewBuilder
    private func panelMenuSections(
        _ sections: [ToasttyConversationPanelSection],
        header: @escaping (ToasttyConversationPanelSection) -> String?
    ) -> some View {
        ForEach(sections) { section in
            Section {
                ForEach(section.panels) { panel in
                    Button { openPanel(panel) } label: {
                        Label(panel.panel.title,
                              systemImage: ToasttyWorkspacePanels.symbol(for: panel.panel.kind))
                        if let folderHint = panel.folderHint {
                            Text(folderHint)
                        }
                    }
                }
            } header: {
                if let title = header(section) { Text(title) }
            }
        }
    }

    /// The coordinator tab's … menu: the coordinator's policy, ledger and
    /// friction notes, read-only, then the panels the Panels button would
    /// list. A panel that already shows one of the three files is left out
    /// while the menu lists the file. The Mac finds the files in the
    /// session's working folder, so without that folder, or without the
    /// Mac's file previews, the menu lists only the panels.
    @ViewBuilder
    private var coordinatorMenuButton: some View {
        let conversation = controller.conversation(id: conversationID)
        let folder = controller.hostSupportsLocalFilePreview ? conversation?.cwd : nil
        let showsFiles = folder != nil
        let all = ToasttyConversationPanels.sections(in: controller.snapshot, for: conversationID)
        let sections = folder.map { ToasttyConversationPanels.withoutCoordinatorFiles(all, folder: $0) } ?? all
        if showsFiles || !sections.isEmpty {
            Menu {
                if showsFiles {
                    Section {
                        ForEach(ToasttyCoordinatorFile.allCases) { file in
                            Button { openCoordinatorFile(file) } label: {
                                Label(file.title, systemImage: file.symbol)
                                Text(file.subtitle)
                            }
                        }
                    }
                }
                panelMenuSections(sections) { section in
                    section.workspaceID == conversation?.workspaceID ? "Panels" : section.workspaceTitle
                }
            } label: {
                Label("More", systemImage: "ellipsis.circle")
            }
            .accessibilityIdentifier("toastty-coordinator-menu")
        }
    }

    /// Tap opens the most urgent other session; touch and hold lists them
    /// all. Opening one replaces this conversation, so Back still returns to
    /// the list it came from.
    @ViewBuilder
    private var nextSessionButton: some View {
        let queue = controller.sessionsNeedingAttention(excluding: conversationID)
        if let first = queue.first {
            Menu {
                Section("Need you") {
                    ForEach(queue) { conversation in
                        Button {
                            openNextSession(conversation)
                        } label: {
                            Text(ToasttySessionRowPresentation.title(for: conversation))
                            Text(nextSessionSubtitle(conversation))
                        }
                        .accessibilityIdentifier("toastty-conversation-next-\(conversation.id.uuidString)")
                    }
                }
            } label: {
                HStack(spacing: 2) {
                    Text("\(queue.count)")
                        .monospacedDigit()
                    Image(systemName: "chevron.forward")
                        .imageScale(.small)
                }
                .font(.subheadline.weight(.bold))
                // Last-known status while disconnected reads muted, like the
                // rows it came from.
                .foregroundStyle(controller.chatConnection != .offline
                    ? ToasttyDesignTokens.color(for: first.state.bucket)
                    : ToasttyDesignTokens.mutedText)
            } primaryAction: {
                openNextSession(first)
            }
            .accessibilityLabel("Next session")
            .accessibilityValue("\(queue.count) \(queue.count == 1 ? "needs" : "need") you")
            .accessibilityHint(
                "Opens \(ToasttySessionRowPresentation.title(for: first)). Touch and hold to choose another."
            )
            .accessibilityIdentifier("toastty-conversation-next")
        }
    }

    private func nextSessionSubtitle(_ conversation: MobileConversation) -> String {
        let parent = controller.snapshot.parent(of: conversation.workspaceID)
        let workspace = parent.map { "\($0.title) › \(conversation.workspaceTitle)" }
            ?? conversation.workspaceTitle
        return [workspace, conversation.state.bucket.rawValue]
            .filter { $0.isEmpty == false }
            .joined(separator: " · ")
    }

    private func openNextSession(_ conversation: MobileConversation) {
        isComposerFocused = false
        controller.open(conversation)
    }

    private func openPanel(_ panel: ToasttyConversationPanel) {
        // Resolve again at tap time so a panel that closed or moved since the
        // menu rendered does not open.
        guard selectedPreview == nil,
              let current = ToasttyConversationPanels.sections(in: controller.snapshot, for: conversationID)
                .lazy.flatMap(\.panels)
                .first(where: { $0.workspaceID == panel.workspaceID && $0.id == panel.id }) else { return }
        presentPreview(current.selection)
    }

    private func openCoordinatorFile(_ file: ToasttyCoordinatorFile) {
        guard selectedPreview == nil else { return }
        presentPreview(file.selection(conversationID: conversationID))
    }

    /// A card's shortcut to one of its task's Scratchpads.
    private func openTaskScratchpad(_ scratchpad: RemoteTaskScratchpad, of task: RemoteTaskSummary) {
        guard selectedPreview == nil else { return }
        presentPreview(ToasttyPreviewSelection(
            target: .taskScratchpad(taskID: task.id, documentID: scratchpad.documentID), title: scratchpad.title
        ))
    }

    private func dismissKeyboard() {
#if DEBUG
        ToasttyPerformanceTrace.active?.record(.dismissKeyboard, stack: true)
#endif
        isComposerFocused = false
        // Also another field's keyboard, such as a question's own words.
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    private func presentPreview(_ selection: ToasttyPreviewSelection) {
        // The composer drops the keyboard only after the next view update,
        // and the sheet opens in that update. UIKit gives the focus back to
        // the responder that had it when a sheet opened, so drop the keyboard
        // now: this action runs outside any view update.
        dismissKeyboard()
        selectedPreview = selection
    }

    private func previewDetents(for selection: ToasttyPreviewSelection) -> Set<PresentationDetent> {
        if selection.coordinatorFile != nil { return [.large] }
        return switch selection.target {
        case .panel, .taskScratchpad: [.large]
        case .conversationFile: [.medium, .large]
        }
    }

    /// A task space's session opens its task's details; any other session,
    /// and the coordinator's, the session's details.
    private func showDetails(_ conversation: MobileConversation) {
        if isCoordinatorRoot == false, task(for: conversation) != nil {
            isShowingTaskDetails = true
        } else {
            isShowingDetails = true
        }
    }

    private func navigationBarHeader(_ conversation: MobileConversation) -> some View {
        let opensTask = isCoordinatorRoot == false && task(for: conversation) != nil
        return VStack(spacing: 2) {
            HStack(spacing: 3) {
                if isCoordinatorRoot {
                    ToasttyCoordinatorTitle(mark: MobileCoordinatorMark(session: conversation))
                        .accessibilityHint("Shows session details")
                        .accessibilityAction { isShowingDetails = true }
                } else {
                    Text(conversation.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(ToasttyDesignTokens.primaryText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityHint(opensTask ? "Shows task details" : "Shows session details")
                        .accessibilityAction { showDetails(conversation) }
                        .accessibilityIdentifier("toastty-mobile-conversation-title")
                }
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(ToasttyDesignTokens.mutedText)
                    .accessibilityHidden(true)
            }
            // The trailing Panels and Next buttons narrow the title area;
            // the agent name goes first when the full line no longer fits,
            // then the workspace, so the status never wraps.
            ViewThatFits(in: .horizontal) {
                headerStatusLine(conversation, metadata: headerMetadata(conversation))
                headerStatusLine(conversation, metadata: isCoordinatorRoot ? "" : conversation.workspaceTitle)
                headerStatusLine(conversation, metadata: "")
            }
        }
        // The inline navigation bar cannot grow with accessibility type
        // sizes, so cap the header scale to keep both lines legible.
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        // A tap, not a Button, so the title and status keep their own
        // accessibility elements; the title carries the action instead.
        .contentShape(Rectangle())
        .onTapGesture { showDetails(conversation) }
        .popover(isPresented: $isShowingDetails, arrowEdge: .top) {
            if let conversation = controller.conversation(id: conversationID) {
                ToasttyConversationDetailsView(
                    conversation: conversation,
                    parentWorkspaceTitle: controller.snapshot.parent(of: conversation.workspaceID)?.title,
                    freshness: controller.freshness
                )
                .presentationCompactAdaptation(.popover)
            }
        }
    }

    private func headerStatusLine(_ conversation: MobileConversation, metadata: String) -> some View {
        HStack(spacing: 5) {
            ToasttyChatConnectionStatusLabel(
                bucket: conversation.state.bucket,
                connection: controller.chatConnection
            )
            .accessibilityIdentifier("toastty-mobile-conversation-status")
            if metadata.isEmpty == false {
                Text("·")
                    .font(.caption2.monospaced())
                    .foregroundStyle(ToasttyDesignTokens.mutedText)
                Text(metadata)
                    .font(.caption2.monospaced())
                    .foregroundStyle(ToasttyDesignTokens.secondaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
    }

    private func headerMetadata(_ conversation: MobileConversation) -> String {
        // The coordinator's workspace is named after it, as the title is.
        if isCoordinatorRoot { return conversation.agent.displayName }
        return [conversation.workspaceTitle, conversation.agent.displayName]
            .filter { $0.isEmpty == false }
            .joined(separator: " · ")
    }

    private func transcriptWorkingIndicator(
        _ conversation: MobileConversation,
        gate: ToasttyComposerGate
    ) -> ToasttyTranscriptWorkingIndicator? {
        // In Coordinator, keep the working line in the transcript while the
        // Mac changes whether this phone can send during the turn. Other chats
        // still show this state under the field when the composer is locked.
        guard conversation.state.bucket == .working, controller.chatConnection != .offline,
              isCoordinatorRoot || gate != .disabled(.prompt(.working)) else { return nil }
        return ToasttyTranscriptWorkingIndicator(turnElapsed: conversation.turnElapsed.map { .init($0) })
    }

    private func handleScenePhaseChange(_ newPhase: ScenePhase) {
        var lifecycle = composerFocusLifecycle
        isComposerFocused = lifecycle.focus(
            afterTransitionTo: newPhase,
            currentFocus: isComposerFocused
        )
        composerFocusLifecycle = lifecycle
    }

    static func lockedComposerFallback(
        _ conversation: MobileConversation
    ) -> ToasttyComposerPresentation {
        ToasttyComposerPresentation.makeLockedFallback(
            agentDisplayName: conversation.agent.displayName.capitalized,
            inputAvailability: conversation.inputAvailability
        )
    }
}

/// The composer under the transcript: the field, its buttons and its status
/// line. It is its own view and reads the draft from `drafts`, so that a
/// keystroke updates this view only, and not the conversation screen with
/// its transcript, the root view or the other tabs.
private struct ToasttyConversationComposerBar: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var isLoadingAttachments = false

    let conversation: MobileConversation
    let composer: ToasttyComposerPresentation
    /// The status is the last one the Mac reported.
    let isLastReported: Bool
    let drafts: ToasttyComposerDraftStore
    let draftDidChange: (String, UInt64) -> Void
    let draftReplacementCompleted: (ToasttyComposerReplacementResult) -> Void
    let supportsAttachments: Bool
    let addAttachments: ([RemoteMessageAttachment]) -> String?
    let removeAttachment: (UUID) -> Void
    /// The mode matters only while the agent works; nil at an open prompt.
    let submitDraft: (RemoteMessageDeliveryMode?) -> Bool
    let interrupt: () -> Void
    let releaseLocalDraft: (RemoteInputEpoch) -> Void
    /// The coordinator's chat shows the message that the draft answers.
    let isCoordinatorRoot: Bool
    let cancelReply: () -> Void
    @Binding var isComposerFocused: Bool
    @Binding var jumpToLiveEdgeRequest: UInt64
    /// The coordinator chat's @ mentions; `nil` in a task's session.
    let mentionPicker: ToasttyMentionPicker?
    let mentionCandidates: [CoordinatorMentionCandidate]

    var body: some View {
        composerBar(conversation)
    }

    private var conversationID: UUID { conversation.id }
    private var draft: String { drafts.state.draft(for: conversationID) }
    private var attachments: [RemoteMessageAttachment] { drafts.state.attachments(for: conversationID) }
    private var isSubmitting: Bool { drafts.state.isSubmitting(conversationID) }
    private var attachmentRecoveryMessage: String? { drafts.state.attachmentRecoveryMessages[conversationID] }
    /// The coordinator's message that the draft answers.
    private var reply: CoordinatorReplyTarget? { isCoordinatorRoot ? drafts.state.replies[conversationID] : nil }
    /// Why the last Reply or Edit could not make a reply.
    private var replyNotice: String? { isCoordinatorRoot ? drafts.state.replyNotices[conversationID] : nil }

    /// The composer is a one-line field until it has focus or content; then it
    /// grows into a card with a button bar underneath the text. An unsent
    /// Coordinator draft keeps its height even when the Mac locks the prompt.
    private func isExpandedComposer(_ presentation: ToasttyComposerPresentation) -> Bool {
        (isCoordinatorRoot || fieldTakesText(presentation))
            && (isComposerFocused || !draft.isEmpty || !attachments.isEmpty)
    }

    /// The field takes text while the Mac allows input, and keeps taking it
    /// while the user is in it. The gate closes for reasons that have nothing
    /// to do with typing; the Mac holds a Claude prompt closed for 500 ms
    /// after each turn, for example. Only the user's own actions take the
    /// keyboard away (Send, a dismissal, leaving the chat, the background);
    /// Send waits for the gate.
    /// While Send waits for the connection, the field stays open, so the
    /// user can type at once after a return to the app, and a draft keeps
    /// its tall field.
    private func fieldTakesText(_ presentation: ToasttyComposerPresentation) -> Bool {
        presentation.gate.allowsInput || presentation.waitsForConnection || isComposerFocused
    }

    private func composerBar(_ conversation: MobileConversation) -> some View {
        let presentation = composer
        let allowsAttachmentInput = presentation.gate.allowsInput && !isSubmitting
        let isExpanded = isExpandedComposer(presentation)
        let isWorking = presentation.gate.isWorking
        return VStack(alignment: .leading, spacing: 8) {
            ToasttyComposerMetadataView(
                profile: conversation.executionProfile,
                tabTitle: conversation.workspaceTabTitle,
                isLastReported: isLastReported
            )
            if let reply {
                ToasttyComposerReplyBar(reply: reply, canCancel: !isSubmitting, cancel: cancelReply)
            }
            if let replyNotice {
                Label(replyNotice, systemImage: "exclamationmark.circle")
                    .font(.caption)
                    .foregroundStyle(ToasttyDesignTokens.amberText)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("toastty-mobile-composer-reply-notice")
            }
            if ToasttyAttachmentTray.isVisible(
                attachments: attachments,
                supportsAttachments: supportsAttachments,
                allowsInput: allowsAttachmentInput,
                isLoading: isLoadingAttachments,
                showsUnsupportedNotice: !isCoordinatorRoot
            ) {
                ToasttyAttachmentTray(
                    attachments: attachments,
                    supportsAttachments: supportsAttachments,
                    allowsInput: allowsAttachmentInput,
                    isLoading: isLoadingAttachments,
                    removeAttachment: removeAttachment,
                    showsUnsupportedNotice: !isCoordinatorRoot
                )
            }
            if let attachmentRecoveryMessage {
                Text(attachmentRecoveryMessage)
                    .font(.caption)
                    .foregroundStyle(ToasttyDesignTokens.amberText)
            }
            VStack(spacing: 8) {
                HStack(alignment: .bottom, spacing: 8) {
                    composerField(presentation, showsAttachmentPicker: !isExpanded)
                        .frame(maxWidth: .infinity)
                    if !isExpanded {
                        if presentation.canInterrupt {
                            stopButton
                                .frame(width: isCoordinatorRoot ? 44 : nil)
                        }
                        // While working, Send lives in the bar once the field
                        // opens; the collapsed row shows only Stop. Coordinator
                        // uses the same space for either button.
                        if !presentation.canInterrupt || (!isWorking && !isCoordinatorRoot) {
                            sendButton(presentation, isWorking: isWorking)
                                .fixedSize(horizontal: true, vertical: true)
                        }
                    }
                }
                if isExpanded {
                    composerButtonBar(presentation, isWorking: isWorking)
                }
            }
            .padding(isExpanded ? 8 : 0)
            .background {
                if isExpanded {
                    RoundedRectangle(cornerRadius: ToasttyDesignTokens.cardCornerRadius, style: .continuous)
                        .fill(ToasttyDesignTokens.raisedSurface)
                        .overlay {
                            RoundedRectangle(cornerRadius: ToasttyDesignTokens.cardCornerRadius, style: .continuous)
                                .strokeBorder(
                                    isComposerFocused
                                        ? ToasttyDesignTokens.amber.opacity(0.55)
                                        : ToasttyDesignTokens.border,
                                    lineWidth: 1
                                )
                        }
                }
            }
            .layoutPriority(usesCompactAttachmentComposer ? 1 : 0)

            if !isCoordinatorRoot {
                ToasttyComposerStatus(
                    presentation: presentation,
                    floatsOverChat: false,
                    releaseLocalDraft: releaseLocalDraft
                )
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .padding(.bottom, composerKeyboardClearance)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ToasttyDesignTokens.elevatedSurface)
        .overlay(alignment: .top) { Divider().overlay(ToasttyDesignTokens.divider) }
    }

    private func composerField(
        _ presentation: ToasttyComposerPresentation,
        showsAttachmentPicker: Bool
    ) -> some View {
        ToasttyComposerTextView(
            text: draft,
            onTextChange: draftDidChange,
            editRevision: drafts.state.editRevisions[conversationID, default: 0],
            replacement: drafts.state.replacements[conversationID],
            onReplacementCompleted: draftReplacementCompleted,
            isFocused: $isComposerFocused,
            placeholder: presentation.placeholder,
            isEnabled: fieldTakesText(presentation),
            accessibilityLabel: "Message \(presentation.agentDisplayName)",
            accessibilityHint: presentation.gate.allowsInput
                ? "Enter a message, then use the Send button"
                : disabledAccessibilityHint(presentation),
            maximumVisibleLines: usesCompactAttachmentComposer ? 2 : 5,
            mentionPicker: mentionPicker,
            mentionCandidates: mentionCandidates
        )
            .id(drafts.generation)
            .id(conversationID)
            // Keep the measured UIKit text height when attachments and the
            // keyboard compete for space; the preview list can shrink instead.
            .fixedSize(horizontal: false, vertical: usesCompactAttachmentComposer)
            .padding(.leading, 12)
            // Reserve the trailing inset for the attach button pinned inside
            // the collapsed field, so text never runs underneath the paperclip.
            .padding(.trailing, showsAttachmentPicker ? ToasttyAttachmentPicker.buttonSize : 12)
            .padding(.vertical, 10)
            .frame(minHeight: 44)
            .background(
                showsAttachmentPicker ? ToasttyDesignTokens.raisedSurface : .clear,
                in: RoundedRectangle(
                    cornerRadius: ToasttyDesignTokens.controlCornerRadius,
                    style: .continuous
                )
            )
            .overlay(alignment: .bottomTrailing) {
                if showsAttachmentPicker {
                    attachmentPicker(presentation)
                }
            }
            .overlay {
                if showsAttachmentPicker {
                    RoundedRectangle(
                        cornerRadius: ToasttyDesignTokens.controlCornerRadius,
                        style: .continuous
                    )
                    .strokeBorder(
                        isComposerFocused
                            ? ToasttyDesignTokens.amber.opacity(0.55)
                            : ToasttyDesignTokens.border,
                        lineWidth: 1
                    )
                }
            }
            .animation(.easeOut(duration: 0.18), value: isComposerFocused)
            .disabled(fieldTakesText(presentation) == false)
    }

    /// The paperclip's Mention a Task, in the coordinator's chat.
    private var mentionTask: (@MainActor @Sendable () -> Void)? {
        guard let mentionPicker else { return nil }
        return { mentionPicker.beginMention() }
    }

    private func attachmentPicker(_ presentation: ToasttyComposerPresentation) -> some View {
        ToasttyAttachmentPicker(
            attachments: attachments,
            supportsAttachments: supportsAttachments,
            allowsInput: presentation.gate.allowsInput && !isSubmitting,
            isLoading: $isLoadingAttachments,
            addAttachments: addAttachments,
            mentionTask: mentionTask,
            allowsMention: fieldTakesText(presentation) && !isSubmitting
        )
        .id(conversationID)
    }

    /// Attach on the left; Stop on the right until there is content, then the
    /// queue/steer choice beside Send.
    private func composerButtonBar(
        _ presentation: ToasttyComposerPresentation,
        isWorking: Bool
    ) -> some View {
        // Stop stays until there is something to send; then Send replaces
        // it, with the mode chip directly to its left so the chip reads as
        // modifying the send. Both are never shown together.
        let hasContent = !draft.isEmpty || !attachments.isEmpty
        return HStack(spacing: 8) {
            attachmentPicker(presentation)
            Spacer(minLength: 0)
            if presentation.canInterrupt && !hasContent && !isSubmitting {
                stopButton
            } else {
                if case .working(let canSteer) = presentation.gate.sendMode {
                    deliveryModeChip(presentation, canSteer: canSteer)
                }
                sendButton(presentation, isWorking: isWorking)
            }
        }
    }

    /// The mode Send will use while the agent works: Steer unless the user
    /// picked Queue or the host does not allow steer right now.
    private func effectiveDeliveryMode(_ presentation: ToasttyComposerPresentation) -> RemoteMessageDeliveryMode {
        presentation.workingDeliveryMode(queuedTurnEpoch: drafts.state.queuedTurnEpochs[conversationID])
    }

    /// Steer is the default; the chip takes the accent only in Queue, so
    /// color always marks the non-default choice. When steer is not allowed
    /// the chip shows Queue with the accent, so the fallback is visible.
    private func deliveryModeChip(_ presentation: ToasttyComposerPresentation, canSteer: Bool) -> some View {
        let isSteer = effectiveDeliveryMode(presentation) == .steer
        return Menu {
            Button {
                drafts.update { $0.queuedTurnEpochs[conversationID] = nil }
            } label: {
                Label("Steer", systemImage: "arrow.triangle.merge")
                Text("Adds to the running turn")
            }
            .disabled(!canSteer)
            .accessibilityIdentifier("toastty-mobile-composer-mode-steer")
            Button {
                drafts.update { $0.queuedTurnEpochs[conversationID] = presentation.runningTurnEpoch }
            } label: {
                Label("Queue", systemImage: "text.append")
                Text("Sends after this turn")
            }
            .accessibilityIdentifier("toastty-mobile-composer-mode-queue")
        } label: {
            HStack(spacing: 4) {
                if !isSteer {
                    Image(systemName: "text.append")
                        .imageScale(.small)
                }
                Text(isSteer ? "Steer" : "Queue")
                Image(systemName: "chevron.down")
                    .imageScale(.small)
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(isSteer ? ToasttyDesignTokens.secondaryText : ToasttyDesignTokens.amberText)
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(
                isSteer ? ToasttyDesignTokens.chipSurface : ToasttyDesignTokens.amber.opacity(0.14),
                in: Capsule()
            )
        }
        .accessibilityLabel(isSteer ? "Steer selected" : "Queue selected")
        .accessibilityHint("Choose whether Send queues the message or steers the running turn")
        .accessibilityIdentifier("toastty-mobile-composer-mode")
    }

    /// Neutral on purpose: Send is the only accent control in the composer.
    private var stopButton: some View {
        Button {
            interrupt()
        } label: {
            Image(systemName: "stop.fill")
                .font(.caption.weight(.bold))
                .frame(width: 38, height: 38)
                .background(ToasttyDesignTokens.raisedSurface, in: RoundedRectangle(
                    cornerRadius: ToasttyDesignTokens.controlCornerRadius,
                    style: .continuous
                ))
                .overlay {
                    RoundedRectangle(cornerRadius: ToasttyDesignTokens.controlCornerRadius, style: .continuous)
                        .strokeBorder(ToasttyDesignTokens.border, lineWidth: 1)
                }
                .foregroundStyle(ToasttyDesignTokens.primaryText)
        }
        .buttonStyle(.plain)
        .sensoryFeedback(.impact(weight: .medium), trigger: false)
        .accessibilityLabel("Stop the agent")
        .accessibilityHint("Interrupts the running turn")
        .accessibilityIdentifier("toastty-mobile-composer-stop")
    }

    private var usesCompactAttachmentComposer: Bool {
        dynamicTypeSize.isAccessibilitySize && !attachments.isEmpty
    }

    private var composerKeyboardClearance: CGFloat {
        isComposerFocused && dynamicTypeSize.isAccessibilitySize ? 32 : 0
    }

    private func sendButton(
        _ presentation: ToasttyComposerPresentation,
        isWorking: Bool
    ) -> some View {
        let size: CGFloat = isExpandedComposer(presentation) ? 38 : 44
        let steers = isWorking && effectiveDeliveryMode(presentation) == .steer
        return Button {
            sendDraft(presentation, isWorking: isWorking)
        } label: {
            Group {
                if isSubmitting {
                    ProgressView()
                        .controlSize(.small)
                        .tint(ToasttyDesignTokens.inkOnAmber)
                        .frame(width: size)
                } else {
                    Image(systemName: "arrow.up")
                        .frame(width: size)
                }
            }
            .font(.subheadline.weight(.bold))
            .frame(height: size)
            .background(ToasttyDesignTokens.amber, in: RoundedRectangle(
                cornerRadius: ToasttyDesignTokens.controlCornerRadius,
                style: .continuous
            ))
            .foregroundStyle(ToasttyDesignTokens.inkOnAmber)
        }
        .buttonStyle(.plain)
        .disabled(canSubmit(presentation) == false)
        .opacity(canSubmit(presentation) ? 1 : 0.36)
        .sensoryFeedback(.impact(weight: .light), trigger: isSubmitting) { old, new in
            old == false && new
        }
        .accessibilityLabel(
            isSubmitting ? "Sending message" : (steers ? "Steer message" : (isWorking ? "Queue message" : "Send message"))
        )
        .accessibilityValue(isSubmitting ? "In progress" : "")
        .accessibilityIdentifier("toastty-mobile-composer-send")
    }

    private func sendDraft(_ presentation: ToasttyComposerPresentation, isWorking: Bool) {
        let mode: RemoteMessageDeliveryMode? = isWorking ? effectiveDeliveryMode(presentation) : nil
        if submitDraft(mode) {
            // A send ends the edit: the keyboard leaves and, once the draft
            // clears, the field folds back to one line. Queue and steer keep
            // the gate open, so nothing else drops focus for them.
            isComposerFocused = false
            jumpToLiveEdgeRequest &+= 1
        }
    }

    private func canSubmit(_ presentation: ToasttyComposerPresentation) -> Bool {
        isSubmitting == false && isLoadingAttachments == false
            && (attachments.isEmpty || supportsAttachments)
            && presentation.canSubmit(draft: draft, attachments: attachments)
    }

    private func disabledAccessibilityHint(
        _ presentation: ToasttyComposerPresentation
    ) -> String {
        guard case .disabled(let reason) = presentation.gate else { return "" }
        return reason.message
    }
}

/// A lock or send notice, including the action that can release a Mac draft.
private struct ToasttyComposerStatus: View {
    /// The draft epoch shown when Release was tapped; confirming releases
    /// exactly that draft.
    @State private var confirmingLocalDraftReleaseEpoch: RemoteInputEpoch?

    let presentation: ToasttyComposerPresentation
    let floatsOverChat: Bool
    let releaseLocalDraft: (RemoteInputEpoch) -> Void
    var onConfirmationChange: (Bool) -> Void = { _ in }

    var body: some View {
        status.onChange(of: presentation.canReleaseLocalDraft && confirmingLocalDraftReleaseEpoch != nil) { _, presented in
            onConfirmationChange(presented)
        }
    }

    @ViewBuilder
    private var status: some View {
        if presentation.canReleaseLocalDraft {
            localDraftReleaseStatus
                .modifier(ToasttyFloatingNoticeBackground(enabled: floatsOverChat))
        } else if case .disabled(let reason) = presentation.gate, !presentation.waitsForConnection {
            composerDisabledStatus(reason)
                .font(.caption.monospaced())
                .foregroundStyle(composerStatusColor(reason))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(composerStatusAccessibilityLabel(reason))
                .accessibilityValue(composerStatusAccessibilityValue(reason))
                .accessibilityAddTraits(.updatesFrequently)
                .accessibilityIdentifier("toastty-mobile-composer-status")
                .modifier(ToasttyFloatingNoticeBackground(enabled: floatsOverChat))
                .allowsHitTesting(!floatsOverChat)
        } else if let feedback = presentation.inlineFeedback {
            Label(feedback, systemImage: "exclamationmark.circle")
                .font(.caption.monospaced())
                .foregroundStyle(ToasttyDesignTokens.amberText)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Composer notice. \(feedback)")
                .accessibilityAddTraits(.updatesFrequently)
                .accessibilityIdentifier("toastty-mobile-composer-status")
                .modifier(ToasttyFloatingNoticeBackground(enabled: floatsOverChat))
                .allowsHitTesting(!floatsOverChat)
        }
    }

    /// The Mac-draft lock with its Release action. Release only asks the Mac
    /// to reopen the prompt; it types nothing there, so the confirmation says
    /// what happens if the Mac draft is not actually gone.
    private var localDraftReleaseStatus: some View {
        let refusal = presentation.localDraftReleaseRefusal
        let message = refusal?.message ?? "Paused — draft on the Mac"
        return HStack(spacing: 10) {
            Label(message, systemImage: refusal == nil ? "pencil.line" : "exclamationmark.circle")
                .font(.caption.monospaced())
                .foregroundStyle(refusal == nil ? ToasttyDesignTokens.amberText : ToasttyDesignTokens.red)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Composer locked. \(refusal?.message ?? "A draft is in progress on the Mac.")")
                .accessibilityAddTraits(.updatesFrequently)
                .accessibilityIdentifier("toastty-mobile-composer-status")
            Button("Release") {
                confirmingLocalDraftReleaseEpoch = presentation.releasableLocalDraftEpoch
            }
            .font(.footnote.weight(.semibold))
            .foregroundStyle(ToasttyDesignTokens.amber)
            .padding(.horizontal, 12)
            .frame(height: 30)
            .background(ToasttyDesignTokens.amber.opacity(0.12), in: Capsule())
            .overlay { Capsule().strokeBorder(ToasttyDesignTokens.amber.opacity(0.35), lineWidth: 1) }
            .buttonStyle(.plain)
            .accessibilityLabel("Release the Mac draft")
            .accessibilityHint("Reopens this composer if you cleared the draft on the Mac")
            .accessibilityIdentifier("toastty-mobile-composer-release-draft")
            .confirmationDialog(
                "Release the Mac draft?",
                isPresented: Binding(
                    get: { confirmingLocalDraftReleaseEpoch != nil },
                    set: { if !$0 { confirmingLocalDraftReleaseEpoch = nil } }
                ),
                titleVisibility: .visible,
                presenting: confirmingLocalDraftReleaseEpoch
            ) { epoch in
                Button("Release") { releaseLocalDraft(epoch) }
                    .accessibilityIdentifier("toastty-mobile-confirm-release-draft")
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("Use this if you cleared the draft on the Mac. Queued messages send right away. If text is still there, each message from this phone is typed after it and sent with it.")
            }
        }
    }

    @ViewBuilder
    private func composerDisabledStatus(
        _ reason: ToasttyComposerDisabledReason
    ) -> some View {
        if !floatsOverChat, reason == .prompt(.starting) || reason == .prompt(.working) {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                    .tint(ToasttyDesignTokens.amber)
                Text(reason == .prompt(.starting) ? "Session starting…" : "Agent working…")
            }
        } else {
            Label(reason.message, systemImage: reason.systemImage)
        }
    }

    private func composerStatusColor(
        _ reason: ToasttyComposerDisabledReason
    ) -> Color {
        switch reason {
        case .localDraft, .pendingInteraction, .sessionWrites, .deviceScope:
            ToasttyDesignTokens.amberText
        case .connection, .prompt:
            ToasttyDesignTokens.mutedText
        }
    }

    private func composerStatusAccessibilityLabel(
        _ reason: ToasttyComposerDisabledReason
    ) -> String {
        switch reason {
        case .prompt(.starting):
            "Session starting. Composer locked."
        case .prompt(.working):
            "Agent working. Composer locked."
        default:
            "Composer locked. \(reason.message)"
        }
    }

    private func composerStatusAccessibilityValue(
        _ reason: ToasttyComposerDisabledReason
    ) -> String {
        switch reason {
        case .prompt(.starting), .prompt(.working): "In progress"
        default: ""
        }
    }
}

/// The surface of a notice that floats over the coordinator's chat.
struct ToasttyFloatingNoticeBackground: ViewModifier {
    let enabled: Bool

    func body(content: Content) -> some View {
        if enabled {
            content
                // Keep enough of the transcript visible while a notice
                // floats over it. The label still reads in full.
                .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(ToasttyDesignTokens.elevatedSurface, in: shape)
                .overlay { shape.strokeBorder(ToasttyDesignTokens.border, lineWidth: 1) }
                .shadow(color: .black.opacity(0.25), radius: 8, y: 2)
        } else {
            content
        }
    }

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: ToasttyDesignTokens.controlCornerRadius)
    }
}

struct ToasttyComposerFocusLifecyclePolicy: Equatable {
    private(set) var isAwaitingActivationAfterBackground = false

    mutating func focus(
        afterTransitionTo scenePhase: ScenePhase,
        currentFocus: Bool
    ) -> Bool {
        switch scenePhase {
        case .background:
            isAwaitingActivationAfterBackground = true
            return false
        case .active where isAwaitingActivationAfterBackground:
            isAwaitingActivationAfterBackground = false
            return false
        case .active, .inactive:
            return currentFocus
        @unknown default:
            return currentFocus
        }
    }
}

/// The coordinator's message that the draft answers, above the field, as
/// the Mac's reply bar shows it: who and when, the start of the message on
/// two lines, and ✕. The text follows the phone's text size, and ✕ is a
/// finger's size.
private struct ToasttyComposerReplyBar: View {
    let reply: CoordinatorReplyTarget
    let canCancel: Bool
    let cancel: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 4) {
            VStack(alignment: .leading, spacing: 2) {
                Label {
                    Text(reply.time.map { "Replying to the coordinator · \($0)" } ?? "Replying to the coordinator")
                } icon: {
                    Image(systemName: "arrowshape.turn.up.left")
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(ToasttyDesignTokens.primaryText)
                .lineLimit(1)
                Text(ToasttyMessageQuote.excerpt(of: reply.text))
                    .font(.caption)
                    .foregroundStyle(ToasttyDesignTokens.secondaryText)
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .accessibilityIdentifier("toastty-mobile-composer-reply-excerpt")
            }
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: cancel) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(ToasttyDesignTokens.mutedText)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(canCancel == false)
            .accessibilityLabel("Remove reply")
            .accessibilityHint("Sends the message as a new message")
            .accessibilityIdentifier("toastty-mobile-composer-reply-cancel")
        }
        .padding(.leading, 12)
        .background(
            ToasttyDesignTokens.amber.opacity(0.08),
            in: RoundedRectangle(cornerRadius: ToasttyDesignTokens.controlCornerRadius, style: .continuous)
        )
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: 1)
                .fill(ToasttyDesignTokens.amber)
                .frame(width: 3)
                .padding(.vertical, 4)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("toastty-mobile-composer-reply")
    }
}
