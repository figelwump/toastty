import RemoteProtocol
import Combine
import CoreState
import Foundation

@MainActor
protocol ManagedAgentLaunchPlanning: AnyObject {
    func prepareManagedLaunch(
        _ request: ManagedAgentLaunchRequest,
        inheritedScopedWorkspaceIDs: Set<UUID>?
    ) throws -> ManagedAgentLaunchPlan
    func prepareManagedLaunchAsync(
        _ request: ManagedAgentLaunchRequest,
        inheritedScopedWorkspaceIDs: Set<UUID>?
    ) async throws -> ManagedAgentLaunchPlan
    func prepareRestoredManagedLaunch(
        _ request: ManagedAgentLaunchRequest,
        inheritedScopedWorkspaceIDs: Set<UUID>?,
        isAutomaticRestore: Bool
    ) throws -> ManagedAgentLaunchPlan
    /// Runs `body`, in which restored launches of the same agent use one
    /// check of its skills on disk instead of one check each.
    func sharingRestoredSkillsPreparation(_ body: () -> Void)
    func discardManagedLaunch(sessionID: String)
    func cancelNativeSessionObservation(sessionID: String)
    /// Toastty knows that the session's launch did not give the agent its
    /// shipped skills (`ManagedAgentLaunchPlan.lacksShippedSkills`).
    func lacksShippedSkills(sessionID: String) -> Bool
}

/// Names the folder a task works in: its worktree, else its project folder.
@MainActor
protocol TaskFolderProviding: AnyObject {
    func taskFolder(taskID: UUID) -> String?
}

extension ManagedAgentLaunchPlanning {
    func sharingRestoredSkillsPreparation(_ body: () -> Void) { body() }

    func prepareManagedLaunch(_ request: ManagedAgentLaunchRequest) throws -> ManagedAgentLaunchPlan {
        try prepareManagedLaunch(request, inheritedScopedWorkspaceIDs: nil)
    }

    func prepareManagedLaunchAsync(
        _ request: ManagedAgentLaunchRequest,
        inheritedScopedWorkspaceIDs: Set<UUID>? = nil
    ) async throws -> ManagedAgentLaunchPlan {
        try prepareManagedLaunch(
            request,
            inheritedScopedWorkspaceIDs: inheritedScopedWorkspaceIDs
        )
    }

    func prepareRestoredManagedLaunch(
        _ request: ManagedAgentLaunchRequest,
        inheritedScopedWorkspaceIDs: Set<UUID>? = nil
    ) throws -> ManagedAgentLaunchPlan {
        try prepareRestoredManagedLaunch(
            request, inheritedScopedWorkspaceIDs: inheritedScopedWorkspaceIDs, isAutomaticRestore: false
        )
    }

    func prepareRestoredManagedLaunch(
        _ request: ManagedAgentLaunchRequest,
        inheritedScopedWorkspaceIDs: Set<UUID>?,
        isAutomaticRestore: Bool
    ) throws -> ManagedAgentLaunchPlan {
        try prepareManagedLaunch(
            request,
            inheritedScopedWorkspaceIDs: inheritedScopedWorkspaceIDs
        )
    }
}

@MainActor
final class ManagedAgentLaunchPlanner: ManagedAgentLaunchPlanning {
    private weak var store: AppStore?
    private weak var sessionRuntimeStore: SessionRuntimeStore?
    private let fileManager: FileManager
    private let repositoryRootResolver: @MainActor (String?) -> RepositoryRootResolution
    private let nowProvider: @Sendable () -> Date
    private let cliExecutablePathProvider: @Sendable () -> String?
    private let socketPathProvider: @Sendable () -> String
    private let codexStatusTrackingSourceProvider: @MainActor () -> CodexStatusTrackingSource
    private let readVisibleText: @MainActor (UUID) -> String?
    private let promptState: @MainActor (UUID) -> TerminalPromptState
    private let nativeSessionObserverRegistry: any ManagedAgentNativeSessionObserving
    private let codexResumeResolver: any CodexManagedSessionResolving
    private let codexSubagentProfileResolver: any CodexSubagentProfileResolving
    private let codexSkillsResolver: any CodexManagedLaunchSkillsResolving
    private let claudeSkillsBundleManager: any ClaudeSkillsBundleManaging
    private let userSkillSnapshotProvider: any ToasttyUserSkillSnapshotProviding
    private let managedAgentLaunchArtifactStore: ManagedAgentLaunchArtifactStore?
    /// Names each task's folder. An Antigravity launch in that folder trusts it.
    weak var taskFolders: (any TaskFolderProviding)?
    /// App-process environment source for launch-scoped runtime-path
    /// resolution (the `TOASTTY_USER_SKILLS_ROOT` harness override lives
    /// here). Injectable for tests.
    private let processEnvironmentProvider: @Sendable () -> [String: String]
    /// Bound on user-snapshot preparation during async launch prep; matches
    /// the Codex skills operation budget. Settable for tests.
    var userSkillSnapshotPreparationTimeout: TimeInterval = CodexSkillsManager.operationTimeout
    private var sharesRestoredSkillsPreparation = false
    private var sharedStagedSkillsConfiguration: ClaudeSkillsLaunchConfiguration?
    private var sessionRegistryObservation: AnyCancellable?
    private var lastSweptActiveSessionIDs: Set<String>?
    private var managedArtifactsBySessionID: [String: ManagedLaunchArtifacts] = [:]
    /// Sessions whose launch did not give the agent its shipped skills.
    private var sessionIDsWithoutShippedSkills: Set<String> = []
    private var codexRolloutWatchersBySessionID: [String: CodexRolloutSessionLogWatcherRegistration] = [:]
    private var desiredCodexRolloutLogURLsBySessionID: [String: URL] = [:]
    private var codexRolloutWatcherTransitionsBySessionID: [String: CodexRolloutWatcherTransition] = [:]
    private var codexSessionLogCursorStatesByKey: [CodexSessionLogStreamKey: CodexSessionLogCursorStateRegistration] = [:]
    private var codexSubagentProfileResolutionsByKey: [
        CodexSubagentProfileResolutionKey: CodexSubagentProfileResolutionRegistration
    ] = [:]
    private var codexSubagentTerminalWatchersByKey: [
        CodexSubagentTerminalWatcherKey: CodexSubagentTerminalWatcherRegistration
    ] = [:]

    init(
        store: AppStore,
        sessionRuntimeStore: SessionRuntimeStore,
        fileManager: FileManager = .default,
        repositoryRootResolver: @escaping @MainActor (String?) -> RepositoryRootResolution = ManagedAgentLaunchPlanner.defaultRepositoryRootResolver,
        nowProvider: @escaping @Sendable () -> Date = Date.init,
        cliExecutablePathProvider: @escaping @Sendable () -> String?,
        socketPathProvider: @escaping @Sendable () -> String,
        codexStatusTrackingSourceProvider: @escaping @MainActor () -> CodexStatusTrackingSource = ManagedAgentLaunchPlanner.defaultCodexStatusTrackingSource,
        readVisibleText: @escaping @MainActor (UUID) -> String?,
        promptState: @escaping @MainActor (UUID) -> TerminalPromptState,
        nativeSessionObserverRegistry: (any ManagedAgentNativeSessionObserving)? = nil,
        codexResumeResolver: (any CodexManagedSessionResolving)? = nil,
        codexSubagentProfileResolver: (any CodexSubagentProfileResolving)? = nil,
        codexSkillsResolver: (any CodexManagedLaunchSkillsResolving)? = nil,
        claudeSkillsBundleManager: (any ClaudeSkillsBundleManaging)? = nil,
        userSkillSnapshotProvider: (any ToasttyUserSkillSnapshotProviding)? = nil,
        processEnvironmentProvider: (@Sendable () -> [String: String])? = nil,
        managedAgentLaunchArtifactStore: ManagedAgentLaunchArtifactStore? = nil
    ) {
        self.store = store
        self.sessionRuntimeStore = sessionRuntimeStore
        self.fileManager = fileManager
        self.repositoryRootResolver = repositoryRootResolver
        self.nowProvider = nowProvider
        self.cliExecutablePathProvider = cliExecutablePathProvider
        self.socketPathProvider = socketPathProvider
        self.codexStatusTrackingSourceProvider = codexStatusTrackingSourceProvider
        self.readVisibleText = readVisibleText
        self.promptState = promptState
        self.nativeSessionObserverRegistry = nativeSessionObserverRegistry
            ?? ManagedAgentNativeSessionObserverRegistry(
                store: store,
                sessionRuntimeStore: sessionRuntimeStore,
                fileManager: fileManager,
                nowProvider: nowProvider
            )
        self.codexResumeResolver = codexResumeResolver ?? CodexManagedSessionResolver()
        self.codexSubagentProfileResolver = codexSubagentProfileResolver
            ?? CodexSubagentProfileResolver()
        self.codexSkillsResolver = codexSkillsResolver
            ?? CodexManagedLaunchSkillsResolver(fileManager: fileManager)
        self.claudeSkillsBundleManager = claudeSkillsBundleManager
            ?? ClaudeSkillsBundleManager(fileManager: fileManager)
        self.userSkillSnapshotProvider = userSkillSnapshotProvider
            ?? ToasttyUserSkillCatalog(fileManager: fileManager)
        self.managedAgentLaunchArtifactStore = managedAgentLaunchArtifactStore
        self.processEnvironmentProvider = processEnvironmentProvider
            ?? { ProcessInfo.processInfo.environment }
        sessionRegistryObservation = sessionRuntimeStore.$sessionRegistry.sink { [weak self] registry in
            Task { @MainActor in
                await self?.synchronizeCodexSubagentTerminalWatchers(with: registry)
                await self?.cleanupManagedArtifacts(forInactiveSessionsIn: registry)
            }
        }
        store.addActionAppliedObserver { [weak self] action, _, nextState in
            guard case .updateTerminalPanelResumeRecord = action else {
                return
            }
            self?.synchronizeCodexRolloutWatchers(with: nextState)
        }
    }

