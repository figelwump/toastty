import ConversationUI
import RemoteProtocol
import SwiftUI
import ToasttyMobileDomain
import UIKit

/// Which Subspaces groups, or with the task system which project cards, the
/// user collapsed, kept across launches so a long list stays folded away.
struct ToasttyCollapsedSubspaceGroups: Equatable {
    static let preferenceKey = "toastty-mobile-collapsed-subspace-groups"
    static let projectCardsPreferenceKey = "toastty-mobile-collapsed-project-cards"

    private(set) var parentIDs: Set<UUID>

    init(storedValue: String) {
        parentIDs = Set(storedValue.split(separator: ",").compactMap { UUID(uuidString: String($0)) })
    }

    var storedValue: String {
        parentIDs.map(\.uuidString).sorted().joined(separator: ",")
    }

    func contains(_ parentID: UUID) -> Bool { parentIDs.contains(parentID) }

    mutating func set(_ parentID: UUID, collapsed: Bool) {
        if collapsed {
            parentIDs.insert(parentID)
        } else {
            parentIDs.remove(parentID)
        }
    }
}

enum ToasttySubspaceGroupPresentation {
    /// The rows a group lists for a ⑂ filter. The filter gives way when it
    /// would hide a subspace that needs approval or has an error, the same
    /// rule that reopens a collapsed group.
    static func rows(
        _ rows: [MobileSubspaceRow],
        spawnedBy conversationID: UUID?
    ) -> (rows: [MobileSubspaceRow], isFiltered: Bool) {
        guard let conversationID else { return (rows, false) }
        let hidesAttention = rows.contains {
            $0.workspace.spawningConversationID != conversationID && needsAttention($0.status)
        }
        guard hidesAttention == false else { return (rows, false) }
        return (rows.filter { $0.workspace.spawningConversationID == conversationID }, true)
    }

    static func needsAttention(_ status: MobileSubspaceStatus) -> Bool {
        status == .needsApproval || status == .error
    }

    static func countLabel(shown: Int, total: Int) -> String {
        shown == total ? "\(total)" : "\(shown)/\(total)"
    }

    static func statusLabel(_ status: MobileSubspaceStatus) -> String {
        switch status {
        case .ready: "ready"
        case .question: "asks a question"
        case .needsApproval: "needs approval"
        case .error: "error"
        case .review: "ready for review"
        case .working: "working"
        case .idle: "idle"
        case .waiting: "waiting outside Toastty"
        case .toShip: "to ship"
        case .done: "done"
        }
    }

    static func doneActionTitle(isDone: Bool) -> String {
        isDone ? "Mark as Not Done" : "Mark as Done"
    }

    /// The session a tap on the row opens instead of the subspace's own
    /// screen. Most subspaces hold one session, so that screen would only
    /// list it. A subspace with more sessions, none, or subspaces of its own
    /// opens its screen.
    static func directConversation(
        for row: MobileSubspaceRow,
        in snapshot: MobileHomeSnapshot
    ) -> MobileConversation? {
        guard row.workspace.conversations.count == 1,
              snapshot.subspaceRows(of: row.id).isEmpty else { return nil }
        return row.workspace.conversations.first
    }
}

/// The Subspaces group under a workspace: a collapsible header with a count
/// and a tally of the rows that want the user, then one row per subspace.
struct ToasttySubspaceGroup: View {
    let parent: MobileWorkspace
    /// Rows the session filter lists, before any ⑂ filter.
    let rows: [MobileSubspaceRow]
    let total: Int
    let controller: HomeScreenController
    @Binding var spawnerFilter: ToasttySpawnerChip?
    let openWorkspace: (UUID) -> Void

    @AppStorage(ToasttyCollapsedSubspaceGroups.preferenceKey) private var storedCollapsedGroups = ""

