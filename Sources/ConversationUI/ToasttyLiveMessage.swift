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

    /// The part of an unfinished answer that a chat shows.
    ///
    /// It ends before a block of the coordinator's offers: a code block
    /// whose language is exactly `CoordinatorOfferGroup.codeLanguage`. The
    /// offers draw as cards that take answers, and an answer names the
    /// transcript row of its offer, so the cards come with the row. A last
    /// line that can still become that block's first line waits for its
    /// end.
    public nonisolated static func shownText(of partialText: String) -> String {
        var text = Substring(partialText)
        let marker = CoordinatorOfferGroup.fenceMarker
        var search = text.startIndex
        var endsAtOffers = false
        while let found = text.range(of: marker, range: search ..< text.endIndex) {
            // The language ends with the line. A longer word is another
            // language, and the block is an ordinary code block.
            let rest = text[found.upperBound...].drop { $0 == " " || $0 == "\t" }
            if rest.first?.isNewline ?? true {
                text = text[..<found.lowerBound]
                endsAtOffers = true
                break
            }
            search = found.upperBound
        }
        if endsAtOffers == false {
            let lastLine = text[(text.lastIndex(where: \.isNewline).map(text.index(after:)) ?? text.startIndex)...]
            if lastLine.hasPrefix("`"), marker.hasPrefix(lastLine) {
                text = text[..<lastLine.startIndex]
            }
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
