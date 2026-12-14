import AppKit
import CoreState
import Foundation

private struct NextActiveCycleAnchor: Equatable {
    let windowID: UUID
    let workspaceID: UUID
    let selectedTabID: UUID
    let focusedPanelID: UUID?
}

private enum NextActiveCycleSegment: String, Equatable {
    case actionRequired = "fallback_attention"
    case review = "fallback_review"
    case workingForward = "fallback_working"
    case later = "fallback_later"
    case workingWrapped = "fallback_working_wrapped"
}

private struct NextActiveCycleEntry: Equatable {
    let panelID: UUID
    let segment: NextActiveCycleSegment
}

private struct NextActiveCycleState: Equatable {
    let anchor: NextActiveCycleAnchor
    let entries: [NextActiveCycleEntry]
    let lastReturnedIndex: Int
}

private struct ScratchpadPanelSelection {
    let windowID: UUID
    let workspaceID: UUID
    let workspace: WorkspaceState
    let scratchpad: ScratchpadState
}

private struct ScratchpadPanelLinkUpdate {
    let windowID: UUID
    let workspaceID: UUID
    let documentID: UUID
    let revision: Int
}

private struct ScratchpadLinkedPanel {
    let panelID: UUID
    let sessionID: String
}

private enum WorkspaceCommandTarget {
    case existingWindow(UUID)
    case newWindow
}

enum NavigationIntent: Equatable {
    case user
    case restoration
    case history
}

@MainActor
final class AppStore: ObservableObject {
    typealias ActionAppliedObserver = @MainActor (AppAction, AppState, AppState) -> Void
    typealias CommandCreateWindowFrameProvider = @MainActor () -> CGRectCodable?
    typealias WindowActivationHandler = @MainActor (UUID) -> Void
    typealias AppIsActiveProvider = @MainActor () -> Bool
    private static let newWindowCascadeOffset: Double = 30
    static let nextUnreadOrActionRequiredFallbackStatusKinds: Set<SessionStatusKind> = [
        .needsApproval,
        .error,
    ]
    static let nextUnreadOrWorkingFallbackStatusKinds: Set<SessionStatusKind> = [.working]

    @Published private(set) var navigationHistory = NavigationHistory()
    // A synchronous command can select a workspace and then a panel. Only its
    // outer boundary records; this scope never survives an await or callback.
    private var navigationDepth = 0
    private var navigationGeneration: UInt = 0
    private var navigationOriginPanelID: UUID?

    @Published private(set) var state: AppState
    @Published private(set) var hasAutoOpenedGettingStartedPanelThisLaunch = false
    @Published private(set) var askBeforeQuitting: Bool
    /// What a subspace's Merge button and shortcut do; the user picks it from
    /// the button's menu, and it applies to every workspace.
    @Published private(set) var workspaceMergeMode: WorkspaceMergeMode
    /// Whether the subspace Merge button, its menu items, and its shortcut
    /// show at all. Read once at launch from a hidden defaults key.
    let isWorkspaceMergeEnabled: Bool
    /// How Markdown panels open: formatted or as source. The last choice made
    /// in any Markdown panel's header sets it, and it persists across launches.
    private(set) var localDocumentMarkdownViewMode: LocalDocumentMarkdownViewMode
    /// Light or dark colors for every document panel, or the app's
    /// appearance. Set from any document panel's right-click menu; it
    /// persists across launches.
    private(set) var localDocumentAppearance: LocalDocumentAppearance
    @Published private(set) var urlRoutingPreferences = URLRoutingPreferences()
    @Published private(set) var localDocumentRoutingPreferences = LocalDocumentRoutingPreferences()
    @Published private(set) var recentRightPanelItems: [RecentRightPanelItem]

    /// The coordinator's panel shows its terminal in place of the chat. The
    /// user sets it for a login, a folder-trust or a permission prompt. It
    /// is not saved: a relaunch shows the chat again.
    @Published var coordinatorShowsTerminal = false

    /// Set by workspace rename commands; the sidebar in the target window
    /// observes this to enter inline-rename mode for the target workspace.
    @Published var pendingRenameWorkspaceRequest: PendingWorkspaceRenameRequest?
    /// Set by tab rename commands; the selected workspace view in the target
    /// window observes this to enter inline-rename mode for the target tab.
    @Published var pendingRenameWorkspaceTabRequest: PendingWorkspaceTabRenameRequest?
    /// Set by the Close Tab command; the target window's workspace view runs
    /// the same close, with its confirmation, as the tab's close button.
    @Published var pendingCloseWorkspaceTabRequest: PendingWorkspaceTabCloseRequest?
    @Published var pendingCloseWorkspaceRequest: PendingWorkspaceCloseRequest?
    /// Set by exhausted navigation commands so the target sidebar can briefly
    /// pulse the currently selected session row, or the workspace row when no
    /// session row is visible.
    @Published var pendingSidebarSessionFlashRequest: PendingSidebarSessionFlashRequest?
    /// Set by explicit panel navigation so the target workspace view can briefly
    /// pulse the destination terminal panel.
    @Published var pendingPanelFlashRequest: PendingPanelFlashRequest?
    /// Set by blank browser creation so the target panel can focus its
    /// location field once the browser chrome is visible.
    @Published var pendingBrowserLocationFocusRequest: PendingBrowserLocationFocusRequest?

    private let reducer = AppReducer()
    private let persistUserSettings: Bool
    private let commandCreateWindowFrameProvider: CommandCreateWindowFrameProvider
    private let windowActivationHandler: WindowActivationHandler
    private let appIsActiveProvider: AppIsActiveProvider
    private let recentRightPanelItemsStore: RightPanelRecentItemsStore
    private var actionAppliedObservers: [UUID: ActionAppliedObserver] = [:]
    private var nextActiveCycleState: NextActiveCycleState?
    private var browserRecentItemIDByPanelID: [UUID: RecentRightPanelItemID] = [:]
    // Defaults belong to exact live sessions, not the selected panel or window.
    @Published private var defaultScratchpadDocumentIDsBySessionID: [String: UUID] = [:]

    init(
        state: AppState = .bootstrap(),
        persistTerminalFontPreference: Bool = true,
        initialAskBeforeQuitting: Bool = true,
        initialWorkspaceMergeMode: WorkspaceMergeMode = .mergeAndCleanUp,
        isWorkspaceMergeEnabled: Bool = false,
        initialLocalDocumentMarkdownViewMode: LocalDocumentMarkdownViewMode = .formatted,
        initialLocalDocumentAppearance: LocalDocumentAppearance = .system,
        commandCreateWindowFrameProvider: @escaping CommandCreateWindowFrameProvider = AppStore.currentCommandCreateWindowFrame,
        windowActivationHandler: @escaping WindowActivationHandler = AppStore.activateWindowInAppKit,
        appIsActiveProvider: @escaping AppIsActiveProvider = { NSApplication.shared.isActive },
        recentRightPanelItemsStore: RightPanelRecentItemsStore = .inMemory()
    ) {
        self.state = state
        askBeforeQuitting = initialAskBeforeQuitting
        workspaceMergeMode = initialWorkspaceMergeMode
        self.isWorkspaceMergeEnabled = isWorkspaceMergeEnabled
        localDocumentMarkdownViewMode = initialLocalDocumentMarkdownViewMode
        localDocumentAppearance = initialLocalDocumentAppearance
        self.recentRightPanelItems = recentRightPanelItemsStore.items
        // This flag suppresses all UserDefaults-backed writes in tests and automation runs.
        persistUserSettings = persistTerminalFontPreference
        self.commandCreateWindowFrameProvider = commandCreateWindowFrameProvider
        self.windowActivationHandler = windowActivationHandler
        self.appIsActiveProvider = appIsActiveProvider
        self.recentRightPanelItemsStore = recentRightPanelItemsStore
        navigationOriginPanelID = resolvedNavigationPanelID
    }

    @discardableResult
    func send(_ action: AppAction, source: AppActionSource = .unknown) -> Bool {
        let actionName = action.logName
        ToasttyLog.debug(
            "Dispatching app action",
            category: .store,
            metadata: ["action": actionName]
        )
        var next = state
        let previousState = state
        guard reducer.send(action, state: &next) else {
            ToasttyLog.warning(
                "Reducer rejected app action",
                category: .store,
                metadata: ["action": actionName]
            )
            return false
        }
        state = next
        pruneScratchpadDefaults()
        if navigationDepth == 0 {
            // Native key-window notifications restore focus; a later actual
            // click must still be able to record the previous app location.
            if case .selectWindow = action {
                // Keep the last location until an intentional visit.
            } else if navigationOriginPanelID == Self.resolvedNavigationPanelID(in: previousState) {
                navigationOriginPanelID = resolvedNavigationPanelID
            }
        }
        recordRecentRightPanelItemIfNeeded(
            for: action,
            previousState: previousState,
            nextState: next
        )
        logDestructiveLayoutActionIfNeeded(
            action: action,
            source: source,
            previousState: previousState,
            nextState: next
        )
        prunePendingCommandRequests()
        let observers = Array(actionAppliedObservers.values)
        for observer in observers {
            observer(action, previousState, next)
        }
        ToasttyLog.debug(
            "Applied app action",
            category: .store,
            metadata: [
                "action": actionName,
                "selected_window_id": state.selectedWindowID?.uuidString ?? "<none>",
            ]
        )
        return true
    }

    /// Invalidates runtime provenance when unread state is restored or replaced.
    private(set) var stateReplacementGeneration: UInt64 = 0

    func replaceState(_ state: AppState, source: AppActionSource = .unknown) {
        let previousState = self.state
        stateReplacementGeneration &+= 1
        self.state = state
        defaultScratchpadDocumentIDsBySessionID.removeAll()
        nextActiveCycleState = nil
        navigationGeneration &+= 1
        navigationHistory.clear()
        navigationOriginPanelID = resolvedNavigationPanelID
        logStateReplacementIfNeeded(
            source: source,
            previousState: previousState,
            nextState: state
        )
    }

    var canNavigateBack: Bool { navigationDestination(.back) != nil }
    var canNavigateForward: Bool { navigationDestination(.forward) != nil }
    var navigationBackHelp: String { navigationHelp(.back) }
    var navigationForwardHelp: String { navigationHelp(.forward) }

    @discardableResult
    func navigateBack() -> Bool { traverseHistory(.back) }

    @discardableResult
    func navigateForward() -> Bool { traverseHistory(.forward) }

    @discardableResult
    func sendNavigation(_ action: AppAction, source: AppActionSource = .unknown) -> Bool {
        let previousPanelID = resolvedNavigationPanelID
        return performNavigation(recordIf: { succeeded in
            guard succeeded else { return false }
            if previousPanelID != self.resolvedNavigationPanelID { return true }
            // An explicit click after a native window activation still counts.
            // Creating or updating a hidden panel does not visit that window.
            switch action {
            case .focusPanel(let workspaceID, let panelID):
                return self.state.selectedWorkspaceSelection()?.workspaceID == workspaceID &&
                    self.resolvedNavigationPanelID == panelID
            case .selectWorkspace(let windowID, let workspaceID):
                return self.state.selectedWindowID == windowID &&
                    self.state.selectedWorkspaceSelection()?.workspaceID == workspaceID
            default:
                return false
            }
        }) { send(action, source: source) }
    }

    /// Explicit synchronous navigation boundary. Maintenance and replay scopes
    /// suppress nested recording without suppressing any later input event.
    func performNavigation<T>(
        intent: NavigationIntent = .user,
        recordIf: (T) -> Bool = { _ in true },
        _ operation: () throws -> T
    ) rethrows -> T {
        let isOutermost = navigationDepth == 0
        let origin = navigationOriginPanelID
        let previousPanelID = resolvedNavigationPanelID
        let generation = navigationGeneration
        var completed = false
        navigationDepth += 1
        defer {
            navigationDepth -= 1
            if isOutermost, generation == navigationGeneration {
                let destination = resolvedNavigationPanelID
                if completed, intent == .user, let destination {
                    let liveOrigin = origin.flatMap {
                        state.workspaceSelection(containingPanelID: $0) == nil ? nil : $0
                    }
                    navigationHistory.recordVisit(from: liveOrigin, to: destination)
                }
                if completed || destination != previousPanelID {
                    navigationOriginPanelID = destination
                }
            }
        }
        let result = try operation()
        completed = recordIf(result)
        return result
    }

    private var resolvedNavigationPanelID: UUID? {
        Self.resolvedNavigationPanelID(in: state)
    }

    private static func resolvedNavigationPanelID(in state: AppState) -> UUID? {
        guard let windowID = state.selectedWindowID,
              let workspace = state.workspaceSelection(in: windowID)?.workspace else { return nil }
        if workspace.rightAuxPanel.isVisible,
           let panelID = workspace.rightAuxPanel.focusedPanelID,
           workspace.rightAuxPanel.panelState(for: panelID) != nil {
            return panelID
        }
        return workspace.selectedTab?.resolvedFocusedPanelID
    }

    private func navigationDestination(_ direction: NavigationHistoryDirection) -> NavigationHistoryDestination? {
        navigationHistory.destination(direction: direction, currentPanelID: resolvedNavigationPanelID) {
            state.workspaceSelection(containingPanelID: $0) != nil
        }
    }

    private func navigationHelp(_ direction: NavigationHistoryDirection) -> String {
        let label = direction == .back ? "Back" : "Forward"
        guard let destination = navigationDestination(direction),
              let owner = state.workspaceSelection(containingPanelID: destination.panelID),
              let panel = owner.workspace.panelState(for: destination.panelID) else { return label }
        let mainTabID = owner.workspace.tabID(containingPanelID: destination.panelID)
            ?? owner.workspace.rightAuxPanelTabLocation(containingPanelID: destination.panelID)?.mainTabID
        let tabTitle = mainTabID.flatMap { owner.workspace.tab(id: $0)?.displayTitle } ?? "Tab"
        return "\(label) to \(owner.workspace.title) / \(tabTitle) / \(panel.notificationLabel)"
    }

    private func traverseHistory(_ direction: NavigationHistoryDirection) -> Bool {
        guard navigationDepth == 0,
              let destination = navigationDestination(direction),
              let owner = state.workspaceSelection(containingPanelID: destination.panelID) else { return false }
        guard focusPanel(
            windowID: owner.windowID,
            workspaceID: owner.workspaceID,
            panelID: destination.panelID,
            flashPanelOnSuccess: true,
            alwaysActivateWindow: true,
            intent: .history
        ), resolvedNavigationPanelID == destination.panelID,
           navigationHistory.entries.indices.contains(destination.index),
           navigationHistory.entries[destination.index] == destination.panelID else { return false }
        return navigationHistory.commitTraversal(to: destination.index)
    }

    private func logDestructiveLayoutActionIfNeeded(
        action: AppAction,
        source: AppActionSource,
        previousState: AppState,
        nextState: AppState
    ) {
        guard action.isDestructiveLayoutAction else { return }
        var metadata = LayoutAuditDiff(
            before: LayoutAuditSummary(state: previousState),
            after: LayoutAuditSummary(state: nextState)
        ).metadata
        metadata["action"] = action.logName
        metadata["mutation"] = "destructive_layout_action"
        metadata.merge(action.layoutAuditTargetMetadata) { current, _ in current }
        metadata.merge(source.metadata) { current, _ in current }
        ToasttyLog.info(
            "Applied destructive layout action",
            category: .store,
            metadata: metadata
        )
    }

    private func logStateReplacementIfNeeded(
        source: AppActionSource,
        previousState: AppState,
        nextState: AppState
    ) {
        let diff = LayoutAuditDiff(
            before: LayoutAuditSummary(state: previousState),
            after: LayoutAuditSummary(state: nextState)
        )
        guard diff.didDropContainerLayout || diff.removedPanelIDs.isEmpty == false else { return }

        var metadata = diff.metadata
        metadata["mutation"] = "replace_state"
        metadata.merge(source.metadata) { current, _ in current }
        ToasttyLog.info(
            "Replaced app layout state",
            category: .store,
            metadata: metadata
        )
    }

    func window(id windowID: UUID) -> WindowState? {
        state.window(id: windowID)
    }

