@testable import ToasttyApp
import AppKit
import CoreState
import Foundation
import RemoteProtocol
import Testing
import WebKit

/// Where a card's shortcut to a task's Scratchpad opens on the Mac: a tab
/// of the coordinator's own right panel in the full view, and a preview over
/// the workspace beside the dock. Also what closes the preview, and where
/// the keyboard goes then.
@MainActor
@Suite(.serialized)
struct CoordinatorScratchpadTests {
    @MainActor
    private final class Fixture {
        let chat: CoordinatorChatFixture
        let keys: CoordinatorChatTextSizeTests.Keys
        let board: TaskBoardStore
        let documents: ScratchpadDocumentStore
        let taskID = UUID()
        let taskSpaceID: UUID
        let location: CoordinatorLocation
        private let directory: URL

        var store: AppStore { chat.store }
        var controller: CoordinatorController { chat.controller }
        var window: WindowState { get throws { try #require(store.window(id: location.windowID)) } }

        /// A task with an open task space beside the coordinator's
        /// workspace. The window shows another workspace, with the dock.
        init() throws {
            chat = try CoordinatorChatFixture()
            keys = try CoordinatorChatTextSizeTests.Keys(chat)
            directory = FileManager.default.temporaryDirectory.appendingPathComponent("task-scratchpads-\(UUID().uuidString)")
            documents = ScratchpadDocumentStore(directoryURL: directory)
            chat.controller.scratchpadDocuments = documents
            let store = chat.store
            location = try #require(store.state.coordinator)
            let before = Set(store.state.workspacesByID.keys)
            #expect(store.send(.createWorkspace(windowID: location.windowID, title: "task", activate: false)))
            taskSpaceID = try #require(Set(store.state.workspacesByID.keys).subtracting(before).first)
            var record = TaskRecord(id: taskID, createdAt: Date(), text: "task", title: "task", slug: "task", source: .cli, setup: .started)
            record.operation.taskSpace = .init(workspaceID: taskSpaceID, panelID: UUID())
            try keys.taskCoordinator.records.insert(record)
            #expect(store.send(.setWorkspaceTaskID(workspaceID: taskSpaceID, taskID: taskID)))
            board = TaskBoardStore(
                coordinator: keys.taskCoordinator, store: store,
                sessionRuntimeStore: chat.conversations.sessionRuntimeStore,
                pullRequests: PullRequestStateCache(runner: NoGitHub()),
                refreshInterval: nil, releaseCheckInterval: nil
            )
            keys.taskCoordinator.board = board
            #expect(chat.controller.showDock(focusComposer: false))
        }

        func publish(_ title: String) throws -> RemoteTaskScratchpad {
            let document = try documents.createDocument(title: title, content: "<p>\(title)</p>", sessionLink: nil)
            #expect(store.send(.createWebPanel(
                workspaceID: taskSpaceID,
                panel: WebPanelState(
                    definition: .scratchpad, title: title, scratchpad: ScratchpadState(documentID: document.documentID, revision: 1)
                ),
                placement: .rightPanel
            )))
            return RemoteTaskScratchpad(documentID: document.documentID, title: title)
        }

