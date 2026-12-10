import CoreState
import Foundation

/// Why Toastty could not read a pull request with `gh`, sorted by what the
/// user does about it.
enum PullRequestLookupProblem: Equatable {
    /// `gh` is not installed, or not on the login shell's PATH.
    case ghMissing
    /// `gh` has no usable GitHub login.
    case notSignedIn
    /// Another failure, with `gh`'s last line or Toastty's reason.
    case other(String)

    /// `env` exits 127 when it cannot find `gh`. `gh` exits 4 when it needs
    /// a login, and names `gh auth login` when GitHub refuses its token.
    init(_ result: WorkspaceMergeCommandResult) {
        if result.exitCode == 127 {
            self = .ghMissing
        } else if result.exitCode == 4 || result.stderr.contains("gh auth login") {
            self = .notSignedIn
        } else {
            self = .other(result.problemSummary)
        }
    }

    /// Whether every request fails the same way until the user acts, so
    /// asking again with fewer fields cannot help.
    var failsEveryRequest: Bool {
        switch self {
        case .ghMissing, .notSignedIn: true
        case .other: false
        }
    }
}

/// GitHub's last answer for each task pull request, so a task's stage can be
/// worked out without waiting on `gh`. It only reports what it sees: merges
/// are still run, and cleaned up after, by `WorkspaceMergeCoordinator`.
///
/// Requests for the same pull request are merged into one, and an answer to
/// a request that started before the cached one is dropped, so a slow
/// answer cannot replace a newer state.
@MainActor
final class PullRequestStateCache: ObservableObject {
    struct Entry: Equatable {
        /// The last good answer for `task get` and alerts. Missing readiness
        /// fields keep the last reported checks for the same head commit.
        var answer: TaskPullRequestState?
        /// Distinguishes a fresh readiness answer from inherited check history.
        var readinessWasReported = false
        /// The last known readiness and its head, used only during a short
        /// grace period for that same commit.
        var knownState: TaskPullRequestState?
        var knownAt: Date?
        /// When the request behind `answer` started.
        var answeredAt: Date?
        /// Includes failed requests, so failures cannot cause a tight retry loop.
        var requestedAt: Date?
        var lastError: String?
        /// Why the last request failed, while `lastError` is set.
        var lookupProblem: PullRequestLookupProblem?
        /// Requests that failed since the last answer; see
        /// `failedRefreshInterval(failures:)`.
        var failureCount = 0

        /// The entry without the times of its requests. `state(for:)` and
        /// `answer(for:)` can give another answer only when this part
        /// changes, or when a grace period ends; see `resolved(_:at:)`.
        fileprivate var withoutRequestTimes: Entry {
            var entry = self
            entry.knownAt = nil
            entry.answeredAt = nil
            entry.requestedAt = nil
            entry.failureCount = 0
            return entry
        }
    }

    static let requestTimeout: TimeInterval = 30
    static let settledRefreshInterval: TimeInterval = 120
    static let pendingRefreshInterval: TimeInterval = 15
    static let mergeabilityGracePeriod: TimeInterval = 30
    nonisolated static let viewFields = "state,isDraft,headRefOid,mergeCommit,baseRefName"
    /// Also whether the pull request is ready to merge, for the Merge
    /// button. `statusCheckRollup` only tells failing checks from running
    /// ones, but a token that cannot read checks fails the whole request, so
    /// a failed request asks again with `viewFields`.
    nonisolated static let readinessViewFields = viewFields + ",mergeStateStatus,reviewDecision,statusCheckRollup"
    /// A check run still queued this long after GitHub created it has no
    /// runner that will start it, such as a fork's copy of an upstream
    /// workflow for a runner that only the upstream has. It does not count
    /// as running, so the Merge button is offered. The merge script stops
    /// waiting for it after the same time (`QUEUED_CHECK_LIMIT` in
    /// `workspace-pull-request.py`).
    nonisolated static let queuedCheckLimit: TimeInterval = 60 * 60

    #if os(Linux)
    /// Stored, as Combine synthesizes it on macOS. The class has no
    /// `@Published` property, and OpenCombine then returns a new publisher
    /// on each read, so `setEntry`'s publishes would reach no subscriber.
    nonisolated(unsafe) let objectWillChange = ObservableObjectPublisher()
    #endif

