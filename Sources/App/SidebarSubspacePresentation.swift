import CoreState
import Foundation

/// Pure presentation logic for the Subspaces group under a workspace card:
/// one list of the workspaces spawned under it, in the window's workspace
/// order, with a ⑂ chip on the session that spawned each one. Status shows
/// in each row's mark and badge; it never moves a row.
@MainActor
enum SidebarSubspacePresentation {
    /// Row status. Agent approval and error states always win; `ready`
    /// covers an unread finished turn. `question`,
    /// `review` and `toShip` come from the task's stage: an agent that waits
    /// for the user's reply, a pull request waiting for the user, and a merge
    /// waiting for a release. `done` is the workspace's
    /// done mark or the task's stage rather than a session state, so finished
    /// tasks leave the group.
    enum RowStatus: Int, Sendable {
        case ready = 0
        case question
        case needsApproval
        case error
        case review
        case working
        case idle
        case toShip
        case done
        /// The task rests in Idle while it waits on something outside
        /// Toastty (`task waiting`): a still clock instead of the quiet box.
        case waiting

        var needsAttention: Bool {
            self == .needsApproval || self == .error
        }

        /// Which status wins when a subspace has several sessions.
        fileprivate var precedence: Int {
            switch self {
            case .needsApproval: return 4
            case .error: return 3
            case .ready: return 2
            case .working: return 1
            case .idle, .question, .review, .toShip, .done, .waiting: return 0
            }
        }
    }

    struct SessionLine: Equatable, Sendable {
        let title: String
        let panelID: UUID
        var agentLabel: String? = nil
        let statusKind: SessionStatusKind
        let isWaiting: Bool
        var showsUnreadSessionAccent = false
        let summary: String?
        var turnStartedAt: Date? = nil
        /// The agent's last status report, without changes caused by reading.
        var statusUpdatedAt: Date? = nil
    }

    /// The task that started a row's task.
    struct ParentTask: Equatable, Sendable {
        let taskID: UUID
        let title: String
    }

    struct Row: Equatable, Identifiable, Sendable {
        let id: UUID
        let title: String
        let status: RowStatus
        /// The task's stage, when the task system is on.
        var stage: TaskStage? = nil
        /// True when the row is a task's space. Its ↖ spawner tag is hidden:
        /// the task list already shows which task started it.
        var isTask = false
        /// The task merged and Toastty holds its task space open for a
        /// while, so the user can look at it: the row stays listed.
        var isCleanupHeld = false
        /// The project the row belongs to, shown where rows from several
        /// projects share a list.
        var projectTag: String? = nil
        /// The task space of the task that started this one, when an agent
        /// split its work. The row draws under that one.
        var linkedParentID: UUID? = nil
        /// Set when the row draws under its parent in this list.
        var isLinkedChild = false
        /// The task that started this one. The hover card's Parent button
        /// opens it.
        var parentTask: ParentTask? = nil
        /// The list shows the row without its parent task, so the row names
        /// that task with a ↖.
        var listsApartFromParent = false
        var parentTaskTitle: String? { listsApartFromParent ? parentTask?.title : nil }
        /// The Needs you segment repeats the row only to group its child
        /// tasks; the row's own place, if any, is in the other bucket.
        var isGroupingParent = false
        /// How many of the tasks this one started have merged, such as
        /// "1/3 merged".
        var childProgressLabel: String? = nil
        /// Drawn on one line, as the Needs you segment lists rows: the
        /// summary is left to the hover card, and one tag shows.
        var isCompact = false
        /// The workspace's done mark, which `status` shows only while its
        /// sessions are quiet.
        var isDone: Bool { doneAt != nil }
        /// When the workspace was marked done, including quiet spaces with no sessions.
        var doneAt: Date? = nil
        /// False for a task with an open pull request or a merge under way;
        /// see `TaskBoardItem.acceptsDoneMark`.
        var acceptsDoneMark = true
        /// The user asked to release the task right after it merges; see
        /// `TaskBoardPresentation.releaseAfterMergeRequestedAt`.
        var releasesAfterMerge = false
        let annotations: [String: WorkspaceAnnotation]
        var primaryAnnotationKey: String? = nil
        /// See `rowSummary(sessions:)`.
        let summary: String?
        let spawningSessionID: String?
        let spawnerName: String?
        /// The spawning session's panel while it is still running, so the
        /// ↖ tag can jump to it.
        var spawnerPanelID: UUID? = nil
        /// The workspace that panel is in: usually the parent, but a session
        /// elsewhere can nest a subspace under it.
        var spawnerWorkspaceID: UUID? = nil
        let sessions: [SessionLine]
        /// Absolute path of where the subspace lives; see
        /// `path(sessionCWDs:workspace:)`.
        var path: String? = nil
        /// The task's menu items when the task space has a task record; see
        /// `TaskBoardPresentation.menuItems`.
        var taskMenu: [[TaskBoardPresentation.MenuItem]]? = nil

