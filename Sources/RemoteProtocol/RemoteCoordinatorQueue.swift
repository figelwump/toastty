import Foundation

/// The coordinator's own waiting messages, as the Mac shares them with a
/// paired device.
///
/// The coordinator has two queues. Its conversation's send queue holds what
/// a device's chat queued (`RemoteConversationInputControl.queuedMessages`).
/// The coordinator's own queue holds the other messages for it: the Mac
/// chat's, quick entry's from the Mac and from a device, and those that
/// `coordinator send` brought. This is that second queue. A Stop holds the
/// messages that wait in both queues, and `heldSetToken` names that Stop.
///
/// The messages hold text the user has not sent yet, so they stay off the
/// session list, which browsers also read. The coordinator's workspace
/// carries only `RemoteWorkspaceSummary.coordinatorQueueRevision`, and a
/// native device reads the messages from `RemoteCoordinatorQueuePolicy.path`
/// when the revision is new. The Mac sends display text only: the names of
/// attached files, never their paths.
///
/// The same read carries what the Mac's chat says above its composer about
/// a direct session's cut-off turn (`cutOffTurn`) and about the
/// coordinator's agent that does not run (`endedAgent`), so that a device's
/// chat can say it too. Both quote or concern the user's messages, and change
/// with the same revision.
public struct RemoteCoordinatorQueue: Codable, Equatable, Sendable {
    public var protocolVersion: String
    /// Names this queue: the Mac makes it from `conversationID`,
    /// `heldSetToken`, each entry's ID, hold and marks, `cutOffTurn` and
    /// `endedAgent`. The coordinator's workspace carries the same value.
    public var revision: String
    /// The coordinator's live conversation, which the actions name. `nil`
    /// while no agent of the coordinator runs: the messages then wait for
    /// one.
    public var conversationID: RemoteConversationID?
    /// Names the newest Stop while it holds messages in either queue. A
    /// device's Resume presents it, so a Resume that comes late cannot let
    /// a later Stop's messages go. `nil` while nothing is held.
    public var heldSetToken: String?
    /// The coordinator's queue, held entries first, each group in the order
    /// it is typed. At most `CoordinatorController.maximumQueuedEntries`.
    public var entries: [RemoteCoordinatorQueueEntry]
    /// The turn of the coordinator's live conversation that a quit of
    /// Toastty or of the agent cut off, while the Mac's chat says so. `nil`
    /// when there is none, and from an older Mac.
    public var cutOffTurn: RemoteCoordinatorCutOffTurn?
    /// The coordinator's direct session does not run, and none starts: its
    /// agent ended by itself, or its last start failed. `nil` otherwise,
    /// and from an older Mac.
    public var endedAgent: RemoteCoordinatorEndedAgent?

    public init(
        protocolVersion: String = RemoteGatewayProtocol.version,
        revision: String,
        conversationID: RemoteConversationID? = nil,
        heldSetToken: String? = nil,
        entries: [RemoteCoordinatorQueueEntry] = [],
        cutOffTurn: RemoteCoordinatorCutOffTurn? = nil,
        endedAgent: RemoteCoordinatorEndedAgent? = nil
    ) {
        self.protocolVersion = protocolVersion
        self.revision = revision
        self.conversationID = conversationID
        self.heldSetToken = heldSetToken
        self.entries = entries
        self.cutOffTurn = cutOffTurn
        self.endedAgent = endedAgent
    }

    public var heldEntries: [RemoteCoordinatorQueueEntry] { entries.filter(\.isHeld) }
    public var waitingEntries: [RemoteCoordinatorQueueEntry] { entries.filter { $0.isHeld == false } }
}

/// A turn of the coordinator's direct session that a quit cut off: the
/// agent took the message, and its reply may be missing or incomplete.
/// Nothing was sent again. A device can send the message again or dismiss
/// the notice (`RemoteConversationQueueAction.coordinatorSendCutOffAgain`,
/// `.coordinatorDismissCutOff`); a Mac that sends this takes both.
public struct RemoteCoordinatorCutOffTurn: Codable, Equatable, Sendable {
    /// Names the notice for the two actions, so that a late tap cannot act
    /// on a later notice.
    public var id: String
    /// The first line of the message, shortened, as the Mac's notice quotes
    /// it.
    public var message: String
    /// The direct session's agent, as the Mac's notice names it: "Claude
    /// Code" or "Codex". `nil` from a Mac that does not say.
    public var agentName: String?

    public init(id: String, message: String, agentName: String? = nil) {
        self.id = id
        self.message = message
        self.agentName = agentName
    }
}

/// The coordinator's agent does not run while Toastty on the Mac does: it
/// ended by itself, as a direct session or in the coordinator's terminal,
/// or its last start failed. An older Mac sends it only for a direct
/// session.
public struct RemoteCoordinatorEndedAgent: Codable, Equatable, Sendable {
    /// Why, as the Mac's chat says it: "Claude Code ended (status 9).", or
    /// the reason that the start failed.
    public var reason: String
    /// The conversation that the Mac can go on with, which
    /// `RemoteConversationQueueAction.coordinatorResumeAgent` names. The
    /// resumed agent's conversation has the same ID. `nil` when the Mac has
    /// no transcript to go on with: only a restart on the Mac helps then.
    public var resumableConversationID: RemoteConversationID?

    public init(reason: String, resumableConversationID: RemoteConversationID? = nil) {
        self.reason = reason
        self.resumableConversationID = resumableConversationID
    }
}

