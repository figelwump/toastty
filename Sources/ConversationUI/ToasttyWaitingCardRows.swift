import Foundation
import Observation
import RemoteProtocol

// MARK: - The messages with cards

/// One of the coordinator's messages with cards, from the whole
/// conversation. The chat lists every card that waits, also one in a
/// message that the transcript has not loaded.
public struct ToasttyCardMessage: Equatable, Sendable, Identifiable {
    public let rowID: ToasttyTranscriptRowID
    public let timestamp: Date
    /// The whole message, for Reply on a card.
    public let text: String
    /// The cards of the message's blocks, in order.
    public let cards: [CoordinatorMessageCard]
    /// The cards that the user replied to (`ToasttyCardReplies`), by ID:
    /// their rows do not wait any more, until the coordinator sends a new
    /// card for the same task and kind.
    public var repliedCardIDs: Set<String> = []

    public var id: ToasttyTranscriptRowID { rowID }

    /// `nil` for an event that is no agent's message with a valid block of
    /// cards. It parses the message.
    @MainActor
    public init?(event: ConversationEvent, projectionRunID: RemoteProjectionRunID, projectionGeneration: UInt64) {
        guard case .assistantMessage(let payload) = event.payload else { return nil }
        self.init(
            rowID: ToasttyTranscriptRowID(
                projectionRunID: projectionRunID.rawValue,
                projectionGeneration: projectionGeneration,
                conversationID: event.conversationID.rawValue,
                sequence: event.sequence
            ),
            timestamp: event.timestamp,
            text: payload.text
        )
    }

    /// An agent's message, or `nil` for one without a valid block of cards.
    /// It parses the message. `repliedCardIDs` are the cards that the Mac
    /// says the user replied to.
    @MainActor
    public init?(rowID: ToasttyTranscriptRowID, timestamp: Date, text: String, repliedCardIDs: Set<String> = []) {
        guard text.contains(CoordinatorMessageCardGroup.fenceMarker) else { return nil }
        self.init(rowID: rowID, timestamp: timestamp, text: text, blocks: ToasttyMarkdownParser.cachedBlocks(text))
        self.repliedCardIDs = repliedCardIDs
    }

    /// The message from its parsed blocks, for a reader off the main actor.
    init?(rowID: ToasttyTranscriptRowID, timestamp: Date, text: String, blocks: [ToasttyMarkdownBlock]) {
        let cards = blocks.flatMap { block -> [CoordinatorMessageCard] in
            if case .cards(let group) = block.style { return group.cards }
            return []
        }
        guard cards.isEmpty == false else { return nil }
        self.rowID = rowID
        self.timestamp = timestamp
        self.text = text
        self.cards = cards
    }

    /// `listed` and `loaded` as one list, oldest first: the host's list of
    /// the conversation's messages with cards, and those in the messages that
    /// the transcript has. The transcript can have a message before the list
    /// does.
    /// A message in both keeps the cards that the list says got a reply: the
    /// Mac reads the whole conversation and the messages that wait.
    public static func merging(listed: [Self], loaded: [Self]) -> [Self] {
        guard listed.isEmpty == false else { return loaded }
        let listedReplies = Dictionary(listed.map { ($0.rowID, $0.repliedCardIDs) }, uniquingKeysWith: { $0.union($1) })
        let loaded = loaded.map { message in
            var message = message
            message.repliedCardIDs.formUnion(listedReplies[message.rowID] ?? [])
            return message
        }
        let loadedIDs = Set(loaded.map(\.rowID))
        return (listed.filter { loadedIDs.contains($0.rowID) == false } + loaded)
            .sorted { $0.timestamp < $1.timestamp }
    }

    /// The cards that can ask the user for something: a review, a stop or a
    /// question.
    public var askingCards: [CoordinatorMessageCard] {
        cards.filter { $0.kind.map(Self.asks) ?? false }
    }

    /// The tasks of the cards that can ask the user for something, for a
    /// host that gives only those tasks.
    public var askingTaskIDs: [UUID] {
        askingCards.map(\.taskID)
    }

