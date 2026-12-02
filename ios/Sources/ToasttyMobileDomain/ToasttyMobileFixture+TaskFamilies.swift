import Foundation
import RemoteProtocol

// MARK: - Task families

/// Parent tasks whose agents ended their turns to wait on other tasks, as in
/// the user's screenshots of 2026-11-17. The Mac lists such a task as
/// Running (`TaskStage`: an agent that waits on another task is still
/// running, read or not), while its task space's unread turn makes the row
/// "ready".
public extension ToasttyMobileFixture {
    static let familiesWorkspaceID = UUID(uuidString: "A4000000-0000-0000-0000-000000000001")!
    /// Waits on a task that is not its child, with an unread turn; its one
    /// child merged.
    static let familiesUnreadSubspaceID = UUID(uuidString: "A4000000-0000-0000-0000-000000000011")!
    /// Waits on its running child, with an unread turn.
    static let familiesUnreadParentSubspaceID = UUID(uuidString: "A4000000-0000-0000-0000-000000000012")!
    static let familiesUnreadChildSubspaceID = UUID(uuidString: "A4000000-0000-0000-0000-000000000013")!
    /// A second child of that parent, whose finished turn is unread.
    static let familiesFinishedChildSubspaceID = UUID(uuidString: "A4000000-0000-0000-0000-000000000016")!
    /// Waits on its running child, with its turn read.
    static let familiesReadParentSubspaceID = UUID(uuidString: "A4000000-0000-0000-0000-000000000014")!
    static let familiesReadChildSubspaceID = UUID(uuidString: "A4000000-0000-0000-0000-000000000015")!

    static let familiesUnreadTaskID = UUID(uuidString: "D4000000-0000-0000-0000-000000000001")!
    static let familiesUnreadParentTaskID = UUID(uuidString: "D4000000-0000-0000-0000-000000000002")!
    static let familiesUnreadChildTaskID = UUID(uuidString: "D4000000-0000-0000-0000-000000000003")!
    static let familiesFinishedChildTaskID = UUID(uuidString: "D4000000-0000-0000-0000-000000000006")!
    static let familiesReadParentTaskID = UUID(uuidString: "D4000000-0000-0000-0000-000000000004")!
    static let familiesReadChildTaskID = UUID(uuidString: "D4000000-0000-0000-0000-000000000005")!

