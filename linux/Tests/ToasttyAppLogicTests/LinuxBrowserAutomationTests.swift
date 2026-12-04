import CoreState
import Foundation
import Testing
@testable import ToasttyAppLogic

/// `toastty browser` helpers and workspace routing without a web view (the
/// Broadway test in ToasttyLinuxPanelsTests drives the page library end to end).
@MainActor
struct LinuxBrowserAutomationTests {
    @Test func browserListRespectsTheCallersWorkspaceScope() async throws {
        let fixture = try LinuxBrowserScopeFixture()
        let ownBrowser = try fixture.addBrowser(to: fixture.ownWorkspaceID)
        let assignedBrowser = try fixture.addBrowser(to: fixture.assignedWorkspaceID)
        let outsideBrowser = try fixture.addBrowser(to: fixture.outsideWorkspaceID)

        func panelIDs(_ result: [String: AutomationJSONValue]) throws -> Set<String> {
            let entries = try #require(result["panels"])
            guard case .array(let panels) = entries else {
                Issue.record("Expected a browser panel list")
                return []
            }
            return Set(panels.compactMap {
                guard case .object(let fields) = $0, case .string(let id) = fields["panelID"] else { return nil }
                return id
            })
        }

        let all = ["verb": AutomationJSONValue.string("list"), "all": .bool(true)]
        #expect(try panelIDs(await fixture.scoped.run(all)) == [ownBrowser.uuidString, assignedBrowser.uuidString])
        #expect(try panelIDs(await fixture.unscoped.run(all)) == [
            ownBrowser.uuidString, assignedBrowser.uuidString, outsideBrowser.uuidString,
        ])
        #expect(try panelIDs(await fixture.scoped.run(["verb": .string("list"), "panelID": .string(ownBrowser.uuidString)]))
            == [ownBrowser.uuidString])
        for selector in [
            ["panelID": AutomationJSONValue.string(outsideBrowser.uuidString)],
            ["workspaceID": .string(fixture.outsideWorkspaceID.uuidString)],
            ["callerPanelID": .string(fixture.outsideTerminalID.uuidString)],
        ] {
            await fixture.expectScopeDenied(["verb": .string("list")].merging(selector) { first, _ in first })
        }
    }

    @Test func browserOpenChecksScopeBeforeNavigatingOrCreating() async throws {
        let fixture = try LinuxBrowserScopeFixture()
        let outsideBrowser = try fixture.addBrowser(to: fixture.outsideWorkspaceID)
        let before = try #require(fixture.store.state.workspacesByID[fixture.outsideWorkspaceID])

        let open: [String: AutomationJSONValue] = [
            "verb": .string("open"), "url": .string("https://example.invalid/"), "timeoutMs": .int(0),
        ]
        for panelID in [outsideBrowser, fixture.outsideTerminalID] {
            for newPanel in [false, true] {
                await fixture.expectScopeDenied(open.merging([
                    "panelID": .string(panelID.uuidString), "newPanel": .bool(newPanel),
                ]) { first, _ in first })
            }
        }
        #expect(fixture.store.state.workspacesByID[fixture.outsideWorkspaceID] == before)

        // An allowed workspace with no browser still gets one, including
        // when the caller selects that workspace by its terminal panel.
        let created = try await fixture.scoped.run(open.merging([
            "panelID": .string(fixture.ownTerminalID.uuidString),
        ]) { first, _ in first })
        #expect(created["created"] == .bool(true))
        #expect(created["workspaceID"] == .string(fixture.ownWorkspaceID.uuidString))
    }

    @Test func urlPatterns() {
        #expect(LinuxBrowserAutomation.urlMatches("http://localhost:3000/todos?x=1", pattern: "/todos"))
        #expect(LinuxBrowserAutomation.urlMatches("http://localhost:3000/todos", pattern: "*/todos"))
        #expect(LinuxBrowserAutomation.urlMatches("http://localhost:3000/todos/7", pattern: "http://*/todos/*"))
        #expect(LinuxBrowserAutomation.urlMatches("http://localhost:3000/todos/7", pattern: "*/todos") == false)
        #expect(LinuxBrowserAutomation.urlMatches(nil, pattern: "x") == false)
    }

    @Test func pageResultsKeepBooleansAndNumbersApart() {
        let object = LinuxBrowserAutomation.jsonObject(#"{"ok":true,"n":1,"z":0,"f":1.5,"s":"x","a":[false,2],"o":null}"#)
        #expect(object?["ok"] == .bool(true))
        #expect(object?["n"] == .int(1))
        #expect(object?["z"] == .int(0))
        #expect(object?["f"] == .double(1.5))
        #expect(object?["a"] == .array([.bool(false), .int(2)]))
        #expect(object?["o"] == .null)
    }

    @Test func libraryArgumentsDropRoutingKeys() throws {
        let args = LinuxBrowserAutomation.plainArguments([
            "verb": .string("fill"), "panelID": .string("P"), "callerPanelID": .string("C"), "timeoutMs": .int(5),
            "target": .string("#q"), "value": .string("v"), "force": .bool(true),
        ])
        #expect(Set(args.keys) == ["target", "value", "force"])
        let body = try LinuxBrowserAutomationScript.body(command: ["op": "fill", "target": "#q\"); alert(1); (\""])
        // The command is embedded as JSON, never as code.
        #expect(body.contains(#"tta.run({"#))
        #expect(body.contains(#"#q\"); alert(1); (\""#))
    }

    @Test func pngDimensionsAndUploads() throws {
        var header = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13, 0x49, 0x48, 0x44, 0x52])
        header.append(contentsOf: [0, 0, 0x05, 0x00, 0, 0, 0x02, 0xD0])
        #expect(LinuxBrowserAutomation.pngSize(header)! == (1280, 720))

        let file = FileManager.default.temporaryDirectory.appendingPathComponent("upload-\(UUID().uuidString).json")
        try Data("{}".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let files = try LinuxBrowserAutomation.uploadFiles([file.path])
        #expect(files.first?["type"] as? String == "application/json")
        #expect(files.first?["base64"] as? String == "e30=")
        #expect(throws: (any Error).self) { try LinuxBrowserAutomation.uploadFiles(["/nonexistent/file"]) }
    }
}