    /// Emits the header, the filter bar and each row as sibling views, so a
    /// `List` gives every subspace its own row with its own swipe actions.
    var body: some View {
        let listed = ToasttySubspaceGroupPresentation.rows(rows, spawnedBy: activeFilter?.conversationID)
        Group {
            header(shown: listed.rows.count)
                .toasttyListRow()
            if isExpanded {
                if listed.isFiltered, let activeFilter {
                    ToasttySpawnerFilterBar(filter: activeFilter, controller: controller) {
                        spawnerFilter = nil
                    }
                    .toasttyListRow()
                }
                ForEach(listed.rows) { row in
                    ToasttySubspaceRow(
                        row: row,
                        parentTitle: parent.title,
                        controller: controller,
                        openWorkspace: openWorkspace
                    )
                    .toasttyListRow()
                    .toasttySubspaceDoneSwipe(row, controller: controller)
                }
            }
        }
    }

    private var activeFilter: ToasttySpawnerChip? {
        spawnerFilter?.parentWorkspaceID == parent.id ? spawnerFilter : nil
    }

    /// A collapsed group reopens while a subspace needs approval or has an
    /// error, as on the desktop.
    private var isExpanded: Bool {
        ToasttyCollapsedSubspaceGroups(storedValue: storedCollapsedGroups).contains(parent.id) == false
            || rows.contains { ToasttySubspaceGroupPresentation.needsAttention($0.status) }
    }

    private func header(shown: Int) -> some View {
        Button {
            // Toggles the user's choice, which is not always what shows: a
            // group held open for a subspace that needs them folds once
            // nothing does.
            var groups = ToasttyCollapsedSubspaceGroups(storedValue: storedCollapsedGroups)
            groups.set(parent.id, collapsed: groups.contains(parent.id) == false)
            storedCollapsedGroups = groups.storedValue
        } label: {
            HStack(spacing: 6) {
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .imageScale(.small)
                    .frame(width: 12)
                Text("TASK SPACES")
                    .tracking(0.8)
                Text(ToasttySubspaceGroupPresentation.countLabel(shown: shown, total: total))
                Spacer(minLength: 8)
                tally
            }
            .font(.caption2.monospaced())
            .foregroundStyle(ToasttyDesignTokens.mutedText)
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(headerAccessibilityLabel(shown: shown))
        .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
        .accessibilityIdentifier("toastty-subspaces-group-\(parent.id.uuidString)")
    }

    private var tallyCounts: [(status: MobileSubspaceStatus, count: Int)] {
        [MobileSubspaceStatus.ready, .question, .needsApproval, .error, .review].compactMap { status in
            let count = rows.filter { $0.status == status }.count
            return count == 0 ? nil : (status, count)
        }
    }

    private var tally: some View {
        HStack(spacing: 6) {
            ForEach(tallyCounts, id: \.status) { entry in
                HStack(spacing: 3) {
                    Circle()
                        .fill(ToasttySubspaceStatusStyle.color(entry.status, freshness: controller.freshness))
                        .frame(width: 6, height: 6)
                    Text("\(entry.count)")
                }
            }
        }
    }

    private func headerAccessibilityLabel(shown: Int) -> String {
        (["Task Spaces", ToasttySubspaceGroupPresentation.countLabel(shown: shown, total: total)]
            + tallyCounts.map { "\($0.count) \(ToasttySubspaceGroupPresentation.statusLabel($0.status))" })
            .joined(separator: ", ")
    }
}

/// "Only task spaces from <session> ✕": the ⑂ filter that limits a group to
/// one session's task spaces. Tapping it shows them all again.
struct ToasttySpawnerFilterBar: View {
    let filter: ToasttySpawnerChip
    let controller: HomeScreenController
    let clear: () -> Void

