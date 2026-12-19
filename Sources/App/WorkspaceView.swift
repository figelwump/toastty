import RemoteProtocol
import AppKit
import ConversationUI
import CoreState
import SwiftUI
import UniformTypeIdentifiers

struct WorkspaceView: View {
    struct UnreadClearCandidate: Equatable {
        let workspaceID: UUID
        let panelIDs: Set<UUID>
    }

    enum WorkspaceTabTrailingAccessory: Equatable {
        case closeButton
        case badge(String)
        case empty
    }

    enum WorkspaceTabFocusIndicatorStyle: Equatable {
        case fullLabel
        case iconOnly
    }

    enum PanelHeaderTrailingAccessory: Equatable {
        case closeButton
        case badge(String)
        case empty
    }

    struct FocusModePresentationState: Equatable {
        let workspaceID: UUID
        let tabID: UUID
        let focusedPanelModeActive: Bool
        let effectiveRootNodeID: UUID?
    }

    struct TransientUnfocusHighlightRequest: Equatable {
        let workspaceID: UUID
        let tabID: UUID
        let rootNodeID: UUID
    }

    struct WorkspaceTabChromeSpec {
        let background: Color
        let text: Color
        let accentColor: Color?
        let borderColor: Color?
    }

    struct WorkspaceTabDragState: Equatable {
        let tabID: UUID
        let sourceIndex: Int
        let startPointerX: CGFloat
        var translationWidth: CGFloat
        var targetIndex: Int
    }

    private struct WorkspaceTabShape: Shape {
        func path(in rect: CGRect) -> Path {
            let radius = min(ToastyTheme.workspaceTabCornerRadius, rect.width / 2, rect.height)
            var path = Path()

            path.move(to: CGPoint(x: rect.minX, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + radius))
            path.addQuadCurve(
                to: CGPoint(x: rect.minX + radius, y: rect.minY),
                control: CGPoint(x: rect.minX, y: rect.minY)
            )
            path.addLine(to: CGPoint(x: rect.maxX - radius, y: rect.minY))
            path.addQuadCurve(
                to: CGPoint(x: rect.maxX, y: rect.minY + radius),
                control: CGPoint(x: rect.maxX, y: rect.minY)
            )
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            path.closeSubpath()

            return path
        }
    }

    let windowID: UUID
    @ObservedObject var store: AppStore
    @ObservedObject var agentCatalogStore: AgentCatalogStore
    @ObservedObject var terminalProfileStore: TerminalProfileStore
    @ObservedObject var terminalRuntimeRegistry: TerminalRuntimeRegistry
    let terminalLiveTitleStore: TerminalLiveTitleStore
    @ObservedObject var webPanelRuntimeRegistry: WebPanelRuntimeRegistry
    @ObservedObject var sessionRuntimeStore: SessionRuntimeStore
    let profileShortcutRegistry: ProfileShortcutRegistry
    let focusedPanelCommandController: FocusedPanelCommandController
    let agentLaunchService: AgentLaunchService
    let openGettingStartedPanel: () -> Void
    let toggleCommandPalette: @MainActor (UUID) -> Void
    let presentCommandPalette: @MainActor (UUID, String?) -> Void
    let terminalRuntimeContext: TerminalWindowRuntimeContext?
    /// A column shows left of the workspace: the sidebar or the
    /// coordinator's dock. Without one, the top bar starts after the
    /// titlebar's buttons.
    let leftColumnVisible: Bool
    var columnResize = LiveColumnResize()
    /// The buttons at the titlebar's left, after the traffic lights.
    var titlebarButtonCount = 3
    /// Runs a click on the top bar's Merge button for a workspace.
    var requestWorkspaceMerge: @MainActor (UUID, WorkspaceMergeMode) -> Void = { _, _ in }
    /// Runs the Merge button menu's Close Without Merging for a workspace.
    var requestWorkspaceClose: @MainActor (UUID) -> Void = { _ in }
    /// Opens a pull request that is not ready to merge, from the button
    /// that replaces Merge. `nil` routes it like any other link.
    var openPullRequestURL: (@MainActor (URL) -> Void)? = nil
    /// The task board, for the top bar's title. Not observed here: the
    /// title's own view observes it, so a task's rename redraws only that.
    var taskBoard: TaskBoardStore = .disabled
    @ObservedObject private var ghosttyHostStyleStore = GhosttyHostStyleStore.shared
    @State private var seenUnreadClearTask: Task<Void, Never>?
    @State private var appIsActive = NSApplication.shared.isActive
    @State private var hoveredTabID: UUID?
    @State private var hoveredTabCloseButtonID: UUID?
    @State private var renamingTabID: UUID?
    @State private var activeTabDrag: WorkspaceTabDragState?
    @State private var measuredWorkspaceTabFramesByID: [UUID: CGRect] = [:]
    @State private var renameDraftTitle = ""
    @State private var pendingWorkspaceTabClose: PendingWorkspaceTabClose?
    @State private var flashingPanelID: UUID?
    @State private var flashingPanelOverlayOpacity = 0.0
    @State private var activePanelFlashRequestID: UUID?
    @State private var lastHandledPanelFlashRequestID: UUID?
    @State private var panelFlashClearWorkItem: DispatchWorkItem?
    @State private var panelFlashResetWorkItem: DispatchWorkItem?
    @State private var transientUnfocusHighlight: TransientUnfocusHighlightRequest?
    @State private var transientUnfocusHighlightOpacity = 0.0
    @State private var transientUnfocusHighlightFadeWorkItem: DispatchWorkItem?
    @State private var transientUnfocusHighlightResetWorkItem: DispatchWorkItem?
    @StateObject private var splitResizeCoordinator = WorkspaceSplitResizeCoordinator()
    @State private var warmRightPanels = WarmRightPanelHosts()

    static let seenUnreadClearDelayNanoseconds: UInt64 = 300_000_000
    private static let workspaceTitleToTabsSpacing: CGFloat = 18
    private static let workspaceTabsToControlsSpacing: CGFloat = 12
    private static let workspaceTabStripSpacing: CGFloat = -1.5
    private static let workspaceTabAccessorySpacing: CGFloat = 10
    private static let workspaceNewTabButtonSize: CGFloat = 20
    nonisolated static let rightAuxPanelResizeHandleHitWidth: CGFloat = 10
    fileprivate nonisolated static let rightAuxPanelResizeHandleHairlineWidth: CGFloat = 1
    fileprivate nonisolated static let splitDividerResizeHandleHitWidth: CGFloat = 10
    fileprivate nonisolated static let splitDividerResizeHandleHairlineWidth: CGFloat = 1
    fileprivate nonisolated static let boundaryInteractionOverlayZIndex: Double = 10_000
    private nonisolated static let workspaceTabDragActivationDistance: CGFloat = 4

    nonisolated static func mountedContentOpacity(isVisible: Bool) -> Double {
        if isVisible {
            return 1
        }
        // Keep inactive workspace/tab trees visually invisible without letting
        // SwiftUI collapse their AppKit hosts into a hidden state. Background
        // terminal surfaces still need to attach and initialize off-screen.
        return 0.001
    }

    nonisolated static func effectivePrimaryFocusedPanelID(
        focusedPanelID: UUID?,
        rightAuxPanelFocusedPanelID: UUID?,
        rightAuxPanelVisible: Bool
    ) -> UUID? {
        rightAuxPanelVisible && rightAuxPanelFocusedPanelID != nil ? nil : focusedPanelID
    }

    nonisolated static func resolvedWorkspaceTitleWidth(
        preferredWidth: CGFloat,
        availableWidth: CGFloat,
        trailingWidth: CGFloat,
        tabCount: Int,
        titleSpacing: CGFloat = 18,
        trailingSpacing: CGFloat = 12,
        tabSpacing: CGFloat = 0,
        tabAccessoryWidth: CGFloat = 0,
        tabAccessorySpacing: CGFloat = 0,
        titleMaxWidth: CGFloat = 260
    ) -> CGFloat {
        let cappedPreferredWidth = min(preferredWidth, titleMaxWidth)
        guard availableWidth.isFinite else { return cappedPreferredWidth }

        let minimumTabsWidth = workspaceTabMinimumTotalWidth(
            tabCount: tabCount,
            spacing: tabSpacing,
            trailingAccessoryWidth: tabAccessoryWidth,
            trailingAccessorySpacing: tabAccessorySpacing
        )

        guard minimumTabsWidth > 0 else {
            return max(0, min(cappedPreferredWidth, availableWidth - trailingWidth - trailingSpacing))
        }
        let availableTitleWidth = availableWidth - trailingWidth - titleSpacing - trailingSpacing - minimumTabsWidth
        return max(0, min(cappedPreferredWidth, availableTitleWidth))
    }

    nonisolated static func workspaceHeaderTitleOriginY(
        boundsHeight: CGFloat,
        titleHeight: CGFloat
    ) -> CGFloat {
        let resolvedTitleHeight = min(boundsHeight, titleHeight)
        let hiddenSidebarOriginY = ToastyTheme.hiddenSidebarTitleCenterY - (resolvedTitleHeight / 2)
        return min(max(0, hiddenSidebarOriginY), max(0, boundsHeight - resolvedTitleHeight))
    }

    nonisolated static func workspaceUnreadSummaryText(unreadPanelCount: Int) -> String? {
        guard unreadPanelCount > 0 else { return nil }
        return unreadPanelCount == 1 ? "1 unread" : "\(unreadPanelCount) unreads"
    }

    nonisolated static func workspaceRunningSummaryText(agentSummary: WorkspaceAgentSummary) -> String? {
        guard agentSummary.hasRunning else { return nil }
        return "\(agentSummary.active)/\(agentSummary.running) running"
    }

    nonisolated static func workspaceHeaderTitleColumnPreferredWidth(
        titleWidth: CGFloat,
        unreadSummaryWidth: CGFloat
    ) -> CGFloat {
        max(titleWidth, unreadSummaryWidth)
    }

    nonisolated static func workspaceHeaderUnreadSummaryOriginY(
        titleOriginY: CGFloat,
        titleHeight: CGFloat,
        spacing: CGFloat
    ) -> CGFloat {
        titleOriginY + titleHeight + spacing
    }

    /// Unread panels in the displayed workspace that count as seen: the focused
    /// split panel, and any scratchpad on screen whether or not it has focus.
    nonisolated static func seenUnreadPanelIDs(in workspace: WorkspaceState) -> Set<UUID> {
        workspace.unreadPanelIDs.filter { panelID in
            if panelID == workspace.focusedPanelID {
                // A maximized right panel hides the focused split.
                return workspace.rightAuxPanelMaximized == false
            }
            guard case .web(let webState)? = workspace.panelState(for: panelID),
                  webState.definition == .scratchpad else {
                return false
            }
            return workspace.panelIsDisplayedInSelectedTab(panelID)
        }
    }

    nonisolated static func unreadClearCandidate(
        workspace: WorkspaceState?,
        appIsActive: Bool
    ) -> UnreadClearCandidate? {
        guard appIsActive, let workspace else {
            return nil
        }
        let panelIDs = seenUnreadPanelIDs(in: workspace)
        guard panelIDs.isEmpty == false else {
            return nil
        }
        return UnreadClearCandidate(workspaceID: workspace.id, panelIDs: panelIDs)
    }

    /// Panels from `candidate` that are still unread and still seen after the clear delay.
    nonisolated static func unreadPanelIDsToClear(
        currentWorkspace: WorkspaceState?,
        candidate: UnreadClearCandidate,
        appIsActive: Bool
    ) -> Set<UUID> {
        guard appIsActive,
              let currentWorkspace,
              currentWorkspace.id == candidate.workspaceID else {
            return []
        }
        return candidate.panelIDs.intersection(seenUnreadPanelIDs(in: currentWorkspace))
    }

    private static let panelFlashPeakDuration: Double = 0.18
    private static let panelFlashSettleDuration: Double = 0.28
    private static let transientUnfocusHighlightHoldDuration: Double = 1.0
    private static let transientUnfocusHighlightFadeDuration: Double = 0.3
    // Once tabs compress near their minimum width, keep the focus badge
    // single-line by switching to the icon-only variant.
    nonisolated private static let workspaceTabCompactFocusIndicatorThreshold: CGFloat = 120

    nonisolated static func workspaceTabTrailingAccessory(
        index: Int,
        isHovered: Bool,
        showsCloseAffordance: Bool
    ) -> WorkspaceTabTrailingAccessory {
        if isHovered && showsCloseAffordance {
            return .closeButton
        }

        guard let shortcutLabel = DisplayShortcutConfig.workspaceTabSelectionShortcutLabel(for: index + 1) else {
            return .empty
        }
        return .badge(shortcutLabel)
    }

    nonisolated static func workspaceTabManagementAffordancesEnabled(tabCount: Int) -> Bool {
        tabCount > 0
    }

    nonisolated static func workspaceTabInstallsContextMenu(tabCount: Int) -> Bool {
        tabCount > 0
    }

    nonisolated static func workspaceTabFocusIndicatorStyle(tabWidth: CGFloat) -> WorkspaceTabFocusIndicatorStyle {
        guard tabWidth.isFinite, tabWidth > 0 else { return .fullLabel }
        return tabWidth <= Self.workspaceTabCompactFocusIndicatorThreshold ? .iconOnly : .fullLabel
    }

    nonisolated static func workspaceTabSessionIndicatorState(
        tab: WorkspaceTabState,
        hasUnread: Bool,
        panelSessionStatusesByPanelID: [UUID: WorkspaceSessionStatus]
    ) -> SessionStatusIndicatorState {
        guard hasUnread == false else {
            return .hidden
        }

        let hasWorkingAgent = tab.allPanelIDs.contains { panelID in
            guard let sessionStatus = panelSessionStatusesByPanelID[panelID] else {
                return false
            }

            return sessionStatus.isActive &&
                sessionStatus.agent != .processWatch &&
                sessionStatus.status.kind == .working
        }

        return hasWorkingAgent ? .spinner : .hidden
    }

    nonisolated static func workspaceTabReorderTargetIndex(
        orderedTabIDs: [UUID],
        measuredFramesByID: [UUID: CGRect],
        draggedTabID: UUID,
        pointerX: CGFloat
    ) -> Int? {
        guard pointerX.isFinite else { return nil }

        let measuredFrames = orderedTabIDs.compactMap { tabID -> CGRect? in
            guard tabID != draggedTabID else { return nil }
            return measuredFramesByID[tabID]
        }
        guard measuredFrames.count == max(orderedTabIDs.count - 1, 0) else { return nil }
        guard measuredFrames.isEmpty == false else { return 0 }

        for (index, frame) in measuredFrames.enumerated() {
            if pointerX < frame.midX {
                return index
            }
        }
        return measuredFrames.count
    }

    nonisolated static func workspaceTabInsertionIndicatorX(
        orderedTabIDs: [UUID],
        measuredFramesByID: [UUID: CGRect],
        draggedTabID: UUID,
        targetIndex: Int
    ) -> CGFloat? {
        let measuredFrames = orderedTabIDs.compactMap { tabID -> CGRect? in
            guard tabID != draggedTabID else { return nil }
            return measuredFramesByID[tabID]
        }
        guard measuredFrames.count == max(orderedTabIDs.count - 1, 0) else { return nil }
        guard measuredFrames.isEmpty == false else { return nil }
        guard targetIndex >= 0, targetIndex <= measuredFrames.count else { return nil }

        if targetIndex == 0 {
            return measuredFrames[0].minX
        }
        if targetIndex == measuredFrames.count {
            return measuredFrames[measuredFrames.count - 1].maxX
        }
        return measuredFrames[targetIndex].minX
    }

    nonisolated static func panelHeaderTrailingAccessory(
        shortcutLabel: String?,
        isHovered: Bool
    ) -> PanelHeaderTrailingAccessory {
        if isHovered {
            return .closeButton
        }

        guard let shortcutLabel else {
            return .empty
        }
        return .badge(shortcutLabel)
    }

    nonisolated static func browserTitleIconPanelID(for tab: WorkspaceTabState) -> UUID? {
        guard tab.customTitle == nil,
              let panelID = tab.resolvedFocusedPanelID,
              case .web(let webState)? = tab.panels[panelID],
              webState.definition == .browser else {
            return nil
        }

        return panelID
    }

    nonisolated static func terminalTitleSourcePanelID(for tab: WorkspaceTabState) -> UUID? {
        TerminalDisplayTitleResolver.terminalTitleSourcePanelID(for: tab)
    }

    nonisolated static func workspaceTabMinimumTotalWidth(
        tabCount: Int,
        spacing: CGFloat = 0,
        trailingAccessoryWidth: CGFloat = 0,
        trailingAccessorySpacing: CGFloat = 0
    ) -> CGFloat {
        workspaceTabTotalWidth(
            tabCount: tabCount,
            tabWidth: ToastyTheme.workspaceTabMinimumWidth,
            spacing: spacing
        ) + workspaceTabTrailingAccessoryTotalWidth(
            tabCount: tabCount,
            accessoryWidth: trailingAccessoryWidth,
            accessorySpacing: trailingAccessorySpacing
        )
    }

    nonisolated static func workspaceTabIdealTotalWidth(
        tabCount: Int,
        spacing: CGFloat = 0,
        trailingAccessoryWidth: CGFloat = 0,
        trailingAccessorySpacing: CGFloat = 0
    ) -> CGFloat {
        workspaceTabTotalWidth(
            tabCount: tabCount,
            tabWidth: ToastyTheme.workspaceTabWidth,
            spacing: spacing
        ) + workspaceTabTrailingAccessoryTotalWidth(
            tabCount: tabCount,
            accessoryWidth: trailingAccessoryWidth,
            accessorySpacing: trailingAccessorySpacing
        )
    }

    nonisolated static func resolvedWorkspaceTabWidth(
        availableWidth: CGFloat,
        tabCount: Int,
        spacing: CGFloat = 0,
        trailingAccessoryWidth: CGFloat = 0,
        trailingAccessorySpacing: CGFloat = 0
    ) -> CGFloat {
        guard tabCount > 0 else { return ToastyTheme.workspaceTabWidth }

        let spacingWidth = CGFloat(max(tabCount - 1, 0)) * spacing
        let accessoryWidth = workspaceTabTrailingAccessoryTotalWidth(
            tabCount: tabCount,
            accessoryWidth: trailingAccessoryWidth,
            accessorySpacing: trailingAccessorySpacing
        )
        let availableTabWidth = max(0, availableWidth - spacingWidth - accessoryWidth)
        let fittedWidth = floor(availableTabWidth / CGFloat(tabCount))
        return min(
            ToastyTheme.workspaceTabWidth,
            max(ToastyTheme.workspaceTabMinimumWidth, fittedWidth)
        )
    }

    nonisolated static func resolvedWorkspaceTabStripWidth(
        availableWidth: CGFloat,
        tabCount: Int,
        spacing: CGFloat = 0,
        trailingAccessoryWidth: CGFloat = 0,
        trailingAccessorySpacing: CGFloat = 0
    ) -> CGFloat {
        let idealWidth = workspaceTabIdealTotalWidth(
            tabCount: tabCount,
            spacing: spacing,
            trailingAccessoryWidth: trailingAccessoryWidth,
            trailingAccessorySpacing: trailingAccessorySpacing
        )
        guard availableWidth.isFinite else { return idealWidth }

        let minimumWidth = workspaceTabMinimumTotalWidth(
            tabCount: tabCount,
            spacing: spacing,
            trailingAccessoryWidth: trailingAccessoryWidth,
            trailingAccessorySpacing: trailingAccessorySpacing
        )
        return min(max(availableWidth, minimumWidth), idealWidth)
    }

    nonisolated private static func workspaceTabTotalWidth(
        tabCount: Int,
        tabWidth: CGFloat,
        spacing: CGFloat
    ) -> CGFloat {
        guard tabCount > 0 else { return 0 }
        return CGFloat(tabCount) * tabWidth + CGFloat(max(tabCount - 1, 0)) * spacing
    }

    nonisolated private static func workspaceTabTrailingAccessoryTotalWidth(
        tabCount: Int,
        accessoryWidth: CGFloat,
        accessorySpacing: CGFloat
    ) -> CGFloat {
        guard accessoryWidth > 0 else { return 0 }
        guard tabCount > 0 else { return accessoryWidth }
        return accessorySpacing + accessoryWidth
    }

    nonisolated static func workspaceTabChromeSpec(
        isSelected: Bool,
        isHovered: Bool,
        isRenaming: Bool,
        appIsActive: Bool
    ) -> WorkspaceTabChromeSpec {
        if isRenaming {
            if isSelected {
                return WorkspaceTabChromeSpec(
                    background: ToastyTheme.workspaceTabSelectedBackground,
                    text: ToastyTheme.primaryText,
                    accentColor: ToastyTheme.workspaceTabSelectedAccentColor(appIsActive: appIsActive),
                    borderColor: nil
                )
            }

            return WorkspaceTabChromeSpec(
                background: ToastyTheme.workspaceTabHoverBackground,
                text: ToastyTheme.primaryText,
                accentColor: nil,
                borderColor: ToastyTheme.subtleBorder
            )
        }

        if isSelected {
            return WorkspaceTabChromeSpec(
                background: ToastyTheme.workspaceTabSelectedBackground,
                text: ToastyTheme.primaryText,
                accentColor: ToastyTheme.workspaceTabSelectedAccentColor(appIsActive: appIsActive),
                borderColor: nil
            )
        }

        if isHovered {
            return WorkspaceTabChromeSpec(
                background: ToastyTheme.workspaceTabHoverBackground,
                text: ToastyTheme.workspaceTabHoverText,
                accentColor: nil,
                borderColor: ToastyTheme.subtleBorder
            )
        }

        return WorkspaceTabChromeSpec(
            // Keep unselected tabs visually matching the chrome while still
            // painting opaque pixels so overlapped borders can be occluded.
            background: ToastyTheme.chromeBackground,
            text: ToastyTheme.workspaceTabUnselectedText,
            accentColor: nil,
            borderColor: ToastyTheme.subtleBorder
        )
    }

    private var agentTopBarModel: WorkspaceAgentTopBarModel {
        WorkspaceAgentTopBarModel(
            catalog: agentCatalogStore.catalog,
            profileShortcutRegistry: profileShortcutRegistry
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            topBar

            if let window = store.window(id: windowID) {
                GeometryReader { _ in
                    workspaceStack(for: window)
                }
            } else {
                EmptyStateView(onCreateWorkspace: createWorkspaceAction)
            }
        }
        .background(ToastyTheme.surfaceBackground)
        .alert(
            "Close this tab?",
            isPresented: pendingWorkspaceTabCloseBinding,
            presenting: pendingWorkspaceTabClose
        ) { closeTarget in
            if closeTarget.assessment.allowsDestructiveConfirmation {
                Button("Cancel", role: .cancel) {
                    pendingWorkspaceTabClose = nil
                }
                .keyboardShortcut(.cancelAction)
                Button("Close Tab") {
                    confirmWorkspaceTabClose(closeTarget)
                }
                .keyboardShortcut(.defaultAction)
            } else {
                Button("OK") {
                    pendingWorkspaceTabClose = nil
                }
                .keyboardShortcut(.defaultAction)
            }
        } message: { closeTarget in
            Text(closeTarget.assessment.confirmationMessage)
        }
        .onAppear {
            appIsActive = NSApplication.shared.isActive
            scheduleSeenUnreadPanelClearIfNeeded()
            handlePendingPanelFlashRequest()
            handlePendingBrowserLocationFocusRequest()
        }
        .onChange(of: selectedWorkspaceUnreadSignature) { _, _ in
            scheduleSeenUnreadPanelClearIfNeeded()
        }
        .onChange(of: isCovered) { _, _ in
            scheduleSeenUnreadPanelClearIfNeeded()
        }
        .onChange(of: store.state.workspacesByID) { _, _ in
            pruneTransientTabRenameState()
            pruneTransientTabDragState()
            prunePendingWorkspaceTabCloseState()
            pruneTransientPanelFlashState()
            pruneTransientUnfocusHighlightState()
        }
        .onChange(of: selectedWorkspaceTabSignature) { previous, current in
            handleSelectedWorkspaceTabChange(from: previous, to: current)
        }
        .onChange(of: presentedRightPanelHost, initial: true) { _, host in
            if let host { warmRightPanels.visit(host) }
        }
        .onChange(of: store.pendingRenameWorkspaceTabRequest) { _, _ in
            consumePendingWorkspaceTabRenameRequestIfNeeded()
        }
        .onChange(of: store.pendingCloseWorkspaceTabRequest) { _, _ in
            consumePendingWorkspaceTabCloseRequestIfNeeded()
        }
        .onChange(of: store.pendingPanelFlashRequest) { _, _ in
            handlePendingPanelFlashRequest()
        }
        .onChange(of: store.pendingBrowserLocationFocusRequest) { _, _ in
            handlePendingBrowserLocationFocusRequest()
        }
        .onChange(of: selectedWorkspaceFocusModePresentationState) { oldValue, newValue in
            handleFocusModePresentationChange(from: oldValue, to: newValue)
        }
        .onChange(of: selectedWorkspace?.id) { _, _ in
            pruneTransientTabRenameState()
            pruneTransientTabDragState()
            prunePendingWorkspaceTabCloseState()
            pruneTransientPanelFlashState()
            pruneTransientUnfocusHighlightState()
            splitResizeCoordinator.clearHover()
            handlePendingBrowserLocationFocusRequest()
        }
        .onChange(of: selectedWorkspace?.focusedPanelID) { _, _ in
            handlePendingBrowserLocationFocusRequest()
        }
        .onChange(of: selectedWorkspace?.rightAuxPanel.focusedPanelID) { _, _ in
            handlePendingBrowserLocationFocusRequest()
        }
        .onDisappear {
            cancelWorkspaceTabDrag()
            cancelSeenUnreadClearTask()
            panelFlashClearWorkItem?.cancel()
            panelFlashResetWorkItem?.cancel()
            panelFlashClearWorkItem = nil
            panelFlashResetWorkItem = nil
            clearTransientUnfocusHighlight()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            appIsActive = true
            splitResizeCoordinator.clearHover()
            scheduleSeenUnreadPanelClearIfNeeded()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            appIsActive = false
            cancelWorkspaceTabDrag()
            cancelSeenUnreadClearTask()
            hoveredTabID = nil
            hoveredTabCloseButtonID = nil
            splitResizeCoordinator.clearHover()
        }
    }

