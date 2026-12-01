import Foundation
import RemoteProtocol

/// What a quit or a crash left of a direct session's turn: the messages
/// that the session's process got and whose turn had not ended
/// (`CoordinatorWorkspaceRecord.DirectSession.messagesInTurn`), read
/// against the agent's transcript file.
///
/// The file is what the resumed conversation knows. A message whose record
/// is in it was taken: its turn was cut off, and the reply may be missing
/// or partial.
///
/// A message whose record is not in Claude's file never reached the
/// conversation, whatever the process read before it ended: Claude Code
/// writes the record under the ID that Toastty gave the message's line.
/// Codex's file is read for the message's client ID, in a record whose
/// shape Codex does not promise. A message that is not found there counts
/// as unknown, so nothing says that Codex does not have it.
enum DirectTurnRecovery {
    typealias Message = CoordinatorWorkspaceRecord.UnfinishedMessage

    struct Outcome: Equatable {
        /// In the transcript: their turn was cut off. In the order sent.
        var taken: [Message] = []
        /// Not in the transcript: the conversation does not have them.
        var notTaken: [Message] = []
        /// The transcript could not be read, so nobody knows.
        var unknown: [Message] = []
    }

    static func resolve(_ messages: [Message], transcriptPath: String, agent: AgentKind) -> Outcome {
        guard messages.isEmpty == false else { return Outcome() }
        guard let data = FileManager.default.contents(atPath: transcriptPath) else {
            return Outcome(unknown: messages)
        }
        var outcome = Outcome()
        if agent == .codex {
            let taken = takenCodexClientIDs(in: data, among: Set(messages.map(\.id)))
            for message in messages {
                if taken.contains(message.id) {
                    outcome.taken.append(message)
                } else {
                    outcome.unknown.append(message)
                }
            }
            return outcome
        }
        let taken = takenMessageIDs(in: data, among: Set(messages.map(\.messageID)))
        for message in messages {
            if taken.contains(message.messageID) {
                outcome.taken.append(message)
            } else {
                outcome.notTaken.append(message)
            }
        }
        return outcome
    }

    /// The IDs among `ids` that a user record of the transcript has as its
    /// `uuid`. Claude writes one JSON object per line. A line that a kill
    /// cut short does not parse and counts as no record.
    static func takenMessageIDs(in transcript: Data, among ids: Set<String>) -> Set<String> {
        guard ids.isEmpty == false else { return [] }
        let needles = ids.map { Data($0.utf8) }
        var found: Set<String> = []
        for slice in transcript.split(separator: UInt8(ascii: "\n")) {
            let line = Data(slice)
            // A long conversation has many lines: only one that names an ID
            // is parsed.
            guard needles.contains(where: { line.range(of: $0) != nil }),
                  let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  object["type"] as? String == "user",
                  let uuid = object["uuid"] as? String,
                  ids.contains(uuid) else { continue }
            found.insert(uuid)
        }
        return found
    }

    /// The IDs among `ids` that a user message of Codex's conversation file
    /// has as its client ID. Codex writes one JSON object per line, and
    /// records a message that it took as an event with the item
    /// `{"type":"UserMessage","client_id":…}` (Codex 0.167.0 and 0.172.0).
    /// The client ID is the one that `CodexAppServerSession` sent with the
    /// message, which is the sender's ID.
    static func takenCodexClientIDs(in transcript: Data, among ids: Set<String>) -> Set<String> {
        guard ids.isEmpty == false else { return [] }
        let needles = ids.map { Data($0.utf8) }
        var found: Set<String> = []
        for slice in transcript.split(separator: UInt8(ascii: "\n")) {
            let line = Data(slice)
            guard needles.contains(where: { line.range(of: $0) != nil }),
                  let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let item = (object["payload"] as? [String: Any])?["item"] as? [String: Any],
                  item["type"] as? String == "UserMessage",
                  let clientID = item["client_id"] as? String,
                  ids.contains(clientID) else { continue }
            found.insert(clientID)
        }
        return found
    }
}
