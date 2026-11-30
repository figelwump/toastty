import CoreState
import Foundation
import RemoteProtocol

/// Gives the text that a direct session's agent writes to the paired
/// devices, as `RemoteConversationLiveText` messages on the subscription
/// stream. The text is live state: it goes into no event, no history and no
/// saved state.
///
/// A session reports each piece. This class sends the whole text so far at
/// `sendInterval`, and at once when the text is new, when it went to the
/// conversation (the device then learns which row takes its place, before
/// it gets that row), and when it ended without a row. It sends only while
/// a native client is connected.
@MainActor
final class RemoteLiveTextBroadcaster {
    private struct Conversation {
        /// The newest text that the session reported.
        var text: ClaudeStreamSession.PartialText?
        /// What the devices have: the last text sent.
        var sent: Sent?
        var sentAt: ContinuousClock.Instant?
        /// Sends the newest text once the time between two sends is over.
        var send: Task<Void, Never>?
        /// For the log: what one text cost on the wire.
        var stats: Stats?

        var isEmpty: Bool { text == nil && sent == nil && send == nil && stats == nil }
    }

    private struct Sent: Equatable {
        var id: ClaudeStreamSession.PartialText.ID
        var wireTextBytes: Int
        var isTruncated: Bool
        var isInConversation: Bool
    }

    private struct Stats {
        var id: ClaudeStreamSession.PartialText.ID
        var since: ContinuousClock.Instant
        var frames = 0
        var bytes = 0
        var textBytes = 0
    }

    /// The least time between two messages of one text: 150 ms for a short
    /// text, and 30 ms more for each KB, up to 500 ms from 12 KB. Each
    /// message has the whole text so far, so a text's cost on the wire
    /// grows with its size times the number of its messages. A chat draws
    /// at `RemoteConversationLiveText.updateInterval`, which is shorter:
    /// at that pace an answer of 8.6 KB took 284 messages and 1.09 MB.
    static func sendInterval(textBytes: Int) -> Duration {
        .milliseconds(min(500, 150 + textBytes * 30 / 1_024))
    }

    /// Sends one message to every native client and returns its size in
    /// bytes, or 0 when none is connected.
    private let send: @MainActor (RemoteConversationLiveText) -> Int
    private var conversations: [RemoteConversationID: Conversation] = [:]
    /// A native client is connected. Without one nothing is made or sent.
    private(set) var hasNativeClients = false

    init(send: @escaping @MainActor (RemoteConversationLiveText) -> Int) {
        self.send = send
    }

    /// Takes the text that the conversation's direct session writes now,
    /// or `nil` when it has none. Called for each piece of the text.
    func note(_ text: ClaudeStreamSession.PartialText?, for conversationID: RemoteConversationID) {
        var conversation = conversations[conversationID] ?? Conversation()
        defer { conversations[conversationID] = conversation.isEmpty ? nil : conversation }
        conversation.text = text
        guard hasNativeClients else { return }
        guard let text else {
            end(&conversation, for: conversationID, reason: "ended")
            return
        }
        let newText = conversation.sent?.id != text.id
        let wentToConversation = text.isInTranscript && conversation.sent?.isInConversation != true
        if newText || wentToConversation {
            sendNow(&conversation, for: conversationID)
            return
        }
        // The devices have this text with its rows: nothing changes more.
        guard text.isInTranscript == false, conversation.send == nil, let sentAt = conversation.sentAt else { return }
        let due = sentAt + Self.sendInterval(textBytes: text.text.utf8.count)
        if ContinuousClock.now >= due {
            sendNow(&conversation, for: conversationID)
        } else {
            conversation.send = Task { @MainActor [weak self] in
                try? await Task.sleep(until: due, clock: .continuous)
                guard Task.isCancelled == false, let self,
                      var conversation = self.conversations[conversationID] else { return }
                conversation.send = nil
                if self.hasNativeClients { self.sendNow(&conversation, for: conversationID) }
                self.conversations[conversationID] = conversation.isEmpty ? nil : conversation
            }
        }
    }

