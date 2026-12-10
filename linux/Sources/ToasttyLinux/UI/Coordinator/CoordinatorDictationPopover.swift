#if TOASTTY_LINUX_APP_LOGIC
import CGtk
import Foundation
@testable import ToasttyAppLogic

/// The same GTK widgets and theme as the rest of the coordinator composer.
@MainActor
final class CoordinatorDictationPopover {
    private let popover: WidgetPtr
    private var popoverRef: GObjectRef?
    private let entry: WidgetPtr
    private let remove: WidgetPtr
    private let error: WidgetPtr
    private let save: WidgetPtr
    private weak var dictation: CoordinatorDictation?
    var isVisible: Bool { gtk_widget_get_mapped(popover).bool }

    init(anchor: WidgetPtr) {
        popover = gtk_popover_new()!
        popoverRef = GObjectRef(sinking: popover)
        gtk_widget_set_parent(popover, anchor)
        gtk_popover_set_position(cast(popover), GTK_POS_TOP)
        Gtk.setName(popover, "coordinator.chat.dictation.settings")
        let content = Gtk.vbox(spacing: 8)
        gtk_widget_set_size_request(content, 260, -1)
        gtk_popover_set_child(cast(popover), content)
        Gtk.append(content, Gtk.label("OpenAI Dictation", classes: ["heading"]))
        let detail = Gtk.label(
            "When recording ends, Toastty sends the clip to OpenAI. The transcript goes into your editable draft.",
            classes: ["dim-label"], ellipsize: false
        )
        gtk_label_set_wrap(cast(detail), 1)
        gtk_label_set_max_width_chars(cast(detail), 38)
        Gtk.append(content, detail)
        entry = gtk_password_entry_new()!
        GProperty.setString(entry, "placeholder-text", "OpenAI API key")
        Gtk.setName(entry, "coordinator.chat.dictation.key")
        Gtk.append(content, entry)
        let link = gtk_link_button_new_with_label("https://platform.openai.com/api-keys", "Create an API key")!
        gtk_widget_set_halign(link, GTK_ALIGN_START)
        Gtk.append(content, link)
        let storage = Gtk.label(
            "Saved in a private file for this Toastty profile. OpenAI API credits or billing apply.",
            classes: ["dim-label", "caption"], ellipsize: false
        )
        gtk_label_set_wrap(cast(storage), 1)
        gtk_label_set_max_width_chars(cast(storage), 38)
        Gtk.append(content, storage)
        error = Gtk.label("", classes: ["error"], ellipsize: false)
        gtk_label_set_wrap(cast(error), 1)
        Gtk.setVisible(error, false)
        Gtk.append(content, error)

        let buttons = Gtk.hbox(spacing: 6)
        remove = Gtk.button("Remove Key", classes: ["flat"])
        let cancel = Gtk.button("Cancel")
        Gtk.setName(cancel, "coordinator.chat.dictation.key.cancel")
        save = Gtk.button("Save Key", classes: ["suggested-action"])
        let spacer = Gtk.hbox(spacing: 0)
        gtk_widget_set_hexpand(spacer, 1)
        for button in [remove, spacer, cancel, save] { Gtk.append(buttons, button) }
        Gtk.append(content, buttons)

        Signal.connect(entry, "changed") { [weak self] in self?.updateSaveButton() }
        Signal.connect(entry, "activate") { [weak self] in self?.saveEnteredKey() }
        Signal.connect(remove, "clicked") { [weak self] in self?.removeSavedKey() }
        Signal.connect(cancel, "clicked") { [weak self] in self?.close() }
        Signal.connect(save, "clicked") { [weak self] in self?.saveEnteredKey() }
        Signal.connect(popover, "closed") { [weak self] in self?.reset() }
    }

    func show(for dictation: CoordinatorDictation) {
        self.dictation = dictation
        gtk_editable_set_text(cast(entry), "")
        Gtk.setVisible(error, false)
        Gtk.setVisible(remove, false)
        do {
            let hasSaved = try dictation.hasSavedKey()
            Gtk.setVisible(remove, hasSaved)
            GProperty.setString(entry, "placeholder-text", hasSaved ? "Replace saved API key" : "OpenAI API key")
        } catch {
            showError(error)
        }
        updateSaveButton()
        gtk_popover_popup(cast(popover))
        gtk_widget_grab_focus(entry)
    }

    func teardown() {
        guard popoverRef != nil else { return }
        close()
        gtk_widget_unparent(popover)
        popoverRef = nil
    }

    private func reset() {
        gtk_editable_set_text(cast(entry), "")
        dictation = nil
    }

    func close() {
        guard popoverRef != nil else { return }
        if gtk_widget_get_visible(popover).bool { gtk_popover_popdown(cast(popover)) }
        reset()
    }

    private var enteredKey: String {
        gtk_editable_get_text(cast(entry)).map { String(cString: $0) } ?? ""
    }

    private func updateSaveButton() {
        gtk_widget_set_sensitive(save, (OpenAIDictationClient.cleanedKey(enteredKey) != nil).gboolean)
    }

    private func saveEnteredKey() {
        guard let dictation, OpenAIDictationClient.cleanedKey(enteredKey) != nil else { return }
        do {
            try dictation.saveKey(enteredKey)
            close()
        } catch { showError(error) }
    }

    private func removeSavedKey() {
        guard let dictation else { return }
        do {
            try dictation.removeKey()
            close()
        } catch { showError(error) }
    }

    private func showError(_ failure: Error) {
        Gtk.setLabel(error, failure.localizedDescription)
        Gtk.setVisible(error, true)
    }
}
#endif
