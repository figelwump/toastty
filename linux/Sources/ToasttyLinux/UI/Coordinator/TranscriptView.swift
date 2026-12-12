#if TOASTTY_LINUX_APP_LOGIC
import CGtk
import CGtkShim
@testable import ConversationUI
import Foundation
import RemoteProtocol
@testable import ToasttyAppLogic

/// What the transcript asks of its host (the coordinator chat).
@MainActor
struct TranscriptActions {
    var loadOlder: () -> Void = {}
    var queuedMessageAction: (ToasttyQueuedMessageAction) -> Void = { _ in }
    var editAnswer: (RemotePendingInteraction.ID, ToasttyInteractionAnswerEdit) -> Void = { _, _ in }
    var submitAnswer: (RemotePendingInteraction.ID) -> Void = { _ in }
    var reply: (ToasttyMessageReplyRequest) -> Void = { _ in }
    var copy: (String) -> Void = { _ in }
    var openLink: (URL) -> Void = { _ in }
    var showTerminal: () -> Void = {}
    var linkPresenter: MarkdownWidgets.LinkPresenter?
}

/// The shared transcript (macOS `ToasttyTranscriptView`) in GTK: the
/// conversation's blocks in display order, the turns' work strips, rows of
/// quiet checks, question cards, the messages that wait to be typed and the
/// working line. The layout decisions are `ToasttyTranscriptLayout`'s, as on
/// macOS and iPhone.
///
/// Reconcile rows by identity so transcript updates leave unaffected
/// selections and answer fields attached. Preserve the first visible row
/// while reading history, even when rows are inserted before it.
@MainActor
final class TranscriptView {
    let root: WidgetPtr
    private let scroller: WidgetPtr
    private let list: WidgetPtr
    private let jumpButton: WidgetPtr
    /// "2 cards wait for you ↑" (macOS `ToasttyWaitingCardsPill`).
    private let waitingPill: WidgetPtr
    private var waitingCards: ToasttyWaitingCards?
    private let banner: WidgetPtr
    var actions = TranscriptActions()
    var foldsRunningWork = true
    var readOnlyInteractionMessage = CoordinatorChatPresentation.readOnlyInteractionMessage

    private typealias Entry = (item: RenderItem, widget: GObjectRef)
    private var entries: [Entry] = []
    private var interactionCards: [WidgetPtr: InteractionCard] = [:]
    private var turnFold = ToasttyTurnFoldState()
    private var quietCheckFold = ToasttyQuietCheckFoldState()
    private var openHostMessages: Set<ToasttyTranscriptRowID> = []
    private var openToolCalls: Set<String> = []
    private var openSenderCards: Set<ToasttyTranscriptRowID> = []
    private var openSubagents: Set<ToasttyTranscriptRowID> = []
    private var lastState: ToasttyConversationPresentationState?
    private var lastInputs: Inputs?
    private var lastConversationID: UUID?
    private var followsLiveEdge = true
    private var lastJumpRequest: UInt64 = 0
    private var elapsedLabels: [(label: WidgetPtr, prefix: String, suffix: String)] = []
    private var elapsedTimer: guint = 0
    private var workingIndicator: ToasttyTranscriptWorkingIndicator?
    private var newMessages: ToasttyNewMessagesMarker?
    private var pendingScroll: ScrollRequest?
    /// The coordinator's cards and offers: the tasks they draw from, the
    /// answers to the offers, and what a click on a card does. `nil` draws
    /// their blocks as code.
    private var messageCards: ToasttyMessageCards?
    private var offerCards: ToasttyOfferCards?
    /// The choices and folds of the cards, kept while a card draws again.
    private let cardSelections = ToasttyOfferSelections()
    /// Counts the card choices and folds made here, and the changes to the
    /// offers' answers: the blocks with cards draw again for these. A change
    /// to a task that a card names draws only the blocks that name it.
    private var cardsRevision = 0
    /// What each block draws from outside itself, kept while the block
    /// stays the same, for the blocks of `factsBlocks`: see `refreshFacts`.
    private var blockFactsCache: [ToasttyTranscriptBlockID: BlockFacts] = [:]
    private var factsBlocks: [ToasttyTranscriptBlock] = []
    private var nextContentStamp = 0
    private var scrollTick: guint = 0
    private var scrollIdle: guint = 0

    private enum ScrollRequest {
        case liveEdge
        case widget(String)
        /// A card (`coordinator.card.<cardID>`) in the item `key`.
        case card(key: String, cardID: String)
        case position(key: String?, offset: Double, fallback: Double)
    }

    struct Inputs: Equatable {
        var state: ToasttyConversationPresentationState
        var answerStates: [RemotePendingInteraction.ID: ToasttyInteractionAnswerState]
        var sessionStatus: ToasttyTranscriptSessionStatus?
        var isWorking: Bool
        var newMessages: ToasttyNewMessagesMarker?
        var chips: [UUID: ConversationLinkChip]
        var cards: ToasttyMessageCards?
        var offers: ToasttyOfferCards?
    }

    init() {
        root = gtk_overlay_new()!
        Gtk.addClasses(root, ["transcript"])
        Gtk.expand(root)
        let column = Gtk.vbox()
        banner = Gtk.label("", classes: ["transcript-banner"], xalign: 0.5)
        Gtk.setVisible(banner, false)
        Gtk.append(column, banner)
        list = Gtk.vbox(spacing: 10)
        // GTK 4.14 under-measures the wrapped rows at the dock's narrow width.
        let scrollContent = if gtk_check_version(4, 16, 0) != nil {
            toastty_transcript_layout_new(list)!
        } else {
            list
        }
        Gtk.addClasses(scrollContent, ["transcript-list"])
        scroller = gtk_scrolled_window_new()!
        gtk_scrolled_window_set_policy(cast(scroller), GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC)
        gtk_scrolled_window_set_child(cast(scroller), scrollContent)
        Gtk.expand(scroller)
        Gtk.append(column, scroller)
        gtk_overlay_set_child(cast(root), column)

        jumpButton = Gtk.button("Jump to latest", classes: ["transcript-jump", "pill"])
        gtk_widget_set_halign(jumpButton, GTK_ALIGN_CENTER)
        gtk_widget_set_valign(jumpButton, GTK_ALIGN_END)
        gtk_widget_set_margin_bottom(jumpButton, 12)
        Gtk.setVisible(jumpButton, false)
        Gtk.setName(jumpButton, "coordinator.chat.jump")
        gtk_overlay_add_overlay(cast(root), jumpButton)

        // The coordinator's cards that wait for the user, over the
        // transcript's bottom, so the chat's size does not change. It moves
        // up while Jump to latest shows under it.
        waitingPill = Gtk.button("", classes: ["waiting-cards-pill"])
        gtk_widget_set_halign(waitingPill, GTK_ALIGN_CENTER)
        gtk_widget_set_valign(waitingPill, GTK_ALIGN_END)
        gtk_widget_set_margin_bottom(waitingPill, Self.waitingPillMargin)
        gtk_widget_set_tooltip_text(waitingPill, "Show the oldest card that waits for you")
        Gtk.setVisible(waitingPill, false)
        Gtk.setName(waitingPill, "coordinator.chat.waiting-cards")
        gtk_overlay_add_overlay(cast(root), waitingPill)
        Signal.connect(jumpButton, "clicked") { [weak self] in self?.jumpToLiveEdge() }
        Signal.connect(waitingPill, "clicked") { [weak self] in self?.revealOldestWaitingCard() }

        if let adjustment = gtk_scrolled_window_get_vadjustment(cast(scroller)) {
            Signal.connect(adjustment, "value-changed") { [weak self] in self?.scrollChanged() }
            Signal.connect(adjustment, "changed") { [weak self] in self?.scrollRangeChanged() }
        }
        Signal.connect(scroller, "map") { [weak self] in
            guard let self, self.followsLiveEdge, self.pendingScroll == nil else { return }
            self.requestScroll(.liveEdge)
        }
    }

