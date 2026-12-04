import ConversationUI
import CoreState
import Foundation
import RemoteProtocol

/// Which of the coordinator's messages with cards a paired device needs:
/// those with a card that can ask the user for something about a task that is
/// not finished, as the Mac's own rows use them
/// (`CoordinatorMessageCardHost.cards`).
///
/// The session snapshot names the list's revision, and the Mac sends one at
/// each change, so each message is parsed once.
@MainActor
final class RemoteCoordinatorCardMessageIndex {
    private var taskIDsByEventID: [String: [UUID]] = [:]

    func messages(in events: [ConversationEvent], unfinishedTaskIDs: Set<UUID>) -> [ConversationEvent] {
        var known: [String: [UUID]] = [:]
        known.reserveCapacity(events.count)
        for event in events {
            known[event.eventID] = taskIDsByEventID[event.eventID] ?? Self.askingTaskIDs(of: event)
        }
        taskIDsByEventID = known
        return events.filter { event in
            known[event.eventID]?.contains(where: unfinishedTaskIDs.contains) == true
        }
    }

    private static func askingTaskIDs(of event: ConversationEvent) -> [UUID] {
        // The row ID does not matter here.
        ToasttyCardMessage(event: event, projectionRunID: RemoteProjectionRunID(), projectionGeneration: 0)?.askingTaskIDs ?? []
    }
}
