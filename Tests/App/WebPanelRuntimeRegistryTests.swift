@testable import ToasttyApp
import AppKit
import CoreState
import XCTest

@MainActor
final class WebPanelRuntimeRegistryTests: XCTestCase {
    #if os(macOS)
    func testSwitchingWorkspacesReleasesAllThreeWebViewsAndReloadsFromStoredState() async throws {
        let fixture = try makePageFixture()
        XCTAssertTrue(fixture.store.send(.setRightAuxPanelVisibility(workspaceID: fixture.workspaceID, isVisible: true)))
        let browserHost = NSView()
        let documentHost = NSView()
        let scratchpadHost = NSView()
        let browserState = try fixture.webState(for: fixture.browserID)
        let documentState = try fixture.webState(for: fixture.documentID)
        let scratchpadState = try fixture.webState(for: fixture.scratchpadID)
        do {
            let browser = fixture.registry.browserRuntime(for: fixture.browserID)
            browser.attachHost(to: browserHost, attachment: .next())
            browser.apply(webState: browserState)
            let document = fixture.registry.localDocumentRuntime(for: fixture.documentID)
            document.attachHost(to: documentHost, attachment: .next())
            document.apply(webState: documentState)
            let scratchpad = fixture.registry.scratchpadRuntime(for: fixture.scratchpadID)
            scratchpad.attachHost(to: scratchpadHost, attachment: .next())
            scratchpad.apply(webState: scratchpadState)
        }
        weak var browserView = browserHost.subviews.first
        weak var documentView = documentHost.subviews.first
        weak var scratchpadView = scratchpadHost.subviews.first
        XCTAssertNotNil(browserView)
        XCTAssertNotNil(documentView)
        XCTAssertNotNil(scratchpadView)

        fixture.select(fixture.otherWorkspaceID)
        try await waitUntil {
            browserView == nil && documentView == nil && scratchpadView == nil
        }
        XCTAssertNil(browserView, "The browser's WKWebView should be released")
        XCTAssertNil(documentView, "The local-document bridge should not retain its WKWebView")
        XCTAssertNil(scratchpadView, "The Scratchpad bridge should not retain its WKWebView")
        XCTAssertNil(fixture.registry.loadedBrowserRuntime(for: fixture.browserID))
        XCTAssertNil(fixture.registry.loadedLocalDocumentRuntime(for: fixture.documentID))
        XCTAssertNil(fixture.registry.loadedScratchpadRuntime(for: fixture.scratchpadID))

        fixture.select(fixture.workspaceID)
        let browser = fixture.registry.browserRuntime(for: fixture.browserID)
        browser.apply(webState: try fixture.webState(for: fixture.browserID))
        XCTAssertEqual(browser.navigationState.displayedURLString, browserState.restorableURL)
        XCTAssertFalse(browser.navigationState.canGoBack)
        let document = fixture.registry.localDocumentRuntime(for: fixture.documentID)
        document.apply(webState: try fixture.webState(for: fixture.documentID))
        let reloadedDocument = try await waitForBootstrap(of: document)
        XCTAssertEqual(reloadedDocument.content, "# Saved on disk\n")
        let scratchpad = fixture.registry.scratchpadRuntime(for: fixture.scratchpadID)
        scratchpad.apply(webState: try fixture.webState(for: fixture.scratchpadID))
        XCTAssertEqual(scratchpad.automationState().currentBootstrap?.contentHTML, "<p>Saved report</p>")
    }

    func testHiddenAutomationPageLivesUntilShownOrTaskFinishes() async throws {
        let fixture = try makePageFixture()
        fixture.select(fixture.otherWorkspaceID)
        let browser = fixture.registry.browserRuntime(for: fixture.browserID, forAutomation: true)
        let scratchpad = fixture.registry.scratchpadRuntime(for: fixture.scratchpadID, forAutomation: true)
        await nextMainQueueTurn()
        XCTAssertTrue(fixture.registry.loadedBrowserRuntime(for: fixture.browserID) === browser)
        XCTAssertTrue(fixture.registry.loadedScratchpadRuntime(for: fixture.scratchpadID) === scratchpad)

        // The browser is shown, so it no longer gets the offscreen-automation
        // exception. The hidden right panel's Scratchpad still has it.
        fixture.select(fixture.workspaceID)
        await nextMainQueueTurn()
        fixture.select(fixture.otherWorkspaceID)
        await nextMainQueueTurn()
        XCTAssertNil(fixture.registry.loadedBrowserRuntime(for: fixture.browserID))
        XCTAssertTrue(fixture.registry.loadedScratchpadRuntime(for: fixture.scratchpadID) === scratchpad)

        XCTAssertTrue(fixture.store.send(.setWorkspaceDone(workspaceID: fixture.workspaceID, doneAt: Date())))
        await nextMainQueueTurn()
        XCTAssertNil(fixture.registry.loadedScratchpadRuntime(for: fixture.scratchpadID))
    }

