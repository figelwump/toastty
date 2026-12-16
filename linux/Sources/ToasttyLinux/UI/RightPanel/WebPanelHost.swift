import CGtk
import CWebKitGtk
import CoreState
import Foundation

/// WebKitGTK host for every web panel (right-panel tabs and web panels in
/// splits): browser, local document, Scratchpad, plus window commands that
/// need native UI (Open Local File, Get Started).
///
/// Entry points for other workstreams:
/// - `openURLInRightPanelBrowser(_:workspaceID:)` / `openURL(_:windowID:)`:
///   open a link (terminal link clicks) the Toastty way: web pages in a
///   right-panel browser tab, supported local files in a local-document
///   panel, anything else with the desktop handler.
/// - `controller(for:)`: the live panel (automation, app-logic seams).
@MainActor
public final class WebPanelHost: RightPanelContentHosting, WindowCommandHandling {
    public let services: any WebPanelServices
    /// The built pages, by panel ID. A panel whose page is released keeps
    /// its slot (`slots`) and has no entry here.
    public private(set) var controllers: [UUID: WebPanelController] = [:]
    private struct Slot {
        let ref: GObjectRef
        var panel: PanelState
        var windowID: UUID
    }
    private var slots: [UUID: Slot] = [:]
    /// The notices in the slots of panels that were refused a page because
    /// WebKit's sandbox cannot start (`WebSandbox`).
    private var sandboxNotices: [UUID: GObjectRef] = [:]
    /// Pages built off screen for automation (`loadPage(offscreen:)`) and
    /// not shown since.
    private var offscreenPanelIDs: Set<UUID> = []
    /// Whether a workspace is a task space whose task is done, merged or
    /// archived. The tasks UI sets it.
    public var isWorkspaceFinished: @MainActor (UUID) -> Bool = { _ in false }
    /// Called after `releaseHiddenPages` released a page: the panel, its
    /// workspace and whether its task had finished (for the log).
    public var onPageReleased: (@MainActor (UUID, UUID, Bool) -> Void)?
    /// A panel's slot left the screen (`LinuxAppController` reruns
    /// `releaseHiddenPages`).
    public var onSlotUnmapped: (@MainActor () -> Void)?
    private var decorationObservers: [@MainActor (UUID) -> Void] = []
    private var styleObserver: gulong = 0

    public init(services: any WebPanelServices) {
        self.services = services
        let resources = WebPanelResources.resourcesDirectory()
        // First use creates the shared web context.
        let environment = WebKitRendererSelection.withDMABufRenderer { WebKitEnvironment.shared }
        WebKitRendererSelection.disableGLVideoSinkIfNeeded()
        environment.pageDirectories = WebPanelResources.pageDirectories(resources: resources)
        if resources == nil {
            FileHandle.standardError.write(Data("toastty-linux: web panel resources not found; set TOASTTY_APP_RESOURCES_PATH\n".utf8))
        }
        if let manager = adw_style_manager_get_default() {
            styleObserver = Signal.notify(manager, "dark") { [weak self] in
                guard let self else { return }
                let dark = adw_style_manager_get_dark(manager).bool
                for controller in self.controllers.values { controller.applyTheme(isDark: dark) }
            }
        }
    }

    public convenience init(store: any LinuxStoreBinding) {
        self.init(services: StoreWebPanelServices(store: store))
    }

    public func controller(for panelID: UUID) -> WebPanelController? { controllers[panelID] }

    // MARK: PanelContentHosting

    /// Returns the panel's slot: a box that stays the panel's widget for as
    /// long as the panel exists (the `PanelContentHosting` contract). The
    /// page itself, a `WebKitWebView` with its own web process, is built in
    /// the slot only when the slot is shown (`map`), or off screen for
    /// automation (`loadPage(panelID:offscreen:)`), and is released again by
    /// `releaseHiddenPages(_:)`.
    public func contentWidget(for panelID: UUID, panel: PanelState, workspaceID: UUID, windowID: UUID) -> WidgetPtr {
        if var slot = slots[panelID] {
            slot.panel = panel
            slot.windowID = windowID
            slots[panelID] = slot
            if let existing = controllers[panelID], case .web(let web) = panel { existing.update(web, windowID: windowID) }
            return slot.ref.widgetPointer
        }
        guard case .web = panel else {
            // Not a web panel: an empty box keeps the frame valid.
            let box = Gtk.vbox()
            return box
        }
        let box = Gtk.vbox(classes: ["web-panel-slot", "panel-content"])
        Gtk.expand(box)
        Gtk.setName(box, "web-panel-slot-\(panelID.uuidString)")
        slots[panelID] = Slot(ref: GObjectRef(sinking: box), panel: panel, windowID: windowID)
        Signal.connect(box, "map") { [weak self] in
            guard let self else { return }
            // A page that is on screen is the user's: it is no longer kept
            // only for automation.
            self.offscreenPanelIDs.remove(panelID)
            self.loadPage(panelID: panelID)
        }
        // A finished task's page goes as soon as it leaves the screen.
        Signal.connect(box, "unmap") { [weak self] in self?.onSlotUnmapped?() }
        return box
    }

