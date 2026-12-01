import AppKit
import Combine
import CoreState
import Foundation
#if TOASTTY_HAS_GHOSTTY_KIT
import GhosttyKit
#endif

enum TerminalInputFocusPolicy: Equatable {
    case focusTarget
    case preserveFirstResponder
}

struct PreparedFileDrop {
    let targetPanelID: UUID
    let fileURLs: [URL]
}

enum AutomationFileDropResult {
    case sent(fileCount: Int)
    case noFiles
    case unavailableSurface
}

struct TerminalPanelRenderAttachmentSnapshot {
    let panelID: UUID
    let controllerExists: Bool
    let hostHasSuperview: Bool
    let hostAttachedToWindow: Bool
    let sourceContainerExists: Bool
    let sourceContainerAttachedToWindow: Bool
    let hostSuperviewMatchesSourceContainer: Bool
    let lifecycleState: PanelHostLifecycleState
    let ghosttySurfaceAvailable: Bool

    var isRenderable: Bool {
        controllerExists &&
        hostHasSuperview &&
        hostAttachedToWindow &&
        sourceContainerExists &&
        sourceContainerAttachedToWindow &&
        hostSuperviewMatchesSourceContainer
    }

    static func missingController(panelID: UUID) -> Self {
        Self(
            panelID: panelID,
            controllerExists: false,
            hostHasSuperview: false,
            hostAttachedToWindow: false,
            sourceContainerExists: false,
            sourceContainerAttachedToWindow: false,
            hostSuperviewMatchesSourceContainer: false,
            lifecycleState: .detached,
            ghosttySurfaceAvailable: false
        )
    }
}

private struct RestoredManagedLaunch {
    let sessionID: String
    let configuration: TerminalSurfaceLaunchConfiguration
    var surfaceLaunchCompleted: Bool
    var commandSubmittedAt: Date?
    var waitedForCoordinator = false
}

enum TerminalManagedAgentRestoreState {
    case inactive
    case pending
    case inputUncertain
}

@MainActor
final class TerminalRuntimeRegistry: ObservableObject {
    typealias LocalDocumentLinkAlertPresenter = @MainActor (
        UUID?,
        URL,
        LocalFileLinkResolver.UnresolvedLocalDocumentIssue
    ) -> Void

    private static let backgroundRestoreBatchSize = 8
    private static let backgroundRestoreBatchInterval: Duration = .milliseconds(250)
    private static let restoredManagedLaunchSubmitTimeout: TimeInterval = 5.0
    private static let restoredCoordinatorLaunchSubmitTimeout: TimeInterval = 30.0
    private static let restoredManagedLaunchSubmitRetryDelayNanoseconds: UInt64 = 100_000_000
    private static let restoredManagedLaunchPostSubmitGraceInterval: TimeInterval = 2.0
    static let restoredAgentCommandEnvironmentKey = "TOASTTY_RESTORED_AGENT_COMMAND"
    // Like a restore notice, the long payload goes in the surface's
    // environment. Both this short line and Return fit in the PTY before
    // the shell starts its line editor, even with no prompt marker.
    private static let restoredAgentInput = " eval \"$\(restoredAgentCommandEnvironmentKey)\""

    private let focusCoordinator: TerminalFocusCoordinator
    private let activateApp: @MainActor () -> Void
    private let presentLocalDocumentLinkAlert: LocalDocumentLinkAlertPresenter
    private let runtimeStore = TerminalWindowRuntimeStore()
    let terminalLiveTitleStore = TerminalLiveTitleStore()
    let terminalReadActivityStore = TerminalReadActivityStore()
    private weak var store: AppStore?
    private weak var webPanelRuntimeRegistry: WebPanelRuntimeRegistry?
    private var sessionLifecycleTracker: (any TerminalSessionLifecycleTracking)?
    private weak var restoredManagedLaunchPlanner: (any ManagedAgentLaunchPlanning)?
    private weak var terminalProfileProvider: (any TerminalProfileProviding)?
    private weak var agentCatalogProvider: (any AgentCatalogProviding)?
    private var openExternalURL: @MainActor (URL) -> Bool = { NSWorkspace.shared.open($0) }
    /// Opens the quick entry panel for "New Task from Selection…". Set by
    /// the app at launch.
    var presentQuickEntryFromSelection: (@MainActor (String, UUID) -> Void)?
    private var stateObservation: AnyCancellable?
    private var observedWindowFontPointsByID: [UUID: Double] = [:]
    private var restoredTerminalPanelIDsAwaitingLaunch: Set<UUID> = []
    /// Restored panes that type a notice instead of resuming their agent, with
    /// when it was queued. The notice's own command-finished signal must not
    /// clear the resume record the pane kept.
    private var restoreNoticeQueuedAtByPanelID: [UUID: Date] = [:]
    /// A shell without command-finished reporting never consumes the entry;
    /// past this age a finish belongs to a real command.
    private static let restoreNoticeFinishWindow: TimeInterval = 30
    private var restoredManagedLaunchesByPanelID: [UUID: RestoredManagedLaunch] = [:]
    private var restoredManagedLaunchSubmitTasksByPanelID: [UUID: Task<Void, Never>] = [:]
    private var priorityCoordinatorPanelID: UUID?
    private var coordinatorHeadStartTimeout: Task<Void, Never>?
    private var batchesBackgroundRestores = false
    private var queuedBackgroundRestorePanelIDs: [UUID] = []
    private var backgroundRestoreBatchTask: Task<Void, Never>?
    private var uncertainRestoredManagedLaunchPanelIDs: Set<UUID> = []
    private var profiledTerminalPanelIDsAwaitingStartupTitleCleanup: Set<UUID> = []
    private var launchedProfiledPanelIDs: Set<UUID> = []
    private var exitedTerminalPanelIDs: Set<UUID> = []
    private var loggedLaunchEnvironmentPanelIDs: Set<UUID> = []
    private var baseLaunchEnvironmentProvider: (@Sendable (UUID) -> [String: String])?
    /// The coordinator's folder (`setCoordinatorDirectory`).
    private var coordinatorDirectoryURL: URL?
    /// Added to the resume command of the coordinator's agent only.
    private var coordinatorLaunchEnvironment: [String: String] = [:]
    @Published private(set) var searchStateByPanelID: [UUID: TerminalSearchState] = [:]
    @Published private(set) var searchFieldFocusedPanelID: UUID?
    private var ghosttyCloseSurfaceHandler: ((UUID, Bool) -> Bool)?
    private var searchDispatchTaskByPanelID: [UUID: Task<Void, Never>] = [:]
    private var searchDispatchTokenByPanelID: [UUID: UUID] = [:]
    private var restoredManagedLaunchSubmitterForTesting: ((String, UUID) -> TerminalInputDeliveryResult)?
    private var automationSendTextHandlerForTesting: ((String, Bool, UUID, TerminalInputFocusPolicy) -> Bool)?
    private var automationSendInterruptHandlerForTesting: ((UUID) -> Bool)?
    private var automationPromptStateHandlerForTesting: ((UUID) -> TerminalPromptState)?
    private var automationReadVisibleTextHandlerForTesting: ((UUID, Bool) -> String?)?
    #if TOASTTY_HAS_GHOSTTY_KIT
    private var actionRouter: TerminalActionRouter?
    private var metadataService: TerminalMetadataService?
    private var storeActionCoordinator: TerminalStoreActionCoordinator?
    private var workspaceMaintenanceService: TerminalWorkspaceMaintenanceService?
    #endif

    deinit {
        coordinatorHeadStartTimeout?.cancel()
        backgroundRestoreBatchTask?.cancel()
        for task in searchDispatchTaskByPanelID.values {
            task.cancel()
        }
        for task in restoredManagedLaunchSubmitTasksByPanelID.values {
            task.cancel()
        }
        #if TOASTTY_HAS_GHOSTTY_KIT
        let storeActionCoordinator = self.storeActionCoordinator
        Task { @MainActor in
            storeActionCoordinator?.unbind()
        }
        #endif
    }

    func bind(store: AppStore) {
        let previousStore = self.store
        if let existingStore = previousStore {
            precondition(existingStore === store, "TerminalRuntimeRegistry cannot be rebound to a different AppStore.")
        }
        self.store = store
        #if TOASTTY_HAS_GHOSTTY_KIT
        storeActionCoordinator?.unbind()
        let metadataService = TerminalMetadataService(
            store: store,
            registry: self,
            sessionLifecycleTracker: sessionLifecycleTracker
        )
        self.metadataService = metadataService
        actionRouter = TerminalActionRouter(store: store, registry: self)
        let storeActionCoordinator = TerminalStoreActionCoordinator(
            metadataService: metadataService,
            registerPendingSplitSourceIfNeeded: { [weak self] workspaceID, previousState, nextState, sourcePanelID in
                self?.runtimeStore.registerPendingSplitSourceIfNeeded(
                    workspaceID: workspaceID,
                    previousState: previousState,
                    nextState: nextState,
                    sourcePanelID: sourcePanelID
                )
            },
            armCloseTransitionViewportDeferral: { [weak self] workspaceID, panelIDs in
                self?.runtimeStore.armCloseTransitionViewportDeferral(
                    workspaceID: workspaceID,
                    panelIDs: panelIDs
                )
            },
            armFocusedPanelResizeTrace: { [weak self] workspaceID, panelID in
                self?.armFocusedPanelResizeTrace(
                    workspaceID: workspaceID,
                    panelID: panelID
                )
            },
            requestWorkspaceFocusRestore: { [weak self] workspaceID in
                self?.scheduleWorkspaceFocusRestore(workspaceID: workspaceID)
            }
        )
        storeActionCoordinator.bind(store: store)
        self.storeActionCoordinator = storeActionCoordinator
        workspaceMaintenanceService = TerminalWorkspaceMaintenanceService(
            store: store,
            metadataService: metadataService,
            sessionLifecycleTracker: sessionLifecycleTracker,
            controllerForPanelID: { [weak self] panelID in
                self?.runtimeStore.existingController(for: panelID)
            },
            restoredManagedLaunchPendingProvider: { [weak self] panelID in
                self?.restoredManagedLaunchesByPanelID[panelID] != nil
            }
        )
        workspaceMaintenanceService?.startProcessWorkingDirectoryRefreshLoopIfNeeded()
        #endif
        configureGhosttyActionHandler()
        bindStateObservation(to: store)
    }

    func bind(webPanelRuntimeRegistry: WebPanelRuntimeRegistry) {
        self.webPanelRuntimeRegistry = webPanelRuntimeRegistry
    }

    /// Notified with a panel ID on any local keyboard/paste input. Remote
    /// access registers here to invalidate open remote-send epochs. Kept as a
    /// bare closure so the hot path stays a single optional call.
    /// Returns false when the input cannot create a draft at the current prompt.
    var localInputObserver: ((UUID, TerminalLocalInputKind) -> Bool)?
    /// Says that the agent saved for a panel does not come back in the
    /// panel's terminal after a relaunch: its owner resumes the conversation
    /// as a process of Toastty's own (`DirectConversationSession`). The
    /// terminal then starts as a plain shell and keeps its saved record.
    var managedAgentRestoreVeto: ((UUID) -> Bool)?
    /// The way to give the keyboard to the native view that covers a
    /// terminal panel, such as the coordinator's chat, or `nil` for a panel
    /// that nothing covers. The answer says whether the covering view took
    /// the keyboard. A covered terminal never takes the keyboard itself.
    var coveringInputFocus: ((UUID) -> (@MainActor () -> Bool)?)?
    /// Receives each key press that a terminal's view handled, with the
    /// panel. The coordinator sets it while it keeps a record of its
    /// terminal's keys; `nil` at any other time.
    var keyPressObserver: ((UUID, TerminalKeyPress) -> Void)?

    func bind(sessionLifecycleTracker: any TerminalSessionLifecycleTracking) {
        self.sessionLifecycleTracker = sessionLifecycleTracker
        #if TOASTTY_HAS_GHOSTTY_KIT
        metadataService?.bind(sessionLifecycleTracker: sessionLifecycleTracker)
        workspaceMaintenanceService?.bind(sessionLifecycleTracker: sessionLifecycleTracker)
        #endif
    }

    func setRestoredManagedLaunchPlanner(_ planner: any ManagedAgentLaunchPlanning) {
        restoredManagedLaunchPlanner = planner
    }

    func setRestoredManagedLaunchSubmitterForTesting(_ submitter: ((String, UUID) -> TerminalInputDeliveryResult)?) {
        restoredManagedLaunchSubmitterForTesting = submitter
    }

    func managedAgentRestoreState(panelID: UUID) -> TerminalManagedAgentRestoreState {
        if restoredManagedLaunchesByPanelID[panelID] != nil {
            return .pending
        }
        if uncertainRestoredManagedLaunchPanelIDs.contains(panelID) {
            return .inputUncertain
        }
        if restoredTerminalPanelIDsAwaitingLaunch.contains(panelID),
           managedAgentRestoreVeto?(panelID) != true,
           let workspace = store?.state.workspaceSelection(containingPanelID: panelID)?.workspace,
           case .terminal(let terminal)? = workspace.panelState(for: panelID),
           terminal.resumeRecord != nil {
            return .pending
        }
        return .inactive
    }

    func clearUncertainManagedRestoreInput(panelID: UUID) {
        uncertainRestoredManagedLaunchPanelIDs.remove(panelID)
    }

    func setAutomationSendTextHandlerForTesting(_ handler: ((String, Bool, UUID, TerminalInputFocusPolicy) -> Bool)?) {
        automationSendTextHandlerForTesting = handler
    }

    func setAutomationSendInterruptHandlerForTesting(_ handler: ((UUID) -> Bool)?) {
        automationSendInterruptHandlerForTesting = handler
    }

    func setAutomationPromptStateHandlerForTesting(
        _ handler: ((UUID) -> TerminalPromptState)?
    ) {
        automationPromptStateHandlerForTesting = handler
    }

    /// Test seam for `readVisibleText`. The handler receives the panel ID and
    /// whether scrollback was requested.
    func setAutomationReadVisibleTextHandlerForTesting(
        _ handler: ((UUID, Bool) -> String?)?
    ) {
        automationReadVisibleTextHandlerForTesting = handler
    }

