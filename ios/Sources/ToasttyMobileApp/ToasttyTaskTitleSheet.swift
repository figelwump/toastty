import RemoteProtocol
import SwiftUI
import ToasttyMobileDomain
import UIKit

/// What a task session's title opens: the task's full title, its status
/// mark with its stage and why, its project and path, what only the Mac can
/// do, then "Started by" with the task that started it and "Child tasks"
/// with the tasks it started, as the Mac top bar's task details list them.
/// The task bar under the title keeps the stage's controls, so the sheet
/// has no actions. A tap on a task closes the sheet and passes the task, as
/// the sheet showed it, to `open`; the caller opens it once the sheet is
/// gone, since a task's detail is a sheet of its own.
struct ToasttyTaskTitleSheet: View {
    /// The task as the Mac lists it now; `nil` once it no longer does.
    let task: RemoteTaskSummary?
    /// The session's working folder: the task's worktree.
    let path: String?
    let controller: HomeScreenController
    let open: (RemoteTaskSummary) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var showsMerged = false
    @State private var copiedPath = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if let task {
                    header(task)
                    if let family = family(of: task) {
                        if let parent = family.parent {
                            section("Started by") {
                                parentRow(parent, reference: task)
                            }
                        }
                        if let progress = family.childProgress {
                            section("Child tasks", detail: ToasttyChildProgressChip.label(progress)) {
                                childRows(family, reference: task)
                            }
                        }
                    }
                } else {
                    Text("Your Mac no longer lists this task.")
                        .font(.callout)
                        .foregroundStyle(ToasttyDesignTokens.secondaryText)
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 24)
            .padding(.bottom, 18)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(ToasttyDesignTokens.elevatedSurface)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .accessibilityIdentifier("toastty-task-title-sheet")
        .onChange(of: path) { copiedPath = false }
    }

    private func family(of task: RemoteTaskSummary) -> MobileTaskFamily? {
        MobileTaskFamily.make(
            of: task,
            board: controller.snapshot.taskBoard,
            taskSpaceRow: controller.snapshot.subspaceRow(id:),
            finishedTask: controller.finishedTasks.summary(id:)
        )
    }

    // MARK: - The task

    private func header(_ task: RemoteTaskSummary) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(task.title)
                .font(.headline)
                .foregroundStyle(ToasttyDesignTokens.primaryText)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("toastty-task-title-sheet-title")
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                markColumn(task, font: .caption)
                Text([task.stageTitle, task.stageReason].filter { $0.isEmpty == false }.joined(separator: " \u{00B7} "))
                    .font(.caption)
                    .foregroundStyle(ToasttyDesignTokens.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("toastty-task-title-sheet-stage")
            locationLine(task)
            if let macStep = task.macStep {
                ToasttyTaskMacStepNote(text: macStep)
                    .padding(.top, 4)
            }
        }
    }

    /// "toastty · .../repos/toastty-coordinator-chat": the project, then the
    /// path without as many of its first folders as it must drop to fit, so
    /// its end shows. A tap on the path copies it.
    /// At accessibility text sizes the path takes its own line.
    @ViewBuilder
    private func locationLine(_ task: RemoteTaskSummary) -> some View {
        let project = task.projectTitle.flatMap { $0.isEmpty ? nil : $0 }
        let stacks = dynamicTypeSize.isAccessibilitySize
        if project != nil || path != nil {
            let layout = stacks
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                : AnyLayout(HStackLayout(spacing: 6))
            layout {
                if let project {
                    // Its whole name first, up to a width that leaves the
                    // path room: a longer name shortens.
                    CappedWidthLayout(maxWidth: stacks ? .infinity : 140) {
                        Text(project)
                            .foregroundStyle(ToasttyDesignTokens.secondaryText)
                            .lineLimit(1)
                    }
                    .layoutPriority(1)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Project: \(project)")
                    .accessibilityIdentifier("toastty-task-title-sheet-project")
                }
                if let path {
                    if project != nil, stacks == false {
                        Text("\u{00B7}")
                            .foregroundStyle(ToasttyDesignTokens.mutedText)
                            .accessibilityHidden(true)
                    }
                    Button {
                        UIPasteboard.general.string = path
                        copiedPath = true
                    } label: {
                        HStack(spacing: 5) {
                            FrontTrimmedPathText(path: path)
                                .foregroundStyle(ToasttyDesignTokens.mutedText)
                            Image(systemName: copiedPath ? "checkmark" : "doc.on.doc")
                                .font(.caption2)
                                .foregroundStyle(copiedPath ? ToasttyDesignTokens.green : ToasttyDesignTokens.mutedText)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Path: \(path)")
                    .accessibilityValue(copiedPath ? "Copied" : "")
                    .accessibilityHint("Copies the path")
                    .accessibilityIdentifier("toastty-task-title-sheet-path")
                }
            }
            .font(.caption2.monospaced())
        }
    }

    // MARK: - The family

    private func section(
        _ title: String, detail: String? = nil, @ViewBuilder rows: () -> some View
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text(title)
                    .textCase(.uppercase)
                    .font(.caption2.weight(.semibold))
                    .tracking(0.5)
                    .foregroundStyle(ToasttyDesignTokens.mutedText)
                Spacer(minLength: 0)
                if let detail {
                    Text(detail)
                        .font(.caption2.monospaced())
                        .foregroundStyle(ToasttyDesignTokens.secondaryText)
                }
            }
            .padding(.bottom, 2)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            rows()
        }
    }

    @ViewBuilder
    private func parentRow(_ parent: MobileTaskFamily.Parent, reference: RemoteTaskSummary) -> some View {
        if let task = parent.task {
            row(task, relation: "parent task", reference: reference)
        } else {
            // The Mac still has the parent, but the phone has nothing more
            // than its title to show or open.
            Text(parent.title)
                .font(.subheadline)
                .foregroundStyle(ToasttyDesignTokens.secondaryText)
                .lineLimit(2)
                .padding(.vertical, 10)
                .padding(.leading, Self.markWidth + 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("toastty-task-family-row-\(parent.id.uuidString)")
        }
    }

    @ViewBuilder
    private func childRows(_ family: MobileTaskFamily, reference: RemoteTaskSummary) -> some View {
        ForEach(family.openChildren) { child in
            row(child.task, relation: "child task", reference: reference, listedBucket: child.bucket)
        }
        let mergedCount = family.toShipChildren.count + family.unlistedMergedCount
        if mergedCount > 0 {
            if family.toShipChildren.isEmpty {
                mergedLine(count: mergedCount, showsDisclosure: false)
            } else {
                Button {
                    withAnimation(.easeOut(duration: 0.2)) { showsMerged.toggle() }
                } label: {
                    mergedLine(count: mergedCount, showsDisclosure: true)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(showsMerged
                    ? "Hide \(mergedCount) merged child \(mergedCount == 1 ? "task" : "tasks")"
                    : "Show \(mergedCount) merged child \(mergedCount == 1 ? "task" : "tasks")")
                .accessibilityIdentifier("toastty-task-family-merged")
                if showsMerged {
                    ForEach(family.toShipChildren) { child in
                        row(child, relation: "merged child task", reference: reference)
                            // Dimmed, as the Mac's list dims merged rows.
                            .opacity(0.62)
                    }
                    if family.unlistedMergedCount > 0 {
                        // Done tasks leave the board, and the Mac's list of
                        // finished tasks does not say which task started
                        // them, so the phone can only count them.
                        Text("\(family.unlistedMergedCount) more \(family.unlistedMergedCount == 1 ? "is" : "are") Done")
                            .font(.caption)
                            .foregroundStyle(ToasttyDesignTokens.mutedText)
                            .padding(.vertical, 8)
                            .padding(.leading, Self.markWidth + 10)
                    }
                }
            }
        }
    }

    private func mergedLine(count: Int, showsDisclosure: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark")
                .font(.caption.weight(.semibold))
                .foregroundStyle(ToasttyDesignTokens.green)
                .frame(width: Self.markWidth)
            Text("\(count) merged")
                .font(.subheadline)
                .foregroundStyle(ToasttyDesignTokens.secondaryText)
            Spacer(minLength: 0)
            if showsDisclosure {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(ToasttyDesignTokens.mutedText)
                    .rotationEffect(.degrees(showsMerged ? 90 : 0))
            }
        }
        .padding(.vertical, 10)
        .contentShape(Rectangle())
        .overlay(alignment: .bottom) {
            Rectangle().fill(ToasttyDesignTokens.divider).frame(height: 1)
        }
    }

    /// A task with its status mark and title, without a stage pill: the
    /// mark says where it stands, as in the Tasks tab. It names its project
    /// when that is not `reference`'s, as the Mac's list does.
    private func row(
        _ task: RemoteTaskSummary, relation: String, reference: RemoteTaskSummary, listedBucket: TaskBucket? = nil
    ) -> some View {
        let otherProject = task.projectWorkspaceID != reference.projectWorkspaceID || task.projectTitle != reference.projectTitle
        let project = otherProject ? task.projectTitle : nil
        return Button {
            dismiss()
            open(task)
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                markColumn(task, font: .subheadline)
                VStack(alignment: .leading, spacing: 1) {
                    Text(task.title)
                        .font(.subheadline)
                        .foregroundStyle(ToasttyDesignTokens.primaryText)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    if let project {
                        Text(project)
                            .font(.caption)
                            .foregroundStyle(ToasttyDesignTokens.mutedText)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(ToasttyDesignTokens.mutedText)
            }
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay(alignment: .bottom) {
            Rectangle().fill(ToasttyDesignTokens.divider).frame(height: 1)
        }
        .accessibilityLabel(
            "Go to \(relation) \(task.title)\(project.map { " in \($0)" } ?? ""), \(Self.stage(task, listedBucket: listedBucket))"
        )
        .accessibilityIdentifier("toastty-task-family-row-\(task.id.uuidString)")
    }

    // MARK: - Marks

    private static let markWidth: CGFloat = 16

    /// The task's mark in a column one line of `font` high, so it stays
    /// level with the text beside it at every text size.
    private func markColumn(_ task: RemoteTaskSummary, font: Font) -> some View {
        Text(" ")
            .font(font)
            .frame(width: Self.markWidth)
            .overlay { mark(task) }
            .accessibilityHidden(true)
    }

    /// The mark the Tasks tab shows for the task: its task space row's while
    /// that is open, which spins while an agent works and shows an unread
    /// turn, else the task's own.
    @ViewBuilder
    private func mark(_ task: RemoteTaskSummary) -> some View {
        if let taskSpaceID = task.taskSpaceWorkspaceID, let row = controller.snapshot.subspaceRow(id: taskSpaceID) {
            ToasttySubspaceRailMark(status: row.status, freshness: controller.freshness)
        } else {
            ToasttyTaskMark(task: task, freshness: controller.freshness)
        }
    }

    /// The stage VoiceOver reads for a row: the group the task lists in
    /// when its task space makes it more urgent than its stage, as a
    /// Running task with an unread turn needs the user.
    private static func stage(_ task: RemoteTaskSummary, listedBucket: TaskBucket?) -> String {
        if let listedBucket, listedBucket != MobileHomeBuckets.bucket(task) { return listedBucket.title }
        return task.stageTitle
    }
}

/// A path on one line. When the whole path does not fit, it shows ".../"
/// and as many of its last folders as fit, down to the last one, which
/// shortens at its end, as the Mac's `FrontTrimmedPathText` does.
private struct FrontTrimmedPathText: View {
    let path: String

    var body: some View {
        let labels = MobilePathLabels.frontTrimmed(path)
        ViewThatFits(in: .horizontal) {
            ForEach(labels.dropLast(), id: \.self) { label in
                Text(label).lineLimit(1).fixedSize()
            }
            Text(labels.last ?? path)
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }
}

/// Its one view at the view's own width, but no wider than `maxWidth` or the
/// room it is offered: a flexible frame would widen a short view instead.
private struct CappedWidthLayout: Layout {
    let maxWidth: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let view = subviews.first else { return .zero }
        let width = min(view.sizeThatFits(.unspecified).width, maxWidth, proposal.width ?? .infinity)
        return view.sizeThatFits(ProposedViewSize(width: width, height: proposal.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}
