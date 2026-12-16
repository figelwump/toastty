import CGtk
import CGtkShim
import Foundation

public enum LinuxColorSchemePreference: String, CaseIterable, Sendable {
    case system
    case light
    case dark

    public var title: String {
        switch self {
        case .system: return "Follow System"
        case .light: return "Light"
        case .dark: return "Dark"
        }
    }

    var adwScheme: AdwColorScheme {
        switch self {
        case .system: return ADW_COLOR_SCHEME_DEFAULT
        case .light: return ADW_COLOR_SCHEME_FORCE_LIGHT
        case .dark: return ADW_COLOR_SCHEME_FORCE_DARK
        }
    }
}

/// Host chrome uses libadwaita's surfaces, text and desktop accent.
/// Toastty owns semantic colors for task and session states, with separate
/// foreground colors so small labels remain legible in both appearances.
@MainActor
public enum LinuxTheme {
    private static var provider: OpaquePointer?
    private static var scaleProvider: OpaquePointer?

    public static func install(interfaceScale: Double = 1) {
        guard provider == nil, let display = gdk_display_get_default() else { return }
        let cssProvider = gtk_css_provider_new()!
        let manager = adw_style_manager_get_default()!
        func updatePalette() {
            gtk_css_provider_load_from_string(cssProvider, compatibleCSS(stylesheet(isDark: isDark)))
        }
        updatePalette()
        gtk_style_context_add_provider_for_display(display, OpaquePointer(cssProvider), guint(GTK_STYLE_PROVIDER_PRIORITY_APPLICATION))
        provider = OpaquePointer(cssProvider)

        let scale = gtk_css_provider_new()!
        gtk_style_context_add_provider_for_display(display, OpaquePointer(scale), guint(GTK_STYLE_PROVIDER_PRIORITY_APPLICATION))
        scaleProvider = OpaquePointer(scale)
        applyInterfaceScale(interfaceScale)
        // Includes desktop preference changes while Follow System is selected.
        Signal.notify(manager, "dark") { updatePalette() }
    }

    /// Scale each GTK root once. Descendants retain their relative sizes,
    /// and GTK keeps resolving the base font and DPI from the desktop.
    static func applyInterfaceScale(_ scale: Double) {
        guard let scaleProvider else { return }
        let percent = Int((scale * 100).rounded())
        let css = percent == 100 ? "" : "window { font-size: \(percent)%; }"
        gtk_css_provider_load_from_string(cast(scaleProvider), css)
    }

    public static func apply(_ preference: LinuxColorSchemePreference) {
        adw_style_manager_set_color_scheme(adw_style_manager_get_default(), preference.adwScheme)
    }

    /// The preference whose scheme the style manager currently forces.
    public static var appliedPreference: LinuxColorSchemePreference {
        let scheme = adw_style_manager_get_color_scheme(adw_style_manager_get_default())
        return LinuxColorSchemePreference.allCases.first { $0.adwScheme == scheme } ?? .system
    }

    public static var isDark: Bool {
        adw_style_manager_get_dark(adw_style_manager_get_default()).bool
    }

    /// Name of the current system accent (`blue`, `teal`, … ; Ubuntu's Yaru
    /// accents map onto these through the portal).
    public static var accentName: String {
        String(cString: toastty_adw_accent_name())
    }

    /// GTK 4.14 (Ubuntu 24.04) only understands symbolic colors and its
    /// original shade/alpha functions. Translate our small, fixed palette
    /// vocabulary on that GTK, including CSS loaded by the other providers.
    static func compatibleCSS(_ css: String) -> String {
        gtk_check_version(4, 16, 0) == nil ? css : legacyCSS(css)
    }

