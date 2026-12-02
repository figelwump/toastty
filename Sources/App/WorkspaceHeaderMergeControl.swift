import CoreState
import SwiftUI

/// The merge control under a subspace's title in the top bar: the Merge
/// button with a menu that picks what it does, its in-progress form while
/// Toastty merges, the cleanup that follows a Merge and Clean,
/// or the done label. While the pull request is not ready to merge, the
/// button opens it instead, in a neutral color, and its menu merges it.
/// It takes the subtitle slot, so it has to fit the 16pt the top bar
/// leaves under the title.
struct WorkspaceHeaderMergeControl: View {
    let presentation: WorkspaceMergePresentation
    /// `<owner>/<repo>#<number>`, so the tooltip names exactly what merges.
    var pullRequestName: String = ""
    var merge: () -> Void = {}
    /// Merges in the given mode, from the menu of a pull request that is
    /// not ready to merge.
    var mergeInMode: (WorkspaceMergeMode) -> Void = { _ in }
    var openPullRequest: () -> Void = {}
    var setMode: (WorkspaceMergeMode) -> Void = { _ in }
    var retryCleanup: () -> Void = {}
    var cancelCleanup: () -> Void = {}
    var closeWithoutMerging: () -> Void = {}
    /// A task space: Merge goes through the task, which always cleans up,
    /// and its menu offers the task's own choices instead of the modes.
    var isTask = false
    var mergeWithoutChecks: () -> Void = {}
    var archiveTask: () -> Void = {}
    /// When Toastty closes a merged task's task space by itself, while it
    /// holds the cleanup; the menu then closes it now instead of archiving.
    var cleanupHeldUntil: Date? = nil
    var closeHeldTaskSpace: () -> Void = {}

    private var shortcut: ToasttyKeyboardShortcut { ToasttyKeyboardShortcuts.mergeWorkspacePullRequest }

    var body: some View {
        switch presentation {
        case .ready(_, let mode, let blocker):
            let tone: WorkspaceHeaderMergeButtonStyle.Tone = blocker == nil ? .merge : .neutral
            HStack(spacing: 1) {
                Button(action: blocker == nil ? merge : openPullRequest) {
                    HStack(spacing: 4) {
                        Image(systemName: blocker == nil ? "arrow.triangle.merge" : "arrow.up.right")
                            .font(.system(size: 8, weight: .bold))
                        titleText
                    }
                }
                .buttonStyle(WorkspaceHeaderMergeButtonStyle(corners: .leading, tone: tone))
                .help(primaryHelpText(mode: mode, blocker: blocker))
                .accessibilityLabel(presentation.title)
                .accessibilityIdentifier(blocker == nil ? "topbar.workspace.merge" : "topbar.workspace.merge.open")

                Menu {
                    if isTask {
                        if blocker != nil {
                            Button(shortcut.menuTitle("Merge \(presentation.pullRequest)"), action: merge)
                        }
                        Button("Merge Without Checks", action: mergeWithoutChecks)
                        Divider()
                        Button("Archive Task…", action: archiveTask)
                    } else if blocker != nil {
                        mergeActionItems(mode: mode)
                    } else {
                        modeMenuItems(mode: mode)
                    }
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 7, weight: .bold))
                        .frame(maxHeight: .infinity)
                }
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .buttonStyle(WorkspaceHeaderMergeButtonStyle(corners: .trailing, horizontalPadding: 4, tone: tone))
                .fixedSize()
                .help(menuHelpText(blocker: blocker))
                .accessibilityLabel("Merge options")
                .accessibilityIdentifier("topbar.workspace.merge.mode")

                if isTask, blocker == .checksRunning {
                    Text(PullRequestMergeBlocker.checksRunning.label)
                        .font(ToastyTheme.fontWorkspaceMergeProgress)
                        .foregroundStyle(ToastyTheme.sidebarSummaryText)
                        .lineLimit(1)
                        .padding(.leading, 5)
                        .layoutPriority(-1)
                }
            }

        case .merging, .cleaningUp, .closing:
            progressLabel
                .accessibilityIdentifier("topbar.workspace.merge.progress")

