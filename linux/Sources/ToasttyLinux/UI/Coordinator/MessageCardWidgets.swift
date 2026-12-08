#if TOASTTY_LINUX_APP_LOGIC
import CGtk
import CGtkShim
@testable import ConversationUI
import Foundation
import RemoteProtocol

/// What the coordinator's cards in one of its messages need from the chat
/// (macOS `ToasttyOfferRow` and the environment that the SwiftUI cards
/// read). `nil` `cards` or `offers` leaves that kind of block as text.
@MainActor
struct MessageCardContext {
    var cards: ToasttyMessageCards?
    var offers: ToasttyOfferCards?
    var row: ToasttyOfferRow
    /// The choices and folds of every card in the chat. The transcript
    /// holds one, so they stay while a card is drawn again.
    let selections: ToasttyOfferSelections
    var linkPresenter: MarkdownWidgets.LinkPresenter?
    var onLink: (URL) -> Void
    var copy: (String) -> Void
    var reply: (ToasttyMessageReplyRequest) -> Void
    /// A choice, a fold or a sent answer changed what a card shows: the
    /// chat draws the message's cards again.
    var changed: () -> Void

    var replyRequest: ToasttyMessageReplyRequest {
        ToasttyMessageReplyRequest(rowID: row.rowID, text: row.text, timestamp: row.timestamp)
    }

    func toggle(_ key: ToasttyOfferSelections.CardKey, in keyPath: ReferenceWritableKeyPath<ToasttyOfferSelections, Set<ToasttyOfferSelections.CardKey>>) {
        if selections[keyPath: keyPath].remove(key) == nil { selections[keyPath: keyPath].insert(key) }
        changed()
    }
}

/// The coordinator's cards in GTK (macOS `ToasttyMessageCardGroupView`):
/// each card of a `toastty-cards` block, drawn from its task's record as
/// Toastty holds it now. The block chooses the task, the kind and the
/// coordinator's words; the record chooses the stage, the pull request,
/// the checks and every button (`ToasttyMessageCardPresentation`).
@MainActor
enum MessageCardWidgets {
    /// The cards of one block, one under the other. One-line cards next to
    /// each other share one box. `endsMessage`: the block ends its message,
    /// so its last card holds the message's Copy and Reply.
    static func group(
        _ group: CoordinatorMessageCardGroup,
        cards: ToasttyMessageCards,
        context: MessageCardContext,
        endsMessage: Bool
    ) -> WidgetPtr {
        let parts = ToasttyMessageCardPart.parts(group.cards.map { card in
            ToasttyShownCard(
                card: card,
                presentation: .make(card, task: cards.tasks[card.taskID], canActOnTasks: cards.canActOnTasks)
            )
        })
        let column = Gtk.vbox(spacing: 10, classes: ["message-cards"])
        for part in parts {
            let endButtons = endsMessage && part.id == parts.last?.id ? context.row.endButtons : nil
            switch part {
            case .card(let shown):
                Gtk.append(column, card(shown, cards: cards, context: context, endButtons: endButtons))
            case .rows(let rows):
                Gtk.append(column, rowsBox(rows, context: context, endButtons: endButtons))
            }
        }
        return column
    }

    // MARK: - One card

    private static func card(
        _ shown: ToasttyShownCard,
        cards: ToasttyMessageCards,
        context: MessageCardContext,
        endButtons: ToasttyMessageCardEndButtons?
    ) -> WidgetPtr {
        let card = shown.card
        let key = ToasttyOfferSelections.CardKey(rowID: context.row.rowID, cardID: card.id)
        let copies = endButtons?.copies == true
        let widget: WidgetPtr
        // A plain card and a closed question have no Reply of their own:
        // the message's buttons go under them.
        var buttonsUnder = false
        switch shown.presentation {
        case .note, .closed:
            return rowsBox([shown], context: context, endButtons: endButtons)
        case .review(let review):
            widget = reviewCard(card, review, actions: cards.actions, key: key, context: context, copies: copies)
        case .stopped(let stopped):
            widget = stoppedCard(card, stopped, actions: cards.actions, key: key, context: context, copies: copies)
        case .released(let released):
            widget = releasedCard(card, released, actions: cards.actions, key: key, context: context, copies: copies)
        case .question(let question) where question.isOpen:
            widget = openQuestionCard(card, question, actions: cards.actions, key: key, context: context, copies: copies)
        case .question(let question):
            widget = closedQuestionCard(card, question, key: key, context: context)
            buttonsUnder = true
        case .plain(let task):
            widget = plainCard(card, task: task, context: context)
            buttonsUnder = true
        }
        Gtk.setName(widget, "coordinator.card.\(card.id)")
        guard buttonsUnder, let endButtons, endButtons.copies || endButtons.replies else { return widget }
        let column = Gtk.vbox(spacing: 4)
        Gtk.append(column, widget)
        Gtk.append(column, endButtonRow(endButtons, context: context))
        return column
    }

    // MARK: Review

    private static func reviewCard(
        _ card: CoordinatorMessageCard,
        _ review: ToasttyReviewCard,
        actions: ToasttyMessageCardActions,
        key: ToasttyOfferSelections.CardKey,
        context: MessageCardContext,
        copies: Bool
    ) -> WidgetPtr {
        var details = [CardDetail(review.pullRequest.map { "PR #\($0.number)" } ?? "No pull request")]
        switch review.checks {
        case .passing?: details.append(CardDetail("✓ checks", style: "passing"))
        case .running?: details.append(CardDetail("checks running"))
        case .failing?: details.append(CardDetail("✗ checks", style: "failing"))
        case nil: break
        }
        if let status = review.status {
            details.append(CardDetail(status, style: "status"))
        }
        let frame = frame(card, task: review.task, tone: "review", badge: "◆", label: "Review", details: details, context: context)
        append(frame.body, cardText(card.text, key: key, context: context, folds: true))
        append(frame.body, shortcuts(card, task: review.task, actions: actions, key: key, context: context))
        var primary: WidgetPtr?
        if let title = review.buttonTitle {
            // One button for the merge before and while it runs, so that
            // it stays in its place.
            let button = Gtk.button(title, classes: ["message-card-button", review.action == nil ? "busy" : "primary"])
            Gtk.setName(button, "coordinator.card.\(card.id).\(review.action?.action == .markDone ? "complete" : "merge")")
            gtk_widget_set_sensitive(button, (review.action != nil).gboolean)
            if let action = review.action {
                Signal.connect(button, "clicked") { actions.run(action, review.task, card) }
            }
            primary = button
        }
        Gtk.append(frame.body, buttonRow(primary: primary, card: card, context: context, copies: copies))
        return frame.root
    }