    func teardown() {
        MainLoop.cancel(elapsedTimer)
        elapsedTimer = 0
        if scrollTick != 0 {
            gtk_widget_remove_tick_callback(scroller, scrollTick)
            scrollTick = 0
        }
        MainLoop.cancel(scrollIdle)
        scrollIdle = 0
        pendingScroll = nil
    }

    // MARK: - Update

    /// Draws the transcript for this state. `jumpRequest` counts the host's
    /// requests to go to the live edge (after a send).
    func update(
        state: ToasttyConversationPresentationState,
        answerStates: [RemotePendingInteraction.ID: ToasttyInteractionAnswerState],
        sessionStatus: ToasttyTranscriptSessionStatus?,
        workingIndicator: ToasttyTranscriptWorkingIndicator?,
        newMessages: ToasttyNewMessagesMarker?,
        jumpRequest: UInt64,
        chips: [UUID: ConversationLinkChip],
        cards: ToasttyMessageCards? = nil,
        offers: ToasttyOfferCards? = nil
    ) {
        self.workingIndicator = workingIndicator
        let inputs = Inputs(
            state: state, answerStates: answerStates, sessionStatus: sessionStatus,
            isWorking: workingIndicator != nil, newMessages: newMessages, chips: chips,
            cards: cards, offers: offers
        )
        // The offers' answers draw every block with cards again. A card
        // follows its task's record through the block's own key (see
        // `renderItems`), so a change to one task draws only the blocks
        // that name it. The actions are the same for the life of the chat.
        if offers != offerCards || (cards == nil) != (messageCards == nil)
            || cards?.canActOnTasks != messageCards?.canActOnTasks {
            cardsRevision += 1
        }
        messageCards = cards
        offerCards = offers
        let jump = jumpRequest != lastJumpRequest
        lastJumpRequest = jumpRequest
        let conversationID = state.rows.last?.id.conversationID
        let replacesConversation = conversationID != nil && lastConversationID != nil && conversationID != lastConversationID
        if let conversationID { lastConversationID = conversationID }
        let opensTranscript = lastState?.blocks.isEmpty != false && state.blocks.isEmpty == false
        if inputs != lastInputs {
            keepScrollForUpdate()
            let previous = lastState
            lastInputs = inputs
            reconcileFolds(state: state, sessionStatus: sessionStatus, previous: previous)
            lastState = state
            self.newMessages = newMessages
            rebuild()
        }
        updateBanner(state.phase, truncated: state.historyTruncated)
        if jump {
            jumpToLiveEdge()
        } else if opensTranscript || replacesConversation, entries.contains(where: { $0.item.key == "new" }) {
            // An unread divider is a destination when the chat opens, not
            // when a live message is appended while the reader is elsewhere.
            followsLiveEdge = false
            requestScroll(.widget("new"))
        } else if opensTranscript || replacesConversation {
            // A fresh transcript should follow the live edge, even if GTK
            // changed the adjustment while the still-hidden dock was laying out.
            jumpToLiveEdge()
        }
        updateWaitingCards()
        updateElapsedTimer()
        updateJumpButton()
    }

    /// A card's choice or fold changed: its blocks draw again.
    private func cardsChanged() {
        cardsRevision += 1
        redraw()
    }

    /// Draws again with the current inputs, after a fold changed.
    private func redraw() {
        guard lastState != nil else { return }
        keepScrollForUpdate()
        rebuild()
        updateWaitingCards()
        updateJumpButton()
    }

    private func reconcileFolds(
        state: ToasttyConversationPresentationState,
        sessionStatus: ToasttyTranscriptSessionStatus?,
        previous: ToasttyConversationPresentationState?
    ) {
        let settled = state.settledTurnIDs(isSessionWorking: sessionStatus?.activity == .working)
        turnFold.reconcile(
            turns: state.turns,
            settledIDs: settled,
            revision: state.revision,
            previousBoundarySequence: previous?.blocks.first?.id.rowID.sequence,
            opensRunningTurns: foldsRunningWork == false
        )
        let liveTurnID = ToasttyTranscriptLayout.liveTurnID(state, isSessionWorking: sessionStatus?.activity == .working)
        quietCheckFold.reconcile(
            runs: ToasttyTranscriptLayout.quietCheckRuns(state, liveTurnID: liveTurnID),
            revision: state.revision,
            expandedTurnIDs: turnFold.expandedIDs
        )
    }

    // MARK: - Render items

    /// One shown item and everything its widget depends on.
    /// Only the control structure determines whether the card is reused.
    /// Draft text, selections, and button sensitivity are applied in place.
    struct AnswerKey: Equatable {
        var key: ToasttyInteractionAnswerKey
        var questions: [RemoteInteractionQuestion]

        init(_ state: ToasttyInteractionAnswerState) {
            key = state.key
            questions = state.questions
        }
    }

    enum RenderItem: Equatable {
        case older(isLoading: Bool)
        case newDivider(count: Int)
        case quietChecks(ToasttyQuietCheckRun, isOpen: Bool)
        case strip(ToasttyTranscriptTurn, isExpanded: Bool, isLive: Bool, isWorking: Bool)
        /// `chips` are the chips of the tasks the block names; `cards`, for
        /// a block with cards or offers, `cardsRevision` and the records of
        /// those tasks, else `nil`. A change to any other task leaves the
        /// block's widget as it is.
        case block(StampedBlock, isWork: Bool, open: Set<String>, isWorkingLine: Bool, answer: AnswerKey?, chips: [ConversationLinkChip?], cards: CardsKey?)
        case send(ToasttySendPresentationItem, isWorkingLine: Bool)
        case workingRow

        var key: String {
            switch self {
            case .older: "older"
            case .newDivider: "new"
            case .quietChecks(let run, _): "quiet-\(run.id.sequence)"
            case .strip(let turn, _, _, _): "strip-\(turn.id.sequence)"
            case .block(let stamped, _, _, _, _, _, _): "block-\(stamped.block.id.rowID.sequence)-\(stamped.block.id.chunkIndex)"
            case .send(let item, _): "send-\(item.clientRequestID)"
            case .workingRow: "working"
            }
        }
    }

    /// A block that compares by its ID and content stamp: comparing the
    /// messages' attributed text itself, for every block at each update,
    /// held the main thread for 100 ms and more in a long chat.
    struct StampedBlock: Equatable {
        var block: ToasttyTranscriptBlock
        var stamp: Int

        static func == (lhs: StampedBlock, rhs: StampedBlock) -> Bool {
            lhs.stamp == rhs.stamp && lhs.block.id == rhs.block.id
        }
    }

