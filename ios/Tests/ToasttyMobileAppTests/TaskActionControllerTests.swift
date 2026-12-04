import ConversationUI
import RemoteProtocol
import XCTest
@testable import ToasttyMobileApp
@testable import ToasttyMobileDomain

/// Task actions from the phone: one request ID per tap, one retry when the
/// answer is lost, and what the user is told when the Mac does not run it.
@MainActor
final class TaskActionControllerTests: XCTestCase {
    private let mergeItem = RemoteTaskActionItem(action: .merge, title: "Merge PR #36")

    func testTaskActionsNeedALiveMacThatTakesThem() {
        let controller = liveController(supportsTaskActions: false)
        XCTAssertFalse(controller.canActOnTasks)
        controller.update(
            snapshot: ToasttyMobileFixture.taskHome, connectionState: .live, freshness: .live,
            hostSupportsTaskActions: true
        )
        XCTAssertTrue(controller.canActOnTasks)
        controller.update(snapshot: ToasttyMobileFixture.taskHome, connectionState: .offline, freshness: .stale)
        XCTAssertFalse(controller.canActOnTasks)
    }

    func testALostAnswerIsRetriedOnceUnderTheSameRequestID() async throws {
        let controller = liveController()
        let recorder = RequestRecorder(outcomes: [.unconfirmed, .answered(.performed)])
        install(recorder, in: controller)
        let task = try reviewTask(controller)

        let failure = await controller.performTaskAction(mergeItem, on: task)

        XCTAssertNil(failure)
        XCTAssertEqual(recorder.requests.count, 2)
        XCTAssertEqual(Set(recorder.requests.map(\.clientRequestID)).count, 1)
        // The Mac refuses if the pull request is no longer the one shown.
        XCTAssertEqual(recorder.requests.first?.expectedPullRequestNumber, 36)
        XCTAssertEqual(recorder.requests.first?.action, .merge)
        XCTAssertFalse(recorder.requests.contains { $0.closePullRequest })
        XCTAssertEqual(controller.subspaceDoneNotice?.kind, .taskAction)
        XCTAssertFalse(controller.isTaskActionInFlight(task.id))
    }

    func testAnAnswerThatStaysLostSaysTheOutcomeIsUnknown() async throws {
        let controller = liveController()
        // The retry could not even be sent, so the first attempt's unknown
        // outcome stands.
        let recorder = RequestRecorder(outcomes: [.unconfirmed, .notSent])
        install(recorder, in: controller)

        let failure = await controller.performTaskAction(mergeItem, on: try reviewTask(controller))

        XCTAssertEqual(recorder.requests.count, 2)
        XCTAssertTrue(try XCTUnwrap(failure).message.contains("couldn\u{2019}t confirm"))
        XCTAssertNil(controller.subspaceDoneNotice)
    }

    func testAPermissionRefusalOnTheRetryKeepsTheOutcomeUnknown() async throws {
        let controller = liveController()
        // The first attempt may have run before access was turned off, so
        // the phone must not say only that permission is missing.
        let recorder = RequestRecorder(outcomes: [
            .unconfirmed,
            .answered(.rejected(reason: .permissionDenied, message: nil)),
        ])
        install(recorder, in: controller)

        let failure = await controller.performTaskAction(mergeItem, on: try reviewTask(controller))

        XCTAssertEqual(recorder.requests.count, 2)
        XCTAssertTrue(try XCTUnwrap(failure).message.contains("couldn\u{2019}t confirm"))
    }

    func testARequestThatWasNeverSentSaysNothingWasSent() async throws {
        let controller = liveController()
        let recorder = RequestRecorder(outcomes: [.notSent, .notSent])
        install(recorder, in: controller)

        let failure = await controller.performTaskAction(mergeItem, on: try reviewTask(controller))

        XCTAssertTrue(try XCTUnwrap(failure).message.contains("nothing was sent"))
    }

