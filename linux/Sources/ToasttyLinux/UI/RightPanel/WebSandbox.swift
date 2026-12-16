import CGtk
import CoreState
import Foundation

/// Whether WebKit can start the sandbox that its page processes run in.
/// WebKit starts `bwrap`, which needs an unprivileged user namespace.
/// Ubuntu 24.04's AppArmor allows those only to programs with a profile that
/// says so, and WebKit does not report the refusal: it aborts the app
/// (`Failed to fully launch dbus-proxy`). So Toastty tries the sandbox before
/// it builds the first page, and shows `WebSandboxNotice` when it fails.
///
/// The `.deb` installs a profile for Toastty (`linux/packaging/deb`). The
/// AppImage and `install.sh` cannot.
@MainActor
enum WebSandbox {
    /// Where WebKitGTK looks for it (a build-time path in every distribution).
    nonisolated static let bwrapPath = "/usr/bin/bwrap"
    /// Tests name a stand-in for `bwrap` here.
    nonisolated static let testVariable = "TOASTTY_LINUX_TEST_BWRAP"

    private static var isKnownAvailable = false

    /// Tries the sandbox until it works once, which takes a few milliseconds.
    static func isAvailable() -> Bool {
        if isKnownAvailable { return true }
        let environment = ProcessInfo.processInfo.environment
        let program = environment[testVariable] ?? bwrapPath
        guard shouldTry(environment: environment, fileExists: FileManager.default.fileExists(atPath:), program: program) else {
            isKnownAvailable = true
            return true
        }
        let failure = failure(of: program)
        if let failure {
            ToasttyLog.warning("The sandbox for web panels cannot start", category: .state, metadata: ["error": failure])
        }
        isKnownAvailable = failure == nil
        return isKnownAvailable
    }

    /// No try where WebKit does not start `bwrap` itself: in a Flatpak, a
    /// snap or a container, with its sandbox turned off, or in a build
    /// without it (no `bwrap` installed).
    nonisolated static func shouldTry(environment: [String: String], fileExists: (String) -> Bool, program: String) -> Bool {
        guard fileExists(program) else { return false }
        if environment["WEBKIT_DISABLE_SANDBOX_THIS_IS_DANGEROUS"] == "1" || environment["SNAP"] != nil { return false }
        return ["/.flatpak-info", "/.dockerenv", "/run/.containerenv"].contains(where: fileExists) == false
    }

    /// What `program` reports when it cannot start a sandbox, or nil when it can.
    nonisolated static func failure(of program: String) -> String? {
        let arguments = [program, "--unshare-user", "--unshare-pid", "--ro-bind", "/", "/", "/usr/bin/true"]
        var argv: [UnsafeMutablePointer<gchar>?] = arguments.map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        let stdoutToDevNull = GSpawnFlags(rawValue: 1 << 3) // G_SPAWN_STDOUT_TO_DEV_NULL
        var errorOutput: UnsafeMutablePointer<gchar>?
        var status: gint = 0
        var error: UnsafeMutablePointer<GError>?
        defer { g_free(errorOutput) }
        guard g_spawn_sync(nil, &argv, nil, stdoutToDevNull, nil, nil, nil, &errorOutput, &status, &error) != 0 else {
            defer { g_error_free(error) }
            return error.map { String(cString: $0.pointee.message) } ?? "could not run \(program)"
        }
        guard status != 0 else { return nil }
        let output = errorOutput.map { String(cString: $0).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
        return output.isEmpty ? "\(program) ended with status \(status)" : output
    }
}

/// Stands in a web panel's slot while the sandbox cannot start: the reason,
/// the command that allows it where Ubuntu's AppArmor is the cause, and Try
/// Again.
@MainActor
enum WebSandboxNotice {
    static let widgetName = "web-sandbox-notice"
    static let tryAgainName = "web-sandbox-notice.try-again"
    /// 1 while Ubuntu's AppArmor allows user namespaces only to programs
    /// whose profile says so.
    nonisolated static let restrictionPath = "/proc/sys/kernel/apparmor_restrict_unprivileged_userns"
    /// Ubuntu's own profile for `bwrap`. Newer releases load it by default.
    nonisolated static let allowCommand = """
        sudo apt install apparmor-profiles && \
        sudo cp /usr/share/apparmor/extra-profiles/bwrap-userns-restrict /etc/apparmor.d/ && \
        sudo apparmor_parser -r /etc/apparmor.d/bwrap-userns-restrict
        """

