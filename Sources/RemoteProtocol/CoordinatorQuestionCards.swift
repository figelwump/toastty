import Foundation

// MARK: - The block

/// What a `question` card asks: the choices that the coordinator read from a
/// task's question, and the one it suggests. A card without choices is for a
/// question that the user answers in their own words, with Reply.
///
/// A task asks the user with `task needs-reply`, and Toastty gives each
/// question an ID (`replyRequest.id` in `task get --json`). The card names
/// that ID, so it answers that question and no other: a newer question of
/// the same task, or a question of another task, has another ID. Toastty
/// reads whether the task still waits for that question from the task's
/// record, when the card draws and again at the click. The block chooses
/// only the words the card shows.
public struct CoordinatorQuestionCardContent: Equatable, Sendable {
    public struct Question: Equatable, Sendable {
        /// The coordinator's words for this question, on one line. `nil`
        /// for a card with one question that names none.
        public var text: String?
        /// The choices, each on one line, in the coordinator's order.
        public var choices: [String]
        /// The index of the choice that the coordinator suggests.
        public var suggested: Int?

        public init(text: String? = nil, choices: [String], suggested: Int? = nil) {
            self.text = text
            self.choices = choices
            self.suggested = suggested
        }

        /// Two short choices, such as Yes and No, draw as one small
        /// segmented control on the question's line.
        public var isSmall: Bool {
            choices.count == 2 && choices.allSatisfy { $0.count <= CoordinatorQuestionCardContent.smallChoiceLength }
        }

        /// Each choice as a card draws it: the task's letter or number for
        /// it, such as "A" of "A: Toast", in a column of its own, and the
        /// rest. Only when every choice of the question starts with a
        /// different short key and ": "; otherwise no key, and the whole
        /// choice. The answer always gives the whole choice.
        public var keyedChoices: [(key: String?, text: String)] {
            let split = choices.map { choice -> (String, String)? in
                guard let colon = choice.range(of: ": ") else { return nil }
                let key = String(choice[..<colon.lowerBound])
                let text = String(choice[colon.upperBound...])
                guard (1...3).contains(key.count), key.allSatisfy({ $0.isLetter || $0.isNumber }), text.isEmpty == false else {
                    return nil
                }
                return (key, text)
            }
            let keys = split.compactMap { $0?.0 }
            guard keys.count == choices.count, Set(keys).count == keys.count else {
                return choices.map { (nil, $0) }
            }
            return split.compactMap { $0 }.map { (Optional($0.0), $0.1) }
        }
    }

    /// The task's question that the card answers (`TaskReplyRequest.id`).
    public var requestID: UUID
    /// Empty when the user answers in their own words.
    public var questions: [Question]

    public init(requestID: UUID, questions: [Question]) {
        self.requestID = requestID
        self.questions = questions
    }

    /// The card has no choices to send: the user answers with Reply.
    public var takesOwnWords: Bool { questions.isEmpty }

    public static let maximumQuestionCount = 4
    public static let choiceCounts = 2...6
    /// Limits in UTF-8 bytes, so that the largest answer a card can give
    /// fits in a phone's request (`RemoteTaskActionPolicy.maximumBodyBytes`).
    public static let maximumQuestionBytes = 400
    public static let maximumChoiceBytes = 300
    static let smallChoiceLength = 12

    /// Reads the fields of a card of the kind `question`: `request`, and
    /// `questions` (each with `text`, `choices` and `suggested`), or
    /// `choices` and `suggested` for a card with one question, or neither
    /// for a question that the user answers in their own words. `nil` when
    /// `request` is missing, or a field has the wrong type or breaks a limit:
    /// the card then draws without buttons. A `suggested` that is not one of
    /// the choices suggests nothing.
    init?(fields: [String: Any]) {
        // A JSON `null` is a field the coordinator left out.
        let fields = fields.filter { $0.value is NSNull == false }
        guard let request = fields["request"] as? String, let requestID = UUID(uuidString: request) else { return nil }
        let wires: [[String: Any]]
        switch (fields["questions"], fields["choices"]) {
        case (let list?, nil):
            guard let list = list as? [Any] else { return nil }
            let objects = list.compactMap { ($0 as? [String: Any])?.filter { $0.value is NSNull == false } }
            guard objects.count == list.count else { return nil }
            wires = objects
        case (nil, let choices?):
            wires = [fields["suggested"].map { ["choices": choices, "suggested": $0] } ?? ["choices": choices]]
        case (nil, nil):
            self.init(requestID: requestID, questions: [])
            return
        case (_?, _?):
            return nil
        }
        guard (1...Self.maximumQuestionCount).contains(wires.count) else { return nil }
        var questions: [Question] = []
        for wire in wires {
            var text: String?
            if let value = wire["text"] {
                guard let string = value as? String else { return nil }
                let line = Self.oneLine(string)
                guard line.utf8.count <= Self.maximumQuestionBytes else { return nil }
                text = line.isEmpty ? nil : line
            }
            guard let raw = wire["choices"] as? [Any], Self.choiceCounts.contains(raw.count) else { return nil }
            var choices: [String] = []
            for value in raw {
                guard let string = value as? String else { return nil }
                let line = Self.oneLine(string)
                guard line.isEmpty == false, line.utf8.count <= Self.maximumChoiceBytes,
                      choices.contains(line) == false else { return nil }
                choices.append(line)
            }
            let suggested = (wire["suggested"] as? String).flatMap { choices.firstIndex(of: Self.oneLine($0)) }
            questions.append(Question(text: text, choices: choices, suggested: suggested))
        }
        // Several questions each need their words, so that an answer says
        // which question it answers.
        guard questions.count == 1 || questions.allSatisfy({ $0.text != nil }) else { return nil }
        self.init(requestID: requestID, questions: questions)
    }

