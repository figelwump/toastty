import CGtk
import CoreState
import Foundation

/// The main content of one window: a `GtkStack` with one `AdwTabView` per
/// workspace (so every workspace's terminals stay alive while hidden), each
/// tab page holding that tab's split layout.
///
/// The first render makes only the selected workspace. Each terminal costs
/// about 50 ms (a shell, an OpenGL context), so a restored window with
/// dozens of them would take seconds to show. The window makes the others
/// one at a time once it is on screen (`makeRemainingWorkspaces`).
@MainActor
public final class WorkspaceContentController {
    @MainActor private final class WorkspaceEntry {
        let tabs = TabViewSync()
        var renderers: [UUID: SplitLayoutRenderer] = [:]
    }

    public let stack: WidgetPtr
    private let windowID: UUID
    private let store: any LinuxStoreBinding
    private let hosts: PanelHostRegistry
    private var entries: [UUID: WorkspaceEntry] = [:]
    private var frames: [UUID: PanelFrame] = [:]
    /// The workspace on screen, from the last render.
    public private(set) var visibleWorkspaceID: UUID?
    /// Workspaces that the window has not made yet, in the order it will.
    /// Nil before the first render.
    private var remainingWorkspaceIDs: [UUID]?
    private var isMakingRemainingWorkspaces = false
    private var lastFocusRequest: (workspaceID: UUID, tabID: UUID, panelID: UUID)?

    /// The tab view of the visible workspace changed (the header's
    /// `AdwTabBar` follows it).
    public var onVisibleTabViewChanged: ((OpaquePointer?) -> Void)?
    public var onTabCloseRequest: ((_ workspaceID: UUID, _ tabID: UUID) -> Void)?

    public init(windowID: UUID, store: any LinuxStoreBinding, hosts: PanelHostRegistry) {
        self.windowID = windowID
        self.store = store
        self.hosts = hosts
        stack = gtk_stack_new()
        Gtk.addClasses(stack, ["workspace-content"])
        Gtk.expand(stack)
        gtk_stack_set_transition_type(cast(stack), GTK_STACK_TRANSITION_TYPE_CROSSFADE)
        gtk_stack_set_transition_duration(cast(stack), 120)
    }

    public var visibleTabView: OpaquePointer? {
        visibleWorkspaceID.flatMap { entries[$0]?.tabs.view }
    }

    public func renderer(workspaceID: UUID, tabID: UUID) -> SplitLayoutRenderer? {
        entries[workspaceID]?.renderers[tabID]
    }

    public func frame(for panelID: UUID) -> PanelFrame? { frames[panelID] }

    public func render(_ state: AppState, windowIsActive: Bool) {
        guard let window = state.window(id: windowID) else { return }
        // A workspace no longer waits when the user opens it, when a pane
        // that already runs moves into it, or when it leaves the window.
        let remaining = (remainingWorkspaceIDs ?? Self.hiddenWorkspaces(of: window, in: state)).filter { workspaceID in
            workspaceID != window.selectedWorkspaceID && window.workspaceIDs.contains(workspaceID)
                && state.workspacesByID[workspaceID]?.orderedTabs.contains { $0.panels.keys.contains { frames[$0] != nil } } != true
        }
        remainingWorkspaceIDs = remaining
        var livePanels = Set<UUID>()

        for workspaceID in window.workspaceIDs where remaining.contains(workspaceID) == false {
            livePanels.formUnion(renderWorkspace(workspaceID, state: state))
        }

        let liveWorkspaces = Set(window.workspaceIDs)
        for (workspaceID, entry) in entries where liveWorkspaces.contains(workspaceID) == false {
            Gtk.detachFromParent(entry.tabs.widget)
            entries.removeValue(forKey: workspaceID)
        }
        for panelID in frames.keys where livePanels.contains(panelID) == false {
            if let frame = frames.removeValue(forKey: panelID) {
                Gtk.detachFromParent(frame.root)
            }
        }

        if let selectedWorkspaceID = window.selectedWorkspaceID, entries[selectedWorkspaceID] != nil {
            let name = selectedWorkspaceID.uuidString
            if let visible = gtk_stack_get_visible_child_name(cast(stack)), String(cString: visible) == name {
                // already visible
            } else {
                gtk_stack_set_visible_child_name(cast(stack), name)
            }
        }
        visibleWorkspaceID = state.selectedWorkspaceID(in: windowID)
        onVisibleTabViewChanged?(visibleTabView)

        // Keyboard focus follows the state's focused panel.
        if let selection = state.workspaceSelection(in: windowID),
           let tab = selection.workspace.selectedTab,
           let panelID = tab.resolvedFocusedPanelID,
           tab.rightAuxPanel.focusedPanelID == nil {
            let request = (selection.workspaceID, tab.id, panelID)
            if lastFocusRequest.map({ $0 != request }) ?? true {
                lastFocusRequest = request
                if windowIsActive {
                    hosts.focus(panelID: panelID)
                }
            }
        }
    }

