import Combine
import CoreState
import Foundation

struct LocalDocumentCloseConfirmationSummary: Equatable, Sendable {
    let dirtyDraftCount: Int
    let firstDirtyDraftDisplayName: String?
    let saveInProgressCount: Int
    let firstSaveInProgressDisplayName: String?

    static let none = LocalDocumentCloseConfirmationSummary(
        dirtyDraftCount: 0,
        firstDirtyDraftDisplayName: nil,
        saveInProgressCount: 0,
        firstSaveInProgressDisplayName: nil
    )

    var allowsDestructiveConfirmation: Bool {
        saveInProgressCount == 0
    }
}

struct ScratchpadMagnificationChange: Equatable, Sendable {
    let panelID: UUID
    let magnification: Double
}

@MainActor
final class WebPanelRuntimeRegistry: ObservableObject {
    private weak var store: AppStore?
    private var stateObservation: AnyCancellable?
    #if os(macOS)
    private var taskBoardObservation: AnyCancellable?
    private var pageReconciliationScheduled = false
    private var taskHasFinished: (UUID) -> Bool = { _ in false }
    /// Automation can keep a page it opened offscreen until it is shown
    /// or its task finishes. Ordinary UI reads must never create such pages.
    private var offscreenAutomationPanelIDs: Set<UUID> = []
    #endif
    private let registryID = UUID().uuidString
    private var browserRuntimeByPanelID: [UUID: BrowserPanelRuntime] = [:]
    private var browserRuntimeObservationByPanelID: [UUID: AnyCancellable] = [:]
    private var localDocumentRuntimeByPanelID: [UUID: LocalDocumentPanelRuntime] = [:]
    private var localDocumentRuntimeObservationByPanelID: [UUID: AnyCancellable] = [:]
    private var pendingLocalDocumentRevealLineByPanelID: [UUID: Int] = [:]
    private var scratchpadRuntimeByPanelID: [UUID: ScratchpadPanelRuntime] = [:]
    private var scratchpadRuntimeObservationByPanelID: [UUID: AnyCancellable] = [:]
    let scratchpadDocumentStore: ScratchpadDocumentStore
    /// Sends each magnification change that a zoom command makes, so the
    /// window can show the zoom level. The value is not saved.
    let scratchpadMagnificationDidChange = PassthroughSubject<ScratchpadMagnificationChange, Never>()

    init(scratchpadDocumentStore: ScratchpadDocumentStore = ScratchpadDocumentStore()) {
        self.scratchpadDocumentStore = scratchpadDocumentStore
    }

    func bind(store: AppStore) {
        if let existingStore = self.store {
            precondition(existingStore === store, "WebPanelRuntimeRegistry cannot be rebound to a different AppStore.")
        }
        self.store = store
        #if os(macOS)
        stateObservation = store.$state.sink { [weak self] _ in
            self?.schedulePageReconciliation()
        }
        #else
        bindStateObservation(to: store)
        #endif
    }

    #if os(macOS)
    func bind(taskBoard: TaskBoardStore, coordinator: TaskCoordinator) {
        taskHasFinished = { [weak coordinator] taskID in
            guard let coordinator,
                  let record = coordinator.records.record(id: taskID) else { return false }
            return coordinator.finishedReason(record) != nil
        }
        taskBoardObservation = taskBoard.objectWillChange.sink { [weak self] _ in
            self?.schedulePageReconciliation()
        }
        schedulePageReconciliation()
    }
    #endif

    func browserRuntime(for panelID: UUID, forAutomation: Bool = false) -> BrowserPanelRuntime {
        if let runtime = browserRuntimeByPanelID[panelID] {
            return runtime
        }

        let runtime = BrowserPanelRuntime(
            panelID: panelID,
            metadataDidChange: { [weak self] panelID, title, url in
                guard let self else { return }
                _ = self.store?.send(.updateWebPanelMetadata(panelID: panelID, title: title, url: url))
            },
            interactionDidRequestFocus: { [weak self] panelID in
                guard let self else { return }
                _ = self.store?.focusPanel(containing: panelID)
            },
            responderDidRequestFocus: { [weak self] panelID in
                _ = self?.store?.focusPanel(containing: panelID, intent: .restoration)
            },
            openSecondaryURL: { [weak self] panelID, url in
                self?.openURL(url, fromPanelID: panelID) ?? false
            }
        )
        browserRuntimeByPanelID[panelID] = runtime
        browserRuntimeObservationByPanelID[panelID] = runtime.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        pageWasCreated(panelID: panelID, forAutomation: forAutomation)
        return runtime
    }

