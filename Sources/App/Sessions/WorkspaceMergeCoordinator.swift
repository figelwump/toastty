import AppKit
import CoreState
import Foundation

/// What one command run produced. `exitCode` is `nil` when the command did
/// not start or did not finish in time; `failure` then says why.
struct WorkspaceMergeCommandResult: Equatable, Sendable {
    var exitCode: Int32?
    var stdout: String
    var stderr: String
    var failure: String?

    /// The last line of stderr, or the failure, to show the user.
    var problemSummary: String {
        if let failure {
            return failure
        }
        let lastLine = stderr
            .split(whereSeparator: \.isNewline)
            .last
            .map { String($0).trimmingCharacters(in: .whitespaces) }
        return lastLine?.isEmpty == false ? lastLine! : "exit status \(exitCode ?? -1)"
    }
}

/// Runs `gh` and the pull request script. The live runner works on its own thread,
/// never on the main actor, because the script calls back into this app's
/// automation socket to list and close workspaces.
protocol WorkspaceMergeCommandRunning: Sendable {
    func run(arguments: [String], directory: String, timeout: TimeInterval) async -> WorkspaceMergeCommandResult
}

struct WorkspaceMergeLiveCommandRunner: WorkspaceMergeCommandRunning {
    let socketPath: String
    let cliExecutablePath: String?
    /// Replaces the login shell's PATH; integration tests use it to put a
    /// fake `gh` first.
    var pathOverride: String?

    private static let terminationGracePeriod: TimeInterval = 2
    private static let resolvedPath = PathCache()

    func run(arguments: [String], directory: String, timeout: TimeInterval) async -> WorkspaceMergeCommandResult {
        let environment = environment()
        return await withCheckedContinuation { continuation in
            let thread = Thread {
                continuation.resume(returning: Self.runBlocking(
                    arguments: arguments,
                    directory: directory,
                    environment: environment,
                    timeout: timeout
                ))
            }
            thread.name = "toastty-workspace-merge"
            thread.qualityOfService = .utility
            thread.start()
        }
    }

    /// This app's environment without the variables that tie a process to a
    /// Toastty session or panel: with them, the script would act as that
    /// session, with its workspace scope. PATH comes from the login shell,
    /// because an app started from the Finder does not see Homebrew's `gh`.
    private func environment() -> [String: String] {
        var environment = ProcessInfo.processInfo.environment.filter { key, _ in
            key.hasPrefix("TOASTTY_") == false
        }
        environment[ToasttyLaunchContextEnvironment.socketPathKey] = socketPath
        if let cliExecutablePath {
            environment[ToasttyLaunchContextEnvironment.cliPathKey] = cliExecutablePath
        }
        if let path = pathOverride ?? Self.resolvedPath.value() {
            environment["PATH"] = path
        }
        // Nothing can answer a prompt; fail instead of waiting for one.
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["GH_PROMPT_DISABLED"] = "1"
        return environment
    }

    private static func runBlocking(
        arguments: [String],
        directory: String,
        environment: [String: String],
        timeout: TimeInterval
    ) -> WorkspaceMergeCommandResult {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/env")
        process.arguments = arguments
        process.currentDirectoryURL = URL(filePath: directory, directoryHint: .isDirectory)
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do {
            try process.run()
        } catch {
            stdoutPipe.closeSubprocessHandles()
            stderrPipe.closeSubprocessHandles()
            return WorkspaceMergeCommandResult(
                exitCode: nil,
                stdout: "",
                stderr: "",
                failure: "Could not run \(arguments.first ?? "command"): \(error.localizedDescription)"
            )
        }

        // Drain both pipes while the process runs, so a full pipe buffer
        // cannot stall it. Unlike a blocking read to EOF, these reads can
        // be stopped if a descendant still holds a writer after the grace period.
        let output = PipeOutput()
        let drained = DispatchGroup()
        let stdout = drain(stdoutPipe, into: output, isStdout: true, drained: drained)
        let stderr = drain(stderrPipe, into: output, isStdout: false, drained: drained)

        var failure: String?
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            failure = "\(arguments.first ?? "command") did not finish within \(Int(timeout)) seconds"
            process.terminate()
            if exited.wait(timeout: .now() + terminationGracePeriod) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                _ = exited.wait(timeout: .now() + terminationGracePeriod)
            }
        }
        if drained.wait(timeout: .now() + terminationGracePeriod) == .timedOut {
            stdout.close(flags: .stop)
            stderr.close(flags: .stop)
        }
        return WorkspaceMergeCommandResult(
            exitCode: failure == nil ? process.terminationStatus : nil,
            stdout: output.stdout,
            stderr: output.stderr,
            failure: failure
        )
    }

    private static func drain(
        _ pipe: Pipe, into output: PipeOutput, isStdout: Bool, drained: DispatchGroup
    ) -> DispatchIO {
        let queue = DispatchQueue.global(qos: .utility)
        drained.enter()
        let channel = DispatchIO(type: .stream, fileDescriptor: pipe.fileHandleForReading.fileDescriptor, queue: queue) { _ in
            pipe.closeSubprocessHandles()
            drained.leave()
        }
        channel.setLimit(highWater: 64 * 1024)
        channel.read(offset: 0, length: Int.max, queue: queue) { done, data, _ in
            if let data { output.append(Data(data), isStdout: isStdout) }
            if done { channel.close() }
        }
        return channel
    }

    private final class PipeOutput: @unchecked Sendable {
        private let lock = NSLock()
        private var stdoutData = Data()
        private var stderrData = Data()

        func append(_ data: Data, isStdout: Bool) {
            lock.withLock {
                if isStdout { stdoutData.append(data) } else { stderrData.append(data) }
            }
        }

        var stdout: String { lock.withLock { String(decoding: stdoutData, as: UTF8.self) } }
        var stderr: String { lock.withLock { String(decoding: stderrData, as: UTF8.self) } }
    }

    /// Resolving the login shell's PATH starts a shell, so it runs once, on
    /// the first command's thread.
    private final class PathCache: @unchecked Sendable {
        private let lock = NSLock()
        private var resolved = false
        private var path: String?

        func value() -> String? {
            lock.withLock {
                if resolved == false {
                    path = ManagedAgentBasePathResolver().resolve()
                    resolved = true
                }
                return path
            }
        }
    }
}

