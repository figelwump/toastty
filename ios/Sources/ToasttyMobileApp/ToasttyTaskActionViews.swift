import ConversationUI
import RemoteProtocol
import SwiftUI
import ToasttyMobileDomain

// MARK: - Running an action

/// Runs a task action the user picked, through the nearest presenter,
/// which asks first where it should and shows what went wrong. Absent where
/// no presenter is installed, and views then show no actions.
struct ToasttyTaskActionRunner: Sendable {
    /// The third argument, for an action from a coordinator's card, checks
    /// the card's rule again just before the phone asks the Mac: it returns
    /// why the card no longer offers the action, or `nil`.
    let run: @MainActor @Sendable (RemoteTaskActionItem, RemoteTaskSummary, ToasttyTaskActionCardCheck?) -> Void
    /// Sends a question card's answers to the task that asked. A tap on
    /// Send answers is the user's choice: it asks nothing first.
    /// Returns why the answers did not go, which the card shows.
    var answer: @MainActor @Sendable (ToasttyQuestionCardAnswerRequest) async -> String? = { _ in nil }
}

/// Why the card that started an action would no longer offer it, from the
/// task as the phone holds it now; `nil` while it still does.
typealias ToasttyTaskActionCardCheck = @MainActor @Sendable () -> String?

private struct ToasttyTaskActionRunnerKey: EnvironmentKey {
    static let defaultValue: ToasttyTaskActionRunner? = nil
}

extension EnvironmentValues {
    var toasttyTaskActionRunner: ToasttyTaskActionRunner? {
        get { self[ToasttyTaskActionRunnerKey.self] }
        set { self[ToasttyTaskActionRunnerKey.self] = newValue }
    }
}

/// An action that waits for the user's yes. The phone asks before a merge,
/// unlike the Mac's one-click button, since a tap on glass is easy to make
/// by mistake. Mark Done and Delete ask as they do on the Mac.
struct ToasttyTaskActionConfirmation: Identifiable {
    let id = UUID()
    let item: RemoteTaskActionItem
    /// The task as the phone showed it, so the Mac refuses if its pull
    /// request changed since.
    let task: RemoteTaskSummary
    let title: String
    let message: String
    let confirmTitle: String
    let isDestructive: Bool

    /// `nil` for an action that runs without asking, as on the Mac.
    static func make(_ item: RemoteTaskActionItem, task: RemoteTaskSummary) -> Self? {
        let name = "\u{201C}\(task.title)\u{201D}"
        switch item.action {
        case .merge:
            let pullRequest = task.pullRequest.map { "PR #\($0.number)" }
            return Self(
                item: item,
                task: task,
                title: pullRequest.map { "Merge \($0)?" } ?? "Merge \(name)?",
                message: "Your Mac asks the task\u{2019}s agent to check \(pullRequest ?? "the pull request"), then merge it, "
                    + "unless tasks.toml merges directly. Toastty then closes the task space and removes its worktree.",
                confirmTitle: pullRequest.map { "Merge \($0)" } ?? "Merge",
                isDestructive: false
            )
        case .markDone:
            return Self(
                item: item,
                task: task,
                title: "Complete \(name)?",
                message: "Moves the task to Done and closes its task space on your Mac. The worktree stays.",
                confirmTitle: item.title,
                isDestructive: false
            )
        case .delete:
            return Self(
                item: item,
                task: task,
                title: "Delete \(name)?",
                message: "Removes the task from your Mac. This can\u{2019}t be undone.",
                confirmTitle: "Delete Task",
                isDestructive: true
            )
        case .archive, .cancelMerge, .cleanUp, .keepAsIs, .retry, .answerQuestion:
            return nil
        }
    }
}

struct ToasttyTaskArchiveSelection: Identifiable {
    var id: UUID { task.id }
    let item: RemoteTaskActionItem
    let task: RemoteTaskSummary
    /// For Archive Task… on a coordinator's card: the card's rule, checked
    /// again when the user confirms.
    var cardCheck: ToasttyTaskActionCardCheck?
}

/// One presenter's state: the question it asks, the archive sheet, and the
/// last failure.
@MainActor
@Observable
final class ToasttyTaskActionPresentation {
    var confirmation: ToasttyTaskActionConfirmation?
    var archive: ToasttyTaskArchiveSelection?
    var failure: ToasttyTaskActionFailure?