    // MARK: Stopped

    private static func stoppedCard(
        _ card: CoordinatorMessageCard,
        _ stopped: ToasttyStoppedCard,
        actions: ToasttyMessageCardActions,
        key: ToasttyOfferSelections.CardKey,
        context: MessageCardContext,
        copies: Bool
    ) -> WidgetPtr {
        let frame = frame(
            card, task: stopped.task, tone: "stopped", badge: "!", label: "Stopped",
            details: [CardDetail(stopped.reason)], context: context
        )
        append(frame.body, cardText(card.text, key: key, context: context, folds: true))
        if let hint = stopped.hint {
            Gtk.append(frame.body, wrapped(hint, classes: ["message-card-hint"]))
        }
        var primary: WidgetPtr?
        if let action = stopped.action {
            let button = Gtk.button(action.title, classes: ["message-card-button", "primary"])
            Gtk.setName(button, "coordinator.card.\(card.id).\(stoppedIdentifier(action.action))")
            Signal.connect(button, "clicked") { actions.run(action, stopped.task, card) }
            primary = button
        } else if stopped.showsTerminal {
            // The task's space, with the terminal that waits focused when
            // the host can show it; else what a click on its chip opens.
            let button = Gtk.button("Show Terminal", classes: ["message-card-button", "primary"])
            gtk_widget_set_tooltip_text(button, "Open the task's space, where its terminal waits")
            Gtk.setName(button, "coordinator.card.\(card.id).terminal")
            Signal.connect(button, "clicked") {
                if let showTerminal = actions.showTerminal {
                    showTerminal(stopped.task)
                } else {
                    context.onLink(CoordinatorTaskLink.url(taskID: stopped.task.id))
                }
            }
            primary = button
        }
        Gtk.append(frame.body, buttonRow(primary: primary, card: card, context: context, copies: copies))
        return frame.root
    }

    // MARK: Released

    private static func releasedCard(
        _ card: CoordinatorMessageCard,
        _ released: ToasttyReleasedCard,
        actions: ToasttyMessageCardActions,
        key: ToasttyOfferSelections.CardKey,
        context: MessageCardContext,
        copies: Bool
    ) -> WidgetPtr {
        let details = released.tags.isEmpty ? [] : [CardDetail(released.tags.joined(separator: " · "))]
        let frame = frame(card, task: released.task, tone: "released", badge: "▲", label: "Released", details: details, context: context)
        append(frame.body, cardText(card.text, key: key, context: context, folds: true))
        append(frame.body, shortcuts(card, task: released.task, actions: actions, key: key, context: context))
        Gtk.append(frame.body, buttonRow(primary: nil, card: card, context: context, copies: copies))
        return frame.root
    }

    // MARK: Question