    /// A panel's terminal title changed and nothing else did: its header and
    /// its tab show the new title. `render` draws everything else.
    public func renderTitle(panelID: UUID, workspace: WorkspaceState) {
        guard let entry = entries[workspace.id], let frame = frames[panelID],
              let tab = workspace.tabsByID.values.first(where: { $0.panels[panelID] != nil }),
              let panel = tab.panels[panelID] else { return }
        frame.update(PanelFramePresentation.make(
            panelID: panelID, panel: panel, tab: tab,
            plan: SplitLayoutPlan.make(workspaceID: workspace.id, tab: tab)
        ))
        entry.tabs.setTitle(tab.displayTitle, of: tab.id)
    }

    /// The title a workspace's tab shows now (automation).
    public func shownTabTitle(workspaceID: UUID, tabID: UUID) -> String? {
        entries[workspaceID]?.tabs.title(of: tabID)
    }

    /// Makes or updates one workspace's tabs and splits. Returns its panels.
    private func renderWorkspace(_ workspaceID: UUID, state: AppState) -> Set<UUID> {
        guard let workspace = state.workspacesByID[workspaceID] else { return [] }
        let entry = entries[workspaceID] ?? makeEntry(workspaceID: workspaceID)
        var livePanels = Set<UUID>()

        var items: [TabItem] = []
        for tab in workspace.orderedTabs {
            let renderer = entry.renderers[tab.id] ?? makeRenderer(workspaceID: workspaceID, tabID: tab.id, entry: entry)
            let plan = SplitLayoutPlan.make(workspaceID: workspaceID, tab: tab)
            renderer.render(plan) { panelID in
                frameWidget(panelID: panelID, workspaceID: workspaceID, tab: tab)
            }
            for panelID in tab.layoutTree.allSlotInfos.map(\.panelID) {
                guard let panel = tab.panels[panelID] else { continue }
                livePanels.insert(panelID)
                let frame = frames[panelID]
                frame?.update(PanelFramePresentation.make(panelID: panelID, panel: panel, tab: tab, plan: plan))
                hosts.update(panelID: panelID, panel: panel)
            }
            items.append(TabItem(
                id: tab.id,
                title: tab.displayTitle,
                needsAttention: tab.unreadPanelIDs.isEmpty == false && tab.id != workspace.resolvedSelectedTabID,
                child: renderer.root
            ))
        }
        let liveTabs = Set(workspace.tabIDs)
        entry.renderers = entry.renderers.filter { liveTabs.contains($0.key) }
        entry.tabs.sync(items, selectedID: workspace.resolvedSelectedTabID)
        return livePanels
    }

    /// The workspaces behind the selected one, those with the most to do
    /// first: the coordinator, then agents to resume, then plain shells.
    private static func hiddenWorkspaces(of window: WindowState, in state: AppState) -> [UUID] {
        func rank(_ workspaceID: UUID) -> Int {
            let panels = state.workspacesByID[workspaceID]?.orderedTabs.flatMap(\.panels) ?? []
            if panels.contains(where: { $0.key == state.coordinator?.panelID }) { return 0 }
            let resumesAgent = panels.contains {
                if case .terminal(let terminal) = $0.value { terminal.resumeRecord != nil } else { false }
            }
            return resumesAgent ? 1 : 2
        }
        let ranked = window.workspaceIDs.map { (id: $0, rank: rank($0)) }
        return (0...2).flatMap { rank in ranked.filter { $0.rank == rank }.map(\.id) }
    }

    public var hasRemainingWorkspaces: Bool { remainingWorkspaceIDs?.isEmpty == false }

    /// Makes the hidden workspaces one at a time. Call it when the window is
    /// presented: it waits for the first frame, so the window shows before
    /// this work starts, and input and drawing run between two workspaces.
    public func makeRemainingWorkspaces() {
        guard isMakingRemainingWorkspaces == false, hasRemainingWorkspaces else { return }
        isMakingRemainingWorkspaces = true
        // No frame comes while the compositor hides the window, or on a
        // Broadway display without a viewer.
        let deadline = Date().addingTimeInterval(0.5)
        MainLoop.timeout(milliseconds: 10) { [weak self] in
            guard let self else { return false }
            let hasDrawn = gtk_widget_get_frame_clock(self.stack).map { gdk_frame_clock_get_frame_counter($0) > 0 } ?? false
            if hasDrawn == false, Date() < deadline { return true }
            self.makeNextRemainingWorkspace()
            return false
        }
    }

