import AppKit
import CoreState
import RemoteProtocol
import SwiftUI

struct ToasttyMenuActionError: LocalizedError, Equatable, Sendable {
    let message: String

    var errorDescription: String? {
        message
    }
}

enum KeyboardShortcutsReferenceLocator {
    private static let fileName = "keyboard-shortcuts"
    private static let fileExtension = "md"

    static func bundledReferenceURL(bundle: Bundle = .main) -> URL? {
        bundle.url(forResource: fileName, withExtension: fileExtension)
    }

    static func referenceURL(
        worktreeRootURL: URL?,
        bundledReferenceURL: URL?,
        fileManager: FileManager = .default
    ) -> URL? {
        if let worktreeRootURL {
            let localReferenceURL = worktreeRootURL
                .appending(path: "docs", directoryHint: .isDirectory)
                .appending(path: "\(fileName).\(fileExtension)", directoryHint: .notDirectory)
            if fileManager.fileExists(atPath: localReferenceURL.path) {
                return localReferenceURL
            }
        }

        return bundledReferenceURL
    }

    static func openReferenceResult(
        runtimePaths: ToasttyRuntimePaths = .resolve(),
        fileManager: FileManager = .default,
        bundledReferenceURL: URL? = bundledReferenceURL(),
        openURL: (URL) -> Bool
    ) -> Result<Void, ToasttyMenuActionError> {
        guard let referenceURL = referenceURL(
            worktreeRootURL: runtimePaths.worktreeRootURL,
            bundledReferenceURL: bundledReferenceURL,
            fileManager: fileManager
        ) else {
            return .failure(
                ToasttyMenuActionError(
                    message: "Toastty couldn't find the keyboard shortcuts reference."
                )
            )
        }

        guard openURL(referenceURL) else {
            return .failure(
                ToasttyMenuActionError(
                    message: "Toastty couldn't open the keyboard shortcuts reference."
                )
            )
        }
        return .success(())
    }
}

typealias ManagedLocalDocumentOpener = @MainActor (URL, LocalDocumentFormat) -> Bool

enum AppKitDefaultPreferences {
    static let initialToolTipDelayKey = "NSInitialToolTipDelay"
    static let initialToolTipDelayMilliseconds = 250
    static let applePersistenceIgnoreStateKey = "ApplePersistenceIgnoreState"
    static let quitAlwaysKeepsWindowsKey = "NSQuitAlwaysKeepsWindows"

    static func apply(to defaults: UserDefaults, standardDefaults: UserDefaults = .standard) {
        registerToolTipTiming(in: defaults)
        if defaults !== standardDefaults {
            registerToolTipTiming(in: standardDefaults)
        }

        defaults.set(true, forKey: applePersistenceIgnoreStateKey)
        defaults.set(false, forKey: quitAlwaysKeepsWindowsKey)
    }

    static func registerToolTipTiming(in defaults: UserDefaults) {
        defaults.register(defaults: [
            initialToolTipDelayKey: initialToolTipDelayMilliseconds,
        ])
    }
}

@MainActor
private func openManagedLocalDocumentInToastty(
    store: AppStore,
    fileURL: URL,
    format: LocalDocumentFormat,
    preferredWindowID: UUID?
) -> Bool {
    let normalizedFilePath = fileURL.standardizedFileURL.resolvingSymlinksInPath().path
    guard normalizedFilePath.isEmpty == false else {
        return false
    }

    return store.createLocalDocumentPanelFromCommand(
        preferredWindowID: preferredWindowID,
        request: LocalDocumentPanelCreateRequest(
            filePath: normalizedFilePath,
            placementOverride: store.localDocumentRoutingPreferences.openingPlacement.webPanelPlacement,
            formatOverride: format
        )
    )
}

@MainActor
enum ToasttyMenuActions {
    static func openTerminalProfilesConfiguration(
        openManagedLocalDocument: ManagedLocalDocumentOpener = { _, _ in false },
        openExternally: (URL) -> Bool = { NSWorkspace.shared.open($0) }
    ) {
        switch openTerminalProfilesConfigurationResult(
            openManagedLocalDocument: openManagedLocalDocument,
            openExternally: openExternally
        ) {
        case .success:
            return
        case .failure(let error):
            presentWarningAlert(
                title: "Unable to Open Terminal Profiles",
                message: error.localizedDescription
            )
        }
    }

    static func openTerminalProfilesConfigurationResult(
        fileManager: FileManager = .default,
        homeDirectoryPath: String = NSHomeDirectory(),
        environment: [String: String] = ProcessInfo.processInfo.environment,
        openManagedLocalDocument: ManagedLocalDocumentOpener = { _, _ in false },
        openExternally: (URL) -> Bool = { NSWorkspace.shared.open($0) }
    ) -> Result<Void, ToasttyMenuActionError> {
        openConfigurationFile(
            prepareFile: {
                try TerminalProfilesFile.ensureTemplateExists(
                    fileManager: fileManager,
                    homeDirectoryPath: homeDirectoryPath,
                    environment: environment
                )
            },
            fileURL: TerminalProfilesFile.fileURL(
                homeDirectoryPath: homeDirectoryPath,
                environment: environment
            ),
            fileFormat: .toml,
            openManagedLocalDocument: openManagedLocalDocument,
            openExternally: openExternally
        )
    }

    static func openAgentProfilesConfigurationResult(
        fileManager: FileManager = .default,
        homeDirectoryPath: String = NSHomeDirectory(),
        openManagedLocalDocument: ManagedLocalDocumentOpener = { _, _ in false },
        openExternally: (URL) -> Bool = { NSWorkspace.shared.open($0) }
    ) -> Result<Void, ToasttyMenuActionError> {
        openConfigurationFile(
            prepareFile: {
                try AgentProfilesFile.ensureTemplateExists(
                    fileManager: fileManager,
                    homeDirectoryPath: homeDirectoryPath
                )
            },
            fileURL: AgentProfilesFile.fileURL(homeDirectoryPath: homeDirectoryPath),
            fileFormat: .toml,
            openManagedLocalDocument: openManagedLocalDocument,
            openExternally: openExternally
        )
    }

    static func openTasksConfigurationResult(
        fileManager: FileManager = .default,
        homeDirectoryPath: String = NSHomeDirectory(),
        openManagedLocalDocument: ManagedLocalDocumentOpener = { _, _ in false },
        openExternally: (URL) -> Bool = { NSWorkspace.shared.open($0) }
    ) -> Result<Void, ToasttyMenuActionError> {
        openConfigurationFile(
            prepareFile: {
                try TasksConfigFile.ensureTemplateExists(
                    fileManager: fileManager,
                    homeDirectoryPath: homeDirectoryPath
                )
            },
            fileURL: TasksConfigFile.fileURL(homeDirectoryPath: homeDirectoryPath),
            fileFormat: .toml,
            openManagedLocalDocument: openManagedLocalDocument,
            openExternally: openExternally
        )
    }

    static func openToasttyConfigResult(
        fileManager: FileManager = .default,
        homeDirectoryPath: String = NSHomeDirectory(),
        environment: [String: String] = ProcessInfo.processInfo.environment,
        openManagedLocalDocument: ManagedLocalDocumentOpener = { _, _ in false },
        openExternally: (URL) -> Bool = { NSWorkspace.shared.open($0) }
    ) -> Result<Void, ToasttyMenuActionError> {
        openConfigurationFile(
            prepareFile: {
                try ToasttyConfigStore.ensureTemplateExists(
                    fileManager: fileManager,
                    homeDirectoryPath: homeDirectoryPath,
                    environment: environment
                )
            },
            fileURL: ToasttyConfigStore.configFileURL(
                homeDirectoryPath: homeDirectoryPath,
                environment: environment
            ),
            fileFormat: .toml,
            openManagedLocalDocument: openManagedLocalDocument,
            openExternally: openExternally
        )
    }

    static func openConfigReferenceResult(
        fileManager: FileManager = .default,
        homeDirectoryPath: String = NSHomeDirectory(),
        environment: [String: String] = ProcessInfo.processInfo.environment,
        openManagedLocalDocument: ManagedLocalDocumentOpener = { _, _ in false },
        openExternally: (URL) -> Bool = { NSWorkspace.shared.open($0) }
    ) -> Result<Void, ToasttyMenuActionError> {
        openConfigurationFile(
            prepareFile: {
                try ToasttyConfigStore.writeConfigReference(
                    fileManager: fileManager,
                    homeDirectoryPath: homeDirectoryPath,
                    environment: environment
                )
            },
            fileURL: ToasttyConfigStore.configReferenceFileURL(
                homeDirectoryPath: homeDirectoryPath,
                environment: environment
            ),
            fileFormat: .toml,
            openManagedLocalDocument: openManagedLocalDocument,
            openExternally: openExternally
        )
    }

    static func openKeyboardShortcutsReferenceResult(
        runtimePaths: ToasttyRuntimePaths = .resolve(),
        fileManager: FileManager = .default,
        bundledReferenceURL: URL? = KeyboardShortcutsReferenceLocator.bundledReferenceURL(),
        openURL: (URL) -> Bool = { NSWorkspace.shared.open($0) }
    ) -> Result<Void, ToasttyMenuActionError> {
        KeyboardShortcutsReferenceLocator.openReferenceResult(
            runtimePaths: runtimePaths,
            fileManager: fileManager,
            bundledReferenceURL: bundledReferenceURL,
            openURL: openURL
        )
    }

    static func installShellIntegration() {
        installShellIntegration(preferredShellPath: nil)
    }

    static func installShellIntegration(
        preferredShellPath: String?,
        preferredShellSource: ProfileShellIntegrationResolvedShellSource = .liveTerminalShell
    ) {
        let installer = ProfileShellIntegrationInstaller(
            preferredShellPath: preferredShellPath,
            preferredShellSource: preferredShellSource
        )
        let status: ProfileShellIntegrationInstallStatus

        do {
            status = try installer.installationStatus()
        } catch {
            presentWarningAlert(
                title: "Unable to Install Shell Integration",
                message: error.localizedDescription
            )
            return
        }

        if status.isInstalled {
            let alert = NSAlert()
            alert.messageText = "Shell Integration Already Installed"
            alert.informativeText = ProfileShellIntegrationMessaging.alreadyInstalledSummary(for: status)
            alert.alertStyle = .informational
            alert.addButton(withTitle: "OK")
            alert.runModal()
            return
        }

        let confirmationAlert = NSAlert()
        confirmationAlert.messageText = "Install Shell Integration?"
        confirmationAlert.informativeText = ProfileShellIntegrationMessaging.installationPlanSummary(for: status)
        confirmationAlert.alertStyle = .informational
        confirmationAlert.addConfiguredButton(withTitle: "Install", behavior: .defaultAction)
        confirmationAlert.addConfiguredButton(withTitle: "Cancel", behavior: .cancelAction)

        guard confirmationAlert.runModal() == .alertFirstButtonReturn else {
            return
        }

        do {
            let result = try installer.install(plan: status.plan)
            let alert = NSAlert()
            alert.messageText = "Shell Integration Installed"
            alert.informativeText = ProfileShellIntegrationMessaging.installationCompletionSummary(for: result)
            alert.alertStyle = .informational
            alert.addButton(withTitle: "OK")
            alert.runModal()
        } catch {
            presentWarningAlert(
                title: "Unable to Install Shell Integration",
                message: error.localizedDescription
            )
        }
    }

    private static func openConfigurationFile(
        prepareFile: () throws -> Void,
        fileURL: URL,
        fileFormat: LocalDocumentFormat,
        openManagedLocalDocument: ManagedLocalDocumentOpener,
        openExternally: (URL) -> Bool
    ) -> Result<Void, ToasttyMenuActionError> {
        do {
            try prepareFile()
        } catch {
            return .failure(ToasttyMenuActionError(message: error.localizedDescription))
        }

        if openManagedLocalDocument(fileURL, fileFormat) {
            return .success(())
        }

        return openExistingFile(fileURL, openExternally: openExternally)
    }

    private static func openExistingFile(
        _ fileURL: URL,
        openExternally: (URL) -> Bool
    ) -> Result<Void, ToasttyMenuActionError> {
        guard openExternally(fileURL) else {
            return .failure(
                ToasttyMenuActionError(message: "Toastty couldn't open \(fileURL.path).")
            )
        }
        return .success(())
    }

    private static func presentWarningAlert(title: String, message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }
}

@MainActor
func restoreHiddenToasttyWindows(
    windows: [NSWindow],
    store: AppStore,
    activateApp: () -> Void = {},
    makeKeyAndOrderFront: (NSWindow) -> Void = { $0.makeKeyAndOrderFront(nil) },
    orderFront: (NSWindow) -> Void = { $0.orderFront(nil) }
) -> Bool {
    let hiddenToasttyWindows = windows.filter { window in
        guard window.isVisible == false,
              window.isMiniaturized == false,
              let rawWindowID = window.identifier?.rawValue,
              let windowID = UUID(uuidString: rawWindowID) else {
            return false
        }
        return store.window(id: windowID) != nil
    }

    guard hiddenToasttyWindows.isEmpty == false else { return false }

    activateApp()
    for (index, window) in hiddenToasttyWindows.enumerated() {
        if index == 0 {
            makeKeyAndOrderFront(window)
        } else {
            orderFront(window)
        }
    }

    return true
}

@MainActor
private final class AppLifecycleDelegate: NSObject, NSApplicationDelegate {
    private let shouldConfirmQuit: Bool
    private weak var store: AppStore?
    private weak var terminalRuntimeRegistry: TerminalRuntimeRegistry?
    private weak var webPanelRuntimeRegistry: WebPanelRuntimeRegistry?
    private var fileSplitMenuBridge: FileSplitMenuBridge?
    private var fileCloseMenuBridge: FileCloseMenuBridge?
    private var windowSplitMenuBridge: WindowSplitMenuBridge?
    private var workspaceMenuBridge: WorkspaceMenuBridge?
    private var helpMenuBridge: HelpMenuBridge?
    private var hiddenSystemMenuItemsBridge: HiddenSystemMenuItemsBridge?
    private var hasCompletedLaunch = false
    private var menuBridgeInstallationTask: Task<Void, Never>?

    override init() {
        let processInfo = ProcessInfo.processInfo
        let isInteractiveSession = Self.isInteractiveSession(processInfo)
        shouldConfirmQuit = isInteractiveSession
        super.init()
    }

    deinit {
        menuBridgeInstallationTask?.cancel()
    }

    static func isInteractiveSession(_ processInfo: ProcessInfo) -> Bool {
        !AutomationConfig.shouldBypassInteractiveConfirmation(
            arguments: processInfo.arguments,
            environment: processInfo.environment
        )
    }

