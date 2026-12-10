// Linux compiles this service too: its terminal frontend reports Ghostty
// actions through LinuxAppLogic.handleTerminalRuntimeEvent (docs/linux.md).
#if TOASTTY_HAS_GHOSTTY_KIT || os(Linux)
import AppKit
import CoreState
import Foundation

@MainActor
final class TerminalMetadataService {
    private struct DesktopNotificationRoute {
        let workspaceID: UUID?
        let panelID: UUID?
        let source: String
    }

    private struct PendingTitleMetadataUpdate {
        let token: UUID
        let workspaceID: UUID
        let panelID: UUID
        let source: String
        let title: String
        let deliveryMode: TitleMetadataDeliveryMode
    }

    private enum TitleMetadataDeliveryMode {
        case foregroundThrottle
        case backgroundDebounce
    }

    private struct MetadataUpdateDiagnostics {
        var startedAt: Date
        var eventCount = 0
        var titleUpdateCount = 0
        var cwdUpdateCount = 0
        var commandFinishedCount = 0
        var storePublishCount = 0
        var sourceCounts: [String: Int] = [:]
        var lastTitleSample: String?
        var lastCWDSample: String?
        var lastExitCode: String?

        mutating func record(
            source: String,
            titleChanged: Bool,
            cwdChanged: Bool,
            commandFinished: Bool,
            storePublished: Bool,
            titleSample: String?,
            cwdSample: String?,
            exitCode: Int?
        ) {
            eventCount += 1
            if titleChanged {
                titleUpdateCount += 1
            }
            if cwdChanged {
                cwdUpdateCount += 1
            }
            if commandFinished {
                commandFinishedCount += 1
            }
            if storePublished {
                storePublishCount += 1
            }
            sourceCounts[source, default: 0] += 1
            if let titleSample {
                lastTitleSample = titleSample
            }
            if let cwdSample {
                lastCWDSample = cwdSample
            }
            if commandFinished {
                lastExitCode = exitCode.map(String.init) ?? "none"
            }
        }

        var sourceSummary: String {
            sourceCounts
                .sorted { lhs, rhs in
                    if lhs.value == rhs.value {
                        return lhs.key < rhs.key
                    }
                    return lhs.value > rhs.value
                }
                .map { "\($0.key):\($0.value)" }
                .joined(separator: ",")
        }
    }

    private static let nativeCWDProcessFallbackPollInterval: TimeInterval = 30
    private static let titleMetadataCoalescingDelayNanoseconds: UInt64 = 150_000_000
    private static let metadataDiagnosticsMinimumLogEvents = 5
    private static let metadataDiagnosticsMaximumBufferedEvents = 25
    private static let metadataDiagnosticsMinimumLogInterval: TimeInterval = 2
    static let immediateProcessRefreshAttemptCount = immediateProcessRefreshRetryDelaysNanoseconds.count + 1
    // Retry quickly on startup so restored pane labels stop showing stale cwd
    // while the login -> shell child process is still materializing.
    private static let immediateProcessRefreshRetryDelaysNanoseconds: [UInt64] = [
        75_000_000,
        150_000_000,
        250_000_000,
        500_000_000,
    ]

    private let store: AppStore
    private let liveTitleStore: TerminalLiveTitleStore
    private weak var registry: TerminalRuntimeRegistry?
    private var sessionLifecycleTracker: (any TerminalSessionLifecycleTracking)?
    // Once a panel proves native Ghostty cwd support, keep process-based cwd
    // fallback disabled for that panel's lifetime to avoid misbinding drift.
    private var panelsWithConfirmedNativeCWDSupport: Set<UUID> = []
    // Restored profiled panes can surface the bootstrap login shell cwd before
    // the attached session takes over. Suppress that one provisional value from
    // both native callbacks and process refresh until a different live signal
    // arrives, but do not persist or promote it into panel state.
    private var suppressedBootstrapWorkingDirectoryByPanelID: [UUID: String] = [:]
    private var nativeCWDLastProcessFallbackPollAtByPanelID: [UUID: Date] = [:]
    private var metadataDiagnosticsByPanelID: [UUID: MetadataUpdateDiagnostics] = [:]
    private let processWorkingDirectoryResolver = TerminalProcessWorkingDirectoryResolver()
    private let resolveWorkingDirectoryFromProcessOverride: ((UUID) -> String?)?
    private let initialProcessRefreshDeferral: @Sendable () async -> Void
    private let processRefreshRetryDelay: @Sendable (UInt64) async -> Void
    private let titleCoalescingDelay: @Sendable () async -> Void
    private var immediateProcessRefreshTaskByPanelID: [UUID: Task<Void, Never>] = [:]
    private var immediateProcessRefreshTokenByPanelID: [UUID: UUID] = [:]
    private var pendingTitleMetadataUpdateByPanelID: [UUID: PendingTitleMetadataUpdate] = [:]
    private var titleCoalescingTaskByPanelID: [UUID: Task<Void, Never>] = [:]
    // Tracks panels that have already had a first Ghostty title routed
    // (either published immediately or scheduled through coalescing).
    // The first foreground-visible title for a panel publishes immediately so
    // the placeholder `Terminal N` does not linger for ~150 ms; once a panel
    // is in this set, all subsequent titles use the normal throttle path.
    private var panelsPastFirstGhosttyTitle: Set<UUID> = []

    deinit {
        for task in immediateProcessRefreshTaskByPanelID.values {
            task.cancel()
        }
        for task in titleCoalescingTaskByPanelID.values {
            task.cancel()
        }
    }

    convenience init(
        store: AppStore,
        registry: TerminalRuntimeRegistry,
        sessionLifecycleTracker: (any TerminalSessionLifecycleTracking)? = nil
    ) {
        self.init(
            store: store,
            liveTitleStore: registry.terminalLiveTitleStore,
            registry: registry,
            sessionLifecycleTracker: sessionLifecycleTracker,
            resolveWorkingDirectoryFromProcessOverride: nil,
            initialProcessRefreshDeferral: Self.defaultInitialProcessRefreshDeferral,
            processRefreshRetryDelay: Self.defaultProcessRefreshRetryDelay,
            titleCoalescingDelay: Self.defaultTitleCoalescingDelay
        )
    }

    convenience init(
        store: AppStore,
        liveTitleStore: TerminalLiveTitleStore? = nil,
        registry: TerminalRuntimeRegistry,
        sessionLifecycleTracker: (any TerminalSessionLifecycleTracking)? = nil,
        resolveWorkingDirectoryFromProcessOverride: ((UUID) -> String?)?,
        processRefreshRetryDelay: @escaping @Sendable (UInt64) async -> Void,
        titleCoalescingDelay: @escaping @Sendable () async -> Void = TerminalMetadataService.defaultTitleCoalescingDelay
    ) {
        self.init(
            store: store,
            liveTitleStore: liveTitleStore ?? registry.terminalLiveTitleStore,
            registry: registry,
            sessionLifecycleTracker: sessionLifecycleTracker,
            resolveWorkingDirectoryFromProcessOverride: resolveWorkingDirectoryFromProcessOverride,
            initialProcessRefreshDeferral: Self.defaultInitialProcessRefreshDeferral,
            processRefreshRetryDelay: processRefreshRetryDelay,
            titleCoalescingDelay: titleCoalescingDelay
        )
    }

