import CGtk
import CWebKitGtk
import CoreState
import Foundation

/// Scratchpad panel: the generated `scratchpad-panel` bundle (served as
/// `toastty://scratchpad/`) rendering the panel's stored HTML document in its
/// sandboxed iframe. Bootstrap delivery over `toasttyScratchpadPanel`;
/// trusted http(s) link clicks reach native through
/// `toasttyScratchpadExternalLink` in an isolated script world (generated
/// HTML cannot post to it), and open a right-panel browser tab. A new
/// document revision in state reloads the bootstrap.
@MainActor
public final class ScratchpadPanelController: WebPanelController {
    public private(set) var currentBootstrap: ScratchpadPanelBootstrap?
    public private(set) var isBridgeReady = false
    public private(set) var renderedRevision: Int?
    private var pendingBootstrapScript: String?
    private var theme: ScratchpadPanelTheme
    private let zoomLabel = Gtk.label("", classes: ["monospace", "heading"], ellipsize: false)
    private let zoomBadge = Gtk.vbox(classes: ["osd"])
    private var hideZoomBadge: guint = 0

    // Like WKWebView magnification, this follows the view across tab and
    // split moves, and is never written to the document or window settings.
    public var magnification: Double = 1 {
        didSet {
            guard magnification != oldValue else { return }
            if isBridgeReady { applyMagnification() }
            showZoomBadge()
        }
    }

    /// Every message from the page's bridge, for the app logic's
    /// diagnostics (`panel.scratchpad.state`).
    public var onBridgeMessage: (([String: Any]) -> Void)?

    nonisolated static let entryURI = "toastty://scratchpad/index.html"

