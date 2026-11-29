import Combine
import Foundation
import RemoteProtocol

/// The agent's answer while the agent writes it: text that a host gets
/// before the answer is a row of the transcript.
///
/// The transcript draws it after the last row, as it will draw the answer's
/// row, so nothing moves when the row takes its place. Only the row that
/// shows the text observes this object. A host that changes the text does
/// not make the transcript work through its rows again.
///
/// The host says when the text shows: it passes the object to
/// `ToasttyTranscriptView` while the agent writes, and `nil` from the update
/// that brings the answer's row.
@MainActor
public final class ToasttyLiveMessage: ObservableObject {
    /// The text as the row draws it; see `shownText(of:)`.
    @Published public private(set) var text = ""

    public init() {}

    /// Shows the answer so far. `partialText` is the start of the answer's
    /// Markdown text.
    public func show(partialText: String) {
        let shown = Self.shownText(of: partialText)
        if shown != text { text = shown }
    }

    /// The fences of the blocks that a chat draws as cards: the
    /// coordinator's offers and its cards.
    nonisolated static let cardFenceMarkers = [
        CoordinatorOfferGroup.fenceMarker,
        CoordinatorMessageCardGroup.fenceMarker,
    ]

    /// The part of an unfinished answer that a chat shows.
    ///
    /// It ends before a block that the chat draws as cards: a code block
    /// whose language is exactly `CoordinatorOfferGroup.codeLanguage` or
    /// `CoordinatorMessageCardGroup.codeLanguage`. The cards act on the
    /// transcript row of their message, such as an answer that names the
    /// row of its offer or a reply that quotes it, so the cards come with
    /// the row. A last line that can still become such a block's first line
    /// waits for its end.
    public nonisolated static func shownText(of partialText: String) -> String {
        var text = Substring(partialText)
        var end: String.Index?
        for marker in cardFenceMarkers {
            var search = text.startIndex
            while let found = text.range(of: marker, range: search ..< (end ?? text.endIndex)) {
                // The language ends with the line. A longer word is another
                // language, and the block is an ordinary code block.
                let rest = text[found.upperBound...].drop { $0 == " " || $0 == "\t" }
                if rest.first?.isNewline ?? true {
                    end = found.lowerBound
                    break
                }
                search = found.upperBound
            }
        }
        if let end {
            text = text[..<end]
        } else {
            let lastLine = text[(text.lastIndex(where: \.isNewline).map(text.index(after:)) ?? text.startIndex)...]
            if lastLine.hasPrefix("`"), cardFenceMarkers.contains(where: { $0.hasPrefix(lastLine) }) {
                text = text[..<lastLine.startIndex]
            }
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
