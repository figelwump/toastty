import RemoteProtocol
import SwiftUI

/// The coordinator's cards that wait for the user, and the requests that the
/// host adds, one compact row each, between the transcript and the message
/// field. A row has no answer
/// buttons: its arrow opens the card above the row, and the same arrow in
/// the same place closes it. The card also stays whole at its own place in
/// the chat, and an answer to either one closes both.
///
/// It draws nothing while no card waits, and in a chat that draws no cards.
/// The host sets `toasttyMessageCards` around it, as around the transcript.
@available(macOS 15.0, *)
public struct ToasttyWaitingCardRowsView<RequestCard: View>: View {
    let state: ToasttyWaitingCardRowsState
    /// The messages with cards in the whole conversation, oldest first.
    let messages: [ToasttyCardMessage]
    /// The host's own requests that wait.
    let requests: [ToasttyWaitingRequest]
    /// What became of a request that does not wait any more.
    let requestEnding: @MainActor (ToasttyWaitingRequest) -> String?
    /// The host's card for a request, answered ones included.
    let requestCard: @MainActor (ToasttyWaitingRequest) -> RequestCard
    /// The height that the transcript and the rows share.
    let chatHeight: CGFloat
    /// The height that the user gave the rows, or `nil` for automatic.
    let savedHeight: CGFloat?
    let saveHeight: @MainActor (CGFloat?) -> Void
    /// The host has room for one line only, as an iPhone has while its
    /// keyboard is up. The rows and an open card come back as they were.
    let hasOneLine: Bool
    /// Makes the room for the rows, in a host that can have one line.
    let makeRoom: (@MainActor () -> Void)?
    let maximumContentWidth: CGFloat
    /// A wide chat's rows show the task's question after its title.
    let showsQuestions: Bool
    let reply: (@MainActor (ToasttyMessageReplyRequest) -> Void)?
    @State private var replyAction = ToasttyMessageReplyAction()
    /// Scrolls the transcript to a card, or `nil` for a message that the
    /// transcript cannot show.
    let showInChat: @MainActor (_ message: ToasttyCardMessage, _ cardID: String) -> (@MainActor () -> Void)?

    @Environment(\.toasttyMessageCards) private var cards
    @Environment(\.conversationTextScale) private var textScale
    /// The height while the user drags the divider of the closed rows.
    @State private var draggedHeight: CGFloat?
    @State private var dragStart: CGFloat?
    @State private var rowsHeight: CGFloat = 0
    @State private var places = ToasttyWaitingRowPlaces()
    /// Grows with the text size of an iPhone.
    @ScaledMetric(relativeTo: .subheadline) private var rowHeight = ToasttyWaitingCardMetrics.rowHeight
    #if os(macOS)
    @State private var isHoveringDivider = false
    #endif

    public init(
        state: ToasttyWaitingCardRowsState,
        messages: [ToasttyCardMessage],
        requests: [ToasttyWaitingRequest],
        requestEnding: @escaping @MainActor (ToasttyWaitingRequest) -> String?,
        chatHeight: CGFloat,
        savedHeight: CGFloat?,
        saveHeight: @escaping @MainActor (CGFloat?) -> Void,
        hasOneLine: Bool = false,
        makeRoom: (@MainActor () -> Void)? = nil,
        maximumContentWidth: CGFloat,
        showsQuestions: Bool,
        reply: (@MainActor (ToasttyMessageReplyRequest) -> Void)?,
        showInChat: @escaping @MainActor (_ message: ToasttyCardMessage, _ cardID: String) -> (@MainActor () -> Void)?,
        @ViewBuilder requestCard: @escaping @MainActor (ToasttyWaitingRequest) -> RequestCard
    ) {
        self.state = state
        self.messages = messages
        self.requests = requests
        self.requestEnding = requestEnding
        self.requestCard = requestCard
        self.chatHeight = chatHeight
        self.savedHeight = savedHeight
        self.saveHeight = saveHeight
        self.hasOneLine = hasOneLine
        self.makeRoom = makeRoom
        self.maximumContentWidth = maximumContentWidth
        self.showsQuestions = showsQuestions
        self.reply = reply
        self.showInChat = showInChat
    }

