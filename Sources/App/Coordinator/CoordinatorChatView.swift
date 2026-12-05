import AppKit
import ConversationUI
import CoreState
import RemoteProtocol
import SwiftUI

/// The coordinator's conversation as a chat: the shared transcript that the
/// iPhone draws, a composer, and one line above the composer when the chat
/// cannot do what the user needs.
///
/// It shows in two places: over the coordinator's terminal, which keeps
/// running under it (the full view), and in the dock beside another
/// workspace.
@available(macOS 15.0, *)
struct CoordinatorChatView: View {
    @ObservedObject var model: CoordinatorChatModel
    @ObservedObject var controller: CoordinatorController
    /// Observed: the agent's status decides the notice.
    @ObservedObject var sessionRuntimeStore: SessionRuntimeStore
    /// Observed: a chip follows its task's record.
    @ObservedObject var board: TaskBoardStore
    let store: AppStore
    let panelID: UUID
    let windowID: UUID
    /// The chat is on screen: its workspace and tab are the selected ones.
    let isOnScreen: Bool
    /// The coordinator's terminal is the panel that has the keyboard.
    let hasPanelFocus: Bool
    /// Where this view of the chat is.
    var host: CoordinatorChatModel.Host = .panel
    var settledDockWidth: CGFloat?
    @StateObject private var linkOpener = CoordinatorChatLinkOpener()
    @State private var waitingCardRows = ToasttyWaitingCardRowsState()

    /// The size of the notice's text before the text scale: the caption
    /// style's size on macOS.
    static let captionSize = NSFont.preferredFont(forTextStyle: .caption1).pointSize

    /// Lines of text stay readable in a wide panel.
    static let maximumContentWidth: CGFloat = 760
    static let transcriptOptions = ToasttyTranscriptOptions(
        maximumContentWidth: maximumContentWidth,
        readOnlyInteractionMessage: "Answer in the terminal",
        shortenedPreviewMessage: "Preview shortened. The terminal shows the full request.",
        showsMessageCopyButton: true,
        foldsRunningWork: true,
        answeringDevice: .mac
    )
    /// While the chat keeps the rows of an agent that ended by itself
    /// (`agentName`, such as "Claude Code"): a request that waited has no
    /// one to answer it now.
    static func endedAgentTranscriptOptions(agentName: String) -> ToasttyTranscriptOptions {
        var options = transcriptOptions
        options.readOnlyInteractionMessage = "\(agentName) ended before this was answered"
        return options
    }

