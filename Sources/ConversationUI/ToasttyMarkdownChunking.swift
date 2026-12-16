import Foundation
import RemoteProtocol

/// Layout chunks contain already-parsed content. Parsing the entire message
/// first preserves document-wide links and block structure across cell seams.
struct ToasttyMarkdownChunk: Equatable, Sendable {
    let blocks: [ToasttyMarkdownBlock]
}

enum ToasttyMarkdownChunking {
    static let chunkThreshold = 3_000
    static let chunkBudget = 2_000

    static func split(_ text: String) -> [ToasttyMarkdownChunk] {
        let blocks = ToasttyMarkdownParser.parse(text)
        let hasTallTable = blocks.contains { block in
            guard case .table(let table) = block.style else { return false }
            return table.rows.count - 1 > ToasttyMarkdownTable.maximumBodyRowsPerChunk
        }
        guard text.count > chunkThreshold || hasTallTable else { return [.init(blocks: blocks)] }
        var chunks: [ToasttyMarkdownChunk] = []
        var current: [ToasttyMarkdownBlock] = []
        var currentCount = 0
        var nextPieceID = 0

        func flush() {
            guard !current.isEmpty else { return }
            chunks.append(.init(blocks: current))
            current.removeAll(keepingCapacity: true)
            currentCount = 0
        }

        for block in blocks {
            for piece in splitBlock(block) {
                let count = piece.content.characters.count
                if currentCount > 0, currentCount + count > chunkBudget {
                    // Keep a heading with the first content it introduces.
                    if let last = current.last, case .heading = last.style, current.count > 1 {
                        current.removeLast()
                        flush()
                        current.append(last)
                        currentCount = last.content.characters.count
                    } else {
                        flush()
                    }
                }
                current.append(ToasttyMarkdownBlock(
                    id: nextPieceID,
                    content: piece.content,
                    style: piece.style,
                    isContinuation: piece.isContinuation
                ))
                nextPieceID += 1
                currentCount += count
                // Sparse table sections need their own layout cell even when
                // their text fits together within the character budget.
                switch piece.style {
                case .table, .offers, .cards: flush()
                default: break
                }
            }
        }
        flush()
        return chunks.isEmpty ? [.init(blocks: blocks)] : chunks
    }

    private static func splitBlock(_ block: ToasttyMarkdownBlock) -> [ToasttyMarkdownBlock] {
        if case .table(let table) = block.style {
            return table.split(rowBudget: chunkBudget).enumerated().map { index, part in
                ToasttyMarkdownBlock(
                    id: block.id,
                    content: part.content,
                    style: .table(part),
                    isContinuation: index > 0
                )
            }
        }
        // The cards of the offers, and the coordinator's cards, are drawn
        // from the whole block.
        switch block.style {
        case .offers, .cards: return [block]
        default: break
        }
        let content = block.content
        let characters = content.characters
        var start = characters.startIndex
        var pieces: [ToasttyMarkdownBlock] = []
        while start < characters.endIndex {
            var end = characters.index(start, offsetBy: chunkBudget, limitedBy: characters.endIndex)
                ?? characters.endIndex
            if end < characters.endIndex {
                // Prefer line/word boundaries, retaining every original
                // character and attribute (including link destinations).
                let range = characters[start..<end]
                if let newline = range.lastIndex(of: "\n") {
                    end = characters.index(after: newline)
                } else if let space = range.lastIndex(where: { $0.isWhitespace }) {
                    end = characters.index(after: space)
                }
            }
            pieces.append(ToasttyMarkdownBlock(
                id: block.id,
                content: AttributedString(content[start..<end]),
                style: block.style,
                isContinuation: !pieces.isEmpty
            ))
            start = end
        }
        return pieces
    }
}

#if os(Linux)
/// Foundation on Linux can give two `NSString`s with the same text different
/// hashes. `NSCache` ends the process when it finds such a pair as it grows.
private final class ParsedBlocksKey: NSObject {
    private let text: String
    init(string text: String) { self.text = text }
    override var hash: Int { text.hashValue }
    override func isEqual(_ object: Any?) -> Bool { (object as? ParsedBlocksKey)?.text == text }
}
#else
private typealias ParsedBlocksKey = NSString
#endif

/// Foundation owns Markdown grammar; layout consumes its semantic blocks.
enum ToasttyMarkdownParser {
    @MainActor private static let cache: NSCache<ParsedBlocksKey, ParsedBlocks> = {
        let cache = NSCache<ParsedBlocksKey, ParsedBlocks>()
        cache.countLimit = 600
        return cache
    }()

    private final class ParsedBlocks {
        let value: [ToasttyMarkdownBlock]
        init(_ value: [ToasttyMarkdownBlock]) { self.value = value }
    }

    @MainActor static func cachedBlocks(_ text: String) -> [ToasttyMarkdownBlock] {
        let key = ParsedBlocksKey(string: text)
        if let cached = cache.object(forKey: key) { return cached.value }
        let blocks = parse(text)
        cache.setObject(ParsedBlocks(blocks), forKey: key)
        return blocks
    }