        /// Whether the row shows the "waiting" label: none of its working
        /// sessions is actively making progress, or its task rests on a
        /// `task waiting` mark, which also shows the clock. Attention and
        /// unread ready states win.
        var isWaiting: Bool {
            if status == .waiting { return true }
            guard status == .working else { return false }
            let workingSessions = sessions.filter { $0.statusKind == .working }
            return workingSessions.isEmpty == false && workingSessions.allSatisfy(\.isWaiting)
        }

        /// The workspace's `github-pr` annotation, which a one-line row
        /// shows before any other tag.
        var pullRequestAnnotation: (key: String, annotation: WorkspaceAnnotation)? {
            let key = SidebarSubspacePresentation.annotationKeyPullRequest
            return annotations[key].map { (key, $0) }
        }

        /// The one annotation chip the row shows: the workspace's primary annotation,
        /// or its `github-pr` annotation when none is marked primary.
        var rowAnnotation: (key: String, annotation: WorkspaceAnnotation)? {
            for key in [primaryAnnotationKey, SidebarSubspacePresentation.annotationKeyPullRequest] {
                if let key, let annotation = annotations[key] {
                    return (key, annotation)
                }
            }
            return nil
        }
    }

    struct Tally: Equatable, Sendable {
        var ready = 0
        var needsApproval = 0
        var error = 0
        var review = 0
        var question = 0

        var isEmpty: Bool { ready == 0 && needsApproval == 0 && error == 0 && review == 0 && question == 0 }
    }

    /// Tone of the ⑂ chip on a spawning session's row.
    enum ChipTone: Equatable, Sendable {
        case neutral
        case needsApproval
        case error
    }

    struct SpawnerChip: Equatable, Sendable {
        let count: Int
        let tone: ChipTone
        let isFilterActive: Bool
        /// The card whose group the chip filters, when the session nested
        /// its subspaces under another card rather than its own.
        var targetWorkspaceTitle: String? = nil
    }

    nonisolated static let annotationKeyPullRequest = "github-pr"
    static let groupTitle = "Task Spaces"

    /// The done mark replaces a quiet status (idle, or a finished turn not
    /// yet read, such as the one that set the mark). A session that is
    /// working or wants the user still shows, since the user may need to act.
    static func rowStatus(sessionStatus: RowStatus, isDone: Bool) -> RowStatus {
        guard isDone else { return sessionStatus }
        switch sessionStatus {
        case .idle, .ready, .done, .question, .review, .toShip, .waiting: return .done
        case .needsApproval, .error, .working: return sessionStatus
        }
    }

    /// The same, with the task's stage: a working agent or one that wants
    /// the user still shows first, since the user may need to act; a quiet
    /// task space shows where its task stands. `waitsOutside` is the task's
    /// `task waiting` mark: a quiet task space of an Idle task with it
    /// shows the clock. An unread turn still shows first.
    static func rowStatus(sessionStatus: RowStatus, isDone: Bool, stage: TaskStage?, waitsOutside: Bool = false) -> RowStatus {
        switch sessionStatus {
        case .needsApproval, .error, .working:
            return sessionStatus
        case .idle, .ready, .question, .review, .toShip, .done, .waiting:
            break
        }
        switch stage {
        case .needsYou(.awaitingReply)?:
            return .question
        case .needsYou(.startWaitsInTerminal)?:
            // The agent's session shows idle, but it never began.
            return .needsApproval
        case .needsYou(.review)?, .needsYou(.readyForReview)?:
            return .review
        case .toShip?:
            return .toShip
        case .done?, .archived?:
            return .done
        case .starting?:
            // Setup or the move into a worktree is under way, often before
            // any agent in the task space reports.
            return .working
        case .idle? where waitsOutside && sessionStatus == .idle:
            return .waiting
        case .running?, .idle?, .needsYou?:
            // The stage already counts a done mark that means the work is
            // done; one a merge set as the user's acceptance does not make
            // the task done while the merge runs.
            return sessionStatus
        case nil:
            return rowStatus(sessionStatus: sessionStatus, isDone: isDone)
        }
    }

