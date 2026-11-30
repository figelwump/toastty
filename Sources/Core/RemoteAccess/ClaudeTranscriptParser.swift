import RemoteProtocol
import Foundation
import CryptoKit

/// Pure line-oriented parser from a Claude Code transcript JSONL file to
/// normalized `ProviderTranscriptObservation`s, against the same event schema
/// and fidelity contract as the Codex parser.
///
/// Sourcing decisions (from auditing real transcripts):
/// - A "real" user turn is a `user` record that is not `isMeta`,
///   `isCompactSummary`, or `isSidechain`, and whose structured `origin.kind` is not
///   `task-notification`, with content that is a string or an array of
///   text/image blocks. `tool_result` blocks arriving as `user` records are
///   tool completions, not user turns. Missing or malformed `origin` values
///   preserve the normal user-record behavior.
/// - Mid-turn user input comes from `attachment` records whose attachment is
///   a `queued_command` with `commandMode: prompt` and `origin.kind: human`,
///   or with no origin in a process that a host drives (`isUserInput`).
///   Queue bookkeeping, peer replies, and task notifications are not input.
/// - Assistant turns come from `assistant` records' `text` blocks; `tool_use`
///   blocks become tool starts, `thinking` blocks are dropped.
/// - Tool completion state comes from the matching `tool_result`'s `is_error`.
/// - `isSidechain` records belong to subagent sidechains and are not part of
///   the root transcript (full subagent transcripts are out of contract).
/// - Records the projection does not need (`system`, `queue-operation`,
///   `file-history-*`, `bridge-session`, titles, mode markers) are skipped.
///
/// Unlike Codex, a Claude transcript carries no authoritative "the composer is
/// open" record — that arrives out-of-band through Claude Code hooks. This
/// parser therefore never emits `turnEnded(.completed)`, so Claude
/// conversations remain read-only until a hook-based prompt signal exists.
/// Malformed lines are counted and skipped; they never throw.
public struct ClaudeTranscriptParser: Sendable {
    public private(set) var malformedLineCount: Int = 0
    private var currentTurnID: String?
    private var sawSessionIdentity = false
    private var occurrenceCounters: [String: Int] = [:]

    public init() {}

    public mutating func parseLine(_ line: String) -> [ProviderTranscriptObservation] {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty == false else { return [] }
        guard let data = trimmed.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              object["type"] is String else {
            malformedLineCount += 1
            return []
        }
        return parseRecord(object)
    }

    /// Parses one `user` or `assistant` message that a Claude process wrote
    /// to its standard output in stream-json mode. Such a message carries
    /// the `uuid`, `timestamp` and `message` of the transcript file's record
    /// for it, so its observations have the same fingerprints as the
    /// file's, and a projection that reads both keeps one copy.
    ///
    /// The stream names some facts differently from the file. A message of
    /// a subagent has `parent_tool_use_id` in place of `isSidechain`. A
    /// message that Claude made itself, such as a compaction summary, has
    /// `isSynthetic`. A message that the host sent comes back with
    /// `isReplay` and without the file's `promptSource`.
    public mutating func parseStreamMessage(
        _ message: [String: Any],
        receivedAt: Date
    ) -> [ProviderTranscriptObservation] {
        guard let recordType = message["type"] as? String,
              recordType == "user" || recordType == "assistant" else { return [] }
        var record = message
        if record["timestamp"] == nil {
            record["timestamp"] = receivedAt.formatted(Self.fractionalSecondsStyle)
        }
        if record["sessionId"] == nil, let sessionID = message["session_id"] {
            record["sessionId"] = sessionID
        }
        if Self.nonEmptyString(message["parent_tool_use_id"]) != nil {
            record["isSidechain"] = true
        }
        if message["isSynthetic"] as? Bool == true {
            record["isCompactSummary"] = true
        }
        if message["isReplay"] as? Bool == true, record["promptSource"] == nil {
            record["promptSource"] = "sdk"
        }
        return parseRecord(record)
    }