    init(panelID: UUID, webState: WebPanelState, windowID: UUID, services: any WebPanelServices) {
        theme = LinuxTheme.isDark ? .dark : .light
        super.init(
            panelID: panelID, webState: webState, windowID: windowID, services: services,
            session: WebKitEnvironment.shared.ephemeralSession,
            settings: WebKitEnvironment.settings(developerExtras: WebKitEnvironment.developerExtrasEnabled),
            classes: ["scratchpad-panel"]
        )
        useHostBackground()
        let overlay = gtk_overlay_new()!
        Gtk.expand(overlay)
        gtk_overlay_set_child(cast(overlay), webViewWidget)
        gtk_widget_set_halign(zoomBadge, GTK_ALIGN_CENTER)
        gtk_widget_set_valign(zoomBadge, GTK_ALIGN_START)
        gtk_widget_set_can_target(zoomBadge, 0)
        Gtk.margins(zoomBadge, top: 12)
        Gtk.margins(zoomLabel, top: 8, bottom: 8, start: 12, end: 12)
        Gtk.append(zoomBadge, zoomLabel)
        Gtk.setVisible(zoomBadge, false)
        gtk_overlay_add_overlay(cast(overlay), zoomBadge)
        Gtk.append(root, overlay)

        registerMessageHandler(ScratchpadBridgeScript.handlerName) { [weak self] json in
            guard let self, let json, let data = json.data(using: .utf8),
                  let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            self.handle(body)
        }
        registerMessageHandler(ScratchpadBridgeScript.externalLinkHandlerName, world: ScratchpadBridgeScript.externalLinkWorldName) { [weak self] json in
            guard let self else { return }
            let body = json.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8), options: [.fragmentsAllowed]) as? String }
            guard let url = ScratchpadBridgeScript.externalLinkURL(fromMessage: body) else { return }
            _ = self.services.openSecondaryURL(url, fromPanelID: self.panelID)
        }
        addUserScript(ScratchpadBridgeScript.externalLinkJavaScript, world: ScratchpadBridgeScript.externalLinkWorldName, allFrames: true, atStart: true)
        WebSignal.decidePolicy(webViewWidget) { decision, type in
            guard type != WEBKIT_POLICY_DECISION_TYPE_RESPONSE.rawValue,
                  let action = webkit_navigation_policy_decision_get_navigation_action(cast(decision)) else { return false }
            let uri = webkit_navigation_action_get_request(action).flatMap { webkit_uri_request_get_uri($0) }.map { String(cString: $0) } ?? ""
            if Self.allowsNavigation(to: uri) { return false }
            webkit_policy_decision_ignore(cast(decision))
            return true
        }
        reloadBootstrap()
        webkit_web_view_load_uri(webView, Self.entryURI)
    }

    /// A revision number from the bridge, or nil for anything that is not a
    /// whole number in `Int` range (`1e100`, `1.5`, `NaN`, a string).
    nonisolated static func revision(_ value: Any?) -> Int? {
        if let number = value as? Int { return number }
        return (value as? Double).flatMap { Int(exactly: $0) }
    }

    /// The bundle page itself and its `about:srcdoc` content frame only.
    nonisolated static func allowsNavigation(to uri: String) -> Bool {
        uri.hasPrefix("about:") || uri == entryURI || uri == "toastty://scratchpad/" || uri.hasPrefix(entryURI + "#")
    }

    /// `body` is untrusted: the generated document's `allow-scripts` iframe
    /// can post to this handler too, and WebKitGTK does not report a
    /// message's source frame (macOS drops non-main-frame messages). Every
    /// case only records state, and numbers are converted exactly.
    private func handle(_ body: [String: Any]) {
        onBridgeMessage?(body)
        switch body["type"] as? String {
        case "bridgeReady":
            // A fresh page: (re)deliver the current bootstrap.
            isBridgeReady = true
            if magnification != 1 { applyMagnification() }
            pendingBootstrapScript = currentBootstrap?.deliveryJavaScript()
            pushBootstrap()
        case "renderReady":
            renderedRevision = Self.revision(body["revision"])
        case "consoleMessage":
            record("console.\(body["level"] as? String ?? "info"): \(body["message"] as? String ?? "")")
        case "javascriptError":
            record("js error: \(body["message"] as? String ?? "")")
        case "unhandledRejection":
            record("unhandled rejection: \(body["reason"] as? String ?? "")")
        case "cspViolation":
            record("csp: \(body["violatedDirective"] as? String ?? "") \(body["blockedURI"] as? String ?? "")")
        default:
            break
        }
    }

    /// WebKitGTK page zoom would resize the iframe's layout viewport. Scale
    /// its persistent parent instead, leaving the sandbox and its own scroll
    /// position intact. Read the old scale and offsets in the same script so
    /// repeated keys stay centered even before the next frame is painted.
    private func applyMagnification() {
        evaluate("""
        (() => {
          const shell = document.getElementById("root");
          const scale = \(magnification);
          const ratio = scale / Number(shell.style.scale || 1);
          const x = (scrollX + innerWidth / 2) * ratio - innerWidth / 2;
          const y = (scrollY + innerHeight / 2) * ratio - innerHeight / 2;
          document.body.style.overflow = scale === 1 ? "" : "auto";
          shell.style.transformOrigin = "0 0";
          shell.style.scale = scale === 1 ? "" : String(scale);
          window.scrollTo(Math.round(x), Math.round(y));
        })()
        """)
    }

    private func showZoomBadge() {
        Gtk.setLabel(zoomLabel, "Zoom \(Int((magnification * 100).rounded()))%")
        Gtk.setVisible(zoomBadge, true)
        MainLoop.cancel(hideZoomBadge)
        hideZoomBadge = MainLoop.timeout(milliseconds: 1200) { [weak self] in
            guard let self else { return false }
            Gtk.setVisible(self.zoomBadge, false)
            self.hideZoomBadge = 0
            return false
        }
    }

    func reloadBootstrap() {
        let bootstrap = ScratchpadPanelBootstrap.make(webState: webState, theme: theme) { [services] id in
            try services.scratchpadDocument(documentID: id)
        }
        currentBootstrap = bootstrap
        pendingBootstrapScript = bootstrap.deliveryJavaScript()
        if bootstrap.displayName != webState.title {
            services.webPanelMetadataDidChange(panelID: panelID, title: bootstrap.displayName, url: nil)
        }
        pushBootstrap()
    }

    private func pushBootstrap() {
        guard isBridgeReady, let script = pendingBootstrapScript else { return }
        evaluate(script) { [weak self] result in
            guard let self else { return }
            if case .success(let value) = result, WebJavaScript.bool(value), self.pendingBootstrapScript == script {
                self.pendingBootstrapScript = nil
            }
        }
    }

    override func update(_ webState: WebPanelState, windowID: UUID) {
        let previous = self.webState.scratchpad
        super.update(webState, windowID: windowID)
        if previous?.revision != webState.scratchpad?.revision || previous?.documentID != webState.scratchpad?.documentID {
            reloadBootstrap()
        }
    }

    override func applyTheme(isDark: Bool) {
        let next: ScratchpadPanelTheme = isDark ? .dark : .light
        guard next != theme else { return }
        theme = next
        reloadBootstrap()
    }

    override func focusContent() {
        gtk_widget_grab_focus(webViewWidget)
        if isBridgeReady { evaluate(ScratchpadBridgeScript.focusActiveContent) }
    }

    override func automationFacts() -> [String: String] {
        [
            "kind": "scratchpad",
            "zoom": String(format: "%.2f", magnification),
            "title": currentBootstrap?.displayName ?? "",
            "bridgeReady": "\(isBridgeReady)",
            "documentID": currentBootstrap?.documentID?.uuidString ?? "",
            "revision": "\(currentBootstrap?.revision ?? -1)",
            "renderedRevision": "\(renderedRevision ?? -1)",
            "missingDocument": "\(currentBootstrap?.missingDocument ?? true)",
            "theme": theme.rawValue,
        ]
    }

    /// A new web process starts with a fresh page: wait for its
    /// `bridgeReady`, then deliver the current document again.
    override func reloadAfterTermination() {
        isBridgeReady = false
        renderedRevision = nil
        reloadBootstrap()
        webkit_web_view_load_uri(webView, Self.entryURI)
    }

    /// Public entry for the app-logic seam (`LinuxScratchpadPanelHost.reloadDocument`).
    public func reloadDocument() { reloadBootstrap() }
}