    /// Whether a project's Task Spaces group leaves the row out: its task
    /// is finished and nothing in it is running or waiting for the user.
    /// The Tasks view still lists it. A merged task's task space that
    /// Toastty holds open stays listed until it closes.
    static func isHiddenAsFinished(_ row: Row) -> Bool {
        isHiddenAsFinished(status: row.status, sessionKinds: row.sessions.map(\.statusKind), isCleanupHeld: row.isCleanupHeld)
    }

    /// The same rule for a task space the sidebar does not draw, such as
    /// one that closes with its project.
    static func isHiddenAsFinished(status: RowStatus, sessionKinds: [SessionStatusKind], isCleanupHeld: Bool) -> Bool {
        isCleanupHeld == false && isFinishedAndQuiet(status: status, sessionKinds: sessionKinds)
    }

    /// A merged task whose task space Toastty holds open, with nothing in
    /// it running or waiting for the user. Under its parent task, the
    /// sidebar folds it into one "N/M merged" line.
    static func isHeldFinished(_ row: Row) -> Bool {
        row.isCleanupHeld && isFinishedAndQuiet(status: row.status, sessionKinds: row.sessions.map(\.statusKind))
    }

    private static func isFinishedAndQuiet(status: RowStatus, sessionKinds: [SessionStatusKind]) -> Bool {
        switch status {
        case .done, .toShip:
            // The row's status shows one session; any other agent that is
            // working or waiting keeps the row too.
            return sessionKinds.contains { kind in
                kind == .working || kind == .needsApproval || kind == .error
            } == false
        case .ready, .needsApproval, .error, .question, .review, .working, .idle, .waiting:
            return false
        }
    }

    /// Combines a subspace's live sessions into one status.
    static func rowStatus(
        sessionStatuses: [(kind: SessionStatusKind, showsUnreadSessionAccent: Bool)]
    ) -> RowStatus {
        var status = RowStatus.idle
        for session in sessionStatuses {
            let candidate = rowStatus(kind: session.kind, showsUnreadSessionAccent: session.showsUnreadSessionAccent)
            if candidate.precedence > status.precedence {
                status = candidate
            }
        }
        return status
    }

    /// The row's summary comes from a session in the state that sets the
    /// row's status, so the dot and the text describe the same session.
    /// Among those, the one that reported most recently wins, and the text
    /// follows whichever agent is making progress. Sessions without a
    /// summary are skipped; ties keep panel order.
    static func rowSummary(sessions: [SessionLine]) -> String? {
        sessions
            .filter { $0.summary != nil }
            .max { lhs, rhs in
                let lhsPrecedence = rowStatus(kind: lhs.statusKind, showsUnreadSessionAccent: lhs.showsUnreadSessionAccent).precedence
                let rhsPrecedence = rowStatus(kind: rhs.statusKind, showsUnreadSessionAccent: rhs.showsUnreadSessionAccent).precedence
                if lhsPrecedence != rhsPrecedence {
                    return lhsPrecedence < rhsPrecedence
                }
                return (lhs.statusUpdatedAt ?? .distantPast) < (rhs.statusUpdatedAt ?? .distantPast)
            }?
            .summary
    }

    nonisolated private static func rowStatus(kind: SessionStatusKind, showsUnreadSessionAccent: Bool) -> RowStatus {
        switch kind {
        case .needsApproval: return .needsApproval
        case .error: return .error
        case .ready: return showsUnreadSessionAccent ? .ready : .idle
        case .working: return .working
        case .idle: return .idle
        }
    }

    /// Draws each linked child right under the task that started it, in
    /// the order the children already had. A child whose parent is not in
    /// the list keeps its own place.
    static func groupingLinkedChildren(_ rows: [Row]) -> [Row] {
        groupingLinkedChildren(rows, id: \.id, linkedParentID: \.linkedParentID) { $0.isLinkedChild = true }
    }

