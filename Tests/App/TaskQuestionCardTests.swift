import ConversationUI
import CoreState
import Foundation
import RemoteProtocol
import Testing
@testable import ToasttyApp

/// A coordinator's question card answers a task's question straight to the
/// task's agent (`TaskCoordinator+QuestionCards`).
///
/// Failure modes covered: an answer typed without Toastty's first line or
/// the task's own question; a second click or the other device typing a
/// second copy; a repeat after the first answer started the agent's turn
/// reported as a failure; a card answering a newer question, an approval,
/// a finished task or a task that asks nothing; an answer that waits for
/// the prompt typed after the user answered in the task; an answer typed
/// into another conversation that took the pane; the outcome lost on a
/// relaunch.
@MainActor
struct TaskQuestionCardTests {
    typealias Fixture = TaskStartWorkTests.Fixture

    private static let answers = [
        CoordinatorQuestionCardAnswer(question: "Which shortcut?", choice: "A: Cmd-Shift-F"),
        CoordinatorQuestionCardAnswer(question: "Also cover the left sidebar?", choice: "No"),
    ]

    private func sessionID(_ record: TaskRecord) throws -> String {
        try #require(record.operation.agentLaunch?.sessionID)
    }

    private func messages(_ fixture: Fixture, to record: TaskRecord) throws -> [String] {
        let panel = try #require(record.operation.taskSpace?.panelID)
        return fixture.sessions.delivered.filter { $0.panelID == panel }.map(\.text)
    }

    /// The task's agent asked a question and rests at its open prompt.
    private func asked(
        _ fixture: Fixture, _ task: TaskRecord, _ question: String = "Which shortcut should maximize the right panel?",
        approval: Bool = false
    ) throws -> UUID {
        let session = try sessionID(task)
        fixture.sessions.report(session, .working)
        let record = try fixture.coordinator.needsReply(
            taskID: task.id, question: question, approval: approval, askingSessionID: session
        )
        fixture.sessions.report(session, .ready)
        return try #require(record.replyRequest?.id)
    }

    private func answer(
        _ fixture: Fixture, _ task: TaskRecord, _ requestID: UUID, _ answers: [CoordinatorQuestionCardAnswer] = answers
    ) throws -> TaskQuestionAnswer {
        try fixture.coordinator.answerQuestion(taskID: task.id, requestID: requestID, cardID: "q-maximize", answers: answers)
    }