    func configureStore(_ store: AppStore) {
        self.store = store
    }

    func configureTerminalRuntimeRegistry(_ terminalRuntimeRegistry: TerminalRuntimeRegistry) {
        self.terminalRuntimeRegistry = terminalRuntimeRegistry
    }

    func configureWebPanelRuntimeRegistry(_ webPanelRuntimeRegistry: WebPanelRuntimeRegistry) {
        self.webPanelRuntimeRegistry = webPanelRuntimeRegistry
    }

    func configureMenuBridges(
        fileSplitMenuBridge: FileSplitMenuBridge,
        fileCloseMenuBridge: FileCloseMenuBridge,
        windowSplitMenuBridge: WindowSplitMenuBridge,
        workspaceMenuBridge: WorkspaceMenuBridge,
        helpMenuBridge: HelpMenuBridge,
        hiddenSystemMenuItemsBridge: HiddenSystemMenuItemsBridge
    ) {
        self.fileSplitMenuBridge = fileSplitMenuBridge
        self.fileCloseMenuBridge = fileCloseMenuBridge
        self.windowSplitMenuBridge = windowSplitMenuBridge
        self.workspaceMenuBridge = workspaceMenuBridge
        self.helpMenuBridge = helpMenuBridge
        self.hiddenSystemMenuItemsBridge = hiddenSystemMenuItemsBridge
        hiddenSystemMenuItemsBridge.setOnOwnedMenuSectionRefreshRequested { [weak self] in
            self?.installOwnedMenuSections()
        }
        hiddenSystemMenuItemsBridge.setOnDynamicMenuBridgeRefreshRequested { [weak self] in
            self?.installDynamicMenuBridges()
        }

        guard hasCompletedLaunch else { return }
        scheduleMenuBridgeInstallations()
    }

    nonisolated func applicationDidFinishLaunching(_ notification: Notification) {
        _ = notification
        Task { @MainActor [weak self] in
            ToasttyApplicationIconPolicy.applyLegacySwitcherIconIfNeeded()
            self?.hasCompletedLaunch = true
            self?.scheduleMenuBridgeInstallations()
        }
    }

    nonisolated func applicationDidBecomeActive(_ notification: Notification) {
        _ = notification
        #if TOASTTY_HAS_GHOSTTY_KIT
        Task { @MainActor [weak self] in
            self?.hasCompletedLaunch = true
            self?.scheduleMenuBridgeInstallations()
            GhosttyRuntimeManager.shared.setAppFocus(true)
            self?.terminalRuntimeRegistry?.synchronizeGhosttySurfaceFocusFromApplicationState()
        }
        #else
        Task { @MainActor [weak self] in
            self?.hasCompletedLaunch = true
            self?.scheduleMenuBridgeInstallations()
        }
        #endif
    }

    nonisolated func applicationDidResignActive(_ notification: Notification) {
        _ = notification
        #if TOASTTY_HAS_GHOSTTY_KIT
        Task { @MainActor [weak self] in
            _ = self?.terminalRuntimeRegistry?.resetTrackedGhosttyModifiersForApplicationDeactivation()
            GhosttyRuntimeManager.shared.setAppFocus(false)
            self?.terminalRuntimeRegistry?.synchronizeGhosttySurfaceFocusFromApplicationState()
        }
        #endif
    }

    func applicationWillTerminate(_ notification: Notification) {
        _ = notification
        // A create_hook or git command must not outlive the app: a retry
        // after relaunch would run beside it in the same worktree.
        TaskLiveCommandRunner.stopAllRunningCommands()
        AgentDirectSession.stopAllForAppTermination()
        #if TOASTTY_HAS_GHOSTTY_KIT
        GhosttyClipboardBridge.releaseSelectionPasteboardIfNeeded()
        #endif
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        _ = sender
        guard shouldConfirmQuit else { return .terminateNow }
        guard let store else {
            return presentQuitConfirmationAlert(assessment: nil, store: nil) ? .terminateNow : .terminateCancel
        }
        guard store.askBeforeQuitting else { return .terminateNow }

        let assessment = quitConfirmationAssessment(state: store.state)
        guard let assessment else {
            return presentQuitConfirmationAlert(assessment: nil, store: nil) ? .terminateNow : .terminateCancel
        }
        guard assessment.requiresConfirmation else { return .terminateNow }

        return presentQuitConfirmationAlert(assessment: assessment, store: store) ? .terminateNow : .terminateCancel
    }

    private func presentQuitConfirmationAlert(
        assessment: AppQuitConfirmationAssessment?,
        store: AppStore?
    ) -> Bool {
        let confirmationAlert = NSAlert()
        if assessment?.allowsDestructiveConfirmation == false {
            confirmationAlert.messageText = "Document save in progress"
        } else {
            confirmationAlert.messageText = "Quit Toastty?"
        }
        confirmationAlert.informativeText = assessment?.informativeText ?? "Are you sure you want to quit?"
        confirmationAlert.alertStyle = .warning
        if assessment != nil,
           assessment?.allowsDestructiveConfirmation != false {
            confirmationAlert.showsSuppressionButton = true
            confirmationAlert.suppressionButton?.title = "Always quit without asking"
        }
        if assessment?.allowsDestructiveConfirmation == false {
            confirmationAlert.addConfiguredButton(withTitle: "OK", behavior: .defaultAction)
        } else {
            confirmationAlert.addConfiguredButton(withTitle: "Cancel", behavior: .cancelAction)
            confirmationAlert.addConfiguredButton(
                withTitle: "Quit",
                behavior: .defaultAction
            )
        }

        let response = confirmationAlert.runModal()
        // Toastty keeps the visual button order as Cancel, then Quit, so the
        // confirmed quit response remains `.alertSecondButtonReturn`.
        let didConfirmQuit = assessment?.allowsDestructiveConfirmation == false ?
            false :
            response == .alertSecondButtonReturn
        if didConfirmQuit,
           assessment != nil,
           confirmationAlert.suppressionButton?.state == .on {
            store?.setAskBeforeQuitting(false)
            _ = ToasttyAppDefaults.current.synchronize()
        }
        return didConfirmQuit
    }

    private func quitConfirmationAssessment(state: AppState) -> AppQuitConfirmationAssessment? {
        guard let terminalRuntimeRegistry,
              let webPanelRuntimeRegistry else {
            return nil
        }
        return AppQuitConfirmation.assess(
            state: state,
            terminalAssessment: { panelID in
                terminalRuntimeRegistry.terminalCloseConfirmationAssessment(panelID: panelID)
            },
            localDocumentCloseConfirmationState: { panelID in
                webPanelRuntimeRegistry.localDocumentCloseConfirmationState(panelID: panelID)
            }
        )
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard flag == false else { return true }
        guard let store else { return true }

        // If Toastty has no hidden windows to restore, let AppKit continue
        // with its default reopen handling (for example, miniaturized windows).
        _ = restoreHiddenToasttyWindows(
            windows: sender.windows,
            store: store,
            activateApp: {
                sender.activate(ignoringOtherApps: true)
            }
        )
        return true
    }

    private func installMenuBridges() {
        if let hiddenSystemMenuItemsBridge {
            hiddenSystemMenuItemsBridge.installIfNeeded()
        } else {
            installOwnedMenuSections()
            installDynamicMenuBridges()
        }
    }

    private func installOwnedMenuSections() {
        fileSplitMenuBridge?.installIfNeeded()
        fileCloseMenuBridge?.installIfNeeded()
        windowSplitMenuBridge?.installIfNeeded()
    }

    private func installDynamicMenuBridges() {
        workspaceMenuBridge?.installIfNeeded()
        helpMenuBridge?.installIfNeeded()
    }

    private func scheduleMenuBridgeInstallations() {
        menuBridgeInstallationTask?.cancel()
        installMenuBridges()

        menuBridgeInstallationTask = Task { @MainActor [weak self] in
            for delay in [100, 500, 1_000, 2_000] {
                try? await Task.sleep(for: .milliseconds(delay))
                guard Task.isCancelled == false else { return }
                self?.installMenuBridges()
            }
        }
    }

    func sceneDidAppear() {
        // SwiftUI can materialize the live main menu after launch callbacks
        // have already fired, so scene appearance remains the reliable point
        // to refresh owned File/Window menu sections plus dynamic menu items.
        scheduleMenuBridgeInstallations()
    }
}

private final class AppTerminationObserver: NSObject {
    private let onWillTerminate: () -> Void

    init(onWillTerminate: @escaping () -> Void) {
        self.onWillTerminate = onWillTerminate
        super.init()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleWillTerminateNotification),
            name: NSApplication.willTerminateNotification,
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc
    private func handleWillTerminateNotification(_ notification: Notification) {
        _ = notification
        onWillTerminate()
    }
}

@MainActor
@main
struct ToasttyApp: App {
    @NSApplicationDelegateAdaptor(AppLifecycleDelegate.self)
    private var appLifecycleDelegate
    @StateObject private var store: AppStore
    @StateObject private var agentCatalogStore: AgentCatalogStore
    @StateObject private var terminalProfileStore: TerminalProfileStore
    @StateObject private var sparkleUpdaterBridge: SparkleUpdaterBridge
    private let appWindowSceneCoordinator: AppWindowSceneCoordinator
    @StateObject private var terminalRuntimeRegistry: TerminalRuntimeRegistry
    @StateObject private var webPanelRuntimeRegistry: WebPanelRuntimeRegistry
    @StateObject private var sessionRuntimeStore: SessionRuntimeStore
    /// Held, not observed. `body` only hands this service to the Settings
    /// view, which observes it. No view of the main window reads what it
    /// publishes, and while the gateway is on it publishes its list of
    /// sessions 150 ms after each agent status line. As a `@StateObject`,
    /// each of those publishes made SwiftUI work out the app's scenes and
    /// menus again and, with them, update the whole window a second time.
    private let remoteAccessService: RemoteAccessService
    @StateObject private var annotationStyleStore: AnnotationStyleStore
    private let automationLifecycle: AutomationLifecycle?
    private let automationSocketServer: AutomationSocketServer?
    private let automationStartupError: String?
    private let allowsGettingStartedAutoPresentation: Bool
    private let disableAnimations: Bool
    private let runtimePaths: ToasttyRuntimePaths
    private let agentLaunchSocketPath: String
    private let agentLaunchCLIExecutablePath: String?
    private let agentHookDispatcher: AgentHookDispatcher
    private let agentLaunchShimExecutablePath: String?
    private let codexProcessPathStore: CodexProcessPathStore
    private let managedAgentResolutionContextStore: ManagedAgentResolutionContextStore
    private let workspaceLayoutPersistenceCoordinator: WorkspaceLayoutPersistenceCoordinator?
    private let workspaceLayoutPersistenceObserverToken: UUID?
    private let workspaceLayoutDisplayDiagnosticsObserver: WorkspaceLayoutDisplayDiagnosticsObserver?
    private let appTerminationObserver: AppTerminationObserver?
    private let scratchpadSessionLinkCleanupCoordinator: ScratchpadSessionLinkCleanupCoordinator
    private let terminalReadActivityCleanupCoordinator: TerminalReadActivityCleanupCoordinator
    private let agentLaunchService: AgentLaunchService
    private let taskCoordinator: TaskCoordinator
    private let taskTerminationObserver: AppTerminationObserver
    private let taskBoard: TaskBoardStore
    private let taskWebhooks: TaskWebhookService
    private let quickEntryController: QuickEntryController
    private let systemNotificationResponseCoordinator: SystemNotificationResponseCoordinator
    private let fileSplitMenuBridge: FileSplitMenuBridge
    private let fileCloseMenuBridge: FileCloseMenuBridge
    private let windowSplitMenuBridge: WindowSplitMenuBridge
    private let workspaceMenuBridge: WorkspaceMenuBridge
    private let helpMenuBridge: HelpMenuBridge
    private let hiddenSystemMenuItemsBridge: HiddenSystemMenuItemsBridge
    private let terminalProfilesMenuController: TerminalProfilesMenuController
    private let focusedPanelCommandController: FocusedPanelCommandController
    private let processWatchCommandController: ProcessWatchCommandController
    private let commandPaletteController: CommandPaletteController
    private let displayShortcutInterceptor: DisplayShortcutInterceptor
    private let navigationMouseInterceptor: NavigationMouseInterceptor

    private var profileShortcutRegistry: ProfileShortcutRegistry {
        Self.makeProfileShortcutRegistry(
            terminalProfiles: terminalProfileStore.catalog,
            terminalProfilesFilePath: terminalProfileStore.fileURL.path,
            agentProfiles: agentCatalogStore.catalog,
            agentProfilesFilePath: agentCatalogStore.fileURL.path
        )
    }

