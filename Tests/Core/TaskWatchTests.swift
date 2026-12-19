import CoreState
import Foundation
import Testing

struct TaskWatchTests {
    private let made = Date(timeIntervalSince1970: 1_000)

    @Test
    func idleCountsOnlyATurnThatEndedAfterTheWatch() {
        let later = made.addingTimeInterval(5)
        let before = TaskWatchFacts(activity: .idle, activityChangedAt: later, turnEndedAt: made.addingTimeInterval(-5))
        let after = TaskWatchFacts(activity: .idle, activityChangedAt: later, turnEndedAt: later)
        // A session restored after a relaunch reports a fresh status but has
        // not finished a turn.
        let restored = TaskWatchFacts(activity: .idle, activityChangedAt: later, turnEndedAt: nil)
        let busyAgain = TaskWatchFacts(activity: .busy, activityChangedAt: later, turnEndedAt: later)
        #expect(TaskWatchEvaluation.holds(.idle, createdAt: made, facts: before) == false)
        #expect(TaskWatchEvaluation.holds(.idle, createdAt: made, facts: restored) == false)
        #expect(TaskWatchEvaluation.holds(.idle, createdAt: made, facts: busyAgain) == false)
        #expect(TaskWatchEvaluation.holds(.idle, createdAt: made, facts: after))
    }

    @Test
    func idleWaitsForTheTurnThatReadAQueuedMessage() {
        let typed = made.addingTimeInterval(10)
        let messageWaits = TaskWatchFacts(
            activity: .idle, activityChangedAt: typed, turnEndedAt: typed.addingTimeInterval(5), messagesWaiting: true
        )
        // The hooks still report the turn before Toastty typed the message.
        let turnBefore = TaskWatchFacts(
            activity: .idle, activityChangedAt: typed, turnEndedAt: typed.addingTimeInterval(-1), messageTypedAt: typed
        )
        let turnAfter = TaskWatchFacts(
            activity: .idle, activityChangedAt: typed, turnEndedAt: typed.addingTimeInterval(5), messageTypedAt: typed
        )
        #expect(TaskWatchEvaluation.holds(.idle, createdAt: made, facts: messageWaits) == false)
        #expect(TaskWatchEvaluation.holds(.idle, createdAt: made, facts: turnBefore) == false)
        #expect(TaskWatchEvaluation.holds(.idle, createdAt: made, facts: turnAfter))
    }

    @Test
    func waitingHoldsWhileTheAgentWaits() {
        // An approval that was already waiting is still actionable.
        let waiting = TaskWatchFacts(activity: .waiting, activityChangedAt: made.addingTimeInterval(-60))
        #expect(TaskWatchEvaluation.holds(.waiting, createdAt: made, facts: waiting))
        #expect(TaskWatchEvaluation.holds(.waiting, createdAt: made, facts: TaskWatchFacts(activity: .idle, activityChangedAt: nil)) == false)
    }

    @Test
    func stageConditionsReadTheStagesAndArchiveEndsOtherWatches() {
        let merged = TaskWatchFacts(activity: .notRunning, activityChangedAt: nil, stages: [.merged, .toShip])
        #expect(TaskWatchEvaluation.holds(.merged, createdAt: made, facts: merged))
        #expect(TaskWatchEvaluation.holds(.done, createdAt: made, facts: merged) == false)
        #expect(TaskWatchEvaluation.impossibility(.done, facts: merged) == nil)

        let archived = TaskWatchFacts(activity: .notRunning, activityChangedAt: nil, stages: [.archived])
        #expect(TaskWatchEvaluation.impossibility(.done, facts: archived) == "was archived")
        #expect(TaskWatchEvaluation.impossibility(.archived, facts: archived) == nil)
        #expect(TaskWatchEvaluation.holds(.archived, createdAt: made, facts: archived))
    }

    @Test
    func aStoppedMergeEndsOnlyTheWatchesThatNeedAMerge() {
        let stopped = TaskWatchFacts(
            activity: .idle, activityChangedAt: nil, stages: [.readyForReview], mergeFailure: "head moved"
        )
        #expect(TaskWatchEvaluation.impossibility(.merged, facts: stopped) == "was not merged: head moved")
        #expect(TaskWatchEvaluation.impossibility(.toShip, facts: stopped) == "was not merged: head moved")
        // Done can come without a merge, and review is unaffected.
        #expect(TaskWatchEvaluation.impossibility(.done, facts: stopped) == nil)
        #expect(TaskWatchEvaluation.impossibility(.readyForReview, facts: stopped) == nil)

        // The pull request merged anyway, for example on GitHub.
        var mergedAnyway = stopped
        mergedAnyway.stages = [.readyForReview, .merged, .toShip]
        #expect(TaskWatchEvaluation.impossibility(.merged, facts: mergedAnyway) == nil)
        #expect(TaskWatchEvaluation.holds(.merged, createdAt: made, facts: mergedAnyway))
    }

