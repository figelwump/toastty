import CoreState
import RemoteProtocol
import SwiftUI

/// A sidebar row for a task with no open task space in the window, such as
/// one whose task space closed before it finished, or one that waits for its
/// workspace to be picked. It opens the task in the Tasks view.
struct SidebarTaskRecordRow: View {
    let item: TaskBoardItem
    /// Names the project on the row: a project card already names it.
    var showsProject = true
    /// The task that started this one, named with a ↖ when the list shows
    /// the row without that task.
    var parentTaskTitle: String? = nil
    /// Drawn on one line, as the Needs you segment lists rows: the status
    /// line moves to the tooltip, and one tag shows.
    var isCompact = false
    let open: () -> Void

    @State private var isHovered = false

    private var label: String {
        var label = TaskBoardPresentation.addingReleaseAfterMerge(to: "\(item.title), \(TaskBoardPresentation.statusLine(item))", item)
        if showsProject, let project = item.projectTitle {
            label += ", in \(project)"
        }
        if let parentTaskTitle {
            label += ", started by \(parentTaskTitle)"
        }
        return label
    }

    private var markColor: Color {
        switch item.stage {
        case .needsYou(.review), .needsYou(.readyForReview): ToastyTheme.sidebarTaskReviewMark
        case .needsYou: ToastyTheme.sessionNeedsApprovalText
        default: ToastyTheme.sidebarSubspaceQuietMark
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Group {
                if TaskBoardPresentation.restingWait(item) != nil {
                    TaskWaitingGlyph()
                } else {
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(markColor)
                        .frame(width: 7, height: 7)
                }
            }
            .frame(width: 12, height: 17)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                titleLine
                if isCompact == false {
                    statusLine
                }
            }
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(isHovered ? ToastyTheme.sidebarSessionHoverBackground : Color.clear, in: RoundedRectangle(cornerRadius: 5))
        .contentShape(RoundedRectangle(cornerRadius: 5))
        .onTapGesture(perform: open)
        .onHover { isHovered = $0 }
        // A one-line row has no status line, so its tooltip carries it. An
        // empty tooltip shows nothing.
        .help(isCompact ? TaskBoardPresentation.statusLine(item) : "")
        .background {
            SidebarSemanticTextBridge(text: label)
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(.default, open)
    }

    private var titleLine: some View {
        HStack(spacing: 6) {
            SidebarView.styledSessionNameText(item.title, isEmphasized: false)
                .foregroundStyle(ToastyTheme.sidebarSessionAgentText)
                .lineLimit(1)
            if TaskBoardPresentation.releaseAfterMergeRequestedAt(item) != nil {
                TaskReleaseAfterMergeMark()
            }
            // The same label as a task space row that rests on its wait.
            if TaskBoardPresentation.restingWait(item) != nil {
                SidebarView.sessionWaitingChip()
                    .fixedSize()
            }
            if isCompact {
                Spacer(minLength: 0)
                compactTag
            }
        }
        .frame(minHeight: 17, alignment: .leading)
    }

    /// The one tag a one-line row shows: its pull request, else the task
    /// that started it, else its project where several share a list.
    @ViewBuilder
    private var compactTag: some View {
        if let pullRequest = item.pullRequest {
            SidebarView.sidebarTaskTag("#\(pullRequest.number)")
        } else if let parentTaskTitle {
            SidebarView.parentTaskTag(parentTaskTitle, maximumWidth: 90)
        } else if showsProject, let project = item.projectTitle {
            SidebarView.sidebarTaskTag(project)
        }
    }

    private var statusLine: some View {
        HStack(spacing: 6) {
            SidebarView.styledSessionSummaryText(TaskBoardPresentation.statusLine(item))
                .foregroundStyle(ToastyTheme.sidebarSummaryText)
                .lineLimit(1)
            Spacer(minLength: 0)
            if showsProject, let project = item.projectTitle {
                SidebarView.sidebarTaskTag(project)
            }
            if let parentTaskTitle {
                SidebarView.parentTaskTag(parentTaskTitle, maximumWidth: 90)
            }
        }
    }
}

/// The title and count above a bucket of open work.
struct SidebarGroupTitle: View {
    let title: String
    let count: Int

    var body: some View {
        HStack(spacing: 5) {
            Text(title.uppercased())
                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                .tracking(0.8)
            Text("\(count)")
                .font(ToastyTheme.fontWorkspaceAgentCount)
                .foregroundStyle(ToastyTheme.sidebarSessionPathText)
        }
    }
}

/// The critical tasks, in red, at the top of the sidebar's task list: above
/// every project card and both segments, so a production outage is the
/// first thing the list shows, whichever project the task is in. Each row
/// says "Critical · <service> down", the task, and what it does now. The
/// task keeps its own row in its card too. A click opens the task's space,
/// or the Tasks view for a task whose space is closed.
struct SidebarCriticalTasks: View {
    let tasks: [CriticalTaskItem]
    let open: (UUID) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(tasks) { task in
                SidebarCriticalTaskRow(task: task) { open(task.id) }
            }
        }
        .padding(.horizontal, 8)
        .padding(.bottom, 6)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("sidebar.critical")
    }
}

private struct SidebarCriticalTaskRow: View {
    let task: CriticalTaskItem
    let open: () -> Void

    @State private var isHovered = false

    private var label: String {
        "\(task.critical.headline) since \(task.critical.sinceText()), \(task.title), \(task.state)"
    }

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(ToastyTheme.sessionErrorText)
                .frame(width: 12, height: 17)
                .accessibilityHidden(true)
            // One line each for the service, the task and what it does now,
            // so a narrow sidebar cuts none of them short. Plain text: a
            // title is not Markdown.
            VStack(alignment: .leading, spacing: 1) {
                Text(task.critical.headline)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(ToastyTheme.sessionErrorText)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(minHeight: 17, alignment: .leading)
                Text(task.title)
                    .font(ToastyTheme.fontSidebarSummary)
                    .foregroundStyle(ToastyTheme.sidebarSessionAgentText)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    Text(task.state)
                        .font(ToastyTheme.fontSidebarSummary)
                        .foregroundStyle(ToastyTheme.sessionErrorText)
                        .lineLimit(1)
                    Text("since \(task.critical.sinceText())")
                        .font(ToastyTheme.fontSidebarSummary)
                        .foregroundStyle(ToastyTheme.sidebarSessionPathText)
                        .lineLimit(1)
                        .fixedSize()
                }
            }
        }
        .padding(.vertical, 5)
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            ToastyTheme.sessionErrorBackground.opacity(isHovered ? 1.6 : 1),
            in: RoundedRectangle(cornerRadius: 5)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 5)
                .strokeBorder(ToastyTheme.sessionErrorText.opacity(0.45), lineWidth: 1)
        }
        .contentShape(RoundedRectangle(cornerRadius: 5))
        .onTapGesture(perform: open)
        .onHover { isHovered = $0 }
        .background {
            SidebarSemanticTextBridge(text: label)
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(.default, open)
        .accessibilityIdentifier("sidebar.critical.\(task.id.uuidString)")
    }
}