    private static func openQuestionCard(
        _ card: CoordinatorMessageCard,
        _ question: ToasttyQuestionCard,
        actions: ToasttyMessageCardActions,
        key: ToasttyOfferSelections.CardKey,
        context: MessageCardContext,
        copies: Bool
    ) -> WidgetPtr {
        let selections = context.selections
        let content = question.content
        let canAnswer = question.state == .open(canAnswer: true)
        let cardKey = ToasttyOfferSelections.QuestionCardKey(cardID: card.id, requestID: content.requestID)
        func choiceKey(_ index: Int) -> ToasttyOfferSelections.QuestionKey {
            .init(cardID: card.id, requestID: content.requestID, question: index, choices: content.questions[index].choices)
        }
        func chosen(_ index: Int) -> Int? {
            selections.questionChoices[choiceKey(index)] ?? content.questions[index].suggested
        }
        func choose(_ choice: Int, _ index: Int) {
            selections.questionChoices[choiceKey(index)] = choice
            selections.questionChoiceRevisions[cardKey, default: 0] += 1
            selections.questionRefusals[cardKey] = nil
            context.changed()
        }

        let count = content.questions.count
        let frame = frame(
            card, task: question.task, tone: "question", badge: "?", label: "Question",
            details: count > 1 ? [CardDetail("\(count) questions")] : [], context: context
        )
        if let taskQuestion = question.taskQuestion {
            let line = MarkdownWidgets.label(
                "<span alpha=\"65%\">The task asks: </span>\(MarkdownWidgets.escape(taskQuestion))",
                classes: ["message-card-detail-text"], onLink: context.onLink
            )
            Gtk.setName(line, "coordinator.card.\(card.id).task-question")
            Gtk.append(frame.body, line)
        }
        append(frame.body, cardText(card.text, key: key, context: context, folds: true))
        for (index, item) in content.questions.enumerated() {
            let column = Gtk.vbox(spacing: 5)
            if let text = item.text {
                Gtk.append(column, wrapped(text, classes: ["message-card-detail-text", "dim-label"]))
            }
            // The first question is the task's own question and always
            // draws as rows. A side question with two short choices draws
            // as one small row of buttons.
            let choices = index > 0 && item.isSmall ? Gtk.hbox(spacing: 6) : Gtk.vbox(spacing: 5)
            for (choice, keyed) in item.keyedChoices.enumerated() {
                let isChosen = chosen(index) == choice
                let suggested = item.suggested == choice
                let button = gtk_button_new()!
                Gtk.addClasses(button, ["question-choice"] + (isChosen ? ["chosen"] : []))
                let line = Gtk.hbox(spacing: 9)
                if let key = keyed.key {
                    Gtk.append(line, Gtk.label(key, classes: ["question-choice-key"], ellipsize: false))
                }
                let text = wrapped(keyed.text, classes: ["question-choice-text"])
                gtk_widget_set_hexpand(text, 1)
                Gtk.append(line, text)
                if suggested {
                    Gtk.append(line, Gtk.label("SUGGESTED", classes: ["question-choice-suggested"], ellipsize: false))
                }
                gtk_button_set_child(cast(button), line)
                gtk_widget_set_sensitive(button, canAnswer.gboolean)
                gtk_widget_set_tooltip_text(button, suggested ? "\(item.choices[choice]), suggested" : item.choices[choice])
                Gtk.setName(button, "coordinator.card.\(card.id).q\(index).c\(choice)")
                Signal.connect(button, "clicked") { choose(choice, index) }
                Gtk.append(choices, button)
            }
            Gtk.append(column, choices)
            Gtk.append(frame.body, column)
        }
        append(frame.body, shortcuts(card, task: question.task, actions: actions, key: key, context: context))

        // The answers that Send sends: one for each question, or nil while
        // a question has no choice.
        var answers: [CoordinatorQuestionCardAnswer]? = []
        for (index, item) in content.questions.enumerated() {
            guard let choice = chosen(index), item.choices.indices.contains(choice) else { answers = nil; break }
            answers?.append(CoordinatorQuestionCardAnswer(question: item.text, choice: item.choices[choice]))
        }
        var primary: WidgetPtr?
        if let sendTitle = question.sendTitle {
            let isSending = selections.questionCardsSending.contains(cardKey)
            let send = Gtk.button(sendTitle, classes: ["message-card-button", "primary"])
            Gtk.setName(send, "coordinator.card.\(card.id).send")
            gtk_widget_set_sensitive(send, (answers != nil && isSending == false).gboolean)
            Signal.connect(send, "clicked") {
                guard let answers, selections.questionCardsSending.insert(cardKey).inserted else { return }
                let request = ToasttyQuestionCardAnswerRequest(
                    task: question.task, cardID: card.id, requestID: content.requestID, answers: answers
                )
                let revision = selections.questionChoiceRevisions[cardKey, default: 0]
                selections.questionRefusals[cardKey] = nil
                context.changed()
                let answer = actions.answer
                Task { @MainActor in
                    let note = await answer(request)
                    selections.questionCardsSending.remove(cardKey)
                    if let note, selections.questionChoiceRevisions[cardKey, default: 0] == revision {
                        selections.questionRefusals[cardKey] = note
                    }
                    context.changed()
                }
            }
            primary = send
        }
        Gtk.append(frame.body, buttonRow(primary: primary, card: card, context: context, copies: copies))
        if let refusal = selections.questionRefusals[cardKey] {
            let note = wrapped("⚠ " + refusal, classes: ["message-card-refusal"])
            Gtk.setName(note, "coordinator.card.\(card.id).refusal")
            Gtk.append(frame.body, note)
        }
        return frame.root
    }

    /// A question card whose question is over: one quiet line, which opens
    /// to the coordinator's text.
    private static func closedQuestionCard(
        _ card: CoordinatorMessageCard,
        _ question: ToasttyQuestionCard,
        key: ToasttyOfferSelections.CardKey,
        context: MessageCardContext
    ) -> WidgetPtr {
        let symbol: (String, String) = switch question.state {
        case .answered(_, .cancelled?): ("✕", "muted")
        case .answered(_, .sentUnconfirmed?): ("!", "amber")
        case .answered, .answeredInTask: ("✓", "done")
        case .open, .newerQuestion, .noLongerWaits, .archived: ("–", "muted")
        }
        let box = Gtk.vbox(classes: ["message-card-rows"])
        let line = cardLine(
            card, symbol: symbol.0, symbolClass: symbol.1, key: key, context: context,
            content: closedLineContent(question.closedText, task: question.task, context: context),
            opened: nil
        )
        Gtk.append(box, line)
        if let note = question.deliveryNote {
            let label = wrapped(note, classes: ["message-card-hint"])
            Gtk.margins(label, top: 0, bottom: 7, start: 31, end: 11)
            Gtk.append(box, label)
        }
        return box
    }

    // MARK: Plain

    /// A card that cannot draw as its kind: a quiet box with the task, when
    /// the host knows it, and the coordinator's text. It has no button, and
    /// no color or label of a kind, so it cannot pass as a card that
    /// Toastty drew from its own record.
    private static func plainCard(_ card: CoordinatorMessageCard, task: RemoteTaskSummary?, context: MessageCardContext) -> WidgetPtr {
        let box = Gtk.vbox(spacing: 8, classes: ["message-card-plain"])
        if let task {
            Gtk.append(box, taskChip(task, card: card, context: context))
        } else {
            let unknown = Gtk.label("? Task not found", classes: ["dim-label", "message-card-detail-text"])
            Gtk.setName(unknown, "coordinator.card.\(card.id).unknown-task")
            Gtk.append(box, unknown)
        }
        if card.text.isEmpty == false {
            Gtk.append(box, MarkdownWidgets.make(
                blocks: ToasttyMarkdownParser.cachedBlocks(card.text), linkPresenter: context.linkPresenter, onLink: context.onLink
            ))
        }
        return box
    }

    // MARK: - One-line cards

