import CGtk

/// Only starts in the focused coordinator composer, but follows the physical
/// key at window level so a different focused widget cannot lose its release.
@MainActor
final class CoordinatorPushToTalk {
    static let key = UInt32(GDK_KEY_F8)
    static let label = "F8"

    enum Press {
        case ignored
        case handled(release: (@MainActor () -> Void)?)

        var isHandled: Bool {
            if case .handled = self { return true }
            return false
        }
    }

    private let begin: @MainActor () -> Press
    private enum Key: Equatable {
        case physical(UInt32)
        case symbol(UInt32)

        init(_ keyval: UInt32, keycode: UInt32) {
            // Broadway and virtual keyboards may not supply a hardware code.
            self = keycode == 0 ? .symbol(keyval) : .physical(keycode)
        }
    }

    private var held: (key: Key, press: Press)?

    init(begin: @escaping @MainActor () -> Press) {
        self.begin = begin
    }

    func install(on window: WidgetPtr) {
        // A legacy controller can consume the release too, so a newly focused
        // terminal doesn't get an F8 up event it never saw go down.
        let controller = gtk_event_controller_legacy_new()!
        gtk_event_controller_set_propagation_phase(controller, GTK_PHASE_CAPTURE)
        gtk_event_controller_set_propagation_limit(controller, GTK_LIMIT_NONE)
        Signal.connectPointerBool(controller, "event") { [weak self] rawEvent in
            guard let self, let rawEvent else { return false }
            let event = OpaquePointer(rawEvent)
            switch gdk_event_get_event_type(event) {
            case GDK_KEY_PRESS:
                return self.keyPressed(
                    gdk_key_event_get_keyval(event), keycode: gdk_key_event_get_keycode(event),
                    modifiers: gdk_event_get_modifier_state(event)
                )
            case GDK_KEY_RELEASE:
                return self.keyReleased(gdk_key_event_get_keyval(event), keycode: gdk_key_event_get_keycode(event))
            default:
                return false
            }
        }
        gtk_widget_add_controller(window, controller)

        Signal.notify(window, "is-active") { [weak self] in
            // The window won't receive key-up after Alt-Tab, even if the
            // composer still owns its local focus.
            if !gtk_window_is_active(cast(window)).bool { self?.endHold() }
        }
        Signal.notify(window, "focus-widget") { [weak self] in
            // Ordinary focus changes within the window keep the hold. A
            // popover has its own GDK surface and may not pass key-up here.
            if let focus = gtk_window_get_focus(cast(window)),
               gtk_widget_get_native(focus) != gtk_widget_get_native(window) {
                self?.endHold()
            }
        }
    }

    func keyPressed(_ keyval: UInt32, keycode: UInt32, modifiers: GdkModifierType) -> Bool {
        let key = Key(keyval, keycode: keycode)
        if let held { return held.key == key && held.press.isHandled }
        guard keyval == Self.key else { return false }
        // Remember ignored presses too. Auto-repeat must not start recording
        // if the original press was outside the composer or used modifiers.
        let press = modifiers.rawValue & gtk_accelerator_get_default_mod_mask().rawValue == 0 ? begin() : .ignored
        held = (key, press)
        return press.isHandled
    }

    func keyReleased(_ keyval: UInt32, keycode: UInt32) -> Bool {
        guard let held, held.key == Key(keyval, keycode: keycode) else { return false }
        endHold()
        return held.press.isHandled
    }

    func endHold() {
        let press = held?.press
        held = nil
        if case let .handled(release) = press { release?() }
    }
}