    var body: some View {
        let items = board.items()
        let chips = CoordinatorTaskChips(items: items)
        // The handler of this pass, for the one action the text views hold.
        // It takes what it needs and not the view, which holds the opener.
        linkOpener.open = { [board, store, controller, windowID] url in
            Self.open(url, chips: chips, board: board, store: store, controller: controller, windowID: windowID)
        }
        let criticalTasks = TaskBoardPresentation.criticalTasks(items).map { $0.task }
        return VStack(spacing: 0) {
            // While a task is critical, the chat opens on it.
            if criticalTasks.isEmpty == false {
                CoordinatorCriticalBar(tasks: criticalTasks) { [board, store, controller, windowID] taskID in
                    Self.openCriticalTask(taskID, board: board, store: store, controller: controller, windowID: windowID)
                }
            }
            GeometryReader { geometry in
                VStack(spacing: 0) {
                    transcript
                    waitingCards(chatHeight: geometry.size.height, items: items)
                }
            }
            composerArea(mentionCandidates: CoordinatorMentionCandidate.candidates(from: items))
        }
        // Files and images dropped anywhere on the chat are attached to the
        // composer's message. The terminal under the chat takes none.
        .background {
            AttachmentDropArea(dropTarget: model.attachmentDropTarget(host: host))
                .accessibilityHidden(true)
        }
        .background(ConversationDesignTokens.background)
        .environment(\.conversationLinkPresenter, chips.presenter)
        // The cards read the records of the tasks they name when they draw.
        .toasttyMessageCards(CoordinatorMessageCardHost.cards(
            taskIDs: model.cardTaskIDs.union(waitingCardRows.taskIDs),
            askingTaskIDs: Set(model.cardMessages.flatMap(\.askingTaskIDs)),
            items: items,
            board: board,
            store: store,
            sessionRuntimeStore: sessionRuntimeStore,
            openTaskSpace: { [controller, windowID] workspaceID in
                // The chat stays beside the task, in the dock.
                controller.openTaskSpaceFromChat(workspaceID: workspaceID, fallbackWindowID: windowID)
            },
            showTerminalPanel: { [controller] panelID in
                controller.showTaskTerminalFromChat(panelID: panelID)
            },
            openScratchpad: { [controller, host] scratchpad, taskID in
                guard controller.openTaskScratchpad(scratchpad, taskID: taskID, from: host) == false else { return }
                WorkspaceMergeCoordinator.presentAlert(
                    title: "Unable to Open \u{201C}\(scratchpad.title)\u{201D}",
                    message: "Toastty no longer has this Scratchpad."
                )
            },
            closeScratchpads: { [controller] taskID in controller.closeTaskScratchpads(taskID: taskID) }
        ))
        .environment(model.cardSelections)
        .environment(\.conversationTextScale, model.textScale)
        .environment(\.openURL, linkOpener.action)
        .environment(\.showQuestionTerminal, showQuestionTerminal)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("coordinator.chat")
        // Read the conversation only while the chat is on screen.
        .onChange(of: isOnScreen, initial: true) { _, onScreen in
            if onScreen {
                model.show(panelID: panelID, host: host)
            } else {
                model.hide(panelID: panelID, host: host)
            }
        }
        .onChange(of: panelID) { previous, panelID in
            model.hide(panelID: previous, host: host)
            if isOnScreen { model.show(panelID: panelID, host: host) }
        }
        .onDisappear { model.hide(panelID: panelID, host: host) }
        .onChange(of: isOnScreen && hasPanelFocus, initial: true) { _, takesKeyboard in
            if takesKeyboard { model.requestComposerFocus() }
        }
    }

    private var transcript: some View {
        CoordinatorChatTranscriptPane(
            model: model,
            presentation: model.presentation,
            sessionStatus: model.sessionStatus,
            workingIndicator: model.workingIndicator,
            jumpToLiveEdgeRequest: model.jumpToLiveEdgeRequest,
            newMessages: model.newMessages,
            answerStates: model.interactionAnswerStates,
            offerAnswers: model.offerAnswers,
            endedAgentName: controller.endedAgentName,
            liveMessage: model.showsLiveMessage ? model.liveMessage : nil,
            cardReveal: model.cardReveal
        )
        .equatable()
        .modifier(TranscriptViewport(settledDockWidth: settledDockWidth))
        .overlay {
            if model.showsIntroduction {
                introduction
            }
        }
    }

    /// The coordinator's cards and the tasks' permission requests that wait
    /// for the user, above the composer.
    private func waitingCards(chatHeight: CGFloat, items: [TaskBoardItem]) -> some View {
        // Without webhooks, no permission request can be answered here.
        let coordinator = sessionRuntimeStore.taskCoordinator.flatMap { $0.webhooks == nil ? nil : $0 }
        let record = { (taskID: UUID) in items.lazy.compactMap(\.record).first { $0.id == taskID } }
        // A request whose question got the user's reply waits no more.
        let replies = model.cardReplies
        let isReplied = { (request: ToasttyWaitingRequest) in
            CoordinatorTaskApprovals.isReplied(request, record: record(request.taskID), replies: replies)
        }
        return ToasttyWaitingCardRowsView(
            state: waitingCardRows,
            messages: model.cardMessages,
            requests: (coordinator.map { CoordinatorTaskApprovals.requests(items: items, coordinator: $0) } ?? [])
                .filter { isReplied($0) == false },
            requestEnding: { request in
                isReplied(request)
                    ? ToasttyMessageCards.repliedEnding
                    : CoordinatorTaskApprovals.ending(of: request, record: record(request.taskID))
            },
            chatHeight: chatHeight,
            savedHeight: model.waitingCardsHeights[host].map { CGFloat($0) },
            saveHeight: { [model, host] height in model.setWaitingCardsHeight(height.map(Double.init), host: host) },
            maximumContentWidth: Self.maximumContentWidth,
            // The dock is narrow.
            showsQuestions: host == .panel,
            reply: { [model] in model.reply(to: $0) },
            showInChat: { [model] in model.showInChat($0, cardID: $1) }
        ) { request in
            if let coordinator, let webhooks = coordinator.webhooks, let record = record(request.taskID) {
                CoordinatorTaskApprovalCard(
                    requestID: request.id, record: record, coordinator: coordinator, webhooks: webhooks,
                    sessionRuntimeStore: sessionRuntimeStore
                ) { record, request in
                    model.reply(
                        toApprovalOf: record.id, title: record.title,
                        question: CoordinatorTaskApprovals.replyQuestion(of: request), askedAt: request.askedAt
                    )
                }
            }
        }
    }