    init() {
        let processInfo = ProcessInfo.processInfo
        let runtimePaths = ToasttyRuntimePaths.resolve(environment: processInfo.environment)
        // First, before this launch reads, prunes or writes anything in the
        // state folder, starts a service or resumes an agent.
        Self.claimStateDirectoryOrQuit(runtimePaths: runtimePaths, processInfo: processInfo)
        let isInteractiveSession = AppLifecycleDelegate.isInteractiveSession(processInfo)
        let automationConfig = AutomationConfig.parse(
            arguments: processInfo.arguments,
            environment: processInfo.environment
        )
        let usesPersistentPreferences = automationConfig == nil
        let initialGettingStartedSetupFootprint = usesPersistentPreferences
            ? GettingStartedEligibility.setupFootprint(
                runtimePaths: runtimePaths,
                userDefaults: ToasttyAppDefaults.current,
                homeDirectoryPath: NSHomeDirectory(),
                environment: processInfo.environment
            )
            : GettingStartedSetupFootprint()
        let shouldCreateStartupSetupTemplates = GettingStartedEligibility.shouldCreateStartupSetupTemplates(
            usesPersistentPreferences: usesPersistentPreferences,
            setupFootprint: initialGettingStartedSetupFootprint
        )
        Self.prepareRuntimeEnvironment(processInfo: processInfo)
        if shouldCreateStartupSetupTemplates {
            Self.ensureTerminalProfilesTemplateExists()
        }
        Self.refreshManagedShellIntegrationSnippetIfInstalled(processInfo: processInfo)
        Self.configureWindowPersistenceDefaults()
        let terminalProfileStore = TerminalProfileStore()
        let initialToasttyConfig = usesPersistentPreferences ? ToasttyConfigStore.load() : ToasttyConfig()
        let initialToasttySettings = usesPersistentPreferences ? ToasttySettingsStore.load() : ToasttySettings()
        let legacyTerminalFontSizePoints = usesPersistentPreferences
            ? ToasttySettingsStore.legacyTerminalFontSizePoints()
            : nil
        let initialDefaultTerminalProfileID = usesPersistentPreferences
            ? Self.resolvedDefaultTerminalProfileID(
                configuredDefaultTerminalProfileID: initialToasttyConfig.defaultTerminalProfileID,
                terminalProfileCatalog: terminalProfileStore.catalog,
                source: "startup"
            )
            : nil
        let bootstrap = AppBootstrap.make(
            processInfo: processInfo,
            defaultTerminalProfileID: initialDefaultTerminalProfileID,
            createAgentProfilesTemplate: shouldCreateStartupSetupTemplates
        )
        if usesPersistentPreferences {
            Self.prunePaneRestoreFiles(
                runtimePaths: runtimePaths,
                liveTerminalPanelIDs: bootstrap.state.allTerminalPanelIDs
            )
        }
        // The state folder lock admitted this launch, so a live listener on
        // this path belongs to another folder's app; the server reports it.
        let socketPath = bootstrap.automationConfig?.socketPath
            ?? AutomationConfig.resolveServerSocketPath(environment: processInfo.environment)
        bootstrap.automationLifecycle?.updateSocketPath(socketPath)
        Self.recordRuntimeInstance(
            processInfo: processInfo,
            automationConfig: bootstrap.automationConfig,
            socketPathOverride: socketPath
        )
        let persistUserSettings = usesPersistentPreferences
        let store = AppStore(
            state: bootstrap.state,
            persistTerminalFontPreference: persistUserSettings,
            initialAskBeforeQuitting: initialToasttySettings.askBeforeQuitting,
            initialWorkspaceMergeMode: initialToasttySettings.workspaceMergeMode,
            isWorkspaceMergeEnabled: initialToasttySettings.isWorkspaceMergeEnabled,
            initialLocalDocumentMarkdownViewMode: initialToasttySettings.localDocumentMarkdownViewMode,
            initialLocalDocumentAppearance: initialToasttySettings.localDocumentAppearance,
            recentRightPanelItemsStore: RightPanelRecentItemsStore(runtimePaths: runtimePaths)
        )
        let agentCatalogStore = AgentCatalogStore()
        let initialProfileShortcutRegistry = Self.makeProfileShortcutRegistry(
            terminalProfiles: terminalProfileStore.catalog,
            terminalProfilesFilePath: terminalProfileStore.fileURL.path,
            agentProfiles: agentCatalogStore.catalog,
            agentProfilesFilePath: agentCatalogStore.fileURL.path
        )
        Self.logProfileShortcutWarnings(initialProfileShortcutRegistry.warningMessages)
        let terminalRuntimeRegistry = TerminalRuntimeRegistry()
        let webPanelRuntimeRegistry = WebPanelRuntimeRegistry()
        let resolvedManagedHelperPaths: ManagedAgentHelperPaths
        do {
            resolvedManagedHelperPaths = try ManagedAgentHelperInstaller(
                runtimePaths: runtimePaths
            ).resolvePaths()
        } catch {
            resolvedManagedHelperPaths = ManagedAgentHelperPaths(
                cliExecutablePath: AgentLaunchService.defaultCLIExecutablePath(),
                agentShimExecutablePath: ToasttyBundledExecutableLocator.defaultAgentShimExecutablePath()
            )
            ToasttyLog.warning(
                "Failed to stage managed agent helpers",
                category: .bootstrap,
                metadata: [
                    "runtime_home": runtimePaths.runtimeHomeURL?.path ?? "none",
                    "runtime_home_enabled": runtimePaths.isRuntimeHomeEnabled ? "true" : "false",
                    "error": error.localizedDescription,
                ]
            )
        }
        let cliExecutablePath = resolvedManagedHelperPaths.cliExecutablePath
        let agentShimExecutablePath = resolvedManagedHelperPaths.agentShimExecutablePath
        let shimDirectoryPath: String?
        do {
            shimDirectoryPath = try Self.synchronizeManagedAgentCommandShims(
                enabled: initialToasttyConfig.enableAgentCommandShims,
                runtimePaths: runtimePaths,
                agentProfiles: agentCatalogStore.catalog,
                helperExecutablePath: agentShimExecutablePath,
                cliExecutablePath: cliExecutablePath
            )
        } catch {
            shimDirectoryPath = nil
            ToasttyLog.warning(
                "Failed to synchronize managed agent command shims",
                category: .bootstrap,
                metadata: [
                    "directory": runtimePaths.agentShimDirectoryURL.path,
                    "enabled": initialToasttyConfig.enableAgentCommandShims ? "true" : "false",
                    "helper_path": agentShimExecutablePath ?? "none",
                    "error": error.localizedDescription,
                ]
            )
        }
        let processEnvironment = processInfo.environment
        let codexProcessPathResolver: @Sendable () -> String? = {
            Self.resolveCodexProcessPath(
                environment: processEnvironment,
                agentShimDirectoryPath: runtimePaths.agentShimDirectoryURL.path
            )
        }
        let resolvedAgentBasePath = ManagedAgentBasePathResolver(
            environment: processEnvironment,
            fallbackPath: nil
        ).resolve()
        let codexProcessPathStore = CodexProcessPathStore(
            path: ManagedAgentPathResolver.sanitizedMergedPath(
                preferredPath: resolvedAgentBasePath,
                fallbackPath: processEnvironment["PATH"],
                excludedDirectoryPaths: [runtimePaths.agentShimDirectoryURL.path]
            ),
            refreshPath: codexProcessPathResolver
        )
        // What `agent.profile.state` resolves against: the process environment plus
        // the probed agent base path, matching what the shim sees at exec time. The
        // store is refreshed on configuration reload, which recomputes both.
        let managedAgentResolutionContextStore = ManagedAgentResolutionContextStore(
            context: Self.makeManagedAgentResolutionContext(
                processEnvironment: processEnvironment,
                agentBasePath: resolvedAgentBasePath,
                runtimePaths: runtimePaths,
                installedShimDirectoryPath: shimDirectoryPath
            )
        )
        Self.configureBaseLaunchEnvironmentProvider(
            terminalRuntimeRegistry: terminalRuntimeRegistry,
            runtimePaths: runtimePaths,
            socketPath: socketPath,
            cliExecutablePath: cliExecutablePath,
            shimDirectoryPath: shimDirectoryPath,
            basePath: processInfo.environment["PATH"],
            agentBasePath: resolvedAgentBasePath
        )
        // The dispatcher receives the authoritative current-instance socket
        // and staged CLI paths here; it never rediscovers them via
        // AutomationSocketLocator.
        let agentHookDispatcher = AgentHookDispatcher(
            socketPath: socketPath,
            cliExecutablePath: cliExecutablePath,
            scriptPath: initialToasttyConfig.agentHookScriptPath
        )
        if let issue = AgentHookDispatcher.configuredScriptPathIssue(
            initialToasttyConfig.agentHookScriptPath
        ) {
            ToasttyLog.warning(
                "Configured agent hook script is not currently usable",
                category: .automation,
                metadata: ["issue": issue]
            )
        }
        let sessionRuntimeStore = SessionRuntimeStore(agentHookDispatcher: agentHookDispatcher)
        sessionRuntimeStore.bind(store: store)
        // Kept alive by the session runtime store, which the Merge button reads.
        _ = WorkspaceMergeCoordinator(
            store: store,
            sessionRuntimeStore: sessionRuntimeStore,
            runner: WorkspaceMergeLiveCommandRunner(
                socketPath: socketPath,
                cliExecutablePath: cliExecutablePath
            ),
            userDefaults: persistUserSettings ? ToasttyAppDefaults.current : nil,
            taskSpaceCleanupHold: WorkspaceMergeCoordinator.taskSpaceCleanupHold
        )
        let inactiveAnnotationUsageCountsProvider: @MainActor () throws -> [String: Int]
        if let layoutPersistenceContext = bootstrap.layoutPersistenceContext {
            // Layout profile selection is fixed for this app process, so the
            // bootstrap identities remain the live-state exclusions for every
            // later usage scan.
            let representedProfileIDs = bootstrap.layoutProfileIDsRepresentedByState
            inactiveAnnotationUsageCountsProvider = {
                try WorkspaceLayoutPersistenceStore(fileURL: layoutPersistenceContext.fileURL)
                    .annotationUsageCounts(excludingProfileIDs: representedProfileIDs)
            }
        } else {
            inactiveAnnotationUsageCountsProvider = { [:] }
        }
        let annotationStyleStore = AnnotationStyleStore(runtimePaths: runtimePaths)
        var restoredAnnotationKeys = Set(
            store.state.workspacesByID.values.flatMap { $0.annotations.keys }
        )
        do {
            restoredAnnotationKeys.formUnion(
                try inactiveAnnotationUsageCountsProvider()
                    .filter { $0.value > 0 }
                    .map(\.key)
            )
            try annotationStyleStore.materializeMissingClaims(forKeys: restoredAnnotationKeys)
        } catch {
            ToasttyLog.warning(
                "Failed to materialize restored annotation color claims",
                category: .state,
                metadata: ["error": error.localizedDescription]
            )
        }
        terminalRuntimeRegistry.bind(sessionLifecycleTracker: sessionRuntimeStore)
        terminalRuntimeRegistry.setTerminalProfileProvider(
            terminalProfileStore,
            restoredTerminalPanelIDs: bootstrap.restoredTerminalPanelIDs,
            restoredBackgroundAgentCount: bootstrap.restoredBackgroundAgentCount
        )
        terminalRuntimeRegistry.setAgentCatalogProvider(agentCatalogStore)
        terminalRuntimeRegistry.setCoordinatorDirectory(runtimePaths.coordinatorDirectoryURL)
        terminalRuntimeRegistry.bind(store: store)
        webPanelRuntimeRegistry.bind(store: store)
        terminalRuntimeRegistry.bind(webPanelRuntimeRegistry: webPanelRuntimeRegistry)
        let scratchpadSessionLinkCleanupCoordinator = ScratchpadSessionLinkCleanupCoordinator(
            store: store,
            sessionRuntimeStore: sessionRuntimeStore,
            documentStore: webPanelRuntimeRegistry.scratchpadDocumentStore
        )
        let terminalReadActivityCleanupCoordinator = TerminalReadActivityCleanupCoordinator(
            sessionRuntimeStore: sessionRuntimeStore,
            readActivityStore: terminalRuntimeRegistry.terminalReadActivityStore
        )
        let systemNotificationResponseCoordinator = SystemNotificationResponseCoordinator(
            store: store,
            terminalRuntimeRegistry: terminalRuntimeRegistry
        )
        systemNotificationResponseCoordinator.installDelegate()
        let slotFocusRestoreCoordinator = SlotFocusRestoreCoordinator()
        if persistUserSettings {
            Self.applyInitialToasttyConfigState(
                to: store,
                terminalProfileCatalog: terminalProfileStore.catalog,
                toasttyConfig: initialToasttyConfig,
                legacyTerminalFontSizePoints: legacyTerminalFontSizePoints
            )
            Self.ensureToasttyConfigTemplateExists()
            Self.ensureAgentHookTemplateExists()
        }
        Self.writeToasttyConfigReference()
        self.systemNotificationResponseCoordinator = systemNotificationResponseCoordinator
        self.scratchpadSessionLinkCleanupCoordinator = scratchpadSessionLinkCleanupCoordinator
        self.terminalReadActivityCleanupCoordinator = terminalReadActivityCleanupCoordinator
        let focusedPanelCommandController = FocusedPanelCommandController(
            store: store,
            runtimeRegistry: terminalRuntimeRegistry,
            slotFocusRestoreCoordinator: slotFocusRestoreCoordinator,
            webPanelRuntimeRegistry: webPanelRuntimeRegistry,
            taskSpaceCloseAsker: .live(sessionRuntimeStore: sessionRuntimeStore)
        )
        self.focusedPanelCommandController = focusedPanelCommandController
        let splitLayoutCommandController = SplitLayoutCommandController(
            store: store,
            focusPanelKeyboard: { [weak terminalRuntimeRegistry, weak webPanelRuntimeRegistry] panelID in
                if webPanelRuntimeRegistry?.focusWebView(panelID: panelID) == true { return }
                terminalRuntimeRegistry?.takeKeyboardFocus(panelID: panelID)
            }
        )
        terminalProfilesMenuController = TerminalProfilesMenuController(
            store: store,
            terminalRuntimeRegistry: terminalRuntimeRegistry,
            terminalProfileProvider: terminalProfileStore,
            installShellIntegrationAction: { [store, terminalRuntimeRegistry] in
                ToasttyMenuActions.installShellIntegration(
                    preferredShellPath: terminalRuntimeRegistry.resolveShellIntegrationShellPath(
                        preferredWindowID: currentToasttyWorkspaceCommandWindowID(in: store)
                    )
                )
            },
            openProfilesConfigurationAction: { [store] in
                Self.openTerminalProfilesConfiguration(
                    store: store,
                    preferredWindowID: currentToasttyWorkspaceCommandWindowID(in: store)
                )
            }
        )
        // Single app-scoped skills managers, shared between the launch path and
        // the skills-management sheet so both act on the same in-memory state.
        // They reuse the app-resolved runtime paths so runtime-isolated
        // instances keep their Toastty-side skills state inside the isolated
        // home.
        let codexSkillsManager = CodexSkillsManager(runtimePaths: runtimePaths)
        let claudeSkillsBundleManager = ClaudeSkillsBundleManager(runtimePaths: runtimePaths)
        let userSkillCatalog = ToasttyUserSkillCatalog(runtimePaths: runtimePaths)
        let managedAgentLaunchArtifactStore = ManagedAgentLaunchArtifactStore(runtimePaths: runtimePaths)
        // Startup-only GC of the append-only skill staging roots and Codex
        // cache swap litter. Dispatched here — before the launch service
        // exists and before the restored-launch planner is handed to the
        // registry below — so no launch preparation can begin until the
        // sweep is queued. It runs off the main thread; strict
        // completes-before ordering is not required because the sweep holds
        // the same locks the providers use (catalog preparation lock, Claude
        // staging queue, Codex operation locks) and its retention policy
        // keeps exactly the artifacts any preparation can resolve (current
        // Claude bundle dir, newest-receipt user snapshot, plus each one's
        // verified fallback). See ToasttySkillArtifactSweeper.
        let skillArtifactSweeper = ToasttySkillArtifactSweeper(
            runtimePaths: runtimePaths,
            userSkillCatalog: userSkillCatalog,
            claudeSkillsBundleManager: claudeSkillsBundleManager
        )
        DispatchQueue.global(qos: .utility).async {
            skillArtifactSweeper.sweep()
        }
        agentLaunchService = AgentLaunchService(
            store: store,
            terminalCommandRouter: terminalRuntimeRegistry,
            sessionRuntimeStore: sessionRuntimeStore,
            agentCatalogProvider: agentCatalogStore,
            codexSkillsManager: codexSkillsManager,
            claudeSkillsBundleManager: claudeSkillsBundleManager,
            userSkillCatalog: userSkillCatalog,
            cliExecutablePathProvider: { cliExecutablePath },
            socketPathProvider: { socketPath },
            codexProcessPathProvider: { codexProcessPathStore.currentPath() },
            codexProcessPathRefreshProvider: { codexProcessPathStore.refresh() },
            managedAgentResolutionContextProvider: {
                managedAgentResolutionContextStore.current()
            },
            managedAgentLaunchArtifactStore: managedAgentLaunchArtifactStore
        )
        terminalRuntimeRegistry.setRestoredManagedLaunchPlanner(agentLaunchService)
        let recentWorkspaces = RecentWorkspacesStore(runtimePaths: runtimePaths)
        recentWorkspaces.observe(store)
        let taskCoordinator = TaskCoordinator(
            records: TaskRecordStore(runtimePaths: runtimePaths),
            store: store,
            scratchpadDocumentStore: webPanelRuntimeRegistry.scratchpadDocumentStore,
            launcher: agentLaunchService,
            configLoader: { try TasksConfigFile.load() },
            attachmentsDirectoryURL: runtimePaths.taskAttachmentsDirectoryURL,
            hasActiveSession: { [weak sessionRuntimeStore] workspaceID in
                guard let registry = sessionRuntimeStore?.sessionRegistry else { return false }
                return registry.activeSessionIDByPanelID.values.contains { sessionID in
                    registry.sessionsByID[sessionID]?.workspaceID == workspaceID
                }
            },
            grantScope: { [weak sessionRuntimeStore] sessionID, workspaceID in
                guard let sessionRuntimeStore, sessionRuntimeStore.isWorkspaceScoped(sessionID: sessionID) else { return }
                _ = sessionRuntimeStore.addScope(sessionID: sessionID, workspaceIDs: [workspaceID])
            },
            recentWorkspaces: recentWorkspaces
        )
        taskCoordinator.merges = sessionRuntimeStore.workspaceMergeCoordinator
        taskCoordinator.temporaryFileLocations = .live(runtimePaths: runtimePaths)
        agentLaunchService.taskFolders = taskCoordinator
        taskCoordinator.reconcileAfterLaunch()
        self.taskCoordinator = taskCoordinator
        // A quit must leave the marks of turns it cuts off; see
        // `TaskCoordinator.recordStateTimes`.
        taskTerminationObserver = AppTerminationObserver { [weak taskCoordinator] in
            MainActor.assumeIsolated { taskCoordinator?.prepareForTermination() }
        }
        let pullRequestStateCache = PullRequestStateCache(
            runner: WorkspaceMergeLiveCommandRunner(socketPath: socketPath, cliExecutablePath: cliExecutablePath)
        )
        sessionRuntimeStore.workspaceMergeCoordinator?.pullRequestStateCache = pullRequestStateCache
        sessionRuntimeStore.pullRequestStateCache = pullRequestStateCache
        let taskBoard = TaskBoardStore(
            coordinator: taskCoordinator,
            store: store,
            sessionRuntimeStore: sessionRuntimeStore,
            pullRequests: pullRequestStateCache
        )
        taskCoordinator.board = taskBoard
        self.taskBoard = taskBoard
        webPanelRuntimeRegistry.bind(taskBoard: taskBoard, coordinator: taskCoordinator)
        let taskWebhooks = TaskWebhookService(runtimePaths: runtimePaths)
        taskWebhooks.taskStates = { [weak taskBoard, weak taskCoordinator] in
            TaskWebhookService.taskStates(taskBoard?.items() ?? []) { record in
                taskCoordinator?.childMessageTurnFinished(record) == true
            }
        }
        taskWebhooks.taskAlertFacts = { [weak taskCoordinator] taskIDs in
            taskCoordinator?.alertFacts(for: taskIDs) ?? [:]
        }
        taskCoordinator.webhooks = taskWebhooks
        self.taskWebhooks = taskWebhooks
        taskWebhooks.start()
        sessionRuntimeStore.workspaceMergeCoordinator?.cleanupObserver = { [weak taskCoordinator] workspaceID, event in
            taskCoordinator?.mergeCleanupEvent(workspaceID: workspaceID, event: event)
        }
        sessionRuntimeStore.taskCoordinator = taskCoordinator
        taskCoordinator.unsavedDocumentCount = { [weak store, weak webPanelRuntimeRegistry] workspaceID in
            guard let panelIDs = store?.state.workspacesByID[workspaceID]?.allPanelsByID.keys,
                  let summary = webPanelRuntimeRegistry?.localDocumentCloseConfirmationSummary(panelIDs: panelIDs) else { return 0 }
            return summary.dirtyDraftCount + summary.saveInProgressCount
        }
        let quickEntryController = QuickEntryController(
            store: store,
            agentProfiles: { [weak agentLaunchService] in agentLaunchService?.launchProfileSummaries() ?? [] },
            presetUsage: QuickEntryPresetUsage(runtimePaths: runtimePaths),
            create: { [weak taskCoordinator] request in
                guard let taskCoordinator else { throw TaskError("Toastty is quitting.") }
                return try await taskCoordinator.create(request, caller: .quickEntry)
            },
            configLoader: { try TasksConfigFile.load() },
            // A smoke run or a test host must not take the user's shortcut
            // from the Toastty they are using.
            registersGlobalHotKey: automationConfig == nil
                && Self.isRunningUnderXCTest(processInfo.environment) == false
        )
        quickEntryController.loadCodexModels = { [weak agentLaunchService] in
            guard let executable = try agentLaunchService?.profileExecutableState(profileID: AgentKind.codex.rawValue),
                  // As with launch argument support, only a direct provider
                  // command is known to accept provider subcommands.
                  ["codex", "cdx"].contains(URL(fileURLWithPath: executable.command).lastPathComponent),
                  let executablePath = executable.executablePath else {
                return []
            }
            let processPath = codexProcessPathStore.currentPath()
            let models = try await Task.detached(priority: .userInitiated) {
                let runtime = try CodexIntegrationRuntimeLocator.resolve(
                    preferredProcessPath: processPath,
                    executableURL: URL(fileURLWithPath: executablePath)
                )
                return try CodexModelCatalog().load(runtime: runtime, deadline: Date().addingTimeInterval(5))
            }.value
            // A configuration reload can replace the CLI while it runs.
            guard let currentExecutable = try agentLaunchService?.profileExecutableState(profileID: AgentKind.codex.rawValue).executablePath,
                  currentExecutable == executablePath, codexProcessPathStore.currentPath() == processPath else { return [] }
            return models
        }
        // The shortcut is read once the coordinator's question exists, below:
        // until the user answers it, Toastty takes no key from other apps.
        self.quickEntryController = quickEntryController
        taskBoard.newTask = { [weak quickEntryController] in
            quickEntryController?.present(prefill: .empty)
        }
        taskBoard.showShortcut(of: quickEntryController)
        terminalRuntimeRegistry.presentQuickEntryFromSelection = { [weak quickEntryController] text, panelID in
            quickEntryController?.presentFromSelection(text, panelID: panelID)
        }
        let preferredWorkspaceCommandWindowID: () -> UUID? = {
            currentToasttyWorkspaceCommandWindowID(in: store)
        }
        let processWatchCommandController = ProcessWatchCommandController(
            store: store,
            terminalRuntimeRegistry: terminalRuntimeRegistry,
            sessionRuntimeStore: sessionRuntimeStore,
            preferredWindowIDProvider: preferredWorkspaceCommandWindowID
        )
        let commandPaletteActionHandler = CommandPaletteActionHandler(
            store: store,
            splitLayoutCommandController: splitLayoutCommandController,
            focusedPanelCommandController: focusedPanelCommandController,
            terminalRuntimeRegistry: terminalRuntimeRegistry,
            sessionRuntimeStore: sessionRuntimeStore,
            agentLaunchService: agentLaunchService,
            terminalProfilesMenuController: terminalProfilesMenuController,
            supportsConfigurationReload: { true },
            reloadConfigurationAction: {
                Self.reloadConfiguration(
                    store: store,
                    agentCatalogStore: agentCatalogStore,
                    terminalProfileStore: terminalProfileStore,
                    runtimePaths: runtimePaths,
                    agentLaunchSocketPath: socketPath,
                    agentLaunchCLIExecutablePath: cliExecutablePath,
                    agentLaunchShimExecutablePath: agentShimExecutablePath,
                    codexProcessPathStore: codexProcessPathStore,
                    managedAgentResolutionContextStore: managedAgentResolutionContextStore,
                    terminalRuntimeRegistry: terminalRuntimeRegistry,
                    agentHookDispatcher: agentHookDispatcher,
                    quickEntryController: quickEntryController
                )
            },
            openLocalDocumentAction: { preferredWindowID, placement in
                Self.openLocalDocumentFile(
                    store: store,
                    preferredWindowID: preferredWindowID,
                    placement: placement
                )
            },
            createScratchpadAction: { preferredWindowID in
                Self.createBlankScratchpad(
                    store: store,
                    preferredWindowID: preferredWindowID,
                    documentStore: webPanelRuntimeRegistry.scratchpadDocumentStore
                )
            },
            showScratchpadForCurrentSessionAction: { preferredWindowID in
                store.showScratchpadForCurrentSession(
                    preferredWindowID: preferredWindowID,
                    sessionRuntimeStore: sessionRuntimeStore,
                    documentStore: webPanelRuntimeRegistry.scratchpadDocumentStore
                )
            },
            createTaskAction: { [weak quickEntryController] in
                // After the palette closes and gives focus back, so the
                // panel opens as the key window.
                DispatchQueue.main.async {
                    quickEntryController?.present(prefill: .empty)
                }
            },
            newTaskShortcutProvider: { [weak quickEntryController] in
                quickEntryController?.shortcut
            },
            openManageConfigAction: { [store] originWindowID in
                Self.openManageConfig(store: store, preferredWindowID: originWindowID)
            },
            openTerminalProfilesConfigurationAction: { [store] originWindowID in
                Self.openTerminalProfilesConfiguration(store: store, preferredWindowID: originWindowID)
            },
            openAgentProfilesConfigurationAction: { [store] originWindowID in
                Self.openAgentProfilesConfiguration(store: store, preferredWindowID: originWindowID)
            },
            processWatchCommandController: processWatchCommandController
        )
        let commandPaletteUsageTracker = CommandPaletteUsageTracker(runtimePaths: runtimePaths)
        let commandPaletteController = CommandPaletteController(
            store: store,
            terminalRuntimeRegistry: terminalRuntimeRegistry,
            actions: commandPaletteActionHandler,
            agentCatalogStore: agentCatalogStore,
            terminalProfileStore: terminalProfileStore,
            profileShortcutRegistryProvider: {
                Self.makeProfileShortcutRegistry(
                    terminalProfiles: terminalProfileStore.catalog,
                    terminalProfilesFilePath: terminalProfileStore.fileURL.path,
                    agentProfiles: agentCatalogStore.catalog,
                    agentProfilesFilePath: agentCatalogStore.fileURL.path
                )
            },
            usageTracker: commandPaletteUsageTracker
        )
        self.commandPaletteController = commandPaletteController
        let createWorkspaceCommandController = CreateWorkspaceCommandController(
            store: store,
            preferredWindowIDProvider: preferredWorkspaceCommandWindowID
        )
        let closeWorkspaceCommandController = CloseWorkspaceCommandController(
            store: store,
            preferredWindowIDProvider: { currentToasttyKeyWindowID(in: store) }
        )
        let renameWorkspaceCommandController = RenameWorkspaceCommandController(
            store: store,
            preferredWindowIDProvider: preferredWorkspaceCommandWindowID
        )
        let workspaceTabCommandController = WorkspaceTabCommandController(
            store: store,
            sessionRuntimeStore: sessionRuntimeStore,
            preferredWindowIDProvider: preferredWorkspaceCommandWindowID
        )
        self.processWatchCommandController = processWatchCommandController
        let workspaceClosePanelCommandController = WindowCommandController(
            store: store,
            focusedPanelCommandController: focusedPanelCommandController,
            preferredWindowIDProvider: preferredWorkspaceCommandWindowID
        )
        fileSplitMenuBridge = FileSplitMenuBridge(
            splitLayoutCommandController: splitLayoutCommandController
        )
        fileCloseMenuBridge = FileCloseMenuBridge(
            windowCommandController: WindowCommandController(
                store: store,
                focusedPanelCommandController: focusedPanelCommandController,
                preferredWindowIDProvider: { currentToasttyKeyWindowID(in: store) }
            ),
            closeWorkspaceCommandController: closeWorkspaceCommandController
        )
        windowSplitMenuBridge = WindowSplitMenuBridge(
            splitLayoutCommandController: splitLayoutCommandController,
            preferredWindowIDProvider: { currentToasttyAppOwnedWindowID(in: store) }
        )
        workspaceMenuBridge = WorkspaceMenuBridge(
            windowCommandController: workspaceClosePanelCommandController,
            createWorkspaceCommandController: createWorkspaceCommandController,
            renameWorkspaceCommandController: renameWorkspaceCommandController,
            closeWorkspaceCommandController: closeWorkspaceCommandController,
            workspaceTabCommandController: workspaceTabCommandController,
            processWatchCommandController: processWatchCommandController
        )
        helpMenuBridge = HelpMenuBridge { [weak store] url in
            guard let store else { return }
            _ = AppURLRouter.open(
                url,
                preferredWindowID: currentToasttyWorkspaceCommandWindowID(in: store),
                appStore: store,
                requestLocalDocumentReveal: { panelID, lineNumber in
                    webPanelRuntimeRegistry.requestLocalDocumentReveal(panelID: panelID, lineNumber: lineNumber)
                }
            )
        }
        hiddenSystemMenuItemsBridge = HiddenSystemMenuItemsBridge()
        navigationMouseInterceptor = NavigationMouseInterceptor(
            store: store,
            isBlockingOverlayPresented: { [weak commandPaletteController] in
                commandPaletteController?.isPresented ?? false
            }
        )
        displayShortcutInterceptor = DisplayShortcutInterceptor(
            store: store,
            terminalRuntimeRegistry: terminalRuntimeRegistry,
            webPanelRuntimeRegistry: webPanelRuntimeRegistry,
            sessionRuntimeStore: sessionRuntimeStore,
            focusedPanelCommandController: focusedPanelCommandController,
            processWatchCommandController: processWatchCommandController,
            splitLayoutCommandController: splitLayoutCommandController,
            isCommandPalettePresented: { [weak commandPaletteController] in
                commandPaletteController?.isPresented ?? false
            },
            toggleCommandPalette: { [weak commandPaletteController] originWindowID in
                commandPaletteController?.toggle(originWindowID: originWindowID) ?? false
            },
            requestWorkspaceMerge: { workspaceID, mode in
                WorkspaceMergeController.live(store: store, sessionRuntimeStore: sessionRuntimeStore)
                    .requestMerge(workspaceID: workspaceID, mode: mode)
            }
        )
        _store = StateObject(wrappedValue: store)
        _agentCatalogStore = StateObject(wrappedValue: agentCatalogStore)
        _terminalProfileStore = StateObject(wrappedValue: terminalProfileStore)
        _sparkleUpdaterBridge = StateObject(
            wrappedValue: SparkleUpdaterBridge(startingUpdater: isInteractiveSession)
        )
        appWindowSceneCoordinator = AppWindowSceneCoordinator()
        _terminalRuntimeRegistry = StateObject(wrappedValue: terminalRuntimeRegistry)
        _webPanelRuntimeRegistry = StateObject(wrappedValue: webPanelRuntimeRegistry)
        _sessionRuntimeStore = StateObject(wrappedValue: sessionRuntimeStore)
        // A local, because the StateObject autoclosure cannot capture `self`.
        let remoteSessionLauncher = agentLaunchService
        let remoteSessionCloseController = SessionCloseController(
            store: store,
            sessionRuntimeStore: sessionRuntimeStore,
            focusedPanelCommandController: focusedPanelCommandController,
            terminalCloseAssessment: { [weak terminalRuntimeRegistry] panelID in
                terminalRuntimeRegistry?.terminalCloseConfirmationAssessment(panelID: panelID)
            },
            localDocumentCloseConfirmationState: { [weak webPanelRuntimeRegistry] panelID in
                webPanelRuntimeRegistry?.localDocumentCloseConfirmationState(panelID: panelID)
            }
        )
        let sessionExitController = SessionExitController(
            store: store,
            sessionRuntimeStore: sessionRuntimeStore,
            sessionCloseController: remoteSessionCloseController,
            sendText: { [weak terminalRuntimeRegistry] text, panelID in
                terminalRuntimeRegistry?.sendText(
                    text,
                    submit: true,
                    panelID: panelID,
                    focusPolicy: .preserveFirstResponder
                ) ?? false
            },
            claudeHasNativeDialog: { [weak terminalRuntimeRegistry] panelID in
                terminalRuntimeRegistry?.claudeHasNativeDialog(panelID: panelID) ?? false
            }
        )
        sessionRuntimeStore.sessionExitController = sessionExitController
        taskCoordinator.closeFinishedTaskSpace = { [weak store, weak sessionRuntimeStore] workspaceID, _ in
            store?.closeTaskSpaceFocusingNextActive(
                workspaceID: workspaceID,
                sessionRuntimeStore: sessionRuntimeStore
            ) ?? false
        }
        let taskSessions = LiveTaskSessions(
            sessionRuntimeStore: sessionRuntimeStore,
            closeController: remoteSessionCloseController,
            exitController: sessionExitController,
            sendText: { [weak terminalRuntimeRegistry] text, panelID in
                terminalRuntimeRegistry?.sendText(
                    text,
                    submit: true,
                    panelID: panelID,
                    focusPolicy: .preserveFirstResponder
                ) ?? false
            },
            deliverText: { [weak terminalRuntimeRegistry] text, panelID in
                terminalRuntimeRegistry?.sendTextResult(
                    text,
                    submit: true,
                    panelID: panelID,
                    focusPolicy: .preserveFirstResponder
                ) ?? .unavailable
            },
            claudeHasNativeDialog: { [weak terminalRuntimeRegistry] panelID in
                terminalRuntimeRegistry?.claudeHasNativeDialog(panelID: panelID) ?? false
            }
        )
        taskCoordinator.sessions = taskSessions
        taskCoordinator.coordinatorController = CoordinatorController(
            store: store,
            sessionRuntimeStore: sessionRuntimeStore,
            launcher: agentLaunchService,
            directoryURL: runtimePaths.coordinatorDirectoryURL,
            queueFileURL: runtimePaths.coordinatorQueueFileURL,
            workspaceFileURL: runtimePaths.coordinatorWorkspaceFileURL,
            configLoader: { try TasksConfigFile.load() },
            // The agent's terminal inherits this process's environment.
            trustFolder: { [weak agentCatalogStore] profileID, directory in
                await ClaudeFolderTrust.trustCoordinatorFolder(
                    directory,
                    profileID: profileID,
                    profileArgv: agentCatalogStore?.catalog.profile(id: profileID)?.argv ?? [],
                    environment: processEnvironment
                )
            },
            // The call `task send` uses: programmatic input, which closes a
            // prompt the iPhone holds open but is not the user's typing.
            deliverText: { [weak terminalRuntimeRegistry] text, panelID in
                terminalRuntimeRegistry?.sendTextResult(
                    text,
                    submit: true,
                    panelID: panelID,
                    focusPolicy: .preserveFirstResponder
                ) ?? .unavailable
            },
            promptState: { [weak terminalRuntimeRegistry] panelID in
                terminalRuntimeRegistry?.promptState(panelID: panelID) ?? .unavailable
            },
            managedAgentRestoreState: { [weak terminalRuntimeRegistry] panelID in
                terminalRuntimeRegistry?.managedAgentRestoreState(panelID: panelID) ?? .inactive
            },
            revealDocumentLine: { [weak webPanelRuntimeRegistry] panelID, lineNumber in
                webPanelRuntimeRegistry?.requestLocalDocumentReveal(panelID: panelID, lineNumber: lineNumber) ?? false
            },
            defaults: persistUserSettings ? ToasttyAppDefaults.current : nil,
            directSessionEnabled: { agent in
                CoordinatorDirectSessionSetting.isOn(for: agent, defaults: persistUserSettings ? ToasttyAppDefaults.current : nil)
            },
            terminalEnvironment: { [weak terminalRuntimeRegistry] panelID in
                terminalRuntimeRegistry?.baseLaunchEnvironment(panelID: panelID) ?? [:]
            }
        )
        // When the coordinator resumes as a direct session, its terminal
        // starts no agent of its own after a relaunch.
        terminalRuntimeRegistry.managedAgentRestoreVeto = { [weak taskCoordinator] panelID in
            taskCoordinator?.coordinatorController?.resumesAsDirectSession(panelID: panelID) ?? false
        }
        // Task changes and the coordinator's timer wake it from here on.
        if let coordinatorController = taskCoordinator.coordinatorController {
            taskWebhooks.attach(coordinator: coordinatorController)
            // When wake turns keep failing, a click on the notice opens
            // the coordinator.
            taskWebhooks.notifyUser = { [weak coordinatorController] title, body in
                let location = coordinatorController?.location
                Task {
                    await SystemNotificationSender.send(
                        title: title,
                        body: body,
                        workspaceID: location?.workspaceID,
                        panelID: location?.panelID
                    )
                }
            }
            // A wake turn the coordinator marked quiet ends without an
            // unread mark, a notification or a push.
            sessionRuntimeStore.isQuietTurnEnd = { [weak coordinatorController] sessionID in
                coordinatorController?.turnEndsQuietly(sessionID: sessionID) ?? false
            }
        }
        splitLayoutCommandController.coordinatorDock = taskCoordinator.coordinatorController
        // While a coordinator exists, quick entry sends to it.
        quickEntryController.coordinatorController = taskCoordinator.coordinatorController
        // A run without saved preferences, such as an automation run, asks
        // nothing.
        // The question is the What's new sheet, which also names tasks and
        // quick entry, and asks before Toastty takes the quick entry key.
        let whatsNewActions = WhatsNewSheetActions()
        let userDefaults = persistUserSettings ? ToasttyAppDefaults.current : nil
        if let coordinatorController = taskCoordinator.coordinatorController {
            coordinatorController.startOffer = CoordinatorStartOffer(
                controller: coordinatorController,
                store: store,
                defaults: userDefaults,
                coordinatorDirectoryURL: runtimePaths.coordinatorDirectoryURL,
                present: WhatsNewSheet.presenter(actions: whatsNewActions)
            )
        }
        QuickEntryShortcutAnswer.connect(
            quickEntryController,
            to: taskCoordinator.coordinatorController?.startOffer,
            defaults: userDefaults
        ) { [weak quickEntryController] in
            // As at launch, over the window in front. A window that cannot
            // show it now leaves it for the next window that gets the
            // keyboard.
            guard let windowID = currentToasttyWorkspaceCommandWindowID(in: store) else { return }
            quickEntryController?.presentLaunchMessageIfNeeded(
                windowID: windowID,
                present: Self.presentLaunchConfigurationWarning
            )
        }
        quickEntryController.loadShortcutAtLaunch()
        whatsNewActions.chooseDefaultShortcut = { allowed in
            QuickEntryShortcutAnswer.save(allowed, in: userDefaults)
        }
        // The sheet blocks its window, so the file opens in the user's text
        // editor, not in a panel behind the sheet. The key is read again
        // when the sheet gets its answer.
        whatsNewActions.openTasksConfiguration = { _ in
            if case .failure(let error) = ToasttyMenuActions.openTasksConfigurationResult(openExternally: Self.openInTextEditor) {
                TaskActions.presentFailure("Unable to Open tasks.toml", error.localizedDescription)
            }
        }
        let remoteAccessService = RemoteAccessService(
            store: store,
            annotationStyleStore: annotationStyleStore,
            taskBoard: taskBoard,
            sessionRuntimeStore: sessionRuntimeStore,
            terminalRuntimeRegistry: terminalRuntimeRegistry,
            runtimePaths: runtimePaths,
            sessionLauncher: remoteSessionLauncher,
            sessionCloseController: remoteSessionCloseController,
            sessionExitController: sessionExitController,
            taskCoordinator: taskCoordinator,
            quickEntryController: quickEntryController
        )
        self.remoteAccessService = remoteAccessService
        whatsNewActions.facts = { [weak taskBoard, weak remoteAccessService] in
            let quickEntry = (try? TasksConfigFile.load())?.quickEntry ?? TasksConfig.QuickEntry()
            return WhatsNewFacts(
                shortcut: quickEntry.isShortcutSet
                    ? .written(label: quickEntry.shortcut?.symbolLabel)
                    : .askForDefault(label: QuickEntryShortcut.default.symbolLabel),
                allowsDefaultShortcut: QuickEntryShortcutAnswer.saved(in: userDefaults) ?? true,
                hasTaskSpacesFromBefore: taskBoard?.items().contains { $0.record == nil } ?? false,
                hasPhoneWithTaskActions: remoteAccessService?.devices.contains(where: \.canActOnTasks) ?? false,
                oldExampleSkills: OldExampleSkills.included(in: userSkillCatalog.scan())
            )
        }
        // `task send` types through the same path.
        taskSessions.conversationAccess = remoteAccessService
        agentLaunchService.quotaRecoveryConversationAccess = remoteAccessService
        // The coordinator types through its agent's conversation, the path
        // a paired phone uses, so one prompt check covers every sender.
        if let coordinatorController = taskCoordinator.coordinatorController {
            coordinatorController.conversationAccess = remoteAccessService
            coordinatorController.directSessionHost = remoteAccessService
            coordinatorController.chat = CoordinatorChatModel(
                controller: coordinatorController,
                access: remoteAccessService,
                defaults: persistUserSettings ? ToasttyAppDefaults.current : nil
            )
            // Keyboard focus meant for the terminal under the chat goes to
            // the chat's composer, and Show Terminal gives it back.
            coordinatorController.connectKeyboard(to: terminalRuntimeRegistry)
            coordinatorController.scratchpadDocuments = webPanelRuntimeRegistry.scratchpadDocumentStore
            focusedPanelCommandController.closePreviewOverWorkspace = { [weak coordinatorController, weak store] workspaceID in
                guard let windowID = store?.state.workspaceSelection(containingWorkspaceID: workspaceID)?.windowID,
                      store?.selectedWorkspaceID(in: windowID) == workspaceID else { return false }
                return coordinatorController?.closeScratchpadPreview(windowID: windowID) ?? false
            }
        }
        // The quick entry Agent picker offers the models the iPhone's
        // start-session screen offers.
        quickEntryController.recentModels = { [weak remoteAccessService] provider in
            remoteAccessService?.recentModels(for: provider) ?? []
        }
        _annotationStyleStore = StateObject(wrappedValue: annotationStyleStore)
        automationLifecycle = bootstrap.automationLifecycle
        allowsGettingStartedAutoPresentation = GettingStartedEligibility.allowsAutoPresentation(
            usesPersistentPreferences: persistUserSettings,
            setupFootprint: initialGettingStartedSetupFootprint
        )
        disableAnimations = bootstrap.disableAnimations
        self.runtimePaths = runtimePaths
        agentLaunchSocketPath = socketPath
        agentLaunchCLIExecutablePath = cliExecutablePath
        agentLaunchShimExecutablePath = agentShimExecutablePath
        self.agentHookDispatcher = agentHookDispatcher
        self.codexProcessPathStore = codexProcessPathStore
        self.managedAgentResolutionContextStore = managedAgentResolutionContextStore

        if let layoutPersistenceContext = bootstrap.layoutPersistenceContext {
            let coordinator = WorkspaceLayoutPersistenceCoordinator(context: layoutPersistenceContext)
            workspaceLayoutPersistenceObserverToken = store.addActionAppliedObserver { [weak coordinator] action, previousState, nextState in
                coordinator?.handleAppliedAction(
                    action,
                    previousState: previousState,
                    nextState: nextState
                )
            }
            workspaceLayoutPersistenceCoordinator = coordinator
            taskCoordinator.flushLayout = { [weak store, weak coordinator] in
                guard let store else { return }
                coordinator?.flushCurrentState(store.state, reason: "task_setup")
            }
            workspaceLayoutDisplayDiagnosticsObserver = WorkspaceLayoutDisplayDiagnosticsObserver(
                persistenceProfileID: layoutPersistenceContext.profileID
            )
            appTerminationObserver = AppTerminationObserver { [weak store, weak coordinator] in
                guard let store, let coordinator else { return }
                coordinator.flushCurrentState(store.state, reason: "application_will_terminate")
            }
        } else {
            workspaceLayoutPersistenceCoordinator = nil
            workspaceLayoutPersistenceObserverToken = nil
            workspaceLayoutDisplayDiagnosticsObserver = nil
            appTerminationObserver = nil
        }

        do {
            automationSocketServer = try AutomationSocketServer(
                socketPath: socketPath,
                automationConfig: bootstrap.automationConfig,
                publishesDiscoveryRecord: true,
                store: store,
                terminalRuntimeRegistry: terminalRuntimeRegistry,
                webPanelRuntimeRegistry: webPanelRuntimeRegistry,
                sessionRuntimeStore: sessionRuntimeStore,
                focusedPanelCommandController: focusedPanelCommandController,
                agentLaunchService: agentLaunchService,
                annotationStyleStore: annotationStyleStore,
                inactiveAnnotationUsageCountsProvider: inactiveAnnotationUsageCountsProvider,
                taskCoordinator: taskCoordinator,
                reloadConfigurationAction: {
                    Self.reloadConfiguration(
                        store: store,
                        agentCatalogStore: agentCatalogStore,
                        terminalProfileStore: terminalProfileStore,
                        runtimePaths: runtimePaths,
                        agentLaunchSocketPath: socketPath,
                        agentLaunchCLIExecutablePath: cliExecutablePath,
                        agentLaunchShimExecutablePath: agentShimExecutablePath,
                        codexProcessPathStore: codexProcessPathStore,
                        managedAgentResolutionContextStore: managedAgentResolutionContextStore,
                        terminalRuntimeRegistry: terminalRuntimeRegistry,
                        agentHookDispatcher: agentHookDispatcher,
                        quickEntryController: quickEntryController
                    )
                }
            )
            automationStartupError = nil
        } catch {
            automationSocketServer = nil
            automationStartupError = "Automation socket startup failed: \(error.localizedDescription)"
            if let messageData = ("toastty automation error: \(automationStartupError ?? "unknown")\n").data(using: .utf8) {
                FileHandle.standardError.write(messageData)
            }
        }

        appLifecycleDelegate.configureMenuBridges(
            fileSplitMenuBridge: fileSplitMenuBridge,
            fileCloseMenuBridge: fileCloseMenuBridge,
            windowSplitMenuBridge: windowSplitMenuBridge,
            workspaceMenuBridge: workspaceMenuBridge,
            helpMenuBridge: helpMenuBridge,
            hiddenSystemMenuItemsBridge: hiddenSystemMenuItemsBridge
        )
        appLifecycleDelegate.configureStore(store)
        appLifecycleDelegate.configureTerminalRuntimeRegistry(terminalRuntimeRegistry)
        appLifecycleDelegate.configureWebPanelRuntimeRegistry(webPanelRuntimeRegistry)
        Self.scheduleCodexIntegrationMaintenanceIfNeeded(automationConfig: bootstrap.automationConfig)
    }