    /// Notes and closed cards next to each other in one quiet box, with the
    /// message's Copy and Reply under it when the box ends the message.
    /// Each line opens to the coordinator's text.
    private static func rowsBox(
        _ rows: [ToasttyShownCard],
        context: MessageCardContext,
        endButtons: ToasttyMessageCardEndButtons?
    ) -> WidgetPtr {
        let box = Gtk.vbox(classes: ["message-card-rows"])
        Gtk.setName(box, "coordinator.card-rows.\(rows.first?.card.id ?? "")")
        if rows.count > 1 {
            Gtk.append(box, Gtk.label("\(rows.count) UPDATES", classes: ["message-card-rows-title"]))
        }
        for (index, shown) in rows.enumerated() {
            if index > 0 {
                Gtk.append(box, gtk_separator_new(GTK_ORIENTATION_HORIZONTAL)!)
            }
            let key = ToasttyOfferSelections.CardKey(rowID: context.row.rowID, cardID: shown.card.id)
            let line: WidgetPtr
            switch shown.presentation {
            case .note(let note):
                line = noteLine(shown.card, note: note, key: key, context: context)
            case .closed(let closed):
                let isArchived = closed.reason == .archived
                let isDone = closed.reason == .merged || closed.reason == .done
                line = cardLine(
                    shown.card, symbol: isArchived ? "▣" : "✓", symbolClass: isDone ? "done" : "muted", key: key, context: context,
                    content: closedLineContent(closed.text, task: closed.task, context: context), opened: nil
                )
            case .review, .stopped, .released, .question, .plain:
                continue
            }
            Gtk.setName(line, "coordinator.card.\(shown.card.id)")
            Gtk.append(box, line)
        }
        guard let endButtons, endButtons.copies || endButtons.replies else { return box }
        let column = Gtk.vbox(spacing: 4)
        Gtk.append(column, box)
        Gtk.append(column, endButtonRow(endButtons, context: context))
        return column
    }

    /// A note: its first line, which opens to the whole text, and the task's
    /// title when the text does not name the task.
    private static func noteLine(
        _ card: CoordinatorMessageCard,
        note: ToasttyNoteRow,
        key: ToasttyOfferSelections.CardKey,
        context: MessageCardContext
    ) -> WidgetPtr {
        let line = ToasttyNoteRow.line(of: card.text, task: note.task)
        let (symbol, symbolClass): (String, String) = switch note.icon {
        case .merged: ("⤴", "done")
        case .done: ("✓", "done")
        case .archived: ("▣", "muted")
        case .new: ("+", "muted")
        case .other: ("→", "muted")
        }
        let label = gtk_label_new(nil)!
        gtk_label_set_markup(cast(label), MarkdownWidgets.markup(line.text, linkPresenter: nil))
        gtk_label_set_xalign(cast(label), 0)
        gtk_label_set_single_line_mode(cast(label), 1)
        gtk_label_set_ellipsize(cast(label), PANGO_ELLIPSIZE_END)
        Gtk.addClasses(label, ["message-card-line-text"])
        let button = gtk_button_new()!
        Gtk.addClasses(button, ["flat", "message-card-line-button"])
        gtk_button_set_child(cast(button), label)
        gtk_widget_set_hexpand(button, 1)
        gtk_widget_set_sensitive(button, card.text.isEmpty == false ? 1 : 0)
        gtk_widget_set_tooltip_text(button, ToasttyMessageQuote.excerpt(of: card.text))
        Gtk.setName(button, "coordinator.card.\(card.id).note")
        Signal.connect(button, "clicked") { context.toggle(key, in: \.closedCardsShowingNote) }
        // The task's own way to it, when the text has no link to it.
        let opened = line.namesTask ? nil : taskChip(note.task, card: card, context: context)
        return cardLine(card, symbol: symbol, symbolClass: symbolClass, key: key, context: context, content: button, opened: opened)
    }

    /// "PR #506 merged · title": the closed card's words and its task's
    /// title, which opens the task.
    private static func closedLineContent(_ text: String, task: RemoteTaskSummary, context: MessageCardContext) -> WidgetPtr {
        let line = Gtk.hbox(spacing: 6)
        Gtk.append(line, Gtk.label(text, classes: ["message-card-line-text", "dim-label"]))
        Gtk.append(line, Gtk.label("·", classes: ["dim-label"], ellipsize: false))
        let url = CoordinatorTaskLink.url(taskID: task.id)
        let title = gtk_label_new(nil)!
        gtk_label_set_markup(cast(title), "<a href=\"\(MarkdownWidgets.escape(url.absoluteString))\"><b>\(MarkdownWidgets.escape(ConversationLinkChip.taskTitle(task.title)))</b></a>")
        gtk_label_set_xalign(cast(title), 0)
        gtk_label_set_ellipsize(cast(title), PANGO_ELLIPSIZE_END)
        Gtk.addClasses(title, ["message-card-line-title"])
        gtk_widget_set_hexpand(title, 1)
        Signal.connectPointerBool(title, "activate-link") { _ in
            context.onLink(url)
            return true
        }
        Gtk.append(line, title)
        return line
    }

    /// A line's frame: the icon, the line, the chevron that opens the
    /// coordinator's text, and the text while it is open.
    private static func cardLine(
        _ card: CoordinatorMessageCard,
        symbol: String,
        symbolClass: String,
        key: ToasttyOfferSelections.CardKey,
        context: MessageCardContext,
        content: WidgetPtr,
        opened: WidgetPtr?
    ) -> WidgetPtr {
        let isOpen = context.selections.closedCardsShowingNote.contains(key)
        let column = Gtk.vbox(spacing: 8, classes: ["message-card-line"])
        let line = Gtk.hbox(spacing: 8)
        let mark = Gtk.label(symbol, classes: ["message-card-line-mark", symbolClass], xalign: 0.5, ellipsize: false)
        gtk_widget_set_size_request(mark, 12, -1)
        Gtk.append(line, mark)
        gtk_widget_set_hexpand(content, 1)
        Gtk.append(line, content)
        if card.text.isEmpty == false {
            let toggle = Gtk.iconButton(
                isOpen ? "pan-down-symbolic" : "pan-end-symbolic",
                tooltip: isOpen ? "Hide the coordinator's note" : "Show the coordinator's note",
                classes: ["flat", "message-card-line-toggle"]
            )
            Gtk.setName(toggle, "coordinator.card.\(card.id).toggle")
            Signal.connect(toggle, "clicked") { context.toggle(key, in: \.closedCardsShowingNote) }
            Gtk.append(line, toggle)
        }
        Gtk.append(column, line)
        if isOpen {
            let body = Gtk.vbox(spacing: 8)
            gtk_widget_set_margin_start(body, 20)
            if let opened { Gtk.append(body, opened) }
            Gtk.append(body, MarkdownWidgets.make(
                blocks: ToasttyMarkdownParser.cachedBlocks(card.text), linkPresenter: context.linkPresenter, onLink: context.onLink
            ))
            Gtk.append(column, body)
        }
        return column
    }

