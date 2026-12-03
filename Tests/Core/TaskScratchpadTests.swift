import CoreState
import Foundation
import Testing

/// A task's Scratchpads on its record, the preview over a window's
/// workspace, and the coordinator's copy of a task's Scratchpad.
struct TaskScratchpadTests {
    private func scratchpad(_ title: String, _ documentID: UUID = UUID()) -> TaskScratchpad {
        TaskScratchpad(documentID: documentID, title: title)
    }

    private func panel(_ title: String, documentID: UUID, revision: Int = 1) -> WebPanelState {
        WebPanelState(definition: .scratchpad, title: title, scratchpad: ScratchpadState(documentID: documentID, revision: revision))
    }

    /// A window with two workspaces; the first is selected.
    private func state() -> (AppState, windowID: UUID, workspaceIDs: [UUID]) {
        let windowID = UUID()
        let workspaces = [WorkspaceState.bootstrap(title: "one"), WorkspaceState.bootstrap(title: "two")]
        let state = AppState(
            windows: [WindowState(
                id: windowID, frame: CGRectCodable(x: 0, y: 0, width: 1200, height: 800),
                workspaceIDs: workspaces.map(\.id), selectedWorkspaceID: workspaces[0].id
            )],
            workspacesByID: Dictionary(uniqueKeysWithValues: workspaces.map { ($0.id, $0) }),
            selectedWindowID: windowID,
            configuredTerminalFontPoints: nil
        )
        return (state, windowID, workspaces.map(\.id))
    }

    /// The order is the order in which the task got them, whatever the
    /// order of the tabs; a title follows the panel, and a closed one goes.
    @Test func theListKeepsItsOrderAndFollowsTheSpace() {
        let options = scratchpad("Options"), report = scratchpad("Report"), notes = scratchpad("Notes")
        let renamed = scratchpad("Verification report", report.documentID)
        #expect(TaskScratchpad.updated([], shown: [options, report]) == [options, report])
        #expect(TaskScratchpad.updated([options, report], shown: [notes, renamed, options]) == [options, renamed, notes])
        #expect(TaskScratchpad.updated([options, report], shown: [report]) == [report])
        #expect(TaskScratchpad.updated([options], shown: []) == [])
    }

    @Test func aWorkspaceNamesEachScratchpadItShowsOnce() throws {
        var (state, _, workspaceIDs) = state()
        let report = UUID(), options = UUID()
        for web in [panel("Report", documentID: report), panel("Options", documentID: options), panel("Report", documentID: report)] {
            #expect(AppReducer.reduce(action: .createWebPanel(workspaceID: workspaceIDs[0], panel: web, placement: .rightPanel), state: &state))
        }
        let workspace = try #require(state.workspacesByID[workspaceIDs[0]])
        #expect(Set(workspace.scratchpads) == [scratchpad("Report", report), scratchpad("Options", options)])
        #expect(workspace.scratchpads.count == 2)
        #expect(workspace.scratchpadPanel(documentID: options)?.title == "Options")
        #expect(workspace.scratchpadPanel(documentID: UUID()) == nil)
    }

    @Test func leavingTheWorkspaceClosesThePreviewAndARelaunchOpensNone() throws {
        let preview = ScratchpadPreview(taskID: UUID(), documentID: UUID(), title: "Report")
        var (state, windowID, workspaceIDs) = state()
        #expect(AppReducer.reduce(action: .setScratchpadPreview(windowID: windowID, preview: preview), state: &state))
        #expect(state.windows[0].workspaceIsCovered)
        #expect(AppReducer.reduce(action: .setScratchpadPreview(windowID: windowID, preview: preview), state: &state) == false)

        let saved = try JSONDecoder().decode(WindowState.self, from: JSONEncoder().encode(state.windows[0]))
        #expect(saved.scratchpadPreview == nil)
        #expect(saved.workspaceIsCovered == false)

        #expect(AppReducer.reduce(action: .selectWorkspace(windowID: windowID, workspaceID: workspaceIDs[1]), state: &state))
        #expect(state.windows[0].scratchpadPreview == nil)

        _ = AppReducer.reduce(action: .setScratchpadPreview(windowID: windowID, preview: preview), state: &state)
        #expect(AppReducer.reduce(action: .setTasksViewShown(windowID: windowID, shown: true), state: &state))
        #expect(state.windows[0].scratchpadPreview == nil)
        // A preview can open over the Tasks view, which shows again after it.
        _ = AppReducer.reduce(action: .setScratchpadPreview(windowID: windowID, preview: preview), state: &state)
        #expect(AppReducer.reduce(action: .setScratchpadPreview(windowID: windowID, preview: nil), state: &state))
        #expect(state.windows[0].showsTasksView)
    }

    /// The coordinator's tab for a task's Scratchpad shows each new
    /// revision. A copy in any other workspace stays as it is.
    @Test func theCoordinatorsCopyFollowsTheTasksScratchpad() throws {
        var (state, _, workspaceIDs) = state()
        let document = UUID()
        let third = WorkspaceState.bootstrap(title: "three")
        state.workspacesByID[third.id] = third
        state.windows[0].workspaceIDs.append(third.id)
        state.workspacesByID[workspaceIDs[1]]?.isCoordinator = true
        for id in workspaceIDs + [third.id] {
            #expect(AppReducer.reduce(
                action: .createWebPanel(workspaceID: id, panel: panel("Report", documentID: document), placement: .rightPanel), state: &state
            ))
        }
        func shown(_ workspaceID: UUID) -> (title: String, revision: Int)? {
            state.workspacesByID[workspaceID]?.scratchpadPanel(documentID: document).map { ($0.title, $0.scratchpad.revision) }
        }
        let taskPanel = try #require(state.workspacesByID[workspaceIDs[0]]?.scratchpadPanel(documentID: document)).panelID
        let link = ScratchpadSessionLink(sessionID: "task", agent: .claude, sourcePanelID: UUID(), sourceWorkspaceID: workspaceIDs[0])
        #expect(AppReducer.reduce(action: .updateScratchpadPanelState(
            panelID: taskPanel, scratchpad: ScratchpadState(documentID: document, sessionLink: link, revision: 2), title: "Verification report"
        ), state: &state))
        #expect(shown(workspaceIDs[1])?.revision == 2)
        #expect(shown(workspaceIDs[1])?.title == "Verification report")
        // The task's session stays bound to the task's own panel.
        #expect(state.workspacesByID[workspaceIDs[1]]?.scratchpadPanel(documentID: document)?.scratchpad.sessionLink == nil)
        #expect(shown(third.id)?.revision == 1)

        // The user edits the details on the coordinator's tab.
        let copy = try #require(state.workspacesByID[workspaceIDs[1]]?.scratchpadPanel(documentID: document)).panelID
        #expect(AppReducer.reduce(action: .updateScratchpadPanelState(
            panelID: copy, scratchpad: ScratchpadState(documentID: document, revision: 3), title: "Report of the dot"
        ), state: &state))
        #expect(shown(workspaceIDs[0])?.revision == 3)
        #expect(shown(workspaceIDs[0])?.title == "Report of the dot")
        #expect(state.workspacesByID[workspaceIDs[0]]?.scratchpadPanel(documentID: document)?.scratchpad.sessionLink == link)
    }
}