    /// Not `@Published`: GitHub is asked again every 15 seconds to two
    /// minutes for each pull request, and an answer that repeats the last
    /// one changes only the times of the request. `setEntry` publishes when
    /// the change can show.
    private(set) var entries: [String: Entry] = [:]
    /// Counts the publishes of `setEntry`.
    private var publishedChangeCount = 0
    /// The first moment at which a grace period that ran at the last
    /// publish ends. From then on, views show a readiness that ended.
    private var publishedGraceEndsAt: Date?
    /// The count that `stateRevision` last returned, when it was worked
    /// out, and the first moment at which a grace period that ran then ends.
    private var stateRevisionCount = 0
    private var stateRevisionSeenChanges = 0
    private var stateRevisionReadAt: Date?
    private var stateRevisionEndsAt: Date?
    /// Called with each answer that changes the cache.
    var answerObserver: ((WorkspacePullRequestLink, TaskPullRequestState) -> Void)?

    private let runner: any WorkspaceMergeCommandRunning
    private let directory: String
    private let now: () -> Date
    private var inFlight: [String: Task<Void, Never>] = [:]

    init(
        runner: any WorkspaceMergeCommandRunning,
        directory: String = NSHomeDirectory(),
        now: @escaping () -> Date = Date.init
    ) {
        self.runner = runner
        self.directory = directory
        self.now = now
    }

    func state(for link: WorkspacePullRequestLink) -> TaskPullRequestState? {
        entries[link.url].flatMap { Self.resolved($0, at: now()).state }
    }

    /// Why GitHub has not answered for this pull request: set while the
    /// cache has no answer for it and the last request failed.
    func lookupProblem(for link: WorkspacePullRequestLink) -> PullRequestLookupProblem? {
        guard let entry = entries[link.url], entry.answer == nil, entry.lastError != nil else { return nil }
        return entry.lookupProblem
    }

    /// How long a pull request whose requests keep failing waits before
    /// the next one: 15 seconds after the first failure, then twice as long
    /// after each further one, up to the two minutes of a settled answer.
    /// Without `gh`, or without its login, each request fails at once.
    static func failedRefreshInterval(failures: Int) -> TimeInterval {
        let doublings = Double(min(max(failures - 1, 0), 8))
        return min(pendingRefreshInterval * pow(2, doublings), settledRefreshInterval)
    }

    /// The state an entry gives at `time`, and the moment at which that
    /// answer changes with the time alone: the end of a grace period that
    /// runs at `time`.
    private static func resolved(_ entry: Entry, at time: Date) -> (state: TaskPullRequestState?, changesAt: Date?) {
        guard var state = entry.answer else { return (nil, nil) }
        guard state.state == .open else { return (state, nil) }
        if entry.readinessWasReported == false { state.mergeability = nil }
        if state.mergeability?.isKnown == true, entry.lastError == nil { return (state, nil) }
        if let head = state.headSHA, let known = entry.knownState, known.headSHA == head,
           let knownAt = entry.knownAt, time.timeIntervalSince(knownAt) < Self.mergeabilityGracePeriod {
            state.mergeability = known.mergeability
            return (state, knownAt.addingTimeInterval(Self.mergeabilityGracePeriod))
        } else if entry.lastError != nil {
            // Keep the PR's lifecycle state, but stop presenting old readiness
            // as current after the grace period.
            state.mergeability = nil
        }
        return (state, nil)
    }

    /// A number that changes whenever `state(for:)` or `answer(for:)` can
    /// give another answer than at the last read of this number: after a
    /// change of an entry that can show, and after a grace period ended.
    /// Equal numbers mean equal answers for every link. A reader that keeps
    /// what it derived from the answers reads the number at each use.
    var stateRevision: Int {
        let time = now()
        let graceEnded = stateRevisionEndsAt.map { time >= $0 } ?? false
        // A clock that moved back can put the time inside a grace period
        // that had ended.
        let clockMovedBack = stateRevisionReadAt.map { time < $0 } ?? false
        if graceEnded || clockMovedBack || stateRevisionSeenChanges != publishedChangeCount {
            stateRevisionCount &+= 1
            stateRevisionSeenChanges = publishedChangeCount
            stateRevisionReadAt = time
            stateRevisionEndsAt = entries.values.compactMap { Self.resolved($0, at: time).changesAt }.min()
        }
        return stateRevisionCount
    }

    /// Stores an entry. It publishes, before the change as `@Published`
    /// does, when the change can show. An entry that only gets new request
    /// times publishes nothing, except once after a grace period ended:
    /// views drew the readiness that ended, and nothing else tells them.
    private func setEntry(_ entry: Entry, for url: String) {
        let time = now()
        let graceEnded = publishedGraceEndsAt.map { time >= $0 } ?? false
        let publishes = graceEnded || entries[url]?.withoutRequestTimes != entry.withoutRequestTimes
        if publishes { objectWillChange.send() }
        entries[url] = entry
        if publishes {
            publishedChangeCount &+= 1
            publishedGraceEndsAt = entries.values.compactMap { Self.resolved($0, at: time).changesAt }.min()
        }
    }