    // MARK: - Parts

    private struct CardDetail {
        let text: String
        let style: String?

        init(_ text: String, style: String? = nil) {
            self.text = text
            self.style = style
        }
    }

    /// A card with a band: the kind's badge and label, the task's chip and
    /// the details, and the neutral body under it.
    private static func frame(
        _ card: CoordinatorMessageCard,
        task: RemoteTaskSummary,
        tone: String,
        badge: String,
        label: String,
        details: [CardDetail],
        context: MessageCardContext
    ) -> (root: WidgetPtr, body: WidgetPtr) {
        let root = Gtk.vbox(classes: ["message-card", "tone-\(tone)"])
        let band = Gtk.hbox(spacing: 8, classes: ["message-card-band"])
        let kind = Gtk.hbox(spacing: 7)
        let badgeLabel = Gtk.label(badge, classes: ["message-card-badge"], xalign: 0.5, ellipsize: false)
        gtk_widget_set_valign(badgeLabel, GTK_ALIGN_CENTER)
        Gtk.append(kind, badgeLabel)
        Gtk.append(kind, Gtk.label(label.uppercased(), classes: ["message-card-kind"], ellipsize: false))
        gtk_widget_set_valign(kind, GTK_ALIGN_CENTER)
        Gtk.append(band, kind)
        let chip = taskChip(task, card: card, context: context)
        gtk_widget_set_valign(chip, GTK_ALIGN_CENTER)
        Gtk.append(band, chip)
        if details.isEmpty == false {
            let field = gtk_flow_box_new()!
            Gtk.addClasses(field, ["message-card-details"])
            gtk_flow_box_set_column_spacing(cast(field), 8)
            gtk_flow_box_set_row_spacing(cast(field), 2)
            gtk_flow_box_set_selection_mode(cast(field), GTK_SELECTION_NONE)
            gtk_widget_set_focusable(field, 0)
            gtk_widget_set_valign(field, GTK_ALIGN_CENTER)
            gtk_widget_set_halign(field, GTK_ALIGN_START)
            gtk_widget_set_hexpand(field, 1)
            Gtk.setName(field, "coordinator.card.\(card.id).details")
            for detail in details {
                var classes = ["message-card-detail"]
                if let style = detail.style { classes.append(style) }
                let label = wrapped(detail.text, classes: classes)
                gtk_flow_box_insert(cast(field), label, -1)
                if let child = gtk_widget_get_parent(label) { gtk_widget_set_focusable(child, 0) }
            }
            Gtk.append(band, field)
        }
        Gtk.append(root, band)
        let body = Gtk.vbox(spacing: 10, classes: ["message-card-body"])
        Gtk.append(root, body)
        return (root, body)
    }

    /// The task's chip, as the chat's text draws a link to it: its stage's
    /// dot and its title. A click opens the task as a click on its link
    /// does.
    private static func taskChip(_ task: RemoteTaskSummary, card: CoordinatorMessageCard, context: MessageCardContext) -> WidgetPtr {
        let url = CoordinatorTaskLink.url(taskID: task.id)
        let inner: String = if case .chip(let chip)? = context.linkPresenter?(url) {
            MarkdownWidgets.chipMarkup(chip)
        } else {
            "<b>\(MarkdownWidgets.escape(ConversationLinkChip.taskTitle(task.title)))</b>"
        }
        let label = gtk_label_new(nil)!
        gtk_label_set_markup(cast(label), "<a href=\"\(MarkdownWidgets.escape(url.absoluteString))\">\(inner)</a>")
        gtk_label_set_xalign(cast(label), 0)
        gtk_label_set_ellipsize(cast(label), PANGO_ELLIPSIZE_END)
        gtk_label_set_single_line_mode(cast(label), 1)
        gtk_widget_set_tooltip_text(label, "Open the task: \(task.title)")
        Gtk.addClasses(label, ["message-card-task"])
        Gtk.setName(label, "coordinator.card.\(card.id).task")
        Signal.connectPointerBool(label, "activate-link") { _ in
            context.onLink(url)
            return true
        }
        return label
    }

    /// The button's name for a stopped card's action, as on the Mac.
    private static func stoppedIdentifier(_ action: RemoteTaskAction) -> String {
        switch action {
        case .retry: "retry"
        case .cleanUp: "clean-up"
        case .archive: "archive"
        default: action.rawValue
        }
    }

    /// A card's shortcuts to its task's Scratchpads, such as the
    /// verification report (macOS `ToasttyMessageCardShortcuts`). They come
    /// from the task's record, so the coordinator's block cannot add one. A
    /// task without a Scratchpad, and a chat that opens none, shows no line.
    private static func shortcuts(
        _ card: CoordinatorMessageCard,
        task: RemoteTaskSummary,
        actions: ToasttyMessageCardActions,
        key: ToasttyOfferSelections.CardKey,
        context: MessageCardContext
    ) -> WidgetPtr? {
        guard task.scratchpads.isEmpty == false, let open = actions.openScratchpad else { return nil }
        let list = ToasttyMessageCardShortcutList(
            task.scratchpads, showsAll: context.selections.cardsShowingAllShortcuts.contains(key)
        )
        let flow = gtk_flow_box_new()!
        gtk_flow_box_set_selection_mode(cast(flow), GTK_SELECTION_NONE)
        gtk_flow_box_set_homogeneous(cast(flow), 0)
        gtk_flow_box_set_column_spacing(cast(flow), 8)
        gtk_flow_box_set_row_spacing(cast(flow), 8)
        gtk_flow_box_set_max_children_per_line(cast(flow), 12)
        // At its natural width the box packs the buttons to the left, as the
        // Mac's flow does, and wraps only when the card is narrow.
        gtk_widget_set_halign(flow, GTK_ALIGN_START)
        Gtk.addClasses(flow, ["message-card-shortcuts"])
        Gtk.setName(flow, "coordinator.card.\(card.id).scratchpads")
        func shortcut(_ title: String, icon: String?, name: String, tooltip: String, action: @escaping @MainActor () -> Void) {
            let button = gtk_button_new()!
            Gtk.addClasses(button, ["message-card-shortcut"] + (icon == nil ? ["more"] : []))
            let line = Gtk.hbox(spacing: 6)
            if let icon { Gtk.append(line, Gtk.image(icon, pixelSize: 14, classes: ["dim-label"])) }
            let label = Gtk.label(title, classes: ["message-card-shortcut-title"])
            gtk_label_set_max_width_chars(cast(label), 36)
            Gtk.append(line, label)
            gtk_button_set_child(cast(button), line)
            gtk_widget_set_tooltip_text(button, tooltip)
            Gtk.setName(button, name)
            Signal.connect(button, "clicked") { action() }
            gtk_flow_box_append(cast(flow), button)
            // A shortcut is a button, not a row of the box to select.
            if let child = gtk_widget_get_parent(button) { gtk_widget_set_focusable(child, 0) }
        }
        for (index, scratchpad) in list.shown.enumerated() {
            shortcut(
                scratchpad.title, icon: "text-x-generic-symbolic",
                name: "coordinator.card.\(card.id).scratchpad.\(index)",
                tooltip: "Open Scratchpad: \(scratchpad.title)"
            ) { open(scratchpad, task) }
        }
        if list.moreCount > 0 {
            shortcut(
                "+\(list.moreCount) more", icon: nil, name: "coordinator.card.\(card.id).scratchpads-more",
                tooltip: "Show \(list.moreCount) more"
            ) { context.toggle(key, in: \.cardsShowingAllShortcuts) }
        }
        return flow
    }

