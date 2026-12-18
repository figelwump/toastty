import Foundation
import RemoteProtocol

public struct ToasttyTranscriptRowID: Hashable, Sendable {
    public let projectionRunID: UUID
    public let projectionGeneration: UInt64
    public let conversationID: UUID
    public let sequence: UInt64

    public init(projectionRunID: UUID, projectionGeneration: UInt64, conversationID: UUID, sequence: UInt64) {
        self.projectionRunID = projectionRunID
        self.projectionGeneration = projectionGeneration
        self.conversationID = conversationID
        self.sequence = sequence
    }

    public var accessibilitySuffix: String { String(sequence) }
}

public struct ToasttyTranscriptRow: Identifiable, Equatable, Sendable {
    public enum Content: Equatable, Sendable {
        /// `quote` is the agent's message that this message answers.
        /// `attachments` are the local files sent with the message, which
        /// the bubble shows apart from `text`: an image as a thumbnail.
        case userMessage(
            text: String,
            origin: ConversationMessageOrigin,
            deliveryMode: RemoteMessageDeliveryMode? = nil,
            quote: ToasttyMessageQuote? = nil,
            attachments: [URL] = []
        )
        /// A message the host typed for the agent. It starts a turn as a
        /// user message does.
        case hostMessage(ToasttyHostMessagePresentation)
        case assistantMessage(text: String, phase: ConversationAssistantMessagePhase)
        case toolStarted(callID: String, name: String, detail: String?)
        case toolFinished(callID: String, name: String, outcome: ConversationToolOutcome, detail: String?)
        case interaction(ToasttyInteractionPresentation)
        case interactionResolved(interactionID: RemotePendingInteraction.ID, resolution: RemotePendingInteraction.State)
        case subagentSummary(name: String, phase: ConversationSubagentPhase, detail: String?)
        case sessionBindingChanged(reason: ConversationBindingChangeReason)
    }

    public let id: ToasttyTranscriptRowID
    public let timestamp: Date
    public let provider: AgentKind
    public let content: Content
    /// The transcript event of the row (`ConversationEvent.eventID`): the
    /// same for this row on the Mac and on every device that reads the
    /// conversation. `nil` for a row that no event made.
    public let eventID: String?

    public init(
        id: ToasttyTranscriptRowID,
        timestamp: Date,
        provider: AgentKind,
        content: Content,
        eventID: String? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.provider = provider
        self.content = content
        self.eventID = eventID
    }

    /// The row is a message to the agent, which starts a turn.
    var startsTurn: Bool {
        switch content {
        case .userMessage, .hostMessage: true
        default: false
        }
    }
}

public struct ToasttyInteractionPresentation: Equatable, Sendable {
    public var interaction: RemotePendingInteraction
    public var responseClosedReason: RemoteQuestionAnswerRejectionReason?
    /// Who gave `interaction.answers`, when the host's resolution says so.
    public var answeredBy: RemoteInteractionAnswerer?
    /// A newer request with the same interaction ID replaced this one. The
    /// host's answer state for that ID belongs to the newer request, so
    /// this card shows none of it.
    public var isReplaced: Bool

    public init(
        interaction: RemotePendingInteraction,
        responseClosedReason: RemoteQuestionAnswerRejectionReason? = nil,
        answeredBy: RemoteInteractionAnswerer? = nil,
        isReplaced: Bool = false
    ) {
        self.interaction = interaction
        self.responseClosedReason = responseClosedReason
        self.answeredBy = answeredBy
        self.isReplaced = isReplaced
    }
}

/// Identity of one rendered transcript block. Long assistant messages split
/// into several blocks sharing a row ID and counting up `chunkIndex`, so each
/// chunk is an independently laid-out `LazyVStack` cell with stable identity.
public struct ToasttyTranscriptBlockID: Hashable, Sendable {
    public let rowID: ToasttyTranscriptRowID
    public let chunkIndex: Int

    public init(rowID: ToasttyTranscriptRowID, chunkIndex: Int = 0) {
        self.rowID = rowID
        self.chunkIndex = chunkIndex
    }

    public var accessibilitySuffix: String {
        chunkIndex == 0
            ? rowID.accessibilitySuffix
            : "\(rowID.accessibilitySuffix)-c\(chunkIndex)"
    }
}

/// One slice of a chunked assistant message.
public struct ToasttyTranscriptMessageChunk: Equatable, Sendable {
    public let row: ToasttyTranscriptRow
    public let blocks: [ToasttyMarkdownBlock]
    public let index: Int
    public let isLast: Bool

