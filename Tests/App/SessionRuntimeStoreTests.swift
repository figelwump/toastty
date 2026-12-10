import Combine
import CoreState
import Foundation
import RemoteProtocol
import Testing
@testable import ToasttyApp

@MainActor
struct SessionRuntimeStoreTests {
    /// The store keeps each workspace's statuses between reads. The
    /// registry publishes before it changes, so a reader that the publisher
    /// calls reads the old statuses; the next read must give the new ones.
    /// A resume grace period ends with no change of the registry at all.
    @Test func workspaceStatusesFollowTheRegistryAndTheResumeGracePeriod() {
        let store = SessionRuntimeStore(sendSessionStatusNotification: { _, _, _, _, _ in })
        let workspaceID = UUID()
        let start = Date(timeIntervalSince1970: 1_786_000_000)
        store.startSession(
            sessionID: "agent", agent: .claude, panelID: UUID(),
            windowID: UUID(), workspaceID: workspaceID, codexStatusTrackingSource: .externallyReported,
            cwd: "/repo", repoRoot: "/repo", at: start
        )
        func kind(after seconds: TimeInterval) -> SessionStatusKind? {
            store.workspaceStatuses(for: workspaceID, at: start.addingTimeInterval(seconds)).first?.status.kind
        }
        var readByPublisher: [SessionStatusKind?] = []
        var time: TimeInterval = 0
        let subscription = store.$sessionRegistry.dropFirst().sink { _ in readByPublisher.append(kind(after: time)) }
        defer { subscription.cancel() }

        time = 1
        store.updateStatus(sessionID: "agent", status: SessionStatus(kind: .working, summary: "Working"), at: start.addingTimeInterval(1))
        #expect(readByPublisher == [nil])
        #expect(kind(after: 1) == .working)
        let working = store.workspaceStatusGeneration(at: start.addingTimeInterval(1))
        #expect(store.workspaceStatusGeneration(at: start.addingTimeInterval(1.5)) == working)

        time = 2
        store.updateStatus(sessionID: "agent", status: SessionStatus(kind: .ready, summary: "Ready"), at: start.addingTimeInterval(2))
        #expect(readByPublisher == [nil, .working])
        #expect(kind(after: 2) == .ready)
        #expect(store.workspaceStatusGeneration(at: start.addingTimeInterval(2)) != working)

        // A background activity that finishes after the turn starts a
        // resume grace period: the row shows working until it ends.
        time = 3
        _ = store.updateBackgroundActivity(
            sessionID: "agent",
            activity: SessionBackgroundActivity(
                id: "helper", kind: .subagent,
                startedAt: start.addingTimeInterval(3), lastUpdatedAt: start.addingTimeInterval(3)
            ),
            at: start.addingTimeInterval(3)
        )
        time = 4
        _ = store.finishBackgroundActivity(sessionID: "agent", activityID: "helper", at: start.addingTimeInterval(4))
        let graceEnd = 4 + SessionRegistry.resumeProjectionGraceInterval
        #expect(kind(after: 5) == .working)
        let resuming = store.workspaceStatusGeneration(at: start.addingTimeInterval(5))
        #expect(kind(after: graceEnd - 0.001) == .working)
        #expect(store.workspaceStatusGeneration(at: start.addingTimeInterval(graceEnd - 0.001)) == resuming)
        #expect(kind(after: graceEnd) == .ready)
        #expect(store.workspaceStatusGeneration(at: start.addingTimeInterval(graceEnd)) != resuming)
    }

    /// Claude Code's idle reminder reports Ready a minute after any turn.
    /// After a turn that an API error ended, the session keeps the failure
    /// until the next turn; the next turn's own end reads as usual.
    @Test func claudeIdleReminderDoesNotHideAFailedTurn() {
        let store = SessionRuntimeStore(sendSessionStatusNotification: { _, _, _, _, _ in })
        let sessionID = "sess-failed-turn"
        let date = Date(timeIntervalSince1970: 1_786_000_000)
        store.startSession(
            sessionID: sessionID, agent: .claude, panelID: UUID(),
            windowID: UUID(), workspaceID: UUID(), codexStatusTrackingSource: .externallyReported,
            cwd: "/repo", repoRoot: "/repo", at: date
        )
        func report(_ kind: SessionStatusKind, _ summary: String, _ detail: String, after seconds: TimeInterval) {
            store.updateStatus(
                sessionID: sessionID,
                status: SessionStatus(kind: kind, summary: summary, detail: detail),
                at: date.addingTimeInterval(seconds)
            )
        }
        var status: SessionStatus? { store.sessionRegistry.activeSession(sessionID: sessionID)?.status }

        report(.working, "Working", "Responding to your prompt", after: 1)
        report(.error, "Error", "API Error: Rate limit reached", after: 2)
        report(.ready, "Ready", "Claude is waiting for your input", after: 62)
        #expect(status == SessionStatus(kind: .error, summary: "Error", detail: "API Error: Rate limit reached"))
        #expect(store.sessionRegistry.activeSession(sessionID: sessionID)?.lastTurnEndedAt == date.addingTimeInterval(2))

        report(.working, "Working", "Responding to your prompt", after: 70)
        report(.ready, "Ready", "Done", after: 75)
        #expect(status?.kind == .ready)
        #expect(status?.detail == "Done")
    }

