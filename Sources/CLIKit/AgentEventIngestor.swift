import Foundation

enum AgentEventIngestor {
    static func commands(
        for source: AgentEventSource,
        sessionID: String,
        panelID: UUID?,
        payload: Data
    ) throws -> [CLICommand] {
        switch source {
        case .claudeHooks:
            try ClaudeHookEventParser.parse(
                sessionID: sessionID,
                panelID: panelID,
                payload: payload
            )
        case .codexHooks:
            try CodexHookEventParser.parse(
                sessionID: sessionID,
                panelID: panelID,
                payload: payload
            )
        case .codexNotify:
            try CodexNotifyEventParser.parse(
                sessionID: sessionID,
                panelID: panelID,
                payload: payload
            )
        case .cursorHooks:
            try CursorHookEventParser.parse(
                sessionID: sessionID,
                panelID: panelID,
                payload: payload
            )
        case .grokHooks:
            try GrokHookEventParser.parse(
                sessionID: sessionID,
                panelID: panelID,
                payload: payload
            )
        case .antigravityHooks, .antigravityTitle:
            try AntigravityTaskEventParser.parse(
                sessionID: sessionID, panelID: panelID, payload: payload, isTitleCommand: source == .antigravityTitle
            )
        case .mimocodePlugin, .opencodePlugin:
            try OpenCodeFamilyEventParser.parse(
                source: source,
                sessionID: sessionID,
                panelID: panelID,
                payload: payload
            )
        case .piExtension:
            try PiExtensionEventParser.parse(
                sessionID: sessionID,
                panelID: panelID,
                payload: payload
            )
        }
    }
}
