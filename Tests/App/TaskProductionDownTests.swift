import CoreState
import Foundation
import RemoteProtocol
import Testing
@testable import ToasttyApp

/// `task.production-down` through the app-control executor: who may set and
/// clear the mark, the critical level that `task get` and `task list` report
/// next to the stage, and the ways the mark clears by itself.
@MainActor
struct TaskProductionDownTests {
    typealias Fixture = CoordinatorControllerTests.Fixture

    @MainActor
    private final class Harness {
        let fixture: Fixture
        let executor: AppControlExecutor
        let board: TaskBoardStore
        let coordinatorSessionID: String

        init() async throws {
            fixture = try Fixture()
            executor = TaskAppControlTests().makeExecutor(fixture.tasks, coordinator: fixture.tasks.coordinator)
            board = TaskBoardStore(
                coordinator: fixture.tasks.coordinator,
                store: fixture.store,
                sessionRuntimeStore: fixture.sessions,
                pullRequests: PullRequestStateCache(runner: TaskAppControlTests.OfflineGitHub()),
                refreshInterval: nil,
                releaseCheckInterval: nil
            )
            fixture.tasks.coordinator.board = board
            fixture.sessions.taskCoordinator = fixture.tasks.coordinator
            try await fixture.openAtPrompt()
            coordinatorSessionID = try fixture.session().sessionID
        }

        /// A task whose agent runs in its task space, at its prompt.
        func create(_ title: String) async throws -> (id: UUID, sessionID: String) {
            let task = try await fixture.tasks.coordinator.create(TaskCreateRequest(
                text: title, title: title, workspaceID: fixture.tasks.workspaceID, agent: "codex"
            ))
            await fixture.tasks.waitForSetup(task.id)
            let sessionID = try #require(fixture.tasks.record(task.id)?.operation.agentLaunch?.sessionID)
            for kind in [SessionStatusKind.working, .idle] {
                fixture.sessions.updateStatus(sessionID: sessionID, status: SessionStatus(kind: kind, summary: "\(kind)"), at: Date())
            }
            return (task.id, sessionID)
        }

        /// Sets the mark with `service`, or clears it without.
        @discardableResult
        func mark(_ taskID: UUID?, service: String?, as callerSessionID: String?) throws -> [String: AutomationJSONValue] {
            var args: [String: AutomationJSONValue] = service.map { ["service": .string($0)] } ?? ["clear": .bool(true)]
            if let taskID { args["taskID"] = .string(taskID.uuidString) }
            let outcome = try executor.runAction(
                id: "task.production-down",
                args: args,
                context: AutomationRequestContext(callerSessionID: callerSessionID, commandName: "app_control.run_action")
            )
            return try #require(outcome.result)
        }

        func get(_ taskID: UUID) throws -> [String: AutomationJSONValue] {
            try executor.runQuery(id: "task.get", args: ["taskID": .string(taskID.uuidString)])
        }

        func listed(_ taskID: UUID) throws -> [String: AutomationJSONValue]? {
            guard case .array(let tasks)? = try executor.runQuery(id: "task.list", args: [:])["tasks"] else { return nil }
            for case .object(let object) in tasks where object["taskID"] == .string(taskID.uuidString) {
                return object
            }
            return nil
        }
    }

    private static func time(_ date: Date) -> AutomationJSONValue {
        .string(ISO8601DateFormatter().string(from: date))
    }

    private static func critical(_ service: String, since: Date) -> AutomationJSONValue {
        .object(["reason": .string("productionDown"), "service": .string(service), "since": time(since)])
    }

    private func expectRefused(
        _ message: String,
        sourceLocation: SourceLocation = #_sourceLocation,
        _ body: () throws -> Void
    ) {
        do {
            try body()
            Issue.record("expected a refusal: \(message)", sourceLocation: sourceLocation)
        } catch AutomationSocketError.invalidPayload(let actual) {
            #expect(actual == message, sourceLocation: sourceLocation)
        } catch {
            Issue.record("unexpected error \(error)", sourceLocation: sourceLocation)
        }
    }

