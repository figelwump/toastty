@testable import ConversationUI
import Foundation
import RemoteProtocol
import XCTest

/// The coordinator's cards that wait for the user, as rows above the message
/// field: which cards get a row, their order, and how high the rows are.
/// Both test targets compile this file.
///
/// Failure modes covered: a row for an answered, closed or finished card, a
/// note, a release or a task that the host does not know; no row for a card
/// that waits; two rows for a card that the coordinator repeats, or a repeat
/// that moves its row; a new card that moves the other rows, or a row that
/// moves under the pointer or under an open card; an answered card that goes
/// while the pointer is over the rows, or that never goes; a row that stays
/// after its conversation is gone; an open card whose arrow moves because
/// the rows below it do not fit; a card twice, or none, when a device has it
/// from the Mac's list and from the loaded chat; an open card, or more than one
/// line, while an iPhone's keyboard is up.
@MainActor
final class ToasttyWaitingCardRowsTests: XCTestCase {
    private static let runID = RemoteProjectionRunID(rawValue: UUID(uuidString: "0B9C8D4E-1F00-4A5B-9C6D-7E8F90A1B2C3")!)
    private static let conversationID = RemoteConversationID(rawValue: UUID(uuidString: "5D2E7C1A-3B4F-4E6D-8A9B-0C1D2E3F4A5B")!)

    private static func message(_ sequence: UInt64, _ cards: [String]) throws -> ToasttyCardMessage {
        try XCTUnwrap(ToasttyCardMessage(
            event: ConversationEvent(
                conversationID: conversationID,
                sequence: sequence,
                eventID: "event-\(sequence)",
                timestamp: Date(timeIntervalSince1970: 1_800_000_000 + Double(sequence)),
                provider: .claude,
                payload: .assistantMessage(ConversationAssistantMessagePayload(
                    text: "Words.\n\n```toastty-cards\n[\(cards.joined(separator: ","))]\n```", phase: .final
                ))
            ),
            projectionRunID: runID, projectionGeneration: 1
        ))
    }

    private static func card(_ id: String, _ task: RemoteTaskSummary, _ kind: String, text: String = "Words.", more: String = "") -> String {
        #"{"id": "\#(id)", "task": "\#(task.id.uuidString)", "kind": "\#(kind)", "text": "\#(text)"\#(more)}"#
    }

    private static func task(
        _ title: String, group: RemoteTaskGroup = .needsYou, pullRequest: Int? = nil,
        state: RemoteTaskPullRequestState = .open, attention: RemoteTaskAttention? = nil,
        question: RemoteTaskQuestion? = nil, answers: [RemoteTaskQuestionAnswer] = [],
        mergeControl: RemoteTaskMergeControl? = nil
    ) -> RemoteTaskSummary {
        RemoteTaskSummary(
            id: UUID(), title: title, group: group, statusLine: "", stageTitle: "", stageReason: "",
            pullRequest: pullRequest.map {
                RemoteTaskPullRequest(number: $0, url: URL(string: "https://github.com/example/toastty/pull/\($0)")!, state: state)
            },
            activityAt: Date(timeIntervalSince1970: 0), mergeControl: mergeControl, attention: attention,
            question: question, questionAnswers: answers
        )
    }

    private static func cards(_ tasks: [RemoteTaskSummary]) -> ToasttyMessageCards {
        ToasttyMessageCards(
            tasks: Dictionary(uniqueKeysWithValues: tasks.map { ($0.id, $0) }), canActOnTasks: true,
            actions: ToasttyMessageCardActions(run: { _, _, _ in })
        )
    }

    private static func choices(_ request: UUID, _ choices: String) -> String {
        #", "request": "\#(request.uuidString)", "choices": [\#(choices)]"#
    }

    // MARK: - Which cards get a row