    static func parse(_ text: String) -> [ToasttyMarkdownBlock] {
        guard let attributed = try? AttributedString(markdown: text) else {
            return [ToasttyMarkdownBlock(
                id: 0,
                content: AttributedString(text),
                style: .paragraph
            )]
        }

        var blocks: [ToasttyMarkdownBlock] = []
        var currentPresentationIdentity: Int?
        var currentContent = AttributedString()
        var currentStyle = ToasttyMarkdownBlock.Style.paragraph
        var currentTable: ToasttyMarkdownTableBuilder?

        func flushCurrentBlock() {
            guard currentContent.characters.isEmpty == false else { return }
            var style = currentStyle
            // The coordinator's offers and cards: a code block that names
            // them and holds them as data. A block of either language that
            // is not valid stays the code it is.
            if case .code(let language) = style {
                if language == CoordinatorOfferGroup.codeLanguage,
                   let group = CoordinatorOfferGroup(json: String(currentContent.characters)) {
                    style = .offers(group)
                } else if language == CoordinatorMessageCardGroup.codeLanguage,
                          let group = CoordinatorMessageCardGroup(json: String(currentContent.characters)) {
                    style = .cards(group)
                }
            }
            blocks.append(ToasttyMarkdownBlock(
                id: blocks.count,
                content: currentContent,
                style: style
            ))
            currentContent = AttributedString()
        }

        func flushTable() {
            guard let table = currentTable?.table else { return }
            blocks.append(ToasttyMarkdownBlock(
                id: blocks.count,
                content: table.content,
                style: .table(table)
            ))
            currentTable = nil
        }

        for run in attributed.runs {
            let intent = run.presentationIntent
            if let position = ToasttyMarkdownTableBuilder.Position(intent) {
                flushCurrentBlock()
                currentPresentationIdentity = nil
                if currentTable?.id != position.tableID {
                    flushTable()
                    currentTable = ToasttyMarkdownTableBuilder(position: position)
                }
                currentTable?.append(AttributedString(attributed[run.range]), at: position)
                continue
            }
            flushTable()
            let identity = intent?.components.first?.identity
            if identity != currentPresentationIdentity {
                flushCurrentBlock()
                currentPresentationIdentity = identity
                currentStyle = Self.style(for: intent)
            }
            currentContent.append(AttributedString(attributed[run.range]))
        }
        flushCurrentBlock()
        flushTable()

        if blocks.isEmpty, text.isEmpty == false {
            return [ToasttyMarkdownBlock(
                id: 0,
                content: AttributedString(text),
                style: .paragraph
            )]
        }
        return blocks
    }

    private static func style(
        for intent: PresentationIntent?
    ) -> ToasttyMarkdownBlock.Style {
        guard let intent else { return .paragraph }

        var headingLevel: Int?
        var codeLanguage: String?
        var isCode = false
        var isBlockQuote = false
        var listOrdinal: Int?
        var listMarker: ToasttyMarkdownBlock.ListMarker?
        var listDepth = 0

        for component in intent.components {
            switch component.kind {
            case .header(let level):
                headingLevel = level
            case .codeBlock(let language):
                isCode = true
                codeLanguage = language
            case .blockQuote:
                isBlockQuote = true
            case .listItem(let ordinal):
                if listOrdinal == nil { listOrdinal = ordinal }
            case .orderedList:
                listDepth += 1
                if listMarker == nil {
                    listMarker = .ordered(listOrdinal ?? 1)
                }
            case .unorderedList:
                listDepth += 1
                if listMarker == nil { listMarker = .bullet }
            case .paragraph, .thematicBreak, .table, .tableHeaderRow,
                 .tableRow(_), .tableCell(_):
                break
            @unknown default:
                break
            }
        }

        if isCode { return .code(language: codeLanguage) }
        if let headingLevel { return .heading(level: headingLevel) }
        if let listMarker { return .list(marker: listMarker, depth: listDepth) }
        if isBlockQuote { return .blockQuote }
        return .paragraph
    }
}

public struct ToasttyMarkdownBlock: Identifiable, Equatable, Sendable {
    /// The task IDs that the parsed cards in assistant messages name.
    @MainActor public static func cardTaskIDs(in events: [ConversationEvent]) -> Set<UUID> {
        var ids: Set<UUID> = []
        for event in events {
            guard case .assistantMessage(let payload) = event.payload,
                  payload.text.contains(CoordinatorMessageCardGroup.fenceMarker) else { continue }
            for block in ToasttyMarkdownParser.cachedBlocks(payload.text) {
                if case .cards(let group) = block.style {
                    ids.formUnion(group.cards.map(\.taskID))
                }
            }
        }
        return ids
    }

    enum ListMarker: Equatable, Sendable {
        case bullet
        case ordered(Int)

        var label: String {
            switch self {
            case .bullet: "•"
            case .ordered(let ordinal): "\(ordinal)."
            }
        }
    }

    enum Style: Equatable, Sendable {
        case paragraph
        case heading(level: Int)
        case list(marker: ListMarker, depth: Int)
        case blockQuote
        case code(language: String?)
        case table(ToasttyMarkdownTable)
        /// A `toastty-offers` code block that holds the coordinator's
        /// offers. A chat that answers offers draws it as cards; any other
        /// chat draws the block's text, which `content` keeps.
        case offers(CoordinatorOfferGroup)
        /// A `toastty-cards` code block that holds the coordinator's cards.
        /// A chat that draws them shows the cards; any other chat draws the
        /// block's text, which `content` keeps.
        case cards(CoordinatorMessageCardGroup)
    }

    public let id: Int
    let content: AttributedString
    let style: Style
    var isContinuation = false
}
