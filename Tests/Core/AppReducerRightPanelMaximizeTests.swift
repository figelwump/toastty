import CoreState
import Foundation
import Testing

extension AppReducerTests {
    @Test
    func focusCommandMaximizesFocusedRightPanelAndRestoresDockedWidth() throws {
        var state = AppState.bootstrap()
        let reducer = AppReducer()
        let workspaceID = try #require(state.windows.first?.selectedWorkspaceID)
        let rightPanelID = try createRightPanelBrowser(workspaceID: workspaceID, state: &state, reducer: reducer)
        #expect(reducer.send(.setRightAuxPanelWidth(workspaceID: workspaceID, width: 500), state: &state))
        #expect(reducer.send(.focusRightAuxPanel(workspaceID: workspaceID, panelID: rightPanelID), state: &state))

        #expect(reducer.send(.toggleFocusedPanelMode(workspaceID: workspaceID), state: &state))
        var workspace = try #require(state.workspacesByID[workspaceID])
        #expect(workspace.rightAuxPanelMaximized)
        #expect(workspace.singlePanelViewActive)
        #expect(workspace.focusedPanelModeActive == false)
        #expect(workspace.rightAuxPanel.focusedPanelID == rightPanelID)
        #expect(workspace.rightAuxPanel.width == 500)

        #expect(reducer.send(.toggleFocusedPanelMode(workspaceID: workspaceID), state: &state))
        workspace = try #require(state.workspacesByID[workspaceID])
        #expect(workspace.rightAuxPanelMaximized == false)
        #expect(workspace.singlePanelViewActive == false)
        #expect(workspace.rightAuxPanel.isVisible)
        #expect(workspace.rightAuxPanel.width == 500)
        #expect(workspace.rightAuxPanel.hasCustomWidth)
        #expect(workspace.rightAuxPanel.focusedPanelID == rightPanelID)

        try StateValidator.validate(state)
    }

    @Test
    func focusCommandWithMainAreaFocusedStillFocusesMainPanel() throws {
        var state = AppState.bootstrap()
        let reducer = AppReducer()
        let workspaceID = try #require(state.windows.first?.selectedWorkspaceID)
        let mainPanelID = try #require(state.workspacesByID[workspaceID]?.focusedPanelID)
        _ = try createRightPanelBrowser(workspaceID: workspaceID, state: &state, reducer: reducer)
        #expect(reducer.send(.focusPanel(workspaceID: workspaceID, panelID: mainPanelID), state: &state))

        #expect(reducer.send(.toggleFocusedPanelMode(workspaceID: workspaceID), state: &state))
        let workspace = try #require(state.workspacesByID[workspaceID])
        #expect(workspace.focusedPanelModeActive)
        #expect(workspace.rightAuxPanel.isMaximized == false)

        try StateValidator.validate(state)
    }

    @Test
    func maximizeButtonLeavesFocusModeAndNeedsAnOpenTab() throws {
        var state = AppState.bootstrap()
        let reducer = AppReducer()
        let workspaceID = try #require(state.windows.first?.selectedWorkspaceID)
        let mainPanelID = try #require(state.workspacesByID[workspaceID]?.focusedPanelID)

        // An empty right panel has nothing to maximize.
        #expect(reducer.send(.setRightAuxPanelVisibility(workspaceID: workspaceID, isVisible: true), state: &state))
        #expect(reducer.send(.toggleRightAuxPanelMaximized(workspaceID: workspaceID), state: &state) == false)

        let rightPanelID = try createRightPanelBrowser(workspaceID: workspaceID, state: &state, reducer: reducer)
        #expect(reducer.send(.focusPanel(workspaceID: workspaceID, panelID: mainPanelID), state: &state))
        #expect(reducer.send(.toggleFocusedPanelMode(workspaceID: workspaceID), state: &state))
        #expect(try #require(state.workspacesByID[workspaceID]).focusedPanelModeActive)

        #expect(reducer.send(.toggleRightAuxPanelMaximized(workspaceID: workspaceID), state: &state))
        let workspace = try #require(state.workspacesByID[workspaceID])
        #expect(workspace.focusedPanelModeActive == false)
        #expect(workspace.rightAuxPanelMaximized)
        #expect(workspace.rightAuxPanel.focusedPanelID == rightPanelID)

        try StateValidator.validate(state)
    }

    @Test
    func maximizeEndsWhenPanelHidesOrLastTabCloses() throws {
        var state = AppState.bootstrap()
        let reducer = AppReducer()
        let workspaceID = try #require(state.windows.first?.selectedWorkspaceID)
        _ = try createRightPanelBrowser(workspaceID: workspaceID, state: &state, reducer: reducer)

        #expect(reducer.send(.toggleRightAuxPanelMaximized(workspaceID: workspaceID), state: &state))
        #expect(reducer.send(.toggleRightAuxPanel(workspaceID: workspaceID), state: &state))
        #expect(try #require(state.workspacesByID[workspaceID]).rightAuxPanel.isMaximized == false)
        #expect(reducer.send(.toggleRightAuxPanel(workspaceID: workspaceID), state: &state))
        var workspace = try #require(state.workspacesByID[workspaceID])
        #expect(workspace.rightAuxPanel.isVisible)
        #expect(workspace.rightAuxPanelMaximized == false)

        #expect(reducer.send(.toggleRightAuxPanelMaximized(workspaceID: workspaceID), state: &state))
        let tabID = try #require(workspace.rightAuxPanel.activeTabID)
        #expect(reducer.send(.closeRightAuxPanelTab(workspaceID: workspaceID, tabID: tabID), state: &state))
        workspace = try #require(state.workspacesByID[workspaceID])
        #expect(workspace.rightAuxPanel.isVisible)
        #expect(workspace.rightAuxPanel.isMaximized == false)

        try StateValidator.validate(state)
    }