        case .cleanupFailed(_, let reason):
            cleanupMenu {
                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 8, weight: .bold))
                    titleText
                    chevron
                }
                .font(ToastyTheme.fontWorkspaceMergeProgress)
                .foregroundStyle(ToastyTheme.sidebarSummaryText)
                .frame(height: ToastyTheme.workspaceMergeControlHeight)
            }
            .help(reason)
            .accessibilityIdentifier("topbar.workspace.merge.cleanup-failed")

        case .done:
            if isTask {
                // A merged task's task space that Toastty holds open closes
                // the way the hold ends. Another task space that stays open
                // after its task merged or was marked done can still be
                // archived, which also removes its worktree.
                Menu {
                    if cleanupHeldUntil != nil {
                        Button(TaskBoardPresentation.DetailAction.closeTaskSpace.title, action: closeHeldTaskSpace)
                    } else {
                        Button("Archive Task…", action: archiveTask)
                    }
                } label: {
                    doneLabel(showsChevron: true)
                }
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .buttonStyle(.plain)
                // Vertical only, so a long pull request label still truncates.
                .fixedSize(horizontal: false, vertical: true)
                .help(doneTaskHelpText)
                .accessibilityLabel(presentation.title)
                .accessibilityIdentifier("topbar.workspace.merge.done")
            } else {
                doneLabel(showsChevron: false)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(presentation.title)
                    .accessibilityIdentifier("topbar.workspace.merge.done")
            }
        }
    }

    private var doneTaskHelpText: String {
        guard let until = cleanupHeldUntil else {
            return "Archive the task to close its task space and remove its worktree"
        }
        let phrase = TaskBoardPresentation.heldCleanupPhrase(until: until, now: Date())
        return "Merged. The \(phrase); Close Task Space closes it now and removes its worktree and branches"
    }

    private func doneLabel(showsChevron: Bool) -> some View {
        HStack(spacing: 3) {
            Image(systemName: "checkmark")
                .font(.system(size: 8, weight: .bold))
            titleText
            if showsChevron {
                chevron
            }
        }
        .font(ToastyTheme.fontWorkspaceMergeProgress)
        .foregroundStyle(ToastyTheme.sidebarSubspaceDoneMark)
        .frame(height: ToastyTheme.workspaceMergeControlHeight)
    }

    @ViewBuilder
    private func modeMenuItems(mode: WorkspaceMergeMode) -> some View {
        ForEach(WorkspaceMergeMode.allCases, id: \.self) { option in
            Toggle(
                option == mode ? shortcut.menuTitle(option.menuTitle) : option.menuTitle,
                isOn: Binding(
                    get: { option == mode },
                    set: { isOn in
                        if isOn { setMode(option) }
                    }
                )
            )
        }
        // A one-off action, not a mode, so the button and its
        // shortcut never close a pull request.
        Divider()
        Button(WorkspaceMergePresentation.closeWithoutMergingTitle, action: closeWithoutMerging)
    }

    /// The modes as actions, like the sidebar's context menu: the button
    /// opens the pull request, so the menu is where it merges.
    @ViewBuilder
    private func mergeActionItems(mode: WorkspaceMergeMode) -> some View {
        ForEach(WorkspaceMergeMode.allCases, id: \.self) { option in
            let title = WorkspaceMergePresentation.actionTitle(mode: option, pullRequest: presentation.pullRequest)
            Button(option == mode ? shortcut.menuTitle(title) : title) {
                mergeInMode(option)
            }
        }
        Divider()
        Button(WorkspaceMergePresentation.closeWithoutMergingTitle, action: closeWithoutMerging)
    }

    private func primaryHelpText(mode: WorkspaceMergeMode, blocker: PullRequestMergeBlocker?) -> String {
        if let blocker {
            return "\(blocker.label): \(pullRequestName) is not ready to merge. Open it on GitHub, "
                + "or merge it anyway from the menu or with \(shortcut.symbolLabel)"
        }
        return shortcut.helpText(isTask ? taskHelpText : helpText(for: mode))
    }

    private func menuHelpText(blocker: PullRequestMergeBlocker?) -> String {
        if isTask { return "More ways to finish this task" }
        return blocker == nil ? "Choose what the Merge button does" : "Merge anyway, or close the pull request"
    }

    private var taskHelpText: String {
        "Merge \(pullRequestName) the task's way: its agent checks it first unless tasks.toml says merge = \"direct\". "
            + "Toastty then closes the task space and removes its worktree"
    }

    private func helpText(for mode: WorkspaceMergeMode) -> String {
        switch mode {
        case .mergeAndCleanUp:
            return "Merge \(pullRequestName), then close this workspace and remove its worktree once it merges"
        case .mergeOnly:
            return "Merge \(pullRequestName)"
        }
    }

    private var progressLabel: some View {
        HStack(spacing: 4) {
            SessionStatusIndicator(state: .spinner, size: 8, lineWidth: 1.5)
            titleText
        }
        .font(ToastyTheme.fontWorkspaceMergeProgress)
        .foregroundStyle(ToastyTheme.sidebarSummaryText)
        .padding(.horizontal, ToastyTheme.workspaceMergeControlHorizontalPadding)
        .frame(height: ToastyTheme.workspaceMergeControlHeight)
        .overlay(
            RoundedRectangle(cornerRadius: ToastyTheme.workspaceMergeControlCornerRadius)
                .strokeBorder(ToastyTheme.subtleBorder, lineWidth: 1)
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(presentation.title)
    }

    /// A stopped cleanup opens a menu to retry or drop it.
    private func cleanupMenu(@ViewBuilder label: () -> some View) -> some View {
        Menu {
            Button("Retry Clean Up", action: retryCleanup)
            Button("Don't Clean Up", action: cancelCleanup)
        } label: {
            label()
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        // Vertical only, so a long pull request label still truncates.
        .fixedSize(horizontal: false, vertical: true)
    }

    private var chevron: some View {
        Image(systemName: "chevron.down")
            .font(.system(size: 7, weight: .bold))
    }

    // No fixed size: a long pull request label truncates inside the title
    // column instead of widening it.
    private var titleText: some View {
        Text(presentation.title)
            .lineLimit(1)
            .truncationMode(.tail)
    }
}

/// Observes the board so a readiness or reply change updates the header even
/// when the workspace itself has not changed.
struct WorkspaceHeaderTaskControl: View {
    @ObservedObject var board: TaskBoardStore
    let coordinator: TaskCoordinator
    let taskID: UUID

    private var stage: TaskStage? {
        board.items().first(where: { $0.id == .task(taskID) })?.stage
    }

    var body: some View {
        let stage = stage
        if stage == .done {
            // A done task space that stays open, such as one an agent
            // marked done, says so instead of offering only Archive.
            Menu {
                Button("Archive Task…") {
                    TaskActions.archive(taskID: taskID, coordinator: coordinator)
                }
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "checkmark")
                        .font(.system(size: 8, weight: .bold))
                    Text("Done")
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 7, weight: .bold))
                }
                .font(ToastyTheme.fontWorkspaceMergeProgress)
                .foregroundStyle(ToastyTheme.sidebarSubspaceDoneMark)
                .frame(height: ToastyTheme.workspaceMergeControlHeight)
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .buttonStyle(.plain)
            .fixedSize()
            .help("This task is done. Archive it to close its task space")
            .accessibilityLabel("Done")
            .accessibilityIdentifier("topbar.workspace.task-done")
        } else if stage == .needsYou(.readyForReview) {
            Button {
                // Recheck the current board before accepting the result.
                guard self.stage == .needsYou(.readyForReview) else { return }
                TaskActions.perform("Unable to Complete Task") {
                    try TaskActions.run(.markDone, taskID: taskID, coordinator: coordinator)
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark")
                        .font(.system(size: 8, weight: .bold))
                        .accessibilityHidden(true)
                    Text("Complete Task")
                        .lineLimit(1)
                }
            }
            .buttonStyle(WorkspaceHeaderMergeButtonStyle(corners: .all))
            .help("Mark this task done and close its task space")
            .accessibilityIdentifier("topbar.workspace.complete-task")
        } else {
            WorkspaceHeaderArchiveControl {
                TaskActions.archive(taskID: taskID, coordinator: coordinator)
            }
        }
    }
}