    /// The coordinator's words on a card, as Markdown. A text of several
    /// blocks shows its first block and "Show all"; a list at the start
    /// counts as one block, so that the labeled lines of a card all show.
    private static func cardText(
        _ text: String,
        key: ToasttyOfferSelections.CardKey,
        context: MessageCardContext,
        folds: Bool
    ) -> WidgetPtr? {
        guard text.isEmpty == false else { return nil }
        let blocks = ToasttyMarkdownParser.cachedBlocks(text)
        let first = ToasttyMessageCardTextFold.firstBlockCount(blocks)
        let showsAll = context.selections.cardsShowingAll.contains(key)
        let folded = folds && blocks.count > first && showsAll == false
        let column = Gtk.vbox(spacing: 6)
        // A block of offers or cards inside a card stays text.
        Gtk.append(column, MarkdownWidgets.make(
            blocks: folded ? Array(blocks.prefix(first)) : blocks,
            linkPresenter: context.linkPresenter,
            onLink: context.onLink
        ))
        if folds, blocks.count > first {
            let toggle = Gtk.button(showsAll ? "Show less" : "Show all", classes: ["flat", "message-card-link"])
            gtk_widget_set_halign(toggle, GTK_ALIGN_START)
            Gtk.setName(toggle, "coordinator.card.\(key.cardID).show-all")
            Signal.connect(toggle, "clicked") { context.toggle(key, in: \.cardsShowingAll) }
            Gtk.append(column, toggle)
        }
        return column
    }

    /// A card's buttons: the task's own button, when the card has one, then
    /// Reply, and the message's Copy at the end.
    private static func buttonRow(primary: WidgetPtr?, card: CoordinatorMessageCard, context: MessageCardContext, copies: Bool) -> WidgetPtr {
        let row = Gtk.hbox(spacing: 8, classes: ["message-card-buttons"])
        if let primary { Gtk.append(row, primary) }
        let reply = Gtk.button("↩ Reply", classes: ["message-card-button"])
        gtk_widget_set_tooltip_text(reply, "Reply to this message")
        Gtk.setName(reply, "coordinator.card.\(card.id).reply")
        Signal.connect(reply, "clicked") { context.reply(context.replyRequest) }
        Gtk.append(row, reply)
        let spacer = Gtk.hbox()
        gtk_widget_set_hexpand(spacer, 1)
        Gtk.append(row, spacer)
        if copies {
            let copy = Gtk.iconButton("edit-copy-symbolic", tooltip: "Copy the message", classes: ["flat", "transcript-hover-action"])
            Signal.connect(copy, "clicked") { context.copy(context.row.text) }
            Gtk.append(row, copy)
        }
        return row
    }

    /// The message's Copy and Reply under a box of lines or a plain card.
    private static func endButtonRow(_ endButtons: ToasttyMessageCardEndButtons, context: MessageCardContext) -> WidgetPtr {
        let footer = Gtk.hbox(spacing: 4)
        if endButtons.copies {
            let copy = Gtk.iconButton("edit-copy-symbolic", tooltip: "Copy", classes: ["flat", "transcript-hover-action"])
            Signal.connect(copy, "clicked") { context.copy(context.row.text) }
            Gtk.append(footer, copy)
        }
        if endButtons.replies {
            let reply = Gtk.iconButton("mail-reply-sender-symbolic", tooltip: "Reply", classes: ["flat", "transcript-hover-action"])
            Gtk.setName(reply, "coordinator.chat.reply")
            Signal.connect(reply, "clicked") { context.reply(context.replyRequest) }
            Gtk.append(footer, reply)
        }
        return footer
    }

    static func wrapped(_ text: String, classes: [String]) -> WidgetPtr {
        let label = Gtk.label(text, classes: classes, ellipsize: false)
        gtk_label_set_wrap(cast(label), 1)
        gtk_label_set_wrap_mode(cast(label), PANGO_WRAP_WORD_CHAR)
        return label
    }

    private static func append(_ box: WidgetPtr, _ child: WidgetPtr?) {
        if let child { Gtk.append(box, child) }
    }
}