    func testFinishedTaskKeepsVisiblePageAndHiddenEditorUntilItStopsEditing() async throws {
        let fixture = try makePageFixture()
        _ = fixture.registry.scratchpadRuntime(for: fixture.scratchpadID, forAutomation: true)
        let browser = fixture.registry.browserRuntime(for: fixture.browserID)
        let document = fixture.registry.localDocumentRuntime(for: fixture.documentID)
        document.apply(webState: try fixture.webState(for: fixture.documentID))
        _ = try await waitForBootstrap(of: document)
        XCTAssertTrue(document.enterEditFromCommand())
        // The draft bridge message can still be in flight when the workspace
        // goes out of view. Pin the editor before the draft reaches Swift.
        XCTAssertTrue(fixture.store.send(.setWorkspaceDone(workspaceID: fixture.workspaceID, doneAt: Date())))
        await nextMainQueueTurn()
        XCTAssertTrue(fixture.registry.loadedBrowserRuntime(for: fixture.browserID) === browser)
        XCTAssertNil(fixture.registry.loadedScratchpadRuntime(for: fixture.scratchpadID))

        fixture.select(fixture.otherWorkspaceID)
        await nextMainQueueTurn()
        XCTAssertNil(fixture.registry.loadedBrowserRuntime(for: fixture.browserID))
        XCTAssertTrue(fixture.registry.loadedLocalDocumentRuntime(for: fixture.documentID) === document)
        let editBootstrap = try XCTUnwrap(document.automationState().currentBootstrap)
        document.updateDraftContent("Unsaved changes", baseContentRevision: editBootstrap.contentRevision)
        XCTAssertEqual(fixture.registry.localDocumentCloseConfirmationState(panelID: fixture.documentID)?.kind, .dirtyDraft)
        XCTAssertEqual(document.automationState().currentBootstrap?.content, "Unsaved changes")

        XCTAssertTrue(document.cancelEditFromCommand())
        await nextMainQueueTurn()
        XCTAssertNil(fixture.registry.loadedLocalDocumentRuntime(for: fixture.documentID))
    }
    #endif

    func testLiveScratchpadPanelIDsIncludesRightAuxPanelScratchpads() {
        let workspaceID = UUID()
        let windowID = UUID()
        let mainPanelID = UUID()
        let rightPanelID = UUID()
        let rightTabID = UUID()

        let rightAuxPanel = RightAuxPanelState(
            isVisible: true,
            activeTabID: rightTabID,
            tabIDs: [rightTabID],
            tabsByID: [
                rightTabID: RightAuxPanelTabState(
                    id: rightTabID,
                    identity: .scratchpad(id: rightPanelID),
                    panelID: rightPanelID,
                    panelState: .web(
                        WebPanelState(
                            definition: .scratchpad,
                            scratchpad: ScratchpadState(documentID: UUID(), revision: 0)
                        )
                    )
                ),
            ],
            focusedPanelID: rightPanelID
        )
        let workspace = WorkspaceState(
            id: workspaceID,
            title: "Workspace",
            layoutTree: .slot(slotID: UUID(), panelID: mainPanelID),
            panels: [
                mainPanelID: .web(
                    WebPanelState(
                        definition: .scratchpad,
                        scratchpad: ScratchpadState(documentID: UUID(), revision: 0)
                    )
                ),
            ],
            focusedPanelID: mainPanelID,
            rightAuxPanel: rightAuxPanel
        )
        let state = AppState(
            windows: [
                WindowState(
                    id: windowID,
                    frame: CGRectCodable(x: 0, y: 0, width: 1_200, height: 800),
                    workspaceIDs: [workspaceID],
                    selectedWorkspaceID: workspaceID
                ),
            ],
            workspacesByID: [workspaceID: workspace],
            selectedWindowID: windowID
        )

        let registry = WebPanelRuntimeRegistry()

        XCTAssertEqual(
            registry.liveScratchpadPanelIDsForTesting(in: state),
            Set([mainPanelID, rightPanelID])
        )
    }

