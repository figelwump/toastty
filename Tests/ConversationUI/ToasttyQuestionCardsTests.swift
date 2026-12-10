@testable import ConversationUI
import Foundation
import RemoteProtocol
import XCTest

/// What a coordinator's question card shows from its task's record. Both
/// test targets compile this file.
///
/// Failure modes covered: a card that takes a click while its task waits
/// for another question, for an approval, for nothing, or on a device that
/// may not act; an answered card that opens again; an answer typed into the
/// task, a newer question and a finished task drawn as the same line; an
/// answer that did not reach the task drawn as sent; a card with broken
/// questions, or for a task that the host does not know, drawn with
/// buttons.
@MainActor
final class ToasttyQuestionCardsTests: XCTestCase {
    private static let taskID = UUID(uuidString: "0D5F57FD-027B-4253-9BB2-18B53AFCFC08")!
    private static let requestID = UUID(uuidString: "6F1C2A4E-1D0B-4C55-8F0E-2B1C3D4E5F60")!

    private static let content = CoordinatorQuestionCardContent(requestID: requestID, questions: [
        .init(text: "Which shortcut?", choices: ["A: Cmd-Shift-F", "B: Option-Cmd-B"], suggested: 0),
        .init(text: "Also cover the sidebar?", choices: ["Yes", "No"], suggested: 1),
    ])

    private static let card = CoordinatorMessageCard(
        id: "q-1", taskID: taskID, kindName: "question", text: "I suggest A.", question: content
    )

    private static func task(
        group: RemoteTaskGroup = .needsYou,
        question: RemoteTaskQuestion? = RemoteTaskQuestion(id: requestID, text: "Which shortcut maximizes the panel?"),
        answers: [RemoteTaskQuestionAnswer] = []
    ) -> RemoteTaskSummary {
        RemoteTaskSummary(
            id: taskID, title: "Right panel toggle", group: group, mark: .question, statusLine: "Asks",
            stageTitle: "Needs you", stageReason: "the agent asked a question", activityAt: Date(timeIntervalSince1970: 0),
            question: question, questionAnswers: answers
        )
    }

    private static func presentation(
        _ task: RemoteTaskSummary?, card: CoordinatorMessageCard = card, canAct: Bool = true
    ) -> ToasttyMessageCardPresentation {
        .make(card, task: task, canActOnTasks: canAct)
    }

    private static func state(_ task: RemoteTaskSummary, canAct: Bool = true) -> ToasttyQuestionCard.State? {
        guard case .question(let question) = presentation(task, canAct: canAct) else { return nil }
        return question.state
    }

    func testTheCardTakesAClickOnlyWhileItsTaskWaitsForItsQuestion() throws {
        XCTAssertEqual(Self.state(Self.task()), .open(canAnswer: true))
        XCTAssertEqual(Self.state(Self.task(), canAct: false), .open(canAnswer: false))
        guard case .question(let open) = Self.presentation(Self.task()) else { return XCTFail("Not a question card") }
        XCTAssertTrue(open.isOpen)
        XCTAssertEqual(open.taskQuestion, "Which shortcut maximizes the panel?")

        // Another question of the same task: the card closes.
        XCTAssertEqual(Self.state(Self.task(question: RemoteTaskQuestion(id: UUID(), text: "Next?"))), .newerQuestion)
        // The task waits for nothing, also once finished.
        XCTAssertEqual(Self.state(Self.task(group: .idle, question: nil)), .noLongerWaits)
        XCTAssertEqual(Self.state(Self.task(group: .done, question: nil)), .noLongerWaits)
        // An approval question has its approval card: this card is plain.
        let approval = Self.task(question: RemoteTaskQuestion(id: Self.requestID, text: "Push?", isApproval: true))
        XCTAssertEqual(Self.presentation(approval), .plain(task: approval))
    }