    func request(
        _ item: RemoteTaskActionItem, task: RemoteTaskSummary, controller: HomeScreenController,
        cardCheck: ToasttyTaskActionCardCheck? = nil
    ) {
        if item.action == .archive {
            if let refusal = cardCheck?() {
                failure = ToasttyTaskActionFailure(
                    title: "Couldn\u{2019}t archive \u{201C}\(task.title)\u{201D}", message: refusal, sentNothing: true
                )
                return
            }
            archive = ToasttyTaskArchiveSelection(item: item, task: task, cardCheck: cardCheck)
        } else if let confirmation = ToasttyTaskActionConfirmation.make(item, task: task) {
            self.confirmation = confirmation
        } else {
            send(item, task: task, controller: controller)
        }
    }

    func confirm(_ confirmation: ToasttyTaskActionConfirmation, controller: HomeScreenController) {
        self.confirmation = nil
        send(confirmation.item, task: confirmation.task, controller: controller)
    }

    private func send(_ item: RemoteTaskActionItem, task: RemoteTaskSummary, controller: HomeScreenController) {
        Task { @MainActor [weak self] in
            let failure = await controller.performTaskAction(item, on: task)
            if let failure { self?.failure = failure }
        }
    }

    /// Sends a question card's answers. A refusal shows on the card, not
    /// in an alert: the card is where the user just tapped. "Not sent" only
    /// when nothing went: a lost answer from the Mac says so instead.
    func answer(_ request: ToasttyQuestionCardAnswerRequest, controller: HomeScreenController) async -> String? {
        let failure = await controller.performTaskAction(
            HomeScreenController.answerQuestionItem,
            on: request.task,
            question: RemoteTaskQuestionAnswerRequest(
                requestID: request.requestID, cardID: request.cardID, answers: request.answers
            )
        )
        guard let failure else { return nil }
        return failure.sentNothing ? "Not sent. \(failure.message)" : failure.message
    }
}

/// Installs a task action runner for the views inside, and presents what
/// it needs: confirmations, the archive sheet, and failures. A sheet that
/// shows task actions installs its own, since a presenter under a sheet
/// cannot show anything over it.
struct ToasttyTaskActionPresenterModifier: ViewModifier {
    let controller: HomeScreenController
    let onPresentationChange: ((Bool) -> Void)?
    @State private var presentation = ToasttyTaskActionPresentation()

    func body(content: Content) -> some View {
        content
            .environment(\.toasttyTaskActionRunner, ToasttyTaskActionRunner(
                run: { [presentation, controller] item, task, cardCheck in
                    presentation.request(item, task: task, controller: controller, cardCheck: cardCheck)
                },
                answer: { [presentation, controller] request in
                    await presentation.answer(request, controller: controller)
                }
            ))
            .alert(
                presentation.confirmation?.title ?? "",
                isPresented: Binding(
                    get: { presentation.confirmation != nil },
                    set: { if $0 == false { presentation.confirmation = nil } }
                ),
                presenting: presentation.confirmation
            ) { confirmation in
                Button("Cancel", role: .cancel) {}
                Button(confirmation.confirmTitle, role: confirmation.isDestructive ? .destructive : nil) {
                    presentation.confirm(confirmation, controller: controller)
                }
            } message: { confirmation in
                Text(confirmation.message)
            }
            .alert(
                presentation.failure?.title ?? "",
                isPresented: Binding(
                    get: { presentation.failure != nil },
                    set: { if $0 == false { presentation.failure = nil } }
                ),
                presenting: presentation.failure
            ) { _ in
                Button("OK", role: .cancel) {}
            } message: { failure in
                Text(failure.message)
            }
            .sheet(item: Binding(
                get: { presentation.archive },
                set: { presentation.archive = $0 }
            )) { selection in
                ToasttyTaskArchiveSheet(
                    item: selection.item, task: selection.task, controller: controller, cardCheck: selection.cardCheck
                )
            }
            .onChange(of: isPresenting) { _, isPresenting in
                onPresentationChange?(isPresenting)
            }
    }

    private var isPresenting: Bool {
        presentation.confirmation != nil || presentation.failure != nil || presentation.archive != nil
    }
}

extension View {
    func toasttyTaskActionPresenter(
        _ controller: HomeScreenController, onPresentationChange: ((Bool) -> Void)? = nil
    ) -> some View {
        modifier(ToasttyTaskActionPresenterModifier(controller: controller, onPresentationChange: onPresentationChange))
    }
}

