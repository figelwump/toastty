import CGtk
import CoreState
import Foundation

/// One "Recently opened" entry in the empty right panel (a local document,
/// a Scratchpad or a browser page, as macOS lists them).
public struct RightPanelRecentEntry: Equatable {
    public let title: String
    public let iconName: String

    public init(title: String, iconName: String) {
        self.title = title
        self.iconName = iconName
    }
}

/// The items the empty right panel offers to reopen. The app-logic frontend
/// supplies the shared `AppStore`'s recent items; without it the menu hides.
@MainActor
public protocol RightPanelRecentsSource: AnyObject {
    /// The newest first, at most `RightPanelController.recentMenuLimit`.
    func recentEntries() -> [RightPanelRecentEntry]
    /// Reopens the entry at `index` of `recentEntries()` in `workspaceID`.
    func openRecentEntry(at index: Int, workspaceID: UUID)
}

/// The right panel (second `AdwOverlaySplitView`, end side): an `AdwTabView`
/// of the selected workspace tab's right-panel tabs, or an empty state.
@MainActor
public final class RightPanelController {
    /// As macOS (`RightPanelRecentItemsStore.defaultMenuItemLimit`).
    public static let recentMenuLimit = 10
    public static var recentsSource: (any RightPanelRecentsSource)?
    private let recentButton: WidgetPtr
    private let addButton: WidgetPtr
    private var shownRecentEntries: [RightPanelRecentEntry]?
    public let root: WidgetPtr
    private let windowID: UUID
    private let store: any LinuxStoreBinding
    private let hosts: PanelHostRegistry
    private let tabs = TabViewSync()
    private let content: WidgetPtr
    private let tabBar: WidgetPtr
    private let header: WidgetPtr
    private var workspaceID: UUID?
    private var lastFocusedPanelID: UUID?

    public init(windowID: UUID, store: any LinuxStoreBinding, hosts: PanelHostRegistry) {
        self.windowID = windowID
        self.store = store
        self.hosts = hosts

        root = adw_toolbar_view_new()
        Gtk.addClasses(root, ["right-panel"])
        header = adw_header_bar_new()!
        adw_header_bar_set_title_widget(cast(header), adw_window_title_new("Right Panel", nil))
        // As macOS's right-panel Add menu.
        addButton = gtk_menu_button_new()!
        gtk_menu_button_set_icon_name(cast(addButton), "list-add-symbolic")
        Gtk.addClasses(addButton, ["flat"])
        gtk_widget_set_tooltip_text(addButton, "Add to Right Panel")
        Gtk.setName(addButton, "right-panel.tabs.add")
        adw_header_bar_pack_start(cast(header), addButton)
        adw_toolbar_view_add_top_bar(cast(root), header)

        tabBar = widget(adw_tab_bar_new()!)
        adw_tab_bar_set_view(cast(tabBar), tabs.view)
        adw_tab_bar_set_autohide(cast(tabBar), 1)
        adw_toolbar_view_add_top_bar(cast(root), tabBar)

        content = gtk_stack_new()
        gtk_stack_add_named(cast(content), tabs.widget, "tabs")
        // As macOS's empty right panel: open a file, a new Scratchpad or a
        // browser, or reopen a recent item (a closed Scratchpad keeps its
        // document, so it comes back as it was).
        let empty = adw_status_page_new()!
        Gtk.addClasses(empty, ["compact", "right-panel-empty"])
        Gtk.setName(empty, "right-panel.empty")
        adw_status_page_set_icon_name(cast(empty), "view-dual-symbolic")
        adw_status_page_set_title(cast(empty), "Nothing Open")
        let actions = Gtk.vbox(spacing: 8, classes: ["right-panel-empty-actions"])
        gtk_widget_set_size_request(actions, 260, -1)
        gtk_widget_set_halign(actions, GTK_ALIGN_CENTER)
        Gtk.append(actions, Self.emptyAction(
            "Open local file", "Open a file from this computer.", icon: "document-open-symbolic",
            action: "win.local-document.open", name: "right-panel.empty.open-local-file"
        ))
        Gtk.append(actions, Self.emptyAction(
            "New scratchpad", "Start a blank, unbound scratchpad.", icon: "document-edit-symbolic",
            action: "win.scratchpad.create", name: "right-panel.empty.new-scratchpad"
        ))
        Gtk.append(actions, Self.emptyAction(
            "Open browser", "Start with a blank page.", icon: "web-browser-symbolic",
            action: "win.browser.create", name: "right-panel.empty.open-browser"
        ))
        recentButton = gtk_menu_button_new()!
        Gtk.addClasses(recentButton, ["card", "right-panel-empty-action"])
        Gtk.setName(recentButton, "right-panel.empty.recently-opened")
        gtk_menu_button_set_child(cast(recentButton), Self.emptyActionContent(
            "Recently opened", "Reopen a file, Scratchpad, or browser page.", icon: "document-open-recent-symbolic",
            trailingIcon: "pan-down-symbolic"
        ))
        Gtk.setVisible(recentButton, false)
        Gtk.append(actions, recentButton)
        adw_status_page_set_child(cast(empty), actions)
        gtk_stack_add_named(cast(content), empty, "empty")
        adw_toolbar_view_set_content(cast(root), content)

        tabs.onSelect = { [weak self] tabID in
            guard let self, let workspaceID = self.workspaceID else { return }
            self.store.sendNavigation(.selectRightAuxPanelTab(workspaceID: workspaceID, tabID: tabID, focus: true))
        }
        tabs.onCloseRequest = { [weak self] tabID in
            guard let self, let workspaceID = self.workspaceID else { return }
            let close: @MainActor () -> Void = { [weak self] in
                _ = self?.store.send(.closeRightAuxPanelTab(workspaceID: workspaceID, tabID: tabID))
            }
            if let panelID = self.store.state.workspacesByID[workspaceID]?.rightAuxPanel.tabsByID[tabID]?.panelID,
               self.hosts.rightPanel.confirmClose(panelID: panelID, parent: self.root, proceed: close) {
                return
            }
            close()
        }
        hosts.rightPanel.observeTabDecorations { [weak self] panelID in
            self?.refreshDecoration(panelID: panelID)
        }
        installRecentActions()
    }