    /// The window is closing: makes no more workspaces.
    public func teardown() {
        remainingWorkspaceIDs = []
    }

    private func makeNextRemainingWorkspace() {
        let state = store.state
        guard state.window(id: windowID) != nil, let next = remainingWorkspaceIDs?.first else {
            remainingWorkspaceIDs = []
            isMakingRemainingWorkspaces = false
            return
        }
        remainingWorkspaceIDs?.removeFirst()
        _ = renderWorkspace(next, state: state)
        MainLoop.idle { [weak self] in self?.makeNextRemainingWorkspace() }
    }

    /// Re-applies keyboard focus (window became active).
    public func refocus() {
        guard let request = lastFocusRequest else { return }
        hosts.focus(panelID: request.panelID)
    }

    private func makeEntry(workspaceID: UUID) -> WorkspaceEntry {
        let entry = WorkspaceEntry()
        entries[workspaceID] = entry
        gtk_stack_add_named(cast(stack), entry.tabs.widget, workspaceID.uuidString)
        entry.tabs.onSelect = { [weak self] tabID in
            guard let self else { return }
            var actions: [AppAction] = [.selectWorkspaceTab(workspaceID: workspaceID, tabID: tabID)]
            if self.store.state.window(id: self.windowID)?.showsTasksView == true {
                actions.append(.setTasksViewShown(windowID: self.windowID, shown: false))
            }
            self.store.sendNavigation(actions)
        }
        entry.tabs.onCloseRequest = { [weak self] tabID in
            self?.onTabCloseRequest?(workspaceID, tabID)
        }
        entry.tabs.onReorder = { [weak self] tabID, toIndex in
            guard let self, let workspace = self.store.state.workspacesByID[workspaceID],
                  let fromIndex = workspace.tabIDs.firstIndex(of: tabID) else { return }
            if self.store.send(.moveWorkspaceTab(workspaceID: workspaceID, fromIndex: fromIndex, toIndex: toIndex)) == false {
                // Reducer rejected the move: snap the strip back to state.
                self.render(self.store.state, windowIsActive: true)
            }
        }
        return entry
    }

    private func makeRenderer(workspaceID: UUID, tabID: UUID, entry: WorkspaceEntry) -> SplitLayoutRenderer {
        let renderer = SplitLayoutRenderer()
        renderer.onRatioChanged = { [weak self] nodeID, ratio in
            self?.store.send(.setLayoutSplitRatio(workspaceID: workspaceID, nodeID: nodeID, ratio: ratio))
        }
        entry.renderers[tabID] = renderer
        return renderer
    }

    private func frameWidget(panelID: UUID, workspaceID: UUID, tab: WorkspaceTabState) -> WidgetPtr {
        if let frame = frames[panelID] { return frame.root }
        let panel = tab.panels[panelID] ?? .terminal(TerminalPanelState(title: "Terminal", shell: "", cwd: ""))
        let content = hosts.contentWidget(for: panelID, panel: panel, workspaceID: workspaceID, windowID: windowID)
        let frame = PanelFrame(panelID: panelID, content: content)
        frame.onActivate = { [weak self] in
            guard let self,
                  let selection = self.store.state.workspaceSelection(containingPanelID: panelID),
                  SeenUnreadPolicy.clickNeedsFocusAction(workspace: selection.workspace, panelID: panelID) else { return }
            self.store.sendNavigation(.focusPanel(workspaceID: selection.workspaceID, panelID: panelID))
        }
        frame.onClose = { [weak self] in
            guard let self else { return }
            self.hosts.requestClose(panelID: panelID, parent: frame.root) { [weak self] in
                self?.store.send(.closePanel(panelID: panelID))
            }
        }
        frame.onToggleZoom = { [weak self] in
            guard let self,
                  let workspaceID = self.store.state.workspaceSelection(containingPanelID: panelID)?.workspaceID else { return }
            self.store.send(.focusPanel(workspaceID: workspaceID, panelID: panelID))
            self.store.send(.toggleFocusedPanelMode(workspaceID: workspaceID))
        }
        frames[panelID] = frame
        return frame.root
    }
}