    func selectedWorkspaceID(in windowID: UUID) -> UUID? {
        state.selectedWorkspaceID(in: windowID)
    }

    func selectedWorkspace(in windowID: UUID) -> WorkspaceState? {
        state.workspaceSelection(in: windowID)?.workspace
    }

    @discardableResult
    func selectWorkspace(
        windowID: UUID,
        workspaceID: UUID,
        preferringUnreadSessionPanelIn sessionRuntimeStore: SessionRuntimeStore?
    ) -> Bool {
        return performNavigation(recordIf: { $0 }) {
            let previousWorkspaceID = selectedWorkspaceID(in: windowID)
            guard send(.selectWorkspace(windowID: windowID, workspaceID: workspaceID)) else {
                return false
            }

            guard previousWorkspaceID != workspaceID,
                  let sessionRuntimeStore,
                  let workspace = state.workspacesByID[workspaceID],
                  let preferredPanelID = sessionRuntimeStore.preferredUnreadStatusPanelID(in: workspace) else {
                return true
            }

            _ = send(.focusPanel(workspaceID: workspaceID, panelID: preferredPanelID))
            return true
        }
    }

    func commandWindowID(preferredWindowID: UUID?) -> UUID? {
        guard case .existingWindow(let windowID)? = createWorkspaceCommandTarget(preferredWindowID: preferredWindowID) else {
            return nil
        }
        return windowID
    }

    func commandSelection(preferredWindowID: UUID?) -> WindowCommandSelection? {
        if let preferredWindowID {
            // A focused scene/window should be authoritative. If SwiftUI is still
            // tearing it down, disable the command rather than rerouting it to
            // whichever window happens to be globally selected next.
            guard let selection = state.workspaceSelection(in: preferredWindowID) else {
                return nil
            }
            return WindowCommandSelection(
                windowID: selection.windowID,
                window: selection.window,
                workspace: selection.workspace
            )
        }

        guard let selection = state.selectedWorkspaceSelection() else {
            return nil
        }

        return WindowCommandSelection(
            windowID: selection.windowID,
            window: selection.window,
            workspace: selection.workspace
        )
    }

    func canCreateWorkspaceFromCommand(preferredWindowID: UUID?) -> Bool {
        createWorkspaceCommandTarget(preferredWindowID: preferredWindowID) != nil
    }

    func preferredLocalDocumentOpenDirectoryURL(preferredWindowID: UUID?) -> URL? {
        guard let selection = commandSelection(preferredWindowID: preferredWindowID),
              let focusedPanelID = selection.workspace.focusedPanelID,
              selection.workspace.slotID(containingPanelID: focusedPanelID) != nil,
              case .terminal(let terminalState)? = selection.workspace.panels[focusedPanelID],
              let cwd = terminalState.expectedProcessWorkingDirectory else {
            return nil
        }

        var isDirectory = ObjCBool(false)
        guard FileManager.default.fileExists(atPath: cwd, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            return nil
        }

        // The picker should follow the terminal's live cwd, not a restored
        // launch seed that may no longer reflect the shell's current location.
        return URL(fileURLWithPath: cwd, isDirectory: true)
    }

    func focusedBrowserPanelSelection(
        preferredWindowID: UUID?
    ) -> FocusedBrowserPanelCommandSelection? {
        guard let selection = commandSelection(preferredWindowID: preferredWindowID),
              selection.window.workspaceIsCovered == false,
              let focusedPanel = Self.focusedCommandPanel(in: selection.workspace),
              case .web(let webState) = focusedPanel.panelState,
              webState.definition == .browser else {
            return nil
        }

        return FocusedBrowserPanelCommandSelection(
            windowID: selection.windowID,
            workspaceID: selection.workspace.id,
            panelID: focusedPanel.panelID
        )
    }

    func focusedLocalDocumentPanelSelection(
        preferredWindowID: UUID?
    ) -> FocusedLocalDocumentPanelCommandSelection? {
        guard let selection = commandSelection(preferredWindowID: preferredWindowID),
              selection.window.workspaceIsCovered == false,
              let focusedPanel = Self.focusedCommandPanel(in: selection.workspace),
              case .web(let webState) = focusedPanel.panelState,
              webState.definition == .localDocument else {
            return nil
        }

        return FocusedLocalDocumentPanelCommandSelection(
            windowID: selection.windowID,
            workspaceID: selection.workspace.id,
            panelID: focusedPanel.panelID
        )
    }

    /// `coordinatorChatCovers` says whether the coordinator's chat covers a
    /// terminal panel. Text size commands then change the chat's text, not
    /// the hidden terminal's font. `coordinatorDockHasKeyboard` says whether
    /// the field of the coordinator's dock has a window's keyboard: the
    /// commands then change the chat's text, not the focused panel's.
    /// While the Tasks view or a Scratchpad preview covers the workspace,
    /// the commands have no target, so they do not change a panel the user
    /// cannot see. The dock stays visible beside it, so its chat keeps its
    /// target.
    func focusedScaleCommandTarget(
        preferredWindowID: UUID?,
        coordinatorChatCovers: (UUID) -> Bool = { _ in false },
        coordinatorDockHasKeyboard: (UUID) -> Bool = { _ in false }
    ) -> FocusedScaleCommandTarget? {
        guard let selection = commandSelection(preferredWindowID: preferredWindowID) else { return nil }
        if coordinatorDockHasKeyboard(selection.windowID) {
            return .coordinatorChat(windowID: selection.windowID)
        }
        guard selection.window.workspaceIsCovered == false,
              let focusedPanel = Self.focusedCommandPanel(in: selection.workspace) else {
            return nil
        }

        switch focusedPanel.panelState {
        case .terminal:
            if coordinatorChatCovers(focusedPanel.panelID) {
                return .coordinatorChat(windowID: selection.windowID)
            }
            return .terminal(windowID: selection.windowID)
        case .web(let webState):
            switch webState.definition {
            case .localDocument:
                return .markdown(windowID: selection.windowID)
            case .browser:
                return .browser(windowID: selection.windowID, panelID: focusedPanel.panelID)
            case .scratchpad:
                return .scratchpad(windowID: selection.windowID, panelID: focusedPanel.panelID)
            case .diff:
                return nil
            }
        }
    }

    @discardableResult
    func createWorkspaceTabFromCommand(preferredWindowID: UUID?) -> Bool {
        guard let selection = commandSelection(preferredWindowID: preferredWindowID) else {
            return false
        }

        return sendNavigation(
            .createWorkspaceTab(
                workspaceID: selection.workspace.id,
                seed: windowLaunchSeed(from: selection)
            )
        )
    }

    @discardableResult
    func createBrowserPanel(
        workspaceID: UUID,
        request: BrowserPanelCreateRequest
    ) -> Bool {
        guard let existingWorkspace = state.workspacesByID[workspaceID] else {
            return false
        }

        let existingPanelIDs = Set(existingWorkspace.allPanelsByID.keys)
        let shouldRequestLocationFocus = request.initialURL == nil

        guard sendNavigation(
            .createWebPanel(
                workspaceID: workspaceID,
                panel: WebPanelState(
                    definition: .browser,
                    initialURL: request.initialURL
                ),
                placement: request.resolvedPlacement
            )
        ) else {
            return false
        }

        guard shouldRequestLocationFocus,
              let selection = state.workspaceSelection(containingWorkspaceID: workspaceID),
              let createdPanelID = createdBrowserPanelID(
                  in: selection.workspace,
                  previousPanelIDs: existingPanelIDs
              ) else {
            return true
        }

        pendingBrowserLocationFocusRequest = PendingBrowserLocationFocusRequest(
            requestID: UUID(),
            windowID: selection.windowID,
            workspaceID: selection.workspaceID,
            panelID: createdPanelID
        )
        return true
    }

    @discardableResult
    func openGettingStartedPanel(workspaceID: UUID, anchor: String? = nil) -> Bool {
        guard let workspace = state.workspacesByID[workspaceID] else {
            return false
        }
        let requestedAnchor = Self.normalizedGettingStartedAnchor(anchor)

        if let tab = workspace.rightAuxPanel.orderedTabs.first(where: Self.isGettingStartedPanel) {
            var didNavigateToAnchor = true
            if let requestedAnchor,
               case .web(let webState) = tab.panelState {
                let anchoredURL = Self.gettingStartedPanelURL(anchor: requestedAnchor)
                if webState.restorableURL != anchoredURL {
                    didNavigateToAnchor = send(
                        .updateWebPanelMetadata(
                            panelID: tab.panelID,
                            title: webState.title,
                            url: anchoredURL
                        )
                    )
                }
            }

            _ = send(
                .selectRightAuxPanelTab(
                    workspaceID: workspaceID,
                    tabID: tab.id,
                    focus: true
                )
            )
            guard let selectedWorkspace = state.workspacesByID[workspaceID] else {
                return false
            }
            let selectedPanel = selectedWorkspace.rightAuxPanel
            return didNavigateToAnchor &&
                selectedPanel.activeTabID == tab.id &&
                selectedPanel.focusedPanelID == tab.panelID &&
                selectedPanel.isVisible
        }

        return createBrowserPanel(
            workspaceID: workspaceID,
            request: BrowserPanelCreateRequest(
                initialURL: Self.gettingStartedPanelURL(anchor: requestedAnchor),
                placementOverride: .rightPanel
            )
        )
    }

    @discardableResult
    func createBrowserPanelFromCommand(
        preferredWindowID: UUID?,
        request: BrowserPanelCreateRequest
    ) -> Bool {
        guard let selection = commandSelection(preferredWindowID: preferredWindowID) else {
            return false
        }

        return createBrowserPanel(
            workspaceID: selection.workspace.id,
            request: request
        )
    }

    @discardableResult
    func createLocalDocumentPanel(
        workspaceID: UUID,
        request: LocalDocumentPanelCreateRequest
    ) -> Bool {
        createLocalDocumentPanelOutcome(
            workspaceID: workspaceID,
            request: request
        ) != nil
    }

    func createLocalDocumentPanelOutcome(
        workspaceID: UUID,
        request: LocalDocumentPanelCreateRequest
    ) -> LocalDocumentPanelOpenOutcome? {
        guard let workspace = state.workspacesByID[workspaceID],
              let resolvedLocalDocument = Self.resolvedLocalDocument(
                  request.filePath,
                  formatOverride: request.formatOverride
              ) else {
            return nil
        }

        if let existingPanelID = existingLocalDocumentPanelID(
            in: workspace,
            normalizedFilePath: resolvedLocalDocument.normalizedFilePath
        ) {
            if request.resolvedPlacement == .rightPanel,
               let existingTabID = workspace.rightAuxPanelTabID(containingPanelID: existingPanelID) {
                if workspace.rightAuxPanel.activeTabID != existingTabID ||
                    workspace.rightAuxPanel.isVisible == false ||
                    workspace.rightAuxPanel.focusedPanelID != existingPanelID {
                    guard sendNavigation(
                        .selectRightAuxPanelTab(
                            workspaceID: workspaceID,
                            tabID: existingTabID,
                            focus: true
                        )
                    ) else {
                        return nil
                    }
                }
            } else {
                guard focusPanel(containing: existingPanelID) else {
                    return nil
                }
            }
            if request.resolvedPlacement == .rightPanel {
                recordRecentRightPanelItem(
                    Self.recentLocalDocumentItem(
                        normalizedFilePath: resolvedLocalDocument.normalizedFilePath,
                        updatedAt: Date()
                    )
                )
            }
            return .focusedExisting(panelID: existingPanelID)
        }

        let existingPanelIDs = Set(workspace.allPanelsByID.keys)
        let displayName = Self.localDocumentDisplayName(for: resolvedLocalDocument.normalizedFilePath)
        guard sendNavigation(
            .createWebPanel(
                workspaceID: workspaceID,
                panel: WebPanelState(
                    definition: .localDocument,
                    title: displayName,
                    localDocument: LocalDocumentState(
                        filePath: resolvedLocalDocument.normalizedFilePath,
                        format: resolvedLocalDocument.format
                    )
                ),
                placement: request.resolvedPlacement
            )
        ) else {
            return nil
        }

        guard let selection = state.workspaceSelection(containingWorkspaceID: workspaceID),
              let panelID = createdLocalDocumentPanelID(
                  in: selection.workspace,
                  previousPanelIDs: existingPanelIDs
              ) else {
            return nil
        }

        return .opened(panelID: panelID)
    }

    @discardableResult
    func createLocalDocumentPanelFromCommand(
        preferredWindowID: UUID?,
        request: LocalDocumentPanelCreateRequest
    ) -> Bool {
        createLocalDocumentPanelFromCommandOutcome(
            preferredWindowID: preferredWindowID,
            request: request
        ) != nil
    }

    func createLocalDocumentPanelFromCommandOutcome(
        preferredWindowID: UUID?,
        request: LocalDocumentPanelCreateRequest
    ) -> LocalDocumentPanelOpenOutcome? {
        guard let selection = commandSelection(preferredWindowID: preferredWindowID) else {
            return nil
        }

        return createLocalDocumentPanelOutcome(
            workspaceID: selection.workspace.id,
            request: request
        )
    }

    @discardableResult
    func openRecentRightPanelItem(
        _ item: RecentRightPanelItem,
        workspaceID: UUID,
        documentStore: ScratchpadDocumentStore
    ) -> Bool {
        guard let workspace = state.workspacesByID[workspaceID],
              workspace.selectedTab != nil else {
            return false
        }

        if let existingTab = selectedRightPanelTabMatchingRecentItem(
            in: workspace,
            itemID: item.id
        ) {
            if workspace.selectedTab?.rightAuxPanel.activeTabID != existingTab.id ||
                workspace.selectedTab?.rightAuxPanel.isVisible == false ||
                workspace.selectedTab?.rightAuxPanel.focusedPanelID != existingTab.panelID {
                guard sendNavigation(
                    .selectRightAuxPanelTab(
                        workspaceID: workspaceID,
                        tabID: existingTab.id,
                        focus: true
                    )
                ) else {
                    return false
                }
            }
            if let recentItem = Self.recentItem(
                for: existingTab.panelState,
                updatedAt: Date()
            ) {
                recordRecentRightPanelItem(
                    recentItem,
                    panelIDForBrowserCoalescing: existingTab.panelID
                )
            } else {
                recordRecentRightPanelItem(
                    RecentRightPanelItem(
                        id: item.id,
                        title: item.title,
                        detail: item.detail,
                        updatedAt: Date()
                    )
                )
            }
            return true
        }

        switch item.id {
        case .localDocument(let path):
            guard let resolvedLocalDocument = Self.resolvedLocalDocument(path) else {
                removeRecentRightPanelItem(id: item.id)
                ToasttyLog.warning(
                    "Recent local document path is not openable",
                    category: .store,
                    metadata: ["path": path]
                )
                return false
            }
            let displayName = Self.localDocumentDisplayName(for: resolvedLocalDocument.normalizedFilePath)
            guard sendNavigation(
                .createWebPanel(
                    workspaceID: workspaceID,
                    panel: WebPanelState(
                        definition: .localDocument,
                        title: displayName,
                        localDocument: LocalDocumentState(
                            filePath: resolvedLocalDocument.normalizedFilePath,
                            format: resolvedLocalDocument.format
                        )
                    ),
                    placement: .rightPanel
                )
            ) else {
                return false
            }
            recordRecentRightPanelItem(
                Self.recentLocalDocumentItem(
                    normalizedFilePath: resolvedLocalDocument.normalizedFilePath,
                    updatedAt: Date()
                )
            )
            return true

        case .scratchpad(let documentID):
            let document: ScratchpadDocument
            do {
                guard let loadedDocument = try documentStore.load(documentID: documentID) else {
                    removeRecentRightPanelItem(id: item.id)
                    ToasttyLog.warning(
                        "Recent Scratchpad document is missing",
                        category: .store,
                        metadata: ["document_id": documentID.uuidString]
                    )
                    return false
                }
                document = loadedDocument
            } catch {
                ToasttyLog.warning(
                    "Failed loading recent Scratchpad document",
                    category: .store,
                    metadata: [
                        "document_id": documentID.uuidString,
                        "error": error.localizedDescription,
                    ]
                )
                return false
            }

            guard sendNavigation(
                .createWebPanel(
                    workspaceID: workspaceID,
                    panel: WebPanelState(
                        definition: .scratchpad,
                        title: document.title,
                        scratchpad: ScratchpadState(
                            documentID: document.documentID,
                            sessionLink: nil,
                            revision: document.revision,
                            purpose: document.purpose
                        )
                    ),
                    placement: .rightPanel
                )
            ) else {
                return false
            }
            recordRecentRightPanelItem(
                Self.recentScratchpadItem(document: document, updatedAt: Date())
            )
            return true

        case .browser(let url):
            guard let normalizedURL = Self.normalizedBrowserRecentURL(url) else {
                removeRecentRightPanelItem(id: item.id)
                ToasttyLog.warning(
                    "Recent browser URL is not openable",
                    category: .store,
                    metadata: ["url": url]
                )
                return false
            }
            guard sendNavigation(
                .createWebPanel(
                    workspaceID: workspaceID,
                    panel: WebPanelState(
                        definition: .browser,
                        title: item.title,
                        initialURL: normalizedURL
                    ),
                    placement: .rightPanel
                )
            ) else {
                return false
            }
            let recentItem = RecentRightPanelItem(
                id: .browser(url: normalizedURL),
                title: item.title,
                detail: item.detail,
                updatedAt: Date()
            )
            recordRecentRightPanelItem(recentItem)
            if let panelID = selectedRightPanelBrowserPanelID(
                workspaceID: workspaceID,
                matchingURL: normalizedURL
            ) {
                browserRecentItemIDByPanelID[panelID] = recentItem.id
            }
            return true
        }
    }