    public var isFirst: Bool { index == 0 }
}

public final class ToasttyTranscriptBlock: Identifiable, Equatable, Sendable {
    public enum Content: Equatable, Sendable {
        case row(ToasttyTranscriptRow)
        case messageChunk(ToasttyTranscriptMessageChunk)
        case toolBatch([ToasttyTranscriptRow])
    }

    public let id: ToasttyTranscriptBlockID
    public let content: Content

    private init(id: ToasttyTranscriptBlockID, content: Content) {
        self.id = id
        self.content = content
    }

    public static func == (lhs: ToasttyTranscriptBlock, rhs: ToasttyTranscriptBlock) -> Bool {
        lhs === rhs || (lhs.id == rhs.id && lhs.content == rhs.content)
    }

    public static func group(_ rows: [ToasttyTranscriptRow]) -> [ToasttyTranscriptBlock] {
        group(rows, reusing: nil)
    }

    fileprivate static func group(
        _ rows: [ToasttyTranscriptRow], reusing previous: ToasttyPreparedTranscript?
    ) -> [ToasttyTranscriptBlock] {
        var blocks: [ToasttyTranscriptBlock] = []
        var toolRows: [ToasttyTranscriptRow] = []
        // A message's chunks depend only on its complete source row. Check
        // that once per new page, before scanning for tables or parsing long
        // Markdown. Tool batches and turns depend on their neighbors.
        let prior = Dictionary(grouping: previous?.blocks ?? [], by: \.id.rowID)

        func reuse(_ row: ToasttyTranscriptRow) -> Bool {
            guard let saved = prior[row.id], let first = saved.first else { return false }
            let source: ToasttyTranscriptRow
            switch first.content {
            case .row(let old): source = old
            case .messageChunk(let chunk): source = chunk.row
            case .toolBatch: return false
            }
            guard source == row else { return false }
            blocks.append(contentsOf: saved)
            return true
        }

        func flushTools() {
            guard let first = toolRows.first else { return }
            blocks.append(ToasttyTranscriptBlock(
                id: ToasttyTranscriptBlockID(rowID: first.id),
                content: .toolBatch(toolRows)
            ))
            toolRows.removeAll(keepingCapacity: true)
        }

        func appendChunked(_ row: ToasttyTranscriptRow, text: String) {
            // A short table can still be tall enough to need separate cells.
            // The parser decides whether a pipe belongs to an actual table.
            guard text.count > ToasttyMarkdownChunking.chunkThreshold || text.contains("|") else {
                blocks.append(ToasttyTranscriptBlock(
                    id: ToasttyTranscriptBlockID(rowID: row.id),
                    content: .row(row)
                ))
                return
            }
            let chunks = ToasttyMarkdownChunking.split(text)
            guard chunks.count > 1 else {
                blocks.append(ToasttyTranscriptBlock(
                    id: ToasttyTranscriptBlockID(rowID: row.id),
                    content: .row(row)
                ))
                return
            }
            for (index, chunk) in chunks.enumerated() {
                blocks.append(ToasttyTranscriptBlock(
                    id: ToasttyTranscriptBlockID(rowID: row.id, chunkIndex: index),
                    content: .messageChunk(ToasttyTranscriptMessageChunk(
                        row: row,
                        blocks: chunk.blocks,
                        index: index,
                        isLast: index == chunks.count - 1
                    ))
                ))
            }
        }

        for row in rows {
            switch row.content {
            case .toolStarted, .toolFinished:
                toolRows.append(row)
            case .assistantMessage(let text, _):
                flushTools()
                if !reuse(row) { appendChunked(row, text: text) }
            case .userMessage, .hostMessage:
                flushTools()
                if !reuse(row) {
                    blocks.append(ToasttyTranscriptBlock(id: ToasttyTranscriptBlockID(rowID: row.id), content: .row(row)))
                }
            default:
                flushTools()
                blocks.append(ToasttyTranscriptBlock(
                    id: ToasttyTranscriptBlockID(rowID: row.id),
                    content: .row(row)
                ))
            }
        }
        flushTools()
        return blocks
    }
}