    private static func emptyActionContent(_ title: String, _ subtitle: String, icon: String, trailingIcon: String? = nil) -> WidgetPtr {
        let row = Gtk.hbox(spacing: 12)
        Gtk.margins(row, top: 8, bottom: 8, start: 4, end: 4)
        let image = Gtk.image(icon, pixelSize: 16, classes: ["dim-label"])
        gtk_widget_set_valign(image, GTK_ALIGN_CENTER)
        Gtk.append(row, image)
        let text = Gtk.vbox(spacing: 2)
        gtk_widget_set_hexpand(text, 1)
        Gtk.append(text, Gtk.label(title, classes: ["heading"]))
        let detail = Gtk.label(subtitle, classes: ["caption", "dim-label"], ellipsize: false)
        gtk_label_set_wrap(cast(detail), 1)
        Gtk.append(text, detail)
        Gtk.append(row, text)
        if let trailingIcon {
            let chevron = Gtk.image(trailingIcon, pixelSize: 12, classes: ["dim-label"])
            gtk_widget_set_valign(chevron, GTK_ALIGN_CENTER)
            Gtk.append(row, chevron)
        }
        return row
    }

    private static func emptyAction(_ title: String, _ subtitle: String, icon: String, action: String, name: String) -> WidgetPtr {
        let button = gtk_button_new()!
        Gtk.addClasses(button, ["card", "right-panel-empty-action"])
        Gtk.setName(button, name)
        gtk_button_set_child(cast(button), emptyActionContent(title, subtitle, icon: icon))
        gtk_actionable_set_action_name(cast(button), action)
        return button
    }

    /// `recent.open-<index>` reopens the shown menu's entry at that index.
    private func installRecentActions() {
        let group = g_simple_action_group_new()!
        for index in 0..<Self.recentMenuLimit {
            let action = g_simple_action_new("open-\(index)", nil)!
            Signal.connectPointer(action, "activate") { [weak self] _ in
                guard let self, let workspaceID = self.workspaceID else { return }
                Self.recentsSource?.openRecentEntry(at: index, workspaceID: workspaceID)
            }
            g_action_map_add_action(cast(group), cast(action))
            g_object_unref(UnsafeMutableRawPointer(action))
        }
        gtk_widget_insert_action_group(root, "recent", cast(group))
        g_object_unref(UnsafeMutableRawPointer(group))
    }