    @Test func theTasksOwnAgentAndTheCoordinatorSetAndClearTheMark() async throws {
        let harness = try await Harness()
        let outage = try await harness.create("Update the Computer")
        let other = try await harness.create("Fix the unread dot")
        let stageBefore = try harness.get(outage.id)["stage"]
        #expect(try harness.get(outage.id)["critical"] == .null)
        #expect(try harness.get(outage.id)["productionDown"] == .null)

        // The task's own agent marks its own task, without a task ID.
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        harness.fixture.tasks.clock = start
        let set = try harness.mark(nil, service: "api.example.com", as: outage.sessionID)
        #expect(set["taskID"] == .string(outage.id.uuidString))
        #expect(set["productionDown"] == .object([
            "service": .string("api.example.com"), "since": Self.time(start), "setBy": .string("taskAgent"),
        ]))
        #expect(set["critical"] == Self.critical("api.example.com", since: start))

        // task get and task list report the level next to the stage, which
        // does not change.
        let got = try harness.get(outage.id)
        #expect(got["critical"] == Self.critical("api.example.com", since: start))
        #expect(got["stage"] == stageBefore)
        #expect(try harness.listed(outage.id)?["critical"] == Self.critical("api.example.com", since: start))
        #expect(try harness.listed(other.id)?["critical"] == .null)

        // Setting it again for the same service keeps its time; another
        // service is another outage.
        harness.fixture.tasks.clock = start.addingTimeInterval(600)
        #expect(try harness.mark(nil, service: "api.example.com", as: outage.sessionID)["critical"]
            == Self.critical("api.example.com", since: start))

        // Another task's agent may neither set nor clear it.
        expectRefused("Only the task's own agent or the coordinator can set or clear its production-down mark. Tell the coordinator.") {
            try harness.mark(outage.id, service: "api.example.com", as: other.sessionID)
        }
        expectRefused("Only the task's own agent or the coordinator can set or clear its production-down mark. Tell the coordinator.") {
            try harness.mark(outage.id, service: nil, as: other.sessionID)
        }
        // The user at a terminal may clear it, but not set it.
        expectRefused("Only the task's own agent or the coordinator can mark its production service down.") {
            try harness.mark(other.id, service: "api.example.com", as: nil)
        }
        #expect(harness.fixture.tasks.record(other.id)?.productionDown == nil)

        // The coordinator marks any task, and clears it.
        harness.fixture.tasks.clock = start.addingTimeInterval(1_200)
        let byCoordinator = try harness.mark(other.id, service: "db.example.com", as: harness.coordinatorSessionID)
        #expect(byCoordinator["productionDown"] == .object([
            "service": .string("db.example.com"), "since": Self.time(start.addingTimeInterval(1_200)),
            "setBy": .string("coordinator"),
        ]))
        #expect(try harness.mark(other.id, service: nil, as: harness.coordinatorSessionID)["critical"] == .null)

        // The own agent clears its mark; the user clears one from a terminal.
        #expect(try harness.mark(nil, service: nil, as: outage.sessionID)["critical"] == .null)
        #expect(try harness.get(outage.id)["productionDown"] == .null)
        try harness.mark(nil, service: "api.example.com", as: outage.sessionID)
        #expect(try harness.mark(outage.id, service: nil, as: nil)["critical"] == .null)
        // Clearing a task without the mark is fine.
        #expect(try harness.mark(outage.id, service: nil, as: nil)["critical"] == .null)

        // The mark is on disk at once, and a new launch reads it back.
        try harness.mark(nil, service: "api.example.com", as: outage.sessionID)
        let saved = try #require(harness.fixture.tasks.savedRecord(outage.id)?.productionDown)
        #expect(saved.service == "api.example.com")
        #expect(saved.setBy == .taskAgent)
    }

    @Test func aMarkNeedsOneServiceOrClearAlone() async throws {
        let harness = try await Harness()
        let task = try await harness.create("Update the Computer")
        func run(_ args: [String: AutomationJSONValue]) throws {
            _ = try harness.executor.runAction(
                id: "task.production-down",
                args: args.merging(["taskID": .string(task.id.uuidString)]) { first, _ in first },
                context: AutomationRequestContext(callerSessionID: harness.coordinatorSessionID, commandName: "app_control.run_action")
            )
        }
        let usage = "task.production-down takes service, the service that is down, or clear alone"
        expectRefused(usage) { try run([:]) }
        expectRefused(usage) { try run(["service": .string("api.example.com"), "clear": .bool(true)]) }
        expectRefused("Name the service that is down, such as its address.") { try run(["service": .string("  ")]) }
        expectRefused("The service name is at most 120 characters.") {
            try run(["service": .string(String(repeating: "a", count: 121))])
        }
        // The digest types it into a terminal: no control characters.
        expectRefused("The service name must be plain text, without control characters.") {
            try run(["service": .string("api.example.com\u{1B}[2J")])
        }
        // A line break becomes a space: rows and the digest show one line.
        try run(["service": .string("api.example.com\nsign-in")])
        #expect(harness.fixture.tasks.record(task.id)?.productionDown?.service == "api.example.com sign-in")
        let unknown = UUID()
        expectRefused("No task has ID \(unknown.uuidString).") {
            try harness.mark(unknown, service: "api.example.com", as: harness.coordinatorSessionID)
        }
    }

    @Test func doneOrArchivedClearsTheMarkAndRefusesANewOne() async throws {
        let harness = try await Harness()
        let tasks = harness.fixture.tasks
        let markedDone = try await harness.create("Marked done")
        let archived = try await harness.create("Archived")
        let doneByCheckbox = try await harness.create("Done by its checkbox")
        for task in [markedDone, archived, doneByCheckbox] {
            try harness.mark(task.id, service: "api.example.com", as: harness.coordinatorSessionID)
        }

        try tasks.coordinator.markDone(taskID: markedDone.id)
        #expect(tasks.record(markedDone.id)?.productionDown == nil)
        #expect(try harness.get(markedDone.id)["critical"] == .null)
        expectRefused("Task Marked done is Done.") {
            try harness.mark(markedDone.id, service: "api.example.com", as: harness.coordinatorSessionID)
        }

        try await tasks.coordinator.archive(taskID: archived.id, options: TaskArchiveOptions())
        #expect(tasks.record(archived.id)?.productionDown == nil)
        expectRefused("Task Archived is archived.") {
            try harness.mark(archived.id, service: "api.example.com", as: harness.coordinatorSessionID)
        }

        // The task space's done checkbox makes the task Done without
        // task.mark-done: the level is gone at once, and the next pass of
        // the board clears the mark too.
        let taskSpaceID = try #require(tasks.record(doneByCheckbox.id)?.taskSpaceWorkspaceID)
        _ = harness.fixture.store.send(.setWorkspaceDone(workspaceID: taskSpaceID, doneAt: Date()))
        let item = try #require(harness.board.items().first { $0.taskID == doneByCheckbox.id })
        #expect(item.stage == .done)
        #expect(item.critical == nil)
        tasks.coordinator.recordStateTimes()
        #expect(tasks.record(doneByCheckbox.id)?.productionDown == nil)
        // A task that is Done this way refuses a new mark too.
        expectRefused("Task Done by its checkbox is Done.") {
            try harness.mark(doneByCheckbox.id, service: "api.example.com", as: harness.coordinatorSessionID)
        }
    }

    @Test func theBoardListsCriticalTasksFirstWithTheirStateWords() async throws {
        let harness = try await Harness()
        let asks = try await harness.create("Asks about the rollback")
        let runs = try await harness.create("Runs the recovery")
        let calm = try await harness.create("Calm task")
        let early = Date(timeIntervalSince1970: 1_800_000_000)
        harness.fixture.tasks.clock = early.addingTimeInterval(60)
        try harness.mark(asks.id, service: "api.example.com", as: harness.coordinatorSessionID)
        harness.fixture.tasks.clock = early
        try harness.mark(runs.id, service: "db.example.com", as: harness.coordinatorSessionID)
        try harness.fixture.tasks.coordinator.needsReply(taskID: asks.id, question: "Roll back to 0.10.2?")
        harness.fixture.sessions.updateStatus(
            sessionID: runs.sessionID, status: SessionStatus(kind: .working, summary: "working"), at: Date()
        )

        let items = harness.board.items()
        let critical = TaskBoardPresentation.criticalTasks(items).map { $0.task }
        // The oldest outage first, whatever the stage.
        #expect(critical.map(\.id) == [runs.id, asks.id])
        #expect(critical.map(\.state) == ["recovery running", "asks you"])
        #expect(critical.first?.critical.headline == "Critical · db.example.com down")

        // The stage stays what it is: Needs you while the task asks.
        let asksItem = try #require(items.first { $0.taskID == asks.id })
        #expect(asksItem.stage == .needsYou(.awaitingReply))

        // The Tasks view lists them first, above Needs you, and only there.
        let sections = TasksViewSections.make(items)
        #expect(sections.critical.map(\.item.taskID) == [runs.id, asks.id])
        #expect(sections.all.first?.item.taskID == runs.id)
        #expect(sections.needsYou.contains { $0.item.taskID == asks.id } == false)
        #expect(sections.running.contains { $0.item.taskID == runs.id } == false)
        #expect(sections.all.contains { $0.item.taskID == calm.id })

        // The iPhone gets the level and the same words.
        let remote = RemoteTaskBoardProjection.board(items: items, state: harness.fixture.store.state)
        let remoteAsks = try #require(remote.tasks.first { $0.id == asks.id })
        #expect(remoteAsks.critical == TaskCritical(reason: .productionDown, service: "api.example.com", since: early.addingTimeInterval(60)))
        #expect(remoteAsks.group == .needsYou)
        #expect(remoteAsks.criticalStateText == "asks you")
        #expect(try #require(remote.tasks.first { $0.id == calm.id }).critical == nil)
    }
}