/// Runs what a subspace's Merge button asks for, with the bundled
/// `workspace-pull-request.py` script. Merge marks the workspace done and has
/// the script merge the pull request at the commit the user accepted. While
/// checks run, it runs the script again every 30 seconds; it never turns on
/// GitHub auto-merge, which would also merge commits pushed later. After a
/// Merge and Clean it checks with `gh` that the pull request merged, then
/// has the script close the workspace, remove the worktree, and delete the
/// branches. Close Without Merging has the script
/// close the pull request and clean up. The script checks everything before
/// its first change. Requests are shown through `SessionRuntimeStore`, and
/// the ones waiting for a merge are saved in user defaults.
///
/// Cleanup closes the workspace, which ends its agents, so it waits until no
/// agent there is in a turn: an agent that merged through `task.merge` is
/// still writing its reply when the pull request merges.
///
/// A task space keeps its workspace for `taskSpaceCleanupHold` after the
/// merge, so the user can still look at the task: the request waits in
/// `.holdingCleanup`, saved across launches, and the cleanup starts at the
/// first check after that time while no agent is in a turn and no window
/// shows the workspace. New work in the workspace clears its done mark,
/// which drops the request as for any other wait.
///
/// A cleanup that fails for a cause that can pass, such as no network or a
/// GitHub error, runs again later, as a waiting merge does: the script ended
/// without its report, or `gh` could not check the merged pull request
/// several times in a row. The request then waits in `.holdingCleanup`, or
/// checks less often, for each of `cleanupRetryDelays` in turn, and shows as
/// stopped only after the last. A report that refuses the cleanup, such as
/// uncommitted changes in the worktree, stops it at once.
@MainActor
final class WorkspaceMergeCoordinator {
    /// What happened to a request's merge or cleanup, for the task that
    /// owns the workspace.
    enum CleanupEvent: Equatable {
        /// The merge stopped without merging: the script refused it, or a
        /// waiting merge could not go on. Nothing waits for the merge now.
        /// `head` is the commit that was to merge and `base` its target
        /// branch, when they are known.
        case mergeFailed(reason: String, cause: TaskMergeFailure.Cause, head: String?, base: String?)
        /// GitHub reported the merge. Sent before
        /// anything is closed, so the merge is recorded first.
        case merged(TaskPullRequestState?)
        case cleaned(detail: String)
        case stopped(reason: String)
        /// The request ended without a cleanup. Include the pull request
        /// when clearing the done mark canceled its cleanup.
        case dropped(canceledPullRequest: WorkspacePullRequestLink?)
    }

    static let pollInterval: Duration = .seconds(30)
    /// How long a task space stays open after its pull request merged, on
    /// macOS. Linux passes 0: its task space closes at once (see
    /// `docs/linux.md`, "Tasks and the coordinator").
    static let taskSpaceCleanupHold: TimeInterval = 24 * 60 * 60
    /// Failed runs in a row before the request shows as failed: `gh`
    /// checks of a merged pull request, or runs of an accepted merge.
    static let maximumPollFailures = 3
    /// How long a cleanup waits before each new run after a failure that
    /// can pass. The first run and these retries span about 50 minutes.
    static let cleanupRetryDelays: [TimeInterval] = [60, 5 * 60, 15 * 60, 30 * 60]
    static let pullRequestCheckTimeout: TimeInterval = 30
    static let scriptTimeout: TimeInterval = 300
    private static let persistenceKey = "toastty.workspaceMergeRequests"

    private weak var store: AppStore?
    private weak var sessionRuntimeStore: SessionRuntimeStore?
    /// Receives every answer from the merge polling, so tasks see merges
    /// without asking GitHub a second time.
    weak var pullRequestStateCache: PullRequestStateCache?
    /// Told about each request's merge outcome and cleanup. Events from
    /// before it is set, such as a saved wait that the first reconcile
    /// drops at launch, are delivered when it is set.
    var cleanupObserver: (@MainActor (_ workspaceID: UUID, _ event: CleanupEvent) -> Void)? {
        didSet {
            guard let cleanupObserver else { return }
            let held = eventsBeforeObserver
            eventsBeforeObserver = []
            for (workspaceID, event) in held {
                cleanupObserver(workspaceID, event)
            }
        }
    }
    private var eventsBeforeObserver: [(workspaceID: UUID, event: CleanupEvent)] = []
    private let runner: any WorkspaceMergeCommandRunning
    private let scriptPath: String?
    private let userDefaults: UserDefaults?
    private let pollInterval: Duration
    /// How long a task space waits after the merge before its cleanup;
    /// zero cleans up at once.
    private let taskSpaceCleanupHold: TimeInterval
    private let cleanupRetryDelays: [TimeInterval]
    private let now: () -> Date
    /// Tells the user what happened. Never a modal alert: a merge can
    /// start from an agent or the CLI, and an app-modal alert would stall
    /// the automation socket until someone at the Mac dismisses it.
    private let notify: @MainActor (_ title: String, _ body: String) -> Void
    private var requests: [UUID: WorkspaceMergeRequest] = [:]
    private var pollTasks: [UUID: Task<Void, Never>] = [:]
    private var pollFailureCounts: [UUID: Int] = [:]
    /// When a cleanup whose `gh` checks failed checks again. Not saved: a
    /// relaunch checks at once.
    private var checkNotBefore: [UUID: Date] = [:]
    /// Workspaces whose pull request script is running now.
    private var scriptWorkspaceIDs: Set<UUID> = []
    /// Why a waiting merge stopped applying while its script ran, or after
    /// a run that may have merged. The script's next report decides.
    private var pendingDrops: [UUID: WorkspaceMergeRequest.DropReason] = [:]
    private var storeObserverToken: UUID?

    init(
        store: AppStore,
        sessionRuntimeStore: SessionRuntimeStore,
        runner: any WorkspaceMergeCommandRunning,
        scriptPath: String? = Bundle.main.url(forResource: "workspace-pull-request", withExtension: "py")?.path,
        userDefaults: UserDefaults? = ToasttyAppDefaults.current,
        pollInterval: Duration = WorkspaceMergeCoordinator.pollInterval,
        taskSpaceCleanupHold: TimeInterval = 0,
        cleanupRetryDelays: [TimeInterval] = WorkspaceMergeCoordinator.cleanupRetryDelays,
        now: @escaping () -> Date = Date.init,
        notify: @escaping @MainActor (_ title: String, _ body: String) -> Void = WorkspaceMergeCoordinator.sendNotification
    ) {
        self.store = store
        self.sessionRuntimeStore = sessionRuntimeStore
        self.runner = runner
        self.scriptPath = scriptPath
        self.userDefaults = userDefaults
        self.pollInterval = pollInterval
        self.taskSpaceCleanupHold = taskSpaceCleanupHold
        self.cleanupRetryDelays = cleanupRetryDelays
        self.now = now
        self.notify = notify
        sessionRuntimeStore.workspaceMergeCoordinator = self
        // Through `update`, so saved requests are shown and their checks
        // start, before the reconcile below drops the ones that no longer apply.
        for (workspaceID, request) in Self.loadRequests(userDefaults: userDefaults) {
            update(workspaceID, request)
        }
        storeObserverToken = store.addActionAppliedObserver { [weak self] _, _, nextState in
            self?.reconcile(state: nextState)
        }
        reconcile(state: store.state)
    }