    func testAnEndedQuestionClosesToOneLineThatSaysHow() {
        let answers = [
            CoordinatorQuestionCardAnswer(question: "Which shortcut?", choice: "A: Cmd-Shift-F"),
            CoordinatorQuestionCardAnswer(question: "Also cover the sidebar?", choice: "No"),
        ]
        func closed(_ answer: RemoteTaskQuestionAnswer) -> ToasttyQuestionCard? {
            // The answer wins over the question that is still open in a
            // stale summary.
            guard case .question(let question) = Self.presentation(Self.task(answers: [answer])) else { return nil }
            return question
        }
        let sent = closed(RemoteTaskQuestionAnswer(requestID: Self.requestID, outcome: .card, answers: answers, delivery: .sent))
        XCTAssertEqual(sent?.state, .answered(answers, .sent))
        XCTAssertEqual(sent?.isOpen, false)
        // The line names a keyed choice by its key, and others whole.
        XCTAssertEqual(sent?.closedText, "You answered A, No")
        XCTAssertNil(sent?.deliveryNote)
        XCTAssertNil(sent?.taskQuestion)

        let waiting = closed(RemoteTaskQuestionAnswer(requestID: Self.requestID, outcome: .card, answers: answers, delivery: .queued))
        XCTAssertEqual(waiting?.deliveryNote, "Waits for the task’s prompt.")
        let unconfirmed = closed(RemoteTaskQuestionAnswer(requestID: Self.requestID, outcome: .card, answers: answers, delivery: .sentUnconfirmed))
        XCTAssertEqual(unconfirmed?.deliveryNote, "Toastty could not confirm that the task got it. Check the task’s terminal.")
        let dropped = closed(RemoteTaskQuestionAnswer(requestID: Self.requestID, outcome: .card, answers: answers, delivery: .cancelled))
        XCTAssertEqual(dropped?.wasCancelled, true)
        XCTAssertEqual(dropped?.deliveryNote, "Not sent: the task went on before it could take the answer.")

        let inTask = closed(RemoteTaskQuestionAnswer(requestID: Self.requestID, outcome: .inTask))
        XCTAssertEqual(inTask?.state, .answeredInTask)
        XCTAssertEqual(inTask?.closedText, "Answered in the task")
        XCTAssertEqual(closed(RemoteTaskQuestionAnswer(requestID: Self.requestID, outcome: .unknown))?.state, .noLongerWaits)
        // Another question's answer says nothing about this card's.
        XCTAssertEqual(closed(RemoteTaskQuestionAnswer(requestID: UUID(), outcome: .inTask))?.state, .open(canAnswer: true))

        func closedText(_ task: RemoteTaskSummary) -> String? {
            guard case .question(let question) = Self.presentation(task) else { return nil }
            return question.closedText
        }
        XCTAssertEqual(closedText(Self.task(question: RemoteTaskQuestion(id: UUID(), text: nil))), "The task asked a newer question")
        XCTAssertEqual(closedText(Self.task(question: nil)), "No longer waits for this answer")
    }

    /// A question that the user answers in their own words opens and closes
    /// as one with choices does.
    func testACardWithoutChoicesOpensWithTheTasksQuestionAndClosesWithIt() {
        let card = CoordinatorMessageCard(
            id: "q-1", taskID: Self.taskID, kindName: "question", text: "Type a name.",
            question: CoordinatorQuestionCardContent(requestID: Self.requestID, questions: [])
        )
        func question(_ task: RemoteTaskSummary) -> ToasttyQuestionCard? {
            guard case .question(let question) = Self.presentation(task, card: card) else { return nil }
            return question
        }
        let open = question(Self.task())
        XCTAssertEqual(open?.state, .open(canAnswer: true))
        XCTAssertEqual(open?.taskQuestion, "Which shortcut maximizes the panel?")
        XCTAssertTrue(Self.presentation(Self.task(), card: card).isWaiting)

        let inTask = RemoteTaskQuestionAnswer(requestID: Self.requestID, outcome: .inTask)
        XCTAssertEqual(question(Self.task(question: nil, answers: [inTask]))?.closedText, "Answered in the task")
        // An earlier card of the same question had choices, and the user
        // chose one there.
        let chosen = RemoteTaskQuestionAnswer(requestID: Self.requestID, outcome: .card, answers: [.init(question: nil, choice: "Toast")])
        XCTAssertEqual(question(Self.task(question: nil, answers: [chosen]))?.closedText, "You answered Toast")
        XCTAssertEqual(
            question(Self.task(question: RemoteTaskQuestion(id: UUID(), text: "Next?")))?.closedText, "The task asked a newer question"
        )
        XCTAssertEqual(question(Self.task(group: .done, question: nil))?.closedText, "No longer waits for this answer")
        let approval = Self.task(question: RemoteTaskQuestion(id: Self.requestID, text: "Push?", isApproval: true))
        XCTAssertEqual(Self.presentation(approval, card: card), .plain(task: approval))
    }

