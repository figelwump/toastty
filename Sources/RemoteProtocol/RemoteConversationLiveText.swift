import Foundation

/// The text of an agent's answer while the agent writes it, for one
/// conversation, as the Mac gives it to a paired device on the subscription
/// stream (`RemoteGatewayStreamMessage.conversationLiveText`).
///
/// It is live state and no part of the conversation: the conversation gets
/// the text as an event when the agent's message is complete. Latest wins: a
/// value replaces the one before it for the same conversation. Only a direct
/// session has such text, so only a conversation that the Mac runs that way
/// gets these messages.
public struct RemoteConversationLiveText: Equatable, Sendable {
    /// Names one text of one agent process. More of the same text keeps its
    /// ID. A later process of the same conversation is another session and
    /// counts its texts from 1 again.
    public struct ID: Codable, Hashable, Sendable {
        public var session: String
        public var serial: Int

        public init(session: String, serial: Int) {
            self.session = session
            self.serial = serial
        }
    }

    public struct Text: Equatable, Sendable {
        public var id: ID
        /// The whole text so far: the start of the finished message's text.
        public var text: String
        /// The event IDs of the conversation rows that carry this text,
        /// from the moment the Mac gave them to the conversation. Empty
        /// while the agent still writes. A client shows the text until a
        /// row with one of these IDs takes its place, so no text is
        /// compared.
        public var rowEventIDs: [String]
        /// The text is longer than `maximumTextBytes`, and `text` is its
        /// start.
        public var isTruncated: Bool

        public init(id: ID, text: String, rowEventIDs: [String] = [], isTruncated: Bool = false) {
            self.id = id
            self.text = text
            self.rowEventIDs = rowEventIDs
            self.isTruncated = isTruncated
        }

        public var isInConversation: Bool { rowEventIDs.isEmpty == false }
    }

    /// The most UTF-8 bytes of text that one message carries. A message has
    /// the whole text so far, so this bounds a message's size. A longer
    /// text stops growing on the device until its row comes.
    public static let maximumTextBytes = 48 * 1024

    /// The least time between two updates of one text: 100 ms, and more
    /// for a long text. The agent's text comes in pieces of a few words,
    /// often 30 in a few milliseconds. The Mac sends a text to a device at
    /// this pace, and a chat draws it at this pace: each draw reads the
    /// text as Markdown and lays it out again.
    public static func updateInterval(textBytes: Int) -> Duration {
        .milliseconds(100 + 50 * min(textBytes / 4_000, 4))
    }

    public var conversationID: RemoteConversationID
    /// The text now, or `nil` when the conversation has none: the text
    /// ended without a row.
    public var text: Text?

    public init(conversationID: RemoteConversationID, text: Text?) {
        self.conversationID = conversationID
        self.text = text
    }

    /// The start of `text` that fits `maximumTextBytes`, cut between two
    /// characters, and whether it is less than the whole text.
    public static func wireText(of text: String) -> (text: String, isTruncated: Bool) {
        let utf8 = text.utf8
        guard utf8.count > maximumTextBytes else { return (text, false) }
        var end = utf8.index(utf8.startIndex, offsetBy: maximumTextBytes)
        // A character is a few bytes; a long cluster of combining marks
        // falls back to a cut between two scalars.
        var steps = 0
        while end > utf8.startIndex, String.Index(end, within: text) == nil {
            if steps >= 64, end.samePosition(in: text.unicodeScalars) != nil { break }
            end = utf8.index(before: end)
            steps += 1
        }
        return (String(text[..<end]), true)
    }
}

extension RemoteConversationLiveText: Codable {
    private enum CodingKeys: String, CodingKey {
        case conversationID
        case id
        case text
        case rowEventIDs
        case truncated
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        conversationID = try container.decode(RemoteConversationID.self, forKey: .conversationID)
        let id = try container.decodeIfPresent(ID.self, forKey: .id)
        let text = try container.decodeIfPresent(String.self, forKey: .text)
        switch (id, text) {
        case (let id?, let text?):
            self.text = Text(
                id: id,
                text: text,
                rowEventIDs: try container.decodeIfPresent([String].self, forKey: .rowEventIDs) ?? [],
                isTruncated: try container.decodeIfPresent(Bool.self, forKey: .truncated) ?? false
            )
        case (nil, nil):
            // The ended form.
            self.text = nil
        default:
            // Half a text is no text and not the ended form: a reader
            // must not take a text away for it.
            throw DecodingError.dataCorruptedError(
                forKey: .id, in: container, debugDescription: "A live text needs both its ID and its text"
            )
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(conversationID, forKey: .conversationID)
        guard let text else { return }
        try container.encode(text.id, forKey: .id)
        try container.encode(text.text, forKey: .text)
        if text.rowEventIDs.isEmpty == false {
            try container.encode(text.rowEventIDs, forKey: .rowEventIDs)
        }
        if text.isTruncated {
            try container.encode(true, forKey: .truncated)
        }
    }
}
