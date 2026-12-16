#if TOASTTY_LINUX_APP_LOGIC
import CGtk
import CoreState
import Foundation
import ToasttyAppKitShim
@testable import ToasttyAppLogic

/// `LinuxStoreBinding` over the app-logic layer's `AppStore`
/// (`LinuxAppLogic`): every UI action goes through `AppStore.send`, so
/// persistence, terminal/web runtimes, the automation socket, sessions and
/// Remote Access see the same state as the window.
@MainActor
public final class AppLogicStoreBinding: LinuxStoreBinding, LinuxSessionSource, LinuxAppCommandHandling {
    public let logic: LinuxAppLogic
    /// Commands not handled here fall through to these (UI-level commands).
    public var fallbackCommands: any LinuxAppCommandHandling = UnavailableAppCommands()

    public init(logic: LinuxAppLogic) {
        self.logic = logic
    }

    // MARK: LinuxStoreBinding

    /// State with live terminal titles folded in (macOS shows live titles
    /// in tabs and headers; they are display-only and not persisted).
    public var state: AppState { logic.displayState }

    @discardableResult
    public func send(_ action: AppAction) -> Bool {
        logic.send(action, source: "linux_ui")
    }

    @discardableResult
    public func sendNavigation(_ actions: [AppAction]) -> Bool {
        logic.sendNavigation(actions, source: "linux_ui")
    }

    public func observe(_ handler: @escaping @MainActor (AppState) -> Void) -> LinuxObservation {
        // observeState fires immediately; LinuxStoreBinding observers expect
        // only changes, so skip the initial value.
        var isInitial = true
        let subscription = logic.observeDisplayState { state in
            if isInitial {
                isInitial = false
                return
            }
            handler(state)
        }
        return LinuxObservation { MainActor.assumeIsolated { subscription.cancel() } }
    }

    public func observeLiveTitles(_ handler: @escaping @MainActor (UUID) -> Void) -> LinuxObservation {
        let subscription = logic.observeLiveTitles(handler)
        return LinuxObservation { MainActor.assumeIsolated { subscription.cancel() } }
    }

    public func workspace(containingPanelID panelID: UUID) -> WorkspaceState? {
        logic.displayWorkspace(containingPanelID: panelID)
    }

    public var sessions: any LinuxSessionSource { self }
    public var commands: any LinuxAppCommandHandling { self }

    // MARK: LinuxSessionSource

    public func sessions(workspaceID: UUID) -> [WorkspaceSessionStatus] {
        logic.sessionStatuses(workspaceID: workspaceID)
    }

    public func isFlaggedForLater(sessionID: String) -> Bool {
        logic.isLaterFlagged(sessionID: sessionID)
    }

    public func pendingQuestion(sessionID: String) -> String? {
        logic.codexPendingQuestion(sessionID: sessionID)
    }

    public func setFlaggedForLater(sessionID: String, flagged: Bool) {
        logic.setLaterFlag(sessionID: sessionID, isFlagged: flagged)
    }

    public func observe(_ handler: @escaping @MainActor () -> Void) -> LinuxObservation {
        let subscription = logic.observeSessions(handler)
        return LinuxObservation { MainActor.assumeIsolated { subscription.cancel() } }
    }

    // MARK: LinuxAppCommandHandling

    public func perform(commandID: String, windowID: UUID?) -> LinuxCommandResult {
        switch logic.performAppCommand(commandID, windowID: windowID) {
        case .handled: return .handled
        case .failed(let message): return .failed(message)
        case .notHandled: return fallbackCommands.perform(commandID: commandID, windowID: windowID)
        }
    }
}

/// Drives libdispatch's main queue and `RunLoop.main` timers from the GLib
/// main loop (docs/linux.md "Main loop integration").
@MainActor
enum AppLogicMainLoop {
    private static var channel: OpaquePointer?
    private static var isInstalled = false

    static func install() {
        guard isInstalled == false else { return }
        isInstalled = true
        if let fd = LinuxMainLoopIntegration.mainQueueFileDescriptor {
            let ioChannel = g_io_channel_unix_new(fd)
            channel = OpaquePointer(ioChannel)
            let callback: GIOFunc = { _, _, _ in
                MainActor.assumeIsolated { LinuxMainLoopIntegration.drainMainQueue() }
                return 1
            }
            g_io_add_watch(ioChannel, G_IO_IN, callback, nil)
        } else {
            FileHandle.standardError.write(Data("toastty-linux: libdispatch main-queue handle unavailable; polling\n".utf8))
        }
        pumpRunLoop()
    }

    /// Fires due RunLoop timers, then re-arms for the next one (at most 50 ms
    /// later, so timers scheduled meanwhile are not late by much).
    private static func pumpRunLoop() {
        if LinuxMainLoopIntegration.mainQueueFileDescriptor == nil {
            LinuxMainLoopIntegration.drainMainQueue()
        }
        let next = LinuxMainLoopIntegration.serviceRunLoop()
        let delay = next.map { max(1, min(50, Int($0.timeIntervalSinceNow * 1000))) } ?? 50
        MainLoop.timeout(milliseconds: UInt32(delay)) {
            pumpRunLoop()
            return false
        }
    }
}

