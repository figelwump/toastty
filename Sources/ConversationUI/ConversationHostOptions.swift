import Foundation
import RemoteProtocol
import SwiftUI

/// What a host changes about the shared transcript. The defaults are the
/// iPhone's, so a host that passes nothing gets the iPhone transcript.
public struct ToasttyTranscriptOptions: Equatable, Sendable {
    /// The widest the column of messages gets. `nil` fills the width, as on
    /// the iPhone. A wide Mac panel sets it so that lines stay readable.
    public var maximumContentWidth: CGFloat?
    /// What a card says when its question cannot be answered in this view.
    public var readOnlyInteractionMessage: String
    /// Where to read a request that the card shortened.
    public var shortenedPreviewMessage: String
    /// Whether each user and agent message has a button that copies the
    /// whole message. On the Mac it shows while the pointer is over the
    /// message.
    public var showsMessageCopyButton: Bool
    /// A turn's work stays folded under one line, also while the turn runs,
    /// and that line shows that the agent works. The coordinator's chats
    /// set it: there the answer is what the reader follows. Without it, the
    /// running turn's work is open, so that the agent's notes show as they
    /// come, and the line at the end of the chat shows that it works.
    public var foldsRunningWork: Bool
    /// Whether the transcript shows its own banner while its connection is
    /// paused, has failed, or it catches up. The iPhone sets it to false:
    /// its header and a floating notice show the connection, and a banner
    /// above the messages would move them each time the app reconnects.
    /// The working row then also stays while the transcript recovers.
    public var showsConnectionStatus: Bool
    /// Put the retention notice at the start of the scrollable transcript,
    /// once the reader has loaded all available history.
    public var showsHistoryNoticeAtOldestActivity: Bool
    /// The device that answers a card in this transcript. It decides what
    /// an answer card says about other places to answer and about the
    /// decision that this device sent.
    public var answeringDevice: ToasttyAnsweringDevice

    public init(
        maximumContentWidth: CGFloat? = nil,
        readOnlyInteractionMessage: String = "Respond on the desktop",
        shortenedPreviewMessage: String = "Preview shortened. Check the desktop for the full request.",
        showsMessageCopyButton: Bool = false,
        foldsRunningWork: Bool = false,
        showsConnectionStatus: Bool = true,
        showsHistoryNoticeAtOldestActivity: Bool = false,
        answeringDevice: ToasttyAnsweringDevice = .phone
    ) {
        self.maximumContentWidth = maximumContentWidth
        self.readOnlyInteractionMessage = readOnlyInteractionMessage
        self.shortenedPreviewMessage = shortenedPreviewMessage
        self.showsMessageCopyButton = showsMessageCopyButton
        self.foldsRunningWork = foldsRunningWork
        self.showsConnectionStatus = showsConnectionStatus
        self.showsHistoryNoticeAtOldestActivity = showsHistoryNoticeAtOldestActivity
        self.answeringDevice = answeringDevice
    }
}

/// The device that shows an answer card.
public enum ToasttyAnsweringDevice: Equatable, Sendable {
    /// A paired iPhone. The Mac can answer the same card, so the card says
    /// so, and says when the phone can no longer answer it.
    case phone
    /// The Mac that runs the agent. Its card points to no other place.
    case mac
}

/// A message that the host typed for the agent, such as a digest of events.
/// It starts a turn as a user message does. The transcript shows it as one
/// muted line that opens to the full text.
public struct ToasttyHostMessagePresentation: Equatable, Sendable {
    public enum Style: Equatable, Sendable {
        /// Toastty's own line, such as a digest. It opens to the text as
        /// Toastty typed it.
        case disclosure
        /// A message that `coordinator send` brought. Its line shows the
        /// sender, the first line of the sender's text (`excerpt`) and the
        /// time, and opens to the text as Markdown. Only the opened text
        /// is the sender's: the line's own words come from Toastty.
        case sender(name: String, excerpt: String, timeText: String)
    }

    /// The one line, for example "Toastty · 2 updates · 14:05".
    public var summary: String
    /// The line without its time, for example "Toastty · 2 updates". While
    /// the turn that the message started runs, the line shows this and the
    /// turn's running time. `nil` keeps `summary`.
    public var title: String?
    /// The full text, without the sender header for a sender's message.
    public var text: String
    public var style: Style
    /// The host knows that the turn this message started needs no reader.
    /// The line then also folds the whole turn: its work and its answer
    /// show only when the line is open. Questions and approvals stay
    /// visible.
    public var foldsTurn: Bool