/// The coordinator chat's cards on the phone. A card reads its task as the
/// Mac's board shows it, or as the Mac's list of finished tasks does, and
/// its main button is the task's own: Merge or Complete Task, as the task
/// bar's, which the phone asks before, or Retry, Clean Up or Archive, as
/// the task's menu runs them. A card with only Reply offers the task's
/// Archive Task… when the task offers it, with the archive's own sheet;
/// the sheet checks the card's rule again when the user confirms. The Mac
/// checks the task's current actions and pull request again.
struct ToasttyCoordinatorMessageCardsModifier: ViewModifier {
    let controller: HomeScreenController
    /// Shows one of the task's Scratchpads over the chat.
    let openScratchpad: @MainActor (RemoteTaskScratchpad, RemoteTaskSummary) -> Void
    @Environment(\.toasttyTaskActionRunner) private var runner

    func body(content: Content) -> some View {
        content.toasttyMessageCards(ToasttyMessageCards(
            tasks: Self.tasks(
                board: controller.snapshot.taskBoard, finished: controller.finishedTasks,
                leaving: controller.tasksLeavingBoard,
                startedMerges: Set(controller.startedMerges.keys)
            ),
            canActOnTasks: runner != nil && controller.canActOnTasks,
            actions: ToasttyMessageCardActions(
                run: { [runner, controller] item, shown, card in
                    let task = Self.currentTask(shown.id, controller: controller) ?? shown
                    guard item.action == .archive else {
                        guard let offered = ToasttyMessageCards.cardAction(item.action, for: task, card: card) else { return }
                        runner?.run(offered, shown, nil)
                        return
                    }
                    // The card's Archive or its Archive Task…: the card's
                    // rule is checked on the tap, which shows why when the
                    // card no longer offers it, and again on the sheet's
                    // confirm.
                    let taskID = shown.id
                    let cardCheck: ToasttyTaskActionCardCheck = { @MainActor @Sendable () -> String? in
                        let current = Self.currentTask(taskID, controller: controller)
                        return ToasttyMessageCards.cardArchiveRefusal(
                            card, current: current, canActOnTasks: controller.canActOnTasks
                        )
                    }
                    let offered = ToasttyMessageCards.cardAction(.archive, for: task, card: card) ?? item
                    runner?.run(offered, shown, cardCheck)
                },
                answer: { [runner] request in
                    guard let runner else { return "Not sent. Toastty could not reach your Mac." }
                    return await runner.answer(request)
                },
                openScratchpad: openScratchpad
            )
        ))
    }

    /// The task as the phone holds it now.
    @MainActor
    static func currentTask(_ id: UUID, controller: HomeScreenController) -> RemoteTaskSummary? {
        tasks(
            board: controller.snapshot.taskBoard, finished: controller.finishedTasks,
            leaving: controller.tasksLeavingBoard, startedMerges: Set(controller.startedMerges.keys)
        )[id]
    }

    /// The tasks on the board, over the finished ones: a finished task whose
    /// task space is still open is on both, and the board has its actions.
    /// A merge that the user just started on this phone shows at once.
    static func tasks(
        board: MobileTaskBoard?, finished: ToasttyFinishedTasks, leaving: [UUID: RemoteTaskSummary] = [:],
        startedMerges: Set<UUID> = []
    ) -> [UUID: RemoteTaskSummary] {
        var tasks = leaving.merging(finished.summariesByID) { _, finished in finished }
        for task in board?.tasks ?? [] where task.hasRecord {
            tasks[task.id] = task
            if startedMerges.contains(task.id) { tasks[task.id]?.mergeControl?.isMergeStarting = true }
        }
        return tasks
    }
}

// MARK: - Task bar

/// Under a task space session's title, like the Mac's top bar: the task's
/// stage, its pull request, and the Merge control.
struct ToasttyTaskBar: View {
    let task: RemoteTaskSummary
    let controller: HomeScreenController

    var body: some View {
        // The Merge control always shows. When the bar has no room, the
        // pull request chip gives way first, since the control and the
        // menu name the pull request too; then the stage shortens.
        ViewThatFits(in: .horizontal) {
            content(showsPullRequest: true)
            content(showsPullRequest: false)
        }
        // A bar, like the navigation bar above it: its text stops growing
        // at the first accessibility size, so it cannot push the
        // transcript off the screen.
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, minHeight: 40)
        .background(ToasttyDesignTokens.raisedSurface)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(ToasttyDesignTokens.divider)
                .frame(height: 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("toastty-task-bar")
    }