    func setExternalURLOpenerForTesting(_ opener: @escaping @MainActor (URL) -> Bool) {
        openExternalURL = opener
    }

    func setTerminalProfileProvider(
        _ terminalProfileProvider: any TerminalProfileProviding,
        restoredTerminalPanelIDs: Set<UUID>,
        restoredBackgroundAgentCount: Int = 0
    ) {
        batchesBackgroundRestores = restoredBackgroundAgentCount > Self.backgroundRestoreBatchSize
        self.terminalProfileProvider = terminalProfileProvider
        restoredTerminalPanelIDsAwaitingLaunch = restoredTerminalPanelIDs
        profiledTerminalPanelIDsAwaitingStartupTitleCleanup = restoredTerminalPanelIDs
    }

    func setAgentCatalogProvider(_ agentCatalogProvider: any AgentCatalogProviding) {
        self.agentCatalogProvider = agentCatalogProvider
    }

    /// What a terminal of the panel gets on top of the app's environment:
    /// Toastty's socket and CLI, and the `PATH` that agents use.
    func baseLaunchEnvironment(panelID: UUID) -> [String: String] {
        baseLaunchEnvironmentProvider?(panelID) ?? [:]
    }

    func setBaseLaunchEnvironmentProvider(
        _ provider: @escaping @Sendable (UUID) -> [String: String]
    ) {
        baseLaunchEnvironmentProvider = provider
    }

    /// The coordinator's folder. The coordinator's agent resumes after a
    /// relaunch in its restored terminal, through no start of the
    /// coordinator's own. The command that resumes it sets the folder's git
    /// environment, as a start's command does; a value the shell's startup
    /// files set cannot replace it.
    func setCoordinatorDirectory(_ directoryURL: URL) {
        coordinatorDirectoryURL = directoryURL
        coordinatorLaunchEnvironment = CoordinatorFolder.gitEnvironment(for: directoryURL)
    }

    private func logSurfaceLaunchEnvironmentIfNeeded(
        panelID: UUID,
        environment: [String: String]
    ) {
        guard loggedLaunchEnvironmentPanelIDs.insert(panelID).inserted else {
            return
        }

        let shimDirectory = Self.normalizedLaunchContextValue(
            environment[ToasttyLaunchContextEnvironment.agentShimDirectoryKey]
        )
        let path = Self.normalizedLaunchContextValue(environment["PATH"])
        let launchContextPanelID = Self.normalizedLaunchContextValue(
            environment[ToasttyLaunchContextEnvironment.panelIDKey]
        )

        ToasttyLog.info(
            "Prepared terminal surface launch environment",
            category: .terminal,
            metadata: [
                "panel_id": panelID.uuidString,
                "launch_context_panel_id": launchContextPanelID ?? "none",
                "launch_context_panel_matches_surface": launchContextPanelID == panelID.uuidString ? "true" : "false",
                "socket_path": Self.normalizedLaunchContextValue(
                    environment[ToasttyLaunchContextEnvironment.socketPathKey]
                ) ?? "none",
                "cli_path_present": Self.normalizedLaunchContextValue(
                    environment[ToasttyLaunchContextEnvironment.cliPathKey]
                ) == nil ? "false" : "true",
                "session_id_present": Self.normalizedLaunchContextValue(
                    environment[ToasttyLaunchContextEnvironment.sessionIDKey]
                ) == nil ? "false" : "true",
                "agent_shim_directory": shimDirectory ?? "none",
                "path_starts_with_shim_directory": Self.pathStartsWithDirectory(
                    path,
                    directoryPath: shimDirectory
                ) ? "true" : "false",
                "path_contains_shim_directory": Self.pathContainsDirectory(
                    path,
                    directoryPath: shimDirectory
                ) ? "true" : "false",
                "path_sample": Self.pathEntriesSample(path),
            ]
        )
    }

    private static func normalizedLaunchContextValue(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              trimmed.isEmpty == false else {
            return nil
        }
        return trimmed
    }

    private static func normalizedPathEntries(_ path: String?) -> [String] {
        guard let path else {
            return []
        }
        return path
            .split(separator: ":")
            .map(String.init)
            .filter { $0.isEmpty == false }
    }

    private static func pathEntriesSample(_ path: String?, limit: Int = 4) -> String {
        let entries = normalizedPathEntries(path)
        guard entries.isEmpty == false else {
            return "none"
        }
        return entries.prefix(limit).joined(separator: " | ")
    }

    private static func pathStartsWithDirectory(_ path: String?, directoryPath: String?) -> Bool {
        guard let directoryPath,
              let firstEntry = normalizedPathEntries(path).first else {
            return false
        }
        return firstEntry == directoryPath
    }

    private static func pathContainsDirectory(_ path: String?, directoryPath: String?) -> Bool {
        guard let directoryPath else {
            return false
        }
        return normalizedPathEntries(path).contains(directoryPath)
    }

    @discardableResult
    func splitFocusedSlot(workspaceID: UUID, orientation: SplitOrientation) -> Bool {
        sendSplitAction(
            workspaceID: workspaceID,
            action: .splitFocusedSlot(workspaceID: workspaceID, orientation: orientation)
        )
    }

    @discardableResult
    func splitFocusedSlotInDirection(workspaceID: UUID, direction: SlotSplitDirection) -> Bool {
        sendSplitAction(
            workspaceID: workspaceID,
            action: .splitFocusedSlotInDirection(workspaceID: workspaceID, direction: direction)
        )
    }

    @discardableResult
    func splitFocusedSlotInDirectionWithTerminalProfile(
        workspaceID: UUID,
        direction: SlotSplitDirection,
        profileBinding: TerminalProfileBinding
    ) -> Bool {
        sendSplitAction(
            workspaceID: workspaceID,
            action: .splitFocusedSlotInDirectionWithTerminalProfile(
                workspaceID: workspaceID,
                direction: direction,
                profileBinding: profileBinding
            )
        )
    }

    @discardableResult
    func splitFocusedSlotInDirectionWithWorkingDirectory(
        workspaceID: UUID,
        direction: SlotSplitDirection,
        workingDirectory: String
    ) -> Bool {
        guard let normalizedWorkingDirectory = Self.normalizedCWDValue(workingDirectory) else {
            return false
        }

        return sendSplitAction(
            workspaceID: workspaceID,
            action: .splitFocusedSlotInDirectionWithWorkingDirectory(
                workspaceID: workspaceID,
                direction: direction,
                workingDirectory: normalizedWorkingDirectory
            )
        )
    }

    func controller(for panelID: UUID, workspaceID: UUID, windowID: UUID) -> TerminalSurfaceController {
        runtimeStore.controller(
            for: panelID,
            workspaceID: workspaceID,
            windowID: windowID,
            state: store?.state,
            delegate: self
        )
    }

    func synchronizeGhosttySurfaceFocusFromApplicationState() {
        runtimeStore.synchronizeGhosttySurfaceFocusFromApplicationState()
    }

    @discardableResult
    func resetTrackedGhosttyModifiersForApplicationDeactivation() -> Int {
        runtimeStore.resetTrackedGhosttyModifiersForApplicationDeactivation()
    }

    @discardableResult
    func toggleFocusedPanelMode(workspaceID: UUID) -> Bool {
        store?.send(.toggleFocusedPanelMode(workspaceID: workspaceID)) ?? false
    }

    func armFocusedPanelResizeTrace(
        workspaceID: UUID,
        panelID: UUID
    ) {
        guard let store else { return }
        guard store.state.selectedWorkspaceSelection()?.workspaceID == workspaceID,
              store.state.workspacesByID[workspaceID]?.focusedPanelID == panelID else {
            return
        }
        runtimeStore.existingController(for: panelID)?.armFocusModeResizeTrace(
            workspaceID: workspaceID
        )
    }

    func synchronize(with state: AppState) {
        let removedPanelIDs = runtimeStore.synchronize(with: state)
        let livePanelIDs = liveTerminalPanelIDs(in: state)
        launchedProfiledPanelIDs = launchedProfiledPanelIDs.intersection(livePanelIDs)
        restoredTerminalPanelIDsAwaitingLaunch = restoredTerminalPanelIDsAwaitingLaunch.intersection(livePanelIDs)
        #if TOASTTY_HAS_GHOSTTY_KIT
        queuedBackgroundRestorePanelIDs.removeAll { !livePanelIDs.contains($0) }
        if let panelID = priorityCoordinatorPanelID, state.coordinator?.panelID != panelID {
            finishCoordinatorRestorePriority(for: panelID, reason: "coordinatorRemoved")
        }
        if priorityCoordinatorPanelID == nil, !queuedBackgroundRestorePanelIDs.isEmpty {
            let coordinatorPanelID = state.coordinator?.panelID
            let selectedPanelID = state.selectedWorkspaceSelection()?.workspace.focusedPanelID
            for case let panelID? in [coordinatorPanelID, selectedPanelID] {
                if let index = queuedBackgroundRestorePanelIDs.firstIndex(of: panelID) {
                    queuedBackgroundRestorePanelIDs.remove(at: index)
                    startRestoredManagedLaunchSubmission(for: panelID, isCoordinator: panelID == coordinatorPanelID)
                }
            }
        }
        #endif
        uncertainRestoredManagedLaunchPanelIDs.formIntersection(livePanelIDs)
        restoreNoticeQueuedAtByPanelID = restoreNoticeQueuedAtByPanelID.filter { livePanelIDs.contains($0.key) }
        for (panelID, launch) in restoredManagedLaunchesByPanelID where livePanelIDs.contains(panelID) == false {
            restoredManagedLaunchSubmitTasksByPanelID.removeValue(forKey: panelID)?.cancel()
            restoredManagedLaunchPlanner?.discardManagedLaunch(sessionID: launch.sessionID)
        }
        restoredManagedLaunchesByPanelID = restoredManagedLaunchesByPanelID.filter { panelID, _ in
            livePanelIDs.contains(panelID)
        }
        restoredManagedLaunchSubmitTasksByPanelID = restoredManagedLaunchSubmitTasksByPanelID.filter { panelID, task in
            if livePanelIDs.contains(panelID) {
                return true
            }
            task.cancel()
            return false
        }
        profiledTerminalPanelIDsAwaitingStartupTitleCleanup = profiledTerminalPanelIDsAwaitingStartupTitleCleanup
            .intersection(livePanelIDs)
        exitedTerminalPanelIDs = exitedTerminalPanelIDs.intersection(livePanelIDs)
        pruneSearchState(livePanelIDs: livePanelIDs)
        #if TOASTTY_HAS_GHOSTTY_KIT
        workspaceMaintenanceService?.synchronize(
            state: state,
            livePanelIDs: livePanelIDs,
            removedPanelIDs: removedPanelIDs
        )
        #endif
    }

    func sendText(_ text: String, submit: Bool, panelID: UUID) -> Bool {
        sendText(text, submit: submit, panelID: panelID, focusPolicy: .focusTarget)
    }

    func sendText(
        _ text: String,
        submit: Bool,
        panelID: UUID,
        focusPolicy: TerminalInputFocusPolicy
    ) -> Bool {
        // General-purpose non-remote programmatic input participates in the
        // same local-draft gate as keyboard and paste. Managed lifecycle
        // commands use the narrowly named path below. Notify before delivery
        // so a remote request cannot observe the old open epoch.
        noteLocalInput(panelID: panelID)
        return deliverTextWithoutLocalDraftTracking(
            text,
            submit: submit,
            panelID: panelID,
            focusPolicy: focusPolicy
        )
    }

    /// `sendText` that also reports a submit that may not have gone
    /// through, so callers do not retry and type the text twice.
    func sendTextResult(
        _ text: String,
        submit: Bool,
        panelID: UUID,
        focusPolicy: TerminalInputFocusPolicy
    ) -> TerminalInputDeliveryResult {
        noteLocalInput(panelID: panelID)
        return sendRemoteText(text, submit: submit, panelID: panelID, focusPolicy: focusPolicy)
    }

    /// Delivers Toastty's own managed-agent launch or resume command. This is
    /// lifecycle control input, not a user draft, so it must not close remote
    /// prompt authority for the session the command is starting.
    func sendManagedAgentCommand(
        _ commandLine: String,
        panelID: UUID,
        focusPolicy: TerminalInputFocusPolicy
    ) -> Bool {
        deliverTextWithoutLocalDraftTracking(
            commandLine,
            submit: true,
            panelID: panelID,
            focusPolicy: focusPolicy
        )
    }

    func sendManagedAgentCommandResult(
        _ commandLine: String,
        panelID: UUID,
        focusPolicy: TerminalInputFocusPolicy
    ) -> TerminalInputDeliveryResult {
        sendRemoteText(commandLine, submit: true, panelID: panelID, focusPolicy: focusPolicy)
    }

    func isReadyForManagedAgentCommand(panelID: UUID) -> Bool {
        runtimeStore.existingController(for: panelID)?.isReadyForAutomationInput() ?? false
    }

    /// Remote delivery bypasses the local-input observer because the caller
    /// already holds the coordinator lease for this exact prompt epoch.
    func sendRemoteText(
        _ text: String,
        submit: Bool,
        panelID: UUID,
        focusPolicy: TerminalInputFocusPolicy
    ) -> TerminalInputDeliveryResult {
        let focusPolicy = inputFocusPolicy(focusPolicy, panelID: panelID)
        if let automationSendTextHandlerForTesting {
            return automationSendTextHandlerForTesting(text, submit, panelID, focusPolicy)
                ? .delivered
                : .unavailable
        }
        guard let controller = runtimeStore.existingController(for: panelID) else {
            return .unavailable
        }
        return controller.automationSendTextResult(
            text,
            submit: submit,
            focusPolicy: focusPolicy
        )
    }