    /// The Show Terminal button of a question's card. The terminal of a
    /// direct session is a plain shell: its question waits in the chat and
    /// on a paired phone, not there.
    private var showQuestionTerminal: (@MainActor @Sendable () -> Void)? {
        guard controller.status?.agentIsDirectSession != true else { return nil }
        return { [controller, host] in
            Self.showTerminal(using: controller, from: host)
        }
    }

    private struct TranscriptViewport: ViewModifier {
        let settledDockWidth: CGFloat?

        func body(content: Content) -> some View {
            if let settledDockWidth {
                // Move the dock edge and composer live, without asking every
                // message to wrap at each intermediate width.
                content.frame(width: settledDockWidth)
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                    .clipped()
                    .contentShape(Rectangle())
            } else {
                content
            }
        }
    }

    static let introductionTitle = "Hi, I'm Toasty."
    static let introductionText = "I follow your tasks, keep them moving, and tell you what needs you. Say hi to get started."

    /// Toasty introduces itself while the conversation has no message. It
    /// covers the empty transcript, also while that loads.
    private var introduction: some View {
        let scale = model.textScale
        return VStack(spacing: 10 * scale) {
            ToastyIcon(style: .golden, size: 52 * scale, badgeRingColor: ConversationDesignTokens.background)
            Text(Self.introductionTitle)
                .font(.system(size: 17 * scale, weight: .semibold))
                .foregroundStyle(ConversationDesignTokens.primaryText)
            Text(Self.introductionText)
                .font(.system(size: 13 * scale))
                .foregroundStyle(ConversationDesignTokens.secondaryText)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 300 * scale)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ConversationDesignTokens.background)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("coordinator.chat.introduction")
    }

    private func composerArea(mentionCandidates: [CoordinatorMentionCandidate]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let notice = model.notice {
                noticeRow(notice)
            }
            CoordinatorComposerView(
                text: $model.draft,
                attachments: model.attachmentDraft,
                reply: model.replyTarget,
                onCancelReply: { model.cancelReply() },
                // The dock is narrow: its hint leaves out the shortcut.
                placeholder: Self.composerPlaceholder(
                    quickEntryShortcut: host == .panel ? board.newTaskShortcut : nil
                ),
                canStop: model.canStop,
                isEditable: model.isSendingFiles == false,
                delivery: model.delivery,
                focusRequestID: model.composerFocusRequest,
                fontSize: CoordinatorComposerTextEditor.defaultFontSize * model.textScale,
                onSend: { model.send() },
                onQueue: { model.send(queueing: true) },
                onChooseQueue: { model.queueSelected = $0 },
                onStop: { model.stop() },
                onChooseFiles: { model.chooseFiles() },
                dropTarget: model.attachmentDropTarget(host: host),
                onTextView: { [host, panelID] textView in
                    model.setComposerTextView(textView, host: host)
                    (textView as? CoordinatorComposerTextView)?.canApplyFocusRequest = { [weak controller] in
                        controller?.presentsComposer(at: host, panelID: panelID) == true
                    }
                },
                mentionCandidates: mentionCandidates
            )
        }
        .frame(maxWidth: Self.maximumContentWidth)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 12)
    }

    @ViewBuilder
    private func noticeRow(_ notice: CoordinatorChatModel.Notice) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(Self.text(for: notice))
                .font(.system(size: Self.captionSize * model.textScale))
                .foregroundStyle(ConversationDesignTokens.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            switch notice {
            case .agentNotRunning:
                restartButton
            case .agentNeedsSignIn:
                noticeButton("Sign In", identifier: "coordinator.chat.notice.sign-in") {
                    controller.perform(.signIn)
                }
                restartButton
            case .agentEnded:
                noticeButton("Resume", identifier: "coordinator.chat.notice.resume") {
                    controller.perform(.resume)
                }
                noticeButton("Restart Coordinator", identifier: "coordinator.chat.notice.restart") {
                    controller.perform(.restart)
                }
            case .agentStarting, .startWaitsInTerminal, .awaitingAnswerInTerminal, .awaitingSignIn:
                showTerminalButton
            case .directAgentStarting, .awaitingAnswerOutsideChat:
                // Nothing of a direct session waits in its terminal.
                EmptyView()
            case .terminalDraft:
                showTerminalButton
                noticeButton("Send Anyway", identifier: "coordinator.chat.notice.send-anyway") {
                    model.sendPastTerminalDraft()
                }
            case .deliveryNotConfirmed:
                showTerminalButton
                dismissButton
            case .typingInterrupted:
                showTerminalButton
            case .directMessageInterrupted:
                // The paused message's own row offers Send next and Remove.
                EmptyView()
            case .directDeliveryNotConfirmed:
                dismissButton
            case .turnCutOff:
                noticeButton("Send Again", identifier: "coordinator.chat.notice.send-again") {
                    model.sendCutOffMessageAgain()
                }
                noticeButton("Dismiss", identifier: "coordinator.chat.notice.dismiss") {
                    controller.dismissCutOffMessage()
                }
            case .instructionsMayBeCut:
                restartButton
                noticeButton("Don't Show Again", identifier: "coordinator.chat.notice.hide") {
                    controller.hideInstructionsNotice()
                }
            case .failure:
                dismissButton
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(ConversationDesignTokens.raisedSurface)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("coordinator.chat.notice")
    }

    /// The terminal cannot move into the dock: there, Show Terminal opens
    /// the full view with its terminal.
    private var showTerminalButton: some View {
        noticeButton("Show Terminal", identifier: "coordinator.chat.notice.show-terminal") {
            Self.showTerminal(using: controller, from: host)
        }
    }

    private static func showTerminal(using controller: CoordinatorController, from host: CoordinatorChatModel.Host) {
        switch host {
        case .panel: controller.showTerminal()
        case .dock: controller.openFullView(showingTerminal: true)
        }
    }

    private var restartButton: some View {
        noticeButton("Restart Coordinator", identifier: "coordinator.chat.notice.restart") {
            controller.perform(.restart)
        }
    }

    private var dismissButton: some View {
        noticeButton("Dismiss", identifier: "coordinator.chat.notice.dismiss") {
            model.dismissNotice()
        }
    }

    private func noticeButton(_ title: String, identifier: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(.plain)
            .font(.system(size: Self.captionSize * model.textScale, weight: .semibold))
            .foregroundStyle(ConversationDesignTokens.amberText)
            .accessibilityIdentifier(identifier)
    }

    /// The field's hint also names the quick entry shortcut, which sends to
    /// the coordinator from any app. It names none when the shortcut is off
    /// or another app holds its keys.
    static func composerPlaceholder(quickEntryShortcut: NewTaskShortcutHint?) -> String {
        let placeholder = "Message Toasty…"
        guard let quickEntryShortcut, quickEntryShortcut.isGlobal else { return placeholder }
        return "\(placeholder)  \(quickEntryShortcut.label) from anywhere"
    }

    static func text(for notice: CoordinatorChatModel.Notice) -> String {
        switch notice {
        case .agentNotRunning(let reason):
            reason ?? "The coordinator's agent is not running. A message you send waits for it."
        case .agentNeedsSignIn(let reason):
            reason
        case .awaitingSignIn:
            "The sign-in runs in the coordinator's terminal. The coordinator starts when it ends."
        case .agentEnded(let reason):
            "\(reason) Resume goes on with this conversation. Restart Coordinator starts a new one."
        case .agentStarting:
            "The agent is starting. If this takes long, it may wait for you in the terminal."
        case .startWaitsInTerminal:
            "The coordinator's agent has not started yet. It may wait for your answer in the terminal, for example to a login or a folder-trust question."
        case .awaitingAnswerInTerminal:
            "The coordinator waits for your answer in the terminal."
        case .directAgentStarting:
            "The agent is starting."
        case .awaitingAnswerOutsideChat:
            "The coordinator asks for something that this chat cannot answer. Answer on a paired iPhone, or stop the turn."
        case .terminalDraft:
"You typed in the coordinator's terminal, and that text may still be in its prompt. Messages wait until you send it there. If you only answered a question there, choose Send Anyway."
        case .deliveryNotConfirmed:
            "Toastty typed your message, but the conversation did not show it. Check the terminal before you send it again."
        case .typingInterrupted:
            "Toastty quit while it typed a message, so the coordinator may have it already. Check the conversation. If the message is there, choose Remove on the paused message. If it is not, choose Send next to send it."
        case .directMessageInterrupted:
            "Toastty quit while it gave the coordinator a message, and cannot tell whether the coordinator took it. Check the conversation. If the message is there, choose Remove on the paused message. If it is not, choose Send next to send it."
        case .directDeliveryNotConfirmed(let agent):
            "\(agent.displayName) did not confirm that it took your message. Check the conversation before you send it again."
        case .turnCutOff(let message, let agent):
            CoordinatorCutOffText.turnCutOff(message: message, agentName: agent.displayName)
        case .instructionsMayBeCut:
            "Codex may read only the first 32 KiB of the coordinator's instructions: Toastty cannot add project_doc_max_bytes to the arguments of your codex profile. "
                + "Use a codex profile in ~/.toastty/agents.toml that runs codex itself, or set project_doc_max_bytes = \(CoordinatorFolder.codexProjectDocMaxBytes) in Codex's config.toml, then restart the coordinator."
        case .failure(let message):
            message
        }
    }

    /// A click on Open task in the critical bar: the task's space opens
    /// beside the chat, or the Tasks view shows a task whose space is
    /// closed, as for a task's link.
    private static func openCriticalTask(
        _ taskID: UUID,
        board: TaskBoardStore,
        store: AppStore,
        controller: CoordinatorController,
        windowID: UUID
    ) {
        if let workspaceID = board.coordinator?.records.record(id: taskID)?.taskSpaceWorkspaceID,
           store.state.workspacesByID[workspaceID] != nil {
            controller.openTaskSpaceFromChat(workspaceID: workspaceID, fallbackWindowID: windowID)
        } else {
            board.showTasksView(windowID: windowID, selecting: .task(taskID), store: store, source: .ui("coordinator_critical_bar"))
        }
    }

    /// A click on a link in the coordinator's text. The text is an agent's,
    /// so only three things can happen: a task's space opens, the Tasks
    /// view shows a task whose space is closed, or a web page opens in a
    /// browser. Nothing else is opened and nothing is run.
    private static func open(
        _ url: URL,
        chips: CoordinatorTaskChips,
        board: TaskBoardStore,
        store: AppStore,
        controller: CoordinatorController,
        windowID: UUID
    ) -> OpenURLAction.Result {
        // The link's click is the current event: the text view calls this
        // while it handles the click.
        let holdsShift = NSApp.currentEvent?.modifierFlags.contains(.shift) == true
        let workspaceIsCovered = store.state.window(id: windowID)?.workspaceIsCovered == true
        switch CoordinatorChatLinks.action(
            for: url,
            webPagesOpenInSystemBrowser: holdsShift || workspaceIsCovered,
            taskTarget: { taskID in
                guard chips.chips[taskID] != nil, let record = board.coordinator?.records.record(id: taskID) else { return nil }
                if let workspaceID = record.taskSpaceWorkspaceID, store.state.workspacesByID[workspaceID] != nil {
                    return .taskSpace(workspaceID: workspaceID)
                }
                return .tasksView
            }
        ) {
        case .openTaskSpace(let workspaceID):
            // The chat stays beside the task, in the dock.
            controller.openTaskSpaceFromChat(workspaceID: workspaceID, fallbackWindowID: windowID)
            return .handled
        case .showInTasksView(let taskID):
            // The Tasks view covers this window's workspace; Esc returns to
            // the chat.
            board.showTasksView(
                windowID: windowID,
                selecting: .task(taskID),
                store: store,
                source: .ui("coordinator_task_link")
            )
            return .handled
        case .openWebPageInToastty:
            // The same router as every other link in the app: a Toastty
            // browser in the right panel of the workspace on screen (in the
            // full view, the coordinator's own; beside the dock, that
            // workspace's), unless the user's settings send web links to
            // the system browser.
            let result = AppURLRouter.openResult(url, preferredWindowID: windowID, appStore: store)
            // Focus mode gives the right panel no width, so it ends, as
            // for a link in a terminal.
            if result.openedRightPanelInToastty,
               let workspaceID = store.state.workspaceSelection(in: windowID)?.workspaceID {
                store.send(.exitFocusedPanelMode(workspaceID: workspaceID))
            }
            return .handled
        case .openWebPageInSystemBrowser:
            return .systemAction
        case .ignore:
            return .discarded
        }
    }
}

