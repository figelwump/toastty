import RemoteProtocol
import XCTest
@testable import ToasttyMobileDomain

/// A task's family in the task details that its session's title opens:
/// which tasks have one, and how the details list the parent and the child
/// tasks.
final class MobileTaskFamilyTests: XCTestCase {
    private typealias Fixture = ToasttyMobileFixture
    private let snapshot = ToasttyMobileFixture.familySheetTaskHome

    private func family(of taskID: UUID, finished: [RemoteTaskSummary] = []) throws -> MobileTaskFamily? {
        let board = try XCTUnwrap(snapshot.taskBoard)
        let task = try XCTUnwrap(board.task(id: taskID))
        return MobileTaskFamily.make(
            of: task,
            board: board,
            taskSpaceRow: snapshot.subspaceRow(id:),
            finishedTask: { id in finished.first { $0.id == id } }
        )
    }

    func testOnlyATaskWithAParentOrUnarchivedChildrenHasAFamily() throws {
        XCTAssertNil(try family(of: Fixture.familySheetLoneTaskID))
        func task(parent: UUID? = nil, children: RemoteTaskChildProgress? = nil) -> RemoteTaskSummary {
            RemoteTaskSummary(
                id: Fixture.familySheetLoneTaskID, title: "Lone", group: .running, statusLine: "", stageTitle: "Running",
                stageReason: "", activityAt: Date(), parentTaskID: parent, childProgress: children
            )
        }
        // The Mac sends progress with no child only when every child is
        // archived; a task named as its own parent has none.
        XCTAssertFalse(MobileTaskFamily.exists(for: task(children: RemoteTaskChildProgress(merged: 0, total: 0))))
        XCTAssertFalse(MobileTaskFamily.exists(for: task(parent: Fixture.familySheetLoneTaskID)))
        XCTAssertNil(MobileTaskFamily.make(of: task(parent: Fixture.familySheetLoneTaskID), board: snapshot.taskBoard))
        XCTAssertTrue(MobileTaskFamily.exists(for: task(parent: Fixture.familySheetParentTaskID)))
        XCTAssertTrue(MobileTaskFamily.exists(for: task(children: RemoteTaskChildProgress(merged: 1, total: 1))))
    }

    /// A task that is both: its parent from the board, its open children
    /// most urgent first by their own state whatever the board's order, its To ship child after
    /// them, its Done child as a count, and its archived child left out.
    func testATaskThatIsBothListsItsParentAndItsChildrenInTheMacsOrder() throws {
        let family = try XCTUnwrap(try family(of: Fixture.familySheetMiddleTaskID))
        XCTAssertEqual(family.parent?.id, Fixture.familySheetParentTaskID)
        XCTAssertEqual(family.parent?.title, "Phone parity for coordinator")
        XCTAssertEqual(family.parent?.task?.stageTitle, "Running")
        // The Running child's unread turn lists it with the question, in
        // the board's order, as the Tasks tab places it.
        XCTAssertEqual(family.openChildren.map(\.task.id), [
            Fixture.familySheetRunningChildTaskID,
            Fixture.familySheetQuestionChildTaskID,
            Fixture.familySheetIdleChildTaskID,
        ])
        XCTAssertEqual(family.openChildren.map(\.bucket), [.needsYou, .needsYou, .idle])
        XCTAssertEqual(family.toShipChildren.map(\.id), [Fixture.familySheetToShipChildTaskID])
        XCTAssertEqual(family.unlistedMergedCount, 1)
        XCTAssertEqual(family.childProgress, RemoteTaskChildProgress(merged: 2, total: 5))
    }

    func testAParentListsOnlyChildrenAndAChildWithoutChildrenOnlyItsParent() throws {
        let parent = try XCTUnwrap(try family(of: Fixture.familySheetParentTaskID))
        XCTAssertNil(parent.parent)
        // The sibling's question first, though the board lists the
        // Running middle task before it.
        XCTAssertEqual(parent.openChildren.map(\.task.id), [Fixture.familySheetSiblingTaskID, Fixture.familySheetMiddleTaskID])
        XCTAssertEqual(parent.openChildren.map(\.bucket), [.needsYou, .running])
        XCTAssertEqual(parent.childProgress, RemoteTaskChildProgress(merged: 0, total: 2))

        let sibling = try XCTUnwrap(try family(of: Fixture.familySheetSiblingTaskID))
        XCTAssertEqual(sibling.parent?.id, Fixture.familySheetParentTaskID)
        XCTAssertNil(sibling.childProgress)
        XCTAssertTrue(sibling.openChildren.isEmpty)
    }

    /// A Done parent leaves the board: the Mac's finished tasks give its
    /// stage, else only the child's copy of its title remains.
    func testAParentOffTheBoardComesFromTheFinishedTasksOrItsTitle() throws {
        let board = try XCTUnwrap(snapshot.taskBoard)
        let parentID = UUID()
        let child = RemoteTaskSummary(
            id: UUID(), title: "Child", group: .running, statusLine: "", stageTitle: "Running", stageReason: "",
            activityAt: Date(), parentTaskID: parentID, parentTaskTitle: "Finished parent"
        )
        let finishedParent = RemoteTaskSummary(
            id: parentID, title: "Finished parent, renamed", group: .done, mark: .done, statusLine: "",
            stageTitle: "Done", stageReason: "", activityAt: .distantPast
        )
        let found = try XCTUnwrap(MobileTaskFamily.make(of: child, board: board, finishedTask: { _ in finishedParent }))
        XCTAssertEqual(found.parent?.title, "Finished parent, renamed")
        XCTAssertEqual(found.parent?.task?.stageTitle, "Done")

        let titleOnly = try XCTUnwrap(MobileTaskFamily.make(of: child, board: board))
        XCTAssertEqual(titleOnly.parent?.title, "Finished parent")
        XCTAssertNil(titleOnly.parent?.task)
    }

    /// To ship children list newest merge first, as the lanes do, not in
    /// the board's order.
    func testToShipChildrenFollowTheLanesNewestMergeFirst() throws {
        let parentID = UUID()
        let older = UUID()
        let newer = UUID()
        func task(_ id: UUID, _ title: String, group: RemoteTaskGroup, parent: UUID? = nil) -> RemoteTaskSummary {
            RemoteTaskSummary(
                id: id, title: title, group: group, statusLine: "", stageTitle: "", stageReason: "",
                activityAt: Date(), parentTaskID: parent,
                childProgress: parent == nil ? RemoteTaskChildProgress(merged: 2, total: 2) : nil
            )
        }
        let parent = task(parentID, "Parent", group: .running)
        let board = MobileTaskBoard(RemoteTaskBoard(
            tasks: [parent, task(older, "Older", group: .toShip, parent: parentID), task(newer, "Newer", group: .toShip, parent: parentID)],
            toShip: [RemoteTaskShipLane(id: "p", projectTitle: "p", count: 2, recentTaskIDs: [newer, older], taskIDs: [newer, older])]
        ))
        let family = try XCTUnwrap(MobileTaskFamily.make(of: parent, board: board))
        XCTAssertEqual(family.toShipChildren.map(\.id), [newer, older])
        XCTAssertEqual(family.unlistedMergedCount, 0)
    }
}