    private var topBar: some View {
        ZStack(alignment: .bottomLeading) {
            Rectangle()
                .fill(ToastyTheme.hairline)
                .frame(height: 1)

            Group {
                if let workspace = selectedWorkspace {
                    WorkspaceHeaderLayout(
                        tabCount: workspace.tabIDs.count,
                        titleSpacing: Self.workspaceTitleToTabsSpacing,
                        trailingSpacing: Self.workspaceTabsToControlsSpacing,
                        tabSpacing: Self.workspaceTabStripSpacing,
                        tabAccessoryWidth: Self.workspaceNewTabButtonSize,
                        tabAccessorySpacing: Self.workspaceTabAccessorySpacing
                    ) {
                        workspaceTitleLabel
                        workspaceHeaderSubtitleLabel(for: workspace)
                        workspaceHeaderTabStrip(for: workspace)
                        topBarTrailingControls
                            .fixedSize(horizontal: true, vertical: true)
                    }
                } else {
                    HStack(alignment: .center, spacing: Self.workspaceTabsToControlsSpacing) {
                        workspaceTitleLabel
                        Spacer(minLength: 0)
                        topBarTrailingControls
                            .fixedSize(horizontal: true, vertical: true)
                    }
                }
            }
            .padding(
                .leading,
                leftColumnVisible ? 12 : ToastyTheme.topBarLeadingPadding(titlebarButtonCount: titlebarButtonCount)
            )
            .padding(.trailing, 12)
            .padding(.top, ToastyTheme.topBarContentTopPadding)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
        .frame(height: ToastyTheme.topBarHeight)
        .background(ToastyTheme.chromeBackground)
        .accessibilityIdentifier("topbar.container")
    }

    private var workspaceTitleLabel: some View {
        WorkspaceHeaderTitleText(
            workspace: selectedWorkspace,
            taskBoard: taskBoard,
            sessionRuntimeStore: sessionRuntimeStore,
            windowWorkspaceIDs: store.window(id: windowID)?.workspaceIDs ?? [],
            openTask: { taskID in
                taskBoard.openTask(
                    taskID: taskID,
                    from: windowID,
                    store: store,
                    sessionRuntimeStore: sessionRuntimeStore,
                    source: .ui("topbar_task_family")
                )
            },
            showTaskInTasksView: { taskID in
                taskBoard.showTasksView(
                    windowID: windowID,
                    selecting: .task(taskID),
                    store: store,
                    source: .ui("topbar_task_family")
                )
            }
        )
    }

    /// The top bar's title, as the workspace's sidebar row shows it. A task
    /// space shows its task's title, not the workspace's name, which is the
    /// task's branch-like slug; so does a task space whose project closed,
    /// which the sidebar still lists by its task. Another subspace shows its
    /// agent session's name, as its row does. A top-level workspace shows
    /// its name.
    static func workspaceHeaderTitle(
        for workspace: WorkspaceState,
        taskBoard: TaskBoardStore,
        registry: SessionRegistry
    ) -> String {
        guard workspace.parentWorkspaceID != nil || workspace.taskID != nil,
              let coordinator = taskBoard.coordinator else { return workspace.title }
        // Read the record and sessions directly: a board item depends on the
        // whole app state, so building one would rebuild the board on every
        // layout change.
        let record = workspace.taskID.flatMap(coordinator.records.record(id:))
        return TaskBoard.title(record: record, taskSpace: workspace, registry: registry)
    }

    @ViewBuilder
    private func workspaceHeaderSubtitleLabel(for workspace: WorkspaceState) -> some View {
        if workspace.isCoordinator, let controller = sessionRuntimeStore.taskCoordinator?.coordinatorController {
            WorkspaceHeaderCoordinatorControl(controller: controller, sessionRuntimeStore: sessionRuntimeStore) {
                workspaceHeaderSummaryLabel(for: workspace)
            }
        } else {
            workspaceHeaderSummaryLabel(for: workspace)
        }
    }

    /// The slot under the title. Its merge control and task controls read
    /// the task board and the task records, which this view does not
    /// observe, so the slot observes the board itself, as the sidebar and
    /// the Tasks view do. Only the slot draws again on a board change.
    private func workspaceHeaderSummaryLabel(for workspace: WorkspaceState) -> some View {
        WorkspaceHeaderBoardObserver(board: taskBoard) {
            workspaceHeaderSummaryContent(for: workspace)
        }
    }

    @ViewBuilder
    private func workspaceHeaderSummaryContent(for workspace: WorkspaceState) -> some View {
        let unreadText = Self.workspaceUnreadSummaryText(unreadPanelCount: workspace.unreadPanelCount)

        // Tasks with a pull request keep their merge controls. Tasks without
        // one offer completion only while their derived stage is ready.
        if store.isWorkspaceMergeEnabled || sessionRuntimeStore.isTaskSpaceWithRecord(workspaceID: workspace.id),
           sessionRuntimeStore.workspaceAllowsPullRequestActions(workspace),
           let mergePresentation = WorkspaceMergePresentation.make(
            workspace: workspace,
            request: sessionRuntimeStore.workspaceMergeRequests[workspace.id],
            mode: store.workspaceMergeMode,
            isCheckingMerge: sessionRuntimeStore.isCheckingTaskMerge(workspaceID: workspace.id),
            isTaskMerged: sessionRuntimeStore.isTaskMerged(workspaceID: workspace.id)
        ) {
            // A pull request subspace gives the whole slot to its merge
            // control; the sidebar and tab dots still show unreads.
            if let cache = sessionRuntimeStore.pullRequestStateCache,
               let link = WorkspaceMergePresentation.pullRequestLink(in: workspace) {
                PullRequestStateReader(cache: cache, link: link) { pullRequestState in
                    workspaceHeaderMergeControl(
                        for: workspace,
                        presentation: WorkspaceMergePresentation.make(
                            workspace: workspace,
                            request: sessionRuntimeStore.workspaceMergeRequests[workspace.id],
                            mode: store.workspaceMergeMode,
                            isCheckingMerge: sessionRuntimeStore.isCheckingTaskMerge(workspaceID: workspace.id),
                            isTaskMerged: sessionRuntimeStore.isTaskMerged(workspaceID: workspace.id),
                            pullRequestState: pullRequestState
                        ) ?? mergePresentation
                    )
                }
            } else {
                workspaceHeaderMergeControl(for: workspace, presentation: mergePresentation)
            }
        } else if workspace.parentWorkspaceID != nil,
                  let taskID = workspace.taskID,
                  let coordinator = sessionRuntimeStore.taskCoordinator,
                  coordinator.records.record(id: taskID) != nil {
            if let board = coordinator.board {
                WorkspaceHeaderTaskControl(
                    board: board,
                    coordinator: coordinator,
                    taskID: taskID
                )
            } else {
                WorkspaceHeaderArchiveControl {
                    TaskActions.archive(taskID: taskID, coordinator: coordinator)
                }
            }
        } else if let unreadText {
            // Unreads take priority over the running count in the top bar; show
            // one summary, never both, so the title column never overflows.
            WorkspaceHeaderSubtitleText(text: unreadText)
                .accessibilityIdentifier(Self.workspaceHeaderSubtitleAccessibilityIdentifier(unreadText: unreadText))
        } else {
            let agentSummary = WorkspaceAgentSummary.make(
                from: sessionRuntimeStore.workspaceStatuses(for: workspace.id),
                workspaceID: workspace.id
            )
            if let runningText = Self.workspaceRunningSummaryText(agentSummary: agentSummary) {
                WorkspaceHeaderSubtitleText(text: runningText)
                    .accessibilityIdentifier(Self.workspaceHeaderSubtitleAccessibilityIdentifier(unreadText: nil))
            } else {
                // Preserve the explicit subtitle layout slot without changing
                // width or height when there is nothing to show.
                Color.clear
                    .frame(width: 0, height: 0)
                    .accessibilityHidden(true)
            }
        }
    }

    private func workspaceHeaderMergeControl(
        for workspace: WorkspaceState,
        presentation mergePresentation: WorkspaceMergePresentation
    ) -> some View {
        WorkspaceHeaderMergeControl(
            presentation: mergePresentation,
            pullRequestName: WorkspaceMergePresentation.pullRequestLink(in: workspace)?.displayName
                ?? mergePresentation.pullRequest,
            merge: { requestWorkspaceMerge(workspace.id, store.workspaceMergeMode) },
            mergeInMode: { requestWorkspaceMerge(workspace.id, $0) },
            openPullRequest: { openWorkspacePullRequest(workspace) },
            setMode: { store.setWorkspaceMergeMode($0) },
            retryCleanup: {
                TaskActions.retryCleanup(workspaceID: workspace.id, sessionRuntimeStore: sessionRuntimeStore)
            },
            cancelCleanup: {
                sessionRuntimeStore.workspaceMergeCoordinator?.cancelCleanup(workspaceID: workspace.id)
            },
            closeWithoutMerging: { requestWorkspaceClose(workspace.id) },
            isTask: sessionRuntimeStore.isTaskSpaceWithRecord(workspaceID: workspace.id),
            mergeWithoutChecks: {
                TaskActions.mergeWithoutChecks(workspaceID: workspace.id, store: store, sessionRuntimeStore: sessionRuntimeStore)
            },
            archiveTask: {
                guard let coordinator = sessionRuntimeStore.taskCoordinator,
                      let taskID = store.state.workspacesByID[workspace.id]?.taskID else { return }
                TaskActions.archive(taskID: taskID, coordinator: coordinator)
            },
            cleanupHeldUntil: {
                if case .holdingCleanup(let until)? = sessionRuntimeStore.workspaceMergeRequests[workspace.id]?.phase {
                    return until
                }
                return nil
            }(),
            closeHeldTaskSpace: {
                guard let coordinator = sessionRuntimeStore.taskCoordinator,
                      let taskID = store.state.workspacesByID[workspace.id]?.taskID else { return }
                TaskActions.runFromMenu(
                    .action(.closeTaskSpace, taskID: taskID),
                    coordinator: coordinator,
                    openTaskSpace: { _ in }
                )
            }
        )
    }

    private func openWorkspacePullRequest(_ workspace: WorkspaceState) {
        guard let link = WorkspaceMergePresentation.pullRequestLink(in: workspace),
              let url = URL(string: link.url) else { return }
        if let openPullRequestURL {
            openPullRequestURL(url)
        } else {
            _ = AppURLRouter.open(url, preferredWindowID: windowID, appStore: store)
        }
    }

    nonisolated static func workspaceHeaderSubtitleAccessibilityIdentifier(unreadText: String?) -> String {
        unreadText == nil ? "topbar.workspace.summary" : "topbar.workspace.unreads"
    }

    private var topBarTrailingControls: some View {
        HStack(spacing: 0) {
            if agentTopBarModel.showsAddAgentsButton {
                topBarFlashTextButton(title: WorkspaceAgentTopBarModel.addAgentsTitle) {
                    openGettingStartedPanel()
                }
                .accessibilityIdentifier("topbar.agent.add")
            } else {
                ForEach(agentTopBarModel.actions) { action in
                    topBarFlashTextButton(title: action.title) {
                        launchAgent(profileID: action.profileID)
                    }
                    .disabled(canLaunchAgent(profileID: action.profileID) == false)
                    .help(action.helpText)
                    .accessibilityIdentifier("topbar.agent.\(action.profileID)")
                }
            }

            topBarFlashButton(icon: { highlighted in
                CommandPaletteIconView(color: highlighted ? ToastyTheme.accent : ToastyTheme.inactiveText)
            }) {
                toggleCommandPalette(windowID)
            }
            .help(ToasttyKeyboardShortcuts.commandPalette.helpText("Open Command Palette"))
            .accessibilityLabel("Open Command Palette")
            .accessibilityIdentifier("topbar.command-palette")

            focusedPanelToggle(identifier: "topbar.toggle.focused-panel")

            topBarFlashButton(icon: { highlighted in
                SplitHorizontalIconView(color: highlighted ? ToastyTheme.accent : ToastyTheme.inactiveText)
            }) {
                split(orientation: .horizontal)
            }
            .disabled(isFocusedPanelModeActive)
            .help(ToasttyKeyboardShortcuts.splitHorizontal.helpText("Split Horizontally"))
            .accessibilityIdentifier("workspace.split.horizontal")

            topBarFlashButton(icon: { highlighted in
                SplitVerticalIconView(color: highlighted ? ToastyTheme.accent : ToastyTheme.inactiveText)
            }) {
                split(orientation: .vertical)
            }
            .disabled(isFocusedPanelModeActive)
            .help(ToasttyKeyboardShortcuts.splitVertical.helpText("Split Vertically"))
            .accessibilityIdentifier("workspace.split.vertical")

            rightPanelToggle(identifier: "topbar.toggle.right-panel")
        }
    }

    private func workspaceHeaderTabStrip(for workspace: WorkspaceState) -> some View {
        let allowsManagementAffordances = Self.workspaceTabManagementAffordancesEnabled(tabCount: workspace.tabIDs.count)
        let installsContextMenu = Self.workspaceTabInstallsContextMenu(tabCount: workspace.tabIDs.count)
        let insertionIndicatorX = activeTabDrag.flatMap { dragState -> CGFloat? in
            guard dragState.targetIndex != dragState.sourceIndex else { return nil }
            return Self.workspaceTabInsertionIndicatorX(
                orderedTabIDs: workspace.tabIDs,
                measuredFramesByID: measuredWorkspaceTabFramesByID,
                draggedTabID: dragState.tabID,
                targetIndex: dragState.targetIndex
            )
        }

        return WorkspaceTabStripLayout(
            spacing: Self.workspaceTabStripSpacing,
            accessorySpacing: Self.workspaceTabAccessorySpacing
        ) {
            ForEach(Array(workspace.orderedTabs.enumerated()), id: \.element.id) { index, tab in
                let isSelected = workspace.resolvedSelectedTabID == tab.id
                let isDragged = activeTabDrag?.tabID == tab.id
                NonWindowDraggableRegion {
                    workspaceTabRow(
                        workspaceID: workspace.id,
                        orderedTabIDs: workspace.tabIDs,
                        tab: tab,
                        index: index,
                        isSelected: isSelected,
                        allowsManagementAffordances: allowsManagementAffordances,
                        installsContextMenu: installsContextMenu
                    )
                }
                .background(workspaceTabFrameMeasurement(tabID: tab.id))
                .zIndex(
                    isDragged
                        ? Double(workspace.orderedTabs.count + 1)
                        : isSelected ? Double(workspace.orderedTabs.count) : Double(index)
                )
            }

            newTabButton
        }
        .frame(height: ToastyTheme.topBarHeight, alignment: .bottom)
        .coordinateSpace(name: WorkspaceTabStripCoordinateSpace.name)
        .onPreferenceChange(WorkspaceTabFramePreferenceKey.self) { measuredWorkspaceTabFramesByID = $0 }
        .overlay(alignment: .bottomLeading) {
            if let insertionIndicatorX {
                RoundedRectangle(cornerRadius: 1)
                    .fill(ToastyTheme.accent)
                    .frame(width: 2, height: ToastyTheme.workspaceTabHeight - 4)
                    .offset(x: insertionIndicatorX - 1, y: -2)
                    .allowsHitTesting(false)
            }
        }
        .clipped()
        .animation(.easeInOut(duration: 0.18), value: workspace.orderedTabs.map(\.id))
        .accessibilityIdentifier("workspace.tabs.container")
        .frame(maxHeight: .infinity, alignment: .bottom)
    }

    private var newTabButton: some View {
        Button(action: createTabInSelectedWorkspace) {
            Image(systemName: "plus")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(ToastyTheme.inactiveText)
                .frame(width: Self.workspaceNewTabButtonSize, height: Self.workspaceNewTabButtonSize)
                .background(ToastyTheme.elevatedBackground, in: RoundedRectangle(cornerRadius: 5))
                .overlay(
                    RoundedRectangle(cornerRadius: 5)
                        .stroke(ToastyTheme.subtleBorder, lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .disabled(selectedWorkspace == nil)
        .help(ToasttyKeyboardShortcuts.newTab.helpText("New Tab"))
        .accessibilityIdentifier("workspace.tabs.new")
    }

    private func rightPanelToggle(identifier: String) -> some View {
        let isVisible = selectedWorkspace?.rightAuxPanel.isVisible == true

        return styledTopBarButton(active: isVisible) {
            guard let workspaceID = selectedWorkspace?.id else { return }
            _ = store.sendNavigation(.toggleRightAuxPanel(workspaceID: workspaceID))
        } label: {
            Image(systemName: "sidebar.right")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(isVisible ? ToastyTheme.accent : ToastyTheme.inactiveText)
                .frame(width: 16, height: 16)
        }
        .disabled(selectedWorkspace == nil)
        .help(
            ToasttyKeyboardShortcuts.toggleRightPanel.helpText(
                ToasttyBuiltInCommand.toggleRightPanelTitle(rightPanelVisible: isVisible)
            )
        )
        .accessibilityLabel(ToasttyBuiltInCommand.toggleRightPanelTitle(rightPanelVisible: isVisible))
        .accessibilityIdentifier(identifier)
    }

    private func split(orientation: SplitOrientation) {
        guard let workspaceID = selectedWorkspace?.id else { return }
        terminalRuntimeContext?.splitFocusedSlot(workspaceID: workspaceID, orientation: orientation)
    }

    private func canLaunchAgent(profileID: String) -> Bool {
        agentLaunchService.canLaunchAgent(
            profileID: profileID,
            workspaceID: selectedWorkspace?.id
        )
    }

    private func launchAgent(profileID: String) {
        AgentLaunchUI.launch(
            profileID: profileID,
            workspaceID: selectedWorkspace?.id,
            originWindowID: windowID,
            agentLaunchService: agentLaunchService
        )
    }

    private var createWorkspaceAction: (() -> Void)? {
        guard store.canCreateWorkspaceFromCommand(preferredWindowID: windowID) else { return nil }
        return {
            _ = store.createWorkspaceFromCommand(preferredWindowID: windowID)
        }
    }

    private func createTabInSelectedWorkspace() {
        cancelTabRename()
        _ = store.createWorkspaceTabFromCommand(preferredWindowID: windowID)
    }

    private func workspaceStack(for window: WindowState) -> some View {
        let missingWorkspaceIDs = window.workspaceIDs.filter { store.state.workspacesByID[$0] == nil }
        assert(
            missingWorkspaceIDs.isEmpty,
            "Selected window references workspace(s) missing from state map: \(missingWorkspaceIDs)"
        )

        return ZStack(alignment: .topLeading) {
            ForEach(window.workspaceIDs, id: \.self) { workspaceID in
                if let workspace = store.state.workspacesByID[workspaceID] {
                    let isSelected = store.selectedWorkspaceID(in: windowID) == workspaceID
                    workspaceContent(for: workspace, isSelected: isSelected)
                        // Keep non-selected workspaces mounted so background terminal
                        // surfaces can continue emitting runtime actions (for example
                        // desktop notifications and command-finished updates).
                        .opacity(Self.mountedContentOpacity(isVisible: isSelected))
                        .allowsHitTesting(isSelected)
                        .accessibilityHidden(!isSelected)
                        .zIndex(isSelected ? 1 : 0)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    static func effectiveRightAuxPanelWidth(
        for panel: RightAuxPanelState?,
        availableWidth: CGFloat
    ) -> CGFloat {
        let availableWorkspaceWidth = Double(max(availableWidth, 0))
        if let panel {
            return CGFloat(panel.effectiveWidth(for: availableWorkspaceWidth))
        }

        return CGFloat(RightAuxPanelState.defaultWidth(for: availableWorkspaceWidth))
    }

    static func renderedRightAuxPanelWidth(
        for panel: RightAuxPanelState,
        targetWidth: CGFloat,
        focusedPanelModeActive: Bool = false
    ) -> CGFloat {
        panel.isVisible && focusedPanelModeActive == false
            ? targetWidth
            : 0
    }

    static func primaryContentWidth(
        availableWidth: CGFloat,
        rightAuxPanelRenderedWidth: CGFloat
    ) -> CGFloat {
        max(0, availableWidth - rightAuxPanelRenderedWidth)
    }

    static func rightAuxPanelAnimatesVisibilityChanges(
        isWorkspaceSelected: Bool,
        isWorkspaceTabSelected: Bool
    ) -> Bool {
        isWorkspaceSelected && isWorkspaceTabSelected
    }

    static func rightAuxPanelBodyContentMounted(
        isWorkspaceSelected: Bool,
        isWorkspaceTabSelected: Bool,
        rightAuxPanelVisible: Bool,
        focusedPanelModeActive: Bool,
        keepHostWarm: Bool = false
    ) -> Bool {
        rightAuxPanelVisible && !focusedPanelModeActive &&
            ((isWorkspaceSelected && isWorkspaceTabSelected) || keepHostWarm)
    }

    private var presentedRightPanelHost: WarmRightPanelHosts.Host? {
        guard let tab = selectedWorkspace?.selectedTab,
              tab.rightAuxPanel.isVisible, !tab.focusedPanelModeActive else { return nil }
        return rightPanelHost(in: tab)
    }

    private func rightPanelHost(in tab: WorkspaceTabState) -> WarmRightPanelHosts.Host? {
        guard let panel = RightAuxPanelView.mountedContentTab(in: tab.rightAuxPanel) else { return nil }
        return .init(tabID: tab.id, panelID: panel.panelID)
    }

    static func rightAuxPanelResizeHandleVisible(
        isWorkspaceSelected: Bool,
        isWorkspaceTabSelected: Bool,
        rightAuxPanelVisible: Bool,
        focusedPanelModeActive: Bool,
        renderedWidth: CGFloat
    ) -> Bool {
        isWorkspaceSelected &&
            isWorkspaceTabSelected &&
            rightAuxPanelVisible &&
            focusedPanelModeActive == false &&
            renderedWidth > 0
    }

    static func rightAuxPanelResizeHandleFrame(
        primaryContentWidth: CGFloat,
        height: CGFloat
    ) -> CGRect {
        // Keep the hit zone strictly to the left of the right-panel surface so it
        // never overlaps the WKWebView that hosts the right panel content. The
        // WKContentView's tracking area calls NSCursor.set() on every mouse-moved
        // event based on the hovered HTML cursor style, which races with the
        // boundary overlay's resize cursor and produces a flicker. Anchoring the
        // hit zone left-of-divider keeps a single cursor authority active.
        CGRect(
            x: primaryContentWidth - Self.rightAuxPanelResizeHandleHitWidth,
            y: 0,
            width: Self.rightAuxPanelResizeHandleHitWidth,
            height: height
        )
    }

    static func splitDividerResizeHandleFrame(for placement: LayoutDividerPlacement) -> CGRect {
        let hitWidth = Self.splitDividerResizeHandleHitWidth
        switch placement.orientation {
        case .horizontal:
            return CGRect(
                x: CGFloat(placement.frame.midX) - (hitWidth / 2),
                y: CGFloat(placement.parentFrame.minY),
                width: hitWidth,
                height: CGFloat(placement.parentFrame.height)
            )

        case .vertical:
            return CGRect(
                x: CGFloat(placement.parentFrame.minX),
                y: CGFloat(placement.frame.midY) - (hitWidth / 2),
                width: CGFloat(placement.parentFrame.width),
                height: hitWidth
            )
        }
    }

    nonisolated static func splitDividerRatio(
        startRatio: Double,
        translation: CGSize,
        orientation: SplitOrientation,
        adjustedPrimaryDimension: Double
    ) -> Double {
        guard adjustedPrimaryDimension.isFinite,
              adjustedPrimaryDimension > 0 else {
            return LayoutNode.clampedSplitRatio(startRatio)
        }

        let primaryDelta = switch orientation {
        case .horizontal:
            Double(translation.width)
        case .vertical:
            Double(translation.height)
        }
        return LayoutNode.clampedSplitRatio(
            startRatio + (primaryDelta / adjustedPrimaryDimension),
            adjustedPrimaryDimension: adjustedPrimaryDimension
        )
    }

    private func openRightPanelFileSearch(originWindowID: UUID) {
        presentCommandPalette(originWindowID, "@")
    }

    private func openRightPanelBrowser(originWindowID: UUID) {
        _ = store.createBrowserPanelFromCommand(
            preferredWindowID: originWindowID,
            request: BrowserPanelCreateRequest(placementOverride: .rightPanel)
        )
    }

    private func createBlankRightPanelScratchpad(workspaceID: UUID) {
        do {
            _ = try store.createBlankScratchpadPanel(
                workspaceID: workspaceID,
                documentStore: webPanelRuntimeRegistry.scratchpadDocumentStore
            )
        } catch {
            NSLog("Blank Scratchpad creation failed: \(error.localizedDescription)")
        }
    }

    @ViewBuilder
    private func workspaceContent(for workspace: WorkspaceState, isSelected: Bool) -> some View {
        ZStack(alignment: .topLeading) {
            ForEach(workspace.orderedTabs) { tab in
                let isSelectedTab = workspace.resolvedSelectedTabID == tab.id
                workspaceTabContent(
                    workspace: workspace,
                    tab: tab,
                    isWorkspaceSelected: isSelected,
                    isTabSelected: isSelectedTab
                )
                // Keep background terminals attached, but don't resize their
                // PTYs or web panels for intermediate window column widths.
                .modifier(MountedTabViewport(heldWidth:
                    isSelected && isSelectedTab && store.window(id: windowID)?.showsTasksView != true
                        ? nil : columnResize.heldWorkspaceWidth
                ))
                .opacity(Self.mountedContentOpacity(isVisible: isSelectedTab))
                .allowsHitTesting(isSelected && isSelectedTab)
                .accessibilityHidden(!(isSelected && isSelectedTab))
                .zIndex(isSelectedTab ? 1 : 0)
            }
        }
        // Keep the workspace subtree mounted across focused-layout toggles so
        // terminal hosts preserve their runtime state instead of remounting.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder
    private func workspaceTabContent(
        workspace: WorkspaceState,
        tab: WorkspaceTabState,
        isWorkspaceSelected: Bool,
        isTabSelected: Bool
    ) -> some View {
        let terminalShortcutNumbersByPanelID = terminalShortcutNumbersByPanelID(
            for: tab,
            isSelectedTab: isWorkspaceSelected && isTabSelected
        )
        let panelSessionStatusesByPanelID: [UUID: WorkspaceSessionStatus] = Dictionary(
            uniqueKeysWithValues: tab.panels.keys.compactMap { panelID in
                guard let status = sessionRuntimeStore.panelStatus(for: panelID) else {
                    return nil
                }
                return (panelID, status)
            }
        )
        let renderedLayout = WorkspaceSplitTree(root: tab.layoutTree).renderedLayout(
            workspaceID: workspace.id,
            focusedPanelModeActive: tab.focusedPanelModeActive,
            focusedPanelID: tab.focusedPanelID,
            focusModeRootNodeID: tab.focusModeRootNodeID
        )

        GeometryReader { geometry in
            let rightColumn = ResizingColumn.rightPanel(workspaceID: workspace.id, tabID: tab.id)
            let previewWidth = isWorkspaceSelected && isTabSelected ? columnResize.width(for: rightColumn) : nil
            let rightPanelMaximized = tab.rightAuxPanelMaximized
            let rightPanelDockedWidth = previewWidth ?? Self.effectiveRightAuxPanelWidth(
                for: tab.rightAuxPanel,
                availableWidth: geometry.size.width
            )
            let rightPanelTargetWidth = rightPanelMaximized ? geometry.size.width : rightPanelDockedWidth
            let rightPanelRenderedWidth = Self.renderedRightAuxPanelWidth(
                for: tab.rightAuxPanel, targetWidth: rightPanelTargetWidth, focusedPanelModeActive: tab.focusedPanelModeActive
            )
            // The main area keeps its docked layout while the right panel is
            // maximized, so terminals do not resize or reflow; it is clipped
            // to no width instead.
            let primaryContentWidth = Self.primaryContentWidth(
                availableWidth: geometry.size.width,
                rightAuxPanelRenderedWidth: Self.renderedRightAuxPanelWidth(
                    for: tab.rightAuxPanel, targetWidth: rightPanelDockedWidth, focusedPanelModeActive: tab.focusedPanelModeActive
                )
            )
            let primaryRenderedWidth = rightPanelMaximized ? 0 : primaryContentWidth
            let animatesRightPanelVisibility = Self.rightAuxPanelAnimatesVisibilityChanges(
                isWorkspaceSelected: isWorkspaceSelected,
                isWorkspaceTabSelected: isTabSelected
            )
            let primaryFocusedPanelID = rightPanelMaximized ? nil : Self.effectivePrimaryFocusedPanelID(
                focusedPanelID: tab.focusedPanelID,
                rightAuxPanelFocusedPanelID: tab.rightAuxPanel.focusedPanelID,
                rightAuxPanelVisible: tab.rightAuxPanel.isVisible
            )

            ZStack(alignment: .topLeading) {
                HStack(spacing: 0) {
                    workspaceTabPrimarySurface(
                        workspace: workspace,
                        tab: tab,
                        isWorkspaceSelected: isWorkspaceSelected,
                        isTabSelected: isTabSelected,
                        renderedLayout: renderedLayout,
                        width: primaryContentWidth,
                        height: geometry.size.height,
                        focusedPanelID: primaryFocusedPanelID,
                        terminalShortcutNumbersByPanelID: terminalShortcutNumbersByPanelID,
                        panelSessionStatusesByPanelID: panelSessionStatusesByPanelID
                    )
                    .frame(width: primaryRenderedWidth, alignment: .leading)
                    .clipped()
                    .allowsHitTesting(rightPanelMaximized == false)
                    .accessibilityHidden(rightPanelMaximized)

                    rightAuxPanelSurface(
                        workspace: workspace,
                        tab: tab,
                        isWorkspaceSelected: isWorkspaceSelected,
                        isTabSelected: isTabSelected,
                        targetWidth: rightPanelTargetWidth,
                        renderedWidth: rightPanelRenderedWidth
                    )
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .clipped()

                if Self.rightAuxPanelResizeHandleVisible(
                    isWorkspaceSelected: isWorkspaceSelected,
                    isWorkspaceTabSelected: isTabSelected,
                    rightAuxPanelVisible: tab.rightAuxPanel.isVisible && rightPanelMaximized == false,
                    focusedPanelModeActive: tab.focusedPanelModeActive,
                    renderedWidth: rightPanelRenderedWidth
                ) {
                    RightAuxPanelResizeLayer(
                        workspaceID: workspace.id,
                        workspaceTabID: tab.id,
                        targetWidth: rightPanelTargetWidth,
                        primaryContentWidth: primaryContentWidth,
                        height: geometry.size.height,
                        appIsActive: appIsActive,
                        resize: columnResize,
                        store: store
                    )
                    .frame(
                        width: geometry.size.width,
                        height: geometry.size.height,
                        alignment: .topLeading
                    )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .transaction { transaction in
                if animatesRightPanelVisibility == false {
                    transaction.animation = nil
                }
            }
            .animation(
                animatesRightPanelVisibility ? .easeInOut(duration: 0.15) : nil,
                value: tab.rightAuxPanel.isVisible
            )
            .animation(
                animatesRightPanelVisibility ? .easeInOut(duration: 0.15) : nil,
                value: rightPanelMaximized
            )
        }
    }

    private func workspaceTabPrimarySurface(
        workspace: WorkspaceState,
        tab: WorkspaceTabState,
        isWorkspaceSelected: Bool,
        isTabSelected: Bool,
        renderedLayout: WorkspaceRenderedLayout,
        width: CGFloat,
        height: CGFloat,
        focusedPanelID: UUID?,
        terminalShortcutNumbersByPanelID: [UUID: Int],
        panelSessionStatusesByPanelID: [UUID: WorkspaceSessionStatus]
    ) -> some View {
        let viewportFrame = LayoutFrame(
            minX: 0,
            minY: 0,
            width: width,
            height: height
        )
        let projection = renderedLayout.projectLayout(
            in: viewportFrame,
            dividerThickness: Self.splitDividerResizeHandleHairlineWidth,
            ratioOverrides: splitResizeCoordinator.ratioOverrides(workspaceID: workspace.id, tabID: tab.id)
        )
        let visibleSlotIDs = Set(projection.slots.map(\.slotID))
        let hiddenTerminalSlots: [LayoutSlotPlacement]
        if tab.focusedPanelModeActive {
            hiddenTerminalSlots = tab.layoutTree.projectLayout(
                in: viewportFrame,
                dividerThickness: Self.splitDividerResizeHandleHairlineWidth,
                ratioOverrides: splitResizeCoordinator.ratioOverrides(workspaceID: workspace.id, tabID: tab.id)
            ).slots.filter { placement in
                guard !visibleSlotIDs.contains(placement.slotID),
                      case .terminal = tab.panels[placement.panelID] else { return false }
                return true
            }
        } else {
            hiddenTerminalSlots = []
        }
        // A maximized right panel covers the main area, and the dividers'
        // AppKit mouse monitor ignores SwiftUI clipping: install none.
        let splitResizeDescriptors = tab.rightAuxPanelMaximized ? [] : splitDividerResizeDescriptors(
            workspaceID: workspace.id,
            tab: tab,
            isWorkspaceSelected: isWorkspaceSelected,
            isTabSelected: isTabSelected,
            projection: projection
        )
        let presentsTerminals = isWorkspaceSelected && isTabSelected && !tab.rightAuxPanelMaximized
            && !(taskBoard.isEnabled && store.window(id: windowID)?.showsTasksView == true)

        return ZStack(alignment: .topLeading) {
            ForEach(projection.slots + hiddenTerminalSlots) { placement in
                let isSlotVisible = visibleSlotIDs.contains(placement.slotID)
                SlotPlacementView(
                    placement: placement,
                    workspaceID: workspace.id,
                    tab: tab,
                    isWorkspaceSelected: isWorkspaceSelected,
                    isTabSelected: isTabSelected && isSlotVisible,
                    isTerminalPresented: presentsTerminals && isSlotVisible,
                    store: store,
                    terminalProfileStore: terminalProfileStore,
                    terminalRuntimeRegistry: terminalRuntimeRegistry,
                    terminalLiveTitleStore: terminalLiveTitleStore,
                    sessionRuntimeStore: sessionRuntimeStore,
                    webPanelRuntimeRegistry: webPanelRuntimeRegistry,
                    focusedPanelCommandController: focusedPanelCommandController,
                    terminalRuntimeContext: terminalRuntimeContext,
                    windowFontPoints: store.state.effectiveTerminalFontPoints(for: windowID),
                    windowMarkdownTextScale: store.state.effectiveMarkdownTextScale(for: windowID),
                    focusedPanelID: focusedPanelID,
                    appIsActive: appIsActive,
                    unfocusedSplitStyle: ghosttyHostStyleStore.unfocusedSplitStyle,
                    terminalShortcutNumbersByPanelID: terminalShortcutNumbersByPanelID,
                    panelSessionStatusesByPanelID: panelSessionStatusesByPanelID,
                    panelFlashOverlayOpacity: flashingPanelID == placement.panelID ? flashingPanelOverlayOpacity : 0
                )
                // Keep terminals outside the focus root mounted, just like
                // inactive tabs. Zero opacity can suppress host initialization.
                .opacity(Self.mountedContentOpacity(isVisible: isSlotVisible))
                .allowsHitTesting(isSlotVisible)
                .accessibilityHidden(!isSlotVisible)
                .zIndex(isSlotVisible ? 0 : -1)
            }

            ForEach(projection.dividers) { placement in
                Rectangle()
                    .fill(splitResizeDividerFill(for: placement, workspaceID: workspace.id, tabID: tab.id))
                    .frame(
                        width: CGFloat(placement.frame.width),
                        height: CGFloat(placement.frame.height)
                    )
                    .offset(
                        x: CGFloat(placement.frame.minX),
                        y: CGFloat(placement.frame.minY)
                    )
                    .allowsHitTesting(false)
            }

            if splitResizeDescriptors.isEmpty == false {
                BoundaryInteractionOverlay(descriptors: splitResizeDescriptors)
                    .frame(width: width, height: height, alignment: .topLeading)
                    .zIndex(Self.boundaryInteractionOverlayZIndex)
            }
        }
        .frame(width: width, height: height, alignment: .topLeading)
        .clipped()
        .transaction { transaction in
            if splitResizeCoordinator.isDragging(workspaceID: workspace.id, tabID: tab.id) {
                transaction.animation = nil
            }
        }
        .onAppear {
            splitResizeCoordinator.reconcile(
                workspaceID: workspace.id,
                tabID: tab.id,
                layoutTree: tab.layoutTree,
                focusedPanelModeActive: tab.focusedPanelModeActive
            )
        }
        .onChange(of: WorkspaceSplitResizeContext(tab: tab)) { _, context in
            splitResizeCoordinator.reconcile(
                workspaceID: workspace.id,
                tabID: context.tabID,
                layoutTree: tab.layoutTree,
                focusedPanelModeActive: context.focusedPanelModeActive
            )
        }
        .onDisappear {
            splitResizeCoordinator.cancelIfMatching(workspaceID: workspace.id, tabID: tab.id)
        }
        .overlay(alignment: .topLeading) {
            if isWorkspaceSelected,
               isTabSelected,
               tab.focusedPanelModeActive {
                FocusModeViewportChrome()
                    .allowsHitTesting(false)
            } else if isWorkspaceSelected,
                      isTabSelected,
                      let frame = transientUnfocusHighlightFrame(
                          workspaceID: workspace.id,
                          tabID: tab.id,
                          layoutTree: tab.layoutTree,
                          projection: projection
                      ) {
                FocusModeViewportChrome(fillOpacity: 0.04)
                    .opacity(transientUnfocusHighlightOpacity)
                    .frame(
                        width: CGFloat(frame.width),
                        height: CGFloat(frame.height)
                    )
                    .offset(
                        x: CGFloat(frame.minX),
                        y: CGFloat(frame.minY)
                    )
                    .allowsHitTesting(false)
            }
        }
    }

    private func splitResizeDividerFill(
        for placement: LayoutDividerPlacement,
        workspaceID: UUID,
        tabID: UUID
    ) -> Color {
        if splitResizeCoordinator.isHighlighted(
            workspaceID: workspaceID,
            tabID: tabID,
            nodeID: placement.nodeID
        ) {
            return appIsActive ? ToastyTheme.accent.opacity(0.72) : ToastyTheme.accent.opacity(0.48)
        }
        return ToastyTheme.slotDivider
    }

    private func splitDividerResizeDescriptors(
        workspaceID: UUID,
        tab: WorkspaceTabState,
        isWorkspaceSelected: Bool,
        isTabSelected: Bool,
        projection: LayoutProjection
    ) -> [BoundaryInteractionDescriptor] {
        guard isWorkspaceSelected,
              isTabSelected,
              tab.focusedPanelModeActive == false else {
            return []
        }

        let splitRatiosByNodeID = Dictionary(
            uniqueKeysWithValues: tab.layoutTree.allSplitInfos.map { ($0.nodeID, $0.ratio) }
        )

        return projection.dividers.compactMap { placement in
            guard let startRatio = splitRatiosByNodeID[placement.nodeID] else {
                return nil
            }

            let descriptorID = "workspace.split.resize.\(workspaceID.uuidString).\(tab.id.uuidString).\(placement.nodeID.uuidString)"
            return BoundaryInteractionDescriptor(
                id: descriptorID,
                hitFrame: Self.splitDividerResizeHandleFrame(for: placement),
                visualFrame: CGRect(
                    x: CGFloat(placement.frame.minX),
                    y: CGFloat(placement.frame.minY),
                    width: CGFloat(placement.frame.width),
                    height: CGFloat(placement.frame.height)
                ),
                axis: placement.orientation == .horizontal ? .vertical : .horizontal,
                cursor: placement.orientation == .horizontal ? .resizeLeftRight : .resizeUpDown,
                accessibilityLabel: "Resize Split",
                accessibilityIdentifier: "workspace.split.resize.\(placement.nodeID.uuidString)",
                metadata: [
                    "workspaceID": workspaceID.uuidString,
                    "workspaceTabID": tab.id.uuidString,
                    "nodeID": placement.nodeID.uuidString,
                    "orientation": placement.orientation.rawValue,
                ],
                onBegan: { _ in
                    splitResizeCoordinator.begin(
                        workspaceID: workspaceID,
                        tabID: tab.id,
                        nodeID: placement.nodeID,
                        orientation: placement.orientation,
                        startRatio: startRatio,
                        adjustedPrimaryDimension: placement.adjustedPrimaryDimension
                    )
                },
                onChanged: { value in
                    splitResizeCoordinator.update(translation: value.translation)
                },
                onEnded: { _ in
                    guard store.selectedWorkspaceID(in: windowID) == workspaceID,
                          let currentWorkspace = store.state.workspacesByID[workspaceID],
                          currentWorkspace.resolvedSelectedTabID == tab.id,
                          let currentTab = currentWorkspace.tab(id: tab.id),
                          currentTab.focusedPanelModeActive == false,
                          currentTab.layoutTree.findSubtree(nodeID: placement.nodeID) != nil,
                          let finalRatio = splitResizeCoordinator.end(
                              workspaceID: workspaceID,
                              tabID: tab.id,
                              nodeID: placement.nodeID
                          ) else {
                        splitResizeCoordinator.cancelIfMatching(
                            workspaceID: workspaceID,
                            tabID: tab.id,
                            nodeID: placement.nodeID
                        )
                        return
                    }
                    _ = store.send(
                        .setLayoutSplitRatio(
                            workspaceID: workspaceID,
                            nodeID: placement.nodeID,
                            ratio: finalRatio
                        )
                    )
                },
                onHoverChanged: { hovering in
                    splitResizeCoordinator.updateHover(
                        workspaceID: workspaceID,
                        tabID: tab.id,
                        nodeID: placement.nodeID,
                        hovering: hovering
                    )
                }
            )
        }
    }

    private func rightAuxPanelSurface(
        workspace: WorkspaceState,
        tab: WorkspaceTabState,
        isWorkspaceSelected: Bool,
        isTabSelected: Bool,
        targetWidth: CGFloat,
        renderedWidth: CGFloat
    ) -> some View {
        let mountsBodyContent = Self.rightAuxPanelBodyContentMounted(
            isWorkspaceSelected: isWorkspaceSelected,
            isWorkspaceTabSelected: isTabSelected,
            rightAuxPanelVisible: tab.rightAuxPanel.isVisible,
            focusedPanelModeActive: tab.focusedPanelModeActive,
            keepHostWarm: rightPanelHost(in: tab).map(warmRightPanels.contains) == true
        )
        let isVisible = mountsBodyContent && isWorkspaceSelected && isTabSelected

        return Group {
            if mountsBodyContent {
                RightAuxPanelView(
                    windowID: windowID,
                    workspace: workspace,
                    workspaceTab: tab,
                    isWorkspaceSelected: isWorkspaceSelected,
                    isWorkspaceTabSelected: isTabSelected,
                    store: store,
                    terminalProfileStore: terminalProfileStore,
                    terminalRuntimeRegistry: terminalRuntimeRegistry,
                    terminalLiveTitleStore: terminalLiveTitleStore,
                    sessionRuntimeStore: sessionRuntimeStore,
                    webPanelRuntimeRegistry: webPanelRuntimeRegistry,
                    focusedPanelCommandController: focusedPanelCommandController,
                    openLocalFileSearch: openRightPanelFileSearch,
                    createBlankScratchpad: createBlankRightPanelScratchpad(workspaceID:),
                    openBrowser: openRightPanelBrowser,
                    windowFontPoints: store.state.effectiveTerminalFontPoints(for: windowID),
                    windowMarkdownTextScale: store.state.effectiveMarkdownTextScale(for: windowID),
                    isRightAuxPanelVisible: isVisible,
                    appIsActive: appIsActive
                )
            } else {
                Color.clear
            }
        }
        .frame(width: targetWidth)
        .frame(width: renderedWidth, alignment: .leading)
        .clipped()
        .allowsHitTesting(isVisible && renderedWidth > 0)
        .accessibilityHidden(!isVisible)
    }

    @ViewBuilder
    private func focusedPanelToggle(identifier: String) -> some View {
        // A maximized right panel is the same single-panel view; this button
        // restores it too.
        let isOn = selectedWorkspace?.singlePanelViewActive ?? false
        styledTopBarButton(active: isOn) {
            guard let workspaceID = selectedWorkspace?.id else { return }
            _ = terminalRuntimeRegistry.toggleFocusedPanelMode(workspaceID: workspaceID)
        } label: {
            HStack(spacing: 5) {
                FocusIconView(color: isOn ? ToastyTheme.focusModeAccent : ToastyTheme.inactiveText)
                if let title = Self.focusedPanelToggleTitle(isActive: isOn) {
                    Text(title)
                        .font(ToastyTheme.fontSubtext)
                        .foregroundStyle(ToastyTheme.focusModeAccent)
                }
            }
        }
        .help(
            ToasttyKeyboardShortcuts.toggleFocusedPanel.helpText(
                isOn ? "Unfocus Panel" : "Focus Panel"
            )
        )
        .accessibilityLabel(isOn ? "Unfocus Panel" : "Focus Panel")
        .accessibilityIdentifier(identifier)
    }

    static func focusedPanelToggleTitle(isActive: Bool) -> String? {
        isActive ? "Unfocus" : nil
    }

    private var isFocusedPanelModeActive: Bool {
        selectedWorkspace?.focusedPanelModeActive ?? false
    }

    private var selectedWorkspaceUnreadSignature: SelectedWorkspaceUnreadSignature? {
        guard let workspace = selectedWorkspace else { return nil }
        return SelectedWorkspaceUnreadSignature(
            workspaceID: workspace.id,
            seenUnreadPanelIDs: Self.seenUnreadPanelIDs(in: workspace)
        )
    }

    private var selectedWorkspaceTabSignature: SelectedWorkspaceTabSignature? {
        guard let workspace = selectedWorkspace,
              let tabID = workspace.resolvedSelectedTabID else {
            return nil
        }

        return SelectedWorkspaceTabSignature(
            workspaceID: workspace.id,
            tabID: tabID
        )
    }

    private var selectedWorkspaceFocusModePresentationState: FocusModePresentationState? {
        guard let workspace = selectedWorkspace,
              let tab = workspace.selectedTab else {
            return nil
        }

        let effectiveRootNodeID: UUID? = if tab.focusedPanelModeActive {
            WorkspaceSplitTree(root: tab.layoutTree).effectiveFocusModeRootNodeID(
                preferredRootNodeID: tab.focusModeRootNodeID,
                focusedPanelID: tab.focusedPanelID
            )
        } else {
            nil
        }

        return FocusModePresentationState(
            workspaceID: workspace.id,
            tabID: tab.id,
            focusedPanelModeActive: tab.focusedPanelModeActive,
            effectiveRootNodeID: effectiveRootNodeID
        )
    }

    private func scheduleSeenUnreadPanelClearIfNeeded() {
        cancelSeenUnreadClearTask()

        // The Tasks view covers the workspace, so its output is not seen.
        guard isCovered == false,
              let clearCandidate = Self.unreadClearCandidate(
            workspace: selectedWorkspace,
            appIsActive: store.isAppActive
        ) else {
            return
        }

        // The delay keeps panels the user only passes through on the way elsewhere unread.
        seenUnreadClearTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: Self.seenUnreadClearDelayNanoseconds)
            guard Task.isCancelled == false, isCovered == false else { return }
            let panelIDs = Self.unreadPanelIDsToClear(
                currentWorkspace: store.selectedWorkspace(in: windowID),
                candidate: clearCandidate,
                appIsActive: store.isAppActive
            )
            for panelID in panelIDs {
                _ = store.send(
                    .markPanelNotificationsRead(
                        workspaceID: clearCandidate.workspaceID,
                        panelID: panelID
                    )
                )
            }
        }
    }

    /// The Tasks view or a Scratchpad preview covers the workspace.
    private var isCovered: Bool {
        store.window(id: windowID)?.workspaceIsCovered == true
    }

    private func cancelSeenUnreadClearTask() {
        seenUnreadClearTask?.cancel()
        seenUnreadClearTask = nil
    }

    private func handleSelectedWorkspaceTabChange(
        from previous: SelectedWorkspaceTabSignature?,
        to current: SelectedWorkspaceTabSignature?
    ) {
        guard previous != current else { return }

        if let previous {
            splitResizeCoordinator.cancelIfMatching(
                workspaceID: previous.workspaceID,
                tabID: previous.tabID
            )
        }
        splitResizeCoordinator.clearHover()
    }

    @MainActor
    private func handlePendingPanelFlashRequest() {
        guard let request = store.pendingPanelFlashRequest,
              request.windowID == windowID,
              lastHandledPanelFlashRequestID != request.requestID else {
            return
        }

        lastHandledPanelFlashRequestID = request.requestID
        DispatchQueue.main.async {
            guard let request = store.consumePendingPanelFlashRequest(
                windowID: windowID,
                requestID: request.requestID
            ) else {
                return
            }
            flashPanel(request.panelID, requestID: request.requestID)
        }
    }

    @MainActor
    private func handlePendingBrowserLocationFocusRequest() {
        guard let request = store.pendingBrowserLocationFocusRequest,
              request.windowID == windowID,
              let workspace = selectedWorkspace,
              workspace.id == request.workspaceID,
              workspace.focusedPanelID == request.panelID ||
              workspace.rightAuxPanel.focusedPanelID == request.panelID ||
              workspace.rightAuxPanel.activePanelID == request.panelID,
              case .web(let webState)? = workspace.panelState(for: request.panelID),
              webState.definition == .browser else {
            return
        }

        guard let consumedRequest = store.consumePendingBrowserLocationFocusRequest(windowID: windowID) else {
            return
        }

        webPanelRuntimeRegistry
            .browserRuntime(for: consumedRequest.panelID)
            .requestLocationFieldFocus()
    }

    @MainActor
    private func flashPanel(_ panelID: UUID, requestID: UUID) {
        activePanelFlashRequestID = requestID
        panelFlashClearWorkItem?.cancel()
        panelFlashResetWorkItem?.cancel()
        panelFlashClearWorkItem = nil
        panelFlashResetWorkItem = nil
        flashingPanelID = panelID
        flashingPanelOverlayOpacity = 0

        withAnimation(.easeOut(duration: 0.08)) {
            flashingPanelOverlayOpacity = 1
        }

        let clearWorkItem = DispatchWorkItem { [requestID] in
            guard activePanelFlashRequestID == requestID else { return }
            panelFlashClearWorkItem = nil
            withAnimation(.easeOut(duration: Self.panelFlashSettleDuration)) {
                flashingPanelOverlayOpacity = 0
            }
        }
        panelFlashClearWorkItem = clearWorkItem
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Self.panelFlashPeakDuration,
            execute: clearWorkItem
        )

        let resetWorkItem = DispatchWorkItem { [requestID] in
            guard activePanelFlashRequestID == requestID else { return }
            activePanelFlashRequestID = nil
            flashingPanelID = nil
            flashingPanelOverlayOpacity = 0
            panelFlashResetWorkItem = nil
        }
        panelFlashResetWorkItem = resetWorkItem
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Self.panelFlashPeakDuration + Self.panelFlashSettleDuration,
            execute: resetWorkItem
        )
    }

    private func pruneTransientPanelFlashState() {
        guard let flashingPanelID else { return }
        if store.state.workspaceSelection(containingPanelID: flashingPanelID)?.windowID == windowID {
            return
        }

        activePanelFlashRequestID = nil
        self.flashingPanelID = nil
        flashingPanelOverlayOpacity = 0
        panelFlashClearWorkItem?.cancel()
        panelFlashResetWorkItem?.cancel()
        panelFlashClearWorkItem = nil
        panelFlashResetWorkItem = nil
    }

    private func handleFocusModePresentationChange(
        from previous: FocusModePresentationState?,
        to current: FocusModePresentationState?
    ) {
        if previous?.focusedPanelModeActive != current?.focusedPanelModeActive {
            splitResizeCoordinator.clearHover()
        }

        guard let request = Self.transientUnfocusHighlightRequest(from: previous, to: current) else {
            if Self.shouldClearTransientUnfocusHighlight(from: previous, to: current) {
                clearTransientUnfocusHighlight()
            }
            return
        }

        showTransientUnfocusHighlight(request)
    }

    private func showTransientUnfocusHighlight(_ request: TransientUnfocusHighlightRequest) {
        transientUnfocusHighlightFadeWorkItem?.cancel()
        transientUnfocusHighlightResetWorkItem?.cancel()
        transientUnfocusHighlightFadeWorkItem = nil
        transientUnfocusHighlightResetWorkItem = nil

        // Leave one brief visual breadcrumb after unfocus so the restored subtree
        // is easy to locate in the full layout.
        transientUnfocusHighlight = request
        transientUnfocusHighlightOpacity = 1

        let fadeWorkItem = DispatchWorkItem {
            transientUnfocusHighlightFadeWorkItem = nil
            withAnimation(.easeOut(duration: Self.transientUnfocusHighlightFadeDuration)) {
                transientUnfocusHighlightOpacity = 0
            }
        }
        transientUnfocusHighlightFadeWorkItem = fadeWorkItem
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Self.transientUnfocusHighlightHoldDuration,
            execute: fadeWorkItem
        )

        let resetWorkItem = DispatchWorkItem {
            transientUnfocusHighlightResetWorkItem = nil
            transientUnfocusHighlight = nil
            transientUnfocusHighlightOpacity = 0
        }
        transientUnfocusHighlightResetWorkItem = resetWorkItem
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Self.transientUnfocusHighlightHoldDuration + Self.transientUnfocusHighlightFadeDuration,
            execute: resetWorkItem
        )
    }

    private func clearTransientUnfocusHighlight() {
        transientUnfocusHighlight = nil
        transientUnfocusHighlightOpacity = 0
        transientUnfocusHighlightFadeWorkItem?.cancel()
        transientUnfocusHighlightResetWorkItem?.cancel()
        transientUnfocusHighlightFadeWorkItem = nil
        transientUnfocusHighlightResetWorkItem = nil
    }

    private func pruneTransientUnfocusHighlightState() {
        guard let transientUnfocusHighlight else { return }
        guard let workspace = selectedWorkspace,
              workspace.id == transientUnfocusHighlight.workspaceID,
              let tab = workspace.tab(id: transientUnfocusHighlight.tabID),
              tab.layoutTree.findSubtree(nodeID: transientUnfocusHighlight.rootNodeID) != nil else {
            clearTransientUnfocusHighlight()
            return
        }
    }

    private func transientUnfocusHighlightFrame(
        workspaceID: UUID,
        tabID: UUID,
        layoutTree: LayoutNode,
        projection: LayoutProjection
    ) -> LayoutFrame? {
        guard let transientUnfocusHighlight,
              transientUnfocusHighlight.workspaceID == workspaceID,
              transientUnfocusHighlight.tabID == tabID else {
            return nil
        }

        return Self.focusModeHighlightFrame(
            rootNodeID: transientUnfocusHighlight.rootNodeID,
            layoutTree: layoutTree,
            projection: projection
        )
    }

    nonisolated static func transientUnfocusHighlightRequest(
        from previous: FocusModePresentationState?,
        to current: FocusModePresentationState?
    ) -> TransientUnfocusHighlightRequest? {
        guard let previous,
              previous.focusedPanelModeActive,
              let rootNodeID = previous.effectiveRootNodeID,
              let current,
              current.focusedPanelModeActive == false,
              previous.workspaceID == current.workspaceID,
              previous.tabID == current.tabID else {
            return nil
        }

        return TransientUnfocusHighlightRequest(
            workspaceID: previous.workspaceID,
            tabID: previous.tabID,
            rootNodeID: rootNodeID
        )
    }

    nonisolated static func shouldClearTransientUnfocusHighlight(
        from previous: FocusModePresentationState?,
        to current: FocusModePresentationState?
    ) -> Bool {
        if current?.focusedPanelModeActive == true {
            return true
        }

        return previous?.workspaceID != current?.workspaceID || previous?.tabID != current?.tabID
    }

    nonisolated static func focusModeHighlightFrame(
        rootNodeID: UUID,
        layoutTree: LayoutNode,
        projection: LayoutProjection
    ) -> LayoutFrame? {
        guard let subtree = layoutTree.findSubtree(nodeID: rootNodeID) else {
            return nil
        }

        let slotIDs = Set(subtree.allSlotInfos.map(\.slotID))
        guard let firstFrame = projection.slots.first(where: { slotIDs.contains($0.slotID) })?.frame else {
            return nil
        }

        return projection.slots.reduce(firstFrame) { partialFrame, slot in
            guard slotIDs.contains(slot.slotID) else {
                return partialFrame
            }
            return union(partialFrame, slot.frame)
        }
    }

    nonisolated private static func union(_ lhs: LayoutFrame, _ rhs: LayoutFrame) -> LayoutFrame {
        let minX = min(lhs.minX, rhs.minX)
        let minY = min(lhs.minY, rhs.minY)
        let maxX = max(lhs.maxX, rhs.maxX)
        let maxY = max(lhs.maxY, rhs.maxY)
        return LayoutFrame(
            minX: minX,
            minY: minY,
            width: maxX - minX,
            height: maxY - minY
        )
    }

    private var selectedWorkspace: WorkspaceState? {
        store.selectedWorkspace(in: windowID)
    }

    private func terminalShortcutNumbersByPanelID(
        for tab: WorkspaceTabState,
        isSelectedTab: Bool
    ) -> [UUID: Int] {
        guard isSelectedTab else { return [:] }
        let terminalPanelIDs = tab.layoutTree.allSlotInfos.compactMap { slot -> UUID? in
            guard case .terminal = tab.panels[slot.panelID] else {
                return nil
            }
            return slot.panelID
        }

        return Dictionary(
            uniqueKeysWithValues: terminalPanelIDs
                .prefix(DisplayShortcutConfig.maxPanelFocusShortcutCount)
                .enumerated()
                .map { offset, panelID in
                    (panelID, offset + 1)
                }
        )
    }

    @ViewBuilder
    private func workspaceTabRow(
        workspaceID: UUID,
        orderedTabIDs: [UUID],
        tab: WorkspaceTabState,
        index: Int,
        isSelected: Bool,
        allowsManagementAffordances: Bool,
        installsContextMenu: Bool
    ) -> some View {
        if let titleConfiguration = workspaceTabLiveTitleDisplayConfiguration(for: tab) {
            TerminalLiveTitleDisplayScope(
                liveTitleModel: titleConfiguration.liveTitleModel,
                fallbackTitle: titleConfiguration.fallbackTitle,
                displayTitleForLiveTitle: titleConfiguration.displayTitleForLiveTitle
            ) { displayTitle in
                workspaceTabRowContent(
                    workspaceID: workspaceID,
                    orderedTabIDs: orderedTabIDs,
                    tab: tab,
                    displayTitle: displayTitle,
                    index: index,
                    isSelected: isSelected,
                    allowsManagementAffordances: allowsManagementAffordances,
                    installsContextMenu: installsContextMenu
                )
            }
        } else {
            workspaceTabRowContent(
                workspaceID: workspaceID,
                orderedTabIDs: orderedTabIDs,
                tab: tab,
                displayTitle: tab.displayTitle,
                index: index,
                isSelected: isSelected,
                allowsManagementAffordances: allowsManagementAffordances,
                installsContextMenu: installsContextMenu
            )
        }
    }

    @ViewBuilder
    private func workspaceTabRowContent(
        workspaceID: UUID,
        orderedTabIDs: [UUID],
        tab: WorkspaceTabState,
        displayTitle: String,
        index: Int,
        isSelected: Bool,
        allowsManagementAffordances: Bool,
        installsContextMenu: Bool
    ) -> some View {
        let hasUnread = tab.unreadPanelIDs.isEmpty == false
        let panelSessionStatusesByPanelID: [UUID: WorkspaceSessionStatus] = Dictionary(
            uniqueKeysWithValues: tab.allPanelIDs.compactMap { panelID in
                guard let status = sessionRuntimeStore.panelStatus(for: panelID) else {
                    return nil
                }
                return (panelID, status)
            }
        )
        let sessionIndicatorState = Self.workspaceTabSessionIndicatorState(
            tab: tab,
            hasUnread: hasUnread,
            panelSessionStatusesByPanelID: panelSessionStatusesByPanelID
        )
        let isAnyTabDragActive = activeTabDrag != nil
        let isDraggedTab = activeTabDrag?.tabID == tab.id
        let isRenaming = renamingTabID == tab.id
        let isHovered = appIsActive && isRenaming == false && isAnyTabDragActive == false && hoveredTabID == tab.id
        let showsManagementAffordances = allowsManagementAffordances && isAnyTabDragActive == false
        let chromeSpec = Self.workspaceTabChromeSpec(
            isSelected: isSelected,
            isHovered: isHovered,
            isRenaming: isRenaming,
            appIsActive: appIsActive
        )

        let row = ZStack(alignment: .bottomTrailing) {
            if isRenaming {
                workspaceTabRenameRow(
                    workspaceID: workspaceID,
                    tab: tab,
                    chromeSpec: chromeSpec,
                    hasUnread: hasUnread
                )
            } else {
                workspaceTabChrome(chromeSpec: chromeSpec) {
                    GeometryReader { geometry in
                        let focusIndicatorStyle = Self.workspaceTabFocusIndicatorStyle(
                            tabWidth: geometry.size.width
                        )
                        HStack(spacing: 5) {
                            workspaceTabTitleContent(
                                tab: tab,
                                displayTitle: displayTitle,
                                textColor: chromeSpec.text,
                                hasUnread: hasUnread,
                                sessionIndicatorState: sessionIndicatorState,
                                focusIndicatorStyle: focusIndicatorStyle
                            )
                            .frame(maxWidth: .infinity, alignment: .leading)

                            workspaceTabTrailingContent(
                                index: index,
                                isSelected: isSelected,
                                isHovered: isHovered,
                                showsCloseAffordance: showsManagementAffordances
                            )
                            .frame(width: ToastyTheme.workspaceTabTrailingSlotWidth, alignment: .trailing)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    }
                }
                .contentShape(Rectangle())
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isButton)
                .accessibilityLabel(displayTitle)
                .accessibilityAction {
                    selectWorkspaceTab(workspaceID: workspaceID, tabID: tab.id)
                }
                .help(displayTitle)
                .accessibilityIdentifier("workspace.tab.\(tab.id.uuidString)")
                .animation(.easeOut(duration: 0.1), value: isHovered)
            }

            if isRenaming == false {
                PointerInteractionRegion(
                    name: "workspace-tab",
                    metadata: [
                        "workspaceID": workspaceID.uuidString,
                        "tabID": tab.id.uuidString,
                        "sourceIndex": "\(index)",
                    ],
                    suppressesWindowMovementWhileHovered: true,
                    onBegan: { _ in
                        beginWorkspaceTabInteraction(tabID: tab.id)
                    },
                    onChanged: { value in
                        updateWorkspaceTabDrag(
                            workspaceID: workspaceID,
                            orderedTabIDs: orderedTabIDs,
                            tabID: tab.id,
                            sourceIndex: index,
                            value: value
                        )
                    },
                    onEnded: { value in
                        finishWorkspaceTabInteraction(
                            workspaceID: workspaceID,
                            tabID: tab.id,
                            value: value
                        )
                    }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            if isHovered && showsManagementAffordances {
                workspaceTabCloseButton(workspaceID: workspaceID, tab: tab, displayTitle: displayTitle)
                    .padding(.trailing, 10)
                    .frame(height: ToastyTheme.workspaceTabHeight, alignment: .center)
            }
        }
        .frame(height: ToastyTheme.topBarHeight, alignment: .bottom)
        .contentShape(Rectangle())
        .onHover { hovering in
            guard isRenaming == false else { return }
            if hovering {
                hoveredTabID = tab.id
            } else if hoveredTabID == tab.id {
                hoveredTabID = nil
                if hoveredTabCloseButtonID == tab.id {
                    hoveredTabCloseButtonID = nil
                }
            }
        }

        let measuredRow = row
            .offset(x: isDraggedTab ? activeTabDrag?.translationWidth ?? 0 : 0)
            .shadow(
                color: isDraggedTab ? ToastyTheme.accent.opacity(0.18) : .clear,
                radius: isDraggedTab ? 8 : 0,
                y: isDraggedTab ? 3 : 0
            )

        let interactiveRow = measuredRow

        if installsContextMenu {
            interactiveRow.contextMenu {
                if isAnyTabDragActive == false {
                    workspaceTabContextMenu(workspaceID: workspaceID, tab: tab, displayTitle: displayTitle)
                }
            }
        } else {
            interactiveRow
        }
    }

    @ViewBuilder
    private func workspaceTabTitleContent(
        tab: WorkspaceTabState,
        displayTitle: String,
        textColor: Color,
        hasUnread: Bool,
        sessionIndicatorState: SessionStatusIndicatorState,
        focusIndicatorStyle: WorkspaceTabFocusIndicatorStyle
    ) -> some View {
        HStack(spacing: 5) {
            if hasUnread {
                Circle()
                    .fill(ToastyTheme.workspaceTabUnreadDot)
                    .frame(
                        width: ToastyTheme.workspaceTabUnreadDotDiameter,
                        height: ToastyTheme.workspaceTabUnreadDotDiameter
                    )
            }

            if sessionIndicatorState != .hidden {
                SessionStatusIndicator(state: sessionIndicatorState, size: 8, lineWidth: 1.4)
            }

            if let browserPanelID = Self.browserTitleIconPanelID(for: tab) {
                BrowserTitleIconView(
                    image: webPanelRuntimeRegistry.loadedBrowserRuntime(for: browserPanelID)?.faviconImage,
                    fallbackSymbolName: "globe",
                    tintColor: textColor,
                    size: 12
                )
            }

            Text(displayTitle)
                .font(ToastyTheme.fontWorkspaceTab)
                .foregroundStyle(textColor)
                .lineLimit(1)
                .truncationMode(.tail)

            if tab.focusedPanelModeActive {
                workspaceTabFocusIndicator(style: focusIndicatorStyle)
            }
        }
    }

    private func workspaceTabLiveTitleDisplayConfiguration(
        for tab: WorkspaceTabState
    ) -> TerminalLiveTitleDisplayConfiguration? {
        guard let terminalPanelID = Self.terminalTitleSourcePanelID(for: tab) else {
            return nil
        }
        // A tab that shows the coordinator's terminal is named after it,
        // not after the title its agent writes to the terminal.
        if terminalPanelID == store.state.coordinator?.panelID {
            return TerminalLiveTitleDisplayConfiguration(
                liveTitleModel: terminalLiveTitleStore.model(for: terminalPanelID),
                fallbackTitle: AppState.coordinatorWorkspaceTitle,
                displayTitleForLiveTitle: { _ in AppState.coordinatorWorkspaceTitle }
            )
        }

        return TerminalLiveTitleDisplayConfiguration(
            liveTitleModel: terminalLiveTitleStore.model(for: terminalPanelID),
            fallbackTitle: TerminalDisplayTitleResolver.workspaceTabTitle(
                tab: tab,
                liveTerminalTitle: nil
            ),
            displayTitleForLiveTitle: { liveTitle in
                TerminalDisplayTitleResolver.workspaceTabTitle(
                    tab: tab,
                    liveTerminalTitle: liveTitle
                )
            }
        )
    }

    private func workspaceTabDisplayTitle(for tab: WorkspaceTabState) -> String {
        guard let titleConfiguration = workspaceTabLiveTitleDisplayConfiguration(for: tab) else {
            return tab.displayTitle
        }
        guard let liveTitle = titleConfiguration.liveTitleModel.title else {
            return titleConfiguration.fallbackTitle
        }

        return titleConfiguration.displayTitleForLiveTitle(liveTitle)
    }

    @ViewBuilder
    private func workspaceTabFocusIndicator(style: WorkspaceTabFocusIndicatorStyle) -> some View {
        switch style {
        case .fullLabel:
            Text("Focused")
                .font(ToastyTheme.fontWorkspaceSessionChip)
                .foregroundStyle(ToastyTheme.focusModeAccent)
                .lineLimit(1)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(
                    ToastyTheme.focusModeAccent.opacity(0.14),
                    in: RoundedRectangle(cornerRadius: 4)
                )
                .fixedSize(horizontal: true, vertical: true)
        case .iconOnly:
            FocusIconView(color: ToastyTheme.focusModeAccent)
                .padding(.horizontal, 4)
                .padding(.vertical, 2)
                .background(
                    ToastyTheme.focusModeAccent.opacity(0.14),
                    in: RoundedRectangle(cornerRadius: 4)
                )
                .fixedSize(horizontal: true, vertical: true)
        }
    }

    private func workspaceTabRenameRow(
        workspaceID: UUID,
        tab: WorkspaceTabState,
        chromeSpec: WorkspaceTabChromeSpec,
        hasUnread: Bool
    ) -> some View {
        workspaceTabChrome(chromeSpec: chromeSpec) {
            HStack(spacing: 5) {
                if hasUnread {
                    Circle()
                        .fill(ToastyTheme.workspaceTabUnreadDot)
                        .frame(
                            width: ToastyTheme.workspaceTabUnreadDotDiameter,
                            height: ToastyTheme.workspaceTabUnreadDotDiameter
                        )
                }

                WorkspaceRenameTextField(
                    text: $renameDraftTitle,
                    itemID: tab.id,
                    placeholder: "Tab name",
                    font: .monospacedSystemFont(ofSize: 11, weight: .medium),
                    accessibilityID: renameTextFieldAccessibilityID(for: tab.id),
                    onSubmit: {
                        commitTabRename(workspaceID: workspaceID, tabID: tab.id)
                    },
                    onCancel: {
                        cancelTabRenameAndRestoreFocus()
                    }
                )
                .frame(maxWidth: .infinity, alignment: .leading)

                Color.clear
                    .frame(width: ToastyTheme.workspaceTabTrailingSlotWidth, height: 16)
            }
        }
        .accessibilityIdentifier("workspace.tab.rename.container.\(tab.id.uuidString)")
    }

    private func workspaceTabChrome<Content: View>(
        chromeSpec: WorkspaceTabChromeSpec,
        @ViewBuilder content: () -> Content
    ) -> some View {
        content()
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: ToastyTheme.workspaceTabHeight, maxHeight: ToastyTheme.workspaceTabHeight)
            .background(
                chromeSpec.background,
                in: WorkspaceTabShape()
            )
            .overlay(alignment: .top) {
                if let accentColor = chromeSpec.accentColor {
                    Rectangle()
                        .fill(accentColor)
                        .frame(height: ToastyTheme.workspaceTabAccentLineHeight)
                        .clipShape(WorkspaceTabShape())
                }
            }
            .overlay {
                if let borderColor = chromeSpec.borderColor {
                    WorkspaceTabShape()
                        .stroke(borderColor, lineWidth: 1.5)
                }
            }
            .contentShape(Rectangle())
    }

    @ViewBuilder
    private func workspaceTabTrailingContent(
        index: Int,
        isSelected: Bool,
        isHovered: Bool,
        showsCloseAffordance: Bool
    ) -> some View {
        switch Self.workspaceTabTrailingAccessory(
            index: index,
            isHovered: isHovered,
            showsCloseAffordance: showsCloseAffordance
        ) {
        case .closeButton:
            Color.clear.frame(height: 16)
        case .badge(let shortcutLabel):
            Text(shortcutLabel)
                .font(ToastyTheme.fontWorkspaceTabBadge)
                .foregroundStyle(
                    isSelected
                        ? ToastyTheme.workspaceTabBadgeSelectedText
                        : ToastyTheme.workspaceTabBadgeUnselectedText
                )
                .transition(.opacity)
        case .empty:
            EmptyView()
        }
    }

    private func workspaceTabCloseButton(
        workspaceID: UUID,
        tab: WorkspaceTabState,
        displayTitle: String
    ) -> some View {
        Button {
            closeWorkspaceTab(workspaceID: workspaceID, tabID: tab.id)
        } label: {
            Text("×")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(
                    hoveredTabCloseButtonID == tab.id
                        ? ToastyTheme.workspaceTabCloseButtonHover
                        : ToastyTheme.workspaceTabCloseButton
                )
                .frame(width: 16, height: 16)
                .background(
                    ToastyTheme.workspaceTabCloseBackground,
                    in: RoundedRectangle(cornerRadius: 4)
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Close \(displayTitle)")
        .onHover { hovering in
            if hovering {
                hoveredTabCloseButtonID = tab.id
            } else if hoveredTabCloseButtonID == tab.id {
                hoveredTabCloseButtonID = nil
            }
        }
        .help("Close \(displayTitle)")
        .accessibilityIdentifier("workspace.tab.close.\(tab.id.uuidString)")
        .transition(.opacity)
        .contextMenu {
            workspaceTabContextMenu(workspaceID: workspaceID, tab: tab, displayTitle: displayTitle)
        }
    }

    @ViewBuilder
    private func workspaceTabContextMenu(
        workspaceID: UUID,
        tab: WorkspaceTabState,
        displayTitle: String
    ) -> some View {
        Button(ToasttyKeyboardShortcuts.renameTab.menuTitle("Rename Tab")) {
            beginTabRename(tab, displayTitle: displayTitle)
        }

        if tab.customTitle != nil {
            Button("Reset Tab Title") {
                resetWorkspaceTabTitle(workspaceID: workspaceID, tabID: tab.id)
            }
        }

        Button("Close Tab", role: .destructive) {
            closeWorkspaceTab(workspaceID: workspaceID, tabID: tab.id)
        }
    }

    private func beginTabRename(_ tab: WorkspaceTabState, displayTitle: String? = nil) {
        clearTabHoverState(for: tab.id)
        renamingTabID = tab.id
        renameDraftTitle = displayTitle ?? workspaceTabDisplayTitle(for: tab)
    }

    private func commitTabRename(workspaceID: UUID, tabID: UUID) {
        guard let workspace = store.state.workspacesByID[workspaceID],
              let tab = workspace.tab(id: tabID) else {
            cancelTabRenameAndRestoreFocus()
            return
        }

        let trimmedTitle = renameDraftTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedTitle.isEmpty == false else {
            renameDraftTitle = tab.displayTitle
            cancelTabRenameAndRestoreFocus()
            return
        }

        _ = store.send(.setWorkspaceTabCustomTitle(workspaceID: workspaceID, tabID: tabID, title: trimmedTitle))
        cancelTabRenameAndRestoreFocus()
    }

    private func resetWorkspaceTabTitle(workspaceID: UUID, tabID: UUID) {
        _ = store.send(.setWorkspaceTabCustomTitle(workspaceID: workspaceID, tabID: tabID, title: nil))
        if renamingTabID == tabID {
            cancelTabRenameAndRestoreFocus()
        }
    }

    private func closeWorkspaceTab(workspaceID: UUID, tabID: UUID) {
        clearTabHoverState(for: tabID)
        if renamingTabID == tabID {
            cancelTabRename()
        }
        guard let workspace = store.state.workspacesByID[workspaceID],
              let tab = workspace.tab(id: tabID) else {
            pendingWorkspaceTabClose = nil
            return
        }

        let closeAssessment = WorkspaceTabCloseConfirmation.assess(
            tab: tab,
            shouldBypassConfirmation: shouldBypassInteractiveConfirmation
        ) { panelID in
            // An agent that finished its turn does not ask, although its
            // process still runs; one that is mid-turn always asks.
            sessionRuntimeStore.agentCloseReadiness(panelID: panelID).terminalCloseAssessment {
                terminalRuntimeRegistry.terminalCloseConfirmationAssessment(panelID: panelID)
            }
        } localDocumentCloseConfirmationState: { panelID in
            webPanelRuntimeRegistry.localDocumentCloseConfirmationState(panelID: panelID)
        }

        // Closing a task space's only tab asks about its task, in place of
        // the tab's own confirmation. A save in progress still refuses.
        let taskSpaceCloseAsker = TaskSpaceCloseAsker.live(sessionRuntimeStore: sessionRuntimeStore)
        if shouldBypassInteractiveConfirmation == false,
           workspace.tabIDs.count <= 1,
           closeAssessment.allowsDestructiveConfirmation,
           let answer = taskSpaceCloseAsker.ask(
               closingWorkspaceID: workspaceID,
               warning: { closeAssessment.requiresConfirmation ? closeAssessment.confirmationMessage : nil }
           ) {
            pendingWorkspaceTabClose = nil
            if answer.choice != nil,
               store.send(.closeWorkspaceTab(workspaceID: workspaceID, tabID: tabID), source: .ui("workspace_tab_close")) {
                taskSpaceCloseAsker.taskSpaceClosed(answer)
            }
            return
        }

        guard closeAssessment.requiresConfirmation else {
            pendingWorkspaceTabClose = nil
            _ = store.send(
                .closeWorkspaceTab(workspaceID: workspaceID, tabID: tabID),
                source: .ui("workspace_tab_close")
            )
            return
        }

        pendingWorkspaceTabClose = PendingWorkspaceTabClose(
            workspaceID: workspaceID,
            tabID: tabID,
            assessment: closeAssessment
        )
    }

    private func cancelTabRename() {
        renamingTabID = nil
        renameDraftTitle = ""
    }

    private func cancelTabRenameAndRestoreFocus() {
        cancelTabRename()
        scheduleWorkspaceSlotFocusRestore()
    }

    private func scheduleWorkspaceSlotFocusRestore() {
        guard let workspaceID = selectedWorkspace?.id else { return }
        terminalRuntimeContext?.scheduleWorkspaceFocusRestore(
            workspaceID: workspaceID,
            avoidStealingKeyboardFocus: false
        )
    }

    private func pruneTransientTabRenameState() {
        guard let renamingTabID else { return }
        guard let workspace = selectedWorkspace,
              workspace.tabsByID[renamingTabID] != nil else {
            cancelTabRename()
            return
        }
    }

    private func prunePendingWorkspaceTabCloseState() {
        guard let pendingWorkspaceTabClose else { return }
        guard let workspace = store.state.workspacesByID[pendingWorkspaceTabClose.workspaceID],
              workspace.tab(id: pendingWorkspaceTabClose.tabID) != nil else {
            self.pendingWorkspaceTabClose = nil
            return
        }
    }

    private var pendingWorkspaceTabCloseBinding: Binding<Bool> {
        Binding(
            get: { pendingWorkspaceTabClose != nil },
            set: { isPresented in
                if !isPresented {
                    pendingWorkspaceTabClose = nil
                }
            }
        )
    }

    private var shouldBypassInteractiveConfirmation: Bool {
        let processInfo = ProcessInfo.processInfo
        return AutomationConfig.shouldBypassInteractiveConfirmation(
            arguments: processInfo.arguments,
            environment: processInfo.environment
        )
    }

    private func confirmWorkspaceTabClose(_ closeTarget: PendingWorkspaceTabClose) {
        pendingWorkspaceTabClose = nil
        _ = store.send(
            .closeWorkspaceTab(workspaceID: closeTarget.workspaceID, tabID: closeTarget.tabID),
            source: .ui("workspace_tab_close_confirmation")
        )
    }

    private func clearTabHoverState(for tabID: UUID) {
        if hoveredTabID == tabID {
            hoveredTabID = nil
        }
        if hoveredTabCloseButtonID == tabID {
            hoveredTabCloseButtonID = nil
        }
    }

    private func workspaceTabFrameMeasurement(tabID: UUID) -> some View {
        GeometryReader { geometry in
            Color.clear.preference(
                key: WorkspaceTabFramePreferenceKey.self,
                value: [
                    tabID: geometry.frame(in: .named(WorkspaceTabStripCoordinateSpace.name))
                ]
            )
        }
    }

    nonisolated static func workspaceTabDragActivationExceeded(translation: CGSize) -> Bool {
        abs(translation.width) >= workspaceTabDragActivationDistance
    }

    nonisolated static func workspaceTabDragUpdateShouldProceed(
        activeTabID: UUID?,
        tabID: UUID,
        translation: CGSize
    ) -> Bool {
        activeTabID == tabID || workspaceTabDragActivationExceeded(translation: translation)
    }

    nonisolated static func pointerMovementWithinTapTolerance(translation: CGSize) -> Bool {
        let distanceSquared = (translation.width * translation.width) + (translation.height * translation.height)
        return distanceSquared < (workspaceTabDragActivationDistance * workspaceTabDragActivationDistance)
    }

    private func updateWorkspaceTabDrag(
        workspaceID: UUID,
        orderedTabIDs: [UUID],
        tabID: UUID,
        sourceIndex: Int,
        value: PointerInteractionValue
    ) {
        let baseMetadata = workspaceTabDragLogMetadata(
            workspaceID: workspaceID,
            tabID: tabID,
            sourceIndex: sourceIndex,
            value: value
        )
        if renamingTabID != nil {
            ToasttyLog.info(
                "workspace tab drag ignored",
                category: .input,
                metadata: baseMetadata.merging(["reason": "renaming-tab"], uniquingKeysWith: { _, new in new })
            )
            return
        }
        if workspaceID != selectedWorkspace?.id {
            ToasttyLog.info(
                "workspace tab drag ignored",
                category: .input,
                metadata: baseMetadata.merging(["reason": "inactive-workspace"], uniquingKeysWith: { _, new in new })
            )
            return
        }
        guard Self.workspaceTabDragUpdateShouldProceed(
            activeTabID: activeTabDrag?.tabID,
            tabID: tabID,
            translation: value.translation
        ) else {
            let activeDragIsForCurrentTab = activeTabDrag?.tabID == tabID
            ToasttyLog.info(
                "workspace tab drag below activation threshold",
                category: .input,
                metadata: baseMetadata.merging(
                    [
                        "activeDragIsForCurrentTab": "\(activeDragIsForCurrentTab)",
                        "activationDistance": "\(Self.workspaceTabDragActivationDistance)",
                        "translationWidthMagnitude": "\(abs(value.translation.width))",
                    ],
                    uniquingKeysWith: { _, new in new }
                )
            )
            return
        }

        clearTabHoverState(for: tabID)

        var dragState = activeTabDrag
        if dragState?.tabID != tabID {
            let startPointerX = (measuredWorkspaceTabFramesByID[tabID]?.minX ?? 0) + value.startLocation.x
            dragState = WorkspaceTabDragState(
                tabID: tabID,
                sourceIndex: sourceIndex,
                startPointerX: startPointerX,
                translationWidth: value.translation.width,
                targetIndex: sourceIndex
            )
            ToasttyLog.info(
                "workspace tab drag activated",
                category: .input,
                metadata: baseMetadata.merging(
                    [
                        "startPointerX": "\(startPointerX)",
                        "orderedTabCount": "\(orderedTabIDs.count)",
                    ],
                    uniquingKeysWith: { _, new in new }
                )
            )
        } else {
            dragState?.translationWidth = value.translation.width
        }

        let pointerX = (dragState?.startPointerX ?? value.location.x) + value.translation.width
        let targetIndex = Self.workspaceTabReorderTargetIndex(
            orderedTabIDs: orderedTabIDs,
            measuredFramesByID: measuredWorkspaceTabFramesByID,
            draggedTabID: tabID,
            pointerX: pointerX
        ) ?? sourceIndex
        let previousTargetIndex = dragState?.targetIndex
        dragState?.targetIndex = targetIndex
        activeTabDrag = dragState
        if previousTargetIndex != targetIndex {
            ToasttyLog.info(
                "workspace tab drag target changed",
                category: .input,
                metadata: baseMetadata.merging(
                    [
                        "pointerX": "\(pointerX)",
                        "targetIndex": "\(targetIndex)",
                        "previousTargetIndex": previousTargetIndex.map(String.init) ?? "nil",
                    ],
                    uniquingKeysWith: { _, new in new }
                )
            )
        }
    }

    private func finishWorkspaceTabInteraction(
        workspaceID: UUID,
        tabID: UUID,
        value: PointerInteractionValue
    ) {
        if activeTabDrag?.tabID == tabID {
            ToasttyLog.info(
                "workspace tab drag finishing",
                category: .input,
                metadata: workspaceTabDragLogMetadata(workspaceID: workspaceID, tabID: tabID, sourceIndex: nil, value: value)
            )
            finishWorkspaceTabDrag(workspaceID: workspaceID)
            return
        }

        guard activeTabDrag == nil else { return }
        guard Self.pointerMovementWithinTapTolerance(translation: value.translation) else { return }
        ToasttyLog.info(
            "workspace tab pointer ended as tap",
            category: .input,
            metadata: workspaceTabDragLogMetadata(workspaceID: workspaceID, tabID: tabID, sourceIndex: nil, value: value)
        )
        selectWorkspaceTab(workspaceID: workspaceID, tabID: tabID)
    }

    private func finishWorkspaceTabDrag(workspaceID: UUID) {
        guard let activeTabDrag else { return }
        cancelWorkspaceTabDrag()

        guard activeTabDrag.targetIndex != activeTabDrag.sourceIndex else {
            ToasttyLog.info(
                "workspace tab drag finished without reorder",
                category: .input,
                metadata: [
                    "workspaceID": workspaceID.uuidString,
                    "tabID": activeTabDrag.tabID.uuidString,
                    "sourceIndex": "\(activeTabDrag.sourceIndex)",
                    "targetIndex": "\(activeTabDrag.targetIndex)",
                    "translationWidth": "\(activeTabDrag.translationWidth)",
                ]
            )
            return
        }
        ToasttyLog.info(
            "workspace tab drag committing reorder",
            category: .input,
            metadata: [
                "workspaceID": workspaceID.uuidString,
                "tabID": activeTabDrag.tabID.uuidString,
                "sourceIndex": "\(activeTabDrag.sourceIndex)",
                "targetIndex": "\(activeTabDrag.targetIndex)",
                "translationWidth": "\(activeTabDrag.translationWidth)",
            ]
        )
        _ = store.send(
            .moveWorkspaceTab(
                workspaceID: workspaceID,
                fromIndex: activeTabDrag.sourceIndex,
                toIndex: activeTabDrag.targetIndex
            )
        )
    }

    private func selectWorkspaceTab(workspaceID: UUID, tabID: UUID) {
        if renamingTabID != nil {
            cancelTabRename()
        }
        _ = store.sendNavigation(.selectWorkspaceTab(workspaceID: workspaceID, tabID: tabID))
    }

    private func beginWorkspaceTabInteraction(tabID: UUID) {
        guard let activeTabDrag else { return }
        ToasttyLog.info(
            "workspace tab stale drag cancelled on new pointer sequence",
            category: .input,
            metadata: [
                "newTabID": tabID.uuidString,
                "activeTabID": activeTabDrag.tabID.uuidString,
                "sourceIndex": "\(activeTabDrag.sourceIndex)",
                "targetIndex": "\(activeTabDrag.targetIndex)",
                "translationWidth": "\(activeTabDrag.translationWidth)",
            ]
        )
        cancelWorkspaceTabDrag()
    }

    private func cancelWorkspaceTabDrag() {
        activeTabDrag = nil
    }

    private func workspaceTabDragLogMetadata(
        workspaceID: UUID,
        tabID: UUID,
        sourceIndex: Int?,
        value: PointerInteractionValue
    ) -> [String: String] {
        var metadata: [String: String] = [
            "workspaceID": workspaceID.uuidString,
            "tabID": tabID.uuidString,
            "startLocation": DraggableInteractionLog.pointDescription(value.startLocation),
            "location": DraggableInteractionLog.pointDescription(value.location),
            "translation": DraggableInteractionLog.sizeDescription(value.translation),
        ]
        if let sourceIndex {
            metadata["sourceIndex"] = "\(sourceIndex)"
        }
        if let activeTabDrag {
            metadata["activeTabID"] = activeTabDrag.tabID.uuidString
            metadata["activeSourceIndex"] = "\(activeTabDrag.sourceIndex)"
            metadata["activeTargetIndex"] = "\(activeTabDrag.targetIndex)"
            metadata["activeTranslationWidth"] = "\(activeTabDrag.translationWidth)"
        }
        if let measuredFrame = measuredWorkspaceTabFramesByID[tabID] {
            metadata["measuredFrame"] = DraggableInteractionLog.rectDescription(measuredFrame)
        }
        return metadata
    }

    private func pruneTransientTabDragState() {
        guard let workspace = selectedWorkspace else {
            measuredWorkspaceTabFramesByID = [:]
            cancelWorkspaceTabDrag()
            return
        }

        measuredWorkspaceTabFramesByID = measuredWorkspaceTabFramesByID.filter { workspace.tabsByID[$0.key] != nil }
        if let activeTabDrag,
           workspace.tabsByID[activeTabDrag.tabID] == nil {
            cancelWorkspaceTabDrag()
        }
    }

    private func consumePendingWorkspaceTabRenameRequestIfNeeded() {
        guard let request = store.consumePendingWorkspaceTabRenameRequest(windowID: windowID),
              let workspace = selectedWorkspace,
              workspace.id == request.workspaceID,
              let tab = workspace.tab(id: request.tabID) else {
            return
        }

        beginTabRename(tab)
    }

    private func consumePendingWorkspaceTabCloseRequestIfNeeded() {
        guard let request = store.consumePendingWorkspaceTabCloseRequest(windowID: windowID),
              store.state.workspacesByID[request.workspaceID]?.tab(id: request.tabID) != nil else {
            return
        }

        closeWorkspaceTab(workspaceID: request.workspaceID, tabID: request.tabID)
    }

    private func renameTextFieldAccessibilityID(for tabID: UUID) -> String {
        "workspace.tab.rename.\(tabID.uuidString)"
    }

    private func topBarButton(
        title: String,
        systemImage: String? = nil,
        active: Bool,
        action: @escaping () -> Void
    ) -> some View {
        styledTopBarButton(active: active, action: action) {
            HStack(spacing: 4) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(active ? ToastyTheme.accent : ToastyTheme.inactiveText)
                }
                Text(title)
                    .font(ToastyTheme.fontSubtext)
                    .foregroundStyle(active ? ToastyTheme.primaryText : ToastyTheme.inactiveText)
            }
        }
    }

    private func styledTopBarButton<Label: View>(
        active: Bool,
        action: @escaping () -> Void,
        @ViewBuilder label: () -> Label
    ) -> some View {
        Button(action: action) {
            TopBarButtonChrome(highlighted: active) {
                label()
            }
        }
        .buttonStyle(.plain)
    }

    /// Top bar button for momentary actions (e.g. split). Briefly flashes the "active"
    /// styling (accent icon, light text, elevated background) while pressed, then fades back.
    /// This intentionally bypasses `styledTopBarButton` and uses `TopBarFlashButtonStyle`.
    private func topBarFlashButton<Icon: View>(
        @ViewBuilder icon: @escaping (_ isHighlighted: Bool) -> Icon,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            // Placeholder label — TopBarFlashButtonStyle renders the actual content.
            Color.clear.frame(width: 0, height: 0)
        }
        .buttonStyle(TopBarFlashButtonStyle(icon: icon))
    }

    private func topBarFlashTextButton(
        title: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
        }
        .buttonStyle(TopBarFlashTextButtonStyle())
    }
}

private struct WorkspaceSplitResizeContext: Equatable {
    let tabID: UUID
    let focusedPanelModeActive: Bool
    let splitNodeIDs: [UUID]

    init(tab: WorkspaceTabState) {
        tabID = tab.id
        focusedPanelModeActive = tab.focusedPanelModeActive
        splitNodeIDs = tab.layoutTree.allSplitInfos.map(\.nodeID)
    }
}

@MainActor
final class WorkspaceSplitResizeCoordinator: ObservableObject {
    private struct HoveredDivider: Equatable {
        let workspaceID: UUID
        let tabID: UUID
        let nodeID: UUID
    }

    private struct ActiveDrag: Equatable {
        let workspaceID: UUID
        let tabID: UUID
        let nodeID: UUID
        let orientation: SplitOrientation
        let startRatio: Double
        let adjustedPrimaryDimension: Double
        var currentRatio: Double
    }

    @Published private var hoveredDivider: HoveredDivider?
    @Published private var activeDrag: ActiveDrag?

    func begin(
        workspaceID: UUID,
        tabID: UUID,
        nodeID: UUID,
        orientation: SplitOrientation,
        startRatio: Double,
        adjustedPrimaryDimension: Double
    ) {
        let clampedStartRatio = LayoutNode.clampedSplitRatio(
            startRatio,
            adjustedPrimaryDimension: adjustedPrimaryDimension
        )
        activeDrag = ActiveDrag(
            workspaceID: workspaceID,
            tabID: tabID,
            nodeID: nodeID,
            orientation: orientation,
            startRatio: clampedStartRatio,
            adjustedPrimaryDimension: adjustedPrimaryDimension,
            currentRatio: clampedStartRatio
        )
        hoveredDivider = HoveredDivider(workspaceID: workspaceID, tabID: tabID, nodeID: nodeID)
        logDiagnostic(
            "begin",
            workspaceID: workspaceID,
            tabID: tabID,
            nodeID: nodeID,
            orientation: orientation,
            metadata: [
                "startRatio": Self.ratioDescription(startRatio),
                "clampedStartRatio": Self.ratioDescription(clampedStartRatio),
                "adjustedPrimaryDimension": Self.dimensionDescription(adjustedPrimaryDimension),
            ]
        )
    }

    func update(translation: CGSize) {
        guard var drag = activeDrag else {
            logDiagnostic(
                "update-ignored-no-active-drag",
                metadata: ["translation": Self.sizeDescription(translation)]
            )
            return
        }
        let previousRatio = drag.currentRatio
        drag.currentRatio = WorkspaceView.splitDividerRatio(
            startRatio: drag.startRatio,
            translation: translation,
            orientation: drag.orientation,
            adjustedPrimaryDimension: drag.adjustedPrimaryDimension
        )
        activeDrag = drag
        logDiagnostic(
            "update",
            drag: drag,
            metadata: [
                "previousRatio": Self.ratioDescription(previousRatio),
                "currentRatio": Self.ratioDescription(drag.currentRatio),
                "translation": Self.sizeDescription(translation),
            ]
        )
    }

    func end(workspaceID: UUID, tabID: UUID, nodeID: UUID) -> Double? {
        guard let drag = activeDrag,
              drag.workspaceID == workspaceID,
              drag.tabID == tabID,
              drag.nodeID == nodeID else {
            logDiagnostic(
                "end-rejected-mismatch",
                workspaceID: workspaceID,
                tabID: tabID,
                nodeID: nodeID,
                metadata: activeDrag.map { activeDrag in
                    [
                        "activeWorkspaceID": activeDrag.workspaceID.uuidString,
                        "activeTabID": activeDrag.tabID.uuidString,
                        "activeNodeID": activeDrag.nodeID.uuidString,
                    ]
                } ?? ["activeDrag": "nil"]
            )
            return nil
        }

        activeDrag = nil
        guard abs(drag.currentRatio - drag.startRatio) > LayoutNode.splitRatioChangeEpsilon else {
            logDiagnostic(
                "end-rejected-unchanged",
                drag: drag,
                metadata: [
                    "ratioDelta": Self.ratioDescription(abs(drag.currentRatio - drag.startRatio)),
                    "epsilon": Self.ratioDescription(LayoutNode.splitRatioChangeEpsilon),
                ]
            )
            return nil
        }
        logDiagnostic(
            "end-commit",
            drag: drag,
            metadata: [
                "ratioDelta": Self.ratioDescription(abs(drag.currentRatio - drag.startRatio)),
            ]
        )
        return drag.currentRatio
    }

    func updateHover(workspaceID: UUID, tabID: UUID, nodeID: UUID, hovering: Bool) {
        if hovering {
            hoveredDivider = HoveredDivider(workspaceID: workspaceID, tabID: tabID, nodeID: nodeID)
            return
        }

        clearHover(workspaceID: workspaceID, tabID: tabID, nodeID: nodeID)
    }

    func ratioOverrides(workspaceID: UUID, tabID: UUID) -> [UUID: Double] {
        guard let activeDrag,
              activeDrag.workspaceID == workspaceID,
              activeDrag.tabID == tabID else {
            return [:]
        }
        return [activeDrag.nodeID: activeDrag.currentRatio]
    }

    func isHighlighted(workspaceID: UUID, tabID: UUID, nodeID: UUID) -> Bool {
        let hoverMatches = hoveredDivider?.workspaceID == workspaceID &&
            hoveredDivider?.tabID == tabID &&
            hoveredDivider?.nodeID == nodeID
        let dragMatches = activeDrag?.workspaceID == workspaceID &&
            activeDrag?.tabID == tabID &&
            activeDrag?.nodeID == nodeID
        return hoverMatches || dragMatches
    }

    func isDragging(workspaceID: UUID, tabID: UUID) -> Bool {
        activeDrag?.workspaceID == workspaceID && activeDrag?.tabID == tabID
    }

    func reconcile(
        workspaceID: UUID,
        tabID: UUID,
        layoutTree: LayoutNode,
        focusedPanelModeActive: Bool
    ) {
        if let hoveredDivider,
           hoveredDivider.workspaceID == workspaceID,
           hoveredDivider.tabID == tabID,
           (focusedPanelModeActive || layoutTree.findSubtree(nodeID: hoveredDivider.nodeID) == nil) {
            clearHover(workspaceID: workspaceID, tabID: tabID, nodeID: hoveredDivider.nodeID)
        }

        guard let activeDrag,
              activeDrag.workspaceID == workspaceID,
              activeDrag.tabID == tabID,
              (focusedPanelModeActive || layoutTree.findSubtree(nodeID: activeDrag.nodeID) == nil) else {
            return
        }

        logDiagnostic(
            "reconcile-cancel",
            drag: activeDrag,
            metadata: [
                "focusedPanelModeActive": "\(focusedPanelModeActive)",
                "nodeExists": "\(layoutTree.findSubtree(nodeID: activeDrag.nodeID) != nil)",
            ]
        )
        cancelIfMatching(workspaceID: workspaceID, tabID: tabID, nodeID: activeDrag.nodeID)
    }

    func clearHover(workspaceID: UUID? = nil, tabID: UUID? = nil, nodeID: UUID? = nil) {
        guard let hoveredDivider,
              Self.matches(
                  hoveredDivider: hoveredDivider,
                  workspaceID: workspaceID,
                  tabID: tabID,
                  nodeID: nodeID
              ) else {
            return
        }

        logDiagnostic(
            "clear-hover",
            workspaceID: hoveredDivider.workspaceID,
            tabID: hoveredDivider.tabID,
            nodeID: hoveredDivider.nodeID
        )
        self.hoveredDivider = nil
    }

    func cancelIfMatching(workspaceID: UUID, tabID: UUID, nodeID: UUID? = nil) {
        if let activeDrag,
           activeDrag.workspaceID == workspaceID,
           activeDrag.tabID == tabID,
           (nodeID == nil || activeDrag.nodeID == nodeID) {
            logDiagnostic(
                "cancel-active-drag",
                drag: activeDrag,
                metadata: ["requestedNodeID": nodeID?.uuidString ?? "nil"]
            )
            self.activeDrag = nil
        }

        clearHover(workspaceID: workspaceID, tabID: tabID, nodeID: nodeID)
    }

    private static func matches(
        hoveredDivider: HoveredDivider,
        workspaceID: UUID?,
        tabID: UUID?,
        nodeID: UUID?
    ) -> Bool {
        (workspaceID == nil || hoveredDivider.workspaceID == workspaceID) &&
            (tabID == nil || hoveredDivider.tabID == tabID) &&
            (nodeID == nil || hoveredDivider.nodeID == nodeID)
    }

    private func logDiagnostic(
        _ phase: String,
        drag: ActiveDrag,
        metadata: [String: String] = [:]
    ) {
        logDiagnostic(
            phase,
            workspaceID: drag.workspaceID,
            tabID: drag.tabID,
            nodeID: drag.nodeID,
            orientation: drag.orientation,
            metadata: metadata.merging(
                [
                    "startRatio": Self.ratioDescription(drag.startRatio),
                    "currentRatio": Self.ratioDescription(drag.currentRatio),
                    "adjustedPrimaryDimension": Self.dimensionDescription(drag.adjustedPrimaryDimension),
                ],
                uniquingKeysWith: { current, _ in current }
            )
        )
    }

    private func logDiagnostic(
        _ phase: String,
        workspaceID: UUID? = nil,
        tabID: UUID? = nil,
        nodeID: UUID? = nil,
        orientation: SplitOrientation? = nil,
        metadata: [String: String] = [:]
    ) {
        guard CursorDiagnostics.enabled else { return }

        var metadata = metadata
        metadata["phase"] = phase
        metadata["workspaceID"] = workspaceID?.uuidString ?? "nil"
        metadata["tabID"] = tabID?.uuidString ?? "nil"
        metadata["nodeID"] = nodeID?.uuidString ?? "nil"
        metadata["orientation"] = orientation?.rawValue ?? "nil"
        metadata["hoveredWorkspaceID"] = hoveredDivider?.workspaceID.uuidString ?? "nil"
        metadata["hoveredTabID"] = hoveredDivider?.tabID.uuidString ?? "nil"
        metadata["hoveredNodeID"] = hoveredDivider?.nodeID.uuidString ?? "nil"
        metadata["activeDragWorkspaceID"] = activeDrag?.workspaceID.uuidString ?? "nil"
        metadata["activeDragTabID"] = activeDrag?.tabID.uuidString ?? "nil"
        metadata["activeDragNodeID"] = activeDrag?.nodeID.uuidString ?? "nil"
        ToasttyLog.info(
            "workspace split resize diagnostic",
            category: .input,
            metadata: metadata
        )
    }

    private static func ratioDescription(_ ratio: Double) -> String {
        String(format: "%.6f", ratio)
    }

    private static func dimensionDescription(_ dimension: Double) -> String {
        String(format: "%.1f", dimension)
    }

    private static func sizeDescription(_ size: CGSize) -> String {
        String(format: "%.1fx%.1f", size.width, size.height)
    }
}

private struct RightAuxPanelResizeLayer: View {
    let workspaceID: UUID
    let workspaceTabID: UUID
    let targetWidth: CGFloat
    let primaryContentWidth: CGFloat
    let height: CGFloat
    let appIsActive: Bool
    let resize: LiveColumnResize
    @ObservedObject var store: AppStore

    @State private var hovered = false
    @State private var dragging = false

    var body: some View {
        ZStack(alignment: .topLeading) {
            BoundaryResizeHandleVisual(
                highlighted: highlighted,
                appIsActive: appIsActive,
                width: WorkspaceView.rightAuxPanelResizeHandleHairlineWidth
            )
            .frame(
                width: WorkspaceView.rightAuxPanelResizeHandleHitWidth,
                height: height,
                alignment: .topLeading
            )
            .position(x: primaryContentWidth, y: height / 2)
            .allowsHitTesting(false)

            BoundaryInteractionOverlay(descriptors: [boundaryDescriptor])
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .zIndex(WorkspaceView.boundaryInteractionOverlayZIndex)
        }
        .onDisappear {
            releaseInteraction()
        }
    }

    private var boundaryDescriptor: BoundaryInteractionDescriptor {
        let column = ResizingColumn.rightPanel(workspaceID: workspaceID, tabID: workspaceTabID)
        let availableWidth = primaryContentWidth + targetWidth
        return BoundaryInteractionDescriptor(
            id: boundaryID,
            hitFrame: WorkspaceView.rightAuxPanelResizeHandleFrame(
                primaryContentWidth: primaryContentWidth,
                height: height
            ),
            visualFrame: CGRect(
                x: primaryContentWidth - (WorkspaceView.rightAuxPanelResizeHandleHairlineWidth / 2),
                y: 0,
                width: WorkspaceView.rightAuxPanelResizeHandleHairlineWidth,
                height: height
            ),
            axis: .vertical,
            cursor: .resizeLeftRight,
            accessibilityLabel: "Resize Right Panel",
            accessibilityIdentifier: "right-panel.resize",
            metadata: [
                "workspaceID": workspaceID.uuidString,
                "workspaceTabID": workspaceTabID.uuidString,
                "targetWidth": String(format: "%.1f", targetWidth),
            ],
            coalescesDragUpdates: true,
            onBegan: { _ in
                resize.begin(column, width: targetWidth)
                updateInteraction(dragging: true)
            },
            onChanged: { value in
                resize.update(column, translation: value.translation.width, availableWidth: availableWidth)
            },
            onEnded: { value in
                if let width = resize.finish(column, translation: value.translation.width, availableWidth: availableWidth),
                   store.state.workspacesByID[workspaceID]?.resolvedSelectedTabID == workspaceTabID {
                    _ = store.send(.setRightAuxPanelWidth(workspaceID: workspaceID, width: width))
                }
                updateInteraction(dragging: false)
            },
            onCancelled: { _ in
                resize.cancel(column)
                updateInteraction(dragging: false)
            },
            onHoverChanged: { hovering in
                updateInteraction(hovered: hovering)
            }
        )
    }

    private var boundaryID: String {
        "right-panel.resize.\(workspaceID.uuidString).\(workspaceTabID.uuidString)"
    }

    private var highlighted: Bool {
        hovered || dragging
    }
}

private extension RightAuxPanelResizeLayer {

    func updateInteraction(
        hovered: Bool? = nil,
        dragging: Bool? = nil
    ) {
        self.hovered = hovered ?? self.hovered
        self.dragging = dragging ?? self.dragging
    }

    func releaseInteraction() {
        guard hovered || dragging else { return }

        DispatchQueue.main.async {
            hovered = false
            dragging = false
        }
    }
}

private struct BrowserTitleIconView: View {
    let image: NSImage?
    let fallbackSymbolName: String
    let tintColor: Color
    let size: CGFloat

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
            } else {
                Image(systemName: fallbackSymbolName)
                    .font(.system(size: size - 2, weight: .medium))
                    .foregroundStyle(tintColor.opacity(0.82))
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
    }
}

private struct PendingWorkspaceTabClose: Identifiable {
    let workspaceID: UUID
    let tabID: UUID
    let assessment: WorkspaceTabCloseConfirmationAssessment

    var id: UUID { tabID }
}

private struct FocusModeViewportChrome: View {
    let fillOpacity: Double

    init(fillOpacity: Double = 0.03) {
        self.fillOpacity = fillOpacity
    }

    /// Approximate macOS window corner geometry so the glow hugs the
    /// rounded window frame instead of fighting the system mask.
    private static let windowCornerRadius: CGFloat = 10

    var body: some View {
        let color = ToastyTheme.focusModeAccent
        let shape = RoundedRectangle(cornerRadius: Self.windowCornerRadius, style: .continuous)
        shape
            .fill(color.opacity(fillOpacity))
            .overlay {
                // Soft inner glow — blurred stroke clipped to bounds
                shape
                    .stroke(color.opacity(0.5), lineWidth: 5)
                    .blur(radius: 4)
            }
            .overlay {
                // Crisp thin edge on top of the glow
                shape
                    .strokeBorder(color.opacity(0.6), lineWidth: 1)
            }
            .accessibilityHidden(true)
    }
}

/// Draws its content again each time the task board publishes, which it
/// does for a change of the task records, the pull request answers, the
/// merges, or a task's stage.
private struct WorkspaceHeaderBoardObserver<Content: View>: View {
    @ObservedObject var board: TaskBoardStore
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
    }
}

/// Observes the task board, so that a task's new title, from its agent
/// session's name, redraws the top bar's title. A task space's title is a
/// button that opens the task's details.
private struct WorkspaceHeaderTitleText: View {
    let workspace: WorkspaceState?
    @ObservedObject var taskBoard: TaskBoardStore
    let sessionRuntimeStore: SessionRuntimeStore
    /// The window's workspaces, for the sidebar's order of child tasks.
    var windowWorkspaceIDs: [UUID] = []
    var openTask: (UUID) -> Void = { _ in }
    var showTaskInTasksView: (UUID) -> Void = { _ in }

    var body: some View {
        let title = workspace.map { workspace in
            WorkspaceView.workspaceHeaderTitle(
                for: workspace,
                taskBoard: taskBoard,
                registry: sessionRuntimeStore.sessionRegistry
            )
        } ?? ""
        Group {
            if let taskID = workspace?.taskID,
               taskBoard.coordinator?.records.record(id: taskID) != nil {
                WorkspaceHeaderTaskTitleButton(
                    title: title,
                    taskID: taskID,
                    taskBoard: taskBoard,
                    windowWorkspaceIDs: windowWorkspaceIDs,
                    openTask: openTask,
                    showInTasksView: { showTaskInTasksView(taskID) }
                )
                // Another task's button starts closed, also when the
                // workspace changes while this one's details are open.
                .id(taskID)
            } else {
                Text(title)
                    .font(ToastyTheme.fontTitle)
                    .foregroundStyle(ToastyTheme.primaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    // The title column stops at `workspaceTitleMaxWidth`; a
                    // long task title shows in full on hover.
                    .help(title)
                    .accessibilityIdentifier("topbar.workspace.title")
            }
        }
        // When the tabs leave the title column less room than the ▾ needs,
        // the column clips it short of the first tab, leaving room for the
        // hover fill around the title.
        .frame(maxWidth: .infinity, alignment: .leading)
        .clipShape(Rectangle().inset(by: -6))
    }
}

private struct WorkspaceHeaderLayout: Layout {
    // Subview order: title, unread summary slot, tab strip, trailing controls.
    let tabCount: Int
    let titleSpacing: CGFloat
    let trailingSpacing: CGFloat
    let tabSpacing: CGFloat
    let tabAccessoryWidth: CGFloat
    let tabAccessorySpacing: CGFloat

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache _: inout ()
    ) -> CGSize {
        guard subviews.count == 4 else {
            assertionFailure("WorkspaceHeaderLayout expected title, unread summary, tabs, and trailing controls")
            return .zero
        }

        let titleSize = subviews[0].sizeThatFits(.unspecified)
        let unreadSummarySize = subviews[1].sizeThatFits(.unspecified)
        let tabsSize = subviews[2].sizeThatFits(
            ProposedViewSize(width: nil, height: ToastyTheme.topBarHeight)
        )
        // Keep the trailing top-bar controls measured inside the visible bar.
        // Plain buttons in the hidden titlebar region can otherwise report a
        // taller hit target than the visible chrome, which leaks active fills
        // above the intended button bounds.
        let trailingSize = subviews[3].sizeThatFits(
            ProposedViewSize(width: nil, height: ToastyTheme.topBarHeight)
        )
        let titleColumnWidth = min(
            WorkspaceView.workspaceHeaderTitleColumnPreferredWidth(
                titleWidth: titleSize.width,
                unreadSummaryWidth: unreadSummarySize.width
            ),
            ToastyTheme.workspaceTitleMaxWidth
        )
        let titleColumnHeight = titleSize.height +
            (unreadSummarySize.height > 0 ? ToastyTheme.topBarUnreadSummaryTopSpacing : 0) +
            unreadSummarySize.height
        let width = if let proposedWidth = proposal.width, proposedWidth.isFinite {
            proposedWidth
        } else {
            titleColumnWidth +
                titleSpacing + tabsSize.width + trailingSpacing + trailingSize.width
        }

        return CGSize(
            width: width,
            height: max(ToastyTheme.topBarHeight, titleColumnHeight, trailingSize.height, ToastyTheme.workspaceTabHeight)
        )
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal _: ProposedViewSize,
        subviews: Subviews,
        cache _: inout ()
    ) {
        guard subviews.count == 4 else {
            assertionFailure("WorkspaceHeaderLayout expected title, unread summary, tabs, and trailing controls")
            return
        }

        let titleSize = subviews[0].sizeThatFits(.unspecified)
        let unreadSummarySize = subviews[1].sizeThatFits(.unspecified)
        let trailingSize = subviews[3].sizeThatFits(
            ProposedViewSize(width: nil, height: bounds.height)
        )
        let trailingX = max(bounds.minX, bounds.maxX - trailingSize.width)
        let titleColumnPreferredWidth = WorkspaceView.workspaceHeaderTitleColumnPreferredWidth(
            titleWidth: titleSize.width,
            unreadSummaryWidth: unreadSummarySize.width
        )
        let titleColumnWidth = WorkspaceView.resolvedWorkspaceTitleWidth(
            preferredWidth: titleColumnPreferredWidth,
            availableWidth: bounds.width,
            trailingWidth: trailingSize.width,
            tabCount: tabCount,
            titleSpacing: titleSpacing,
            trailingSpacing: trailingSpacing,
            tabSpacing: tabSpacing,
            tabAccessoryWidth: tabAccessoryWidth,
            tabAccessorySpacing: tabAccessorySpacing,
            titleMaxWidth: ToastyTheme.workspaceTitleMaxWidth
        )
        let titleHeight = min(bounds.height, titleSize.height)
        let titleY = bounds.minY + WorkspaceView.workspaceHeaderTitleOriginY(
            boundsHeight: bounds.height,
            titleHeight: titleHeight
        )

        subviews[0].place(
            at: CGPoint(x: bounds.minX, y: titleY),
            anchor: .topLeading,
            proposal: ProposedViewSize(width: titleColumnWidth, height: titleHeight)
        )

        let unreadSummaryY = WorkspaceView.workspaceHeaderUnreadSummaryOriginY(
            titleOriginY: titleY,
            titleHeight: titleHeight,
            spacing: ToastyTheme.topBarUnreadSummaryTopSpacing
        )
        let unreadSummaryHeight = min(
            unreadSummarySize.height,
            max(0, bounds.maxY - unreadSummaryY)
        )
        subviews[1].place(
            at: CGPoint(x: bounds.minX, y: unreadSummaryY),
            anchor: .topLeading,
            proposal: ProposedViewSize(width: titleColumnWidth, height: unreadSummaryHeight)
        )

        let tabsX = bounds.minX + titleColumnWidth + titleSpacing
        let tabsMaxX = max(tabsX, trailingX - trailingSpacing)
        let tabsAvailableWidth = max(0, tabsMaxX - tabsX)
        let tabsWidth = WorkspaceView.resolvedWorkspaceTabStripWidth(
            availableWidth: tabsAvailableWidth,
            tabCount: tabCount,
            spacing: tabSpacing,
            trailingAccessoryWidth: tabAccessoryWidth,
            trailingAccessorySpacing: tabAccessorySpacing
        )

        subviews[2].place(
            at: CGPoint(x: tabsX, y: bounds.maxY),
            anchor: .bottomLeading,
            proposal: ProposedViewSize(width: tabsWidth, height: ToastyTheme.topBarHeight)
        )

        let trailingHeight = min(bounds.height, trailingSize.height)
        let trailingY = bounds.minY + ((bounds.height - trailingHeight) / 2)

        subviews[3].place(
            at: CGPoint(x: trailingX, y: trailingY),
            anchor: .topLeading,
            proposal: ProposedViewSize(width: trailingSize.width, height: trailingHeight)
        )
    }
}

private struct WorkspaceTabStripLayout: Layout {
    let spacing: CGFloat
    let accessorySpacing: CGFloat

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache _: inout ()
    ) -> CGSize {
        guard !subviews.isEmpty else { return .zero }

        let height = ToastyTheme.topBarHeight
        let tabCount = max(subviews.count - 1, 0)
        let accessoryWidth = subviews.last?.sizeThatFits(.unspecified).width ?? 0
        let idealWidth = WorkspaceView.workspaceTabIdealTotalWidth(
            tabCount: tabCount,
            spacing: spacing,
            trailingAccessoryWidth: accessoryWidth,
            trailingAccessorySpacing: accessorySpacing
        )
        let minimumWidth = WorkspaceView.workspaceTabMinimumTotalWidth(
            tabCount: tabCount,
            spacing: spacing,
            trailingAccessoryWidth: accessoryWidth,
            trailingAccessorySpacing: accessorySpacing
        )

        guard let proposedWidth = proposal.width, proposedWidth.isFinite else {
            return CGSize(width: idealWidth, height: height)
        }

        return CGSize(width: min(max(proposedWidth, minimumWidth), idealWidth), height: height)
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal _: ProposedViewSize,
        subviews: Subviews,
        cache _: inout ()
    ) {
        guard !subviews.isEmpty else { return }

        let tabCount = max(subviews.count - 1, 0)
        let accessorySubview = subviews.last
        let accessorySize = accessorySubview?.sizeThatFits(.unspecified) ?? .zero
        let tabWidth = WorkspaceView.resolvedWorkspaceTabWidth(
            availableWidth: bounds.width,
            tabCount: tabCount,
            spacing: spacing,
            trailingAccessoryWidth: accessorySize.width,
            trailingAccessorySpacing: accessorySpacing
        )
        var nextX = bounds.minX

        for subview in subviews.dropLast() {
            subview.place(
                at: CGPoint(x: nextX, y: bounds.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: tabWidth, height: bounds.height)
            )
            nextX += tabWidth + spacing
        }

        guard let accessorySubview else { return }

        let accessoryX = nextX + (tabCount > 0 ? accessorySpacing : 0)
        let visibleTabHeight = min(bounds.height, ToastyTheme.workspaceTabHeight)
        let visibleTabMinY = bounds.maxY - visibleTabHeight
        let accessoryY = visibleTabMinY + ((visibleTabHeight - accessorySize.height) / 2)

        accessorySubview.place(
            at: CGPoint(x: accessoryX, y: accessoryY),
            anchor: .topLeading,
            proposal: ProposedViewSize(width: accessorySize.width, height: accessorySize.height)
        )
    }
}

private enum WorkspaceTabStripCoordinateSpace {
    static let name = "workspace-tabs.strip"
}

private struct WorkspaceTabFramePreferenceKey: PreferenceKey {
    static let defaultValue: [UUID: CGRect] = [:]

    static func reduce(value: inout [UUID: CGRect], nextValue: () -> [UUID: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, next in next })
    }
}

struct WorkspaceAgentTopBarModel: Equatable {
    static let addAgentsTitle = "Get Started…"

