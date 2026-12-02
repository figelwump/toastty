import CoreState
import Foundation
import RemoteProtocol

/// The user's answers from a coordinator's question card, which go straight
/// to the task that asked.
///
/// A card names the task and the ID of its question (`TaskReplyRequest.id`).
/// The answer is saved first, then typed at the task agent's next open
/// prompt, as a checked approval answer is (`TaskCoordinator+Approval`): only
/// while the task still waits for that question, and only into the
/// conversation that asked. Toastty writes the message's first line; the
/// card gives only the words of its questions and choices. Once the answer
/// is typed, the coordinator gets a note, so that it does not ask again.
extension TaskCoordinator {
    /// Saves the answers of a question card for the task's question
    /// `requestID`, from a click on the Mac or on a phone. A repeat of the
    /// same answers returns the first: a second click, or the same click on
    /// the other device, sends nothing more. Throws, and saves nothing,
    /// when the task does not wait for that question now.
    @discardableResult
    func answerQuestion(
        taskID: UUID, requestID: UUID, cardID: String, answers: [CoordinatorQuestionCardAnswer]
    ) throws -> TaskQuestionAnswer {
        guard CoordinatorOffer.isID(cardID), CoordinatorQuestionCardAnswer.areValid(answers) else {
            throw TaskError("The card's answers are not valid.")
        }
        guard let record = records.record(id: taskID) else {
            throw TaskError("Toastty no longer has this task.")
        }
        // Before the checks of the open question: the first answer can
        // already have started the agent's turn, which clears the question.
        if let earlier = record.questionAnswer(requestID: requestID) {
            if earlier.outcome == .card, earlier.answers == answers { return earlier }
            throw TaskError(
                earlier.outcome == .card
                    ? "This question already has an answer."
                    : "The task no longer waits for this answer: you answered in the task."
            )
        }
        if let reason = finishedReason(record) {
            throw TaskError("The task no longer waits for this answer: \(reason).")
        }
        guard let request = record.replyRequest, request.id == requestID else {
            throw TaskError(
                record.replyRequest?.id != nil
                    ? "The task asked a newer question."
                    : "The task no longer waits for this answer."
            )
        }
        guard request.approvalID == nil else {
            throw TaskError("This question takes Approve or Decline on its approval card.")
        }
        // Only a question that the task's own agent asked has a conversation
        // (`needsReply`); the answer goes nowhere else.
        guard request.approvalOrigin != nil else {
            throw TaskError("The task no longer waits for this answer.")
        }
        if let session = liveAgentSession(of: record, ownAgentOnly: true), expects(session, for: request) == false {
            throw TaskError("This question belongs to an earlier conversation.")
        }
        let answer = TaskQuestionAnswer(
            requestID: requestID, outcome: .card, at: now(), cardID: cardID, answers: answers, delivery: .queued
        )
        try saveMergeState(taskID: taskID) { $0.recordQuestionAnswer(answer) }
        ToasttyLog.info("Saved the answer of a question card", category: .tasks, metadata: [
            "task_id": taskID.uuidString,
            "request_id": requestID.uuidString,
            "answers": String(answers.count),
        ])
        evaluateWatches()
        startWatchMonitorIfNeeded()
        return records.record(id: taskID)?.questionAnswer(requestID: requestID) ?? answer
    }

    /// Types each card answer that waits, at its task agent's open prompt.
    /// An answer whose question no longer waits, or whose conversation is
    /// gone, is dropped untyped. Then gives the coordinator the note of each
    /// answer that reached its task.
    func deliverQuestionAnswers(at: Date) {
        for record in records.records {
            guard var answer = record.questionAnswers?.last(where: { $0.delivery == .queued }) else { continue }
            guard let request = record.replyRequest, request.id == answer.requestID, request.approvalID == nil,
                  let origin = request.approvalOrigin, finishedReason(record) == nil else {
                settleQuestionAnswer(.cancelled, answer: answer, taskID: record.id)
                continue
            }
            guard let session = liveAgentSession(of: record, ownAgentOnly: true) else { continue }
            // It goes before a waiting `task send` message, whose turn would
            // clear the question, and takes the prompts that such a message
            // takes: also that of an agent whose turn an error ended.
            guard wasInterruptedAtQuit(record) == false,
                  let turnEnd = automaticPromptTurnEnd(for: session, yieldsToSteer: false, rest: .reportedOrStopped) else {
                continue
            }
            if expects(session, for: request) == false {
                // A resumed conversation can report its ID late.
                if origin.conversationID != nil, origin.provider == session.agent.rawValue,
                   session.nativeConversationID == nil {
                    continue
                }
                settleQuestionAnswer(.cancelled, answer: answer, taskID: record.id, closeQuestion: true)
                continue
            }
            answer.sessionID = session.sessionID
            // Saved before typing: after a crash or an uncertain Return, a
            // second copy could join the first at the prompt.
            guard settleQuestionAnswer(.sentUnconfirmed, answer: answer, taskID: record.id) else { continue }
            let message = CoordinatorMessageHeader.cardAnswerMessage(
                requestID: answer.requestID, taskQuestion: request.question, answers: answer.answers
            )
            switch deliver(message, to: session, taskID: record.id, automaticPromptTurnEnd: turnEnd) {
            case .delivered:
                settleQuestionAnswer(.sent, answer: answer, taskID: record.id)
            case .uncertain:
                break
            case .unavailable:
                answer.sessionID = nil
                settleQuestionAnswer(.queued, answer: answer, taskID: record.id)
            }
        }
        tellCoordinator(at: at)
    }