    var body: some View {
        let name = controller.listConversation(id: filter.conversationID)
            .map(ToasttySessionRowPresentation.title(for:)) ?? "this session"
        return Button(action: clear) {
            HStack(spacing: 6) {
                Text("Only task spaces from \(name)")
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                Image(systemName: "xmark")
                    .imageScale(.small)
            }
            .font(.caption2)
            .foregroundStyle(ToasttyDesignTokens.secondaryText)
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
            .background(ToasttyDesignTokens.chipSurface, in: ToasttySessionRow.shape)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Only task spaces from \(name)")
        .accessibilityHint("Shows all task spaces")
        .accessibilityIdentifier("toastty-subspaces-filter-clear")
    }
}

enum ToasttySubspaceStatusStyle {
    static func color(_ status: MobileSubspaceStatus, freshness: LiveProjectionFreshness) -> Color {
        guard freshness == .live else { return ToasttyDesignTokens.mutedText }
        return switch status {
        case .ready, .done: ToasttyDesignTokens.color(for: .ready)
        case .question: ToasttyDesignTokens.taskQuestion
        case .needsApproval: ToasttyDesignTokens.color(for: .needsApproval)
        case .error: ToasttyDesignTokens.color(for: .error)
        case .review: ToasttyDesignTokens.taskReview
        case .working: ToasttyDesignTokens.color(for: .working)
        case .idle, .waiting: ToasttyDesignTokens.mutedText
        case .toShip: ToasttyDesignTokens.taskToShip
        }
    }

    static func rowTint(_ status: MobileSubspaceStatus) -> Color {
        switch status {
        case .ready: ToasttyDesignTokens.color(for: .ready).opacity(0.16)
        case .question: ToasttyDesignTokens.taskQuestion.opacity(0.13)
        case .needsApproval: ToasttyDesignTokens.color(for: .needsApproval).opacity(0.13)
        case .error: ToasttyDesignTokens.color(for: .error).opacity(0.13)
        case .review: ToasttyDesignTokens.taskReview.opacity(0.13)
        case .working, .idle, .waiting, .toShip, .done: .clear
        }
    }
}

extension EnvironmentValues {
    /// Whether the row is a parent that the Needs you segment repeats only to
    /// group its child tasks.
    @Entry var toasttyIsGroupingParent = false
}

/// A subspace's status mark. Subspaces use squares where sessions use dots,
/// and the quiet square doubles as the done checkbox, except on a parent
/// repeated only to group its children, which draws a small hollow square.
struct ToasttySubspaceRailMark: View {
    let status: MobileSubspaceStatus
    let freshness: LiveProjectionFreshness
    @Environment(\.toasttyIsGroupingParent) private var isGroupingParent

    private static let boxSize: CGFloat = 15

    var body: some View {
        let color = ToasttySubspaceStatusStyle.color(status, freshness: freshness)
        switch status {
        case .working:
            if freshness == .live {
                ToasttySpinner(size: 10, color: color)
            } else {
                square(color)
            }
        case .needsApproval, .error:
            square(color)
                .background {
                    if status == .needsApproval, freshness == .live {
                        RoundedRectangle(cornerRadius: 4)
                            .fill(color.opacity(0.22))
                            .frame(width: 15, height: 15)
                    }
                }
        case .idle where isGroupingParent:
            RoundedRectangle(cornerRadius: 2)
                .strokeBorder(ToasttyDesignTokens.mutedText, lineWidth: 1.2)
                .frame(width: 8, height: 8)
        case .idle:
            box.strokeBorder(ToasttyDesignTokens.mutedText, lineWidth: 1.4)
                .frame(width: Self.boxSize, height: Self.boxSize)
        case .waiting:
            // A still clock: the task waits on something outside Toastty,
            // possibly for months, so it does not move like work does.
            Image(systemName: "clock")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(ToasttyDesignTokens.mutedText)
                .frame(width: Self.boxSize, height: Self.boxSize)
        case .ready:
            square(color)
        case .question:
            tintedBox(color) {
                Image(systemName: "questionmark")
                    .font(.system(size: 9, weight: .heavy))
                    .foregroundStyle(color)
            }
        case .review:
            // The pull request waits for the user's review.
            tintedBox(color) {
                Circle()
                    .fill(color)
                    .frame(width: 6, height: 6)
            }
        case .toShip:
            tintedBox(color) {
                Image(systemName: "arrow.up")
                    .font(.system(size: 9, weight: .heavy))
                    .foregroundStyle(color)
            }
        case .done:
            box.fill(color.opacity(0.22))
                .overlay { box.strokeBorder(color.opacity(0.55), lineWidth: 1.2) }
                .overlay {
                    Image(systemName: "checkmark")
                        .font(.system(size: 9, weight: .heavy))
                        .foregroundStyle(color)
                }
                .frame(width: Self.boxSize, height: Self.boxSize)
        }
    }