    func setScratchpadContentForSession(
        request: ScratchpadPanelSetContentRequest,
        sessionRuntimeStore: SessionRuntimeStore,
        documentStore: ScratchpadDocumentStore
    ) throws -> ScratchpadPanelSetContentOutcome {
        guard let session = sessionRuntimeStore.sessionRegistry.activeSession(sessionID: request.sessionID) else {
            throw ScratchpadPanelError.missingSession(request.sessionID)
        }

        let sourcePanelID = session.panelID
        guard let sourceSelection = state.workspaceSelection(containingPanelID: sourcePanelID) else {
            throw ScratchpadPanelError.missingSourcePanel(sourcePanelID)
        }
        guard case .terminal = sourceSelection.workspace.panelState(for: sourcePanelID) else {
            throw ScratchpadPanelError.sourcePanelIsNotTerminal(sourcePanelID)
        }
        guard let sourceTabID = sourceSelection.workspace.tabID(containingPanelID: sourcePanelID) else {
            throw ScratchpadPanelError.missingSourcePanel(sourcePanelID)
        }

        let sessionLink = ScratchpadSessionLink(
            sessionID: session.sessionID,
            agent: session.agent,
            sourcePanelID: sourcePanelID,
            sourceWorkspaceID: sourceSelection.workspaceID,
            repoRoot: session.repoRoot,
            cwd: session.cwd,
            displayTitle: session.displayTitleOverride,
            startedAt: session.startedAt
        )

        guard request.documentID == nil || request.createPolicy == .reuse else {
            throw ScratchpadPanelError.incompatibleDocumentSelector
        }
        let previousDefault = defaultScratchpadPanel(sessionID: session.sessionID)
        let existingLinkedScratchpad = request.createPolicy == .additional
            ? nil
            : try resolveSessionScratchpad(sessionID: session.sessionID, documentID: request.documentID)
        if let existing = existingLinkedScratchpad,
           request.createPolicy == .reuse {
            guard let scratchpad = existing.webState.scratchpad else {
                throw ScratchpadPanelError.missingScratchpadState(existing.panelID)
            }
            let document = try documentStore.replaceContent(
                documentID: scratchpad.documentID,
                title: request.title,
                content: request.content,
                expectedRevision: request.expectedRevision,
                sessionLink: sessionLink,
                purpose: request.purpose
            )
            let nextScratchpad = ScratchpadState(
                documentID: document.documentID,
                sessionLink: sessionLink,
                revision: document.revision,
                purpose: document.purpose
            )
            guard send(
                .updateScratchpadPanelState(
                    panelID: existing.panelID,
                    scratchpad: nextScratchpad,
                    title: request.title
                )
            ) else {
                throw ScratchpadPanelError.updatePanelFailed(existing.panelID)
            }
            if let workspace = state.workspacesByID[existing.workspaceID],
               workspace.rightAuxPanelTabLocation(containingPanelID: existing.panelID) != nil {
                guard send(.revealRightAuxPanel(workspaceID: existing.workspaceID, panelID: existing.panelID)) else {
                    throw ScratchpadPanelError.updatePanelFailed(existing.panelID)
                }
            }
            markScratchpadUpdatedIfNotVisible(
                workspaceID: existing.workspaceID,
                panelID: existing.panelID
            )
            recordRecentRightPanelItem(
                Self.recentScratchpadItem(document: document, updatedAt: Date())
            )
            return ScratchpadPanelSetContentOutcome(
                windowID: existing.windowID,
                workspaceID: existing.workspaceID,
                panelID: existing.panelID,
                documentID: document.documentID,
                revision: document.revision,
                created: false
            )
        }

        if let expectedRevision = request.expectedRevision,
           expectedRevision != 0 {
            throw ScratchpadDocumentStoreError.staleRevision(
                expectedRevision: expectedRevision,
                currentRevision: 0
            )
        }

        if request.createPolicy == .new,
           let existing = existingLinkedScratchpad {
            guard let scratchpad = existing.webState.scratchpad else {
                throw ScratchpadPanelError.missingScratchpadState(existing.panelID)
            }
            guard try documentStore.load(documentID: scratchpad.documentID) != nil else {
                throw ScratchpadPanelError.missingDocument(scratchpad.documentID)
            }
        }

        let document = try documentStore.createDocument(
            title: request.title,
            content: request.content,
            sessionLink: sessionLink,
            purpose: request.purpose
        )
        let scratchpad = ScratchpadState(
            documentID: document.documentID,
            sessionLink: sessionLink,
            revision: document.revision,
            purpose: document.purpose
        )
        let panelID = UUID()

        guard send(
            .createRightAuxWebPanel(
                workspaceID: sourceSelection.workspaceID,
                tabID: sourceTabID,
                panelID: panelID,
                panel: WebPanelState(
                    definition: .scratchpad,
                    title: document.title,
                    scratchpad: scratchpad
                ),
                activation: .reveal
            )
        ) else {
            throw ScratchpadPanelError.createPanelFailed
        }

        guard let createdSelection = state.workspaceSelection(containingWorkspaceID: sourceSelection.workspaceID),
              case .web(let createdWebState)? = createdSelection.workspace.panelState(for: panelID),
              createdWebState.definition == .scratchpad else {
            throw ScratchpadPanelError.createPanelFailed
        }

        markScratchpadUpdatedIfNotVisible(
            workspaceID: createdSelection.workspaceID,
            panelID: panelID
        )

        if request.createPolicy == .new,
           let existing = existingLinkedScratchpad {
            do {
                _ = try updateScratchpadPanelSessionLink(
                    panelID: existing.panelID,
                    sessionLink: nil,
                    documentStore: documentStore
                )
            } catch {
                _ = try? updateScratchpadPanelSessionLink(
                    panelID: panelID,
                    sessionLink: nil,
                    documentStore: documentStore
                )
                throw error
            }
        }

        if request.createPolicy == .new || (previousDefault == nil && linkedScratchpadPanels(sessionID: session.sessionID).count == 1) {
            defaultScratchpadDocumentIDsBySessionID[session.sessionID] = document.documentID
        } else if let previousDefault {
            defaultScratchpadDocumentIDsBySessionID[session.sessionID] = previousDefault.documentID
        }

        return ScratchpadPanelSetContentOutcome(
            windowID: createdSelection.windowID,
            workspaceID: createdSelection.workspaceID,
            panelID: panelID,
            documentID: document.documentID,
            revision: document.revision,
            created: true
        )
    }

    func patchScratchpadContentForSession(
        request: ScratchpadPanelPatchContentRequest,
        sessionRuntimeStore: SessionRuntimeStore,
        documentStore: ScratchpadDocumentStore
    ) throws -> ScratchpadPanelPatchContentOutcome {
        guard let session = sessionRuntimeStore.sessionRegistry.activeSession(sessionID: request.sessionID) else {
            throw ScratchpadPanelError.missingSession(request.sessionID)
        }

        guard let existing = try resolveSessionScratchpad(sessionID: session.sessionID, documentID: request.documentID) else {
            throw ScratchpadPanelError.missingLinkedScratchpad(session.sessionID)
        }
        guard let scratchpad = existing.webState.scratchpad else {
            throw ScratchpadPanelError.missingScratchpadState(existing.panelID)
        }

        let sourcePanelID = session.panelID
        let sourceWorkspaceID = state.workspaceSelection(containingPanelID: sourcePanelID)?.workspaceID
            ?? existing.workspaceID
        let sessionLink = ScratchpadSessionLink(
            sessionID: session.sessionID,
            agent: session.agent,
            sourcePanelID: sourcePanelID,
            sourceWorkspaceID: sourceWorkspaceID,
            repoRoot: session.repoRoot,
            cwd: session.cwd,
            displayTitle: session.displayTitleOverride,
            startedAt: session.startedAt
        )
        let patchOutcome = try documentStore.applyPatch(
            documentID: scratchpad.documentID,
            patchJSON: request.patch,
            expectedRevision: request.expectedRevision,
            sessionLink: sessionLink
        )
        let nextScratchpad = ScratchpadState(
            documentID: patchOutcome.documentID,
            sessionLink: sessionLink,
            revision: patchOutcome.revision,
            purpose: patchOutcome.document.purpose
        )
        guard send(
            .updateScratchpadPanelState(
                panelID: existing.panelID,
                scratchpad: nextScratchpad,
                title: nil
            )
        ) else {
            throw ScratchpadPanelError.updatePanelFailed(existing.panelID)
        }
        markScratchpadUpdatedIfNotVisible(
            workspaceID: existing.workspaceID,
            panelID: existing.panelID
        )
        recordRecentRightPanelItem(
            Self.recentScratchpadItem(document: patchOutcome.document, updatedAt: Date())
        )

        return ScratchpadPanelPatchContentOutcome(
            windowID: existing.windowID,
            workspaceID: existing.workspaceID,
            panelID: existing.panelID,
            documentID: patchOutcome.documentID,
            previousRevision: patchOutcome.previousRevision,
            revision: patchOutcome.revision,
            appliedEditCount: patchOutcome.appliedEditCount,
            created: false
        )
    }

    func createBlankScratchpadPanel(
        workspaceID: UUID,
        documentStore: ScratchpadDocumentStore
    ) throws -> ScratchpadPanelCreateOutcome {
        guard let workspace = state.workspacesByID[workspaceID] else {
            throw ScratchpadPanelError.createPanelFailed
        }

        let previousPanelIDs = Set(workspace.allPanelsByID.keys)
        let document = try documentStore.createDocument(
            title: nil,
            content: "",
            sessionLink: nil
        )
        let scratchpad = ScratchpadState(
            documentID: document.documentID,
            sessionLink: nil,
            revision: document.revision,
            purpose: document.purpose
        )

        guard sendNavigation(
            .createWebPanel(
                workspaceID: workspaceID,
                panel: WebPanelState(
                    definition: .scratchpad,
                    title: document.title,
                    scratchpad: scratchpad
                ),
                placement: .rightPanel
            )
        ) else {
            throw ScratchpadPanelError.createPanelFailed
        }

        guard let createdSelection = state.workspaceSelection(containingWorkspaceID: workspaceID),
              let panelID = createdScratchpadPanelID(
                  in: createdSelection.workspace,
                  previousPanelIDs: previousPanelIDs
              ) else {
            throw ScratchpadPanelError.createPanelFailed
        }

        return ScratchpadPanelCreateOutcome(
            windowID: createdSelection.windowID,
            workspaceID: createdSelection.workspaceID,
            panelID: panelID,
            documentID: document.documentID,
            revision: document.revision
        )
    }

    func rebindScratchpadPanel(
        panelID: UUID,
        toSessionID sessionID: String,
        sessionRuntimeStore: SessionRuntimeStore,
        documentStore: ScratchpadDocumentStore
    ) throws -> ScratchpadPanelRebindOutcome {
        guard let targetSession = sessionRuntimeStore.sessionRegistry.activeSession(sessionID: sessionID) else {
            throw ScratchpadPanelError.missingSession(sessionID)
        }
        guard targetSession.agent != .processWatch else {
            throw ScratchpadPanelError.missingSession(sessionID)
        }
        let scratchpadSelection = try scratchpadPanelSelection(panelID: panelID)
        guard let ownerTabID = scratchpadOwnerTabID(
            panelID: panelID,
            workspace: scratchpadSelection.workspace
        ),
              let ownerTab = scratchpadSelection.workspace.tab(id: ownerTabID),
              ownerTab.layoutTree.slotContaining(panelID: targetSession.panelID) != nil,
              case .terminal? = ownerTab.panels[targetSession.panelID] else {
            throw ScratchpadPanelError.targetSessionOutsideScratchpadTab(sessionID)
        }
        let previousDefault = defaultScratchpadPanel(sessionID: sessionID)

        let sessionLink = ScratchpadSessionLink(
            sessionID: targetSession.sessionID,
            agent: targetSession.agent,
            sourcePanelID: targetSession.panelID,
            sourceWorkspaceID: scratchpadSelection.workspaceID,
            repoRoot: targetSession.repoRoot,
            cwd: targetSession.cwd,
            displayTitle: targetSession.displayTitleOverride,
            startedAt: targetSession.startedAt
        )
        let linkUpdate = try updateScratchpadPanelSessionLink(
            panelID: panelID,
            sessionLink: sessionLink,
            documentStore: documentStore
        )

        if let previousDefault {
            defaultScratchpadDocumentIDsBySessionID[sessionID] = previousDefault.documentID
        } else if linkedScratchpadPanels(sessionID: sessionID).count == 1 {
            defaultScratchpadDocumentIDsBySessionID[sessionID] = linkUpdate.documentID
        }

        return ScratchpadPanelRebindOutcome(
            windowID: linkUpdate.windowID,
            workspaceID: linkUpdate.workspaceID,
            panelID: panelID,
            documentID: linkUpdate.documentID,
            revision: linkUpdate.revision,
            sessionID: targetSession.sessionID
        )
    }

    /// The worktree terminal is in a new tab, so a link update alone would
    /// leave the Scratchpad behind in the tab that is about to close.
    func moveTaskScratchpads(
        workspaceID: UUID,
        sourceSessionID: String,
        sourcePanelID: UUID,
        targetLink: ScratchpadSessionLink?,
        documentStore: ScratchpadDocumentStore
    ) throws {
        let moving = linkedScratchpadPanels(sessionID: sourceSessionID).filter {
            $0.workspaceID == workspaceID && $0.webState.scratchpad?.sessionLink?.sourcePanelID == sourcePanelID
        }
        guard let first = moving.first else { return }
        guard let targetLink, targetLink.sourceWorkspaceID == workspaceID,
              let targetTabID = state.workspacesByID[workspaceID]?.tabID(containingPanelID: targetLink.sourcePanelID)
        else { throw ScratchpadPanelError.updatePanelFailed(first.panelID) }

        let sourceDefaultID = defaultScratchpadPanel(sessionID: sourceSessionID, panels: moving)?.documentID
        var updated: [UUID: ScratchpadState] = [:]
        var previousDocuments: [ScratchpadDocument] = []
        do {
            for panel in moving {
                guard let previous = try documentStore.load(documentID: panel.documentID) else {
                    throw ScratchpadPanelError.missingDocument(panel.documentID)
                }
                let document = try documentStore.updateSessionLink(documentID: panel.documentID, sessionLink: targetLink)
                previousDocuments.append(previous)
                updated[panel.panelID] = ScratchpadState(
                    documentID: document.documentID, sessionLink: targetLink,
                    revision: document.revision, purpose: document.purpose
                )
            }
            guard send(.moveTaskScratchpads(
                workspaceID: workspaceID, sourceTabID: first.tabID, targetTabID: targetTabID, scratchpadsByPanelID: updated
            )) else { throw ScratchpadPanelError.updatePanelFailed(first.panelID) }
        } catch {
            // The source tab stays open on failure. Restore persisted links
            // before a retry so the layout and documents still agree.
            for previous in previousDocuments {
                do {
                    _ = try documentStore.updateSessionLink(
                        documentID: previous.documentID, sessionLink: previous.sessionLink, now: previous.updatedAt
                    )
                } catch {
                    ToasttyLog.warning("Could not restore a Scratchpad link after a failed move", category: .state, metadata: [
                        "document_id": previous.documentID.uuidString, "error": error.localizedDescription,
                    ])
                }
            }
            throw error
        }
        if let sourceDefaultID {
            defaultScratchpadDocumentIDsBySessionID[targetLink.sessionID] = sourceDefaultID
        }
    }