    private static func scheduleCodexIntegrationMaintenanceIfNeeded(
        automationConfig: AutomationConfig?
    ) {
        guard automationConfig == nil else { return }

        Task.detached(priority: .utility) {
            do {
                guard let result = try CodexStatusHookInstaller().performAutomaticMaintenanceIfNeeded() else {
                    return
                }
                ToasttyLog.info(
                    "Automatically maintained the Codex integration forwarder",
                    category: .bootstrap,
                    metadata: [
                        "hooks_file": result.status.hooksFileURL.path,
                        "forwarder_script": result.status.forwarderScriptURL.path,
                        "hooks_file_changed": result.hooksFileChanged ? "true" : "false",
                        "forwarder_script_changed": result.forwarderScriptChanged ? "true" : "false",
                        "status": result.status.state.rawValue,
                    ]
                )
            } catch {
                ToasttyLog.warning(
                    "Failed automatic Codex status hook maintenance",
                    category: .bootstrap,
                    metadata: [
                        "error": error.localizedDescription,
                    ]
                )
            }
        }
    }

    private static func refreshManagedShellIntegrationSnippetIfInstalled(processInfo: ProcessInfo) {
        do {
            // Keep the managed snippet in sync for users who already opted into
            // shell integration, but do not touch login shell files here.
            _ = try ProfileShellIntegrationInstaller(
                environment: processInfo.environment
            ).refreshManagedSnippetIfInstalled()
        } catch {
            ToasttyLog.warning(
                "Failed to refresh managed shell integration snippet",
                category: .bootstrap,
                metadata: [
                    "error": error.localizedDescription,
                ]
            )
        }
    }