    @Test
    func maximizeEndsWhenMainAreaTakesFocusAndSurvivesNewRightTabs() throws {
        var state = AppState.bootstrap()
        let reducer = AppReducer()
        let workspaceID = try #require(state.windows.first?.selectedWorkspaceID)
        let mainPanelID = try #require(state.workspacesByID[workspaceID]?.focusedPanelID)
        _ = try createRightPanelBrowser(workspaceID: workspaceID, state: &state, reducer: reducer)
        #expect(reducer.send(.toggleRightAuxPanelMaximized(workspaceID: workspaceID), state: &state))

        // A second right-panel tab keeps the panel maximized.
        let secondPanelID = try createRightPanelBrowser(workspaceID: workspaceID, state: &state, reducer: reducer)
        var workspace = try #require(state.workspacesByID[workspaceID])
        #expect(workspace.rightAuxPanelMaximized)
        #expect(workspace.rightAuxPanel.activePanelID == secondPanelID)

        #expect(reducer.send(.focusSlot(workspaceID: workspaceID, direction: .left), state: &state))
        workspace = try #require(state.workspacesByID[workspaceID])
        #expect(workspace.focusedPanelID == mainPanelID)
        #expect(workspace.rightAuxPanel.focusedPanelID == nil)
        #expect(workspace.rightAuxPanel.isMaximized == false)
        #expect(workspace.rightAuxPanel.isVisible)

        #expect(reducer.send(.toggleRightAuxPanelMaximized(workspaceID: workspaceID), state: &state))
        #expect(reducer.send(.splitFocusedSlot(workspaceID: workspaceID, orientation: .horizontal), state: &state))
        workspace = try #require(state.workspacesByID[workspaceID])
        #expect(workspace.rightAuxPanel.isMaximized == false)

        try StateValidator.validate(state)
    }

    @Test
    func maximizedRightPanelHidesMainPanelsAndIsNotSaved() throws {
        var state = AppState.bootstrap()
        let reducer = AppReducer()
        let workspaceID = try #require(state.windows.first?.selectedWorkspaceID)
        let mainPanelID = try #require(state.workspacesByID[workspaceID]?.focusedPanelID)
        let rightPanelID = try createRightPanelBrowser(workspaceID: workspaceID, state: &state, reducer: reducer)
        #expect(reducer.send(.toggleRightAuxPanelMaximized(workspaceID: workspaceID), state: &state))

        let workspace = try #require(state.workspacesByID[workspaceID])
        #expect(workspace.panelIsDisplayedInSelectedTab(rightPanelID))
        #expect(workspace.panelIsDisplayedInSelectedTab(mainPanelID) == false)

        let data = try JSONEncoder().encode(workspace.rightAuxPanel)
        let decoded = try JSONDecoder().decode(RightAuxPanelState.self, from: data)
        #expect(decoded.isMaximized == false)
        #expect(decoded.isVisible)
        #expect(decoded.width == workspace.rightAuxPanel.width)
    }

    @Test
    func reopeningClosedSplitEndsMaximizeAndResizeKeepsDockedWidth() throws {
        var state = AppState.bootstrap()
        let reducer = AppReducer()
        let workspaceID = try #require(state.windows.first?.selectedWorkspaceID)
        #expect(reducer.send(.splitFocusedSlot(workspaceID: workspaceID, orientation: .horizontal), state: &state))
        let closedPanelID = try #require(state.workspacesByID[workspaceID]?.focusedPanelID)
        #expect(reducer.send(.closePanel(panelID: closedPanelID), state: &state))
        _ = try createRightPanelBrowser(workspaceID: workspaceID, state: &state, reducer: reducer)
        #expect(reducer.send(.setRightAuxPanelWidth(workspaceID: workspaceID, width: 500), state: &state))
        #expect(reducer.send(.toggleRightAuxPanelMaximized(workspaceID: workspaceID), state: &state))

        // Keyboard resize with the right panel focused would change the width restore returns to.
        #expect(reducer.send(.resizeFocusedSlotSplit(workspaceID: workspaceID, direction: .left, amount: 25), state: &state) == false)
        var workspace = try #require(state.workspacesByID[workspaceID])
        #expect(workspace.rightAuxPanel.width == 500)
        #expect(workspace.rightAuxPanelMaximized)

        #expect(reducer.send(.reopenLastClosedPanel(workspaceID: workspaceID), state: &state))
        workspace = try #require(state.workspacesByID[workspaceID])
        #expect(workspace.rightAuxPanel.isMaximized == false)
        #expect(workspace.rightAuxPanel.focusedPanelID == nil)
        #expect(workspace.panelIsDisplayedInSelectedTab(try #require(workspace.focusedPanelID)))

        try StateValidator.validate(state)
    }

    private func createRightPanelBrowser(
        workspaceID: UUID,
        state: inout AppState,
        reducer: AppReducer
    ) throws -> UUID {
        #expect(
            reducer.send(
                .createWebPanel(
                    workspaceID: workspaceID,
                    panel: WebPanelState(definition: .browser, title: "Docs"),
                    placement: .rightPanel
                ),
                state: &state
            )
        )
        return try #require(state.workspacesByID[workspaceID]?.rightAuxPanel.activePanelID)
    }
}