    struct Action: Equatable, Identifiable {
        let profileID: String
        let title: String
        let helpText: String

        var id: String { profileID }
    }

    let actions: [Action]
    let showsTopBarButtons: Bool
    private let hasConfiguredAgentProfiles: Bool

    var showsAddAgentsButton: Bool {
        hasConfiguredAgentProfiles == false
    }

    init(
        catalog: AgentCatalog,
        profileShortcutRegistry: ProfileShortcutRegistry
    ) {
        hasConfiguredAgentProfiles = catalog.profiles.isEmpty == false
        showsTopBarButtons = catalog.showsTopBarButtons
        guard catalog.showsTopBarButtons else {
            actions = []
            return
        }

        actions = catalog.profiles.map { profile in
            let helpTextBase = "Run \(profile.displayName)"
            let helpText = profileShortcutRegistry.chord(
                for: .agentProfileLaunch(profileID: profile.id)
            ).map { "\(helpTextBase) (\($0.symbolLabel))" } ?? helpTextBase

            return Action(
                profileID: profile.id,
                title: profile.displayName,
                helpText: helpText
            )
        }
    }
}

private struct SelectedWorkspaceUnreadSignature: Equatable {
    let workspaceID: UUID
    let seenUnreadPanelIDs: Set<UUID>
}

private struct SelectedWorkspaceTabSignature: Equatable {
    let workspaceID: UUID
    let tabID: UUID
}

private struct TerminalLiveTitleDisplayConfiguration {
    let liveTitleModel: TerminalLiveTitleModel
    let fallbackTitle: String
    let displayTitleForLiveTitle: (String) -> String
}

private struct TerminalLiveTitleDisplayScope<Content: View>: View {
    @ObservedObject var liveTitleModel: TerminalLiveTitleModel
    let fallbackTitle: String
    let displayTitleForLiveTitle: (String) -> String
    @ViewBuilder let content: (String) -> Content