    /// Excludes both shim directories: the installed one returned by shim
    /// synchronization and the compatibility one, since either can shadow the real
    /// binary on the launch PATH.
    private static func makeManagedAgentResolutionContext(
        processEnvironment: [String: String],
        agentBasePath: String?,
        runtimePaths: ToasttyRuntimePaths,
        installedShimDirectoryPath: String?
    ) -> ManagedAgentResolutionContext {
        var environment = processEnvironment
        if let agentBasePath {
            environment[ToasttyLaunchContextEnvironment.agentBasePathKey] = agentBasePath
        }
        return ManagedAgentResolutionContext(
            environment: environment,
            shimDirectoryPaths: [
                installedShimDirectoryPath,
                runtimePaths.agentShimDirectoryURL.path,
            ]
        )
    }

    private static func synchronizeManagedAgentCommandShims(
        enabled: Bool,
        runtimePaths: ToasttyRuntimePaths,
        agentProfiles: AgentCatalog,
        helperExecutablePath: String?,
        cliExecutablePath: String?
    ) throws -> String? {
        let managedDirectoryURL = managedAgentCommandShimDirectoryURL(
            runtimePaths: runtimePaths,
            helperExecutablePath: helperExecutablePath
        )
        // Terminals get this directory first on PATH, so `toastty` there is
        // the CLI that the shipped skills run. A runtime-isolated instance
        // directory already holds its own copy of the CLI.
        let installation = try AgentCommandShimInstaller(
            runtimePaths: runtimePaths,
            installationDirectoryURL: managedDirectoryURL,
            managedCommandNames: ManagedAgentCommandResolver.shimCommandNames(for: agentProfiles),
            helperExecutablePathProvider: { helperExecutablePath },
            cliExecutablePathProvider: { cliExecutablePath }
        )
            .syncInstallation(enabled: enabled)
        let compatibilityDirectoryURL = runtimePaths.agentShimDirectoryURL.standardizedFileURL
        if managedDirectoryURL.standardizedFileURL != compatibilityDirectoryURL {
            let compatibilityHelperPath = compatibilityDirectoryURL
                .appendingPathComponent("toastty-agent-shim", isDirectory: false)
                .path
            do {
                _ = try AgentCommandShimInstaller(
                    runtimePaths: runtimePaths,
                    installationDirectoryURL: compatibilityDirectoryURL,
                    managedCommandNames: ManagedAgentCommandResolver.shimCommandNames(for: agentProfiles),
                    helperExecutablePathProvider: { compatibilityHelperPath }
                ).syncInstallation(enabled: enabled)
            } catch {
                ToasttyLog.warning(
                    "Failed to refresh compatibility agent command shims",
                    category: .bootstrap,
                    metadata: [
                        "directory": compatibilityDirectoryURL.path,
                        "enabled": enabled ? "true" : "false",
                        "error": error.localizedDescription,
                    ]
                )
            }
        }
        return installation?.directoryURL.path
    }