/// The transcript of the chat. The chat view draws again for every change of
/// the session store and the task board, most of which leave the
/// conversation as it is. This view compares what the transcript shows, so
/// SwiftUI works through the rows again only when that changed. The
/// transcript's actions all go to the model, which stays the same object.
@available(macOS 15.0, *)
private struct CoordinatorChatTranscriptPane: View, Equatable {
    let model: CoordinatorChatModel
    let presentation: ToasttyConversationPresentationState
    let sessionStatus: ToasttyTranscriptSessionStatus?
    let workingIndicator: ToasttyTranscriptWorkingIndicator?
    let jumpToLiveEdgeRequest: UInt64
    let newMessages: ToasttyNewMessagesMarker?
    let answerStates: [RemotePendingInteraction.ID: ToasttyInteractionAnswerState]
    let offerAnswers: ToasttyOfferAnswers
    /// The agent that ended by itself, while the chat keeps its rows.
    let endedAgentName: String?
    /// The answer that the agent writes. The pane compares the object and
    /// not its text: the row that draws the text observes it.
    let liveMessage: ToasttyLiveMessage?
    let cardReveal: ToasttyCardReveal?

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.model === rhs.model
            && lhs.presentation == rhs.presentation
            && lhs.sessionStatus == rhs.sessionStatus
            && lhs.workingIndicator == rhs.workingIndicator
            && lhs.jumpToLiveEdgeRequest == rhs.jumpToLiveEdgeRequest
            && lhs.newMessages == rhs.newMessages
            && lhs.answerStates == rhs.answerStates
            && lhs.offerAnswers == rhs.offerAnswers
            && lhs.endedAgentName == rhs.endedAgentName
            && lhs.liveMessage === rhs.liveMessage
            && lhs.cardReveal == rhs.cardReveal
    }

    var body: some View {
        ToasttyTranscriptView(
            state: presentation,
            isSubmitting: false,
            loadOlder: { model.loadOlder() },
            queuedMessageAction: { model.perform($0) },
            interactionAnswerStates: answerStates,
            editInteractionAnswer: { model.editQuestionAnswer($0, $1) },
            submitInteractionAnswer: { model.submitQuestionAnswer($0) },
            readAcknowledgementEpoch: sessionStatus,
            workingIndicator: workingIndicator,
            jumpToLiveEdgeRequest: Binding(
                get: { model.jumpToLiveEdgeRequest },
                set: { model.jumpToLiveEdgeRequest = $0 }
            ),
            canAcknowledgeRead: false,
            options: endedAgentName.map { CoordinatorChatView.endedAgentTranscriptOptions(agentName: $0) }
                ?? CoordinatorChatView.transcriptOptions,
            replyToMessage: { model.reply(to: $0) },
            offers: ToasttyOfferCards(answers: offerAnswers, actions: ToasttyOfferActions(
                send: { model.sendOfferAnswers($0, offeredAt: $1) },
                ask: { model.ask(about: $0, offeredAt: $1) }
            )),
            newMessages: newMessages,
            liveMessage: liveMessage,
            cardReveal: cardReveal
        )
    }
}

