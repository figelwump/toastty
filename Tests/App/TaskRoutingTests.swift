import CoreState
import Foundation
import Testing
@testable import ToasttyApp

/// Workspace selection and older records, through the task coordinator.
@MainActor
struct TaskRoutingTests {
    typealias Fixture = TaskCoordinatorTests.Fixture

    private func makeFixture() throws -> Fixture {
        let fixture = try Fixture()
        fixture.config.defaults = .init(agent: "claude", model: "claude-opus-5-5", effort: "high")
        return fixture
    }

    @Test(arguments: [true, false])
    func relaunchResumesOldRoutingWithAPickedWorkspaceOrWaitsForOne(hasWorkspace: Bool) async throws {
        let fixture = try makeFixture()
        let old = TaskRecord(
            createdAt: Date(),
            text: "Fix the composer",
            title: "Custom title",
            slug: "custom-slug",
            source: .cli,
            pinned: TaskFields(agent: "codex", model: "gpt-6.1-sol", effort: "medium", prompt: "Check the composer first."),
            workspaceID: hasWorkspace ? fixture.workspaceID : nil,
            setup: .routing
        )
        try fixture.coordinator.records.insert(old)
        let restored = fixture.makeCoordinator(records: TaskRecordStore(fileURL: fixture.recordsFile))
        fixture.replaceCoordinator(restored)
        restored.reconcileAfterLaunch()

        if hasWorkspace == false {
            #expect(fixture.record(old.id)?.setup == .needsWorkspace(reason: TaskCoordinator.noWorkspaceReason))
            #expect(fixture.taskSpaceIDs.isEmpty)
            try restored.setWorkspace(taskID: old.id, choice: .open(fixture.workspaceID))
        }
        await fixture.waitForSetup(old.id)
        let record = try #require(fixture.record(old.id))
        #expect(record.setup == .started)
        #expect(record.workspaceID == fixture.workspaceID)
        #expect(record.title == "Custom title")
        #expect(record.slug == "custom-slug")
        #expect(record.resolved?.agent == "codex")
        #expect(record.resolved?.model == "gpt-6.1-sol")
        #expect(record.resolved?.effort == "medium")
        let panelID = try #require(record.operation.taskSpace?.panelID)
        #expect(fixture.router.sentTextByPanelID[panelID]?.contains("Check the composer first.") == true)
    }

    @Test func relaunchOfOldRoutingWithAClosedWorkspaceOffersThePicker() throws {
        let fixture = try makeFixture()
        let closedID = UUID()
        let old = TaskRecord(
            createdAt: Date(), text: "Fix the composer", title: "Fix the composer", slug: "fix-the-composer",
            source: .cli, pinned: TaskFields(workspaceID: closedID), workspaceID: closedID, setup: .routing
        )
        try fixture.coordinator.records.insert(old)
        let restored = fixture.makeCoordinator(records: TaskRecordStore(fileURL: fixture.recordsFile))
        fixture.replaceCoordinator(restored)
        restored.reconcileAfterLaunch()

        #expect(fixture.record(old.id)?.setup == .needsWorkspace(reason: "The task's workspace closed. Pick a workspace."))
        #expect(fixture.taskSpaceIDs.isEmpty)
    }

    @Test func aTaskWithNoWorkspaceWaitsForThePick() async throws {
        let fixture = try makeFixture()
        let created = try await fixture.coordinator.create(TaskCreateRequest(text: "Fix the unread dot"))
        #expect(created.setup == .needsWorkspace(reason: TaskCoordinator.noWorkspaceReason))

        try fixture.coordinator.setWorkspace(taskID: created.id, choice: .open(fixture.workspaceID))
        await fixture.waitUntil("the task starts") { fixture.record(created.id)?.setup == .started }
        #expect(fixture.record(created.id)?.resolved?.agent == "claude")

        // The default agent and its settings are checked when the task is
        // made, not after the pick.
        do {
            _ = try await fixture.coordinator.create(TaskCreateRequest(text: "bad model", model: "two words"))
            Issue.record("a bad model was accepted without a workspace")
        } catch {
            #expect(error.localizedDescription.contains("--model expects a provider model ID"))
        }

        // Without a default agent, the task takes the first
        // installed agent, with that agent's own model and effort.
        fixture.config.defaults = .init(model: "claude-opus-5-5", effort: "high")
        let unnamed = try await fixture.coordinator.create(TaskCreateRequest(text: "no agent"))
        #expect(unnamed.setup == .needsWorkspace(reason: TaskCoordinator.noWorkspaceReason))
        try fixture.coordinator.setWorkspace(taskID: unnamed.id, choice: .open(fixture.workspaceID))
        await fixture.waitUntil("the task with no agent starts") { fixture.record(unnamed.id)?.setup == .started }
        let started = try #require(fixture.record(unnamed.id))
        #expect(started.resolved?.agent == "claude")
        #expect(started.resolved?.model == nil)
        #expect(started.resolved?.effort == nil)
    }