    nonisolated static func managedAgentCommandShimDirectoryURL(
        runtimePaths: ToasttyRuntimePaths,
        helperExecutablePath: String?
    ) -> URL {
        let fallbackURL = runtimePaths.agentShimDirectoryURL.standardizedFileURL
        let normalizedHelperPath = helperExecutablePath?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard runtimePaths.isRuntimeHomeEnabled,
              let normalizedHelperPath,
              normalizedHelperPath.isEmpty == false else {
            return fallbackURL
        }

        let directoryURL = URL(fileURLWithPath: normalizedHelperPath)
            .standardizedFileURL
            .deletingLastPathComponent()
        let instancesRootURL = runtimePaths.managedAgentHelperInstancesDirectoryURL.standardizedFileURL
        let instanceName = directoryURL.lastPathComponent
        guard directoryURL.deletingLastPathComponent() == instancesRootURL,
              instanceName.hasPrefix("instance-"),
              UUID(uuidString: String(instanceName.dropFirst("instance-".count))) != nil else {
            return fallbackURL
        }
        return directoryURL
    }

    nonisolated static func baseLaunchEnvironment(
        panelID: UUID,
        runtimePaths: ToasttyRuntimePaths,
        socketPath: String,
        cliExecutablePath: String?,
        appResourcesPath: String?,
        shimDirectoryPath: String?,
        basePath: String?,
        agentBasePath: String?
    ) -> [String: String] {
        let paneJournalFilePath = runtimePaths.paneJournalFileURL(for: panelID).path
        var environment: [String: String] = [
            ToasttyLaunchContextEnvironment.panelIDKey: panelID.uuidString,
            ToasttyLaunchContextEnvironment.socketPathKey: socketPath,
            ToasttyLaunchContextEnvironment.paneJournalFileKey: paneJournalFilePath,
        ]
        if let cliExecutablePath {
            environment[ToasttyLaunchContextEnvironment.cliPathKey] = cliExecutablePath
        }
        if let appResourcesPath {
            environment[ToasttyLaunchContextEnvironment.appResourcesPathKey] = appResourcesPath
        }
        if let agentBasePath {
            environment[ToasttyLaunchContextEnvironment.agentBasePathKey] = agentBasePath
        }
        if let shimDirectoryPath {
            environment[ToasttyLaunchContextEnvironment.agentShimDirectoryKey] = shimDirectoryPath
            environment["PATH"] = AgentCommandShimInstaller.pathValue(
                prepending: shimDirectoryPath,
                to: basePath
            )
        }
        return environment
    }

