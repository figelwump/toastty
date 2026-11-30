import CoreState
import Foundation
import RemoteProtocol

/// Decides when a task's phone alert fires: when its stage settles into
/// Needs you for a reason that has an alert.
///
/// A task with the production-down mark (`TaskCritical`) gets a production
/// alert in place of its normal one: when a new mark settles, and each time
/// the task starts to wait for the user. The mark settles on its own,
/// apart from the stage, so a stage that keeps changing cannot hold it
/// back. When the mark clears while the task goes on, the service is back
/// up. A task that is Done or archived loses its mark too; that says
/// nothing about the service, so it sends nothing.
///
/// It samples the stages the task board works out, about once a second. A
/// new stage counts only after it holds for `settleInterval`, so a stage
/// that flips back quickly, such as a status at a tool boundary, sends
/// nothing. The first sample only records, so tasks that already waited
/// when sampling started, such as after a relaunch, send nothing.
struct TaskAlertDetector {
    static let defaultSettleInterval: TimeInterval = 3

    /// One task's sample.
    struct Observation: Equatable {
        var stage: TaskStage
        /// An accepted merge is under way: the agent checks it, or Toastty
        /// merges or waits for checks.
        var isMerging: Bool
        /// When Toastty's last merge of the pull request stopped without
        /// merging (`TaskRecord.mergeFailure`). It stays until a new merge
        /// starts.
        var mergeFailedAt: Date? = nil
        /// The user cancelled the last accepted merge.
        var isMergeCancelled = false
        /// The task's critical level, while it has the production-down mark.
        var critical: TaskCritical? = nil
        /// The task is marked Done or archived. Its stage can still be Needs
        /// you, such as when the cleanup after an archive stopped.
        var isClosed = false

        var mark: Mark? { critical.map { Mark(service: $0.service, since: $0.since) } }

        /// What a change is measured on. A reason's text, such as a setup
        /// error, is not part of it. A recorded merge failure is, so a merge
        /// that fails at once without changing the stage still counts.
        fileprivate var key: Key {
            var attention: String?
            if case .needsYou(let reason) = stage { attention = reason.name }
            return Key(group: stage.group, attention: attention, isMerging: isMerging, mergeFailedAt: mergeFailedAt)
        }
    }

    fileprivate struct Key: Equatable {
        var group: TaskStage.Group
        var attention: String?
        var isMerging: Bool
        var mergeFailedAt: Date?
    }

    /// One outage: the service in the mark and when the mark was set.
    /// Setting the mark again for the same service keeps its time, so a
    /// mark that was cleared and set again is a new outage.
    struct Mark: Equatable {
        var service: String
        var since: Date
    }

    struct Trigger: Equatable {
        var taskID: UUID
        var reason: RemotePushTaskAlertReason
        /// For `productionDown`: the task's normal alert at this point, which
        /// a relay without production alerts gets instead.
        var normal: RemotePushTaskAlertReason? = nil
    }

    private var settled: [UUID: Observation]?
    private var candidates: [UUID: (key: Key, since: Date)] = [:]
    /// Tasks seen merging since their last settled stage. A merge that ends
    /// before it settles, such as one that fails at once, still counts.
    private var mergeAttempts: Set<UUID> = []
    /// The recorded merge failure each task last settled into Needs you
    /// with. A failure recorded while the agent still worked is reported
    /// when the task then needs the user, and only once.
    private var reportedMergeFailures: [UUID: Date] = [:]
    /// The mark each task last settled into, and a new one that has not
    /// held for the settle window yet.
    private var settledMarks: [UUID: Mark] = [:]
    private var markCandidates: [UUID: (mark: Mark?, since: Date)] = [:]

    var isPrimed: Bool { settled != nil }

    /// The stage the task last settled into.
    func settledStage(of taskID: UUID) -> TaskStage? {
        settled?[taskID]?.stage
    }

    mutating func reset() {
        settled = nil
        candidates = [:]
        mergeAttempts = []
        reportedMergeFailures = [:]
        settledMarks = [:]
        markCandidates = [:]
    }