    // MARK: - Requests

    /// Merges the pull request, or turns on auto-merge, and marks the
    /// workspace done, except for release preparation. With `thenCleanUp`, the request then waits for the
    /// merge and cleans up after it. A refusal changes nothing; it is
    /// reported to the task through `cleanupObserver` and as a notification.
    /// With `expectedHead`, the merge is refused unless the checkout's
    /// commit is that one: the version the merge skill checked. With
    /// `allowsFailingChecks`, from Merge Without Checks, failing checks that
    /// GitHub does not require do not refuse it. The task gives the script's
    /// first answer for this request.
    @discardableResult
    func merge(
        workspaceID: UUID,
        pullRequest: WorkspacePullRequestLink,
        repoPath: String,
        thenCleanUp: Bool,
        releasePreparation: Bool = false,
        expectedHead: String? = nil,
        allowsFailingChecks: Bool = false
    ) -> Task<MergeAnswer, Never>? {
        guard requests[workspaceID]?.isRunning != true else { return nil }
        let thenCleanUp = thenCleanUp && !releasePreparation
        var request = WorkspaceMergeRequest(pullRequest: pullRequest, repoPath: repoPath, phase: .merging(thenCleanUp: thenCleanUp))
        if releasePreparation { request.releasePreparation = true }
        if allowsFailingChecks { request.allowsFailingChecks = true }
        update(workspaceID, request)
        return Task { [weak self] in
            await self?.runMerge(
                workspaceID: workspaceID,
                request: request,
                thenCleanUp: thenCleanUp,
                expectedHead: expectedHead
            ) ?? .replaced
        }
    }

    /// What the first run of the pull request script decided for one merge
    /// request, for the caller that started it.
    enum MergeAnswer: Equatable, Sendable {
        /// GitHub merged the pull request.
        case merged
        /// Toastty waits for checks, then merges.
        case waitingForChecks
        /// Nothing merges for this request. With `.refused`, the script
        /// changed nothing; with `.error`, it may not have finished.
        case stopped(reason: String, cause: TaskMergeFailure.Cause)
        /// The request, its workspace or its pull request link changed
        /// while the script ran, so the answer is not this request's.
        case replaced
    }

    /// Cleans up after a merge that happened on GitHub, which is the user's
    /// acceptance: marks the workspace done and waits for the merge as a
    /// Merge and Clean does. The script still refuses a worktree that is
    /// not clean at the pull request head. An adopted task without saved
    /// checkout metadata requires the worktree to be absent. A refusal
    /// shows as a stopped cleanup.
    func cleanUpAfterMerge(
        workspaceID: UUID, pullRequest: WorkspacePullRequestLink, repoPath: String,
        requiresAbsentWorktree: Bool = false
    ) {
        guard requests[workspaceID] == nil, let store else { return }
        store.send(.setWorkspaceDone(workspaceID: workspaceID, doneAt: Date()))
        update(workspaceID, WorkspaceMergeRequest(
            pullRequest: pullRequest, repoPath: repoPath, phase: .awaitingMerge,
            requiresAbsentWorktree: requiresAbsentWorktree ? true : nil
        ))
    }

    func request(workspaceID: UUID) -> WorkspaceMergeRequest? {
        requests[workspaceID]
    }

    /// Prevent a release's pre-upgrade request from acting on its checkout.
    func discardReleaseMergeCleanup(workspaceID: UUID) -> Bool {
        guard let request = requests[workspaceID], request.releasePreparation != true else { return false }
        update(workspaceID, nil)
        return true
    }

    /// Whether the pull request script runs for the workspace now. A waiting
    /// merge runs it again every 30 seconds while staying in
    /// `.awaitingChecks`, and that run may be the one that merges.
    func isScriptRunning(workspaceID: UUID) -> Bool {
        scriptWorkspaceIDs.contains(workspaceID)
    }

    /// Drops a cleanup that stopped. A cleanup still waiting for the merge
    /// is dropped by clearing the workspace's done mark.
    func cancelCleanup(workspaceID: UUID) {
        guard let request = requests[workspaceID], case .failed = request.phase else { return }
        update(workspaceID, nil)
        report(workspaceID, .dropped(canceledPullRequest: nil))
    }

    /// Closes the pull request without merging it, then closes the workspace,
    /// removes its worktree, and deletes its local branch. The branch stays
    /// on GitHub, so the pull request can be reopened. The script checks
    /// everything before its first change, so a refusal leaves the pull
    /// request open. Replaces any pending cleanup.
    @discardableResult
    func closeWithoutMerging(
        workspaceID: UUID,
        pullRequest: WorkspacePullRequestLink,
        repoPath: String
    ) -> Task<Void, Never>? {
        guard requests[workspaceID]?.isRunning != true else { return nil }
        let request = WorkspaceMergeRequest(pullRequest: pullRequest, repoPath: repoPath, phase: .closing)
        update(workspaceID, request)
        return Task { [weak self] in
            await self?.runClose(workspaceID: workspaceID, request: request)
        }
    }

    /// Starts a held cleanup now instead of at its time: the user is done
    /// with the task space. Throws when the request is not held, or while
    /// an agent there is in a turn.
    func cleanUpHeldTaskSpaceNow(workspaceID: UUID) throws {
        guard let request = requests[workspaceID], case .holdingCleanup = request.phase else {
            throw TaskError("The task space is not waiting for its cleanup.")
        }
        guard agentInTurn(workspaceID: workspaceID) == nil else {
            throw TaskError("The agent is still working. Close the task space once its turn ends.")
        }
        pollTasks.removeValue(forKey: workspaceID)?.cancel()
        var released = request
        released.cleanupHoldEnded = true
        Task { [weak self] in
            await self?.runCleanup(workspaceID: workspaceID, request: released)
        }
    }

