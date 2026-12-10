import CryptoKit
import Foundation
import RemoteProtocol

extension RemoteCoordinatorCardMessages {
    /// These events of one projection, with their revision: the first 16 hex
    /// digits of the SHA-256 of the conversation, the projection, the
    /// sequences and the cards that got a reply. An event never changes, so
    /// its sequence names its text. Events that are no agent's message are
    /// left out. `repliedCardIDs` names, by event ID, the cards that the user
    /// replied to.
    public init(
        conversationID: RemoteConversationID,
        projectionRunID: RemoteProjectionRunID,
        projectionGeneration: UInt64,
        events: [ConversationEvent],
        repliedCardIDs: [String: Set<String>] = [:]
    ) {
        let messages = events.compactMap { event -> RemoteCoordinatorCardMessage? in
            guard case .assistantMessage(let payload) = event.payload else { return nil }
            let replied = repliedCardIDs[event.eventID].flatMap { $0.isEmpty ? nil : $0.sorted() }
            return RemoteCoordinatorCardMessage(
                sequence: event.sequence, timestamp: event.timestamp, text: payload.text, repliedCardIDs: replied
            )
        }
        .suffix(RemoteCoordinatorCardMessagesPolicy.limit)
        // A message without a reply names itself as before, so a list without
        // replies keeps the revision that an older Mac gave it.
        let names = [
            conversationID.rawValue.uuidString, projectionRunID.rawValue.uuidString, String(projectionGeneration),
        ] + messages.map { message in
            [String(message.sequence)] + (message.repliedCardIDs.map { ["replied " + $0.joined(separator: ",")] } ?? [])
        }.flatMap { $0 }
        let digest = SHA256.hash(data: Data(names.joined(separator: "\n").utf8))
        self.init(
            revision: digest.prefix(8).map { String(format: "%02x", $0) }.joined(),
            conversationID: conversationID,
            projectionRunID: projectionRunID,
            projectionGeneration: projectionGeneration,
            messages: Array(messages)
        )
    }
}
