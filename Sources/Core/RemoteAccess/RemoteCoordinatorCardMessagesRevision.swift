import CryptoKit
import Foundation
import RemoteProtocol

extension RemoteCoordinatorCardMessages {
    /// These events of one projection, with their revision: the first 16 hex
    /// digits of the SHA-256 of the conversation, the projection and the
    /// sequences. An event never changes, so its sequence names its text.
    /// Events that are no agent's message are left out.
    public init(
        conversationID: RemoteConversationID,
        projectionRunID: RemoteProjectionRunID,
        projectionGeneration: UInt64,
        events: [ConversationEvent]
    ) {
        let messages = events.compactMap { event -> RemoteCoordinatorCardMessage? in
            guard case .assistantMessage(let payload) = event.payload else { return nil }
            return RemoteCoordinatorCardMessage(sequence: event.sequence, timestamp: event.timestamp, text: payload.text)
        }
        .suffix(RemoteCoordinatorCardMessagesPolicy.limit)
        let names = [
            conversationID.rawValue.uuidString, projectionRunID.rawValue.uuidString, String(projectionGeneration),
        ] + messages.map { String($0.sequence) }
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