    func unbindScratchpadPanel(
        panelID: UUID,
        documentStore: ScratchpadDocumentStore
    ) throws -> ScratchpadPanelUnbindOutcome {
        let linkUpdate = try updateScratchpadPanelSessionLink(
            panelID: panelID,
            sessionLink: nil,
            documentStore: documentStore
        )
        return ScratchpadPanelUnbindOutcome(
            windowID: linkUpdate.windowID,
            workspaceID: linkUpdate.workspaceID,
            panelID: panelID,
            documentID: linkUpdate.documentID,
            revision: linkUpdate.revision
        )
    }

    func setScratchpadBindingFromSessionHeader(
        panelID: UUID,
        documentID: UUID,
        expectedSessionLink: ScratchpadSessionLink?,
        sessionID: String,
        sourcePanelID: UUID,
        tabID: UUID,
        isBound: Bool,
        sessionRuntimeStore: SessionRuntimeStore,
        documentStore: ScratchpadDocumentStore
    ) throws {
        let workspaceID = try validateScratchpadSessionHeader(
            sessionID: sessionID, sourcePanelID: sourcePanelID, tabID: tabID,
            sessionRuntimeStore: sessionRuntimeStore
        )
        let selection = try scratchpadPanelSelection(panelID: panelID)
        guard selection.scratchpad.documentID == documentID,
              selection.workspaceID == workspaceID,
              scratchpadOwnerTabID(panelID: panelID, workspace: selection.workspace) == tabID else {
            throw ScratchpadPanelError.sessionHeaderContextChanged
        }
        let currentLink = selection.scratchpad.sessionLink
        guard currentLink == expectedSessionLink else {
            throw ScratchpadPanelError.sessionHeaderContextChanged
        }
        if isBound {
            if currentLink?.sessionID == sessionID, currentLink?.sourcePanelID == sourcePanelID { return }
            _ = try rebindScratchpadPanel(
                panelID: panelID, toSessionID: sessionID,
                sessionRuntimeStore: sessionRuntimeStore, documentStore: documentStore
            )
        } else {
            guard currentLink?.sessionID == sessionID, currentLink?.sourcePanelID == sourcePanelID else {
                throw ScratchpadPanelError.sessionHeaderContextChanged
            }
            _ = try unbindScratchpadPanel(panelID: panelID, documentStore: documentStore)
        }
    }

    func createScratchpadFromSessionHeader(
        sessionID: String,
        sourcePanelID: UUID,
        tabID: UUID,
        sessionRuntimeStore: SessionRuntimeStore,
        documentStore: ScratchpadDocumentStore
    ) throws -> ScratchpadPanelSetContentOutcome {
        _ = try validateScratchpadSessionHeader(
            sessionID: sessionID, sourcePanelID: sourcePanelID, tabID: tabID,
            sessionRuntimeStore: sessionRuntimeStore
        )
        return try setScratchpadContentForSession(
            request: ScratchpadPanelSetContentRequest(sessionID: sessionID, content: "", createPolicy: .additional),
            sessionRuntimeStore: sessionRuntimeStore, documentStore: documentStore
        )
    }

    private func validateScratchpadSessionHeader(
        sessionID: String,
        sourcePanelID: UUID,
        tabID: UUID,
        sessionRuntimeStore: SessionRuntimeStore
    ) throws -> UUID {
        guard let session = sessionRuntimeStore.sessionRegistry.activeSession(for: sourcePanelID),
              session.sessionID == sessionID, session.agent != .processWatch,
              let selection = state.workspaceSelection(containingPanelID: sourcePanelID),
              case .terminal? = selection.workspace.panelState(for: sourcePanelID),
              selection.workspace.tabID(containingPanelID: sourcePanelID) == tabID,
              selection.workspace.tab(id: tabID)?.layoutTree.slotContaining(panelID: sourcePanelID) != nil else {
            throw ScratchpadPanelError.sessionHeaderContextChanged
        }
        return selection.workspaceID
    }

    func cleanupStaleScratchpadSessionLinks(
        sessionRegistry: SessionRegistry,
        documentStore: ScratchpadDocumentStore
    ) -> ScratchpadSessionLinkCleanupOutcome {
        let linkedPanels = scratchpadLinkedPanels()
        var clearedPanelIDs: [UUID] = []
        var clearedDocumentIDs: [UUID] = []
        var failures: [ScratchpadSessionLinkCleanupFailure] = []

        for linkedPanel in linkedPanels where sessionRegistry.activeSession(sessionID: linkedPanel.sessionID) == nil
            || !linkedScratchpadPanels(sessionID: linkedPanel.sessionID).contains(where: { $0.panelID == linkedPanel.panelID }) {
            // Session links are exact live-session references; do not infer a
            // replacement session from agent kind, title, panel ID, or cwd.
            do {
                let outcome = try unbindScratchpadPanel(
                    panelID: linkedPanel.panelID,
                    documentStore: documentStore
                )
                clearedPanelIDs.append(outcome.panelID)
                clearedDocumentIDs.append(outcome.documentID)
            } catch {
                failures.append(
                    ScratchpadSessionLinkCleanupFailure(
                        panelID: linkedPanel.panelID,
                        errorDescription: error.localizedDescription
                    )
                )
            }
        }

        defaultScratchpadDocumentIDsBySessionID = defaultScratchpadDocumentIDsBySessionID.filter {
            sessionRegistry.activeSession(sessionID: $0.key) != nil
        }

        return ScratchpadSessionLinkCleanupOutcome(
            clearedPanelIDs: clearedPanelIDs,
            clearedDocumentIDs: clearedDocumentIDs,
            failures: failures
        )
    }

    @discardableResult
    func showScratchpadForCurrentSession(
        preferredWindowID: UUID?,
        sessionRuntimeStore: SessionRuntimeStore,
        documentStore: ScratchpadDocumentStore
    ) -> Bool {
        guard let selection = commandSelection(preferredWindowID: preferredWindowID),
              let focusedPanelID = selection.workspace.focusedPanelID,
              let session = sessionRuntimeStore.sessionRegistry.activeSession(for: focusedPanelID),
              case .terminal = selection.workspace.panelState(for: focusedPanelID) else {
            return false
        }

        if let existing = defaultScratchpadPanel(sessionID: session.sessionID) {
            return focusPanel(containing: existing.panelID)
        }
        // Several bindings without a default need an explicit choice, not another document.
        guard linkedScratchpadPanels(sessionID: session.sessionID).isEmpty else { return false }

        let sessionLink = ScratchpadSessionLink(
            sessionID: session.sessionID,
            agent: session.agent,
            sourcePanelID: focusedPanelID,
            sourceWorkspaceID: selection.workspace.id,
            repoRoot: session.repoRoot,
            cwd: session.cwd,
            displayTitle: session.displayTitleOverride,
            startedAt: session.startedAt
        )
        let document: ScratchpadDocument
        do {
            document = try documentStore.createDocument(
                title: nil,
                content: "",
                sessionLink: sessionLink
            )
        } catch {
            return false
        }

        return sendNavigation(
            .createWebPanel(
                workspaceID: selection.workspace.id,
                panel: WebPanelState(
                    definition: .scratchpad,
                    title: document.title,
                    scratchpad: ScratchpadState(
                        documentID: document.documentID,
                        sessionLink: sessionLink,
                        revision: document.revision,
                        purpose: document.purpose
                    )
                ),
                placement: .rightPanel
            )
        )
    }

    func canFocusNextUnreadOrActivePanelFromCommand(
        preferredWindowID: UUID?,
        sessionRuntimeStore: SessionRuntimeStore?
    ) -> Bool {
        nextUnreadOrActivePanelTarget(
            preferredWindowID: preferredWindowID,
            sessionRuntimeStore: sessionRuntimeStore,
            updatingCycleState: false
        ) != nil
    }

    func nextUnreadOrActivePanelTargetFromCommand(
        preferredWindowID: UUID?,
        sessionRuntimeStore: SessionRuntimeStore?
    ) -> PanelNavigationTarget? {
        nextUnreadOrActivePanelTarget(
            preferredWindowID: preferredWindowID,
            sessionRuntimeStore: sessionRuntimeStore,
            updatingCycleState: false
        )
    }

    @discardableResult
    func focusNextUnreadOrActivePanelFromCommand(
        preferredWindowID: UUID?,
        sessionRuntimeStore: SessionRuntimeStore?
    ) -> Bool {
        guard let selection = commandSelection(preferredWindowID: preferredWindowID) else {
            return false
        }
        guard let target = nextUnreadOrActivePanelTarget(
            preferredWindowID: preferredWindowID,
            sessionRuntimeStore: sessionRuntimeStore
        ) else {
            requestSidebarFlashForExhaustedUnreadOrActiveJump(
                selection: selection
            )
            return false
        }
        return focusPanelTarget(target, flashPanelOnSuccess: true)
    }

    /// Closes a task space the user finished. When the front window shows
    /// it, focus moves in that window to what Jump to Next Active would pick
    /// from the task space, instead of the neighboring workspace. The
    /// caller can open Tasks when there is no such target.
    @discardableResult
    func closeTaskSpaceFocusingNextActive(
        workspaceID: UUID,
        sessionRuntimeStore: SessionRuntimeStore?,
        showTasksWhenNoTarget: Bool = false,
        closingWith action: AppAction? = nil
    ) -> Bool {
        var origin: (windowID: UUID, parentWorkspaceID: UUID?)?
        var target: PanelNavigationTarget?
        if let windowID = state.selectedWindowID,
           let window = state.window(id: windowID),
           window.selectedWorkspaceID == workspaceID,
           window.showsTasksView == false {
            origin = (windowID, state.workspacesByID[workspaceID]?.parentWorkspaceID)
            target = nextUnreadOrActivePanelTarget(
                preferredWindowID: windowID,
                sessionRuntimeStore: sessionRuntimeStore,
                updatingCycleState: false,
                allowing: { $0.windowID == windowID && $0.workspaceID != workspaceID }
            )
        }
        guard send(action ?? .closeWorkspace(workspaceID: workspaceID)) else { return false }
        guard state.workspacesByID[workspaceID] == nil else { return true }
        if let target {
            _ = focusPanelTarget(target)
        } else if showTasksWhenNoTarget, let origin {
            let source = AppActionSource.ui("task_space_closed")
            // Tasks covers a workspace. Return to the task's project when
            // the user dismisses it, if the project is still in this window.
            if let parentID = origin.parentWorkspaceID,
               let window = state.window(id: origin.windowID),
               window.selectedWorkspaceID != parentID, window.workspaceIDs.contains(parentID) {
                _ = send(.selectWorkspace(windowID: origin.windowID, workspaceID: parentID), source: source)
            }
            _ = send(.setTasksViewShown(windowID: origin.windowID, shown: true), source: source)
        }
        return true
    }

    @discardableResult
    func selectWorkspaceTabFromCommand(preferredWindowID: UUID?, shortcutNumber: Int) -> Bool {
        guard shortcutNumber > 0 else { return false }
        guard let workspace = commandSelection(preferredWindowID: preferredWindowID)?.workspace else {
            return false
        }
        let tabIndex = shortcutNumber - 1
        let orderedTabs = workspace.orderedTabs
        guard orderedTabs.indices.contains(tabIndex) else { return false }
        let targetTabID = orderedTabs[tabIndex].id
        if workspace.resolvedSelectedTabID == targetTabID {
            return true
        }
        return sendNavigation(.selectWorkspaceTab(workspaceID: workspace.id, tabID: targetTabID))
    }

    @discardableResult
    func selectAdjacentWorkspaceTab(preferredWindowID: UUID?, direction: TabNavigationDirection) -> Bool {
        guard let workspace = commandSelection(preferredWindowID: preferredWindowID)?.workspace else {
            return false
        }
        let tabs = workspace.orderedTabs
        guard tabs.count > 1 else { return false }
        guard let selectedID = workspace.resolvedSelectedTabID,
              let currentIndex = tabs.firstIndex(where: { $0.id == selectedID }) else {
            return false
        }
        let nextIndex: Int
        switch direction {
        case .previous:
            nextIndex = currentIndex > 0 ? currentIndex - 1 : tabs.count - 1
        case .next:
            nextIndex = currentIndex < tabs.count - 1 ? currentIndex + 1 : 0
        }
        return sendNavigation(.selectWorkspaceTab(workspaceID: workspace.id, tabID: tabs[nextIndex].id))
    }

    func canSelectAdjacentRightAuxPanelTab(preferredWindowID: UUID?) -> Bool {
        guard let workspace = commandSelection(preferredWindowID: preferredWindowID)?.workspace else {
            return false
        }
        return workspace.rightAuxPanel.isVisible &&
            workspace.rightAuxPanel.focusedPanelID != nil &&
            workspace.rightAuxPanel.tabIDs.count > 1
    }

    @discardableResult
    func selectAdjacentRightAuxPanelTab(
        preferredWindowID: UUID?,
        direction: PanelTabNavigationDirection
    ) -> Bool {
        guard canSelectAdjacentRightAuxPanelTab(preferredWindowID: preferredWindowID),
              let workspaceID = commandSelection(preferredWindowID: preferredWindowID)?.workspace.id else {
            return false
        }
        return sendNavigation(.selectAdjacentRightAuxPanelTab(workspaceID: workspaceID, direction: direction))
    }

    @discardableResult
    func createWindowFromCommand(preferredWindowID: UUID?) -> Bool {
        let windowIDsBeforeCreate = Set(state.windows.map(\.id))
        let windowCountBeforeCreate = state.windows.count
        let selection = commandSelection(preferredWindowID: preferredWindowID)
        let didCreateWindow = sendNavigation(
            .createWindow(
                seed: windowLaunchSeed(from: selection),
                initialFrame: commandCreateWindowFrame(cascadingFromSourceWindow: selection != nil)
            )
        )
        guard didCreateWindow else {
            return false
        }
        let createdWindowID = state.windows
            .map(\.id)
            .first { windowIDsBeforeCreate.contains($0) == false }
        ToasttyLog.info(
            "Created window from command",
            category: .store,
            metadata: [
                "preferred_window_id": preferredWindowID?.uuidString ?? "<none>",
                "source_window_id": selection?.windowID.uuidString ?? "<none>",
                "created_window_id": createdWindowID?.uuidString ?? "<unknown>",
                "window_count_before": String(windowCountBeforeCreate),
                "window_count_after": String(state.windows.count),
            ]
        )
        return true
    }

    @discardableResult
    func createWorkspaceFromCommand(preferredWindowID: UUID?) -> Bool {
        guard let target = createWorkspaceCommandTarget(preferredWindowID: preferredWindowID) else {
            return false
        }

        switch target {
        case .existingWindow(let windowID):
            return sendNavigation(.createWorkspace(windowID: windowID, title: nil, activate: true))
        case .newWindow:
            return sendNavigation(
                .createWindow(
                    seed: nil,
                    initialFrame: commandCreateWindowFrame(cascadingFromSourceWindow: false)
                )
            )
        }
    }

    @discardableResult
    func renameSelectedWorkspaceFromCommand(preferredWindowID: UUID?) -> Bool {
        guard let selection = commandSelection(preferredWindowID: preferredWindowID) else { return false }
        pendingRenameWorkspaceRequest = PendingWorkspaceRenameRequest(
            windowID: selection.windowID,
            workspaceID: selection.workspace.id
        )
        return true
    }