    private func renderItems() -> [RenderItem] {
        guard let state = lastState, let inputs = lastInputs else { return [] }
        refreshFacts(state.blocks)
        let isWorking = inputs.sessionStatus?.activity == .working
        let liveTurnID = ToasttyTranscriptLayout.liveTurnID(state, isSessionWorking: isWorking)
        let runs = ToasttyTranscriptLayout.quietCheckRuns(state, liveTurnID: liveTurnID)
        let workingLine = ToasttyTranscriptLayout.workingLine(
            state, isWorking: inputs.isWorking, foldsRunningWork: foldsRunningWork,
            liveTurnID: liveTurnID, turnFold: turnFold
        )
        let items = ToasttyTranscriptLayout.displayItems(
            state, workingLine: workingLine, turnFold: turnFold, quietCheckFold: quietCheckFold,
            quietCheckRuns: runs, foldsRunningWork: foldsRunningWork
        )
        let dividerTarget = newMessages?.itemID(in: items)
        var result: [RenderItem] = []
        if state.hasOlder || state.isLoadingOlder {
            result.append(.older(isLoading: state.isLoadingOlder))
        }
        for item in items {
            if let dividerTarget, item.id == dividerTarget, let newMessages {
                result.append(.newDivider(count: newMessages.count))
            }
            switch item {
            case .quietChecks(let run):
                result.append(.quietChecks(run, isOpen: quietCheckFold.isOpen(run)))
            case .workStrip(let turn):
                result.append(.strip(
                    turn, isExpanded: turnFold.isExpanded(turn.id), isLive: turn.id == liveTurnID,
                    isWorking: workingLine == .turn(turn.id)
                ))
            case .block(let block, let isWork):
                let rowID = block.id.rowID
                var open: Set<String> = []
                if openHostMessages.contains(rowID) || turnFold.isExpanded(rowID) { open.insert("host") }
                if openSenderCards.contains(rowID) { open.insert("sender") }
                if openSubagents.contains(rowID) { open.insert("subagent") }
                if case .toolBatch(let rows) = block.content {
                    for call in calls(block: block, rows: rows) where openToolCalls.contains(call.id) {
                        open.insert("tool-\(call.id)")
                    }
                }
                var answer: AnswerKey?
                if case .row(let row) = block.content, case .interaction(let presentation) = row.content {
                    answer = inputs.answerStates[presentation.interaction.id].map(AnswerKey.init)
                }
                result.append(.block(
                    StampedBlock(block: block, stamp: blockFacts(block).stamp),
                    isWork: isWork, open: open, isWorkingLine: workingLine == .turn(rowID),
                    answer: answer, chips: chipsKey(block, chips: inputs.chips),
                    cards: cardsKey(block, cards: inputs.cards)
                ))
            }
        }
        for item in state.sendItems {
            result.append(.send(item, isWorkingLine: workingLine == .send(item.clientRequestID)))
        }
        if workingLine == .row {
            result.append(.workingRow)
        }
        return result
    }

    /// What a block draws from outside itself: the tasks it names, by a
    /// link or in a card, and whether it has cards or offers. `stamp`
    /// changes when the block's content does.
    struct BlockFacts {
        var content: ToasttyTranscriptBlock.Content
        var stamp: Int
        var taskIDs: [UUID]
        var hasCards: Bool
    }

    /// Brings the facts up to date with `blocks` and forgets the blocks
    /// that left. The same array as last time, as when only a task's chip
    /// changed, costs nothing: an array kept here keeps its storage, so the
    /// same storage means the same blocks. Otherwise each block's content is
    /// compared once with the content its facts were read from.
    private func refreshFacts(_ blocks: [ToasttyTranscriptBlock]) {
        if Self.sharesStorage(blocks, factsBlocks) { return }
        var kept: [ToasttyTranscriptBlockID: BlockFacts] = [:]
        kept.reserveCapacity(blocks.count)
        for block in blocks {
            if let cached = blockFactsCache[block.id], cached.content == block.content {
                kept[block.id] = cached
                continue
            }
            nextContentStamp += 1
            kept[block.id] = BlockFacts(
                content: block.content,
                stamp: nextContentStamp,
                taskIDs: TranscriptTaskIDs.scan(String(reflecting: block.content)),
                hasCards: Self.hasCards(block)
            )
        }
        blockFactsCache = kept
        factsBlocks = blocks
    }

    private static func sharesStorage<Element>(_ lhs: [Element], _ rhs: [Element]) -> Bool {
        lhs.count == rhs.count && lhs.withUnsafeBufferPointer { lhs in
            rhs.withUnsafeBufferPointer { rhs in lhs.baseAddress == rhs.baseAddress }
        }
    }

    /// The facts of a block of the last `refreshFacts`.
    private func blockFacts(_ block: ToasttyTranscriptBlock) -> BlockFacts {
        if let facts = blockFactsCache[block.id] { return facts }
        // Not reached: every shown block is one of the refreshed blocks.
        nextContentStamp += 1
        return BlockFacts(
            content: block.content, stamp: nextContentStamp,
            taskIDs: TranscriptTaskIDs.scan(String(reflecting: block.content)), hasCards: Self.hasCards(block)
        )
    }

    /// The tasks that the transcript's blocks and waiting messages name:
    /// the host builds the chips of these tasks only.
    func linkedTaskIDs(in state: ToasttyConversationPresentationState) -> Set<UUID> {
        refreshFacts(state.blocks)
        var ids: Set<UUID> = []
        for facts in blockFactsCache.values { ids.formUnion(facts.taskIDs) }
        for item in state.sendItems {
            ids.formUnion(TranscriptTaskIDs.scan(String(reflecting: item)))
        }
        return ids
    }

    struct CardsKey: Equatable {
        var revision: Int
        var tasks: [RemoteTaskSummary?]
    }

    private func chipsKey(_ block: ToasttyTranscriptBlock, chips: [UUID: ConversationLinkChip]) -> [ConversationLinkChip?] {
        blockFacts(block).taskIDs.map { chips[$0] }
    }

    private func cardsKey(_ block: ToasttyTranscriptBlock, cards: ToasttyMessageCards?) -> CardsKey? {
        let facts = blockFacts(block)
        guard facts.hasCards else { return nil }
        return CardsKey(revision: cardsRevision, tasks: facts.taskIDs.map { cards?.tasks[$0] })
    }

    /// The block is an agent's message, or a part of one, with a block of
    /// the coordinator's cards or offers.
    private static func hasCards(_ block: ToasttyTranscriptBlock) -> Bool {
        switch block.content {
        case .row(let row):
            guard case .assistantMessage(let text, _) = row.content else { return false }
            return ToasttyLiveMessage.cardFenceMarkers.contains { text.contains($0) }
        case .messageChunk(let chunk):
            return chunk.blocks.contains { block in
                switch block.style {
                case .cards, .offers: true
                default: false
                }
            }
        case .toolBatch:
            return false
        }
    }

    private func calls(block: ToasttyTranscriptBlock, rows: [ToasttyTranscriptRow]) -> [ToasttyToolCall] {
        lastState?.preparedTranscript.toolCallsByBlock[block.id] ?? ToasttyToolCall.calls(in: rows)
    }

