import Foundation

/// A message that `task send --queue` left for a task's agent, or that a
/// `task send` without it could not type at once. Toastty types it at the
/// agent's next open prompt, never into a running turn, a permission
/// prompt, a question or text that someone typed at the prompt.
///
/// It is saved on the record of the task it is for, as a watch is saved on
/// the record of the task it notifies. So it waits across an agent restart
/// and an app relaunch, and goes to the agent that works on the task when
/// the prompt opens. After it leaves the queue, the record keeps it for a
/// while without its text, so that its sender can read the outcome with
/// `task get`.
public struct TaskQueuedMessage: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    /// What Toastty types: the sender's line, then the sender's text.
    /// Empty after the message leaves the queue.
    public var text: String
    /// The sender, as `task get` names it.
    public var from: String
    public var queuedAt: Date
    /// Set by Toastty when the sender is a child of the receiving task.
    public var fromChild: Bool?
    /// `true` for a message from a `task send` without `--queue`, which
    /// would have steered. It goes before Toastty's other messages, as a
    /// message for the agent's current turn would have, and waits only for
    /// an open prompt: not for the task's question, a turn that a quit cut
    /// off, or a finished task, at which such a send to an open prompt
    /// also types at once. `nil` for `--queue`.
    public var steer: Bool?
    /// `nil` while the message waits.
    public var outcome: Outcome?
    /// While the message waits: what holds the agent's prompt for it, as
    /// Toastty last found it (`TaskRecord.recordMessagePromptHold`). `nil`
    /// before Toastty first looked, and once the message leaves the queue.
    /// Optional so records saved before it existed still load.
    public var promptWait: TaskPromptWait?

    public struct Outcome: Codable, Equatable, Sendable {
        public enum Kind: String, Codable, Sendable {
            /// Typed and submitted at an open prompt.
            case sent
            /// Typed, but the terminal did not confirm the Return key. It
            /// is not typed again: a second copy would land in the same
            /// prompt.
            case sentUnconfirmed
            /// Never typed: the task finished first.
            case dropped
        }

        public var kind: Kind
        public var at: Date
        /// The agent session it was typed into.
        public var sessionID: String?
        /// Why it was dropped.
        public var reason: String?

        public init(kind: Kind, at: Date, sessionID: String? = nil, reason: String? = nil) {
            self.kind = kind
            self.at = at
            self.sessionID = sessionID
            self.reason = reason
        }
    }

    public init(
        id: UUID = UUID(), text: String, from: String, queuedAt: Date, steer: Bool = false, outcome: Outcome? = nil,
        fromChild: Bool = false
    ) {
        self.id = id
        self.text = text
        self.from = from
        self.queuedAt = queuedAt
        self.steer = steer ? true : nil
        self.outcome = outcome
        self.fromChild = fromChild ? true : nil
    }

    public var isWaiting: Bool { outcome == nil }
    public var isSteer: Bool { steer == true }

    /// The message after it left the queue, without its text.
    public func settled(_ outcome: Outcome) -> TaskQueuedMessage {
        var settled = self
        settled.text = ""
        settled.outcome = outcome
        settled.promptWait = nil
        return settled
    }
}

extension TaskRecord {
    /// The most messages that can wait for a task's agent at one time.
    public static let maximumWaitingMessages = 10

    /// The messages that wait for the agent's next open prompt, oldest
    /// first.
    public var waitingMessages: [TaskQueuedMessage] {
        (queuedMessages ?? []).filter(\.isWaiting)
    }

    /// The waiting message that Toastty types next: the oldest from a
    /// `task send` without `--queue`, which go first, else the oldest.
    public var nextWaitingMessage: TaskQueuedMessage? {
        let waiting = waitingMessages
        return waiting.first(where: \.isSteer) ?? waiting.first
    }

    /// Records what holds the agent's prompt for the waiting messages:
    /// `hold` for `nextMessageID`, the message that Toastty types next, and
    /// `otherMessage` for each message behind it. `typedAt` goes with
    /// `possibleDraft`: when the typing that holds the prompt began. Later
    /// keys in the same turn, after `turnStartedAt`, do not move it, so that
    /// typing at the prompt does not save the record again and again.
    /// Changes nothing, and returns `false`, when that message is no longer
    /// next or nothing changed.
    @discardableResult
    public mutating func recordMessagePromptHold(
        _ hold: TaskPromptHold, typedAt: Date?, turnStartedAt: Date? = nil, nextMessageID: UUID
    ) -> Bool {
        guard let messages = queuedMessages, nextWaitingMessage?.id == nextMessageID else { return false }
        let updated = messages.map { message in
            guard message.isWaiting else { return message }
            var held = message
            if message.id == nextMessageID {
                // A draft from before the latest turn started was sent with it.
                let draftSince = message.promptWait.flatMap { wait in
                    wait.hold == .possibleDraft ? wait.typedAt : nil
                }.flatMap { $0 > (turnStartedAt ?? .distantPast) ? $0 : nil }
                held.promptWait = TaskPromptWait(
                    since: message.queuedAt, hold: hold, typedAt: hold == .possibleDraft ? draftSince ?? typedAt : nil
                )
            } else {
                held.promptWait = TaskPromptWait(since: message.queuedAt, hold: .otherMessage)
            }
            return held
        }
        guard updated != messages else { return false }
        queuedMessages = updated
        return true
    }

    /// Drops the waiting messages that `matching` picks, with the reason,
    /// and keeps them as dropped for their senders to read.
    public mutating func dropWaitingMessages(
        reason: String, at: Date, matching: (TaskQueuedMessage) -> Bool = { _ in true }
    ) {
        queuedMessages = queuedMessages?.map { message in
            message.isWaiting && matching(message) ? message.settled(.init(kind: .dropped, at: at, reason: reason)) : message
        }
    }

    /// Keeps every waiting message. Of the messages that left the queue,
    /// drops the oldest beyond `keep` and any older than `maximumAge`, as
    /// `pruneFiredWatches` does for watches.
    public mutating func pruneSettledMessages(now: Date, keep: Int = 20, maximumAge: TimeInterval = 24 * 3600) {
        guard let all = queuedMessages else { return }
        let settledNewestFirst = all.compactMap { message -> (UUID, Date)? in
            message.outcome.map { (message.id, $0.at) }
        }.sorted { $0.1 > $1.1 }
        var drop = Set<UUID>()
        for (rank, entry) in settledNewestFirst.enumerated()
        where rank >= keep || now.timeIntervalSince(entry.1) > maximumAge {
            drop.insert(entry.0)
        }
        let kept = all.filter { drop.contains($0.id) == false }
        queuedMessages = kept.isEmpty ? nil : kept
    }
}