    var body: some View {
        content(liveTitleModel.title.map(displayTitleForLiveTitle) ?? fallbackTitle)
    }
}

private struct TerminalLiveTitleText: View {
    @ObservedObject var liveTitleModel: TerminalLiveTitleModel
    let fallbackTitle: String
    let displayTitleForLiveTitle: (String) -> String
    let font: Font
    let textColor: Color

    var body: some View {
        Text(liveTitleModel.title.map(displayTitleForLiveTitle) ?? fallbackTitle)
            .font(font)
            .foregroundStyle(textColor)
            .lineLimit(1)
            .truncationMode(.tail)
    }
}

/// Keep the active side panels in the two most recently viewed workspace tabs.
@MainActor @Observable
private final class WarmRightPanelHosts {
    struct Host: Hashable {
        let tabID: UUID
        let panelID: UUID
    }

    @ObservationIgnored private var mostRecent: [Host] = []
    private var retained: Set<Host> = []

    func visit(_ host: Host) {
        // A workspace tab shows one side panel at a time. Replacing it must
        // leave the other workspace tab's attachment warm.
        mostRecent.removeAll { $0.tabID == host.tabID || $0.panelID == host.panelID }
        mostRecent.insert(host, at: 0)
        if mostRecent.count > 2 { mostRecent.removeLast() }

        let nextRetained = Set(mostRecent)
        if retained != nextRetained { retained = nextRetained }
    }