    /// One project with three parents that wait on other tasks: two with
    /// an unread turn (one of them with a running child and a child whose own
    /// turn is unread) and one whose turn was read, with a running child.
    static let familiesTaskHome: MobileHomeSnapshot = {
        let projectID = familiesWorkspaceID
        let now = Date()
        func space(
            _ id: UUID, _ title: String, number: Int, status: RemoteSessionPresentationStatus, last: String
        ) -> MobileWorkspace {
            MobileWorkspace(
                id: id,
                title: title,
                conversations: [
                    conversation(
                        number, workspaceID: id, workspaceTitle: title,
                        cwd: "~/GiantThings/repos/emptyos-\(title)", agent: .claude,
                        title: "", status: status,
                        availability: status == .working
                            ? .unavailable(reason: "working") : .unavailable(reason: "prompt not open"),
                        age: status == .working ? "now" : "2m", last: last
                    ),
                ],
                parentWorkspaceID: projectID
            )
        }
        func task(
            _ id: UUID, _ title: String, status: String, taskSpace: UUID,
            parent: (id: UUID, title: String)? = nil, childProgress: RemoteTaskChildProgress? = nil,
            finished: Bool = false
        ) -> RemoteTaskSummary {
            RemoteTaskSummary(
                id: id, title: title, group: finished ? .needsYou : .running, statusLine: status,
                stageTitle: finished ? "Needs you" : "Running", stageReason: finished ? "the agent finished a turn" : status,
                projectWorkspaceID: projectID, projectTitle: "emptyos", taskSpaceWorkspaceID: taskSpace,
                activityAt: now, parentTaskID: parent?.id, parentTaskTitle: parent?.title,
                childProgress: childProgress
            )
        }
        let unreadParent = (id: familiesUnreadParentTaskID, title: "Website tasks and coordinator")
        let readParent = (id: familiesReadParentTaskID, title: "Merge main into the coordinator branch")
        let board = RemoteTaskBoard(
            tasks: [
                task(
                    familiesUnreadTaskID, "EmptyOS.app step 4 and step 5 owner",
                    status: "Claude · waiting for Move list 2026-11-17-1", taskSpace: familiesUnreadSubspaceID,
                    childProgress: RemoteTaskChildProgress(merged: 1, total: 1)
                ),
                task(
                    unreadParent.id, unreadParent.title, status: "Claude · waiting for Website copy pass",
                    taskSpace: familiesUnreadParentSubspaceID, childProgress: RemoteTaskChildProgress(merged: 0, total: 2)
                ),
                task(
                    familiesUnreadChildTaskID, "Website copy pass", status: "Claude · working",
                    taskSpace: familiesUnreadChildSubspaceID, parent: unreadParent
                ),
                task(
                    familiesFinishedChildTaskID, "Website hero pass", status: "Claude · finished, unread",
                    taskSpace: familiesFinishedChildSubspaceID, parent: unreadParent, finished: true
                ),
                task(
                    readParent.id, readParent.title, status: "Claude · waiting for Step 4 plan: record move list 1",
                    taskSpace: familiesReadParentSubspaceID, childProgress: RemoteTaskChildProgress(merged: 1, total: 2)
                ),
                task(
                    familiesReadChildTaskID, "Step 4 plan: record move list 1", status: "Claude · working",
                    taskSpace: familiesReadChildSubspaceID, parent: readParent
                ),
            ],
            needsYou: [RemoteTaskBoardEntry(taskID: familiesFinishedChildTaskID)],
            running: [
                RemoteTaskBoardEntry(taskID: familiesUnreadTaskID),
                RemoteTaskBoardEntry(taskID: familiesUnreadParentTaskID),
                RemoteTaskBoardEntry(taskID: familiesUnreadChildTaskID, isLinkedChild: true),
                RemoteTaskBoardEntry(taskID: familiesReadParentTaskID),
                RemoteTaskBoardEntry(taskID: familiesReadChildTaskID, isLinkedChild: true),
            ],
            doneCount: 1,
            finishedByProject: [RemoteTaskProjectTally(projectWorkspaceID: projectID, toShipCount: 0, doneCount: 1)]
        )
        let workspaces = [
            MobileWorkspace(id: projectID, title: "emptyos", conversations: []),
            space(
                familiesUnreadSubspaceID, "step-4-owner", number: 60, status: .ready,
                last: "Claude is waiting for your input"
            ),
            space(
                familiesUnreadParentSubspaceID, "website-tasks", number: 61, status: .ready,
                last: "Started Website copy pass; I wait for it"
            ),
            space(
                familiesUnreadChildSubspaceID, "website-copy", number: 62, status: .working,
                last: "Running grep -rn \"hero\" site/"
            ),
            space(
                familiesFinishedChildSubspaceID, "website-hero", number: 65, status: .ready,
                last: "Replaced the hero images; ready for a look"
            ),
            space(
                familiesReadParentSubspaceID, "merge-main", number: 63, status: .idle,
                last: "Waiting for Step 4 plan: record move list 1"
            ),
            space(
                familiesReadChildSubspaceID, "step-4-plan", number: 64, status: .working,
                last: "Running grep -rn \"docs\" docs/plans"
            ),
        ]
        return MobileHomeSnapshot(hostName: home.hostName, workspaces: workspaces, taskBoard: MobileTaskBoard(board))
    }()
}

// MARK: - Task family sheet

/// A three-level family for the task details that a task session's title
/// opens: a top-level parent, a task that is both a child and a parent, a
/// child with no children, and a task with no family.
public extension ToasttyMobileFixture {
    static let familySheetWorkspaceID = UUID(uuidString: "A5000000-0000-0000-0000-000000000001")!
    static let familySheetParentSubspaceID = UUID(uuidString: "A5000000-0000-0000-0000-000000000011")!
    static let familySheetMiddleSubspaceID = UUID(uuidString: "A5000000-0000-0000-0000-000000000012")!
    static let familySheetSiblingSubspaceID = UUID(uuidString: "A5000000-0000-0000-0000-000000000013")!
    static let familySheetQuestionChildSubspaceID = UUID(uuidString: "A5000000-0000-0000-0000-000000000014")!
    static let familySheetRunningChildSubspaceID = UUID(uuidString: "A5000000-0000-0000-0000-000000000015")!
    static let familySheetIdleChildSubspaceID = UUID(uuidString: "A5000000-0000-0000-0000-000000000016")!
    static let familySheetLoneSubspaceID = UUID(uuidString: "A5000000-0000-0000-0000-000000000017")!