    /// A question that the user answers in their own words has only Reply:
    /// it offers the task's Archive Task… while the task offers it. A card
    /// with choices has Send answers, so it does not. After the archive the
    /// card is the line "Archived".
    func testAnOwnWordsCardOffersTheTasksArchiveTask() {
        let archive = RemoteTaskActionItem(action: .archive, title: "Archive…")
        let ownWords = CoordinatorMessageCard(
            id: "q-1", taskID: Self.taskID, kindName: "question", text: "Type a name.",
            question: CoordinatorQuestionCardContent(requestID: Self.requestID, questions: [])
        )
        var task = Self.task()
        task.actions = [archive]
        XCTAssertEqual(ToasttyMessageCards.replyCardArchive(ownWords, task: task, canActOnTasks: true), archive)
        XCTAssertNil(ToasttyMessageCards.replyCardArchive(ownWords, task: task, canActOnTasks: false))
        XCTAssertNil(ToasttyMessageCards.replyCardArchive(Self.card, task: task, canActOnTasks: true))
        XCTAssertEqual(
            ToasttyMessageCards.cardArchiveRefusal(Self.card, current: task, canActOnTasks: true),
            "The card now offers Send answers instead. Nothing was archived."
        )
        XCTAssertNil(ToasttyMessageCards.replyCardArchive(ownWords, task: Self.task(), canActOnTasks: true))

        // A click counts only for a button that the clicked card shows: the
        // task's space closed and its question ended, so the task's own
        // Archive is the stopped card's, not this closed card's.
        var closedSpace = Self.task(question: nil)
        closedSpace.attention = .taskSpaceClosed
        closedSpace.actions = [archive]
        XCTAssertEqual(ToasttyMessageCards.stoppedAction(for: closedSpace), archive)
        XCTAssertNil(ToasttyMessageCards.cardAction(.archive, for: closedSpace, card: ownWords))
        XCTAssertEqual(
            ToasttyMessageCards.cardArchiveRefusal(ownWords, current: closedSpace, canActOnTasks: true),
            "The task does not offer Archive Task now: Asks"
        )

        var archived = Self.task(group: .archived, question: nil)
        archived.actions = []
        guard case .question(let closed) = Self.presentation(archived, card: ownWords) else { return XCTFail("not a question") }
        XCTAssertEqual(closed.closedText, "Archived")
        XCTAssertFalse(closed.isOpen)
        XCTAssertNil(closed.archive)
    }

    func testABrokenOrUnknownCardDrawsPlain() {
        let broken = CoordinatorMessageCard(id: "q-1", taskID: Self.taskID, kindName: "question", text: "A or B?")
        XCTAssertEqual(Self.presentation(Self.task(), card: broken), .plain(task: Self.task()))
        XCTAssertEqual(Self.presentation(nil), .plain(task: nil))
    }

    /// A message that ends with a question card: the chat reads its block
    /// through the Markdown, with the card's choices.
    func testAMessageEndsWithItsQuestionCard() throws {
        let json = #"{"cards": [{"id": "q-1", "task": "\#(Self.taskID.uuidString)", "kind": "question", "request": "\#(Self.requestID.uuidString)", "choices": ["A", "B"]}]}"#
        let text = "[Right panel toggle](toastty://task/\(Self.taskID.uuidString)) asks you.\n\n```toastty-cards\n\(json)\n```"
        let group = try XCTUnwrap(ToasttyMessageCards.lastCardGroup(in: text))
        XCTAssertEqual(group.cards.first?.question?.questions.first?.choices, ["A", "B"])
    }
}
