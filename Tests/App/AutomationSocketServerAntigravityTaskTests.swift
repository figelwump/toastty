import CoreState
import Foundation
import Testing
@testable import ToasttyApp

struct AutomationSocketServerAntigravityTaskTests: AutomationSocketServerTestSupport {
    @Test(arguments: [false, true])
    func trackedLaunchUsesTheSameConversationAcrossCallsAndCompletion(resuming: Bool) async throws {
        let socketPath = temporarySocketPath()
        let server = try await MainActor.run {
            try makeServer(
                socketPath: socketPath,
                sessionRuntimeStore: SessionRuntimeStore(
                    sendSessionStatusNotification: { _, _, _, _, _ in }, isApplicationActive: { false }
                )
            )
        }
        defer { withExtendedLifetime(server.server) {} }
        try waitForSocket(at: socketPath)
        let directory = try makeShortTemporaryDirectory(prefix: "tta")
        defer { try? FileManager.default.removeItem(at: directory) }
        let hookWorkspace = directory.appendingPathComponent("customizations", isDirectory: true)
        try FileManager.default.createDirectory(at: hookWorkspace, withIntermediateDirectories: true)
        let transcript = directory.appendingPathComponent("transcript.jsonl")
        try Data("{}\n".utf8).write(to: transcript)
        let nativeID = UUID().uuidString.lowercased()
        let sessionID = UUID().uuidString

        try await MainActor.run {
            server.sessionRuntimeStore.startSession(
                sessionID: sessionID, agent: .antigravity, panelID: server.panelID,
                windowID: try #require(server.store.state.windows.first?.id),
                workspaceID: server.workspaceID, usesSessionStatusNotifications: true,
                codexStatusTrackingSource: .externallyReported, cwd: directory.path, repoRoot: directory.path, at: Date()
            )
            server.sessionRuntimeStore.trackAntigravityLaunch(
                sessionID: sessionID, expectedConversationID: resuming ? nativeID : nil,
                hookWorkspaceDirectory: hookWorkspace
            )
        }
        func send(_ kind: AntigravityTaskEvent.Kind, id: String? = nil, cwd: String? = nil) throws -> String? {
            let event = try #require(AntigravityTaskEvent(
                kind: kind, conversationID: id ?? nativeID,
                transcriptPath: kind.isLifecycleHook ? transcript.path : nil,
                cwd: cwd ?? (kind.isLifecycleHook ? hookWorkspace.path : directory.path)
            ))
            return try sendEvent(
                AutomationEventEnvelope(
                    eventType: "session.antigravity_task_event", sessionID: sessionID,
                    panelID: server.panelID.uuidString, requestID: UUID().uuidString, payload: event.payload
                ),
                socketPath: socketPath
            ).result?.string("status")
        }
        func status() async -> SessionStatusKind? {
            await MainActor.run { server.sessionRuntimeStore.sessionRegistry.activeSession(sessionID: sessionID)?.status?.kind }
        }

        if !resuming {
            #expect(try send(.idle, id: UUID().uuidString) == "ignored")
            #expect(try send(.invoking) == "ignored")
            #expect(try send(.started) == "accepted")
        }
        #expect(try send(.started, id: UUID().uuidString) == "ignored")
        #expect(try send(.invoking, cwd: "/another/worktree") == "ignored")
        #expect(try send(.invoking) == "accepted")
        #expect(await status() == .working)
        #expect(try send(.approval, cwd: hookWorkspace.path) == "ignored")
        #expect(try send(.approval) == "accepted")
        #expect(await status() == .needsApproval)
        #expect(try send(.approvalCleared) == "accepted")
        #expect(try send(.invoking) == "accepted")
        #expect(try send(.stopped) == "accepted")
        #expect(await status() == .working)
        #expect(try send(.idle) == "accepted")
        #expect(await status() == .ready)

        let record = try await MainActor.run {
            try #require(terminalPanelResumeRecord(in: server.store, panelID: server.panelID))
        }
        #expect(record.nativeSessionID == nativeID)
        #expect(record.cwd == directory.path)
        #expect(record.sessionFilePath == transcript.path)
        #expect(ManagedAgentResumeResolver.resumeArgv(for: record, agentCatalog: .empty) == [
            "agy", "--conversation", nativeID,
        ])

        #expect(try send(.invoking) == "accepted")
        #expect(try send(.cancelled) == "accepted")
        #expect(await status() == .idle)
        #expect(try send(.invoking) == "accepted")
        #expect(try send(.failed) == "accepted")
        #expect(await status() == .error)
    }
}
