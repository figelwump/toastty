import AppKit
import CoreState
import Foundation
import RemoteProtocol

/// A card's shortcut to one of its task's Scratchpads, and the preview that
/// it opens beside the dock.
extension CoordinatorController {
    /// Opens a task's Scratchpad for reading, also when the task's space is
    /// closed. The full view opens it as a tab of the coordinator's own
    /// right panel. The dock has no panel of its own: a preview covers the
    /// workspace beside it. Returns false when Toastty no longer has the
    /// document; a task whose space is closed then loses it, since no panel
    /// can bring it back.
    @discardableResult
    func openTaskScratchpad(
        _ scratchpad: RemoteTaskScratchpad,
        taskID: UUID,
        from host: CoordinatorChatModel.Host
    ) -> Bool {
        guard let location, let documents = scratchpadDocuments else { return false }
        let path = documents.documentURL(for: scratchpad.documentID).path
        guard FileManager.default.fileExists(atPath: path) else {
            ToasttyLog.info("A card's Scratchpad is gone", category: .tasks, metadata: [
                "task_id": taskID.uuidString,
                "document_id": scratchpad.documentID.uuidString,
            ])
            sessionRuntimeStore.taskCoordinator?.records.update(id: taskID) { record in
                record.scratchpads?.removeAll { $0.documentID == scratchpad.documentID }
            }
            return false
        }
        ToasttyLog.info("Opened a task's Scratchpad from a card in the coordinator chat", category: .tasks, metadata: [
            "task_id": taskID.uuidString,
            "document_id": scratchpad.documentID.uuidString,
            "host": host == .dock ? "dock" : "panel",
        ])
        switch host {
        case .panel:
            let item = RecentRightPanelItem(
                id: .scratchpad(documentID: scratchpad.documentID), title: scratchpad.title,
                detail: "Scratchpad", updatedAt: Date()
            )
            guard store.openRecentRightPanelItem(item, workspaceID: location.workspaceID, documentStore: documents) else {
                return false
            }
            // Focus mode gives the right panel no width, so it ends, as for
            // a link in the chat.
            _ = store.send(.exitFocusedPanelMode(workspaceID: location.workspaceID))
        case .dock:
            if store.window(id: location.windowID)?.scratchpadPreview == nil {
                let responder = Self.appWindow(location.windowID)?.firstResponder
                if let editor = responder as? NSTextView, editor.isFieldEditor {
                    // A text field edits through its window's one editor.
                    responderBeforeScratchpadPreview = editor.delegate as? NSControl
                } else {
                    responderBeforeScratchpadPreview = responder
                }
            }
            _ = store.send(.setScratchpadPreview(
                windowID: location.windowID,
                preview: ScratchpadPreview(taskID: taskID, documentID: scratchpad.documentID, title: scratchpad.title)
            ))
        }
        return true
    }

    /// Esc, the close button or a click beside the preview: the workspace is
    /// as the user left it, and so is the keyboard. Returns whether one
    /// showed.
    @discardableResult
    func closeScratchpadPreview(windowID: UUID) -> Bool {
        guard let window = store.window(id: windowID), window.scratchpadPreview != nil else { return false }
        _ = store.send(.setScratchpadPreview(windowID: windowID, preview: nil))
        let previous = responderBeforeScratchpadPreview
        responderBeforeScratchpadPreview = nil
        guard let appWindow = Self.appWindow(windowID) else { return true }
        // The user can have moved the keyboard to the dock's field since.
        guard appWindow.firstResponder === appWindow || appWindow.firstResponder is FocusAwareWKWebView else { return true }
        if let view = previous as? NSView, view.window === appWindow, appWindow.makeFirstResponder(view) {
            return true
        }
        if let workspaceID = window.selectedWorkspaceID {
            restoreWorkspaceKeyboard(workspaceID: workspaceID)
        }
        return true
    }

    /// A card's Merge started, or its Complete Task marked the task done:
    /// what a card's shortcut opened for the task closes, in each window.
    /// That is a preview, or a tab of the coordinator's own right panel. The
    /// panels of the task's own space stay.
    func closeTaskScratchpads(taskID: UUID) {
        for window in store.state.windows where window.scratchpadPreview?.taskID == taskID {
            closeScratchpadPreview(windowID: window.id)
        }
        guard let location, let workspace = store.state.workspacesByID[location.workspaceID],
              let scratchpads = sessionRuntimeStore.taskCoordinator?.records.record(id: taskID)?.scratchpads else { return }
        let documentIDs = Set(scratchpads.map(\.documentID))
        for tab in workspace.orderedTabs.flatMap(\.rightAuxPanel.orderedTabs) {
            guard case .web(let web) = tab.panelState, let scratchpad = web.scratchpad,
                  documentIDs.contains(scratchpad.documentID) else { continue }
            _ = store.send(.closeRightAuxPanelTab(workspaceID: location.workspaceID, tabID: tab.id))
        }
    }

    /// Open task in the preview: the task's space, with the Scratchpad
    /// selected in it, and the chat still beside it in the dock. A task
    /// whose space is closed shows in the Tasks view, as for its link.
    func openTask(of preview: ScratchpadPreview, windowID: UUID) {
        responderBeforeScratchpadPreview = nil
        _ = store.send(.setScratchpadPreview(windowID: windowID, preview: nil))
        guard let coordinator = sessionRuntimeStore.taskCoordinator else { return }
        guard let workspaceID = coordinator.records.record(id: preview.taskID)?.taskSpaceWorkspaceID,
              let workspace = store.state.workspacesByID[workspaceID] else {
            coordinator.board?.showTasksView(
                windowID: windowID, selecting: .task(preview.taskID), store: store, source: .ui("coordinator_scratchpad_preview")
            )
            return
        }
        if let panel = workspace.scratchpadPanel(documentID: preview.documentID),
           store.focusPanel(containing: panel.panelID) {
            // Focusing a panel of the selected workspace leaves the Tasks
            // view over it.
            if let owner = store.state.workspaceSelection(containingWorkspaceID: workspaceID)?.windowID {
                _ = store.send(.setTasksViewShown(windowID: owner, shown: false))
            }
            // Focus mode gives the right panel no width, so it ends.
            if workspace.rightAuxPanelTabLocation(containingPanelID: panel.panelID) != nil {
                _ = store.send(.exitFocusedPanelMode(workspaceID: workspaceID))
            }
            return
        }
        openTaskSpaceFromChat(workspaceID: workspaceID, fallbackWindowID: windowID)
    }

    private static func appWindow(_ windowID: UUID) -> NSWindow? {
        NSApp?.windows.first { $0.identifier?.rawValue == windowID.uuidString }
    }
}
