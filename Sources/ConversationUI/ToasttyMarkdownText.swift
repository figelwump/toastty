import RemoteProtocol
import SwiftUI

struct ToasttyMarkdownText: View {
    let text: String
    var preparedBlocks: [ToasttyMarkdownBlock]?
    var textColor: Color = ConversationDesignTokens.primaryText
    /// Writes each link's address after its label, for text that the user
    /// approves as written. See `ConversationMarkdownText`.
    var showsLinkAddresses = false
    @Environment(\.conversationLinkPresenter) private var linkPresenter
    @Environment(\.toasttyDrawsOfferCards) private var drawsOfferCards
    @Environment(\.toasttyDrawsMessageCards) private var drawsMessageCards
    /// The agent's own message that this text is: only there do offers and
    /// cards draw as cards.
    @Environment(\.toasttyOfferRow) private var offerRow

    var body: some View {
        // Matches the transcript stack spacing so the seams between chunks of
        // a split message are indistinguishable from in-message block gaps.
        VStack(alignment: .leading, spacing: 12) {
            let blocks = preparedBlocks.map(Self.styledBlocks) ?? Self.blocks(text)
            let lastBlockID = blocks.last?.id
            #if canImport(AppKit) && !canImport(UIKit)
            ForEach(ToasttyMarkdownSegment.segments(blocks)) { segment in
                segmentView(segment, lastBlockID: lastBlockID)
            }
            #else
            ForEach(blocks) { block in
                blockView(block, isLast: block.id == lastBlockID)
            }
            #endif
        }
        .foregroundStyle(textColor)
        .lineSpacing(6)
        .fixedSize(horizontal: false, vertical: true)
    }

    #if canImport(AppKit) && !canImport(UIKit)
    /// A drag on the Mac selects within one text view. Consecutive text
    /// blocks share one view, so a drag can select across paragraphs, headings,
    /// list items and quotes. Code blocks and tables keep their own views.
    @ViewBuilder
    private func segmentView(_ segment: ToasttyMarkdownSegment, lastBlockID: Int?) -> some View {
        switch segment {
        case .text(let blocks):
            ToasttySelectableText(paragraphs: blocks.map(paragraph))
                // A heading after a code block or table keeps its own gap.
                .padding(.top, blocks.first.map(Self.isHeading) == true && blocks.first?.id != 0 ? 2 : 0)
        case .other(let block):
            blockView(block, isLast: block.id == lastBlockID)
        }
    }

    /// The paragraph that matches the block's own view in `blockView`.
    private func paragraph(_ block: ToasttyMarkdownBlock) -> ToasttySelectableParagraph {
        let content = presented(block.content)
        switch block.style {
        case .heading(let level):
            return ToasttySelectableParagraph(
                text: content, textStyle: level <= 2 ? .headline : .subheadline,
                weight: .semibold, textColor: textColor, spacingBefore: 14
            )
        case .list(let marker, let depth):
            return ToasttySelectableParagraph(
                text: content, textColor: textColor, spacingBefore: 12,
                decoration: .listMarker(block.isContinuation ? "" : marker.label, depth: depth)
            )
        case .blockQuote:
            return ToasttySelectableParagraph(
                text: content, textColor: ConversationDesignTokens.secondaryText,
                spacingBefore: 12, decoration: .quote
            )
        case .paragraph, .code, .table, .offers, .cards:
            return ToasttySelectableParagraph(text: content, textColor: textColor, spacingBefore: 12)
        }
    }

    private static func isHeading(_ block: ToasttyMarkdownBlock) -> Bool {
        if case .heading = block.style { return true }
        return false
    }
    #endif