    /// The conversation's direct session is gone: its text ends.
    func forget(_ conversationID: RemoteConversationID) {
        note(nil, for: conversationID)
    }

    /// Whether a native client is connected, and whether one just
    /// connected. A new client gets each text that an agent writes now. A
    /// text that went to the conversation is left out: its row is in the
    /// events that the client reads.
    func noteNativeClients(connected: Bool, newClient: Bool) {
        hasNativeClients = connected
        for conversationID in Array(conversations.keys) {
            guard var conversation = conversations[conversationID] else { continue }
            if connected == false {
                conversation.send?.cancel()
                conversation.send = nil
                conversation.sent = nil
                conversation.sentAt = nil
                logEnd(&conversation, reason: "no_client")
            } else if newClient, conversation.text?.isInTranscript == false {
                // The clients that have this text get it once more.
                sendNow(&conversation, for: conversationID, again: true)
            }
            conversations[conversationID] = conversation.isEmpty ? nil : conversation
        }
    }

    private func sendNow(
        _ conversation: inout Conversation,
        for conversationID: RemoteConversationID,
        again: Bool = false
    ) {
        conversation.send?.cancel()
        conversation.send = nil
        guard let text = conversation.text else { return }
        let wire = RemoteConversationLiveText.wireText(of: text.text)
        let sent = Sent(
            id: text.id, wireTextBytes: wire.text.utf8.count, isTruncated: wire.isTruncated,
            isInConversation: text.isInTranscript
        )
        // A text over the limit sends its start once. The next piece is
        // looked at after the usual time.
        guard again || sent != conversation.sent else {
            conversation.sentAt = .now
            return
        }
        if conversation.stats?.id != text.id {
            logEnd(&conversation, reason: "next_text")
            conversation.stats = Stats(id: text.id, since: .now)
        }
        let bytes = send(RemoteConversationLiveText(
            conversationID: conversationID,
            text: .init(
                id: .init(session: text.id.session, serial: text.id.serial),
                text: wire.text,
                rowEventIDs: text.transcriptFingerprints.map {
                    ConversationProjector.eventID(provider: .claude, fingerprint: $0)
                },
                isTruncated: wire.isTruncated
            )
        ))
        conversation.sent = sent
        conversation.sentAt = .now
        conversation.stats?.frames += 1
        conversation.stats?.bytes += bytes
        conversation.stats?.textBytes = text.text.utf8.count
        if text.isInTranscript { logEnd(&conversation, reason: "row") }
    }

    /// The text ended. A device that has it without its rows must hear so.
    /// One that has the rows' IDs shows the text until its row comes.
    private func end(_ conversation: inout Conversation, for conversationID: RemoteConversationID, reason: String) {
        conversation.send?.cancel()
        conversation.send = nil
        if let sent = conversation.sent, sent.isInConversation == false {
            let bytes = send(RemoteConversationLiveText(conversationID: conversationID, text: nil))
            conversation.stats?.frames += 1
            conversation.stats?.bytes += bytes
        }
        conversation.sent = nil
        conversation.sentAt = nil
        logEnd(&conversation, reason: reason)
    }

    /// Writes what one text cost on the wire, once, when its last message
    /// went out. `row` is the message that names the text's rows.
    private func logEnd(_ conversation: inout Conversation, reason: String) {
        guard let stats = conversation.stats else { return }
        conversation.stats = nil
        ToasttyLog.info("Sent a direct session's live text to paired devices", category: .automation, metadata: [
            "session": stats.id.session,
            "serial": String(stats.id.serial),
            "reason": reason,
            "frames": String(stats.frames),
            "frame_bytes": String(stats.bytes),
            "text_bytes": String(stats.textBytes),
            "sent_ms": String(Int((ContinuousClock.now - stats.since) / .milliseconds(1))),
        ])
    }
}