    func prepareManagedLaunch(
        _ request: ManagedAgentLaunchRequest,
        inheritedScopedWorkspaceIDs: Set<UUID>? = nil
    ) throws -> ManagedAgentLaunchPlan {
        let target = try resolveManagedLaunchTarget(panelID: request.panelID)
        let assessedWorkingDirectory = normalizedNonEmpty(request.cwd) ?? target.cwd
        let codexSkillsDecision = request.agent == .codex
            ? codexSkillsResolver.resolve(
                request: request,
                workingDirectory: assessedWorkingDirectory
            )
            : nil
        let stagedSkillsConfiguration = request.agent.usesStagedSkillsTree
            ? claudeSkillsBundleManager.existingVerifiedConfiguration()
            : nil
        // Synchronous preparation never builds a snapshot; it reuses the
        // newest valid on-disk snapshot resolution or launches without user
        // skills. Codex synchronous launches need no resolution at all: any
        // previously delivered user entry already rides in the profile
        // overlay.
        let userSkillResolution = request.agent.usesStagedSkillsTree
            ? userSkillSnapshotProvider.existingSnapshotResolution()
            : nil
        return try prepareManagedLaunch(
            request,
            inheritedScopedWorkspaceIDs: inheritedScopedWorkspaceIDs,
            codexSkillsDecision: codexSkillsDecision,
            stagedSkillsConfiguration: stagedSkillsConfiguration,
            deliveredUserSkillsRootPath: deliveredUserSkillsRootPath(
                for: request.agent,
                resolution: userSkillResolution
            ),
            assessedWorkingDirectory: assessedWorkingDirectory
        )
    }

    func prepareManagedLaunchAsync(
        _ request: ManagedAgentLaunchRequest,
        inheritedScopedWorkspaceIDs: Set<UUID>? = nil
    ) async throws -> ManagedAgentLaunchPlan {
        let target = try resolveManagedLaunchTarget(panelID: request.panelID)
        let assessedWorkingDirectory = normalizedNonEmpty(request.cwd) ?? target.cwd
        // Resolved once per launch preparation and passed to both hosts.
        let userSkillResolution = request.agent == .codex || request.agent.usesStagedSkillsTree
            ? await preparedUserSkillResolution()
            : nil
        let codexSkillsDecision = request.agent == .codex
            ? await codexSkillsResolver.resolveForManagedLaunch(
                request: request,
                workingDirectory: assessedWorkingDirectory,
                userSkillResolution: userSkillResolution ?? .unavailable
            )
            : nil
        let stagedSkillsConfiguration = request.agent.usesStagedSkillsTree
            ? await claudeSkillsBundleManager.prepareForManagedLaunch()
            : nil
        let plan = try prepareManagedLaunch(
            request,
            inheritedScopedWorkspaceIDs: inheritedScopedWorkspaceIDs,
            codexSkillsDecision: codexSkillsDecision,
            stagedSkillsConfiguration: stagedSkillsConfiguration,
            deliveredUserSkillsRootPath: deliveredUserSkillsRootPath(
                for: request.agent,
                resolution: userSkillResolution
            ),
            assessedWorkingDirectory: assessedWorkingDirectory
        )
        postSkillsProvisionedNoticeIfNeeded(
            request: request,
            plan: plan,
            codexSkillsDecision: codexSkillsDecision,
            stagedSkillsConfiguration: stagedSkillsConfiguration,
            userSkillSnapshot: userSkillResolution?.snapshot
        )
        return plan
    }

    func prepareRestoredManagedLaunch(
        _ request: ManagedAgentLaunchRequest,
        inheritedScopedWorkspaceIDs: Set<UUID>?,
        isAutomaticRestore: Bool
    ) throws -> ManagedAgentLaunchPlan {
        let target = try resolveManagedLaunchTarget(panelID: request.panelID)
        let assessedWorkingDirectory = normalizedNonEmpty(request.cwd) ?? target.cwd
        // Restored preparation reuses the newest existing on-disk snapshot
        // resolution (receipt/existence checks only) and never builds one.
        let userSkillResolution = request.agent == .codex || request.agent.usesStagedSkillsTree
            ? userSkillSnapshotProvider.existingSnapshotResolution()
            : nil
        let codexSkillsDecision = request.agent == .codex
            ? codexSkillsResolver.resolveForRestoredManagedLaunch(
                request: request,
                workingDirectory: assessedWorkingDirectory,
                userSkillResolution: userSkillResolution ?? .unavailable
            )
            : nil
        let stagedSkillsConfiguration = request.agent.usesStagedSkillsTree
            ? sharedStagedSkillsConfiguration ?? claudeSkillsBundleManager.prepareForRestoredManagedLaunch()
            : nil
        if sharesRestoredSkillsPreparation, let stagedSkillsConfiguration {
            sharedStagedSkillsConfiguration = stagedSkillsConfiguration
        }
        let plan = try prepareManagedLaunch(
            request,
            inheritedScopedWorkspaceIDs: inheritedScopedWorkspaceIDs,
            codexSkillsDecision: codexSkillsDecision,
            stagedSkillsConfiguration: stagedSkillsConfiguration,
            deliveredUserSkillsRootPath: deliveredUserSkillsRootPath(
                for: request.agent,
                resolution: userSkillResolution
            ),
            assessedWorkingDirectory: assessedWorkingDirectory,
            launchReason: .restore,
            isAutomaticRestore: isAutomaticRestore
        )
        postSkillsProvisionedNoticeIfNeeded(
            request: request,
            plan: plan,
            codexSkillsDecision: codexSkillsDecision,
            stagedSkillsConfiguration: stagedSkillsConfiguration,
            userSkillSnapshot: userSkillResolution?.snapshot
        )
        return plan
    }

    func sharingRestoredSkillsPreparation(_ body: () -> Void) {
        sharesRestoredSkillsPreparation = true
        defer {
            sharesRestoredSkillsPreparation = false
            sharedStagedSkillsConfiguration = nil
        }
        codexSkillsResolver.sharingRestoredPreparation(body)
    }

    /// Runtime-specific projection of one user skills snapshot: Claude and
    /// Cursor take the generated plugin root, and the other additive runtimes
    /// take the plain skills tree inside it.
    private func deliveredUserSkillsRootPath(
        for agent: AgentKind,
        resolution: UserSkillSnapshotResolution?
    ) -> String? {
        guard agent.usesStagedSkillsTree, let resolution else { return nil }
        switch resolution {
        case .snapshot(let snapshot):
            return userSkillsRootPath(for: agent, snapshot: snapshot)
        case .empty:
            return nil
        case .unavailable:
            // An incomplete resolution (timed-out or failed build) falls back
            // to the newest snapshot the catalog can verify right now, and
            // drops the delivery when nothing verifies — never a destructive
            // outcome for an additive runtime either way.
            return userSkillSnapshotProvider.existingSnapshot().map { snapshot in
                userSkillsRootPath(for: agent, snapshot: snapshot)
            }
        }
    }

    private func userSkillsRootPath(
        for agent: AgentKind,
        snapshot: UserSkillPluginSnapshot
    ) -> String {
        agent == .claude || agent == .cursor
            ? snapshot.pluginRootURL.path
            : snapshot.skillsRootURL.path
    }

    /// Builds (or reuses) the user skills snapshot off the main actor,
    /// bounded by `userSkillSnapshotPreparationTimeout`, and reports its
    /// provenance: `.empty` only when the completed scan confirmed zero
    /// accepted packages; `.unavailable` for a build failure or timeout so
    /// delivery never mistakes an incomplete resolution for "the user has no
    /// skills". On timeout the abandoned build may finish in the background
    /// harmlessly: staging is isolated and publication is an atomic rename,
    /// so a later launch can reuse it.
    private func preparedUserSkillResolution() async -> UserSkillSnapshotResolution {
        let provider = userSkillSnapshotProvider
        let timeout = userSkillSnapshotPreparationTimeout
        return await withCheckedContinuation { continuation in
            let oneShot = OneShotSnapshotContinuation(continuation)
            DispatchQueue.global(qos: .userInitiated).async {
                let resolution: UserSkillSnapshotResolution
                do {
                    resolution = try provider.prepareSnapshot()
                        .map { .snapshot($0) } ?? .empty
                } catch {
                    let diagnostic: String
                    switch error as? ToasttyUserSkillCatalogError {
                    case .sourceUnreadable: diagnostic = "source_unreadable"
                    case .snapshotWriteFailed: diagnostic = "snapshot_write_failed"
                    case .snapshotVerificationFailed: diagnostic = "snapshot_verification_failed"
                    case nil: diagnostic = "unknown"
                    }
                    ToasttyLog.warning(
                        "User skills snapshot preparation failed; launching with shipped skills only",
                        category: .automation,
                        metadata: [
                            "diagnostic": diagnostic,
                            "error": error.localizedDescription,
                        ]
                    )
                    resolution = .unavailable
                }
                _ = oneShot.resume(returning: resolution)
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeout) {
                if oneShot.resume(returning: .unavailable) {
                    ToasttyLog.warning(
                        "User skills snapshot preparation timed out; launching with shipped skills only",
                        category: .automation,
                        metadata: [
                            "diagnostic": "snapshot_preparation_timed_out",
                            "timeout_seconds": String(timeout),
                        ]
                    )
                }
            }
        }
    }

    private func postSkillsProvisionedNoticeIfNeeded(
        request: ManagedAgentLaunchRequest,
        plan: ManagedAgentLaunchPlan,
        codexSkillsDecision: CodexManagedLaunchSkillsDecision?,
        stagedSkillsConfiguration: ClaudeSkillsLaunchConfiguration?,
        userSkillSnapshot: UserSkillPluginSnapshot?
    ) {
        let windowID = plan.windowID
        // Preparation does not establish whether native trust permitted
        // Grok or Antigravity to discover the staged skills.
        guard request.agent != .grok, request.agent != .antigravity else { return }
        // A launch that left the skills out, such as a wrapper command or a
        // refused Codex profile, did not get them, whatever was prepared;
        // its unavailable notice must stay.
        guard plan.lacksShippedSkills == false else { return }
        let isAvailable: Bool
        if request.agent == .codex {
            isAvailable = codexSkillsDecision?.configuration != nil
                && codexSkillsDecision?.status?.isReady == true
        } else if request.agent.usesStagedSkillsTree {
            // Additive runtimes post on a resolved staged configuration (the
            // Claude precedent), except when the caller's argv explicitly opts
            // pi out of injection — announcing provisioned skills right after
            // a `--no-skills`/`--no-extensions` launch would be wrong. Unsafe
            // or opaque argv shapes keep the optimistic notice, matching
            // Claude and Codex today.
            isAvailable = stagedSkillsConfiguration != nil
                && (request.agent != .pi
                    || AgentLaunchInstrumentation.piLaunchWillInjectSkills(argv: request.argv))
        } else {
            isAvailable = false
        }
        guard isAvailable else { return }
        NotificationCenter.default.post(
            name: .toasttyManagedAgentSkillsProvisioned,
            object: ManagedAgentSkillsProvisionedNotice(
                windowID: windowID,
                agent: request.agent,
                shippedSkillCount: ToasttyAgentPluginBundle.skills.count,
                deliveredUserSkillCount: Self.deliveredUserSkillCount(
                    agent: request.agent,
                    codexUserSkills: codexSkillsDecision?.userSkills,
                    userSkillSnapshot: userSkillSnapshot
                )
            )
        )
    }

