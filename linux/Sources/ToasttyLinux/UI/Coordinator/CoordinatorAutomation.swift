#if TOASTTY_LINUX_APP_LOGIC
import CGtk
import CGtkShim
import CoreState
import Foundation
@testable import ToasttyAppLogic

extension LinuxAppController {
    /// Script commands for the coordinator UI (Broadway tests):
    ///
    ///     coordinator type Hello_there     # type into the visible chat's field (`_` = space)
    ///     coordinator send                 # Return in that field
    ///     coordinator queue                # Ctrl+Return in that field
    ///     coordinator focus-dock           # give the dock's field the keyboard
    ///     coordinator reply                # Reply on the visible chat's first agent message
    ///     coordinator scroll-top           # move the visible chat's scrollbar to the top
    ///     coordinator reveal card.review-650  # scroll the visible chat to `coordinator.<name>`
    ///     coordinator press offer.x.yes    # click the button `coordinator.<name>` in the visible chat
    ///     coordinator jump                 # press Jump to latest in the visible chat
    ///     coordinator dictation            # press the visible composer's microphone
    ///     coordinator cancel-dictation-setup
    ///     coordinator push-to-talk down    # press Ctrl+Shift+S through the window's handler
    ///     coordinator push-to-talk up      # release it
    ///     expect coordinatorDock=shown coordinatorCover=chat coordinatorIntro=true
    func installCoordinatorAutomation(ui: TasksUI) {
        AutomationScript.extensionCommands["coordinator"] = { [weak ui] app, argument, script in
            guard let ui, let window = app.selectedWindowController(),
                  let feature = ui.feature(windowID: window.windowID) else {
                script.reportFailure("coordinator: no window")
                return
            }
            let coordinatorUI = feature.coordinatorUI
            let chat = coordinatorUI.visibleChat
            let parts = argument.split(separator: " ", maxSplits: 1).map(String.init)
            switch parts.first ?? "" {
            case "type":
                guard let chat else { script.reportFailure("coordinator type: no chat on screen"); return }
                let text = (parts.count > 1 ? parts[1] : "").replacingOccurrences(of: "_", with: " ")
                chat.composer.automationType(text)
            case "send", "queue":
                guard let chat, let model = ui.tasks.coordinatorController?.chat else {
                    script.reportFailure("coordinator send: no chat on screen")
                    return
                }
                guard model.canSend else { script.reportFailure("coordinator send: nothing to send"); return }
                model.send(queueing: parts[0] == "queue")
                _ = chat
            case "focus-dock":
                _ = ui.tasks.coordinatorController?.focusDockComposer(in: window.windowID)
            case "dictation", "cancel-dictation-setup":
                let name = parts[0] == "dictation"
                    ? "coordinator.chat.dictation" : "coordinator.chat.dictation.key.cancel"
                guard let chat, let button = Gtk.find(named: name, in: chat.root),
                      gtk_widget_get_mapped(button).bool, gtk_widget_activate(button).bool else {
                    script.reportFailure("coordinator \(argument): no usable button on screen")
                    return
                }
            case "push-to-talk":
                guard let shortcut = coordinatorUI.pushToTalk else {
                    script.reportFailure("coordinator push-to-talk: no shortcut in this window")
                    return
                }
                switch parts.count > 1 ? parts[1] : "" {
                case "down":
                    let chord = GdkModifierType(rawValue: CoordinatorPushToTalk.modifiers)
                    if !shortcut.keyPressed(CoordinatorPushToTalk.key, keycode: 0, modifiers: chord) {
                        script.reportFailure("coordinator push-to-talk down: the shortcut ignored the press")
                    }
                case "up":
                    _ = shortcut.keyReleased(CoordinatorPushToTalk.key, keycode: 0)
                default:
                    script.reportFailure("coordinator push-to-talk: use down or up")
                }
            case "reply":
                guard let chat, let button = Gtk.find(named: "coordinator.chat.reply", in: chat.root) else {
                    script.reportFailure("coordinator reply: no Reply button on screen")
                    return
                }
                gtk_widget_activate(button)
            case "reveal":
                guard let chat, parts.count > 1, chat.automationReveal(named: "coordinator.\(parts[1])") else {
                    script.reportFailure("coordinator \(argument): nothing of that name in the chat")
                    return
                }
            case "press":
                guard let chat, parts.count > 1,
                      let button = Gtk.find(named: "coordinator.\(parts[1])", in: chat.root) else {
                    script.reportFailure("coordinator \(argument): no such button in the chat")
                    return
                }
                gtk_widget_activate(button)
            case "scroll-top":
                guard let chat else { script.reportFailure("coordinator scroll-top: no chat on screen"); return }
                chat.automationScrollToTop()
            case "jump":
                guard let chat, let button = Gtk.find(named: "coordinator.chat.jump", in: chat.root),
                      gtk_widget_get_mapped(button).bool, gtk_widget_activate(button).bool else {
                    script.reportFailure("coordinator jump: no Jump to latest button on screen")
                    return
                }
            default:
                script.reportFailure("coordinator: unknown \(argument)")
            }
        }
        AutomationScript.summaryContributors.append { [weak ui] app in
            guard let ui, let window = app.selectedWindowController(),
                  let feature = ui.feature(windowID: window.windowID) else { return [:] }
            return feature.coordinatorUI.automationSummary
        }
    }
}