    private var box: RoundedRectangle {
        RoundedRectangle(cornerRadius: 4, style: .continuous)
    }

    /// The task marks: a tinted box with a glyph, as on the Mac.
    private func tintedBox(_ color: Color, @ViewBuilder glyph: () -> some View) -> some View {
        box.fill(color.opacity(0.22))
            .overlay { glyph() }
            .frame(width: Self.boxSize, height: Self.boxSize)
    }

    private func square(_ color: Color) -> some View {
        RoundedRectangle(cornerRadius: 2)
            .fill(color)
            .frame(width: 8, height: 8)
    }
}

/// One subspace under its parent: the status mark, the title with its badge
/// and chip, and the summary of the session that sets the status. Tapping
/// the row opens the subspace, or its session when it holds only one;
/// tapping a quiet row's box marks it done.
struct ToasttySubspaceRow: View {
    let row: MobileSubspaceRow
    let parentTitle: String
    let controller: HomeScreenController
    let openWorkspace: (UUID) -> Void
    /// The project, where rows from several projects share a list.
    var projectTag: String? = nil
    /// Drawn on one line, as the Needs you segment lists rows.
    var compact: ToasttyCompactRow? = nil
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.toasttyIsGroupingParent) private var isGroupingParent

    private static let railWidth: CGFloat = 16