    /// The same grouping for any list with parent links. Jump to Next Active
    /// uses it on workspace IDs, so it walks task spaces in the order the
    /// group draws them.
    static func groupingLinkedChildren<Item>(
        _ items: [Item],
        id: (Item) -> UUID,
        linkedParentID: (Item) -> UUID?,
        markChild: (inout Item) -> Void = { _ in }
    ) -> [Item] {
        // One level only: a child's own children draw as top-level rows.
        let itemIDs = Set(items.map(id))
        let topLevelIDs = Set(items.filter { item in
            linkedParentID(item).map { $0 == id(item) || itemIDs.contains($0) == false } ?? true
        }.map(id))
        var childrenByParentID: [UUID: [Item]] = [:]
        for item in items {
            guard topLevelIDs.contains(id(item)) == false,
                  let parentID = linkedParentID(item), topLevelIDs.contains(parentID) else { continue }
            childrenByParentID[parentID, default: []].append(item)
        }
        guard childrenByParentID.isEmpty == false else { return items }
        let childIDs = Set(childrenByParentID.values.flatMap { $0.map(id) })
        var result: [Item] = []
        for item in items where childIDs.contains(id(item)) == false {
            result.append(item)
            for var child in childrenByParentID[id(item)] ?? [] {
                markChild(&child)
                result.append(child)
            }
        }
        return result
    }

    static func filteredRows(_ rows: [Row], spawningSessionID: String?) -> [Row] {
        guard let spawningSessionID else { return rows }
        return rows.filter { $0.spawningSessionID == spawningSessionID }
    }

    static func tally(_ rows: [Row]) -> Tally {
        rows.reduce(into: Tally()) { tally, row in
            switch row.status {
            case .ready: tally.ready += 1
            case .needsApproval: tally.needsApproval += 1
            case .error: tally.error += 1
            case .review: tally.review += 1
            case .question: tally.question += 1
            case .working, .idle, .toShip, .done, .waiting: break
            }
        }
    }

    static func needsAttention(_ rows: [Row]) -> Bool {
        rows.contains { $0.status.needsAttention }
    }

    /// Spawner tags only help when the group mixes more than one spawner
    /// among the rows that can show a tag.
    static func showsSpawnerTags(_ rows: [Row]) -> Bool {
        Set(rows.filter { $0.isTask == false }.map { $0.spawningSessionID ?? "" }).count > 1
    }

    /// A spawner in another workspace has no ⑂ chip in this card, so its rows
    /// carry the tag even when the group has only one spawner. A task's row
    /// has no tag: every task an agent made would name the same session, and
    /// a task that another task started already draws under that task.
    static func showsSpawnerTag(_ row: Row, parentWorkspaceID: UUID, groupShowsSpawnerTags: Bool) -> Bool {
        guard row.isTask == false else { return false }
        return groupShowsSpawnerTags || row.spawnerWorkspaceID.map { $0 != parentWorkspaceID } == true
    }

    static func spawnerTagLabel(_ name: String) -> String {
        SidebarSessionPresentation.parentSessionTagLabel(parentName: name)
    }

    static func spawnerChip(
        sessionID: String,
        rows: [Row],
        activeFilterSessionID: String?,
        targetWorkspaceTitle: String? = nil
    ) -> SpawnerChip? {
        let spawned = rows.filter { $0.spawningSessionID == sessionID }
        guard spawned.isEmpty == false else { return nil }
        let tone: ChipTone = if spawned.contains(where: { $0.status == .error }) {
            .error
        } else if spawned.contains(where: { $0.status == .needsApproval }) {
            .needsApproval
        } else {
            .neutral
        }
        return SpawnerChip(
            count: spawned.count,
            tone: tone,
            isFilterActive: activeFilterSessionID == sessionID,
            targetWorkspaceTitle: targetWorkspaceTitle
        )
    }

    /// Whether a filter should drop because a row it hides now needs the
    /// user, the same rule that expands a collapsed group.
    static func filterHidesAttention(_ rows: [Row], spawningSessionID: String?) -> Bool {
        guard let spawningSessionID else { return false }
        return rows.contains { $0.spawningSessionID != spawningSessionID && $0.status.needsAttention }
    }

    static func headerCountLabel(shownCount: Int, totalCount: Int) -> String {
        shownCount == totalCount ? "\(totalCount)" : "\(shownCount)/\(totalCount)"
    }