    private func rebuild() {
        let items = renderItems()
        if items != entries.map(\.item) {
            var previousByKey = Dictionary(grouping: entries, by: { $0.item.key })
            let matches = items.map { item -> Entry? in
                guard let index = previousByKey[item.key]?.firstIndex(where: { $0.item == item }) else { return nil }
                return previousByKey[item.key]?.remove(at: index)
            }
            let removed = previousByKey.values.flatMap { $0 }.map { $0.widget.widgetPointer }
            // Clear borrowed child pointers while their parent refs are
            // still alive. GTK may free them when the old entry goes away.
            elapsedLabels.removeAll { label in
                removed.contains { gtk_widget_is_ancestor(label.label, $0).bool }
            }
            interactionCards = interactionCards.filter { widget, _ in
                !removed.contains { widget == $0 || gtk_widget_is_ancestor(widget, $0).bool }
            }
            for widget in removed { gtk_box_remove(cast(list), widget) }

            var previous: WidgetPtr?
            entries = zip(items, matches).map { item, match in
                let entry: Entry
                if let match {
                    entry = match
                } else {
                    let widget = makeWidget(item)
                    gtk_widget_set_name(widget, "transcript.\(item.key)")
                    Gtk.append(list, widget)
                    entry = (item, GObjectRef(sinking: widget))
                }
                let widget = entry.widget.widgetPointer
                if gtk_widget_get_prev_sibling(widget) != previous {
                    gtk_box_reorder_child_after(cast(list), widget, previous)
                }
                previous = widget
                return entry
            }
        }
        for card in interactionCards.values {
            if let answer = lastInputs?.answerStates[card.id] {
                card.update(answer)
            }
        }
    }

    // MARK: - Widgets

    private func makeWidget(_ item: RenderItem) -> WidgetPtr {
        switch item {
        case .older(let isLoading):
            let button = Gtk.button(isLoading ? "Loading earlier activity…" : "Load earlier activity", classes: ["flat", "transcript-older"])
            gtk_widget_set_sensitive(button, (isLoading == false).gboolean)
            gtk_widget_set_halign(button, GTK_ALIGN_CENTER)
            Signal.connect(button, "clicked") { [weak self] in self?.loadOlder() }
            return button
        case .newDivider(let count):
            let line = Gtk.hbox(spacing: 8, classes: ["transcript-new"])
            let left = gtk_separator_new(GTK_ORIENTATION_HORIZONTAL)!
            gtk_widget_set_hexpand(left, 1)
            gtk_widget_set_valign(left, GTK_ALIGN_CENTER)
            Gtk.append(line, left)
            let label = Gtk.label("New", classes: ["transcript-new-label"], ellipsize: false)
            gtk_widget_set_tooltip_text(label, count == 1 ? "1 new message" : "\(count) new messages")
            Gtk.append(line, label)
            let right = gtk_separator_new(GTK_ORIENTATION_HORIZONTAL)!
            gtk_widget_set_hexpand(right, 1)
            gtk_widget_set_valign(right, GTK_ALIGN_CENTER)
            Gtk.append(line, right)
            return line
        case .quietChecks(let run, let isOpen):
            let summary = CoordinatorDigestFold.quietChecksSummary(count: run.checks.count, timeRange: run.timeRangeText())
            let button = disclosureLine(summary, isExpanded: isOpen)
            Signal.connect(button, "clicked") { [weak self] in
                self?.quietCheckFold.toggle(run)
                self?.redraw()
            }
            return button
        case .strip(let turn, let isExpanded, let isLive, let isWorking):
            return workStrip(turn, isExpanded: isExpanded, isLive: isLive, isWorking: isWorking)
        case .block(let stamped, let isWork, let open, let isWorkingLine, _, _, _):
            let block = stamped.block
            var answer: ToasttyInteractionAnswerState?
            if case .row(let row) = block.content, case .interaction(let presentation) = row.content {
                answer = lastInputs?.answerStates[presentation.interaction.id]
            }
            let widget = blockWidget(block, open: open, isWorkingLine: isWorkingLine, answer: answer)
            guard isWork else { return widget }
            let work = Gtk.hbox(classes: ["transcript-work"])
            Gtk.expand(widget, h: true, v: false)
            Gtk.append(work, widget)
            return work
        case .send(let item, let isWorkingLine):
            return sendItemWidget(item, isWorkingLine: isWorkingLine)
        case .workingRow:
            let row = Gtk.hbox(spacing: 8, classes: ["transcript-working"])
            let spinner = toastty_clock_spinner_new()!
            Gtk.append(row, spinner)
            let label = Gtk.label("working", classes: ["transcript-working-text"], ellipsize: false)
            elapsedLabels.append((label, "working", ""))
            Gtk.append(row, label)
            Gtk.setName(row, "coordinator.chat.working")
            return row
        }
    }

    private func disclosureLine(_ text: String, isExpanded: Bool, spinner: Bool = false) -> WidgetPtr {
        let button = gtk_button_new()!
        Gtk.addClasses(button, ["flat", "transcript-disclosure"])
        let content = Gtk.hbox(spacing: 6)
        gtk_widget_set_halign(content, GTK_ALIGN_CENTER)
        if spinner {
            let spin = toastty_clock_spinner_new()!
            Gtk.append(content, spin)
        }
        let label = Gtk.label(text, classes: ["transcript-disclosure-text"], ellipsize: false)
        Gtk.append(content, label)
        if spinner == false {
            Gtk.append(content, Gtk.image(isExpanded ? "pan-down-symbolic" : "pan-end-symbolic", pixelSize: 10))
        }
        gtk_button_set_child(cast(button), content)
        return button
    }

    private func workStrip(_ turn: ToasttyTranscriptTurn, isExpanded: Bool, isLive: Bool, isWorking: Bool) -> WidgetPtr {
        let chip = Gtk.hbox(spacing: 8, classes: ["transcript-strip"])
        if isWorking {
            let spinner = toastty_clock_spinner_new()!
            Gtk.append(chip, spinner)
        } else {
            Gtk.append(chip, Gtk.image(isExpanded ? "pan-down-symbolic" : "pan-end-symbolic", pixelSize: 10))
        }
        let text = turn.workSummary(isLive: isLive, showsWorking: isWorking, elapsed: nil)
        let label = Gtk.label(text, classes: ["transcript-strip-text"], ellipsize: false)
        if isWorking {
            let counts = turn.workSummary(isLive: isLive, showsWorking: false, elapsed: nil)
            elapsedLabels.append((label, "working", isLive && counts.hasPrefix("working") == false ? " · " + counts : ""))
        }
        Gtk.append(chip, label)
        guard turn.workBlockIDs.isEmpty == false else {
            gtk_widget_set_halign(chip, GTK_ALIGN_START)
            return chip
        }
        let button = gtk_button_new()!
        Gtk.addClasses(button, ["flat", "transcript-strip-button"])
        gtk_widget_set_halign(button, GTK_ALIGN_START)
        gtk_button_set_child(cast(button), chip)
        gtk_widget_set_tooltip_text(button, isExpanded ? "Collapse the work details" : "Expand the work details")
        Signal.connect(button, "clicked") { [weak self] in
            self?.turnFold.toggle(turn.id)
            self?.redraw()
        }
        return button
    }

    // MARK: - Blocks

    private func blockWidget(
        _ block: ToasttyTranscriptBlock,
        open: Set<String>,
        isWorkingLine: Bool,
        answer: ToasttyInteractionAnswerState?
    ) -> WidgetPtr {
        switch block.content {
        case .row(let row):
            return rowWidget(row, open: open, isWorkingLine: isWorkingLine, answer: answer)
        case .messageChunk(let chunk):
            return assistantChunk(chunk)
        case .toolBatch(let rows):
            return toolCalls(calls(block: block, rows: rows), open: open)
        }
    }