    public init(
        summary: String,
        title: String? = nil,
        text: String,
        foldsTurn: Bool = false,
        style: Style = .disclosure
    ) {
        self.summary = summary
        self.title = title
        self.text = text
        self.foldsTurn = foldsTurn
        self.style = style
    }

    /// A message that `coordinator send` brought, from the sender that
    /// Toastty's first line names and the text after that line.
    public static func sender(_ name: String, text: String, timeText: String) -> Self {
        let excerpt = senderExcerpt(of: text)
        return ToasttyHostMessagePresentation(
            summary: senderLine(name: name, excerpt: excerpt, timeText: timeText),
            text: text,
            style: .sender(name: name, excerpt: excerpt, timeText: timeText)
        )
    }

    /// The line's words. Open, a sender's line shows only who sent the
    /// message and the time: the text is under it.
    public func lineText(isOpen: Bool) -> String {
        guard isOpen, case .sender(let name, _, let timeText) = style else { return summary }
        return Self.senderLine(name: name, excerpt: "", timeText: timeText)
    }

    private static func senderLine(name: String, excerpt: String, timeText: String) -> String {
        ["From \(name)", excerpt, timeText].filter { $0.isEmpty == false }.joined(separator: " · ")
    }

    /// The message is Toastty's own line, such as a digest. Where the
    /// running work folds, that line stands in for the turn's work strip
    /// and opens the work too. A sender's line opens only its message.
    public var isToasttyLine: Bool {
        if case .disclosure = style { return true }
        return false
    }

    /// The first line of a sender's text with words in it, as plain text
    /// on one line: without Markdown's marks, a link as its title, and
    /// without control or text-direction characters, so that it cannot
    /// break the line or turn it around. Toastty writes no summary of its
    /// own. The view cuts it to its width.
    static func senderExcerpt(of text: String) -> String {
        for rawLine in text.split(whereSeparator: \.isNewline) {
            var line = Substring(rawLine).drop(while: \.isWhitespace)
            // A fence's line opens or closes a block: the block's own
            // lines are the text. A line such as "```done```" is a code
            // span, not a fence: a backtick fence's info has no backtick.
            if line.hasPrefix("~~~") || (line.hasPrefix("```") && line.drop(while: { $0 == "`" }).contains("`") == false) {
                continue
            }
            // A rule, or the underline of a heading, has no words.
            if line.allSatisfy({ "-*_=".contains($0) || $0.isWhitespace }) { continue }
            line = droppingBlockMarks(line)
            // Enough for a long link's address: a cut link shows its marks.
            let start = String(line.prefix(8_000))
            let plain = (try? AttributedString(
                markdown: start,
                options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace,
                               failurePolicy: .returnPartiallyParsedIfPossible)
            )).map { String($0.characters) } ?? start
            let shown = String(String.UnicodeScalarView(plain.unicodeScalars.filter(isShownScalar)))
                .split(whereSeparator: \.isWhitespace).joined(separator: " ")
            if shown.isEmpty == false { return String(shown.prefix(300)) }
        }
        return ""
    }

    /// Drops the marks that start a Markdown block: quotes, a heading's
    /// `#`s, and a list item's marker or task box.
    private static func droppingBlockMarks(_ line: Substring) -> Substring {
        var line = line
        while true {
            let before = line
            if line.hasPrefix(">") {
                line = line.dropFirst()
            } else if let hashes = line.firstIndex(where: { $0 != "#" }), hashes != line.startIndex,
                      line.distance(from: line.startIndex, to: hashes) <= 6, line[hashes].isWhitespace {
                line = line[hashes...]
            } else if let first = line.first, "-*+".contains(first), line.dropFirst().first?.isWhitespace == true {
                line = line.dropFirst()
            } else if let digitsEnd = line.firstIndex(where: { ("0"..."9").contains($0) == false }),
                      digitsEnd != line.startIndex, ".)".contains(line[digitsEnd]),
                      line[line.index(after: digitsEnd)...].first?.isWhitespace == true {
                line = line[line.index(after: digitsEnd)...]
            } else if let box = ["[ ] ", "[x] ", "[X] "].first(where: { line.hasPrefix($0) }) {
                line = line.dropFirst(box.count)
            }
            line = line.drop(while: \.isWhitespace)
            if line == before { return line }
        }
    }

    private static func isShownScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control:
            // A tab parts words, as a space does; other controls show nothing.
            return scalar.properties.isWhitespace
        case .lineSeparator, .paragraphSeparator:
            return false
        case .format:
            // Text-direction marks and overrides could draw the line in
            // another order. Other format characters, such as the joiner
            // inside an emoji, stay.
            return scalar.properties.isBidiControl == false
        default:
            return true
        }
    }
}