/// Holds one `OpenURLAction` for a chat view's lifetime. An action made in
/// the view's body is a new value on every pass, and the environment then
/// tells every text view in the transcript that its link action changed.
/// This action stays the same value and calls the handler of the latest
/// pass.
@MainActor
final class CoordinatorChatLinkOpener: ObservableObject {
    var open: (URL) -> OpenURLAction.Result = { _ in .discarded }
    private(set) lazy var action = OpenURLAction { [weak self] url in
        self?.open(url) ?? .discarded
    }
}

/// What a click on a link in the coordinator's text does.
enum CoordinatorChatLinks {
    enum Action: Equatable {
        case openTaskSpace(workspaceID: UUID)
        /// A task whose space is closed, such as a done or archived one:
        /// the Tasks view, with the task selected.
        case showInTasksView(taskID: UUID)
        /// An `http` or `https` page, in a Toastty browser.
        case openWebPageInToastty
        /// An `http` or `https` page, in the system browser: the click held
        /// Shift, as for a link in a terminal, or the Tasks view or a
        /// Scratchpad preview covers the window's workspace, so a Toastty
        /// browser could not be seen.
        case openWebPageInSystemBrowser
        case ignore
    }

    /// Where a link to a task that exists leads.
    enum TaskTarget: Equatable {
        /// The task's space is open.
        case taskSpace(workspaceID: UUID)
        /// The task's space is closed or was never made.
        case tasksView
    }