    @Test func anAnswerIsTypedOnceWithToasttysFirstLineAndTheTasksOwnQuestion() async throws {
        let fixture = try Fixture()
        let task = try await fixture.startedTask()
        let requestID = try asked(fixture, task)

        let taskSpace = try #require(task.taskSpaceWorkspaceID)
        let session = try sessionID(task)
        fixture.sessions.report(session, .working)
        fixture.coordinator.clearMarksForNewWork(taskSpaceWorkspaceID: taskSpace, sessionID: session)
        fixture.sessions.report(session, .ready)

        // An automated turn left the original question ID answerable
        // through the same host action as the Coordinator card.
        let summary = RemoteTaskSummary(
            id: task.id, title: task.title, group: .needsYou, statusLine: "Asks", stageTitle: "Needs you",
            stageReason: "Waiting for an answer", activityAt: Date()
        )
        let click = ToasttyQuestionCardAnswerRequest(task: summary, cardID: "q-maximize", requestID: requestID, answers: Self.answers)
        #expect(CoordinatorMessageCardHost.answer(click, coordinator: fixture.coordinator) == nil)
        let sent = try #require(fixture.record(task.id)?.questionAnswer(requestID: requestID))
        #expect(sent.delivery == .sent)
        #expect(sent.sessionID == (try sessionID(task)))
        #expect(try messages(fixture, to: task) == [
            "[Toastty] Card answer from the user: the user chose this answer on a card in the coordinator chat, "
                + "for your question \(requestID.uuidString). It answers that question only and approves no other action.\n"
                + "Your question: Which shortcut should maximize the right panel?\n"
                + "- Which shortcut?: A: Cmd-Shift-F\n"
                + "- Also cover the left sidebar?: No",
        ])

        // A second click, or the same click on the phone, is the same answer:
        // it is done, and nothing more is typed.
        #expect(try answer(fixture, task, requestID) == sent)
        // Another answer to the same question is refused.
        #expect(throws: TaskError("This question already has an answer.")) {
            try answer(fixture, task, requestID, [CoordinatorQuestionCardAnswer(question: nil, choice: "B")])
        }
        #expect(try messages(fixture, to: task).count == 1)

        // The answer started the agent's turn, which cleared the question. A
        // late repeat of the same answers is still done, not a failure.
        fixture.sessions.report(try sessionID(task), .working)
        fixture.coordinator.clearMarksForNewWork(taskSpaceWorkspaceID: taskSpace, sessionID: try sessionID(task))
        #expect(fixture.record(task.id)?.replyRequest == nil)
        #expect(try answer(fixture, task, requestID).delivery == .sent)
        #expect(try messages(fixture, to: task).count == 1)

        // The outcome stays after a relaunch, so the card stays closed.
        let reloaded = fixture.makeCoordinator(records: TaskRecordStore(fileURL: fixture.recordsFile))
        let saved = try #require(reloaded.records.record(id: task.id)?.questionAnswer(requestID: requestID))
        #expect(saved.outcome == .card)
        #expect(saved.answers == Self.answers)
        #expect(saved.delivery == .sent)
        #expect(saved.cardID == "q-maximize")
    }

    @Test func aCardAnswersOnlyTheQuestionItNamesWhileTheTaskWaitsForIt() async throws {
        let fixture = try Fixture()
        let task = try await fixture.startedTask()
        #expect(throws: TaskError("The task no longer waits for this answer.")) {
            try answer(fixture, task, UUID())
        }
        let first = try asked(fixture, task, "First?")
        let second = try asked(fixture, task, "Second?")
        #expect(first != second)
        #expect(throws: TaskError("The task asked a newer question.")) {
            try answer(fixture, task, first)
        }
        let approval = try asked(fixture, task, "Push the branch?", approval: true)
        #expect(throws: TaskError("This question takes Approve or Decline on its approval card.")) {
            try answer(fixture, task, approval)
        }
        #expect(throws: TaskError.self) {
            try fixture.coordinator.answerQuestion(taskID: task.id, requestID: approval, cardID: "two words", answers: Self.answers)
        }
        #expect(throws: TaskError.self) { try answer(fixture, task, approval, []) }
        #expect(try messages(fixture, to: task).isEmpty)

        let last = try asked(fixture, task, "Last?")
        _ = try fixture.coordinator.markDone(taskID: task.id)
        #expect(throws: TaskError("The task no longer waits for this answer: the task was marked Done.")) {
            try answer(fixture, task, last)
        }
        #expect(try messages(fixture, to: task).isEmpty)
        #expect(fixture.record(task.id)?.questionAnswers == nil)
    }

    /// A question that another caller set for the task, such as another
    /// agent or a script, has no ID: no card answers it.
    @Test func onlyTheTasksOwnAgentAsksAQuestionThatACardAnswers() async throws {
        let fixture = try Fixture()
        let task = try await fixture.startedTask()
        for caller in [nil, "another-session"] {
            let record = try fixture.coordinator.needsReply(taskID: task.id, question: "Which?", askingSessionID: caller)
            #expect(record.replyRequest?.id == nil)
            #expect(record.replyRequest?.approvalOrigin == nil)
        }
        // The task's own agent: its question has an ID and a conversation.
        _ = try asked(fixture, task)
        #expect(fixture.record(task.id)?.replyRequest?.approvalOrigin?.sessionID == (try sessionID(task)))
    }

    /// An answer that waits goes out when the agent's prompt opens, with no
    /// other event: the watch monitor runs while it waits. An error that
    /// ended the turn leaves the prompt open to it too, as to a `task send`
    /// message that waits.
    @Test func anAnswerThatWaitsGoesOutWhenThePromptOpens() async throws {
        let fixture = try Fixture()
        let task = try await fixture.startedTask()
        let session = try sessionID(task)
        let requestID = try asked(fixture, task)
        fixture.sessions.report(session, .working)
        #expect(try answer(fixture, task, requestID).delivery == .queued)
        fixture.sessions.report(session, .ready)
        await fixture.waitUntil("the answer to be typed") { (try? messages(fixture, to: task).count) == 1 }
        #expect(fixture.record(task.id)?.questionAnswer(requestID: requestID)?.delivery == .sent)

        let second = try asked(fixture, task, "Second?")
        fixture.sessions.report(session, .working)
        fixture.sessions.report(session, .error)
        _ = try answer(fixture, task, second)
        #expect(try messages(fixture, to: task).count == 2)
    }

    /// The answer waits while the agent's prompt shows a dialog. The user
    /// then answers in the task: the turn that starts drops the card's
    /// answer, which is never typed. A later question that the user
    /// answers in the task ends as answered there. A turn without the
    /// user's typing leaves the question open until the agent withdraws it.
    @Test func anAnswerThatWaitsIsDroppedWhenTheUserAnswersInTheTask() async throws {
        let fixture = try Fixture()
        let task = try await fixture.startedTask()
        let session = try sessionID(task)
        let panel = try #require(task.operation.taskSpace?.panelID)
        let taskSpace = try #require(task.taskSpaceWorkspaceID)
        let first = try asked(fixture, task)
        fixture.sessions.sessionsShowingInteraction.insert(session)
        #expect(try answer(fixture, task, first).delivery == .queued)
        #expect(try messages(fixture, to: task).isEmpty)

        fixture.sessions.userInputAt[panel] = Date()
        fixture.sessions.report(session, .working)
        fixture.coordinator.clearMarksForNewWork(taskSpaceWorkspaceID: taskSpace, sessionID: session)
        fixture.sessions.sessionsShowingInteraction.remove(session)
        fixture.sessions.report(session, .ready)
        fixture.coordinator.evaluateWatches()
        #expect(try messages(fixture, to: task).isEmpty)
        #expect(fixture.record(task.id)?.questionAnswer(requestID: first)?.delivery == .cancelled)

        let second = try asked(fixture, task, "Second?")
        fixture.sessions.userInputAt[panel] = Date()
        fixture.sessions.report(session, .working)
        fixture.coordinator.clearMarksForNewWork(taskSpaceWorkspaceID: taskSpace, sessionID: session)
        #expect(fixture.record(task.id)?.questionAnswer(requestID: second)?.outcome == .inTask)
        #expect(throws: TaskError("The task no longer waits for this answer: you answered in the task.")) {
            try answer(fixture, task, second)
        }

        let third = try asked(fixture, task, "Third?")
        fixture.sessions.report(session, .working)
        fixture.coordinator.clearMarksForNewWork(taskSpaceWorkspaceID: taskSpace, sessionID: session)
        #expect(fixture.record(task.id)?.replyRequest?.id == third)
        #expect(throws: TaskError.self) {
            try fixture.coordinator.withdrawReply(taskID: task.id, sessionID: "a-child-session")
        }
        try fixture.coordinator.withdrawReply(taskID: task.id, sessionID: session)
        #expect(fixture.record(task.id)?.replyRequest == nil)
        #expect(fixture.record(task.id)?.questionAnswer(requestID: third) == nil)
    }

    enum NextConversation: CaseIterable {
        /// The same conversation, resumed under a new session.
        case resumed
        /// Another conversation in a new session in the same pane.
        case replaced
        /// `/clear`: the same session, another conversation.
        case cleared
    }

    /// An answer that waits goes only to the conversation that asked: a
    /// resumed conversation gets it, another one in the same pane does
    /// not, nor does the conversation that `/clear` starts, and the
    /// question closes.
    @Test(arguments: NextConversation.allCases)
    func anAnswerThatWaitsFollowsOnlyTheConversationThatAsked(next: NextConversation) async throws {
        let restored = next == .resumed
        let fixture = try Fixture()
        let task = try await fixture.startedTask()
        let session = try sessionID(task)
        var agent = try #require(fixture.sessions.sessions[session])
        agent.nativeConversationID = "original-conversation"
        fixture.sessions.sessions[session] = agent
        let requestID = try asked(fixture, task)
        fixture.sessions.sessionsShowingInteraction.insert(session)
        #expect(try answer(fixture, task, requestID).delivery == .queued)
        let reloaded = fixture.makeCoordinator(records: TaskRecordStore(fileURL: fixture.recordsFile))
        fixture.replaceCoordinator(reloaded)

        if next != .cleared {
            fixture.sessions.stop(session)
            agent.sessionID = "new-session"
        }
        agent.nativeConversationID = restored ? "original-conversation" : "another-conversation"
        fixture.sessions.sessions[agent.sessionID] = agent
        fixture.sessions.sessionsShowingInteraction.remove(session)
        fixture.sessions.report(agent.sessionID, .ready)
        reloaded.evaluateWatches()

        let saved = try #require(fixture.record(task.id)?.questionAnswer(requestID: requestID))
        #expect(saved.delivery == (restored ? .sent : .cancelled))
        #expect(try messages(fixture, to: task).count == (restored ? 1 : 0))
        #expect((fixture.record(task.id)?.replyRequest == nil) == (restored == false))
    }

    @Test func aTaskKeepsTheLatestOutcomes() {
        var record = TaskRecord(createdAt: Date(), text: "t", title: "t", slug: "t", source: .cli)
        let ids = (0..<10).map { _ in UUID() }
        for id in ids {
            record.recordQuestionAnswer(TaskQuestionAnswer(requestID: id, outcome: .inTask, at: Date()))
        }
        record.recordQuestionAnswer(TaskQuestionAnswer(requestID: ids[9], outcome: .card, at: Date(), delivery: .queued))
        #expect(record.questionAnswers?.map(\.requestID) == Array(ids[2...9]))
        #expect(record.questionAnswer(requestID: ids[9])?.outcome == .card)
        #expect(record.questionAnswer(requestID: ids[0]) == nil)
    }
}