    func loadedBrowserRuntime(for panelID: UUID) -> BrowserPanelRuntime? {
        browserRuntimeByPanelID[panelID]
    }

    #if os(macOS)
    /// SwiftUI can reevaluate a mounted card before it receives new
    /// selection props. Confirm visibility against the committed model
    /// so that a card cannot recreate a page the registry just released.
    func isPanelOnScreen(_ panelID: UUID, in workspaceID: UUID) -> Bool {
        guard let state = store?.state,
              let selection = state.workspaceSelection(containingWorkspaceID: workspaceID) else { return false }
        return Self.isPanelOnScreen(panelID, selection: selection, state: state)
    }
    #endif

    func localDocumentRuntime(for panelID: UUID, forAutomation: Bool = false) -> LocalDocumentPanelRuntime {
        if let runtime = localDocumentRuntimeByPanelID[panelID] {
            return runtime
        }

        let runtime = LocalDocumentPanelRuntime(
            panelID: panelID,
            metadataDidChange: { [weak self] panelID, title, url in
                guard let self else { return }
                _ = self.store?.send(.updateWebPanelMetadata(panelID: panelID, title: title, url: url))
            },
            interactionDidRequestFocus: { [weak self] panelID in
                guard let self else { return }
                _ = self.store?.focusPanel(containing: panelID)
            },
            responderDidRequestFocus: { [weak self] panelID in
                _ = self?.store?.focusPanel(containing: panelID, intent: .restoration)
            },
            markdownViewMode: store?.localDocumentMarkdownViewMode ?? .formatted,
            markdownViewModeDidChange: { [weak self] mode in
                self?.store?.setLocalDocumentMarkdownViewMode(mode)
            },
            appearance: store?.localDocumentAppearance ?? .system,
            appearanceDidChange: { [weak self] appearance in
                self?.setLocalDocumentAppearance(appearance)
            },
            linkedURLOpener: { [weak self] panelID, url in
                self?.openURL(url, fromPanelID: panelID) ?? false
            }
        )
        localDocumentRuntimeByPanelID[panelID] = runtime
        localDocumentRuntimeObservationByPanelID[panelID] = runtime.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
            #if os(macOS)
            // A hidden editor can finish saving or leave edit mode.
            self?.schedulePageReconciliation()
            #endif
        }
        if let pendingRevealLine = pendingLocalDocumentRevealLineByPanelID.removeValue(forKey: panelID) {
            runtime.requestReveal(lineNumber: pendingRevealLine)
        }
        pageWasCreated(panelID: panelID, forAutomation: forAutomation)
        return runtime
    }

    /// Saves an appearance choice made in one document panel and applies it
    /// to every open document panel. Panels that open later read it from the
    /// store.
    private func setLocalDocumentAppearance(_ appearance: LocalDocumentAppearance) {
        store?.setLocalDocumentAppearance(appearance)
        for runtime in localDocumentRuntimeByPanelID.values {
            runtime.applyAppearance(appearance)
        }
    }

    /// Opens a link that a web panel's page cannot open itself, in the window
    /// that holds the panel, using the app's link routing preferences.
    private func openURL(_ url: URL, fromPanelID panelID: UUID) -> Bool {
        guard let store else {
            return false
        }

        let preferredWindowID = store.state.workspaceSelection(containingPanelID: panelID)?.windowID
        return AppURLRouter.open(
            url,
            preferredWindowID: preferredWindowID,
            appStore: store,
            requestLocalDocumentReveal: { [weak self] panelID, lineNumber in
                self?.requestLocalDocumentReveal(panelID: panelID, lineNumber: lineNumber) ?? false
            }
        )
    }

    func loadedLocalDocumentRuntime(for panelID: UUID) -> LocalDocumentPanelRuntime? {
        localDocumentRuntimeByPanelID[panelID]
    }

    func scratchpadRuntime(
        for panelID: UUID,
        requestSource: String = "unspecified",
        isEffectivelyVisible: Bool? = nil,
        forAutomation: Bool = false
    ) -> ScratchpadPanelRuntime {
        if let runtime = scratchpadRuntimeByPanelID[panelID] {
            return runtime
        }

        let creationStartTime = CFAbsoluteTimeGetCurrent()
        var creationMetadata = [
            "panel_id": panelID.uuidString,
            "request_source": requestSource,
            "registry_id": registryID,
            "process_id": "\(ProcessInfo.processInfo.processIdentifier)",
            "existing_scratchpad_runtime_count": "\(scratchpadRuntimeByPanelID.count)",
        ]
        if let isEffectivelyVisible {
            creationMetadata["is_effectively_visible"] = isEffectivelyVisible ? "true" : "false"
        }
        ToasttyLog.info(
            "Creating Scratchpad panel runtime",
            category: .state,
            metadata: creationMetadata
        )

        let runtime = ScratchpadPanelRuntime(
            panelID: panelID,
            documentStore: scratchpadDocumentStore,
            metadataDidChange: { [weak self] panelID, title, url in
                guard let self else { return }
                _ = self.store?.send(.updateWebPanelMetadata(panelID: panelID, title: title, url: url))
            },
            interactionDidRequestFocus: { [weak self] panelID in
                guard let self else { return }
                _ = self.store?.focusPanel(containing: panelID)
            },
            responderDidRequestFocus: { [weak self] panelID in
                _ = self?.store?.focusPanel(containing: panelID, intent: .restoration)
            },
            openExternalLink: { [weak self] panelID, url in
                guard let store = self?.store else { return }
                let windowID = store.state.workspaceSelection(containingPanelID: panelID)?.windowID
                _ = store.openURLInBrowser(preferredWindowID: windowID, url: url, placement: .rightPanel)
            }
        )
        scratchpadRuntimeByPanelID[panelID] = runtime
        scratchpadRuntimeObservationByPanelID[panelID] = runtime.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        var readyMetadata = creationMetadata
        readyMetadata["created_scratchpad_runtime_count"] = "\(scratchpadRuntimeByPanelID.count)"
        readyMetadata["duration_ms"] = String(format: "%.2f", (CFAbsoluteTimeGetCurrent() - creationStartTime) * 1_000)
        ToasttyLog.info(
            "Created Scratchpad panel runtime",
            category: .state,
            metadata: readyMetadata
        )
        pageWasCreated(panelID: panelID, forAutomation: forAutomation)
        return runtime
    }

    func loadedScratchpadRuntime(for panelID: UUID) -> ScratchpadPanelRuntime? {
        scratchpadRuntimeByPanelID[panelID]
    }

    /// Changes a Scratchpad panel's magnification from a zoom command and
    /// reports the new value on `scratchpadMagnificationDidChange`.
    @discardableResult
    func adjustScratchpadMagnification(
        panelID: UUID,
        adjustment: ScratchpadMagnificationAdjustment
    ) -> Bool {
        guard let runtime = scratchpadRuntimeByPanelID[panelID],
              let magnification = runtime.adjustMagnification(adjustment) else {
            return false
        }
        scratchpadMagnificationDidChange.send(
            ScratchpadMagnificationChange(panelID: panelID, magnification: magnification)
        )
        return true
    }

    #if DEBUG
    func liveScratchpadPanelIDsForTesting(in state: AppState) -> Set<UUID> {
        liveScratchpadPanelIDs(in: state)
    }
    #endif

    func canEnterEditingLocalDocumentPanel(panelID: UUID) -> Bool {
        localDocumentRuntimeByPanelID[panelID]?.canEnterEditFromCommand() == true
    }

    func canSaveLocalDocumentPanel(panelID: UUID) -> Bool {
        localDocumentRuntimeByPanelID[panelID]?.canSaveFromCommand() == true
    }

    func canCancelEditingLocalDocumentPanel(panelID: UUID) -> Bool {
        localDocumentRuntimeByPanelID[panelID]?.canCancelEditFromCommand() == true
    }

    func localDocumentSearchState(panelID: UUID) -> LocalDocumentSearchState? {
        localDocumentRuntimeByPanelID[panelID]?.searchState()
    }

    func isLocalDocumentSearchFieldFocused(panelID: UUID) -> Bool {
        localDocumentRuntimeByPanelID[panelID]?.isSearchFieldFocused() == true
    }

    @discardableResult
    func enterEditingLocalDocumentPanel(panelID: UUID) -> Bool {
        localDocumentRuntimeByPanelID[panelID]?.enterEditFromCommand() == true
    }

    @discardableResult
    func saveLocalDocumentPanel(panelID: UUID) -> Bool {
        localDocumentRuntimeByPanelID[panelID]?.saveFromCommand() == true
    }

    @discardableResult
    func cancelEditingLocalDocumentPanel(panelID: UUID) -> Bool {
        localDocumentRuntimeByPanelID[panelID]?.cancelEditFromCommand() == true
    }

    @discardableResult
    func startSearchLocalDocumentPanel(panelID: UUID) -> Bool {
        localDocumentRuntime(for: panelID).startSearch()
    }

    func updateSearchQueryLocalDocumentPanel(_ query: String, panelID: UUID) {
        localDocumentRuntime(for: panelID).updateSearchQuery(query)
    }

    @discardableResult
    func findNextLocalDocumentPanel(panelID: UUID) -> Bool {
        localDocumentRuntimeByPanelID[panelID]?.findNext() == true
    }

    @discardableResult
    func findPreviousLocalDocumentPanel(panelID: UUID) -> Bool {
        localDocumentRuntimeByPanelID[panelID]?.findPrevious() == true
    }

    @discardableResult
    func endSearchLocalDocumentPanel(panelID: UUID) -> Bool {
        localDocumentRuntimeByPanelID[panelID]?.endSearch() == true
    }

    /// Gives the web view of a browser, Markdown or Scratchpad panel the
    /// keyboard. Returns false for a panel without a loaded web view.
    @discardableResult
    func focusWebView(panelID: UUID) -> Bool {
        if let runtime = browserRuntimeByPanelID[panelID] {
            return runtime.focusWebView()
        }
        if let runtime = localDocumentRuntimeByPanelID[panelID] {
            return runtime.focusWebView()
        }
        if let runtime = scratchpadRuntimeByPanelID[panelID] {
            return runtime.focusWebView()
        }
        return false
    }

    @discardableResult
    func restoreLocalDocumentFocusAfterSearch(panelID: UUID) -> Bool {
        localDocumentRuntimeByPanelID[panelID]?.focusWebView() == true
    }

    func localDocumentCloseConfirmationState(panelID: UUID) -> LocalDocumentCloseConfirmationState? {
        localDocumentRuntimeByPanelID[panelID]?.closeConfirmationState()
    }

    func localDocumentCloseConfirmationSummary(panelIDs: some Sequence<UUID>) -> LocalDocumentCloseConfirmationSummary {
        var dirtyDraftCount = 0
        var firstDirtyDraftDisplayName: String?
        var saveInProgressCount = 0
        var firstSaveInProgressDisplayName: String?

        for panelID in panelIDs {
            guard let state = localDocumentCloseConfirmationState(panelID: panelID) else {
                continue
            }

            switch state.kind {
            case .dirtyDraft:
                dirtyDraftCount += 1
                if firstDirtyDraftDisplayName == nil {
                    firstDirtyDraftDisplayName = state.displayName
                }

            case .saveInProgress:
                saveInProgressCount += 1
                if firstSaveInProgressDisplayName == nil {
                    firstSaveInProgressDisplayName = state.displayName
                }
            }
        }

        guard dirtyDraftCount > 0 || saveInProgressCount > 0 else {
            return .none
        }
        return LocalDocumentCloseConfirmationSummary(
            dirtyDraftCount: dirtyDraftCount,
            firstDirtyDraftDisplayName: firstDirtyDraftDisplayName,
            saveInProgressCount: saveInProgressCount,
            firstSaveInProgressDisplayName: firstSaveInProgressDisplayName
        )
    }

    @discardableResult
    func requestLocalDocumentReveal(panelID: UUID, lineNumber: Int) -> Bool {
        guard lineNumber > 0,
              let store else {
            return false
        }

        let liveLocalDocumentPanelIDs = liveLocalDocumentPanelIDs(in: store.state)
        guard liveLocalDocumentPanelIDs.contains(panelID) else {
            return false
        }

        if let runtime = localDocumentRuntimeByPanelID[panelID] {
            runtime.requestReveal(lineNumber: lineNumber)
        } else {
            pendingLocalDocumentRevealLineByPanelID[panelID] = lineNumber
        }
        return true
    }
}