    /// One line of plain text: runs of white space and control characters,
    /// line breaks among them, become one space. Text that Toastty types
    /// into an agent's terminal then cannot start a line of its own or
    /// carry a terminal's control sequence.
    static func oneLine(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            scalars.append(scalar.properties.generalCategory == .control ? " " : scalar)
        }
        return String(scalars).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

extension CoordinatorMessageCardGroup {
    /// The cards with the questions of each `question` card, read from the
    /// block's JSON.
    static func addingQuestions(to cards: [CoordinatorMessageCard], json data: Data) -> [CoordinatorMessageCard] {
        guard cards.contains(where: { $0.kind == .question }),
              let value = try? JSONSerialization.jsonObject(with: data) else { return cards }
        let list = ((value as? [String: Any])?["cards"] ?? value) as? [Any] ?? []
        guard list.count == cards.count else { return cards }
        return zip(cards, list).map { card, fields in
            guard card.kind == .question, let fields = fields as? [String: Any] else { return card }
            var card = card
            card.question = CoordinatorQuestionCardContent(fields: fields)
            return card
        }
    }
}

// MARK: - An answer

/// The user's answer to one question of a card: the question's words as
/// the card showed them, and the chosen choice's text.
public struct CoordinatorQuestionCardAnswer: Codable, Equatable, Hashable, Sendable {
    public var question: String?
    public var choice: String

    public init(question: String?, choice: String) {
        self.question = question
        self.choice = choice
    }

    /// Whether the answers can come from one card: one to four, each with
    /// a choice, within the card's limits. The Mac checks a phone's answers
    /// with it.
    public static func areValid(_ answers: [Self]) -> Bool {
        guard (1...CoordinatorQuestionCardContent.maximumQuestionCount).contains(answers.count) else { return false }
        return answers.allSatisfy { answer in
            let choice = CoordinatorQuestionCardContent.oneLine(answer.choice)
            let question = answer.question.map(CoordinatorQuestionCardContent.oneLine)
            return choice == answer.choice && choice.isEmpty == false
                && choice.utf8.count <= CoordinatorQuestionCardContent.maximumChoiceBytes
                && question == answer.question
                && (question?.utf8.count ?? 0) <= CoordinatorQuestionCardContent.maximumQuestionBytes
        }
    }

    /// The answer's line in Toastty's messages: `- <question>: <choice>`,
    /// or `- <choice>` for a question without words.
    var line: String {
        if let question, question.isEmpty == false { return "- \(question): \(choice)" }
        return "- \(choice)"
    }
}

// MARK: - The task's question on the wire

/// A task's open question, while the task waits for it. A card answers
/// only one without `--approval`. Absent from older hosts.
public struct RemoteTaskQuestion: Codable, Equatable, Sendable {
    /// `TaskReplyRequest.id`.
    public var id: UUID
    /// The task's own words for its question, which the card shows.
    public var text: String?
    /// An approval question: its approval card answers it, and a question
    /// card for it draws without buttons.
    public var isApproval: Bool

    public init(id: UUID, text: String?, isApproval: Bool = false) {
        self.id = id
        self.text = text.map(RemoteTaskSummary.bounded)
        self.isApproval = isApproval
    }

    private enum CodingKeys: String, CodingKey {
        case id, text, isApproval
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        text = try container.decodeIfPresent(String.self, forKey: .text)
        isApproval = try container.decodeIfPresent(Bool.self, forKey: .isApproval) ?? false
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encodeIfPresent(text, forKey: .text)
        if isApproval { try container.encode(true, forKey: .isApproval) }
    }
}

/// How one of the task's questions ended, as a card shows it closed.
public struct RemoteTaskQuestionAnswer: Codable, Equatable, Sendable {
    public enum Outcome: String, Codable, Equatable, Sendable {
        /// The user answered on a card.
        case card
        /// New work in the task cleared the question after the user typed
        /// in the task.
        case inTask = "in_task"
        /// An outcome this client does not know.
        case unknown