    /// What the records say now about the cards that wait, and about those
    /// that the rows still show.
    private struct Update: Equatable {
        var waiting: [ToasttyWaitingCardRow]
        var endings: [ToasttyWaitingCardRow.ID: String]
    }

    private var update: Update {
        guard let cards else { return Update(waiting: [], endings: [:]) }
        let rows = state.cardRows(in: messages, cards: cards)
        let waiting = ToasttyWaitingCardRow.merging(rows.waiting, requests)
        let waitingIDs = Set(waiting.map(\.id))
        var endings: [ToasttyWaitingCardRow.ID: String] = [:]
        let gone = state.rows.filter { waitingIDs.contains($0.id) == false }
        for row in gone {
            endings[row.id] = switch row.content {
            case .card(let card):
                // The record's words first: "PR #506 merged" says more.
                cards.ending(of: card) ?? (rows.replied.contains(row.id) ? ToasttyMessageCards.repliedEnding : nil)
            case .request(let request): requestEnding(request)
            }
        }
        return Update(waiting: waiting, endings: endings)
    }

    private var layout: ToasttyWaitingCardRowsLayout {
        ToasttyWaitingCardRowsLayout(
            chatHeight: chatHeight,
            rowHeight: rowHeight * textScale,
            rowCount: state.rows.count,
            openRow: state.openID.flatMap { id in
                state.rows.firstIndex { $0.id == id }.map { state.rows.count - 1 - $0 }
            },
            savedHeight: draggedHeight ?? savedHeight,
            openHeight: state.openHeight,
            hiddenBelow: state.openID == nil ? places.hiddenBelowClosedRows : state.hiddenBelow
        )
    }

    public var body: some View {
        VStack(spacing: 0) {
            if cards != nil, state.rows.isEmpty == false {
                area(layout)
            }
        }
        .onChange(of: update, initial: true) { _, update in
            state.update(waiting: update.waiting, ending: { update.endings[$0.id] })
        }
        .task(id: state.dropsAnsweredAt) {
            guard let date = state.dropsAnsweredAt else { return }
            try? await Task.sleep(for: .seconds(max(0, date.timeIntervalSinceNow)))
            guard Task.isCancelled == false else { return }
            state.dropAnswered(now: max(date, Date()))
        }
    }