    /// Number of user skill packages actually delivered with this launch.
    /// Codex requires a `.delivered` user-plugin outcome; the additive
    /// runtimes deliver the snapshot's projected root directly whenever a
    /// snapshot was resolved.
    static func deliveredUserSkillCount(
        agent: AgentKind,
        codexUserSkills: CodexUserSkillsDeliveryState?,
        userSkillSnapshot: UserSkillPluginSnapshot?
    ) -> Int {
        guard let userSkillSnapshot else { return 0 }
        if agent == .codex {
            guard case .delivered = codexUserSkills else { return 0 }
            return userSkillSnapshot.acceptedPackageNames.count
        }
        guard agent.usesStagedSkillsTree else { return 0 }
        return userSkillSnapshot.acceptedPackageNames.count
    }

    private func prepareManagedLaunch(
        _ request: ManagedAgentLaunchRequest,
        inheritedScopedWorkspaceIDs: Set<UUID>?,
        codexSkillsDecision: CodexManagedLaunchSkillsDecision?,
        stagedSkillsConfiguration: ClaudeSkillsLaunchConfiguration?,
        deliveredUserSkillsRootPath: String?,
        assessedWorkingDirectory: String?,
        launchReason: AgentHookLaunchReason = .managed,
        isAutomaticRestore: Bool = false
    ) throws -> ManagedAgentLaunchPlan {
        guard let sessionRuntimeStore else {
            throw AgentLaunchError.serviceUnavailable
        }

        let target = try resolveManagedLaunchTarget(panelID: request.panelID)
        let resolvedCWD = normalizedNonEmpty(request.cwd) ?? target.cwd
        if request.agent == .antigravity,
           request.isCoordinator || store?.state.workspacesByID[target.workspaceID]?.taskID == nil {
            throw AgentLaunchError.invalidLaunchOverride(
                parameter: "agent", message: "Google Antigravity is available in Toastty task spaces"
            )
        }
        let effectiveCodexSkillsConfiguration: CodexSkillsLaunchConfiguration? = if request.agent == .codex,
                                                                                    resolvedCWD != assessedWorkingDirectory {
            nil
        } else {
            codexSkillsDecision?.configuration
        }
        let repoRootResolution = repositoryRootResolver(resolvedCWD)
        let repoRoot = repoRootResolution.repoRoot
        logRepositoryRootResolutionIfNeeded(
            repoRootResolution,
            cwd: resolvedCWD,
            agent: request.agent,
            panelID: target.panelID
        )
        let cliExecutablePath = try resolveCLIExecutablePath()
        let sessionID = UUID().uuidString
        let codexStatusTrackingSource = statusTrackingSource(for: request.agent)
        if request.agent == .antigravity,
           ManagedAgentResumeResolver.expectedNativeSessionID(agent: request.agent, argv: request.argv) != nil {
            // agy restores previously added directories with the conversation
            // and can pick their plugins before the new launch's plugins.
            let activeSessionIDs = Set(sessionRuntimeStore.sessionRegistry.sessionsByID.values.filter(\.isActive).map(\.sessionID))
            managedAgentLaunchArtifactStore?.sweep(activeSessionIDs: activeSessionIDs, skipGraceFor: .antigravity)
        }
        let preparedLaunch = try prepareLaunch(
            agent: request.agent,
            argv: request.argv,
            cliExecutablePath: cliExecutablePath,
            sessionID: sessionID,
            workingDirectory: resolvedCWD,
            trustedFolder: request.agent == .antigravity
                ? taskFolder(matching: resolvedCWD, workspaceID: target.workspaceID) : nil,
            launchEnvironment: request.environment,
            codexStatusTrackingSource: codexStatusTrackingSource,
            codexSkillsIntegration: effectiveCodexSkillsConfiguration,
            codexSupportsNoDaemon: codexSkillsDecision?.supportsNoDaemon ?? false,
            stagedSkillsIntegration: stagedSkillsConfiguration,
            deliveredUserSkillsRootPath: deliveredUserSkillsRootPath,
            isCoordinator: request.isCoordinator
        )
        reportMissingCodexSkillsIfNeeded(
            request: request,
            target: target,
            decision: codexSkillsDecision,
            effectiveConfiguration: effectiveCodexSkillsConfiguration,
            injectionResult: preparedLaunch.codexSkillsInjectionResult
        )
        reportMissingClaudeSkillsIfNeeded(
            request: request,
            target: target,
            stagedSkillsConfiguration: stagedSkillsConfiguration,
            preparedLaunch: preparedLaunch
        )
        let launchStart = nowProvider()
        let parentSessionID = resolvedParentSessionID(
            for: request,
            panelID: target.panelID,
            sessionRuntimeStore: sessionRuntimeStore,
            at: launchStart
        )

        prepareRemoteConversationForLaunch(
            request,
            panelID: target.panelID,
            launchStart: launchStart
        )

        sessionRuntimeStore.startSession(
            sessionID: sessionID,
            agent: request.agent,
            panelID: target.panelID,
            windowID: target.windowID,
            workspaceID: target.workspaceID,
            parentSessionID: parentSessionID,
            usesSessionStatusNotifications: true,
            codexStatusTrackingSource: codexStatusTrackingSource,
            cwd: resolvedCWD,
            repoRoot: repoRoot,
            scopedWorkspaceIDs: inheritedScopedWorkspaceIDs,
            launchReason: launchReason,
            isStartingRestore: isAutomaticRestore,
            at: launchStart
        )
        // Only an agent that reports its own status can confirm the turn its
        // first prompt starts. Without that, the terminal's program status
        // shows what runs instead.
        // A restore reserves the session before the provider has a prompt.
        if !isAutomaticRestore {
            if request.startsWithPrompt, preparedLaunch.allowsProgramStatusFallback == false {
                sessionRuntimeStore.startInitialPromptTurn(sessionID: sessionID, at: launchStart)
            } else {
                sessionRuntimeStore.updateStatus(
                    sessionID: sessionID,
                    status: SessionStatus(kind: .idle, summary: "Waiting", detail: "Ready for prompt"),
                    at: launchStart
                )
            }
        }
        if preparedLaunch.allowsProgramStatusFallback {
            sessionRuntimeStore.allowProgramStatusFallback(sessionID: sessionID)
        }
        if request.agent == .antigravity, let artifacts = preparedLaunch.artifacts {
            sessionRuntimeStore.trackAntigravityLaunch(
                sessionID: sessionID,
                expectedConversationID: ManagedAgentResumeResolver.expectedNativeSessionID(
                    agent: request.agent, argv: request.argv
                ),
                hookWorkspaceDirectory: AntigravityLaunchInstrumentation.customizationDirectory(in: artifacts.directoryURL)
            )
        }
        logCodexStatusTrackingSourceIfNeeded(
            agent: request.agent,
            source: codexStatusTrackingSource,
            sessionID: sessionID,
            panelID: target.panelID,
            windowID: target.windowID,
            workspaceID: target.workspaceID
        )
        registerManagedArtifacts(
            preparedLaunch.artifacts,
            sessionID: sessionID,
            codexStatusTrackingSource: codexStatusTrackingSource
        )
        if let resolvedCWD, request.agent != .antigravity {
            nativeSessionObserverRegistry.startObservation(
                ManagedAgentNativeSessionObservationContext(
                    managedSessionID: sessionID,
                    agent: request.agent,
                    panelID: target.panelID,
                    cwd: resolvedCWD,
                    launchStart: launchStart,
                    expectedNativeSessionID: ManagedAgentResumeResolver.expectedNativeSessionID(
                        agent: request.agent,
                        argv: request.argv
                    )
                )
            )
        } else if resolvedCWD == nil {
            ToasttyLog.warning(
                "Skipping managed agent native session observation because launch cwd is unavailable",
                category: .terminal,
                metadata: [
                    "session_id": sessionID,
                    "agent": request.agent.rawValue,
                    "panel_id": target.panelID.uuidString,
                ]
            )
        }

        var environment = request.environment
        for (key, value) in AgentLaunchInstrumentation.baselineEnvironment(for: request.agent) {
            environment[key] = value
        }
        for (key, value) in preparedLaunch.environment {
            environment[key] = value
        }
        environment[ToasttyLaunchContextEnvironment.sessionIDKey] = sessionID
        environment[ToasttyLaunchContextEnvironment.agentKey] = request.agent.rawValue
        environment[ToasttyLaunchContextEnvironment.panelIDKey] = target.panelID.uuidString
        environment[ToasttyLaunchContextEnvironment.socketPathKey] = socketPathProvider()
        environment[ToasttyLaunchContextEnvironment.cliPathKey] = cliExecutablePath
        // Advertise the effective user-skills SOURCE directory. User skills
        // are user state: runtime-home overrides in the launch environment no
        // longer redirect it — the resolution follows the real user home
        // unless the app's own process environment carries
        // TOASTTY_USER_SKILLS_ROOT (the hermetic harness override; the same
        // key doubles as this advertisement). Per-launch callers cannot spoof
        // it: the key is reserved by AgentLaunchService's environment
        // validation. The directory is only advertised, never created here.
        let launchRuntimeEnvironment = processEnvironmentProvider()
            .merging(request.environment) { _, new in new }
        environment[ToasttyLaunchContextEnvironment.userSkillsRootKey] =
            ToasttyRuntimePaths.resolve(environment: launchRuntimeEnvironment)
                .userSkillsDirectoryURL.path
        if let resolvedCWD {
            environment[ToasttyLaunchContextEnvironment.cwdKey] = resolvedCWD
        }
        if let repoRoot {
            environment[ToasttyLaunchContextEnvironment.repoRootKey] = repoRoot
        }

        let plan = ManagedAgentLaunchPlan(
            sessionID: sessionID,
            agent: request.agent,
            panelID: target.panelID,
            windowID: target.windowID,
            workspaceID: target.workspaceID,
            cwd: resolvedCWD,
            repoRoot: repoRoot,
            argv: preparedLaunch.argv,
            environment: environment
        )
        if plan.lacksShippedSkills {
            sessionIDsWithoutShippedSkills.insert(sessionID)
        }
        return plan
    }

    func lacksShippedSkills(sessionID: String) -> Bool {
        sessionIDsWithoutShippedSkills.contains(sessionID)
    }