    /// The time of a stream message's `timestamp` value, or `nil` when it
    /// has none.
    static func streamTimestamp(_ value: Any?) -> Date? {
        parseTimestamp(value)
    }

    private mutating func parseRecord(_ object: [String: Any]) -> [ProviderTranscriptObservation] {
        guard let recordType = object["type"] as? String else { return [] }

        // Records without a timestamp (mode markers, titles, bridge-session)
        // are structural and never carry transcript content we ingest.
        guard let timestamp = Self.parseTimestamp(object["timestamp"]) else {
            switch recordType {
            case "user", "assistant":
                malformedLineCount += 1
            default:
                break
            }
            return []
        }

        // Subagent sidechain records are not part of the root transcript.
        if object["isSidechain"] as? Bool == true {
            return []
        }

        var observations: [ProviderTranscriptObservation] = []
        observations.append(contentsOf: sessionIdentityObservation(object, timestamp: timestamp))

        // Compaction summaries are internal context, not new user input.
        // Keep session identity discovery, but do not replace the current turn
        // or emit a user message that would close an idle conversation's prompt.
        if recordType == "user", object["isCompactSummary"] as? Bool == true {
            return observations
        }

        if let promptID = Self.nonEmptyString(object["promptId"]) {
            currentTurnID = promptID
        }

        switch recordType {
        case "user":
            observations.append(contentsOf: parseUserRecord(object, timestamp: timestamp))
        case "assistant":
            observations.append(contentsOf: parseAssistantRecord(object, timestamp: timestamp))
        case "attachment":
            observations.append(contentsOf: parseQueuedCommand(object, timestamp: timestamp))
        default:
            break
        }
        return observations
    }

    public static func parseContents(_ contents: String) -> (observations: [ProviderTranscriptObservation], malformedLineCount: Int) {
        var parser = ClaudeTranscriptParser()
        var observations: [ProviderTranscriptObservation] = []
        contents.enumerateLines { line, _ in
            observations.append(contentsOf: parser.parseLine(line))
        }
        return (observations, parser.malformedLineCount)
    }

    /// Claude logs a background completion as a provider notice, including
    /// when it is folded into a running turn. It is not user input.
    public static func completedBackgroundTaskIDs(
        in contents: String, nativeSessionID: UUID, since startedAt: Date, pendingIDs: Set<String>
    ) -> Set<String> {
        var completed: Set<String> = []
        for line in contents.split(separator: "\n").reversed() {
            guard line.contains("task-notification"),
                  let record = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                  record["isSidechain"] as? Bool != true,
                  (record["sessionId"] as? String).flatMap(UUID.init(uuidString:)) == nativeSessionID,
                  let timestamp = parseTimestamp(record["timestamp"]), timestamp >= startedAt,
                  let content = backgroundNotice(in: record) else { continue }
            let notice = content.trimmingCharacters(in: .whitespacesAndNewlines)
            guard notice.hasPrefix("<task-notification>"), notice.hasSuffix("</task-notification>") else { continue }
            // The summary may contain command output. Read IDs and statuses
            // only from the provider's fields before that free text.
            let fields = notice[..<(notice.range(of: "<summary>")?.lowerBound ?? notice.endIndex)]
            guard let id = field("task-id", in: fields), pendingIDs.contains(id),
                  let status = field("status", in: fields),
                  ["completed", "failed", "stopped", "killed"].contains(status) else { continue }
            completed.insert(id)
            if completed == pendingIDs { break }
        }
        return completed
    }
}

private extension ClaudeTranscriptParser {
    static func backgroundNotice(in record: [String: Any]) -> String? {
        switch record["type"] as? String {
        case "user":
            guard record["promptSource"] as? String == "system",
                  (record["origin"] as? [String: Any])?["kind"] as? String == "task-notification" else { return nil }
            return (record["message"] as? [String: Any])?["content"] as? String
        case "attachment":
            guard let attachment = record["attachment"] as? [String: Any],
                  attachment["type"] as? String == "queued_command",
                  attachment["commandMode"] as? String == "task-notification",
                  attachment["origin"] == nil
                    || (attachment["origin"] as? [String: Any])?["kind"] as? String == "task-notification" else { return nil }
            return attachment["prompt"] as? String
        default:
            return nil
        }
    }