    init(
        store: AppStore,
        liveTitleStore: TerminalLiveTitleStore? = nil,
        registry: TerminalRuntimeRegistry,
        sessionLifecycleTracker: (any TerminalSessionLifecycleTracking)? = nil,
        resolveWorkingDirectoryFromProcessOverride: ((UUID) -> String?)?,
        initialProcessRefreshDeferral: @escaping @Sendable () async -> Void,
        processRefreshRetryDelay: @escaping @Sendable (UInt64) async -> Void,
        titleCoalescingDelay: @escaping @Sendable () async -> Void = TerminalMetadataService.defaultTitleCoalescingDelay
    ) {
        self.store = store
        self.liveTitleStore = liveTitleStore ?? registry.terminalLiveTitleStore
        self.registry = registry
        self.sessionLifecycleTracker = sessionLifecycleTracker
        self.resolveWorkingDirectoryFromProcessOverride = resolveWorkingDirectoryFromProcessOverride
        self.initialProcessRefreshDeferral = initialProcessRefreshDeferral
        self.processRefreshRetryDelay = processRefreshRetryDelay
        self.titleCoalescingDelay = titleCoalescingDelay
    }

    func bind(sessionLifecycleTracker: (any TerminalSessionLifecycleTracking)?) {
        self.sessionLifecycleTracker = sessionLifecycleTracker
    }

    /// Test seam: pretend a panel has already had its first Ghostty title
    /// routed, so subsequent title events always take the normal coalescing
    /// path instead of the first-title-immediate path. Coalescer tests use
    /// this to isolate the steady-state behavior they're exercising.
    func _markPanelPastFirstGhosttyTitleForTesting(panelID: UUID) {
        panelsPastFirstGhosttyTitle.insert(panelID)
    }

    func liveTitle(for panelID: UUID) -> String? {
        liveTitleStore.title(for: panelID)
    }

    func synchronizeLivePanels(_ livePanelIDs: Set<UUID>) {
        processWorkingDirectoryResolver.prune(panelIDs: livePanelIDs)
        for (panelID, task) in immediateProcessRefreshTaskByPanelID where !livePanelIDs.contains(panelID) {
            task.cancel()
        }
        immediateProcessRefreshTaskByPanelID = immediateProcessRefreshTaskByPanelID.filter { panelID, _ in
            livePanelIDs.contains(panelID)
        }
        immediateProcessRefreshTokenByPanelID = immediateProcessRefreshTokenByPanelID.filter { panelID, _ in
            livePanelIDs.contains(panelID)
        }
        panelsWithConfirmedNativeCWDSupport = panelsWithConfirmedNativeCWDSupport.filter { livePanelIDs.contains($0) }
        suppressedBootstrapWorkingDirectoryByPanelID = suppressedBootstrapWorkingDirectoryByPanelID.filter { panelID, _ in
            livePanelIDs.contains(panelID)
        }
        nativeCWDLastProcessFallbackPollAtByPanelID = nativeCWDLastProcessFallbackPollAtByPanelID.filter { panelID, _ in
            livePanelIDs.contains(panelID)
        }
        for (panelID, task) in titleCoalescingTaskByPanelID where !livePanelIDs.contains(panelID) {
            task.cancel()
        }
        titleCoalescingTaskByPanelID = titleCoalescingTaskByPanelID.filter { panelID, _ in
            livePanelIDs.contains(panelID)
        }
        pendingTitleMetadataUpdateByPanelID = pendingTitleMetadataUpdateByPanelID.filter { panelID, _ in
            livePanelIDs.contains(panelID)
        }
        metadataDiagnosticsByPanelID = metadataDiagnosticsByPanelID.filter { panelID, _ in
            livePanelIDs.contains(panelID)
        }
        panelsPastFirstGhosttyTitle = panelsPastFirstGhosttyTitle.filter {
            livePanelIDs.contains($0)
        }
        liveTitleStore.synchronizeLivePanels(livePanelIDs)
        registry?.terminalReadActivityStore.synchronizeLivePanels(livePanelIDs)
    }

    func invalidate(panelID: UUID) {
        sessionLifecycleTracker?.handleProgramStatusEvent(.reset, panelID: panelID)
        processWorkingDirectoryResolver.invalidate(panelID: panelID)
        immediateProcessRefreshTaskByPanelID.removeValue(forKey: panelID)?.cancel()
        immediateProcessRefreshTokenByPanelID.removeValue(forKey: panelID)
        panelsWithConfirmedNativeCWDSupport.remove(panelID)
        suppressedBootstrapWorkingDirectoryByPanelID.removeValue(forKey: panelID)
        nativeCWDLastProcessFallbackPollAtByPanelID.removeValue(forKey: panelID)
        cancelPendingTitleMetadataUpdate(panelID: panelID)
        metadataDiagnosticsByPanelID.removeValue(forKey: panelID)
        panelsPastFirstGhosttyTitle.remove(panelID)
        liveTitleStore.remove(panelID: panelID)
    }

    func handleDesktopNotificationAction(
        action: GhosttyRuntimeAction,
        title: String,
        body: String,
        state: AppState
    ) -> Bool {
        let route = resolveDesktopNotificationRoute(
            action: action,
            title: title,
            state: state
        )
        return handleDesktopNotification(
            title: title,
            body: body,
            route: route,
            state: state
        )
    }

    #if os(Linux)
    /// Linux knows the panel of a terminal notification directly (no Ghostty
    /// surface-handle lookup).
    func handleDesktopNotification(
        title: String,
        body: String,
        workspaceID: UUID,
        panelID: UUID,
        state: AppState
    ) -> Bool {
        handleDesktopNotification(
            title: title,
            body: body,
            route: DesktopNotificationRoute(workspaceID: workspaceID, panelID: panelID, source: "linux_surface"),
            state: state
        )
    }
    #endif

    func handleRuntimeMetadataAction(
        _ intent: GhosttyRuntimeAction.Intent,
        workspaceID: UUID,
        panelID: UUID,
        state: AppState
    ) -> Bool {
        switch intent {
        case .setTerminalTitle(let title):
            return handleTerminalMetadataUpdate(
                source: "ghostty_title",
                title: title,
                cwd: nil,
                allowLegacyCWDInference: prefersNativeCWDSignal(panelID: panelID) == false,
                workspaceID: workspaceID,
                panelID: panelID,
                state: state
            )

        case .setTerminalCWD(let cwd):
            guard let workspace = state.workspacesByID[workspaceID],
                  let panelState = workspace.panelState(for: panelID),
                  case .terminal(let terminalState) = panelState else {
                return false
            }
            guard let effectiveCWD = effectiveNativeGhosttyCWD(
                for: cwd,
                panelID: panelID,
                terminalState: terminalState
            ) else {
                return true
            }
            recordAcceptedLiveWorkingDirectorySignal(
                panelID: panelID,
                source: "ghostty_native"
            )
            recordNativeCWDSignal(panelID: panelID)
            return handleTerminalMetadataUpdate(
                source: "ghostty_cwd",
                title: nil,
                cwd: effectiveCWD,
                allowLegacyCWDInference: false,
                workspaceID: workspaceID,
                panelID: panelID,
                state: state
            )

        case .commandFinished(let exitCode):
            return handleCommandFinishedMetadataUpdate(
                exitCode: exitCode,
                workspaceID: workspaceID,
                panelID: panelID,
                state: state
            )

        default:
            return false
        }
    }

    func prefersNativeCWDSignal(panelID: UUID) -> Bool {
        panelsWithConfirmedNativeCWDSupport.contains(panelID)
    }

    func shouldRunProcessCWDFallbackPoll(panelID: UUID, now: Date = Date()) -> Bool {
        guard panelsWithConfirmedNativeCWDSupport.contains(panelID) == false else {
            return false
        }
        guard let lastPollAt = nativeCWDLastProcessFallbackPollAtByPanelID[panelID] else {
            return true
        }
        return now.timeIntervalSince(lastPollAt) >= Self.nativeCWDProcessFallbackPollInterval
    }

    func recordProcessCWDFallbackPoll(panelID: UUID, now: Date = Date()) {
        nativeCWDLastProcessFallbackPollAtByPanelID[panelID] = now
    }