    static func legacyCSS(_ css: String) -> String {
        let references = /var\(--([a-z-]+)\)/
        var result = css.replacing(references) { match in
            let name = String(match.1)
            if name == "toastty-card-radius" { return "12px" }
            return "@" + name.replacingOccurrences(of: "-", with: "_")
        }
        // The modern scoped accent overrides used by suggested-action
        // buttons have no direct equivalent in GTK 4.14.
        result = result.replacing(/(?s)\.task-success-action \{.*?\}/, with: """
        .task-success-action { background-color: shade(@success_bg_color, 0.65); color: @success_fg_color; }
        .task-success-action:hover { background-color: shade(@success_bg_color, 0.75); }
        """)
        let palettes = /(?s):root \{(.*?)\}/
        result = result.replacing(palettes) { palette in
            palette.1.matches(of: /--(toastty-[a-z-]+): (#[a-f0-9]+);/).map { declaration in
                "@define-color \(declaration.1.replacingOccurrences(of: "-", with: "_")) \(declaration.2);"
            }.joined(separator: "\n")
        }
        return result.replacing(/color-mix\(in srgb, ([@#][a-z_0-9]+) ([0-9]+)%, transparent\)/) { match in
            guard let percent = Double(match.2) else { return String(match.0) }
            return "alpha(\(match.1), \(percent / 100))"
        }
    }

    /// Keep saturated fills (dots, badges, button backgrounds) distinct from
    /// text over neutral or tinted surfaces.
    static func stylesheet(isDark: Bool) -> String {
        let declarations = foregroundPalette.map { tone in
            "  --toastty-\(tone.name)-text: \(isDark ? tone.dark : tone.light);"
        }.joined(separator: "\n")
        return ":root {\n\(declarations)\n}\n" + css
    }

    static let foregroundPalette: [(name: String, light: String, dark: String)] = [
        ("working", "#774800", "#f1bc61"),
        ("approval", "#774800", "#f1bc61"),
        ("ready", "#23634f", "#82d4b7"),
        ("error", "#aa3136", "#ff9a9a"),
        ("waiting", "#675335", "#dccaaf"),
        ("later", "#694395", "#d0abf4"),
        ("review", "#254f91", "#a6caff"),
        ("question", "#774800", "#f1bc61"),
        ("to-ship", "#694395", "#dcb7f6"),
        ("done", "#286438", "#a4dfa6"),
        ("quiet", "#695f54", "#beb4a7"),
        ("new", "#a53d21", "#ff9e80"),
        ("card-review", "#254f91", "#a6caff"),
        ("card-stopped", "#aa3136", "#ff9a9a"),
        ("card-released", "#694395", "#dcb7f6"),
        ("card-done", "#286438", "#a4dfa6"),
        ("card-question", "#774800", "#f1bc61"),
        ("card-amber", "#774800", "#f1bc61"),
    ]

    private static let css = """
    /* ---- Toastty Linux host chrome ---------------------------------- */
    /* toastty_clock_spinner (CGtkShim): Adwaita hides a spinner that is not
       :checked; this one draws its own turn. Placed first so the per-context
       sizes below win. */
    spinner.clock-spinner { opacity: 1; min-width: 16px; min-height: 16px; }
    :root {
      --toastty-working: #e8a635;
      --toastty-approval: #e8a635;
      --toastty-ready: #4fa58a;
      --toastty-error: #e55c5c;
      --toastty-idle: #a8977f;
      --toastty-waiting: #c1aa8a;
      --toastty-later: #a77bd6;
      --toastty-card-radius: 12px;
      --toastty-terminal-bg: #1d1d20;
      --toastty-terminal-fg: #e8e4df;
      --toastty-card-review: #6e9fe6;
      --toastty-card-stopped: #e55c5c;
      --toastty-card-released: #b98ce0;
      --toastty-card-done: #7cc47f;
      --toastty-card-question: #e8a635;
      --toastty-card-amber: #e8930c;
      --toastty-card-ink: #1c1917;
    }

    /* Adwaita sizes narrow view-switcher labels in rem, relative to
       GTK's default rather than the containing window. */
    viewswitcher button > stack > box.narrow { font-size: 0.75em; }

    /* Sidebar */
    .toastty-sidebar { background-color: var(--sidebar-bg-color); }
    .toastty-sidebar list.workspace-list { background: transparent; padding: 4px 6px 10px 6px; }
    .toastty-sidebar list.workspace-list > row {
      background: transparent; padding: 0; margin: 3px 0; border-radius: var(--toastty-card-radius);
      outline-offset: -2px;
    }
    .toastty-sidebar list.workspace-list > row:hover { background: transparent; }
    .workspace-card {
      border-radius: var(--toastty-card-radius);
      padding: 9px 10px 9px 12px;
      background-color: alpha(currentColor, 0.035);
      border: 1px solid alpha(currentColor, 0.05);
      transition: background-color 120ms ease-out, border-color 120ms ease-out;
    }
    .workspace-card:hover { background-color: alpha(currentColor, 0.07); }
    .workspace-card.selected {
      background-color: color-mix(in srgb, var(--accent-bg-color) 16%, transparent);
      border-color: color-mix(in srgb, var(--accent-bg-color) 40%, transparent);
    }
    .workspace-card.drop-target { border-color: var(--accent-color); border-style: dashed; }
    .workspace-card .workspace-title { font-weight: 600; }
    .workspace-card.unvisited .workspace-title { font-weight: 800; }
    .workspace-card .workspace-subtitle { font-size: 0.82em; opacity: 0.62; font-family: monospace; }
    .workspace-card.selected .workspace-subtitle { opacity: 0.78; }

    .session-row { border-radius: 8px; padding: 3px 6px 3px 4px; margin-top: 2px; }
    .session-row:hover { background-color: alpha(currentColor, 0.06); }
    .session-row.focused { background-color: alpha(currentColor, 0.09); }
    .session-row.attention-ready { background-color: color-mix(in srgb, var(--toastty-ready) 14%, transparent); }
    .session-row.attention-approval { background-color: color-mix(in srgb, var(--toastty-approval) 13%, transparent); }
    .session-row.attention-error { background-color: color-mix(in srgb, var(--toastty-error) 13%, transparent); }
    .session-row .session-name { font-size: 0.92em; font-weight: 500; }
    .session-row.unread .session-name { font-weight: 700; }
    .session-row .session-agent { font-size: 0.78em; font-family: monospace; opacity: 0.6; }
    .session-row .session-summary { font-size: 0.82em; opacity: 0.7; }
    .session-row .session-summary.waiting { color: var(--toastty-waiting-text); opacity: 1; }

    .status-dot { min-width: 8px; min-height: 8px; border-radius: 999px; margin: 0 2px; background-color: var(--toastty-idle); }
    .status-dot.working { background-color: var(--toastty-working); }
    .status-dot.needs-approval { background-color: var(--toastty-approval); box-shadow: 0 0 0 3px color-mix(in srgb, var(--toastty-approval) 25%, transparent); }
    .status-dot.ready { background-color: var(--toastty-ready); }
    .status-dot.error { background-color: var(--toastty-error); }
    .status-dot.idle { background-color: var(--toastty-idle); }

    .status-chip { font-size: 0.72em; font-weight: 700; border-radius: 6px; padding: 0 6px; }
    .status-chip.needs-approval { color: var(--toastty-approval-text); background-color: color-mix(in srgb, var(--toastty-approval) 16%, transparent); }
    .status-chip.error { color: var(--toastty-error-text); background-color: color-mix(in srgb, var(--toastty-error) 14%, transparent); }
    .status-chip.ready { color: var(--toastty-ready-text); background-color: color-mix(in srgb, var(--toastty-ready) 14%, transparent); }
    .status-chip.waiting { color: var(--toastty-waiting-text); background-color: color-mix(in srgb, var(--toastty-waiting) 14%, transparent); }

    .later-flag { color: var(--toastty-later-text); }

    .count-badge {
      font-size: 0.75em; font-weight: 700; min-width: 16px; min-height: 16px; padding: 0 5px;
      border-radius: 999px; background-color: var(--accent-bg-color); color: var(--accent-fg-color);
    }
    .count-badge.quiet { background-color: alpha(currentColor, 0.12); color: inherit; }
    /* macOS workspaceAgentCountBadge: muted text, working tint while active. */
    .agent-count-badge {
      font-size: 0.75em; font-weight: 600; min-height: 16px; padding: 0 7px;
      border-radius: 999px; background-color: alpha(currentColor, 0.1); color: alpha(currentColor, 0.65);
    }
    .agent-count-badge.active { background-color: color-mix(in srgb, var(--toastty-working) 15%, transparent); }
    .agent-count-badge spinner { min-width: 8px; min-height: 8px; }

    .shortcut-hint {
      font-family: monospace; font-size: 0.74em; font-weight: 600;
      padding: 1px 6px; border-radius: 6px;
      background-color: alpha(currentColor, 0.1); border: 1px solid alpha(currentColor, 0.12);
    }

    /* Workspace content */
    .workspace-content { background-color: var(--window-bg-color); }
    .split-root { padding: 6px; }
    paned.toastty-split > separator { background: transparent; min-width: 6px; min-height: 6px; }
    paned.toastty-split > separator:hover { background-color: alpha(var(--accent-bg-color), 0.25); }
    .split-resize-handle { background: transparent; }
    .split-resize-handle:hover { background-color: alpha(var(--accent-bg-color), 0.25); }

    .panel-frame {
      border-radius: var(--toastty-card-radius);
      background-color: var(--toastty-terminal-bg);
      color: var(--toastty-terminal-fg);
      border: 1px solid alpha(black, 0.18);
      box-shadow: 0 1px 2px alpha(black, 0.08);
    }
    .panel-frame.focused {
      border-color: var(--accent-bg-color);
      box-shadow: 0 0 0 1px var(--accent-bg-color), 0 2px 6px alpha(black, 0.12);
    }
    .panel-frame.sibling-unfocused .panel-header .panel-title { opacity: 0.6; }
    .panel-frame:not(.focused) { border-color: alpha(white, 0.06); }
    .panel-frame.web { background-color: var(--view-bg-color); color: var(--view-fg-color); }
    .panel-header { padding: 3px 4px 3px 10px; min-height: 26px; border-bottom: 1px solid alpha(white, 0.06); }
    .panel-frame.web .panel-header { border-bottom-color: alpha(currentColor, 0.08); }
    .panel-header .panel-title { font-size: 0.85em; font-weight: 600; opacity: 0.85; }
    .panel-frame.focused .panel-header .panel-title { opacity: 1; }
    .panel-header .panel-subtitle { font-size: 0.78em; font-family: monospace; opacity: 0.5; }
    .panel-header button { min-height: 20px; min-width: 20px; padding: 2px; border-radius: 6px; color: inherit; }
    .panel-header .unread-dot { min-width: 7px; min-height: 7px; border-radius: 999px; background-color: var(--toastty-ready); }
    .zoom-banner {
      font-size: 0.8em; font-weight: 700; padding: 2px 10px; border-radius: 999px;
      background-color: var(--accent-bg-color); color: var(--accent-fg-color);
    }
    .workspace-task-control popover button { min-height: 28px; padding: 2px 8px; }
    .workspace-task-control .workspace-task-done { color: var(--toastty-done-text); }
    .workspace-task-status { font-size: 0.9em; }
    .workspace-task-status-dot { min-width: 8px; min-height: 8px; border-radius: 999px; background-color: var(--toastty-working); }
    .workspace-task-separator { margin: 8px 2px 8px 4px; }
    /* Use the theme's success hue, dark enough for the small white label
       even on hover. Keep the suggested-action button's native states. */
    .task-success-action {
      --accent-bg-color: color-mix(in srgb, var(--success-bg-color) 60%, black);
      --accent-fg-color: var(--success-fg-color);
      --accent-color: var(--success-color);
    }

    .terminal-placeholder { font-family: monospace; font-size: 11pt; padding: 10px 12px; }
    .terminal-placeholder .prompt { color: #7ec2b2; }
    .terminal-placeholder .cursor { background-color: var(--toastty-terminal-fg); min-width: 8px; min-height: 16px; }
    .terminal-placeholder .note { opacity: 0.45; font-size: 0.85em; }

    /* Right panel */
    .right-panel { background-color: var(--sidebar-bg-color); }
    .scratchpad-panel, .local-document-panel { background-color: var(--view-bg-color); }

    /* Command palette */
    .command-palette { padding: 0; }
    .command-palette entry.palette-search { min-height: 40px; font-size: 1.1em; border-radius: 10px; margin: 10px; }
    .command-palette list { background: transparent; }
    .command-palette list > row { border-radius: 8px; margin: 1px 8px; padding: 7px 10px; }
    .command-palette list > row:selected { background-color: color-mix(in srgb, var(--accent-bg-color) 22%, transparent); color: inherit; }
    .command-palette .palette-subtitle { font-size: 0.82em; opacity: 0.6; }
    .command-palette .palette-footer { font-size: 0.8em; opacity: 0.55; padding: 6px 14px 10px 14px; }

    /* Empty state */
    .toastty-empty-state .shortcut-hint { font-size: 0.85em; }

    /* Task marks (macOS TaskStageMark) */
    :root {
      --toastty-review: #6e9fe6;
      --toastty-running: #8960d2;
      --toastty-question: #e8a635;
      --toastty-to-ship: #b98ce0;
      --toastty-done: #7cc47f;
      --toastty-quiet: #8a8279;
    }
    .task-mark { min-width: 10px; min-height: 10px; border-radius: 2px; font-size: 0.65em; font-weight: 900; }
    .task-mark.starting { min-width: 8px; min-height: 8px; border: 1px dashed var(--toastty-quiet); border-radius: 2px; }
    .task-mark.setup-problem { min-width: 8px; min-height: 8px; border: 1px dashed var(--toastty-approval); border-radius: 2px; }
    .task-mark.review { background-color: color-mix(in srgb, var(--toastty-review) 22%, transparent); }
    .task-mark.review .task-mark-dot { min-width: 5px; min-height: 5px; border-radius: 999px; background-color: var(--toastty-review); }
    .task-mark.question { color: var(--toastty-question-text); background-color: color-mix(in srgb, var(--toastty-question) 22%, transparent); }
    .task-mark.error { min-width: 7px; min-height: 7px; background-color: var(--toastty-error); }
    .task-mark.ready { min-width: 7px; min-height: 7px; background-color: var(--toastty-ready); }
    .task-mark.needs-input { min-width: 7px; min-height: 7px; background-color: var(--toastty-approval);
      box-shadow: 0 0 0 3px color-mix(in srgb, var(--toastty-approval) 22%, transparent); }
    .task-mark.quiet { min-width: 6px; min-height: 6px; border: 1.2px solid var(--toastty-quiet); border-radius: 2px; }
    /* A running task can be waiting on another task without a busy agent. */
    .tasks-row.running .task-mark.quiet { min-width: 7px; min-height: 7px; border: none; background-color: var(--toastty-running); }
    .task-mark.to-ship { color: var(--toastty-to-ship-text); background-color: color-mix(in srgb, var(--toastty-to-ship) 22%, transparent); }
    .task-mark.done { color: var(--toastty-done-text); background-color: color-mix(in srgb, var(--toastty-done) 20%, transparent); }
    .task-mark.archived { color: var(--toastty-quiet-text); background-color: alpha(currentColor, 0.1); }
    .task-mark-icon.waiting { color: var(--toastty-quiet-text); }
    .task-mark-slot spinner { min-width: 9px; min-height: 9px; -gtk-icon-size: 9px; }
    .task-release-mark { color: var(--toastty-to-ship-text); font-size: 0.75em; }
    .task-tag {
      font-size: 0.78em; padding: 0 5px; border-radius: 4px;
      background-color: alpha(currentColor, 0.08); opacity: 0.85;
    }
    .task-pr-tag {
      font-size: 0.78em; font-family: monospace; font-weight: 600; padding: 0 5px; border-radius: 4px;
      color: var(--toastty-done-text); border: 1px solid color-mix(in srgb, var(--toastty-done) 45%, transparent);
    }
    .task-branch { font-size: 0.78em; font-family: monospace; opacity: 0.7; }

    /* Tasks view (macOS TasksView) */
    .tasks-view { background-color: var(--view-bg-color); }
    .tasks-header { padding: 14px 18px 10px 18px; }
    .tasks-title { font-size: 1.15em; font-weight: 700; }
    .tasks-new-key {
      font-size: 0.75em; font-weight: 600; padding: 0 4px; border-radius: 3px;
      border: 1px solid alpha(currentColor, 0.45);
    }
    .tasks-banners { padding: 0 18px 8px 18px; }
    .tasks-banner { padding: 8px 10px; border-radius: 8px; font-size: 0.9em; }
    .tasks-banner.webhook, .tasks-banner.config-error {
      background-color: color-mix(in srgb, var(--toastty-approval) 16%, transparent);
      border-left: 3px solid var(--toastty-approval);
    }
    .tasks-list { padding-bottom: 16px; }
    .tasks-group { padding: 14px 18px 6px 18px; font-size: 0.8em; font-weight: 700; opacity: 0.6; }
    .tasks-group.hot { color: var(--toastty-question-text); opacity: 1; }
    .tasks-group.review { color: var(--toastty-review-text); opacity: 1; }
    .tasks-group-count { font-family: monospace; opacity: 0.7; }
    .tasks-group-toggle { padding: 0; border-radius: 0; }
    .tasks-group-toggle .tasks-group { padding-left: 18px; }
    .tasks-lane { padding: 6px 18px; font-size: 0.9em; font-weight: 600; color: var(--toastty-to-ship-text); }
    .tasks-row { padding: 9px 18px; border-top: 1px solid alpha(currentColor, 0.06); }
    .tasks-row:hover { background-color: alpha(currentColor, 0.04); }
    .tasks-row.selected { background-color: alpha(currentColor, 0.08); box-shadow: inset 2px 0 var(--accent-bg-color); }
    .tasks-row.child { padding-left: 36px; }
    .tasks-row.context { opacity: 0.65; }
    .tasks-child-arrow { opacity: 0.55; font-size: 0.85em; }
    .tasks-row-title { font-weight: 500; }
    .tasks-row-title.unread { font-weight: 700; }
    .tasks-row-status { font-size: 0.86em; opacity: 0.6; }
    .tasks-row-age { font-size: 0.86em; opacity: 0.5; }
    .tasks-detail { padding: 18px 18px 16px 18px; }
    .tasks-detail-origin { font-size: 0.86em; opacity: 0.55; }
    .tasks-detail-title { font-size: 1.15em; font-weight: 700; }
    .tasks-detail-text { font-size: 0.92em; opacity: 0.8; }
    .tasks-detail-error { font-size: 0.86em; color: var(--toastty-error-text); }
    .tasks-card { border-radius: 8px; background-color: alpha(currentColor, 0.04); border: 1px solid alpha(currentColor, 0.1); }
    .tasks-card-title { font-size: 0.75em; font-weight: 700; opacity: 0.55; padding: 8px 12px; }
    .tasks-card-body { padding: 12px; }
    .tasks-key { font-size: 0.92em; opacity: 0.55; }
    .tasks-value { font-size: 0.92em; }
    .tasks-why { font-size: 0.84em; opacity: 0.55; }
    /* The workspace page (Tasks/WorkspaceOverviewPage.swift). */
    .workspace-overview-subtitle { font-size: 0.86em; opacity: 0.6; }
    .workspace-overview-main { padding: 4px 18px 18px 18px; }
    .workspace-overview-card .tasks-card-body { padding: 5px 8px 7px; }
    .workspace-overview-about .tasks-card-body { padding: 10px 12px 12px 12px; }
    .workspace-overview-synopsis { font-size: 1.02em; line-height: 1.4; }
    .workspace-overview-row { padding: 3px 4px 3px 0; }
    .workspace-overview-open { min-width: 0; padding: 4px 7px; font-weight: normal; }
    .workspace-overview-disclosure { min-width: 26px; min-height: 26px; padding: 0; }
    .workspace-overview-description { margin: 3px 7px 7px 59px; }
    .workspace-overview-pads { background-color: var(--sidebar-bg-color); }
    .workspace-overview-pads-header { padding: 10px 12px 2px 6px; }
    .workspace-overview-pads-empty { padding: 4px 14px 10px 14px; }
    .workspace-overview-preview-header { padding: 6px 8px 6px 14px; }
    button.kept { color: var(--accent-color); }
    .tasks-history-line { font-size: 0.92em; opacity: 0.8; }
    .tasks-action { font-size: 0.92em; }
    .tasks-empty { opacity: 0.6; }
    .task-setup-text { font-size: 0.95em; opacity: 0.85; }
    .task-setup-note { font-size: 0.88em; opacity: 0.65; padding-left: 10px; border-left: 2px solid alpha(currentColor, 0.2); }
    .task-setup-note.problem { opacity: 0.85; border-left-color: color-mix(in srgb, var(--toastty-error) 55%, transparent); }
    .task-setup-workspace { padding: 12px 16px; border-radius: 10px; border: 1px solid alpha(currentColor, 0.1); }
    .webhook-agent-warning { padding: 8px; border-radius: 6px; background-color: color-mix(in srgb, var(--toastty-approval) 15%, transparent); }
    .webhook-hint { padding: 6px 8px; border-radius: 4px; background-color: alpha(currentColor, 0.06); }

    /* Coordinator chat (macOS CoordinatorChatView, ToasttyTranscriptView) */
    .coordinator-chat { background-color: var(--view-bg-color); color: var(--view-fg-color); }
    .transcript-list { padding: 14px 18px 18px 18px; }
    .transcript-banner { padding: 6px 12px; font-size: 0.86em; opacity: 0.7; }
    .transcript-older { font-size: 0.86em; }
    .transcript-new-label { color: var(--toastty-new-text); font-size: 0.78em; font-weight: 800; }
    .transcript-new separator { background-color: color-mix(in srgb, #e8643a 60%, transparent); }
    .transcript-disclosure { padding: 2px 6px; min-height: 0; }
    .transcript-disclosure-text { font-size: 0.86em; opacity: 0.6; }
    .transcript-strip {
      padding: 7px 11px; border-radius: 8px; font-family: monospace; font-size: 0.8em;
      background-color: alpha(currentColor, 0.04); border: 1px solid alpha(currentColor, 0.1); opacity: 0.8;
    }
    .transcript-strip-button { padding: 0; min-height: 0; border-radius: 8px; }
    .transcript-strip spinner, .transcript-working spinner, .transcript-disclosure spinner { min-width: 10px; min-height: 10px; }
    .transcript-work { padding-left: 14px; border-left: 2px solid alpha(currentColor, 0.12); }
    .transcript-working { font-family: monospace; font-size: 0.8em; opacity: 0.65; padding: 4px 0; }
    .transcript-user { margin-left: 48px; }
    .transcript-bubble {
      padding: 8px 12px; border-radius: 14px;
      background-color: color-mix(in srgb, var(--accent-bg-color) 16%, transparent);
    }
    .transcript-queued .transcript-bubble, .transcript-user.pending .transcript-bubble { background-color: alpha(currentColor, 0.06); }
    .transcript-quote { font-size: 0.82em; opacity: 0.65; padding: 0; min-height: 0; }
    .transcript-caption { font-size: 0.78em; opacity: 0.55; }
    .transcript-receipt { font-size: 0.82em; color: var(--toastty-approval-text); }
    .transcript-hover-action { min-width: 22px; min-height: 22px; padding: 0; opacity: 0.45; }
    .transcript-hover-action:hover { opacity: 1; }
    .transcript-link-button { font-size: 0.82em; padding: 0 4px; min-height: 0; color: var(--accent-color); }
    .transcript-assistant.commentary { opacity: 0.7; }
    .transcript-host-text { font-size: 0.92em; opacity: 0.85; }
    .transcript-sender { padding: 10px 12px; border-radius: 10px; border: 1px solid alpha(currentColor, 0.12); }
    .transcript-sender-name { font-weight: 700; font-size: 0.9em; }
    .transcript-muted { font-size: 0.82em; opacity: 0.5; }
    .transcript-tools { padding: 2px 0; }
    .transcript-tool { font-family: monospace; font-size: 0.8em; padding: 1px 0; }
    .transcript-tool-button { padding: 0 4px; min-height: 0; }
    .transcript-tool-mark.ok { color: var(--toastty-ready-text); }
    .transcript-tool-mark.failed { color: var(--toastty-error-text); }
    .transcript-tool-name { font-weight: 700; }
    .transcript-tool-detail { opacity: 0.6; }
    .transcript-tool-details { font-family: monospace; font-size: 0.78em; opacity: 0.75; padding: 6px 8px; border-radius: 6px; background-color: alpha(currentColor, 0.05); }
    .transcript-jump { box-shadow: 0 2px 8px alpha(black, 0.2); background-color: var(--window-bg-color);
        background-image: linear-gradient(alpha(currentColor, 0.1), alpha(currentColor, 0.1)); }
    .transcript-jump:hover { background-image: linear-gradient(alpha(currentColor, 0.16), alpha(currentColor, 0.16)); }
    .markdown .md-heading { font-weight: 800; }
    .markdown .md-h1 { font-size: 1.3em; }
    .markdown .md-h2 { font-size: 1.15em; }
    .markdown .md-h3 { font-size: 1.05em; }
    .markdown .md-quote { padding-left: 10px; border-left: 3px solid alpha(currentColor, 0.2); opacity: 0.85; }
    .markdown .md-list-marker { opacity: 0.6; }
    .markdown .md-code { padding: 8px 10px; border-radius: 8px; background-color: alpha(currentColor, 0.06); }
    .markdown .md-code-text { font-family: monospace; font-size: 0.88em; }
    .markdown .md-code-language { font-size: 0.72em; opacity: 0.5; }
    .markdown .md-table-header { font-weight: 700; }
    .interaction-card { padding: 12px; border-radius: 10px; border: 1px solid color-mix(in srgb, var(--toastty-approval) 45%, transparent);
      background-color: color-mix(in srgb, var(--toastty-approval) 8%, transparent); }
    .interaction-kind { font-size: 0.72em; font-weight: 800; color: var(--toastty-approval-text); }
    .interaction-question-header { font-size: 0.78em; font-weight: 700; opacity: 0.6; }
    .interaction-status { font-size: 0.84em; opacity: 0.7; }
    /* The coordinator's cards and offers (macOS ToasttyMessageCards and
       ToasttyOfferCards): a band in the kind's color over a neutral body. */
    .message-card { border-radius: 10px; border: 1px solid alpha(currentColor, 0.15); background-color: alpha(currentColor, 0.03); }
    .message-card-band { padding: 7px 11px; border-radius: 10px 10px 0 0; }
    .message-card-badge { min-width: 18px; min-height: 18px; border-radius: 5px; font-size: 0.7em; font-weight: 800;
      color: var(--toastty-card-ink); }
    .message-card-kind { font-family: monospace; font-size: 0.76em; font-weight: 700; }
    .message-card-task { font-size: 0.9em; font-weight: 600; }
    .message-card-details { margin-left: 2px; background: none; }
    .message-card-details > flowboxchild { padding: 0; background: none; }
    .message-card-detail { font-size: 0.86em; }
    .message-card-detail.passing { color: var(--toastty-ready-text); }
    .message-card-detail.failing { color: var(--toastty-error-text); }
    .message-card-detail.status { color: var(--toastty-approval-text); font-weight: 600; }
    .message-card-body { padding: 11px 12px 12px 12px; }
    .message-card-hint, .message-card-detail-text { font-size: 0.9em; }
    .message-card-hint { opacity: 0.7; }
    .message-card-refusal { font-size: 0.88em; color: var(--toastty-card-amber-text); }
    .message-card-link { font-size: 0.86em; padding: 0 2px; min-height: 0; }
    .message-card-button { padding: 2px 12px; min-height: 26px; border-radius: 8px; font-weight: 600; font-size: 0.9em; }
    .message-card-button.primary { background-color: var(--toastty-card-amber); color: var(--toastty-card-ink); }
    .message-card-button.primary:hover { background-color: color-mix(in srgb, var(--toastty-card-amber) 85%, transparent); }
    .message-card-button.primary:disabled { opacity: 0.45; }
    .message-card-button.busy, .message-card-button.busy:disabled {
      background-color: color-mix(in srgb, var(--toastty-card-amber) 18%, transparent); color: var(--toastty-card-amber-text); opacity: 1; }
    .message-card.tone-review { border-color: color-mix(in srgb, var(--toastty-card-review) 55%, transparent); }
    .message-card.tone-review .message-card-band { background-color: color-mix(in srgb, var(--toastty-card-review) 16%, transparent);
      border-bottom: 1px solid color-mix(in srgb, var(--toastty-card-review) 34%, transparent); }
    .message-card.tone-review .message-card-badge { background-color: var(--toastty-card-review); }
    .message-card.tone-review .message-card-kind, .message-card.tone-review .message-card-link { color: var(--toastty-card-review-text); }
    .message-card.tone-stopped { border-color: color-mix(in srgb, var(--toastty-card-stopped) 55%, transparent); }
    .message-card.tone-stopped .message-card-band { background-color: color-mix(in srgb, var(--toastty-card-stopped) 16%, transparent);
      border-bottom: 1px solid color-mix(in srgb, var(--toastty-card-stopped) 34%, transparent); }
    .message-card.tone-stopped .message-card-badge { background-color: var(--toastty-card-stopped); }
    .message-card.tone-stopped .message-card-kind, .message-card.tone-stopped .message-card-link { color: var(--toastty-card-stopped-text); }
    .message-card.tone-released { border-color: color-mix(in srgb, var(--toastty-card-released) 55%, transparent); }
    .message-card.tone-released .message-card-band { background-color: color-mix(in srgb, var(--toastty-card-released) 16%, transparent);
      border-bottom: 1px solid color-mix(in srgb, var(--toastty-card-released) 34%, transparent); }
    .message-card.tone-released .message-card-badge { background-color: var(--toastty-card-released); }
    .message-card.tone-released .message-card-kind, .message-card.tone-released .message-card-link { color: var(--toastty-card-released-text); }
    .message-card.tone-question { border-color: color-mix(in srgb, var(--toastty-card-question) 55%, transparent); }
    .message-card.tone-question .message-card-band { background-color: color-mix(in srgb, var(--toastty-card-question) 16%, transparent);
      border-bottom: 1px solid color-mix(in srgb, var(--toastty-card-question) 34%, transparent); }
    .message-card.tone-question .message-card-badge { background-color: var(--toastty-card-question); }
    .message-card.tone-question .message-card-kind, .message-card.tone-question .message-card-link { color: var(--toastty-card-question-text); }
    .question-choice { padding: 6px 9px; border-radius: 8px; border: 1px solid alpha(currentColor, 0.12); background: transparent; min-height: 0; }
    .question-choice.chosen { border-color: color-mix(in srgb, var(--toastty-card-question) 55%, transparent);
      background-color: color-mix(in srgb, var(--toastty-card-question) 10%, transparent); }
    .question-choice-key { font-family: monospace; font-weight: 800; }
    .question-choice-text { font-size: 0.92em; }
    .question-choice-suggested { font-size: 0.66em; font-weight: 700; color: var(--toastty-card-question-text); }
    .message-card-plain, .message-card-rows { border-radius: 10px; border: 1px solid alpha(currentColor, 0.13); background-color: alpha(currentColor, 0.03); }
    .message-card-plain { padding: 10px 12px; }
    .message-card-shortcuts, .message-card-shortcuts > flowboxchild { padding: 0; background: none; }
    .message-card-shortcut { padding: 2px 10px; min-height: 26px; border-radius: 8px; font-size: 0.9em;
        background-color: alpha(currentColor, 0.04); border: 1px solid alpha(currentColor, 0.14); }
    .message-card-shortcut:hover { background-color: alpha(currentColor, 0.1); }
    .message-card-shortcut.more { opacity: 0.75; }
    .waiting-cards-pill { padding: 2px 11px; min-height: 22px; border-radius: 999px; font-size: 0.85em; font-weight: 600;
        color: var(--toastty-card-amber-text);
        background-image: linear-gradient(alpha(var(--toastty-card-amber), 0.1), alpha(var(--toastty-card-amber), 0.1));
        background-color: var(--window-bg-color);
        border: 1px solid alpha(var(--toastty-card-amber), 0.3); box-shadow: 0 2px 5px alpha(black, 0.35); }
    .waiting-cards-pill:hover { background-image: linear-gradient(alpha(var(--toastty-card-amber), 0.18), alpha(var(--toastty-card-amber), 0.18)); }
    .message-card-rows-title { font-family: monospace; font-size: 0.74em; font-weight: 700; opacity: 0.5; padding: 7px 11px 0 11px; }
    .message-card-line { padding: 5px 11px; }
    .message-card-line-mark { font-weight: 800; font-size: 0.86em; }
    .message-card-line-mark.done { color: var(--toastty-card-done-text); }
    .message-card-line-mark.amber { color: var(--toastty-card-amber-text); }
    .message-card-line-mark.muted { opacity: 0.5; }
    .message-card-line-text { font-size: 0.92em; }
    .message-card-line-title { font-size: 0.92em; }
    .message-card-line-button { padding: 0; min-height: 0; font-weight: normal; }
    .message-card-line-toggle { min-width: 22px; min-height: 18px; padding: 0; opacity: 0.55; }
    .offer-group { border-radius: 10px; border: 1px solid alpha(currentColor, 0.13); background-color: alpha(currentColor, 0.03); }
    .offer-group-header { padding: 9px 14px; font-size: 0.86em; background-color: alpha(currentColor, 0.04); border-radius: 10px 10px 0 0; }
    .offer-group-title { font-weight: 700; }
    .offer-group-footer { padding: 8px 14px; }
    .offer-group-count { font-size: 0.86em; }
    .offer-card { padding: 8px 10px 10px 10px; }
    .offer-card-toggle, .offer-fold-button { padding: 2px 4px; min-height: 0; font-weight: normal; }
    .offer-kind { font-size: 0.7em; font-weight: 700; opacity: 0.55; }
    .offer-title { font-size: 0.95em; }
    .offer-list { font-size: 0.72em; opacity: 0.55; }
    .offer-list.last { color: var(--toastty-card-amber-text); opacity: 1; }
    .offer-fold { padding: 4px 10px; }
    .offer-fold-text { font-size: 0.84em; }
    .offer-detail-label { font-size: 0.84em; }
    .offer-choice { padding: 2px 11px; min-height: 0; border-radius: 7px; font-size: 0.86em; background: transparent;
      border: 1px solid alpha(currentColor, 0.2); }
    .offer-choice.suggested { font-weight: 700; color: var(--toastty-card-amber-text);
      border-color: color-mix(in srgb, var(--toastty-card-amber) 70%, transparent); }
    .offer-choice.selected { background-color: var(--toastty-card-amber); color: var(--toastty-card-ink); border-color: var(--toastty-card-amber); }
    .offer-ask { padding: 2px 8px; min-height: 0; font-size: 0.86em; opacity: 0.6; }
    .offer-answered { font-size: 0.86em; font-weight: 700; }
    .offer-answered.yes { color: var(--toastty-ready-text); }
    .offer-answered.skip { opacity: 0.55; }
    .coordinator-intro { padding: 24px; }
    .coordinator-notice { padding: 8px 14px; font-size: 0.88em;
      background-color: color-mix(in srgb, var(--toastty-approval) 14%, transparent);
      border-top: 1px solid color-mix(in srgb, var(--toastty-approval) 35%, transparent); }
    .coordinator-notice-button { font-weight: 700; color: var(--toastty-approval-text); padding: 2px 6px; min-height: 0; }
    .composer { padding: 8px 12px 12px 12px; border-top: 1px solid alpha(currentColor, 0.08); }
    .composer-field { border-radius: 12px; border: 1px solid alpha(currentColor, 0.15); background-color: var(--view-bg-color); }
    .composer-field:focus-within { border-color: var(--accent-bg-color); }
    .composer-text, .composer-text text { background: transparent; }
    .composer-placeholder { opacity: 0.45; }
    .composer-reply { padding: 4px 8px; border-radius: 8px; background-color: alpha(currentColor, 0.05); font-size: 0.86em; }
    .composer-delivery { font-size: 0.86em; font-weight: 700; }
    .composer-delivery.queue { color: var(--accent-color); }
    .mention-popover list, .mention-list { padding: 4px; }
    .mention-section { font-size: 0.72em; font-weight: 800; opacity: 0.5; padding: 6px 8px 2px 8px; }
    .mention-row { padding: 4px 8px; min-height: 0; }
    .mention-row.selected { background-color: color-mix(in srgb, var(--accent-bg-color) 22%, transparent); }
    .mention-detail { font-size: 0.82em; }

    /* Coordinator dock and panel */
    .coordinator-dock { background-color: var(--view-bg-color); border-right: 1px solid alpha(currentColor, 0.1); }
    .coordinator-dock-header { padding: 8px 8px 8px 12px; border-bottom: 1px solid alpha(currentColor, 0.08); }
    .coordinator-dock-title { font-weight: 700; }
    .coordinator-dock-status { font-size: 0.8em; opacity: 0.6; }
    .coordinator-panel-button { font-size: 0.8em; font-weight: 600; min-height: 20px; padding: 1px 8px; }

    /* Quick entry (macOS QuickEntryView) */
    .quick-entry { padding: 14px 16px 14px 16px; }
    .quick-entry-dot { min-width: 6px; min-height: 6px; border-radius: 999px; background-color: var(--accent-bg-color); }
    .quick-entry-title { font-size: 0.8em; font-weight: 600; opacity: 0.6; }
    .quick-entry-hint { font-size: 0.8em; font-weight: 600; color: var(--accent-color); }
    .quick-entry-field { border-radius: 10px; border: 1px solid alpha(currentColor, 0.15); }
    .quick-entry-field:focus-within { border-color: var(--accent-bg-color); }
    .quick-entry-text, .quick-entry-text text { background: transparent; font-size: 1.05em; }
    .quick-entry-placeholder { opacity: 0.45; font-size: 1.05em; }
    .quick-entry-attach { font-size: 0.86em; }
    .quick-entry-error { color: var(--toastty-error-text); font-size: 0.86em; }
    .quick-entry-pill { font-size: 0.86em; border-radius: 999px; padding: 2px 10px; }
    .quick-entry-pill.missing { box-shadow: inset 0 0 0 1px var(--toastty-approval); }
    .quick-entry-pill.open { background-color: color-mix(in srgb, var(--accent-bg-color) 22%, transparent); }
    .quick-entry-key { font-size: 0.8em; font-family: monospace; opacity: 0.7; }
    .quick-entry-picker .quick-entry-section { font-size: 0.72em; font-weight: 800; opacity: 0.5; padding: 6px 6px 2px 6px; }
    .quick-entry-row { padding: 4px 8px; min-height: 0; }
    .quick-entry-row.selected { background-color: color-mix(in srgb, var(--accent-bg-color) 22%, transparent); }
    .quick-entry-row.muted { opacity: 0.55; }
    .quick-entry-number { font-family: monospace; opacity: 0.55; }
    .quick-entry-warning { font-size: 0.8em; color: var(--toastty-approval-text); }
    .quick-entry-column.focused .quick-entry-section { color: var(--accent-color); opacity: 1; }

    /* Sidebar with tasks (macOS SidebarTasksHeader, bucketed cards) */
    .sidebar-tasks-header { padding: 4px 8px 8px 8px; }
    .sidebar-coordinator, .sidebar-tasks-row { padding: 5px 8px; border-radius: 8px; }
    .sidebar-coordinator:hover, .sidebar-tasks-row:hover { background-color: alpha(currentColor, 0.06); }
    .sidebar-coordinator.selected { background-color: color-mix(in srgb, var(--accent-bg-color) 16%, transparent); }
    .sidebar-tasks-open { padding: 0; min-height: 0; }
    .sidebar-coordinator-title, .sidebar-tasks-title { font-weight: 700; }
    .sidebar-coordinator-status { font-size: 0.78em; opacity: 0.6; }
    .sidebar-coordinator-status.working { color: var(--toastty-working-text); opacity: 1; }
    .sidebar-coordinator-status.unread { color: var(--toastty-ready-text); opacity: 1; }
    .sidebar-coordinator-status.approval { color: var(--toastty-approval-text); opacity: 1; }
    .sidebar-coordinator-status.error { color: var(--toastty-error-text); opacity: 1; }
    .sidebar-webhook-pill { font-size: 0.72em; font-weight: 700; color: var(--toastty-approval-text); min-height: 0; padding: 0 6px;
      border: 1px solid var(--toastty-approval); border-radius: 999px; }
    .sidebar-segment { margin-top: 6px; }
    .sidebar-segment button { font-size: 0.86em; padding: 2px 6px; min-height: 0; }
    .sidebar-count { font-size: 0.72em; font-weight: 800; padding: 0 5px; border-radius: 999px; }
    .sidebar-count.needs-you { background-color: color-mix(in srgb, var(--toastty-approval) 30%, transparent); }
    .sidebar-count.review { background-color: color-mix(in srgb, var(--toastty-review) 30%, transparent); }
    .sidebar-task-cards { padding: 4px 6px 10px 6px; }
    .sidebar-chevron { min-width: 18px; min-height: 18px; padding: 0; }
    .sidebar-bucket { font-size: 0.68em; font-weight: 800; opacity: 0.55; padding: 6px 4px 2px 4px; }
    .sidebar-bucket.needs-you { color: var(--toastty-approval-text); opacity: 1; }
    .sidebar-bucket.review { color: var(--toastty-review-text); opacity: 1; }
    .sidebar-bucket-counts { font-size: 0.72em; }
    .sidebar-count-mark { min-width: 6px; min-height: 6px; border-radius: 999px; background-color: var(--toastty-idle); }
    .sidebar-count-mark.needs-you { background-color: var(--toastty-approval); }
    .sidebar-count-mark.review { background-color: var(--toastty-review); border-radius: 1px; }
    .sidebar-count-number { opacity: 0.7; }
    .session-row.child { margin-left: 14px; }
    .session-row.context { opacity: 0.6; }
    .sidebar-finished { padding-top: 4px; }
    .sidebar-to-ship { font-size: 0.78em; font-weight: 700; color: var(--toastty-to-ship-text); padding: 0 4px; min-height: 0; }
    .sidebar-done, .sidebar-more { font-size: 0.78em; padding: 0 4px; min-height: 0; opacity: 0.7; }
    .sidebar-nothing { padding: 18px; }
    .sidebar-folded { font-size: 0.78em; padding: 0 4px 0 18px; min-height: 0; opacity: 0.7; }

    /* Attachments */
    .attachment-chip { padding: 3px 6px; border-radius: 8px; background-color: alpha(currentColor, 0.07); }
    .attachment-thumbnail { border-radius: 4px; }
    .attachment-name { font-size: 0.86em; }
    .attachment-remove { min-width: 18px; min-height: 18px; padding: 0; }
    """
}