    /// The top-level parent: started the middle task and the sibling.
    static let familySheetParentTaskID = UUID(uuidString: "D5000000-0000-0000-0000-000000000001")!
    /// Both a child and a parent, with an open pull request.
    static let familySheetMiddleTaskID = UUID(uuidString: "D5000000-0000-0000-0000-000000000002")!
    /// A child with no children of its own.
    static let familySheetSiblingTaskID = UUID(uuidString: "D5000000-0000-0000-0000-000000000003")!
    static let familySheetQuestionChildTaskID = UUID(uuidString: "D5000000-0000-0000-0000-000000000004")!
    static let familySheetRunningChildTaskID = UUID(uuidString: "D5000000-0000-0000-0000-000000000005")!
    static let familySheetIdleChildTaskID = UUID(uuidString: "D5000000-0000-0000-0000-000000000006")!
    /// Merged and waiting for a release; its task space has closed.
    static let familySheetToShipChildTaskID = UUID(uuidString: "D5000000-0000-0000-0000-000000000007")!
    /// Archived, so no family list shows it.
    static let familySheetArchivedChildTaskID = UUID(uuidString: "D5000000-0000-0000-0000-000000000008")!
    static let familySheetLoneTaskID = UUID(uuidString: "D5000000-0000-0000-0000-000000000009")!