/// A task without a pull request can stop without accepting the result.
struct WorkspaceHeaderArchiveControl: View {
    let archive: () -> Void

    var body: some View {
        Button(action: archive) {
            HStack(spacing: 4) {
                Image(systemName: "archivebox")
                    .font(.system(size: 8, weight: .bold))
                Text("Archive Task…")
                    .lineLimit(1)
            }
        }
        .buttonStyle(WorkspaceHeaderMergeButtonStyle(corners: .all, tone: .neutral))
        .help("Review what will close before archiving this task")
        .accessibilityIdentifier("topbar.workspace.archive-task")
    }
}

/// The header of the coordinator's workspace. While the agent does not run
/// it says so and offers Restart; while it runs it shows `running`, the
/// header's usual summary.
struct WorkspaceHeaderCoordinatorControl<Running: View>: View {
    @ObservedObject var controller: CoordinatorController
    /// Observed: a session that starts or stops changes the control.
    @ObservedObject var sessionRuntimeStore: SessionRuntimeStore
    @ViewBuilder let running: () -> Running

    var body: some View {
        let status = controller.status
        switch status?.agentState {
        case .notRunning?:
            HStack(spacing: 8) {
                WorkspaceHeaderSubtitleText(text: "Agent not running")
                Button("Restart Coordinator") {
                    controller.perform(.restart)
                }
                .buttonStyle(WorkspaceHeaderMergeButtonStyle(corners: .all, tone: .neutral))
                .help(status?.startFailure ?? "Start a fresh agent session for the coordinator")
                .accessibilityIdentifier("topbar.workspace.restart-coordinator")
            }
        case .starting?:
            WorkspaceHeaderSubtitleText(text: "Starting the agent…")
        case .running?, nil:
            running()
        }
    }
}

private struct WorkspaceHeaderMergeButtonStyle: ButtonStyle {
    enum Corners {
        case all
        case leading
        case trailing
    }

    /// Green while the pull request is ready to merge, neutral while the
    /// button only opens it.
    enum Tone {
        case merge
        case neutral
    }