    private static func defaultRepositoryRootResolver(_ cwd: String?) -> RepositoryRootResolution {
        RepositoryRootLocator.inferRepoRootBestEffort(from: cwd)
    }

    private func logRepositoryRootResolutionIfNeeded(
        _ resolution: RepositoryRootResolution,
        cwd: String?,
        agent: AgentKind,
        panelID: UUID
    ) {
        let metadata = [
            "agent": agent.rawValue,
            "panel_id": panelID.uuidString,
            "cwd_present": normalizedNonEmpty(cwd) == nil ? "false" : "true",
            "repo_root_found": resolution.repoRoot == nil ? "false" : "true",
            "duration_seconds": Self.formattedSeconds(resolution.duration),
            "timeout_seconds": Self.formattedSeconds(RepositoryRootLocator.defaultBestEffortTimeout),
        ]

        if resolution.timedOut {
            ToasttyLog.warning(
                "Timed out inferring repository root for managed agent launch",
                category: .terminal,
                metadata: metadata
            )
            return
        }

        guard resolution.duration >= RepositoryRootLocator.slowInferenceThreshold else {
            return
        }

        ToasttyLog.info(
            "Repository root inference was slow for managed agent launch",
            category: .terminal,
            metadata: metadata
        )
    }

    private static func formattedSeconds(_ value: TimeInterval) -> String {
        String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), value)
    }

    func discardManagedLaunch(sessionID: String) {
        guard let sessionRuntimeStore else {
            return
        }
        let abandonedArtifacts = managedArtifactsBySessionID.removeValue(forKey: sessionID)
        sessionIDsWithoutShippedSkills.remove(sessionID)
        nativeSessionObserverRegistry.cancelObservation(sessionID: sessionID)
        sessionRuntimeStore.stopSession(sessionID: sessionID, at: nowProvider())
        Task { @MainActor in
            if let abandonedArtifacts {
                await cleanup(abandonedArtifacts, abandoned: true)
            }
            await cleanupCodexRolloutWatcher(for: sessionID)
            removeCodexSessionLogCursorStates(for: sessionID)
        }
    }

    func cancelNativeSessionObservation(sessionID: String) {
        nativeSessionObserverRegistry.cancelObservation(sessionID: sessionID)
    }

    private func resolveManagedLaunchTarget(panelID: UUID) throws -> ManagedLaunchTarget {
        guard let store else {
            throw AgentLaunchError.serviceUnavailable
        }

        let state = store.state
        guard let location = Self.locatePanel(panelID, in: state) else {
            throw AgentLaunchError.panelDoesNotExist
        }
        guard let workspace = state.workspacesByID[location.workspaceID] else {
            throw AgentLaunchError.workspaceDoesNotExist
        }
        guard case .terminal(let terminalState)? = workspace.panelState(for: panelID) else {
            throw AgentLaunchError.panelIsNotTerminal
        }
        return ManagedLaunchTarget(
            windowID: location.windowID,
            workspaceID: location.workspaceID,
            panelID: panelID,
            cwd: terminalState.agentLaunchWorkingDirectory
        )
    }

    private func resolveCLIExecutablePath() throws -> String {
        guard let candidatePath = normalizedNonEmpty(cliExecutablePathProvider()) else {
            throw AgentLaunchError.cliUnavailable(path: nil)
        }
        guard fileManager.isExecutableFile(atPath: candidatePath) else {
            throw AgentLaunchError.cliUnavailable(path: candidatePath)
        }
        return candidatePath
    }

    /// `cwd` when it names the folder of the task that owns the workspace.
    /// agy asks before it works in a folder that it has not seen. Toastty
    /// answers for the task's own folder only, not for a launch elsewhere.
    private func taskFolder(matching cwd: String?, workspaceID: UUID) -> String? {
        guard let cwd, let taskID = store?.state.workspacesByID[workspaceID]?.taskID,
              let folder = taskFolders?.taskFolder(taskID: taskID),
              TaskCoordinator.samePath(cwd, folder) else { return nil }
        return cwd
    }

    private func prepareLaunch(
        agent: AgentKind,
        argv: [String],
        cliExecutablePath: String,
        sessionID: String,
        workingDirectory: String?,
        trustedFolder: String?,
        launchEnvironment: [String: String],
        codexStatusTrackingSource: CodexStatusTrackingSource,
        codexSkillsIntegration: CodexSkillsLaunchConfiguration?,
        codexSupportsNoDaemon: Bool = false,
        stagedSkillsIntegration: ClaudeSkillsLaunchConfiguration?,
        deliveredUserSkillsRootPath: String? = nil,
        isCoordinator: Bool
    ) throws -> PreparedAgentLaunchCommand {
        do {
            return try AgentLaunchInstrumentation.prepare(
                agent: agent,
                argv: argv,
                cliExecutablePath: cliExecutablePath,
                sessionID: sessionID,
                workingDirectory: workingDirectory,
                trustedFolder: trustedFolder,
                fileManager: fileManager,
                artifactStore: managedAgentLaunchArtifactStore,
                launchEnvironment: launchEnvironment,
                codexStatusTrackingSource: codexStatusTrackingSource,
                codexSkillsIntegration: codexSkillsIntegration,
                codexSupportsNoDaemon: codexSupportsNoDaemon,
                stagedSkillsIntegration: stagedSkillsIntegration,
                deliveredUserSkillsRootPath: deliveredUserSkillsRootPath,
                isCoordinator: isCoordinator
            )
        } catch {
            if agent == .antigravity { throw error }
            ToasttyLog.warning(
                "Launching agent without instrumentation after launch preparation failed",
                category: .automation,
                metadata: [
                    "agent": agent.rawValue,
                    "session_id": sessionID,
                    "error": error.localizedDescription,
                ]
            )
            if agent == .codex, codexSkillsIntegration != nil,
               let fallback = try? AgentLaunchInstrumentation.prepare(
                    agent: agent,
                    argv: argv,
                    cliExecutablePath: cliExecutablePath,
                    sessionID: sessionID,
                    workingDirectory: workingDirectory,
                    fileManager: fileManager,
                    launchEnvironment: launchEnvironment,
                    codexStatusTrackingSource: codexStatusTrackingSource,
                    codexSkillsIntegration: nil,
                    codexSupportsNoDaemon: codexSupportsNoDaemon
               ) {
                return PreparedAgentLaunchCommand(
                    argv: fallback.argv,
                    environment: fallback.environment,
                    artifacts: fallback.artifacts,
                    codexSkillsInjectionResult: .refused(
                        reason: "instrumentation_preparation_failed"
                    ),
                    allowsProgramStatusFallback: fallback.allowsProgramStatusFallback
                )
            }
            return PreparedAgentLaunchCommand(
                argv: agent == .codex && codexSupportsNoDaemon
                    ? AgentLaunchInstrumentation.insertingCodexNoDaemonFlag(into: argv)
                    : argv,
                environment: [:],
                artifacts: nil,
                codexSkillsInjectionResult: agent == .codex
                    ? .refused(reason: "instrumentation_preparation_failed")
                    : .notRequested,
                allowsProgramStatusFallback: true
            )
        }
    }

    private func reportMissingCodexSkillsIfNeeded(
        request: ManagedAgentLaunchRequest,
        target: ManagedLaunchTarget,
        decision: CodexManagedLaunchSkillsDecision?,
        effectiveConfiguration: CodexSkillsLaunchConfiguration?,
        injectionResult: CodexSkillsInjectionResult
    ) {
        guard request.agent == .codex, injectionResult != .injected else { return }

        let reasonCode: String
        let detail: String
        switch injectionResult {
        case .refused(let reason):
            reasonCode = reason
            detail = "Toastty could not safely add the managed Codex profile. Open Skills to inspect or repair delivery."
        case .notRequested where effectiveConfiguration == nil:
            if let status = decision?.status {
                reasonCode = "skills_\(status.availability.rawValue)"
                detail = status.detail
            } else {
                reasonCode = "configuration_unavailable"
                detail = "Toastty could not prepare its managed Codex profile. Open Skills to inspect or repair delivery."
            }
        case .notRequested:
            reasonCode = "injection_not_requested"
            detail = "Toastty prepared its Codex skills but could not add the managed profile to this launch."
        case .notApplicable, .injected:
            return
        }

        ToasttyLog.warning(
            "Managed Codex launch is proceeding without Toastty skills",
            category: .automation,
            metadata: [
                "reason": reasonCode,
                "panel_id": target.panelID.uuidString,
                "window_id": target.windowID.uuidString,
                "status": decision?.status?.availability.rawValue ?? "unavailable",
            ]
        )
        NotificationCenter.default.post(
            name: .toasttyManagedAgentSkillsUnavailable,
            object: ManagedAgentSkillsUnavailableNotice(
                windowID: target.windowID,
                agent: .codex,
                reasonCode: reasonCode,
                detail: detail
            )
        )
    }

    /// The banner Codex shows for a launch without its skills, for Claude.
    /// The prepared launch tells the agent where its skills are exactly when
    /// it gives them (`ManagedAgentLaunchPlan.lacksShippedSkills`).
    private func reportMissingClaudeSkillsIfNeeded(
        request: ManagedAgentLaunchRequest,
        target: ManagedLaunchTarget,
        stagedSkillsConfiguration: ClaudeSkillsLaunchConfiguration?,
        preparedLaunch: PreparedAgentLaunchCommand
    ) {
        guard request.agent == .claude,
              preparedLaunch.environment[ToasttyLaunchContextEnvironment.skillsRootKey] == nil else { return }
        let reasonCode: String
        let detail: String
        if stagedSkillsConfiguration == nil {
            // Staging failed, or, for a launch that only reuses a staged
            // plugin, such as one through the command shim, none is staged.
            reasonCode = "plugin_unavailable"
            detail = "Toastty's skills plugin for Claude was not ready for this launch. Open Skills to see its state, or check the Toastty log."
        } else {
            reasonCode = "command_not_supported"
            detail = "This Claude profile runs a command that Toastty does not add its skills plugin to, such as a wrapper script."
        }
        ToasttyLog.warning(
            "Managed Claude launch is proceeding without Toastty skills",
            category: .automation,
            metadata: [
                "reason": reasonCode,
                "panel_id": target.panelID.uuidString,
                "window_id": target.windowID.uuidString,
            ]
        )
        NotificationCenter.default.post(
            name: .toasttyManagedAgentSkillsUnavailable,
            object: ManagedAgentSkillsUnavailableNotice(
                windowID: target.windowID,
                agent: .claude,
                reasonCode: reasonCode,
                detail: detail
            )
        )
    }

    private func statusTrackingSource(for agent: AgentKind) -> CodexStatusTrackingSource {
        guard agent == .codex else {
            return .hooks
        }
        return codexStatusTrackingSourceProvider()
    }

    private func resolvedParentSessionID(
        for request: ManagedAgentLaunchRequest,
        panelID: UUID,
        sessionRuntimeStore: SessionRuntimeStore,
        at now: Date
    ) -> String? {
        if let parentSessionID = request.parentSessionID {
            sessionRuntimeStore.discardPendingPanelParentSessionID(forPanelID: panelID)
            return parentSessionID
        }
        return sessionRuntimeStore.consumePendingPanelParentSessionID(
            forPanelID: panelID,
            at: now
        )
    }

    /// A remote conversation follows an explicit native resume, not the panel
    /// itself. Starting any other managed command in a reused terminal must
    /// discard both pieces of persisted continuation state before the new
    /// runtime becomes visible to observers.
    ///
    /// The resume is proven by the panel's saved resume record, or by the
    /// caller (`ManagedAgentLaunchRequest.continuesPanelConversation`) for a
    /// launch whose last session ended in this app run: that end cleared
    /// the record, and the conversation's identity must outlive it.
    private func prepareRemoteConversationForLaunch(
        _ request: ManagedAgentLaunchRequest,
        panelID: UUID,
        launchStart: Date
    ) {
        guard let store,
              case .terminal(let terminalState)? = store.state
                .workspaceSelection(containingPanelID: panelID)?
                .workspace
                .panelState(for: panelID) else {
            return
        }

        let continuesCurrentConversation = terminalState.resumeRecord.map {
            ManagedAgentResumeResolver.continuesConversation(agent: request.agent, argv: request.argv, of: $0)
        } ?? false
        guard continuesCurrentConversation == false else { return }
        // A record of another conversation, if the panel has one, is still
        // an older claim and goes below; the identity stays.
        let callerContinuesConversation = request.continuesPanelConversation
            && ManagedAgentResumeResolver.continuesConversation(agent: request.agent, argv: request.argv, of: nil)

        // Native-session discovery may publish the new launch's claim before
        // startSession registers it. Keep that current claim while discarding
        // an older panel-scoped continuation left by the previous process.
        if (terminalState.resumeRecord?.capturedAt ?? .distantPast) < launchStart {
            _ = store.send(.updateTerminalPanelResumeRecord(panelID: panelID, resumeRecord: nil))
        }
        guard callerContinuesConversation == false else { return }
        _ = store.send(.updateTerminalPanelRemoteConversationID(panelID: panelID, remoteConversationID: nil))
    }

    private func logCodexStatusTrackingSourceIfNeeded(
        agent: AgentKind,
        source: CodexStatusTrackingSource,
        sessionID: String,
        panelID: UUID,
        windowID: UUID,
        workspaceID: UUID
    ) {
        guard agent == .codex else {
            return
        }

        ToasttyLog.info(
            "Selected Codex status tracking source",
            category: .terminal,
            metadata: [
                "session_id": sessionID,
                "panel_id": panelID.uuidString,
                "window_id": windowID.uuidString,
                "workspace_id": workspaceID.uuidString,
                "source": source.code,
                "fallback_reason": source.fallbackReason ?? "none",
            ]
        )
    }

    private func registerManagedArtifacts(
        _ preparedArtifacts: PreparedAgentLaunchArtifacts?,
        sessionID: String,
        codexStatusTrackingSource: CodexStatusTrackingSource
    ) {
        guard let preparedArtifacts else { return }

        let watcher: CodexSessionLogWatcher?
        if let logURL = preparedArtifacts.codexSessionLogURL {
            watcher = makeCodexSessionLogWatcher(
                sessionID: sessionID,
                logURL: logURL,
                codexStatusTrackingSource: codexStatusTrackingSource
            )
        } else {
            watcher = nil
        }

        let managedArtifacts = ManagedLaunchArtifacts(
            directory: preparedArtifacts.directory,
            codexSessionLogWatcher: watcher,
            cleanupPolicy: preparedArtifacts.cleanupPolicy
        )
        watcher?.start()
        managedArtifactsBySessionID[sessionID] = managedArtifacts
        synchronizeCodexRolloutWatcherForActiveSession(sessionID: sessionID)
    }

    private func makeCodexSessionLogWatcher(
        sessionID: String,
        logURL: URL,
        codexStatusTrackingSource: CodexStatusTrackingSource
    ) -> CodexSessionLogWatcher {
        // Hooks do not supply every launch identity and input-context observation.
        // Keep the launch log for those facts and for sessions using log fallback.
        CodexSessionLogWatcher(
            logURL: logURL,
            cursorState: codexSessionLogCursorState(
                sessionID: sessionID,
                stream: .launchLog,
                logURL: logURL
            )
        ) { [weak self] event in
            guard let self else { return }
            if event.kind == .sessionConfigured {
                await self.handleCodexSessionConfiguredEvent(event, sessionID: sessionID)
                return
            }
            await self.handleCodexSessionStatusEvent(
                event,
                sessionID: sessionID,
                codexStatusTrackingSource: codexStatusTrackingSource
            )
        }
    }

    private func handleCodexSessionConfiguredEvent(
        _ event: CodexSessionLogEvent,
        sessionID: String
    ) async {
        guard let store,
              let sessionRuntimeStore,
              let nativeSessionID = event.nativeSessionID,
              let activeSession = sessionRuntimeStore.sessionRegistry.activeSession(sessionID: sessionID),
              let cwd = normalizedNonEmpty(activeSession.cwd) else {
            return
        }
        sessionRuntimeStore.recordCodexRootTurnInput(
            sessionID: sessionID,
            fingerprint: nil,
            threadID: nativeSessionID
        )

        guard let record = await codexResumeResolver.resumeRecord(
            threadID: nativeSessionID,
            rolloutPath: event.nativeSessionFilePath,
            expectedCWD: cwd,
            capturedAt: nowProvider()
        ) else {
            ToasttyLog.debug(
                "Codex session_configured event did not match a resumable native session",
                category: .terminal,
                metadata: [
                    "session_id": sessionID,
                    "native_session_id": nativeSessionID,
                    "native_session_file": event.nativeSessionFilePath ?? "none",
                ]
            )
            return
        }
        guard let currentActiveSession = sessionRuntimeStore.sessionRegistry.activeSession(sessionID: sessionID),
              normalizedNonEmpty(currentActiveSession.cwd) == cwd else {
            return
        }

        var scopedRecord = record
        scopedRecord.scopedWorkspaceIDs = currentActiveSession.scopedWorkspaceIDs
        guard shouldAcceptCodexSessionLogResumeRecord(
            scopedRecord,
            activeSession: currentActiveSession,
            sessionID: sessionID
        ) else {
            return
        }
        nativeSessionObserverRegistry.cancelObservation(sessionID: sessionID)
        let didUpdate = store.send(
            .updateTerminalPanelResumeRecord(panelID: currentActiveSession.panelID, resumeRecord: scopedRecord)
        )
        guard didUpdate else { return }
        ToasttyLog.info(
            "Captured Codex native resume record from session log",
            category: .terminal,
            metadata: [
                "session_id": sessionID,
                "panel_id": currentActiveSession.panelID.uuidString,
                "native_session_id": scopedRecord.nativeSessionID,
                "workspace_scope": workspaceScopeMetadata(currentActiveSession.scopedWorkspaceIDs),
            ]
        )
    }

    private func shouldAcceptCodexSessionLogResumeRecord(
        _ resumeRecord: ManagedAgentResumeRecord,
        activeSession: SessionRecord,
        sessionID: String
    ) -> Bool {
        guard let store,
              let sessionRuntimeStore,
              let ownerPanelID = store.state.panelIDOwningManagedAgentResumeRecord(
                agent: resumeRecord.agent,
                nativeSessionID: resumeRecord.nativeSessionID
              ),
              ownerPanelID != activeSession.panelID,
              let ownerSession = sessionRuntimeStore.sessionRegistry.activeSession(for: ownerPanelID),
              ownerSession.agent == resumeRecord.agent else {
            return true
        }

        ToasttyLog.info(
            "Refused Codex session log resume record because native session is owned by an active panel",
            category: .terminal,
            metadata: [
                "session_id": sessionID,
                "agent": resumeRecord.agent.rawValue,
                "panel_id": activeSession.panelID.uuidString,
                "owner_panel_id": ownerPanelID.uuidString,
                "owner_session_id": ownerSession.sessionID,
                "native_session_id": resumeRecord.nativeSessionID,
                "session_file_basename": (resumeRecord.sessionFilePath as NSString).lastPathComponent,
                "cwd": resumeRecord.cwd,
                "workspace_scope": workspaceScopeMetadata(activeSession.scopedWorkspaceIDs),
                "owner_workspace_scope": workspaceScopeMetadata(ownerSession.scopedWorkspaceIDs),
            ]
        )
        return false
    }

    private func workspaceScopeMetadata(_ scope: Set<UUID>?) -> String {
        guard let scope else { return "unrestricted" }
        if scope.isEmpty { return "own_workspace_only" }
        return scope
            .map(\.uuidString)
            .sorted()
            .joined(separator: ",")
    }

    private func handleCodexSessionStatusEvent(
        _ event: CodexSessionLogEvent,
        sessionID: String,
        codexStatusTrackingSource: CodexStatusTrackingSource
    ) {
        guard let sessionRuntimeStore else {
            return
        }

        switch event.kind {
        case .sessionConfigured:
            return
        case .backgroundActivityStarted:
            forwardCodexBackgroundActivityObservation(event, sessionID: sessionID)
            return
        case .backgroundActivityFinished:
            forwardCodexBackgroundActivityObservation(event, sessionID: sessionID)
            return
        case .turnContextUpdated:
            // The launch recorder captures outbound override intent, not the
            // effective turn context. Hook-tracked sessions get that state
            // from the canonical rollout watcher below.
            guard codexStatusTrackingSource != .hooks else {
                return
            }
            sessionRuntimeStore.recordCodexOverrideTurnContext(
                sessionID: sessionID,
                approvalPolicy: event.approvalPolicyField,
                approvalsReviewer: event.approvalsReviewerField
            )
            return
        case .turnStarted:
            if event.rootInputFingerprint != nil {
                rearmCodexNativeSessionObservationIfNeeded(sessionID: sessionID)
            }
            if event.hasRootTurnContext {
                let useLaunchApprovalContext = codexStatusTrackingSource != .hooks
                sessionRuntimeStore.recordCodexRootTurnInput(
                    sessionID: sessionID,
                    fingerprint: event.rootInputFingerprint,
                    threadID: event.rootThreadID,
                    turnID: event.rootTurnID,
                    approvalPolicyField: useLaunchApprovalContext
                        ? event.approvalPolicyField
                        : .unspecified,
                    approvalsReviewerField: useLaunchApprovalContext
                        ? event.approvalsReviewerField
                        : .unspecified
                )
            }
            _ = sessionRuntimeStore.handleCodexSessionLogRootProgressObservation(
                sessionID: sessionID,
                observation: .sessionLogWorking(detail: event.detail),
                at: nowProvider()
            )
            return
        case .historyUpdated:
            guard codexStatusTrackingSource != .hooks else {
                return
            }
            guard let panelID = sessionRuntimeStore
                .sessionRegistry
                .activeSession(sessionID: sessionID)?
                .panelID,
                  let visibleText = readVisibleText(panelID) else {
                return
            }
            _ = sessionRuntimeStore.refreshManagedSessionStatusFromVisibleTextIfNeeded(
                panelID: panelID,
                visibleText: visibleText,
                promptState: promptState(panelID),
                at: nowProvider()
            )
            return
        case .approvalNeeded:
            guard codexStatusTrackingSource != .hooks else {
                return
            }
            _ = sessionRuntimeStore.handleCodexSessionLogApproval(
                sessionID: sessionID,
                detail: event.detail,
                threadID: event.rootThreadID,
                turnID: event.rootTurnID,
                callID: event.callID,
                approvalID: event.approvalID,
                at: nowProvider()
            )
            return
        case .taskCompleted:
            guard codexStatusTrackingSource != .hooks else {
                return
            }
            _ = sessionRuntimeStore.handleCodexSessionLogCompletion(
                sessionID: sessionID,
                detail: event.detail,
                threadID: event.completionThreadID,
                turnID: event.completionTurnID,
                turnError: event.turnError,
                at: nowProvider()
            )
            return
        case .turnAborted:
            _ = sessionRuntimeStore.handleCodexSessionLogRootProgressObservation(
                sessionID: sessionID,
                observation: .sessionLogTurnAborted(detail: event.detail),
                at: nowProvider()
            )
            return
        }
    }

    private func rearmCodexNativeSessionObservationIfNeeded(sessionID: String) {
        guard let store,
              let sessionRuntimeStore,
              let activeSession = sessionRuntimeStore.sessionRegistry.activeSession(sessionID: sessionID),
              activeSession.agent == .codex,
              let cwd = normalizedNonEmpty(activeSession.cwd),
              case .terminal(let terminalState)? = store.state
                .workspaceSelection(containingPanelID: activeSession.panelID)?
                .workspace
                .panelState(for: activeSession.panelID),
              terminalState.resumeRecord == nil else {
            return
        }

        let observationStart = nowProvider()
        nativeSessionObserverRegistry.startObservationIfAbsent(
            ManagedAgentNativeSessionObservationContext(
                managedSessionID: sessionID,
                agent: .codex,
                panelID: activeSession.panelID,
                cwd: cwd,
                launchStart: observationStart
            )
        )
        ToasttyLog.debug(
            "Ensured Codex native session observation after first prompt",
            category: .terminal,
            metadata: [
                "session_id": sessionID,
                "panel_id": activeSession.panelID.uuidString,
                "cwd": cwd,
            ]
        )
    }

    private func forwardCodexBackgroundActivityObservation(
        _ event: CodexSessionLogEvent,
        sessionID: String
    ) {
        guard let sessionRuntimeStore,
              let activity = event.backgroundActivity else {
            return
        }

        let observation: CodexSubagentRolloutObservation
        switch event.kind {
        case .backgroundActivityStarted:
            observation = .started(activity)
        case .backgroundActivityFinished:
            observation = .finished(activity)
        default:
            return
        }
        _ = sessionRuntimeStore.handleCodexSubagentRolloutObservation(
            sessionID: sessionID,
            observation: observation,
            at: nowProvider()
        )
    }

    private func synchronizeCodexRolloutWatchers(with state: AppState) {
        guard let sessionRuntimeStore else {
            return
        }

        let activeSessions = sessionRuntimeStore.sessionRegistry.sessionsByID.values.compactMap { record in
            sessionRuntimeStore.sessionRegistry.activeSession(sessionID: record.sessionID)
        }
        let activeSessionIDs = Set(activeSessions.map(\.sessionID))
        for sessionID in Array(codexRolloutWatchersBySessionID.keys) where activeSessionIDs.contains(sessionID) == false {
            detachCodexRolloutWatcher(sessionID: sessionID)
        }
        for activeSession in activeSessions {
            synchronizeCodexRolloutWatcher(for: activeSession, state: state)
        }
    }

    private func synchronizeCodexRolloutWatcherForActiveSession(sessionID: String) {
        guard let store,
              let sessionRuntimeStore,
              let activeSession = sessionRuntimeStore.sessionRegistry.activeSession(sessionID: sessionID) else {
            return
        }
        synchronizeCodexRolloutWatcher(for: activeSession, state: store.state)
    }

    private func synchronizeCodexRolloutWatcher(
        for activeSession: SessionRecord,
        state: AppState
    ) {
        guard activeSession.agent == .codex else {
            detachCodexRolloutWatcher(sessionID: activeSession.sessionID)
            return
        }
        guard case .terminal(let terminalState)? = state
            .workspaceSelection(containingPanelID: activeSession.panelID)?
            .workspace
            .panelState(for: activeSession.panelID),
            let resumeRecord = terminalState.resumeRecord,
            resumeRecord.agent == .codex,
            resumeRecord.capturedAt >= activeSession.startedAt,
            let rolloutPath = normalizedNonEmpty(resumeRecord.sessionFilePath) else {
            detachCodexRolloutWatcher(sessionID: activeSession.sessionID)
            return
        }

        attachCodexRolloutWatcher(
            sessionID: activeSession.sessionID,
            logURL: URL(fileURLWithPath: rolloutPath)
        )
    }

    private func attachCodexRolloutWatcher(sessionID: String, logURL: URL) {
        let previousLogURL = codexRolloutWatchersBySessionID[sessionID]?.logURL
        desiredCodexRolloutLogURLsBySessionID[sessionID] = logURL
        if previousLogURL != nil,
           previousLogURL != logURL {
            // A replaced rollout claim means every subagent row sourced from the
            // old file is stale in fallback mode. Hook authority retains its
            // projected rows and correlation state across watcher replacement.
            _ = sessionRuntimeStore?.handleCodexSubagentRolloutObservation(
                sessionID: sessionID,
                observation: .streamReset,
                at: nowProvider()
            )
        }
        reconcileCodexRolloutWatcher(sessionID: sessionID)
        synchronizeCodexSubagentTerminalWatchersAfterRolloutClaimChange()
    }

    private func detachCodexRolloutWatcher(sessionID: String) {
        desiredCodexRolloutLogURLsBySessionID.removeValue(forKey: sessionID)
        reconcileCodexRolloutWatcher(sessionID: sessionID)
        synchronizeCodexSubagentTerminalWatchersAfterRolloutClaimChange()
    }

    /// Replacements are serialized so two watchers never parse or checkpoint
    /// the same managed-session stream concurrently. Requests received while a
    /// watcher is stopping are coalesced to the latest desired URL.
    private func reconcileCodexRolloutWatcher(sessionID: String) {
        guard codexRolloutWatcherTransitionsBySessionID[sessionID] == nil else {
            return
        }
        let desiredLogURL = desiredCodexRolloutLogURLsBySessionID[sessionID]
        guard let registration = codexRolloutWatchersBySessionID[sessionID] else {
            guard let desiredLogURL else {
                return
            }
            startCodexRolloutWatcher(sessionID: sessionID, logURL: desiredLogURL)
            return
        }
        guard registration.logURL != desiredLogURL else {
            return
        }

        let transitionID = UUID()
        let task = Task { @MainActor [weak self] in
            await registration.watcher.stop()
            guard let self else { return }
            if self.codexRolloutWatchersBySessionID[sessionID]?.id == registration.id {
                self.codexRolloutWatchersBySessionID.removeValue(forKey: sessionID)
            }
            guard self.codexRolloutWatcherTransitionsBySessionID[sessionID]?.id == transitionID else {
                return
            }
            self.codexRolloutWatcherTransitionsBySessionID.removeValue(forKey: sessionID)
            self.reconcileCodexRolloutWatcher(sessionID: sessionID)
        }
        codexRolloutWatcherTransitionsBySessionID[sessionID] = CodexRolloutWatcherTransition(
            id: transitionID,
            task: task
        )
    }

    private func startCodexRolloutWatcher(sessionID: String, logURL: URL) {
        let registrationID = UUID()
        let watcher = makeCodexRolloutSessionLogWatcher(
            sessionID: sessionID,
            logURL: logURL,
            registrationID: registrationID
        )
        codexRolloutWatchersBySessionID[sessionID] = CodexRolloutSessionLogWatcherRegistration(
            id: registrationID,
            logURL: logURL,
            watcher: watcher
        )
        watcher.start()
    }

    private func makeCodexRolloutSessionLogWatcher(
        sessionID: String,
        logURL: URL,
        registrationID: UUID
    ) -> CodexSessionLogWatcher {
        // Rollout files can be re-claimed across launches (workspace restore);
        // collab lifecycle entries older than this managed session belong to a
        // process that no longer exists.
        let multiAgentEventCutoff = sessionRuntimeStore?.sessionRegistry
            .activeSession(sessionID: sessionID)?
            .startedAt
        return CodexSessionLogWatcher(
            logURL: logURL,
            multiAgentEventCutoff: multiAgentEventCutoff,
            cursorState: codexSessionLogCursorState(
                sessionID: sessionID,
                stream: .canonicalRollout,
                logURL: logURL
            )
        ) { [weak self] event in
            await self?.handleCodexRolloutSessionLogEvent(
                event,
                sessionID: sessionID,
                logURL: logURL,
                registrationID: registrationID
            )
        }
    }

    private func handleCodexRolloutSessionLogEvent(
        _ event: CodexSessionLogEvent,
        sessionID: String,
        logURL: URL,
        registrationID: UUID
    ) {
        guard let registration = codexRolloutWatchersBySessionID[sessionID],
              registration.id == registrationID,
              registration.logURL == logURL,
              desiredCodexRolloutLogURLsBySessionID[sessionID] == logURL else {
            return
        }
        switch event.kind {
        case .turnStarted:
            // Canonical turn_context entries are effective, turn-scoped state.
            // Keep status/completion ownership with hooks; forward only the
            // approval fields needed to classify PermissionRequest events.
            if let turnID = normalizedNonEmpty(event.rootTurnID) {
                codexSessionLogCursorStatesByKey[
                    CodexSessionLogStreamKey(sessionID: sessionID, stream: .canonicalRollout)
                ]?.latestTurnID = turnID
            }
            sessionRuntimeStore?.recordCodexCanonicalTurnContext(
                sessionID: sessionID,
                turnID: event.rootTurnID,
                approvalPolicy: event.approvalPolicyField,
                approvalsReviewer: event.approvalsReviewerField
            )
        case .backgroundActivityStarted:
            forwardCodexBackgroundActivityObservation(event, sessionID: sessionID)
            if let activity = event.backgroundActivity {
                scheduleCodexSubagentProfileResolution(
                    activity: activity,
                    sessionID: sessionID,
                    parentRolloutURL: logURL
                )
            }
        case .backgroundActivityFinished:
            forwardCodexBackgroundActivityObservation(event, sessionID: sessionID)
            if let childThreadID = event.backgroundActivity?.hookActivityID {
                cancelCodexSubagentProfileResolution(
                    sessionID: sessionID,
                    childThreadID: childThreadID
                )
            }
        case .turnAborted:
            sessionRuntimeStore?.handleCodexRolloutTurnAbort(
                sessionID: sessionID,
                turnID: event.completionTurnID,
                at: nowProvider()
            )
        case .taskCompleted:
            // Without hooks, the rollout backs up `notify`, which a resumed
            // Codex session may never run.
            sessionRuntimeStore?.handleCodexRolloutTurnCompletion(
                sessionID: sessionID,
                turnID: event.completionTurnID,
                latestRolloutTurnID: codexSessionLogCursorStatesByKey[
                    CodexSessionLogStreamKey(sessionID: sessionID, stream: .canonicalRollout)
                ]?.latestTurnID,
                completedAt: event.occurredAt,
                detail: event.detail,
                turnError: event.turnError,
                at: nowProvider()
            )
            // Hooks report successful turns through `Stop`, but Codex fires no
            // hook when a turn fails, so the rollout is the only failure signal.
            guard let turnError = event.turnError else { return }
            sessionRuntimeStore?.handleCodexRolloutTurnFailure(
                sessionID: sessionID,
                turnID: event.completionTurnID,
                detail: turnError,
                at: nowProvider()
            )
        default:
            return
        }
    }

    private func scheduleCodexSubagentProfileResolution(
        activity: CodexSessionBackgroundActivity,
        sessionID: String,
        parentRolloutURL: URL
    ) {
        guard activity.kind == .subagent,
              let childThreadID = normalizedNonEmpty(activity.hookActivityID) else {
            return
        }
        let key = CodexSubagentProfileResolutionKey(
            sessionID: sessionID,
            childThreadID: childThreadID
        )
        codexSubagentProfileResolutionsByKey.removeValue(forKey: key)?.task.cancel()

        let registrationID = UUID()
        let resolver = codexSubagentProfileResolver
        let task = Task { @MainActor [weak self] in
            let profile = await resolver.resolveProfile(
                childThreadID: childThreadID,
                parentRolloutURL: parentRolloutURL
            )
            guard Task.isCancelled == false else { return }
            self?.finishCodexSubagentProfileResolution(
                key: key,
                registrationID: registrationID,
                rolloutActivityID: activity.activityID,
                profile: profile
            )
        }
        codexSubagentProfileResolutionsByKey[key] = CodexSubagentProfileResolutionRegistration(
            id: registrationID,
            task: task
        )
    }

    private func finishCodexSubagentProfileResolution(
        key: CodexSubagentProfileResolutionKey,
        registrationID: UUID,
        rolloutActivityID: String,
        profile: SessionAgentExecutionProfile?
    ) {
        guard codexSubagentProfileResolutionsByKey[key]?.id == registrationID else {
            return
        }
        codexSubagentProfileResolutionsByKey.removeValue(forKey: key)
        guard let profile else { return }
        _ = sessionRuntimeStore?.enrichCodexSubagentExecutionProfile(
            sessionID: key.sessionID,
            rolloutActivityID: rolloutActivityID,
            providerAgentID: key.childThreadID,
            profile: profile,
            at: nowProvider()
        )
    }

    private func cancelCodexSubagentProfileResolution(
        sessionID: String,
        childThreadID: String
    ) {
        guard let childThreadID = normalizedNonEmpty(childThreadID) else { return }
        let key = CodexSubagentProfileResolutionKey(
            sessionID: sessionID,
            childThreadID: childThreadID
        )
        codexSubagentProfileResolutionsByKey.removeValue(forKey: key)?.task.cancel()
    }

    private func synchronizeCodexSubagentTerminalWatchersAfterRolloutClaimChange() {
        guard let registry = sessionRuntimeStore?.sessionRegistry else { return }
        Task { @MainActor [weak self] in
            await self?.synchronizeCodexSubagentTerminalWatchers(with: registry)
        }
    }

    private func synchronizeCodexSubagentTerminalWatchers(
        with registry: SessionRegistry
    ) async {
        guard let sessionRuntimeStore else { return }

        var desiredByKey: [
            CodexSubagentTerminalWatcherKey: CodexSubagentTerminalWatcherSpecification
        ] = [:]
        for record in registry.sessionsByID.values where record.isActive && record.agent == .codex {
            guard sessionRuntimeStore.usesCodexHookSubagentAuthority(sessionID: record.sessionID),
                  Self.isQuietCodexRootStatus(record.status?.kind),
                  let parentRolloutURL = desiredCodexRolloutLogURLsBySessionID[record.sessionID] else {
                continue
            }
            for activity in record.backgroundActivitiesByID.values where activity.kind == .subagent {
                let key = CodexSubagentTerminalWatcherKey(
                    sessionID: record.sessionID,
                    childThreadID: activity.id
                )
                desiredByKey[key] = CodexSubagentTerminalWatcherSpecification(
                    parentRolloutURL: parentRolloutURL,
                    runStartedAt: activity.startedAt
                )
            }
        }

        let obsoleteKeys = codexSubagentTerminalWatchersByKey.keys.filter { key in
            guard let desired = desiredByKey[key],
                  let current = codexSubagentTerminalWatchersByKey[key] else {
                return true
            }
            return current.parentRolloutURL != desired.parentRolloutURL
                || current.runStartedAt != desired.runStartedAt
        }
        for key in obsoleteKeys {
            await stopCodexSubagentTerminalWatcher(for: key)
        }

        for (key, desired) in desiredByKey where codexSubagentTerminalWatchersByKey[key] == nil {
            startCodexSubagentTerminalWatcher(for: key, specification: desired)
        }
    }

    private func startCodexSubagentTerminalWatcher(
        for key: CodexSubagentTerminalWatcherKey,
        specification: CodexSubagentTerminalWatcherSpecification
    ) {
        let registrationID = UUID()
        let resolver = codexSubagentProfileResolver
        let resolutionTask = Task { @MainActor [weak self] in
            let childRolloutURL = await resolver.resolveRolloutURL(
                childThreadID: key.childThreadID,
                parentRolloutURL: specification.parentRolloutURL
            )
            guard Task.isCancelled == false else { return }
            self?.finishCodexSubagentTerminalWatcherResolution(
                key: key,
                registrationID: registrationID,
                childRolloutURL: childRolloutURL
            )
        }
        codexSubagentTerminalWatchersByKey[key] = CodexSubagentTerminalWatcherRegistration(
            id: registrationID,
            parentRolloutURL: specification.parentRolloutURL,
            runStartedAt: specification.runStartedAt,
            resolutionTask: resolutionTask,
            childRolloutURL: nil,
            watcher: nil
        )
    }

    private func finishCodexSubagentTerminalWatcherResolution(
        key: CodexSubagentTerminalWatcherKey,
        registrationID: UUID,
        childRolloutURL: URL?
    ) {
        guard var registration = codexSubagentTerminalWatchersByKey[key],
              registration.id == registrationID else {
            return
        }
        registration.resolutionTask = nil
        guard let childRolloutURL else {
            codexSubagentTerminalWatchersByKey[key] = registration
            return
        }

        let watcher = CodexSessionLogWatcher(
            logURL: childRolloutURL,
            parsingMode: .topLevelTerminalEventsOnly
        ) { [weak self] event in
            await self?.handleCodexSubagentTerminalEvent(
                event,
                key: key,
                registrationID: registrationID,
                childRolloutURL: childRolloutURL
            )
        }
        registration.childRolloutURL = childRolloutURL
        registration.watcher = watcher
        codexSubagentTerminalWatchersByKey[key] = registration
        watcher.start()
    }

    private func handleCodexSubagentTerminalEvent(
        _ event: CodexSessionLogEvent,
        key: CodexSubagentTerminalWatcherKey,
        registrationID: UUID,
        childRolloutURL: URL
    ) {
        guard event.kind == .taskCompleted || event.kind == .turnAborted,
              let occurredAt = event.occurredAt,
              let registration = codexSubagentTerminalWatchersByKey[key],
              registration.id == registrationID,
              registration.childRolloutURL == childRolloutURL,
              occurredAt >= registration.runStartedAt,
              let sessionRuntimeStore,
              sessionRuntimeStore.usesCodexHookSubagentAuthority(sessionID: key.sessionID),
              let record = sessionRuntimeStore.sessionRegistry.activeSession(sessionID: key.sessionID),
              Self.isQuietCodexRootStatus(record.status?.kind),
              record.backgroundActivitiesByID[key.childThreadID]?.startedAt == registration.runStartedAt,
              desiredCodexRolloutLogURLsBySessionID[key.sessionID] == registration.parentRolloutURL else {
            return
        }

        _ = sessionRuntimeStore.handleCodexSubagentRolloutObservation(
            sessionID: key.sessionID,
            observation: .finished(CodexSessionBackgroundActivity(
                activityID: key.childThreadID,
                hookActivityID: key.childThreadID,
                kind: .subagent,
                turnTransition: .deactivated
            )),
            at: nowProvider()
        )
    }

    private func stopCodexSubagentTerminalWatcher(
        for key: CodexSubagentTerminalWatcherKey
    ) async {
        guard let registration = codexSubagentTerminalWatchersByKey.removeValue(forKey: key) else {
            return
        }
        registration.resolutionTask?.cancel()
        if let resolutionTask = registration.resolutionTask {
            await resolutionTask.value
        }
        await registration.watcher?.stop()
    }

    private static func isQuietCodexRootStatus(_ kind: SessionStatusKind?) -> Bool {
        kind == .idle || kind == .ready
    }

    private func cleanupManagedArtifacts(forInactiveSessionsIn registry: SessionRegistry) async {
        let trackedSessionIDs = Set(managedArtifactsBySessionID.keys)
            .union(codexRolloutWatchersBySessionID.keys)
            .union(desiredCodexRolloutLogURLsBySessionID.keys)
            .union(codexRolloutWatcherTransitionsBySessionID.keys)
            .union(codexSubagentProfileResolutionsByKey.keys.map(\.sessionID))
            .union(codexSubagentTerminalWatchersByKey.keys.map(\.sessionID))
        let inactiveSessionIDs = trackedSessionIDs.filter { sessionID in
            registry.activeSession(sessionID: sessionID) == nil
        }
        for sessionID in inactiveSessionIDs {
            guard sessionRuntimeStore?.sessionRegistry.activeSession(sessionID: sessionID) == nil else {
                continue
            }
            nativeSessionObserverRegistry.cancelObservation(sessionID: sessionID)
            await cleanupManagedArtifacts(for: sessionID)
            await cleanupCodexRolloutWatcher(for: sessionID)
            removeCodexSessionLogCursorStates(for: sessionID)
        }
        let activeSessionIDs = Set(registry.sessionsByID.values.filter(\.isActive).map(\.sessionID))
        if activeSessionIDs != lastSweptActiveSessionIDs {
            lastSweptActiveSessionIDs = activeSessionIDs
            managedAgentLaunchArtifactStore?.sweep(activeSessionIDs: activeSessionIDs)
        }
    }

    private func cleanupManagedArtifacts(for sessionID: String, abandoned: Bool = false) async {
        guard let managedArtifacts = managedArtifactsBySessionID.removeValue(forKey: sessionID) else {
            return
        }
        await cleanup(managedArtifacts, abandoned: abandoned)
    }

    private func cleanupCodexRolloutWatcher(for sessionID: String) async {
        let terminalWatcherKeys = codexSubagentTerminalWatchersByKey.keys.filter {
            $0.sessionID == sessionID
        }
        for key in terminalWatcherKeys {
            await stopCodexSubagentTerminalWatcher(for: key)
        }
        let profileResolutionKeys = codexSubagentProfileResolutionsByKey.keys.filter {
            $0.sessionID == sessionID
        }
        let profileResolutionTasks = profileResolutionKeys.compactMap { key -> Task<Void, Never>? in
            let registration = codexSubagentProfileResolutionsByKey.removeValue(forKey: key)
            registration?.task.cancel()
            return registration?.task
        }
        for task in profileResolutionTasks {
            await task.value
        }
        desiredCodexRolloutLogURLsBySessionID.removeValue(forKey: sessionID)
        if let transition = codexRolloutWatcherTransitionsBySessionID[sessionID] {
            await transition.task.value
        }
        if let registration = codexRolloutWatchersBySessionID.removeValue(forKey: sessionID) {
            await registration.watcher.stop()
        }
        codexRolloutWatcherTransitionsBySessionID.removeValue(forKey: sessionID)
    }

    private func cleanup(_ managedArtifacts: ManagedLaunchArtifacts, abandoned: Bool) async {
        await managedArtifacts.codexSessionLogWatcher?.stop()
        if abandoned {
            if let managedAgentLaunchArtifactStore {
                managedAgentLaunchArtifactStore.removeAbandoned(managedArtifacts.directory)
            } else {
                try? fileManager.removeItem(at: managedArtifacts.directory.directoryURL)
            }
            return
        }
        // Process-lifetime helpers can outlive Toastty's session bookkeeping.
        // Their store removes them only after owner liveness is proven false.
        guard managedArtifacts.cleanupPolicy == .deleteImmediately else {
            return
        }
        try? fileManager.removeItem(at: managedArtifacts.directory.directoryURL)
    }

    private func codexSessionLogCursorState(
        sessionID: String,
        stream: CodexSessionLogStream,
        logURL: URL
    ) -> CodexSessionLogCursorState {
        let key = CodexSessionLogStreamKey(
            sessionID: sessionID,
            stream: stream
        )
        let standardizedPath = logURL.standardizedFileURL.path
        if let registration = codexSessionLogCursorStatesByKey[key],
           registration.standardizedPath == standardizedPath {
            return registration.cursorState
        }
        let cursorState = CodexSessionLogCursorState()
        codexSessionLogCursorStatesByKey[key] = CodexSessionLogCursorStateRegistration(
            standardizedPath: standardizedPath,
            cursorState: cursorState
        )
        return cursorState
    }

    private func removeCodexSessionLogCursorStates(for sessionID: String) {
        codexSessionLogCursorStatesByKey = codexSessionLogCursorStatesByKey.filter { key, _ in
            key.sessionID != sessionID
        }
    }

    private static func locatePanel(
        _ panelID: UUID,
        in state: AppState
    ) -> (windowID: UUID, workspaceID: UUID)? {
        for window in state.windows {
            for workspaceID in window.workspaceIDs {
                guard let workspace = state.workspacesByID[workspaceID] else { continue }
                if workspace.panelState(for: panelID) != nil {
                    return (window.id, workspaceID)
                }
            }
        }
        return nil
    }

    static func defaultCodexStatusTrackingSource() -> CodexStatusTrackingSource {
        do {
            let status = try CodexStatusHookInstaller().installationStatus()
            guard status.supportsStatusForwarding else {
                return .sessionLogFallback(reason: "hooks_\(status.state.rawValue)")
            }
            return .hooks
        } catch {
            return .sessionLogFallback(reason: "hook_status_unavailable")
        }
    }

    var codexRolloutWatcherPathsForTesting: [String: String] {
        codexRolloutWatchersBySessionID.mapValues { registration in
            registration.logURL.path
        }
    }

    var codexSessionLogCursorStateCountForTesting: Int {
        codexSessionLogCursorStatesByKey.count
    }

    var codexRolloutWatcherTransitionCountForTesting: Int {
        codexRolloutWatcherTransitionsBySessionID.count
    }

    var codexSubagentTerminalWatcherCountForTesting: Int {
        codexSubagentTerminalWatchersByKey.count
    }

    var codexSubagentTerminalWatcherPathsForTesting: [String: String] {
        Dictionary(uniqueKeysWithValues: codexSubagentTerminalWatchersByKey.compactMap { key, registration in
            guard let path = registration.childRolloutURL?.path else { return nil }
            return ("\(key.sessionID):\(key.childThreadID)", path)
        })
    }
}