    private func isOnScreen(panelID: UUID) -> Bool {
        guard let slot = slots[panelID] else { return false }
        return gtk_widget_get_mapped(slot.ref.widgetPointer) != 0
    }

    /// Whether the panel's page is built (its web process runs).
    public func isPageLoaded(panelID: UUID) -> Bool { controllers[panelID] != nil }

    /// Builds the panel's page in its slot, if it is not built yet. With
    /// `offscreen`, the page is built for automation while nobody sees it:
    /// it stays loaded while its workspace is hidden, until its task
    /// finishes (`releaseHiddenPages`).
    @discardableResult
    public func loadPage(panelID: UUID, offscreen: Bool = false) -> WebPanelController? {
        if let existing = controllers[panelID] { return existing }
        guard let slot = slots[panelID], case .web(let web) = slot.panel else { return nil }
        guard WebSandbox.isAvailable() else {
            showSandboxNotice(panelID: panelID, in: slot.ref.widgetPointer)
            return nil
        }
        if let notice = sandboxNotices.removeValue(forKey: panelID) { Gtk.detachFromParent(notice.widgetPointer) }
        let windowID = services.state.workspaceSelection(containingPanelID: panelID)?.windowID ?? slot.windowID
        let controller: WebPanelController
        switch web.definition {
        case .browser:
            controller = BrowserPanelController(panelID: panelID, webState: web, windowID: windowID, services: services)
        case .localDocument:
            controller = LocalDocumentPanelController(panelID: panelID, webState: web, windowID: windowID, services: services)
            if let path = web.localDocument?.filePath { Self.addRecentFile(path) }
        case .scratchpad:
            controller = ScratchpadPanelController(panelID: panelID, webState: web, windowID: windowID, services: services)
        case .diff:
            controller = UnsupportedWebPanelController(panelID: panelID, webState: web, windowID: windowID, services: services)
        }
        controller.onDecorationChange = { [weak self] id in
            self?.decorationObservers.forEach { $0(id) }
        }
        controllers[panelID] = controller
        if offscreen, gtk_widget_get_mapped(slot.ref.widgetPointer).bool == false {
            offscreenPanelIDs.insert(panelID)
        }
        Gtk.append(slot.ref.widgetPointer, controller.root)
        (services as? StoreWebPanelServices)?.hooks.panelDidAttach?(panelID, controller)
        decorationObservers.forEach { $0(panelID) }
        return controller
    }

    /// Whether the panel shows the notice that WebKit's sandbox cannot start.
    func isSandboxNoticeShown(panelID: UUID) -> Bool { sandboxNotices[panelID] != nil }

    private func showSandboxNotice(panelID: UUID, in slot: WidgetPtr) {
        guard sandboxNotices[panelID] == nil else { return }
        let notice = WebSandboxNotice.make(
            copy: { [services] in services.copyToClipboard($0) },
            tryAgain: { [weak self] in self?.retrySandbox() }
        )
        sandboxNotices[panelID] = GObjectRef(sinking: notice)
        Gtk.append(slot, notice)
    }

    /// Builds the pages on screen that the sandbox held back. The others are
    /// built when they show.
    private func retrySandbox() {
        for panelID in Array(sandboxNotices.keys) where isOnScreen(panelID: panelID) { loadPage(panelID: panelID) }
    }

    /// Releases the panel's page and its web process, and keeps its slot:
    /// the page is built again when the slot shows. Nothing is released
    /// while the page holds unsaved work (a local document's draft).
    @discardableResult
    public func releasePage(panelID: UUID) -> Bool {
        guard let controller = controllers[panelID], controller.closeConfirmationMessage == nil else { return false }
        controllers.removeValue(forKey: panelID)
        offscreenPanelIDs.remove(panelID)
        (services as? StoreWebPanelServices)?.hooks.panelWillDetach?(panelID, controller)
        controller.close()
        decorationObservers.forEach { $0(panelID) }
        return true
    }