/// One user turn: the user message anchor plus the work (tool batches,
/// commentary) between it and its first final response.
/// Interaction cards are never part of a turn's foldable work — they stay
/// visible so pending prompts cannot hide.
///
/// A host message that folds its turn (`ToasttyHostMessagePresentation.foldsTurn`)
/// makes every later block of the turn foldable, its responses too, and the
/// message's own line stands in for the work strip.
public struct ToasttyTranscriptTurn: Equatable, Sendable {
    public let id: ToasttyTranscriptRowID
    public let workBlockIDs: [ToasttyTranscriptBlockID]
    public let toolCallCount: Int
    public let noteCount: Int
    /// True once a final assistant message follows the work, which is what
    /// makes the work section foldable.
    public let hasResponse: Bool
    /// The anchor is a host message that folds the whole turn.
    public let foldsWholeTurn: Bool
    /// The anchor is a host message that shows as one line, such as a
    /// digest (`ToasttyHostMessagePresentation.isToasttyLine`). Where the running
    /// work folds, that line stands in for the work strip.
    public let anchorIsLine: Bool

    public init(
        id: ToasttyTranscriptRowID,
        workBlockIDs: [ToasttyTranscriptBlockID],
        toolCallCount: Int,
        noteCount: Int,
        hasResponse: Bool,
        foldsWholeTurn: Bool = false,
        anchorIsLine: Bool = false
    ) {
        self.id = id
        self.workBlockIDs = workBlockIDs
        self.toolCallCount = toolCallCount
        self.noteCount = noteCount
        self.hasResponse = hasResponse
        self.foldsWholeTurn = foldsWholeTurn
        self.anchorIsLine = anchorIsLine
    }

    /// The anchor's own line opens the turn's work, so the turn has no
    /// work strip: a turn that folds whole, and, where the running work
    /// folds, any turn that a host's line starts.
    func opensFromAnchorLine(foldsRunningWork: Bool) -> Bool {
        foldsWholeTurn || (foldsRunningWork && anchorIsLine)
    }

    /// Includes user turns before their first work block arrives, so the
    /// previous completed turn cannot be mistaken for the current one.
    public static func turns(for blocks: [ToasttyTranscriptBlock]) -> [ToasttyTranscriptTurn] {
        var turns: [ToasttyTranscriptTurn] = []
        var currentID: ToasttyTranscriptRowID?
        var workBlockIDs: [ToasttyTranscriptBlockID] = []
        var toolCallIDs: Set<String> = []
        var noteRowIDs: Set<ToasttyTranscriptRowID> = []
        var hasResponse = false
        var foldsWholeTurn = false
        var anchorIsLine = false

        func flushTurn() {
            guard let id = currentID else { return }
            turns.append(ToasttyTranscriptTurn(
                id: id,
                workBlockIDs: workBlockIDs,
                toolCallCount: toolCallIDs.count,
                noteCount: noteRowIDs.count,
                hasResponse: hasResponse,
                foldsWholeTurn: foldsWholeTurn,
                anchorIsLine: anchorIsLine
            ))
            currentID = nil
            workBlockIDs.removeAll(keepingCapacity: true)
            toolCallIDs.removeAll(keepingCapacity: true)
            noteRowIDs.removeAll(keepingCapacity: true)
            hasResponse = false
            foldsWholeTurn = false
            anchorIsLine = false
        }

        /// Whether the block belongs to the current turn's foldable work:
        /// before the turn's response, or anywhere in a turn that folds
        /// whole.
        var foldsAsWork: Bool {
            currentID != nil && (hasResponse == false || foldsWholeTurn)
        }

        for block in blocks {
            switch block.content {
            case .row(let row):
                switch row.content {
                case .userMessage:
                    flushTurn()
                    currentID = row.id
                case .hostMessage(let message):
                    flushTurn()
                    currentID = row.id
                    foldsWholeTurn = message.foldsTurn
                    anchorIsLine = message.isToasttyLine
                case .assistantMessage(_, let phase):
                    // Only explicit commentary folds as work. Codex transcripts
                    // deliver responses with an unknown phase, so anything not
                    // marked commentary must count as the turn's response or
                    // the turn never settles.
                    if phase == .commentary {
                        if foldsAsWork {
                            workBlockIDs.append(block.id)
                            noteRowIDs.insert(row.id)
                        }
                    } else if currentID != nil {
                        hasResponse = true
                        if foldsWholeTurn { workBlockIDs.append(block.id) }
                    }
                case .subagentSummary, .interactionResolved,
                     .sessionBindingChanged:
                    if foldsAsWork {
                        workBlockIDs.append(block.id)
                    }
                case .interaction, .toolStarted, .toolFinished:
                    break
                }
            case .messageChunk(let chunk):
                guard case .assistantMessage(_, let phase) = chunk.row.content else { break }
                if phase == .commentary {
                    if foldsAsWork {
                        workBlockIDs.append(block.id)
                        noteRowIDs.insert(chunk.row.id)
                    }
                } else if currentID != nil {
                    hasResponse = true
                    if foldsWholeTurn { workBlockIDs.append(block.id) }
                }
            case .toolBatch(let rows):
                if foldsAsWork {
                    workBlockIDs.append(block.id)
                    for row in rows {
                        switch row.content {
                        case .toolStarted(let callID, _, _), .toolFinished(let callID, _, _, _):
                            toolCallIDs.insert(callID)
                        default:
                            break
                        }
                    }
                }
            }
        }
        flushTurn()
        return turns
    }
}