    static func asks(_ kind: CoordinatorMessageCard.Kind) -> Bool {
        switch kind {
        case .review, .stopped, .question: true
        case .released, .note: false
        }
    }
}

/// Asks the transcript to scroll to one of the coordinator's cards. Each
/// request has its own ID, so the same card can be asked for again.
public struct ToasttyCardReveal: Equatable, Sendable {
    public var id: UInt64
    public var rowID: ToasttyTranscriptRowID
    public var cardID: String

    public init(id: UInt64, rowID: ToasttyTranscriptRowID, cardID: String) {
        self.id = id
        self.rowID = rowID
        self.cardID = cardID
    }
}

// MARK: - A row

/// Something that waits for the user and that the host answers itself, as a
/// row among the coordinator's cards: a task's permission request on the Mac.
/// The host draws its card.
public struct ToasttyWaitingRequest: Equatable, Sendable, Identifiable {
    /// Names this question: the task's next one is another row.
    public var id: UUID
    public var taskID: UUID
    public var title: String
    /// The request's state in a few words.
    public var detail: String
    public var askedAt: Date
    /// The user answered, and the answer has not reached the task yet.
    public var isAnswered: Bool

    public init(id: UUID, taskID: UUID, title: String, detail: String, askedAt: Date, isAnswered: Bool = false) {
        self.id = id
        self.taskID = taskID
        self.title = title
        self.detail = detail
        self.askedAt = askedAt
        self.isAnswered = isAnswered
    }
}

/// A card or a request that waits for the user, as one row above the message
/// field. Cards of one task and one kind are one row: they show the same
/// state.
struct ToasttyWaitingCardRow: Equatable, Identifiable {
    struct ID: Hashable {
        var taskID: UUID
        var kind: String
        /// The question that a question card or a request asks. After its
        /// answer, the task's next question is another row, so that no
        /// second click answers it.
        var questionID: UUID?
    }

    /// One of the coordinator's cards.
    struct Card: Equatable {
        /// The newest of the task's cards of this kind: its text is the
        /// coordinator's latest.
        var card: CoordinatorMessageCard
        /// The message with the card.
        var message: ToasttyCardMessage
        /// What the card shows while it waits.
        var presentation: ToasttyMessageCardPresentation
    }

    enum Content: Equatable {
        case card(Card)
        case request(ToasttyWaitingRequest)
    }

    var content: Content
    /// Since when it waits: the first card's message, or the request.
    var since: Date
    /// What ended the ask, such as "PR #506 merged". The row keeps its place
    /// until the pointer leaves the rows.
    var ending: String?

    init(_ card: Card) {
        content = .card(card)
        since = card.message.timestamp
    }

    init(_ request: ToasttyWaitingRequest) {
        content = .request(request)
        since = request.askedAt
    }

    var id: ID {
        switch content {
        case .card(let card):
            ID(taskID: card.card.taskID, kind: card.card.kindName, questionID: card.card.question?.requestID)
        case .request(let request):
            ID(taskID: request.taskID, kind: "request", questionID: request.id)
        }
    }

    var card: Card? {
        if case .card(let card) = content { return card }
        return nil
    }

    /// The row asks nothing more of the user.
    var isAnswered: Bool {
        if case .request(let request) = content, request.isAnswered { return true }
        return ending != nil
    }

    var title: String {
        switch content {
        case .card(let card): ConversationLinkChip.taskTitle(card.presentation.waitingTask?.title ?? "")
        case .request(let request): ConversationLinkChip.taskTitle(request.title)
        }
    }

    /// The card's state in a few words, at the end of the row.
    var detail: String {
        // An answer in the user's own choice of words can be long.
        if let ending { return ending.count > 32 ? ending.prefix(31) + "…" : ending }
        switch content {
        case .request(let request):
            return request.detail
        case .card(let card):
            switch card.presentation {
            case .review(let review):
                return review.mergingTitle ?? review.pullRequest.map { "PR #\($0.number)" } ?? "No PR"
            case .stopped(let stopped):
                return stopped.reason
            case .question(let question):
                return Self.choices(of: question.content)
            case .released, .note, .closed, .plain:
                return ""
            }
        }
    }