    func testEachCardThatWaitsGetsARowAndNoOtherCardDoes() throws {
        let asked = UUID(), answered = UUID()
        let review = Self.task("Saved-state lock", pullRequest: 611)
        let noPullRequest = Self.task("Cause of the sign-in retry")
        let merged = Self.task("Merged", group: .toShip, pullRequest: 612, state: .merged)
        let done = Self.task("Done", group: .done)
        let stopped = Self.task("Website screenshots", attention: .setupFailed)
        let running = Self.task("Runs again", group: .running)
        let question = Self.task("iPhone alerts", question: RemoteTaskQuestion(id: asked, text: "Send a\nsecond alert?"))
        let answeredTask = Self.task(
            "Answered", answers: [RemoteTaskQuestionAnswer(requestID: answered, outcome: .card, answers: [.init(question: nil, choice: "Yes")])]
        )
        let unknown = Self.task("Not on this Mac")
        let cards = Self.cards([review, noPullRequest, merged, done, stopped, running, question, answeredTask])
        let messages = [
            try Self.message(1, [Self.card("note", running, "note"), Self.card("review", review, "review")]),
            try Self.message(2, [Self.card("merged", merged, "review"), Self.card("done", done, "review")]),
            try Self.message(3, [Self.card("stopped", stopped, "stopped"), Self.card("resolved", running, "stopped")]),
            try Self.message(4, [
                Self.card("question", question, "question", more: Self.choices(asked, #""A: Second alert", "B: Replace", "C: Silent""#)),
                Self.card("answered", answeredTask, "question", more: Self.choices(answered, #""Yes", "No""#)),
            ]),
            try Self.message(5, [Self.card("gone", unknown, "review"), Self.card("other", noPullRequest, "release-train")]),
            try Self.message(6, [Self.card("no-pr", noPullRequest, "review")]),
        ]
        let rows = cards.waitingRows(in: messages)
        XCTAssertEqual(rows.map(\.card?.card.id), ["review", "stopped", "question", "no-pr"])
        XCTAssertEqual(rows.map(\.title), ["Saved-state lock", "Website screenshots", "iPhone alerts", "Cause of the sign-in retry"])
        XCTAssertEqual(rows.map(\.detail), ["PR #611", "Setup failed", "A B C", "No PR"])
        XCTAssertEqual(rows.map(\.question), [nil, nil, "Send a\nsecond alert?", nil])
    }

    /// A row names what the user chooses from. A review whose merge runs
    /// asks nothing: it has no row (`ToasttyCardRepliesTests`).
    func testARowsDetailSaysWhatTheCardAsks() throws {
        let request = UUID()
        func row(_ fields: String, isApproval: Bool = false) throws -> ToasttyWaitingCardRow? {
            let task = Self.task("Task", question: RemoteTaskQuestion(id: request, text: "Which?", isApproval: isApproval))
            return Self.cards([task]).waitingRows(in: [try Self.message(1, [Self.card("q", task, "question", more: fields)])]).first
        }
        let names = #", "request": "\#(request.uuidString)""#
        func detail(_ fields: String) throws -> String {
            try XCTUnwrap(row(names + ", " + fields)).detail
        }
        XCTAssertEqual(try detail(#""choices": ["Yes", "No"]"#), "Yes or No")
        XCTAssertEqual(try detail(#""choices": ["Keep the old name", "Use the new name"]"#), "2 choices")
        XCTAssertEqual(try detail(#""questions": [{"text": "One?", "choices": ["Yes", "No"]}, {"text": "Two?", "choices": ["A: x", "B: y"]}]"#), "2 questions")

        // A question that the user answers in their own words, and none for a
        // permission or a question without an ID.
        XCTAssertEqual(try row(names)?.detail, "Your words")
        XCTAssertEqual(try row(names)?.question, "Which?")
        XCTAssertNil(try row(names, isApproval: true))
        XCTAssertNil(try row(""))

        let merging = Self.task(
            "Merging", pullRequest: 611, mergeControl: RemoteTaskMergeControl(kind: .merging, title: "Merging PR #611…")
        )
        XCTAssertEqual(Self.cards([merging]).waitingRows(in: [try Self.message(1, [Self.card("r", merging, "review")])]).count, 0)
    }

    /// The row of a repeated card keeps the first card's place, so no other
    /// row moves, and opens the newest text.
    func testARepeatedCardKeepsItsPlaceAndShowsTheNewestText() throws {
        let first = Self.task("First", pullRequest: 1)
        let second = Self.task("Second", pullRequest: 2)
        let messages = [
            try Self.message(1, [Self.card("first", first, "review", text: "Old words.")]),
            try Self.message(2, [Self.card("second", second, "review")]),
            try Self.message(3, [Self.card("first-again", first, "review", text: "New words.")]),
        ]
        let rows = Self.cards([first, second]).waitingRows(in: messages)
        XCTAssertEqual(rows.map(\.title), ["First", "Second"])
        XCTAssertEqual(rows.first?.card?.card.text, "New words.")
        XCTAssertEqual(rows.first?.card?.message.rowID.sequence, 3)

        // Editing a card or replying to it does not change its row ID.
        // A disappearing task must not leave its old answer or buttons.
        let state = ToasttyWaitingCardRowsState()
        var history = messages
        let cards = Self.cards([first, second])
        XCTAssertEqual(state.cardRows(in: history, cards: cards).waiting, rows)
        var renamed = first
        renamed.title = "Renamed"
        let changed = state.cardRows(in: history, cards: Self.cards([renamed, second]))
        XCTAssertEqual(changed.waiting.map(\.title), ["Renamed", "Second"])
        XCTAssertEqual(changed.waiting.first?.card?.message.rowID.sequence, 3)
        history[2] = try Self.message(3, [Self.card("first-again", first, "review", text: "Edited.")])
        XCTAssertEqual(state.cardRows(in: history, cards: cards).waiting.first?.card?.card.text, "Edited.")
        history[2].repliedCardIDs.insert("first-again")
        let answered = state.cardRows(in: history, cards: cards)
        XCTAssertEqual(answered.waiting.map(\.title), ["Second"])
        XCTAssertEqual(answered.replied.map(\.taskID), [first.id])
        XCTAssertTrue(state.cardRows(in: history, cards: Self.cards([second])).replied.isEmpty)
        XCTAssertTrue(state.cardRows(in: [], cards: cards).waiting.isEmpty)
    }

    // MARK: - Open, new and answered cards

    @MainActor
    private struct Chat {
        let state = ToasttyWaitingCardRowsState()
        var tasks: [RemoteTaskSummary]
        var messages: [ToasttyCardMessage] = []

        init(_ titles: [String]) throws {
            tasks = titles.enumerated().map { ToasttyWaitingCardRowsTests.task($1, pullRequest: $0 + 1) }
            messages = try tasks.enumerated().map { index, task in
                try ToasttyWaitingCardRowsTests.message(UInt64(index + 1), [ToasttyWaitingCardRowsTests.card("card-\(index + 1)", task, "review")])
            }
        }

        /// The rows' view, as it updates the rows from the records.
        func update(now: Date) {
            let cards = ToasttyWaitingCardRowsTests.cards(tasks)
            state.update(waiting: state.cardRows(in: messages, cards: cards).waiting,
                         ending: { $0.card.flatMap(cards.ending) }, now: now)
        }

        var titles: [String] { state.rows.map { $0.ending.map { ending in "✓ \(ending)" } ?? $0.title } }
        func id(_ title: String) -> ToasttyWaitingCardRow.ID? { state.rows.first { $0.title == title }?.id }

        mutating func merge(_ title: String) {
            let index = tasks.firstIndex { $0.title == title }!
            tasks[index].group = .toShip
            tasks[index].pullRequest?.state = .merged
        }

        mutating func add(_ title: String) throws {
            let task = ToasttyWaitingCardRowsTests.task(title, pullRequest: tasks.count + 1)
            tasks.append(task)
            messages.append(try ToasttyWaitingCardRowsTests.message(UInt64(tasks.count), [ToasttyWaitingCardRowsTests.card("card-\(tasks.count)", task, "review")]))
        }
    }

    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    func testTheOldestCardIsTheLowestRowAndANewCardJoinsAtTheTop() throws {
        var chat = try Chat(["One", "Two"])
        chat.update(now: start)
        XCTAssertEqual(chat.titles, ["Two", "One"])
        XCTAssertEqual(chat.state.taskIDs, Set(chat.tasks.map(\.id)))

        chat.state.toggle(try XCTUnwrap(chat.id("Two")), now: start)
        try chat.add("Three")
        chat.update(now: start)
        XCTAssertEqual(chat.titles, ["Three", "Two", "One"])
        XCTAssertEqual(chat.state.openID, chat.id("Two"), "The open card stays open")

        // One card is open at a time, and its arrow closes it.
        chat.state.toggle(try XCTUnwrap(chat.id("One")), now: start)
        XCTAssertEqual(chat.state.openID, chat.id("One"))
        chat.state.toggle(try XCTUnwrap(chat.id("One")), now: start)
        XCTAssertNil(chat.state.openID)
    }

    func testAnAnsweredCardKeepsItsPlaceUntilThePointerLeaves() throws {
        var chat = try Chat(["One", "Two", "Three"])
        chat.update(now: start)
        chat.state.pointerMoved(inside: true, now: start)
        chat.state.toggle(try XCTUnwrap(chat.id("Two")), now: start)
        chat.merge("Two")
        chat.update(now: start)
        XCTAssertEqual(chat.titles, ["Three", "✓ PR #2 merged", "One"])
        XCTAssertNotNil(chat.state.openID, "The card that the user just answered stays open under the pointer")
        XCTAssertNil(chat.state.dropsAnsweredAt)
        chat.state.dropAnswered(now: start.addingTimeInterval(60))
        XCTAssertEqual(chat.titles.count, 3)

        // A card that arrives meanwhile moves nothing.
        try chat.add("Four")
        chat.update(now: start.addingTimeInterval(60))
        XCTAssertEqual(chat.titles, ["Four", "Three", "✓ PR #2 merged", "One"])

        chat.state.pointerMoved(inside: false, now: start.addingTimeInterval(61))
        let drop = try XCTUnwrap(chat.state.dropsAnsweredAt)
        XCTAssertEqual(drop, start.addingTimeInterval(61 + ToasttyWaitingCardRowsState.pointerLeaveTime))
        chat.state.dropAnswered(now: drop)
        XCTAssertEqual(chat.titles, ["Four", "Three", "One"])
        XCTAssertNil(chat.state.openID)
        XCTAssertNil(chat.state.dropsAnsweredAt)
    }

    /// Answered at its card in the chat, or on another device: the row says
    /// so for a moment, with no pointer over the rows.
    func testACardThatIsAnsweredElsewhereGoesAfterAMoment() throws {
        var chat = try Chat(["One", "Two"])
        chat.update(now: start)
        chat.state.toggle(try XCTUnwrap(chat.id("One")), now: start)
        chat.merge("One")
        chat.update(now: start)
        XCTAssertEqual(chat.titles, ["Two", "✓ PR #1 merged"])
        chat.state.dropAnswered(now: start.addingTimeInterval(1))
        XCTAssertEqual(chat.titles.count, 2)
        chat.state.dropAnswered(now: start.addingTimeInterval(ToasttyWaitingCardRowsState.answeredTime))
        XCTAssertEqual(chat.titles, ["Two"])
        XCTAssertNil(chat.state.openID, "The open card closes with its row")
    }

    /// A permission request is a row of its own, directly above its task's
    /// review. One that comes while the pointer is over the rows joins at
    /// the top, and takes its place when the pointer leaves.
    func testATasksRequestIsDirectlyAboveItsReview() throws {
        let chat = try Chat(["One", "Two", "Three"])
        chat.update(now: start)
        func request(_ title: String, _ taskID: UUID, after message: Int, id: UUID = UUID()) -> ToasttyWaitingRequest {
            ToasttyWaitingRequest(
                id: id, taskID: taskID, title: title, detail: "Permission",
                askedAt: chat.messages[message].timestamp.addingTimeInterval(0.5)
            )
        }
        let cards = Self.cards(chat.tasks)
        func update(_ requests: [ToasttyWaitingRequest]) {
            chat.state.update(
                waiting: ToasttyWaitingCardRow.merging(cards.waitingRows(in: chat.messages), requests),
                ending: { row in row.card == nil ? "Approved" : nil }, now: start
            )
        }
        func rows() -> [String] { chat.state.rows.map { "\($0.title) \($0.detail)" } }
        // Asked last, the request of the first task still stands at its
        // review. Another task's request has its place by its time.
        let first = request("One", chat.tasks[0].id, after: 2)
        let other = request("Other", UUID(), after: 1)
        update([first, other])
        XCTAssertEqual(rows(), ["Three PR #3", "Other Permission", "Two PR #2", "One Permission", "One PR #1"])
        XCTAssertEqual(chat.state.rows.count { $0.id.taskID == chat.tasks[0].id }, 2)

        chat.state.pointerMoved(inside: true, now: start)
        let second = request("Two", chat.tasks[1].id, after: 2)
        update([first, second])
        XCTAssertEqual(
            rows(),
            ["Two Permission", "Three PR #3", "Other Approved", "Two PR #2", "One Permission", "One PR #1"]
        )
        // The task's next question is another row: no second click can
        // answer it in the place of the first.
        update([request("One", chat.tasks[0].id, after: 2), second])
        XCTAssertEqual(rows().filter { $0.hasPrefix("One") }, ["One Permission", "One Approved", "One PR #1"])
        chat.state.pointerMoved(inside: false, now: start)
        chat.state.dropAnswered(now: start.addingTimeInterval(5))
        XCTAssertEqual(rows(), ["Three PR #3", "Two Permission", "Two PR #2", "One Permission", "One PR #1"])
    }

    func testTheRowsOfAnEndedConversationGoAtOnce() throws {
        var chat = try Chat(["One", "Two"])
        chat.update(now: start)
        chat.state.pointerMoved(inside: true, now: start)
        chat.state.toggle(try XCTUnwrap(chat.id("One")), now: start)
        chat.messages = []
        chat.update(now: start)
        XCTAssertEqual(chat.titles, [])
        XCTAssertNil(chat.state.openID)
    }

    // MARK: - The whole conversation on a device

    /// A device has the Mac's list, also of messages that it has not loaded,
    /// and the messages of the loaded chat, which can be newer than the list.
    func testTheListAndTheLoadedChatAreOneList() throws {
        let tasks = (1 ... 4).map { Self.task("Task \($0)", pullRequest: $0) }
        let messages = try tasks.enumerated().map { index, task in
            try Self.message(UInt64(index + 1), [Self.card("card-\(index + 1)", task, "review")])
        }
        let merged = ToasttyCardMessage.merging(listed: Array(messages[0 ..< 3]), loaded: Array(messages[2...]))
        XCTAssertEqual(merged, messages)
        // An older Mac shares no list.
        XCTAssertEqual(ToasttyCardMessage.merging(listed: [], loaded: Array(messages[2...])), Array(messages[2...]))
        // The chat is closed, or loads.
        XCTAssertEqual(ToasttyCardMessage.merging(listed: messages, loaded: []), messages)

        // After a relaunch of the Mac, the loaded chat has a new projection,
        // and the list can still name the old one: the card has one row, from
        // the message that the chat can show.
        let old = try XCTUnwrap(ToasttyCardMessage(
            rowID: ToasttyTranscriptRowID(
                projectionRunID: UUID(), projectionGeneration: 1, conversationID: Self.conversationID.rawValue, sequence: 9
            ),
            timestamp: messages[0].timestamp, text: messages[0].text
        ))
        let rows = Self.cards(tasks).waitingRows(in: ToasttyCardMessage.merging(listed: [old], loaded: [messages[0]]))
        XCTAssertEqual(rows.map(\.card?.message.rowID), [messages[0].rowID])
    }

    // MARK: - The height

    private func layout(rows: Int, open: Int? = nil, saved: CGFloat? = nil, openHeight: CGFloat? = nil, chat: CGFloat = 618) -> ToasttyWaitingCardRowsLayout {
        ToasttyWaitingCardRowsLayout(
            chatHeight: chat, rowHeight: 30, rowCount: rows, openRow: open, savedHeight: saved, openHeight: openHeight
        )
    }

    /// The heights of the approved page, with its 12 pt divider: 42 pt for
    /// one card, 104 for three and 198 for eight in a chat of 618 pt.
    func testTheRowsTakeWhatTheyNeedUpToAShareOfTheChat() {
        XCTAssertEqual(layout(rows: 1).closedHeight, 30)
        XCTAssertEqual(layout(rows: 3).closedHeight, 92)
        XCTAssertEqual(layout(rows: 8).closedHeight, 186)
        XCTAssertEqual(layout(rows: 8).hiddenCount, 2)
        XCTAssertEqual(layout(rows: 3).hiddenCount, 0)
        XCTAssertEqual(layout(rows: 8, chat: 980).hiddenCount, 0)
    }

    func testTheUserMakesTheRowsHigherOrOneLine() {
        XCTAssertEqual(layout(rows: 8, saved: 240).hiddenCount, 0)
        XCTAssertEqual(layout(rows: 8, saved: 95).hiddenCount, 5)
        // One line: it says how many cards wait. One card is one line as it is.
        XCTAssertTrue(layout(rows: 3, saved: 30).showsSummary)
        XCTAssertEqual(layout(rows: 3, saved: 30).closedHeight, 30)
        XCTAssertFalse(layout(rows: 1, saved: 30).showsSummary)
        XCTAssertFalse(layout(rows: 3).showsSummary)
        XCTAssertFalse(layout(rows: 8, chat: 90).showsSummary, "Only the user makes the rows one line")
        // A card that opens has its room also when the rows are one line.
        XCTAssertFalse(layout(rows: 3, open: 0, saved: 30).showsSummary)
        XCTAssertGreaterThan(layout(rows: 3, open: 0, saved: 30).openCardLimit, 170)
        // A drag and a height from a higher window stay in the chat.
        XCTAssertEqual(layout(rows: 8).draggedHeight(4_000), 618 * 0.75)
        XCTAssertEqual(layout(rows: 8).draggedHeight(-10), 30)
        XCTAssertLessThanOrEqual(layout(rows: 40, saved: 900).limit, 618 * 0.75)
    }

    /// The open card and the rows from its own down fit in the rows' room,
    /// so that nothing pushes its arrow out of its place.
    func testAnOpenCardLeavesRoomForItsRowAndTheRowsBelow() {
        for open in 0 ..< 8 {
            let layout = layout(rows: 8, open: open)
            XCTAssertEqual(layout.linesFromOpenRow, Array(repeating: 30, count: open + 1))
            XCTAssertEqual(layout.heightFromOpenRow, CGFloat(open) * 31 + 30)
            XCTAssertEqual(layout.openCardLimit + layout.heightFromOpenRow, layout.limit, accuracy: 0.01)
            XCTAssertEqual(layout.limit, 618 * 0.8, accuracy: 0.01)
        }
        // In a low chat, and under rows that the user made high, the card and
        // the rows below it still fit: the lowest rows give way.
        for layout in [layout(rows: 8, open: 7, chat: 300), layout(rows: 20, open: 14), layout(rows: 20, open: 19)] {
            XCTAssertGreaterThanOrEqual(layout.openCardLimit, ToasttyWaitingCardRowsLayout.smallestCardHeight - 0.01)
            XCTAssertLessThanOrEqual(
                layout.openCardLimit + layout.heightFromOpenRow + ToasttyWaitingCardRowsLayout.dividerHeight, layout.chatHeight + 0.01
            )
        }
        XCTAssertEqual(layout(rows: 3, open: 0, openHeight: 300).limit, 300)
    }

    /// What was scrolled out of view when a card opened stays out of view, so
    /// its arrow is under the pointer. When it closes, the rows are where
    /// they were.
    func testAScrolledRowOpensAndClosesInItsPlace() {
        var open = layout(rows: 8, open: 3)
        open.hiddenBelow = 61
        XCTAssertEqual(open.linesFromOpenRow, [30, 30, 0, 0])
        XCTAssertEqual(open.heightFromOpenRow, 62)
        // A row that the bottom cuts opens with the same cut.
        open.hiddenBelow = 103
        XCTAssertEqual(open.linesFromOpenRow, [20, 0, 0, 0])

        var closed = layout(rows: 8)
        XCTAssertEqual(closed.closedScrollShare, 1)
        closed.hiddenBelow = 61
        XCTAssertEqual(closed.closedScrollShare, 0)
        closed.hiddenBelow = 30.5
        XCTAssertEqual(closed.closedScrollShare, 0.5)
        XCTAssertEqual(layout(rows: 3).closedScrollShare, 1)
    }
}