// MARK: - Replies

/// The agent's message that a user's message answers. The user's bubble
/// shows one line of it above the user's text.
public struct ToasttyMessageQuote: Equatable, Sendable {
    /// The whole quoted message.
    public var text: String
    /// When the agent wrote it, as the host shows a time, such as "14:05".
    public var timeText: String?
    /// The quoted message's row, when the host found it among the rows it
    /// gave the transcript. A click on the quote then scrolls to that row.
    public var sourceRowID: ToasttyTranscriptRowID?

    public init(text: String, timeText: String? = nil, sourceRowID: ToasttyTranscriptRowID? = nil) {
        self.text = text
        self.timeText = timeText
        self.sourceRowID = sourceRowID
    }

    /// The quote on one line, for the strip in the bubble: the start of the
    /// message as plain text, with its line breaks as spaces. A link shows
    /// as its title, without Markdown's marks, and a block of offers or
    /// cards is left out. The strip cuts it to its width.
    public var excerpt: String { Self.excerpt(of: text) }

    public static func excerpt(of text: String) -> String {
        // The data of the coordinator's offers and cards is not words to
        // quote: a message with such a block is quoted by its text before
        // the block, when it has any.
        let beforeCards = ToasttyLiveMessage.cardFenceMarkers.contains(where: { text.contains($0) })
            ? ToasttyLiveMessage.shownText(of: text) : ""
        let start = String((beforeCards.isEmpty ? text : beforeCards).prefix(2_000))
        let plain = (try? AttributedString(
            markdown: start,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace, failurePolicy: .returnPartiallyParsedIfPossible)
        )).map { String($0.characters) } ?? start
        return plain.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

/// The agent's message that the user chose to reply to.
public struct ToasttyMessageReplyRequest: Equatable, Sendable {
    public var rowID: ToasttyTranscriptRowID
    /// The whole message, also when the transcript draws it as several rows.
    public var text: String
    public var timestamp: Date

    public init(rowID: ToasttyTranscriptRowID, text: String, timestamp: Date) {
        self.rowID = rowID
        self.text = text
        self.timestamp = timestamp
    }
}

extension CoordinatorReplyTarget {
    /// The message that Reply chose. Its text and time are kept as the
    /// reply writes them, so a waiting reply that comes back with Edit is
    /// the same reply, also for a message that ends with a blank line.
    public init(_ request: ToasttyMessageReplyRequest) {
        self.init(
            text: CoordinatorMessageHeader.quoteText(request.text),
            time: CoordinatorMessageHeader.replyTime(request.timestamp.formatted(date: .omitted, time: .shortened))
        )
    }

    /// Ask on an offer card: the reply quotes one line that names the
    /// offer (`offerQuote`). `offeredAt` is when the coordinator wrote the
    /// message with the offers.
    public init(offer: CoordinatorOffer, offeredAt: Date) {
        self.init(
            text: CoordinatorMessageHeader.quoteText(CoordinatorMessageHeader.offerQuote(offer)),
            time: CoordinatorMessageHeader.replyTime(CoordinatorChatTranscript.timeText(offeredAt))
        )
    }
}

/// The transcript's Reply action on an agent's message. The host's action
/// is not compared: it is the same for the life of one transcript.
struct ToasttyMessageReplyAction {
    let reply: @MainActor (ToasttyMessageReplyRequest) -> Void
}

/// Scrolls the transcript to the row that a quote names, or to one block
/// of a row, such as the block of cards that the count of waiting cards
/// names in a long message.
struct ToasttyRevealRowAction {
    /// Scrolls to the block, or, given one, to a card in it.
    let revealBlock: @MainActor (ToasttyTranscriptBlockID, ToasttyMessageCardScrollID?) -> Void

    @MainActor
    func reveal(_ rowID: ToasttyTranscriptRowID) {
        revealBlock(ToasttyTranscriptBlockID(rowID: rowID), nil)
    }
}

private struct ToasttyMessageReplyActionKey: EnvironmentKey {
    static let defaultValue: ToasttyMessageReplyAction? = nil
}

private struct ToasttyRevealRowActionKey: EnvironmentKey {
    static let defaultValue: ToasttyRevealRowAction? = nil
}

extension EnvironmentValues {
    /// `nil`, the default, offers no Reply on agent messages.
    var toasttyMessageReply: ToasttyMessageReplyAction? {
        get { self[ToasttyMessageReplyActionKey.self] }
        set { self[ToasttyMessageReplyActionKey.self] = newValue }
    }