    func canRenameSelectedWorkspaceTabFromCommand(preferredWindowID: UUID?) -> Bool {
        guard let workspace = commandSelection(preferredWindowID: preferredWindowID)?.workspace else { return false }
        guard let selectedTabID = workspace.resolvedSelectedTabID else {
            return false
        }
        return workspace.tab(id: selectedTabID) != nil
    }

    @discardableResult
    func renameSelectedWorkspaceTabFromCommand(preferredWindowID: UUID?) -> Bool {
        guard let selection = commandSelection(preferredWindowID: preferredWindowID) else { return false }
        let workspace = selection.workspace
        guard let selectedTabID = workspace.resolvedSelectedTabID,
              workspace.tab(id: selectedTabID) != nil else {
            return false
        }
        pendingRenameWorkspaceTabRequest = PendingWorkspaceTabRenameRequest(
            windowID: selection.windowID,
            workspaceID: workspace.id,
            tabID: selectedTabID
        )
        return true
    }

    func canCloseSelectedWorkspaceTabFromCommand(preferredWindowID: UUID?) -> Bool {
        canRenameSelectedWorkspaceTabFromCommand(preferredWindowID: preferredWindowID)
    }

    @discardableResult
    func closeSelectedWorkspaceTabFromCommand(preferredWindowID: UUID?) -> Bool {
        guard let selection = commandSelection(preferredWindowID: preferredWindowID) else { return false }
        let workspace = selection.workspace
        guard let selectedTabID = workspace.resolvedSelectedTabID,
              workspace.tab(id: selectedTabID) != nil else {
            return false
        }
        pendingCloseWorkspaceTabRequest = PendingWorkspaceTabCloseRequest(
            windowID: selection.windowID,
            workspaceID: workspace.id,
            tabID: selectedTabID
        )
        return true
    }

    @discardableResult
    func requestWorkspaceClose(workspaceID: UUID) -> Bool {
        guard let selection = state.workspaceSelection(containingWorkspaceID: workspaceID) else { return false }
        return requestWorkspaceClose(
            windowID: selection.windowID,
            workspaceID: selection.workspaceID,
            source: .ui("sidebar_workspace_close")
        )
    }

    @discardableResult
    func closeSelectedWorkspaceFromCommand(
        preferredWindowID: UUID?,
        source: AppActionSource = .command("close_workspace")
    ) -> Bool {
        guard let selection = commandSelection(preferredWindowID: preferredWindowID) else { return false }
        return requestWorkspaceClose(
            windowID: selection.windowID,
            workspaceID: selection.workspace.id,
            source: source
        )
    }

    func consumePendingWorkspaceCloseRequest(
        windowID: UUID
    ) -> PendingWorkspaceCloseRequest? {
        guard let request = pendingCloseWorkspaceRequest,
              request.windowID == windowID else { return nil }
        pendingCloseWorkspaceRequest = nil
        return request
    }

    func consumePendingWorkspaceRenameRequest(
        windowID: UUID
    ) -> PendingWorkspaceRenameRequest? {
        guard let request = pendingRenameWorkspaceRequest,
              request.windowID == windowID else { return nil }
        pendingRenameWorkspaceRequest = nil
        return request
    }

    func consumePendingWorkspaceTabRenameRequest(
        windowID: UUID
    ) -> PendingWorkspaceTabRenameRequest? {
        guard let request = pendingRenameWorkspaceTabRequest,
              request.windowID == windowID else { return nil }
        pendingRenameWorkspaceTabRequest = nil
        return request
    }

    func consumePendingWorkspaceTabCloseRequest(
        windowID: UUID
    ) -> PendingWorkspaceTabCloseRequest? {
        guard let request = pendingCloseWorkspaceTabRequest,
              request.windowID == windowID else { return nil }
        pendingCloseWorkspaceTabRequest = nil
        return request
    }

    func consumePendingSidebarSessionFlashRequest(
        windowID: UUID,
        requestID: UUID
    ) -> PendingSidebarSessionFlashRequest? {
        guard let request = pendingSidebarSessionFlashRequest,
              request.windowID == windowID,
              request.requestID == requestID else { return nil }
        pendingSidebarSessionFlashRequest = nil
        return request
    }

    func consumePendingPanelFlashRequest(
        windowID: UUID,
        requestID: UUID
    ) -> PendingPanelFlashRequest? {
        guard let request = pendingPanelFlashRequest,
              request.windowID == windowID,
              request.requestID == requestID else { return nil }
        pendingPanelFlashRequest = nil
        return request
    }

    func consumePendingBrowserLocationFocusRequest(
        windowID: UUID
    ) -> PendingBrowserLocationFocusRequest? {
        guard let request = pendingBrowserLocationFocusRequest,
              request.windowID == windowID else { return nil }
        pendingBrowserLocationFocusRequest = nil
        return request
    }

    @discardableResult
    func focusExplicitlyNavigatedPanel(
        windowID: UUID,
        workspaceID: UUID,
        panelID: UUID
    ) -> Bool {
        focusPanel(
            windowID: windowID,
            workspaceID: workspaceID,
            panelID: panelID,
            flashPanelOnSuccess: true
        )
    }

    @discardableResult
    func focusDroppedFilePanel(
        windowID: UUID,
        workspaceID: UUID,
        panelID: UUID
    ) -> Bool {
        focusPanel(
            windowID: windowID,
            workspaceID: workspaceID,
            panelID: panelID,
            flashPanelOnSuccess: false,
            alwaysActivateWindow: true
        )
    }

    @discardableResult
    func focusPanel(containing panelID: UUID, intent: NavigationIntent = .user) -> Bool {
        if intent == .restoration {
            return resolvedNavigationPanelID == panelID
        }
        guard let selection = state.workspaceSelection(containingPanelID: panelID) else {
            return false
        }

        return focusPanel(
            windowID: selection.windowID,
            workspaceID: selection.workspaceID,
            panelID: panelID,
            flashPanelOnSuccess: false,
            intent: intent
        )
    }

    @discardableResult
    /// Closes the workspace the person confirmed. `closingTaskSpaceIDs`
    /// are its finished task spaces, which close first, so they do not
    /// become top-level workspaces; see `ProjectCloseTaskSpaces`. Only
    /// spaces still nested under this workspace close.
    func confirmWorkspaceClose(
        windowID: UUID,
        workspaceID: UUID,
        source: AppActionSource = .workspaceCloseConfirmation,
        closingTaskSpaceIDs: [UUID] = []
    ) -> Bool {
        let request = PendingWorkspaceCloseRequest(
            windowID: windowID,
            workspaceID: workspaceID,
            source: source
        )
        let actionSource = pendingCloseWorkspaceRequest == request
            ? pendingCloseWorkspaceRequest?.source ?? source
            : source
        if pendingCloseWorkspaceRequest == request {
            pendingCloseWorkspaceRequest = nil
        }
        guard let selection = state.workspaceSelection(containingWorkspaceID: workspaceID),
              selection.windowID == windowID else { return false }
        for taskSpaceID in closingTaskSpaceIDs
        where state.workspacesByID[taskSpaceID]?.parentWorkspaceID == workspaceID {
            _ = send(.closeWorkspace(workspaceID: taskSpaceID), source: actionSource)
        }
        let didCloseWorkspace = send(
            .closeWorkspace(workspaceID: workspaceID),
            source: actionSource
        )
        if didCloseWorkspace, pendingRenameWorkspaceRequest?.workspaceID == workspaceID {
            pendingRenameWorkspaceRequest = nil
        }
        return didCloseWorkspace
    }

    private func prunePendingCommandRequests() {
        if let request = pendingRenameWorkspaceRequest,
           pendingRenameWorkspaceRequestIsValid(request) == false {
            pendingRenameWorkspaceRequest = nil
        }

        if let request = pendingRenameWorkspaceTabRequest,
           pendingRenameWorkspaceTabRequestIsValid(request) == false {
            pendingRenameWorkspaceTabRequest = nil
        }

        if let request = pendingCloseWorkspaceTabRequest,
           pendingWorkspaceTabRequestIsValid(
               windowID: request.windowID,
               workspaceID: request.workspaceID,
               tabID: request.tabID
           ) == false {
            pendingCloseWorkspaceTabRequest = nil
        }

        if let request = pendingCloseWorkspaceRequest,
           pendingWorkspaceCloseRequestIsValid(request) == false {
            pendingCloseWorkspaceRequest = nil
        }

        if let request = pendingSidebarSessionFlashRequest,
           pendingSidebarSessionFlashRequestIsValid(request) == false {
            pendingSidebarSessionFlashRequest = nil
        }

        if let request = pendingPanelFlashRequest,
           pendingPanelFlashRequestIsValid(request) == false {
            pendingPanelFlashRequest = nil
        }

        if let request = pendingBrowserLocationFocusRequest,
           pendingBrowserLocationFocusRequestIsValid(request) == false {
            pendingBrowserLocationFocusRequest = nil
        }
    }

    private func pendingRenameWorkspaceRequestIsValid(_ request: PendingWorkspaceRenameRequest) -> Bool {
        pendingWorkspaceRequestExists(windowID: request.windowID, workspaceID: request.workspaceID)
    }

    private func pendingRenameWorkspaceTabRequestIsValid(_ request: PendingWorkspaceTabRenameRequest) -> Bool {
        pendingWorkspaceTabRequestIsValid(
            windowID: request.windowID,
            workspaceID: request.workspaceID,
            tabID: request.tabID
        )
    }

    private func pendingWorkspaceTabRequestIsValid(windowID: UUID, workspaceID: UUID, tabID: UUID) -> Bool {
        guard pendingWorkspaceRequestExists(windowID: windowID, workspaceID: workspaceID),
              let workspace = state.workspacesByID[workspaceID] else {
            return false
        }
        return workspace.tab(id: tabID) != nil
    }

    private func pendingWorkspaceCloseRequestIsValid(_ request: PendingWorkspaceCloseRequest) -> Bool {
        pendingWorkspaceRequestExists(windowID: request.windowID, workspaceID: request.workspaceID)
    }

    private func pendingSidebarSessionFlashRequestIsValid(
        _ request: PendingSidebarSessionFlashRequest
    ) -> Bool {
        guard pendingWorkspaceRequestExists(windowID: request.windowID, workspaceID: request.workspaceID),
              let workspace = state.workspacesByID[request.workspaceID] else {
            return false
        }
        guard let panelID = request.panelID else {
            return true
        }
        return workspace.panelState(for: panelID) != nil
    }

    private func pendingPanelFlashRequestIsValid(_ request: PendingPanelFlashRequest) -> Bool {
        guard pendingWorkspaceRequestExists(windowID: request.windowID, workspaceID: request.workspaceID),
              let workspace = state.workspacesByID[request.workspaceID] else {
            return false
        }
        return workspace.panelState(for: request.panelID) != nil
    }

    private func pendingBrowserLocationFocusRequestIsValid(
        _ request: PendingBrowserLocationFocusRequest
    ) -> Bool {
        guard pendingWorkspaceRequestExists(windowID: request.windowID, workspaceID: request.workspaceID),
              let workspace = state.workspacesByID[request.workspaceID],
              case .web(let webState)? = workspace.panelState(for: request.panelID) else {
            return false
        }
        return webState.definition == .browser
    }

    private func pendingWorkspaceRequestExists(windowID: UUID, workspaceID: UUID) -> Bool {
        guard let window = state.window(id: windowID),
              window.workspaceIDs.contains(workspaceID),
              state.workspacesByID[workspaceID] != nil else {
            return false
        }
        return true
    }

    var selectedWindow: WindowState? {
        guard let selectedWindowID = state.selectedWindowID else { return nil }
        return state.window(id: selectedWindowID)
    }

    var selectedWorkspace: WorkspaceState? {
        state.selectedWorkspaceSelection()?.workspace
    }

    @discardableResult
    func addActionAppliedObserver(_ observer: @escaping ActionAppliedObserver) -> UUID {
        let token = UUID()
        actionAppliedObservers[token] = observer
        return token
    }

    func removeActionAppliedObserver(_ token: UUID) {
        actionAppliedObservers.removeValue(forKey: token)
    }

    @discardableResult
    func autoOpenGettingStartedPanelIfNeeded(workspaceID: UUID) -> Bool {
        return performNavigation(intent: .restoration) {
            guard hasAutoOpenedGettingStartedPanelThisLaunch == false else { return false }
            guard openGettingStartedPanel(workspaceID: workspaceID) else { return false }
            hasAutoOpenedGettingStartedPanelThisLaunch = true
            return true
        }
    }

    func setAskBeforeQuitting(_ askBeforeQuitting: Bool) {
        guard self.askBeforeQuitting != askBeforeQuitting else { return }
        self.askBeforeQuitting = askBeforeQuitting
        guard persistUserSettings else { return }
        ToasttySettingsStore.persistAskBeforeQuitting(askBeforeQuitting)
    }

    func setLocalDocumentMarkdownViewMode(_ mode: LocalDocumentMarkdownViewMode) {
        guard localDocumentMarkdownViewMode != mode else { return }
        localDocumentMarkdownViewMode = mode
        guard persistUserSettings else { return }
        ToasttySettingsStore.persistLocalDocumentMarkdownViewMode(mode)
    }

    func setLocalDocumentAppearance(_ appearance: LocalDocumentAppearance) {
        guard localDocumentAppearance != appearance else { return }
        localDocumentAppearance = appearance
        guard persistUserSettings else { return }
        ToasttySettingsStore.persistLocalDocumentAppearance(appearance)
    }

    func setWorkspaceMergeMode(_ mode: WorkspaceMergeMode) {
        guard workspaceMergeMode != mode else { return }
        workspaceMergeMode = mode
        guard persistUserSettings else { return }
        ToasttySettingsStore.persistWorkspaceMergeMode(mode)
    }

    func setURLRoutingPreferences(_ preferences: URLRoutingPreferences) {
        urlRoutingPreferences = preferences
    }

    func setLocalDocumentRoutingPreferences(_ preferences: LocalDocumentRoutingPreferences) {
        localDocumentRoutingPreferences = preferences
    }

    @discardableResult
    func openURLInBrowser(
        preferredWindowID: UUID?,
        url: URL,
        placement: URLBrowserOpenPlacement
    ) -> Bool {
        createBrowserPanelFromCommand(
            preferredWindowID: preferredWindowID,
            request: BrowserPanelCreateRequest(
                initialURL: url.absoluteString,
                placementOverride: placement.webPanelPlacement
            )
        )
    }

    private func createWorkspaceCommandTarget(preferredWindowID: UUID?) -> WorkspaceCommandTarget? {
        if let preferredWindowID {
            guard state.window(id: preferredWindowID) != nil else {
                return state.windows.isEmpty ? .newWindow : nil
            }
            return .existingWindow(preferredWindowID)
        }

        if let selectedWindowID = state.selectedWindowID,
           state.window(id: selectedWindowID) != nil {
            return .existingWindow(selectedWindowID)
        }

        if let firstWindowID = state.windows.first?.id {
            return .existingWindow(firstWindowID)
        }

        return .newWindow
    }

    /// Which task space the sidebar draws each task space under; see
    /// `TaskRecordStore.linkedParentTaskSpaceID(of:in:)`.
    private func sidebarLinkedParentID(sessionRuntimeStore: SessionRuntimeStore?) -> (UUID) -> UUID? {
        guard let records = sessionRuntimeStore?.taskCoordinator?.records else { return { _ in nil } }
        let state = state
        return { workspaceID in
            state.workspacesByID[workspaceID].flatMap { records.linkedParentTaskSpaceID(of: $0, in: state) }
        }
    }