    let corners: Corners
    var horizontalPadding: CGFloat = ToastyTheme.workspaceMergeControlHorizontalPadding
    var tone: Tone = .merge
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        let radius = ToastyTheme.workspaceMergeControlCornerRadius
        configuration.label
            .font(ToastyTheme.fontWorkspaceMergeButton)
            .foregroundStyle(tone == .merge ? ToastyTheme.accentDark : ToastyTheme.sidebarDisclosureText)
            .padding(.horizontal, horizontalPadding)
            .frame(height: ToastyTheme.workspaceMergeControlHeight)
            .background(
                UnevenRoundedRectangle(
                    topLeadingRadius: corners != .trailing ? radius : 0,
                    bottomLeadingRadius: corners != .trailing ? radius : 0,
                    bottomTrailingRadius: corners != .leading ? radius : 0,
                    topTrailingRadius: corners != .leading ? radius : 0
                )
                .fill(tone == .merge ? ToastyTheme.sidebarSubspaceDoneMark : ToastyTheme.sidebarDisclosureBackground)
            )
            .brightness(configuration.isPressed ? -0.08 : isHovered ? 0.06 : 0)
            .contentShape(Rectangle())
            .onHover { isHovered = $0 }
    }
}

/// A task space's title in the top bar: the title with a ▾, as a button
/// that opens the task's details, with its parent and child tasks. The
/// details read the board only while they show.
struct WorkspaceHeaderTaskTitleButton: View {
    let title: String
    let taskID: UUID
    @ObservedObject var taskBoard: TaskBoardStore
    /// The window's workspaces, for the sidebar's order of child tasks.
    let windowWorkspaceIDs: [UUID]
    let openTask: (UUID) -> Void
    /// Opens this task in the Tasks view, for child tasks past what the
    /// list shows.
    let showInTasksView: () -> Void

    @State private var isPresented = false
    @State private var isHovered = false

    var body: some View {
        let isLit = isPresented || isHovered
        Button {
            isPresented.toggle()
        } label: {
            HStack(spacing: 4) {
                Text(title)
                    .font(ToastyTheme.fontTitle)
                    .foregroundStyle(ToastyTheme.primaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .accessibilityIdentifier("topbar.workspace.title")
                Image(systemName: "chevron.down")
                    .font(.system(size: 7.5, weight: .bold))
                    .foregroundStyle(isLit ? ToastyTheme.primaryText : ToastyTheme.sidebarChildContextText)
                    .fixedSize()
            }
            // The hover fill reaches past the title, so the title still lines
            // up with the line under it.
            .background {
                RoundedRectangle(cornerRadius: 5)
                    .fill(isLit ? ToastyTheme.sidebarDisclosureBackground : Color.clear)
                    .padding(.horizontal, -4)
                    .padding(.vertical, -1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(title)
        .accessibilityLabel(title)
        .accessibilityHint("Shows the task's details, its parent and its child tasks")
        .accessibilityIdentifier("topbar.workspace.task-details")
        .background {
            SidebarSemanticTextBridge(text: "Task details: \(title)")
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
        }
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            WorkspaceHeaderTaskDetails(
                title: title,
                taskID: taskID,
                taskBoard: taskBoard,
                windowWorkspaceIDs: windowWorkspaceIDs,
                onSelectTask: { taskID in
                    isPresented = false
                    openTask(taskID)
                },
                onShowTaskInTasksView: {
                    isPresented = false
                    showInTasksView()
                }
            )
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(width: 340, alignment: .leading)
            // The rows' colors are the hover card's, made for its dark
            // background.
            .presentationBackground(ToastyTheme.hoverTipBackground)
            .preferredColorScheme(.dark)
        }
    }
}

/// The open popover's content: observes the board, so a child's new stage
/// shows while it is open.
private struct WorkspaceHeaderTaskDetails: View {
    let title: String
    let taskID: UUID
    @ObservedObject var taskBoard: TaskBoardStore
    let windowWorkspaceIDs: [UUID]
    let onSelectTask: (UUID) -> Void
    let onShowTaskInTasksView: () -> Void

    var body: some View {
        let items = taskBoard.items()
        let item = items.first { $0.id == .task(taskID) }
        let path = taskBoard.coordinator?.records.record(id: taskID).flatMap { $0.worktree?.path ?? $0.projectRoot }
        TaskDetailsCard(
            title: item?.title ?? title,
            item: item,
            path: path.map(SidebarSessionPresentation.abbreviatedHomePathLabel),
            absolutePath: path,
            family: SidebarSubspacePresentation.taskFamily(of: taskID, items: items, workspaceIDs: windowWorkspaceIDs),
            onSelectTask: onSelectTask,
            onShowTaskInTasksView: onShowTaskInTasksView
        )
    }
}