    var body: some View {
        ZStack(alignment: .leading) {
            Button(action: open) {
                label
            }
            .buttonStyle(ToasttySessionRowButtonStyle(tint: ToasttySubspaceStatusStyle.rowTint(row.status)))
            .accessibilityLabel(accessibilityLabel)
            .accessibilityHint(directConversation == nil
                ? "Opens the task space. Touch and hold for details."
                : "Opens its session. Touch and hold for details.")
            .accessibilityIdentifier("toastty-subspace-row-\(row.id.uuidString)")
            if showsDoneToggle, isGroupingParent == false {
                // The box is small; its button covers the row's leading
                // edge so it is an easy target.
                Button(action: toggleDone) {
                    Color.clear
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(ToasttySubspaceGroupPresentation.doneActionTitle(isDone: row.workspace.isDone))
                .accessibilityValue(row.title)
                .accessibilityIdentifier("toastty-subspace-done-\(row.id.uuidString)")
            }
        }
        .contextMenu {
            Button("Open Task Space", systemImage: "arrow.up.right") {
                openWorkspace(row.id)
            }
            if showsDoneToggle {
                Button(
                    ToasttySubspaceGroupPresentation.doneActionTitle(isDone: row.workspace.isDone),
                    systemImage: row.workspace.isDone ? "square" : "checkmark.square",
                    action: toggleDone
                )
            }
            if let task = row.task {
                ToasttyTaskActionMenuItems(task: task, controller: controller)
            }
        } preview: {
            ToasttySubspaceDetailCard(
                row: row,
                parentTitle: parentTitle,
                spawnerTitle: row.workspace.spawningConversationID
                    .flatMap(controller.listConversation(id:))
                    .map(ToasttySessionRowPresentation.title(for:)),
                freshness: controller.freshness
            )
        }
    }

    /// The box is a checkbox only while the row is quiet and the Mac will
    /// take the change; otherwise it is just the row's status mark.
    private var showsDoneToggle: Bool {
        row.showsDoneToggle && controller.canMarkSubspacesDone
    }

    private func toggleDone() {
        controller.setSubspaceDone(row.id, isDone: !row.workspace.isDone)
    }

    private var directConversation: MobileConversation? {
        ToasttySubspaceGroupPresentation.directConversation(for: row, in: controller.listSnapshot)
    }

    /// The context menu's Open Task Space still reaches the subspace's
    /// screen, for its other actions such as starting a session.
    private func open() {
        if let conversation = directConversation, controller.openConversation(id: conversation.id) {
            return
        }
        openWorkspace(row.id)
    }

    private var label: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(" ")
                .font(titleFont)
                .frame(width: Self.railWidth)
                .overlay {
                    ToasttySubspaceRailMark(status: row.status, freshness: controller.freshness)
                }
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                titleLine
                if let compact {
                    if let detail = compact.detail {
                        summaryText(detail)
                    }
                } else if row.summary != nil || projectTag != nil || childProgress != nil {
                    if dynamicTypeSize.isAccessibilitySize {
                        // Large text wraps the summary, so the tags take
                        // their own line.
                        if let summary = row.summary {
                            summaryText(summary)
                        }
                        ToasttyLargeTextTags(progress: childProgress, project: projectTag)
                    } else {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            // As on the Mac, the child progress sits on
                            // the summary line, so the title keeps its
                            // room. The summary shortens before the tags.
                            if let summary = row.summary {
                                summaryText(summary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            } else {
                                Spacer(minLength: 0)
                            }
                            if let childProgress {
                                ToasttyChildProgressChip(progress: childProgress)
                            }
                            if let projectTag {
                                ToasttyProjectTag(title: projectTag)
                            }
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .contentShape(ToasttySessionRow.shape)
    }

    private var childProgress: RemoteTaskChildProgress? {
        row.task?.shownChildProgress
    }


    private func summaryText(_ summary: String) -> some View {
        Text(summary)
            .font(row.status == .working ? .caption.monospaced().italic() : .caption.monospaced())
            .foregroundStyle(row.status == .done
                ? ToasttyDesignTokens.mutedText
                : ToasttyDesignTokens.secondaryText)
            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
            .truncationMode(.tail)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private var titleLine: some View {
        if dynamicTypeSize.isAccessibilitySize {
            // Large text wraps the title. The pill and the chip share the
            // next line when both fit; else the chip takes a line of its
            // own, where it shortens only past the row's width.
            VStack(alignment: .leading, spacing: 3) {
                titleText
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) {
                        badgeView
                        trailingChip(showsChip: true, width: .natural)
                        openMark
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            badgeView
                            openMark
                        }
                        trailingChip(showsChip: true, width: .ownLine)
                    }
                }
            }
        } else if compact != nil {
            // The one tag keeps its room. The status pill gives way before
            // the title shortens, since the mark already shows the state.
            ViewThatFits(in: .horizontal) {
                titleLine(showsBadge: true, showsChip: true)
                titleLine(showsBadge: false, showsChip: true)
            }
        } else {
            // As on the Mac, the title keeps some room: the chip gives way
            // first, and the status pill stays.
            ViewThatFits(in: .horizontal) {
                titleLine(showsBadge: true, showsChip: true, reservedTitleWidth: ToasttyTaskRow.titleReservedWidth)
                titleLine(showsBadge: true, showsChip: false, reservedTitleWidth: ToasttyTaskRow.titleReservedWidth)
            }
        }
    }

    /// The title with its pill right after it, then the chip or tag and the
    /// open mark at the trailing edge. The title takes the room the others
    /// leave and shortens last. `reservedTitleWidth` is what a fit check
    /// counts for the title in place of its full width.
    private func titleLine(showsBadge: Bool, showsChip: Bool, reservedTitleWidth: CGFloat? = nil) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                titleText
                    .frame(idealWidth: reservedTitleWidth, alignment: .leading)
                if showsBadge {
                    badgeView
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            trailingChip(showsChip: showsChip)
            openMark
        }
    }

