import Foundation
import RemoteProtocol

/// How one of a task's questions without `--approval` ended, for the
/// coordinator's question cards: the user's answers from a card, which
/// Toastty types into the task's agent, or the user's own typing in the
/// task.
///
/// A card's answer is saved before Toastty types it, as a checked approval
/// answer is (`TaskApprovalAnswer`): it waits for the agent's open prompt,
/// it is typed at most once, and it is dropped when the task stops waiting
/// for that question first.
public struct TaskQuestionAnswer: Codable, Equatable, Sendable {
    public enum Outcome: String, Codable, Equatable, Sendable {
        /// The user answered on a card.
        case card
        /// New work cleared the question after the user typed in the task.
        case inTask
        /// An outcome a later build wrote.
        case unknown

        public init(from decoder: any Decoder) throws {
            self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
        }
    }

    public typealias Delivery = TaskApprovalAnswer.Delivery

    /// The most outcomes a task keeps. An older card then shows its
    /// question as no longer waiting.
    public static let maximumKept = RemoteTaskQuestionAnswer.maximumCount

    /// The question: `TaskReplyRequest.id`.
    public let requestID: UUID
    public let outcome: Outcome
    public let at: Date
    /// A card's ID in its block, for the coordinator's note.
    public let cardID: String?
    public let answers: [CoordinatorQuestionCardAnswer]
    /// A card's answer only.
    public var delivery: Delivery?
    /// The session that the answer was typed into.
    public var sessionID: String?
    /// When the coordinator's note about the answer was typed, or Toastty
    /// gave it up because no coordinator runs. Saved, so that a note that
    /// waits for the coordinator's prompt survives a quit.
    public var coordinatorNotedAt: Date?

    /// How long a note waits for the coordinator's open prompt.
    public static let coordinatorNoteLifetime: TimeInterval = 24 * 60 * 60

    /// A card's answer reached the task, and the coordinator does not have
    /// its note yet.
    public func awaitsCoordinatorNote(at date: Date) -> Bool {
        outcome == .card && coordinatorNotedAt == nil && (delivery == .sent || delivery == .sentUnconfirmed)
            && date.timeIntervalSince(at) < Self.coordinatorNoteLifetime
    }

    public init(
        requestID: UUID, outcome: Outcome, at: Date, cardID: String? = nil,
        answers: [CoordinatorQuestionCardAnswer] = [], delivery: Delivery? = nil
    ) {
        self.requestID = requestID
        self.outcome = outcome
        self.at = at
        self.cardID = cardID
        self.answers = answers
        self.delivery = delivery
    }

    /// As a phone and the chat's cards read it.
    public var remote: RemoteTaskQuestionAnswer {
        let outcome: RemoteTaskQuestionAnswer.Outcome = switch self.outcome {
        case .card: .card
        case .inTask: .inTask
        case .unknown: .unknown
        }
        let delivery: RemoteTaskQuestionAnswer.Delivery? = self.delivery.map {
            switch $0 {
            case .queued: .queued
            case .sent: .sent
            case .sentUnconfirmed: .sentUnconfirmed
            case .cancelled: .cancelled
            }
        }
        return RemoteTaskQuestionAnswer(requestID: requestID, outcome: outcome, answers: answers, delivery: delivery)
    }
}

extension TaskRecord {
    /// How the question `requestID` ended, if Toastty knows.
    public func questionAnswer(requestID: UUID) -> TaskQuestionAnswer? {
        questionAnswers?.last { $0.requestID == requestID }
    }

    /// Saves how a question ended, in place of an earlier entry for it, and
    /// keeps the latest `TaskQuestionAnswer.maximumKept`.
    public mutating func recordQuestionAnswer(_ answer: TaskQuestionAnswer) {
        var answers = (questionAnswers ?? []).filter { $0.requestID != answer.requestID }
        answers.append(answer)
        questionAnswers = Array(answers.suffix(TaskQuestionAnswer.maximumKept))
    }
}