extension ToasttyLinuxMain {
    /// The app-logic frontend: real AppStore, automation socket, managed
    /// agents, persistence and Remote Access behind the GTK UI.
    @MainActor
    static func runWithAppLogic(arguments: [String], automation: AutomationScript?, nonUnique: Bool) -> Int32 {
        let environment = ProcessInfo.processInfo.environment
        // The temporary runtime home created below, removed on return so
        // scripted runs do not fill $TMPDIR.
        var temporaryRuntimeHome: URL?
        defer { if let temporaryRuntimeHome { try? FileManager.default.removeItem(at: temporaryRuntimeHome) } }
        if automation != nil {
            // Scripted UI runs (Broadway tests) are automation sessions: no
            // layout persistence, and an isolated runtime home unless the
            // caller chose one.
            if environment["TOASTTY_AUTOMATION"] == nil { setenv("TOASTTY_AUTOMATION", "1", 1) }
            if environment["TOASTTY_RUNTIME_HOME"] == nil, environment["TOASTTY_DEV_WORKTREE_ROOT"] == nil {
                let home = FileManager.default.temporaryDirectory
                    .appendingPathComponent("toastty-linux-automation-\(getpid())", isDirectory: true)
                try? FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
                setenv("TOASTTY_RUNTIME_HOME", home.path, 1)
                temporaryRuntimeHome = home
            }
        }
        // Main-loop hooks first: bootstrap schedules main-actor work.
        AppLogicMainLoop.install()
        var options = LinuxAppLogic.Options()
        // Scripted runs only: a fake Tailscale Serve so Remote Access pairing
        // can be driven on Broadway (TOASTTY_LINUX_FAKE_TAILNET_PORT picks the
        // loopback gateway port).
        if automation != nil, let origin = environment["TOASTTY_LINUX_FAKE_TAILNET_ORIGIN"] {
            options.simulateTailnet(origin: origin, port: environment["TOASTTY_LINUX_FAKE_TAILNET_PORT"].flatMap { UInt16($0) })
        }
        let logic = LinuxAppLogic(options: options)
        LinuxCrashBacktrace.logStartup()
        let binding = AppLogicStoreBinding(logic: logic)
        // Saved preferences load here, before startup applies the style and
        // the first window is built.
        let preferences = LinuxUIPreferences(storage: AppLogicUIPreferenceStorage(logic: logic))
        let app = LinuxAppController(store: binding, preferences: preferences, nonUnique: nonUnique)
        app.automation = automation
        // Real desktop services once the application exists (alerts, URLs,
        // clipboard, notifications, dock badge, windows).
        let platformServices = GtkPlatformServices(app: app)
        platformServices.notifications.adoptLedgerFile(at: logic.desktopNotificationLedgerURL)
        LinuxPlatform.install(platformServices)
        // Toastty gaining or losing focus reaches the shared layer as
        // AppKit's activation notifications.
        app.onApplicationActivityChange = { [weak logic] active in
            logic?.applicationActivityDidChange(isActive: active)
        }
        let webPanels = app.installWebPanels()
        webPanels.attach(logic: logic)
        RightPanelController.recentsSource = AppLogicRightPanelRecents(logic: logic)
        logic.setBrowserHostMaterializer { [weak app] panelID in app?.materializeWebPanel(panelID: panelID) }
        app.onFirstActivation = { [weak app] in
            // The placeholder terminals resume no agents.
            if app?.ghosttyTerminalHost != nil { logic.prepareRestoredAgents() }
        }
        app.installTerminals { app in AppLogicTerminalRuntimeBridge(logic: logic, store: app.store) }
        app.installRemoteAccessUI(logic: logic)
        app.installTasksUI(logic: logic)
        // Agent profiles: header buttons, "Run Agent" palette entries and
        // Ctrl+Alt+key launches through the macOS AgentLaunchUI path.
        let agentLauncher = AppLogicAgentLauncher(logic: logic)
        let profiles = TerminalProfileShortcuts.shared
        profiles.agentLauncher = agentLauncher
        profiles.setAgentCatalog(logic.agentCatalog, filePath: logic.agentProfilesFilePath)
        let agentCatalogSubscription = logic.observeAgentCatalog {
            profiles.setAgentCatalog(logic.agentCatalog, filePath: logic.agentProfilesFilePath)
        }
        defer { withExtendedLifetime((agentLauncher, agentCatalogSubscription)) {} }
        // `expect sessions=working` in scripted runs: the selected workspace's
        // session statuses, in sidebar order.
        AutomationScript.summaryContributors.append { [weak logic] app in
            guard let logic, let window = app.selectedWindowController(),
                  let workspaceID = logic.state.workspaceSelection(in: window.windowID)?.workspaceID else { return [:] }
            return ["sessions": logic.sessionStatuses(workspaceID: workspaceID).map(\.status.kind.rawValue).joined(separator: ",")]
        }
        // `appKitActivations=<didBecomeActive>/<didResignActive>`: what the
        // shared layer has been told about Toastty's focus.
        if automation != nil {
            let activations = ActivationCounter()
            let center = NotificationCenter.default
            let observers = [
                center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: nil) { _ in
                    MainActor.assumeIsolated { activations.became += 1 }
                },
                center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: nil) { _ in
                    MainActor.assumeIsolated { activations.resigned += 1 }
                },
            ]
            AutomationScript.summaryContributors.append { _ in
                withExtendedLifetime(observers) {}
                return ["appKitActivations": "\(activations.became)/\(activations.resigned)"]
            }
        }
        // `expect sharedAskBeforeQuitting=false`: the AppStore setting.
        AutomationScript.summaryContributors.append { [weak logic] _ in
            logic.map { ["sharedAskBeforeQuitting": String($0.askBeforeQuitting)] } ?? [:]
        }
        Signal.connect(app.application, "activate", after: true) {
            // Automation can use every restored terminal once it is told that
            // the app is ready.
            MainLoop.timeout(milliseconds: 10) { [weak app] in
                if app?.hasRemainingWorkspaces == true { return true }
                logic.markAutomationReady()
                return false
            }
        }
        Signal.connect(app.application, "shutdown") {
            logic.shutdown()
        }
        // SIGTERM/SIGINT quit through GApplication so layout persistence
        // flushes (macOS flushes on applicationWillTerminate).
        var signalSources: [DispatchSourceSignal] = []
        for number in [SIGTERM, SIGINT] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler {
                MainActor.assumeIsolated {
                    // Tear the windows (and their Ghostty surfaces) down
                    // first, like the Quit command, so renderer threads stop
                    // before the process exits.
                    for controller in app.orderedWindows { controller.destroy() }
                    g_application_quit(cast(app.application))
                }
            }
            source.resume()
            signalSources.append(source)
        }
        let status = app.run(arguments: arguments)
        logic.shutdown()
        signalSources.forEach { $0.cancel() }
        return status
    }
}
#endif