    /// Sends the agent's interrupt key (Escape) to a panel on behalf of a
    /// remote client. Like `sendRemoteText`, this bypasses local-draft
    /// tracking: the caller already proved the turn it stops is the current
    /// one, and a stop is lifecycle control rather than a draft.
    func sendRemoteInterrupt(
        panelID: UUID,
        focusPolicy: TerminalInputFocusPolicy
    ) -> TerminalInputDeliveryResult {
        if let automationSendInterruptHandlerForTesting {
            return automationSendInterruptHandlerForTesting(panelID) ? .delivered : .unavailable
        }
        guard let controller = runtimeStore.existingController(for: panelID) else {
            return .unavailable
        }
        return controller.automationSendInterruptResult(
            focusPolicy: inputFocusPolicy(focusPolicy, panelID: panelID)
        )
    }

    func readVisibleText(panelID: UUID) -> String? {
        if let automationReadVisibleTextHandlerForTesting {
            return automationReadVisibleTextHandlerForTesting(panelID, false)
        }
        return runtimeStore.existingController(for: panelID)?.readActiveScreenText()
    }

    func readVisibleText(panelID: UUID, includeScrollback: Bool) -> String? {
        if let automationReadVisibleTextHandlerForTesting {
            return automationReadVisibleTextHandlerForTesting(panelID, includeScrollback)
        }
        return automationReadVisibleText(panelID: panelID, includeScrollback: includeScrollback)
    }

    private var answeredClaudeDialogPanelID: UUID?
    /// The panels whose Claude showed a native dialog at the last look at
    /// the bottom of its page.
    private var claudeDialogPanelIDs: Set<UUID> = []
    /// Claude puts these words in the last line of its page while the
    /// person has scrolled its transcript away from the bottom. The line is
    /// Claude's own: with the page at its bottom, the last line belongs to
    /// the prompt or to a dialog, never to the transcript.
    private static let claudeScrolledPageMark = "Jump to bottom (click) ↓"

    /// Where a look at Claude's page finds a native dialog.
    private enum ClaudeDialogPlace: String {
        case onPage = "on_page"
        /// The page is scrolled, and the last look at its bottom showed a dialog.
        case outOfPage = "out_of_page"
        case absent = "none"
    }

    /// Looks at Claude's page, or `nil` when the terminal has no text to
    /// read. `remembering` keeps what the bottom of the page shows for the
    /// next look at a scrolled page; a look for the log passes `false`, so
    /// that it never changes what holds a message.
    private func claudeDialogPlace(panelID: UUID, remembering: Bool) -> ClaudeDialogPlace? {
        guard let screen = readVisibleText(panelID: panelID) else { return nil }
        let lastLine = screen.split(whereSeparator: \.isNewline).last { $0.contains { !$0.isWhitespace } }
        if lastLine?.contains(Self.claudeScrolledPageMark) == true {
            // The wheel moves a dialog out of the page, and Claude still
            // waits for its answer. Text typed now would go into that
            // dialog. The last look at the bottom of the page stands.
            return claudeDialogPanelIDs.contains(panelID) ? .outOfPage : .absent
        }
        let text = screen.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let onPage = Self.containsClaudeNativeDialog(text)
        if remembering {
            if onPage {
                claudeDialogPanelIDs.insert(panelID)
            } else {
                claudeDialogPanelIDs.remove(panelID)
            }
        }
        return onPage ? .onPage : .absent
    }

    func claudeHasNativeDialog(panelID: UUID) -> Bool {
        guard let place = claudeDialogPlace(panelID: panelID, remembering: true) else { return false }
        if place == .absent, answeredClaudeDialogPanelID == panelID {
            answeredClaudeDialogPanelID = nil
        }
        return place != .absent
    }

    /// For the log: where a look finds Claude's dialog now. It changes
    /// nothing that Toastty remembers about the dialog.
    func claudeDialogPlaceForLog(panelID: UUID) -> String {
        claudeDialogPlace(panelID: panelID, remembering: false)?.rawValue ?? "unreadable"
    }

    func isClaudeDialogInput(panelID: UUID, kind: TerminalLocalInputKind) -> Bool {
        guard kind == .dialogNavigation || kind == .dialogAnswer,
              let place = claudeDialogPlace(panelID: panelID, remembering: true) else { return false }
        if place == .absent, answeredClaudeDialogPanelID == panelID {
            answeredClaudeDialogPanelID = nil
        }
        guard place != .absent, answeredClaudeDialogPanelID != panelID else { return false }
        // Only a dialog on the page takes the answer for certain.
        if kind == .dialogAnswer, place == .onPage {
            // The terminal can still show the old dialog after Return or
            // Escape reached Claude. A following Up can already recall a draft.
            answeredClaudeDialogPanelID = panelID
        }
        return true
    }

    /// Claude does not emit a conversation interaction for these dialogs.
    /// Require both the dialog's body and its controls at the bottom of the
    /// active page. History and an ordinary prompt below the dialog do not count.
    /// `text` is the page with each run of white space as one space.
    private static func containsClaudeNativeDialog(_ text: String) -> Bool {
        if text.hasSuffix("choose · ←/→ change size · enter confirm · esc not now") {
            return text.contains("We recommend compacting earlier") &&
                text.contains("Want to autocompact at")
        }
        if text.hasSuffix("Enter to confirm · Esc to cancel") {
            return text.contains("Accessing workspace:") &&
                text.contains("Yes, I trust this folder") && text.contains("No, exit")
        }
        return false
    }

    func promptState(panelID: UUID) -> TerminalPromptState {
        if let automationPromptStateHandlerForTesting {
            return automationPromptStateHandlerForTesting(panelID)
        }
        #if TOASTTY_HAS_GHOSTTY_KIT
        return GhosttySurfaceSemanticState.promptState(
            for: runtimeStore.currentGhosttySurface(for: panelID)
        )
        #else
        return .unavailable
        #endif
    }

    /// Text for a terminal under a native view goes in without moving the
    /// keyboard to that terminal, whatever its sender asked for: the user
    /// types in the covering view, and would otherwise type into a
    /// terminal they cannot see.
    private func inputFocusPolicy(
        _ requested: TerminalInputFocusPolicy,
        panelID: UUID
    ) -> TerminalInputFocusPolicy {
        guard coveringInputFocus?(panelID) == nil else { return .preserveFirstResponder }
        // Input that takes the keyboard shows its split first: a maximized
        // right panel would otherwise hide the terminal that gets the keys.
        if requested == .focusTarget,
           let workspaceID = workspaceIDCoveredByMaximizedRightPanel(panelID: panelID) {
            _ = store?.send(.focusPanel(workspaceID: workspaceID, panelID: panelID))
        }
        return requested
    }

    private func deliverTextWithoutLocalDraftTracking(
        _ text: String,
        submit: Bool,
        panelID: UUID,
        focusPolicy: TerminalInputFocusPolicy
    ) -> Bool {
        let focusPolicy = inputFocusPolicy(focusPolicy, panelID: panelID)
        if let automationSendTextHandlerForTesting {
            return automationSendTextHandlerForTesting(text, submit, panelID, focusPolicy)
        }
        guard let controller = runtimeStore.existingController(for: panelID) else {
            return false
        }
        return controller.automationSendText(
            text,
            submit: submit,
            focusPolicy: focusPolicy
        )
    }

    func automationReadVisibleText(panelID: UUID, includeScrollback: Bool = false) -> String? {
        guard let controller = runtimeStore.existingController(for: panelID) else {
            return nil
        }
        return controller.automationReadVisibleText(includeScrollback: includeScrollback)
    }

    private func performSearchAction(_ action: String, panelID: UUID) -> Bool {
        guard let controller = runtimeStore.existingController(for: panelID) else {
            return false
        }
        return controller.performSearchAction(action)
    }

    private func scheduleSearchDispatch(needle: String, panelID: UUID) {
        cancelPendingSearchDispatch(for: panelID)
        let shouldDelay = needle.isEmpty == false && needle.count < 3
        let dispatchToken = UUID()
        searchDispatchTokenByPanelID[panelID] = dispatchToken
        let task = Task { @MainActor [weak self] in
            if shouldDelay {
                try? await Task.sleep(for: .milliseconds(300))
            }
            guard Task.isCancelled == false else {
                return
            }
            guard let self else {
                return
            }
            guard self.searchDispatchTokenByPanelID[panelID] == dispatchToken else {
                return
            }
            _ = self.performSearchAction("search:\(needle)", panelID: panelID)
            guard self.searchDispatchTokenByPanelID[panelID] == dispatchToken else {
                return
            }
            self.searchDispatchTaskByPanelID.removeValue(forKey: panelID)
            self.searchDispatchTokenByPanelID.removeValue(forKey: panelID)
        }
        searchDispatchTaskByPanelID[panelID] = task
    }

    private func cancelPendingSearchDispatch(for panelID: UUID) {
        searchDispatchTaskByPanelID.removeValue(forKey: panelID)?.cancel()
        searchDispatchTokenByPanelID.removeValue(forKey: panelID)
    }

    private func pruneSearchState(livePanelIDs: Set<UUID>) {
        for panelID in searchDispatchTaskByPanelID.keys where livePanelIDs.contains(panelID) == false {
            cancelPendingSearchDispatch(for: panelID)
        }
        // Assign only when a panel went away: this runs for every change of
        // the app state, and an assignment publishes also when it is equal.
        if searchStateByPanelID.keys.contains(where: { livePanelIDs.contains($0) == false }) {
            searchStateByPanelID = searchStateByPanelID.filter { livePanelIDs.contains($0.key) }
        }
        if let searchFieldFocusedPanelID,
           livePanelIDs.contains(searchFieldFocusedPanelID) == false {
            self.searchFieldFocusedPanelID = nil
        }
    }

    convenience init() {
        self.init(
            focusCoordinator: TerminalFocusCoordinator(),
            activateApp: { NSApp.activate(ignoringOtherApps: true) },
            presentLocalDocumentLinkAlert: TerminalRuntimeRegistry.presentLocalDocumentLinkAlert
        )
    }

    convenience init(
        presentLocalDocumentLinkAlert: @escaping LocalDocumentLinkAlertPresenter
    ) {
        self.init(
            focusCoordinator: TerminalFocusCoordinator(),
            activateApp: { NSApp.activate(ignoringOtherApps: true) },
            presentLocalDocumentLinkAlert: presentLocalDocumentLinkAlert
        )
    }

    init(
        focusCoordinator: TerminalFocusCoordinator,
        activateApp: @escaping @MainActor () -> Void,
        presentLocalDocumentLinkAlert: @escaping LocalDocumentLinkAlertPresenter = TerminalRuntimeRegistry.presentLocalDocumentLinkAlert
    ) {
        self.focusCoordinator = focusCoordinator
        self.activateApp = activateApp
        self.presentLocalDocumentLinkAlert = presentLocalDocumentLinkAlert
    }

    func terminalCloseConfirmationAssessment(panelID: UUID) -> TerminalCloseConfirmationAssessment? {
        if exitedTerminalPanelIDs.contains(panelID) {
            return TerminalCloseConfirmationAssessment(requiresConfirmation: false)
        }
        guard runtimeStore.existingController(for: panelID) != nil else {
            ToasttyLog.warning(
                "Skipping terminal close confirmation because the surface controller is unavailable",
                category: .terminal,
                metadata: ["panel_id": panelID.uuidString]
            )
            return nil
        }
        #if TOASTTY_HAS_GHOSTTY_KIT
        guard let assessment = GhosttySurfaceSemanticState.closeConfirmationAssessment(
            for: runtimeStore.currentGhosttySurface(for: panelID)
        ) else {
            ToasttyLog.warning(
                "Skipping terminal close confirmation because the Ghostty surface is unavailable",
                category: .terminal,
                metadata: ["panel_id": panelID.uuidString]
            )
            return nil
        }
        return assessment
        #else
        return nil
        #endif
    }

    func automationRenderSnapshot(panelID: UUID) -> TerminalPanelRenderAttachmentSnapshot {
        guard let controller = runtimeStore.existingController(for: panelID) else {
            return .missingController(panelID: panelID)
        }
        return controller.renderAttachmentSnapshot()
    }

    func automationDropFiles(_ filePaths: [String], panelID: UUID) -> AutomationFileDropResult {
        guard let controller = runtimeStore.existingController(for: panelID) else {
            return .unavailableSurface
        }

        let candidateURLs = filePaths.map { URL(fileURLWithPath: $0).standardizedFileURL }
        let fileURLs = Self.normalizedFileURLs(from: candidateURLs)
        guard fileURLs.isEmpty == false else {
            return .noFiles
        }

        if controller.handleFileDrop(fileURLs) {
            return .sent(fileCount: fileURLs.count)
        }
        return .unavailableSurface
    }

    /// Attempts to return keyboard focus to the target terminal slot host view.
    /// Returns `false` when the host view is unavailable or not ready.
    @discardableResult
    func focusPanelIfPossible(panelID: UUID) -> Bool {
        // A native view that covers the terminal takes the keyboard for it.
        if let focusCoveringInput = coveringInputFocus?(panelID) {
            return focusCoveringInput()
        }
        return focusCoordinator.focusIfPossible { [weak self] in
            guard let self,
                  let controller = self.runtimeStore.existingController(for: panelID) else {
                return nil
            }
            return TerminalFocusCoordinator.FocusTarget(
                isReadyForFocus: controller.lifecycleState.isReadyForFocus,
                focusHostViewIfNeeded: { controller.focusHostViewIfNeeded() }
            )
        }
    }

    /// Whether `responder` is the view that takes the keyboard for the
    /// panel's terminal.
    func isKeyboardFocusTarget(_ responder: NSResponder, panelID: UUID) -> Bool {
        runtimeStore.existingController(for: panelID)?.isKeyboardFocusTarget(responder) ?? false
    }

    /// The window that shows the panel's terminal.
    func terminalWindow(panelID: UUID) -> NSWindow? {
        runtimeStore.existingController(for: panelID)?.hostWindow
    }

    func focusVisibleTerminalIfPossible(panelID: UUID) -> Bool {
        guard !isCoveredByTasksView(panelID: panelID),
              let controller = runtimeStore.existingController(for: panelID),
              controller.lifecycleState.isReadyForFocus else { return false }
        return controller.focusVisibleHostViewIfNeeded()
    }