    /// Checks the pull request again after a failure. The user's retry
    /// gets the full set of automatic retries again.
    func retryCleanup(workspaceID: UUID, afterMerge: Bool = false) {
        guard var request = requests[workspaceID], case .failed = request.phase else { return }
        pollFailureCounts[workspaceID] = nil
        request.cleanupRetries = nil
        if afterMerge {
            // Older saved stops may lack the flag set when the hold ends.
            request.cleanupHoldEnded = true
        }
        request.phase = .awaitingMerge
        update(workspaceID, request)
    }

    /// Ends a merge waiting for checks because the user cancelled it. The
    /// caller records the cancel, so nothing reports a stopped merge. A
    /// running script may be merging, so its request stays.
    func cancelWaitingMerge(workspaceID: UUID) {
        guard let request = requests[workspaceID],
              case .awaitingChecks = request.phase,
              scriptWorkspaceIDs.contains(workspaceID) == false else { return }
        update(workspaceID, nil)
        ToasttyLog.info(
            "Cancelled a waiting workspace merge",
            category: .terminal,
            metadata: ["workspace_id": workspaceID.uuidString, "pull_request": String(request.pullRequest.number)]
        )
    }

    private func reconcile(state: AppState) {
        for (workspaceID, request) in requests {
            let workspace = state.workspacesByID[workspaceID]
            let annotation = workspace?.annotations[SidebarSubspacePresentation.annotationKeyPullRequest]
            guard let reason = request.dropReason(
                workspaceExists: workspace != nil,
                isDone: workspace?.doneAt != nil,
                pullRequest: WorkspacePullRequestLink(annotationURL: annotation?.url)
            ) else { continue }
            // A waiting merge's script run may be the one that merges, and a
            // run that failed may have merged. The script's next report
            // decides, and the first reason stands even if the change is
            // undone meanwhile.
            if scriptWorkspaceIDs.contains(workspaceID) || pendingDrops[workspaceID] != nil {
                pendingDrops[workspaceID] = pendingDrops[workspaceID] ?? reason
                continue
            }
            drop(workspaceID, request, reason: reason)
        }
    }

    /// Ends a request that no longer applies. A merge that waited for checks
    /// did not merge, so the task and a notification say why. Any other
    /// request ends its cleanup.
    private func drop(_ workspaceID: UUID, _ request: WorkspaceMergeRequest, reason: WorkspaceMergeRequest.DropReason) {
        update(workspaceID, nil)
        ToasttyLog.info(
            "Dropped a workspace merge request",
            category: .terminal,
            metadata: [
                "workspace_id": workspaceID.uuidString,
                "pull_request": String(request.pullRequest.number),
                "phase": Self.phaseName(request.phase),
                "reason": "\(reason)",
            ]
        )
        guard case .awaitingChecks(let acceptedHead, _) = request.phase else {
            report(workspaceID, .dropped(canceledPullRequest: reason == .doneMarkCleared ? request.pullRequest : nil))
            return
        }
        // The merge set the done mark as the acceptance. Left in place, it
        // would read as finished work once the task no longer shows a merge,
        // so it goes first, as when a waiting merge stops. A mark set again
        // after new work cleared it is the user's own.
        if reason == .pullRequestChanged, request.releasePreparation != true {
            store?.send(.setWorkspaceDone(workspaceID: workspaceID, doneAt: nil))
        }
        reportUnmergedWait(
            workspaceID, pullRequest: request.pullRequest, head: acceptedHead, base: request.acceptedBase, reason: reason
        )
    }

    private func report(_ workspaceID: UUID, _ event: CleanupEvent) {
        if let cleanupObserver {
            cleanupObserver(workspaceID, event)
        } else {
            eventsBeforeObserver.append((workspaceID, event))
        }
    }

    /// Tells the task and the user that an accepted merge will not happen,
    /// and why.
    private func reportUnmergedWait(
        _ workspaceID: UUID, pullRequest: WorkspacePullRequestLink, head: String, base: String?,
        reason: WorkspaceMergeRequest.DropReason
    ) {
        let number = "PR #\(pullRequest.number)"
        let detail = switch reason {
        case .workspaceClosed:
            "The workspace closed while the merge waited for checks, so Toastty did not merge \(number)."
        case .pullRequestChanged:
            "The workspace's github-pr annotation no longer links to \(number), so Toastty did not merge it."
        case .doneMarkCleared:
            "The workspace's done mark was cleared after the merge was accepted, so Toastty did not merge \(number). Merge again to accept the current version."
        }
        report(workspaceID, .mergeFailed(reason: detail, cause: .acceptanceEnded, head: head, base: base))
        notify("\(number) was not merged", detail)
    }

    /// The one place requests change: publishes them, saves them, and starts
    /// or stops the pull request checks to match.
    private func update(_ workspaceID: UUID, _ request: WorkspaceMergeRequest?) {
        let previous = requests[workspaceID]
        requests[workspaceID] = request
        if previous != request {
            pendingDrops[workspaceID] = nil
            ToasttyLog.info(
                "Workspace merge request changed",
                category: .terminal,
                metadata: [
                    "workspace_id": workspaceID.uuidString,
                    "pull_request": request.map { String($0.pullRequest.number) } ?? "none",
                    "phase": request.map { Self.phaseName($0.phase) } ?? "none",
                ]
            )
        }
        sessionRuntimeStore?.setWorkspaceMergeRequests(requests)
        saveRequests()
        if let phase = request?.phase, Self.isPolling(phase) {
            if pollTasks[workspaceID] == nil {
                // The merge just found checks running, so a waiting merge
                // starts with an interval.
                let waitsFirst = if case .awaitingChecks = phase { true } else { false }
                // Holds the coordinator only during each check, not while it
                // sleeps between checks.
                pollTasks[workspaceID] = Task { [weak self, pollInterval] in
                    if waitsFirst {
                        try? await Task.sleep(for: pollInterval)
                    }
                    while Task.isCancelled == false,
                          await self?.checkPullRequest(workspaceID: workspaceID) == true {
                        try? await Task.sleep(for: pollInterval)
                    }
                }
            }
        } else {
            pollTasks.removeValue(forKey: workspaceID)?.cancel()
            pollFailureCounts[workspaceID] = nil
            checkNotBefore[workspaceID] = nil
        }
    }

    private static func isPolling(_ phase: WorkspaceMergeRequest.Phase) -> Bool {
        switch phase {
        case .awaitingChecks, .awaitingMerge, .holdingCleanup:
            return true
        case .merging, .cleaningUp, .failed, .closing:
            return false
        }
    }

    // MARK: - Merge

