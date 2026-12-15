import CoreState
import Foundation
import Testing
@testable import ToasttyApp

struct WorkspaceMergeLiveCommandRunnerTests {
    @Test func drainsBothStreamsBeyondThePipeBuffer() async {
        let runner = WorkspaceMergeLiveCommandRunner(
            socketPath: "/unused.sock", cliExecutablePath: nil, pathOverride: "/usr/bin:/bin"
        )
        let result = await runner.run(
            arguments: ["sh", "-c", "head -c 262144 /dev/zero; head -c 262144 /dev/zero >&2"],
            directory: NSTemporaryDirectory(),
            timeout: 5
        )
        #expect(result.exitCode == 0)
        #expect(result.stdout.utf8.count == 262_144)
        #expect(result.stderr.utf8.count == 262_144)
        #expect(result.failure == nil)
    }
}

#if os(Linux)
struct WorkspaceMergeLiveCommandRunnerPipeTests {
    @Test func completedAndFailedCommandsDoNotLeavePipesOpen() async throws {
        let fileManager = FileManager.default
        let directory = fileManager.temporaryDirectory.appending(path: UUID().uuidString)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? fileManager.removeItem(at: directory) }
        let runner = WorkspaceMergeLiveCommandRunner(
            socketPath: "/unused.sock",
            cliExecutablePath: nil,
            pathOverride: "/usr/bin:/bin"
        )

        let before = try Self.openPipes()
        for _ in 0..<12 {
            let result = await runner.run(
                arguments: ["sh", "-c", "printf out; printf err >&2; exit 3"],
                directory: directory.path,
                timeout: 5
            )
            #expect(result == WorkspaceMergeCommandResult(exitCode: 3, stdout: "out", stderr: "err", failure: nil))
        }
        let notStarted = await runner.run(
            arguments: ["true"], directory: directory.appending(path: "missing").path, timeout: 5
        )
        #expect(notStarted.exitCode == nil)
        #expect(notStarted.failure?.hasPrefix("Could not run") == true)
        let timedOut = await runner.run(
            arguments: ["sleep", "0.2"], directory: directory.path, timeout: 0.01
        )
        #expect(timedOut.exitCode == nil)
        #expect(timedOut.failure?.contains("did not finish") == true)

        let leaked = try Self.openPipes().subtracting(before)
        #expect(leaked.isEmpty, "Newly leaked pipe descriptors: \(leaked.count)")
    }

    private static func openPipes() throws -> Set<String> {
        let fileManager = FileManager.default
        return try Set(fileManager.contentsOfDirectory(atPath: "/proc/self/fd").compactMap { descriptor in
            guard let destination = try? fileManager.destinationOfSymbolicLink(atPath: "/proc/self/fd/\(descriptor)"),
                  destination.hasPrefix("pipe:[") else { return nil }
            return "\(descriptor) -> \(destination)"
        })
    }
}
#endif

/// Answers `gh` and the pull request script from scripted results and records
/// each call. `onScript` runs on the main actor before the script's result
/// returns, as the real script closes the workspace through the socket.
private final class FakeMergeRunner: WorkspaceMergeCommandRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var pullRequestStates: [String] = []
    private var calls: [[String]] = []
    /// The script's report for each action: merge, clean-up, or close.
    var scriptResults: [String: WorkspaceMergeCommandResult] = [:]
    /// Reports for a waiting merge's later runs, which pass `--head`, in
    /// order; the last one repeats.
    var waitingMergeResults: [WorkspaceMergeCommandResult] = []
    /// Reports for clean-up runs, in order, before `scriptResults`; the
    /// last one repeats.
    var cleanUpResults: [WorkspaceMergeCommandResult] = []
    var onScript: [String: @MainActor () -> Void] = [:]

    /// Each `gh pr view` call takes the next state; the last one repeats.
    /// `nil` makes the call fail.
    func setPullRequestStates(_ states: [String?]) {
        lock.withLock { pullRequestStates = states.map { $0 ?? "" } }
    }

    var recordedCalls: [[String]] { lock.withLock { calls } }
    /// The script calls, without `python3` and the script path.
    var scriptCalls: [[String]] { recordedCalls.filter { $0.first == "python3" }.map { Array($0.dropFirst(2)) } }
    var checkCalls: [[String]] { recordedCalls.filter { $0.first == "gh" } }

    func run(arguments: [String], directory: String, timeout: TimeInterval) async -> WorkspaceMergeCommandResult {
        lock.withLock { calls.append(arguments) }
        if arguments.first == "gh" {
            let state: String = lock.withLock {
                pullRequestStates.count > 1 ? pullRequestStates.removeFirst() : pullRequestStates.first ?? ""
            }
            guard state.isEmpty == false else {
                return WorkspaceMergeCommandResult(exitCode: 1, stdout: "", stderr: "gh: could not resolve host", failure: nil)
            }
            return WorkspaceMergeCommandResult(exitCode: 0, stdout: #"{"state":"\#(state)"}"#, stderr: "", failure: nil)
        }
        let action = arguments[2]
        if let hook = onScript[action] {
            await MainActor.run { hook() }
        }
        if action == "merge", arguments.contains("--head") {
            let result: WorkspaceMergeCommandResult? = lock.withLock {
                waitingMergeResults.count > 1 ? waitingMergeResults.removeFirst() : waitingMergeResults.first
            }
            if let result {
                return result
            }
        }
        if action == "clean-up" {
            let result: WorkspaceMergeCommandResult? = lock.withLock {
                cleanUpResults.count > 1 ? cleanUpResults.removeFirst() : cleanUpResults.first
            }
            if let result {
                return result
            }
        }
        return scriptResults[action] ?? Self.report(status: "failed", detail: "no scripted result for \(action)")
    }

    static func report(status: String, detail: String, head: String? = nil, base: String? = nil) -> WorkspaceMergeCommandResult {
        var object = ["status": status, "detail": detail]
        object["head"] = head
        object["base"] = base
        let data = try! JSONSerialization.data(withJSONObject: object)
        return WorkspaceMergeCommandResult(exitCode: 0, stdout: String(decoding: data, as: UTF8.self), stderr: "", failure: nil)
    }

    /// The script exits as it does when `gh` cannot reach GitHub.
    static let unreachable = WorkspaceMergeCommandResult(
        exitCode: 1, stdout: "",
        stderr: #"workspace-pull-request: gh repo view failed: Post "https://api.github.com/graphql": net/http: TLS handshake timeout"#,
        failure: nil
    )
}