    private var titleText: some View {
        Text(row.title)
            .font(titleFont)
            .foregroundStyle(row.status == .done
                ? ToasttyDesignTokens.mutedText
                : ToasttyDesignTokens.primaryText)
            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
            .truncationMode(.tail)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private var badgeView: some View {
        if let badge = badge {
            let color = ToasttySubspaceStatusStyle.color(row.status, freshness: controller.freshness)
            Text(badge)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(color)
                .padding(.horizontal, 5)
                .padding(.vertical, 1.5)
                .background(color.opacity(0.2), in: RoundedRectangle(cornerRadius: 4))
                .fixedSize()
        }
    }

    /// A one-line row's tag, else the row's chip. Each takes the width of
    /// its text up to a cap, so a short chip leaves its room to the title.
    @ViewBuilder
    private func trailingChip(showsChip: Bool, width: ToasttyRowTagWidth = .capped) -> some View {
        if let compact {
            if let tag = compact.tag {
                ToasttyCompactRowTag(tag: tag, width: width)
            }
        } else if showsChip, let chip = row.chip {
            ToasttyAnnotationChip(
                annotation: RemoteWorkspaceAnnotation(key: chip.key, text: chip.text, color: chip.color),
                size: .compact
            )
            .toasttyRowTagWidth(width, cap: ToasttyCompactRowTag.chipMaximumWidth)
            .opacity(row.status == .done ? 0.7 : 1)
        }
    }

    private var openMark: some View {
        Image(systemName: "arrow.right")
            .font(.caption2.weight(.semibold))
            .foregroundStyle(ToasttyDesignTokens.mutedText)
            .accessibilityHidden(true)
    }

    /// A one-line row's second line already says what the agent asks.
    private var badge: String? {
        if row.status == .question, compact?.detail != nil { return nil }
        return row.status.pillLabel
    }

    private var titleFont: Font {
        let weight: Font.Weight = switch row.status {
        case .ready, .question, .needsApproval, .error, .review: .bold
        case .working, .idle, .waiting: .medium
        case .toShip, .done: .regular
        }
        let font = Font.subheadline.weight(weight)
        return row.status == .working ? font.italic() : font
    }

    private var accessibilityLabel: String {
        let status = controller.freshness == .live
            ? ToasttySubspaceGroupPresentation.statusLabel(row.status)
            : "last seen \(ToasttySubspaceGroupPresentation.statusLabel(row.status))"
        if let compact {
            return [
                row.title, "task space", status, compact.detail ?? row.summary, compact.tagAccessibilityLabel,
                compact.parentAccessibilityLabel,
            ]
                .compactMap { $0 }
                .filter { $0.isEmpty == false }
                .joined(separator: ", ")
        }
        return ([row.title, "task space", status, row.summary, projectTag]
            + [row.chip.map(ToasttyWorkspaceAnnotationAccessibility.label(for:))]
            + [row.task?.shownChildProgress.map(ToasttyChildProgressChip.label)])
            .compactMap { $0 }
            .filter { $0.isEmpty == false }
            .joined(separator: ", ")
    }
}

/// The long-press card for a subspace, the phone's version of the desktop
/// subspace hover card.
struct ToasttySubspaceDetailCard: View {
    let row: MobileSubspaceRow
    let parentTitle: String
    let spawnerTitle: String?
    let freshness: LiveProjectionFreshness