    @Test
    func aStageConditionHoldsFromItsStageOnward() {
        func conditions(_ stage: TaskStage, merged: Bool = false) -> Set<TaskWatchCondition> {
            TaskWatchEvaluation.stageConditions(stage: stage, merged: merged)
        }
        #expect(conditions(.running).isEmpty)
        #expect(conditions(.idle).isEmpty)
        #expect(conditions(.starting).isEmpty)
        #expect(conditions(.needsYou(.agentNeedsInput)).isEmpty)
        #expect(conditions(.needsYou(.review)) == [.readyForReview])
        #expect(conditions(.needsYou(.readyForReview)) == [.readyForReview])
        #expect(conditions(.toShip, merged: true) == [.readyForReview, .merged, .toShip])
        // A merge in a project without release tags is Done at once.
        #expect(conditions(.done, merged: true) == [.readyForReview, .merged, .toShip, .done])
        // Marked done by hand: nothing merged or waits to ship.
        #expect(conditions(.done) == [.readyForReview, .done])
        #expect(conditions(.archived, merged: true) == [.archived])
        // "Merged · clean up?" hides the stage the merge reached, not the merge.
        #expect(conditions(.needsYou(.cleanupStopped(reason: "dirty")), merged: true) == [.readyForReview, .merged])
        #expect(conditions(.needsYou(.cleanupStopped(reason: "dirty"))).isEmpty)
    }

    @Test
    func aFiredStageWatchNamesTheStageTheTaskReached() {
        let mergedAndDone = TaskWatchFacts(activity: .notRunning, activityChangedAt: nil, stages: [.readyForReview, .merged, .toShip, .done])
        #expect(TaskWatchEvaluation.reason(.readyForReview, facts: mergedAndDone) == "is done")
        #expect(TaskWatchEvaluation.reason(.toShip, facts: mergedAndDone) == "is done")
        #expect(TaskWatchEvaluation.reason(.merged, facts: mergedAndDone) == "is merged")
        let waitingToShip = TaskWatchFacts(activity: .notRunning, activityChangedAt: nil, stages: [.readyForReview, .merged, .toShip])
        #expect(TaskWatchEvaluation.reason(.readyForReview, facts: waitingToShip) == "is waiting to ship")
        let idle = TaskWatchFacts(activity: .idle, activityChangedAt: nil, stages: [.readyForReview])
        #expect(TaskWatchEvaluation.reason(.idle, facts: idle) == "is idle")
    }

    @Test
    func recordsSavedBeforeWatchesExistedStillLoad() throws {
        let record = TaskRecord(createdAt: made, text: "Fix the dot", title: "Fix the dot", slug: "fix-the-dot", source: .cli)
        var json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as? [String: Any])
        json["watches"] = nil
        let decoded = try JSONDecoder().decode(TaskRecord.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(decoded.watches == nil)
        #expect(decoded.activeWatches.isEmpty)
    }

    @Test
    func watchStatesRoundTrip() throws {
        let watches = [
            TaskWatch(targetTaskID: UUID(), condition: .idle, createdAt: made),
            TaskWatch(
                targetTaskID: UUID(),
                condition: .merged,
                createdAt: made,
                state: .fired(at: made.addingTimeInterval(9), reason: "was deleted", impossible: true, delivered: false)
            ),
        ]
        let decoded = try JSONDecoder().decode([TaskWatch].self, from: JSONEncoder().encode(watches))
        #expect(decoded == watches)
    }

    @Test
    func pruningKeepsUndeliveredAndRecentWatches() {
        var record = TaskRecord(createdAt: made, text: "t", title: "t", slug: "t", source: .cli)
        let now = made.addingTimeInterval(48 * 3600)
        let pending = TaskWatch(targetTaskID: UUID(), condition: .idle, createdAt: made)
        let undeliveredOld = TaskWatch(
            targetTaskID: UUID(), condition: .idle, createdAt: made,
            state: .fired(at: made, reason: "is idle", impossible: false, delivered: false)
        )
        let deliveredOld = TaskWatch(
            targetTaskID: UUID(), condition: .idle, createdAt: made,
            state: .fired(at: made, reason: "is idle", impossible: false, delivered: true)
        )
        let deliveredRecent = (0..<3).map { index in
            TaskWatch(
                targetTaskID: UUID(), condition: .idle, createdAt: made,
                state: .fired(at: now.addingTimeInterval(Double(-index)), reason: "is idle", impossible: false, delivered: true)
            )
        }
        record.watches = [pending, undeliveredOld, deliveredOld] + deliveredRecent
        record.pruneFiredWatches(now: now, keep: 2)
        #expect(record.watches?.map(\.id) == [pending.id, undeliveredOld.id] + deliveredRecent.prefix(2).map(\.id))
        #expect(record.activeWatches.map(\.id) == [pending.id, undeliveredOld.id])
    }