    #if os(macOS)
    // These drive the WKWebView runtime (bridge messages, NSAppearance, the
    // context menu); the WebKitGTK runtime has none of them yet.
    func testMarkdownPanelLinkOpensLinkedDocumentAndViewChoiceCarriesToLaterPanels() async throws {
        let fileManager = FileManager.default
        let rootURL = fileManager.temporaryDirectory
            .appendingPathComponent("toastty-markdown-link-\(UUID().uuidString)", isDirectory: true)
        let docsURL = rootURL.appendingPathComponent("docs", isDirectory: true)
        try fileManager.createDirectory(at: docsURL, withIntermediateDirectories: true)
        addTeardownBlock { try? fileManager.removeItem(at: rootURL) }
        let planPath = docsURL.appendingPathComponent("plan.md").standardizedFileURL.resolvingSymlinksInPath().path
        let notesPath = docsURL.appendingPathComponent("notes.md").standardizedFileURL.resolvingSymlinksInPath().path
        try Data("# Plan\n\nSee [notes](notes.md#L2).\n".utf8).write(to: URL(fileURLWithPath: planPath))
        try Data("# Notes\nSecond line\n".utf8).write(to: URL(fileURLWithPath: notesPath))

        let windowID = UUID()
        let workspaceID = UUID()
        let planPanelID = UUID()
        let planWebState = WebPanelState(
            definition: .localDocument,
            title: "plan.md",
            localDocument: LocalDocumentState(filePath: planPath, format: .markdown)
        )
        let workspace = WorkspaceState(
            id: workspaceID,
            title: "Docs",
            layoutTree: .slot(slotID: UUID(), panelID: planPanelID),
            panels: [planPanelID: .web(planWebState)],
            focusedPanelID: planPanelID
        )
        let store = AppStore(
            state: AppState(
                windows: [
                    WindowState(
                        id: windowID,
                        frame: CGRectCodable(x: 20, y: 20, width: 1_200, height: 800),
                        workspaceIDs: [workspaceID],
                        selectedWorkspaceID: workspaceID
                    ),
                ],
                workspacesByID: [workspaceID: workspace],
                selectedWindowID: windowID
            ),
            persistTerminalFontPreference: false
        )
        let registry = WebPanelRuntimeRegistry()
        registry.bind(store: store)

        let planRuntime = registry.localDocumentRuntime(for: planPanelID)
        planRuntime.apply(webState: planWebState)
        let planBootstrap = try await waitForBootstrap(of: planRuntime)
        XCTAssertEqual(planBootstrap.markdownViewMode, .formatted)

        planRuntime.simulateBridgeMessageForTesting(["type": "setMarkdownViewMode", "mode": "source"])
        XCTAssertEqual(store.localDocumentMarkdownViewMode, .source)

        planRuntime.simulateBridgeMessageForTesting(["type": "openLink", "href": "notes.md#L2"])

        let workspaceAfter = try XCTUnwrap(store.state.workspacesByID[workspaceID])
        let notesPanelID = try XCTUnwrap(workspaceAfter.rightAuxPanel.activePanelID)
        let notesTab = try XCTUnwrap(workspaceAfter.rightAuxPanel.tabsByID.values.first { $0.panelID == notesPanelID })
        guard case .web(let notesWebState) = notesTab.panelState else {
            return XCTFail("Expected the link to open a web panel")
        }
        XCTAssertEqual(notesWebState.localDocument?.filePath, notesPath)

        let notesRuntime = registry.localDocumentRuntime(for: notesPanelID)
        XCTAssertEqual(notesRuntime.automationState().pendingRevealLine, 2)
        notesRuntime.apply(webState: notesWebState)
        let notesBootstrap = try await waitForBootstrap(of: notesRuntime)
        XCTAssertEqual(notesBootstrap.markdownViewMode, .source, "A later panel opens with the remembered view")
    }

    func testAppearanceChoiceAppliesToEveryDocumentPanel() {
        let store = AppStore(state: .bootstrap(), persistTerminalFontPreference: false)
        let registry = WebPanelRuntimeRegistry()
        registry.bind(store: store)
        let darkAppearance = NSAppearance(named: .darkAqua)
        let firstRuntime = registry.localDocumentRuntime(for: UUID())
        let secondRuntime = registry.localDocumentRuntime(for: UUID())
        firstRuntime.applyEffectiveAppearance(darkAppearance)
        secondRuntime.applyEffectiveAppearance(darkAppearance)
        XCTAssertEqual(secondRuntime.automationState().currentTheme, .dark)

        firstRuntime.selectAppearance(.light)

        XCTAssertEqual(store.localDocumentAppearance, .light)
        XCTAssertEqual(firstRuntime.automationState().currentTheme, .light)
        XCTAssertEqual(secondRuntime.automationState().currentTheme, .light)
        XCTAssertEqual(secondRuntime.appearanceContextMenuItem().submenu?.items.map(\.state), [.off, .on, .off])

        let laterRuntime = registry.localDocumentRuntime(for: UUID())
        laterRuntime.applyEffectiveAppearance(darkAppearance)
        XCTAssertEqual(laterRuntime.automationState().currentTheme, .light, "A later panel opens with the saved choice")
    }