    func testAnAnswerThisAppCannotReadIsNotRepeated() async throws {
        let controller = liveController()
        let recorder = RequestRecorder(outcomes: [.answered(.unrecognized)])
        install(recorder, in: controller)

        let failure = await controller.performTaskAction(mergeItem, on: try reviewTask(controller))

        XCTAssertEqual(recorder.requests.count, 1)
        XCTAssertTrue(try XCTUnwrap(failure).message.contains("Check the task on your Mac"))
    }

    func testRefusalsSayWhatChangedOrWhatToDo() async throws {
        let controller = liveController()
        let recorder = RequestRecorder(outcomes: [
            .answered(.rejected(reason: .permissionDenied, message: nil)),
            .answered(.rejected(reason: .notOffered, message: "Merging…")),
        ])
        install(recorder, in: controller)
        let task = try reviewTask(controller)

        let denied = await controller.performTaskAction(mergeItem, on: task)
        XCTAssertEqual(denied?.title, "Couldn\u{2019}t merge \u{201C}compact-session-rows\u{201D}")
        XCTAssertTrue(try XCTUnwrap(denied).message.contains("Turn on Task actions for this iPhone"))

        let stale = await controller.performTaskAction(mergeItem, on: task)
        XCTAssertEqual(stale?.message, "The task changed on your Mac. It now reads: Merging….")
        // Each tap is its own intent with its own ID; refusals are not retried.
        XCTAssertEqual(recorder.requests.count, 2)
        XCTAssertNotEqual(recorder.requests[0].clientRequestID, recorder.requests[1].clientRequestID)
    }

    func testOnlyAnArchiveAsksToCloseThePullRequest() async throws {
        let controller = liveController()
        let recorder = RequestRecorder(outcomes: [.answered(.performed), .answered(.performed)])
        install(recorder, in: controller)
        let task = try reviewTask(controller)

        _ = await controller.performTaskAction(RemoteTaskActionItem(action: .archive, title: "Archive…"), on: task, closePullRequest: true)
        _ = await controller.performTaskAction(mergeItem, on: task, closePullRequest: true)

        XCTAssertEqual(recorder.requests.map(\.closePullRequest), [true, false])
    }

    func testASecondTapWhileTheFirstIsOnItsWaySendsNothing() async throws {
        let controller = liveController()
        let gate = RequestGate()
        let recorder = RequestRecorder(outcomes: [.answered(.performed)], gate: gate)
        install(recorder, in: controller)
        let task = try reviewTask(controller)

        let first = Task { await controller.performTaskAction(mergeItem, on: task) }
        try await waitUntil { controller.isTaskActionInFlight(task.id) }
        let second = await controller.performTaskAction(mergeItem, on: task)
        XCTAssertNil(second)
        await gate.open()
        _ = await first.value

        XCTAssertEqual(recorder.requests.count, 1)
        XCTAssertFalse(controller.isTaskActionInFlight(task.id))
    }

    // MARK: - The coordinator's review card, from the tap to the record

    /// The card says that it merges from the tap until the Mac's board does,
    /// and only for the task that merges.
    func testAMergeShowsOnItsCardFromTheTapUntilTheBoardShowsIt() async throws {
        let controller = liveController()
        let gate = RequestGate()
        install(RequestRecorder(outcomes: [.answered(.performed)], gate: gate), in: controller)
        let task = try reviewTask(controller)
        XCTAssertEqual(cardMergeStarts(controller), [])

        let merge = Task { await controller.performTaskAction(mergeItem, on: task) }
        try await waitUntil { controller.isTaskActionInFlight(task.id) }
        XCTAssertEqual(cardMergeStarts(controller), [task.id])
        let shown = try XCTUnwrap(cardTasks(controller)[task.id])
        XCTAssertNil(ToasttyMessageCards.mainAction(for: shown), "A second tap sends nothing")

        await gate.open()
        _ = await merge.value
        // The answer came before the board: no flicker back to Merge, also
        // when a snapshot from before the merge arrives late.
        present(ToasttyMobileFixture.taskHome, in: controller)
        XCTAssertEqual(cardMergeStarts(controller), [task.id])

        // The board shows the merge, then that it stopped: Merge is back.
        present(try taskHome(control: RemoteTaskMergeControl(kind: .merging, title: "Merging PR #36…")), in: controller)
        XCTAssertEqual(cardMergeStarts(controller), [])
        XCTAssertEqual(cardTasks(controller)[task.id]?.mergeControl?.kind, .merging)
        present(ToasttyMobileFixture.taskHome, in: controller)
        XCTAssertEqual(cardMergeStarts(controller), [])
    }