    /// The last reported checks for this head, without the Merge button's
    /// smoothing. A field-limited reply is not evidence that checks cleared.
    func answer(for link: WorkspacePullRequestLink) -> TaskPullRequestState? {
        entries[link.url]?.answer
    }

    /// Called by the board's 15 second tick. Settled PRs need fewer requests;
    /// pending, unknown and failed answers are retried on the next tick.
    @discardableResult
    func refreshIfNeeded(_ link: WorkspacePullRequestLink) -> Task<Void, Never>? {
        if var entry = entries[link.url], let knownAt = entry.knownAt,
           now().timeIntervalSince(knownAt) >= Self.mergeabilityGracePeriod {
            // Publish expiry even if a slow request is still in flight, so
            // views stop displaying the previous readiness on this tick.
            entry.knownState = nil
            entry.knownAt = nil
            setEntry(entry, for: link.url)
        }
        let entry = entries[link.url]
        let answer = entry?.answer
        let needsFrequentRefresh = entry?.lastError != nil || answer == nil
            || (answer?.state == .open && (entry?.readinessWasReported != true
                || answer?.mergeability?.isKnown != true || answer?.mergeability?.checks == .running))
        let interval = if let entry, entry.lastError != nil {
            Self.failedRefreshInterval(failures: entry.failureCount)
        } else {
            needsFrequentRefresh ? Self.pendingRefreshInterval : Self.settledRefreshInterval
        }
        if let requestedAt = entry?.requestedAt, now().timeIntervalSince(requestedAt) < interval {
            return nil
        }
        return refresh(link)
    }

    /// Whether a request for this pull request is running.
    func isRefreshing(_ link: WorkspacePullRequestLink) -> Bool {
        inFlight[link.url] != nil
    }

    /// Asks GitHub again, unless a request for this pull request is running.
    @discardableResult
    func refresh(_ link: WorkspacePullRequestLink) -> Task<Void, Never> {
        if let running = inFlight[link.url] {
            return running
        }
        let startedAt = now()
        let task = Task { [weak self, runner, directory] in
            // `gh pr view` with a full URL needs no checkout.
            var result = await runner.run(
                arguments: ["gh", "pr", "view", link.url, "--json", Self.readinessViewFields],
                directory: directory,
                timeout: Self.requestTimeout
            )
            // A token that cannot read checks fails the whole request, so
            // fewer fields can still work. Without `gh` or its login, no
            // request can.
            if result.exitCode != 0, PullRequestLookupProblem(result).failsEveryRequest == false {
                result = await runner.run(
                    arguments: ["gh", "pr", "view", link.url, "--json", Self.viewFields],
                    directory: directory,
                    timeout: Self.requestTimeout
                )
            }
            guard let self else { return }
            defer { self.inFlight[link.url] = nil }
            if var state = Self.state(from: result, at: startedAt) {
                if state.state == .merged,
                   let object = try? JSONSerialization.jsonObject(with: Data(result.stdout.utf8)) as? [String: Any],
                   let base = object["baseRefName"] as? String, base.isEmpty == false {
                    let repository = await runner.run(
                        arguments: ["gh", "repo", "view", link.repository, "--json", "defaultBranchRef"],
                        directory: directory,
                        timeout: Self.requestTimeout
                    )
                    if repository.exitCode == 0,
                       let info = try? JSONSerialization.jsonObject(with: Data(repository.stdout.utf8)) as? [String: Any],
                       let branch = (info["defaultBranchRef"] as? [String: Any])?["name"] as? String,
                       branch.isEmpty == false {
                        state.mergeTarget = TaskMergeTarget(baseBranch: base, releaseBranch: branch)
                    }
                }
                self.store(state, for: link, observedAt: startedAt)
            } else {
                var entry = self.entries[link.url] ?? Entry()
                if let answeredAt = entry.answeredAt, answeredAt > startedAt { return }
                entry.requestedAt = startedAt
                entry.lastError = result.problemSummary
                entry.lookupProblem = PullRequestLookupProblem(result)
                entry.failureCount += 1
                self.setEntry(entry, for: link.url)
            }
        }
        inFlight[link.url] = task
        return task
    }