    /// `isLast`: the block ends the text.
    @ViewBuilder
    private func blockView(_ block: ToasttyMarkdownBlock, isLast: Bool) -> some View {
        switch block.style {
        case .paragraph:
            ToasttySelectableText(presented(block.content), textColor: textColor)
        case .heading(let level):
            ToasttySelectableText(presented(block.content),
                                  textStyle: level <= 2 ? .headline : .subheadline,
                                  weight: .semibold, textColor: textColor)
                .padding(.top, block.id == 0 ? 0 : 2)
        case .list(let marker, let depth):
            HStack(alignment: .top, spacing: 8) {
                Text(block.isContinuation ? "" : marker.label)
                    .conversationFont(.body, monospaced: true)
                    .foregroundStyle(ConversationDesignTokens.secondaryText)
                    .frame(minWidth: 16, alignment: .trailing)
                ToasttySelectableText(presented(block.content), textColor: textColor)
            }
            .padding(.leading, CGFloat(max(0, depth - 1)) * 16)
        case .blockQuote:
            HStack(alignment: .top, spacing: 10) {
                RoundedRectangle(cornerRadius: 1)
                    .fill(ConversationDesignTokens.border)
                    .frame(width: 3)
                ToasttySelectableText(presented(block.content), textColor: ConversationDesignTokens.secondaryText)
            }
        case .table(let table):
            ToasttyMarkdownTableView(table: table)
        case .offers(let group):
            if drawsOfferCards, offerRow != nil {
                // A block with no offers only closes the cards before it.
                if group.offers.isEmpty == false {
                    ToasttyOfferGroupView(group: group)
                }
            } else {
                codeBlock(block.content, language: CoordinatorOfferGroup.codeLanguage)
            }
        case .cards(let group):
            if drawsMessageCards, offerRow != nil {
                ToasttyMessageCardGroupView(group: group, endsMessage: isLast)
            } else {
                codeBlock(block.content, language: CoordinatorMessageCardGroup.codeLanguage)
            }
        case .code(let language):
            codeBlock(block.content, language: language)
        }
    }

    /// A code block, also the text of an offers or cards block in a chat
    /// that draws no cards.
    private func codeBlock(_ content: AttributedString, language: String?) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let language, language.isEmpty == false {
                Text(language)
                    .conversationFont(.caption2, monospaced: true)
                    .foregroundStyle(ConversationDesignTokens.mutedText)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(ConversationDesignTokens.codeHeaderSurface)
                Divider()
                    .overlay(ConversationDesignTokens.border)
            }
            ToasttySelectableText(content, monospaced: true,
                                  textColor: textColor, lineSpacing: 4)
                .padding(12)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ConversationDesignTokens.raisedSurface)
        .overlay {
            RoundedRectangle(
                cornerRadius: ConversationDesignTokens.controlCornerRadius,
                style: .continuous
            )
            .stroke(ConversationDesignTokens.border, lineWidth: 1)
        }
        .clipShape(RoundedRectangle(
            cornerRadius: ConversationDesignTokens.controlCornerRadius,
            style: .continuous
        ))
    }

    /// The host's presenter decides how each link is drawn. It runs when the
    /// text is drawn, after the parsed-block cache, because its answer can
    /// change while the message does not.
    private func presented(_ content: AttributedString) -> AttributedString {
        let content = showsLinkAddresses ? withLinkAddresses(content) : content
        return ConversationLinkDecoration.apply(content, presenter: linkPresenter)
    }

    /// The content with the address of each web link or image after its
    /// label, as in "label (https://…)", unless the label is the address.
    /// A link that the presenter draws, such as a task's chip, stays as is.
    @MainActor
    private func withLinkAddresses(_ content: AttributedString) -> AttributedString {
        var result = AttributedString()
        var label = ""
        var current: URL?
        func closeLink() {
            if let url = current, label != url.absoluteString {
                result.append(AttributedString(" (\(url.absoluteString))"))
            }
            current = nil
            label = ""
        }
        for run in content.runs {
            let url = run.link ?? run.imageURL
            if url != current { closeLink() }
            if let url, linkPresenter?.presentation(url) == nil {
                current = url
                label += String(content[run.range].characters)
            }
            result.append(AttributedString(content[run.range]))
        }
        closeLink()
        return result
    }

    /// Parsed-block cache: with eager transcript layout every message re-parses
    /// on each body evaluation without it. Keyed by the raw markdown text.
    private static let parsedBlockCache: NSCache<NSString, ParsedMarkdownBlocks> = {
        let cache = NSCache<NSString, ParsedMarkdownBlocks>()
        cache.countLimit = 600
        return cache
    }()

    private final class ParsedMarkdownBlocks {
        let blocks: [ToasttyMarkdownBlock]
        init(_ blocks: [ToasttyMarkdownBlock]) { self.blocks = blocks }
    }

    static func blocks(_ text: String) -> [ToasttyMarkdownBlock] {
        let key = text as NSString
        if let cached = parsedBlockCache.object(forKey: key) {
            return cached.blocks
        }
        let parsed = styledBlocks(ToasttyMarkdownParser.parse(text))
        parsedBlockCache.setObject(ParsedMarkdownBlocks(parsed), forKey: key)
        return parsed
    }

    private static func styledBlocks(_ blocks: [ToasttyMarkdownBlock]) -> [ToasttyMarkdownBlock] {
        blocks.map { block in
            if case .table(let table) = block.style {
                let styled = ToasttyMarkdownTable(columns: table.columns, rows: table.rows.map { row in
                    .init(id: row.id, cells: row.cells.map(stylingInlineContent))
                })
                return ToasttyMarkdownBlock(
                    id: block.id,
                    content: block.content,
                    style: .table(styled),
                    isContinuation: block.isContinuation
                )
            }
            switch block.style {
            case .code, .offers, .cards: return block
            default: break
            }
            return ToasttyMarkdownBlock(
                id: block.id,
                content: stylingInlineContent(block.content),
                style: block.style,
                isContinuation: block.isContinuation
            )
        }
    }

    /// Tints inline code and semantic external web links. Inline code wins
    /// when Markdown assigns both attributes, while the link itself remains
    /// intact for SwiftUI interaction.
    private static func stylingInlineContent(_ content: AttributedString) -> AttributedString {
        guard content.runs.contains(where: {
            $0.inlinePresentationIntent?.contains(.code) == true
                || isExternalWebLink($0.link)
        }) else { return content }

        var styled = AttributedString()
        for run in content.runs {
            var piece = AttributedString(content[run.range])
            if run.inlinePresentationIntent?.contains(.code) == true {
                piece.foregroundColor = ConversationDesignTokens.amberText
                piece.backgroundColor = ConversationDesignTokens.chipSurface
            } else if isExternalWebLink(run.link) {
                piece.foregroundColor = ConversationDesignTokens.externalLink
            }
            styled.append(piece)
        }
        return styled
    }

    private static func isExternalWebLink(_ url: URL?) -> Bool {
        guard let url,
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https"
        else { return false }
        return url.host?.isEmpty == false
    }

}

