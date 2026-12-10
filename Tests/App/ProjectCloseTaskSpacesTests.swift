import CoreState
import Foundation
import Testing
@testable import ToasttyApp

/// Closing a project's workspace from the Close Workspace dialog, through
/// the task coordinator, board, store and reducer, with the start-work
/// fixture's fake agents.
///
/// Failure modes: a finished task space staying as a top-level workspace,
/// a task space with open work, a working agent or an unsaved document
/// closing, and a workspace outside the project closing.
@MainActor
struct ProjectCloseTaskSpacesTests {
    typealias Fixture = TaskStartWorkTests.Fixture

    /// `gh` that never answers, so stages come from links and the record.
    private struct OfflineGitHub: WorkspaceMergeCommandRunning {
        func run(arguments: [String], directory: String, timeout: TimeInterval) async -> WorkspaceMergeCommandResult {
            WorkspaceMergeCommandResult(exitCode: 1, stdout: "", stderr: "offline", failure: nil)
        }
    }

    @Test func closingAProjectClosesOnlyItsFinishedQuietTaskSpaces() async throws {
        let fixture = try Fixture()
        let sessions = SessionRuntimeStore()
        let board = TaskBoardStore(
            coordinator: fixture.coordinator,
            store: fixture.store,
            sessionRuntimeStore: sessions,
            pullRequests: PullRequestStateCache(runner: OfflineGitHub()),
            refreshInterval: nil,
            releaseCheckInterval: nil
        )
        fixture.coordinator.board = board
        sessions.taskCoordinator = fixture.coordinator
        let store = fixture.store
        let windowID = try #require(store.state.windows.first?.id)

        let finished = try await fixture.startedTask()
        let finishedButWorking = try await fixture.startedTask()
        let open = try await fixture.startedTask()
        let finishedWithDraft = try await fixture.startedTask()
        for task in [finished, finishedButWorking, finishedWithDraft] {
            try fixture.coordinator.markDone(taskID: task.id)
        }
        let finishedSpace = try #require(finished.taskSpaceWorkspaceID)
        let workingSpace = try #require(finishedButWorking.taskSpaceWorkspaceID)
        let openSpace = try #require(open.taskSpaceWorkspaceID)
        let draftSpace = try #require(finishedWithDraft.taskSpaceWorkspaceID)
        #expect(store.state.subspaceWorkspaceIDs(of: fixture.workspaceID).count == 4)

        // An agent works again in one finished task space.
        sessions.startSession(
            sessionID: "busy", agent: .claude,
            panelID: try #require(store.state.workspacesByID[workingSpace]?.focusedPanelID),
            windowID: windowID, workspaceID: workingSpace, codexStatusTrackingSource: .externallyReported,
            cwd: fixture.repository.project, repoRoot: fixture.repository.project, at: Date()
        )
        sessions.updateStatus(sessionID: "busy", status: SessionStatus(kind: .working, summary: "working"), at: Date())

        let split = board.projectCloseTaskSpaces(of: fixture.workspaceID) { $0 == draftSpace }
        #expect(split.closing == [finishedSpace])
        #expect(Set(split.staying) == [workingSpace, openSpace, draftSpace])
        // No task here has a worktree, so the dialog does not mention one.
        #expect(split.removesMergedWorktrees == false)

        // A workspace outside the project never closes, even when listed.
        #expect(store.send(.createWorkspace(windowID: windowID, title: "Other project", activate: false)))
        let otherProject = try #require(store.state.windows.first?.workspaceIDs.last)
        #expect(store.confirmWorkspaceClose(
            windowID: windowID,
            workspaceID: fixture.workspaceID,
            closingTaskSpaceIDs: split.closing + [otherProject]
        ))

        #expect(store.state.workspacesByID[fixture.workspaceID] == nil)
        #expect(store.state.workspacesByID[finishedSpace] == nil)
        #expect(store.state.workspacesByID[otherProject] != nil)
        for space in [workingSpace, openSpace, draftSpace] {
            #expect(store.state.workspacesByID[space] != nil)
            #expect(store.state.workspacesByID[space]?.parentWorkspaceID == nil)
        }
        // The finished task stays in the Tasks view.
        #expect(board.items().first { $0.taskID == finished.id }?.stage == .done)
    }
}