@MainActor
private final class LinuxBrowserScopeFixture {
    let store: AppStore
    let registry: WebPanelRuntimeRegistry
    let executor: AppControlExecutor
    let ownWorkspaceID: UUID
    let assignedWorkspaceID: UUID
    let outsideWorkspaceID: UUID
    let ownTerminalID: UUID
    let outsideTerminalID: UUID
    private let sessionID = "browser-scope-fixture"

    init() throws {
        let store = AppStore(persistTerminalFontPreference: false)
        self.store = store
        let selection = try #require(store.state.selectedWorkspaceSelection())
        ownWorkspaceID = selection.workspaceID
        ownTerminalID = try #require(selection.workspace.focusedPanelID)
        func createWorkspace(_ title: String) throws -> UUID {
            let previous = Set(store.state.workspacesByID.keys)
            try #require(store.send(.createWorkspace(windowID: selection.windowID, title: title, activate: false)))
            return try #require(store.state.workspacesByID.keys.first { previous.contains($0) == false })
        }
        assignedWorkspaceID = try createWorkspace("Assigned")
        outsideWorkspaceID = try createWorkspace("Outside")
        outsideTerminalID = try #require(store.state.workspacesByID[outsideWorkspaceID]?.focusedPanelID)

        let terminals = TerminalRuntimeRegistry()
        registry = WebPanelRuntimeRegistry()
        let sessions = SessionRuntimeStore()
        sessions.bind(store: store)
        registry.bind(store: store)
        executor = AppControlExecutor(
            store: store,
            terminalRuntimeRegistry: terminals,
            webPanelRuntimeRegistry: registry,
            sessionRuntimeStore: sessions,
            focusedPanelCommandController: FocusedPanelCommandController(
                store: store, runtimeRegistry: terminals, slotFocusRestoreCoordinator: SlotFocusRestoreCoordinator()
            ),
            agentLaunchService: AgentLaunchService(
                store: store,
                terminalCommandRouter: terminals,
                sessionRuntimeStore: sessions,
                agentCatalogProvider: TestAgentCatalogProvider(),
                cliExecutablePathProvider: { "/bin/sh" },
                socketPathProvider: { "/tmp/toastty-browser-scope-test.sock" }
            ),
            reloadConfigurationAction: nil
        )
        sessions.startSession(
            sessionID: sessionID, agent: .codex, panelID: ownTerminalID, windowID: selection.windowID,
            workspaceID: ownWorkspaceID, codexStatusTrackingSource: .externallyReported, cwd: nil, repoRoot: nil,
            scopedWorkspaceIDs: [assignedWorkspaceID], at: Date()
        )
    }

    func addBrowser(to workspaceID: UUID) throws -> UUID {
        let before = try #require(store.state.workspacesByID[workspaceID])
        try #require(store.createBrowserPanel(
            workspaceID: workspaceID,
            request: BrowserPanelCreateRequest(initialURL: "https://example.invalid/\(workspaceID)")
        ))
        let after = try #require(store.state.workspacesByID[workspaceID])
        return try #require(after.allPanelsByID.keys.first { before.allPanelsByID[$0] == nil })
    }

    var scoped: LinuxBrowserAutomation { automation(callerSessionID: sessionID) }
    var unscoped: LinuxBrowserAutomation { automation(callerSessionID: nil) }

    private func automation(callerSessionID: String?) -> LinuxBrowserAutomation {
        LinuxBrowserAutomation(
            executor: executor,
            registry: registry,
            context: AutomationRequestContext(callerSessionID: callerSessionID, commandName: "browser.automation")
        )
    }

    func expectScopeDenied(
        _ payload: [String: AutomationJSONValue],
        sourceLocation: SourceLocation = #_sourceLocation
    ) async {
        do {
            _ = try await scoped.run(payload)
            Issue.record("Expected scope_denied", sourceLocation: sourceLocation)
        } catch AutomationSocketError.scopeDenied(let workspaceID) {
            #expect(workspaceID == outsideWorkspaceID, sourceLocation: sourceLocation)
        } catch {
            Issue.record("Expected scope_denied, got \(error)", sourceLocation: sourceLocation)
        }
    }
}
