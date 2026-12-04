import Foundation

/// One card that the coordinator asks Toastty to draw in its chat: a thing
/// that asks the user for something about one task.
///
/// The coordinator writes its cards as one fenced code block with the
/// language `toastty-cards` in a chat message, as it writes its offers. The
/// block names the task, the kind of card and the coordinator's own words.
/// Everything else that the card shows, such as the task's title, stage and
/// pull request, and every button, comes from Toastty's record of the task
/// when the card draws. So the block is data from an agent: it cannot add
/// an action or say what Toastty knows about a task.
public struct CoordinatorMessageCard: Equatable, Sendable, Identifiable {
    /// The kinds of card that this build draws. A card of another kind is
    /// still a card: the chat draws it without buttons.
    public enum Kind: String, Equatable, Sendable {
        /// A pull request, or work without one, waits for the user's review.
        case review
        /// The task stopped, and only the user can move it on: its setup,
        /// its agent, or its cleanup.
        case stopped
        /// A release task finished its release.
        case released
        /// Tells the user one thing about a task and asks nothing. It draws
        /// as one line.
        case note
        /// A task's question. The user's click on a choice answers the task,
        /// or the user answers in their own words with Reply
        /// (`CoordinatorQuestionCards.swift`).
        case question
    }

    /// The coordinator's name for the card, unique in its block.
    public var id: String
    /// The task that the card is about.
    public var taskID: UUID
    /// The kind as the block names it, in lowercase.
    public var kindName: String
    /// The coordinator's words for the card, as Markdown. Empty when it
    /// wrote none.
    public var text: String
    /// What a `question` card asks. `nil` for another kind, and for a
    /// question card whose fields break a rule: it draws without buttons.
    public var question: CoordinatorQuestionCardContent?

    public init(
        id: String, taskID: UUID, kindName: String, text: String = "",
        question: CoordinatorQuestionCardContent? = nil
    ) {
        self.id = id
        self.taskID = taskID
        self.kindName = kindName
        self.text = text
        self.question = question
    }

    /// `nil` for a kind that this build does not know.
    public var kind: Kind? { Kind(rawValue: kindName) }
}

/// The cards of one block.
public struct CoordinatorMessageCardGroup: Equatable, Sendable {
    /// The language of the fenced code block that holds the cards.
    public static let codeLanguage = "toastty-cards"
    /// A message with cards contains this text. A message without it has
    /// none, so a reader need not parse it.
    public static let fenceMarker = "```" + codeLanguage
    /// A block with more cards than this is not a group.
    public static let maximumCardCount = 20

    public var cards: [CoordinatorMessageCard]

    public init(cards: [CoordinatorMessageCard]) {
        self.cards = cards
    }

    /// Reads the text of a `toastty-cards` block: `{"cards": [...]}`, or
    /// the array alone. `nil` when the text is not JSON, has no card or too
    /// many, or when a card has no usable ID, an ID that another card of
    /// the block has, a task that is not a task ID, or no kind. The chat
    /// then shows the block as the text it is, so a broken block stays
    /// visible. Fields that this build does not read are left alone, so a
    /// later kind can add its own.
    public init?(json: String) {
        guard let data = json.data(using: .utf8) else { return nil }
        let decoder = JSONDecoder()
        let decoded: [Wire]
        if let wrapped = try? decoder.decode(WireGroup.self, from: data) {
            decoded = wrapped.cards
        } else if let list = try? decoder.decode([Wire].self, from: data) {
            decoded = list
        } else {
            return nil
        }
        guard decoded.isEmpty == false, decoded.count <= Self.maximumCardCount else { return nil }
        var seen: Set<String> = []
        var cards: [CoordinatorMessageCard] = []
        for wire in decoded {
            let kind = wire.kind.lowercased()
            guard CoordinatorOffer.isID(wire.id), seen.insert(wire.id).inserted,
                  let taskID = UUID(uuidString: wire.task),
                  CoordinatorOffer.isID(kind) else { return nil }
            cards.append(CoordinatorMessageCard(
                id: wire.id,
                taskID: taskID,
                kindName: kind,
                text: wire.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            ))
        }
        self.cards = Self.addingQuestions(to: cards, json: data)
    }

    private struct WireGroup: Decodable {
        var cards: [Wire]
    }

    private struct Wire: Decodable {
        var id: String
        var task: String
        var kind: String
        var text: String?
    }
}
