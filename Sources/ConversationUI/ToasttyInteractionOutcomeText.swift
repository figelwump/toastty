import Foundation
import RemoteProtocol
import SwiftUI

/// The words of the line that an answered card shows: the answer that the
/// agent took, and where it was given. Every text of that line is here, so
/// the Mac and the iPhone say the same.
public enum ToasttyInteractionOutcomeText {
    /// A permission request's decision, from the option that Claude got:
    /// "Allowed once", "Denied", or "Always allowed: Bash(git push:*)".
    /// `label` is the option's label as the host wrote it.
    public static func decision(optionID: String, label: String) -> String {
        switch ClaudeDecisionKind(optionID: optionID) {
        case .allowOnce:
            return "Allowed once"
        case .deny:
            return "Denied"
        case .alwaysAllow:
            // The host writes a rule's option as "Always allow <rule>". An
            // option with other words, such as a mode change, keeps them.
            let prefix = "Always allow "
            guard label.hasPrefix(prefix), label.count > prefix.count else { return label }
            return "Always allowed: \(label.dropFirst(prefix.count))"
        }
    }

    /// Where the answer was given, as the reader's device names it: "on
    /// this Mac", "on the Mac", "on this iPhone", or "on <device name>".
    /// `nil` when the resolution does not say, or says it in a way that
    /// this app does not know.
    public static func place(
        of answerer: RemoteInteractionAnswerer?,
        reader: ToasttyAnsweringDevice,
        readerDeviceID: UUID?
    ) -> String? {
        guard let answerer else { return nil }
        switch answerer.kind {
        case RemoteInteractionAnswerer.macKind:
            return reader == .mac ? "on this Mac" : "on the Mac"
        case RemoteInteractionAnswerer.deviceKind:
            if reader == .phone, answerer.isDevice(readerDeviceID) { return "on this iPhone" }
            let name = answerer.deviceName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return name.isEmpty ? "on another device" : "on \(name)"
        default:
            return nil
        }
    }

    /// The whole line: the answer, then the place when it is known.
    public static func line(_ answer: String, place: String?) -> String {
        place.map { "\(answer) · \($0)" } ?? answer
    }

    /// A question's answer that the agent took: "Codex accepted".
    public static func accepted(by agent: AgentKind) -> String {
        guard let name = agentName(agent) else { return "The agent accepted" }
        return "\(name) accepted"
    }

    /// A question's answer that this device sent, while the agent has not
    /// taken it: "Answer sent · waiting for Codex".
    public static func answerSent(waitingFor agent: AgentKind) -> String {
        "Answer sent · waiting for \(agentName(agent) ?? "the agent")"
    }

    /// A permission decision that this device sent, while the agent has not
    /// taken it: "Sent · Allow once · waiting for Codex". `label` is the
    /// option's label, `nil` when this device does not know it.
    public static func decisionSent(_ label: String?, waitingFor agent: AgentKind) -> String {
        "Sent · \(label ?? "decision") · waiting for \(agentName(agent) ?? "the agent")"
    }

    /// The agent of the conversation, as a card names it. `nil` for an
    /// agent that this app has no name for: the card then says "the agent".
    static func agentName(_ agent: AgentKind) -> String? {
        switch agent {
        case .claude: "Claude"
        case .codex: "Codex"
        default: nil
        }
    }
}

private struct ToasttyReaderDeviceIDKey: EnvironmentKey {
    static let defaultValue: UUID? = nil
}

extension EnvironmentValues {
    /// This device's ID among the Mac's paired devices. The iPhone sets it,
    /// so that a card can tell an answer from this iPhone from one that
    /// another paired device gave. `nil` on the Mac.
    public var toasttyReaderDeviceID: UUID? {
        get { self[ToasttyReaderDeviceIDKey.self] }
        set { self[ToasttyReaderDeviceIDKey.self] = newValue }
    }
}