/// Quiet wake turns in a row, which the coordinator's chat shows as one
/// line, "Toastty · 3 quiet checks · 1:40 – 2:01 PM", that opens into each
/// turn's own line.
///
/// A quiet turn folds whole under its digest's line
/// (`ToasttyTranscriptTurn.foldsWholeTurn`). Such turns join when nothing
/// shows between their lines: a message of the user, an answer that is not
/// quiet, a sender's line or a question card ends the row, so the chat
/// stays in time order and a closed row hides only what a closed line
/// hides. A quiet turn that shows a question card keeps its own line. The
/// turn that runs keeps its own line too, which shows that the agent works
/// (`excludingRunningTurn(_:)`).
public struct ToasttyQuietCheckRun: Equatable, Sendable {
    /// One quiet turn: its ID and when Toastty typed its digest.
    public struct Check: Equatable, Sendable {
        public let turnID: ToasttyTranscriptRowID
        public let time: Date
    }

    /// The turns, oldest first. At least two.
    public let checks: [Check]

    public var turnIDs: [ToasttyTranscriptRowID] { checks.map(\.turnID) }
    /// The first turn's ID, which names the row while no check joins it in
    /// front.
    public var id: ToasttyTranscriptRowID { checks[0].turnID }
    public var firstTime: Date { checks[0].time }
    public var lastTime: Date { checks[checks.count - 1].time }

    func contains(turnID: ToasttyTranscriptRowID) -> Bool {
        checks.contains { $0.turnID == turnID }
    }