    private func rowWidget(
        _ row: ToasttyTranscriptRow,
        open: Set<String>,
        isWorkingLine: Bool,
        answer: ToasttyInteractionAnswerState?
    ) -> WidgetPtr {
        switch row.content {
        case .userMessage(let text, let origin, let deliveryMode, let quote, let attachments):
            return userBubble(
                text: text, caption: ToasttyUserMessageCaption.text(origin: origin, deliveryMode: deliveryMode),
                quote: quote, attachments: attachments, queued: nil
            )
        case .hostMessage(let presentation):
            return hostMessage(presentation, row: row, open: open, isWorkingLine: isWorkingLine)
        case .assistantMessage(let text, let phase):
            let blocks = ToasttyMarkdownParser.parse(text)
            return assistantBody(blocks: blocks, text: text, row: row, isCommentary: phase == .commentary, showsActions: true)
        case .toolStarted(let callID, let name, let detail):
            return toolLine(name: name, detail: detail, outcome: nil, id: callID, isOpen: open.contains("tool-\(callID)"))
        case .toolFinished(let callID, let name, let outcome, let detail):
            return toolLine(name: name, detail: detail, outcome: outcome, id: callID, isOpen: open.contains("tool-\(callID)"))
        case .interaction(let presentation):
            let showTerminal: () -> Void = { [weak self] in self?.actions.showTerminal() }
            guard let answer else {
                return InteractionCard.readOnly(presentation: presentation, message: readOnlyInteractionMessage, showTerminal: showTerminal)
            }
            let id = presentation.interaction.id
            let card = InteractionCard(
                presentation: presentation, agent: row.provider, answer: answer,
                edit: { [weak self] edit in self?.actions.editAnswer(id, edit) },
                submit: { [weak self] in self?.actions.submitAnswer(id) },
                showTerminal: showTerminal
            )
            interactionCards[card.root] = card
            return card.root
        case .interactionResolved(_, let resolution):
            return Gtk.label(ToasttyTranscriptLabels.resolution(resolution), classes: ["transcript-muted"], xalign: 0.5)
        case .subagentSummary(let name, let phase, let detail):
            let isOpen = open.contains("subagent")
            let line = disclosureLine("\(name) · \(ToasttyTranscriptLabels.subagentPhase(phase))", isExpanded: isOpen)
            Signal.connect(line, "clicked") { [weak self] in
                guard let self else { return }
                if self.openSubagents.remove(row.id) == nil { self.openSubagents.insert(row.id) }
                self.redraw()
            }
            guard isOpen, let detail, detail.isEmpty == false else { return line }
            let column = Gtk.vbox(spacing: 4)
            Gtk.append(column, line)
            Gtk.append(column, selectable(detail, classes: ["transcript-muted"]))
            return column
        case .sessionBindingChanged(let reason):
            return Gtk.label(ToasttyTranscriptLabels.binding(reason), classes: ["transcript-muted"], xalign: 0.5)
        }
    }

    private func selectable(_ text: String, classes: [String]) -> WidgetPtr {
        let label = Gtk.label(text, classes: classes, ellipsize: false)
        gtk_label_set_wrap(cast(label), 1)
        gtk_label_set_wrap_mode(cast(label), PANGO_WRAP_WORD_CHAR)
        gtk_label_set_selectable(cast(label), 1)
        return label
    }

    /// The widest a reply's quote line asks to be, in characters. A short
    /// reply's bubble stays narrow; the line cuts the rest with "…".
    static let quoteMaxWidthChars: Int32 = 48

    /// The user's message, at the right (macOS bubble): a quote line when it
    /// replies, the text, its files and a caption.
    private func userBubble(
        text: String,
        caption: String?,
        quote: ToasttyMessageQuote?,
        attachments: [URL],
        queued: (item: ToasttySendPresentationItem, queued: ToasttyQueuedSendPresentation)?
    ) -> WidgetPtr {
        let column = Gtk.vbox(spacing: 4, classes: ["transcript-user"])
        gtk_widget_set_halign(column, GTK_ALIGN_END)
        let bubble = Gtk.vbox(spacing: 6, classes: ["transcript-bubble"])
        if let quote {
            // One line, cut with "…": the excerpt is the whole quoted
            // message on one line, and a label that cannot cut it would
            // make the chat as wide as the message.
            let quoteText = Gtk.label("↩ \(quote.timeText.map { "\($0) · " } ?? "")\(quote.excerpt)", classes: ["transcript-quote-text"])
            gtk_label_set_single_line_mode(cast(quoteText), 1)
            gtk_label_set_max_width_chars(cast(quoteText), Self.quoteMaxWidthChars)
            let quoteLine = gtk_button_new()!
            Gtk.addClasses(quoteLine, ["flat", "transcript-quote"])
            gtk_button_set_child(cast(quoteLine), quoteText)
            gtk_widget_set_tooltip_text(quoteLine, quote.text)
            if let rowID = quote.sourceRowID {
                Signal.connect(quoteLine, "clicked") { [weak self] in self?.reveal(rowID: rowID) }
            }
            Gtk.append(bubble, quoteLine)
        }
        if text.isEmpty == false {
            Gtk.append(bubble, selectable(text, classes: ["transcript-user-text"]))
        }
        if attachments.isEmpty == false {
            let files = gtk_flow_box_new()!
            gtk_flow_box_set_selection_mode(cast(files), GTK_SELECTION_NONE)
            for url in attachments {
                gtk_flow_box_append(cast(files), AttachmentChipWidget.make(path: url.path, name: url.lastPathComponent, onRemove: nil))
            }
            Gtk.append(bubble, files)
        }
        Gtk.append(column, bubble)
        let footer = Gtk.hbox(spacing: 8)
        gtk_widget_set_halign(footer, GTK_ALIGN_END)
        if let caption {
            Gtk.append(footer, Gtk.label(caption, classes: ["transcript-caption"], ellipsize: false))
        }
        let copy = Gtk.iconButton("edit-copy-symbolic", tooltip: "Copy", classes: ["flat", "transcript-hover-action"])
        Signal.connect(copy, "clicked") { [weak self] in self?.actions.copy(text) }
        Gtk.append(footer, copy)
        Gtk.append(column, footer)
        return column
    }

    /// A message the host typed (a digest, a message from `coordinator
    /// send`): one muted line that opens to the full text, or a sender card.
    private func hostMessage(
        _ presentation: ToasttyHostMessagePresentation,
        row: ToasttyTranscriptRow,
        open: Set<String>,
        isWorkingLine: Bool
    ) -> WidgetPtr {
        switch presentation.style {
        case .disclosure:
            let isOpen = open.contains("host")
            let text = isWorkingLine ? (presentation.title ?? presentation.summary) : presentation.summary
            let line = disclosureLine(text, isExpanded: isOpen, spinner: isWorkingLine)
            if isWorkingLine {
                for child in Gtk.children(gtk_button_get_child(cast(line))!) where isInstance(child, of: gtk_label_get_type()) {
                    elapsedLabels.append((child, text, ""))
                }
            }
            Signal.connect(line, "clicked") { [weak self] in
                guard let self else { return }
                if presentation.foldsTurn {
                    self.turnFold.toggle(row.id)
                } else if self.openHostMessages.remove(row.id) == nil {
                    self.openHostMessages.insert(row.id)
                }
                self.redraw()
            }
            guard isOpen else { return line }
            let column = Gtk.vbox(spacing: 6)
            Gtk.append(column, line)
            Gtk.append(column, selectable(presentation.text, classes: ["transcript-host-text"]))
            return column
        case .sender(let name, _, let timeText):
            let card = Gtk.vbox(spacing: 6, classes: ["transcript-sender"])
            let header = Gtk.hbox(spacing: 6)
            // A task's title can be long: cut it rather than widen the chat.
            Gtk.append(header, Gtk.label(name, classes: ["transcript-sender-name"]))
            Gtk.append(header, Gtk.label(timeText, classes: ["transcript-caption"], ellipsize: false))
            Gtk.append(card, header)
            let isLong = presentation.text.count > 600
            let isOpen = open.contains("sender")
            let shown = isLong && isOpen == false ? String(presentation.text.prefix(600)) + "…" : presentation.text
            Gtk.append(card, selectable(shown, classes: ["transcript-host-text"]))
            if isLong {
                let toggle = Gtk.button(isOpen ? "Show less" : "Show full message", classes: ["flat", "transcript-link-button"])
                gtk_widget_set_halign(toggle, GTK_ALIGN_START)
                Signal.connect(toggle, "clicked") { [weak self] in
                    guard let self else { return }
                    if self.openSenderCards.remove(row.id) == nil { self.openSenderCards.insert(row.id) }
                    self.redraw()
                }
                Gtk.append(card, toggle)
            }
            return card
        }
    }

