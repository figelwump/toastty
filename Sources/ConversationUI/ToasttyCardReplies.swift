import Foundation
import RemoteProtocol

// MARK: - The replies

/// The user's replies to the coordinator's cards. A Reply on a card is an
/// action on it: once the reply is sent, the card's row above the message
/// field leaves, until the coordinator sends a new card for the same task and
/// kind.
///
/// The conversation holds the replies, so they count also after a relaunch
/// and from another device. A reply counts from its Send, as an answer to an
/// offer does: a message that waits for the coordinator's prompt, or that is
/// typed and not in the conversation yet, counts too, and one that the user
/// takes back no longer does.
///
/// A reply names its card by its quote. A whole message names its one card
/// that can wait; in a message with several, Reply quotes the card itself
/// (`CoordinatorMessageHeader.cardQuote`). A quote that names no card
/// surely, such as a whole message with several cards, names none: a row
/// that leaves without the user's action is worse than one that stays.
public struct ToasttyCardReplies: Equatable, Sendable {
    struct Reply: Equatable, Sendable {
        /// The quoted message, as the reply's lines give it back.
        var quote: String
        /// When the coordinator wrote the quoted message, as the replying
        /// device wrote the time.
        var time: String?
        /// When the conversation got the reply. `nil` for a message that
        /// waits or is not in the conversation yet: it comes after every
        /// message that is.
        var sentAt: Date?
    }

    private(set) var replies: [Reply] = []

    public init() {}

    /// The replies in `events`, which are in the conversation's order.
    public init(events: [ConversationEvent]) {
        for event in events {
            guard case .userMessage(let payload) = event.payload,
                  let parts = CoordinatorMessageHeader.replyParts(of: payload.text) else { continue }
            replies.append(Reply(quote: parts.quote, time: parts.time, sentAt: event.timestamp))
        }
    }

    /// These replies with those of the messages that wait or that the
    /// conversation does not show yet, as Toastty types them.
    public func adding(waitingMessages: [String]) -> Self {
        var result = self
        for text in waitingMessages {
            guard let parts = CoordinatorMessageHeader.replyParts(of: text) else { continue }
            result.replies.append(Reply(quote: parts.quote, time: parts.time, sentAt: nil))
        }
        return result
    }

    public var isEmpty: Bool { replies.isEmpty }

    // MARK: Cards

    /// `messages`, oldest first, with the cards that a reply names among
    /// their `repliedCardIDs`. `timeText` writes a time as the chat does, as
    /// a reply's first line names its message.
    public func marking(
        _ messages: [ToasttyCardMessage], timeText: @escaping (Date) -> String = CoordinatorChatTranscript.timeText
    ) -> [ToasttyCardMessage] {
        guard replies.isEmpty == false, messages.isEmpty == false else { return messages }
        var result = messages
        var index = Index(messages: messages, timeText: timeText)
        for reply in replies {
            guard let (message, cardIDs) = index.target(of: reply) else { continue }
            result[message].repliedCardIDs.formUnion(cardIDs)
        }
        return result
    }

    /// The message among `messages` that a card's quote names, for a click on
    /// the quote. `nil` for a quote of a whole message, which the chat finds
    /// by its text, and for one that names no message surely.
    static func quotedMessage(
        quote: String, time: String?, sentAt: Date, among messages: [ToasttyCardMessage],
        timeText: @escaping (Date) -> String
    ) -> ToasttyCardMessage? {
        guard CoordinatorMessageHeader.cardQuoteParts(of: quote) != nil else { return nil }
        var index = Index(messages: messages, timeText: timeText)
        return index.target(of: Reply(quote: quote, time: time, sentAt: sentAt)).map { messages[$0.message] }
    }

    // MARK: Permission requests