    func contains(_ host: Host) -> Bool { retained.contains(host) }
}

private struct SlotPlacementView: View {
    let placement: LayoutSlotPlacement
    let workspaceID: UUID
    let tab: WorkspaceTabState
    let isWorkspaceSelected: Bool
    let isTabSelected: Bool
    let isTerminalPresented: Bool
    @ObservedObject var store: AppStore
    @ObservedObject var terminalProfileStore: TerminalProfileStore
    @ObservedObject var terminalRuntimeRegistry: TerminalRuntimeRegistry
    let terminalLiveTitleStore: TerminalLiveTitleStore
    @ObservedObject var sessionRuntimeStore: SessionRuntimeStore
    @ObservedObject var webPanelRuntimeRegistry: WebPanelRuntimeRegistry
    let focusedPanelCommandController: FocusedPanelCommandController
    let terminalRuntimeContext: TerminalWindowRuntimeContext?
    let windowFontPoints: Double
    let windowMarkdownTextScale: Double
    let focusedPanelID: UUID?
    let appIsActive: Bool
    let unfocusedSplitStyle: GhosttyUnfocusedSplitStyle
    let terminalShortcutNumbersByPanelID: [UUID: Int]
    let panelSessionStatusesByPanelID: [UUID: WorkspaceSessionStatus]
    let panelFlashOverlayOpacity: Double