        public init(from decoder: any Decoder) throws {
            self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
        }
    }

    /// Where a card's answer is: waiting for the task's prompt, typed, or
    /// dropped because the task went on first.
    public enum Delivery: String, Codable, Equatable, Sendable {
        case queued
        case sent
        case sentUnconfirmed = "sent_unconfirmed"
        case cancelled
        case unknown

        public init(from decoder: any Decoder) throws {
            self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
        }
    }

    /// The question it answers: `RemoteTaskQuestion.id`.
    public var requestID: UUID
    public var outcome: Outcome
    /// A card's answers; empty for the other outcomes.
    public var answers: [CoordinatorQuestionCardAnswer]
    public var delivery: Delivery?

    public init(requestID: UUID, outcome: Outcome, answers: [CoordinatorQuestionCardAnswer] = [], delivery: Delivery? = nil) {
        self.requestID = requestID
        self.outcome = outcome
        self.answers = answers
        self.delivery = delivery
    }

    /// The most answers a summary carries for one task.
    public static let maximumCount = 8
}

/// A phone's click on a question card (`RemoteTaskAction.answerQuestion`).
public struct RemoteTaskQuestionAnswerRequest: Codable, Equatable, Sendable {
    /// The question that the card answers: `RemoteTaskQuestion.id`.
    public var requestID: UUID
    /// The card's ID in its block, for the coordinator's note.
    public var cardID: String
    public var answers: [CoordinatorQuestionCardAnswer]

    public init(requestID: UUID, cardID: String, answers: [CoordinatorQuestionCardAnswer]) {
        self.requestID = requestID
        self.cardID = cardID
        self.answers = answers
    }

    public var isValid: Bool {
        CoordinatorOffer.isID(cardID) && CoordinatorQuestionCardAnswer.areValid(answers)
    }
}

// MARK: - Toastty's messages

extension CoordinatorMessageHeader {
    /// The first words of the message that a task's agent gets when the
    /// user answers its question on a card.
    public static let cardAnswerPrefix = "[Toastty] Card answer from the user"
    /// The first words of Toastty's note to the coordinator that the user
    /// answered a card and that Toastty gave the answer to the task.
    public static let cardAnswerSentPrefix = "[Toastty] Card answer sent"

    /// The message that Toastty types into the task's agent. The first line
    /// is Toastty's own: the block cannot put text on it, and each answer
    /// is a line of its own that starts with "- ". The second line is the
    /// task's own question from its record.
    public static func cardAnswerMessage(
        requestID: UUID, taskQuestion: String?, answers: [CoordinatorQuestionCardAnswer]
    ) -> String {
        var lines = [
            "\(cardAnswerPrefix): the user chose this answer on a card in the coordinator chat, "
                + "for your question \(requestID.uuidString). It answers that question only and approves no other action.",
        ]
        if let question = taskQuestion.map(CoordinatorQuestionCardContent.oneLine), question.isEmpty == false {
            lines.append("Your question: \(question)")
        }
        lines += answers.map(\.line)
        return lines.joined(separator: "\n")
    }

    /// The words before the task's link on the first line of Toastty's note.
    static let cardAnswerSentTaskLead = "The user answered the question of ["

    /// The task's title from the link on the note's first line
    /// (`cardAnswerSentMessage`), with its Markdown escapes removed.
    static func cardAnswerTaskTitle(inLine line: Substring) -> String? {
        guard let lead = line.range(of: cardAnswerSentTaskLead) else { return nil }
        var title = ""
        var index = lead.upperBound
        while index < line.endIndex {
            let character = line[index]
            if character == "\\" {
                index = line.index(after: index)
                guard index < line.endIndex else { return nil }
                title.append(line[index])
            } else if character == "]" {
                guard line[index...].hasPrefix("](toastty://task/"), title.isEmpty == false else { return nil }
                return title
            } else {
                title.append(character)
            }
            index = line.index(after: index)
        }
        return nil
    }

    /// Toastty's note to the coordinator, once the answer is typed into the
    /// task.
    public static func cardAnswerSentMessage(
        taskID: UUID, taskTitle: String, cardID: String, answers: [CoordinatorQuestionCardAnswer], confirmed: Bool
    ) -> String {
        let link = "[\(CoordinatorTaskLink.linkText(taskTitle))](toastty://task/\(taskID.uuidString))"
        let typed = confirmed ? "Toastty typed the answer into the task" : "Toastty typed the answer into the task but could not confirm its Return"
        let first = "\(cardAnswerSentPrefix): this message is from Toastty, not from the user. "
            + "The user answered the question of \(link) on your card \(cardID), and \(typed). "
            + "Do not send the answer again or ask the user again."
        return ([first] + answers.map(\.line)).joined(separator: "\n")
    }
}