    private static let listedSessions = 3

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(" ")
                    .font(.headline)
                    .frame(width: 16)
                    .overlay { ToasttySubspaceRailMark(status: row.status, freshness: freshness) }
                Text(row.title)
                    .font(.headline)
                    .foregroundStyle(ToasttyDesignTokens.primaryText)
                    .lineLimit(2)
                Text("task space")
                    .font(.caption2.monospaced())
                    .foregroundStyle(ToasttyDesignTokens.mutedText)
            }
            if !row.workspace.annotations.isEmpty {
                ToasttyChipFlowLayout(spacing: 5, lineSpacing: 5, maximumItemWidth: 200) {
                    ForEach(row.workspace.annotations, id: \.key) { annotation in
                        ToasttyAnnotationChip(
                            annotation: RemoteWorkspaceAnnotation(
                                key: annotation.key, text: annotation.text, color: annotation.color
                            ),
                            size: .compact
                        )
                    }
                }
            }
            divider
            sessions
            divider
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 5) {
                fact("status", ToasttySubspaceGroupPresentation.statusLabel(row.status))
                fact("parent", parentTitle)
                if let path = row.workspace.sortedConversations.lazy.compactMap(\.cwd).first {
                    fact("path", path, lineLimit: 1, truncation: .head)
                }
                if let spawnerTitle {
                    fact("spawner", spawnerTitle)
                }
            }
        }
        .padding(14)
        .frame(width: 320, alignment: .leading)
        .background(ToasttyDesignTokens.elevatedSurface)
    }

    @ViewBuilder
    private var sessions: some View {
        let conversations = row.workspace.sortedConversations
        if conversations.isEmpty {
            Text("No agent sessions")
                .font(.caption)
                .foregroundStyle(ToasttyDesignTokens.mutedText)
        } else {
            VStack(alignment: .leading, spacing: 7) {
                ForEach(conversations.prefix(Self.listedSessions)) { conversation in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(" ")
                            .font(.caption.weight(.semibold))
                            .frame(width: 12)
                            .overlay {
                                ToasttySessionRailMark(bucket: conversation.state.bucket, freshness: freshness)
                            }
                        VStack(alignment: .leading, spacing: 1) {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(ToasttySessionRowPresentation.title(for: conversation))
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(ToasttyDesignTokens.primaryText)
                                    .lineLimit(1)
                                Text(conversation.agent.displayName)
                                    .font(.caption2)
                                    .foregroundStyle(ToasttyDesignTokens.mutedText)
                            }
                            Text(conversation.waiting?.summary.rowText(.compact) ?? conversation.lastActivity)
                                .font(.caption2.monospaced())
                                .foregroundStyle(
                                    conversation.waiting != nil && freshness == .live
                                        ? ToasttyDesignTokens.waitingText
                                        : ToasttyDesignTokens.secondaryText
                                )
                                .lineLimit(1)
                        }
                    }
                }
                if conversations.count > Self.listedSessions {
                    Text("+\(conversations.count - Self.listedSessions) more")
                        .font(.caption2)
                        .foregroundStyle(ToasttyDesignTokens.mutedText)
                }
            }
        }
    }

    private var divider: some View {
        Rectangle()
            .fill(ToasttyDesignTokens.divider)
            .frame(height: 1)
    }

    private func fact(
        _ label: String,
        _ value: String,
        lineLimit: Int? = 3,
        truncation: Text.TruncationMode = .tail
    ) -> some View {
        GridRow {
            Text(label)
                .foregroundStyle(ToasttyDesignTokens.mutedText)
            Text(value)
                .foregroundStyle(ToasttyDesignTokens.primaryText)
                .lineLimit(lineLimit)
                .truncationMode(truncation)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.caption.monospaced())
    }
}

/// The message after a done change, with Undo in place of the desktop's
/// hover preview: a stray tap is easier on glass than a stray click.
struct ToasttySubspaceDoneNoticeModifier: ViewModifier {
    let controller: HomeScreenController
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The notice this screen shows. A notice that is out of date when the
    /// screen comes on is never shown.
    @State private var shownNoticeID: UUID?