    func testAMergeThatDoesNotStartGivesTheCardItsMergeBack() async throws {
        let outcomes: [[ToasttyTaskActionSendOutcome]] = [
            [.answered(.rejected(reason: .notOffered, message: "Checks running"))],
            [.notSent, .notSent],
            [.unconfirmed, .unconfirmed],
            [.answered(.unrecognized)],
        ]
        for outcome in outcomes {
            let controller = liveController()
            install(RequestRecorder(outcomes: outcome), in: controller)
            let failure = await controller.performTaskAction(mergeItem, on: try reviewTask(controller))
            XCTAssertNotNil(failure)
            XCTAssertEqual(cardMergeStarts(controller), [], "\(outcome)")
        }

        // The Mac started the merge, and it stopped before any snapshot
        // showed it.
        let controller = liveController()
        controller.startedMergeLimit = .milliseconds(20)
        install(RequestRecorder(outcomes: [.answered(.performed)]), in: controller)
        _ = await controller.performTaskAction(mergeItem, on: try reviewTask(controller))
        try await waitUntil { self.cardMergeStarts(controller).isEmpty }
    }

    /// The phone asks first: until the user's yes, and after a no, the card
    /// keeps its Merge.
    func testTheQuestionBeforeAMergeChangesNothingOnTheCard() throws {
        let controller = liveController()
        let presentation = ToasttyTaskActionPresentation()
        presentation.request(mergeItem, task: try reviewTask(controller), controller: controller)
        XCTAssertNotNil(presentation.confirmation)
        XCTAssertEqual(cardMergeStarts(controller), [])
        presentation.confirmation = nil
        XCTAssertEqual(cardMergeStarts(controller), [])
    }

    /// A task that the user completes leaves the board before the phone has
    /// read it as finished. Its card keeps the task for that moment, so its
    /// row can say how it ended.
    func testACardKeepsItsTaskWhileThePhoneReadsThatItFinished() throws {
        let controller = liveController()
        let taskID = ToasttyMobileFixture.completeTaskID
        func home(_ revision: String, without removed: UUID? = nil) throws -> MobileHomeSnapshot {
            let home = ToasttyMobileFixture.taskHome
            var board = try XCTUnwrap(home.taskBoard?.source)
            board.finishedTasksRevision = revision
            board.tasks.removeAll { $0.id == removed }
            return MobileHomeSnapshot(hostName: home.hostName, workspaces: home.workspaces, taskBoard: MobileTaskBoard(board))
        }
        controller.finishedTasks = ToasttyFinishedTasks(RemoteFinishedTasks(revision: "one", tasks: []))
        present(try home("one"), in: controller)
        XCTAssertTrue(controller.tasksLeavingBoard.isEmpty)
        present(try home("two", without: taskID), in: controller)
        XCTAssertEqual(cardTasks(controller)[taskID]?.group, .needsYou)
        present(try home("two", without: taskID), in: controller)
        XCTAssertEqual(cardTasks(controller)[taskID]?.group, .needsYou)

        controller.finishedTasks = ToasttyFinishedTasks(RemoteFinishedTasks(revision: "two", tasks: [RemoteFinishedTask(
            id: taskID, title: "Website hero refresh", group: .done, stageTitle: "Done", stageReason: "marked done", statusLine: "Done"
        )]))
        XCTAssertEqual(cardTasks(controller)[taskID]?.group, .done)

        // Another task finishes while the answer for the first is on its way:
        // that answer takes only the first one's place.
        let second = ToasttyMobileFixture.reviewTaskID
        present(try home("three", without: second), in: controller)
        controller.finishedTasks = ToasttyFinishedTasks(RemoteFinishedTasks(revision: "two-again", tasks: []))
        XCTAssertEqual(cardTasks(controller)[second]?.group, .needsYou)
        controller.finishedTasks = ToasttyFinishedTasks(RemoteFinishedTasks(revision: "three", tasks: []))
        XCTAssertNil(cardTasks(controller)[second])
        present(try home("three"), in: controller)

        // A deleted task changes no finished task: its card loses it at once.
        present(try home("three", without: second), in: controller)
        XCTAssertNil(cardTasks(controller)[second])
    }