    /// The rows in `blocks`, oldest first, without regard to which turn
    /// runs.
    static func runs(
        in blocks: [ToasttyTranscriptBlock],
        turns: [ToasttyTranscriptTurn]
    ) -> [ToasttyQuietCheckRun] {
        let quietTurns = Dictionary(
            turns.filter { $0.foldsWholeTurn && $0.anchorIsLine }.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let turnIDs = Set(turns.map(\.id))
        var runs: [ToasttyQuietCheckRun] = []
        // The row so far.
        var members: [Check] = []
        // The work of the row's last turn, which its line hides.
        var hiddenWork: Set<ToasttyTranscriptBlockID> = []

        func endRun() {
            if members.count >= 2 {
                runs.append(ToasttyQuietCheckRun(checks: members))
            }
            members.removeAll(keepingCapacity: true)
            hiddenWork.removeAll(keepingCapacity: true)
        }

        for block in blocks {
            // A turn's first block is its message's row.
            if case .row(let row) = block.content, turnIDs.contains(row.id) {
                guard let turn = quietTurns[row.id] else {
                    endRun()
                    continue
                }
                members.append(Check(turnID: row.id, time: row.timestamp))
                hiddenWork = Set(turn.workBlockIDs)
                continue
            }
            guard members.isEmpty == false, hiddenWork.contains(block.id) == false else { continue }
            // Something of the row's last turn shows besides its line, such
            // as a question card: the turn keeps its own line, after the row.
            members.removeLast()
            endRun()
        }
        endRun()
        return runs
    }

    /// `runs` with the turn that runs left out: the last turn, while it
    /// runs. It can end only the last row; a row that it leaves with one
    /// turn is no row.
    static func excludingRunningTurn(
        _ runningTurnID: ToasttyTranscriptRowID?,
        from runs: [ToasttyQuietCheckRun]
    ) -> [ToasttyQuietCheckRun] {
        guard let runningTurnID, let last = runs.last, last.checks.last?.turnID == runningTurnID else { return runs }
        var result = Array(runs.dropLast())
        let remaining = Array(last.checks.dropLast())
        if remaining.count >= 2 {
            result.append(ToasttyQuietCheckRun(checks: remaining))
        }
        return result
    }

    /// The row's times as the coordinator's chat shows them: "1:40 – 2:01 PM",
    /// in the format of a digest's line (`CoordinatorChatTranscript.timeText`).
    /// Checks on two days show only the two times, "11:40 PM – 7:05 AM", as
    /// each check's own line does.
    public func timeRangeText(
        locale: Locale = .autoupdatingCurrent,
        calendar: Calendar = .autoupdatingCurrent,
        timeZone: TimeZone = .autoupdatingCurrent
    ) -> String {
        var calendar = calendar
        calendar.timeZone = timeZone
        // Times out of order, such as after a clock change, still make a
        // range.
        let start = min(firstTime, lastTime)
        let end = max(firstTime, lastTime)
        if calendar.isDate(start, inSameDayAs: end) {
            let style = Date.IntervalFormatStyle(
                date: .omitted, time: .shortened, locale: locale, calendar: calendar, timeZone: timeZone
            )
            return (start..<end).formatted(style)
        }
        let style = Date.FormatStyle(
            date: .omitted, time: .shortened, locale: locale, calendar: calendar, timeZone: timeZone
        )
        return "\(start.formatted(style)) – \(end.formatted(style))"
    }
}

public enum ToasttyConversationPresentationPhase: Equatable, Sendable {
    case loading
    case live
    case resyncing
    case stale
    case failure(message: String)
}

public enum ToasttyTranscriptRevision: Equatable, Sendable {
    case initial
    case appended
    case prepended
    case rebuilt
    case metadataOnly
}

/// Prepared transcript content is immutable and shared by metadata-only updates.
public final class ToasttyPreparedTranscript: Equatable, Sendable {
    public let rows: [ToasttyTranscriptRow]
    public let blocks: [ToasttyTranscriptBlock]
    public let turns: [ToasttyTranscriptTurn]
    /// Each tool batch's calls, for a transcript that lists them
    /// (`ToasttyToolCallList`).
    let toolCallsByBlock: [ToasttyTranscriptBlockID: [ToasttyToolCall]]
    /// The rows of quiet checks, before the running turn is left out
    /// (`ToasttyConversationPresentationState.quietCheckRuns`).
    let quietCheckRuns: [ToasttyQuietCheckRun]
    private let cardBlockCache = ToasttyTranscriptCardBlock.Cache<[ToasttyTranscriptCardBlock]>()
    private let cardMessageCache = ToasttyTranscriptCardBlock.Cache<[ToasttyCardMessage]>()

    public init(rows: [ToasttyTranscriptRow], reusing previous: ToasttyPreparedTranscript? = nil) {
        self.rows = rows
        blocks = ToasttyTranscriptBlock.group(rows, reusing: previous)
        turns = ToasttyTranscriptTurn.turns(for: blocks)
        toolCallsByBlock = ToasttyToolCall.callsByBlock(blocks)
        quietCheckRuns = ToasttyQuietCheckRun.runs(in: blocks, turns: turns)
    }

    /// The blocks of the coordinator's cards in the agent's messages, in
    /// order. Read first by a chat that draws cards, then kept: a transcript
    /// that draws none never reads its messages for them.
    @MainActor
    var cardBlocks: [ToasttyTranscriptCardBlock] {
        cardBlockCache.value { ToasttyTranscriptCardBlock.blocks(in: blocks) }
    }

    /// The agent's messages with cards, in order, for the rows of cards that
    /// wait. Found once, as the card blocks are.
    @MainActor
    public var cardMessages: [ToasttyCardMessage] {
        cardMessageCache.value {
            rows.compactMap { row in
                guard case .assistantMessage(let text, _) = row.content else { return nil }
                return ToasttyCardMessage(rowID: row.id, timestamp: row.timestamp, text: text)
            }
        }
    }

    public static func == (lhs: ToasttyPreparedTranscript, rhs: ToasttyPreparedTranscript) -> Bool {
        // All remaining fields are derived from the rows, including the
        // attributed text of long messages.
        lhs === rhs || lhs.rows == rhs.rows
    }
}

/// One block of the coordinator's cards in an agent's message, and the
/// transcript block that draws it: the message's row, or the piece of a
/// long message that holds the block.
struct ToasttyTranscriptCardBlock: Equatable, Sendable {
    let blockID: ToasttyTranscriptBlockID
    let group: CoordinatorMessageCardGroup

