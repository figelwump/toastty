import Foundation
import RemoteProtocol

/// A task's family as the task details that a task session's title opens
/// list it: the task that started it, and the tasks it started. It follows the Mac top bar's task
/// family (`SidebarSubspacePresentation.taskFamily`) as far as the phone's
/// data allows: open children most urgent first, To ship children after
/// them, archived children left out. The board does not list Done tasks, and
/// the Mac's list of finished tasks does not say which task started them, so
/// Done children are a count.
public struct MobileTaskFamily: Equatable, Sendable {
    /// The task that started this one: as the Mac lists it now, on the board
    /// or among its finished tasks, or only by the title this task carries
    /// when the phone has neither.
    public struct Parent: Equatable, Sendable {
        public let id: UUID
        public let title: String
        public let task: RemoteTaskSummary?
    }

    /// An open child task with the group its own state lists it in, which
    /// can be more urgent than its stage: a Running task whose task space
    /// has an unread turn needs the user.
    public struct OpenChild: Equatable, Sendable, Identifiable {
        public let task: RemoteTaskSummary
        public let bucket: TaskBucket

        public var id: UUID { task.id }
    }

    public var parent: Parent?
    /// Open child tasks, most urgent first; the board's order within a group.
    public var openChildren: [OpenChild] = []
    /// To ship child tasks, newest merge first.
    public var toShipChildren: [RemoteTaskSummary] = []
    /// Merged child tasks that the phone cannot list: Done ones.
    public var unlistedMergedCount = 0
    /// `nil` when the task started no task that is not archived.
    public var childProgress: RemoteTaskChildProgress?

    /// Whether a task has a family to show, without building it: a parent,
    /// or child tasks that are not archived. The task details show the
    /// family sections only then.
    public static func exists(for task: RemoteTaskSummary) -> Bool {
        task.parentTaskID.map { $0 != task.id } == true || (task.childProgress?.total ?? 0) > 0
    }

    /// `nil` when the task has neither a parent nor child tasks that are not
    /// archived. `taskSpaceRow` places an open child by its task space's row,
    /// as the Tasks tab does; `finishedTask` finds a Done or archived parent
    /// among the Mac's finished tasks.
    public static func make(
        of task: RemoteTaskSummary,
        board: MobileTaskBoard?,
        taskSpaceRow: (UUID) -> MobileSubspaceRow? = { _ in nil },
        finishedTask: (UUID) -> RemoteTaskSummary? = { _ in nil }
    ) -> Self? {
        guard exists(for: task) else { return nil }
        var family = Self()
        if let parentID = task.parentTaskID, parentID != task.id {
            let parentTask = board?.task(id: parentID) ?? finishedTask(parentID)
            family.parent = Parent(
                id: parentID,
                title: parentTask?.title ?? task.parentTaskTitle ?? "",
                task: parentTask
            )
        }
        guard let progress = task.childProgress, progress.total > 0 else { return family }
        family.childProgress = progress
        let children = (board?.tasks ?? []).filter { $0.parentTaskID == task.id && $0.id != task.id }
        var open: [(bucket: TaskBucket, offset: Int, task: RemoteTaskSummary)] = []
        var merged: [RemoteTaskSummary] = []
        for (offset, child) in children.enumerated() {
            if let bucket = MobileTaskSections.bucket(child, taskSpaceRow: taskSpaceRow) {
                open.append((bucket, offset, child))
            } else if child.group == .toShip {
                merged.append(child)
            }
        }
        family.openChildren = open.sorted { ($0.bucket, $0.offset) < ($1.bucket, $1.offset) }
            .map { OpenChild(task: $0.task, bucket: $0.bucket) }
        // The lanes list To ship tasks newest merge first; a child missing
        // from them, as from an older Mac that sends only each lane's newest
        // few, keeps the board's order after them.
        let laneOrder = Dictionary(
            (board?.toShipTasks ?? []).enumerated().map { ($1.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        family.toShipChildren = merged.enumerated().sorted {
            (laneOrder[$0.element.id] ?? Int.max, $0.offset) < (laneOrder[$1.element.id] ?? Int.max, $1.offset)
        }.map(\.element)
        family.unlistedMergedCount = max(0, progress.merged - family.toShipChildren.count)
        return family
    }
}