private struct ManagedLaunchTarget {
    let windowID: UUID
    let workspaceID: UUID
    let panelID: UUID
    let cwd: String?
}

private struct ManagedLaunchArtifacts {
    let directory: ManagedAgentLaunchArtifactDirectory
    let codexSessionLogWatcher: CodexSessionLogWatcher?
    let cleanupPolicy: LaunchArtifactsCleanupPolicy
}

private struct CodexRolloutSessionLogWatcherRegistration {
    let id: UUID
    let logURL: URL
    let watcher: CodexSessionLogWatcher
}

private struct CodexRolloutWatcherTransition {
    let id: UUID
    let task: Task<Void, Never>
}

private struct CodexSubagentProfileResolutionKey: Hashable {
    let sessionID: String
    let childThreadID: String
}

private struct CodexSubagentProfileResolutionRegistration {
    let id: UUID
    let task: Task<Void, Never>
}

private struct CodexSubagentTerminalWatcherKey: Hashable {
    let sessionID: String
    let childThreadID: String
}

private struct CodexSubagentTerminalWatcherSpecification {
    let parentRolloutURL: URL
    let runStartedAt: Date
}

private struct CodexSubagentTerminalWatcherRegistration {
    let id: UUID
    let parentRolloutURL: URL
    let runStartedAt: Date
    var resolutionTask: Task<Void, Never>?
    var childRolloutURL: URL?
    var watcher: CodexSessionLogWatcher?
}