    var toasttyRevealRow: ToasttyRevealRowAction? {
        get { self[ToasttyRevealRowActionKey.self] }
        set { self[ToasttyRevealRowActionKey.self] = newValue }
    }
}

// MARK: - Links the host draws itself

/// A link drawn as a small labelled mark instead of as link text: a colored
/// dot, a title and an optional detail. A click still goes to the host's
/// `openURL` with the link's URL.
public struct ConversationLinkChip: Hashable, Sendable {
    public var markColor: ConversationChipColor
    public var title: String
    public var detail: String?
    /// Draws a spinner in the mark's color in place of the dot, for work
    /// that is in progress. The chip keeps the dot's size.
    public var showsActivity: Bool

    public init(markColor: ConversationChipColor, title: String, detail: String? = nil,
                showsActivity: Bool = false) {
        self.markColor = markColor
        self.title = title
        self.detail = detail
        self.showsActivity = showsActivity
    }
}

/// A color as plain numbers, so a chip can be an attribute of text.
public struct ConversationChipColor: Hashable, Sendable {
    public var red: Double
    public var green: Double
    public var blue: Double

    public init(red: Double, green: Double, blue: Double) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    var color: Color { Color(red: red, green: green, blue: blue) }
}

/// How the host wants one link in a message drawn.
public enum ConversationLinkPresentation: Equatable, Sendable {
    /// Text with no link: a click does nothing.
    case plainText
    case chip(ConversationLinkChip)
}

/// Decides how links in assistant messages are drawn. The transcript asks
/// for each link when it draws, so `revision` must change when an answer
/// would: a chip then follows the record it shows.
public struct ConversationLinkPresenter: Sendable {
    public let revision: Int
    /// `nil` leaves the link as the transcript draws every link.
    public let presentation: @MainActor @Sendable (URL) -> ConversationLinkPresentation?

    public init(
        revision: Int,
        presentation: @escaping @MainActor @Sendable (URL) -> ConversationLinkPresentation?
    ) {
        self.revision = revision
        self.presentation = presentation
    }
}

extension ConversationLinkPresenter: Equatable {
    /// Two presenters with one revision answer alike: see `revision`.
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.revision == rhs.revision
    }
}

extension ConversationLinkPresenter {
    /// Draws a `toastty://task/<id>` link to a task in `chips` as that
    /// task's chip. The text is an agent's, so only that exact form names a
    /// task: a link to any other task, and any other `toastty:` link, is
    /// plain text that a tap cannot open. Other links stay as the
    /// transcript draws them.
    public static func taskChips(_ chips: [UUID: ConversationLinkChip]) -> ConversationLinkPresenter {
        ConversationLinkPresenter(revision: chips.hashValue) { url in
            taskLinkPresentation(for: url, chips: chips)
        }
    }

    /// See `taskChips(_:)`. `nil` for a link that is not Toastty's.
    public static func taskLinkPresentation(
        for url: URL,
        chips: [UUID: ConversationLinkChip]
    ) -> ConversationLinkPresentation? {
        guard CoordinatorTaskLink.isToasttyURL(url) else { return nil }
        guard let taskID = CoordinatorTaskLink.taskID(in: url), let chip = chips[taskID] else {
            return .plainText
        }
        return .chip(chip)
    }
}

extension ConversationLinkChip {
    /// A task chip's title holds at most this many characters.
    public static let maximumTaskTitleLength = 60

    /// A task's title on one line, shortened for its chip.
    public static func taskTitle(_ title: String) -> String {
        let oneLine = title.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard oneLine.isEmpty == false else { return "Untitled task" }
        return oneLine.count > maximumTaskTitleLength ? oneLine.prefix(maximumTaskTitleLength - 1) + "…" : oneLine
    }
}

private struct ConversationLinkPresenterKey: EnvironmentKey {
    static let defaultValue: ConversationLinkPresenter? = nil
}

private struct ToasttyTranscriptOptionsKey: EnvironmentKey {
    static let defaultValue = ToasttyTranscriptOptions()
}

private struct ShowQuestionTerminalKey: EnvironmentKey {
    static let defaultValue: (@MainActor @Sendable () -> Void)? = nil
}

extension EnvironmentValues {
    /// The host's link presenter. `nil`, the default, draws every link as
    /// link text.
    public var conversationLinkPresenter: ConversationLinkPresenter? {
        get { self[ConversationLinkPresenterKey.self] }
        set { self[ConversationLinkPresenterKey.self] = newValue }
    }