private extension WebPanelRuntimeRegistry {
    func pageWasCreated(panelID: UUID, forAutomation: Bool) {
        #if os(macOS)
        if forAutomation, let state = store?.state,
           let selection = state.workspaceSelection(containingPanelID: panelID),
           !Self.isPanelOnScreen(panelID, selection: selection, state: state) {
            offscreenAutomationPanelIDs.insert(panelID)
        }
        schedulePageReconciliation()
        #endif
    }

    #if os(macOS)
    static func isPanelOnScreen(_ panelID: UUID, selection: WindowWorkspaceSelection, state: AppState) -> Bool {
        state.selectedWorkspaceID(in: selection.windowID) == selection.workspaceID &&
            visiblePanelIDs(in: selection.workspace, window: selection.window).contains(panelID)
    }

    func schedulePageReconciliation() {
        guard !pageReconciliationScheduled else { return }
        pageReconciliationScheduled = true
        // Combine publishes before the store or board changes. Coalesce bursts
        // of updates and read the committed state outside the view update.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pageReconciliationScheduled = false
            self.reconcilePages()
        }
    }

    func reconcilePages() {
        guard let state = store?.state else { return }
        var loaded = Set(browserRuntimeByPanelID.keys)
        loaded.formUnion(localDocumentRuntimeByPanelID.keys)
        loaded.formUnion(scratchpadRuntimeByPanelID.keys)
        let tracked = loaded.union(pendingLocalDocumentRevealLineByPanelID.keys)
        guard !tracked.isEmpty else { return }
        let selectedWindowsByWorkspaceID: [UUID: WindowState] = Dictionary(
            state.windows.compactMap { window in
                (window.selectedWorkspaceID ?? window.workspaceIDs.first).map { ($0, window) }
            },
            uniquingKeysWith: { first, _ in first }
        )
        var keep = Set<UUID>()
        var liveLocalDocuments = Set<UUID>()
        for workspace in state.workspacesByID.values {
            let panels = workspace.allPanelsByID
            let workspacePanels = tracked.intersection(panels.keys)
            guard !workspacePanels.isEmpty else { continue }
            let window = selectedWindowsByWorkspaceID[workspace.id]
            let shown = window.map { Self.visiblePanelIDs(in: workspace, window: $0) } ?? []
            offscreenAutomationPanelIDs.subtract(shown)
            let finished = workspace.doneAt != nil || workspace.taskID.map(taskHasFinished) == true
            for panelID in workspacePanels {
                guard case .web(let webState)? = panels[panelID] else { continue }
                if webState.definition == .localDocument {
                    liveLocalDocuments.insert(panelID)
                    if localDocumentRuntimeByPanelID[panelID]?.keepsPageAliveWhileHidden == true {
                        keep.insert(panelID)
                        continue
                    }
                }
                if loaded.contains(panelID), shown.contains(panelID) ||
                    (!finished && (window != nil || offscreenAutomationPanelIDs.contains(panelID))) {
                    keep.insert(panelID)
                }
            }
        }
        let released = loaded.subtracting(keep)
        offscreenAutomationPanelIDs.formIntersection(keep)
        pendingLocalDocumentRevealLineByPanelID = pendingLocalDocumentRevealLineByPanelID.filter {
            liveLocalDocuments.contains($0.key)
        }
        guard !released.isEmpty else { return }
        objectWillChange.send()
        for panelID in released {
            browserRuntimeObservationByPanelID.removeValue(forKey: panelID)
            localDocumentRuntimeObservationByPanelID.removeValue(forKey: panelID)
            scratchpadRuntimeObservationByPanelID.removeValue(forKey: panelID)
            browserRuntimeByPanelID.removeValue(forKey: panelID)
            if let runtime = localDocumentRuntimeByPanelID.removeValue(forKey: panelID),
               liveLocalDocuments.contains(panelID), let line = runtime.pendingRevealLine {
                pendingLocalDocumentRevealLineByPanelID[panelID] = line
            }
            scratchpadRuntimeByPanelID.removeValue(forKey: panelID)
        }
        ToasttyLog.debug("Released web panel runtimes", category: .state, metadata: [
            "panel_ids": released.map(\.uuidString).sorted().joined(separator: ","),
        ])
    }

    static func visiblePanelIDs(in workspace: WorkspaceState, window: WindowState) -> Set<UUID> {
        guard !window.showsTasksView, let tab = workspace.selectedTab else { return [] }
        var visible = Set<UUID>()
        if !tab.rightAuxPanelMaximized {
            let layout = WorkspaceSplitTree(root: tab.layoutTree).renderedLayout(
                workspaceID: workspace.id,
                focusedPanelModeActive: tab.focusedPanelModeActive,
                focusedPanelID: tab.focusedPanelID,
                focusModeRootNodeID: tab.focusModeRootNodeID
            )
            visible.formUnion(layout.layoutTree.allSlotInfos.map(\.panelID))
        }
        if tab.rightAuxPanel.isVisible, !tab.focusedPanelModeActive,
           let panelID = RightAuxPanelView.mountedContentTab(in: tab.rightAuxPanel)?.panelID {
            visible.insert(panelID)
        }
        return visible
    }

    #else
    func bindStateObservation(to store: AppStore) {
        stateObservation?.cancel()
        synchronize(with: store.state)
        stateObservation = store.$state.sink { [weak self] state in
            self?.synchronize(with: state)
        }
    }

    func synchronize(with state: AppState) {
        let liveBrowserPanelIDs = liveBrowserPanelIDs(in: state)
        browserRuntimeByPanelID = browserRuntimeByPanelID.filter { panelID, _ in
            liveBrowserPanelIDs.contains(panelID)
        }
        browserRuntimeObservationByPanelID = browserRuntimeObservationByPanelID.filter { panelID, _ in
            liveBrowserPanelIDs.contains(panelID)
        }

        let liveLocalDocumentPanelIDs = liveLocalDocumentPanelIDs(in: state)
        localDocumentRuntimeByPanelID = localDocumentRuntimeByPanelID.filter { panelID, _ in
            liveLocalDocumentPanelIDs.contains(panelID)
        }
        localDocumentRuntimeObservationByPanelID = localDocumentRuntimeObservationByPanelID.filter { panelID, _ in
            liveLocalDocumentPanelIDs.contains(panelID)
        }
        pendingLocalDocumentRevealLineByPanelID = pendingLocalDocumentRevealLineByPanelID.filter { panelID, _ in
            liveLocalDocumentPanelIDs.contains(panelID)
        }

        let previousScratchpadPanelIDs = Set(scratchpadRuntimeByPanelID.keys)
        let liveScratchpadPanelIDs = liveScratchpadPanelIDs(in: state)
        let removedScratchpadPanelIDs = previousScratchpadPanelIDs.subtracting(liveScratchpadPanelIDs)
        if removedScratchpadPanelIDs.isEmpty == false {
            ToasttyLog.info(
                "Pruning stale Scratchpad panel runtimes",
                category: .state,
                metadata: [
                    "registry_id": registryID,
                    "process_id": "\(ProcessInfo.processInfo.processIdentifier)",
                    "previous_scratchpad_runtime_count": "\(previousScratchpadPanelIDs.count)",
                    "live_scratchpad_panel_count": "\(liveScratchpadPanelIDs.count)",
                    "removed_panel_ids": removedScratchpadPanelIDs
                        .map(\.uuidString)
                        .sorted()
                        .joined(separator: ","),
                ]
            )
        }
        scratchpadRuntimeByPanelID = scratchpadRuntimeByPanelID.filter { panelID, _ in
            liveScratchpadPanelIDs.contains(panelID)
        }
        scratchpadRuntimeObservationByPanelID = scratchpadRuntimeObservationByPanelID.filter { panelID, _ in
            liveScratchpadPanelIDs.contains(panelID)
        }
    }

    func liveBrowserPanelIDs(in state: AppState) -> Set<UUID> {
        state.workspacesByID.values.reduce(into: Set<UUID>()) { result, workspace in
            for (panelID, panelState) in workspace.allPanelsByID {
                guard case .web(let webState) = panelState,
                      webState.definition == .browser else {
                    continue
                }
                result.insert(panelID)
            }
        }
    }
    #endif

    func liveLocalDocumentPanelIDs(in state: AppState) -> Set<UUID> {
        state.workspacesByID.values.reduce(into: Set<UUID>()) { result, workspace in
            for (panelID, panelState) in workspace.allPanelsByID {
                guard case .web(let webState) = panelState,
                      webState.definition == .localDocument else {
                    continue
                }
                result.insert(panelID)
            }
        }
    }

    func liveScratchpadPanelIDs(in state: AppState) -> Set<UUID> {
        state.workspacesByID.values.reduce(into: Set<UUID>()) { result, workspace in
            for (panelID, panelState) in workspace.allPanelsByID {
                guard case .web(let webState) = panelState,
                      webState.definition == .scratchpad else {
                    continue
                }
                result.insert(panelID)
            }
        }
    }
}
