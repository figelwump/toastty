import CGtk

/// Captures the chord at window level before the focused widget sees it.
@MainActor
final class CoordinatorPushToTalk {
    static let key = UInt32(GDK_KEY_s)
    static let modifiers = GDK_CONTROL_MASK.rawValue | GDK_SHIFT_MASK.rawValue
    static let label = "Ctrl+Shift+S"

    enum Press {
        case ignored
        case handled(release: (@MainActor () -> Void)?)
        case onKeyUp(@MainActor () -> Void)

        var isHandled: Bool {
            if case .ignored = self { return false }
            return true
        }
    }

    private let begin: @MainActor () -> Press
    private enum Key: Equatable {
        case physical(UInt32)
        case symbol(UInt32)

        init(_ keyval: UInt32, keycode: UInt32) {
            // Broadway and virtual keyboards may not supply a hardware code.
            self = keycode == 0 ? .symbol(gdk_keyval_to_lower(keyval)) : .physical(keycode)
        }
    }

    private var held: (key: Key, press: Press)?

    init(begin: @escaping @MainActor () -> Press) {
        self.begin = begin
    }

    func install(on window: WidgetPtr) {
        // A legacy controller can consume the release too, so a newly focused
        // terminal doesn't get an S up event it never saw go down.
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
            // The window won't receive key-up after Alt-Tab.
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
        guard gdk_keyval_to_lower(keyval) == Self.key else { return false }
        // Don't start recording from a repeat of an ordinary S press.
        let state = modifiers.rawValue & gtk_accelerator_get_default_mod_mask().rawValue
        let press = state == Self.modifiers ? begin() : .ignored
        held = (key, press)
        return press.isHandled
    }

    func keyReleased(_ keyval: UInt32, keycode: UInt32) -> Bool {
        guard let held else { return false }
        if held.key == Key(keyval, keycode: keycode) {
            self.held = nil
            switch held.press {
            case let .handled(release): release?()
            case let .onKeyUp(action): action()
            case .ignored: break
            }
            return held.press.isHandled
        }
        switch Int32(keyval) {
        case GDK_KEY_Control_L, GDK_KEY_Control_R, GDK_KEY_Shift_L, GDK_KEY_Shift_R:
            // The chord already ended, but swallow repeats and release of S.
            // First-time setup waits for S to come up before taking focus.
            if case let .handled(release) = held.press {
                self.held = (held.key, .handled(release: nil))
                release?()
            }
        default:
            break
        }
        return false
    }

    func endHold() {
        let press = held?.press
        held = nil
        if case let .handled(release) = press { release?() }
    }
}