    private func content(showsPullRequest: Bool) -> some View {
        HStack(spacing: 8) {
            HStack(spacing: 5) {
                RoundedRectangle(cornerRadius: 2)
                    .fill(ToasttyTaskDetailSheet.stageColor(task))
                    .frame(width: 8, height: 8)
                Text(task.stageTitle)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(ToasttyDesignTokens.secondaryText)
                    .lineLimit(1)
            }
            .fixedSize(horizontal: showsPullRequest, vertical: false)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Stage: \(task.stageTitle)")
            .accessibilityIdentifier("toastty-task-bar-stage")
            if showsPullRequest, let pullRequest = task.pullRequest {
                ToasttyTaskPullRequestChip(pullRequest: pullRequest)
            }
            Spacer(minLength: 4)
            if let control = task.mergeControl {
                ToasttyTaskMergeControlView(control: control, task: task, controller: controller)
            } else {
                ToasttyTaskBarActionsMenu(task: task, controller: controller)
            }
        }
    }
}

/// The task's actions in a menu of their own, for a task bar without a Merge
/// control: from an older Mac, or with a control this phone does not know.
struct ToasttyTaskBarActionsMenu: View {
    let task: RemoteTaskSummary
    let controller: HomeScreenController
    @Environment(\.toasttyTaskActionRunner) private var runner

    var body: some View {
        if runner != nil, controller.canActOnTasks, task.actions.isEmpty == false {
            Menu {
                ToasttyTaskActionMenuItems(task: task, controller: controller)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(ToasttyDesignTokens.primaryText)
                    .frame(width: 34, height: 28)
                    .background(
                        ToasttyDesignTokens.chipSurface,
                        in: RoundedRectangle(cornerRadius: ToasttyDesignTokens.chipCornerRadius, style: .continuous)
                    )
            }
            .disabled(controller.isTaskActionInFlight(task.id))
            .fixedSize()
            .accessibilityLabel("Task actions")
            .accessibilityIdentifier("toastty-task-bar-actions")
        }
    }
}

/// The Mac's Merge control in one of its states, with its ▼ menu. The menu
/// also lists the task's other actions that the control does not offer,
/// such as Mark Done or Delete, since the task bar is where a task session
/// offers them. Without a runner, or while the phone cannot act on tasks,
/// it shows the state without acting, so older Macs and devices without the
/// permission still see where the task stands.
struct ToasttyTaskMergeControlView: View {
    let control: RemoteTaskMergeControl
    let task: RemoteTaskSummary
    let controller: HomeScreenController
    @Environment(\.toasttyTaskActionRunner) private var runner
    @Environment(\.openURL) private var openURL

    private enum Tone {
        case merge
        case neutral
    }

    private var canAct: Bool {
        runner != nil && controller.canActOnTasks
    }

    private var isBusy: Bool {
        controller.isTaskActionInFlight(task.id)
    }

    /// The task's actions that the control offers neither by tap nor in
    /// its own menu: the Mac's control for a task without a pull request
    /// has no menu, and its task menu has more.
    private var otherActions: [RemoteTaskActionItem] {
        let offered = control.offeredActions
        return task.actions.filter { offered.contains($0.action) == false }
    }

    private var hasMenu: Bool {
        control.menu.isEmpty == false || otherActions.isEmpty == false
    }

    var body: some View {
        content
            .disabled(isBusy)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("toastty-task-merge-control")
            .accessibilityValue(control.kind.rawValue)
    }

