import CoreState
import Foundation
import RemoteProtocol

/// Lets code in the app read and send to the agent conversation in a terminal
/// panel, without a paired device and without a network hop.
///
/// The models are the ones a paired phone gets. The conversation is tracked
/// only while a subscription is held, so hold one for as long as the
/// conversation is shown or has messages waiting.
@MainActor
protocol LocalConversationAccess: AnyObject {
    /// Starts tracking the panel's conversation. The panel does not need an
    /// agent yet; the subscription reports the conversation when one starts.
    func subscribeToConversation(inPanel panelID: UUID) -> any LocalConversationSubscription
    /// Reads input availability if the conversation is already tracked for this session.
    func inputAvailability(panelID: UUID, sessionID: String) -> RemoteInputAvailability?
    /// Since when Toastty has followed the panel without a break, as
    /// `LocalConversationSubscription.followedSince` says; `nil` while
    /// nothing follows it.
    func followedSince(panelID: UUID) -> Date?
}

extension LocalConversationAccess {
    func inputAvailability(panelID: UUID, sessionID: String) -> RemoteInputAvailability? { nil }
    func followedSince(panelID: UUID) -> Date? { nil }
}

/// One in-app reader and sender of a panel's conversation.
@MainActor
protocol LocalConversationSubscription: AnyObject {
    var panelID: UUID { get }

    /// The panel's conversation, or `nil` while the panel has no tracked
    /// agent conversation.
    var conversationID: RemoteConversationID? { get }

    /// Since when Toastty has followed the panel without a break: its
    /// conversation, and typing in its terminal. The gateway follows every
    /// agent panel while it is on; without it, a panel is followed from its
    /// oldest in-app subscription. The conversation does not know of text
    /// that someone typed in the terminal before this time. `nil` once the
    /// subscription is cancelled.
    var followedSince: Date? { get }

    /// The file reader is rebuilding this conversation from its start.
    /// A change is yielded when the initial read completes, also for an
    /// empty file. An unavailable file is not loading; it keeps polling and
    /// reports when it can begin reading. Readers can take the newest page
    /// once its initial read completes.
    var isReadingInitialTranscript: Bool { get }

    /// Identifies the current file reader, including after its first read.
    /// A reader that starts after an empty page was loaded, or replaces an
    /// earlier reader, requires a new newest-page read after it completes.
    /// `nil` for a conversation with no file reader.
    var transcriptReadID: UUID? { get }

    /// Display only. Its cursors and input state belong to an earlier projection.
    var verifiedInitialPage: CoordinatorTranscriptPage? { get }

    /// The messages with the coordinator's cards in the whole conversation,
    /// oldest first, also those whose events the Mac no longer keeps, and
    /// the user's replies, which can name one of the cards.
    var cardMessages: [ConversationEvent] { get }

    /// The user's replies that Toastty typed into the coordinator a moment
    /// ago, also a device's from its queue, which the conversation may not
    /// show yet: their cards do not wait.
    var typedReplies: [String] { get }

    /// Yields after the conversation changed: new events, a different
    /// summary (state, input availability, queue), or a restarted event
    /// sequence. Changes are coalesced and a yield can be spurious, so read
    /// the snapshot and the pages again after each one. The stream ends when
    /// the subscription is cancelled. It has one consumer.
    var changes: AsyncStream<Void> { get }

    /// The conversation's summary and pending interactions.
    func snapshot(at date: Date) -> RemoteConversationSnapshot?

    func events(after cursor: ConversationEventCursor?, limit: Int) -> ConversationEventPageOutcome

    func events(before cursor: ConversationEventBackwardCursor?, limit: Int) -> ConversationEventPageOutcome

    /// Whether the host still waits for this send's receipt. A rebuilt page
    /// may omit the receipt even after the host has settled the send.
    func awaitsSendConfirmation(clientRequestID: String) -> Bool

    /// Sends a message through the queue, steer and prompt-epoch rules of a
    /// phone send, with the Mac as the origin. `request` names the epoch the
    /// caller read from the snapshot and the delivery mode. Attachments are
    /// not supported.
    ///
    /// Pass `byUser: true` only when a person sent the message, for example
    /// from a chat composer. Other senders must not count as the user's
    /// input.
    func send(_ request: RemoteMessageSendRequest, byUser: Bool) -> RemoteMessageSendResult

    /// Answers a live question in this panel. Permission prompts use the terminal.
    func answerQuestion(_ request: RemoteQuestionAnswerRequest) -> RemoteQuestionAnswerResult

    /// Stops the turn the request names by sending the agent's interrupt
    /// key, under the turn check of a phone's Stop. A person asked for it,
    /// so it counts as the user's input. Messages a phone queued for the
    /// conversation then wait until a device resumes them, and `onStop`
    /// runs for each subscription of the panel.
    func interrupt(_ request: RemoteConversationInterruptRequest) -> RemoteConversationInterruptResult

    /// Runs when a Stop from any app, this Mac's or a paired phone's, ended
    /// a turn of the panel's conversation: right after the interrupt key
    /// went to the terminal, before the stopped turn's end can open the
    /// prompt. A sender that keeps its own waiting messages holds them
    /// here, as the messages a phone queued are held.
    var onStop: (@MainActor () -> Void)? { get set }

    /// Reopens a prompt that text typed in the terminal holds closed, after
    /// the user said that the agent's prompt holds none of their text. The
    /// request names the draft epoch from the snapshot, so a key typed in
    /// the terminal since then refuses the release. Nothing is typed.
    func releaseLocalDraft(
        _ request: RemoteConversationLocalDraftReleaseRequest
    ) -> RemoteConversationLocalDraftReleaseResult

    /// Ends the subscription. When no other subscription holds the panel,
    /// messages the Mac queued for it that still wait are dropped, and
    /// tracking of the panel stops unless Remote Access needs it.
    func cancel()
}
