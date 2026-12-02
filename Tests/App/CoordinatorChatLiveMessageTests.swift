import Combine
import ConversationUI
import CoreState
import Foundation
import RemoteProtocol
import Testing
@testable import ToasttyApp

/// The coordinator's answer in the chat while a direct session's agent
/// writes it (`CoordinatorChatModel.liveMessage`). The agent is the test:
/// it writes the lines that Claude Code 2.1.332 wrote with
/// `--include-partial-messages`, and the real `ClaudeStreamSession`, the
/// real conversation and the real chat model read them.
@Suite(.serialized)
struct CoordinatorChatLiveMessageTests {
    @MainActor
    @Test func aCodexItemGoesFromLiveTextToItsCompletedRow() async throws {
        let live = try await LiveChat(provider: .codex)
        defer { live.fixture.tearDown() }
        let chat = live.fixture.chat

        live.agent.agentWrites(#"{"method":"turn/started","params":{"threadId":"thread-direct","turn":{"id":"turn-1"}}}"#)
        live.agent.agentWrites(#"{"method":"item/started","params":{"threadId":"thread-direct","turnId":"turn-1","item":{"type":"agentMessage","id":"msg_1","text":"","phase":"final_answer"}}}"#)
        live.agent.agentWrites(#"{"method":"item/agentMessage/delta","params":{"threadId":"thread-direct","turnId":"turn-1","itemId":"msg_1","delta":"The sky"}}"#)
        #expect(chat.showsLiveMessage)
        #expect(chat.liveMessage.text == "The sky")
        #expect(live.answerRows("The sky is blue.") == 0)

        live.agent.agentWrites(#"{"method":"item/completed","params":{"threadId":"thread-direct","turnId":"turn-1","item":{"type":"agentMessage","id":"msg_1","text":"The sky is blue.","phase":"final_answer"}}}"#)
        var sawRow = false
        for _ in 0 ..< 2_000 where !sawRow {
            let rows = live.answerRows("The sky is blue.")
            #expect(rows + (chat.showsLiveMessage ? 1 : 0) == 1)
            sawRow = rows == 1
            await Task.yield()
        }
        #expect(sawRow)
        #expect(!chat.showsLiveMessage)
    }

    @MainActor
    @Test func theAnswersTextShowsWhileClaudeWritesItAndItsRowTakesItsPlace() async throws {
        let live = try await LiveChat()
        defer { live.fixture.tearDown() }
        let chat = live.fixture.chat

        live.agent.agentWrites(Self.systemInit)
        #expect(chat.showsLiveMessage == false)
        live.agent.agentWrites(Self.textBlockStart(index: 0))
        // The first piece shows at once.
        live.agent.agentWrites(Self.textDelta("The sky ", index: 0))
        #expect(chat.showsLiveMessage)
        #expect(chat.liveMessage.text == "The sky")
        live.agent.agentWrites(Self.textDelta("is **blue**.", index: 0))
        try await live.fixture.waitUntil("the whole text") { chat.liveMessage.text == "The sky is **blue**." }

        // Claude Code writes the text as a message. The conversation gets
        // it at the turn's end; until then the chat shows the live text.
        live.agent.agentWrites(Self.assistantText("The sky is **blue**.", uuid: "a-1", messageID: "msg_1"))
        #expect(chat.showsLiveMessage)
        #expect(live.answerRows("The sky is **blue**.") == 0)

        // The turn's end gives the row. At every moment between two passes
        // of the main thread the chat shows the text once: live or as its
        // row, never both and never neither.
        live.agent.agentWrites(Self.result)
        var sawRow = false
        for _ in 0 ..< 2_000 where sawRow == false {
            let rows = live.answerRows("The sky is **blue**.")
            #expect(rows + (chat.showsLiveMessage ? 1 : 0) == 1, "rows \(rows), live \(chat.showsLiveMessage)")
            sawRow = rows == 1
            await Task.yield()
        }
        #expect(sawRow)
        #expect(chat.showsLiveMessage == false)
        #expect(chat.liveMessage.text.isEmpty)
        // The row is the answer, not a note of the turn's work.
        #expect(live.phase(of: "The sky is **blue**.") == .final)
    }

    @MainActor
    @Test func textBeforeAToolCallLeavesTheChatAsANoteAndTheNextTextIsANewOne() async throws {
        let live = try await LiveChat()
        defer { live.fixture.tearDown() }
        let chat = live.fixture.chat

        live.agent.agentWrites(Self.systemInit)
        live.agent.agentWrites(Self.textBlockStart(index: 0))
        live.agent.agentWrites(Self.textDelta("I will list the files.", index: 0))
        live.agent.agentWrites(Self.assistantText("I will list the files.", uuid: "a-1", messageID: "msg_1"))
        #expect(chat.liveMessage.text == "I will list the files.")

        // The tool call makes the text a note. Its row is in the turn's
        // folded work, and the live text goes in the same pass.
        live.agent.agentWrites(Self.assistantToolUse(callID: "toolu_1", uuid: "a-2", messageID: "msg_1"))
        var sawRow = false
        for _ in 0 ..< 2_000 where sawRow == false {
            let rows = live.answerRows("I will list the files.")
            #expect(rows + (chat.showsLiveMessage ? 1 : 0) == 1, "rows \(rows), live \(chat.showsLiveMessage)")
            sawRow = rows == 1
            await Task.yield()
        }
        #expect(sawRow)
        #expect(live.phase(of: "I will list the files.") == .commentary)
        #expect(chat.showsLiveMessage == false)

        // The answer after the tool call shows as a new text.
        live.agent.agentWrites(Self.toolResult(callID: "toolu_1", uuid: "u-2"))
        live.agent.agentWrites(Self.textBlockStart(index: 0))
        live.agent.agentWrites(Self.textDelta("Two files.", index: 0))
        #expect(chat.showsLiveMessage)
        #expect(chat.liveMessage.text == "Two files.")
    }

    @MainActor
    @Test func aFastStreamDrawsTheTextAFewTimesEachSecond() async throws {
        let live = try await LiveChat()
        defer { live.fixture.tearDown() }
        let chat = live.fixture.chat
        var draws = 0
        let observer = chat.liveMessage.$text.dropFirst().sink { _ in draws += 1 }
        defer { observer.cancel() }
        var transcriptChanges = 0
        let presentationObserver = chat.$presentation.dropFirst().sink { _ in transcriptChanges += 1 }
        defer { presentationObserver.cancel() }

        live.agent.agentWrites(Self.systemInit)
        // The turn's start reaches the chat.
        try await Task.sleep(for: .milliseconds(300))
        transcriptChanges = 0
        live.agent.agentWrites(Self.textBlockStart(index: 0))
        // Claude Code wrote 32 pieces in 3 ms in the probe. Here: 600
        // pieces in bursts of 20, about 0.6 s in all.
        let started = ContinuousClock.now
        var text = ""
        for piece in 0 ..< 600 {
            let word = "word\(piece) "
            text += word
            live.agent.agentWrites(Self.textDelta(word, index: 0))
            if piece % 20 == 19 { try await Task.sleep(for: .milliseconds(20)) }
        }
        let elapsed = ContinuousClock.now - started
        let drawsWhileStreaming = draws
        let interval = RemoteConversationLiveText.updateInterval(textBytes: 0)
        // One draw at the start, then at most one for each interval.
        #expect(drawsWhileStreaming <= Int(elapsed / interval) + 2, "\(drawsWhileStreaming) draws in \(elapsed)")
        #expect(drawsWhileStreaming >= 2)
        // The last pieces are drawn too, after the interval.
        try await live.fixture.waitUntil("the whole text") {
            chat.liveMessage.text == text.trimmingCharacters(in: .whitespaces)
        }
        // The pieces changed nothing else of the chat: its rows and their
        // layout are worked through for a new row, not for a piece.
        #expect(transcriptChanges == 0)
        #expect(chat.showsLiveMessage)
    }

    @MainActor
    @Test func theTextGoesWhenTheSessionHasNoneAndWhenTheChatDoesNotShow() async throws {
        let live = try await LiveChat()
        defer { live.fixture.tearDown() }
        let chat = live.fixture.chat
        let panelID = live.fixture.panelID

        live.agent.agentWrites(Self.systemInit)
        live.agent.agentWrites(Self.textDelta("Half a sen", index: 0))
        #expect(chat.liveMessage.text == "Half a sen")

        // A chat that is not on screen draws nothing, and shows the text
        // that the agent writes then when it comes back.
        chat.hide(panelID: panelID)
        #expect(chat.showsLiveMessage == false)
        live.agent.agentWrites(Self.textDelta("tence and more", index: 0))
        #expect(chat.liveMessage.text.isEmpty)
        chat.show(panelID: panelID)
        #expect(chat.liveMessage.text == "Half a sentence and more")

        // Another panel's session does not change this chat's text.
        chat.noteDirectSessionPartialText(nil, panelID: UUID())
        #expect(chat.showsLiveMessage)

        // The process ended, or the session stopped: the session reports
        // no text, and the text goes at once.
        chat.noteDirectSessionPartialText(nil, panelID: panelID)
        #expect(chat.showsLiveMessage == false)
        #expect(chat.liveMessage.text.isEmpty)

        // The turn ended with no message for the text.
        live.agent.agentWrites(Self.textDelta("Again half", index: 0))
        #expect(chat.showsLiveMessage)
        live.agent.agentWrites(Self.result)
        #expect(chat.showsLiveMessage == false)
    }

    @MainActor
    @Test func aTextWhoseRowDoesNotComeStopsShowing() async throws {
        let live = try await LiveChat()
        defer { live.fixture.tearDown() }
        let chat = live.fixture.chat

        // The session gave the text to the conversation, and no row came:
        // the conversation left that session.
        let lost = ClaudeStreamSession.PartialText.ID(session: "gone", serial: 1)
        chat.noteDirectSessionPartialText(
            .init(provider: .claude, id: lost, text: "Lost answer", transcriptFingerprints: ["no-such-observation"]),
            panelID: live.fixture.panelID
        )
        #expect(chat.liveMessage.text == "Lost answer")
        // The session ends right after. The text still waits for its row,
        // which would be on its way.
        chat.noteDirectSessionPartialText(nil, panelID: live.fixture.panelID)
        #expect(chat.showsLiveMessage)
        try await Task.sleep(for: ToasttyLiveMessagePresenter.rowWaitTime + .milliseconds(400))
        #expect(chat.showsLiveMessage == false)
        // More of the same text does not bring it back.
        chat.noteDirectSessionPartialText(
            .init(provider: .claude, id: lost, text: "Lost answer", transcriptFingerprints: ["no-such-observation"]),
            panelID: live.fixture.panelID
        )
        #expect(chat.showsLiveMessage == false)

        // The next process of the conversation counts its texts from 1
        // again. Its first text is a new one.
        chat.noteDirectSessionPartialText(
            .init(provider: .claude, id: .init(session: "next", serial: 1), text: "New answer", transcriptFingerprints: []),
            panelID: live.fixture.panelID
        )
        #expect(chat.liveMessage.text == "New answer")
    }

    @Test func theLiveTextEndsBeforeABlockOfOffers() {
        let offers = "```toastty-offers\n{\"offers\":[{\"id\":\"a\"}]}\n```"
        #expect(ToasttyLiveMessage.shownText(of: "Two tasks are ready.\n\n" + offers + "\n\nMore.") == "Two tasks are ready.")
        // The block's first line while Claude writes it.
        #expect(ToasttyLiveMessage.shownText(of: "Two tasks are ready.\n\n``") == "Two tasks are ready.")
        #expect(ToasttyLiveMessage.shownText(of: "Two tasks are ready.\n\n```toastty-of") == "Two tasks are ready.")
        // Another language that starts with the same letters is an ordinary
        // code block. It waits only until its first line says so.
        #expect(ToasttyLiveMessage.shownText(of: "An example:\n\n```toastty-offers") == "An example:")
        #expect(ToasttyLiveMessage.shownText(of: "An example:\n\n```toastty-offers-example\n{}\n```\n\nMore.")
            == "An example:\n\n```toastty-offers-example\n{}\n```\n\nMore.")
        // The coordinator's cards follow the same rule, and the first block
        // of either kind ends the text.
        let cards = "```toastty-cards\n{\"cards\":[{\"id\":\"a\"}]}\n```"
        #expect(ToasttyLiveMessage.shownText(of: "Ready for your review.\n\n" + cards) == "Ready for your review.")
        #expect(ToasttyLiveMessage.shownText(of: "Ready.\n\n```toastty-ca") == "Ready.")
        #expect(ToasttyLiveMessage.shownText(of: "Ready.\n\n" + cards + "\n\nAnd offers:\n\n" + offers) == "Ready.")
        #expect(ToasttyLiveMessage.shownText(of: "Offers.\n\n" + offers + "\n\nReady.\n\n" + cards) == "Offers.")
        #expect(ToasttyLiveMessage.shownText(of: "An example:\n\n```toastty-cards-example\n{}\n```\n\nMore.")
            == "An example:\n\n```toastty-cards-example\n{}\n```\n\nMore.")
        // Any other code block shows as Claude writes it.
        #expect(ToasttyLiveMessage.shownText(of: "Run:\n\n```bash\nls") == "Run:\n\n```bash\nls")
        #expect(ToasttyLiveMessage.shownText(of: "Use `ls` here") == "Use `ls` here")
        #expect(ToasttyLiveMessage.shownText(of: " \n") == "")
    }

    // MARK: - Fixture

    /// A chat on screen whose coordinator is a direct session with the test
    /// as its agent.
    @MainActor
    private struct LiveChat {
        let fixture: CoordinatorChatFixture
        let agent: DirectSessionStandIn

        init(provider: AgentKind = .claude) async throws {
            let fixture = try CoordinatorChatFixture(agent: provider)
            self.fixture = fixture
            fixture.chat.show(panelID: fixture.panelID)
            try await fixture.waitUntil("the open prompt") { fixture.controller.promptIsOpenForTesting }
            let conversations = fixture.conversations
            conversations.sessionRuntimeStore.markDirectSession(sessionID: conversations.sessionID)
            agent = DirectSessionStandIn(
                panelID: fixture.panelID, sessionID: conversations.sessionID, service: conversations.service,
                codex: provider == .codex
            )
            agent.onPartialTextChange = { [weak chat = fixture.chat, panelID = fixture.panelID] partial in
                chat?.noteDirectSessionPartialText(partial, panelID: panelID)
            }
            conversations.service.attachDirectSession(agent)
        }

        /// How many of the chat's rows are the agent's message `text`.
        func answerRows(_ text: String) -> Int {
            fixture.chat.presentation.rows.filter { row in
                if case .assistantMessage(text, _) = row.content { return true }
                return false
            }.count
        }

        func phase(of text: String) -> ConversationAssistantMessagePhase? {
            fixture.chat.presentation.rows.lazy.compactMap { row -> ConversationAssistantMessagePhase? in
                if case .assistantMessage(text, let phase) = row.content { return phase }
                return nil
            }.first
        }
    }

    private static let systemInit = #"{"type":"system","subtype":"init","session_id":"native-direct","apiKeySource":"none"}"#
    private static let result = #"{"type":"result","subtype":"success","is_error":false,"stop_reason":"end_turn"}"#

    private static func streamEvent(_ event: String) -> String {
        #"{"type":"stream_event","event":\#(event),"session_id":"native-direct","parent_tool_use_id":null,"uuid":"e-1"}"#
    }

    private static func textBlockStart(index: Int) -> String {
        streamEvent(#"{"type":"content_block_start","index":\#(index),"content_block":{"type":"text","text":""}}"#)
    }

    private static func textDelta(_ text: String, index: Int) -> String {
        streamEvent(#"{"type":"content_block_delta","index":\#(index),"delta":{"type":"text_delta","text":"\#(text)"}}"#)
    }

    private static func assistantText(_ text: String, uuid: String, messageID: String) -> String {
        #"{"type":"assistant","uuid":"\#(uuid)","session_id":"native-direct","parent_tool_use_id":null,"message":{"id":"\#(messageID)","stop_reason":null,"content":[{"type":"text","text":"\#(text)"}]}}"#
    }

    private static func assistantToolUse(callID: String, uuid: String, messageID: String) -> String {
        #"{"type":"assistant","uuid":"\#(uuid)","session_id":"native-direct","parent_tool_use_id":null,"message":{"id":"\#(messageID)","stop_reason":null,"content":[{"type":"tool_use","id":"\#(callID)","name":"Bash","input":{"command":"ls"}}]}}"#
    }

    // The records have no time of their own, so the session gives them the
    // time of their arrival: a record from before its start is history.
    private static func toolResult(callID: String, uuid: String) -> String {
        #"{"type":"user","uuid":"\#(uuid)","session_id":"native-direct","parent_tool_use_id":null,"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"\#(callID)","content":"ok"}]}}"#
    }

}