    private static func configureBaseLaunchEnvironmentProvider(
        terminalRuntimeRegistry: TerminalRuntimeRegistry,
        runtimePaths: ToasttyRuntimePaths,
        socketPath: String,
        cliExecutablePath: String?,
        shimDirectoryPath: String?,
        basePath: String?,
        agentBasePath: String?
    ) {
        let launchPath = shimDirectoryPath.map {
            AgentCommandShimInstaller.pathValue(prepending: $0, to: basePath)
        } ?? basePath
        let appResourcesPath = Bundle.main.resourceURL?.path
        ToasttyLog.info(
            "Configured terminal launch context environment",
            category: .bootstrap,
            metadata: [
                "socket_path": socketPath,
                "cli_path": cliExecutablePath ?? "none",
                "cli_path_present": cliExecutablePath == nil ? "false" : "true",
                "app_resources_path": appResourcesPath ?? "none",
                "app_resources_path_present": appResourcesPath == nil ? "false" : "true",
                "agent_shim_directory": shimDirectoryPath ?? "none",
                "agent_shim_directory_present": shimDirectoryPath == nil ? "false" : "true",
                "agent_base_path_present": agentBasePath == nil ? "false" : "true",
                "legacy_pane_history_directory": runtimePaths.paneHistoryDirectoryURL.path,
                "pane_journal_directory": runtimePaths.paneJournalDirectoryURL.path,
                "path_starts_with_shim_directory": pathStartsWithDirectory(
                    launchPath,
                    directoryPath: shimDirectoryPath
                ) ? "true" : "false",
                "path_contains_shim_directory": pathContainsDirectory(
                    launchPath,
                    directoryPath: shimDirectoryPath
                ) ? "true" : "false",
                "path_sample": pathEntriesSample(launchPath),
                "agent_base_path_sample": pathEntriesSample(agentBasePath),
            ]
        )
        terminalRuntimeRegistry.setBaseLaunchEnvironmentProvider { panelID in
            baseLaunchEnvironment(
                panelID: panelID,
                runtimePaths: runtimePaths,
                socketPath: socketPath,
                cliExecutablePath: cliExecutablePath,
                appResourcesPath: appResourcesPath,
                shimDirectoryPath: shimDirectoryPath,
                basePath: basePath,
                agentBasePath: agentBasePath
            )
        }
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

    private static func normalizedPathEntries(_ path: String?) -> [String] {
        guard let path else {
            return []
        }
        return path
            .split(separator: ":")
            .map(String.init)
            .filter { $0.isEmpty == false }
    }

    var body: some Scene {
        WindowGroup(id: AppWindowSceneID.value) {
            AppWindowSceneHostView(
                store: store,
                agentCatalogStore: agentCatalogStore,
                terminalProfileStore: terminalProfileStore,
                terminalRuntimeRegistry: terminalRuntimeRegistry,
                webPanelRuntimeRegistry: webPanelRuntimeRegistry,
                sessionRuntimeStore: sessionRuntimeStore,
                annotationStyleStore: annotationStyleStore,
                taskCoordinator: taskCoordinator,
                profileShortcutRegistry: profileShortcutRegistry,
                focusedPanelCommandController: focusedPanelCommandController,
                agentLaunchService: agentLaunchService,
                openAgentProfilesConfigurationResult: openAgentProfilesConfigurationResult,
                openKeyboardShortcutsReferenceResult: openKeyboardShortcutsReferenceResult,
                toggleCommandPalette: { originWindowID in
                    _ = commandPaletteController.toggle(originWindowID: originWindowID)
                },
                presentCommandPalette: { originWindowID, initialQuery in
                    _ = commandPaletteController.present(originWindowID: originWindowID, initialQuery: initialQuery)
                },
                sceneCoordinator: appWindowSceneCoordinator,
                automationLifecycle: automationLifecycle,
                automationStartupError: automationStartupError,
                allowsGettingStartedAutoPresentation: allowsGettingStartedAutoPresentation,
                disableAnimations: disableAnimations,
                presentLaunchMessages: { [quickEntryController] windowID in
                    quickEntryController.presentLaunchMessageIfNeeded(
                        windowID: windowID,
                        present: Self.presentLaunchConfigurationWarning
                    )
                }
            )
            .frame(minWidth: 980, minHeight: 620)
            .onAppear {
                appLifecycleDelegate.sceneDidAppear()
            }
        }
        .windowStyle(.hiddenTitleBar)
        .commands {
            ToasttyCommandMenus(
                store: store,
                agentCatalogStore: agentCatalogStore,
                terminalProfileStore: terminalProfileStore,
                terminalRuntimeRegistry: terminalRuntimeRegistry,
                webPanelRuntimeRegistry: webPanelRuntimeRegistry,
                sessionRuntimeStore: sessionRuntimeStore,
                quickEntryController: quickEntryController,
                profileShortcutRegistry: profileShortcutRegistry,
                focusedPanelCommandController: focusedPanelCommandController,
                processWatchCommandController: processWatchCommandController,
                agentLaunchService: agentLaunchService,
                terminalProfilesMenuController: terminalProfilesMenuController,
                canCheckForUpdates: sparkleUpdaterBridge.canCheckForUpdates,
                checkForUpdates: sparkleUpdaterBridge.checkForUpdates,
                supportsConfigurationReload: supportsConfigurationReload,
                reloadConfiguration: reloadConfiguration,
                openManageConfig: openManageConfig,
                openConfigReference: openConfigReference,
                openAgentProfilesConfiguration: openAgentProfilesConfiguration,
                openLocalDocumentFile: { preferredWindowID in
                    self.openLocalDocumentFile(
                        preferredWindowID: preferredWindowID,
                        placement: store.localDocumentRoutingPreferences.openingPlacement.webPanelPlacement
                    )
                },
                openLocalDocumentFileInTab: { preferredWindowID in
                    self.openLocalDocumentFile(
                        preferredWindowID: preferredWindowID,
                        placement: WebPanelPlacement.newTab
                    )
                },
                openLocalDocumentFileInSplit: { preferredWindowID in
                    self.openLocalDocumentFile(
                        preferredWindowID: preferredWindowID,
                        placement: WebPanelPlacement.splitRight
                    )
                }
            )
        }

        Window("Remote Access", id: RemoteAccessWindowSceneID.value) {
            RemoteAccessSettingsView(service: remoteAccessService)
        }
        .windowResizability(.contentSize)
        .defaultSize(width: 540, height: 600)
    }

    private var supportsConfigurationReload: Bool {
        true
    }

    @MainActor
    private func reloadConfiguration() {
        Self.reloadConfiguration(
            store: store,
            agentCatalogStore: agentCatalogStore,
            terminalProfileStore: terminalProfileStore,
            runtimePaths: runtimePaths,
            agentLaunchSocketPath: agentLaunchSocketPath,
            agentLaunchCLIExecutablePath: agentLaunchCLIExecutablePath,
            agentLaunchShimExecutablePath: agentLaunchShimExecutablePath,
            codexProcessPathStore: codexProcessPathStore,
            managedAgentResolutionContextStore: managedAgentResolutionContextStore,
            terminalRuntimeRegistry: terminalRuntimeRegistry,
            agentHookDispatcher: agentHookDispatcher,
            quickEntryController: quickEntryController
        )
    }

    @MainActor
    private static func isRunningUnderXCTest(_ environment: [String: String]) -> Bool {
        environment["XCTestConfigurationFilePath"] != nil
            || environment["XCTestBundlePath"] != nil
            || environment["XCTestSessionIdentifier"] != nil
    }

    private static func reloadConfiguration(
        store: AppStore,
        agentCatalogStore: AgentCatalogStore,
        terminalProfileStore: TerminalProfileStore,
        runtimePaths: ToasttyRuntimePaths,
        agentLaunchSocketPath: String,
        agentLaunchCLIExecutablePath: String?,
        agentLaunchShimExecutablePath: String?,
        codexProcessPathStore: CodexProcessPathStore,
        managedAgentResolutionContextStore: ManagedAgentResolutionContextStore,
        terminalRuntimeRegistry: TerminalRuntimeRegistry,
        agentHookDispatcher: AgentHookDispatcher,
        quickEntryController: QuickEntryController
    ) {
        var failureMessages: [String] = []
        var warningMessages: [String] = []

        if let quickEntryMessage = quickEntryController.reloadShortcut() {
            warningMessages.append(quickEntryMessage)
        }

        switch agentCatalogStore.reload() {
        case .success:
            break
        case .failure(let error):
            failureMessages.append(error.localizedDescription)
        }

        switch terminalProfileStore.reload() {
        case .success:
            break
        case .failure(let error):
            failureMessages.append(error.localizedDescription)
        }

        let toasttyConfig = ToasttyConfigStore.load()
        store.setURLRoutingPreferences(toasttyConfig.urlRoutingPreferences)
        store.setLocalDocumentRoutingPreferences(toasttyConfig.localDocumentRoutingPreferences)
        // Only newly enqueued hook events observe the reloaded path; queued
        // and running invocations drain with their captured path.
        agentHookDispatcher.updateScriptPath(toasttyConfig.agentHookScriptPath)
        if let agentHookIssue = AgentHookDispatcher.configuredScriptPathIssue(
            toasttyConfig.agentHookScriptPath
        ) {
            warningMessages.append(agentHookIssue)
        }
        let resolvedAgentBasePath = ManagedAgentBasePathResolver(
            environment: ProcessInfo.processInfo.environment,
            fallbackPath: nil
        ).resolve()
        codexProcessPathStore.update(
            ManagedAgentPathResolver.sanitizedMergedPath(
                preferredPath: resolvedAgentBasePath,
                fallbackPath: ProcessInfo.processInfo.environment["PATH"],
                excludedDirectoryPaths: [runtimePaths.agentShimDirectoryURL.path]
            )
        )
        quickEntryController.invalidateCodexModels()
        do {
            let shimDirectoryPath = try Self.synchronizeManagedAgentCommandShims(
                enabled: toasttyConfig.enableAgentCommandShims,
                runtimePaths: runtimePaths,
                agentProfiles: agentCatalogStore.catalog,
                helperExecutablePath: agentLaunchShimExecutablePath,
                cliExecutablePath: agentLaunchCLIExecutablePath
            )
            managedAgentResolutionContextStore.update(
                Self.makeManagedAgentResolutionContext(
                    processEnvironment: ProcessInfo.processInfo.environment,
                    agentBasePath: resolvedAgentBasePath,
                    runtimePaths: runtimePaths,
                    installedShimDirectoryPath: shimDirectoryPath
                )
            )
            Self.configureBaseLaunchEnvironmentProvider(
                terminalRuntimeRegistry: terminalRuntimeRegistry,
                runtimePaths: runtimePaths,
                socketPath: agentLaunchSocketPath,
                cliExecutablePath: agentLaunchCLIExecutablePath,
                shimDirectoryPath: shimDirectoryPath,
                basePath: ProcessInfo.processInfo.environment["PATH"],
                agentBasePath: resolvedAgentBasePath
            )
        } catch {
            failureMessages.append("Failed to update managed agent command shims: \(error.localizedDescription)")
            Self.configureBaseLaunchEnvironmentProvider(
                terminalRuntimeRegistry: terminalRuntimeRegistry,
                runtimePaths: runtimePaths,
                socketPath: agentLaunchSocketPath,
                cliExecutablePath: agentLaunchCLIExecutablePath,
                shimDirectoryPath: nil,
                basePath: ProcessInfo.processInfo.environment["PATH"],
                agentBasePath: resolvedAgentBasePath
            )
        }
        Self.applyConfiguredDefaultTerminalProfile(
            to: store,
            terminalProfileCatalog: terminalProfileStore.catalog,
            configuredDefaultTerminalProfileID: toasttyConfig.defaultTerminalProfileID,
            source: "reload"
        )

        #if TOASTTY_HAS_GHOSTTY_KIT
        let runtimeManager = GhosttyRuntimeManager.shared
        if runtimeManager.reloadConfiguration() {
            Self.applyToasttyTerminalFontState(
                to: store,
                toasttyConfig: toasttyConfig,
                legacyTerminalFontSizePoints: nil,
                ghosttyConfiguredTerminalFontPoints: runtimeManager.configuredTerminalFontPoints
            )
        } else {
            failureMessages.append("Failed to reload embedded Ghostty configuration.")
            Self.applyToasttyTerminalFontState(
                to: store,
                toasttyConfig: toasttyConfig,
                legacyTerminalFontSizePoints: nil,
                ghosttyConfiguredTerminalFontPoints: runtimeManager.configuredTerminalFontPoints
            )
        }
        #else
        Self.applyToasttyTerminalFontState(
            to: store,
            toasttyConfig: toasttyConfig,
            legacyTerminalFontSizePoints: nil,
            ghosttyConfiguredTerminalFontPoints: nil
        )
        #endif

        let resolvedProfileShortcutRegistry = Self.makeProfileShortcutRegistry(
            terminalProfiles: terminalProfileStore.catalog,
            terminalProfilesFilePath: terminalProfileStore.fileURL.path,
            agentProfiles: agentCatalogStore.catalog,
            agentProfilesFilePath: agentCatalogStore.fileURL.path
        )
        warningMessages.append(contentsOf: resolvedProfileShortcutRegistry.warningMessages)
        Self.logProfileShortcutWarnings(warningMessages)

        guard failureMessages.isEmpty == false || warningMessages.isEmpty == false else { return }

        // The socket's config.reload reaches here in a main-actor job, so
        // the alert opens in its turn instead of holding the main queue.
        ModalDialogQueue.show(makeConfigurationAlert(
            title: failureMessages.isEmpty ? "Configuration Reload Warnings" : "Unable to Reload Configuration",
            messages: failureMessages + warningMessages,
            style: failureMessages.isEmpty ? .informational : .warning
        ))
    }

    /// The alert that lists what reading the configuration found, after
    /// Reload Configuration and at launch.
    private static func makeConfigurationAlert(
        title: String,
        messages: [String],
        style: NSAlert.Style
    ) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = messages.joined(separator: "\n")
        alert.alertStyle = style
        alert.addButton(withTitle: "OK")
        return alert
    }

    /// Shows what reading the configuration at launch found, as a sheet
    /// over the window, so restored terminals and agents carry on while it
    /// shows. Returns false when the window cannot show a sheet now.
    @MainActor
    static func presentLaunchConfigurationWarning(windowID: UUID, message: String) -> Bool {
        guard let window = AgentLaunchUI.window(for: windowID), window.attachedSheet == nil else { return false }
        let alert = makeConfigurationAlert(title: "Configuration Warnings", messages: [message], style: .informational)
        alert.window.setAccessibilityIdentifier("configuration.launch-warnings")
        alert.beginSheetModal(for: window)
        return true
    }

    nonisolated private static func resolveCodexProcessPath(
        environment: [String: String],
        agentShimDirectoryPath: String
    ) -> String? {
        let resolvedAgentBasePath = ManagedAgentBasePathResolver(
            environment: environment,
            fallbackPath: nil
        ).resolve()
        return ManagedAgentPathResolver.sanitizedMergedPath(
            preferredPath: resolvedAgentBasePath,
            fallbackPath: environment["PATH"],
            excludedDirectoryPaths: [agentShimDirectoryPath]
        )
    }

    @MainActor
    private func openAgentProfilesConfiguration() {
        Self.openAgentProfilesConfiguration(
            store: store,
            preferredWindowID: currentToasttyWorkspaceCommandWindowID(in: store)
        )
    }

    @MainActor
    @discardableResult
    /// Opens a file in the app macOS uses for it, or in TextEdit when no
    /// app is set for its type, such as `.toml`.
    private static func openInTextEditor(_ url: URL) -> Bool {
        let workspace = NSWorkspace.shared
        guard let editor = workspace.urlForApplication(toOpen: url)
            ?? workspace.urlForApplication(withBundleIdentifier: "com.apple.TextEdit") else { return false }
        workspace.open([url], withApplicationAt: editor, configuration: NSWorkspace.OpenConfiguration())
        return true
    }

    private static func openAgentProfilesConfiguration(
        store: AppStore,
        preferredWindowID: UUID?
    ) -> Bool {
        switch ToasttyMenuActions.openAgentProfilesConfigurationResult(
            openManagedLocalDocument: { fileURL, format in
                openManagedLocalDocumentInToastty(
                    store: store,
                    fileURL: fileURL,
                    format: format,
                    preferredWindowID: preferredWindowID
                )
            }
        ) {
        case .success:
            return true
        case .failure(let error):
            let alert = NSAlert()
            alert.messageText = "Unable to Open Agent Profiles"
            alert.informativeText = error.localizedDescription
            alert.alertStyle = .warning
            alert.addButton(withTitle: "OK")
            alert.runModal()
            return false
        }
    }

    @MainActor
    private func openAgentProfilesConfigurationResult() -> Result<Void, ToasttyMenuActionError> {
        ToasttyMenuActions.openAgentProfilesConfigurationResult(
            openManagedLocalDocument: { [store] fileURL, format in
                openManagedLocalDocumentInToastty(
                    store: store,
                    fileURL: fileURL,
                    format: format,
                    preferredWindowID: currentToasttyWorkspaceCommandWindowID(in: store)
                )
            }
        )
    }

    @MainActor
    private func openKeyboardShortcutsReferenceResult() -> Result<Void, ToasttyMenuActionError> {
        ToasttyMenuActions.openKeyboardShortcutsReferenceResult(
            runtimePaths: runtimePaths,
            openURL: { [store] url in
                AppURLRouter.open(
                    url,
                    preferredWindowID: currentToasttyWorkspaceCommandWindowID(in: store),
                    appStore: store,
                    requestLocalDocumentReveal: { [weak webPanelRuntimeRegistry] panelID, lineNumber in
                        webPanelRuntimeRegistry?.requestLocalDocumentReveal(panelID: panelID, lineNumber: lineNumber) ?? false
                    }
                )
            }
        )
    }

    @MainActor
    private func openManageConfig() {
        Self.openManageConfig(
            store: store,
            preferredWindowID: currentToasttyWorkspaceCommandWindowID(in: store)
        )
    }

    @MainActor
    @discardableResult
    private static func openManageConfig(
        store: AppStore,
        preferredWindowID: UUID?
    ) -> Bool {
        switch ToasttyMenuActions.openToasttyConfigResult(
            openManagedLocalDocument: { fileURL, format in
                openManagedLocalDocumentInToastty(
                    store: store,
                    fileURL: fileURL,
                    format: format,
                    preferredWindowID: preferredWindowID
                )
            }
        ) {
        case .success:
            return true
        case .failure(let error):
            let alert = NSAlert()
            alert.messageText = "Unable to Open Config"
            alert.informativeText = error.localizedDescription
            alert.alertStyle = .warning
            alert.addButton(withTitle: "OK")
            alert.runModal()
            return false
        }
    }

    @MainActor
    @discardableResult
    private static func openTerminalProfilesConfiguration(
        store: AppStore,
        preferredWindowID: UUID?
    ) -> Bool {
        switch ToasttyMenuActions.openTerminalProfilesConfigurationResult(
            openManagedLocalDocument: { fileURL, format in
                openManagedLocalDocumentInToastty(
                    store: store,
                    fileURL: fileURL,
                    format: format,
                    preferredWindowID: preferredWindowID
                )
            }
        ) {
        case .success:
            return true
        case .failure(let error):
            let alert = NSAlert()
            alert.messageText = "Unable to Open Terminal Profiles"
            alert.informativeText = error.localizedDescription
            alert.alertStyle = .warning
            alert.addButton(withTitle: "OK")
            alert.runModal()
            return false
        }
    }