    /// The task's own question, in the room that a wide row has.
    var question: String? {
        guard ending == nil, case .question(let question)? = card?.presentation else { return nil }
        return question.taskQuestion
    }

    /// What the user chooses from: "A B C", "Yes or No", "3 choices", or
    /// "2 questions". "Your words" for a question without choices.
    static func choices(of content: CoordinatorQuestionCardContent) -> String {
        if content.takesOwnWords { return "Your words" }
        guard content.questions.count == 1, let question = content.questions.first else {
            return "\(content.questions.count) questions"
        }
        let keys = question.keyedChoices.compactMap(\.key)
        if keys.isEmpty == false { return keys.joined(separator: " ") }
        return question.isSmall ? question.choices.joined(separator: " or ") : "\(question.choices.count) choices"
    }

    /// `cards` and `requests` in one list, oldest first. A task's request is
    /// directly after its review, so the request's row is above the review's.
    static func merging(_ cards: [Self], _ requests: [ToasttyWaitingRequest]) -> [Self] {
        var rows = cards
        for request in requests.sorted(by: { $0.askedAt < $1.askedAt }) {
            let row = Self(request)
            let review = rows.lastIndex { other in
                guard other.id.taskID == request.taskID, case .review? = other.card?.presentation else { return false }
                return true
            }
            let place = review.map { $0 + 1 } ?? rows.firstIndex { $0.since > row.since } ?? rows.endIndex
            rows.insert(row, at: place)
        }
        return rows
    }
}

extension ToasttyMessageCardPresentation {
    /// The task of a card that can wait for the user.
    var waitingTask: RemoteTaskSummary? {
        switch self {
        case .review(let review): review.task
        case .stopped(let stopped): stopped.task
        case .question(let question): question.task
        case .released, .note, .closed, .plain: nil
        }
    }
}

extension ToasttyMessageCards {
    /// The cards in `messages` that still ask the user for something, as
    /// their tasks' records are now, oldest first. A card that the
    /// coordinator repeats keeps the place of the first one.
    func waitingRows(in messages: [ToasttyCardMessage]) -> [ToasttyWaitingCardRow] {
        WaitingCardIndex(messages).rows(for: self).waiting
    }

    /// The rows of `messages` whose newest card got a reply: they wait no
    /// more, and say "Replied" until they go.
    func repliedRowIDs(in messages: [ToasttyCardMessage]) -> Set<ToasttyWaitingCardRow.ID> {
        WaitingCardIndex(messages).rows(for: self).replied
    }

    /// The words that end a row whose card got a reply.
    public static let repliedEnding = "Replied"

    /// What ended the ask of a card that waited, from its task's record now:
    /// such as "PR #506 merged", or "Merging PR #506…" while a merge that
    /// the user started runs. `nil` when the record does not say, as when
    /// the conversation with the card is gone.
    func ending(of card: ToasttyWaitingCardRow.Card) -> String? {
        switch ToasttyMessageCardPresentation.make(card.card, task: tasks[card.card.taskID], canActOnTasks: canActOnTasks) {
        case .closed(let closed): closed.text
        case .question(let question) where question.isOpen == false: question.closedText
        case .review(let review): Self.mergingTitle(for: review.task)
        case .stopped, .question, .released, .note, .plain: nil
        }
    }
}

/// A waiting row belongs to one task. A change to that task can change
/// which of its cards wait, but cannot affect another task's rows. Keep
/// the original positions so repeated asks and replies retain their order
/// even when timestamps match or the clock moves backwards.
private final class WaitingCardIndex {
    typealias Rows = (waiting: [ToasttyWaitingCardRow], replied: Set<ToasttyWaitingCardRow.ID>)
    private struct Source {
        let position: Int
        let message: Int
        let card: Int
    }
    private struct Match {
        let position: Int
        var row: ToasttyWaitingCardRow
        let replied: Bool
    }

    let messages: [ToasttyCardMessage]
    private var sources: [UUID: [Source]] = [:]
    private var matches: [UUID: [Match]] = [:]
    private var previous: (tasks: [UUID: RemoteTaskSummary], canAct: Bool, rows: Rows)?