    private static let visibleDuration: Duration = .seconds(5)

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .bottom) {
                if let notice = controller.subspaceDoneNotice, notice.id == shownNoticeID {
                    noticeView(notice)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 18)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            // Runs when the notice changes and when this screen comes back
            // on. The notice shows for what is left of its few seconds,
            // counted from when it was made, on whichever screen is up.
            .task(id: controller.subspaceDoneNotice?.id) {
                guard let notice = controller.subspaceDoneNotice else { return }
                let remaining = Self.visibleDuration - .seconds(Date().timeIntervalSince(notice.createdAt))
                guard remaining > .zero else {
                    controller.dismissSubspaceDoneNotice(notice)
                    return
                }
                shownNoticeID = notice.id
                try? await Task.sleep(for: remaining)
                guard Task.isCancelled == false else { return }
                controller.dismissSubspaceDoneNotice(notice)
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: shownNotice)
            .sensoryFeedback(trigger: controller.subspaceDoneNotice) { _, notice in
                switch notice?.kind {
                case .changed?, .flagChanged?, .sessionStarted?, .taskCreated?, .coordinatorMessage?, .sessionClosed?,
                     .taskAction?: .success
                case .failed?: .error
                case nil: nil
                }
            }
    }

    /// The notice on screen, for its animation.
    private var shownNotice: SubspaceDoneNotice? {
        controller.subspaceDoneNotice.flatMap { $0.id == shownNoticeID ? $0 : nil }
    }

    private func noticeView(_ notice: SubspaceDoneNotice) -> some View {
        HStack(spacing: 12) {
            Text(notice.message)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(ToasttyDesignTokens.inkOnAmber)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("toastty-subspace-done-notice")
            if notice.canUndo {
                Button("Undo", action: controller.undoSubspaceDoneNotice)
                    .font(.footnote.weight(.bold))
                    .foregroundStyle(ToasttyDesignTokens.inkOnAmber)
                    .underline()
                    .frame(minWidth: 44, minHeight: 32)
                    .accessibilityIdentifier("toastty-subspace-done-undo")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .background(ToasttyDesignTokens.userBubbleText, in: Capsule())
        .shadow(color: .black.opacity(0.45), radius: 7, y: 3)
    }
}

extension View {
    func toasttySubspaceDoneNotice(_ controller: HomeScreenController) -> some View {
        modifier(ToasttySubspaceDoneNoticeModifier(controller: controller))
    }

    /// A subspace row's leading swipe: Done, or Not Done, while the row is
    /// quiet and the Mac takes the change.
    func toasttySubspaceDoneSwipe(
        _ row: MobileSubspaceRow,
        controller: HomeScreenController,
        isEnabled: Bool = true
    ) -> some View {
        swipeActions(edge: .leading, allowsFullSwipe: true) {
            if isEnabled, row.showsDoneToggle, controller.canMarkSubspacesDone {
                Button {
                    controller.setSubspaceDone(row.id, isDone: !row.workspace.isDone)
                } label: {
                    Label(
                        row.workspace.isDone ? "Not Done" : "Done",
                        systemImage: row.workspace.isDone ? "square" : "checkmark.square"
                    )
                }
                .tint(ToasttyDesignTokens.green)
                .accessibilityIdentifier("toastty-subspace-swipe-done-\(row.id.uuidString)")
            }
        }
    }

    /// A row of the phone's session lists: no separator or system
    /// background, the page's side gutters, and the 560pt column that keeps
    /// rows readable on wide screens.
    func toasttyListRow(vertical: CGFloat = 1) -> some View {
        frame(maxWidth: 560)
            .frame(maxWidth: .infinity)
            .listRowInsets(EdgeInsets(top: vertical, leading: 14, bottom: vertical, trailing: 14))
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
    }
}

/// Which session the Info swipe opened.
struct ToasttySessionInfoSelection: Identifiable, Equatable {
    let id: UUID
}

/// A session's detail card as a sheet, for the Info swipe action. It reads
/// the session from the controller each time, so it follows live changes
/// instead of showing a copy that keeps a finished turn ticking.
struct ToasttySessionInfoSheet: View {
    let conversationID: UUID
    let controller: HomeScreenController

    var body: some View {
        ScrollView {
            if let conversation = controller.conversation(id: conversationID) {
                ToasttySessionDetailCard(conversation: conversation, freshness: controller.freshness)
                    .clipShape(RoundedRectangle(cornerRadius: ToasttyDesignTokens.cardCornerRadius, style: .continuous))
                    .padding(.top, 24)
                    .frame(maxWidth: .infinity)
            } else {
                ContentUnavailableView(
                    "Conversation no longer available",
                    systemImage: "bubble.left.and.exclamationmark.bubble.right",
                    description: Text("It was removed from Toastty on your Mac.")
                )
                .foregroundStyle(ToasttyDesignTokens.secondaryText)
                .padding(.top, 24)
            }
        }
        .background(ToasttyDesignTokens.background)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .accessibilityIdentifier("toastty-session-info-sheet")
    }
}