    @MainActor
    static func blocks(in blocks: [ToasttyTranscriptBlock]) -> [Self] {
        var cardBlocks: [Self] = []
        for block in blocks {
            let markdownBlocks: [ToasttyMarkdownBlock]
            switch block.content {
            case .row(let row):
                guard case .assistantMessage(let text, _) = row.content,
                      text.contains(CoordinatorMessageCardGroup.fenceMarker) else { continue }
                markdownBlocks = ToasttyMarkdownParser.cachedBlocks(text)
            case .messageChunk(let chunk):
                markdownBlocks = chunk.blocks
            case .toolBatch:
                continue
            }
            for markdownBlock in markdownBlocks {
                if case .cards(let group) = markdownBlock.style {
                    cardBlocks.append(Self(blockID: block.id, group: group))
                }
            }
        }
        return cardBlocks
    }

    /// What one prepared transcript has of cards, found once.
    final class Cache<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Value?

        func value(_ make: () -> Value) -> Value {
            lock.lock()
            defer { lock.unlock() }
            if let stored { return stored }
            let value = make()
            stored = value
            return value
        }
    }
}

public struct ToasttyConversationPresentationState: Equatable, Sendable {
    public let preparedTranscript: ToasttyPreparedTranscript
    public var rows: [ToasttyTranscriptRow] { preparedTranscript.rows }
    public var blocks: [ToasttyTranscriptBlock] { preparedTranscript.blocks }
    public var turns: [ToasttyTranscriptTurn] { preparedTranscript.turns }
    public private(set) var sendItems: [ToasttySendPresentationItem]
    public private(set) var phase: ToasttyConversationPresentationPhase
    public private(set) var revision: ToasttyTranscriptRevision
    public private(set) var historyTruncated: Bool
    public private(set) var hasOlder: Bool
    public private(set) var isLoadingOlder: Bool
    public private(set) var prependAnchorID: ToasttyTranscriptRowID?

    public init(
        rows: [ToasttyTranscriptRow],
        sendItems: [ToasttySendPresentationItem] = [],
        phase: ToasttyConversationPresentationPhase,
        revision: ToasttyTranscriptRevision,
        historyTruncated: Bool,
        hasOlder: Bool = false,
        isLoadingOlder: Bool = false,
        prependAnchorID: ToasttyTranscriptRowID? = nil,
        reusing previous: ToasttyPreparedTranscript? = nil
    ) {
        preparedTranscript = ToasttyPreparedTranscript(rows: rows, reusing: previous)
        self.sendItems = sendItems
        self.phase = phase
        self.revision = revision
        self.historyTruncated = historyTruncated
        self.hasOlder = hasOlder
        self.isLoadingOlder = isLoadingOlder
        self.prependAnchorID = prependAnchorID
    }

    public func settledTurnIDs(isSessionWorking: Bool, isSubmitting: Bool = false) -> Set<ToasttyTranscriptRowID> {
        var settled = Set(turns.filter(\.hasResponse).map(\.id))
        let hasPendingSend = isSubmitting || sendItems.contains { item in
            if case .optimistic = item.content { return true }
            return false
        }
        // A send starts a new turn before its canonical user row arrives.
        // Keep the completed predecessor settled through that handoff, while
        // retaining work expansion for a response still streaming in its turn.
        if let last = turns.last, isSessionWorking, hasPendingSend == false {
            settled.remove(last.id)
        }
        return settled
    }

    /// The rows of quiet checks that the chat shows as one line each. The
    /// turn that runs keeps its own line until it ends.
    public func quietCheckRuns(runningTurnID: ToasttyTranscriptRowID?) -> [ToasttyQuietCheckRun] {
        ToasttyQuietCheckRun.excludingRunningTurn(runningTurnID, from: preparedTranscript.quietCheckRuns)
    }

    public func updatingMetadata(
        sendItems: [ToasttySendPresentationItem],
        phase: ToasttyConversationPresentationPhase,
        revision: ToasttyTranscriptRevision,
        historyTruncated: Bool,
        hasOlder: Bool,
        isLoadingOlder: Bool,
        prependAnchorID: ToasttyTranscriptRowID?
    ) -> Self {
        var updated = self
        updated.sendItems = sendItems
        updated.phase = phase
        updated.revision = revision
        updated.historyTruncated = historyTruncated
        updated.hasOlder = hasOlder
        updated.isLoadingOlder = isLoadingOlder
        updated.prependAnchorID = prependAnchorID
        return updated
    }

    public static let loading = ToasttyConversationPresentationState(
        rows: [],
        phase: .loading,
        revision: .initial,
        historyTruncated: false
    )
}