#if TOASTTY_LINUX_APP_LOGIC
/// Preferences in the stores macOS uses: Ask Before Quitting through
/// `AppStore` (`toastty.askBeforeQuitting`), the default font size in the
/// config file (`terminal-font-size`), Linux-only settings in
/// `ToasttyAppDefaults.current` (`toastty.linux.*`). Automation sessions
/// neither load nor save them (see `LinuxAppLogic+Preferences.swift`).
@MainActor
final class AppLogicUIPreferenceStorage: LinuxUIPreferenceStorage {
    private let logic: LinuxAppLogic
    init(logic: LinuxAppLogic) { self.logic = logic }

    // Keep the coordinator's existing Double key and its automation isolation.
    var interfaceScale: Double? {
        get { logic.tasks.userDefaults?.object(forKey: CoordinatorChatModel.textScaleDefaultsKey) as? Double }
        set {
            let key = CoordinatorChatModel.textScaleDefaultsKey
            if let newValue {
                logic.tasks.userDefaults?.set(newValue, forKey: key)
            } else {
                logic.tasks.userDefaults?.removeObject(forKey: key)
            }
        }
    }

    var askBeforeQuitting: Bool { logic.askBeforeQuitting }
    func setAskBeforeQuitting(_ value: Bool) { logic.setAskBeforeQuitting(value) }
    func bool(forKey key: String) -> Bool? { logic.linuxPreferenceBool(forKey: key) }
    func string(forKey key: String) -> String? { logic.linuxPreferenceString(forKey: key) }
    func set(_ value: Bool, forKey key: String) { logic.setLinuxPreference(value, forKey: key) }
    func set(_ value: String, forKey key: String) { logic.setLinuxPreference(value, forKey: key) }
    func setDefaultTerminalFontSize(points: Double) {
        logic.setDefaultTerminalFontSize(points: points)
    }
}

@MainActor
final class AppLogicAgentLauncher: TerminalProfileShortcuts.AgentLaunching {
    private let logic: LinuxAppLogic
    init(logic: LinuxAppLogic) { self.logic = logic }

    func canLaunchAgent(profileID: String, windowID: UUID) -> Bool {
        logic.canLaunchAgent(profileID: profileID, windowID: windowID)
    }

    func launchAgent(profileID: String, windowID: UUID) -> Bool {
        logic.launchAgentFromUI(profileID: profileID, windowID: windowID)
    }
}
#endif

#if TOASTTY_LINUX_APP_LOGIC
/// Activation notifications seen by scripted runs (`appKitActivations`).
@MainActor
private final class ActivationCounter {
    var became = 0
    var resigned = 0
}
#endif