extension CoordinatorWindowUI {
    /// The widest that the chat's narrowest layout may be, for
    /// `coordinatorChatFits`: the narrowest dock.
    static let chatMinimumWidthLimit = Int32(WindowState.minCoordinatorDockWidth)

    /// The chat on screen: the dock's, else the full view's.
    var visibleChat: CoordinatorChatView? {
        if gtk_widget_get_mapped(dockChat.root).bool { return dockChat }
        if gtk_widget_get_mapped(panelChat.root).bool { return panelChat }
        return nil
    }

    var automationSummary: [String: String] {
        let model = automationController?.chat
        var summary: [String: String] = [
            "coordinatorDock": gtk_widget_get_mapped(dockChat.root).bool ? "shown" : "hidden",
            "coordinatorCover": gtk_widget_get_mapped(panelChat.root).bool ? "chat" : (automationController?.location == nil ? "none" : "terminal"),
            "coordinatorIntro": String(model?.showsIntroduction ?? false),
            "coordinatorNotice": model?.notice.map(CoordinatorChatPresentation.text(for:)).map { String($0.prefix(40)) } ?? "",
            "coordinatorQueued": String(model?.presentation.sendItems.count ?? 0),
            "coordinatorTranscript": String((visibleChat?.automationTranscriptKeys.count) ?? 0),
            "coordinatorComposer": visibleChat?.automationComposerText ?? "",
            "coordinatorComposerEmpty": String((visibleChat?.automationComposerText ?? "").isEmpty),
            "coordinatorRunning": String(automationController?.location != nil),
            "coordinatorReplying": String(model?.replyTarget != nil),
            "coordinatorDictationSetup": String(visibleChat?.composer.isDictationSetupVisible ?? false),
            "coordinatorDictation": model.map { "\($0.dictation.phase)" } ?? "",
            "coordinatorDictationLive": String(model?.dictation.isLive ?? false),
            "coordinatorDictationLiveText": model?.dictation.liveTranscript ?? "",
        ]
        if let chat = visibleChat {
            // The coordinator's cards and offers as the chat draws them;
            // a block that failed to draw shows as code.
            let counts = chat.automationCount(classes: ["message-card", "message-card-line", "message-card-plain", "offer-card", "md-code"])
            summary["coordinatorCardFrames"] = String(counts["message-card"] ?? 0)
            summary["coordinatorCardLines"] = String(counts["message-card-line"] ?? 0)
            summary["coordinatorPlainCards"] = String(counts["message-card-plain"] ?? 0)
            summary["coordinatorOfferCards"] = String(counts["offer-card"] ?? 0)
            summary["coordinatorCodeBlocks"] = String(counts["md-code"] ?? 0)
            summary["coordinatorWaitingCards"] = chat.automationWaitingCards ?? ""
            // The narrowest the chat can be. Long text that cannot wrap or
            // cut (such as a reply's quote on one line) raises it, and the
            // chat then pushes past the window's width.
            var minimum: Int32 = 0
            gtk_widget_measure(chat.root, GTK_ORIENTATION_HORIZONTAL, -1, &minimum, nil, nil, nil)
            summary["coordinatorChatMinWidth"] = String(minimum)
            summary["coordinatorChatFits"] = String(minimum <= Self.chatMinimumWidthLimit)
            summary["coordinatorLatestVisible"] = String(chat.automationLatestVisible)
            // The reply bar's start: who and when, never `Optional(…)`.
            summary["coordinatorReplyBar"] = chat.composer.replyBarLine.map { String($0.prefix(29)) } ?? ""
            summary["coordinatorReplyBarTimeOK"] = String(chat.composer.replyBarLine?.contains("Optional(") == false)
        }
        summary["coordinatorDockShortcut"] = dockShortcutTitle
        return summary
    }
}

extension CoordinatorComposer {
    /// Types into the field as the keyboard would.
    func automationType(_ text: String) {
        gtk_widget_grab_focus(textView)
        var end = GtkTextIter()
        let buffer = OpaquePointer(gtk_text_view_get_buffer(cast(textView))!)
        gtk_text_buffer_get_end_iter(cast(buffer), &end)
        gtk_text_buffer_insert(cast(buffer), &end, text, -1)
    }
}
#endif