    /// Whether the row offers to change its done mark: a task with an open
    /// pull request finishes through Merge, so it offers only to clear one.
    static func canToggleDone(_ row: Row) -> Bool {
        row.isDone || row.acceptsDoneMark
    }

    /// The rail mark toggles the done mark only while it is a box: idle,
    /// done, or a ready turn the user can wave off. A working, approval, or
    /// error mark is about the agent, not the task. A parent that Needs you
    /// repeats only to group its children shows its mark without the box: the
    /// copy is not where the user finishes the parent.
    static func showsDoneToggle(_ row: Row) -> Bool {
        guard row.isGroupingParent == false, canToggleDone(row) else { return false }
        switch row.status {
        case .idle, .ready, .done, .question, .review, .waiting: return true
        case .needsApproval, .error, .working, .toShip: return false
        }
    }

    static func doneToggleActionTitle(isDone: Bool) -> String {
        isDone ? "Mark as not done" : "Mark as done"
    }

    static func spawnerFilterActionTitle(_ chip: SpawnerChip) -> String {
        switch (chip.isFilterActive, chip.targetWorkspaceTitle) {
        case (true, nil): return "Show all task spaces"
        case let (true, title?): return "Show all task spaces in \(title)"
        case (false, nil): return "Show only its task spaces"
        case let (false, title?): return "Show its task spaces in \(title)"
        }
    }

    static func filterBarLabel(spawnerName: String) -> String {
        "Only task spaces from \(spawnerName)"
    }

    static func groupAccessibilityLabel(rowCount: Int, isExpanded: Bool, tally: Tally) -> String {
        var components = ["\(rowCount) \(rowCount == 1 ? "task space" : "task spaces")"]
        components.append(isExpanded ? "expanded" : "collapsed")
        if tally.ready > 0 { components.append("\(tally.ready) ready") }
        if tally.needsApproval > 0 { components.append("\(tally.needsApproval) need approval") }
        if tally.error > 0 { components.append("\(tally.error) with errors") }
        if tally.review > 0 { components.append("\(tally.review) ready for review") }
        if tally.question > 0 { components.append("\(tally.question) waiting for your reply") }
        return components.joined(separator: ", ")
    }

    static func rowAccessibilityLabel(_ row: Row, showsSpawnerTag: Bool) -> String {
        var components = [row.title, "task space"]
        switch row.status {
        case .ready: components.append("ready")
        case .needsApproval: components.append("needs approval")
        case .error: components.append("error")
        case .working: components.append(row.isWaiting ? "waiting" : "working")
        case .review: components.append("ready for review")
        case .question: components.append("waiting for your reply")
        case .toShip: components.append("merged, to ship")
        case .done: components.append("done")
        case .waiting: components.append("waiting outside Toastty")
        case .idle: break
        }
        if row.releasesAfterMerge {
            components.append(TaskBoardPresentation.releaseAfterMergeLabel)
        }
        if let projectTag = row.projectTag {
            components.append("in \(projectTag)")
        }
        if let rowAnnotation = row.rowAnnotation {
            components.append(rowAnnotation.annotation.text)
        }
        if let summary = row.summary {
            components.append(summary)
        }
        if showsSpawnerTag, let spawnerName = row.spawnerName {
            components.append("spawned by \(spawnerName)")
        }
        if let parentTaskTitle = row.parentTaskTitle {
            components.append("started by \(parentTaskTitle)")
        }
        return components.joined(separator: ", ")
    }

    static func spawnerChipAccessibilityLabel(_ chip: SpawnerChip) -> String {
        var label = chip.count == 1 ? "1 task space" : "\(chip.count) task spaces"
        if let targetWorkspaceTitle = chip.targetWorkspaceTitle {
            label += " in \(targetWorkspaceTitle)"
        }
        switch chip.tone {
        case .needsApproval: label += ", one needs approval"
        case .error: label += ", one has an error"
        case .neutral: break
        }
        if chip.isFilterActive {
            label += ", filtering the Task Spaces list"
        }
        return label
    }

    static let hoverTipSessionLimit = 3