    mutating func observe(
        _ current: [UUID: Observation],
        now: Date,
        settleInterval: TimeInterval = defaultSettleInterval
    ) -> [Trigger] {
        guard var settled else {
            self.settled = current
            candidates = [:]
            reportedMergeFailures = current.compactMapValues(\.mergeFailedAt)
            settledMarks = current.compactMapValues(\.mark)
            markCandidates = [:]
            // A critical task that waits for the user when sampling starts,
            // such as after a relaunch, still alerts: an outage must not go
            // quiet because the Mac restarted.
            return current
                .filter { $0.value.critical != nil && $0.value.stage.needsUser }
                .sorted { $0.key.uuidString < $1.key.uuidString }
                .map { Trigger(taskID: $0.key, reason: .productionDown, normal: Self.reason($0.value.stage, merge: .none)) }
        }
        var triggers: [Trigger] = []
        for (id, observation) in current.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
            triggers += observeStage(id, observation, settled: &settled, now: now, settleInterval: settleInterval)
            triggers += observeMark(id, observation, settledStage: settled[id]?.stage, now: now, settleInterval: settleInterval)
        }
        for id in settled.keys where current[id] == nil {
            settled[id] = nil
            candidates[id] = nil
            mergeAttempts.remove(id)
            reportedMergeFailures[id] = nil
            settledMarks[id] = nil
            markCandidates[id] = nil
        }
        self.settled = settled
        return triggers
    }

    /// The alerts of a task whose stage settles in this sample.
    private mutating func observeStage(
        _ id: UUID, _ observation: Observation, settled: inout [UUID: Observation], now: Date, settleInterval: TimeInterval
    ) -> [Trigger] {
        guard let previous = settled[id] else {
            // A new task: what it is now counts as a change from nothing.
            settled[id] = observation
            return settle(id, observation, previous: nil, mergeEnded: false)
        }
        let key = observation.key
        if observation.isMerging { mergeAttempts.insert(id) }
        // A merge that started and ended between settled samples comes
        // back to the same stage: its outcome is still a change.
        let unsettledMergeEnded = mergeAttempts.contains(id) && observation.isMerging == false
            && previous.isMerging == false
        if previous.key == key, unsettledMergeEnded == false {
            candidates[id] = nil
            settled[id] = observation
            return []
        }
        if let candidate = candidates[id], candidate.key == key {
            guard now.timeIntervalSince(candidate.since) >= settleInterval else { return [] }
        } else if settleInterval > 0 {
            candidates[id] = (key, now)
            return []
        }
        candidates[id] = nil
        settled[id] = observation
        let mergeEnded = (previous.isMerging || mergeAttempts.contains(id)) && observation.isMerging == false
        if observation.isMerging == false { mergeAttempts.remove(id) }
        return settle(id, observation, previous: previous, mergeEnded: mergeEnded)
    }

    /// The alerts a task that settled into `observation` from `previous`
    /// sends. `mergeEnded` says an accepted merge was under way just before.
    /// A critical task that starts to wait sends its production alert in
    /// place of the normal one, and that alert also announces its mark.
    private mutating func settle(
        _ id: UUID, _ observation: Observation, previous: Observation?, mergeEnded: Bool
    ) -> [Trigger] {
        let normal = normalReason(id, observation, mergeEnded: mergeEnded)
        guard let mark = observation.mark else {
            return normal.map { [Trigger(taskID: id, reason: $0)] } ?? []
        }
        guard observation.stage.needsUser, previous?.stage.needsUser != true else { return [] }
        settledMarks[id] = mark
        markCandidates[id] = nil
        return [Trigger(taskID: id, reason: .productionDown, normal: normal)]
    }

    /// The alert of a task whose production-down mark settles in this
    /// sample: a new outage, or the service back up.
    private mutating func observeMark(
        _ id: UUID, _ observation: Observation, settledStage: TaskStage?, now: Date, settleInterval: TimeInterval
    ) -> [Trigger] {
        let mark = observation.mark
        let previous = settledMarks[id]
        guard mark != previous else {
            markCandidates[id] = nil
            return []
        }
        if let candidate = markCandidates[id], candidate.mark == mark {
            guard now.timeIntervalSince(candidate.since) >= settleInterval else { return [] }
        } else if settleInterval > 0 {
            markCandidates[id] = (mark, now)
            return []
        }
        markCandidates[id] = nil
        settledMarks[id] = mark
        if mark != nil {
            return [Trigger(
                taskID: id, reason: .productionDown, normal: settledStage.flatMap { Self.reason($0, merge: .none) }
            )]
        }
        // Done or archived clears the mark without the service coming back.
        guard observation.isClosed == false, observation.stage.isFinished == false else { return [] }
        return [Trigger(taskID: id, reason: .productionUp)]
    }

    /// The normal alert a task that settled into `observation` sends, if any.
    private mutating func normalReason(_ id: UUID, _ observation: Observation, mergeEnded: Bool) -> RemotePushTaskAlertReason? {
        guard case .needsYou = observation.stage else { return nil }
        let failure = observation.mergeFailedAt
        let isNewFailure = failure != nil && failure != reportedMergeFailures[id]
        reportedMergeFailures[id] = failure
        let merge: MergeOutcome = if isNewFailure {
            .stopped
        } else if mergeEnded {
            // A merge skill that stopped on a blocker ends its turn without
            // a recorded failure. A merge the user cancelled is their own.
            observation.isMergeCancelled ? .cancelled : .stopped
        } else {
            .none
        }
        return Self.reason(observation.stage, merge: merge)
    }

    enum MergeOutcome {
        case none
        case stopped
        case cancelled
    }

    /// The alert for a task that settled into `stage`. The session's own
    /// alerts cover a finished turn and an approval, and the user is at hand
    /// for the rest of Needs you: a task they just created that waits for a
    /// workspace, a task space they closed, or a merge they cancelled.
    static func reason(_ stage: TaskStage, merge: MergeOutcome) -> RemotePushTaskAlertReason? {
        guard case .needsYou(let attention) = stage else { return nil }
        switch attention {
        case .awaitingReply: return .question
        case .setupFailed: return .setupFailed
        case .moveFailed: return .moveFailed
        case .cleanupStopped: return .cleanupStopped
        case .review, .readyForReview, .agentFinished, .agentError:
            switch (merge, attention) {
            case (.stopped, _): return .mergeStopped
            case (.cancelled, _): return nil
            case (.none, .review), (.none, .readyForReview): return .review
            case (.none, _): return nil
            }
        case .pickWorkspace, .taskSpaceClosed, .agentNeedsInput, .startWaitsInTerminal:
            return nil
        }
    }
}