    func snapshotChildPIDsForSurfaceCreation() -> Set<pid_t> {
        processWorkingDirectoryResolver.snapshotChildPIDs()
    }

    func registerChildPIDAfterSurfaceCreation(
        panelID: UUID,
        previousChildren: Set<pid_t>,
        expectedWorkingDirectory: String?,
        isRestoredLaunch: Bool
    ) {
        processWorkingDirectoryResolver.registerNewChild(
            panelID: panelID,
            previousChildren: previousChildren,
            expectedWorkingDirectory: expectedWorkingDirectory,
            isRestoredLaunch: isRestoredLaunch
        )
    }

    @discardableResult
    func reconcileSurfaceWorkingDirectory(panelID: UUID, workingDirectory: String?, source: String) -> Bool {
        guard let normalizedWorkingDirectory = TerminalRuntimeRegistry.normalizedCWDValue(workingDirectory) else {
            return false
        }

        let state = store.state
        guard let registry,
              let workspaceID = registry.workspaceID(containing: panelID, state: state),
              let workspace = state.workspacesByID[workspaceID],
              let panelState = workspace.panelState(for: panelID),
              case .terminal(let terminalState) = panelState else {
            return false
        }
        guard shouldSuppressBootstrapWorkingDirectory(
            normalizedWorkingDirectory,
            panelID: panelID,
            terminalState: terminalState,
            source: source
        ) == false else {
            return false
        }
        guard shouldRejectImmediateRestoredLaunchProcessOverride(
            normalizedWorkingDirectory,
            panelID: panelID,
            workspaceID: workspaceID,
            terminalState: terminalState,
            source: source
        ) == false else {
            return false
        }
        guard TerminalRuntimeRegistry.cwdValuesDiffer(normalizedWorkingDirectory, terminalState.cwd) else {
            return true
        }

        recordAcceptedLiveWorkingDirectorySignal(
            panelID: panelID,
            source: source
        )

        let handled = store.send(
            .updateTerminalPanelMetadata(
                panelID: panelID,
                title: nil,
                cwd: normalizedWorkingDirectory
            )
        )
        if handled {
            recordMetadataUpdateDiagnostics(
                source: "cwd_sync:\(source)",
                workspaceID: workspaceID,
                panelID: panelID,
                titleChanged: false,
                cwdChanged: true,
                commandFinished: false,
                storePublished: true,
                titleSample: nil,
                cwdSample: normalizedWorkingDirectory,
                exitCode: nil
            )
            ToasttyLog.debug(
                "Synchronized terminal cwd from Ghostty surface state",
                category: .terminal,
                metadata: [
                    "workspace_id": workspaceID.uuidString,
                    "panel_id": panelID.uuidString,
                    "source": source,
                    "cwd_sample": String(normalizedWorkingDirectory.prefix(120)),
                ]
            )
        } else {
            ToasttyLog.warning(
                "Reducer rejected terminal cwd sync from Ghostty surface state",
                category: .terminal,
                metadata: [
                    "workspace_id": workspaceID.uuidString,
                    "panel_id": panelID.uuidString,
                    "source": source,
                ]
            )
        }
        return handled
    }

    func refreshWorkingDirectoryFromProcessIfNeeded(panelID: UUID, source: String) -> String? {
        guard prefersNativeCWDSignal(panelID: panelID) == false else {
            return nil
        }
        guard let processWorkingDirectory = resolvedWorkingDirectoryFromProcess(panelID: panelID),
              let normalizedWorkingDirectory = TerminalRuntimeRegistry.normalizedCWDValue(processWorkingDirectory) else {
            return nil
        }

        guard reconcileSurfaceWorkingDirectory(
            panelID: panelID,
            workingDirectory: normalizedWorkingDirectory,
            source: source
        ) else {
            return nil
        }
        return normalizedWorkingDirectory
    }

    func requestImmediateWorkingDirectoryRefresh(panelID: UUID, source: String) {
        immediateProcessRefreshTaskByPanelID.removeValue(forKey: panelID)?.cancel()
        let refreshToken = UUID()
        immediateProcessRefreshTokenByPanelID[panelID] = refreshToken

        let retryDelays = Self.immediateProcessRefreshRetryDelaysNanoseconds
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            // This request can originate from NSViewRepresentable/layout-driven
            // surface creation. Hop off the caller's stack before attempting any
            // process refresh that could publish AppStore state.
            await self.initialProcessRefreshDeferral()
            guard Task.isCancelled == false else { return }
            guard self.immediateProcessRefreshTokenByPanelID[panelID] == refreshToken else { return }
            var didResolveWorkingDirectory = false
            var suppressedByNativeSignal = false

            if self.prefersNativeCWDSignal(panelID: panelID) {
                suppressedByNativeSignal = true
            } else if let refreshedWorkingDirectory = self.refreshWorkingDirectoryFromProcessIfNeeded(
                panelID: panelID,
                source: source
            ) {
                Self.logImmediateProcessRefreshResolution(
                    panelID: panelID,
                    source: source,
                    workingDirectory: refreshedWorkingDirectory
                )
                didResolveWorkingDirectory = true
            }

            if didResolveWorkingDirectory == false && suppressedByNativeSignal == false {
                for (attempt, delay) in retryDelays.enumerated() {
                    guard Task.isCancelled == false else { return }
                    guard self.immediateProcessRefreshTokenByPanelID[panelID] == refreshToken else { return }

                    await self.processRefreshRetryDelay(delay)
                    guard Task.isCancelled == false else { return }
                    guard self.immediateProcessRefreshTokenByPanelID[panelID] == refreshToken else { return }
                    guard self.prefersNativeCWDSignal(panelID: panelID) == false else {
                        suppressedByNativeSignal = true
                        break
                    }

                    let attemptSource = "\(source)_retry_\(attempt + 1)"
                    if let refreshedWorkingDirectory = self.refreshWorkingDirectoryFromProcessIfNeeded(
                        panelID: panelID,
                        source: attemptSource
                    ) {
                        Self.logImmediateProcessRefreshResolution(
                            panelID: panelID,
                            source: attemptSource,
                            workingDirectory: refreshedWorkingDirectory
                        )
                        didResolveWorkingDirectory = true
                        break
                    }
                }
            }

            self.finishImmediateProcessRefreshIfCurrent(
                panelID: panelID,
                token: refreshToken,
                source: source,
                didResolveWorkingDirectory: didResolveWorkingDirectory,
                suppressedByNativeSignal: suppressedByNativeSignal,
                attemptCount: retryDelays.count + 1
            )
        }

