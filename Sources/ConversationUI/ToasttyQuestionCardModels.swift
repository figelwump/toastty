import Foundation
import RemoteProtocol

// MARK: - What a click sends

/// A question card's answers, as the host gets them from a click: the task
/// as the card showed it, the question that the card answers, and each
/// answer in the words the card showed.
public struct ToasttyQuestionCardAnswerRequest: Equatable, Sendable {
    public var task: RemoteTaskSummary
    public var cardID: String
    public var requestID: UUID
    public var answers: [CoordinatorQuestionCardAnswer]

    public init(task: RemoteTaskSummary, cardID: String, requestID: UUID, answers: [CoordinatorQuestionCardAnswer]) {
        self.task = task
        self.cardID = cardID
        self.requestID = requestID
        self.answers = answers
    }
}

// MARK: - What a card shows

/// A question card: the block's questions, and where the task's question
/// stands now, from the task's record as the host holds it. The card takes
/// a click only while the task waits for the question that the card names.
struct ToasttyQuestionCard: Equatable {
    enum State: Equatable {
        /// The task waits for this question. `canAnswer` is false on a
        /// device that may not act on tasks.
        case open(canAnswer: Bool)
        /// The user answered on a card: these answers, and where they are.
        case answered([CoordinatorQuestionCardAnswer], RemoteTaskQuestionAnswer.Delivery?)
        /// The user typed in the task, and the question ended.
        case answeredInTask
        /// The task asked another question since.
        case newerQuestion
        /// The task does not wait for this question any more.
        case noLongerWaits
        /// The task was archived before the question had an answer.
        case archived
    }

    var task: RemoteTaskSummary
    var content: CoordinatorQuestionCardContent
    var state: State
    /// Archive Task…, on an open card that the user answers in their own
    /// words, while the task offers its archive
    /// (`ToasttyMessageCards.replyCardArchive`).
    var archive: RemoteTaskActionItem?

    /// `nil` for a card that draws plain: its questions break a rule, or
    /// the task's question is an approval, which its approval card answers.
    init?(_ card: CoordinatorMessageCard, task: RemoteTaskSummary, canActOnTasks: Bool) {
        guard let content = card.question else { return nil }
        self.task = task
        self.content = content
        if let answer = task.questionAnswers.last(where: { $0.requestID == content.requestID }) {
            switch answer.outcome {
            case .card: state = .answered(answer.answers, answer.delivery)
            case .inTask: state = .answeredInTask
            case .unknown: state = .noLongerWaits
            }
        } else if task.group == .archived {
            state = .archived
        } else if let question = task.question {
            guard question.isApproval == false || question.id != content.requestID else { return nil }
            state = question.id == content.requestID ? .open(canAnswer: canActOnTasks) : .newerQuestion
        } else {
            state = .noLongerWaits
        }
        archive = state == .open(canAnswer: true) && content.takesOwnWords ? ToasttyMessageCards.offeredArchive(for: task) : nil
    }

    /// The title of the card's Send button while it takes a click.
    var sendTitle: String? {
        guard state == .open(canAnswer: true), content.takesOwnWords == false else { return nil }
        return content.questions.count == 1 ? "Send answer" : "Send answers"
    }

    var isOpen: Bool {
        if case .open = state { return true }
        return false
    }

    /// The task's own words for the question that the card answers, from
    /// its record.
    var taskQuestion: String? {
        guard isOpen, let question = task.question, question.id == content.requestID else { return nil }
        return question.text
    }

    /// What Reply quotes on a card without choices: the question itself. The
    /// reply is the answer, and the message can hold several cards.
    var replyQuote: String? {
        guard content.takesOwnWords, let taskQuestion else { return nil }
        return CoordinatorMessageHeader.taskQuestionQuote(taskID: task.id, title: task.title, question: taskQuestion)
    }

    /// The closed line's words, such as "You answered A" or "You answered
    /// B, No". The task's title follows them on the line.
    var closedText: String {
        switch state {
        case .open: ""
        case .answered(let answers, _):
            "You answered " + answers.enumerated().map { shortChoice($1, question: $0) }.joined(separator: ", ")
        case .answeredInTask: "Answered in the task"
        case .newerQuestion: "The task asked a newer question"
        case .noLongerWaits: "No longer waits for this answer"
        case .archived: "Archived"
        }
    }

    /// An answer as the closed line names it: the choice's key, such as
    /// "A" of "A: Toast", when the card drew one, else the whole choice.
    private func shortChoice(_ answer: CoordinatorQuestionCardAnswer, question index: Int) -> String {
        guard content.questions.indices.contains(index) else { return answer.choice }
        let item = content.questions[index]
        guard let choice = item.choices.firstIndex(of: answer.choice), let key = item.keyedChoices[choice].key else {
            return answer.choice
        }
        return key
    }

    var wasCancelled: Bool {
        if case .answered(_, .cancelled?) = state { return true }
        return false
    }

    /// Where an answer is that did not plainly reach the task, under the
    /// closed line.
    var deliveryNote: String? {
        guard case .answered(_, let delivery) = state else { return nil }
        return switch delivery {
        case .queued?: "Waits for the task’s prompt."
        case .sentUnconfirmed?: "Toastty could not confirm that the task got it. Check the task’s terminal."
        case .cancelled?: "Not sent: the task went on before it could take the answer."
        case .sent?, .unknown?, nil: nil
        }
    }
}

extension ToasttyMessageCardTone {
    /// The stage color of "an agent asked you", as the sidebar draws it
    /// (`ToastyTheme.sessionNeedsApprovalText`, #E8A635).
    static let question = Self(red: 232 / 255, green: 166 / 255, blue: 53 / 255)
}