    /// The hover card for a subspace row: every annotation, its sessions as
    /// compact rows, and where the subspace lives, since the row itself only
    /// has room for one session's summary and the PR chip.
    static func hoverTipModel(
        _ row: Row,
        annotationColorToken: (String) -> AnnotationColorToken
    ) -> SubspaceHoverTipModel {
        let sessions = row.sessions.enumerated()
            .sorted { lhs, rhs in
                let lhsRank = hoverSessionRank(lhs.element)
                let rhsRank = hoverSessionRank(rhs.element)
                return lhsRank != rhsRank ? lhsRank < rhsRank : lhs.offset < rhs.offset
            }
            .map { _, session in
                SubspaceHoverTipModel.Session(
                    title: session.title,
                    panelID: session.panelID,
                    agentLabel: session.agentLabel,
                    isUnread: session.statusKind == .ready && session.showsUnreadSessionAccent,
                    railState: SidebarSessionPresentation.sessionRailState(
                        for: session.statusKind,
                        showsUnreadSessionAccent: session.showsUnreadSessionAccent
                    ),
                    badgeKind: session.statusKind == .needsApproval || session.statusKind == .error
                        ? session.statusKind
                        : nil,
                    isWaiting: session.isWaiting,
                    turnStartedAt: session.turnStartedAt,
                    summary: session.summary
                )
            }
        return SubspaceHoverTipModel(
            name: row.title,
            stage: hoverTipStage(row),
            sessions: Array(sessions.prefix(hoverTipSessionLimit)),
            hiddenSessionCount: max(0, sessions.count - hoverTipSessionLimit),
            annotations: row.annotations.sorted { $0.key < $1.key }.map { key, annotation in
                SubspaceHoverTipModel.Annotation(
                    key: key,
                    text: annotation.text,
                    colorToken: annotationColorToken(key)
                )
            },
            path: row.path.map(SidebarSessionPresentation.abbreviatedHomePathLabel),
            absolutePath: row.path,
            spawnerName: row.spawnerName,
            rowSummary: row.isCompact ? row.summary : nil,
            parentTaskTitle: row.parentTask?.title
        )
    }

    /// The task space card's child tasks. Open ones list by the sidebar
    /// group their rows list in, most urgent first, and keep `children`'s
    /// order inside a group. Finished ones (To ship or Done) list newest
    /// first. Archived ones are left out. A child in another project names
    /// that project.
    static func hoverTipChildTasks(
        of parent: TaskBoardItem,
        children: [TaskBoardItem]
    ) -> (open: [SubspaceHoverTipModel.ChildTask], finished: [SubspaceHoverTipModel.ChildTask]) {
        func childTask(_ item: TaskBoardItem, stage: SubspaceHoverTipModel.Stage) -> SubspaceHoverTipModel.ChildTask? {
            familyTask(item, stage: stage, relativeTo: parent)
        }
        var open: [(bucket: SidebarBucket, child: SubspaceHoverTipModel.ChildTask)] = []
        var finished: [(date: Date, child: SubspaceHoverTipModel.ChildTask)] = []
        for item in children {
            switch item.stage {
            case .archived:
                continue
            case .toShip:
                if let child = childTask(item, stage: .toShip) { finished.append((SidebarRecentToShip.mergedAt(item), child)) }
            case .done:
                if let child = childTask(item, stage: .done) { finished.append((SidebarRecentToShip.mergedAt(item), child)) }
            case .starting, .needsYou, .running, .idle:
                if let bucket = SidebarBucket.task(item), let child = childTask(item, stage: .bucket(bucket)) {
                    open.append((bucket, child))
                }
            }
        }
        return (
            open.enumerated()
                .sorted { ($0.element.bucket, $0.offset) < ($1.element.bucket, $1.offset) }
                .map(\.element.child),
            finished.enumerated()
                .sorted { $0.element.date != $1.element.date ? $0.element.date > $1.element.date : $0.offset < $1.offset }
                .map(\.element.child)
        )
    }

    /// A related task as a family list shows it. It names its project when
    /// that is not `reference`'s project.
    private static func familyTask(
        _ item: TaskBoardItem,
        stage: SubspaceHoverTipModel.Stage,
        relativeTo reference: TaskBoardItem
    ) -> SubspaceHoverTipModel.ChildTask? {
        guard case .task(let taskID) = item.id else { return nil }
        let otherProject = item.projectWorkspaceID != reference.projectWorkspaceID || item.projectTitle != reference.projectTitle
        return SubspaceHoverTipModel.ChildTask(
            taskID: taskID, item: item, stage: stage, projectTitle: otherProject ? item.projectTitle : nil
        )
    }

