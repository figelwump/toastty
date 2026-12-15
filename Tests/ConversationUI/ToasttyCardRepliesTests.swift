@testable import ConversationUI
import Foundation
import RemoteProtocol
import XCTest

/// A card's row above the message field leaves after any action on the card:
/// an answer, a merge that runs, and a sent Reply. Both test targets compile
/// this file.
///
/// Failure modes covered: a row that stays after a reply, or that stays
/// while a merge runs; a reply that ends the row of another card of its
/// message, or of a card that the coordinator sent after it; a whole message
/// with several cards that ends any row; a reply that counts before it is
/// sent, or still counts once the user took it back; a merge that stopped
/// and leaves its row away; a permission request that leaves for a reply to
/// another question, or to an older one; a row that an only-showing action
/// ends; a quote of one card that the chat cannot find; a reply from a device
/// that writes times in another form that names no card, or a wrong one; the
/// Mac's list and the phone's loaded chat that lose a reply.
@MainActor
final class ToasttyCardRepliesTests: XCTestCase {
    private static let runID = RemoteProjectionRunID(rawValue: UUID(uuidString: "0B9C8D4E-1F00-4A5B-9C6D-7E8F90A1B2C3")!)
    private static let conversationID = RemoteConversationID(rawValue: UUID(uuidString: "5D2E7C1A-3B4F-4E6D-8A9B-0C1D2E3F4A5B")!)
    /// Messages are 10 minutes apart, so each has its own time in a reply.
    private static func time(_ sequence: UInt64) -> Date {
        Date(timeIntervalSince1970: 1_800_000_000 + Double(sequence) * 600)
    }

    private static func messageEvent(_ sequence: UInt64, _ cards: [String], words: String = "Words.") -> ConversationEvent {
        ConversationEvent(
            conversationID: conversationID, sequence: sequence, eventID: "event-\(sequence)", timestamp: time(sequence),
            provider: .claude,
            payload: .assistantMessage(ConversationAssistantMessagePayload(
                text: "\(words)\n\n```toastty-cards\n[\(cards.joined(separator: ","))]\n```", phase: .final
            ))
        )
    }

    private static func message(_ sequence: UInt64, _ cards: [String], words: String = "Words.") throws -> ToasttyCardMessage {
        try XCTUnwrap(ToasttyCardMessage(
            event: messageEvent(sequence, cards, words: words), projectionRunID: runID, projectionGeneration: 1
        ))
    }

    private static func card(_ id: String, _ task: RemoteTaskSummary, _ kind: String, text: String = "Words.", more: String = "") -> String {
        #"{"id": "\#(id)", "task": "\#(task.id.uuidString)", "kind": "\#(kind)", "text": "\#(text)"\#(more)}"#
    }

    private static func task(
        _ title: String, pullRequest: Int? = nil, attention: RemoteTaskAttention? = nil,
        question: RemoteTaskQuestion? = nil, mergeControl: RemoteTaskMergeControl? = nil
    ) -> RemoteTaskSummary {
        RemoteTaskSummary(
            id: UUID(), title: title, group: .needsYou, statusLine: "", stageTitle: "", stageReason: "",
            pullRequest: pullRequest.map {
                RemoteTaskPullRequest(number: $0, url: URL(string: "https://github.com/example/toastty/pull/\($0)")!, state: .open)
            },
            activityAt: Date(timeIntervalSince1970: 0), mergeControl: mergeControl, attention: attention,
            question: question
        )
    }

    private static func cards(_ tasks: [RemoteTaskSummary]) -> ToasttyMessageCards {
        ToasttyMessageCards(
            tasks: Dictionary(uniqueKeysWithValues: tasks.map { ($0.id, $0) }), canActOnTasks: true,
            actions: ToasttyMessageCardActions(run: { _, _, _ in })
        )
    }

    /// The text that Reply on `card` of `message` types, as the card's button
    /// asks the host for it, with `answer` after the quote.
    private static func replyText(
        to card: String, in message: ToasttyCardMessage, task: RemoteTaskSummary, answer: String = "Not yet."
    ) throws -> String {
        let block = try XCTUnwrap(message.cards.first { $0.id == card })
        // As the card's view asks: a question card for its task's question.
        var question: ToasttyQuestionCard?
        if case .question(let card) = ToasttyMessageCardPresentation.make(block, task: task, canActOnTasks: true) { question = card }
        let quote = question?.replyQuote
            ?? ToasttyMessageCards.replyQuote(for: block, task: task, taskQuestion: question?.taskQuestion, messageText: message.text)
            ?? message.text
        let request = ToasttyMessageReplyRequest(rowID: message.rowID, text: quote, timestamp: message.timestamp)
        return CoordinatorReplyTarget(request).message(text: answer)
    }

