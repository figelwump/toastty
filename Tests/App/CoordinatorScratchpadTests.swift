@testable import ToasttyApp
import AppKit
import ConversationUI
import CoreState
import Foundation
import RemoteProtocol
import Testing
import WebKit

/// Where a card's shortcut to a task's Scratchpad opens on the Mac: a tab
/// of the coordinator's own right panel in the full view, and a preview over
/// the workspace beside the dock. Also what closes the preview, and where
/// the keyboard goes then, and that a card's Merge or Complete Task closes
/// what its shortcuts opened.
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

    // MARK: - A card's Merge and Complete Task

    /// The fixture's task under its project, with an agent at its prompt.
    private func reviewTask(_ fixture: Fixture) throws -> (sessions: TaskStartWorkTests.FakeSessions, panelID: UUID) {
        let store = fixture.store
        let parent = try #require(store.selectedWorkspaceID(in: fixture.location.windowID))
        #expect(store.send(.setWorkspaceParent(workspaceID: fixture.taskSpaceID, parentWorkspaceID: parent, spawningSessionID: nil)))
        let panelID = try #require(store.state.workspacesByID[fixture.taskSpaceID]?.focusedPanelID)
        let directory = FileManager.default.temporaryDirectory.path
        _ = store.send(.updateTerminalPanelMetadata(panelID: panelID, title: nil, cwd: directory))
        let sessions = TaskStartWorkTests.FakeSessions()
        sessions.sessions["agent"] = TaskSessionInfo(
            sessionID: "agent", agent: .claude, panelID: panelID, workspaceID: fixture.taskSpaceID, cwd: directory,
            isActive: true, isInTurn: false, status: SessionStatus(kind: .ready, summary: "Ready")
        )
        fixture.keys.taskCoordinator.sessions = sessions
        return (sessions, panelID)
    }

    private func linkPullRequest(_ fixture: Fixture) throws {
        #expect(fixture.store.send(.setWorkspaceAnnotation(
            workspaceID: fixture.taskSpaceID, key: "github-pr",
            annotation: try #require(WorkspaceAnnotation.validated(text: "PR #7", url: "https://github.com/example/project/pull/7"))
        )))
    }

    /// A report of another task, whose space is closed.
    private func otherReport(_ fixture: Fixture) throws -> (report: RemoteTaskScratchpad, taskID: UUID) {
        let document = try fixture.documents.createDocument(title: "Other report", content: "<p>Other</p>", sessionLink: nil)
        var record = TaskRecord(createdAt: Date(), text: "other", title: "other", slug: "other", source: .cli, setup: .started)
        record.scratchpads = [TaskScratchpad(documentID: document.documentID, title: "Other report")]
        try fixture.keys.taskCoordinator.records.insert(record)
        return (RemoteTaskScratchpad(documentID: document.documentID, title: "Other report"), record.id)
    }

    /// Clicks the button that the task's card offers now.
    private func clickCard(
        _ fixture: Fixture, expecting action: RemoteTaskAction, confirm: Bool = true
    ) throws {
        let board = fixture.board, sessions = fixture.chat.conversations.sessionRuntimeStore
        let cards = CoordinatorMessageCardHost.cards(
            taskIDs: [fixture.taskID], items: board.items(), board: board, store: fixture.store, sessionRuntimeStore: sessions,
            openTaskSpace: { _ in }, showTerminalPanel: { _ in false }, openScratchpad: { _, _ in }, closeScratchpads: { _ in }
        )
        let shown = try #require(cards.tasks[fixture.taskID])
        let item = try #require(ToasttyMessageCards.mainAction(for: shown))
        #expect(item.action == action)
        CoordinatorMessageCardHost.run(
            item, shown: shown, board: board, store: fixture.store, sessionRuntimeStore: sessions,
            confirmComplete: { _, _ in confirm },
            closeScratchpads: { [controller = fixture.controller] in controller.closeTaskScratchpads(taskID: $0) }
        )
    }

    /// A task with no pull request that is not ready for review: its review
    /// card has only Reply, and the Mac's own record offers the archive.
    /// Its linked pull request with no blocker gives the card Merge instead.
    @Test func aReviewCardWithOnlyReplyOffersTheMacsArchive() throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        _ = try reviewTask(fixture)
        let card = CoordinatorMessageCard(id: "review", taskID: fixture.taskID, kindName: "review", text: "")
        func shown() throws -> RemoteTaskSummary {
            let cards = CoordinatorMessageCardHost.cards(
                taskIDs: [fixture.taskID], items: fixture.board.items(), board: fixture.board, store: fixture.store,
                sessionRuntimeStore: fixture.chat.conversations.sessionRuntimeStore,
                openTaskSpace: { _ in }, showTerminalPanel: { _ in false }, openScratchpad: { _, _ in }, closeScratchpads: { _ in }
            )
            return try #require(cards.tasks[fixture.taskID])
        }
        let noPullRequest = try shown()
        #expect(ToasttyMessageCards.mainAction(for: noPullRequest) == nil)
        #expect(ToasttyMessageCards.replyCardArchive(card, task: noPullRequest, canActOnTasks: true)?.action == .archive)
        try linkPullRequest(fixture)
        #expect(ToasttyMessageCards.replyCardArchive(card, task: try shown(), canActOnTasks: true) == nil)
    }

    private func coordinatorTabs(_ fixture: Fixture) -> [UUID] {
        fixture.store.state.workspacesByID[fixture.location.workspaceID]?.selectedTab?.rightAuxPanel.orderedTabs
            .compactMap(\.panelState.scratchpadDocumentID) ?? []
    }

    /// Both of the task's tabs and its previews close, in each window. The
    /// other task's tab and the task's own space stay.
    @Test func aCardsMergeClosesWhatItsShortcutsOpened() throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        let (sessions, _) = try reviewTask(fixture)
        try linkPullRequest(fixture)
        let report = try fixture.publish("Verification report")
        let options = try fixture.publish("Options")
        let other = try otherReport(fixture)
        for (scratchpad, taskID) in [(report, fixture.taskID), (other.report, other.taskID), (options, fixture.taskID)] {
            #expect(fixture.controller.openTaskScratchpad(scratchpad, taskID: taskID, from: .panel))
        }
        #expect(fixture.controller.openTaskScratchpad(report, taskID: fixture.taskID, from: .dock))
        let store = fixture.store
        let windows = Set(store.state.windows.map(\.id))
        #expect(store.send(.createWindow(seed: nil, initialFrame: nil)))
        let second = try #require(store.state.windows.first { windows.contains($0.id) == false }?.id)
        #expect(store.send(.setScratchpadPreview(
            windowID: second, preview: ScratchpadPreview(taskID: fixture.taskID, documentID: options.documentID, title: options.title)
        )))
        let taskSpace = store.state.workspacesByID[fixture.taskSpaceID]

        try clickCard(fixture, expecting: .merge)

        #expect(sessions.delivered.count == 1)
        #expect(coordinatorTabs(fixture) == [other.report.documentID])
        #expect(store.state.windows.allSatisfy { $0.scratchpadPreview == nil })
        #expect(store.state.workspacesByID[fixture.taskSpaceID] == taskSpace)
    }

    /// The agent's prompt is not free, so the merge has not started: the
    /// report stays, also when the merge is cancelled. It closes when the
    /// agent gets the merge, unless the user opened another task's report.
    @Test(arguments: [false, true])
    func theReportStaysUntilTheMergeStarts(opensAnotherTasksReport: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        let (sessions, _) = try reviewTask(fixture)
        try linkPullRequest(fixture)
        let report = try fixture.publish("Verification report")
        let other = try otherReport(fixture)
        let tasks = fixture.keys.taskCoordinator
        #expect(fixture.controller.openTaskScratchpad(report, taskID: fixture.taskID, from: .dock))

        sessions.sessionsShowingInteraction.insert("agent")
        try clickCard(fixture, expecting: .merge)
        #expect(tasks.isMergeStarting(taskID: fixture.taskID))
        #expect(try fixture.window.scratchpadPreview != nil)
        try tasks.cancelMerge(taskID: fixture.taskID)
        #expect(try fixture.window.scratchpadPreview != nil)

        try clickCard(fixture, expecting: .merge)
        if opensAnotherTasksReport {
            #expect(fixture.controller.openTaskScratchpad(other.report, taskID: other.taskID, from: .dock))
        }
        sessions.sessionsShowingInteraction.remove("agent")
        let deadline = ContinuousClock.now.advanced(by: .seconds(20))
        while sessions.delivered.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(sessions.delivered.count == 1)
        #expect(try fixture.window.scratchpadPreview?.taskID == (opensAnotherTasksReport ? other.taskID : nil))
    }

    /// The task bar, the Tasks view, the phone and the CLI ask for the merge
    /// this way.
    @Test func aMergeFromElsewhereLeavesTheReportOpen() throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        let (sessions, _) = try reviewTask(fixture)
        try linkPullRequest(fixture)
        let report = try fixture.publish("Verification report")
        #expect(fixture.controller.openTaskScratchpad(report, taskID: fixture.taskID, from: .panel))
        #expect(fixture.controller.openTaskScratchpad(report, taskID: fixture.taskID, from: .dock))
        WorkspaceMergeController.live(store: fixture.store, sessionRuntimeStore: fixture.chat.conversations.sessionRuntimeStore)
            .requestMerge(workspaceID: fixture.taskSpaceID, mode: .mergeAndCleanUp)
        #expect(sessions.delivered.count == 1)
        #expect(try fixture.window.scratchpadPreview != nil)
        #expect(coordinatorTabs(fixture) == [report.documentID])
    }

    /// Cancel in the question leaves the report; its Complete Task closes
    /// it, with the task's space.
    @Test func aCardsCompleteTaskClosesTheReportOnceTheTaskIsDone() throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        _ = try reviewTask(fixture)
        let report = try fixture.publish("Verification report")
        let other = try otherReport(fixture)
        let tasks = fixture.keys.taskCoordinator
        try tasks.readyForReview(taskID: fixture.taskID)
        #expect(fixture.controller.openTaskScratchpad(other.report, taskID: other.taskID, from: .panel))
        #expect(fixture.controller.openTaskScratchpad(report, taskID: fixture.taskID, from: .panel))
        #expect(fixture.controller.openTaskScratchpad(report, taskID: fixture.taskID, from: .dock))

        try clickCard(fixture, expecting: .markDone, confirm: false)
        #expect(try fixture.window.scratchpadPreview != nil)
        #expect(coordinatorTabs(fixture).count == 2)

        try clickCard(fixture, expecting: .markDone)
        #expect(tasks.records.record(id: fixture.taskID)?.doneAt != nil)
        #expect(try fixture.window.scratchpadPreview == nil)
        #expect(coordinatorTabs(fixture) == [other.report.documentID])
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
