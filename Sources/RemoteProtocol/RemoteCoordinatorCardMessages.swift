import Foundation

/// The coordinator's messages with cards that can still wait for the user, as
/// the Mac shares them with a paired device.
///
/// A device loads only the newest part of the coordinator's conversation, and
/// a card can wait for longer than that. From these messages, a device's chat
/// lists every card that waits, as the Mac's chat does. The messages hold only
/// what the conversation holds: whether a card still waits, and its buttons,
/// come from the task board.
///
/// The messages are too large for every session snapshot. The coordinator's
/// workspace carries only `RemoteWorkspaceSummary.coordinatorCardMessagesRevision`,
/// and a native device reads the messages from
/// `RemoteCoordinatorCardMessagesPolicy.path` when the revision is new.
public struct RemoteCoordinatorCardMessages: Codable, Equatable, Sendable {
    public var protocolVersion: String
    /// Names this list. The Mac makes it from the conversation, its
    /// projection and the messages' sequences.
    public var revision: String
    /// The coordinator's conversation, and the projection that `sequence`
    /// counts in. A message is the event of that sequence in the
    /// conversation that a device reads, while it reads the same projection.
    public var conversationID: RemoteConversationID
    public var projectionRunID: RemoteProjectionRunID
    public var projectionGeneration: UInt64
    /// Oldest first, at most `RemoteCoordinatorCardMessagesPolicy.limit`.
    public var messages: [RemoteCoordinatorCardMessage]

    public init(
        protocolVersion: String = RemoteGatewayProtocol.version,
        revision: String,
        conversationID: RemoteConversationID,
        projectionRunID: RemoteProjectionRunID,
        projectionGeneration: UInt64,
        messages: [RemoteCoordinatorCardMessage]
    ) {
        self.protocolVersion = protocolVersion
        self.revision = revision
        self.conversationID = conversationID
        self.projectionRunID = projectionRunID
        self.projectionGeneration = projectionGeneration
        self.messages = messages
    }
}

/// One message of the coordinator with cards.
public struct RemoteCoordinatorCardMessage: Codable, Equatable, Sendable {
    public var sequence: UInt64
    public var timestamp: Date
    /// The whole message, as the conversation has it.
    public var text: String
    /// The cards of the message that the user replied to, by the card's ID:
    /// a reply in the conversation, or one that waits for the coordinator's
    /// prompt on the Mac. Their rows do not wait any more. Absent from an
    /// older Mac, and when no card got a reply.
    public var repliedCardIDs: [String]?

    public init(sequence: UInt64, timestamp: Date, text: String, repliedCardIDs: [String]? = nil) {
        self.sequence = sequence
        self.timestamp = timestamp
        self.text = text
        self.repliedCardIDs = repliedCardIDs
    }
}

/// Wire contract for reading the coordinator's messages with cards.
public enum RemoteCoordinatorCardMessagesPolicy {
    public static let path = "/api/coordinator.card_messages"
    /// How many messages the Mac shares: the newest.
    public static let limit = 200
}