    private static func userEvent(_ sequence: UInt64, _ text: String) -> ConversationEvent {
        ConversationEvent(
            conversationID: conversationID, sequence: sequence, eventID: "event-\(sequence)",
            timestamp: time(sequence).addingTimeInterval(30), provider: .claude,
            payload: .userMessage(ConversationUserMessagePayload(text: text))
        )
    }

    private static func titles(_ messages: [ToasttyCardMessage], _ tasks: [RemoteTaskSummary]) -> [String] {
        cards(tasks).waitingRows(in: messages).map(\.title)
    }

    // MARK: - Reply

    /// A message with one card that can wait keeps the whole message as the
    /// quote, and the reply ends that card's row. A note in the message does
    /// not count.
    func testAReplyToTheOneCardOfAMessageEndsItsRow() throws {
        let review = Self.task("Saved-state lock", pullRequest: 611)
        let other = Self.task("Sign-in retry", pullRequest: 612)
        let messages = [
            try Self.message(1, [Self.card("note", review, "note"), Self.card("review", review, "review")]),
            try Self.message(2, [Self.card("other", other, "review")]),
        ]
        let reply = try Self.replyText(to: "review", in: messages[0], task: review)
        XCTAssertEqual(CoordinatorMessageHeader.replyParts(of: reply)?.quote, CoordinatorMessageHeader.quoteText(messages[0].text))

        let marked = ToasttyCardReplies(events: [Self.userEvent(3, reply)]).marking(messages)
        XCTAssertEqual(marked.map(\.repliedCardIDs), [["review"], []])
        XCTAssertEqual(Self.titles(marked, [review, other]), ["Sign-in retry"])
        XCTAssertEqual(Self.cards([review, other]).repliedRowIDs(in: marked).map(\.taskID), [review.id])
    }