    @Test func aFailedWorkspacePickClearsTheOldProjectAndRetryUsesTheNewOne() async throws {
        let fixture = try makeFixture()
        let previous = TaskRecord(
            createdAt: Date(), text: "Fix the composer", title: "Fix the composer", slug: "fix-the-composer",
            source: .cli, workspaceID: fixture.workspaceID, projectRoot: fixture.projectRoot,
            setup: .setupFailed(reason: "The agent did not start.")
        )
        try fixture.coordinator.records.insert(previous)

        let otherRoot = fixture.root.appendingPathComponent("other", isDirectory: true)
        try FileManager.default.createDirectory(at: otherRoot, withIntermediateDirectories: true)
        fixture.configError = TasksConfigParseError(line: 1, message: "unknown setting")
        try fixture.coordinator.setWorkspace(taskID: previous.id, choice: .directory(otherRoot.path))

        let failed = try #require(fixture.record(previous.id))
        #expect(failed.workspaceID != fixture.workspaceID)
        #expect(failed.projectRoot == nil)
        #expect(failed.setup == .setupFailed(reason: "tasks.toml line 1: unknown setting"))

        fixture.configError = nil
        try fixture.coordinator.retry(taskID: previous.id)
        await fixture.waitForSetup(previous.id)
        let started = try #require(fixture.record(previous.id))
        #expect(started.setup == .started)
        #expect(started.workspaceID == failed.workspaceID)
        #expect(started.projectRoot == otherRoot.path)
    }