    /// Records an answer, from this cache or from another caller that asked
    /// GitHub, such as the merge coordinator.
    func store(_ state: TaskPullRequestState, for link: WorkspacePullRequestLink, observedAt: Date) {
        let previous = self.state(for: link)
        var entry = entries[link.url] ?? Entry()
        if let answeredAt = entry.answeredAt, answeredAt > observedAt {
            return
        }
        var answer = state
        if answer.state == .merged, answer.mergeTarget == nil, entry.answer?.state == .merged {
            answer.mergeTarget = entry.answer?.mergeTarget
        }
        if answer.mergeability == nil, let head = answer.headSHA,
           let last = entry.answer, last.headSHA == head {
            answer.mergeability = last.mergeability
        }
        entry.answer = answer
        entry.readinessWasReported = state.mergeability != nil
        if state.state == .open, state.mergeability?.isKnown == true {
            entry.knownState = state
            entry.knownAt = observedAt
        } else if state.state != .open || state.headSHA == nil || entry.knownState?.headSHA != state.headSHA {
            entry.knownState = nil
            entry.knownAt = nil
        }
        entry.answeredAt = observedAt
        entry.requestedAt = max(entry.requestedAt ?? observedAt, observedAt)
        entry.lastError = nil
        entry.lookupProblem = nil
        entry.failureCount = 0
        setEntry(entry, for: link.url)
        if let state = self.state(for: link), previous != state {
            answerObserver?(link, state)
        }
    }

    /// Reads `gh pr view --json` with `viewFields` or `readinessViewFields`,
    /// which GitHub answered at about `now`.
    nonisolated static func state(from result: WorkspaceMergeCommandResult, at now: Date = Date()) -> TaskPullRequestState? {
        guard result.exitCode == 0,
              let object = try? JSONSerialization.jsonObject(with: Data(result.stdout.utf8)) as? [String: Any],
              let rawState = object["state"] as? String,
              let state = TaskPullRequestState.State(rawValue: rawState.lowercased()) else {
            return nil
        }
        let mergeCommit = (object["mergeCommit"] as? [String: Any])?["oid"] as? String
        return TaskPullRequestState(
            state: state,
            isDraft: object["isDraft"] as? Bool ?? false,
            headSHA: object["headRefOid"] as? String,
            mergeCommit: mergeCommit,
            mergeability: mergeability(from: object, at: now)
        )
    }

    /// `nil` when the answer has no `mergeStateStatus`. A value this build
    /// does not know reads as unknown, so it never blocks the Merge button.
    private nonisolated static func mergeability(from object: [String: Any], at now: Date) -> PullRequestMergeability? {
        guard let rawMergeState = object["mergeStateStatus"] as? String else { return nil }
        let rawReview = (object["reviewDecision"] as? String)?.lowercased() ?? ""
        return PullRequestMergeability(
            mergeState: PullRequestMergeability.MergeState(rawValue: rawMergeState.lowercased()) ?? .unknown,
            checks: checks(from: object["statusCheckRollup"] as? [[String: Any]] ?? [], at: now),
            reviewDecision: PullRequestMergeability.ReviewDecision(rawValue: rawReview)
        )
    }

    /// Any check that finished without passing fails the rollup; otherwise
    /// any unfinished one keeps it running, unless it has stayed queued past
    /// `queuedCheckLimit`. Entries are check runs (`status`, `conclusion`)
    /// or commit statuses (`state`).
    private nonisolated static func checks(from rollup: [[String: Any]], at now: Date) -> PullRequestMergeability.Checks? {
        guard rollup.isEmpty == false else { return nil }
        let passed: Set<String> = ["SUCCESS", "NEUTRAL", "SKIPPED"]
        var isRunning = false
        for check in rollup {
            if let state = check["state"] as? String {
                if state == "PENDING" || state == "EXPECTED" {
                    isRunning = true
                } else if state != "SUCCESS" {
                    return .failing
                }
            } else if (check["status"] as? String) != "COMPLETED" {
                if neverStarted(check, at: now) == false {
                    isRunning = true
                }
            } else if passed.contains(check["conclusion"] as? String ?? "") == false {
                return .failing
            }
        }
        return isRunning ? .running : .passing
    }

    /// Whether a check run has stayed queued past `queuedCheckLimit`. GitHub
    /// sets `startedAt` when it creates the check run, and creates an
    /// Actions job's check run only once the jobs it needs have finished,
    /// so this is the time it has waited for a runner. `gh` writes a
    /// missing time as Go's zero time, 0001-01-01.
    private nonisolated static func neverStarted(_ check: [String: Any], at now: Date) -> Bool {
        guard (check["status"] as? String) == "QUEUED",
              let text = check["startedAt"] as? String, text.hasPrefix("0001-01-01") == false,
              let created = ISO8601DateFormatter().date(from: text) else {
            return false
        }
        return now.timeIntervalSince(created) > queuedCheckLimit
    }
}