    /// `allowing` limits the pick to the targets it accepts and ignores the
    /// saved cycle, for a pick made just before a workspace closes.
    private func nextUnreadOrActivePanelTarget(
        preferredWindowID: UUID?,
        sessionRuntimeStore: SessionRuntimeStore?,
        updatingCycleState: Bool = true,
        allowing: ((PanelNavigationTarget) -> Bool)? = nil
    ) -> PanelNavigationTarget? {
        guard let selection = commandSelection(preferredWindowID: preferredWindowID),
              let selectedTabID = selection.workspace.resolvedSelectedTabID else {
            return nil
        }

        let listsOnlyNeedsYou = sidebarListsOnlyNeedsYou(
            windowID: selection.windowID,
            sessionRuntimeStore: sessionRuntimeStore
        )
        let livePanelIDs = sessionRuntimeStore?.activePanelIDs(
            matching: Self.nextUnreadOrActionRequiredFallbackStatusKinds
                .union(Self.nextUnreadOrWorkingFallbackStatusKinds)
        ) ?? []
        // Needs you lists a running row under Running, also when its last
        // turn is unread.
        let hiddenRunningPanelIDs = listsOnlyNeedsYou
            ? sessionRuntimeStore.map(Self.runningPanelIDsHiddenFromNeedsYou) ?? []
            : []
        let taskStages = (sessionRuntimeStore?.taskCoordinator?.board?.items() ?? [])
            .reduce(into: [UUID: TaskStage]()) { stages, item in
                if let workspaceID = item.taskSpaceWorkspaceID {
                    stages[workspaceID] = item.stage
                }
            }
        let navigationOrder = SidebarPanelNavigationOrder(
            state: state,
            sessionRegistry: sessionRuntimeStore?.sessionRegistry,
            linkedParentID: sidebarLinkedParentID(sessionRuntimeStore: sessionRuntimeStore),
            windowID: selection.windowID,
            workspaceID: selection.workspace.id,
            focusedPanelID: selection.workspace.focusedPanelID
        )
        if let unreadTarget = navigationOrder.all.first(where: { target in
            guard allowing?(target) != false,
                  !hiddenRunningPanelIDs.contains(target.panelID),
                  let workspace = state.workspacesByID[target.workspaceID],
                  workspace.tab(id: target.tabID)?.unreadPanelIDs.contains(target.panelID) == true else {
                return false
            }
            guard sessionRuntimeStore?.skipsUnreadForNextActive(
                panelID: target.panelID, workspaceID: target.workspaceID
            ) != true else { return false }
            // A merge marks its workspace done to record acceptance while
            // checks still run. The task's stage says whether work finished.
            let skipsQuietUnread = taskStages[target.workspaceID].map {
                $0 == .toShip || $0 == .done || $0 == .archived
            } ?? (workspace.doneAt != nil)
            return !skipsQuietUnread || livePanelIDs.contains(target.panelID)
        }) {
            if updatingCycleState {
                nextActiveCycleState = nil
            }
            logNextUnreadOrActivePanelResolution(
                selection: selection,
                selectedTabID: selectedTabID,
                resolution: "unread",
                target: unreadTarget,
                sessionRuntimeStore: sessionRuntimeStore,
                cycleResetReason: "unread_preemption"
            )
            return unreadTarget
        }

        guard let sessionRuntimeStore else {
            if updatingCycleState {
                nextActiveCycleState = nil
            }
            logNextUnreadOrActivePanelResolution(
                selection: selection,
                selectedTabID: selectedTabID,
                resolution: "none",
                target: nil,
                sessionRuntimeStore: nil,
                cycleResetReason: "no_session_runtime_store"
            )
            return nil
        }

        if let allowing {
            let entries = buildNextActiveCycleEntries(
                anchor: NextActiveCycleAnchor(
                    windowID: selection.windowID,
                    workspaceID: selection.workspace.id,
                    selectedTabID: selectedTabID,
                    focusedPanelID: selection.workspace.focusedPanelID
                ),
                listsOnlyNeedsYou: listsOnlyNeedsYou,
                sessionRuntimeStore: sessionRuntimeStore
            )
            let match = entries.lazy.compactMap { entry in
                self.panelNavigationTarget(for: entry.panelID).map { (entry, $0) }
            }.first { allowing($0.1) }
            logNextUnreadOrActivePanelResolution(
                selection: selection,
                selectedTabID: selectedTabID,
                resolution: match?.0.segment.rawValue ?? "none",
                target: match?.1,
                sessionRuntimeStore: sessionRuntimeStore,
                cycleResetReason: nil
            )
            return match?.1
        }

        let activeCycleResolution = nextUnreadOrActiveCycleTarget(
            selection: selection,
            selectedTabID: selectedTabID,
            listsOnlyNeedsYou: listsOnlyNeedsYou,
            sessionRuntimeStore: sessionRuntimeStore,
            updatingCycleState: updatingCycleState
        )
        logNextUnreadOrActivePanelResolution(
            selection: selection,
            selectedTabID: selectedTabID,
            resolution: activeCycleResolution.resolution,
            target: activeCycleResolution.target,
            sessionRuntimeStore: sessionRuntimeStore,
            cycleResetReason: activeCycleResolution.cycleResetReason
        )
        return activeCycleResolution.target
    }

    /// `listsOnlyNeedsYou` comes from the window the command runs in, also
    /// when the saved cycle started in another window, so a cycle built for
    /// the other segment no longer matches and restarts.
    private func nextUnreadOrActiveCycleTarget(
        selection: WindowCommandSelection,
        selectedTabID: UUID,
        listsOnlyNeedsYou: Bool,
        sessionRuntimeStore: SessionRuntimeStore,
        updatingCycleState: Bool
    ) -> (target: PanelNavigationTarget?, resolution: String, cycleResetReason: String?) {
        let currentAnchor = NextActiveCycleAnchor(
            windowID: selection.windowID,
            workspaceID: selection.workspace.id,
            selectedTabID: selectedTabID,
            focusedPanelID: selection.workspace.focusedPanelID
        )
        var cycleResetReason: String?

        if let cycleState = nextActiveCycleState {
            if let expectedCurrentTarget = panelNavigationTarget(for: cycleState.entries[cycleState.lastReturnedIndex].panelID),
               expectedCurrentTarget.windowID == selection.windowID,
               expectedCurrentTarget.workspaceID == selection.workspace.id,
               expectedCurrentTarget.tabID == selectedTabID,
               expectedCurrentTarget.panelID == selection.workspace.focusedPanelID {
                let rebuiltEntries = buildNextActiveCycleEntries(
                    anchor: cycleState.anchor,
                    listsOnlyNeedsYou: listsOnlyNeedsYou,
                    sessionRuntimeStore: sessionRuntimeStore
                )
                if rebuiltEntries == cycleState.entries {
                    let nextIndex = cycleState.lastReturnedIndex < cycleState.entries.count - 1
                        ? cycleState.lastReturnedIndex + 1
                        : 0
                    let nextEntry = cycleState.entries[nextIndex]
                    if let target = panelNavigationTarget(for: nextEntry.panelID) {
                        if updatingCycleState {
                            nextActiveCycleState = NextActiveCycleState(
                                anchor: cycleState.anchor,
                                entries: cycleState.entries,
                                lastReturnedIndex: nextIndex
                            )
                        }
                        return (target, nextEntry.segment.rawValue, nil)
                    }
                    cycleResetReason = "cycle_target_missing"
                } else {
                    cycleResetReason = "cycle_entries_changed"
                }
            } else {
                cycleResetReason = "focus_changed"
            }
            if updatingCycleState {
                nextActiveCycleState = nil
            }
        }

        let entries = buildNextActiveCycleEntries(
            anchor: currentAnchor,
            listsOnlyNeedsYou: listsOnlyNeedsYou,
            sessionRuntimeStore: sessionRuntimeStore
        )
        guard let firstEntry = entries.first,
              let target = panelNavigationTarget(for: firstEntry.panelID) else {
            return (nil, "none", cycleResetReason)
        }

        if updatingCycleState {
            nextActiveCycleState = NextActiveCycleState(
                anchor: currentAnchor,
                entries: entries,
                lastReturnedIndex: 0
            )
        }
        return (target, firstEntry.segment.rawValue, cycleResetReason)
    }

    private func buildNextActiveCycleEntries(
        anchor: NextActiveCycleAnchor,
        listsOnlyNeedsYou: Bool,
        sessionRuntimeStore: SessionRuntimeStore
    ) -> [NextActiveCycleEntry] {
        let actionRequiredPanelIDs = sessionRuntimeStore.activePanelIDs(
            matching: Self.nextUnreadOrActionRequiredFallbackStatusKinds
        )
        // The Needs you segment lists neither working sessions nor a flag
        // for later, so the jump does not visit them either.
        let workingPanelIDs = listsOnlyNeedsYou ? [] : sessionRuntimeStore.activePanelIDs(
            matching: Self.nextUnreadOrWorkingFallbackStatusKinds
        )
        let laterPanelIDs = listsOnlyNeedsYou ? [] : sessionRuntimeStore.activeLaterPanelIDs()
        let navigationOrder = SidebarPanelNavigationOrder(
            state: state,
            sessionRegistry: sessionRuntimeStore.sessionRegistry,
            linkedParentID: sidebarLinkedParentID(sessionRuntimeStore: sessionRuntimeStore),
            windowID: anchor.windowID,
            workspaceID: anchor.workspaceID,
            focusedPanelID: anchor.focusedPanelID
        )
        // A task space already reached through an agent or later flag needs
        // no second target. Jumping between its panes must not remap a review
        // entry and restart the cycle.
        let representedWorkspaceIDs = Set(actionRequiredPanelIDs.union(workingPanelIDs).union(laterPanelIDs).compactMap {
            state.workspaceSelection(containingPanelID: $0)?.workspaceID
        })
        // Review and a pending question are task stages, not agent statuses.
        // Use the board's cached stage so a read answer or an exited agent
        // does not hide the task.
        let reviewPanelIDs = Set((sessionRuntimeStore.taskCoordinator?.board?.items() ?? []).compactMap { item -> UUID? in
            switch item.stage {
            case .needsYou(.review), .needsYou(.readyForReview), .needsYou(.awaitingReply): break
            default: return nil
            }
            guard let workspaceID = item.taskSpaceWorkspaceID,
                  !representedWorkspaceIDs.contains(workspaceID),
                  let workspace = state.workspacesByID[workspaceID] else { return nil }
            if let panelID = workspace.focusedPanelID,
               workspace.tabID(containingPanelID: panelID) != nil {
                return panelID
            }
            return navigationOrder.all.first { $0.workspaceID == workspaceID }?.panelID
        })
        var entries: [NextActiveCycleEntry] = []
        var seenPanelIDs = Set<UUID>()

        // Preserve read action-required priority while storing it in the
        // persisted cycle so repeated jumps can still reach working rows.
        let actionRequiredTargets = navigationOrder.all.filter { actionRequiredPanelIDs.contains($0.panelID) }
        entries.append(contentsOf: actionRequiredTargets.map { target in
            seenPanelIDs.insert(target.panelID)
            return NextActiveCycleEntry(panelID: target.panelID, segment: .actionRequired)
        })

        let reviewTargets = navigationOrder.all.filter {
            reviewPanelIDs.contains($0.panelID) && !seenPanelIDs.contains($0.panelID)
        }
        entries.append(contentsOf: reviewTargets.map { target in
            seenPanelIDs.insert(target.panelID)
            return NextActiveCycleEntry(panelID: target.panelID, segment: .review)
        })

        let forwardWorkingTargets = navigationOrder.forward.filter {
            workingPanelIDs.contains($0.panelID) && !seenPanelIDs.contains($0.panelID)
        }
        entries.append(contentsOf: forwardWorkingTargets.map { target in
            seenPanelIDs.insert(target.panelID)
            return NextActiveCycleEntry(panelID: target.panelID, segment: .workingForward)
        })

        let laterTargets = navigationOrder.all.filter {
            laterPanelIDs.contains($0.panelID) && !seenPanelIDs.contains($0.panelID)
        }
        entries.append(contentsOf: laterTargets.map { target in
            seenPanelIDs.insert(target.panelID)
            return NextActiveCycleEntry(panelID: target.panelID, segment: .later)
        })

        let wrappedWorkingTargets = navigationOrder.wrapped.filter {
            workingPanelIDs.contains($0.panelID) && !seenPanelIDs.contains($0.panelID)
        }
        entries.append(contentsOf: wrappedWorkingTargets.map { target in
            seenPanelIDs.insert(target.panelID)
            return NextActiveCycleEntry(panelID: target.panelID, segment: .workingWrapped)
        })

        // The coordinator is not a jump target, also when it has the focus.
        if entries.isEmpty == false,
           let focusedPanelID = anchor.focusedPanelID,
           seenPanelIDs.contains(focusedPanelID) == false,
           anchor.workspaceID != state.coordinatorWorkspaceID {
            if actionRequiredPanelIDs.contains(focusedPanelID) {
                entries.append(NextActiveCycleEntry(panelID: focusedPanelID, segment: .actionRequired))
            } else if reviewPanelIDs.contains(focusedPanelID) {
                entries.append(NextActiveCycleEntry(panelID: focusedPanelID, segment: .review))
            } else if workingPanelIDs.contains(focusedPanelID) {
                entries.append(NextActiveCycleEntry(panelID: focusedPanelID, segment: .workingWrapped))
            } else if laterPanelIDs.contains(focusedPanelID) {
                entries.append(NextActiveCycleEntry(panelID: focusedPanelID, segment: .later))
            }
        }

        return entries
    }

    /// Jump to Next Active follows the sidebar segment of the window it runs
    /// in. The segments show only with the task system; without it the
    /// sidebar lists everything.
    private func sidebarListsOnlyNeedsYou(windowID: UUID, sessionRuntimeStore: SessionRuntimeStore?) -> Bool {
        sessionRuntimeStore?.taskCoordinator != nil
            && state.window(id: windowID)?.sidebarSegment == .needsYou
    }

    /// Panels whose sidebar row is Running, which the Needs you segment does
    /// not list, also when the panel is unread: a working session or a
    /// working program. A working session that lists there because a child
    /// session needs the user is not a target: the child's own panel is.
    private static func runningPanelIDsHiddenFromNeedsYou(_ sessionRuntimeStore: SessionRuntimeStore) -> Set<UUID> {
        sessionRuntimeStore.activePanelIDs(matching: nextUnreadOrWorkingFallbackStatusKinds)
            .union(sessionRuntimeStore.workingProgramPanelIDs())
    }

    private func panelNavigationTarget(for panelID: UUID) -> PanelNavigationTarget? {
        guard let selection = state.workspaceSelection(containingPanelID: panelID),
              let tabID = selection.workspace.tabID(containingPanelID: panelID) else {
            return nil
        }

        return PanelNavigationTarget(
            windowID: selection.windowID,
            workspaceID: selection.workspaceID,
            tabID: tabID,
            panelID: panelID
        )
    }

    private static func isGettingStartedPanel(_ tab: RightAuxPanelTabState) -> Bool {
        guard case .web(let webState) = tab.panelState,
              webState.definition == .browser else {
            return false
        }

        // `currentURL` takes precedence so a tab navigated away from the page
        // is not repurposed when the user opens Getting Started again.
        return isGettingStartedURL(webState.currentURL ?? webState.initialURL)
    }

    private static func isGettingStartedURL(_ value: String?) -> Bool {
        guard let value,
              let url = URL(string: value),
              url.scheme?.caseInsensitiveCompare("toastty") == .orderedSame,
              url.host?.caseInsensitiveCompare("getting-started") == .orderedSame else {
            return false
        }
        return true
    }

    private static func gettingStartedPanelURL(anchor: String?) -> String {
        guard let anchor else {
            return "toastty://getting-started/"
        }
        return "toastty://getting-started/#\(anchor)"
    }

    private static func normalizedGettingStartedAnchor(_ anchor: String?) -> String? {
        guard let anchor = anchor?.trimmingCharacters(in: .whitespacesAndNewlines),
              anchor.isEmpty == false else {
            return nil
        }
        return anchor
    }

    private func createdBrowserPanelID(
        in workspace: WorkspaceState,
        previousPanelIDs: Set<UUID>
    ) -> UUID? {
        let createdPanelIDs = Set(workspace.allPanelsByID.keys).subtracting(previousPanelIDs)

        if let activePanelID = workspace.rightAuxPanel.activePanelID,
           createdPanelIDs.contains(activePanelID),
           case .web(let webState)? = workspace.rightAuxPanel.panelState(for: activePanelID),
           webState.definition == .browser {
            return activePanelID
        }

        if let focusedPanelID = workspace.focusedPanelID,
           createdPanelIDs.contains(focusedPanelID),
           case .web(let webState)? = workspace.panels[focusedPanelID],
           webState.definition == .browser {
            return focusedPanelID
        }

        return createdPanelIDs.first { panelID in
            guard case .web(let webState)? = workspace.allPanelsByID[panelID] else {
                return false
            }
            return webState.definition == .browser
        }
    }