        immediateProcessRefreshTaskByPanelID[panelID] = task
    }

    private func recordNativeCWDSignal(panelID: UUID) {
        let isFirstSignal = panelsWithConfirmedNativeCWDSupport.insert(panelID).inserted
        nativeCWDLastProcessFallbackPollAtByPanelID.removeValue(forKey: panelID)
        if isFirstSignal {
            ToasttyLog.info(
                "Detected native Ghostty cwd callback for terminal panel; disabling process cwd fallback",
                category: .terminal,
                metadata: ["panel_id": panelID.uuidString]
            )
        }
    }

    private func shouldRejectImmediateRestoredLaunchProcessOverride(
        _ incomingWorkingDirectory: String,
        panelID: UUID,
        workspaceID: UUID,
        terminalState: TerminalPanelState,
        source: String
    ) -> Bool {
        guard Self.isImmediateSurfaceProcessRefreshSource(source) else {
            return false
        }
        guard let restoredLaunchWorkingDirectory = TerminalRuntimeRegistry.normalizedCWDValue(
            terminalState.launchWorkingDirectory
        ),
        TerminalRuntimeRegistry.cwdValuesDiffer(restoredLaunchWorkingDirectory, incomingWorkingDirectory) else {
            return false
        }

        let currentWorkingDirectory = TerminalRuntimeRegistry.normalizedCWDValue(terminalState.cwd)
        guard currentWorkingDirectory == nil ||
            TerminalRuntimeRegistry.cwdValuesDiffer(currentWorkingDirectory ?? restoredLaunchWorkingDirectory, restoredLaunchWorkingDirectory) == false else {
            return false
        }

        ToasttyLog.info(
            "Rejected process-derived cwd override during restored surface launch",
            category: .terminal,
            metadata: [
                "workspace_id": workspaceID.uuidString,
                "panel_id": panelID.uuidString,
                "source": source,
                "launch_cwd_sample": String(restoredLaunchWorkingDirectory.prefix(120)),
                "current_cwd_sample": currentWorkingDirectory.map { String($0.prefix(120)) } ?? "nil",
                "incoming_cwd_sample": String(incomingWorkingDirectory.prefix(120)),
            ]
        )
        return true
    }

    private static func isImmediateSurfaceProcessRefreshSource(_ source: String) -> Bool {
        source == "surface_create_process" || source.hasPrefix("surface_create_process_retry_")
    }

    private func effectiveNativeGhosttyCWD(
        for cwd: String?,
        panelID: UUID,
        terminalState: TerminalPanelState
    ) -> String? {
        guard let incomingCWD = TerminalRuntimeRegistry.normalizedCWDValue(cwd) else {
            return nil
        }
        guard shouldSuppressBootstrapWorkingDirectory(
            incomingCWD,
            panelID: panelID,
            terminalState: terminalState,
            source: "ghostty_native"
        ) == false else {
            return nil
        }
        return incomingCWD
    }

    private func resolveDesktopNotificationRoute(
        action: GhosttyRuntimeAction,
        title: String,
        state: AppState
    ) -> DesktopNotificationRoute {
        guard let registry else {
            ToasttyLog.debug(
                "Desktop notification route skipped because terminal registry is unavailable",
                category: .notifications,
                metadata: ["title": title]
            )
            return DesktopNotificationRoute(
                workspaceID: nil,
                panelID: nil,
                source: "registry_unavailable"
            )
        }

        if let surfaceHandle = action.surfaceHandle {
            if let panelID = registry.panelID(forSurfaceHandle: surfaceHandle),
               let workspaceID = registry.workspaceID(containing: panelID, state: state) {
                return DesktopNotificationRoute(
                    workspaceID: workspaceID,
                    panelID: panelID,
                    source: "surface_handle"
                )
            }

            ToasttyLog.warning(
                "Desktop notification missing panel mapping for Ghostty surface handle",
                category: .notifications,
                metadata: ["surface_handle": String(surfaceHandle)]
            )
        }

        if let selection = state.selectedWorkspaceSelection() {
            let nonSelectedWorkspaceIDs = selection.window.workspaceIDs.filter { $0 != selection.workspaceID }
            if nonSelectedWorkspaceIDs.count == 1,
               let workspaceID = nonSelectedWorkspaceIDs.first,
               let workspace = state.workspacesByID[workspaceID],
               let panelID = resolvedActionPanelID(in: workspace) {
                return DesktopNotificationRoute(
                    workspaceID: workspaceID,
                    panelID: panelID,
                    source: "single_non_selected_workspace"
                )
            }
        }

        ToasttyLog.warning(
            "Desktop notification route unresolved",
            category: .notifications,
            metadata: [
                "title": title,
                "has_surface_handle": action.surfaceHandle == nil ? "false" : "true",
            ]
        )
        return DesktopNotificationRoute(
            workspaceID: nil,
            panelID: nil,
            source: "unresolved"
        )
    }

    private func resolvedWorkingDirectoryFromProcess(panelID: UUID) -> String? {
        if let resolveWorkingDirectoryFromProcessOverride {
            return resolveWorkingDirectoryFromProcessOverride(panelID)
        }
        return processWorkingDirectoryResolver.resolveWorkingDirectory(for: panelID)
    }

    func resolveShellExecutablePath(panelID: UUID) -> String? {
        processWorkingDirectoryResolver.resolveShellExecutablePath(for: panelID)
    }

    private static func defaultProcessRefreshRetryDelay(_ nanoseconds: UInt64) async {
        try? await Task.sleep(nanoseconds: nanoseconds)
    }

    private static func defaultTitleCoalescingDelay() async {
        try? await Task.sleep(nanoseconds: titleMetadataCoalescingDelayNanoseconds)
    }

    private static func defaultInitialProcessRefreshDeferral() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                continuation.resume()
            }
        }
    }

    private static func logImmediateProcessRefreshResolution(
        panelID: UUID,
        source: String,
        workingDirectory: String
    ) {
        ToasttyLog.debug(
            "Resolved terminal cwd from process immediately after surface creation",
            category: .terminal,
            metadata: [
                "panel_id": panelID.uuidString,
                "source": source,
                "cwd_sample": String(workingDirectory.prefix(120)),
            ]
        )
    }

    private func finishImmediateProcessRefreshIfCurrent(
        panelID: UUID,
        token: UUID,
        source: String,
        didResolveWorkingDirectory: Bool,
        suppressedByNativeSignal: Bool,
        attemptCount: Int
    ) {
        guard immediateProcessRefreshTokenByPanelID[panelID] == token else { return }
        if didResolveWorkingDirectory == false, suppressedByNativeSignal == false {
            ToasttyLog.debug(
                "Immediate terminal cwd refresh exhausted retries after surface creation",
                category: .terminal,
                metadata: [
                    "panel_id": panelID.uuidString,
                    "source": source,
                    "attempt_count": String(attemptCount),
                ]
            )
        }
        immediateProcessRefreshTaskByPanelID.removeValue(forKey: panelID)
        immediateProcessRefreshTokenByPanelID.removeValue(forKey: panelID)
    }

    private func handleDesktopNotification(
        title: String,
        body: String,
        route: DesktopNotificationRoute,
        state: AppState
    ) -> Bool {
        let workspaceID = route.workspaceID
        let panelID = route.panelID
        let notificationContext: DesktopNotificationContext
        if let workspaceID {
            notificationContext = desktopNotificationContext(
                workspaceID: workspaceID,
                panelID: panelID,
                state: state
            )
        } else {
            notificationContext = DesktopNotificationContext()
        }

        let appIsActive = NSApplication.shared.isActive
        let currentSelection = state.selectedWorkspaceSelection()
        let currentSelectedWorkspaceID = currentSelection?.workspaceID

        if let panelID,
           sessionLifecycleTracker?.activeSessionUsesStatusNotifications(panelID: panelID) == true {
            var metadata: [String: String] = [
                "title": title,
                "route_source": route.source,
                "panel_id": panelID.uuidString,
            ]
            if let workspaceID {
                metadata["workspace_id"] = workspaceID.uuidString
            }
            ToasttyLog.debug(
                "Suppressed desktop notification for panel with managed session status notifications",
                category: .notifications,
                metadata: metadata
            )
            return true
        }

        let panelIsFocused: Bool
        if let workspaceID,
           let panelID,
           currentSelectedWorkspaceID == workspaceID,
           let workspace = state.workspacesByID[workspaceID] {
            panelIsFocused = workspace.focusedPanelID == panelID
                && workspace.layoutTree.slotContaining(panelID: panelID) != nil
        } else {
            panelIsFocused = false
        }

        if appIsActive && panelIsFocused {
            var metadata: [String: String] = [
                "title": title,
                "route_source": route.source,
            ]
            if let workspaceID {
                metadata["workspace_id"] = workspaceID.uuidString
            }
            if let panelID {
                metadata["panel_id"] = panelID.uuidString
            }
            ToasttyLog.debug(
                "Suppressed desktop notification for focused panel",
                category: .notifications,
                metadata: metadata
            )
            return true
        }

        if appIsActive,
           workspaceID == nil,
           panelID == nil,
           let selection = currentSelection,
           selection.window.workspaceIDs.count == 1,
           let workspace = state.workspacesByID[selection.workspaceID],
           let resolvedPanelID = resolvedActionPanelID(in: workspace),
           workspace.focusedPanelID == resolvedPanelID,
           workspace.layoutTree.slotContaining(panelID: resolvedPanelID) != nil {
            ToasttyLog.debug(
                "Suppressed unresolved desktop notification for focused panel in single-workspace window",
                category: .notifications,
                metadata: ["title": title]
            )
            return true
        }

        if let workspaceID {
            _ = store.send(.recordDesktopNotification(workspaceID: workspaceID, panelID: panelID))
        } else {
            ToasttyLog.warning(
                "Skipped unread badge update because desktop notification route is unresolved",
                category: .notifications,
                metadata: ["title": title]
            )
        }

        Task {
            await SystemNotificationSender.send(
                title: title,
                body: body,
                workspaceID: workspaceID,
                panelID: panelID,
                context: notificationContext
            )
        }

        var metadata: [String: String] = [
            "title": title,
            "app_active": appIsActive ? "true" : "false",
            "route_source": route.source,
        ]
        if let workspaceID {
            metadata["workspace_id"] = workspaceID.uuidString
        }
        if let panelID {
            metadata["panel_id"] = panelID.uuidString
        }
        ToasttyLog.info(
            "Delivered desktop notification from Ghostty",
            category: .notifications,
            metadata: metadata
        )
        return true
    }

    private func desktopNotificationContext(
        workspaceID: UUID,
        panelID: UUID?,
        state: AppState
    ) -> DesktopNotificationContext {
        guard let workspace = state.workspacesByID[workspaceID] else {
            return DesktopNotificationContext()
        }
        return DesktopNotificationContext(
            workspaceTitle: workspace.title,
            panelLabel: panelID.flatMap { workspace.panelState(for: $0)?.notificationLabel }
        )
    }

    private func recordMetadataUpdateDiagnostics(
        source: String,
        workspaceID: UUID,
        panelID: UUID,
        titleChanged: Bool,
        cwdChanged: Bool,
        commandFinished: Bool,
        storePublished: Bool,
        titleSample: String?,
        cwdSample: String?,
        exitCode: Int?,
        now: Date = Date()
    ) {
        var diagnostics = metadataDiagnosticsByPanelID[panelID] ?? MetadataUpdateDiagnostics(startedAt: now)
        diagnostics.record(
            source: source,
            titleChanged: titleChanged,
            cwdChanged: cwdChanged,
            commandFinished: commandFinished,
            storePublished: storePublished,
            titleSample: titleSample.map { String($0.prefix(80)) },
            cwdSample: cwdSample.map { String($0.prefix(120)) },
            exitCode: exitCode
        )

        let elapsed = now.timeIntervalSince(diagnostics.startedAt)
        let shouldLog = diagnostics.eventCount >= Self.metadataDiagnosticsMaximumBufferedEvents ||
            (
                diagnostics.eventCount >= Self.metadataDiagnosticsMinimumLogEvents &&
                    elapsed >= Self.metadataDiagnosticsMinimumLogInterval
            )
        guard shouldLog else {
            metadataDiagnosticsByPanelID[panelID] = diagnostics
            return
        }

        ToasttyLog.debug(
            "Terminal metadata update summary",
            category: .terminal,
            metadata: [
                "workspace_id": workspaceID.uuidString,
                "panel_id": panelID.uuidString,
                "duration_ms": String(Int((elapsed * 1000).rounded())),
                "events": String(diagnostics.eventCount),
                "title_updates": String(diagnostics.titleUpdateCount),
                "cwd_updates": String(diagnostics.cwdUpdateCount),
                "command_finished": String(diagnostics.commandFinishedCount),
                "store_publishes": String(diagnostics.storePublishCount),
                "sources": diagnostics.sourceSummary,
                "last_title_sample": diagnostics.lastTitleSample ?? "nil",
                "last_cwd_sample": diagnostics.lastCWDSample ?? "nil",
                "last_exit_code": diagnostics.lastExitCode ?? "nil",
            ]
        )
        metadataDiagnosticsByPanelID[panelID] = MetadataUpdateDiagnostics(startedAt: now)
    }

    private func cancelPendingTitleMetadataUpdate(panelID: UUID) {
        titleCoalescingTaskByPanelID.removeValue(forKey: panelID)?.cancel()
        pendingTitleMetadataUpdateByPanelID.removeValue(forKey: panelID)
    }

    private func scheduleTitleMetadataUpdate(
        workspaceID: UUID,
        panelID: UUID,
        source: String,
        title: String,
        deliveryMode: TitleMetadataDeliveryMode
    ) {
        let existingUpdate = pendingTitleMetadataUpdateByPanelID[panelID]
        let shouldReuseExistingTimer = titleCoalescingTaskByPanelID[panelID] != nil &&
            existingUpdate?.deliveryMode == .foregroundThrottle &&
            deliveryMode == .foregroundThrottle
        let token = shouldReuseExistingTimer ? existingUpdate?.token ?? UUID() : UUID()
        pendingTitleMetadataUpdateByPanelID[panelID] = PendingTitleMetadataUpdate(
            token: token,
            workspaceID: workspaceID,
            panelID: panelID,
            source: source,
            title: title,
            deliveryMode: deliveryMode
        )
        guard shouldReuseExistingTimer == false else { return }

        titleCoalescingTaskByPanelID.removeValue(forKey: panelID)?.cancel()
        let titleCoalescingDelay = titleCoalescingDelay
        titleCoalescingTaskByPanelID[panelID] = Task { @MainActor [weak self, titleCoalescingDelay] in
            await titleCoalescingDelay()
            guard Task.isCancelled == false, let self else { return }
            self.flushPendingTitleMetadataUpdate(panelID: panelID, token: token)
        }
    }

    private func flushPendingTitleMetadataUpdate(panelID: UUID, token: UUID) {
        guard let pendingUpdate = pendingTitleMetadataUpdateByPanelID[panelID],
              pendingUpdate.token == token else {
            return
        }
        pendingTitleMetadataUpdateByPanelID.removeValue(forKey: panelID)
        titleCoalescingTaskByPanelID.removeValue(forKey: panelID)

        guard let currentTerminal = currentTerminalPanelState(
            panelID: panelID,
            preferredWorkspaceID: pendingUpdate.workspaceID,
            state: store.state
        ) else {
            ToasttyLog.debug(
                "Dropping coalesced terminal title update because panel no longer exists",
                category: .terminal,
                metadata: [
                    "workspace_id": pendingUpdate.workspaceID.uuidString,
                    "panel_id": panelID.uuidString,
                    "source": pendingUpdate.source,
                ]
            )
            return
        }

        let currentTitle = liveTitleStore.title(for: panelID) ?? currentTerminal.terminalState.title
        guard pendingUpdate.title != currentTitle else {
            ToasttyLog.debug(
                "Dropping coalesced terminal title update because value is already current",
                category: .terminal,
                metadata: [
                    "workspace_id": currentTerminal.workspaceID.uuidString,
                    "panel_id": panelID.uuidString,
                    "source": pendingUpdate.source,
                    "title_sample": String(pendingUpdate.title.prefix(80)),
                ]
            )
            return
        }

        liveTitleStore.setTitle(pendingUpdate.title, for: panelID)
        recordMetadataUpdateDiagnostics(
            source: "\(pendingUpdate.source):coalesced_title",
            workspaceID: currentTerminal.workspaceID,
            panelID: panelID,
            titleChanged: true,
            cwdChanged: false,
            commandFinished: false,
            storePublished: false,
            titleSample: pendingUpdate.title,
            cwdSample: nil,
            exitCode: nil
        )
        ToasttyLog.debug(
            "Applied coalesced terminal title metadata update to live display state",
            category: .terminal,
            metadata: [
                "workspace_id": currentTerminal.workspaceID.uuidString,
                "panel_id": panelID.uuidString,
                "source": pendingUpdate.source,
                "title_sample": String(pendingUpdate.title.prefix(80)),
            ]
        )
    }

    private func titleMetadataDeliveryMode(
        workspaceID: UUID,
        panelID: UUID,
        state: AppState
    ) -> TitleMetadataDeliveryMode {
        guard let workspace = state.workspacesByID[workspaceID],
              workspaceIsSelectedInAnyWindow(workspaceID, state: state),
              let selectedTab = workspace.selectedTab else {
            return .backgroundDebounce
        }

        if selectedTab.panels[panelID] != nil,
           selectedTab.layoutTree.slotContaining(panelID: panelID) != nil,
           workspace.panelIsVisibleInFocusMode(panelID) {
            return .foregroundThrottle
        }

        if selectedTab.rightAuxPanel.isVisible,
           selectedTab.rightAuxPanel.activePanelID == panelID {
            return .foregroundThrottle
        }

        if panelDrivesVisibleWorkspaceTabTitle(panelID, workspace: workspace) {
            return .foregroundThrottle
        }

        return .backgroundDebounce
    }

    private func panelSurfaceIsForegroundVisible(
        workspaceID: UUID,
        panelID: UUID,
        state: AppState
    ) -> Bool {
        guard let workspace = state.workspacesByID[workspaceID],
              workspaceIsSelectedInAnyWindow(workspaceID, state: state),
              let selectedTab = workspace.selectedTab else {
            return false
        }

        if selectedTab.panels[panelID] != nil,
           selectedTab.layoutTree.slotContaining(panelID: panelID) != nil,
           workspace.panelIsVisibleInFocusMode(panelID) {
            return true
        }

        if selectedTab.rightAuxPanel.isVisible,
           selectedTab.rightAuxPanel.activePanelID == panelID {
            return true
        }

        return false
    }

    private func panelDrivesVisibleWorkspaceTabTitle(_ panelID: UUID, workspace: WorkspaceState) -> Bool {
        workspace.orderedTabs.contains { tab in
            workspaceTabTitleSourcePanelID(tab) == panelID
        }
    }

    private func workspaceTabTitleSourcePanelID(_ tab: WorkspaceTabState) -> UUID? {
        TerminalDisplayTitleResolver.terminalTitleSourcePanelID(for: tab)
    }

    private func workspaceIsSelectedInAnyWindow(_ workspaceID: UUID, state: AppState) -> Bool {
        state.windows.contains { window in
            state.selectedWorkspaceID(in: window.id) == workspaceID
        }
    }

    private func currentTerminalPanelState(
        panelID: UUID,
        preferredWorkspaceID: UUID,
        state: AppState
    ) -> (workspaceID: UUID, terminalState: TerminalPanelState)? {
        if let workspace = state.workspacesByID[preferredWorkspaceID],
           case .terminal(let terminalState)? = workspace.panelState(for: panelID) {
            return (preferredWorkspaceID, terminalState)
        }

        for (workspaceID, workspace) in state.workspacesByID {
            if case .terminal(let terminalState)? = workspace.panelState(for: panelID) {
                return (workspaceID, terminalState)
            }
        }
        return nil
    }

    private func handleTerminalMetadataUpdate(
        source: String,
        title: String?,
        cwd: String?,
        allowLegacyCWDInference: Bool,
        workspaceID: UUID,
        panelID: UUID,
        state: AppState
    ) -> Bool {
        guard let workspace = state.workspacesByID[workspaceID],
              let panelState = workspace.panelState(for: panelID),
              case .terminal(let terminalState) = panelState else {
            ToasttyLog.debug(
                "Skipping terminal metadata update for non-terminal panel",
                category: .terminal,
                metadata: [
                    "workspace_id": workspaceID.uuidString,
                    "panel_id": panelID.uuidString,
                ]
            )
            return false
        }

        var normalizedTitle = TerminalRuntimeRegistry.normalizedMetadataValue(title)
        var normalizedCWD = TerminalRuntimeRegistry.normalizedCWDValue(cwd)
        let normalizedProfileStartupCommand = normalizedProfileStartupCommandAwaitingTitleCleanup(
            panelID: panelID,
            terminalState: terminalState
        )
        if shouldSuppressProfileStartupCommandTitleUpdate(
            normalizedTitle: normalizedTitle,
            normalizedProfileStartupCommand: normalizedProfileStartupCommand
        ) {
            ToasttyLog.debug(
                "Suppressing transient profile startup-command title from pane metadata",
                category: .terminal,
                metadata: [
                    "workspace_id": workspaceID.uuidString,
                    "panel_id": panelID.uuidString,
                    "profile_id": terminalState.profileBinding?.profileID ?? "nil",
                ]
            )
            normalizedTitle = nil
        } else if shouldClearStartupTitleCleanup(
            normalizedTitle: normalizedTitle,
            normalizedProfileStartupCommand: normalizedProfileStartupCommand
        ) {
            registry?.markProfileLaunchTitleCleanupCompleted(panelID: panelID)
        }
        var cwdSource = "explicit"
        if allowLegacyCWDInference,
           normalizedCWD == nil,
           let normalizedTitle {
            normalizedCWD = TerminalRuntimeRegistry.inferredCWDFromTitle(
                normalizedTitle,
                currentCWD: terminalState.cwd
            )
            if normalizedCWD != nil {
                cwdSource = "title_inference"
            }
        }
        // Profiled terminals may run inside multiplexers (tmux, zmx, etc.)
        // that forward title-setting sequences (OSC 0/2) but not CWD
        // sequences (OSC 7). The bootstrap shell's CWD signal confirms
        // native CWD support, but once the multiplexer takes over, CWD
        // signals stop arriving. Use path-like title inference as the only
        // remaining fallback here; visible-text prompt parsing is too brittle
        // for authoritative CWD recovery.
        if normalizedCWD == nil,
           let normalizedTitle,
           terminalState.profileBinding != nil {
            normalizedCWD = TerminalRuntimeRegistry.inferredCWDFromTitle(
                normalizedTitle,
                currentCWD: terminalState.cwd
            )
            if normalizedCWD != nil {
                cwdSource = "profiled_title_inference"
            }
        }
        if normalizedCWD == nil {
            cwdSource = "none"
        }

        let currentDisplayTitle = liveTitleStore.title(for: panelID) ?? terminalState.title
        let titleChanged = normalizedTitle.map { $0 != currentDisplayTitle } ?? false
        let cwdChanged = normalizedCWD.map {
            TerminalRuntimeRegistry.cwdValuesDiffer($0, terminalState.cwd)
        } ?? false

        if titleChanged == false, normalizedTitle != nil {
            // A current title supersedes any older pending title burst frame.
            // Note: when the incoming title is a transient profile startup
            // command, `normalizedTitle` was nilled upstream and this branch
            // is skipped, so any pending pre-suppression update still flushes.
            cancelPendingTitleMetadataUpdate(panelID: panelID)
        }

        guard titleChanged || cwdChanged else {
            if normalizedTitle != nil || normalizedCWD != nil {
                ToasttyLog.debug(
                    "Ignoring terminal metadata update because values are unchanged",
                    category: .terminal,
                    metadata: [
                        "workspace_id": workspaceID.uuidString,
                        "panel_id": panelID.uuidString,
                        "title_present": normalizedTitle == nil ? "false" : "true",
                        "cwd_present": normalizedCWD == nil ? "false" : "true",
                        "cwd_source": cwdSource,
                    ]
                )
            }
            return true
        }

        let didApplyImmediateCWD: Bool
        if cwdChanged {
            let handled = store.send(
                .updateTerminalPanelMetadata(
                    panelID: panelID,
                    title: nil,
                    cwd: normalizedCWD
                )
            )
            guard handled else {
                ToasttyLog.warning(
                    "Reducer rejected terminal cwd metadata update from Ghostty",
                    category: .terminal,
                    metadata: [
                        "workspace_id": workspaceID.uuidString,
                        "panel_id": panelID.uuidString,
                        "source": source,
                        "cwd_source": cwdSource,
                    ]
                )
                return false
            }
            didApplyImmediateCWD = true
            recordMetadataUpdateDiagnostics(
                source: source,
                workspaceID: workspaceID,
                panelID: panelID,
                titleChanged: false,
                cwdChanged: true,
                commandFinished: false,
                storePublished: true,
                titleSample: nil,
                cwdSample: normalizedCWD,
                exitCode: nil
            )
            ToasttyLog.debug(
                "Applied terminal cwd metadata update from Ghostty",
                category: .terminal,
                metadata: [
                    "workspace_id": workspaceID.uuidString,
                    "panel_id": panelID.uuidString,
                    "source": source,
                    "cwd_sample": normalizedCWD.map { String($0.prefix(80)) } ?? "nil",
                    "cwd_source": cwdSource,
                ]
            )
        } else {
            didApplyImmediateCWD = false
        }

        if titleChanged, let normalizedTitle {
            let deliveryMode = titleMetadataDeliveryMode(
                workspaceID: workspaceID,
                panelID: panelID,
                state: state
            )
            // Only take the immediate path when the panel surface itself is
            // visible and there is a user-visible `Terminal N` placeholder to
            // replace. Inactive tabs may still drive visible tab titles through
            // foreground throttling, but their hidden terminal surfaces should
            // not bypass coalescing.
            let isEligibleForFirstTitleImmediate =
                panelsPastFirstGhosttyTitle.contains(panelID) == false &&
                panelSurfaceIsForegroundVisible(
                    workspaceID: workspaceID,
                    panelID: panelID,
                    state: state
                )
            if isEligibleForFirstTitleImmediate {
                publishFirstGhosttyTitleImmediately(
                    workspaceID: workspaceID,
                    panelID: panelID,
                    source: source,
                    title: normalizedTitle,
                    didApplyImmediateCWD: didApplyImmediateCWD
                )
            } else {
                panelsPastFirstGhosttyTitle.insert(panelID)
                scheduleTitleMetadataUpdate(
                    workspaceID: workspaceID,
                    panelID: panelID,
                    source: source,
                    title: normalizedTitle,
                    deliveryMode: deliveryMode
                )
                ToasttyLog.debug(
                    "Scheduled coalesced terminal title metadata update from Ghostty",
                    category: .terminal,
                    metadata: [
                        "workspace_id": workspaceID.uuidString,
                        "panel_id": panelID.uuidString,
                        "source": source,
                        "title_sample": String(normalizedTitle.prefix(80)),
                        "cwd_updated_immediately": didApplyImmediateCWD ? "true" : "false",
                    ]
                )
            }
        }
        return true
    }

    private func publishFirstGhosttyTitleImmediately(
        workspaceID: UUID,
        panelID: UUID,
        source: String,
        title: String,
        didApplyImmediateCWD: Bool
    ) {
        // Any pending throttled update is stale once we publish the first
        // real Ghostty title for this panel.
        cancelPendingTitleMetadataUpdate(panelID: panelID)
        liveTitleStore.setTitle(title, for: panelID)
        panelsPastFirstGhosttyTitle.insert(panelID)
        recordMetadataUpdateDiagnostics(
            source: "\(source):first_title",
            workspaceID: workspaceID,
            panelID: panelID,
            titleChanged: true,
            cwdChanged: false,
            commandFinished: false,
            storePublished: false,
            titleSample: title,
            cwdSample: nil,
            exitCode: nil
        )
        ToasttyLog.debug(
            "Applied first terminal title metadata update to live display state, bypassing throttle",
            category: .terminal,
            metadata: [
                "workspace_id": workspaceID.uuidString,
                "panel_id": panelID.uuidString,
                "source": source,
                "title_sample": String(title.prefix(80)),
                "cwd_updated_immediately": didApplyImmediateCWD ? "true" : "false",
            ]
        )
    }

    private func shouldSuppressBootstrapWorkingDirectory(
        _ incomingWorkingDirectory: String,
        panelID: UUID,
        terminalState: TerminalPanelState,
        source: String
    ) -> Bool {
        if let suppressedWorkingDirectory = suppressedBootstrapWorkingDirectoryByPanelID[panelID] {
            // Once the bootstrap shell cwd has been identified, repeated
            // sightings of that same value stay suppressed. The next distinct
            // cwd is allowed through because restored profiled panes need a
            // way to recover before a semantic title arrives, and we do not
            // carry a heavier persisted source-ranking model here.
            guard TerminalRuntimeRegistry.cwdValuesDiffer(incomingWorkingDirectory, suppressedWorkingDirectory) == false else {
                return false
            }
            ToasttyLog.debug(
                "Suppressing repeated bootstrap working directory for restored profiled pane",
                category: .terminal,
                metadata: [
                    "panel_id": panelID.uuidString,
                    "source": source,
                    "cwd_sample": String(incomingWorkingDirectory.prefix(120)),
                ]
            )
            return true
        }

        guard normalizedProfileStartupCommandAwaitingTitleCleanup(
            panelID: panelID,
            terminalState: terminalState
        ) != nil,
        TerminalRuntimeRegistry.normalizedCWDValue(terminalState.cwd) == nil,
        let restoredLaunchWorkingDirectory = TerminalRuntimeRegistry.normalizedCWDValue(
            terminalState.launchWorkingDirectory
        ),
        TerminalRuntimeRegistry.cwdValuesDiffer(restoredLaunchWorkingDirectory, incomingWorkingDirectory) else {
            return false
        }

        suppressedBootstrapWorkingDirectoryByPanelID[panelID] = incomingWorkingDirectory
        ToasttyLog.debug(
            "Suppressing bootstrap working directory for restored profiled pane",
            category: .terminal,
            metadata: [
                "panel_id": panelID.uuidString,
                "source": source,
                "incoming_cwd_sample": String(incomingWorkingDirectory.prefix(120)),
                "launch_cwd_sample": String(restoredLaunchWorkingDirectory.prefix(120)),
            ]
        )
        return true
    }

    private func recordAcceptedLiveWorkingDirectorySignal(
        panelID: UUID,
        source: String
    ) {
        // Accepting a live cwd only clears the provisional bootstrap record.
        // Startup-title cleanup remains active until a semantic non-wrapper
        // title arrives, so late wrapper titles still stay suppressed.
        guard let suppressedBootstrapWorkingDirectory = suppressedBootstrapWorkingDirectoryByPanelID.removeValue(
            forKey: panelID
        ) else {
            return
        }

        ToasttyLog.debug(
            "Accepted live working directory after suppressing bootstrap value",
            category: .terminal,
            metadata: [
                "panel_id": panelID.uuidString,
                "source": source,
                "suppressed_cwd_sample": String(suppressedBootstrapWorkingDirectory.prefix(120)),
            ]
        )
    }

    private func shouldSuppressProfileStartupCommandTitleUpdate(
        normalizedTitle: String?,
        normalizedProfileStartupCommand: String?
    ) -> Bool {
        guard let normalizedTitle else { return false }
        guard let normalizedProfileStartupCommand else { return false }
        return normalizedTitle == normalizedProfileStartupCommand
    }

    private func shouldClearStartupTitleCleanup(
        normalizedTitle: String?,
        normalizedProfileStartupCommand: String?
    ) -> Bool {
        guard let normalizedTitle else { return false }
        guard let normalizedProfileStartupCommand else { return false }
        guard normalizedTitle != normalizedProfileStartupCommand else { return false }
        // A command Toastty typed ahead of the startup command, such as a
        // restore notice, is not the title the startup command waits for.
        return Self.titleLooksSemantic(normalizedTitle)
            && TerminalRuntimeRegistry.shouldSuppressProfileStartupCommandTitle(normalizedTitle) == false
    }

    private func normalizedProfileStartupCommandAwaitingTitleCleanup(
        panelID: UUID,
        terminalState: TerminalPanelState
    ) -> String? {
        guard let startupCommand = registry?.profileStartupCommandAwaitingTitleCleanup(
            panelID: panelID,
            terminalState: terminalState
        ) else {
            return nil
        }
        return TerminalRuntimeRegistry.normalizedMetadataValue(startupCommand)
    }

    private static func titleLooksSemantic(_ title: String) -> Bool {
        if title.hasPrefix("/") || title.hasPrefix("~") || title.hasPrefix("file://") {
            return false
        }
        if title.hasPrefix(".../") || title.hasPrefix("…/") {
            return false
        }
        return true
    }

    private func handleCommandFinishedMetadataUpdate(
        exitCode: Int?,
        workspaceID: UUID,
        panelID: UUID,
        state: AppState
    ) -> Bool {
        let now = Date()
        ToasttyLog.debug(
            "Received Ghostty command-finished metadata update",
            category: .terminal,
            metadata: [
                "workspace_id": workspaceID.uuidString,
                "panel_id": panelID.uuidString,
                "exit_code": exitCode.map(String.init) ?? "none",
            ]
        )
        recordMetadataUpdateDiagnostics(
            source: "command_finished",
            workspaceID: workspaceID,
            panelID: panelID,
            titleChanged: false,
            cwdChanged: false,
            commandFinished: true,
            storePublished: false,
            titleSample: nil,
            cwdSample: nil,
            exitCode: exitCode
        )
        // The shell can finish a command while a saved agent is still
        // starting. That event does not own the restored session or record.
        guard sessionLifecycleTracker?.isStartingRestoredSession(panelID: panelID) != true else {
            sessionLifecycleTracker?.noteCommandFinishedDuringRestore(panelID: panelID)
            return true
        }
        _ = sessionLifecycleTracker?.handleCommandFinished(
            panelID: panelID,
            exitCode: exitCode,
            at: now
        )
        if exitCode != nil {
            registry?.clearUncertainManagedRestoreInput(panelID: panelID)
        }
        // Ghostty's command-finished signal is emitted when the shell's
        // foreground command returns. For managed launches, that foreground
        // command is the agent process itself, not the agent's internal tools.
        // A restored pane's typed notice is not the agent, so its finish keeps
        // the record the pane held on to.
        if registry?.consumeRestoreNoticeCommandFinish(panelID: panelID) != true {
            clearManagedAgentResumeRecordIfNeeded(panelID: panelID)
        }

        guard prefersNativeCWDSignal(panelID: panelID) == false else {
            return true
        }
        guard let workspace = state.workspacesByID[workspaceID],
              let panelState = workspace.panelState(for: panelID),
              case .terminal = panelState else {
            return false
        }

        guard exitCode == nil || exitCode == 0 else {
            return true
        }
        return true
    }

    private func clearManagedAgentResumeRecordIfNeeded(panelID: UUID) {
        let state = store.state
        guard let workspaceID = state.workspacesByID.first(where: { entry in
            entry.value.panelState(for: panelID) != nil
        })?.key else {
            return
        }
        guard let workspace = state.workspacesByID[workspaceID],
              let panelState = workspace.panelState(for: panelID),
              case .terminal(let terminalState) = panelState,
              terminalState.resumeRecord != nil else {
            return
        }

        let previousWorkspaceResumeRecords = managedAgentResumeRecordSummaries(in: workspace)
        let previousOtherResumeRecords = managedAgentResumeRecordSummaries(
            in: workspace,
            excludingPanelID: panelID
        )
        let didClear = store.send(.updateTerminalPanelResumeRecord(panelID: panelID, resumeRecord: nil))
        if didClear {
            let nextWorkspace = store.state.workspacesByID[workspaceID]
            let nextWorkspaceResumeRecords = nextWorkspace.map {
                managedAgentResumeRecordSummaries(in: $0)
            } ?? []
            let nextOtherResumeRecords = nextWorkspace.map {
                managedAgentResumeRecordSummaries(in: $0, excludingPanelID: panelID)
            } ?? []
            let targetHasResumeRecordAfter: Bool
            if let nextPanelState = nextWorkspace?.panelState(for: panelID),
               case .terminal(let nextTerminalState) = nextPanelState {
                targetHasResumeRecordAfter = nextTerminalState.resumeRecord != nil
            } else {
                targetHasResumeRecordAfter = false
            }
            ToasttyLog.info(
                "Cleared managed agent native resume record because terminal command finished",
                category: .terminal,
                metadata: [
                    "workspace_id": workspaceID.uuidString,
                    "panel_id": panelID.uuidString,
                    "agent": terminalState.resumeRecord?.agent.rawValue ?? "unknown",
                    "target_has_resume_record_before": "true",
                    "target_has_resume_record_after": targetHasResumeRecordAfter ? "true" : "false",
                    "workspace_resume_record_count_before": String(previousWorkspaceResumeRecords.count),
                    "workspace_resume_record_count_after": String(nextWorkspaceResumeRecords.count),
                    "other_resume_record_count_before": String(previousOtherResumeRecords.count),
                    "other_resume_record_count_after": String(nextOtherResumeRecords.count),
                    "other_resume_records_before": managedAgentResumeRecordLogSummary(previousOtherResumeRecords),
                    "other_resume_records_after": managedAgentResumeRecordLogSummary(nextOtherResumeRecords),
                ]
            )
        }
    }

    private func managedAgentResumeRecordSummaries(
        in workspace: WorkspaceState,
        excludingPanelID: UUID? = nil
    ) -> [String] {
        workspace.allPanelsByID
            .sorted { $0.key.uuidString < $1.key.uuidString }
            .compactMap { panelID, panelState -> String? in
                if let excludingPanelID, panelID == excludingPanelID {
                    return nil
                }
                guard case .terminal(let terminalState) = panelState,
                      let resumeRecord = terminalState.resumeRecord else {
                    return nil
                }
                return "\(panelID.uuidString):\(resumeRecord.agent.rawValue)"
            }
    }

    private func managedAgentResumeRecordLogSummary(
        _ records: [String],
        limit: Int = 12
    ) -> String {
        guard records.isEmpty == false else { return "none" }

        let visibleRecords = records.prefix(limit)
        let suffix = records.count > limit ? ["+\(records.count - limit)"] : []
        return (Array(visibleRecords) + suffix).joined(separator: ",")
    }

    private func resolvedActionPanelID(in workspace: WorkspaceState) -> UUID? {
        if let focusedPanelID = workspace.focusedPanelID,
           workspace.panels[focusedPanelID] != nil,
           workspace.layoutTree.slotContaining(panelID: focusedPanelID) != nil {
            return focusedPanelID
        }

        for leaf in workspace.layoutTree.allSlotInfos {
            let panelID = leaf.panelID
            if workspace.panels[panelID] != nil {
                return panelID
            }
        }

        return nil
    }
}
#endif