    /// The question of `record` ends with new work in its task: the turn
    /// either types a card's answer, or comes from something else. A card
    /// answer that still waits is dropped. A question without a card's
    /// answer, which the user typed into the task since it was asked, ends
    /// as answered in the task. Call it before the question clears.
    func noteQuestionEnds(_ record: TaskRecord, at: Date) -> ((inout TaskRecord) -> Void)? {
        guard let request = record.replyRequest, let requestID = request.id, request.approvalID == nil else { return nil }
        if var answer = record.questionAnswer(requestID: requestID) {
            guard answer.delivery == .queued else { return nil }
            answer.delivery = .cancelled
            return { $0.recordQuestionAnswer(answer) }
        }
        // Only the asking agent's own terminal, or a phone's message to it:
        // typing in another shell of the task space answers nothing.
        guard let session = liveAgentSession(of: record, ownAgentOnly: true),
              let typedAt = sessions?.lastUserInputAt(panelID: session.panelID), typedAt > request.askedAt else { return nil }
        let answer = TaskQuestionAnswer(requestID: requestID, outcome: .inTask, at: at)
        return { $0.recordQuestionAnswer(answer) }
    }

    @discardableResult
    private func settleQuestionAnswer(
        _ state: TaskQuestionAnswer.Delivery, answer: TaskQuestionAnswer, taskID: UUID, closeQuestion: Bool = false
    ) -> Bool {
        var updated = answer
        updated.delivery = state
        do {
            try saveMergeState(taskID: taskID) { record in
                record.recordQuestionAnswer(updated)
                if closeQuestion, record.replyRequest?.id == answer.requestID {
                    record.replyRequest = nil
                }
            }
            return true
        } catch {
            ToasttyLog.warning("Could not save the answer of a question card", category: .tasks, metadata: [
                "task_id": taskID.uuidString, "request_id": answer.requestID.uuidString, "delivery": state.rawValue,
            ])
            return false
        }
    }

    /// Types the coordinator's note for each card answer that reached its
    /// task, through the one way into the coordinator for both its kinds.
    /// It is Toastty's message, not the user's: it waits for an open prompt
    /// and never goes into a running turn. The answer's record keeps
    /// whether the note was typed, as a wake digest's outbox does, so a
    /// note that waits survives a quit and is typed once.
    private func tellCoordinator(at: Date) {
        for record in records.records {
            guard let answer = record.questionAnswers?.last(where: { $0.awaitsCoordinatorNote(at: at) }) else { continue }
            func noted() {
                var updated = answer
                updated.coordinatorNotedAt = at
                saveOrDefer(taskID: record.id) { $0.recordQuestionAnswer(updated) }
            }
            guard let controller = coordinatorController, let cardID = answer.cardID else {
                noted()
                continue
            }
            let note = CoordinatorMessageHeader.cardAnswerSentMessage(
                taskID: record.id, taskTitle: record.title, cardID: cardID, answers: answer.answers,
                confirmed: answer.delivery == .sent
            )
            do {
                guard try controller.send(note, queueWhenHeld: false).wasTyped else { continue }
            } catch {
                // No coordinator runs: nobody needs the note.
                ToasttyLog.info("Gave up the coordinator's note about a card's answer", category: .tasks, metadata: [
                    "task_id": record.id.uuidString, "error": error.localizedDescription,
                ])
            }
            noted()
        }
    }
}