/// Plans the task alerts a Mac sends to paired phones, and which session
/// alerts they replace.
///
/// A session that finishes a turn in a task space holds its "Ready" alert
/// for `sessionHold`. When its task settles into Needs you for a reason
/// with an alert in that time, the task alert replaces the held alert, so
/// one event sends one alert. Otherwise the held alert goes out as before.
/// A finished turn asks GitHub about the task's pull request, and its answer
/// can turn the task into a review: while that answer is outstanding, and
/// for a settle window after it, the alert stays held, up to `maximumHold`.
@MainActor
final class RemoteTaskAlerts {
    struct Timing {
        /// `nil` turns the automatic pass off, for tests that call `pass`.
        var passInterval: Duration? = .seconds(1)
        /// Lets workspaces and agent sessions restore before the first sample
        /// after sampling starts, so a task space that is still opening does
        /// not count as a change.
        var startupDelay: TimeInterval = 10
        var settleInterval: TimeInterval = TaskAlertDetector.defaultSettleInterval
        var sessionHold: TimeInterval = 8
        /// `gh pr view` can take two 30-second attempts.
        var maximumHold: TimeInterval = 75
        /// A critical task that waits for the user gets its production alert
        /// again this long after the last one, up to `maximumRepeats` times
        /// for each outage.
        var repeatInterval: TimeInterval = 600
        var maximumRepeats = 3
    }

    /// A task alert, with the session alerts it replaces. A relay that
    /// predates task alerts refuses it; the replaced alerts then go out.
    struct TaskAlert: Equatable {
        var notification: RemotePushTaskNotification
        var replaced: [RemotePushSessionNotification]
        /// What a relay that predates production alerts gets in place of
        /// one: the task's normal alert for its stage, when it has one.
        var fallback: RemotePushTaskNotification? = nil
    }

    enum Delivery: Equatable {
        case task(TaskAlert)
        /// A held session alert that no task alert replaced.
        case session(RemotePushSessionNotification)

        /// A production alert goes out also while the user uses the Mac.
        var goesOutWhileMacInUse: Bool {
            if case .task(let alert) = self { return alert.notification.reason.isProduction }
            return false
        }
    }

    /// An outage this Mac sent a production-down alert for.
    private struct Outage {
        var mark: TaskAlertDetector.Mark
        var lastAlertAt: Date
        var repeats: Int
    }

    let timing: Timing
    private let now: () -> Date
    private var detector = TaskAlertDetector()
    private var startedAt: Date?
    private typealias HeldAlert = (notification: RemotePushSessionNotification, at: Date)
    private var held: [UUID: [HeldAlert]] = [:]
    /// When each task with a held alert last waited for a pull request answer.
    private var pullRequestPendingAt: [UUID: Date] = [:]
    private var outages: [UUID: Outage] = [:]
    /// The marks tasks had when sampling started, before the startup delay.
    /// A mark set during the delay is new and alerts; these do not.
    private var restoredMarks: [UUID: TaskAlertDetector.Mark]?