    private func area(_ layout: ToasttyWaitingCardRowsLayout) -> some View {
        VStack(spacing: 0) {
            divider(layout)
            if let makeRoom {
                measuredRows(layout)
                    .modifier(ToasttyOneLineModifier(isOneLine: showsOneLine, height: layout.rowHeight) {
                        summaryLabel(layout)
                    } button: {
                        summary(action: makeRoom) { Color.clear }
                    })
            } else {
                measuredRows(layout)
            }
        }
        .background {
            Rectangle()
                .fill(Colors.surface)
                .shadow(color: .black.opacity(0.32), radius: 7, y: -6)
        }
        .zIndex(1)
        #if os(macOS)
        .onHover { state.pointerMoved(inside: $0) }
        #endif
        .environment(\.toasttyMessageReply, replyAction.action(for: reply))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Self.title(count: state.rows.count { $0.isAnswered == false }))
        .accessibilityIdentifier("toastty-waiting-cards")
    }

    /// A single closed card is one line as it is.
    private var showsOneLine: Bool { hasOneLine && (state.rows.count > 1 || state.openID != nil) }

    private func measuredRows(_ layout: ToasttyWaitingCardRowsLayout) -> some View {
        rows(layout)
            .coordinateSpace(name: ToasttyWaitingRowPlaces.space)
            .frame(maxWidth: maximumContentWidth + 2 * ToasttyWaitingCardMetrics.sidePadding)
            .frame(maxWidth: .infinity)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { rowsHeight = $0 }
    }

    private static func title(count: Int) -> String {
        count == 1 ? "1 card waits for you" : "\(count) cards wait for you"
    }

    // MARK: The divider

    private func divider(_ layout: ToasttyWaitingCardRowsLayout) -> some View {
        let hiddenCount = hasOneLine ? 0 : layout.hiddenCount
        return Colors.divider
            .frame(height: ToasttyWaitingCardRowsLayout.dividerHeight)
            .overlay {
                Capsule()
                    .fill(isHoveringDividerNow ? Colors.gripHover : Colors.grip)
                    .frame(width: 34, height: 3)
            }
            .overlay(alignment: .trailing) {
                if hiddenCount > 0 {
                    Text("\(hiddenCount) more")
                        .font(.system(size: 10.5))
                        .foregroundStyle(ConversationDesignTokens.amberText)
                        .padding(.trailing, ToasttyWaitingCardMetrics.sidePadding)
                        .accessibilityIdentifier("toastty-waiting-cards-more")
                }
            }
            .overlay(alignment: .top) { Colors.dividerBorder.frame(height: 1) }
            .overlay(alignment: .bottom) { Colors.dividerBorder.frame(height: 1) }
            #if os(macOS)
            .contentShape(Rectangle())
            .help("Drag to resize. Double-click for automatic height.")
            .overlay {
                ToasttyRowsDividerDragArea(drag: dragDivider, doubleClick: useAutomaticHeight) { isHoveringDivider = $0 }
                    .accessibilityHidden(true)
            }
            .pointerStyle(.rowResize)
            #else
            // A finger needs more than the divider's height. The row below it
            // keeps its own taps.
            .contentShape(.interaction, Rectangle().inset(by: -14))
            .onTapGesture(count: 2) { useAutomaticHeight() }
            .gesture(drag)
            #endif
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Height of the waiting cards")
            .accessibilityValue(hiddenCount > 0 ? "\(hiddenCount) more" : "")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: resize(to: rowsHeight + layout.rowHeight, ends: true)
                case .decrement: resize(to: rowsHeight - layout.rowHeight, ends: true)
                @unknown default: break
                }
            }
            .accessibilityIdentifier("toastty-waiting-cards-divider")
    }

    private var isHoveringDividerNow: Bool {
        #if os(macOS)
        isHoveringDivider || dragStart != nil
        #else
        dragStart != nil
        #endif
    }

    #if os(iOS)
    private var drag: some Gesture {
        DragGesture(minimumDistance: 2, coordinateSpace: .global)
            .onChanged { dragDivider(-$0.translation.height, ends: false) }
            .onEnded { dragDivider(-$0.translation.height, ends: true) }
    }
    #endif

    /// `distance` is how far the divider moved up since the drag started.
    private func dragDivider(_ distance: CGFloat, ends: Bool) {
        let start = dragStart ?? rowsHeight
        dragStart = ends ? nil : start
        resize(to: start + distance, ends: ends)
    }

    /// A drag while a card is open holds for that card alone.
    private func resize(to height: CGFloat, ends: Bool) {
        guard hasOneLine == false else { return }
        let height = layout.draggedHeight(height)
        if state.openID != nil {
            state.openHeight = height
        } else if ends {
            saveHeight(height)
            draggedHeight = nil
        } else {
            draggedHeight = height
        }
    }

    private func useAutomaticHeight() {
        if hasOneLine, let makeRoom { return makeRoom() }
        state.openHeight = nil
        draggedHeight = nil
        saveHeight(nil)
    }

    // MARK: The rows

    @ViewBuilder
    private func rows(_ layout: ToasttyWaitingCardRowsLayout) -> some View {
        if layout.showsSummary {
            summary(action: useAutomaticHeight) { summaryLabel(layout) }
        } else if let openIndex = state.rows.firstIndex(where: { $0.id == state.openID }) {
            openRows(openIndex, layout: layout)
        } else {
            ScrollView(.vertical) {
                VStack(spacing: 0) {
                    ForEach(state.rows) { row in
                        rowButton(row, height: layout.rowHeight)
                        if row.id != state.rows.last?.id {
                            rowSeparator
                        }
                    }
                }
            }
            .scrollIndicators(.never)
            .scrollBounceBehavior(.basedOnSize)
            // New rows join at the top; the others stay where they are.
            .defaultScrollAnchor(.bottom)
            .defaultScrollAnchor(UnitPoint(x: 0.5, y: layout.closedScrollShare), for: .initialOffset)
            .onScrollGeometryChange(for: ClosedRowsGeometry.self) { geometry in
                // On an iPhone, the scroll view reaches under the message field.
                ClosedRowsGeometry(
                    content: geometry.contentSize.height, container: geometry.containerSize.height,
                    visibleBottom: geometry.visibleRect.maxY - geometry.contentInsets.bottom
                )
            } action: { old, new in
                // The user's scroll, not a change of the rows or their height.
                guard old.content == new.content, old.container == new.container else { return }
                places.hiddenBelowClosedRows = max(0, new.content - new.visibleBottom)
            }
            .frame(height: layout.closedHeight)
            // SwiftUI loses the bottom while a scroll view gets lower. A new
            // one starts with the rows where they were.
            .id(layout.closedHeight)
        }
    }

    /// The rows while a card is open: only those above it scroll. The card's
    /// arrow and the rows below it have their place by their heights alone, so
    /// the arrow does not move when the card opens and closes, and no second
    /// click reaches one of the card's buttons.
    private func openRows(_ openIndex: Int, layout: ToasttyWaitingCardRowsLayout) -> some View {
        let open = state.rows[openIndex]
        let lines = layout.linesFromOpenRow
        return ToasttyCappedColumnLayout(maximumHeight: layout.limit, flexibleIndex: 0) {
            ScrollView(.vertical) {
                VStack(spacing: 0) {
                    ForEach(state.rows[..<openIndex]) { row in
                        rowButton(row, height: layout.rowHeight)
                        rowSeparator
                    }
                }
            }
            .scrollIndicators(.never)
            .scrollBounceBehavior(.basedOnSize)
            .defaultScrollAnchor(.bottom)
            VStack(spacing: 0) {
                VStack(spacing: 0) {
                    openCard(open, layout: layout)
                    rowButton(open, height: lines.first ?? layout.rowHeight)
                }
                .background(ConversationDesignTokens.raisedSurface)
                ForEach(Array(zip(state.rows[(openIndex + 1)...], lines.dropFirst())), id: \.0.id) { row, height in
                    if height > 0 {
                        rowSeparator
                        rowButton(row, height: height)
                    }
                }
            }
        }
    }

    private func rowButton(_ row: ToasttyWaitingCardRow, height: CGFloat) -> some View {
        ToasttyWaitingCardRowButton(
            row: row, isOpen: state.openID == row.id, showsQuestion: showsQuestions, height: height
        ) {
            toggle(row)
        }
        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(ToasttyWaitingRowPlaces.space)).maxY } action: {
            places.bottoms[row.id] = $0
        }
    }

    /// Opens the row's card above it, or closes it. The row stays where it is
    /// on screen, also in scrolled rows and above another open card: the rows
    /// below it that do not fit there stay out of view.
    private func toggle(_ row: ToasttyWaitingCardRow) {
        guard let index = state.rows.firstIndex(where: { $0.id == row.id }) else { return }
        if hasOneLine, let makeRoom {
            state.toggle(row.id, arrowMoves: true)
            return makeRoom()
        }
        let place = state.rows.count - 1 - index
        let fromBottom = places.bottoms[row.id].map { rowsHeight - $0 } ?? 0
        var opened = layout
        opened.openRow = place
        opened.hiddenBelow = max(0, opened.fullHeight(fromRow: place) - opened.rowHeight - fromBottom)
        // The closed rows start there again.
        if state.openID != row.id { places.hiddenBelowClosedRows = opened.hiddenBelow }
        state.toggle(
            row.id, hiddenBelow: opened.hiddenBelow,
            arrowMoves: abs(opened.heightFromOpenRow - opened.rowHeight - fromBottom) > 2
        )
    }

    private var rowSeparator: some View {
        Colors.rowBorder.frame(height: ToasttyWaitingCardRowsLayout.separator)
    }

    /// The rows at their smallest: how many cards wait, and their kinds. A
    /// click shows the rows.
    private func summary(
        action: @escaping @MainActor () -> Void, @ViewBuilder label: () -> some View
    ) -> some View {
        Button(action: action) {
            label().contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Self.title(count: state.rows.count { $0.isAnswered == false }))
        .accessibilityHint("Shows them")
        .accessibilityIdentifier("toastty-waiting-cards-summary")
    }

    private func summaryLabel(_ layout: ToasttyWaitingCardRowsLayout) -> some View {
        let count = state.rows.count { $0.isAnswered == false }
        return HStack(spacing: 4) {
            Text("\(count) \(count == 1 ? "waits" : "wait") for you")
                .conversationFont(CardMetrics.detailStyle, weight: .semibold)
                .foregroundStyle(ConversationDesignTokens.primaryText)
                .padding(.trailing, 6)
            ForEach(state.rows) { row in
                ToasttyWaitingCardBadge(row: row, size: 16)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, ToasttyWaitingCardMetrics.sidePadding)
        .frame(height: layout.rowHeight)
    }

    @ViewBuilder
    private func openCard(_ row: ToasttyWaitingCardRow, layout: ToasttyWaitingCardRowsLayout) -> some View {
        Group {
            switch row.content {
            case .card(let card):
                if let cards {
                    ToasttyMessageCardView(
                        card: card.card,
                        presentation: card.shownPresentation(isAnswered: row.ending != nil),
                        actions: cards.actions,
                        row: ToasttyOfferRow(
                            rowID: card.message.rowID, timestamp: card.message.timestamp, text: card.message.text
                        )
                    )
                    .environment(\.toasttyOpenedCard, ToasttyOpenedCard(
                        maximumHeight: layout.openCardLimit, ending: row.ending, showInChat: showInChatAction(card)
                    ))
                }
            case .request(let request):
                ToasttyCappedHeightLayout(maximum: layout.openCardLimit) {
                    ScrollView(.vertical) {
                        requestCard(request)
                    }
                }
            }
        }
        .allowsHitTesting(state.cardTakesClicks)
        .task(id: row.id) {
            try? await Task.sleep(for: .seconds(ToasttyWaitingCardRowsState.doubleClickTime))
            if Task.isCancelled == false { state.takeCardClicks() }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("toastty-waiting-card-open")
    }

    /// Show in chat closes the card here: it is whole at its own place.
    private func showInChatAction(_ card: ToasttyWaitingCardRow.Card) -> (@MainActor () -> Void)? {
        guard let show = showInChat(card.message, card.card.id) else { return nil }
        return { [state] in
            state.close()
            show()
        }
    }
}

enum ToasttyWaitingCardMetrics {
    #if os(macOS)
    static let rowHeight: CGFloat = 30
    #else
    static let rowHeight: CGFloat = 40
    #endif
    static let sidePadding: CGFloat = 16
}

private enum Colors {
    static let surface = Color(red: 25 / 255, green: 22 / 255, blue: 20 / 255)
    static let divider = Color(red: 31 / 255, green: 27 / 255, blue: 24 / 255)
    static let dividerBorder = Color(red: 47 / 255, green: 41 / 255, blue: 35 / 255)
    static let grip = Color(red: 90 / 255, green: 81 / 255, blue: 71 / 255)
    static let gripHover = Color(red: 161 / 255, green: 147 / 255, blue: 127 / 255)
    static let rowBorder = Color(red: 38 / 255, green: 33 / 255, blue: 29 / 255)
}

extension ToasttyWaitingCardRow.Card {
    /// What the opened card shows: an answered question takes no choice.
    func shownPresentation(isAnswered: Bool) -> ToasttyMessageCardPresentation {
        guard isAnswered, case .question(var question) = presentation else { return presentation }
        question.state = .open(canAnswer: false)
        return .question(question)
    }
}

extension ToasttyWaitingCardRow {
    /// The kind, as the card's band names it.
    var kindLabel: String {
        switch content {
        case .card(let card): card.presentation.waitingLook.label
        case .request: "Permission request"
        }
    }

    /// Names the row for automation.
    var identifier: String {
        switch content {
        case .card(let card): card.card.id
        case .request(let request): "request-\(request.taskID.uuidString)"
        }
    }
}

extension ToasttyMessageCardPresentation {
    /// The kind of a card that waits, as its band draws it.
    var waitingLook: (tone: ToasttyMessageCardTone, symbol: String, label: String) {
        switch self {
        case .review: (.review, "diamond", "Review")
        case .stopped: (.stopped, "exclamationmark", "Stopped")
        case .question: (.question, "questionmark", "Question")
        case .released, .note, .closed, .plain: (.done, "checkmark", "Card")
        }
    }
}

/// The badge of a row's kind, as its card shows it, or a check mark once the
/// card is answered.
private struct ToasttyWaitingCardBadge: View {
    let row: ToasttyWaitingCardRow
    let size: CGFloat
    @Environment(\.conversationTextScale) private var textScale

    var body: some View {
        Group {
            if row.isAnswered {
                Image(systemName: "checkmark")
                    .conversationFont(size: size * 0.6, weight: .bold)
                    .foregroundStyle(ToasttyMessageCardTone.done.color)
                    .frame(width: size * textScale, height: size * textScale)
            } else if let look = row.card?.presentation.waitingLook {
                Image(systemName: look.symbol)
                    .conversationFont(size: size / 2, weight: .bold)
                    .foregroundStyle(ConversationDesignTokens.inkOnAmber)
                    .frame(width: size * textScale, height: size * textScale)
                    .background(look.tone.color, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            } else {
                Image(systemName: "checkmark")
                    .conversationFont(size: size * 0.44, weight: .heavy)
                    .foregroundStyle(ConversationDesignTokens.amber)
                    .frame(width: size * textScale, height: size * textScale)
                    .overlay(Circle().inset(by: 0.75).stroke(ConversationDesignTokens.amber, lineWidth: 1.5))
            }
        }
        .accessibilityHidden(true)
    }
}

/// Shows one line in place of the rows. Both are always drawn: a view that
/// SwiftUI adds while an iPhone's keyboard moves is at its end place at once,
/// over the chat or behind the message field. One that was there moves along.
/// The line's button draws nothing, so it can come and go.
private struct ToasttyOneLineModifier<Line: View, LineButton: View>: ViewModifier {
    let isOneLine: Bool
    let height: CGFloat
    @ViewBuilder let line: Line
    @ViewBuilder let button: LineButton

    func body(content: Content) -> some View {
        content
            .allowsHitTesting(isOneLine == false)
            .accessibilityHidden(isOneLine)
            .frame(height: isOneLine ? height : nil, alignment: .bottom)
            .clipped()
            .overlay(alignment: .top) {
                line
                    .background(Colors.surface)
                    // SwiftUI does not draw a view with the opacity 0.
                    .opacity(isOneLine ? 1 : 0.001)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .overlay {
                if isOneLine { button }
            }
    }
}

/// One row, and the line that closes its card while the card is open: one
/// button, so that its arrow stays where it is.
private struct ToasttyWaitingCardRowButton: View {
    let row: ToasttyWaitingCardRow
    let isOpen: Bool
    let showsQuestion: Bool
    let height: CGFloat
    let toggle: () -> Void
    #if os(macOS)
    @State private var isHovering = false
    #endif

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 8) {
                if isOpen {
                    Spacer(minLength: 0)
                    detail("Close")
                } else {
                    ToasttyWaitingCardBadge(row: row, size: CardMetrics.badgeSize)
                    Text(row.title)
                        .conversationFont(CardMetrics.detailStyle, weight: .semibold)
                        .foregroundStyle(ConversationDesignTokens.primaryText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .layoutPriority(1)
                    if showsQuestion, let question = row.question {
                        Text(question.split(whereSeparator: \.isWhitespace).joined(separator: " "))
                            .conversationFont(CardMetrics.detailStyle)
                            .foregroundStyle(ConversationDesignTokens.mutedText)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Spacer(minLength: 0)
                    detail(row.detail)
                }
                Image(systemName: isOpen ? "chevron.down" : "chevron.right")
                    .conversationFont(size: 9, weight: .semibold)
                    .foregroundStyle(ConversationDesignTokens.mutedText)
                    .frame(width: 10)
                    .accessibilityHidden(true)
            }
            .padding(.leading, ToasttyWaitingCardMetrics.sidePadding)
            .padding(.trailing, 14)
            .frame(height: height)
            .frame(maxWidth: .infinity)
            .background(Color.white.opacity(backgroundOpacity))
            .overlay(alignment: .top) {
                if isOpen { ConversationDesignTokens.border.frame(height: 1) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        #if os(macOS)
        .onHover { isHovering = $0 }
        #endif
        .accessibilityLabel(isOpen ? "Close \(row.title)" : "\(row.kindLabel): \(row.title), \(row.detail)")
        .accessibilityHint(isOpen ? "Closes the card" : "Opens the card")
        .accessibilityIdentifier("toastty-waiting-row-\(row.identifier)")
    }

    private func detail(_ text: String) -> some View {
        Text(text)
            .conversationFont(CardMetrics.detailStyle)
            .foregroundStyle(ConversationDesignTokens.secondaryText)
            .lineLimit(1)
            .fixedSize()
    }

    private var backgroundOpacity: Double {
        #if os(macOS)
        isHovering && isOpen == false ? 0.045 : 0
        #else
        0
        #endif
    }
}

// MARK: - A card that opened from its row

/// Set on a card that its row opened: the card fills the rows' width, its
/// text scrolls between its band and its buttons, and its buttons show the
/// way back to the chat.
struct ToasttyOpenedCard {
    var maximumHeight: CGFloat
    /// What ended the card's ask: it stands in place of the buttons.
    var ending: String?
    var showInChat: (@MainActor () -> Void)?
}

extension EnvironmentValues {
    /// `nil`, the default, draws a card as the chat does.
    @Entry var toasttyOpenedCard: ToasttyOpenedCard?
}

/// What became of the card, in place of its buttons, until its row goes.
struct ToasttyAnsweredCardBadge: View {
    let text: String

    var body: some View {
        Label(text, systemImage: "checkmark")
            .labelStyle(.titleAndIcon)
            .conversationFont(CardMetrics.detailStyle, weight: .semibold)
            .foregroundStyle(Color(red: 155 / 255, green: 211 / 255, blue: 157 / 255))
            .lineLimit(1)
            .padding(.horizontal, 12)
            .frame(minHeight: CardMetrics.buttonHeight)
            .background(
                ToasttyMessageCardTone.done.color.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
    }
}

/// Closes the opened card and scrolls the chat to it.
struct ToasttyShowCardInChatButton: View {
    let cardID: String
    let action: @MainActor () -> Void

    var body: some View {
        Button(action: action) {
            Text("Show in chat")
                .conversationFont(CardMetrics.detailStyle)
                .foregroundStyle(ConversationDesignTokens.secondaryText)
                .fixedSize()
                .frame(minHeight: CardMetrics.buttonHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("toastty-card-\(cardID)-show-in-chat")
    }
}

/// Where the rows are on screen. A click on a row reads it, and the closed rows
/// when they are drawn anew; no change of it draws anything.
@MainActor
final class ToasttyWaitingRowPlaces {
    nonisolated static let space = "toastty-waiting-rows"
    /// Where each row ends.
    var bottoms: [ToasttyWaitingCardRow.ID: CGFloat] = [:]
    /// What the user scrolled out of view below the closed rows.
    var hiddenBelowClosedRows: CGFloat = 0
}

private struct ClosedRowsGeometry: Equatable {
    var content: CGFloat
    var container: CGFloat
    var visibleBottom: CGFloat
}

/// A view as high as it wants to be, up to a maximum: a scroll view that
/// needs no scroll while its content fits.
struct ToasttyCappedHeightLayout: Layout {
    let maximum: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let subview = subviews.first else { return .zero }
        let ideal = subview.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        return CGSize(width: proposal.width ?? ideal.width, height: min(ideal.height, maximum))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

/// Views in one column, up to a maximum height: the flexible one, a scroll
/// view, gets what the others leave of it.
struct ToasttyCappedColumnLayout: Layout {
    let maximumHeight: CGFloat
    let flexibleIndex: Int

    private func heights(width: CGFloat?, subviews: Subviews) -> [CGFloat] {
        var heights = subviews.map { $0.sizeThatFits(ProposedViewSize(width: width, height: nil)).height }
        guard heights.indices.contains(flexibleIndex) else { return heights }
        let others = heights.reduce(0, +) - heights[flexibleIndex]
        heights[flexibleIndex] = min(heights[flexibleIndex], max(0, maximumHeight - others))
        return heights
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        CGSize(
            width: proposal.width ?? subviews.map { $0.sizeThatFits(.unspecified).width }.max() ?? 0,
            height: heights(width: proposal.width, subviews: subviews).reduce(0, +)
        )
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for (subview, height) in zip(subviews, heights(width: bounds.width, subviews: subviews)) {
            subview.place(
                at: CGPoint(x: bounds.minX, y: y), proposal: ProposedViewSize(width: bounds.width, height: height)
            )
            y += height
        }
    }
}
