import ConversationUI
import CoreState
import Foundation
import RemoteProtocol

/// Which of the coordinator's messages with cards a paired device needs:
/// those with a card that can ask the user for something about a task that is
/// not finished, as the Mac's own rows use them
/// (`CoordinatorMessageCardHost.cards`). With them go the cards that the user
/// replied to (`ToasttyCardReplies`), read from the whole conversation and the
/// messages that wait, which a device does not have.
///
/// The session snapshot names the list's revision, and the Mac sends one at
/// each change, so each message is parsed once.
@MainActor
final class RemoteCoordinatorCardMessageIndex {
    struct Result {
        var events: [ConversationEvent]
        /// By event ID.
        var repliedCardIDs: [String: Set<String>]
    }

    private struct Key: Equatable {
        var count: Int
        var firstEventID: String?
        var lastEventID: String?
        var unfinishedTaskIDs: Set<UUID>
        var waitingMessages: [String]
    }

    private var messagesByEventID: [String: ToasttyCardMessage?] = [:]
    private var last: (key: Key, result: Result)?

    /// `events` are the conversation's messages with cards and the user's
    /// replies (`RemoteConversationProjectionStore.cardMessages`), and
    /// `waitingMessages` the texts of the messages that wait for the
    /// coordinator's prompt or for their echo.
    func messages(
        in events: [ConversationEvent], unfinishedTaskIDs: Set<UUID>, waitingMessages: [String] = []
    ) -> Result {
        // The events only grow at their end, and lose their oldest.
        let key = Key(
            count: events.count, firstEventID: events.first?.eventID, lastEventID: events.last?.eventID,
            unfinishedTaskIDs: unfinishedTaskIDs, waitingMessages: waitingMessages
        )
        if let last, last.key == key { return last.result }
        var known: [String: ToasttyCardMessage?] = [:]
        known.reserveCapacity(events.count)
        var parsed: [(event: ConversationEvent, message: ToasttyCardMessage)] = []
        for event in events {
            guard case .assistantMessage = event.payload else { continue }
            let message = messagesByEventID[event.eventID] ?? Self.parse(event)
            known[event.eventID] = message
            if let message { parsed.append((event, message)) }
        }
        messagesByEventID = known
        let marked = ToasttyCardReplies(events: events)
            .adding(waitingMessages: waitingMessages)
            .marking(parsed.map(\.message))
        var replied: [String: Set<String>] = [:]
        for (entry, message) in zip(parsed, marked) where message.repliedCardIDs.isEmpty == false {
            replied[entry.event.eventID] = message.repliedCardIDs
        }
        let result = Result(
            events: parsed.filter { $0.message.askingTaskIDs.contains(where: unfinishedTaskIDs.contains) }.map(\.event),
            repliedCardIDs: replied
        )
        last = (key, result)
        return result
    }

    private static func parse(_ event: ConversationEvent) -> ToasttyCardMessage? {
        // The row ID does not matter here.
        ToasttyCardMessage(event: event, projectionRunID: RemoteProjectionRunID(), projectionGeneration: 0)
    }
}