/// The coordinator's offers in GTK (macOS `ToasttyOfferGroupView`): one
/// box with a card for each offer, Yes, Skip and Ask… on each, and one Send
/// answers that sends the choices as one message.
@MainActor
enum OfferCardWidgets {
    static func group(_ group: CoordinatorOfferGroup, offers: ToasttyOfferCards, context: MessageCardContext) -> WidgetPtr {
        let row = context.row
        let selections = context.selections
        let layout = ToasttyOfferGroupLayout(group)
        let takesAnswers = offers.answers.takesAnswers(at: row.rowID.sequence)
        let box = Gtk.vbox(classes: ["offer-group"])
        Gtk.setName(box, "coordinator.offers.\(row.rowID.sequence)")

        let header = Gtk.hbox(spacing: 8, classes: ["offer-group-header"])
        Gtk.append(header, Gtk.label("Offers · \(group.offers.count)", classes: ["offer-group-title"], ellipsize: false))
        let suggested = layout.shown.count + layout.more.count
        var parts: [String] = []
        if suggested > 0 { parts.append("\(suggested) that I suggest") }
        if layout.skips.isEmpty == false { parts.append("\(layout.skips.count) that I would skip") }
        let summary = Gtk.label(takesAnswers ? parts.joined(separator: ", ") : "an earlier list", classes: ["dim-label"], xalign: 1)
        gtk_widget_set_hexpand(summary, 1)
        Gtk.append(header, summary)
        Gtk.append(box, header)

        func separator() { Gtk.append(box, gtk_separator_new(GTK_ORIENTATION_HORIZONTAL)!) }
        func cards(_ list: [CoordinatorOffer]) {
            for offer in list {
                separator()
                Gtk.append(box, card(offer, offers: offers, context: context, takesAnswers: takesAnswers))
            }
        }
        cards(layout.shown)
        if layout.more.isEmpty == false {
            separator()
            let isOpen = selections.groupsShowingMore.contains(row.rowID)
            Gtk.append(box, foldLine(
                "\(layout.more.count) more that I suggest: \(titles(layout.more))", isOpen: isOpen, name: "more", trailing: nil
            ) {
                if selections.groupsShowingMore.remove(row.rowID) == nil { selections.groupsShowingMore.insert(row.rowID) }
                context.changed()
            })
            if isOpen { cards(layout.more) }
        }
        if layout.skips.isEmpty == false {
            separator()
            let isOpen = selections.groupsShowingSkips.contains(row.rowID)
            var skipAll: WidgetPtr?
            let open = selections.unanswered(layout.skips, in: row, answers: offers.answers)
            if takesAnswers, open.isEmpty == false {
                let title = open.count == layout.skips.count ? "Skip all \(layout.skips.count)" : "Skip the other \(open.count)"
                let button = choiceButton(
                    title, isSelected: selections.allSkipped(layout.skips, in: row, answers: offers.answers), isSuggested: true
                )
                Gtk.setName(button, "coordinator.offers.skip-all")
                Signal.connect(button, "clicked") {
                    selections.toggleSkipAll(layout.skips, in: row, answers: offers.answers)
                    context.changed()
                }
                skipAll = button
            }
            Gtk.append(box, foldLine(
                "\(layout.skips.count) that I would skip: \(titles(layout.skips))", isOpen: isOpen, name: "skips", trailing: skipAll
            ) {
                if selections.groupsShowingSkips.remove(row.rowID) == nil { selections.groupsShowingSkips.insert(row.rowID) }
                context.changed()
            })
            if isOpen { cards(layout.skips) }
        }
        separator()

        let pending = selections.pendingAnswers(for: group, in: row, answers: offers.answers)
        let answered = group.offers.filter { offers.answers.choice(for: $0.id, offeredAt: row.rowID.sequence) != nil }.count
        let footer = Gtk.hbox(spacing: 10, classes: ["offer-group-footer"])
        let count = MessageCardWidgets.wrapped(ToasttyOfferGroupPresentation.footerText(
            takesAnswers: takesAnswers, pending: pending.count, answered: answered, total: group.offers.count
        ), classes: ["dim-label", "offer-group-count"])
        gtk_label_set_xalign(cast(count), 0)
        gtk_widget_set_hexpand(count, 1)
        Gtk.setName(count, "coordinator.offers.count")
        Gtk.append(footer, count)
        if takesAnswers {
            let send = Gtk.button("Send answers", classes: ["message-card-button", "primary"])
            Gtk.setName(send, "coordinator.offers.send")
            gtk_widget_set_sensitive(send, (pending.isEmpty == false).gboolean)
            Signal.connect(send, "clicked") {
                if offers.actions.send(pending, row.timestamp) {
                    selections.didSend(pending, in: row)
                }
                context.changed()
            }
            Gtk.append(footer, send)
        }
        Gtk.append(box, footer)
        return box
    }

    private static func titles(_ offers: [CoordinatorOffer]) -> String {
        offers.map(\.plainTitle).joined(separator: "; ")
    }

    private static func foldLine(
        _ text: String,
        isOpen: Bool,
        name: String,
        trailing: WidgetPtr?,
        toggle: @escaping @MainActor () -> Void
    ) -> WidgetPtr {
        let line = Gtk.hbox(spacing: 10, classes: ["offer-fold"])
        let button = gtk_button_new()!
        Gtk.addClasses(button, ["flat", "offer-fold-button"])
        let content = Gtk.hbox(spacing: 8)
        Gtk.append(content, Gtk.image(isOpen ? "pan-down-symbolic" : "pan-end-symbolic", pixelSize: 12))
        let label = MessageCardWidgets.wrapped(text, classes: ["dim-label", "offer-fold-text"])
        gtk_label_set_xalign(cast(label), 0)
        gtk_label_set_lines(cast(label), isOpen ? 1 : 2)
        gtk_label_set_ellipsize(cast(label), PANGO_ELLIPSIZE_END)
        gtk_widget_set_hexpand(label, 1)
        Gtk.append(content, label)
        gtk_button_set_child(cast(button), content)
        gtk_widget_set_hexpand(button, 1)
        Gtk.setName(button, "coordinator.offers.show-\(name)")
        Signal.connect(button, "clicked") { toggle() }
        Gtk.append(line, button)
        if let trailing {
            gtk_widget_set_valign(trailing, GTK_ALIGN_CENTER)
            Gtk.append(line, trailing)
        }
        return line
    }

