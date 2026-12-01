import Foundation
import RemoteProtocol
import SwiftUI

/// An agent's message with a block of the coordinator's cards.
struct ToasttyCardMessage: Equatable, Sendable {
    var rowID: ToasttyTranscriptRowID
    var text: String
}

/// The coordinator's cards that wait for the user, for the count above the
/// message field. A card waits while its task's record still waits for
/// what the card asks (`ToasttyMessageCardPresentation.waitsForUser`), not
/// while the user has not scrolled to it. A task counts once: by its newest
/// card that waits, since a later card about the same task says more.
struct ToasttyWaitingCards: Equatable {
    struct Card: Equatable {
        var rowID: ToasttyTranscriptRowID
        var cardID: String
        var taskID: UUID
    }

    /// Oldest first.
    var cards: [Card]

    @MainActor
    static func make(messages: [ToasttyCardMessage], cards: ToasttyMessageCards) -> Self {
        var newestByTask: [UUID: (order: Int, card: Card)] = [:]
        var order = 0
        for message in messages {
            for block in ToasttyMarkdownText.blocks(message.text) {
                guard case .cards(let group) = block.style else { continue }
                for card in group.cards {
                    order += 1
                    let presentation = ToasttyMessageCardPresentation.make(
                        card,
                        task: cards.tasks[card.taskID],
                        canActOnTasks: cards.canActOnTasks,
                        canOpenTerminal: cards.actions.openTerminal != nil
                    )
                    guard presentation.waitsForUser else { continue }
                    newestByTask[card.taskID] = (order, Card(rowID: message.rowID, cardID: card.id, taskID: card.taskID))
                }
            }
        }
        return Self(cards: newestByTask.values.sorted { $0.order < $1.order }.map(\.card))
    }

    /// "1 card waits for you ↑" or "3 cards wait for you ↑".
    static func title(count: Int) -> String {
        count == 1 ? "1 card waits for you ↑" : "\(count) cards wait for you ↑"
    }
}

/// The count of the cards that wait, above the message field. A click moves
/// the transcript to the oldest of them. It shows nothing while no card
/// waits, and in a chat that draws no cards. Only the pill takes clicks:
/// the chat under the rest of its row scrolls as before.
struct ToasttyWaitingCardsBar: View {
    let messages: [ToasttyCardMessage]
    let reveal: (ToasttyWaitingCards.Card) -> Void
    @Environment(\.toasttyMessageCards) private var cards

    var body: some View {
        if let cards, messages.isEmpty == false {
            let waiting = ToasttyWaitingCards.make(messages: messages, cards: cards)
            if let oldest = waiting.cards.first {
                Button {
                    reveal(oldest)
                } label: {
                    Text(ToasttyWaitingCards.title(count: waiting.cards.count))
                        .conversationFont(.caption)
                        .foregroundStyle(ConversationDesignTokens.amberText)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 3)
                        // Opaque: the chat scrolls under the count.
                        .background {
                            Capsule().fill(ConversationDesignTokens.background)
                            Capsule().fill(ConversationDesignTokens.amber.opacity(0.1))
                        }
                        .overlay(Capsule().stroke(ConversationDesignTokens.amber.opacity(0.3), lineWidth: 1))
                        .contentShape(Capsule())
                }
                .conversationPlainButtonOnMac()
                .help("Show the oldest card that waits for you")
                .accessibilityLabel(ToasttyWaitingCards.title(count: waiting.cards.count).replacingOccurrences(of: " ↑", with: ""))
                .accessibilityHint("Shows the oldest of them")
                .accessibilityIdentifier("toastty-waiting-cards")
                .padding(.top, 6)
                .padding(.bottom, 4)
                .frame(maxWidth: .infinity)
            }
        }
    }
}