/// One message in the coordinator's own queue, as a chat's waiting bubble
/// shows it.
public struct RemoteCoordinatorQueueEntry: Codable, Equatable, Sendable {
    /// Names the entry for `RemoteConversationQueueAction.coordinatorRemove`.
    public var id: String
    /// The text as the Mac's chat shows it in the waiting bubble: without
    /// Toastty's first line and the folders of attached files. At most
    /// `RemoteCoordinatorQueuePolicy.maximumTextLength` characters.
    public var text: String
    /// The Mac cut `text` to its limit.
    public var isTextShortened: Bool
    /// Who sent a message that `coordinator send` brought, short: "task Fix
    /// the unread dot". `nil` for the user's own messages.
    public var sender: String?
    /// The coordinator's message that a reply answers. At most
    /// `RemoteCoordinatorQueuePolicy.maximumQuoteLength` characters.
    public var quote: String?
    /// The time of the quoted message, as the reply's first line wrote it.
    public var quoteTime: String?
    /// The names of the attached files. The files stay on the Mac.
    public var fileNames: [String]
    /// A Stop holds it until Resume.
    public var isHeld: Bool
    /// Toastty on the Mac quit while it typed this message, so the
    /// coordinator may have it already. It waits, held, until the user
    /// sends it again or removes it. An older Mac never sets it.
    public var typingWasInterrupted: Bool
    /// Toastty or the agent quit before the coordinator took this message,
    /// so the conversation does not have it. It waits, held, until the user
    /// sends it or removes it. An older Mac never sets it.
    public var quitBeforeTaken: Bool
    /// The ID that the message was first sent under, when the Mac brought
    /// it back under `id` after a quit: a device that sent it knows it by
    /// this ID, and its own record of the send is this entry. `nil` for
    /// any other entry, and from an older Mac.
    public var originalID: String?

    public init(
        id: String,
        text: String,
        isTextShortened: Bool = false,
        sender: String? = nil,
        quote: String? = nil,
        quoteTime: String? = nil,
        fileNames: [String] = [],
        isHeld: Bool = false,
        typingWasInterrupted: Bool = false,
        quitBeforeTaken: Bool = false,
        originalID: String? = nil
    ) {
        self.id = id
        self.text = text
        self.isTextShortened = isTextShortened
        self.sender = sender
        self.quote = quote
        self.quoteTime = quoteTime
        self.fileNames = fileNames
        self.isHeld = isHeld
        self.typingWasInterrupted = typingWasInterrupted
        self.quitBeforeTaken = quitBeforeTaken
        self.originalID = originalID
    }

    private enum CodingKeys: String, CodingKey {
        case id, text, isTextShortened, sender, quote, quoteTime, fileNames, isHeld, typingWasInterrupted
        case quitBeforeTaken, originalID
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        text = try container.decode(String.self, forKey: .text)
        isTextShortened = try container.decodeIfPresent(Bool.self, forKey: .isTextShortened) ?? false
        sender = try container.decodeIfPresent(String.self, forKey: .sender)
        quote = try container.decodeIfPresent(String.self, forKey: .quote)
        quoteTime = try container.decodeIfPresent(String.self, forKey: .quoteTime)
        fileNames = try container.decodeIfPresent([String].self, forKey: .fileNames) ?? []
        isHeld = try container.decodeIfPresent(Bool.self, forKey: .isHeld) ?? false
        typingWasInterrupted = try container.decodeIfPresent(Bool.self, forKey: .typingWasInterrupted) ?? false
        quitBeforeTaken = try container.decodeIfPresent(Bool.self, forKey: .quitBeforeTaken) ?? false
        originalID = try container.decodeIfPresent(String.self, forKey: .originalID)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(text, forKey: .text)
        if isTextShortened { try container.encode(true, forKey: .isTextShortened) }
        try container.encodeIfPresent(sender, forKey: .sender)
        try container.encodeIfPresent(quote, forKey: .quote)
        try container.encodeIfPresent(quoteTime, forKey: .quoteTime)
        if fileNames.isEmpty == false { try container.encode(fileNames, forKey: .fileNames) }
        if isHeld { try container.encode(true, forKey: .isHeld) }
        if typingWasInterrupted { try container.encode(true, forKey: .typingWasInterrupted) }
        if quitBeforeTaken { try container.encode(true, forKey: .quitBeforeTaken) }
        try container.encodeIfPresent(originalID, forKey: .originalID)
    }
}

/// What the chats on the Mac and on a device say about a direct session
/// that a quit cut off, so both say it in the same words. Each chat adds
/// the sentence that names its own buttons.
public enum CoordinatorCutOffText {
    /// The notice of a turn that a quit cut off, quoting the first line of
    /// its message, and naming the agent of the direct session.
    public static func turnCutOff(message: String, agentName: String) -> String {
        "The turn for “\(message)” was cut off: Toastty or \(agentName) quit during it. "
            + "Its reply may be missing or incomplete. Nothing was sent again."
    }

    /// The agent a notice names when the Mac does not say, or a phone does
    /// not know: an older Mac's direct session is always Claude Code.
    public static let defaultAgentName = "Claude Code"

    /// On a held message that the coordinator never took, naming the
    /// agent of the coordinator's conversation.
    public static func notSent(agentName: String) -> String {
        "Not sent: Toastty or \(agentName) quit before the coordinator took this message, "
            + "so the conversation does not have it."
    }
}

/// Wire contract for reading the coordinator's own queue.
public enum RemoteCoordinatorQueuePolicy {
    public static let path = "/api/coordinator.queue"
    /// Keeps a read of 50 entries small. Without Edit on a device, the
    /// whole text is not needed there.
    public static let maximumTextLength = 2_000
    public static let maximumQuoteLength = 500
}