    private func runMerge(
        workspaceID: UUID,
        request: WorkspaceMergeRequest,
        thenCleanUp: Bool,
        expectedHead: String?
    ) async -> MergeAnswer {
        let outcome = await runScript(
            "merge",
            workspaceID: workspaceID,
            request: request,
            extraArguments: (expectedHead.map { ["--expect-head", $0] } ?? []) + recordedWorktreeArguments(workspaceID)
        )
        guard requests[workspaceID] == request else { return .replaced }
        let pullRequest = "PR #\(request.pullRequest.number)"
        // The workspace may have closed, or moved to another pull request,
        // while the script ran; the done mark and a failure belong to this
        // one only.
        let annotation = store?.state.workspacesByID[workspaceID]?
            .annotations[SidebarSubspacePresentation.annotationKeyPullRequest]
        let isCurrent = WorkspacePullRequestLink(annotationURL: annotation?.url) == request.pullRequest
        // GitHub or a command failed after the script accepted a commit and
        // a target branch, for example GitHub answered the merge call with
        // "Server Error". Such a failure may pass, so the merge waits and
        // runs again at that commit, as a merge that waits for checks does.
        // The failed call may also have merged; the next run reports that.
        let runsAgain = outcome.status == "failed" && outcome.head != nil && outcome.base?.isEmpty == false
        let isWaiting = outcome.status == "waiting" || runsAgain
        guard outcome.status == "merged" || isWaiting, let acceptedHead = outcome.head else {
            mergeFailed(
                workspaceID, pullRequest: pullRequest, reason: outcome.detail,
                cause: outcome.status == "refused" ? .refused : .error,
                head: outcome.head ?? expectedHead, base: outcome.base, recordOnTask: isCurrent
            )
            return .stopped(reason: outcome.detail, cause: outcome.status == "refused" ? .refused : .error)
        }
        if isWaiting, outcome.base?.isEmpty != false {
            let reason = "The merge did not report its target branch. Check the pull request, then merge again."
            mergeFailed(
                workspaceID, pullRequest: pullRequest, reason: reason,
                cause: .error, head: acceptedHead, base: nil, recordOnTask: isCurrent
            )
            return .stopped(reason: reason, cause: .error)
        }
        guard let store, isCurrent else {
            update(workspaceID, nil)
            if isWaiting {
                let isClosed = store?.state.workspacesByID[workspaceID] == nil
                reportUnmergedWait(
                    workspaceID, pullRequest: request.pullRequest, head: acceptedHead, base: outcome.base,
                    reason: isClosed ? .workspaceClosed : .pullRequestChanged
                )
                return .replaced
            }
            return .merged
        }
        // The done mark records that the user accepted this version. Clearing
        // it by hand ends a waiting merge. New work clears it only after the
        // merge, which ends a pending cleanup; while the merge waits, the
        // script checks the accepted commit instead.
        if request.releasePreparation != true {
            store.send(.setWorkspaceDone(workspaceID: workspaceID, doneAt: Date()))
        }
        var next = request
        if isWaiting {
            next.acceptedBase = outcome.base
            next.phase = .awaitingChecks(acceptedHead: acceptedHead, thenCleanUp: thenCleanUp)
            update(workspaceID, next)
            if runsAgain {
                // This run counts toward the limit of failures in a row.
                pollFailureCounts[workspaceID] = 1
                ToasttyLog.warning(
                    "Workspace merge failed and will run again",
                    category: .terminal,
                    metadata: [
                        "workspace_id": workspaceID.uuidString,
                        "pull_request": String(request.pullRequest.number),
                        "problem": outcome.detail,
                    ]
                )
            }
            return .waitingForChecks
        } else if thenCleanUp {
            next.phase = .awaitingMerge
            update(workspaceID, next)
        } else {
            update(workspaceID, nil)
            recordReleasePreparationMerge(workspaceID, request: request, outcome: outcome)
        }
        return .merged
    }

    /// Runs the merge again for a request waiting on checks. Returns whether
    /// to check again later.
    private func retryWaitingMerge(
        workspaceID: UUID,
        request: WorkspaceMergeRequest,
        acceptedHead: String,
        thenCleanUp: Bool
    ) async -> Bool {
        guard let acceptedBase = request.acceptedBase, acceptedBase.isEmpty == false else {
            stopWaitingMerge(
                workspaceID, pullRequest: "PR #\(request.pullRequest.number)",
                reason: "The saved merge has no accepted target branch. Check the pull request, then merge again.",
                cause: .acceptanceEnded, head: acceptedHead, base: nil
            )
            return false
        }
        let outcome = await runScript(
            "merge",
            workspaceID: workspaceID,
            request: request,
            extraArguments: ["--head", acceptedHead, "--base", acceptedBase]
        )
        guard Task.isCancelled == false, requests[workspaceID] == request else { return false }
        let pullRequest = "PR #\(request.pullRequest.number)"
        // The request stopped applying while the script ran. A run that did
        // not merge ends it now. A failed run may have merged; the next run
        // decides, because the script reports a merged pull request before
        // it checks the done mark, and merges nothing without that mark.
        if let reason = pendingDrops[workspaceID], outcome.status == "waiting" || outcome.status == "refused" {
            drop(workspaceID, request, reason: reason)
            return false
        }
        switch outcome.status {
        case "waiting":
            pollFailureCounts[workspaceID] = nil
            return true
        case "merged" where thenCleanUp:
            pollFailureCounts[workspaceID] = nil
            var next = request
            next.phase = .awaitingMerge
            update(workspaceID, next)
            // Clean up now rather than after the next interval.
            return await checkPullRequest(workspaceID: workspaceID)
        case "merged":
            pollTasks[workspaceID] = nil
            let replaced = pendingDrops[workspaceID] != nil
            update(workspaceID, nil)
            if !replaced {
                recordReleasePreparationMerge(workspaceID, request: request, outcome: outcome)
            }
            notify("Merged \(pullRequest)", outcome.detail)
            return false
        case "refused":
            stopWaitingMerge(
                workspaceID, pullRequest: pullRequest, reason: outcome.detail, cause: .refused,
                head: acceptedHead, base: acceptedBase
            )
            return false
        default:
            // A gh or network failure may pass; give up after a few in a row.
            let failures = (pollFailureCounts[workspaceID] ?? 0) + 1
            pollFailureCounts[workspaceID] = failures
            ToasttyLog.warning(
                "Waiting workspace merge could not run",
                category: .terminal,
                metadata: [
                    "workspace_id": workspaceID.uuidString,
                    "pull_request": String(request.pullRequest.number),
                    "failures": String(failures),
                    "problem": outcome.detail,
                ]
            )
            if failures >= Self.maximumPollFailures {
                if let reason = pendingDrops[workspaceID] {
                    // The acceptance ended while these runs failed. The
                    // merge stops for that reason, not as an error that
                    // the same merge could get past.
                    drop(workspaceID, request, reason: reason)
                } else {
                    stopWaitingMerge(
                        workspaceID, pullRequest: pullRequest, reason: outcome.detail, cause: .error,
                        head: acceptedHead, base: acceptedBase
                    )
                }
                return false
            }
            return true
        }
    }