    init(_ messages: [ToasttyCardMessage]) {
        self.messages = messages
        var position = 0
        for (i, message) in messages.enumerated() {
            for (j, card) in message.cards.enumerated() {
                sources[card.taskID, default: []].append(Source(position: position, message: i, card: j))
                position += 1
            }
        }
    }

    func rows(for cards: ToasttyMessageCards) -> Rows {
        let sameActions = previous?.canAct == cards.canActOnTasks
        if let previous, sameActions, previous.tasks == cards.tasks { return previous.rows }
        for (id, history) in sources {
            let task = cards.tasks[id]
            if sameActions, previous?.tasks[id] == task { continue }
            matches[id] = task.map { rows(in: history, task: $0, canAct: cards.canActOnTasks) }
        }
        let all = matches.values.joined()
        let waiting = all.filter { !$0.replied }.sorted { $0.position < $1.position }.map(\.row)
        let replied = Set(all.compactMap { $0.replied ? $0.row.id : nil })
        previous = (cards.tasks, cards.canActOnTasks, (waiting, replied))
        return (waiting, replied)
    }

    private func rows(in history: [Source], task: RemoteTaskSummary, canAct: Bool) -> [Match] {
        var latest: [ToasttyWaitingCardRow.ID: Match] = [:]
        for source in history {
            let message = messages[source.message]
            let card = message.cards[source.card]
            let presentation = ToasttyMessageCardPresentation.make(card, task: task, canActOnTasks: canAct)
            guard presentation.isWaiting else { continue }
            let row = ToasttyWaitingCardRow(.init(card: card, message: message, presentation: presentation))
            // A repeat keeps the first ask's place. After a reply it starts a new ask.
            let earlier = latest[row.id].flatMap { $0.replied ? nil : $0 }
            var match = Match(position: earlier?.position ?? source.position, row: row,
                              replied: message.repliedCardIDs.contains(card.id))
            if let earlier { match.row.since = earlier.row.since }
            latest[row.id] = match
        }
        return Array(latest.values)
    }
}

// MARK: - The rows

/// The rows above the message field, from the top: which cards wait, which
/// one is open, and the answered cards that keep their place. A host keeps
/// one for each place that shows the chat.
///
/// Nothing moves under the pointer: while the pointer is over the rows, or a
/// card is open, a new card joins at the top, and an answered one stays.
@MainActor @Observable
public final class ToasttyWaitingCardRowsState {
    private(set) var rows: [ToasttyWaitingCardRow] = []
    private(set) var openID: ToasttyWaitingCardRow.ID?
    /// How high the user made the rows while this card is open.
    var openHeight: CGFloat?
    /// How much of the rows is out of view below while a card is open: so much
    /// that its arrow stayed under the pointer, also when all rows would fit.
    private(set) var hiddenBelow: CGFloat = 0
    /// The open card takes clicks. It takes none for a moment when its arrow
    /// could not stay under the pointer, as when the user goes from an open
    /// card to a row above it: the second click of a double-click must not
    /// reach one of its buttons.
    private(set) var cardTakesClicks = true
    private(set) var isPointerInside = false
    /// When the answered rows go, or `nil` while none does.
    private(set) var dropsAnsweredAt: Date?
    @ObservationIgnored private var waiting: [ToasttyWaitingCardRow] = []
    @ObservationIgnored private var lastEndingAt: Date?
    @ObservationIgnored private var pointerLeftAt: Date?

    /// How long an answered row stays at least, so that the user reads what
    /// became of the card.
    static let answeredTime: TimeInterval = 1.3
    /// How long an opened card takes no clicks after its arrow moved away.
    static let doubleClickTime: TimeInterval = 0.6
    /// How long the rows stay after the pointer left them.
    static let pointerLeaveTime: TimeInterval = 0.15

    public init() {}

    // The chat also draws on keystrokes, scrolls and unrelated task
    // updates. Keep one projection of the conversation's cards. Requests
    // and the endings of rows under the pointer still update separately.
    @ObservationIgnored private var history = WaitingCardIndex([])