/// The coordinator's clock, which a test moves forward.
private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date = Date(timeIntervalSince1970: 1_800_000_000)

    var now: Date { lock.withLock { date } }

    func advance(by interval: TimeInterval) {
        lock.withLock { date = date.addingTimeInterval(interval) }
    }
}

@MainActor
private final class MergeFixture {
    static let pullRequest = WorkspacePullRequestLink(annotationURL: "https://github.com/example/toastty/pull/59")!

    let store: AppStore
    let sessionRuntimeStore = SessionRuntimeStore()
    let runner = FakeMergeRunner()
    let clock = TestClock()
    /// The coordinator's waits before a cleanup runs again; none by default.
    var cleanupRetryDelays: [TimeInterval] = []
    let userDefaults: UserDefaults
    let taskWorkspaceID: UUID
    var notifications: [(title: String, body: String)] = []
    /// What the coordinator told the task that owns the workspace.
    var events: [WorkspaceMergeCoordinator.CleanupEvent] = []
    var mergeFailures: [String] {
        events.compactMap { if case .mergeFailed(let reason, _, _, _) = $0 { reason } else { nil } }
    }
    /// The cause, the commit and the target branch of the last merge that stopped.
    var lastMergeFailure: (cause: TaskMergeFailure.Cause, head: String?, base: String?)? {
        events.compactMap { event -> (cause: TaskMergeFailure.Cause, head: String?, base: String?)? in
            if case .mergeFailed(_, let cause, let head, let base) = event {
                return (cause: cause, head: head, base: base)
            }
            return nil
        }.last
    }
    private(set) var coordinator: WorkspaceMergeCoordinator!

    init() throws {
        userDefaults = UserDefaults(suiteName: "WorkspaceMergeCoordinatorTests.\(UUID().uuidString)")!
        store = AppStore(persistTerminalFontPreference: false)
        let selection = try #require(store.state.selectedWorkspaceSelection())
        sessionRuntimeStore.bind(store: store)
        let existingWorkspaceIDs = Set(store.state.workspacesByID.keys)
        store.send(.createWorkspace(windowID: selection.windowID, title: "fix-question-lifetime", activate: false))
        taskWorkspaceID = try #require(Set(store.state.workspacesByID.keys).subtracting(existingWorkspaceIDs).first)
        store.send(.setWorkspaceParent(
            workspaceID: taskWorkspaceID,
            parentWorkspaceID: selection.workspaceID,
            spawningSessionID: nil
        ))
        store.send(.setWorkspaceAnnotation(
            workspaceID: taskWorkspaceID,
            key: "github-pr",
            annotation: try #require(WorkspaceAnnotation.validated(text: "PR #59", url: Self.pullRequest.url))
        ))
        makeCoordinator()
    }

    func makeCoordinator() {
        coordinator = WorkspaceMergeCoordinator(
            store: store,
            sessionRuntimeStore: sessionRuntimeStore,
            runner: runner,
            // Any existing file stands in for the bundled script.
            scriptPath: #filePath,
            userDefaults: userDefaults,
            pollInterval: .milliseconds(10),
            cleanupRetryDelays: cleanupRetryDelays,
            now: { [clock] in clock.now },
            notify: { [unowned self] title, body in notifications.append((title, body)) }
        )
        coordinator.cleanupObserver = { [unowned self] _, event in events.append(event) }
    }

    var request: WorkspaceMergeRequest? {
        sessionRuntimeStore.workspaceMergeRequests[taskWorkspaceID]
    }

    var isDone: Bool {
        store.state.workspacesByID[taskWorkspaceID]?.doneAt != nil
    }

    var savedRequests: Data? {
        userDefaults.data(forKey: "toastty.workspaceMergeRequests")
    }

    @discardableResult
    func merge(thenCleanUp: Bool) -> Task<Void, Never>? {
        answeringMerge(thenCleanUp: thenCleanUp).map { answer in Task { _ = await answer.value } }
    }

    func answeringMerge(
        thenCleanUp: Bool, allowsFailingChecks: Bool = false
    ) -> Task<WorkspaceMergeCoordinator.MergeAnswer, Never>? {
        coordinator.merge(
            workspaceID: taskWorkspaceID,
            pullRequest: Self.pullRequest,
            repoPath: "/work/fix-question",
            thenCleanUp: thenCleanUp,
            allowsFailingChecks: allowsFailingChecks
        )
    }

    static let acceptedHead = "a1b2c3d4e5f6a7b8c9d0a1b2c3d4e5f6a7b8c9d0"

    static func mergeReport(_ status: String, _ detail: String = "") -> WorkspaceMergeCommandResult {
        FakeMergeRunner.report(status: status, detail: detail, head: acceptedHead, base: "feat/integration")
    }

    /// A Merge and Clean whose merge went through, now waiting for `gh` to
    /// report it merged.
    func mergeAndWait(pullRequestStates: [String?]) async {
        runner.setPullRequestStates(pullRequestStates)
        runner.scriptResults["merge"] = Self.mergeReport("merged", "merged PR #59")
        await merge(thenCleanUp: true)?.value
    }

    @discardableResult
    func close() -> Task<Void, Never>? {
        coordinator.closeWithoutMerging(
            workspaceID: taskWorkspaceID,
            pullRequest: Self.pullRequest,
            repoPath: "/work/fix-question"
        )
    }

    func markDone(_ isDone: Bool = true) {
        store.send(.setWorkspaceDone(workspaceID: taskWorkspaceID, doneAt: isDone ? Date() : nil))
    }

    func closeTaskWorkspace() {
        store.send(.closeWorkspace(workspaceID: taskWorkspaceID))
    }