    /// Providers save their generated title before the first turn ends.
    /// The row should update while the status remains working.
    @Test(arguments: [AgentKind.claude, .codex, .grok])
    func generatedNameAppearsDuringFirstTurn(agent: AgentKind) async throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("provider-name-first-turn-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let sessionID = "sess-first-turn"
        let nativeSessionID = UUID().uuidString.lowercased()
        let panelID = UUID()
        let date = Date(timeIntervalSince1970: 1_786_000_000)
        let transcript = directory.appendingPathComponent(agent == .grok ? "updates.jsonl" : "session.jsonl")
        let index = directory.appendingPathComponent("session_index.jsonl")
        let grokSummary = directory.appendingPathComponent("summary.json")
        try "".write(to: transcript, atomically: true, encoding: .utf8)
        try "".write(to: index, atomically: true, encoding: .utf8)
        let store = SessionRuntimeStore(
            providerSessionNameEnvironment: ["CODEX_HOME": directory.path],
            providerSessionNamePollIntervalNanoseconds: 20_000_000
        )
        store.startSession(
            sessionID: sessionID, agent: agent, panelID: panelID,
            windowID: UUID(), workspaceID: UUID(), codexStatusTrackingSource: .externallyReported, cwd: "/repo", repoRoot: "/repo", at: date
        )
        if agent == .grok {
            #expect(store.handleGrokHookEvent(
                sessionID: sessionID,
                event: GrokHookEvent(
                    kind: .userPromptSubmit, nativeSessionID: nativeSessionID,
                    promptID: UUID().uuidString, timestamp: date,
                    sessionFilePath: transcript.path, cwd: "/repo"
                ),
                at: date
            ) != nil)
        } else {
            #expect(store.confirmNativeSessionBinding(
                managedSessionID: sessionID,
                panelID: panelID,
                record: ManagedAgentResumeRecord(
                    agent: agent, nativeSessionID: nativeSessionID,
                    sessionFilePath: transcript.path, cwd: "/repo", capturedAt: date
                )
            ))
        }
        store.updateStatus(
            sessionID: sessionID,
            status: SessionStatus(kind: .working, summary: "Working"),
            at: date.addingTimeInterval(1)
        )
        // Let the initial status-triggered read finish before the provider
        // writes its title, so this exercises the retry during the turn.
        try await Task.sleep(nanoseconds: 30_000_000)
        #expect(store.sessionRegistry.sessionsByID[sessionID]?.providerSessionName == nil)

        let title = "First turn title"
        let line = if agent == .claude {
            #"{"type":"ai-title","aiTitle":"\#(title)","sessionId":"\#(nativeSessionID)"}"#
        } else if agent == .codex {
            #"{"id":"\#(nativeSessionID)","thread_name":"\#(title)"}"#
        } else {
            #"{"info":{"id":"\#(nativeSessionID)"},"generated_title":"\#(title)"}"#
        }
        try (line + "\n").write(
            to: agent == .claude ? transcript : (agent == .codex ? index : grokSummary),
            atomically: true,
            encoding: .utf8
        )
        try await waitForProviderSessionName(title, sessionID: sessionID, store: store)
        #expect(store.sessionRegistry.sessionsByID[sessionID]?.status?.kind == .working)
        if agent == .grok {
            let renamed = "Renamed Grok session"
            try (#"{"info":{"id":"\#(nativeSessionID)"},"generated_title":"\#(renamed)","title_is_manual":true}"#)
                .write(to: grokSummary, atomically: true, encoding: .utf8)
            store.updateStatus(
                sessionID: sessionID, status: SessionStatus(kind: .ready, summary: "Ready"),
                at: date.addingTimeInterval(2)
            )
            try await waitForProviderSessionName(renamed, sessionID: sessionID, store: store)
            // /clear changes identity before a new transcript path arrives.
            // The old title must disappear immediately, and a later accepted
            // root hook can establish the new title source.
            let nextNativeSessionID = UUID().uuidString.lowercased()
            let nextPromptID = UUID().uuidString.lowercased()
            #expect(store.handleGrokHookEvent(
                sessionID: sessionID,
                event: GrokHookEvent(
                    kind: .userPromptSubmit, nativeSessionID: nextNativeSessionID,
                    promptID: nextPromptID, timestamp: date.addingTimeInterval(3)
                ), at: date.addingTimeInterval(3)
            ) != nil)
            #expect(store.sessionRegistry.sessionsByID[sessionID]?.providerSessionName == nil)
            let nextDirectory = directory.appendingPathComponent("next")
            try FileManager.default.createDirectory(at: nextDirectory, withIntermediateDirectories: true)
            #expect(store.handleGrokHookEvent(
                sessionID: sessionID,
                event: GrokHookEvent(
                    kind: .preToolUse, nativeSessionID: nextNativeSessionID,
                    promptID: nextPromptID, timestamp: date.addingTimeInterval(4),
                    toolName: "read_file", toolUseID: "next-tool",
                    sessionFilePath: nextDirectory.appendingPathComponent("updates.jsonl").path
                ), at: date.addingTimeInterval(4)
            ) != nil)
            // The path arrives while the status remains Working. The title
            // is written later, so a single immediate read cannot find it.
            try await Task.sleep(nanoseconds: 30_000_000)
            try (#"{"info":{"id":"\#(nextNativeSessionID)"},"generated_title":"New conversation"}"#)
                .write(to: nextDirectory.appendingPathComponent("summary.json"), atomically: true, encoding: .utf8)
            try await waitForProviderSessionName("New conversation", sessionID: sessionID, store: store)
            #expect(store.handleGrokHookEvent(
                sessionID: sessionID,
                event: GrokHookEvent(
                    kind: .preToolUse, nativeSessionID: nextNativeSessionID,
                    timestamp: date.addingTimeInterval(5), toolName: "read_file", toolUseID: "invalid-path-tool",
                    sessionFilePath: "relative/updates.jsonl"
                ), at: date.addingTimeInterval(5)
            ) != nil)
            #expect(store.sessionRegistry.sessionsByID[sessionID]?.providerSessionName == "New conversation")
            #expect(store.handleGrokHookEvent(
                sessionID: sessionID,
                event: GrokHookEvent(
                    kind: .sessionEnd, nativeSessionID: nextNativeSessionID,
                    timestamp: date.addingTimeInterval(6)
                ), at: date.addingTimeInterval(6)
            ) != nil)
            #expect(store.sessionRegistry.sessionsByID[sessionID]?.providerSessionName == "New conversation")
        }
    }

    @Test
    func firstTurnNamePollingStopsOnRebindAndSessionStop() async throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("provider-name-poll-lifecycle-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SessionRuntimeStore(providerSessionNamePollIntervalNanoseconds: 20_000_000)
        let sessionID = "sess-poll-lifecycle"
        let panelID = UUID()
        let date = Date(timeIntervalSince1970: 1_786_000_000)

        func bind(_ nativeSessionID: String) throws -> URL {
            let transcript = directory.appendingPathComponent("\(nativeSessionID).jsonl")
            try "".write(to: transcript, atomically: true, encoding: .utf8)
            #expect(store.confirmNativeSessionBinding(
                managedSessionID: sessionID,
                panelID: panelID,
                record: ManagedAgentResumeRecord(
                    agent: .claude, nativeSessionID: nativeSessionID,
                    sessionFilePath: transcript.path, cwd: "/repo", capturedAt: date
                )
            ))
            return transcript
        }
        func writeTitle(_ title: String, for nativeSessionID: String, to transcript: URL) throws {
            try (#"{"type":"ai-title","aiTitle":"\#(title)","sessionId":"\#(nativeSessionID)"}"# + "\n")
                .write(to: transcript, atomically: true, encoding: .utf8)
        }

        store.startSession(
            sessionID: sessionID, agent: .claude, panelID: panelID,
            windowID: UUID(), workspaceID: UUID(), codexStatusTrackingSource: .externallyReported, cwd: "/repo", repoRoot: "/repo", at: date
        )
        let first = try bind("first")
        store.updateStatus(
            sessionID: sessionID,
            status: SessionStatus(kind: .working, summary: "Working"), at: date.addingTimeInterval(1)
        )
        let second = try bind("second")
        try writeTitle("Old conversation", for: "first", to: first)
        try writeTitle("New conversation", for: "second", to: second)
        try await waitForProviderSessionName("New conversation", sessionID: sessionID, store: store)

        let third = try bind("third")
        #expect(store.sessionRegistry.sessionsByID[sessionID]?.providerSessionName == nil)
        store.stopSession(sessionID: sessionID, at: date.addingTimeInterval(2))
        try writeTitle("After stop", for: "third", to: third)
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(store.sessionRegistry.sessionsByID[sessionID]?.providerSessionName == nil)
    }

    /// `/clear` rebinds a live panel to a new provider conversation while
    /// keeping the same managed session and the same `bindingID`, so the name
    /// read from the old transcript must not survive onto the new one.
    @Test
    func rebindingToANewConversationDropsTheNameReadFromTheOldOne() async throws {
        let store = SessionRuntimeStore()
        let panelID = UUID()
        let sessionID = "sess-claude-rebind"
        let date = Date(timeIntervalSince1970: 1_786_000_000)
        let directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("provider-name-rebind-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        func writeTranscript(nativeSessionID: String, title: String) throws -> String {
            let url = directory.appendingPathComponent("\(nativeSessionID).jsonl", isDirectory: false)
            let line = #"{"type":"ai-title","aiTitle":"\#(title)","sessionId":"\#(nativeSessionID)"}"#
            try (line + "\n").write(to: url, atomically: true, encoding: .utf8)
            return url.path
        }

        store.startSession(
            sessionID: sessionID,
            agent: .claude,
            panelID: panelID,
            windowID: UUID(),
            workspaceID: UUID(),
            codexStatusTrackingSource: .externallyReported,
            cwd: "/repo",
            repoRoot: "/repo",
            at: date
        )

        let firstPath = try writeTranscript(nativeSessionID: "native-first", title: "First conversation")
        #expect(store.confirmNativeSessionBinding(
            managedSessionID: sessionID,
            panelID: panelID,
            record: ManagedAgentResumeRecord(
                agent: .claude,
                nativeSessionID: "native-first",
                sessionFilePath: firstPath,
                cwd: "/repo",
                capturedAt: date
            )
        ))
        try await waitForProviderSessionName(
            "First conversation",
            sessionID: sessionID,
            store: store
        )

        // The rebind carries a different native session and transcript under
        // the same bindingID, which is exactly what the stale guard must catch.
        let secondPath = try writeTranscript(nativeSessionID: "native-second", title: "Second conversation")
        #expect(store.confirmNativeSessionBinding(
            managedSessionID: sessionID,
            panelID: panelID,
            record: ManagedAgentResumeRecord(
                agent: .claude,
                nativeSessionID: "native-second",
                sessionFilePath: secondPath,
                cwd: "/repo",
                capturedAt: date.addingTimeInterval(1)
            )
        ))
        try await waitForProviderSessionName(
            "Second conversation",
            sessionID: sessionID,
            store: store
        )
    }

    /// A rebind to a conversation the provider has not named yet must leave the
    /// row unnamed rather than keeping the previous conversation's name, even
    /// though a failed read deliberately preserves an existing name.
    @Test
    func rebindingToAnUnnamedConversationLeavesTheRowUnnamed() async throws {
        let store = SessionRuntimeStore()
        let panelID = UUID()
        let sessionID = "sess-claude-rebind-unnamed"
        let date = Date(timeIntervalSince1970: 1_786_000_000)
        let directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("provider-name-unnamed-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let namedPath = directory.appendingPathComponent("named.jsonl", isDirectory: false)
        try (#"{"type":"ai-title","aiTitle":"Named conversation","sessionId":"native-named"}"# + "\n")
            .write(to: namedPath, atomically: true, encoding: .utf8)
        let unnamedPath = directory.appendingPathComponent("unnamed.jsonl", isDirectory: false)
        try #"{"type":"user","message":"hello"}"#
            .appending("\n")
            .write(to: unnamedPath, atomically: true, encoding: .utf8)

        store.startSession(
            sessionID: sessionID,
            agent: .claude,
            panelID: panelID,
            windowID: UUID(),
            workspaceID: UUID(),
            codexStatusTrackingSource: .externallyReported,
            cwd: "/repo",
            repoRoot: "/repo",
            at: date
        )
        #expect(store.confirmNativeSessionBinding(
            managedSessionID: sessionID,
            panelID: panelID,
            record: ManagedAgentResumeRecord(
                agent: .claude,
                nativeSessionID: "native-named",
                sessionFilePath: namedPath.path,
                cwd: "/repo",
                capturedAt: date
            )
        ))
        try await waitForProviderSessionName("Named conversation", sessionID: sessionID, store: store)

        #expect(store.confirmNativeSessionBinding(
            managedSessionID: sessionID,
            panelID: panelID,
            record: ManagedAgentResumeRecord(
                agent: .claude,
                nativeSessionID: "native-unnamed",
                sessionFilePath: unnamedPath.path,
                cwd: "/repo",
                capturedAt: date.addingTimeInterval(1)
            )
        ))
        try await waitForProviderSessionName(nil, sessionID: sessionID, store: store)
    }

    /// Cursor writes the title shortly after the first prompt, so the row
    /// picks it up at the turn's end. When Cursor ends that chat and starts
    /// another under the same managed session, the new chat must not inherit
    /// the first one's name.
    @Test
    func cursorRowReadsTheChatTitleAndDropsItWhenClearStartsANewChat() async throws {
        let configDirectory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("provider-name-cursor-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: configDirectory) }
        let store = SessionRuntimeStore(
            providerSessionNameEnvironment: ["CURSOR_CONFIG_DIR": configDirectory.path]
        )
        let sessionID = "sess-cursor-name"
        let date = Date(timeIntervalSince1970: 1_786_000_000)
        let firstChatID = "3e07b331-74ec-4fdf-87c5-d2d099cb6df8"
        let secondChatID = "8d755ac8-c0bf-4508-8732-1adcc086ed70"

        func writeMetadata(conversationID: String, title: String?) throws {
            let chatDirectory = configDirectory
                .appendingPathComponent("chats/a6e29e34d16798e9b79c77d2f8197ecb", isDirectory: true)
                .appendingPathComponent(conversationID, isDirectory: true)
            try FileManager.default.createDirectory(at: chatDirectory, withIntermediateDirectories: true)
            let titleField = title.map { #","title":"\#($0)""# } ?? ""
            try #"{"schemaVersion":1,"hasConversation":true\#(titleField)}"#
                .write(
                    to: chatDirectory.appendingPathComponent("meta.json", isDirectory: false),
                    atomically: true,
                    encoding: .utf8
                )
        }
        func send(_ hookEventName: String, conversationID: String, generationID: String? = nil, status: SessionStatus?) {
            _ = store.handleCursorHookEvent(
                sessionID: sessionID,
                event: CursorHookEvent(
                    hookEventName: hookEventName,
                    conversationID: conversationID,
                    generationID: generationID,
                    status: status
                ),
                at: date
            )
        }
        func runTurn(conversationID: String, generationID: String, title: String) throws {
            send("beforeSubmitPrompt", conversationID: conversationID, generationID: generationID,
                 status: SessionStatus(kind: .working, summary: "Working"))
            try writeMetadata(conversationID: conversationID, title: title)
            send("stop", conversationID: conversationID, generationID: generationID,
                 status: SessionStatus(kind: .ready, summary: "Ready"))
        }

        store.startSession(
            sessionID: sessionID,
            agent: .cursor,
            panelID: UUID(),
            windowID: UUID(),
            workspaceID: UUID(),
            codexStatusTrackingSource: .externallyReported,
            cwd: "/repo",
            repoRoot: "/repo",
            at: date
        )
        try writeMetadata(conversationID: firstChatID, title: nil)
        send("sessionStart", conversationID: firstChatID, status: SessionStatus(kind: .idle, summary: "Waiting"))
        try runTurn(conversationID: firstChatID, generationID: "generation-1", title: "Blue Sky Explanation")
        try await waitForProviderSessionName("Blue Sky Explanation", sessionID: sessionID, store: store)

        send("sessionEnd", conversationID: firstChatID, status: nil)
        try writeMetadata(conversationID: secondChatID, title: nil)
        send("sessionStart", conversationID: secondChatID, status: SessionStatus(kind: .idle, summary: "Waiting"))
        try await waitForProviderSessionName(nil, sessionID: sessionID, store: store)

        try runTurn(conversationID: secondChatID, generationID: "generation-2", title: "Docs Start Page")
        try await waitForProviderSessionName("Docs Start Page", sessionID: sessionID, store: store)
    }

    /// opencode, MiMo Code and pi report their name through Toastty's plugin
    /// or extension. The name must belong to the conversation the session is
    /// bound to, and the untitled placeholder must not replace a real name.
    @Test
    func reportedProviderSessionNameAppliesOnlyToTheBoundConversation() {
        let store = SessionRuntimeStore()
        let panelID = UUID()
        let sessionID = "sess-opencode-name"
        let date = Date(timeIntervalSince1970: 1_786_000_000)
        func bind(_ nativeSessionID: String) -> Bool {
            store.confirmNativeSessionBinding(
                managedSessionID: sessionID,
                panelID: panelID,
                record: ManagedAgentResumeRecord(
                    agent: .opencode,
                    nativeSessionID: nativeSessionID,
                    sessionFilePath: "/runtime/managed-agent-resume/\(nativeSessionID).json",
                    cwd: "/repo",
                    capturedAt: date
                )
            )
        }
        func report(_ name: String, nativeSessionID: String = "ses_first", agent: AgentKind = .opencode) -> Bool {
            store.applyReportedProviderSessionName(
                sessionID: sessionID,
                agent: agent,
                nativeSessionID: nativeSessionID,
                name: name
            )
        }
        var providerSessionName: String? {
            store.sessionRegistry.sessionsByID[sessionID]?.providerSessionName
        }

        store.startSession(
            sessionID: sessionID,
            agent: .opencode,
            panelID: panelID,
            windowID: UUID(),
            workspaceID: UUID(),
            codexStatusTrackingSource: .externallyReported,
            cwd: "/repo",
            repoRoot: "/repo",
            at: date
        )
        #expect(report("Early name") == false, "No conversation is bound yet")

        #expect(bind("ses_first"))
        #expect(report("New session - 2026-09-18T05:08:03.123Z") == false)
        #expect(report("Other conversation", nativeSessionID: "ses_other") == false)
        #expect(report("Wrong agent", agent: .mimocode) == false)
        #expect(providerSessionName == nil)

        #expect(report("Build system explanation"))
        #expect(providerSessionName == "Build system explanation")
        #expect(report("New session - 2026-09-18T05:08:03.123Z") == false)
        #expect(providerSessionName == "Build system explanation")

        #expect(bind("ses_second"))
        #expect(providerSessionName == nil, "A rebind drops the previous conversation's name")
        #expect(report("Build system explanation") == false)
    }

    private func waitForProviderSessionName(
        _ expected: String?,
        sessionID: String,
        store: SessionRuntimeStore
    ) async throws {
        for _ in 0 ..< 100 {
            let current = store.sessionRegistry.sessionsByID[sessionID]?.providerSessionName
            if current == expected { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let current = store.sessionRegistry.sessionsByID[sessionID]?.providerSessionName
        Issue.record("providerSessionName settled on \(current ?? "nil"), expected \(expected ?? "nil")")
    }

    @Test
    func managedProviderConversationFeedRequiresConfirmedBindingAndDeduplicates() throws {
        let store = SessionRuntimeStore()
        let panelID = UUID()
        let sessionID = "sess-opencode-feed"
        let date = Date(timeIntervalSince1970: 1_786_000_000)
        let record = ManagedAgentResumeRecord(
            agent: .opencode,
            nativeSessionID: "native-opencode",
            sessionFilePath: "/tmp/opencode-marker.json",
            cwd: "/repo",
            capturedAt: date
        )
        store.startSession(
            sessionID: sessionID,
            agent: .opencode,
            panelID: panelID,
            windowID: UUID(),
            workspaceID: UUID(),
            codexStatusTrackingSource: .externallyReported,
            cwd: "/repo",
            repoRoot: "/repo",
            at: date
        )

        #expect(store.resetProviderConversationFeed(
            managedSessionID: sessionID,
            provider: .opencode,
            nativeSessionID: record.nativeSessionID,
            snapshotID: "snapshot-1",
            at: date
        ) == false)
        #expect(store.confirmNativeSessionBinding(
            managedSessionID: sessionID,
            panelID: panelID,
            record: record
        ))
        #expect(store.resetProviderConversationFeed(
            managedSessionID: sessionID,
            provider: .opencode,
            nativeSessionID: record.nativeSessionID,
            snapshotID: "snapshot-1",
            at: date
        ))

        let observation = ProviderTranscriptObservation(
            timestamp: date.addingTimeInterval(1),
            fingerprint: "managed:opencode:message-1",
            payload: .transcript(.assistantMessage(.init(text: "Done"))),
            mayAuthorizeCurrentRuntime: false
        )
        #expect(store.ingestProviderConversationObservation(
            managedSessionID: sessionID,
            provider: .opencode,
            nativeSessionID: record.nativeSessionID,
            snapshotID: "snapshot-1",
            observation: observation
        ))
        #expect(store.ingestProviderConversationObservation(
            managedSessionID: sessionID,
            provider: .opencode,
            nativeSessionID: record.nativeSessionID,
            snapshotID: "snapshot-1",
            observation: observation
        ) == false)

        let feed = try #require(store.providerConversationFeed(managedSessionID: sessionID))
        #expect(feed.provider == .opencode)
        #expect(feed.observations.count == 2)
        #expect(feed.observations.last == observation)
    }

    @Test
    func nativeSessionBindingConfirmationIsCurrentLaunchAndActiveSessionScoped() {
        let store = SessionRuntimeStore()
        let panelID = UUID()
        let sessionID = "sess-native-confirmation"
        let confirmedAt = Date(timeIntervalSince1970: 1_786_000_000)
        let record = ManagedAgentResumeRecord(
            agent: .codex,
            nativeSessionID: "019e2823-f520-7690-91b6-cd84eb52dd8a",
            sessionFilePath: "/tmp/current-rollout.jsonl",
            cwd: "/repo",
            capturedAt: confirmedAt
        )

        store.startSession(
            sessionID: sessionID,
            agent: .codex,
            panelID: panelID,
            windowID: UUID(),
            workspaceID: UUID(),
            codexStatusTrackingSource: .externallyReported,
            cwd: "/repo",
            repoRoot: "/repo",
            at: confirmedAt
        )

        #expect(store.confirmNativeSessionBinding(
            managedSessionID: sessionID,
            panelID: UUID(),
            record: record
        ) == false)
        #expect(store.nativeSessionBindingConfirmation(for: sessionID) == nil)

        #expect(store.confirmNativeSessionBinding(
            managedSessionID: sessionID,
            panelID: panelID,
            record: record
        ))
        let confirmation = store.nativeSessionBindingConfirmation(for: sessionID)
        #expect(confirmation?.managedSessionID == sessionID)
        #expect(confirmation?.agent == .codex)
        #expect(confirmation?.panelID == panelID)
        #expect(confirmation?.nativeSessionID == record.nativeSessionID)
        #expect(confirmation?.sessionFilePath == record.sessionFilePath)
        #expect(confirmation?.confirmedAt == confirmedAt)
        if let confirmation {
            #expect(store.isNativeSessionBindingInputClean(confirmation))
        }

        var repeatedRecord = record
        repeatedRecord.capturedAt = confirmedAt.addingTimeInterval(1)
        #expect(store.confirmNativeSessionBinding(
            managedSessionID: sessionID,
            panelID: panelID,
            record: repeatedRecord
        ))
        #expect(store.nativeSessionBindingConfirmation(for: sessionID) == confirmation)

        store.noteLocalInputForActiveSession(panelID: panelID)
        if let confirmation {
            #expect(store.isNativeSessionBindingInputClean(confirmation) == false)
        }

        store.stopSession(sessionID: sessionID, at: confirmedAt.addingTimeInterval(1))
        #expect(store.nativeSessionBindingConfirmation(for: sessionID) == nil)
    }

    @Test
    func scopeMutationUpdatesWorkspaceStatusProjection() {
        let store = SessionRuntimeStore()
        let panelID = UUID()
        let workspaceID = UUID()
        let startedAt = Date(timeIntervalSince1970: 1_700_000_000)

        store.startSession(
            sessionID: "sess-scope",
            agent: .codex,
            panelID: panelID,
            windowID: UUID(),
            workspaceID: workspaceID,
            codexStatusTrackingSource: .externallyReported,
            cwd: "/repo",
            repoRoot: "/repo",
            at: startedAt
        )
        store.updateStatus(
            sessionID: "sess-scope",
            status: SessionStatus(kind: .idle, summary: "Waiting"),
            at: startedAt
        )

        #expect(store.workspaceStatuses(for: workspaceID).first?.isWorkspaceScoped == false)

        #expect(store.setScope(sessionID: "sess-scope", workspaceIDs: []))
        #expect(store.workspaceStatuses(for: workspaceID).first?.isWorkspaceScoped == true)

        #expect(store.clearScope(sessionID: "sess-scope"))
        #expect(store.workspaceStatuses(for: workspaceID).first?.isWorkspaceScoped == false)
    }

    @Test
    func scopeMutationUpdatesPersistedResumeRecordScope() throws {
        let appStore = AppStore(state: .bootstrap(), persistTerminalFontPreference: false)
        let selection = try #require(appStore.state.selectedWorkspaceSelection())
        let panelID = try #require(selection.workspace.focusedPanelID)
        let scopedWorkspaceID = UUID()
        let startedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let resumeRecord = ManagedAgentResumeRecord(
            agent: .codex,
            nativeSessionID: "019e2823-f520-7690-91b6-cd84eb52dd8a",
            sessionFilePath: "/tmp/codex-session.jsonl",
            cwd: "/repo",
            capturedAt: startedAt
        )

        #expect(appStore.send(.updateTerminalPanelResumeRecord(panelID: panelID, resumeRecord: resumeRecord)))

        let sessionStore = SessionRuntimeStore()
        sessionStore.bind(store: appStore)
        sessionStore.startSession(
            sessionID: "sess-scope-record",
            agent: .codex,
            panelID: panelID,
            windowID: selection.windowID,
            workspaceID: selection.workspaceID,
            codexStatusTrackingSource: .externallyReported,
            cwd: "/repo",
            repoRoot: "/repo",
            at: startedAt
        )

        #expect(sessionStore.setScope(sessionID: "sess-scope-record", workspaceIDs: []))
        #expect(persistedResumeRecord(panelID: panelID, in: appStore.state)?.scopedWorkspaceIDs == Set<UUID>())

        #expect(sessionStore.addScope(sessionID: "sess-scope-record", workspaceIDs: [scopedWorkspaceID]))
        #expect(
            persistedResumeRecord(panelID: panelID, in: appStore.state)?.scopedWorkspaceIDs ==
                Set([scopedWorkspaceID])
        )

        #expect(sessionStore.clearScope(sessionID: "sess-scope-record"))
        #expect(persistedResumeRecord(panelID: panelID, in: appStore.state)?.scopedWorkspaceIDs == nil)
    }

    /// After a merge, the merging agent can start turns of its own, such
    /// as when a background command it started finishes: those keep the
    /// done mark, and the cleanup that waits on it. A turn after new input,
    /// typed or sent to its panel, is new work and clears it.
    @Test
    func onlyATurnAfterNewInputClearsTheDoneMark() throws {
        let appStore = AppStore(state: .bootstrap(), persistTerminalFontPreference: false)
        let selection = try #require(appStore.state.selectedWorkspaceSelection())
        let existingWorkspaceIDs = Set(appStore.state.workspacesByID.keys)
        appStore.send(.createWorkspace(windowID: selection.windowID, title: "task-space", activate: false))
        let taskSpaceID = try #require(Set(appStore.state.workspacesByID.keys).subtracting(existingWorkspaceIDs).first)
        appStore.send(.setWorkspaceParent(workspaceID: taskSpaceID, parentWorkspaceID: selection.workspaceID, spawningSessionID: nil))
        let panelID = try #require(appStore.state.workspacesByID[taskSpaceID]?.focusedPanelID)

        let sessionStore = SessionRuntimeStore(sendSessionStatusNotification: { _, _, _, _, _ in })
        sessionStore.bind(store: appStore)
        sessionStore.startSession(
            sessionID: "agent", agent: .claude, panelID: panelID, windowID: selection.windowID,
            workspaceID: taskSpaceID, codexStatusTrackingSource: .externallyReported,
            cwd: "/repo", repoRoot: "/repo", at: Date()
        )
        func report(_ kind: SessionStatusKind) {
            sessionStore.updateStatus(sessionID: "agent", status: SessionStatus(kind: kind, summary: kind.rawValue), at: Date())
        }
        var isDone: Bool { appStore.state.workspacesByID[taskSpaceID]?.doneAt != nil }

        // The merge turn marks the task space done, and its end keeps it.
        report(.working)
        #expect(appStore.send(.setWorkspaceDone(workspaceID: taskSpaceID, doneAt: Date())))
        report(.ready)
        #expect(isDone)

        // The agent wakes itself, for its deploy step.
        report(.working)
        report(.ready)
        #expect(isDone)

        // Toastty sends it a message: new work.
        sessionStore.noteLocalInputForActiveSession(panelID: panelID)
        report(.working)
        #expect(isDone == false)

        // A prompt the user typed during a turn, which the agent queued for
        // its next turn, is new work too.
        report(.ready)
        #expect(appStore.send(.setWorkspaceDone(workspaceID: taskSpaceID, doneAt: Date())))
        report(.working)
        #expect(isDone)
        sessionStore.noteUserInput(panelID: panelID)
        report(.ready)
        report(.working)
        #expect(isDone == false)

        // An automated prompt queued during a follow-up is new work too.
        report(.ready)
        #expect(appStore.send(.setWorkspaceDone(workspaceID: taskSpaceID, doneAt: Date())))
        report(.working)
        #expect(isDone)
        sessionStore.noteLocalInputForActiveSession(panelID: panelID)
        report(.ready)
        report(.working)
        #expect(isDone == false)

        // A message from the phone, which Remote Access types without
        // noting local input, is new work too.
        let phone = PhoneMessages()
        let exitController = SessionExitController(
            store: appStore,
            sessionRuntimeStore: sessionStore,
            sessionCloseController: SessionCloseController(
                store: appStore,
                sessionRuntimeStore: sessionStore,
                focusedPanelCommandController: FocusedPanelCommandController(
                    store: appStore,
                    runtimeRegistry: TerminalRuntimeRegistry(),
                    slotFocusRestoreCoordinator: SlotFocusRestoreCoordinator()
                ),
                terminalCloseAssessment: { _ in nil },
                localDocumentCloseConfirmationState: { _ in nil },
                shouldBypassConfirmation: true
            ),
            sendText: { _, _ in true }
        )
        exitController.remoteInputProbe = phone
        sessionStore.sessionExitController = exitController
        report(.ready)
        #expect(appStore.send(.setWorkspaceDone(workspaceID: taskSpaceID, doneAt: Date())))
        report(.working)
        #expect(isDone)
        report(.ready)
        // A stop from the phone, or a message that waits in the queue, is
        // no prompt input: the agent's own next turn keeps the mark.
        phone.hasInput = true
        report(.working)
        #expect(isDone)
        report(.ready)
        phone.typedAt = Date()
        report(.working)
        #expect(isDone == false)
    }

    /// What Remote Access reports about phone input for a panel.
    @MainActor
    private final class PhoneMessages: SessionRemoteInputProbe {
        /// Any phone input, such as a stop or a queued message.
        var hasInput = false
        /// When a message was typed into the panel's prompt.
        var typedAt: Date?
        func hasRemoteInput(panelID _: UUID, since _: Date) -> Bool { hasInput }
        func lastRemoteUserInputAt(panelID _: UUID) -> Date? { nil }
        func lastRemotePromptDeliveryAt(panelID _: UUID) -> Date? { typedAt }
    }

    @Test
    func aTurnStartFollowsNewInputOnlyAfterInputSinceThePreviousTurn() {
        let ended = Date(timeIntervalSince1970: 1_800_000_000)
        func follows(
            local: TimeInterval? = nil, prompt: TimeInterval? = nil, remote: TimeInterval? = nil, ended: Date? = ended
        ) -> Bool {
            SessionRuntimeStore.turnStartFollowsNewInput(
                previousTurnEndedAt: ended,
                previousTurnDuration: 60,
                lastLocalInputAt: local.map { ended?.addingTimeInterval($0) ?? Date(timeIntervalSince1970: $0) },
                lastPromptInputAt: prompt.map { ended?.addingTimeInterval($0) ?? Date(timeIntervalSince1970: $0) },
                lastRemotePromptInputAt: remote.map { ended?.addingTimeInterval($0) ?? Date(timeIntervalSince1970: $0) }
            )
        }
        // A session without a finished turn in this run: new work, as before.
        #expect(follows(ended: nil))
        #expect(follows() == false)
        #expect(follows(local: 1))
        // Input during the previous turn, such as an approval answer.
        #expect(follows(local: -1) == false)
        // A prompt typed during the previous turn, but not before it.
        #expect(follows(prompt: -30))
        #expect(follows(prompt: -61) == false)
        // A phone message or steer, which Remote Access types without
        // noting local input: during or after the previous turn, not before.
        #expect(follows(remote: 1))
        #expect(follows(remote: -30))
        #expect(follows(remote: -61) == false)
    }

    @Test
    func stoppingSessionClearsPersistedResumeRecordScope() throws {
        let appStore = AppStore(state: .bootstrap(), persistTerminalFontPreference: false)
        let selection = try #require(appStore.state.selectedWorkspaceSelection())
        let panelID = try #require(selection.workspace.focusedPanelID)
        let scopedWorkspaceID = UUID()
        let startedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let resumeRecord = ManagedAgentResumeRecord(
            agent: .codex,
            nativeSessionID: "019e2823-f520-7690-91b6-cd84eb52dd8a",
            sessionFilePath: "/tmp/codex-session.jsonl",
            cwd: "/repo",
            capturedAt: startedAt,
            scopedWorkspaceIDs: [scopedWorkspaceID]
        )

        #expect(appStore.send(.updateTerminalPanelResumeRecord(panelID: panelID, resumeRecord: resumeRecord)))

        let sessionStore = SessionRuntimeStore()
        sessionStore.bind(store: appStore)
        sessionStore.startSession(
            sessionID: "sess-stop-record",
            agent: .codex,
            panelID: panelID,
            windowID: selection.windowID,
            workspaceID: selection.workspaceID,
            codexStatusTrackingSource: .externallyReported,
            cwd: "/repo",
            repoRoot: "/repo",
            scopedWorkspaceIDs: [scopedWorkspaceID],
            at: startedAt
        )

        sessionStore.stopSession(sessionID: "sess-stop-record", at: startedAt.addingTimeInterval(1))

        #expect(persistedResumeRecord(panelID: panelID, in: appStore.state) == nil)
    }

    @Test
    func stopSessionForPanelIfActiveStopsCurrentSession() {
        let store = SessionRuntimeStore()
        let panelID = UUID()
        let startedAt = Date(timeIntervalSince1970: 1_700_000_000)

        store.startSession(
            sessionID: "sess-active",
            agent: .codex,
            panelID: panelID,
            windowID: UUID(),
            workspaceID: UUID(),
            codexStatusTrackingSource: .externallyReported,
            cwd: "/repo",
            repoRoot: "/repo",
            at: startedAt
        )

        let didStop = store.stopSessionForPanelIfActive(
            panelID: panelID,
            reason: .explicit,
            at: startedAt.addingTimeInterval(1)
        )

        #expect(didStop)
        #expect(store.sessionRegistry.activeSession(for: panelID) == nil)
    }

    @Test
    func stopSessionForPanelIfOlderThanStopsEligibleSession() {
        let store = SessionRuntimeStore()
        let panelID = UUID()
        let startedAt = Date(timeIntervalSince1970: 1_700_000_000)

        store.startSession(
            sessionID: "sess-older",
            agent: .codex,
            panelID: panelID,
            windowID: UUID(),
            workspaceID: UUID(),
            codexStatusTrackingSource: .externallyReported,
            cwd: "/repo",
            repoRoot: "/repo",
            at: startedAt
        )

        let didStop = store.stopSessionForPanelIfOlderThan(
            panelID: panelID,
            minimumRuntime: 2,
            reason: .explicit,
            at: startedAt.addingTimeInterval(3)
        )

        #expect(didStop)
        #expect(store.sessionRegistry.activeSession(for: panelID) == nil)
    }

    @Test
    func stopSessionForPanelIfOlderThanKeepsRecentSessionAlive() {
        let store = SessionRuntimeStore()
        let panelID = UUID()
        let startedAt = Date(timeIntervalSince1970: 1_700_000_000)

        store.startSession(
            sessionID: "sess-recent",
            agent: .claude,
            panelID: panelID,
            windowID: UUID(),
            workspaceID: UUID(),
            codexStatusTrackingSource: .externallyReported,
            cwd: "/repo",
            repoRoot: "/repo",
            at: startedAt
        )

        let didStop = store.stopSessionForPanelIfOlderThan(
            panelID: panelID,
            minimumRuntime: 2,
            reason: .explicit,
            at: startedAt.addingTimeInterval(1)
        )

        #expect(didStop == false)
        #expect(store.sessionRegistry.activeSession(for: panelID)?.sessionID == "sess-recent")
    }

    @Test
    func bindStopsActiveSessionWhenPanelCloses() throws {
        let appStore = AppStore(persistTerminalFontPreference: false)
        let sessionStore = SessionRuntimeStore()
        sessionStore.bind(store: appStore)

        let workspace = try #require(appStore.selectedWorkspace)
        let panelID = try #require(workspace.focusedPanelID)
        let startedAt = Date(timeIntervalSince1970: 1_700_000_000)

        sessionStore.startSession(
            sessionID: "sess-panel-close",
            agent: .codex,
            panelID: panelID,
            windowID: try #require(appStore.state.windows.first?.id),
            workspaceID: workspace.id,
            codexStatusTrackingSource: .externallyReported,
            cwd: "/repo",
            repoRoot: "/repo",
            at: startedAt
        )

        _ = appStore.send(.closePanel(panelID: panelID))

        #expect(sessionStore.sessionRegistry.activeSession(for: panelID) == nil)
    }

    @Test
    func bindKeepsActiveSessionWhenOwningPanelMovesToBackgroundTab() throws {
        let appStore = AppStore(persistTerminalFontPreference: false)
        let sessionStore = SessionRuntimeStore()
        sessionStore.bind(store: appStore)

        let selection = try #require(appStore.state.selectedWorkspaceSelection())
        let workspaceID = selection.workspaceID
        let originalTabID = try #require(selection.workspace.resolvedSelectedTabID)
        let originalPanelID = try #require(selection.workspace.focusedPanelID)
        let startedAt = Date(timeIntervalSince1970: 1_700_000_000)

        sessionStore.startSession(
            sessionID: "sess-background-tab",
            agent: .codex,
            panelID: originalPanelID,
            windowID: selection.windowID,
            workspaceID: workspaceID,
            codexStatusTrackingSource: .externallyReported,
            cwd: "/repo",
            repoRoot: "/repo",
            at: startedAt
        )
        sessionStore.updateStatus(
            sessionID: "sess-background-tab",
            status: SessionStatus(kind: .working, summary: "Working", detail: "Editing"),
            at: startedAt.addingTimeInterval(1)
        )

        #expect(appStore.send(.createWorkspaceTab(workspaceID: workspaceID, seed: nil)))
        let backgroundedWorkspace = try #require(appStore.state.workspacesByID[workspaceID])
        let backgroundTabID = try #require(backgroundedWorkspace.resolvedSelectedTabID)
        #expect(backgroundTabID != originalTabID)

        #expect(sessionStore.sessionRegistry.activeSession(for: originalPanelID)?.sessionID == "sess-background-tab")
        #expect(sessionStore.workspaceStatuses(for: workspaceID).map(\.panelID).contains(originalPanelID))

        #expect(appStore.send(.selectWorkspaceTab(workspaceID: workspaceID, tabID: originalTabID)))
        #expect(sessionStore.panelStatus(for: originalPanelID)?.status.kind == .working)
    }

    @Test
    func workspaceStatusesFollowSessionCreationOrder() throws {
        let appState = makeTwoPanelAppState()
        let appStore = AppStore(state: appState, persistTerminalFontPreference: false)
        let sessionStore = SessionRuntimeStore()
        sessionStore.bind(store: appStore)
        let selection = try #require(appStore.state.selectedWorkspaceSelection())
        let orderedPanelIDs = selection.workspace.terminalPanelIDsInDisplayOrder
        let leftPanelID = try #require(orderedPanelIDs.first)
        let rightPanelID = try #require(orderedPanelIDs.last)
        let startedAt = Date(timeIntervalSince1970: 1_700_000_000)

        sessionStore.startSession(
            sessionID: "sess-right",
            agent: .codex,
            panelID: rightPanelID,
            windowID: selection.windowID,
            workspaceID: selection.workspaceID,
            codexStatusTrackingSource: .externallyReported,
            cwd: "/repo/right",
            repoRoot: "/repo",
            at: startedAt
        )
        sessionStore.updateStatus(
            sessionID: "sess-right",
            status: SessionStatus(kind: .working, summary: "Working", detail: "Right panel"),
            at: startedAt.addingTimeInterval(2)
        )

        sessionStore.startSession(
            sessionID: "sess-left",
            agent: .claude,
            panelID: leftPanelID,
            windowID: selection.windowID,
            workspaceID: selection.workspaceID,
            codexStatusTrackingSource: .externallyReported,
            cwd: "/repo/left",
            repoRoot: "/repo",
            at: startedAt
        )
        sessionStore.updateStatus(
            sessionID: "sess-left",
            status: SessionStatus(kind: .working, summary: "Working", detail: "Left panel"),
            at: startedAt.addingTimeInterval(1)
        )

        let statuses = sessionStore.workspaceStatuses(for: selection.workspaceID)
        #expect(statuses.map(\.panelID) == [rightPanelID, leftPanelID])
    }

    @Test
    func workspaceStatusesStayStableWhenSelectedTabChanges() throws {
        let appStore = AppStore(persistTerminalFontPreference: false)
        let sessionStore = SessionRuntimeStore()
        sessionStore.bind(store: appStore)

        let selection = try #require(appStore.state.selectedWorkspaceSelection())
        let workspaceID = selection.workspaceID
        let originalTabID = try #require(selection.workspace.resolvedSelectedTabID)
        let originalPanelID = try #require(selection.workspace.focusedPanelID)
        let startedAt = Date(timeIntervalSince1970: 1_700_000_000)

        sessionStore.startSession(
            sessionID: "sess-original-tab",
            agent: .codex,
            panelID: originalPanelID,
            windowID: selection.windowID,
            workspaceID: workspaceID,
            codexStatusTrackingSource: .externallyReported,
            cwd: "/repo/original",
            repoRoot: "/repo",
            at: startedAt
        )
        sessionStore.updateStatus(
            sessionID: "sess-original-tab",
            status: SessionStatus(kind: .working, summary: "Working", detail: "Original tab"),
            at: startedAt.addingTimeInterval(1)
        )

        #expect(appStore.send(.createWorkspaceTab(workspaceID: workspaceID, seed: nil)))
        let workspaceWithNewTab = try #require(appStore.state.workspacesByID[workspaceID])
        let newSelectedTabID = try #require(workspaceWithNewTab.resolvedSelectedTabID)
        #expect(newSelectedTabID != originalTabID)
        let newSelectedPanelID = try #require(workspaceWithNewTab.focusedPanelID)

        sessionStore.startSession(
            sessionID: "sess-new-tab",
            agent: .claude,
            panelID: newSelectedPanelID,
            windowID: selection.windowID,
            workspaceID: workspaceID,
            codexStatusTrackingSource: .externallyReported,
            cwd: "/repo/new",
            repoRoot: "/repo",
            at: startedAt.addingTimeInterval(2)
        )
        sessionStore.updateStatus(
            sessionID: "sess-new-tab",
            status: SessionStatus(kind: .ready, summary: "Ready", detail: "New tab"),
            at: startedAt.addingTimeInterval(3)
        )

        #expect(sessionStore.workspaceStatuses(for: workspaceID).map(\.sessionID) == ["sess-original-tab", "sess-new-tab"])

        #expect(appStore.send(.selectWorkspaceTab(workspaceID: workspaceID, tabID: originalTabID)))
        #expect(sessionStore.workspaceStatuses(for: workspaceID).map(\.sessionID) == ["sess-original-tab", "sess-new-tab"])

        #expect(appStore.send(.selectWorkspaceTab(workspaceID: workspaceID, tabID: newSelectedTabID)))
        #expect(sessionStore.workspaceStatuses(for: workspaceID).map(\.sessionID) == ["sess-original-tab", "sess-new-tab"])
    }

    @Test
    func handleLocalInterruptResetsWorkingClaudeSession() {
        let sessionStore = SessionRuntimeStore()
        let panelID = UUID()
        let startedAt = Date(timeIntervalSince1970: 1_700_000_000)

        sessionStore.startSession(
            sessionID: "sess-working",
            agent: .claude,
            panelID: panelID,
            windowID: UUID(),
            workspaceID: UUID(),
            codexStatusTrackingSource: .externallyReported,
            cwd: "/repo",
            repoRoot: "/repo",
            at: startedAt
        )
        sessionStore.updateStatus(
            sessionID: "sess-working",
            status: SessionStatus(kind: .working, summary: "Working", detail: "Responding"),
            at: startedAt.addingTimeInterval(1)
        )

        let didReset = sessionStore.handleLocalInterruptForPanelIfActive(
            panelID: panelID,
            kind: .escape,
            at: startedAt.addingTimeInterval(2)
        )

        #expect(didReset)
        #expect(
            sessionStore.sessionRegistry.activeSession(for: panelID)?.status ==
                SessionStatus(kind: .idle, summary: "Waiting", detail: "Ready for prompt")
        )
    }

    @Test
    func handleLocalInterruptDoesNotResetFallbackTrackedWorkingCodexSessionOnEscape() {
        let sessionStore = SessionRuntimeStore()
        let panelID = UUID()
        let startedAt = Date(timeIntervalSince1970: 1_700_000_000)

        sessionStore.startSession(
            sessionID: "sess-codex-working",
            agent: .codex,
            panelID: panelID,
            windowID: UUID(),
            workspaceID: UUID(),
            usesSessionStatusNotifications: true,
            codexStatusTrackingSource: .sessionLogFallback(reason: "test"),
            cwd: "/repo",
            repoRoot: "/repo",
            at: startedAt
        )
        sessionStore.updateStatus(
            sessionID: "sess-codex-working",
            status: SessionStatus(kind: .working, summary: "Working", detail: "Responding"),
            at: startedAt.addingTimeInterval(1)
        )

        let didReset = sessionStore.handleLocalInterruptForPanelIfActive(
            panelID: panelID,
            kind: .escape,
            at: startedAt.addingTimeInterval(2)
        )

        #expect(didReset == false)
        #expect(
            sessionStore.sessionRegistry.activeSession(for: panelID)?.status ==
                SessionStatus(kind: .working, summary: "Working", detail: "Responding")
        )
    }

    @Test
    func handleLocalInterruptKeepsHookTrackedWorkingCodexSessionOnEscape() {
        let sessionStore = SessionRuntimeStore()
        let panelID = UUID()
        let startedAt = Date(timeIntervalSince1970: 1_700_000_000)

        sessionStore.startSession(
            sessionID: "sess-codex-hook-working",
            agent: .codex,
            panelID: panelID,
            windowID: UUID(),
            workspaceID: UUID(),
            usesSessionStatusNotifications: true,
            codexStatusTrackingSource: .hooks,
            cwd: "/repo",
            repoRoot: "/repo",
            at: startedAt
        )
        sessionStore.updateStatus(
            sessionID: "sess-codex-hook-working",
            status: SessionStatus(kind: .working, summary: "Working", detail: "Responding"),
            at: startedAt.addingTimeInterval(1)
        )

        let didReset = sessionStore.handleLocalInterruptForPanelIfActive(
            panelID: panelID,
            kind: .escape,
            at: startedAt.addingTimeInterval(2)
        )

        #expect(didReset == false)
        #expect(
            sessionStore.sessionRegistry.activeSession(for: panelID)?.status ==
                SessionStatus(kind: .working, summary: "Working", detail: "Responding")
        )
    }

    @Test
    func handleLocalInterruptKeepsHookTrackedNeedsApprovalCodexSessionOnEscape() {
        let sessionStore = SessionRuntimeStore()
        let panelID = UUID()
        let startedAt = Date(timeIntervalSince1970: 1_700_000_000)

        sessionStore.startSession(
            sessionID: "sess-codex-hook-approval",
            agent: .codex,
            panelID: panelID,
            windowID: UUID(),
            workspaceID: UUID(),
            usesSessionStatusNotifications: true,
            codexStatusTrackingSource: .hooks,
            cwd: "/repo",
            repoRoot: "/repo",
            at: startedAt
        )
        sessionStore.updateStatus(
            sessionID: "sess-codex-hook-approval",
            status: SessionStatus(kind: .needsApproval, summary: "Needs approval", detail: "Approve command"),
            at: startedAt.addingTimeInterval(1)
        )

        let didReset = sessionStore.handleLocalInterruptForPanelIfActive(
            panelID: panelID,
            kind: .escape,
            at: startedAt.addingTimeInterval(2)
        )

        #expect(didReset == false)
        #expect(
            sessionStore.sessionRegistry.activeSession(for: panelID)?.status ==
                SessionStatus(kind: .needsApproval, summary: "Needs approval", detail: "Approve command")
        )
    }

    @Test
    func handleLocalInterruptKeepsHookTrackedCodexSessionOnControlC() {
        let sessionStore = SessionRuntimeStore()
        let panelID = UUID()
        let startedAt = Date(timeIntervalSince1970: 1_700_000_000)

        sessionStore.startSession(
            sessionID: "sess-codex-control-c",
            agent: .codex,
            panelID: panelID,
            windowID: UUID(),
            workspaceID: UUID(),
            usesSessionStatusNotifications: true,
            codexStatusTrackingSource: .hooks,
            cwd: "/repo",
            repoRoot: "/repo",
            at: startedAt
        )
        sessionStore.updateStatus(
            sessionID: "sess-codex-control-c",
            status: SessionStatus(kind: .working, summary: "Working", detail: "Responding"),
            at: startedAt.addingTimeInterval(1)
        )

        let didReset = sessionStore.handleLocalInterruptForPanelIfActive(
            panelID: panelID,
            kind: .controlC,
            at: startedAt.addingTimeInterval(2)
        )

        #expect(didReset == false)
        #expect(
            sessionStore.sessionRegistry.activeSession(for: panelID)?.status ==
                SessionStatus(kind: .working, summary: "Working", detail: "Responding")
        )
    }

    @Test
    func handleLocalInterruptDoesNotResetCodexSessionForDifferentPanelEscape() {
        let sessionStore = SessionRuntimeStore()
        let codexPanelID = UUID()
        let otherPanelID = UUID()
        let startedAt = Date(timeIntervalSince1970: 1_700_000_000)

        sessionStore.startSession(
            sessionID: "sess-codex-focused-panel",
            agent: .codex,
            panelID: codexPanelID,
            windowID: UUID(),
            workspaceID: UUID(),
            usesSessionStatusNotifications: true,
            codexStatusTrackingSource: .hooks,
            cwd: "/repo",
            repoRoot: "/repo",
            at: startedAt
        )
        sessionStore.updateStatus(
            sessionID: "sess-codex-focused-panel",
            status: SessionStatus(kind: .working, summary: "Working", detail: "Responding"),
            at: startedAt.addingTimeInterval(1)
        )

        let didReset = sessionStore.handleLocalInterruptForPanelIfActive(
            panelID: otherPanelID,
            kind: .escape,
            at: startedAt.addingTimeInterval(2)
        )

        #expect(didReset == false)
        #expect(
            sessionStore.sessionRegistry.activeSession(for: codexPanelID)?.status ==
                SessionStatus(kind: .working, summary: "Working", detail: "Responding")
        )
    }

}