    /// Whether the user replied to a task's permission request: a reply that
    /// quotes the task's question (`taskQuestionQuote`) with the time that
    /// the task asked it, as the request's Reply writes it. So a reply that
    /// waits names this request, and not the same question that the task
    /// asks again later. A reply without a time counts when it came after
    /// the question.
    public func repliedToQuestion(
        of taskID: UUID, question: String, askedAt: Date,
        timeText: (Date) -> String = CoordinatorChatTranscript.timeText
    ) -> Bool {
        let words = Self.words(CoordinatorMessageHeader.quoteText(question))
        let asked = CoordinatorMessageHeader.replyTime(timeText(askedAt))
        return replies.contains { reply in
            guard let quoted = CoordinatorMessageHeader.cardQuoteParts(of: reply.quote),
                  quoted.form == .taskQuestion, quoted.taskID == taskID,
                  Self.words(quoted.text) == words else { return false }
            if let time = reply.time { return time == asked }
            return reply.sentAt.map { $0 > askedAt } ?? true
        }
    }

    /// The text without its line breaks and repeated spaces.
    private static func words(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    // MARK: Which card a reply names

    /// The messages by what a reply can name them with, read as a reply
    /// needs it.
    private struct Index {
        let messages: [ToasttyCardMessage]
        let timeText: (Date) -> String
        private var byQuote: [String: [Int]]?
        private var byCard: [CardKey: [Int]]?
        private var times: [Int: String] = [:]

        struct CardKey: Hashable {
            var taskID: UUID
            var kind: CoordinatorMessageCard.Kind
        }

        init(messages: [ToasttyCardMessage], timeText: @escaping (Date) -> String) {
            self.messages = messages
            self.timeText = timeText
        }

        /// The message that `reply` quotes, and the cards of it that the
        /// reply names.
        mutating func target(of reply: Reply) -> (message: Int, cardIDs: [String])? {
            if let quoted = CoordinatorMessageHeader.cardQuoteParts(of: reply.quote) {
                // A quote of the task's question with no time is a
                // permission request's, from an earlier build: it answers no
                // card.
                guard quoted.form == .card || reply.time != nil else { return nil }
                let key = CardKey(taskID: quoted.taskID, kind: quoted.kind)
                var candidates = cards()[key, default: []].filter { isBefore($0, reply) }
                // A card's quote has the card's words: only a message whose
                // card has them is the one. Toastty types image names in
                // code spans, which the conversation keeps.
                if quoted.form == .card {
                    candidates = candidates.filter { index in
                        messages[index].cards.contains { card in
                            card.taskID == key.taskID && card.kind == key.kind
                                && (CoordinatorMessageHeader.quoteText(card.text) == quoted.text
                                    || CoordinatorMessageHeader.typedQuoteText(card.text) == quoted.text)
                        }
                    }
                }
                guard let message = choose(candidates, time: reply.time) else { return nil }
                let cardIDs = messages[message].cards.filter { $0.taskID == key.taskID && $0.kind == key.kind }.map(\.id)
                return (message, cardIDs)
            }
            let candidates = quotes()[reply.quote, default: []].filter { isBefore($0, reply) }
            guard let message = choose(candidates, time: reply.time) else { return nil }
            // A whole message names its card only when it has one that can
            // wait.
            let asking = messages[message].askingCards
            guard asking.count == 1 else { return nil }
            return (message, [asking[0].id])
        }

        /// The one message with the reply's time, else the one candidate.
        /// Two with that time name none: the coordinator can repeat a card
        /// in the minute after the user pressed Reply. The time is the
        /// replying device's: another device can write it in another form.
        private mutating func choose(_ candidates: [Int], time: String?) -> Int? {
            if let time {
                let timed = candidates.filter { self.time(of: $0) == time }
                if timed.isEmpty == false { return timed.count == 1 ? timed[0] : nil }
            }
            return candidates.count == 1 ? candidates[0] : nil
        }

        private func isBefore(_ index: Int, _ reply: Reply) -> Bool {
            reply.sentAt.map { messages[index].timestamp <= $0 } ?? true
        }

        private mutating func time(of index: Int) -> String {
            if let time = times[index] { return time }
            let time = CoordinatorMessageHeader.replyTime(timeText(messages[index].timestamp))
            times[index] = time
            return time
        }

        /// Each message by its text as a reply quotes it, also as Toastty
        /// types it, with image names in code spans.
        private mutating func quotes() -> [String: [Int]] {
            if let byQuote { return byQuote }
            var index: [String: [Int]] = [:]
            for (position, message) in messages.enumerated() where message.askingCards.count == 1 {
                let (quoted, typed) = QuoteTexts.shared.texts(of: message.text)
                index[quoted, default: []].append(position)
                if typed != quoted { index[typed, default: []].append(position) }
            }
            byQuote = index
            return index
        }

        /// Each message by the task and kind of each of its cards.
        private mutating func cards() -> [CardKey: [Int]] {
            if let byCard { return byCard }
            var index: [CardKey: [Int]] = [:]
            for (position, message) in messages.enumerated() {
                var keys: Set<CardKey> = []
                for card in message.askingCards {
                    guard let kind = card.kind, keys.insert(CardKey(taskID: card.taskID, kind: kind)).inserted else { continue }
                    index[CardKey(taskID: card.taskID, kind: kind), default: []].append(position)
                }
            }
            byCard = index
            return index
        }
    }
}

// MARK: - Quote texts

/// Each message's text as a reply quotes it, kept by the message's text.
/// The chat finds the replied cards again at each change of the
/// conversation and of the waiting messages, for every message with a card:
/// working the quotes out each time held the main thread for up to seconds
/// in a long coordinator chat, on each Enter.
private final class QuoteTexts: @unchecked Sendable {
    static let shared = QuoteTexts()