    /// Releases the pages of workspaces that are out of view: a workspace
    /// is in view while it is the selected workspace of its window. A page
    /// that automation built off screen stays while its task runs. Once the
    /// task is done, merged or archived (`isWorkspaceFinished`), every page
    /// of its workspace goes except the one on screen, which goes when it
    /// leaves the screen. Pages are not cached: one shown again is built
    /// again.
    public func releaseHiddenPages(_ state: AppState) {
        for panelID in Array(controllers.keys) {
            guard let selection = state.workspaceSelection(containingPanelID: panelID) else { continue }
            let finished = isWorkspaceFinished(selection.workspaceID)
            if state.window(id: selection.windowID)?.selectedWorkspaceID == selection.workspaceID {
                // In view: a running task keeps its pages, so switching tabs
                // keeps a browser's history. A finished task keeps only the
                // page on screen, until it leaves the screen.
                guard finished, isOnScreen(panelID: panelID) == false else { continue }
            } else if offscreenPanelIDs.contains(panelID), finished == false {
                continue
            }
            if releasePage(panelID: panelID) {
                onPageReleased?(panelID, selection.workspaceID, finished)
            }
        }
    }

    public func update(panelID: UUID, panel: PanelState) {
        // A released page is built again from the latest state.
        slots[panelID]?.panel = panel
        guard let controller = controllers[panelID], case .web(let web) = panel else { return }
        let windowID = services.state.workspaceSelection(containingPanelID: panelID)?.windowID ?? controller.windowID
        if web != controller.webState || windowID != controller.windowID || web.definition == .localDocument {
            controller.update(web, windowID: windowID)
        }
    }

    public func focus(panelID: UUID) {
        controllers[panelID]?.focusContent()
    }

    public func close(panelID: UUID) {
        offscreenPanelIDs.remove(panelID)
        if let controller = controllers.removeValue(forKey: panelID) {
            (services as? StoreWebPanelServices)?.hooks.panelWillDetach?(panelID, controller)
            controller.close()
        }
        sandboxNotices.removeValue(forKey: panelID)
        if let slot = slots.removeValue(forKey: panelID) {
            Gtk.detachFromParent(slot.ref.widgetPointer)
        }
    }

    public func perform(commandID: String, panelID: UUID) -> Bool {
        controllers[panelID]?.perform(commandID: commandID) ?? false
    }

    // MARK: RightPanelContentHosting

    public func tabDecoration(panelID: UUID) -> PanelTabDecoration? {
        controllers[panelID]?.decoration
    }

    public func observeTabDecorations(_ handler: @escaping @MainActor (UUID) -> Void) {
        decorationObservers.append(handler)
    }

    public func confirmClose(panelID: UUID, parent: WidgetPtr, proceed: @escaping @MainActor () -> Void) -> Bool {
        guard let message = controllers[panelID]?.closeConfirmationMessage else { return false }
        Dialogs.confirm(parent: gtk_widget_get_root(parent).map { widget($0) } ?? parent, heading: message.heading, body: message.body, confirmLabel: "_Discard") {
            proceed()
        }
        return true
    }

    // MARK: WindowCommandHandling

    public func perform(commandID: String, windowID: UUID, window: WidgetPtr) -> Bool {
        switch commandID {
        case "local-document.open", "local-document.open-tab", "local-document.open-split":
            let placement: WebPanelPlacement = commandID.hasSuffix("tab") ? .newTab : commandID.hasSuffix("split") ? .splitRight : .rightPanel
            LocalDocumentOpenDialog.present(parent: window, initialDirectory: focusedTerminalDirectory(windowID: windowID)) { [weak self] path in
                self?.openLocalDocument(path: path, windowID: windowID, placement: placement)
            }
            return true
        case "help.getting-started":
            guard let workspaceID = services.state.workspaceSelection(in: windowID)?.workspaceID else { return true }
            openGettingStarted(workspaceID: workspaceID)
            return true
        default:
            return false
        }
    }