        func tearDown() {
            chat.tearDown()
            try? FileManager.default.removeItem(at: directory)
        }
    }

    @Test func theFullViewOpensATabInTheCoordinatorsRightPanel() throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        let report = try fixture.publish("Verification report")
        let options = try fixture.publish("Options")
        let coordinatorID = fixture.location.workspaceID
        func panel() throws -> RightAuxPanelState {
            try #require(fixture.store.state.workspacesByID[coordinatorID]?.selectedTab).rightAuxPanel
        }
        fixture.controller.openFullView()
        #expect(fixture.controller.openTaskScratchpad(report, taskID: fixture.taskID, from: .panel))
        #expect(fixture.controller.openTaskScratchpad(options, taskID: fixture.taskID, from: .panel))
        #expect(try panel().isVisible)
        #expect(try panel().activeTab?.panelState.scratchpadDocumentID == options.documentID)
        // A second click selects the tab that is there, also for a task
        // whose space closed since.
        #expect(fixture.store.send(.closeWorkspace(workspaceID: fixture.taskSpaceID)))
        #expect(fixture.controller.openTaskScratchpad(report, taskID: fixture.taskID, from: .panel))
        #expect(try panel().activeTab?.panelState.scratchpadDocumentID == report.documentID)
        #expect(try panel().orderedTabs.count == 2)
        #expect(try fixture.window.scratchpadPreview == nil)
        #expect(fixture.store.selectedWorkspaceID(in: fixture.location.windowID) == coordinatorID)
    }

    @Test func theDockOpensAPreviewThatLeavesTheWorkspaceAsItIs() throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        let report = try fixture.publish("Verification report")
        let windowID = fixture.location.windowID
        let workspaces = fixture.store.state.workspacesByID
        let selected = fixture.store.selectedWorkspaceID(in: windowID)

        #expect(fixture.controller.openTaskScratchpad(report, taskID: fixture.taskID, from: .dock))
        #expect(try fixture.window.scratchpadPreview
            == ScratchpadPreview(taskID: fixture.taskID, documentID: report.documentID, title: report.title))
        fixture.controller.closeScratchpadPreview(windowID: windowID)
        #expect(try fixture.window.scratchpadPreview == nil)
        #expect(fixture.store.state.workspacesByID == workspaces)
        #expect(fixture.store.selectedWorkspaceID(in: windowID) == selected)
        #expect(fixture.controller.dockShows(in: windowID))
    }

    /// Open task goes to the task's space, with the Scratchpad selected
    /// there. A task whose space is closed shows in the Tasks view.
    @Test func openTaskShowsTheScratchpadInTheTasksSpace() throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        let report = try fixture.publish("Verification report")
        _ = try fixture.publish("Options")
        let windowID = fixture.location.windowID
        func openTask() throws {
            #expect(fixture.controller.openTaskScratchpad(report, taskID: fixture.taskID, from: .dock))
            fixture.controller.openTask(of: try #require(try fixture.window.scratchpadPreview), windowID: windowID)
            #expect(try fixture.window.scratchpadPreview == nil)
        }
        func activeDocument() -> UUID? {
            fixture.store.state.workspacesByID[fixture.taskSpaceID]?.selectedTab?.rightAuxPanel.activeTab?.panelState.scratchpadDocumentID
        }
        #expect(activeDocument() != report.documentID)
        try openTask()
        #expect(fixture.store.selectedWorkspaceID(in: windowID) == fixture.taskSpaceID)
        #expect(activeDocument() == report.documentID)
        #expect(fixture.controller.dockShows(in: windowID))
        // The preview also closes over the task's own space.
        try openTask()
        #expect(fixture.store.selectedWorkspaceID(in: windowID) == fixture.taskSpaceID)

        // Also when the Tasks view covers that space.
        #expect(fixture.store.send(.setTasksViewShown(windowID: windowID, shown: true)))
        try openTask()
        #expect(try fixture.window.showsTasksView == false)

        #expect(fixture.store.send(.closeWorkspace(workspaceID: fixture.taskSpaceID)))
        try openTask()
        #expect(try fixture.window.showsTasksView)
        #expect(fixture.board.selectionByWindowID[windowID] == .task(fixture.taskID))
    }

    /// The file of the document is gone: the click fails, so the chat can
    /// say so, and a task whose space is closed loses the shortcut.
    @Test func aScratchpadThatToasttyNoLongerHasDoesNotOpen() throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        let report = try fixture.publish("Verification report")
        let records = fixture.keys.taskCoordinator.records
        #expect(fixture.store.send(.closeWorkspace(workspaceID: fixture.taskSpaceID)))
        #expect(records.record(id: fixture.taskID)?.scratchpads?.map(\.documentID) == [report.documentID])
        try FileManager.default.removeItem(at: fixture.documents.documentURL(for: report.documentID))
        #expect(fixture.controller.openTaskScratchpad(report, taskID: fixture.taskID, from: .dock) == false)
        #expect(try fixture.window.scratchpadPreview == nil)
        #expect(records.record(id: fixture.taskID)?.scratchpads?.isEmpty == true)
        #expect(fixture.controller.openTaskScratchpad(report, taskID: fixture.taskID, from: .panel) == false)
    }

    // MARK: - The keyboard

    /// The window of the app, off screen: only which view has the keyboard
    /// matters.
    private func appWindow(_ windowID: UUID, _ views: NSView...) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 200), styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.identifier = NSUserInterfaceItemIdentifier(windowID.uuidString)
        let content = NSView(frame: window.contentLayoutRect)
        views.forEach(content.addSubview)
        window.contentView = content
        return window
    }

    @Test func closingThePreviewGivesTheKeyboardBack() throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        let report = try fixture.publish("Verification report")
        let options = try fixture.publish("Options")
        let windowID = fixture.location.windowID
        let terminal = NSTextView(frame: NSRect(x: 0, y: 0, width: 100, height: 20))
        let field = CoordinatorComposerTextView(frame: NSRect(x: 0, y: 40, width: 100, height: 20))
        let page = FocusAwareWKWebView(frame: NSRect(x: 0, y: 80, width: 100, height: 20), configuration: WKWebViewConfiguration())
        let address = NSTextField(frame: NSRect(x: 0, y: 120, width: 100, height: 20))
        let window = appWindow(windowID, terminal, field, page, address)
        defer { window.close() }

        #expect(window.makeFirstResponder(terminal))
        #expect(fixture.controller.openTaskScratchpad(report, taskID: fixture.taskID, from: .dock))
        #expect(window.makeFirstResponder(page))
        // Another shortcut, while the first preview shows.
        #expect(fixture.controller.openTaskScratchpad(options, taskID: fixture.taskID, from: .dock))
        fixture.controller.closeScratchpadPreview(windowID: windowID)
        #expect(window.firstResponder === terminal)

        // The user went on to write in the dock: the keyboard stays there.
        #expect(fixture.controller.openTaskScratchpad(report, taskID: fixture.taskID, from: .dock))
        #expect(window.makeFirstResponder(field))
        fixture.controller.closeScratchpadPreview(windowID: windowID)
        #expect(window.firstResponder === field)

        // A text field edits through the window's field editor.
        #expect(window.makeFirstResponder(address))
        #expect(fixture.controller.openTaskScratchpad(report, taskID: fixture.taskID, from: .dock))
        #expect(window.makeFirstResponder(page))
        fixture.controller.closeScratchpadPreview(windowID: windowID)
        #expect(address.currentEditor() != nil)
    }

    /// Closing a preview must not leave its web view behind.
    @Test func aScratchpadRuntimeEndsWithItsPreview() throws {
        weak var runtime: ScratchpadPanelRuntime?
        autoreleasepool {
            let shown = ScratchpadPanelRuntime(
                panelID: UUID(), documentStore: ScratchpadDocumentStore(directoryURL: FileManager.default.temporaryDirectory),
                metadataDidChange: { _, _, _ in }, interactionDidRequestFocus: { _ in }
            )
            runtime = shown
        }
        #expect(runtime == nil)
    }

    /// Esc closes the preview wherever the keyboard is, unless a text field
    /// needs the key. Without a preview, the app leaves Esc alone.
    @Test func escapeAndClosePanelCloseThePreview() throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        let report = try fixture.publish("Verification report")
        let windowID = fixture.location.windowID
        let interceptor = fixture.keys.interceptor
        let rename = NSTextView(frame: NSRect(x: 0, y: 0, width: 100, height: 20))
        let field = CoordinatorComposerTextView(frame: NSRect(x: 0, y: 40, width: 100, height: 20))
        let page = FocusAwareWKWebView(frame: NSRect(x: 0, y: 80, width: 100, height: 20), configuration: WKWebViewConfiguration())
        let window = appWindow(windowID, rename, field, page)
        defer { window.close() }
        func closes() -> Bool { interceptor.scratchpadPreviewWindowID(keyWindow: window, modalWindow: nil) == windowID }

        #expect(window.makeFirstResponder(page))
        #expect(closes() == false)
        #expect(fixture.controller.openTaskScratchpad(report, taskID: fixture.taskID, from: .dock))
        #expect(closes())
        #expect(window.makeFirstResponder(field))
        #expect(closes())
        field.setMarkedText("か", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 0, length: 0))
        #expect(closes() == false)
        field.unmarkText()
        #expect(window.makeFirstResponder(rename))
        #expect(closes() == false)
        #expect(interceptor.scratchpadPreviewWindowID(keyWindow: window, modalWindow: NSWindow()) == nil)
        #expect(interceptor.handle(.closeScratchpadPreview(windowID: windowID), appOwnedWindowID: windowID))
        #expect(try fixture.window.scratchpadPreview == nil)

        // Close Panel, from Command-W or a menu, closes the preview and not
        // the panel under it.
        let commands = FocusedPanelCommandController(
            store: fixture.store, runtimeRegistry: fixture.chat.conversations.terminalRuntimeRegistry,
            slotFocusRestoreCoordinator: SlotFocusRestoreCoordinator()
        )
        commands.closePreviewOverWorkspace = { [controller = fixture.controller] _ in controller.closeScratchpadPreview(windowID: windowID) }
        let workspaces = fixture.store.state.workspacesByID
        #expect(fixture.controller.openTaskScratchpad(report, taskID: fixture.taskID, from: .dock))
        #expect(commands.closeFocusedPanel(in: fixture.store.selectedWorkspaceID(in: windowID), confirmationPolicy: .interactive) == .closed)
        #expect(try fixture.window.scratchpadPreview == nil)
        #expect(fixture.store.state.workspacesByID == workspaces)
    }
}

private struct NoGitHub: WorkspaceMergeCommandRunning {
    func run(arguments _: [String], directory _: String, timeout _: TimeInterval) async -> WorkspaceMergeCommandResult {
        WorkspaceMergeCommandResult(exitCode: 1, stdout: "", stderr: "gh: not found", failure: nil)
    }
}

private extension PanelState {
    var scratchpadDocumentID: UUID? {
        guard case .web(let web) = self else { return nil }
        return web.scratchpad?.documentID
    }
}