    static func field(_ name: String, in fields: Substring) -> String? {
        guard let start = fields.range(of: "<\(name)>")?.upperBound,
              let end = fields[start...].range(of: "</\(name)>")?.lowerBound else { return nil }
        return String(fields[start..<end])
    }

    mutating func parseQueuedCommand(_ object: [String: Any], timestamp: Date) -> [ProviderTranscriptObservation] {
        guard let attachment = object["attachment"] as? [String: Any],
              attachment["type"] as? String == "queued_command",
              attachment["commandMode"] as? String == "prompt",
              Self.isUserInput(queuedCommand: attachment, record: object),
              let text = Self.nonEmptyString(attachment["prompt"]) else { return [] }
        // Claude logs an absorbed command here instead of as a user record.
        // Its source identity survives transcript replay; attachment UUIDs
        // describe the wrapper rather than the submitted command.
        let commandID = Self.nonEmptyString(attachment["source_uuid"])
            ?? Self.nonEmptyString(attachment["delivery_id"])
            ?? Self.nonEmptyString(object["uuid"])
        var observation = userMessageObservation(text: text, recordUUID: commandID, timestamp: timestamp)
        observation.isMidTurnInput = true
        return [observation]
    }

    /// A person's message has `origin.kind: human`. A message that a host
    /// wrote to a Claude process in stream-json mode has no origin; its
    /// record says that the process is such a one (`entrypoint: sdk-cli`).
    static func isUserInput(queuedCommand attachment: [String: Any], record: [String: Any]) -> Bool {
        if let origin = attachment["origin"] as? [String: Any] {
            return origin["kind"] as? String == "human"
        }
        return attachment["origin"] == nil && record["entrypoint"] as? String == "sdk-cli"
    }

    mutating func sessionIdentityObservation(_ object: [String: Any], timestamp: Date) -> [ProviderTranscriptObservation] {
        guard sawSessionIdentity == false,
              let sessionID = Self.nonEmptyString(object["sessionId"]) else {
            return []
        }
        sawSessionIdentity = true
        return [ProviderTranscriptObservation(
            timestamp: timestamp,
            providerIdentity: sessionID,
            fingerprint: fingerprintWithOccurrence("session:\(sessionID)"),
            payload: .providerSessionObserved(providerSessionID: sessionID)
        )]
    }

    mutating func parseUserRecord(_ object: [String: Any], timestamp: Date) -> [ProviderTranscriptObservation] {
        if object["isMeta"] as? Bool == true {
            return []
        }
        if let origin = object["origin"] as? [String: Any],
           origin["kind"] as? String == "task-notification" {
            return []
        }
        guard let message = object["message"] as? [String: Any] else {
            malformedLineCount += 1
            return []
        }
        let recordUUID = Self.nonEmptyString(object["uuid"])
        // Claude writes its interrupt record itself; a typed or pasted prompt
        // carries where it came from, even when its text matches the marker.
        let isProviderRecord = object["origin"] == nil && object["promptSource"] == nil

        // String content is always a real user turn.
        if let text = Self.nonEmptyString(message["content"]) {
            if isProviderRecord, Self.interruptMarkers.contains(text) {
                return [interruptObservation(recordUUID: recordUUID, timestamp: timestamp)]
            }
            return [userMessageObservation(text: text, recordUUID: recordUUID, timestamp: timestamp)]
        }

        guard let blocks = message["content"] as? [[String: Any]] else {
            return []
        }

        var observations: [ProviderTranscriptObservation] = []
        var userText: [String] = []
        for block in blocks {
            switch block["type"] as? String {
            case "tool_result":
                observations.append(contentsOf: toolResultObservation(block, timestamp: timestamp))
            case "text":
                if let text = Self.nonEmptyString(block["text"]) {
                    userText.append(text)
                }
            default:
                break
            }
        }
        if isProviderRecord, userText.count == 1, Self.interruptMarkers.contains(userText[0]) {
            observations.append(interruptObservation(recordUUID: recordUUID, timestamp: timestamp))
        } else if userText.isEmpty == false {
            observations.append(userMessageObservation(
                text: userText.joined(separator: "\n"),
                recordUUID: recordUUID,
                timestamp: timestamp
            ))
        }
        return observations
    }