    @ViewBuilder
    private var content: some View {
        switch control.kind {
        case .merge:
            splitButton(icon: "arrow.triangle.merge", tone: .merge) { run(control.action) }
        case .openPullRequest:
            // Opening the pull request is not a task action, so it works
            // read-only too.
            splitButton(icon: "arrow.up.right", tone: .neutral) {
                if let url = task.pullRequest?.url { openURL(url) }
            }
        case .completeTask:
            splitButton(icon: "checkmark", tone: .merge) { run(control.action) }
        case .archive:
            splitButton(icon: "archivebox", tone: .neutral) { run(control.action) }
        case .merging:
            menuLabel {
                HStack(spacing: 5) {
                    ToasttySpinner(size: 9, lineWidth: 1.5, color: ToasttyDesignTokens.secondaryText)
                    Text(control.title)
                        .lineLimit(1)
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(ToasttyDesignTokens.secondaryText)
                .padding(.horizontal, 9)
                .frame(height: 28)
                .overlay(
                    RoundedRectangle(cornerRadius: ToasttyDesignTokens.chipCornerRadius, style: .continuous)
                        .strokeBorder(ToasttyDesignTokens.border, lineWidth: 1)
                )
            }
        case .cleanupStopped:
            menuLabel {
                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption2.weight(.bold))
                    Text(control.title)
                        .lineLimit(1)
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(ToasttyDesignTokens.amberText)
                .frame(height: 28)
            }
            .accessibilityHint(control.detail ?? "")
        case .done:
            menuLabel {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark")
                        .font(.caption2.weight(.bold))
                    Text(control.title)
                        .lineLimit(1)
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(ToasttyDesignTokens.green)
                .frame(height: 28)
            }
        }
    }

    /// The Merge button shape: the primary action on the left and, when
    /// the Mac's menu has items, a ▼ that opens it.
    private func splitButton(icon: String, tone: Tone, primary: @escaping () -> Void) -> some View {
        let isActive = control.kind == .openPullRequest || canAct
        let showsMenu = canAct && hasMenu
        return HStack(spacing: 1) {
            Button(action: primary) {
                HStack(spacing: 4) {
                    if isBusy {
                        ToasttySpinner(size: 9, lineWidth: 1.5, color: foreground(tone))
                    } else {
                        Image(systemName: icon)
                            .font(.caption2.weight(.bold))
                    }
                    Text(control.title)
                        .lineLimit(1)
                }
                .padding(.horizontal, 9)
                .frame(height: 28)
                .background(segment(tone, leading: true, trailing: showsMenu == false))
            }
            .buttonStyle(.plain)
            .allowsHitTesting(isActive)
            .accessibilityLabel(control.title)
            .accessibilityHint(control.detail.map { "\($0). Opens the pull request." } ?? "")
            .accessibilityIdentifier("toastty-task-merge-control-primary")
            if showsMenu {
                Menu {
                    menuItems
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.caption2.weight(.bold))
                        .padding(.horizontal, 7)
                        .frame(height: 28)
                        .background(segment(tone, leading: false, trailing: true))
                }
                .accessibilityLabel("More task actions")
                .accessibilityIdentifier("toastty-task-merge-control-menu")
            }
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(foreground(tone))
        .opacity(isActive ? 1 : 0.75)
        .fixedSize()
    }

    /// A state that only opens its menu: the label with a ▼, or the label
    /// alone without a menu or while the phone cannot act.
    @ViewBuilder
    private func menuLabel(@ViewBuilder _ label: () -> some View) -> some View {
        if canAct, hasMenu {
            Menu {
                menuItems
            } label: {
                HStack(spacing: 4) {
                    label()
                    Image(systemName: "chevron.down")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(ToasttyDesignTokens.mutedText)
                }
            }
            .accessibilityLabel(control.title)
            .accessibilityHint(control.detail ?? "Shows task actions")
            .accessibilityIdentifier("toastty-task-merge-control-menu")
            .fixedSize()
        } else {
            label()
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(control.title)
                .accessibilityIdentifier("toastty-task-merge-control-primary")
                .fixedSize()
        }
    }

    @ViewBuilder
    private var menuItems: some View {
        ForEach(control.menu, id: \.self) { item in
            Button(item.title, systemImage: ToasttyTaskActionStyle.symbol(item.action)) { run(item) }
        }
        let others = otherActions
        if others.isEmpty == false {
            Section {
                ForEach(others, id: \.self) { item in
                    Button(
                        item.title,
                        systemImage: ToasttyTaskActionStyle.symbol(item.action),
                        role: item.action == .delete ? .destructive : nil
                    ) {
                        run(item)
                    }
                }
            }
        }
    }

    private func run(_ item: RemoteTaskActionItem?) {
        guard let item, canAct else { return }
        runner?.run(item, task, nil)
    }

    private func foreground(_ tone: Tone) -> Color {
        switch tone {
        case .merge: ToasttyDesignTokens.inkOnAmber
        case .neutral: ToasttyDesignTokens.primaryText
        }
    }