    /// "Coordinator chat on iPhone: …" was started by "Phone parity for
    /// coordinator" and started five tasks: three open ones (listed on the
    /// board out of urgency order, one of them Running with an unread turn),
    /// one To ship, one Done (counted only), and one archived (left out).
    static let familySheetTaskHome: MobileHomeSnapshot = {
        let projectID = familySheetWorkspaceID
        let now = Date()
        func space(
            _ id: UUID, _ title: String, number: Int, session: String, status: RemoteSessionPresentationStatus,
            last: String
        ) -> MobileWorkspace {
            MobileWorkspace(
                id: id,
                title: title,
                conversations: [
                    conversation(
                        number, workspaceID: id, workspaceTitle: title,
                        cwd: "~/GiantThings/repos/toastty-\(title)", agent: .claude,
                        title: session, status: status,
                        availability: status == .working
                            ? .unavailable(reason: "working") : .unavailable(reason: "prompt not open"),
                        age: status == .working ? "now" : "2m", last: last
                    ),
                ],
                parentWorkspaceID: projectID
            )
        }
        let parent = (id: familySheetParentTaskID, title: "Phone parity for coordinator")
        let middle = (id: familySheetMiddleTaskID, title: "Coordinator chat on iPhone: show the chat, its queue and its replies")
        func task(
            _ id: UUID, _ title: String, group: RemoteTaskGroup, mark: RemoteTaskMark? = nil, stage: String,
            status: String, why: String? = nil, taskSpace: UUID? = nil, parent: (id: UUID, title: String)? = nil,
            childProgress: RemoteTaskChildProgress? = nil, pullRequest: Int? = nil,
            actions: [RemoteTaskActionItem] = []
        ) -> RemoteTaskSummary {
            let pullRequest = pullRequest.map {
                RemoteTaskPullRequest(
                    number: $0, url: URL(string: "https://github.com/example/toastty/pull/\($0)")!,
                    state: group == .toShip ? .merged : .open
                )
            }
            return RemoteTaskSummary(
                id: id, title: title, group: group, mark: mark, statusLine: status,
                stageTitle: stage, stageReason: why ?? status,
                projectWorkspaceID: projectID, projectTitle: "toastty", taskSpaceWorkspaceID: taskSpace,
                pullRequest: pullRequest, activityAt: now,
                mergeControl: taskSpace == nil ? nil : pullRequest.map {
                    RemoteTaskMergeControl(kind: .openPullRequest, title: "Open PR #\($0.number)")
                },
                actions: actions,
                parentTaskID: parent?.id, parentTaskTitle: parent?.title,
                childProgress: childProgress
            )
        }
        let board = RemoteTaskBoard(
            tasks: [
                task(
                    parent.id, parent.title, group: .running, stage: "Running",
                    status: "Claude · waiting for Coordinator chat on iPhone", taskSpace: familySheetParentSubspaceID,
                    childProgress: RemoteTaskChildProgress(merged: 0, total: 2)
                ),
                task(
                    middle.id, middle.title, group: .running, stage: "Running",
                    status: "Claude · working", why: "waiting on 3 child tasks",
                    taskSpace: familySheetMiddleSubspaceID, parent: parent,
                    childProgress: RemoteTaskChildProgress(merged: 2, total: 5), pullRequest: 520
                ),
                task(
                    familySheetSiblingTaskID, "Offer cards on iPhone", group: .needsYou, mark: .question,
                    stage: "Needs you", status: "Asks: Should the card keep the Done button?",
                    taskSpace: familySheetSiblingSubspaceID, parent: parent, pullRequest: 512
                ),
                // Listed calmest first, so the sheet's order is its own.
                task(
                    familySheetIdleChildTaskID, "Chat link chips", group: .idle, stage: "Idle",
                    status: "Claude · idle", taskSpace: familySheetIdleChildSubspaceID, parent: middle
                ),
                // Waits on its sibling with an unread turn, so it needs the
                // user although its stage is Running.
                task(
                    familySheetRunningChildTaskID, "Chat scroll position", group: .running, stage: "Running",
                    status: "Claude · waiting for Chat attachments", taskSpace: familySheetRunningChildSubspaceID,
                    parent: middle
                ),
                task(
                    familySheetQuestionChildTaskID, "Chat attachments", group: .needsYou, mark: .question,
                    stage: "Needs you", status: "Asks: Which file types should the picker allow?",
                    taskSpace: familySheetQuestionChildSubspaceID, parent: middle
                ),
                task(
                    familySheetToShipChildTaskID, "Chat history paging", group: .toShip, mark: .toShip,
                    stage: "To ship", status: "Merged PR #517", parent: middle, pullRequest: 517
                ),
                task(
                    familySheetArchivedChildTaskID, "Chat old draft", group: .archived, stage: "Archived",
                    status: "Archived", parent: middle
                ),
                task(
                    familySheetLoneTaskID, "Settings copy pass", group: .running, stage: "Running",
                    status: "Claude · working", taskSpace: familySheetLoneSubspaceID,
                    // As an older Mac sends it: actions, but no Merge control.
                    actions: [markDoneItem, archiveItem]
                ),
            ],
            needsYou: [
                RemoteTaskBoardEntry(taskID: familySheetQuestionChildTaskID),
                RemoteTaskBoardEntry(taskID: familySheetSiblingTaskID),
            ],
            running: [
                RemoteTaskBoardEntry(taskID: parent.id),
                RemoteTaskBoardEntry(taskID: middle.id, isLinkedChild: true),
                RemoteTaskBoardEntry(taskID: familySheetRunningChildTaskID),
                RemoteTaskBoardEntry(taskID: familySheetLoneTaskID),
            ],
            idle: [RemoteTaskBoardEntry(taskID: familySheetIdleChildTaskID)],
            toShip: [RemoteTaskShipLane(
                id: "toastty", projectTitle: "toastty", count: 1,
                recentTaskIDs: [familySheetToShipChildTaskID], taskIDs: [familySheetToShipChildTaskID]
            )],
            doneCount: 1,
            finishedByProject: [RemoteTaskProjectTally(projectWorkspaceID: projectID, toShipCount: 1, doneCount: 1)]
        )
        let workspaces = [
            MobileWorkspace(id: projectID, title: "toastty", conversations: []),
            space(
                familySheetParentSubspaceID, "phone-parity", number: 70, session: "Phone parity for coordinator",
                status: .working,
                last: "Checking on Coordinator chat on iPhone"
            ),
            space(
                familySheetMiddleSubspaceID, "coordinator-chat", number: 71, session: "Coordinator chat on iPhone",
                status: .working,
                last: "I will report when the child tasks finish."
            ),
            space(
                familySheetSiblingSubspaceID, "offer-cards", number: 72, session: "Offer cards on iPhone",
                status: .ready,
                last: "Should the card keep the Done button when the offer expires?"
            ),
            space(
                familySheetQuestionChildSubspaceID, "chat-attachments", number: 73, session: "Chat attachments",
                status: .ready,
                last: "Which file types should the picker allow?"
            ),
            space(
                familySheetRunningChildSubspaceID, "chat-scroll", number: 74, session: "Chat scroll position",
                status: .ready,
                last: "Started Chat attachments; I wait for it"
            ),
            space(
                familySheetIdleChildSubspaceID, "chat-link-chips", number: 75, session: "Chat link chips",
                status: .idle,
                last: "Done for now"
            ),
            space(
                familySheetLoneSubspaceID, "settings-copy", number: 76, session: "Settings copy pass",
                status: .working,
                last: "Running swift build"
            ),
        ]
        return MobileHomeSnapshot(hostName: home.hostName, workspaces: workspaces, taskBoard: MobileTaskBoard(board))
    }()
}