    /// Ends a waiting merge that cannot happen. The done mark goes too, so
    /// the Merge button comes back for another try.
    private func stopWaitingMerge(
        _ workspaceID: UUID, pullRequest: String, reason: String, cause: TaskMergeFailure.Cause,
        head: String, base: String?
    ) {
        let releasePreparation = requests[workspaceID]?.releasePreparation == true
        pollTasks[workspaceID] = nil
        update(workspaceID, nil)
        if !releasePreparation {
            store?.send(.setWorkspaceDone(workspaceID: workspaceID, doneAt: nil))
        }
        report(workspaceID, .mergeFailed(reason: reason, cause: cause, head: head, base: base))
        notify("\(pullRequest) was not merged", reason)
    }

    private func recordReleasePreparationMerge(
        _ workspaceID: UUID, request: WorkspaceMergeRequest, outcome: ScriptOutcome
    ) {
        guard request.releasePreparation == true else { return }
        let state = TaskPullRequestState(
            state: .merged, headSHA: outcome.head, mergeCommit: outcome.mergeCommit, mergeTarget: outcome.mergeTarget
        )
        pullRequestStateCache?.store(state, for: request.pullRequest, observedAt: Date())
        report(workspaceID, .merged(state))
    }

    /// Ends a merge the script refused, before anything changed. The task
    /// records why, unless the workspace moved to another pull request
    /// meanwhile, and the Merge button is back for another try.
    private func mergeFailed(
        _ workspaceID: UUID, pullRequest: String, reason: String, cause: TaskMergeFailure.Cause,
        head: String?, base: String?, recordOnTask: Bool
    ) {
        update(workspaceID, nil)
        if recordOnTask {
            report(workspaceID, .mergeFailed(reason: reason, cause: cause, head: head, base: base))
        }
        notify("Unable to Merge \(pullRequest)", reason)
    }

    // MARK: - Pull request checks

    /// Checks the pull request once. Returns whether to check again later.
    private func checkPullRequest(workspaceID: UUID) async -> Bool {
        guard let request = requests[workspaceID] else { return false }
        if case .awaitingChecks(let acceptedHead, let thenCleanUp) = request.phase {
            return await retryWaitingMerge(
                workspaceID: workspaceID,
                request: request,
                acceptedHead: acceptedHead,
                thenCleanUp: thenCleanUp
            )
        }
        if case .holdingCleanup(let until) = request.phase {
            return await runHeldCleanupIfDue(workspaceID: workspaceID, request: request, until: until)
        }
        guard request.phase == .awaitingMerge else { return false }
        if let notBefore = checkNotBefore[workspaceID], now() < notBefore {
            return true
        }
        let number = request.pullRequest.number
        let askedAt = Date()
        guard let context = cleanupContext(workspaceID: workspaceID, request: request) else {
            fail(workspaceID, request, "The task's recorded worktree metadata is unavailable. Cleanup stopped.")
            return false
        }
        let result = await runner.run(
            arguments: ["gh", "pr", "view", request.pullRequest.url, "--json", PullRequestStateCache.viewFields],
            directory: context.directory,
            timeout: Self.pullRequestCheckTimeout
        )
        let state = PullRequestStateCache.state(from: result)
        if let state {
            pullRequestStateCache?.store(state, for: request.pullRequest, observedAt: askedAt)
        }
        guard Task.isCancelled == false,
              requests[workspaceID] == request else { return false }
        switch Self.pullRequestState(from: result) {
        case "MERGED":
            pollFailureCounts[workspaceID] = nil
            if let busy = agentInTurn(workspaceID: workspaceID) {
                // Check again later; the agent's turn ends first.
                ToasttyLog.info(
                    "Workspace cleanup waits for an agent's turn to end",
                    category: .terminal,
                    metadata: ["workspace_id": workspaceID.uuidString, "session_id": busy]
                )
                return true
            }
            report(workspaceID, .merged(state))
            // The observer may have changed what the request applies to.
            guard requests[workspaceID] == request else {
                pollTasks[workspaceID] = nil
                return false
            }
            if taskSpaceCleanupHold > 0, request.cleanupHoldEnded != true,
               store?.state.workspacesByID[workspaceID]?.taskID != nil {
                // This poll goes on and starts the cleanup once the time
                // has passed.
                var held = request
                held.phase = .holdingCleanup(until: now().addingTimeInterval(taskSpaceCleanupHold))
                update(workspaceID, held)
                return true
            }
            pollTasks[workspaceID] = nil
            await runCleanup(workspaceID: workspaceID, request: request)
            return false
        case "CLOSED":
            pollTasks[workspaceID] = nil
            fail(workspaceID, request, "PR #\(number) was closed without merging.")
            return false
        case "OPEN":
            pollFailureCounts[workspaceID] = nil
            return true
        default:
            let failures = (pollFailureCounts[workspaceID] ?? 0) + 1
            pollFailureCounts[workspaceID] = failures
            ToasttyLog.warning(
                "Workspace merge could not check its pull request",
                category: .terminal,
                metadata: [
                    "workspace_id": workspaceID.uuidString,
                    "pull_request": String(number),
                    "failures": String(failures),
                    "problem": result.problemSummary,
                ]
            )
            if failures >= Self.maximumPollFailures {
                let problem = "Could not check PR #\(number) with gh: \(result.problemSummary)"
                // GitHub or the network may answer again later.
                if let retry = nextCleanupRetry(workspaceID, request, problem: problem) {
                    pollFailureCounts[workspaceID] = nil
                    update(workspaceID, retry.request)
                    checkNotBefore[workspaceID] = retry.at
                    return true
                }
                pollTasks[workspaceID] = nil
                fail(workspaceID, request, problem)
                return false
            }
            return true
        }
    }