    private func segment(_ tone: Tone, leading: Bool, trailing: Bool) -> some View {
        let radius = ToasttyDesignTokens.chipCornerRadius
        return UnevenRoundedRectangle(
            topLeadingRadius: leading ? radius : 0,
            bottomLeadingRadius: leading ? radius : 0,
            bottomTrailingRadius: trailing ? radius : 0,
            topTrailingRadius: trailing ? radius : 0,
            style: .continuous
        )
        .fill(tone == .merge ? ToasttyDesignTokens.green : ToasttyDesignTokens.chipSurface)
    }
}

enum ToasttyTaskActionStyle {
    static func symbol(_ action: RemoteTaskAction) -> String {
        switch action {
        case .merge: "arrow.triangle.merge"
        case .markDone: "checkmark.square"
        case .archive: "archivebox"
        case .cancelMerge: "xmark.circle"
        case .cleanUp: "arrow.clockwise"
        case .keepAsIs: "hand.raised"
        case .retry: "arrow.clockwise"
        case .delete: "trash"
        case .answerQuestion: "arrowshape.turn.up.right"
        }
    }

    /// The Mac's detail pane draws Merge and Clean Up as its main buttons;
    /// Retry is the main way out of a failed setup.
    static func isPrimary(_ action: RemoteTaskAction) -> Bool {
        action == .merge || action == .cleanUp || action == .retry
    }
}

// MARK: - Menus and buttons

/// A task's actions in a row's context menu, after a divider.
struct ToasttyTaskActionMenuItems: View {
    let task: RemoteTaskSummary
    let controller: HomeScreenController
    @Environment(\.toasttyTaskActionRunner) private var runner

    var body: some View {
        if let runner, controller.canActOnTasks, task.actions.isEmpty == false {
            Section {
                ForEach(task.actions, id: \.self) { item in
                    Button(
                        item.title,
                        systemImage: ToasttyTaskActionStyle.symbol(item.action),
                        role: item.action == .delete ? .destructive : nil
                    ) {
                        runner.run(item, task, nil)
                    }
                }
            }
        }
    }
}

/// The detail sheet's buttons: the task's actions, two to a row.
struct ToasttyTaskActionButtons: View {
    let task: RemoteTaskSummary
    let controller: HomeScreenController
    @Environment(\.toasttyTaskActionRunner) private var runner