    /// `taskTarget` answers for a task that exists, or `nil` for any other
    /// task ID. `webPagesOpenInSystemBrowser` changes only web links.
    static func action(
        for url: URL,
        webPagesOpenInSystemBrowser: Bool = false,
        taskTarget: (UUID) -> TaskTarget?
    ) -> Action {
        if CoordinatorTaskLink.isToasttyURL(url) {
            guard let taskID = CoordinatorTaskLink.taskID(in: url),
                  let target = taskTarget(taskID) else { return .ignore }
            switch target {
            case .taskSpace(let workspaceID): return .openTaskSpace(workspaceID: workspaceID)
            case .tasksView: return .showInTasksView(taskID: taskID)
            }
        }
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              url.host?.isEmpty == false else { return .ignore }
        return webPagesOpenInSystemBrowser ? .openWebPageInSystemBrowser : .openWebPageInToastty
    }
}

/// The chips for the tasks that exist now: a `toastty://task/<id>` link to
/// one of them is drawn with the task's stage color, live title and pull
/// request number. A `toastty:` link to anything else is plain text.
struct CoordinatorTaskChips {
    let chips: [UUID: ConversationLinkChip]

    init(items: [TaskBoardItem]) {
        var chips: [UUID: ConversationLinkChip] = [:]
        for item in items {
            guard case .task(let taskID) = item.id else { continue }
            chips[taskID] = ConversationLinkChip(
                markColor: Self.chipColor(Self.markColor(for: item)),
                title: ConversationLinkChip.taskTitle(item.title),
                detail: item.pullRequest.map { "#\($0.number)" },
                showsActivity: TaskBoardPresentation.showsAgentActivity(item)
            )
        }
        self.chips = chips
    }

