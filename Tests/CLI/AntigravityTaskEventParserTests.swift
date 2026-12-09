import CoreState
import Foundation
import Testing
@testable import ToasttyCLIKit

struct AntigravityTaskEventParserTests {
    private let conversationID = "6C034D27-CCFD-441C-A65D-B35149CD2379"

    @Test
    func reportsOnlyExecutionLoopEventsAndStripsNativeContent() throws {
        var event: [String: Any] = [
            "conversationId": conversationID,
            "transcriptPath": "/tmp/agy/transcript.jsonl",
            "cwd": "/tmp/worktree",
            "lastUserInput": "private prompt",
            "error": "private provider error",
            "toolCall": ["name": "run_command", "args": ["CommandLine": "private command"]],
        ]
        for intermediate in ["PostInvocation", "PreToolUse", "PostToolUse"] {
            event["hookEventName"] = intermediate
            #expect(try envelopes(event, source: .antigravityHooks).isEmpty)
        }
        event["hookEventName"] = "Stop"
        for (reason, expected) in [("NO_TOOL_CALL", "stopped"), ("USER_CANCELED", "cancelled"), ("ERROR", "failed")] {
            event["terminationReason"] = reason
            let envelope = try #require(envelopes(event, source: .antigravityHooks).first)
            #expect(envelope.eventType == "session.antigravity_task_event")
            #expect(envelope.payload == [
                "kind": .string(expected), "conversationID": .string(conversationID.lowercased()),
                "transcriptPath": .string("/tmp/agy/transcript.jsonl"), "cwd": .string("/tmp/worktree"),
            ])
        }
    }

    @Test
    func reportsAnActualConfirmationAndOmitsTheAccountAndQuota() throws {
        var event: [String: Any] = [
            "conversation_id": conversationID, "cwd": "/tmp/worktree", "agent_state": "tool_use",
            "transcript_path": "/tmp/antigravity/transcript.jsonl",
            "email": "private@example.invalid", "plan_tier": "Pro", "quota": ["anything": 0],
        ]
        var envelope = try #require(envelopes(event, source: .antigravityTitle).first)
        #expect(envelope.payload.string("kind") == "approvalCleared")
        event["tool_confirmation_pending"] = true
        envelope = try #require(envelopes(event, source: .antigravityTitle).first)
        #expect(envelope.payload == [
            "kind": .string("approval"), "conversationID": .string(conversationID.lowercased()), "cwd": .string("/tmp/worktree"),
        ])
        event["tool_confirmation_pending"] = nil
        event["agent_state"] = "idle"
        event["task_count"] = 1
        #expect(try envelopes(event, source: .antigravityTitle).isEmpty)
    }

    private func envelopes(_ event: [String: Any], source: AgentEventSource) throws -> [AutomationEventEnvelope] {
        try AgentEventIngestor.commands(
            for: source, sessionID: "managed", panelID: nil, payload: JSONSerialization.data(withJSONObject: event)
        ).map { $0.makeEventEnvelope() }
    }
}