    var toasttyTranscriptOptions: ToasttyTranscriptOptions {
        get { self[ToasttyTranscriptOptionsKey.self] }
        set { self[ToasttyTranscriptOptionsKey.self] = newValue }
    }

    /// A host with a local terminal can open it from an answerable question.
    public var showQuestionTerminal: (@MainActor @Sendable () -> Void)? {
        get { self[ShowQuestionTerminalKey.self] }
        set { self[ShowQuestionTerminalKey.self] = newValue }
    }
}

/// Marks the text of a chip, so the platform's text view can draw its
/// outline. The text keeps its link.
enum ConversationChipAttribute: AttributedStringKey {
    typealias Value = ConversationLinkChip
    static let name = "toastty.conversationChip"
}

/// Marks a chip's dot that the platform's text view replaces with a
/// spinner. The dot stays in the text, so the chip keeps its size and line
/// height. A text view that draws no spinner shows the dot.
enum ConversationChipSpinnerAttribute: AttributedStringKey {
    typealias Value = Bool
    static let name = "toastty.conversationChipSpinner"
}

enum ConversationLinkDecoration {
    /// Draws each link the presenter answers for: as a chip, or as plain
    /// text. Other links, and text with no links, come back unchanged.
    @MainActor
    static func apply(_ content: AttributedString, presenter: ConversationLinkPresenter?) -> AttributedString {
        guard let presenter, content.runs.contains(where: { $0.link != nil }) else { return content }
        var result = AttributedString()
        // A link with inline styles spans several runs. Each chip is drawn
        // once, at the link's first run.
        var replacedLink: URL?
        for run in content.runs {
            guard let url = run.link, let presentation = presenter.presentation(url) else {
                replacedLink = nil
                result.append(AttributedString(content[run.range]))
                continue
            }
            switch presentation {
            case .plainText:
                replacedLink = nil
                var piece = AttributedString(content[run.range])
                piece.link = nil
                result.append(piece)
            case .chip(let chip):
                guard replacedLink != url else { continue }
                replacedLink = url
                result.append(chipText(chip, url: url))
            }
        }
        return result
    }

    /// Text that is shown as typed, such as the user's own message, with
    /// each inline link that the presenter draws as a chip in its place.
    /// Every other character, also of a link the presenter does not draw
    /// as a chip, stays as typed.
    @MainActor
    static func applyChips(toPlainText text: String, presenter: ConversationLinkPresenter?) -> AttributedString {
        guard let presenter else { return AttributedString(text) }
        let links = ConversationInlineLinks.scan(text)
        guard links.isEmpty == false else { return AttributedString(text) }
        var result = AttributedString()
        var position = text.startIndex
        for link in links {
            guard case .chip(let chip)? = presenter.presentation(link.url) else { continue }
            result.append(AttributedString(String(text[position..<link.range.lowerBound])))
            result.append(chipText(chip, url: link.url))
            position = link.range.upperBound
        }
        result.append(AttributedString(String(text[position...])))
        return result
    }

    /// The chip's text: its mark, title and detail. No-break spaces keep
    /// the chip on one line where the line allows it, and pad its outline.
    private static func chipText(_ chip: ConversationLinkChip, url: URL) -> AttributedString {
        let noBreakSpace = "\u{00A0}"
        func piece(_ string: String, color: Color) -> AttributedString {
            var text = AttributedString(string)
            text.foregroundColor = color
            text.link = url
            text[ConversationChipAttribute.self] = chip
            return text
        }
        let title = chip.title.replacingOccurrences(of: " ", with: noBreakSpace)
        var text = piece(noBreakSpace, color: chip.markColor.color)
        var mark = piece("●", color: chip.markColor.color)
        if chip.showsActivity { mark[ConversationChipSpinnerAttribute.self] = true }
        text.append(mark)
        text.append(piece(noBreakSpace, color: chip.markColor.color))
        text.append(piece(title, color: ConversationDesignTokens.primaryText))
        if let detail = chip.detail, detail.isEmpty == false {
            text.append(piece(
                "\(noBreakSpace)·\(noBreakSpace)\(detail.replacingOccurrences(of: " ", with: noBreakSpace))",
                color: ConversationDesignTokens.secondaryText
            ))
        }
        text.append(piece(noBreakSpace, color: ConversationDesignTokens.primaryText))
        return text
    }
}

extension View {
    /// Mac buttons get a bezel unless a style says otherwise. The iPhone
    /// keeps its default style.
    @ViewBuilder
    func conversationPlainButtonOnMac() -> some View {
        #if os(macOS)
        buttonStyle(.plain)
        #else
        self
        #endif
    }
}