    var body: some View {
        Group {
            if let panelState = tab.panels[placement.panelID] {
                PanelCardView(
                    workspaceID: workspaceID,
                    panelID: placement.panelID,
                    panelState: panelState,
                    isWorkspaceSelected: isWorkspaceSelected,
                    isTabSelected: isTabSelected,
                    isTerminalPresented: isTerminalPresented,
                    focusedPanelID: focusedPanelID,
                    hasUnreadNotification: tab.unreadPanelIDs.contains(placement.panelID),
                    panelSessionStatus: panelSessionStatusesByPanelID[placement.panelID],
                    shortcutNumber: terminalShortcutNumbersByPanelID[placement.panelID],
                    windowFontPoints: windowFontPoints,
                    windowMarkdownTextScale: windowMarkdownTextScale,
                    appIsActive: appIsActive,
                    chromeContext: .mainSplit,
                    unfocusedSplitStyle: unfocusedSplitStyle,
                    panelFlashOverlayOpacity: panelFlashOverlayOpacity,
                    store: store,
                    terminalProfileStore: terminalProfileStore,
                    terminalRuntimeRegistry: terminalRuntimeRegistry,
                    terminalLiveTitleStore: terminalLiveTitleStore,
                    sessionRuntimeStore: sessionRuntimeStore,
                    webPanelRuntimeRegistry: webPanelRuntimeRegistry,
                    focusedPanelCommandController: focusedPanelCommandController,
                    terminalRuntimeContext: terminalRuntimeContext
                )
            } else {
                Color.clear
            }
        }
        // Slot containers stay keyed by stable slot identity so topology changes
        // do not remount the panel host for an existing slot.
        .id(placement.slotID)
        .frame(
            width: CGFloat(placement.frame.width),
            height: CGFloat(placement.frame.height),
            alignment: .topLeading
        )
        .offset(
            x: CGFloat(placement.frame.minX),
            y: CGFloat(placement.frame.minY)
        )
    }
}

struct PanelCardView: View {
    let workspaceID: UUID
    let panelID: UUID
    let panelState: PanelState
    let isWorkspaceSelected: Bool
    let isTabSelected: Bool
    let isTerminalPresented: Bool
    let focusedPanelID: UUID?
    let hasUnreadNotification: Bool
    let panelSessionStatus: WorkspaceSessionStatus?
    let shortcutNumber: Int?
    let windowFontPoints: Double
    let windowMarkdownTextScale: Double
    let appIsActive: Bool
    let chromeContext: PanelCardChromeContext
    let unfocusedSplitStyle: GhosttyUnfocusedSplitStyle
    let panelFlashOverlayOpacity: Double
    @ObservedObject var store: AppStore
    @ObservedObject var terminalProfileStore: TerminalProfileStore
    @ObservedObject var terminalRuntimeRegistry: TerminalRuntimeRegistry
    let terminalLiveTitleStore: TerminalLiveTitleStore
    @ObservedObject var sessionRuntimeStore: SessionRuntimeStore
    let webPanelRuntimeRegistry: WebPanelRuntimeRegistry
    let focusedPanelCommandController: FocusedPanelCommandController
    let terminalRuntimeContext: TerminalWindowRuntimeContext?
    @State private var isHovered = false
    @State private var isCloseButtonHovered = false

    private var isFocused: Bool {
        // Only the selected workspace may present a focused terminal host.
        // Hidden-but-mounted workspaces still render for background runtime
        // updates, but they must not retain keyboard focus or route shortcuts.
        isWorkspaceSelected && isTabSelected && focusedPanelID == panelID
    }