/// A run of text blocks that share one text view, or a block with its own view.
enum ToasttyMarkdownSegment: Identifiable, Equatable {
    case text([ToasttyMarkdownBlock])
    case other(ToasttyMarkdownBlock)

    /// The first block's ID, so a run that grows while a reply streams keeps
    /// its text view and selection.
    var id: Int {
        switch self {
        case .text(let blocks): blocks.first?.id ?? -1
        case .other(let block): block.id
        }
    }

    static func segments(_ blocks: [ToasttyMarkdownBlock]) -> [ToasttyMarkdownSegment] {
        var segments: [ToasttyMarkdownSegment] = []
        var run: [ToasttyMarkdownBlock] = []
        for block in blocks {
            switch block.style {
            case .paragraph, .heading, .list, .blockQuote:
                run.append(block)
            case .code, .table, .offers, .cards:
                if !run.isEmpty { segments.append(.text(run)) }
                run = []
                segments.append(.other(block))
            }
        }
        if !run.isEmpty { segments.append(.text(run)) }
        return segments
    }
}

/// Markdown drawn as the transcript draws a message: paragraphs, lists,
/// code spans and code blocks. A `toastty://task/<id>` link becomes that
/// task's chip when the environment's `conversationLinkPresenter` knows the
/// task. For text that the host shows outside the transcript, such as a
/// task's approval question.
public struct ConversationMarkdownText: View {
    private let text: String
    private let textColor: Color
    private let showsLinkAddresses: Bool

    /// `showsLinkAddresses` writes each web link's address after its label,
    /// so text that the user approves cannot hide where a link goes.
    public init(
        _ text: String,
        textColor: Color = ConversationDesignTokens.primaryText,
        showsLinkAddresses: Bool = false
    ) {
        self.text = text
        self.textColor = textColor
        self.showsLinkAddresses = showsLinkAddresses
    }

    public var body: some View {
        ToasttyMarkdownText(text: text, textColor: textColor, showsLinkAddresses: showsLinkAddresses)
    }
}