    /// Claude writes one of these as a user record when Esc, or "No" in a
    /// permission prompt, stops a turn. No hook reports that stop, so the
    /// record is the turn's end, not something the user typed.
    static let interruptMarkers: Set<String> = [
        "[Request interrupted by user]",
        "[Request interrupted by user for tool use]",
    ]

    mutating func interruptObservation(recordUUID: String?, timestamp: Date) -> ProviderTranscriptObservation {
        ProviderTranscriptObservation(
            timestamp: timestamp,
            turnID: currentTurnID,
            providerIdentity: recordUUID,
            fingerprint: recordUUID.map { "interrupt:\($0)" } ?? fingerprintWithOccurrence("interrupt:\(currentTurnID ?? "")"),
            payload: .turnEnded(turnID: currentTurnID, reason: .aborted)
        )
    }

    mutating func userMessageObservation(text rawText: String, recordUUID: String?, timestamp: Date) -> ProviderTranscriptObservation {
        let text = Self.unwrappingPastedContent(rawText)
        let fingerprint = recordUUID.map { "user:\($0)" }
            ?? fingerprintWithOccurrence("user:\(Self.contentHash(text)):\(currentTurnID ?? "")")
        // A user turn closes the prompt; the projector treats userMessage as an
        // authoritative prompt-closed signal.
        return ProviderTranscriptObservation(
            timestamp: timestamp,
            turnID: currentTurnID,
            providerIdentity: recordUUID,
            fingerprint: fingerprint,
            payload: .transcript(.userMessage(ConversationUserMessagePayload(text: text)))
        )
    }

    mutating func toolResultObservation(_ block: [String: Any], timestamp: Date) -> [ProviderTranscriptObservation] {
        guard let callID = Self.nonEmptyString(block["tool_use_id"]) else { return [] }
        let isError = block["is_error"] as? Bool ?? false
        let detail = Self.truncated(Self.toolResultText(block["content"]).split(separator: "\n").first.map(String.init) ?? "", limit: 120)
        return [ProviderTranscriptObservation(
            timestamp: timestamp,
            turnID: currentTurnID,
            providerIdentity: callID,
            fingerprint: "call_out:\(callID)",
            payload: .transcript(.toolFinished(ConversationToolFinishedPayload(
                callID: callID,
                outcome: isError ? .failed : .succeeded,
                detail: detail
            )))
        )]
    }