    private var isWebPanelOnScreen: Bool {
        isWorkspaceSelected && isTabSelected &&
            webPanelRuntimeRegistry.isPanelOnScreen(panelID, in: workspaceID)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            panelHeader

            switch panelState {
            case .terminal(let terminalState):
                if let terminalRuntimeContext {
                    if isWorkspaceSelected, isTabSelected,
                       store.state.workspacesByID[workspaceID]?.taskID != nil,
                       let coordinator = sessionRuntimeStore.taskCoordinator {
                        TaskMergePromptDraftBanner(panelID: panelID, coordinator: coordinator)
                        TaskQueuedDraftBanner(panelID: panelID, coordinator: coordinator)
                    }
                    // The coordinator's chat covers its terminal, which
                    // stays mounted and keeps running under it.
                    let coveredByChat = coordinatorController?.coversTerminal(panelID: panelID) == true
                    let isPresented = isTerminalPresented && !coveredByChat
                    TerminalPanelHostView(
                        workspaceID: workspaceID,
                        panelID: panelID,
                        hostState: TerminalPanelHostState(terminalState: terminalState),
                        focused: isFocused && isPresented,
                        isPresented: isPresented,
                        windowFontPoints: windowFontPoints,
                        runtimeContext: terminalRuntimeContext
                    )
                    .allowsHitTesting(coveredByChat == false)
                    .accessibilityHidden(coveredByChat)
                    .overlay {
                        if coveredByChat {
                            coordinatorChatCover
                        }
                    }
                    .overlay {
                        if isWorkspaceSelected,
                           focusedPanelID != nil,
                           !isFocused,
                           unfocusedSplitStyle.fillOverlayOpacity > 0 {
                            Rectangle()
                                .fill(unfocusedSplitStyle.fillColor.color)
                                .opacity(unfocusedSplitStyle.fillOverlayOpacity)
                                .allowsHitTesting(false)
                        }
                    }
                    .overlay {
                        if panelFlashOverlayOpacity > 0 {
                            Rectangle()
                                .fill(ToastyTheme.accent.opacity(0.16 * panelFlashOverlayOpacity))
                                .overlay {
                                    Rectangle()
                                        .stroke(
                                            ToastyTheme.accent.opacity(0.9 * panelFlashOverlayOpacity),
                                            lineWidth: 1.5
                                        )
                                }
                                .allowsHitTesting(false)
                        }
                    }
                    .frame(
                        maxWidth: .infinity,
                        maxHeight: .infinity,
                        alignment: .topLeading
                    )
                } else {
                    Color.clear
                }

            case .web(let webState):
                webPanelBody(state: webState)
            }
        }
        .background(ToastyTheme.surfaceBackground)
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(ToastyTheme.hairline)
                .frame(width: 1)
        }
        .overlay(alignment: .trailing) {
            Rectangle()
                .fill(ToastyTheme.hairline)
                .frame(width: 1)
        }
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(ToastyTheme.hairline)
                .frame(height: 1)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .contentShape(Rectangle())
        .onTapGesture {
            store.sendNavigation(.focusPanel(workspaceID: workspaceID, panelID: panelID))
        }
        .onHover(perform: updateHoverState)
        .onChange(of: appIsActive) { _, nextValue in
            if nextValue == false {
                isHovered = false
                isCloseButtonHovered = false
            }
        }
    }

    private var panelHeader: some View {
        HStack(spacing: 8) {
            if showsTerminalHeaderSearch {
                panelHeaderLeadingItems

                panelHeaderTitle
                    .frame(minWidth: 0, alignment: .leading)

                Spacer(minLength: 0)

                TerminalPanelHeaderSearchBar(
                    terminalRuntimeRegistry: terminalRuntimeRegistry,
                    panelID: panelID,
                    isActivePanel: isFocused
                )
                .layoutPriority(1)

                panelHeaderTrailingContent
            } else if let localDocumentRuntime {
                panelHeaderLeadingItems

                panelHeaderTitle
                    .frame(minWidth: 0, alignment: .leading)

                Spacer(minLength: 0)

                LocalDocumentPanelHeaderSearchRegion(
                    panelID: panelID,
                    runtime: localDocumentRuntime,
                    isActivePanel: isFocused,
                    activatePanel: {
                        _ = store.sendNavigation(.focusPanel(workspaceID: workspaceID, panelID: panelID))
                    }
                )

                panelHeaderTrailingContent
            } else if shortcutLabel != nil {
                panelHeaderLeadingItems

                panelHeaderTitle
                    .frame(maxWidth: .infinity, alignment: .leading)

                panelHeaderTrailingContent
            } else {
                panelHeaderLeadingItems

                panelHeaderTitle
                    .frame(maxWidth: .infinity, alignment: .leading)

                panelHeaderTrailingContent
            }
        }
        .frame(
            maxWidth: .infinity,
            minHeight: PanelHeaderSearchLayout.headerHeight,
            maxHeight: PanelHeaderSearchLayout.headerHeight,
            alignment: .leading
        )
        .padding(.horizontal, PanelHeaderSearchLayout.horizontalPadding)
        .background(panelHeaderBackgroundColor)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(panelHeaderDividerColor)
                .frame(height: panelHeaderDividerHeight)
        }
        .contextMenu {
            if let terminalAllowsAgentReads {
                TerminalAgentReadMenuItems(
                    allowsAgentReads: terminalAllowsAgentReads,
                    setAllowsAgentReads: setTerminalAllowsAgentReads,
                    closePanel: closePanelFromHeaderMenu
                )
            }
        }
    }

    @ViewBuilder
    private var panelHeaderLeadingItems: some View {
        let indicatorState = panelHeaderIndicatorState
        if indicatorState != .hidden {
            SessionStatusIndicator(state: indicatorState, size: 8, lineWidth: 1.4)
        }

        if let terminalProfileBadge, showsProfileBadgeInHeader {
            profileBadge(terminalProfileBadge)
        }
    }

    private var panelHeaderTitle: some View {
        HStack(spacing: 6) {
            if let browserTitleIconImage {
                BrowserTitleIconView(
                    image: browserTitleIconImage,
                    fallbackSymbolName: "globe",
                    tintColor: panelTitleTextColor,
                    size: 14
                )
            }

            panelHeaderTitleText
        }
        .accessibilityIdentifier("panel.header.title.\(panelID.uuidString)")
    }

    @ViewBuilder
    private var panelHeaderTitleText: some View {
        switch panelState {
        case .terminal:
            TerminalLiveTitleText(
                liveTitleModel: terminalLiveTitleStore.model(for: panelID),
                fallbackTitle: panelLabel,
                displayTitleForLiveTitle: { liveTitle in
                    coordinatorPanelTitle ?? TerminalDisplayTitleResolver.panelHeaderTitle(
                        panelState: panelState,
                        liveTerminalTitle: liveTitle,
                        panelSessionStatus: panelSessionStatus
                    )
                },
                font: panelTitleFont,
                textColor: panelTitleTextColor
            )

        case .web:
            Text(panelLabel)
                .font(panelTitleFont)
                .foregroundStyle(panelTitleTextColor)
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }

    private var panelLabel: String {
        coordinatorPanelTitle ?? TerminalDisplayTitleResolver.panelHeaderTitle(
            panelState: panelState,
            liveTerminalTitle: nil,
            panelSessionStatus: panelSessionStatus
        )
    }

    /// The coordinator's terminal is named after it, not after the title
    /// its agent writes to the terminal.
    private var coordinatorPanelTitle: String? {
        isCoordinatorPanel ? AppState.coordinatorWorkspaceTitle : nil
    }

    private var isCoordinatorPanel: Bool {
        coordinatorController?.location?.panelID == panelID
    }

    private var terminalProfileBadge: TerminalProfileBadge? {
        guard case .terminal(let terminalState) = panelState,
              let profileBinding = terminalState.profileBinding else {
            return nil
        }

        if let profile = terminalProfileStore.catalog.profile(id: profileBinding.profileID) {
            return TerminalProfileBadge(label: profile.badgeLabel, isAvailable: true)
        }

        return TerminalProfileBadge(
            label: profileBinding.profileID,
            isAvailable: false
        )
    }

    private var shortcutLabel: String? {
        guard case .terminal = panelState else { return nil }
        guard let shortcutNumber else { return nil }
        return DisplayShortcutConfig.panelFocusShortcutLabel(for: shortcutNumber)
    }

    private var showsHoveredCloseAffordance: Bool {
        Self.showsHoveredCloseAffordance(
            appIsActive: appIsActive,
            isHovered: isHovered,
            chromeContext: chromeContext
        )
    }

    static func showsHoveredCloseAffordance(
        appIsActive: Bool,
        isHovered: Bool,
        chromeContext: PanelCardChromeContext
    ) -> Bool {
        appIsActive && isHovered && chromeContext != .rightAuxPanel
    }

    private var resolvedPanelHeaderTrailingAccessory: WorkspaceView.PanelHeaderTrailingAccessory {
        WorkspaceView.panelHeaderTrailingAccessory(
            shortcutLabel: shortcutLabel,
            isHovered: showsHoveredCloseAffordance
        )
    }

    private var browserTitleIconImage: NSImage? {
        guard case .web(let webState) = panelState,
              webState.definition == .browser else {
            return nil
        }
        return webPanelRuntimeRegistry.loadedBrowserRuntime(for: panelID)?.faviconImage
    }

    private var browserRuntime: BrowserPanelRuntime? {
        isWebPanelOnScreen
            ? webPanelRuntimeRegistry.browserRuntime(for: panelID)
            : webPanelRuntimeRegistry.loadedBrowserRuntime(for: panelID)
    }

    private var localDocumentRuntime: LocalDocumentPanelRuntime? {
        guard case .web(let webState) = panelState,
              webState.definition == .localDocument else {
            return nil
        }
        return isWebPanelOnScreen
            ? webPanelRuntimeRegistry.localDocumentRuntime(for: panelID)
            : webPanelRuntimeRegistry.loadedLocalDocumentRuntime(for: panelID)
    }

    private var scratchpadRuntime: ScratchpadPanelRuntime? {
        isWebPanelOnScreen
            ? webPanelRuntimeRegistry.scratchpadRuntime(
                for: panelID, requestSource: "PanelCardView", isEffectivelyVisible: true
            )
            : webPanelRuntimeRegistry.loadedScratchpadRuntime(for: panelID)
    }

    private var showsTerminalHeaderSearch: Bool {
        guard case .terminal = panelState else {
            return false
        }
        return terminalRuntimeRegistry.searchState(for: panelID)?.isPresented == true
    }

    private var showsProfileBadgeInHeader: Bool {
        guard terminalProfileBadge != nil else {
            return false
        }
        return showsTerminalHeaderSearch == false
    }

    private var panelTitleFont: Font {
        guard case .terminal = panelState else {
            return ToastyTheme.fontMonoHeader
        }
        return ToastyTheme.fontMonoTerminalSlotTitle
    }

    private var panelTitleTextColor: Color {
        guard case .terminal = panelState else {
            return ToastyTheme.primaryText
        }
        return appIsActive ? ToastyTheme.primaryText : ToastyTheme.primaryText.opacity(0.68)
    }

    private var panelHeaderDividerColor: Color {
        guard let terminalHeaderAppearance else {
            guard isFocused else {
                return ToastyTheme.hairline
            }
            return ToastyTheme.accent
        }

        return ToastyTheme.panelHeaderDividerColor(
            for: terminalHeaderAppearance.treatment,
            appIsActive: appIsActive
        )
    }

    private var panelHeaderBackgroundColor: Color {
        guard let terminalHeaderAppearance else {
            return ToastyTheme.elevatedBackground
        }

        return ToastyTheme.panelHeaderBackgroundColor(
            for: terminalHeaderAppearance.treatment,
            appIsActive: appIsActive
        )
    }

    private var panelHeaderDividerHeight: CGFloat {
        guard let terminalHeaderAppearance else {
            return 1
        }
        return CGFloat(terminalHeaderAppearance.dividerHeight)
    }

    private var panelHeaderIndicatorState: SessionStatusIndicatorState {
        terminalHeaderAppearance?.indicatorState ?? .hidden
    }

    private var terminalHeaderAppearance: PanelHeaderAppearance? {
        guard case .terminal = panelState else {
            return nil
        }

        return PanelHeaderAppearance.resolve(
            isFocused: isFocused,
            hasUnreadNotification: hasUnreadNotification,
            sessionStatusKind: panelSessionStatus?.status.kind
        )
    }

    @ViewBuilder
    private func webPanelBody(state: WebPanelState) -> some View {
        if state.definition == .browser, let browserRuntime {
            BrowserPanelView(
                panelID: panelID,
                webState: state,
                runtime: browserRuntime,
                isEffectivelyVisible: isWebPanelOnScreen,
                isActivePanel: isWebPanelOnScreen && isFocused,
                activatePanel: {
                    _ = store.sendNavigation(.focusPanel(workspaceID: workspaceID, panelID: panelID))
                },
                annotationSendCandidates: browserScreenshotSendCandidates,
                annotationSendAvailability: browserAnnotationSendAvailability(for:),
                sendAnnotationPayloadToAgent: sendBrowserAnnotationPayload(_:to:)
            )
            .frame(
                maxWidth: .infinity,
                maxHeight: .infinity,
                alignment: .topLeading
            )
        } else if state.definition == .localDocument, let localDocumentRuntime {
            LocalDocumentPanelView(
                webState: state,
                runtime: localDocumentRuntime,
                isEffectivelyVisible: isWebPanelOnScreen,
                isActivePanel: isWebPanelOnScreen && isFocused,
                textScale: windowMarkdownTextScale
            )
            .frame(
                maxWidth: .infinity,
                maxHeight: .infinity,
                alignment: .topLeading
            )
        } else if state.definition == .scratchpad, let scratchpadRuntime {
            ScratchpadPanelView(
                panelID: panelID,
                webState: state,
                runtime: scratchpadRuntime,
                isEffectivelyVisible: isWebPanelOnScreen,
                isActivePanel: isWebPanelOnScreen && isFocused,
                activatePanel: {
                    _ = store.sendNavigation(.focusPanel(workspaceID: workspaceID, panelID: panelID))
                },
                annotationSendCandidates: browserScreenshotSendCandidates,
                annotationSendAvailability: browserAnnotationSendAvailability(for:),
                sendAnnotationPayloadToAgent: sendBrowserAnnotationPayload(_:to:)
            )
            .frame(
                maxWidth: .infinity,
                maxHeight: .infinity,
                alignment: .topLeading
            )
        } else if state.definition == .browser || state.definition == .localDocument || state.definition == .scratchpad {
            Color.clear
        } else {
            webPanelPlaceholder(state: state)
        }
    }

    @ViewBuilder
    private func webPanelPlaceholder(state: WebPanelState) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(state.definition.defaultTitle)
                .font(ToastyTheme.fontMonoHeader)
                .foregroundStyle(ToastyTheme.primaryText)

            if let filePath = state.localDocument?.filePath {
                Text(filePath)
                    .font(ToastyTheme.fontWorkspaceSubtitle)
                    .foregroundStyle(ToastyTheme.mutedText)
                    .textSelection(.enabled)
            } else if let url = state.restorableURL {
                Text(url)
                    .font(ToastyTheme.fontWorkspaceSubtitle)
                    .foregroundStyle(ToastyTheme.mutedText)
                    .textSelection(.enabled)
            } else {
                Text("\(state.definition.defaultTitle) runtime not wired yet.")
                    .font(ToastyTheme.fontWorkspaceSubtitle)
                    .foregroundStyle(ToastyTheme.mutedText)
            }
        }
        .frame(
            maxWidth: .infinity,
            maxHeight: .infinity,
            alignment: .topLeading
        )
        .padding(18)
    }

    private func shortcutBadge(_ label: String) -> some View {
        Text(label)
            .font(ToastyTheme.fontShortcutBadge)
            .foregroundStyle(ToastyTheme.shortcutBadgeText)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(ToastyTheme.hairline, in: RoundedRectangle(cornerRadius: 3))
    }

    @ViewBuilder
    private var panelHeaderTrailingContent: some View {
        if let scratchpadTerminalBindingIndicatorState {
            ScratchpadTerminalBindingIndicator(
                state: scratchpadTerminalBindingIndicatorState,
                appIsActive: appIsActive,
                menuState: { self.scratchpadTerminalBindingIndicatorState },
                performAction: performScratchpadSessionHeaderAction(_:)
            )
            .fixedSize()
        }

        if let terminalAllowsAgentReads {
            TerminalReadActivityIndicator(
                model: terminalRuntimeRegistry.terminalReadActivityStore.model(for: panelID),
                allowsAgentReads: terminalAllowsAgentReads,
                appIsActive: appIsActive,
                shortcutNumberForSession: shortcutNumberForReaderSession,
                setAllowsAgentReads: setTerminalAllowsAgentReads,
                closePanel: closePanelFromHeaderMenu
            )
        }

        if let browserHeaderAccessory {
            browserHeaderAccessory
        }

        if case .web(let webState) = panelState, webState.definition == .scratchpad,
           let runtime = scratchpadRuntime {
            WebPanelAnnotationHeaderAccessory(
                panelID: panelID,
                runtime: runtime,
                canAnnotate: runtime.isAnnotationContentReady,
                sendCandidates: browserScreenshotSendCandidates,
                activatePanel: {
                    _ = store.sendNavigation(.focusPanel(workspaceID: workspaceID, panelID: panelID))
                },
                sendAvailability: browserAnnotationSendAvailability(for:),
                sendPayloadToAgent: sendBrowserAnnotationPayload(_:to:)
            )
        }

        if let scratchpadHeaderAccessory {
            scratchpadHeaderAccessory
        }

        if let coordinatorController, isCoordinatorPanel {
            // Dock, Terminal, then "…": the dock and the switch need the chat.
            // The switch hides itself for a direct session while the chat shows.
            if coordinatorController.chatIsAvailable {
                CoordinatorPanelDockButton(controller: coordinatorController)
                CoordinatorPanelModeToggle(
                    store: store,
                    controller: coordinatorController,
                    sessionRuntimeStore: sessionRuntimeStore
                )
            }
            CoordinatorPanelActionsButton(controller: coordinatorController)
        }

        switch resolvedPanelHeaderTrailingAccessory {
        case .closeButton:
            panelHeaderCloseButton
        case .badge(let label):
            shortcutBadge(label)
        case .empty:
            EmptyView()
        }
    }

    private var coordinatorController: CoordinatorController? {
        sessionRuntimeStore.taskCoordinator?.coordinatorController
    }

    /// The chat over the coordinator's terminal. On macOS 14 the shared
    /// transcript is not available, and the terminal shows.
    ///
    /// The chat is made only while it is on screen. A hidden workspace stays
    /// mounted, and the dock shows the same chat while this one is hidden:
    /// one view of the chat at a time keeps one composer for the keyboard.
    @ViewBuilder
    private var coordinatorChatCover: some View {
        if isWorkspaceSelected == false || isTabSelected == false {
            ConversationDesignTokens.background
        } else if #available(macOS 15.0, *), let coordinatorController, let chat = coordinatorController.chat,
           let location = coordinatorController.location {
            CoordinatorChatView(
                model: chat,
                controller: coordinatorController,
                sessionRuntimeStore: sessionRuntimeStore,
                board: sessionRuntimeStore.taskCoordinator?.board ?? .disabled,
                store: store,
                panelID: panelID,
                windowID: location.windowID,
                isOnScreen: isWorkspaceSelected && isTabSelected,
                hasPanelFocus: isFocused
            )
        }
    }

    /// Nil for non-terminal panels.
    private var terminalAllowsAgentReads: Bool? {
        guard case .terminal(let terminalState) = panelState else { return nil }
        return terminalState.allowsAgentReads
    }

    private func shortcutNumberForReaderSession(_ sessionID: String) -> Int? {
        guard let readerPanelID = sessionRuntimeStore.sessionRegistry.activeSession(sessionID: sessionID)?.panelID,
              let workspace = store.state.workspacesByID[workspaceID] else {
            return nil
        }
        return workspace.terminalShortcutNumbersByPanelID(
            limit: DisplayShortcutConfig.maxPanelFocusShortcutCount
        )[readerPanelID]
    }

    private func setTerminalAllowsAgentReads(_ allows: Bool) {
        _ = store.send(
            .setTerminalPanelAgentReadPolicy(panelID: panelID, policy: allows ? nil : .denied),
            source: .ui("panel_header_agent_reads")
        )
    }

    private func closePanelFromHeaderMenu() {
        _ = focusedPanelCommandController.closePanel(
            panelID: panelID,
            source: .ui("panel_header_menu_close"),
            confirmationPolicy: .interactive
        )
    }

    private var scratchpadTerminalBindingIndicatorState: ScratchpadTerminalBindingIndicatorState? {
        guard case .terminal = panelState,
              let workspace = store.state.workspacesByID[workspaceID],
              let owningTab = workspace.orderedTabs.first(where: { tab in
                  tab.panels[panelID] != nil &&
                      tab.layoutTree.slotContaining(panelID: panelID) != nil
              }) else {
            return nil
        }

        return Self.scratchpadTerminalBindingIndicatorState(
            for: panelID,
            in: owningTab,
            sessionRegistry: sessionRuntimeStore.sessionRegistry,
            defaultDocumentID: sessionRuntimeStore.sessionRegistry.activeSession(for: panelID).flatMap {
                store.preferredScratchpadDocumentID(sessionID: $0.sessionID)
            }
        )
    }

    private var panelHeaderCloseButton: some View {
        Button {
            _ = focusedPanelCommandController.closePanel(
                panelID: panelID,
                source: .ui("panel_header_close"),
                confirmationPolicy: .interactive
            )
        } label: {
            Image(systemName: "xmark")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(
                    isCloseButtonHovered
                        ? ToastyTheme.workspaceTabCloseButtonHover
                        : ToastyTheme.workspaceTabCloseButton
                )
                .frame(width: 16, height: 16)
                .background(
                    ToastyTheme.workspaceTabCloseBackground,
                    in: RoundedRectangle(cornerRadius: 4)
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Close Panel")
        .accessibilityIdentifier("panel.header.close.\(panelID.uuidString)")
        .help(ToasttyKeyboardShortcuts.closePanel.helpText("Close Panel"))
        .onHover { hovering in
            if hovering {
                isCloseButtonHovered = true
            } else if isCloseButtonHovered {
                isCloseButtonHovered = false
            }
        }
    }

    private var browserHeaderAccessory: BrowserPanelHeaderAccessory? {
        guard case .web(let webState) = panelState,
              webState.definition == .browser,
              let browserRuntime else {
            return nil
        }

        return BrowserPanelHeaderAccessory(
            panelID: panelID,
            webState: webState,
            runtime: browserRuntime,
            screenshotInsertCandidates: browserScreenshotSendCandidates,
            activatePanel: {
                _ = store.sendNavigation(.focusPanel(workspaceID: workspaceID, panelID: panelID))
            },
            insertScreenshotPathForAgent: insertBrowserScreenshotPath(_:to:),
            annotationSendAvailability: browserAnnotationSendAvailability(for:),
            sendAnnotationPayloadToAgent: sendBrowserAnnotationPayload(_:to:)
        )
    }

    private var scratchpadHeaderAccessory: ScratchpadHeaderAccessory? {
        guard chromeContext == .rightAuxPanel,
              case .web(let webState) = panelState,
              webState.definition == .scratchpad else {
            return nil
        }
        let bindingStatus = Self.scratchpadBindingStatus(
            for: webState.scratchpad?.sessionLink,
            sessionRegistry: sessionRuntimeStore.sessionRegistry
        )
        return ScratchpadHeaderAccessory(
            documentID: webState.scratchpad?.documentID,
            bindingLabel: bindingStatus.label,
            isBound: bindingStatus.isLiveBound,
            isDefault: bindingStatus.liveSessionID.map {
                store.defaultScratchpadPanel(sessionID: $0)?.panelID == panelID
            } ?? false,
            candidates: scratchpadBindCandidates,
            rebind: rebindScratchpad(to:),
            unbind: unbindScratchpad,
            makeDefault: makeScratchpadDefault,
            editDetails: editScratchpadDetails,
            exportToFile: exportScratchpadToFile(documentID:),
            openInBrowser: openScratchpadInBrowser(documentID:)
        )
    }

    private var scratchpadBindCandidates: [ScratchpadAgentBindCandidate] {
        guard let workspace = store.state.workspacesByID[workspaceID],
              let location = workspace.rightAuxPanelTabLocation(containingPanelID: panelID),
              let ownerTab = workspace.tab(id: location.mainTabID),
              case .web(let webState) = panelState,
              webState.definition == .scratchpad else {
            return []
        }

        return ScratchpadAgentBindCandidateBuilder.candidates(
            workspaceTab: ownerTab,
            sessionRegistry: sessionRuntimeStore.sessionRegistry,
            currentSessionID: Self.scratchpadBindingStatus(
                for: webState.scratchpad?.sessionLink,
                sessionRegistry: sessionRuntimeStore.sessionRegistry
            ).liveSessionID
        )
    }

    private var browserScreenshotSendCandidates: [BrowserScreenshotSendCandidate] {
        guard let workspace = store.state.workspacesByID[workspaceID],
              case .web(let webState) = panelState,
              webState.definition == .browser || webState.definition == .scratchpad else {
            return []
        }

        return BrowserScreenshotSendCandidateBuilder.candidates(
            workspace: workspace,
            browserPanelID: panelID,
            sessionRegistry: sessionRuntimeStore.sessionRegistry
        )
    }

    static func scratchpadBindingStatus(
        for sessionLink: ScratchpadSessionLink?,
        sessionRegistry: SessionRegistry
    ) -> ScratchpadBindingStatus {
        guard let sessionLink else {
            return .unbound
        }
        guard let activeSession = sessionRegistry.activeSession(sessionID: sessionLink.sessionID) else {
            return .unbound
        }
        let displayName = normalizedScratchpadBindingLabel(activeSession.displayTitleOverride)
            ?? normalizedScratchpadBindingLabel(sessionLink.displayTitle)
            ?? activeSession.agent.displayName
        return ScratchpadBindingStatus(
            label: "Bound to \(displayName)",
            liveSessionID: activeSession.sessionID
        )
    }

    static func scratchpadTerminalBindingIndicatorState(
        for panelID: UUID,
        in workspaceTab: WorkspaceTabState,
        sessionRegistry: SessionRegistry,
        defaultDocumentID: UUID? = nil
    ) -> ScratchpadTerminalBindingIndicatorState? {
        guard let currentSession = sessionRegistry.activeSession(for: panelID),
              currentSession.agent != .processWatch,
              workspaceTab.layoutTree.slotContaining(panelID: panelID) != nil,
              let terminalPanel = workspaceTab.panels[panelID],
              case .terminal = terminalPanel else {
            return nil
        }
        let mainPanels = workspaceTab.layoutTree.allSlotInfos.compactMap { slot -> (panelID: UUID, panelState: PanelState)? in
            guard let panelState = workspaceTab.panels[slot.panelID] else { return nil }
            return (slot.panelID, panelState)
        }
        let rightPanels = workspaceTab.rightAuxPanel.orderedTabs.map { ($0.panelID, $0.panelState) }
        var seenPanelIDs = Set<UUID>()
        let entries = (mainPanels + rightPanels).compactMap { panel -> ScratchpadTerminalBindingMenuEntry? in
            guard seenPanelIDs.insert(panel.panelID).inserted,
                  case .web(let webState) = panel.panelState,
                  webState.definition == .scratchpad,
                  let scratchpad = webState.scratchpad else {
                return nil
            }
            let owner = scratchpad.sessionLink.flatMap {
                sessionRegistry.activeSession(sessionID: $0.sessionID)
            }
            let isBound = owner?.sessionID == currentSession.sessionID
                && scratchpad.sessionLink?.sourcePanelID == panelID
            let ownerLabel: String?
            if let owner, isBound == false {
                ownerLabel = normalizedScratchpadBindingLabel(owner.displayTitleOverride)
                    ?? normalizedScratchpadBindingLabel(scratchpad.sessionLink?.displayTitle)
                    ?? owner.agent.displayName
            } else {
                ownerLabel = nil
            }
            return ScratchpadTerminalBindingMenuEntry(
                panelID: panel.panelID,
                documentID: scratchpad.documentID,
                title: normalizedScratchpadBindingLabel(webState.title) ?? WebPanelDefinition.scratchpad.defaultTitle,
                isBound: isBound,
                isDefault: isBound && scratchpad.documentID == defaultDocumentID,
                ownerLabel: ownerLabel,
                sessionLink: scratchpad.sessionLink
            )
        }
        let boundEntries = entries.filter(\.isBound)
        let resolvedEntries = entries.map { entry in
            ScratchpadTerminalBindingMenuEntry(
                panelID: entry.panelID,
                documentID: entry.documentID,
                title: entry.title,
                isBound: entry.isBound,
                isDefault: entry.isDefault || (entry.isBound && boundEntries.count == 1),
                ownerLabel: entry.ownerLabel,
                sessionLink: entry.sessionLink
            )
        }
        return ScratchpadTerminalBindingIndicatorState(
            context: ScratchpadSessionHeaderContext(
                sessionID: currentSession.sessionID,
                sourcePanelID: panelID,
                tabID: workspaceTab.id
            ),
            entries: resolvedEntries
        )
    }

    private static func normalizedScratchpadBindingLabel(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func insertBrowserScreenshotPath(
        _ fileURL: URL,
        to candidate: BrowserScreenshotSendCandidate
    ) -> Bool {
        let path = BrowserScreenshotAgentInsertionBuilder.insertionText(fileURL: fileURL)
        return terminalRuntimeRegistry.sendText(
            path,
            submit: false,
            panelID: candidate.panelID
        )
    }

    private func browserAnnotationSendAvailability(
        for candidate: BrowserScreenshotSendCandidate
    ) -> BrowserAnnotationSendAvailability {
        BrowserAnnotationSendGate.availability(
            for: sessionRuntimeStore.sessionRegistry.panelStatus(for: candidate.panelID)?.status.kind
        )
    }

    private func sendBrowserAnnotationPayload(
        _ payload: String,
        to candidate: BrowserScreenshotSendCandidate
    ) -> Bool {
        guard browserAnnotationSendAvailability(for: candidate).isAvailable else {
            return false
        }
        guard terminalRuntimeRegistry.sendText(
            payload,
            submit: true,
            panelID: candidate.panelID
        ) else {
            return false
        }
        _ = store.sendNavigation(.focusPanel(workspaceID: workspaceID, panelID: candidate.panelID))
        return true
    }

    private func rebindScratchpad(to candidate: ScratchpadAgentBindCandidate) {
        do {
            _ = try store.rebindScratchpadPanel(
                panelID: panelID,
                toSessionID: candidate.sessionID,
                sessionRuntimeStore: sessionRuntimeStore,
                documentStore: webPanelRuntimeRegistry.scratchpadDocumentStore
            )
        } catch {
            NSLog("Scratchpad rebind failed: \(error.localizedDescription)")
        }
    }

    private func unbindScratchpad() {
        do {
            _ = try store.unbindScratchpadPanel(
                panelID: panelID,
                documentStore: webPanelRuntimeRegistry.scratchpadDocumentStore
            )
        } catch {
            NSLog("Scratchpad unbind failed: \(error.localizedDescription)")
        }
    }

    private func makeScratchpadDefault() {
        do {
            _ = try store.makeScratchpadDefault(panelID: panelID, sessionRuntimeStore: sessionRuntimeStore)
        } catch {
            NSLog("Making Scratchpad default failed: \(error.localizedDescription)")
        }
    }

    private func performScratchpadSessionHeaderAction(_ request: ScratchpadSessionHeaderActionRequest) {
        do {
            switch request.action {
            case .setBinding(let scratchpadPanelID, let documentID, let expectedSessionLink, let isBound):
                try store.setScratchpadBindingFromSessionHeader(
                    panelID: scratchpadPanelID,
                    documentID: documentID,
                    expectedSessionLink: expectedSessionLink,
                    sessionID: request.context.sessionID,
                    sourcePanelID: request.context.sourcePanelID,
                    tabID: request.context.tabID,
                    isBound: isBound,
                    sessionRuntimeStore: sessionRuntimeStore,
                    documentStore: webPanelRuntimeRegistry.scratchpadDocumentStore
                )
            case .createScratchpad:
                _ = try store.createScratchpadFromSessionHeader(
                    sessionID: request.context.sessionID,
                    sourcePanelID: request.context.sourcePanelID,
                    tabID: request.context.tabID,
                    sessionRuntimeStore: sessionRuntimeStore,
                    documentStore: webPanelRuntimeRegistry.scratchpadDocumentStore
                )
            }
        } catch {
            NSLog("Scratchpad session binding action failed: \(error.localizedDescription)")
        }
    }

    private func editScratchpadDetails() {
        guard case .web(let webState) = panelState,
              let scratchpad = webState.scratchpad else { return }
        do {
            guard let document = try webPanelRuntimeRegistry.scratchpadDocumentStore.load(
                documentID: scratchpad.documentID
            ) else { return }
            let editor = ScratchpadDetailsEditor(title: document.title, purpose: document.purpose)
            guard let details = editor.present() else { return }
            _ = try store.updateScratchpadMetadata(
                panelID: panelID,
                title: details.title,
                purpose: details.purpose,
                expectedRevision: document.revision,
                documentStore: webPanelRuntimeRegistry.scratchpadDocumentStore
            )
        } catch {
            let alert = NSAlert()
            alert.messageText = "Unable to Save Scratchpad Details"
            alert.informativeText = error.localizedDescription
            alert.alertStyle = .warning
            alert.addButton(withTitle: "OK")
            alert.runModal()
        }
    }

    private func exportScratchpadToFile(documentID: UUID?) {
        guard let documentID else { return }
        let documentStore = webPanelRuntimeRegistry.scratchpadDocumentStore
        let documentTitle: String?
        do {
            documentTitle = try documentStore.load(documentID: documentID)?.title
        } catch {
            documentTitle = nil
        }

        let savePanel = NSSavePanel()
        savePanel.title = "Export Scratchpad"
        savePanel.nameFieldStringValue = ScratchpadDocumentExporter.defaultFileName(
            title: documentTitle,
            documentID: documentID
        )
        savePanel.allowedContentTypes = [.html]
        savePanel.canCreateDirectories = true

        guard savePanel.runModal() == .OK,
              let targetURL = savePanel.url else {
            return
        }

        do {
            _ = try ScratchpadDocumentExporter.export(
                documentID: documentID,
                documentStore: documentStore,
                to: targetURL
            )
        } catch {
            NSLog("Scratchpad export failed: \(error.localizedDescription)")
        }
    }

    private func openScratchpadInBrowser(documentID: UUID?) {
        guard let documentID else { return }

        do {
            let export = try ScratchpadDocumentExporter.exportToDefaultLocation(
                documentID: documentID,
                documentStore: webPanelRuntimeRegistry.scratchpadDocumentStore
            )
            NSWorkspace.shared.open(export.fileURL)
        } catch {
            NSLog("Scratchpad browser export failed: \(error.localizedDescription)")
        }
    }

    private func profileBadge(_ badge: TerminalProfileBadge) -> some View {
        Text(badge.label)
            .font(ToastyTheme.fontTerminalProfileBadge)
            .foregroundStyle(
                badge.isAvailable
                    ? ToastyTheme.terminalProfileBadgeText
                    : ToastyTheme.terminalProfileBadgeMissingText
            )
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                badge.isAvailable
                    ? ToastyTheme.terminalProfileBadgeBackground
                    : ToastyTheme.terminalProfileBadgeMissingBackground,
                in: Capsule()
            )
    }

    private func updateHoverState(_ hovering: Bool) {
        let nextHoverState = appIsActive && hovering
        isHovered = nextHoverState
        if nextHoverState == false {
            isCloseButtonHovered = false
        }
    }
}

/// A merge prompt that waits because a person typed in this agent's
/// terminal: the user can say the prompt is empty, or cancel the merge.
private struct TaskMergePromptDraftBanner: View {
    let panelID: UUID
    @ObservedObject var coordinator: TaskCoordinator
    @State private var confirmation: TaskMergePromptDraftNotice?
    @State private var confirmsSend = false
    @State private var problem: String?

    var body: some View {
        if let notice = coordinator.mergePromptDraftNotices[panelID] {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Merge waiting for the prompt")
                        .fontWeight(.semibold)
                        .foregroundStyle(ToastyTheme.primaryText)
                    Text(problem ?? "There may still be a draft in this terminal.")
                        .foregroundStyle(ToastyTheme.inactiveText)
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

                Button("Send Anyway") {
                    problem = nil
                    confirmation = notice
                    confirmsSend = true
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .fixedSize()
                .accessibilityIdentifier("task.merge-draft.send-anyway")

                Button("Cancel Merge") {
                    problem = nil
                    // Only the merge this banner is about.
                    guard coordinator.records.record(id: notice.taskID)?.mergePromptWait?.since == notice.requestedAt else {
                        return
                    }
                    do {
                        try coordinator.cancelMerge(taskID: notice.taskID)
                    } catch let error as TaskError {
                        problem = error.message
                    } catch {
                        problem = error.localizedDescription
                    }
                }
                .controlSize(.small)
                .fixedSize()
                .accessibilityIdentifier("task.merge-draft.cancel")
            }
            .font(.callout)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(ToastyTheme.sidebarTaskReviewMark.opacity(0.14))
            .onDisappear { problem = nil }
            .alert("Is the terminal prompt empty?", isPresented: $confirmsSend, presenting: confirmation) { notice in
                Button("Cancel", role: .cancel) {}
                Button("Send Merge Prompt") {
                    if coordinator.sendMergePromptAnyway(
                        taskID: notice.taskID, requestedAt: notice.requestedAt, typedAt: notice.typedAt
                    ) == false {
                        problem = "The prompt changed. Check it and try again."
                    }
                }
            } message: { _ in
                Text("Toastty types the merge prompt at the agent's prompt and presses Return.")
            }
        }
    }
}

private struct TaskQueuedDraftBanner: View {
    let panelID: UUID
    @ObservedObject var coordinator: TaskCoordinator
    @State private var confirmation: TaskQueuedDraftNotice.Confirmation?
    @State private var confirmsSend = false
    @State private var releaseWasRejected = false

    var body: some View {
        if let notice = coordinator.queuedDraftNotices[panelID] {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(notice.count == 1
                        ? "1 message waiting for the prompt"
                        : "\(notice.count) messages waiting for the prompt")
                        .fontWeight(.semibold)
                        .foregroundStyle(ToastyTheme.primaryText)
                    Text(releaseWasRejected
                        ? "The prompt changed. Check it and try again."
                        : "There may still be a draft in this terminal.")
                        .foregroundStyle(ToastyTheme.inactiveText)
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

                Button("Send Anyway") {
                    releaseWasRejected = false
                    confirmation = notice.confirmation
                    confirmsSend = true
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .fixedSize()
                .accessibilityIdentifier("task.queued-draft.send-anyway")
            }
            .font(.callout)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(ToastyTheme.sidebarTaskReviewMark.opacity(0.14))
            .onDisappear { releaseWasRejected = false }
            .alert("Is the terminal prompt empty?", isPresented: $confirmsSend, presenting: confirmation) { release in
                Button("Cancel", role: .cancel) {}
                Button("Send queued message") {
                    releaseWasRejected = !coordinator.releaseQueuedDraft(release)
                }
            } message: { _ in
                Text("Toastty will send the next queued message. The others will follow as the agent finishes each turn.")
            }
        }
    }
}

enum PanelCardChromeContext: Equatable {
    case mainSplit
    case rightAuxPanel
}

struct ScratchpadBindingStatus: Equatable {
    let label: String
    let liveSessionID: String?

    static let unbound = ScratchpadBindingStatus(label: "Unbound", liveSessionID: nil)

    var isLiveBound: Bool {
        liveSessionID != nil
    }
}

struct ScratchpadSessionHeaderContext: Equatable {
    let sessionID: String
    let sourcePanelID: UUID
    let tabID: UUID
}

enum ScratchpadSessionHeaderAction: Equatable {
    case setBinding(panelID: UUID, documentID: UUID, expectedSessionLink: ScratchpadSessionLink?, isBound: Bool)
    case createScratchpad
}

struct ScratchpadSessionHeaderActionRequest: Equatable {
    let context: ScratchpadSessionHeaderContext
    let action: ScratchpadSessionHeaderAction
}

struct ScratchpadTerminalBindingMenuEntry: Equatable {
    let panelID: UUID
    let documentID: UUID
    let title: String
    let isBound: Bool
    let isDefault: Bool
    let ownerLabel: String?
    let sessionLink: ScratchpadSessionLink?
}

struct ScratchpadTerminalBindingIndicatorState: Equatable {
    let context: ScratchpadSessionHeaderContext
    let entries: [ScratchpadTerminalBindingMenuEntry]

    var scratchpadPanelID: UUID? {
        entries.first(where: \.isDefault)?.panelID ?? entries.first(where: \.isBound)?.panelID
    }

    var boundCount: Int {
        entries.filter(\.isBound).count
    }

    var countLabel: String {
        boundCount > 1 ? String(boundCount) : ""
    }

    var helpText: String {
        guard boundCount > 0 else { return "Bind Scratchpads to This Session" }
        guard boundCount == 1, let entry = entries.first(where: \.isBound) else {
            return "Bound to \(boundCount) Scratchpads"
        }
        return entry.title == WebPanelDefinition.scratchpad.defaultTitle
            ? "Bound to Scratchpad"
            : "Bound to Scratchpad: \(entry.title)"
    }

    var accessibilityLabel: String {
        guard boundCount > 0 else { return "Scratchpad Bindings" }
        return boundCount > 1 ? "Bound to \(boundCount) Scratchpads" : "Bound to Scratchpad"
    }
}

private struct ScratchpadTerminalBindingIndicator: NSViewRepresentable {
    let state: ScratchpadTerminalBindingIndicatorState
    let appIsActive: Bool
    let menuState: () -> ScratchpadTerminalBindingIndicatorState?
    let performAction: (ScratchpadSessionHeaderActionRequest) -> Void

    func makeCoordinator() -> ScratchpadSessionHeaderMenuController {
        ScratchpadSessionHeaderMenuController()
    }

    func makeNSView(context: Context) -> ScratchpadSessionBindingMenuButton {
        let button = ScratchpadSessionBindingMenuButton()
        button.isBordered = false
        button.bezelStyle = .regularSquare
        button.imageScaling = .scaleProportionallyDown
        button.focusRingType = .none
        button.font = .systemFont(ofSize: 10, weight: .semibold)
        button.target = context.coordinator
        button.action = #selector(ScratchpadSessionHeaderMenuController.showMenu(_:))
        button.setAccessibilityRole(.menuButton)
        return button
    }

    func updateNSView(_ button: ScratchpadSessionBindingMenuButton, context: Context) {
        context.coordinator.menuState = menuState
        context.coordinator.performAction = performAction
        button.image = NSImage(systemSymbolName: "link", accessibilityDescription: nil)
        button.imagePosition = state.countLabel.isEmpty ? .imageOnly : .imageLeading
        button.title = state.countLabel
        let color = state.boundCount > 0 ? ToastyTheme.accent : ToastyTheme.mutedText
        button.contentTintColor = NSColor(appIsActive ? color : color.opacity(0.55))
        button.toolTip = state.helpText
        button.setAccessibilityLabel(state.accessibilityLabel)
        button.setAccessibilityHelp(state.helpText)
        if let scratchpadPanelID = state.scratchpadPanelID {
            button.setAccessibilityIdentifier("panel.header.scratchpad.bound.\(scratchpadPanelID.uuidString)")
        } else {
            button.setAccessibilityIdentifier("panel.header.scratchpad.binding.\(state.context.sourcePanelID.uuidString)")
        }
    }
}

@MainActor
final class ScratchpadSessionHeaderMenuController: NSObject {
    var menuState: (() -> ScratchpadTerminalBindingIndicatorState?)?
    var performAction: ((ScratchpadSessionHeaderActionRequest) -> Void)?

    func makeMenu() -> NSMenu? {
        guard let state = menuState?() else { return nil }
        return ScratchpadTerminalBindingMenuBuilder.menu(
            state: state,
            target: self,
            action: #selector(performScratchpadAction(_:))
        )
    }

    @objc func showMenu(_ sender: NSButton) {
        guard let menu = makeMenu() else { return }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 2), in: sender)
    }

    @objc private func performScratchpadAction(_ sender: NSMenuItem) {
        guard let payload = sender.representedObject as? ScratchpadSessionHeaderMenuPayload else { return }
        performAction?(payload.request)
    }
}