    private func cardTasks(_ controller: HomeScreenController) -> [UUID: RemoteTaskSummary] {
        ToasttyCoordinatorMessageCardsModifier.tasks(
            board: controller.snapshot.taskBoard, finished: controller.finishedTasks, leaving: controller.tasksLeavingBoard,
            startedMerges: Set(controller.startedMerges.keys)
        )
    }

    private func cardMergeStarts(_ controller: HomeScreenController) -> [UUID] {
        cardTasks(controller).values.filter { $0.mergeControl?.isMergeStarting == true }.map(\.id)
    }

    private func present(_ snapshot: MobileHomeSnapshot, in controller: HomeScreenController) {
        controller.update(snapshot: snapshot, connectionState: .live, freshness: .live)
    }

    private func taskHome(control: RemoteTaskMergeControl) throws -> MobileHomeSnapshot {
        let home = ToasttyMobileFixture.taskHome
        var board = try XCTUnwrap(home.taskBoard?.source)
        let index = try XCTUnwrap(board.tasks.firstIndex { $0.id == ToasttyMobileFixture.reviewTaskID })
        board.tasks[index].mergeControl = control
        return MobileHomeSnapshot(hostName: home.hostName, workspaces: home.workspaces, taskBoard: MobileTaskBoard(board))
    }

    func testMergeMarkDoneAndDeleteAskFirstAndTheRestRunAtOnce() throws {
        let task = try XCTUnwrap(ToasttyMobileFixture.taskHome.taskBoard?.task(id: ToasttyMobileFixture.reviewTaskID))
        let merge = try XCTUnwrap(ToasttyTaskActionConfirmation.make(mergeItem, task: task))
        XCTAssertEqual(merge.title, "Merge PR #36?")
        XCTAssertEqual(merge.confirmTitle, "Merge PR #36")
        XCTAssertFalse(merge.isDestructive)
        XCTAssertNotNil(ToasttyTaskActionConfirmation.make(RemoteTaskActionItem(action: .markDone, title: "Complete Task"), task: task))
        XCTAssertEqual(
            ToasttyTaskActionConfirmation.make(RemoteTaskActionItem(action: .delete, title: "Delete Task"), task: task)?.isDestructive,
            true
        )
        for action in [RemoteTaskAction.cancelMerge, .cleanUp, .keepAsIs, .retry, .archive] {
            XCTAssertNil(ToasttyTaskActionConfirmation.make(RemoteTaskActionItem(action: action, title: "x"), task: task))
        }
    }

    // MARK: - Fixture

    func testTheFixtureMergesAndThenCancelsTheMerge() async throws {
        let controller = HomeScreenController(
            runtimeMode: .fixture, snapshot: ToasttyMobileFixture.taskHome, connectionState: .live
        )
        XCTAssertTrue(controller.canActOnTasks)
        let task = try reviewTask(controller)
        XCTAssertEqual(task.mergeControl?.kind, .merge)

        let merged = await controller.performTaskAction(mergeItem, on: task)
        XCTAssertNil(merged)
        let merging = try reviewTask(controller)
        XCTAssertEqual(merging.mergeControl?.kind, .merging)
        XCTAssertEqual(merging.mergeControl?.title, "Merging PR #36…")

        // The Mac's list changed, so the old Merge item is refused now.
        let again = await controller.performTaskAction(mergeItem, on: merging)
        XCTAssertNotNil(again)

        let cancel = try XCTUnwrap(merging.mergeControl?.menu.first)
        let cancelled = await controller.performTaskAction(cancel, on: merging)
        XCTAssertNil(cancelled)
        XCTAssertEqual(try reviewTask(controller).mergeControl?.kind, .merge)
    }