    private func createdLocalDocumentPanelID(
        in workspace: WorkspaceState,
        previousPanelIDs: Set<UUID>
    ) -> UUID? {
        let createdPanelIDs = Set(workspace.allPanelsByID.keys).subtracting(previousPanelIDs)

        if let activePanelID = workspace.rightAuxPanel.activePanelID,
           createdPanelIDs.contains(activePanelID),
           case .web(let webState)? = workspace.rightAuxPanel.panelState(for: activePanelID),
           webState.definition == .localDocument {
            return activePanelID
        }

        if let focusedPanelID = workspace.focusedPanelID,
           createdPanelIDs.contains(focusedPanelID),
           case .web(let webState)? = workspace.panels[focusedPanelID],
           webState.definition == .localDocument {
            return focusedPanelID
        }

        return createdPanelIDs.first { panelID in
            guard case .web(let webState)? = workspace.allPanelsByID[panelID] else {
                return false
            }
            return webState.definition == .localDocument
        }
    }

    private func createdScratchpadPanelID(
        in workspace: WorkspaceState,
        previousPanelIDs: Set<UUID>
    ) -> UUID? {
        let createdPanelIDs = Set(workspace.allPanelsByID.keys).subtracting(previousPanelIDs)

        if let activePanelID = workspace.rightAuxPanel.activePanelID,
           createdPanelIDs.contains(activePanelID),
           case .web(let webState)? = workspace.rightAuxPanel.panelState(for: activePanelID),
           webState.definition == .scratchpad {
            return activePanelID
        }

        if let focusedPanelID = workspace.focusedPanelID,
           createdPanelIDs.contains(focusedPanelID),
           case .web(let webState)? = workspace.panels[focusedPanelID],
           webState.definition == .scratchpad {
            return focusedPanelID
        }

        return createdPanelIDs.first { panelID in
            guard case .web(let webState)? = workspace.allPanelsByID[panelID] else {
                return false
            }
            return webState.definition == .scratchpad
        }
    }

    private func scratchpadPanelSelection(panelID: UUID) throws -> ScratchpadPanelSelection {
        guard let selection = state.workspaceSelection(containingPanelID: panelID),
              let panelState = selection.workspace.panelState(for: panelID),
              case .web(let webState) = panelState,
              webState.definition == .scratchpad else {
            throw ScratchpadPanelError.updatePanelFailed(panelID)
        }
        guard let scratchpad = webState.scratchpad else {
            throw ScratchpadPanelError.missingScratchpadState(panelID)
        }
        return ScratchpadPanelSelection(
            windowID: selection.windowID,
            workspaceID: selection.workspaceID,
            workspace: selection.workspace,
            scratchpad: scratchpad
        )
    }

    private func updateScratchpadPanelSessionLink(
        panelID: UUID,
        sessionLink: ScratchpadSessionLink?,
        documentStore: ScratchpadDocumentStore
    ) throws -> ScratchpadPanelLinkUpdate {
        let selection = try scratchpadPanelSelection(panelID: panelID)
        guard let existingDocument = try documentStore.load(documentID: selection.scratchpad.documentID) else {
            throw ScratchpadPanelError.missingDocument(selection.scratchpad.documentID)
        }

        let document: ScratchpadDocument
        if existingDocument.sessionLink != sessionLink {
            document = try documentStore.updateSessionLink(
                documentID: selection.scratchpad.documentID,
                sessionLink: sessionLink
            )
        } else {
            document = existingDocument
        }

        let nextScratchpad = ScratchpadState(
            documentID: document.documentID,
            sessionLink: sessionLink,
            revision: document.revision,
            purpose: document.purpose
        )
        if selection.scratchpad != nextScratchpad {
            guard send(
                .updateScratchpadPanelState(
                    panelID: panelID,
                    scratchpad: nextScratchpad,
                    title: nil
                )
            ) else {
                throw ScratchpadPanelError.updatePanelFailed(panelID)
            }
        }

        return ScratchpadPanelLinkUpdate(
            windowID: selection.windowID,
            workspaceID: selection.workspaceID,
            documentID: document.documentID,
            revision: document.revision
        )
    }

    private func scratchpadLinkedPanels() -> [ScratchpadLinkedPanel] {
        state.workspacesByID.values
            .flatMap { workspace in
                workspace.allPanelsByID.compactMap { panelID, panelState in
                    guard case .web(let webState) = panelState,
                          webState.definition == .scratchpad,
                          let sessionID = webState.scratchpad?.sessionLink?.sessionID else {
                        return nil
                    }
                    return ScratchpadLinkedPanel(panelID: panelID, sessionID: sessionID)
                }
            }
            .sorted { lhs, rhs in
                lhs.panelID.uuidString < rhs.panelID.uuidString
            }
    }

    func linkedScratchpadPanels(sessionID: String) -> [ScratchpadPanelReference] {
        var result: [ScratchpadPanelReference] = []
        for window in state.windows {
            for workspaceID in window.workspaceIDs {
                guard let workspace = state.workspacesByID[workspaceID] else { continue }
                for (panelID, panelState) in workspace.allPanelsByID {
                    guard case .web(let webState) = panelState,
                          webState.definition == .scratchpad,
                          let scratchpad = webState.scratchpad,
                          let link = scratchpad.sessionLink,
                          link.sessionID == sessionID,
                          let tabID = scratchpadOwnerTabID(panelID: panelID, workspace: workspace),
                          let tab = workspace.tab(id: tabID),
                          case .terminal? = tab.panels[link.sourcePanelID],
                          tab.layoutTree.slotContaining(panelID: link.sourcePanelID) != nil else { continue }
                    result.append(ScratchpadPanelReference(
                        windowID: window.id, workspaceID: workspaceID, tabID: tabID,
                        panelID: panelID, documentID: scratchpad.documentID, webState: webState
                    ))
                }
            }
        }
        return result.sorted { $0.panelID.uuidString < $1.panelID.uuidString }
    }

    /// The session's stored preference. Callers that already have the bound
    /// panels can check it there and fall back to the sole binding.
    func preferredScratchpadDocumentID(sessionID: String) -> UUID? {
        defaultScratchpadDocumentIDsBySessionID[sessionID]
    }

    func defaultScratchpadPanel(sessionID: String) -> ScratchpadPanelReference? {
        defaultScratchpadPanel(sessionID: sessionID, panels: linkedScratchpadPanels(sessionID: sessionID))
    }

    private func defaultScratchpadPanel(sessionID: String, panels: [ScratchpadPanelReference]) -> ScratchpadPanelReference? {
        if let documentID = preferredScratchpadDocumentID(sessionID: sessionID),
           let panel = panels.first(where: { $0.documentID == documentID }) {
            return panel
        }
        return panels.count == 1 ? panels.first : nil
    }

    func resolveSessionScratchpad(sessionID: String, documentID: UUID? = nil) throws -> ScratchpadPanelReference? {
        let panels = linkedScratchpadPanels(sessionID: sessionID)
        if let documentID {
            guard let panel = panels.first(where: { $0.documentID == documentID }) else {
                throw ScratchpadPanelError.documentNotLinkedToSession(documentID, sessionID)
            }
            return panel
        }
        if let panel = defaultScratchpadPanel(sessionID: sessionID, panels: panels) { return panel }
        guard panels.isEmpty else { throw ScratchpadPanelError.missingDefaultScratchpad(sessionID) }
        return nil
    }

    @discardableResult
    func makeScratchpadDefault(
        panelID: UUID,
        sessionRuntimeStore: SessionRuntimeStore
    ) throws -> ScratchpadPanelReference {
        let selection = try scratchpadPanelSelection(panelID: panelID)
        guard let link = selection.scratchpad.sessionLink,
              let session = sessionRuntimeStore.sessionRegistry.activeSession(sessionID: link.sessionID),
              session.panelID == link.sourcePanelID,
              let panel = linkedScratchpadPanels(sessionID: link.sessionID).first(where: { $0.panelID == panelID }) else {
            throw ScratchpadPanelError.scratchpadIsUnbound(panelID)
        }
        defaultScratchpadDocumentIDsBySessionID[link.sessionID] = panel.documentID
        return panel
    }

    @discardableResult
    func updateScratchpadMetadata(
        panelID: UUID,
        title: String?,
        purpose: String?,
        expectedRevision: Int? = nil,
        documentStore: ScratchpadDocumentStore
    ) throws -> ScratchpadDocument {
        let selection = try scratchpadPanelSelection(panelID: panelID)
        let document = try documentStore.updateMetadata(
            documentID: selection.scratchpad.documentID, title: title, purpose: purpose,
            expectedRevision: expectedRevision
        )
        let scratchpad = ScratchpadState(
            documentID: document.documentID, sessionLink: selection.scratchpad.sessionLink,
            revision: document.revision, purpose: document.purpose
        )
        guard send(.updateScratchpadPanelState(
            panelID: panelID, scratchpad: scratchpad,
            title: document.title ?? WebPanelDefinition.scratchpad.defaultTitle
        )) else { throw ScratchpadPanelError.updatePanelFailed(panelID) }
        recordRecentRightPanelItem(Self.recentScratchpadItem(document: document, updatedAt: document.updatedAt))
        return document
    }

    private func pruneScratchpadDefaults() {
        guard !defaultScratchpadDocumentIDsBySessionID.isEmpty else { return }
        let retained = defaultScratchpadDocumentIDsBySessionID.filter { sessionID, documentID in
            linkedScratchpadPanels(sessionID: sessionID).contains { $0.documentID == documentID }
        }
        if retained != defaultScratchpadDocumentIDsBySessionID {
            defaultScratchpadDocumentIDsBySessionID = retained
        }
    }

    private func scratchpadOwnerTabID(panelID: UUID, workspace: WorkspaceState) -> UUID? {
        if let location = workspace.rightAuxPanelTabLocation(containingPanelID: panelID) {
            return location.mainTabID
        }
        return workspace.tabID(containingPanelID: panelID)
    }

    /// Scratchpad unread means "updated where you could not see it". An update to a
    /// scratchpad that is on screen, focused or not, stays read; WorkspaceView clears
    /// the unread mark once a background-updated scratchpad comes on screen.
    private func markScratchpadUpdatedIfNotVisible(workspaceID: UUID, panelID: UUID) {
        guard state.workspacesByID[workspaceID] != nil,
              scratchpadIsVisible(workspaceID: workspaceID, panelID: panelID) == false else {
            return
        }
        _ = send(.recordDesktopNotification(workspaceID: workspaceID, panelID: panelID))
    }

    /// Whether Toastty is the frontmost app. Unread marking and clearing both read
    /// this so they agree on when on-screen content counts as seen.
    var isAppActive: Bool {
        appIsActiveProvider()
    }

    private func scratchpadIsVisible(workspaceID: UUID, panelID: UUID) -> Bool {
        guard isAppActive,
              let selection = state.workspaceSelection(containingWorkspaceID: workspaceID),
              state.selectedWorkspaceID(in: selection.windowID) == workspaceID else {
            return false
        }
        return selection.workspace.panelIsDisplayedInSelectedTab(panelID)
    }

    private func recordRecentRightPanelItemIfNeeded(
        for action: AppAction,
        previousState: AppState,
        nextState: AppState
    ) {
        _ = previousState
        pruneBrowserRecentItemPanelMap(in: nextState)

        switch action {
        case .createWebPanel(_, let panel, let placement):
            guard placement == .rightPanel,
                  panel.definition != .browser,
                  let item = Self.recentItem(for: .web(panel), updatedAt: Date()) else {
                return
            }
            recordRecentRightPanelItem(item)

        case .createRightAuxWebPanel(_, _, _, let panel, _):
            guard panel.definition != .browser,
                  let item = Self.recentItem(for: .web(panel), updatedAt: Date()) else {
                return
            }
            recordRecentRightPanelItem(item)

        case .updateWebPanelMetadata(let panelID, _, _):
            guard let webState = Self.rightAuxWebPanelState(panelID: panelID, in: nextState),
                  webState.definition == .browser,
                  let item = Self.recentBrowserItem(for: webState, updatedAt: Date()) else {
                return
            }
            recordRecentRightPanelItem(
                item,
                replacingID: browserRecentItemIDByPanelID[panelID]
            )
            browserRecentItemIDByPanelID[panelID] = item.id

        default:
            return
        }
    }

    private func recordRecentRightPanelItem(
        _ item: RecentRightPanelItem,
        replacingID: RecentRightPanelItemID? = nil
    ) {
        recentRightPanelItems = recentRightPanelItemsStore.record(
            item,
            replacingID: replacingID
        )
    }

    private func recordRecentRightPanelItem(
        _ item: RecentRightPanelItem,
        panelIDForBrowserCoalescing panelID: UUID
    ) {
        let replacingID: RecentRightPanelItemID?
        if case .browser = item.id {
            replacingID = browserRecentItemIDByPanelID[panelID]
            browserRecentItemIDByPanelID[panelID] = item.id
        } else {
            replacingID = nil
        }
        recordRecentRightPanelItem(item, replacingID: replacingID)
    }

    private func removeRecentRightPanelItem(id: RecentRightPanelItemID) {
        recentRightPanelItems = recentRightPanelItemsStore.remove(id: id)
        browserRecentItemIDByPanelID = browserRecentItemIDByPanelID.filter { $0.value != id }
    }

    private func pruneBrowserRecentItemPanelMap(in state: AppState) {
        browserRecentItemIDByPanelID = browserRecentItemIDByPanelID.filter { panelID, _ in
            guard let webState = Self.rightAuxWebPanelState(panelID: panelID, in: state) else {
                return false
            }
            return webState.definition == .browser
        }
    }

    private func selectedRightPanelTabMatchingRecentItem(
        in workspace: WorkspaceState,
        itemID: RecentRightPanelItemID
    ) -> RightAuxPanelTabState? {
        guard let selectedTab = workspace.selectedTab else { return nil }

        return selectedTab.rightAuxPanel.orderedTabs.first { tab in
            Self.panelState(tab.panelState, matchesRecentItemID: itemID)
        }
    }

    private func selectedRightPanelBrowserPanelID(
        workspaceID: UUID,
        matchingURL url: String
    ) -> UUID? {
        guard let workspace = state.workspacesByID[workspaceID],
              let activeTab = workspace.selectedTab?.rightAuxPanel.activeTab,
              case .web(let webState) = activeTab.panelState,
              webState.definition == .browser,
              Self.normalizedBrowserRecentURL(webState.restorableURL) == url else {
            return nil
        }
        return activeTab.panelID
    }

    private static func rightAuxWebPanelState(panelID: UUID, in state: AppState) -> WebPanelState? {
        for workspace in state.workspacesByID.values {
            for tab in workspace.orderedTabs {
                guard case .web(let webState)? = tab.rightAuxPanel.panelState(for: panelID) else {
                    continue
                }
                return webState
            }
        }
        return nil
    }

    private static func recentItem(
        for panelState: PanelState,
        updatedAt: Date
    ) -> RecentRightPanelItem? {
        guard case .web(let webState) = panelState else { return nil }

        switch webState.definition {
        case .localDocument:
            guard let filePath = webState.localDocument?.filePath,
                  let resolved = resolvedLocalDocument(
                      filePath,
                      formatOverride: webState.localDocument?.format
                  ) else {
                return nil
            }
            return recentLocalDocumentItem(
                normalizedFilePath: resolved.normalizedFilePath,
                updatedAt: updatedAt
            )

        case .scratchpad:
            guard let documentID = webState.scratchpad?.documentID else {
                return nil
            }
            return RecentRightPanelItem(
                id: .scratchpad(documentID: documentID),
                title: webState.title,
                detail: "Scratchpad",
                updatedAt: updatedAt
            )

        case .browser:
            return recentBrowserItem(for: webState, updatedAt: updatedAt)

        case .diff:
            return nil
        }
    }