@MainActor
final class ScratchpadSessionBindingMenuButton: NSButton {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        refusesFirstResponder = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool { false }

    override func becomeFirstResponder() -> Bool { false }
}

final class ScratchpadSessionHeaderMenuPayload: NSObject {
    let request: ScratchpadSessionHeaderActionRequest

    init(request: ScratchpadSessionHeaderActionRequest) {
        self.request = request
    }
}

enum ScratchpadTerminalBindingMenuBuilder {
    static func menu(
        state: ScratchpadTerminalBindingIndicatorState,
        target: AnyObject?,
        action: Selector?
    ) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let heading = NSMenuItem(title: "Scratchpads in This Tab", action: nil, keyEquivalent: "")
        heading.isEnabled = false
        menu.addItem(heading)
        if state.entries.isEmpty {
            let emptyItem = NSMenuItem(title: "No Scratchpads in This Tab", action: nil, keyEquivalent: "")
            emptyItem.isEnabled = false
            menu.addItem(emptyItem)
        }
        for entry in state.entries {
            var title = entry.isDefault ? "\(entry.title) (default)" : entry.title
            if let ownerLabel = entry.ownerLabel { title += " — Move from \(ownerLabel)" }
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = target
            item.representedObject = ScratchpadSessionHeaderMenuPayload(request: ScratchpadSessionHeaderActionRequest(
                context: state.context,
                action: .setBinding(
                    panelID: entry.panelID, documentID: entry.documentID,
                    expectedSessionLink: entry.sessionLink, isBound: !entry.isBound
                )
            ))
            item.state = entry.isBound ? .on : .off
            item.isEnabled = true
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let newItem = NSMenuItem(title: "New Scratchpad", action: action, keyEquivalent: "")
        newItem.target = target
        newItem.representedObject = ScratchpadSessionHeaderMenuPayload(request: ScratchpadSessionHeaderActionRequest(
            context: state.context,
            action: .createScratchpad
        ))
        menu.addItem(newItem)
        return menu
    }
}

private struct ScratchpadHeaderAccessory: View {
    let documentID: UUID?
    let bindingLabel: String
    let isBound: Bool
    let isDefault: Bool
    let candidates: [ScratchpadAgentBindCandidate]
    let rebind: (ScratchpadAgentBindCandidate) -> Void
    let unbind: () -> Void
    let makeDefault: () -> Void
    let editDetails: () -> Void
    let exportToFile: (UUID?) -> Void
    let openInBrowser: (UUID?) -> Void

    var body: some View {
        HStack(spacing: 3) {
            ScratchpadBindingMenuChip(
                bindingLabel: bindingLabel,
                isBound: isBound,
                candidates: candidates,
                rebind: rebind,
                unbind: unbind
            )
            .fixedSize(horizontal: true, vertical: false)

            ScratchpadActionsMenuButton(
                documentID: documentID,
                isBound: isBound,
                isDefault: isDefault,
                makeDefault: makeDefault,
                editDetails: editDetails,
                exportToFile: exportToFile,
                openInBrowser: openInBrowser
            )
            .frame(width: 18, height: 18)
            .fixedSize()
            .help("Scratchpad Actions")
        }
        .frame(minWidth: 0)
    }
}

enum ScratchpadBindingMenuEntry: Equatable, Identifiable {
    case candidate(ScratchpadAgentBindCandidate)
    case noActiveSessions(String)
    case separator
    case unbind

    var id: String {
        switch self {
        case .candidate(let candidate):
            return "candidate-\(candidate.sessionID)"
        case .noActiveSessions:
            return "no-active-sessions"
        case .separator:
            return "separator"
        case .unbind:
            return "unbind"
        }
    }

    static func entries(
        candidates: [ScratchpadAgentBindCandidate],
        isBound: Bool
    ) -> [ScratchpadBindingMenuEntry] {
        var entries = candidates.map { ScratchpadBindingMenuEntry.candidate($0) }
        if entries.isEmpty {
            entries.append(.noActiveSessions("No active sessions in this tab"))
        }
        if isBound {
            entries.append(.separator)
            entries.append(.unbind)
        }
        return entries
    }
}

private struct ScratchpadBindingChipLabel: View {
    let bindingLabel: String
    let isHovered: Bool
    let isFocused: Bool

    private var isHighlighted: Bool {
        isHovered || isFocused
    }

    var body: some View {
        HStack(spacing: 4) {
            Text(bindingLabel)
                .lineLimit(1)
                .truncationMode(.tail)

            Image(systemName: "chevron.down")
                .font(.system(size: 7, weight: .bold))
                .accessibilityHidden(true)
        }
        .font(ToastyTheme.fontWorkspaceSessionChip)
        .foregroundStyle(ToastyTheme.sidebarSessionDetailText)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(
            isHighlighted ? ToastyTheme.elevatedBackground : ToastyTheme.sidebarSessionHoverBackground,
            in: RoundedRectangle(cornerRadius: 4)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 4)
                .stroke(isHighlighted ? ToastyTheme.accent.opacity(0.7) : ToastyTheme.subtleBorder, lineWidth: 1)
        }
    }
}

private struct ScratchpadBindingMenuChip: NSViewRepresentable {
    let bindingLabel: String
    let isBound: Bool
    let candidates: [ScratchpadAgentBindCandidate]
    let rebind: (ScratchpadAgentBindCandidate) -> Void
    let unbind: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> ScratchpadBindingMenuControl {
        let control = ScratchpadBindingMenuControl()
        control.target = context.coordinator
        control.action = #selector(Coordinator.showMenu(_:))
        control.setAccessibilityRole(.menuButton)
        control.setAccessibilityLabel("Scratchpad Binding")
        control.setAccessibilityIdentifier("panel.header.scratchpad.binding")
        return control
    }

    func updateNSView(_ control: ScratchpadBindingMenuControl, context: Context) {
        context.coordinator.isBound = isBound
        context.coordinator.candidates = candidates
        context.coordinator.rebind = rebind
        context.coordinator.unbind = unbind

        control.update(
            bindingLabel: bindingLabel,
            help: isBound ? "Change Scratchpad Binding" : "Bind Scratchpad to a Session"
        )
    }

    @MainActor
    final class Coordinator: NSObject {
        var isBound = false
        var candidates: [ScratchpadAgentBindCandidate] = []
        var rebind: ((ScratchpadAgentBindCandidate) -> Void)?
        var unbind: (() -> Void)?

        @objc func showMenu(_ sender: ScratchpadBindingMenuControl) {
            let menu = ScratchpadBindingMenuBuilder.menu(
                entries: ScratchpadBindingMenuEntry.entries(candidates: candidates, isBound: isBound),
                target: self,
                candidateAction: #selector(selectCandidate(_:)),
                unbindAction: #selector(unbindScratchpad(_:))
            )

            menu.popUp(
                positioning: nil,
                at: NSPoint(x: 0, y: sender.bounds.height + 2),
                in: sender
            )
        }

        @objc private func selectCandidate(_ sender: NSMenuItem) {
            guard let payload = sender.representedObject as? ScratchpadBindingCandidateMenuPayload else { return }
            rebind?(payload.candidate)
        }

        @objc private func unbindScratchpad(_ sender: NSMenuItem) {
            unbind?()
        }
    }
}

@MainActor
final class ScratchpadBindingMenuControl: NSControl {
    private static let maxChipWidth: CGFloat = 180

    private let hostingView = NSHostingView(rootView: AnyView(EmptyView()))
    private var trackingArea: NSTrackingArea?
    private var bindingLabel = ""
    private var isHovered = false
    private var isFocused = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        focusRingType = .exterior
        wantsLayer = false

        hostingView.translatesAutoresizingMaskIntoConstraints = false
        hostingView.sizingOptions = [.intrinsicContentSize]
        addSubview(hostingView)
        NSLayoutConstraint.activate([
            hostingView.leadingAnchor.constraint(equalTo: leadingAnchor),
            hostingView.trailingAnchor.constraint(equalTo: trailingAnchor),
            hostingView.topAnchor.constraint(equalTo: topAnchor),
            hostingView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])

        setAccessibilityRole(.menuButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var intrinsicContentSize: NSSize {
        let size = hostingView.intrinsicContentSize
        return NSSize(width: min(size.width, Self.maxChipWidth), height: size.height)
    }

    override var acceptsFirstResponder: Bool {
        true
    }

    override func becomeFirstResponder() -> Bool {
        isFocused = true
        render()
        return true
    }

    override func resignFirstResponder() -> Bool {
        isFocused = false
        render()
        return true
    }

    func update(bindingLabel: String, help: String) {
        self.bindingLabel = bindingLabel
        toolTip = help
        setAccessibilityValue(bindingLabel)
        setAccessibilityHelp(help)
        render()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard isHidden == false, alphaValue > 0, bounds.contains(point) else { return nil }
        return self
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        window?.makeFirstResponder(self)
        openMenu()
    }

    override func keyDown(with event: NSEvent) {
        if Self.opensMenu(for: event) {
            openMenu()
            return
        }
        super.keyDown(with: event)
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        render()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        render()
    }

    override func updateTrackingAreas() {
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let trackingArea = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(trackingArea)
        self.trackingArea = trackingArea
        super.updateTrackingAreas()
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        openMenu()
        return true
    }

    private func render() {
        hostingView.rootView = AnyView(ScratchpadBindingChipLabel(
            bindingLabel: bindingLabel,
            isHovered: isHovered,
            isFocused: isFocused
        ))
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    private func openMenu() {
        sendAction(action, to: target)
    }

    private static func opensMenu(for event: NSEvent) -> Bool {
        switch event.keyCode {
        case 36, 49, 76:
            return true
        default:
            return event.charactersIgnoringModifiers == " " ||
                event.charactersIgnoringModifiers == "\r" ||
                event.charactersIgnoringModifiers == "\n"
        }
    }
}

final class ScratchpadBindingCandidateMenuPayload: NSObject {
    let candidate: ScratchpadAgentBindCandidate

    init(candidate: ScratchpadAgentBindCandidate) {
        self.candidate = candidate
    }
}

enum ScratchpadBindingMenuBuilder {
    static func menu(
        entries: [ScratchpadBindingMenuEntry],
        target: AnyObject?,
        candidateAction: Selector?,
        unbindAction: Selector?
    ) -> NSMenu {
        let menu = NSMenu()
        for entry in entries {
            switch entry {
            case .candidate(let candidate):
                menu.addItem(candidateItem(
                    candidate,
                    target: target,
                    action: candidateAction
                ))

            case .noActiveSessions(let label):
                let item = NSMenuItem(title: label, action: nil, keyEquivalent: "")
                item.isEnabled = false
                menu.addItem(item)

            case .separator:
                menu.addItem(.separator())

            case .unbind:
                let item = NSMenuItem(title: "Unbind", action: unbindAction, keyEquivalent: "")
                item.target = target
                menu.addItem(item)
            }
        }
        return menu
    }

    private static func candidateItem(
        _ candidate: ScratchpadAgentBindCandidate,
        target: AnyObject?,
        action: Selector?
    ) -> NSMenuItem {
        let item = NSMenuItem(
            title: candidate.label,
            action: candidate.isCurrent ? nil : action,
            keyEquivalent: ""
        )
        item.target = target
        item.representedObject = ScratchpadBindingCandidateMenuPayload(candidate: candidate)
        item.state = candidate.isCurrent ? .on : .off
        item.isEnabled = candidate.isCurrent == false
        return item
    }
}

private struct ScratchpadActionsMenuButton: NSViewRepresentable {
    let documentID: UUID?
    let isBound: Bool
    let isDefault: Bool
    let makeDefault: () -> Void
    let editDetails: () -> Void
    let exportToFile: (UUID?) -> Void
    let openInBrowser: (UUID?) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSButton {
        let button = NSButton()
        button.isBordered = false
        button.bezelStyle = .regularSquare
        button.imagePosition = .imageOnly
        button.imageScaling = .scaleProportionallyDown
        button.focusRingType = .none
        button.target = context.coordinator
        button.action = #selector(Coordinator.showMenu(_:))
        button.setAccessibilityRole(.menuButton)
        button.setAccessibilityLabel("Scratchpad Actions")
        button.setAccessibilityIdentifier("panel.header.scratchpad.actions")
        button.setAccessibilityHelp("Opens Scratchpad actions")
        return button
    }

    func updateNSView(_ button: NSButton, context: Context) {
        context.coordinator.documentID = documentID
        context.coordinator.isBound = isBound
        context.coordinator.isDefault = isDefault
        context.coordinator.makeDefault = makeDefault
        context.coordinator.editDetails = editDetails
        context.coordinator.exportToFile = exportToFile
        context.coordinator.openInBrowser = openInBrowser

        button.image = NSImage(
            systemSymbolName: "ellipsis",
            accessibilityDescription: "Scratchpad Actions"
        )
        button.contentTintColor = .secondaryLabelColor
    }

    @MainActor
    final class Coordinator: NSObject {
        var documentID: UUID?
        var isBound = false
        var isDefault = false
        var makeDefault: (() -> Void)?
        var editDetails: (() -> Void)?
        var exportToFile: ((UUID?) -> Void)?
        var openInBrowser: ((UUID?) -> Void)?

        @objc func showMenu(_ sender: NSButton) {
            let menu = ScratchpadActionsMenuBuilder.menu(
                documentID: documentID,
                isBound: isBound,
                isDefault: isDefault,
                target: self,
                makeDefaultAction: #selector(makeScratchpadDefault(_:)),
                editDetailsAction: #selector(editScratchpadDetails(_:)),
                exportAction: #selector(exportScratchpad(_:)),
                openInBrowserAction: #selector(openScratchpadInBrowser(_:))
            )

            menu.popUp(
                positioning: nil,
                at: NSPoint(x: 0, y: sender.bounds.height + 2),
                in: sender
            )
        }

        @objc private func makeScratchpadDefault(_ sender: NSMenuItem) {
            makeDefault?()
        }

        @objc private func editScratchpadDetails(_ sender: NSMenuItem) {
            editDetails?()
        }

        @objc private func exportScratchpad(_ sender: NSMenuItem) {
            let documentID = (sender.representedObject as? ScratchpadDocumentMenuPayload)?.documentID
            exportToFile?(documentID)
        }

        @objc private func openScratchpadInBrowser(_ sender: NSMenuItem) {
            let documentID = (sender.representedObject as? ScratchpadDocumentMenuPayload)?.documentID
            openInBrowser?(documentID)
        }
    }
}

final class ScratchpadDocumentMenuPayload: NSObject {
    let documentID: UUID

    init(documentID: UUID) {
        self.documentID = documentID
    }
}

enum ScratchpadActionsMenuBuilder {
    static func menu(
        documentID: UUID?,
        isBound: Bool,
        isDefault: Bool,
        target: AnyObject?,
        makeDefaultAction: Selector?,
        editDetailsAction: Selector?,
        exportAction: Selector?,
        openInBrowserAction: Selector?
    ) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(documentActionItem(
            title: "Edit Details...",
            documentID: documentID,
            target: target,
            action: editDetailsAction
        ))
        let defaultItem = NSMenuItem(title: "Make Default", action: makeDefaultAction, keyEquivalent: "")
        defaultItem.target = target
        defaultItem.isEnabled = documentID != nil && isBound && isDefault == false
        defaultItem.state = isDefault ? .on : .off
        menu.addItem(defaultItem)
        menu.addItem(.separator())
        menu.addItem(documentActionItem(
            title: "Export to File...",
            documentID: documentID,
            target: target,
            action: exportAction
        ))
        menu.addItem(documentActionItem(
            title: "Open in Browser",
            documentID: documentID,
            target: target,
            action: openInBrowserAction
        ))
        return menu
    }

    private static func documentActionItem(
        title: String,
        documentID: UUID?,
        target: AnyObject?,
        action: Selector?
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = target
        if let documentID {
            item.representedObject = ScratchpadDocumentMenuPayload(documentID: documentID)
            item.isEnabled = true
        } else {
            item.isEnabled = false
        }
        return item
    }
}

struct ScratchpadDetailsDraft: Equatable {
    let title: String
    let purpose: String
}

@MainActor
final class ScratchpadDetailsEditor {
    let alert: NSAlert
    let titleField: NSTextField
    let purposeField: NSTextField

    init(title: String?, purpose: String?) {
        alert = NSAlert()
        alert.messageText = "Edit Scratchpad Details"
        alert.informativeText = "Give this Scratchpad a title and an optional purpose."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")

        titleField = NSTextField(string: title ?? "")
        titleField.placeholderString = WebPanelDefinition.scratchpad.defaultTitle
        titleField.setAccessibilityLabel("Title")
        titleField.setAccessibilityIdentifier("scratchpad.details.title")
        purposeField = NSTextField(string: purpose ?? "")
        purposeField.placeholderString = "What this Scratchpad is used for"
        purposeField.setAccessibilityLabel("Purpose (optional)")
        purposeField.setAccessibilityIdentifier("scratchpad.details.purpose")

        let form = NSStackView(views: [
            NSTextField(labelWithString: "Title"),
            titleField,
            NSTextField(labelWithString: "Purpose (optional)"),
            purposeField,
        ])
        form.orientation = .vertical
        form.alignment = .leading
        form.spacing = 6
        NSLayoutConstraint.activate([
            titleField.widthAnchor.constraint(equalToConstant: 360),
            purposeField.widthAnchor.constraint(equalToConstant: 360),
        ])
        form.frame = NSRect(origin: .zero, size: form.fittingSize)
        alert.accessoryView = form
        titleField.nextKeyView = purposeField
        alert.window.initialFirstResponder = titleField
    }

    func present(
        runModal: (NSAlert) -> NSApplication.ModalResponse = { $0.runModal() }
    ) -> ScratchpadDetailsDraft? {
        guard runModal(alert) == .alertFirstButtonReturn else { return nil }
        return ScratchpadDetailsDraft(title: titleField.stringValue, purpose: purposeField.stringValue)
    }
}

private struct LocalDocumentPanelHeaderSearchRegion: View {
    let panelID: UUID
    @ObservedObject var runtime: LocalDocumentPanelRuntime
    let isActivePanel: Bool
    let activatePanel: () -> Void

    var body: some View {
        Group {
            if runtime.searchState()?.isPresented == true {
                LocalDocumentPanelHeaderSearchBar(
                    panelID: panelID,
                    runtime: runtime,
                    isActivePanel: isActivePanel,
                    activatePanel: activatePanel
                )
                .layoutPriority(1)
            }
        }
    }
}

private struct TerminalProfileBadge {
    let label: String
    let isAvailable: Bool
}

// MARK: - Top Bar Icons

/// Sidebar panel icon — rectangle with left panel section.
/// When `sidebarVisible` is true the left panel is filled to indicate the sidebar is shown.
struct SidebarToggleIconView: View {
    let color: Color
    let sidebarVisible: Bool
    var hasUnread: Bool = false

    var body: some View {
        Canvas { context, _ in
            // Outer rectangle
            let rect = Path(roundedRect: CGRect(x: 1, y: 1, width: 12, height: 12), cornerRadius: 1.5)
            context.stroke(rect, with: .color(color), style: StrokeStyle(lineWidth: 1.2))

            // Vertical divider separating sidebar panel from main area
            var divider = Path()
            divider.move(to: CGPoint(x: 5.2, y: 1))
            divider.addLine(to: CGPoint(x: 5.2, y: 13))
            context.stroke(divider, with: .color(color), style: StrokeStyle(lineWidth: 1.2))

            // Fill the left panel area when sidebar is visible
            if sidebarVisible {
                let fill = Path(CGRect(x: 1.7, y: 1.7, width: 3.5, height: 10.6))
                context.fill(fill, with: .color(color.opacity(0.3)))
            }
        }
        .frame(width: 14, height: 14)
        .overlay(alignment: .topTrailing) {
            if hasUnread {
                // Badge sits at the icon's top-right corner with a background-colored
                // cutout ring so the dot reads clearly against the orange icon stroke.
                ZStack {
                    Circle()
                        .fill(ToastyTheme.chromeBackground)
                        .frame(width: 11, height: 11)
                    Circle()
                        .fill(ToastyTheme.badgeBlue)
                        .frame(width: 8, height: 8)
                        .shadow(color: ToastyTheme.badgeBlue.opacity(0.5), radius: 3)
                }
                .offset(x: 2.5, y: -2.5)
            }
        }
    }
}

/// Viewfinder bracket corners with center dot — Focus/Zoom toggle icon.
/// Matches the 11×11 stroke-based icon language used across the top nav bar.
struct FocusIconView: View {
    let color: Color

    var body: some View {
        Canvas { context, _ in
            // Four corner brackets
            var brackets = Path()
            // Top-left
            brackets.move(to: CGPoint(x: 2, y: 5))
            brackets.addLine(to: CGPoint(x: 2, y: 2))
            brackets.addLine(to: CGPoint(x: 5, y: 2))
            // Top-right
            brackets.move(to: CGPoint(x: 9, y: 2))
            brackets.addLine(to: CGPoint(x: 12, y: 2))
            brackets.addLine(to: CGPoint(x: 12, y: 5))
            // Bottom-right
            brackets.move(to: CGPoint(x: 12, y: 9))
            brackets.addLine(to: CGPoint(x: 12, y: 12))
            brackets.addLine(to: CGPoint(x: 9, y: 12))
            // Bottom-left
            brackets.move(to: CGPoint(x: 5, y: 12))
            brackets.addLine(to: CGPoint(x: 2, y: 12))
            brackets.addLine(to: CGPoint(x: 2, y: 9))

            context.stroke(
                brackets,
                with: .color(color),
                style: StrokeStyle(lineWidth: 1.2, lineCap: .round, lineJoin: .round)
            )

            // Center dot
            let dot = Path(ellipseIn: CGRect(x: 7 - 1.5, y: 7 - 1.5, width: 3, height: 3))
            context.fill(dot, with: .color(color))
        }
        .frame(width: 14, height: 14)
    }
}

/// macOS command glyph — mirrors the ⇧⌘P shortcut that opens the palette.
struct CommandPaletteIconView: View {
    let color: Color

    var body: some View {
        Image(systemName: "command")
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(color)
            .frame(width: 14, height: 14)
    }
}

/// Two side-by-side rounded rectangles — Split Horizontal icon.
struct SplitHorizontalIconView: View {
    let color: Color

    var body: some View {
        Canvas { context, _ in
            let left = Path(roundedRect: CGRect(x: 2, y: 2, width: 4, height: 10), cornerRadius: 1)
            let right = Path(roundedRect: CGRect(x: 8, y: 2, width: 4, height: 10), cornerRadius: 1)
            let style = StrokeStyle(lineWidth: 1.2)
            context.stroke(left, with: .color(color), style: style)
            context.stroke(right, with: .color(color), style: style)
        }
        .frame(width: 14, height: 14)
    }
}

/// Two stacked rounded rectangles — Split Vertical icon.
struct SplitVerticalIconView: View {
    let color: Color

    var body: some View {
        Canvas { context, _ in
            let top = Path(roundedRect: CGRect(x: 2, y: 2, width: 10, height: 4), cornerRadius: 1)
            let bottom = Path(roundedRect: CGRect(x: 2, y: 8, width: 10, height: 4), cornerRadius: 1)
            let style = StrokeStyle(lineWidth: 1.2)
            context.stroke(top, with: .color(color), style: style)
            context.stroke(bottom, with: .color(color), style: style)
        }
        .frame(width: 14, height: 14)
    }
}

// MARK: - Flash Button Style

/// Custom ButtonStyle for momentary top bar actions. Shows the "active" pill styling
/// (accent icon, primary text, elevated background + border) while pressed, with a
/// smooth fade-out on release.
private struct TopBarFlashButtonStyle<Icon: View>: ButtonStyle {
    @ViewBuilder let icon: (_ isHighlighted: Bool) -> Icon

    func makeBody(configuration: Configuration) -> some View {
        let highlighted = configuration.isPressed
        TopBarButtonChrome(highlighted: highlighted, horizontalPadding: 6) {
            icon(highlighted)
        }
            .animation(.easeOut(duration: 0.15), value: highlighted)
    }
}

private struct TopBarFlashTextButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        let highlighted = configuration.isPressed
        TopBarButtonChrome(highlighted: highlighted) {
            configuration.label
                .font(ToastyTheme.fontSubtext)
                .foregroundStyle(highlighted ? ToastyTheme.primaryText : ToastyTheme.inactiveText)
                .lineLimit(1)
        }
            .animation(.easeOut(duration: 0.15), value: highlighted)
    }
}

private struct TopBarButtonChrome<Content: View>: View {
    let highlighted: Bool
    let horizontalPadding: CGFloat
    let verticalPadding: CGFloat
    let content: Content

    init(
        highlighted: Bool,
        horizontalPadding: CGFloat = 8,
        verticalPadding: CGFloat = 3,
        @ViewBuilder content: () -> Content
    ) {
        self.highlighted = highlighted
        self.horizontalPadding = horizontalPadding
        self.verticalPadding = verticalPadding
        self.content = content()
    }

    var body: some View {
        content
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, verticalPadding)
            .background(highlighted ? ToastyTheme.elevatedBackground : Color.clear)
            .overlay(
                Rectangle()
                    .strokeBorder(highlighted ? ToastyTheme.subtleBorder : Color.clear, lineWidth: 1)
            )
            .fixedSize(horizontal: true, vertical: true)
    }
}

/// Redraws its content when GitHub's answer for `link` changes, so the top
/// bar's merge control follows it without the whole workspace view
/// observing the cache.
private struct PullRequestStateReader<Content: View>: View {
    @ObservedObject var cache: PullRequestStateCache
    let link: WorkspacePullRequestLink
    @ViewBuilder let content: (TaskPullRequestState?) -> Content

    var body: some View {
        content(cache.state(for: link))
    }
}