    private func assistantChunk(_ chunk: ToasttyTranscriptMessageChunk) -> WidgetPtr {
        guard case .assistantMessage(let text, let phase) = chunk.row.content else {
            return MarkdownWidgets.make(blocks: chunk.blocks, linkPresenter: actions.linkPresenter) { [weak self] url in
                self?.actions.openLink(url)
            }
        }
        return assistantBody(blocks: chunk.blocks, text: text, row: chunk.row, isCommentary: phase == .commentary, showsActions: chunk.isLast)
    }

    /// The agent's text, as markdown, with Copy and Reply under its end.
    /// The coordinator's cards and offers draw as cards; when the message
    /// ends with cards, its last card holds Copy and Reply.
    private func assistantBody(
        blocks: [ToasttyMarkdownBlock],
        text: String,
        row: ToasttyTranscriptRow,
        isCommentary: Bool,
        showsActions: Bool
    ) -> WidgetPtr {
        let column = Gtk.vbox(spacing: 4, classes: isCommentary ? ["transcript-assistant", "commentary"] : ["transcript-assistant"])
        let hasActions = showsActions && isCommentary == false
        let cardsHoldButtons = hasActions && messageCards != nil && ToasttyMessageCards.lastCardGroup(in: text) != nil
        let cards = cardContext(
            row: row, text: text,
            endButtons: cardsHoldButtons ? ToasttyMessageCardEndButtons(copies: true, replies: true) : nil
        )
        Gtk.append(column, MarkdownWidgets.make(blocks: blocks, linkPresenter: actions.linkPresenter, cards: cards) { [weak self] url in
            self?.actions.openLink(url)
        })
        guard hasActions, cardsHoldButtons == false else { return column }
        let footer = Gtk.hbox(spacing: 4)
        let copy = Gtk.iconButton("edit-copy-symbolic", tooltip: "Copy", classes: ["flat", "transcript-hover-action"])
        Signal.connect(copy, "clicked") { [weak self] in self?.actions.copy(text) }
        Gtk.append(footer, copy)
        let reply = Gtk.iconButton("mail-reply-sender-symbolic", tooltip: "Reply", classes: ["flat", "transcript-hover-action"])
        Gtk.setName(reply, "coordinator.chat.reply")
        Signal.connect(reply, "clicked") { [weak self] in
            self?.actions.reply(ToasttyMessageReplyRequest(rowID: row.id, text: text, timestamp: row.timestamp))
        }
        Gtk.append(footer, reply)
        Gtk.append(column, footer)
        return column
    }

    /// What the cards of the agent's message `row` need, or nil while the
    /// chat draws neither cards nor offers.
    private func cardContext(row: ToasttyTranscriptRow, text: String, endButtons: ToasttyMessageCardEndButtons?) -> MessageCardContext? {
        guard messageCards != nil || offerCards != nil else { return nil }
        return MessageCardContext(
            cards: messageCards,
            offers: offerCards,
            row: ToasttyOfferRow(rowID: row.id, timestamp: row.timestamp, text: text, endButtons: endButtons),
            selections: cardSelections,
            linkPresenter: actions.linkPresenter,
            onLink: { [weak self] url in self?.actions.openLink(url) },
            copy: { [weak self] text in self?.actions.copy(text) },
            reply: { [weak self] request in self?.actions.reply(request) },
            changed: { [weak self] in self?.cardsChanged() }
        )
    }

    /// A batch of tool calls as the coordinator folds them: one line each;
    /// a click shows a call's details.
    private func toolCalls(_ calls: [ToasttyToolCall], open: Set<String>) -> WidgetPtr {
        let column = Gtk.vbox(spacing: 2, classes: ["transcript-tools"])
        for call in calls {
            Gtk.append(column, toolLine(name: call.name, detail: call.details.first, outcome: call.outcome, id: call.id,
                                        isOpen: open.contains("tool-\(call.id)"), details: call.details))
        }
        return column
    }

    private func toolLine(
        name: String,
        detail: String?,
        outcome: ConversationToolOutcome?,
        id: String,
        isOpen: Bool,
        details: [String]? = nil
    ) -> WidgetPtr {
        let line = Gtk.hbox(spacing: 6, classes: ["transcript-tool"])
        let mark: String = switch outcome {
        case .succeeded?: "✓"
        case .failed?: "✕"
        case .unknown?: "•"
        case nil: "…"
        }
        Gtk.append(line, Gtk.label(mark, classes: ["transcript-tool-mark", outcome == .failed ? "failed" : "ok"], ellipsize: false))
        Gtk.append(line, Gtk.label(name, classes: ["transcript-tool-name"], ellipsize: false))
        if let detail, detail.isEmpty == false {
            let summary = Gtk.label(detail.split(separator: "\n").first.map(String.init) ?? detail, classes: ["transcript-tool-detail"])
            gtk_widget_set_hexpand(summary, 1)
            Gtk.append(line, summary)
        }
        let all = details ?? [detail].compactMap { $0 }
        guard all.isEmpty == false else { return line }
        let button = gtk_button_new()!
        Gtk.addClasses(button, ["flat", "transcript-tool-button"])
        gtk_button_set_child(cast(button), line)
        Signal.connect(button, "clicked") { [weak self] in
            guard let self else { return }
            if self.openToolCalls.remove(id) == nil { self.openToolCalls.insert(id) }
            self.redraw()
        }
        guard isOpen else { return button }
        let column = Gtk.vbox(spacing: 4)
        Gtk.append(column, button)
        for text in all {
            Gtk.append(column, selectable(text, classes: ["transcript-tool-details"]))
        }
        return column
    }

    // MARK: - Send tail