    /// Starts a held cleanup once its time has passed, no agent is in a
    /// turn, and no window shows the workspace. Returns whether to check
    /// again later.
    private func runHeldCleanupIfDue(workspaceID: UUID, request: WorkspaceMergeRequest, until: Date) async -> Bool {
        // A build without the hold (Linux) ends a merged task space's hold
        // saved by an earlier version at once; a cleanup's retry still waits.
        let holdDropped = taskSpaceCleanupHold == 0
            && request.cleanupHoldEnded != true
            && request.cleanupRetries == nil
        guard holdDropped || now() >= until else { return true }
        if let busy = agentInTurn(workspaceID: workspaceID) {
            ToasttyLog.info(
                "Held workspace cleanup waits for an agent's turn to end",
                category: .terminal,
                metadata: ["workspace_id": workspaceID.uuidString, "session_id": busy]
            )
            return true
        }
        if holdDropped == false,
           store?.state.windows.contains(where: { $0.selectedWorkspaceID == workspaceID && $0.showsTasksView == false }) == true {
            return true
        }
        pollTasks[workspaceID] = nil
        var released = request
        released.cleanupHoldEnded = true
        await runCleanup(workspaceID: workspaceID, request: released)
        return false
    }

    /// A session in the workspace that is working or waiting for an
    /// approval, if any. A restored agent that is still starting counts:
    /// messages can wait for its prompt.
    private func agentInTurn(workspaceID: UUID) -> String? {
        // A watched command reports working for as long as it runs; it is
        // not an agent writing a reply.
        sessionRuntimeStore?.workspaceStatuses(for: workspaceID)
            .first { $0.agent != .processWatch && ($0.isStartingRestore || [.working, .needsApproval].contains($0.status.kind)) }?
            .sessionID
    }

    private static func pullRequestState(from result: WorkspaceMergeCommandResult) -> String? {
        guard result.exitCode == 0,
              let object = try? JSONSerialization.jsonObject(with: Data(result.stdout.utf8)) as? [String: Any] else {
            return nil
        }
        return object["state"] as? String
    }

    // MARK: - Cleanup and close

    /// The task's worktree from its record, for the click's merge: the
    /// script then accepts that worktree also when its local branch has
    /// another name than the pull request's, as for a task made to finish
    /// an existing pull request. Empty for a workspace without a task.
    private func recordedWorktreeArguments(_ workspaceID: UUID) -> [String] {
        guard let taskID = store?.state.workspacesByID[workspaceID]?.taskID,
              let record = sessionRuntimeStore?.taskCoordinator?.records.record(id: taskID),
              record.taskSpaceWorkspaceID == workspaceID,
              let worktree = record.worktree, worktree.isDetached == false, worktree.branch.isEmpty == false else { return [] }
        return ["--worktree", worktree.path, "--worktree-branch", worktree.branch]
    }

    /// Resolve from the task record on each attempt. A saved request may
    /// still name a worktree removed since the request stopped or was saved.
    private func cleanupContext(
        workspaceID: UUID, request: WorkspaceMergeRequest
    ) -> (directory: String, arguments: [String])? {
        guard let taskID = store?.state.workspacesByID[workspaceID]?.taskID else { return (request.repoPath, []) }
        guard let record = sessionRuntimeStore?.taskCoordinator?.records.record(id: taskID),
              record.taskSpaceWorkspaceID == workspaceID else { return nil }
        guard request.requiresAbsentWorktree != true || record.worktree == nil else { return nil }
        guard let worktree = record.worktree,
              worktree.isDetached == false else { return (request.repoPath, []) }
        return (worktree.checkoutRoot, ["--worktree", worktree.path, "--worktree-branch", worktree.branch])
    }

    private func runCleanup(workspaceID: UUID, request: WorkspaceMergeRequest) async {
        let workspaceTitle = store?.state.workspacesByID[workspaceID]?.title ?? "the workspace"
        var running = request
        running.phase = .cleaningUp
        update(workspaceID, running)

        let outcome = await runScript(
            "clean-up", workspaceID: workspaceID, request: request,
            extraArguments: request.requiresAbsentWorktree == true ? ["--expect-absent-worktree"] : []
        )
        let workspaceClosed = store?.state.workspacesByID[workspaceID] == nil
        let pullRequest = "PR #\(request.pullRequest.number)"
        if outcome.status == "cleaned" {
            update(workspaceID, nil)
            report(workspaceID, .cleaned(detail: outcome.detail))
            notify("Cleaned up \(pullRequest)", "\(workspaceTitle): \(outcome.detail)")
        } else if workspaceClosed {
            // The workspace is gone, so its button cannot show what is left.
            update(workspaceID, nil)
            report(workspaceID, .stopped(reason: outcome.detail))
            notify("Cleanup of \(pullRequest) did not finish", "\(workspaceTitle): \(outcome.detail)")
        } else {
            // The script ended without its report, so it decided nothing
            // about the worktree or the workspace; the cause, such as no
            // network, may pass. It checks everything again before its first
            // change, so a later run is as safe as this one.
            if outcome.endedWithoutReport, var retry = nextCleanupRetry(workspaceID, request, problem: outcome.detail) {
                retry.request.phase = .holdingCleanup(until: retry.at)
                update(workspaceID, retry.request)
            } else {
                fail(workspaceID, request, outcome.detail)
            }
            // New work or a changed pull request during the run drops the
            // request instead of offering a retry.
            if let state = store?.state {
                reconcile(state: state)
            }
        }
    }

    private func runClose(workspaceID: UUID, request: WorkspaceMergeRequest) async {
        let workspaceTitle = store?.state.workspacesByID[workspaceID]?.title ?? "the workspace"
        let outcome = await runScript("close", workspaceID: workspaceID, request: request)
        // Nothing is left to wait for, whatever the outcome.
        if requests[workspaceID] == request {
            update(workspaceID, nil)
        }
        let pullRequest = "PR #\(request.pullRequest.number)"
        if outcome.status == "cleaned" {
            notify("Closed \(pullRequest) without merging", "\(workspaceTitle): \(outcome.detail)")
        } else if store?.state.workspacesByID[workspaceID] == nil {
            notify("Closing \(pullRequest) did not finish", "\(workspaceTitle): \(outcome.detail)")
        } else {
            notify("Unable to Close \(pullRequest)", outcome.detail)
        }
    }