    /// Waits for the coordinator's background checks to reach `condition`.
    func waitUntil(_ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<300 where condition() == false {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(condition())
    }

    func arguments(_ action: String) -> [String] {
        [action, "--pr", "59", "--pr-url", Self.pullRequest.url,
         "--workspace", taskWorkspaceID.uuidString, "--repo", "/work/fix-question"]
    }
}

@MainActor
struct WorkspaceMergeCoordinatorTests {
    @Test
    func mergeAndCleanMarksTheWorkspaceDoneThenCleansUpOnceThePullRequestMerges() async throws {
        let fixture = try MergeFixture()
        fixture.runner.setPullRequestStates(["OPEN", "OPEN", "MERGED"])
        fixture.runner.scriptResults = [
            "merge": MergeFixture.mergeReport("merged", "merged PR #59"),
            "clean-up": FakeMergeRunner.report(
                status: "cleaned",
                detail: "closed fix-question-lifetime; removed worktree; deleted local branch; deleted remote branch"
            ),
        ]
        var observedDuringMerge: (phase: WorkspaceMergeRequest.Phase?, saved: Data?, secondMerge: Task<Void, Never>?)?
        fixture.runner.onScript["merge"] = {
            observedDuringMerge = (fixture.request?.phase, fixture.savedRequests, fixture.merge(thenCleanUp: true))
        }
        fixture.runner.onScript["clean-up"] = { fixture.closeTaskWorkspace() }

        await fixture.merge(thenCleanUp: true)?.value

        // A merge in progress shows on the button, is not saved, and takes no
        // second click.
        #expect(observedDuringMerge?.phase == .merging(thenCleanUp: true))
        #expect(observedDuringMerge?.saved == nil)
        #expect(observedDuringMerge?.secondMerge == nil)
        #expect(fixture.isDone)
        #expect(fixture.runner.scriptCalls.first == fixture.arguments("merge"))

        try await fixture.waitUntil { fixture.request == nil }

        #expect(fixture.runner.checkCalls.count == 3)
        #expect(fixture.runner.checkCalls.first == [
            "gh", "pr", "view", MergeFixture.pullRequest.url, "--json", PullRequestStateCache.viewFields,
        ])
        #expect(fixture.runner.scriptCalls.last == fixture.arguments("clean-up"))
        #expect(fixture.notifications.map(\.title) == ["Cleaned up PR #59"])
        #expect(fixture.notifications.first?.body.hasPrefix("fix-question-lifetime: closed") == true)
        #expect(fixture.mergeFailures.isEmpty)
    }

    @Test
    func mergeOnlyMarksTheWorkspaceDoneAndEnds() async throws {
        let fixture = try MergeFixture()
        fixture.runner.scriptResults["merge"] = MergeFixture.mergeReport("merged", "merged PR #59")

        await fixture.merge(thenCleanUp: false)?.value

        #expect(fixture.isDone)
        #expect(fixture.request == nil)
        try await Task.sleep(for: .milliseconds(30))
        #expect(fixture.runner.checkCalls.isEmpty)
        #expect(fixture.runner.scriptCalls.count == 1)
        #expect(fixture.mergeFailures.isEmpty)
    }

    @Test
    func mergeOnlyWaitsForChecksThenMergesTheAcceptedCommit() async throws {
        let fixture = try MergeFixture()
        fixture.runner.scriptResults["merge"] = MergeFixture.mergeReport("waiting", "waiting for checks: CI gate")
        fixture.runner.waitingMergeResults = [
            MergeFixture.mergeReport("waiting", "waiting for checks: CI gate"),
            MergeFixture.mergeReport("merged", "merged PR #59"),
        ]

        await fixture.merge(thenCleanUp: false)?.value

        // The user accepted this version, so the workspace shows done while
        // Toastty waits, and the wait survives a relaunch.
        #expect(fixture.isDone)
        #expect(fixture.request?.phase == .awaitingChecks(acceptedHead: MergeFixture.acceptedHead, thenCleanUp: false))
        #expect(fixture.savedRequests != nil)
        let saved = try JSONDecoder().decode([String: WorkspaceMergeRequest].self, from: #require(fixture.savedRequests))
        #expect(saved[fixture.taskWorkspaceID.uuidString]?.acceptedBase == "feat/integration")
        try await fixture.waitUntil { fixture.request == nil }

        #expect(fixture.runner.scriptCalls.count == 3)
        #expect(fixture.runner.scriptCalls.last == fixture.arguments("merge") + ["--head", MergeFixture.acceptedHead, "--base", "feat/integration"])
        #expect(fixture.isDone)
        #expect(fixture.notifications.map(\.title) == ["Merged PR #59"])
        #expect(fixture.runner.checkCalls.isEmpty)
    }

    /// Merge Without Checks lets failing checks that GitHub does not require
    /// through: every merge run passes the flag, also the runs while the
    /// merge waits, after a relaunch too; the cleanup does not.
    @Test
    func mergeWithoutChecksPassesTheOverrideToEveryMergeRun() async throws {
        let fixture = try MergeFixture()
        fixture.runner.setPullRequestStates(["MERGED"])
        fixture.runner.scriptResults = [
            "merge": MergeFixture.mergeReport("waiting", "waiting for checks: slow"),
            "clean-up": FakeMergeRunner.report(status: "cleaned", detail: "closed fix-question-lifetime"),
        ]
        fixture.runner.waitingMergeResults = [MergeFixture.mergeReport("merged", "merged PR #59")]
        fixture.runner.onScript["clean-up"] = { fixture.closeTaskWorkspace() }

        _ = await fixture.answeringMerge(thenCleanUp: true, allowsFailingChecks: true)?.value
        let saved = try JSONDecoder().decode([String: WorkspaceMergeRequest].self, from: #require(fixture.savedRequests))
        #expect(saved[fixture.taskWorkspaceID.uuidString]?.allowsFailingChecks == true)
        try await fixture.waitUntil { fixture.request == nil }

        let merges = fixture.runner.scriptCalls.filter { $0.first == "merge" }
        #expect(merges == [
            fixture.arguments("merge") + ["--allow-failing-checks"],
            fixture.arguments("merge") + ["--allow-failing-checks", "--head", MergeFixture.acceptedHead, "--base", "feat/integration"],
        ])
        #expect(fixture.runner.scriptCalls.last == fixture.arguments("clean-up"))
        #expect(fixture.mergeFailures.isEmpty)
    }

    @Test
    func mergeAndCleanWaitsForChecksThenCleansUpAfterTheMerge() async throws {
        let fixture = try MergeFixture()
        fixture.runner.setPullRequestStates(["MERGED"])
        fixture.runner.scriptResults = [
            "merge": MergeFixture.mergeReport("waiting", "waiting for checks: CI gate"),
            "clean-up": FakeMergeRunner.report(status: "cleaned", detail: "closed fix-question-lifetime; removed worktree"),
        ]
        fixture.runner.waitingMergeResults = [MergeFixture.mergeReport("merged", "merged PR #59")]
        fixture.runner.onScript["clean-up"] = { fixture.closeTaskWorkspace() }

        await fixture.merge(thenCleanUp: true)?.value
        #expect(fixture.request?.phase == .awaitingChecks(acceptedHead: MergeFixture.acceptedHead, thenCleanUp: true))
        try await fixture.waitUntil { fixture.request == nil }

        #expect(fixture.runner.scriptCalls.map(\.first) == ["merge", "merge", "clean-up"])
        #expect(fixture.notifications.map(\.title) == ["Cleaned up PR #59"])
    }

    @Test
    func aWaitingMergeThatCanNoLongerHappenClearsTheDoneMarkAndSaysWhy() async throws {
        let fixture = try MergeFixture()
        fixture.runner.scriptResults["merge"] = MergeFixture.mergeReport("waiting", "waiting for checks: CI gate")
        fixture.runner.waitingMergeResults = [MergeFixture.mergeReport(
            "refused",
            "new commits were pushed after the merge was accepted: the PR head is now 0badc0de, not a1b2c3d4"
        )]

        await fixture.merge(thenCleanUp: true)?.value
        try await fixture.waitUntil { fixture.request == nil }

        #expect(fixture.isDone == false)
        #expect(fixture.notifications.map(\.title) == ["PR #59 was not merged"])
        #expect(fixture.notifications.first?.body.hasPrefix("new commits were pushed") == true)
        #expect(fixture.mergeFailures.count == 1)
        #expect(fixture.mergeFailures.first?.hasPrefix("new commits were pushed") == true)
        #expect(fixture.savedRequests == nil)
    }

    @Test
    func aWaitingMergeGivesUpAfterRepeatedFailures() async throws {
        let fixture = try MergeFixture()
        fixture.runner.scriptResults["merge"] = MergeFixture.mergeReport("waiting", "waiting for checks: CI gate")
        fixture.runner.waitingMergeResults = [FakeMergeRunner.report(status: "failed", detail: "gh: could not resolve host")]

        await fixture.merge(thenCleanUp: false)?.value
        try await fixture.waitUntil { fixture.request == nil }

        #expect(fixture.runner.scriptCalls.count == 1 + WorkspaceMergeCoordinator.maximumPollFailures)
        #expect(fixture.isDone == false)
        #expect(fixture.notifications.first?.body == "gh: could not resolve host")
    }

    /// GitHub can fail the merge call itself, for example with "Server
    /// Error", when every check has passed. The merge is accepted, so it
    /// runs again at the same commit and target instead of stopping.
    @Test
    func aMergeThatGitHubFailsRunsAgainAtTheAcceptedCommit() async throws {
        let fixture = try MergeFixture()
        fixture.runner.scriptResults["merge"] = MergeFixture.mergeReport("failed", "GitHub did not merge PR #59: Server Error")
        fixture.runner.waitingMergeResults = [MergeFixture.mergeReport("merged", "merged PR #59")]

        await fixture.merge(thenCleanUp: false)?.value

        #expect(fixture.isDone)
        #expect(fixture.request?.phase == .awaitingChecks(acceptedHead: MergeFixture.acceptedHead, thenCleanUp: false))
        #expect(fixture.notifications.isEmpty)
        try await fixture.waitUntil { fixture.request == nil }

        #expect(fixture.runner.scriptCalls.count == 2)
        #expect(fixture.runner.scriptCalls.last == fixture.arguments("merge") + ["--head", MergeFixture.acceptedHead, "--base", "feat/integration"])
        #expect(fixture.notifications.map(\.title) == ["Merged PR #59"])
        #expect(fixture.mergeFailures.isEmpty)
    }

    @Test
    func aMergeThatGitHubKeepsFailingStopsAsAnErrorWithItsCommit() async throws {
        let fixture = try MergeFixture()
        let failure = MergeFixture.mergeReport("failed", "GitHub did not merge PR #59: Server Error")
        fixture.runner.scriptResults["merge"] = failure
        fixture.runner.waitingMergeResults = [failure]

        await fixture.merge(thenCleanUp: true)?.value
        try await fixture.waitUntil { fixture.request == nil }

        // The first run counts toward the limit.
        #expect(fixture.runner.scriptCalls.count == WorkspaceMergeCoordinator.maximumPollFailures)
        #expect(fixture.isDone == false)
        #expect(fixture.notifications.map(\.title) == ["PR #59 was not merged"])
        #expect(fixture.mergeFailures == ["GitHub did not merge PR #59: Server Error"])
        #expect(fixture.lastMergeFailure?.cause == .error)
        #expect(fixture.lastMergeFailure?.head == MergeFixture.acceptedHead)
        #expect(fixture.lastMergeFailure?.base == "feat/integration")
        #expect(fixture.savedRequests == nil)
    }

    /// Clearing the done mark by hand while the failed runs repeat ends the
    /// user's acceptance. The merge then stops for that reason: recorded as
    /// an error, it would read as a merge to ask for again.
    @Test
    func clearingTheDoneMarkWhileAFailedMergeRunsAgainStopsItAsAnEndedAcceptance() async throws {
        let fixture = try MergeFixture()
        let failure = MergeFixture.mergeReport("failed", "GitHub did not merge PR #59: Server Error")
        fixture.runner.scriptResults["merge"] = failure
        fixture.runner.waitingMergeResults = [failure]
        // The done mark clears during a run, so that run's report decides.
        fixture.runner.onScript["merge"] = { if fixture.isDone { fixture.markDone(false) } }

        await fixture.merge(thenCleanUp: true)?.value
        try await fixture.waitUntil { fixture.request == nil }

        #expect(fixture.runner.scriptCalls.count == WorkspaceMergeCoordinator.maximumPollFailures)
        #expect(fixture.mergeFailures.count == 1)
        #expect(fixture.mergeFailures.first?.hasPrefix("The workspace's done mark was cleared") == true)
        #expect(fixture.lastMergeFailure?.cause == .acceptanceEnded)
    }

    @Test
    func aWaitingReportWithoutATargetDoesNotMarkTheWorkspaceDone() async throws {
        let fixture = try MergeFixture()
        fixture.runner.scriptResults["merge"] = FakeMergeRunner.report(
            status: "waiting", detail: "waiting for checks", head: MergeFixture.acceptedHead
        )
        await fixture.merge(thenCleanUp: false)?.value
        #expect(fixture.request == nil)
        #expect(fixture.isDone == false)
        #expect(fixture.notifications.map(\.title) == ["Unable to Merge PR #59"])
        #expect(fixture.mergeFailures.first?.contains("did not report its target branch") == true)
    }

    @Test
    func aSavedWaitingMergeWithoutATargetRequiresAcceptanceAgain() async throws {
        let fixture = try MergeFixture()
        fixture.markDone(true)
        let legacy = WorkspaceMergeRequest(
            pullRequest: MergeFixture.pullRequest, repoPath: "/work/fix-question",
            phase: .awaitingChecks(acceptedHead: MergeFixture.acceptedHead, thenCleanUp: false)
        )
        let data = try JSONEncoder().encode([fixture.taskWorkspaceID.uuidString: legacy])
        fixture.userDefaults.set(data, forKey: "toastty.workspaceMergeRequests")
        fixture.makeCoordinator()
        try await fixture.waitUntil { fixture.request == nil }
        #expect(fixture.runner.scriptCalls.isEmpty)
        #expect(fixture.isDone == false)
        #expect(fixture.notifications.first?.body.contains("no accepted target branch") == true)
    }

    @Test
    func clearingTheDoneMarkCancelsAWaitingMergeAndSaysWhy() async throws {
        let fixture = try MergeFixture()
        fixture.runner.scriptResults["merge"] = MergeFixture.mergeReport("waiting", "waiting for checks: CI gate")
        fixture.runner.waitingMergeResults = [MergeFixture.mergeReport("waiting", "waiting for checks: CI gate")]
        await fixture.merge(thenCleanUp: false)?.value
        try await fixture.waitUntil { fixture.runner.scriptCalls.count >= 2 }

        fixture.markDone(false)

        // A script run that started before the clear reports back first.
        try await fixture.waitUntil { fixture.request == nil }
        let calls = fixture.runner.scriptCalls.count
        try await Task.sleep(for: .milliseconds(50))
        #expect(fixture.runner.scriptCalls.count == calls)
        #expect(fixture.notifications.map(\.title) == ["PR #59 was not merged"])
        #expect(fixture.mergeFailures.count == 1)
        #expect(fixture.mergeFailures.first?.contains("done mark was cleared") == true)
        #expect(fixture.events.contains { if case .dropped = $0 { true } else { false } } == false)
    }

    /// The script run may merge after the done mark cleared, past its own
    /// check: the merge happened, so it is reported as one.
    @Test
    func aWaitingMergeThatMergesAsTheDoneMarkClearsReportsTheMerge() async throws {
        let fixture = try MergeFixture()
        fixture.runner.scriptResults["merge"] = MergeFixture.mergeReport("waiting", "waiting for checks: CI gate")
        fixture.runner.waitingMergeResults = [MergeFixture.mergeReport("merged", "merged PR #59")]
        fixture.runner.onScript["merge"] = { if fixture.isDone { fixture.markDone(false) } }
        await fixture.merge(thenCleanUp: false)?.value
        try await fixture.waitUntil { fixture.request == nil }

        #expect(fixture.runner.scriptCalls.count == 2)
        #expect(fixture.notifications.map(\.title) == ["Merged PR #59"])
        #expect(fixture.mergeFailures.isEmpty)
    }

    /// Clearing the mark ends the acceptance even when it is set again
    /// before the running script reports back.
    @Test
    func aDoneMarkClearedAndSetAgainDuringAScriptRunStillEndsTheWait() async throws {
        let fixture = try MergeFixture()
        fixture.runner.scriptResults["merge"] = MergeFixture.mergeReport("waiting", "waiting for checks: CI gate")
        fixture.runner.waitingMergeResults = [MergeFixture.mergeReport("waiting", "waiting for checks: CI gate")]
        fixture.runner.onScript["merge"] = {
            if fixture.isDone {
                fixture.markDone(false)
                fixture.markDone(true)
            }
        }
        await fixture.merge(thenCleanUp: false)?.value
        try await fixture.waitUntil { fixture.request == nil }

        #expect(fixture.runner.scriptCalls.count == 2)
        #expect(fixture.notifications.map(\.title) == ["PR #59 was not merged"])
        #expect(fixture.mergeFailures.count == 1)
        // The mark set again is the user's own.
        #expect(fixture.isDone)
    }

    /// A run can merge and then fail to confirm it. With the acceptance
    /// ended meanwhile, the next run decides instead of a "not merged"
    /// report.
    @Test
    func aFailedRunAfterTheAcceptanceEndedIsDecidedByTheNextRun() async throws {
        let fixture = try MergeFixture()
        fixture.runner.scriptResults["merge"] = MergeFixture.mergeReport("waiting", "waiting for checks: CI gate")
        fixture.runner.waitingMergeResults = [
            MergeFixture.mergeReport("failed", "GitHub reported the merge, but PR #59 is unknown"),
            MergeFixture.mergeReport("merged", "PR #59 has merged"),
        ]
        fixture.runner.onScript["merge"] = { if fixture.isDone { fixture.markDone(false) } }
        await fixture.merge(thenCleanUp: false)?.value
        try await fixture.waitUntil { fixture.request == nil }

        #expect(fixture.runner.scriptCalls.count == 3)
        #expect(fixture.notifications.map(\.title) == ["Merged PR #59"])
        #expect(fixture.mergeFailures.isEmpty)
    }

    /// The merge's done mark goes with a wait that ends because the pull
    /// request link changed, so it cannot read as finished work.
    @Test
    func removingThePullRequestLinkEndsAWaitAndItsDoneMark() async throws {
        let fixture = try MergeFixture()
        fixture.runner.scriptResults["merge"] = MergeFixture.mergeReport("waiting", "waiting for checks: CI gate")
        fixture.runner.waitingMergeResults = [MergeFixture.mergeReport("waiting", "waiting for checks: CI gate")]
        await fixture.merge(thenCleanUp: true)?.value
        #expect(fixture.isDone)

        fixture.store.send(.clearWorkspaceAnnotation(workspaceID: fixture.taskWorkspaceID, key: "github-pr"))

        try await fixture.waitUntil { fixture.request == nil }
        #expect(fixture.isDone == false)
        #expect(fixture.notifications.map(\.title) == ["PR #59 was not merged"])
        #expect(fixture.mergeFailures.first?.contains("no longer links to PR #59") == true)
    }

    /// A saved wait that no longer applies at launch is dropped before the
    /// task observer is attached; the task still hears why.
    @Test
    func aSavedWaitDroppedAtLaunchReachesTheTaskObserver() throws {
        let fixture = try MergeFixture()
        var saved = WorkspaceMergeRequest(
            pullRequest: MergeFixture.pullRequest, repoPath: "/work/fix-question",
            phase: .awaitingChecks(acceptedHead: MergeFixture.acceptedHead, thenCleanUp: true)
        )
        saved.acceptedBase = "feat/integration"
        let data = try JSONEncoder().encode([fixture.taskWorkspaceID.uuidString: saved])
        fixture.userDefaults.set(data, forKey: "toastty.workspaceMergeRequests")
        fixture.events = []

        fixture.makeCoordinator()

        #expect(fixture.request == nil)
        #expect(fixture.mergeFailures.count == 1)
        #expect(fixture.notifications.map(\.title) == ["PR #59 was not merged"])
    }

    /// A subspace whose parent closes becomes top-level and loses its done
    /// mark. Its waiting merge ends, and says so.
    @Test
    func aWaitingMergeInASubspaceThatMovesToTopLevelSaysWhyItStopped() async throws {
        let fixture = try MergeFixture()
        fixture.runner.scriptResults["merge"] = MergeFixture.mergeReport("waiting", "waiting for checks: CI gate")
        fixture.runner.waitingMergeResults = [MergeFixture.mergeReport("waiting", "waiting for checks: CI gate")]
        await fixture.merge(thenCleanUp: true)?.value
        let parentID = try #require(fixture.store.state.workspacesByID[fixture.taskWorkspaceID]?.parentWorkspaceID)

        fixture.store.send(.closeWorkspace(workspaceID: parentID))

        try await fixture.waitUntil { fixture.request == nil }
        #expect(fixture.isDone == false)
        #expect(fixture.notifications.map(\.title) == ["PR #59 was not merged"])
        #expect(fixture.mergeFailures.count == 1)
    }

    @Test
    func mergeDoesNotMarkAWorkspaceThatMovedToAnotherPullRequestDone() async throws {
        let fixture = try MergeFixture()
        fixture.runner.scriptResults["merge"] = MergeFixture.mergeReport("merged", "merged PR #59")
        fixture.runner.onScript["merge"] = {
            fixture.store.send(.setWorkspaceAnnotation(
                workspaceID: fixture.taskWorkspaceID,
                key: "github-pr",
                annotation: WorkspaceAnnotation.validated(text: "PR #60", url: "https://github.com/example/toastty/pull/60")!
            ))
        }

        await fixture.merge(thenCleanUp: true)?.value

        #expect(fixture.isDone == false)
        #expect(fixture.request == nil)
        #expect(fixture.runner.checkCalls.isEmpty)
    }

    @Test
    func aRefusalForAPullRequestTheWorkspaceLeftIsNotRecordedOnItsTask() async throws {
        let fixture = try MergeFixture()
        fixture.runner.scriptResults["merge"] = MergeFixture.mergeReport("refused", "the PR head is not the checked commit")
        fixture.runner.onScript["merge"] = {
            fixture.store.send(.setWorkspaceAnnotation(
                workspaceID: fixture.taskWorkspaceID,
                key: "github-pr",
                annotation: WorkspaceAnnotation.validated(text: "PR #60", url: "https://github.com/example/toastty/pull/60")!
            ))
        }

        let answer = await fixture.answeringMerge(thenCleanUp: true)?.value

        #expect(fixture.request == nil)
        #expect(fixture.notifications.map(\.title) == ["Unable to Merge PR #59"])
        #expect(fixture.mergeFailures.isEmpty)
        // The caller that started the merge still learns why it stopped.
        #expect(answer == .stopped(reason: "the PR head is not the checked commit", cause: .refused))
    }

    @Test
    func refusedOrFailedMergeShowsWhyAndLeavesTheWorkspaceOpen() async throws {
        let fixture = try MergeFixture()
        fixture.runner.scriptResults["merge"] = MergeFixture.mergeReport(
            "refused",
            "the worktree has uncommitted changes; the merge would not be the version in this workspace"
        )
        await fixture.merge(thenCleanUp: true)?.value

        #expect(fixture.request == nil)
        #expect(fixture.isDone == false)
        // A notification and the task's record, never a modal alert.
        #expect(fixture.notifications.map(\.title) == ["Unable to Merge PR #59"])
        #expect(fixture.notifications.first?.body.hasPrefix("the worktree has uncommitted changes") == true)
        #expect(fixture.mergeFailures.count == 1)
        #expect(fixture.mergeFailures.first?.hasPrefix("the worktree has uncommitted changes") == true)
        #expect(fixture.lastMergeFailure?.cause == .refused)

        fixture.runner.scriptResults["merge"] = WorkspaceMergeCommandResult(
            exitCode: 1,
            stdout: "",
            stderr: "Traceback\nworkspace-pull-request: gh pr view failed: HTTP 401",
            failure: nil
        )
        await fixture.merge(thenCleanUp: false)?.value
        #expect(fixture.notifications.last?.body == "The pull request script failed: workspace-pull-request: gh pr view failed: HTTP 401")
        #expect(fixture.mergeFailures.last == "The pull request script failed: workspace-pull-request: gh pr view failed: HTTP 401")
        // Without a report the script accepted no commit, so nothing runs
        // again; the failure is still an error and not a refusal.
        #expect(fixture.lastMergeFailure?.cause == .error)
        #expect(fixture.runner.scriptCalls.count == 2)
        #expect(fixture.isDone == false)
        #expect(fixture.runner.checkCalls.isEmpty)
    }

    @Test
    func newWorkAfterTheMergeDropsTheCleanup() async throws {
        let fixture = try MergeFixture()
        await fixture.mergeAndWait(pullRequestStates: ["OPEN"])
        try await fixture.waitUntil { fixture.runner.checkCalls.count >= 1 }
        #expect(fixture.request?.phase == .awaitingMerge)

        fixture.markDone(false)

        #expect(fixture.request == nil)
        let checks = fixture.runner.checkCalls.count
        try await Task.sleep(for: .milliseconds(50))
        #expect(fixture.runner.checkCalls.count <= checks + 1)
        #expect(fixture.runner.scriptCalls.count == 1)
    }

    @Test
    func closedPullRequestAndFailedChecksShowAsFailuresThatCanBeRetried() async throws {
        let fixture = try MergeFixture()
        await fixture.mergeAndWait(pullRequestStates: ["CLOSED"])
        try await fixture.waitUntil { fixture.request?.phase != .awaitingMerge }
        #expect(fixture.request?.phase == .failed(reason: "PR #59 was closed without merging."))

        fixture.runner.setPullRequestStates([nil])
        fixture.coordinator.retryCleanup(workspaceID: fixture.taskWorkspaceID)
        #expect(fixture.request?.phase == .awaitingMerge)
        try await fixture.waitUntil {
            if case .failed = fixture.request?.phase { return true }
            return false
        }
        #expect(fixture.request?.phase == .failed(
            reason: "Could not check PR #59 with gh: gh: could not resolve host"
        ))

        fixture.coordinator.cancelCleanup(workspaceID: fixture.taskWorkspaceID)
        #expect(fixture.request == nil)
        #expect(fixture.runner.scriptCalls.count == 1)
    }

    @Test
    func skippedCleanupKeepsTheWorkspaceAndShowsWhy() async throws {
        let fixture = try MergeFixture()
        // A refusal needs the user, so it never runs again by itself.
        fixture.cleanupRetryDelays = [0]
        fixture.makeCoordinator()
        fixture.runner.scriptResults["clean-up"] = FakeMergeRunner.report(
            status: "skipped",
            detail: "the worktree has uncommitted changes"
        )
        await fixture.mergeAndWait(pullRequestStates: ["MERGED"])

        try await fixture.waitUntil { fixture.runner.scriptCalls.count == 2 && fixture.request?.phase != .cleaningUp }

        #expect(fixture.request?.phase == .failed(reason: "the worktree has uncommitted changes"))
        #expect(fixture.store.state.workspacesByID[fixture.taskWorkspaceID] != nil)
        #expect(fixture.notifications.isEmpty)
        try await Task.sleep(for: .milliseconds(50))
        #expect(fixture.runner.scriptCalls.count == 2)
    }

    @Test
    func withoutAHoldASavedTaskSpaceHoldEndsAtOnce() async throws {
        // Linux keeps no merged task space open: a day's hold saved by an
        // earlier version cleans up at the first check.
        let fixture = try MergeFixture()
        fixture.markDone(true)
        fixture.runner.scriptResults["clean-up"] = FakeMergeRunner.report(
            status: "cleaned", detail: "closed fix-question-lifetime; removed worktree"
        )
        let held = WorkspaceMergeRequest(
            pullRequest: MergeFixture.pullRequest, repoPath: "/work/fix-question",
            phase: .holdingCleanup(until: fixture.clock.now.addingTimeInterval(20 * 3_600))
        )
        let data = try JSONEncoder().encode([fixture.taskWorkspaceID.uuidString: held])
        fixture.userDefaults.set(data, forKey: "toastty.workspaceMergeRequests")
        fixture.sessionRuntimeStore.setWorkspaceMergeRequests([:])
        fixture.makeCoordinator()

        try await fixture.waitUntil { fixture.request == nil }
        #expect(fixture.runner.scriptCalls == [fixture.arguments("clean-up")])
        #expect(fixture.events.contains(.cleaned(detail: "closed fix-question-lifetime; removed worktree")))
    }

    @Test
    func aCleanupThatCannotReachGitHubRunsAgainLaterAndSurvivesARelaunch() async throws {
        let fixture = try MergeFixture()
        fixture.cleanupRetryDelays = [60, 300]
        fixture.makeCoordinator()
        fixture.runner.cleanUpResults = [
            FakeMergeRunner.unreachable,
            FakeMergeRunner.report(status: "cleaned", detail: "closed fix-question-lifetime; removed worktree"),
        ]
        await fixture.mergeAndWait(pullRequestStates: ["MERGED"])

        let retryAt = fixture.clock.now.addingTimeInterval(60)
        try await fixture.waitUntil { fixture.request?.phase == .holdingCleanup(until: retryAt) }
        #expect(fixture.request?.cleanupRetries == 1)
        // Nothing asks the user: no stopped cleanup, no notification.
        #expect(fixture.events.contains { if case .stopped = $0 { true } else { false } } == false)
        #expect(fixture.notifications.isEmpty)

        // The wait is saved, so a relaunch keeps it.
        fixture.sessionRuntimeStore.setWorkspaceMergeRequests([:])
        fixture.makeCoordinator()
        #expect(fixture.request?.phase == .holdingCleanup(until: retryAt))
        #expect(fixture.request?.cleanupRetries == 1)

        try await Task.sleep(for: .milliseconds(50))
        #expect(fixture.runner.scriptCalls.count == 2)

        fixture.clock.advance(by: 60)
        try await fixture.waitUntil { fixture.request == nil }
        #expect(fixture.runner.scriptCalls.count == 3)
        #expect(fixture.runner.scriptCalls.last == fixture.arguments("clean-up"))
        #expect(fixture.events.contains(.cleaned(detail: "closed fix-question-lifetime; removed worktree")))
        #expect(fixture.notifications.map(\.title) == ["Cleaned up PR #59"])
    }

    @Test
    func aCleanupThatKeepsFailingStopsAfterItsRetriesAndAUserRetryStartsThemAgain() async throws {
        let fixture = try MergeFixture()
        fixture.cleanupRetryDelays = [0, 0]
        fixture.makeCoordinator()
        fixture.runner.cleanUpResults = [FakeMergeRunner.unreachable]
        await fixture.mergeAndWait(pullRequestStates: ["MERGED"])

        let reason = "The pull request script failed: workspace-pull-request: gh repo view failed: "
            + #"Post "https://api.github.com/graphql": net/http: TLS handshake timeout"#
        try await fixture.waitUntil { fixture.request?.phase == .failed(reason: reason) }
        // The first run and two retries.
        #expect(fixture.runner.scriptCalls.count == 4)
        #expect(fixture.events.filter { $0 == .stopped(reason: reason) }.count == 1)

        fixture.coordinator.retryCleanup(workspaceID: fixture.taskWorkspaceID, afterMerge: true)
        #expect(fixture.request?.cleanupRetries == nil)
        try await fixture.waitUntil { fixture.runner.scriptCalls.count == 7 && fixture.request?.phase == .failed(reason: reason) }
    }

    @Test
    func failedPullRequestChecksAfterTheMergeCheckAgainLater() async throws {
        let fixture = try MergeFixture()
        fixture.cleanupRetryDelays = [60]
        fixture.makeCoordinator()
        fixture.runner.scriptResults["clean-up"] = FakeMergeRunner.report(status: "cleaned", detail: "removed worktree")
        await fixture.mergeAndWait(pullRequestStates: [nil, nil, nil, "MERGED"])

        try await fixture.waitUntil { fixture.request?.cleanupRetries == 1 }
        #expect(fixture.request?.phase == .awaitingMerge)
        try await Task.sleep(for: .milliseconds(50))
        // No check runs before the retry is due.
        #expect(fixture.runner.checkCalls.count == 3)
        #expect(fixture.runner.scriptCalls.count == 1)

        fixture.clock.advance(by: 60)
        try await fixture.waitUntil { fixture.request == nil }
        #expect(fixture.runner.checkCalls.count == 4)
        #expect(fixture.notifications.map(\.title) == ["Cleaned up PR #59"])
    }

    @Test
    func newWorkWhileACleanupWaitsToRunAgainDropsIt() async throws {
        let fixture = try MergeFixture()
        fixture.cleanupRetryDelays = [60]
        fixture.makeCoordinator()
        fixture.runner.cleanUpResults = [FakeMergeRunner.unreachable]
        await fixture.mergeAndWait(pullRequestStates: ["MERGED"])
        try await fixture.waitUntil { fixture.request?.cleanupRetries == 1 }

        fixture.markDone(false)

        #expect(fixture.request == nil)
        fixture.clock.advance(by: 60)
        try await Task.sleep(for: .milliseconds(50))
        #expect(fixture.runner.scriptCalls.count == 2)
        #expect(fixture.store.state.workspacesByID[fixture.taskWorkspaceID] != nil)
    }

    @Test
    func newWorkDuringTheCleanupDropsTheRequestInsteadOfOfferingARetry() async throws {
        let fixture = try MergeFixture()
        fixture.runner.scriptResults["clean-up"] = FakeMergeRunner.report(
            status: "skipped",
            detail: "fix-question-lifetime is no longer marked done"
        )
        fixture.runner.onScript["clean-up"] = { fixture.markDone(false) }
        await fixture.mergeAndWait(pullRequestStates: ["MERGED"])

        try await fixture.waitUntil { fixture.runner.scriptCalls.count == 2 && fixture.request?.phase != .cleaningUp }

        #expect(fixture.request == nil)
        #expect(fixture.notifications.isEmpty)
    }

    @Test
    func partialCleanupAfterTheWorkspaceClosedIsReportedInANotification() async throws {
        let fixture = try MergeFixture()
        fixture.runner.scriptResults["clean-up"] = FakeMergeRunner.report(
            status: "partial",
            detail: "closed fix-question-lifetime; git worktree remove failed: locked"
        )
        fixture.runner.onScript["clean-up"] = { fixture.closeTaskWorkspace() }
        await fixture.mergeAndWait(pullRequestStates: ["MERGED"])

        try await fixture.waitUntil { fixture.notifications.isEmpty == false }

        #expect(fixture.request == nil)
        #expect(fixture.notifications.first?.title == "Cleanup of PR #59 did not finish")
        #expect(fixture.notifications.first?.body.contains("git worktree remove failed") == true)
    }

    @Test
    func pendingCleanupSurvivesARelaunch() async throws {
        let fixture = try MergeFixture()
        await fixture.mergeAndWait(pullRequestStates: ["OPEN"])
        try await fixture.waitUntil { fixture.runner.checkCalls.count >= 1 }

        // A new coordinator over the same state and defaults stands in for
        // the next launch.
        fixture.sessionRuntimeStore.setWorkspaceMergeRequests([:])
        fixture.makeCoordinator()

        #expect(fixture.request == WorkspaceMergeRequest(
            pullRequest: MergeFixture.pullRequest,
            repoPath: "/work/fix-question",
            phase: .awaitingMerge
        ))
    }

    @Test
    func closeWithoutMergingRunsTheScriptOnceAndReportsTheResult() async throws {
        let fixture = try MergeFixture()
        fixture.runner.scriptResults["close"] = FakeMergeRunner.report(
            status: "cleaned",
            detail: "closed PR #59; closed fix-question-lifetime; removed worktree; deleted local branch; kept the branch on GitHub"
        )
        var observedDuringRun: (phase: WorkspaceMergeRequest.Phase?, saved: Data?)?
        fixture.runner.onScript["close"] = {
            observedDuringRun = (fixture.request?.phase, fixture.savedRequests)
            fixture.closeTaskWorkspace()
        }

        let task = try #require(fixture.close())
        // A second request while the first runs does nothing.
        #expect(fixture.close() == nil)
        #expect(fixture.merge(thenCleanUp: false) == nil)
        await task.value

        #expect(observedDuringRun?.phase == .closing)
        // A close is never saved, so a relaunch does not repeat it.
        #expect(observedDuringRun?.saved == nil)
        #expect(fixture.request == nil)
        #expect(fixture.runner.scriptCalls == [fixture.arguments("close")])
        #expect(fixture.notifications.map(\.title) == ["Closed PR #59 without merging"])
        #expect(fixture.mergeFailures.isEmpty)
    }

    @Test
    func refusedCloseKeepsTheWorkspaceAndShowsWhy() async throws {
        let fixture = try MergeFixture()
        fixture.runner.scriptResults["close"] = FakeMergeRunner.report(
            status: "skipped",
            detail: "the worktree has uncommitted changes"
        )

        await fixture.close()?.value

        #expect(fixture.request == nil)
        #expect(fixture.store.state.workspacesByID[fixture.taskWorkspaceID] != nil)
        #expect(fixture.notifications.map(\.title) == ["Unable to Close PR #59"])
        #expect(fixture.notifications.first?.body == "the worktree has uncommitted changes")
        // A close is not a merge, so the task records no merge failure.
        #expect(fixture.mergeFailures.isEmpty)
    }

    @Test
    func scriptOutcomeTreatsAFailedRunOrAMissingReportAsAFailure() {
        let failedScript = WorkspaceMergeCommandResult(exitCode: 1, stdout: "", stderr: "Traceback\nKeyError: 'x'", failure: nil)
        #expect(WorkspaceMergeCoordinator.scriptOutcome(from: failedScript)
            == .init(status: nil, detail: "The pull request script failed: KeyError: 'x'", endedWithoutReport: true))

        let noReport = WorkspaceMergeCommandResult(exitCode: 0, stdout: "", stderr: "", failure: nil)
        #expect(WorkspaceMergeCoordinator.scriptOutcome(from: noReport).status == nil)

        let report = MergeFixture.mergeReport("waiting", "waiting for checks: CI gate")
        #expect(WorkspaceMergeCoordinator.scriptOutcome(from: report)
            == .init(status: "waiting", detail: "waiting for checks: CI gate", head: MergeFixture.acceptedHead, base: "feat/integration"))
    }
}