    private struct PageFixture {
        let store: AppStore
        let registry: WebPanelRuntimeRegistry
        let windowID: UUID
        let workspaceID: UUID
        let otherWorkspaceID: UUID
        let browserID: UUID
        let documentID: UUID
        let scratchpadID: UUID

        @MainActor
        func select(_ id: UUID) {
            XCTAssertTrue(store.send(.selectWorkspace(windowID: windowID, workspaceID: id)))
        }

        @MainActor
        func webState(for panelID: UUID) throws -> WebPanelState {
            guard case .web(let web)? = store.state.workspacesByID[workspaceID]?.panelState(for: panelID) else {
                return try XCTUnwrap(nil, "Expected a web panel in the fixture")
            }
            return web
        }
    }

    private func makePageFixture() throws -> PageFixture {
        var state = AppState.bootstrap()
        let windowID = try XCTUnwrap(state.windows.first?.id)
        let workspaceID = try XCTUnwrap(state.selectedWorkspaceID(in: windowID))
        var workspace = try XCTUnwrap(state.workspacesByID[workspaceID])
        let browserID = UUID()
        let documentID = UUID()
        let scratchpadID = UUID()
        let tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: tempDirectory) }
        let file = tempDirectory.appendingPathComponent("example.md")
        try Data("# Saved on disk\n".utf8).write(to: file)
        let documents = ScratchpadDocumentStore(directoryURL: tempDirectory)
        let scratchpad = try documents.createDocument(title: "Report", content: "<p>Saved report</p>", sessionLink: nil)

        let browserFile = tempDirectory.appendingPathComponent("browser.html")
        try Data("<title>Restored browser</title>".utf8).write(to: browserFile)
        workspace.taskID = UUID()
        workspace.panels = [
            browserID: .web(WebPanelState(definition: .browser, initialURL: browserFile.absoluteString)),
            documentID: .web(WebPanelState(
                definition: .localDocument, localDocument: LocalDocumentState(filePath: file.path, format: .markdown)
            )),
        ]
        workspace.layoutTree = .split(
            nodeID: UUID(), orientation: .horizontal, ratio: 0.5,
            first: .slot(slotID: UUID(), panelID: browserID),
            second: .slot(slotID: UUID(), panelID: documentID)
        )
        workspace.focusedPanelID = browserID
        let scratchpadTabID = UUID()
        workspace.rightAuxPanel = RightAuxPanelState(
            isVisible: false, activeTabID: scratchpadTabID, tabIDs: [scratchpadTabID],
            tabsByID: [scratchpadTabID: RightAuxPanelTabState(
                id: scratchpadTabID, identity: .scratchpad(id: scratchpad.documentID), panelID: scratchpadID,
                panelState: .web(WebPanelState(
                    definition: .scratchpad,
                    scratchpad: ScratchpadState(documentID: scratchpad.documentID, revision: scratchpad.revision)
                ))
            )]
        )
        state.workspacesByID[workspaceID] = workspace
        let otherWorkspace = WorkspaceState.bootstrap(title: "Other workspace")
        state.workspacesByID[otherWorkspace.id] = otherWorkspace
        state.windows[0].workspaceIDs.append(otherWorkspace.id)
        let store = AppStore(state: state, persistTerminalFontPreference: false)
        let registry = WebPanelRuntimeRegistry(scratchpadDocumentStore: documents)
        registry.bind(store: store)
        return PageFixture(
            store: store, registry: registry, windowID: windowID, workspaceID: workspaceID,
            otherWorkspaceID: otherWorkspace.id, browserID: browserID, documentID: documentID, scratchpadID: scratchpadID
        )
    }

    private func nextMainQueueTurn() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    private func waitUntil(_ finished: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !finished() && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func waitForBootstrap(
        of runtime: LocalDocumentPanelRuntime,
        timeout: Duration = .seconds(5)
    ) async throws -> LocalDocumentPanelBootstrap {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if let bootstrap = runtime.automationState().currentBootstrap {
                return bootstrap
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw BootstrapTimeoutError()
    }
    #endif
}

#if os(macOS)
private struct BootstrapTimeoutError: Error, CustomStringConvertible {
    var description: String { "The local document runtime did not load its document in time" }
}
#endif