    /// The top bar's task family for a task: the task that started it and
    /// the tasks it started, listed as its task space card lists them.
    /// `nil` when it has neither, so the top bar shows no family button.
    /// Children list in the sidebar's order for `workspaceIDs`, the window's
    /// workspaces, before they are grouped.
    static func taskFamily(
        of taskID: UUID,
        items: [TaskBoardItem],
        workspaceIDs: [UUID]
    ) -> TaskFamily? {
        guard let item = items.first(where: { $0.id == .task(taskID) }) else { return nil }
        let parent: SubspaceHoverTipModel.ChildTask? = item.parentTaskID.flatMap { parentTaskID in
            guard parentTaskID != taskID,
                  let parentItem = items.first(where: { $0.id == .task(parentTaskID) }) else { return nil }
            return familyTask(parentItem, stage: familyStage(parentItem), relativeTo: item)
        }
        let children = items.filter { $0.parentTaskID == taskID && $0.id != item.id }
        let progress = TaskBoard.childProgress(of: taskID, items: children)
        let childTasks = progress == nil
            ? (open: [], finished: [])
            : hoverTipChildTasks(of: item, children: SidebarStatusSections.sidebarOrder(children, workspaceIDs: workspaceIDs))
        guard parent != nil || progress != nil else { return nil }
        return TaskFamily(
            parent: parent,
            openChildTasks: childTasks.open,
            finishedChildTasks: childTasks.finished,
            childProgress: progress
        )
    }

    /// A family task's stage chip: its sidebar group while it is open, or
    /// its stage once it has left the groups.
    private static func familyStage(_ item: TaskBoardItem) -> SubspaceHoverTipModel.Stage {
        if let bucket = SidebarBucket.task(item) { return .bucket(bucket) }
        switch item.stage {
        case .toShip: return .toShip
        case .done: return .done
        case .starting, .needsYou, .running, .idle, .archived: return .archived
        }
    }

    /// The card's stage chip: the row's own group, as the group counts
    /// count it, or the task's stage once it has left the groups. A
    /// subspace that is not a task has none.
    static func hoverTipStage(_ row: Row) -> SubspaceHoverTipModel.Stage? {
        guard row.isTask, let stage = row.stage else { return nil }
        switch stage {
        case .toShip: return .toShip
        case .done: return .done
        case .archived: return .archived
        case .starting, .needsYou, .running, .idle: return .bucket(.subspace(row))
        }
    }

    /// Where the subspace lives. Toastty does not record a directory for the
    /// workspace itself, so this is the directory of the first agent that
    /// reports one (the worktree, for agent-spawned subspaces). Another
    /// agent's launch directory is a closer match than a terminal's live cwd,
    /// so the first terminal's directory is only the fallback when no agent
    /// reports a directory.
    static func path(sessionCWDs: [String?], workspace: WorkspaceState) -> String? {
        let sessionPath = sessionCWDs.lazy
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { $0.isEmpty == false }
        return sessionPath ?? firstTerminalDirectory(in: workspace)
    }

    private static func firstTerminalDirectory(in workspace: WorkspaceState) -> String? {
        for tab in workspace.orderedTabs {
            for slot in tab.layoutTree.allSlotInfos {
                if case .terminal(let terminal) = tab.panels[slot.panelID],
                   let directory = terminal.agentLaunchWorkingDirectory {
                    return directory
                }
            }
        }
        return nil
    }

    /// Attention first, then an unread finished turn, then work in progress.
    private static func hoverSessionRank(_ session: SessionLine) -> Int {
        switch session.statusKind {
        case .needsApproval: return 0
        case .error: return 1
        case .ready: return session.showsUnreadSessionAccent ? 2 : 4
        case .working: return 3
        case .idle: return 4
        }
    }
}

/// A task's parent and the tasks it started, as the top bar's task family
/// lists them.
struct TaskFamily: Hashable {
    var parent: SubspaceHoverTipModel.ChildTask?
    /// Open child tasks, most urgent first.
    var openChildTasks: [SubspaceHoverTipModel.ChildTask]
    /// To ship and Done children, newest first.
    var finishedChildTasks: [SubspaceHoverTipModel.ChildTask]
    /// `nil` when the task started no task that is not archived.
    var childProgress: TaskBoard.ChildProgress?
}