    private static func recentLocalDocumentItem(
        normalizedFilePath: String,
        updatedAt: Date
    ) -> RecentRightPanelItem {
        RecentRightPanelItem(
            id: .localDocument(path: normalizedFilePath),
            title: localDocumentDisplayName(for: normalizedFilePath),
            detail: abbreviatedFilePath(normalizedFilePath),
            updatedAt: updatedAt
        )
    }

    private static func recentScratchpadItem(
        document: ScratchpadDocument,
        updatedAt: Date
    ) -> RecentRightPanelItem {
        RecentRightPanelItem(
            id: .scratchpad(documentID: document.documentID),
            title: document.title ?? WebPanelDefinition.scratchpad.defaultTitle,
            detail: "Scratchpad",
            updatedAt: updatedAt
        )
    }

    private static func recentBrowserItem(
        for webState: WebPanelState,
        updatedAt: Date
    ) -> RecentRightPanelItem? {
        guard let normalizedURL = normalizedBrowserRecentURL(webState.restorableURL) else {
            return nil
        }

        let id = RecentRightPanelItemID.browser(url: normalizedURL)
        let title = normalizedBrowserTitle(webState.title, url: normalizedURL)
        return RecentRightPanelItem(
            id: id,
            title: title,
            detail: browserDetail(url: normalizedURL),
            updatedAt: updatedAt
        )
    }

    private static func panelState(
        _ panelState: PanelState,
        matchesRecentItemID itemID: RecentRightPanelItemID
    ) -> Bool {
        guard case .web(let webState) = panelState else { return false }

        switch itemID {
        case .localDocument(let path):
            guard webState.definition == .localDocument,
                  let recentPath = resolvedLocalDocument(path)?.normalizedFilePath,
                  let panelPath = webState.localDocument?.filePath,
                  let resolvedPanelPath = resolvedLocalDocument(
                      panelPath,
                      formatOverride: webState.localDocument?.format
                  )?.normalizedFilePath else {
                return false
            }
            return recentPath == resolvedPanelPath

        case .scratchpad(let documentID):
            return webState.definition == .scratchpad &&
                webState.scratchpad?.documentID == documentID

        case .browser(let url):
            return webState.definition == .browser &&
                normalizedBrowserRecentURL(webState.restorableURL) == normalizedBrowserRecentURL(url)
        }
    }

    static func normalizedBrowserRecentURL(_ value: String?) -> String? {
        guard let normalized = WebPanelState.normalizedCurrentURL(value),
              normalized.caseInsensitiveCompare("about:blank") != .orderedSame,
              let url = URL(string: normalized),
              let scheme = url.scheme?.lowercased() else {
            return nil
        }

        switch scheme {
        case "http", "https":
            return url.absoluteString
        case "file":
            return url.standardizedFileURL.absoluteString
        default:
            return nil
        }
    }

    private static func normalizedBrowserTitle(_ title: String, url: String) -> String {
        guard let normalizedTitle = WebPanelState.normalizedTitle(title),
              normalizedTitle != WebPanelDefinition.browser.defaultTitle else {
            return RecentRightPanelItemID.browser(url: url).fallbackTitle
        }
        return normalizedTitle
    }

    private static func browserDetail(url: String) -> String? {
        guard let parsedURL = URL(string: url) else { return nil }

        if parsedURL.isFileURL {
            return abbreviatedFilePath(parsedURL.standardizedFileURL.path)
        }

        if let host = parsedURL.host(percentEncoded: false) {
            return host
        }

        return parsedURL.scheme
    }

    private static func abbreviatedFilePath(_ path: String) -> String {
        let standardizedPath = (path as NSString).standardizingPath
        let homePath = NSHomeDirectory()
        if standardizedPath == homePath {
            return "~"
        }
        if standardizedPath.hasPrefix(homePath + "/") {
            return "~" + standardizedPath.dropFirst(homePath.count)
        }
        return standardizedPath
    }

    private func requestSidebarFlashForExhaustedUnreadOrActiveJump(
        selection: WindowCommandSelection
    ) {
        pendingSidebarSessionFlashRequest = PendingSidebarSessionFlashRequest(
            requestID: UUID(),
            windowID: selection.windowID,
            workspaceID: selection.workspace.id,
            panelID: selection.workspace.focusedPanelID
        )

        if let focusedPanelID = selection.workspace.focusedPanelID {
            requestPanelFlash(
                windowID: selection.windowID,
                workspaceID: selection.workspace.id,
                panelID: focusedPanelID
            )
        }
    }

    private func logNextUnreadOrActivePanelResolution(
        selection: WindowCommandSelection,
        selectedTabID: UUID,
        resolution: String,
        target: PanelNavigationTarget?,
        sessionRuntimeStore: SessionRuntimeStore?,
        cycleResetReason: String?
    ) {
        let selectedTabUnreadPanelIDs = selection.workspace.tab(id: selectedTabID)?.unreadPanelIDs ?? []
        let workspaceUnreadPanelIDs = selection.workspace.unreadPanelIDs
        let attentionPanelStatuses = sessionRuntimeStore.map { runtimeStore in
            runtimeStore
                .activePanelIDs(matching: Self.nextUnreadOrActionRequiredFallbackStatusKinds)
                .sorted { $0.uuidString < $1.uuidString }
                .compactMap { panelID in
                    guard let status = runtimeStore.panelStatus(for: panelID)?.status.kind.rawValue else {
                        return nil
                    }
                    return "\(panelID.uuidString):\(status)"
                }
                .joined(separator: ",")
        } ?? ""
        let workingPanelStatuses = sessionRuntimeStore.map { runtimeStore in
            runtimeStore
                .activePanelIDs(matching: Self.nextUnreadOrWorkingFallbackStatusKinds)
                .sorted { $0.uuidString < $1.uuidString }
                .compactMap { panelID in
                    guard let status = runtimeStore.panelStatus(for: panelID)?.status.kind.rawValue else {
                        return nil
                    }
                    return "\(panelID.uuidString):\(status)"
                }
                .joined(separator: ",")
        } ?? ""
        let laterPanelIDs = sessionRuntimeStore.map { runtimeStore in
            runtimeStore
                .activeLaterPanelIDs()
                .sorted { $0.uuidString < $1.uuidString }
                .map(\.uuidString)
                .joined(separator: ",")
        } ?? ""

        var metadata: [String: String] = [
            "resolution": resolution,
            "window_id": selection.windowID.uuidString,
            "workspace_id": selection.workspace.id.uuidString,
            "selected_tab_id": selectedTabID.uuidString,
            "focused_panel_id": selection.workspace.focusedPanelID?.uuidString ?? "none",
            "selected_tab_unread_panel_ids": Self.commaSeparatedUUIDs(selectedTabUnreadPanelIDs),
            "workspace_unread_panel_ids": Self.commaSeparatedUUIDs(workspaceUnreadPanelIDs),
            "attention_panel_statuses": attentionPanelStatuses.isEmpty ? "none" : attentionPanelStatuses,
            "working_panel_statuses": workingPanelStatuses.isEmpty ? "none" : workingPanelStatuses,
            "later_panel_ids": laterPanelIDs.isEmpty ? "none" : laterPanelIDs,
        ]
        if let cycleState = nextActiveCycleState {
            metadata["active_cycle_anchor_window_id"] = cycleState.anchor.windowID.uuidString
            metadata["active_cycle_anchor_workspace_id"] = cycleState.anchor.workspaceID.uuidString
            metadata["active_cycle_anchor_tab_id"] = cycleState.anchor.selectedTabID.uuidString
            metadata["active_cycle_anchor_focused_panel_id"] = cycleState.anchor.focusedPanelID?.uuidString ?? "none"
            metadata["active_cycle_last_returned_index"] = String(cycleState.lastReturnedIndex)
            metadata["active_cycle_entries"] = cycleState.entries.map {
                "\($0.panelID.uuidString):\($0.segment.rawValue)"
            }.joined(separator: ",")
        }
        if let cycleResetReason {
            metadata["active_cycle_reset_reason"] = cycleResetReason
        }

        if let target {
            metadata["target_window_id"] = target.windowID.uuidString
            metadata["target_workspace_id"] = target.workspaceID.uuidString
            metadata["target_tab_id"] = target.tabID.uuidString
            metadata["target_panel_id"] = target.panelID.uuidString
            if let sessionRuntimeStore,
               let targetStatus = sessionRuntimeStore.panelStatus(for: target.panelID)?.status.kind.rawValue {
                metadata["target_status_kind"] = targetStatus
            }
            if let sessionRuntimeStore {
                metadata["target_later_flagged"] = sessionRuntimeStore
                    .activeLaterPanelIDs()
                    .contains(target.panelID) ? "true" : "false"
            }
        }

        ToasttyLog.debug(
            "Resolved next unread or active panel target",
            category: .store,
            metadata: metadata
        )
    }

    private static func commaSeparatedUUIDs<S: Sequence>(_ ids: S) -> String where S.Element == UUID {
        let values = ids.map(\.uuidString).sorted()
        return values.isEmpty ? "none" : values.joined(separator: ",")
    }

    private static func focusedCommandPanel(in workspace: WorkspaceState) -> (panelID: UUID, panelState: PanelState)? {
        if let focusedPanelID = workspace.rightAuxPanel.focusedPanelID,
           let panelState = workspace.rightAuxPanel.panelState(for: focusedPanelID) {
            return (focusedPanelID, panelState)
        }

        guard let focusedPanelID = workspace.focusedPanelID,
              workspace.slotID(containingPanelID: focusedPanelID) != nil,
              let panelState = workspace.panels[focusedPanelID] else {
            return nil
        }
        return (focusedPanelID, panelState)
    }

    private func existingLocalDocumentPanelID(
        in workspace: WorkspaceState,
        normalizedFilePath: String
    ) -> UUID? {
        for tab in workspace.orderedTabs {
            for (panelID, panelState) in tab.panels {
                guard case .web(let webState) = panelState,
                      webState.definition == .localDocument,
                      webState.localDocument?.filePath == normalizedFilePath else {
                    continue
                }
                return panelID
            }
        }
        for tab in workspace.rightAuxPanel.orderedTabs {
            guard case .web(let webState) = tab.panelState,
                  webState.definition == .localDocument,
                  webState.localDocument?.filePath == normalizedFilePath else {
                continue
            }
            return tab.panelID
        }
        return nil
    }

    private static func resolvedLocalDocument(
        _ value: String,
        formatOverride: LocalDocumentFormat? = nil
    ) -> (normalizedFilePath: String, format: LocalDocumentFormat)? {
        guard let trimmed = WebPanelState.normalizedFilePath(value) else {
            return nil
        }

        let url = URL(fileURLWithPath: trimmed).standardizedFileURL.resolvingSymlinksInPath()
        let normalizedFilePath = url.path
        guard normalizedFilePath.isEmpty == false,
              let format = formatOverride ?? LocalDocumentClassifier.format(
                  forFilePath: normalizedFilePath
              ) else {
            return nil
        }

        return (normalizedFilePath, format)
    }

    private static func localDocumentDisplayName(for normalizedFilePath: String) -> String {
        let name = URL(fileURLWithPath: normalizedFilePath).lastPathComponent
        return name.isEmpty ? WebPanelDefinition.localDocument.defaultTitle : name
    }

    @discardableResult
    private func focusPanelTarget(
        _ target: PanelNavigationTarget,
        flashPanelOnSuccess: Bool = false
    ) -> Bool {
        focusPanel(
            windowID: target.windowID,
            workspaceID: target.workspaceID,
            panelID: target.panelID,
            flashPanelOnSuccess: flashPanelOnSuccess
        )
    }

    @discardableResult
    private func focusPanel(
        windowID: UUID,
        workspaceID: UUID,
        panelID: UUID,
        flashPanelOnSuccess: Bool,
        alwaysActivateWindow: Bool = false,
        intent: NavigationIntent = .user
    ) -> Bool {
        guard let owner = state.workspaceSelection(containingPanelID: panelID),
              owner.windowID == windowID, owner.workspaceID == workspaceID else { return false }
        return performNavigation(intent: intent, recordIf: { $0 }) {
            let previousSelectedWindowID = state.selectedWindowID
            let requiresWorkspaceSelection = state.selectedWorkspaceID(in: windowID) != workspaceID

            if state.selectedWindowID != windowID || requiresWorkspaceSelection {
                guard send(.selectWorkspace(windowID: windowID, workspaceID: workspaceID)) else {
                    return false
                }
            }

            guard send(.focusPanel(workspaceID: workspaceID, panelID: panelID)) else {
                return false
            }

            if let selectedWindowID = state.selectedWindowID,
               alwaysActivateWindow || selectedWindowID != previousSelectedWindowID {
                windowActivationHandler(selectedWindowID)
            }

            if flashPanelOnSuccess {
                requestPanelFlash(
                    windowID: windowID,
                    workspaceID: workspaceID,
                    panelID: panelID
                )
            }

            return true
        }
    }

    private func requestPanelFlash(windowID: UUID, workspaceID: UUID, panelID: UUID) {
        pendingPanelFlashRequest = PendingPanelFlashRequest(
            requestID: UUID(),
            windowID: windowID,
            workspaceID: workspaceID,
            panelID: panelID
        )
    }

    private func windowLaunchSeed(from selection: WindowCommandSelection?) -> WindowLaunchSeed? {
        guard let selection else { return nil }

        let windowFontOverride = state.normalizedTerminalFontOverride(
            state.effectiveTerminalFontPoints(for: selection.windowID)
        )
        let windowMarkdownTextScaleOverride = AppState.normalizedMarkdownTextScaleOverride(
            state.effectiveMarkdownTextScale(for: selection.windowID)
        )

        guard let focusedPanelID = selection.workspace.focusedPanelID,
              case .terminal(let terminalState)? = selection.workspace.panels[focusedPanelID] else {
            guard windowFontOverride != nil || windowMarkdownTextScaleOverride != nil else { return nil }
            return WindowLaunchSeed(
                windowTerminalFontSizePointsOverride: windowFontOverride,
                windowMarkdownTextScaleOverride: windowMarkdownTextScaleOverride
            )
        }

        return WindowLaunchSeed(
            terminalCWD: terminalState.workingDirectorySeed,
            terminalProfileBinding: terminalState.profileBinding ?? state.defaultTerminalProfileBinding,
            windowTerminalFontSizePointsOverride: windowFontOverride,
            windowMarkdownTextScaleOverride: windowMarkdownTextScaleOverride
        )
    }

    private func commandCreateWindowFrame(cascadingFromSourceWindow: Bool) -> CGRectCodable? {
        guard let frame = commandCreateWindowFrameProvider() else { return nil }
        guard cascadingFromSourceWindow else { return frame }
        return Self.cascadeWindowFrame(frame)
    }

    private static func currentCommandCreateWindowFrame() -> CGRectCodable? {
        if let frame = NSApp.mainWindow?.frame {
            return CGRectCodable(frame)
        }
        if let frame = NSApp.keyWindow?.frame {
            return CGRectCodable(frame)
        }
        return nil
    }

    private static func cascadeWindowFrame(_ frame: CGRectCodable) -> CGRectCodable {
        CGRectCodable(
            x: frame.x + newWindowCascadeOffset,
            y: frame.y - newWindowCascadeOffset,
            width: frame.width,
            height: frame.height
        )
    }

    private static func activateWindowInAppKit(id windowID: UUID) {
        guard let window = NSApp.windows.first(where: { $0.identifier?.rawValue == windowID.uuidString }) else {
            return
        }
        window.makeKeyAndOrderFront(nil)
    }

    @discardableResult
    private func requestWorkspaceClose(
        windowID: UUID,
        workspaceID: UUID,
        source: AppActionSource
    ) -> Bool {
        guard let selection = state.workspaceSelection(containingWorkspaceID: workspaceID),
              selection.windowID == windowID else {
            return false
        }
        let request = PendingWorkspaceCloseRequest(
            windowID: windowID,
            workspaceID: workspaceID,
            source: source
        )
        if let pendingCloseWorkspaceRequest {
            return pendingCloseWorkspaceRequest == request
        }
        pendingCloseWorkspaceRequest = request
        return true
    }
}