    func cardRows(
        in messages: [ToasttyCardMessage], cards: ToasttyMessageCards
    ) -> (waiting: [ToasttyWaitingCardRow], replied: Set<ToasttyWaitingCardRow.ID>) {
        if history.messages != messages { history = WaitingCardIndex(messages) }
        return history.rows(for: cards)
    }

    /// Rows still shown, including answered cards that have not gone yet.
    public var rowCount: Int { rows.count }

    /// The tasks of the rows. The host gives their records, also when a task
    /// finishes: an answered row says what became of it.
    public var taskIDs: Set<UUID> { Set(rows.map(\.id.taskID)) }

    /// `waiting` is the cards that wait, oldest first. `ending` says what
    /// ended the ask of one that does not wait any more.
    func update(
        waiting: [ToasttyWaitingCardRow], ending: (ToasttyWaitingCardRow) -> String?, now: Date = Date()
    ) {
        self.waiting = waiting
        let newestFirst = Array(waiting.reversed())
        let current = Dictionary(uniqueKeysWithValues: waiting.map { ($0.id, $0) })
        var kept: [ToasttyWaitingCardRow] = []
        for row in rows {
            if let current = current[row.id] {
                kept.append(current)
            } else if let ending = ending(row) {
                var row = row
                if row.ending == nil { lastEndingAt = now }
                row.ending = ending
                kept.append(row)
            }
        }
        let keptIDs = Set(kept.map(\.id))
        rows = newestFirst.filter { keptIDs.contains($0.id) == false } + kept
        settle(now: now)
    }

    /// `hiddenBelow` is what must be out of view below for the opened card's
    /// arrow to stay where it is, and `arrowMoves` that it cannot stay there.
    func toggle(
        _ id: ToasttyWaitingCardRow.ID, hiddenBelow: CGFloat = 0, arrowMoves: Bool = false, now: Date = Date()
    ) {
        openID = openID == id ? nil : id
        if openID != nil { self.hiddenBelow = hiddenBelow }
        cardTakesClicks = openID == nil || arrowMoves == false
        openHeight = nil
        settle(now: now)
    }

    func takeCardClicks() {
        if cardTakesClicks == false { cardTakesClicks = true }
    }

    func close(now: Date = Date()) {
        openID = nil
        openHeight = nil
        settle(now: now)
    }

    func pointerMoved(inside: Bool, now: Date = Date()) {
        guard isPointerInside != inside else { return }
        isPointerInside = inside
        if inside == false { pointerLeftAt = now }
        settle(now: now)
    }

    /// Removes the answered rows once their time is over. An open answered
    /// card closes with its row.
    func dropAnswered(now: Date = Date()) {
        guard let dropsAnsweredAt, now >= dropsAnsweredAt else { return }
        rows.removeAll { $0.ending != nil }
        settle(now: now)
    }

    private func settle(now: Date) {
        if let openID, rows.contains(where: { $0.id == openID }) == false {
            self.openID = nil
            openHeight = nil
        }
        let hasAnswered = rows.contains { $0.ending != nil }
        let drop: Date? = if hasAnswered, isPointerInside == false {
            max(
                (lastEndingAt ?? now).addingTimeInterval(Self.answeredTime),
                (pointerLeftAt ?? .distantPast).addingTimeInterval(Self.pointerLeaveTime)
            )
        } else {
            nil
        }
        if dropsAnsweredAt != drop { dropsAnsweredAt = drop }
        // The order of the chat, newest first, once no row may move.
        guard hasAnswered == false, isPointerInside == false, openID == nil else { return }
        let settled = Array(waiting.reversed())
        if rows != settled { rows = settled }
    }
}

// MARK: - The height

/// How high the rows are. All lengths are in points.
struct ToasttyWaitingCardRowsLayout: Equatable {
    /// The height that the transcript and the rows share.
    var chatHeight: CGFloat
    var rowHeight: CGFloat
    var rowCount: Int
    /// The place of the open card's row from the bottom, 0 for the lowest.
    var openRow: Int?
    /// The height that the user gave the closed rows, or `nil` for automatic.
    var savedHeight: CGFloat?
    /// The height that the user gave the rows while this card is open.
    var openHeight: CGFloat?
    /// What is out of view below the rows.
    var hiddenBelow: CGFloat = 0