    /// Fills the Add menu's "Recently Opened" submenu, and shows the empty
    /// panel's "Recently opened" menu while there is something to reopen.
    private func renderRecents() {
        let entries = Array((Self.recentsSource?.recentEntries() ?? []).prefix(Self.recentMenuLimit))
        guard entries != shownRecentEntries else { return }
        shownRecentEntries = entries
        Gtk.setVisible(recentButton, entries.isEmpty == false)
        let recent = g_menu_new()!
        for (index, entry) in entries.enumerated() {
            let item = g_menu_item_new(entry.title, "recent.open-\(index)")!
            if let icon = g_themed_icon_new(entry.iconName) {
                g_menu_item_set_icon(item, icon)
                g_object_unref(UnsafeMutableRawPointer(icon))
            }
            g_menu_append_item(recent, item)
            g_object_unref(UnsafeMutableRawPointer(item))
        }
        gtk_menu_button_set_menu_model(cast(recentButton), cast(recent))

        let add = g_menu_new()!
        let open = g_menu_new()!
        g_menu_append(open, "Open Local File…", "win.local-document.open")
        g_menu_append(open, "New Scratchpad", "win.scratchpad.create")
        g_menu_append(open, "Open Browser", "win.browser.create")
        g_menu_append_section(add, nil, cast(open))
        g_object_unref(UnsafeMutableRawPointer(open))
        let recentSection = g_menu_new()!
        if entries.isEmpty {
            // No action: GTK shows it disabled, as macOS's "No Recent Items".
            let none = g_menu_new()!
            g_menu_append(none, "No Recent Items", "recent.none")
            g_menu_append_submenu(recentSection, "Recently Opened", cast(none))
            g_object_unref(UnsafeMutableRawPointer(none))
        } else {
            g_menu_append_submenu(recentSection, "Recently Opened", cast(recent))
        }
        g_menu_append_section(add, nil, cast(recentSection))
        g_object_unref(UnsafeMutableRawPointer(recentSection))
        gtk_menu_button_set_menu_model(cast(addButton), cast(add))
        g_object_unref(UnsafeMutableRawPointer(add))
        g_object_unref(UnsafeMutableRawPointer(recent))
    }

    /// Adds a control at the end of the header bar, such as the workspace
    /// page's Keep in Workspace pin.
    public func addHeaderEndWidget(_ widget: WidgetPtr) {
        adw_header_bar_pack_end(cast(header), widget)
    }

    private func refreshDecoration(panelID: UUID) {
        guard let workspaceID,
              let panel = store.state.workspacesByID[workspaceID]?.rightAuxPanel,
              let tabID = panel.tabID(containingPanelID: panelID),
              let decoration = hosts.rightPanel.tabDecoration(panelID: panelID) else { return }
        tabs.applyDecoration(decoration, toTab: tabID)
    }

    public func render(_ state: AppState) {
        guard let selection = state.workspaceSelection(in: windowID) else {
            tabs.sync([], selectedID: nil)
            renderRecents()
            gtk_stack_set_visible_child_name(cast(content), "empty")
            return
        }
        workspaceID = selection.workspaceID
        let panel = selection.workspace.rightAuxPanel
        let items = panel.orderedTabs.map { tab in
            TabItem(
                id: tab.id,
                title: tab.panelState.notificationLabel,
                child: hosts.contentWidget(
                    for: tab.panelID,
                    panel: tab.panelState,
                    workspaceID: selection.workspaceID,
                    windowID: windowID,
                    inRightPanel: true
                ),
                decoration: hosts.rightPanel.tabDecoration(panelID: tab.panelID)
            )
        }
        for tab in panel.orderedTabs { hosts.update(panelID: tab.panelID, panel: tab.panelState) }
        tabs.sync(items, selectedID: panel.activeTabID)
        renderRecents()
        gtk_stack_set_visible_child_name(cast(content), items.isEmpty ? "empty" : "tabs")
        if panel.focusedPanelID != lastFocusedPanelID {
            lastFocusedPanelID = panel.focusedPanelID
            if let focused = panel.focusedPanelID { hosts.focus(panelID: focused) }
        }
    }
}