    /// Runs the pull request script on one pull request and workspace and
    /// reads what it did.
    private func runScript(
        _ action: String,
        workspaceID: UUID,
        request: WorkspaceMergeRequest,
        extraArguments: [String] = []
    ) async -> ScriptOutcome {
        let outcome: ScriptOutcome
        if let scriptPath, FileManager.default.fileExists(atPath: scriptPath) {
            scriptWorkspaceIDs.insert(workspaceID)
            defer { scriptWorkspaceIDs.remove(workspaceID) }
            let context = action == "clean-up"
                ? cleanupContext(workspaceID: workspaceID, request: request)
                : (directory: request.repoPath, arguments: [String]())
            guard let context else {
                return ScriptOutcome(status: nil, detail: "The task's recorded worktree metadata is unavailable. Cleanup stopped.")
            }
            let releasePreparationArguments = request.releasePreparation == true ? ["--release-preparation"] : []
            let failingChecksArguments = action == "merge" && request.allowsFailingChecks == true
                ? ["--allow-failing-checks"] : []
            let result = await runner.run(
                arguments: [
                    "python3", scriptPath, action,
                    "--pr", String(request.pullRequest.number),
                    "--pr-url", request.pullRequest.url,
                    "--workspace", workspaceID.uuidString,
                    "--repo", context.directory,
                ] + context.arguments + releasePreparationArguments + failingChecksArguments + extraArguments,
                directory: context.directory,
                timeout: Self.scriptTimeout
            )
            outcome = Self.scriptOutcome(from: result)
        } else {
            outcome = ScriptOutcome(status: nil, detail: "The pull request script is missing from this Toastty build.")
        }
        ToasttyLog.info(
            "Workspace pull request script finished",
            category: .terminal,
            metadata: [
                "workspace_id": workspaceID.uuidString,
                "pull_request": String(request.pullRequest.number),
                "action": action,
                "status": outcome.status ?? "none",
                "detail": outcome.detail,
            ]
        )
        return outcome
    }

    struct ScriptOutcome: Equatable {
        /// The script's status: merged, waiting, or refused for a merge;
        /// cleaned, partial, stopped, or skipped for a cleanup or close;
        /// failed, or `nil` when the script printed no report.
        var status: String?
        var detail: String
        /// For a merge, the commit the user accepted.
        var head: String?
        /// For a merge, the target branch accepted with that commit.
        var base: String?
        var mergeCommit: String?
        var mergeTarget: TaskMergeTarget?
        /// The script exited with an error, did not finish in time, or did
        /// not start, for example because `gh` could not reach GitHub.
        var endedWithoutReport = false
    }

    static func scriptOutcome(from result: WorkspaceMergeCommandResult) -> ScriptOutcome {
        guard result.exitCode == 0 else {
            return ScriptOutcome(
                status: nil, detail: "The pull request script failed: \(result.problemSummary)", endedWithoutReport: true
            )
        }
        guard let object = try? JSONSerialization.jsonObject(with: Data(result.stdout.utf8)) as? [String: Any],
              let status = object["status"] as? String else {
            return ScriptOutcome(status: nil, detail: "The pull request script printed no report.")
        }
        let mergeTarget: TaskMergeTarget? = if let base = object["base"] as? String, let releaseBranch = object["releaseBranch"] as? String {
            TaskMergeTarget(baseBranch: base, releaseBranch: releaseBranch)
        } else {
            nil
        }
        return ScriptOutcome(
            status: status, detail: object["detail"] as? String ?? status,
            head: object["head"] as? String, base: object["base"] as? String,
            mergeCommit: object["mergeCommit"] as? String, mergeTarget: mergeTarget
        )
    }

    /// The request to save and the time to run the cleanup again after a
    /// failure that can pass, or `nil` when no retry is left.
    private func nextCleanupRetry(
        _ workspaceID: UUID, _ request: WorkspaceMergeRequest, problem: String
    ) -> (request: WorkspaceMergeRequest, at: Date)? {
        let retries = request.cleanupRetries ?? 0
        guard retries < cleanupRetryDelays.count else { return nil }
        let at = now().addingTimeInterval(cleanupRetryDelays[retries])
        var next = request
        next.cleanupRetries = retries + 1
        ToasttyLog.warning(
            "Workspace cleanup failed and will run again",
            category: .terminal,
            metadata: [
                "workspace_id": workspaceID.uuidString,
                "pull_request": String(request.pullRequest.number),
                "retry": String(retries + 1),
                "at": ISO8601DateFormatter().string(from: at),
                "problem": problem,
            ]
        )
        return (next, at)
    }

    private func fail(_ workspaceID: UUID, _ request: WorkspaceMergeRequest, _ reason: String) {
        var failed = request
        failed.phase = .failed(reason: reason)
        update(workspaceID, failed)
        report(workspaceID, .stopped(reason: reason))
    }

    // MARK: - Persistence

    private func saveRequests() {
        guard let userDefaults else { return }
        let saved = Dictionary(uniqueKeysWithValues: requests.compactMap { workspaceID, request in
            request.persisted.map { (workspaceID.uuidString, $0) }
        })
        if saved.isEmpty {
            userDefaults.removeObject(forKey: Self.persistenceKey)
        } else if let data = try? JSONEncoder().encode(saved) {
            userDefaults.set(data, forKey: Self.persistenceKey)
        }
    }

    private static func loadRequests(userDefaults: UserDefaults?) -> [UUID: WorkspaceMergeRequest] {
        guard let data = userDefaults?.data(forKey: persistenceKey),
              let saved = try? JSONDecoder().decode([String: WorkspaceMergeRequest].self, from: data) else {
            return [:]
        }
        var requests: [UUID: WorkspaceMergeRequest] = [:]
        for (key, request) in saved {
            guard let workspaceID = UUID(uuidString: key) else { continue }
            requests[workspaceID] = request.persisted
        }
        return requests
    }

    private static func phaseName(_ phase: WorkspaceMergeRequest.Phase) -> String {
        switch phase {
        case .merging(let thenCleanUp): return thenCleanUp ? "merging_then_clean_up" : "merging"
        case .awaitingChecks(_, let thenCleanUp): return thenCleanUp ? "awaiting_checks_then_clean_up" : "awaiting_checks"
        case .awaitingMerge: return "awaiting_merge"
        case .holdingCleanup: return "holding_cleanup"
        case .cleaningUp: return "cleaning_up"
        case .failed: return "failed"
        case .closing: return "closing"
        }
    }

    static func sendNotification(title: String, body: String) {
        Task {
            await SystemNotificationSender.send(title: title, body: body, workspaceID: nil, panelID: nil)
        }
    }

    /// Shows a failure in an app-modal alert with an OK button, and returns
    /// at once. The alert opens in its turn in `ModalDialogQueue`, so it
    /// keeps main-actor work running and waits for an alert that shows.
    static func presentAlert(title: String, message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")
        ModalDialogQueue.show(alert)
    }
}