    /// A project the user names is found among the directories Toastty
    /// knows, then among the git repositories next to them. Each directory
    /// shows once, under the first source that has it.
    @Test func projectMatchesFindKnownDirectoriesThenTheirSiblings() async throws {
        let fixture = try makeFixture()
        let fileManager = FileManager.default
        func repository(_ path: String, linked: Bool = false) throws -> String {
            let directory = fixture.root.appendingPathComponent(path, isDirectory: true)
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            let git = directory.appendingPathComponent(".git")
            if linked {
                fileManager.createFile(atPath: git.path, contents: Data("gitdir: /elsewhere\n".utf8))
            } else {
                try fileManager.createDirectory(at: git, withIntermediateDirectories: true)
            }
            return directory.path
        }
        // Next to the open project, fixture.root/project.
        let billing = try repository("billing-service")
        _ = try repository("project-fix-dot", linked: true)
        try fileManager.createDirectory(at: fixture.root.appendingPathComponent("notes"), withIntermediateDirectories: true)
        let api = try repository("api")
        // A recently closed project in another parent directory, with a
        // repository of the same name as one above next to it.
        let controlPlane = try repository("services/control-plane")
        let otherAPI = try repository("services/api")
        let recent = RecentWorkspace(id: UUID(), title: "Control Plane", rootDirectory: controlPlane, closedAt: Date())
        fixture.recentWorkspaces.record(recent)
        // A tasks.toml root, and the same directory again.
        let infra = try repository("ops/infra")
        fixture.config.workspaces = [
            TasksConfig.Workspace(path: infra),
            TasksConfig.Workspace(path: controlPlane),
        ]

        // The open project again: as recent, and as a second workspace
        // under another title. Each title matches; the directory shows once.
        fixture.recentWorkspaces.record(RecentWorkspace(id: UUID(), title: "toastty", rootDirectory: fixture.projectRoot, closedAt: Date()))
        let windowID = try #require(fixture.store.state.windows.first?.id)
        _ = fixture.store.send(.createWorkspace(windowID: windowID, title: "Payments", activate: false))
        let payments = try #require(fixture.store.state.workspacesByID.values.first { $0.title == "Payments" })
        _ = fixture.store.send(.setWorkspaceRootDirectory(workspaceID: payments.id, rootDirectory: fixture.projectRoot))
        // A repository whose folder starts with a dot.
        let dotfiles = try repository(".dotfiles")

        let coordinator: TaskCoordinator = fixture.coordinator
        #expect(coordinator.projectMatches(named: "toastty") == [TaskProjectMatch(
            title: "toastty", rootDirectory: fixture.projectRoot, source: .open, workspaceID: fixture.workspaceID
        )])
        #expect(coordinator.projectMatches(named: "payments") == [TaskProjectMatch(
            title: "Payments", rootDirectory: fixture.projectRoot, source: .open, workspaceID: payments.id
        )])
        #expect(coordinator.projectMatches(named: "dotfiles").map(\.rootDirectory) == [dotfiles])
        // Within a scope, only its open workspaces, and no siblings.
        #expect(coordinator.projectMatches(named: "toastty", workspaceScope: { $0 == payments.id }).isEmpty)
        #expect(coordinator.projectMatches(named: "payments", workspaceScope: { $0 == payments.id }).map(\.workspaceID) == [payments.id])
        #expect(coordinator.projectMatches(named: "billing service", workspaceScope: { _ in true }).isEmpty)
        #expect(coordinator.projectMatches(named: "PROJECT").map(\.source) == [.open])
        #expect(coordinator.projectMatches(named: "control_plane") == [TaskProjectMatch(
            title: "Control Plane", rootDirectory: controlPlane, source: .recent, recentWorkspaceID: recent.id
        )])
        #expect(coordinator.projectMatches(named: "infra") == [TaskProjectMatch(
            title: "infra", rootDirectory: infra, source: .config
        )])
        #expect(coordinator.projectMatches(named: "billing service") == [TaskProjectMatch(
            title: "billing-service", rootDirectory: billing, source: .sibling
        )])
        // Two repositories of one name: both, never one picked.
        #expect(Set(coordinator.projectMatches(named: "api").map(\.rootDirectory)) == [api, otherAPI])
        // A linked worktree, a folder that is not a repository, and an
        // unknown name match nothing.
        for name in ["project-fix-dot", "notes", "emptyos", " "] {
            #expect(coordinator.projectMatches(named: name).isEmpty, "\(name)")
        }

        // A project Toastty learns of later, here from a new task, makes
        // the repositories next to it siblings too.
        let elsewhere = try repository("clients/web")
        let neighbour = try repository("clients/mobile")
        #expect(coordinator.projectMatches(named: "mobile").isEmpty)
        let created = try await coordinator.create(TaskCreateRequest(text: "Fix the header", rootDirectory: elsewhere))
        await fixture.waitUntil("the task has its project") { fixture.record(created.id)?.projectRoot != nil }
        #expect(coordinator.projectMatches(named: "mobile") == [TaskProjectMatch(
            title: "mobile", rootDirectory: neighbour, source: .sibling
        )])
    }

    @Test func pickingARecentWorkspaceOpensItAgainAndStartsThere() async throws {
        let fixture = try makeFixture()
        let closedProject = fixture.root.appendingPathComponent("control-plane", isDirectory: true)
        try FileManager.default.createDirectory(at: closedProject.appendingPathComponent(".git"), withIntermediateDirectories: true)
        let recent = RecentWorkspace(id: UUID(), title: "control-plane", rootDirectory: closedProject.path, closedAt: Date())
        fixture.recentWorkspaces.record(recent)
        #expect(fixture.coordinator.workspaceChoices().recent == [recent])
        #expect(fixture.coordinator.workspaceChoices().open.map(\.title) == ["toastty"])

        let created = try await fixture.coordinator.create(TaskCreateRequest(text: "Rotate the relay key"))
        try fixture.coordinator.setWorkspace(taskID: created.id, choice: .recent(recent.id))
        await fixture.waitUntil("the task starts") { fixture.record(created.id)?.setup == .started }

        let record = try #require(fixture.record(created.id))
        let reopenedID = try #require(record.workspaceID)
        #expect(reopenedID != fixture.workspaceID)
        let reopened = try #require(fixture.store.state.workspacesByID[reopenedID])
        #expect(reopened.title == "control-plane")
        #expect(reopened.rootDirectory == closedProject.path)
        #expect(reopened.parentWorkspaceID == nil)
        #expect(record.projectRoot == closedProject.path)
        let taskSpaceID = try #require(record.taskSpaceWorkspaceID)
        #expect(fixture.store.state.workspacesByID[taskSpaceID]?.parentWorkspaceID == reopenedID)
        // Focus stays where the user was.
        #expect(fixture.store.selectedWorkspace?.id == fixture.workspaceID)

        // Now open, the project is no longer offered as recent, and
        // picking it again uses the open workspace.
        #expect(fixture.coordinator.workspaceChoices().recent.isEmpty)
        let second = try await fixture.coordinator.create(TaskCreateRequest(text: "Second relay task"))
        try fixture.coordinator.setWorkspace(taskID: second.id, choice: .recent(recent.id))
        #expect(fixture.record(second.id)?.workspaceID == reopenedID)
    }

}