    init(timing: Timing = Timing(), now: @escaping () -> Date = Date.init) {
        self.timing = timing
        self.now = now
    }

    var hasHeldAlerts: Bool { held.isEmpty == false }

    /// Holds a finished turn's alert for the task whose task space the
    /// session runs in.
    func hold(_ notification: RemotePushSessionNotification, taskID: UUID) {
        held[taskID, default: []].append((notification, now()))
    }

    /// Forgets the baseline and held alerts, as when the last phone grant
    /// goes away. The next pass records again and sends nothing.
    func reset() {
        detector.reset()
        startedAt = nil
        held = [:]
        pullRequestPendingAt = [:]
        outages = [:]
        restoredMarks = nil
    }

    /// One sample of the task board. `conversationID` finds the task's own
    /// agent session, which a tap opens; without one, the tap opens the
    /// session whose alert the task alert replaced. `isAwaitingPullRequest`
    /// says whether GitHub's answer about the task's pull request is
    /// outstanding.
    func pass(
        items: [TaskBoardItem],
        isAwaitingPullRequest: (TaskBoardItem) -> Bool = { _ in false },
        conversationID: (TaskBoardItem) -> RemoteConversationID?
    ) -> [Delivery] {
        let at = now()
        if self.startedAt == nil {
            restoredMarks = Dictionary(
                items.compactMap { item in item.record.flatMap { record in item.critical.map { (record.id, $0) } } },
                uniquingKeysWith: { first, _ in first }
            ).mapValues { TaskAlertDetector.Mark(service: $0.service, since: $0.since) }
        }
        let startedAt = self.startedAt ?? at
        self.startedAt = startedAt
        var deliveries: [Delivery] = []
        if at.timeIntervalSince(startedAt) >= timing.startupDelay {
            var observations: [UUID: TaskAlertDetector.Observation] = [:]
            var itemsByID: [UUID: TaskBoardItem] = [:]
            for item in items {
                guard let record = item.record else { continue }
                let id = record.id
                observations[id] = .init(
                    stage: item.stage,
                    isMerging: item.merge != nil,
                    mergeFailedAt: record.mergeFailure?.at,
                    isMergeCancelled: record.mergeCancelledAt != nil,
                    critical: item.critical,
                    isClosed: record.doneAt != nil || record.archivedAt != nil
                )
                itemsByID[id] = item
            }
            let wasPrimed = detector.isPrimed
            var triggers = detector.observe(observations, now: at, settleInterval: timing.settleInterval)
            if wasPrimed == false {
                // The first sample takes the marks it finds as known. One set
                // during the startup delay is new: announce it, as a mark
                // that settles later would be.
                let announced = Set(triggers.map(\.taskID))
                for (id, observation) in observations.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
                    guard let mark = observation.mark, announced.contains(id) == false,
                          restoredMarks?[id] != mark else { continue }
                    triggers.append(.init(taskID: id, reason: .productionDown))
                }
                restoredMarks = nil
            }
            for trigger in triggers {
                guard let item = itemsByID[trigger.taskID], let record = item.record else { continue }
                if trigger.reason == .productionUp {
                    // Only an outage this Mac alerted about gets "Back up".
                    guard let outage = outages.removeValue(forKey: record.id) else { continue }
                    deliveries.append(.task(TaskAlert(
                        notification: RemotePushTaskNotification(
                            eventID: UUID(), taskID: record.id, conversationID: conversationID(item),
                            reason: .productionUp, taskTitle: item.title, service: outage.mark.service,
                            downMinutes: Self.minutes(from: outage.mark.since, to: at)
                        ),
                        replaced: []
                    )))
                    continue
                }
                let replaced = (held.removeValue(forKey: trigger.taskID) ?? []).map(\.notification)
                pullRequestPendingAt[trigger.taskID] = nil
                let conversation = conversationID(item) ?? replaced.last?.conversationID
                if trigger.reason == .productionDown {
                    guard let critical = item.critical else { continue }
                    let mark = TaskAlertDetector.Mark(service: critical.service, since: critical.since)
                    let earlier = outages[record.id].flatMap { $0.mark == mark ? $0.repeats : nil }
                    outages[record.id] = Outage(mark: mark, lastAlertAt: at, repeats: earlier ?? 0)
                    deliveries.append(.task(productionDown(
                        item, record, critical, stage: item.stage, downMinutes: nil, normal: trigger.normal,
                        conversationID: conversation, replaced: replaced
                    )))
                    continue
                }
                deliveries.append(.task(TaskAlert(
                    notification: Self.normalAlert(item, record, reason: trigger.reason, conversationID: conversation),
                    replaced: replaced
                )))
            }
            deliveries += repeatedProductionAlerts(itemsByID, at: at, conversationID: conversationID)
        }
        for item in items {
            guard let id = item.record?.id, held[id] != nil, isAwaitingPullRequest(item) else { continue }
            pullRequestPendingAt[id] = at
        }
        for (taskID, alerts) in held {
            // The answer must also settle before the task's stage counts.
            let awaitingAnswer = pullRequestPendingAt[taskID].map {
                at.timeIntervalSince($0) <= timing.settleInterval + 1
            } ?? false
            var waiting: [HeldAlert] = []
            for alert in alerts {
                let elapsed = at.timeIntervalSince(alert.at)
                if elapsed >= timing.maximumHold || (elapsed >= timing.sessionHold && awaitingAnswer == false) {
                    deliveries.append(.session(alert.notification))
                } else {
                    waiting.append(alert)
                }
            }
            held[taskID] = waiting.isEmpty ? nil : waiting
            if waiting.isEmpty { pullRequestPendingAt[taskID] = nil }
        }
        return deliveries
    }

    /// Sends a critical task's production alert again while it still waits
    /// for the user, and forgets the outages of tasks that are gone or
    /// finished.
    private func repeatedProductionAlerts(
        _ itemsByID: [UUID: TaskBoardItem],
        at: Date,
        conversationID: (TaskBoardItem) -> RemoteConversationID?
    ) -> [Delivery] {
        var deliveries: [Delivery] = []
        for (taskID, outage) in outages.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
            guard let item = itemsByID[taskID], let record = item.record, item.stage.isFinished == false else {
                outages[taskID] = nil
                continue
            }
            // The mark may have cleared and not settled yet: "Back up" then
            // comes from the detector.
            guard let critical = item.critical,
                  TaskAlertDetector.Mark(service: critical.service, since: critical.since) == outage.mark,
                  let stage = detector.settledStage(of: taskID), stage.needsUser,
                  outage.repeats < timing.maximumRepeats,
                  at.timeIntervalSince(outage.lastAlertAt) >= timing.repeatInterval else { continue }
            outages[taskID]?.repeats += 1
            outages[taskID]?.lastAlertAt = at
            deliveries.append(.task(productionDown(
                item, record, critical, stage: stage, downMinutes: Self.minutes(from: critical.since, to: at),
                normal: TaskAlertDetector.reason(stage, merge: .none), conversationID: conversationID(item), replaced: []
            )))
        }
        return deliveries
    }

    /// "Production down: <service>", with what the task does now, and the
    /// task's normal alert (`normal`) for a relay that predates production
    /// alerts.
    private func productionDown(
        _ item: TaskBoardItem,
        _ record: TaskRecord,
        _ critical: TaskCritical,
        stage: TaskStage,
        downMinutes: Int?,
        normal: RemotePushTaskAlertReason?,
        conversationID: RemoteConversationID?,
        replaced: [RemotePushSessionNotification]
    ) -> TaskAlert {
        let state: RemotePushTaskState = switch stage {
        case .needsYou: .waiting
        case .starting, .running: .working
        case .idle, .toShip, .done, .archived: .idle
        }
        let question = stage == .needsYou(.awaitingReply) ? record.replyRequest?.question : nil
        return TaskAlert(
            notification: RemotePushTaskNotification(
                eventID: UUID(), taskID: record.id, conversationID: conversationID, reason: .productionDown,
                taskTitle: item.title, detail: question, service: critical.service, taskState: state,
                downMinutes: downMinutes
            ),
            replaced: replaced,
            fallback: normal.map { Self.normalAlert(item, record, reason: $0, conversationID: conversationID) }
        )
    }

    private static func normalAlert(
        _ item: TaskBoardItem, _ record: TaskRecord, reason: RemotePushTaskAlertReason, conversationID: RemoteConversationID?
    ) -> RemotePushTaskNotification {
        RemotePushTaskNotification(
            eventID: UUID(),
            taskID: record.id,
            conversationID: conversationID,
            reason: reason,
            taskTitle: item.title,
            detail: record.replyRequest?.question,
            pullRequestNumber: item.pullRequest?.number
        )
    }

    /// Whole minutes from `start` to `end`, never negative.
    private static func minutes(from start: Date, to end: Date) -> Int {
        max(0, Int(end.timeIntervalSince(start) / 60))
    }
}
