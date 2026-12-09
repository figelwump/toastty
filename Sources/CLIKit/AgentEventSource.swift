import Foundation

enum AgentEventSource: String, Equatable {
    case claudeHooks = "claude-hooks"
    case codexHooks = "codex-hooks"
    case codexNotify = "codex-notify"
    case cursorHooks = "cursor-hooks"
    case grokHooks = "grok-hooks"
    case antigravityHooks = "antigravity-hooks"
    case antigravityTitle = "antigravity-title"
    case mimocodePlugin = "mimocode-plugin"
    case opencodePlugin = "opencode-plugin"
    case piExtension = "pi-extension"
}