    /// A message that was typed and has no row yet, waits in the queue, or
    /// failed (macOS `ToasttySendTailItemView`).
    private func sendItemWidget(_ item: ToasttySendPresentationItem, isWorkingLine: Bool) -> WidgetPtr {
        if let host = item.hostMessage {
            let line = disclosureLine(host.title ?? host.summary, isExpanded: false, spinner: isWorkingLine)
            gtk_widget_set_sensitive(line, 0)
            return line
        }
        switch item.content {
        case .optimistic(let response):
            let column = userBubble(text: item.text, caption: item.sentCaption ?? Self.caption(response), quote: item.quote, attachments: item.attachments, queued: nil)
            Gtk.addClasses(column, ["pending"])
            return column
        case .receipt(let receipt):
            let column = userBubble(text: item.text, caption: nil, quote: item.quote, attachments: item.attachments, queued: nil)
            let note = Gtk.label(Self.receiptText(receipt), classes: ["transcript-receipt"], ellipsize: false)
            gtk_label_set_wrap(cast(note), 1)
            gtk_widget_set_halign(note, GTK_ALIGN_END)
            Gtk.append(column, note)
            return column
        case .queued(let queued):
            let column = Gtk.vbox(spacing: 4, classes: ["transcript-queued"])
            gtk_widget_set_halign(column, GTK_ALIGN_END)
            let bubble = userBubble(text: item.text, caption: nil, quote: item.quote, attachments: item.attachments, queued: (item, queued))
            Gtk.addClasses(bubble, ["queued"])
            Gtk.append(column, bubble)
            let footer = Gtk.hbox(spacing: 6)
            gtk_widget_set_halign(footer, GTK_ALIGN_END)
            var caption = ToasttyTranscriptLabels.queuedCaption(queued)
            if queued.attachmentCount > 0 { caption += " · \(queued.attachmentCount) \(queued.attachmentCount == 1 ? "file" : "files")" }
            Gtk.append(footer, Gtk.label(caption, classes: ["transcript-caption"], ellipsize: false))
            let id = item.clientRequestID
            if queued.canEdit {
                let edit = Gtk.button("Edit", classes: ["flat", "transcript-link-button"])
                Gtk.setName(edit, "coordinator.chat.queued.edit")
                Signal.connect(edit, "clicked") { [weak self] in self?.actions.queuedMessageAction(.edit(clientRequestID: id, text: item.text)) }
                Gtk.append(footer, edit)
            }
            if queued.canSteer {
                let steer = Gtk.button("Steer now", classes: ["flat", "transcript-link-button"])
                Gtk.setName(steer, "coordinator.chat.queued.steer")
                Signal.connect(steer, "clicked") { [weak self] in self?.actions.queuedMessageAction(.steer(clientRequestID: id, text: item.text)) }
                Gtk.append(footer, steer)
            }
            if let resume = queued.resumeTitle {
                let button = Gtk.button(resume, classes: ["flat", "transcript-link-button"])
                Gtk.setName(button, "coordinator.chat.queued.resume")
                Signal.connect(button, "clicked") { [weak self] in self?.actions.queuedMessageAction(.resume) }
                Gtk.append(footer, button)
            }
            if queued.canChange {
                let remove = Gtk.button("Remove", classes: ["flat", "transcript-link-button"])
                Gtk.setName(remove, "coordinator.chat.queued.remove")
                Signal.connect(remove, "clicked") { [weak self] in self?.actions.queuedMessageAction(.remove(clientRequestID: id)) }
                Gtk.append(footer, remove)
            }
            Gtk.append(column, footer)
            for warning in [queued.warning, queued.actionFailure].compactMap({ $0 }) {
                let label = Gtk.label(warning, classes: ["transcript-receipt"], ellipsize: false)
                gtk_label_set_wrap(cast(label), 1)
                Gtk.append(column, label)
            }
            return column
        }
    }

    static func caption(_ response: ToasttyPendingSendResponse) -> String? {
        switch response {
        case .awaitingResponse: "Sending…"
        case .accepted, .duplicate: nil
        case .queued(let position): "Queued \(position)"
        }
    }

    static func receiptText(_ receipt: ToasttySendReceiptPresentation) -> String {
        switch receipt.kind {
        case .rejected: "The coordinator did not take this message."
        case .uncertain: "Toastty cannot tell whether the coordinator got this message."
        case .operationFailed: "Toastty could not send this message."
        case .deliveryUnconfirmed: "Toastty typed this message, but the conversation did not show it."
        }
    }

    // MARK: - Banner, scrolling, time

    private func updateBanner(_ phase: ToasttyConversationPresentationPhase, truncated: Bool) {
        let text: String? = switch phase {
        case .loading: "Loading transcript…"
        case .live: truncated ? "Earlier activity is no longer retained." : nil
        case .resyncing: "Catching up…"
        case .stale: "Connection paused. The transcript may be out of date."
        case .failure(let message): message
        }
        Gtk.setLabel(banner, text ?? "")
        Gtk.setVisible(banner, text != nil)
    }

    private var adjustment: OpaquePointer? {
        gtk_scrolled_window_get_vadjustment(cast(scroller)).map { OpaquePointer($0) }
    }

    private var distanceFromBottom: Double {
        guard let adjustment else { return 0 }
        return gtk_adjustment_get_upper(cast(adjustment)) - gtk_adjustment_get_page_size(cast(adjustment)) - gtk_adjustment_get_value(cast(adjustment))
    }

    private var isAtLiveEdge: Bool { distanceFromBottom < 24 }

    private func scrollChanged() {
        if pendingScroll == nil, gtk_widget_get_mapped(scroller).bool {
            followsLiveEdge = isAtLiveEdge
        }
        updateJumpButton()
    }

    private func keepScrollForUpdate() {
        guard pendingScroll == nil, let adjustment else { return }
        if followsLiveEdge && (isAtLiveEdge || !gtk_widget_get_mapped(scroller).bool) {
            requestScroll(.liveEdge)
            return
        }
        followsLiveEdge = false
        let value = gtk_adjustment_get_value(cast(adjustment))
        for entry in entries {
            let widget = entry.widget.widgetPointer
            guard let y = rowTop(widget), y + Double(gtk_widget_get_height(widget)) > value else { continue }
            requestScroll(.position(key: entry.item.key, offset: value - y, fallback: value))
            return
        }
        requestScroll(.position(key: nil, offset: 0, fallback: value))
    }

    private func rowTop(_ widget: WidgetPtr) -> Double? {
        var source = graphene_point_t(x: 0, y: 0)
        var target = graphene_point_t(x: 0, y: 0)
        return gtk_widget_compute_point(widget, list, &source, &target).bool ? Double(target.y) : nil
    }

    private func rowTop(key: String) -> Double? {
        entries.first(where: { $0.item.key == key }).flatMap { rowTop($0.widget.widgetPointer) }
    }

    private func requestScroll(_ request: ScrollRequest) {
        pendingScroll = request
        guard scrollTick == 0, scrollIdle == 0 else { return }
        // Expire the request after this frame's allocation even if GTK did
        // not emit "changed" (an edit can leave the content height intact).
        // Otherwise a stale live-edge request suppresses the next user scroll.
        scrollTick = gtk_widget_add_tick_callback(scroller, { _, _, data in
            guard let data else { return 0 }
            MainActor.assumeIsolated {
                let selfRef = Unmanaged<TranscriptView>.fromOpaque(data).takeUnretainedValue()
                selfRef.scrollTick = 0
                selfRef.scrollIdle = MainLoop.idle { [weak selfRef] in
                    guard let selfRef else { return }
                    selfRef.scrollIdle = 0
                    selfRef.applyPendingScroll()
                    selfRef.pendingScroll = nil
                    selfRef.updateJumpButton()
                }
            }
            return 0
        }, Unmanaged.passUnretained(self).toOpaque(), nil)
    }

