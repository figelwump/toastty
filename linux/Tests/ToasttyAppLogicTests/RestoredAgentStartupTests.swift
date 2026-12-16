import CoreState
import Foundation
import Testing
@testable import ToasttyAppLogic

/// A relaunch with several agents: their sessions start before the window
/// shows, their hidden terminals come later, and each agent resumes even
/// when no Toastty window has the keyboard.
@MainActor
@Suite(.serialized)
struct RestoredAgentStartupTests {
    @MainActor
    private final class Fixture {
        let root: URL
        let plain = UUID()
        let agents = [UUID(), UUID()]
        let missingFolder = UUID()
        let store: AppStore
        let registry = TerminalRuntimeRegistry()
        let sessions = SessionRuntimeStore()
        let skills = CountingSkillsManager()
        private let planner: ManagedAgentLaunchPlanner
        private let profiles = NoTerminalProfiles()

        init() throws {
            root = try LinuxTestSupport.makeTemporaryDirectory("restored-agents")
            let transcript = root.appendingPathComponent("session.jsonl")
            try Data("{}".utf8).write(to: transcript)
            func workspace(_ panelID: UUID, folder: String? = nil) -> WorkspaceState {
                let record = folder.map {
                    ManagedAgentResumeRecord(
                        agent: .claude, nativeSessionID: UUID().uuidString.lowercased(),
                        sessionFilePath: transcript.path, cwd: $0, capturedAt: Date()
                    )
                }
                return WorkspaceState(
                    id: UUID(), title: "Workspace", layoutTree: .slot(slotID: UUID(), panelID: panelID),
                    panels: [panelID: .terminal(TerminalPanelState(title: "Terminal", shell: "bash", cwd: "", resumeRecord: record))],
                    focusedPanelID: panelID
                )
            }
            let workspaces = [workspace(plain)]
                + agents.map { [root] in workspace($0, folder: root.path) }
                + [workspace(missingFolder, folder: root.appendingPathComponent("gone").path)]
            let windowID = UUID()
            store = AppStore(
                state: AppState(
                    windows: [WindowState(
                        id: windowID, frame: CGRectCodable(x: 0, y: 0, width: 1200, height: 800),
                        workspaceIDs: workspaces.map(\.id), selectedWorkspaceID: workspaces[0].id
                    )],
                    workspacesByID: Dictionary(uniqueKeysWithValues: workspaces.map { ($0.id, $0) }),
                    selectedWindowID: windowID
                ),
                persistTerminalFontPreference: false
            )
            sessions.bind(store: store)
            planner = ManagedAgentLaunchPlanner(
                store: store, sessionRuntimeStore: sessions, cliExecutablePathProvider: { "/bin/sh" },
                socketPathProvider: { "/tmp/toastty-tests.sock" }, readVisibleText: { _ in nil },
                promptState: { _ in .unavailable }, nativeSessionObserverRegistry: NoNativeSessionObserver(),
                claudeSkillsBundleManager: skills,
                managedAgentLaunchArtifactStore: ManagedAgentLaunchArtifactStore(rootDirectoryURL: root.appendingPathComponent("launches"))
            )
            registry.setTerminalProfileProvider(profiles, restoredTerminalPanelIDs: store.state.allTerminalPanelIDs)
            registry.setRestoredManagedLaunchPlanner(planner)
            registry.bind(sessionLifecycleTracker: sessions)
            registry.bind(store: store)
        }

        func session(_ panelID: UUID) -> SessionRecord? { sessions.sessionRegistry.activeSession(for: panelID) }

        /// What the frontend does when it makes a panel's terminal.
        func makeTerminal(_ panelID: UUID, acceptsFocus: Bool) throws -> (RecordingTerminalSurface, TerminalSurfaceLaunchConfiguration) {
            let selection = try #require(store.state.workspaceSelection(containingPanelID: panelID))
            let controller = registry.controller(for: panelID, workspaceID: selection.workspaceID, windowID: selection.windowID)
            let configuration = registry.surfaceLaunchConfiguration(for: panelID)
            let surface = RecordingTerminalSurface()
            surface.acceptsFocus = acceptsFocus
            controller.attach(surface: surface)
            registry.markInitialSurfaceLaunchCompleted(for: panelID)
            return (surface, configuration)
        }
    }

    @Test func sessionsStartBeforeTheTerminalsWithOneSkillsCheck() throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        fixture.registry.prepareRestoredManagedLaunches()

        #expect(fixture.agents.allSatisfy { fixture.session($0)?.isStartingRestore == true })
        #expect(fixture.skills.checks == 1)
        #expect(fixture.session(fixture.plain) == nil)
        #expect(fixture.session(fixture.missingFolder) == nil, "An agent that cannot resume gets no session")

        // The terminal picks up the prepared resume instead of a second one.
        let sessionID = fixture.session(fixture.agents[1])?.sessionID
        let (_, configuration) = try fixture.makeTerminal(fixture.agents[1], acceptsFocus: true)
        #expect(configuration.environmentVariables[TerminalRuntimeRegistry.restoredAgentCommandEnvironmentKey]?.contains("--resume") == true)
        #expect(fixture.session(fixture.agents[1])?.sessionID == sessionID)
        #expect(fixture.skills.checks == 1)
        // A pane whose folder is gone still explains why.
        let (_, notice) = try fixture.makeTerminal(fixture.missingFolder, acceptsFocus: true)
        #expect(notice.environmentVariables[ToasttyLaunchContextEnvironment.restoreNoticeKey] != nil)
    }

    @Test func agentsResumeInTerminalsWithoutTheKeyboard() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        fixture.registry.prepareRestoredManagedLaunches()

        let surfaces = try fixture.agents.map { try fixture.makeTerminal($0, acceptsFocus: false).0 }

        try await LinuxTestSupport.waitUntil("both resume commands", timeout: 4) {
            surfaces.allSatisfy { $0.typed.count == 1 && $0.returnCount == 1 }
        }
    }
}

private final class CountingSkillsManager: ClaudeSkillsBundleManaging, @unchecked Sendable {
    private(set) var checks = 0

    func existingVerifiedConfiguration() -> ClaudeSkillsLaunchConfiguration? { nil }
    func deliveryStatus() async -> ClaudeSkillsDeliveryStatus { .unavailable(detail: "test") }
    func prepareForManagedLaunch() async -> ClaudeSkillsLaunchConfiguration? { nil }
    func prepareForRestoredManagedLaunch() -> ClaudeSkillsLaunchConfiguration? {
        checks += 1
        return ClaudeSkillsLaunchConfiguration(
            pluginRootPath: "/tmp/plugin", skillsRootPath: "/tmp/plugin/skills", version: "1", contentDigest: "d"
        )
    }
}

@MainActor
private final class NoTerminalProfiles: TerminalProfileProviding {
    let catalog = TerminalProfileCatalog(profiles: [])
}

@MainActor
private final class NoNativeSessionObserver: ManagedAgentNativeSessionObserving {
    func startObservation(_: ManagedAgentNativeSessionObservationContext) {}
    func cancelObservation(sessionID _: String) {}
}