    var body: some View {
        if let runner, controller.canActOnTasks, task.actions.isEmpty == false {
            let isBusy = controller.isTaskActionInFlight(task.id)
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                ForEach(task.actions, id: \.self) { item in
                    Button {
                        runner.run(item, task, nil)
                    } label: {
                        Text(item.title)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .frame(maxWidth: .infinity, minHeight: 40)
                            .foregroundStyle(foreground(item.action))
                            .background(background(item.action), in: RoundedRectangle(
                                cornerRadius: ToasttyDesignTokens.controlCornerRadius, style: .continuous
                            ))
                            .overlay(
                                RoundedRectangle(cornerRadius: ToasttyDesignTokens.controlCornerRadius, style: .continuous)
                                    .strokeBorder(ToasttyTaskActionStyle.isPrimary(item.action)
                                        ? Color.clear : ToasttyDesignTokens.border, lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(isBusy)
                    .accessibilityIdentifier("toastty-task-action-\(item.action.rawValue)")
                }
            }
            .opacity(isBusy ? 0.6 : 1)
            .accessibilityIdentifier("toastty-task-detail-actions")
        }
    }

    private func foreground(_ action: RemoteTaskAction) -> Color {
        if ToasttyTaskActionStyle.isPrimary(action) { return ToasttyDesignTokens.inkOnAmber }
        return action == .delete ? ToasttyDesignTokens.red : ToasttyDesignTokens.primaryText
    }

    private func background(_ action: RemoteTaskAction) -> Color {
        ToasttyTaskActionStyle.isPrimary(action) ? ToasttyDesignTokens.amber : ToasttyDesignTokens.raisedSurface
    }
}

// MARK: - Archive

/// Archive Task…: what the Mac would close and lose, read from the Mac
/// first, then Cancel or Archive. Choices that would discard work stay on
/// the Mac: uncommitted changes or commits on no branch stop the archive.
struct ToasttyTaskArchiveSheet: View {
    let item: RemoteTaskActionItem
    let task: RemoteTaskSummary
    let controller: HomeScreenController
    /// For Archive Task… on a coordinator's card: why the card no longer
    /// offers it, checked when the user confirms.
    var cardCheck: ToasttyTaskActionCardCheck?

    private enum Load {
        case loading
        case ready(RemoteTaskArchiveCheck)
        case failed(String)
    }

    @Environment(\.dismiss) private var dismiss
    @State private var load = Load.loading
    @State private var closesPullRequest = false
    @State private var isArchiving = false
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Archive \u{201C}\(task.title)\u{201D}?")
                .font(.headline)
                .foregroundStyle(ToasttyDesignTokens.primaryText)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("toastty-task-archive-title")
            switch load {
            case .loading:
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Checking the worktree on your Mac…")
                        .font(.subheadline)
                        .foregroundStyle(ToasttyDesignTokens.secondaryText)
                }
                .padding(.vertical, 12)
            case .failed(let message):
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(ToasttyDesignTokens.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("toastty-task-archive-failure")
                buttons(canArchive: false)
            case .ready(let check):
                Text(Self.summary(check))
                    .font(.subheadline)
                    .foregroundStyle(ToasttyDesignTokens.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(Self.rows(check).enumerated()), id: \.offset) { _, row in
                        checkRow(row)
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("toastty-task-archive-checks")
                if let blocked = check.blockedReason {
                    Text(blocked)
                        .font(.footnote)
                        .foregroundStyle(ToasttyDesignTokens.amberText)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(ToasttyDesignTokens.amber.opacity(0.12), in: RoundedRectangle(
                            cornerRadius: ToasttyDesignTokens.controlCornerRadius, style: .continuous
                        ))
                        .accessibilityIdentifier("toastty-task-archive-blocked")
                }
                if let pullRequest = check.pullRequest {
                    Divider().overlay(ToasttyDesignTokens.divider)
                    Toggle("Close PR #\(pullRequest.number) on GitHub", isOn: $closesPullRequest)
                        .font(.subheadline)
                        .foregroundStyle(ToasttyDesignTokens.primaryText)
                        .tint(ToasttyDesignTokens.amber)
                        .disabled(check.blockedReason != nil)
                        .accessibilityIdentifier("toastty-task-archive-close-pull-request")
                }
                if let failure {
                    Text(failure)
                        .font(.footnote)
                        .foregroundStyle(ToasttyDesignTokens.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("toastty-task-archive-failure")
                }
                buttons(canArchive: check.blockedReason == nil)
            }
            Text("Deleting unpushed commits stays on the Mac.")
                .font(.caption)
                .foregroundStyle(ToasttyDesignTokens.mutedText)
                .frame(maxWidth: .infinity)
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(ToasttyDesignTokens.elevatedSurface)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .task {
            switch await controller.taskArchiveCheck(taskID: task.id) {
            case .answered(.ready(let check)):
                load = .ready(check)
            case .answered(.rejected(let reason, let message)):
                load = .failed(HomeScreenController.message(for: reason, macMessage: message))
            case .answered(.unrecognized):
                load = .failed("Your Mac answered in a way this app does not understand. Archive this task on your Mac.")
            case .unreachable:
                load = .failed("Toastty couldn\u{2019}t reach your Mac. Try again when it reconnects.")
            }
        }
    }

    private func buttons(canArchive: Bool) -> some View {
        HStack(spacing: 10) {
            Button {
                dismiss()
            } label: {
                Text("Cancel")
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .foregroundStyle(ToasttyDesignTokens.primaryText)
                    .background(ToasttyDesignTokens.raisedSurface, in: RoundedRectangle(
                        cornerRadius: ToasttyDesignTokens.controlCornerRadius, style: .continuous
                    ))
            }
            .accessibilityIdentifier("toastty-task-archive-cancel")
            Button {
                archive()
            } label: {
                HStack(spacing: 6) {
                    if isArchiving { ProgressView().controlSize(.small) }
                    Text("Archive")
                }
                .frame(maxWidth: .infinity, minHeight: 44)
                .foregroundStyle(canArchive ? ToasttyDesignTokens.red : ToasttyDesignTokens.mutedText)
                .background(ToasttyDesignTokens.raisedSurface, in: RoundedRectangle(
                    cornerRadius: ToasttyDesignTokens.controlCornerRadius, style: .continuous
                ))
                .overlay(
                    RoundedRectangle(cornerRadius: ToasttyDesignTokens.controlCornerRadius, style: .continuous)
                        .strokeBorder(ToasttyDesignTokens.border, lineWidth: 1)
                )
            }
            .disabled(canArchive == false || isArchiving)
            .accessibilityIdentifier("toastty-task-archive-confirm")
        }
        .font(.subheadline.weight(.semibold))
        .buttonStyle(.plain)
    }

    private func archive() {
        guard isArchiving == false else { return }
        // The task can move on while the sheet shows, such as its checks
        // passing, so that the card offers Merge in place of the archive.
        if let refusal = cardCheck?() {
            failure = refusal
            return
        }
        isArchiving = true
        failure = nil
        Task { @MainActor in
            // The pull request the sheet showed, from the archive check, is
            // the one the Mac must still have and may close.
            var shown = task
            if case .ready(let check) = load { shown.pullRequest = check.pullRequest }
            let result = await controller.performTaskAction(item, on: shown, closePullRequest: closesPullRequest)
            isArchiving = false
            if let result {
                failure = result.message
            } else {
                dismiss()
            }
        }
    }

    private struct CheckRow {
        let isClear: Bool
        let text: String
    }

    private func checkRow(_ row: CheckRow) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: row.isClear ? "checkmark" : "exclamationmark")
                .font(.caption.weight(.bold))
                .foregroundStyle(row.isClear ? ToasttyDesignTokens.green : ToasttyDesignTokens.amber)
                .frame(width: 14)
            Text(row.text)
                .font(.subheadline)
                .foregroundStyle(ToasttyDesignTokens.primaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    /// "The Mac closes the task space and its agents, removes the worktree,
    /// and keeps the remote branch."
    private static func summary(_ check: RemoteTaskArchiveCheck) -> String {
        var parts: [String] = []
        if check.closesTaskSpace {
            parts.append(check.agentSessions > 0 ? "closes the task space and its agents" : "closes the task space")
        }
        if check.removesWorktree { parts.append("removes the worktree") }
        if check.branch != nil { parts.append("keeps the remote branch") }
        guard parts.isEmpty == false else { return "The Mac marks the task archived." }
        let list = parts.count == 1 ? parts[0] : parts.dropLast().joined(separator: ", ") + ", and " + parts.last!
        return "The Mac \(list)."
    }

    private static func rows(_ check: RemoteTaskArchiveCheck) -> [CheckRow] {
        func count(_ number: Int, _ singular: String, _ plural: String) -> String {
            number == 1 ? "1 \(singular)" : "\(number) \(plural)"
        }
        var rows: [CheckRow] = []
        if check.removesWorktree {
            rows.append(check.uncommittedFiles == 0
                ? CheckRow(isClear: true, text: "Worktree has no uncommitted changes")
                : CheckRow(isClear: false, text: "\(count(check.uncommittedFiles, "uncommitted file", "uncommitted files")) in the worktree"))
        }
        if check.unpushedCommits > 0 {
            let commits = count(check.unpushedCommits, "commit is", "commits are")
            rows.append(CheckRow(isClear: false, text: "\(commits) not on the remote. The local branch stays."))
        }
        if check.orphanedCommits > 0 {
            let commits = count(check.orphanedCommits, "commit", "commits")
            rows.append(CheckRow(isClear: false, text: "\(commits) at the worktree\u{2019}s HEAD on no branch"))
        }
        if check.unsavedDocuments > 0 {
            let documents = count(check.unsavedDocuments, "unsaved document", "unsaved documents")
            rows.append(CheckRow(isClear: false, text: "\(documents) in the task space"))
        }
        return rows
    }
}

/// The coordinator's cards, and the rows of those that wait, in the
/// coordinator's chat only. Any other chat shows a block of cards as its text.
struct ToasttyOptionalCoordinatorCards: ViewModifier {
    let controller: HomeScreenController?
    let openScratchpad: @MainActor (RemoteTaskScratchpad, RemoteTaskSummary) -> Void
    let waitingCards: ToasttyCoordinatorWaitingCards
    /// What the user chose on the cards and did not send yet. The chat and
    /// the rows share it.
    @State private var cardSelections = ToasttyOfferSelections()

    func body(content: Content) -> some View {
        if let controller {
            content
                .modifier(waitingCards)
                .modifier(ToasttyCoordinatorMessageCardsModifier(controller: controller, openScratchpad: openScratchpad))
                .environment(cardSelections)
        } else {
            content
        }
    }
}