    /// Retries first-responder restoration for a specific panel host view. This
    /// covers launch/layout races where the host exists in state but is not yet
    /// attached when focus should be applied.
    func schedulePanelFocusRestore(panelID: UUID, avoidStealingKeyboardFocus: Bool = true) {
        scheduleFocusRestore(
            avoidStealingKeyboardFocus: avoidStealingKeyboardFocus
        ) {
            panelID
        }
    }

    /// Retries focus restoration for whichever panel is currently focused in a
    /// specific workspace. The panel is resolved on each retry so transient
    /// state like delayed focused-panel updates can still recover.
    func scheduleWorkspaceFocusRestore(workspaceID: UUID, avoidStealingKeyboardFocus: Bool = true) {
        scheduleFocusRestore(
            avoidStealingKeyboardFocus: avoidStealingKeyboardFocus
        ) { [weak self] in
            self?.store?.state.workspacesByID[workspaceID]?.focusedPanelID
        }
    }

    func searchState(for panelID: UUID) -> TerminalSearchState? {
        searchStateByPanelID[panelID]
    }

    func isSearchFieldFocused(panelID: UUID) -> Bool {
        searchFieldFocusedPanelID == panelID
    }

    func setSearchFieldFocused(_ focused: Bool, panelID: UUID) {
        if focused {
            searchFieldFocusedPanelID = panelID
        } else if searchFieldFocusedPanelID == panelID {
            searchFieldFocusedPanelID = nil
        }
    }

    @discardableResult
    func releaseInactiveSearchFieldFocus(activePanelID: UUID?) -> Bool {
        guard let searchFieldFocusedPanelID,
              searchFieldFocusedPanelID != activePanelID else {
            return false
        }
        self.searchFieldFocusedPanelID = nil
        return true
    }

    @discardableResult
    func startSearch(panelID: UUID) -> Bool {
        performSearchAction("start_search", panelID: panelID)
    }

    @discardableResult
    func findNext(panelID: UUID) -> Bool {
        performSearchAction("navigate_search:next", panelID: panelID)
    }

    @discardableResult
    func findPrevious(panelID: UUID) -> Bool {
        performSearchAction("navigate_search:previous", panelID: panelID)
    }

    @discardableResult
    func endSearch(panelID: UUID) -> Bool {
        cancelPendingSearchDispatch(for: panelID)
        return performSearchAction("end_search", panelID: panelID)
    }

    func updateSearchNeedle(_ needle: String, panelID: UUID) {
        guard var state = searchStateByPanelID[panelID] else {
            return
        }
        guard state.needle != needle else {
            return
        }
        state.needle = needle
        searchStateByPanelID[panelID] = state
        scheduleSearchDispatch(needle: needle, panelID: panelID)
    }

    /// Gives the terminal the keyboard on an explicit request, such as the
    /// end of a search or Select Next Split from the coordinator's dock:
    /// now, or on a retry while its view is not ready. The retry may take
    /// the keyboard from a text field, as the request means it to.
    func takeKeyboardFocus(panelID: UUID) {
        if focusPanelIfPossible(panelID: panelID) {
            return
        }
        schedulePanelFocusRestore(
            panelID: panelID,
            avoidStealingKeyboardFocus: false
        )
    }

    @discardableResult
    func focusPanelForFileDropIfPossible(_ panelID: UUID) -> Bool {
        guard let store else { return false }
        guard let selection = store.state.workspaceSelection(containingPanelID: panelID) else {
            return false
        }
        guard store.focusDroppedFilePanel(
            windowID: selection.windowID,
            workspaceID: selection.workspaceID,
            panelID: panelID
        ) else {
            return false
        }

        // External file drops are an explicit focus transfer from Finder into
        // Toastty, so restore both app activation and terminal keyboard focus.
        activateApp()
        schedulePanelFocusRestore(
            panelID: panelID,
            avoidStealingKeyboardFocus: false
        )
        return true
    }

    func prepareFileDrop(from urls: [URL], targetPanelID: UUID) -> PreparedFileDrop? {
        #if TOASTTY_HAS_GHOSTTY_KIT
        guard let store else { return nil }
        let fileURLs = Self.normalizedFileURLs(from: urls)
        guard fileURLs.isEmpty == false else { return nil }
        let state = store.state
        guard isValidDropTargetPanel(targetPanelID, state: state) else {
            return nil
        }
        guard let targetController = runtimeStore.existingController(for: targetPanelID) else {
            return nil
        }
        guard targetController.canAcceptFileDrop() else {
            return nil
        }
        return PreparedFileDrop(targetPanelID: targetPanelID, fileURLs: fileURLs)
        #else
        _ = urls
        return nil
        #endif
    }

    @discardableResult
    func handlePreparedFileDrop(_ drop: PreparedFileDrop) -> Bool {
        #if TOASTTY_HAS_GHOSTTY_KIT
        guard let store else { return false }
        let state = store.state
        guard isValidDropTargetPanel(drop.targetPanelID, state: state) else {
            ToasttyLog.warning(
                "Rejected file drop because drop-target panel is invalid",
                category: .input,
                metadata: [
                    "panel_id": drop.targetPanelID.uuidString,
                    "file_count": String(drop.fileURLs.count),
                ]
            )
            return false
        }
        guard let targetController = runtimeStore.existingController(for: drop.targetPanelID) else {
            ToasttyLog.warning(
                "Rejected file drop because drop-target controller is unavailable",
                category: .input,
                metadata: [
                    "panel_id": drop.targetPanelID.uuidString,
                    "file_count": String(drop.fileURLs.count),
                ]
            )
            return false
        }
        guard targetController.canAcceptFileDrop() else {
            ToasttyLog.warning(
                "Rejected file drop because drop-target surface is unavailable",
                category: .input,
                metadata: [
                    "panel_id": drop.targetPanelID.uuidString,
                    "file_count": String(drop.fileURLs.count),
                ]
            )
            return false
        }

        // A file drop inserts a shell-escaped path into the terminal and is a
        // local draft just like keyboard or paste input.
        noteLocalInput(panelID: drop.targetPanelID, kind: .paste)
        let handled = targetController.handleFileDrop(drop.fileURLs)
        let focusActionApplied = handled
            ? focusPanelForFileDropIfPossible(drop.targetPanelID)
            : false
        if handled {
            if !focusActionApplied {
                ToasttyLog.warning(
                    "File drop succeeded but drop-target panel focus action was rejected",
                    category: .input,
                    metadata: [
                        "panel_id": drop.targetPanelID.uuidString,
                        "file_count": String(drop.fileURLs.count),
                    ]
                )
            }
            ToasttyLog.debug(
                "Forwarded file drop to drop-target terminal",
                category: .input,
                metadata: [
                    "panel_id": drop.targetPanelID.uuidString,
                    "file_count": String(drop.fileURLs.count),
                    "focus_action_applied": focusActionApplied ? "true" : "false",
                ]
            )
        } else {
            ToasttyLog.warning(
                "Failed to forward file drop to drop-target terminal",
                category: .input,
                metadata: [
                    "panel_id": drop.targetPanelID.uuidString,
                    "file_count": String(drop.fileURLs.count),
                    "focus_action_applied": focusActionApplied ? "true" : "false",
                ]
            )
        }
        return handled
        #else
        _ = drop
        return false
        #endif
    }
}

extension TerminalRuntimeRegistry {
    @discardableResult
    func sendSplitAction(workspaceID: UUID, action: AppAction) -> Bool {
        #if TOASTTY_HAS_GHOSTTY_KIT
        return storeActionCoordinator?.sendSplitAction(workspaceID: workspaceID, action: action) ?? false
        #else
        guard let store else { return false }
        return store.sendNavigation(action)
        #endif
    }

}

private extension TerminalRuntimeRegistry {
    static func presentLocalDocumentLinkAlert(
        preferredWindowID: UUID?,
        url: URL,
        issue: LocalFileLinkResolver.UnresolvedLocalDocumentIssue
    ) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = localDocumentLinkAlertTitle(for: issue)
        alert.informativeText = localDocumentLinkAlertMessage(for: url, issue: issue)
        alert.addConfiguredButton(withTitle: "OK", behavior: .defaultAction)

        if let window = resolveWindow(id: preferredWindowID) {
            alert.beginSheetModal(for: window)
        } else {
            alert.runModal()
        }
    }

    static func localDocumentLinkAlertTitle(
        for issue: LocalFileLinkResolver.UnresolvedLocalDocumentIssue
    ) -> String {
        switch issue {
        case .fileNotFound:
            return "File not found"
        case .invalidLineNumber:
            return "Invalid line number"
        case .couldNotResolve:
            return "Couldn't resolve file link"
        }
    }

    static func localDocumentLinkAlertMessage(
        for url: URL,
        issue: LocalFileLinkResolver.UnresolvedLocalDocumentIssue
    ) -> String {
        let pathDescription = rawLocalDocumentLinkDescription(for: url)
        switch issue {
        case .fileNotFound:
            return "Toastty couldn't find \(pathDescription)."
        case .invalidLineNumber:
            return "\(pathDescription) uses an invalid line number."
        case .couldNotResolve:
            return "Toastty couldn't resolve \(pathDescription)."
        }
    }

    static func rawLocalDocumentLinkDescription(for url: URL) -> String {
        let rawPath = url.path.isEmpty ? url.absoluteString : url.path
        return "“\(rawPath)”"
    }

    static func resolveWindow(id windowID: UUID?) -> NSWindow? {
        guard let windowID else {
            return nil
        }
        return NSApp.windows.first(where: { $0.identifier?.rawValue == windowID.uuidString })
    }

    func bindStateObservation(to store: AppStore) {
        stateObservation?.cancel()
        observedWindowFontPointsByID = effectiveWindowFontPointsByID(in: store.state)
        stateObservation = store.$state.sink { [weak self] state in
            self?.handleObservedStoreState(state)
        }
    }

    func handleObservedStoreState(_ state: AppState) {
        synchronize(with: state)
        let nextWindowFontPointsByID = effectiveWindowFontPointsByID(in: state)
        applyGhosttyFontChangesIfNeeded(
            from: observedWindowFontPointsByID,
            to: nextWindowFontPointsByID
        )
        observedWindowFontPointsByID = nextWindowFontPointsByID
    }

    func scheduleFocusRestore(
        avoidStealingKeyboardFocus: Bool,
        resolvePanelID: @escaping @MainActor () -> UUID?
    ) {
        focusCoordinator.scheduleFocusRestore(
            avoidStealingKeyboardFocus: avoidStealingKeyboardFocus
        ) { [weak self] in
            guard let self,
                  let panelID = resolvePanelID(),
                  self.isCoveredByTasksView(panelID: panelID) == false,
                  self.workspaceIDCoveredByMaximizedRightPanel(panelID: panelID) == nil else {
                return false
            }
            return self.focusPanelIfPossible(panelID: panelID)
        }
    }

    /// The workspace whose maximized right panel covers the panel's split,
    /// which stays mounted at no width: its terminal must not take the
    /// keyboard while hidden.
    private func workspaceIDCoveredByMaximizedRightPanel(panelID: UUID) -> UUID? {
        guard let state = store?.state,
              let workspaceID = state.workspaceSelection(containingPanelID: panelID)?.workspaceID,
              let workspace = state.workspacesByID[workspaceID],
              let tabID = workspace.tabID(containingPanelID: panelID),
              workspace.tab(id: tabID)?.rightAuxPanelMaximized == true else {
            return nil
        }
        return workspaceID
    }

    /// Whether the Tasks view covers the panel's window, so typing must not
    /// reach the terminal underneath.
    private func isCoveredByTasksView(panelID: UUID) -> Bool {
        guard let state = store?.state,
              let windowID = state.workspaceSelection(containingPanelID: panelID)?.windowID else {
            return false
        }
        return state.windows.first { $0.id == windowID }?.showsTasksView == true
    }


    func liveTerminalPanelIDs(in state: AppState) -> Set<UUID> {
        state.workspacesByID.values.reduce(into: Set<UUID>()) { result, workspace in
            result.formUnion(workspace.allTerminalPanelIDs)
        }
    }

    func effectiveWindowFontPointsByID(in state: AppState) -> [UUID: Double] {
        Dictionary(uniqueKeysWithValues: state.windows.map { window in
            (window.id, state.effectiveTerminalFontPoints(for: window.id))
        })
    }

}

extension TerminalRuntimeRegistry {
    func setGhosttyCloseSurfaceHandler(_ handler: @escaping (UUID, Bool) -> Bool) {
        ghosttyCloseSurfaceHandler = handler
    }
}

#if TOASTTY_HAS_GHOSTTY_KIT
private extension TerminalRuntimeRegistry {
    func configureGhosttyActionHandler() {
        GhosttyRuntimeManager.shared.actionHandler = self
    }

    func applyGhosttyFontChangesIfNeeded(from previousPointsByWindowID: [UUID: Double], to nextPointsByWindowID: [UUID: Double]) {
        for windowID in Set(previousPointsByWindowID.keys).union(nextPointsByWindowID.keys) {
            guard let previousPoints = previousPointsByWindowID[windowID],
                  let nextPoints = nextPointsByWindowID[windowID],
                  abs(previousPoints - nextPoints) >= AppState.terminalFontComparisonEpsilon else {
                continue
            }
            runtimeStore.applyGhosttyFontChange(windowID: windowID, from: previousPoints, to: nextPoints)
        }
    }

    func splitSourceSurfaceState(for newPanelID: UUID) -> TerminalSplitSourceSurfaceState {
        runtimeStore.splitSourceSurfaceState(for: newPanelID)
    }

    func consumeSplitSource(for newPanelID: UUID) {
        runtimeStore.consumeSplitSource(for: newPanelID)
    }
}
#else
private extension TerminalRuntimeRegistry {
    func configureGhosttyActionHandler() {}

    func applyGhosttyFontChangesIfNeeded(from _: [UUID: Double], to _: [UUID: Double]) {}
}
#endif

#if TOASTTY_HAS_GHOSTTY_KIT
extension TerminalRuntimeRegistry {
    func panelID(forSurfaceHandle surfaceHandle: UInt) -> UUID? {
        runtimeStore.panelID(forSurfaceHandle: surfaceHandle)
    }