    mutating func parseAssistantRecord(_ object: [String: Any], timestamp: Date) -> [ProviderTranscriptObservation] {
        guard let message = object["message"] as? [String: Any] else {
            return []
        }
        let stopReason = Self.nonEmptyString(message["stop_reason"])
        let phase: ConversationAssistantMessagePhase = stopReason == "end_turn" ? .final : .commentary
        let recordUUID = Self.nonEmptyString(object["uuid"])

        var observations: [ProviderTranscriptObservation] = []
        let profile = RemoteSessionExecutionProfile(modelIdentifier: message["model"] as? String)
        // Claude's local API-error messages use a synthetic model marker;
        // they do not report a new provider model for the conversation.
        if !profile.isEmpty, profile.modelIdentifier != "<synthetic>", object["isApiErrorMessage"] as? Bool != true {
            observations.append(ProviderTranscriptObservation(
                timestamp: timestamp,
                turnID: currentTurnID,
                providerIdentity: recordUUID,
                fingerprint: recordUUID.map { "execution_profile:\($0)" }
                    ?? fingerprintWithOccurrence("execution_profile:\(profile.modelIdentifier ?? "")"),
                payload: .executionProfileReported(profile)
            ))
        }
        guard let blocks = message["content"] as? [[String: Any]] else { return observations }
        var textIndex = 0
        for block in blocks {
            switch block["type"] as? String {
            case "text":
                guard let text = Self.nonEmptyString(block["text"]) else { continue }
                let fingerprint = recordUUID.map { "assistant:\($0):\(textIndex)" }
                    ?? fingerprintWithOccurrence("assistant:\(Self.contentHash(text))")
                textIndex += 1
                observations.append(ProviderTranscriptObservation(
                    timestamp: timestamp,
                    turnID: currentTurnID,
                    providerIdentity: recordUUID,
                    fingerprint: fingerprint,
                    payload: .transcript(.assistantMessage(
                        ConversationAssistantMessagePayload(text: text, phase: phase)
                    ))
                ))

            case "tool_use":
                guard let callID = Self.nonEmptyString(block["id"]),
                      let name = Self.nonEmptyString(block["name"]) else {
                    continue
                }
                observations.append(ProviderTranscriptObservation(
                    timestamp: timestamp,
                    turnID: currentTurnID,
                    providerIdentity: callID,
                    fingerprint: "call:\(callID)",
                    payload: .transcript(.toolStarted(ConversationToolStartedPayload(
                        callID: callID,
                        toolName: name,
                        detail: Self.toolInputPreview(name: name, input: block["input"])
                    )))
                ))

            default:
                // thinking, redacted_thinking, etc. are out of contract.
                break
            }
        }
        return observations
    }

    mutating func fingerprintWithOccurrence(_ base: String) -> String {
        let occurrence = occurrenceCounters[base, default: 0]
        occurrenceCounters[base] = occurrence + 1
        return occurrence == 0 ? base : "\(base):\(occurrence)"
    }

    static func parseTimestamp(_ value: Any?) -> Date? {
        guard let string = value as? String else { return nil }
        if let date = try? Date(string, strategy: fractionalSecondsStyle) {
            return date
        }
        return try? Date(string, strategy: wholeSecondsStyle)
    }

    static let fractionalSecondsStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    static let wholeSecondsStyle = Date.ISO8601FormatStyle()

    static func nonEmptyString(_ value: Any?) -> String? {
        guard let string = value as? String else { return nil }
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Claude Code records a long paste as
    /// `<pasted_content id="X">\n…\n</pasted_content id="X">`, with the
    /// pasted text unchanged inside. Remote sends arrive as bracketed pastes,
    /// so the user turn must carry the text that was pasted: send
    /// confirmation compares it exactly, and the transcript shows it.
    static func unwrappingPastedContent(_ text: String) -> String {
        guard text.contains("<pasted_content id=\"") else { return text }
        let range = NSRange(text.startIndex..., in: text)
        let unwrapped = pastedContentPattern.stringByReplacingMatches(
            in: text,
            range: range,
            withTemplate: "$2"
        )
        return unwrapped.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // Only a complete block on its own lines unwraps: the closing tag repeats
    // the opening id, and tags quoted inside a sentence stay literal.
    static let pastedContentPattern = try! NSRegularExpression(
        pattern: #"^<pasted_content id="([^"\n]+)">\n(.*?)\n</pasted_content id="\1">$"#,
        options: [.dotMatchesLineSeparators, .anchorsMatchLines]
    )

    static func toolResultText(_ value: Any?) -> String {
        if let string = value as? String {
            return string
        }
        if let blocks = value as? [[String: Any]] {
            return blocks
                .filter { ($0["type"] as? String) == "text" }
                .compactMap { $0["text"] as? String }
                .joined(separator: "\n")
        }
        return ""
    }

    static func toolInputPreview(name: String, input: Any?) -> String? {
        guard let input = input as? [String: Any] else { return nil }
        // Prefer the most human-meaningful field per tool.
        let candidateKeys = ["command", "file_path", "path", "pattern", "description", "url", "query"]
        for key in candidateKeys {
            if let value = nonEmptyString(input[key]) {
                return truncated(value, limit: 120)
            }
        }
        return nil
    }

    static func truncated(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        return String(text.prefix(limit)) + "…"
    }

    static func contentHash(_ text: String) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}