    nonisolated static func isRestrictedByAppArmor(restriction: String?) -> Bool {
        restriction?.trimmingCharacters(in: .whitespacesAndNewlines) == "1"
    }

    static func make(
        restrictedByAppArmor: Bool = isRestrictedByAppArmor(restriction: try? String(contentsOfFile: restrictionPath, encoding: .utf8)),
        copy: @escaping @MainActor (String) -> Void,
        tryAgain: @escaping @MainActor () -> Void
    ) -> WidgetPtr {
        // Not an `AdwStatusPage`: libadwaita 1.5 (Ubuntu 24.04) draws its text
        // in a column as narrow as the icon.
        let content = Gtk.vbox(spacing: 12)
        gtk_widget_set_valign(content, GTK_ALIGN_CENTER)
        Gtk.margins(content, top: 24, bottom: 24, start: 12, end: 12)
        Gtk.append(content, Gtk.image("dialog-warning-symbolic", pixelSize: 64, classes: ["dim-label"]))
        Gtk.append(content, text("This panel can’t open", classes: ["title-2"]))
        Gtk.append(content, text(restrictedByAppArmor
            ? "Ubuntu is blocking the sandbox that keeps web pages apart from your files. To allow it, run this command in a terminal, then try again. Toastty’s .deb package doesn’t need it."
            : "The sandbox that keeps web pages apart from your files can’t start on this system. Toastty’s log has the error."))

        // Below each other: a narrow panel stays narrow.
        let buttons = Gtk.vbox(spacing: 8)
        gtk_widget_set_halign(buttons, GTK_ALIGN_CENTER)
        if restrictedByAppArmor {
            let command = text(allowCommand, classes: ["monospace"])
            gtk_label_set_xalign(cast(command), 0)
            gtk_label_set_justify(cast(command), GTK_JUSTIFY_LEFT)
            gtk_label_set_selectable(cast(command), 1)
            Gtk.setName(command, "web-sandbox-notice.command")
            Gtk.margins(command, 12)
            let card = Gtk.vbox(classes: ["card"])
            gtk_widget_set_halign(card, GTK_ALIGN_CENTER)
            Gtk.append(card, command)
            Gtk.append(content, card)
            let copyButton = Gtk.button("Copy Command", classes: ["pill"])
            Signal.connect(copyButton, "clicked") { copy(allowCommand) }
            Gtk.append(buttons, copyButton)
        }
        let tryAgainButton = Gtk.button("Try Again", classes: ["pill", "suggested-action"])
        Gtk.setName(tryAgainButton, tryAgainName)
        Signal.connect(tryAgainButton, "clicked") { tryAgain() }
        Gtk.append(buttons, tryAgainButton)
        Gtk.append(content, buttons)

        let page = gtk_scrolled_window_new()!
        gtk_scrolled_window_set_policy(cast(page), GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC)
        gtk_scrolled_window_set_child(cast(page), content)
        Gtk.expand(page)
        Gtk.setName(page, widgetName)
        return page
    }

    /// Centered text of up to about 50 characters a line.
    private static func text(_ string: String, classes: [String] = []) -> WidgetPtr {
        let label = Gtk.label(string, classes: classes, xalign: 0.5, ellipsize: false)
        gtk_label_set_wrap(cast(label), 1)
        gtk_label_set_wrap_mode(cast(label), PANGO_WRAP_WORD_CHAR)
        gtk_label_set_justify(cast(label), GTK_JUSTIFY_CENTER)
        gtk_label_set_max_width_chars(cast(label), 50)
        return label
    }
}