    var presenter: ConversationLinkPresenter {
        .taskChips(chips)
    }

    /// The color of the task's stage mark, as the Tasks view draws it.
    static func markColor(for item: TaskBoardItem) -> Color {
        switch item.stage {
        case .starting:
            ToastyTheme.sidebarTaskStartingMark
        case .needsYou(let attention):
            switch attention {
            case .review, .readyForReview: ToastyTheme.sidebarTaskReviewMark
            case .awaitingReply, .pickWorkspace, .setupFailed, .moveFailed,
                 .agentNeedsInput, .startWaitsInTerminal, .taskSpaceClosed, .cleanupStopped: ToastyTheme.sessionNeedsApprovalText
            case .agentError: ToastyTheme.sessionErrorText
            case .agentFinished: ToastyTheme.sessionReadyText
            }
        case .running, .idle:
            item.agent == .working ? ToastyTheme.accent : ToastyTheme.sidebarSubspaceQuietMark
        case .toShip:
            ToastyTheme.sidebarTaskToShipMark
        case .done:
            ToastyTheme.sidebarSubspaceDoneMark
        case .archived:
            ToastyTheme.sidebarSubspaceQuietMark
        }
    }

    static func chipColor(_ color: Color) -> ConversationChipColor {
        let resolved = NSColor(color).usingColorSpace(.sRGB) ?? .gray
        return ConversationChipColor(
            red: Double(resolved.redComponent),
            green: Double(resolved.greenComponent),
            blue: Double(resolved.blueComponent)
        )
    }
}