    @MainActor
    private func openConfigReference() {
        switch ToasttyMenuActions.openConfigReferenceResult(
            openManagedLocalDocument: { [store] fileURL, format in
                openManagedLocalDocumentInToastty(
                    store: store,
                    fileURL: fileURL,
                    format: format,
                    preferredWindowID: currentToasttyWorkspaceCommandWindowID(in: store)
                )
            }
        ) {
        case .success:
            return
        case .failure(let error):
            let alert = NSAlert()
            alert.messageText = "Unable to Open Config Reference"
            alert.informativeText = error.localizedDescription
            alert.alertStyle = .warning
            alert.addButton(withTitle: "OK")
            alert.runModal()
        }
    }

    @MainActor
    @discardableResult
    private func openLocalDocumentFile(preferredWindowID: UUID?, placement: WebPanelPlacement) -> Bool {
        Self.openLocalDocumentFile(
            store: store,
            preferredWindowID: preferredWindowID,
            placement: placement
        )
    }

    @MainActor
    @discardableResult
    private static func openLocalDocumentFile(
        store: AppStore,
        preferredWindowID: UUID?,
        placement: WebPanelPlacement
    ) -> Bool {
        let preferredDirectoryURL = store.preferredLocalDocumentOpenDirectoryURL(
            preferredWindowID: preferredWindowID
        )
        guard let fileURL = LocalDocumentOpenPanel.chooseFile(
            title: localDocumentOpenTitle(for: placement),
            directoryURL: preferredDirectoryURL
        ) else {
            return false
        }

        let normalizedFilePath = fileURL.standardizedFileURL.resolvingSymlinksInPath().path
        let didOpen = store.createLocalDocumentPanelFromCommand(
            preferredWindowID: preferredWindowID,
            request: LocalDocumentPanelCreateRequest(
                filePath: normalizedFilePath,
                placementOverride: placement
            )
        )

        guard didOpen == false else { return true }

        let alert = NSAlert()
        alert.messageText = "Unable to Open Local File"
        alert.informativeText = "Toastty couldn't open \(normalizedFilePath) in the current workspace."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")
        alert.runModal()
        return false
    }

    @MainActor
    @discardableResult
    private static func createBlankScratchpad(
        store: AppStore,
        preferredWindowID: UUID?,
        documentStore: ScratchpadDocumentStore
    ) -> Bool {
        guard let workspaceID = store.commandSelection(preferredWindowID: preferredWindowID)?.workspace.id else {
            return false
        }

        do {
            _ = try store.createBlankScratchpadPanel(
                workspaceID: workspaceID,
                documentStore: documentStore
            )
            return true
        } catch {
            NSLog("Blank Scratchpad creation failed: \(error.localizedDescription)")
            return false
        }
    }

    private static func localDocumentOpenTitle(for placement: WebPanelPlacement) -> String {
        switch placement {
        case .rightPanel:
            return "Open Local File"
        case .newTab:
            return "Open Local File in Tab"
        case .splitRight:
            return "Open Local File in Split"
        }
    }

    @MainActor
    private static func applyInitialToasttyConfigState(
        to store: AppStore,
        terminalProfileCatalog: TerminalProfileCatalog,
        toasttyConfig: ToasttyConfig,
        legacyTerminalFontSizePoints: Double?
    ) {
        store.setURLRoutingPreferences(toasttyConfig.urlRoutingPreferences)
        store.setLocalDocumentRoutingPreferences(toasttyConfig.localDocumentRoutingPreferences)
        applyConfiguredDefaultTerminalProfile(
            to: store,
            terminalProfileCatalog: terminalProfileCatalog,
            configuredDefaultTerminalProfileID: toasttyConfig.defaultTerminalProfileID,
            source: "startup"
        )

        #if TOASTTY_HAS_GHOSTTY_KIT
        let ghosttyConfiguredTerminalFontPoints = GhosttyRuntimeManager.shared.configuredTerminalFontPoints
        #else
        let ghosttyConfiguredTerminalFontPoints: Double? = nil
        #endif

        applyToasttyTerminalFontState(
            to: store,
            toasttyConfig: toasttyConfig,
            legacyTerminalFontSizePoints: legacyTerminalFontSizePoints,
            ghosttyConfiguredTerminalFontPoints: ghosttyConfiguredTerminalFontPoints
        )
    }

    private static func resolvedDefaultTerminalProfileID(
        configuredDefaultTerminalProfileID: String?,
        terminalProfileCatalog: TerminalProfileCatalog,
        source: String
    ) -> String? {
        guard let configuredDefaultTerminalProfileID = AppState.normalizedTerminalProfileID(
            configuredDefaultTerminalProfileID
        ) else {
            return nil
        }
        guard terminalProfileCatalog.profile(id: configuredDefaultTerminalProfileID) != nil else {
            ToasttyLog.warning(
                "Configured default terminal profile is unavailable; new terminals will remain unprofiled",
                category: .bootstrap,
                metadata: [
                    "profile_id": configuredDefaultTerminalProfileID,
                    "source": source,
                ]
            )
            return nil
        }
        return configuredDefaultTerminalProfileID
    }

    @MainActor
    private static func applyConfiguredDefaultTerminalProfile(
        to store: AppStore,
        terminalProfileCatalog: TerminalProfileCatalog,
        configuredDefaultTerminalProfileID: String?,
        source: String
    ) {
        let resolvedDefaultTerminalProfileID = resolvedDefaultTerminalProfileID(
            configuredDefaultTerminalProfileID: configuredDefaultTerminalProfileID,
            terminalProfileCatalog: terminalProfileCatalog,
            source: source
        )
        _ = store.send(.setDefaultTerminalProfile(profileID: resolvedDefaultTerminalProfileID))
    }

    @MainActor
    static func applyToasttyTerminalFontState(
        to store: AppStore,
        toasttyConfig: ToasttyConfig,
        legacyTerminalFontSizePoints: Double?,
        ghosttyConfiguredTerminalFontPoints: Double?,
        clearLegacyTerminalFontSizePoints: @escaping () -> Void = {
            ToasttySettingsStore.clearLegacyTerminalFontSizePoints()
        }
    ) {
        let configuredBaseline = toasttyConfig.terminalFontSizePoints ?? ghosttyConfiguredTerminalFontPoints
        _ = store.send(.setConfiguredTerminalFont(points: configuredBaseline))

        guard let legacyTerminalFontSizePoints else { return }
        defer { clearLegacyTerminalFontSizePoints() }
        guard store.state.windows.allSatisfy({ $0.terminalFontSizePointsOverride == nil }) else {
            return
        }

        for windowID in store.state.windows.map(\.id) {
            _ = store.send(
                .setWindowTerminalFont(
                    windowID: windowID,
                    points: legacyTerminalFontSizePoints
                )
            )
        }
    }

    private static func makeProfileShortcutRegistry(
        terminalProfiles: TerminalProfileCatalog,
        terminalProfilesFilePath: String,
        agentProfiles: AgentCatalog,
        agentProfilesFilePath: String
    ) -> ProfileShortcutRegistry {
        ProfileShortcutRegistry(
            terminalProfiles: terminalProfiles,
            terminalProfilesFilePath: terminalProfilesFilePath,
            agentProfiles: agentProfiles,
            agentProfilesFilePath: agentProfilesFilePath
        )
    }

    private static func logProfileShortcutWarnings(_ warnings: [String]) {
        for warning in warnings {
            ToasttyLog.warning(
                warning,
                category: .bootstrap
            )
        }
    }

    @MainActor
    private static func configureWindowPersistenceDefaults() {
        NSWindow.allowsAutomaticWindowTabbing = false

        // Toastty persists window/workspace state explicitly, so AppKit's
        // saved-state restoration only adds stale SwiftUI scene identifiers.
        AppKitDefaultPreferences.apply(to: ToasttyAppDefaults.current)
    }

    /// Quits this launch when another Toastty process uses the same state
    /// folder. See `ToasttyStateDirectoryLock`.
    @MainActor
    private static func claimStateDirectoryOrQuit(
        runtimePaths: ToasttyRuntimePaths,
        processInfo: ProcessInfo
    ) {
        // A test host resolves the same folder as the Toastty that the
        // developer runs. It must not take that app's lock, or quit.
        guard isRunningUnderXCTest(processInfo.environment) == false else { return }

        let stateDirectoryURL = runtimePaths.configDirectoryURL
        let claim = ToasttyStateDirectoryLock.claim(
            stateDirectoryURL: stateDirectoryURL,
            owner: ToasttyStateDirectoryLock.Owner(
                processID: getpid(),
                bundlePath: Bundle.main.bundleURL.path
            ),
            findOlderOwner: {
                ToasttyStateDirectoryLock.olderOwner(
                    runtimePaths: runtimePaths,
                    environment: processInfo.environment
                )
            }
        )
        var metadata = [
            "state_directory": stateDirectoryURL.path,
            "pid": String(getpid()),
            "bundle_path": Bundle.main.bundleURL.path,
        ]
        switch claim {
        case .acquired:
            // The descriptor stays open on purpose: the lock lasts until
            // the process exits.
            return
        case .unavailable(let reason):
            metadata["reason"] = reason
            ToasttyLog.warning(
                "Starting without the state folder lock",
                category: .bootstrap,
                metadata: metadata
            )
            return
        case .heldByAnotherToastty(let owner):
            metadata["owner_pid"] = owner.map { String($0.processID) } ?? "unknown"
            metadata["owner_bundle_path"] = owner?.bundlePath ?? "unknown"
        case .servedByOlderToastty(let olderOwner):
            metadata["owner_pid"] = olderOwner.processID.map(String.init) ?? "unknown"
            metadata["owner_evidence_path"] = olderOwner.evidencePath
            metadata["owner_takes_lock"] = "false"
        }

        ToasttyLog.warning(
            "Another Toastty uses this state folder; this launch quits",
            category: .bootstrap,
            metadata: metadata
        )
        let content = ToasttyStateDirectoryInUseNotice.content(
            claim: claim,
            stateDirectoryPath: stateDirectoryURL.path,
            runningBundlePath: ToasttyStateDirectoryInUseNotice.runningBundlePath(processID:)
        )
        if let content {
            let text = ([content.message, content.details].filter { $0.isEmpty == false })
                .joined(separator: " ")
            FileHandle.standardError.write(Data("toastty: \(text)\n".utf8))
            if AppLifecycleDelegate.isInteractiveSession(processInfo) {
                ToasttyStateDirectoryInUseNotice.present(content)
            }
        }
        exit(EXIT_FAILURE)
    }

    private static func prepareRuntimeEnvironment(processInfo: ProcessInfo) {
        do {
            try ToasttyRuntimePaths.resolve(environment: processInfo.environment).prepare()
        } catch {
            if let errorData = "toastty runtime preparation failed: \(error.localizedDescription)\n".data(using: .utf8) {
                FileHandle.standardError.write(errorData)
            }
        }
    }

    private static func recordRuntimeInstance(
        processInfo: ProcessInfo,
        automationConfig: AutomationConfig?,
        socketPathOverride: String? = nil
    ) {
        ToasttyRuntimeInstanceRecorder.recordLaunch(
            processInfo: processInfo,
            automationConfig: automationConfig,
            socketPathOverride: socketPathOverride
        )
    }

    private static func prunePaneRestoreFiles(
        runtimePaths: ToasttyRuntimePaths,
        liveTerminalPanelIDs: Set<UUID>
    ) {
        let result = PaneHistoryStore(runtimePaths: runtimePaths)
            .pruneUnreferencedHistoryFiles(keepingPanelIDs: liveTerminalPanelIDs)
        let journalResult = PaneCommandJournalStore(runtimePaths: runtimePaths)
            .pruneUnreferencedJournalFiles(keepingPanelIDs: liveTerminalPanelIDs)

        if result.removedFileCount > 0 {
            ToasttyLog.info(
                "Pruned stale legacy pane history files",
                category: .bootstrap,
                metadata: [
                    "directory": runtimePaths.paneHistoryDirectoryURL.path,
                    "removed_count": String(result.removedFileCount),
                    "live_panel_count": String(liveTerminalPanelIDs.count),
                ]
            )
        }

        if journalResult.removedFileCount > 0 {
            ToasttyLog.info(
                "Pruned stale pane journal files",
                category: .bootstrap,
                metadata: [
                    "directory": runtimePaths.paneJournalDirectoryURL.path,
                    "removed_count": String(journalResult.removedFileCount),
                    "live_panel_count": String(liveTerminalPanelIDs.count),
                ]
            )
        }

        if result.failedRemovalCount > 0 {
            ToasttyLog.warning(
                "Failed removing some stale legacy pane history files",
                category: .bootstrap,
                metadata: [
                    "directory": runtimePaths.paneHistoryDirectoryURL.path,
                    "failed_removal_count": String(result.failedRemovalCount),
                    "live_panel_count": String(liveTerminalPanelIDs.count),
                ]
            )
        }

        if journalResult.failedRemovalCount > 0 {
            ToasttyLog.warning(
                "Failed removing some stale pane journal files",
                category: .bootstrap,
                metadata: [
                    "directory": runtimePaths.paneJournalDirectoryURL.path,
                    "failed_removal_count": String(journalResult.failedRemovalCount),
                    "live_panel_count": String(liveTerminalPanelIDs.count),
                ]
            )
        }
    }

    private static func ensureTerminalProfilesTemplateExists() {
        do {
            try TerminalProfilesFile.ensureTemplateExists()
        } catch {
            ToasttyLog.warning(
                "Failed to ensure terminal profiles template exists",
                category: .bootstrap,
                metadata: [
                    "path": TerminalProfilesFile.fileURL().path,
                    "error": error.localizedDescription,
                ]
            )
        }
    }

    private static func ensureToasttyConfigTemplateExists() {
        do {
            try ToasttyConfigStore.ensureTemplateExists()
        } catch {
            ToasttyLog.warning(
                "Failed to ensure Toastty config template exists",
                category: .bootstrap,
                metadata: [
                    "path": ToasttyConfigStore.configFileURL().path,
                    "error": error.localizedDescription,
                ]
            )
        }
    }

    private static func ensureAgentHookTemplateExists() {
        do {
            try AgentHookTemplateFile.ensureTemplateExists()
        } catch {
            ToasttyLog.warning(
                "Failed to ensure agent hook template exists",
                category: .bootstrap,
                metadata: [
                    "path": AgentHookTemplateFile.fileURL().path,
                    "error": error.localizedDescription,
                ]
            )
        }
    }

    private static func writeToasttyConfigReference() {
        do {
            try ToasttyConfigStore.writeConfigReference()
        } catch {
            ToasttyLog.warning(
                "Failed to write Toastty config reference",
                category: .bootstrap,
                metadata: [
                    "path": ToasttyConfigStore.configReferenceFileURL().path,
                    "error": error.localizedDescription,
                ]
            )
        }
    }
}