    @Test
    func pruningKeepsWaitingAndRecentQueuedMessages() throws {
        var record = TaskRecord(createdAt: made, text: "t", title: "t", slug: "t", source: .cli)
        let now = made.addingTimeInterval(48 * 3600)
        let waitingOld = TaskQueuedMessage(text: "still waits", from: "a", queuedAt: made)
        let sentOld = TaskQueuedMessage(text: "", from: "a", queuedAt: made, outcome: .init(kind: .sent, at: made))
        let recent = (0..<3).map { index in
            TaskQueuedMessage(
                text: "", from: "a", queuedAt: made,
                outcome: .init(kind: .dropped, at: now.addingTimeInterval(Double(-index)), reason: "the task merged")
            )
        }
        record.queuedMessages = [waitingOld, sentOld] + recent
        record.pruneSettledMessages(now: now, keep: 2)
        #expect(record.queuedMessages?.map(\.id) == [waitingOld.id] + recent.prefix(2).map(\.id))
        #expect(record.waitingMessages.map(\.id) == [waitingOld.id])

        record.dropWaitingMessages(reason: "the task was archived", at: now)
        let dropped = try #require(record.queuedMessages?.first)
        #expect(dropped.outcome == .init(kind: .dropped, at: now, reason: "the task was archived"))
        #expect(dropped.text.isEmpty)
        // A saved record keeps its messages.
        let decoded = try JSONDecoder().decode(TaskRecord.self, from: JSONEncoder().encode(record))
        #expect(decoded.queuedMessages == record.queuedMessages)
    }

    /// The message that goes next keeps what holds the prompt for it, and
    /// each one behind it waits for another message. A `task send` message
    /// goes before older `--queue` messages. Leaving the queue clears the
    /// hold, and a record saved before holds existed still loads.
    @Test
    func theNextQueuedMessageRecordsWhatHoldsThePrompt() throws {
        var record = TaskRecord(createdAt: made, text: "t", title: "t", slug: "t", source: .cli)
        let sent = TaskQueuedMessage(text: "", from: "a", queuedAt: made, outcome: .init(kind: .sent, at: made))
        let queued = TaskQueuedMessage(text: "Facts", from: "a", queuedAt: made.addingTimeInterval(1))
        let steer = TaskQueuedMessage(text: "Use 300 ms", from: "the coordinator", queuedAt: made.addingTimeInterval(2), steer: true)
        record.queuedMessages = [sent, queued, steer]
        #expect(record.nextWaitingMessage?.id == steer.id)

        // A hold found for a message that no longer goes next changes nothing.
        let typedAt = made.addingTimeInterval(5)
        let notNext = record.recordMessagePromptHold(.possibleDraft, typedAt: typedAt, nextMessageID: queued.id)
        #expect(notNext == false)
        #expect(record.queuedMessages?.allSatisfy { $0.promptWait == nil } == true)

        let held = record.recordMessagePromptHold(.possibleDraft, typedAt: typedAt, nextMessageID: steer.id)
        #expect(held)
        let draft = TaskPromptWait(since: steer.queuedAt, hold: .possibleDraft, typedAt: typedAt)
        #expect(record.queuedMessages?.map(\.promptWait) == [nil, TaskPromptWait(since: queued.queuedAt, hold: .otherMessage), draft])
        // More typing keeps the time the hold began, and saves nothing.
        let typedAgain = record.recordMessagePromptHold(.possibleDraft, typedAt: typedAt.addingTimeInterval(30), nextMessageID: steer.id)
        #expect(typedAgain == false)
        #expect(record.queuedMessages?.last?.promptWait == draft)
        // The time of the typing goes only with a possible draft.
        let working = record.recordMessagePromptHold(.agentWorking, typedAt: typedAt, nextMessageID: steer.id)
        #expect(working)
        #expect(record.queuedMessages?.last?.promptWait == TaskPromptWait(since: steer.queuedAt, hold: .agentWorking))
        // Typing after that is a new hold with its own time.
        let typedLater = typedAt.addingTimeInterval(60)
        let newDraft = record.recordMessagePromptHold(.possibleDraft, typedAt: typedLater, nextMessageID: steer.id)
        #expect(newDraft)
        #expect(record.queuedMessages?.last?.promptWait?.typedAt == typedLater)
        // So is typing after a turn that sent the earlier draft, also when
        // no other hold came between.
        let afterTurn = typedLater.addingTimeInterval(20)
        let nextDraft = record.recordMessagePromptHold(
            .possibleDraft, typedAt: afterTurn, turnStartedAt: typedLater.addingTimeInterval(10), nextMessageID: steer.id
        )
        #expect(nextDraft)
        #expect(record.queuedMessages?.last?.promptWait?.typedAt == afterTurn)

        let data = try JSONEncoder().encode(record)
        let decoded = try JSONDecoder().decode(TaskRecord.self, from: data)
        #expect(decoded == record)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        var object = try #require(json)
        var messages = try #require(object["queuedMessages"] as? [[String: Any]])
        for index in messages.indices { messages[index]["promptWait"] = nil }
        object["queuedMessages"] = messages
        let older = try JSONDecoder().decode(TaskRecord.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(older.queuedMessages?.map(\.id) == record.queuedMessages?.map(\.id))
        #expect(older.queuedMessages?.allSatisfy { $0.promptWait == nil } == true)

        record.dropWaitingMessages(reason: "the task was archived", at: made.addingTimeInterval(10))
        #expect(record.queuedMessages?.allSatisfy { $0.promptWait == nil } == true)
    }
}