    #if DEBUG
    func registerSurfaceHandleForTesting(
        _ surface: ghostty_surface_t,
        for panelID: UUID,
        workspaceID: UUID,
        windowID: UUID,
        state: AppState
    ) {
        runtimeStore.registerSurfaceHandleForTesting(
            surface,
            for: panelID,
            workspaceID: workspaceID,
            windowID: windowID,
            state: state
        )
    }
    #endif

    func workspaceID(containing panelID: UUID, state: AppState) -> UUID? {
        for window in state.windows {
            for workspaceID in window.workspaceIDs {
                guard let workspace = state.workspacesByID[workspaceID] else { continue }
                guard workspace.panelState(for: panelID) != nil else { continue }
                if workspace.slotID(containingPanelID: panelID) != nil {
                    return workspaceID
                }
            }
        }
        return nil
    }
}
#endif

extension TerminalRuntimeRegistry: TerminalSurfaceControllerDelegate {
    func handleLocalInterruptKey(for panelID: UUID, kind: TerminalLocalInterruptKind) {
        _ = sessionLifecycleTracker?.handleLocalInterruptForPanelIfActive(
            panelID: panelID,
            kind: kind,
            at: Date()
        )
    }

    func handleLocalInput(for panelID: UUID, kind: TerminalLocalInputKind = .key) {
        noteLocalInput(panelID: panelID, kind: kind)
    }

    func reportKeyPress(_ press: TerminalKeyPress, for panelID: UUID) {
        keyPressObserver?(panelID, press)
    }

    private func noteLocalInput(panelID: UUID, kind: TerminalLocalInputKind = .programmatic) {
        // A person's input counts even when the observer leaves the prompt
        // open, as it does for a first Ctrl+C.
        if kind != .programmatic {
            sessionLifecycleTracker?.noteUserInput(panelID: panelID)
        }
        guard localInputObserver?(panelID, kind) != false else { return }
        sessionLifecycleTracker?.noteLocalInputForActiveSession(panelID: panelID)
    }

    @discardableResult
    func activatePanelIfNeeded(_ panelID: UUID) -> Bool {
        guard let store else {
            logActivatePanelDiagnostic(
                "activate-panel-failed",
                panelID: panelID,
                metadata: ["reason": "missing-store"]
            )
            return false
        }
        let state = store.state
        for window in state.windows {
            for workspaceID in window.workspaceIDs {
                guard let workspace = state.workspacesByID[workspaceID] else { continue }
                guard workspace.panelState(for: panelID) != nil else { continue }
                guard let slotID = workspace.slotID(containingPanelID: panelID) else {
                    logActivatePanelDiagnostic(
                        "activate-panel-failed",
                        panelID: panelID,
                        metadata: [
                            "reason": "panel-without-slot",
                            "windowID": window.id.uuidString,
                            "workspaceID": workspaceID.uuidString,
                            "selectedTabID": workspace.selectedTabID?.uuidString ?? "nil",
                            "focusedPanelIDBefore": workspace.focusedPanelID?.uuidString ?? "nil",
                        ]
                    )
                    continue
                }
                let focusedPanelIDBefore = workspace.focusedPanelID
                let selectedTabIDBefore = workspace.selectedTabID
                // This delegate is invoked by terminal mouse input, never responder restoration.
                let didFocus = store.focusPanel(containing: panelID)
                let updatedWorkspace = store.state.workspacesByID[workspaceID]
                logActivatePanelDiagnostic(
                    didFocus ? "activate-panel-focused" : "activate-panel-rejected",
                    panelID: panelID,
                    metadata: [
                        "reason": "matched-panel",
                        "windowID": window.id.uuidString,
                        "workspaceID": workspaceID.uuidString,
                        "slotID": slotID.uuidString,
                        "selectedTabIDBefore": selectedTabIDBefore?.uuidString ?? "nil",
                        "selectedTabIDAfter": updatedWorkspace?.selectedTabID?.uuidString ?? "nil",
                        "focusedPanelIDBefore": focusedPanelIDBefore?.uuidString ?? "nil",
                        "focusedPanelIDAfter": updatedWorkspace?.focusedPanelID?.uuidString ?? "nil",
                        "storeSendResult": "\(didFocus)",
                    ]
                )
                return didFocus
            }
        }
        logActivatePanelDiagnostic(
            "activate-panel-failed",
            panelID: panelID,
            metadata: ["reason": "panel-not-found"]
        )
        return false
    }

    private func logActivatePanelDiagnostic(
        _ phase: String,
        panelID: UUID,
        metadata: [String: String]
    ) {
        guard CursorDiagnostics.enabled else { return }

        var metadata = metadata
        metadata["phase"] = phase
        metadata["panelID"] = panelID.uuidString
        ToasttyLog.info(
            "terminal panel activation diagnostic",
            category: .input,
            metadata: metadata
        )
    }

    @discardableResult
    func openCommandClickLink(_ url: URL, useAlternatePlacement: Bool, from panelID: UUID) -> Bool {
        guard let store else { return false }
        let state = store.state
        let selection = state.workspaceSelection(containingPanelID: panelID)
        let preferredWindowID = selection?.windowID
        let cwd = terminalPanelState(for: panelID, state: state)?.expectedProcessWorkingDirectory
        let target = TerminalCommandClickTargetResolver.resolve(
            hoveredURL: url,
            cwd: cwd,
            useAlternatePlacement: useAlternatePlacement,
            localDocumentPreferences: store.localDocumentRoutingPreferences
        )

        let result: Bool
        let openedRightPanelInToastty: Bool
        var passthroughOpenResult: AppURLRouterOpenResult? = nil
        var passthroughExternalTarget: URL? = nil
        switch target {
        case .localDocumentFile(let path, let lineNumber, let placement):
            let outcome = store.createLocalDocumentPanelFromCommandOutcome(
                preferredWindowID: preferredWindowID,
                request: LocalDocumentPanelCreateRequest(
                    filePath: path,
                    lineNumber: lineNumber,
                    placementOverride: placement
                )
            )
            result = outcome != nil
            openedRightPanelInToastty = result && placement == .rightPanel
            if let lineNumber,
               let panelID = outcome?.panelID {
                _ = webPanelRuntimeRegistry?.requestLocalDocumentReveal(
                    panelID: panelID,
                    lineNumber: lineNumber
                )
            }
            passthroughOpenResult = nil
        case .localDirectory(let path):
            guard let workspaceID = selection?.workspaceID else {
                ToasttyLog.warning(
                    "Terminal command-click resolved to local directory without workspace selection",
                    category: .input,
                    metadata: [
                        "panel_id": panelID.uuidString,
                        "path": path,
                        "url": url.absoluteString,
                        "alternate_placement": useAlternatePlacement ? "true" : "false",
                    ]
                )
                return false
            }
            let direction: SlotSplitDirection = useAlternatePlacement ? .down : .right
            result = splitFocusedSlotInDirectionWithWorkingDirectory(
                workspaceID: workspaceID,
                direction: direction,
                workingDirectory: path
            )
            openedRightPanelInToastty = false
            passthroughOpenResult = nil
        case .localBrowserFile(let fileURL):
            let placement = store.urlRoutingPreferences.resolvedBrowserPlacement(
                alternateOpen: useAlternatePlacement
            )
            result = store.openURLInBrowser(
                preferredWindowID: preferredWindowID,
                url: fileURL,
                placement: placement
            )
            openedRightPanelInToastty = result && placement == .rightPanel
            passthroughOpenResult = nil
        case .externalLocalItem(let fileURL):
            result = openExternalURL(fileURL)
            openedRightPanelInToastty = false
            passthroughOpenResult = nil
        case .unresolvedLocalDocument(let unresolvedURL, let issue):
            presentLocalDocumentLinkAlert(preferredWindowID, unresolvedURL, issue)
            result = false
            openedRightPanelInToastty = false
            passthroughOpenResult = nil
        case .passthrough(let passthroughURL):
            let forceExternalWebOpen = useAlternatePlacement && Self.isHTTPOrHTTPSURL(passthroughURL)
            let openResult = AppURLRouter.openResult(
                passthroughURL,
                preferredWindowID: preferredWindowID,
                appStore: store,
                useAlternatePlacement: forceExternalWebOpen ? false : useAlternatePlacement,
                preferences: forceExternalWebOpen ? URLRoutingPreferences(destination: .systemBrowser) : nil,
                openExternally: { externalTarget in
                    passthroughExternalTarget = externalTarget
                    return openExternalURL(externalTarget)
                }
            )
            passthroughOpenResult = openResult
            result = openResult.didOpen
            openedRightPanelInToastty = openResult.openedRightPanelInToastty
        }

        if openedRightPanelInToastty,
           let workspaceID = selection?.workspaceID {
            _ = store.send(.exitFocusedPanelMode(workspaceID: workspaceID))
        }

        let targetMetadata: [String: String]
        let targetKind: String
        switch target {
        case .localDocumentFile(let path, let lineNumber, let placement):
            targetKind = "local_document"
            targetMetadata = [
                "resolved_path": path,
                "line_number": lineNumber.map(String.init) ?? "none",
                "placement": placement.rawValue,
            ]
        case .localDirectory(let path):
            targetKind = "local_directory"
            targetMetadata = [
                "resolved_path": path,
                "split_direction": useAlternatePlacement ? SlotSplitDirection.down.rawValue : SlotSplitDirection.right.rawValue,
            ]
        case .localBrowserFile(let fileURL):
            let placement = store.urlRoutingPreferences.resolvedBrowserPlacement(
                alternateOpen: useAlternatePlacement
            )
            targetKind = "local_browser_file"
            targetMetadata = [
                "resolved_url": fileURL.absoluteString,
                "placement": placement.rawValue,
            ]
        case .externalLocalItem(let fileURL):
            targetKind = "external_local_item"
            targetMetadata = [
                "resolved_url": fileURL.absoluteString,
            ]
        case .unresolvedLocalDocument(let unresolvedURL, let issue):
            targetKind = "unresolved_local_document"
            targetMetadata = [
                "resolved_url": unresolvedURL.absoluteString,
                "issue": issue.rawValue,
            ]
        case .passthrough(let passthroughURL):
            targetKind = "passthrough"
            targetMetadata = [
                "resolved_url": passthroughURL.absoluteString,
            ]
        }

        var metadata: [String: String] = [
            "panel_id": panelID.uuidString,
            "url": url.absoluteString,
            "target_kind": targetKind,
            "alternate_placement": useAlternatePlacement ? "true" : "false",
            "result": result ? "true" : "false",
        ]
        if let preferredWindowID {
            metadata["preferred_window_id"] = preferredWindowID.uuidString
        }
        if let workspaceID = selection?.workspaceID {
            metadata["workspace_id"] = workspaceID.uuidString
        }
        if let cwd {
            metadata["cwd"] = cwd
        }
        metadata.merge(targetMetadata) { _, new in new }
        if let passthroughOpenResult {
            metadata.merge(
                Self.passthroughOpenResultMetadata(
                    passthroughOpenResult,
                    externalTarget: passthroughExternalTarget
                )
            ) { _, new in new }
        }

        if case .passthrough(let passthroughURL) = target,
           let reason = Self.suspiciousCommandClickPassthroughReason(for: passthroughURL) {
            var passthroughMetadata = metadata
            passthroughMetadata["passthrough_reason"] = reason
            ToasttyLog.warning(
                "Terminal command-click local-looking link fell through to passthrough routing",
                category: .input,
                metadata: passthroughMetadata
            )
        }

        if result {
            ToasttyLog.info(
                "Resolved terminal command-click link",
                category: .input,
                metadata: metadata
            )
        } else {
            ToasttyLog.warning(
                "Failed to open resolved terminal command-click link",
                category: .input,
                metadata: metadata
            )
        }
        return result
    }

    private static func passthroughOpenResultMetadata(
        _ result: AppURLRouterOpenResult,
        externalTarget: URL?
    ) -> [String: String] {
        var metadata: [String: String]
        switch result {
        case .openedInToastty(let route):
            metadata = [
                "passthrough_open_result": "opened_in_toastty",
                "passthrough_open_route": appURLRouteDescription(route),
            ]
        case .openedExternally(let externalURL):
            metadata = [
                "passthrough_open_result": "opened_externally",
                "passthrough_external_url": externalURL.absoluteString,
            ]
        case .failed:
            metadata = [
                "passthrough_open_result": "failed",
            ]
        }

        if let externalTarget {
            metadata["passthrough_external_target"] = externalTarget.absoluteString
        }
        return metadata
    }

    private static func isHTTPOrHTTPSURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else {
            return false
        }
        return scheme == "http" || scheme == "https"
    }

    private static func appURLRouteDescription(_ route: AppURLRoute) -> String {
        switch route {
        case .external:
            return "external"
        case .localDocument:
            return "local_document"
        case .toasttyBrowser(let placement):
            return "toastty_browser:\(placement.rawValue)"
        }
    }

    private static func suspiciousCommandClickPassthroughReason(for url: URL) -> String? {
        if let scheme = url.scheme?.lowercased() {
            if scheme == "file" {
                return "file-url"
            }

            if suspiciousLocalDocumentLineSuffixURL(url) {
                return "supported-local-document-line-suffix"
            }

            return nil
        }

        let path = url.path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard path.isEmpty == false else {
            return nil
        }

        if path.hasPrefix("/") {
            return "absolute-path"
        }

        if path.hasPrefix("~/") {
            return "home-relative-path"
        }

        if path.hasPrefix(".") || path.contains("/") {
            return "relative-path"
        }

        if LocalDocumentClassifier.format(forFilePath: path) != nil {
            return "supported-local-document-name"
        }

        return nil
    }

    private static func suspiciousLocalDocumentLineSuffixURL(_ url: URL) -> Bool {
        let absoluteString = url.absoluteString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let separatorIndex = absoluteString.firstIndex(of: ":") else {
            return false
        }

        let candidatePath = String(absoluteString[..<separatorIndex])
        let suffix = String(absoluteString[absoluteString.index(after: separatorIndex)...])
        guard candidatePath.isEmpty == false,
              suffix.isEmpty == false,
              suffix.allSatisfy(\.isNumber),
              LocalDocumentClassifier.format(forFilePath: candidatePath) != nil else {
            return false
        }

        return true
    }

    func newTaskFromSelection(_ selectionText: String, from panelID: UUID) {
        presentQuickEntryFromSelection?(selectionText, panelID)
    }

    @discardableResult
    func openSearchSelectionURL(_ url: URL, from panelID: UUID) -> Bool {
        guard let store else { return false }
        let preferredWindowID = store.state.workspaceSelection(containingPanelID: panelID)?.windowID
        return AppURLRouter.open(
            url,
            preferredWindowID: preferredWindowID,
            appStore: store,
            requestLocalDocumentReveal: { [weak self] panelID, lineNumber in
                self?.webPanelRuntimeRegistry?.requestLocalDocumentReveal(panelID: panelID, lineNumber: lineNumber) ?? false
            }
        )
    }

    func resolveShellIntegrationShellPath(preferredWindowID: UUID?) -> String? {
        #if TOASTTY_HAS_GHOSTTY_KIT
        guard let store, let metadataService else {
            return nil
        }
        guard let selection = store.commandSelection(preferredWindowID: preferredWindowID) else {
            return nil
        }

        let candidateWorkspaces = [selection.workspace] + selection.window.workspaceIDs.compactMap { workspaceID in
            guard workspaceID != selection.workspace.id else {
                return nil
            }
            return store.state.workspacesByID[workspaceID]
        }

        for workspace in candidateWorkspaces {
            for panelID in Self.shellIntegrationCandidatePanelIDs(in: workspace) {
                if let shellPath = metadataService.resolveShellExecutablePath(panelID: panelID) {
                    return shellPath
                }
            }
        }

        return nil
        #else
        _ = preferredWindowID
        return nil
        #endif
    }

    private func terminalPanelState(
        for panelID: UUID,
        state: AppState
    ) -> TerminalPanelState? {
        guard let selection = state.workspaceSelection(containingPanelID: panelID),
              case .terminal(let terminalState)? = selection.workspace.panelState(for: panelID) else {
            return nil
        }
        return terminalState
    }

    #if TOASTTY_HAS_GHOSTTY_KIT
    func splitSourceSurfaceState(forNewPanelID panelID: UUID) -> TerminalSplitSourceSurfaceState {
        splitSourceSurfaceState(for: panelID)
    }

    func consumeSplitSource(forNewPanelID panelID: UUID) {
        consumeSplitSource(for: panelID)
    }

    func hasPendingManagedAgentRestore(for panelID: UUID) -> Bool {
        managedAgentRestoreState(panelID: panelID) == .pending
    }

    func surfaceLaunchConfiguration(for panelID: UUID) -> TerminalSurfaceLaunchConfiguration {
        let baseEnvironmentVariables = launchContextEnvironment(for: panelID)
        logSurfaceLaunchEnvironmentIfNeeded(panelID: panelID, environment: baseEnvironmentVariables)

        if let restoredManagedLaunch = restoredManagedLaunchesByPanelID[panelID],
           restoredManagedLaunch.surfaceLaunchCompleted {
            return restoredManagedLaunch.configuration
        }

        guard launchedProfiledPanelIDs.contains(panelID) == false else {
            discardPendingRestoredManagedLaunch(for: panelID)
            return TerminalSurfaceLaunchConfiguration(environmentVariables: baseEnvironmentVariables)
        }
        guard let store,
              let workspaceID = workspaceID(containing: panelID, state: store.state),
              let workspace = store.state.workspacesByID[workspaceID],
              case .terminal(let terminalState)? = workspace.panelState(for: panelID) else {
            discardPendingRestoredManagedLaunch(for: panelID)
            return TerminalSurfaceLaunchConfiguration(environmentVariables: baseEnvironmentVariables)
        }

        if managedAgentRestoreVeto?(panelID) == true {
            discardPendingRestoredManagedLaunch(for: panelID)
            return profileLaunchConfiguration(
                panelID: panelID,
                terminalState: terminalState,
                baseEnvironmentVariables: baseEnvironmentVariables
            )
        }

        let launchReason = launchReason(for: panelID)
        switch ManagedAgentResumeResolver.resolve(
            panelID: panelID,
            terminalState: terminalState,
            launchReason: launchReason,
            baseEnvironmentVariables: baseEnvironmentVariables,
            agentCatalog: agentCatalogProvider?.catalog ?? .empty
        ) {
        case .none:
            discardPendingRestoredManagedLaunch(for: panelID)
            break
        case .clearRecord(let reason):
            discardPendingRestoredManagedLaunch(for: panelID)
            ToasttyLog.warning(
                "Launching restored pane without managed agent resume because the stored record is invalid",
                category: .terminal,
                metadata: [
                    "panel_id": panelID.uuidString,
                    "reason": reason.rawValue,
                    "agent": terminalState.resumeRecord?.agent.rawValue ?? "none",
                ]
            )
            _ = store.send(.updateTerminalPanelResumeRecord(panelID: panelID, resumeRecord: nil))
        case .skipResume(let notice):
            discardPendingRestoredManagedLaunch(for: panelID)
            ToasttyLog.warning(
                "Launching restored pane without managed agent resume because its working directory no longer exists",
                category: .terminal,
                metadata: [
                    "panel_id": panelID.uuidString,
                    "agent": terminalState.resumeRecord?.agent.rawValue ?? "none",
                    "cwd": terminalState.resumeRecord?.cwd ?? "none",
                ]
            )
            restoreNoticeQueuedAtByPanelID[panelID] = Date()
            return Self.addingRestoreNotice(
                notice,
                to: profileLaunchConfiguration(
                    panelID: panelID,
                    terminalState: terminalState,
                    baseEnvironmentVariables: baseEnvironmentVariables
                )
            )
        case .launch(let configuration):
            if let restoredManagedLaunch = restoredManagedLaunchConfiguration(
                panelID: panelID,
                terminalState: terminalState,
                fallbackConfiguration: configuration
            ) {
                return restoredManagedLaunch
            }
            ToasttyLog.warning(
                "Launching restored pane without managed agent resume command because sidebar session preparation failed",
                category: .terminal,
                metadata: [
                    "panel_id": panelID.uuidString,
                    "agent": terminalState.resumeRecord?.agent.rawValue ?? "none",
                ]
            )
            return TerminalSurfaceLaunchConfiguration(
                environmentVariables: configuration.environmentVariables,
                workingDirectoryOverride: configuration.workingDirectoryOverride
            )
        }

        return profileLaunchConfiguration(
            panelID: panelID,
            terminalState: terminalState,
            baseEnvironmentVariables: baseEnvironmentVariables
        )
    }

    /// Consumes the restore notice's command-finished signal for `panelID`,
    /// returning true when that finish was the notice rather than the agent.
    func consumeRestoreNoticeCommandFinish(panelID: UUID) -> Bool {
        guard let queuedAt = restoreNoticeQueuedAtByPanelID.removeValue(forKey: panelID) else {
            return false
        }
        return Date().timeIntervalSince(queuedAt) < Self.restoreNoticeFinishWindow
    }

    /// Prints the notice through the shell before any profile startup command.
    /// Ghostty can only type into a terminal, so the typed command reads the
    /// text from the environment to keep the visible line short. The leading
    /// space keeps it out of history in shells that honor that.
    static func addingRestoreNotice(
        _ notice: String,
        to configuration: TerminalSurfaceLaunchConfiguration
    ) -> TerminalSurfaceLaunchConfiguration {
        var configuration = configuration
        configuration.environmentVariables[ToasttyLaunchContextEnvironment.restoreNoticeKey] = notice
        let printNotice = " printf '%s\\n' \"$\(ToasttyLaunchContextEnvironment.restoreNoticeKey)\""
        configuration.initialInput = [printNotice, configuration.normalizedInitialInput]
            .compactMap { $0 }
            .joined(separator: "\n")
        return configuration
    }

    private func profileLaunchConfiguration(
        panelID: UUID,
        terminalState: TerminalPanelState,
        baseEnvironmentVariables: [String: String]
    ) -> TerminalSurfaceLaunchConfiguration {
        let catalog = terminalProfileProvider?.catalog ?? .empty
        switch TerminalProfileLaunchResolver.resolve(
            panelID: panelID,
            terminalState: terminalState,
            catalog: catalog,
            restoredTerminalPanelIDsAwaitingLaunch: restoredTerminalPanelIDsAwaitingLaunch,
            launchedProfiledPanelIDs: launchedProfiledPanelIDs,
            baseEnvironmentVariables: baseEnvironmentVariables
        ) {
        case .none:
            return TerminalSurfaceLaunchConfiguration(environmentVariables: baseEnvironmentVariables)
        case .missingProfile(let profileID, let reason):
            ToasttyLog.warning(
                "Launching profiled pane without startup command because the profile is unavailable",
                category: .terminal,
                metadata: [
                    "panel_id": panelID.uuidString,
                    "profile_id": profileID,
                    "launch_reason": reason.rawValue,
                ]
            )
            return TerminalSurfaceLaunchConfiguration(environmentVariables: baseEnvironmentVariables)
        case .launch(let configuration):
            if Self.shouldSuppressProfileStartupCommandTitle(configuration.initialInput) {
                // Seed cleanup before the surface starts emitting title callbacks so the
                // literal launch wrapper title cannot win the first race on fresh panes.
                profiledTerminalPanelIDsAwaitingStartupTitleCleanup.insert(panelID)
            }
            return configuration
        }
    }

    private func discardPendingRestoredManagedLaunch(for panelID: UUID) {
        guard let launch = restoredManagedLaunchesByPanelID.removeValue(forKey: panelID) else {
            return
        }
        queuedBackgroundRestorePanelIDs.removeAll { $0 == panelID }
        restoredManagedLaunchSubmitTasksByPanelID.removeValue(forKey: panelID)?.cancel()
        restoredManagedLaunchPlanner?.discardManagedLaunch(sessionID: launch.sessionID)
    }

    private func restoredManagedLaunchConfiguration(
        panelID: UUID,
        terminalState: TerminalPanelState,
        fallbackConfiguration: TerminalSurfaceLaunchConfiguration
    ) -> TerminalSurfaceLaunchConfiguration? {
        if let existingLaunch = restoredManagedLaunchesByPanelID[panelID] {
            return existingLaunch.configuration
        }

        guard let restoredManagedLaunchPlanner,
              let record = terminalState.resumeRecord,
              var argv = ManagedAgentResumeResolver.resumeArgv(
                  for: record,
                  agentCatalog: agentCatalogProvider?.catalog ?? .empty
              ) else {
            return nil
        }
        let isCoordinator = store?.state.coordinator?.panelID == panelID
        // Only a conversation that runs in the coordinator's folder gets the
        // user's policy and the coordinator's outage approval. Another agent
        // that someone started in the coordinator's terminal, in another
        // folder, does not.
        let coordinatorFolder = isCoordinator
            ? coordinatorDirectoryURL.flatMap { directoryURL in
                CoordinatorFolder.isSameDirectory(record.cwd, directoryURL) ? CoordinatorFolder(directoryURL: directoryURL) : nil
            }
            : nil
        if isCoordinator {
            // A resumed Codex coordinator reads all of its instructions, as
            // at its first start.
            argv = AgentLaunchArgumentOverrideAdapter.applying(
                codexProjectDocMaxBytes: CoordinatorFolder.codexProjectDocMaxBytes,
                to: argv,
                agent: record.agent,
                profileID: record.agent.rawValue
            )
        }
        if let coordinatorFolder, record.agent == .codex {
            argv = AgentLaunchArgumentOverrideAdapter.applying(
                codexDeveloperInstructions: coordinatorFolder.codexDeveloperInstructions(),
                to: argv,
                agent: record.agent,
                profileID: record.agent.rawValue
            )
        }

        do {
            let restoredScopedWorkspaceIDs = restoredScopedWorkspaceIDs(from: record)
            let plan = try restoredManagedLaunchPlanner.prepareRestoredManagedLaunch(
                ManagedAgentLaunchRequest(
                    agent: record.agent,
                    panelID: panelID,
                    argv: argv,
                    cwd: record.cwd,
                    isCoordinator: coordinatorFolder != nil
                ),
                inheritedScopedWorkspaceIDs: restoredScopedWorkspaceIDs
            )

            var commandEnvironment = plan.environment
            if isCoordinator {
                commandEnvironment.merge(coordinatorLaunchEnvironment, uniquingKeysWith: { _, new in new })
            }
            commandEnvironment[ToasttyLaunchContextEnvironment.launchReasonKey] = TerminalLaunchReason.restore.rawValue
            commandEnvironment[ToasttyLaunchContextEnvironment.managedAgentShimBypassKey] = "1"
            commandEnvironment["TOASTTY_MANAGED_AGENT_RESUME_PROVIDER"] = record.agent.rawValue
            commandEnvironment["TOASTTY_MANAGED_AGENT_NATIVE_SESSION_ID"] = record.nativeSessionID
            // Clear the payload for the launched command. Clear it inside
            // the evaluated line so shells such as fish can expand it first.
            commandEnvironment[Self.restoredAgentCommandEnvironmentKey] = ""

            var shellEnvironment = fallbackConfiguration.environmentVariables
            shellEnvironment[Self.restoredAgentCommandEnvironmentKey] = ShellCommandRenderer.render(
                argv: plan.argv,
                environment: commandEnvironment
            )

            let configuration = TerminalSurfaceLaunchConfiguration(
                environmentVariables: shellEnvironment,
                workingDirectoryOverride: fallbackConfiguration.workingDirectoryOverride
            )
            restoredManagedLaunchesByPanelID[panelID] = RestoredManagedLaunch(
                sessionID: plan.sessionID,
                configuration: configuration,
                surfaceLaunchCompleted: false,
                commandSubmittedAt: nil
            )
            let metadata = restoredManagedLaunchMetadata(
                panelID: panelID,
                sessionID: plan.sessionID,
                record: record
            )
            ToasttyLog.info(
                "Launching restored pane with managed agent native resume and session sidebar tracking",
                category: .terminal,
                metadata: metadata
            )
            return configuration
        } catch {
            ToasttyLog.warning(
                "Could not prepare restored managed agent resume with sidebar session tracking",
                category: .terminal,
                metadata: [
                    "panel_id": panelID.uuidString,
                    "agent": record.agent.rawValue,
                    "native_session_id": record.nativeSessionID,
                    "error": error.localizedDescription,
                ]
            )
            return nil
        }
    }

    private func restoredScopedWorkspaceIDs(from record: ManagedAgentResumeRecord) -> Set<UUID>? {
        guard let scopedWorkspaceIDs = record.scopedWorkspaceIDs else { return nil }
        guard let store else { return scopedWorkspaceIDs }
        return scopedWorkspaceIDs.intersection(Set(store.state.workspacesByID.keys))
    }

    private func restoredManagedLaunchMetadata(
        panelID: UUID,
        sessionID: String,
        record: ManagedAgentResumeRecord
    ) -> [String: String] {
        var metadata: [String: String]
        if let state = store?.state,
           let entry = WorkspaceLayoutSnapshot(state: state).panelLogEntry(panelID: panelID) {
            metadata = entry.metadata
        } else {
            metadata = [
                "panel_id": panelID.uuidString,
                "agent": record.agent.rawValue,
                "native_session_id": record.nativeSessionID,
                "cwd": record.cwd,
                "session_file_basename": (record.sessionFilePath as NSString).lastPathComponent,
            ]
        }
        metadata["session_id"] = sessionID
        metadata["launch_reason"] = TerminalLaunchReason.restore.rawValue
        metadata["will_auto_resume"] = "true"
        return metadata
    }

    private func launchContextEnvironment(for panelID: UUID) -> [String: String] {
        let baseEnvironmentVariables = baseLaunchEnvironmentProvider?(panelID) ?? [:]
        return baseEnvironmentVariables.merging([
            ToasttyLaunchContextEnvironment.launchReasonKey: launchReason(for: panelID).rawValue,
        ], uniquingKeysWith: { _, new in new })
    }

    private func launchReason(for panelID: UUID) -> TerminalLaunchReason {
        restoredTerminalPanelIDsAwaitingLaunch.contains(panelID) ? .restore : .create
    }

    func profileStartupCommandAwaitingTitleCleanup(
        panelID: UUID,
        terminalState: TerminalPanelState
    ) -> String? {
        guard profiledTerminalPanelIDsAwaitingStartupTitleCleanup.contains(panelID),
              let profileBinding = terminalState.profileBinding,
              let profile = terminalProfileProvider?.catalog.profile(id: profileBinding.profileID),
              Self.shouldSuppressProfileStartupCommandTitle(profile.startupCommand) else {
            return nil
        }
        return profile.startupCommand
    }

    func markProfileLaunchTitleCleanupCompleted(panelID: UUID) {
        profiledTerminalPanelIDsAwaitingStartupTitleCleanup.remove(panelID)
    }

    /// Reserve the first native launch for the saved Coordinator. The owner
    /// of its launch releases the peers. The deadline starts only when a
    /// peer actually has a command ready to submit.
    func prioritizeRestoredCoordinator() {
        guard restoredTerminalPanelIDsAwaitingLaunch.count > 1,
              let state = store?.state, let location = state.coordinator, let panelID = location.panelID,
              restoredTerminalPanelIDsAwaitingLaunch.contains(panelID),
              case .terminal(let terminal)? = state.workspacesByID[location.workspaceID]?.panelState(for: panelID),
              let record = terminal.resumeRecord, let coordinatorDirectoryURL,
              CoordinatorFolder.isSameDirectory(record.cwd, coordinatorDirectoryURL),
              case .launch = ManagedAgentResumeResolver.resolve(
                  panelID: panelID, terminalState: terminal, launchReason: .restore,
                  agentCatalog: agentCatalogProvider?.catalog ?? .empty
              ) else { return }
        priorityCoordinatorPanelID = panelID
    }

    func finishCoordinatorRestorePriority(for panelID: UUID, reason: String) {
        guard priorityCoordinatorPanelID == panelID else { return }
        priorityCoordinatorPanelID = nil
        coordinatorHeadStartTimeout?.cancel()
        coordinatorHeadStartTimeout = nil
        let peers = queuedBackgroundRestorePanelIDs
        if !peers.isEmpty {
            ToasttyLog.info("Released peer restores after Coordinator head start", category: .terminal, metadata: [
                "panel_id": panelID.uuidString, "peer_count": String(peers.count), "reason": reason,
            ])
        }
        queuedBackgroundRestorePanelIDs.removeAll()
        for peer in peers {
            scheduleRestoredManagedLaunchSubmission(for: peer)
        }
    }

    func markInitialSurfaceLaunchCompleted(for panelID: UUID) {
        restoredTerminalPanelIDsAwaitingLaunch.remove(panelID)
        if restoredManagedLaunchesByPanelID[panelID] != nil {
            restoredManagedLaunchesByPanelID[panelID]?.surfaceLaunchCompleted = true
            scheduleRestoredManagedLaunchSubmission(for: panelID)
        } else if priorityCoordinatorPanelID == panelID, managedAgentRestoreVeto?(panelID) != true {
            // A terminal restore could not prepare a launch for this record.
            finishCoordinatorRestorePriority(for: panelID, reason: "terminalUnavailable")
        }
        guard let store,
              let workspaceID = workspaceID(containing: panelID, state: store.state),
              let workspace = store.state.workspacesByID[workspaceID],
              case .terminal(let terminalState)? = workspace.panelState(for: panelID),
              terminalState.profileBinding != nil else {
            return
        }
        launchedProfiledPanelIDs.insert(panelID)
    }

    private func scheduleRestoredManagedLaunchSubmission(for panelID: UUID) {
        let isCoordinator = store?.state.coordinator?.panelID == panelID
        if let coordinator = priorityCoordinatorPanelID, panelID != coordinator {
            if !queuedBackgroundRestorePanelIDs.contains(panelID) {
                queuedBackgroundRestorePanelIDs.append(panelID)
                restoredManagedLaunchesByPanelID[panelID]?.waitedForCoordinator = true
            }
            if coordinatorHeadStartTimeout == nil {
                let deadline = ContinuousClock.now + .seconds(1)
                coordinatorHeadStartTimeout = Task { @MainActor [weak self] in
                    try? await Task.sleep(until: deadline, clock: .continuous)
                    guard !Task.isCancelled else { return }
                    self?.finishCoordinatorRestorePriority(for: coordinator, reason: "deadline")
                }
            }
            return
        }
        if batchesBackgroundRestores && !isCoordinator &&
            store?.state.selectedWorkspaceSelection()?.workspace.focusedPanelID != panelID {
            guard restoredManagedLaunchSubmitTasksByPanelID[panelID] == nil,
                  !queuedBackgroundRestorePanelIDs.contains(panelID) else { return }
            queuedBackgroundRestorePanelIDs.append(panelID)
            scheduleBackgroundRestoreBatch()
        } else {
            startRestoredManagedLaunchSubmission(for: panelID, isCoordinator: isCoordinator)
        }
    }

    private func scheduleBackgroundRestoreBatch() {
        guard backgroundRestoreBatchTask == nil, !queuedBackgroundRestorePanelIDs.isEmpty else { return }
        backgroundRestoreBatchTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.backgroundRestoreBatchInterval)
            guard !Task.isCancelled, let self else { return }
            backgroundRestoreBatchTask = nil
            let batch = queuedBackgroundRestorePanelIDs.prefix(Self.backgroundRestoreBatchSize)
            queuedBackgroundRestorePanelIDs.removeFirst(batch.count)
            for panelID in batch {
                startRestoredManagedLaunchSubmission(for: panelID, isCoordinator: false)
            }
            scheduleBackgroundRestoreBatch()
        }
    }

    private func startRestoredManagedLaunchSubmission(for panelID: UUID, isCoordinator: Bool) {
        guard restoredManagedLaunchSubmitTasksByPanelID[panelID] == nil,
              let launch = restoredManagedLaunchesByPanelID[panelID] else { return }
        let sessionID = launch.sessionID
        let timeout = isCoordinator ? Self.restoredCoordinatorLaunchSubmitTimeout : Self.restoredManagedLaunchSubmitTimeout
        let deadline = Date().addingTimeInterval(timeout)
        restoredManagedLaunchSubmitTasksByPanelID[panelID] = Task { @MainActor [weak self] in
            await self?.submitRestoredManagedLaunchCommand(
                panelID: panelID,
                sessionID: sessionID,
                waitsForShellPrompt: isCoordinator,
                deadline: deadline
            )
        }
    }

    private func submitRestoredManagedLaunchCommand(
        panelID: UUID,
        sessionID: String,
        waitsForShellPrompt: Bool,
        deadline: Date
    ) async {
        while Task.isCancelled == false {
            guard let launch = restoredManagedLaunchesByPanelID[panelID],
                  launch.sessionID == sessionID else {
                restoredManagedLaunchSubmitTasksByPanelID.removeValue(forKey: panelID)
                return
            }
            let now = Date()

            if let commandSubmittedAt = launch.commandSubmittedAt {
                let currentPromptState = promptState(panelID: panelID)
                let commandHasLeftPrompt = currentPromptState == .busy || currentPromptState == .exited
                let postSubmitGraceElapsed = now.timeIntervalSince(commandSubmittedAt)
                    >= Self.restoredManagedLaunchPostSubmitGraceInterval
                if commandHasLeftPrompt || postSubmitGraceElapsed {
                    restoredManagedLaunchesByPanelID.removeValue(forKey: panelID)
                    restoredManagedLaunchSubmitTasksByPanelID.removeValue(forKey: panelID)
                    ToasttyLog.info(
                        "Completed restored managed agent resume command handoff",
                        category: .terminal,
                        metadata: [
                            "panel_id": panelID.uuidString,
                            "session_id": launch.sessionID,
                            "prompt_state": String(describing: currentPromptState),
                        ]
                    )
                    return
                }

                try? await Task.sleep(nanoseconds: Self.restoredManagedLaunchSubmitRetryDelayNanoseconds)
                continue
            }

            let currentPromptState = promptState(panelID: panelID)
            let shellWasAtPrompt = currentPromptState == .idleAtPrompt
            // The Coordinator waits for its first prompt. Ordinary panes
            // also support shells that never report a prompt marker.
            let delivery = waitsForShellPrompt && !shellWasAtPrompt
                ? .unavailable
                : sendRestoredManagedLaunchCommand(panelID: panelID)
            if delivery != .unavailable {
                var submittedLaunch = launch
                submittedLaunch.commandSubmittedAt = now
                restoredManagedLaunchesByPanelID[panelID] = submittedLaunch
                // This handoff ends when the shell is busy or after a short
                // grace. The session keeps its own wait for the command start,
                // so a slow shell's prompt does not end the restored session.
                sessionLifecycleTracker?.noteManagedLaunchCommandSubmitted(
                    sessionID: launch.sessionID,
                    shellWasAtPrompt: shellWasAtPrompt,
                    at: now
                )
                let metadata = [
                    "panel_id": panelID.uuidString,
                    "session_id": launch.sessionID,
                    "prompt_state": String(describing: currentPromptState),
                    "input_bytes": String(Self.restoredAgentInput.utf8.count),
                ]
                finishCoordinatorRestorePriority(for: panelID, reason: "terminalSubmitted")
                if delivery == .uncertain {
                    // The pasted text may still be on the prompt. Stop
                    // retries and keep fresh launches out of this terminal
                    // until the shell reports that a command finished.
                    uncertainRestoredManagedLaunchPanelIDs.insert(panelID)
                    ToasttyLog.warning("Could not confirm restored managed agent resume submission", category: .terminal, metadata: metadata)
                } else {
                    ToasttyLog.info("Submitted restored managed agent resume command", category: .terminal, metadata: metadata)
                }
                continue
            }

            guard now < deadline else {
                restoredManagedLaunchesByPanelID.removeValue(forKey: panelID)
                restoredManagedLaunchSubmitTasksByPanelID.removeValue(forKey: panelID)
                restoredManagedLaunchPlanner?.discardManagedLaunch(sessionID: launch.sessionID)
                ToasttyLog.warning(
                    "Discarded restored managed agent resume after command submission timed out",
                    category: .terminal,
                    metadata: [
                        "panel_id": panelID.uuidString,
                        "session_id": launch.sessionID,
                        "prompt_state": String(describing: currentPromptState),
                        "waiting_for_prompt": String(waitsForShellPrompt && !shellWasAtPrompt),
                    ]
                )
                return
            }

            try? await Task.sleep(nanoseconds: Self.restoredManagedLaunchSubmitRetryDelayNanoseconds)
        }
    }

    private func sendRestoredManagedLaunchCommand(panelID: UUID) -> TerminalInputDeliveryResult {
        if let restoredManagedLaunchSubmitterForTesting {
            return restoredManagedLaunchSubmitterForTesting(Self.restoredAgentInput, panelID)
        }
        // A delayed resume can arrive after the user has started typing.
        // Send it to its PTY without moving the keyboard to a background pane.
        let isBackground = (batchesBackgroundRestores || restoredManagedLaunchesByPanelID[panelID]?.waitedForCoordinator == true) &&
            store?.state.selectedWorkspaceSelection()?.workspace.focusedPanelID != panelID
        return sendManagedAgentCommandResult(
            Self.restoredAgentInput,
            panelID: panelID,
            focusPolicy: isBackground ? .preserveFirstResponder : .focusTarget
        )
    }

    func registerSurfaceHandle(_ surface: ghostty_surface_t, for panelID: UUID) {
        register(surface: surface, for: panelID)
    }

    func unregisterSurfaceHandle(_ surface: ghostty_surface_t, for panelID: UUID) {
        unregister(surface: surface, for: panelID)
    }

    func surfaceCreationChildPIDSnapshot() -> Set<pid_t> {
        snapshotChildPIDsForSurfaceCreation()
    }

    func registerSurfaceChildPIDAfterCreation(
        panelID: UUID,
        previousChildren: Set<pid_t>,
        expectedWorkingDirectory: String?,
        isRestoredLaunch: Bool
    ) {
        registerChildPIDAfterSurfaceCreation(
            panelID: panelID,
            previousChildren: previousChildren,
            expectedWorkingDirectory: expectedWorkingDirectory,
            isRestoredLaunch: isRestoredLaunch
        )
    }

    func requestImmediateProcessWorkingDirectoryRefresh(
        panelID: UUID,
        source: String
    ) {
        metadataService?.requestImmediateWorkingDirectoryRefresh(
            panelID: panelID,
            source: source
        )
    }
    #endif
}

