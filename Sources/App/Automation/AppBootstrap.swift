import CoreState
import Foundation

struct AppBootstrapResult {
    let state: AppState
    let restoredTerminalPanelIDs: Set<UUID>
    let restoredBackgroundAgentCount: Int
    let automationConfig: AutomationConfig?
    let automationLifecycle: AutomationLifecycle?
    let disableAnimations: Bool
    let layoutPersistenceContext: WorkspaceLayoutPersistenceContext?
    let layoutProfileIDsRepresentedByState: Set<String>
}

enum AppBootstrap {
    static func make(
        processInfo: ProcessInfo = .processInfo,
        defaultTerminalProfileID: String? = nil,
        createAgentProfilesTemplate: Bool = true
    ) -> AppBootstrapResult {
        ToasttyLog.info(
            "Bootstrapping app",
            category: .bootstrap,
            metadata: ToasttyLog.configurationSummary()
        )
        guard let automationConfig = AutomationConfig.parse(
            arguments: processInfo.arguments,
            environment: processInfo.environment
        ) else {
            if createAgentProfilesTemplate {
                ensureAgentProfilesTemplateExists()
            }
            let layoutPersistenceContext = WorkspaceLayoutPersistenceContext.resolve(processInfo: processInfo)
            var state: AppState
            let restoredTerminalPanelIDs: Set<UUID>
            var restoredBackgroundAgentCount = 0
            let layoutProfileIDsRepresentedByState: Set<String>
            if let restored = layoutPersistenceContext.loadState() {
                state = restored.state
                state.defaultTerminalProfileID = AppState.normalizedTerminalProfileID(defaultTerminalProfileID)
                restoredTerminalPanelIDs = state.allTerminalPanelIDs
                layoutProfileIDsRepresentedByState = [
                    layoutPersistenceContext.profileID,
                    restored.resolvedProfileID,
                ]
                let restoredStateLayout = WorkspaceLayoutSnapshot(state: state)
                var restoreMetadata = [
                    "requested_profile_id": layoutPersistenceContext.profileID,
                    "resolved_profile_id": restored.resolvedProfileID,
                    "path": layoutPersistenceContext.fileURL.path,
                    "profile_updated_at_ms": String(
                        Int64((restored.profileSummary.updatedAt.timeIntervalSince1970 * 1000).rounded())
                    ),
                    "profile_window_count": String(restored.profileSummary.windowCount),
                    "profile_workspace_count": String(restored.profileSummary.workspaceCount),
                    "profile_tab_count": String(restored.profileSummary.tabCount),
                    "profile_panel_count": String(restored.profileSummary.panelCount),
                    "profile_fingerprint": restored.profileSummary.fingerprint ?? "unavailable",
                    "persisted_managed_agent_resume_record_count": String(restored.layout.managedAgentResumeRecordCount),
                    "persisted_managed_agent_resume_records": restored.layout.managedAgentResumeRecordSummary(),
                    "restored_managed_agent_resume_record_count": String(restoredStateLayout.managedAgentResumeRecordCount),
                    "restored_managed_agent_resume_records": restoredStateLayout.managedAgentResumeRecordSummary(),
                ]
                if let launchProfileResolution = layoutPersistenceContext.launchProfileResolution {
                    restoreMetadata.merge(launchProfileResolution.logMetadata()) { current, _ in current }
                }
                ToasttyLog.info(
                    "Restored workspace layout state",
                    category: .bootstrap,
                    metadata: restoreMetadata
                )
                let selectedPanelID = state.selectedWorkspaceSelection()?.workspace.focusedPanelID
                let coordinatorPanelID = state.coordinator?.panelID
                for entry in restoredStateLayout.managedAgentResumeRecordLogEntries {
                    if entry.panelID != selectedPanelID && entry.panelID != coordinatorPanelID {
                        restoredBackgroundAgentCount += 1
                    }
                    var metadata = entry.metadata
                    metadata["requested_profile_id"] = layoutPersistenceContext.profileID
                    metadata["resolved_profile_id"] = restored.resolvedProfileID
                    metadata["path"] = layoutPersistenceContext.fileURL.path
                    metadata["restore_candidate"] = "true"
                    ToasttyLog.info(
                        "Loaded managed agent resume record from restored workspace layout",
                        category: .bootstrap,
                        metadata: metadata
                    )
                }
            } else {
                state = .bootstrap(defaultTerminalProfileID: defaultTerminalProfileID)
                restoredTerminalPanelIDs = []
                layoutProfileIDsRepresentedByState = [layoutPersistenceContext.profileID]
                var launchMetadata = [
                    "profile_id": layoutPersistenceContext.profileID,
                    "path": layoutPersistenceContext.fileURL.path,
                ]
                if let launchProfileResolution = layoutPersistenceContext.launchProfileResolution {
                    launchMetadata.merge(launchProfileResolution.logMetadata()) { current, _ in current }
                }
                ToasttyLog.info(
                    "Launching without persisted layout state",
                    category: .bootstrap,
                    metadata: launchMetadata
                )
            }
            return AppBootstrapResult(
                state: state,
                restoredTerminalPanelIDs: restoredTerminalPanelIDs,
                restoredBackgroundAgentCount: restoredBackgroundAgentCount,
                automationConfig: nil,
                automationLifecycle: nil,
                disableAnimations: false,
                layoutPersistenceContext: layoutPersistenceContext,
                layoutProfileIDsRepresentedByState: layoutProfileIDsRepresentedByState
            )
        }

        let state: AppState
        var startupError: String?

        if let fixtureName = automationConfig.fixtureName {
            do {
                state = try AutomationFixtureLoader.loadRequired(named: fixtureName)
                ToasttyLog.info(
                    "Loaded automation fixture",
                    category: .bootstrap,
                    metadata: ["fixture": fixtureName]
                )
            } catch {
                state = .bootstrap()
                startupError = "Unknown automation fixture: \(fixtureName)"
                if let stderrMessage = "toastty automation error: \(startupError ?? "unknown")\n".data(using: .utf8) {
                    FileHandle.standardError.write(stderrMessage)
                }
                ToasttyLog.error(
                    "Failed loading automation fixture",
                    category: .bootstrap,
                    metadata: [
                        "fixture": fixtureName,
                        "error": startupError ?? "unknown",
                    ]
                )
            }
        } else {
            state = .bootstrap()
        }

        ToasttyLog.info(
            "Launching with automation",
            category: .bootstrap,
            metadata: [
                "disable_animations": automationConfig.disableAnimations ? "true" : "false",
                "fixture": automationConfig.fixtureName ?? "",
            ]
        )
        return AppBootstrapResult(
            state: state,
            restoredTerminalPanelIDs: [],
            restoredBackgroundAgentCount: 0,
            automationConfig: automationConfig,
            automationLifecycle: AutomationLifecycle(config: automationConfig, startupError: startupError),
            disableAnimations: automationConfig.disableAnimations,
            // Automation runs must be deterministic and fixture-driven, so we
            // intentionally bypass user layout persistence in this mode.
            layoutPersistenceContext: nil,
            layoutProfileIDsRepresentedByState: []
        )
    }

    private static func ensureAgentProfilesTemplateExists() {
        do {
            try AgentProfilesFile.ensureTemplateExists()
        } catch {
            ToasttyLog.warning(
                "Failed to ensure agent profiles template exists",
                category: .bootstrap,
                metadata: [
                    "path": AgentProfilesFile.fileURL().path,
                    "error": error.localizedDescription,
                ]
            )
        }
    }
}