    /// The focused terminal's working directory (the open dialog starts there).
    func focusedTerminalDirectory(windowID: UUID) -> String? {
        guard let workspace = services.state.workspaceSelection(in: windowID)?.workspace,
              let tab = workspace.selectedTab, let panelID = tab.resolvedFocusedPanelID,
              case .terminal(let terminal)? = tab.panels[panelID], terminal.cwd.isEmpty == false else { return nil }
        return (terminal.cwd as NSString).expandingTildeInPath
    }

    // MARK: Entry points

    /// Opens a local file in a local-document panel.
    @discardableResult
    public func openLocalDocument(path: String, windowID: UUID, placement: WebPanelPlacement = .rightPanel) -> Bool {
        guard let workspaceID = services.state.workspaceSelection(in: windowID)?.workspaceID else { return false }
        let format = LocalDocumentClassifier.format(forFilePath: path) ?? .code
        Self.addRecentFile(path)
        return services.send(.createWebPanel(
            workspaceID: workspaceID,
            panel: WebPanelState(definition: .localDocument, localDocument: LocalDocumentState(filePath: path, format: format)),
            placement: placement
        ))
    }

    /// Opens `url` in a new right-panel browser tab of `workspaceID`.
    @discardableResult
    public func openURLInRightPanelBrowser(_ url: String, workspaceID: UUID) -> Bool {
        services.send(.createWebPanel(
            workspaceID: workspaceID,
            panel: WebPanelState(definition: .browser, initialURL: url),
            placement: .rightPanel
        ))
    }

    /// Routes a link the Toastty way (see `LinuxSecondaryURLTarget`) in the
    /// selected workspace of `windowID`. Terminal link clicks call this.
    @discardableResult
    public func openURL(_ url: URL, windowID: UUID?) -> Bool {
        let state = services.state
        let resolvedWindow = windowID ?? state.selectedWindowID ?? state.windows.first?.id
        guard let resolvedWindow, let workspaceID = state.workspaceSelection(in: resolvedWindow)?.workspaceID else {
            return services.openExternally(url, parent: nil)
        }
        switch LinuxSecondaryURLTarget.resolve(url) {
        case .browser(let value):
            return openURLInRightPanelBrowser(value, workspaceID: workspaceID)
        case .localDocument(let path, let format):
            Self.addRecentFile(path)
            return services.send(.createWebPanel(
                workspaceID: workspaceID,
                panel: WebPanelState(definition: .localDocument, localDocument: LocalDocumentState(filePath: path, format: format)),
                placement: .rightPanel
            ))
        case .external(let url):
            return services.openExternally(url, parent: nil)
        }
    }

    /// Shows the Getting Started page, reusing an open one.
    public func openGettingStarted(workspaceID: UUID) {
        guard let workspace = services.state.workspacesByID[workspaceID] else { return }
        if let tab = workspace.rightAuxPanel.orderedTabs.first(where: { tab in
            guard case .web(let web) = tab.panelState, web.definition == .browser else { return false }
            return (web.currentURL ?? web.initialURL)?.hasPrefix(BrowserLinkRouting.gettingStartedURL) == true
        }) {
            services.send(.selectRightAuxPanelTab(workspaceID: workspaceID, tabID: tab.id, focus: true))
            return
        }
        services.send(.createWebPanel(
            workspaceID: workspaceID,
            panel: WebPanelState(definition: .browser, title: "Get Started", initialURL: BrowserLinkRouting.gettingStartedURL),
            placement: .rightPanel
        ))
    }

    /// Adds a file to GTK's recent files (shown in the open dialog's Recent
    /// list and the desktop's recent documents).
    static func addRecentFile(_ path: String) {
        guard let manager = gtk_recent_manager_get_default() else { return }
        let uri = URL(fileURLWithPath: path).absoluteString
        _ = gtk_recent_manager_add_item(manager, uri)
    }
}

extension LinuxAppController {
    /// Installs the WebKitGTK panel host for right-panel tabs and web
    /// panels in splits. Call before `run`.
    @discardableResult
    public func installWebPanels() -> WebPanelHost {
        if let existing = hosts.rightPanel as? WebPanelHost { return existing }
        let host = WebPanelHost(store: store)
        hosts.web = host
        hosts.rightPanel = host
        hosts.windowCommandHandlers.append(host)
        host.onSlotUnmapped = { [weak self] in self?.releaseHiddenWebPagesSoon() }
        WebPanelAutomation.install(host: host)
        installDesktopAutomation()
        return host
    }

    public var webPanelHost: WebPanelHost? { hosts.rightPanel as? WebPanelHost }
}