extension TerminalRuntimeRegistry {
    static func normalizedFileURLs(from urls: [URL]) -> [URL] {
        var normalized: [URL] = []
        var seenPaths: Set<String> = []

        for url in urls {
            guard url.isFileURL else { continue }
            let fileURL = url.standardizedFileURL
            let path = fileURL.path
            guard seenPaths.insert(path).inserted else { continue }
            normalized.append(fileURL)
        }

        return normalized
    }
}

#if TOASTTY_HAS_GHOSTTY_KIT
private extension TerminalRuntimeRegistry {
    func resolvedActionPanelID(in workspace: WorkspaceState) -> UUID? {
        if let focusedPanelID = workspace.focusedPanelID,
           workspace.panelState(for: focusedPanelID) != nil,
           workspace.slotID(containingPanelID: focusedPanelID) != nil {
            return focusedPanelID
        }

        for tab in workspace.orderedTabs {
            for leaf in tab.layoutTree.allSlotInfos {
                let panelID = leaf.panelID
                if tab.panels[panelID] != nil {
                    return panelID
                }
            }
        }

        return nil
    }

    static func shellIntegrationCandidatePanelIDs(in workspace: WorkspaceState) -> [UUID] {
        var candidatePanelIDs: [UUID] = []

        if let focusedPanelID = workspace.focusedPanelID,
           case .terminal = workspace.panelState(for: focusedPanelID),
           workspace.slotID(containingPanelID: focusedPanelID) != nil {
            candidatePanelIDs.append(focusedPanelID)
        }

        for tab in workspace.orderedTabs {
            for leaf in tab.layoutTree.allSlotInfos {
                let panelID = leaf.panelID
                guard candidatePanelIDs.contains(panelID) == false,
                      case .terminal = tab.panels[panelID] else {
                    continue
                }
                candidatePanelIDs.append(panelID)
            }
        }

        return candidatePanelIDs
    }