    // The typed quote's image-path rules can distinguish Unicode spellings
    // that compare equal as Swift Strings. Cache the exact input bytes.
    private struct Key: Hashable {
        let text: String

        func hash(into hasher: inout Hasher) {
            var text = text
            text.withUTF8 { hasher.combine(bytes: UnsafeRawBufferPointer($0)) }
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            var left = lhs.text, right = rhs.text
            return left.withUTF8 { left in
                right.withUTF8 { right in
                    guard left.count == right.count else { return false }
                    guard let l = left.baseAddress, let r = right.baseAddress else { return left.isEmpty }
                    return l == r || memcmp(l, r, left.count) == 0
                }
            }
        }
    }

    /// A bound on the texts kept: more than a chat's messages with cards.
    private static let limit = 4_096
    private let lock = NSLock()
    private var texts: [Key: (quoted: String, typed: String)] = [:]

    func texts(of message: String) -> (quoted: String, typed: String) {
        let key = Key(text: message)
        lock.lock()
        let kept = texts[key]
        lock.unlock()
        if let kept { return kept }
        let made = (
            quoted: CoordinatorMessageHeader.quoteText(message),
            typed: CoordinatorMessageHeader.typedQuoteText(message)
        )
        lock.lock()
        if texts.count >= Self.limit { texts.removeAll(keepingCapacity: true) }
        texts[key] = made
        lock.unlock()
        return made
    }
}

// MARK: - What Reply on a card quotes

extension ToasttyMessageCards {
    /// What Reply on `card` quotes in a message with more than one card that
    /// can wait: the card, so that the reply names it, for the coordinator
    /// and for the rows. A question card quotes the task's question, as one
    /// without choices does. `nil` quotes the whole message, as in a message
    /// with one such card.
    @MainActor
    static func replyQuote(
        for card: CoordinatorMessageCard, task: RemoteTaskSummary, taskQuestion: String? = nil, messageText: String
    ) -> String? {
        guard let kind = card.kind, ToasttyCardMessage.asks(kind), askingCardCount(in: messageText) > 1 else { return nil }
        if kind == .question, let taskQuestion {
            return CoordinatorMessageHeader.taskQuestionQuote(taskID: task.id, title: task.title, question: taskQuestion)
        }
        return CoordinatorMessageHeader.cardQuote(kind: kind, taskID: task.id, title: task.title, text: card.text)
    }

    /// How many cards of the message can ask the user for something.
    @MainActor
    private static func askingCardCount(in text: String) -> Int {
        ToasttyMarkdownParser.cachedBlocks(text).reduce(0) { count, block in
            guard case .cards(let group) = block.style else { return count }
            return count + group.cards.count { $0.kind.map(ToasttyCardMessage.asks) ?? false }
        }
    }
}
