import Foundation
import RemoteProtocol
import Testing
@testable import CoreState

/// The text of Claude's answer while Claude writes it
/// (`ClaudeStreamSession.PartialText`). The lines have the shape and the
/// order that Claude Code 2.1.332 wrote with `--include-partial-messages`:
/// each text block's `assistant` message comes just before the block's
/// stop event, and a stop writes the text so far as a message.
extension ClaudeStreamSessionTests {
    @Test func theAnswersTextGrowsWithEachPieceAndItsRowTakesItsPlaceAtTheTurnsEnd() throws {
        var session = Self.readySession()
        var projector = Self.projector()
        Self.ingest(session.receive(line: Self.systemInit(), at: Self.start), into: &projector)
        #expect(session.partialText == nil)

        // The pieces are no part of the conversation: they give no output.
        var streamOutputs = session.receive(line: Self.streamEvent(#"{"type":"message_start","message":{"id":"msg_1"}}"#), at: Self.start)
        streamOutputs += session.receive(line: Self.blockStart(index: 0, type: "text"), at: Self.start)
        streamOutputs += session.receive(line: Self.textDelta("The sky ", index: 0), at: Self.start)
        #expect(session.partialText == .init(provider: .claude, id: .init(session: "test", serial: 1), text: "The sky ", transcriptFingerprints: []))
        let revision = session.partialTextRevision
        streamOutputs += session.receive(line: Self.textDelta("is blue.", index: 0), at: Self.start)
        #expect(session.partialText?.text == "The sky is blue.")
        #expect(session.partialTextRevision > revision)
        #expect(streamOutputs.isEmpty)

        // Claude Code writes the block as a message. The session holds it
        // until it knows the text's place in the turn, so the text is in no
        // transcript yet and still shows.
        let held = session.receive(
            line: Self.assistantText("The sky is blue.", uuid: "a-1", messageID: "msg_1"), at: Self.start
        )
        #expect(Self.transcript(held).isEmpty)
        _ = session.receive(line: Self.streamEvent(#"{"type":"content_block_stop","index":0}"#), at: Self.start)
        _ = session.receive(line: Self.streamEvent(#"{"type":"message_stop"}"#), at: Self.start)
        #expect(session.partialText?.isInTranscript == false)

        // The turn's end gives the text to the conversation. The partial
        // text names that observation, and stays for the view that shows
        // it until the row is there.
        let ended = session.receive(line: Self.result(answering: []), at: Self.start)
        let rows = Self.transcript(ended)
        #expect(rows.count == 1)
        guard case .transcript(.assistantMessage(let payload))? = rows.first?.payload else {
            Issue.record("Expected the answer's row, got \(rows)")
            return
        }
        #expect(payload.text == "The sky is blue.")
        #expect(payload.phase == .final)
        #expect(session.partialText == .init(provider: .claude, id: .init(session: "test", serial: 1), text: "The sky is blue.", transcriptFingerprints: rows.map(\.fingerprint)
        ))
        // The conversation's event has the fingerprint in its ID.
        Self.ingest(ended, into: &projector)
        let eventIDs = projector.events.map(\.eventID)
        let fingerprint = try #require(rows.first).fingerprint
        #expect(eventIDs.contains(ConversationProjector.eventID(provider: .claude, fingerprint: fingerprint)))
    }

    @Test func textBeforeAToolCallBecomesANoteAndTheNextTextIsANewOne() throws {
        var session = Self.readySession()
        _ = session.receive(line: Self.systemInit(), at: Self.start)
        _ = session.receive(line: Self.blockStart(index: 0, type: "text"), at: Self.start)
        _ = session.receive(line: Self.textDelta("I will list the files.", index: 0), at: Self.start)
        _ = session.receive(
            line: Self.assistantText("I will list the files.", uuid: "a-1", messageID: "msg_1"), at: Self.start
        )
        // The tool's input streams. It is no text of the answer.
        _ = session.receive(line: Self.blockStart(index: 1, type: "tool_use"), at: Self.start)
        _ = session.receive(
            line: Self.streamEvent(
                #"{"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{\"command\""}}"#
            ),
            at: Self.start
        )
        #expect(session.partialText == .init(provider: .claude, id: .init(session: "test", serial: 1), text: "I will list the files.", transcriptFingerprints: []))

        let toolCall = session.receive(
            line: Self.assistantToolUse(callID: "toolu_1", uuid: "a-2", messageID: "msg_1"), at: Self.start
        )
        let note = try #require(Self.transcript(toolCall).first)
        guard case .transcript(.assistantMessage(let payload)) = note.payload else {
            Issue.record("Expected the note's row first, got \(Self.transcript(toolCall))")
            return
        }
        #expect(payload.phase == .commentary)
        #expect(session.partialText?.transcriptFingerprints == [note.fingerprint])

        // The answer after the tool call: a new text with a new number.
        _ = session.receive(line: Self.toolResult(callID: "toolu_1", uuid: "u-2"), at: Self.start)
        _ = session.receive(line: Self.streamEvent(#"{"type":"message_start","message":{"id":"msg_2"}}"#), at: Self.start)
        #expect(session.partialText?.id.serial == 1)
        _ = session.receive(line: Self.blockStart(index: 0, type: "thinking"), at: Self.start)
        _ = session.receive(
            line: Self.streamEvent(
                #"{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"hm"}}"#
            ),
            at: Self.start
        )
        #expect(session.partialText?.id.serial == 1)
        _ = session.receive(line: Self.blockStart(index: 1, type: "text"), at: Self.start)
        _ = session.receive(line: Self.textDelta("Two files.", index: 1), at: Self.start)
        #expect(session.partialText == .init(provider: .claude, id: .init(session: "test", serial: 2), text: "Two files.", transcriptFingerprints: []))
    }

    @Test func aStopKeepsTheTextSoFarAsANoteOfTheStoppedTurn() throws {
        var session = Self.readySession()
        _ = session.receive(line: Self.systemInit(), at: Self.start)
        _ = session.receive(line: Self.blockStart(index: 0, type: "text"), at: Self.start)
        _ = session.receive(line: Self.textDelta("Once upon a time", index: 0), at: Self.start)
        let interrupt = session.interruptLine()
        #expect(interrupt != nil)

        // Claude Code writes the text so far as a message, then its own
        // marker of the interrupt, then the turn's end.
        _ = session.receive(line: Self.assistantText("Once upon a time", uuid: "a-1", messageID: "msg_1"), at: Self.start)
        let marker = session.receive(line: Self.user("[Request interrupted by user]", uuid: "u-2"), at: Self.start)
        let note = try #require(Self.transcript(marker).first)
        guard case .transcript(.assistantMessage(let payload)) = note.payload else {
            Issue.record("Expected the text's row first, got \(Self.transcript(marker))")
            return
        }
        #expect(payload.text == "Once upon a time")
        #expect(payload.phase == .commentary)
        _ = session.receive(line: Self.result(subtype: "error_during_execution", answering: []), at: Self.start)
        #expect(session.partialText == .init(provider: .claude, id: .init(session: "test", serial: 1), text: "Once upon a time", transcriptFingerprints: [note.fingerprint]
        ))
    }

    @Test func textThatClaudeCodeWroteAsNoMessageGoesWithItsTurnOrItsRequest() {
        // The turn ends with no message for the text.
        var session = Self.readySession()
        _ = session.receive(line: Self.systemInit(), at: Self.start)
        _ = session.receive(line: Self.textDelta("Half a sen", index: 0), at: Self.start)
        _ = session.receive(line: Self.result(subtype: "error_during_execution", answering: []), at: Self.start)
        #expect(session.partialText == nil)

        // A request failed while its text streamed, and Claude Code makes
        // it again: the second answer does not go on after the first.
        _ = session.receive(line: Self.systemInit(), at: Self.start)
        _ = session.receive(line: Self.streamEvent(#"{"type":"message_start","message":{"id":"msg_1"}}"#), at: Self.start)
        _ = session.receive(line: Self.textDelta("First try", index: 0), at: Self.start)
        _ = session.receive(line: Self.streamEvent(#"{"type":"message_start","message":{"id":"msg_2"}}"#), at: Self.start)
        #expect(session.partialText == nil)
        _ = session.receive(line: Self.blockStart(index: 0, type: "text"), at: Self.start)
        _ = session.receive(line: Self.textDelta("Second try", index: 0), at: Self.start)
        #expect(session.partialText?.text == "Second try")

        // The session fails: no text is left for a view.
        _ = session.receive(line: Self.systemInit(apiKeySource: "ANTHROPIC_API_KEY"), at: Self.start)
        #expect(session.partialText == nil)
    }

    @Test func aSecondTextBlockOfTheSameAnswerIsANewParagraph() {
        var session = Self.readySession()
        _ = session.receive(line: Self.systemInit(), at: Self.start)
        _ = session.receive(line: Self.blockStart(index: 0, type: "text"), at: Self.start)
        _ = session.receive(line: Self.textDelta("One.", index: 0), at: Self.start)
        _ = session.receive(line: Self.assistantText("One.", uuid: "a-1", messageID: "msg_1"), at: Self.start)
        _ = session.receive(line: Self.blockStart(index: 1, type: "text"), at: Self.start)
        _ = session.receive(line: Self.textDelta("Two.", index: 1), at: Self.start)
        #expect(session.partialText?.text == "One.\n\nTwo.")
        #expect(session.partialText?.id.serial == 1)
    }

    @Test func aSubagentsTextIsNotTheAnswer() {
        var session = Self.readySession()
        _ = session.receive(line: Self.systemInit(), at: Self.start)
        _ = session.receive(
            line: #"{"type":"stream_event","parent_tool_use_id":"toolu_agent","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"A subagent writes."}}}"#,
            at: Self.start
        )
        #expect(session.partialText == nil)
        #expect(session.partialTextRevision == 0)
    }

    // MARK: - Lines

    /// One event of the Messages API's stream, as Claude Code wraps it.
    static func streamEvent(_ event: String) -> String {
        #"{"type":"stream_event","event":\#(event),"session_id":"native-1","parent_tool_use_id":null,"uuid":"e-1","api_message_id":"msg_1"}"#
    }

    static func blockStart(index: Int, type: String) -> String {
        let block = type == "text" ? #"{"type":"text","text":""}"# : #"{"type":"\#(type)"}"#
        return streamEvent(#"{"type":"content_block_start","index":\#(index),"content_block":\#(block)}"#)
    }

    static func textDelta(_ text: String, index: Int) -> String {
        streamEvent(#"{"type":"content_block_delta","index":\#(index),"delta":{"type":"text_delta","text":"\#(text)"}}"#)
    }
}