    static let separator: CGFloat = 1
    static let dividerHeight: CGFloat = 12
    static let automaticShare: CGFloat = 0.3
    static let openShare: CGFloat = 0.8
    static let maximumDraggedShare: CGFloat = 0.75
    /// An open card has at least this much room, with its buttons, while the
    /// chat has it.
    static let minimumCardHeight: CGFloat = 170
    /// A card has this much also in the lowest chat: then rows below it give
    /// way.
    static let smallestCardHeight: CGFloat = 120

    private var rowStep: CGFloat { rowHeight + Self.separator }

    /// The most that the rows may take.
    var limit: CGFloat {
        if openRow != nil { return clamped(openHeight ?? chatHeight * Self.openShare, to: Self.openShare) }
        return clamped(savedHeight ?? chatHeight * Self.automaticShare, to: Self.maximumDraggedShare)
    }

    /// The user made the rows one line high: it says how many cards wait.
    var showsSummary: Bool {
        openRow == nil && savedHeight != nil && limit < rowStep * 1.5 && rowCount > 1
    }

    /// What the closed rows need.
    private var closedNeed: CGFloat { CGFloat(rowCount) * rowStep - Self.separator }

    /// How high the closed rows are: all of them, or as many whole rows as
    /// fit.
    var closedHeight: CGFloat {
        if showsSummary { return rowHeight }
        guard closedNeed > limit else { return closedNeed }
        return max(rowHeight, (limit / rowStep).rounded() * rowStep)
    }

    /// The closed rows that need a scroll, for "2 more" on the divider.
    var hiddenCount: Int {
        guard openRow == nil, showsSummary == false else { return 0 }
        return max(0, Int(((closedNeed - closedHeight) / rowStep).rounded()))
    }

    /// The height of a row and the rows below it, all in view. `row` is its
    /// place from the bottom.
    func fullHeight(fromRow row: Int) -> CGFloat {
        CGFloat(row) * rowStep + rowHeight
    }

    /// What is out of view below while a card is open: what was when it
    /// opened, or more when the chat became too low for the card.
    private var hiddenBelowOpenRow: CGFloat {
        guard let openRow else { return 0 }
        let room = chatHeight - Self.dividerHeight - Self.smallestCardHeight
        return max(hiddenBelow, fullHeight(fromRow: openRow) - max(rowHeight, room))
    }

    /// The visible heights of the open card's own line, which closes it, and of
    /// the rows below it, from the top. The line is where its row was.
    var linesFromOpenRow: [CGFloat] {
        guard let openRow else { return [] }
        var hidden = hiddenBelowOpenRow
        var heights: [CGFloat] = []
        for _ in 0 ... openRow {
            heights.append(max(0, rowHeight - hidden))
            hidden = max(0, hidden - rowStep)
        }
        return heights.reversed()
    }

    /// The height from the open card's own line down to the bottom.
    var heightFromOpenRow: CGFloat {
        guard let openRow else { return 0 }
        return max(0, fullHeight(fromRow: openRow) - hiddenBelowOpenRow)
    }

    /// The most that the open card may take above its own line.
    var openCardLimit: CGFloat {
        max(limit - heightFromOpenRow, min(Self.minimumCardHeight, chatHeight - Self.dividerHeight - heightFromOpenRow))
    }

    /// Where the closed rows start in their scroll view, as a share of what
    /// they can scroll: 1 at the bottom. They start where they were.
    var closedScrollShare: CGFloat {
        let hidden = closedNeed - closedHeight
        return hidden > 0 ? max(0, 1 - hiddenBelow / hidden) : 1
    }

    /// A height that the user drags to.
    func draggedHeight(_ height: CGFloat) -> CGFloat {
        clamped(height, to: Self.maximumDraggedShare)
    }

    private func clamped(_ height: CGFloat, to share: CGFloat) -> CGFloat {
        max(rowHeight, min(chatHeight * share, height))
    }
}