private enum CodexSessionLogStream: Hashable {
    case launchLog
    case canonicalRollout
}

private struct CodexSessionLogStreamKey: Hashable {
    let sessionID: String
    let stream: CodexSessionLogStream
}

private struct CodexSessionLogCursorStateRegistration {
    let standardizedPath: String
    let cursorState: CodexSessionLogCursorState
    /// The turn of the newest `turn_context` read from a rollout. It lives
    /// with the cursor: a reattached watcher does not read that line again.
    var latestTurnID: String?
}

/// First resume wins: lets the snapshot build race a timeout without ever
/// resuming the continuation twice.
private final class OneShotSnapshotContinuation: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<UserSkillSnapshotResolution, Never>?

    init(_ continuation: CheckedContinuation<UserSkillSnapshotResolution, Never>) {
        self.continuation = continuation
    }

    /// Returns true when this call performed the resume.
    func resume(returning value: UserSkillSnapshotResolution) -> Bool {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: value)
        return pending != nil
    }
}

private func normalizedNonEmpty(_ value: String?) -> String? {
    guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
          trimmed.isEmpty == false else {
        return nil
    }
    return trimmed
}

extension ManagedAgentLaunchPlan {
    /// Toastty knows that this launch does not give the agent its shipped
    /// skills. Every launch that gives them tells the agent where they are
    /// in `TOASTTY_SKILLS_ROOT`, a key that a caller's environment cannot
    /// set. Grok's own wrapper sets it, and Grok loads the skills only once
    /// the user trusts the folder, so a Grok launch is not known either way.
    var lacksShippedSkills: Bool {
        agent != .grok && environment[ToasttyLaunchContextEnvironment.skillsRootKey] == nil
    }

    /// The plan with the last argument equal to `argument` replaced, such
    /// as a first message that has to say more. Unchanged when argv has no
    /// such argument.
    func replacingLastArgument(_ argument: String, with replacement: String) -> ManagedAgentLaunchPlan {
        let prefix = agent == .antigravity ? AntigravityLaunchInstrumentation.promptOptionPrefix : ""
        guard let index = argv.lastIndex(of: prefix + argument) else { return self }
        var argv = argv
        argv[index] = prefix + replacement
        return ManagedAgentLaunchPlan(
            sessionID: sessionID,
            agent: agent,
            panelID: panelID,
            windowID: windowID,
            workspaceID: workspaceID,
            cwd: cwd,
            repoRoot: repoRoot,
            argv: argv,
            environment: environment
        )
    }
}