    func isValidDropTargetPanel(_ panelID: UUID, state: AppState) -> Bool {
        guard let workspaceID = workspaceID(containing: panelID, state: state),
              let workspace = state.workspacesByID[workspaceID],
              let panelState = workspace.panelState(for: panelID),
              case .terminal = panelState,
              workspace.slotID(containingPanelID: panelID) != nil else {
            return false
        }
        return true
    }

    func register(surface: ghostty_surface_t, for panelID: UUID) {
        runtimeStore.register(surface: surface, for: panelID)
    }

    func unregister(surface: ghostty_surface_t, for panelID: UUID) {
        runtimeStore.unregister(surface: surface, for: panelID)
        workspaceMaintenanceService?.handleSurfaceUnregister(panelID: panelID)
    }

    func prefersNativeCWDSignal(panelID: UUID) -> Bool {
        metadataService?.prefersNativeCWDSignal(panelID: panelID) ?? false
    }

    func shouldRunProcessCWDFallbackPoll(panelID: UUID, now: Date = Date()) -> Bool {
        metadataService?.shouldRunProcessCWDFallbackPoll(panelID: panelID, now: now) ?? true
    }

    func recordProcessCWDFallbackPoll(panelID: UUID, now: Date = Date()) {
        metadataService?.recordProcessCWDFallbackPoll(panelID: panelID, now: now)
    }

    func snapshotChildPIDsForSurfaceCreation() -> Set<pid_t> {
        metadataService?.snapshotChildPIDsForSurfaceCreation() ?? []
    }

    func registerChildPIDAfterSurfaceCreation(
        panelID: UUID,
        previousChildren: Set<pid_t>,
        expectedWorkingDirectory: String?,
        isRestoredLaunch: Bool
    ) {
        metadataService?.registerChildPIDAfterSurfaceCreation(
            panelID: panelID,
            previousChildren: previousChildren,
            expectedWorkingDirectory: expectedWorkingDirectory,
            isRestoredLaunch: isRestoredLaunch
        )
    }

    func reconcileSurfaceWorkingDirectory(panelID: UUID, workingDirectory: String?, source: String) {
        metadataService?.reconcileSurfaceWorkingDirectory(
            panelID: panelID,
            workingDirectory: workingDirectory,
            source: source
        )
    }

    @discardableResult
    func refreshWorkingDirectoryFromProcessIfNeeded(panelID: UUID, source: String) -> String? {
        metadataService?.refreshWorkingDirectoryFromProcessIfNeeded(panelID: panelID, source: source)
    }
}
#endif

#if TOASTTY_HAS_GHOSTTY_KIT
extension TerminalRuntimeRegistry: GhosttyRuntimeActionHandling {
    func handleGhosttyRuntimeAction(_ action: GhosttyRuntimeAction) -> Bool {
        actionRouter?.handle(action) ?? false
    }

    func handleGhosttyCloseSurfaceRequest(surfaceHandle: UInt?, confirmed: Bool) -> Bool {
        guard let surfaceHandle else {
            ToasttyLog.warning(
                "Ignoring Ghostty close-surface request without a resolved surface handle",
                category: .ghostty
            )
            return false
        }
        guard let panelID = panelID(forSurfaceHandle: surfaceHandle) else {
            ToasttyLog.warning(
                "Ignoring Ghostty close-surface request for an unknown surface handle",
                category: .ghostty,
                metadata: ["surface_handle": String(surfaceHandle)]
            )
            return false
        }
        return ghosttyCloseSurfaceHandler?(panelID, confirmed) ?? false
    }

    func resolveActionTarget(
        for action: GhosttyRuntimeAction,
        state: AppState
    ) -> (panelID: UUID, workspaceID: UUID)? {
        if let surfaceHandle = action.surfaceHandle {
            guard let resolvedPanelID = panelID(forSurfaceHandle: surfaceHandle),
                  let workspaceIDForSurface = workspaceID(containing: resolvedPanelID, state: state) else {
                ToasttyLog.debug(
                    "Ghostty surface action could not resolve panel/workspace",
                    category: .terminal,
                    metadata: [
                        "intent": action.logIntentName,
                        "surface_handle": String(surfaceHandle),
                    ]
                )
                return nil
            }
            return (resolvedPanelID, workspaceIDForSurface)
        }

        guard let selection = state.selectedWorkspaceSelection(),
              let resolvedPanelID = resolvedActionPanelID(in: selection.workspace) else {
            ToasttyLog.debug(
                "Ghostty app action could not resolve active panel",
                category: .terminal,
                metadata: ["intent": action.logIntentName]
            )
            return nil
        }

        return (resolvedPanelID, selection.workspaceID)
    }

    func handleDesktopNotificationAction(
        action: GhosttyRuntimeAction,
        title: String,
        body: String,
        state: AppState,
        store: AppStore
    ) -> Bool {
        _ = store
        return metadataService?.handleDesktopNotificationAction(
            action: action,
            title: title,
            body: body,
            state: state
        ) ?? false
    }
}
#endif

#if TOASTTY_HAS_GHOSTTY_KIT
extension TerminalRuntimeRegistry {
    func handleSearchRuntimeAction(
        _ intent: GhosttyRuntimeAction.Intent,
        panelID: UUID
    ) -> Bool {
        switch intent {
        case .startSearch(let needle):
            var nextState = searchStateByPanelID[panelID] ?? TerminalSearchState(
                isPresented: true,
                needle: needle
            )
            nextState.isPresented = true
            if needle.isEmpty == false {
                nextState.needle = needle
            }
            nextState.focusRequestID = UUID()
            searchStateByPanelID[panelID] = nextState
            if needle.isEmpty == false {
                scheduleSearchDispatch(needle: needle, panelID: panelID)
            }
            return true

        case .endSearch:
            cancelPendingSearchDispatch(for: panelID)
            if searchFieldFocusedPanelID == panelID {
                searchFieldFocusedPanelID = nil
            }
            searchStateByPanelID.removeValue(forKey: panelID)
            return true

        case .searchTotal(let total):
            guard var state = searchStateByPanelID[panelID] else {
                return false
            }
            state.total = total
            searchStateByPanelID[panelID] = state
            return true

        case .searchSelected(let selected):
            guard var state = searchStateByPanelID[panelID] else {
                return false
            }
            state.selected = selected
            searchStateByPanelID[panelID] = state
            return true

        default:
            return false
        }
    }

    func handleRuntimeMetadataAction(
        _ intent: GhosttyRuntimeAction.Intent,
        workspaceID: UUID,
        panelID: UUID,
        state: AppState,
        store: AppStore
    ) -> Bool {
        _ = store
        if case .programStatus(let event) = intent {
            sessionLifecycleTracker?.handleProgramStatusEvent(event, panelID: panelID)
            return true
        }
        if case .showChildExited(let exitCode) = intent {
            exitedTerminalPanelIDs.insert(panelID)
            ToasttyLog.debug(
                "Marked terminal panel as exited",
                category: .terminal,
                metadata: [
                    "workspace_id": workspaceID.uuidString,
                    "panel_id": panelID.uuidString,
                    "exit_code": String(exitCode),
                ]
            )
            return true
        }
        let metadataHandled = metadataService?.handleRuntimeMetadataAction(
            intent,
            workspaceID: workspaceID,
            panelID: panelID,
            state: state
        ) ?? false
        return metadataHandled
    }
}
#endif

extension TerminalRuntimeRegistry {
    static func normalizedMetadataValue(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty == false else { return nil }
        return trimmed
    }

    static func shouldSuppressProfileStartupCommandTitle(_ startupCommand: String?) -> Bool {
        guard let normalizedCommand = normalizedMetadataValue(startupCommand) else { return false }
        return normalizedCommand.contains("$TOASTTY_") || normalizedCommand.contains("${TOASTTY_")
    }

    static func normalizedCWDValue(_ value: String?) -> String? {
        guard let normalized = normalizedMetadataValue(value) else { return nil }
        if normalized.hasPrefix("file://"),
           let url = URL(string: normalized),
           url.isFileURL {
            let path = url.path
            guard path.isEmpty == false else { return nil }
            return path
        }
        return normalized
    }

    static func cwdValuesDiffer(_ lhs: String, _ rhs: String) -> Bool {
        if lhs == rhs {
            return false
        }
        return canonicalCWDForComparison(lhs) != canonicalCWDForComparison(rhs)
    }

    private static func canonicalCWDForComparison(_ value: String) -> String {
        guard let normalized = normalizedCWDValue(value) else {
            return value
        }
        let expanded = (normalized as NSString).expandingTildeInPath
        guard expanded.isEmpty == false else {
            return normalized
        }
        return URL(fileURLWithPath: expanded)
            .standardizedFileURL
            .resolvingSymlinksInPath()
            .path
    }

    static func inferredCWDFromTitle(_ title: String, currentCWD: String) -> String? {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty == false else { return nil }

        if trimmed.hasPrefix("/") || trimmed.hasPrefix("~") || trimmed.hasPrefix("file://") {
            if let normalized = normalizedCWDValue(trimmed) {
                let expanded = (normalized as NSString).expandingTildeInPath
                return URL(fileURLWithPath: expanded)
                    .standardizedFileURL
                    .resolvingSymlinksInPath()
                    .path
            }
        }

        return predictedCWD(fromCDCommandTitle: trimmed, currentCWD: currentCWD)
    }

    private static func predictedCWD(fromCDCommandTitle title: String, currentCWD: String) -> String? {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedTitle.isEmpty == false else { return nil }

        var command = trimmedTitle
        if command.hasPrefix("builtin ") {
            command = String(command.dropFirst("builtin ".count)).trimmingCharacters(in: .whitespaces)
        }

        let commandComponents = command.split(
            maxSplits: 1,
            omittingEmptySubsequences: true,
            whereSeparator: { $0.isWhitespace }
        )
        guard let executable = commandComponents.first, executable == "cd" else { return nil }

        let rawArgument = commandComponents.count == 1
            ? "~"
            : String(commandComponents[1]).trimmingCharacters(in: .whitespaces)
        guard rawArgument.isEmpty == false else {
            return (NSHomeDirectory() as NSString).standardizingPath
        }
        guard rawArgument != "-" else { return nil }

        // Keep this heuristic intentionally narrow; shell quoting/expansion is
        // too complex to infer safely from title strings alone.
        let argumentComponents = rawArgument.split(whereSeparator: { $0.isWhitespace })
        guard argumentComponents.count == 1, let argument = argumentComponents.first else { return nil }
        let argumentPath = String(argument)
        guard argumentPath.isEmpty == false else { return nil }

        let expandedArgumentPath = (argumentPath as NSString).expandingTildeInPath
        let homeDirectory = (NSHomeDirectory() as NSString).standardizingPath
        let baseDirectory = (currentCWD as NSString).standardizingPath
        let resolvedPath: String
        if expandedArgumentPath != argumentPath || argumentPath.hasPrefix("/") {
            resolvedPath = URL(fileURLWithPath: expandedArgumentPath)
                .standardizedFileURL
                .resolvingSymlinksInPath()
                .path
        } else {
            let fallbackBase = baseDirectory.isEmpty ? homeDirectory : baseDirectory
            let baseURL = URL(fileURLWithPath: fallbackBase, isDirectory: true).resolvingSymlinksInPath()
            resolvedPath = URL(fileURLWithPath: argumentPath, relativeTo: baseURL)
                .standardizedFileURL
                .resolvingSymlinksInPath()
                .path
        }

        let normalizedPath = (resolvedPath as NSString).standardizingPath
        guard normalizedPath.isEmpty == false else { return nil }
        return normalizedPath
    }
}