    func testTheFixtureArchiveCheckBlocksUncommittedChanges() async throws {
        let controller = HomeScreenController(
            runtimeMode: .fixture, snapshot: ToasttyMobileFixture.taskHome, connectionState: .live
        )
        guard case .answered(.ready(let clean)) = await controller.taskArchiveCheck(taskID: ToasttyMobileFixture.reviewTaskID),
              case .answered(.ready(let blocked)) = await controller.taskArchiveCheck(taskID: ToasttyMobileFixture.archiveTaskID) else {
            return XCTFail("Expected archive checks")
        }
        XCTAssertNil(clean.blockedReason)
        XCTAssertEqual(clean.unpushedCommits, 2)
        XCTAssertEqual(clean.pullRequest?.number, 36)
        XCTAssertEqual(blocked.uncommittedFiles, 3)
        XCTAssertNotNil(blocked.blockedReason)

        // Archiving closes the task space.
        let task = try XCTUnwrap(controller.snapshot.taskBoard?.task(id: ToasttyMobileFixture.reviewTaskID))
        let failure = await controller.performTaskAction(RemoteTaskActionItem(action: .archive, title: "Archive…"), on: task)
        XCTAssertNil(failure)
        XCTAssertNil(controller.snapshot.taskBoard?.task(id: ToasttyMobileFixture.reviewTaskID))
        XCTAssertNil(controller.workspace(id: ToasttyMobileFixture.needsApprovalSubspaceID))
    }

    // MARK: - Helpers

    private func liveController(supportsTaskActions: Bool = true) -> HomeScreenController {
        let controller = HomeScreenController(
            runtimeMode: .live(gatewayURL: URL(string: "https://toastty.example")!),
            snapshot: ToasttyMobileFixture.taskHome, connectionState: .live
        )
        controller.taskActionRetryDelay = .zero
        if supportsTaskActions {
            controller.update(
                snapshot: ToasttyMobileFixture.taskHome, connectionState: .live, freshness: .live,
                hostSupportsTaskActions: supportsTaskActions
            )
        }
        return controller
    }

    private func install(_ recorder: RequestRecorder, in controller: HomeScreenController) {
        controller.installTaskActions(
            perform: { request in await recorder.answer(request) },
            archiveCheck: { _ in .unreachable }
        )
    }

    private func reviewTask(_ controller: HomeScreenController) throws -> RemoteTaskSummary {
        try XCTUnwrap(controller.snapshot.taskBoard?.task(id: ToasttyMobileFixture.reviewTaskID))
    }

    private func waitUntil(timeout: Duration = .seconds(2), _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while condition() == false {
            guard ContinuousClock.now < deadline else { return XCTFail("Timed out") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

@MainActor
private final class RequestRecorder {
    private var outcomes: [ToasttyTaskActionSendOutcome]
    private let gate: RequestGate?
    private(set) var requests: [RemoteTaskActionRequest] = []

    init(outcomes: [ToasttyTaskActionSendOutcome], gate: RequestGate? = nil) {
        self.outcomes = outcomes
        self.gate = gate
    }

    func answer(_ request: RemoteTaskActionRequest) async -> ToasttyTaskActionSendOutcome {
        requests.append(request)
        await gate?.wait()
        return outcomes.isEmpty ? .notSent : outcomes.removeFirst()
    }
}

/// Holds a request until the test lets it finish.
private actor RequestGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters.removeAll()
    }
}