/// The last closed top-level workspaces, recorded from store actions.
@MainActor
struct RecentWorkspacesStoreTests {
    private func temporaryFile() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("toastty-recent-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("recent-workspaces.json")
    }

    @Test func closingAWorkspaceOrItsLastTabRecordsItButNotASubspace() throws {
        let store = AppStore(persistTerminalFontPreference: false)
        let recents = RecentWorkspacesStore.inMemory()
        recents.observe(store, now: { Date(timeIntervalSince1970: 1_000) })
        let windowID = try #require(store.state.windows.first?.id)
        func makeWorkspace(_ title: String, root: String) throws -> WorkspaceState {
            _ = store.send(.createWorkspace(windowID: windowID, title: title, activate: false))
            let workspace = try #require(store.state.workspacesByID.values.first { $0.title == title })
            _ = store.send(.setWorkspaceRootDirectory(workspaceID: workspace.id, rootDirectory: root))
            return workspace
        }
        let controlPlane = try makeWorkspace("control-plane", root: "/tmp/control-plane")
        let subspace = try makeWorkspace("task-space", root: "/tmp/task-space")
        _ = store.send(.setWorkspaceRootDirectory(workspaceID: subspace.id, rootDirectory: nil))
        _ = store.send(.setWorkspaceParent(workspaceID: subspace.id, parentWorkspaceID: controlPlane.id, spawningSessionID: nil))

        _ = store.send(.closeWorkspace(workspaceID: subspace.id))
        #expect(recents.items.isEmpty)
        _ = store.send(.closeWorkspace(workspaceID: controlPlane.id))
        #expect(recents.items == [RecentWorkspace(
            id: controlPlane.id,
            title: "control-plane",
            rootDirectory: "/tmp/control-plane",
            closedAt: Date(timeIntervalSince1970: 1_000)
        )])

        // Closing a workspace's last tab removes it too.
        let website = try makeWorkspace("website", root: "/tmp/website")
        _ = store.send(.closeWorkspaceTab(workspaceID: website.id, tabID: try #require(website.tabIDs.first)))
        #expect(store.state.workspacesByID[website.id] == nil)
        #expect(recents.items.map(\.title) == ["website", "control-plane"])
    }

    @Test func entriesAreNewestFirstOnePerRootAndSurviveARelaunch() throws {
        let file = temporaryFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let recents = RecentWorkspacesStore(fileURL: file, maxItems: 3, persistDebounceInterval: 0)
        let older = RecentWorkspace(id: UUID(), title: "api", rootDirectory: "/tmp/api", closedAt: Date(timeIntervalSince1970: 1))
        recents.record(older)
        for index in 0..<3 {
            recents.record(RecentWorkspace(id: UUID(), title: "p\(index)", rootDirectory: "/tmp/p\(index)", closedAt: Date(timeIntervalSince1970: 10)))
        }
        let newerAPI = RecentWorkspace(id: UUID(), title: "api again", rootDirectory: "/tmp/api/", closedAt: Date(timeIntervalSince1970: 20))
        recents.record(newerAPI)
        #expect(recents.items.map(\.title) == ["api again", "p2", "p1"])
        recents.flushForTesting()

        let relaunched = RecentWorkspacesStore(fileURL: file, maxItems: 3)
        #expect(relaunched.items == recents.items)
    }
}