    func testTypedQuoteCacheKeepsCanonicallyEquivalentMessagesSeparate() throws {
        let review = Self.task("Image review", pullRequest: 611)
        let card = Self.card("review", review, "review")
        let first = try Self.message(1, [card], words: #"Image K:\folder\logo.png"#)
        let second = try Self.message(2, [card], words: #"Image K:\folder\logo.png"#)
        XCTAssertEqual(first.text, second.text, "Swift treats K and the Kelvin sign as equivalent")

        let firstTyped = CoordinatorMessageHeader.typedQuoteText(first.text)
        let secondTyped = CoordinatorMessageHeader.typedQuoteText(second.text)
        XCTAssertNotEqual(firstTyped, secondTyped, "The image-path rule distinguishes ASCII drive letters")

        // Warm the cache with the ASCII message, then match the distinct typed quote.
        let firstReply = CoordinatorReplyTarget(text: firstTyped, time: nil).message(text: "First.")
        let firstMarked = ToasttyCardReplies(events: [Self.userEvent(1, firstReply)]).marking([first])
        XCTAssertEqual(firstMarked.map(\.repliedCardIDs), [["review"]])
        let secondReply = CoordinatorReplyTarget(text: secondTyped, time: nil).message(text: "Second.")
        let secondMarked = ToasttyCardReplies(events: [Self.userEvent(3, secondReply)]).marking([first, second])
        XCTAssertEqual(secondMarked.map(\.repliedCardIDs), [[], ["review"]])
    }

    /// In a message with two cards that can wait, Reply quotes its own card,
    /// and only that card's row leaves. A quote of the whole message, as
    /// from an older build, names neither card.
    func testAReplyToOneCardOfSeveralEndsOnlyItsRow() throws {
        let first = Self.task("Saved-state lock", pullRequest: 611)
        let second = Self.task("Sign-in retry", pullRequest: 612)
        let message = try Self.message(1, [
            Self.card("first", first, "review", text: "Checks pass."), Self.card("second", second, "review", text: "Ready."),
        ])
        let reply = try Self.replyText(to: "second", in: message, task: second)
        XCTAssertEqual(
            CoordinatorMessageHeader.replyParts(of: reply)?.quote,
            "Review card for [Sign-in retry](toastty://task/\(second.id.uuidString)): Ready."
        )
        let marked = ToasttyCardReplies(events: [Self.userEvent(2, reply)]).marking([message])
        XCTAssertEqual(marked.map(\.repliedCardIDs), [["second"]])
        XCTAssertEqual(Self.titles(marked, [first, second]), ["Saved-state lock"])

        let whole = CoordinatorReplyTarget(
            ToasttyMessageReplyRequest(rowID: message.rowID, text: message.text, timestamp: message.timestamp)
        ).message(text: "Both?")
        XCTAssertEqual(ToasttyCardReplies(events: [Self.userEvent(2, whole)]).marking([message]).map(\.repliedCardIDs), [[]])
    }

    /// A reply counts from its Send: while it waits for the coordinator's
    /// prompt, the row is away. The user takes it back, and the row is
    /// there again. A Reply that the user cancels sends nothing.
    func testAWaitingReplyCountsUntilTheUserTakesItBack() throws {
        let review = Self.task("Saved-state lock", pullRequest: 611)
        let messages = [try Self.message(1, [Self.card("review", review, "review")])]
        let reply = try Self.replyText(to: "review", in: messages[0], task: review)

        let waiting = ToasttyCardReplies().adding(waitingMessages: ["Something else", reply])
        XCTAssertEqual(Self.titles(waiting.marking(messages), [review]), [])
        XCTAssertEqual(Self.titles(ToasttyCardReplies().adding(waitingMessages: []).marking(messages), [review]), ["Saved-state lock"])
        XCTAssertTrue(ToasttyCardReplies().adding(waitingMessages: ["Not a reply"]).isEmpty)
    }

    /// A new card for the same task and kind after the reply asks again: its
    /// row joins as a new one. A card that came after the click on Reply and
    /// before the Send keeps its row: the reply quotes the card before it.
    func testANewCardAfterTheReplyAsksAgain() throws {
        let review = Self.task("Saved-state lock", pullRequest: 611)
        let other = Self.task("Sign-in retry", pullRequest: 612)
        let first = try Self.message(1, [Self.card("review", review, "review", text: "Ready.")])
        let between = try Self.message(2, [Self.card("other", other, "review")])
        let reply = try Self.replyText(to: "review", in: first, task: review)
        let again = try Self.message(4, [Self.card("review-again", review, "review", text: "Checks pass now.")])
        let events = [Self.userEvent(3, reply)]

        let replied = ToasttyCardReplies(events: events).marking([first, between])
        XCTAssertEqual(Self.titles(replied, [review, other]), ["Sign-in retry"])
        let asked = ToasttyCardReplies(events: events).marking([first, between, again])
        let rows = Self.cards([review, other]).waitingRows(in: asked)
        XCTAssertEqual(rows.map(\.title), ["Sign-in retry", "Saved-state lock"])
        XCTAssertEqual(rows.last?.since, again.timestamp, "The row is a new ask")
        XCTAssertTrue(Self.cards([review, other]).repliedRowIDs(in: asked).isEmpty)

        // The new card came before the Send. The reply names the first card.
        let sentLate = ToasttyCardReplies(events: [Self.userEvent(5, reply)]).marking([first, between, again])
        XCTAssertEqual(sentLate.map(\.repliedCardIDs), [["review"], [], []])
        XCTAssertEqual(Self.cards([review, other]).waitingRows(in: sentLate).last?.card?.card.id, "review-again")
    }

    /// A reply from another device can write the message's time in another
    /// form. Then the card's words, or the one question card that the task
    /// has, name the message; with neither, no row leaves.
    func testAReplyWithATimeInAnotherFormNamesItsCardOnlySurely() throws {
        let review = Self.task("Saved-state lock", pullRequest: 611)
        let other = Self.task("Sign-in retry", pullRequest: 612)
        let first = try Self.message(1, [Self.card("a", review, "review", text: "Old."), Self.card("b", other, "review")])
        let second = try Self.message(2, [Self.card("c", review, "review", text: "New."), Self.card("d", other, "review")])
        let otherTime = "14.05 Uhr"
        func reply(_ text: String, time: String? = otherTime) -> String {
            let quote = CoordinatorMessageHeader.cardQuote(kind: .review, taskID: review.id, title: "Saved-state lock", text: text)
            return CoordinatorReplyTarget(text: CoordinatorMessageHeader.quoteText(quote), time: time).message(text: "Hm.")
        }
        func replied(_ text: String, sent sequence: UInt64 = 3, in messages: [ToasttyCardMessage]) -> [Set<String>] {
            ToasttyCardReplies(events: [Self.userEvent(sequence, text)]).marking(messages).map(\.repliedCardIDs)
        }
        XCTAssertEqual(replied(reply("Old."), in: [first, second]), [["a"], []])
        XCTAssertEqual(replied(reply("New."), in: [first, second]), [[], ["c"]])
        XCTAssertEqual(replied(reply("Edited."), in: [first, second]), [[], []])
        XCTAssertEqual(replied(reply("Edited.", time: nil), in: [first]), [[]], "A card's words must match")
        // A reply that the conversation has before the message names it not.
        XCTAssertEqual(replied(reply("New."), sent: 1, in: [first, second]), [[], []])

        // A question card's quote is the task's question: the one question
        // card of the task names its message; two name none.
        let requestID = UUID()
        let asking = Self.task("Badge count", question: RemoteTaskQuestion(id: requestID, text: "Which count?"))
        let fields = #", "request": "\#(requestID.uuidString)", "choices": ["Tasks", "Sessions"]"#
        let one = try Self.message(1, [Self.card("q1", asking, "question", more: fields), Self.card("r1", review, "review")])
        let two = try Self.message(2, [Self.card("q2", asking, "question", more: fields), Self.card("r2", review, "review")])
        let question = CoordinatorMessageHeader.taskQuestionQuote(taskID: asking.id, title: "Badge count", question: "Which count?")
        let answer = CoordinatorReplyTarget(text: question, time: otherTime).message(text: "Tasks only.")
        XCTAssertEqual(replied(answer, in: [one]), [["q1"]])
        XCTAssertEqual(replied(answer, in: [one, two]), [[], []])
        let atItsTime = CoordinatorReplyTarget(
            text: question, time: CoordinatorMessageHeader.replyTime(CoordinatorChatTranscript.timeText(one.timestamp))
        ).message(text: "Tasks only.")
        XCTAssertEqual(replied(atItsTime, in: [one, two]), [["q1"], []])
        XCTAssertEqual(
            try Self.replyText(to: "q1", in: one, task: asking).components(separatedBy: "\n")[1],
            "> [Badge count](toastty://task/\(asking.id.uuidString)) asks: Which count?",
            "In a message with several cards, a question card quotes the task's question"
        )
    }

    /// The Mac's list names the replies that the phone has not loaded; the
    /// loaded chat keeps them for a message in both.
    func testTheMacsListAndTheLoadedChatKeepTheReplies() throws {
        let review = Self.task("Saved-state lock", pullRequest: 611)
        let loaded = try Self.message(1, [Self.card("review", review, "review")])
        let listed = try XCTUnwrap(ToasttyCardMessage(
            rowID: loaded.rowID, timestamp: loaded.timestamp, text: loaded.text, repliedCardIDs: ["review"]
        ))
        XCTAssertEqual(ToasttyCardMessage.merging(listed: [listed], loaded: [loaded]).map(\.repliedCardIDs), [["review"]])
        XCTAssertEqual(Self.titles(ToasttyCardMessage.merging(listed: [listed], loaded: [loaded]), [review]), [])
    }

    // MARK: - Merge

    /// A review asks nothing while its merge runs: its row says so until it
    /// goes. A merge that stops without a merged pull request asks again.
    func testAMergeEndsTheReviewsRowWhileItRuns() throws {
        var review = Self.task("Saved-state lock", pullRequest: 611)
        let messages = [try Self.message(1, [Self.card("review", review, "review")])]
        let state = ToasttyWaitingCardRowsState()
        let start = Self.time(2)
        func update(at offset: TimeInterval) {
            let cards = Self.cards([review])
            state.update(waiting: cards.waitingRows(in: messages), ending: { $0.card.flatMap(cards.ending) }, now: start + offset)
        }
        update(at: 0)
        XCTAssertEqual(state.rows.map(\.detail), ["PR #611"])

        review.mergeControl = RemoteTaskMergeControl(kind: .merging, title: "Merging PR #611…")
        update(at: 0)
        XCTAssertEqual(state.rows.map(\.detail), ["Merging PR #611…"])
        XCTAssertTrue(state.rows[0].isAnswered)
        state.dropAnswered(now: start + ToasttyWaitingCardRowsState.answeredTime)
        XCTAssertEqual(state.rowCount, 0)

        review.mergeControl = RemoteTaskMergeControl(kind: .merge, title: "Merge PR #611")
        update(at: 5)
        XCTAssertEqual(state.rows.map(\.detail), ["PR #611"])
    }

    // MARK: - The rows

    /// The row of a card that got a reply says so until the pointer leaves
    /// the rows. Opening, closing and Show in chat leave it as it is.
    func testARepliedRowSaysSoAndShowingACardKeepsItsRow() throws {
        let review = Self.task("Saved-state lock", pullRequest: 611)
        let messages = [try Self.message(1, [Self.card("review", review, "review")])]
        let cards = Self.cards([review])
        let state = ToasttyWaitingCardRowsState()
        let start = Self.time(2)
        func update(_ messages: [ToasttyCardMessage]) {
            let replied = cards.repliedRowIDs(in: messages)
            state.update(
                waiting: cards.waitingRows(in: messages),
                ending: { row in row.card.flatMap(cards.ending) ?? (replied.contains(row.id) ? ToasttyMessageCards.repliedEnding : nil) },
                now: start
            )
        }
        update(messages)
        let id = try XCTUnwrap(state.rows.first?.id)
        state.pointerMoved(inside: true, now: start)
        state.toggle(id, now: start)
        state.toggle(id, now: start)
        state.toggle(id, now: start)
        state.close(now: start)
        update(messages)
        XCTAssertEqual(state.rows.map(\.detail), ["PR #611"])

        let reply = try Self.replyText(to: "review", in: messages[0], task: review)
        update(ToasttyCardReplies(events: [Self.userEvent(2, reply)]).marking(messages))
        XCTAssertEqual(state.rows.map(\.detail), ["Replied"])
        state.pointerMoved(inside: false, now: start)
        state.dropAnswered(now: start + ToasttyWaitingCardRowsState.answeredTime)
        XCTAssertEqual(state.rowCount, 0)
    }

    // MARK: - Permission requests

    /// A permission request's Reply quotes the task and its question, with
    /// the time that the task asked it. It ends that request, and not the same
    /// question asked again while the reply waits. A reply from an earlier
    /// build has no time: it ends the request that the task asked before it.
    func testAReplyToAPermissionRequestEndsOnlyThatQuestion() throws {
        let question = Self.task("Old worktrees", question: RemoteTaskQuestion(id: UUID(), text: "Remove `old`?"))
        let taskID = question.id
        let askedAt = Self.time(1)
        let quote = CoordinatorMessageHeader.taskQuestionQuote(taskID: taskID, title: "Old worktrees", question: "Remove\n`old`?")
        func reply(askedAt: Date?) -> String {
            CoordinatorReplyTarget(
                text: CoordinatorMessageHeader.quoteText(quote),
                time: askedAt.map { CoordinatorMessageHeader.replyTime(CoordinatorChatTranscript.timeText($0)) }
            ).message(text: "Only one.")
        }
        let sent = ToasttyCardReplies(events: [Self.userEvent(2, reply(askedAt: askedAt))])
        XCTAssertTrue(sent.repliedToQuestion(of: taskID, question: "Remove  `old`?", askedAt: askedAt))
        XCTAssertFalse(sent.repliedToQuestion(of: taskID, question: "Remove `new`?", askedAt: askedAt))
        XCTAssertFalse(sent.repliedToQuestion(of: UUID(), question: "Remove `old`?", askedAt: askedAt))
        XCTAssertFalse(sent.repliedToQuestion(of: taskID, question: "Remove `old`?", askedAt: Self.time(3)), "asked again")
        let waiting = ToasttyCardReplies().adding(waitingMessages: [reply(askedAt: askedAt)])
        XCTAssertTrue(waiting.repliedToQuestion(of: taskID, question: "Remove `old`?", askedAt: askedAt))
        XCTAssertFalse(waiting.repliedToQuestion(of: taskID, question: "Remove `old`?", askedAt: Self.time(9)),
                       "The same question asked again while the reply waits")

        let older = ToasttyCardReplies(events: [Self.userEvent(2, reply(askedAt: nil))])
        XCTAssertTrue(older.repliedToQuestion(of: taskID, question: "Remove `old`?", askedAt: askedAt))
        XCTAssertFalse(older.repliedToQuestion(of: taskID, question: "Remove `old`?", askedAt: Self.time(3)))
        // Without a time, it answers no question card.
        let message = try Self.message(1, [Self.card("q", question, "question")])
        XCTAssertEqual(older.marking([message]).map(\.repliedCardIDs), [[]])
    }

    /// The coordinator repeats a card with the same words in the same minute:
    /// the reply's quote cannot tell them apart, so it names neither.
    func testARepeatedCardInTheSameMinuteNamesNoCard() throws {
        let first = Self.task("Saved-state lock", pullRequest: 611)
        let second = Self.task("Sign-in retry", pullRequest: 612)
        let cards = [Self.card("a", first, "review", text: "Ready."), Self.card("b", second, "review")]
        let older = try Self.message(1, cards)
        let repeated = try XCTUnwrap(ToasttyCardMessage(
            event: ConversationEvent(
                conversationID: Self.conversationID, sequence: 2, eventID: "event-2", timestamp: older.timestamp + 20,
                provider: .claude, payload: .assistantMessage(ConversationAssistantMessagePayload(text: older.text, phase: .final))
            ),
            projectionRunID: Self.runID, projectionGeneration: 1
        ))
        let reply = try Self.replyText(to: "a", in: older, task: first)
        XCTAssertEqual(
            ToasttyCardReplies().adding(waitingMessages: [reply]).marking([older, repeated]).map(\.repliedCardIDs), [[], []]
        )
        XCTAssertEqual(Self.titles(ToasttyCardReplies().adding(waitingMessages: [reply]).marking([older, repeated]), [first, second]),
                       ["Saved-state lock", "Sign-in retry"])
    }

    /// Toastty types an image name in a code span, and the conversation keeps
    /// the reply so: the card's words still name it.
    func testACardsWordsWithAnImageNameStillNameIt() throws {
        let first = Self.task("Saved-state lock", pullRequest: 611)
        let second = Self.task("Sign-in retry", pullRequest: 612)
        let message = try Self.message(1, [
            Self.card("a", first, "review", text: "I replaced logo.png"), Self.card("b", second, "review"),
        ])
        let reply = try Self.replyText(to: "a", in: message, task: first)
        let typed = AgentPasteText.keepingImagePathsAsText(reply)
        XCTAssertNotEqual(typed, reply, "The name is typed in a code span")
        XCTAssertEqual(ToasttyCardReplies(events: [Self.userEvent(2, typed)]).marking([message]).map(\.repliedCardIDs), [["a"]])
    }

    // MARK: - The quote in the chat

    /// A click on a card's quote in the chat scrolls to the card's message,
    /// as a click on a whole message's quote does.
    func testTheQuoteOfACardFindsItsMessage() throws {
        let first = Self.task("Saved-state lock", pullRequest: 611)
        let second = Self.task("Sign-in retry", pullRequest: 612)
        let cards = [Self.card("first", first, "review"), Self.card("second", second, "review", text: "Ready.")]
        let events = [Self.messageEvent(1, cards), Self.messageEvent(2, cards, words: "Again.")]
        let older = try Self.message(1, cards)
        let newer = try Self.message(2, cards, words: "Again.")
        let replies = [
            try Self.replyText(to: "second", in: older, task: second),
            try Self.replyText(to: "first", in: newer, task: first),
            try Self.replyText(to: "first", in: Self.message(3, [Self.card("first", first, "review")]), task: first),
        ]
        let rows = ToasttyTranscriptRows.rows(
            from: events + replies.enumerated().map { Self.userEvent(UInt64(4 + $0), $1) },
            projectionRunID: Self.runID.rawValue, projectionGeneration: 1, interactions: .shownOnly,
            coordinatorMessages: CoordinatorChatTranscript.Messages(timeText: CoordinatorChatTranscript.timeText, attachedFiles: .byName)
        )
        let quoted = rows.compactMap { row -> String? in
            guard case .userMessage(_, _, _, let quote, _) = row.content else { return nil }
            return quote?.sourceRowID.map { "\($0.sequence)" } ?? "none"
        }
        XCTAssertEqual(quoted, ["1", "2", "none"])
    }
}