    /// One offer: a line that opens to its details, then its answer.
    private static func card(
        _ offer: CoordinatorOffer,
        offers: ToasttyOfferCards,
        context: MessageCardContext,
        takesAnswers: Bool
    ) -> WidgetPtr {
        let row = context.row
        let selections = context.selections
        let key = ToasttyOfferSelections.Key(rowID: row.rowID, offerID: offer.id)
        let isOpen = selections.openOffers.contains(key)
        let sent = offers.answers.choice(for: offer.id, offeredAt: row.rowID.sequence)
        let chosen = selections.choices[key]

        let card = Gtk.vbox(spacing: 8, classes: ["offer-card"])
        Gtk.setName(card, "coordinator.offer.\(offer.id)")
        let toggle = gtk_button_new()!
        Gtk.addClasses(toggle, ["flat", "offer-card-toggle"])
        let line = Gtk.hbox(spacing: 8)
        let chevron = Gtk.image(isOpen ? "pan-down-symbolic" : "pan-end-symbolic", pixelSize: 12)
        gtk_widget_set_valign(chevron, GTK_ALIGN_START)
        gtk_widget_set_margin_top(chevron, 3)
        Gtk.append(line, chevron)
        if let kind = offer.kind {
            let kindLabel = Gtk.label(kind.uppercased(), classes: ["offer-kind"], ellipsize: false)
            gtk_widget_set_valign(kindLabel, GTK_ALIGN_START)
            gtk_widget_set_margin_top(kindLabel, 2)
            Gtk.append(line, kindLabel)
        }
        let title = gtk_label_new(nil)!
        gtk_label_set_markup(cast(title), titleMarkup(offer.title))
        gtk_label_set_xalign(cast(title), 0)
        gtk_label_set_wrap(cast(title), 1)
        gtk_label_set_wrap_mode(cast(title), PANGO_WRAP_WORD_CHAR)
        Gtk.addClasses(title, ["offer-title"])
        gtk_widget_set_hexpand(title, 1)
        Gtk.append(line, title)
        if let listText = offer.listText {
            Gtk.append(line, Gtk.label(listText, classes: ["offer-list"] + (offer.isOnLastList ? ["last"] : []), ellipsize: false))
        }
        gtk_button_set_child(cast(toggle), line)
        gtk_widget_set_tooltip_text(toggle, isOpen ? "Hide what the offer is" : "Show what the offer is")
        Gtk.setName(toggle, "coordinator.offer.\(offer.id).toggle")
        Signal.connect(toggle, "clicked") {
            if selections.openOffers.remove(key) == nil { selections.openOffers.insert(key) }
            context.changed()
        }
        Gtk.append(card, toggle)

        if isOpen {
            let details = offer.details
            let column: WidgetPtr
            if details.isEmpty {
                column = Gtk.label("The coordinator gave no details. Ask it about this offer.", classes: ["dim-label", "offer-detail-label"])
            } else {
                let grid = gtk_grid_new()!
                gtk_grid_set_column_spacing(cast(grid), 12)
                gtk_grid_set_row_spacing(cast(grid), 6)
                for (index, detail) in details.enumerated() {
                    let label = Gtk.label(detail.label, classes: ["dim-label", "offer-detail-label"], ellipsize: false)
                    gtk_widget_set_valign(label, GTK_ALIGN_START)
                    gtk_grid_attach(cast(grid), label, 0, Int32(index), 1, 1)
                    let text = MarkdownWidgets.make(
                        blocks: ToasttyMarkdownParser.cachedBlocks(detail.text),
                        linkPresenter: context.linkPresenter,
                        onLink: context.onLink
                    )
                    gtk_widget_set_hexpand(text, 1)
                    gtk_grid_attach(cast(grid), text, 1, Int32(index), 1, 1)
                }
                column = grid
            }
            gtk_widget_set_margin_start(column, 20)
            Gtk.append(card, column)
        }

        let answer = Gtk.hbox(spacing: 6)
        gtk_widget_set_margin_start(answer, 20)
        if let sent {
            let text = sent == .yes ? "✓ You said yes" : "– You skipped it"
            let label = Gtk.label(text, classes: ["offer-answered", sent == .yes ? "yes" : "skip"], ellipsize: false)
            Gtk.setName(label, "coordinator.offer.\(offer.id).answered")
            Gtk.append(answer, label)
        } else if takesAnswers {
            for (title, choice) in [("Yes", CoordinatorOfferAnswer.Choice.yes), ("Skip", .skip)] {
                let isSuggested = choice == .yes ? offer.suggestion == .yes : offer.suggestion == .skip
                let button = choiceButton(title, isSelected: chosen == choice, isSuggested: isSuggested)
                Gtk.setName(button, "coordinator.offer.\(offer.id).\(choice == .yes ? "yes" : "skip")")
                Signal.connect(button, "clicked") {
                    selections.choose(choice, for: key)
                    context.changed()
                }
                Gtk.append(answer, button)
            }
            let ask = Gtk.button("Ask…", classes: ["flat", "offer-ask"])
            gtk_widget_set_tooltip_text(ask, "Ask the coordinator about this offer")
            Gtk.setName(ask, "coordinator.offer.\(offer.id).ask")
            Signal.connect(ask, "clicked") { offers.actions.ask(offer, row.timestamp) }
            Gtk.append(answer, ask)
        }
        if gtk_widget_get_first_child(answer) != nil {
            Gtk.append(card, answer)
        }
        return card
    }

    /// Yes or Skip on a card. The coordinator's suggestion has the accent's
    /// outline, and the user's choice is filled.
    private static func choiceButton(_ title: String, isSelected: Bool, isSuggested: Bool) -> WidgetPtr {
        Gtk.button(title, classes: ["offer-choice"] + (isSelected ? ["selected"] : []) + (isSuggested ? ["suggested"] : []))
    }

    /// The title's inline Markdown, such as a code span, without links: the
    /// title is the card's button.
    private static func titleMarkup(_ text: String) -> String {
        guard var attributed = try? AttributedString(
            markdown: text,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace, failurePolicy: .returnPartiallyParsedIfPossible)
        ) else { return MarkdownWidgets.escape(text) }
        for run in attributed.runs where run.link != nil {
            attributed[run.range].link = nil
        }
        return MarkdownWidgets.markup(attributed, linkPresenter: nil)
    }
}
#endif