    private func scrollRangeChanged() {
        // GtkViewport updates the range during allocation, before positioning its
        // child. Setting the value here can be overwritten by that allocation:
        // the scrollbar then says "bottom" while the content still shows the top.
        if pendingScroll == nil, followsLiveEdge {
            requestScroll(.liveEdge)
        }
        updateJumpButton()
    }

    private func applyPendingScroll() {
        guard let adjustment, let pendingScroll else { return }
        let upper = gtk_adjustment_get_upper(cast(adjustment))
        let page = gtk_adjustment_get_page_size(cast(adjustment))
        switch pendingScroll {
        case .liveEdge:
            gtk_adjustment_set_value(cast(adjustment), upper - page)
            if let viewport = gtk_scrolled_window_get_child(cast(scroller)) {
                // The adjustment may already hold the expected value after
                // allocation. Queue placement even if no value change fired.
                gtk_widget_queue_allocate(viewport)
            }
        case .widget(let key):
            if let y = rowTop(key: key) { gtk_adjustment_set_value(cast(adjustment), max(0, y - 24)) }
        case .card(let key, let cardID):
            guard let entry = entries.first(where: { $0.item.key == key }) else { break }
            let row = entry.widget.widgetPointer
            let card = Gtk.find(named: "coordinator.card.\(cardID)", in: row)
            if let y = card.flatMap({ rowTop($0) }) ?? rowTop(row) {
                gtk_adjustment_set_value(cast(adjustment), max(0, y - 24))
            }
        case .position(let key, let offset, let fallback):
            let value = key.flatMap { rowTop(key: $0) }.map { $0 + offset } ?? fallback
            gtk_adjustment_set_value(cast(adjustment), value)
        }
        updateJumpButton()
    }

    func jumpToLiveEdge() {
        followsLiveEdge = true
        requestScroll(.liveEdge)
        applyPendingScroll()
    }

    private func reveal(rowID: ToasttyTranscriptRowID) {
        guard let entry = entries.first(where: { entry in
            if case .block(let stamped, _, _, _, _, _, _) = entry.item { return stamped.block.id.rowID == rowID }
            return false
        }) else { return }
        followsLiveEdge = false
        requestScroll(.widget(entry.item.key))
        applyPendingScroll()
    }

    private func loadOlder() {
        actions.loadOlder()
    }

    private static let waitingPillMargin: Int32 = 14

    /// The count of the coordinator's cards that still ask the user for
    /// something, as their tasks' records are now, and room for it at the
    /// end of the transcript so that it does not cover the last message.
    private func updateWaitingCards() {
        let waiting = lastState.flatMap { state in messageCards?.waitingCards(in: state.preparedTranscript.cardBlocks) }
        waitingCards = waiting
        if let waiting {
            gtk_button_set_label(cast(waitingPill), "\(waiting.title)  ↑")
        }
        Gtk.setVisible(waitingPill, waiting != nil)
        gtk_widget_set_margin_bottom(list, waiting == nil ? 0 : 32)
    }

    /// A click on the count: the oldest card that waits, at the top of the
    /// transcript. A card in a folded turn or run of checks opens it first.
    /// The reader then owns the position, as after a scroll by hand.
    private func revealOldestWaitingCard() {
        guard let waiting = waitingCards, let state = lastState else { return }
        let blockID = waiting.oldestBlockID
        let turn = state.turns.first { $0.workBlockIDs.contains(blockID) }
        var opened = false
        if let turn, turnFold.isExpanded(turn.id) == false {
            turnFold.toggle(turn.id)
            opened = true
        }
        let isWorking = lastInputs?.sessionStatus?.activity == .working
        let liveTurnID = ToasttyTranscriptLayout.liveTurnID(state, isSessionWorking: isWorking)
        let turnID = turn?.id ?? blockID.rowID
        if let run = ToasttyTranscriptLayout.quietCheckRuns(state, liveTurnID: liveTurnID)
            .first(where: { $0.contains(turnID: turnID) && quietCheckFold.isOpen($0) == false }) {
            quietCheckFold.open(run)
            opened = true
        }
        if opened { redraw() }
        followsLiveEdge = false
        requestScroll(.card(key: "block-\(blockID.rowID.sequence)-\(blockID.chunkIndex)", cardID: waiting.oldestCardID))
        applyPendingScroll()
    }

    private func updateJumpButton() {
        let shows = isAtLiveEdge == false && entries.isEmpty == false
        if let count = newMessages?.count, count > 0 {
            gtk_button_set_label(cast(jumpButton), count == 1 ? "1 new" : "\(count) new")
        } else {
            gtk_button_set_label(cast(jumpButton), "Jump to latest")
        }
        Gtk.setVisible(jumpButton, shows)
        gtk_widget_set_margin_bottom(waitingPill, shows ? Self.waitingPillMargin + 52 : Self.waitingPillMargin)
    }

    /// The running turn's time, such as "working · 16s", every second.
    private func updateElapsedTimer() {
        let needsTimer = workingIndicator?.turnElapsed != nil && elapsedLabels.isEmpty == false
        refreshElapsed()
        if needsTimer, elapsedTimer == 0 {
            elapsedTimer = MainLoop.timeout(milliseconds: 1000) { [weak self] in
                guard let self else { return false }
                self.refreshElapsed()
                if self.workingIndicator?.turnElapsed == nil || self.elapsedLabels.isEmpty {
                    self.elapsedTimer = 0
                    return false
                }
                return true
            }
        }
    }

    private func refreshElapsed() {
        let elapsed = workingIndicator?.elapsedLabel(atMonotonicTime: ProcessInfo.processInfo.systemUptime)
        for entry in elapsedLabels {
            Gtk.setLabel(entry.label, [entry.prefix, elapsed].compactMap { $0 }.joined(separator: " · ") + entry.suffix)
        }
    }

    var automationItemKeys: [String] { entries.map(\.item.key) }

    var automationLatestVisible: Bool {
        // The adjustment can report that it is at the bottom even if GTK
        // allocated the last row outside the viewport. Check the actual row.
        guard let last = entries.last else { return false }
        var bounds = graphene_rect_t()
        guard gtk_widget_compute_bounds(last.widget.widgetPointer, scroller, &bounds).bool else { return false }
        let bottom = bounds.origin.y + bounds.size.height
        return bottom > 0 && bottom <= Float(gtk_widget_get_height(scroller)) + 1
    }

    /// Scrolls so that the widget named `name` starts near the top of the
    /// transcript, for screenshots and tests.
    func automationReveal(named name: String) -> Bool {
        guard let target = Gtk.find(named: name, in: list), let top = rowTop(target), let adjustment else { return false }
        followsLiveEdge = false
        gtk_adjustment_set_value(cast(adjustment), max(0, top - 8))
        return true
    }

    /// The count of cards that wait for the user, as the pill says it, or
    /// nil while the pill hides.
    var automationWaitingCards: String? { waitingCards?.title }

    /// How many widgets in the transcript have each of `classes`.
    func automationCount(classes: [String]) -> [String: Int] {
        var counts = Dictionary(uniqueKeysWithValues: classes.map { ($0, 0) })
        func visit(_ widget: WidgetPtr) {
            for name in classes where Gtk.hasClass(widget, name) { counts[name, default: 0] += 1 }
            for child in Gtk.children(widget) { visit(child) }
        }
        visit(list)
        return counts
    }

    func automationScrollToTop() {
        guard let adjustment else { return }
        gtk_adjustment_set_value(cast(adjustment), gtk_adjustment_get_lower(cast(adjustment)))
    }
}
#endif
